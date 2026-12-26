"""macOS menu-bar regression tests. Only fake scripts under _trash are executed."""
from pathlib import Path
import os
import platform
import shutil
import subprocess
import tempfile
import unittest

PROJECT = Path(__file__).resolve().parents[1]
SCENARIOS = (
    "official_release_acknowledgement", "official_release_modal_guard", "official_release_window_lifecycle",
    "bettbox_client_integration", "official_release_layout",
    "bodyguard_history", "bodyguard_offline", "bodyguard_legacy", "bodyguard_not_optional",
    "network_preview_readonly", "network_level_invalidates_plan", "network_apply_and_validate",
    "network_restart_keeps_interlock", "network_failed_validation_and_rollback",
    "network_cancel_and_invalid_report", "network_layout",
    "tools_config", "tools_snapshot_password", "tools_invalid_inputs", "tools_proxy_privacy",
    "tools_mutation_reaudit", "tools_terminal_quoting", "tools_shell_isolation", "tools_layout", "dashboard_layout", "dashboard_status",
    "desktop_process_status", "desktop_quit_controls",
    "startup_once", "ip_history_sheet", "audit_success_details", "tag_client_recognized", "in_app_update_relaunch", "multi_account_status", "first_use_cd_note", "legacy_status_fallback",
    "invalid_multi_account_status", "warnings_allowed", "skipped_optional_allowed", "settings_round_trip", "local_status_refresh", "fresh_audit", "failed_check",
    "incomplete_check", "duplicate_check", "duplicate_overwrite", "empty_check",
    "unknown_check_code", "empty_check_code", "nonzero_check", "timeout_check",
    "invalid_status", "nonzero_status", "switch_note_then_failure", "empty_switch",
    "nonzero_switch", "timeout_switch", "busy_guard", "fix_guard", "failed_fix",
    "checking_allows_quit", "hide_after_success", "reopen_cancels_hide",
    "window_lifecycle", "termination_guard", "status_badge_states",
    "quit_with_claude_success", "quit_with_claude_failure", "exit_ip_monitor",
    "idle_auto_quit_settings_persistence",
    "idle_auto_quit_triggers_after_timeout_and_records_summary",
    "idle_auto_quit_resets_on_ui_interaction_and_frontmost_input",
    "idle_auto_quit_pauses_during_active_session_signals",
    "idle_auto_quit_guards_busy_timeout_cancel_and_wake",
    "nic_lock_lifecycle_and_termination",
)


@unittest.skipUnless(platform.system() == "Darwin" and shutil.which("swiftc"),
                     "SwiftUI menu-bar tests require macOS and swiftc")
class MenuBarModelTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        trash = PROJECT / "_trash"
        trash.mkdir(exist_ok=True)
        cls.build = tempfile.TemporaryDirectory(prefix="menu-bar-tests-", dir=trash)
        cls.addClassCleanup(cls.build.cleanup)
        cls.binary = Path(cls.build.name) / "MenuBarModelTests"
        result = subprocess.run(
            ["swiftc", "-parse-as-library", "-warnings-as-errors", "-D", "CLAUDE_SWITCHER_TESTS",
             "-target", f"{platform.machine()}-apple-macos13.0",
             "-module-cache-path", str(Path(cls.build.name) / "module-cache"),
             str(PROJECT / "app/main.swift"),
             str(PROJECT / "tests/MenuBarModelTests.swift"),
             "-o", str(cls.binary), "-framework", "SwiftUI", "-framework", "AppKit"],
            cwd=PROJECT, capture_output=True, text=True, timeout=180,
        )
        if result.returncode:
            raise AssertionError(result.stdout + result.stderr)


def scenario_test(name):
    def test(self):
        env = dict(os.environ)
        env.pop("BASH_ENV", None)
        result = subprocess.run(
            [str(self.binary), name], cwd=PROJECT, env=env,
            capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"PASS {name}", result.stdout)
    return test


for scenario in SCENARIOS:
    setattr(MenuBarModelTests, f"test_{scenario}", scenario_test(scenario))
