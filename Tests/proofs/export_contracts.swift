// check.py compiles this file alongside the live production declarations.
func checkByteBudgets() throws {
    let edges: [Double] = [.nan, .infinity, -1, 0, 1e-7, 1e-6, 0.016384, 0.016386,
                           1, 2, 1e6, Double(Int64.max) / 1e6, .greatestFiniteMagnitude]
    var accepted = 0, retries = 0
    for mb in edges.flatMap({ [$0.nextDown, $0, $0.nextUp] }) {
        if let jpeg = ImageJPEGCompressionTarget(decimalMegabytes: mb) {
            precondition(jpeg.requestedBytes > 0 && jpeg.safeCapBytes >= 1 && jpeg.safeCapBytes <= jpeg.requestedBytes)
            precondition(jpeg.safeCapBytes + jpeg.safetyMarginBytes == jpeg.requestedBytes)
        }
        for seconds in [Double.leastNonzeroMagnitude, 0.75, 10, 1e10, .greatestFiniteMagnitude] {
            for audio in [true, false] {
                guard let plan = try? VideoTargetSizeExportPlan.make(decimalMegabytes: mb, duration: seconds,
                                                                      sourceHasAudio: audio) else { continue }
                accepted += 1
                let maximum = VideoTargetSizeExportPlan.maximumVideoBitrate
                let minimum = VideoTargetSizeExportPlan.minimumVideoBitrate
                precondition((minimum...maximum).contains(plan.initialVideoBitrate) && maximum * 2 <= Int(Int32.max))
                for bytes in [-1, 0, plan.targetBytes - 1, plan.targetBytes, Int64.max] {
                    precondition(plan.isWithinTarget(actualBytes: bytes) == (bytes >= 0 && bytes < plan.targetBytes))
                    for rate in [minimum, minimum + 1, plan.initialVideoBitrate, maximum] {
                        let next = plan.retryVideoBitrate(current: rate, actualBytes: bytes)
                        if bytes < plan.targetBytes || rate == minimum { precondition(next == nil) }
                        else {
                            guard let next else { preconditionFailure("over budget and above floor should lower rate") }
                            precondition(minimum <= next && next < rate)
                            retries += 1
                        }
                    }
                }
            }
        }
    }
    precondition(accepted > 0 && retries > 0)
    print("Image/video budget boundaries: \(accepted) accepted video plans, \(retries) decreasing retries")
}

func checkRasterWidths() throws {
    let top = Double(Int32.max)
    let points = [-Double.infinity, -1, 0, 1, 2, 3, 4, 641, top-1, top, top+1, .infinity, .nan]
        .flatMap { [$0.nextDown, $0, $0.nextUp] }
    for w in points { for h in points {
        let result = VideoExportDimensions.even(width: w, height: h)
        let valid = w >= 2 && w < top + 1 && h >= 2 && h < top + 1
        precondition((result != nil) == valid)
        if let size = result {
            precondition(size.width % 2 == 0 && Double(size.width) <= w && w - Double(size.width) < 2)
            precondition(size.height % 2 == 0 && Double(size.height) <= h && h - Double(size.height) < 2)
        }
    } }
    let sides = [2, 4, 6, 10, 18, 32, 720, 1080, 1920, Int(Int32.max) - 1]
    for sw in sides { for sh in sides { for ow in sides { for oh in sides {
        let source = VideoExportDimensions(width: sw, height: sh)!
        let output = VideoExportDimensions(width: ow, height: oh)!
        // Independent characterization: a valid filling raster covers the canvas and
        // the exact rational scaled size, with less than two pixels of rounding on each axis.
        func covers(_ w: Int, _ h: Int) -> Bool {
            w >= ow && h >= oh && Int64(w) * Int64(sh) >= Int64(oh) * Int64(sw)
                && Int64(h) * Int64(sw) >= Int64(ow) * Int64(sh)
        }
        let fitLimit = Int(Int32.max) - 1
        let fill = source.scaledToFill(output)
        precondition((fill != nil) == covers(fitLimit, fitLimit))
        if let fill {
            precondition(covers(fill.width, fill.height))
            precondition(!covers(fill.width - 2, fill.height) && !covers(fill.width, fill.height - 2))
        }
        for upscale in [false, true] {
            let fit = VideoCanvasFitPlan(preset: .custom, sourceDimensions: source, outputDimensions: output, allowUpscaling: upscale)
            let content = fit.contentDimensions
            precondition(content.width <= ow && content.height <= oh)
            precondition(upscale || (content.width <= sw && content.height <= sh))
            precondition(content.width % 2 == 0 && content.height % 2 == 0)
        }
    } } } }
    do {
        _ = try VideoExportResolutionPlan.make(inputSize: CGSize(width: 1920, height: 1080), preset: .custom,
                                                customWidth: 2_147_483_646, customHeight: 1_210_000_000, scalesContent: true)
        preconditionFailure("accepted unrepresentable intermediate raster")
    } catch VideoExportResolutionError.scaledRasterTooLarge {}
    print("Raster conversion: \(points.count * points.count) boundaries; canvas fit: 20,000 cases")
}

func checkClockProjection() {
    let rates: [Double?] = [nil, -.infinity, 0, 1, 1.49, 1.5, 23.976, 29.97, 60, 239.9, 240, 241, .nan]
    let times: [Double] = [-1, 0, 0.5, 1.0.nextDown, 1, 60.0.nextDown, 123456,
                           Double(Int64.max).nextDown, Double(Int64.max), .infinity, .nan]
    for t in times { for fps in rates {
        let label = PlaybackTimecode.string(time: t, frameRate: fps)
        let parts = label.split { $0 == ":" || $0 == "." }.compactMap { Int64($0) }
        precondition(parts.count == 3)
        let whole = Int64(exactly: (t.isFinite ? max(t, 0) : 0).rounded(.down)) ?? 0
        precondition(parts[0] == whole / 60 && parts[1] == whole % 60)
        let nominal = PlaybackTimecode.sanitizedFrameRate(fps).map { Int64($0.rounded()) } ?? 100
        precondition((0..<nominal).contains(parts[2]))
    } }
    var edges = 0
    for fps in [24, 25, 30, 60] {
        for frame in 1..<(10 * fps) {
            let time = CMTime(value: Int64(frame), timescale: Int32(fps)).seconds
            for (t, expectedFrame) in [(time, frame), (time.nextDown, frame - 1),
                                       ((Double(frame) - 0.5) / Double(fps), frame - 1)] {
                let label = PlaybackTimecode.string(time: t, frameRate: Double(fps))
                let digits = label.split { $0 == ":" || $0 == "." }.compactMap { Int($0) }
                precondition(digits == [0, expectedFrame / fps, expectedFrame % fps], "frame \(frame) at \(fps): \(label)")
                edges += 1
            }
        }
    }
    print("CFR timecode at exact and earlier sample positions: \(edges)")
    // Both clips contain four frames lasting one second but have different frame boundaries.
    let timestamps = [[0.0, 0.25, 0.5, 0.75], [0.0, 0.125, 0.25, 0.75]]
    let visible = timestamps.map { $0.lastIndex(where: { $0 <= 0.4 })! }
    precondition(visible == [1, 2] && PlaybackTimecode.string(time: 0.4, frameRate: 4) == "00:00.01")
    for a in [0.0, 0.5, 1, 60, 3600] {
        for span in [a.nextUp - a, 1e-12, 0.49e-9, 0.51e-9, 1e-9, 1.0/24.0] {
            let b = a + span
            if let range = ABTrimExportPlan.timeRange(a: a, b: b, duration: 3601) {
                precondition(range.isValid && range.start >= .zero && range.end > range.start)
                precondition(abs(range.start.seconds - a) <= 1e-9 && abs(range.end.seconds - b) <= 1e-9)
            }
        }
    }
    precondition(ABTrimExportPlan.timeRange(a: 1, b: 1 + 1e-12, duration: 2) == nil)
    print("Time labels: 143 numeric boundaries; nominal VFR frame counterexample; nanosecond projection")
}

try checkByteBudgets()
try checkRasterWidths()
checkClockProjection()
