"""Isolated regressions for 7-day IP change history and get-ip-history."""
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "core/claude-switch.sh"


class IpHistoryTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="ip-history-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.base = self.home / ".claude-switcher"
        self.home.mkdir()
        self.env = dict(
            os.environ,
            HOME=str(self.home),
            CLAUDE_SWITCHER_PYTHON=sys.executable,
            PYTHONUTF8="1",
            TZ="UTC",
        )
        self.env.pop("BASH_ENV", None)
        self.env.pop("ENV", None)

    def run_core(self, *args, stdin_text=None):
        return subprocess.run(
            ["/bin/bash", str(SOURCE), *args],
            input=stdin_text,
            env=self.env,
            text=True,
            encoding="utf-8",
            capture_output=True,
            timeout=10,
        )

    def observe(self, ip, country, timestamp, profile=None):
        payload = f"{ip}\n{country}\n{json.dumps(profile or {})}\n"
        # Pass sample via fd 3 by invoking bash wrapper cleanly.
        res = subprocess.run(
            [
                "/bin/bash",
                "-c",
                '"$1" _support observe-ip "$2" detail 3<<<"$3"',
                "obs",
                str(SOURCE),
                str(timestamp),
                payload,
            ],
            env=self.env,
            text=True,
            encoding="utf-8",
            capture_output=True,
            timeout=10,
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        return res.stdout.strip()

    def test_missing_history_returns_empty_without_creating_files(self):
        res = self.run_core("get-ip-history")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        data = json.loads(res.stdout)
        self.assertEqual(
            data,
            {"schema": 1, "retentionDays": 7, "totalChanges": 0, "events": []},
        )
        self.assertFalse((self.base / "iphistory.log").exists())
        self.assertFalse((self.base / "accounts").exists())
        self.assertFalse((self.home / "Library/Logs/claude-switcher/client.log").exists())

    def test_multi_hop_history_compaction_retention_and_48h_warning_boundary(self):
        now = 1_767_830_400  # 2026-01-08 00:00:00 UTC
        day = 24 * 60 * 60
        a, b, c = "203.0.113.10", "203.0.113.11", "198.51.100.20"
        old_ip = "192.0.2.5"

        # 9 days ago: pruned once newer samples arrive (with 1 predecessor kept).
        self.observe(old_ip, "US", now - 9 * day, {"country": "US", "city": "Boston"})
        # 5 days ago: first transition old_ip -> a (kept within 7 days).
        self.observe(a, "US", now - 5 * day, {"country": "US", "city": "Palo Alto", "asn": "AS64512", "org": "Example Fiber"})
        # Repeated same-IP samples collapse to entry + latest while merging profile.
        self.observe(a, "US", now - 4 * day - 120, {"country": "US"})
        self.observe(a, "US", now - 4 * day, {"country": "US", "city": "Palo Alto", "asn": "AS64512", "org": "Example Fiber", "type": "Cable/DSL/ISP"})
        # 3 days ago: transition a -> b (older than 48h warning, inside 7d history).
        self.observe(b, "US", now - 3 * day, {"country": "US", "city": "Mountain View", "asn": "AS64512", "org": "Example Fiber"})
        # Same IP 1 hour later + check now -> no 48h warning!
        warn_check = self.observe(b, "US", now - 3 * day + 3600, {"country": "US"})
        self.assertTrue(warn_check.startswith("warn:48小时内"))
        self.observe(b, "US", now - 2 * day - 60, {"country": "US"})
        # Now b has not changed for >48h -> ok:与上次一致
        ok_check = self.observe(b, "US", now - 3600, {"country": "US"})
        self.assertEqual(ok_check, "ok:与上次一致")
        # Transition b -> c at now - 600 (inside 48h warning!)
        last_warn = self.observe(c, "JP", now - 600, {"country": "JP", "city": "Tokyo", "asn": "AS2516", "org": "KDDI"})
        self.assertTrue(last_warn.startswith("warn:48小时内"))

        # Inspect compacted iphistory.log: each contiguous run keeps at most 2 rows.
        history_path = self.base / "iphistory.log"
        self.assertEqual(stat.S_IMODE(history_path.stat().st_mode), 0o600)
        sample_lines = [
            line for line in history_path.read_text(encoding="utf-8").splitlines()
            if not line.startswith("#")
        ]
        # old_ip(predecessor, 1) + a(first+last, 2) + b(first+last, 2) + c(first, 1) = 6
        self.assertEqual(len(sample_lines), 6, sample_lines)

        res = self.run_core("_support", "ip-history", str(now))
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        payload = json.loads(res.stdout)
        self.assertEqual(payload["schema"], 1)
        self.assertEqual(payload["retentionDays"], 7)
        self.assertEqual(payload["totalChanges"], 3)
        events = payload["events"]
        self.assertEqual(len(events), 3)
        # Newest-first ordering: b->c, a->b, old_ip->a
        self.assertEqual((events[0]["fields"][0]["before"], events[0]["fields"][0]["after"]), (b, c))
        self.assertEqual(events[0]["timestamp"], now - 600)
        self.assertEqual((events[1]["fields"][0]["before"], events[1]["fields"][0]["after"]), (a, b))
        self.assertEqual(events[1]["timestamp"], now - 3 * day)
        self.assertEqual((events[2]["fields"][0]["before"], events[2]["fields"][0]["after"]), (old_ip, a))
        self.assertEqual(events[2]["timestamp"], now - 5 * day)

        # Ensure diagnostics & client log contain no historical IPs.
        diag = self.root / "diag.zip"
        self.assertEqual(self.run_core("_support", "export-diagnostics", str(diag)).returncode, 0)
        with zipfile.ZipFile(diag) as archive:
            blob = b"".join(archive.read(name) for name in archive.namelist())
        for ip in (old_ip, a, b, c):
            self.assertNotIn(ip.encode("utf-8"), blob)

    def test_history_caps_at_30_events_and_reports_total_count(self):
        self.base.mkdir(parents=True, exist_ok=True, mode=0o700)
        now = 1_767_830_400
        lines = []
        for idx in range(35):
            lines.append(f"203.0.113.{idx + 1} {now - (35 - idx) * 60}\n")
        (self.base / "iphistory.log").write_text("".join(lines), encoding="utf-8")
        res = self.run_core("_support", "ip-history", str(now))
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        payload = json.loads(res.stdout)
        self.assertEqual(payload["totalChanges"], 34)
        self.assertEqual(len(payload["events"]), 30)
        self.assertEqual(payload["events"][0]["fields"][0]["after"], "203.0.113.35")

    def test_symlinked_history_fails_closed(self):
        self.base.mkdir(parents=True, exist_ok=True, mode=0o700)
        target = self.root / "outside.log"
        target.write_text("203.0.113.1 1767830000\n203.0.113.2 1767830100\n", encoding="utf-8")
        (self.base / "iphistory.log").symlink_to(target)
        res = self.run_core("get-ip-history")
        self.assertNotEqual(res.returncode, 0)


if __name__ == "__main__":
    unittest.main()
