import Foundation
import AVFoundation

/// Private subprocess entry point used by the smart-trim worker. AVFoundation
/// retains Dolby Vision configuration and MOV edit lists during passthrough.
enum NativePassthroughTrim {
    static func run(arguments: [String]) -> Int32 {
        func fail(_ message: String) -> Int32 {
            FileHandle.standardError.write(Data((message + "\n").utf8))
            return 1
        }
        guard arguments.count == 5,
              let start = Double(arguments[2]), let end = Double(arguments[3]),
              start.isFinite, end.isFinite, start >= 0, end > start else {
            return fail("原码流裁切参数无效。")
        }
        let source = URL(fileURLWithPath: arguments[0])
        let destination = URL(fileURLWithPath: arguments[1])
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            return fail("目标已存在，未覆盖。")
        }
        let asset = AVURLAsset(url: source)
        let exportAsset: AVAsset
        if arguments[4] == "mute" {
            guard let video = asset.tracks(withMediaType: .video).first else { return fail("无法读取视频轨。") }
            let composition = AVMutableComposition()
            guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                return fail("无法创建静音视频轨。")
            }
            do {
                try track.insertTimeRange(CMTimeRange(start: .zero, duration: asset.duration), of: video, at: .zero)
            } catch { return fail("无法准备静音导出：\(error.localizedDescription)") }
            track.preferredTransform = video.preferredTransform
            exportAsset = composition
        } else {
            exportAsset = asset
        }
        guard let session = AVAssetExportSession(asset: exportAsset, presetName: AVAssetExportPresetPassthrough) else {
            return fail("系统无法为此素材创建原码流裁切。")
        }
        let fileType: AVFileType = destination.pathExtension.lowercased() == "mov" ? .mov : .mp4
        guard session.supportedFileTypes.contains(fileType) else { return fail("原码流不能保存为所选文件格式。") }
        session.outputURL = destination
        session.outputFileType = fileType
        session.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600_000),
                                        duration: CMTime(seconds: end - start, preferredTimescale: 600_000))
        let completed = DispatchSemaphore(value: 0)
        session.exportAsynchronously { completed.signal() }
        completed.wait()
        guard session.status == .completed else {
            return fail("系统原码流裁切失败：\(session.error?.localizedDescription ?? "未知错误")")
        }
        return 0
    }
}

extension NativePassthroughTrim {
    /// Ordinary nonfragmented MOV with one physically complete media-data atom.
    /// A sample cursor can advertise the original length even after truncation.
    private static func mediaDataRange(_ url: URL) throws -> Range<Int64>? {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        guard end <= Int64.max else { return nil }
        var offset: UInt64 = 0
        var range: Range<Int64>?
        var movieCount = 0
        var atoms = 0
        while offset < end {
            atoms += 1
            guard atoms <= 4096 else { return nil }
            try file.seek(toOffset: offset)
            guard let header = try file.read(upToCount: 16), header.count >= 8 else { return nil }
            let type = String(decoding: header[4..<8], as: UTF8.self)
            var size = header.prefix(4).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            var headerSize: UInt64 = 8
            if size == 1 {
                guard header.count == 16 else { return nil }
                size = header.suffix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                headerSize = 16
            } else if size == 0 {
                size = end - offset
            }
            guard size >= headerSize, size <= end - offset, type != "moof" else { return nil }
            if type == "mdat" {
                guard range == nil else { return nil }
                range = Int64(offset + headerSize)..<Int64(offset + size)
            }
            if type == "moov" { movieCount += 1 }
            offset += size
        }
        return movieCount == 1 ? range : nil
    }

    /// Metadata-only source index. Return nonzero without output for unsupported
    /// layouts. The worker still verifies the selected demuxed payloads with ffprobe.
    static func proresIndex(arguments: [String]) -> Int32 {
        guard arguments.count == 5 else { return 1 }
        let id = arguments[1]
        let trackID = id.hasPrefix("0x") ? Int32(id.dropFirst(2), radix: 16) : Int32(id)
        guard let trackID, trackID > 0, let scale = Int32(arguments[2]), scale > 0,
              let start = Int64(arguments[3]), let count = Int(arguments[4]),
              (1...500_000).contains(count) else { return 1 }
        let url = URL(fileURLWithPath: arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
        guard let media = try? mediaDataRange(url) else { return 1 }
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let codecs: Set<FourCharCode> = [kCMVideoCodecType_AppleProRes422Proxy, kCMVideoCodecType_AppleProRes422LT,
            kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes422HQ,
            kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes4444XQ]
        guard let track = asset.track(withTrackID: trackID), track.mediaType == .video,
              let formats = track.formatDescriptions as? [CMFormatDescription], formats.count == 1,
              codecs.contains(CMFormatDescriptionGetMediaSubType(formats[0])),
              let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return 1 }
        // Cursors expose media time. Support one full linear edit, optionally
        // following an empty leading edit. In particular, don't index hidden preroll.
        let segments = track.segments
        guard let edit = segments.last, !edit.isEmpty,
              segments.count == 1 || (segments.count == 2 && segments[0].isEmpty),
              edit.timeMapping.source.start == .zero,
              edit.timeMapping.source.duration == edit.timeMapping.target.duration else { return 1 }
        let mapping = edit.timeMapping
        guard mapping.source.duration.isNumeric, mapping.target.start.isNumeric else { return 1 }
        var result = "{\"packets\":["
        var previousEnd = media.lowerBound
        var previousTime: Int64?
        var storageURL: URL?
        var frameCount = 0
        var mediaEnd = CMTime.invalid
        repeat {
            let pts = cursor.presentationTimeStamp
            let range = cursor.currentSampleStorageRange
            guard frameCount < count, pts.isNumeric, pts.epoch == 0, pts == cursor.decodeTimeStamp,
                  pts >= .zero, pts < mapping.source.end, cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue,
                  range.offset >= previousEnd, range.offset < media.upperBound, range.length > 0,
                  range.length <= media.upperBound - range.offset,
                  let storage = cursor.currentChunkStorageURL else { return 1 }
            if storage != storageURL {
                guard storage.isFileURL, storage.standardizedFileURL.resolvingSymlinksInPath() == url else { return 1 }
                storageURL = storage
            }
            let mapped = CMTimeAdd(pts, mapping.target.start)
            let tick = CMTimeConvertScale(mapped, timescale: scale, method: .default)
            guard tick.isNumeric, tick == mapped else { return 1 }
            if let previousTime {
                guard tick.value > previousTime else { return 1 }
                result.append(",")
            } else if pts != .zero || tick.value != start {
                return 1
            }
            result += "{\"pts\":\(tick.value),\"pos\":\"\(range.offset)\",\"size\":\"\(range.length)\",\"flags\":\"K__\"}"
            mediaEnd = CMTimeAdd(pts, cursor.currentSampleDuration)
            previousTime = tick.value
            previousEnd = range.offset + range.length
            frameCount += 1
        } while cursor.stepInDecodeOrder(byCount: 1) == 1
        guard frameCount == count, mediaEnd.isNumeric, mediaEnd == mapping.source.end else { return 1 }
        result += "]}"
        FileHandle.standardOutput.write(Data(result.utf8))
        return 0
    }
}
