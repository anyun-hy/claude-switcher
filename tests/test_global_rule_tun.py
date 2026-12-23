"""Isolated regressions for the strict global-mode + TUN hard gate (scheme A)."""
import http.server
import json
import os
from pathlib import Path
import re
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
import zipfile

from macos_process_fixture import with_process_paths

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "core/claude-switch.sh"
DOMAINS = (
    "claude.ai", "claude.com", "anthropic.com", "claudeusercontent.com",
    "challenges.cloudflare.com", "datadoghq.com", "segment.io", "stripe.com",
    "stripe.network", "stripecdn.com", "intercom.io", "intercomcdn.com",
    "intercomassets.com",
)
PORTS = (3478, 5349, 19302)
ALL_15_KEYS = (
    "代理内核", "TUN网卡", "全局规则TUN", "出口IP", "IP一致", "时区", "地区",
    "IPv6", "DNS", "WebRTC", "保镖", "规则置顶", "客户端语言", "ASN属性", "生态可达性",
)


class _UnixControllerServer:
    def __init__(self, sock_path: Path, state: dict):
        self.sock_path = sock_path
        self.state = state

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(handler):
                if handler.path == "/configs":
                    payload = {"mode": state.get("mode", "rule")}
                elif handler.path == "/proxies":
                    payload = state.get("proxies", {})
                elif handler.path == "/rules":
                    payload = {"rules": state.get("rules", [])}
                else:
                    handler.send_response(404)
                    handler.end_headers()
                    return
                body = json.dumps(payload).encode("utf-8")
                handler.send_response(200)
                handler.send_header("Content-Type", "application/json")
                handler.send_header("Content-Length", str(len(body)))
                handler.end_headers()
                handler.wfile.write(body)

            def log_message(handler, fmt, *args):
                return

        class ThreadedUnixServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
            daemon_threads = True

        self.httpd = ThreadedUnixServer(str(sock_path), Handler)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, exc_type, exc, tb):
        self.httpd.shutdown()
        self.httpd.server_close()
        self.sock_path.unlink(missing_ok=True)


class _TcpControllerServer:
    def __init__(self, state: dict):
        self.state = state

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(handler):
                if handler.path == "/configs":
                    payload = {"mode": state.get("mode", "rule")}
                elif handler.path == "/proxies":
                    payload = state.get("proxies", {})
                elif handler.path == "/rules":
                    payload = {"rules": state.get("rules", [])}
                else:
                    handler.send_response(404)
                    handler.end_headers()
                    return
                body = json.dumps(payload).encode("utf-8")
                handler.send_response(200)
                handler.send_header("Content-Type", "application/json")
                handler.send_header("Content-Length", str(len(body)))
                handler.end_headers()
                handler.wfile.write(body)

            def log_message(handler, fmt, *args):
                return

        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_port
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, exc_type, exc, tb):
        self.httpd.shutdown()
        self.httpd.server_close()


def _clash_verge_pinned_rules(group="MyGroup"):
    return (
        [{"type": "AND", "payload": f"((Network,udp) && (DstPort,{p}))", "proxy": group} for p in PORTS]
        + [{"type": "DomainSuffix", "payload": d, "proxy": group} for d in DOMAINS]
    )


class GlobalRuleTunGateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir="/tmp", prefix="csw-grt-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / "h"
        self.base = self.home / ".claude-switcher"
        self.bin = self.root / "bin"
        self.base.mkdir(parents=True)
        (self.home / "Library/Logs").mkdir(parents=True)
        self.bin.mkdir()
        self.guard = self.root / "claude-bodyguard.sh"
        self.guard.write_text('MODE="clash-verge"\n', encoding="utf-8")
        self.process_paths = self.root / "process-paths"
        self.process_paths.write_text("100\t/usr/local/bin/verge-mihomo\n", encoding="utf-8")
        self.core = self.root / "claude-switch.sh"
        self.env = dict(
            os.environ,
            HOME=str(self.home),
            PATH=f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin",
            CLAUDE_SWITCHER_PYTHON=sys.executable,
            PYTHONUTF8="1",
            TEST_PROCESS_PATHS=str(self.process_paths),
        )
        self.env.pop("BASH_ENV", None)
        self.env.pop("ENV", None)
        self._install_core("clash-verge")
        self._install_common_stubs()

    def _install_core(self, mode: str, group: str = "MyGroup"):
        src = SOURCE.read_text(encoding="utf-8")
        src = with_process_paths(src)
        src = src.replace("/Library/Application Support/claude-switcher/claude-bodyguard.sh", str(self.guard))
        src = re.sub(r'^PROXY_MODE="[^"]*"', f'PROXY_MODE="{mode}"', src, count=1, flags=re.M)
        src = re.sub(r'^PROXY_GROUP="[^"]*"', f'PROXY_GROUP="{group}"', src, count=1, flags=re.M)
        self.core.write_text(src, encoding="utf-8")
        self.core.chmod(0o755)
        self.guard.write_text(f'MODE="{mode}"\n', encoding="utf-8")

    def stub(self, name: str, body: str):
        path = self.bin / name
        path.write_text("#!/bin/bash\n" + body + "\n", encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IXUSR)

    def _install_common_stubs(self):
        (self.base / "stun-probe.py").write_text("print('RESULT:203.0.113.10')\n", encoding="utf-8")
        self.stub("ifconfig", "echo 'utun4: inet 198.18.0.1 --> 198.18.0.1 netmask 0xffff0000'")
        self.stub("curl", '''case "$*" in
  *cdn-cgi/trace*) printf 'ip=203.0.113.10\\nloc=US\\n' ;;
  *ipinfo.io*) printf '{"ip":"203.0.113.10","org":"AS7922 Comcast Cable"}\\n200' ;;
  *peeringdb.com*) printf '{"data":[{"asn":7922,"info_type":"Cable/DSL/ISP"}]}\\n200' ;;
  *claude.ai*|*api.anthropic.com*) printf '200' ;;
  *) printf '200' ;;
esac''')
        self.stub("dig", "echo '198.18.0.2'")
        self.stub("readlink", "echo '/var/db/timezone/zoneinfo/America/New_York'")
        self.stub("defaults", '''case "$*" in
  *com.follow.clash*) exit 1 ;;
  *AppleLocale*) echo 'en_US' ;;
  *com.anthropic.claudefordesktop*) echo '("en-US")' ;;
  *) printf '(\\n    "en-US",\\n    "en-US"\\n)' ;;
esac''')
        self.stub("networksetup", "echo 'IPv6: Off'")
        self.stub("sleep", "exit 0")
        self.stub("launchctl", '''n=$(cat "$HOME/guard-runs" 2>/dev/null || echo 0)
n=$((n + 1)); echo "$n" > "$HOME/guard-runs"
printf 'state = not running\\nruns = %s\\nlast exit code = 0\\n' "$n"''')

    def run_core(self, *args, extra_env=None):
        env = dict(self.env, **(extra_env or {}))
        return subprocess.run(
            ["/bin/bash", str(self.core), *args],
            env=env, text=True, encoding="utf-8", capture_output=True, timeout=15,
        )

    def _result_map(self, stdout: str) -> dict:
        out = {}
        for line in stdout.splitlines():
            if "=" in line and not line.startswith("#"):
                k, v = line.split("=", 1)
                out[k] = v
        return out

    def test_clash_verge_strict_global_and_tun_matrix(self):
        clash_dir = self.home / "Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
        clash_dir.mkdir(parents=True)
        state = {
            "mode": "global",
            "rules": _clash_verge_pinned_rules(),
            "proxies": {
                "proxies": {
                    "GLOBAL": {"type": "Selector", "now": "MyGroup", "all": ["MyGroup"]},
                    "MyGroup": {"type": "Selector", "now": "Node", "all": ["Node"]},
                    "Node": {"type": "Trojan", "udp": True},
                }
            },
        }
        with _TcpControllerServer(state) as srv:
            (clash_dir / "clash-verge.yaml").write_text(
                f'external-controller: "127.0.0.1:{srv.port}"\n', encoding="utf-8"
            )

            # global + valid GLOBAL node + single TUN -> ok (15 check lines)
            detail = self.run_core("checkdetail")
            self.assertEqual(detail.returncode, 0, detail.stdout + detail.stderr)
            rows = self._result_map(detail.stdout)
            self.assertEqual(tuple(rows.keys()), ALL_15_KEYS)
            self.assertEqual(rows["全局规则TUN"], "ok:全局模式+TUN已接管")
            chk = self.run_core("check")
            self.assertEqual(chk.returncode, 0, chk.stdout + chk.stderr)

            # rule mode even with pinned rules -> fail
            state["mode"] = "rule"
            detail = self.run_core("checkdetail")
            rows = self._result_map(detail.stdout)
            self.assertEqual(rows["规则置顶"], "ok")
            self.assertEqual(rows["全局规则TUN"], "fail:当前为 rule 模式，要求 global 全局模式")
            chk = self.run_core("check")
            self.assertNotEqual(chk.returncode, 0)
            self.assertIn("全局规则TUN:当前为 rule 模式", chk.stdout)

            # direct mode -> fail
            state["mode"] = "direct"
            self.assertEqual(
                self._result_map(self.run_core("checkdetail").stdout)["全局规则TUN"],
                "fail:当前为 direct 模式，要求 global 全局模式",
            )

            # global + GLOBAL pointing to Direct -> fail
            state["mode"] = "global"
            state["proxies"]["proxies"]["Node"] = {"type": "Direct", "udp": True}
            self.assertIn(
                "全局模式：GLOBAL 未选择代理节点",
                self._result_map(self.run_core("checkdetail").stdout)["全局规则TUN"],
            )
            self.assertNotEqual(self.run_core("check").returncode, 0)

            # global + valid node + TUN offline -> fail
            state["proxies"]["proxies"]["Node"] = {"type": "Trojan", "udp": True}
            self.stub("ifconfig", "echo 'inet 127.0.0.1'")
            self.assertEqual(
                self._result_map(self.run_core("checkdetail").stdout)["全局规则TUN"],
                "fail:TUN未在线(流量未接管)",
            )

            # global + valid node + multiple TUNs -> fail
            self.stub("ifconfig", "printf 'inet 198.18.0.1\\ninet 198.18.0.2\\n'")
            self.assertEqual(
                self._result_map(self.run_core("checkdetail").stdout)["全局规则TUN"],
                "fail:检测到多个TUN网卡冲突(2个)",
            )

            # global + valid node + single TUN + conflicting second client -> fail
            self.stub("ifconfig", "echo 'utun4: inet 198.18.0.1'")
            self.process_paths.write_text(
                "100\t/usr/local/bin/verge-mihomo\n101\t/usr/local/bin/FlClashCore\n",
                encoding="utf-8",
            )
            self.assertIn(
                "fail:多代理冲突",
                self._result_map(self.run_core("checkdetail").stdout)["全局规则TUN"],
            )

            # global + proxy dead -> fail
            self.process_paths.write_text("100\t/usr/bin/other\n", encoding="utf-8")
            self.assertEqual(
                self._result_map(self.run_core("checkdetail").stdout)["全局规则TUN"],
                "fail:Clash Verge 未运行(无法确认全局模式)",
            )

            # global + controller unreachable -> fail
            self.process_paths.write_text("100\t/usr/local/bin/verge-mihomo\n", encoding="utf-8")
        self.assertEqual(
            self._result_map(self.run_core("checkdetail").stdout)["全局规则TUN"],
            "fail:当前为 未知 模式，要求 global 全局模式",
        )

    def test_tag_and_flclash_strict_global_gate(self):
        self._install_core("tag")
        self.process_paths.write_text(
            "101\t/Applications/TAG.app/Contents/Resources/bin/mihomo-universal-tag-darwin\n",
            encoding="utf-8",
        )
        sock_path = self.root / "tag.sock"
        tag_state = {"mode": "rule"}
        with _UnixControllerServer(sock_path, tag_state):
            extra = {"TAG_SOCKET_PATH": str(sock_path)}
            self.assertEqual(
                self._result_map(self.run_core("checkdetail", extra_env=extra).stdout)["全局规则TUN"],
                "fail:当前为 rule 模式，要求 global 全局模式",
            )
            self.assertNotEqual(self.run_core("check", extra_env=extra).returncode, 0)
            tag_state["mode"] = "global"
            self.assertEqual(
                self._result_map(self.run_core("checkdetail", extra_env=extra).stdout)["全局规则TUN"],
                "ok:全局模式+TUN已接管",
            )
            self.assertEqual(self.run_core("check", extra_env=extra).returncode, 0)
        self.assertEqual(
            self._result_map(self.run_core("checkdetail", extra_env={"TAG_SOCKET_PATH": str(sock_path)}).stdout)["全局规则TUN"],
            "fail:无法确认 TAG 运行模式，要求 global 全局模式",
        )

        self._install_core("flclash")
        self.process_paths.write_text("102\t/usr/local/bin/FlClashCore\n", encoding="utf-8")
        fc_dir = self.home / "Library/Application Support/com.follow.clash"
        fc_dir.mkdir(parents=True)
        # No mode config -> fail closed
        self.assertEqual(
            self._result_map(self.run_core("checkdetail").stdout)["全局规则TUN"],
            "fail:无法确认 FlClash 运行模式，要求 global 全局模式",
        )
        (fc_dir / "config.yaml").write_text("mode: rule\n", encoding="utf-8")
        self.assertEqual(
            self._result_map(self.run_core("checkdetail").stdout)["全局规则TUN"],
            "fail:当前为 rule 模式，要求 global 全局模式",
        )
        (fc_dir / "config.yaml").write_text("mode: direct\n", encoding="utf-8")
        self.assertEqual(
            self._result_map(self.run_core("checkdetail").stdout)["全局规则TUN"],
            "fail:当前为 direct 模式，要求 global 全局模式",
        )
        (fc_dir / "config.yaml").write_text("mode: global\n", encoding="utf-8")
        self.assertEqual(
            self._result_map(self.run_core("checkdetail").stdout)["全局规则TUN"],
            "ok:全局模式+TUN已接管",
        )
        self.assertEqual(self.run_core("check").returncode, 0)

    def test_unsupported_clients_fail_closed_and_check_is_non_optional_and_logged(self):
        self._install_core("sing-box")
        self.process_paths.write_text("103\t/usr/local/bin/sing-box\n", encoding="utf-8")

        # Cannot disable in checks.json
        bad = self.run_core("_support", "config-set", json.dumps({"disabled": ["全局规则TUN"]}))
        self.assertNotEqual(bad.returncode, 0)

        # allowOptionalFailures cannot downgrade 全局规则TUN
        (self.base / "checks.json").write_text(
            json.dumps({"disabled": [], "allowOptionalFailures": True, "logging": True}),
            encoding="utf-8",
        )
        detail = self.run_core("checkdetail")
        self.assertEqual(detail.returncode, 0, detail.stdout + detail.stderr)
        rows = self._result_map(detail.stdout)
        self.assertEqual(rows["全局规则TUN"], "fail:sing-box 暂不支持核验全局模式，请切换支持核验的客户端")
        chk = self.run_core("check")
        self.assertNotEqual(chk.returncode, 0)
        self.assertIn("全局规则TUN:sing-box 暂不支持核验全局模式", chk.stdout)

        # Verify client log & diagnostics allowlist accept 全局规则TUN
        log = (self.home / "Library/Logs/claude-switcher/client.log").read_text(encoding="utf-8")
        self.assertIn("全局规则TUN=fail", log)
        diag = self.root / "diag.zip"
        self.assertEqual(self.run_core("_support", "export-diagnostics", str(diag)).returncode, 0)
        with zipfile.ZipFile(diag) as zf:
            recent = json.loads(zf.read("recent-status.json"))
            self.assertEqual(recent["checks"]["全局规则TUN"], "fail")


if __name__ == "__main__":
    unittest.main()
