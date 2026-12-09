"""Offline subprocess tests for the actual bundled FFmpeg installer."""
import hashlib
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

INSTALLER = Path(__file__).resolve().parents[1] / "Scripts" / "install_ffmpeg.sh"
MIRROR = "https://cdn.npmmirror.com/binaries/ffmpeg-static/b6.1.1"
UPSTREAM = "https://github.com/eugeneware/ffmpeg-static/releases/download/b6.1.1"
PAYLOAD = b"synthetic corrupted archive\n"
OLD_FILES = ("ffmpeg", "ffprobe", "ai-video-cutty-ffmpeg-static-manifest.txt",
             "finder-media-preview-ffmpeg-static-manifest.txt")


@unittest.skipUnless(shutil.which("zsh") and shutil.which("shasum"), "zsh and shasum required")
class InstallerProperties(unittest.TestCase):
    def setUp(self):
        sandbox = tempfile.TemporaryDirectory(prefix="cutty-installer-test-")
        self.addCleanup(sandbox.cleanup)
        self.root = Path(sandbox.name)
        self.home = self.root / "user home"
        self.home.mkdir()
        self.target = self.home / "local tools"
        self.bin = self.root / "shims"
        self.bin.mkdir()
        self.calls = self.root / "curl.log"
        self.shim("uname", 'case "$1" in -s) echo Darwin;; -m) echo "$TEST_ARCH";; *) exit 2;; esac')
        self.shim("sysctl", 'case "$2" in sysctl.proc_translated) echo "$TRANSLATED";; '
                  'hw.optional.arm64) echo "$ARM_HW";; *) exit 1;; esac')
        self.shim("curl", """
while [ "$#" -gt 0 ]; do
  case "$1" in
    --output) shift; destination=$1;;
    https://*) url=$1;;
  esac
  shift
done
printf '%s\\n' "$url" >> "$CALLS"
case "$url" in
  https://cdn.npmmirror.com/*) code=$MIRROR_STATUS;;
  https://github.com/*) code=$UPSTREAM_STATUS;;
  *) exit 127;;
esac
printf 'synthetic corrupted archive\\n' > "$destination"
exit "$code"
""")

    def shim(self, name, body):
        shim = self.bin / name
        shim.write_text("#!/bin/sh\nset -eu\n" + body + "\n", encoding="utf-8")
        shim.chmod(0o755)

    def environment(self, **overrides):
        env = {"HOME": str(self.home), "PATH": str(self.bin) + ":/usr/bin:/bin:/usr/sbin:/sbin",
               "AI_VIDEO_CUTTY_BIN_DIR": str(self.target), "CALLS": str(self.calls),
               "TEST_ARCH": "arm64", "TRANSLATED": "0", "ARM_HW": "0",
               "MIRROR_STATUS": "0", "UPSTREAM_STATUS": "0"}
        env.update(overrides)
        return env

    def invoke(self, *args, **overrides):
        return subprocess.run([shutil.which("zsh"), "-f", INSTALLER, *args], env=self.environment(**overrides),
                              text=True, capture_output=True, timeout=10)

    def seed_previous_install(self):
        self.target.mkdir()
        expected = {name: ("previous " + name).encode() for name in OLD_FILES}
        for name, data in expected.items():
            (self.target / name).write_bytes(data)
        return expected

    def check_previous_install(self, expected):
        self.assertEqual({name: (self.target / name).read_bytes() for name in expected}, expected)
        self.assertFalse(list(self.target.glob(".ai-video-cutty-ffmpeg-stage.*")))

    def test_architecture_selection_and_dry_run_leave_home_untouched(self):
        cases = [
            ("arm64", "0", "0", "arm64"), ("x86_64", "0", "0", "x64"),
            ("x86_64", "1", "0", "arm64"), ("x86_64", "0", "1", "arm64"),
            ("x86_64", "", "", "x64"),
        ]
        for machine, rosetta, arm, expected in cases:
            for source in ("--domestic", "--upstream"):
                with self.subTest(machine=machine, translated=rosetta, arm=arm, source=source):
                    result = self.invoke(source, "--dry-run", TEST_ARCH=machine, TRANSLATED=rosetta, ARM_HW=arm)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    for tool in ("ffmpeg", "ffprobe"):
                        self.assertIn(f"{tool}-darwin-{expected}.gz", result.stdout)
                    self.assertIn(MIRROR if source == "--domestic" else UPSTREAM, result.stdout)
                    self.assertEqual(list(self.home.iterdir()), [])
                    self.assertFalse(self.calls.exists())

    def test_unsupported_arch_aborts_before_any_side_effect(self):
        result = self.invoke(TEST_ARCH="other")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.calls.exists())
        self.assertEqual(list(self.home.iterdir()), [])

    def test_digest_failure_at_either_selected_source_keeps_previous_files(self):
        old = self.seed_previous_install()
        actual_sha = hashlib.sha256(PAYLOAD).hexdigest()
        for source, host in (("--domestic", MIRROR), ("--upstream", UPSTREAM)):
            with self.subTest(source=source):
                self.calls.unlink(missing_ok=True)
                result = self.invoke(source)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(actual_sha, result.stderr)
                self.assertEqual(self.calls.read_text().splitlines(), [host + "/ffmpeg-darwin-arm64.gz"])
                self.check_previous_install(old)

    def test_local_write_or_certificate_error_stops_at_mirror(self):
        old = self.seed_previous_install()
        for code in ("23", "60"):
            with self.subTest(code=code):
                self.calls.unlink(missing_ok=True)
                result = self.invoke(MIRROR_STATUS=code)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("curl " + code, result.stderr)
                self.assertEqual(self.calls.read_text().splitlines(), [MIRROR + "/ffmpeg-darwin-arm64.gz"])
                self.check_previous_install(old)

    def run_staged_commit(self, broken_tool=None):
        # Exercise the exact production commit/cleanup functions. Offline
        # fixtures start after verification; production digest pins stay intact.
        stage = Path(tempfile.mkdtemp(prefix=".ai-video-cutty-ffmpeg-stage.", dir=self.target))
        for name in OLD_FILES:
            path = stage / name
            if name in ("ffprobe", "ffmpeg"):
                path.write_text("#!/bin/sh\nexit %d\n" % int(name == broken_tool))
                path.chmod(0o755)
            else:
                path.write_text("new manifest " + name)
        prefix, sep, _ = INSTALLER.read_text().partition("\nif (( dry_run )); then")
        self.assertTrue(sep)
        command = prefix + '\nstage_dir="$TEST_STAGE"\nreplace_staged_files\n'
        return subprocess.run([shutil.which("zsh"), "-fc", command], env=self.environment(TEST_STAGE=str(stage)),
                              capture_output=True, text=True, timeout=10)

    def test_rename_and_failed_post_install_check_restore_previous_install(self):
        old = self.seed_previous_install()
        # One destination was previously absent. Rollback must restore absence.
        del old[OLD_FILES[-1]]
        (self.target / OLD_FILES[-1]).unlink()
        self.shim("mv", """
for arg do case "$arg" in */.ai-video-cutty-ffmpeg-stage.*/ffprobe) exit 1;; esac; done
exec /bin/mv "$@"
""")
        result = self.run_staged_commit()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("无法替换", result.stderr)
        self.check_previous_install(old)
        (self.bin / "mv").unlink()
        result = self.run_staged_commit(broken_tool="ffprobe")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("安装后的 ffprobe", result.stderr)
        self.check_previous_install(old)
        self.assertFalse((self.target / OLD_FILES[-1]).exists())
        succeeded = self.run_staged_commit()
        self.assertEqual(succeeded.returncode, 0, succeeded.stderr)
        self.assertTrue(all((self.target / name).is_file() for name in OLD_FILES))
        self.assertEqual((self.target / OLD_FILES[-1]).read_text(), "new manifest " + OLD_FILES[-1])
        self.assertFalse(list(self.target.glob(".ai-video-cutty-ffmpeg-stage.*")))

    def test_failed_restore_retains_recoverable_backup(self):
        old = self.seed_previous_install()
        self.shim("mv", """
for arg do
  case "$arg" in
    */.ai-video-cutty-ffmpeg-stage.*/ffprobe|*/.ai-video-cutty-ffmpeg-stage.*/old-ffmpeg) exit 1;;
  esac
done
exec /bin/mv "$@"
""")
        result = self.run_staged_commit()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("已保留备份", result.stderr)
        stages = list(self.target.glob(".ai-video-cutty-ffmpeg-stage.*"))
        self.assertEqual(len(stages), 1)
        self.assertEqual((stages[0] / "old-ffmpeg").read_bytes(), old["ffmpeg"])
        self.assertEqual((self.target / "ffprobe").read_bytes(), old["ffprobe"])

    def test_mirror_http_or_timeout_retries_fixed_upstream_then_stops_on_bad_digest(self):
        old = self.seed_previous_install()
        for code in ("22", "28"):
            with self.subTest(code=code):
                self.calls.unlink(missing_ok=True)
                result = self.invoke("--domestic", MIRROR_STATUS=code)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(hashlib.sha256(PAYLOAD).hexdigest(), result.stderr)
                self.assertEqual(self.calls.read_text().splitlines(),
                                 [host + "/ffmpeg-darwin-arm64.gz" for host in (MIRROR, UPSTREAM)])
                self.check_previous_install(old)


if __name__ == "__main__":
    unittest.main()
