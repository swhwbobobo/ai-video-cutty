"""Real process entry points for smart-trim integration tests."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import unittest

from Resources import smart_trim as smart

SCRIPT = Path(smart.__file__)
requires_ffmpeg = unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg and ffprobe required")


def worker_command(source, output, start, end, *flags, script=SCRIPT, ffmpeg="ffmpeg", ffprobe="ffprobe"):
    return [sys.executable, "-I", script, "--ffmpeg", ffmpeg, "--ffprobe", ffprobe, "--source", source,
            "--destination", output, "--start", str(start), "--end", str(end), *flags]


def run_worker(*args, timeout=30, stdin=None, **kwargs):
    return subprocess.run(worker_command(*args, **kwargs), stdin=stdin, capture_output=True, text=True, timeout=timeout)


def probe_json(path, *fields, ffprobe="ffprobe"):
    return json.loads(subprocess.check_output([ffprobe, "-v", "error", *fields, "-of", "json", path], timeout=30))
