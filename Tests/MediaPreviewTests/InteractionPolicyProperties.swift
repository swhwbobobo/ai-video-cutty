import AppKit
import AVFoundation
import XCTest
@testable import MediaPreview

final class InteractionPolicyProperties: XCTestCase {
    func testAudioExportFormatsPreserveSelectedSamplesAndTrackLayout() throws {
        let ffmpeg = try XCTUnwrap(FFmpegLocator.executableURL())
        let probe = try XCTUnwrap(ExternalMediaToolLocator.executableURL(named: "ffprobe"))
        let root = try testDirectory()
        let selection = CMTimeRange(start: CMTime(value: 3, timescale: 4), duration: CMTime(value: 1, timescale: 2))
        for (sampleRate, channels, ext) in [(44100, 1, "wav"), (48000, 2, "mov")] {
            let base = "片 段.\(sampleRate)"
            let source = root.appendingPathComponent(base + "." + ext)
            // The opening silence distinguishes a genuine A/B cut from a short export starting at zero.
            let signal = "aevalsrc=if(lt(t\\,0.5)\\,0\\,0.5*sin(2*PI*440*t)):s=\(sampleRate):d=1.5"
            var inputs = ["-v", "error", "-f", "lavfi", "-i", signal]
            if ext == "mov" {
                inputs += ["-f", "lavfi", "-i", "color=s=32x32:r=8:d=1.5", "-c:v", "mpeg4"]
            }
            _ = try testCommandData(ffmpeg, inputs + ["-ac", String(channels), "-c:a", "pcm_s16le", "-n", source.path])
            for range in [nil, selection] {
                for (format, fileExtension, codec, container) in [(AudioExportFormat.wav, "wav", "pcm_s16le", "wav"),
                      (.mp3, "mp3", "mp3", "mp3"), (.aac, "m4a", "aac", "m4a")] {
                    let plan = FFmpegAudioExportPlan.make(sourceURL: source, timeRange: range, format: format)
                    let name = plan.suggestedFilename(for: source)
                    XCTAssertEqual(name, base + (range == nil ? "-音频." : "-AB音频.") + fileExtension)
                    let output = root.appendingPathComponent(name)
                    _ = try testCommandData(ffmpeg, plan.arguments(sourceURL: source, destinationURL: output))
                    let json = try testCommandData(probe, ["-v", "error", "-show_entries",
                        "stream=codec_name,sample_rate,channels:format=format_name", "-of", "json", output.path])
                    let info = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
                    let streams = try XCTUnwrap(info["streams"] as? [[String: Any]])
                    XCTAssertEqual(streams.count, 1, name)
                    let audio = try XCTUnwrap(streams.first)
                    XCTAssertEqual(audio["codec_name"] as? String, codec)
                    XCTAssertEqual(audio["sample_rate"] as? String, String(sampleRate))
                    XCTAssertEqual(audio["channels"] as? Int, channels)
                    let metadata = try XCTUnwrap(info["format"] as? [String: String])
                    XCTAssertTrue(try XCTUnwrap(metadata["format_name"]).split(separator: ",").contains(Substring(container)))
                    // Decode all formats into a common clock for checking the audible selection.
                    let decoded = try testCommandData(ffmpeg, ["-v", "error", "-i", output.path, "-ac", "1", "-ar", "8000",
                                                   "-f", "s16le", "pipe:1"])
                    let samples = decoded.withUnsafeBytes { bytes in
                        stride(from: 0, to: bytes.count, by: 2).map {
                            abs(Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: Int16.self))))
                        }
                    }
                    let expectedSamples = range == nil ? 12000 : 4000
                    // AAC/MP3 decoders can expose a final codec frame of padding.
                    XCTAssertEqual(Double(samples.count), Double(expectedSamples), accuracy: 225, name)
                    guard samples.count >= expectedSamples - 225 else { continue }
                    let beginning = samples[200..<1000].max() ?? 0
                    if range == nil { XCTAssertLessThan(beginning, 50, name) }
                    else { XCTAssertGreaterThan(beginning, 3000, name) }
                    XCTAssertGreaterThan(samples[(expectedSamples - 1200)..<(expectedSamples - 400)].max() ?? 0, 3000, name)
                }
            }
        }
    }

    @MainActor
    func testTextCommandRecognitionAndUnicodeSelection() throws {
        let flags: [NSEvent.ModifierFlags] = [.command, .control, .option, .shift]
        for mask in 0..<16 {
            let modifiers = flags.indices.reduce(into: NSEvent.ModifierFlags()) {
                if mask & (1 << $1) != 0 { $0.insert(flags[$1]) }
            }
            for extra: NSEvent.ModifierFlags in [[], [.capsLock, .numericPad, .function]] {
                for type: NSEvent.EventType in [.keyDown, .keyUp] {
                    for code: UInt16 in [0, 8, 36, 76] {
                        let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers.union(extra),
                            timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                            isARepeat: false, keyCode: code))
                        XCTAssertEqual(PreviewTextInputFocus.isSelectAll(event), type == .keyDown && code == 0 && mask == 1)
                        XCTAssertEqual(PreviewTextInputFocus.isReturn(event), type == .keyDown && (code == 36 || code == 76) && mask == 0)
                    }
                }
            }
        }
        let editor = NSTextView()
        for value in ["3.99", "场景🎬.mov", "e\u{301} 9"] {
            editor.string = value
            for offset in [0, value.utf16.count] {
                editor.setSelectedRange(NSRange(location: offset, length: 0))
                XCTAssertTrue(PreviewTextInputFocus.selectAll(firstResponder: editor))
                XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: value.utf16.count))
            }
        }
    }

    @MainActor
    func testTargetDurationDoubleClickCoversFieldEditorGapAndSecondsUnit() throws {
        let url = URL(fileURLWithPath: "/tmp/duration-interaction.mp4")
        let plan = try XCTUnwrap(FFmpegTrimExportPlan.make(sourceURL: url, mediaKind: .video))
        let controller = PreviewController(url: url, mediaKind: .video, metadataInspector: nil)
        defer { controller.tearDown() }
        let panel = PreviewPanel(contentRect: CGRect(x: 0, y: 0, width: 1306, height: 900),
                                 styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        panel.contentViewController = controller
        let context = InlineVideoCropExportContext(scope: .full(sourceDuration: 6.25), plan: plan,
                                                   executableURL: URL(fileURLWithPath: "/usr/bin/ffmpeg"),
                                                   displayTransform: .init(), sourceHasAudio: true)
        controller.enterInlineVideoCrop(sourceSize: CGSize(width: 1920, height: 1080), context: context)
        controller.view.layoutSubtreeIfNeeded()
        func fields(_ view: NSView) -> [NSTextField] {
            view.subviews.flatMap(fields) + ((view as? NSTextField).map { [$0] } ?? [])
        }
        let field = try XCTUnwrap(fields(controller.view).first { $0.identifier?.rawValue == "inline-crop-target-duration" })
        let unit = try XCTUnwrap(field.superview?.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "秒" })
        let box = field.convert(field.bounds, to: nil)
        let label = unit.convert(unit.bounds, to: nil)
        let originalFrame = panel.frame
        let originalZoom = panel.isZoomed
        let content = panel.contentLayoutRect
        XCTAssertFalse(panel.isTitlebarBackgroundClick(at: CGPoint(x: content.midX, y: content.midY)))
        func click(_ x: CGFloat, count: Int) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: x, y: box.midY),
                modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                eventNumber: count, clickCount: count, pressure: 1))
            panel.sendEvent(event)
        }
        let gap = (box.maxX + label.minX) / 2
        for x in [label.midX, gap] {
            panel.makeFirstResponder(nil)
            try click(x, count: 1)
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.string = "6.2500"
            editor.setSelectedRange(NSRange(location: 2, length: 0))
            try click(x, count: 1)
            XCTAssertTrue(editor === field.currentEditor())
            XCTAssertEqual(editor.string, "6.2500")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 0))
        }
        for x in [label.midX, gap, box.minX + 1, box.midX, box.maxX - 1] {
            field.selectText(nil)
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.setSelectedRange(NSRange(location: 1, length: 0))
            let value = editor.string
            try click(x, count: 2)
            let active = try XCTUnwrap(field.currentEditor() as? NSTextView)
            XCTAssertEqual(active.string, value)
            XCTAssertEqual(active.selectedRange(), NSRange(location: 0, length: value.utf16.count), "x=\(x)")
            XCTAssertEqual(panel.frame, originalFrame)
            XCTAssertEqual(panel.isZoomed, originalZoom)
        }
    }

    func testSpaceAtEndIsSpecificToStoppedNonloopingVideo() {
        let tick = 1.0 / 600
        for d in [1.0, 10.0, 60.0, 86400.0] {
            let boundary = d - tick
            for t in [0, d - 0.5, boundary.nextDown, boundary, d, d.nextUp, .nan] {
                for kind: MediaKind in [.video, .audio, .image, .unsupported] {
                    for loop in [false, true] {
                        for rate: Float in [-1, 0, 1, 4] {
                            let restart = kind == .video && !loop && rate == 0 && t >= boundary
                            XCTAssertEqual(PlaybackLoopPolicy.spaceAction(mediaKind: kind, loopEnabled: loop,
                                playerRate: rate, currentTime: t, duration: d), restart ? .restartFromBeginning : .togglePlayback)
                        }
                    }
                }
            }
        }
    }
}
