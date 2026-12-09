import Foundation

/// A target-size request explicitly opts into compression. Otherwise a true
/// time-only export must use the preservation path, never an encoder fallback.
enum VideoSourcePreservationPolicy {
    static func shouldPreserve(
        crop: VideoCropSelection?,
        displayTransform: VideoDisplayTransform,
        playbackRate: Double,
        durationPadding: VideoExportDurationPadding,
        outputResolution: VideoExportResolutionPlan,
        canvasFit: VideoCanvasFitPlan?,
        targetSizePlan: VideoTargetSizeExportPlan?
    ) -> Bool {
        guard targetSizePlan == nil, displayTransform.isIdentity,
              abs(playbackRate - 1) < 0.0001, !durationPadding.hasPadding else { return false }
        if let canvasFit { return canvasFit.ffmpegFilter == nil }
        let changesCrop = crop.map { $0.sourceRect.origin != .zero || $0.sourceRect.size != $0.canvasSize } ?? false
        return !changesCrop && outputResolution.ffmpegFilter == nil
    }

    static func savePanelMessage(muteExport: Bool) -> String {
        let audio = muteExport ? "输出不包含音轨。" : "音频保留原码流，切点按音频包对齐。"
        return "原码流保留优先：HEVC 和 ProRes 使用原码流裁切；H.264 完整帧组直接复制，A/B 两端仅在必要时以 CRF 18 重编码。若选区没有可复制的帧组，该选区全部属于边界。\(audio)校验失败会停止，不会擅自整段压缩。"
    }
}

struct SmartTrimInvocation {
    let executableURL: URL
    let arguments: [String]

    /// The descriptor dies with the preview and its worker, even after an
    /// abnormal exit. Each preview owns an independent source frame index.
    static func makeWindowFrameIndex() -> FileHandle? {
        guard let stream = tmpfile() else { return nil }
        defer { fclose(stream) }
        let descriptor = fcntl(fileno(stream), F_DUPFD_CLOEXEC, 3)
        return descriptor < 0 ? nil : FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    static func clearWindowHEVCReceipt(_ file: FileHandle?) {
        guard let descriptor = file?.fileDescriptor else { return }
        var bytes = [UInt8](repeating: 0, count: 4)
        if pread(descriptor, &bytes, 4, 0) == 4, bytes == Array("HVC1".utf8) {
            _ = ftruncate(descriptor, 0)
        }
    }

    static func make(
        ffmpegURL: URL,
        sourceURL: URL,
        destinationURL: URL,
        scope: VideoExportScope,
        muteExport: Bool = false,
        windowOutputURL: URL? = nil,
        scriptURL: URL? = Bundle.main.url(forResource: "smart_trim", withExtension: "py"),
        pythonURL: URL? = ExternalMediaToolLocator.executableURL(named: "python3"),
        ffprobeURL: URL? = ExternalMediaToolLocator.executableURL(named: "ffprobe")
    ) throws -> SmartTrimInvocation {
        guard let scriptURL, FileManager.default.fileExists(atPath: scriptURL.path) else {
            throw ABTrimExportError.ffmpegFailed("应用缺少智能裁切组件，请重新安装完整应用；未改用整段压缩。")
        }
        guard let pythonURL, let ffprobeURL else {
            throw ABTrimExportError.ffmpegFailed("保留原码流导出需要本机 Python 3 和 ffprobe；未改用整段压缩。")
        }
        func seconds(_ value: Double) -> String {
            String(format: "%.9f", locale: Locale(identifier: "en_US_POSIX"), value)
        }
        var arguments = [
            "-I", scriptURL.path, "--ffmpeg", ffmpegURL.path, "--ffprobe", ffprobeURL.path,
            "--source", sourceURL.path, "--destination", destinationURL.path,
            "--start", seconds(scope.sourceRange.start.seconds), "--end", seconds(scope.sourceRange.end.seconds)
        ]
        if let helper = Bundle.main.executableURL {
            arguments += ["--native-helper", helper.path]
            // A worker loaded by a preview predating this command must not
            // launch that preview's GUI to find out whether it is supported.
            if Bundle.main.bundleIdentifier == "local.codex.finder-media-preview" {
                arguments += ["--prores-index-helper", helper.path]
            }
        }
        if let windowOutputURL { arguments += ["--window-frame-index", "--window-hevc-output", windowOutputURL.path] }
        if !scope.isAB { arguments.append("--full") }
        if muteExport { arguments.append("--mute") }
        return SmartTrimInvocation(executableURL: pythonURL, arguments: arguments)
    }
}
