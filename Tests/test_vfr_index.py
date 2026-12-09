"""Window-local VFR frame index reuse across actual smart-trim CLI processes."""
import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
from contextlib import ExitStack
from fractions import Fraction
from types import SimpleNamespace
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from Tests.test_trim_support import requires_ffmpeg, run_worker, smart


class IndexProperties(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.source = self.root / "same.mp4"
        self.source.write_bytes(b"A")
        self.fd = stack.enter_context(tempfile.TemporaryFile()).fileno()
        self.runner = Mock(ffprobe=shutil.which("true"), had_diagnostics=False)

    def read_index(self, declared=None):
        return smart.variable_frame_index(self.runner, self.source, self.fd, declared)

    def test_source_replacement_probe_replacement_and_truncated_or_damaged_index(self):
        tool = self.root / "ffprobe"
        tool.write_text("#!/bin/sh\n")
        tool.chmod(0o755)
        self.runner.ffprobe = str(tool)
        self.runner.probe.side_effect = lambda *_, **kwargs: {"frames": [{"key_frame": 0, "best_effort_timestamp":
                                                           self.source.read_bytes()[0]}]}
        def read(expected, calls):
            self.assertEqual(self.read_index(),
                             [{"key_frame": 0, "best_effort_timestamp": expected}])
            self.assertEqual(self.runner.probe.call_count, calls)
        read(65, 1)
        read(65, 1)
        old = self.source.stat()
        replacement = self.root / "replacement"
        replacement.write_bytes(b"B")
        os.utime(replacement, ns=(old.st_atime_ns, old.st_mtime_ns))
        os.replace(replacement, self.source)
        self.assertEqual((self.source.stat().st_size, self.source.stat().st_mtime_ns), (old.st_size, old.st_mtime_ns))
        read(66, 2)
        replacement.write_text("#!/bin/sh\n")
        replacement.chmod(0o755)
        os.replace(replacement, tool)
        read(66, 3)
        alternate = self.root / "another-ffprobe"
        alternate.symlink_to(tool)
        self.runner.ffprobe = str(alternate)
        read(66, 4)
        os.pwrite(self.fd, b"!", os.fstat(self.fd).st_size - 1)
        read(66, 5)
        os.ftruncate(self.fd, 7)
        read(66, 6)
        read(66, 6)

    def test_diagnostics_and_incomplete_declared_frame_count_never_seed_reuse(self):
        for diagnostics, declared in ((True, 1), (False, 2)):
            with self.subTest(diagnostics=diagnostics, declared=declared):
                self.runner.had_diagnostics = diagnostics
                self.runner.probe.reset_mock()
                self.runner.probe.return_value = {"frames": [{"key_frame": 1, "best_effort_timestamp": 0}]}
                for _ in range(2):
                    rows = self.read_index(declared)
                    self.assertEqual(len(rows), 1)
                self.assertEqual(self.runner.probe.call_count, 2)
                self.assertEqual(os.fstat(self.fd).st_size, 0)

    def test_change_to_declared_frame_count_reprobes_existing_index(self):
        self.runner.probe.side_effect = [{"frames": [{"key_frame": 0, "best_effort_timestamp": 1}]},
                                    {"frames": [{"key_frame": 0, "best_effort_timestamp": i} for i in (1, 2)]}]
        self.assertEqual(len(self.read_index(1)), 1)
        self.assertEqual(len(self.read_index(2)), 2)
        self.assertEqual(self.runner.probe.call_count, 2)

    def test_cached_lookup_rechecks_source_changed_during_index_read(self):
        self.runner.probe.side_effect = lambda *_, **kwargs: {"frames": [{"key_frame": 0, "best_effort_timestamp":
                                                           self.source.read_bytes()[0]}]}
        first = self.read_index(1)
        self.assertEqual(first[0]["best_effort_timestamp"], 65)
        original_pread = os.pread
        def concurrent_replacement(fd, size, offset):
            saved = original_pread(fd, size, offset)
            replacement = self.source.with_suffix(".new")
            replacement.write_bytes(b"B")
            os.replace(replacement, self.source)
            return saved
        with patch.object(smart.os, "pread", side_effect=concurrent_replacement):
            second = self.read_index(1)
        self.assertEqual(second[0]["best_effort_timestamp"], 66)
        self.assertEqual(self.runner.probe.call_count, 2)

    def test_source_replaced_during_cold_fd_probe_returns_current_source_frame_index(self):
        def probe(path, *args, **kwargs):
            if str(path) == "/dev/fd/0":
                self.assertIn("-enable_drefs", args)
                self.assertIn("-use_absolute_path", args)
                value = kwargs["input_file"].read()[0]
                replacement = self.source.with_suffix(".new")
                replacement.write_bytes(b"B")
                os.replace(replacement, self.source)
            else:
                value = Path(path).read_bytes()[0]
            return {"frames": [{"key_frame": 1, "best_effort_timestamp": value}]}
        self.runner.probe.side_effect = probe
        result = self.read_index(1)
        self.assertEqual(result[0]["best_effort_timestamp"], 66)
        self.assertEqual(self.runner.probe.call_count, 2)
        self.assertEqual(os.fstat(self.fd).st_size, 0)

    @requires_ffmpeg
    def test_source_replaced_after_export_validation_is_never_published(self):
        with tempfile.TemporaryDirectory(prefix="cutty-prepublish-") as tmp:
            root = Path(tmp)
            source, dest = root / "original.mp4", root / "export.mp4"
            subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=96x64:r=24:d=1",
                            "-c:v", "libx264", "-threads", "1", source], check=True, timeout=20)
            initial = source.stat()
            alternate = root / "replacement.mp4"
            changed = bytearray(source.read_bytes())
            changed[-1] ^= 1
            alternate.write_bytes(changed)
            os.utime(alternate, ns=(initial.st_atime_ns, initial.st_mtime_ns))
            events = []

            def replace_at_publish(runner, fraction, message=None):
                if fraction == .98:
                    self.assertIn("校验通过", message)
                    self.assertTrue(any(root.glob(".cutty-smart-*/checked.mp4")))
                    self.assertFalse(dest.exists())
                    os.replace(alternate, source)
                    events.append(fraction)

            args = SimpleNamespace(source=source, destination=dest, ffmpeg="ffmpeg", ffprobe="ffprobe",
                                   start=0, end=1, full=True, mute=True, window_frame_index=False)
            old_handlers = {sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGINT)}
            try:
                with patch.object(smart.Runner, "progress", replace_at_publish):
                    with self.assertRaisesRegex(smart.TrimError, "源文件发生变化"):
                        smart.trim(args)
            finally:
                for sig, handler in old_handlers.items():
                    signal.signal(sig, handler)
            final = source.stat()
            self.assertEqual(events, [.98])
            self.assertEqual((final.st_size, final.st_mtime_ns), (initial.st_size, initial.st_mtime_ns))
            self.assertNotEqual(final.st_ino, initial.st_ino)
            self.assertEqual(source.read_bytes(), changed)
            self.assertFalse(dest.exists())
            self.assertFalse(list(root.glob(".cutty-smart-*")))

    def test_named_writable_stdin_is_never_modified(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "private user file"
            original = b"keep this content"
            path.write_bytes(original)
            runner = Mock(ffprobe=shutil.which("true"))
            runner.probe.return_value = {"frames": []}
            with path.open("r+b") as named:
                self.assertEqual(smart.variable_frame_index(runner, path, named.fileno()), [])
                self.assertEqual(named.tell(), 0)
            self.assertEqual(path.read_bytes(), original)
            runner.probe.assert_called_once()


@requires_ffmpeg
class RealVFRWindow(unittest.TestCase):
    def setUp(self):
        sandbox = tempfile.TemporaryDirectory(prefix="cutty-vfr-index-")
        self.addCleanup(sandbox.cleanup)
        self.root = Path(sandbox.name)
        self.source = self.root / "vfr.mp4"
        self.trace = self.root / "frame-probes"
        self.probe = self.root / "ffprobe"
        self.probe.write_text("#!/bin/sh\nfor arg do\n"
                              "  if [ \"$arg\" = frame=best_effort_timestamp,key_frame ]; then\n"
                              "    echo source-frames >> " + shlex.quote(str(self.trace)) + "\n  fi\ndone\nexec " +
                              shlex.quote(shutil.which("ffprobe")) + " \"$@\"\n")
        self.probe.chmod(0o755)
        self.ff = shutil.which("ffmpeg")
        subprocess.run([self.ff, "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=480x270:r=30:d=32",
                        "-f", "lavfi", "-i", "sine=frequency=330:sample_rate=48000:duration=32",
                        "-vf", r"select=not(eq(mod(n\,7)\,0))", "-fps_mode", "passthrough", "-c:v", "libx264",
                        "-threads", "2", "-preset", "veryfast", "-g", "240", "-sc_threshold", "0",
                        "-c:a", "aac", self.source], check=True, timeout=60)
        self.source_stamps, self.keys, self.stream_types = self.timeline(self.source)
        self.assertGreater(len(set(b - a for a, b in zip(self.source_stamps, self.source_stamps[1:]))), 1)
        self.assertFalse(any(self.keys[15:85]))

    def timeline(self, path):
        probe = shutil.which("ffprobe")
        info = json.loads(subprocess.check_output([probe, "-v", "error", "-show_streams", "-of", "json", path]))
        streams = info["streams"]
        tick = Fraction(next(row for row in streams if row["codec_type"] == "video")["time_base"])
        frames = json.loads(subprocess.check_output([probe, "-v", "error", "-select_streams", "v:0",
                              "-show_frames", "-show_entries", "frame=best_effort_timestamp,key_frame",
                              "-of", "json", path]))["frames"]
        return ([tick * int(row["best_effort_timestamp"]) for row in frames],
                [row["key_frame"] for row in frames], [row["codec_type"] for row in streams])

    def export(self, stdin, name, first, last, mute):
        out = self.root / (name + ".mp4")
        times = [str(float(self.source_stamps[index])) for index in (first, last)]
        flags = ["--window-frame-index"] + (["--mute"] if mute else [])
        process = run_worker(self.source, out, *times, *flags, ffmpeg=self.ff, ffprobe=self.probe, stdin=stdin, timeout=60)
        self.assertEqual(process.returncode, 0, process.stderr + process.stdout)
        return out

    def verify(self, out, first, last, mute):
        ticks, _, stream_types = self.timeline(out)
        self.assertEqual(stream_types, ["video"] if mute else self.stream_types)
        expected = [t - self.source_stamps[first] for t in self.source_stamps[first:last]]
        self.assertEqual(ticks, expected)

    def test_two_cli_exports_change_range_and_audio_with_one_source_frame_probe(self):
        with tempfile.TemporaryFile() as shared:
            first = self.export(shared, "first", 15, 38, False)
            self.verify(first, 15, 38, False)
            self.assertTrue(self.trace.is_file())
            self.assertEqual(len(self.trace.read_text().splitlines()), 1)
            second = self.export(shared, "second", 55, 85, True)
            self.verify(second, 55, 85, True)
            self.assertEqual(len(self.trace.read_text().splitlines()), 1)
        with tempfile.TemporaryFile() as other:
            repeated = self.export(other, "independent", 55, 85, True)
            self.verify(repeated, 55, 85, True)
            self.assertEqual(len(self.trace.read_text().splitlines()), 2)
        named = self.root / "user-owned-input"
        original = b"ordinary named stdin must stay untouched"
        named.write_bytes(original)
        with named.open("r+b") as handle:
            repeated = self.export(handle, "named", 55, 85, True)
        self.verify(repeated, 55, 85, True)
        self.assertEqual(named.read_bytes(), original)
        self.assertEqual(len(self.trace.read_text().splitlines()), 3)


if __name__ == "__main__":
    unittest.main()
