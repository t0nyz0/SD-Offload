import XCTest
import CryptoKit
@testable import OffloadCore
@testable import OffloadEngine

final class ClearCardTests: XCTestCase {
    private let missing = FileState.failed(.ioError(errno: ENOENT, stage: "open source"))
    private let sourceHash = String(repeating: "a", count: 64)
    private let mtime = Date(timeIntervalSince1970: 1_700_000_000)

    private func file(_ path: String, state: FileState, dest: String? = nil) -> FileRecord {
        FileRecord(relPath: path, size: 8, mtime: mtime, creationDate: nil,
                   destRelPath: dest ?? "saved/" + (path as NSString).lastPathComponent,
                   sourceHashHex: state.isWipeEligible ? sourceHash : nil, state: state)
    }

    private func record(_ files: [FileRecord]) -> SessionRecord {
        var record = SessionRecord(cardVolumeUUID: "disposable-card", cardVolumeName: "Test card",
            cardCapacityBytes: 100, nasMntFromName: "//fixture/backup",
            cardSessionToken: UUID().uuidString, state: .doneWipeBlocked, files: files,
            wipeReport: WipeReport(ran: false), endedAt: Date())
        record.nasRootPath = "/Volumes/Test NAS"
        record.stagingRootPath = "/tmp/test-staging"
        record.stats.filesPlanned = files.count
        return record
    }

    func testTwoMissingSourceFilesQualifyOnlyForExplicitAction() throws {
        let verified = file("DCIM/saved.JPG", state: .nasVerified)
        let duplicate = file("DCIM/duplicate.JPG", state: .skippedDuplicate)
        let failed = [file("DCIM/deleted 1.JPG", state: missing), file("DCIM/deleted 2.JPG", state: missing)]
        let original = record([verified] + failed + [duplicate])
        let plan = try XCTUnwrap(ClearCardPlan(record: original))
        XCTAssertEqual(plan.missingPaths.sorted(), failed.map(\.relPath).sorted())
        XCTAssertEqual(Set(plan.survivors.map(\.id)), Set([verified.id, duplicate.id]))
        XCTAssertFalse(original.canRetryWipe)

        let ordinary = WipeGate.evaluate(session: original, policy: .afterNASVerify,
            cardMount: .init(volumeUUID: original.cardVolumeUUID, rootPath: "/fixture/card", isReadOnly: false),
            nasHealth: .healthy, statOf: { path in
                WipeGate.LStatResult(isRegularFile: !path.hasSuffix("/DCIM"), isSymlink: false,
                                     isDirectory: path.hasSuffix("/DCIM"), size: 8, mtime: self.mtime)
            }, journalFlushed: true, cardTokenOnCard: original.cardSessionToken)
        XCTAssertFalse(ordinary.allowed)
        XCTAssertTrue(ordinary.deletions.isEmpty)
        XCTAssertEqual(ordinary.blockers, failed.map {
            .fileFailed($0.relPath, TransferFailure.ioError(errno: ENOENT, stage: "open source").summary)
        })
    }

    func testOtherFailuresCannotQualifyAlongsideAnAbsentSource() {
        let verified = file("DCIM/saved.JPG", state: .nasVerified)
        let absent = file("DCIM/missing.JPG", state: missing)
        let failures: [TransferFailure] = [
            .ioError(errno: ENOENT, stage: "open destination"),
            .ioError(errno: EACCES, stage: "open source"),
            .ioError(errno: ENOENT, stage: "read source"),
            .ioError(errno: EIO, stage: "read source"),
            .sourceMissing, .sourceChangedDuringCopy, .hashMismatch(stage: "destination"), .destinationUnwritable("read-only"),
            .nasUnavailable, .stagingFull, .cancelled,
        ]
        for failure in failures {
            let failed = file("DCIM/failed.JPG", state: .failed(failure))
            XCTAssertNil(ClearCardPlan(record: record([verified, absent, failed])), "\(failure)")
        }
    }

    func testRequiresAtLeastOneMissingFileAndOneVerifiedSurvivor() {
        let verified = file("DCIM/saved.JPG", state: .nasVerified)
        let absent = file("DCIM/missing.JPG", state: missing)
        for manifest in [[], [verified], [absent]] {
            XCTAssertNil(ClearCardPlan(record: record(manifest)))
        }
        let unsafeStates: [FileState] = [
            .pending, .copying, .staged, .stagedVerified, .uploading, .uploaded, .wiped,
        ]
        for state in unsafeStates {
            let unsafe = file("DCIM/unverified.JPG", state: state)
            XCTAssertNil(ClearCardPlan(record: record([verified, absent, unsafe])), "\(state)")
        }
        var invalid = verified
        invalid.sourceHashHex = nil
        XCTAssertNil(ClearCardPlan(record: record([invalid, absent])))
        invalid.sourceHashHex = ""
        XCTAssertNil(ClearCardPlan(record: record([invalid, absent])))
    }

    func testRejectsUnboundOrPreviouslyErasedSession() {
        let files = [file("DCIM/saved.JPG", state: .nasVerified), file("DCIM/missing.JPG", state: missing)]
        let states: [SessionState] = [.done, .failed, .transferring, .cancelled, .wiping]
        for state in states {
            var session = record(files)
            session.state = state
            XCTAssertNil(ClearCardPlan(record: session), "\(state)")
        }
        for token in [nil, ""] {
            var session = record(files)
            session.cardSessionToken = token
            XCTAssertNil(ClearCardPlan(record: session))
        }
        var session = record(files)
        session.wipeReport = nil
        XCTAssertNil(ClearCardPlan(record: session))
        session.wipeReport = WipeReport(ran: true)
        XCTAssertNil(ClearCardPlan(record: session))
    }

    func testRejectsRepeatedOrEscapingManifestPaths() {
        let verified = file("DCIM/saved.JPG", state: .nasVerified)
        let absent = file("DCIM/missing.JPG", state: missing)
        XCTAssertNil(ClearCardPlan(record: record([verified, absent, absent])))
        XCTAssertNil(ClearCardPlan(record: record([verified, file(verified.relPath, state: missing)])))
        for path in ["", "/DCIM/photo.JPG", "DCIM/../photo.JPG", "DCIM/./photo.JPG", "DCIM//photo.JPG"] {
            XCTAssertNil(ClearCardPlan(record: record([verified, file(path, state: missing)])), path)
            XCTAssertNil(ClearCardPlan(record: record([absent, file("DCIM/photo.JPG", state: .nasVerified, dest: path)])), path)
        }
    }

    private final class Insertion: @unchecked Sendable {
        private let lock = NSLock()
        private var current = true

        func isCurrent() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func invalidate() {
            lock.lock()
            defer { lock.unlock() }
            current = false
        }
    }

    private struct Fixture: Sendable {
        let card: URL
        let backups: [URL]
        let staging: URL
        let journal: Journal
        let record: SessionRecord
        let plan: ClearCardPlan
        let insertion: Insertion
        let source: ClearCardSource
        let bytes: Data

        var first: URL { card.appendingPathComponent("DCIM/first.JPG") }
        var second: URL { card.appendingPathComponent("DCIM/second.JPG") }
        var marker: URL { card.appendingPathComponent(Paths.cardSessionMarkerName) }
        var missing: URL { card.appendingPathComponent("DCIM/deleted 1.JPG") }
    }

    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("offload-clear-card-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }

        let card = root.appendingPathComponent("card", isDirectory: true)
        let backups = ["nas", "secondary"].map { root.appendingPathComponent($0, isDirectory: true) }
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        for dir in [card.appendingPathComponent("DCIM"), staging] + backups.map({ $0.appendingPathComponent("saved") }) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let bytes = Data("disposable verified bytes".utf8)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let files = try ["first.JPG", "second.JPG"].map { name in
            let path = "DCIM/" + name
            let dest = "saved/" + name
            let url = card.appendingPathComponent(path)
            try bytes.write(to: url)
            for backup in backups { try bytes.write(to: backup.appendingPathComponent(dest)) }
            let info = try XCTUnwrap(WipeGate.liveStat(url.path))
            return FileRecord(relPath: path, size: info.size, mtime: info.mtime, creationDate: nil,
                              destRelPath: dest, sourceHashHex: hash, state: .nasVerified)
        }
        try bytes.write(to: staging.appendingPathComponent("recovery.bin"))

        var session = record(files + [file("DCIM/deleted 1.JPG", state: missing), file("DCIM/deleted 2.JPG", state: missing)])
        session.nasRootPath = backups[0].path
        session.secondaryDestPath = backups[1].path
        session.stagingRootPath = staging.path
        let token = try XCTUnwrap(session.cardSessionToken)
        try Data(token.utf8).write(to: card.appendingPathComponent(Paths.cardSessionMarkerName))
        let journal = Journal(directory: root.appendingPathComponent("journal"), historyDir: root.appendingPathComponent("history"))
        try await journal.begin(session)
        try await journal.complete(session.id)
        let history = await journal.historySession(id: session.id)
        let saved = try XCTUnwrap(history)
        try await journal.beginCardClear(saved)
        let insertion = Insertion()
        let source = try ClearCardSource(cardRoot: card.path, token: token, isCurrent: { insertion.isCurrent() })
        return Fixture(card: card, backups: backups, staging: staging, journal: journal, record: saved,
                       plan: try XCTUnwrap(ClearCardPlan(record: saved)), insertion: insertion, source: source, bytes: bytes)
    }

    func testExplicitEraseDeletesOnlyVerifiedSurvivorsAndPreservesRecovery() async throws {
        let fixture = try await fixture()
        for backup in fixture.backups {
            try await DestinationVerifier.verify(files: fixture.plan.survivors, root: backup.path)
        }
        let deletions = try await fixture.source.prepare(plan: fixture.plan)
        XCTAssertEqual(Set(deletions.map(\.relativePath)), Set(["DCIM/first.JPG", "DCIM/second.JPG"]))
        let result = try await fixture.source.execute(plan: fixture.plan, deletions: deletions,
                                                      journal: fixture.journal, sessionID: fixture.record.id)
        XCTAssertNil(result.stoppedEarly)
        XCTAssertEqual(result.filesDeleted, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.second.path))
        for backup in fixture.backups {
            for file in fixture.plan.survivors {
                XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent(file.destRelPath)), fixture.bytes)
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.staging.path), ["recovery.bin"])
        XCTAssertEqual(try Data(contentsOf: fixture.staging.appendingPathComponent("recovery.bin")), fixture.bytes)
        let updated = await fixture.journal.session(id: fixture.record.id)
        XCTAssertEqual(updated?.files.map(\.state), [.wiped, .wiped, missing, missing])
    }

    func testUnexpectedContentOrReappearedFailureBlocksAnyErase() async throws {
        for name in ["DCIM/deleted 1.JPG", "DCIM/new.JPG", "unplanned.txt", ".unplanned"] {
            let fixture = try await fixture()
            let unexpected = fixture.card.appendingPathComponent(name)
            try fixture.bytes.write(to: unexpected)
            await assertPreparationBlocked(fixture)
            try assertPreserved(fixture)
            XCTAssertEqual(try Data(contentsOf: unexpected), fixture.bytes)
        }
    }

    func testSourceOrDestinationChecksumChangeBlocksBeforeAnyErase() async throws {
        let fixture = try await fixture()
        var original = stat()
        let fd = open(fixture.second.path, O_WRONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let changed = Data(repeating: 1, count: fixture.bytes.count)
        XCTAssertEqual(fstat(fd, &original), 0)
        changed.withUnsafeBytes { XCTAssertEqual(write(fd, $0.baseAddress, $0.count), $0.count) }
        var times = [original.st_atimespec, original.st_mtimespec]
        XCTAssertEqual(futimens(fd, &times), 0)
        await assertPreparationBlocked(fixture)
        XCTAssertEqual(try Data(contentsOf: fixture.first), fixture.bytes)
        XCTAssertEqual(try Data(contentsOf: fixture.second), changed)

        for backup in fixture.backups {
            let verifiedBefore = backup.appendingPathComponent("saved/second.JPG")
            try changed.write(to: verifiedBefore)
            do {
                try await DestinationVerifier.verify(files: fixture.plan.survivors, root: backup.path)
                XCTFail("Same-size corrupt backup passed verification")
            } catch let error as OffloadError {
                guard case .hashMismatch = error.failure else { return XCTFail("Unexpected failure: \(error)") }
            }
        }
    }

    func testSymlinkToBackupCannotBecomeAnErasureTarget() async throws {
        let fixture = try await fixture()
        let target = fixture.backups[0].appendingPathComponent("saved/second.JPG")
        try FileManager.default.removeItem(at: fixture.second)
        try FileManager.default.createSymbolicLink(at: fixture.second, withDestinationURL: target)
        await assertPreparationBlocked(fixture)
        XCTAssertEqual(try Data(contentsOf: fixture.first), fixture.bytes)
        XCTAssertEqual(try Data(contentsOf: target), fixture.bytes)
    }

    func testInsertionIdentityTokenAndInventoryAreRecheckedWhenErasureBegins() async throws {
        let changes: [(Fixture) throws -> Void] = [
            { $0.insertion.invalidate() },
            { try Data(UUID().uuidString.utf8).write(to: $0.marker) },
            { try $0.bytes.write(to: $0.missing) },
        ]
        for change in changes {
            let fixture = try await fixture()
            let deletions = try await fixture.source.prepare(plan: fixture.plan)
            try change(fixture)
            do {
                let result = try await fixture.source.execute(plan: fixture.plan, deletions: deletions,
                                                              journal: fixture.journal, sessionID: fixture.record.id)
                XCTAssertEqual(result.filesDeleted, 0)
                XCTAssertNotNil(result.stoppedEarly)
            } catch {
                // A refusal before the first claim is also a valid outcome.
            }
            try assertPreserved(fixture)
        }
    }

    func testInterruptedClearIsNeverAdoptedAsAnIncompleteTransfer() async throws {
        let fixture = try await fixture()
        let root = fixture.card.deletingLastPathComponent()
        let reopened = Journal(directory: root.appendingPathComponent("journal"),
                               historyDir: root.appendingPathComponent("history"))
        let incomplete = await reopened.openIncompleteSession(cardUUID: fixture.record.cardVolumeUUID)
        XCTAssertNil(incomplete)
        let records = await reopened.stagingCleanupRecords()
        let checkpoint = try XCTUnwrap(records.first { $0.id == fixture.record.id })
        XCTAssertEqual(checkpoint.state, .doneWipeBlocked)
        XCTAssertEqual(checkpoint.files, fixture.record.files)
        XCTAssertEqual(checkpoint.wipeReport?.ran, true)
        XCTAssertEqual(checkpoint.wipeReport?.manuallyClearedAfterSourceLoss, true)
        XCTAssertNil(checkpoint.wipeReport?.finishedAt)
        XCTAssertNil(ClearCardPlan(record: checkpoint))

        let history = await reopened.historySession(id: fixture.record.id)
        XCTAssertEqual(history, checkpoint)
        do {
            try await reopened.beginCardClear(fixture.record)
            XCTFail("Stale approval reopened an interrupted clear")
        } catch { }
        try assertPreserved(fixture)
    }

    func testOldWipeReportWithoutManualClearFieldStillDecodes() throws {
        let oldReport = Data(#"{"ran":false,"filesDeleted":0,"blockers":[]}"#.utf8)
        let report = try JSONDecoder().decode(WipeReport.self, from: oldReport)
        XCTAssertFalse(report.ran)
        XCTAssertNil(report.manuallyClearedAfterSourceLoss)
    }

    func testCancellationDuringErasePreservesRemainingSourceAndEveryBackup() async throws {
        let fixture = try await fixture()
        let deletions = try await fixture.source.prepare(plan: fixture.plan)
        let task = Task {
            try await fixture.source.execute(plan: fixture.plan, deletions: deletions,
                journal: fixture.journal, sessionID: fixture.record.id, onProgress: { _, _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                })
        }
        let result = try await task.value
        XCTAssertEqual(result.filesDeleted, 1)
        XCTAssertNotNil(result.stoppedEarly)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.first.path))
        XCTAssertEqual(try Data(contentsOf: fixture.second), fixture.bytes)
        for backup in fixture.backups {
            for file in fixture.plan.survivors {
                XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent(file.destRelPath)), fixture.bytes)
            }
        }
        XCTAssertEqual(try Data(contentsOf: fixture.staging.appendingPathComponent("recovery.bin")), fixture.bytes)
    }

    func testBackupReplacementAfterReadbackStopsEraseAndRestoresClaim() async throws {
        let fixture = try await fixture()
        let (record, config, card) = try destinationConfig(fixture)
        // The disposable directory tree occupies one filesystem. Provide a
        // synthetic source device number to exercise the independent backup path.
        let destinations = try ClearCardDestinations(record: record, config: config, card: card,
                                                    sourceDevice: ~fixture.source.device)
        let deletions = try await fixture.source.prepare(plan: fixture.plan)
        let copies = try await destinations.verify(files: fixture.plan.survivors, tracker: VerificationTracker())
        let backup = fixture.backups[1].appendingPathComponent("saved/first.JPG")
        try Data(repeating: 7, count: fixture.bytes.count).write(to: backup, options: .atomic)
        XCTAssertThrowsError(try copies.validate())
        let result = try await fixture.source.execute(plan: fixture.plan, deletions: deletions,
            journal: fixture.journal, sessionID: record.id, validateBackup: { id in try copies.validate(fileID: id) })
        XCTAssertEqual(result.filesDeleted, 0)
        XCTAssertNotNil(result.stoppedEarly)
        try assertPreserved(fixture)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.first.deletingLastPathComponent().path)),
                       Set(["first.JPG", "second.JPG"]))
    }

    func testHardlinkedBackupFilesBlockVerification() async throws {
        let fixture = try await fixture()
        let (record, config, card) = try destinationConfig(fixture)
        let destinations = try ClearCardDestinations(record: record, config: config, card: card,
                                                    sourceDevice: ~fixture.source.device)
        let path = "saved/first.JPG"
        let primary = fixture.backups[0].appendingPathComponent(path)
        let secondary = fixture.backups[1].appendingPathComponent(path)
        try FileManager.default.removeItem(at: secondary)
        try FileManager.default.linkItem(at: primary, to: secondary)

        do {
            _ = try await destinations.verify(files: fixture.plan.survivors, tracker: VerificationTracker())
            XCTFail("Two hard links to the same backup passed verification")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("refer to the same file"))
        }
        try assertPreserved(fixture)
        XCTAssertEqual(try Data(contentsOf: primary), fixture.bytes)
        XCTAssertEqual(try Data(contentsOf: secondary), fixture.bytes)
    }

    func testDestinationVerificationAllowsDeduplicatedPathsWithinSeparateBackups() async throws {
        let fixture = try await fixture()
        let (record, config, card) = try destinationConfig(fixture)
        let destinations = try ClearCardDestinations(record: record, config: config, card: card,
                                                    sourceDevice: ~fixture.source.device)
        var files = fixture.plan.survivors
        files[1].destRelPath = files[0].destRelPath
        files[1].state = .skippedDuplicate

        let copies = try await destinations.verify(files: files, tracker: VerificationTracker())
        try copies.validate()
        for file in files {
            try copies.validate(fileID: file.id)
        }
    }

    func testDestinationScopesRejectSourceDeviceAndPrimaryAliases() async throws {
        let fixture = try await fixture()
        let (baseRecord, baseConfig, card) = try destinationConfig(fixture)
        var record = baseRecord
        var config = baseConfig
        XCTAssertThrowsError(try ClearCardDestinations(record: record, config: config, card: card,
                                                       sourceDevice: fixture.source.device))

        let alias = fixture.card.deletingLastPathComponent().appendingPathComponent("backup-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.backups[0])
        config.secondaryDestPath = alias.path
        XCTAssertThrowsError(try ClearCardDestinations(record: record, config: config, card: card,
                                                       sourceDevice: ~fixture.source.device))
        record.secondaryDestPath = alias.path
        XCTAssertThrowsError(try ClearCardDestinations(record: record, config: config, card: card,
                                                       sourceDevice: ~fixture.source.device))
        try assertPreserved(fixture)
    }

    private func destinationConfig(_ fixture: Fixture) throws -> (SessionRecord, AppConfig, CardInfo) {
        var record = fixture.record
        record.nasMntFromName = nil
        var config = AppConfig()
        config.testAllowLocalNAS = true
        config.nasRootPath = try XCTUnwrap(record.nasRootPath)
        config.secondaryDestPath = try XCTUnwrap(record.secondaryDestPath)
        config.stagingRootPath = try XCTUnwrap(record.stagingRootPath)
        let card = CardInfo(volumeUUID: record.cardVolumeUUID, bsdName: "disposable-fixture",
            mountPath: fixture.card.path, volumeName: record.cardVolumeName, capacityBytes: 100,
            freeBytes: 50, hasMediaRoot: true)
        return (record, config, card)
    }

    func testLateUnexpectedContentIsPreservedAndBlocksClearSuccess() async throws {
        let fixture = try await fixture()
        let late = fixture.card.appendingPathComponent("DCIM/late.JPG")
        let deletions = try await fixture.source.prepare(plan: fixture.plan)
        let result = try await fixture.source.execute(plan: fixture.plan, deletions: deletions,
            journal: fixture.journal, sessionID: fixture.record.id, onProgress: { cleared, total in
                if cleared == total { try? fixture.bytes.write(to: late) }
            })
        XCTAssertEqual(result.filesDeleted, 2)
        XCTAssertNotNil(result.stoppedEarly)
        XCTAssertEqual(try Data(contentsOf: late), fixture.bytes)
    }

    private func assertPreparationBlocked(_ fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await fixture.source.prepare(plan: fixture.plan)
            XCTFail("Unsafe card passed erasure preflight", file: file, line: line)
        } catch { }
    }

    private func assertPreserved(_ fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) throws {
        for url in [fixture.first, fixture.second] {
            XCTAssertEqual(try Data(contentsOf: url), fixture.bytes, file: file, line: line)
        }
    }
}
