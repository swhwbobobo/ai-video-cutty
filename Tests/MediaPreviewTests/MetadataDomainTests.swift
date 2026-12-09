import AVFoundation
import XCTest
@testable import MediaPreview

final class MetadataDomainTests: XCTestCase {
    func testProbeStopsWhenItsTimeOrOutputBudgetIsExceeded() throws {
        let directory = try testDirectory()
        let probe = directory.appendingPathComponent("test probe")
        for oversized in [false, true] {
            let output = oversized ? "/bin/dd if=/dev/zero bs=1048576 count=3 2>/dev/null\n" : ""
            let script = "#!/bin/sh\ntrap '' TERM\n" + output + "exec /bin/sleep 15\n"
            try script.write(to: probe, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: probe.path)
            let start = ProcessInfo.processInfo.systemUptime
            XCTAssertThrowsError(try FFprobe.inspectBlocking(url: probe, executable: probe,
                                                             timeout: oversized ? .seconds(3) : .milliseconds(200))) {
                XCTAssertEqual($0 as? MetadataError, oversized ? .oversized : .timedOut)
            }
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 8)
        }
    }

    func testUnrepresentableMetadataIsOmitted() {
        let url = URL(fileURLWithPath: "/not-a-file.jpg")
        for raw in ["nan", "inf", "-inf", "1e300", "-1e300"] {
            XCTAssertNil(MetadataFormatter.duration(Double(raw)))
            let result = ImageMetadata.parse(properties: [
                "PixelWidth": raw, "PixelHeight": "12", "Depth": raw, "Orientation": raw,
                "{Exif}": ["ISOSpeedRatings": [raw], "ExposureTime": "1e-300"]
            ], fileURL: url)
            XCTAssertEqual(result.row1, ["JPG"], raw)
            XCTAssertTrue(result.row2.isEmpty, raw)
        }
    }

    func testRateIsAPositiveFiniteRatio() {
        for denominator in ["0", "-1", "nan", "infinity", "", "x"] {
            for numerator in [1, 30, 60000] {
                XCTAssertNil(MetadataFormatter.fps("\(numerator)/\(denominator)"))
            }
        }
        XCTAssertEqual(MetadataFormatter.fps("30/0.5"), MetadataFormatter.fps("60"))
        for (n, d) in [(24, 1), (30000, 1001), (60, 2)] {
            XCTAssertEqual(MetadataFormatter.fps("\(n)/\(d)"), MetadataFormatter.fps("\(n * 5)/\(d * 5)"))
        }
    }

    func testCoverOrderAndCodecDoNotChooseColorOrFrameRate() {
        let cover: [String: Any] = ["codec_type": "video", "codec_name": "mjpeg", "width": 100, "height": 100,
                                    "disposition": ["attached_pic": 1]]
        for codec in ["hevc", "h264", "prores"] {
            for (transfer, expected) in [("smpte2084", "PQ"), ("arib-std-b67", "HLG"), ("bt709", "SDR"), ("unknown", "")] {
                let movie: [String: Any] = ["codec_type": "video", "codec_name": codec, "color_transfer": transfer,
                    "pix_fmt": "yuv422p10le", "avg_frame_rate": "30000/1001", "r_frame_rate": "60", "width": 32, "height": 24]
                for streams in [[movie, cover], [cover, movie]] {
                    let data = FFprobe.parse(["streams": streams], fileURL: URL(fileURLWithPath: "/test.mov"))
                    XCTAssertTrue(data.row1.contains("32×24"))
                    XCTAssertTrue(data.row1.contains("29.97 fps"))
                    XCTAssertEqual(data.row2.filter { ["HLG", "PQ", "SDR"].contains($0) }, expected.isEmpty ? [] : [expected])
                }
            }
        }
    }

    func testComponentDepthAndInvalidUnits() {
        for endian in ["le", "be"] {
            for (format, depth) in [("rgb48", 16), ("rgba64", 16), ("p010", 10), ("p016", 16), ("yuv422p9", 9), ("gbrp12", 12)] {
                XCTAssertEqual(MetadataFormatter.bitDepth(from: format+endian), "\(depth)-bit")
            }
            XCTAssertNil(MetadataFormatter.bitDepth(from: "rgb565"+endian))
        }
        for bad: Any in [-1, 0, 3.5, true, "NaN", "999999999999999999999"] as [Any] {
            let data = FFprobe.parse(["streams": [["codec_type":"video","width":bad,"height":80],
                                                   ["codec_type":"audio","channels":bad,"sample_rate":bad]]],
                                     fileURL: URL(fileURLWithPath: "/test.mov"))
            XCTAssertEqual(data, MediaMetadata(row1: ["MOV"], row2: []))
        }
        XCTAssertNil(MetadataFormatter.fileSize(-1))
    }

    func testNativeAndFFprobeAgreeOnTaggedQuickTimeMovie() async throws {
        let ffmpeg = try XCTUnwrap(FFmpegLocator.executableURL())
        let file = try testDirectory().appendingPathComponent("tagged.mov")
        try runTestCommand(ffmpeg, ["-v", "error", "-f", "lavfi", "-i",
            "color=red:s=64x32:r=30000/1001,format=yuv422p10le,setparams=color_primaries=bt2020:color_trc=arib-std-b67:colorspace=bt2020nc",
            "-frames:v", "5", "-c:v", "prores_ks", "-profile:v", "3", "-movflags", "+write_colr", file.path])
        let native = await NativeMediaMetadata.inspect(url: file)
        let extended = try FFprobe.inspectBlocking(url: file)
        for rows in [native, extended] {
            XCTAssertTrue(rows.row1.contains("29.97 fps"), "\(rows)")
            XCTAssertTrue(rows.row1.contains("64×32"))
            for label in ["ProRes 422 HQ", "HLG", "Rec.2020"] { XCTAssertTrue(rows.row2.contains(label), "\(rows)") }
        }
    }

    func testFormatOnlyResponseCannotDisplaceNativeMetadata() throws {
        let directory = try testDirectory()
        let probe = directory.appendingPathComponent("probe")
        for streams in ["[]", "[{\"codec_type\":\"data\"}]"] {
            try ("#!/bin/sh\necho '{\"format\":{\"size\":\"123\"},\"streams\":" + streams + "}'\n")
                .write(to: probe, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: probe.path)
            XCTAssertThrowsError(try FFprobe.inspectBlocking(url: directory.appendingPathComponent("f.mov"), executable: probe)) {
                XCTAssertEqual($0 as? MetadataError, .invalidOutput)
            }
        }
    }

    func testUnrelatedLargeTagCannotExhaustDisplayFieldBudget() throws {
        let ffmpeg = try XCTUnwrap(FFmpegLocator.executableURL())
        let probe = try XCTUnwrap(FFprobe.executableURL())
        let directory = try testDirectory()
        let file = directory.appendingPathComponent("tagged.mka")
        let tags = directory.appendingPathComponent("tags.txt")
        try (";FFMETADATA1\ncomment=" + String(repeating: "x", count: FFprobe.outputLimit) + "\n")
            .write(to: tags, atomically: true, encoding: .utf8)
        try runTestCommand(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono",
            "-f", "ffmetadata", "-i", tags.path, "-map_metadata", "1", "-t", "0.1", "-c:a", "pcm_s16le", file.path])
        let unfiltered = try testCommandData(probe, ["-v", "error", "-of", "json", "-show_format", "-show_streams", file.path])
        XCTAssertGreaterThan(unfiltered.count, FFprobe.outputLimit)
        XCTAssertTrue(try FFprobe.inspectBlocking(url: file, executable: probe).row2.contains("48.0 kHz"))
    }

    func testWorkerReceivesScopeEvenWhenFullAndABShareTheSameEndpoints() throws {
        let tool = URL(fileURLWithPath: #filePath)
        for seconds in [0.01, 1.0005, 13.75, 300.0] {
            let full = VideoExportScope.full(sourceDuration: seconds)
            for scope in [full, .ab(full.sourceRange)] {
                let invocation = try SmartTrimInvocation.make(ffmpegURL: tool, sourceURL: tool,
                    destinationURL: tool, scope: scope, scriptURL: tool, pythonURL: tool, ffprobeURL: tool)
                XCTAssertEqual(invocation.arguments.contains("--full"), !scope.isAB)
            }
        }
    }
}
