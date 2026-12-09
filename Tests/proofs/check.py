"""Run independently from the application build. Requires Python 3 and macOS Swift."""
import argparse
import ast
import itertools
import math
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent


def source(path, revision):
    if revision:
        return subprocess.check_output(
            ["git", "show", f"{revision}:{path}"], cwd=ROOT, text=True
        )
    return (ROOT / path).read_text()


def declaration(text, name):
    """Extract a complete top-level declaration using the project's unindented closing braces."""
    match = re.search(r"^(?:enum|struct) " + re.escape(name) + r"\b.*?^\}", text, re.M | re.S)
    if match is None:
        raise ValueError(f"missing declaration: {name}")
    return match.group()


def check_partition(text):
    # Compile the production function itself, without executing the media entry point.
    function = next(x for x in ast.parse(text).body if getattr(x, "name", "") == "split_segments")
    namespace = {}
    exec(compile(ast.Module([function], []), "smart_trim.py", "exec"), namespace)
    count = 0
    for n in range(1, 10):
        for bits in itertools.product([False, True], repeat=n):
            keys = [k for k, present in enumerate(bits) if present]
            for a, b in itertools.combinations(range(n + 1), 2):
                selected = [k for k in keys + [n] if a <= k <= b]
                expected = ["encode"] * (b - a)
                if len(selected) >= 2:
                    for i in range(selected[0], selected[-1]):
                        expected[i - a] = "copy"
                # Noncanonical input verifies production sorting and deduplication.
                pieces = namespace["split_segments"](a, b, keys[::-1] + keys, n)
                cursor = a
                observed = []
                for mode, start, end in pieces:
                    assert start == cursor < end <= b, (n, keys, a, b, pieces)
                    observed.extend([mode] * (end - start))
                    cursor = end
                assert cursor == b and observed == expected and len(pieces) <= 3
                count += 1
    print(f"GOP exhaustive up to 9 frames: {count} selections", flush=True)


def check_full_packets(text):
    names = {"verify_full_packets", "TrimError"}
    declarations = [x for x in ast.parse(text).body if getattr(x, "name", "") in names]
    namespace = {"math": math}
    exec(compile(ast.Module(declarations, []), "smart_trim.py", "exec"), namespace)
    verify = namespace["verify_full_packets"]
    sequences = 0
    # The two tracks intentionally share payload hashes; order and presentation
    # timestamps must still be matched independently of mux interleaving.
    for tracks in itertools.product(range(3), repeat=2):
        before = []
        after = []
        for track, count in enumerate(tracks):
            for i in range(count):
                payload = "same" if i == 0 else "next"
                before.append(dict(stream_index=track + 3, data_hash=payload, pts_time=str(i + 4)))
                after.append(dict(stream_index=track, data_hash=payload, pts_time=str(i)))
        for order in itertools.permutations(after):
            for variant in [order, order[:-1], order + order[:1]]:
                expected = all([p for p in variant if p["stream_index"] == track] ==
                               [p for p in after if p["stream_index"] == track] for track in range(2))
                try:
                    verify(before, variant, [3, 4], [.001, .001], 4)
                    accepted = True
                except namespace["TrimError"]:
                    accepted = False
                assert accepted == expected, (before, variant)
                sequences += 1
    print(f"Per-track order and multiplicity: {sequences} remux sequences", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--revision", help="read production declarations from this Git revision")
    parser.add_argument("--clock-and-canvas", action="store_true", help="replay the two 3857b25 regressions only")
    args = parser.parse_args()
    if args.clock_and_canvas:
        app = source("Sources/MediaPreview/App.swift", args.revision)
        names = ["PlaybackTimecode", "VideoExportResolutionPreset", "VideoExportResolutionError",
                 "VideoExportDimensionAxis", "VideoExportDimensions", "VideoExportResolutionPlan"]
        sections = ["import AppKit"] + [declaration(app, name) for name in names]
        sections.append("""
let label = PlaybackTimecode.string(time: 26.0 / 24, frameRate: 24)
let scaled = try? VideoExportResolutionPlan.make(inputSize: CGSize(width: 1920, height: 1080), preset: .custom,
    customWidth: 2_147_483_646, customHeight: 1_210_000_000, scalesContent: true)
print("frame 26 at 24 fps:", label, "; oversized fill width:", scaled.map { String($0.contentDimensions.width) } ?? "rejected")
exit(label == "00:01.02" && scaled == nil ? 0 : 1)
""")
        with tempfile.TemporaryDirectory(prefix="cutty-regressions-") as directory:
            path = Path(directory) / "main.swift"
            path.write_text("\n".join(sections))
            raise SystemExit(subprocess.run(["xcrun", "swift", str(path)]).returncode)
    check_partition(source("Resources/smart_trim.py", args.revision))
    targets = {
        "TimelineView": ["ABMarkerRenderState", "ABLoopMath"],
        "App": ["ABMarkerState", "ABLoopExactSeekRequest", "ABLoopExactSeekCommand",
                "ABLoopExactSeekCoordinator"],
        "Metadata": ["MediaMetadata", "MediaMetadataStage", "MediaMetadataUpdate",
                     "MetadataProgression", "MetadataFormatter", "MetadataError"],
        "CropEditor": ["VideoDisplayTransform"],
    }
    sections = ["import AppKit", "import Foundation", "import AVFoundation"]
    for module, names in targets.items():
        text = source(f"Sources/MediaPreview/{module}.swift", args.revision)
        sections.extend(declaration(text, name) for name in names)
    if not args.revision:
        check_full_packets(source("Resources/smart_trim.py", None))
        app = source("Sources/MediaPreview/App.swift", None)
        export_types = ["ImageJPEGCompressionTarget", "VideoExportDimensions", "VideoExportResolutionPreset",
                        "VideoExportDimensionAxis", "VideoExportResolutionError", "VideoCanvasFitPlan",
                        "VideoExportResolutionPlan", "VideoTargetSizeExportPlanError", "VideoTargetSizeExportPlan",
                        "ABTrimExportPlan", "PlaybackTimecode"]
        sections.extend(declaration(app, name) for name in export_types)
        # Only the error description refers to this presentation helper. Keep its real body.
        formatter = re.search(r"^    static func displaySeconds\b.*?^    \}", app, re.M | re.S)
        if formatter is None:
            raise ValueError("missing duration formatter")
        sections.append("enum VideoExportDurationPadding {\n" + formatter.group() + "\n}")
        sections.append((HERE / "export_contracts.swift").read_text())
    sections.append((HERE / "contracts.swift").read_text())
    with tempfile.TemporaryDirectory(prefix="cutty-contracts-") as directory:
        path = Path(directory) / "main.swift"
        path.write_text("\n".join(sections))
        executable = Path(directory) / "check"
        subprocess.run(["xcrun", "swiftc", str(path), "-o", str(executable)], check=True)
        raise SystemExit(subprocess.run([str(executable)]).returncode)


if __name__ == "__main__":
    main()
