"""Isolated behavioral tests for kernel PF physical-NIC hard lock.

Never executes real pfctl without -n, sudo, or osascript. Elevated scripts run
in a temporary directory against fake pfctl/ifconfig/chown binaries while running
the real Python lifeline keeper subprocess to verify auto-unlock on switcher death.
"""
import ctypes
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / "core/claude-switch.sh"
SOURCE = CORE.read_text(encoding="utf-8").split("<<'PY_NIC_LOCK'\n", 1)[1].split("\nPY_NIC_LOCK\n", 1)[0]
MODULE = {"__name__": "nic_lock_tests"}
exec(compile(SOURCE, str(CORE) + ":nic-lock", "exec"), MODULE)

NICLock = MODULE["NICLock"]
NICLockError = MODULE["NICLockError"]
ANCHOR = MODULE["ANCHOR"]
build_pf_rules = MODULE["build_pf_rules"]
parse_physical_interfaces = MODULE["parse_physical_interfaces"]

FAKE_BIN_SCRIPT = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

state_file = Path(os.environ["FAKE_PF_STATE"])
calls_file = Path(os.environ["FAKE_PF_CALLS"])
name = Path(sys.argv[0]).name
args = sys.argv[1:]

with calls_file.open("a", encoding="utf-8") as log:
    log.write(json.dumps([name] + args) + "\n")

def load_state():
    if state_file.exists():
        return json.loads(state_file.read_text(encoding="utf-8"))
    return {"tun": True, "anchor_rules": "", "tokens": [], "enabled": False}

def save_state(st):
    state_file.write_text(json.dumps(st), encoding="utf-8")

st = load_state()

if name == "chown":
    sys.exit(0)

if name == "ifconfig":
    if st.get("tun", True):
        print("en0: flags=8863<UP,BROADCAST,RUNNING>\n\tinet 10.0.0.2 netmask 0xffffff00\nutun6: flags=8051<UP,POINTOPOINT,RUNNING>\n\tinet 198.18.0.1 --> 198.18.0.1 netmask 0xfffffffc")
    else:
        print("en0: flags=8863<UP,BROADCAST,RUNNING>\n\tinet 10.0.0.2 netmask 0xffffff00")
    sys.exit(0)

if name == "pfctl":
    if args == ["-nvf", "-"]:
        rules = sys.stdin.read()
        if "block drop out quick" not in rules:
            sys.exit(1)
        sys.exit(0)
    if len(args) >= 4 and args[0] == "-a" and args[2:] == ["-f", "-"]:
        st["anchor_rules"] = sys.stdin.read()
        save_state(st)
        sys.exit(0)
    if len(args) >= 4 and args[0] == "-a" and args[2:] == ["-F", "all"]:
        st["anchor_rules"] = ""
        save_state(st)
        sys.exit(0)
    if len(args) >= 3 and args[0] == "-a" and args[2] == "-sr":
        if st.get("anchor_rules"):
            print(st["anchor_rules"], end="")
        sys.exit(0)
    if args == ["-E"]:
        st["enabled"] = True
        tok = "424242"
        st.setdefault("tokens", []).append(tok)
        save_state(st)
        sys.stderr.write(f"PF enabled\nToken : {tok}\n")
        sys.exit(0)
    if len(args) == 2 and args[0] == "-X":
        tok = args[1]
        tokens = st.get("tokens", [])
        if tok in tokens:
            tokens.remove(tok)
        st["enabled"] = bool(tokens)
        save_state(st)
        sys.exit(0)
    sys.exit(91)

sys.exit(92)
'''


class FakeRunner:
    def __init__(self, temp_root: Path):
        self.temp_root = temp_root
        self.bin_dir = temp_root / "fakebin"
        self.bin_dir.mkdir(parents=True, exist_ok=True)
        self.pf_state_path = temp_root / "pf_state.json"
        self.pf_calls_path = temp_root / "pf_calls.jsonl"
        self.pf_calls_path.write_text("", encoding="utf-8")
        script_body = (
            FAKE_BIN_SCRIPT
            .replace('os.environ["FAKE_PF_STATE"]', repr(str(self.pf_state_path)))
            .replace('os.environ["FAKE_PF_CALLS"]', repr(str(self.pf_calls_path)))
        )
        for tool in ("pfctl", "ifconfig", "chown"):
            p = self.bin_dir / tool
            p.write_text(script_body, encoding="utf-8")
            p.chmod(0o755)

        self.hw_ports = (
            "Hardware Port: Wi-Fi\nDevice: en0\nEthernet Address: aa:bb:cc:dd:ee:01\n\n"
            "Hardware Port: Thunderbolt Bridge\nDevice: bridge0\n\n"
            "Hardware Port: USB 10/100/1000 LAN\nDevice: en7\n"
        )
        self.ifconfig_text = (
            "en0: flags=8863<UP,BROADCAST,RUNNING>\n\tinet 10.0.0.2 netmask 0xffffff00\n"
            "utun6: flags=8051<UP,POINTOPOINT,RUNNING>\n\tinet 198.18.0.1 --> 198.18.0.1 netmask 0xfffffffc\n"
        )
        self.proc_list = [
            {"pid": 500, "uid": 0, "start": "1000:1", "path": "/Applications/TAGv2.app/Contents/MacOS/mihomotag-serv"},
            {"pid": 501, "uid": os.getuid(), "start": "1000:2", "path": "/Applications/TAGv2.app/Contents/MacOS/tagv2"},
        ]
        self.auth_count = 0
        self.cancel_auth = False
        self._libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")

    def hardware_ports(self):
        return self.hw_ports

    def ifconfig(self):
        return self.ifconfig_text

    def processes(self):
        return list(self.proc_list)

    def pid_identity(self, pid):
        return MODULE["_kinfo_identity"](self._libc, pid)

    def pf_state(self):
        if not self.pf_state_path.exists():
            return {"tun": True, "anchor_rules": "", "tokens": [], "enabled": False}
        return json.loads(self.pf_state_path.read_text(encoding="utf-8"))

    def pf_calls(self):
        lines = self.pf_calls_path.read_text(encoding="utf-8").splitlines()
        return [json.loads(line) for line in lines if line.strip()]

    def authorize(self, shell, prompt):
        self.auth_count += 1
        if self.cancel_auth:
            return {"ok": False, "output": "", "cancelled": True}
        rewritten = (
            shell.replace("/sbin/pfctl", str(self.bin_dir / "pfctl"))
            .replace("/sbin/ifconfig", str(self.bin_dir / "ifconfig"))
            .replace("/usr/sbin/chown", str(self.bin_dir / "chown"))
            .replace("/usr/bin/python3", sys.executable)
            .replace("st.st_uid==0", f"st.st_uid=={os.getuid()}")
        )
        for forbidden in ("/sbin/pfctl", "/sbin/ifconfig", "/usr/sbin/chown"):
            if forbidden in rewritten:
                raise AssertionError(f"Unreplaced system binary in test script: {forbidden}")
        env = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LC_ALL": "C",
            "LANG": "C",
            "FAKE_PF_STATE": str(self.pf_state_path),
            "FAKE_PF_CALLS": str(self.pf_calls_path),
        }
        res = subprocess.run(["/bin/bash", "-c", rewritten], env=env,
                             capture_output=True, text=True, timeout=10)
        return {"ok": res.returncode == 0, "output": res.stdout, "cancelled": False}


class NICLockTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.run_dir = self.root / "nic-lock-run"
        self.runner = FakeRunner(self.root)
        self.spawned = []

    def tearDown(self):
        stop = self.run_dir / "control/stop"
        if stop.parent.exists() and not stop.parent.is_symlink():
            try:
                stop.write_text("", encoding="utf-8")
            except OSError:
                pass
        for proc in self.spawned:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3)
        time.sleep(0.25)
        self.tmp.cleanup()

    def make_lock(self, proxy_mode="tag"):
        return NICLock(
            self.runner,
            proxy_mode=proxy_mode,
            run_dir=self.run_dir,
            uid=os.getuid(),
            expected_state_uid=os.getuid(),
        )

    def test_pf_rules_pass_real_macos_pfctl_dry_run_parser(self):
        for allow_lan in (True, False):
            rules = build_pf_rules(["en0", "en7"], 501, allow_lan)
            res = subprocess.run(["/sbin/pfctl", "-nvf", "-"], input=rules,
                                 capture_output=True, text=True, timeout=5)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("block drop out quick on en0 inet proto tcp all user = 501", res.stdout)
            self.assertIn("block drop out quick on en7 inet proto udp all user = 501", res.stdout)
            self.assertIn("port = 53 user != 0", res.stdout)
            if allow_lan:
                self.assertIn("pass out quick on en0 inet from any to <lan_v4>", res.stdout)
            else:
                self.assertNotIn("pass out quick on en0 inet from any to <lan_v4>", res.stdout)

    def test_physical_interface_discovery_excludes_bridges(self):
        ifaces = parse_physical_interfaces(self.runner.hw_ports, self.runner.ifconfig_text)
        self.assertEqual(ifaces, ["en0", "en7"])

    def test_preflight_blocks_non_root_proxy_and_offline_tun_without_password_prompt(self):
        self.runner.proc_list = [
            {"pid": 601, "uid": os.getuid(), "start": "1000:1", "path": "/Applications/FlClash.app/Contents/MacOS/FlClashCore"}
        ]
        lock = self.make_lock("flclash")
        res = lock.enable()
        self.assertFalse(res["success"])
        self.assertFalse(res["locked"])
        self.assertIn("普通用户运行", res["message"])
        self.assertEqual(self.runner.auth_count, 0)

        self.runner.proc_list = [
            {"pid": 500, "uid": 0, "start": "1000:1", "path": "/Applications/TAGv2.app/Contents/MacOS/mihomotag-serv"}
        ]
        self.runner.ifconfig_text = "en0: flags=8863<UP,BROADCAST,RUNNING>\n\tinet 10.0.0.2\n"
        lock_tag = self.make_lock("tag")
        res2 = lock_tag.enable()
        self.assertFalse(res2["success"])
        self.assertFalse(res2["locked"])
        self.assertIn("TUN", res2["message"])
        self.assertEqual(self.runner.auth_count, 0)

    def test_enable_status_and_passwordless_instant_disable(self):
        lock = self.make_lock("tag")
        st0 = lock.status()
        self.assertFalse(st0["locked"])
        self.assertTrue(st0["proxyRootReady"])
        self.assertTrue(st0["tunReady"])

        on_res = lock.enable(allow_lan=True)
        self.assertTrue(on_res["success"], on_res)
        self.assertTrue(on_res["locked"])
        self.assertEqual(self.runner.auth_count, 1)
        self.assertIn("block drop out quick on en0", self.runner.pf_state()["anchor_rules"])
        self.assertEqual(self.runner.pf_state()["tokens"], ["424242"])

        on_again = lock.enable(allow_lan=True)
        self.assertTrue(on_again["locked"])
        self.assertEqual(self.runner.auth_count, 1)

        off_res = lock.disable()
        self.assertTrue(off_res["success"], off_res)
        self.assertFalse(off_res["locked"])
        self.assertEqual(self.runner.auth_count, 1, "Closing NIC lock must not ask for password!")
        self.assertEqual(self.runner.pf_state()["anchor_rules"], "")
        self.assertEqual(self.runner.pf_state()["tokens"], [])
        self.assertFalse(self.run_dir.exists())

    def test_owner_pid_death_automatically_flushes_pf_anchor(self):
        dummy_app = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
        self.spawned.append(dummy_app)
        time.sleep(0.1)

        lock = self.make_lock("tag")
        on_res = lock.enable(allow_lan=False, owner_pid=dummy_app.pid)
        self.assertTrue(on_res["success"], on_res)
        self.assertTrue(on_res["locked"])
        self.assertEqual(on_res["ownerPid"], dummy_app.pid)
        self.assertNotEqual(self.runner.pf_state()["anchor_rules"], "")

        dummy_app.kill()
        dummy_app.wait(timeout=3)

        deadline = time.monotonic() + 2.0
        while time.monotonic() < deadline:
            if not self.run_dir.exists() and self.runner.pf_state()["anchor_rules"] == "":
                break
            time.sleep(0.05)

        self.assertEqual(self.runner.pf_state()["anchor_rules"], "", "PF anchor must be auto-flushed on switcher death!")
        self.assertEqual(self.runner.pf_state()["tokens"], [], "PF reference token must be released on switcher death!")
        self.assertFalse(lock.status()["locked"])

    def test_disable_falls_back_to_force_disable_when_state_tampered_or_keeper_frozen(self):
        lock = self.make_lock("tag")
        on_res = lock.enable(allow_lan=True)
        self.assertTrue(on_res["locked"])
        keeper_pid = on_res["keeperPid"]

        os.kill(keeper_pid, signal.SIGSTOP)
        try:
            orig_wait = lock._signal_stop_and_wait
            lock._signal_stop_and_wait = lambda keeper_pid=0, timeout_sec=3.0: orig_wait(keeper_pid, timeout_sec=0.2)
            off_res = lock.disable()
        finally:
            try:
                os.kill(keeper_pid, signal.SIGCONT)
            except OSError:
                pass

        self.assertTrue(off_res["success"], off_res)
        self.assertFalse(off_res["locked"])
        self.assertEqual(self.runner.auth_count, 2, "Must fall back to elevated force-off when keeper cannot respond")
        self.assertEqual(self.runner.pf_state()["anchor_rules"], "")
        self.assertEqual(self.runner.pf_state()["tokens"], [], "force-off must also release PF reference token")

    def test_cli_status_is_readonly_and_unblocked_by_network_rebuild_pending(self):
        with tempfile.TemporaryDirectory() as fake_home:
            home = Path(fake_home)
            base = home / ".claude-switcher"
            base.mkdir(mode=0o700)
            (base / "network-rebuild-pending.json").write_text('{"schema":1}', encoding="utf-8")
            env = dict(os.environ, HOME=str(home))
            res = subprocess.run(["/bin/bash", str(CORE), "nic-lock", "status"],
                                 env=env, capture_output=True, text=True, timeout=10)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            payload = json.loads(res.stdout)
            self.assertEqual(payload["kind"], "nic_lock")
            self.assertFalse(payload["locked"])
            self.assertFalse((base / "accounts").exists(), "nic-lock must not initialize accounts/")
            self.assertFalse((home / "Library/Logs/claude-switcher/client.log").exists(),
                             "nic-lock must not write client.log")


if __name__ == "__main__":
    unittest.main()
