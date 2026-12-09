import AppKit
import AVFoundation
import XCTest
@testable import MediaPreview

final class CropCornerProperties: XCTestCase {
    @MainActor
    private func mouseEvent(_ type: NSEvent.EventType, at windowPoint: NSPoint, in window: NSWindow? = nil) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type,
            location: windowPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window?.windowNumber ?? 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: type == .leftMouseUp ? 0 : 1
        ))
    }

    @MainActor
    private func firstDescendant<T: NSView>(of type: T.Type, in root: NSView) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let match = firstDescendant(of: type, in: child) { return match }
        }
        return nil
    }

    func testFreeResizeKeepsTheOppositeCornerAtPixelPrecision() throws {
        for side in [256, 8192, 65_536, Int(Int32.max) - 1] {
            let source = CGSize(width: side, height: side)
            let initial = CGRect(x: CGFloat(side - 200), y: 80, width: 100, height: 112)
            for handle in CropResizeHandle.allCases {
                for offset in [-3.25, 0.5, 3.0, 3000.0] {
                    let rect = try XCTUnwrap(VideoCropMath.resized(initial, handle: handle,
                        by: CGPoint(x: offset, y: -offset), in: source))
                    XCTAssertEqual(handle.isLeft ? rect.maxX : rect.minX, handle.isLeft ? initial.maxX : initial.minX)
                    XCTAssertEqual(handle.isTop ? rect.maxY : rect.minY, handle.isTop ? initial.maxY : initial.minY)
                    XCTAssertTrue(CGRect(origin: .zero, size: source).contains(rect))
                    for value in [rect.minX, rect.minY, rect.width, rect.height] {
                        XCTAssertTrue(Int(value).isMultiple(of: 2))
                    }
                }
            }
        }
    }

    @MainActor
    func testHandlesFollowEachAxisOfTheDisplayedRaster() throws {
        let view = CropEditorView(frame: CGRect(x: 0, y: 0, width: 600, height: 350))
        view.sourceSize = CGSize(width: 4096, height: 2048)
        view.displayedRectOverride = CGRect(x: 40, y: 30, width: 512, height: 288)
        view.selection = VideoCropSelection(preset: .free, sourceRect: CGRect(x: 512, y: 256, width: 2048, height: 1024))
        for handle in CropResizeHandle.allCases {
            let expected = CGPoint(x: handle.isLeft ? 104 : 360, y: handle.isTop ? 282 : 138)
            let geometry = try XCTUnwrap(view.cropHandleGeometries.first { $0.handle == handle })
            XCTAssertEqual(geometry.center, expected)
            XCTAssertEqual(view.resizeHandle(at: expected), handle)
        }
    }

    func testMinimumSizeNeverPushesTheStationaryCornerPastTheAvailableRaster() throws {
        let source = CGSize(width: 256, height: 256)
        for handle in CropResizeHandle.allCases {
            let small = CGRect(x: handle.isLeft ? 0 : 248, y: handle.isTop ? 0 : 248, width: 8, height: 8)
            let delta = CGPoint(x: handle.isLeft ? 1 : -1, y: handle.isTop ? 1 : -1)
            XCTAssertEqual(VideoCropMath.resized(small, handle: handle, by: .zero, in: source), small)
            XCTAssertEqual(VideoCropMath.resized(small, handle: handle, by: delta, in: source), small)
        }
    }

    @MainActor
    func testSheetCropEditorHitTestsAndDragsAllFourCornersWithNonZeroOrigin() throws {
        for sourceSize in [CGSize(width: 1920, height: 1080), CGSize(width: 1080, height: 1920)] {
            for preset in [VideoCropPreset.free, .original, .square, .widescreenSixteenByNine] {
                let initialRect: CGRect
                if let ratio = preset.aspectRatio(for: .horizontal) {
                    initialRect = try XCTUnwrap(VideoCropMath.maximumCrop(in: sourceSize, aspectRatio: ratio))
                } else {
                    initialRect = CGRect(origin: .zero, size: sourceSize)
                }
                let controller = CropEditorSheetController(
                    sourceSize: sourceSize,
                    previewImage: nil,
                    initialSelection: VideoCropSelection(preset: preset, orientation: .horizontal, sourceRect: initialRect, canvasSize: sourceSize)
                ) { _ in }
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 770, height: 575), styleMask: [.titled], backing: .buffered, defer: false)
                window.contentViewController = controller
                controller.view.layoutSubtreeIfNeeded()

                let editor = try XCTUnwrap(firstDescendant(of: CropEditorView.self, in: controller.view))
                XCTAssertGreaterThan(editor.frame.origin.y, 40, "Sheet editor sits above bottom controls and must handle non-zero frame origin")
                let root = try XCTUnwrap(window.contentView)

                for handle in CropResizeHandle.allCases {
                    editor.selection = VideoCropSelection(preset: preset, orientation: .horizontal, sourceRect: initialRect, canvasSize: sourceSize)
                    let geometry = try XCTUnwrap(editor.cropHandleGeometries.first { $0.handle == handle })
                    let centerInWindow = editor.convert(geometry.center, to: nil)
                    let centerInRoot = editor.convert(geometry.center, to: root)
                    let hit = try XCTUnwrap(root.hitTest(centerInRoot), "Handle \(handle) in \(preset) on \(sourceSize) must be hit-testable")
                    XCTAssertTrue(hit === editor, "Expected CropEditorView for \(handle), got \(type(of: hit))")

                    let inwardDelta = CGPoint(x: handle.isLeft ? 36 : -36, y: handle.isTop ? -36 : 36)
                    let dragEndInWindow = NSPoint(x: centerInWindow.x + inwardDelta.x, y: centerInWindow.y + inwardDelta.y)
                    let before = try XCTUnwrap(editor.selection?.sourceRect)
                    hit.mouseDown(with: try mouseEvent(.leftMouseDown, at: centerInWindow, in: window))
                    hit.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: dragEndInWindow, in: window))
                    hit.mouseUp(with: try mouseEvent(.leftMouseUp, at: dragEndInWindow, in: window))
                    let after = try XCTUnwrap(editor.selection?.sourceRect)

                    XCTAssertLessThan(after.width, before.width, "Dragging \(handle) inward must shrink width in \(preset)")
                    XCTAssertLessThan(after.height, before.height, "Dragging \(handle) inward must shrink height in \(preset)")
                    if handle.isLeft {
                        XCTAssertEqual(after.maxX, before.maxX, "Right edge must stay anchored when dragging \(handle)")
                        XCTAssertGreaterThan(after.minX, before.minX)
                    } else {
                        XCTAssertEqual(after.minX, before.minX, "Left edge must stay anchored when dragging \(handle)")
                        XCTAssertLessThan(after.maxX, before.maxX)
                    }
                    if handle.isTop {
                        XCTAssertEqual(after.maxY, before.maxY, "Bottom edge must stay anchored when dragging \(handle)")
                        XCTAssertGreaterThan(after.minY, before.minY)
                    } else {
                        XCTAssertEqual(after.minY, before.minY, "Top edge must stay anchored when dragging \(handle)")
                        XCTAssertLessThan(after.maxY, before.maxY)
                    }
                }
            }
        }
    }

    @MainActor
    func testInlineVideoCropHitTestsAndDragsAllFourCornersInsideWindowHierarchy() throws {
        let videoURL = URL(fileURLWithPath: "/tmp/cutty-inline-crop-hit-test.mp4")
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: videoURL, mediaKind: .video))
        for sourceSize in [CGSize(width: 1920, height: 1080), CGSize(width: 1080, height: 1920)] {
            let controller = PreviewController(url: videoURL, mediaKind: .video, metadataInspector: nil)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.contentViewController = controller
            controller.view.layoutSubtreeIfNeeded()
            defer { controller.tearDown() }

            let scope = VideoExportScope.full(sourceDuration: 4)
            controller.enterInlineVideoCrop(
                sourceSize: sourceSize,
                context: InlineVideoCropExportContext(
                    scope: scope,
                    plan: plan,
                    executableURL: URL(fileURLWithPath: "/usr/bin/true"),
                    displayTransform: VideoDisplayTransform(),
                    sourceHasAudio: true
                )
            )
            controller.view.layoutSubtreeIfNeeded()

            let surface = try XCTUnwrap(firstDescendant(of: ZoomablePlayerSurface.self, in: controller.view))
            let overlay = try XCTUnwrap(firstDescendant(of: CropEditorView.self, in: controller.view))
            XCTAssertGreaterThan(surface.frame.origin.x, 40, "Video surface sits right of the left control rail")

            for handle in CropResizeHandle.allCases {
                let freeFull = VideoCropSelection(preset: .free, sourceRect: CGRect(origin: .zero, size: sourceSize), canvasSize: sourceSize)
                overlay.selection = freeFull
                let geometry = try XCTUnwrap(overlay.cropHandleGeometries.first { $0.handle == handle })
                let centerInController = overlay.convert(geometry.center, to: controller.view)
                let centerInWindow = overlay.convert(geometry.center, to: nil)
                let hit = try XCTUnwrap(controller.view.hitTest(centerInController), "Inline crop handle \(handle) on \(sourceSize) must be hit-testable")
                XCTAssertTrue(hit === overlay, "Expected inline CropEditorView for \(handle) on \(sourceSize), got \(type(of: hit))")

                var draggedRect: CGRect?
                let originalCallback = overlay.selectionChanged
                overlay.selectionChanged = { rect, interaction in
                    draggedRect = rect
                    originalCallback?(rect, interaction)
                }
                let inwardDelta = CGPoint(x: handle.isLeft ? 32 : -32, y: handle.isTop ? -32 : 32)
                let endInWindow = NSPoint(x: centerInWindow.x + inwardDelta.x, y: centerInWindow.y + inwardDelta.y)
                hit.mouseDown(with: try mouseEvent(.leftMouseDown, at: centerInWindow, in: window))
                hit.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: endInWindow, in: window))
                hit.mouseUp(with: try mouseEvent(.leftMouseUp, at: endInWindow, in: window))
                overlay.selectionChanged = originalCallback

                let updated = try XCTUnwrap(draggedRect, "Dragging inline \(handle) must update crop selection")
                XCTAssertEqual(handle.isLeft ? updated.maxX : updated.minX, handle.isLeft ? sourceSize.width : 0)
                XCTAssertEqual(handle.isTop ? updated.maxY : updated.minY, handle.isTop ? sourceSize.height : 0)
                XCTAssertLessThan(updated.width, sourceSize.width)
                XCTAssertLessThan(updated.height, sourceSize.height)
            }

            overlay.isHidden = true
            let middleInController = overlay.convert(NSPoint(x: overlay.bounds.midX, y: overlay.bounds.midY), to: controller.view)
            XCTAssertTrue(controller.view.hitTest(middleInController) === surface, "Hidden crop overlay must not intercept events")
        }
    }

    @MainActor
    func testImageSurfaceHitTestsAllFourCornersInsideWindowHierarchy() throws {
        let controller = PreviewController(url: URL(fileURLWithPath: "/tmp/cutty-image-hit-test.png"), mediaKind: .image, metadataInspector: nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 680), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentViewController = controller
        controller.view.layoutSubtreeIfNeeded()
        defer { controller.tearDown() }

        let surface = try XCTUnwrap(firstDescendant(of: ZoomableImageSurface.self, in: controller.view))
        XCTAssertGreaterThan(surface.frame.origin.x, 40)
        for local in [
            NSPoint(x: 8, y: 8),
            NSPoint(x: surface.bounds.maxX - 8, y: 8),
            NSPoint(x: 8, y: surface.bounds.maxY - 8),
            NSPoint(x: surface.bounds.maxX - 8, y: surface.bounds.maxY - 8)
        ] {
            let pointInController = surface.convert(local, to: controller.view)
            XCTAssertTrue(controller.view.hitTest(pointInController) === surface, "Image surface must be hit-testable at \(local)")
        }
    }

    @MainActor
    func testFourKCornerDragReachesMinimumSizeFromInnerHitRectInOneMotion() throws {
        let sourceSize = CGSize(width: 3840, height: 2160)
        let editor = CropEditorView(frame: CGRect(x: 0, y: 0, width: 720, height: 430))
        editor.sourceSize = sourceSize
        editor.selection = VideoCropSelection(preset: .free, sourceRect: CGRect(origin: .zero, size: sourceSize), canvasSize: sourceSize)

        var latest = CGRect.zero
        editor.selectionChanged = { rect, _ in latest = rect }
        let topLeft = try XCTUnwrap(editor.cropHandleGeometries.first { $0.handle == .topLeft })
        // Click near the innermost corner of the 26pt hit box (farthest from top-left corner)
        // and drag past the opposite edge; clamping the moving corner (not the raw pointer)
        // ensures the crop still reaches 32x32 in a single motion.
        let start = NSPoint(x: topLeft.hitRect.maxX - 1, y: topLeft.hitRect.minY + 1)
        let end = NSPoint(x: editor.bounds.maxX + 40, y: editor.bounds.minY - 40)
        editor.mouseDown(with: try mouseEvent(.leftMouseDown, at: start))
        editor.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: end))
        editor.mouseUp(with: try mouseEvent(.leftMouseUp, at: end))

        XCTAssertEqual(latest, CGRect(x: 3808, y: 2128, width: 32, height: 32))
    }

    @MainActor
    func testMinimumFourKCropAtEveryCanvasCornerCanExpandFromInwardHandle() throws {
        let sourceSize = CGSize(width: 3840, height: 2160)
        let editor = CropEditorView(frame: CGRect(x: 0, y: 0, width: 720, height: 430))
        editor.sourceSize = sourceSize

        let cases: [(origin: CGPoint, expectedHandle: CropResizeHandle, clickOffset: CGPoint, dragDelta: CGPoint)] = [
            (CGPoint(x: 0, y: 0), .bottomRight, CGPoint(x: 10, y: -10), CGPoint(x: 80, y: -60)),
            (CGPoint(x: 3808, y: 0), .bottomLeft, CGPoint(x: -10, y: -10), CGPoint(x: -80, y: -60)),
            (CGPoint(x: 0, y: 2128), .topRight, CGPoint(x: 10, y: 10), CGPoint(x: 80, y: 60)),
            (CGPoint(x: 3808, y: 2128), .topLeft, CGPoint(x: -10, y: 10), CGPoint(x: -80, y: 60))
        ]

        for item in cases {
            let initial = CGRect(origin: item.origin, size: CGSize(width: 32, height: 32))
            editor.selection = VideoCropSelection(preset: .free, sourceRect: initial, canvasSize: sourceSize)
            let targetGeometry = try XCTUnwrap(editor.cropHandleGeometries.first { $0.handle == item.expectedHandle })
            let click = NSPoint(
                x: min(max(targetGeometry.center.x + item.clickOffset.x, targetGeometry.hitRect.minX + 1), targetGeometry.hitRect.maxX - 1),
                y: min(max(targetGeometry.center.y + item.clickOffset.y, targetGeometry.hitRect.minY + 1), targetGeometry.hitRect.maxY - 1)
            )
            XCTAssertEqual(
                editor.resizeHandle(at: click),
                item.expectedHandle,
                "Clicking inward of a 32x32 4K crop at \(item.origin) must select \(item.expectedHandle)"
            )

            var latest: CGRect?
            editor.selectionChanged = { rect, _ in latest = rect }
            let end = NSPoint(x: click.x + item.dragDelta.x, y: click.y + item.dragDelta.y)
            editor.mouseDown(with: try mouseEvent(.leftMouseDown, at: click))
            editor.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: end))
            editor.mouseUp(with: try mouseEvent(.leftMouseUp, at: end))

            let expanded = try XCTUnwrap(latest, "Inward corner \(item.expectedHandle) at \(item.origin) must expand the crop")
            XCTAssertGreaterThan(expanded.width, initial.width)
            XCTAssertGreaterThan(expanded.height, initial.height)
        }
    }

    @MainActor
    func testRotatedMirroredInlineVideoCropSurvivesWindowResizesAcrossAllFourCorners() throws {
        let videoURL = URL(fileURLWithPath: "/tmp/cutty-rotated-inline-crop-resize.mp4")
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: videoURL, mediaKind: .video))
        let controller = PreviewController(url: videoURL, mediaKind: .video, metadataInspector: nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentViewController = controller
        controller.view.layoutSubtreeIfNeeded()
        defer { controller.tearDown() }

        let transform = VideoDisplayTransform(quarterTurnsClockwise: 1, isMirrored: true)
        let surface = try XCTUnwrap(firstDescendant(of: ZoomablePlayerSurface.self, in: controller.view))
        surface.setDisplayTransform(transform)
        let rotatedSize = transform.outputSize(for: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(rotatedSize, CGSize(width: 1080, height: 1920))

        controller.enterInlineVideoCrop(
            sourceSize: rotatedSize,
            context: InlineVideoCropExportContext(
                scope: .full(sourceDuration: 4),
                plan: plan,
                executableURL: URL(fileURLWithPath: "/usr/bin/true"),
                displayTransform: transform,
                sourceHasAudio: false
            )
        )
        let overlay = try XCTUnwrap(firstDescendant(of: CropEditorView.self, in: controller.view))

        for windowSize in [NSSize(width: 960, height: 680), NSSize(width: 1360, height: 860)] {
            window.setContentSize(windowSize)
            controller.view.layoutSubtreeIfNeeded()

            for handle in CropResizeHandle.allCases {
                overlay.selection = VideoCropSelection(preset: .free, sourceRect: CGRect(origin: .zero, size: rotatedSize), canvasSize: rotatedSize)
                let geometry = try XCTUnwrap(overlay.cropHandleGeometries.first { $0.handle == handle })
                let centerInController = overlay.convert(geometry.center, to: controller.view)
                let centerInWindow = overlay.convert(geometry.center, to: nil)
                let hit = try XCTUnwrap(controller.view.hitTest(centerInController))
                XCTAssertTrue(hit === overlay, "Handle \(handle) must hit-test after resize to \(windowSize)")

                var updated: CGRect?
                let originalCallback = overlay.selectionChanged
                overlay.selectionChanged = { rect, interaction in
                    updated = rect
                    originalCallback?(rect, interaction)
                }
                let dragDelta = CGPoint(x: handle.isLeft ? 24 : -24, y: handle.isTop ? -24 : 24)
                let endInWindow = NSPoint(x: centerInWindow.x + dragDelta.x, y: centerInWindow.y + dragDelta.y)
                hit.mouseDown(with: try mouseEvent(.leftMouseDown, at: centerInWindow, in: window))
                hit.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: endInWindow, in: window))
                hit.mouseUp(with: try mouseEvent(.leftMouseUp, at: endInWindow, in: window))
                overlay.selectionChanged = originalCallback

                let rect = try XCTUnwrap(updated)
                XCTAssertEqual(handle.isLeft ? rect.maxX : rect.minX, handle.isLeft ? rotatedSize.width : 0)
                XCTAssertEqual(handle.isTop ? rect.maxY : rect.minY, handle.isTop ? rotatedSize.height : 0)
                XCTAssertLessThan(rect.width, rotatedSize.width)
                XCTAssertLessThan(rect.height, rotatedSize.height)
            }
        }
    }
}
