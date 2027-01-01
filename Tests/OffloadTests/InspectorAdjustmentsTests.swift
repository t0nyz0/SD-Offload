import AppKit
import ImageIO
import OffloadCore
import UniformTypeIdentifiers
import XCTest
@testable import OffloadApp

final class InspectorAdjustmentsTests: XCTestCase {
    private func fixture() throws -> (URL, LibraryEntry, LibraryEntry) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("offload-inspector-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8,
                                              bytesPerRow: 3200, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let entries = try ["A.jpg", "B.jpg"].enumerated().map { offset, name in
            context.setFillColor(red: 0.25, green: CGFloat(offset) * 0.25 + 0.25, blue: 0.47, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
            let file = root.appendingPathComponent(name)
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return LibraryEntry(id: file.path, name: name, kind: .media(.photo), size: Int64(values.fileSize ?? 0),
                                modified: try XCTUnwrap(values.contentModificationDate))
        }
        return (root, entries[0], entries[1])
    }

    @MainActor private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("The expected preview state was not reached.")
    }

    @MainActor
    func testInlineDraftIsRestoredAfterNavigationAndSavedToItsOwnFile() async throws {
        let (root, first, second) = try fixture()
        let store = DevelopStore(root: root.appendingPathComponent("recipes"))
        let session = InspectorAdjustments(store: store)
        await session.select(first)
        XCTAssertTrue(session.canAdjust)
        session.draft.temperature = 0.45
        await session.select(second)
        XCTAssertEqual(session.draft.temperature, 0)
        await session.select(first)
        XCTAssertEqual(session.draft.temperature, 0.45)
        session.showBefore = true
        await session.save()
        XCTAssertTrue(session.showBefore)
        await session.select(second)
        XCTAssertFalse(session.showBefore)
        let reopened = InspectorAdjustments(store: store)
        await reopened.select(first)
        XCTAssertEqual(reopened.draft.temperature, 0.45)
        reopened.reset()
        XCTAssertTrue(reopened.hasChanges)
        reopened.discard()
        XCTAssertEqual(reopened.draft.temperature, 0.45)
        XCTAssertFalse(reopened.hasChanges)
        await reopened.select(second)
        XCTAssertEqual(reopened.draft, DevelopRecipe())
        let other = try DevelopSource.read(second.url)
        let otherSaved = try await store.load(other.asset)
        XCTAssertNil(otherSaved)
    }

    @MainActor
    func testPresetUndoPreservesFramingAndSavedLookReopensAsNumbers() async throws {
        let (root, first, second) = try fixture()
        let store = DevelopStore(root: root.appendingPathComponent("recipes"))
        let session = InspectorAdjustments(store: store)
        await session.select(first)
        let preset = try XCTUnwrap(DevelopPreset.all.first { $0.id == "copper" })
        let next = try XCTUnwrap(DevelopPreset.all.first { $0.id == "coastal" })
        session.draft = DevelopRecipe(exposure: 0.4, temperature: 0.18, quarterTurns: 1, crop: .wide)
        let custom = session.draft
        session.apply(preset)
        session.apply(preset)
        XCTAssertEqual(session.draft, preset.apply(to: custom))
        session.draft.crop = .square
        session.undoPreset()
        XCTAssertEqual(session.draft, custom.framedLike(session.draft))
        XCTAssertFalse(session.canUndoPreset)
        session.apply(preset)
        session.apply(next)
        XCTAssertEqual(session.draft, next.apply(to: custom.framedLike(session.draft)))
        session.draft.temperature = 0.12
        XCTAssertFalse(session.canUndoPreset)
        let saved = session.draft
        await session.save()

        await session.select(second)
        XCTAssertEqual(session.draft, DevelopRecipe())
        let reopened = InspectorAdjustments(store: store)
        await reopened.select(first)
        XCTAssertEqual(reopened.draft, saved)
        XCTAssertFalse(reopened.canUndoPreset)
        reopened.reset()
        XCTAssertEqual(reopened.draft, DevelopRecipe())
        reopened.discard()
        XCTAssertEqual(reopened.draft, saved)
    }

    @MainActor
    func testPreviewQueueKeepsCurrentPhotoAndSettlesToLastSliderValue() async throws {
        let (root, first, second) = try fixture()
        let session = InspectorAdjustments(store: DevelopStore(root: root.appendingPathComponent("recipes")))
        await session.select(first)
        for value in [0.3, 0.5, -0.8, 0.25] {
            session.draft.temperature = value
            session.schedule(.init(entry: first, recipe: session.draft, rotation: 0, importActive: false))
            try await Task.sleep(for: .milliseconds(20))
        }
        try await until { session.renderedRecipe.temperature == 0.25 }
        let edited = try XCTUnwrap(session.displayedFrame(rotation: 0))
        session.showBefore = true
        let original = try XCTUnwrap(session.displayedFrame(rotation: 0))
        XCTAssertFalse(edited.display === original.display)
        XCTAssertNotEqual(edited.histogram?.r, original.histogram?.r)
        session.showBefore = false
        XCTAssertTrue(session.displayedFrame(rotation: 0)?.display === edited.display)
        session.draft.temperature = 0.75
        session.schedule(.init(entry: first, recipe: session.draft, rotation: 0, importActive: false))
        await session.select(second)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(session.entry, second)
        XCTAssertNil(session.frame)
        XCTAssertEqual(session.renderedRecipe, DevelopRecipe())
        await session.select(first)
        XCTAssertEqual(session.draft.temperature, 0.75)
        session.schedule(.init(entry: first, recipe: session.draft, rotation: 0, importActive: false))
        try await until { session.renderedRecipe.temperature == 0.75 }
        session.reset()
        session.schedule(.init(entry: first, recipe: session.draft, rotation: 0, importActive: false))
        XCTAssertNil(session.frame)
        XCTAssertNotNil(session.displayedFrame(rotation: 0)?.histogram)
        XCTAssertEqual(session.renderedRecipe, DevelopRecipe())
    }
}
