@preconcurrency import AVFoundation
import AppKit
import CryptoKit
import XCTest
@testable import MediaPreview

final class SmartTrimTests: XCTestCase {
    @MainActor
    func testPreviewIndexIsWritableAcrossWorkersAndPrivateToOneWindow() async throws {
        let first = try XCTUnwrap(SmartTrimInvocation.makeWindowFrameIndex())
        let second = try XCTUnwrap(SmartTrimInvocation.makeWindowFrameIndex())
        let python = try XCTUnwrap(ExternalMediaToolLocator.executableURL(named: "python3"))
        let script = """
        import os, sys
        assert os.fstat(0).st_nlink == 0
        assert os.pread(0, 255, 0) == sys.argv[1].encode()
        assert os.pwrite(0, b'saved', 0) == 5
        """
        for (index, expected) in [(first, ""), (first, "saved"), (second, "")] {
            var process: FFmpegTrimProcess?
            let result: Result<Void, ABTrimExportError> = await withCheckedContinuation { reply in
                process = FFmpegTrimProcess(executableURL: python, arguments: ["-I", "-c", script, expected],
                    totalSeconds: 1, standardInput: index, onProgress: { _ in },
                    onCompletion: { reply.resume(returning: $0) })
                do { try process?.start() } catch { reply.resume(returning: .failure(.ffmpegFailed(error.localizedDescription))) }
            }
            withExtendedLifetime(process) {}
            try result.get()
        }
    }

    func testPreservationPolicyOnlyLeavesTimeEditsOnDefaultPath() throws {
        let scope = VideoExportScope.full(sourceDuration: 9)
        let padding = try VideoExportDurationPadding.make(scope: scope, playbackRate: 1, targetDuration: 9, placement: .tail)
        let resolution = try VideoExportResolutionPlan.make(inputSize: CGSize(width: 1280, height: 720), preset: .original)
        func eligible(crop: VideoCropSelection? = nil, transform: VideoDisplayTransform = .init(), rate: Double = 1, paddingPlan: VideoExportDurationPadding? = nil, output: VideoExportResolutionPlan? = nil, size: VideoTargetSizeExportPlan? = nil) -> Bool {
            VideoSourcePreservationPolicy.shouldPreserve(crop: crop, displayTransform: transform, playbackRate: rate, durationPadding: paddingPlan ?? padding, outputResolution: output ?? resolution, canvasFit: nil, targetSizePlan: size)
        }
        XCTAssertTrue(eligible())
        let sameSize = try VideoExportResolutionPlan.make(inputSize: resolution.inputDimensions.size, preset: .p720, scalesContent: true)
        XCTAssertTrue(eligible(output: sameSize))
        XCTAssertFalse(eligible(rate: 1.5))
        XCTAssertFalse(eligible(transform: VideoDisplayTransform(quarterTurnsClockwise: 1)))
        XCTAssertFalse(eligible(output: try VideoExportResolutionPlan.make(inputSize: resolution.inputDimensions.size, preset: .p1080)))
        XCTAssertFalse(eligible(size: try VideoTargetSizeExportPlan.make(decimalMegabytes: 1, duration: 9, sourceHasAudio: true)))
        XCTAssertFalse(eligible(paddingPlan: try VideoExportDurationPadding.make(scope: scope, playbackRate: 1, targetDuration: 10, placement: .tail)))
        XCTAssertFalse(eligible(crop: VideoCropSelection(preset: .square, sourceRect: CGRect(x: 280, y: 0, width: 720, height: 720), canvasSize: CGSize(width: 1280, height: 720))))
        XCTAssertTrue(eligible(crop: VideoCropSelection(preset: .widescreenSixteenByNine, sourceRect: CGRect(x: 0, y: 0, width: 1280, height: 720), canvasSize: CGSize(width: 1280, height: 720))))
    }

    private var scriptURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/smart_trim.py")
    }

    func testSmartTrimInvocationIsIsolatedAndDoesNotUseAShell() throws {
        let ffmpeg = try XCTUnwrap(FFmpegLocator.executableURL())
        let ffprobe = try XCTUnwrap(ExternalMediaToolLocator.executableURL(named: "ffprobe"))
        let plan = try SmartTrimInvocation.make(ffmpegURL: ffmpeg, sourceURL: URL(fileURLWithPath: "/tmp/quote ' $(touch nope).mp4"), destinationURL: URL(fileURLWithPath: "/tmp/new output.mp4"), scope: .full(sourceDuration: 9), scriptURL: scriptURL, pythonURL: URL(fileURLWithPath: "/usr/bin/python3"), ffprobeURL: ffprobe)
        XCTAssertEqual(plan.arguments.first, "-I")
        XCTAssertTrue(plan.arguments.contains("/tmp/quote ' $(touch nope).mp4"))
        XCTAssertFalse(plan.arguments.contains("-c"))
        XCTAssertFalse(plan.arguments.contains("--mute"))
        let muted = try SmartTrimInvocation.make(ffmpegURL: ffmpeg, sourceURL: URL(fileURLWithPath: "/tmp/source.mp4"), destinationURL: URL(fileURLWithPath: "/tmp/output.mp4"), scope: .full(sourceDuration: 9), muteExport: true, scriptURL: scriptURL, pythonURL: URL(fileURLWithPath: "/usr/bin/python3"), ffprobeURL: ffprobe)
        XCTAssertTrue(muted.arguments.contains("--mute"))
        XCTAssertThrowsError(try SmartTrimInvocation.make(ffmpegURL: plan.executableURL, sourceURL: plan.executableURL, destinationURL: plan.executableURL, scope: .full(sourceDuration: 9), scriptURL: nil))
    }

    private func nativeFrames(_ url: URL, onTime: (CMTime) -> Void = { _ in }) async throws -> [SHA256.Digest] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var hashes: [SHA256.Digest] = []
        while let sample = output.copyNextSampleBuffer(), let buffer = CMSampleBufferGetImageBuffer(sample) {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
            var hash = SHA256()
            for y in 0..<CVPixelBufferGetHeight(buffer) {
                hash.update(data: Data(bytes: base.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer)), count: CVPixelBufferGetWidth(buffer) * 4))
            }
            hashes.append(hash.finalize())
            onTime(CMSampleBufferGetPresentationTimeStamp(sample))
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }
        XCTAssertEqual(reader.status, .completed, reader.error?.localizedDescription ?? "native decode failed")
        return hashes
    }

    @MainActor
    func testMutedReencodeAndTargetSizeExportsOmitSourceAudio() async throws {
        let ffmpeg = try XCTUnwrap(FFmpegLocator.executableURL())
        let directory = try testDirectory()
        let source = directory.appendingPathComponent("source.mp4")
        try runTestCommand(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=1", "-f", "lavfi", "-i", "sine=frequency=440:duration=1", "-c:v", "libx264", "-c:a", "aac", "-shortest", "-n", source.path])
        let scope = VideoExportScope.full(sourceDuration: 1)
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: source, mediaKind: .video))
        let ordinary = directory.appendingPathComponent("ordinary.mp4")
        try runTestCommand(ffmpeg, plan.arguments(sourceURL: source, destinationURL: ordinary, scope: scope, playbackRate: 1.5, sourceHasAudio: false))
        let ordinaryAsset = AVURLAsset(url: ordinary)
        let ordinaryAudio = try await ordinaryAsset.loadTracks(withMediaType: .audio)
        let ordinaryVideo = try await ordinaryAsset.loadTracks(withMediaType: .video)
        XCTAssertTrue(ordinaryAudio.isEmpty)
        XCTAssertEqual(ordinaryVideo.count, 1)
        let padding = try VideoExportDurationPadding.make(scope: scope, playbackRate: 1, targetDuration: 1, placement: .tail)
        let resolution = try VideoExportResolutionPlan.make(inputSize: CGSize(width: 160, height: 90), preset: .original)
        let sizePlan = try VideoTargetSizeExportPlan.make(decimalMegabytes: 0.1, duration: 1, sourceHasAudio: false)
        XCTAssertEqual(sizePlan.audioBitrate, 0)
        let target = directory.appendingPathComponent("size.mp4")
        let context = InlineVideoCropExportContext(scope: scope, plan: plan, executableURL: ffmpeg,
                                                 displayTransform: .init(), sourceHasAudio: false)
        let request = VideoExportRequest(context: context, sourceURL: source, crop: nil, playbackRate: 1,
                                         durationPadding: padding, outputResolution: resolution, canvasFit: nil,
                                         targetSizePlan: sizePlan, muteExport: false)
        var runner: FFmpegTargetSizeProcess?
        let result: Result<Void, ABTrimExportError> = await withCheckedContinuation { continuation in
            runner = FFmpegTargetSizeProcess(request: request, destinationURL: target, sizePlan: sizePlan,
                onProgress: { _ in }, onStatus: { _ in }, onCompletion: { continuation.resume(returning: $0) })
            do { try runner?.start() } catch { continuation.resume(returning: .failure(.ffmpegFailed(error.localizedDescription))) }
        }
        withExtendedLifetime(runner) {}
        try result.get()
        let targetAsset = AVURLAsset(url: target)
        let targetAudio = try await targetAsset.loadTracks(withMediaType: .audio)
        let targetVideo = try await targetAsset.loadTracks(withMediaType: .video)
        XCTAssertTrue(targetAudio.isEmpty)
        XCTAssertEqual(targetVideo.count, 1)
    }

    func testNativeH264PassthroughShortGOPAndVFRFrameAlignedSelections() async throws {
        let ffmpeg = try XCTUnwrap(FFmpegLocator.executableURL())
        let ffprobe = try XCTUnwrap(ExternalMediaToolLocator.executableURL(named: "ffprobe"))
        let python = try XCTUnwrap(ExternalMediaToolLocator.executableURL(named: "python3"))
        let helper = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/release/MediaPreview")
        guard let binary = try? Data(contentsOf: helper),
              binary.range(of: Data("--cutty-native-trim".utf8)) != nil else {
            throw XCTSkip("Build the native MediaPreview release helper first")
        }
        let directory = try testDirectory()
        for variable in [false, true] {
            let base = directory.appendingPathComponent("base-\(variable).mp4")
            let source = directory.appendingPathComponent("delayed-\(variable).mp4")
            let filter = variable ? ["-vf", "select=not(eq(mod(n\\,7)\\,0))", "-fps_mode", "passthrough"] : []
            try runTestCommand(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=96x64:r=24:d=3",
                                        "-f", "lavfi", "-i", "sine=frequency=473:sample_rate=48000:duration=3"]
                               + filter + ["-c:v", "libx264", "-threads", "1", "-bf", "3", "-g", "12",
                                           "-x264-params", "b-adapt=0:scenecut=0", "-c:a", "aac", base.path])
            try runTestCommand(ffmpeg, ["-v", "error", "-itsoffset", "0.125", "-i", base.path, "-i", base.path,
                                        "-map", "0:v", "-map", "1:a", "-c", "copy", source.path])
            var times = [CMTime]()
            let frames = try await nativeFrames(source) { times.append($0) }
            let alignedStart = variable ? times[8] : CMTime(value: 13, timescale: 24)
            let alignedEnd = variable ? times[32] : CMTime(value: 19, timescale: 24)
            let selected = times.indices.filter { times[$0] >= alignedStart && times[$0] < alignedEnd }
            let a = variable ? times[7].seconds + 0.01 : alignedStart.seconds
            let b = variable ? times[31].seconds + 0.01 : alignedEnd.seconds
            for muted in [false, true] {
                let output = directory.appendingPathComponent("cut-\(variable)-\(muted).mov")
                let log = try runTestCommand(python, ["-I", scriptURL.path, "--ffmpeg", ffmpeg.path,
                    "--ffprobe", ffprobe.path, "--native-helper", helper.path, "--source", source.path,
                    "--destination", output.path, "--start", String(a), "--end", String(b)]
                    + (muted ? ["--mute"] : []), stdoutOnly: true)
                XCTAssertTrue(log.contains("视频未重编码"), "VFR=\(variable), mute=\(muted), tools=\(ffmpeg.path), range=\(a)..<\(b)\n\(log)")
                var actualTimes = [CMTime]()
                let actual = try await nativeFrames(output) { actualTimes.append($0) }
                XCTAssertEqual(actual, selected.map { frames[$0] }, "VFR=\(variable), mute=\(muted)")
                for (index, actual) in zip(selected, actualTimes) {
                    XCTAssertEqual(CMTimeCompare(times[index] - alignedStart, actual), 0)
                }
                let audio = try await AVURLAsset(url: output).loadTracks(withMediaType: .audio)
                XCTAssertEqual(audio.count, muted ? 0 : 1)
            }
        }
    }

    func testSmartTrimDecodesInNativeMacOSAndRetainsCopiedPixels() async throws {
        let ffmpeg = try XCTUnwrap(FFmpegLocator.executableURL())
        let ffprobe = try XCTUnwrap(ExternalMediaToolLocator.executableURL(named: "ffprobe"))
        let python = try XCTUnwrap(ExternalMediaToolLocator.executableURL(named: "python3"))
        let directory = try testDirectory()
        let source = directory.appendingPathComponent("source.mp4")
        let result = directory.appendingPathComponent("result.mp4")
        try runTestCommand(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=4", "-c:v", "libx264", "-crf", "16", "-g", "24", "-sc_threshold", "0", "-bf", "3", "-n", source.path])
        try runTestCommand(python, ["-I", scriptURL.path, "--ffmpeg", ffmpeg.path, "--ffprobe", ffprobe.path, "--source", source.path, "--destination", result.path, "--start", "0.25", "--end", "3.625"])
        let original = try await nativeFrames(source)
        let exported = try await nativeFrames(result)
        XCTAssertEqual(original.count, 96)
        XCTAssertEqual(exported.count, 81)
        if original.count == 96, exported.count == 81 {
            // Source frames 24..<72 are complete interior GOPs, offset by A=6.
            XCTAssertEqual(Array(original[24..<72]), Array(exported[18..<66]))
        }
        // Optional operator-supplied regression fixture; never alters it or
        // saves output beside it, and no user-specific path is checked in.
        if let path = ProcessInfo.processInfo.environment["CUTTY_NATIVE_FIXTURE"] {
            let fixture = URL(fileURLWithPath: path)
            let fixtureFrames = try await nativeFrames(fixture)
            let fixtureTracks = try await AVURLAsset(url: fixture).loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(fixtureTracks.first)
            let fps = try await track.load(.nominalFrameRate)
            let count = min(90, fixtureFrames.count - 1)
            XCTAssertGreaterThan(count, 0)
            let fixtureResult = directory.appendingPathComponent("fixture-result.mp4")
            let log = try runTestCommand(python, ["-I", scriptURL.path, "--ffmpeg", ffmpeg.path, "--ffprobe", ffprobe.path, "--source", fixture.path, "--destination", fixtureResult.path, "--start", "0", "--end", String(Double(count) / Double(fps))], stdoutOnly: true)
            let decoded = try await nativeFrames(fixtureResult)
            XCTAssertEqual(decoded.count, count)
            let reportedLine = try XCTUnwrap(log.components(separatedBy: "\n").first { $0.contains("原码流保留 ") })
            let copied = try XCTUnwrap(Int(reportedLine.components(separatedBy: "原码流保留 ")[1].components(separatedBy: "/")[0]))
            XCTAssertGreaterThan(copied, 0)
            XCTAssertEqual(Array(fixtureFrames.prefix(copied)), Array(decoded.prefix(copied)))
        }
    }
}
