#!/usr/bin/env python3
"""Compare AppKit timeline invalidation, display cost and pixels with a local Git reference."""
import argparse
import json
import math
from pathlib import Path
import statistics
import subprocess
import tempfile

DRIVER = r'''
import AppKit
import QuartzCore

var draws = 0
var tiles = 0
var bars = 0
var invalidated: [CGRect] = []
@MainActor func recordDisplay(_ view: NSView) {
    draws += 1
    var rects: UnsafePointer<NSRect>?
    var count = 0
    view.getRectsBeingDrawn(&rects, count: &count)
    if let rects { invalidated.append(contentsOf: UnsafeBufferPointer(start: rects, count: count)) }
}

@MainActor func run() throws {
    _ = NSApplication.shared
    let dir = URL(fileURLWithPath: CommandLine.arguments[1])
    let window = NSWindow(contentRect: NSRect(x: -20000, y: -10000, width: 1000, height: 76),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let view = TimelineView(frame: NSRect(x: 0, y: 0, width: 1000, height: 76))
    window.contentView = view
    window.setFrameOrigin(NSPoint(x: -20000, y: -10000))
    window.orderBack(nil)
    defer { window.orderOut(nil) }
    print("AppKit backing scale", window.backingScaleFactor)

    let width = 1920, height = 1080
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    for i in stride(from: 0, to: pixels.count, by: 4) {
        pixels[i] = UInt8(truncatingIfNeeded: i / 4)
        pixels[i + 1] = UInt8(truncatingIfNeeded: i / (4 * width))
    }
    let cgImage = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: CGDataProvider(data: Data(pixels) as CFData)!, decode: nil,
        shouldInterpolate: true, intent: .defaultIntent)!
    for index in 0..<10 {
        view.setImage(NSImage(cgImage: cgImage, size: NSSize(width: width, height: height)), at: index)
    }
    view.setABMarkers(ABMarkerRenderState(a: 0.2, b: 0.7))

    func snapshot(_ label: String) throws {
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        try Data(bytes: rep.bitmapData!, count: rep.bytesPerRow * rep.pixelsHigh)
            .write(to: dir.appendingPathComponent(label))
        let w = Int(view.bounds.width) * 2, h = Int(view.bounds.height) * 2
        let retina = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32)!
        retina.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: retina)
        try Data(bytes: retina.bitmapData!, count: retina.bytesPerRow * retina.pixelsHigh)
            .write(to: dir.appendingPathComponent("2x" + label))
    }
    // A PDF export triggers AppKit's printing path. Raster it independently at both backing scales.
    func snapshotPDF(_ label: String) throws {
        let pdf = view.dataWithPDF(inside: view.bounds)
        let page = CGPDFDocument(CGDataProvider(data: pdf as CFData)!)!.page(at: 1)!
        for scale in [1, 2] {
            let w = Int(view.bounds.width) * scale, h = Int(view.bounds.height) * scale
            let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            context.drawPDFPage(page)
            try Data(bytes: context.data!, count: w * h * 4).write(to: dir.appendingPathComponent(label + "PDF" + String(scale) + ".raw"))
        }
    }
    func mouseEvent(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.convert(NSPoint(x: x, y: y), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0)!
    }
    func moveMouse(_ x: CGFloat, _ y: CGFloat) {
        view.mouseMoved(with: mouseEvent(.mouseMoved, x, y))
    }
    func display() {
        view.displayIfNeeded()
        CATransaction.flush()
    }
    for mode in ["images", "waveform"] {
        if mode == "waveform" { view.setWaveform((0..<400).map { abs(sin(Double($0) * 0.19)) }) }
        display()
        for trial in 0..<3 {
            draws = 0; tiles = 0; bars = 0; invalidated = []
            let cpuStart = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            let start = DispatchTime.now().uptimeNanoseconds
            for tick in 1...75 {
                view.playheadFraction = 0.025 + Double(tick) / 450
                display()
            }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            precondition(draws >= 75, "offscreen window did not actually draw")
            let cpu = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpuStart) / 1e6
            print("TIMING", mode, trial, elapsed, cpu, draws, tiles, bars)
        }
        if CommandLine.arguments.contains("--timing-only") { continue }
        for (step, update) in [
            ("before", { view.playheadFraction = 0.22 }),
            ("after", { view.playheadFraction = 0.69 }),
            ("hover", { moveMouse(515.5, 20) }),
            ("hoverTick", { view.playheadFraction = 0.11 }),
            ("exit", { view.mouseExited(with: NSEvent()) }),
            ("lane", { moveMouse(535, 66) })
        ] as [(String, () -> Void)] {
            invalidated = []
            update()
            display()
            let regions = invalidated
            // Capture after recording damage. cacheDisplay also exercises the full screenshot path.
            try snapshot(mode + step + ".raw")
            let scale = view.window!.backingScaleFactor
            let record = regions.map { [$0.minX, $0.minY, $0.width, $0.height].map(Double.init) }
            let value: [String: Any] = ["width": Int(view.bounds.width), "height": Int(view.bounds.height),
                                         "scale": scale, "dirty": record]
            try JSONSerialization.data(withJSONObject: value).write(to: dir.appendingPathComponent(mode + step + ".json"))
        }
        var started = 0, ended = 0, offsets: [Double] = []
        view.rangeDragStarted = { started += 1 }
        view.rangeDragChanged = { offsets.append($0) }
        view.rangeDragEnded = { ended += 1 }
        let handle = view.rangeDragHandleRect!
        precondition(view.hitTest(NSPoint(x: handle.midX, y: handle.midY)) === view)
        view.mouseDown(with: mouseEvent(.leftMouseDown, handle.midX, handle.midY))
        display()
        try snapshot(mode + "drag.raw")
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, handle.midX + 50, handle.midY))
        view.mouseUp(with: mouseEvent(.leftMouseUp, handle.midX + 50, handle.midY))
        display()
        precondition(started == 1 && ended == 1 && offsets == [0.05, 0.05])
        view.setFrameSize(NSSize(width: 883, height: 76))
        display()
        try snapshot(mode + "resize.raw")
        try snapshotPDF(mode)
        view.setFrameSize(NSSize(width: 1000, height: 76))
        display()
    }
}
try run()
'''

def build(source, path):
    view = source[:source.index("enum TimelineMath")]
    view = view.replace("override func draw(_ dirtyRect: NSRect) {",
                        "override func draw(_ dirtyRect: NSRect) {\n        recordDisplay(self)")
    view = view.replace("image.draw(in:", "tiles += 1; image.draw(in:")
    view = view.replace("if needsToDraw(bar) { bar.fill()", "if needsToDraw(bar) { bars += 1; bar.fill()")
    view = view.replace("NSColor.systemBlue.withAlphaComponent(0.75).setFill(); NSRect(",
                        "bars += 1; NSColor.systemBlue.withAlphaComponent(0.75).setFill(); NSRect(")
    (path / "Timeline.swift").write_text(view + source[source.index("enum ThumbnailCropMath"):])
    (path / "main.swift").write_text(DRIVER)
    subprocess.run(["swiftc", "-swift-version", "6", "-O", "Timeline.swift", "main.swift", "-o", "check"], cwd=path, check=True)


def verify(old, new):
    for p in old.glob("*.raw"):
        if p.read_bytes() != (new / p.name).read_bytes():
            raise SystemExit(f"AppKit pixel mismatch: {p.name}")
    for mode in ["images", "waveform"]:
        for prefix in ["", "2x"]:
            previous = None
            for step in ["before", "after", "hover", "hoverTick", "exit", "lane"]:
                pixels = (new / f"{prefix}{mode}{step}.raw").read_bytes()
                state = json.loads((new / f"{mode}{step}.json").read_text())
                if previous is not None:
                    w, h, scale = state["width"], state["height"], (2 if prefix else state["scale"])
                    pw, ph = int(w * scale), int(h * scale)
                    assert len(pixels) == pw * ph * 4
                    # Pixels that AppKit did not repaint must already have the expected final value.
                    allowed = bytearray(pw * ph)
                    for x, y, width, height in state["dirty"]:
                        left, right = max(0, math.floor(x * scale)), min(pw, math.ceil((x + width) * scale))
                        for row in range(max(0, math.floor((h-y-height)*scale)), min(ph, math.ceil((h-y)*scale))):
                            allowed[row*pw+left:row*pw+right] = bytes([1]) * (right-left)
                    changed = {index // 4 for index, (a, b) in enumerate(zip(previous, pixels)) if a != b}
                    assert all(allowed[i] for i in changed), f"missing damage in {mode} {step}"
                    if step in ["after", "hover", "exit"]:
                        assert changed, f"unchanged cursor pixels in {mode} {step}"
                    if step == "hoverTick":
                        assert not changed and not state["dirty"], "playback repainted under hover"
                previous = pixels


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    file = "Sources/MediaPreview/TimelineView.swift"
    old = subprocess.check_output(["git", "-C", root, "show", f"{args.baseline}:{file}"], text=True)
    with tempfile.TemporaryDirectory() as tmp:
        dirs = []
        for name, source in [("baseline", old), ("candidate", (root / file).read_text())]:
            path = Path(tmp) / name
            path.mkdir()
            dirs.append(path)
            build(source, path)
        series = {}
        for run, path in enumerate([*dirs, *reversed(dirs)]):
            command = [path / "check", path] + (["--timing-only"] if run >= 2 else [])
            result = subprocess.check_output(command, text=True)
            print(path.name, result, sep="\n")
            for line in result.splitlines():
                if line.startswith("TIMING "):
                    _, mode, _, wall, cpu, draws, tiles, bars = line.split()
                    series.setdefault((path.name, mode), []).append((float(wall), float(cpu)))
        for key, timings in series.items():
            wall, cpu = map(statistics.median, zip(*timings))
            print(*key, f"median ms per 75 real draws: {wall:.2f} wall, {cpu:.2f} process CPU")
        verify(*dirs)
        print("PASS all full-view snapshots and old/new cursor damage")
if __name__ == "__main__":
    main()
