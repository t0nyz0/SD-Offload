import AppKit
import CoreImage
import CryptoKit
import ImageIO
import OffloadCore
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import OffloadApp

final class DevelopTests: XCTestCase {
    private func temp() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sd-offload-develop-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func writeJPEG(_ image: CGImage, path: URL, addMetadata: Bool = false) throws {
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(path as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 1.0]
        if addMetadata {
            properties[kCGImagePropertyOrientation] = 6
            properties[kCGImagePropertyTIFFDictionary] = [
                kCGImagePropertyTIFFOrientation: 6,
                kCGImagePropertyTIFFArtist: "Fixture Artist",
                kCGImagePropertyTIFFCopyright: "Fixture Copyright",
                kCGImagePropertyTIFFModel: "Private camera model",
            ]
            properties[kCGImagePropertyIPTCDictionary] = [
                kCGImagePropertyIPTCByline: ["Fixture Creator"],
                kCGImagePropertyIPTCCredit: "Fixture Credit",
                kCGImagePropertyIPTCCopyrightNotice: "Fixture Rights",
                kCGImagePropertyIPTCCity: "Private city",
            ]
            properties[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: 12.3, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 45.6, kCGImagePropertyGPSLongitudeRef: "E",
            ]
            properties[kCGImagePropertyExifDictionary] = [
                kCGImagePropertyExifMakerNote: Data("private-note-fixture".utf8),
                kCGImagePropertyExifBodySerialNumber: "SERIAL-PRIVATE-TEST",
            ]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        if addMetadata {
            let jpeg = try Data(contentsOf: path)
            let xmp = Data("http://ns.adobe.com/xap/1.0/\0<x:xmpmeta xmlns:x='adobe:ns:meta/'>private-xmp-fixture</x:xmpmeta>".utf8)
            let length = xmp.count + 2
            var tagged = Data([0xff, 0xd8, 0xff, 0xe1, UInt8(length >> 8), UInt8(length & 0xff)])
            tagged.append(xmp)
            tagged.append(jpeg.dropFirst(2))
            try tagged.write(to: path)
        }
    }

    private func patches(width: Int = 300, height: Int = 180,
                         space: CGColorSpace? = nil) throws -> CGImage {
        let colorSpace = try XCTUnwrap(space ?? CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        let colors: [(CGFloat, CGFloat, CGFloat)] = [
            (0.18, 0.18, 0.18), (0.50, 0.50, 0.50), (0.88, 0.88, 0.88),
            (0.72, 0.42, 0.31), (0.22, 0.52, 0.64), (0.92, 0.38, 0.35),
        ]
        for i in colors.indices {
            let rgb = colors[i]
            context.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
            context.fill(CGRect(x: i % 3 * width / 3, y: i / 3 * height / 2, width: width / 3, height: height / 2))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func sample(_ image: CGImage, column: Int, row: Int) throws -> [Int] {
        let rect = CGRect(x: (column * 2 + 1) * image.width / 6, y: (row * 2 + 1) * image.height / 4,
                          width: 1, height: 1)
        let pixel = try XCTUnwrap(image.cropping(to: rect))
        let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: cs, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Array(UnsafeBufferPointer(start: try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self), count: 3)).map(Int.init)
    }

    func testToneAndColorControlsAffectTheIntendedPixels() async throws {
        let input = try patches()
        var neutral = DevelopRecipe()
        let baseline = try await DevelopRenderer.preview.render(input, recipe: neutral)
        let dark = try sample(baseline, column: 0, row: 1)[0]
        let middle = try sample(baseline, column: 1, row: 1)[0]
        let bright = try sample(baseline, column: 2, row: 1)[0]
        XCTAssertLessThan(dark, middle)
        XCTAssertLessThan(middle, bright)
        neutral.exposure = 1
        let exposure = try await DevelopRenderer.preview.render(input, recipe: neutral)
        XCTAssertGreaterThan(try sample(exposure, column: 1, row: 1)[0], middle + 12)
        neutral = DevelopRecipe()
        neutral.contrast = 0.75
        let contrast = try await DevelopRenderer.preview.render(input, recipe: neutral)
        XCTAssertLessThan(try sample(contrast, column: 0, row: 1)[0], dark)
        XCTAssertGreaterThan(try sample(contrast, column: 2, row: 1)[0], bright)
        neutral = DevelopRecipe()
        neutral.shadows = 0.8
        let shadows = try await DevelopRenderer.preview.render(input, recipe: neutral)
        let shadowShift = try sample(shadows, column: 0, row: 1)[0] - dark
        XCTAssertGreaterThan(shadowShift, 2)
        XCTAssertGreaterThan(shadowShift, try abs(sample(shadows, column: 2, row: 1)[0] - bright))
        neutral = DevelopRecipe()
        neutral.highlights = -0.8
        let highlights = try await DevelopRenderer.preview.render(input, recipe: neutral)
        let highlightShift = try bright - sample(highlights, column: 2, row: 1)[0]
        XCTAssertGreaterThan(highlightShift, 2)
        XCTAssertGreaterThan(highlightShift, try abs(sample(highlights, column: 0, row: 1)[0] - dark))
        neutral = DevelopRecipe()
        neutral.blacks = 1
        neutral.whites = -1
        let endpoints = try await DevelopRenderer.preview.render(input, recipe: neutral)
        XCTAssertGreaterThan(try sample(endpoints, column: 0, row: 1)[0], dark + 2)
        XCTAssertLessThan(try sample(endpoints, column: 2, row: 1)[0], bright - 2)
        neutral = DevelopRecipe()
        neutral.saturation = -1
        let gray = try await DevelopRenderer.preview.render(input, recipe: neutral)
        let graySample = try sample(gray, column: 0, row: 0)
        XCTAssertLessThanOrEqual(try XCTUnwrap(graySample.max()) - XCTUnwrap(graySample.min()), 2)
        neutral = DevelopRecipe()
        neutral.vibrance = 0.75
        let vibrance = try await DevelopRenderer.preview.render(input, recipe: neutral)
        XCTAssertNotEqual(try sample(vibrance, column: 1, row: 0), try sample(baseline, column: 1, row: 0))
        neutral = DevelopRecipe()
        neutral.temperature = 0.7
        let warmer = try await DevelopRenderer.preview.render(input, recipe: neutral)
        let warm = try sample(warmer, column: 1, row: 1)
        XCTAssertGreaterThan(warm[0], warm[2] + 5)
        neutral = DevelopRecipe()
        neutral.tint = 0.7
        let tint = try await DevelopRenderer.preview.render(input, recipe: neutral)
        let tinted = try sample(tint, column: 1, row: 1)
        XCTAssertGreaterThan((tinted[0] + tinted[2]) / 2, tinted[1] + 2)
    }

    func testIndependentReopenUndoResetAndReplacement() async throws {
        let root = try temp()
        let original = root.appendingPathComponent("clock.jpg")
        try writeJPEG(patches(), path: original)
        let jpeg = try Data(contentsOf: original)
        var originalBytes = Data([0xff, 0xd8, 0xff, 0xef, 0, 4, 0x41, 0x42])
        originalBytes.append(jpeg.dropFirst(2))
        try originalBytes.write(to: original)
        let source = try DevelopSource.read(original)
        let storeRoot = root.appendingPathComponent("recipes")
        let store = DevelopStore(root: storeRoot)
        var one = DevelopRecipe()
        one.exposure = 1
        let first = try await store.save(one, asset: source.asset, expecting: nil)
        var two = one
        two.shadows = 0.5
        let second = try await store.save(two, asset: source.asset, expecting: first.current?.id)
        let reopened = DevelopStore(root: storeRoot)
        let persisted = try await reopened.load(source.asset)
        XCTAssertEqual(persisted?.current?.recipe, two)
        XCTAssertEqual(persisted?.versions.last?.recipe, one)
        // A reset or history selection in the draft leaves the last save in place.
        var draft = DevelopRecipe()
        XCTAssertNotEqual(draft, persisted?.current?.recipe)
        let afterCancel = try await reopened.load(source.asset)
        XCTAssertEqual(afterCancel?.current?.id, second.current?.id)
        draft = try XCTUnwrap(persisted?.versions.last?.recipe)
        let restored = try await reopened.save(draft, asset: source.asset, expecting: second.current?.id)
        XCTAssertEqual(restored.current?.recipe, one)
        let reset = try await reopened.save(DevelopRecipe(), asset: source.asset, expecting: restored.current?.id)
        XCTAssertEqual(reset.current?.recipe, DevelopRecipe())
        do {
            _ = try await store.save(two, asset: source.asset, expecting: second.current?.id)
            XCTFail("An old edit overwrote the reset")
        } catch DevelopError.conflictingSave {}
        XCTAssertEqual(try Data(contentsOf: original), originalBytes)

        let copy = root.appendingPathComponent("another.jpg")
        try originalBytes.write(to: copy)
        let copied = try DevelopSource.read(copy)
        XCTAssertEqual(copied.asset.digest, source.asset.digest)
        let other = try await reopened.load(copied.asset)
        XCTAssertNil(other)
        // Change only the app marker. The replacement is still a valid JPEG with
        // the exact same dimensions, byte length and restored modification time.
        let metadata = try original.resourceValues(forKeys: [.contentModificationDateKey])
        var changed = originalBytes
        changed[6] ^= 1
        try changed.write(to: original)
        if let date = metadata.contentModificationDate {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: original.path)
        }
        let replacement = try DevelopSource.read(original)
        XCTAssertNotEqual(replacement.asset.digest, source.asset.digest)
        let inherited = try await reopened.load(replacement.asset)
        XCTAssertNil(inherited)
        XCTAssertThrowsError(try DevelopSource.check(source.asset))
    }

    func testCropRotateExportPreservesOriginalAndOnlyAllowedMetadata() async throws {
        let root = try temp()
        let sourceURL = root.appendingPathComponent("clock.jpg")
        try writeJPEG(patches(width: 360, height: 240), path: sourceURL, addMetadata: true)
        let sourceBytes = try Data(contentsOf: sourceURL)
        let metadata = try XCTUnwrap(CGImageSourceCreateWithURL(sourceURL as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(metadata, 0, nil) as? [CFString: Any])
        XCTAssertNotNil(props[kCGImagePropertyGPSDictionary])
        XCTAssertNotNil(sourceBytes.range(of: Data("private-xmp-fixture".utf8)))
        let source = try DevelopSource.read(sourceURL)
        XCTAssertEqual(source.image.width, 240)
        XCTAssertEqual(source.image.height, 360)
        let protected = root.appendingPathComponent("clock - Edited.jpg")
        try Data("existing sibling".utf8).write(to: protected)
        let invalidTarget = root.appendingPathComponent("clock - Edited 2.jpg")
        try FileManager.default.createSymbolicLink(at: invalidTarget, withDestinationURL: sourceURL)
        var recipe = DevelopRecipe()
        recipe.exposure = 0.7
        recipe.rotate(by: 1)
        recipe.crop = .square
        let persistedRecipe = recipe
        async let exportA = DevelopExport.write(asset: source.asset, recipe: persistedRecipe, folder: root)
        async let exportB = DevelopExport.write(asset: source.asset, recipe: persistedRecipe, folder: root)
        let files = try await [exportA, exportB]
        XCTAssertEqual(Set(files.map(\.lastPathComponent)), ["clock - Edited 3.jpg", "clock - Edited 4.jpg"])
        for file in files {
            let data = try Data(contentsOf: file)
            let imageSource = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let info = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any])
            XCTAssertEqual(info[kCGImagePropertyPixelWidth] as? Int, 240)
            XCTAssertEqual(info[kCGImagePropertyPixelHeight] as? Int, 240)
            XCTAssertEqual(info[kCGImagePropertyOrientation] as? Int ?? 1, 1)
            XCTAssertNil(info[kCGImagePropertyGPSDictionary])
            XCTAssertNil(info[kCGImagePropertyMakerAppleDictionary])
            let exif = info[kCGImagePropertyExifDictionary] as? [CFString: Any]
            XCTAssertNil(exif?[kCGImagePropertyExifMakerNote])
            XCTAssertNil(exif?[kCGImagePropertyExifBodySerialNumber])
            let tiff = try XCTUnwrap(info[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
            XCTAssertEqual(tiff[kCGImagePropertyTIFFArtist] as? String, "Fixture Artist")
            XCTAssertEqual(tiff[kCGImagePropertyTIFFCopyright] as? String, "Fixture Copyright")
            let iptc = info[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
            XCTAssertEqual(iptc?[kCGImagePropertyIPTCByline] as? [String], ["Fixture Artist"])
            XCTAssertEqual(iptc?[kCGImagePropertyIPTCCredit] as? String, "Fixture Credit")
            XCTAssertEqual(iptc?[kCGImagePropertyIPTCCopyrightNotice] as? String, "Fixture Copyright")
            XCTAssertNil(iptc?[kCGImagePropertyIPTCCity])
            XCTAssertNil(tiff[kCGImagePropertyTIFFModel])
            XCTAssertNil(data.range(of: Data("http://ns.adobe.com/xap/1.0/".utf8)))
            XCTAssertNil(data.range(of: Data("http://ns.adobe.com/xmp/extension/".utf8)))
            XCTAssertNotNil(data.range(of: Data("ICC_PROFILE".utf8)))
            let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
            XCTAssertEqual(decoded.colorSpace?.name, CGColorSpace.sRGB)
        }
        XCTAssertEqual(try Data(contentsOf: protected), Data("existing sibling".utf8))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: invalidTarget.path), sourceURL.path)
        XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBytes)
        let escaped = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".sd-offload-export-") }
        XCTAssertEqual(escaped, [])
    }

    func testTaggedWideGamutConvertsToSRGB() async throws {
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let color = try XCTUnwrap(CGColor(colorSpace: srgb, components: [0.65, 0.32, 0.42, 1]))
        let converted = try XCTUnwrap(color.converted(to: p3, intent: .relativeColorimetric, options: nil))

        func image(_ color: CGColor, in space: CGColorSpace) throws -> CGImage {
            let context = try XCTUnwrap(CGContext(data: nil, width: 12, height: 12, bitsPerComponent: 8,
                bytesPerRow: 48, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(color)
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 12))
            return try XCTUnwrap(context.makeImage())
        }

        var recipe = DevelopRecipe()
        recipe.exposure = 0.3
        let a = try await DevelopRenderer.preview.render(image(color, in: srgb), recipe: recipe)
        let b = try await DevelopRenderer.preview.render(image(converted, in: p3), recipe: recipe)
        XCTAssertEqual(b.colorSpace?.name, CGColorSpace.sRGB)
        for (lhs, rhs) in zip(try sample(a, column: 1, row: 1), try sample(b, column: 1, row: 1)) {
            XCTAssertLessThanOrEqual(abs(lhs - rhs), 2)
        }
    }

    func testCachedPreviewAndFullExportHaveSeparateDimensions() async throws {
        let root = try temp()
        let file = root.appendingPathComponent("large.jpg")
        try writeJPEG(patches(width: 2700, height: 1800), path: file)
        let first = try DevelopSource.read(file)
        let again = try DevelopSource.read(file)
        XCTAssertEqual(first.image.width, 1920)
        XCTAssertTrue(first.image === again.image)
        let export = try await DevelopExport.write(asset: first.asset, recipe: DevelopRecipe(), folder: root)
        let decoded = try DevelopSource.read(export, fullResolution: true)
        XCTAssertEqual(decoded.image.width, 2700)
        XCTAssertEqual(decoded.image.height, 1800)
        let different = root.appendingPathComponent("next.jpg")
        try FileManager.default.copyItem(at: file, to: different)
        let next = try DevelopSource.read(different)
        var recipe = DevelopRecipe()
        recipe.exposure = 0.5
        let request = DevelopPreviewRequest(asset: first.asset, recipe: recipe)
        XCTAssertTrue(request.matches(asset: first.asset, recipe: recipe))
        XCTAssertFalse(request.matches(asset: next.asset, recipe: recipe))
        XCTAssertFalse(request.matches(asset: first.asset, recipe: DevelopRecipe()))
    }

    func testCanceledExportLeavesFolderEmptyAndUnsupportedRAWFailsExplicitly() async throws {
        let root = try temp()
        let file = root.appendingPathComponent("clock.jpg")
        try writeJPEG(patches(), path: file)
        let source = try DevelopSource.read(file)
        let output = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let export = Task { () throws -> URL in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await DevelopExport.write(asset: source.asset, recipe: DevelopRecipe(), folder: output)
        }
        do { _ = try await export.value; XCTFail("Canceled export wrote a file") }
        catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
        let falseRAW = root.appendingPathComponent("unsupported.raf")
        try Data("unsupported synthetic format".utf8).write(to: falseRAW)
        XCTAssertThrowsError(try DevelopSource.read(falseRAW)) { error in
            guard case DevelopError.unsupportedRAW = error else { return XCTFail("Expected native RAW failure, got \(error)") }
        }
    }

    func testNativePublicRAWAndItsJPEGCompanion() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["DEVELOP_QA_DNG"] else {
            throw XCTSkip("Set DEVELOP_QA_DNG to the verified public DNG QA fixture.")
        }
        let root = try temp()
        let dng = root.appendingPathComponent("public-pair.dng")
        let jpeg = root.appendingPathComponent("public-pair.jpg")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture), to: dng)
        let input = try Data(contentsOf: dng)
        let raw = try DevelopSource.read(dng, fullResolution: true)
        guard case .nativeRAW(let decoder) = raw.rendition else { return XCTFail("Expected camera RAW pixels") }
        XCTAssertFalse(decoder.isEmpty)
        XCTAssertEqual(raw.image.width, 1600)
        XCTAssertEqual(raw.image.height, 1200)
        let preview = try DevelopSource.read(dng)
        XCTAssertEqual(preview.rendition, raw.rendition)
        let rendered = try await DevelopRenderer.preview.render(raw.image, recipe: DevelopRecipe())
        try writeJPEG(rendered, path: jpeg)
        let jpegBytes = try Data(contentsOf: jpeg)
        let companion = try DevelopSource.read(jpeg)
        XCTAssertEqual(companion.rendition, .jpeg)

        var first = DevelopRecipe()
        first.exposure = 1.3
        first.highlights = -0.2
        var second = first
        second.temperature = 0.5
        second.saturation = -0.65
        second.crop = .square
        let a = try await DevelopRenderer.preview.render(preview.image, recipe: first)
        let b = try await DevelopRenderer.preview.render(preview.image, recipe: second)
        let aStats = try XCTUnwrap(HistogramComputer.compute(image: a))
        let bStats = try XCTUnwrap(HistogramComputer.compute(image: b))
        XCTAssertNotEqual(aStats.r, bStats.r)
        XCTAssertNotEqual(aStats.highlightChannels, bStats.highlightChannels)
        XCTAssertEqual(b.width, b.height)
        XCTAssertGreaterThanOrEqual(bStats.count, 95_000)
        let storeRoot = root.appendingPathComponent("recipes")
        let store = DevelopStore(root: storeRoot)
        let saved = try await store.save(first, asset: raw.asset, expecting: nil)
        let newer = try await store.save(second, asset: raw.asset, expecting: saved.current?.id)
        let restarted = DevelopStore(root: storeRoot)
        let reloaded = try await restarted.load(raw.asset)
        XCTAssertEqual(reloaded?.current?.recipe, second)
        XCTAssertEqual(reloaded?.versions.last?.recipe, first)
        let undo = try await restarted.save(first, asset: raw.asset, expecting: newer.current?.id)
        let final = try await restarted.save(DevelopRecipe(), asset: raw.asset, expecting: undo.current?.id)
        XCTAssertEqual(final.current?.recipe, DevelopRecipe())
        let jpegRecipe = try await restarted.load(companion.asset)
        XCTAssertNil(jpegRecipe)
        let rawExport = try await DevelopExport.write(asset: raw.asset, recipe: second, folder: root)
        let jpgExport = try await DevelopExport.write(asset: companion.asset, recipe: first, folder: root)
        XCTAssertNotEqual(rawExport, jpgExport)
        XCTAssertEqual(try Data(contentsOf: dng), input)
        XCTAssertEqual(try Data(contentsOf: jpeg), jpegBytes)
        print("RAW QA: decoder \(decoder), \(raw.image.width)x\(raw.image.height); RAW SHA-256 \(raw.asset.digest); JPEG SHA-256 \(companion.asset.digest); source bytes unchanged")
    }
}
