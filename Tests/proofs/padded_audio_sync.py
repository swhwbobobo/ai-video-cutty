"""Check real padded exports against a common presentation clock. macOS, Swift 6 and FFmpeg."""
import argparse
import array
import itertools
import json
import math
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]

# Only the original process entry point is disabled. This driver invokes the
# production planner and launches its unmodified argument array.
DRIVER = """
import AVFoundation
import Foundation
@main
struct ExportProbe {
    static func main() throws {
        let a = CommandLine.arguments
        let source = URL(fileURLWithPath: a[1])
        let output = URL(fileURLWithPath: a[2])
        let rate = Double(a[3])!
        let start = Double(a[4])!
        let end = Double(a[5])!
        let scope = VideoExportScope.ab(CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 48000),
            duration: CMTime(seconds: end-start, preferredTimescale: 48000)))
        let placement: VideoExportBlackPaddingPlacement = a[6] == "head" ? .head : a[6] == "freeze" ? .headFreeze : .tail
        let padding = try VideoExportDurationPadding.make(scope: scope, playbackRate: rate,
            targetDuration: (end-start)/rate + 0.5, placement: placement)
        let plan = FFmpegTrimExportPlan.make(sourceURL: source, mediaKind: .video)!
        let args = plan.arguments(sourceURL: source, destinationURL: output, scope: scope,
            playbackRate: rate, sourceHasAudio: !a.contains("--mute"), durationPadding: padding)
        try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(args))
    }
}
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--revision", help="compile the production Swift files from this Git revision")
    parser.add_argument("--media", type=Path, action="append", default=[], help="also compare pictures and audio of a real source at 2x")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as work:
        folder = Path(work)
        relative = Path("Sources/MediaPreview")
        if args.revision:
            files = subprocess.check_output(["git", "ls-tree", "-r", "--name-only", args.revision, str(relative)],
                                            cwd=ROOT, text=True).splitlines()
            sources = {Path(f).name: subprocess.check_output(["git", "show", f"{args.revision}:{f}"],
                       cwd=ROOT, text=True) for f in files if f.endswith(".swift")}
        else:
            sources = {p.name: p.read_text() for p in (ROOT / relative).glob("*.swift")}
        assert sources["App.swift"].count("\n@main\n") == 1
        sources["App.swift"] = sources["App.swift"].replace("\n@main\n", "\n")
        sources["Probe.swift"] = DRIVER
        for name, body in sources.items():
            (folder / name).write_text(body)
        binary = folder / "probe"
        subprocess.run(["xcrun", "swiftc", "-suppress-warnings", "-swift-version", "6", "-parse-as-library",
                        *sorted(folder.glob("*.swift")), "-o", binary], check=True)
        ffmpeg = shutil.which("ffmpeg")
        if not ffmpeg:
            raise SystemExit("ffmpeg is required")
        ff = [ffmpeg, "-nostdin", "-v", "error"]
        failures = []
        count = 0
        for origin, video_delay in [(0, 0), (3, 0.75)]:
            source = folder / f"source-{origin}.mov"
            subprocess.run([*ff, "-itsoffset", str(video_delay), "-f", "lavfi", "-i",
                "color=blue:s=32x24:r=24:d=0.5[b];color=red:s=32x24:r=24:d=2.5[r];[b][r]concat=n=2:v=1:a=0",
                "-itsoffset", "0.75", "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000:duration=1.75",
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1.375",
                "-itsoffset", "2", "-f", "lavfi", "-i", "sine=frequency=660:sample_rate=48000:duration=0.5",
                "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:a", "-fps_mode", "passthrough",
                "-c:v", "libx264", "-c:a", "pcm_s16le", "-output_ts_offset", str(origin), source], check=True)
            streams = probe(source)["streams"]
            assert [float(t["start_time"]) for t in streams] == [origin+video_delay, origin+0.75, origin, origin+2]
            for start, rate, placement in itertools.product([0.25, 1.0], [0.5, 1, 2], ["head", "tail", "freeze"]):
                end = 1.75
                head = 0.5 if placement != "tail" else 0
                output = folder / f"{origin}-{start}-{rate}-{placement}.mp4"
                argv = json.loads(subprocess.check_output([binary, source, output, str(rate), str(start),
                                                           str(end), placement]))
                subprocess.run([ffmpeg, *argv], check=True, stdout=subprocess.DEVNULL, timeout=30)
                tracks = probe(output)["streams"]
                issues = []
                for n, (on, off) in enumerate([(0.75, 2.5), (0, 1.375), (2, 2.5)]):
                    overlap = min(end, off) > max(start, on)
                    if n >= sum(t["codec_type"] == "audio" for t in tracks):
                        if overlap:
                            issues.append(f"missing audio {n}")
                        continue
                    # Fill any initial stream offset onto the common movie clock for measuring samples.
                    pcm = array.array("h")
                    pcm.frombytes(subprocess.check_output([*ff, "-i", output, "-map", f"0:a:{n}", "-af",
                        "aresample=8000:first_pts=0", "-ac", "1", "-f", "s16le", "-"]))
                    audible = [i for i, value in enumerate(pcm) if abs(value) >= 500]
                    if overlap:
                        expected = [head+(max(start,on)-start)/rate, head+(min(end,off)-start)/rate]
                        actual = [audible[0]/8000, audible[-1]/8000] if audible else [-1, -1]
                        if max(abs(x-y) for x,y in zip(expected,actual)) > 0.065:
                            issues.append(f"audio {n}: expected {expected}, got {actual}")
                    elif audible:
                        issues.append(f"audio {n} leaks outside selection")
                # Check a decoded picture transition against the same clock as the PCM.
                transition = video_delay + 0.5
                if start < transition < end:
                    rgb = subprocess.check_output([*ff, "-i", output, "-map", "0:v", "-vf", "scale=1:1",
                        "-fps_mode", "passthrough", "-pix_fmt", "rgb24", "-f", "rawvideo", "-"])
                    times = probe(output, "-select_streams", "v:0", "-show_frames")["frames"]
                    assert len(times)*3 == len(rgb)
                    red = next((float(f["best_effort_timestamp_time"]) for i,f in enumerate(times)
                                if rgb[3*i] > 170 and rgb[3*i+2] < 30), -1)
                    target = head+(transition-start)/rate
                    if abs(red-target) > 1/24 + 0.001:
                        issues.append(f"red: expected {target}, got {red}")
                label = f"origin={origin} A={start} rate={rate} {placement}"
                count += 1
                print(f"{'FAIL' if issues else 'PASS'} {label} {'; '.join(issues)}", flush=True)
                if issues:
                    failures.append(label)
        check_short_video(ff, binary, folder)
        check_pre_video(ff, binary, folder)
        for file in args.media:
            check_recording(ff, binary, file.resolve(), folder)
        if failures:
            raise SystemExit(f"{len(failures)}/{count} exports failed")


def check_pre_video(ff, binary, folder):
    source = folder / "late-video.mov"
    subprocess.run([*ff, "-itsoffset", "1", "-f", "lavfi", "-i", "color=red:s=32x24:r=24:d=1",
        "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=2", "-fps_mode", "passthrough",
        "-c:v", "libx264", "-c:a", "pcm_s16le", source], check=True)
    for placement, muted in itertools.product(["head", "freeze", "tail"], [False, True]):
        output = folder / f"before-{placement}-{muted}.mp4"
        argv = json.loads(subprocess.check_output([binary, source, output, "1", "0.25", "0.75", placement,
                                                  *(["--mute"] if muted else [])]))
        subprocess.run([ff[0], *argv], check=True, stdout=subprocess.DEVNULL, timeout=30)
        streams = probe(output)["streams"]
        assert [s["codec_type"] for s in streams] == (["video"] if muted else ["video", "audio"])
        assert abs(float(streams[0]["duration"])-1) < 0.002, streams
        rgb = subprocess.check_output([*ff, "-i", output, "-map", "0:v", "-vf", "scale=1:1",
            "-fps_mode", "passthrough", "-pix_fmt", "rgb24", "-f", "rawvideo", "-"])
        assert len(rgb) == 24*3 and max(rgb) < 12, (placement, muted, len(rgb))
    print("PASS selection entirely before first picture: 6 placement and mute combinations", flush=True)


def check_short_video(ff, binary, folder):
    source = folder / "short-video.mov"
    subprocess.run([*ff, "-f", "lavfi", "-i", "color=red:s=32x24:r=24:d=1",
        "-f", "lavfi", "-i", "sine=sample_rate=48000:duration=2", "-c:v", "libx264",
        "-c:a", "pcm_s16le", source], check=True)
    for start, placement, muted in itertools.product([0, 1.25], ["head", "freeze", "tail"], [False, True]):
        output = folder / f"short-{start}-{placement}-{muted}.mp4"
        argv = json.loads(subprocess.check_output([binary, source, output, "1", str(start), "2", placement,
                                                   *(["--mute"] if muted else [])]))
        subprocess.run([ff[0], *argv], check=True, stdout=subprocess.DEVNULL, timeout=30)
        streams = probe(output)["streams"]
        assert [s["codec_type"] for s in streams] == (["video"] if muted else ["video", "audio"])
        assert abs(float(streams[0]["duration"])-(2.5-start)) < 0.002, (placement, muted, "video duration", streams[0]["duration"])
        rgb = subprocess.check_output([*ff, "-i", output, "-ss", str(2.25-start), "-map", "0:v", "-frames:v", "1",
            "-vf", "scale=1:1", "-pix_fmt", "rgb24", "-f", "rawvideo", "-"])
        assert len(rgb) == 3 and max(rgb) < 12, (placement, muted, "last quarter second", rgb)
    print("PASS short video / longer audio: 12 partial/empty video overlap, placement and mute combinations", flush=True)


def check_recording(ff, binary, source, folder):
    # The reference selects original frames and audio directly. The export
    # uses the application planner. Decode both onto a small comparison grid.
    output = folder / "recording.mp4"
    output.unlink(missing_ok=True)
    argv = json.loads(subprocess.check_output([binary, source, output, "2", "0.5", "1.5", "head"]))
    subprocess.run([ff[0], *argv], check=True, stdout=subprocess.DEVNULL, timeout=120)
    def audio(path, filters):
        samples = array.array("h")
        samples.frombytes(subprocess.check_output([*ff, "-i", path, "-map", "0:a:0", "-af", filters,
            "-ac", "1", "-ar", "8000", "-f", "s16le", "-"]))
        return samples
    ref = audio(source, "atrim=start=0.5:end=1.5,atempo=2")
    actual = audio(output, "atrim=start=0.5:end=1.0")
    n = min(len(ref), len(actual), 3840)
    assert n > 3200
    corr = sum(x*y for x,y in zip(ref[:n],actual[:n])) / math.sqrt(
        sum(x*x for x in ref[:n])*sum(y*y for y in actual[:n]))
    assert corr > 0.94, (source.name, "audio correlation", corr)
    def pictures(path, filters):
        raw = subprocess.check_output([*ff, "-i", path, "-map", "0:v:0", "-vf", filters+",scale=8:8",
                     "-fps_mode", "passthrough", "-pix_fmt", "rgb24", "-f", "rawvideo", "-"])
        return [raw[i:i+192] for i in range(0,len(raw),192)]
    src = pictures(source, "trim=start=0.5:end=1.5")
    out = pictures(output, "trim=start=0.5:end=1.0")
    assert len(src) == len(out) and src, (source.name, "frame count", len(src), len(out))
    err = max(sum(abs(x-y) for x,y in zip(a,b))/192 for a,b in zip(src,out))
    assert err < 9, (source.name, "maximum frame mean absolute error", err)
    print(f"PASS real source {source.name}: {len(src)} selected frames, worst RGB MAE {err:.2f}/255, "
          f"decoded audio correlation {corr:.4f}", flush=True)


def probe(path, *options):
    return json.loads(subprocess.check_output(["ffprobe", "-v", "error", *options,
                                               "-show_streams", "-of", "json", path]))


if __name__ == "__main__":
    main()
