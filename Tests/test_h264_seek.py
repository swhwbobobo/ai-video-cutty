"""A late H.264 seek can match clean frames while hiding a damaged prefix."""
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from Tests.test_trim_support import requires_ffmpeg, run_worker, smart


@requires_ffmpeg
class H264SeekProperties(unittest.TestCase):
    def test_clean_late_idr_matches_sequential_but_cannot_prove_prefix_is_decodable(self):
        with tempfile.TemporaryDirectory(prefix="cutty-seek-test-") as temp:
            root = Path(temp)
            video, source = root / "video.mp4", root / "delayed.mp4"
            runner = smart.Runner("ffmpeg", "ffprobe", 8)
            runner.ff("-f", "lavfi", "-i", "testsrc2=s=160x96:r=24:d=8", "-c:v", "libx264",
                      "-threads", "2", "-preset", "veryfast", "-g", "48", "-bf", "3", "-sc_threshold", "0", video)
            runner.ff("-itsoffset", "5.25", "-i", video, "-itsoffset", "5", "-f", "lavfi", "-i",
                      "anullsrc=r=48000:cl=mono:d=8", "-map", "0:v", "-map", "1:a",
                      "-c:v", "copy", "-c:a", "aac", source)
            info = runner.probe(source, "-select_streams", "v", "-show_streams", "-show_format")
            origin = float(info["format"]["start_time"])
            start = float(info["streams"][0]["start_time"]) - origin + 6
            self.assertGreater(origin, 4)
            self.assertGreater(start, 6)
            packets = runner.probe(source, "-select_streams", "v", "-show_packets",
                                   "-show_entries", "packet=pos,size,pts_time,dts_time,flags")["packets"]
            self.assertTrue(any(p["pts_time"] != p["dts_time"] for p in packets))
            self.assertTrue(any("K" in p["flags"] and abs(float(p["pts_time"]) - origin - start) < .000002
                                for p in packets))

            def seek_hashes():
                data = runner.ff("-ss", smart.number(start), "-i", source, "-map", "0:v", "-an",
                                 "-frames:v", "48", "-fps_mode", "passthrough", "-f", "framemd5", "-")
                return [row.split(",")[-1].strip() for row in data.decode().splitlines()
                        if row and not row.startswith("#")]

            expected = smart.frame_hashes(runner, source, 6 * 24, 48)
            self.assertEqual(len(expected), 48)
            self.assertEqual(seek_hashes(), expected)

            # Damage an early compressed non-key video sample without changing
            # its PTS, size, demux order, container index, or the selected GOP.
            damaged = next(p for p in packets if "K" not in p["flags"])
            with source.open("r+b") as handle:
                handle.seek(int(damaged["pos"]) + 5)
                handle.write(b"\xff" * (int(damaged["size"]) - 5))
            self.assertEqual(seek_hashes(), expected)
            with self.assertRaises(smart.TrimError):
                smart.frame_hashes(runner, source, 6 * 24, 48)
            dest = root / "export.mp4"
            run = run_worker(source, dest, start, start + 2, "--mute", timeout=20)
            self.assertNotEqual(run.returncode, 0)
            self.assertFalse(dest.exists())
            self.assertFalse(list(root.glob(".cutty-smart-*")))


if __name__ == "__main__":
    unittest.main()
