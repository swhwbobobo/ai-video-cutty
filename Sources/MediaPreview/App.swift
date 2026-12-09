import AppKit
import AVKit
@preconcurrency import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Keeps one live preview session for each normalized local URL.  The AppKit
/// objects themselves remain owned by AppDelegate; this small registry is
/// intentionally independent so repeated launch/open callbacks can reuse an
/// existing preview instead of replacing it.
struct PreviewSessionRegistry<Value> {
    private var storage: [URL: Value] = [:]

    var count: Int { storage.count }
    var isEmpty: Bool { storage.isEmpty }
    var firstValue: Value? { storage.values.first }

    func firstValue(where matches: (Value) -> Bool) -> Value? {
        storage.values.first(where: matches)
    }

    func value(for url: URL) -> Value? {
        storage[normalizedKey(for: url)]
    }

    @discardableResult
    mutating func insert(_ value: Value, for url: URL) -> Bool {
        let key = normalizedKey(for: url)
        guard storage[key] == nil else { return false }
        storage[key] = value
        return true
    }

    mutating func removeFirstValue(where matches: (Value) -> Bool) -> Value? {
        guard let url = storage.first(where: { matches($0.value) })?.key else { return nil }
        return storage.removeValue(forKey: url)
    }

    private func normalizedKey(for url: URL) -> URL {
        url.isFileURL ? url.standardizedFileURL : url
    }
}

@MainActor
private struct PreviewSession {
    let panel: PreviewPanel
    let controller: PreviewController
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var previewSessions = PreviewSessionRegistry<PreviewSession>()
    // macOS can crash in _NSWindowTransformAnimation dealloc after native
    // closing one of several PreviewPanels. Retire, rather than close, panels
    // during normal use and retain the hidden NSWindow until process exit.
    private var retiredPreviewPanels: [PreviewPanel] = []
    private var nextPreviewCascadeIndex = 0
    private var keyEventMonitor: Any?
    private var idleTerminationWorkItem: DispatchWorkItem?
    private var settingsController: ShortcutSettingsWindowController?
    private var previewPanelClosePolicy = PreviewPanelClosePolicy()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        installMainMenu()
        guard let url = LaunchInput.mediaURL(from: CommandLine.arguments) else {
            scheduleIdleTermination()
            return
        }
        _ = openPreviewURLs([url])
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        _ = openPreviewURLs(urls)
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        openPreviewURLs([URL(fileURLWithPath: filename)])
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        _ = openPreviewURLs(filenames.map { URL(fileURLWithPath: $0) })
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag, let session = previewSessions.firstValue else { return true }
        cancelIdleTermination()
        bringPreviewToFront(session.panel)
        return true
    }

    /// Preview windows are panels, so AppKit's generic "last window" policy
    /// is not a reliable representation of live preview sessions.  Keep this
    /// Finder-service host alive until the user explicitly quits it; otherwise
    /// closing a front panel can terminate the process while another preview
    /// remains behind it.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        previewPanelClosePolicy.beginApplicationTermination()
        return .terminateNow
    }

    func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "AI Video Cutty")
        let settings = NSMenuItem(title: "设置…", action: #selector(showSettings(_:)), keyEquivalent: ",")
        settings.keyEquivalentModifierMask = [.command]
        settings.target = self
        appMenu.addItem(settings)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 AI Video Cutty", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        // Native save panels route Command-A/C/X/V through the application's
        // Edit menu, even though their text fields live outside PreviewPanel.
        // Nil targets let AppKit choose the focused field editor/responder.
        let editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    @objc private func showSettings(_ sender: Any?) {
        let controller = settingsController ?? ShortcutSettingsWindowController(store: .shared)
        settingsController = controller
        controller.showWindow(sender)
        controller.window?.makeKeyAndOrderFront(sender)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc(showMediaPreview:userData:error:)
    func showMediaPreview(_ pasteboard: NSPasteboard, userData _: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        cancelIdleTermination()
        guard let url = ServiceInput.firstRegularFileURL(from: pasteboard) else {
            error.pointee = "Select a media file in Finder." as NSString
            scheduleIdleTermination()
            return
        }
        guard presentPreview(for: url) else {
            error.pointee = "Select a supported local media file in Finder." as NSString
            if previewSessions.isEmpty { scheduleIdleTermination() }
            return
        }
    }

    @discardableResult
    private func openPreviewURLs(_ urls: [URL]) -> Bool {
        cancelIdleTermination()
        var openedAny = false
        for url in urls {
            openedAny = presentPreview(for: url) || openedAny
        }
        if !openedAny && previewSessions.isEmpty {
            scheduleIdleTermination()
        }
        return openedAny
    }

    @discardableResult
    private func presentPreview(for candidateURL: URL) -> Bool {
        guard let url = ServiceInput.firstRegularFileURL(from: [candidateURL])?.standardizedFileURL else { return false }
        if let session = previewSessions.value(for: url) {
            bringPreviewToFront(session.panel)
            return true
        }
        guard let mediaKind = MediaRoute.previewKind(for: url) else { return false }
        let visibleFrame = PreviewPanelLayout.selectedVisibleFrame(
            primaryScreen: NSScreen.screens.first?.visibleFrame,
            mainScreen: NSScreen.main?.visibleFrame
        )
        let panelSize = PreviewPanelLayout.size(for: visibleFrame.size)
        let controller = PreviewController(url: url, mediaKind: mediaKind)
        controller.onShowShortcutSettings = { [weak self] in self?.showSettings(nil) }
        let panel = PreviewPanel(contentRect: NSRect(origin: .zero, size: panelSize), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = PreviewPanel.releasesWhenClosed
        panel.animationBehavior = PreviewPanel.standardAnimationBehavior
        panel.titleVisibility = .hidden; panel.titlebarAppearsTransparent = true; panel.hidesOnDeactivate = false; panel.collectionBehavior = PreviewPanel.standardCollectionBehavior; panel.backgroundColor = .black
        panel.delegate = self; panel.contentViewController = controller
        placePreviewPanel(panel, in: visibleFrame, cascadeIndex: nextPreviewCascadeIndex)
        previewSessions.insert(PreviewSession(panel: panel, controller: controller), for: url)
        nextPreviewCascadeIndex += 1
        installKeyEventMonitor()
        bringPreviewToFront(panel)
        return true
    }

    private func placePreviewPanel(_ panel: PreviewPanel, in visibleFrame: NSRect, cascadeIndex: Int) {
        panel.setContentSize(PreviewPanelLayout.size(for: visibleFrame.size))
        panel.setFrame(
            PreviewPanelLayout.targetFrame(
                for: visibleFrame,
                windowFrameSize: panel.frame.size,
                cascadeIndex: cascadeIndex
            ),
            display: true,
            animate: false
        )
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let panel = sender as? PreviewPanel else { return true }
        guard !previewPanelClosePolicy.allowsNativeClose else { return true }
        retirePreviewPanel(panel)
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? PreviewPanel,
              let session = removePreviewSession(for: panel) else { return }
        session.controller.tearDown()
    }

    /// Do not call `close()` during normal preview use.  Hiding is sufficient
    /// for the user-visible result and avoids the AppKit close-animation
    /// deallocation crash seen when independently opened panels coexist.
    private func retirePreviewPanel(_ panel: PreviewPanel) {
        guard let session = removePreviewSession(for: panel) else { return }
        panel.orderOut(nil)
        session.controller.tearDown()
        panel.contentViewController = nil
        panel.delegate = nil
        retiredPreviewPanels.append(panel)
    }

    private func removePreviewSession(for panel: PreviewPanel) -> PreviewSession? {
        guard let session = previewSessions.removeFirstValue(where: { $0.panel === panel }) else { return nil }
        cancelIdleTermination()
        if previewSessions.isEmpty {
            nextPreviewCascadeIndex = 0
            removeKeyEventMonitor()
        }
        return session
    }

    private func installKeyEventMonitor() {
        guard keyEventMonitor == nil else { return }
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self, let session = self.previewSessionReceivingInput(event) else { return event }
            switch event.type {
            case .keyDown:
                if let command = PreviewKeyRouting.command(keyCode: event.keyCode, modifiers: event.modifierFlags) {
                    switch command {
                    case .close: self.retirePreviewPanel(session.panel)
                    default: session.controller.handle(command)
                    }
                    return nil
                }
                return session.controller.handlePlainArrowKeyDown(event) ? nil : event
            case .keyUp:
                return session.controller.handlePlainArrowKeyUp(event) ? nil : event
            default:
                return event
            }
        }
    }

    /// A local monitor also sees native sheets and the shortcut-settings window.
    /// Let any focused editable text control keep the normal responder chain,
    /// including the inline crop target-duration field.
    private func previewSessionReceivingInput(_ event: NSEvent) -> PreviewSession? {
        guard let panel = event.window as? PreviewPanel,
              let session = previewSessions.firstValue(where: { $0.panel === panel }),
              !PreviewTextInputFocus.yieldsToAppKit(firstResponder: panel.firstResponder) else { return nil }
        return session
    }

    private func bringPreviewToFront(_ panel: PreviewPanel) {
        NSApp.activate(ignoringOtherApps: true)
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        panel.makeKeyAndOrderFront(nil)
    }

    private func removeKeyEventMonitor() {
        if let keyEventMonitor {
            NSEvent.removeMonitor(keyEventMonitor)
            self.keyEventMonitor = nil
        }
    }

    private func scheduleIdleTermination() {
        cancelIdleTermination()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.previewSessions.isEmpty else { return }
            self.showSettings(nil)
        }
        idleTerminationWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: workItem)
    }

    private func cancelIdleTermination() {
        idleTerminationWorkItem?.cancel()
        idleTerminationWorkItem = nil
    }
}

enum PreviewPanelLayout {
    static let screenFraction: CGFloat = 0.68
    static let minimumSize = CGSize(width: 960, height: 680)
    static let screenMargin: CGFloat = 40
    static let cascadeStep = CGSize(width: 28, height: -28)
    static let fallbackVisibleFrame = NSRect(x: 0, y: 0, width: 960, height: 680)

    static func selectedVisibleFrame(
        primaryScreen: NSRect?,
        mainScreen: NSRect?,
        fallback: NSRect = fallbackVisibleFrame
    ) -> NSRect {
        primaryScreen ?? mainScreen ?? fallback
    }

    static func size(for visibleScreenSize: CGSize) -> CGSize {
        let maximumSize = CGSize(
            width: max(0, visibleScreenSize.width - 2 * screenMargin),
            height: max(0, visibleScreenSize.height - 2 * screenMargin)
        )
        let targetSize = CGSize(
            width: visibleScreenSize.width * screenFraction,
            height: visibleScreenSize.height * screenFraction
        )
        let canFitMinimum = maximumSize.width >= minimumSize.width && maximumSize.height >= minimumSize.height
        return CGSize(
            width: min(maximumSize.width, canFitMinimum ? max(targetSize.width, minimumSize.width) : targetSize.width),
            height: min(maximumSize.height, canFitMinimum ? max(targetSize.height, minimumSize.height) : targetSize.height)
        )
    }

    /// The first preview stays centered.  Later independent previews receive a
    /// small down-right offset so they are visibly distinct, without moving
    /// existing panels or allowing the new frame to leave the primary screen.
    static func targetFrame(for visibleFrame: NSRect, windowFrameSize: CGSize, cascadeIndex: Int = 0) -> NSRect {
        let centeredFrame = NSRect(
            x: visibleFrame.midX - windowFrameSize.width / 2,
            y: visibleFrame.midY - windowFrameSize.height / 2,
            width: windowFrameSize.width,
            height: windowFrameSize.height
        )
        guard cascadeIndex > 0 else { return centeredFrame }

        let stepCount = CGFloat(cascadeIndex)
        let cascadedFrame = centeredFrame.offsetBy(
            dx: cascadeStep.width * stepCount,
            dy: cascadeStep.height * stepCount
        )
        return clamped(cascadedFrame, to: visibleFrame)
    }

    private static func clamped(_ frame: NSRect, to visibleFrame: NSRect) -> NSRect {
        let maximumOriginX = max(visibleFrame.minX, visibleFrame.maxX - frame.width)
        let maximumOriginY = max(visibleFrame.minY, visibleFrame.maxY - frame.height)
        return NSRect(
            x: min(max(frame.minX, visibleFrame.minX), maximumOriginX),
            y: min(max(frame.minY, visibleFrame.minY), maximumOriginY),
            width: frame.width,
            height: frame.height
        )
    }
}

/// Native PreviewPanel closure is only safe once the process is terminating.
/// During normal use, `AppDelegate` retires the panel instead so AppKit never
/// enters its problematic close-animation disposal path.
struct PreviewPanelClosePolicy {
    private(set) var isApplicationTerminating = false

    var allowsNativeClose: Bool { isApplicationTerminating }

    mutating func beginApplicationTermination() {
        isApplicationTerminating = true
    }
}

@MainActor
enum PreviewContentLayout {
    @discardableResult
    static func constrainToContentWidth(_ view: NSView, in stack: NSStackView, priority: NSLayoutConstraint.Priority = .required) -> NSLayoutConstraint {
        let insetWidth = stack.edgeInsets.left + stack.edgeInsets.right
        let constraint = view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -insetWidth)
        constraint.priority = priority
        constraint.isActive = true
        return constraint
    }
}

enum LaunchInput {
    static func mediaURL(from arguments: [String]) -> URL? {
        guard let input = arguments.dropFirst().first(where: { !$0.isEmpty && !$0.hasPrefix("-psn_") }) else { return nil }
        if let url = URL(string: input), url.scheme != nil {
            guard ServiceInput.isLocalFileURL(url) else { return nil }
            return url.standardizedFileURL
        }
        return URL(fileURLWithPath: input).standardizedFileURL
    }
}

enum MediaKind: Equatable { case video, audio, image, unsupported }

extension MediaKind {
    var provisionalMetadataType: String {
        switch self {
        case .video: return "VIDEO"
        case .audio: return "AUDIO"
        case .image: return "IMAGE"
        case .unsupported: return "MEDIA"
        }
    }
}

enum MediaRoute {
    static func kind(for url: URL) -> MediaKind {
        guard url.isFileURL else { return .unsupported }
        let target = url.resolvingSymlinksInPath()
        let resourceType = (try? target.resourceValues(forKeys: [.typeIdentifierKey]).typeIdentifier).flatMap(UTType.init)
        return kind(for: resourceType ?? UTType(filenameExtension: url.pathExtension))
    }

    static func kind(for contentType: UTType?) -> MediaKind {
        guard let contentType else { return .unsupported }
        if contentType.conforms(to: .image) { return .image }
        if contentType.conforms(to: .audio) { return .audio }
        if contentType.conforms(to: .movie) || contentType.conforms(to: .audiovisualContent) { return .video }
        return .unsupported
    }

    static func preflight(kind: MediaKind, imageIsDecodable: @autoclosure () -> Bool) -> MediaKind? {
        switch kind {
        case .image: return imageIsDecodable() ? .image : nil
        case .video: return .video
        case .audio: return .audio
        case .unsupported: return imageIsDecodable() ? .image : nil
        }
    }

    static func previewKind(for url: URL) -> MediaKind? {
        preflight(kind: kind(for: url), imageIsDecodable: ImagePreview.canDecode(url: url))
    }
}

enum ShuttleDirection { case reverse, forward }

/// Timeline presentation is intentionally separate from metadata formatting:
/// it follows the actual video clock and shows a zero-based frame index when a
/// usable track rate is known. Audio retains a useful hundredths display.
enum PlaybackTimecode {
    static let maximumSensibleFrameRate = 240.0
    // This label changes during playback. Its fixed ASCII digits don't require
    // a locale-aware formatter on each update.
    private static let digits = (0...240).map { $0 < 10 ? "0\($0)" : String($0) }

    static func sanitizedFrameRate(_ candidate: Double?) -> Double? {
        guard let candidate, candidate.isFinite, candidate >= 1, candidate <= maximumSensibleFrameRate else { return nil }
        return candidate
    }

    static func estimatedFrameRate(nominal: Double?, minimumFrameDuration: Double?) -> Double? {
        if let nominal = sanitizedFrameRate(nominal) { return nominal }
        guard let minimumFrameDuration,
              minimumFrameDuration.isFinite,
              minimumFrameDuration > 0 else { return nil }
        return sanitizedFrameRate(1 / minimumFrameDuration)
    }

    static func string(time: Double, frameRate: Double?) -> String {
        let clampedTime = time.isFinite ? max(0, time) : 0
        guard let wholeSeconds = Int64(exactly: clampedTime.rounded(.down)) else { return "00:00.00" }
        let minutes = wholeSeconds / 60
        let seconds = wholeSeconds % 60
        let rate = sanitizedFrameRate(frameRate) ?? 100
        let whole = Double(wholeSeconds)
        let nearest = ((clampedTime - whole) * rate).rounded()
        // Compare against the encoded clock boundary in seconds. Multiplying
        // the fraction and rounding down makes e.g. frame 26 at 24 fps show 01.
        // For integral rates reconstruct the same rational as CMTime.seconds.
        let boundary = rate.rounded() == rate && whole * rate < 0x1p53
            ? (whole * rate + nearest) / rate : whole + nearest / rate
        let suffix = min(Int(rate.rounded()) - 1, max(0, Int(nearest) - (clampedTime < boundary ? 1 : 0)))
        let minuteText = minutes < digits.count ? digits[Int(minutes)] : String(minutes)
        return minuteText + ":" + digits[Int(seconds)] + "." + digits[suffix]
    }

    static func pair(current: Double, total: Double, frameRate: Double?) -> String {
        "\(string(time: current, frameRate: frameRate)) / \(string(time: total, frameRate: frameRate))"
    }
}

enum PlaybackMath {
    static let speedOrder: [Float] = [8, 4, 2, 1.5, 1.25, 1, 0.75, 0.5]

    static func jump(time: Double, duration: Double, fraction: Double) -> Double {
        max(0, min(max(0, duration), time + max(0, duration) * fraction))
    }

    static func nextShuttleRate(currentRate: Float, direction: ShuttleDirection) -> Float {
        let directionMultiplier: Float = direction == .forward ? 1 : -1
        let sameDirection = currentRate != 0 && (currentRate > 0) == (direction == .forward)
        let magnitude = sameDirection ? min(abs(currentRate) * 2, 8) : 1
        return directionMultiplier * magnitude
    }
}

enum PlaybackSpaceAction: Equatable {
    case togglePlayback
    case restartFromBeginning
}

/// Keeps the loop default and the special end-of-video Space behavior out of
/// the AVPlayer/UI layer, where both decisions are straightforward to test.
enum PlaybackLoopPolicy {
    static func defaultLoopEnabled(for mediaKind: MediaKind) -> Bool {
        mediaKind == .video
    }

    static func spaceAction(mediaKind: MediaKind, loopEnabled: Bool, playerRate: Float, currentTime: Double, duration: Double) -> PlaybackSpaceAction {
        guard mediaKind == .video,
              !loopEnabled,
              playerRate == 0,
              isAtRealEnd(currentTime: currentTime, duration: duration) else {
            return .togglePlayback
        }
        return .restartFromBeginning
    }

    private static func isAtRealEnd(currentTime: Double, duration: Double) -> Bool {
        guard currentTime.isFinite, duration.isFinite, duration > 0 else { return false }
        // AVPlayer may report the last video time one 600-timescale tick
        // before duration. This is still the completed playback position,
        // rather than a normal in-progress pause.
        return currentTime >= duration - 1.0 / Double(ABLoopExactSeekRequest.preferredTimescale)
    }
}


/// The entered unit is deliberately decimal MB, not MiB. `safeCapBytes` is
/// the hard exclusive ceiling checked before any temporary output is written.
struct ImageJPEGCompressionTarget: Equatable {
    static let decimalMegabyteBytes = 1_000_000
    static let minimumSafetyMarginBytes = 16 * 1024
    static let safetyFraction = 0.015

    let requestedBytes: Int
    let safetyMarginBytes: Int
    let safeCapBytes: Int

    init?(decimalMegabytes: Double) {
        let requested = decimalMegabytes * Double(Self.decimalMegabyteBytes)
        guard let bytes = Int(exactly: requested.rounded(.down)), bytes > 0 else { return nil }
        requestedBytes = bytes
        let preferredMargin = max(
            Int((Double(requestedBytes) * Self.safetyFraction).rounded(.up)),
            Self.minimumSafetyMarginBytes
        )
        // Tiny but valid requested caps cannot retain the complete preferred
        // margin. Preserve at least one byte of exclusive-cap headroom so the
        // compressor can deterministically reject impossible requests.
        safetyMarginBytes = min(preferredMargin, max(0, requestedBytes - 1))
        safeCapBytes = requestedBytes - safetyMarginBytes
    }

    var exactTargetDescription: String {
        "实际 JPEG 必须严格小于 \(safeCapBytes) bytes（输入上限 \(requestedBytes) bytes；安全余量 \(safetyMarginBytes) bytes；1 MB = 1,000,000 bytes）。"
    }
}


struct ABLoopExactSeekRequest: Equatable {
    static let preferredTimescale: CMTimeScale = 600

    let id = UUID()
    let targetSeconds: Double
    let resumeRate: Float

    var targetTime: CMTime {
        CMTime(seconds: targetSeconds, preferredTimescale: Self.preferredTimescale)
    }

    var tolerance: CMTime { .zero }
}

enum ABLoopExactSeekCommand: Equatable {
    case pauseAndSeek(ABLoopExactSeekRequest)
    case resume(Float)
}

/// Keeps A/B edits ordered. Once both markers exist, I and O can only expand
/// outward or shrink inward according to the playhead's position; they never
/// swap the endpoints or collapse the range.
struct ABMarkerState: Equatable {
    private(set) var pointA: Double?
    private(set) var pointB: Double?

    mutating func setA(at time: Double) -> Bool {
        guard time.isFinite, time >= 0 else { return false }
        if let pointB, time >= pointB || time == pointA { return false }
        self.pointA = time
        return true
    }

    mutating func setB(at time: Double) -> Bool {
        guard time.isFinite, time >= 0 else { return false }
        if let pointA, time <= pointA || time == pointB { return false }
        self.pointB = time
        return true
    }

    mutating func clear() {
        pointA = nil
        pointB = nil
    }

    /// Commit both endpoints together; clamping moves the interval, never
    /// shortens it at the source boundary. Only an overlong interval uses all
    /// available footage (the existing export-padding policy handles the rest).
    @discardableResult
    mutating func setRange(start: Double, length: Double, sourceDuration: Double) -> Bool {
        guard start.isFinite, length.isFinite, length > 0,
              sourceDuration.isFinite, sourceDuration > 0 else { return false }
        let span = min(length, sourceDuration)
        let a = max(0, min(start, sourceDuration - span))
        let b = min(sourceDuration, a + span)
        guard b > a else { return false }
        pointA = a
        pointB = b
        return true
    }

    /// A missing endpoint means the corresponding source boundary. Keep the
    /// stored markers explicit so subsequent I/O edits retain their intent.
    func resolvedRange(duration: Double) -> ClosedRange<Double>? {
        guard pointA != nil || pointB != nil,
              duration.isFinite, duration > 0 else { return nil }
        let a = pointA ?? 0
        let b = pointB ?? duration
        guard a.isFinite, b.isFinite, a >= 0, b > a, b <= duration else { return nil }
        return a...b
    }

    func moved(by offset: Double, sourceDuration: Double) -> ABMarkerState? {
        guard let range = resolvedRange(duration: sourceDuration) else { return nil }
        var result = self
        guard result.setRange(start: range.lowerBound + offset, length: range.upperBound - range.lowerBound, sourceDuration: sourceDuration) else { return nil }
        return result
    }

    func renderState(duration: Double) -> ABMarkerRenderState {
        guard duration.isFinite, duration > 0 else { return ABMarkerRenderState(a: nil, b: nil) }
        if let range = resolvedRange(duration: duration) {
            return ABMarkerRenderState(a: range.lowerBound / duration, b: range.upperBound / duration)
        }
        return ABMarkerRenderState(
            a: pointA.map { max(0, min(1, $0 / duration)) },
            b: pointB.map { max(0, min(1, $0 / duration)) }
        )
    }
}

/// Pure A/B export decisions kept separate from the save panel and AVFoundation
/// work so the range and suggested file name remain easy to test.
enum ABTrimExportPlan {
    static func timeRange(a: Double?, b: Double?, duration: Double) -> CMTimeRange? {
        guard let range = ABMarkerState(pointA: a, pointB: b).resolvedRange(duration: duration) else { return nil }
        let scale: CMTimeScale = 1_000_000_000
        let start = CMTime(seconds: range.lowerBound, preferredTimescale: scale)
        let end = CMTime(seconds: range.upperBound, preferredTimescale: scale)
        guard start.isNumeric, end.isNumeric, start.seconds >= 0, end > start,
              end.seconds <= duration + 1 / Double(scale) else { return nil }
        return CMTimeRange(start: start, end: end)
    }

    static func suggestedFilename(for sourceURL: URL, fileExtension: String) -> String {
        "\(sourceURL.deletingPathExtension().lastPathComponent)-AB剪辑.\(fileExtension)"
    }

    static func suggestedOutputURL(for sourceURL: URL, fileExtension: String) -> URL {
        sourceURL.deletingLastPathComponent().appendingPathComponent(suggestedFilename(for: sourceURL, fileExtension: fileExtension))
    }
}

/// A video export either uses the whole source or a validated ordered A/B
/// interval. A lone A selects through the source end; a lone B selects from
/// the source start. Only an entirely unmarked source is a full export.
enum VideoExportScope: Equatable {
    case full(sourceDuration: Double)
    case ab(CMTimeRange)

    static func resolve(a: Double?, b: Double?, sourceDuration: Double) -> VideoExportScope? {
        guard sourceDuration.isFinite, sourceDuration > 0 else { return nil }
        if a == nil, b == nil { return .full(sourceDuration: sourceDuration) }
        guard let range = ABTrimExportPlan.timeRange(a: a, b: b, duration: sourceDuration) else { return nil }
        return .ab(range)
    }

    var isAB: Bool {
        if case .ab = self { return true }
        return false
    }

    var sourceRange: CMTimeRange {
        switch self {
        case .full(let sourceDuration):
            return CMTimeRange(start: .zero, duration: CMTime(seconds: sourceDuration, preferredTimescale: 600))
        case .ab(let range):
            return range
        }
    }

    /// A full export must not inject seek/truncate flags. An A/B export limits
    /// source decoding before any output-duration-changing speed filter.
    var inputRange: CMTimeRange? {
        if case .ab(let range) = self { return range }
        return nil
    }

    var sourceDuration: Double { sourceRange.duration.seconds }

    func outputDuration(playbackRate: Double) -> Double {
        sourceDuration / FFmpegTrimExportPlan.normalizedPlaybackRate(playbackRate)
    }

    var chineseDescription: String {
        isAB ? "A-B 范围" : "整段视频"
    }
}

/// The user may require a short source (or selected A/B range) to meet a
/// platform's minimum duration.  Padding is measured after the selected
/// playback-rate conversion, so a 3-second A/B selection at 0.5× correctly
/// starts from a 6-second export rather than its 3-second source duration.
enum VideoExportBlackPaddingPlacement: Int, CaseIterable, Equatable {
    case head
    case headFreeze
    case tail

    var title: String {
        switch self {
        case .head: return "头补黑"
        case .headFreeze: return "头补首帧"
        case .tail: return "尾补黑"
        }
    }

    var chineseDescription: String {
        switch self {
        case .head: return "开头"
        case .headFreeze: return "开头"
        case .tail: return "结尾"
        }
    }

    var isFirstFrameFreeze: Bool {
        self == .headFreeze
    }
}

enum VideoExportDurationPaddingError: LocalizedError, Equatable {
    case invalidTarget
    case targetShorterThanExport(target: Double, current: Double)

    var errorDescription: String? {
        switch self {
        case .invalidTarget:
            return "目标时长必须是大于 0 的秒数。"
        case .targetShorterThanExport(_, let current):
            return "目标时长不能小于当前导出时长 \(VideoExportDurationPadding.displaySeconds(current)) 秒；不会自动裁短。"
        }
    }
}

/// A validated request to add pure-black frames or frozen leading frames and
/// matching silence around a video export. A target equal to the current
/// post-speed duration is a true no-op: it does not alter the FFmpeg filter
/// graph or force a shorter output.
struct VideoExportDurationPadding: Equatable {
    static let equalityTolerance = 0.001

    let baseDuration: Double
    let targetDuration: Double
    let placement: VideoExportBlackPaddingPlacement

    static func make(
        scope: VideoExportScope,
        playbackRate: Double,
        targetDuration: Double,
        placement: VideoExportBlackPaddingPlacement
    ) throws -> VideoExportDurationPadding {
        let baseDuration = scope.outputDuration(playbackRate: playbackRate)
        guard targetDuration.isFinite, targetDuration > 0 else {
            throw VideoExportDurationPaddingError.invalidTarget
        }
        guard baseDuration.isFinite, baseDuration > 0 else {
            throw VideoExportDurationPaddingError.invalidTarget
        }
        guard targetDuration + equalityTolerance >= baseDuration else {
            throw VideoExportDurationPaddingError.targetShorterThanExport(target: targetDuration, current: baseDuration)
        }
        return VideoExportDurationPadding(
            baseDuration: baseDuration,
            targetDuration: abs(targetDuration - baseDuration) <= equalityTolerance ? baseDuration : targetDuration,
            placement: placement
        )
    }

    var paddingDuration: Double { max(0, targetDuration - baseDuration) }
    var hasPadding: Bool { paddingDuration > Self.equalityTolerance }

    /// Must run after rotate/mirror/crop and speed, so generated black frames
    /// or a cloned first frame exactly match the final raster and duration the
    /// user sees at export.
    var videoFilter: String? {
        guard hasPadding else { return nil }
        let seconds = Self.ffmpegSeconds(paddingDuration)
        switch placement {
        case .head:
            return "tpad=start_duration=\(seconds):start_mode=add:color=black"
        case .headFreeze:
            return "tpad=start_duration=\(seconds):start_mode=clone"
        case .tail:
            return "tpad=stop_duration=\(seconds):stop_mode=add:color=black"
        }
    }

    /// Head padding needs actual leading silence, so it delays real audio
    /// after tempo conversion. Tail padding deliberately does not synthesize
    /// an audio tail: FFmpeg 8 can deadlock when `tpad` and `apad` are
    /// combined. The audio stream simply ends with the real segment while the
    /// black video continues, which players render as silence.
    var audioFilter: String? {
        guard hasPadding else { return nil }
        switch placement {
        case .head, .headFreeze:
            return "adelay=\(Self.ffmpegMilliseconds(paddingDuration)):all=1"
        case .tail:
            return nil
        }
    }

    static func displaySeconds(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0" }
        var text = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), seconds)
        while text.last == "0" { text.removeLast() }
        if text.last == "." { text.removeLast() }
        return text
    }

    private static func ffmpegSeconds(_ seconds: Double) -> String {
        String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), seconds)
    }

    private static func ffmpegMilliseconds(_ seconds: Double) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), seconds * 1_000)
    }
}

enum VideoExportButtonPolicy {
    static func isEnabled(
        mediaKind: MediaKind,
        isBusy: Bool,
        inlineCropActive: Bool,
        videoScope: VideoExportScope?,
        audioRange: CMTimeRange?
    ) -> Bool {
        guard !isBusy, !inlineCropActive else { return false }
        switch mediaKind {
        case .video: return videoScope != nil
        case .audio: return audioRange != nil
        case .image, .unsupported: return false
        }
    }
}

enum MediaDurationResolution {
    static func preferred(itemDuration: Double?, loadedDuration: Double?) -> Double? {
        for candidate in [itemDuration, loadedDuration] {
            guard let candidate, candidate.isFinite, candidate > 0 else { continue }
            return candidate
        }
        return nil
    }
}


/// Resolution presets are intentionally independent from the crop preset. A
/// named `p` value always refers to the *short* output side so the same choice
/// works for landscape, portrait, square, and free-form crops.
enum VideoExportResolutionPreset: Int, CaseIterable, Equatable {
    case original
    case p2160
    case p1440
    case p1080
    case p720
    case custom

    var title: String {
        switch self {
        case .original: return "原尺寸"
        case .p2160: return "2160p"
        case .p1440: return "1440p"
        case .p1080: return "1080p"
        case .p720: return "720p"
        case .custom: return "自定义"
        }
    }

    var requestedShortSide: Int? {
        switch self {
        case .original, .custom: return nil
        case .p2160: return 2_160
        case .p1440: return 1_440
        case .p1080: return 1_080
        case .p720: return 720
        }
    }
}

enum VideoExportDimensionAxis: Equatable {
    case width
    case height
}

enum VideoExportFramingMode: Int, CaseIterable, Equatable {
    case crop
    case fitCanvas

    var title: String {
        switch self {
        case .crop: return "裁切"
        case .fitCanvas: return "适应画布"
        }
    }
}

/// FFmpeg's yuv420p encoder requires an even raster. Keeping this explicit
/// prevents UI values, the scale filter, and size-budget maths from drifting.
struct VideoExportDimensions: Equatable {
    let width: Int
    let height: Int

    init?(width: Int, height: Int) {
        guard (2...Int(Int32.max)).contains(width), (2...Int(Int32.max)).contains(height),
              width.isMultiple(of: 2), height.isMultiple(of: 2) else { return nil }
        self.width = width
        self.height = height
    }

    var aspectRatio: Double { Double(width) / Double(height) }

    // FFmpeg accepts signed 32-bit raster dimensions. Reject an impossible
    // raster before converting the user's numbers or calculating a scale.
    static func even(width: Double, height: Double) -> Self? {
        guard let w = Int32(exactly: width.rounded(.down)),
              let h = Int32(exactly: height.rounded(.down)) else { return nil }
        return Self(width: Int(w - w % 2), height: Int(h - h % 2))
    }

    /// Smallest even raster that covers the output while preserving the source aspect.
    /// The largest numerator is a product of two signed-32-bit dimensions, within Int64.
    func scaledToFill(_ output: Self) -> Self? {
        func ceilEven(_ numerator: Int64, over denominator: Int) -> Int {
            let divisor = 2 * Int64(denominator)
            return Int((numerator + divisor - 1) / divisor * 2)
        }
        let scaledWidth = ceilEven(Int64(width) * Int64(output.height), over: height)
        let scaledHeight = ceilEven(Int64(height) * Int64(output.width), over: width)
        return Self(width: max(output.width, scaledWidth), height: max(output.height, scaledHeight))
    }

    static func constrained(axis: VideoExportDimensionAxis, length: Double, ratio: Double,
                            rounding: FloatingPointRoundingRule = .down) -> Self? {
        switch axis {
        case .width: return even(width: length, height: (length / ratio).rounded(rounding))
        case .height: return even(width: (length * ratio).rounded(rounding), height: length)
        }
    }

    static func output(preset: VideoExportResolutionPreset, original: Self, ratio: Double,
                       customRatio: Double, customWidth: Int?, customHeight: Int?,
                       rounding: FloatingPointRoundingRule) throws -> Self {
        if let shortSide = preset.requestedShortSide {
            guard let size = constrained(axis: ratio >= 1 ? .height : .width, length: Double(shortSide),
                                         ratio: ratio, rounding: rounding) else {
                throw VideoExportResolutionError.unavailableInputSize
            }
            return size
        }
        guard preset == .custom else { return original }
        guard let customWidth, let customHeight,
              let size = even(width: Double(customWidth), height: Double(customHeight)) else {
            throw VideoExportResolutionError.invalidCustomDimensions
        }
        guard abs(size.aspectRatio - customRatio) / customRatio <= 0.01 else {
            throw VideoExportResolutionError.customAspectRatioMismatch
        }
        return size
    }

    var size: CGSize { CGSize(width: width, height: height) }
    var shortSide: Int { min(width, height) }
    var description: String { "\(width)×\(height)" }
}

enum VideoExportResolutionError: LocalizedError, Equatable {
    case unavailableInputSize
    case invalidCustomDimensions
    case customAspectRatioMismatch
    case scaledRasterTooLarge

    var errorDescription: String? {
        switch self {
        case .unavailableInputSize:
            return "无法读取裁切后的输出尺寸。"
        case .invalidCustomDimensions:
            return "自定义宽高必须是至少 2 像素的有效数值。"
        case .scaledRasterTooLarge:
            return "填满画布所需的放大尺寸过大，请缩小输出画布。"
        case .customAspectRatioMismatch:
            return "自定义宽高必须保持当前裁切画幅比例。"
        }
    }
}

/// Output resolution is a canvas: preserve source pixels, center-crop overflow
/// and pad unused space. It never silently caps a requested canvas size.
struct VideoExportResolutionPlan: Equatable {
    let preset: VideoExportResolutionPreset
    let inputDimensions: VideoExportDimensions
    let outputDimensions: VideoExportDimensions
    fileprivate var scaledDimensions: VideoExportDimensions? = nil
    var scalesContent: Bool { scaledDimensions != nil }
    var contentDimensions: VideoExportDimensions { scaledDimensions ?? inputDimensions }

    var contentScale: CGSize {
        CGSize(width: CGFloat(contentDimensions.width) / CGFloat(inputDimensions.width), height: CGFloat(contentDimensions.height) / CGFloat(inputDimensions.height))
    }

    var requiresScaling: Bool { inputDimensions != outputDimensions }

    var ffmpegFilter: String? {
        guard requiresScaling else { return nil }
        if scalesContent {
            let content = contentDimensions
            return "scale=w=\(content.width):h=\(content.height):flags=lanczos,crop=w=\(outputDimensions.width):h=\(outputDimensions.height):x=(iw-ow)/2:y=(ih-oh)/2:exact=1,setsar=1"
        }
        let width = min(inputDimensions.width, outputDimensions.width)
        let height = min(inputDimensions.height, outputDimensions.height)
        return "crop=w=\(width):h=\(height):x=\((inputDimensions.width - width) / 2):y=\((inputDimensions.height - height) / 2):exact=1,pad=w=\(outputDimensions.width):h=\(outputDimensions.height):x=(ow-iw)/2:y=(oh-ih)/2:color=black,setsar=1"
    }

    static func make(
        inputSize: CGSize,
        preset: VideoExportResolutionPreset,
        customWidth: Int? = nil,
        customHeight: Int? = nil,
        aspectRatio: CGFloat? = nil,
        scalesContent: Bool = false
    ) throws -> VideoExportResolutionPlan {
        guard let input = VideoExportDimensions.even(width: inputSize.width, height: inputSize.height) else {
            throw VideoExportResolutionError.unavailableInputSize
        }
        let output = try VideoExportDimensions.output(
            preset: preset, original: input, ratio: aspectRatio ?? input.aspectRatio,
            customRatio: input.aspectRatio, customWidth: customWidth, customHeight: customHeight, rounding: .toNearestOrAwayFromZero
        )
        var plan = VideoExportResolutionPlan(preset: preset, inputDimensions: input, outputDimensions: output)
        if scalesContent {
            guard let scaled = input.scaledToFill(output) else { throw VideoExportResolutionError.scaledRasterTooLarge }
            plan.scaledDimensions = scaled
        }
        return plan
    }

    /// Linked custom canvas dimensions retain the selected ratio and may be
    /// larger or smaller than the source raster.
    static func lockedCustomDimensions(
        inputSize: CGSize,
        editedAxis: VideoExportDimensionAxis,
        requested: Int
    ) -> VideoExportDimensions? {
        guard requested >= 2,
              let input = VideoExportDimensions.even(width: inputSize.width, height: inputSize.height) else { return nil }
        let length = Double(requested - requested % 2)
        // Multiply before dividing to preserve integer-ratio rounding at exact pixel boundaries.
        switch editedAxis {
        case .width:
            return .even(width: length, height: Double(input.height) * length / Double(input.width))
        case .height:
            return .even(width: Double(input.width) * length / Double(input.height), height: length)
        }
    }
}

/// Fits the complete post-rotation source inside a target-aspect canvas and
/// fills the unused area with black. Enlarging the source is opt-in.
struct VideoCanvasFitPlan: Equatable {
    let preset: VideoExportResolutionPreset
    let sourceDimensions: VideoExportDimensions
    let outputDimensions: VideoExportDimensions
    var allowUpscaling = false

    var contentDimensions: VideoExportDimensions {
        let fitFactor = min(Double(outputDimensions.width) / Double(sourceDimensions.width), Double(outputDimensions.height) / Double(sourceDimensions.height))
        let factor = allowUpscaling ? fitFactor : min(1, fitFactor)
        return VideoExportDimensions.even(width: max(2, Double(sourceDimensions.width) * factor),
                                          height: max(2, Double(sourceDimensions.height) * factor))!
    }

    var ffmpegFilter: String? {
        guard sourceDimensions != outputDimensions else { return nil }
        let content = contentDimensions
        let scale = content == sourceDimensions ? "" : "scale=w=\(content.width):h=\(content.height):flags=lanczos,"
        return "\(scale)pad=w=\(outputDimensions.width):h=\(outputDimensions.height):x=(ow-iw)/2:y=(oh-ih)/2:color=black,setsar=1"
    }

    static func make(
        sourceSize: CGSize,
        aspectRatio: CGFloat,
        preset: VideoExportResolutionPreset,
        customWidth: Int? = nil,
        customHeight: Int? = nil,
        allowUpscaling: Bool = false
    ) throws -> VideoCanvasFitPlan {
        guard let source = VideoExportDimensions.even(width: sourceSize.width, height: sourceSize.height),
              aspectRatio.isFinite, aspectRatio > 0 else { throw VideoExportResolutionError.unavailableInputSize }
        let limitedByHeight = source.aspectRatio > aspectRatio
        guard let original = VideoExportDimensions.constrained(
            axis: limitedByHeight ? .height : .width, length: Double(limitedByHeight ? source.height : source.width),
            ratio: aspectRatio
        ) else { throw VideoExportResolutionError.unavailableInputSize }
        let requested = try VideoExportDimensions.output(
            preset: preset, original: original, ratio: aspectRatio, customRatio: aspectRatio,
            customWidth: customWidth, customHeight: customHeight, rounding: .down
        )
        return VideoCanvasFitPlan(preset: preset, sourceDimensions: source, outputDimensions: requested, allowUpscaling: allowUpscaling)
    }

    static func lockedCustomDimensions(
        sourceSize: CGSize,
        aspectRatio: CGFloat,
        editedAxis: VideoExportDimensionAxis,
        requested: Int
    ) -> VideoExportDimensions? {
        guard requested >= 2, aspectRatio.isFinite, aspectRatio > 0,
              sourceSize.width > 0, sourceSize.height > 0 else { return nil }
        return VideoExportDimensions.constrained(axis: editedAxis, length: Double(requested), ratio: aspectRatio)
    }
}

enum VideoTargetSizeExportPlanError: LocalizedError, Equatable {
    case invalidMegabytes
    case targetTooSmall(targetBytes: Int64, minimumBytes: Int64, duration: Double, audioBitrate: Int)

    var errorDescription: String? {
        switch self {
        case .invalidMegabytes:
            return "目标大小必须是正的十进制 MB 数值。"
        case let .targetTooSmall(targetBytes, minimumBytes, duration, audioBitrate):
            let target = VideoTargetSizeExportPlan.displayMegabytes(targetBytes)
            let minimum = VideoTargetSizeExportPlan.displayMegabytes(minimumBytes)
            let audio = audioBitrate > 0 ? "（含 AAC 音频）" : ""
            return "目标大小过小：\(target) MB 无法容纳 \(VideoExportDurationPadding.displaySeconds(duration)) 秒视频\(audio)。请提高到至少 \(minimum) MB。"
        }
    }
}

/// A conservative two-pass bitrate budget. The public target is a strict byte
/// cap; the initial estimate reserves muxing overhead and additional headroom,
/// then the runner verifies the finished file and retries at a lower bitrate
/// if a particular encoder/container overshoots it.
struct VideoTargetSizeExportPlan: Equatable {
    static let bytesPerDecimalMegabyte: Int64 = 1_000_000
    static let safetyFraction = 0.965
    static let containerReserveBytes: Int64 = 64_000
    static let targetAudioBitrate = 128_000
    static let minimumVideoBitrate = 96_000
    // FFmpeg's VBV buffer size is a signed 32-bit integer, in bits.
    static let maximumVideoBitrate = Int(Int32.max) / 2
    static let maximumAttempts = 3

    let targetBytes: Int64
    let safeTargetBytes: Int64
    let duration: Double
    let audioBitrate: Int
    let initialVideoBitrate: Int

    static func make(decimalMegabytes: Double, duration: Double, sourceHasAudio: Bool) throws -> VideoTargetSizeExportPlan {
        let bytes = decimalMegabytes * Double(bytesPerDecimalMegabyte)
        guard let targetBytes = Int64(exactly: bytes.rounded(.down)), targetBytes > 0,
              duration.isFinite, duration > 0 else { throw VideoTargetSizeExportPlanError.invalidMegabytes }
        let audioBitrate = sourceHasAudio ? targetAudioBitrate : 0
        let minimumPayload = (Double(minimumVideoBitrate + audioBitrate) * duration / 8).rounded(.up)
        let minimumTarget = ((minimumPayload + Double(containerReserveBytes)) / safetyFraction).rounded(.up)
        guard let minimumTargetBytes = Int64(exactly: minimumTarget) else { throw VideoTargetSizeExportPlanError.invalidMegabytes }
        let safeTargetBytes = max(1, Int64((Double(targetBytes) * safetyFraction).rounded(.down)) - containerReserveBytes)
        let bitrate = (Double(safeTargetBytes) * 8 / duration).rounded(.down)
        let videoBitrate = Int(min(bitrate - Double(audioBitrate), Double(maximumVideoBitrate)))
        guard targetBytes >= minimumTargetBytes, videoBitrate >= minimumVideoBitrate else {
            throw VideoTargetSizeExportPlanError.targetTooSmall(
                targetBytes: targetBytes,
                minimumBytes: minimumTargetBytes,
                duration: duration,
                audioBitrate: audioBitrate
            )
        }
        return VideoTargetSizeExportPlan(
            targetBytes: targetBytes,
            safeTargetBytes: safeTargetBytes,
            duration: duration,
            audioBitrate: audioBitrate,
            initialVideoBitrate: videoBitrate
        )
    }

    func isWithinTarget(actualBytes: Int64) -> Bool {
        // The advertised cap remains strictly below the user's decimal MB
        // target so equal-byte output still receives a smaller retry.
        actualBytes >= 0 && actualBytes < targetBytes
    }

    func retryVideoBitrate(current: Int, actualBytes: Int64) -> Int? {
        guard actualBytes >= targetBytes, current > Self.minimumVideoBitrate else { return nil }
        let proportional = Double(targetBytes) / Double(actualBytes)
        let factor = min(0.90, max(0.10, proportional * 0.92))
        let next = max(Self.minimumVideoBitrate, Int((Double(current) * factor).rounded(.down)))
        return next < current ? next : nil
    }

    var targetDescription: String { "严格小于 \(Self.displayMegabytes(targetBytes)) MB" }

    static func displayMegabytes(_ bytes: Int64) -> String {
        VideoExportDurationPadding.displaySeconds(Double(bytes) / Double(bytesPerDecimalMegabyte))
    }
}


/// Serializes loop seeks so a periodic observer cannot start a second seek
/// before the first exact seek has reached its completion callback.
struct ABLoopExactSeekCoordinator {
    private var pendingRequest: ABLoopExactSeekRequest?

    var isSeeking: Bool { pendingRequest != nil }

    mutating func begin(targetSeconds: Double, resumeRate: Float) -> ABLoopExactSeekCommand? {
        guard pendingRequest == nil else { return nil }
        let request = ABLoopExactSeekRequest(targetSeconds: targetSeconds, resumeRate: resumeRate)
        pendingRequest = request
        return .pauseAndSeek(request)
    }

    mutating func finish(_ request: ABLoopExactSeekRequest, completed: Bool) -> ABLoopExactSeekCommand? {
        guard pendingRequest?.id == request.id else { return nil }
        pendingRequest = nil
        guard completed, request.resumeRate != 0 else { return nil }
        return .resume(request.resumeRate)
    }

    /// Returns whether there was an A/B seek to cancel. Keeping this separate
    /// from ordinary player seeks avoids cancelling a just-issued jump or
    /// hover seek when no A/B loop operation is in flight.
    @discardableResult
    mutating func cancel() -> Bool {
        guard pendingRequest != nil else { return false }
        pendingRequest = nil
        return true
    }
}


@main
enum MediaPreviewMain {
    @MainActor
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--cutty-prores-index" {
            exit(NativePassthroughTrim.proresIndex(arguments: Array(CommandLine.arguments.dropFirst(2))))
        }
        if CommandLine.arguments.dropFirst().first == "--cutty-native-trim" {
            exit(NativePassthroughTrim.run(arguments: Array(CommandLine.arguments.dropFirst(2))))
        }
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}

final class PreviewPanel: NSWindow {
    /// Use AppKit's ordinary Spaces management for every independent preview.
    /// In particular, a preview must not opt into the special primary-fullscreen
    /// transform path while other preview panels can exist.
    static let standardCollectionBehavior: NSWindow.CollectionBehavior = [.managed]
    static let standardAnimationBehavior: NSWindow.AnimationBehavior = .none
    static let releasesWhenClosed = false

    override var canBecomeKey: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if PreviewTextInputFocus.isSelectAll(event),
           PreviewTextInputFocus.selectAll(firstResponder: firstResponder) {
            return true
        }
        if PreviewTextInputFocus.isReturn(event),
           let controller = contentViewController as? PreviewController,
           controller.commitInlineTargetDurationEditing(firstResponder: firstResponder) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown,
           let controller = contentViewController as? PreviewController {
            let point = event.locationInWindow
            if event.clickCount == 2, controller.selectInlineTargetDurationForDoubleClick(at: point) { return }
            if event.clickCount == 1, controller.focusInlineDurationUnit(at: point) { return }
            controller.commitInlineTargetDurationEditingIfClickOutside(point)
        }
        if event.type == .leftMouseDown,
           event.clickCount == 2,
           isTitlebarBackgroundClick(at: event.locationInWindow) {
            performZoom(nil)
            return
        }
        super.sendEvent(event)
    }

    func isTitlebarBackgroundClick(at point: NSPoint) -> Bool {
        guard styleMask.contains(.titled), point.y >= contentLayoutRect.maxY,
              point.y < frame.height, point.x >= 0, point.x < frame.width else { return false }
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        return !buttons.compactMap { standardWindowButton($0) }.contains {
            $0.convert($0.bounds, to: nil).contains(point)
        }
    }
}

extension String {
    /// Parses user-entered decimal text, accepting locale commas as decimal points.
    var parsedDecimalDouble: Double? {
        let raw = trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard !raw.isEmpty, let value = Double(raw), value.isFinite else { return nil }
        return value
    }
}

@MainActor
extension NSButton {
    func applyToggleStyle(active: Bool) {
        state = active ? .on : .off
        bezelColor = active ? .systemBlue : .darkGray
        contentTintColor = .white
    }
}
