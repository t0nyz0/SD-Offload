import XCTest
import SwiftUI
import AppKit
@testable import OffloadApp
import OffloadCore
@testable import OffloadEngine

final class WipePromptTests: XCTestCase {
    private var root: URL!
    private var oldEnvironment: [String: String] = [:]

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("offload-wipe-ui-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for key in ["OFFLOAD_DEMO", "OFFLOAD_DEMO_DATA_ROOT"] {
            oldEnvironment[key] = ProcessInfo.processInfo.environment[key]
        }
        setenv("OFFLOAD_DEMO", "1", 1)
        setenv("OFFLOAD_DEMO_DATA_ROOT", root.path, 1)
    }

    override func tearDownWithError() throws {
        for key in ["OFFLOAD_DEMO", "OFFLOAD_DEMO_DATA_ROOT"] {
            if let value = oldEnvironment[key] { setenv(key, value, 1) } else { unsetenv(key) }
        }
        try FileManager.default.removeItem(at: root)
    }

    private final class Engine: EngineControlling {
        let events: AsyncStream<EngineEvent>
        let continuation: AsyncStream<EngineEvent>.Continuation
        var requested: [UUID] = []
        var confirmedClears: [UUID] = []
        init() {
            let stream = AsyncStream<EngineEvent>.makeStream()
            events = stream.stream; continuation = stream.continuation
        }
        func start() {}
        func consentToIngest(cardUUID: String) {}
        func declineIngest(cardUUID: String) {}
        func pause() {}
        func resume() {}
        func cancel() {}
        func confirmWipe() {}
        func cancelWipe() {}
        func confirmWipeNow(sessionID: UUID) { requested.append(sessionID) }
        func eject() {}
        func retry() {}
        func retryWipe(sessionID: UUID) {}
        func confirmClearCard(offerID: UUID) { confirmedClears.append(offerID) }
        func refreshNASGlance() {}
        func rescan() {}
    }

    private var card: CardInfo {
        CardInfo(volumeUUID: "fixture", bsdName: "not-a-device", mountPath: root.path,
                 volumeName: "SD Card", capacityBytes: 128 << 30, freeBytes: 64 << 30, hasMediaRoot: true)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Expected UI event was not received")
    }

    @MainActor
    func testEmptyCardScanDismissesSessionAndKeepsCardAvailable() async throws {
        let engine = Engine(), app = AppState(engine: engine)
        defer { engine.continuation.finish() }
        let id = UUID()
        engine.continuation.yield(.sessionStarted(sessionID: id, card: card, resumed: false))
        try await waitUntil { app.session?.sessionID == id }

        engine.continuation.yield(.phase(.idle))
        try await waitUntil { app.menuBar == .idle }
        XCTAssertNil(app.session, "An empty scan must remove the Library transfer banner")
        XCTAssertEqual(app.cardMountPath, card.mountPath)
    }

    @MainActor
    func testWipeNowDispatchesOneSessionBoundIntent() async throws {
        let engine = Engine(), id = UUID(), state = AppState(engine: engine)
        defer { engine.continuation.finish() }
        engine.continuation.yield(.sessionStarted(sessionID: id, card: card, resumed: false))
        engine.continuation.yield(.phase(.wipeCountdown))
        try await waitUntil { state.session?.phase == .wipeCountdown }
        state.popoverVisible = true
        state.confirmWipeNowTapped(sessionID: id)
        state.popoverVisible = false
        XCTAssertEqual(engine.requested, [id])
    }

    @MainActor
    func testClearCardNeedsAnExplicitCurrentConfirmation() async throws {
        let engine = Engine(), app = AppState(engine: engine), id = UUID()
        defer { engine.continuation.finish() }
        let offer = ClearCardOffer(id: UUID(), sessionID: id, card: card,
                                  missingPaths: ["DCIM/IMG_001.JPG", "DCIM/IMG_002.JPG"])

        engine.continuation.yield(.sessionStarted(sessionID: id, card: card, resumed: false))
        engine.continuation.yield(.phase(.doneWipeBlocked))
        engine.continuation.yield(.clearCardOffer(offer))
        try await waitUntil { app.session?.clearCardOffer == offer }
        app.confirmClearCardTapped(offerID: offer.id)
        XCTAssertTrue(engine.confirmedClears.isEmpty)
        app.popoverVisible = true
        app.cancelClearCardConfirmation(offerID: offer.id)
        app.confirmClearCardTapped(offerID: offer.id)
        XCTAssertTrue(engine.confirmedClears.isEmpty)

        engine.continuation.yield(.clearCardOffer(offer))
        try await waitUntil { app.session?.clearCardOffer == offer }
        app.confirmClearCardTapped(offerID: UUID())
        XCTAssertTrue(engine.confirmedClears.isEmpty)
        app.confirmClearCardTapped(offerID: offer.id)
        app.confirmClearCardTapped(offerID: offer.id)
        XCTAssertEqual(engine.confirmedClears, [offer.id])
        XCTAssertNil(app.session?.clearCardOffer)
    }

    @MainActor
    func testCardRemovalInvalidatesInlineClearAction() async throws {
        let engine = Engine(), app = AppState(engine: engine), id = UUID()
        defer { engine.continuation.finish() }
        let offer = ClearCardOffer(id: UUID(), sessionID: id, card: card, missingPaths: [],
                                   missingPrimaryPaths: ["saved/IMG_001.JPG"])
        engine.continuation.yield(.sessionStarted(sessionID: id, card: card, resumed: false))
        engine.continuation.yield(.phase(.doneWipeBlocked))
        engine.continuation.yield(.clearCardOffer(offer))
        try await waitUntil { app.session?.clearCardOffer == offer }
        app.popoverVisible = true
        engine.continuation.yield(.cardGone)
        try await waitUntil { app.session?.clearCardOffer == nil }
        app.confirmClearCardTapped(offerID: offer.id)
        XCTAssertTrue(engine.confirmedClears.isEmpty)
    }

    @MainActor
    func testNewSessionDiscardsClearCardConfirmationAndIgnoresOldOffer() async throws {
        let engine = Engine(), app = AppState(engine: engine), id = UUID()
        defer { engine.continuation.finish() }
        let offer = ClearCardOffer(id: UUID(), sessionID: id, card: card,
                                  missingPaths: ["DCIM/IMG_001.JPG"])
        engine.continuation.yield(.sessionStarted(sessionID: id, card: card, resumed: false))
        engine.continuation.yield(.phase(.doneWipeBlocked))
        engine.continuation.yield(.clearCardOffer(offer))
        try await waitUntil { app.session?.clearCardOffer == offer }
        app.popoverVisible = true

        let newID = UUID()
        engine.continuation.yield(.sessionStarted(sessionID: newID, card: card, resumed: false))
        engine.continuation.yield(.clearCardOffer(offer))
        engine.continuation.yield(.phase(.doneWipeBlocked))
        try await waitUntil { app.session?.sessionID == newID && app.session?.phase == .doneWipeBlocked }
        XCTAssertNil(app.session?.clearCardOffer)
        app.confirmClearCardTapped(offerID: offer.id)
        XCTAssertTrue(engine.confirmedClears.isEmpty)
    }

    @MainActor
    func testLibraryDoesNotShowTransferProgressButKeepsCardConsent() async throws {
        let engine = Engine(), app = AppState(engine: engine)
        defer { engine.continuation.finish() }

        func renderLibrary() throws -> Data {
            let renderer = ImageRenderer(content: LibraryFrame { Color(nsColor: .windowBackgroundColor) }
                .environment(app).frame(width: 960, height: 520))
            let image = try XCTUnwrap(renderer.cgImage)
            return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(
                using: .png, properties: [:]))
        }

        let idle = try renderLibrary()
        engine.continuation.yield(.cardAwaitingConsent(card))
        try await waitUntil { app.pendingConsent != nil }
        XCTAssertNotEqual(try renderLibrary(), idle, "The Library must still show card consent")

        let id = UUID()
        engine.continuation.yield(.sessionStarted(sessionID: id, card: card, resumed: false))
        var progress = ProgressSnapshot()
        progress.hop1BytesDone = 100
        progress.hop1BytesTotal = 100
        progress.hop2BytesDone = 30
        progress.hop2BytesTotal = 100
        progress.etaAllSafe = 12
        engine.continuation.yield(.phase(.transferring))
        engine.continuation.yield(.progress(progress))
        try await waitUntil { app.session?.hop2Fraction == 0.3 && app.session?.phase == .transferring }
        XCTAssertEqual(try renderLibrary(), idle, "Transfer progress belongs in the menu-bar tray")

        engine.continuation.yield(.phase(.doneWipeBlocked))
        try await waitUntil { app.menuBar == .attention }
        XCTAssertEqual(try renderLibrary(), idle, "A blocked offload must not leave a stale Library banner")
    }

    @MainActor
    func testWipePromptsRenderOffscreenAtPopoverWidth() throws {
        let engine = Engine(), app = AppState(engine: engine)
        let vm = SessionViewModel(sessionID: UUID(), card: card, resumed: false)
        vm.plannedFiles = 412; vm.wipeCountdown = 4
        for phase in [EnginePhase.wipeCountdown, .awaitingWipeConsent] {
            vm.phase = phase
            let renderer = ImageRenderer(content: WipePromptView(vm: vm).environment(app)
                .frame(width: 360).background(Color(nsColor: .windowBackgroundColor)))
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(image.width, 720)
            XCTAssertGreaterThan(image.height, 100)
            XCTAssertLessThan(image.height, 700)
            if let output = ProcessInfo.processInfo.environment["OFFLOAD_UI_SNAPSHOT_DIR"] {
                let directory = URL(fileURLWithPath: output)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("\(phase.rawValue).png"))
            }
        }
        engine.continuation.finish()
    }

    @MainActor
    func testManualClearRechecksBackupsAndRetainsFailedTransferOutcome() async throws {
        let engine = Engine(), app = AppState(engine: engine), id = UUID()
        defer { engine.continuation.finish() }
        engine.continuation.yield(.sessionStarted(sessionID: id, card: card, resumed: false))
        engine.continuation.yield(.phase(.doneWipeBlocked))
        try await waitUntil { app.session?.phase == .doneWipeBlocked }
        let vm = try XCTUnwrap(app.session)
        vm.percentInt = 99

        engine.continuation.yield(.phase(.verifyingDestination))
        try await waitUntil { vm.isClearingAfterFailedTransfer }
        XCTAssertEqual(vm.headlinePercent, 0)

        var progress = ProgressSnapshot()
        progress.verification = VerificationProgress(label: "Checking saved copies",
            bytesDone: 50, bytesTotal: 100, filesDone: 1, filesTotal: 2,
            currentFile: "IMG_002.RAW", activeFiles: 1, bytesPerSecond: 5, secondsWithoutProgress: 0)
        engine.continuation.yield(.progress(progress))
        try await waitUntil { vm.headlinePercent == 50 }

        var record = SessionRecord(id: id, cardVolumeUUID: card.volumeUUID, cardVolumeName: card.volumeName,
                                   cardCapacityBytes: card.capacityBytes, state: .doneWipeBlocked)
        record.wipeReport = WipeReport(ran: true, filesDeleted: 1, blockers: [])
        engine.continuation.yield(.cardClearedAfterFailedTransfer(record,
            AttentionItem(severity: .info, title: "Card cleared", detail: "One file cleared.", cardWiped: true)))
        engine.continuation.yield(.phase(.doneWipeBlocked))
        try await waitUntil { vm.phase == .doneWipeBlocked }
        XCTAssertFalse(vm.isClearingAfterFailedTransfer)
        XCTAssertTrue(vm.cardClearedAfterFailedTransfer)
        XCTAssertEqual(vm.completed, record)
        XCTAssertEqual(vm.failure?.title, "Card cleared")
    }

    @MainActor
    func testClearCardConfirmationRendersAtPopoverWidth() async throws {
        let engine = Engine(), app = AppState(engine: engine), id = UUID()
        defer { engine.continuation.finish() }
        let paths = (1...20).map { "DCIM/Mountain trip/Original photo \($0) [unedited].RAW" }
        let offer = ClearCardOffer(id: UUID(), sessionID: id, card: card, missingPaths: paths)
        engine.continuation.yield(.sessionStarted(sessionID: id, card: card, resumed: false))
        engine.continuation.yield(.phase(.doneWipeBlocked))
        engine.continuation.yield(.clearCardOffer(offer))
        try await waitUntil { app.session?.clearCardOffer == offer }
        let vm = try XCTUnwrap(app.session)
        app.popoverVisible = true

        for scheme in [ColorScheme.light, .dark] {
            let renderer = ImageRenderer(content: AttentionView(vm: vm).environment(app)
                .environment(\.colorScheme, scheme)
                .frame(width: 360).background(scheme == .dark ? Color(white: 0.13) : .white))
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(image.width, 720)
            XCTAssertLessThan(image.height, 760)
            if let output = ProcessInfo.processInfo.environment["OFFLOAD_UI_SNAPSHOT_DIR"] {
                let directory = URL(fileURLWithPath: output, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("clear-card-\(scheme).png"))
            }
        }
    }

    @MainActor
    func testErasureProgressReplacesTransferPercentageAndRendersAtPopoverWidth() async throws {
        let engine = Engine(), app = AppState(engine: engine)
        defer { engine.continuation.finish() }
        let id = UUID()
        engine.continuation.yield(.sessionStarted(sessionID: id, card: card, resumed: false))
        try await waitUntil { app.session?.sessionID == id }
        let vm = try XCTUnwrap(app.session)
        vm.percentInt = 99
        engine.continuation.yield(.erasureProgress(ErasureProgress(filesCleared: 103, filesTotal: 412)))
        engine.continuation.yield(.phase(.wiping))
        try await waitUntil { app.menuBar == .erasing(25) }
        XCTAssertEqual(vm.headlinePercent, 25)
        XCTAssertEqual(vm.erasureDetail, "103 of 412 files cleared")

        for scheme in [ColorScheme.light, .dark] {
            let renderer = ImageRenderer(content: ActiveSessionView(vm: vm).environment(app)
                .environment(\.colorScheme, scheme)
                .frame(width: 360).background(scheme == .dark ? Color(white: 0.13) : .white))
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(image.width, 720)
            XCTAssertGreaterThan(image.height, 100)
            if let output = ProcessInfo.processInfo.environment["OFFLOAD_UI_SNAPSHOT_DIR"] {
                let directory = URL(fileURLWithPath: output, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("erasing-\(scheme).png"))
            }
        }

        engine.continuation.yield(.erasureProgress(ErasureProgress(filesCleared: 412, filesTotal: 412)))
        try await waitUntil { app.menuBar == .erasing(100) }
        engine.continuation.yield(.phase(.ejecting))
        try await waitUntil { app.menuBar == .ejecting }
    }
}
