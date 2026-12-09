"""Compare indexed soundtrack checks with the full demuxed packet verifier."""
from pathlib import Path
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from Tests.test_trim_support import requires_ffmpeg, smart


@requires_ffmpeg
class AudioPacketIndexTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        work = tempfile.TemporaryDirectory()
        cls.addClassCleanup(work.cleanup)
        cls.root = Path(work.name)
        cls.source = cls.root / "aac-pcm.mov"
        cls.output = cls.root / "short.mov"
        cls.runner = smart.Runner("ffmpeg", "ffprobe", 1)
        cls.runner.ff("-f", "lavfi", "-i", "sine=r=48000:d=65", "-map", "0:a", "-map", "0:a",
                      "-c:a:0", "pcm_s16le", "-c:a:1", "aac", cls.source)
        cls.runner.ff("-ss", "32", "-i", cls.source, "-map", "0:a", "-t", "1.024", "-c", "copy", cls.output)
        cls.source_meta, cls.output_meta = [cls.runner.probe(path, "-show_streams", "-show_format")
                                            for path in (cls.source, cls.output)]

    def validate(self, source_meta=None, output=None, start=32):
        smart.validate_soundtrack(self.runner, SimpleNamespace(mute=False), self.source, output or self.output,
                                  source_meta or self.source_meta, self.output_meta, start, 1.024)

    def test_multitrack_identity_and_fallback_when_seek_misses_or_disagrees(self):
        self.validate({**self.source_meta, "format": {}})
        probe = self.runner.probe
        for fault in ("none", "missing", "position", "length"):
            with self.subTest(fault=fault):
                full_reads = []
                def inspect(path, *args):
                    data = probe(path, *args)
                    if path == self.source and "-show_data_hash" in args:
                        if "-read_intervals" not in args:
                            full_reads.append(args[1])
                        elif fault != "none":
                            rows = data["packets"]
                            target = next(i for i, r in enumerate(rows) if float(r["pts_time"]) > 32.1)
                            if fault == "missing":
                                rows.pop(target)
                            else:
                                key = "pos" if fault == "position" else "size"
                                rows[target][key] = str(int(rows[target][key]) + 1)
                    return data
                with patch.object(self.runner, "probe", side_effect=inspect):
                    self.validate()
                self.assertEqual(full_reads, [] if fault == "none" else ["a:0", "a:1"])

    def test_full_and_indexed_checks_reject_missing_reordered_damaged_and_shifted_packets(self):
        probe = self.runner.probe
        for operation in ("first", "middle", "last-complete", "reorder", "damage", "offset"):
            for full in (False, True):
                with self.subTest(operation=operation, full=full):
                    def inspect(path, *args):
                        data = probe(path, *args)
                        if path == self.output and args[1] == "a:1":
                            rows = data["packets"]
                            if operation in ("first", "middle", "last-complete"):
                                rows.pop({"first": 0, "middle": 9, "last-complete": -2}[operation])
                            elif operation == "reorder":
                                rows[8], rows[9] = rows[9], rows[8]
                            elif operation == "damage":
                                rows[9]["data_hash"] = "different"
                            else:
                                for r in rows:
                                    r["pts_time"] = str(float(r["pts_time"]) + 0.001)
                        return data
                    with patch.object(self.runner, "probe", side_effect=inspect), self.assertRaises(smart.TrimError):
                        self.validate({**self.source_meta, "format": {}} if full else self.source_meta)

    def test_edit_list_and_aac_priming_match_full_demux(self):
        src, short = self.root / "delayed.mov", self.root / "early.mov"
        self.runner.ff("-itsoffset", "0.128", "-i", self.source, "-i", self.source,
                       "-map", "0:a:0", "-map", "1:a:1", "-c", "copy", src)
        sm = self.runner.probe(src, "-show_streams", "-show_format")
        self.assertGreater(float(sm["streams"][0]["start_time"]), 0.12)

        pts = self.runner.probe(self.source, "-select_streams", "a:1", "-show_packets", "-show_entries",
                    "packet=pts_time,size", "-read_intervals", "%+#10")["packets"]
        self.assertLess(float(pts[0]["pts_time"]), 0)
        self.assertGreater(len({p["size"] for p in pts}), 1)
        for offset, seek in ((0, []), (0, ["-ss", "0"]), (32, ["-ss", "32"])):
            self.runner.ff(*seek, "-i", src, "-map", "0:a", "-t", "1.024", "-c", "copy", "-y", short)
            om = self.runner.probe(short, "-show_streams", "-show_format")
            outcomes = []
            for metadata in (sm, {**sm, "format": {}}):
                try:
                    smart.validate_soundtrack(self.runner, SimpleNamespace(mute=False), src, short,
                                              metadata, om, offset, 1.024)
                    outcomes.append("ok")
                except smart.TrimError as err:
                    outcomes.append(str(err))
            self.assertEqual(outcomes[0], outcomes[1])
            if not seek or offset == 32:
                self.assertEqual(outcomes[0], "ok")
