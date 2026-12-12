"""Exercise Touch ID setup with isolated PAM files, never the host configuration."""
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent


class TouchIDSetupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.pam = self.root / "pam.d"
        self.pam.mkdir()
        self.sudo = self.pam / "sudo"
        self.sudo.write_text("# sudo configuration\nauth include sudo_local\nauth sufficient pam_smartcard.so\nauth required pam_opendirectory.so\n")
        self.local = self.pam / "sudo_local"
        self.log = self.root / "calls"
        self.env = dict(os.environ, TEST_UID="0", TEST_CHOWN_RESULT="0",
                        TEST_MKTEMP_RESULT="0", TEST_MV_RESULT="0", CALLS=str(self.log))
        replacements = {"/etc/pam.d": str(self.pam)}
        for name, source in {
            "/usr/bin/id": 'echo "$TEST_UID"',
            "/usr/sbin/chown": 'echo "$*" >> "$CALLS"\nexit "$TEST_CHOWN_RESULT"',
            "/usr/bin/mktemp": '''if [ "$TEST_MKTEMP_RESULT" != 0 ]; then
    echo "mktemp: $1: Operation not permitted" >&2
    exit "$TEST_MKTEMP_RESULT"
fi
exec /usr/bin/mktemp "$@"''',
            "/bin/mv": '''if [ "$TEST_MV_RESULT" != 0 ]; then
    echo "mv: Operation not permitted" >&2
    exit "$TEST_MV_RESULT"
fi
exec /bin/mv "$@"''',
        }.items():
            path = self.root / Path(name).name
            path.write_text("#!/bin/sh\n" + source + "\n")
            path.chmod(0o755)
            replacements[name] = str(path)
        source = (ROOT / "src/enable-touch-id.sh").read_text()
        for old, new in replacements.items():
            source = source.replace(old, new)
        self.script = self.root / "setup.sh"
        self.script.write_text(source)

    def run_setup(self):
        return subprocess.run(["/bin/sh", str(self.script)], env=self.env,
                              capture_output=True, text=True)

    def test_creates_local_rule_without_changing_sudo(self):
        original = self.sudo.read_bytes()
        result = self.run_setup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("auth       sufficient     pam_tid.so\n", self.local.read_text())
        self.assertEqual(stat.S_IMODE(self.local.stat().st_mode), 0o644)
        self.assertIn("root:wheel", self.log.read_text())
        self.assertEqual(self.sudo.read_bytes(), original)
        self.assertEqual(list(self.pam.glob(".stay-awake*")), [])

    def test_preserves_comments_exactly_and_is_idempotent(self):
        original = b"# existing comment\n#auth sufficient pam_tid.so\n\n# no final newline"
        self.local.write_bytes(original)
        self.assertEqual(self.run_setup().returncode, 0)
        changed = self.local.read_bytes()
        self.assertTrue(changed.endswith(original))
        self.assertEqual(self.run_setup().returncode, 0)
        self.assertEqual(self.local.read_bytes(), changed)
        self.assertEqual(len(self.log.read_text().splitlines()), 1)

    def test_already_enabled_rule_is_unchanged(self):
        original = "  auth\tsufficient\tpam_tid.so # enabled elsewhere\n"
        self.local.write_text(original)
        self.assertEqual(self.run_setup().returncode, 0)
        self.assertEqual(self.local.read_text(), original)
        self.assertFalse(self.log.exists())

    def test_refuses_custom_rules_even_if_touch_id_is_present(self):
        for original in ["auth required custom.so\n", "account required pam_permit.so\n",
                         "auth sufficient pam_tid.so\nauth required custom.so\n"]:
            with self.subTest(original=original):
                self.local.write_text(original)
                result = self.run_setup()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("custom authentication", result.stderr)
                self.assertEqual(self.local.read_text(), original)
        self.assertFalse(self.log.exists())

    def test_refuses_symlinks_including_dangling_links(self):
        target = self.root / "target"
        for exists in [False, True]:
            with self.subTest(exists=exists):
                if exists:
                    target.write_text("# untouched\n")
                self.local.symlink_to(target)
                self.assertNotEqual(self.run_setup().returncode, 0)
                self.assertTrue(self.local.is_symlink())
                if exists:
                    self.assertEqual(target.read_text(), "# untouched\n")
                else:
                    self.assertFalse(target.exists())
                self.local.unlink()

    def test_refuses_nonregular_local_path(self):
        self.local.mkdir()
        self.assertNotEqual(self.run_setup().returncode, 0)
        self.assertTrue(self.local.is_dir())

    def test_requires_active_sudo_local_include(self):
        for content in ["# auth include sudo_local\n", "auth required pam_opendirectory.so\n",
                        "auth include sudo_local_other\n"]:
            with self.subTest(content=content):
                self.sudo.write_text(content)
                self.assertNotEqual(self.run_setup().returncode, 0)
                self.assertEqual(self.sudo.read_text(), content)
                self.assertFalse(self.local.exists())

    def test_refuses_custom_main_authentication_rules(self):
        original = self.sudo.read_text() + "auth required company_policy.so\n"
        self.sudo.write_text(original)
        self.assertNotEqual(self.run_setup().returncode, 0)
        self.assertEqual(self.sudo.read_text(), original)
        self.assertFalse(self.local.exists())

    def test_nonroot_cannot_change_configuration(self):
        self.env["TEST_UID"] = "501"
        result = self.run_setup()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Administrator access", result.stderr)
        self.assertFalse(self.local.exists())

    def test_failed_install_keeps_original_and_removes_temporary_file(self):
        original = "# preserved\n"
        self.local.write_text(original)
        self.env["TEST_CHOWN_RESULT"] = "1"
        self.assertNotEqual(self.run_setup().returncode, 0)
        self.assertEqual(self.local.read_text(), original)
        self.assertEqual(list(self.pam.glob(".stay-awake*")), [])

    def test_blocked_temporary_file_explains_permission_without_changing_config(self):
        self.env["TEST_MKTEMP_RESULT"] = "1"
        sudo_original = self.sudo.read_bytes()
        for original in [None, b"# preserved configuration\n"]:
            with self.subTest(existing_local=original is not None):
                if original is not None:
                    self.local.write_bytes(original)
                result = self.run_setup()
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stderr.strip(),
                                 "macOS blocked Touch ID setup. Quit and reopen Stay Awake, retry, "
                                 "and allow its request to administer this Mac. Password approval is still available.")
                self.assertNotIn("mktemp:", result.stderr)
                self.assertNotIn(".stay-awake-touch-id", result.stderr)
                self.assertEqual(self.sudo.read_bytes(), sudo_original)
                if original is None:
                    self.assertFalse(self.local.exists())
                else:
                    self.assertEqual(self.local.read_bytes(), original)
                self.assertFalse(self.log.exists())
                self.assertEqual(list(self.pam.glob(".stay-awake*")), [])

    def test_blocked_replacement_preserves_original_and_cleans_up(self):
        original = b"# preserved configuration\n"
        self.local.write_bytes(original)
        self.env["TEST_MV_RESULT"] = "1"
        result = self.run_setup()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("allow its request to administer this Mac", result.stderr)
        self.assertIn("Password approval is still available", result.stderr)
        self.assertNotIn("mv:", result.stderr)
        self.assertEqual(self.local.read_bytes(), original)
        self.assertEqual(list(self.pam.glob(".stay-awake*")), [])


if __name__ == "__main__":
    unittest.main()
