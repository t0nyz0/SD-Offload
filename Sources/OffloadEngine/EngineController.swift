import Foundation
import OffloadCore

/// The real engine: owns the CardWatcher, classifies volumes, runs one
/// SessionRunner at a time, and handles resume-on-reinsert.
public final class EngineController: EngineControlling, @unchecked Sendable {
    private let coordinator: Coordinator
    public let events: AsyncStream<EngineEvent>

    public init(configProvider: @escaping ConfigProvider,
                configMutator: @escaping ConfigMutator,
                journal: Journal) {
        var cont: AsyncStream<EngineEvent>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .unbounded) { cont = $0 }
        let continuation = cont!
        self.coordinator = Coordinator(configProvider: configProvider,
                                       configMutator: configMutator,
                                       journal: journal,
                                       emit: { continuation.yield($0) })
    }

    public func start() { Task { await coordinator.start() } }
    public func consentToIngest(cardUUID: String) {
        Task { await coordinator.consent(cardUUID: cardUUID) }
    }
    public func declineIngest(cardUUID: String) {
        Task { await coordinator.decline(cardUUID: cardUUID) }
    }
    public func pause() { Task { await coordinator.runner?.pause() } }
    public func resume() { Task { await coordinator.runner?.resume() } }
    public func cancel() { Task { await coordinator.cancel() } }
    public func confirmWipe() { Task { await coordinator.runner?.confirmWipe() } }
    public func cancelWipe() { Task { await coordinator.runner?.cancelWipe() } }
    public func requestWipeNow(sessionID: UUID) {
        Task { await coordinator.controlWipeCountdown(sessionID: sessionID, action: .request) }
    }
    public func confirmWipeNow(sessionID: UUID) {
        Task { await coordinator.controlWipeCountdown(sessionID: sessionID, action: .confirm) }
    }
    public func resumeWipeCountdown(sessionID: UUID) {
        Task { await coordinator.controlWipeCountdown(sessionID: sessionID, action: .resume) }
    }
    public func eject() { Task { await coordinator.eject() } }
    public func retry() { Task { await coordinator.retry() } }
    public func retryWipe(sessionID: UUID) { Task { await coordinator.retryWipe(sessionID: sessionID) } }
    public func confirmClearCard(offerID: UUID) {
        Task { await coordinator.confirmClearCard(offerID: offerID) }
    }
    public func refreshNASGlance() { Task { await coordinator.refreshNASGlance() } }
    public func rescan() { Task { await coordinator.rescan() } }
}

actor Coordinator {
    let configProvider: ConfigProvider
    let configMutator: ConfigMutator
    let journal: Journal
    let emit: @Sendable (EngineEvent) -> Void
    let watcher: CardWatcher
    let nas: NASLocator
    private let cardPresenceCheck: @Sendable (CardInfo) -> Bool
    private let glanceProvider: @Sendable (AppConfig) -> NASGlance

    private(set) var runner: SessionRunner?
    // Set synchronously the instant a start is committed to — BEFORE the first
    // await in startSession — so two callers (e.g. user consent racing a card
    // event) can't both pass the `runner == nil` guard while the first is
    // suspended at an await and launch two concurrent runners.
    private var startingSession = false
    private struct ClearCardOrigin {
        let sessionID: UUID
        let volume: CandidateVolume
    }
    // Never reconstructed from history. An offer expires with its original
    // insertion, a new transfer, rescan, or the first confirmation.
    private var clearCardOrigin: ClearCardOrigin?
    private var clearCardOffer: ClearCardOffer?
    private var clearCardTask: Task<Void, Never>?
    private var pendingCandidates: [String: CandidateVolume] = [:]
    // Cards inserted while a session is running — offloaded in turn, FIFO, so you
    // can stack several readers and walk away.
    private var queue: [CandidateVolume] = []
    private var lastVolume: CandidateVolume?
    // Cards already acted on during the current insertion (started a transfer,
    // asked for consent, or found no files). Ignore repeat mount signals after
    // the runner ends. Unmount clears the mark so reinsertion is checked again.
    private var handledThisInsertion: Set<String> = []
    private var awaitingReinsert: Set<String> = []
    private var cardRemovalGeneration = 0
    private var resumingCardGeneration: Int?
    private var eventsTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?
    private let maintenanceProtection = StagingMaintenanceGuard()

    init(configProvider: @escaping ConfigProvider,
         configMutator: @escaping ConfigMutator,
         journal: Journal,
         cardPresenceCheck: @escaping @Sendable (CardInfo) -> Bool = { CardWatcher.isMounted($0) },
         glanceProvider: @escaping @Sendable (AppConfig) -> NASGlance = { EngineGlance.quickNASGlance(config: $0) },
         emit: @escaping @Sendable (EngineEvent) -> Void) {
        self.configProvider = configProvider
        self.configMutator = configMutator
        self.journal = journal
        self.emit = emit
        self.nas = NASLocator(configProvider: configProvider)
        self.cardPresenceCheck = cardPresenceCheck
        self.glanceProvider = glanceProvider
        self.watcher = CardWatcher(onDetected: { emit(.cardDetected($0)) },
            onProbeFinished: { emit(.cardProbeFinished(bsdName: $0, hasMediaRoot: $1)) },
            onRemoved: { emit(.cardDetectionRemoved(bsdName: $0)) })
    }

    deinit { cleanupTask?.cancel() }

    func start() async {
        // Register card events before touching a potentially sleeping NAS.
        watcher.start()
        eventsTask = Task { [weak self] in
            guard let events = self?.watcher.events else { return }
            for await event in events {
                await self?.handle(event)
            }
        }
        Task { [weak self] in await self?.emitGlance() }
        scheduleIdleCleanup()
    }

    func emitGlance() async {
        let config = await configProvider()
        let provider = glanceProvider
        guard let glance = try? await ChunkedIO.blocking({ provider(config) }) else { return }
        emit(.nasGlance(glance))
    }

    /// A user-visible refresh doubles as one safe reconnect attempt. It never
    /// writes to the destination and NASLocator refuses ghost/wrong/read-only
    /// mounts; active sessions still own the persistent retry loop.
    func refreshNASGlance() async {
        _ = await nas.reconnectIfNeeded()
        await emitGlance()
    }

    // Per-card session marker (hidden file on the card). See Paths.cardSessionMarkerName.
    private nonisolated func markerURL(_ mountPath: String) -> URL {
        URL(fileURLWithPath: mountPath, isDirectory: true)
            .appendingPathComponent(Paths.cardSessionMarkerName, isDirectory: false)
    }
    private nonisolated func readCardToken(_ mountPath: String) -> String? {
        (try? String(contentsOf: markerURL(mountPath), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func writeCardToken(_ token: String, to mountPath: String) {
        try? Data(token.utf8).write(to: markerURL(mountPath))
    }

    // MARK: - Card events

    /// Manual "look again": the user says a card is present that we didn't pick up.
    /// Drop the per-insertion dedup and ask the watcher to re-emit every mounted
    /// volume, so a card whose removal event never landed gets re-evaluated. A live
    /// session is unaffected — the runner-match and incomplete-session guards in
    /// handle() still win, so an in-progress offload can't be disturbed.
    func rescan() async {
        clearCardTask?.cancel()
        invalidateCardClear()
        handledThisInsertion = handledThisInsertion.filter { $0 == runner?.card.volumeUUID }
        watcher.rescan()
    }

    func handle(_ event: RawCardEvent) async {
        switch event {
        case .volumeMounted(let volume):
            let config = await configProvider()
            if clearCardTask != nil, clearCardOrigin?.volume.info.volumeUUID == volume.info.volumeUUID { return }
            // Recovery follows the same consent policy as a fresh insertion.
            if let runner, runner.card.volumeUUID == volume.info.volumeUUID {
                guard awaitingReinsert.contains(volume.info.volumeUUID) else { return }
                switch CardClassifier.classify(volume, config: config) {
                case .ignore: break
                case .ask:
                    pendingCandidates[volume.info.volumeUUID] = volume
                    emit(.cardAwaitingConsent(volume.info))
                case .ingest: await resumeAfterReinsert(volume)
                }
                return
            }
            if libraryMigrationBlocksIngest() {
                emit(.cardMounted(volume.info))
                emit(.attention(AttentionItem(
                    severity: .info,
                    title: "Library reorganization in progress",
                    detail: "The card was left untouched. Finish or roll back the folder conversion, then it will be checked again.")))
                return
            }
            // Suppress duplicate mount signals. A real unmount clears this marker
            // so the next insertion is classified under the current setting.
            if runner == nil, !startingSession, handledThisInsertion.contains(volume.info.volumeUUID) {
                emit(.cardDetectionRemoved(bsdName: volume.info.bsdName))
                return
            }
            switch CardClassifier.classify(volume, config: config) {
            case .ignore:
                break
            case .ask:
                // Front-load the OS volume-access prompts now, while the consent
                // prompt is up — so approving "Offload" doesn't then hit a permission
                // dialog mid-copy.
                preauthorizeVolumeAccess(cardMountPath: volume.info.mountPath, config: config)
                pendingCandidates[volume.info.volumeUUID] = volume
                emit(.cardAwaitingConsent(volume.info))
                handledThisInsertion.insert(volume.info.volumeUUID)   // don't re-prompt on a flap
            case .ingest:
                preauthorizeVolumeAccess(cardMountPath: volume.info.mountPath, config: config)
                await startSession(volume)
            }

        case .volumeUnmounted(let uuid, let device):
            if let card = clearCardOrigin?.volume.info,
               card.volumeUUID == uuid || card.bsdName == device {
                clearCardTask?.cancel()
                invalidateCardClear()
            }
            handledThisInsertion.remove(uuid)   // real removal → next insert re-checks
            pendingCandidates.removeValue(forKey: uuid)
            queue.removeAll { $0.info.volumeUUID == uuid }   // a queued card pulled before its turn
            if let runner, runner.card.volumeUUID == uuid {
                cardRemovalGeneration += 1
                awaitingReinsert.insert(uuid)
                await runner.cardGone()
            } else {
                emit(.cardGone)
            }
        }
    }

    func consent(cardUUID: String) async {
        guard let volume = pendingCandidates.removeValue(forKey: cardUUID) else { return }
        if runner?.card.volumeUUID == cardUUID {
            await resumeAfterReinsert(volume)
            return
        }
        await startSession(volume)
    }

    func decline(cardUUID: String) async {
        pendingCandidates.removeValue(forKey: cardUUID)
        emit(.cardGone)
    }

    // MARK: - Session lifecycle

    /// Opt-in: start waking the NAS connection the moment a card is picked up, so
    /// the first upload doesn't stall. Detached (never awaited) so it can't block the
    /// Coordinator actor; read-only, so it can't interfere with the wipe gate.
    private func prewarmNASIfEnabled(_ config: AppConfig) {
        guard config.prewarmNAS else { return }
        prewarmTask?.cancel()
        let nas = self.nas
        prewarmTask = Task.detached(priority: .utility) { await nas.prewarm() }
    }

    /// Trip the macOS removable- and network-volume permission prompts UP FRONT, the
    /// moment a card is picked up, so they can't interrupt the copy/verify/wipe
    /// mid-transfer. A read-only directory *listing* is what actually trips TCC on
    /// these volumes — `stat`/`fileExists` don't — and once the user grants it, it's
    /// silent for the rest of the session. Detached + best-effort: never blocks the
    /// Coordinator actor, never throws, and being read-only it can't touch the wipe
    /// gate or the ghost-mount guard. Fired for cards we're about to offload (ask /
    /// ingest), never for ignored cards.
    private func preauthorizeVolumeAccess(cardMountPath: String, config: AppConfig) {
        let nasRoot = config.nasRootPath
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            _ = try? fm.contentsOfDirectory(atPath: cardMountPath)   // → removable-volume prompt
            if fm.fileExists(atPath: nasRoot) {
                _ = try? fm.contentsOfDirectory(atPath: nasRoot)     // → network-volume prompt
            }
        }
    }

    private func startSession(_ volume: CandidateVolume) async {
        guard !libraryMigrationBlocksIngest() else {
            emit(.attention(AttentionItem(
                severity: .info,
                title: "Library reorganization in progress",
                detail: "The card was left untouched. Finish or roll back the folder conversion, then it will be checked again.")))
            return
        }
        guard runner == nil, !startingSession else {
            // Busy (a session is running, or a start is already in flight) — queue
            // this card and start it automatically when the current one finishes
            // (skip the card already running and any dup already queued).
            if runner?.card.volumeUUID != volume.info.volumeUUID,
               !queue.contains(where: { $0.info.volumeUUID == volume.info.volumeUUID }) {
                queue.append(volume)
                emit(.attention(AttentionItem(severity: .info,
                                              title: "Card queued",
                                              detail: "\(volume.info.volumeName) will start automatically when the current card finishes.")))
            }
            return
        }
        // Reserve the slot before any suspension. Cleared on every exit path; by
        // the time it clears on the launch paths, `runner` is already set (launch
        // is synchronous), so the guard keeps rejecting concurrent starts.
        startingSession = true
        invalidateCardClear()
        maintenanceProtection.setBusy(true)
        defer {
            startingSession = false
            if runner == nil {
                maintenanceProtection.setBusy(false)
                scheduleIdleCleanup()
            }
        }
        cleanupTask?.cancel()
        lastVolume = volume
        let config = await configProvider()
        prewarmNASIfEnabled(config)   // start waking the NAS while we scan/copy
        emit(.cardMounted(volume.info))
        let staging = StagingStore(rootPath: config.stagingRootPath)
        let cardRoot = URL(fileURLWithPath: volume.info.mountPath, isDirectory: true)

        if let incomplete = await journal.openIncompleteSession(cardUUID: volume.info.volumeUUID),
           incomplete.cardSessionToken == nil || incomplete.cardSessionToken == readCardToken(volume.info.mountPath) {
            // Resume only when the card in the slot really is this session's card
            // (token match), or the session predates tokens (legacy). A mismatch
            // means a different physical card collided on a synthesized UUID —
            // fall through and start a fresh session for it instead.
            emit(.sessionStarted(sessionID: incomplete.id, card: volume.info, resumed: true))
            emit(.phase(.scanning))
            let preparation = PreparationTracker()
            let sampler = samplePreparation(preparation)
            defer { sampler.cancel() }
            staging.removePartials(incomplete.id)
            let planner = IngestPlanner(router: DateFolderRouter(layout: config.dateFolderLayout))
            let scope = config.ingestScope
            let scanned = await Task.detached(priority: .userInitiated) {
                planner.scan(cardRoot: cardRoot, scope: scope, progress: preparation)
            }.value
            let plan = await planner.merge(scanned: scanned, into: incomplete.files, progress: preparation)
            await journal.replaceFiles(plan.files, in: incomplete.id)
            let bytes = plan.files.reduce(Int64(0)) { $0 + $1.size }
            emit(.planned(files: plan.files.count, bytes: bytes))
            // The card may have been pulled during the scan/merge awaits above.
            // (The fresh-session branch is covered by its empty-scan guard; the
            // resume branch has no scan gate, so check the mount explicitly.)
            guard statfsInfo(path: volume.info.mountPath) != nil else {
                emit(.cardGone)
                emit(.phase(.idle))
                return
            }
            preparation.begin(.startingTransfer)
            launchRunner(sessionID: incomplete.id, card: volume.info, config: config, staging: staging)
            return
        }

        let sessionID = UUID()
        emit(.sessionStarted(sessionID: sessionID, card: volume.info, resumed: false))
        emit(.phase(.scanning))
        let preparation = PreparationTracker()
        let sampler = samplePreparation(preparation)
        defer { sampler.cancel() }
        let planner = IngestPlanner(router: DateFolderRouter(layout: config.dateFolderLayout))
        let scope = config.ingestScope
        let scanned = await Task.detached(priority: .userInitiated) {
            planner.scan(cardRoot: cardRoot, scope: scope, progress: preparation)
        }.value
        guard !scanned.isEmpty else {
            emit(.attention(AttentionItem(severity: .info,
                                          title: "Nothing to offload",
                                          detail: "\(volume.info.volumeName) has no photos or videos in its camera folders.")))
            handledThisInsertion.insert(volume.info.volumeUUID)   // don't re-scan an empty card on a flap
            emit(.phase(.idle))
            return
        }
        let plan = await planner.plan(scanned: scanned, progress: preparation)
        preparation.begin(.startingTransfer)
        // Stamp this physical card with a unique token so a same-size/same-name
        // card can never be mistaken for it at wipe time.
        let token = UUID().uuidString
        writeCardToken(token, to: volume.info.mountPath)
        var record = SessionRecord(id: sessionID,
                                   cardVolumeUUID: volume.info.volumeUUID,
                                   cardVolumeName: volume.info.volumeName,
                                   cardCapacityBytes: volume.info.capacityBytes,
                                   cardSessionToken: token)
        record.nasMntFromName = config.nasExpectedMntFromName
        record.nasRootPath = config.nasRootPath
        record.stagingRootPath = config.stagingRootPath
        record.secondaryDestPath = config.secondaryDestPath
        record.files = plan.files
        record.stats.filesPlanned = plan.files.count
        record.stats.bytesPlanned = plan.files.reduce(0) { $0 + $1.size }
        do {
            try await journal.begin(record)
        } catch {
            emit(.attention(AttentionItem(severity: .error, title: "Couldn't start the session",
                                          detail: "Journal write failed: \(error)")))
            emit(.phase(.failed))
            return
        }
        // Old-batch retention is idle maintenance, never a prerequisite for
        // copying a card that fits. Reclaim first only when local space actually
        // cannot hold this batch; never discard unverified recovery data.
        let free = await BackgroundWork.run { statfsInfo(path: config.stagingRootPath)?.freeBytes }
        if let free, StagingStore.requiresReclamation(bytesToRead: plan.bytesToRead,
                                                      headroomBytes: config.stagingHeadroomBytes, freeBytes: free) {
            preparation.begin(.checkingNAS)
            if await nas.validateNow(force: true) == .healthy {
                preparation.begin(.checkingSavedCopies)
                let history = await journal.stagingCleanupRecords()
                await staging.pruneCompletedBeforeNextRun(history, nasRoot: config.nasRootPath,
                    keepDays: config.keepStagedDays, preparation: preparation,
                    secondaryRoot: config.secondaryDestPath, deletionStore: .forConfig(config))
            }
        }
        guard statfsInfo(path: volume.info.mountPath) != nil,
              readCardToken(volume.info.mountPath) == token else {
            emit(.cardGone)
            emit(.phase(.idle))
            return
        }
        emit(.planned(files: record.stats.filesPlanned, bytes: record.stats.bytesPlanned))
        preparation.begin(.startingTransfer)
        if volume.insertion != nil {
            clearCardOrigin = ClearCardOrigin(sessionID: sessionID, volume: volume)
        }
        launchRunner(sessionID: sessionID, card: volume.info, config: config, staging: staging)
    }

    func samplePreparation(_ tracker: PreparationTracker) -> Task<Void, Never> {
        emit(.preparation(tracker.snapshot()))
        let emit = self.emit
        return Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard !Task.isCancelled else { return }
                emit(.preparation(tracker.snapshot()))
            }
        }
    }

    private func libraryMigrationBlocksIngest() -> Bool {
        guard let state = JSONIO.loadGuarded(LibraryMigrationState.self, from: Paths.migrationStateFile) else {
            return false
        }
        return state.status != .completed && state.status != .rolledBack
    }

    private func launchRunner(sessionID: UUID, card: CardInfo, config: AppConfig, staging: StagingStore,
                              wipeOnly: Bool = false) {
        maintenanceProtection.setBusy(true)
        cleanupTask?.cancel()
        awaitingReinsert.remove(card.volumeUUID)
        // Mark the current insertion at launch. Auto-eject can clear this mark
        // before the runner finishes, and finishing must never put it back.
        handledThisInsertion.insert(card.volumeUUID)
        let runner = SessionRunner(sessionID: sessionID, card: card, config: config,
                                   journal: journal, staging: staging, nas: nas,
                                   cardWatcher: watcher, wipeOnly: wipeOnly, emit: emit)
        self.runner = runner
        Task { [weak self] in
            if wipeOnly { await runner.runWipeRetry() }
            else { await runner.run() }
            await self?.runnerFinished(runner)
        }
    }

    private func runnerFinished(_ finished: SessionRunner) async {
        if clearCardOrigin?.sessionID == finished.sessionID, queue.isEmpty,
           let record = await journal.historySession(id: finished.sessionID),
           let plan = ClearCardPlan(record: record),
           let insertion = clearCardOrigin?.volume.insertion,
           await BackgroundWork.run({ [watcher] in watcher.isOriginalInsertion(insertion) }),
           let origin = clearCardOrigin, origin.sessionID == finished.sessionID,
           runner === finished, queue.isEmpty {
            let offer = ClearCardOffer(id: UUID(), sessionID: record.id, card: origin.volume.info,
                                       missingPaths: plan.missingPaths)
            clearCardOffer = offer
            emit(.clearCardOffer(offer))
        } else {
            invalidateCardClear()
        }
        if runner === finished { runner = nil }
        Task { [weak self] in await self?.emitGlance() }
        await startQueuedCardIfPossible()
    }

    private func startQueuedCardIfPossible() async {
        // Auto-start the next queued card that is STILL physically present. A card
        // pulled while waiting in the queue is dropped, not started against a ghost
        // mount; we fall through to the next queued card if any.
        while runner == nil, !queue.isEmpty {
            let next = queue.removeFirst()
            guard statfsInfo(path: next.info.mountPath) != nil else {
                emit(.cardGone)   // queued card was pulled before its turn
                continue
            }
            emit(.attention(AttentionItem(severity: .info,
                                          title: "Starting queued card",
                                          detail: "Offloading \(next.info.volumeName).")))
            await startSession(next)   // sets `runner` on launch → loop exits; bails cleanly → tries next
        }
        if runner == nil, !startingSession {
            maintenanceProtection.setBusy(false)
            scheduleIdleCleanup()
        }
    }

    private func scheduleIdleCleanup() {
        cleanupTask?.cancel()
        cleanupTask = Task.detached(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            while !Task.isCancelled {
                await self?.performIdleCleanup()
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
    }

    /// Startup and idle retries use the same path; no later card is required.
    func performIdleCleanup() async {
        guard runner == nil, !startingSession, maintenanceProtection.isIdle, !Task.isCancelled else { return }
        let config = await configProvider()
        let locator = NASLocator(configProvider: { config })
        guard await locator.validateNow(force: true) == .healthy, !Task.isCancelled else { return }
        let records = await journal.stagingCleanupRecords()
        guard !Task.isCancelled, maintenanceProtection.isIdle else { return }
        await StagingStore(rootPath: config.stagingRootPath).pruneCompletedBeforeNextRun(
            records, nasRoot: config.nasRootPath, keepDays: config.keepStagedDays,
            secondaryRoot: config.secondaryDestPath, deletionStore: .forConfig(config),
            protection: maintenanceProtection)
    }

    private func resumeAfterReinsert(_ volume: CandidateVolume) async {
        guard let runner else { return }
        let card = volume.info
        let generation = cardRemovalGeneration
        guard resumingCardGeneration != generation else { return }
        resumingCardGeneration = generation
        defer { if resumingCardGeneration == generation { resumingCardGeneration = nil } }
        func isCurrent() -> Bool {
            self.runner === runner && cardRemovalGeneration == generation && awaitingReinsert.contains(card.volumeUUID)
        }
        guard let record = await journal.session(id: runner.sessionID), isCurrent() else { return }
        let isOriginal = await matchesReinsertedCard(card, runner: runner, token: record.cardSessionToken)
        guard isCurrent() else { return }
        guard isOriginal else {
            emit(.attention(AttentionItem(severity: .error, title: "Insert the original card",
                detail: "The session can only resume with the original card in its original reader. Nothing was copied or erased from this card.")))
            return
        }
        let needsScan = await runner.needsReinsertScan
        guard isCurrent() else { return }
        if !needsScan {
            awaitingReinsert.remove(card.volumeUUID)
            lastVolume = volume
            handledThisInsertion.insert(card.volumeUUID)
            await runner.cardReturned(bsdName: card.bsdName)
            return
        }
        let config = await configProvider()
        guard isCurrent() else { return }
        emit(.phase(.scanning))
        let preparation = PreparationTracker()
        let sampler = samplePreparation(preparation)
        defer { sampler.cancel() }
        let planner = IngestPlanner(router: DateFolderRouter(layout: config.dateFolderLayout))
        let scope = config.ingestScope
        let cardRoot = URL(fileURLWithPath: card.mountPath, isDirectory: true)
        let scanned = await Task.detached(priority: .userInitiated) {
            planner.scan(cardRoot: cardRoot, scope: scope, progress: preparation)
        }.value
        var original = record.files
        while isCurrent() {
            let plan = await planner.merge(scanned: scanned, into: original, preservingInFlight: true, progress: preparation)
            let stillOriginal = await matchesReinsertedCard(card, runner: runner, token: record.cardSessionToken)
            guard isCurrent() else { return }
            guard stillOriginal else {
                emit(.phase(.pausedCardGone))
                return
            }
            if await runner.acceptReinsert(plan.files, replacing: original, bsdName: card.bsdName) {
                guard isCurrent() else { return }
                lastVolume = volume
                handledThisInsertion.insert(card.volumeUUID)
                awaitingReinsert.remove(card.volumeUUID)
                return
            }
            guard let latest = await journal.session(id: runner.sessionID) else { return }
            original = latest.files
        }
    }

    private func matchesReinsertedCard(_ card: CardInfo, runner: SessionRunner, token: String?) async -> Bool {
        // The runner's source paths stay rooted at the original mount point.
        guard card.mountPath == runner.card.mountPath, cardPresenceCheck(card) else { return false }
        // Old transfer records may predate card markers. Preserve that compatibility.
        if token == nil {
            guard card.bsdName == runner.card.bsdName else { return false }
            if !runner.wipeOnly { return true }
        }
        let actual = await BackgroundWork.run(priority: .userInitiated) { self.readCardToken(card.mountPath) }
        return actual == token && cardPresenceCheck(card)
    }

    // MARK: - Misc intents

    enum WipeCountdownAction { case request, confirm, resume }

    func controlWipeCountdown(sessionID: UUID, action: WipeCountdownAction) async {
        guard let runner, runner.sessionID == sessionID else { return }
        switch action {
        case .request: await runner.requestWipeNow()
        case .confirm: await runner.confirmWipeNow()
        case .resume: await runner.resumeWipeCountdown()
        }
    }

    func cancel() async {
        if let clearCardTask { clearCardTask.cancel() }
        else { await runner?.cancel() }
    }

    func eject() async {
        guard clearCardTask == nil else { return }
        if let runner {
            await runner.ejectCard()
        } else if let lastVolume {
            try? await watcher.unmountAndEject(bsdName: lastVolume.info.bsdName)
        }
    }

    func retry() async {
        guard runner == nil, !startingSession, clearCardTask == nil, let lastVolume else { return }
        // Fresh session over the same card: files already on the NAS settle as
        // hash-proven skippedDuplicate, so a retry only pays a card re-read.
        await startSession(lastVolume)
    }

    func retryWipe(sessionID: UUID) async {
        guard runner == nil, !startingSession, !libraryMigrationBlocksIngest() else { return }
        startingSession = true
        invalidateCardClear()
        maintenanceProtection.setBusy(true)
        cleanupTask?.cancel()
        defer {
            startingSession = false
            if runner == nil {
                maintenanceProtection.setBusy(false)
                scheduleIdleCleanup()
            }
        }
        guard var record = await journal.historySession(id: sessionID), record.canRetryWipe else {
            emit(.attention(AttentionItem(severity: .error, title: "Cannot retry erasure",
                detail: "This transfer is not fully verified. Retry the transfer before erasing the card.")))
            return
        }
        let volume = lastVolume?.info.volumeUUID == record.cardVolumeUUID ? lastVolume
            : pendingCandidates[record.cardVolumeUUID]
        guard let volume, cardPresenceCheck(volume.info),
              await Task.detached(priority: .userInitiated, operation: {
                  (try? String(contentsOf: URL(fileURLWithPath: volume.info.mountPath)
                    .appendingPathComponent(Paths.cardSessionMarkerName), encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
              }).value == record.cardSessionToken else {
            emit(.attention(AttentionItem(severity: .error, title: "Insert the original card",
                detail: "Retry wipe only works on the card from this transfer. Nothing was copied or erased.")))
            return
        }
        let config = await configProvider()
        record.wipeReport = nil
        record.endedAt = nil
        do { try await journal.begin(record) }
        catch {
            emit(.attention(AttentionItem(severity: .error, title: "Cannot retry erasure",
                detail: "The saved file list could not be written safely. \(error.localizedDescription)")))
            return
        }
        lastVolume = volume
        pendingCandidates.removeValue(forKey: record.cardVolumeUUID)
        emit(.sessionStarted(sessionID: record.id, card: volume.info, resumed: false))
        emit(.planned(files: record.fileCount, bytes: record.files.reduce(0) { $0 + $1.size }))
        launchRunner(sessionID: record.id, card: volume.info, config: config,
                     staging: StagingStore(rootPath: config.stagingRootPath), wipeOnly: true)
    }

    // MARK: - Manual clear after a missing source

    private func invalidateCardClear() {
        clearCardOrigin = nil
        if clearCardOffer != nil {
            clearCardOffer = nil
            emit(.clearCardOffer(nil))
        }
    }

    func confirmClearCard(offerID: UUID) async {
        guard runner == nil, !startingSession, let offer = clearCardOffer, offer.id == offerID,
              let origin = clearCardOrigin, origin.sessionID == offer.sessionID,
              let insertion = origin.volume.insertion else { return }
        // Reserve the transfer slot and consume this offer before any suspension.
        // Keep its origin while running so an unmount can also cancel the task.
        startingSession = true
        clearCardOffer = nil
        emit(.clearCardOffer(nil))
        maintenanceProtection.setBusy(true)
        cleanupTask?.cancel()
        let task = Task { await performCardClear(offer, insertion: insertion) }
        clearCardTask = task
        await task.value
        clearCardTask = nil
        invalidateCardClear()
        startingSession = false
        await startQueuedCardIfPossible()
    }

    private func performCardClear(_ offer: ClearCardOffer, insertion: CardInsertion) async {
        let card = offer.card
        let tracker = VerificationTracker()
        let emit = self.emit
        emit(.phase(.verifyingDestination))
        let verificationUpdates = Task {
            while !Task.isCancelled {
                var progress = ProgressSnapshot()
                progress.verification = tracker.snapshot()
                emit(.progress(progress))
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
        defer { verificationUpdates.cancel() }

        do {
            guard !libraryMigrationBlocksIngest(),
                  let record = await journal.historySession(id: offer.sessionID),
                  let plan = ClearCardPlan(record: record), plan.missingPaths == offer.missingPaths,
                  record.cardVolumeUUID == card.volumeUUID, let token = record.cardSessionToken else {
                throw OffloadError(.internalError("The failed transfer is no longer eligible."))
            }
            let config = await configProvider()
            let watcher = self.watcher
            let (source, destinations) = try await ChunkedIO.blocking {
                let source = try ClearCardSource(cardRoot: card.mountPath, token: token,
                    isCurrent: { watcher.isOriginalInsertion(insertion) })
                let destinations = try ClearCardDestinations(record: record, config: config, card: card,
                                                             sourceDevice: source.device)
                return (source, destinations)
            }
            tracker.reset(files: plan.survivors, label: "Checking card files")
            let deletions = try await source.prepare(plan: plan, tracker: tracker)
            let backups = try await destinations.verify(files: plan.survivors, tracker: tracker)
            verificationUpdates.cancel()
            let currentConfig = await configProvider()
            guard !libraryMigrationBlocksIngest(), config.nasRootPath == currentConfig.nasRootPath,
                  config.secondaryDestPath == currentConfig.secondaryDestPath,
                  config.stagingRootPath == currentConfig.stagingRootPath,
                  config.nasExpectedMntFromName == currentConfig.nasExpectedMntFromName,
                  config.testAllowLocalNAS == currentConfig.testAllowLocalNAS else {
                throw OffloadError(.internalError("The backup settings changed during verification."))
            }
            try await ChunkedIO.blocking { try backups.validate() }
            try Task.checkCancellation()
            try await journal.beginCardClear(record)

            emit(.erasureProgress(ErasureProgress(filesCleared: 0, filesTotal: deletions.count)))
            emit(.phase(.wiping))
            let result: Wiper.Result
            do {
                result = try await source.execute(plan: plan, deletions: deletions, journal: journal,
                                                  sessionID: record.id, validateBackup: { fileID in
                    try backups.validate(fileID: fileID)
                }, onProgress: { cleared, total in
                    emit(.erasureProgress(ErasureProgress(filesCleared: cleared, filesTotal: total)))
                })
            } catch {
                result = Wiper.Result(filesDeleted: 0, stoppedEarly: error.localizedDescription)
            }
            await finishCardClear(record: record, result: result, expected: deletions.count)
        } catch {
            let detail = error is CancellationError ? "The check was canceled before any files were cleared." : error.localizedDescription
            emit(.attention(AttentionItem(severity: .warning, title: "Card was left untouched", detail: detail)))
            emit(.phase(.doneWipeBlocked))
        }
    }

    private func finishCardClear(record: SessionRecord, result: Wiper.Result, expected: Int) async {
        let stopped = result.stoppedEarly ?? (result.filesDeleted == expected ? nil : "Some approved files remain on the card.")
        let report = WipeReport(ran: true, filesDeleted: result.filesDeleted,
                                blockers: stopped.map { [$0] } ?? [], finishedAt: Date(),
                                manuallyClearedAfterSourceLoss: true)
        await journal.setWipeReport(report, in: record.id)
        var updated = await journal.session(id: record.id) ?? record
        updated.wipeReport = report
        var historyNote = ""
        do { try await journal.complete(record.id) }
        catch { historyNote = " The clear result could not be saved to History." }
        if let stopped {
            emit(.attention(AttentionItem(severity: .warning, title: "Card clear stopped",
                detail: "\(result.filesDeleted) of \(expected) files cleared. \(stopped)\(historyNote)",
                cardWiped: result.filesDeleted > 0)))
        } else {
            emit(.cardClearedAfterFailedTransfer(updated, AttentionItem(severity: .info, title: "Card cleared",
                detail: "\(result.filesDeleted) verified files cleared. The missing files are still recorded as failed.\(historyNote)",
                cardWiped: true)))
        }
        emit(.phase(.doneWipeBlocked))
    }

}
