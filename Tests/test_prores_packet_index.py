"""Compare bounded ProRes demux hashes with the original whole-track oracle."""
import json
import shlex
from pathlib import Path
from fractions import Fraction
import tempfile
import sys
import unittest
from types import SimpleNamespace
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from Tests.test_trim_support import SCRIPT, requires_ffmpeg, smart


class ProbeRecorder(smart.Runner):
    def __init__(self, source, mode):
        super().__init__("ffmpeg", "ffprobe", 1)
        self.source = source
        self.mode = mode
        self.hashed = []
        self.full_source_indices = 0

    def progress(self, *args):
        pass

    def probe(self, path, *args):
        data = super().probe(path, *args)
        if "-show_packets" not in args or (path == self.source and "v:0" not in args):
            return data
        rows = data["packets"]
        if path == self.source:
            if "-show_data_hash" not in args and "-read_intervals" not in args:
                self.full_source_indices += 1
            if "-show_data_hash" in args:
                self.hashed.append(("bounded" if "-read_intervals" in args else "full", len(rows)))
            if self.mode == "unlocated":
                for row in rows:
                    row.pop("pos", None)
            if self.mode == "overlap":
                for row in rows:
                    row["pos"] = "0"
            if self.mode == "seek-miss" and "-read_intervals" in args:
                rows.pop()
            if self.mode == "changed-index" and "-read_intervals" in args:
                rows.clear()
            if self.mode == "changed-index" and "-show_data_hash" in args and "-read_intervals" not in args:
                rows[0]["pts"] += 1
        elif self.mode == "reordered" and "-show_data_hash" in args:
            rows[0], rows[1] = rows[1], rows[0]
        return data

    def ff(self, *args):
        if self.mode == "retained-audio":
            position = args.index("-map_metadata")
            args = (*args[:position], "-map", "0:a:0", *args[position:])
        data = super().ff(*args)
        if self.mode == "corrupt" and "-c" in args and args[args.index("-c") + 1] == "copy":
            final = args[-1]
            rows = super().probe(final, "-select_streams", "v:0", "-show_packets", "-show_entries",
                                 "packet=pos,size")["packets"]
            with final.open("r+b") as handle:
                handle.seek(int(rows[0]["pos"]) + int(rows[0]["size"]) - 1)
                value = handle.read(1)[0]
                handle.seek(-1, 1)
                handle.write(bytes([value ^ 1]))
        return data


@requires_ffmpeg
class ProResPacketIndexProperties(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sandbox = tempfile.TemporaryDirectory(prefix="cutty-prores-index-")
        cls.addClassCleanup(cls.sandbox.cleanup)
        cls.root = Path(cls.sandbox.name)
        cls.source = cls.root / "two-track.mov"
        runner = smart.Runner("ffmpeg", "ffprobe", 2)
        runner.ff("-f", "lavfi", "-i", "testsrc2=s=112x80:r=24:d=2", "-f", "lavfi", "-i",
                  "sine=frequency=440:sample_rate=48000:duration=2", "-c:v", "prores_ks", "-threads", "2",
                  "-profile:v", "3", "-pix_fmt", "yuv422p10le", "-c:a", "pcm_s16le", cls.source)
        cls.meta = runner.probe(cls.source, "-show_streams", "-show_format")
        cls.video = next(s for s in cls.meta["streams"] if s["codec_type"] == "video")
        cls.hash_args = ("-select_streams", "v:0", "-show_packets", "-show_data_hash", "sha256",
                         "-show_entries", "packet=pts,data_hash")
        cls.expected = runner.probe(cls.source, *cls.hash_args)["packets"][24:30]

    def trim(self, runner, **options):
        output = self.root / (self._testMethodName + runner.mode + ".mov")
        args = SimpleNamespace(start=1, end=1.25, mute=True, **options)
        smart.trim_prores_copy(runner, args, self.source, output, self.meta, self.video,
                               0, 0, ["-movflags", "+faststart"])
        return output

    def test_bounded_hashes_match_full_demux_and_uncertain_seek_uses_full_fallback(self):
        for mode, calls in [("normal", ["bounded"]), ("unlocated", ["full"]), ("overlap", ["full"]),
                            ("seek-miss", ["bounded", "full"])]:
            with self.subTest(mode=mode):
                runner = ProbeRecorder(self.source, mode)
                output = self.trim(runner)
                self.assertEqual([kind for kind, _ in runner.hashed], calls)
                for kind, count in runner.hashed:
                    self.assertTrue(6 <= count < 10 if kind == "bounded" else count == 48)
                packets = smart.Runner.probe(runner, output, *self.hash_args)["packets"]
                self.assertEqual([p["data_hash"] for p in packets], [p["data_hash"] for p in self.expected])

    def test_only_dedicated_capability_can_replace_full_index_scan(self):
        base_runner = smart.Runner("ffmpeg", "ffprobe", 2)
        rows = base_runner.probe(self.source, "-select_streams", "v:0", "-show_packets", "-show_entries",
                                 "packet=pts,flags,pos,size")["packets"]
        fixture = self.root / "native-index.json"
        fixture.write_text(json.dumps({"packets": rows}))
        calls = self.root / "native-calls"
        helper = self.root / "explicit-index-helper"
        helper.write_text("#!/bin/sh\nprintf '%s\\n' \"$@\" > " + shlex.quote(str(calls)) +
                          "\nexec /bin/cat " + shlex.quote(str(fixture)) + "\n")
        helper.chmod(0o755)
        old = ProbeRecorder(self.source, "legacy")
        self.trim(old, native_helper=str(helper))
        self.assertFalse(calls.exists())
        self.assertEqual(old.full_source_indices, 1)
        for mode, replacement in (("native", rows), ("malformed", []), ("wrong-start", rows[1:] + rows[:1])):
            with self.subTest(mode=mode):
                fixture.write_text(json.dumps({"packets": replacement}))
                runner = ProbeRecorder(self.source, mode)
                out = self.trim(runner, prores_index_helper=str(helper))
                self.assertEqual(calls.read_text().splitlines(),
                                 ["--cutty-prores-index", str(self.source), self.video["id"],
                                  str(Fraction(self.video["time_base"]).denominator),
                                  str(self.video["start_pts"]), self.video["nb_frames"]])
                self.assertEqual(runner.full_source_indices, 0 if mode == "native" else 1)
                self.assertEqual([kind for kind, _ in runner.hashed], ["bounded"])
                packets = base_runner.probe(out, *self.hash_args)["packets"]
                self.assertEqual([p["data_hash"] for p in packets], [p["data_hash"] for p in self.expected])
        helper.write_text("#!/bin/sh\nexit 2\n")
        for idx, binary in enumerate((helper, self.root / "missing-helper")):
            runner = ProbeRecorder(self.source, "unsupported" + str(idx))
            self.trim(runner, prores_index_helper=str(binary))
            self.assertEqual(runner.full_source_indices, 1)

    def test_release_native_index_keeps_selected_samples_without_a_full_ffprobe_scan(self):
        helper = SCRIPT.parents[1] / ".build/release/MediaPreview"
        # Never launch a pre-feature GUI binary to discover its capabilities.
        if not helper.is_file() or b"--cutty-prores-index" not in helper.read_bytes():
            self.skipTest("build the release ProRes-index helper first")
        runner = ProbeRecorder(self.source, "release-native")
        output = self.trim(runner, prores_index_helper=str(helper))
        self.assertEqual(runner.full_source_indices, 0)
        self.assertEqual([kind for kind, _ in runner.hashed], ["bounded"])
        packets = smart.Runner.probe(runner, output, *self.hash_args)["packets"]
        self.assertEqual([p["data_hash"] for p in packets], [p["data_hash"] for p in self.expected])
        self.assertEqual([p["pts"] for p in packets], [p["pts"] - self.expected[0]["pts"] for p in self.expected])
        streams = smart.Runner.probe(runner, output, "-show_streams")["streams"]
        self.assertEqual([stream["codec_type"] for stream in streams], ["video"])

    def test_cancel_during_native_index_does_not_fallback(self):
        runner = Mock()
        runner.run.side_effect = smart.Cancelled("cancelled")
        with self.assertRaises(smart.Cancelled):
            smart.prores_native_index(runner, "current-helper", self.source, self.meta, self.video,
                                      Fraction(self.video["time_base"]))
        runner.probe.assert_not_called()

    def test_non_mov_prores_uses_demuxed_samples(self):
        avi = self.root / "indexed.avi"
        runner = smart.Runner("ffmpeg", "ffprobe", 2)
        runner.ff("-i", self.source, "-map", "0:v", "-c", "copy", "-r", "24", avi)
        metadata = runner.probe(avi, "-show_streams", "-show_format")
        self.assertEqual(metadata["format"]["format_name"], "avi")
        checker = ProbeRecorder(avi, "avi")
        output = self.root / "from-avi.mov"
        args = SimpleNamespace(start=1, end=1.25, mute=True)
        smart.trim_prores_copy(checker, args, avi, output, metadata, metadata["streams"][0],
                               0, 0, ["-movflags", "+faststart"])
        packets = runner.probe(output, *self.hash_args)["packets"]
        self.assertEqual([p["data_hash"] for p in packets], [p["data_hash"] for p in self.expected])

    def test_integral_index_keeps_exact_one_hundredth_tick_boundary(self):
        base = Fraction(self.video["time_base"])
        rate = Fraction(self.video["avg_frame_rate"])
        step = int(1 / (base * rate))
        packets = [{"pts": i * step, "flags": "K__"} for i in range(int(self.video["nb_frames"]))]
        for delta, shift in ((Fraction(-1, 100), 0), (Fraction(9, 1000), 0), (Fraction(11, 1000), 1)):
            with self.subTest(delta=delta):
                runner = Mock()
                runner.probe.return_value = {"packets": packets}
                runner.ff.side_effect = StopIteration
                args = SimpleNamespace(start=float((24 * step + delta) * base),
                                       end=float((30 * step + delta) * base), mute=True)
                with self.assertRaises(StopIteration):
                    smart.trim_prores_copy(runner, args, self.source, self.root / "unused.mov",
                                           self.meta, self.video, 0, 0, [])
                call = runner.ff.call_args.args
                self.assertEqual(call[call.index("-ss") + 1], smart.number((24 + shift) / rate))
                self.assertEqual(call[call.index("-t") + 1], smart.number(6 / rate))

    def test_muted_output_probe_still_detects_an_extra_audio_track(self):
        with self.assertRaisesRegex(smart.TrimError, "静音导出仍包含音轨"):
            self.trim(ProbeRecorder(self.source, "retained-audio"))

    def test_changed_index_reordered_output_and_real_byte_corruption_are_rejected(self):
        for mode in ("changed-index", "reordered", "corrupt"):
            with self.subTest(mode=mode):
                with self.assertRaises(smart.TrimError):
                    self.trim(ProbeRecorder(self.source, mode))


if __name__ == "__main__":
    unittest.main()
