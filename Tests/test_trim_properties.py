"""Invariants for presentation-order selection, audio coverage and publication."""
import itertools
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from fractions import Fraction
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from Tests.test_trim_support import probe_json, requires_ffmpeg, run_worker, smart


def packet(track, stamp, payload):
    return {"stream_index": track, "pts_time": str(stamp), "data_hash": payload}


class TrimProperties(unittest.TestCase):
    def test_every_small_partition_copies_exactly_the_complete_gops(self):
        for count in range(1, 9):
            for mask in range(1 << (count - 1)):
                keys = [0] + [i for i in range(1, count) if mask & (1 << (i - 1))]
                for start, end in itertools.combinations(range(count + 1), 2):
                    pieces = smart.split_segments(start, end, keys, count)
                    self.assertEqual([i for _, a, b in pieces for i in range(a, b)], list(range(start, end)))
                    self.assertTrue(all(a < b for _, a, b in pieces))
                    copied = [i for mode, a, b in pieces if mode == "copy" for i in range(a, b)]
                    expected = [i for a, b in zip(keys, keys[1:] + [count])
                                if start <= a < b <= end for i in range(a, b)]
                    self.assertEqual(copied, expected)

    def test_cancel_between_fork_and_child_registration_reaps_child(self):
        runner = smart.Runner("ffmpeg", "ffprobe", 1)
        child = Mock()
        child.poll.return_value = None
        def spawn(*args, **kwargs):
            runner.cancel()
            return child
        with patch.object(smart.subprocess, "Popen", side_effect=spawn):
            with self.assertRaises(smart.Cancelled):
                runner.run(["mock-child"])
        child.terminate.assert_called_once()
        child.wait.assert_called_once_with(timeout=3)
        self.assertIsNone(runner.active)

    def test_equal_rates_do_not_prove_constant_frame_intervals(self):
        video = {"time_base": "1/2400", "r_frame_rate": "24/1", "nb_frames": "4"}
        def keys(timestamps):
            probe = Mock()
            probe.probe.return_value = {"packets": [{"pts": t + 375, "flags": "K" if t == 0 else "_"}
                                                   for t in timestamps]}
            return smart.constant_rate_keys(probe, None, video, Fraction(24))
        self.assertEqual(keys([0, 300, 100, 200]), [0])  # B-frame decode order
        for invalid in [[0, 300, 80, 200], [0, 300, 100, 100]]:
            self.assertIsNone(keys(invalid))

    def test_silent_audio_packets_preserve_coverage_and_multiplicity(self):
        packets = [dict(packet(0, i * .02 + 4, "silence"), duration_time=".02") for i in range(100)]
        actual = [dict(p, pts_time=str(float(p["pts_time"]) - 4.5)) for p in packets[23:76]]
        verify = lambda seq: smart.verify_audio_packets(packets, seq, 4.5, 1, 48000)
        verify(actual)
        for invalid in ([], actual[10:], actual[:-10], actual[:10]+actual[11:],
                        actual[:11]+actual[10:], list(reversed(actual)),
                        actual + [dict(packets[76], pts_time="1.02")]):
            with self.assertRaises(smart.TrimError):
                verify(invalid)
        smart.verify_audio_packets(packets, [], 0, 1, 48000)  # actual late-start audio track

    def test_whole_copy_preserves_order_per_track_and_relative_time_across_tracks(self):
        before = [packet(3, 5, "I"), packet(1, 5, "sound"), packet(3, 5.08, "P"), packet(3, 5.04, "B")]
        valid = [packet(0, 0, "I"), packet(0, .08, "P"), packet(1, 0, "sound"), packet(0, .04, "B")]
        verify = lambda seq: smart.verify_full_packets(before, seq, [3, 1], [.001, .001], 5)
        verify(valid)
        shifted = [dict(p, pts_time=str(float(p["pts_time"]) + .25)) for p in valid]
        for invalid in (shifted, valid[:-1], [valid[1], valid[0], *valid[2:]],
                        [dict(valid[0], data_hash="sound"), valid[1], dict(valid[2], data_hash="I"), valid[3]],
                        [valid[0], valid[1], dict(valid[2], pts_time=".01"), valid[3]]):
            with self.assertRaises(smart.TrimError):
                verify(invalid)


@requires_ffmpeg
class TrimIntegrationProperties(unittest.TestCase):
    def test_whole_multitrack_offsets_and_muted_lead_in_follow_source_container_clock(self):
        def ff(*args):
            subprocess.run(["ffmpeg", "-v", "error", *args], check=True, timeout=20)

        def timeline(path):
            info = probe_json(path, "-show_entries", "stream=index,time_base:format=start_time:packet=stream_index,pts_time")
            tracks = [[float(p["pts_time"]) for p in info["packets"] if p["stream_index"] == stream["index"]]
                      for stream in info["streams"]]
            ticks = [float(Fraction(s["time_base"])) for s in info["streams"]]
            return float(info["format"]["start_time"]), tracks, ticks

        with tempfile.TemporaryDirectory(prefix="cutty-audio-phase-") as tmp:
            root = Path(tmp)
            base, source = root / "base.mp4", root / "three.mp4"
            ff("-f", "lavfi", "-i", "testsrc2=s=80x64:r=24:d=1", "-f", "lavfi", "-i",
               "sine=frequency=330:sample_rate=48000:duration=1", "-c:v", "libx264", "-c:a", "aac", base)
            ff("-itsoffset", "5.25", "-i", base, "-itsoffset", "5", "-i", base, "-itsoffset", "5.5",
               "-i", base, "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c", "copy", source)
            origin, tracks, _ = timeline(source)
            self.assertGreater(origin, 4)
            self.assertGreater(tracks[0][0] - origin, .25)
            for muted in (False, True):
                out = root / ("mute.mp4" if muted else "all.mp4")
                run = run_worker(source, out, 0, 1.5, "--full", *(["--mute"] if muted else []))
                self.assertEqual(run.returncode, 0, run.stderr)
                _, actual, ticks = timeline(out)
                self.assertEqual(len(actual), 1 if muted else 3)
                for original, final, tick in zip(tracks, actual, ticks):
                    self.assertEqual(len(original), len(final))
                    for a, b in zip(original, final):
                        self.assertAlmostEqual(b, a - origin, delta=tick + .000002)

    def test_h264_reorder_depth_around_gop_with_delayed_video_and_mute(self):
        def probe(path):
            return probe_json(path, "-show_streams", "-show_packets", "-show_entries",
                              "stream=codec_type,time_base,has_b_frames,start_time,duration_ts:packet=pts,dts,stream_index,flags")

        def display_hashes(path):
            data = subprocess.check_output(["ffmpeg", "-v", "error", "-threads", "1", "-i", path, "-map", "0:v:0",
                                            "-an", "-fps_mode", "passthrough", "-f", "framehash", "-hash",
                                            "sha256", "-"], timeout=20, text=True)
            return [line.rsplit(",", 1)[1].strip() for line in data.splitlines() if line and not line.startswith("#")]

        def export(source, output, first, end):
            return run_worker(source, output, .125 + first / 24, .125 + end / 24, "--mute")

        with tempfile.TemporaryDirectory(prefix="cutty-b-offset-") as tmp:
            root = Path(tmp)
            depths = {}
            for requested in (0, 1, 2, 3):
                base = root / f"base-{requested}.mp4"
                source = root / f"delayed-{requested}.mp4"
                subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=96x64:r=24:d=2",
                                "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono:d=2",
                                "-c:v", "libx264", "-threads", "1", "-bf", str(requested), "-g", "12",
                                "-x264-params", "b-adapt=0:scenecut=0", "-c:a", "aac", base], check=True)
                subprocess.run(["ffmpeg", "-v", "error", "-itsoffset", "0.125", "-i", base, "-i", base,
                                "-map", "0:v", "-map", "1:a", "-c", "copy", source], check=True)
                info = probe(source)
                track = info["streams"][0]
                self.assertEqual(float(track["start_time"]), .125)
                depth = depths[requested] = track["has_b_frames"]
                base_tick = Fraction(track["time_base"])
                keys = [round((p["pts"] * base_tick - Fraction(1, 8)) * 24) for p in info["packets"]
                        if p["stream_index"] == 0 and "K" in p["flags"]]
                self.assertEqual(keys, [0, 12, 24, 36])
                original = display_hashes(source)
                self.assertEqual(len(original), 48)
                for offset in (-3, -2, -1, 0, 1):
                    first, end = keys[1] + offset, 48
                    with self.subTest(requested=requested, actual=depth, offset=offset):
                        output = root / f"{requested}-{offset}.mp4"
                        result = export(source, output, first, end)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        first_copy = next(k for k in keys if k >= first and (k == first or k - first > depth))
                        self.assertIn(f"原码流保留 {end - first_copy}/{end - first} 帧", result.stdout)
                        info_out = probe(output)
                        self.assertEqual([s["codec_type"] for s in info_out["streams"]], ["video"])
                        out_track = info_out["streams"][0]
                        tick = Fraction(out_track["time_base"])
                        decode_ticks = [p["dts"] for p in info_out["packets"]]
                        self.assertTrue(all(a < b for a, b in zip(decode_ticks, decode_ticks[1:])))
                        ticks = sorted(p["pts"] * tick for p in info_out["packets"])
                        self.assertEqual(ticks, [Fraction(i, 24) for i in range(end - first)])
                        self.assertEqual(out_track["duration_ts"] * tick, Fraction(end - first, 24))
                        actual = display_hashes(output)
                        self.assertEqual(len(actual), end - first)
                        self.assertEqual(actual[first_copy - first:], original[first_copy:end])
                if depth > 0:
                    # The cut begins within the reorder guard, then ends before
                    # the next GOP. No verified inner GOP can survive.
                    output = root / f"blocked-{requested}.mp4"
                    result = export(source, output, keys[1] - depth, keys[1] + 4)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("关键帧过近", result.stderr)
                    self.assertFalse(output.exists())
            self.assertTrue({0, 1, 2}.issubset(depths.values()))
            self.assertTrue(any(requested != actual for requested, actual in depths.items()))
            self.assertFalse(list(root.glob(".cutty-smart-*")))

    def test_longer_audio_explicit_whole_mute_and_atomic_collision(self):
        with tempfile.TemporaryDirectory(prefix="cutty-range-test-") as tmp:
            root = Path(tmp)
            source = root / "original.mov"
            subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=80x80:r=24:d=1",
                            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono:d=1.5", "-c:v", "prores_ks",
                            "-pix_fmt", "yuv422p10le", "-c:a", "pcm_s16le", str(source)], check=True)
            def run(out, start, end, *flags):
                return run_worker(source, out, start, end, *flags)
            def meta(path):
                return probe_json(path, "-show_streams", "-show_format")
            result = root / "trim.mov"
            partial = run(result, 0, 1)
            self.assertEqual(partial.returncode, 0, partial.stderr)
            self.assertAlmostEqual(float(meta(result)["format"]["duration"]), 1, delta=.025)
            tail = root / "with-tail.mov"
            with_tail = run(tail, .25, 1.25)
            self.assertEqual(with_tail.returncode, 0, with_tail.stderr)
            tail_tracks = meta(tail)["streams"]
            self.assertAlmostEqual(float(tail_tracks[0]["duration"]), .75, delta=.001)
            self.assertAlmostEqual(float(tail_tracks[1]["duration"]), 1, delta=.025)
            original = result.read_bytes()
            self.assertNotEqual(run(result, 0, 1).returncode, 0)
            self.assertEqual(result.read_bytes(), original)
            for mute in (False, True):
                dest = root / ("muted.mov" if mute else "whole.mov")
                # Simulate the old UI's rounded endpoint. Full intent is authoritative.
                result = run(dest, 0, 1.499, "--full", *(["--mute"] if mute else []))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("整段原码流保留", result.stdout)
                streams = meta(dest)["streams"]
                self.assertEqual([s["codec_type"] for s in streams], ["video"] + ([] if mute else ["audio"]))
                if not mute:
                    self.assertAlmostEqual(float(streams[1]["duration"]), 1.5, delta=.001)
            self.assertFalse(list(root.glob(".cutty-smart-*")))


if __name__ == "__main__":
    unittest.main()
