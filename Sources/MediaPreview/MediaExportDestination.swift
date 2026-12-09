import Foundation
import Darwin

/// Encoders always write a new private sibling. NSSavePanel's accepted result
/// authorizes replacement, but the old export stays untouched until success.
final class MediaExportDestination {
    let destinationURL: URL
    let encodingURL: URL
    private let sourceURL: URL
    private let temporaryDirectory: URL
    private let originalDestination: FileState?
    private var isFinished = false

    private struct FileState: Equatable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        var isRegularFile: Bool { mode & mode_t(S_IFMT) == mode_t(S_IFREG) }
        func isSameFile(as other: FileState?) -> Bool {
            guard let other else { return false }
            return device == other.device && inode == other.inode
        }
    }

    init(sourceURL: URL, destinationURL: URL, replacementConfirmed: Bool = false) throws {
        self.sourceURL = sourceURL.standardizedFileURL.resolvingSymlinksInPath()
        // Resolve the parent, not the final component: a symlink destination
        // must never redirect replacement to an unrelated file or the source.
        let target = destinationURL.standardizedFileURL
        self.destinationURL = target.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(target.lastPathComponent)
        let existing = try Self.state(at: self.destinationURL)
        guard self.destinationURL.resolvingSymlinksInPath() != self.sourceURL,
              existing?.isSameFile(as: try Self.state(at: self.sourceURL)) != true else {
            throw ABTrimExportError.wouldOverwriteSource
        }
        if let existing {
            guard existing.isRegularFile else {
                throw ABTrimExportError.ffmpegFailed("目标不是普通文件，不能覆盖。")
            }
            guard replacementConfirmed else { throw ABTrimExportError.destinationAlreadyExists }
        }
        originalDestination = existing
        temporaryDirectory = self.destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".cutty-export-\(UUID().uuidString)", isDirectory: true)
        encodingURL = temporaryDirectory.appendingPathComponent(self.destinationURL.lastPathComponent)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
    }

    /// Called only after the encoder/size/smart-trim checks have succeeded.
    /// Failed and cancelled attempts discard only their own private output.
    func finish(_ result: Result<Void, ABTrimExportError>, cancelled: Bool = false) -> Result<Void, ABTrimExportError> {
        guard !isFinished else { return .failure(.ffmpegFailed("导出保存已结束。")) }
        defer { discard() }
        guard !cancelled else { return .failure(.ffmpegFailed("已取消导出。")) }
        if case .failure = result { return result }
        do {
            guard let output = try Self.state(at: encodingURL), output.isRegularFile, output.size > 0 else {
                throw ABTrimExportError.ffmpegFailed("未生成有效的导出文件；原有目标文件未修改。")
            }
            let current = try Self.state(at: destinationURL)
            guard current == originalDestination else {
                throw ABTrimExportError.ffmpegFailed("导出期间目标文件发生变化，未覆盖；请重新选择保存位置。")
            }
            guard destinationURL.resolvingSymlinksInPath() != sourceURL,
                  current?.isSameFile(as: try Self.state(at: sourceURL)) != true else {
                throw ABTrimExportError.wouldOverwriteSource
            }
            // Same-volume rename publishes the completed file atomically.
            // New names remain no-replace even if a file appears at this point.
            let flags = originalDestination == nil ? UInt32(RENAME_EXCL) : 0
            let status = encodingURL.withUnsafeFileSystemRepresentation { source in
                destinationURL.withUnsafeFileSystemRepresentation { destination in
                    renamex_np(source!, destination!, flags)
                }
            }
            guard status == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            return .success(())
        } catch let error as ABTrimExportError {
            return .failure(error)
        } catch {
            return .failure(.ffmpegFailed("无法保存导出文件；原有目标文件未修改：\(error.localizedDescription)"))
        }
    }

    func discard() {
        guard !isFinished else { return }
        isFinished = true
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    deinit { discard() }

    private static func state(at url: URL) throws -> FileState? {
        var info = stat()
        let status = url.withUnsafeFileSystemRepresentation { lstat($0!, &info) }
        if status != 0 {
            if errno == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return FileState(device: info.st_dev, inode: info.st_ino, mode: info.st_mode, size: info.st_size,
                         modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                         changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec)
    }
}
