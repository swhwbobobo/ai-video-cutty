"""Differential HEVC packet-index checks across reorder, edit and sparse windows."""
import random
import shutil
import subprocess
import tempfile
import unittest
from fractions import Fraction
from pathlib import Path

from Resources.smart_trim import (Runner, TrimError, hevc_long_packet_table, hevc_packets,
                                  hevc_verify_samples, hevc_window_rows)


class HEVCLongIndexTests(unittest.TestCase):
    def test_compact_window_preserves_full_verifier_outcomes(self):
        rng = random.Random(61201)
        with tempfile.TemporaryDirectory() as folder:
            source, output = (Path(folder) / name for name in ("original", "cut"))
            for _ in range(120):
                count = rng.randrange(30, 100)
                order = list(range(count))
                for n in range(0, count, 5):
                    group = order[n:n + 5]
                    rng.shuffle(group)
                    order[n:n + 5] = group
                rows = [(p * 10, (i - 6) * 10, i, 1, "K__" if p % 9 == 0 else "___")
                        for i, p in enumerate(order)]
                source.write_bytes(bytes(order))
                a, b = sorted(rng.sample(range(2, count - 2), 2))
                kept = [i for i, p in enumerate(order) if a <= p < b or rng.randrange(12) == 0]
                data = bytes(order[i] for i in kept)
                output.write_bytes(data)
                cut = [(rows[i][0] - a * 10, rows[i][1] - a * 10, j, 1,
                        rows[i][4] if a <= order[i] < b else rows[i][4].replace("_", "D", 1))
                       for j, i in enumerate(kept)]
                for source_rows, after in [(rows, cut), (rows, list(reversed(cut))),
                                           (rows, cut[1:]), (rows + rows[:1], cut)]:
                    def verify(compact):
                        try:
                            before = hevc_window_rows(lambda: iter(source_rows), after, 10*a, 10*b) if compact else source_rows
                            return hevc_verify_samples(source, output, before, after, 10*a, 10*b, Fraction(1), 0)
                        except TrimError:
                            return False
                    self.assertEqual(verify(True), verify(False))

    def test_early_duplicate_and_irregular_clock_after_pruning(self):
        rows = [(p, p, p, 1, "___") for p in range(5000)]
        after = [(0, 0, 0, 1, "___")]
        window = hevc_window_rows(lambda: iter(rows), after, 4500, 4501)
        self.assertLess(len(window), 8)
        bad = rows[:2] + [rows[1]] + rows[2:]
        with self.assertRaisesRegex(TrimError, "重复"):
            hevc_window_rows(lambda: iter(bad), after, 4500, 4501)
        # A late backward PTS could repeat one already pruned by valid DTS.
        rare = rows + [(0, 5000, 5000, 1, "___")]
        self.assertEqual(hevc_window_rows(lambda: iter(rare), after, 4500, 4501), rare)

    def test_ffprobe_compact_table_equals_json_with_hidden_samples(self):
        ff, fp = shutil.which("ffmpeg"), shutil.which("ffprobe")
        if not ff or not fp:
            self.skipTest("requires FFmpeg")
        with tempfile.TemporaryDirectory() as folder:
            folder = Path(folder)
            source, cut = folder / "source.mov", folder / "edited.mov"
            subprocess.run([ff, "-v", "error", "-f", "lavfi", "-i", "color=s=64x64:r=30:d=2",
                            "-c:v", "libx265", "-x265-params", "pools=1:frame-threads=1:log-level=error",
                            "-tag:v", "hvc1", str(source)], check=True)
            subprocess.run([ff, "-v", "error", "-ss", "0.3", "-i", str(source),
                            "-t", "0.6", "-c", "copy", str(cut)], check=True)
            runner = Runner(ff, fp, 1)
            for i, path in enumerate((source, cut)):
                compact = list(hevc_long_packet_table(runner, path, folder / str(i), 1)())
                self.assertEqual(compact, hevc_packets(runner, path))
                if path == cut:
                    self.assertTrue(any("D" in row[4] for row in compact))
