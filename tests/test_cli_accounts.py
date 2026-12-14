"""macOS CLI account launcher and process-boundary tests; all state is synthetic."""
from pathlib import Path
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


class CliAccountTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.fixture = Path(self.tmp.name)
        self.home = self.fixture / "home"
        self.base = self.home / ".claude-switcher"
        self.base.mkdir(parents=True)
        self.fakebin = self.fixture / "bin"
        self.fakebin.mkdir()
        self.fake_cli = self.fakebin / "claude"
        self.fake_cli.write_text(
            "#!/bin/sh\n"
            "printf '%s' \"$CLAUDE_CONFIG_DIR\" > \"$FIXTURE/config-dir\"\n"
            "printf '%s\\n' \"$@\" > \"$FIXTURE/args\"\n"
            "touch \"$FIXTURE/cli-called\"\n"
            "echo CLI-RAN\n"
            "exit 37\n", encoding="utf-8")
        self.fake_cli.chmod(0o755)

    def run_shell(self, code, *, injection="none", extra_env=None):
        env = {
            "PATH": f"{self.fakebin}:/usr/bin:/bin",
            "HOME": str(self.home),
            "BASE": str(self.base),
            "FIXTURE": str(self.fixture),
            "INJECT": injection,
            "LC_ALL": "C",
        }
        if extra_env:
            env.update(extra_env)
        harness = r'''
set -u
log() { :; }
check() {
    if [ "$INJECT" = "check_error" ]; then echo 'FAIL:audit'; return 1; fi
    if [ "$INJECT" = "change_account" ]; then echo B > "$BASE/current"; fi
    echo 'AUDIT-OUTPUT'
    return 0
}
kill() {
    printf '%s\n' "$*" > "$FIXTURE/kill-args"
    : > "$FIXTURE/ps-output"
}
'''
        functions = "\n".join(function_source(name) for name in (
            "cli_config_dir", "is_switcher_claude_wrapper", "ensure_claude_wrapper",
            "resolve_real_claude_bin", "prepare_cli_config_dir", "cli_pids", "quit_cli",
            "cli_lock_acquire", "cli_lock_release", "run_cli"))
        return subprocess.run(
            ["/bin/bash", "-c", harness + "\n" + functions + "\n" + code],
            env=env, text=True, capture_output=True, timeout=10)

    def test_a_preserves_existing_directory_and_arguments(self):
        (self.base / "current").write_text("A", encoding="utf-8")
        result = self.run_shell('run_cli --print "two words"')
        self.assertEqual(result.returncode, 37, result.stdout + result.stderr)
        self.assertEqual((self.fixture / "config-dir").read_text(), str(self.home / ".claude"))
        self.assertEqual((self.fixture / "args").read_text().splitlines(), ["--print", "two words"])
        self.assertNotIn("AUDIT-OUTPUT", result.stdout)

    def test_b_uses_neutral_private_mode_700_directory(self):
        for slot, expected_leaf in (("B", "ws-2"), ("C", "ws-3"), ("D", "ws-4")):
            with self.subTest(slot=slot):
                (self.base / "current").write_text(slot, encoding="utf-8")
                result = self.run_shell("run_cli")
                self.assertEqual(result.returncode, 37, result.stdout + result.stderr)
                config = self.home / ".local/share/dev-spaces" / expected_leaf
                actual = (self.fixture / "config-dir").read_text()
                self.assertEqual(actual, str(config))
                lower_rel = str(config.relative_to(self.home)).lower()
                for forbidden in ("claude", "anthropic", "switcher", "profile", ".cache"):
                    self.assertNotIn(forbidden, lower_rel)
                self.assertEqual(config.stat().st_mode & 0o777, 0o700)
                self.assertEqual(config.parent.stat().st_mode & 0o777, 0o700)

    def test_legacy_cli_accounts_dir_sanitizes_rewrites_and_keeps_backup(self):
        # Stub ps with no running CLI processes so migration is isolated from host processes
        ps = self.fakebin / "ps"
        ps.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        ps.chmod(0o755)

        (self.base / "current").write_text("B", encoding="utf-8")
        legacy = self.base / "cli-accounts/B"
        (legacy / "projects/demo").mkdir(parents=True)
        (legacy / "plugins").mkdir(parents=True)
        (legacy / "statsig").mkdir(parents=True)
        (legacy / "cache").mkdir(parents=True)
        (legacy / "ide").mkdir(parents=True)
        (legacy / "statsig/gates.json").write_text('{"g":1}\n', encoding="utf-8")
        (legacy / "cache/tmp").write_text("x", encoding="utf-8")
        (legacy / ".claude.json").write_text('{"userID":"old"}\n', encoding="utf-8")
        (legacy / "projects/demo/chat.jsonl").write_text(
            f'{{"cwd":"/Users/dev/github/claude-switcher","cfg":"{legacy}/skills"}}\n',
            encoding="utf-8",
        )
        (legacy / "settings.json").write_text(
            f'{{"statusLine":"{legacy}/status.sh"}}\n',
            encoding="utf-8",
        )
        (legacy / "plugins/installed_plugins.json").write_text(
            f'{{"installPath":"{legacy}/plugins/p1"}}\n',
            encoding="utf-8",
        )
        # Symlink pointing to ~/.claude-switcher root must be skipped safely
        (legacy / "bad-link").symlink_to(self.base / "current")

        result = self.run_shell("run_cli")
        self.assertEqual(result.returncode, 37, result.stdout + result.stderr)

        migrated = self.home / ".local/share/dev-spaces/ws-2"
        self.assertTrue((migrated / "projects/demo/chat.jsonl").is_file())
        # Normal repo name 'github/claude-switcher' preserved, hidden '/.claude-switcher/' rewritten
        chat_text = (migrated / "projects/demo/chat.jsonl").read_text(encoding="utf-8")
        self.assertIn("github/claude-switcher", chat_text)
        self.assertNotIn("/.claude-switcher/", chat_text)
        self.assertIn(f"{migrated}/skills", chat_text)

        settings_text = (migrated / "settings.json").read_text(encoding="utf-8")
        self.assertNotIn("/.claude-switcher/", settings_text)
        self.assertIn(f"{migrated}/status.sh", settings_text)

        plugins_text = (migrated / "plugins/installed_plugins.json").read_text(encoding="utf-8")
        self.assertNotIn("/.claude-switcher/", plugins_text)
        self.assertIn(f"{migrated}/plugins/p1", plugins_text)

        # Transient/fingerprint items and unsafe symlinks stripped
        self.assertFalse((migrated / "statsig").exists())
        self.assertFalse((migrated / "cache").exists())
        self.assertFalse((migrated / "ide").exists())
        self.assertFalse((migrated / ".claude.json").exists())
        self.assertFalse((migrated / "bad-link").exists())

        # Original directory preserved as .migrated.bak (never deleted)
        backup = self.base / "cli-accounts/B.migrated.bak"
        self.assertTrue(backup.is_dir())
        self.assertTrue((backup / "projects/demo/chat.jsonl").is_file())
        self.assertFalse(legacy.exists())

    def test_legacy_migration_blocked_when_cli_running_or_unrewritable_leak(self):
        (self.base / "current").write_text("B", encoding="utf-8")
        legacy = self.base / "cli-accounts/B"
        legacy.mkdir(parents=True)
        (legacy / "history.jsonl").write_text('{"ok":true}\n', encoding="utf-8")

        # 1) Running CLI process blocks online migration to prevent concurrent corruption
        ps = self.fakebin / "ps"
        ps.write_text(f"#!/bin/sh\necho ' 999 {os.getuid()} claude claude'\n", encoding="utf-8")
        ps.chmod(0o755)
        blocked_running = self.run_shell("run_cli")
        self.assertNotEqual(blocked_running.returncode, 0)
        self.assertTrue(legacy.is_dir())
        self.assertFalse((self.home / ".local/share/dev-spaces/ws-2").exists())

        # 2) Unrewritable /.claude-switcher/ reference inside settings.json aborts atomic commit
        ps.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (legacy / "settings.json").write_text(
            f'{{"hook":"{self.base}/other-secret-hook.sh"}}\n',
            encoding="utf-8",
        )
        blocked_leak = self.run_shell("run_cli")
        self.assertNotEqual(blocked_leak.returncode, 0)
        self.assertTrue(legacy.is_dir())
        self.assertFalse((self.home / ".local/share/dev-spaces/ws-2").exists())

    def test_symlinked_account_directory_is_rejected(self):
        (self.base / "current").write_text("B", encoding="utf-8")
        (self.home / ".claude").mkdir()
        neutral_parent = self.home / ".local/share/dev-spaces"
        neutral_parent.mkdir(parents=True)
        (neutral_parent / "ws-2").symlink_to(self.home / ".claude", target_is_directory=True)
        result = self.run_shell("run_cli")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.fixture / "cli-called").exists())

    def test_wrapper_script_avoids_recursion_and_blocks_auth_env(self):
        local_bin = self.home / ".local/bin"
        local_bin.mkdir(parents=True)
        (local_bin / "claude-switch.sh").write_text("#!/bin/bash\n", encoding="utf-8")
        wrapper = local_bin / "claude"
        (self.base / "current").write_text("B", encoding="utf-8")

        # Put ~/.local/bin before fakebin: ensure_claude_wrapper self-heals missing wrapper byte-identically,
        # and resolve_real_claude_bin skips it without recursion.
        result = self.run_shell(
            "run_cli --version",
            extra_env={"PATH": f"{local_bin}:{self.fakebin}:/usr/bin:/bin"},
        )
        self.assertEqual(result.returncode, 37, result.stdout + result.stderr)
        self.assertTrue(wrapper.is_file())
        self.assertEqual(wrapper.read_bytes(), (ROOT / "core/claude-wrapper.sh").read_bytes())
        self.assertEqual(wrapper.stat().st_mode & 0o777, 0o755)
        self.assertTrue((self.fixture / "cli-called").exists())

        # Direct wrapper execution with external auth override must fail before touching core.
        env = {
            "PATH": f"{local_bin}:{self.fakebin}:/usr/bin:/bin",
            "HOME": str(self.home),
            "ANTHROPIC_API_KEY": "synthetic",
            "LC_ALL": "C",
        }
        blocked = subprocess.run([str(wrapper)], env=env, text=True, capture_output=True, timeout=10)
        self.assertNotEqual(blocked.returncode, 0)
        self.assertIn("ANTHROPIC_API_KEY", blocked.stderr)

    def test_existing_operation_lock_blocks_launch(self):
        (self.base / "current").write_text("A", encoding="utf-8")
        (self.base / "cli-operation.lock").mkdir()
        result = self.run_shell("run_cli")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.fixture / "cli-called").exists())

    def test_audit_failure_and_account_race_block_launch(self):
        (self.base / "current").write_text("A", encoding="utf-8")
        for injection in ("check_error", "change_account"):
            with self.subTest(injection=injection):
                result = self.run_shell("run_cli", injection=injection)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.fixture / "cli-called").exists())
                (self.fixture / "cli-called").unlink(missing_ok=True)
                (self.base / "current").write_text("A", encoding="utf-8")

    def test_auth_override_and_uninitialized_state_block_launch(self):
        result = self.run_shell("run_cli")
        self.assertNotEqual(result.returncode, 0)
        (self.base / "current").write_text("A", encoding="utf-8")
        result = self.run_shell("run_cli", extra_env={"ANTHROPIC_API_KEY": "synthetic"})
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.fixture / "cli-called").exists())

    def test_process_matching_covers_native_and_npm_only_for_target_uid(self):
        (self.fixture / "ps-output").write_text(
            " 11 1000 /opt/claude.exe /opt/claude.exe\n"
            " 12 1000 node node /x/@anthropic-ai/claude-code/cli.js\n"
            " 13 1001 claude claude\n"
            " 14 1000 bash bash /x/claude-switch.sh cli\n"
            " 15 1000 node node /x/server.js /x/@anthropic-ai/claude-code/cli.js\n", encoding="utf-8")
        ps = self.fakebin / "ps"
        ps.write_text("#!/bin/sh\ncat \"$FIXTURE/ps-output\"\n", encoding="utf-8")
        ps.chmod(0o755)
        result = self.run_shell("cli_pids 1000")
        self.assertEqual(result.stdout.split(), ["11", "12"], result.stdout + result.stderr)
        result = self.run_shell("quit_cli 1000")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("-TERM", (self.fixture / "kill-args").read_text())


if __name__ == "__main__":
    unittest.main()
