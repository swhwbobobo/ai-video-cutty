import AppKit
@preconcurrency import AVFoundation
import UniformTypeIdentifiers

enum AudioExportFormat: String, CaseIterable {
    case wav, mp3, aac = "m4a"

    static let `default` = Self.wav
    var fileExtension: String { rawValue }
    var contentType: UTType { UTType(filenameExtension: rawValue) ?? .data }

    var label: String {
        switch self {
        case .wav: return "WAV（PCM）"
        case .mp3: return "MP3"
        case .aac: return "AAC（M4A）"
        }
    }

    var encodingDescription: String {
        switch self {
        case .wav: return "16-bit PCM WAV"
        case .mp3: return "MP3 VBR q2"
        case .aac: return "AAC 256 kb/s M4A"
        }
    }

    var codecArguments: [String] {
        switch self {
        case .wav: return ["-c:a", "pcm_s16le"]
        case .mp3: return ["-c:a", "libmp3lame", "-q:a", "2"]
        case .aac: return ["-c:a", "aac", "-b:a", "256k"]
        }
    }
}

/// Audio export decodes the source audio once and writes the user-selected
/// output format. Full exports retain the full source; A/B exports retain the
/// same selected interval.
struct FFmpegAudioExportPlan: Equatable {
    let format: AudioExportFormat
    let timeRange: CMTimeRange?

    static func make(sourceURL _: URL, timeRange: CMTimeRange?, format: AudioExportFormat = .default) -> FFmpegAudioExportPlan {
        FFmpegAudioExportPlan(format: format, timeRange: timeRange)
    }

    var fileExtension: String { format.fileExtension }
    var isABExport: Bool { timeRange != nil }

    var savePanelMessage: String {
        let scope = isABExport ? "A/B 范围" : "整段音频"
        return "导出 \(scope)为 \(format.encodingDescription)。"
    }

    func suggestedFilename(for sourceURL: URL) -> String {
        let suffix = isABExport ? "-AB音频" : "-音频"
        return "\(sourceURL.deletingPathExtension().lastPathComponent)\(suffix).\(fileExtension)"
    }

    func arguments(sourceURL: URL, destinationURL: URL, fastStart: Bool = true) -> [String] {
        var arguments = FFmpegTrimExportPlan.progressArguments + ["-i", sourceURL.path]
        if let timeRange {
            arguments += FFmpegTrimExportPlan.rangeArguments(timeRange)
        }
        arguments += ["-map", "0:a:0?", "-vn", "-map_metadata", "0"] + format.codecArguments
        if fastStart && format == .aac { arguments += ["-movflags", "+faststart"] }
        return arguments + ["-n", destinationURL.path]
    }
}

@MainActor
final class AudioExportFormatSavePanelAccessory: NSObject {
    let view: NSStackView

    private let savePanel: NSSavePanel
    private let sourceURL: URL
    private let basePlan: FFmpegAudioExportPlan
    private let formatControl = NSPopUpButton(frame: .zero, pullsDown: false)

    init(savePanel: NSSavePanel, sourceURL: URL, basePlan: FFmpegAudioExportPlan) {
        self.savePanel = savePanel
        self.sourceURL = sourceURL
        self.basePlan = basePlan
        let label = NSTextField(labelWithString: "格式：")
        view = NSStackView(views: [label, formatControl])
        super.init()

        view.orientation = .horizontal
        view.alignment = .centerY
        view.spacing = 8
        formatControl.addItems(withTitles: AudioExportFormat.allCases.map(\.label))
        formatControl.selectItem(at: AudioExportFormat.allCases.firstIndex(of: basePlan.format) ?? 0)
        formatControl.target = self
        formatControl.action = #selector(formatChanged(_:))
        refreshSavePanel()
    }

    var selectedPlan: FFmpegAudioExportPlan {
        FFmpegAudioExportPlan.make(sourceURL: sourceURL, timeRange: basePlan.timeRange, format: selectedFormat)
    }

    private var selectedFormat: AudioExportFormat {
        let formats = AudioExportFormat.allCases
        guard formats.indices.contains(formatControl.indexOfSelectedItem) else { return .default }
        return formats[formatControl.indexOfSelectedItem]
    }

    @objc private func formatChanged(_ sender: Any?) {
        refreshSavePanel()
    }

    private func refreshSavePanel() {
        let plan = selectedPlan
        savePanel.message = plan.savePanelMessage
        savePanel.nameFieldStringValue = plan.suggestedFilename(for: sourceURL)
        savePanel.allowedContentTypes = [plan.format.contentType]
    }
}

enum ABTrimExportError: LocalizedError {
    case noTracks
    case noAudioTrack
    case ffmpegUnavailable
    case destinationAlreadyExists
    case wouldOverwriteSource
    case ffmpegFailed(String)
    case targetSizeExceeded(targetBytes: Int64, actualBytes: Int64)
    case audioExportFailed(String)

    var errorDescription: String? {
        switch self {
        case .noTracks: return "未找到可导出的音频或视频轨道。"
        case .noAudioTrack: return "未找到可导出的音频轨道。"
        case .ffmpegUnavailable: return "未找到可用的 FFmpeg。请按“使用说明”运行“安装 FFmpeg.command”，完成后重新打开此窗口再导出。"
        case .destinationAlreadyExists: return "目标文件已存在；请使用其他文件名。"
        case .wouldOverwriteSource: return "不能覆盖正在预览的原始文件。"
        case .ffmpegFailed(let details): return details.isEmpty ? "FFmpeg 裁切导出失败。" : "FFmpeg 裁切导出失败：\(details)"
        case let .targetSizeExceeded(targetBytes, actualBytes):
            return "目标大小未能达成：最终文件 \(VideoTargetSizeExportPlan.displayMegabytes(actualBytes)) MB，超过 \(VideoTargetSizeExportPlan.displayMegabytes(targetBytes)) MB 上限。请提高目标大小后重试。"
        case .audioExportFailed(let details):
            let detail = details.isEmpty ? "FFmpeg 未返回错误详情。" : details
            return "音频导出失败：\(detail)"
        }
    }
}

/// Finds optional external media tools without using a shell. The app never
/// bundles a binary. Its current user-managed installer directory wins; the
/// prior Finder Media Preview directory remains a migration fallback before
/// standard locations and PATH, so both FFmpeg and FFprobe resolve as a pair.
enum ExternalMediaToolLocator {
    static func candidateURLs(named executableName: String, environment: [String: String]) -> [URL] {
        let homeDirectory = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        let applicationSupportDirectory = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        let userManagedDirectory = applicationSupportDirectory
            .appendingPathComponent("AI Video Cutty/bin", isDirectory: true)
        let legacyUserManagedDirectory = applicationSupportDirectory
            .appendingPathComponent("Finder Media Preview/bin", isDirectory: true)
        let standardPaths = [
            userManagedDirectory.appendingPathComponent(executableName).path,
            legacyUserManagedDirectory.appendingPathComponent(executableName).path,
            "/opt/homebrew/bin/\(executableName)",
            "/usr/local/bin/\(executableName)",
            "/usr/bin/\(executableName)"
        ]
        let pathEntries = environment["PATH"]?.split(separator: ":").map(String.init).filter { !$0.isEmpty } ?? []
        let urls = standardPaths.map(URL.init(fileURLWithPath:)) + pathEntries.map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(executableName) }
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    static func executableURL(
        named executableName: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL? {
        candidateURLs(named: executableName, environment: environment).first { fileManager.isExecutableFile(atPath: $0.path) }
    }
}

enum FFmpegLocator {
    static func candidateURLs(environment: [String: String]) -> [URL] {
        ExternalMediaToolLocator.candidateURLs(named: "ffmpeg", environment: environment)
    }

    static func firstExecutableURL(candidates: [URL], isExecutable: (URL) -> Bool) -> URL? {
        candidates.first(where: isExecutable)
    }

    static func executableURL(environment: [String: String] = ProcessInfo.processInfo.environment, fileManager: FileManager = .default) -> URL? {
        firstExecutableURL(
            candidates: candidateURLs(environment: environment),
            isExecutable: { fileManager.isExecutableFile(atPath: $0.path) }
        )
    }
}


enum VideoExportEncoding: Equatable {
    case quality
    case targetSize(pass: Int, videoBitrate: Int, audioBitrate: Int, passLogURL: URL)

    var isFirstPass: Bool {
        if case let .targetSize(pass, _, _, _) = self { return pass == 1 }
        return false
    }
}

/// The transform/explicit-compression plan keeps the requested time range
/// exact by decoding and re-encoding. Time-only preservation is routed through
/// SmartTrimInvocation instead. Video quality here is H.264 CRF 18 plus AAC 192 kb/s;
/// audio is encoded in its standard output format (AAC 256 kb/s, MP3 VBR q2,
/// or 16-bit PCM WAV). This is intentionally not a byte-for-byte lossless path.
struct FFmpegTrimExportPlan: Equatable {
    enum Kind: Equatable { case video, audio }

    let kind: Kind
    let fileExtension: String
    static let supportedPlaybackRates: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2, 4, 8]

    static let progressArguments = ["-hide_banner", "-nostdin", "-progress", "pipe:1", "-nostats", "-loglevel", "error"]

    static func rangeArguments(_ range: CMTimeRange) -> [String] {
        ["-ss", timestamp(range.start.seconds), "-t", timestamp(range.duration.seconds)]
    }

    private var audioFormat: AudioExportFormat { AudioExportFormat(rawValue: fileExtension) ?? .aac }

    static func make(sourceURL: URL, mediaKind: MediaKind) -> FFmpegTrimExportPlan? {
        switch mediaKind {
        case .video:
            let sourceExtension = sourceURL.pathExtension.lowercased()
            let extensionToUse = ["mp4", "mov", "m4v", "mkv"].contains(sourceExtension) ? sourceExtension : "mp4"
            return FFmpegTrimExportPlan(kind: .video, fileExtension: extensionToUse)
        case .audio:
            let sourceExtension = sourceURL.pathExtension.lowercased()
            let extensionToUse = (AudioExportFormat(rawValue: sourceExtension) ?? .aac).fileExtension
            return FFmpegTrimExportPlan(kind: .audio, fileExtension: extensionToUse)
        case .image, .unsupported:
            return nil
        }
    }

    var savePanelMessage: String {
        switch kind {
        case .video:
            return "视频导出：FFmpeg 将视频以 H.264（CRF 18）高质量重编码；不是原码流无损直拷贝。"
        case .audio:
            return "精确 A/B 音频裁切：导出为 \(audioFormat.encodingDescription)；不是原始码流直拷贝。"
        }
    }

    static func normalizedPlaybackRate(_ candidate: Double) -> Double {
        supportedPlaybackRates.first { abs($0 - candidate) < 0.000_1 } ?? 1
    }

    static func playbackRateDescription(_ rate: Double) -> String {
        let normalized = normalizedPlaybackRate(rate)
        return "\(filterNumber(normalized))×"
    }

    static func atempoFilter(for playbackRate: Double) -> String? {
        var remaining = normalizedPlaybackRate(playbackRate)
        guard abs(remaining - 1) > 0.000_1 else { return nil }
        var factors: [Double] = []
        while remaining > 2 {
            factors.append(2)
            remaining /= 2
        }
        factors.append(remaining)
        return factors.map { "atempo=\(filterNumber($0))" }.joined(separator: ",")
    }

    func suggestedVideoFilename(for sourceURL: URL, scope: VideoExportScope, playbackRate: Double) -> String {
        let scopeSuffix = scope.isAB ? "-AB剪辑" : "-整片"
        let rate = Self.normalizedPlaybackRate(playbackRate)
        let rateSuffix = abs(rate - 1) > 0.000_1 ? "-\(Self.filterNumber(rate))x" : ""
        return "\(sourceURL.deletingPathExtension().lastPathComponent)\(scopeSuffix)\(rateSuffix).\(fileExtension)"
    }

    func suggestedVideoOutputURL(for sourceURL: URL, scope: VideoExportScope, playbackRate: Double) -> URL {
        let source = sourceURL.standardizedFileURL
        return source.deletingLastPathComponent().appendingPathComponent(
            suggestedVideoFilename(for: source, scope: scope, playbackRate: playbackRate),
            isDirectory: false
        )
    }

    func videoSavePanelTitle(scope: VideoExportScope, playbackRate: Double) -> String {
        let scopeTitle = scope.isAB ? "导出 A-B 视频" : "导出整段视频"
        let rate = Self.normalizedPlaybackRate(playbackRate)
        return abs(rate - 1) > 0.000_1 ? "\(scopeTitle) · \(Self.playbackRateDescription(rate))" : scopeTitle
    }

    func videoSavePanelMessage(scope: VideoExportScope, playbackRate: Double, sourceHasAudio: Bool, muteExport: Bool = false) -> String {
        let rate = Self.normalizedPlaybackRate(playbackRate)
        let speedLine = abs(rate - 1) > 0.000_1
            ? (sourceHasAudio ? "播放速度：\(Self.playbackRateDescription(rate))；视频和音频将同步变速。" : "播放速度：\(Self.playbackRateDescription(rate))。")
            : "播放速度：1×。"
        let audioLine = sourceHasAudio
            ? "音频轨将以 AAC 192 kb/s 重新编码并与视频同步。"
            : (muteExport ? "静音导出：输出文件不包含音轨。" : "源文件没有音频轨，将只导出视频画面。")
        return "\(scope.chineseDescription)导出：FFmpeg 将视频以 H.264（CRF 18）高质量重编码；不是原码流无损直拷贝。\n\(speedLine)\n\(audioLine)"
    }

    /// Full scope omits seek/truncate flags; A/B scope limits source decode
    /// before filters. Spatial transforms precede crop, resolution scaling,
    /// A/B selection, speed, and finally generated padding.
    func arguments(
        sourceURL: URL,
        destinationURL: URL,
        scope: VideoExportScope,
        crop: VideoCropSelection? = nil,
        displayTransform: VideoDisplayTransform = VideoDisplayTransform(),
        playbackRate: Double = 1,
        sourceHasAudio: Bool,
        durationPadding: VideoExportDurationPadding? = nil,
        outputResolution: VideoExportResolutionPlan? = nil,
        canvasFit: VideoCanvasFitPlan? = nil,
        encoding: VideoExportEncoding = .quality
    ) -> [String] {
        guard kind == .video else {
            return arguments(
                sourceURL: sourceURL,
                destinationURL: destinationURL,
                timeRange: scope.sourceRange,
                crop: crop,
                displayTransform: displayTransform
            )
        }
        let rate = Self.normalizedPlaybackRate(playbackRate)
        var spatialFilters = displayTransform.ffmpegFilterComponents
        if let canvasFit {
            if let fitFilter = canvasFit.ffmpegFilter { spatialFilters.append(fitFilter) }
        } else {
            spatialFilters += crop.map { [$0.ffmpegFilter] } ?? []
            if let scaleFilter = outputResolution?.ffmpegFilter { spatialFilters.append(scaleFilter) }
        }
        var videoFilters = spatialFilters
        let hasDurationPadding = durationPadding?.hasPadding == true
        let selectionStart = Self.timestamp(scope.sourceRange.start.seconds)
        if hasDurationPadding {
            // Do not combine source input seeking with generated padding.
            // Some FFmpeg builds stall on that combination. Filter from the
            // movie clock. Both tracks must keep their distance from A, even
            // when their first selected samples arrive at different times.
            let selectionEnd = Self.timestamp(scope.sourceRange.end.seconds)
            // A selection before the first picture has no frame for tpad's
            // clone mode. Only in that case prepend a black segment through B.
            // A rejected first frame leaves the prefix empty (clone needs a
            // frame), so concat keeps the normal source presentation times.
            // The downstream trim stops the blank stream exactly at B.
            videoFilters.append("split[body][first];[first]trim=end_frame=1,select='gte(t,\(selectionEnd))',"
                + "drawbox=color=black:t=fill,setpts=0,tpad=stop_mode=clone:stop=-1[blank];"
                + "[blank][body]concat=n=2:v=1:a=0")
            // An audio track can continue after the last source picture. Make
            // the rest of this bounded selection black, even if A lies after
            // the video track and trim would otherwise return no picture.
            videoFilters.append("tpad=stop_duration=\(selectionEnd):stop_mode=add:color=black")
            videoFilters.append("trim=start=\(selectionStart):end=\(selectionEnd)")
            videoFilters.append("setpts=PTS-\(selectionStart)/TB")
        }
        if abs(rate - 1) > 0.000_1 {
            videoFilters.append("setpts=PTS/\(Self.filterNumber(rate))")
        }
        if let durationPadding, let paddingFilter = durationPadding.videoFilter {
            let target = Self.timestamp(durationPadding.targetDuration)
            videoFilters.append(paddingFilter)
            videoFilters.append("trim=end=\(target)")
        }
        var arguments = Self.progressArguments
        let needsSpeedLimitedABOutput = scope.isAB && abs(rate - 1) > 0.000_1
        let needsInputLimitedABRange = needsSpeedLimitedABOutput && !hasDurationPadding
        if let inputRange = scope.inputRange, needsInputLimitedABRange {
            // The established non-padding A/B speed path still uses input
            // range flags for efficiency. Padded exports intentionally do
            // not: their absolute trim/atrim filters own range selection.
            arguments += Self.rangeArguments(inputRange)
        }
        arguments += ["-i", sourceURL.path]
        if let inputRange = scope.inputRange, !needsInputLimitedABRange && !hasDurationPadding {
            arguments += Self.rangeArguments(inputRange)
        }
        let includesAudio = sourceHasAudio && !encoding.isFirstPass
        arguments += ["-map", "0:v:0?"]
        if includesAudio { arguments += ["-map", "0:a?"] }
        arguments += ["-map_metadata", "0"]
        if hasDurationPadding {
            // A speed change can place more than one real frame inside an
            // input-frame tick. Preserve their retimed PTS in the encoder.
            arguments += ["-fps_mode:v", "vfr", "-enc_time_base:v", "filter"]
        }
        if !videoFilters.isEmpty {
            arguments += ["-vf", videoFilters.joined(separator: ",")]
        }
        // setpts only changes timestamps; clear rotation metadata only after
        // a spatial transform or crop has baked pixels into the output.
        if !spatialFilters.isEmpty {
            arguments += ["-metadata:s:v:0", "rotate=0"]
        }
        if includesAudio {
            var audioFilters: [String] = []
            if hasDurationPadding {
                // Mirror video trimming/reset before atempo and silent
                // extension so real audio stays aligned with real footage.
                audioFilters += [
                    "atrim=start=\(Self.timestamp(scope.sourceRange.start.seconds)):duration=\(Self.timestamp(scope.sourceDuration))",
                    "asetpts=PTS-\(selectionStart)/TB",
                    "aresample=first_pts=0"
                ]
            }
            if let atempo = Self.atempoFilter(for: rate) {
                audioFilters.append(atempo)
            }
            if let paddingFilter = durationPadding?.audioFilter {
                audioFilters.append(paddingFilter)
            }
            // Do not append apad or a final audio atrim/asetpts guard here.
            // FFmpeg 8 can hang when a finite tpad video chain is muxed with
            // that padded audio chain. For tail padding the audio stream
            // naturally ends after real footage; the black-video remainder is
            // silent. For head padding adelay already gives the required
            // leading silence without truncating delayed real audio.
            if !audioFilters.isEmpty {
                arguments += ["-af", audioFilters.joined(separator: ",")]
            }
        }
        switch encoding {
        case .quality:
            arguments += ["-c:v", "libx264", "-crf", "18", "-preset", "medium", "-pix_fmt", "yuv420p"]
            if includesAudio {
                arguments += ["-c:a", "aac", "-b:a", "192k"]
            }
        case let .targetSize(pass, videoBitrate, audioBitrate, passLogURL):
            arguments += [
                "-c:v", "libx264",
                "-b:v", "\(videoBitrate)",
                "-maxrate", "\(videoBitrate)",
                "-bufsize", "\(videoBitrate * 2)",
                "-preset", "medium",
                "-pix_fmt", "yuv420p",
                "-pass", "\(pass)",
                "-passlogfile", passLogURL.path
            ]
            if includesAudio {
                arguments += ["-c:a", "aac", "-b:a", "\(audioBitrate)"]
            } else if encoding.isFirstPass {
                arguments += ["-an"]
            }
        }
        if let durationPadding, durationPadding.hasPadding {
            // Keep source video/audio and generated black/silent padding to
            // the exact requested final duration. This supersedes the A/B
            // speed cap below when both conditions apply.
            arguments += ["-t", Self.timestamp(durationPadding.targetDuration)]
        } else if needsSpeedLimitedABOutput {
            arguments += ["-t", Self.timestamp(scope.outputDuration(playbackRate: rate))]
        }
        if ["mp4", "m4v", "mov"].contains(fileExtension), !encoding.isFirstPass {
            arguments += ["-movflags", "+faststart"]
        }
        // First pass intentionally writes only to /dev/null. `-n` would
        // reject that existing device path, while `-y` remains scoped to it.
        if encoding.isFirstPass { arguments += ["-f", "null"] }
        return arguments + [encoding.isFirstPass ? "-y" : "-n", destinationURL.path]
    }

    /// Compatibility path retained for standalone audio trimming and callers
    /// that always represented video as an A/B range.
    func arguments(sourceURL: URL, destinationURL: URL, timeRange: CMTimeRange, crop: VideoCropSelection? = nil, displayTransform: VideoDisplayTransform = VideoDisplayTransform()) -> [String] {
        if kind == .audio {
            return FFmpegAudioExportPlan(format: audioFormat, timeRange: timeRange)
                .arguments(sourceURL: sourceURL, destinationURL: destinationURL, fastStart: false)
        }
        return arguments(sourceURL: sourceURL, destinationURL: destinationURL, scope: .ab(timeRange),
                         crop: crop, displayTransform: displayTransform, sourceHasAudio: true)
    }

    private static func filterNumber(_ rate: Double) -> String {
        rate.rounded() == rate ? String(Int(rate)) : String(rate)
    }

    private static func timestamp(_ seconds: Double) -> String {
        String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), seconds)
    }
}

/// Buffers FFmpeg's line-oriented progress protocol. Pipes are allowed to
/// split a line anywhere, so each chunk is retained until a newline arrives.
struct FFmpegProgressParser {
    private var pending = Data()

    mutating func consume(_ data: Data, totalSeconds: Double, onStatus: (String) -> Void = { _ in }) -> [Double] {
        pending.append(data)
        var values: [Double] = []
        while let newline = pending.firstIndex(of: 10) {
            let line = String(decoding: pending.prefix(upTo: newline), as: UTF8.self)
            pending.removeSubrange(...newline)
            if line.hasPrefix("cutty_status=") {
                onStatus(String(line.dropFirst("cutty_status=".count)))
            } else {
                let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard text.hasPrefix("out_time_us="), totalSeconds.isFinite, totalSeconds > 0,
                      let microseconds = Double(text.dropFirst("out_time_us=".count)), microseconds.isFinite else { continue }
                // Reserve 100% for a successful process exit.
                values.append(min(0.999, max(0, microseconds / (totalSeconds * 1_000_000))))
            }
        }
        if pending.count > 32_768 { pending.removeAll() }
        return values
    }
}

/// Resolves a user-managed FFmpeg by path and executable permission only.
/// Do not start a version probe here: the user's actual export is the only
/// FFmpeg process this app should launch, and its existing launch-error path
/// reports an unusable binary immediately.
enum FFmpegAvailability {
    static func locateExecutable(
        candidates: [URL],
        isExecutable: @escaping @Sendable (URL) -> Bool
    ) async -> URL? {
        await Task.detached(priority: .utility) {
            FFmpegLocator.firstExecutableURL(candidates: candidates, isExecutable: isExecutable)
        }.value
    }

    static func locateExecutable(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> URL? {
        await locateExecutable(
            candidates: FFmpegLocator.candidateURLs(environment: environment),
            isExecutable: { FileManager.default.isExecutableFile(atPath: $0.path) }
        )
    }
}

enum VideoExportStatusPresentation {
    static let cancelled = "已取消导出"
    static let statusFontSize: CGFloat = 10

    static func completed(destination: URL) -> String {
        let filename = destination.lastPathComponent
        return filename.isEmpty ? "已完成" : "已完成 · \(filename)"
    }

    static func statusTextColor(isSuccessfulCompletion: Bool) -> NSColor {
        isSuccessfulCompletion ? .systemGreen : .secondaryLabelColor
    }

    static func statusFont(isSuccessfulCompletion: Bool) -> NSFont {
        .systemFont(ofSize: statusFontSize, weight: isSuccessfulCompletion ? .semibold : .regular)
    }
}

/// Keeps FFmpeg's asynchronous pipes off the UI thread and reports machine-
/// readable `-progress pipe:1` output. No command string or shell is involved.
final class FFmpegTrimProcess: @unchecked Sendable {
    private let process = Process()
    private let progressPipe = Pipe()
    private let errorPipe = Pipe()
    private var stderr = Data()
    private var progressParser = FFmpegProgressParser()
    private let totalSeconds: Double
    private let onProgress: @MainActor (Double) -> Void
    private let onStatus: @MainActor (String) -> Void
    private let onCompletion: @MainActor (Result<Void, ABTrimExportError>) -> Void

    init(executableURL: URL, arguments: [String], totalSeconds: Double, standardInput: FileHandle? = nil, onProgress: @escaping @MainActor (Double) -> Void, onStatus: @escaping @MainActor (String) -> Void = { _ in }, onCompletion: @escaping @MainActor (Result<Void, ABTrimExportError>) -> Void) {
        self.totalSeconds = totalSeconds
        self.onProgress = onProgress
        self.onStatus = onStatus
        self.onCompletion = onCompletion
        process.executableURL = executableURL
        process.arguments = arguments
        if let standardInput { process.standardInput = standardInput }
        process.standardOutput = progressPipe
        process.standardError = errorPipe
    }

    func start() throws {
        let readers = DispatchGroup()
        let queue = DispatchQueue.global(qos: .utility)
        // A very short-lived child can exit before run() returns. Register both
        // drains before allowing its completion to run, including on launch failure.
        readers.enter()
        defer { readers.leave() }
        process.terminationHandler = { [weak self] completed in
            readers.notify(queue: queue) { [weak self] in self?.finish(completed) }
        }
        try process.run()
        queue.async(group: readers) { [self] in drain(progressPipe, consume: consumeProgress) }
        queue.async(group: readers) { [self] in drain(errorPipe, consume: consumeError) }
    }

    private func drain(_ pipe: Pipe, consume: (Data) -> Void) {
        let handle = pipe.fileHandleForReading
        while true {
            let data = handle.availableData
            if data.isEmpty { return }
            consume(data)
        }
    }

    func cancel() {
        guard process.isRunning else { return }
        process.terminate()
    }

    private func consumeProgress(_ data: Data) {
        var statuses: [String] = []
        let values = progressParser.consume(data, totalSeconds: totalSeconds) { statuses.append($0) }
        guard !values.isEmpty || !statuses.isEmpty else { return }
        DispatchQueue.main.async { [onProgress, onStatus, statuses] in
            for value in values { onProgress(value) }
            for status in statuses { onStatus(status) }
        }
    }

    private func consumeError(_ data: Data) {
        stderr.append(data)
        // Keep enough diagnostic text for the alert without allowing a broken
        // encoder to grow memory indefinitely.
        if stderr.count > 32_768 { stderr.removeFirst(stderr.count - 32_768) }
    }

    private func finish(_ completed: Process) {
        let result: Result<Void, ABTrimExportError>
        if completed.terminationReason == .exit && completed.terminationStatus == 0 {
            result = .success(())
        } else {
            result = .failure(.ffmpegFailed(String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        DispatchQueue.main.async { [onCompletion] in onCompletion(result) }
    }
}

/// Both the ordinary CRF exporter and the target-size exporter expose the
/// same cancellation surface to the controller. The latter only adds a finite
/// two-pass/retry coordinator; it still delegates every FFmpeg launch and
/// progress pipe to `FFmpegTrimProcess`.
@MainActor
protocol FFmpegExportRunning: AnyObject {
    func start() throws
    func cancel()
}

extension FFmpegTrimProcess: FFmpegExportRunning {}

/// Keeps two-pass outputs and logs in a private directory beside the destination.
/// Oversized files are retried at a lower video bitrate, preserving audio.
@MainActor
final class FFmpegTargetSizeProcess: FFmpegExportRunning {
    private enum State { case ready, running, cancelling, finished }
    private let request: VideoExportRequest
    private let destinationURL: URL
    private let sizePlan: VideoTargetSizeExportPlan
    private let fileManager: FileManager
    private let onProgress: @MainActor (Double) -> Void
    private let onStatus: @MainActor (String) -> Void
    private let onCompletion: @MainActor (Result<Void, ABTrimExportError>) -> Void
    private var state = State.ready
    private var activeProcess: FFmpegTrimProcess?
    private var workingDirectory: URL?

    init(
        request: VideoExportRequest, destinationURL: URL, sizePlan: VideoTargetSizeExportPlan,
        fileManager: FileManager = .default,
        onProgress: @escaping @MainActor (Double) -> Void,
        onStatus: @escaping @MainActor (String) -> Void,
        onCompletion: @escaping @MainActor (Result<Void, ABTrimExportError>) -> Void
    ) {
        self.request = request
        self.destinationURL = destinationURL
        self.sizePlan = sizePlan
        self.fileManager = fileManager
        self.onProgress = onProgress
        self.onStatus = onStatus
        self.onCompletion = onCompletion
    }

    func start() throws {
        guard state == .ready else { return }
        state = .running
        let directory = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".cutty-two-pass-\(UUID().uuidString)", isDirectory: true)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            workingDirectory = directory
            try launch(pass: 1, attempt: 1, bitrate: sizePlan.initialVideoBitrate, in: directory)
        } catch {
            // The caller handles synchronous launch failures; no completion is due.
            cleanUp()
            throw error
        }
    }

    func cancel() {
        switch state {
        case .ready: finish(.failure(.ffmpegFailed("已取消导出。")))
        case .running:
            state = .cancelling
            activeProcess?.cancel()
        case .cancelling, .finished: break
        }
    }

    private func launch(pass: Int, attempt: Int, bitrate: Int, in directory: URL) throws {
        let suffix = destinationURL.pathExtension.isEmpty ? request.context.plan.fileExtension : destinationURL.pathExtension
        let output = directory.appendingPathComponent("output.\(suffix)")
        let encoding = VideoExportEncoding.targetSize(pass: pass, videoBitrate: bitrate, audioBitrate: sizePlan.audioBitrate,
            passLogURL: directory.appendingPathComponent("pass-\(attempt)"))
        let runner = FFmpegTrimProcess(
            executableURL: request.context.executableURL,
            arguments: request.arguments(to: pass == 1 ? URL(fileURLWithPath: "/dev/null") : output, encoding: encoding),
            totalSeconds: request.durationPadding.targetDuration,
            onProgress: { [weak self] fraction in
                guard let self, state == .running else { return }
                let bounded = max(0, min(1, fraction))
                onProgress(pass == 1 ? 0.42 * bounded : 0.42 + 0.56 * bounded)
            },
            onCompletion: { [self] result in
                guard state == .running else { return finish(.failure(.ffmpegFailed("已取消导出。"))) }
                do {
                    try result.get()
                    if pass == 1 { return try launch(pass: 2, attempt: attempt, bitrate: bitrate, in: directory) }
                    let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    guard let size, size > 0 else { throw ABTrimExportError.ffmpegFailed("没有生成有效的临时输出文件。") }
                    let bytes = Int64(size)
                    if sizePlan.isWithinTarget(actualBytes: bytes) {
                        // The output is a same-volume sibling. Exclusive publication protects a competing writer.
                        guard renamex_np(output.path, destinationURL.path, UInt32(RENAME_EXCL)) == 0 else {
                            throw ABTrimExportError.ffmpegFailed("无法保存导出文件：\(String(cString: strerror(errno)))")
                        }
                        finish(.success(()))
                    } else {
                        guard attempt < VideoTargetSizeExportPlan.maximumAttempts,
                              let next = sizePlan.retryVideoBitrate(current: bitrate, actualBytes: bytes) else {
                            throw ABTrimExportError.targetSizeExceeded(targetBytes: sizePlan.targetBytes, actualBytes: bytes)
                        }
                        try fileManager.removeItem(at: output)
                        try launch(pass: 1, attempt: attempt + 1, bitrate: next, in: directory)
                    }
                } catch {
                    finish(.failure(error as? ABTrimExportError ?? .ffmpegFailed(error.localizedDescription)))
                }
            }
        )
        activeProcess = runner
        try runner.start()
        // Deliver status after launch so a UI-triggered cancellation always has a live child.
        if pass == 1 { onProgress(0) }
        onStatus("两遍编码：第 \(pass) 遍（尝试 \(attempt)/\(VideoTargetSizeExportPlan.maximumAttempts)）")
    }

    private func cleanUp() {
        state = .finished
        activeProcess = nil
        if let workingDirectory { try? fileManager.removeItem(at: workingDirectory) }
    }

    private func finish(_ result: Result<Void, ABTrimExportError>) {
        guard state != .finished else { return }
        cleanUp()
        Task { @MainActor [onCompletion] in onCompletion(result) }
    }
}


@MainActor
struct InlineVideoCropExportContext {
    var scope: VideoExportScope
    let plan: FFmpegTrimExportPlan
    let executableURL: URL
    let displayTransform: VideoDisplayTransform
    let sourceHasAudio: Bool
}

@MainActor
struct VideoExportRequest {
    let context: InlineVideoCropExportContext
    let sourceURL: URL
    let crop: VideoCropSelection?
    let playbackRate: Double
    let durationPadding: VideoExportDurationPadding
    let outputResolution: VideoExportResolutionPlan
    let canvasFit: VideoCanvasFitPlan?
    let targetSizePlan: VideoTargetSizeExportPlan?
    let muteExport: Bool

    var includesAudio: Bool { context.sourceHasAudio && !muteExport }
    var preservesSource: Bool {
        VideoSourcePreservationPolicy.shouldPreserve(
            crop: crop, displayTransform: context.displayTransform, playbackRate: playbackRate,
            durationPadding: durationPadding, outputResolution: outputResolution,
            canvasFit: canvasFit, targetSizePlan: targetSizePlan
        )
    }

    func arguments(to destination: URL, encoding: VideoExportEncoding = .quality) -> [String] {
        context.plan.arguments(
            sourceURL: sourceURL, destinationURL: destination, scope: context.scope,
            crop: crop, displayTransform: context.displayTransform, playbackRate: playbackRate,
            sourceHasAudio: includesAudio, durationPadding: durationPadding,
            outputResolution: outputResolution, canvasFit: canvasFit, encoding: encoding
        )
    }

    var savePanelMessage: String {
        var message = preservesSource
            ? VideoSourcePreservationPolicy.savePanelMessage(muteExport: muteExport)
            : context.plan.videoSavePanelMessage(scope: context.scope, playbackRate: playbackRate, sourceHasAudio: includesAudio, muteExport: muteExport)
        if let canvasFit {
            message += "\n导出画幅：完整源画面适应 \(canvasFit.outputDimensions.description) 画布，空白区域填黑。"
        } else if let crop {
            message += "\n导出画幅：\(crop.title)（\(crop.rasterDescription)）。"
        } else {
            message += "\n导出画幅：原始画幅（不裁切）。"
        }
        let scalingDescription: String
        if let canvasFit {
            scalingDescription = canvasFit.allowUpscaling ? "完整画面等比缩放适应画布" : "完整画面适应，最多原始像素大小"
        } else {
            scalingDescription = outputResolution.scalesContent ? "画面等比缩放填满画布" : "素材保持原始像素大小；居中裁切或补黑"
        }
        message += "\n输出画布：\(outputResolution.outputDimensions.description)（\(scalingDescription)）。"
        if durationPadding.hasPadding {
            let paddingKind = durationPadding.placement.isFirstFrameFreeze ? "首帧冻结" : "黑场"
            message += "\n目标时长：\(VideoExportDurationPadding.displaySeconds(durationPadding.targetDuration)) 秒；\(durationPadding.placement.chineseDescription)补 \(VideoExportDurationPadding.displaySeconds(durationPadding.paddingDuration)) 秒\(paddingKind)（无声）。"
        }
        if let targetSizePlan {
            let audioBudget = includesAudio ? "AAC \(targetSizePlan.audioBitrate / 1_000) kb/s 音频已纳入预算" : (muteExport ? "静音导出，不含音轨" : "源文件无音频轨")
            message += "\n目标文件大小：\(targetSizePlan.targetDescription)；将以 H.264 两遍编码并在完成后核对实际字节数，\(audioBudget)。"
        }
        return message
    }
}
