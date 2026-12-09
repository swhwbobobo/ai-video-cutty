import Foundation
import XCTest
@testable import MediaPreview

final class ExportPipeProperties: XCTestCase {
    @MainActor
    func testChildExitDeliversEveryStatusOnceBeforeCompletionAndKeepsErrorTail() async throws {
        let script = """
        n=0
        while [ "$n" -lt "$1" ]; do
          printf 'cutty_status=状态%s\\nout_time_us=%s\\n' "$n" "$n"
          n=$((n+1))
        done
        if [ "$2" != 0 ]; then
          /usr/bin/head -c 40000 /dev/zero >&2
          printf '最终诊断' >&2
        fi
        exit "$2"
        """
        for (lines, code) in [(1, 0), (40, 1), (1000, 0)] {
            var statuses: [String] = [], progress: [Double] = []
            var runner: FFmpegTrimProcess?
            let result: Result<Void, ABTrimExportError> = await withCheckedContinuation { reply in
                runner = FFmpegTrimProcess(executableURL: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", script, "test", String(lines), String(code)], totalSeconds: 1,
                    onProgress: { progress.append($0) }, onStatus: { statuses.append($0) },
                    onCompletion: { reply.resume(returning: $0) })
                do { try runner?.start() } catch { reply.resume(returning: .failure(.ffmpegFailed(error.localizedDescription))) }
            }
            withExtendedLifetime(runner) {}
            XCTAssertEqual(statuses.count, lines)
            XCTAssertTrue(statuses.elementsEqual((0..<lines).map { "状态\($0)" }))
            XCTAssertEqual(progress, (0..<lines).map { Double($0) / 1_000_000 })
            switch (code, result) {
            case (0, .success): break
            case (_, .failure(.ffmpegFailed(let message))): XCTAssertTrue(code != 0 && message.hasSuffix("最终诊断"))
            default: XCTFail("Unexpected child exit result")
            }
        }
    }
}
