import AppKit
import ImageIO
import UniformTypeIdentifiers

enum ImageNewSaveDestinationDecision: Equatable {
    case allowed
    case wouldOverwriteSource
    case destinationAlreadyExists
}

enum ImageSavePlan {
    static func suggestedSiblingURL(for sourceURL: URL, tag: String? = nil, extension outputExtension: String? = nil, fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        let source = sourceURL.standardizedFileURL
        let directory = source.deletingLastPathComponent()
        let baseName = source.deletingPathExtension().lastPathComponent + (tag.map { "-\($0)" } ?? "")
        let fileExtension = outputExtension ?? source.pathExtension
        var suffix = 1

        while true {
            var candidate = directory.appendingPathComponent("\(baseName)-\(suffix)", isDirectory: false)
            if !fileExtension.isEmpty { candidate.appendPathExtension(fileExtension) }
            if candidate.standardizedFileURL != source && !fileExists(candidate) { return candidate }
            suffix += 1
        }
    }

    static func write(source: URL, to destination: URL, replacingSource: Bool = false, encode: (URL) throws -> Void) throws {
        if replacingSource {
            guard source.standardizedFileURL == destination else { throw ImageSaveError.newSaveWouldOverwriteSource }
        } else {
            switch newSaveDecision(sourceURL: source, destinationURL: destination) {
            case .wouldOverwriteSource: throw ImageSaveError.newSaveWouldOverwriteSource
            case .destinationAlreadyExists: throw ImageSaveError.newSaveDestinationExists
            case .allowed: break
            }
        }
        let files = FileManager.default
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".MediaPreview-\(UUID().uuidString).tmp")
        defer { try? files.removeItem(at: temporary) }
        try encode(temporary)
        if replacingSource {
            _ = try files.replaceItemAt(destination, withItemAt: temporary)
        } else {
            // moveItem also rejects destinations that appeared while encoding.
            try files.moveItem(at: temporary, to: destination)
        }
    }

    static func newSaveDecision(sourceURL: URL, destinationURL: URL, fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> ImageNewSaveDestinationDecision {
        let source = sourceURL.standardizedFileURL
        let destination = destinationURL.standardizedFileURL
        if destination == source { return .wouldOverwriteSource }
        return fileExists(destination) ? .destinationAlreadyExists : .allowed
    }
}

/// The image workflow uses the same display-space crop convention as video:
/// rotate/mirror first, then interpret the crop on that transformed canvas.
struct ImageExportPlan: Equatable {
    let displayTransform: VideoDisplayTransform
    let crop: VideoCropSelection?

    func canvasSize(for sourceSize: CGSize) -> CGSize {
        displayTransform.outputSize(for: sourceSize)
    }

    func cropRect(for sourceSize: CGSize) -> CGRect? {
        let canvasSize = canvasSize(for: sourceSize)
        guard canvasSize.width > 0, canvasSize.height > 0 else { return nil }
        let bounds = CGRect(origin: .zero, size: canvasSize)
        guard let crop else { return bounds }
        let rect = crop.sourceRect.integral
        guard rect.width > 0, rect.height > 0, bounds.contains(rect) else { return nil }
        return rect
    }
}

enum ImageSaveError: LocalizedError {
    case sourceUnavailable
    case unsupportedFormat(String)
    case invalidCrop
    case newSaveWouldOverwriteSource
    case newSaveDestinationExists
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .sourceUnavailable:
            return "无法读取原始图片，未写入任何文件。"
        case .unsupportedFormat(let type):
            return "此图片格式（\(type)）无法由 macOS 原生编码保存；原图未修改。"
        case .invalidCrop:
            return "裁切范围无效，未写入任何文件。"
        case .newSaveWouldOverwriteSource:
            return "另存为新文件不能覆盖原图；请使用“覆盖保存”确认替换原图。"
        case .newSaveDestinationExists:
            return "另存为目标已存在；请使用新的文件名，原图和现有文件均未修改。"
        case .writeFailed(let message):
            return "图片保存失败，原图未修改。\n\(message)"
        }
    }
}

enum ImageRasterExporter {
    static func renderedImage(source: CGImage, plan: ImageExportPlan) throws -> CGImage {
        let sourceSize = CGSize(width: source.width, height: source.height)
        guard let cropRect = plan.cropRect(for: sourceSize) else { throw ImageSaveError.invalidCrop }
        let sourceImage = NSImage(cgImage: source, size: sourceSize)
        let transformed = plan.displayTransform.transformedPreviewImage(sourceImage)
        guard let transformedImage = transformed.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let cropped = transformedImage.cropping(to: cropRect) else {
            throw ImageSaveError.invalidCrop
        }
        return cropped
    }

    static func write(_ image: CGImage, typeIdentifier: CFString, properties: [CFString: Any]?, to destination: URL) throws {
        let writableTypes = CGImageDestinationCopyTypeIdentifiers() as? [CFString] ?? []
        guard writableTypes.contains(where: { CFEqual($0, typeIdentifier) }) else {
            throw ImageSaveError.unsupportedFormat(typeIdentifier as String)
        }
        guard let imageDestination = CGImageDestinationCreateWithURL(destination as CFURL, typeIdentifier, 1, nil) else {
            throw ImageSaveError.writeFailed("无法创建目标文件。")
        }
        var outputProperties = properties ?? [:]
        // The pixels above are already baked to the displayed orientation.
        outputProperties[kCGImagePropertyOrientation] = 1
        CGImageDestinationAddImage(imageDestination, image, outputProperties as CFDictionary)
        guard CGImageDestinationFinalize(imageDestination) else {
            throw ImageSaveError.writeFailed("macOS 未能完成图片编码。")
        }
    }
}

enum ImageJPEGSaveKind: Equatable {
    case conversion
    case compression

    var filenameTag: String {
        switch self {
        case .conversion: return "JPG"
        case .compression: return "压缩"
        }
    }
}


enum ImageJPEGExportError: LocalizedError {
    case sourceUnavailable
    case invalidCompressionCap
    case impossibleCompressionCap
    case unsupportedJPEG
    case encodingFailed
    case invalidDestinationExtension
    case newSaveWouldOverwriteSource
    case newSaveDestinationExists
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .sourceUnavailable:
            return "无法读取原始图片，未写入任何文件。"
        case .invalidCompressionCap:
            return "请输入正的 MB 上限（1 MB = 1,000,000 bytes）；未写入任何文件。"
        case .impossibleCompressionCap:
            return "该大小上限即使在最小 JPEG 质量和最小尺寸下也无法满足；原图和目标文件均未修改。"
        case .unsupportedJPEG:
            return "此 macOS 环境不能编码 JPEG；未写入任何文件。"
        case .encodingFailed:
            return "JPEG 编码失败；未写入任何文件。"
        case .invalidDestinationExtension:
            return "请使用 .jpg 或 .jpeg 文件名；原图和现有文件均未修改。"
        case .newSaveWouldOverwriteSource:
            return "转换和压缩只能创建新 JPEG，不能覆盖原图。"
        case .newSaveDestinationExists:
            return "目标文件已存在；转换和压缩不会覆盖它。"
        case .writeFailed(let message):
            return "JPEG 保存失败，原图未修改。\n\(message)"
        }
    }
}

enum ImageJPEGSavePlan {
    static func suggestedSiblingURL(
        for sourceURL: URL,
        kind: ImageJPEGSaveKind,
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> URL {
        ImageSavePlan.suggestedSiblingURL(for: sourceURL, tag: kind.filenameTag, extension: "jpg", fileExists: fileExists)
    }
}

enum ImageJPEGExporter {
    static let conversionQuality: CGFloat = 0.95
    private static let minimumCompressionQuality: CGFloat = 0.0
    private static let maximumCompressionQuality: CGFloat = 1.0
    private static let qualityUnitsPerOne = 1_000
    private static let downscaleFactor: CGFloat = 0.85

    static func conversionData(from image: CGImage) throws -> Data {
        try jpegData(from: image, quality: conversionQuality)
    }

    /// Finds the highest tested JPEG quality that satisfies the exclusive cap
    /// at the current resolution. If the probes find no fit, shrink and retry.
    static func compressedData(from image: CGImage, target: ImageJPEGCompressionTarget) throws -> Data {
        var candidate = image
        while true {
            if let data = try highestQualityData(from: candidate, below: target.safeCapBytes) {
                return data
            }
            guard let smaller = try downscaledImage(from: candidate) else {
                throw ImageJPEGExportError.impossibleCompressionCap
            }
            candidate = smaller
        }
    }

    static func jpegData(from image: CGImage, quality: CGFloat) throws -> Data {
        let writableTypes = CGImageDestinationCopyTypeIdentifiers() as? [CFString] ?? []
        guard writableTypes.contains(where: { CFEqual($0, UTType.jpeg.identifier as CFString) }) else {
            throw ImageJPEGExportError.unsupportedJPEG
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ImageJPEGExportError.encodingFailed
        }
        // Do not pass source properties: compressed output intentionally has no
        // metadata, including EXIF orientation. Its pixels are already baked.
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: min(max(quality, 0), 1)] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { throw ImageJPEGExportError.encodingFailed }
        return data as Data
    }

    private static func highestQualityData(from image: CGImage, below safeCap: Int) throws -> Data? {
        guard safeCap > 0 else { return nil }
        let maximumData = try jpegData(from: image, quality: maximumCompressionQuality)
        if maximumData.count < safeCap { return maximumData }

        let minimumData = try jpegData(from: image, quality: minimumCompressionQuality)
        guard minimumData.count < safeCap else { return nil }

        var lowerQuality = Int(minimumCompressionQuality * CGFloat(qualityUnitsPerOne))
        var upperQuality = Int(maximumCompressionQuality * CGFloat(qualityUnitsPerOne))
        var bestData = minimumData
        // ImageIO byte counts can dip as quality rises. Bisection keeps a
        // verified fit with logarithmically many encodes, not a global maximum.
        while lowerQuality + 1 < upperQuality {
            let quality = (lowerQuality + upperQuality) / 2
            let data = try jpegData(from: image, quality: CGFloat(quality) / CGFloat(qualityUnitsPerOne))
            if data.count < safeCap {
                lowerQuality = quality
                bestData = data
            } else {
                upperQuality = quality
            }
        }
        return bestData
    }

    private static func downscaledImage(from image: CGImage) throws -> CGImage? {
        let currentSize = CGSize(width: image.width, height: image.height)
        guard currentSize.width > 1 || currentSize.height > 1 else { return nil }
        var width = image.width > 1 ? max(1, Int((CGFloat(image.width) * downscaleFactor).rounded(.down))) : 1
        var height = image.height > 1 ? max(1, Int((CGFloat(image.height) * downscaleFactor).rounded(.down))) : 1
        if width == image.width, height == image.height {
            if width >= height { width = max(1, width - 1) }
            else { height = max(1, height - 1) }
        }
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { throw ImageJPEGExportError.encodingFailed }
        context.interpolationQuality = .high
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { throw ImageJPEGExportError.encodingFailed }
        return scaled
    }
}

enum VideoFrameScreenshotError: LocalizedError {
    case frameUnavailable
    case invalidEncodedJPEG
    case cancelled
    case directoryUnavailable
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .frameUnavailable:
            return "无法读取当前视频帧，未写入任何文件。"
        case .invalidEncodedJPEG:
            return "截图 JPEG 校验失败，未写入任何文件。"
        case .cancelled:
            return "截图已取消，未写入任何文件。"
        case .directoryUnavailable:
            return "无法写入截图保存文件夹，请选择可写入的文件夹。"
        case .writeFailed(let message):
            return "截图保存失败，原视频和现有文件均未修改。\n\(message)"
        }
    }
}

/// The video screenshot uses a direct AVFoundation frame, never the player
/// view. The track's preferred transform is applied by the generator first;
/// this helper then bakes only the user's rotate/mirror display state.
enum VideoFrameScreenshotExporter {
    static func jpegData(from frame: CGImage, displayTransform: VideoDisplayTransform) throws -> Data {
        let rendered = try ImageRasterExporter.renderedImage(
            source: frame,
            plan: ImageExportPlan(displayTransform: displayTransform, crop: nil)
        )
        let data = try ImageJPEGExporter.conversionData(from: rendered)
        try validateJPEG(data, expectedWidth: rendered.width, expectedHeight: rendered.height)
        return data
    }

    static func validateJPEG(_ data: Data, expectedWidth: Int, expectedHeight: Int) throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              (CGImageSourceGetType(source) as String?) == UTType.jpeg.identifier,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == expectedWidth,
              image.height == expectedHeight else {
            throw VideoFrameScreenshotError.invalidEncodedJPEG
        }
    }
}

/// The final rename is serialized with teardown invalidation. Encoding and the
/// temporary write remain off-main, while a closed preview cannot commit a
/// stale callback's file.
final class VideoFrameScreenshotCommitToken: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    func invalidate() {
        lock.lock()
        active = false
        lock.unlock()
    }

    func performIfActive<T>(_ operation: () throws -> T) rethrows -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard active else { return nil }
        return try operation()
    }
}

enum VideoFrameScreenshotSavePlan {
    static func candidateURL(for sourceURL: URL, number: Int, in directory: URL? = nil) -> URL {
        let source = sourceURL.standardizedFileURL
        let filename = "\(source.deletingPathExtension().lastPathComponent)-截图-\(String(format: "%03d", number)).jpg"
        let destinationDirectory = directory ?? source.deletingLastPathComponent()
        return destinationDirectory.appendingPathComponent(filename, isDirectory: false)
    }

    /// Writes to a same-directory temporary file and uses a non-replacing move
    /// for the final name. If another process occupies a candidate after the
    /// initial check, it advances to the next suffix instead of overwriting it.
    static func commitJPEGData(
        _ data: Data,
        beside sourceURL: URL,
        in directory: URL? = nil,
        fileManager: FileManager = .default,
        authorizeFinalMove: ((() throws -> URL) throws -> URL?)? = nil
    ) throws -> URL {
        let source = sourceURL.standardizedFileURL
        var number = 1

        while true {
            let candidate = candidateURL(for: source, number: number, in: directory).standardizedFileURL
            guard candidate != source else {
                throw VideoFrameScreenshotError.writeFailed("截图目标不能覆盖原视频。")
            }
            guard !fileManager.fileExists(atPath: candidate.path) else {
                number += 1
                continue
            }

            let temporaryURL = candidate.deletingLastPathComponent().appendingPathComponent(".MediaPreview-Screenshot-\(UUID().uuidString).jpg", isDirectory: false)
            do {
                try data.write(to: temporaryURL, options: .atomic)
                let move: () throws -> URL = {
                    try fileManager.moveItem(at: temporaryURL, to: candidate)
                    return candidate
                }
                let committed: URL?
                if let authorizeFinalMove {
                    committed = try authorizeFinalMove(move)
                } else {
                    committed = try move()
                }
                guard let committed else {
                    try? fileManager.removeItem(at: temporaryURL)
                    throw VideoFrameScreenshotError.cancelled
                }
                return committed
            } catch let error as VideoFrameScreenshotError {
                try? fileManager.removeItem(at: temporaryURL)
                throw error
            } catch {
                try? fileManager.removeItem(at: temporaryURL)
                let failure = error as NSError
                if (failure.domain == NSCocoaErrorDomain &&
                    [NSFileWriteNoPermissionError, NSFileWriteVolumeReadOnlyError].contains(failure.code)) ||
                    (failure.domain == NSPOSIXErrorDomain &&
                     [Int(EACCES), Int(EPERM), Int(EROFS)].contains(failure.code)) {
                    throw VideoFrameScreenshotError.directoryUnavailable
                }
                if fileManager.fileExists(atPath: candidate.path) {
                    number += 1
                    continue
                }
                throw VideoFrameScreenshotError.writeFailed(error.localizedDescription)
            }
        }
    }
}

struct VideoFrameScreenshotCaptureGate: Equatable {
    private(set) var isPending = false

    mutating func begin() -> Bool {
        guard !isPending else { return false }
        isPending = true
        return true
    }

    mutating func finish() { isPending = false }
}


@MainActor
final class ImageCompressionSavePanelAccessory: NSObject, NSTextFieldDelegate {
    let view = NSStackView()
    let capField = NSTextField(string: "1")
    private let targetLabel = NSTextField(wrappingLabelWithString: "")

    override init() {
        super.init()
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 6
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.addArrangedSubview(NSTextField(labelWithString: "大小上限（MB）："))
        capField.alignment = .right
        capField.placeholderString = "例如 1.0"
        capField.widthAnchor.constraint(equalToConstant: 110).isActive = true
        capField.delegate = self
        row.addArrangedSubview(capField)
        row.addArrangedSubview(NSTextField(labelWithString: "MB"))
        targetLabel.maximumNumberOfLines = 3
        targetLabel.preferredMaxLayoutWidth = 340
        targetLabel.textColor = .secondaryLabelColor
        view.addArrangedSubview(row)
        view.addArrangedSubview(targetLabel)
        refreshTargetDescription()
    }

    var target: ImageJPEGCompressionTarget? {
        capField.stringValue.parsedDecimalDouble.flatMap(ImageJPEGCompressionTarget.init(decimalMegabytes:))
    }

    func controlTextDidChange(_ obj: Notification) {
        refreshTargetDescription()
    }

    private func refreshTargetDescription() {
        targetLabel.stringValue = target?.exactTargetDescription ?? "请输入正的 MB 上限；导出前会重新校验实际 JPEG 字节数。"
    }
}
