import Foundation
import XCTest
@testable import MediaPreview

final class TwoPassLifecycleProperties: XCTestCase {
    @MainActor
    private func fixture(_ mode: String) throws -> (folder: URL, ffmpeg: URL, request: VideoExportRequest, size: VideoTargetSizeExportPlan) {
        let ffmpeg = try XCTUnwrap(FFmpegLocator.executableURL())
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            let source = folder.appendingPathComponent("source.mp4")
            try runTestCommand(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=10:duration=1",
                                        "-c:v", "libx264", "-threads", "1", "-n", source.path])
            let wrapper = folder.appendingPathComponent("encode")
            try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("ffmpeg"), withDestinationURL: ffmpeg)
            // Run real FFmpeg, with controlled file sizes and a bounded cancellation window.
            let script = """
            #!/usr/bin/python3
            import os, pathlib, subprocess, sys, time
            folder = pathlib.Path(__file__).parent
            args = sys.argv[1:]
            number = args[args.index('-pass') + 1]
            mode = '\(mode)'
            with (folder / 'passes').open('a') as log:
                print(number, args[args.index('-b:v') + 1], file=log)
            if mode == 'cancel' and number == '2':
                time.sleep(8)
            result = subprocess.run([str(folder / 'ffmpeg'), *args]).returncode
            if not result and number == '2' and (mode == 'oversize' or (mode == 'retry' and not (folder / 'padded').exists())):
                with open(args[-1], 'ab') as out:
                    out.truncate(100000)
                (folder / 'padded').touch()
            sys.exit(result)
            """
            if mode != "missing" {
                try script.write(to: wrapper, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
            }
            let scope = VideoExportScope.full(sourceDuration: 1)
            let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: source, mediaKind: .video))
            let context = InlineVideoCropExportContext(scope: scope, plan: plan, executableURL: wrapper, displayTransform: .init(), sourceHasAudio: false)
            let size = try VideoTargetSizeExportPlan.make(decimalMegabytes: 0.1, duration: 1, sourceHasAudio: false)
            let request = VideoExportRequest(context: context, sourceURL: source, crop: nil, playbackRate: 1,
                durationPadding: try .make(scope: scope, playbackRate: 1, targetDuration: 1, placement: .tail),
                outputResolution: try .make(inputSize: CGSize(width: 96, height: 64), preset: .original),
                canvasFit: nil, targetSizePlan: size, muteExport: false)
            return (folder, ffmpeg, request, size)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    @MainActor
    func testRetryCancellationAndExclusivePublicationAcrossRepeatedStart() async throws {
        for mode in ["retry", "oversize", "cancel", "race"] {
            let f = try fixture(mode)
            defer { try? FileManager.default.removeItem(at: f.folder) }
            let destination = f.folder.appendingPathComponent("export.mp4")
            let competitor = Data("competing export".utf8)
            let completion = XCTestExpectation(description: mode)
            completion.assertForOverFulfill = true
            var result: Result<Void, ABTrimExportError>?
            var statuses: [String] = []
            var progress: [Double] = []
            var runner: FFmpegTargetSizeProcess?
            runner = FFmpegTargetSizeProcess(request: f.request, destinationURL: destination, sizePlan: f.size,
                onProgress: { progress.append($0) }, onStatus: { status in
                    statuses.append(status)
                    if status.contains("第 2 遍") {
                        if mode == "cancel" { runner?.cancel(); runner?.cancel() }
                        if mode == "race" {
                            do { try competitor.write(to: destination, options: .withoutOverwriting) }
                            catch { XCTFail("Could not create competing file: \(error)") }
                        }
                    }
                }, onCompletion: { value in
                    XCTAssertNil(result)
                    result = value
                    completion.fulfill()
                })
            try runner?.start()
            try runner?.start()
            let wait = await XCTWaiter.fulfillment(of: [completion], timeout: 15)
            XCTAssertEqual(wait, .completed, mode)
            try runner?.start()
            runner?.cancel()
            runner = nil
            let outcome = try XCTUnwrap(result)
            let files = try FileManager.default.contentsOfDirectory(atPath: f.folder.path)
            XCTAssertFalse(files.contains { $0.hasPrefix(".cutty-two-pass-") }, mode)
            let attempts = mode == "oversize" ? 3 : mode == "retry" ? 2 : 1
            let expectedStatuses = (1...attempts).flatMap { attempt in
                [1, 2].map { "两遍编码：第 \($0) 遍（尝试 \(attempt)/\(VideoTargetSizeExportPlan.maximumAttempts)）" }
            }
            XCTAssertEqual(statuses, expectedStatuses, mode)
            XCTAssertTrue(progress.allSatisfy { (0...0.98).contains($0) }, mode)
            if mode == "retry" {
                try outcome.get()
                XCTAssertTrue(progress.contains { $0 >= 0.42 })
                XCTAssertLessThan(try Data(contentsOf: destination).count, 100_000)
                try runTestCommand(f.ffmpeg, ["-v", "error", "-xerror", "-i", destination.path, "-f", "null", "-"])
                let passes = try String(contentsOf: f.folder.appendingPathComponent("passes"), encoding: .utf8)
                    .split(separator: "\n").map { $0.split(separator: " ") }
                XCTAssertEqual(passes.map { String($0[0]) }, ["1", "2", "1", "2"])
                let bitrates = passes.compactMap { $0.count == 2 ? Int($0[1]) : nil }
                XCTAssertEqual(bitrates.count, 4)
                XCTAssertLessThan(try XCTUnwrap(bitrates.last), try XCTUnwrap(bitrates.first))
            } else {
                XCTAssertThrowsError(try outcome.get())
                if mode == "race" { XCTAssertEqual(try Data(contentsOf: destination), competitor) }
                else { XCTAssertFalse(files.contains(destination.lastPathComponent)) }
            }
        }
    }

    @MainActor
    func testFirstLaunchFailureThrowsSynchronouslyAndCleansScratch() async throws {
        let f = try fixture("missing")
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let output = f.folder.appendingPathComponent("export.mp4")
        let runner = FFmpegTargetSizeProcess(request: f.request, destinationURL: output, sizePlan: f.size,
            onProgress: { _ in }, onStatus: { _ in }, onCompletion: { _ in XCTFail("synchronous failure completed twice") })
        XCTAssertThrowsError(try runner.start())
        XCTAssertNoThrow(try runner.start())
        runner.cancel()
        await Task.yield()
        let entries = try FileManager.default.contentsOfDirectory(atPath: f.folder.path)
        XCTAssertFalse(entries.contains { $0.hasPrefix(".cutty-two-pass-") || $0 == output.lastPathComponent })
    }
}
