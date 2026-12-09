import Accelerate
import AppKit
import os
import AVFoundation
import AVKit

struct ABMarkerRenderState: Equatable {
    let a: Double?
    let b: Double?

    var range: ClosedRange<Double>? {
        guard let a, let b, a < b else { return nil }
        return a...b
    }
}

final class TimelineView: NSView {
    static let thumbnailCount = 10
    var thumbnailGeometryChanged: (() -> Void)?
    var thumbnailCellPixels: CGSize { convertToBacking(thumbnailRect(0)).size }
    override func layout() { super.layout(); thumbnailGeometryChanged?() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); thumbnailGeometryChanged?() }
    var hoverChanged: ((Double) -> Void)?; var hoverStarted: (() -> Void)?; var hoverEnded: (() -> Void)?
    var rangeDragStarted: (() -> Void)?
    /// Offset from mouse-down, not from the previous mouse event.
    var rangeDragChanged: ((Double) -> Void)?
    var rangeDragEnded: (() -> Void)?
    private var rangeDragStartX: CGFloat?
    private var didDragRange = false
    private let rangeLaneHeight: CGFloat = 18
    var rangeDragHandleRect: NSRect? {
        guard let range = markers.range, bounds.width > 0 else { return nil }
        let width = min(bounds.width, max(32, bounds.width * (range.upperBound - range.lowerBound)))
        let center = bounds.width * (range.lowerBound + range.upperBound) / 2
        return NSRect(x: max(0, min(bounds.width - width, center - width / 2)), y: bounds.height - rangeLaneHeight + 1, width: width, height: rangeLaneHeight - 2)
    }
    var playheadFraction: Double = 0 {
        didSet {
            if hoverFraction == nil { invalidateCursor(from: oldValue, to: playheadFraction) }
        }
    }
    private enum ContentMode { case thumbnails, waveform }
    private var hoverFraction: Double? {
        didSet {
            invalidateCursor(from: oldValue ?? playheadFraction, to: hoverFraction ?? playheadFraction)
            guard contentMode == .thumbnails else { return }
            let previous = oldValue.map(thumbnailIndex)
            let next = hoverFraction.map(thumbnailIndex)
            guard previous != next else { return }
            for index in [previous, next].compactMap({ $0 }) {
                setNeedsDisplay(thumbnailRect(index).insetBy(dx: -1, dy: -1))
            }
        }
    }

    private func invalidateCursor(from previous: Double, to next: Double) {
        guard previous != next else { return }
        // Each strip covers the 1.5-point stroke and its antialiased edge at either backing scale.
        for fraction in [previous, next] where fraction.isFinite {
            setNeedsDisplay(NSRect(x: bounds.width * fraction - 2, y: 0, width: 4,
                                   height: max(0, bounds.height - rangeLaneHeight)))
        }
    }

    private func thumbnailIndex(_ fraction: Double) -> Int { min(images.count - 1, Int(fraction * Double(images.count))) }

    private func thumbnailRect(_ index: Int) -> NSRect {
        let width = bounds.width / CGFloat(images.count)
        return NSRect(x: CGFloat(index) * width + 1, y: 1, width: max(0, width - 2),
                      height: max(0, bounds.height - rangeLaneHeight) - 2)
    }

    private var images = Array<NSImage?>(repeating: nil, count: TimelineView.thumbnailCount); private var waveform: [CGFloat] = []; private var contentMode: ContentMode = .thumbnails; private var markers = ABMarkerRenderState(a: nil, b: nil); private var tracking: NSTrackingArea?
    override func updateTrackingAreas() { if let tracking { removeTrackingArea(tracking) }; let area = NSTrackingArea(rect: bounds, options: [.activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved], owner: self, userInfo: nil); addTrackingArea(area); tracking = area; super.updateTrackingAreas() }
    func setImage(_ image: NSImage, at index: Int) {
        guard images.indices.contains(index) else { return }
        if image.size.width > 0, image.size.height > 0 { images[index] = image }
        else if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) { images[index] = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height)) }
        else { images[index] = image }
        contentMode = .thumbnails; needsDisplay = true
    }
    func setWaveform(_ values: [CGFloat]) { waveform = values.map { max(0, min(1, $0)) }; contentMode = .waveform; needsDisplay = true }
    func setABMarkers(_ markers: ABMarkerRenderState) {
        self.markers = markers; needsDisplay = true
        toolTip = markers.range == nil ? "输入目标时长并回车，或设置 A/B 后，可拖动顶部黄色条整体移动选区" : "拖动顶部黄色条：同时移动 A/B，区间时长保持不变"
        window?.invalidateCursorRects(for: self)
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        if let handle = rangeDragHandleRect { addCursorRect(handle, cursor: .openHand) }
    }
    override func mouseEntered(with event: NSEvent) { update(event) }
    override func mouseMoved(with event: NSEvent) { update(event) }
    override func mouseExited(with event: NSEvent) { leaveContent() }
    private func leaveContent() {
        guard hoverFraction != nil else { return }
        hoverFraction = nil
        hoverEnded?()
    }

    private func update(_ event: NSEvent) {
        guard rangeDragStartX == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), point.y < bounds.maxY - rangeLaneHeight else { leaveContent(); return }
        if hoverFraction == nil { hoverStarted?() }
        let fraction = (point.x - bounds.minX) / bounds.width
        hoverFraction = fraction
        hoverChanged?(fraction)
    }
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard rangeDragHandleRect?.contains(point) == true else { update(event); return }
        leaveContent()
        rangeDragStartX = point.x
        didDragRange = false
        NSCursor.closedHand.push()
        needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start = rangeDragStartX else { update(event); return }
        let point = convert(event.locationInWindow, from: nil)
        if !didDragRange {
            guard point.x != start else { return }
            didDragRange = true
            rangeDragStarted?()
        }
        rangeDragChanged?(Double((point.x - start) / max(bounds.width, 1)))
    }
    override func mouseUp(with event: NSEvent) {
        guard rangeDragStartX != nil else { return }
        if didDragRange { mouseDragged(with: event) }
        rangeDragStartX = nil
        NSCursor.pop()
        if didDragRange { rangeDragEnded?() }
        update(event)
        if didDragRange && hoverFraction == nil { hoverEnded?() }
        didDragRange = false
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.12, alpha: 1).setFill(); bounds.fill()
        let contentHeight = max(0, bounds.height - rangeLaneHeight)
        if contentMode == .waveform, !waveform.isEmpty {
            let width = bounds.width / CGFloat(waveform.count)
            NSColor.systemBlue.withAlphaComponent(0.75).setFill()
            for (index, value) in waveform.enumerated() {
                let height = max(2, contentHeight * value)
                let bar = NSRect(x: CGFloat(index) * width + 1, y: (contentHeight - height) / 2,
                                 width: max(1, width - 2), height: height)
                if needsToDraw(bar) { bar.fill() }
            }
        }
        if contentMode == .thumbnails {
            for (index, image) in images.enumerated() {
                let rect = thumbnailRect(index)
                guard needsToDraw(rect.insetBy(dx: -1, dy: -1)) else { continue }
                if let image {
                    image.draw(in: rect, from: ThumbnailCropMath.sourceCrop(imageSize: image.size, filling: rect.size),
                               operation: .sourceOver, fraction: 1, respectFlipped: true,
                               hints: [.interpolation: NSImageInterpolation.high])
                } else {
                    NSColor(calibratedWhite: 0.2, alpha: 1).setFill()
                    rect.fill()
                }
                NSColor.black.withAlphaComponent(0.55).setStroke()
                NSBezierPath(rect: rect).stroke()
            }
            if let hoverFraction {
                NSColor.systemBlue.setStroke()
                let path = NSBezierPath(rect: thumbnailRect(thumbnailIndex(hoverFraction)))
                path.lineWidth = 2
                path.stroke()
            }
        }
        if let range = markers.range {
            NSColor.black.withAlphaComponent(0.45).setFill(); NSRect(x: 0, y: 0, width: bounds.width * range.lowerBound, height: bounds.height).fill(); NSRect(x: bounds.width * range.upperBound, y: 0, width: bounds.width * (1 - range.upperBound), height: bounds.height).fill()
        }
        for (fraction, label) in [(markers.a, "A"), (markers.b, "B")] {
            guard let fraction else { continue }
            let x = bounds.width * fraction; NSColor.systemYellow.setStroke(); let path = NSBezierPath(); path.move(to: NSPoint(x: x, y: 0)); path.line(to: NSPoint(x: x, y: bounds.height)); path.lineWidth = 2; path.stroke()
            let text = NSAttributedString(string: label, attributes: [.font: NSFont.boldSystemFont(ofSize: 10), .foregroundColor: NSColor.systemYellow]); text.draw(at: NSPoint(x: min(max(2, x + 3), bounds.width - 12), y: contentHeight - 14))
        }
        let x = bounds.width * (hoverFraction ?? playheadFraction); NSColor.white.withAlphaComponent(0.9).setStroke(); let line = NSBezierPath(); line.move(to: NSPoint(x: x, y: 0)); line.line(to: NSPoint(x: x, y: bounds.height)); line.lineWidth = 1.5; line.stroke()
        let lane = NSRect(x: 0, y: contentHeight, width: bounds.width, height: rangeLaneHeight)
        guard needsToDraw(lane) else { return }
        NSColor(calibratedWhite: 0.08, alpha: 1).setFill()
        lane.fill()
        if let handle = rangeDragHandleRect {
            NSColor.systemYellow.withAlphaComponent(rangeDragStartX == nil ? 0.8 : 1).setFill()
            NSBezierPath(roundedRect: handle, xRadius: 4, yRadius: 4).fill()
            let text = NSAttributedString(string: handle.width >= 110 ? "↔  移动 A/B  ↔" : "↔", attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.black])
            text.draw(at: NSPoint(x: handle.midX - text.size().width / 2, y: handle.midY - text.size().height / 2))
        }
    }
}

enum TimelineMath { static func time(fraction: Double, duration: Double) -> Double { max(0, min(1, fraction)) * max(0, duration) } }
enum WaveformMath {
    static func bars(count: Int) -> [CGFloat] { guard count > 0 else { return [] }; return (0..<count).map { 0.18 + 0.72 * abs(sin(Double($0) * 0.47)) } }
    static func normalized(_ values: [CGFloat]) -> [CGFloat] {
        guard let peak = values.max(), peak > 0 else { return values.map { _ in 0 } }
        return values.map { min(1, max(0, $0 / peak)) }
    }
}

/// Cancellation is checked between every decoded PCM buffer so closing the panel does not
/// publish stale waveform UI updates.
final class WaveformExtraction: Sendable {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    func cancel() { cancelled.withLock { $0 = true } }
    var isCancelled: Bool { cancelled.withLock { $0 } }
}

enum WaveformReader {
    static let preferredBarCount = 240

    /// Each interleaved PCM frame belongs to exactly one half-open time bin.
    /// Work in source-sample units so changing the decoder's buffer size does
    /// not move a peak into the next bin or fill a later silent section.
    static func accumulate(_ samples: UnsafeBufferPointer<Float>, channels: Int, startFrame: Double,
                           assetFrames: Double, into peaks: inout [CGFloat]) {
        guard channels > 0, !peaks.isEmpty, startFrame.isFinite, assetFrames.isFinite, assetFrames > 0 else { return }
        let count = samples.count / channels
        guard count > 0, startFrame < assetFrames, startFrame + Double(count) > 0 else { return }
        let bins = Double(peaks.count)
        var bin = Int(max(0, min(bins - 1, (startFrame / assetFrames * bins).rounded(.down))))
        var first = Int(min(Double(count), max(0, (-startFrame).rounded(.up))))
        while bin < peaks.count && first < count {
            let boundary = assetFrames * Double(bin + 1) / bins
            let end = Int(min(Double(count), max(0, (boundary - startFrame).rounded(.up))))
            if end > first {
                let frames = UnsafeBufferPointer(rebasing: samples[(first * channels)..<(end * channels)])
                peaks[bin] = max(peaks[bin], CGFloat(vDSP.maximumMagnitude(frames)))
                first = end
            }
            bin += 1
        }
    }

    static func extract(url: URL, bars: Int = preferredBarCount, cancellation: WaveformExtraction) -> [CGFloat]? {
        guard bars >= 160, bars <= 400, !cancellation.isCancelled else { return nil }
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        let duration = asset.duration
        guard duration.isNumeric, duration > .zero else { return nil }
        var amplitudes = Array(repeating: CGFloat.zero, count: bars)
        guard reader.startReading() else { return nil }
        defer { if reader.status == .reading { reader.cancelReading() } }
        while !cancellation.isCancelled, let buffer = output.copyNextSampleBuffer() {
            let time = buffer.presentationTimeStamp
            guard time.isNumeric, let format = buffer.formatDescription,
                  let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  let block = buffer.dataBuffer else { continue }
            let channels = Int(pcm.mChannelsPerFrame)
            let startFrame = Double(time.value) * pcm.mSampleRate / Double(time.timescale)
            let assetFrames = Double(duration.value) * pcm.mSampleRate / Double(duration.timescale)
            do {
                try block.withContiguousStorage { bytes in
                    accumulate(bytes.bindMemory(to: Float.self), channels: channels, startFrame: startFrame,
                               assetFrames: assetFrames, into: &amplitudes)
                }
            } catch { return nil }
        }
        return !cancellation.isCancelled && reader.status == .completed ? WaveformMath.normalized(amplitudes) : nil
    }
}

struct VideoCanvasPreviewLayout: Equatable {
    let sourceSize: CGSize
    let selection: CGRect
    let outputSize: CGSize
    let contentScale: CGSize

    func sourceRect(in canvas: CGRect) -> CGRect {
        let scale = canvas.width / outputSize.width
        return CGRect(
            x: canvas.midX - selection.midX * contentScale.width * scale,
            y: canvas.midY - (sourceSize.height - selection.midY) * contentScale.height * scale,
            width: sourceSize.width * contentScale.width * scale,
            height: sourceSize.height * contentScale.height * scale
        )
    }

    func visibleRect(in canvas: CGRect) -> CGRect {
        let scale = canvas.width / outputSize.width
        let width = min(selection.width * contentScale.width, outputSize.width) * scale
        let height = min(selection.height * contentScale.height, outputSize.height) * scale
        return CGRect(x: canvas.midX - width / 2, y: canvas.midY - height / 2, width: width, height: height)
    }
}

class ZoomableMediaSurface: NSView {
    private let mediaView: NSView
    private(set) var magnification: CGFloat = 1
    private(set) var viewportGesturesEnabled = true
    private(set) var displayTransform = VideoDisplayTransform()
    fileprivate var pan = CGPoint.zero
    fileprivate var lastDragLocation: CGPoint?
    var displayCanvas: CGRect { bounds }
    var onDisplayGeometryChanged: (() -> Void)?

    init(frame: CGRect, mediaView: NSView) {
        self.mediaView = mediaView
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        mediaView.wantsLayer = true
        addSubview(mediaView)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        return bounds.contains(localHitTestPoint(fromSuperview: point)) ? self : nil
    }
    override func layout() { super.layout(); applyTransform() }
    override func magnify(with event: NSEvent) {
        guard viewportGesturesEnabled else { return }
        applyMagnification(by: event.magnification, centeredAt: convert(event.locationInWindow, from: nil))
    }
    func applyMagnification(by delta: CGFloat, centeredAt point: CGPoint) {
        guard viewportGesturesEnabled else { return }
        let old = magnification
        let next = min(6, max(1, old + delta))
        guard next != old else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        pan = CGPoint(x: point.x - center.x - (point.x - center.x - pan.x) * next / old,
                      y: point.y - center.y - (point.y - center.y - pan.y) * next / old)
        magnification = next
        clampPan(); applyTransform()
    }
    override func scrollWheel(with event: NSEvent) {
        guard viewportGesturesEnabled else { return }
        guard magnification > 1, !event.modifierFlags.contains(.control) else { return super.scrollWheel(with: event) }
        pan.x += event.scrollingDeltaX; pan.y -= event.scrollingDeltaY
        clampPan(); applyTransform()
    }
    override func mouseDown(with event: NSEvent) {
        if viewportGesturesEnabled, event.clickCount == 2 { resetZoom(); return }
        lastDragLocation = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard viewportGesturesEnabled, magnification > 1, let lastDragLocation else { return }
        let point = convert(event.locationInWindow, from: nil)
        pan.x += point.x - lastDragLocation.x
        pan.y += point.y - lastDragLocation.y
        self.lastDragLocation = point
        clampPan()
        applyTransform()
    }

    override func mouseUp(with event: NSEvent) { lastDragLocation = nil }

    func resetZoom() { magnification = 1; pan = .zero; applyTransform() }
    /// Crop coordinates are mapped against the unzoomed aspect-fit raster.
    /// Locking gestures first resets any prior pan/zoom, then leaves normal
    /// single-click playback behavior intact until the editor exits.
    func setViewportGesturesEnabled(_ enabled: Bool) {
        if !enabled { resetZoom() }
        viewportGesturesEnabled = enabled
    }
    func setDisplayTransform(_ transform: VideoDisplayTransform) {
        displayTransform = transform
        applyTransform()
    }
    private func clampPan() {
        guard magnification > 1 else { pan = .zero; return }
        let x = bounds.width * (magnification - 1) / 2
        let y = bounds.height * (magnification - 1) / 2
        pan.x = min(x, max(-x, pan.x)); pan.y = min(y, max(-y, pan.y))
    }
    fileprivate func applyTransform() {
        let canvas = displayCanvas
        let baseFrame: CGRect
        if displayTransform.swapsDimensions {
            // Let AVPlayerView aspect-fit the unrotated image inside a swapped
            // canvas first. After the layer quarter-turn, that canvas is the
            // surface bounds, so a wide video is not clipped vertically.
            baseFrame = CGRect(
                x: canvas.midX - canvas.height / 2,
                y: canvas.midY - canvas.width / 2,
                width: canvas.height,
                height: canvas.width
            )
        } else {
            baseFrame = canvas
        }
        mediaView.frame = baseFrame
        guard let layer = mediaView.layer else { return }
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.position = CGPoint(x: canvas.midX + pan.x, y: canvas.midY + pan.y)
        let angle = -CGFloat(displayTransform.quarterTurnsClockwise) * .pi / 2
        var transform = CGAffineTransform(rotationAngle: angle)
        if displayTransform.isMirrored { transform = transform.scaledBy(x: -1, y: 1) }
        layer.setAffineTransform(transform.scaledBy(x: magnification, y: magnification))
        onDisplayGeometryChanged?()
    }
}

final class ZoomablePlayerSurface: ZoomableMediaSurface {
    let playerView = AVPlayerView()
    var onSingleClick: (() -> Void)?
    var viewportPan: CGPoint { pan }
    private var framingCanvasAspectRatio: CGFloat?
    private(set) var canvasPreviewLayout: VideoCanvasPreviewLayout?
    private var didDrag = false
    private var pendingSingleClick: DispatchWorkItem?

    init(frame frameRect: NSRect = .zero) {
        super.init(frame: frameRect, mediaView: playerView)
        playerView.controlsStyle = .none
        playerView.videoGravity = .resizeAspect
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = localHitTestPoint(fromSuperview: point)
        guard bounds.contains(local) else { return nil }
        // A transparent crop overlay is the only child that should receive a
        // pointer event. AVPlayerView itself stays passive so the surface can
        // retain its established click, drag, and magnify gestures.
        for subview in subviews.reversed() where subview !== playerView && !subview.isHidden {
            if let hit = subview.hitTest(local) { return hit }
        }
        return self
    }
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if viewportGesturesEnabled, event.clickCount == 2 {
            pendingSingleClick?.cancel()
            pendingSingleClick = nil
        } else {
            didDrag = false
        }
    }
    override func mouseDragged(with event: NSEvent) {
        if lastDragLocation != nil { didDrag = true }
        super.mouseDragged(with: event)
    }
    override func mouseUp(with event: NSEvent) {
        defer { lastDragLocation = nil }
        guard event.clickCount == 1, !didDrag else { return }
        let work = DispatchWorkItem { [weak self] in self?.onSingleClick?() }
        pendingSingleClick = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
    }
    override var displayCanvas: CGRect {
        canvasPreviewLayout.map { $0.sourceRect(in: framingCanvasRect) } ?? framingCanvasRect
    }

    func setFramingCanvasAspectRatio(_ aspectRatio: CGFloat?) {
        if let aspectRatio, aspectRatio.isFinite, aspectRatio > 0 {
            framingCanvasAspectRatio = aspectRatio
        } else {
            framingCanvasAspectRatio = nil
        }
        applyTransform()
    }
    func setCanvasPreviewLayout(_ layout: VideoCanvasPreviewLayout?) {
        canvasPreviewLayout = layout
        setFramingCanvasAspectRatio(layout.map { $0.outputSize.width / $0.outputSize.height })
    }
    var visibleCanvasContentRect: CGRect? {
        canvasPreviewLayout.map { $0.visibleRect(in: framingCanvasRect) }
    }
    var framingCanvasRect: CGRect {
        guard let aspectRatio = framingCanvasAspectRatio,
              bounds.width > 0, bounds.height > 0 else { return bounds }
        return AVMakeRect(aspectRatio: CGSize(width: aspectRatio, height: 1), insideRect: bounds)
    }
    /// The live pixels' aspect-fitted rect in this surface's coordinates.
    /// `sourceSize` is already the post-rotation/post-mirror crop canvas;
    /// pan and magnification intentionally match the AVPlayer layer.
    func displayedContentRect(for sourceSize: CGSize) -> CGRect {
        guard sourceSize.width.isFinite, sourceSize.height.isFinite,
              sourceSize.width > 0, sourceSize.height > 0,
              bounds.width > 0, bounds.height > 0 else { return .zero }
        let canvas = framingCanvasRect
        if let canvasPreviewLayout { return canvasPreviewLayout.sourceRect(in: canvas) }
        let fitted = AVMakeRect(aspectRatio: sourceSize, insideRect: canvas)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        guard viewportGesturesEnabled else { return fitted }
        return CGRect(
            x: center.x + (fitted.minX - center.x) * magnification + pan.x,
            y: center.y + (fitted.minY - center.y) * magnification + pan.y,
            width: fitted.width * magnification,
            height: fitted.height * magnification
        ).intersection(bounds)
    }
}

enum VolumeControlMath {
    static func clamped(_ value: CGFloat) -> CGFloat { min(1, max(0, value)) }
}

final class VerticalVolumeControl: NSView {
    var value: Float = 1 { didSet { needsDisplay = true } }
    var valueChanged: ((Float) -> Void)?

    override init(frame frameRect: NSRect = .zero) {
        super.init(frame: frameRect)
        wantsLayer = true
        toolTip = "音量"
    }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        let track = bounds.insetBy(dx: 5, dy: 3)
        NSColor(calibratedWhite: 0.18, alpha: 1).setFill()
        NSBezierPath(roundedRect: track, xRadius: 4, yRadius: 4).fill()
        let filled = NSRect(x: track.minX, y: track.minY, width: track.width, height: track.height * CGFloat(value))
        NSColor.systemBlue.setFill()
        NSBezierPath(roundedRect: filled, xRadius: 4, yRadius: 4).fill()
    }
    override func mouseDown(with event: NSEvent) { setValue(at: convert(event.locationInWindow, from: nil)) }
    override func mouseDragged(with event: NSEvent) { setValue(at: convert(event.locationInWindow, from: nil)) }
    override func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 300 : event.scrollingDeltaY / 12
        setValue(Float(CGFloat(value) + delta))
    }
    private func setValue(at point: NSPoint) { setValue(Float(VolumeControlMath.clamped(point.y / max(bounds.height, 1)))) }
    private func setValue(_ nextValue: Float) {
        value = nextValue
        valueChanged?(value)
    }
}

final class ZoomableImageSurface: ZoomableMediaSurface {
    let imageView = NSImageView()

    init(frame: NSRect = .zero) {
        super.init(frame: frame, mediaView: imageView)
    }
    required init?(coder: NSCoder) { nil }
}

enum ABLoopMath {
    static func normalized(a: Double?, b: Double?, duration: Double) -> ClosedRange<Double>? {
        guard a != nil || b != nil, duration.isFinite, duration > 0 else { return nil }
        let a = a ?? 0
        let b = b ?? duration
        guard a.isFinite, b.isFinite else { return nil }
        let lower = max(0, min(a, b))
        let upper = min(duration, max(a, b))
        return upper > lower ? lower...upper : nil
    }
    static func restartTarget(time: Double, a: Double?, b: Double?, duration: Double) -> Double? {
        guard duration.isFinite, duration > 0 else { return nil }
        if let range = normalized(a: a, b: b, duration: duration) { return time >= range.upperBound ? range.lowerBound : nil }
        return time >= duration ? 0 : nil
    }
    static func endTarget(a: Double?, b: Double?, duration: Double) -> Double { normalized(a: a, b: b, duration: duration)?.lowerBound ?? 0 }
}

enum ThumbnailCropMath {
    /// Size the decoded raster for aspect-fill at the actual backing scale.
    /// Round the cell up in 64-pixel steps so resizing within a step reuses the strip.
    static func rasterSize(source: CGSize, cellPixels: CGSize) -> CGSize {
        guard source.width.isFinite, source.height.isFinite, source.width > 0, source.height > 0 else { return .zero }
        let width = ceil(cellPixels.width / 64) * 64
        let height = ceil(cellPixels.height / 64) * 64
        let scale = min(1, max(width / source.width, height / source.height))
        return CGSize(width: ceil(source.width * scale), height: ceil(source.height * scale))
    }

    static func sourceCrop(imageSize: CGSize, filling cellSize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, cellSize.width > 0, cellSize.height > 0 else { return .zero }
        return AVMakeRect(aspectRatio: cellSize, insideRect: CGRect(origin: .zero, size: imageSize))
    }
}

extension NSView {
    /// Converts a `hitTest(_:)` point from superview coordinates into `bounds`.
    func localHitTestPoint(fromSuperview point: NSPoint) -> NSPoint {
        if let superview { return convert(point, from: superview) }
        return NSPoint(
            x: point.x - frame.origin.x + bounds.origin.x,
            y: point.y - frame.origin.y + bounds.origin.y
        )
    }
}
