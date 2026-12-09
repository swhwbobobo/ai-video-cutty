import AppKit
import XCTest
@testable import MediaPreview

final class SystemBoundaryProperties: XCTestCase {
    func testFileAuthoritiesAreCheckedBeforeStandardizingOrReadingFiles() throws {
        let manager = FileManager.default
        let directory = try testDirectory()
        let file = directory.appendingPathComponent("样本 #1.mov")
        try Data([42]).write(to: file)
        let link = directory.appendingPathComponent("链接.mov")
        try manager.createSymbolicLink(at: link, withDestinationURL: file)
        let second = directory.appendingPathComponent("second.mov")
        try Data([27]).write(to: second)
        func symlink(_ name: String, to target: String) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try manager.createSymbolicLink(atPath: url.path, withDestinationPath: target)
            return url
        }
        let relative = try symlink("relative.mov", to: file.lastPathComponent)
        let chained = try symlink("chained.mov", to: relative.lastPathComponent)
        let broken = try symlink("broken.mov", to: "missing.mov")
        let folder = try symlink("folder.mov", to: directory.path)
        let cycle = try symlink("cycle.mov", to: "cycle.mov")
        let absent = directory.appendingPathComponent("missing")
        var components = try XCTUnwrap(URLComponents(url: file, resolvingAgainstBaseURL: false))
        components.host = "example.invalid"
        let remote = try XCTUnwrap(components.url)
        components.host = "LOCALHOST"
        let local = try XCTUnwrap(components.url)
        let web = try XCTUnwrap(URL(string: "https://example.invalid/a.mov"))
        for prefix in [[], [""], ["-psn_0_42", ""]] {
            for input in [file.path, file.absoluteString, local.absoluteString] {
                XCTAssertEqual(LaunchInput.mediaURL(from: ["Cutty"] + prefix + [input])?.path, file.path)
            }
            for input in [remote.absoluteString, web.absoluteString] {
                XCTAssertNil(LaunchInput.mediaURL(from: ["Cutty"] + prefix + [input]))
            }
        }
        let mounted = "/Volumes/媒体/片段.mov"
        XCTAssertEqual(LaunchInput.mediaURL(from: ["Cutty", mounted])?.path, mounted)
        let eligible = [file, second, link, relative, chained, local]
        let candidates = eligible + [absent, directory, remote, web, broken, folder, cycle]
        for a in candidates { for b in candidates { for c in candidates {
            let selection = [a, b, c]
            XCTAssertEqual(ServiceInput.firstRegularFileURL(from: selection), selection.first(where: eligible.contains))
        } } }
        for selected in [link, relative, chained] {
            XCTAssertEqual(ServiceInput.firstRegularFileURL(from: [selected]), selected)
            XCTAssertEqual(MediaRoute.kind(for: selected), .video)
            XCTAssertEqual(MediaRoute.previewKind(for: selected), .video)
        }
        for invalid in [[web, directory], [broken, folder, cycle]] {
            for valid in [[], [file], [file, second]] {
                XCTAssertEqual(ServiceInput.firstRegularFileURL(from: invalid + valid), valid.first)
            }
        }
        var inspected = [URL]()
        _ = ServiceInput.firstRegularFileURL(from: [remote, web, file], isRegularFile: { inspected.append($0); return true })
        XCTAssertEqual(inspected, [file])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for selection in [[link], [remote, link]] {
            board.clearContents()
            XCTAssertTrue(board.writeObjects(selection.map { $0 as NSURL }))
            XCTAssertEqual(ServiceInput.firstRegularFileURL(from: board)?.path, link.path)
        }
    }

    func testLegacyShortcutsKeepCustomOwnersAcrossMigrationAndRepeatedWrites() throws {
        let defaults = try testDefaults()
        let pairs: [(ShortcutAction, ShortcutAction, UInt16)] = [(.jumpBack, .mute, 123), (.jumpForward, .restart, 124),
                                                                  (.jumpToA, .setA, 126), (.jumpToB, .setB, 125)]
        for mask in 0..<16 { for reverse in [false, true] { for alreadyMigrated in [false, true] {
            var legacy = ShortcutStore.defaultBindings
            for (index, pair) in pairs.enumerated() {
                let (jump, owner, code) = pair
                legacy[jump] = index < 2 ? PreviewShortcut(keyCode: code, modifiers: alreadyMigrated ? [.command] : []) : nil
                if mask & (1 << index) != 0 { legacy[owner] = PreviewShortcut(keyCode: code, modifiers: [.command]) }
            }
            // Swift encodes a non-string-keyed Dictionary as alternating JSON keys and values.
            let actions = reverse ? Array(ShortcutAction.allCases.reversed()) : ShortcutAction.allCases
            var raw: [Any] = []
            for action in actions {
                guard let value = legacy[action] else { continue }
                raw += [action.rawValue, ["keyCode": value.keyCode, "modifierFlags": value.modifierFlags] as [String: Any]]
            }
            defaults.set(try JSONSerialization.data(withJSONObject: raw), forKey: ShortcutStore.storageKey)
            for pass in 0..<3 {
                let store = ShortcutStore(defaults: defaults)
                let bindings = store.bindings
                XCTAssertEqual(Set(bindings.values).count, bindings.count)
                for (index, pair) in pairs.enumerated() {
                    let (jump, owner, code) = pair
                    let expected = mask & (1 << index) == 0 ? jump : owner
                    let key = PreviewShortcut(keyCode: code, modifiers: [.command, .function])
                    XCTAssertEqual(store.command(for: key), expected)
                    XCTAssertEqual(bindings[jump], expected == jump ? key : nil)
                }
                let reserved = PreviewShortcut(keyCode: 1, modifiers: [.command, .capsLock])
                XCTAssertNotNil(store.set(reserved, for: .zoomReset))
                XCTAssertNil(store.command(for: reserved))
                for code: UInt16 in 123...126 {
                    let key = PreviewShortcut(keyCode: code, modifiers: [.function])
                    XCTAssertNotNil(store.set(key, for: .zoomReset))
                    XCTAssertNil(PreviewKeyRouting.command(keyCode: code, modifiers: [.function]))
                    XCTAssertNotNil(PreviewArrowRouting.keyDownAction(keyCode: code, modifiers: [.function], playerRate: 0))
                }
                XCTAssertEqual(store.bindings, bindings)
                XCTAssertNil(store.set(.init(keyCode: UInt16(19 + pass), modifiers: [.option]), for: .zoomReset))
            }
        } } }
    }

    func testScreenshotFallbackDirectoryPublishesOnlyThePendingBytes() throws {
        let files = FileManager.default
        let root = try testDirectory()
        let source = root.appendingPathComponent("原片.mov")
        let original = Data([9, 8, 7])
        try original.write(to: source)
        let pending = Data([0xff, 0xd8, 1, 2, 3, 0xff, 0xd9])
        let occupied = Data([4, 5, 6])
        for mask in 0..<8 { for cancelled in [true, false] {
            let folder = root.appendingPathComponent("\(mask)-\(cancelled)")
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            func name(_ number: Int) -> String { "原片-截图-00\(number).jpg" }
            let existing = (1...3).filter { mask & (1 << ($0 - 1)) != 0 }
            for n in existing { try occupied.write(to: folder.appendingPathComponent(name(n))) }
            let firstFree = try XCTUnwrap((1...4).first { !existing.contains($0) })
            if cancelled {
                XCTAssertThrowsError(try VideoFrameScreenshotSavePlan.commitJPEGData(pending, beside: source, in: folder,
                    authorizeFinalMove: { _ in nil })) { error in
                    guard case VideoFrameScreenshotError.cancelled = error else { return XCTFail("Expected cancellation") }
                }
            } else {
                let output = try VideoFrameScreenshotSavePlan.commitJPEGData(pending, beside: source, in: folder)
                XCTAssertEqual(output.lastPathComponent, name(firstFree))
                XCTAssertEqual(try Data(contentsOf: output), pending)
            }
            let names = existing.map(name) + (cancelled ? [] : [name(firstFree)])
            XCTAssertEqual(Set(try files.contentsOfDirectory(atPath: folder.path)), Set(names))
            for n in existing { XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name(n))), occupied) }
            XCTAssertEqual(try Data(contentsOf: source), original)
        } }
    }
}
