import AppKit
import CryptoKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import OffloadApp

final class DevelopPresetVisualQA: XCTestCase {
    func testPresetCatalogHasTwelveDistinctValidLooks() {
        let catalog = DevelopPreset.all
        XCTAssertEqual(catalog.count, 12)
        XCTAssertEqual(Set(catalog.map(\.id)).count, catalog.count)
        XCTAssertEqual(Set(catalog.map(\.look)).count, catalog.count)
        XCTAssertTrue(catalog.allSatisfy { $0.look.isValid })
        XCTAssertEqual(catalog.first?.look, DevelopRecipe())
        let framed = DevelopRecipe(exposure: 1, quarterTurns: 3, crop: .portrait)
        for preset in catalog {
            for preceding in catalog {
                XCTAssertEqual(preset.apply(to: preceding.apply(to: framed)), preset.apply(to: framed))
            }
            XCTAssertEqual(preset.apply(to: framed).crop, .portrait)
            XCTAssertEqual(preset.apply(to: framed).quarterTurns, 3)
        }
    }

    @MainActor
    func testOptInPublicPhotosShowEachPresetAndExportWithoutChangingSources() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let fixtureDirectory = env["OFFLOAD_PRESET_FIXTURES"], let outputDirectory = env["OFFLOAD_PRESET_OUTPUT"] else {
            throw XCTSkip("Use the documented CC0 photo fixtures to generate the contact sheets.")
        }
        let publicPhotos = URL(fileURLWithPath: fixtureDirectory, isDirectory: true)
        let evidence = URL(fileURLWithPath: outputDirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        for filename in ["Ricoh-GR-III.dng", "Gold-Coast-Sunset.jpg"] {
            let file = publicPhotos.appendingPathComponent(filename)
            let before = try DevelopSource.read(file)
            let hash = SHA256.hash(data: try Data(contentsOf: file))
            if file.pathExtension == "dng" {
                guard case .nativeRAW(let decoder) = before.rendition else {
                    return XCTFail("The DNG must use a native RAW decoder.")
                }
                print("PRESET RAW decoder=\(decoder) size=\(before.width)x\(before.height)")
            }
            var allHistograms = Set<[Int]>()
            var rendered: [(DevelopPreset, CGImage)] = []
            let small = try await DevelopRenderer.thumbnails.smallVersion(before.image)
            let thumbnailClock = ContinuousClock.now
            for preset in DevelopPreset.all {
                let thumb = try await DevelopRenderer.thumbnails.render(small, recipe: preset.look)
                XCTAssertLessThanOrEqual(max(thumb.width, thumb.height), 160)
            }
            print("PRESET \(filename) 12 thumbnail renders \(ContinuousClock.now - thumbnailClock)")
            for preset in DevelopPreset.all {
                let image = try await DevelopRenderer.preview.render(before.image, recipe: preset.look)
                let histogram = try XCTUnwrap(HistogramComputer.compute(image: image))
                XCTAssertGreaterThan(histogram.count, 0)
                XCTAssertEqual(histogram.r.reduce(0, +), histogram.count)
                XCTAssertEqual(histogram.g.reduce(0, +), histogram.count)
                XCTAssertEqual(histogram.b.reduce(0, +), histogram.count)
                if preset.category == .monochrome {
                    XCTAssertEqual(histogram.r, histogram.g)
                    XCTAssertEqual(histogram.g, histogram.b)
                }
                XCTAssertTrue(allHistograms.insert(histogram.r + histogram.g + histogram.b).inserted,
                              "\(preset.title) must produce a distinct RGB histogram on \(filename).")
                rendered.append((preset, image))
            }
            let sheet = ImageRenderer(content:
                VStack(alignment: .leading, spacing: 12) {
                    Text(filename).font(.system(size: 16, weight: .semibold))
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(220), spacing: 8), count: 4), spacing: 9) {
                        ForEach(rendered, id: \.0.id) { item in
                            VStack(alignment: .leading, spacing: 5) {
                                Image(decorative: item.1, scale: 1)
                                    .resizable().scaledToFill().frame(width: 220, height: 132).clipped()
                                Text(item.0.title).font(.system(size: 12))
                            }
                        }
                    }
                }.padding(14).foregroundStyle(.white).background(Color(white: 0.10))
                .fixedSize()
            )
            let graphics = try XCTUnwrap(sheet.cgImage)
            let pngURL = evidence.appendingPathComponent(filename + "-presets.png")
            let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(pngURL as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(writer, graphics, nil)
            XCTAssertTrue(CGImageDestinationFinalize(writer))
            let exportRoot = evidence.appendingPathComponent("Exports")
            try FileManager.default.createDirectory(at: exportRoot, withIntermediateDirectories: true)
            let draft = try XCTUnwrap(DevelopPreset.all.first { $0.id == "silver" }).look
            let exported = try await DevelopExport.write(asset: before.asset, recipe: draft, folder: exportRoot)
            let exportedSource = try XCTUnwrap(CGImageSourceCreateWithURL(exported as CFURL, nil))
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(exportedSource, 0, nil) as? [CFString: Any])
            XCTAssertEqual(CGImageSourceGetType(exportedSource) as String?, UTType.jpeg.identifier)
            XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, before.width)
            XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, before.height)
            XCTAssertTrue((properties[kCGImagePropertyProfileName] as? String ?? "").localizedCaseInsensitiveContains("sRGB"))
            XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
            XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: file)), hash)
            print("PRESET \(filename) all 12 distinct, unchanged \(hash)")
        }
    }
}
