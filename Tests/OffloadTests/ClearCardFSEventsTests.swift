import CryptoKit
import XCTest
@testable import OffloadCore
@testable import OffloadEngine

final class ClearCardFSEventsTests: XCTestCase {
    private struct Fixture {
        let card: URL
        let journal: Journal
        let record: SessionRecord
        let plan: ClearCardPlan
        let source: ClearCardSource
        let bytes: Data

        var photo: URL { card.appendingPathComponent("DCIM/verified.JPG") }
        var metadata: URL { card.appendingPathComponent(".fseventsd") }
    }

    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("offload-clear-events-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("card", isDirectory: true)
        let photos = card.appendingPathComponent("DCIM", isDirectory: true)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)

        let bytes = Data("verified photo fixture".utf8)
        let photo = photos.appendingPathComponent("verified.JPG")
        try bytes.write(to: photo)
        let info = try XCTUnwrap(WipeGate.liveStat(photo.path))
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let verified = FileRecord(relPath: "DCIM/verified.JPG", size: info.size, mtime: info.mtime,
            creationDate: nil, destRelPath: "backups/verified.JPG", sourceHashHex: hash, state: .nasVerified)
        let missing = FileRecord(relPath: "DCIM/missing.JPG", size: 1, mtime: info.mtime,
            creationDate: nil, destRelPath: "backups/missing.JPG",
            state: .failed(.ioError(errno: ENOENT, stage: "open source")))
        let token = UUID().uuidString
        try Data(token.utf8).write(to: card.appendingPathComponent(Paths.cardSessionMarkerName))
        let record = SessionRecord(cardVolumeUUID: "fixture", cardVolumeName: "Fixture", cardCapacityBytes: 100,
            cardSessionToken: token, state: .doneWipeBlocked, files: [verified, missing],
            wipeReport: WipeReport(ran: false), endedAt: Date())
        let journal = Journal(directory: root.appendingPathComponent("journal"),
                              historyDir: root.appendingPathComponent("history"))
        try await journal.begin(record)
        try await journal.complete(record.id)
        let history = await journal.historySession(id: record.id)
        let saved = try XCTUnwrap(history)
        return Fixture(card: card, journal: journal, record: saved, plan: try XCTUnwrap(ClearCardPlan(record: saved)),
            source: try ClearCardSource(cardRoot: card.path, token: token, isCurrent: { true }), bytes: bytes)
    }

    func testClearPreservesEmptyAndOrdinaryFSEventsDirectories() async throws {
        for entries in [[], ["fseventsd-uuid", "no_log", "000001cbfA351422"]] {
            let fixture = try await fixture()
            try FileManager.default.createDirectory(at: fixture.metadata, withIntermediateDirectories: false)
            for name in entries {
                try Data(name.utf8).write(to: fixture.metadata.appendingPathComponent(name))
            }

            let deletions = try await fixture.source.prepare(plan: fixture.plan)
            XCTAssertEqual(deletions.map(\.relativePath), ["DCIM/verified.JPG"])
            try await fixture.journal.beginCardClear(fixture.record)
            let result = try await fixture.source.execute(plan: fixture.plan, deletions: deletions,
                journal: fixture.journal, sessionID: fixture.record.id)
            XCTAssertNil(result.stoppedEarly)
            XCTAssertEqual(result.filesDeleted, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.photo.path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.metadata.path).sorted(),
                           entries.sorted())
            for name in entries {
                XCTAssertEqual(try Data(contentsOf: fixture.metadata.appendingPathComponent(name)), Data(name.utf8))
            }
        }
    }

    func testFSEventsDirectoryMustBeRealAndContainOnlyRecognizedRegularFiles() async throws {
        let rootLink = try await fixture()
        try FileManager.default.createSymbolicLink(at: rootLink.metadata,
            withDestinationURL: rootLink.photo.deletingLastPathComponent())
        try await assertBlocked(rootLink, path: ".fseventsd")

        let rootFile = try await fixture()
        try rootFile.bytes.write(to: rootFile.metadata)
        try await assertBlocked(rootFile, path: ".fseventsd")

        for name in ["extra.JPG", "000001cbfa35142g", "000001cbfa35142"] {
            let fixture = try await fixture()
            try FileManager.default.createDirectory(at: fixture.metadata, withIntermediateDirectories: false)
            try fixture.bytes.write(to: fixture.metadata.appendingPathComponent(name))
            try await assertBlocked(fixture, path: ".fseventsd/" + name)
        }

        let entryLink = try await fixture()
        try FileManager.default.createDirectory(at: entryLink.metadata, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: entryLink.metadata.appendingPathComponent("fseventsd-uuid"),
                                                  withDestinationURL: entryLink.photo)
        try await assertBlocked(entryLink, path: ".fseventsd/fseventsd-uuid")

        let nested = try await fixture()
        try FileManager.default.createDirectory(at: nested.metadata.appendingPathComponent("no_log"),
                                                withIntermediateDirectories: true)
        try await assertBlocked(nested, path: ".fseventsd/no_log")
    }

    func testFinderTrashStillBlocksClear() async throws {
        let fixture = try await fixture()
        try FileManager.default.createDirectory(at: fixture.metadata, withIntermediateDirectories: false)
        let trash = fixture.card.appendingPathComponent(".Trashes")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        let unplannedPhoto = trash.appendingPathComponent("unplanned.JPG")
        try fixture.bytes.write(to: unplannedPhoto)
        try await assertBlocked(fixture, path: ".Trashes")
        XCTAssertEqual(try Data(contentsOf: unplannedPhoto), fixture.bytes)
    }

    func testManifestCannotClaimFSEventsDirectoryOrFiles() async throws {
        let fixture = try await fixture()
        let verified = try XCTUnwrap(fixture.plan.survivors.first)
        for path in [".fseventsd", ".fseventsd/fseventsd-uuid", ".FSEVENTSD/000000000000abcd"] {
            var record = fixture.record
            record.files.append(FileRecord(relPath: path, size: verified.size, mtime: verified.mtime,
                creationDate: nil, destRelPath: "backups/metadata", sourceHashHex: verified.sourceHashHex,
                state: .nasVerified))
            XCTAssertNil(ClearCardPlan(record: record))
        }
    }

    private func assertBlocked(_ fixture: Fixture, path: String, file: StaticString = #filePath,
                               line: UInt = #line) async throws {
        do {
            _ = try await fixture.source.prepare(plan: fixture.plan)
            XCTFail("Clear accepted unexpected content: \(path)", file: file, line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(path), "\(error)", file: file, line: line)
        }
        XCTAssertEqual(try Data(contentsOf: fixture.photo), fixture.bytes, file: file, line: line)
    }
}
