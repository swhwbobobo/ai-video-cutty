@preconcurrency import AVFoundation
import XCTest
@testable import MediaPreview

final class PaddingMediaProperties: XCTestCase {
    @MainActor
    func testPaddingPreservesFramesAndPlacesAudioOnlyUnderRealFootage() async throws {
        let ffmpeg = try XCTUnwrap(FFmpegLocator.executableURL())
        let folder = try testDirectory()
        let source = folder.appendingPathComponent("source.mp4")
        // At 10 fps the first frame is red and the remaining five are blue.
        try runTestCommand(ffmpeg, ["-v", "error", "-f", "lavfi", "-i",
            "color=red:s=32x24:r=10:d=0.1[a];color=blue:s=32x24:r=10:d=0.5[b];[a][b]concat=n=2:v=1:a=0",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=0.6",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", source.path])
        let scope = VideoExportScope.full(sourceDuration: 0.6)
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: source, mediaKind: .video))
        let context = InlineVideoCropExportContext(scope: scope, plan: plan, executableURL: ffmpeg,
                                                   displayTransform: .init(), sourceHasAudio: true)
        let resolution = try VideoExportResolutionPlan.make(inputSize: CGSize(width: 32, height: 24), preset: .original)
        for placement in VideoExportBlackPaddingPlacement.allCases {
            let padding = try VideoExportDurationPadding.make(scope: scope, playbackRate: 1, targetDuration: 1, placement: placement)
            let sourceFrames = ["red"] + Array(repeating: "blue", count: 5)
            let lead = placement.isFirstFrameFreeze ? "red" : "black"
            let expected = placement == .tail ? sourceFrames + Array(repeating: "black", count: 4)
                                              : Array(repeating: lead, count: 4) + sourceFrames
            for muted in [false, true] {
                let label = "\(placement)-\(muted ? "muted" : "audio")"
                let output = folder.appendingPathComponent("\(label).mp4")
                let request = VideoExportRequest(context: context, sourceURL: source, crop: nil, playbackRate: 1,
                                                 durationPadding: padding, outputResolution: resolution, canvasFit: nil,
                                                 targetSizePlan: nil, muteExport: muted)
                try runTestCommand(ffmpeg, request.arguments(to: output))
                let asset = AVURLAsset(url: output)
                let duration = try await asset.load(.duration)
                let audio = try await asset.loadTracks(withMediaType: .audio)
                XCTAssertEqual(duration.seconds, 1, accuracy: 0.025, label)
                XCTAssertEqual(audio.count, muted ? 0 : 1, label)

                // A one-pixel sample per decoded frame is enough for these solid colors.
                let bytes = try testCommandData(ffmpeg, ["-v", "error", "-i", output.path, "-an", "-vf", "scale=1:1",
                    "-fps_mode", "passthrough", "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1"])
                XCTAssertEqual(bytes.count, expected.count * 3, label)
                let colors = stride(from: 0, to: bytes.count - bytes.count % 3, by: 3).map { index -> String in
                    let (r, g, b) = (bytes[index], bytes[index + 1], bytes[index + 2])
                    if r > 200 && g < 32 && b < 32 { return "red" }
                    if b > 200 && r < 32 && g < 32 { return "blue" }
                    if max(r, g, b) < 32 { return "black" }
                    return "unexpected rgb(\(r),\(g),\(b))"
                }
                XCTAssertEqual(colors, expected, label)
                if muted { continue }

                let pcm = try testCommandData(ffmpeg, ["-v", "error", "-i", output.path, "-vn", "-ac", "1", "-ar", "8000",
                    "-f", "u8", "pipe:1"])
                // Sample inside each interval to exclude AAC priming and boundary transients.
                let head = peak(pcm, in: 800..<2400)
                let body = peak(pcm, in: 3600..<4400)
                XCTAssertGreaterThan(body, 8, label)
                if placement == .tail {
                    XCTAssertGreaterThan(head, 8, label)
                    // A tail can contain silent samples or end its track with the source.
                    XCTAssertLessThanOrEqual(peak(pcm, in: 5600..<7200), 1, label)
                } else {
                    XCTAssertGreaterThan(pcm.count, 4400, label)
                    XCTAssertLessThanOrEqual(head, 1, label)
                }
            }
        }
    }

    private func peak(_ pcm: Data, in interval: Range<Int>) -> Int {
        let samples = interval.clamped(to: 0..<pcm.count)
        return pcm[samples].map { abs(Int($0) - 128) }.max() ?? 0
    }
}
