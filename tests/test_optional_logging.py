"""Optional checks and privacy-safe client diagnostics, using isolated fixtures only."""
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile

from macos_process_fixture import with_process_paths

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "core/claude-switch.sh"
OPTIONAL = ("IP一致", "DNS", "WebRTC", "客户端语言", "ASN属性", "生态可达性")


class OptionalLoggingTests(unittest.TestCase):
    def setUp(self):
        (ROOT / "_trash").mkdir(exist_ok=True)
        self.tmp = tempfile.TemporaryDirectory(prefix="optional-logging-", dir=ROOT / "_trash")
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name) / "home"
        self.home.mkdir()
        self.base = self.home / ".claude-switcher"
        self.base.mkdir()
        self.settings = self.base / "checks.json"
        self.process_paths = self.home.parent / "process-paths"
        self.process_paths.touch()
        self.core = Path(self.tmp.name) / "claude-switch.sh"
        text = SOURCE.read_text(encoding="utf-8")
        text = text.replace('PROXY_MODE="clash-verge"', 'PROXY_MODE="sing-box"', 1)
        self.core.write_text(with_process_paths(text), encoding="utf-8")
        self.core.chmod(0o755)
        self.bin = Path(self.tmp.name) / "bin"
        self.bin.mkdir()
        self.calls = Path(self.tmp.name) / "calls"
        self.env = dict(os.environ, HOME=str(self.home),
                        PATH=str(self.bin) + ":/usr/bin:/bin:/usr/sbin:/sbin",
                        CLAUDE_SWITCHER_PYTHON=sys.executable, PYTHONUTF8="1",
                        TEST_PROCESS_PATHS=str(self.process_paths))
        # Non-interactive shell startup files can override PATH and bypass stubs.
        self.env.pop("BASH_ENV", None)
        self.env.pop("ENV", None)

    def support(self, *args, input_text=None):
        return subprocess.run(
            ["/bin/bash", str(self.core), "_support", *args], input=input_text,
            text=True, encoding="utf-8", capture_output=True, env=self.env, timeout=10)

    def write_settings(self, value):
        self.settings.write_text(json.dumps(value, ensure_ascii=False), encoding="utf-8")

    def stub(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\nprintf '%s\\n' '" + name + "' >>'" +
                        str(self.calls) + "'\n" + body + "\n", encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IXUSR)

    def prepare_checkdetail(self):
        self.process_paths.write_text("321\t/usr/local/bin/sing-box\n")
        self.stub("ifconfig", "echo 'inet 198.18.0.1'")
        self.stub("curl", '''case "$*" in
  *cdn-cgi/trace*) printf 'ip=203.0.113.10\\nloc=US\\n' ;;
  *ipinfo.io*) printf '{\"org\":\"Example Residential\"}' ;;
  *claude.ai*|*api.anthropic.com*) printf '200' ;;
esac''')
        self.stub("dig", "echo 198.18.0.2")
        self.stub("readlink", "echo /var/db/timezone/zoneinfo/America/New_York")
        self.stub("defaults", '''if [[ "$*" == *AppleLocale* ]]; then echo en_US; else printf '(\\n    en-US,\\n)'; fi''')
        self.stub("networksetup", "echo 'IPv6: Off'")
        self.stub("python3", "echo RESULT:203.0.113.10")
        self.stub("launchctl", "exit 1")
        names = ("ifconfig", "curl", "dig", "readlink", "defaults",
                 "networksetup", "python3", "launchctl")
        probe = subprocess.run(
            ["/bin/bash", "-c", 'for name in "$@"; do command -v "$name"; done', "probe", *names],
            text=True, capture_output=True, env=self.env, timeout=5)
        self.assertEqual(probe.returncode, 0, probe.stderr)
        self.assertEqual(probe.stdout.splitlines(), [str(self.bin / name) for name in names],
                         "检查前必须确认所有外部探测命令均指向隔离夹具")

    def prepare_ip_timeline(self):
        self.prepare_checkdetail()
        self.stub("date", 'if [ "$1" = +%s ]; then echo "$TEST_EPOCH"; else /bin/date "$@"; fi')
        self.urls = self.home.parent / "curl-urls"
        self.env["TEST_CURL_URLS"] = str(self.urls)
        self.stub("curl", r'''printf '%s\n' "${!#}" >> "$TEST_CURL_URLS"
case "$*" in
  *cdn-cgi/trace*) printf 'ip=%s\nloc=%s\n' "$TEST_EXIT_IP" "${TEST_EXIT_COUNTRY:-US}" ;;
  *ipapi.co*) printf '%s' "$TEST_IPAPI" ;;
  *ipinfo.io*) printf '%s' "$TEST_IPINFO" ;;
  *peeringdb.com*) printf '%s' "$TEST_PEERING" ;;
  *stat.ripe.net*) if [ "$(cat)" = "$TEST_EXIT_IP" ]; then printf '%s' "$TEST_RIPE"; fi ;;
  *speed.cloudflare.com/meta*) printf '%s' "${TEST_CF_META:-}" ;;
  *api.db-ip.com/v2/free/self*) printf '%s' "${TEST_DBIP:-}" ;;
  *claude.ai*|*api.anthropic.com*) printf '200' ;;
esac''')
        self.stub("python3", 'printf "RESULT:%s\n" "$TEST_EXIT_IP"')

    def run_ip_audit(self, command, addr, when, country="US", ipapi=None, ipinfo=None, networks=(), *, app=False, route=None, cf_meta=None, dbip=None):
        env = dict(self.env, TEST_EXIT_IP=addr, TEST_EPOCH=str(when), TEST_EXIT_COUNTRY=country, TZ="UTC",
                   TEST_IPAPI=json.dumps(ipapi), TEST_IPINFO=json.dumps(ipinfo),
                   TEST_PEERING=json.dumps({"data": list(networks)}),
                   TEST_RIPE=json.dumps(route),
                   TEST_CF_META=json.dumps(cf_meta) if cf_meta is not None else "",
                   TEST_DBIP=json.dumps(dbip) if dbip is not None else "",
                   CLAUDE_SWITCHER_IP_COMPARISON="1" if app else "0")
        return subprocess.run(["/bin/bash", str(self.core), command], env=env,
                              text=True, capture_output=True, timeout=10)

    def ip_warning(self, output):
        row = next(line for line in output.splitlines() if line.startswith("IP一致=warn:"))
        return row.split("\t")

    def ip_event(self, output):
        events = [line.split("=", 1)[1] for line in output.splitlines() if line.startswith("#IP变化=")]
        self.assertEqual(len(events), 1)
        return json.loads(events[0])

    def test_settings_validate_allowlist_and_booleans(self):
        for value in ({"disabled": ["出口IP"]}, {"disabled": ["保镖"]},
                      {"disabled": ["unknown"]}, {"allowOptionalFailures": "yes"},
                      {"logging": 1}, {"unknown": True}, {"disabled": "DNS"}):
            with self.subTest(value=value):
                self.write_settings(value)
                run = self.support("config")
                self.assertNotEqual(run.returncode, 0)
                self.assertNotIn("203.0.113", run.stdout + run.stderr)

    def test_config_set_is_atomic_and_normalizes_optional_names(self):
        run = self.support("config-set", json.dumps(
            {"disabled": ["DNS"], "allowOptionalFailures": True, "logging": False}))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(json.loads(self.settings.read_text(encoding="utf-8")),
                         {"disabled": ["DNS"], "allowOptionalFailures": True, "logging": False})
        self.assertEqual(stat.S_IMODE(self.settings.stat().st_mode), 0o600)
        run = self.support("config")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("DNS", run.stdout)
        self.assertIn("allowOptionalFailures=1", run.stdout)
        self.assertIn("logging=0", run.stdout)

    def test_disabled_checks_skip_probes_and_never_report_ok(self):
        self.prepare_checkdetail()
        self.write_settings({"disabled": ["DNS", "WebRTC", "ASN属性", "生态可达性"],
                             "allowOptionalFailures": False, "logging": True})
        run = subprocess.run(["/bin/bash", str(self.core), "checkdetail"],
                             text=True, capture_output=True, env=self.env, timeout=10)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        for name in ("DNS", "WebRTC", "ASN属性", "生态可达性"):
            self.assertIn(name + "=skip:用户已禁用", run.stdout)
        calls = self.calls.read_text(encoding="utf-8") if self.calls.exists() else ""
        self.assertNotIn("python3", calls)
        self.assertEqual(len(re.findall(r"(?m)^dig$", calls)), 3,
                         "三次 dig 应全部来自不可关闭的规则置顶检查")
        curl_count = len(re.findall(r"(?m)^curl$", calls))
        self.assertEqual(curl_count, 1, "禁用 ASN 与生态检查后只应探测出口")

    def test_checkdetail_reports_success_details_and_preserves_first_record(self):
        self.prepare_checkdetail()
        command = ["/bin/bash", str(self.core), "checkdetail"]
        first = subprocess.run(command, text=True, capture_output=True, env=self.env, timeout=10)
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        for line in ("TUN网卡=ok:检测通过", "IP一致=ok:首次记录",
                     "时区=ok:America/New_York", "地区=ok:en_US"):
            self.assertIn(line, first.stdout.splitlines())

        second = subprocess.run(command, text=True, capture_output=True, env=self.env, timeout=10)
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertIn("IP一致=ok:与上次一致", second.stdout.splitlines())

    def test_checkdetail_preserves_failure_and_changed_ip_warnings(self):
        self.prepare_checkdetail()
        (self.base / "lastip").write_text("192.0.2.1", encoding="utf-8")
        self.stub("ifconfig", "printf ''")
        self.stub("readlink", "echo /var/db/timezone/zoneinfo/Asia/Tokyo")
        self.stub("defaults", "echo ja_JP")
        run = subprocess.run(["/bin/bash", str(self.core), "checkdetail"],
                             text=True, capture_output=True, env=self.env, timeout=10)
        lines = run.stdout.splitlines()
        self.assertIn("TUN网卡=fail:不在线", lines)
        warning, before, after, comparison = self.ip_warning(run.stdout)
        self.assertTrue(warning.startswith("IP一致=warn:48小时内出口IP有变化（最近："), warning)
        self.assertIn("变化前 IP：192.0.2.1", before)
        self.assertIn("当前 IP：203.0.113.10", after)
        self.assertIn("网段未确认", comparison)
        self.assertEqual(self.calls.read_text().splitlines().count("curl"), 3,
                         "TUN 离线时只保留原有探测，不查询 IP 属性")
        self.assertIn("时区=fail:/var/db/timezone/zoneinfo/Asia/Tokyo", lines)
        self.assertIn("地区=fail:ja_JP", lines)

    def test_existing_history_warns_after_only_one_transition(self):
        self.prepare_ip_timeline()
        (self.base / "lastip").write_text("203.0.113.10", encoding="utf-8")
        start = 1_767_225_600  # 2026-01-01 00:00:00 UTC
        (self.base / "iphistory.log").write_text(
            f"192.0.2.1 {start}\n203.0.113.10 {start + 60}\n203.0.113.10 {start + 120}\n",
            encoding="utf-8")
        run = self.run_ip_audit("checkdetail", "203.0.113.10", start + 180)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        warning, before, after, comparison = self.ip_warning(run.stdout)
        self.assertEqual(warning, "IP一致=warn:48小时内出口IP有变化（最近：01-01 00:01:00）")
        self.assertIn("变化前 IP：192.0.2.1 · 网段 未采集 · 归属地 未采集", before)
        self.assertIn("当前 IP：203.0.113.10 · 网段 未采集 · 归属地 US", after)
        self.assertIn("国家未确认", comparison)

    def test_ip_warning_survives_rechecks_and_return_until_exact_expiry(self):
        import http.server
        import socketserver
        import threading

        self.prepare_ip_timeline()
        # Use TAG with a local mock global-mode socket so the strict global+TUN gate runs end-to-end.
        sock_dir = tempfile.TemporaryDirectory(dir="/tmp", prefix="csw-opt-")
        self.addCleanup(sock_dir.cleanup)
        sock_path = Path(sock_dir.name) / "tag.sock"

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(handler):
                body = b'{"mode":"global"}' if handler.path == "/configs" else b"{}"
                handler.send_response(200 if handler.path == "/configs" else 404)
                handler.send_header("Content-Type", "application/json")
                handler.send_header("Content-Length", str(len(body)))
                handler.end_headers()
                if handler.path == "/configs":
                    handler.wfile.write(body)

            def log_message(handler, fmt, *args):
                return

        class ThreadedUnixServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
            daemon_threads = True

        httpd = ThreadedUnixServer(str(sock_path), Handler)
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        self.addCleanup(lambda: (httpd.shutdown(), httpd.server_close()))
        self.process_paths.write_text(
            "321\t/Applications/TAG.app/Contents/Resources/bin/mihomo-universal-tag-darwin\n",
            encoding="utf-8",
        )
        self.env["TAG_SOCKET_PATH"] = str(sock_path)
        guard = self.home.parent / "installed-bodyguard.sh"
        guard.write_text('MODE="tag"\nHEALTH_SCHEMA=1\n', encoding="utf-8")
        heartbeat = guard.with_name("claude-bodyguard-health")
        text = self.core.read_text(encoding="utf-8")
        text = text.replace('PROXY_MODE="sing-box"', 'PROXY_MODE="tag"', 1)
        text = text.replace("/Library/Application Support/claude-switcher/claude-bodyguard.sh", str(guard))
        self.core.write_text(text, encoding="utf-8")
        self.env["TEST_HEARTBEAT"] = str(heartbeat)
        self.stub("stat", '[ "$3" = "$TEST_HEARTBEAT" ] && echo 0:644')
        self.stub("launchctl", r"printf 'state = not running\nruns = 10\nlast exit code = 0\n'")

        def audit(command, addr, when):
            heartbeat.write_text(f"schema=1\ntime={when}\nmode=tag\nresult=ok\n", encoding="utf-8")
            run = self.run_ip_audit(command, addr, when)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            return run.stdout.splitlines()

        a, b = "203.0.113.10", "203.0.113.11"
        start = 1_767_225_600
        first_change, back = start + 60, start + 180
        window = 48 * 60 * 60
        first_warning = "48小时内出口IP有变化（最近：01-01 00:01:00）"
        return_warning = "48小时内出口IP有变化（最近：01-01 00:03:00）"

        def assert_transition(lines, warning, previous, current):
            heading, before, after, _ = self.ip_warning("\n".join(lines))
            self.assertEqual(heading, "IP一致=warn:" + warning)
            self.assertIn(f"变化前 IP：{previous}", before)
            self.assertIn(f"当前 IP：{current}", after)

        self.assertIn("IP一致=ok:首次记录", audit("checkdetail", a, start))
        assert_transition(audit("checkdetail", b, first_change), first_warning, a, b)
        self.assertIn("OK:" + b + "|注意:" + first_warning, audit("check", b, start + 120))
        assert_transition(audit("checkdetail", a, back), return_warning, b, a)
        assert_transition(audit("checkdetail", a, back + window - 2), return_warning, b, a)
        self.assertIn("OK:" + a + "|注意:" + return_warning, audit("check", a, back + window - 1))
        self.assertIn("IP一致=ok:与上次一致", audit("checkdetail", a, back + window))

    def test_ip_change_compares_saved_prefix_asn_type_and_location_privately(self):
        self.prepare_ip_timeline()
        start = 1_767_225_600
        a, b, c = "203.0.113.10", "203.0.113.11", "2001:db8:200::42"
        first = dict(ip=a, network="203.0.113.0/24", asn="AS64512", org="Example Fiber",
                     country_code="US", region="California", city="Palo Alto")
        isp = {"asn": 64512, "info_types": ["Cable/DSL/ISP"]}
        run = self.run_ip_audit("checkdetail", a, start, ipapi=first, networks=[isp])
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("ASN属性=ok:AS64512 Example Fiber · ASN 登记 Cable/DSL/ISP · 网段 203.0.113.0/24", run.stdout)

        run = self.run_ip_audit("checkdetail", b, start + 60,
                                ipapi=dict(first, ip=b, city="Mountain View"), networks=[isp])
        warning, before, after, comparison = self.ip_warning(run.stdout)
        self.assertIn("01-01 00:01:00", warning)
        self.assertIn(f"变化前 IP：{a} · 网段 203.0.113.0/24", before)
        self.assertIn("US / California / Palo Alto", before)
        self.assertIn(f"当前 IP：{b} · 网段 203.0.113.0/24", after)
        self.assertIn("US / California / Mountain View", after)
        self.assertEqual(comparison, "网段相同 · ASN 相同 · 运营组织相同 · 网络类型相同 · 国家相同 · 地区相同 · 城市变化")
        structured = self.run_ip_audit("checkdetail", b, start + 90, app=True)
        self.assertEqual(self.ip_warning(structured.stdout), [warning])
        same_subnet = self.ip_event(structured.stdout)
        self.assertEqual(same_subnet["summary"], "同网段换 IP · 城市变化")
        self.assertEqual(same_subnet["fields"][1],
                         {"key": "prefix", "before": "203.0.113.0/24 (地理库)",
                          "after": "203.0.113.0/24 (地理库)", "status": "same"})
        self.assertEqual(same_subnet["fields"][3]["status"], "same")

        third = dict(ip="2001:0db8:0200:0:0:0:0:0042", network="2001:db8:200::/48", asn="AS64513",
                     org="Example Hosting", country_code="JP", region="Tokyo", city="Shinjuku")
        run = self.run_ip_audit("checkdetail", c, start + 120, country="JP", ipapi=third,
                                networks=[{"asn": 64513, "info_type": "Content"}])
        self.assertIn(f"出口IP=fail:{c}/JP(期望US)", run.stdout)
        self.assertIn("ASN属性=warn:AS64513 Example Hosting · ASN 登记 Content · 网段 2001:db8:200::/48", run.stdout)
        warning, before, after, comparison = self.ip_warning(run.stdout)
        self.assertIn("01-01 00:02:00", warning)
        self.assertIn(f"变化前 IP：{b}", before)
        self.assertIn("AS64512 Example Fiber · 类型 Cable/DSL/ISP", before)
        self.assertIn(f"当前 IP：{c} · 网段 2001:db8:200::/48 (地理库) · 归属地 JP / Tokyo / Shinjuku", after)
        self.assertIn("AS64513 Example Hosting · 类型 Content", after)
        self.assertEqual(comparison, "网段变化 · ASN 变化 · 运营组织变化 · 网络类型变化 · 国家变化")

        # Missing metadata on consecutive checks cannot attach another IP's data or erase a good sample.
        retry = self.run_ip_audit("checkdetail", c, start + 180, country="JP")
        self.assertEqual(self.ip_warning(retry.stdout), [warning, before, after, comparison])
        # A slow audit started before a more recent sample cannot create a false change.
        stale = self.run_ip_audit("checkdetail", a, start + 150, ipapi=first, networks=[isp])
        self.assertIn("IP一致=warn:已有更新的出口IP记录，请重新检查", stale.stdout)
        self.assertEqual((self.base / "lastip").read_text().strip(), c)
        for name in ("iphistory.log", "last-check.txt"):
            self.assertEqual(stat.S_IMODE((self.base / name).stat().st_mode), 0o600)

        # Verify that the enriched check itself still exports statuses only.
        structured = self.run_ip_audit("checkdetail", c, start + 240, country="JP", app=True)
        self.assertEqual(self.ip_warning(structured.stdout), [warning])
        event = self.ip_event(structured.stdout)
        self.assertEqual(event["changedAt"], "01-01 00:02:00")
        self.assertEqual(event["summary"], "跨网段 · 国家变化 · ASN 变化")
        self.assertEqual([field["key"] for field in event["fields"]], ["ip", "prefix", "location", "asn", "org", "type"])
        self.assertEqual(event["fields"][0], {"key": "ip", "before": b, "after": c, "status": "changed"})
        self.assertEqual(event["fields"][1]["after"], "2001:db8:200::/48 (地理库)")
        self.assertEqual(event["fields"][2]["after"], "JP / Tokyo / Shinjuku")
        self.assertEqual(event["fields"][3]["after"], "AS64513")
        exported = self.home.parent / "diagnostics.zip"
        result = self.support("export-diagnostics", str(exported))
        self.assertEqual(result.returncode, 0, result.stderr)
        log = (self.home / "Library/Logs/claude-switcher/client.log").read_bytes()
        with zipfile.ZipFile(exported) as archive:
            self.assertEqual(json.loads(archive.read("recent-status.json"))["checks"]["IP一致"], "warn")
            payload = b"".join(archive.read(name) for name in archive.namelist())
        for text in (a, b, c, "2001:db8:200::/48", "203.0.113.0/24", "Example Fiber",
                     "AS64513", "Mountain View", "Shinjuku"):
            self.assertNotIn(text.encode(), payload + log)
            self.assertNotIn(text, self.urls.read_text(), "请求只查询当前来源地址与 ASN")

    def test_bgp_prefix_is_verified_and_compared_with_the_same_source(self):
        self.prepare_ip_timeline()
        start = 1_767_225_600
        route = {"status": "ok", "data": {"prefix": "203.0.113.0/24", "asns": ["64512"]}}

        def audit(last_octet, offset, response):
            ip = f"203.0.113.{last_octet}"
            profile = dict(ip=ip, network=ip + "/32", asn="AS64512", org="Example Fiber", country_code="US")
            run = self.run_ip_audit("checkdetail", ip, start + offset, ipapi=profile, route=response, app=True)
            self.assertEqual(run.returncode, 0, run.stderr)
            return run.stdout

        audit(10, 0, None)
        event = self.ip_event(audit(11, 60, route))
        self.assertTrue(event["summary"].startswith("网段来源不同"))
        self.assertEqual(event["fields"][1],
                         {"key": "prefix", "before": "203.0.113.10/32 (地理库)",
                          "after": "203.0.113.0/24 (RIPEstat BGP)", "status": "unknown"})
        output = audit(12, 120, route)
        self.assertIn("BGP 网段 203.0.113.0/24", output)
        event = self.ip_event(output)
        self.assertTrue(event["summary"].startswith("同网段换 IP"))
        self.assertEqual(event["fields"][1]["status"], "same")
        for last, data in ((13, {"prefix": "203.0.113.0/24", "asns": ["64513"]}),
                           (14, {"prefix": "198.51.100.0/24", "asns": ["64512"]})):
            with self.subTest(data=data):
                event = self.ip_event(audit(last, 120 + last, {"status": "ok", "data": data}))
                self.assertEqual(event["fields"][1]["after"], f"203.0.113.{last}/32 (地理库)")
        self.assertIn("https://stat.ripe.net/data/network-info/data.json", self.urls.read_text())
        self.assertNotIn("203.0.113", self.urls.read_text())

    def test_known_carrier_passes_with_its_actual_asn_registration(self):
        self.prepare_ip_timeline()
        start = 1_767_225_600
        before, after = "203.0.113.10", "203.0.113.11"
        profile = dict(ip=before, network="203.0.113.0/24", asn="AS2516", org="KDDI CORPORATION", country_code="JP")
        networks = [{"asn": 2516, "info_types": ["NSP"]}]
        for address, when in ((before, start), (after, start + 60)):
            run = self.run_ip_audit("checkdetail", address, when, country="JP",
                                    ipapi=dict(profile, ip=address), networks=networks, app=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn("ASN属性=ok:AS2516 KDDI CORPORATION · ASN 登记 NSP", run.stdout)
        network_type = self.ip_event(run.stdout)["fields"][-1]
        self.assertEqual(network_type, {"key": "type", "before": "NSP", "after": "NSP", "status": "same"})

    def test_metadata_rejects_another_ip_unrelated_cidr_and_unmatched_network_type(self):
        self.prepare_ip_timeline()
        start = 1_767_225_600
        a, b, c = "203.0.113.10", "192.0.2.5", "192.0.2.6"
        other = dict(ip=a, network="203.0.113.0/24", asn="AS64512", org="Unrelated Org",
                     country_code="US", city="Other City")
        run = self.run_ip_audit("checkdetail", a, start)
        self.assertEqual(run.returncode, 0, run.stderr)
        run = self.run_ip_audit("checkdetail", b, start + 60, ipapi=other, ipinfo=other)
        _, _, after, comparison = self.ip_warning(run.stdout)
        self.assertIn(f"当前 IP：{b} · 网段 未采集 · 归属地 US · ASN 未采集", after)
        self.assertIn("ASN 未确认", comparison)
        self.assertIn("ASN属性=warn:未获取", run.stdout)
        self.assertNotIn("Unrelated Org", run.stdout)
        self.assertNotIn("peeringdb.com", self.urls.read_text())

        self.urls.write_text("")
        discordant = dict(ip=c, network="203.0.113.0/24", asn="AS64515", org="Matching IP",
                          country_code="JP", region="Mismatched Region", city="Mismatched City")
        run = self.run_ip_audit("checkdetail", c, start + 120, ipapi=discordant,
                                networks=[{"asn": 64512, "info_types": ["Cable/DSL/ISP"]}])
        _, _, after, comparison = self.ip_warning(run.stdout)
        self.assertIn(f"当前 IP：{c} · 网段 未采集 · 归属地 US · ASN AS64515 Matching IP · 类型 未确认", after)
        self.assertIn("国家相同", comparison)
        self.assertNotIn("Mismatched", run.stdout)
        self.assertIn("ASN属性=warn:AS64515 Matching IP · 网络类型未确认", run.stdout)
        self.assertIn("peeringdb.com/api/net?asn=64515", self.urls.read_text())

    def test_disabled_asn_hides_saved_network_details_and_skips_lookups(self):
        self.prepare_ip_timeline()
        a, b = "203.0.113.10", "192.0.2.5"
        start = 1_767_225_600
        # The existing IPinfo endpoint is the fallback when the prefix service is unavailable.
        prior = {"ip": a, "country": "US", "city": "Palo Alto", "org": "AS64512 Example Fiber"}
        run = self.run_ip_audit("checkdetail", a, start, ipinfo=prior)
        self.assertIn("ASN属性=warn:AS64512 Example Fiber · 网络类型未确认", run.stdout)
        self.write_settings({"disabled": ["ASN属性"]})
        self.urls.write_text("")
        run = self.run_ip_audit("checkdetail", b, start + 60, country="JP")
        _, before, after, comparison = self.ip_warning(run.stdout)
        self.assertEqual(before, f"变化前 IP：{a} · 归属地 US")
        self.assertEqual(after, f"当前 IP：{b} · 归属地 JP")
        self.assertEqual(comparison, "国家变化")
        self.assertIn("ASN属性=skip:用户已禁用", run.stdout)
        structured = self.run_ip_audit("checkdetail", b, start + 120, country="JP", app=True)
        event = self.ip_event(structured.stdout)
        self.assertEqual(event["summary"], "国家变化")
        self.assertEqual([field["key"] for field in event["fields"]], ["ip", "location"])
        self.assertEqual(event["fields"][1]["before"], "US")
        self.assertNotIn("Palo Alto", structured.stdout)
        for hostname in ("ipapi.co", "ipinfo.io", "peeringdb.com", "stat.ripe.net"):
            self.assertNotIn(hostname, self.urls.read_text())

    def test_disabled_ip_consistency_still_skips_history(self):
        self.prepare_checkdetail()
        self.write_settings({"disabled": ["IP一致"]})
        run = subprocess.run(["/bin/bash", str(self.core), "checkdetail"],
                             text=True, capture_output=True,
                             env=dict(self.env, CLAUDE_SWITCHER_IP_COMPARISON="1"), timeout=10)
        self.assertIn("IP一致=skip:用户已禁用", run.stdout.splitlines())
        self.assertNotIn("#IP变化=", run.stdout)
        self.assertFalse((self.base / "lastip").exists())
        self.assertFalse((self.base / "iphistory.log").exists())

    def test_all_six_optional_names_are_accepted(self):
        self.write_settings({"disabled": list(OPTIONAL)})
        run = self.support("config")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        for name in OPTIONAL:
            self.assertIn(name, run.stdout)

    def test_client_log_has_operation_metadata_but_no_sensitive_detail(self):
        run = self.support("log", "checkdetail", "1", "123", "DNS=fail WebRTC=skip")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        log = self.home / "Library/Logs/claude-switcher/client.log"
        text = log.read_text(encoding="utf-8")
        self.assertIn("command=checkdetail", text)
        self.assertIn("exit=1", text)
        self.assertIn("duration_ms=123", text)
        self.assertIn("DNS=fail WebRTC=skip", text)
        self.assertRegex(text, r"version=")
        for secret in ("203.0.113.10", "Bearer", "token", "session", "cookie"):
            self.assertNotIn(secret, text)

    def test_log_rejects_sensitive_or_malformed_fields(self):
        for summary in ("IP=203.0.113.10", "token=abc", "session=abc", "cookie=abc",
                        "DNS=fail;rm", "DNS=unknown"):
            with self.subTest(summary=summary):
                run = self.support("log", "checkdetail", "1", "123", summary)
                self.assertNotEqual(run.returncode, 0)

    def test_logging_can_be_disabled_and_rotates(self):
        self.write_settings({"logging": False})
        self.assertEqual(self.support("log", "status", "0", "1", "").returncode, 0)
        log = self.home / "Library/Logs/claude-switcher/client.log"
        self.assertFalse(log.exists())
        self.write_settings({"logging": True})
        log.parent.mkdir(parents=True, exist_ok=True)
        log.write_text("x" * (512 * 1024), encoding="utf-8")
        self.assertEqual(self.support("log", "status", "0", "1", "").returncode, 0)
        self.assertLessEqual(log.stat().st_size, 512 * 1024)
        self.assertTrue((log.parent / "client.log.1").exists())

    def test_allow_optional_failures_warns_only_for_allowlisted_checks(self):
        self.prepare_checkdetail()
        self.write_settings({"allowOptionalFailures": True, "logging": True})
        (self.base / "lastip").write_text("192.0.2.1", encoding="utf-8")
        self.stub("curl", '''case "$*" in
  *cdn-cgi/trace*) printf 'ip=203.0.113.10\\nloc=US\\n' ;;
  *ipinfo.io*) printf '' ;;
  *claude.ai*|*api.anthropic.com*) printf '000' ;;
esac''')
        self.stub("dig", "printf ''")
        self.stub("python3", "printf ''")
        self.stub("defaults", "echo zh_CN")
        run = subprocess.run(["/bin/bash", str(self.core), "checkdetail"],
                             text=True, capture_output=True, env=self.env, timeout=10)
        for name in OPTIONAL:
            self.assertRegex(run.stdout, rf"(?m)^{re.escape(name)}=warn:")
            self.assertNotRegex(run.stdout, rf"(?m)^{re.escape(name)}=fail:")
        self.assertIn("保镖=fail:", run.stdout)

    def test_hard_security_failures_remain_blocking_when_optional_failures_allowed(self):
        self.prepare_checkdetail()
        self.write_settings({"allowOptionalFailures": True, "logging": True})
        self.process_paths.write_text("")
        self.stub("ifconfig", "printf ''")
        self.stub("curl", "printf 'ip=203.0.113.10\\nloc=CN\\n'")
        run = subprocess.run(["/bin/bash", str(self.core), "checkdetail"],
                             text=True, capture_output=True, env=self.env, timeout=10)
        for name in ("代理内核", "TUN网卡", "全局规则TUN", "出口IP", "保镖"):
            self.assertRegex(run.stdout, rf"(?m)^{re.escape(name)}=fail:")
        silent = subprocess.run(["/bin/bash", str(self.core), "check"],
                                text=True, capture_output=True, env=self.env, timeout=10)
        self.assertNotEqual(silent.returncode, 0)

    def test_invalid_config_fails_closed_for_silent_gate(self):
        self.prepare_checkdetail()
        self.write_settings({"disabled": ["出口IP"]})
        run = subprocess.run(["/bin/bash", str(self.core), "check"],
                             text=True, capture_output=True, env=self.env, timeout=10)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("检查配置无效", run.stdout)
        self.assertFalse(self.calls.exists(), "无效配置必须在任何网络探测前阻断")

    def test_checkdetail_log_discards_ip_and_other_details(self):
        self.prepare_checkdetail()
        (self.base / "lastip").write_text("192.0.2.1", encoding="utf-8")
        run = subprocess.run(["/bin/bash", str(self.core), "checkdetail"],
                             text=True, capture_output=True, env=self.env, timeout=10)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        log = (self.home / "Library/Logs/claude-switcher/client.log").read_text(encoding="utf-8")
        self.assertIn("command=checkdetail", log)
        self.assertIn("出口IP=ok", log)
        self.assertIn("IP一致=warn", log)
        self.assertIn("DNS=ok", log)
        for detail in ("192.0.2.1", "203.0.113.10", "198.18.0.2", "Example Residential", "走隧道"):
            self.assertNotIn(detail, log)

    def test_diagnostic_export_contains_only_sanitized_allowlisted_files(self):
        self.assertEqual(self.support("log", "checkdetail", "0", "8", "DNS=ok").returncode, 0)
        self.write_settings({"disabled": ["DNS"], "logging": True})
        (self.base / "last-check.txt").write_text(
            "出口IP=ok:203.0.113.10 token=secret\nIP一致=warn:变化前 IP：192.0.2.1\n", encoding="utf-8")
        (self.base / "lastip").write_text("203.0.113.10", encoding="utf-8")
        (self.base / "accounts").mkdir()
        (self.base / "accounts" / "A").mkdir()
        destination = Path(self.tmp.name) / "diagnostics.zip"
        run = self.support("export-diagnostics", str(destination))
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        with zipfile.ZipFile(destination) as archive:
            names = set(archive.namelist())
            self.assertIn("client.log", names)
            self.assertIn("checks.json", names)
            self.assertIn("environment.json", names)
            self.assertIn("recent-status.json", names)
            self.assertNotIn("last-check.txt", names)
            self.assertNotIn("lastip", names)
            self.assertFalse(any("account" in name.lower() or "clash" in name.lower() for name in names))
            self.assertEqual(json.loads(archive.read("recent-status.json"))["checks"]["IP一致"], "warn")
            payload = b"".join(archive.read(name) for name in names)
        for secret in (b"192.0.2.1", b"203.0.113.10", b"Bearer", b"token", b"session", b"cookie", b"secret"):
            self.assertNotIn(secret, payload)

    def test_subcity_enrichment_haversine_distance_and_cooldown_advice(self):
        self.prepare_ip_timeline()
        self.stub("readlink", "echo /var/db/timezone/zoneinfo/Asia/Tokyo")
        self.stub("defaults", '''if [[ "$*" == *AppleLocale* ]]; then echo ja_JP; else printf '(\\n    en-US,\\n)'; fi''')
        (self.base / "config.env").write_text(
            'PROXY_MODE="sing-box"\nCOUNTRY_TARGET="JP"\nTZ_TARGET="Asia/Tokyo"\nLOCALE_TARGET="ja_JP"\n',
            encoding="utf-8",
        )
        start = 1_767_225_600
        tokyo_a, tokyo_b, osaka, seoul = "203.0.113.10", "203.0.113.11", "198.51.100.20", "192.0.2.88"
        isp = [{"asn": 2516, "info_types": ["NSP"]}]

        # 1. Initial sample in Tokyo: deduplicates Tokyo/Tokyo and enriches Chiyoda City + postal + coords.
        r1 = self.run_ip_audit(
            "checkdetail", tokyo_a, start, country="JP",
            ipapi=dict(ip=tokyo_a, network="203.0.113.0/24", asn="AS2516", org="KDDI CORPORATION",
                       country_code="JP", region="Tokyo", city="Tokyo"),
            cf_meta=dict(clientIp=tokyo_a, country="JP", region="Tokyo", city="Tokyo",
                         postalCode="101-8656", latitude="35.6895", longitude="139.6917"),
            dbip=dict(ipAddress=tokyo_a, countryCode="JP", stateProv="Tokyo", city="Chiyoda City"),
            networks=isp, app=True,
        )
        self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)

        # 2. Same-ward PPPoE redial (< 1 km, same ASN) -> no cooldown needed.
        r2 = self.run_ip_audit(
            "checkdetail", tokyo_b, start + 60, country="JP",
            ipapi=dict(ip=tokyo_b, network="203.0.113.0/24", asn="AS2516", org="KDDI CORPORATION",
                       country_code="JP", region="Tokyo", city="Tokyo"),
            cf_meta=dict(clientIp=tokyo_b, country="JP", region="Tokyo", city="Tokyo",
                         postalCode="101-8656", latitude="35.6910", longitude="139.6930"),
            dbip=dict(ipAddress=tokyo_b, countryCode="JP", stateProv="Tokyo", city="Chiyoda City"),
            networks=isp, app=True,
        )
        ev_local = self.ip_event(r2.stdout)
        loc_field = next(f for f in ev_local["fields"] if f["key"] == "location")
        self.assertEqual(loc_field["before"], "JP / Tokyo / Chiyoda City (〒101-8656)")
        self.assertEqual(loc_field["after"], "JP / Tokyo / Chiyoda City (〒101-8656)")
        self.assertEqual(loc_field["status"], "same")
        self.assertEqual(ev_local["distance"], "< 1 km（同街区/同局端）")
        self.assertEqual(ev_local["advice"]["level"], "ok")
        self.assertIn("无需关闭等待", ev_local["advice"]["title"])

        # 3. Tokyo -> Osaka (~397 km): recommends 2h cooldown, then clears to ok after 2h elapsed.
        osaka_ipapi = dict(ip=osaka, network="198.51.100.0/24", asn="AS2516", org="KDDI CORPORATION",
                           country_code="JP", region="Osaka", city="Osaka",
                           postal="530-0001", latitude=34.6937, longitude=135.5023)
        r3 = self.run_ip_audit("checkdetail", osaka, start + 120, country="JP",
                               ipapi=osaka_ipapi, networks=isp, app=True)
        ev_osaka = self.ip_event(r3.stdout)
        self.assertRegex(ev_osaka["distance"], r"^约 39[5-9] km$")
        self.assertEqual(ev_osaka["advice"]["level"], "medium")
        self.assertIn("建议关闭静置 2 小时", ev_osaka["advice"]["title"])

        r3_after_10m = self.run_ip_audit("checkdetail", osaka, start + 120 + 600, country="JP",
                                         ipapi=osaka_ipapi, networks=isp, app=True)
        self.assertIn("1 小时 50 分钟", self.ip_event(r3_after_10m.stdout)["advice"]["detail"])

        r3_after_2h = self.run_ip_audit("checkdetail", osaka, start + 120 + 7500, country="JP",
                                        ipapi=osaka_ipapi, networks=isp, app=True)
        ev_cooled = self.ip_event(r3_after_2h.stdout)
        self.assertEqual(ev_cooled["advice"]["level"], "ok")
        self.assertIn("已满 2 小时静置", ev_cooled["advice"]["title"])

        # 4. Cross-country Osaka -> Seoul -> high risk 8-12h recommendation.
        r4 = self.run_ip_audit(
            "checkdetail", seoul, start + 8000, country="KR",
            ipapi=dict(ip=seoul, network="192.0.2.0/24", asn="AS4766", org="Korea Telecom",
                       country_code="KR", region="Seoul", city="Seoul", latitude=37.5665, longitude=126.9780),
            app=True,
        )
        ev_kr = self.ip_event(r4.stdout)
        self.assertEqual(ev_kr["advice"]["level"], "high")
        self.assertIn("8–12 小时", ev_kr["advice"]["title"])

        # 5. Coordinates, postal codes, and districts must never enter client.log or diagnostics export.
        exported = Path(self.tmp.name) / "geo-diag.zip"
        self.assertEqual(self.support("export-diagnostics", str(exported)).returncode, 0)
        log_bytes = (self.home / "Library/Logs/claude-switcher/client.log").read_bytes()
        with zipfile.ZipFile(exported) as archive:
            diag_bytes = b"".join(archive.read(name) for name in archive.namelist())
        for private_val in (b"101-8656", b"530-0001", b"Chiyoda", b"35.6895", b"139.6917"):
            self.assertNotIn(private_val, log_bytes + diag_bytes)


if __name__ == "__main__":
    unittest.main()
