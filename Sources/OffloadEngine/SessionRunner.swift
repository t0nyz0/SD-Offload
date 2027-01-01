import Foundation
import OffloadCore

/// One ingest session, end to end:
///
///   card ──[hop1 ×1]──▶ verifyQueue ──[verify ×2]──▶ uploadQueue ──[hop2 ×3]──▶ NAS
///          8 MiB chunks   SSD read-back              write+flush+rename+read-back
///          inline SHA-256 (F_NOCACHE)                 verify vs the SD-read hash
///
/// Wall-clock ≈ max(SD read, NAS write): every stage runs concurrently on a
/// different resource, and a file enters hop 2 the moment it staging-verifies.
/// Backpressure is byte-based (StagingBudget). The card is wiped only when the
/// WipeGate approves — strict all-or-nothing.
public actor SessionRunner {
    public let sessionID: UUID
    public let card: CardInfo
    public nonisolated let wipeOnly: Bool
    let config: AppConfig
    let journal: Journal
    let staging: StagingStore
    let deletionStore: DestinationDeletionStore
    let nas: NASLocator
    let cardWatcher: CardWatcher
    let emit: @Sendable (EngineEvent) -> Void
    let meter = SpeedMeter()
    let pauseGate = Gate()
    let budget: StagingBudget

    private var copyQueue = AsyncQueue<FileRecord>()
    private let verifyQueue = AsyncQueue<FileRecord>()
    private let uploadQueue = AsyncQueue<FileRecord>()

    private var totalFiles = 0
    private var settledFiles = 0
    private var hop1TotalBytes: Int64 = 0
    private var hop1BaseBytes: Int64 = 0      // past hop 1 at start (resume)
    private var hop2BaseBytes: Int64 = 0
    private var currentFileName: String?
    private var hop1Tasks: [Task<Void, Never>] = []
    private var otherTasks: [Task<Void, Never>] = []
    private var samplerTask: Task<Void, Never>?
    private var finalVerificationTask: Task<[[UUID: DestinationVerifier.Proof]], Error>?
    private nonisolated let verification = VerificationTracker()
    private nonisolated let nasActivity = NASActivityTracker()
    private var allSettledContinuation: CheckedContinuation<Void, Never>?
    private var finishingTransfer = false
    private var applyingReinsert = false
    private var wipeConsentContinuation: CheckedContinuation<Bool, Never>?
    private var wipeCountdownContinuation: CheckedContinuation<Bool, Never>?
    private var wipeCountdownTask: Task<Void, Never>?
    private var wipeCountdownRemaining = 0
    private var wipeCountdownGeneration = 0
    private var lastErasureUpdate: (count: Int, time: ContinuousClock.Instant)?
    private var power: PowerAssertion?
    private var cardPresent = true
    private var cardRemovalGeneration = 0
    private var cardDevice: String
    private var userPaused = false
    private var cancelled = false
    private var wipeCancelled = false
    private var isWipeRetry = false
    private var wipePhase: EnginePhase = .verifyingDestination
    private var stateBeforeCardLoss: SessionState?
    private var waitingForNAS = false
    private var sessionStartedAt = Date()
    // Creates each NAS date dir once per session (photos cluster in 1–3 dirs),
    // so we don't pay a createDirectory SMB round-trip per file. It's a separate
    // actor because the hop2 workers (and uploadOne) are nonisolated and run
    // concurrently; creating inside its critical section stops a second worker
    // writing into a dir the first hasn't created yet.
    private let nasDirCache = NASDirCache()

    public init(sessionID: UUID, card: CardInfo, config: AppConfig, journal: Journal,
                staging: StagingStore, nas: NASLocator, cardWatcher: CardWatcher, wipeOnly: Bool = false,
                deletionStore: DestinationDeletionStore? = nil,
                emit: @escaping @Sendable (EngineEvent) -> Void) {
        self.sessionID = sessionID
        self.card = card
        self.cardDevice = card.bsdName
        self.wipeOnly = wipeOnly
        self.config = config
        self.journal = journal
        self.staging = staging
        self.deletionStore = deletionStore ?? .forConfig(config)
        self.nas = nas
        self.cardWatcher = cardWatcher
        self.emit = emit
        self.budget = StagingBudget(stagingPath: config.stagingRootPath,
                                    capBytes: config.stagingBudgetCapBytes,
                                    headroomBytes: config.stagingHeadroomBytes)
    }

    // MARK: - Lifecycle

    /// Reuse the verified manifest without scanning, staging, uploading, or
    /// backfilling destinations. All normal final destination and source checks
    /// still run; missing/changed backups block erasure instead of being copied.
    public func runWipeRetry() async {
        guard let record = await journal.session(id: sessionID), record.canRetryWipe else {
            emit(.attention(AttentionItem(severity: .error, title: "Cannot retry erasure",
                detail: "The saved transfer is not fully verified. Your card was left untouched.")))
            return
        }
        isWipeRetry = true
        sessionStartedAt = Date()
        power = PowerAssertion(reason: "Retrying erasure of \(card.volumeName)")
        defer { power?.end(); samplerTask?.cancel() }
        totalFiles = record.files.count
        settledFiles = totalFiles
        hop1TotalBytes = record.files.reduce(0) { $0 + $1.size }
        hop1BaseBytes = hop1TotalBytes
        hop2BaseBytes = hop1TotalBytes
        verification.reset(files: record.files, label: "Checking saved NAS copies", acceptingRecorded: true)
        startSampler()
        await wrapUp()
    }

    public func run() async {
        guard let record = await journal.session(id: sessionID) else { return }
        sessionStartedAt = Date()
        power = PowerAssertion(reason: "Offloading \(card.volumeName)")
        defer { power?.end() }

        verification.reset(files: record.files, label: "Checking NAS copies", acceptingRecorded: true)
        totalFiles = record.files.count
        hop1TotalBytes = record.files.reduce(0) { $0 + $1.size }
        for file in record.files {
            if file.state.isPastStaging { hop1BaseBytes += file.size }
            if file.state.isWipeEligible { hop2BaseBytes += file.size }
        }

        await markPhase("transfer")
        await journal.setSessionState(.transferring, in: sessionID)
        emit(.phase(.transferring))

        // Preload queues by journal state (fresh session: everything pending).
        for file in record.files {
            switch file.state {
            case .pending:
                await copyQueue.send(file)
            case .staged:
                await verifyQueue.send(file)
            case .stagedVerified, .uploaded:
                await uploadQueue.send(file)
            case .nasVerified, .skippedDuplicate, .wiped, .failed:
                settledFiles += 1
            case .copying, .uploading:
                // Normally the journal remaps these before the runner starts.
                var recovered = file
                recovered.state = FileState.crashRemap(file.state)
                await journal.transition(file: file.id, to: recovered.state, in: sessionID)
                if recovered.state == .pending { await copyQueue.send(recovered) }
                else { await uploadQueue.send(recovered) }
            }
        }

        // Resume safety: if a second destination is configured now, backfill it for
        // every already-verified file BEFORE the wipe gate can run — closes the gap
        // where the second drive was enabled after files were NAS-verified in a
        // prior (interrupted) run. No-op on a fresh session (nothing is verified yet)
        // and cheap for files already mirrored (an uncached read-back only).
        startSampler()
        await reconcileSecondaries(record: record)
        if settledFiles < totalFiles {
            if cardPresent { spawnHop1Workers() }
            spawnPipelineWorkers()
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                allSettledContinuation = cont
            }
        }
        finishingTransfer = true
        await stopWorkers()

        await markPhaseEnd("transfer")
        await wrapUp()
        samplerTask?.cancel()
    }

    private func spawnHop1Workers() {
        for _ in 0..<max(1, config.hop1Workers) {
            hop1Tasks.append(Task { await self.hop1Worker() })
        }
    }

    private func spawnPipelineWorkers() {
        for _ in 0..<2 {
            otherTasks.append(Task { await self.verifyWorker() })
        }
        for _ in 0..<max(1, config.hop2Workers) {
            otherTasks.append(Task { await self.hop2Worker() })
        }
    }

    private func stopWorkers() async {
        let tasks = hop1Tasks + otherTasks
        for task in tasks { task.cancel() }
        hop1Tasks.removeAll(); otherTasks.removeAll()
        for task in tasks { await task.value }
    }

    private func settle() {
        settledFiles += 1
        finishTransferIfSettled()
    }

    private func finishTransferIfSettled() {
        guard !applyingReinsert, settledFiles >= totalFiles, let continuation = allSettledContinuation else { return }
        finishingTransfer = true
        allSettledContinuation = nil
        continuation.resume()
    }

    private func setCurrentFile(_ name: String?) { currentFileName = name }

    // MARK: - Hop 1: card → staging

    private nonisolated func hop1Worker() async {
        while let queued = await copyQueue.receive() {
            await pauseGate.whenOpen()
            if Task.isCancelled { return }
            guard let file = await journal.beginCopy(file: queued.id, in: sessionID) else { continue }
            do {
                try await stageOne(file)
            } catch is CancellationError {
                // Cancelled mid-file (user cancel or card gone): partial is
                // already unlinked by ChunkedIO; roll the state back.
                await journal.transition(file: file.id, to: .pending, in: sessionID)
                await budget.release(file.id)
                return
            } catch {
                await budget.release(file.id)
                await handleHop1Error(file, error)
            }
        }
    }

    private nonisolated func stageOne(_ file: FileRecord) async throws {
        let started = Date()
        try await budget.reserve(file.id, file.size) { [emit] in
            emit(.attention(AttentionItem(severity: .warning, title: "Waiting for local staging space",
                                          detail: "Free space on the staging drive. The transfer will recheck automatically; recovery copies and the card are retained.")))
        }
        try Task.checkCancellation()
        await setCurrentFile(file.fileName)

        let src = URL(fileURLWithPath: card.mountPath).appendingPathComponent(file.relPath)
        try staging.ensureSessionDir(sessionID)
        let partial = staging.partialURL(session: sessionID, file: file)
        let stagedURL = staging.stagedURL(session: sessionID, file: file)

        var options = ChunkedIO.CopyOptions()
        // Staging durability is only safety-critical when the card is wiped
        // before the NAS leg (staged copy becomes the only copy).
        options.fullFsync = (config.wipePolicy == .afterStagingVerify)

        let meter = self.meter
        let result = try await ChunkedIO.copyAndHash(from: src, to: partial, options: options,
                                                     gate: pauseGate, progress: { meter.addBytes($0, stage: .sdRead) })
        guard result.bytes == file.size else {
            try? FileManager.default.removeItem(at: partial)
            throw OffloadError(.sourceChangedDuringCopy)
        }
        guard rename(partial.path, stagedURL.path) == 0 else {
            let err = errno
            try? FileManager.default.removeItem(at: partial)
            throw OffloadError.posix(err, stage: "rename staged")
        }

        await journal.setSourceHash(file: file.id, hex: result.sha256Hex, in: sessionID)
        await journal.transition(file: file.id, to: .staged, in: sessionID)
        meter.fileCompleted(stage: .sdRead, wall: Date().timeIntervalSince(started), size: file.size)

        var updated = file
        updated.sourceHashHex = result.sha256Hex
        updated.state = .staged
        await verifyQueue.send(updated)
    }

    private func handleHop1Error(_ file: FileRecord, _ error: Error) async {
        let failure = (error as? OffloadError)?.failure ?? .internalError("\(error)")

        if case .ioError(let err, _) = failure, RetryPolicy.isSourceGone(err), !cardPresent {
            // Card was yanked: roll back and wait for re-insert (the controller
            // re-scans and calls cardReturned).
            await journal.transition(file: file.id, to: .pending, in: sessionID)
            return
        }

        let attempts = file.attempts + 1
        await journal.bumpAttempts(file: file.id, in: sessionID)

        var retryable = false
        if case .ioError(let err, _) = failure { retryable = RetryPolicy.isTransient(err) }
        if case .sourceChangedDuringCopy = failure { retryable = attempts < 2 }

        if retryable && attempts < RetryPolicy.maxAttempts {
            await journal.transition(file: file.id, to: .pending, in: sessionID)
            try? await Task.sleep(for: .seconds(RetryPolicy.backoffSeconds(attempt: attempts)))
            var updated = file
            updated.attempts = attempts
            updated.state = .pending
            await copyQueue.send(updated)
        } else {
            await journal.transition(file: file.id, to: .failed(failure), in: sessionID)
            emit(.attention(AttentionItem(severity: .warning,
                                          title: "Couldn't copy \(file.fileName)",
                                          detail: failure.summary)))
            settle()
        }
    }

    // MARK: - Staging verify

    private nonisolated func verifyWorker() async {
        while let file = await verifyQueue.receive() {
            await pauseGate.whenOpen()
            if Task.isCancelled { return }
            let stagedURL = staging.stagedURL(session: sessionID, file: file)
            do {
                let meter = self.meter
                let hash = try await ChunkedIO.hashFile(stagedURL, noCache: true, gate: pauseGate) {
                    meter.addBytes($0, stage: .stagingVerify)
                }
                if let source = file.sourceHashHex, hash == source {
                    await journal.transition(file: file.id, to: .stagedVerified, in: sessionID)
                    meter.fileCompleted(stage: .stagingVerify, wall: 0, size: file.size)
                    var updated = file
                    updated.state = .stagedVerified
                    await uploadQueue.send(updated)
                } else {
                    // Staged bytes don't match what we read from the card —
                    // purge and re-copy (attempts guard applies).
                    staging.purgeFile(session: sessionID, file: file)
                    await budget.release(file.id)
                    await journal.transition(file: file.id, to: .pending, in: sessionID)
                    await handleVerifyMismatch(file, stage: "staging verification")
                }
            } catch is CancellationError {
                return
            } catch {
                staging.purgeFile(session: sessionID, file: file)
                await budget.release(file.id)
                await journal.transition(file: file.id, to: .pending, in: sessionID)
                await handleVerifyMismatch(file, stage: "staging verification")
            }
        }
    }

    private func handleVerifyMismatch(_ file: FileRecord, stage: String) async {
        let attempts = file.attempts + 1
        await journal.bumpAttempts(file: file.id, in: sessionID)
        if attempts < RetryPolicy.maxAttempts {
            var updated = file
            updated.attempts = attempts
            updated.state = .pending
            await copyQueue.send(updated)
        } else {
            await journal.transition(file: file.id, to: .failed(.hashMismatch(stage: stage)), in: sessionID)
            emit(.attention(AttentionItem(severity: .error,
                                          title: "Checksum mismatch: \(file.fileName)",
                                          detail: "Re-copies kept failing \(stage). The card will NOT be wiped.")))
            settle()
        }
    }

    // MARK: - Hop 2: staging → NAS

    private nonisolated func hop2Worker() async {
        while let file = await uploadQueue.receive() {
            await pauseGate.whenOpen()
            if Task.isCancelled { return }
            do {
                try await uploadOne(file)
            } catch let suppressed as DestinationDeletionStore.Suppressed {
                if await settleRecoveredDestination(file, relativePath: suppressed.relativePath) { continue }
                await journal.transition(file: file.id,
                    to: .failed(.destinationUnwritable("Previously verified or intentionally deleted destination was left absent: \(suppressed.relativePath). The card and untransferred staging copy were preserved.")), in: sessionID)
                emit(.attention(AttentionItem(severity: .warning, title: "Deleted destination left untouched",
                    detail: "SD Offload will not automatically restore \(suppressed.relativePath). Your card has NOT been wiped.")))
                // Retained recovery is no longer in flight. Real free-space
                // headroom still bounds subsequent copies.
                await budget.release(file.id)
                await settle()
            } catch is CancellationError {
                if file.state == .stagedVerified {
                    // roll back a possible in-flight .uploading mark
                    await journal.transition(file: file.id, to: .stagedVerified, in: sessionID)
                }
                return
            } catch {
                await handleHop2Error(file, error)
            }
        }
    }

    private nonisolated func uploadOne(_ file: FileRecord) async throws {
        nasActivity.set(file.id, "Waiting for NAS file information")
        defer { nasActivity.set(file.id, nil) }
        guard let sourceHash = file.sourceHashHex else {
            // Should not happen (hash is a milestone flush) — recover by re-copy.
            await budget.release(file.id)   // free this file's reservation; stageOne re-reserves
            await journal.transition(file: file.id, to: .pending, in: sessionID)
            await copyQueue.send(FileRecord(id: file.id, relPath: file.relPath, size: file.size,
                                            mtime: file.mtime, creationDate: file.creationDate,
                                            captureDate: file.captureDate, destRelPath: file.destRelPath,
                                            state: .pending, attempts: file.attempts, stateChangedAt: Date()))
            return
        }

        let nasRoot = try await waitForHealthyNAS()
        let started = Date()
        let stagedURL = staging.stagedURL(session: sessionID, file: file)
        var destRelPath = file.destRelPath
        var destURL = nasRoot.appendingPathComponent(destRelPath)
        let fm = FileManager.default
        var withheldPath: String?
        defer { if let withheldPath { LibraryBrowser.finishWriting(withheldPath) } }

        // A healthy share with a missing previously verified file can represent
        // a deliberate Finder/NAS deletion. Recovery must surface it, not write
        // the photo back. Explicit in-app deletion intent also covers crashes
        // between Trash and journal/history persistence.
        try await requireDestinationNotDeleted(file, relativePath: destRelPath)

        if file.state != .uploaded {
            await journal.transition(file: file.id, to: .uploading, in: sessionID)
            try await nasDirCache.ensure(destURL.deletingLastPathComponent())

            // Destination collision: same size ⇒ hash the existing NAS file
            // (that read IS a verify pass); equal ⇒ hash-proven duplicate.
            // Uncached: a match here marks the file skippedDuplicate → wipe-
            // eligible, so it must read the server's real bytes, not our cache.
            if fm.fileExists(atPath: destURL.path) {
                let existingSize = (try? destURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
                if existingSize == file.size {
                    let meter = self.meter
                    nasActivity.set(file.id, nil)
                    verification.begin(file)
                    let existingHash: String
                    do {
                        existingHash = try await ChunkedIO.hashFile(destURL, noCache: true, gate: pauseGate) { [verification] in
                            meter.addBytes($0, stage: .nasVerify)
                            verification.add($0, file: file.id)
                        }
                        verification.finish(file, verified: existingHash == sourceHash)
                    } catch {
                        verification.finish(file, verified: false)
                        throw error
                    }
                    if existingHash == sourceHash {
                        // Already on the NAS — still mirror to the second drive
                        // before the file counts as safe.
                        do { try await copyToSecondary(file, from: stagedURL, sourceHash: sourceHash, destRelPath: destRelPath) }
                        catch { await handleSecondaryFailure(file, error); return }
                        verification.finish(file, verified: true)
                        await journal.transition(file: file.id, to: .skippedDuplicate, in: sessionID)
                        await finishFile(file, committedTo: destURL)
                        return
                    }
                }
                // Different content — find a free " (n)" name.
                var attempt = 2
                let base = file.destRelPath
                repeat {
                    destRelPath = CollisionPolicy.suffixed(base, attempt: attempt)
                    destURL = nasRoot.appendingPathComponent(destRelPath)
                    attempt += 1
                } while fm.fileExists(atPath: destURL.path)
                await journal.setDestRelPath(file: file.id, rel: destRelPath, in: sessionID)
            }

            // Data-fork-only write via a hidden partial, then atomic rename.
            let partialURL = destURL.deletingLastPathComponent()
                .appendingPathComponent(".offload-\(file.id.uuidString).partial")
            // SMB rejects RENAME_EXCL. Exclusive creation provides the same
            // no-replacement guarantee without re-uploading a completed partial.
            let direct = DestinationWriter.requiresExclusiveCreate(at: nasRoot)
            let writeURL = direct ? destURL : partialURL
            var options = ChunkedIO.CopyOptions()
            options.exclusiveCreate = direct
            options.preallocate = false   // smbfs returns ENOTSUP; skip the wasted fcntl per file
            let meter = self.meter
            try await requireDestinationNotDeleted(file, relativePath: destRelPath)
            LibraryBrowser.startWriting(destURL.path)
            withheldPath = destURL.path
            let result = try await ChunkedIO.copyAndHash(from: stagedURL, to: writeURL, options: options,
                                                         gate: pauseGate, phase: { [nasActivity] in nasActivity.copyPhase($0, file: file.id) }) { meter.addBytes($0, stage: .nasWrite) }
            // Bonus integrity: the bytes we just read from staging must still
            // hash to the SD-read hash. Staging rot ⇒ re-copy from the card.
            guard result.sha256Hex == sourceHash else {
                try? fm.removeItem(at: writeURL)
                staging.purgeFile(session: sessionID, file: file)
                await budget.release(file.id)
                await journal.transition(file: file.id, to: .pending, in: sessionID)
                await handleVerifyMismatch(file, stage: "staging re-read")
                return
            }
            if !direct {
                do { try await requireDestinationNotDeleted(file, relativePath: destRelPath) }
                catch {
                    try? fm.removeItem(at: partialURL)
                    throw error
                }
            }
            if !direct, renamex_np(partialURL.path, destURL.path, UInt32(RENAME_EXCL)) != 0 {
                let err = errno
                try? fm.removeItem(at: partialURL)
                throw OffloadError.posix(err, stage: "rename on NAS")
            }
            var values = URLResourceValues()
            values.contentModificationDate = file.mtime
            var mutableURL = destURL
            try? mutableURL.setResourceValues(values)

            await journal.transition(file: file.id, to: .uploaded, in: sessionID)
            meter.fileCompleted(stage: .nasWrite, wall: Date().timeIntervalSince(started), size: file.size)
        } else {
            destURL = nasRoot.appendingPathComponent(file.destRelPath)
        }

        // END-TO-END verify: read the uploaded file back and compare against the
        // ORIGINAL SD-read hash. This read is ALWAYS uncached (F_NOCACHE). fsync
        // flushes our dirty pages to the server, but it does NOT invalidate the
        // client read cache — a cached read here would re-hash the very bytes we
        // just wrote out of the SMB/OS page cache, "verifying" our own memory
        // instead of the server's stored copy. Since this verdict gates wiping
        // the card, it must be a genuine server read-back. (Uncached is the
        // correct, sufficient mechanism over smbfs; deeper on-platter durability
        // isn't reachable there — F_FULLFSYNC is ENOTSUP.)
        let verifyStarted = Date()
        let meter = self.meter
        nasActivity.set(file.id, nil)
        verification.begin(file)
        var verified = false
        defer { verification.finish(file, verified: verified) }
        let nasHash: String
        do {
            nasHash = try await ChunkedIO.hashFile(destURL, noCache: true, gate: pauseGate) { [verification] in
                meter.addBytes($0, stage: .nasVerify)
                verification.add($0, file: file.id)
            }
        } catch let error as OffloadError {
            if case .ioError(let code, let stage) = error.failure, code == ENOENT, stage == "open for verify",
               await settleRecoveredDestination(file, relativePath: destRelPath) {
                verified = true
                return
            }
            throw error
        }
        verified = nasHash == sourceHash
        if nasHash == sourceHash {
            meter.fileCompleted(stage: .nasVerify, wall: Date().timeIntervalSince(verifyStarted), size: file.size)
            // Mirror to the second drive and read it back BEFORE the file becomes
            // wipe-eligible — so the card is never the last copy standing.
            do { try await copyToSecondary(file, from: stagedURL, sourceHash: sourceHash, destRelPath: destRelPath) }
            catch { await handleSecondaryFailure(file, error); return }
            await journal.transition(file: file.id, to: .nasVerified, in: sessionID)
            if let withheldPath { LibraryBrowser.finishWriting(withheldPath) }
            withheldPath = nil
            await finishFile(file, committedTo: destURL)
        } else {
            // One re-upload from staging; if that fails again the file is
            // failed and the card is NEVER wiped.
            try? fm.removeItem(at: destURL)
            let attempts = file.attempts + 1
            await journal.bumpAttempts(file: file.id, in: sessionID)
            await journal.transition(file: file.id, to: .stagedVerified, in: sessionID)
            if attempts < RetryPolicy.maxAttempts {
                var updated = file
                updated.attempts = attempts
                updated.state = .stagedVerified
                await uploadQueue.send(updated)
            } else {
                await journal.transition(file: file.id, to: .failed(.hashMismatch(stage: "NAS verification")), in: sessionID)
                emit(.attention(AttentionItem(severity: .error,
                                              title: "NAS verification failed: \(file.fileName)",
                                              detail: "The NAS copy never matched the card. The card will NOT be wiped.")))
                await budget.release(file.id)
                await settle()
            }
        }
    }

    private nonisolated func settleRecoveredDestination(_ file: FileRecord, relativePath: String) async -> Bool {
        guard let sourceHash = file.sourceHashHex,
              let record = await journal.session(id: sessionID) else { return false }
        var resolved = file
        resolved.destRelPath = relativePath
        do {
            try await DestinationVerifier.verifyRecoveredFile(resolved, root: config.nasRootPath,
                expected: sourceHash, deletions: deletionStore, since: record.startedAt)
        } catch { return false }
        do {
            try await copyToSecondary(resolved, from: staging.stagedURL(session: sessionID, file: file),
                                      sourceHash: sourceHash, destRelPath: relativePath)
        } catch {
            await handleSecondaryFailure(file, error)
            return true
        }
        await journal.transition(file: file.id, to: .nasVerified, in: sessionID)
        await finishFile(file)
        return true
    }

    private nonisolated func requireDestinationNotDeleted(_ file: FileRecord, relativePath: String,
                                                          root: String? = nil) async throws {
        let archive = root ?? config.nasRootPath
        var resolved = file; resolved.destRelPath = relativePath
        let explicitlyDeleted = try deletionStore.blocksCreation(of: resolved, root: archive)
        let exists = FileManager.default.fileExists(atPath: URL(fileURLWithPath: archive).appendingPathComponent(relativePath).path)
        let previouslyVerifiedMissing: Bool
        if !exists {
            previouslyVerifiedMissing = await journal.previouslyVerifiedDestination(resolved, root: archive,
                includeLegacyPrimaryRoot: root == nil)
        }
        else { previouslyVerifiedMissing = false }
        if explicitlyDeleted || previouslyVerifiedMissing {
            throw DestinationDeletionStore.Suppressed(relativePath: relativePath)
        }
    }

    private func finishFile(_ file: FileRecord, committedTo url: URL? = nil) async {
        if let url { emit(.libraryFileCommitted(path: url.path, size: file.size)) }
        if config.keepStagedDays <= 0 {
            do {
                // Persist the terminal NAS/hash/path checkpoint BEFORE freeing
                // staging. A crash may leave extra cache, never lost recovery.
                _ = try await staging.retirePersistedFile(session: sessionID, fileID: file.id, journal: journal)
            } catch {
                // A later idle pass retries cleanup; transfer success stays true.
            }
        }
        await budget.release(file.id)
        settle()
    }

    /// Mirror a verified file to the optional second destination (a local /
    /// external drive), then read it back UNCACHED. Throws on any failure so the
    /// caller doesn't mark the file safe. No-op when no second drive is configured.
    /// Idempotent: an already-present, hash-matching copy is accepted.
    ///
    /// `sourceURL` is the copy source — the staged file during a live run, or the
    /// NAS copy when backfilling on resume (staging may have been purged). Either
    /// way the *result* is verified uncached against `sourceHash` (the SD-read
    /// hash), so integrity is end-to-end regardless of source. `destRelPath` is the
    /// resolved NAS-relative path (post-collision-suffix), so the second drive
    /// mirrors the NAS layout exactly — and matches what the WipeGate checks.
    private nonisolated func copyToSecondary(_ file: FileRecord, from sourceURL: URL,
                                             sourceHash: String, destRelPath: String) async throws {
        guard let root = config.secondaryDestPath, !root.isEmpty else { return }
        try await requireDestinationNotDeleted(file, relativePath: destRelPath, root: root)
        let fm = FileManager.default
        let meter = self.meter
        let destURL = URL(fileURLWithPath: root).appendingPathComponent(destRelPath)
        try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Already mirrored (resume / re-run)? Verify uncached and accept.
        if fm.fileExists(atPath: destURL.path),
           (try? destURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) == file.size {
            let existing = try await ChunkedIO.hashFile(destURL, noCache: true, gate: pauseGate) {
                meter.addBytes($0, stage: .nasVerify)
            }
            if existing == sourceHash { return }
        }

        if fm.fileExists(atPath: destURL.path) {
            throw OffloadError(.internalError("A different file already exists on the second drive at \(destRelPath). Both files were preserved. Move or rename the existing backup before retrying."))
        }
        let partial = destURL.deletingLastPathComponent()
            .appendingPathComponent(".offload-\(file.id.uuidString).2.partial")
        let direct = DestinationWriter.requiresExclusiveCreate(at: URL(fileURLWithPath: root))
        let writeURL = direct ? destURL : partial
        var options = ChunkedIO.CopyOptions()
        options.preallocate = false
        options.exclusiveCreate = direct
        let result = try await ChunkedIO.copyAndHash(from: sourceURL, to: writeURL, options: options,
                                                     gate: pauseGate, progress: { meter.addBytes($0, stage: .nasWrite) })
        guard result.sha256Hex == sourceHash else {
            try? fm.removeItem(at: writeURL)
            throw OffloadError(.hashMismatch(stage: "second-copy staging re-read"))
        }
        if !direct {
            do { try await requireDestinationNotDeleted(file, relativePath: destRelPath, root: root) }
            catch {
                try? fm.removeItem(at: partial)
                throw error
            }
        }
        if !direct, renamex_np(partial.path, destURL.path, UInt32(RENAME_EXCL)) != 0 {
            let err = errno; try? fm.removeItem(at: partial)
            throw OffloadError.posix(err, stage: "rename on second drive")
        }
        var values = URLResourceValues(); values.contentModificationDate = file.mtime
        var mutableURL = destURL
        try? mutableURL.setResourceValues(values)

        let back = try await ChunkedIO.hashFile(destURL, noCache: true, gate: pauseGate) {
            meter.addBytes($0, stage: .nasVerify)
        }
        guard back == sourceHash else {
            try? fm.removeItem(at: destURL)
            throw OffloadError(.hashMismatch(stage: "second-copy verification"))
        }
    }

    /// On resume, ensure every already-verified file also exists on the second
    /// drive. Sources from the NAS copy (the staged copy is typically purged after
    /// verify) and re-verifies uncached against the SD-read hash. Best-effort: a
    /// file that can't be mirrored is left as-is and the WipeGate blocks the wipe
    /// with `.secondaryMissing`, so the card is never reduced to a single copy.
    private func reconcileSecondaries(record: SessionRecord) async {
        guard let root = config.secondaryDestPath, !root.isEmpty else { return }
        let nasRoot = URL(fileURLWithPath: config.nasRootPath, isDirectory: true)
        for file in record.files where file.state == .nasVerified || file.state == .skippedDuplicate {
            guard let hash = file.sourceHashHex else { continue }
            let nasURL = nasRoot.appendingPathComponent(file.destRelPath)
            do {
                if record.secondaryDestPath.map({ URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path })
                    == URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path {
                    // A terminal file already verified on this same backup.
                    // An absent copy may be a deliberate deletion; only read it.
                    try await DestinationVerifier.verify(files: [file], root: root)
                } else {
                    // A newly enabled second destination still needs backfill.
                    try await copyToSecondary(file, from: nasURL, sourceHash: hash, destRelPath: file.destRelPath)
                }
            }
            catch {
                emit(.attention(AttentionItem(severity: .warning, title: "Second copy needs attention",
                                              detail: error.localizedDescription)))
                // Final destination verification still blocks erasure.
            }
        }
    }

    /// A second-copy failure: retry from staging up to the limit, then fail the
    /// file — which keeps the card from being wiped (all-or-nothing).
    private func handleSecondaryFailure(_ file: FileRecord, _ error: Error) async {
        let failure = (error as? OffloadError)?.failure ?? .internalError("\(error)")
        let attempts = error is DestinationDeletionStore.Suppressed ? RetryPolicy.maxAttempts : file.attempts + 1
        await journal.bumpAttempts(file: file.id, in: sessionID)
        await journal.transition(file: file.id, to: .stagedVerified, in: sessionID)
        if attempts < RetryPolicy.maxAttempts {
            try? await Task.sleep(for: .seconds(RetryPolicy.backoffSeconds(attempt: attempts)))
            var updated = file
            updated.attempts = attempts
            updated.state = .stagedVerified
            await uploadQueue.send(updated)
        } else {
            await journal.transition(file: file.id, to: .failed(failure), in: sessionID)
            emit(.attention(AttentionItem(severity: .error,
                                          title: "Second copy failed: \(file.fileName)",
                                          detail: "Couldn't verify \(file.fileName) on your second drive. The card will NOT be wiped. \(error.localizedDescription)")))
            await budget.release(file.id)
            settle()
        }
    }

    private nonisolated func waitForHealthyNAS() async throws -> URL {
        // Fast path: honor NASLocator's ≤5 s health cache so the upload workers
        // don't each funnel a forced statfs through the actor before every file
        // (a per-file SMB round-trip that's fully exposed at the low-concurrency
        // start). The wipe gate still forces a fresh check (force: true), and a
        // destination IO error invalidates this cache, so a dropped mount can't
        // be masked for more than one in-flight write.
        if await nas.validateNow(force: false) == .healthy {
            return URL(fileURLWithPath: config.nasRootPath, isDirectory: true)
        }
        let runner = self
        let root = try await nas.ensureMountedAndHealthy { health in
            await runner.noteWaitingForNAS(health)
        }
        await runner.noteNASRecovered()
        return root
    }

    private func noteWaitingForNAS(_ health: NASHealth) async {
        guard !waitingForNAS else { return }
        waitingForNAS = true
        await journal.setSessionState(.waitingForNAS, in: sessionID)
        emit(.phase(.waitingForNAS))
        if case .ghostLocalFolder = health {
            emit(.attention(AttentionItem(severity: .error,
                                          title: "NAS path is a local folder",
                                          detail: "\(config.nasRootPath) exists but the share is not mounted — refusing to write. Remount the share and SD Offload resumes automatically.")))
        } else {
            emit(.attention(AttentionItem(severity: .info,
                                          title: "Waiting for the NAS",
                                          detail: "Copying off the card continues; uploads resume when \(config.nasRootPath) is back.")))
        }
    }

    /// Restore the session's real state after the NAS health loop succeeds. The
    /// old one-way waiting flag made uploads resume while the UI and journal kept
    /// saying "waiting for NAS", and suppressed a later outage in the same run.
    private func noteNASRecovered() async {
        guard waitingForNAS else { return }
        waitingForNAS = false

        let state: SessionState
        let phase: EnginePhase
        if userPaused {
            state = .pausedByUser
            phase = .pausedByUser
        } else if !cardPresent {
            state = .pausedCardGone
            phase = .pausedCardGone
        } else {
            state = .transferring
            phase = .transferring
        }
        await journal.setSessionState(state, in: sessionID)
        emit(.nasRecovered)
        emit(.phase(phase))
    }

    private func handleHop2Error(_ file: FileRecord, _ error: Error) async {
        let failure = (error as? OffloadError)?.failure ?? .internalError("\(error)")
        if case .ioError(let err, _) = failure,
           RetryPolicy.isDestinationGone(err) || RetryPolicy.isOutOfSpace(err) {
            // Roll back and re-queue; the worker will park on NAS health.
            // Force a fresh health check (bypass the ≤5 s cache) and re-create
            // date dirs, since the mount may have dropped out from under us.
            await nas.invalidate()
            await nasDirCache.reset()
            await journal.transition(file: file.id, to: .stagedVerified, in: sessionID)
            if RetryPolicy.isOutOfSpace(err) {
                emit(.attention(AttentionItem(severity: .error, title: "NAS is out of space",
                                              detail: "Uploads paused. Free space on the share to continue.")))
                try? await Task.sleep(for: .seconds(30))
            }
            var updated = file
            updated.state = .stagedVerified
            await uploadQueue.send(updated)
            return
        }

        let unsupported: Bool
        if case .ioError(let code, _) = failure { unsupported = code == ENOTSUP }
        else { unsupported = false }
        let attempts = unsupported ? RetryPolicy.maxAttempts : file.attempts + 1
        await journal.bumpAttempts(file: file.id, in: sessionID)
        if attempts < RetryPolicy.maxAttempts {
            await journal.transition(file: file.id, to: .stagedVerified, in: sessionID)
            try? await Task.sleep(for: .seconds(RetryPolicy.backoffSeconds(attempt: attempts)))
            var updated = file
            updated.attempts = attempts
            updated.state = .stagedVerified
            await uploadQueue.send(updated)
        } else {
            await journal.transition(file: file.id, to: .failed(failure), in: sessionID)
            emit(.attention(AttentionItem(severity: .error,
                                          title: "Couldn't upload \(file.fileName)",
                                          detail: failure.summary)))
            await budget.release(file.id)
            settle()
        }
    }

    // MARK: - Sampler (10 Hz)

    private func startSampler() {
        samplerTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                guard let self else { return }
                await self.sampleAndEmit(tick: tick)
                tick += 1
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func sampleAndEmit(tick: Int) async {
        meter.sample()
        let work = await journal.remainingWork(in: sessionID)

        var snapshot = ProgressSnapshot()
        snapshot.hop1BytesTotal = hop1TotalBytes
        snapshot.hop2BytesTotal = hop1TotalBytes
        snapshot.hop1BytesDone = min(hop1TotalBytes, hop1BaseBytes + meter.bytesTotal(.sdRead))
        snapshot.hop2BytesDone = min(hop1TotalBytes, hop2BaseBytes + meter.bytesTotal(.nasWrite))
        snapshot.filesTotal = totalFiles
        snapshot.filesSettled = settledFiles
        snapshot.verification = verification.snapshot()
        snapshot.nasActivityDetail = nasActivity.detail()
        snapshot.uploadFilesRemaining = work.nasFiles
        snapshot.filesFailed = work.failedFiles
        snapshot.currentFileName = snapshot.verification?.currentFile ?? currentFileName
        snapshot.sdReadBps = meter.rate(.sdRead)
        snapshot.nasWriteBps = meter.rate(.nasWrite)

        // Remaining work per stage, from journal states.
        var sdRemaining = work.sdBytes
        let sdFiles = work.sdFiles
        let svRemaining = work.verifyBytes, svFiles = work.verifyFiles
        let nwRemaining = work.nasBytes, nwFiles = work.nasFiles
        // Subtract in-flight partial progress where the counters run ahead of states.
        sdRemaining = max(0, hop1TotalBytes - hop1BaseBytes - meter.bytesTotal(.sdRead))

        // The pipeline's wall-clock is governed by its two continuously-active,
        // throughput-bound stages — card read and NAS write. The verify stages
        // overlap their writes and are captured by the last-file tail below.
        // Do NOT fold a verify stage into this max(): verification runs in
        // bursts, so its EWMA rate decays toward zero between bursts, and
        // B/rate then explodes into a nonsense multi-thousand-hour ETA.
        let rSD = ETAMath.stageRemaining(bytesRemaining: sdRemaining, filesRemaining: sdFiles,
                                         rate: meter.etaRate(.sdRead), overheadSeconds: meter.overheadSeconds(.sdRead),
                                         workers: max(1, config.hop1Workers))
        let rSV = ETAMath.stageRemaining(bytesRemaining: svRemaining, filesRemaining: svFiles,
                                         rate: meter.etaRate(.stagingVerify), overheadSeconds: meter.overheadSeconds(.stagingVerify),
                                         workers: 2)
        let rNW = ETAMath.stageRemaining(bytesRemaining: nwRemaining, filesRemaining: nwFiles,
                                         rate: meter.etaRate(.nasWrite), overheadSeconds: meter.overheadSeconds(.nasWrite),
                                         workers: max(1, config.hop2Workers))

        // Last-file drain: after the final byte lands on the NAS it still has to
        // be read back and hashed. Approximate read-back throughput by the write
        // rate (SMB read-back is at least as fast as write) rather than the
        // bursty nasVerify EWMA, which is ~0 between bursts and would blow the
        // tail up the same way a verify max() term would.
        var tail: TimeInterval = 0
        if nwFiles > 0, let rw = meter.etaRate(.nasWrite), rw > 0 {
            let meanSize = Double(nwRemaining) / Double(max(1, nwFiles))
            tail = meter.overheadSeconds(.nasWrite) + meter.overheadSeconds(.nasVerify) + meanSize * (2 / rw)
        }

        let allSafeRaw = ETAMath.clampETA(ETAMath.pipelineETA(stages: [rSD, rNW], tail: tail))
        let wipeTime = Double(totalFiles) * 0.005 + Double(config.wipeCountdownSeconds)
        let cardFreeRaw: TimeInterval?
        switch config.wipePolicy {
        case .afterStagingVerify:
            if let rSD, let rSV {
                cardFreeRaw = ETAMath.clampETA(max(rSD, rSV) + wipeTime)
            } else {
                cardFreeRaw = nil
            }
        case .afterNASVerify, .askEachTime:
            // Re-apply the sanity filter after adding the wipe tail so the card-free
            // ETA can't exceed the 72h clamp (symmetric with .afterStagingVerify).
            cardFreeRaw = ETAMath.clampETA(allSafeRaw.map { $0 + wipeTime })
        }
        let (cardFree, allSafe) = meter.smoothedETAs(cardFree: cardFreeRaw, allSafe: allSafeRaw, dt: 0.1)
        snapshot.etaCardFree = cardFree
        snapshot.etaAllSafe = allSafe

        emit(.progress(snapshot))
        if tick % 10 == 0, let sample = meter.latestSample() {
            emit(.speedSample(sample))
        }
    }

    // MARK: - Wrap-up + wipe

    private func wrapUp() async {
        guard let record = await journal.session(id: sessionID) else { return }

        if cancelled {
            // Cancellation must not discard the remaining recovery copy.
            await finalize(state: .cancelled, record: record)
            return
        }

        let failedFiles = record.files.filter { if case .failed = $0.state { return true }; return false }
        if !failedFiles.isEmpty {
            let blockers = failedFiles.map { file -> String in
                if case .failed(let why) = file.state { return "\(file.relPath): \(why.summary)" }
                return file.relPath
            }
            await journal.setWipeReport(WipeReport(ran: false, blockers: blockers, finishedAt: Date()), in: sessionID)
            emit(.attention(AttentionItem(severity: .error,
                                          title: "\(failedFiles.count) of \(totalFiles) files failed",
                                          detail: "Everything else is verified on the NAS. Your card has NOT been wiped.")))
            await finalize(state: .doneWipeBlocked, record: record)
            return
        }

        // Wipe consent per policy.
        var proceed = true
        switch config.wipePolicy {
        case .askEachTime:
            await journal.setSessionState(.awaitingWipeConsent, in: sessionID)
            publishWipePhase(.awaitingWipeConsent)
            proceed = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                wipeConsentContinuation = cont
            }
        case .afterNASVerify, .afterStagingVerify:
            if config.wipeCountdownSeconds > 0 {
                await journal.setSessionState(.wipeCountdown, in: sessionID)
                if cancelled || wipeCancelled {
                    proceed = false
                } else {
                    proceed = await withCheckedContinuation { continuation in
                        wipeCountdownContinuation = continuation
                        wipeCountdownRemaining = config.wipeCountdownSeconds
                        publishWipePhase(.wipeCountdown)
                        scheduleWipeCountdownTick()
                    }
                }
            }
        }

        guard proceed else {
            await journal.setWipeReport(WipeReport(ran: false, blockers: ["declined by user"], finishedAt: Date()), in: sessionID)
            if let record = await journal.session(id: sessionID) {
                await finalize(state: .done, record: record)
            }
            return
        }

        await executeWipe()
    }

    private struct MissingPrimary: LocalizedError {
        let paths: [String]
        var errorDescription: String? { "Missing NAS files: " + paths.joined(separator: ", ") }
    }

    private func executeWipe() async {
        await markPhase("wipe")
        guard let record = await journal.session(id: sessionID) else { return }
        let backupProofs: [[UUID: DestinationVerifier.Proof]]
        do {
            try await Wiper.restoreInterruptedClaims(files: record.files, root: card.mountPath)
            try await journal.flushNow(sessionID)
            guard await nas.validateNow(force: true) == .healthy else {
                throw OffloadError(.nasUnavailable)
            }
            publishWipePhase(.verifyingDestination)
            let task = Task { [verification, config, deletionStore] in
                var proofs: [[UUID: DestinationVerifier.Proof]] = []
                if let secondary = config.secondaryDestPath {
                    verification.reset(files: record.files, label: "Checking second backup")
                    proofs.append(try await DestinationVerifier.verify(files: record.files, root: secondary, tracker: verification))
                }
                verification.reset(files: record.files, label: "Final NAS safety check")
                do {
                    proofs.append(try await DestinationVerifier.verify(files: record.files, root: config.nasRootPath,
                        tracker: verification, deletions: deletionStore, since: record.startedAt))
                    return proofs
                } catch let missing as DestinationVerifier.Missing {
                    throw MissingPrimary(paths: missing.paths)
                }
            }
            finalVerificationTask = task
            defer { finalVerificationTask = nil }
            backupProofs = try await task.value
            guard !cancelled, !wipeCancelled else { throw CancellationError() }
        } catch {
            let reason = "Final destination verification blocked erasure: \(error.localizedDescription)"
            let missing = (error as? MissingPrimary)?.paths
            await journal.setWipeReport(WipeReport(ran: false, blockers: [reason], finishedAt: Date(),
                                                  missingPrimaryPaths: missing), in: sessionID)
            emit(.attention(AttentionItem(severity: .error, title: "Card NOT erased", detail: reason)))
            await markPhaseEnd("wipe")
            await finalize(state: .doneWipeBlocked, record: record)
            return
        }

        let cardSnapshot: WipeGate.CardMountSnapshot? = {
            guard cardPresent, let fs = statfsInfo(path: card.mountPath) else { return nil }
            return WipeGate.CardMountSnapshot(volumeUUID: card.volumeUUID,
                                              rootPath: card.mountPath,
                                              isReadOnly: fs.isReadOnly)
        }()
        let nasHealth = await nas.validateNow(force: true)
        let markerURL = URL(fileURLWithPath: card.mountPath).appendingPathComponent(Paths.cardSessionMarkerName)
        let cardTokenOnCard = (try? String(contentsOf: markerURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let verdict = WipeGate.evaluate(session: record,
                                        policy: config.wipePolicy,
                                        cardMount: cardSnapshot,
                                        nasHealth: nasHealth,
                                        statOf: WipeGate.liveStat,
                                        journalFlushed: true,
                                        cardTokenOnCard: cardTokenOnCard,
                                        secondaryDestRoot: config.secondaryDestPath)

        guard verdict.allowed, !cancelled, !wipeCancelled else {
            let blockers = cancelled || wipeCancelled ? ["declined by user"] : verdict.blockers.map(\.description)
            await journal.setWipeReport(WipeReport(ran: false, blockers: blockers, finishedAt: Date()), in: sessionID)
            emit(.attention(AttentionItem(severity: .warning,
                                          title: "Card not wiped",
                                          detail: blockers.first ?? "wipe preconditions not met")))
            await markPhaseEnd("wipe")
            if let record = await journal.session(id: sessionID) {
                await finalize(state: .doneWipeBlocked, record: record)
            }
            return
        }

        await journal.setSessionState(.wiping, in: sessionID)
        publishErasureProgress(0, total: verdict.deletions.count, force: true)
        publishWipePhase(.wiping)
        let result = await Wiper.execute(deletions: verdict.deletions, journal: journal,
                                         sessionID: sessionID, fileIDs: [:], validateBackup: { id in
            for copies in backupProofs {
                guard let proof = copies[id] else { throw OffloadError(.internalError("Missing verified backup evidence.")) }
                try proof.validate()
            }
        }, onProgress: { [self] cleared, total in
            await publishErasureProgress(cleared, total: total)
        })
        publishErasureProgress(result.filesDeleted, total: verdict.deletions.count, force: true)

        if let stopped = result.stoppedEarly {
            await journal.setWipeReport(WipeReport(ran: true, filesDeleted: result.filesDeleted,
                                                   blockers: [stopped], finishedAt: Date()), in: sessionID)
            emit(.attention(AttentionItem(severity: .warning,
                                          title: "Wipe stopped early",
                                          detail: "\(result.filesDeleted) files removed, then: \(stopped). Previously verified copies remain on the NAS. Changed source files are preserved.")))
            await markPhaseEnd("wipe")
            if let record = await journal.session(id: sessionID) {
                await finalize(state: .doneWipeBlocked, record: record)
            }
            return
        }

        Wiper.pruneEmptyDirectories(deletions: verdict.deletions, cardRoot: card.mountPath)
        try? FileManager.default.removeItem(at: markerURL)   // clean our session marker off the emptied card
        await journal.setWipeReport(WipeReport(ran: true, filesDeleted: result.filesDeleted,
                                               blockers: [], finishedAt: Date()), in: sessionID)
        await markPhaseEnd("wipe")

        if config.autoEject {
            await markPhase("eject")
            await journal.setSessionState(.ejecting, in: sessionID)
            publishWipePhase(.ejecting)
            try? await cardWatcher.unmountAndEject(bsdName: cardDevice)
            await markPhaseEnd("eject")
        }
        emit(.safeToRemove(cardName: card.volumeName))

        if let record = await journal.session(id: sessionID) {
            await finalize(state: .done, record: record)
        }
    }

    private func finalize(state: SessionState, record: SessionRecord) async {
        let finals = meter.finals()
        if !isWipeRetry {
            await journal.updateStats(in: sessionID) { stats in
                stats.avgSDReadBps = finals.avgSDReadBps
                stats.peakSDReadBps = finals.peakSDReadBps
                stats.avgNASWriteBps = finals.avgNASWriteBps
                stats.peakNASWriteBps = finals.peakNASWriteBps
                stats.timeline = finals.timeline
                stats.bytesRead = self.meter.bytesTotal(.sdRead)
                stats.bytesUploaded = self.meter.bytesTotal(.nasWrite)
            }
        }
        await journal.setEnded(in: sessionID)
        await journal.setSessionState(state, in: sessionID)
        let finalRecord = await journal.session(id: sessionID) ?? record
        try? await journal.complete(sessionID)

        switch state {
        case .done:
            emit(.completed(finalRecord))
            emit(.phase(.done))
        case .doneWipeBlocked:
            emit(.completed(finalRecord))
            emit(.phase(.doneWipeBlocked))
        case .cancelled:
            emit(.phase(.cancelled))
        default:
            emit(.phase(.failed))
        }
    }

    private func markPhase(_ name: String) async {
        await journal.updateStats(in: sessionID) { stats in
            stats.phases.append(PhaseSpan(name: name))
        }
    }

    private func markPhaseEnd(_ name: String) async {
        await journal.updateStats(in: sessionID) { stats in
            if let idx = stats.phases.lastIndex(where: { $0.name == name && $0.end == nil }) {
                stats.phases[idx].end = Date()
            }
        }
    }

    // MARK: - External control (via EngineController)

    private func publishWipePhase(_ phase: EnginePhase) {
        wipePhase = phase
        emit(.phase(phase))
    }

    private func publishErasureProgress(_ cleared: Int, total: Int, force: Bool = false) {
        let now = ContinuousClock.now
        if let last = lastErasureUpdate {
            guard cleared != last.count else { return }
            guard force || cleared == 1 || cleared == total || last.time.duration(to: now) >= .milliseconds(100) else { return }
        }
        lastErasureUpdate = (cleared, now)
        emit(.erasureProgress(ErasureProgress(filesCleared: cleared, filesTotal: total)))
    }

    public func pause() async {
        guard !userPaused else { return }
        userPaused = true
        await pauseGate.close()
        await journal.setSessionState(.pausedByUser, in: sessionID)
        emit(.phase(.pausedByUser))
    }

    public func resume() async {
        guard userPaused else { return }
        userPaused = false
        await pauseGate.open()
        await journal.setSessionState(.transferring, in: sessionID)
        emit(.phase(.transferring))
    }

    public func cancel() async {
        cancelled = true
        wipeCancelled = true
        finishWipeCountdown(proceed: false)
        finalVerificationTask?.cancel()
        await stopWorkers()
        wipeConsentContinuation?.resume(returning: false)
        wipeConsentContinuation = nil
        await pauseGate.open()   // let cancelled workers unwind
        await budget.drain()     // wake any worker parked in reserve()
        // Unblock run() if it is waiting on settlement.
        allSettledContinuation?.resume()
        allSettledContinuation = nil
    }

    public func cardGone() async {
        cardPresent = false
        cardRemovalGeneration += 1
        stateBeforeCardLoss = await journal.session(id: sessionID)?.state
        let stopped = hop1Tasks
        for task in stopped { task.cancel() }
        hop1Tasks.removeAll()
        for task in stopped { await task.value }
        await budget.drain()     // wake hop-1 workers parked in reserve() so they exit
        await journal.setSessionState(.pausedCardGone, in: sessionID)
        emit(.phase(.pausedCardGone))
    }

    var needsReinsertScan: Bool { !wipeOnly && allSettledContinuation != nil }

    /// The caller has authenticated the card and scanned it. A failed compare
    /// makes the caller merge against the newer checkpoint. While committing a
    /// plan, defer the all-settled decision until the file count is updated.
    func acceptReinsert(_ files: [FileRecord], replacing original: [FileRecord], bsdName: String) async -> Bool {
        guard !cancelled else { return true }
        guard needsReinsertScan else {
            await cardReturned(bsdName: bsdName)
            return true
        }
        guard !applyingReinsert else { return false }
        let generation = cardRemovalGeneration
        applyingReinsert = true
        defer {
            applyingReinsert = false
            finishTransferIfSettled()
        }
        guard await journal.replaceFiles(files, ifUnchangedFrom: original, in: sessionID) else { return false }

        // Workers still report their own completions. Count only the changes
        // made by this merge, which avoids counting a checkpoint twice.
        settledFiles += files.filter { $0.state.isTerminal }.count - original.filter { $0.state.isTerminal }.count
        totalFiles = files.count
        hop1TotalBytes = files.reduce(0) { $0 + $1.size }
        guard generation == cardRemovalGeneration, !cancelled else { return true }
        copyQueue = AsyncQueue(items: files.filter { $0.state == .pending })
        await budget.resumeReservations()
        guard generation == cardRemovalGeneration, !cancelled else { return true }
        cardDevice = bsdName
        cardPresent = true
        if allSettledContinuation != nil { spawnHop1Workers() }
        let state: SessionState = userPaused ? .pausedByUser : waitingForNAS ? .waitingForNAS : .transferring
        let phase: EnginePhase = userPaused ? .pausedByUser : waitingForNAS ? .waitingForNAS : .transferring
        await journal.setSessionState(state, in: sessionID, ifCurrent: .pausedCardGone)
        if generation == cardRemovalGeneration && !cancelled { emit(.phase(phase)) }
        return true
    }

    public func cardReturned(bsdName: String? = nil) async {
        guard !cancelled else { return }
        let returnedDevice = bsdName ?? cardDevice
        if needsReinsertScan {
            while let record = await journal.session(id: sessionID) {
                if await acceptReinsert(record.files, replacing: record.files, bsdName: returnedDevice) { return }
            }
            return
        }
        // Before workers start or once they have finished, reattach without
        // rebuilding queues or changing the files under final verification.
        let generation = cardRemovalGeneration
        cardDevice = returnedDevice
        cardPresent = true
        let previous = stateBeforeCardLoss
        stateBeforeCardLoss = nil
        if !finishingTransfer && !wipeOnly && !isWipeRetry { await budget.resumeReservations() }
        if let previous {
            await journal.setSessionState(previous, in: sessionID, ifCurrent: .pausedCardGone)
        }
        guard generation == cardRemovalGeneration, !cancelled else { return }
        emit(.phase(finishingTransfer || wipeOnly || isWipeRetry ? wipePhase : .transferring))
    }

    public func confirmWipe() {
        wipeConsentContinuation?.resume(returning: true)
        wipeConsentContinuation = nil
    }

    public func cancelWipe() {
        wipeCancelled = true
        finishWipeCountdown(proceed: false)
        wipeConsentContinuation?.resume(returning: false)
        wipeConsentContinuation = nil
    }

    /// Only skips the delay. executeWipe still re-verifies every destination and
    /// evaluates WipeGate, including source identity, before any deletion.
    public func confirmWipeNow() {
        guard wipeCountdownContinuation != nil, wipePhase == .wipeCountdown,
              cardPresent, !cancelled, !wipeCancelled else { return }
        finishWipeCountdown(proceed: true)
    }

    private func invalidateWipeCountdownTick() {
        wipeCountdownTask?.cancel()
        wipeCountdownTask = nil
        wipeCountdownGeneration += 1
    }

    private func scheduleWipeCountdownTick() {
        invalidateWipeCountdownTick()
        let generation = wipeCountdownGeneration
        emit(.wipeCountdown(secondsRemaining: wipeCountdownRemaining))
        wipeCountdownTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.wipeCountdownTick(generation: generation)
        }
    }

    private func wipeCountdownTick(generation: Int) {
        guard generation == wipeCountdownGeneration, wipeCountdownContinuation != nil,
              wipePhase == .wipeCountdown else { return }
        wipeCountdownRemaining -= 1
        if wipeCountdownRemaining == 0 { finishWipeCountdown(proceed: !cancelled && !wipeCancelled) }
        else { scheduleWipeCountdownTick() }
    }

    private func finishWipeCountdown(proceed: Bool) {
        invalidateWipeCountdownTick()
        let continuation = wipeCountdownContinuation
        wipeCountdownContinuation = nil
        continuation?.resume(returning: proceed)
    }

    public func ejectCard() async {
        guard cardPresent else { return }
        try? await cardWatcher.unmountAndEject(bsdName: cardDevice)
    }
}
