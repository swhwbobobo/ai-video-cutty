import AppKit
import AVFoundation

enum VideoCropOrientation: Int, CaseIterable, Equatable {
    case horizontal
    case vertical

    var title: String {
        switch self {
        case .horizontal: return "横向"
        case .vertical: return "纵向"
        }
    }
}

/// The fixed preset identities shown in the export crop editor. The three
/// non-square identities use the sheet's single horizontal/vertical control
/// for their displayed title and ratio; this avoids a second preset row.
enum VideoCropPreset: Int, CaseIterable, Equatable {
    case original
    case square
    case standardFourByThree
    case widescreenSixteenByNine
    case cinema239
    case free

    var usesOrientation: Bool {
        switch self {
        case .standardFourByThree, .widescreenSixteenByNine, .cinema239: return true
        case .original, .square, .free: return false
        }
    }

    func title(for orientation: VideoCropOrientation) -> String {
        switch self {
        case .original: return "原始画幅"
        case .square: return "1:1"
        case .standardFourByThree: return orientation == .horizontal ? "4:3" : "3:4"
        case .widescreenSixteenByNine: return orientation == .horizontal ? "16:9" : "9:16"
        case .cinema239: return orientation == .horizontal ? "2.39:1" : "1:2.39"
        case .free: return "自由框选"
        }
    }

    /// Width divided by height. Free intentionally does not lock a ratio. An
    /// active `original` frame takes its ratio from the source canvas so its
    /// four handles can resize predictably without changing the source shape.
    func aspectRatio(for orientation: VideoCropOrientation) -> CGFloat? {
        switch self {
        case .square: return 1
        case .standardFourByThree: return orientation == .horizontal ? 4.0 / 3.0 : 3.0 / 4.0
        case .widescreenSixteenByNine: return orientation == .horizontal ? 16.0 / 9.0 : 9.0 / 16.0
        case .cinema239: return orientation == .horizontal ? 2.39 : 1.0 / 2.39
        case .original, .free: return nil
        }
    }
}

/// A crop rectangle is always represented in *encoded source-pixel*
/// coordinates, whose origin is the top-left corner as expected by FFmpeg.
/// A nil selection is more intentional than a full-frame crop: it preserves
/// the original video geometry and does not add a filter graph.
struct VideoCropSelection: Equatable {
    let preset: VideoCropPreset
    /// Stored with a non-square fixed selection, so reopening the editor does
    /// not reinterpret 9:16 as 16:9 (or vice versa).
    let orientation: VideoCropOrientation?
    let sourceRect: CGRect
    /// The transformed canvas on which `sourceRect` was selected. This lets a
    /// reopened editor preserve its focus when a quarter-turn swaps dimensions.
    let canvasSize: CGSize?

    init(preset: VideoCropPreset, orientation: VideoCropOrientation? = nil, sourceRect: CGRect, canvasSize: CGSize? = nil) {
        self.preset = preset
        self.orientation = preset.usesOrientation ? (orientation ?? .horizontal) : nil
        self.sourceRect = sourceRect
        self.canvasSize = canvasSize
    }

    var title: String { preset.title(for: orientation ?? .horizontal) }

    /// Original is normally represented by `nil` at export time. While it is
    /// active in the editor, however, it is a full-source fixed-ratio frame so
    /// users always have visible, usable corner handles on first open.
    var aspectRatio: CGFloat? {
        if preset == .original {
            guard let canvasSize, let bounds = VideoCropMath.sourceBounds(for: canvasSize) else {
                return VideoCropMath.displayRatio(for: sourceRect)
            }
            return VideoCropMath.displayRatio(for: bounds)
        }
        return preset.aspectRatio(for: orientation ?? .horizontal)
    }

    var effectiveWidth: Int { Int(sourceRect.width.rounded()) }
    var effectiveHeight: Int { Int(sourceRect.height.rounded()) }
    var effectiveX: Int { Int(sourceRect.minX.rounded()) }
    var effectiveY: Int { Int(sourceRect.minY.rounded()) }

    var rasterDescription: String {
        "\(effectiveWidth)×\(effectiveHeight)  @ \(effectiveX),\(effectiveY)"
    }

    /// Keep the complete filter graph in one argument. `setsar=1` avoids
    /// exporting a crop whose display ratio inherits a non-square input SAR.
    var ffmpegFilter: String {
        "crop=w=\(effectiveWidth):h=\(effectiveHeight):x=\(effectiveX):y=\(effectiveY):exact=1,setsar=1"
    }

    /// Restores a session selection on a possibly rotated/reoriented canvas.
    /// A fixed selection must always keep its stored ratio, even when its old
    /// coordinates no longer fit the current source dimensions.
    func restored(in sourceSize: CGSize) -> VideoCropSelection? {
        guard let aligned = VideoCropMath.aligned(sourceRect, in: sourceSize) else { return nil }
        guard let expectedRatio = aspectRatio else {
            return VideoCropSelection(preset: preset, orientation: orientation, sourceRect: aligned, canvasSize: sourceSize)
        }
        let actualRatio = VideoCropMath.displayRatio(for: aligned) ?? 0
        let relativeError = expectedRatio > 0 ? abs(actualRatio - expectedRatio) / expectedRatio : .infinity
        if relativeError < 0.02 {
            return VideoCropSelection(preset: preset, orientation: orientation, sourceRect: aligned, canvasSize: sourceSize)
        }
        guard let rect = VideoCropMath.maximumCrop(in: sourceSize, aspectRatio: expectedRatio, centeredAt: restoredFocus(in: sourceSize)) else { return nil }
        return VideoCropSelection(preset: preset, orientation: orientation, sourceRect: rect, canvasSize: sourceSize)
    }

    /// Switches the fixed non-square family to its horizontal/vertical
    /// counterpart, keeping the previous crop center when possible.
    func reoriented(to newOrientation: VideoCropOrientation, in sourceSize: CGSize) -> VideoCropSelection? {
        guard preset.usesOrientation,
              let ratio = preset.aspectRatio(for: newOrientation),
              let rect = VideoCropMath.maximumCrop(in: sourceSize, aspectRatio: ratio, centeredAt: restoredFocus(in: sourceSize)) else {
            return self
        }
        return VideoCropSelection(preset: preset, orientation: newOrientation, sourceRect: rect, canvasSize: sourceSize)
    }

    private func restoredFocus(in destinationSize: CGSize) -> CGPoint? {
        guard let canvasSize, canvasSize.width > 0, canvasSize.height > 0,
              destinationSize.width > 0, destinationSize.height > 0 else { return nil }
        return CGPoint(
            x: sourceRect.midX / canvasSize.width * destinationSize.width,
            y: sourceRect.midY / canvasSize.height * destinationSize.height
        )
    }
}

/// One transient display state is shared by the live preview, the crop-editor
/// current frame, and the FFmpeg export graph. Its filters intentionally apply
/// rotation first, then display-space mirroring, then the crop filter.
struct VideoDisplayTransform: Equatable {
    private(set) var quarterTurnsClockwise: Int
    private(set) var isMirrored: Bool

    init(quarterTurnsClockwise: Int = 0, isMirrored: Bool = false) {
        self.quarterTurnsClockwise = Self.normalized(quarterTurnsClockwise)
        self.isMirrored = isMirrored
    }

    var isIdentity: Bool { quarterTurnsClockwise == 0 && !isMirrored }
    var swapsDimensions: Bool { quarterTurnsClockwise % 2 != 0 }

    mutating func rotate(by quarterTurns: Int) {
        quarterTurnsClockwise = Self.normalized(quarterTurnsClockwise + quarterTurns % 4)
    }

    mutating func toggleMirror() { isMirrored.toggle() }

    func outputSize(for sourceSize: CGSize) -> CGSize {
        swapsDimensions ? CGSize(width: sourceSize.height, height: sourceSize.width) : sourceSize
    }

    /// AVFoundation's normal player display applies a track's preferred
    /// transform. Use the same normalized dimensions before applying this
    /// user-controlled transform, so the editor/FFmpeg coordinate canvas is
    /// the same one the viewer sees.
    static func preferredDisplaySize(naturalSize: CGSize, preferredTransform: CGAffineTransform) -> CGSize {
        let transformed = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform).standardized
        return CGSize(width: abs(transformed.width), height: abs(transformed.height))
    }

    /// FFmpeg applies the source rotation before `-vf`; the explicit filters
    /// below bake the user-controlled display state rather than metadata.
    var ffmpegFilterComponents: [String] {
        var filters: [String]
        switch quarterTurnsClockwise {
        case 0: filters = []
        case 1: filters = ["transpose=1"]
        case 2: filters = ["hflip", "vflip"]
        default: filters = ["transpose=2"]
        }
        if isMirrored { filters.append("hflip") }
        return filters
    }

    /// Maps an FFmpeg top-left-coordinate source rect into the post-transform
    /// canvas. It is used by tests and documents exactly which raster the crop
    /// editor is addressing after a quarter-turn/mirror operation.
    func transformedRect(_ rect: CGRect, in sourceSize: CGSize) -> CGRect {
        // Convert the top-left pixel coordinates to AppKit space and back.
        func flipY(height: CGFloat) -> CGAffineTransform {
            CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: height)
        }
        let mapping = flipY(height: sourceSize.height)
            .concatenating(appKitAffineTransform(for: sourceSize))
            .concatenating(flipY(height: outputSize(for: sourceSize).height))
        return rect.applying(mapping)
    }

    func appKitAffineTransform(for sourceSize: CGSize) -> CGAffineTransform {
        let rotation: CGAffineTransform
        switch quarterTurnsClockwise {
        case 0:
            rotation = .identity
        case 1:
            rotation = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: sourceSize.width)
        case 2:
            rotation = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: sourceSize.width, ty: sourceSize.height)
        default:
            rotation = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: sourceSize.height, ty: 0)
        }
        guard isMirrored else { return rotation }
        let output = outputSize(for: sourceSize)
        let mirror = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: output.width, ty: 0)
        return rotation.concatenating(mirror)
    }

    func transformedPreviewImage(_ image: NSImage) -> NSImage {
        guard !isIdentity,
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let sourceSize = CGSize(width: cgImage.width, height: cgImage.height)
        let outputSize = outputSize(for: sourceSize)
        let rendered = NSImage(size: outputSize)
        rendered.lockFocus()
        if let context = NSGraphicsContext.current?.cgContext {
            context.saveGState()
            context.concatenate(appKitAffineTransform(for: sourceSize))
            NSImage(cgImage: cgImage, size: sourceSize).draw(in: CGRect(origin: .zero, size: sourceSize))
            context.restoreGState()
        }
        rendered.unlockFocus()
        return rendered
    }

    private static func normalized(_ value: Int) -> Int {
        let remainder = value % 4
        return remainder >= 0 ? remainder : remainder + 4
    }
}

enum CropResizeHandle: CaseIterable, Equatable {
    case topLeft, topRight, bottomLeft, bottomRight

    var isLeft: Bool { self == .topLeft || self == .bottomLeft }
    var isTop: Bool { self == .topLeft || self == .topRight }
}

struct CropEditorHandleGeometry: Equatable {
    let handle: CropResizeHandle
    var center: NSPoint { NSPoint(x: drawingRect.midX, y: drawingRect.midY) }
    let drawingRect: NSRect
    let hitRect: NSRect
}

/// Keeps the interactive editor's preset contract explicit and testable:
/// every active crop frame has corner handles; fixed presets retain their
/// ratio while free mode retains independent width/height resizing.
enum VideoCropEditorInteraction: Equatable {
    case pan
    case resize

    static func allowsResize(for preset: VideoCropPreset) -> Bool {
        true
    }

    func resultingPreset(from currentPreset: VideoCropPreset) -> VideoCropPreset {
        currentPreset
    }
}

/// Pure source-pixel crop maths shared by the editor and export-plan tests.
/// The output is always even because the app's video exporter encodes
/// yuv420p. It intentionally does not round to macroblocks: doing so would
/// change a user's requested frame more than chroma alignment requires.
enum VideoCropMath {
    static let minimumDimension: CGFloat = 32

    static func sourceBounds(for sourceSize: CGSize) -> CGRect? {
        VideoExportDimensions.even(width: sourceSize.width, height: sourceSize.height).map {
            CGRect(origin: .zero, size: $0.size)
        }
    }

    static func maximumCrop(in sourceSize: CGSize, aspectRatio: CGFloat, centeredAt focus: CGPoint? = nil) -> CGRect? {
        guard aspectRatio.isFinite, aspectRatio > 0, let bounds = sourceBounds(for: sourceSize) else { return nil }
        let rawSize = AVMakeRect(aspectRatio: CGSize(width: aspectRatio, height: 1), insideRect: bounds).size

        // The closer even integer is more faithful to a named aspect ratio
        // than unconditional flooring (for example 1080 / 2.39 -> 452).
        let width = min(bounds.width, max(2, evenNearest(rawSize.width)))
        let height = min(bounds.height, max(2, evenNearest(rawSize.height)))
        let center = focus ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let rawRect = CGRect(
            x: center.x - width / 2,
            y: center.y - height / 2,
            width: width,
            height: height
        )
        return aligned(rawRect, in: sourceSize)
    }

    static func aligned(_ proposed: CGRect, in sourceSize: CGSize) -> CGRect? {
        guard let bounds = sourceBounds(for: sourceSize) else { return nil }
        let width = min(bounds.width, max(2, evenFloor(proposed.width)))
        let height = min(bounds.height, max(2, evenFloor(proposed.height)))
        let maxX = max(0, bounds.width - width)
        let maxY = max(0, bounds.height - height)
        let x = min(maxX, max(0, evenFloor(proposed.minX)))
        let y = min(maxY, max(0, evenFloor(proposed.minY)))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    static func moved(_ sourceRect: CGRect, by delta: CGPoint, in sourceSize: CGSize) -> CGRect? {
        guard let rect = aligned(sourceRect, in: sourceSize) else { return nil }
        return aligned(rect.offsetBy(dx: delta.x, dy: delta.y), in: sourceSize)
    }

    /// Both resize modes keep the diagonally opposite source pixel fixed.
    static func resized(_ sourceRect: CGRect, handle: CropResizeHandle, by delta: CGPoint,
                        aspectRatio: CGFloat? = nil, in sourceSize: CGSize) -> CGRect? {
        guard let bounds = sourceBounds(for: sourceSize),
              let rect = aligned(sourceRect, in: sourceSize), delta.x.isFinite, delta.y.isFinite else { return nil }
        if let aspectRatio, !aspectRatio.isFinite || aspectRatio <= 0 { return nil }
        guard delta != .zero else { return rect }

        let anchor = CGPoint(x: handle.isLeft ? rect.maxX : rect.minX, y: handle.isTop ? rect.maxY : rect.minY)
        let limit = CGSize(width: handle.isLeft ? anchor.x : bounds.maxX - anchor.x,
                           height: handle.isTop ? anchor.y : bounds.maxY - anchor.y)
        let desired = CGSize(width: rect.width + (handle.isLeft ? -delta.x : delta.x),
                             height: rect.height + (handle.isTop ? -delta.y : delta.y))
        let size: CGSize
        if let aspectRatio {
            let horizontal = desired.width / rect.width, vertical = desired.height / rect.height
            let scale = abs(horizontal - 1) >= abs(vertical - 1) ? horizontal : vertical
            guard let fixed = fixedSize(desiredHeight: rect.height * scale, aspectRatio: aspectRatio, maximumSize: limit) else { return nil }
            size = fixed
        } else {
            // Round the moving edge down in source coordinates, then derive its distance from the anchor.
            func extent(_ requested: CGFloat, limit: CGFloat, leading: Bool) -> CGFloat {
                let even = leading ? -evenFloor(-requested) : evenFloor(requested)
                return min(limit, max(minimumDimension, even))
            }
            size = CGSize(width: extent(desired.width, limit: limit.width, leading: handle.isLeft),
                          height: extent(desired.height, limit: limit.height, leading: handle.isTop))
        }
        return CGRect(x: handle.isLeft ? anchor.x - size.width : anchor.x,
                      y: handle.isTop ? anchor.y - size.height : anchor.y, width: size.width, height: size.height)
    }

    static func resizedFixed(_ sourceRect: CGRect, handle: CropResizeHandle, by delta: CGPoint,
                             aspectRatio: CGFloat, in sourceSize: CGSize) -> CGRect? {
        resized(sourceRect, handle: handle, by: delta, aspectRatio: aspectRatio, in: sourceSize)
    }

    static func displayRatio(for rect: CGRect) -> CGFloat? {
        guard rect.width > 0, rect.height > 0 else { return nil }
        return rect.width / rect.height
    }

    private static func fixedSize(desiredHeight: CGFloat, aspectRatio: CGFloat, maximumSize: CGSize) -> CGSize? {
        // The anchor and the opposite canvas edge are already even. Flooring the height
        // limit keeps its rounded width inside the same even bound.
        let maximumHeight = evenFloor(min(maximumSize.height, maximumSize.width / aspectRatio))
        guard maximumHeight >= 2 else { return nil }
        let preferredMinimum = max(minimumDimension, evenNearest(minimumDimension / aspectRatio))
        let minimum = preferredMinimum <= maximumHeight ? preferredMinimum : 2
        let height = min(maximumHeight, max(minimum, evenNearest(desiredHeight)))
        let width = max(2, evenNearest(height * aspectRatio))
        guard width <= maximumSize.width else { return nil }
        return CGSize(width: width, height: height)
    }

    private static func evenFloor(_ value: CGFloat) -> CGFloat {
        (value / 2).rounded(.down) * 2
    }

    private static func evenNearest(_ value: CGFloat) -> CGFloat {
        (value / 2).rounded() * 2
    }
}

enum CropEditorResult: Equatable {
    case cancelled
    case selected(VideoCropSelection?)
}

/// Shared transient state for the sheet editor and the inline video editor.
/// Keeping the selection/preset rules here makes both presentations operate on
/// exactly the same source-pixel crop model and export selection semantics.
@MainActor
final class CropEditorSession {
    let sourceSize: CGSize
    private(set) var orientation: VideoCropOrientation
    private(set) var selection: VideoCropSelection?

    init(sourceSize: CGSize, initialSelection: VideoCropSelection?) {
        self.sourceSize = sourceSize
        let restoredSelection = initialSelection.flatMap { $0.restored(in: sourceSize) }
        selection = restoredSelection ?? Self.originalSelection(in: sourceSize)
        orientation = restoredSelection?.orientation ?? .horizontal
    }

    func selectPreset(_ preset: VideoCropPreset) {
        switch preset {
        case .original:
            selection = Self.originalSelection(in: sourceSize)
        case .free:
            guard let rect = selection?.sourceRect ?? VideoCropMath.sourceBounds(for: sourceSize) else { return }
            selection = VideoCropSelection(preset: .free, sourceRect: rect, canvasSize: sourceSize)
        default:
            guard let ratio = preset.aspectRatio(for: orientation),
                  let rect = VideoCropMath.maximumCrop(in: sourceSize, aspectRatio: ratio) else { return }
            selection = VideoCropSelection(preset: preset, orientation: orientation, sourceRect: rect, canvasSize: sourceSize)
        }
    }

    func changeOrientation(to nextOrientation: VideoCropOrientation) {
        guard nextOrientation != orientation else { return }
        orientation = nextOrientation
        if let previous = selection, previous.preset.usesOrientation {
            selection = previous.reoriented(to: nextOrientation, in: sourceSize) ?? previous
        }
    }

    func updateSelection(rect: CGRect, interaction: VideoCropEditorInteraction) {
        let currentPreset = selection?.preset ?? .free
        let nextPreset = interaction.resultingPreset(from: currentPreset)
        let nextOrientation = nextPreset.usesOrientation ? (selection?.orientation ?? orientation) : nil
        selection = VideoCropSelection(preset: nextPreset, orientation: nextOrientation, sourceRect: rect, canvasSize: sourceSize)
    }

    var exportSelection: VideoCropSelection? {
        if let selection, selection.preset == .original,
           selection.sourceRect == VideoCropMath.sourceBounds(for: sourceSize) { return nil }
        return selection
    }

    var rasterDescription: String {
        if let selection {
            let ratio = VideoCropMath.displayRatio(for: selection.sourceRect) ?? 0
            let ratioDescription = String(format: "%.3f:1", locale: Locale(identifier: "en_US_POSIX"), ratio)
            return "\(selection.title)  ·  \(selection.rasterDescription)  ·  \(ratioDescription)"
        }
        if let bounds = VideoCropMath.sourceBounds(for: sourceSize) {
            return "原始画幅（不裁切）  ·  \(Int(bounds.width))×\(Int(bounds.height))"
        }
        return "无法读取源画幅"
    }

    private static func originalSelection(in sourceSize: CGSize) -> VideoCropSelection? {
        guard let bounds = VideoCropMath.sourceBounds(for: sourceSize) else { return nil }
        return VideoCropSelection(preset: .original, sourceRect: bounds, canvasSize: sourceSize)
    }
}

/// A small visual editor rather than a numeric crop form. Its drawing space is
/// letterboxed, but edits are immediately mapped back to source pixels.
final class CropEditorView: NSView {
    var sourceSize: CGSize = .zero { didSet { redrawAndInvalidateInteraction() } }
    var previewImage: NSImage? { didSet { needsDisplay = true } }
    var selection: VideoCropSelection? { didSet { redrawAndInvalidateInteraction() } }
    var selectionChanged: ((CGRect, VideoCropEditorInteraction) -> Void)?
    /// When mounted over a live AVPlayer surface, this view paints only the
    /// crop affordance. The player remains the source of moving pixels.
    var drawsPreviewImage = true { didSet { needsDisplay = true } }
    /// A live player can provide its real aspect-fitted display rectangle;
    /// the source/display mapping and handle math below remain unchanged.
    var displayedRectOverride: CGRect? { didSet { redrawAndInvalidateInteraction() } }
    /// In fit mode this is the actual output canvas. The live video is visible
    /// through its centered content rect and the remaining regions are black.
    var fitCanvasRectOverride: CGRect? { didSet { redrawAndInvalidateInteraction() } }
    var canvasContentRectOverride: CGRect? { didSet { needsDisplay = true } }
    /// Inline mode forwards an unmodified click in the crop interior to the
    /// live player. A real drag remains exclusively a crop operation.
    var unmodifiedPanClick: (() -> Void)?

    private enum DragMode {
        case pan(CGRect)
        case resize(handle: CropResizeHandle, original: CGRect, aspectRatio: CGFloat?, corner: NSPoint, grabOffset: CGPoint)
    }
    private var dragMode: DragMode?
    private var dragStart = NSPoint.zero
    private var didDrag = false
    private let handleSize: CGFloat = 12
    private let handleHitSize: CGFloat = 26

    override init(frame frameRect: NSRect = .zero) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        toolTip = "拖动画面内移动；拖动四角调整画幅。固定画幅保持比例，自由框选可独立调整宽高。"
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let previewRect = displayedImageRect
        if drawsPreviewImage {
            NSColor(calibratedWhite: 0.08, alpha: 1).setFill()
            bounds.fill()
            if let previewImage {
                previewImage.draw(in: previewRect, from: .zero, operation: .sourceOver, fraction: 1)
            } else {
                NSColor(calibratedWhite: 0.16, alpha: 1).setFill()
                previewRect.fill()
                let placeholder = NSAttributedString(
                    string: "当前帧预览不可用；仍可设置导出画幅",
                    attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor]
                )
                placeholder.draw(at: NSPoint(x: previewRect.midX - placeholder.size().width / 2, y: previewRect.midY - placeholder.size().height / 2))
            }
        }

        if let canvas = fitCanvasRectOverride {
            let content = (canvasContentRectOverride ?? displayedImageRect).intersection(canvas)
            fillOutside(content, in: bounds, color: .black)
            NSColor.systemYellow.setStroke()
            let canvasPath = NSBezierPath(rect: canvas.insetBy(dx: 1, dy: 1))
            canvasPath.lineWidth = 2
            canvasPath.stroke()
            return
        }

        guard let cropRect = selection?.sourceRect else { return }
        let renderedCrop = displayRect(forSourceRect: cropRect)
        fillOutside(renderedCrop, in: previewRect, color: NSColor.black.withAlphaComponent(0.54))

        NSColor.systemYellow.setStroke()
        let path = NSBezierPath(rect: renderedCrop)
        path.lineWidth = 2
        path.stroke()
        for geometry in cropHandleGeometries {
            NSColor.black.withAlphaComponent(0.78).setFill()
            geometry.drawingRect.insetBy(dx: -1, dy: -1).fill()
            NSColor.systemYellow.setFill()
            geometry.drawingRect.fill()
            NSColor.white.withAlphaComponent(0.95).setStroke()
            let handlePath = NSBezierPath(rect: geometry.drawingRect.insetBy(dx: 0.5, dy: 0.5))
            handlePath.lineWidth = 1
            handlePath.stroke()
        }
    }

    private func fillOutside(_ opening: CGRect, in rect: CGRect, color: NSColor) {
        let mask = NSBezierPath(rect: rect)
        let visible = opening.intersection(rect)
        if !visible.isEmpty { mask.appendRect(visible) }
        mask.windingRule = .evenOdd
        color.setFill()
        mask.fill()
    }

    override func mouseDown(with event: NSEvent) {
        dragStart = convert(event.locationInWindow, from: nil)
        dragMode = dragTarget(at: dragStart)
        didDrag = false
    }

    private func dragTarget(at point: NSPoint) -> DragMode? {
        guard let selection else { return nil }
        // Expanded corner targets overlap the crop's interior and take precedence.
        if let handle = resizeHandle(at: point) {
            let renderedCrop = displayRect(forSourceRect: selection.sourceRect)
            let corner = cornerPoint(for: handle, in: renderedCrop)
            let grabOffset = CGPoint(x: point.x - corner.x, y: point.y - corner.y)
            return .resize(handle: handle, original: selection.sourceRect, aspectRatio: selection.aspectRatio, corner: corner, grabOffset: grabOffset)
        }
        return displayRect(forSourceRect: selection.sourceRect).contains(point) ? .pan(selection.sourceRect) : nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragMode, let sourceToView else { return }
        let rawPoint = convert(event.locationInWindow, from: nil)
        let viewDelta: CGSize
        let updated: CGRect?
        let interaction: VideoCropEditorInteraction
        switch dragMode {
        case .pan(let original):
            // Mouse capture continues to deliver drag events after the pointer
            // leaves this view. Clamp the mapped delta to the visible preview
            // so letterbox/overflow coordinates do not create dead drag range.
            let point = clampedDragPoint(rawPoint)
            if hypot(point.x - dragStart.x, point.y - dragStart.y) > 1 { didDrag = true }
            viewDelta = CGSize(width: point.x - dragStart.x, height: point.y - dragStart.y)
            let offset = viewDelta.applying(sourceToView.inverted())
            updated = VideoCropMath.moved(original, by: CGPoint(x: offset.width, y: offset.height), in: sourceSize)
            interaction = .pan
        case let .resize(handle, original, aspectRatio, corner, grabOffset):
            // Clamp the moving corner (after removing handle grab offset) rather
            // than the raw pointer, so clicking inside an inset 26pt hit box can
            // still drag cleanly all the way to the opposite edge in one motion.
            let targetCorner = clampedDragPoint(NSPoint(x: rawPoint.x - grabOffset.x, y: rawPoint.y - grabOffset.y))
            if hypot(targetCorner.x - corner.x, targetCorner.y - corner.y) > 1 { didDrag = true }
            viewDelta = CGSize(width: targetCorner.x - corner.x, height: targetCorner.y - corner.y)
            let offset = viewDelta.applying(sourceToView.inverted())
            updated = VideoCropMath.resized(original, handle: handle, by: CGPoint(x: offset.width, y: offset.height), aspectRatio: aspectRatio, in: sourceSize)
            interaction = .resize
        }
        guard let updated else { return }
        selectionChanged?(updated, interaction)
    }

    override func mouseUp(with event: NSEvent) {
        let finished = dragMode
        let wasClick = !didDrag
        dragMode = nil
        didDrag = false
        if case .pan? = finished, !drawsPreviewImage, wasClick { unmodifiedPanClick?() }
    }

    /// In the inline presentation the unselected/dimmed part of the canvas
    /// must still reach AVPlayer (tap-to-pause, zoom, drag). Handles and the
    /// crop interior stay interactive for crop operations.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = localHitTestPoint(fromSuperview: point)
        guard bounds.contains(local) else { return nil }
        return drawsPreviewImage || dragTarget(at: local) != nil ? self : nil
    }

    override func layout() {
        super.layout()
        redrawAndInvalidateInteraction()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard let selection else { return }
        let cropRect = displayRect(forSourceRect: selection.sourceRect)
        addCursorRect(cropRect, cursor: .openHand)
        for geometry in cropHandleGeometries {
            addCursorRect(geometry.hitRect, cursor: .crosshair)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.invalidateCursorRects(for: self)
    }

    private var displayedImageRect: CGRect {
        if let displayedRectOverride { return displayedRectOverride }
        guard sourceSize.width > 0, sourceSize.height > 0 else { return bounds.insetBy(dx: 8, dy: 8) }
        let inset = bounds.insetBy(dx: 8, dy: 8)
        return AVMakeRect(aspectRatio: sourceSize, insideRect: inset)
    }

    /// Crop coordinates start at the top left; AppKit coordinates start at the bottom left.
    /// The output canvas can round its horizontal and vertical scale independently.
    private var sourceToView: CGAffineTransform? {
        let frame = displayedImageRect
        guard sourceSize.width > 0, sourceSize.height > 0, frame.width > 0, frame.height > 0 else { return nil }
        return CGAffineTransform(a: frame.width / sourceSize.width, b: 0, c: 0,
                                 d: -frame.height / sourceSize.height, tx: frame.minX, ty: frame.maxY)
    }

    private func displayRect(forSourceRect rect: CGRect) -> CGRect {
        sourceToView.map { rect.applying($0) } ?? .zero
    }

    var cropHandleGeometries: [CropEditorHandleGeometry] {
        guard let selection else { return [] }
        return handleGeometries(for: displayRect(forSourceRect: selection.sourceRect))
    }

    func resizeHandle(at point: NSPoint) -> CropResizeHandle? {
        guard let selection else { return nil }
        let renderedCrop = displayRect(forSourceRect: selection.sourceRect)
        // A small free crop can make adjacent expanded hit regions overlap.
        // Pick the corner nearest the true geometric vertex (not the clamped
        // drawing center, which collapses all four corners near a canvas edge).
        let candidates = handleGeometries(for: renderedCrop)
            .filter { $0.hitRect.contains(point) }
        return candidates.min {
            squaredDistance(from: point, to: cornerPoint(for: $0.handle, in: renderedCrop)) <
                squaredDistance(from: point, to: cornerPoint(for: $1.handle, in: renderedCrop))
        }?.handle
    }

    private func handleGeometries(for rect: CGRect) -> [CropEditorHandleGeometry] {
        let previewRect = displayedImageRect
        let visiblePreviewRect = previewRect.intersection(bounds)
        guard !visiblePreviewRect.isEmpty else { return [] }
        // Inset each center independently so both the drawn handle and its
        // larger hit target remain reachable at the edge of a clipped preview.
        func square(at corner: NSPoint, side: CGFloat) -> NSRect {
            let inset = min(side, visiblePreviewRect.width, visiblePreviewRect.height) / 2
            let center = clamped(corner, to: visiblePreviewRect.insetBy(dx: inset, dy: inset))
            return NSRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
        }
        return CropResizeHandle.allCases.map { handle in
            let corner = cornerPoint(for: handle, in: rect)
            let drawing = square(at: corner, side: handleSize)
            let hit = square(at: corner, side: handleHitSize).intersection(visiblePreviewRect)
            return CropEditorHandleGeometry(handle: handle, drawingRect: drawing, hitRect: hit)
        }
    }

    private func cornerPoint(for handle: CropResizeHandle, in rect: CGRect) -> NSPoint {
        // AppKit's Y axis grows upward; source-pixel Y grows downward.
        NSPoint(x: handle.isLeft ? rect.minX : rect.maxX, y: handle.isTop ? rect.maxY : rect.minY)
    }

    private func clampedDragPoint(_ point: NSPoint) -> NSPoint {
        let visiblePreviewRect = displayedImageRect.intersection(bounds)
        guard !visiblePreviewRect.isEmpty else { return point }
        return clamped(point, to: visiblePreviewRect)
    }

    private func clamped(_ point: NSPoint, to rect: NSRect) -> NSPoint {
        NSPoint(
            x: min(max(point.x, rect.minX), rect.maxX),
            y: min(max(point.y, rect.minY), rect.maxY)
        )
    }

    private func squaredDistance(from point: NSPoint, to center: NSPoint) -> CGFloat {
        let x = point.x - center.x
        let y = point.y - center.y
        return x * x + y * y
    }

    private func redrawAndInvalidateInteraction() {
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }
}

extension NSStackView {
    func addCropActions(target: AnyObject, cancel: Selector, accept: Selector, idPrefix: String? = nil) {
        let cancelButton = NSButton(title: "取消", target: target, action: cancel)
        let acceptButton = NSButton(title: "继续导出…", target: target, action: accept)
        if let idPrefix {
            cancelButton.identifier = NSUserInterfaceItemIdentifier(idPrefix + "cancel")
            acceptButton.identifier = NSUserInterfaceItemIdentifier(idPrefix + "continue")
        }
        acceptButton.keyEquivalent = "\r"
        addArrangedSubview(cancelButton)
        addArrangedSubview(acceptButton)
    }

    convenience init(axis: NSUserInterfaceLayoutOrientation, spacing: CGFloat,
                     alignment: NSLayoutConstraint.Attribute? = nil, distribution: Distribution? = nil) {
        self.init()
        self.orientation = axis
        self.alignment = alignment ?? (axis == .vertical ? .centerX : .centerY)
        self.spacing = spacing
        if let distribution { self.distribution = distribution }
    }
}

extension NSSegmentedControl {
    convenience init<Option: CaseIterable & RawRepresentable>(choices: Option.Type, selected: Option,
                    title: KeyPath<Option, String>, width: (Option) -> CGFloat,
                    target: AnyObject, action: Selector) where Option.RawValue == Int {
        self.init(labels: Option.allCases.map { $0[keyPath: title] }, trackingMode: .selectOne,
                  target: target, action: action)
        segmentStyle = .texturedRounded
        selectedSegment = selected.rawValue
        for choice in Option.allCases { setWidth(width(choice), forSegment: choice.rawValue) }
    }
}

/// The image sheet and inline video toolbar expose the same crop choices.
@MainActor
struct CropPresetControls {
    private let segment: NSSegmentedControl
    private let buttons: [NSButton]
    static let sheetTagOffset = 10_000

    init(in row: NSStackView, compact: Bool, target: AnyObject, orient: Selector, select: Selector) {
        segment = NSSegmentedControl(choices: VideoCropOrientation.self, selected: .horizontal,
                                     title: \.title, width: { _ in 42 }, target: target, action: orient)
        if compact { segment.identifier = NSUserInterfaceItemIdentifier("inline-crop-orientation") }
        row.addArrangedSubview(segment)
        buttons = VideoCropPreset.allCases.map { preset in
            let button = NSButton(title: preset.title(for: .horizontal), target: target, action: select)
            button.tag = preset.rawValue + (compact ? 0 : Self.sheetTagOffset)
            button.bezelStyle = .rounded
            button.setButtonType(.toggle)
            button.font = .systemFont(ofSize: compact ? 11 : 12, weight: .medium)
            if compact {
                button.controlSize = .small
                button.identifier = NSUserInterfaceItemIdentifier("inline-crop-preset-\(preset.rawValue)")
            }
            row.addArrangedSubview(button)
            return button
        }
    }

    func update(orientation: VideoCropOrientation, active: VideoCropPreset, allowsFree: Bool = true) {
        segment.selectedSegment = orientation.rawValue
        for (button, preset) in zip(buttons, VideoCropPreset.allCases) {
            button.title = preset.title(for: orientation)
            button.state = preset == active ? .on : .off
            button.isEnabled = allowsFree || preset != .free
        }
    }
}

/// Hosts CropEditorView in a document-modal sheet. It does not save anything;
/// the caller continues into the existing NSSavePanel only after an explicit
/// export confirmation.
@MainActor
final class CropEditorSheetController: NSViewController {
    private let session: CropEditorSession
    private let previewImage: NSImage?
    private let resultHandler: (CropEditorResult) -> Void
    private let editorView = CropEditorView()
    private let rasterLabel = NSTextField(labelWithString: "")
    private var presetControls: CropPresetControls?
    private var sheet: NSWindow?
    private var didFinish = false

    init(sourceSize: CGSize, previewImage: NSImage?, initialSelection: VideoCropSelection?, resultHandler: @escaping (CropEditorResult) -> Void) {
        session = CropEditorSession(sourceSize: sourceSize, initialSelection: initialSelection)
        self.previewImage = previewImage
        self.resultHandler = resultHandler
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSStackView(axis: .vertical, spacing: 10)
        root.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)

        let heading = NSTextField(labelWithString: "导出画幅")
        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        root.addArrangedSubview(heading)

        let presetRow = NSStackView(axis: .horizontal, spacing: 6)

        presetControls = CropPresetControls(in: presetRow, compact: false, target: self,
                                           orient: #selector(changeOrientation(_:)), select: #selector(selectPreset(_:)))
        root.addArrangedSubview(presetRow)

        editorView.sourceSize = session.sourceSize
        editorView.previewImage = previewImage
        editorView.widthAnchor.constraint(equalToConstant: 720).isActive = true
        editorView.heightAnchor.constraint(equalToConstant: 430).isActive = true
        editorView.selectionChanged = { [weak self] rect, interaction in
            guard let self else { return }
            self.session.updateSelection(rect: rect, interaction: interaction)
            self.updateControls()
        }
        root.addArrangedSubview(editorView)

        rasterLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        rasterLabel.textColor = .secondaryLabelColor
        rasterLabel.alignment = .center
        root.addArrangedSubview(rasterLabel)

        let description = NSTextField(wrappingLabelWithString: "拖动画面内可平移取景；四角均可调整画幅。横向/纵向切换会保留固定比例和取景中心；固定比例保持比例，自由框选可独立调整宽高。只裁切，不放大。")
        description.font = .systemFont(ofSize: 11)
        description.textColor = .secondaryLabelColor
        description.maximumNumberOfLines = 2
        description.alignment = .center
        description.widthAnchor.constraint(equalToConstant: 720).isActive = true
        root.addArrangedSubview(description)

        let actions = NSStackView(axis: .horizontal, spacing: 8)
        actions.addCropActions(target: self, cancel: #selector(cancel(_:)), accept: #selector(accept(_:)))
        root.addArrangedSubview(actions)

        view = root
        updateControls()
    }

    func present(for parent: NSWindow) {
        // `loadViewIfNeeded()` is macOS 14+. Accessing `view` has the same
        // eager-load behavior on the app's macOS 13 deployment target.
        _ = view
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 770, height: 575), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "导出画幅"
        window.isReleasedWhenClosed = false
        window.contentViewController = self
        sheet = window
        parent.beginSheet(window) { [weak self] _ in
            guard let self, !self.didFinish else { return }
            self.finish(.cancelled)
        }
    }

    @objc private func selectPreset(_ sender: NSButton) {
        guard let preset = VideoCropPreset(rawValue: sender.tag - CropPresetControls.sheetTagOffset) else { return }
        session.selectPreset(preset)
        updateControls()
    }

    @objc private func changeOrientation(_ sender: NSSegmentedControl) {
        guard let orientation = VideoCropOrientation(rawValue: sender.selectedSegment) else { return }
        session.changeOrientation(to: orientation)
        updateControls()
    }

    @objc private func accept(_ sender: Any?) { finish(.selected(session.exportSelection)) }
    @objc private func cancel(_ sender: Any?) { finish(.cancelled) }

    private func updateControls() {
        let activePreset = session.selection?.preset ?? .original
        editorView.selection = session.selection
        presetControls?.update(orientation: session.orientation, active: activePreset)
        rasterLabel.stringValue = session.rasterDescription
    }

    private func finish(_ result: CropEditorResult) {
        guard !didFinish else { return }
        didFinish = true
        let sheet = self.sheet
        self.sheet = nil
        if let sheet, let parent = sheet.sheetParent {
            parent.endSheet(sheet)
        } else {
            sheet?.orderOut(nil)
        }
        resultHandler(result)
    }
}
