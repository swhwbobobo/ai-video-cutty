import AppKit
import AVFoundation
import XCTest
@testable import MediaPreview

final class PreviewProperties: XCTestCase {
    func testEveryMarkerEditPreservesTheOtherEndpointAndRejectsCrossings() {
        for a in [nil, 0, 2.5, 10] as [Double?] {
            for b in [nil, 0, 7.5, 10] as [Double?] where a == nil || b == nil || a! < b! {
                let initial = ABMarkerState(pointA: a, pointB: b)
                for t in [-1, 0, 2.5, 5, 7.5, 10, 11, .nan, .infinity] {
                    var left = initial, right = initial
                    let valid = t.isFinite && t >= 0
                    let canSetA = valid && (b == nil || (t < b! && t != a))
                    let canSetB = valid && (a == nil || (t > a! && t != b))
                    XCTAssertEqual(left.setA(at: t), canSetA)
                    XCTAssertEqual(right.setB(at: t), canSetB)
                    XCTAssertEqual(left, ABMarkerState(pointA: canSetA ? t : a, pointB: b))
                    XCTAssertEqual(right, ABMarkerState(pointA: a, pointB: canSetB ? t : b))
                    left.clear()
                    XCTAssertEqual(left, ABMarkerState())
                }
            }
        }
    }

    func testExplicitMissingAndInvalidEndpointsAgreeAcrossTimelineAndExport() throws {
        for duration in [0, 1, 10, 120] {
            let d = Double(duration)
            let points: [Double?] = [nil, -1, 0, d / 4, 3 * d / 4, d, d + 1, .nan, .infinity]
            for a in points {
                for b in points {
                    let markers = ABMarkerState(pointA: a, pointB: b)
                    let scope = VideoExportScope.resolve(a: a, b: b, sourceDuration: d)
                    let trim = ABTrimExportPlan.timeRange(a: a, b: b, duration: d)
                    let lo = a ?? 0, hi = b ?? d
                    guard d > 0, lo >= 0, hi <= d, lo < hi else {
                        XCTAssertNil(markers.resolvedRange(duration: d))
                        XCTAssertNil(scope)
                        XCTAssertNil(trim)
                        continue
                    }
                    if a == nil && b == nil {
                        XCTAssertEqual(scope, .full(sourceDuration: d))
                        XCTAssertNil(trim)
                        XCTAssertEqual(markers.renderState(duration: d), ABMarkerRenderState(a: nil, b: nil))
                        continue
                    }
                    XCTAssertEqual(markers.resolvedRange(duration: d), lo...hi)
                    XCTAssertEqual(markers.renderState(duration: d).range, (lo / d)...(hi / d))
                    let range = try XCTUnwrap(trim)
                    XCTAssertEqual(try XCTUnwrap(scope).inputRange, range)
                    XCTAssertEqual(range.start.seconds, lo)
                    XCTAssertEqual(range.end.seconds, hi)
                    XCTAssertEqual(scope?.outputDuration(playbackRate: 1), hi - lo)
                    for offset in [-d, -d / 3, 0, d / 3, d] {
                        let shifted = try XCTUnwrap(markers.moved(by: offset, sourceDuration: d))
                        let interval = try XCTUnwrap(shifted.resolvedRange(duration: d))
                        XCTAssertEqual(interval.lowerBound, min(max(0, lo + offset), d - (hi - lo)), accuracy: 1e-9)
                        XCTAssertEqual(interval.upperBound - interval.lowerBound, hi - lo, accuracy: 1e-9)
                    }
                }
            }
        }
    }

    func testAcceptedFractionalRangesHavePositiveDurationAndStayWithinSource() {
        for d in [0.0001, 0.0018, 0.024, 1.001, 9.21] {
            for lower in [0, d / 2, d.nextDown] {
                for upper in [lower.nextUp, (lower + d) / 2, d] where upper <= d {
                    guard let range = ABTrimExportPlan.timeRange(a: lower, b: upper, duration: d) else { continue }
                    XCTAssertGreaterThan(range.duration.seconds, 0)
                    XCTAssertGreaterThanOrEqual(range.start.seconds, 0)
                    XCTAssertLessThanOrEqual(range.end.seconds, d + 1e-9, "source \(d), selection \(lower)...\(upper)")
                }
            }
        }
    }

    func testTimecodeForLongTimelinesPreservesMinutesAndHandlesUnrepresentableTimes() {
        let minutes = Int64(Int32.max) + 1
        XCTAssertEqual(PlaybackTimecode.string(time: Double(minutes * 60 + 3), frameRate: 30), "\(minutes):03.00")
        XCTAssertEqual(PlaybackTimecode.string(time: Double(Int.max), frameRate: 30), "00:00.00")
    }

    func testMetadataStagesOnlyAdvanceUnderAllCallbackOrderings() {
        let values = ["provisional", "native", "enriched"].map { MediaMetadata(row1: [$0], row2: ["info"]) }
        enum Callback: CaseIterable { case native, enriched, failed, empty }
        for first in Callback.allCases {
            for second in Callback.allCases {
                for third in Callback.allCases {
                    var state = MetadataProgression(provisional: values[0])
                    var expected = MediaMetadataStage.provisional
                    for event in [first, second, third] {
                        let old = expected
                        let updates: [MediaMetadataUpdate]
                        switch event {
                        case .native:
                            updates = state.receiveNative(values[1])
                            expected = max(expected, .native)
                        case .enriched:
                            updates = state.receiveFFprobe(.success(values[2]))
                            expected = .enriched
                        case .failed: updates = state.receiveFFprobe(.failure(.unavailable))
                        case .empty: updates = state.receiveFFprobe(.success(.empty))
                        }
                        XCTAssertEqual(updates.map(\.stage), old == expected ? [] : [expected])
                        XCTAssertEqual(state.stage, expected)
                        XCTAssertEqual(state.metadata, values[expected.rawValue])
                    }
                }
            }
        }
    }

    func testImageAndScreenshotNamesUseFirstFreeSiblingAndNeverSuggestSource() throws {
        let root = try testDirectory().appendingPathComponent("导出 folder", isDirectory: true)
        let existing = Data("already saved".utf8)
        let image = Data("new screenshot".utf8)
        for base in ["画面", "part.02", "🎬－final"] {
            for mask in 0..<16 {
                let directory = root.appendingPathComponent("\(base)-\(mask)", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let source = directory.appendingPathComponent(base + ".png")
                let firstFree = (1...5).first { mask & (1 << ($0 - 1)) == 0 }!
                for tag in ["", "-JPG", "-压缩", "-截图"] {
                    func candidate(_ n: Int) -> URL {
                        let number = tag == "-截图" ? String(format: "%03d", n) : String(n)
                        return directory.appendingPathComponent("\(base)\(tag)-\(number).\(tag.isEmpty ? "png" : "jpg")")
                    }
                    let occupied = Set((1...4).filter { mask & (1 << ($0 - 1)) != 0 }.map(candidate))
                    let actual: URL
                    switch tag {
                    case "": actual = ImageSavePlan.suggestedSiblingURL(for: source, fileExists: occupied.contains)
                    case "-截图":
                        for taken in occupied { try existing.write(to: taken) }
                        actual = try VideoFrameScreenshotSavePlan.commitJPEGData(image, beside: source)
                        XCTAssertEqual(try Data(contentsOf: actual), image)
                        for taken in occupied { XCTAssertEqual(try Data(contentsOf: taken), existing) }
                    default:
                        actual = ImageJPEGSavePlan.suggestedSiblingURL(for: source, kind: tag == "-JPG" ? .conversion : .compression, fileExists: occupied.contains)
                    }
                    XCTAssertEqual(actual.standardizedFileURL, candidate(firstFree).standardizedFileURL)
                    let decision = ImageSavePlan.newSaveDecision
                    XCTAssertEqual(decision(source, source, occupied.contains), .wouldOverwriteSource)
                    XCTAssertEqual(decision(source, actual, occupied.contains), .allowed)
                    for taken in occupied { XCTAssertEqual(decision(source, taken, occupied.contains), .destinationAlreadyExists) }
                }
            }
        }
    }

    func testScreenshotAdvancesWhenTheFirstNameIsTakenDuringCommit() throws {
        let directory = try testDirectory()
        let source = directory.appendingPathComponent("clip.mov")
        let first = directory.appendingPathComponent("clip-截图-001.jpg")
        let second = directory.appendingPathComponent("clip-截图-002.jpg")
        let other = Data("competing writer".utf8)
        let ours = Data("our screenshot".utf8)
        var attempts = 0
        let output = try VideoFrameScreenshotSavePlan.commitJPEGData(ours, beside: source) { move in
            attempts += 1
            if attempts == 1 { try other.write(to: first, options: .withoutOverwriting) }
            return try move()
        }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(output.standardizedFileURL, second.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: first), other)
        XCTAssertEqual(try Data(contentsOf: output), ours)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)),
                       [first.lastPathComponent, second.lastPathComponent])
    }

    func testCompetingExportsPublishExactlyTheFirstCompletedFile() throws {
        let files = FileManager.default
        let directory = try testDirectory()
        let source = directory.appendingPathComponent("source.mov")
        let original = Data("source".utf8)
        try original.write(to: source)
        let target = directory.appendingPathComponent("target.mov")
        let old = Data("old".utf8)
        for occupied in [false, true] {
            for first in 0...1 {
                for firstCancelled in [false, true] {
                    if occupied { try old.write(to: target) }
                    let attempts = try (0...1).map { _ in
                        try MediaExportDestination(sourceURL: source, destinationURL: target, replacementConfirmed: occupied)
                    }
                    let payloads = [Data("first".utf8), Data("second".utf8)]
                    for index in attempts.indices { try payloads[index].write(to: attempts[index].encodingURL) }
                    XCTAssertEqual(try? Data(contentsOf: target), occupied ? old : nil)
                    let result = attempts[first].finish(.success(()), cancelled: firstCancelled)
                    let later = attempts[1 - first].finish(.success(()))
                    if firstCancelled {
                        XCTAssertThrowsError(try result.get())
                        try later.get()
                    } else {
                        try result.get()
                        XCTAssertThrowsError(try later.get())
                    }
                    for attempt in attempts {
                        XCTAssertThrowsError(try attempt.finish(.success(())).get())
                        XCTAssertFalse(files.fileExists(atPath: attempt.encodingURL.deletingLastPathComponent().path))
                    }
                    XCTAssertEqual(try Data(contentsOf: target), payloads[firstCancelled ? 1 - first : first])
                    XCTAssertEqual(try Data(contentsOf: source), original)
                    try files.removeItem(at: target)
                }
            }
        }
    }
}
