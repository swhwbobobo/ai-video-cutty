"""Offline tests for the end-user one-command installer Scripts/install.sh."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

INSTALL_SCRIPT = Path(__file__).resolve().parents[1] / "Scripts" / "install.sh"


@unittest.skipUnless(shutil.which("zsh") and shutil.which("hdiutil") and shutil.which("xattr"), "macOS tools required")
class AppInstallerTests(unittest.TestCase):
    def setUp(self):
        sandbox = tempfile.TemporaryDirectory(prefix="cutty-app-installer-test-")
        self.addCleanup(sandbox.cleanup)
        self.root = Path(sandbox.name)

    def run_installer(self, *args, env=None, piped=False):
        run_env = dict(env) if env is not None else None
        if piped:
            return subprocess.run(
                [shutil.which("zsh"), "-f", "-s", "--", *args],
                input=INSTALL_SCRIPT.read_text(encoding="utf-8"),
                text=True,
                capture_output=True,
                timeout=30,
                env=run_env,
            )
        return subprocess.run(
            [shutil.which("zsh"), "-f", str(INSTALL_SCRIPT), *args],
            text=True,
            capture_output=True,
            timeout=30,
            env=run_env,
        )

    def _build_synthetic_dmg(self, version_text="v2", ffmpeg_installer_body=None):
        stage = self.root / f"stage-{version_text}"
        if stage.exists():
            shutil.rmtree(stage)
        app = stage / "AI Video Cutty.app"
        macos = app / "Contents" / "MacOS"
        resources = app / "Contents" / "Resources"
        macos.mkdir(parents=True)
        resources.mkdir(parents=True)
        binary = macos / "MediaPreview"
        binary.write_text(f"#!/bin/sh\necho {version_text}\n", encoding="utf-8")
        binary.chmod(0o755)
        (app / "Contents" / "Info.plist").write_text("<plist/>", encoding="utf-8")
        if ffmpeg_installer_body is not None:
            script = resources / "install_ffmpeg.sh"
            script.write_text(ffmpeg_installer_body, encoding="utf-8")
            script.chmod(0o755)

        dmg = self.root / f"test-{version_text}.dmg"
        if dmg.exists():
            dmg.unlink()
        subprocess.run(
            ["hdiutil", "create", "-format", "UDZO", "-fs", "HFS+", "-volname", "AI Video Cutty",
             "-srcfolder", str(stage), str(dmg)],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        return dmg

    def test_help_dry_run_and_invalid_arguments(self):
        help_result = self.run_installer("--help")
        self.assertEqual(help_result.returncode, 0, help_result.stderr)
        self.assertIn("一键安装脚本", help_result.stdout)

        dry = self.run_installer("--dry-run", "--app-dir", str(self.root / "Apps"), "--skip-ffmpeg")
        self.assertEqual(dry.returncode, 0, dry.stderr)
        self.assertIn("演练模式", dry.stdout)
        self.assertIn("swhwbobobo/ai-video-cutty", dry.stdout)
        self.assertFalse((self.root / "Apps").exists())

        bad = self.run_installer("--unknown-option")
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("不认识的参数", bad.stderr)

    def test_local_dmg_installs_strips_quarantine_and_replaces_existing_cleanly(self):
        # Build a tiny synthetic app bundle and package it into a real DMG.
        stage = self.root / "stage"
        app = stage / "AI Video Cutty.app"
        macos = app / "Contents" / "MacOS"
        macos.mkdir(parents=True)
        binary = macos / "MediaPreview"
        binary.write_text("#!/bin/sh\necho v2\n", encoding="utf-8")
        binary.chmod(0o755)
        (app / "Contents" / "Info.plist").write_text("<plist/>", encoding="utf-8")

        dmg = self.root / "test.dmg"
        subprocess.run(
            ["hdiutil", "create", "-format", "UDZO", "-fs", "HFS+", "-volname", "AI Video Cutty",
             "-srcfolder", str(stage), str(dmg)],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        # Simulate a browser-downloaded DMG carrying macOS Gatekeeper quarantine.
        subprocess.run(
            ["xattr", "-w", "com.apple.quarantine", "0081;66000000;Safari;00000000-0000-0000-0000-000000000000", str(dmg)],
            check=True,
        )

        app_dir = self.root / "Applications"
        # Seed a previous installation to verify atomic replacement leaves no leftover backup.
        old_app = app_dir / "AI Video Cutty.app"
        (old_app / "Contents" / "MacOS").mkdir(parents=True)
        (old_app / "Contents" / "MacOS" / "MediaPreview").write_text("#!/bin/sh\necho v1\n", encoding="utf-8")

        result = self.run_installer("--dmg", str(dmg), "--app-dir", str(app_dir), "--skip-ffmpeg", "--no-launch")
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)

        installed_bin = app_dir / "AI Video Cutty.app" / "Contents" / "MacOS" / "MediaPreview"
        self.assertTrue(installed_bin.is_file())
        self.assertIn("v2", installed_bin.read_text(encoding="utf-8"))

        # Verify com.apple.quarantine is absent on the installed app.
        attrs = subprocess.run(
            ["xattr", "-r", str(app_dir / "AI Video Cutty.app")],
            text=True,
            capture_output=True,
            check=True,
        ).stdout
        self.assertNotIn("com.apple.quarantine", attrs)

        # No hidden staging/backup directories left behind.
        self.assertEqual([p.name for p in app_dir.iterdir()], ["AI Video Cutty.app"])

    def test_corrupt_dmg_reports_hdiutil_error_detail(self):
        bad_dmg = self.root / "corrupt.dmg"
        bad_dmg.write_text("<html>404 Not Found</html>", encoding="utf-8")
        result = self.run_installer("--dmg", str(bad_dmg), "--app-dir", str(self.root / "Apps"), "--skip-ffmpeg", "--no-launch")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("无法打开 DMG 安装包：", result.stderr)
        # Error output must contain concrete hdiutil detail rather than a generic silent failure.
        detail = result.stderr.split("无法打开 DMG 安装包：", 1)[1].strip()
        self.assertTrue(detail and detail != "请确认安装包完整后重试", f"Expected hdiutil error detail, got: {result.stderr!r}")

    def test_piped_install_runs_bundled_ffmpeg_once_then_skips_unless_forced(self):
        marker = self.root / "ffmpeg-install-runs.log"
        bin_dir = self.root / "ffmpeg-bin"
        installer_body = f"""#!/bin/zsh
echo run >> "{marker}"
mkdir -p -- "$AI_VIDEO_CUTTY_BIN_DIR"
printf '#!/bin/sh\\necho ffmpeg-ok\\n' > "$AI_VIDEO_CUTTY_BIN_DIR/ffmpeg"
printf '#!/bin/sh\\necho ffprobe-ok\\n' > "$AI_VIDEO_CUTTY_BIN_DIR/ffprobe"
chmod 755 "$AI_VIDEO_CUTTY_BIN_DIR/ffmpeg" "$AI_VIDEO_CUTTY_BIN_DIR/ffprobe"
"""
        dmg = self._build_synthetic_dmg(version_text="v3", ffmpeg_installer_body=installer_body)
        app_dir = self.root / "Apps"
        env = dict(os.environ, AI_VIDEO_CUTTY_BIN_DIR=str(bin_dir))

        first = self.run_installer("--dmg", str(dmg), "--app-dir", str(app_dir), "--no-launch", env=env, piped=True)
        self.assertEqual(first.returncode, 0, first.stderr + first.stdout)
        self.assertEqual(marker.read_text(encoding="utf-8").splitlines(), ["run"])

        # Re-running install skips FFmpeg download when healthy ffmpeg/ffprobe are already present.
        second = self.run_installer("--dmg", str(dmg), "--app-dir", str(app_dir), "--no-launch", env=env, piped=True)
        self.assertEqual(second.returncode, 0, second.stderr + second.stdout)
        self.assertIn("跳过重复下载", second.stdout)
        self.assertEqual(marker.read_text(encoding="utf-8").splitlines(), ["run"])

        # --force-ffmpeg re-runs the bundled installer even when binaries already exist.
        forced = self.run_installer("--dmg", str(dmg), "--app-dir", str(app_dir), "--force-ffmpeg", "--no-launch", env=env)
        self.assertEqual(forced.returncode, 0, forced.stderr + forced.stdout)
        self.assertEqual(marker.read_text(encoding="utf-8").splitlines(), ["run", "run"])


if __name__ == "__main__":
    unittest.main()
