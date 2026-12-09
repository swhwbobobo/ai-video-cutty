import XCTest
@testable import MediaPreview

final class WaveformBinProperties: XCTestCase {
    func testPeaksFollowFrameTimeAcrossChannelLayoutsChunkSizesAndTrackOffsets() {
        for channels in [1, 2, 4] {
            let pcm = (0..<(300 * channels)).map { index -> Float in
                let frame = index / channels
                return frame % 19 == 0 || frame == 21 ? -Float(1 + index % 31) : 0
            }
            for barCount in [7, 60, 100, 240] {
                for origin in [-9, 0, 13] {
                    var oracle = Array(repeating: CGFloat.zero, count: barCount)
                    for (index, sample) in pcm.enumerated() {
                        let frame = index / channels + origin
                        guard (0..<300).contains(frame) else { continue }
                        let bar = frame * barCount / 300
                        oracle[bar] = max(oracle[bar], CGFloat(abs(sample)))
                    }
                    for chunk in [1, 19, 99, 300] {
                        var peaks = Array(repeating: CGFloat.zero, count: barCount)
                        pcm.withUnsafeBufferPointer { buffer in
                            for start in stride(from: 0, to: 300, by: chunk) {
                                let end = min(300, start + chunk)
                                WaveformReader.accumulate(UnsafeBufferPointer(rebasing: buffer[(start * channels)..<(end * channels)]),
                                                          channels: channels, startFrame: Double(start + origin),
                                                          assetFrames: 300, into: &peaks)
                            }
                        }
                        XCTAssertEqual(peaks, oracle, "channels \(channels), bars \(barCount), start \(origin), chunk \(chunk)")
                    }
                }
            }
        }
    }
}
