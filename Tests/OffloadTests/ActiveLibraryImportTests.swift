import Foundation
import XCTest
@testable import OffloadApp
import OffloadCore
@testable import OffloadEngine

final class ActiveLibraryImportTests: XCTestCase {
    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("offload-active-library-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        guard let resolved = realpath(root.path, nil) else { return root }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var _committed: [String] = []
        private var _deleted: Bool?
        private var _completed: SessionRecord?
        let store: DestinationDeletionStore
        let nas: URL
        let external: Bool

        init(nas: URL, store: DestinationDeletionStore, external: Bool) {
            self.nas = nas; self.store = store; self.external = external
        }

        func receive(_ event: EngineEvent) {
            lock.lock()
            defer { lock.unlock() }
            switch event {
            case .libraryFileCommitted(let path, _):
                _committed.append(path)
                guard _committed.count == 1 else { return }
                let original = URL(fileURLWithPath: path)
                let saved = nas.deletingLastPathComponent().appendingPathComponent("fixture-trash.JPG")
                if external {
                    _deleted = (try? FileManager.default.moveItem(at: original, to: saved)) != nil
                } else {
                    let result = LibraryTrash.performRecordingRecovery([original], archiveRoot: nas, deletionStore: store) { url in
                        try FileManager.default.moveItem(at: url, to: saved)
                        return saved
                    }
                    _deleted = result.removed.contains(original)
                }
            case .completed(let record):
                _completed = record
            default: break
            }
        }

        func get() -> ([String], Bool?, SessionRecord?) {
            lock.lock()
            defer { lock.unlock() }
            return (_committed, _deleted, _completed)
        }
    }

    private func runTransfer(external: Bool) async throws -> ([String], SessionRecord, URL) {
        let root = try temporaryRoot()
        let card = root.appendingPathComponent("card")
        let nas = root.appendingPathComponent("nas")
        let staging = root.appendingPathComponent("staging")
        let dcim = card.appendingPathComponent("DCIM")
        for dir in [dcim, nas, staging] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data("fixture-token".utf8).write(to: card.appendingPathComponent(Paths.cardSessionMarkerName))
        let files = try ["test-A.JPG", "test-B.RAF"].map { name in
            let url = dcim.appendingPathComponent(name)
            try Data(repeating: UInt8(name.utf8.last ?? 0), count: 4096).write(to: url)
            let stat = try XCTUnwrap(WipeGate.liveStat(url.path))
            return FileRecord(relPath: "DCIM/" + name, size: stat.size, mtime: stat.mtime, creationDate: nil,
                              destRelPath: "saved/" + name)
        }
        var config = AppConfig()
        config.testAllowLocalNAS = true
        config.nasRootPath = nas.path
        config.stagingRootPath = staging.path
        config.stagingHeadroomBytes = 0
        config.keepStagedDays = 7
        config.hop2Workers = 1
        config.wipePolicy = .afterNASVerify
        config.wipeCountdownSeconds = 0
        config.autoEject = false
        let journal = Journal(directory: root.appendingPathComponent("journal"), historyDir: root.appendingPathComponent("history"))
        let record = SessionRecord(cardVolumeUUID: "fixture", cardVolumeName: "Fixture", cardCapacityBytes: 100,
                                   cardSessionToken: "fixture-token", files: files)
        try await journal.begin(record)
        let cardInfo = CardInfo(volumeUUID: "fixture", bsdName: "fixture", mountPath: card.path,
                                volumeName: "Fixture", capacityBytes: 100, freeBytes: 1, hasMediaRoot: true)
        let fixedConfig = config
        let store = DestinationDeletionStore.forConfig(config)
        let events = Events(nas: nas, store: store, external: external)
        let runner = SessionRunner(sessionID: record.id, card: cardInfo, config: config, journal: journal,
                                   staging: StagingStore(rootPath: staging.path), nas: NASLocator(configProvider: { fixedConfig }),
                                   cardWatcher: CardWatcher(), deletionStore: store, emit: { events.receive($0) })
        await runner.run()
        let (committed, removed, completed) = events.get()
        XCTAssertEqual(committed.count, 2)
        XCTAssertEqual(removed, true)
        return (committed, try XCTUnwrap(completed), dcim)
    }

    func testLibraryMoveDuringTransferRetainsVerifiedRecoveryAndAutomaticWipe() async throws {
        let (committed, completed, dcim) = try await runTransfer(external: false)
        XCTAssertEqual(completed.wipeReport?.filesDeleted, 2, completed.wipeReport?.blockers.joined(separator: "\n") ?? "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: committed[1]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: committed[0]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dcim.path), [])
    }

    func testFinderStyleMoveRequiresExactExplicitOverrideAndPreservesCard() async throws {
        let (committed, completed, dcim) = try await runTransfer(external: true)
        XCTAssertEqual(completed.state, .doneWipeBlocked)
        XCTAssertEqual(completed.wipeReport?.ran, false)
        let plan = try XCTUnwrap(ClearCardPlan(record: completed))
        XCTAssertEqual(plan.missingPrimaryPaths, ["saved/" + URL(fileURLWithPath: committed[0]).lastPathComponent])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dcim.path).count, 2)
    }

    @MainActor
    func testOpenDateReceivesCommittedPairsAndKeepsSelection() async throws {
        let root = try temporaryRoot()
        let first = root.appendingPathComponent("2026/12/31")
        let second = root.appendingPathComponent("2027/01/01")
        for folder in [first, second] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let raw = first.appendingPathComponent("shot.RAF")
        let jpeg = first.appendingPathComponent("shot.JPG")
        let spare = second.appendingPathComponent("other.JPG")
        let data = Data("fixture".utf8)
        try data.write(to: raw)
        let model = LibraryModel(nasRootPath: root.path, cardRootPath: nil)
        model.openPinned(first.path)
        model.setNASAvailable(true)
        while model.loading { try await Task.sleep(for: .milliseconds(10)) }
        let item = try XCTUnwrap(model.photoItems.first)
        model.handleTap(item, command: false, shift: false)
        model.setRating(4, for: item)
        try data.write(to: jpeg)
        try data.write(to: spare)
        model.libraryFileCommitted(path: jpeg.path, size: Int64(data.count))
        model.libraryFileCommitted(path: spare.path, size: Int64(data.count))
        model.libraryFileCommitted(path: jpeg.path, size: Int64(data.count))
        for _ in 0..<100 {
            if model.photoItems.first?.isRawJpegPair == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.currentDir?.path, first.path)
        XCTAssertEqual(Set(model.entries.map(\.id)), [raw.path, jpeg.path])
        XCTAssertEqual(model.selectedItems.map(\.id), [jpeg.path])
        XCTAssertEqual(model.rating(for: try XCTUnwrap(model.photoItems.first)), 4)
        model.openPinned(second.path)
        while model.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.entries.map(\.id), [spare.path])
    }
}
