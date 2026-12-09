import AppKit
import AVKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import MediaPreview

final class MediaPreviewTests: XCTestCase {
    private func syntheticWaveformFixtureURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/synthetic-waveform-12s.m4a")
    }

    @MainActor
    private func firstDescendant<T: NSView>(of type: T.Type, in view: NSView, where matches: (T) -> Bool = { _ in true }) -> T? {
        if let match = view as? T, matches(match) { return match }
        for subview in view.subviews {
            if let match = firstDescendant(of: type, in: subview, where: matches) { return match }
        }
        return nil
    }

    @MainActor
    private func button(titled title: String, in view: NSView) -> NSButton? {
        firstDescendant(of: NSButton.self, in: view) { $0.title == title || $0.accessibilityLabel() == title }
    }

    @MainActor
    private func identifier(_ value: String, in view: NSView) -> NSView? {
        firstDescendant(of: NSView.self, in: view) { $0.identifier?.rawValue == value }
    }

    @MainActor
    private func requiredView<T: NSView>(_ id: String, in controller: PreviewController, as type: T.Type,
                                         file: StaticString = #filePath, line: UInt = #line) throws -> T {
        try XCTUnwrap(identifier(id, in: controller.view) as? T, id, file: file, line: line)
    }

    @MainActor
    private func center(of view: NSView, in parent: NSView) -> NSPoint {
        view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: parent)
    }

    private func secondsRange(_ start: Double, duration: Double) -> CMTimeRange {
        CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                    duration: CMTime(seconds: duration, preferredTimescale: 600))
    }

    private func values(after flag: String, in arguments: [String]) -> [String] {
        zip(arguments, arguments.dropFirst()).compactMap { option, value in option == flag ? value : nil }
    }

    private func value(after flag: String, in arguments: [String]) -> String? {
        values(after: flag, in: arguments).first
    }

    @MainActor
    private func keyDown(_ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [],
                         window: NSWindow? = nil) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                       windowNumber: window?.windowNumber ?? 0, context: nil, characters: text,
                                       charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    @MainActor
    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow? = nil,
                       clickCount: Int = 1, eventNumber: Int = 0) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                         windowNumber: window?.windowNumber ?? 0, context: nil,
                                         eventNumber: eventNumber, clickCount: clickCount, pressure: 1))
    }

    @MainActor
    private func preview(_ url: URL, kind: MediaKind = .video,
                         inspector: MediaMetadataInspector? = .live,
                         size: CGSize = CGSize(width: 1306, height: 900)) -> PreviewController {
        let controller = PreviewController(url: url, mediaKind: kind, metadataInspector: inspector)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(origin: .zero, size: size)
        controller.view.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in controller.tearDown() }
        return controller
    }

    @MainActor
    private func enterCrop(_ controller: PreviewController, plan: FFmpegTrimExportPlan, duration: Double,
                           size: CGSize = CGSize(width: 1920, height: 1080), hasAudio: Bool = true) {
        let context = InlineVideoCropExportContext(scope: .full(sourceDuration: duration), plan: plan,
                                                  executableURL: URL(fileURLWithPath: "/usr/bin/ffmpeg"),
                                                  displayTransform: VideoDisplayTransform(), sourceHasAudio: hasAudio)
        controller.enterInlineVideoCrop(sourceSize: size, context: context)
    }

    @MainActor
    private func durationEditorPanel(_ url: URL, style: NSWindow.StyleMask) throws -> (PreviewPanel, PreviewController) {
        let controller = preview(url, inspector: nil)
        let panel = PreviewPanel(contentRect: controller.view.bounds, styleMask: style, backing: .buffered, defer: false)
        panel.contentViewController = controller
        controller.view.frame = try XCTUnwrap(panel.contentView).bounds
        controller.view.layoutSubtreeIfNeeded()
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: url, mediaKind: .video))
        enterCrop(controller, plan: plan, duration: 6.25)
        controller.view.layoutSubtreeIfNeeded()
        return (panel, controller)
    }

    private func screenshotFixtureImage(width: Int, height: Int) throws -> CGImage {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let bytes = try XCTUnwrap(bitmap.bitmapData)
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * bitmap.bytesPerRow + x * 4
                bytes[offset] = UInt8((x * 31 + y * 17) % 255)
                bytes[offset + 1] = UInt8((x * 11 + y * 43) % 255)
                bytes[offset + 2] = UInt8((x * 47 + y * 7) % 255)
                bytes[offset + 3] = 255
            }
        }
        return try XCTUnwrap(bitmap.cgImage)
    }

    func testLaunchInputsPreserveFilePathsAndSkipAppKitArguments() {
        let file = URL(fileURLWithPath: "/tmp/example movie.mp4").standardizedFileURL
        for input in [file.path, file.absoluteString] {
            for appKit in [[], ["-psn_0_12345"]] {
                XCTAssertEqual(LaunchInput.mediaURL(from: ["MediaPreview"] + appKit + [input]), file)
            }
        }
        for input in [[], [""], ["https://example.com/movie.mp4"]] {
            XCTAssertNil(LaunchInput.mediaURL(from: ["MediaPreview"] + input))
        }
    }

    func testRegistryOpensReusesAndClosesOnlyTheSelectedWindowInEveryFourEventTrace() {
        let urls = ["/tmp/first.mp4", "/tmp/second.mp4"].map { URL(fileURLWithPath: $0) }
        func visit(_ registry: PreviewSessionRegistry<Int>, _ model: [Int?], depth: Int) {
            XCTAssertEqual(registry.count, model.compactMap { $0 }.count)
            XCTAssertEqual(registry.isEmpty, model.allSatisfy { $0 == nil })
            for i in urls.indices { XCTAssertEqual(registry.value(for: urls[i]), model[i]) }
            guard depth < 4 else { return }
            for i in urls.indices {
                let alias = urls[i].deletingLastPathComponent().appendingPathComponent("folder/../" + urls[i].lastPathComponent)
                for url in [urls[i], alias] {
                    var next = registry, expected = model
                    XCTAssertEqual(next.insert(depth, for: url), model[i] == nil)
                    expected[i] = model[i] ?? depth
                    visit(next, expected, depth: depth + 1)
                }
                var next = registry, expected = model
                XCTAssertEqual(next.removeFirstValue(where: { $0 == model[i] }), model[i])
                expected[i] = nil
                visit(next, expected, depth: depth + 1)
            }
        }
        visit(PreviewSessionRegistry(), [nil, nil], depth: 0)
    }

    @MainActor
    func testAppDelegateKeepsTheFinderServiceProcessAliveAfterAppKitLastWindowDecision() {
        let delegate = AppDelegate()

        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    }

    func testPreviewPanelSizeUsesScreenFractionOnLargeScreen() {
        for (screen, expected) in [(CGSize(width: 1920, height: 1080), CGSize(width: 1305.6, height: 734.4)),
                                   (CGSize(width: 1200, height: 800), CGSize(width: 960, height: 680)),
                                   (CGSize(width: 900, height: 600), CGSize(width: 612, height: 408))] {
            let size = PreviewPanelLayout.size(for: screen)
            XCTAssertEqual(size.width, expected.width, accuracy: 0.001)
            XCTAssertEqual(size.height, expected.height, accuracy: 0.001)
            XCTAssertLessThanOrEqual(size.width, screen.width - 2 * PreviewPanelLayout.screenMargin)
            XCTAssertLessThanOrEqual(size.height, screen.height - 2 * PreviewPanelLayout.screenMargin)
        }
    }

    func testPreviewPanelVisibleFramePrefersPrimaryThenMainThenFallback() {
        let primary = NSRect(x: -2_560, y: 0, width: 2_560, height: 1_440)
        let main = NSRect(x: 0, y: 24, width: 1_920, height: 1_056)
        let fallback = NSRect(x: 20, y: 30, width: 960, height: 680)

        for first in [nil, primary] {
            for second in [nil, main] {
                XCTAssertEqual(PreviewPanelLayout.selectedVisibleFrame(primaryScreen: first, mainScreen: second, fallback: fallback),
                               first ?? second ?? fallback)
            }
        }
    }

    func testCascadeStartsCenteredAndStaysVisibleAcrossDisplays() {
        for screen in [NSRect(x: -2560, y: 0, width: 2560, height: 1400),
                       NSRect(x: 100, y: 200, width: 1200, height: 800)] {
            let content = PreviewPanelLayout.size(for: screen.size)
            for size in [CGSize(width: 1000, height: 600), CGSize(width: content.width, height: content.height + 28)] {
                let centered = PreviewPanelLayout.targetFrame(for: screen, windowFrameSize: size)
                XCTAssertEqual(centered.midX, screen.midX, accuracy: 0.001)
                XCTAssertEqual(centered.midY, screen.midY, accuracy: 0.001)
                for index in [0, 1, 2, 7, 100] {
                    let frame = PreviewPanelLayout.targetFrame(for: screen, windowFrameSize: size, cascadeIndex: index)
                    XCTAssertEqual(frame.size, size)
                    XCTAssertTrue(screen.contains(frame))
                    XCTAssertEqual(frame.minX, min(screen.maxX - size.width, centered.minX + 28 * CGFloat(index)), accuracy: 0.001)
                    XCTAssertEqual(frame.minY, max(screen.minY, centered.minY - 28 * CGFloat(index)), accuracy: 0.001)
                }
            }
        }
    }

    @MainActor
    func testPreviewPanelsUseOrdinaryManagedCollectionBehavior() {
        let behavior = PreviewPanel.standardCollectionBehavior

        XCTAssertEqual(behavior, [.managed])
        XCTAssertFalse(behavior.contains(.fullScreenPrimary))
        XCTAssertEqual(PreviewPanel.standardAnimationBehavior, .none)
        XCTAssertFalse(PreviewPanel.releasesWhenClosed)
    }

    func testPreviewPanelClosePolicyDefersNativeCloseUntilAppTermination() {
        var policy = PreviewPanelClosePolicy()

        XCTAssertFalse(policy.allowsNativeClose)
        policy.beginApplicationTermination()
        XCTAssertTrue(policy.allowsNativeClose)
    }

    @MainActor
    func testPreviewPanelRestoresComputedContentSizeAfterControllerAssignment() throws {
        let expectedSize = PreviewPanelLayout.size(for: CGSize(width: 1_920, height: 998))
        let panel = PreviewPanel(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        let controller = NSViewController()
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))

        panel.contentViewController = controller
        panel.setContentSize(expectedSize)

        let contentView = try XCTUnwrap(panel.contentView)
        XCTAssertEqual(contentView.frame.size.width, expectedSize.width.rounded(), accuracy: 0.001)
        XCTAssertEqual(contentView.frame.size.height, expectedSize.height.rounded(), accuracy: 0.001)
    }

    @MainActor
    func testPlayerWidthFillsCenteredStackContentWidth() {
        let root = NSStackView(frame: NSRect(x: 0, y: 0, width: 1_306, height: 700))
        root.orientation = .vertical
        root.alignment = .centerX
        root.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        let player = AVPlayerView(frame: .zero)
        player.heightAnchor.constraint(equalToConstant: 430).isActive = true
        root.addArrangedSubview(player)
        PreviewContentLayout.constrainToContentWidth(player, in: root)

        root.layoutSubtreeIfNeeded()

        XCTAssertEqual(player.frame.width, 1_278, accuracy: 0.001)
        XCTAssertEqual(player.frame.midX, root.bounds.midX, accuracy: 0.001)
    }

    @MainActor
    func testVideoLayoutKeepsHeaderCompactAndExpandsCenteredViewportAtLargeSizes() throws {
        let contentSizes = [
            CGSize(width: 960, height: 680),
            CGSize(width: 1_306, height: 700),
            CGSize(width: 1_630, height: 900),
            CGSize(width: 1_920, height: 1_080)
        ]
        for enriched in [false, true] {
            var headerHeights: [CGFloat] = []
            var mediaSizes: [CGSize] = []
            var surfaceSizes: [CGSize] = []

            let transformTitles = ["逆90°", "顺90°", "镜像", "截图"]
            for contentSize in contentSizes {
                let controller = PreviewController(url: URL(fileURLWithPath: "/tmp/example.mp4"), mediaKind: .video)
                defer { controller.tearDown() }
                controller.loadViewIfNeeded()
                controller.view.frame = NSRect(origin: .zero, size: contentSize)

                if enriched {
                    controller.setMetadataRows(["1920×1080 · H.264 · 24 fps"], ["00:00:12 · 48 Mbps"])
                }
                controller.view.layoutSubtreeIfNeeded()

                let root = try XCTUnwrap(identifier("preview-root", in: controller.view))
                let metadataStack = try requiredView("preview-metadata-stack", in: controller, as: NSStackView.self)
                let mediaRow = try requiredView("preview-media-row", in: controller, as: NSStackView.self)
                let surface = try XCTUnwrap(firstDescendant(of: ZoomablePlayerSurface.self, in: controller.view))
                let playerView = try XCTUnwrap(firstDescendant(of: AVPlayerView.self, in: surface))
                let timeline = try XCTUnwrap(firstDescendant(of: TimelineView.self, in: controller.view))
                let leftRail = try XCTUnwrap(identifier("preview-left-control-rail", in: controller.view))
                let rightRail = try XCTUnwrap(identifier("preview-right-control-rail", in: controller.view))
                let controls = try transformTitles.map { try XCTUnwrap(button(titled: $0, in: controller.view)) }

                let rootFrame = root.convert(root.bounds, to: controller.view)
                let headerFrame = metadataStack.convert(metadataStack.bounds, to: controller.view)
                let mediaFrame = mediaRow.convert(mediaRow.bounds, to: controller.view)
                let surfaceFrame = surface.convert(surface.bounds, to: controller.view)
                let timelineFrame = timeline.convert(timeline.bounds, to: controller.view)

                XCTAssertEqual(rootFrame.width, contentSize.width, accuracy: 0.5)
                XCTAssertEqual(rootFrame.height, contentSize.height, accuracy: 0.5)
                XCTAssertLessThanOrEqual(headerFrame.height, metadataStack.fittingSize.height + 0.5, "Metadata may use only its intrinsic two-row height")
                XCTAssertLessThan(headerFrame.height, 50, "The header must not absorb maximized-window height")
                XCTAssertEqual(headerFrame.maxY, rootFrame.maxY - 12, accuracy: 0.5)
                XCTAssertEqual(surfaceFrame.minY, mediaFrame.minY, accuracy: 0.5)
                XCTAssertEqual(surfaceFrame.maxY, mediaFrame.maxY, accuracy: 0.5)
                XCTAssertEqual(playerView.frame.midX, surface.bounds.midX, accuracy: 0.5)
                XCTAssertEqual(playerView.frame.midY, surface.bounds.midY, accuracy: 0.5)
                XCTAssertEqual(playerView.videoGravity, .resizeAspect)
                XCTAssertEqual(timelineFrame.height, 76, accuracy: 0.5)
                XCTAssertGreaterThanOrEqual(timelineFrame.minY, rootFrame.minY + 11.5)
                XCTAssertLessThan(timelineFrame.maxY, mediaFrame.minY)

                let leftRailFrame = leftRail.convert(leftRail.bounds, to: controller.view)
                let rightRailFrame = rightRail.convert(rightRail.bounds, to: controller.view)
                let volume = try XCTUnwrap(firstDescendant(of: VerticalVolumeControl.self, in: controller.view))
                let mute = try XCTUnwrap(button(titled: "静音", in: controller.view))
                let speed = try XCTUnwrap(button(titled: "8×", in: controller.view))
                for control in [volume, mute, speed] {
                    let point = center(of: control, in: controller.view)
                    XCTAssertTrue(controller.view.hitTest(point) === control)
                }
                XCTAssertEqual(surfaceFrame.midX, rootFrame.midX, accuracy: 0.5)
                XCTAssertEqual(surfaceFrame.midX, mediaFrame.midX, accuracy: 0.5)
                XCTAssertEqual(leftRailFrame.width, rightRailFrame.width, accuracy: 0.5)
                XCTAssertEqual(surfaceFrame.minX - leftRailFrame.maxX, 12, accuracy: 0.5)
                XCTAssertEqual(rightRailFrame.minX - surfaceFrame.maxX, 12, accuracy: 0.5)
                XCTAssertFalse(leftRail.hasAmbiguousLayout)
                XCTAssertFalse(surface.hasAmbiguousLayout)
                XCTAssertFalse(rightRail.hasAmbiguousLayout)

                for frame in [leftRailFrame, surfaceFrame, rightRailFrame] {
                    XCTAssertGreaterThanOrEqual(frame.minX, mediaFrame.minX - 0.5)
                    XCTAssertLessThanOrEqual(frame.maxX, mediaFrame.maxX + 0.5)
                    XCTAssertGreaterThanOrEqual(frame.minY, mediaFrame.minY - 0.5)
                    XCTAssertLessThanOrEqual(frame.maxY, mediaFrame.maxY + 0.5)
                }

                for (button, title) in zip(controls, transformTitles) {
                    XCTAssertEqual(button.toolTip, title)
                    XCTAssertEqual(button.accessibilityLabel(), title)
                    XCTAssertEqual(button.frame.width, 46, accuracy: 0.5)
                    XCTAssertEqual(button.frame.height, 46, accuracy: 0.5)
                    XCTAssertEqual(button.frame.width, button.frame.height, accuracy: 0.5)
                    if button.image != nil {
                        XCTAssertTrue(button.title.isEmpty)
                        XCTAssertEqual(button.imagePosition, .imageOnly)
                    } else {
                        XCTAssertEqual(button.title, title)
                        XCTAssertEqual(button.imagePosition, .noImage)
                    }
                    let point = center(of: button, in: controller.view)
                    XCTAssertTrue(controller.view.hitTest(point) === button, "\(title) must remain hit-testable")
                }

                let centers = controls.map { $0.convert(NSPoint(x: $0.bounds.midX, y: $0.bounds.midY), to: controller.view) }
                XCTAssertGreaterThan(centers[0].y, centers[1].y)
                XCTAssertGreaterThan(centers[1].y, centers[2].y)
                XCTAssertGreaterThan(centers[2].y, centers[3].y)

                headerHeights.append(headerFrame.height)
                mediaSizes.append(mediaFrame.size)
                surfaceSizes.append(surfaceFrame.size)
            }

            for index in 1..<contentSizes.count {
                XCTAssertEqual(headerHeights[index], headerHeights[0], accuracy: 0.5)
                XCTAssertGreaterThan(mediaSizes[index].height, mediaSizes[index - 1].height)
                XCTAssertGreaterThan(surfaceSizes[index].width, surfaceSizes[index - 1].width)
                XCTAssertGreaterThan(surfaceSizes[index].height, surfaceSizes[index - 1].height)
            }
        }

        let imageController = PreviewController(url: URL(fileURLWithPath: "/tmp/example.jpg"), mediaKind: .image)
        imageController.loadViewIfNeeded()
        XCTAssertNil(button(titled: "截图", in: imageController.view))

        let audioController = PreviewController(url: URL(fileURLWithPath: "/tmp/example.m4a"), mediaKind: .audio)
        audioController.loadViewIfNeeded()
        XCTAssertNil(button(titled: "截图", in: audioController.view))
    }

    // NSEvent has no public magnify-event constructor. Drive the real responder
    // with the magnification and window coordinates delivered by AppKit.
    private final class MagnifyEvent: NSEvent, @unchecked Sendable {
        var delta: CGFloat = 0
        var focus = CGPoint.zero
        override var type: EventType { .magnify }
        override var magnification: CGFloat { delta }
        override var locationInWindow: CGPoint { focus }
    }

    @MainActor
    func testImageCanvasMagnificationRespondsAtEachFocusAndResetsOnDoubleClick() throws {
        for size in [CGSize(width: 400, height: 300), CGSize(width: 281, height: 519)] {
            let canvas = ZoomableImageSurface(frame: CGRect(origin: .zero, size: size))
            let panel = NSWindow(contentRect: canvas.frame, styleMask: .borderless, backing: .buffered, defer: true)
            panel.contentView = canvas
            canvas.needsLayout = true
            canvas.layoutSubtreeIfNeeded()
            let layer = try XCTUnwrap(canvas.imageView.layer)
            for x in [0.1, 0.5, 0.9] {
                for y in [0.1, 0.5, 0.9] {
                    let point = CGPoint(x: size.width * x, y: size.height * y)
                    let receiver = try XCTUnwrap(canvas.hitTest(point))
                    XCTAssertTrue(receiver === canvas)
                    let pinch = MagnifyEvent()
                    pinch.focus = canvas.convert(point, to: nil)
                    for (delta, expected) in [(-4.0, 1.0), (2, 3), (20, 6), (-1.5, 4.5)] {
                        pinch.delta = delta
                        receiver.magnify(with: pinch)
                        XCTAssertEqual(canvas.magnification, expected)
                        XCTAssertEqual(layer.transform.m11, expected, accuracy: 0.0001)
                        XCTAssertEqual(layer.position.x, size.width / 2 + (1 - expected) * (point.x - size.width / 2), accuracy: 0.001)
                        XCTAssertEqual(layer.position.y, size.height / 2 + (1 - expected) * (point.y - size.height / 2), accuracy: 0.001)
                    }
                    let doubleClick = try mouse(.leftMouseDown, at: pinch.focus, in: panel, clickCount: 2)
                    receiver.mouseDown(with: doubleClick)
                    XCTAssertEqual(canvas.magnification, 1)
                    XCTAssertEqual(layer.position, CGPoint(x: size.width / 2, y: size.height / 2))
                }
            }
        }
    }

    func testBitratePrefersVideoStreamThenContainerFallback() {
        XCTAssertEqual(MetadataFormatter.preferredVideoBitrate(video: 1_000_000, format: 2_000_000), 1_000_000)
        XCTAssertEqual(MetadataFormatter.preferredVideoBitrate(video: nil, format: 2_000_000), 2_000_000)
        XCTAssertEqual(MetadataFormatter.preferredVideoBitrate(video: 0, format: 2_000_000), 2_000_000)
        XCTAssertNil(MetadataFormatter.preferredVideoBitrate(video: nil, format: nil))
    }

    func testPlaybackMathJumpAndShuttle() {
        XCTAssertEqual(PlaybackMath.jump(time: 95, duration: 100, fraction: 0.05), 100)
        XCTAssertEqual(PlaybackMath.jump(time: 2, duration: 100, fraction: -0.05), 0)
        XCTAssertEqual(PlaybackMath.jump(time: 40, duration: 100, fraction: 0.05), 45)
        XCTAssertEqual(PlaybackMath.nextShuttleRate(currentRate: 0, direction: .forward), 1)
        XCTAssertEqual(PlaybackMath.nextShuttleRate(currentRate: 1, direction: .forward), 2)
        XCTAssertEqual(PlaybackMath.nextShuttleRate(currentRate: 4, direction: .forward), 8)
        XCTAssertEqual(PlaybackMath.nextShuttleRate(currentRate: 8, direction: .forward), 8)
        XCTAssertEqual(PlaybackMath.nextShuttleRate(currentRate: 4, direction: .reverse), -1)
        XCTAssertEqual(PlaybackMath.nextShuttleRate(currentRate: -1, direction: .reverse), -2)
    }

    func testVerticalVolumeControlClampsValues() {
        XCTAssertEqual(VolumeControlMath.clamped(-0.2), 0)
        XCTAssertEqual(VolumeControlMath.clamped(0.6), 0.6)
        XCTAssertEqual(VolumeControlMath.clamped(1.2), 1)
    }

    @MainActor
    func testLeftPlaybackControlsWinHitTestingOverVideoCanvas() throws {
        let controller = preview(URL(fileURLWithPath: "/tmp/example.mp4"), size: CGSize(width: 1306, height: 700))

        let volume = try XCTUnwrap(firstDescendant(of: VerticalVolumeControl.self, in: controller.view))
        let mute = try XCTUnwrap(button(titled: "静音", in: controller.view))
        let restart = try XCTUnwrap(button(titled: "↶ 开头", in: controller.view))
        let counterclockwise = try XCTUnwrap(button(titled: "逆90°", in: controller.view))
        let clockwise = try XCTUnwrap(button(titled: "顺90°", in: controller.view))
        let mirror = try XCTUnwrap(button(titled: "镜像", in: controller.view))
        let screenshot = try XCTUnwrap(button(titled: "截图", in: controller.view))
        let transformStack = try XCTUnwrap(counterclockwise.superview as? NSStackView)
        let surface = try XCTUnwrap(firstDescendant(of: ZoomablePlayerSurface.self, in: controller.view))
        let playerView = try XCTUnwrap(firstDescendant(of: AVPlayerView.self, in: controller.view))
        let player = try XCTUnwrap(playerView.player)

        for size in [CGSize(width: 960, height: 680), CGSize(width: 1306, height: 700), CGSize(width: 1920, height: 1080)] {
            controller.view.frame.size = size
            controller.view.layoutSubtreeIfNeeded()
            for control in [volume, mute, restart, counterclockwise, clockwise, mirror, screenshot] {
                XCTAssertFalse(control.bounds.isEmpty)
                for x in [0.25, 0.5, 0.75] {
                    for y in [0.25, 0.5, 0.75] {
                        let local = CGPoint(x: x * control.bounds.width, y: y * control.bounds.height)
                        XCTAssertTrue(controller.view.hitTest(control.convert(local, to: controller.view)) === control)
                    }
                }
            }
        }

        let volumeX = center(of: volume, in: controller.view).x
        let stackX = center(of: transformStack, in: controller.view).x
        let transforms = [counterclockwise, clockwise, mirror, screenshot].map { center(of: $0, in: controller.view) }
        XCTAssertFalse(transformStack.frame.isEmpty, "The transform controls must have an arranged, laid-out frame")
        XCTAssertGreaterThan(transforms[0].x, volumeX)
        XCTAssertGreaterThan(stackX, volumeX)
        XCTAssertLessThan(stackX, center(of: surface, in: controller.view).x)
        for (above, below) in zip(transforms, transforms.dropFirst()) {
            XCTAssertGreaterThan(above.y, below.y)
        }
        XCTAssertEqual(surface.displayTransform, VideoDisplayTransform())

        func setVolume(_ fraction: Float, eventType: NSEvent.EventType) throws {
            let local = CGPoint(x: volume.bounds.midX, y: CGFloat(fraction) * volume.bounds.height)
            let event = try mouse(eventType, at: volume.convert(local, to: nil))
            if eventType == .leftMouseDown { volume.mouseDown(with: event) } else { volume.mouseDragged(with: event) }
        }
        for level: Float in [0.01, 0.35, 0.7, 1] {
            try setVolume(level, eventType: .leftMouseDown)
            for expectedMute in [true, false, true] {
                mute.performClick(nil)
                XCTAssertEqual(player.isMuted, expectedMute)
                XCTAssertEqual(volume.value, expectedMute ? 0 : level, accuracy: 0.001)
                if !expectedMute { XCTAssertEqual(player.volume, level, accuracy: 0.001) }
            }
            for replacement in [1 - level, level] {
                try setVolume(replacement, eventType: .leftMouseDragged)
                XCTAssertFalse(player.isMuted)
                XCTAssertEqual(player.volume, replacement, accuracy: 0.001)
                XCTAssertEqual(volume.value, replacement, accuracy: 0.001)
            }
        }

        clockwise.performClick(nil)
        XCTAssertEqual(surface.displayTransform.quarterTurnsClockwise, 1)
        XCTAssertEqual(surface.playerView.frame.size, CGSize(width: surface.bounds.height, height: surface.bounds.width))
        counterclockwise.performClick(nil)
        XCTAssertEqual(surface.displayTransform.quarterTurnsClockwise, 0)
        mirror.performClick(nil)
        XCTAssertTrue(surface.displayTransform.isMirrored)
        mirror.performClick(nil)
        XCTAssertFalse(surface.displayTransform.isMirrored)
    }

    @MainActor
    func testRestartButtonSeeksAndPlaysOnlyItsOwnPreview() async throws {
        let fixture = syntheticWaveformFixtureURL()
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
        try FileManager.default.copyItem(at: fixture, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        let previews = [fixture, copy].map { PreviewController(url: $0, mediaKind: .audio, metadataInspector: nil) }
        defer { previews.forEach { $0.tearDown() } }
        let players = try previews.map { preview in
            preview.loadViewIfNeeded()
            let surface = try XCTUnwrap(firstDescendant(of: AVPlayerView.self, in: preview.view))
            let player = try XCTUnwrap(surface.player)
            player.isMuted = true
            return player
        }
        for i in players.indices {
            for (k, player) in players.enumerated() {
                player.pause()
                let at = CMTime(value: Int64(3 + k), timescale: 1)
                let moved = await player.seek(to: at, toleranceBefore: .zero, toleranceAfter: .zero)
                XCTAssertTrue(moved)
                XCTAssertEqual(player.currentTime().seconds, at.seconds, accuracy: 0.05)
            }
            let peer = players[1 - i]
            let peerTime = peer.currentTime().seconds
            try XCTUnwrap(button(titled: "↶ 开头", in: previews[i].view)).performClick(nil)
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(3))
            while players[i].rate == 0 && clock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(players[i].rate, 1)
            XCTAssertLessThan(players[i].currentTime().seconds, 1)
            XCTAssertEqual(peer.rate, 0)
            XCTAssertEqual(peer.currentTime().seconds, peerTime, accuracy: 0.001)
        }
    }

    @MainActor
    func testAudioExportButtonIsAvailableBelowTrimExportForMediaPreview() throws {
        let controller = preview(URL(fileURLWithPath: "/tmp/example.mp4"))

        let trim = try XCTUnwrap(button(titled: "裁切导出…", in: controller.view))
        let audio = try XCTUnwrap(button(titled: "导出音频…", in: controller.view))
        XCTAssertLessThan(audio.frame.midY, trim.frame.midY)
        XCTAssertTrue(audio.isEnabled)

        let audioOnlyController = PreviewController(url: URL(fileURLWithPath: "/tmp/example.m4a"), mediaKind: .audio)
        audioOnlyController.loadViewIfNeeded()
        for title in ["逆90°", "顺90°", "镜像", "截图"] {
            XCTAssertNil(button(titled: title, in: audioOnlyController.view))
        }
    }

    func testVideoLoopDefaultsOnWithoutChangingAudioOrImageDefaults() {
        XCTAssertTrue(PlaybackLoopPolicy.defaultLoopEnabled(for: .video))
        XCTAssertFalse(PlaybackLoopPolicy.defaultLoopEnabled(for: .audio))
        XCTAssertFalse(PlaybackLoopPolicy.defaultLoopEnabled(for: .image))
    }

    private func decodeJPEG(_ data: Data, file: StaticString = #filePath, line: UInt = #line) throws -> (CGImageSource, CGImage) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil), file: file, line: line)
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier, file: file, line: line)
        return (source, try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil), file: file, line: line))
    }

    func testImageJPEGConversionAndCompressionAreReadableStrictlyCappedAndUseTransformedFullRaster() throws {
        let original = try screenshotFixtureImage(width: 100, height: 60)
        let transformed = try ImageRasterExporter.renderedImage(
            source: original,
            plan: ImageExportPlan(displayTransform: VideoDisplayTransform(quarterTurnsClockwise: 1, isMirrored: true), crop: nil)
        )
        XCTAssertEqual(transformed.width, 60)
        XCTAssertEqual(transformed.height, 100)

        XCTAssertGreaterThanOrEqual(ImageJPEGExporter.conversionQuality, 0.95)
        let conversion = try ImageJPEGExporter.conversionData(from: transformed)
        let (_, conversionImage) = try decodeJPEG(conversion)
        XCTAssertEqual(conversionImage.width, 60)
        XCTAssertEqual(conversionImage.height, 100)

        let target = try XCTUnwrap(ImageJPEGCompressionTarget(decimalMegabytes: 0.020))
        XCTAssertEqual(target.requestedBytes, 20_000)
        XCTAssertEqual(target.safetyMarginBytes, 16 * 1024)
        XCTAssertEqual(target.safeCapBytes, 3_616)
        XCTAssertTrue(target.exactTargetDescription.contains("严格小于 3616 bytes"))
        let compressed = try ImageJPEGExporter.compressedData(from: transformed, target: target)
        XCTAssertLessThan(compressed.count, target.safeCapBytes)
        let (compressedSource, _) = try decodeJPEG(compressed)
        let compressedProperties = CGImageSourceCopyPropertiesAtIndex(compressedSource, 0, nil) as? [CFString: Any] ?? [:]
        let compressedEXIF = compressedProperties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        // ImageIO may synthesize pixel dimensions for a JPEG, but it must not
        // carry user EXIF/TIFF metadata or a stale orientation tag forward.
        XCTAssertNil(compressedEXIF[kCGImagePropertyExifDateTimeOriginal])
        XCTAssertNil(compressedProperties[kCGImagePropertyTIFFDictionary])
        XCTAssertNil(compressedProperties[kCGImagePropertyOrientation])
    }

    func testVideoScreenshotJPEGIsReadableAtFullTransformedFrameResolution() throws {
        // AVAssetImageGenerator applies the source preferred orientation before
        // this exporter sees its CGImage. A 100×60 natural track with that
        // orientation therefore arrives as 60×100; the user turn swaps it back
        // to 100×60 without dropping pixels or taking a viewport crop.
        let preferredSize = VideoDisplayTransform.preferredDisplaySize(
            naturalSize: CGSize(width: 100, height: 60),
            preferredTransform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 60, ty: 0)
        )
        XCTAssertEqual(preferredSize, CGSize(width: 60, height: 100))

        let data = try VideoFrameScreenshotExporter.jpegData(
            from: screenshotFixtureImage(width: 60, height: 100),
            displayTransform: VideoDisplayTransform(quarterTurnsClockwise: 1, isMirrored: true)
        )
        try VideoFrameScreenshotExporter.validateJPEG(data, expectedWidth: 100, expectedHeight: 60)

        let (_, image) = try decodeJPEG(data)
        XCTAssertEqual(image.width * image.height, 60 * 100)
        XCTAssertGreaterThanOrEqual(ImageJPEGExporter.conversionQuality, 0.95)
    }

    func testVideoScreenshotCaptureGateRejectsConcurrentRequestUntilFinished() {
        var gate = VideoFrameScreenshotCaptureGate()
        XCTAssertTrue(gate.begin())
        XCTAssertTrue(gate.isPending)
        XCTAssertFalse(gate.begin())
        gate.finish()
        XCTAssertFalse(gate.isPending)
        XCTAssertTrue(gate.begin())
    }

    func testScreenshotCollisionPreservesSourceAndPendingFrameAcrossPermissionFallback() throws {
        let manager = FileManager.default
        let jpeg = try VideoFrameScreenshotExporter.jpegData(from: screenshotFixtureImage(width: 80, height: 48),
                                                              displayTransform: .init())
        for fallback in [false, true] {
            let destination = try testDirectory()
            let origin = fallback ? destination.appendingPathComponent("微信视频") : destination
            if fallback { try manager.createDirectory(at: origin, withIntermediateDirectories: false) }
            let source = origin.appendingPathComponent(fallback ? "原视频.mp4" : "原视频.mov")
            let occupied = destination.appendingPathComponent("原视频-截图-001.jpg")
            let sourceBytes = Data("source movie".utf8)
            let existing = Data("existing screenshot".utf8)
            try sourceBytes.write(to: source)
            try existing.write(to: occupied)
            if fallback { try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: origin.path) }
            defer {
                if fallback { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: origin.path) }
            }
            if fallback {
                XCTAssertThrowsError(try VideoFrameScreenshotSavePlan.commitJPEGData(jpeg, beside: source)) { error in
                    guard case .directoryUnavailable? = error as? VideoFrameScreenshotError else {
                        return XCTFail("Expected a directory permission failure, got \(error)")
                    }
                }
            }
            let output = try fallback
                ? VideoFrameScreenshotSavePlan.commitJPEGData(jpeg, beside: source, in: destination)
                : VideoFrameScreenshotSavePlan.commitJPEGData(jpeg, beside: source)
            XCTAssertEqual(output, destination.appendingPathComponent("原视频-截图-002.jpg"))
            let saved = try Data(contentsOf: output)
            XCTAssertEqual(saved, jpeg)
            try VideoFrameScreenshotExporter.validateJPEG(saved, expectedWidth: 80, expectedHeight: 48)
            XCTAssertEqual(try Data(contentsOf: source), sourceBytes)
            XCTAssertEqual(try Data(contentsOf: occupied), existing)
            if fallback {
                XCTAssertEqual(try manager.contentsOfDirectory(atPath: origin.path), [source.lastPathComponent])
            }
            let names = try manager.contentsOfDirectory(atPath: destination.path)
            XCTAssertFalse(names.contains { $0.hasPrefix(".MediaPreview-Screenshot-") })
        }
    }

    func testImageJPEGCompressionRejectsAnImpossibleExclusiveCap() throws {
        let original = try screenshotFixtureImage(width: 2, height: 2)
        let target = try XCTUnwrap(ImageJPEGCompressionTarget(decimalMegabytes: 0.0001))
        XCTAssertEqual(target.safeCapBytes, 1)
        XCTAssertThrowsError(try ImageJPEGExporter.compressedData(from: original, target: target)) { error in
            guard case .impossibleCompressionCap = error as? ImageJPEGExportError else {
                return XCTFail("Expected a clear impossible-cap rejection, got \(error)")
            }
        }
    }

    func testImageExportPlanAppliesCropOnTheTransformedDisplayCanvas() throws {
        let source = CGSize(width: 20, height: 10)
        let crop = VideoCropSelection(
            preset: .free,
            sourceRect: CGRect(x: 2, y: 4, width: 6, height: 8),
            canvasSize: CGSize(width: 10, height: 20)
        )
        let plan = ImageExportPlan(displayTransform: VideoDisplayTransform(quarterTurnsClockwise: 1, isMirrored: true), crop: crop)

        XCTAssertEqual(plan.canvasSize(for: source), CGSize(width: 10, height: 20))
        XCTAssertEqual(try XCTUnwrap(plan.cropRect(for: source)), crop.sourceRect)
        let raster = try screenshotFixtureImage(width: 20, height: 10)
        let rendered = try ImageRasterExporter.renderedImage(source: raster, plan: plan)
        XCTAssertEqual(rendered.width, 6)
        XCTAssertEqual(rendered.height, 8)
        XCTAssertNil(
            ImageExportPlan(
                displayTransform: VideoDisplayTransform(quarterTurnsClockwise: 1),
                crop: VideoCropSelection(preset: .free, sourceRect: CGRect(x: 8, y: 18, width: 4, height: 4))
            ).cropRect(for: source)
        )
    }

    func testImageRasterExporterWritesTransformedCropAsValidPNG() throws {
        let temporaryDirectory = try testDirectory()

        let original = try screenshotFixtureImage(width: 8, height: 6)
        let plan = ImageExportPlan(
            displayTransform: VideoDisplayTransform(quarterTurnsClockwise: 1, isMirrored: true),
            crop: VideoCropSelection(preset: .free, sourceRect: CGRect(x: 1, y: 2, width: 4, height: 4), canvasSize: CGSize(width: 6, height: 8))
        )
        let rendered = try ImageRasterExporter.renderedImage(source: original, plan: plan)
        let outputURL = temporaryDirectory.appendingPathComponent("transformed-crop.png", isDirectory: false)
        try ImageRasterExporter.write(rendered, typeIdentifier: UTType.png.identifier as CFString, properties: nil, to: outputURL)

        let source = try XCTUnwrap(CGImageSourceCreateWithURL(outputURL as CFURL, nil))
        let readback = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
        XCTAssertEqual(readback.width, 4)
        XCTAssertEqual(readback.height, 4)
    }

    @MainActor
    func testImagePreviewAddsImageTransformAndRightSideSaveControls() throws {
        let controller = preview(URL(fileURLWithPath: "/tmp/example.jpg"), kind: .image, size: CGSize(width: 1306, height: 700))

        let counterclockwise = try XCTUnwrap(button(titled: "逆90°", in: controller.view))
        let clockwise = try XCTUnwrap(button(titled: "顺90°", in: controller.view))
        let mirror = try XCTUnwrap(button(titled: "镜像", in: controller.view))
        let cropSave = try XCTUnwrap(button(titled: "裁切保存…", in: controller.view))
        let convertJPEG = try XCTUnwrap(button(titled: "转 JPG", in: controller.view))
        let compressJPEG = try XCTUnwrap(button(titled: "压缩图片…", in: controller.view))
        let surface = try XCTUnwrap(firstDescendant(of: ZoomableImageSurface.self, in: controller.view))

        let surfaceX = center(of: surface, in: controller.view).x
        for control in [counterclockwise, clockwise, mirror, cropSave, convertJPEG, compressJPEG] {
            let point = center(of: control, in: controller.view)
            if [cropSave, convertJPEG, compressJPEG].contains(control) {
                XCTAssertGreaterThan(point.x, surfaceX)
            } else {
                XCTAssertLessThan(point.x, surfaceX)
            }
            XCTAssertTrue(controller.view.hitTest(point) === control)
        }
        for title in ["截图", "循环", "裁切导出…", "导出音频…"] {
            XCTAssertNil(button(titled: title, in: controller.view))
        }

        clockwise.performClick(nil)
        XCTAssertEqual(surface.displayTransform.quarterTurnsClockwise, 1)
        XCTAssertEqual(surface.imageView.frame.size, CGSize(width: surface.bounds.height, height: surface.bounds.width))
        counterclockwise.performClick(nil)
        mirror.performClick(nil)
        XCTAssertTrue(surface.displayTransform.isMirrored)
    }

    func testABLoopNormalizationAndWaveform() {
        XCTAssertEqual(ABLoopMath.normalized(a: 8, b: 2, duration: 10), 2...8)
        XCTAssertNil(ABLoopMath.normalized(a: 2, b: 2, duration: 10))
        XCTAssertNil(ABLoopMath.normalized(a: 2, b: 4, duration: 0))
        XCTAssertEqual(WaveformMath.bars(count: 12).count, 12)
        XCTAssertTrue(WaveformMath.bars(count: 12).allSatisfy { $0 >= 0 && $0 <= 1 })
    }

    func testABTrimExportPlanSuggestsSiblingMovieWithoutChangingSource() {
        let source = URL(fileURLWithPath: "/tmp/采访最终版.mp4")
        XCTAssertEqual(ABTrimExportPlan.suggestedFilename(for: source, fileExtension: "mp4"), "采访最终版-AB剪辑.mp4")
        XCTAssertEqual(ABTrimExportPlan.suggestedOutputURL(for: source, fileExtension: "mp4"), URL(fileURLWithPath: "/tmp/采访最终版-AB剪辑.mp4"))
    }

    func testVideoExportButtonRequiresAvailableScopeAndIdleUI() throws {
        let duration = 10.0
        let full = try XCTUnwrap(VideoExportScope.resolve(a: nil, b: nil, sourceDuration: duration))
        XCTAssertTrue(VideoExportButtonPolicy.isEnabled(mediaKind: .video, isBusy: false, inlineCropActive: false, videoScope: full, audioRange: nil))
        XCTAssertFalse(VideoExportButtonPolicy.isEnabled(mediaKind: .video, isBusy: true, inlineCropActive: false, videoScope: full, audioRange: nil))
        XCTAssertFalse(VideoExportButtonPolicy.isEnabled(mediaKind: .video, isBusy: false, inlineCropActive: true, videoScope: full, audioRange: nil))
        XCTAssertFalse(VideoExportButtonPolicy.isEnabled(mediaKind: .video, isBusy: false, inlineCropActive: false, videoScope: nil, audioRange: nil))
    }

    func testLoadedDurationEnablesNoMarkerVideoExportBeforePlayerItemReportsDuration() throws {
        let duration = MediaDurationResolution.preferred(itemDuration: .nan, loadedDuration: 6)
        XCTAssertEqual(duration, 6)
        let scope = VideoExportScope.resolve(a: nil, b: nil, sourceDuration: try XCTUnwrap(duration))
        XCTAssertTrue(
            VideoExportButtonPolicy.isEnabled(
                mediaKind: .video,
                isBusy: false,
                inlineCropActive: false,
                videoScope: scope,
                audioRange: nil
            ),
            "A successfully loaded 6s asset must immediately enable full video export even if AVPlayerItem.duration is still NaN"
        )
        XCTAssertEqual(MediaDurationResolution.preferred(itemDuration: 7, loadedDuration: 6), 7, "A later valid player duration wins")
        XCTAssertNil(MediaDurationResolution.preferred(itemDuration: .nan, loadedDuration: .infinity))
        XCTAssertFalse(
            VideoExportButtonPolicy.isEnabled(
                mediaKind: .video,
                isBusy: false,
                inlineCropActive: false,
                videoScope: VideoExportScope.resolve(a: nil, b: nil, sourceDuration: .nan),
                audioRange: nil
            )
        )
    }

    func testVideoExportSpeedFiltersTempoScopeAndNoAudioBehavior() throws {
        let source = URL(fileURLWithPath: "/tmp/source.mp4")
        let destination = URL(fileURLWithPath: "/tmp/output.mp4")
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: source, mediaKind: .video))
        let ab = CMTimeRange(start: CMTime(value: 9, timescale: 4), duration: CMTime(value: 5, timescale: 1))
        let tempo = [0.5: "0.5", 0.75: "0.75", 1.25: "1.25", 1.5: "1.5", 2: "2", 4: "2,atempo=2", 8: "2,atempo=2,atempo=2"]
        for scope in [VideoExportScope.full(sourceDuration: 8), .ab(ab)] {
            for rate in FFmpegTrimExportPlan.supportedPlaybackRates {
                let sourceSeconds = scope.isAB ? 5.0 : 8.0
                let duration = sourceSeconds / rate
                var limits = scope.isAB ? ["5.000000"] : []
                if scope.isAB && rate != 1 { limits.append(String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), duration)) }
                for hasAudio in [false, true] {
                    let args = plan.arguments(sourceURL: source, destinationURL: destination, scope: scope,
                                              playbackRate: rate, sourceHasAudio: hasAudio)
                    let rateName = FFmpegTrimExportPlan.playbackRateDescription(rate).replacingOccurrences(of: "×", with: "")
                    XCTAssertEqual(scope.outputDuration(playbackRate: rate), duration, accuracy: 0.000001)
                    XCTAssertEqual(values(after: "-ss", in: args), scope.isAB ? ["2.250000"] : [])
                    XCTAssertEqual(values(after: "-t", in: args), limits)
                    XCTAssertEqual(value(after: "-vf", in: args), rate == 1 ? nil : "setpts=PTS/\(rateName)")
                    XCTAssertEqual(value(after: "-af", in: args), hasAudio ? tempo[rate].map { "atempo=" + $0 } : nil)
                    XCTAssertEqual(args.contains("0:a?"), hasAudio)
                    XCTAssertEqual(args.contains("-c:a"), hasAudio)
                }
            }
        }
    }

    /// Expected selection on the movie clock, including windows before the first picture or after the last.
    private func paddedVideoSelection(from start: String, to end: String) -> String {
        let firstFrame = "[first]trim=end_frame=1,select='gte(t,\(end))'"
        let blackBefore = "drawbox=color=black:t=fill,setpts=0,tpad=stop_mode=clone:stop=-1[blank]"
        let cappedSource = ["[blank][body]concat=n=2:v=1:a=0", "tpad=stop_duration=\(end):stop_mode=add:color=black",
                            "trim=start=\(start):end=\(end)", "setpts=PTS-\(start)/TB"].joined(separator: ",")
        return ["split[body][first]", firstFrame + "," + blackBefore, cappedSource].joined(separator: ";")
    }

    func testPaddedExportFiltersSelectTransformRetimingAndPlaceAudioInOrder() throws {
        let source = URL(fileURLWithPath: "/tmp/padding.mp4")
        let destination = URL(fileURLWithPath: "/tmp/padded.mp4")
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: source, mediaKind: .video))
        let selection = CMTimeRange(start: CMTime(value: 5, timescale: 4), duration: CMTime(value: 3, timescale: 1))
        let crop = VideoCropSelection(preset: .square, sourceRect: CGRect(x: 120, y: 40, width: 800, height: 800),
                                      canvasSize: CGSize(width: 1920, height: 1080))
        func seconds(_ value: Double) -> String {
            String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), value)
        }
        for scope in [VideoExportScope.full(sourceDuration: 2), .ab(selection)] {
            for rate in [0.5, 1, 2] {
                let base = (scope.isAB ? 3.0 : 2.0) / rate
                for placement in VideoExportBlackPaddingPlacement.allCases {
                    let extra = scope.isAB && rate == 2 ? 2.5 : (rate == 0.5 ? 2 : 1)
                    let target = base + extra
                    let padding = try VideoExportDurationPadding.make(scope: scope, playbackRate: rate,
                                                                      targetDuration: target, placement: placement)
                    let direction = placement == .tail ? "stop" : "start"
                    let mode = placement == .headFreeze ? "clone" : "add:color=black"
                    let tpad = "tpad=\(direction)_duration=\(seconds(extra)):\(direction)_mode=\(mode)"
                    let delay = String(format: "adelay=%.3f:all=1", locale: Locale(identifier: "en_US_POSIX"), extra * 1000)
                    let range = scope.isAB ? "start=1.250000:duration=3.000000" : "start=0.000000:duration=2.000000"
                    XCTAssertEqual(padding.baseDuration, base)
                    XCTAssertEqual(padding.paddingDuration, extra)
                    XCTAssertEqual(padding.videoFilter, tpad)
                    XCTAssertEqual(padding.audioFilter, placement == .tail ? nil : delay)
                    for hasAudio in [false, true] {
                        let transformCrop = scope.isAB && placement == .headFreeze
                        let transform = transformCrop ? VideoDisplayTransform(quarterTurnsClockwise: 1, isMirrored: true) : VideoDisplayTransform()
                        let args = plan.arguments(sourceURL: source, destinationURL: destination, scope: scope,
                                                  crop: transformCrop ? crop : nil, displayTransform: transform, playbackRate: rate,
                                                  sourceHasAudio: hasAudio, durationPadding: padding)
                        var video = transformCrop ? ["transpose=1", "hflip", "crop=w=800:h=800:x=120:y=40:exact=1", "setsar=1"] : []
                        let origin = scope.isAB ? "1.250000" : "0.000000"
                        let end = scope.isAB ? "4.250000" : "2.000000"
                        video.append(paddedVideoSelection(from: origin, to: end))
                        var audio = ["atrim=\(range)", "asetpts=PTS-\(origin)/TB", "aresample=first_pts=0"]
                        let rateText = rate == 0.5 ? "0.5" : "2"
                        if rate != 1 {
                            video.append("setpts=PTS/\(rateText)")
                            audio.append("atempo=\(rateText)")
                        }
                        video += [tpad, "trim=end=\(seconds(target))"]
                        if placement != .tail { audio.append(delay) }
                        XCTAssertEqual(value(after: "-fps_mode:v", in: args), "vfr")
                        XCTAssertEqual(value(after: "-enc_time_base:v", in: args), "filter")
                        XCTAssertEqual(value(after: "-vf", in: args), video.joined(separator: ","))
                        XCTAssertEqual(value(after: "-af", in: args), hasAudio ? audio.joined(separator: ",") : nil)
                        XCTAssertEqual(values(after: "-map", in: args), hasAudio ? ["0:v:0?", "0:a?"] : ["0:v:0?"])
                        XCTAssertEqual(args.contains("-c:a"), hasAudio)
                        XCTAssertFalse(args.contains("-ss"))
                        XCTAssertEqual(values(after: "-t", in: args), [seconds(target)])
                        XCTAssertGreaterThan(try XCTUnwrap(args.firstIndex(of: "-t")), try XCTUnwrap(args.firstIndex(of: "-c:v")))
                    }
                }
            }
        }
    }

    func testVideoExportTargetDurationRejectsShorterValuesAndKeepsEqualAsNoOp() throws {
        let scope = VideoExportScope.full(sourceDuration: 3)
        XCTAssertEqual(VideoExportDurationPadding.displaySeconds(2.5), "2.5")
        for placement in VideoExportBlackPaddingPlacement.allCases {
            let equal = try VideoExportDurationPadding.make(scope: scope, playbackRate: 1.5, targetDuration: 2, placement: placement)
            XCTAssertEqual(equal.baseDuration, 2, accuracy: 0.000_001)
            XCTAssertFalse(equal.hasPadding)
            XCTAssertNil(equal.videoFilter)
            XCTAssertNil(equal.audioFilter)
            let invalid: [(Double, VideoExportDurationPaddingError)] = [(0, .invalidTarget), (2.5, .targetShorterThanExport(target: 2.5, current: 3))]
            for (target, expected) in invalid {
                XCTAssertThrowsError(try VideoExportDurationPadding.make(scope: scope, playbackRate: 1, targetDuration: target, placement: placement)) { error in
                    XCTAssertEqual(error as? VideoExportDurationPaddingError, expected)
                    if target > 0 { XCTAssertTrue(error.localizedDescription.contains("不会自动裁短")) }
                }
            }
        }
    }

    func testVideoExportFilterOrderTransformsFullABAndSpeedAndSavePresentation() throws {
        let source = URL(fileURLWithPath: "/tmp/骑手素材.mov")
        let destination = URL(fileURLWithPath: "/tmp/output.mov")
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: source, mediaKind: .video))
        let full = VideoExportScope.full(sourceDuration: 7)
        let ab = VideoExportScope.ab(secondsRange(1, duration: 3))
        let crop = VideoCropSelection(
            preset: .square,
            sourceRect: CGRect(x: 120, y: 40, width: 800, height: 800),
            canvasSize: CGSize(width: 1_920, height: 1_080)
        )

        let cases: [(VideoDisplayTransform, VideoCropSelection?, VideoExportScope, Double, String?, String?)] = [
            (.init(), nil, full, 1, nil, nil),
            (.init(quarterTurnsClockwise: -1), nil, full, 1, "transpose=2", nil),
            (.init(isMirrored: true), nil, full, 1, "hflip", nil),
            (.init(quarterTurnsClockwise: 1, isMirrored: true), crop, ab, 4,
             "transpose=1,hflip,crop=w=800:h=800:x=120:y=40:exact=1,setsar=1,setpts=PTS/4", "atempo=2,atempo=2")
        ]
        for (transform, selection, scope, rate, expectedVideo, expectedAudio) in cases {
            let args = plan.arguments(sourceURL: source, destinationURL: destination, scope: scope,
                                      crop: selection, displayTransform: transform, playbackRate: rate, sourceHasAudio: true)
            XCTAssertEqual(value(after: "-vf", in: args), expectedVideo)
            XCTAssertEqual(value(after: "-af", in: args), expectedAudio)
            XCTAssertEqual(value(after: "-metadata:s:v:0", in: args), expectedVideo == nil ? nil : "rotate=0")
        }

        XCTAssertEqual(plan.suggestedVideoFilename(for: source, scope: full, playbackRate: 1), "骑手素材-整片.mov")
        XCTAssertEqual(plan.suggestedVideoFilename(for: source, scope: full, playbackRate: 2), "骑手素材-整片-2x.mov")
        XCTAssertEqual(plan.suggestedVideoFilename(for: source, scope: ab, playbackRate: 1), "骑手素材-AB剪辑.mov")
        XCTAssertEqual(plan.videoSavePanelTitle(scope: full, playbackRate: 2), "导出整段视频 · 2×")
        XCTAssertTrue(plan.videoSavePanelMessage(scope: ab, playbackRate: 1.5, sourceHasAudio: true).contains("A-B 范围"))
        XCTAssertTrue(plan.videoSavePanelMessage(scope: full, playbackRate: 2, sourceHasAudio: false).contains("没有音频轨"))
    }

    func testVideoExportResolutionUsesExactCanvasAndPreservesPixelScale() throws {
        let source = CGSize(width: 3_840, height: 2_160)
        let original = try VideoExportResolutionPlan.make(inputSize: source, preset: .original)
        XCTAssertEqual(original.outputDimensions, VideoExportDimensions(width: 3_840, height: 2_160))
        XCTAssertFalse(original.requiresScaling)

        let p1080 = try VideoExportResolutionPlan.make(inputSize: source, preset: .p1080)
        XCTAssertEqual(p1080.outputDimensions, VideoExportDimensions(width: 1_920, height: 1_080))
        XCTAssertEqual(p1080.ffmpegFilter, "crop=w=1920:h=1080:x=960:y=540:exact=1,pad=w=1920:h=1080:x=(ow-iw)/2:y=(oh-ih)/2:color=black,setsar=1")

        let portrait720 = try VideoExportResolutionPlan.make(inputSize: CGSize(width: 2_160, height: 3_840), preset: .p720)
        XCTAssertEqual(portrait720.outputDimensions, VideoExportDimensions(width: 720, height: 1_280))
        XCTAssertEqual(portrait720.outputDimensions.shortSide, 720)

        let noUpscale = try VideoExportResolutionPlan.make(inputSize: CGSize(width: 1_920, height: 1_080), preset: .p2160)
        XCTAssertEqual(noUpscale.outputDimensions, VideoExportDimensions(width: 3_840, height: 2_160))
        XCTAssertTrue(noUpscale.requiresScaling)
        XCTAssertFalse(noUpscale.ffmpegFilter?.contains("scale=") ?? true)

        let hd = CGSize(width: 1920, height: 1080)
        let locked = try XCTUnwrap(VideoExportResolutionPlan.lockedCustomDimensions(inputSize: hd, editedAxis: .width, requested: 1001))
        XCTAssertEqual(locked, VideoExportDimensions(width: 1000, height: 562))
        func custom(height: Int) throws -> VideoExportResolutionPlan {
            try VideoExportResolutionPlan.make(inputSize: hd, preset: .custom, customWidth: locked.width, customHeight: height)
        }
        XCTAssertEqual(try custom(height: locked.height).outputDimensions, locked)
        XCTAssertThrowsError(try custom(height: 1000)) { error in
            XCTAssertEqual(error as? VideoExportResolutionError, .customAspectRatioMismatch)
        }
    }

    @MainActor
    func testLowResolutionCanvasExportPreservesPixelsInLargerAndSmallerCanvases() throws {
        guard let executable = FFmpegLocator.executableURL() else { throw XCTSkip("Local FFmpeg is not installed") }
        let directory = try testDirectory()
        let source = directory.appendingPathComponent("source.mp4")
        try runTestCommand(executable, ["-v", "error", "-f", "lavfi", "-i", "color=red:s=856x478:r=24:d=0.25", "-c:v", "libx264", "-pix_fmt", "yuv420p", source.path])
        let crop = VideoCropSelection(preset: .widescreenSixteenByNine, sourceRect: CGRect(x: 6, y: 0, width: 850, height: 478), canvasSize: CGSize(width: 856, height: 478))
        let export = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: source, mediaKind: .video))
        let large = try VideoExportResolutionPlan.make(inputSize: crop.sourceRect.size, preset: .p720, aspectRatio: crop.aspectRatio)
        XCTAssertEqual(large.outputDimensions, VideoExportDimensions(width: 1280, height: 720))
        let custom = try XCTUnwrap(VideoExportResolutionPlan.lockedCustomDimensions(inputSize: CGSize(width: 1280, height: 720), editedAxis: .width, requested: 1920))
        XCTAssertEqual(custom, VideoExportDimensions(width: 1920, height: 1080))
        let small = try VideoExportResolutionPlan.make(inputSize: crop.sourceRect.size, preset: .custom, customWidth: 640, customHeight: 360)
        let enlarged = try VideoExportResolutionPlan.make(inputSize: crop.sourceRect.size, preset: .p720, aspectRatio: crop.aspectRatio, scalesContent: true)
        let reduced = try VideoExportResolutionPlan.make(inputSize: crop.sourceRect.size, preset: .custom, customWidth: 640, customHeight: 360, scalesContent: true)
        XCTAssertGreaterThan(enlarged.contentScale.width, 1)
        XCTAssertLessThan(reduced.contentScale.width, 1)
        for (index, resolution) in [large, small, enlarged, reduced].enumerated() {
            let movie = directory.appendingPathComponent("output-\(index).mp4")
            try runTestCommand(executable, export.arguments(sourceURL: source, destinationURL: movie, scope: .full(sourceDuration: 0.25), crop: crop, sourceHasAudio: false, outputResolution: resolution))
            let png = movie.appendingPathExtension("png")
            try runTestCommand(executable, ["-v", "error", "-i", movie.path, "-frames:v", "1", png.path])
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: png)))
            XCTAssertEqual(bitmap.pixelsWide, resolution.outputDimensions.width)
            XCTAssertEqual(bitmap.pixelsHigh, resolution.outputDimensions.height)
            let center = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
            XCTAssertGreaterThan(center.redComponent, 0.9)
            if resolution == large {
                let black = try XCTUnwrap(bitmap.colorAt(x: 200, y: 360)?.usingColorSpace(.deviceRGB))
                let red = try XCTUnwrap(bitmap.colorAt(x: 220, y: 360)?.usingColorSpace(.deviceRGB))
                XCTAssertLessThan(black.redComponent, 0.05)
                XCTAssertGreaterThan(red.redComponent, 0.9)
            } else {
                let edge = try XCTUnwrap(bitmap.colorAt(x: 1, y: 1)?.usingColorSpace(.deviceRGB))
                XCTAssertGreaterThan(edge.redComponent, 0.9)
            }
        }
        let layout = VideoCanvasPreviewLayout(sourceSize: CGSize(width: 856, height: 478), selection: crop.sourceRect, outputSize: large.outputDimensions.size, contentScale: CGSize(width: 1, height: 1))
        let surface = ZoomablePlayerSurface(frame: CGRect(x: 0, y: 0, width: 1280, height: 720))
        surface.setCanvasPreviewLayout(layout)
        let visible = try XCTUnwrap(surface.visibleCanvasContentRect)
        XCTAssertEqual(visible, CGRect(x: 215, y: 121, width: 850, height: 478))
        XCTAssertEqual(surface.displayedContentRect(for: layout.sourceSize).size, layout.sourceSize)
        surface.setDisplayTransform(VideoDisplayTransform(quarterTurnsClockwise: 1, isMirrored: true))
        XCTAssertEqual(surface.playerView.frame.size, CGSize(width: 478, height: 856))
        let controller = preview(source, inspector: nil)
        controller.enterInlineVideoCrop(sourceSize: CGSize(width: 856, height: 478), context: InlineVideoCropExportContext(scope: .full(sourceDuration: 0.25), plan: export, executableURL: executable, displayTransform: VideoDisplayTransform(), sourceHasAudio: false))
        try XCTUnwrap(button(titled: "16:9", in: controller.view)).performClick(nil)
        let control = try requiredView("inline-crop-output-resolution", in: controller, as: NSPopUpButton.self)
        control.selectItem(at: VideoExportResolutionPreset.p720.rawValue)
        XCTAssertTrue(control.sendAction(control.action, to: control.target))
        controller.view.layoutSubtreeIfNeeded()
        let live = try XCTUnwrap(firstDescendant(of: ZoomablePlayerSurface.self, in: controller.view))
        XCTAssertEqual(live.canvasPreviewLayout?.outputSize, CGSize(width: 1280, height: 720))
        XCTAssertEqual(live.canvasPreviewLayout?.contentScale, CGSize(width: 1, height: 1))
        let overlay = try XCTUnwrap(firstDescendant(of: CropEditorView.self, in: controller.view))
        XCTAssertEqual(overlay.fitCanvasRectOverride, live.framingCanvasRect)
        XCTAssertLessThan(try XCTUnwrap(overlay.canvasContentRectOverride).width, live.framingCanvasRect.width)
        let scaleButton = try requiredView("inline-crop-scale-content", in: controller, as: NSButton.self)
        XCTAssertEqual(scaleButton.state, .off)
        scaleButton.performClick(nil)
        XCTAssertEqual(scaleButton.state, .on)
        XCTAssertEqual(live.canvasPreviewLayout?.contentScale, enlarged.contentScale)
        XCTAssertEqual(try XCTUnwrap(overlay.canvasContentRectOverride).width, live.framingCanvasRect.width, accuracy: 1)
        scaleButton.performClick(nil)
        XCTAssertEqual(live.canvasPreviewLayout?.contentScale, CGSize(width: 1, height: 1))
    }

    @MainActor
    func testMuteExportControlResetsAndDisablesForSilentSource() async throws {
        let folder = try testDirectory()
        let source = folder.appendingPathComponent("with-audio.mp4")
        let ffmpeg = try XCTUnwrap(FFmpegLocator.executableURL())
        let probe = try XCTUnwrap(ExternalMediaToolLocator.executableURL(named: "ffprobe"))
        try runTestCommand(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=10:duration=1",
                                    "-f", "lavfi", "-i", "sine=frequency=550:duration=1", "-c:v", "libx264",
                                    "-threads", "1", "-c:a", "aac", "-n", source.path])
        let controller = preview(source, inspector: nil, size: CGSize(width: 960, height: 900))
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: source, mediaKind: .video))
        let scope = VideoExportScope.full(sourceDuration: 1)
        func enter(_ hasAudio: Bool) {
            controller.enterInlineVideoCrop(sourceSize: CGSize(width: 96, height: 64), context: InlineVideoCropExportContext(scope: scope, plan: plan, executableURL: ffmpeg, displayTransform: VideoDisplayTransform(isMirrored: true), sourceHasAudio: hasAudio))
        }
        enter(true)
        controller.view.layoutSubtreeIfNeeded()
        let mute = try requiredView("inline-crop-mute-export", in: controller, as: NSButton.self)
        XCTAssertTrue(mute.isEnabled)
        XCTAssertEqual(mute.state, .off)
        XCTAssertFalse(mute.frame.isEmpty)
        let bottom = try XCTUnwrap(identifier("inline-crop-bottom-row", in: controller.view))
        let muteRect = mute.convert(mute.bounds, to: bottom)
        let cancel = try requiredView("inline-crop-cancel", in: controller, as: NSButton.self)
        XCTAssertGreaterThanOrEqual(muteRect.minX, 0)
        XCTAssertLessThanOrEqual(muteRect.maxX, bottom.bounds.maxX)
        XCTAssertLessThanOrEqual(muteRect.maxX, cancel.convert(cancel.bounds, to: bottom).minX)
        let previewMute = try XCTUnwrap(button(titled: "静音", in: controller.view))
        let playerView = try XCTUnwrap(firstDescendant(of: AVPlayerView.self, in: controller.view))
        let player = try XCTUnwrap(playerView.player)
        for playbackMuted in [false, true] {
            if player.isMuted != playbackMuted { previewMute.performClick(nil) }
            for outputMuted in [true, false] {
                XCTAssertEqual(mute.state, .off)
                if outputMuted { mute.performClick(nil) }
                let request = try XCTUnwrap(controller.inlineVideoExportRequest())
                XCTAssertEqual(request.muteExport, outputMuted)
                let output = folder.appendingPathComponent("export-\(playbackMuted)-\(outputMuted).mp4")
                XCTAssertFalse(request.preservesSource, "Mirroring selects the normal video encoder")
                cancel.performClick(nil)
                controller.startVideoExport(request, destination: output, replacementConfirmed: false)
                let deadline = ContinuousClock.now.advanced(by: .seconds(8))
                while !FileManager.default.fileExists(atPath: output.path) && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
                let tracks = try runTestCommand(probe, ["-v", "error", "-show_entries", "stream=codec_type",
                                                       "-of", "csv=p=0", output.path], stdoutOnly: true)
                XCTAssertEqual(tracks.split(whereSeparator: \.isNewline).map(String.init), outputMuted ? ["video"] : ["video", "audio"])
                try runTestCommand(ffmpeg, ["-v", "error", "-xerror", "-i", output.path, "-f", "null", "-"])
                XCTAssertEqual(player.isMuted, playbackMuted)
                enter(true)
            }
        }
        cancel.performClick(nil)
        enter(false)
        XCTAssertFalse(mute.isEnabled)
        XCTAssertEqual(mute.state, .off)
    }

    @MainActor
    func testAudioExportCanCancelDuringLookupAndEncodingWithoutPublishing() async throws {
        let files = FileManager.default
        let directory = try testDirectory()
        let source = syntheticWaveformFixtureURL()
        let real = try XCTUnwrap(FFmpegLocator.executableURL())
        let slow = directory.appendingPathComponent("realtime-ffmpeg")
        try files.createSymbolicLink(at: directory.appendingPathComponent("ffmpeg"), withDestinationURL: real)
        try "#!/bin/sh\nexec \"${0%/*}/ffmpeg\" -re \"$@\"\n".write(to: slow, atomically: false, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: slow.path)
        let target = directory.appendingPathComponent("existing.wav")
        let prior = Data("prior export".utf8)
        try prior.write(to: target)
        let controller = PreviewController(url: source, mediaKind: .audio, metadataInspector: nil)
        defer { controller.tearDown() }
        controller.loadViewIfNeeded()
        let start = try XCTUnwrap(button(titled: "导出音频…", in: controller.view))
        let stop = try XCTUnwrap(button(titled: "取消导出", in: controller.view))
        let status = try requiredView("preview-export-status", in: controller, as: NSTextField.self)

        for closePreview in [false, true] {
            start.performClick(nil)
            let preparation = try XCTUnwrap(controller.exportPreparationTask)
            XCTAssertFalse(stop.isHidden)
            if closePreview { controller.tearDown() } else { stop.performClick(nil) }
            await preparation.value
            XCTAssertTrue(preparation.isCancelled)
            XCTAssertNil(controller.exportPreparationTask)
            XCTAssertTrue(stop.isHidden)
            if !closePreview { XCTAssertEqual(status.stringValue, VideoExportStatusPresentation.cancelled) }
            XCTAssertEqual(try Data(contentsOf: target), prior)
        }

        let range = CMTimeRange(start: .zero, duration: CMTime(value: 2, timescale: 1))
        let plan = FFmpegAudioExportPlan.make(sourceURL: source, timeRange: range)
        for phase in ["immediate", "writing", "complete"] {
            controller.startAudioExport(plan: plan, executableURL: phase == "complete" ? real : slow,
                                        destination: target, replacementConfirmed: true)
            XCTAssertFalse(stop.isHidden)
            XCTAssertFalse(start.isEnabled)
            if phase == "writing" {
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                var hasStagedFile = false
                while !hasStagedFile && ContinuousClock.now < deadline {
                    let siblings = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    hasStagedFile = siblings.contains { $0.lastPathComponent.hasPrefix(".cutty-export-") &&
                        files.fileExists(atPath: $0.appendingPathComponent(target.lastPathComponent).path) }
                    if !hasStagedFile { try await Task.sleep(for: .milliseconds(10)) }
                }
                XCTAssertTrue(hasStagedFile)
                XCTAssertEqual(try Data(contentsOf: target), prior)
            }
            if phase != "complete" { stop.performClick(nil) }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !start.isEnabled && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(start.isEnabled)
            XCTAssertTrue(stop.isHidden)
            let remaining = try files.contentsOfDirectory(atPath: directory.path)
            XCTAssertFalse(remaining.contains { $0.hasPrefix(".cutty-export-") })
            if phase == "complete" {
                XCTAssertEqual(status.stringValue, VideoExportStatusPresentation.completed(destination: target))
                let audio = try AVAudioFile(forReading: target)
                XCTAssertEqual(Double(audio.length) / audio.processingFormat.sampleRate, 2, accuracy: 0.001)
            } else {
                XCTAssertEqual(status.stringValue, VideoExportStatusPresentation.cancelled)
                XCTAssertEqual(try Data(contentsOf: target), prior)
            }
        }
    }

    func testCanvasFitPreservesWholeFrameAndUpscalesOnlyWhenRequested() throws {
        let landscape = 16.0 / 9.0
        let portrait = CGSize(width: 960, height: 1280)
        let small = CGSize(width: 480, height: 640)
        let cases: [(CGSize, Double, VideoExportResolutionPreset, Bool, CGSize, CGSize?)] = [
            (small, landscape, .p720, false, CGSize(width: 1280, height: 720), CGSize(width: 480, height: 640)),
            (small, landscape, .p720, true, CGSize(width: 1280, height: 720), CGSize(width: 540, height: 720)),
            (portrait, landscape, .original, false, CGSize(width: 960, height: 540), CGSize(width: 404, height: 540)),
            (portrait, landscape, .p1080, false, CGSize(width: 1920, height: 1080), nil),
            (CGSize(width: 360, height: 640), landscape, .p1080, false, CGSize(width: 1920, height: 1080), CGSize(width: 360, height: 640)),
            (CGSize(width: 1920, height: 1080), 9.0 / 16.0, .original, false, CGSize(width: 606, height: 1080), nil)
        ]
        for (source, ratio, preset, upscale, canvas, content) in cases {
            let plan = try upscale
                ? VideoCanvasFitPlan.make(sourceSize: source, aspectRatio: ratio, preset: preset, allowUpscaling: true)
                : VideoCanvasFitPlan.make(sourceSize: source, aspectRatio: ratio, preset: preset)
            XCTAssertEqual(plan.outputDimensions.size, canvas)
            if let content { XCTAssertEqual(plan.contentDimensions.size, content) }
            if upscale {
                XCTAssertTrue(try XCTUnwrap(plan.ffmpegFilter).contains("scale=w=540:h=720:flags=lanczos"))
            } else if source == portrait && preset == .original {
                XCTAssertEqual(plan.ffmpegFilter, "scale=w=404:h=540:flags=lanczos,pad=w=960:h=540:x=(ow-iw)/2:y=(oh-ih)/2:color=black,setsar=1")
            }
        }
    }

    func testCanvasFitReplacesCropAndResolutionFiltersButKeepsTransformSpeedAndPaddingOrder() throws {
        let source = URL(fileURLWithPath: "/tmp/portrait.mov")
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: source, mediaKind: .video))
        let scope = VideoExportScope.full(sourceDuration: 2)
        let padding = try VideoExportDurationPadding.make(scope: scope, playbackRate: 2, targetDuration: 3, placement: .tail)
        let crop = VideoCropSelection(
            preset: .widescreenSixteenByNine,
            orientation: .horizontal,
            sourceRect: CGRect(x: 0, y: 370, width: 960, height: 540),
            canvasSize: CGSize(width: 960, height: 1_280)
        )
        let resolution = try VideoExportResolutionPlan.make(inputSize: crop.sourceRect.size, preset: .p720)
        let fit = try VideoCanvasFitPlan.make(sourceSize: CGSize(width: 960, height: 1_280), aspectRatio: 16.0 / 9.0, preset: .p1080)
        let arguments = plan.arguments(
            sourceURL: source,
            destinationURL: URL(fileURLWithPath: "/tmp/output.mov"),
            scope: scope,
            crop: crop,
            displayTransform: VideoDisplayTransform(quarterTurnsClockwise: 1, isMirrored: true),
            playbackRate: 2,
            sourceHasAudio: true,
            durationPadding: padding,
            outputResolution: resolution,
            canvasFit: fit
        )
        let filterIndex = try XCTUnwrap(arguments.firstIndex(of: "-vf"))
        let filter = arguments[filterIndex + 1]
        XCTAssertEqual(
            filter,
            "transpose=1,hflip,scale=w=810:h=1080:flags=lanczos,pad=w=1920:h=1080:x=(ow-iw)/2:y=(oh-ih)/2:color=black,setsar=1,\(paddedVideoSelection(from: "0.000000", to: "2.000000")),setpts=PTS/2,tpad=stop_duration=2.000000:stop_mode=add:color=black,trim=end=3.000000"
        )
        XCTAssertFalse(filter.contains("crop="))
        XCTAssertFalse(filter.contains("scale=w=720"))
    }

    func testTargetSizeBudgetUsesDecimalMBStrictLimitAndLowerBitrateRetry() throws {
        for duration in [Double.leastNonzeroMagnitude, 1e-12, 1e-9, 0.001, 0.1, 1] {
            for hasAudio in [true, false] {
                let plan = try VideoTargetSizeExportPlan.make(decimalMegabytes: 1, duration: duration, sourceHasAudio: hasAudio)
                XCTAssertLessThanOrEqual(plan.initialVideoBitrate * 2, Int(Int32.max))
                XCTAssertGreaterThanOrEqual(plan.initialVideoBitrate, VideoTargetSizeExportPlan.minimumVideoBitrate)
            }
        }
        let target = try VideoTargetSizeExportPlan.make(decimalMegabytes: 5, duration: 10, sourceHasAudio: true)
        XCTAssertEqual(target.targetBytes, 5_000_000)
        XCTAssertEqual(target.audioBitrate, 128_000)
        XCTAssertLessThan(target.safeTargetBytes, target.targetBytes)
        XCTAssertGreaterThanOrEqual(target.initialVideoBitrate, VideoTargetSizeExportPlan.minimumVideoBitrate)
        XCTAssertTrue(target.isWithinTarget(actualBytes: target.targetBytes - 1))
        XCTAssertFalse(target.isWithinTarget(actualBytes: target.targetBytes), "The target is strict, so equality must retry")
        let retry = try XCTUnwrap(target.retryVideoBitrate(current: target.initialVideoBitrate, actualBytes: target.targetBytes))
        XCTAssertLessThan(retry, target.initialVideoBitrate)
        XCTAssertEqual(VideoTargetSizeExportPlan.maximumAttempts, 3)
        XCTAssertTrue(target.targetDescription.contains("严格小于 5 MB"))

        XCTAssertThrowsError(try VideoTargetSizeExportPlan.make(decimalMegabytes: 0.01, duration: 60, sourceHasAudio: true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("目标大小过小"))
            XCTAssertTrue(error.localizedDescription.contains("请提高到至少"))
        }
    }

    func testTargetSizeTwoPassArgumentsCombineEveryVideoFilterAndKeepAudioInBudget() throws {
        let source = URL(fileURLWithPath: "/tmp/source.mov")
        let destination = URL(fileURLWithPath: "/tmp/output.mov")
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: source, mediaKind: .video))
        let scope = VideoExportScope.ab(secondsRange(1.25, duration: 3))
        let padding = try VideoExportDurationPadding.make(scope: scope, playbackRate: 2, targetDuration: 4, placement: .headFreeze)
        let crop = VideoCropSelection(
            preset: .free,
            sourceRect: CGRect(x: 120, y: 40, width: 800, height: 600),
            canvasSize: CGSize(width: 1_920, height: 1_080)
        )
        let resolution = try VideoExportResolutionPlan.make(
            inputSize: crop.sourceRect.size,
            preset: .custom,
            customWidth: 400,
            customHeight: 300
        )
        let passLog = URL(fileURLWithPath: "/tmp/passlog")

        let expectedFilter = "transpose=1,hflip,crop=w=800:h=600:x=120:y=40:exact=1,setsar=1,crop=w=400:h=300:x=200:y=150:exact=1,pad=w=400:h=300:x=(ow-iw)/2:y=(oh-ih)/2:color=black,setsar=1,\(paddedVideoSelection(from: "1.250000", to: "4.250000")),setpts=PTS/2,tpad=start_duration=2.500000:start_mode=clone,trim=end=4.000000"
        for pass in [1, 2] {
            let firstPass = pass == 1
            let output = firstPass ? URL(fileURLWithPath: "/dev/null") : destination
            let args = plan.arguments(sourceURL: source, destinationURL: output, scope: scope, crop: crop,
                                      displayTransform: .init(quarterTurnsClockwise: 1, isMirrored: true),
                                      playbackRate: 2, sourceHasAudio: true, durationPadding: padding, outputResolution: resolution,
                                      encoding: .targetSize(pass: pass, videoBitrate: 500_000, audioBitrate: 128_000, passLogURL: passLog))
            XCTAssertEqual(value(after: "-vf", in: args), expectedFilter)
            let audio = "atrim=start=1.250000:duration=3.000000,asetpts=PTS-1.250000/TB,aresample=first_pts=0,atempo=2,adelay=2500.000:all=1"
            XCTAssertEqual(value(after: "-af", in: args), firstPass ? nil : audio)
            XCTAssertEqual(value(after: "-pass", in: args), String(pass))
            XCTAssertEqual(value(after: "-b:v", in: args), "500000")
            XCTAssertEqual(value(after: "-c:a", in: args), firstPass ? nil : "aac")
            XCTAssertEqual(value(after: "-b:a", in: args), firstPass ? nil : "128000")
            XCTAssertEqual(args.contains("0:a?"), !firstPass)
            XCTAssertEqual(args.contains("-an"), firstPass)
            XCTAssertFalse(args.contains("-crf"))
            XCTAssertFalse(args.contains("-fs"))
            let suffix = firstPass ? ["-f", "null", "-y", "/dev/null"] : ["-n", destination.path]
            XCTAssertEqual(Array(args.suffix(suffix.count)), suffix)
        }
    }

    private var filenameStems: [String] {
        ["片段", "take.02 final", String(repeating: "采访🎬e\u{301}", count: 12)]
    }

    func testVideoExportSavePanelDefaultsToEachCurrentSourceParentDirectory() throws {
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: URL(fileURLWithPath: "/tmp/a.mov"), mediaKind: .video))
        let selected = CMTimeRange(start: .zero, duration: CMTime(value: 2, timescale: 1))
        for directory in ["/tmp/project-a/source", "/tmp/项目 B/第 2 场", "/tmp/project-a/source"] {
            for stem in filenameStems {
                let source = URL(fileURLWithPath: directory).appendingPathComponent(stem + ".mov")
                for (scope, part) in [(VideoExportScope.full(sourceDuration: 7), "整片"), (.ab(selected), "AB剪辑")] {
                    for (rate, suffix) in [(1.0, ""), (0.5, "-0.5x"), (2, "-2x")] {
                        let destination = plan.suggestedVideoOutputURL(for: source, scope: scope, playbackRate: rate)
                        XCTAssertEqual(destination.deletingLastPathComponent(), source.deletingLastPathComponent())
                        XCTAssertEqual(destination.lastPathComponent, "\(stem)-\(part)\(suffix).mov")
                        XCTAssertEqual(VideoExportStatusPresentation.completed(destination: destination),
                                       "已完成 · \(destination.lastPathComponent)")
                    }
                }
            }
        }
    }

    @MainActor
    func testTemporaryShuttleDoesNotChangeSelectedVideoExportSpeed() throws {
        let controller = preview(URL(fileURLWithPath: "/tmp/export-speed.mp4"), inspector: nil)

        try XCTUnwrap(button(titled: "2×", in: controller.view)).performClick(nil)
        XCTAssertEqual(controller.selectedExportPlaybackRate, 2)
        controller.handle(.shuttle(.forward))
        controller.handle(.shuttle(.forward))
        XCTAssertEqual(controller.selectedExportPlaybackRate, 2, "Transient J/K/L shuttle speed must not become the export speed")
    }

    func testFFmpegTrimPlanUsesAValidOutputExtensionAndExplicitVideoQuality() throws {
        let video = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: URL(fileURLWithPath: "/tmp/original.avi"), mediaKind: .video))
        XCTAssertEqual(video.fileExtension, "mp4")
        XCTAssertTrue(video.savePanelMessage.contains("CRF 18"))
        let arguments = video.arguments(
            sourceURL: URL(fileURLWithPath: "/tmp/input video.avi"),
            destinationURL: URL(fileURLWithPath: "/tmp/output.mp4"),
            timeRange: secondsRange(2.25, duration: 4.5)
        )
        XCTAssertEqual(Array(arguments.suffix(2)), ["-n", "/tmp/output.mp4"])
        XCTAssertTrue(arguments.contains("libx264"))
        XCTAssertTrue(arguments.contains("-ss"))
        XCTAssertTrue(arguments.contains("2.250000"))
        XCTAssertTrue(arguments.contains("-t"))
        XCTAssertTrue(arguments.contains("4.500000"))
        XCTAssertFalse(arguments.contains("-vf"), "No crop must preserve the existing unfiltered export path")
        XCTAssertFalse(arguments.contains("-noautorotate"))
    }

    func testVideoCropPresetsUseCenteredMaximumEvenSourceRasters() throws {
        let wide = CGSize(width: 1920, height: 1080)
        let tall = CGSize(width: 1080, height: 1920)
        let cases: [(CGSize, CGFloat, CGRect)] = [
            (wide, 1, CGRect(x: 420, y: 0, width: 1080, height: 1080)),
            (wide, 4 / 3, CGRect(x: 240, y: 0, width: 1440, height: 1080)),
            (wide, 3 / 4, CGRect(x: 554, y: 0, width: 810, height: 1080)),
            (wide, 16 / 9, CGRect(origin: .zero, size: wide)),
            (wide, 2.39, CGRect(x: 0, y: 138, width: 1920, height: 804)),
            (tall, 16 / 9, CGRect(x: 0, y: 656, width: 1080, height: 608))
        ]
        for (size, ratio, rect) in cases {
            XCTAssertEqual(try XCTUnwrap(VideoCropMath.maximumCrop(in: size, aspectRatio: ratio)), rect)
        }
    }

    func testCropOrientationTitlesReorientationAndRestorePreserveTheFixedRatio() throws {
        XCTAssertEqual(VideoCropPreset.standardFourByThree.title(for: .horizontal), "4:3")
        XCTAssertEqual(VideoCropPreset.standardFourByThree.title(for: .vertical), "3:4")
        XCTAssertEqual(VideoCropPreset.widescreenSixteenByNine.title(for: .horizontal), "16:9")
        XCTAssertEqual(VideoCropPreset.widescreenSixteenByNine.title(for: .vertical), "9:16")
        XCTAssertEqual(VideoCropPreset.cinema239.title(for: .horizontal), "2.39:1")
        XCTAssertEqual(VideoCropPreset.cinema239.title(for: .vertical), "1:2.39")

        let source = CGSize(width: 1_920, height: 1_080)
        let horizontalRect = try XCTUnwrap(VideoCropMath.maximumCrop(in: source, aspectRatio: 4.0 / 3.0))
        let pannedRect = try XCTUnwrap(VideoCropMath.moved(horizontalRect, by: CGPoint(x: 120, y: 0), in: source))
        let horizontal = VideoCropSelection(
            preset: .standardFourByThree,
            orientation: .horizontal,
            sourceRect: pannedRect,
            canvasSize: source
        )

        let vertical = try XCTUnwrap(horizontal.reoriented(to: .vertical, in: source))
        XCTAssertEqual(vertical.preset, .standardFourByThree)
        XCTAssertEqual(vertical.orientation, .vertical)
        XCTAssertEqual(try XCTUnwrap(vertical.aspectRatio), 3.0 / 4.0, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(VideoCropMath.displayRatio(for: vertical.sourceRect)), 3.0 / 4.0, accuracy: 0.000_001)

        let reopened = try XCTUnwrap(vertical.restored(in: source))
        XCTAssertEqual(reopened.preset, .standardFourByThree)
        XCTAssertEqual(reopened.orientation, .vertical)
        XCTAssertEqual(try XCTUnwrap(reopened.aspectRatio), 3.0 / 4.0, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(VideoCropMath.displayRatio(for: reopened.sourceRect)), 3.0 / 4.0, accuracy: 0.000_001)
    }

    func testFreeCropClampsAndAlignsAllYUV420CoordinatesToEvenPixels() throws {
        let source = CGSize(width: 1_920, height: 1_080)
        let aligned = try XCTUnwrap(VideoCropMath.aligned(CGRect(x: 3, y: 5, width: 1_079, height: 803), in: source))
        XCTAssertEqual(aligned, CGRect(x: 2, y: 4, width: 1_078, height: 802))

        let moved = try XCTUnwrap(VideoCropMath.moved(aligned, by: CGPoint(x: 2_000, y: 2_000), in: source))
        XCTAssertEqual(moved, CGRect(x: 842, y: 278, width: 1_078, height: 802))

        let resized = try XCTUnwrap(VideoCropMath.resized(moved, handle: .topLeft, by: CGPoint(x: -2_000, y: -2_000), in: source))
        XCTAssertEqual(resized.minX, 0)
        XCTAssertEqual(resized.minY, 0)
        XCTAssertEqual(Int(resized.width) % 2, 0)
        XCTAssertEqual(Int(resized.height) % 2, 0)
        XCTAssertEqual(Int(resized.minX) % 2, 0)
        XCTAssertEqual(Int(resized.minY) % 2, 0)
        XCTAssertLessThanOrEqual(resized.maxX, source.width)
        XCTAssertLessThanOrEqual(resized.maxY, source.height)
    }

    func testFixedCropPresetRemainsLockedAfterPanAndResizeKeepsThePreset() throws {
        let source = CGSize(width: 1_920, height: 1_080)
        let cinema = try XCTUnwrap(VideoCropMath.maximumCrop(in: source, aspectRatio: 2.39))
        let panned = try XCTUnwrap(VideoCropMath.moved(cinema, by: CGPoint(x: 120, y: -40), in: source))

        XCTAssertTrue(VideoCropEditorInteraction.allowsResize(for: .original))
        XCTAssertTrue(VideoCropEditorInteraction.allowsResize(for: .cinema239))
        XCTAssertEqual(VideoCropEditorInteraction.pan.resultingPreset(from: .cinema239), .cinema239)
        XCTAssertEqual(VideoCropEditorInteraction.resize.resultingPreset(from: .cinema239), .cinema239)
        XCTAssertEqual(
            try XCTUnwrap(VideoCropMath.displayRatio(for: panned)),
            try XCTUnwrap(VideoCropMath.displayRatio(for: cinema)),
            accuracy: 0.000_001
        )

        XCTAssertTrue(VideoCropEditorInteraction.allowsResize(for: .free))
        XCTAssertEqual(VideoCropEditorInteraction.resize.resultingPreset(from: .free), .free)
        let freeResized = try XCTUnwrap(VideoCropMath.resized(panned, handle: .bottomRight, by: CGPoint(x: -120, y: -100), in: source))
        XCTAssertNotEqual(
            try XCTUnwrap(VideoCropMath.displayRatio(for: freeResized)),
            try XCTUnwrap(VideoCropMath.displayRatio(for: cinema))
        )
    }

    func testFixedCropCornerResizeKeepsAnchorsRatiosBoundsAndEvenPixels() throws {
        let shrinkDeltas: [(CropResizeHandle, CGPoint)] = [
            (.topLeft, CGPoint(x: 180, y: 120)),
            (.topRight, CGPoint(x: -180, y: 120)),
            (.bottomLeft, CGPoint(x: 180, y: -120)),
            (.bottomRight, CGPoint(x: -180, y: -120))
        ]

        func oppositeCorner(of rect: CGRect, for handle: CropResizeHandle) -> CGPoint {
            switch handle {
            case .topLeft: return CGPoint(x: rect.maxX, y: rect.maxY)
            case .topRight: return CGPoint(x: rect.minX, y: rect.maxY)
            case .bottomLeft: return CGPoint(x: rect.maxX, y: rect.minY)
            case .bottomRight: return CGPoint(x: rect.minX, y: rect.minY)
            }
        }

        func assertFixedRect(_ rect: CGRect, in source: CGSize, expectedRatio: CGFloat, file: StaticString = #filePath, line: UInt = #line) throws {
            XCTAssertEqual(Int(rect.minX) % 2, 0, file: file, line: line)
            XCTAssertEqual(Int(rect.minY) % 2, 0, file: file, line: line)
            XCTAssertEqual(Int(rect.width) % 2, 0, file: file, line: line)
            XCTAssertEqual(Int(rect.height) % 2, 0, file: file, line: line)
            XCTAssertGreaterThanOrEqual(rect.minX, 0, file: file, line: line)
            XCTAssertGreaterThanOrEqual(rect.minY, 0, file: file, line: line)
            XCTAssertLessThanOrEqual(rect.maxX, source.width, file: file, line: line)
            XCTAssertLessThanOrEqual(rect.maxY, source.height, file: file, line: line)
            let ratio = try XCTUnwrap(VideoCropMath.displayRatio(for: rect), file: file, line: line)
            XCTAssertEqual(ratio, expectedRatio, accuracy: 2 / rect.height, file: file, line: line)
        }

        let sources = [CGSize(width: 1_920, height: 1_080), CGSize(width: 721, height: 1281), CGSize(width: 641, height: 641)]
        for source in sources {
            for preset in VideoCropPreset.allCases {
                for orientation in VideoCropOrientation.allCases {
                    guard let ratio = preset.aspectRatio(for: orientation) else { continue }
                    let initial = try XCTUnwrap(VideoCropMath.maximumCrop(in: source, aspectRatio: ratio))
                    for (handle, shrinkDelta) in shrinkDeltas {
                        let anchoredBeforeShrink = oppositeCorner(of: initial, for: handle)
                        let shrunken = try XCTUnwrap(VideoCropMath.resizedFixed(initial, handle: handle, by: shrinkDelta, aspectRatio: ratio, in: source))
                        XCTAssertEqual(oppositeCorner(of: shrunken, for: handle), anchoredBeforeShrink)
                        try assertFixedRect(shrunken, in: source, expectedRatio: ratio)

                        let anchoredBeforeGrow = oppositeCorner(of: shrunken, for: handle)
                        let grown = try XCTUnwrap(VideoCropMath.resizedFixed(shrunken, handle: handle, by: CGPoint(x: -shrinkDelta.x * 5, y: -shrinkDelta.y * 5), aspectRatio: ratio, in: source))
                        XCTAssertEqual(oppositeCorner(of: grown, for: handle), anchoredBeforeGrow)
                        try assertFixedRect(grown, in: source, expectedRatio: ratio)

                        let minimum = try XCTUnwrap(VideoCropMath.resizedFixed(shrunken, handle: handle, by: CGPoint(x: shrinkDelta.x * 100, y: shrinkDelta.y * 100), aspectRatio: ratio, in: source))
                        XCTAssertGreaterThanOrEqual(minimum.width, VideoCropMath.minimumDimension)
                        XCTAssertGreaterThanOrEqual(minimum.height, VideoCropMath.minimumDimension)
                        try assertFixedRect(minimum, in: source, expectedRatio: ratio)
                    }
                }
            }
        }
    }

    func testFreeCornerResizeRemainsIndependentAndInteriorPanKeepsThePreset() throws {
        let source = CGSize(width: 1_920, height: 1_080)
        let original = CGRect(x: 240, y: 180, width: 800, height: 600)
        let resized = try XCTUnwrap(VideoCropMath.resized(original, handle: .topLeft, by: CGPoint(x: 120, y: 40), in: source))
        XCTAssertEqual(resized, CGRect(x: 360, y: 220, width: 680, height: 560))
        XCTAssertEqual(resized.maxX, original.maxX)
        XCTAssertEqual(resized.maxY, original.maxY)
        XCTAssertNotEqual(resized.width / resized.height, original.width / original.height)

        let panned = try XCTUnwrap(VideoCropMath.moved(resized, by: CGPoint(x: 160, y: -80), in: source))
        XCTAssertEqual(panned, CGRect(x: 520, y: 140, width: 680, height: 560))
        XCTAssertEqual(VideoCropEditorInteraction.pan.resultingPreset(from: .free), .free)
    }

    @MainActor
    func testCropEditorExposesFourVisibleHitTestableHandlesForDefaultFixedAndFreeFrames() throws {
        let source = CGSize(width: 1_920, height: 1_080)
        let defaultEditor = CropEditorSheetController(sourceSize: source, previewImage: nil, initialSelection: nil) { _ in }
        let defaultView = try XCTUnwrap(firstDescendant(of: CropEditorView.self, in: defaultEditor.view))
        let fixedRect = try XCTUnwrap(VideoCropMath.maximumCrop(in: source, aspectRatio: 16.0 / 9.0))
        let freeRect = CGRect(x: 240, y: 180, width: 960, height: 600)
        let selections = [
            defaultView.selection,
            VideoCropSelection(preset: .widescreenSixteenByNine, orientation: .horizontal, sourceRect: fixedRect, canvasSize: source),
            VideoCropSelection(preset: .free, sourceRect: freeRect, canvasSize: source)
        ]

        for selection in selections {
            defaultView.selection = try XCTUnwrap(selection)
            defaultView.layoutSubtreeIfNeeded()
            let handles = defaultView.cropHandleGeometries
            XCTAssertEqual(handles.map(\.handle), CropResizeHandle.allCases)
            for geometry in handles {
                XCTAssertFalse(geometry.drawingRect.isEmpty)
                XCTAssertTrue(defaultView.bounds.contains(geometry.drawingRect))
                XCTAssertEqual(defaultView.resizeHandle(at: geometry.center), geometry.handle)
            }
        }
    }

    @MainActor
    func testEdgeDragPreservesFourHitTargetsAndRoutesResizeOrPanOnBothCanvases() throws {
        let source = CGSize(width: 400, height: 300)
        let rotated = VideoDisplayTransform(quarterTurnsClockwise: 1).outputSize(for: source)
        XCTAssertEqual(rotated, CGSize(width: 300, height: 400))
        for size in [source, rotated] {
            let editor = CropEditorView(frame: CGRect(origin: .zero, size: size))
            editor.sourceSize = size
            editor.displayedRectOverride = editor.bounds
            editor.drawsPreviewImage = false
            editor.selection = VideoCropSelection(preset: .free, sourceRect: editor.bounds, canvasSize: size)
            XCTAssertEqual(editor.cropHandleGeometries.map(\.handle), CropResizeHandle.allCases)
            for handle in editor.cropHandleGeometries {
                let rect = handle.hitRect
                let point = CGPoint(x: rect.midX, y: rect.midY)
                XCTAssertEqual(rect.intersection(editor.bounds), rect)
                XCTAssertEqual(rect.size, CGSize(width: 26, height: 26))
                XCTAssertEqual(editor.resizeHandle(at: handle.center), handle.handle)
                XCTAssertEqual(editor.resizeHandle(at: point), handle.handle)
                XCTAssertTrue(editor.hitTest(point) === editor)
            }
            func drag(_ rect: CGRect, preset: VideoCropPreset = .free, handle: CropResizeHandle?,
                      by delta: CGPoint, expected: CGRect) throws {
                editor.selection = VideoCropSelection(preset: preset, sourceRect: rect, canvasSize: size)
                var observed: (CGRect, VideoCropEditorInteraction)?
                editor.selectionChanged = { observed = ($0, $1) }
                var start = CGPoint(x: 160, y: 160)
                if let handle {
                    let hit = try XCTUnwrap(editor.cropHandleGeometries.first { $0.handle == handle }).hitRect
                    start = CGPoint(x: hit.midX, y: hit.midY)
                    XCTAssertEqual(editor.resizeHandle(at: start), handle)
                }
                let end = CGPoint(x: start.x + delta.x, y: start.y + delta.y)
                editor.mouseDown(with: try mouse(.leftMouseDown, at: start))
                editor.mouseDragged(with: try mouse(.leftMouseDragged, at: end))
                editor.mouseUp(with: try mouse(.leftMouseUp, at: start))
                XCTAssertEqual(observed?.1, handle == nil ? .pan : .resize)
                XCTAssertEqual(observed?.0, expected)
            }
            if size == source {
                try drag(CGRect(x: 0, y: 0, width: 200, height: 150), handle: .topLeft,
                         by: CGPoint(x: 30, y: -30), expected: CGRect(x: 30, y: 30, width: 170, height: 120))
                try drag(CGRect(x: 200, y: 0, width: 200, height: 150), handle: .topRight,
                         by: CGPoint(x: -30, y: -30), expected: CGRect(x: 200, y: 30, width: 170, height: 120))
                try drag(CGRect(x: 0, y: 0, width: 200, height: 200), preset: .square, handle: .topLeft,
                         by: CGPoint(x: 1000, y: -1000), expected: CGRect(x: 168, y: 168, width: 32, height: 32))
                try drag(CGRect(x: 80, y: 80, width: 160, height: 120), handle: nil,
                         by: CGPoint(x: 1000, y: -1000), expected: CGRect(x: 240, y: 180, width: 160, height: 120))
            } else {
                try drag(CGRect(x: 140, y: 0, width: 160, height: 200), handle: .topRight,
                         by: CGPoint(x: -20, y: -20), expected: CGRect(x: 140, y: 20, width: 140, height: 180))
            }
        }
    }

    func testVideoCropFilterIsAppliedOnlyToVideoExportWithoutScaling() throws {
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: URL(fileURLWithPath: "/tmp/original.mp4"), mediaKind: .video))
        let crop = VideoCropSelection(
            preset: .cinema239,
            orientation: .horizontal,
            sourceRect: CGRect(x: 120, y: 200, width: 800, height: 600),
            canvasSize: CGSize(width: 1_080, height: 1_920)
        )
        let transform = VideoDisplayTransform(quarterTurnsClockwise: 1, isMirrored: true)
        let arguments = plan.arguments(
            sourceURL: URL(fileURLWithPath: "/tmp/original.mp4"),
            destinationURL: URL(fileURLWithPath: "/tmp/export.mp4"),
            timeRange: secondsRange(0, duration: 5),
            crop: crop,
            displayTransform: transform
        )
        let filterIndex = try XCTUnwrap(arguments.firstIndex(of: "-vf"))
        XCTAssertEqual(arguments[filterIndex + 1], "transpose=1,hflip,crop=w=800:h=600:x=120:y=200:exact=1,setsar=1")
        XCTAssertFalse(arguments.contains("-noautorotate"))
        let metadataIndex = try XCTUnwrap(arguments.firstIndex(of: "-metadata:s:v:0"))
        XCTAssertEqual(arguments[metadataIndex + 1], "rotate=0")
        XCTAssertFalse(arguments.contains { $0.contains("scale=") })
        XCTAssertTrue(arguments.contains("libx264"))
    }

    func testVideoDisplayTransformMapsQuarterTurnsAndMirrorBeforeCrop() {
        let source = CGSize(width: 1_920, height: 1_080)
        let rect = CGRect(x: 100, y: 200, width: 400, height: 600)

        let cases: [(Int, Bool, [String], CGRect)] = [
            (0, false, [], rect),
            (1, false, ["transpose=1"], CGRect(x: 280, y: 100, width: 600, height: 400)),
            (2, false, ["hflip", "vflip"], CGRect(x: 1420, y: 280, width: 400, height: 600)),
            (-1, false, ["transpose=2"], CGRect(x: 200, y: 1420, width: 600, height: 400)),
            (1, true, ["transpose=1", "hflip"], CGRect(x: 200, y: 100, width: 600, height: 400))
        ]
        for (turns, mirror, filters, transformed) in cases {
            let transform = VideoDisplayTransform(quarterTurnsClockwise: turns, isMirrored: mirror)
            XCTAssertEqual(transform.isIdentity, turns == 0 && !mirror)
            XCTAssertEqual(transform.outputSize(for: source), turns.isMultiple(of: 2) ? source : CGSize(width: 1080, height: 1920))
            XCTAssertEqual(transform.ffmpegFilterComponents, filters)
            XCTAssertEqual(transform.transformedRect(rect, in: source), transformed)
        }
    }

    func testExportCompletionPresentationRetainsFullFilenameAndUsesGreenOnlyForSuccess() {
        let filename = "很长的音频导出完成文件名-采访最终版-AB剪辑.wav"
        let completed = VideoExportStatusPresentation.completed(destination: URL(fileURLWithPath: "/tmp/\(filename)"))
        XCTAssertEqual(completed, "已完成 · \(filename)")
        XCTAssertEqual(VideoExportStatusPresentation.cancelled, "已取消导出")
        XCTAssertFalse(VideoExportStatusPresentation.cancelled.contains("已完成"))
        XCTAssertTrue(VideoExportStatusPresentation.statusTextColor(isSuccessfulCompletion: true).isEqual(NSColor.systemGreen))
        XCTAssertTrue(VideoExportStatusPresentation.statusTextColor(isSuccessfulCompletion: false).isEqual(NSColor.secondaryLabelColor))
        XCTAssertEqual(
            VideoExportStatusPresentation.statusFont(isSuccessfulCompletion: true).pointSize,
            VideoExportStatusPresentation.statusFont(isSuccessfulCompletion: false).pointSize
        )
    }

    @MainActor
    func testExportStatusLabelWrapsCompletionTextInsteadOfTruncatingIt() throws {
        let controller = preview(URL(fileURLWithPath: "/tmp/example.mp4"))

        let status = try requiredView("preview-export-status", in: controller, as: NSTextField.self)
        XCTAssertFalse(status.usesSingleLineMode)
        XCTAssertEqual(status.maximumNumberOfLines, 0)
        XCTAssertEqual(status.lineBreakMode, .byCharWrapping)
        XCTAssertEqual(status.preferredMaxLayoutWidth, 96)
        XCTAssertEqual(status.font?.pointSize, VideoExportStatusPresentation.statusFontSize)
        let cell = try XCTUnwrap(status.cell)
        let column = NSRect(x: 0, y: 0, width: status.preferredMaxLayoutWidth, height: 10_000)
        status.stringValue = "短"
        let singleLine = cell.cellSize(forBounds: column).height
        for length in [6, 12, 24] {
            let filename = String(repeating: "采访🎬e\u{301}", count: length) + ".mov"
            status.stringValue = VideoExportStatusPresentation.completed(destination: URL(fileURLWithPath: "/tmp/" + filename))
            XCTAssertEqual(status.stringValue, "已完成 · " + filename)
            XCTAssertGreaterThan(cell.cellSize(forBounds: column).height, singleLine)
        }
    }

    func testFFmpegProgressParserBuffersPartialLinesAndNeverReportsCompletionEarly() {
        var parser = FFmpegProgressParser()
        XCTAssertEqual(parser.consume(Data("out_time_us=500".utf8), totalSeconds: 1), [])
        XCTAssertEqual(parser.consume(Data("000\nprogress=continue\nout_time_us=2000000\n".utf8), totalSeconds: 1), [0.5, 0.999])
        XCTAssertEqual(parser.consume(Data("out_time_us=N/A\n".utf8), totalSeconds: 1), [])
    }

    func testFFmpegAvailabilityResolvesAnExecutablePathWithoutAVersionProbe() async throws {
        let files = FileManager.default
        let folder = try testDirectory()
        let marker = folder.appendingPathComponent("unexpected-launch")
        let script = "#!/bin/sh\nprintf '%s\\n' \"$@\" >> '\(marker.path)'\n"
        let candidates = ["A", "B", "C"].map { folder.appendingPathComponent($0) }
        for url in candidates { try script.write(to: url, atomically: false, encoding: .utf8) }
        for mask in 0..<8 {
            for (i, url) in candidates.enumerated() {
                try files.setAttributes([.posixPermissions: mask & (1 << i) == 0 ? 0o600 : 0o700], ofItemAtPath: url.path)
            }
            for first in candidates.indices {
                for second in candidates.indices where second != first {
                    let last = 3 - first - second
                    let order = [first, second, last]
                    let expected = order.first { mask & (1 << $0) != 0 }.map { candidates[$0] }
                    let found = await FFmpegAvailability.locateExecutable(candidates: order.map { candidates[$0] },
                        isExecutable: { FileManager.default.isExecutableFile(atPath: $0.path) })
                    XCTAssertEqual(found, expected)
                    XCTAssertFalse(files.fileExists(atPath: marker.path))
                }
            }
        }
    }

    @MainActor
    func testVideoExportProgressAndCropEditorControlsArePresent() throws {
        let controller = preview(URL(fileURLWithPath: "/tmp/example.mp4"))

        let progress = try XCTUnwrap(firstDescendant(of: NSProgressIndicator.self, in: controller.view))
        XCTAssertFalse(progress.isIndeterminate)
        XCTAssertEqual(progress.minValue, 0)
        XCTAssertEqual(progress.maxValue, 100)
        XCTAssertTrue(progress.isHidden)
        XCTAssertNotNil(button(titled: "取消导出", in: controller.view))

        let editor = CropEditorSheetController(sourceSize: CGSize(width: 1_920, height: 1_080), previewImage: nil, initialSelection: nil) { _ in }
        _ = editor.view
        for title in ["原始画幅", "1:1", "4:3", "16:9", "2.39:1", "自由框选", "继续导出…"] {
            XCTAssertNotNil(button(titled: title, in: editor.view), "Missing crop editor control: \(title)")
        }
        let orientation = try XCTUnwrap(firstDescendant(of: NSSegmentedControl.self, in: editor.view))
        XCTAssertEqual(orientation.label(forSegment: 0), "横向")
        XCTAssertEqual(orientation.label(forSegment: 1), "纵向")
        XCTAssertEqual(orientation.segmentCount, 2)
    }

    func testFFmpegTrimPlanSupportsM4AMP3AndWAVAudio() throws {
        let fixtures: [(String, String, String)] = [("m4a", "aac", "256k"), ("mp3", "libmp3lame", "2"), ("wav", "pcm_s16le", "pcm_s16le")]
        for (extensionName, codec, expectedArgument) in fixtures {
            let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: URL(fileURLWithPath: "/tmp/audio.\(extensionName)"), mediaKind: .audio))
            XCTAssertEqual(plan.fileExtension, extensionName)
            XCTAssertTrue(plan.savePanelMessage.contains("精确 A/B 音频裁切"))
            let arguments = plan.arguments(sourceURL: URL(fileURLWithPath: "/tmp/input.\(extensionName)"), destinationURL: URL(fileURLWithPath: "/tmp/output.\(extensionName)"), timeRange: secondsRange(0, duration: 1))
            XCTAssertTrue(arguments.contains(codec))
            XCTAssertTrue(arguments.contains(expectedArgument))
            XCTAssertTrue(arguments.contains("-vn"))
        }
        XCTAssertEqual(FFmpegTrimExportPlan.make(sourceURL: URL(fileURLWithPath: "/tmp/audio.flac"), mediaKind: .audio)?.fileExtension, "m4a")
        XCTAssertTrue(ABTrimExportError.ffmpegUnavailable.localizedDescription.contains("安装 FFmpeg.command"))
    }

    func testAudioExportFormatsHaveLabelsExtensionsAndWAVDefault() {
        XCTAssertEqual(AudioExportFormat.default, .wav)
        XCTAssertEqual(AudioExportFormat.allCases, [.wav, .mp3, .aac])
        XCTAssertEqual(AudioExportFormat.allCases.map(\.label), ["WAV（PCM）", "MP3", "AAC（M4A）"])
        XCTAssertEqual(AudioExportFormat.allCases.map(\.fileExtension), ["wav", "mp3", "m4a"])
    }

    func testAudioExportCodecsContainersAndRanges() {
        let selection = CMTimeRange(start: CMTime(value: 9, timescale: 4), duration: CMTime(value: 9, timescale: 2))
        for filename in ["input movie.mp4", "interview.mov", "interview.mp3"] {
            let source = URL(fileURLWithPath: "/tmp/" + filename)
            XCTAssertEqual(FFmpegAudioExportPlan.make(sourceURL: source, timeRange: nil).format, .wav)
            for (format, ext, codec) in [(AudioExportFormat.wav, "wav", ["-c:a", "pcm_s16le"]),
                                          (.mp3, "mp3", ["-c:a", "libmp3lame", "-q:a", "2"]),
                                          (.aac, "m4a", ["-c:a", "aac", "-b:a", "256k", "-movflags", "+faststart"])] {
                for range: CMTimeRange? in [nil, selection] {
                    let plan = FFmpegAudioExportPlan.make(sourceURL: source, timeRange: range, format: format)
                    let name = "\(source.deletingPathExtension().lastPathComponent)-\(range == nil ? "" : "AB")音频.\(ext)"
                    let destination = source.deletingLastPathComponent().appendingPathComponent(name)
                    let args = plan.arguments(sourceURL: source, destinationURL: destination)
                    XCTAssertEqual(plan.fileExtension, ext)
                    XCTAssertEqual(plan.isABExport, range != nil)
                    XCTAssertEqual(plan.suggestedFilename(for: source), name)
                    if range != nil { XCTAssertTrue(plan.savePanelMessage.contains("A/B 范围")) }
                    if format == .wav { XCTAssertTrue(plan.savePanelMessage.contains("PCM WAV")) }
                    XCTAssertEqual(values(after: "-ss", in: args), range == nil ? [] : ["2.250000"])
                    XCTAssertEqual(values(after: "-t", in: args), range == nil ? [] : ["4.500000"])
                    XCTAssertEqual(value(after: "-map", in: args), "0:a:0?")
                    XCTAssertTrue(args.contains("-vn"))
                    XCTAssertFalse(args.contains("copy"))
                    XCTAssertEqual(Array(args.drop { $0 != "-c:a" }.prefix(codec.count)), codec)
                    XCTAssertEqual(Array(args.suffix(2)), ["-n", destination.path])
                }
            }
        }
        XCTAssertTrue(ABTrimExportError.noAudioTrack.localizedDescription.contains("音频轨道"))
        XCTAssertTrue(ABTrimExportError.audioExportFailed("encoder failed").localizedDescription.contains("音频导出失败"))
    }

    func testFFmpegAndFFprobeLocatorsPrioritizeCurrentThenLegacyUserManagedDirectoriesBeforeStandardAndPATHWithoutDuplicates() {
        let home = "/Users/example"
        let managedDirectory = "\(home)/Library/Application Support/AI Video Cutty/bin"
        let legacyManagedDirectory = "\(home)/Library/Application Support/Finder Media Preview/bin"
        let environment = [
            "HOME": home,
            "PATH": "/custom/bin:\(legacyManagedDirectory):\(managedDirectory):/opt/homebrew/bin:/custom/bin"
        ]

        for (name, candidates) in [("ffmpeg", FFmpegLocator.candidateURLs(environment: environment)),
                                   ("ffprobe", FFprobe.candidateURLs(environment: environment))] {
            let paths = candidates.map(\.path)
            XCTAssertEqual(Array(paths.prefix(2)), ["\(managedDirectory)/\(name)", "\(legacyManagedDirectory)/\(name)"])
            XCTAssertTrue(paths.contains("/custom/bin/\(name)"))
            XCTAssertTrue(paths.contains("/opt/homebrew/bin/\(name)"))
            XCTAssertEqual(Set(paths).count, paths.count)
        }
    }

    func testABLoopRestartTargetNormalizesReversedAndFallsBackForInvalidRanges() {
        XCTAssertEqual(ABLoopMath.restartTarget(time: 8, a: 8, b: 2, duration: 10), 2)
        XCTAssertNil(ABLoopMath.restartTarget(time: 7.9, a: 8, b: 2, duration: 10))
        XCTAssertEqual(ABLoopMath.restartTarget(time: 10, a: 2, b: 2, duration: 10), 0)
        XCTAssertEqual(ABLoopMath.restartTarget(time: 10, a: nil, b: 4, duration: 10), 0)
        XCTAssertEqual(ABLoopMath.restartTarget(time: 4, a: nil, b: 4, duration: 10), 0)
        XCTAssertEqual(ABLoopMath.restartTarget(time: 10, a: 4, b: nil, duration: 10), 4)
        XCTAssertNil(ABLoopMath.restartTarget(time: 3.9, a: nil, b: 4, duration: 10))
        XCTAssertEqual(ABLoopMath.endTarget(a: 8, b: 2, duration: 10), 2)
    }

    func testABLoopExactSeekPausesThenSeeksOnceAndResumesOnlyAfterSuccessfulCompletion() {
        var coordinator = ABLoopExactSeekCoordinator()
        let target = try? XCTUnwrap(ABLoopMath.restartTarget(time: 8, a: 8, b: 2, duration: 10))
        let command = coordinator.begin(targetSeconds: target ?? -1, resumeRate: 1.25)

        let request: ABLoopExactSeekRequest
        guard case let .pauseAndSeek(value)? = command else {
            return XCTFail("A loop crossing must pause before starting its exact seek")
        }
        request = value
        XCTAssertEqual(request.targetSeconds, 2)
        XCTAssertEqual(request.targetTime.timescale, 600)
        XCTAssertEqual(CMTimeCompare(request.targetTime, CMTime(seconds: 2, preferredTimescale: 600)), 0)
        XCTAssertEqual(CMTimeCompare(request.tolerance, .zero), 0)
        XCTAssertTrue(coordinator.isSeeking)
        XCTAssertNil(coordinator.begin(targetSeconds: 2, resumeRate: 1.25), "Periodic observer reentrance must not start another seek")
        XCTAssertNil(coordinator.finish(request, completed: false), "A failed seek must not resume playback")
        XCTAssertFalse(coordinator.isSeeking)

        guard case let .pauseAndSeek(successfulRequest)? = coordinator.begin(targetSeconds: 2, resumeRate: 1.25) else {
            return XCTFail("A new loop should be accepted after the previous completion")
        }
        XCTAssertEqual(coordinator.finish(successfulRequest, completed: true), .resume(1.25))
        XCTAssertNil(coordinator.finish(successfulRequest, completed: true), "A completion can resume playback only once")
    }

    func testCancellingABLoopSeekOnlyReportsAnActualPendingRequest() {
        var coordinator = ABLoopExactSeekCoordinator()
        XCTAssertFalse(coordinator.cancel())

        guard case let .pauseAndSeek(request)? = coordinator.begin(targetSeconds: 2, resumeRate: 1) else {
            return XCTFail("A valid loop target must create a pending seek")
        }
        XCTAssertTrue(coordinator.cancel())
        XCTAssertFalse(coordinator.isSeeking)
        XCTAssertNil(coordinator.finish(request, completed: true), "A callback from a cancelled seek must not restart playback")
        XCTAssertFalse(coordinator.cancel())
    }

    func testManualAndInstallerPreferPackagedResourceOverWorkingDirectory() {
        let bundle = URL(fileURLWithPath: "/Applications/AI Video Cutty.app", isDirectory: true)
        let working = URL(fileURLWithPath: "/project", isDirectory: true)
        typealias Lookup = (URL, URL, (URL) -> Bool) -> URL?
        let resources: [(URL, URL, Lookup)] = [
            (bundle.deletingLastPathComponent().appendingPathComponent("使用说明.pdf"),
             working.appendingPathComponent("Docs/使用说明.md"), UsageManualLocator.manualURL),
            (bundle.appendingPathComponent("Contents/Resources/安装 FFmpeg.command"),
             working.appendingPathComponent("Scripts/安装 FFmpeg.command"), FFmpegInstallScriptLocator.scriptURL)
        ]
        for (packaged, local, lookup) in resources {
            for existing in [[], [local], [packaged], [local, packaged]] {
                XCTAssertEqual(lookup(bundle, working, existing.contains), [packaged, local].first(where: existing.contains))
            }
        }
    }

    @MainActor
    func testFilenameDisplayIsTopRightTwoLineAndProvidesFullNameTooltip() throws {
        for stem in filenameStems {
            let filename = stem + ".mp4"
            let controller = PreviewController(url: URL(fileURLWithPath: "/tmp/" + filename), mediaKind: .video, metadataInspector: nil)
            defer { controller.tearDown() }
            controller.loadViewIfNeeded()
            let label = try XCTUnwrap(firstDescendant(of: NSTextField.self, in: controller.view) { $0.stringValue == filename })
            for width in [960, 1306, 1920] {
                controller.view.frame.size = CGSize(width: width, height: 700)
                controller.view.layoutSubtreeIfNeeded()
                XCTAssertEqual(label.toolTip, filename)
                XCTAssertEqual(label.maximumNumberOfLines, 2)
                XCTAssertEqual(label.lineBreakMode, .byTruncatingTail)
                XCTAssertGreaterThan(label.frame.maxX, controller.view.bounds.midX)
                XCTAssertLessThanOrEqual(label.frame.maxX, controller.view.bounds.maxX)
            }
        }
    }

    func testSpeedOrderAndKeyboardRouting() {
        XCTAssertEqual(PlaybackMath.speedOrder, [8, 4, 2, 1.5, 1.25, 1, 0.75, 0.5])
        XCTAssertEqual(PreviewKeyRouting.command(keyCode: 49, modifiers: []), .togglePlayback)
        XCTAssertEqual(PreviewKeyRouting.command(keyCode: 12, modifiers: [.command]), .close)
        XCTAssertNil(PreviewKeyRouting.command(keyCode: 123, modifiers: []))
        XCTAssertNil(PreviewKeyRouting.command(keyCode: 124, modifiers: []))
        XCTAssertEqual(PreviewKeyRouting.command(keyCode: 123, modifiers: [.command]), .jump(-0.05))
        XCTAssertEqual(PreviewKeyRouting.command(keyCode: 124, modifiers: [.command]), .jump(0.05))
        XCTAssertEqual(PreviewKeyRouting.command(keyCode: 126, modifiers: [.command]), .jumpToA)
        XCTAssertEqual(PreviewKeyRouting.command(keyCode: 125, modifiers: [.command]), .jumpToB)
        XCTAssertEqual(PreviewKeyRouting.command(keyCode: 38, modifiers: []), .shuttle(.reverse))
        XCTAssertEqual(PreviewKeyRouting.command(keyCode: 40, modifiers: []), .pause)
        XCTAssertEqual(PreviewKeyRouting.command(keyCode: 37, modifiers: []), .shuttle(.forward))
        XCTAssertNil(PreviewKeyRouting.command(keyCode: 53, modifiers: []))
        XCTAssertNil(PreviewKeyRouting.command(keyCode: 123, modifiers: [.function]))
        XCTAssertNil(PreviewKeyRouting.command(keyCode: 124, modifiers: [.function]))
        XCTAssertEqual(PreviewKeyRouting.command(keyCode: 123, modifiers: [.function, .command]), .jump(-0.05))
        XCTAssertEqual(PreviewKeyRouting.command(keyCode: 124, modifiers: [.function, .command]), .jump(0.05))
        XCTAssertEqual(PreviewKeyRouting.command(keyCode: 126, modifiers: [.function, .command]), .jumpToA)
        XCTAssertEqual(PreviewKeyRouting.command(keyCode: 125, modifiers: [.function, .command]), .jumpToB)
        XCTAssertEqual(ShortcutStore.defaultBindings[.jumpBack]?.display, "⌘←")
        XCTAssertEqual(ShortcutStore.defaultBindings[.jumpForward]?.display, "⌘→")
        XCTAssertEqual(ShortcutAction.jumpToA.title, "跳到 A 点")
        XCTAssertEqual(ShortcutAction.jumpToB.title, "跳到 B 点")
        XCTAssertEqual(ShortcutAction.jumpToA.keyCommand, .jumpToA)
        XCTAssertEqual(ShortcutAction.jumpToB.keyCommand, .jumpToB)
        XCTAssertTrue(ShortcutAction.allCases.contains(.jumpToA), "Shortcut settings render every action in allCases")
        XCTAssertTrue(ShortcutAction.allCases.contains(.jumpToB), "Shortcut settings render every action in allCases")
    }

    @MainActor
    func testMainMenuProvidesNativeTextEditingCommandsForSavePanels() throws {
        let application = NSApplication.shared
        let previousMenu = application.mainMenu
        defer { application.mainMenu = previousMenu }
        let delegate = AppDelegate()
        delegate.installMainMenu()
        let edit = try XCTUnwrap(application.mainMenu?.items.first(where: { $0.title == "编辑" })?.submenu)
        for (key, action) in [("a", "selectAll:"), ("c", "copy:"), ("v", "paste:"), ("x", "cut:")] {
            let item = try XCTUnwrap(edit.items.first(where: { $0.keyEquivalent == key }))
            XCTAssertEqual(item.action, Selector(action))
            XCTAssertEqual(item.keyEquivalentModifierMask, [.command])
            XCTAssertNil(item.target, "Native save-panel field editors must receive actions through the responder chain")
        }
        // Dispatch the installed Command-A binding to an ordinary AppKit text
        // editor, without relying on PreviewPanel's special-case handler.
        let editor = NSTextView()
        editor.string = "ENDING_PREVIS_v14_tailfix_v3-整片"
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        let selectAll = try XCTUnwrap(edit.items.first(where: { $0.keyEquivalent == "a" }))
        selectAll.target = editor
        let event = try keyDown("a", code: 0, modifiers: [.command])
        XCTAssertTrue(edit.performKeyEquivalent(with: event))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: editor.string.utf16.count))
    }

    @MainActor
    func testPreviewTextInputFocusYieldsEditableControlsToAppKit() throws {
        let editableField = NSTextField(string: "3")
        let fieldEditor = NSTextView()
        fieldEditor.isEditable = false
        fieldEditor.isFieldEditor = true
        let readOnlyField = NSTextField(labelWithString: "目标时长")

        XCTAssertTrue(PreviewTextInputFocus.yieldsToAppKit(firstResponder: editableField))
        XCTAssertTrue(PreviewTextInputFocus.yieldsToAppKit(firstResponder: fieldEditor))
        XCTAssertFalse(PreviewTextInputFocus.yieldsToAppKit(firstResponder: readOnlyField))
        XCTAssertFalse(PreviewTextInputFocus.yieldsToAppKit(firstResponder: NSView()))
        XCTAssertFalse(PreviewTextInputFocus.yieldsToAppKit(firstResponder: nil))

        let commandA = try keyDown("a", code: 0, modifiers: [.command])
        let returnKey = try keyDown("\r", code: 36)
        XCTAssertTrue(PreviewTextInputFocus.isSelectAll(commandA))
        XCTAssertTrue(PreviewTextInputFocus.isReturn(returnKey))
        fieldEditor.string = "3.44674"
        fieldEditor.setSelectedRange(NSRange(location: fieldEditor.string.count, length: 0))
        XCTAssertTrue(PreviewTextInputFocus.selectAll(firstResponder: fieldEditor))
        XCTAssertEqual(fieldEditor.selectedRange(), NSRange(location: 0, length: 7))
    }

    func testPlainArrowBehaviorSeparatesPausedFramesPlayingShuttleReleaseAndVolume() {
        for (key, delta, direction) in [(UInt16(123), -1, ShuttleDirection.reverse), (124, 1, .forward)] {
            for rate: Float in [0, 1, 1.25] {
                let expected: PreviewArrowAction = rate == 0 ? .stepFrame(delta) : .startShuttle(direction)
                XCTAssertEqual(PreviewArrowRouting.keyDownAction(keyCode: key, modifiers: [], playerRate: rate), expected)
                XCTAssertNil(PreviewArrowRouting.keyDownAction(keyCode: key, modifiers: [.command], playerRate: rate))
            }
            XCTAssertEqual(PreviewArrowRouting.keyUpAction(keyCode: key, modifiers: []), .restoreForwardPlayback)
            XCTAssertNil(PreviewArrowRouting.keyUpAction(keyCode: key, modifiers: [.command]))
        }
        XCTAssertEqual(PreviewArrowRouting.shuttleRate, 1.5)
        XCTAssertEqual(PreviewArrowRouting.keyDownAction(keyCode: 126, modifiers: [], playerRate: 0), .adjustVolume(0.10))
        XCTAssertEqual(PreviewArrowRouting.keyDownAction(keyCode: 125, modifiers: [], playerRate: 0), .adjustVolume(-0.10))
        XCTAssertEqual(PreviewArrowRouting.adjustedVolume(current: 0.95, by: 0.10), 1, accuracy: 0.0001)
        XCTAssertEqual(PreviewArrowRouting.adjustedVolume(current: 0.05, by: -0.10), 0, accuracy: 0.0001)
        XCTAssertEqual(PreviewArrowRouting.adjustedVolume(current: 0.40, by: 0.10), 0.50, accuracy: 0.0001)
    }

    func testShortcutStoreDefaultsSerializeAndRoute() throws {
        let defaults = try testDefaults()
        let store = ShortcutStore(defaults: defaults)
        let jumpToA = PreviewShortcut(keyCode: 126, modifiers: [.command])
        let jumpToB = PreviewShortcut(keyCode: 125, modifiers: [.command])

        XCTAssertEqual(store.bindings, ShortcutStore.defaultBindings)
        XCTAssertEqual(store.bindings[.jumpToA], jumpToA)
        XCTAssertEqual(store.bindings[.jumpToB], jumpToB)
        XCTAssertEqual(store.command(for: jumpToA), .jumpToA)
        XCTAssertEqual(store.command(for: jumpToB), .jumpToB)
        let custom = PreviewShortcut(keyCode: 18, modifiers: [.option, .command])
        XCTAssertNil(store.set(custom, for: .mute))
        XCTAssertEqual(store.bindings[.mute], custom)
        XCTAssertEqual(store.command(for: custom), .mute)
        XCTAssertNotNil(defaults.data(forKey: ShortcutStore.storageKey))
        XCTAssertEqual(PreviewShortcut(keyCode: 9, modifiers: []).display, "V")
        XCTAssertEqual(PreviewShortcut(keyCode: 14, modifiers: [.command, .shift]).display, "⇧⌘E")
    }

    func testShortcutMigrationPreservesMuteBindingAndRestoresMarkerDefaults() throws {
        let commandUp = PreviewShortcut(keyCode: 126, modifiers: [.command])
        let unrelated = PreviewShortcut(keyCode: 18, modifiers: [.option, .command])
        for custom in [commandUp, unrelated] {
            let defaults = try testDefaults()
            var legacy = ShortcutStore.defaultBindings
            legacy[.jumpToA] = nil
            legacy[.jumpToB] = nil
            if custom == unrelated {
                legacy[.jumpBack] = PreviewShortcut(keyCode: 123, modifiers: [])
                legacy[.jumpForward] = PreviewShortcut(keyCode: 124, modifiers: [])
            }
            legacy[.mute] = custom
            defaults.set(try JSONEncoder().encode(legacy), forKey: ShortcutStore.storageKey)
            let store = ShortcutStore(defaults: defaults)
            XCTAssertEqual(store.bindings[.mute], custom)
            XCTAssertEqual(store.command(for: custom), .mute)
            XCTAssertEqual(store.bindings[.jumpBack], PreviewShortcut(keyCode: 123, modifiers: [.command]))
            XCTAssertEqual(store.bindings[.jumpForward], PreviewShortcut(keyCode: 124, modifiers: [.command]))
            XCTAssertEqual(store.bindings[.jumpToA], custom == commandUp ? nil : commandUp)
            XCTAssertEqual(store.bindings[.jumpToB], PreviewShortcut(keyCode: 125, modifiers: [.command]))
            store.restoreDefaults()
            XCTAssertEqual(store.bindings[.jumpToA], commandUp)
        }
    }

    func testShortcutStoreRejectsDuplicatesAndFinderSaveThenRestoresDefaults() throws {
        let defaults = try testDefaults()
        let store = ShortcutStore(defaults: defaults)
        let mute = try XCTUnwrap(store.bindings[.mute])
        let jumpToA = PreviewShortcut(keyCode: 126, modifiers: [.command])

        XCTAssertEqual(store.set(mute, for: .restart), .mute)
        XCTAssertEqual(store.bindings[.restart], ShortcutStore.defaultBindings[.restart])
        XCTAssertEqual(store.set(jumpToA, for: .mute), .jumpToA)
        XCTAssertEqual(store.bindings[.mute], mute)
        XCTAssertEqual(store.set(PreviewShortcut(keyCode: 1, modifiers: [.command]), for: .mute), .close)
        XCTAssertEqual(store.bindings[.mute], mute)
        XCTAssertNil(store.command(for: PreviewShortcut(keyCode: 1, modifiers: [.command])))
        XCTAssertNil(store.set(PreviewShortcut(keyCode: 18, modifiers: []), for: .mute))
        store.restoreDefaults()
        XCTAssertEqual(store.bindings, ShortcutStore.defaultBindings)
    }

    func testWaveformNormalizationIsBoundedAndPreservesSilence() {
        XCTAssertEqual(WaveformMath.normalized([0, 0, 0]), [0, 0, 0])
        XCTAssertEqual(WaveformMath.normalized([0.2, 0.5, 1.0]), [0.2, 0.5, 1.0])
        XCTAssertEqual(WaveformMath.normalized([0.5, 1.0, 2.0]), [0.25, 0.5, 1.0])
    }

    func testWaveformReaderDecodesKnownAmplitudeSections() throws {
        let url = syntheticWaveformFixtureURL()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Missing synthetic waveform fixture at \(url.path)")
        let values = try XCTUnwrap(WaveformReader.extract(url: url, cancellation: WaveformExtraction()))
        XCTAssertEqual(values.count, WaveformReader.preferredBarCount)
        let quarter = values.count / 4
        func mean(_ slice: ArraySlice<CGFloat>) -> CGFloat { slice.reduce(0, +) / CGFloat(slice.count) }
        let low = mean(values[0..<quarter])
        let high = mean(values[quarter..<(quarter * 2)])
        let medium = mean(values[(quarter * 2)..<(quarter * 3)])
        let silent = mean(values[(quarter * 3)..<values.count])
        XCTAssertGreaterThan(high, medium)
        XCTAssertGreaterThan(medium, low)
        XCTAssertLessThan(silent, 0.02)
    }

    func testNativeMetadataFallbackReadsAudioFixture() async throws {
        let url = syntheticWaveformFixtureURL()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Missing synthetic waveform fixture at \(url.path)")
        let metadata = await NativeMediaMetadata.inspect(url: url)
        XCTAssertTrue(metadata.row1.contains("M4A"))
        XCTAssertTrue(metadata.row1.contains("00:12"))
        XCTAssertTrue(metadata.row2.contains("AAC"))
        XCTAssertTrue(metadata.row2.contains("48.0 kHz"))
        XCTAssertTrue(metadata.row2.contains("Stereo"))
    }

    func testMediaRouteAndImageMetadata() {
        XCTAssertEqual(MediaRoute.kind(for: .jpeg), .image)
        XCTAssertEqual(MediaRoute.kind(for: .mpeg4Movie), .video)
        XCTAssertEqual(MediaRoute.kind(for: .plainText), .unsupported)
        XCTAssertNil(MediaRoute.preflight(kind: .image, imageIsDecodable: false))
        XCTAssertEqual(MediaRoute.preflight(kind: .image, imageIsDecodable: true), .image)
        XCTAssertEqual(MediaRoute.preflight(kind: .unsupported, imageIsDecodable: true), .image)
        let metadata = ImageMetadata.parse(
            properties: [
                "PixelWidth": 6000,
                "PixelHeight": 4000,
                "Depth": 12,
                "ColorModel": "RGB",
                "ProfileName": "Display P3",
                "HasAlpha": true,
                "Orientation": 1,
                "DPIWidth": 300,
                "{TIFF}": ["Make": "Canon", "Model": "R5"],
                "{Exif}": ["LensModel": "RF50mm F1.2", "FocalLength": 50, "FNumber": 1.2, "ExposureTime": 0.008, "ISOSpeedRatings": [100], "DateTimeOriginal": "2026:07:30 00:00:00"]
            ],
            fileURL: URL(fileURLWithPath: "/tmp/photo.jpg"),
            typeIdentifier: "public.jpeg"
        )
        XCTAssertTrue(metadata.row1.contains("JPEG"))
        XCTAssertTrue(metadata.row1.contains("6000×4000"))
        XCTAssertTrue(metadata.row1.contains("24.0 MP"))
        XCTAssertTrue(metadata.row2.contains("Canon R5"))
        XCTAssertTrue(metadata.row2.contains("ISO 100"))
    }

    func testPixelFormatMappings() {
        XCTAssertEqual(MetadataFormatter.bitDepth(from: "yuv420p10le"), "10-bit")
        XCTAssertEqual(MetadataFormatter.bitDepth(from: "yuv422p12le"), "12-bit")
        XCTAssertEqual(MetadataFormatter.bitDepth(from: "yuv444p"), "8-bit")
        XCTAssertEqual(MetadataFormatter.chromaSubsampling(from: "yuv420p10le"), "4:2:0")
        XCTAssertEqual(MetadataFormatter.chromaSubsampling(from: "yuv422p"), "4:2:2")
        XCTAssertEqual(MetadataFormatter.chromaSubsampling(from: "yuv444p12le"), "4:4:4")
    }
    func testColorMappings() {
        XCTAssertEqual(MetadataFormatter.primaries(from: "bt2020"), "Rec.2020")
        XCTAssertEqual(MetadataFormatter.transfer(from: "smpte2084"), "PQ")
        XCTAssertEqual(MetadataFormatter.transfer(from: "arib-std-b67"), "HLG")
        XCTAssertEqual(MetadataFormatter.transfer(from: "bt709"), "SDR")
        XCTAssertEqual(MetadataFormatter.range(from: "pc"), "Full")
        XCTAssertEqual(MetadataFormatter.range(from: "tv"), "Limited")
    }
    func testNativeCodecAliases() {
        XCTAssertEqual(MetadataFormatter.codec("avc1"), "H.264")
        XCTAssertEqual(MetadataFormatter.codec("hvc1"), "H.265")
        XCTAssertEqual(MetadataFormatter.codec("hev1"), "H.265")
        XCTAssertEqual(MetadataFormatter.codec("mp4a"), "AAC")
    }
    func testHoverFractionToTime() {
        XCTAssertEqual(TimelineMath.time(fraction: -1, duration: 100), 0)
        XCTAssertEqual(TimelineMath.time(fraction: 0.25, duration: 100), 25)
        XCTAssertEqual(TimelineMath.time(fraction: 2, duration: 100), 100)
    }
    @MainActor
    func testTimelineHoverCallbacksRespondToTrackingEventsWithoutClick() {
        let timeline = TimelineView(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        var started = 0
        var ended = 0
        var fractions: [Double] = []
        timeline.hoverStarted = { started += 1 }
        timeline.hoverChanged = { fractions.append($0) }
        timeline.hoverEnded = { ended += 1 }

        let entered = NSEvent.enterExitEvent(with: .mouseEntered, location: NSPoint(x: 25, y: 10), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        let moved = NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: 75, y: 10), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
        let exited = NSEvent.enterExitEvent(with: .mouseExited, location: NSPoint(x: 75, y: 10), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!

        timeline.mouseEntered(with: entered)
        timeline.mouseMoved(with: moved)
        timeline.mouseExited(with: exited)

        XCTAssertEqual(started, 1)
        XCTAssertEqual(fractions, [0.25, 0.75])
        XCTAssertEqual(ended, 1)
    }
    func testThumbnailRasterCoversCellWithinNativeResolution() {
        for source in [CGSize(width: 3840, height: 2160), CGSize(width: 720, height: 1280),
                       CGSize(width: 19, height: 9)] {
            for width in stride(from: 1, through: 1025, by: 17) {
                for height in [1, 63, 64, 65, 129] {
                    let cell = CGSize(width: width, height: height)
                    let target = ThumbnailCropMath.rasterSize(source: source, cellPixels: cell)
                    XCTAssertLessThanOrEqual(target.width, source.width)
                    XCTAssertLessThanOrEqual(target.height, source.height)
                    XCTAssertGreaterThanOrEqual(target.width, min(source.width, cell.width))
                    XCTAssertGreaterThanOrEqual(target.height, min(source.height, cell.height))
                    XCTAssertLessThan(abs(target.width * source.height - target.height * source.width),
                                      max(source.width, source.height) + 1)
                }
            }
        }
    }
    @MainActor
    func testMovingBetweenRangeLaneAndThumbnailsBalancesHover() {
        let view = TimelineView(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        var transitions: [String] = []
        view.hoverStarted = { transitions.append("enter") }
        view.hoverChanged = { _ in transitions.append("seek") }
        view.hoverEnded = { transitions.append("leave") }
        for y in [35, 36, 10, 12, 35, 36, 15] {
            let point = NSPoint(x: 50, y: y)
            let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                                           timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                           clickCount: 0, pressure: 0)!
            view.mouseMoved(with: event)
        }
        XCTAssertEqual(transitions, ["enter", "seek", "seek", "leave", "enter", "seek"])
    }

    func testThumbnailCropUsesCenteredAspectFill() {
        let wideCrop = ThumbnailCropMath.sourceCrop(imageSize: CGSize(width: 1920, height: 1080), filling: CGSize(width: 100, height: 100))
        XCTAssertEqual(wideCrop, CGRect(x: 420, y: 0, width: 1080, height: 1080))
        let tallCrop = ThumbnailCropMath.sourceCrop(imageSize: CGSize(width: 1000, height: 2000), filling: CGSize(width: 16, height: 9))
        XCTAssertEqual(tallCrop, CGRect(x: 0, y: 718.75, width: 1000, height: 562.5))
    }

    func testProvisionalMetadataUsesExtensionFallbackAndChineseLoadingRow() {
        XCTAssertEqual(
            MetadataProgression.provisional(fileExtension: "", fallbackType: "video", fileSize: nil),
            MediaMetadata(row1: ["VIDEO"], row2: ["正在读取媒体信息…"])
        )

        let withExtension = MetadataProgression.provisional(fileExtension: "mov", fallbackType: "video", fileSize: 1_024)
        XCTAssertEqual(withExtension.row1.first, "MOV")
        XCTAssertEqual(withExtension.row1.count, 2)
        XCTAssertEqual(withExtension.row2, ["正在读取媒体信息…"])
    }

    func testMetadataInspectionTokenRejectsLateCallbacksAfterInvalidation() {
        var token = MetadataInspectionToken()
        let first = token.begin()
        XCTAssertTrue(token.accepts(first))
        token.invalidate()
        XCTAssertFalse(token.accepts(first))
        let second = token.begin()
        XCTAssertTrue(token.accepts(second))
        XCTAssertNotEqual(first, second)
    }

    @MainActor
    func testProvisionalMetadataHeaderIsVisibleAndCompactOnFirstLayout() throws {
        let controller = preview(URL(fileURLWithPath: "/tmp/provisional-preview.mp4"), inspector: nil, size: CGSize(width: 960, height: 680))

        let metadata = try requiredView("preview-metadata-stack", in: controller, as: NSStackView.self)
        let firstRow = try requiredView("preview-metadata-row-1", in: controller, as: NSStackView.self)
        let secondRow = try requiredView("preview-metadata-row-2", in: controller, as: NSStackView.self)
        XCTAssertFalse(firstRow.isHidden)
        XCTAssertFalse(secondRow.isHidden)
        XCTAssertEqual(firstRow.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }, ["MP4"])
        XCTAssertEqual(secondRow.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }, ["正在读取媒体信息…"])
        XCTAssertGreaterThan(metadata.frame.height, 0)
        XCTAssertLessThan(metadata.frame.height, 50)
    }

    @MainActor
    func testImagePlaceholderSurvivesFailedImageIOLoad() throws {
        let controller = preview(URL(fileURLWithPath: "/tmp/missing-provisional-image.jpeg"), kind: .image, inspector: nil, size: CGSize(width: 960, height: 680))

        let secondRow = try requiredView("preview-metadata-row-2", in: controller, as: NSStackView.self)
        XCTAssertEqual(secondRow.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }, ["正在读取媒体信息…"])
        controller.viewDidAppear()
        XCTAssertEqual(secondRow.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }, ["正在读取媒体信息…"])
    }

    func testPlaybackTimecodeUsesZeroBasedFramesAndSafeAudioFallback() throws {
        XCTAssertEqual(PlaybackTimecode.string(time: 0, frameRate: 24), "00:00.00")
        XCTAssertEqual(PlaybackTimecode.string(time: 0.999_999, frameRate: 23.976), "00:00.23")
        XCTAssertEqual(PlaybackTimecode.string(time: 0.999_999, frameRate: 29.97), "00:00.29")
        XCTAssertEqual(PlaybackTimecode.string(time: 0.999_999, frameRate: 59.94), "00:00.59")
        XCTAssertEqual(PlaybackTimecode.string(time: 1, frameRate: 60), "00:01.00")
        XCTAssertEqual(PlaybackTimecode.string(time: 8, frameRate: 25), "00:08.00")
        XCTAssertEqual(PlaybackTimecode.string(time: 3_660, frameRate: 30), "61:00.00")
        XCTAssertEqual(PlaybackTimecode.string(time: 12.345, frameRate: nil), "00:12.34")
        XCTAssertEqual(PlaybackTimecode.string(time: 0.999, frameRate: 90_000), "00:00.99")
        XCTAssertNil(PlaybackTimecode.sanitizedFrameRate(90_000))
        XCTAssertEqual(
            try XCTUnwrap(PlaybackTimecode.estimatedFrameRate(nominal: nil, minimumFrameDuration: 1 / 59.94)),
            59.94,
            accuracy: 0.001
        )
    }

    @MainActor
    func testPlaybackTimeLabelIsBlueAndUsesFrameCode() throws {
        let controller = preview(URL(fileURLWithPath: "/tmp/timecode-preview.mp4"), inspector: nil)

        let label = try requiredView("preview-playback-time", in: controller, as: NSTextField.self)
        XCTAssertTrue(label.textColor?.isEqual(NSColor.systemBlue) == true)
        XCTAssertEqual(label.stringValue, "00:00.00 / 00:00.00")
    }

    @MainActor
    func testInlineVideoCropKeepsLiveCanvasAndTimelineWhileShowingCompactRows() throws {
        let sourceURL = URL(fileURLWithPath: "/tmp/inline-crop.mp4")
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: sourceURL, mediaKind: .video))
        let controller = preview(sourceURL, inspector: nil)

        let root = try XCTUnwrap(identifier("preview-root", in: controller.view))
        let surface = try XCTUnwrap(firstDescendant(of: ZoomablePlayerSurface.self, in: controller.view))
        let player = try XCTUnwrap(firstDescendant(of: AVPlayerView.self, in: surface))
        let timeline = try XCTUnwrap(firstDescendant(of: TimelineView.self, in: controller.view))
        let initialSurfaceFrame = surface.convert(surface.bounds, to: controller.view)
        let offCenter = NSPoint(x: surface.bounds.width * 0.78, y: surface.bounds.height * 0.31)
        surface.applyMagnification(by: 2, centeredAt: offCenter)
        XCTAssertEqual(surface.magnification, 3)
        XCTAssertNotEqual(surface.viewportPan, .zero)

        enterCrop(controller, plan: plan, duration: 3)
        controller.view.layoutSubtreeIfNeeded()

        let topRow = try XCTUnwrap(identifier("inline-crop-top-row", in: controller.view))
        let bottomRow = try XCTUnwrap(identifier("inline-crop-bottom-row", in: controller.view))
        let topSpacer = try XCTUnwrap(identifier("inline-crop-top-spacer", in: controller.view))
        let bottomSpacer = try XCTUnwrap(identifier("inline-crop-bottom-spacer", in: controller.view))
        let overlay = try requiredView("inline-crop-overlay", in: controller, as: CropEditorView.self)
        let freePreset = try XCTUnwrap(button(titled: "自由框选", in: controller.view))
        let cancelCrop = try XCTUnwrap(button(titled: "取消", in: controller.view))
        let continueCrop = try XCTUnwrap(button(titled: "继续导出…", in: controller.view))
        let cropSurfaceFrame = surface.convert(surface.bounds, to: controller.view)
        let rootFrame = root.convert(root.bounds, to: controller.view)
        let timelineCenter = center(of: timeline, in: controller.view)
        let topFrame = topRow.convert(topRow.bounds, to: controller.view)
        let bottomFrame = bottomRow.convert(bottomRow.bounds, to: controller.view)
        let freePresetFrame = freePreset.convert(freePreset.bounds, to: controller.view)
        let topSpacerFrame = topSpacer.convert(topSpacer.bounds, to: controller.view)
        let bottomSpacerFrame = bottomSpacer.convert(bottomSpacer.bounds, to: controller.view)
        let cancelCropFrame = cancelCrop.convert(cancelCrop.bounds, to: controller.view)
        let continueCropFrame = continueCrop.convert(continueCrop.bounds, to: controller.view)
        let continueCropAlignmentFrame = continueCrop.convert(continueCrop.alignmentRect(forFrame: continueCrop.bounds), to: controller.view)

        XCTAssertTrue(controller.isInlineCropMode)
        XCTAssertFalse(surface.viewportGesturesEnabled)
        XCTAssertEqual(surface.magnification, 1, "Entering crop mode resets prior pan/zoom before mapping crop pixels")
        XCTAssertEqual(surface.viewportPan, .zero)
        surface.applyMagnification(by: 2, centeredAt: offCenter)
        XCTAssertEqual(surface.magnification, 1, "Crop mode locks viewport magnification so the overlay never maps a clipped raster")
        XCTAssertEqual(surface.viewportPan, .zero, "The disabled viewport cannot acquire a pan offset during crop selection")
        XCTAssertFalse(topRow.isHidden)
        XCTAssertFalse(bottomRow.isHidden)
        XCTAssertFalse(overlay.isHidden)
        XCTAssertGreaterThan(topSpacerFrame.width, freePresetFrame.width, "The top spacer, not 自由框选, must absorb remaining width")
        XCTAssertLessThan(freePresetFrame.width, 120, "Every crop preset must remain compact")
        XCTAssertGreaterThan(bottomSpacerFrame.width, continueCropFrame.width, "The bottom spacer, not 继续导出, must absorb remaining width")
        XCTAssertGreaterThan(cancelCropFrame.minX, bottomFrame.midX)
        XCTAssertEqual(continueCropAlignmentFrame.maxX, bottomFrame.maxX, accuracy: 0.5)
        XCTAssertLessThan(freePresetFrame.maxX, topFrame.maxX)
        XCTAssertFalse(player.frame.isEmpty, "The original AVPlayer surface remains mounted beneath the crop overlay")
        XCTAssertEqual(cropSurfaceFrame.midX, rootFrame.midX, accuracy: 0.5)
        XCTAssertLessThan(cropSurfaceFrame.height, initialSurfaceFrame.height, "Only vertical room is reclaimed for the compact crop rows")
        XCTAssertTrue(controller.view.hitTest(timelineCenter) === timeline, "Timeline must remain scrub-ready in crop mode")
        XCTAssertEqual(overlay.cropHandleGeometries.count, 4)
        XCTAssertFalse(overlay.displayedRectOverride?.isEmpty ?? true)

        let inlineCropLabel = try requiredView("inline-crop-raster", in: controller, as: NSTextField.self)
        let outputResolution = try requiredView("inline-crop-output-resolution", in: controller, as: NSPopUpButton.self)
        let outputWidth = try requiredView("inline-crop-output-width", in: controller, as: NSTextField.self)
        let outputHeight = try requiredView("inline-crop-output-height", in: controller, as: NSTextField.self)
        let targetDurationField = try requiredView("inline-crop-target-duration", in: controller, as: NSTextField.self)
        let targetFileSizeField = try requiredView("inline-crop-target-file-size", in: controller, as: NSTextField.self)
        let paddingPlacement = try requiredView("inline-crop-padding-placement", in: controller, as: NSSegmentedControl.self)
        let durationHint = try requiredView("inline-crop-duration-hint", in: controller, as: NSTextField.self)
        XCTAssertTrue(inlineCropLabel.stringValue.contains("1×"))
        XCTAssertEqual(outputResolution.itemTitles, VideoExportResolutionPreset.allCases.map(\.title))
        XCTAssertEqual(outputResolution.titleOfSelectedItem, "原尺寸")
        XCTAssertTrue(outputWidth.isEditable)
        XCTAssertTrue(outputHeight.isEditable)
        XCTAssertTrue(targetFileSizeField.isEditable)
        XCTAssertTrue(PreviewTextInputFocus.yieldsToAppKit(firstResponder: outputWidth), "Editable output fields must retain Command-A and the normal AppKit editor path")
        XCTAssertTrue(PreviewTextInputFocus.yieldsToAppKit(firstResponder: targetFileSizeField))
        XCTAssertEqual(targetDurationField.stringValue, "3", "The default target is the current post-speed export duration")
        XCTAssertEqual(durationHint.stringValue, "不补齐")
        XCTAssertEqual(paddingPlacement.selectedSegment, VideoExportBlackPaddingPlacement.tail.rawValue)
        XCTAssertEqual(VideoExportBlackPaddingPlacement.allCases.map(\.title), ["头补黑", "头补首帧", "尾补黑"])
        XCTAssertEqual(paddingPlacement.segmentCount, 3)
        XCTAssertEqual((0..<paddingPlacement.segmentCount).compactMap { paddingPlacement.label(forSegment: $0) }, ["头补黑", "头补首帧", "尾补黑"])
        try XCTUnwrap(button(titled: "2×", in: controller.view)).performClick(nil)
        XCTAssertEqual(controller.selectedExportPlaybackRate, 2)
        XCTAssertTrue(inlineCropLabel.stringValue.contains("2×"), "Explicit speed selection must immediately refresh inline crop scope/rate text")
        XCTAssertEqual(targetDurationField.stringValue, "1.5", "An untouched target follows the selected export speed")
        let selectedRateText = inlineCropLabel.stringValue
        controller.handle(.shuttle(.forward))
        XCTAssertEqual(controller.selectedExportPlaybackRate, 2)
        XCTAssertEqual(inlineCropLabel.stringValue, selectedRateText, "Temporary J/K/L shuttle must not alter the inline export rate label")
        targetDurationField.stringValue = "9"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: targetDurationField))
        try XCTUnwrap(button(titled: "0.5×", in: controller.view)).performClick(nil)
        XCTAssertEqual(targetDurationField.stringValue, "9", "A user-edited target must not be overwritten by later speed selections")

        var playbackClickCount = 0
        overlay.unmodifiedPanClick = { playbackClickCount += 1 }
        let liveDisplay = try XCTUnwrap(overlay.displayedRectOverride)
        let liveCenter = NSPoint(x: liveDisplay.midX, y: liveDisplay.midY)
        let mouseDown = try mouse(.leftMouseDown, at: liveCenter)
        let mouseUp = try mouse(.leftMouseUp, at: liveCenter)
        overlay.mouseDown(with: mouseDown)
        overlay.mouseUp(with: mouseUp)
        XCTAssertEqual(playbackClickCount, 1, "A click inside the crop frame must still reach playback/pause")

        try XCTUnwrap(button(titled: "1:1", in: controller.view)).performClick(nil)
        controller.view.layoutSubtreeIfNeeded()
        let display = try XCTUnwrap(overlay.displayedRectOverride)
        let outsideCrop = NSPoint(x: display.minX + 2, y: display.midY)
        let outsideCropInController = overlay.convert(outsideCrop, to: controller.view)
        XCTAssertTrue(controller.view.hitTest(outsideCropInController) === surface, "Outside the crop frame, the live player still receives input")

        try XCTUnwrap(button(titled: "取消", in: controller.view)).performClick(nil)
        XCTAssertFalse(controller.isInlineCropMode)
        XCTAssertTrue(surface.viewportGesturesEnabled)
        surface.applyMagnification(by: 1, centeredAt: offCenter)
        XCTAssertEqual(surface.magnification, 2, "Cancel restores the normal viewport gesture path")
        XCTAssertNotEqual(surface.viewportPan, .zero)
        XCTAssertTrue(topRow.isHidden)
        XCTAssertTrue(bottomRow.isHidden)

        enterCrop(controller, plan: plan, duration: 3)
        let secondTargetDurationField = try requiredView("inline-crop-target-duration", in: controller, as: NSTextField.self)
        secondTargetDurationField.stringValue = "1"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: secondTargetDurationField))
        try XCTUnwrap(button(titled: "继续导出…", in: controller.view)).performClick(nil)
        XCTAssertTrue(controller.isInlineCropMode, "A shorter target must leave the crop editor open instead of silently trimming or opening the save panel")
        XCTAssertTrue(durationHint.stringValue.contains("按回车"))
        secondTargetDurationField.stringValue = "6"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: secondTargetDurationField))
        try XCTUnwrap(button(titled: "继续导出…", in: controller.view)).performClick(nil)
        XCTAssertFalse(controller.isInlineCropMode)
        XCTAssertTrue(surface.viewportGesturesEnabled, "Continuing to the save panel also restores viewport gestures")
    }

    @MainActor
    func testInlineFitCanvasModePreviewsWholePortraitVideoInsideSixteenByNineBars() throws {
        let sourceURL = URL(fileURLWithPath: "/tmp/portrait-fit.mp4")
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: sourceURL, mediaKind: .video))
        let controller = preview(sourceURL, inspector: nil)
        enterCrop(controller, plan: plan, duration: 3, size: CGSize(width: 960, height: 1_280))
        controller.view.layoutSubtreeIfNeeded()

        let framing = try requiredView("inline-framing-mode", in: controller, as: NSSegmentedControl.self)
        let overlay = try requiredView("inline-crop-overlay", in: controller, as: CropEditorView.self)
        let surface = try XCTUnwrap(firstDescendant(of: ZoomablePlayerSurface.self, in: controller.view))
        let label = try requiredView("inline-crop-raster", in: controller, as: NSTextField.self)
        let resolution = try requiredView("inline-crop-output-resolution", in: controller, as: NSPopUpButton.self)
        let freePreset = try XCTUnwrap(button(titled: "自由框选", in: controller.view))

        framing.selectedSegment = VideoExportFramingMode.fitCanvas.rawValue
        XCTAssertTrue(framing.sendAction(framing.action, to: framing.target))
        try XCTUnwrap(button(titled: "16:9", in: controller.view)).performClick(nil)
        controller.view.layoutSubtreeIfNeeded()

        let canvas = try XCTUnwrap(overlay.fitCanvasRectOverride)
        let content = try XCTUnwrap(overlay.displayedRectOverride)
        XCTAssertEqual(canvas.width / canvas.height, 16.0 / 9.0, accuracy: 0.01)
        XCTAssertEqual(content.width / content.height, 960.0 / 1_280.0, accuracy: 0.01)
        XCTAssertEqual(content.height, canvas.height, accuracy: 0.5)
        XCTAssertLessThan(content.width, canvas.width)
        XCTAssertEqual(overlay.cropHandleGeometries.count, 0)
        XCTAssertFalse(freePreset.isEnabled)
        XCTAssertTrue(label.stringValue.contains("完整画面适应 16:9"))
        XCTAssertTrue(label.stringValue.contains("黑边画布 960×540"))

        resolution.selectItem(at: VideoExportResolutionPreset.p1080.rawValue)
        XCTAssertTrue(resolution.sendAction(resolution.action, to: resolution.target))
        XCTAssertTrue(label.stringValue.contains("黑边画布 1920×1080"))
        XCTAssertEqual(surface.framingCanvasRect.width / surface.framingCanvasRect.height, 16.0 / 9.0, accuracy: 0.01)
    }

    @MainActor
    func testDoubleClickTargetDurationSelectsWholeNumberWithoutZoomingWindow() throws {
        let url = URL(fileURLWithPath: "/tmp/double-click-duration.mp4")
        let (panel, controller) = try durationEditorPanel(url, style: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
        let field = try requiredView("inline-crop-target-duration", in: controller, as: NSTextField.self)
        let surface = try XCTUnwrap(firstDescendant(of: ZoomablePlayerSurface.self, in: controller.view))
        XCTAssertEqual(field.stringValue, "6.25")
        let fieldRect = field.convert(field.bounds, to: nil)
        let originalFrame = panel.frame
        for value in ["6.25", "1", "90.125", "12345.67"] {
            field.stringValue = value
            field.currentEditor()?.string = value
            for fraction in [0.05, 0.5, 0.95] {
                let point = NSPoint(x: fieldRect.minX + fraction * fieldRect.width, y: fieldRect.midY)
                let event = try mouse(.leftMouseDown, at: point, in: panel, clickCount: 2, eventNumber: 1)
                panel.sendEvent(event)
                let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
                XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: value.utf16.count))
                XCTAssertEqual(panel.frame, originalFrame)
                XCTAssertEqual(surface.magnification, 1)
                XCTAssertEqual(field.stringValue, value)
                editor.setSelectedRange(NSRange(location: value.utf16.count / 2, length: 0))
            }
        }
    }

    @MainActor
    func testInlineCropDurationEditingAndABStatisticsFollowDesktopEditingConventions() throws {
        let url = URL(fileURLWithPath: "/tmp/inline-duration-editing.mp4")
        let (panel, controller) = try durationEditorPanel(url, style: [.titled, .closable])
        let target = try requiredView("inline-crop-target-duration", in: controller, as: NSTextField.self)
        let hint = try requiredView("inline-crop-duration-hint", in: controller, as: NSTextField.self)
        let statistics = try requiredView("inline-crop-raster", in: controller, as: NSTextField.self)
        XCTAssertEqual(target.stringValue, "6.25")

        controller.updateMarkerA(at: 1.25)
        controller.updateMarkerB(at: 5.24)
        XCTAssertEqual(target.stringValue, "3.99", "An untouched target duration must follow the newly adjusted A-B range")
        XCTAssertTrue(statistics.stringValue.contains("A 1.25 秒"))
        XCTAssertTrue(statistics.stringValue.contains("B 5.24 秒"))
        XCTAssertTrue(statistics.stringValue.contains("区间 3.99 秒"))

        target.stringValue = "4"
        target.selectText(nil)
        let editor = try XCTUnwrap(target.currentEditor() as? NSTextView)
        editor.setSelectedRange(NSRange(location: editor.string.count, length: 0))
        let commandA = try keyDown("a", code: 0, modifiers: [.command], window: panel)
        XCTAssertTrue(panel.performKeyEquivalent(with: commandA))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 1))

        let returnKey = try keyDown("\r", code: 36, window: panel)
        XCTAssertTrue(panel.performKeyEquivalent(with: returnKey))
        XCTAssertTrue(controller.isInlineCropMode, "Return in the seconds field must not activate Continue Export")
        XCTAssertEqual(target.stringValue, "4")
        XCTAssertEqual(hint.stringValue, "不补齐")
        XCTAssertTrue(statistics.stringValue.contains("A 1.25 秒"))
        XCTAssertTrue(statistics.stringValue.contains("B 5.25 秒"))
        XCTAssertTrue(statistics.stringValue.contains("区间 4 秒"), "Return must set both markers, not pad the old 3.99-second range")

        target.stringValue = "5"
        target.selectText(nil)
        XCTAssertNotNil(target.currentEditor())
        controller.commitInlineTargetDurationEditingIfClickOutside(NSPoint(x: 1, y: 1))
        XCTAssertNil(target.currentEditor(), "Clicking elsewhere must end seconds-field editing")
        XCTAssertEqual(target.stringValue, "5")
        XCTAssertEqual(hint.stringValue, "不补齐")
        XCTAssertTrue(statistics.stringValue.contains("A 1.25 秒"))
        XCTAssertTrue(statistics.stringValue.contains("B 6.25 秒"))
        XCTAssertTrue(statistics.stringValue.contains("区间 5 秒"))

        let timeline = try XCTUnwrap(firstDescendant(of: TimelineView.self, in: controller.view))
        let handle = try XCTUnwrap(timeline.rangeDragHandleRect)
        XCTAssertGreaterThan(handle.minY, timeline.bounds.midY, "The movable grip belongs above the thumbnail strip")
        let start = NSPoint(x: handle.midX, y: handle.midY)
        if let path = ProcessInfo.processInfo.environment["CUTTY_RANGE_PREVIEW"] {
            let bitmap = try XCTUnwrap(timeline.bitmapImageRepForCachingDisplay(in: timeline.bounds))
            timeline.cacheDisplay(in: timeline.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
        }
        func mouse(_ type: NSEvent.EventType, offset: CGFloat) throws -> NSEvent {
            try self.mouse(type, at: timeline.convert(NSPoint(x: start.x + offset, y: start.y), to: nil), in: panel)
        }
        var hoverSeekCount = 0
        timeline.hoverChanged = { _ in hoverSeekCount += 1 }
        timeline.mouseDown(with: try mouse(.leftMouseDown, offset: 0))
        timeline.mouseDragged(with: try mouse(.leftMouseDragged, offset: -timeline.bounds.width / 6.25))
        XCTAssertTrue(statistics.stringValue.contains("A 0.25 秒"))
        XCTAssertTrue(statistics.stringValue.contains("B 5.25 秒"))
        XCTAssertTrue(statistics.stringValue.contains("区间 5 秒"))
        // Overshooting the left edge and then reversing uses the mouse-down
        // baseline, avoiding accumulated rounding and sticky edge behavior.
        timeline.mouseDragged(with: try mouse(.leftMouseDragged, offset: -timeline.bounds.width * 2))
        XCTAssertTrue(statistics.stringValue.contains("A 0 秒"))
        XCTAssertTrue(statistics.stringValue.contains("B 5 秒"))
        timeline.mouseDragged(with: try mouse(.leftMouseDragged, offset: -timeline.bounds.width / 6.25))
        XCTAssertTrue(statistics.stringValue.contains("A 0.25 秒"))
        XCTAssertTrue(statistics.stringValue.contains("B 5.25 秒"))
        timeline.mouseUp(with: try mouse(.leftMouseUp, offset: timeline.bounds.width * 2))
        XCTAssertTrue(statistics.stringValue.contains("A 1.25 秒"))
        XCTAssertTrue(statistics.stringValue.contains("B 6.25 秒"))
        XCTAssertTrue(statistics.stringValue.contains("区间 5 秒"))
        XCTAssertEqual(target.stringValue, "5")
        XCTAssertEqual(hint.stringValue, "不补齐", "Dragging must update the actual inline export scope, not just the rendered markers")
        XCTAssertEqual(hoverSeekCount, 0, "Range dragging must not also invoke thumbnail scrubbing")
    }

    func testABWholeRangeMovementKeepsExactSpanAndClampsAtBothEnds() throws {
        var markers = ABMarkerState()
        XCTAssertTrue(markers.setRange(start: 7.9, length: 5, sourceDuration: 9.21))
        XCTAssertEqual(try XCTUnwrap(markers.pointA), 4.21, accuracy: 1e-12)
        XCTAssertEqual(markers.pointB, 9.21)
        let left = try XCTUnwrap(markers.moved(by: -100, sourceDuration: 9.21))
        XCTAssertEqual(left, ABMarkerState(pointA: 0, pointB: 5))
        let moved = try XCTUnwrap(left.moved(by: 1.234, sourceDuration: 9.21))
        let range = try XCTUnwrap(ABTrimExportPlan.timeRange(a: moved.pointA, b: moved.pointB, duration: 9.21))
        XCTAssertEqual(range.duration.seconds, 5, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(moved.pointB) - XCTUnwrap(moved.pointA), 5, accuracy: 1e-12)
        let original = markers
        XCTAssertFalse(markers.setRange(start: .nan, length: 5, sourceDuration: 9.21))
        XCTAssertFalse(markers.setRange(start: 0, length: 0, sourceDuration: 9.21))
        XCTAssertFalse(markers.setRange(start: 0, length: .infinity, sourceDuration: 9.21))
        XCTAssertEqual(markers, original)
        XCTAssertEqual(ABMarkerState(pointA: 1).moved(by: -2, sourceDuration: 9), ABMarkerState(pointA: 0, pointB: 8))
        XCTAssertTrue(markers.setRange(start: 3, length: 20, sourceDuration: 9.21))
        XCTAssertEqual(markers, ABMarkerState(pointA: 0, pointB: 9.21))
    }

    @MainActor
    func testTargetDurationCreatesMissingMarkersHonorsRateAndPadsOnlyMissingSource() throws {
        let sourceURL = URL(fileURLWithPath: "/tmp/duration-selection.mp4")
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: sourceURL, mediaKind: .video))
        let controller = PreviewController(url: sourceURL, mediaKind: .video, metadataInspector: nil)
        defer { controller.tearDown() }
        controller.loadViewIfNeeded()
        enterCrop(controller, plan: plan, duration: 9.21, size: CGSize(width: 1_280, height: 720))
        let target = try requiredView("inline-crop-target-duration", in: controller, as: NSTextField.self)
        let hint = try requiredView("inline-crop-duration-hint", in: controller, as: NSTextField.self)
        let statistics = try requiredView("inline-crop-raster", in: controller, as: NSTextField.self)
        func commit(_ value: String) {
            target.stringValue = value
            controller.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: target))
        }
        commit("5.00")
        XCTAssertTrue(statistics.stringValue.contains("A 0 秒"))
        XCTAssertTrue(statistics.stringValue.contains("B 5 秒"))
        XCTAssertEqual(hint.stringValue, "不补齐")
        // Reproduce the supplied screenshot: a lone B at 5.208 seconds.
        controller.handle(.clearAB)
        controller.updateMarkerB(at: 5.208)
        commit("5")
        XCTAssertTrue(statistics.stringValue.contains("A 0.208 秒"))
        XCTAssertTrue(statistics.stringValue.contains("B 5.208 秒"))
        XCTAssertTrue(statistics.stringValue.contains("区间 5 秒"))
        XCTAssertEqual(hint.stringValue, "不补齐")
        try XCTUnwrap(button(titled: "2×", in: controller.view)).performClick(nil)
        commit("2.5")
        XCTAssertTrue(statistics.stringValue.contains("区间 5 秒"), "At 2x, 2.5 output seconds requires 5 source seconds")
        XCTAssertEqual(hint.stringValue, "不补齐")
        commit("8")
        XCTAssertTrue(statistics.stringValue.contains("A 0 秒"))
        XCTAssertTrue(statistics.stringValue.contains("B 9.21 秒"))
        XCTAssertTrue(hint.stringValue.contains("3.395 秒"), "Only time beyond the full post-speed source needs padding")
        let previous = statistics.stringValue
        commit("invalid")
        XCTAssertEqual(statistics.stringValue, previous, "Invalid text must not replace the existing markers")
    }

    @MainActor
    func testInlineSingleEndpointUpdatesExportDurationStatisticsAndMovableRange() throws {
        let sourceURL = URL(fileURLWithPath: "/tmp/single-endpoint.mp4")
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: sourceURL, mediaKind: .video))
        let controller = preview(sourceURL, inspector: nil)
        enterCrop(controller, plan: plan, duration: 4, size: CGSize(width: 854, height: 480))
        controller.view.layoutSubtreeIfNeeded()
        let target = try requiredView("inline-crop-target-duration", in: controller, as: NSTextField.self)
        let hint = try requiredView("inline-crop-duration-hint", in: controller, as: NSTextField.self)
        let statistics = try requiredView("inline-crop-raster", in: controller, as: NSTextField.self)
        let timeLabel = try requiredView("preview-playback-time", in: controller, as: NSTextField.self)
        let timeline = try XCTUnwrap(firstDescendant(of: TimelineView.self, in: controller.view))
        XCTAssertNil(timeline.rangeDragHandleRect)
        controller.updateMarkerB(at: 2.52)
        XCTAssertEqual(target.stringValue, "2.52", "A lone B must shorten the actual export scope, not retain the full-duration default")
        XCTAssertEqual(hint.stringValue, "不补齐")
        XCTAssertTrue(statistics.stringValue.contains("A 0 秒  ·  B 2.52 秒  ·  区间 2.52 秒"))
        XCTAssertTrue(timeLabel.stringValue.contains("A 0 秒"))
        XCTAssertNotNil(timeline.rangeDragHandleRect)
        timeline.rangeDragStarted?()
        timeline.rangeDragChanged?(0.25)
        timeline.rangeDragEnded?()
        XCTAssertTrue(statistics.stringValue.contains("A 1 秒  ·  B 3.52 秒  ·  区间 2.52 秒"))
        XCTAssertEqual(target.stringValue, "2.52")
        XCTAssertEqual(hint.stringValue, "不补齐")
        controller.handle(.clearAB)
        XCTAssertEqual(target.stringValue, "4")
        XCTAssertNil(timeline.rangeDragHandleRect)
        controller.updateMarkerA(at: 1.5)
        XCTAssertEqual(target.stringValue, "2.5")
        XCTAssertTrue(statistics.stringValue.contains("A 1.5 秒  ·  B 4 秒  ·  区间 2.5 秒"))
        XCTAssertNotNil(timeline.rangeDragHandleRect)
        XCTAssertEqual(hint.stringValue, "不补齐")
        controller.handle(.clearAB)
        XCTAssertEqual(target.stringValue, "4")
        XCTAssertTrue(statistics.stringValue.contains("整段视频"))
    }
}
