#!/usr/bin/env python3
"""Typecheck one fixed copy of Cutty's production sources against explicit SDK/compiler pairs."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", nargs=2, metavar=("MACOS_SDK", "SWIFTC"), action="append",
                        required=True, help="repeat for each SDK and its matching swiftc executable")
    parser.add_argument("--source-root", type=Path, default=Path(__file__).resolve().parents[2],
                        help="Cutty checkout or source snapshot containing Package.swift")
    args = parser.parse_args()

    for sdk, compiler in args.pair:
        if not (Path(sdk) / "SDKSettings.plist").is_file():
            parser.error(f"macOS SDK missing SDKSettings.plist: {sdk}")
        if not Path(compiler).is_file() or not os.access(compiler, os.X_OK):
            parser.error(f"swiftc is not executable: {compiler}")

    root = args.source_root
    manifest = (root / "Package.swift").read_text()
    # Accept the manifest's SwiftPM platform constant or the equivalent version string.
    version = re.search(r'\.macOS\(\s*(?:\.v(\d+(?:_\d+)*)|"(\d+(?:\.\d+)*)")\s*\)', manifest)
    if not version:
        parser.error("cannot determine minimum macOS deployment version from Package.swift")
    minimum = (version[1] or version[2]).replace("_", ".")
    if "." not in minimum:
        minimum += ".0"
    source_dir = root / "Sources/MediaPreview"
    sources = sorted(source_dir.rglob("*.swift"))
    if not sources:
        parser.error(f"no production .swift files under {source_dir}")

    with tempfile.TemporaryDirectory(prefix="cutty-sdk-matrix-") as tmp:
        workspace = Path(tmp)
        frozen = []
        for source in sources:
            destination = workspace / "sources" / source.relative_to(source_dir)
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(source.read_bytes())
            destination.chmod(0o444)
            frozen.append(str(destination))
        failed = False
        for index, (sdk, compiler) in enumerate(args.pair):
            for arch in ["arm64", "x86_64"]:
                target = f"{arch}-apple-macosx{minimum}"
                print(f"TYPECHECK {target} | {sdk} | {compiler}", flush=True)
                result = subprocess.run([str(Path(compiler).absolute()), "-typecheck", "-parse-as-library",
                    "-swift-version", "6", "-module-name", "MediaPreview", "-sdk", str(Path(sdk).absolute()),
                    "-target", target, "-module-cache-path", str(workspace / f"cache-{index}-{arch}"), *frozen])
                print(f"{'PASS' if result.returncode == 0 else 'FAIL'} {target} | {sdk}", flush=True)
                failed |= result.returncode != 0
        return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
