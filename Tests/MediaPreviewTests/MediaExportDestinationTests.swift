import XCTest
import AVFoundation
@testable import MediaPreview

final class MediaExportDestinationTests: XCTestCase {
    private let old = Data("previous export".utf8)
    private let new = Data("completed new export".utf8)

    private func fixture() throws -> (directory: URL, source: URL, target: URL) {
        let directory = try testDirectory()
        let source = directory.appendingPathComponent("source.mp4")
        let target = directory.appendingPathComponent("export.mp4")
        try Data("original source".utf8).write(to: source)
        try old.write(to: target)
        return (directory, source, target)
    }

    func testConfirmedReplacementPublishesOnlyAfterSuccess() throws {
        let f = try fixture()
        XCTAssertThrowsError(try MediaExportDestination(sourceURL: f.source, destinationURL: f.target))
        let output = try MediaExportDestination(sourceURL: f.source, destinationURL: f.target, replacementConfirmed: true)
        let staging = output.encodingURL.deletingLastPathComponent()
        XCTAssertEqual(output.encodingURL.pathExtension, "mp4")
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.encodingURL.path))
        try new.write(to: output.encodingURL)
        XCTAssertEqual(try Data(contentsOf: f.target), old)
        try output.finish(.success(())).get()
        XCTAssertEqual(try Data(contentsOf: f.target), new)
        XCTAssertEqual(try Data(contentsOf: f.source), Data("original source".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testFailedCancelledEmptyAndAbandonedExportsKeepOldFile() throws {
        let f = try fixture()
        for mode in 0..<4 {
            var output: MediaExportDestination? = try MediaExportDestination(sourceURL: f.source, destinationURL: f.target, replacementConfirmed: true)
            let staging = try XCTUnwrap(output).encodingURL.deletingLastPathComponent()
            if mode != 2 { try new.write(to: try XCTUnwrap(output).encodingURL) }
            if mode == 0 { XCTAssertThrowsError(try output?.finish(.failure(.ffmpegFailed("test failure"))).get()) }
            if mode == 1 { XCTAssertThrowsError(try output?.finish(.success(()), cancelled: true).get()) }
            if mode == 2 { XCTAssertThrowsError(try output?.finish(.success(())).get()) }
            output = nil
            XCTAssertEqual(try Data(contentsOf: f.target), old)
            XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        }
    }

    func testSourceSymlinkHardlinkAndNonFileTargetsRemainProtected() throws {
        let f = try fixture()
        let symlink = f.directory.appendingPathComponent("source-link.mp4")
        let hardlink = f.directory.appendingPathComponent("source-hardlink.mp4")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: f.source)
        try FileManager.default.linkItem(at: f.source, to: hardlink)
        for target in [f.source, symlink, hardlink, f.directory] {
            XCTAssertThrowsError(try MediaExportDestination(sourceURL: f.source, destinationURL: target, replacementConfirmed: true))
        }
        XCTAssertEqual(try Data(contentsOf: f.source), Data("original source".utf8))
        XCTAssertEqual(try Data(contentsOf: f.target), old)
    }

    func testDestinationChangesAndNewNameRaceAreNotOverwritten() throws {
        let f = try fixture()
        let other = Data("changed by someone else".utf8)
        let output = try MediaExportDestination(sourceURL: f.source, destinationURL: f.target, replacementConfirmed: true)
        try new.write(to: output.encodingURL)
        try other.write(to: f.target)
        XCTAssertThrowsError(try output.finish(.success(())).get())
        XCTAssertEqual(try Data(contentsOf: f.target), other)

        let fresh = f.directory.appendingPathComponent("new.mp4")
        let first = try MediaExportDestination(sourceURL: f.source, destinationURL: fresh)
        let second = try MediaExportDestination(sourceURL: f.source, destinationURL: fresh)
        try new.write(to: first.encodingURL)
        try old.write(to: second.encodingURL)
        try first.finish(.success(())).get()
        XCTAssertThrowsError(try second.finish(.success(())).get())
        XCTAssertEqual(try Data(contentsOf: fresh), new)
    }

    func testRealSmartVideoEncodedVideoAndAudioReplaceOnlyCompletedFiles() throws {
        let f = try fixture()
        let ffmpeg = try XCTUnwrap(FFmpegLocator.executableURL())
        let source = f.directory.appendingPathComponent("real-source.mp4")
        try runTestCommand(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=1",
                         "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1", "-c:v", "libx264",
                         "-threads", "1", "-pix_fmt", "yuv420p", "-c:a", "aac", "-n", source.path])
        let original = try Data(contentsOf: source)
        let scope = VideoExportScope.full(sourceDuration: 1)
        let video = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: source, mediaKind: .video))
        let range = CMTimeRange(start: .zero, duration: CMTime(seconds: 1, preferredTimescale: 600))
        for mode in 0..<5 {
            let ext = mode < 2 ? "mp4" : (mode == 4 ? "wav" : "m4a")
            let target = f.directory.appendingPathComponent("result-\(mode).\(ext)")
            try old.write(to: target)
            let output = try MediaExportDestination(sourceURL: source, destinationURL: target, replacementConfirmed: true)
            switch mode {
            case 0:
                let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                    .deletingLastPathComponent().appendingPathComponent("Resources/smart_trim.py")
                let invocation = try SmartTrimInvocation.make(ffmpegURL: ffmpeg, sourceURL: source,
                    destinationURL: output.encodingURL, scope: scope, scriptURL: script)
                try runTestCommand(invocation.executableURL, invocation.arguments)
            case 1:
                try runTestCommand(ffmpeg, video.arguments(sourceURL: source, destinationURL: output.encodingURL, scope: scope, sourceHasAudio: true))
            case 2, 4:
                let audio = FFmpegAudioExportPlan.make(sourceURL: source, timeRange: range, format: mode == 4 ? .wav : .aac)
                try runTestCommand(ffmpeg, audio.arguments(sourceURL: source, destinationURL: output.encodingURL))
            default:
                let audio = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: target, mediaKind: .audio))
                try runTestCommand(ffmpeg, audio.arguments(sourceURL: source, destinationURL: output.encodingURL, timeRange: range))
            }
            XCTAssertEqual(try Data(contentsOf: target), old)
            try output.finish(.success(())).get()
            XCTAssertGreaterThan(try Data(contentsOf: target).count, old.count)
            try runTestCommand(ffmpeg, ["-v", "error", "-xerror", "-i", target.path, "-f", "null", "-"])
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    @MainActor
    func testRealTargetSizeExportReplacesOnlyAfterSizeValidation() async throws {
        let f = try fixture()
        let ffmpeg = try XCTUnwrap(FFmpegLocator.executableURL())
        let source = f.directory.appendingPathComponent("size-source.mp4")
        try runTestCommand(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=1",
                         "-c:v", "libx264", "-threads", "1", "-n", source.path])
        let output = try MediaExportDestination(sourceURL: source, destinationURL: f.target, replacementConfirmed: true)
        let scope = VideoExportScope.full(sourceDuration: 1)
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: source, mediaKind: .video))
        let padding = try VideoExportDurationPadding.make(scope: scope, playbackRate: 1, targetDuration: 1, placement: .tail)
        let resolution = try VideoExportResolutionPlan.make(inputSize: CGSize(width: 160, height: 90), preset: .original)
        let sizePlan = try VideoTargetSizeExportPlan.make(decimalMegabytes: 0.1, duration: 1, sourceHasAudio: false)
        let context = InlineVideoCropExportContext(scope: scope, plan: plan, executableURL: ffmpeg,
                                                 displayTransform: .init(), sourceHasAudio: false)
        let request = VideoExportRequest(context: context, sourceURL: source, crop: nil, playbackRate: 1,
                                         durationPadding: padding, outputResolution: resolution, canvasFit: nil,
                                         targetSizePlan: sizePlan, muteExport: false)
        var runner: FFmpegTargetSizeProcess?
        let result: Result<Void, ABTrimExportError> = await withCheckedContinuation { continuation in
            runner = FFmpegTargetSizeProcess(request: request, destinationURL: output.encodingURL, sizePlan: sizePlan,
                onProgress: { _ in }, onStatus: { _ in }, onCompletion: { result in
                    XCTAssertEqual(try? Data(contentsOf: f.target), self.old)
                    continuation.resume(returning: output.finish(result))
                })
            do { try runner?.start() }
            catch { continuation.resume(returning: output.finish(.failure(.ffmpegFailed(error.localizedDescription)))) }
        }
        withExtendedLifetime(runner) {}
        try result.get()
        XCTAssertTrue(sizePlan.isWithinTarget(actualBytes: Int64(try Data(contentsOf: f.target).count)))
        try runTestCommand(ffmpeg, ["-v", "error", "-xerror", "-i", f.target.path, "-f", "null", "-"])
    }
}
