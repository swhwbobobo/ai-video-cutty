// Compiled after production declarations by check.py.
func checkLoopRanges() {
    // Four independent coordinates (a,b,d,t) plus fixed zero. Four ranks
    // on either side suffice for every weak ordering, including ties.
    let samples: [Double] = [-4, -3, -2, -1, 0, 1, 2, 3, 4, -.infinity, .infinity, .nan]
    let marks: [Double?] = [nil] + samples.map { Optional($0) }
    var cases = 0
    for a in marks { for b in marks { for d in samples {
        let first = a ?? 0, second = b ?? d
        let validInput = (a != nil || b != nil) && d > 0 && d.isFinite && first.isFinite && second.isFinite
        let sorted = [first, second].sorted()
        let lo = sorted[0] < 0 ? 0 : sorted[0]
        let hi = sorted[1] > d ? d : sorted[1]
        let valid = validInput && lo < hi
        let actual = ABLoopMath.normalized(a: a, b: b, duration: d)
        precondition((actual != nil) == valid)
        if let actual { precondition(actual.lowerBound == lo && actual.upperBound == hi) }
        precondition(ABLoopMath.endTarget(a: a, b: b, duration: d) == (valid ? lo : 0))
        for t in samples {
            let restart = ABLoopMath.restartTarget(time: t, a: a, b: b, duration: d)
            let expected: Double? = d.isFinite && d > 0 && t >= (valid ? hi : d) ? (valid ? lo : 0) : nil
            precondition(restart == expected)
            cases += 1
        }
    } } }
    print("A/B order representatives: \(cases)")
}

func checkMetadata() {
    let placeholder = MediaMetadata(row1: [], row2: [])
    let rich = MediaMetadata(row1: ["A", "B"], row2: [])
    var initial = MetadataProgression(provisional: placeholder)
    var states = [initial]
    _ = initial.receiveNative(placeholder)
    states.append(initial)
    _ = initial.receiveFFprobe(.success(rich))
    states.append(initial)
    var cases = 0
    for state in states {
        // Row counts partition exactly the guards of isSubstantive and compact.
        for first in [[], ["x"], ["x","y"]] { for second in [[], ["z"]] {
            let payload = MediaMetadata(row1: first, row2: second)
            for event in 0..<3 {
                var next = state
                let events: [MediaMetadataUpdate]
                let expected: MediaMetadataStage
                switch event {
                case 0:
                    events = next.receiveNative(payload)
                    expected = max(state.stage, .native)
                case 1:
                    events = next.receiveFFprobe(.success(payload))
                    expected = first.count >= 2 || !second.isEmpty ? .enriched : state.stage
                default:
                    events = next.receiveFFprobe(.failure(.timedOut))
                    expected = state.stage
                }
                precondition(next.stage == expected)
                if expected == state.stage {
                    precondition(events.isEmpty && next.metadata == state.metadata)
                } else {
                    precondition(events == [MediaMetadataUpdate(stage: expected, metadata: next.metadata)])
                    precondition(!next.metadata.row1.isEmpty && !next.metadata.row2.isEmpty)
                }
                cases += 1
            }
        } }
    }
    print("Metadata abstract transitions: \(cases)")
}

func checkGeometry() {
    var cases = 0
    for width in 1...6 { for height in 1...6 {
        let size = CGSize(width: width, height: height)
        for turns in 0...3 { for mirror in [false, true] {
            let transform = VideoDisplayTransform(quarterTurnsClockwise: turns, isMirrored: mirror)
            let out = transform.outputSize(for: size)
            for x in 0..<width { for y in 0..<height {
                for w in 1...(width - x) { for h in 1...(height - y) {
                    let top = CGRect(x: x, y: y, width: w, height: h)
                    let bottom = CGRect(x: x, y: height - y - h, width: w, height: h)
                    let preview = bottom.applying(transform.appKitAffineTransform(for: size)).standardized
                    let export = transform.transformedRect(top, in: size)
                    precondition(export == CGRect(x: preview.minX, y: out.height - preview.maxY,
                                                  width: preview.width, height: preview.height))
                    precondition(CGRect(origin: .zero, size: out).contains(export))
                    precondition(export.width * export.height == top.width * top.height)
                    cases += 1
                } }
            } }
        } }
    } }
    print("Preview/export geometry bounded comparisons: \(cases)")
}

func checkSeekCoordinator() {
    // A foreign request stands for all IDs other than the single pending ID.
    let foreign = ABLoopExactSeekRequest(targetSeconds: 2, resumeRate: 4)
    var cases = 0
    for initialRate: Float? in [nil, -2, 0, 3] {
        for action in 0..<6 {
            var coordinator = ABLoopExactSeekCoordinator()
            var pending: ABLoopExactSeekRequest?
            if let rate = initialRate {
                guard case .pauseAndSeek(let request) = coordinator.begin(targetSeconds: 1, resumeRate: rate) else {
                    preconditionFailure("initial begin refused")
                }
                pending = request
                precondition(request.id != foreign.id)
            }
            let busy = pending != nil
            switch action {
            case 0:
                if case .pauseAndSeek(let started) = coordinator.begin(targetSeconds: 5, resumeRate: -1) {
                    precondition(!busy && started.targetSeconds == 5 && started.resumeRate == -1)
                } else { precondition(busy) }
                precondition(coordinator.isSeeking)
            case 1:
                precondition(coordinator.cancel() == busy && !coordinator.isSeeking)
            default:
                let matching = action >= 4 && busy
                let complete = action % 2 == 1
                let token = matching ? pending! : foreign
                let command = coordinator.finish(token, completed: complete)
                let expected: ABLoopExactSeekCommand? = matching && complete && token.resumeRate != 0 ? .resume(token.resumeRate) : nil
                precondition(command == expected)
                precondition(coordinator.isSeeking == (busy && !matching))
            }
            cases += 1
        }
    }
    print("Exact-seek abstract transitions: \(cases)")
}

checkLoopRanges()
checkMetadata()
checkSeekCoordinator()
checkGeometry()
var markers = ABMarkerState()
_ = markers.setRange(start: 0, length: 0.5, sourceDuration: 2)
let prior = markers
let accepted = markers.setRange(start: 1, length: Double.ulpOfOne / 4, sourceDuration: 2)
if accepted && markers.resolvedRange(duration: 2) == nil {
    print("COUNTEREXAMPLE: setRange accepted a collapsed range")
    exit(1)
}
precondition(accepted || markers == prior)
print("Sub-ULP range validation passed")
