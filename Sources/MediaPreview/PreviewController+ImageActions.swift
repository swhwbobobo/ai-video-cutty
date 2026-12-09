import AppKit
@preconcurrency import AVFoundation
import UniformTypeIdentifiers

@MainActor
extension PreviewController {
    func updateVideoScreenshotButton() {
        guard mediaKind == .video else { return }
        // Keep the compact action affordance stable while capture is pending;
        // progress remains visible in trimExportStatus rather than replacing
        // the icon with a text label.
        videoScreenshotButton.toolTip = "截图"
        videoScreenshotButton.setAccessibilityLabel("截图")
        videoScreenshotButton.isEnabled = !videoScreenshotCaptureGate.isPending && !isExporting
    }

    func beginVideoScreenshotCapture() {
        guard mediaKind == .video, videoScreenshotCaptureGate.begin() else { return }
        let requestedTime = player.currentTime()
        guard let asset = player.currentItem?.asset, requestedTime.isValid, !requestedTime.isIndefinite else {
            videoScreenshotCaptureGate.finish()
            updateVideoScreenshotButton()
            presentVideoScreenshotError(VideoFrameScreenshotError.frameUnavailable)
            return
        }

        videoScreenshotGenerator?.cancelAllCGImageGeneration()
        videoScreenshotCommitToken?.invalidate()
        let commitToken = VideoFrameScreenshotCommitToken()
        videoScreenshotCommitToken = commitToken

        let generator = AVAssetImageGenerator(asset: asset)
        // A zero maximum size asks AVFoundation for the source raster, not the
        // player view's scaled presentation. The preferred orientation is
        // baked here before the user rotate/mirror state is applied below.
        generator.maximumSize = .zero
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        videoScreenshotGenerator = generator

        let displayTransform = videoSurface.displayTransform
        let sourceURL = url
        updateVideoScreenshotButton()
        setExportStatus("正在截图…")
        generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: requestedTime)]) { [weak self, commitToken] _, image, _, _, error in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    guard let image else { throw error ?? VideoFrameScreenshotError.frameUnavailable }
                    guard commitToken.isActive else { throw VideoFrameScreenshotError.cancelled }
                    let data = try VideoFrameScreenshotExporter.jpegData(from: image, displayTransform: displayTransform)
                    self?.writeVideoScreenshot(data, beside: sourceURL, commitToken: commitToken)
                } catch {
                    DispatchQueue.main.async { self?.finishVideoScreenshotCapture(commitToken: commitToken, result: .failure(error)) }
                }
            }
        }
    }

    private nonisolated func writeVideoScreenshot(
        _ data: Data,
        beside sourceURL: URL,
        in directory: URL? = nil,
        commitToken: VideoFrameScreenshotCommitToken
    ) {
        let result = Result {
            guard commitToken.isActive else { throw VideoFrameScreenshotError.cancelled }
            let hasScopedAccess = directory?.startAccessingSecurityScopedResource() == true
            defer { if hasScopedAccess { directory?.stopAccessingSecurityScopedResource() } }
            return try VideoFrameScreenshotSavePlan.commitJPEGData(
                data, beside: sourceURL, in: directory,
                authorizeFinalMove: { operation in try commitToken.performIfActive(operation) }
            )
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if directory == nil,
               case .failure(let error) = result,
               case .directoryUnavailable? = error as? VideoFrameScreenshotError,
               self.videoScreenshotCommitToken === commitToken,
               let window = self.view.window {
                self.chooseVideoScreenshotDirectory(for: data, window: window,
                                                    commitToken: commitToken)
                return
            }
            self.finishVideoScreenshotCapture(commitToken: commitToken, result: result)
        }
    }

    private func chooseVideoScreenshotDirectory(
        for data: Data,
        window: NSWindow,
        commitToken: VideoFrameScreenshotCommitToken
    ) {
        setExportStatus("原视频所在文件夹无法写入，请选择截图保存位置。")
        let panel = NSOpenPanel()
        panel.title = "选择截图保存位置"
        panel.message = "无法写入原视频所在的文件夹。请选择另一个文件夹保存刚才截取的 JPG。"
        panel.prompt = "保存到这里"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        let sourceURL = url
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .OK, let directory = panel.url else {
                self.finishVideoScreenshotCapture(
                    commitToken: commitToken,
                    result: .failure(VideoFrameScreenshotError.cancelled)
                )
                return
            }
            self.setExportStatus("正在保存截图…")
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.writeVideoScreenshot(data, beside: sourceURL, in: directory,
                                           commitToken: commitToken)
            }
        }
    }

    private func finishVideoScreenshotCapture(
        commitToken: VideoFrameScreenshotCommitToken,
        result: Result<URL, Error>
    ) {
        guard videoScreenshotCommitToken === commitToken else { return }
        videoScreenshotGenerator = nil
        videoScreenshotCommitToken = nil
        videoScreenshotCaptureGate.finish()
        updateVideoScreenshotButton()

        switch result {
        case .success(let destination):
            setExportStatus("已保存 \(destination.lastPathComponent)")
        case .failure(let error):
            if case .cancelled? = error as? VideoFrameScreenshotError {
                setExportStatus("已取消保存截图。")
            } else {
                presentVideoScreenshotError(error)
            }
        }
    }

    private func presentVideoScreenshotError(_ error: Error) {
        setExportStatus(error.localizedDescription)
        showSaveError(error, title: "截图保存失败")
    }


    @objc func beginImageJPEGConversion(_ sender: Any?) {
        showImageJPEGSavePanel(kind: .conversion)
    }

    @objc func beginImageJPEGCompression(_ sender: Any?) {
        showImageJPEGSavePanel(kind: .compression)
    }

    private func showImageJPEGSavePanel(kind: ImageJPEGSaveKind) {
        guard mediaKind == .image, imageSourceCGImage != nil, let window = view.window else {
            presentImageJPEGError(.sourceUnavailable)
            return
        }
        let proposedURL = ImageJPEGSavePlan.suggestedSiblingURL(for: url, kind: kind)
        let panel = NSSavePanel()
        panel.title = kind == .conversion ? "转换为 JPG" : "压缩图片"
        panel.prompt = "保存新 JPEG"
        panel.directoryURL = proposedURL.deletingLastPathComponent()
        panel.nameFieldStringValue = proposedURL.lastPathComponent
        panel.allowedContentTypes = [.jpeg]
        panel.canCreateDirectories = true
        switch kind {
        case .conversion:
            panel.message = "将以高质量 JPEG（质量 0.95）保存为新文件；当前显示的旋转和镜像会烘焙到完整图片中，不会裁切或覆盖原图。"
            panel.beginSheetModal(for: window) { [weak self] response in
                guard let self, response == .OK, let destination = panel.url else { return }
                self.saveImageJPEG(kind: kind, target: nil, destination: destination.standardizedFileURL)
            }
        case .compression:
            let accessory = ImageCompressionSavePanelAccessory()
            panel.message = "输出为新 JPEG，不会覆盖原图。请填写正的十进制 MB 上限；下方会显示实际文件必须严格小于的安全目标。"
            panel.accessoryView = accessory.view
            panel.beginSheetModal(for: window) { [weak self, accessory] response in
                guard let self, response == .OK, let destination = panel.url else { return }
                guard let target = accessory.target else {
                    self.presentImageJPEGError(.invalidCompressionCap)
                    return
                }
                self.saveImageJPEG(kind: kind, target: target, destination: destination.standardizedFileURL)
            }
        }
    }

    private func saveImageJPEG(kind: ImageJPEGSaveKind, target: ImageJPEGCompressionTarget?, destination: URL) {
        guard let source = imageSourceCGImage else {
            presentImageJPEGError(.sourceUnavailable)
            return
        }
        let outputURL = destination.standardizedFileURL
        guard ["jpg", "jpeg"].contains(outputURL.pathExtension.lowercased()) else {
            presentImageJPEGError(.invalidDestinationExtension)
            return
        }
        do {
            try ImageSavePlan.write(source: url, to: outputURL) { temporary in
                let rendered = try ImageRasterExporter.renderedImage(
                    source: source, plan: ImageExportPlan(displayTransform: imageSurface.displayTransform, crop: nil)
                )
                let data: Data
                switch kind {
                case .conversion:
                    data = try ImageJPEGExporter.conversionData(from: rendered)
                case .compression:
                    guard let target else { throw ImageJPEGExportError.invalidCompressionCap }
                    data = try ImageJPEGExporter.compressedData(from: rendered, target: target)
                    guard data.count < target.safeCapBytes else { throw ImageJPEGExportError.impossibleCompressionCap }
                }
                try data.write(to: temporary, options: .atomic)
            }
        } catch ImageSaveError.newSaveWouldOverwriteSource {
            presentImageJPEGError(.newSaveWouldOverwriteSource)
        } catch ImageSaveError.newSaveDestinationExists {
            presentImageJPEGError(.newSaveDestinationExists)
        } catch let error as ImageJPEGExportError {
            presentImageJPEGError(error)
        } catch {
            presentImageJPEGError(.writeFailed(error.localizedDescription))
        }
    }

    private func presentImageJPEGError(_ error: ImageJPEGExportError) {
        showSaveError(error, title: "JPEG 保存失败")
    }

    @objc func beginImageCropSave(_ sender: Any?) {
        guard mediaKind == .image else { return }
        guard let source = imageSourceCGImage, let window = view.window else {
            presentImageSaveError(ImageSaveError.sourceUnavailable)
            return
        }
        let sourceSize = CGSize(width: source.width, height: source.height)
        let displayTransform = imageSurface.displayTransform
        let plan = ImageExportPlan(displayTransform: displayTransform, crop: nil)
        guard plan.canvasSize(for: sourceSize).width > 0, plan.canvasSize(for: sourceSize).height > 0 else {
            presentImageSaveError(ImageSaveError.sourceUnavailable)
            return
        }
        let preview = displayTransform.transformedPreviewImage(NSImage(cgImage: source, size: sourceSize))
        let editor = CropEditorSheetController(
            sourceSize: plan.canvasSize(for: sourceSize),
            previewImage: preview,
            initialSelection: savedImageCropSelection
        ) { [weak self] result in
            guard let self else { return }
            self.imageCropEditor = nil
            guard case let .selected(crop) = result else { return }
            self.savedImageCropSelection = crop
            self.showImageSaveChoice(crop: crop)
        }
        imageCropEditor = editor
        editor.present(for: window)
    }

    private func showImageSaveChoice(crop: VideoCropSelection?) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "保存裁切后的图片"
        alert.informativeText = "“另存为新文件”默认使用不覆盖原图的同目录编号文件名；只有点击“覆盖保存”才会替换原图。"
        alert.addButton(withTitle: "另存为新文件…")
        alert.addButton(withTitle: "覆盖保存")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                self.showImageSavePanel(crop: crop)
            case .alertSecondButtonReturn:
                self.saveImage(crop: crop, destination: self.url.standardizedFileURL, overwritingSource: true)
            default:
                break
            }
        }
    }

    private func showImageSavePanel(crop: VideoCropSelection?) {
        guard let window = view.window else { return }
        let proposedURL = ImageSavePlan.suggestedSiblingURL(for: url)
        let panel = NSSavePanel()
        panel.title = "另存裁切后的图片"
        panel.prompt = "保存新文件"
        panel.message = "此操作不会覆盖原图；若目标已存在，应用会停止并保留两个已有文件。"
        panel.directoryURL = proposedURL.deletingLastPathComponent()
        panel.nameFieldStringValue = proposedURL.lastPathComponent
        if let type = imageSourceType.flatMap({ UTType($0 as String) }) ?? UTType(filenameExtension: url.pathExtension) {
            panel.allowedContentTypes = [type]
        }
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let destination = panel.url else { return }
            self.saveImage(crop: crop, destination: destination.standardizedFileURL, overwritingSource: false)
        }
    }

    private func saveImage(crop: VideoCropSelection?, destination: URL, overwritingSource: Bool) {
        guard let source = imageSourceCGImage, let sourceType = imageSourceType else {
            presentImageSaveError(ImageSaveError.sourceUnavailable)
            return
        }
        do {
            try ImageSavePlan.write(source: url, to: destination.standardizedFileURL, replacingSource: overwritingSource) { temporary in
                let rendered = try ImageRasterExporter.renderedImage(
                    source: source, plan: ImageExportPlan(displayTransform: imageSurface.displayTransform, crop: crop)
                )
                try ImageRasterExporter.write(rendered, typeIdentifier: sourceType, properties: imageSourceProperties, to: temporary)
            }
        } catch let error as ImageSaveError {
            presentImageSaveError(error)
        } catch {
            presentImageSaveError(ImageSaveError.writeFailed(error.localizedDescription))
        }
    }

    private func presentImageSaveError(_ error: Error) {
        showSaveError(error, title: "图片保存失败")
    }

    private func showSaveError(_ error: Error, title: String) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "好")
        alert.beginSheetModal(for: window)
    }

}
