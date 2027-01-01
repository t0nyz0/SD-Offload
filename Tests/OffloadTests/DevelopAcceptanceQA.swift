import AppKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import OffloadApp
import OffloadCore
@testable import OffloadEngine

final class DevelopAcceptanceQA: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    @MainActor
    func testCreateVisualEvidence() async throws {
        guard let path = env["DEVELOP_QA_DNG"], let artifactDir = env["DEVELOP_QA_OUTPUT"] else {
            throw XCTSkip("Set the isolated DNG and QA output directory.")
        }
        let input = URL(fileURLWithPath: path)
        let output = URL(fileURLWithPath: artifactDir, isDirectory: true)
        let src = try DevelopSource.read(input)
        let exportFolder = output.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportFolder, withIntermediateDirectories: true)
        var daylight = DevelopRecipe()
        daylight.exposure = 1.0
        daylight.shadows = 0.4
        daylight.highlights = -0.2
        daylight.temperature = 0.18
        daylight.vibrance = 0.30
        var finished = daylight
        finished.vibrance = -0.1
        finished.saturation = -0.2
        finished.crop = .landscape
        let variants = [("before", DevelopRecipe()), ("edit-1", daylight), ("edit-2", finished)]

        for (title, recipe) in variants {
            let image = try await DevelopRenderer.preview.render(src.image, recipe: recipe)
            let histogram = try XCTUnwrap(HistogramComputer.compute(image: image))
            let preview = Image(nsImage: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)))
                .resizable().scaledToFit().frame(width: 535)
            let layout = HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Develop · Native RAW").font(.system(size: 14, weight: .semibold))
                    preview
                    Text(title == "before" ? "Before" : "After")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 12) {
                    HistogramChart(histogram: histogram)
                    Divider()
                    DevelopAdjustmentControls(draft: .constant(recipe))
                }
                .padding(14)
                .frame(width: 282)
                .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 8))
            }
            .padding(18)
            .background(Color(white: 0.08))
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: layout)
            renderer.scale = 2
            let named = output.appendingPathComponent("develop-" + title + ".png")
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(named as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try XCTUnwrap(renderer.cgImage), nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }
        let export = try await DevelopExport.write(asset: src.asset, recipe: finished, folder: exportFolder)
        let reopened = try DevelopSource.read(export, fullResolution: true)
        XCTAssertEqual(reopened.width, 1600)
        XCTAssertEqual(reopened.height, 1066)
        try DevelopSource.check(src.asset)
    }

    func testPersistentRecipeAcrossTestProcessInvocations() async throws {
        guard let stage = env["DEVELOP_QA_RESTART"], let path = env["DEVELOP_QA_DNG"],
              let artifactDir = env["DEVELOP_QA_OUTPUT"] else {
            throw XCTSkip("Run write and read stages in separate native test processes.")
        }
        let input = try DevelopSource.read(URL(fileURLWithPath: path))
        let lookup = URL(fileURLWithPath: artifactDir, isDirectory: true).appendingPathComponent("restart-recipes")
        let store = DevelopStore(root: lookup)
        var recipe = DevelopRecipe()
        recipe.exposure = 0.75
        recipe.crop = .portrait
        recipe.saturation = -0.2
        let prior = try await store.load(input.asset)
        if stage == "write" {
            let saved = try await store.save(recipe, asset: input.asset, expecting: prior?.current?.id)
            print("RESTART write \(try XCTUnwrap(saved.current?.id))")
        } else {
            let saved = try XCTUnwrap(prior?.current)
            XCTAssertEqual(saved.recipe, recipe)
            print("RESTART read \(saved.id)")
        }
    }

    private final class ImportTimeline: @unchecked Sendable {
        private let lock = NSLock()
        private var first: UInt64?
        private var last: UInt64?
        private var count = 0
        private var awaitingWipe = false

        func receive(_ event: EngineEvent) {
            lock.lock()
            defer { lock.unlock() }
            switch event {
            case .phase(.transferring): first = DispatchTime.now().uptimeNanoseconds
            case .libraryFileCommitted: count += 1
            case .phase(.wipeCountdown):
                last = DispatchTime.now().uptimeNanoseconds
                awaitingWipe = true
            default: break
            }
        }

        func state() -> (first: UInt64?, last: UInt64?, count: Int, awaitingWipe: Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (first, last, count, awaitingWipe)
        }
    }

    func testRenderDuringSyntheticImporterAndBenchmarkLargeDateFolder() async throws {
        guard let fixture = env["DEVELOP_QA_DNG"], env["DEVELOP_QA_BENCH"] == "1" else {
            throw XCTSkip("Run the opt-in synthetic local benchmark.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("offload-develop-bench-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try DevelopSource.read(URL(fileURLWithPath: fixture))

        let gallery = root.appendingPathComponent("large-date")
        try FileManager.default.createDirectory(at: gallery, withIntermediateDirectories: false)
        for i in 0..<4_000 {
            try Data([42]).write(to: gallery.appendingPathComponent("\(i).jpg"))
        }
        let browser = LibraryBrowser()
        var listing: [Double] = []
        for _ in 0..<8 {
            let start = DispatchTime.now().uptimeNanoseconds
            XCTAssertEqual(try browser.browseChecked(gallery).count, 4_000)
            listing.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }

        let payload = Data(repeating: 0x37, count: 16 << 20)

        func runImport(name: String, edits: Bool, useCadence: Bool = false) async throws -> (rate: Double, renders: [Double]) {
            let attempt = root.appendingPathComponent(name)
            let card = attempt.appendingPathComponent("card")
            let media = card.appendingPathComponent("DCIM")
            let nas = attempt.appendingPathComponent("nas")
            let staging = attempt.appendingPathComponent("staging")
            for dir in [media, nas, staging] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
            try Data("fixture-token".utf8).write(to: card.appendingPathComponent(Paths.cardSessionMarkerName))
            var records: [FileRecord] = []
            for i in 0..<32 {
                let name = "clip-\(i).MOV"
                let p = media.appendingPathComponent(name)
                try payload.write(to: p)
                let st = try XCTUnwrap(WipeGate.liveStat(p.path))
                records.append(FileRecord(relPath: "DCIM/" + name, size: st.size, mtime: st.mtime,
                    creationDate: nil, destRelPath: "date/" + name))
            }
            var config = AppConfig()
            config.testAllowLocalNAS = true
            config.nasRootPath = nas.path
            config.stagingRootPath = staging.path
            config.keepStagedDays = 7
            config.stagingHeadroomBytes = 0
            config.wipePolicy = .afterNASVerify
            config.wipeCountdownSeconds = 90
            config.autoEject = false
            let fixed = config
            let journal = Journal(directory: attempt.appendingPathComponent("journal"), historyDir: attempt.appendingPathComponent("history"))
            let record = SessionRecord(cardVolumeUUID: "qa", cardVolumeName: "Disposable", cardCapacityBytes: 1 << 30,
                cardSessionToken: "fixture-token", files: records)
            try await journal.begin(record)
            let timeline = ImportTimeline()
            let info = CardInfo(volumeUUID: "qa", bsdName: "qa-fake", mountPath: card.path, volumeName: "Disposable",
                capacityBytes: 1 << 30, freeBytes: 512 << 20, hasMediaRoot: true)
            let runner = SessionRunner(sessionID: record.id, card: info, config: config, journal: journal,
                staging: StagingStore(rootPath: staging.path), nas: NASLocator(configProvider: { fixed }),
                cardWatcher: CardWatcher(), emit: { timeline.receive($0) })
            let worker = Task { await runner.run() }
            var renders: [Double] = []
            do {
                for _ in 0..<600 {
                    if timeline.state().first != nil { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                XCTAssertNotNil(timeline.state().first)
                if edits {
                    while renders.count < 32, !timeline.state().awaitingWipe {
                        if useCadence {
                            try await Task.sleep(for: DevelopPreviewCadence.delay(importActive: true))
                            if timeline.state().awaitingWipe { break }
                        }
                        let start = DispatchTime.now().uptimeNanoseconds
                        var recipe = DevelopRecipe()
                        recipe.exposure = Double(renders.count % 15) / 10
                        recipe.temperature = 0.15
                        recipe.shadows = 0.5
                        let edited = try await DevelopRenderer.preview.render(source.image, recipe: recipe)
                        _ = try XCTUnwrap(HistogramComputer.compute(image: edited))
                        if !timeline.state().awaitingWipe {
                            renders.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                        }
                    }
                }
                for _ in 0..<2_000 {
                    if timeline.state().awaitingWipe { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let result = timeline.state()
                XCTAssertEqual(result.count, 32)
                let first = try XCTUnwrap(result.first), last = try XCTUnwrap(result.last)
                await runner.cancelWipe()
                await worker.value
                if edits {
                    XCTAssertFalse(renders.isEmpty)
                }
                return (512 / (Double(last - first) / 1_000_000_000), renders)
            } catch {
                await runner.cancel()
                await worker.value
                throw error
            }
        }

        let baseline = try await runImport(name: "baseline", edits: false)
        let concurrent = try await runImport(name: "with-develop", edits: true)
        let paced = try await runImport(name: "paced-develop", edits: true, useCadence: true)
        print("BENCH 512 MiB local importer with \(paced.renders.count) production-cadence Develop renders \(paced.rate) MiB/s")
        print("BENCH 4,000-entry local date listing median \(listing.sorted()[listing.count / 2]) ms (8 warm repetitions)")
        print("BENCH 512 MiB local importer baseline \(baseline.rate) MiB/s; with \(concurrent.renders.count) Develop preview+histogram renders \(concurrent.rate) MiB/s, render median \(concurrent.renders.sorted()[concurrent.renders.count / 2]) ms")
    }
}
