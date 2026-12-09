import AppKit
@preconcurrency import AVFoundation

@MainActor
extension PreviewController {
    private func configureCropField(_ field: NSTextField, id: String, placeholder: String, width: CGFloat) {
        field.identifier = NSUserInterfaceItemIdentifier("inline-crop-\(id)")
        field.placeholderString = placeholder
        field.alignment = .right
        field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        field.delegate = self
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    func configureInlineCropControls() {
        inlineCropTopRow.identifier = NSUserInterfaceItemIdentifier("inline-crop-top-row")
        inlineCropBottomRow.identifier = NSUserInterfaceItemIdentifier("inline-crop-bottom-row")
        inlineCropTopRow.isHidden = true
        inlineCropBottomRow.isHidden = true
        inlineFramingModeControl.identifier = NSUserInterfaceItemIdentifier("inline-framing-mode")
        inlineCropTopRow.addArrangedSubview(inlineFramingModeControl)
        inlineCropTopRow.addArrangedSubview(NSTextField(labelWithString: "画幅"))

        inlinePresetControls = CropPresetControls(in: inlineCropTopRow, compact: true, target: self,
                                                orient: #selector(changeInlineCropOrientation(_:)),
                                                select: #selector(selectInlineCropPreset(_:)))
        inlineCropResolutionControl.identifier = NSUserInterfaceItemIdentifier("inline-crop-output-resolution")
        inlineCropResolutionControl.addItems(withTitles: VideoExportResolutionPreset.allCases.map(\.title))
        inlineCropResolutionControl.selectItem(at: VideoExportResolutionPreset.original.rawValue)
        inlineCropResolutionControl.target = self
        inlineCropResolutionControl.action = #selector(changeInlineCropResolution(_:))
        inlineCropResolutionControl.widthAnchor.constraint(equalToConstant: 90).isActive = true

        inlineCropScaleContentButton.identifier = NSUserInterfaceItemIdentifier("inline-crop-scale-content")
        inlineCropScaleContentButton.target = self
        inlineCropScaleContentButton.action = #selector(changeInlineCropContentScale(_:))
        inlineCropScaleContentButton.controlSize = .small
        inlineCropScaleContentButton.toolTip = "勾选后按画布尺寸等比缩放：裁切模式填满画布，完整画面模式适应画布。不勾选时不放大源画面。"

        configureCropField(inlineCropOutputWidthField, id: "output-width", placeholder: "宽", width: 54)
        inlineCropOutputWidthField.isHidden = true
        inlineCropOutputSizeSeparator.identifier = NSUserInterfaceItemIdentifier("inline-crop-output-size-separator")
        inlineCropOutputSizeSeparator.isHidden = true
        configureCropField(inlineCropOutputHeightField, id: "output-height", placeholder: "高", width: 54)
        inlineCropOutputHeightField.isHidden = true
        configureCropField(inlineCropTargetFileSizeField, id: "target-file-size", placeholder: "可选", width: 58)
        [NSTextField(labelWithString: "输出分辨率"), inlineCropResolutionControl, inlineCropScaleContentButton,
         inlineCropOutputWidthField, inlineCropOutputSizeSeparator, inlineCropOutputHeightField,
         NSTextField(labelWithString: "目标大小"), inlineCropTargetFileSizeField, NSTextField(labelWithString: "MB"),
         expandingInlineCropSpacer(identifier: "inline-crop-top-spacer")].forEach(inlineCropTopRow.addArrangedSubview)

        inlineCropRasterLabel.identifier = NSUserInterfaceItemIdentifier("inline-crop-raster")
        inlineCropRasterLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        inlineCropRasterLabel.textColor = .secondaryLabelColor
        inlineCropRasterLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        configureCropField(inlineCropTargetDurationField, id: "target-duration", placeholder: "秒", width: 56)
        inlineCropTargetDurationField.toolTip = "输入目标秒数后按回车，自动设置 A/B；拖动时间轴顶部黄色条可整体移动选区。素材不足时按所选方式补齐。"
        inlineCropPaddingPlacementControl.identifier = NSUserInterfaceItemIdentifier("inline-crop-padding-placement")
        inlineCropDurationHintLabel.identifier = NSUserInterfaceItemIdentifier("inline-crop-duration-hint")
        inlineCropDurationHintLabel.font = .systemFont(ofSize: 10, weight: .regular)
        inlineCropDurationHintLabel.textColor = .secondaryLabelColor
        inlineCropDurationHintLabel.lineBreakMode = .byTruncatingTail
        inlineCropDurationHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        inlineCropMuteExportButton.identifier = NSUserInterfaceItemIdentifier("inline-crop-mute-export")
        inlineCropMuteExportButton.controlSize = .small
        inlineCropMuteExportButton.toolTip = "仅本次导出不包含音轨，不影响预览声音或原文件。"
        inlineCropMuteExportButton.target = self
        inlineCropMuteExportButton.action = #selector(changeInlineCropDurationOptions(_:))
        [inlineCropRasterLabel, NSTextField(labelWithString: "取景与输出独立"), NSTextField(labelWithString: "目标时长"),
         inlineCropTargetDurationField, inlineDurationUnit, inlineCropPaddingPlacementControl,
         inlineCropDurationHintLabel, expandingInlineCropSpacer(identifier: "inline-crop-bottom-spacer"),
         inlineCropMuteExportButton].forEach(inlineCropBottomRow.addArrangedSubview)
        inlineCropBottomRow.addCropActions(target: self, cancel: #selector(cancelInlineCrop(_:)),
                                          accept: #selector(continueInlineCropExport(_:)), idPrefix: "inline-crop-")

        inlineCropOverlay.identifier = NSUserInterfaceItemIdentifier("inline-crop-overlay")
        inlineCropOverlay.drawsPreviewImage = false
        inlineCropOverlay.translatesAutoresizingMaskIntoConstraints = false
        inlineCropOverlay.selectionChanged = { [weak self] rect, interaction in
            guard let self, let session = self.inlineCropSession else { return }
            session.updateSelection(rect: rect, interaction: interaction)
            self.refreshInlineCropUI()
        }
        inlineCropOverlay.unmodifiedPanClick = { [weak self] in self?.handle(.togglePlayback) }
        videoSurface.addSubview(inlineCropOverlay, positioned: .above, relativeTo: playerView)
        NSLayoutConstraint.activate([
            inlineCropOverlay.leadingAnchor.constraint(equalTo: videoSurface.leadingAnchor),
            inlineCropOverlay.trailingAnchor.constraint(equalTo: videoSurface.trailingAnchor),
            inlineCropOverlay.topAnchor.constraint(equalTo: videoSurface.topAnchor),
            inlineCropOverlay.bottomAnchor.constraint(equalTo: videoSurface.bottomAnchor)
        ])
        inlineCropOverlay.isHidden = true
        videoSurface.onDisplayGeometryChanged = { [weak self] in self?.updateInlineCropOverlayGeometry() }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === inlineCropTargetDurationField {
            guard !isSynchronizingInlineCropTargetDuration else { return }
            inlineCropTargetDurationWasEdited = true
            refreshInlineCropDurationHint()
            return
        }
        if field === inlineCropOutputWidthField || field === inlineCropOutputHeightField {
            guard !isSynchronizingInlineCropResolution else { return }
            inlineCropLastEditedOutputAxis = field === inlineCropOutputWidthField ? .width : .height
            synchronizeInlineCropCustomDimensions(from: inlineCropLastEditedOutputAxis)
            refreshInlineCropUI()
            return
        }
        if field === inlineCropTargetFileSizeField {
            refreshInlineCropDurationHint()
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === inlineCropTargetDurationField {
            applyInlineTargetDurationEdit()
        }
    }

    /// Return belongs to the focused duration editor, not the export button.
    /// Ending the field-editor session commits an exact-duration A/B interval.
    @discardableResult
    func commitInlineTargetDurationEditing(firstResponder: NSResponder?) -> Bool {
        guard inlineCropSession != nil,
              isResponder(firstResponder, editing: inlineCropTargetDurationField) else { return false }
        view.window?.makeFirstResponder(nil)
        applyInlineTargetDurationEdit()
        return true
    }

    func commitInlineTargetDurationEditingIfClickOutside(_ pointInWindow: NSPoint) {
        guard inlineCropSession != nil,
              let firstResponder = view.window?.firstResponder,
              isResponder(firstResponder, editing: inlineCropTargetDurationField) else { return }
        guard !inlineDurationContains(pointInWindow) else { return }
        view.window?.makeFirstResponder(nil)
        applyInlineTargetDurationEdit()
    }

    /// The duration field's double-click is exclusively a full-value selection.
    /// Handle it before the window's titlebar double-click zoom behavior.
    @discardableResult
    func selectInlineTargetDurationForDoubleClick(at pointInWindow: NSPoint) -> Bool {
        guard inlineDurationContains(pointInWindow) else { return false }
        inlineCropTargetDurationField.selectText(nil)
        return true
    }

    private func inlineDurationContains(_ point: NSPoint) -> Bool {
        guard inlineCropSession != nil, !inlineCropTargetDurationField.isHiddenOrHasHiddenAncestor else { return false }
        let field = inlineCropTargetDurationField
        return field.convert(field.bounds, to: nil).union(inlineDurationUnit.convert(inlineDurationUnit.bounds, to: nil)).contains(point)
    }

    func focusInlineDurationUnit(at point: NSPoint) -> Bool {
        let field = inlineCropTargetDurationField
        guard inlineDurationContains(point), !field.convert(field.bounds, to: nil).contains(point) else { return false }
        if field.currentEditor() == nil { view.window?.makeFirstResponder(field) }
        return true
    }

    private func isResponder(_ responder: NSResponder?, editing field: NSTextField) -> Bool {
        responder === field || field.currentEditor() === responder
    }

    private func applyInlineTargetDurationEdit() {
        guard inlineCropSession != nil else { return }
        inlineCropTargetDurationWasEdited = true
        if let seconds = inlineCropTargetDuration {
            inlineCropTargetDurationField.stringValue = VideoExportDurationPadding.displaySeconds(seconds)
            if let duration = inlineCropSourceDuration {
                let length = seconds * selectedExportPlaybackRate
                // Keep A when present. A lone B anchors the end; otherwise
                // start at the playhead, shifting left if close to the end.
                let playhead = player.currentTime().seconds
                let start = markers.pointA ?? markers.pointB.map { $0 - length } ?? (playhead.isFinite ? playhead : 0)
                if markers.setRange(start: start, length: length, sourceDuration: duration) {
                    cancelLoopSeek()
                    updateABMarkers()
                }
            }
        }
        refreshInlineCropDurationHint()
    }


    private func expandingInlineCropSpacer(identifier: String) -> NSView {
        let spacer = NSView()
        spacer.identifier = NSUserInterfaceItemIdentifier(identifier)
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spacer.widthAnchor.constraint(greaterThanOrEqualToConstant: 0).isActive = true
        return spacer
    }


    func showVideoCropEditor(scope: VideoExportScope, plan: FFmpegTrimExportPlan, executableURL: URL) async {
        let asset = AVURLAsset(url: url)
        let displayTransform = videoSurface.displayTransform
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let naturalSize = try? await track.load(.naturalSize),
              let preferredTransform = try? await track.load(.preferredTransform) else {
            guard !Task.isCancelled else { return }
            self.failExportPreparation(ABTrimExportError.noTracks)
            return
        }
        guard !Task.isCancelled else { return }
        let preferredSize = VideoDisplayTransform.preferredDisplaySize(naturalSize: naturalSize, preferredTransform: preferredTransform)
        guard let sourceBounds = VideoCropMath.sourceBounds(for: displayTransform.outputSize(for: preferredSize)) else {
            self.failExportPreparation(ABTrimExportError.noTracks)
            return
        }
        let audioTracks = try? await asset.loadTracks(withMediaType: .audio)
        guard !Task.isCancelled else { return }
        let sourceHasAudio = !(audioTracks?.isEmpty ?? true)
        self.enterInlineVideoCrop(
            sourceSize: sourceBounds.size,
            context: InlineVideoCropExportContext(
                scope: scope,
                plan: plan,
                executableURL: executableURL,
                displayTransform: displayTransform,
                sourceHasAudio: sourceHasAudio
            )
        )
    }

    func enterInlineVideoCrop(sourceSize: CGSize, context: InlineVideoCropExportContext) {
        guard mediaKind == .video else { return }
        inlineCropContext = context
        inlineCropSourceDuration = preferredMediaDuration ?? context.scope.sourceRange.end.seconds
        inlineCropSession = CropEditorSession(sourceSize: sourceSize, initialSelection: savedVideoCropSelection)
        inlineFramingModeControl.selectedSegment = VideoExportFramingMode.crop.rawValue
        inlineFitPreset = .original
        inlineCropTargetDurationWasEdited = false
        inlineCropPaddingPlacementControl.selectedSegment = VideoExportBlackPaddingPlacement.tail.rawValue
        isSynchronizingInlineCropResolution = true
        inlineCropResolutionControl.selectItem(at: VideoExportResolutionPreset.original.rawValue)
        inlineCropOutputWidthField.stringValue = ""
        inlineCropOutputHeightField.stringValue = ""
        inlineCropTargetFileSizeField.stringValue = ""
        isSynchronizingInlineCropResolution = false
        inlineCropLastEditedOutputAxis = .width
        inlineCropScaleContentButton.state = .off
        inlineCropMuteExportButton.state = .off
        inlineCropMuteExportButton.isEnabled = context.sourceHasAudio
        isPreparingExport = false
        resetVideoExportProgress()
        inlineCropTopRow.isHidden = false
        inlineCropBottomRow.isHidden = false
        inlineCropOverlay.isHidden = false
        videoSurface.setViewportGesturesEnabled(false)
        videoSurfaceMinimumHeightConstraint?.constant = 340
        setExportBusy(false, status: "拖动画面内移动取景；四角调整裁切范围")
        refreshInlineCropUI()
        if let duration = preferredMediaDuration {
            updatePlaybackTimeLabel(current: player.currentTime().seconds, duration: duration)
        }
        view.layoutSubtreeIfNeeded()
        updateInlineCropOverlayGeometry()
    }

    var isInlineCropMode: Bool { inlineCropSession != nil }
    var selectedExportPlaybackRate: Double { FFmpegTrimExportPlan.normalizedPlaybackRate(Double(chosenForwardRate)) }

    private var inlineFramingMode: VideoExportFramingMode {
        VideoExportFramingMode(rawValue: inlineFramingModeControl.selectedSegment) ?? .crop
    }


    private var inlineCropResolutionPreset: VideoExportResolutionPreset {
        VideoExportResolutionPreset(rawValue: inlineCropResolutionControl.indexOfSelectedItem) ?? .original
    }

    private func inlineCropResolutionInputSize() -> CGSize? {
        guard let session = inlineCropSession else { return nil }
        return session.exportSelection?.sourceRect.size ?? session.sourceSize
    }

    private var inlineFitAspectRatio: CGFloat? {
        guard let session = inlineCropSession else { return nil }
        if inlineFitPreset == .original {
            return VideoCropMath.displayRatio(for: CGRect(origin: .zero, size: session.sourceSize))
        }
        return inlineFitPreset.aspectRatio(for: session.orientation)
    }

    private func inlineCanvasFitPlan() throws -> VideoCanvasFitPlan? {
        guard inlineFramingMode == .fitCanvas else { return nil }
        guard let session = inlineCropSession, let ratio = inlineFitAspectRatio else {
            throw VideoExportResolutionError.unavailableInputSize
        }
        let customWidth = inlineCropResolutionPreset == .custom ? inlineCropInteger(inlineCropOutputWidthField) : nil
        let customHeight = inlineCropResolutionPreset == .custom ? inlineCropInteger(inlineCropOutputHeightField) : nil
        return try VideoCanvasFitPlan.make(
            sourceSize: session.sourceSize,
            aspectRatio: ratio,
            preset: inlineCropResolutionPreset,
            customWidth: customWidth,
            customHeight: customHeight,
            allowUpscaling: inlineCropScaleContentButton.state == .on
        )
    }

    private func inlineCropOutputResolutionPlan() throws -> VideoExportResolutionPlan {
        if let fit = try inlineCanvasFitPlan() {
            return VideoExportResolutionPlan(
                preset: fit.preset,
                inputDimensions: fit.sourceDimensions,
                outputDimensions: fit.outputDimensions
            )
        }
        guard let inputSize = inlineCropResolutionInputSize() else {
            throw VideoExportResolutionError.unavailableInputSize
        }
        return try VideoExportResolutionPlan.make(
            inputSize: inputSize, preset: inlineCropResolutionPreset,
            customWidth: inlineCropInteger(inlineCropOutputWidthField),
            customHeight: inlineCropInteger(inlineCropOutputHeightField),
            aspectRatio: inlineCropSession?.selection?.aspectRatio,
            scalesContent: inlineCropScaleContentButton.state == .on
        )
    }

    private func inlineCropTargetSizePlan(durationPadding: VideoExportDurationPadding) throws -> VideoTargetSizeExportPlan? {
        guard !inlineCropTargetFileSizeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard let megabytes = inlineCropTargetFileSizeField.stringValue.parsedDecimalDouble, let context = inlineCropContext else {
            throw VideoTargetSizeExportPlanError.invalidMegabytes
        }
        return try VideoTargetSizeExportPlan.make(
            decimalMegabytes: megabytes,
            duration: durationPadding.targetDuration,
            sourceHasAudio: context.sourceHasAudio && inlineCropMuteExportButton.state != .on
        )
    }

    private func inlineCropInteger(_ field: NSTextField) -> Int? {
        let raw = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(raw), value > 0 else { return nil }
        return value
    }

    private func synchronizeInlineCropCustomDimensions(from axis: VideoExportDimensionAxis, fallbackToInput: Bool = false) {
        guard let session = inlineCropSession else { return }
        let inputSize = inlineCropResolutionInputSize() ?? session.sourceSize
        let field = axis == .width ? inlineCropOutputWidthField : inlineCropOutputHeightField
        let requested = inlineCropInteger(field) ?? (fallbackToInput ? Int((axis == .width ? inputSize.width : inputSize.height).rounded(.down)) : nil)
        guard let requested else { return }
        let dimensions: VideoExportDimensions?
        if inlineFramingMode == .fitCanvas, let ratio = inlineFitAspectRatio {
            dimensions = VideoCanvasFitPlan.lockedCustomDimensions(
                sourceSize: session.sourceSize,
                aspectRatio: ratio,
                editedAxis: axis,
                requested: requested
            )
        } else {
            dimensions = VideoExportResolutionPlan.lockedCustomDimensions(
                inputSize: inputSize,
                editedAxis: axis,
                requested: requested
            )
        }
        guard let dimensions else { return }
        isSynchronizingInlineCropResolution = true
        inlineCropOutputWidthField.stringValue = "\(dimensions.width)"
        inlineCropOutputHeightField.stringValue = "\(dimensions.height)"
        isSynchronizingInlineCropResolution = false
    }

    private var inlineCropPaddingPlacement: VideoExportBlackPaddingPlacement {
        VideoExportBlackPaddingPlacement(rawValue: inlineCropPaddingPlacementControl.selectedSegment) ?? .tail
    }

    private var inlineCropTargetDuration: Double? {
        guard let value = inlineCropTargetDurationField.stringValue.parsedDecimalDouble, value > 0 else { return nil }
        return value
    }

    private func inlineCropDurationPadding() throws -> VideoExportDurationPadding {
        guard let context = inlineCropContext, let targetDuration = inlineCropTargetDuration else {
            throw VideoExportDurationPaddingError.invalidTarget
        }
        return try VideoExportDurationPadding.make(
            scope: context.scope,
            playbackRate: selectedExportPlaybackRate,
            targetDuration: targetDuration,
            placement: inlineCropPaddingPlacement
        )
    }

    private func exitInlineVideoCrop() {
        inlineCropOverlay.isHidden = true
        inlineCropTopRow.isHidden = true
        inlineCropBottomRow.isHidden = true
        inlineCropOverlay.selection = nil
        inlineCropOverlay.displayedRectOverride = nil
        inlineCropOverlay.fitCanvasRectOverride = nil
        inlineCropSession = nil
        inlineCropContext = nil
        inlineCropSourceDuration = nil
        inlineCropTargetDurationWasEdited = false
        inlineCropTargetDurationField.stringValue = ""
        inlineCropTargetFileSizeField.stringValue = ""
        inlineCropOutputWidthField.stringValue = ""
        inlineCropOutputHeightField.stringValue = ""
        inlineCropResolutionControl.selectItem(at: VideoExportResolutionPreset.original.rawValue)
        inlineFramingModeControl.selectedSegment = VideoExportFramingMode.crop.rawValue
        inlineCropOutputWidthField.isHidden = true
        inlineCropOutputSizeSeparator.isHidden = true
        inlineCropOutputHeightField.isHidden = true
        inlineCropDurationHintLabel.stringValue = ""
        videoSurface.setViewportGesturesEnabled(true)
        videoSurface.setCanvasPreviewLayout(nil)
        videoSurfaceMinimumHeightConstraint?.constant = 430
        view.layoutSubtreeIfNeeded()
        if let duration = preferredMediaDuration {
            updatePlaybackTimeLabel(current: player.currentTime().seconds, duration: duration)
        }
        updateSpeedButtons()
    }

    func refreshInlineCropUI() {
        guard let session = inlineCropSession else { return }
        inlineCropOverlay.sourceSize = session.sourceSize
        inlineCropOverlay.selection = inlineFramingMode == .crop ? session.selection : nil
        let rate = selectedExportPlaybackRate
        let scopeDescription: String
        let statistics = inlineABStatisticsDescription()
        if statistics == "整段视频" {
            scopeDescription = inlineCropContext?.scope.chineseDescription ?? "视频"
        } else {
            scopeDescription = statistics
        }
        refreshInlineCropResolutionControls()
        let resolutionDescription: String
        do {
            let resolution = try inlineCropOutputResolutionPlan()
            let suffix: String
            if inlineFramingMode == .fitCanvas {
                suffix = "黑边画布 \(resolution.outputDimensions.description)"
            } else {
                suffix = resolution.requiresScaling ? "输出 \(resolution.outputDimensions.description)" : "输出原尺寸 \(resolution.outputDimensions.description)"
            }
            resolutionDescription = "  ·  \(suffix)"
        } catch {
            resolutionDescription = "  ·  自定义输出尺寸无效"
        }
        let framingDescription = inlineFramingMode == .fitCanvas
            ? "完整画面适应 \(inlineFitPreset.title(for: session.orientation))"
            : session.rasterDescription
        inlineCropRasterLabel.stringValue = "\(framingDescription)  ·  \(scopeDescription)  ·  \(FFmpegTrimExportPlan.playbackRateDescription(rate))\(resolutionDescription)"
        if !inlineCropTargetDurationWasEdited, let scope = inlineCropContext?.scope {
            isSynchronizingInlineCropTargetDuration = true
            inlineCropTargetDurationField.stringValue = VideoExportDurationPadding.displaySeconds(scope.outputDuration(playbackRate: rate))
            isSynchronizingInlineCropTargetDuration = false
        }
        refreshInlineCropDurationHint()
        let activePreset = inlineFramingMode == .fitCanvas ? inlineFitPreset : (session.selection?.preset ?? .original)
        inlinePresetControls?.update(orientation: session.orientation, active: activePreset, allowsFree: inlineFramingMode == .crop)
        if let resolution = try? inlineCropOutputResolutionPlan(),
           inlineFramingMode == .fitCanvas || inlineCropResolutionPreset != .original {
            let fit = try? inlineCanvasFitPlan()
            let selectedRect = inlineFramingMode == .fitCanvas
                ? CGRect(origin: .zero, size: session.sourceSize)
                : (session.exportSelection?.sourceRect ?? CGRect(origin: .zero, size: session.sourceSize))
            let scale = fit.map { CGSize(width: CGFloat($0.contentDimensions.width) / CGFloat($0.sourceDimensions.width), height: CGFloat($0.contentDimensions.height) / CGFloat($0.sourceDimensions.height)) } ?? resolution.contentScale
            inlineCropOverlay.selection = nil
            videoSurface.setCanvasPreviewLayout(VideoCanvasPreviewLayout(
                sourceSize: session.sourceSize, selection: selectedRect,
                outputSize: resolution.outputDimensions.size, contentScale: scale
            ))
        } else {
            videoSurface.setCanvasPreviewLayout(nil)
        }
        updateInlineCropOverlayGeometry()
    }

    func updateInlineCropOverlayGeometry() {
        guard let session = inlineCropSession else { return }
        inlineCropOverlay.displayedRectOverride = videoSurface.displayedContentRect(for: session.sourceSize)
        inlineCropOverlay.fitCanvasRectOverride = videoSurface.canvasPreviewLayout != nil ? videoSurface.framingCanvasRect : nil
        inlineCropOverlay.canvasContentRectOverride = videoSurface.visibleCanvasContentRect
    }

    private func refreshInlineCropResolutionControls() {
        let isCustom = inlineCropResolutionPreset == .custom
        inlineCropOutputWidthField.isHidden = !isCustom
        inlineCropOutputSizeSeparator.isHidden = !isCustom
        inlineCropOutputHeightField.isHidden = !isCustom
        guard isCustom else { return }
        let widthIsBlank = inlineCropOutputWidthField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let heightIsBlank = inlineCropOutputHeightField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if widthIsBlank && heightIsBlank {
            synchronizeInlineCropCustomDimensions(from: inlineCropLastEditedOutputAxis, fallbackToInput: true)
        } else {
            synchronizeInlineCropCustomDimensions(from: inlineCropLastEditedOutputAxis)
        }
    }

    @objc private func selectInlineCropPreset(_ sender: NSButton) {
        guard let session = inlineCropSession,
              let preset = VideoCropPreset(rawValue: sender.tag) else { return }
        if inlineFramingMode == .fitCanvas {
            guard preset != .free else { return }
            inlineFitPreset = preset
        } else {
            session.selectPreset(preset)
        }
        refreshInlineCropUI()
    }

    @objc func changeInlineFramingMode(_ sender: NSSegmentedControl) {
        guard let session = inlineCropSession else { return }
        if inlineFramingMode == .fitCanvas {
            let current = session.selection?.preset ?? .original
            inlineFitPreset = current == .free ? .original : current
        }
        inlineCropOutputWidthField.stringValue = ""
        inlineCropOutputHeightField.stringValue = ""
        refreshInlineCropUI()
        setExportStatus(inlineFramingMode == .fitCanvas ? "完整画面等比缩放；空白区域填黑" : "拖动画面内移动取景；四角调整裁切范围")
    }

    @objc private func changeInlineCropOrientation(_ sender: NSSegmentedControl) {
        guard let session = inlineCropSession,
              let orientation = VideoCropOrientation(rawValue: sender.selectedSegment) else { return }
        session.changeOrientation(to: orientation)
        refreshInlineCropUI()
    }

    @objc private func changeInlineCropResolution(_ sender: NSPopUpButton) {
        if inlineCropResolutionPreset == .custom {
            synchronizeInlineCropCustomDimensions(from: inlineCropLastEditedOutputAxis, fallbackToInput: true)
        }
        refreshInlineCropUI()
    }

    @objc private func changeInlineCropContentScale(_ sender: NSButton) {
        refreshInlineCropUI()
        setExportStatus(sender.state == .on ? "画面按输出画布等比缩放；放大不会增加源素材细节" : "不放大源画面；按输出画布裁切或补黑")
    }

    @objc func changeInlineCropDurationOptions(_ sender: Any?) {
        refreshInlineCropDurationHint()
    }

    private func refreshInlineCropDurationHint() {
        guard inlineCropSession != nil else { return }
        do {
            let padding = try inlineCropDurationPadding()
            let durationDescription: String
            if padding.hasPadding {
                let paddingKind = padding.placement.isFirstFrameFreeze ? "补首帧" : "补黑"
                durationDescription = "\(padding.placement.chineseDescription)\(paddingKind) \(VideoExportDurationPadding.displaySeconds(padding.paddingDuration)) 秒（无声）"
            } else {
                durationDescription = "不补齐"
            }
            let sizeDescription: String
            if let target = try inlineCropTargetSizePlan(durationPadding: padding) {
                sizeDescription = " · \(target.targetDescription)，两遍编码"
            } else {
                sizeDescription = ""
            }
            inlineCropDurationHintLabel.textColor = .secondaryLabelColor
            inlineCropDurationHintLabel.stringValue = durationDescription + sizeDescription
        } catch VideoExportDurationPaddingError.targetShorterThanExport {
            inlineCropDurationHintLabel.textColor = .secondaryLabelColor
            inlineCropDurationHintLabel.stringValue = "按回车应用目标时长并设置 A/B"
        } catch {
            inlineCropDurationHintLabel.textColor = .systemRed
            inlineCropDurationHintLabel.stringValue = error.localizedDescription
        }
    }

    @objc private func cancelInlineCrop(_ sender: Any?) {
        guard inlineCropSession != nil else { return }
        exitInlineVideoCrop()
        isPreparingExport = false
        resetVideoExportProgress()
        setExportBusy(false)
    }

    func inlineVideoExportRequest() throws -> VideoExportRequest? {
        guard let session = inlineCropSession, let context = inlineCropContext else { return nil }
        let padding = try inlineCropDurationPadding()
        return VideoExportRequest(
            context: context, sourceURL: url.standardizedFileURL, crop: session.exportSelection,
            playbackRate: selectedExportPlaybackRate, durationPadding: padding,
            outputResolution: try inlineCropOutputResolutionPlan(), canvasFit: try inlineCanvasFitPlan(),
            targetSizePlan: try inlineCropTargetSizePlan(durationPadding: padding),
            muteExport: inlineCropMuteExportButton.state == .on
        )
    }

    @objc private func continueInlineCropExport(_ sender: Any?) {
        do {
            guard let request = try inlineVideoExportRequest() else { return }
            if inlineFramingMode == .crop { savedVideoCropSelection = request.crop }
            exitInlineVideoCrop()
            isPreparingExport = true
            setExportBusy(true, status: "准备导出…")
            showVideoSavePanel(request)
        } catch {
            refreshInlineCropDurationHint()
            setExportStatus(error.localizedDescription)
        }
    }


    func synchronizeInlineCropScopeWithMarkers() {
        guard inlineCropSession != nil,
              let current = inlineCropContext,
              let sourceDuration = inlineCropSourceDuration,
              let scope = VideoExportScope.resolve(a: markers.pointA, b: markers.pointB, sourceDuration: sourceDuration),
              scope != current.scope else { return }
        inlineCropContext?.scope = scope
    }

    func inlineABStatisticsDescription(includeUnset: Bool = false) -> String {
        guard markers.pointA != nil || markers.pointB != nil else {
            return includeUnset ? "A — 秒  ·  B — 秒  ·  区间 —" : "整段视频"
        }
        let duration = preferredMediaDuration ?? inlineCropSourceDuration ?? 0
        if let cached = cachedInlineStatistics, cached.markers == markers, cached.duration == duration { return cached.text }
        let range = markers.resolvedRange(duration: duration)
        func seconds(_ value: Double?) -> String { value.map { VideoExportDurationPadding.displaySeconds($0) + " 秒" } ?? "—" }
        let a = (range?.lowerBound ?? markers.pointA).map(VideoExportDurationPadding.displaySeconds) ?? "—"
        let b = (range?.upperBound ?? markers.pointB).map(VideoExportDurationPadding.displaySeconds) ?? "—"
        let text = "A \(a) 秒  ·  B \(b) 秒  ·  区间 \(seconds(range.map { $0.upperBound - $0.lowerBound }))"
        cachedInlineStatistics = (markers, duration, text)
        return text
    }

}
