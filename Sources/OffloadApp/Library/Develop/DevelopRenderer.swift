import CoreImage
import CryptoKit
import Darwin
import Foundation
import ImageIO
import OffloadCore
import OffloadEngine
import UniformTypeIdentifiers

struct DevelopSource: Sendable {
    enum Rendition: Equatable, Sendable {
        case jpeg
        case nativeRAW(decoder: String)

        var label: String {
            switch self {
            case .jpeg: "JPEG"
            case .nativeRAW: "Native RAW"
            }
        }
    }

    let asset: DevelopAsset
    let image: CGImage
    let width: Int
    let height: Int
    let rendition: Rendition
    let credit: DevelopCredit

    static func isRAW(_ url: URL) -> Bool { MediaKind.rawExts.contains(url.pathExtension.lowercased()) }

    static func supports(_ url: URL) -> Bool {
        ["jpg", "jpeg"].contains(url.pathExtension.lowercased()) || isRAW(url)
    }

    /// A pinned read-only descriptor and an immutable byte snapshot keep the
    /// decoded image and its identity tied to the same version of the source.
    static func read(_ url: URL, fullResolution: Bool = false) throws -> Self {
        if !fullResolution, let hit = cachedPreview(for: url) { return hit }
        let snapshot = try readBytes(url, retainBytes: true)
        guard let bytes = snapshot.bytes else { throw DevelopError.renderFailed }
        if isRAW(url) {
            let result = try nativeRAW(bytes, asset: snapshot.asset, fullResolution: fullResolution)
            if !fullResolution { cache(result, stamp: snapshot.stamp) }
            return result
        }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil), let type = CGImageSourceGetType(source), type as String == UTType.jpeg.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let storedWidth = properties[kCGImagePropertyPixelWidth] as? Int,
              let storedHeight = properties[kCGImagePropertyPixelHeight] as? Int,
              storedWidth > 0, storedHeight > 0 else { throw DevelopError.unsupportedSource }
        guard storedWidth <= 80_000_000 / storedHeight else { throw DevelopError.sourceTooLarge }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let width = (5...8).contains(orientation) ? storedHeight : storedWidth
        let height = (5...8).contains(orientation) ? storedWidth : storedHeight
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: fullResolution ? max(width, height) : 1920,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              !fullResolution || (image.width == width && image.height == height) else {
            throw DevelopError.renderFailed
        }
        try Task.checkCancellation()
        let result = Self(asset: snapshot.asset, image: image, width: width, height: height,
                          rendition: .jpeg, credit: DevelopCredit(properties))
        if !fullResolution { cache(result, stamp: snapshot.stamp) }
        return result
    }

    private static let rawSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let rawContext = CIContext(options: [
        .workingColorSpace: rawSpace,
        .workingFormat: CIFormat.RGBAh.rawValue,
        .cacheIntermediates: false,
    ])

    private static func nativeRAW(_ bytes: Data, asset: DevelopAsset, fullResolution: Bool) throws -> Self {
        let hint = UTType(filenameExtension: asset.source.pathExtension)?.identifier
        guard let raw = CIRAWFilter(imageData: bytes, identifierHint: hint),
              !raw.supportedDecoderVersions.isEmpty,
              raw.supportedDecoderVersions.contains(raw.decoderVersion),
              raw.nativeSize.width > 0, raw.nativeSize.height > 0 else { throw DevelopError.unsupportedRAW }
        let nativeSize = raw.nativeSize
        guard nativeSize.width * nativeSize.height <= 80_000_000 else { throw DevelopError.sourceTooLarge }
        raw.scaleFactor = fullResolution ? 1 : Float(min(1, 1920 / max(nativeSize.width, nativeSize.height)))
        raw.isDraftModeEnabled = false
        guard let output = raw.outputImage, !output.extent.isInfinite, !output.extent.isEmpty,
              let image = rawContext.createCGImage(output, from: output.extent.integral,
                                                   format: .RGBAh, colorSpace: rawSpace) else {
            throw DevelopError.unsupportedRAW
        }
        try Task.checkCancellation()
        let rotated = raw.orientation.rawValue >= 5 && raw.orientation.rawValue <= 8
        return Self(asset: asset, image: image,
                    width: fullResolution ? image.width : Int(rotated ? nativeSize.height : nativeSize.width),
                    height: fullResolution ? image.height : Int(rotated ? nativeSize.width : nativeSize.height),
                    rendition: .nativeRAW(decoder: raw.decoderVersion.rawValue),
                    credit: DevelopCredit(raw.properties as? [CFString: Any] ?? [:]))
    }

    static func check(_ asset: DevelopAsset) throws {
        let actual = try readBytes(asset.source, retainBytes: false).asset
        guard actual == asset else { throw DevelopError.sourceChanged }
    }

    private final class CachedPreview {
        let source: DevelopSource
        let stamp: stat

        init(source: DevelopSource, stamp: stat) {
            self.source = source
            self.stamp = stamp
        }
    }

    private static let displayCache: NSCache<NSString, CachedPreview> = {
        let cache = NSCache<NSString, CachedPreview>()
        cache.countLimit = 8
        cache.totalCostLimit = 96 << 20
        return cache
    }()

    private static func cachedPreview(for source: URL) -> Self? {
        guard !Task.isCancelled,
              let item = displayCache.object(forKey: source.path as NSString) else { return nil }
        var current = stat()
        guard lstat(source.path, &current) == 0, matches(item.stamp, current) else { return nil }
        return item.source
    }

    private static func cache(_ source: DevelopSource, stamp: stat) {
        displayCache.setObject(CachedPreview(source: source, stamp: stamp), forKey: source.asset.source.path as NSString,
                               cost: source.image.bytesPerRow * source.image.height)
    }

    private static func readBytes(_ url: URL, retainBytes: Bool) throws -> (asset: DevelopAsset, bytes: Data?, stamp: stat) {
        try Task.checkCancellation()
        guard supports(url) else { throw DevelopError.unsupportedSource }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var original = stat(), end = stat(), named = stat()
        guard fstat(fd, &original) == 0, original.st_mode & S_IFMT == S_IFREG else {
            throw DevelopError.unsupportedSource
        }
        guard original.st_size > 0, original.st_size <= 128 << 20 else { throw DevelopError.sourceTooLarge }
        var digest = SHA256()
        var bytes = retainBytes ? Data(capacity: Int(original.st_size)) : nil
        var count = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            count += chunk.count
            guard count <= original.st_size else { throw DevelopError.sourceChanged }
            digest.update(data: chunk)
            bytes?.append(chunk)
        }
        guard count == original.st_size, fstat(fd, &end) == 0, lstat(url.path, &named) == 0,
              matches(original, end), matches(original, named) else { throw DevelopError.sourceChanged }
        let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        return (DevelopAsset(source: url, digest: hash), bytes, original)
    }

    private static func matches(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size
        && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
        && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }
}

/// Separate serial render lanes keep a full JPEG export from blocking a slider
/// preview. Stale preview tasks check cancellation before and after rendering.
actor DevelopRenderer {
    static let preview = DevelopRenderer()
    static let export = DevelopRenderer()
    static let thumbnails = DevelopRenderer()

    private let outputSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private lazy var context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
        .workingFormat: CIFormat.RGBAh.rawValue,
        .outputColorSpace: outputSpace,
        .cacheIntermediates: false,
    ])

    func smallVersion(_ source: CGImage) throws -> CGImage {
        try Task.checkCancellation()
        let factor = min(1, 160 / Double(max(source.width, source.height)))
        let input = CIImage(cgImage: source, options: [.colorSpace: source.colorSpace ?? outputSpace])
        let reduced = input.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        guard let bitmap = context.createCGImage(reduced, from: reduced.extent.integral,
                                                  format: .RGBA8, colorSpace: outputSpace) else {
            throw DevelopError.renderFailed
        }
        return bitmap
    }

    func render(_ source: CGImage, recipe: DevelopRecipe) throws -> CGImage {
        try Task.checkCancellation()
        guard recipe.isValid else { throw DevelopError.invalidRecipe }
        var image = CIImage(cgImage: source, options: [.colorSpace: source.colorSpace ?? outputSpace])
        if recipe.temperature != 0 || recipe.tint != 0 {
            image = image.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500, y: 0),
                "inputTargetNeutral": CIVector(x: 6500 - recipe.temperature * 2400, y: -recipe.tint * 85),
            ])
        }
        if recipe.exposure != 0 {
            image = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: recipe.exposure])
        }
        if recipe.contrast != 0 || recipe.highlights != 0 || recipe.shadows != 0
            || recipe.whites != 0 || recipe.blacks != 0 {
            image = image.applyingFilter("CIToneCurve", parameters: tonePoints(recipe))
        }
        if recipe.vibrance != 0 {
            image = image.applyingFilter("CIVibrance", parameters: [kCIInputAmountKey: recipe.vibrance])
        }
        if recipe.saturation != 0 {
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1 + recipe.saturation, kCIInputContrastKey: 1, kCIInputBrightnessKey: 0,
            ])
        }
        let orientation: CGImagePropertyOrientation = [.up, .right, .down, .left][recipe.quarterTurns]
        image = image.oriented(orientation)
        let frame = cropBounds(image.extent, ratio: recipe.crop.ratio)
        guard let rendered = context.createCGImage(image, from: frame, format: .RGBA8, colorSpace: outputSpace) else {
            throw DevelopError.renderFailed
        }
        try Task.checkCancellation()
        return rendered
    }

    private func tonePoints(_ recipe: DevelopRecipe) -> [String: CIVector] {
        // Core Image supplies a smooth curve through these anchors. Keep them
        // ordered even when controls are combined at their maximum values.
        let black = max(0, recipe.blacks * 0.09)
        let white = min(1, 1 + recipe.whites * 0.10)
        let shadow = min(0.46, max(black + 0.015, 0.25 + recipe.shadows * 0.115
                                  + recipe.blacks * 0.045 - recipe.contrast * 0.09))
        let highlight = min(white - 0.015, max(0.54, 0.75 + recipe.highlights * 0.115
                                             + recipe.whites * 0.045 + recipe.contrast * 0.09))
        return [
            "inputPoint0": CIVector(x: 0, y: black),
            "inputPoint1": CIVector(x: 0.25, y: shadow),
            "inputPoint2": CIVector(x: 0.5, y: 0.5),
            "inputPoint3": CIVector(x: 0.75, y: highlight),
            "inputPoint4": CIVector(x: 1, y: white),
        ]
    }

    private func cropBounds(_ extent: CGRect, ratio: Double?) -> CGRect {
        guard let ratio else { return extent.integral }
        let width = max(1, floor(min(extent.width, extent.height * ratio)))
        let height = max(1, floor(min(extent.height, extent.width / ratio)))
        return CGRect(x: floor(extent.midX - width / 2), y: floor(extent.midY - height / 2),
                      width: width, height: height)
    }
}

/// Rebuild only recognized creator/rights fields. Camera tags, GPS, and source
/// XMP are never copied into the derivative.
struct DevelopCredit: Sendable {
    let artist: String?
    let copyright: String?
    let byline: [String]?
    let publisherCredit: String?
    let notice: String?

    init(_ properties: [CFString: Any]) {
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]
        artist = tiff[kCGImagePropertyTIFFArtist] as? String
        copyright = tiff[kCGImagePropertyTIFFCopyright] as? String
        byline = iptc[kCGImagePropertyIPTCByline] as? [String]
            ?? (iptc[kCGImagePropertyIPTCByline] as? String).map { [$0] }
        publisherCredit = iptc[kCGImagePropertyIPTCCredit] as? String
        notice = iptc[kCGImagePropertyIPTCCopyrightNotice] as? String
    }

    var properties: [CFString: Any] {
        var tiff: [CFString: Any] = [:]
        var iptc: [CFString: Any] = [:]
        tiff[kCGImagePropertyTIFFArtist] = artist ?? byline?.joined(separator: ", ")
        tiff[kCGImagePropertyTIFFCopyright] = copyright ?? notice
        iptc[kCGImagePropertyIPTCByline] = byline
        iptc[kCGImagePropertyIPTCCredit] = publisherCredit
        iptc[kCGImagePropertyIPTCCopyrightNotice] = notice
        var properties: [CFString: Any] = [:]
        tiff[kCGImagePropertyTIFFOrientation] = 1
        properties[kCGImagePropertyTIFFDictionary] = tiff
        if !iptc.isEmpty { properties[kCGImagePropertyIPTCDictionary] = iptc }
        return properties
    }
}

enum DevelopExport {
    static func write(asset: DevelopAsset, recipe: DevelopRecipe, folder: URL) async throws -> URL {
        let snapshot = try await BackgroundWork.run {
            Result { try DevelopSource.read(asset.source, fullResolution: true) }
        }.get()
        guard snapshot.asset == asset else { throw DevelopError.sourceChanged }
        let image = try await DevelopRenderer.export.render(snapshot.image, recipe: recipe)
        return try await BackgroundWork.run {
            Result {
                let bytes = try encode(image, credit: snapshot.credit)
                try DevelopSource.check(asset)
                return try publish(bytes, source: asset.source, folder: folder)
            }
        }.get()
    }

    private static func encode(_ image: CGImage, credit: DevelopCredit) throws -> Data {
        guard let data = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw DevelopError.encodeFailed }
        var properties = credit.properties
        properties[kCGImageDestinationLossyCompressionQuality] = 0.94
        properties[kCGImagePropertyOrientation] = 1
        properties[kCGImageMetadataShouldExcludeXMP] = true
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw DevelopError.encodeFailed }
        return try embedSRGBInJPEG(data as Data)
    }

    /// Image I/O can omit ICC bytes for sRGB. Keep the derivative explicitly
    /// color tagged even for readers that ignore the EXIF color-space field.
    private static func embedSRGBInJPEG(_ jpeg: Data) throws -> Data {
        if jpeg.range(of: Data("ICC_PROFILE\0".utf8)) != nil { return jpeg }
        guard let profile = CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData(),
              jpeg.count > 6, jpeg[0] == 0xff, jpeg[1] == 0xd8 else { throw DevelopError.encodeFailed }
        let bytes = profile as Data
        let size = bytes.count + 16
        guard size <= UInt16.max else { throw DevelopError.encodeFailed }
        var marker = Data([0xff, 0xe2, UInt8(size >> 8), UInt8(size & 0xff)])
        marker.append(contentsOf: "ICC_PROFILE\0".utf8)
        marker.append(contentsOf: [1, 1])
        marker.append(bytes)
        let position = jpeg[2] == 0xff && jpeg[3] == 0xe0
            ? 4 + (Int(jpeg[4]) << 8) + Int(jpeg[5]) : 2
        guard position <= jpeg.count else { throw DevelopError.encodeFailed }
        var tagged = jpeg
        tagged.insert(contentsOf: marker, at: position)
        return tagged
    }

    private static func publish(_ bytes: Data, source: URL, folder: URL) throws -> URL {
        try Task.checkCancellation()
        let folder = folder.resolvingSymlinksInPath().standardizedFileURL
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw posixError() }
        defer { close(directory) }
        var expected = stat()
        guard fstat(directory, &expected) == 0 else { throw posixError() }

        let staging = ".sd-offload-export-" + UUID().uuidString
        let fd = openat(directory, staging, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw posixError() }
        defer { unlinkat(directory, staging, 0); close(fd) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        try Task.checkCancellation()

        var current = stat()
        guard lstat(folder.path, &current) == 0, current.st_dev == expected.st_dev,
              current.st_ino == expected.st_ino else { throw DevelopError.destinationChanged }
        var base = source.deletingPathExtension().lastPathComponent
        while base.utf8.count > 220 { base.removeLast() }
        for number in 1...10_000 {
            let suffix = number == 1 ? "" : " \(number)"
            let name = base + " - Edited" + suffix + ".jpg"
            let target = folder.appendingPathComponent(name)
            guard target.resolvingSymlinksInPath() != source.resolvingSymlinksInPath() else { continue }
            if renameatx_np(directory, staging, directory, name, UInt32(RENAME_EXCL)) == 0 { return target }
            if errno == EEXIST { continue }
            if errno == ENOTSUP || errno == EINVAL {
                if linkat(directory, staging, directory, name, 0) == 0 { return target }
                if errno == EEXIST { continue }
                if errno == ENOTSUP || errno == EPERM { throw DevelopError.publicationUnsupported }
            }
            throw posixError()
        }
        throw POSIXError(.EEXIST)
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
