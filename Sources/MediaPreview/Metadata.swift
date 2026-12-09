import AppKit
import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct MediaMetadata: Equatable, Sendable {
    let row1: [String]
    let row2: [String]
    static let empty = MediaMetadata(row1: [], row2: [])
}

/// Metadata is deliberately presented in monotonic stages.  A slower basic
/// inspection must never replace a richer result that is already on screen.
enum MediaMetadataStage: Int, Comparable, Sendable {
    case provisional
    case native
    case enriched

    static func < (lhs: MediaMetadataStage, rhs: MediaMetadataStage) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct MediaMetadataUpdate: Equatable, Sendable {
    let stage: MediaMetadataStage
    let metadata: MediaMetadata
}

/// A generation token lets the controller reject callbacks that belong to a
/// torn-down (or replaced) inspection without relying on callback timing.
struct MetadataInspectionToken: Sendable {
    private(set) var generation: UInt = 0

    mutating func begin() -> UInt {
        generation &+= 1
        return generation
    }

    mutating func invalidate() {
        generation &+= 1
    }

    func accepts(_ candidate: UInt) -> Bool {
        candidate == generation
    }
}

/// Pure state machine used by the controller and tests. Native and FFprobe
/// inspections run concurrently; each result may only advance the visible
/// stage. A valid enriched result can advance directly from the placeholder so
/// a stalled native request never holds useful metadata hostage.
struct MetadataProgression: Sendable {
    private(set) var stage: MediaMetadataStage = .provisional
    private(set) var metadata: MediaMetadata

    init(provisional: MediaMetadata) {
        metadata = Self.compact(
            provisional,
            fallbackRow1: "MEDIA",
            fallbackRow2: "正在读取媒体信息…"
        )
    }

    static func provisional(fileExtension: String, fallbackType: String, fileSize: Int64?) -> MediaMetadata {
        let trimmedExtension = fileExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        let type = trimmedExtension.isEmpty
            ? (fallbackType.isEmpty ? "MEDIA" : fallbackType.uppercased())
            : trimmedExtension.uppercased()
        return MediaMetadata(
            row1: [type, MetadataFormatter.fileSize(fileSize)].compactMap { $0 },
            row2: ["正在读取媒体信息…"]
        )
    }

    /// Publishes the basic AVFoundation result once, unless richer metadata is
    /// already visible.
    mutating func receiveNative(_ native: MediaMetadata) -> [MediaMetadataUpdate] {
        advance(to: .native, with: native, fallback: "原生媒体信息")
    }

    mutating func receiveFFprobe(_ result: Result<MediaMetadata, MetadataError>) -> [MediaMetadataUpdate] {
        guard case let .success(value) = result, !value.row2.isEmpty || value.row1.count > 1 else { return [] }
        return advance(to: .enriched, with: value, fallback: "扩展媒体信息")
    }

    private mutating func advance(to next: MediaMetadataStage, with value: MediaMetadata, fallback: String) -> [MediaMetadataUpdate] {
        guard next > stage else { return [] }
        metadata = Self.compact(value, fallbackRow1: metadata.row1.first ?? "MEDIA", fallbackRow2: fallback)
        stage = next
        return [MediaMetadataUpdate(stage: next, metadata: metadata)]
    }

    private static func compact(_ metadata: MediaMetadata, fallbackRow1: String, fallbackRow2: String) -> MediaMetadata {
        MediaMetadata(
            row1: metadata.row1.isEmpty ? [fallbackRow1] : metadata.row1,
            row2: metadata.row2.isEmpty ? [fallbackRow2] : metadata.row2
        )
    }
}

enum MetadataFormatter {
    static func bitDepth(from pixelFormat: String?, fallback: String? = nil) -> String? {
        if let fallback, let depth = Int(fallback), depth > 0 { return "\(depth)-bit" }
        guard let pixelFormat else { return nil }
        let format = pixelFormat.lowercased()
        switch format {
        case "rgb48le", "rgb48be", "bgr48le", "bgr48be", "rgba64le", "rgba64be", "bgra64le", "bgra64be": return "16-bit"
        case "rgb24", "bgr24", "rgba", "bgra", "argb", "abgr", "nv12", "nv21", "gray", "gbrp", "gbrap": return "8-bit"
        default: break
        }
        if let depth = format.firstMatch(of: #/(?:p|p[024]|gray|xyz)(9|10|12|14|16)(?:le|be)$/#)?.1 {
            return "\(depth)-bit"
        }
        return format.range(of: #"^yuv[aj]?[0-9]{3}p$"#, options: .regularExpression) != nil ? "8-bit" : nil
    }
    static func chromaSubsampling(from pixelFormat: String?) -> String? {
        guard let pixelFormat = pixelFormat?.lowercased() else { return nil }
        if ["nv12", "nv21"].contains(pixelFormat) || pixelFormat.hasPrefix("p0") { return "4:2:0" }
        if pixelFormat.hasPrefix("p2") { return "4:2:2" }
        if pixelFormat.hasPrefix("p4") { return "4:4:4" }
        for (code, label) in [("420", "4:2:0"), ("422", "4:2:2"), ("444", "4:4:4"), ("411", "4:1:1")]
            where pixelFormat.contains(code) { return label }
        return nil
    }

    private static let transfers = [
        "smpte2084": "PQ", "pq": "PQ", "arib-std-b67": "HLG", "hlg": "HLG",
        "itu_r_2100_hlg": "HLG", "smpte_st_2084_pq": "PQ", "itu_r_709_2": "SDR",
        "bt709": "SDR", "bt470bg": "SDR", "smpte170m": "SDR", "iec61966-2-1": "SDR"
    ]
    private static let colorPrimaries = ["bt2020": "Rec.2020", "itu_r_2020": "Rec.2020", "bt709": "Rec.709", "itu_r_709_2": "Rec.709", "p3_d65": "P3-D65", "smpte432": "P3-D65", "smpte170m": "Rec.601"]
    private static let ranges = ["pc": "Full", "jpeg": "Full", "tv": "Limited", "mpeg": "Limited"]
    private static let codecs = [
        "h264": "H.264", "avc1": "H.264", "hevc": "H.265", "hvc1": "H.265", "hev1": "H.265",
        "mp4a": "AAC", "prores": "ProRes", "apco": "ProRes 422 Proxy", "apcs": "ProRes 422 LT",
        "apcn": "ProRes 422", "apch": "ProRes 422 HQ", "ap4h": "ProRes 4444", "ap4x": "ProRes 4444 XQ"
    ]
    static func transfer(from value: String?) -> String? { value.flatMap { transfers[$0.lowercased()] } }
    static func primaries(from value: String?) -> String? { value.flatMap { colorPrimaries[$0.lowercased()] } }
    static func range(from value: String?) -> String? { value.flatMap { ranges[$0.lowercased()] } }
    static func codec(_ value: String?) -> String? {
        value.map { $0.lowercased() }.map { codecs[$0] ?? $0.uppercased() }
    }
    static func duration(_ seconds: Double?) -> String? {
        guard let seconds, seconds >= 0, let total = Int(exactly: seconds.rounded()) else { return nil }
        if total < 3600 { return String(format: "%02d:%02d", total / 60, total % 60) }
        return String(format: "%lld:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }
    static func fileSize(_ bytes: Int64?) -> String? { bytes.flatMap { $0 < 0 ? nil : ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } }
    static func bitrate(_ bitsPerSecond: Int64?) -> String? {
        guard let bitsPerSecond, bitsPerSecond > 0 else { return nil }
        if bitsPerSecond < 500_000 { return String(format: "%.0f kb/s", Double(bitsPerSecond) / 1_000) }
        return String(format: "%.2f Mb/s", Double(bitsPerSecond) / 1_000_000)
    }
    static func dimensions(_ width: Int64?, _ height: Int64?) -> String? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return "\(width)×\(height)"
    }
    static func sampleRate(_ hz: Double) -> String? {
        hz.isFinite && hz > 0 ? String(format: "%.1f kHz", hz / 1_000) : nil
    }
    static func channels(_ count: Int64) -> String? {
        guard count > 0 else { return nil }
        return count == 1 ? "Mono" : count == 2 ? "Stereo" : "\(count) ch"
    }
    static func preferredVideoBitrate(video: Int64?, format: Int64?) -> Int64? {
        [video, format].first { ($0 ?? 0) > 0 } ?? nil
    }
    static func fps(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let numerator = Double(parts[0]), numerator > 0,
              let denominator = Double(parts.count == 2 ? parts[1] : "1"), denominator.isFinite, denominator > 0 else { return nil }
        return frameRate(numerator / denominator)
    }

    static func frameRate(_ value: Double) -> String? {
        guard value.isFinite, value > 0 else { return nil }
        return String(format: value.rounded() == value ? "%.0f fps" : "%.5g fps", value)
    }
}

struct ImagePreview {
    let raster: CGImage
    let type: CFString?
    let properties: [CFString: Any]?
    let metadata: MediaMetadata

    var image: NSImage { NSImage(cgImage: raster, size: NSSize(width: raster.width, height: raster.height)) }

    static func load(url: URL) -> Self? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              let raster = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let type = CGImageSourceGetType(source)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let metadata = ImageMetadata.parse(properties: properties as? [String: Any] ?? [:],
                                           fileURL: url, typeIdentifier: type as String?)
        return Self(raster: raster, type: type, properties: properties, metadata: metadata)
    }

    static func canDecode(url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceGetCount(source) > 0
    }
}

enum ImageMetadata {
    static func parse(properties: [String: Any], fileURL: URL, typeIdentifier: String? = nil) -> MediaMetadata {
        func number(_ dictionary: [String: Any], _ key: String) -> Double? {
            let raw = (dictionary[key] as? [Any])?.first ?? dictionary[key]
            let value = (raw as? NSNumber)?.doubleValue ?? (raw as? String).flatMap { Double($0) }
            return value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        }
        func integer(_ dictionary: [String: Any], _ key: String) -> Int? {
            number(dictionary, key).flatMap { Int(exactly: $0) }
        }
        func text(_ dictionary: [String: Any], _ key: String) -> String? {
            dictionary[key] as? String
        }
        func dictionary(_ key: String) -> [String: Any] {
            properties[key] as? [String: Any] ?? [:]
        }
        let tiff = dictionary("{TIFF}")
        let exif = dictionary("{Exif}")
        let width = integer(properties, "PixelWidth")
        let height = integer(properties, "PixelHeight")
        let format = typeIdentifier.flatMap { UTType($0)?.preferredFilenameExtension }?.uppercased() ?? (fileURL.pathExtension.isEmpty ? nil : fileURL.pathExtension.uppercased())
        let dimensions = width.flatMap { width in height.map { "\(width)×\($0)" } }
        let megapixels = width.flatMap { width in height.map { String(format: "%.1f MP", Double(width) * Double($0) / 1_000_000) } }
        let dpi = number(properties, "DPIWidth").map { String(format: "%.0f dpi", $0) }
        let orientation = integer(properties, "Orientation").flatMap { (1...8).contains($0) ? $0 : nil }.map { "Orientation \($0)" }
        let alpha = (properties["HasAlpha"] as? NSNumber)?.boolValue == true ? "Alpha" : nil
        let row1 = [format, MetadataFormatter.fileSize((try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value), dimensions, megapixels, integer(properties, "Depth").map { "\($0)-bit" }, text(properties, "ColorModel"), text(properties, "ProfileName"), alpha, orientation, dpi].compactMap { $0 }
        let camera = [text(tiff, "Make"), text(tiff, "Model")].compactMap { $0 }.joined(separator: " ")
        let focalLength = number(exif, "FocalLength").map { String(format: "%.0f mm", $0) }
        let aperture = number(exif, "FNumber").map { String(format: "f/%.1f", $0) }
        let exposure = number(exif, "ExposureTime").flatMap { seconds -> String? in
            guard seconds > 0 else { return nil }
            if seconds >= 1 { return String(format: "%.2f s", seconds) }
            return Int(exactly: (1 / seconds).rounded()).map { "1/\($0) s" }
        }
        let iso = integer(exif, "ISOSpeedRatings").map { "ISO \($0)" }
        let row2 = [camera.isEmpty ? nil : camera, text(exif, "LensModel"), focalLength, aperture, exposure, iso, text(exif, "DateTimeOriginal")].compactMap { $0 }
        return MediaMetadata(row1: row1, row2: row2)
    }
}

enum MetadataError: Error, LocalizedError, Sendable { case unavailable, timedOut, oversized, invalidOutput
    var errorDescription: String? { switch self { case .unavailable: return "ffprobe is unavailable"; case .timedOut: return "ffprobe timed out"; case .oversized: return "ffprobe output exceeded 2 MB"; case .invalidOutput: return "ffprobe returned invalid JSON" } }
}

enum FFprobe {
    static let outputLimit = 2 * 1024 * 1024

    static func candidateURLs(environment: [String: String]) -> [URL] {
        ExternalMediaToolLocator.candidateURLs(named: "ffprobe", environment: environment)
    }

    static func executableURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL? {
        ExternalMediaToolLocator.executableURL(named: "ffprobe", environment: environment, fileManager: fileManager)
    }

    static func inspect(url: URL, completion: @escaping @Sendable (Result<MediaMetadata, MetadataError>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                completion(.success(try inspectBlocking(url: url)))
            } catch let error as MetadataError {
                completion(.failure(error))
            } catch {
                completion(.failure(.invalidOutput))
            }
        }
    }

    static func inspectBlocking(url: URL, executable: URL? = executableURL(),
                                timeout: DispatchTimeInterval = .seconds(5)) throws -> MediaMetadata {
        guard let executable else { throw MetadataError.unavailable }
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("media-preview-\(UUID().uuidString).json")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: outputURL) }
        let handle = try FileHandle(forWritingTo: outputURL)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["-v", "error", "-print_format", "json", "-show_entries",
            "format=size,duration,bit_rate:stream=codec_type,codec_name,codec_tag_string,profile,pix_fmt,bits_per_raw_sample,color_primaries,color_transfer,color_range,width,height,r_frame_rate,avg_frame_rate,bit_rate,sample_rate,channels:stream_disposition=attached_pic", url.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle; process.standardError = handle
        do { try process.run() } catch { throw MetadataError.unavailable }
        let deadline = DispatchTime.now() + timeout
        while process.isRunning {
            let size = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.intValue ?? 0
            if size > outputLimit || DispatchTime.now() >= deadline {
                // This read-only probe owns only a disposable JSON file. A
                // stalled probe may ignore SIGTERM and block this worker forever.
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                throw size > outputLimit ? MetadataError.oversized : MetadataError.timedOut
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        let data = try Data(contentsOf: outputURL, options: .mappedIfSafe)
        guard data.count <= outputLimit else { throw MetadataError.oversized }
        guard process.terminationStatus == 0,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streams = object["streams"] as? [[String: Any]],
              streams.contains(where: { ["audio", "video"].contains($0["codec_type"] as? String ?? "") }) else { throw MetadataError.invalidOutput }
        return parse(object, fileURL: url)
    }

    static func parse(_ object: [String: Any], fileURL: URL) -> MediaMetadata {
        let format = object["format"] as? [String: Any] ?? [:]
        let streams = object["streams"] as? [[String: Any]] ?? []
        let video = streams.first {
            ($0["codec_type"] as? String) == "video" && ($0["disposition"] as? [String: Any])?["attached_pic"] as? Int != 1
        } ?? [:]
        let audio = streams.first { ($0["codec_type"] as? String) == "audio" } ?? [:]
        func string(_ dict: [String: Any], _ key: String) -> String? { dict[key] as? String }
        func int(_ dict: [String: Any], _ key: String) -> Int64? {
            if let number = dict[key] as? NSNumber {
                return CFGetTypeID(number) == CFBooleanGetTypeID() ? nil : Int64(number.stringValue)
            }
            return string(dict, key).flatMap(Int64.init)
        }
        let codecName = string(video, "codec_name")
        let codec: String
        if codecName == "prores", let tag = MetadataFormatter.codec(string(video, "codec_tag_string")), tag.hasPrefix("ProRes ") {
            codec = tag
        } else {
            codec = [MetadataFormatter.codec(codecName), string(video, "profile")].compactMap { $0 }.joined(separator: " ")
        }
        let channels: String? = int(audio, "channels").flatMap(MetadataFormatter.channels)
        let row1 = [fileURL.pathExtension.isEmpty ? nil : fileURL.pathExtension.uppercased(), MetadataFormatter.fileSize(int(format, "size")), MetadataFormatter.duration(Double(string(format, "duration") ?? "")), MetadataFormatter.bitrate(MetadataFormatter.preferredVideoBitrate(video: int(video, "bit_rate"), format: int(format, "bit_rate"))), MetadataFormatter.fps(string(video, "avg_frame_rate")) ?? MetadataFormatter.fps(string(video, "r_frame_rate")), MetadataFormatter.dimensions(int(video, "width"), int(video, "height"))].compactMap { $0 }
        let row2 = [codec.isEmpty ? nil : codec, MetadataFormatter.bitDepth(from: string(video, "pix_fmt"), fallback: string(video, "bits_per_raw_sample")), MetadataFormatter.chromaSubsampling(from: string(video, "pix_fmt")), MetadataFormatter.primaries(from: string(video, "color_primaries")), MetadataFormatter.transfer(from: string(video, "color_transfer")), MetadataFormatter.range(from: string(video, "color_range")), MetadataFormatter.codec(string(audio, "codec_name")), int(audio, "sample_rate").flatMap { MetadataFormatter.sampleRate(Double($0)) }, channels].compactMap { $0 }
        return MediaMetadata(row1: row1, row2: row2)
    }
}

/// The bundled app must remain useful on machines without Homebrew/ffprobe.  This
/// intentionally uses only AVFoundation data that macOS exposes for the asset.
enum NativeMediaMetadata {
    static func inspect(url: URL) async -> MediaMetadata {
        let asset = AVURLAsset(url: url)
        async let durationValue = try? asset.load(.duration)
        async let videoTracks = try? asset.loadTracks(withMediaType: .video)
        async let audioTracks = try? asset.loadTracks(withMediaType: .audio)
        let duration = await durationValue?.seconds
        let video = await videoTracks?.first
        let audio = await audioTracks?.first
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)

        let size = try? await video?.load(.naturalSize)
        let fps = try? await video?.load(.nominalFrameRate)
        let videoBitrateValue = try? await video?.load(.estimatedDataRate)
        let audioBitrateValue = try? await audio?.load(.estimatedDataRate)
        let videoFormat = try? await video?.load(.formatDescriptions).first
        let audioFormat = try? await audio?.load(.formatDescriptions).first

        let videoCodec = videoFormat.map { fourCC(CMFormatDescriptionGetMediaSubType($0)) }
        let audioCodec = audioFormat.map { fourCC(CMFormatDescriptionGetMediaSubType($0)) }
        let extensions = videoFormat.flatMap { CMFormatDescriptionGetExtensions($0) as? [CFString: Any] } ?? [:]
        let colorPrimaries = extensions[kCMFormatDescriptionExtension_ColorPrimaries] as? String
        let transfer = extensions[kCMFormatDescriptionExtension_TransferFunction] as? String
        let ycbcr = extensions[kCMFormatDescriptionExtension_YCbCrMatrix] as? String
        let audioDescriptionPointer = audioFormat.flatMap(CMAudioFormatDescriptionGetStreamBasicDescription)
        let sampleRate = audioDescriptionPointer.map { $0.pointee.mSampleRate }
        let channels = audioDescriptionPointer.flatMap { MetadataFormatter.channels(Int64($0.pointee.mChannelsPerFrame)) }
        let dimensions = size.flatMap { MetadataFormatter.dimensions(Int64(exactly: $0.width.rounded()), Int64(exactly: $0.height.rounded())) }
        let row1 = [
            url.pathExtension.isEmpty ? "Media" : url.pathExtension.uppercased(),
            MetadataFormatter.fileSize(fileSize),
            MetadataFormatter.duration(duration),
            MetadataFormatter.bitrate((videoBitrateValue ?? audioBitrateValue).flatMap { Int64(exactly: $0.rounded(.towardZero)) }),
            fps.flatMap { MetadataFormatter.frameRate(Double($0)) },
            dimensions
        ].compactMap { $0 }
        let row2: [String] = [
            videoCodec.flatMap(MetadataFormatter.codec),
            MetadataFormatter.primaries(from: colorPrimaries),
            MetadataFormatter.transfer(from: transfer),
            ycbcr.map { "YCbCr \($0)" },
            audioCodec.flatMap(MetadataFormatter.codec),
            sampleRate.flatMap(MetadataFormatter.sampleRate),
            channels
        ].compactMap { $0 }
        return MediaMetadata(row1: row1, row2: row2)
    }

    private static func fourCC(_ value: FourCharCode) -> String {
        let bytes: [UInt8] = [UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
        let text = String(bytes: bytes, encoding: .macOSRoman)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? String(format: "0x%08X", value) : text
    }
}

/// The controller receives these operations as a value so stage behavior can
/// be exercised without launching a process or waiting on real media I/O.
struct MediaMetadataInspector: Sendable {
    typealias NativeInspector = @Sendable (URL) async -> MediaMetadata
    typealias EnrichedInspector = @Sendable (URL, @escaping @Sendable (Result<MediaMetadata, MetadataError>) -> Void) -> Void

    let inspectNative: NativeInspector
    let inspectEnriched: EnrichedInspector

    static let live = MediaMetadataInspector(
        inspectNative: { url in await NativeMediaMetadata.inspect(url: url) },
        inspectEnriched: { url, completion in FFprobe.inspect(url: url, completion: completion) }
    )
}
