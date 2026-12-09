import Foundation
import XCTest
@testable import MediaPreview

final class HEVCWindowReplayTests: XCTestCase {
    @MainActor
    func testSameWindowReplaysOnlyAfterPublicSaveAndKeepsMuteStatus() async throws {
        let directory = try testDirectory().resolvingSymlinksInPath()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let realHelper = root.appendingPathComponent(".build/release/MediaPreview")
        guard let binary = try? Data(contentsOf: realHelper), binary.range(of: Data("--cutty-native-trim".utf8)) != nil else {
            throw XCTSkip("Build the native release helper first")
        }
        // The general suite can rebuild the app concurrently. Pin this test's helper.
        let helper = directory.appendingPathComponent("MediaPreview")
        try FileManager.default.copyItem(at: realHelper, to: helper)
        let worker = directory.appendingPathComponent("smart_trim.py")
        try FileManager.default.copyItem(at: root.appendingPathComponent("Resources/smart_trim.py"), to: worker)
        let ffmpeg = try XCTUnwrap(FFmpegLocator.executableURL())
        let source = directory.appendingPathComponent("source.mov")
        try runTestCommand(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "color=size=1280x720:rate=2:duration=19",
                                    "-f", "lavfi", "-i", "sine=frequency=480:duration=19",
                                    "-c:v", "libx265", "-preset", "ultrafast",
                                    "-x265-params", "pools=1:frame-threads=1:keyint=8:log-level=error",
                                    "-tag:v", "hvc1", "-c:a", "aac", source.path])
        let index = try XCTUnwrap(SmartTrimInvocation.makeWindowFrameIndex())
        let scope = try XCTUnwrap(VideoExportScope.resolve(a: 1, b: 18, sourceDuration: 19))
        var prior = Data()
        let expectedReplays = [false, true, false, true, true, true, false, false, false, false]
        for (i, expectedReplay) in expectedReplays.enumerated() {
            let replacing = i == 4
            let url = directory.appendingPathComponent("export-\(replacing ? 3 : i).mov")
            let output = try MediaExportDestination(sourceURL: source, destinationURL: url, replacementConfirmed: replacing)
            let selected = i == 8 ? try XCTUnwrap(VideoExportScope.resolve(a: 1, b: 5, sourceDuration: 19)) : scope
            let plan = try SmartTrimInvocation.make(ffmpegURL: ffmpeg, sourceURL: source,
                destinationURL: output.encodingURL, scope: selected, muteExport: true, windowOutputURL: url,
                scriptURL: worker)
            // XCTest is the host bundle, so substitute the app's actual CLI.
            var arguments = plan.arguments
            let argumentIndex = try XCTUnwrap(arguments.firstIndex(of: "--native-helper"))
            arguments[argumentIndex + 1] = helper.path
            let child = Process(), pipe = Pipe()
            child.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") }
            if i == 5 {
                // Deliver a real SIGTERM after the validated prior file is cloned and before commit.
                let hook = """
                import importlib.util, os, signal, sys
                spec = importlib.util.spec_from_file_location("smart_trim", sys.argv[1])
                worker = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(worker)
                clone = worker.hevc_clone
                def interrupt(fd, dest):
                    clone(fd, dest)
                    if dest.name == "checked.mov":
                        os.kill(os.getpid(), signal.SIGTERM)
                worker.hevc_clone = interrupt
                sys.argv.pop(0)
                sys.exit(worker.main())
                """
                arguments.insert(contentsOf: ["-c", hook], at: 1)
            }
            if i == 6 { child.environment?["DYLD_PRINT_RPATHS"] = "0" }
            child.executableURL = plan.executableURL
            child.arguments = arguments
            child.standardInput = index
            child.standardOutput = pipe
            try child.run()
            let status = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            child.waitUntilExit()
            if i == 5 {
                XCTAssertNotEqual(child.terminationStatus, 0, status)
                XCTAssertFalse(FileManager.default.fileExists(atPath: output.encodingURL.path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
                output.discard()
                continue
            }
            XCTAssertEqual(child.terminationStatus, 0, status)
            XCTAssertEqual(status.contains("已复用"), expectedReplay, status)
            let checked = try XCTUnwrap(status.split(separator: "\n").first { $0.contains("校验通过") })
            XCTAssertEqual(checked.components(separatedBy: "静音导出").count, 2)
            XCTAssertEqual(FileManager.default.fileExists(atPath: url.path), replacing)
            if replacing { XCTAssertEqual(try Data(contentsOf: url), prior) }
            if i == 1 { // Window cancelled after the worker staged its output.
                XCTAssertThrowsError(try output.finish(.success(()), cancelled: true).get())
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            } else {
                try output.finish(.success(())).get()
                let data = try Data(contentsOf: url)
                if expectedReplay { XCTAssertEqual(data, prior) }
                prior = data
            }
        }
    }
}
