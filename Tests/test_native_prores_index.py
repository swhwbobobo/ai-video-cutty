"""Compare AVFoundation's source-only sample index against the demuxed packets."""
import json
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


@unittest.skipUnless(sys.platform == "darwin" and all(shutil.which(n) for n in ("swiftc", "ffmpeg", "ffprobe")),
                     "requires macOS, Swift, FFmpeg and ffprobe")
class NativeProResIndexTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        cls.folder = Path(cls.tmp.name)
        native = Path(__file__).resolve().parents[1] / "Sources/MediaPreview/NativePassthroughTrim.swift"
        main = cls.folder / "main.swift"
        main.write_text("import Foundation\nexit(NativePassthroughTrim.proresIndex(arguments: "
                        "Array(CommandLine.arguments.dropFirst(2))))\n")
        cls.helper = cls.folder / "native"
        subprocess.run(["swiftc", "-O", "-suppress-warnings", str(main), str(native), "-o", str(cls.helper)], check=True)
        cls.plain = cls.folder / "正常 原片.mov"
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=120x80:rate=24:duration=3",
                        "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3",
                        "-c:v", "prores_ks", "-profile:v", "3", "-pix_fmt", "yuv422p10le", "-c:a", "pcm_s16le",
                        "-movflags", "+faststart", str(cls.plain)], check=True)

    def compare(self, path, valid):
        probe = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v:0",
                          "-show_packets", "-show_entries", "stream=id,time_base,nb_frames,start_pts:packet=pts,pos,size,flags",
                          "-of", "json", str(path)]))
        stream = probe["streams"][0]
        proc = subprocess.run([str(self.helper), "--cutty-prores-index", str(path), stream["id"],
                               stream["time_base"].split("/")[1], str(stream["start_pts"]), stream["nb_frames"]],
                              capture_output=True)
        if valid:
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(json.loads(proc.stdout)["packets"], probe["packets"])
        else:
            self.assertNotEqual(proc.returncode, 0)
            self.assertEqual(proc.stdout, b"")
        return probe["packets"]

    def test_identity_and_leading_empty_edit(self):
        self.compare(self.plain, True)
        offset = self.folder / "延后起点.mov"
        subprocess.run(["ffmpeg", "-v", "error", "-itsoffset", "0.041666667", "-i", str(self.plain),
                        "-i", str(self.plain), "-map", "0:v:0", "-map", "1:a:0", "-c", "copy",
                        "-movflags", "+faststart", str(offset)], check=True)
        self.assertGreater(int(self.compare(offset, True)[0]["pts"]), 0)

    def test_hidden_edit_and_truncated_media_fall_back(self):
        raw = self.plain.read_bytes()
        packets = self.compare(self.plain, True)
        edited = bytearray(raw)
        # First (video) elst version 0: keep duration, hide the first frame.
        edit = edited.index(b"elst")
        self.assertEqual(edited[edit + 4], 0)
        struct.pack_into(">i", edited, edit + 16, int(packets[1]["pts"]))
        hidden = self.folder / "hidden.mov"
        hidden.write_bytes(edited)
        self.assertLess(len(self.compare(hidden, False)), len(packets))
        truncated = self.folder / "truncated.mov"
        truncated.write_bytes(raw[:int(packets[-1]["pos"]) + 9])
        self.assertEqual(int(self.compare(truncated, False)[-1]["size"]), 9)

    def test_in_bounds_payload_damage_does_not_certify_the_bytes(self):
        packets = self.compare(self.plain, True)
        row = packets[20]
        offset, size = int(row["pos"]), int(row["size"])
        data = bytearray(self.plain.read_bytes())
        data[offset:offset + size] = bytes(size)
        damaged = self.folder / "damaged.mov"
        damaged.write_bytes(data)
        self.assertEqual(self.compare(damaged, True), packets)
        def sample_hash(path):
            reply = subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v:0",
                    "-show_packets", "-show_data_hash", "sha256", "-show_entries", "packet=data_hash",
                    "-of", "json", str(path)])
            return json.loads(reply)["packets"][20]["data_hash"]
        self.assertNotEqual(sample_hash(damaged), sample_hash(self.plain))
