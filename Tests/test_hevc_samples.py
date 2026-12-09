"""HEVC selection proof: closed-open PTS coverage, decode order, bytes and recovery."""
import plistlib
import random
import shutil
import subprocess
import sys
import tempfile
import unittest
from fractions import Fraction
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from Tests.test_trim_support import probe_json, run_worker
from Resources.smart_trim import TrimError, hevc_recovery_sample, hevc_verify_samples


class HEVCSampleTests(unittest.TestCase):
    def test_random_selections_reordering_and_payload_corruption(self):
        rng = random.Random(7038)
        with tempfile.TemporaryDirectory() as directory:
            src, dst = (Path(directory) / name for name in ("source", "cut"))
            for _ in range(100):
                count = rng.randrange(8, 65)
                order = list(range(count))
                rng.shuffle(order)
                source = [bytes([i]) * rng.randint(1, 40) for i in order]
                src.write_bytes(b"".join(source))
                left = rng.randrange(1, count - 3)
                right = rng.randint(left + 3, count)
                shift = left * 3
                before, after, selected = [], [], []
                src_pos = out_pos = 0
                for dts, (ordinal, data) in enumerate(zip(order, source)):
                    before.append((ordinal * 3, dts, src_pos, len(data), "___"))
                    src_pos += len(data)
                    if left <= ordinal < right:
                        after.append((ordinal * 3 - shift, dts - shift, out_pos, len(data), "___"))
                        selected.append(data)
                        out_pos += len(data)
                clean = b"".join(selected)
                dst.write_bytes(clean)

                def check(rows):
                    return hevc_verify_samples(src, dst, before, rows, Fraction(shift, 600),
                                               Fraction(3 * right, 600), Fraction(1, 600), 0)

                self.assertEqual(check(after), (list(range(0, (right - left) * 3, 3)), None))
                mistimed = after.copy()
                pts, *rest = mistimed[1]
                mistimed[1] = (pts + 1, *rest)
                shifted = [(pts + 1000, dts + 1000, pos, size, flags) for pts, dts, pos, size, flags in after]
                for bad in (after[:-1], after[::-1], after + [after[-1]], mistimed, shifted):
                    with self.assertRaises(TrimError):
                        check(bad)
                damaged = bytearray(clean)
                damaged[rng.randrange(len(clean))] ^= 1
                dst.write_bytes(damaged)
                with self.assertRaises(TrimError):
                    check(after)

    def test_recovery_requires_real_first_slice_in_base_layer(self):
        def nal(kind, layer_header=1, header=128):
            return bytes([0, 0, 0, 3, kind << 1, layer_header, header])
        for kind in range(32):
            self.assertEqual(hevc_recovery_sample(nal(39) + nal(kind), 4), 16 <= kind <= 21)
        for invalid in (nal(21, 9), nal(21, 0), nal(21, 1, 0), nal(21)[:-1], nal(39), b""):
            self.assertFalse(hevc_recovery_sample(invalid, 4))

    def test_native_export_rejects_damaged_interior_frame(self):
        root = Path(__file__).resolve().parents[1]
        helper = root / ".build/release/MediaPreview"
        ff, probe = shutil.which("ffmpeg"), shutil.which("ffprobe")
        if not ff or not probe or not helper.is_file():
            self.skipTest("requires FFmpeg, ffprobe and the macOS release helper")
        with tempfile.TemporaryDirectory() as directory:
            clean = Path(directory) / "source.mov"
            subprocess.run([ff, "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=3",
                            "-c:v", "libx265", "-x265-params",
                            "pools=1:frame-threads=1:log-level=error:keyint=12:min-keyint=12:scenecut=0",
                            "-tag:v", "hvc1", str(clean)], check=True)
            packets = probe_json(clean, "-show_packets", ffprobe=probe)["packets"]
            packet = packets[41]  # Interior of the fourth GOP, beyond the boundary comparison
            pos, size = int(packet["pos"]), int(packet["size"])
            damaged = bytearray(clean.read_bytes())
            damaged[pos + 6:pos + size] = bytes(size - 6)  # Retain MP4 index and HEVC NAL header
            broken = clean.with_name("broken.mov")
            broken.write_bytes(damaged)
            for source in (clean, broken):
                output = source.with_suffix(".cut.mov")
                result = run_worker(source, output, .12, 2.8, "--native-helper", helper, ffmpeg=ff, ffprobe=probe)
                self.assertEqual(result.returncode == 0, source == clean, result.stderr)
                self.assertEqual(output.exists(), source == clean)

    def test_helper_resolution_in_relocated_native_app(self):
        root = Path(__file__).resolve().parents[1]
        release = root / ".build/release/MediaPreview"
        ff, probe = shutil.which("ffmpeg"), shutil.which("ffprobe")
        if not ff or not probe or not release.is_file() or sys.platform != "darwin":
            self.skipTest("requires FFmpeg, ffprobe and the macOS release helper")
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            app = folder / "旧版 GUI 中文 裁切.app"
            contents = app / "Contents"
            (contents / "MacOS").mkdir(parents=True)
            (contents / "Resources").mkdir()
            # macOS may register a fixture app when its helper runs. It should
            # never compete with the installed Cutty for the Finder service.
            info = plistlib.loads((root / "Resources/Info.plist").read_bytes())
            info["CFBundleIdentifier"] += ".tests.hevc"
            info.pop("NSServices")
            (contents / "Info.plist").write_bytes(plistlib.dumps(info))
            script = shutil.copy2(root / "Resources/smart_trim.py", contents / "Resources")
            bundled = contents / "MacOS/MediaPreview"
            shutil.copy2(release, bundled)
            subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", str(app)],
                           check=True, capture_output=True)
            subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
            source = folder / "源 片.mov"
            subprocess.run([ff, "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=1",
                            "-c:v", "libx265", "-x265-params", "pools=1:frame-threads=1:log-level=error",
                            "-tag:v", "hvc1", str(source)], check=True)
            override = folder / "独立 原生组件"
            shutil.copy2(bundled, override)
            nonexecutable = folder / "不可执行组件"
            nonexecutable.touch(mode=0o600)
            unavailable = "找不到应用的 HEVC 原生裁切组件"
            extension_error = "HEVC 原码流裁切请保存为 MOV 或 MP4"
            cases = [
                ("旧版省略参数", [], True, ".mov", None),
                ("显式无效路径优先", ["--native-helper", str(folder / "不存在")], True, ".mov", unavailable),
                ("显式不可执行", ["--native-helper", str(nonexecutable)], True, ".mov", unavailable),
                ("显式空路径", ["--native-helper", ""], True, ".mov", unavailable),
                ("显式路径", ["--native-helper", str(override)], False, ".mov", None),
                ("无组件", [], False, ".mov", unavailable),
                ("不支持的扩展", [], False, ".mkv", extension_error),
            ]
            for name, extra, need_bundled, suffix, error in cases:
                with self.subTest(name=name):
                    if not need_bundled and bundled.exists():
                        bundled.unlink()
                    out = folder / (name + suffix)
                    result = run_worker(source, out, .125, .75, *extra, script=script, ffmpeg=ff, ffprobe=probe)
                    if error is None:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertIn("校验通过", result.stdout)
                    else:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn(error, result.stderr)
                    self.assertEqual(out.is_file(), error is None)
