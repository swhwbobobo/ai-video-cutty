import AppKit
import AVKit
@preconcurrency import AVFoundation
import UniformTypeIdentifiers

@MainActor
final class PreviewController: NSViewController, NSTextFieldDelegate {
    let url: URL
    let mediaKind: MediaKind
    let metadataInspector: MediaMetadataInspector?
    let player = AVPlayer()
    let videoSurface = ZoomablePlayerSurface()
    var playerView: AVPlayerView { videoSurface.playerView }
    let imageSurface = ZoomableImageSurface()
    var imageView: NSImageView { imageSurface.imageView }

    let metadataStack = NSStackView(axis: .vertical, spacing: 2, distribution: .fill)
    let row1 = NSStackView(axis: .horizontal, spacing: 12, distribution: .fillProportionally)
    let row2 = NSStackView(axis: .horizontal, spacing: 12, distribution: .fillProportionally)
    let mediaRow = NSStackView(axis: .horizontal, spacing: 12, distribution: .fill)
    let leftControlRail = NSStackView(axis: .horizontal, spacing: 12, distribution: .fill)
    let rightControlRail = NSStackView(axis: .vertical, spacing: 0, alignment: .trailing, distribution: .fill)
    let volumeStack = NSStackView(axis: .vertical, spacing: 8, distribution: .fill)
    let displayTransformStack = NSStackView(axis: .vertical, spacing: 8, distribution: .fill)
    let speedStack = NSStackView(axis: .vertical, spacing: 2, distribution: .fill)
    let inlineCropTopRow = NSStackView(axis: .horizontal, spacing: 5, distribution: .fill)
    let inlineCropBottomRow = NSStackView(axis: .horizontal, spacing: 8, distribution: .fill)
    let topActionStack = NSStackView(axis: .horizontal, spacing: 6)

    let rotateCounterclockwiseButton = NSButton()
    let rotateClockwiseButton = NSButton()
    let mirrorButton = NSButton()
    let videoScreenshotButton = NSButton()
    let timeline = TimelineView()
    let timeLabel = NSTextField(labelWithString: "")
    let inlineCropOverlay = CropEditorView()
    let inlineCropRasterLabel = NSTextField(labelWithString: "")
    let inlineCropResolutionControl = NSPopUpButton(frame: .zero, pullsDown: false)
    let inlineCropOutputWidthField = NSTextField(string: "")
    let inlineCropOutputSizeSeparator = NSTextField(labelWithString: "×")
    let inlineCropOutputHeightField = NSTextField(string: "")
    let inlineCropTargetDurationField = NSTextField(string: "")
    let inlineCropTargetFileSizeField = NSTextField(string: "")
    let inlineCropDurationHintLabel = NSTextField(labelWithString: "")
    let inlineDurationUnit = NSTextField(labelWithString: "秒")
    let inlineCropScaleContentButton = NSButton(checkboxWithTitle: "缩放画面", target: nil, action: nil)
    let inlineCropMuteExportButton = NSButton(checkboxWithTitle: "静音导出", target: nil, action: nil)
    let loopButton = NSButton()
    let trimExportButton = NSButton()
    let audioExportButton = NSButton()
    let trimExportStatus = NSTextField(labelWithString: "")
    let trimExportProgress = NSProgressIndicator()
    let cancelExportButton = NSButton()
    let muteButton = NSButton()
    let volumeControl = VerticalVolumeControl()
    let filenameLabel = NSTextField(wrappingLabelWithString: "")

    lazy var inlineFramingModeControl = NSSegmentedControl(
        choices: VideoExportFramingMode.self, selected: .crop, title: \.title,
        width: { $0 == .fitCanvas ? 74 : 48 }, target: self, action: #selector(changeInlineFramingMode(_:))
    )
    lazy var inlineCropPaddingPlacementControl = NSSegmentedControl(
        choices: VideoExportBlackPaddingPlacement.self, selected: .tail, title: \.title,
        width: { $0.isFirstFrameFreeze ? 68 : 52 }, target: self, action: #selector(changeInlineCropDurationOptions(_:))
    )

    // Playback, timeline & media loading state
    var thumbnailSource: (asset: AVAsset, duration: Double, displaySize: CGSize)?
    var imageGenerator: AVAssetImageGenerator?
    var timeObserver: Any?
    var endObserver: NSObjectProtocol?
    var hoverWorkItem: DispatchWorkItem?
    var waveformExtraction: WaveformExtraction?
    var timelineRangeDragOrigin: (markers: ABMarkerState, duration: Double)?
    var pendingHoverFraction: Double?
    var hoverActive = false
    var hoverRate: Float = 0
    var oldMuted = false
    var chosenForwardRate: Float = 1
    var shuttleRate: Float = 0
    var plainArrowShuttleKeyCode: UInt16?
    var plainArrowRestoreRate: Float?
    var lastAudibleVolume: Float = 1
    var markers = ABMarkerState()
    var loopEnabled: Bool
    var loopSeekCoordinator = ABLoopExactSeekCoordinator()
    var speedButtons: [NSButton] = []
    var videoSurfaceMinimumHeightConstraint: NSLayoutConstraint?
    var nominalVideoFrameRate: Double?
    var resolvedMediaDuration: Double?

    // Metadata state
    var metadataRowHeightConstraints: [NSLayoutConstraint] = []
    var metadataHeightConstraint: NSLayoutConstraint?
    var metadataProgression: MetadataProgression
    var metadataInspectionToken = MetadataInspectionToken()
    var nativeMetadataTask: Task<Void, Never>?
    var imageLoadPending = false

    // Inline crop & export state
    var ffmpegExportProcess: FFmpegExportRunning?
    var isPreparingExport = false
    var activeExportIsAudio = false
    var isCancellingExport = false
    var sourcePreservationSummary: String?
    lazy var windowFrameIndex = SmartTrimInvocation.makeWindowFrameIndex()
    var cachedInlineStatistics: (markers: ABMarkerState, duration: Double, text: String)?
    var exportPreparationTask: Task<Void, Never>?
    weak var exportSavePanel: NSSavePanel?
    weak var activeDestination: MediaExportDestination?

    var inlineCropSession: CropEditorSession?
    var inlineCropContext: InlineVideoCropExportContext?
    var inlineCropSourceDuration: Double?
    var inlinePresetControls: CropPresetControls?
    var inlineFitPreset: VideoCropPreset = .original
    var inlineCropTargetDurationWasEdited = false
    var isSynchronizingInlineCropTargetDuration = false
    var isSynchronizingInlineCropResolution = false
    var inlineCropLastEditedOutputAxis: VideoExportDimensionAxis = .width
    var savedVideoCropSelection: VideoCropSelection?

    // Image editing & video screenshot state
    var imageCropEditor: CropEditorSheetController?
    var savedImageCropSelection: VideoCropSelection?
    var imageSourceCGImage: CGImage?
    var imageSourceType: CFString?
    var imageSourceProperties: [CFString: Any]?
    var videoScreenshotGenerator: AVAssetImageGenerator?
    var videoScreenshotCommitToken: VideoFrameScreenshotCommitToken?
    var videoScreenshotCaptureGate = VideoFrameScreenshotCaptureGate()

    var onShowShortcutSettings: (() -> Void)?


    init(url: URL, mediaKind: MediaKind, metadataInspector: MediaMetadataInspector? = .live) {
        let resourceValues = try? url.resourceValues(forKeys: [.fileSizeKey])
        let fileSize = resourceValues?.fileSize.map(Int64.init)
        self.url = url
        self.mediaKind = mediaKind
        self.metadataInspector = metadataInspector
        self.metadataProgression = MetadataProgression(
            provisional: MetadataProgression.provisional(
                fileExtension: url.pathExtension,
                fallbackType: mediaKind.provisionalMetadataType,
                fileSize: fileSize
            )
        )
        self.loopEnabled = PlaybackLoopPolicy.defaultLoopEnabled(for: mediaKind)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }
    override func loadView() { view = NSView() }
    override func viewDidLoad() { super.viewDidLoad(); configureUI(); loadMedia() }
    override func viewDidAppear() { super.viewDidAppear(); beginPendingImageLoad() }

    private func configureUI() {
        let root = NSStackView(axis: .vertical, spacing: 8, distribution: .fill)
        root.identifier = NSUserInterfaceItemIdentifier("preview-root")
        root.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14); root.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(root)
        NSLayoutConstraint.activate([root.leadingAnchor.constraint(equalTo: view.leadingAnchor), root.trailingAnchor.constraint(equalTo: view.trailingAnchor), root.topAnchor.constraint(equalTo: view.topAnchor), root.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        configureTopActions()
        metadataStack.identifier = NSUserInterfaceItemIdentifier("preview-metadata-stack")
        metadataStack.setContentHuggingPriority(.required, for: .vertical)
        metadataStack.setContentCompressionResistancePriority(.required, for: .vertical)
        [(row1, "preview-metadata-row-1"), (row2, "preview-metadata-row-2")].forEach { row, identifier in
            row.identifier = NSUserInterfaceItemIdentifier(identifier)
            row.setContentHuggingPriority(.required, for: .vertical)
            row.setContentCompressionResistancePriority(.required, for: .vertical)
            row.isHidden = true
            metadataStack.addArrangedSubview(row)
        }
        root.addArrangedSubview(metadataStack)
        setMetadata(metadataProgression.metadata)
        switch mediaKind {
        case .image:
            imageView.imageScaling = .scaleProportionallyUpOrDown; imageView.imageAlignment = .alignCenter
            configureImageUI(in: root)
        case .video, .audio:
            configureVideoUI(in: root)
        case .unsupported:
            break
        }
    }

    private func configureTopActions() {
        topActionStack.translatesAutoresizingMaskIntoConstraints = false
        let manualButton = NSButton(title: "使用说明", target: self, action: #selector(showUsageManual(_:)))
        let shortcutButton = NSButton(title: "快捷键设置", target: self, action: #selector(showShortcutSettings(_:)))
        for button in [manualButton, shortcutButton] {
            button.controlSize = .small
            button.font = .systemFont(ofSize: 12, weight: .medium)
            button.bezelStyle = .texturedRounded
            topActionStack.addArrangedSubview(button)
        }
        view.addSubview(topActionStack)
        // Reserve the native traffic-light area while keeping these actions in
        // the window's upper-left corner without changing the playback layout.
        NSLayoutConstraint.activate([
            topActionStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 84),
            topActionStack.topAnchor.constraint(equalTo: view.topAnchor, constant: 8)
        ])
        filenameLabel.stringValue = url.lastPathComponent
        filenameLabel.toolTip = url.lastPathComponent
        filenameLabel.alignment = .right
        filenameLabel.font = .systemFont(ofSize: 12, weight: .medium)
        filenameLabel.textColor = .secondaryLabelColor
        filenameLabel.maximumNumberOfLines = 2
        filenameLabel.lineBreakMode = .byTruncatingTail
        filenameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        filenameLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(filenameLabel)
        NSLayoutConstraint.activate([
            filenameLabel.leadingAnchor.constraint(greaterThanOrEqualTo: topActionStack.trailingAnchor, constant: 20),
            filenameLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            filenameLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            filenameLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 260)
        ])
    }

    private func addMediaRow(to root: NSStackView, surface: NSView, left: NSView, right: NSView) {
        mediaRow.setContentHuggingPriority(mediaKind == .image ? .defaultLow : .init(rawValue: 1), for: .vertical)
        mediaRow.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            surface.setContentHuggingPriority(.defaultLow, for: axis)
            surface.setContentCompressionResistancePriority(.defaultLow, for: axis)
        }
        let minimum = surface.heightAnchor.constraint(greaterThanOrEqualToConstant: 430)
        minimum.isActive = true
        [left, surface, right].forEach(mediaRow.addArrangedSubview)
        root.addArrangedSubview(mediaRow)
        PreviewContentLayout.constrainToContentWidth(mediaRow, in: root)
        // The zoomable surface claims its entire bounds for gestures. Give overlapping controls the first hit.
        mediaRow.addSubview(left, positioned: .above, relativeTo: surface)
        if mediaKind != .image {
            videoSurfaceMinimumHeightConstraint = minimum
            left.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true
        }
        if mediaKind == .video {
            NSLayoutConstraint.activate([
                surface.topAnchor.constraint(equalTo: mediaRow.topAnchor),
                surface.bottomAnchor.constraint(equalTo: mediaRow.bottomAnchor)
            ])
        }
    }

    private func configureVideoUI(in root: NSStackView) {
        mediaRow.identifier = NSUserInterfaceItemIdentifier("preview-media-row")
        videoSurface.onSingleClick = { [weak self] in self?.handle(.togglePlayback) }
        if mediaKind == .video { configureInlineCropControls() }
        configureVideoControlRails()
        configureVolumeStack()
        leftControlRail.addArrangedSubview(volumeStack)
        if mediaKind == .video {
            configureDisplayTransformStack()
            leftControlRail.addArrangedSubview(displayTransformStack)
        }
        for (index, rate) in PlaybackMath.speedOrder.enumerated() {
            let button = transportButton(title: speedTitle(rate), action: #selector(selectSpeed(_:)))
            button.tag = index
            speedStack.addArrangedSubview(button); speedButtons.append(button)
        }
        configureTransportButton(loopButton, title: "循环", action: #selector(toggleLoop(_:))); speedStack.addArrangedSubview(loopButton)
        speedStack.addArrangedSubview(transportButton(title: "清除 A-B", action: #selector(clearAB(_:))))
        configureTransportButton(trimExportButton, title: "裁切导出…", action: #selector(beginTrimExport(_:)), width: 96); trimExportButton.isEnabled = false; speedStack.addArrangedSubview(trimExportButton)
        configureTransportButton(audioExportButton, title: "导出音频…", action: #selector(beginAudioExport(_:)), width: 96); speedStack.addArrangedSubview(audioExportButton)
        trimExportProgress.isIndeterminate = false; trimExportProgress.minValue = 0; trimExportProgress.maxValue = 100; trimExportProgress.doubleValue = 0; trimExportProgress.controlSize = .small; trimExportProgress.isHidden = true; trimExportProgress.widthAnchor.constraint(equalToConstant: 96).isActive = true; trimExportProgress.heightAnchor.constraint(equalToConstant: 8).isActive = true; speedStack.addArrangedSubview(trimExportProgress)
        trimExportStatus.isHidden = true
        trimExportStatus.identifier = NSUserInterfaceItemIdentifier("preview-export-status")
        trimExportStatus.alignment = .center; trimExportStatus.font = VideoExportStatusPresentation.statusFont(isSuccessfulCompletion: false); trimExportStatus.textColor = VideoExportStatusPresentation.statusTextColor(isSuccessfulCompletion: false); trimExportStatus.usesSingleLineMode = false; trimExportStatus.maximumNumberOfLines = 0; trimExportStatus.preferredMaxLayoutWidth = 96; trimExportStatus.lineBreakMode = .byCharWrapping; trimExportStatus.widthAnchor.constraint(equalToConstant: 96).isActive = true; speedStack.addArrangedSubview(trimExportStatus)
        configureTransportButton(cancelExportButton, title: "取消导出", action: #selector(cancelExport(_:)), width: 96); cancelExportButton.isHidden = true; speedStack.addArrangedSubview(cancelExportButton)
        rightControlRail.addArrangedSubview(speedStack)
        if mediaKind == .video {
            root.addArrangedSubview(inlineCropTopRow)
            PreviewContentLayout.constrainToContentWidth(inlineCropTopRow, in: root, priority: .defaultLow)
        }
        addMediaRow(to: root, surface: videoSurface, left: leftControlRail, right: rightControlRail)
        timeLabel.identifier = NSUserInterfaceItemIdentifier("preview-playback-time")
        timeLabel.alignment = .center; timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); timeLabel.textColor = .systemBlue; timeLabel.stringValue = PlaybackTimecode.pair(current: 0, total: 0, frameRate: nil); timeLabel.setContentHuggingPriority(.required, for: .vertical); timeLabel.setContentCompressionResistancePriority(.required, for: .vertical); root.addArrangedSubview(timeLabel)
        if mediaKind == .video {
            root.addArrangedSubview(inlineCropBottomRow)
            PreviewContentLayout.constrainToContentWidth(inlineCropBottomRow, in: root, priority: .defaultLow)
        }
        root.addArrangedSubview(timeline); timeline.heightAnchor.constraint(equalToConstant: 76).isActive = true
        timeline.thumbnailGeometryChanged = { [weak self] in self?.refreshThumbnails() }
        PreviewContentLayout.constrainToContentWidth(timeline, in: root)
        timeline.hoverStarted = { [weak self] in self?.beginHover() }; timeline.hoverEnded = { [weak self] in self?.endHover() }; timeline.hoverChanged = { [weak self] fraction in self?.scheduleHover(fraction) }
        timeline.rangeDragStarted = { [weak self] in self?.beginTimelineRangeDrag() }
        timeline.rangeDragChanged = { [weak self] offset in self?.moveTimelineRange(by: offset) }
        timeline.rangeDragEnded = { [weak self] in self?.timelineRangeDragOrigin = nil }
        updateSpeedButtons()
    }


    private func beginTimelineRangeDrag() {
        guard !isExporting, let duration = preferredMediaDuration ?? inlineCropSourceDuration else { return }
        cancelPendingHover()
        beginHover()
        timelineRangeDragOrigin = (markers, duration)
    }

    private func moveTimelineRange(by fraction: Double) {
        guard !isExporting, let origin = timelineRangeDragOrigin,
              let shifted = origin.markers.moved(by: fraction * origin.duration, sourceDuration: origin.duration) else { return }
        markers = shifted
        cancelLoopSeek()
        updateABMarkers()
        if let a = markers.pointA {
            player.seek(to: CMTime(seconds: a, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            timeline.playheadFraction = a / origin.duration
            updatePlaybackTimeLabel(current: a, duration: origin.duration)
        }
    }


    private func configureVideoControlRails() {
        leftControlRail.identifier = NSUserInterfaceItemIdentifier("preview-left-control-rail")
        rightControlRail.identifier = NSUserInterfaceItemIdentifier("preview-right-control-rail")
        for rail in [leftControlRail, rightControlRail] {
            rail.setContentHuggingPriority(.required, for: .horizontal)
            rail.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
    }

    private func configureImageUI(in root: NSStackView) {
        configureDisplayTransformStack()
        let actions = NSStackView(axis: .vertical, spacing: 8, distribution: .fill)
        for (title, selector) in [("裁切保存…", #selector(beginImageCropSave(_:))),
                                  ("转 JPG", #selector(beginImageJPEGConversion(_:))),
                                  ("压缩图片…", #selector(beginImageJPEGCompression(_:)))] {
            actions.addArrangedSubview(transportButton(title: title, action: selector, width: 96))
        }
        addMediaRow(to: root, surface: imageSurface, left: displayTransformStack, right: actions)
    }

    private func configureVolumeStack() {
        lastAudibleVolume = max(player.volume, 0)
        volumeControl.value = player.volume
        volumeControl.valueChanged = { [weak self] value in self?.setVolume(value) }
        volumeControl.widthAnchor.constraint(equalToConstant: 42).isActive = true
        volumeControl.heightAnchor.constraint(equalToConstant: 270).isActive = true
        volumeStack.addArrangedSubview(volumeControl)
        configureTransportButton(muteButton, title: "静音", action: #selector(toggleMute(_:)), width: 64)
        volumeStack.addArrangedSubview(muteButton)
        let restartButton = transportButton(title: "↶ 开头", action: #selector(restart(_:)), width: 76)
        volumeStack.addArrangedSubview(restartButton)
    }

    private func configureDisplayTransformStack() {
        let controls = [
            (rotateCounterclockwiseButton, "逆90°", "rotate.left", #selector(rotateCounterclockwise(_:))),
            (rotateClockwiseButton, "顺90°", "rotate.right", #selector(rotateClockwise(_:))),
            (mirrorButton, "镜像", "arrow.left.and.right", #selector(toggleMirror(_:)))
        ]
        for (button, title, symbol, action) in controls {
            if mediaKind == .video {
                configureCompactSymbolButton(button, title: title, symbolName: symbol, action: action)
            } else {
                configureTransportButton(button, title: title, action: action, width: 64)
            }
            displayTransformStack.addArrangedSubview(button)
        }
        if mediaKind == .video {
            configureCompactSymbolButton(videoScreenshotButton, title: "截图", symbolName: "camera", action: #selector(captureVideoScreenshot(_:)))
            displayTransformStack.addArrangedSubview(videoScreenshotButton)
            updateVideoScreenshotButton()
        }
        updateDisplayTransformControls()
    }

    private func speedTitle(_ rate: Float) -> String { rate.rounded() == rate ? "\(Int(rate))×" : "\(rate)×" }
    private func transportButton(title: String, action: Selector, width: CGFloat = 82) -> NSButton { let button = NSButton(); configureTransportButton(button, title: title, action: action, width: width); return button }
    private func configureTransportButton(_ button: NSButton, title: String, action: Selector, width: CGFloat = 82) { button.title = title; button.target = self; button.action = action; button.font = .systemFont(ofSize: 14, weight: .semibold); button.bezelStyle = .rounded; button.alignment = .center; button.widthAnchor.constraint(equalToConstant: width).isActive = true; button.heightAnchor.constraint(equalToConstant: 40).isActive = true; button.contentTintColor = .white; button.bezelColor = .darkGray }
    private func configureCompactSymbolButton(_ button: NSButton, title: String, symbolName: String, action: Selector) {
        button.target = self
        button.action = action
        button.font = .systemFont(ofSize: 12, weight: .semibold)
        button.bezelStyle = .smallSquare
        button.alignment = .center
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 46).isActive = true
        // smallSquare contributes one point above and below its alignment rect,
        // so this produces a physical 46×46 button frame.
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        button.contentTintColor = .white
        button.bezelColor = .darkGray
        button.imageScaling = .scaleProportionallyDown
        button.toolTip = title
        button.setAccessibilityLabel(title)
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
            button.title = ""
            button.image = image
            button.imagePosition = .imageOnly
        } else {
            // System Symbols are available on the supported OS, but retain a
            // short, readable action name if a symbol is ever unavailable.
            button.title = title
            button.image = nil
            button.imagePosition = .noImage
        }
    }

    @objc private func selectSpeed(_ sender: NSButton) {
        cancelLoopSeek()
        let rate = PlaybackMath.speedOrder[sender.tag]
        chosenForwardRate = rate; shuttleRate = 0; play(at: rate)
    }
    @objc private func restart(_ sender: Any?) { handle(.restart) }
    @objc private func toggleMute(_ sender: Any?) { handle(.mute) }
    @objc private func toggleLoop(_ sender: Any?) { handle(.toggleLoop) }
    @objc private func clearAB(_ sender: Any?) { handle(.clearAB) }
    @objc private func rotateCounterclockwise(_ sender: Any?) { updateDisplayTransform { $0.rotate(by: -1) } }
    @objc private func rotateClockwise(_ sender: Any?) { updateDisplayTransform { $0.rotate(by: 1) } }
    @objc private func captureVideoScreenshot(_ sender: Any?) { beginVideoScreenshotCapture() }
    @objc private func toggleMirror(_ sender: Any?) {
        updateDisplayTransform { $0.toggleMirror() }
    }

    private func updateDisplayTransform(_ change: (inout VideoDisplayTransform) -> Void) {
        guard inlineCropSession == nil, mediaKind == .video || mediaKind == .image else { return }
        let surface: ZoomableMediaSurface = mediaKind == .image ? imageSurface : videoSurface
        var transform = surface.displayTransform
        change(&transform)
        surface.setDisplayTransform(transform)
        updateDisplayTransformControls()
    }

    private func updateDisplayTransformControls() {
        let transform = mediaKind == .image ? imageSurface.displayTransform : videoSurface.displayTransform
        mirrorButton.applyToggleStyle(active: transform.isMirrored)
        if mediaKind == .video {
            rotateCounterclockwiseButton.toolTip = "逆90°"
            rotateClockwiseButton.toolTip = "顺90°"
            mirrorButton.toolTip = "镜像"
        } else {
            let degrees = transform.quarterTurnsClockwise * 90
            let stateDescription = degrees == 0 ? "原始方向" : "顺时针 \(degrees)°"
            rotateCounterclockwiseButton.toolTip = "当前：\(stateDescription)；每次逆时针旋转 90°"
            rotateClockwiseButton.toolTip = "当前：\(stateDescription)；每次顺时针旋转 90°"
            mirrorButton.toolTip = transform.isMirrored ? "已镜像；再次点击关闭" : "左右镜像"
        }
    }


    private func setVolume(_ requestedVolume: Float) {
        let volume = Float(VolumeControlMath.clamped(CGFloat(requestedVolume)))
        player.volume = volume
        volumeControl.value = volume
        if volume > 0 { lastAudibleVolume = volume }
        // An explicit volume gesture takes precedence over a previous mute
        // state; otherwise the bar and audible state disagree.
        if player.isMuted { player.isMuted = false }
        updateSpeedButtons()
    }

    private func toggleMutedState() {
        if player.isMuted {
            let restored = lastAudibleVolume > 0 ? lastAudibleVolume : 1
            player.volume = restored
            volumeControl.value = restored
            player.isMuted = false
        } else {
            if player.volume > 0 { lastAudibleVolume = player.volume }
            player.isMuted = true
            // Do not discard the remembered audio level: only the visible
            // level is zero while muted, so unmute can restore it exactly.
            volumeControl.value = 0
        }
        updateSpeedButtons()
    }

    @objc private func showUsageManual(_ sender: Any?) {
        guard let manualURL = UsageManualLocator.manualURL() else { return }
        NSWorkspace.shared.open(manualURL)
    }
    @objc private func showShortcutSettings(_ sender: Any?) { onShowShortcutSettings?() }

    private func loadMedia() {
        guard mediaKind != .image else { imageLoadPending = true; return }
        let item = AVPlayerItem(url: url); player.replaceCurrentItem(with: item); player.seek(to: .zero); playerView.player = player
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            // The observer is explicitly delivered on the main queue. Do not
            // enqueue it again: a stale end event could otherwise run after a
            // newer exact seek and restart the loop a second time.
            MainActor.assumeIsolated { self?.loopAtEnd() }
        }
        let interval = CMTime(seconds: 1.0 / 60.0, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            // This callback already runs on the main queue. Processing it in
            // place prevents a backlog of old playhead values from repeatedly
            // requesting exact loop seeks after the player has been rewound.
            MainActor.assumeIsolated { self?.updatePlayback(time) }
        }
        beginMetadataInspection()
        if mediaKind == .audio { startWaveformExtraction() }
        Task { [weak self] in
            guard let self, let currentItem = self.player.currentItem else { return }
            guard let duration = try? await currentItem.asset.load(.duration), self.player.currentItem === currentItem else { return }
            if let loadedDuration = MediaDurationResolution.preferred(itemDuration: nil, loadedDuration: duration.seconds) {
                self.resolvedMediaDuration = loadedDuration
            }
            if self.mediaKind == .video {
                var displaySize = CGSize.zero
                if let track = try? await currentItem.asset.loadTracks(withMediaType: .video).first {
                    if let size = try? await track.load(.naturalSize), let transform = try? await track.load(.preferredTransform) {
                        displaySize = VideoDisplayTransform.preferredDisplaySize(naturalSize: size, preferredTransform: transform)
                    }
                    let nominal = try? await track.load(.nominalFrameRate)
                    let minimumDuration = try? await track.load(.minFrameDuration)
                    self.nominalVideoFrameRate = PlaybackTimecode.estimatedFrameRate(
                        nominal: nominal.map(Double.init),
                        minimumFrameDuration: minimumDuration.map(\.seconds)
                    )
                }
                guard self.player.currentItem === currentItem else { return }
                self.thumbnailSource = (currentItem.asset, duration.seconds, displaySize)
                self.refreshThumbnails()
            }
            self.updatePlaybackTimeLabel(current: self.player.currentTime().seconds, duration: duration.seconds)
            self.updateABMarkers()
        }
    }

    private func startWaveformExtraction() {
        let extraction = WaveformExtraction(); waveformExtraction = extraction
        let mediaURL = url
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let values = WaveformReader.extract(url: mediaURL, cancellation: extraction)
            DispatchQueue.main.async {
                guard let self, self.waveformExtraction === extraction, let values else { return }
                self.timeline.setWaveform(values)
            }
        }
    }

    private func loadImage() {
        guard let preview = ImagePreview.load(url: url) else { return }
        imageView.image = preview.image
        applyMetadataUpdates(metadataProgression.receiveNative(preview.metadata))
        imageSourceCGImage = preview.raster
        imageSourceType = preview.type
        imageSourceProperties = preview.properties
    }

    private func beginPendingImageLoad() {
        guard imageLoadPending else { return }
        imageLoadPending = false
        loadImage()
    }

    private func beginMetadataInspection() {
        guard let metadataInspector else { return }
        let mediaURL = url
        nativeMetadataTask?.cancel()
        let token = metadataInspectionToken.begin()
        nativeMetadataTask = Task { [weak self, mediaURL, token] in
            let metadata = await metadataInspector.inspectNative(mediaURL)
            guard !Task.isCancelled, let self, self.metadataInspectionToken.accepts(token), self.url == mediaURL else { return }
            self.applyMetadataUpdates(self.metadataProgression.receiveNative(metadata))
        }
        metadataInspector.inspectEnriched(mediaURL) { [weak self, mediaURL, token] result in
            Task { @MainActor [weak self] in
                guard let self, self.metadataInspectionToken.accepts(token), self.url == mediaURL else { return }
                self.applyMetadataUpdates(self.metadataProgression.receiveFFprobe(result))
            }
        }
    }

    private func applyMetadataUpdates(_ updates: [MediaMetadataUpdate]) {
        for update in updates { setMetadata(update.metadata) }
    }

    private func setMetadata(_ metadata: MediaMetadata) { setMetadataRows(metadata.row1, metadata.row2) }
    func setMetadataRows(_ firstRow: [String], _ secondRow: [String]) {
        setRow(row1, values: firstRow)
        setRow(row2, values: secondRow)
        updateMetadataLayout()
    }
    private func setRow(_ row: NSStackView, values: [String]) {
        row.arrangedSubviews.forEach { row.removeArrangedSubview($0); $0.removeFromSuperview() }
        for value in values { let field = NSTextField(labelWithString: value); field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); field.textColor = .secondaryLabelColor; row.addArrangedSubview(field) }
        row.isHidden = values.isEmpty
    }
    private func updateMetadataLayout() {
        metadataRowHeightConstraints.forEach { $0.isActive = false }
        metadataHeightConstraint?.isActive = false
        let rows = [row1, row2]
        let rowHeights = rows.map { row -> CGFloat in
            guard !row.isHidden else { return 0 }
            return ceil(row.fittingSize.height)
        }
        metadataRowHeightConstraints = zip(rows, rowHeights).map { row, height in
            let constraint = row.heightAnchor.constraint(equalToConstant: height)
            constraint.isActive = true
            return constraint
        }
        let visibleRowCount = rowHeights.filter { $0 > 0 }.count
        let metadataHeight = rowHeights.reduce(0, +) + (visibleRowCount > 1 ? metadataStack.spacing * CGFloat(visibleRowCount - 1) : 0)
        let heightConstraint = metadataStack.heightAnchor.constraint(equalToConstant: metadataHeight)
        heightConstraint.isActive = true
        metadataHeightConstraint = heightConstraint
    }

    private func refreshThumbnails() {
        guard let (asset, duration, size) = thumbnailSource, duration.isFinite, duration > 0 else { return }
        let cell = timeline.thumbnailCellPixels
        guard cell.width > 0, cell.height > 0 else { return }
        let target = ThumbnailCropMath.rasterSize(source: size, cellPixels: cell)
        if let old = imageGenerator {
            if old.maximumSize == .zero || (old.maximumSize.width >= target.width && old.maximumSize.height >= target.height) { return }
            old.cancelAllCGImageGeneration()
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = target
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        imageGenerator = generator
        let count = TimelineView.thumbnailCount
        let times = (0..<count).map { NSValue(time: CMTime(seconds: duration * (Double($0) + 0.5) / Double(count), preferredTimescale: 1_000_000_000)) }
        generator.generateCGImagesAsynchronously(forTimes: times) { [weak self] requested, image, _, _, _ in
            guard let image else { return }
            let index = min(count - 1, max(0, Int(requested.seconds / duration * Double(count))))
            DispatchQueue.main.async { [weak self] in
                guard let self, self.imageGenerator === generator else { return }
                self.timeline.setImage(NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height)), at: index)
            }
        }
    }

    private func updatePlayback(_ time: CMTime) {
        guard !hoverActive, let item = player.currentItem else { return }
        let duration = item.duration.seconds; guard duration.isFinite, duration > 0 else { return }
        guard !loopSeekCoordinator.isSeeking else { return }
        if loopEnabled, player.rate != 0, let target = ABLoopMath.restartTarget(time: time.seconds, a: markers.pointA, b: markers.pointB, duration: duration) {
            let resumeRate = player.rate
            performExactLoopSeek(to: target, resumeRate: resumeRate)
            return
        }
        timeline.playheadFraction = time.seconds / duration
        updatePlaybackTimeLabel(current: time.seconds, duration: duration)
    }
    private func beginHover() { guard !hoverActive else { return }; cancelLoopSeek(); hoverActive = true; hoverRate = player.rate; oldMuted = player.isMuted; player.pause(); player.isMuted = true }
    private func endHover() {
        guard hoverActive else { return }
        cancelPendingHover()
        hoverActive = false
        player.isMuted = oldMuted
        if hoverRate != 0 { play(at: hoverRate, updatesChosenForwardRate: false) }
    }

    private func cancelPendingHover() {
        hoverWorkItem?.cancel()
        hoverWorkItem = nil
        pendingHoverFraction = nil
    }

    private func scheduleHover(_ fraction: Double) {
        guard hoverActive else { return }
        pendingHoverFraction = fraction
        guard hoverWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, let latest = self.pendingHoverFraction else { return }
            self.hoverWorkItem = nil
            self.pendingHoverFraction = nil
            self.seekForHover(latest)
        }
        hoverWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30.0, execute: work)
    }
    private func seekForHover(_ fraction: Double) {
        guard hoverActive, let item = player.currentItem else { return }; let duration = item.duration.seconds; guard duration.isFinite else { return }
        let seconds = TimelineMath.time(fraction: fraction, duration: duration); player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero); timeline.playheadFraction = fraction; updatePlaybackTimeLabel(current: seconds, duration: duration)
    }

    func updatePlaybackTimeLabel(current: Double, duration: Double) {
        let frameRate = mediaKind == .video ? nominalVideoFrameRate : nil
        var text = PlaybackTimecode.pair(current: current, total: duration, frameRate: frameRate)
        if inlineCropSession != nil {
            text += "  ·  \(inlineABStatisticsDescription(includeUnset: true))"
        }
        timeLabel.stringValue = text
    }

    @discardableResult
    func handlePlainArrowKeyDown(_ event: NSEvent) -> Bool {
        guard mediaKind != .image,
              let action = PreviewArrowRouting.keyDownAction(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags,
                playerRate: player.rate
              ) else { return false }
        switch action {
        case .stepFrame(let count):
            guard mediaKind == .video else { return false }
            cancelLoopSeek()
            // AVPlayerItem performs a decoded-frame step while paused, instead
            // of approximating a frame duration through a time seek.
            player.currentItem?.step(byCount: count)
            updateSpeedButtons()
            return true
        case .startShuttle(let direction):
            guard mediaKind == .video else { return false }
            if plainArrowShuttleKeyCode != nil { return true } // key-repeat or another held arrow
            cancelLoopSeek()
            plainArrowShuttleKeyCode = event.keyCode
            plainArrowRestoreRate = chosenForwardRate
            let rate: Float = direction == .forward ? PreviewArrowRouting.shuttleRate : -PreviewArrowRouting.shuttleRate
            shuttleRate = rate
            if rate < 0, player.currentItem?.canPlayReverse != true {
                player.pause()
            } else {
                // This temporary shuttle must not replace the user's selected
                // normal forward speed, which is restored on matching key-up.
                play(at: rate, updatesChosenForwardRate: false)
            }
            updateSpeedButtons()
            return true
        case .adjustVolume(let delta):
            setVolume(PreviewArrowRouting.adjustedVolume(current: player.volume, by: delta))
            return true
        case .restoreForwardPlayback:
            return false
        }
    }

    @discardableResult
    func handlePlainArrowKeyUp(_ event: NSEvent) -> Bool {
        guard PreviewArrowRouting.keyUpAction(keyCode: event.keyCode, modifiers: event.modifierFlags) == .restoreForwardPlayback,
              plainArrowShuttleKeyCode == event.keyCode,
              let restoreRate = plainArrowRestoreRate else { return false }
        plainArrowShuttleKeyCode = nil
        plainArrowRestoreRate = nil
        shuttleRate = 0
        play(at: restoreRate, updatesChosenForwardRate: false)
        return true
    }

    func handle(_ command: PreviewKeyCommand) {
        if mediaKind == .image {
            if command == .zoomReset { imageSurface.resetZoom() }
            return
        }
        switch command {
        case .togglePlayback:
            shuttleRate = 0
            if loopSeekCoordinator.isSeeking { cancelLoopSeek(); player.pause() }
            else {
                switch PlaybackLoopPolicy.spaceAction(
                    mediaKind: mediaKind,
                    loopEnabled: loopEnabled,
                    playerRate: player.rate,
                    currentTime: player.currentTime().seconds,
                    duration: player.currentItem?.duration.seconds ?? .nan
                ) {
                case .restartFromBeginning:
                    restartPlayback()
                case .togglePlayback:
                    player.rate == 0 ? play(at: chosenForwardRate) : player.pause()
                }
            }
        case .jump(let fraction):
            jump(by: fraction)
        case .jumpToA:
            jump(toMarker: markers.pointA)
        case .jumpToB:
            jump(toMarker: markers.pointB)
        case .shuttle(let direction):
            cancelLoopSeek()
            let rate = PlaybackMath.nextShuttleRate(currentRate: shuttleRate, direction: direction)
            shuttleRate = rate
            if rate < 0, player.currentItem?.canPlayReverse != true {
                player.pause()
                shuttleRate = 0
            } else {
                // J/K/L-style shuttle is transient transport, not an export
                // speed selection. Preserve the last explicit rate button.
                play(at: rate, updatesChosenForwardRate: false)
            }
        case .pause:
            cancelLoopSeek(); player.pause(); shuttleRate = 0
        case .setA:
            updateMarkerA(at: player.currentTime().seconds)
        case .setB:
            updateMarkerB(at: player.currentTime().seconds)
        case .restart:
            restartPlayback()
        case .toggleLoop:
            loopEnabled.toggle()
            if !loopEnabled { cancelLoopSeek() }
        case .clearAB:
            markers.clear(); cancelLoopSeek(); updateABMarkers()
        case .mute:
            toggleMutedState()
        case .zoomReset:
            videoSurface.resetZoom()
        case .close:
            break
        }
        updateSpeedButtons()
    }

    private func jump(by fraction: Double) {
        guard let item = player.currentItem else { return }
        let duration = item.duration.seconds; guard duration.isFinite, duration > 0 else { return }
        let target = PlaybackMath.jump(time: player.currentTime().seconds, duration: duration, fraction: fraction)
        jump(to: target)
    }

    private func jump(toMarker marker: Double?) {
        guard let marker else { return }
        jump(to: marker)
    }

    private func jump(to target: Double) {
        guard let item = player.currentItem else { return }
        let duration = item.duration.seconds
        guard duration.isFinite, duration > 0, target.isFinite, target >= 0, target <= duration else { return }
        cancelLoopSeek()
        let previousRate = player.rate
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, previousRate != 0 else { return }
                if previousRate < 0, self.player.currentItem?.canPlayReverse != true { self.player.pause() } else { self.play(at: previousRate) }
            }
        }
    }

    private func restartPlayback() {
        cancelLoopSeek()
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            guard finished, let self else { return }
            DispatchQueue.main.async { self.play(at: self.chosenForwardRate) }
        }
    }

    private func play(at rate: Float, updatesChosenForwardRate: Bool = true) {
        guard rate != 0 else { player.pause(); return }
        if rate > 0, updatesChosenForwardRate { chosenForwardRate = rate }
        player.playImmediately(atRate: rate)
        updateSpeedButtons()
    }

    func updateSpeedButtons() {
        let activeRate = abs(player.rate) > 0 ? abs(player.rate) : chosenForwardRate
        for (index, button) in speedButtons.enumerated() {
            button.applyToggleStyle(active: abs(PlaybackMath.speedOrder[index] - activeRate) < 0.001)
        }
        muteButton.applyToggleStyle(active: player.isMuted)
        loopButton.applyToggleStyle(active: loopEnabled)
        updateExportButtons(busy: isExporting)
        // The inline crop footer mirrors the persistent selected export rate.
        // Refresh through this shared path so every explicit rate selection
        // updates it immediately without changing crop/session state.
        if inlineCropSession != nil { refreshInlineCropUI() }
    }

    func updateMarkerA(at time: Double) {
        guard markers.setA(at: time) else { return }
        updateABMarkers()
    }

    func updateMarkerB(at time: Double) {
        guard markers.setB(at: time) else { return }
        updateABMarkers()
    }

    func updateABMarkers() {
        timeline.setABMarkers(markers.renderState(duration: preferredMediaDuration ?? inlineCropSourceDuration ?? 0))
        synchronizeInlineCropScopeWithMarkers()
        if let duration = preferredMediaDuration ?? inlineCropSourceDuration {
            updatePlaybackTimeLabel(current: player.currentTime().seconds, duration: duration)
        }
        updateSpeedButtons()
    }


    private func performExactLoopSeek(to target: Double, resumeRate: Float) {
        guard case let .pauseAndSeek(request) = loopSeekCoordinator.begin(targetSeconds: target, resumeRate: resumeRate) else { return }
        player.pause()
        player.seek(to: request.targetTime, toleranceBefore: request.tolerance, toleranceAfter: request.tolerance) { [weak self] completed in
            DispatchQueue.main.async {
                guard let self, case let .resume(rate) = self.loopSeekCoordinator.finish(request, completed: completed), self.loopEnabled else { return }
                self.play(at: rate)
            }
        }
    }

    func cancelLoopSeek() {
        guard loopSeekCoordinator.cancel() else { return }
        player.currentItem?.cancelPendingSeeks()
    }

    private func loopAtEnd() {
        guard loopEnabled, !loopSeekCoordinator.isSeeking, let item = player.currentItem else { return }
        let duration = item.duration.seconds
        guard duration.isFinite, duration > 0 else { return }
        performExactLoopSeek(to: ABLoopMath.endTarget(a: markers.pointA, b: markers.pointB, duration: duration), resumeRate: chosenForwardRate)
    }
    func tearDown() {
        exportPreparationTask?.cancel()
        exportPreparationTask = nil
        let panel = exportSavePanel
        exportSavePanel = nil
        panel?.cancel(nil)
        activeDestination = nil
        metadataInspectionToken.invalidate()
        nativeMetadataTask?.cancel()
        nativeMetadataTask = nil
        imageLoadPending = false
        cancelLoopSeek()
        cancelPendingHover()
        hoverActive = false
        waveformExtraction?.cancel()
        waveformExtraction = nil
        imageGenerator?.cancelAllCGImageGeneration()
        imageGenerator = nil
        thumbnailSource = nil
        videoScreenshotCommitToken?.invalidate()
        videoScreenshotCommitToken = nil
        videoScreenshotGenerator?.cancelAllCGImageGeneration()
        videoScreenshotGenerator = nil
        videoScreenshotCaptureGate.finish()
        imageCropEditor = nil
        inlineCropSession = nil
        inlineCropContext = nil
        resolvedMediaDuration = nil
        imageSourceCGImage = nil
        imageSourceType = nil
        imageSourceProperties = nil
        ffmpegExportProcess?.cancel()
        ffmpegExportProcess = nil
        isPreparingExport = false
        isCancellingExport = false
        resetVideoExportProgress()
        if let timeObserver { player.removeTimeObserver(timeObserver); self.timeObserver = nil }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver); self.endObserver = nil }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}
