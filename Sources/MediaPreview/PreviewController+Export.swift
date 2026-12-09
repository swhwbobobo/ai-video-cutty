import AppKit
@preconcurrency import AVFoundation
import UniformTypeIdentifiers

@MainActor
extension PreviewController {
    @objc func beginTrimExport(_ sender: Any?) {
        guard !isExporting, let plan = FFmpegTrimExportPlan.make(sourceURL: url, mediaKind: mediaKind) else { return }
        switch plan.kind {
        case .video:
            guard let scope = currentVideoExportScope() else { return }
            prepareExport(audioOnly: false) { controller, executable in
                await controller.showVideoCropEditor(scope: scope, plan: plan, executableURL: executable)
            }
        case .audio:
            guard let range = currentTrimRange() else { return }
            prepareExport(audioOnly: false) { controller, executable in
                controller.showTrimSavePanel(range: range, plan: plan, executableURL: executable)
            }
        }
    }


    func showVideoSavePanel(_ request: VideoExportRequest) {
        let panel = NSSavePanel()
        let context = request.context
        let plan = context.plan
        panel.title = plan.videoSavePanelTitle(scope: context.scope, playbackRate: request.playbackRate)
        panel.message = request.savePanelMessage
        let proposedURL = plan.suggestedVideoOutputURL(for: request.sourceURL, scope: context.scope, playbackRate: request.playbackRate)
        panel.directoryURL = proposedURL.deletingLastPathComponent()
        panel.nameFieldStringValue = proposedURL.lastPathComponent
        panel.allowedContentTypes = [UTType(filenameExtension: plan.fileExtension) ?? .data]
        presentExportPanel(panel) { controller, destination in
            controller.startVideoExport(request, destination: destination, replacementConfirmed: true)
        }
    }

    private func cancelExportPreparation() {
        isPreparingExport = false
        if !activeExportIsAudio { resetVideoExportProgress() }
        setExportBusy(false)
    }

    private func presentExportPanel(_ panel: NSSavePanel, then start: @escaping (PreviewController, URL) -> Void) {
        guard let window = view.window else { cancelExportPreparation(); return }
        panel.prompt = "导出"
        panel.canCreateDirectories = true
        exportSavePanel = panel
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            guard let self, let panel, self.exportSavePanel === panel else { return }
            self.exportSavePanel = nil
            guard response == .OK, let destination = panel.url else { self.cancelExportPreparation(); return }
            start(self, destination.standardizedFileURL)
        }
    }

    private func showTrimSavePanel(range: CMTimeRange, plan: FFmpegTrimExportPlan, executableURL: URL) {
        let panel = NSSavePanel()
        panel.title = "导出 A-B 裁切"
        panel.message = "\(plan.savePanelMessage)\n导出画幅：原始画幅（不裁切）。"
        panel.nameFieldStringValue = ABTrimExportPlan.suggestedFilename(for: url, fileExtension: plan.fileExtension)
        panel.allowedContentTypes = [UTType(filenameExtension: plan.fileExtension) ?? .data]
        presentExportPanel(panel) { controller, destination in
            controller.startTrimExport(range: range, plan: plan, executableURL: executableURL, destination: destination, replacementConfirmed: true)
        }
    }


    @objc func beginAudioExport(_ sender: Any?) {
        guard !isExporting, mediaKind == .video || mediaKind == .audio else { return }
        let plan = FFmpegAudioExportPlan.make(sourceURL: url, timeRange: currentTrimRange())
        prepareExport(audioOnly: true) { controller, executable in
            controller.showAudioSavePanel(plan: plan, executableURL: executable)
        }
    }


    private func prepareExport(audioOnly: Bool, then present: @escaping (PreviewController, URL) async -> Void) {
        resetVideoExportProgress()
        activeExportIsAudio = audioOnly
        isPreparingExport = true
        exportPreparationTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled {
                    self.exportPreparationTask = nil
                    self.cancelExportButton.isHidden = self.ffmpegExportProcess == nil
                }
            }
            if audioOnly {
                let tracks = try? await AVURLAsset(url: self.url).loadTracks(withMediaType: .audio)
                guard !Task.isCancelled else { return }
                guard tracks?.isEmpty == false else {
                    self.failExportPreparation(ABTrimExportError.noAudioTrack, resetProgress: false)
                    return
                }
            }
            let executable = await FFmpegAvailability.locateExecutable()
            guard !Task.isCancelled else { return }
            guard let executable else {
                self.isPreparingExport = false
                self.setExportBusy(false)
                self.presentFFmpegMissingAlert()
                return
            }
            await present(self, executable)
        }
        setExportBusy(true, status: "正在查找 FFmpeg…")
    }

    private func showAudioSavePanel(plan: FFmpegAudioExportPlan, executableURL: URL) {
        let panel = NSSavePanel()
        panel.title = plan.isABExport ? "导出 A-B 音频" : "导出音频"
        let formatAccessory = AudioExportFormatSavePanelAccessory(savePanel: panel, sourceURL: url, basePlan: plan)
        panel.accessoryView = formatAccessory.view
        panel.allowsOtherFileTypes = false
        presentExportPanel(panel) { controller, destination in
            controller.startAudioExport(plan: formatAccessory.selectedPlan, executableURL: executableURL, destination: destination, replacementConfirmed: true)
        }
    }

    var isExporting: Bool { ffmpegExportProcess != nil || isPreparingExport }
    var preferredMediaDuration: Double? {
        MediaDurationResolution.preferred(
            itemDuration: player.currentItem?.duration.seconds,
            loadedDuration: resolvedMediaDuration
        )
    }

    private func currentTrimRange() -> CMTimeRange? {
        ABTrimExportPlan.timeRange(a: markers.pointA, b: markers.pointB, duration: preferredMediaDuration ?? 0)
    }

    private func currentVideoExportScope() -> VideoExportScope? {
        guard mediaKind == .video else { return nil }
        return VideoExportScope.resolve(
            a: markers.pointA,
            b: markers.pointB,
            sourceDuration: preferredMediaDuration ?? .nan
        )
    }

    private func prepareMediaExportDestination(_ destination: URL, replacementConfirmed: Bool) -> MediaExportDestination? {
        do {
            // A true value comes only from NSSavePanel's .OK completion,
            // after macOS has asked the user to replace an existing file.
            return try MediaExportDestination(sourceURL: url, destinationURL: destination,
                                              replacementConfirmed: replacementConfirmed)
        } catch {
            failExportPreparation(error)
            return nil
        }
    }

    func startVideoExport(_ request: VideoExportRequest, destination: URL, replacementConfirmed: Bool) {
        guard let output = prepareMediaExportDestination(destination, replacementConfirmed: replacementConfirmed) else { return }
        if !request.preservesSource { SmartTrimInvocation.clearWindowHEVCReceipt(windowFrameIndex) }
        let context = request.context
        let totalSeconds = request.durationPadding.targetDuration
        let completion = exportCompletion(output: output, kind: .video)
        let progress: @MainActor (Double) -> Void = { [weak self] in self?.setVideoExportProgress($0) }
        let running: FFmpegExportRunning
        sourcePreservationSummary = nil
        if let sizePlan = request.targetSizePlan {
            running = FFmpegTargetSizeProcess(
                request: request, destinationURL: output.encodingURL, sizePlan: sizePlan,
                onProgress: progress,
                onStatus: { [weak self] status in self?.setExportStatus(status) },
                onCompletion: completion
            )
        } else if request.preservesSource {
            do {
                let invocation = try SmartTrimInvocation.make(
                    ffmpegURL: context.executableURL, sourceURL: request.sourceURL,
                    destinationURL: output.encodingURL, scope: context.scope, muteExport: request.muteExport,
                    windowOutputURL: windowFrameIndex == nil ? nil : output.destinationURL
                )
                running = FFmpegTrimProcess(
                    executableURL: invocation.executableURL,
                    arguments: invocation.arguments,
                    totalSeconds: totalSeconds, standardInput: windowFrameIndex,
                    onProgress: progress,
                    onStatus: { [weak self] status in
                        guard let self, self.ffmpegExportProcess != nil else { return }
                        if status.contains("校验通过") {
                            self.sourcePreservationSummary = status.replacingOccurrences(of: "；校验通过", with: "")
                        }
                        self.setExportStatus(status)
                    },
                    onCompletion: completion
                )
            } catch {
                output.discard()
                failExportPreparation(error)
                return
            }
        } else {
            running = FFmpegTrimProcess(
                executableURL: context.executableURL, arguments: request.arguments(to: output.encodingURL),
                totalSeconds: totalSeconds,
                onProgress: progress,
                onCompletion: completion
            )
        }
        runExport(running, output: output, kind: .video, status: "导出：0%")
    }

    private func startTrimExport(range: CMTimeRange, plan: FFmpegTrimExportPlan, executableURL: URL, destination: URL, replacementConfirmed: Bool = false) {
        let sourceURL = url.standardizedFileURL
        guard let output = prepareMediaExportDestination(destination, replacementConfirmed: replacementConfirmed) else { return }
        let running = FFmpegTrimProcess(
            executableURL: executableURL,
            arguments: plan.arguments(sourceURL: sourceURL, destinationURL: output.encodingURL, timeRange: range),
            totalSeconds: range.duration.seconds,
            onProgress: { [weak self] progress in
                self?.setExportStatus("正在裁切音频 \(Int((progress * 100).rounded(.down)))%")
            },
            onCompletion: exportCompletion(output: output, kind: .audioTrim)
        )
        runExport(running, output: output, kind: .audioTrim, status: "正在裁切音频…")
    }

    func startAudioExport(plan: FFmpegAudioExportPlan, executableURL: URL, destination: URL, replacementConfirmed: Bool = false) {
        let sourceURL = url.standardizedFileURL
        guard let output = prepareMediaExportDestination(destination, replacementConfirmed: replacementConfirmed) else { return }
        let totalSeconds = plan.timeRange?.duration.seconds ?? preferredMediaDuration ?? 1
        let running = FFmpegTrimProcess(
            executableURL: executableURL,
            arguments: plan.arguments(sourceURL: sourceURL, destinationURL: output.encodingURL),
            totalSeconds: totalSeconds,
            onProgress: { [weak self] progress in self?.setExportStatus("正在导出 \(plan.format.label) \(Int((progress * 100).rounded()))%") },
            onCompletion: exportCompletion(output: output, kind: .audio)
        )
        let status = plan.isABExport ? "正在导出 A-B 音频（\(plan.format.label)）…" : "正在导出音频（\(plan.format.label)）…"
        runExport(running, output: output, kind: .audio, status: status)
    }

    private enum ExportKind { case video, audioTrim, audio }

    private func runExport(_ running: FFmpegExportRunning, output: MediaExportDestination, kind: ExportKind, status: String) {
        ffmpegExportProcess = running
        activeDestination = output
        isPreparingExport = false
        isCancellingExport = false
        setExportBusy(true, status: status)
        if kind == .video { beginVideoExportProgress() }
        do {
            try running.start()
        } catch {
            output.discard()
            activeDestination = nil
            ffmpegExportProcess = nil
            setExportBusy(false)
            if kind != .audio { resetVideoExportProgress() }
            presentExportError(kind == .audio ? ABTrimExportError.audioExportFailed(error.localizedDescription) : .ffmpegFailed(error.localizedDescription))
        }
    }

    private func exportCompletion(output: MediaExportDestination, kind: ExportKind) -> @MainActor (Result<Void, ABTrimExportError>) -> Void {
        { [weak self] result in
            guard let self else { output.discard(); return }
            self.finishExport(output: output, kind: kind, result: result)
        }
    }

    private func finishExport(output: MediaExportDestination, kind: ExportKind, result: Result<Void, ABTrimExportError>) {
        guard activeDestination === output else { output.discard(); return }
        activeDestination = nil
        ffmpegExportProcess = nil
        let wasCancelled = isCancellingExport
        isCancellingExport = false
        let result = output.finish(result, cancelled: wasCancelled)
        if wasCancelled {
            if kind != .audio { resetVideoExportProgress() }
            setExportBusy(false, status: VideoExportStatusPresentation.cancelled)
            return
        }
        switch result {
        case .success:
            var status = VideoExportStatusPresentation.completed(destination: output.destinationURL)
            if kind == .video {
                completeVideoExportProgress()
                if let summary = sourcePreservationSummary { status = "已导出 · \(summary)" }
                sourcePreservationSummary = nil
            }
            setExportBusy(false, status: status, isSuccessfulCompletion: true)
        case .failure(let error):
            if kind == .video { resetVideoExportProgress() }
            setExportBusy(false)
            if kind == .audio {
                let details: String
                if case .ffmpegFailed(let message) = error { details = message } else { details = error.localizedDescription }
                presentExportError(ABTrimExportError.audioExportFailed(details))
            } else {
                presentExportError(error)
            }
        }
    }

    @objc func cancelExport(_ sender: Any?) {
        if isPreparingExport, let preparation = exportPreparationTask {
            preparation.cancel()
            exportPreparationTask = nil
            isPreparingExport = false
            setExportBusy(false, status: VideoExportStatusPresentation.cancelled)
            return
        }
        guard let process = ffmpegExportProcess else { return }
        isCancellingExport = true
        cancelExportButton.isEnabled = false
        setExportStatus("正在取消导出…")
        process.cancel()
    }

    private func beginVideoExportProgress() {
        trimExportProgress.isHidden = false
        trimExportProgress.doubleValue = 0
        cancelExportButton.isHidden = false
        cancelExportButton.isEnabled = true
        setExportStatus("导出：0%")
    }

    private func setVideoExportProgress(_ progress: Double) {
        let bounded = min(0.999, max(0, progress))
        trimExportProgress.doubleValue = bounded * 100
        setExportStatus("导出：\(Int((bounded * 100).rounded(.down)))%")
    }

    private func completeVideoExportProgress() {
        trimExportProgress.isHidden = false
        trimExportProgress.doubleValue = 100
        cancelExportButton.isHidden = true
    }

    func resetVideoExportProgress() {
        trimExportProgress.doubleValue = 0
        trimExportProgress.isHidden = true
        cancelExportButton.isHidden = true
        cancelExportButton.isEnabled = true
    }

    func setExportStatus(_ status: String, isSuccessfulCompletion: Bool = false) {
        trimExportStatus.isHidden = status.isEmpty
        trimExportStatus.stringValue = status
        trimExportStatus.font = VideoExportStatusPresentation.statusFont(isSuccessfulCompletion: isSuccessfulCompletion)
        trimExportStatus.textColor = VideoExportStatusPresentation.statusTextColor(isSuccessfulCompletion: isSuccessfulCompletion)
    }

    func updateExportButtons(busy: Bool) {
        trimExportButton.isEnabled = VideoExportButtonPolicy.isEnabled(
            mediaKind: mediaKind,
            isBusy: busy,
            inlineCropActive: inlineCropContext != nil,
            videoScope: currentVideoExportScope(),
            audioRange: currentTrimRange()
        )
        audioExportButton.isEnabled = !busy && inlineCropContext == nil && (mediaKind == .video || mediaKind == .audio)
    }

    func setExportBusy(_ busy: Bool, status: String = "", isSuccessfulCompletion: Bool = false) {
        trimExportButton.title = busy && !activeExportIsAudio ? "正在导出…" : "裁切导出…"
        audioExportButton.title = busy && activeExportIsAudio ? "正在导出…" : "导出音频…"
        cancelExportButton.isHidden = !busy || (exportPreparationTask == nil && ffmpegExportProcess == nil)
        cancelExportButton.isEnabled = !isCancellingExport
        updateExportButtons(busy: busy)
        updateVideoScreenshotButton()
        setExportStatus(status, isSuccessfulCompletion: isSuccessfulCompletion)
    }

    func presentExportError(_ error: Error) {
        setExportStatus(error.localizedDescription)
        guard view.window != nil else { return }
        let alert = NSAlert(error: error)
        alert.beginSheetModal(for: view.window!)
    }

    private func presentFFmpegMissingAlert() {
        setExportStatus(ABTrimExportError.ffmpegUnavailable.localizedDescription)
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "裁切需要 FFmpeg"
        alert.informativeText = "为保证视频任意帧和音频任意时间点的精确 A/B 裁切，本功能使用外部安装的 FFmpeg。应用不会自带或静默安装它。"
        alert.addButton(withTitle: "安装 FFmpeg…")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.openFFmpegInstaller()
        }
    }

    private func openFFmpegInstaller() {
        guard let scriptURL = FFmpegInstallScriptLocator.scriptURL() else {
            presentExportError(ABTrimExportError.ffmpegUnavailable)
            return
        }
        let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app", isDirectory: true)
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([scriptURL], withApplicationAt: terminalURL, configuration: configuration) { [weak self] _, error in
            guard let error else { return }
            Task { @MainActor in self?.presentExportError(ABTrimExportError.ffmpegFailed(error.localizedDescription)) }
        }
    }


    func failExportPreparation(_ error: Error, resetProgress: Bool = true) {
        isPreparingExport = false
        if resetProgress { resetVideoExportProgress() }
        setExportBusy(false)
        presentExportError(error)
    }
}
