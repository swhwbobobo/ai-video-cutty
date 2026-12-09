import Foundation
import XCTest

/// A single pipe is drained while the child runs. When a test inspects stdout
/// as protocol data, forward diagnostics to the test runner instead.
@discardableResult
func runTestCommand(_ executable: URL, _ arguments: [String], stdoutOnly: Bool = false) throws -> String {
    String(decoding: try testCommandData(executable, arguments, stdoutOnly: stdoutOnly), as: UTF8.self)
}

func testCommandData(_ executable: URL, _ arguments: [String], stdoutOnly: Bool = true) throws -> Data {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    let output = Pipe()
    process.standardOutput = output
    if stdoutOnly {
        process.standardError = FileHandle.standardError
    } else {
        process.standardError = output
    }
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        let text = String(decoding: data, as: UTF8.self)
        throw NSError(domain: executable.lastPathComponent, code: Int(process.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: "\(executable.lastPathComponent) exited \(process.terminationStatus)\n\(text)"])
    }
    return data
}

extension XCTestCase {
    func testDirectory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testDefaults() throws -> UserDefaults {
        let suite = "cutty-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return defaults
    }
}
