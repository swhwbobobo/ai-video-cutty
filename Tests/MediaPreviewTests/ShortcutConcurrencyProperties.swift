import AppKit
import XCTest
@testable import MediaPreview

final class ShortcutConcurrencyProperties: XCTestCase {
    func testStoresSeeEachOthersChangesAndKeepConcurrentAssignments() throws {
        let suite = "Cutty.ShortcutTransactions." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stores = (0..<4).map { _ in ShortcutStore(defaults: defaults) }
        let actions = ShortcutAction.allCases
        for trial in 0..<8 {
            stores[0].restoreDefaults()
            DispatchQueue.concurrentPerform(iterations: actions.count) { index in
                let shortcut = PreviewShortcut(keyCode: UInt16(200 + trial * actions.count + index), modifiers: [.option])
                XCTAssertNil(stores[index % stores.count].set(shortcut, for: actions[index]))
            }
            for (index, action) in actions.enumerated() {
                let key = PreviewShortcut(keyCode: UInt16(200 + trial * actions.count + index), modifiers: [.option])
                XCTAssertEqual(stores[(index + 1) % stores.count].command(for: key), action)
            }
            let sharedKey = PreviewShortcut(keyCode: 500, modifiers: [.command])
            DispatchQueue.concurrentPerform(iterations: actions.count) { index in
                _ = stores[index % stores.count].set(sharedKey, for: actions[index])
            }
            let bindings = stores[0].bindings
            XCTAssertEqual(bindings.values.filter { $0 == sharedKey }.count, 1)
            XCTAssertTrue(stores.allSatisfy { $0.bindings == bindings })
        }
        defaults.set(Data("invalid".utf8), forKey: ShortcutStore.storageKey)
        XCTAssertTrue(stores.allSatisfy { $0.bindings == ShortcutStore.defaultBindings })
        var external = ShortcutStore.defaultBindings
        external[.mute] = PreviewShortcut(keyCode: 512, modifiers: [.shift])
        defaults.set(try JSONEncoder().encode(external), forKey: ShortcutStore.storageKey)
        XCTAssertTrue(stores.allSatisfy { $0.bindings == external })
        defaults.removeObject(forKey: ShortcutStore.storageKey)
        XCTAssertTrue(stores.allSatisfy { $0.bindings == ShortcutStore.defaultBindings })
    }
}
