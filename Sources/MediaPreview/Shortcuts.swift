import AppKit
import Foundation

enum UsageManualLocator {
    static let markdownName = "使用说明.md"
    static let pdfName = "使用说明.pdf"

    static func manualURL(
        bundleURL: URL = Bundle.main.bundleURL,
        workingDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
        exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> URL? {
        let resources = bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        let siblingDirectory = bundleURL.deletingLastPathComponent()
        let localDocs = workingDirectory.appendingPathComponent("Docs", isDirectory: true)
        let candidates = [
            resources.appendingPathComponent(pdfName),
            siblingDirectory.appendingPathComponent(pdfName),
            localDocs.appendingPathComponent(pdfName),
            resources.appendingPathComponent(markdownName),
            siblingDirectory.appendingPathComponent(markdownName),
            localDocs.appendingPathComponent(markdownName)
        ]
        return candidates.first(where: exists)
    }
}

/// Locates the user-visible installation script. It is opened only after the
/// user presses the install action; the app never runs installers by itself.
enum FFmpegInstallScriptLocator {
    static let filename = "安装 FFmpeg.command"

    static func scriptURL(
        bundleURL: URL = Bundle.main.bundleURL,
        workingDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
        exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> URL? {
        let resources = bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        let siblingDirectory = bundleURL.deletingLastPathComponent()
        let scripts = workingDirectory.appendingPathComponent("Scripts", isDirectory: true)
        return [resources.appendingPathComponent(filename), siblingDirectory.appendingPathComponent(filename), scripts.appendingPathComponent(filename)].first(where: exists)
    }
}

/// Global preview shortcuts must not bypass AppKit's responder chain while a
/// text control owns focus. The monitor yields the entire event (rather than
/// listing individual shortcuts) so standard editing commands keep working.
@MainActor
enum PreviewTextInputFocus {
    static func yieldsToAppKit(firstResponder: NSResponder?) -> Bool {
        if let textField = firstResponder as? NSTextField {
            return textField.isEditable
        }
        if let textView = firstResponder as? NSTextView {
            return textView.isEditable || textView.isFieldEditor
        }
        return false
    }

    static func isSelectAll(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.keyCode == 0 &&
            event.modifierFlags.intersection([.shift, .control, .option, .command]) == [.command]
    }

    static func isReturn(_ event: NSEvent) -> Bool {
        event.type == .keyDown && [UInt16(36), 76].contains(event.keyCode) &&
            event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty
    }

    @discardableResult
    static func selectAll(firstResponder: NSResponder?) -> Bool {
        if let textView = firstResponder as? NSTextView,
           textView.isEditable || textView.isFieldEditor {
            textView.selectAll(nil)
            return true
        }
        if let textField = firstResponder as? NSTextField, textField.isEditable {
            textField.selectText(nil)
            return true
        }
        return false
    }
}

enum PreviewKeyRouting {
    static func command(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> PreviewKeyCommand? {
        let shortcut = PreviewShortcut(keyCode: keyCode, modifiers: modifiers)
        // Plain arrows are dedicated transport controls. Command-arrow
        // bindings, including A/B marker jumps, remain configurable through
        // the shortcut store while the hardware-added Fn flag is normalized
        // away.
        guard !PreviewArrowRouting.isPlainArrow(shortcut) else { return nil }
        return ShortcutStore.shared.command(for: shortcut)?.keyCommand
    }
}

enum PreviewArrowAction: Equatable {
    case stepFrame(Int)
    case startShuttle(ShuttleDirection)
    case restoreForwardPlayback
    case adjustVolume(Float)
}

/// Keeps plain-arrow behavior independent from customizable shortcuts. The
/// controller owns the actual AVPlayer calls and the rate to restore.
enum PreviewArrowRouting {
    static let shuttleRate: Float = 1.5
    static let volumeIncrement: Float = 0.10

    static func isPlainArrow(_ shortcut: PreviewShortcut) -> Bool {
        shortcut.modifiers.isEmpty && [UInt16(123), 124, 125, 126].contains(shortcut.keyCode)
    }

    static func keyDownAction(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, playerRate: Float) -> PreviewArrowAction? {
        let shortcut = PreviewShortcut(keyCode: keyCode, modifiers: modifiers)
        guard isPlainArrow(shortcut) else { return nil }
        switch keyCode {
        case 123:
            return playerRate == 0 ? .stepFrame(-1) : .startShuttle(.reverse)
        case 124:
            return playerRate == 0 ? .stepFrame(1) : .startShuttle(.forward)
        case 125:
            return .adjustVolume(-volumeIncrement)
        case 126:
            return .adjustVolume(volumeIncrement)
        default:
            return nil
        }
    }

    static func keyUpAction(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> PreviewArrowAction? {
        let shortcut = PreviewShortcut(keyCode: keyCode, modifiers: modifiers)
        guard isPlainArrow(shortcut), keyCode == 123 || keyCode == 124 else { return nil }
        return .restoreForwardPlayback
    }

    static func adjustedVolume(current: Float, by delta: Float) -> Float {
        Float(VolumeControlMath.clamped(CGFloat(current + delta)))
    }
}

enum ShortcutAction: String, CaseIterable, Codable, Identifiable {
    case togglePlayback, close, jumpBack, jumpForward, jumpToA, jumpToB, shuttleReverse, pause, shuttleForward, setA, setB, restart, toggleLoop, clearAB, mute, zoomReset
    var id: String { rawValue }
    var title: String { definition.title }
    var keyCommand: PreviewKeyCommand { definition.command }
    var defaultShortcut: PreviewShortcut {
        PreviewShortcut(keyCode: definition.code, modifiers: definition.modifiers)
    }

    private var definition: (title: String, command: PreviewKeyCommand, code: UInt16, modifiers: NSEvent.ModifierFlags) {
        switch self {
        case .togglePlayback: ("播放 / 暂停", .togglePlayback, 49, [])
        case .close: ("关闭预览", .close, 12, [.command])
        case .jumpBack: ("后退 5%（⌘←）", .jump(-0.05), 123, [.command])
        case .jumpForward: ("前进 5%（⌘→）", .jump(0.05), 124, [.command])
        case .jumpToA: ("跳到 A 点", .jumpToA, 126, [.command])
        case .jumpToB: ("跳到 B 点", .jumpToB, 125, [.command])
        case .shuttleReverse: ("J 倒放", .shuttle(.reverse), 38, [])
        case .pause: ("K 暂停", .pause, 40, [])
        case .shuttleForward: ("L 快进", .shuttle(.forward), 37, [])
        case .setA: ("设置 A", .setA, 34, [])
        case .setB: ("设置 B", .setB, 31, [])
        case .restart: ("重新开始", .restart, 15, [])
        case .toggleLoop: ("循环", .toggleLoop, 35, [])
        case .clearAB: ("清除 A-B", .clearAB, 7, [])
        case .mute: ("静音", .mute, 46, [])
        case .zoomReset: ("重置缩放", .zoomReset, 29, [])
        }
    }
}

enum PreviewKeyCommand: Equatable { case togglePlayback, close, jump(Double), jumpToA, jumpToB, shuttle(ShuttleDirection), pause, setA, setB, restart, toggleLoop, clearAB, mute, zoomReset }

struct PreviewShortcut: Codable, Hashable, Sendable {
    let keyCode: UInt16
    let modifierFlags: UInt
    init(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        self.keyCode = keyCode
        // macOS reports the arrow cluster with an implicit `.function` flag.
        // It is hardware-derived rather than a user-selected modifier, so keeping
        // it would make the default left/right shortcuts fail on real keyboards.
        modifierFlags = modifiers.intersection([.shift, .control, .option, .command]).rawValue
    }
    var modifiers: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifierFlags) }
    var isFinderSave: Bool { keyCode == 1 && modifiers == [.command] }
    var display: String {
        let marks = [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
            .compactMap { modifiers.contains($0.0) ? $0.1 : nil }.joined()
        let names: [UInt16: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 11: "B",
            12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4",
            22: "6", 23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O",
            32: "U", 33: "[", 34: "I", 35: "P", 36: "Return", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";",
            42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 48: "Tab", 49: "Space", 50: "`", 51: "Delete",
            53: "Esc", 123: "←", 124: "→", 125: "↓", 126: "↑"
        ]
        return marks + (names[keyCode] ?? "Key \(keyCode)")
    }
}

final class ShortcutStore: @unchecked Sendable {
    static let storageKey = "PreviewShortcutBindings.v1"
    static let shared = ShortcutStore(defaults: .standard)
    private let defaults: UserDefaults
    init(defaults: UserDefaults) { self.defaults = defaults }
    static let defaultBindings = Dictionary(uniqueKeysWithValues: ShortcutAction.allCases.map { ($0, $0.defaultShortcut) })
    // A second settings window may use a different store backed by the same defaults.
    private static let lock = NSRecursiveLock()
    private var cachedData: Data?
    private var cachedBindings = defaultBindings

    var bindings: [ShortcutAction: PreviewShortcut] { Self.lock.withLock { currentBindings() } }

    private func currentBindings() -> [ShortcutAction: PreviewShortcut] {
        let data = defaults.data(forKey: Self.storageKey)
        if data != cachedData {
            cachedData = data
            cachedBindings = Self.resolve(data)
        }
        return cachedBindings
    }

    private static func resolve(_ data: Data?) -> [ShortcutAction: PreviewShortcut] {
        guard let data, let decoded = try? JSONDecoder().decode([ShortcutAction: PreviewShortcut].self, from: data) else { return defaultBindings }
        var resolved: [ShortcutAction: PreviewShortcut] = [:]
        // Usable saved customizations have priority over defaults introduced by an upgrade.
        // Stable action order also makes a previously ambiguous persisted map deterministic.
        for action in ShortcutAction.allCases {
            guard let saved = decoded[action] else { continue }
            let shortcut = PreviewShortcut(keyCode: saved.keyCode, modifiers: saved.modifiers)
            guard shortcut != Self.defaultBindings[action], !shortcut.isFinderSave,
                  !PreviewArrowRouting.isPlainArrow(shortcut), !resolved.values.contains(shortcut) else { continue }
            resolved[action] = shortcut
        }
        for action in ShortcutAction.allCases where resolved[action] == nil {
            if let shortcut = Self.defaultBindings[action], !resolved.values.contains(shortcut) {
                resolved[action] = shortcut
            }
        }
        return resolved
    }
    func command(for shortcut: PreviewShortcut) -> ShortcutAction? {
        guard !shortcut.isFinderSave else { return nil }
        return bindings.first { $0.value == shortcut }?.key
    }
    func conflict(for action: ShortcutAction, shortcut: PreviewShortcut) -> ShortcutAction? { bindings.first { $0.key != action && $0.value == shortcut }?.key }
    @discardableResult func set(_ shortcut: PreviewShortcut, for action: ShortcutAction) -> ShortcutAction? {
        guard !shortcut.isFinderSave else { return .close }
        guard !PreviewArrowRouting.isPlainArrow(shortcut) else { return action }
        return Self.lock.withLock {
            var next = currentBindings()
            if let owner = next.first(where: { $0.key != action && $0.value == shortcut }) { return owner.key }
            next[action] = shortcut
            defaults.set(try? JSONEncoder().encode(next), forKey: Self.storageKey)
            return nil
        }
    }
    func restoreDefaults() { Self.lock.withLock { defaults.removeObject(forKey: Self.storageKey) } }
}

@MainActor
final class ShortcutSettingsWindowController: NSWindowController, NSWindowDelegate {
    private let store: ShortcutStore
    private let stack = NSStackView()
    private let message = NSTextField(labelWithString: "选择一个项目后，按下新的快捷键组合。⌘S 保留给 Finder。")
    private var captureAction: ShortcutAction?
    private var eventMonitor: Any?
    private var buttons: [ShortcutAction: NSButton] = [:]

    init(store: ShortcutStore) {
        self.store = store
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 560), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "设置"
        super.init(window: window)
        window.delegate = self
        buildInterface()
    }
    required init?(coder: NSCoder) { nil }
    func windowWillClose(_ notification: Notification) { stopCapture() }

    private func buildInterface() {
        guard let content = window?.contentView else { return }
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18), stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18), stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 16), stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -16)])
        message.textColor = .secondaryLabelColor; message.font = .systemFont(ofSize: 12); stack.addArrangedSubview(message)
        for action in ShortcutAction.allCases {
            let row = NSStackView(); row.orientation = .horizontal; row.alignment = .centerY; row.distribution = .fill
            let label = NSTextField(labelWithString: action.title); label.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let button = NSButton(title: store.bindings[action]?.display ?? "未设置", target: self, action: #selector(beginCapture(_:)))
            button.tag = ShortcutAction.allCases.firstIndex(of: action) ?? 0; button.widthAnchor.constraint(equalToConstant: 120).isActive = true
            row.addArrangedSubview(label); row.addArrangedSubview(button); stack.addArrangedSubview(row); buttons[action] = button
        }
        let restore = NSButton(title: "恢复默认设置", target: self, action: #selector(restoreDefaults(_:)))
        stack.addArrangedSubview(restore)
    }
    @objc private func beginCapture(_ sender: NSButton) {
        guard let action = ShortcutAction.allCases[safe: sender.tag] else { return }
        stopCapture(); captureAction = action; sender.title = "按下快捷键…"; message.stringValue = "正在设置“\(action.title)”；按 Escape 取消。"
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.captureAction != nil else { return event }
            if event.keyCode == 53 { self.stopCapture(); self.refresh(); return nil }
            self.finishCapture(PreviewShortcut(keyCode: event.keyCode, modifiers: event.modifierFlags))
            return nil
        }
    }
    private func finishCapture(_ shortcut: PreviewShortcut) {
        guard let action = captureAction else { return }
        if shortcut.isFinderSave { message.stringValue = "⌘S 固定保留给 Finder，不能使用。" }
        else if PreviewArrowRouting.isPlainArrow(shortcut) { message.stringValue = "方向键用于逐帧、快放和音量。请加修饰键或选择其他按键。" }
        else if let duplicate = store.set(shortcut, for: action) { message.stringValue = "与“\(duplicate.title)”重复；未保存。" }
        else { message.stringValue = "已设置“\(action.title)”为 \(shortcut.display)。" }
        stopCapture(); refresh()
    }
    @objc private func restoreDefaults(_ sender: Any?) { stopCapture(); store.restoreDefaults(); message.stringValue = "已恢复默认快捷键。"; refresh() }
    private func stopCapture() { if let eventMonitor { NSEvent.removeMonitor(eventMonitor); self.eventMonitor = nil }; captureAction = nil }
    private func refresh() {
        let bindings = store.bindings
        for action in ShortcutAction.allCases { buttons[action]?.title = bindings[action]?.display ?? "未设置" }
    }
}

private extension Collection {
    subscript(safe index: Index) -> Element? { indices.contains(index) ? self[index] : nil }
}

enum ServiceInput {
    static func firstRegularFileURL(from pasteboard: NSPasteboard) -> URL? {
        let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        )?.compactMap { $0 as? URL } ?? []
        return firstRegularFileURL(from: urls)
    }

    static func firstRegularFileURL(
        from urls: [URL],
        isRegularFile: (URL) -> Bool = ServiceInput.isRegularFile
    ) -> URL? {
        urls.first { isLocalFileURL($0) && isRegularFile($0) }
    }

    static func isLocalFileURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let host = url.host ?? ""
        return host.isEmpty || host.lowercased() == "localhost"
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        // URL resource values describe the link itself. Validate its target,
        // while retaining the selected path for the preview title and exports.
        let target = url.resolvingSymlinksInPath()
        return (try? target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }
}
