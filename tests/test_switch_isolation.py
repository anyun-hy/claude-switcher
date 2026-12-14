"""Isolated regression tests for account-switching anti-correlation and anti-data-loss guards."""
from pathlib import Path
import json
import os
import re
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "core/claude-switch.sh"


def function_source(name):
    match = re.search(rf"(?ms)^{re.escape(name)}\(\) \{{\n.*?^\}}", SOURCE.read_text(encoding="utf-8"))
    if match is None:
        raise AssertionError(f"missing function: {name}")
    return match.group(0)


SWITCH_FUNCTIONS = (
    "claude_desktop_processes",
    "quit_claude",
    "cli_config_dir",
    "is_switcher_claude_wrapper",
    "ensure_claude_wrapper",
    "resolve_real_claude_bin",
    "prepare_cli_config_dir",
    "write_current_slot",
    "cli_lock_acquire",
    "cli_lock_release",
    "prune_cli_versions",
    "rotate_claude_json",
    "cleanup_peripheral_caches",
    "cleanup_transient_data_caches",
    "guard_in_place_relogin",
    "dedupe_and_prune_device_identity",
    "cleanup_dot_claude_caches",
    "preflight_dot_claude_archive",
    "archive_dot_claude",
    "load_dot_claude",
    "archive_current",
    "copy_tree",
    "valid_account",
    "keep_path_safe",
    "stage_keep_paths",
    "restore_keep_paths",
    "switch_to",
)


class SwitchIsolationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.fixture = Path(self.tmp.name)
        self.home = self.fixture / "home"
        self.base = self.home / ".claude-switcher"
        self.data = self.home / "Library/Application Support/Claude"
        self.base.mkdir(parents=True)
        self.data.mkdir(parents=True)
        self.log_file = self.fixture / "switch.log"

    def run_shell(self, code, *, extra_harness="", extra_env=None):
        env = {
            "PATH": "/usr/bin:/bin",
            "HOME": str(self.home),
            "BASE": str(self.base),
            "DATA": str(self.data),
            "FIXTURE": str(self.fixture),
            "LOG_FILE": str(self.log_file),
            "CLAUDE_SWITCHER_NO_CLONE": "1",
            "CLAUDE_SWITCHER_QUIT_TIMEOUT": "1",
            "CLAUDE_SWITCHER_HELPER_GRACE": "1",
            "CLAUDE_SWITCHER_HELPER_TIMEOUT": "1",
            "LC_ALL": "C",
        }
        if extra_env:
            env.update(extra_env)
        base_harness = r'''
set -u
log() { printf '%s\n' "$*" >> "$LOG_FILE"; }
open() { printf '%s\n' "$*" >> "$FIXTURE/open-calls"; }
cli_pids() { return 0; }
quit_cli() { return 0; }
macos_process_paths() { return 0; }
'''
        functions = "\n".join(function_source(name) for name in SWITCH_FUNCTIONS)
        script = base_harness + "\n" + functions + "\n" + extra_harness + "\n" + code
        return subprocess.run(
            ["/bin/bash", "-c", script],
            env=env,
            text=True,
            capture_output=True,
            timeout=15,
        )

    def test_claude_json_rotation_and_cache_purge_across_slots(self):
        root_json = self.home / ".claude.json"
        uid_a = "a" * 64
        mid_a = "b" * 64
        root_json.write_text(json.dumps({
            "theme": "dark",
            "oauthAccount": {"emailAddress": "a@example.test"},
            "userID": uid_a,
            "machineID": mid_a,
            "firstStartTime": "2026-01-01T00:00:00Z",
            "accountUuid": "11111111-1111-1111-1111-111111111111",
            "organizationUuid": "22222222-2222-2222-2222-222222222222",
            "claudeAiOauth": {"expiresAt": 12345},
            "remoteControlMachineId": "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            "projects": {"/Users/dev/proj-a": {"allowedTools": []}},
            "seenNotifications": {"n1": 1},
            "grantLinksNoted": ["x"],
            "opusProMigrationComplete": True,
            "opusProMigrationTimestamp": 1730000000123,
            "sonnet1m45MigrationComplete": True,
            "hasResetAutoModeOptInForDefaultOffer": True,
            "pluginUsage": {"plugin-a": {"count": 5, "lastUsed": 1730000000}},
            "cachedExperimentData": {"e": 1},
            "passesEligibilityCache": {"p": 1},
            "clientDataCacheSlots": {"s": 1},
            "groveConfigCache": {"g": 1},
            "cachedFeatureFlagsAt": 123,
            "cachedStatsigGates": {"gate1": True},
            "cachedGrowthBookFeatures": {"feat1": "A"},
            "cachedGrowthBookFeaturesV2": {"feat2": "A"},
            "cachedFeatureFlags": {"ff": True},
            "cachedFeatureFlagsExtra": {"ff2": True},
            "orgModelDefaultCache": {"org": "claude"},
        }), encoding="utf-8")
        (self.base / "current").write_text("A\n", encoding="utf-8")
        (self.data / "config.json").write_text(json.dumps({
            "lastKnownAccountUuid": "11111111-1111-1111-1111-111111111111"
        }), encoding="utf-8")

        # Switch A -> B (brand new slot B)
        res = self.run_shell("switch_to B")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual((self.base / "current").read_text().strip(), "B")

        b_data = json.loads(root_json.read_text(encoding="utf-8"))
        self.assertEqual(b_data.get("theme"), "dark")
        self.assertNotIn("oauthAccount", b_data)
        self.assertNotIn("accountUuid", b_data)
        self.assertNotIn("organizationUuid", b_data)
        self.assertNotIn("claudeAiOauth", b_data)
        self.assertNotIn("cachedStatsigGates", b_data)
        self.assertNotIn("cachedGrowthBookFeatures", b_data)
        self.assertNotIn("cachedGrowthBookFeaturesV2", b_data)
        self.assertNotIn("cachedFeatureFlags", b_data)
        self.assertNotIn("cachedFeatureFlagsExtra", b_data)
        self.assertNotIn("orgModelDefaultCache", b_data)
        for gone in ("projects", "seenNotifications", "grantLinksNoted",
                     "opusProMigrationComplete", "opusProMigrationTimestamp",
                     "sonnet1m45MigrationComplete", "hasResetAutoModeOptInForDefaultOffer",
                     "pluginUsage", "cachedExperimentData",
                     "passesEligibilityCache", "clientDataCacheSlots", "groveConfigCache",
                     "cachedFeatureFlagsAt"):
            self.assertNotIn(gone, b_data)
        self.assertRegex(b_data["remoteControlMachineId"],
                         r"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
        self.assertNotEqual(b_data["remoteControlMachineId"], "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
        self.assertRegex(b_data["userID"], r"^[0-9a-f]{64}$")
        self.assertRegex(b_data["machineID"], r"^[0-9a-f]{64}$")
        self.assertNotEqual(b_data["userID"], uid_a)
        self.assertNotEqual(b_data["machineID"], mid_a)
        self.assertEqual((self.base / "identities/A.json").stat().st_mode & 0o777, 0o600)
        self.assertEqual(root_json.stat().st_mode & 0o777, 0o600)

        # Switch B -> A: restores A identity keys
        res2 = self.run_shell("switch_to A")
        self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
        a_restored = json.loads(root_json.read_text(encoding="utf-8"))
        self.assertEqual(a_restored["userID"], uid_a)
        self.assertEqual(a_restored["machineID"], mid_a)
        self.assertEqual(a_restored["oauthAccount"], {"emailAddress": "a@example.test"})
        self.assertEqual(a_restored["accountUuid"], "11111111-1111-1111-1111-111111111111")
        self.assertEqual(a_restored["remoteControlMachineId"], "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
        self.assertEqual(a_restored["projects"], {"/Users/dev/proj-a": {"allowedTools": []}})
        self.assertEqual(a_restored["seenNotifications"], {"n1": 1})
        self.assertEqual(a_restored["opusProMigrationTimestamp"], 1730000000123)
        self.assertEqual(a_restored["pluginUsage"], {"plugin-a": {"count": 5, "lastUsed": 1730000000}})
        self.assertNotIn("cachedExperimentData", a_restored)
        self.assertNotIn("passesEligibilityCache", a_restored)

    def test_peripheral_http_and_transient_caches_cleaned_on_switch(self):
        http_dir = self.home / "Library/HTTPStorages/com.anthropic.claudefordesktop"
        http_bin = self.home / "Library/HTTPStorages/com.anthropic.claudefordesktop.binarycookies"
        cookies_bin = self.home / "Library/Cookies/com.anthropic.claudefordesktop.binarycookies"
        http_dir.mkdir(parents=True)
        (http_dir / "httpstorages.sqlite").write_text("stale", encoding="utf-8")
        http_bin.write_text("stale", encoding="utf-8")
        cookies_bin.parent.mkdir(parents=True)
        cookies_bin.write_text("stale", encoding="utf-8")
        nsurl_cache = self.home / "Library/Caches/com.anthropic.claudefordesktop"
        shipit = self.home / "Library/Caches/com.anthropic.claudefordesktop.ShipIt"
        nsurl_cache.mkdir(parents=True)
        (nsurl_cache / "Cache.db").write_text("stale", encoding="utf-8")
        shipit.mkdir(parents=True)
        (shipit / "update.plist").write_text("keep", encoding="utf-8")

        (self.base / "current").write_text("A\n", encoding="utf-8")
        (self.data / "Local Storage").mkdir()
        (self.data / "Local Storage/keep.ldb").write_text("session", encoding="utf-8")
        for transient in ("Cache", "Code Cache", "GPUCache", "Service Worker"):
            (self.data / transient).mkdir()
            (self.data / transient / "etag").write_text("stale", encoding="utf-8")
        (self.data / "Network Persistent State").write_text("stale", encoding="utf-8")

        b_arch = self.base / "accounts/B"
        b_arch.mkdir(parents=True)
        (b_arch / "Cache").mkdir()
        (b_arch / "Cache/old").write_text("stale", encoding="utf-8")
        (b_arch / "IndexedDB").mkdir()
        (b_arch / "IndexedDB/keep").write_text("b-session", encoding="utf-8")

        res = self.run_shell("switch_to B")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertFalse(http_dir.exists())
        self.assertFalse(http_bin.exists())
        self.assertFalse(cookies_bin.exists())
        self.assertFalse(nsurl_cache.exists())
        self.assertTrue((shipit / "update.plist").is_file())
        self.assertFalse((self.data / "Cache").exists())
        self.assertFalse((self.data / "Network Persistent State").exists())
        self.assertTrue((self.data / "IndexedDB/keep").is_file())
        self.assertFalse((self.base / "accounts/A/Cache").exists())
        self.assertFalse((self.base / "accounts/A/Service Worker").exists())
        self.assertTrue((self.base / "accounts/A/Local Storage/keep.ldb").is_file())

    def test_in_place_relogin_guard_blocks_overwriting_archived_slot(self):
        (self.base / "current").write_text("A\n", encoding="utf-8")
        a_arch = self.base / "accounts/A"
        a_arch.mkdir(parents=True)
        (a_arch / "config.json").write_text(json.dumps({
            "lastKnownAccountUuid": "11111111-1111-1111-1111-111111111111"
        }), encoding="utf-8")
        (a_arch / "marker").write_text("old-account-A", encoding="utf-8")

        # User logged into a different account in-place while slot A was active
        (self.data / "config.json").write_text(json.dumps({
            "lastKnownAccountUuid": "99999999-9999-9999-9999-999999999999"
        }), encoding="utf-8")
        (self.data / "marker").write_text("new-account-in-place", encoding="utf-8")

        res = self.run_shell("switch_to B")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("原地换号", res.stdout + res.stderr)
        # Neither archived slot A nor live DATA was overwritten
        self.assertEqual((a_arch / "marker").read_text(), "old-account-A")
        self.assertEqual((self.data / "marker").read_text(), "new-account-in-place")
        self.assertEqual((self.base / "current").read_text().strip(), "A")

    def test_device_fingerprint_dedup_and_registry_pruning(self):
        uuid_a = "11111111-1111-1111-1111-111111111111"
        uuid_b = "22222222-2222-2222-2222-222222222222"
        (self.base / "current").write_text("A\n", encoding="utf-8")
        (self.data / "config.json").write_text(json.dumps({"lastKnownAccountUuid": uuid_a}), encoding="utf-8")
        (self.data / "ant-did").write_text("same-did-value\n", encoding="utf-8")
        (self.data / "ccd-ids.json").write_text(json.dumps({"salt": "same-salt"}), encoding="utf-8")

        b_arch = self.base / "accounts/B"
        b_arch.mkdir(parents=True)
        (b_arch / "config.json").write_text(json.dumps({"lastKnownAccountUuid": uuid_b}), encoding="utf-8")
        (b_arch / "ant-did").write_text("same-did-value\n", encoding="utf-8")
        (b_arch / "ccd-ids.json").write_text(json.dumps({"salt": "same-salt", "extra": 1}), encoding="utf-8")
        (b_arch / "ant-device-registry.json").write_text(json.dumps({
            uuid_a: {"device": "a"},
            uuid_b: {"device": "b"},
        }), encoding="utf-8")

        res = self.run_shell("switch_to B")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        # Colliding ant-did and ccd-ids.json removed from target copy
        self.assertFalse((self.data / "ant-did").exists())
        self.assertFalse((self.data / "ccd-ids.json").exists())
        # Outgoing archive A keeps its own originals untouched
        self.assertTrue((self.base / "accounts/A/ant-did").is_file())
        self.assertTrue((self.base / "accounts/A/ccd-ids.json").is_file())
        # ant-device-registry.json pruned to only uuid_b
        reg = json.loads((self.data / "ant-device-registry.json").read_text(encoding="utf-8"))
        self.assertEqual(list(reg.keys()), [uuid_b])

    def test_quit_claude_waits_for_and_terminates_helpers_or_aborts(self):
        # Case 1: Helper remains after main exits, then exits when signaled TERM
        harness_ok = r'''
STATE_FILE="$FIXTURE/proc-state"
printf 'helper\n' > "$STATE_FILE"
macos_process_paths() {
    if [ "$(cat "$STATE_FILE")" = "helper" ]; then
        printf '4242\t/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper\n'
    fi
}
ps() { printf '%s\n' "$(id -u)"; }
kill() {
    printf '%s\n' "$*" > "$FIXTURE/helper-kill"
    printf 'gone\n' > "$STATE_FILE"
}
'''
        res_ok = self.run_shell("quit_claude", extra_harness=harness_ok)
        self.assertEqual(res_ok.returncode, 0, res_ok.stdout + res_ok.stderr)
        self.assertIn("-TERM 4242", (self.fixture / "helper-kill").read_text())

        # Case 2: Stubborn helper refuses to exit -> quit_claude must fail and abort switch
        harness_stuck = r'''
macos_process_paths() {
    printf '5151\t/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper\n'
}
ps() { printf '%s\n' "$(id -u)"; }
kill() { return 0; }
'''
        (self.base / "current").write_text("A\n", encoding="utf-8")
        res_fail = self.run_shell("switch_to B", extra_harness=harness_stuck)
        self.assertNotEqual(res_fail.returncode, 0)
        self.assertEqual((self.base / "current").read_text().strip(), "A")

    def test_dot_claude_directory_isolated_and_sanitized_across_slots(self):
        dot_claude = self.home / ".claude"
        (dot_claude / "projects/proj-a").mkdir(parents=True)
        (dot_claude / "projects/proj-a/session.jsonl").write_text('{"role":"user","text":"hello A"}\n', encoding="utf-8")
        (dot_claude / "CLAUDE.md").write_text("# Account A memory\n", encoding="utf-8")
        (dot_claude / "statsig").mkdir()
        (dot_claude / "statsig/gates").write_text("stale-a", encoding="utf-8")
        (dot_claude / "cache").mkdir()
        (dot_claude / "ide").mkdir()
        (self.data / "config.json").write_text(json.dumps({
            "lastKnownAccountUuid": "11111111-1111-1111-1111-111111111111"
        }), encoding="utf-8")

        # 1) First-run adoption into slot A preserves ~/.claude work files & per-slot statsig, strips cache/ide
        res_adopt = self.run_shell("switch_to A")
        self.assertEqual(res_adopt.returncode, 0, res_adopt.stdout + res_adopt.stderr)
        self.assertEqual((self.base / "current").read_text().strip(), "A")
        self.assertTrue((dot_claude / "projects/proj-a/session.jsonl").is_file())
        self.assertTrue((dot_claude / "CLAUDE.md").is_file())
        self.assertTrue((dot_claude / "statsig/gates").is_file())
        self.assertFalse((dot_claude / "cache").exists())
        self.assertFalse((dot_claude / "ide").exists())

        # 2) Switch A -> B: ~/.claude becomes a clean 0700 empty dir for B (zero A residue, including A's statsig)
        res_to_b = self.run_shell("switch_to B")
        self.assertEqual(res_to_b.returncode, 0, res_to_b.stdout + res_to_b.stderr)
        self.assertTrue(dot_claude.is_dir())
        self.assertEqual(dot_claude.stat().st_mode & 0o777, 0o700)
        self.assertFalse((dot_claude / "projects/proj-a").exists())
        self.assertFalse((dot_claude / "CLAUDE.md").exists())
        self.assertFalse((dot_claude / "statsig").exists())
        self.assertTrue((self.base / "claude-home/A/projects/proj-a/session.jsonl").is_file())
        self.assertTrue((self.base / "claude-home/A/statsig/gates").is_file())

        # Simulate B's built-in Desktop CLI writing its own project, statsig, and transient cache into ~/.claude
        (dot_claude / "projects/proj-b").mkdir(parents=True)
        (dot_claude / "projects/proj-b/session.jsonl").write_text('{"role":"user","text":"hello B"}\n', encoding="utf-8")
        (dot_claude / "statsig").mkdir()
        (dot_claude / "statsig/b").write_text("slot-b-statsig", encoding="utf-8")
        (dot_claude / "cache").mkdir()
        (dot_claude / "cache/tmp").write_text("transient", encoding="utf-8")

        # 3) Switch B -> A: A's ~/.claude & A's statsig restored intact; B's statsig retained in B's archive while cache stripped
        res_to_a = self.run_shell("switch_to A")
        self.assertEqual(res_to_a.returncode, 0, res_to_a.stdout + res_to_a.stderr)
        self.assertTrue((dot_claude / "projects/proj-a/session.jsonl").is_file())
        self.assertTrue((dot_claude / "statsig/gates").is_file())
        self.assertFalse((dot_claude / "statsig/b").exists())
        self.assertFalse((dot_claude / "projects/proj-b").exists())
        self.assertTrue((self.base / "claude-home/B/projects/proj-b/session.jsonl").is_file())
        self.assertTrue((self.base / "claude-home/B/statsig/b").is_file())
        self.assertFalse((self.base / "claude-home/B/cache").exists())

        # 4) Pending .previous snapshot in claude-home aborts before moving DATA
        (self.base / "claude-home/A.previous").mkdir(parents=True)
        res_blocked = self.run_shell("switch_to B")
        self.assertNotEqual(res_blocked.returncode, 0)
        self.assertTrue((self.data / "config.json").is_file())
        self.assertEqual((self.base / "current").read_text().strip(), "A")


if __name__ == "__main__":
    unittest.main()
