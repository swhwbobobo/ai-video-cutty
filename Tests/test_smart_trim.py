"""Real FFmpeg tests of the bundled smart-trim worker; no user media modified."""
import hashlib
import plistlib
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from fractions import Fraction

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from Tests.test_trim_support import SCRIPT, probe_json, run_worker, smart, worker_command


class SmartTrimTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ffmpeg = shutil.which("ffmpeg")
        cls.ffprobe = shutil.which("ffprobe")
        if not cls.ffmpeg or not cls.ffprobe:
            raise unittest.SkipTest("FFmpeg and ffprobe required")
        cls.directory = tempfile.TemporaryDirectory(prefix="cutty-smart-tests-")
        cls.root = Path(cls.directory.name)
        cls.source = cls.root / "source ' with spaces.mp4"
        cls.ff("-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=9",
               "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=9",
               "-c:v", "libx264", "-crf", "16", "-g", "24", "-keyint_min", "24", "-sc_threshold", "0",
               "-bf", "3", "-c:a", "aac", "-shortest", "-n", cls.source)
        cls.source_digest = hashlib.sha256(cls.source.read_bytes()).digest()

    @classmethod
    def tearDownClass(cls):
        cls.directory.cleanup()

    @classmethod
    def ff(cls, *args):
        return subprocess.run([cls.ffmpeg, "-v", "error", "-nostdin", *map(str, args)],
                              capture_output=True, check=True, timeout=60).stdout

    def worker(self, start, end, source=None, suffix=".mp4", expected=0, mute=False, native_helper=None, script=SCRIPT):
        output = self.root / (self._testMethodName + suffix)
        flags = ["--mute"] if mute else []
        if native_helper:
            flags.extend(["--native-helper", native_helper])
        result = run_worker(source or self.source, output, start, end, *flags, script=script,
                            ffmpeg=self.ffmpeg, ffprobe=self.ffprobe, timeout=90)
        self.assertEqual(result.returncode, expected, result.stderr + result.stdout)
        self.assertEqual(hashlib.sha256(self.source.read_bytes()).digest(), self.source_digest)
        self.assertFalse(list(self.root.glob(".cutty-smart-*")))
        self.assertEqual(output.exists(), expected == 0)
        return output, result.stdout

    def packets(self, path, selector):
        return probe_json(path, "-select_streams", selector, "-show_packets", "-show_data_hash", "sha256",
                          "-show_entries", "packet=pts_time,dts_time,duration_time,data_hash")["packets"]

    def vcl_hashes(self, path):
        data = self.ff("-i", path, "-map", "0:v:0", "-c:v", "copy", "-bsf:v",
                       "h264_mp4toannexb,filter_units=pass_types=1|5", "-f", "framehash", "-hash", "sha256", "-")
        return [line.split(",")[-1].strip() for line in data.decode().splitlines()
                if line and not line.startswith("#")]

    def assert_audio_copy_and_sync(self, output, start):
        originals = {}
        for p in self.packets(self.source, "a:0"):
            originals.setdefault(p["data_hash"], []).append(p)
        packets = self.packets(output, "a:0")
        self.assertTrue(packets)
        for packet in packets:
            candidates = originals[packet["data_hash"]]
            self.assertLessEqual(min(abs(float(packet["pts_time"]) - (float(p["pts_time"]) - start)) for p in candidates), 1 / 48000 + .000001)

    def test_split_edges(self):
        self.assertEqual(smart.split_segments(6, 183, [0, 24, 48, 72, 96, 120, 144, 168, 192], 216),
                         [("encode", 6, 24), ("copy", 24, 168), ("encode", 168, 183)])
        self.assertEqual(smart.split_segments(6, 12, [0, 24], 48), [("encode", 6, 12)])
        self.assertEqual(smart.split_segments(24, 48, [0, 24], 48), [("copy", 24, 48)])

    def test_both_edges(self):
        output, log = self.worker(.25, 7.625)
        copied = set(self.vcl_hashes(self.source)) & set(self.vcl_hashes(output))
        self.assertGreaterEqual(len(copied), 144)
        self.assertIn("校验通过", log)
        self.assert_audio_copy_and_sync(output, .25)

    def test_one_frame_before_keyframe_keeps_later_gops(self):
        output, log = self.worker(23 / 24, 7.625)
        self.assertIn("原码流保留 120/160 帧", log)
        self.assertGreaterEqual(len(set(self.vcl_hashes(self.source)) & set(self.vcl_hashes(output))), 120)
        self.assert_audio_copy_and_sync(output, 23 / 24)

    def test_two_frames_before_keyframe_keeps_later_gops(self):
        output, log = self.worker(22 / 24, 7.625)
        self.assertIn("原码流保留 120/161 帧", log)
        self.assertGreaterEqual(len(set(self.vcl_hashes(self.source)) & set(self.vcl_hashes(output))), 120)
        self.assert_audio_copy_and_sync(output, 22 / 24)

    def test_short_head_without_later_gop_fails_without_full_reencode(self):
        self.worker(23 / 24, 1.25, expected=1)

    def test_keyframes_only(self):
        output, log = self.worker(1, 7)
        self.assertIn("原码流保留 144/144 帧", log)
        self.assertEqual(len(set(self.vcl_hashes(self.source)) & set(self.vcl_hashes(output))), 144)
        self.assert_audio_copy_and_sync(output, 1)

    def test_single_gop_boundary_only(self):
        _, log = self.worker(.25, .625)
        self.assertIn("原码流保留 0/9 帧", log)

    def test_to_end(self):
        output, log = self.worker(.25, 9)
        self.assertIn("原码流保留 192/210 帧", log)
        self.assert_audio_copy_and_sync(output, .25)

    def test_full_copy_all_packet_bytes(self):
        output, log = self.worker(0, 9)
        self.assertIn("未重编码", log)
        for selector in ("v:0", "a:0"):
            self.assertEqual([p["data_hash"] for p in self.packets(self.source, selector)],
                             [p["data_hash"] for p in self.packets(output, selector)])

    def test_delayed_video_preserves_frames_and_audio_sync(self):
        # The audio starts at zero while video starts one frame later, as in
        # the reported real-world export. Exercise both boundary and copy GOPs.
        source = self.root / "delayed-video.mp4"
        self.ff("-itsoffset", "0.041666667", "-i", self.source, "-i", self.source,
                "-map", "0:v:0", "-map", "1:a:0", "-c", "copy", "-n", source)
        metadata = probe_json(source, "-show_streams")
        video = next(s for s in metadata["streams"] if s["codec_type"] == "video")
        self.assertGreater(float(video["start_time"]), 0.04)
        output, log = self.worker(.25, 7.625, source)
        self.assertIn("校验通过", log)
        self.assertGreater(len(set(self.vcl_hashes(source)) & set(self.vcl_hashes(output))), 100)
        # 0.25 on the asset timeline is the source's sixth frame.
        output_probe = probe_json(output, "-select_streams", "v:0", "-show_entries", "stream=nb_frames")
        self.assertEqual(int(output_probe["streams"][0]["nb_frames"]), 177)

    def test_mute_partial_omits_audio_and_keeps_copy_gops(self):
        output, log = self.worker(.25, 7.625, mute=True)
        self.assertIn("静音导出", log)
        self.assertEqual(self.packets(output, "a:0"), [])
        self.assertGreaterEqual(len(set(self.vcl_hashes(self.source)) & set(self.vcl_hashes(output))), 144)

    def test_mute_full_copies_video_without_audio(self):
        output, log = self.worker(0, 9, mute=True)
        self.assertIn("静音导出", log)
        self.assertEqual(self.packets(output, "a:0"), [])
        self.assertEqual([p["data_hash"] for p in self.packets(self.source, "v:0")],
                         [p["data_hash"] for p in self.packets(output, "v:0")])

    def vfr_fixture(self):
        source = self.root / (self._testMethodName + "-vfr.mp4")
        self.ff("-i", self.source, "-vf", "select=not(eq(mod(n\\,3)\\,0))",
                "-fps_mode", "passthrough", "-c:v", "libx264", "-g", "24", "-sc_threshold", "0",
                "-c:a", "copy", "-n", source)
        info = probe_json(source, "-select_streams", "v:0",
                    "-show_frames", "-show_entries", "frame=best_effort_timestamp_time,key_frame")
        frames = info["frames"]
        keys = [i for i, f in enumerate(frames) if f.get("key_frame") == 1]
        self.assertGreater(len(keys), 1)
        self.assertGreater(len(frames) - keys[-1], 3)
        return source, frames, keys

    def test_vfr_last_gop_preserves_timing_and_audio(self):
        source, frames, keys = self.vfr_fixture()
        start = float(frames[keys[-1] + 1]["best_effort_timestamp_time"])
        end = float(frames[-1]["best_effort_timestamp_time"]) + 0.01
        output, log = self.worker(start, end, source=source)
        self.assertIn("保持原帧间隔", log)
        self.assertTrue(self.packets(output, "a:0"))
        actual = probe_json(output, "-select_streams", "v:0", "-show_frames", "-show_entries", "frame=best_effort_timestamp_time")["frames"]
        expected = [float(f["best_effort_timestamp_time"]) - start for f in frames[keys[-1] + 1:]]
        self.assertEqual(len(actual), len(expected))
        for frame, timestamp in zip(actual, expected):
            self.assertAlmostEqual(float(frame["best_effort_timestamp_time"]), timestamp, delta=0.0002)

    def test_vfr_last_gop_can_mute_and_internal_keys_fail_closed(self):
        source, frames, keys = self.vfr_fixture()
        start = float(frames[keys[-1] + 1]["best_effort_timestamp_time"])
        end = float(frames[-1]["best_effort_timestamp_time"]) + 0.01
        output, log = self.worker(start, end, source=source, mute=True)
        self.assertIn("静音导出", log)
        self.assertEqual(self.packets(output, "a:0"), [])
        blocked = self.root / "vfr-keyframe-blocked.mp4"
        result = run_worker(source, blocked, .1, end, timeout=90)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("未进行整段压缩", result.stderr)
        self.assertFalse(blocked.exists())

    def prores_fixture(self):
        source = self.root / (self._testMethodName + "-prores.mov")
        self.ff("-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=3",
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3",
                "-c:v", "prores_ks", "-profile:v", "3", "-pix_fmt", "yuv422p10le",
                "-c:a", "pcm_s24le", "-shortest", "-n", source)
        return source

    def test_prores_copy_preserves_every_selected_video_packet_and_audio(self):
        source = self.prores_fixture()
        output, log = self.worker(.25, 1.75, source=source, suffix=".mov")
        self.assertIn("视频未重编码", log)
        source_packets = self.packets(source, "v:0")
        output_packets = self.packets(output, "v:0")
        self.assertEqual([p["data_hash"] for p in output_packets], [p["data_hash"] for p in source_packets[6:42]])
        self.assertTrue(self.packets(output, "a:0"))
        meta = probe_json(output, "-select_streams", "v:0", "-show_streams")["streams"][0]
        self.assertEqual(meta["codec_name"], "prores")
        self.assertEqual(meta["pix_fmt"], "yuv422p10le")
        self.assertEqual(meta["profile"], "HQ")

    def test_prores_copy_muted_stays_frame_accurate(self):
        source = self.prores_fixture()
        output, log = self.worker(.26, 1.31, source=source, suffix=".mov", mute=True)
        self.assertIn("静音导出", log)
        self.assertEqual(self.packets(output, "a:0"), [])
        before = self.packets(source, "v:0")
        after = self.packets(output, "v:0")
        self.assertEqual([p["data_hash"] for p in after], [p["data_hash"] for p in before[7:32]])

    def hevc_fixture(self):
        helper = Path(__file__).resolve().parents[1] / ".build/release/MediaPreview"
        if not helper.is_file():
            self.skipTest("release helper must be built first")
        source = self.root / (self._testMethodName + "-hevc.mov")
        self.ff("-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=3",
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3",
                "-vf", "select=not(eq(mod(n\\,7)\\,0))", "-fps_mode", "passthrough",
                "-c:v", "libx265", "-x265-params", "pools=1:frame-threads=1:log-level=error:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc",
                "-pix_fmt", "yuv420p10le", "-tag:v", "hvc1",
                "-color_primaries", "bt2020", "-colorspace", "bt2020nc", "-color_trc", "arib-std-b67",
                "-c:a", "aac", "-n", source)
        return source, helper

    def test_hevc_vfr_hdr_native_passthrough_keeps_audio(self):
        source, helper = self.hevc_fixture()
        output, log = self.worker(.25, 2.25, source=source, suffix=".mov", native_helper=helper)
        self.assertIn("视频未重编码", log)
        self.assertTrue(self.packets(output, "a:0"))
        source_hashes = {p["data_hash"] for p in self.packets(source, "v:0")}
        self.assertTrue(all(p["data_hash"] in source_hashes for p in self.packets(output, "v:0")))
        meta = probe_json(output, "-select_streams", "v:0", "-show_streams")["streams"][0]
        self.assertEqual((meta["codec_name"], meta["pix_fmt"], meta["color_transfer"]), ("hevc", "yuv420p10le", "arib-std-b67"))

    def test_hevc_vfr_hdr_native_passthrough_can_mute(self):
        source, helper = self.hevc_fixture()
        output, log = self.worker(.25, 2.25, source=source, suffix=".mov", native_helper=helper, mute=True)
        self.assertIn("静音导出", log)
        self.assertEqual(self.packets(output, "a:0"), [])

    def test_open_preview_without_helper_argument_uses_updated_bundle(self):
        source, helper = self.hevc_fixture()
        contents = self.root / "AI Video Cutty.app" / "Contents"
        (contents / "Resources").mkdir(parents=True)
        (contents / "MacOS").mkdir()
        (contents / "MacOS" / "MediaPreview").symlink_to(helper)
        script = shutil.copy2(SCRIPT, contents / "Resources")
        output, log = self.worker(.25, 2.25, source=source, suffix=".mov", script=script)
        self.assertIn("校验通过", log)
        self.assertTrue(self.packets(output, "a:0"))

    def test_prores_copy_preserves_offset_audio_sync(self):
        base = self.prores_fixture()
        source = self.root / "offset-prores.mov"
        self.ff("-itsoffset", "0.041666667", "-i", base, "-i", base, "-map", "0:v:0", "-map", "1:a:0", "-c", "copy", "-n", source)
        output, log = self.worker(.25, 2.2, source=source, suffix=".mov")
        self.assertIn("视频未重编码", log)
        self.assertTrue(self.packets(output, "a:0"))

    def test_old_preview_resolves_h264_only_in_matching_application_bundle(self):
        project = SCRIPT.parents[1]
        real = project / ".build/release/MediaPreview"
        if not real.is_file() or b"--cutty-native-trim" not in real.read_bytes():
            self.skipTest("build the headless release helper first")
        contents = self.root / "legacy H264.app/Contents"
        (contents / "Resources").mkdir(parents=True)
        (contents / "MacOS").mkdir()
        script = Path(shutil.copy2(SCRIPT, contents / "Resources"))
        shutil.copy2(real, contents / "MacOS/MediaPreview")
        info = contents / "Info.plist"
        shutil.copy2(project / "Resources/Info.plist", info)
        out, log = self.worker(23 / 24, 1.25, script=script)
        self.assertIn("视频未重编码", log)
        self.assertTrue(self.packets(out, "a:0"))
        self.worker(23 / 24, 1.25, script=script, native_helper=contents/"missing", suffix=".mov", expected=1)
        config = plistlib.loads(info.read_bytes())
        config["CFBundleIdentifier"] = "example.unrelated.app"
        info.write_bytes(plistlib.dumps(config))
        self.worker(23 / 24, 1.25, script=script, suffix=".m4v", expected=1)

    def test_h264_native_rejects_tampered_hidden_preroll(self):
        real = SCRIPT.parents[1] / ".build/release/MediaPreview"
        if not real.is_file() or b"--cutty-native-trim" not in real.read_bytes():
            self.skipTest("build the headless release helper first")
        helper = self.root / "test-h264-helper/MediaPreview"
        helper.parent.mkdir()
        helper.write_text("#!" + sys.executable + "\n" + f"""
import json, subprocess, sys
from pathlib import Path
subprocess.run([{str(real)!r}, *sys.argv[1:]], check=True)
path = Path(sys.argv[3])
packets = json.loads(subprocess.check_output([{self.ffprobe!r}, "-v", "error", "-select_streams",
    "v", "-show_packets", "-show_entries", "packet=flags,pos,size", "-of", "json", path]))["packets"]
hidden = next(row for row in packets if "D" in row["flags"])
with path.open("r+b") as f:
    f.seek(int(hidden["pos"])+int(hidden["size"])-1)
    original = f.read(1)
    f.seek(-1,1)
    f.write(bytes([original[0] ^ 1]))
""")
        helper.chmod(0o755)
        output = self.root / "tampered-hidden.mp4"
        result = run_worker(self.source, output, 23 / 24, 1.25, "--native-helper", helper)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("H.264 导出视频包或解码时间", result.stderr)
        self.assertFalse(output.exists())
        self.assertFalse(list(self.root.glob(".cutty-smart-*")))

    def test_mov_movie_clock_requires_valid_box_bounds_and_version(self):
        path = self.root / "box-fixture.mov"
        def box(kind, payload, extended=False):
            if extended:
                return struct.pack(">I4sQ", 1, kind, 16 + len(payload)) + payload
            return struct.pack(">I4s", 8 + len(payload), kind) + payload
        for version in (0, 1):
            payload = (bytes([version]) + bytes(11 if version == 0 else 19)
                       + struct.pack(">II" if version == 0 else ">IQ", 1000, 7383))
            header = box(b"mvhd", payload, extended=bool(version))
            path.write_bytes(box(b"free", b"skip") + box(b"moov", box(b"free", b"") + header, extended=True))
            self.assertEqual(smart.mov_header_duration(path), (Fraction(7383, 1000), Fraction(1, 1000)))
        for malformed in (
            struct.pack(">I4s", 4, b"moov") + header,
            struct.pack(">I4s", 999, b"moov") + header,
            struct.pack(">I4s", 1, b"moov") + b"abc",
            box(b"moov", struct.pack(">I4s", 4, b"mvhd") + payload),
            box(b"moov", struct.pack(">I4s", 999, b"mvhd") + payload),
            box(b"moov", struct.pack(">I4s", 1, b"mvhd") + b"abc"),
            box(b"moov", box(b"free", header)),
            box(b"moov", box(b"mvhd", bytes([2]) + payload[1:])),
            box(b"moov", box(b"mvhd", bytes(32))),
        ):
            path.write_bytes(malformed)
            with self.assertRaises(smart.TrimError):
                smart.mov_header_duration(path)

    def test_no_overwrite(self):
        output = self.root / (self._testMethodName + ".mp4")
        output.write_bytes(b"keep me")
        result = run_worker(self.source, output, 0, 3, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(output.read_bytes(), b"keep me")

    def test_baseline_without_b_frames(self):
        source = self.root / "baseline.mp4"
        self.ff("-i", self.source, "-an", "-c:v", "libx264", "-profile:v", "baseline", "-bf", "0", "-g", "24", "-sc_threshold", "0", "-n", source)
        _, log = self.worker(.25, 7.625, source)
        self.assertIn("校验通过", log)

    def test_unsupported_partial_does_not_encode_a_fallback(self):
        source = self.root / "unsupported.mov"
        self.ff("-f", "lavfi", "-i", "testsrc2=size=64x64:rate=24:duration=1", "-c:v", "mpeg4", "-n", source)
        self.worker(.1, .75, source, expected=1)

    def test_mkv_full_copy(self):
        self.worker(0, 9, suffix=".mkv")

    def test_cancel_stops_active_child_and_cleans_work(self):
        output = self.root / "cancelled.mp4"
        child = subprocess.Popen(worker_command(self.source, output, .25, 7.625),
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        # Wait until the per-export workspace exists, then cancel during work.
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and child.poll() is None and not list(self.root.glob(".cutty-smart-*")):
            time.sleep(.005)
        self.assertIsNone(child.poll())
        child.terminate()
        _, stderr = child.communicate(timeout=10)
        self.assertNotEqual(child.returncode, 0)
        self.assertIn("取消", stderr)
        self.assertFalse(output.exists())
        self.assertFalse(list(self.root.glob(".cutty-smart-*")))


if __name__ == "__main__":
    unittest.main(verbosity=2)
