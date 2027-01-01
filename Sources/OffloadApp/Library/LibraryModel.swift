import SwiftUI
import Observation
import OffloadCore
import OffloadEngine

/// Which parts of a RAW+JPEG item a delete should remove.
enum DeleteScope: Sendable { case all, rawOnly, jpegOnly }

/// Grid sort order (culling).
enum SortOrder: String, CaseIterable, Sendable {
    case nameAsc, nameDesc, dateNewest, dateOldest, sizeDesc, ratingDesc
    var label: String {
        switch self {
        case .nameAsc: "Name (A–Z)"; case .nameDesc: "Name (Z–A)"
        case .dateNewest: "Newest first"; case .dateOldest: "Oldest first"
        case .sizeDesc: "Largest first"; case .ratingDesc: "Highest rated"
        }
    }
}

/// Grid flag filter (culling).
enum FlagFilter: String, CaseIterable, Sendable {
    case all, picks, unrejected
    var label: String {
        switch self { case .all: "All"; case .picks: "Picks only"; case .unrejected: "Hide rejected" }
    }
}

/// One tile in the grid. A RAW+JPEG pair collapses into a single item: the JPEG
/// is shown, the RAW rides along (openable via right-click, deleted with it).
struct DisplayItem: Identifiable, Sendable {
    let id: String
    let isFolder: Bool
    let primary: LibraryEntry       // folder, or the shown photo (JPEG preferred)
    let raw: LibraryEntry?
    let all: [LibraryEntry]         // every file this item represents

    init(folder: LibraryEntry) {
        id = folder.id; isFolder = true; primary = folder; raw = nil; all = [folder]
    }
    init(group: [LibraryEntry]) {
        let p = LibraryModel.pickPrimary(group)
        id = p.id; isFolder = false; primary = p
        raw = group.first { if case .media(.raw) = $0.kind { return true }; return false }
        all = group
    }

    /// The display photo in this item, if any.
    var photo: LibraryEntry? {
        all.first { if case .media(.photo) = $0.kind { return true }; return false }
    }
    /// A RAW that is a *distinct companion* to the shown photo — nil when the item
    /// is RAW-only (there the RAW is the primary, not a companion). This is the
    /// correct "is there a separate RAW" signal; `raw != nil` alone is true even for
    /// a lone RAW, which is what mislabeled RAW-only files as "JPEG + RAW".
    var rawCompanion: LibraryEntry? {
        guard let raw, raw.id != primary.id else { return nil }
        return raw
    }
    /// True when the item bundles both a display photo and a distinct RAW.
    var isRawJpegPair: Bool { photo != nil && rawCompanion != nil }
}

/// Drives the Library window: which source (NAS or card), the current folder
/// path within it, the entries to show, and the progressive media count.
@MainActor @Observable
final class LibraryModel {
    static let deletionRecoveryHint = "Uses macOS Trash, or Deleted Photos on the NAS for recovery."
    enum Source: Equatable { case nas, card, favorites, faces }
    struct FolderLoad {
        enum Stage { case findingFolder, listing, checking(LibraryBrowser.BrowseProgress) }
        let stage: Stage
        let updatedAt: Date = .now
    }
    private enum FolderBrowseUpdate: Sendable {
        case progress(LibraryBrowser.BrowseProgress)
        case finished(Result<[LibraryEntry], Error>)
    }

    var source: Source = .nas
    private(set) var pathStack: [URL] = []       // root … current
    private(set) var entries: [LibraryEntry] = [] { didSet { rebuildDisplayed() } }
    private(set) var loading = false
    private(set) var folderLoad: FolderLoad?
    private(set) var loadError: String?
    // Cached grouping of displayedEntries, rebuilt ONLY when entries/searchResults
    // change — so selection taps, tag updates during Analyze, and grid re-renders
    // read O(1) instead of re-running the O(n) dictionary grouping every time.
    private(set) var displayedItems: [DisplayItem] = []
    private(set) var photoItems: [DisplayItem] = []
    private(set) var folderItems: [DisplayItem] = []

    // Favorites: a set of absolute photo paths (persisted), and the grouped,
    // date-sorted photos shown in the Favorites timeline.
    private(set) var favoritePaths: Set<String> = []
    private(set) var favoriteItems: [DisplayItem] = []

    // Culling: per-photo star ratings + pick/reject flags (persisted), plus the
    // current sort + filter for the grid.
    private(set) var ratings: [String: Int] = [:]      // path → 1…5
    private(set) var flags: [String: PhotoFlag] = [:]  // path → pick/reject
    var sortOrder: SortOrder = .nameAsc { didSet { if sortOrder != oldValue { rebuildDisplayed() } } }
    var minRating: Int = 0 { didSet { if minRating != oldValue { rebuildDisplayed() } } }
    var flagFilter: FlagFilter = .all { didSet { if flagFilter != oldValue { rebuildDisplayed() } } }
    // Pinned folders (absolute paths, ordered) shown in the sidebar for quick access.
    private(set) var pinnedFolders: [String] = []
    // Per-identity photo counts for the Faces gallery.
    private(set) var identityCounts: [UUID: Int] = [:]

    // Overview counts for the current source root.
    private(set) var totalMedia: Int?
    private(set) var totalBytes: Int64 = 0
    private(set) var countComplete = false
    private(set) var countUnavailable = false
    private(set) var volumeTitle: String?
    private(set) var freeBytes: Int64 = 0
    private(set) var totalVolumeBytes: Int64 = 0
    private(set) var mounted = false

    // Set when a delete couldn't complete (read-only volume, locked/in-use file, …)
    // so the UI can surface it, instead of the file silently reappearing on reload.
    var deleteError: String?
    var deleteNotice: String?
    private(set) var deleting = false
    var persistenceError: String?

    // Content search / AI analysis.
    var searchText = "" { didSet { if searchText != oldValue { runSearch() } } }
    private(set) var searchResults: [LibraryEntry]? { didSet { rebuildDisplayed() } }      // nil = not searching
    private(set) var analyzing = false
    private(set) var analyzeDone = 0
    private(set) var analyzeTotal = 0
    private(set) var analyzeError: String?
    /// Paths with a deep (AI) analysis — drives the tile "analyzed" badge.
    private(set) var aiDonePaths: Set<String> = []
    private(set) var suggestions: [(tag: String, count: Int)] = []
    private(set) var tagsByPath: [String: [String]] = [:]   // for tile overlays

    // Faces & pets (opt-in "Find Faces" pass; embeddings + names stay on this Mac).
    private(set) var findingFaces = false
    private(set) var facesDone = 0
    private(set) var facesTotal = 0
    private(set) var identities: [Identity] = []
    private(set) var faceUnnamed = 0
    // Active people/pets filter label (nil = not filtering). Drives the filter chip;
    // reuses searchResults to show the matching photos in the grid.
    private(set) var faceFilterLabel: String?
    var facesSummary: String? {
        guard !identities.isEmpty || faceUnnamed > 0 else { return nil }
        var parts: [String] = []
        if !identities.isEmpty { parts.append("\(identities.count) named") }
        if faceUnnamed > 0 { parts.append("\(faceUnnamed) to review") }
        return parts.joined(separator: " · ")
    }

    private let browser = LibraryBrowser()
    @ObservationIgnored private let cardHasDCIM: @Sendable (URL) -> Bool
    @ObservationIgnored private let browseDirectory: @Sendable (URL, @Sendable (LibraryBrowser.BrowseProgress) -> Void) -> Result<[LibraryEntry], Error>
    let photoIndex = PhotoIndex()
    let faceIndex = FaceIndex()
    let identityIndex = IdentityIndex()
    private let faceDetector = FaceDetector()
    @ObservationIgnored private var faceTask: Task<Void, Never>?
    @ObservationIgnored private var faceEpoch = 0
    @ObservationIgnored private var browseTask: Task<Void, Never>?
    @ObservationIgnored private var browseEpoch = 0
    @ObservationIgnored private var cardHomePending = false
    @ObservationIgnored private var volumeTask: Task<Void, Never>?
    @ObservationIgnored private var volumeEpoch = 0
    @ObservationIgnored private var countTask: Task<Void, Never>?
    @ObservationIgnored private var analyzeTask: Task<Void, Never>?
    @ObservationIgnored private var analyzeEpoch = 0
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var suggestionTask: Task<Void, Never>?
    @ObservationIgnored private var indexScopeTasks: [String: Task<[String], Never>] = [:]
    @ObservationIgnored private var nasRootPath: String
    @ObservationIgnored private var cardRootPath: String?
    @ObservationIgnored private(set) var dateFolderLayouts: [DateFolderLayout]
    @ObservationIgnored private var activeDateFolderLayout: DateFolderLayout

    @ObservationIgnored private var aiConfigProvider: () -> AppConfig

    init(nasRootPath: String, cardRootPath: String?,
         dateFolderLayouts: [DateFolderLayout] = DateFolderLayout.presets,
         activeDateFolderLayout: DateFolderLayout = .nestedNumeric,
         aiConfigProvider: @escaping () -> AppConfig = { AppConfig.load() },
         cardHasDCIM: @escaping @Sendable (URL) -> Bool = { dcim in
             var isDirectory: ObjCBool = false
             return FileManager.default.fileExists(atPath: dcim.path, isDirectory: &isDirectory) && isDirectory.boolValue
         },
         browseDirectory: @escaping @Sendable (URL, @Sendable (LibraryBrowser.BrowseProgress) -> Void) -> Result<[LibraryEntry], Error> = { url, progress in
             Result { try LibraryBrowser().browseChecked(url, progress: progress) }
         }) {
        self.aiConfigProvider = aiConfigProvider
        self.cardHasDCIM = cardHasDCIM
        self.browseDirectory = browseDirectory
        self.nasRootPath = nasRootPath
        self.cardRootPath = cardRootPath
        self.dateFolderLayouts = dateFolderLayouts
        self.activeDateFolderLayout = activeDateFolderLayout
        self.hasCard = cardRootPath != nil
        favoritePaths = Set(JSONIO.loadGuarded([String].self, from: Paths.favoritesFile) ?? [])
        pinnedFolders = JSONIO.loadGuarded([String].self, from: Paths.pinnedFoldersFile) ?? []
        let cull = JSONIO.loadGuarded(CullData.self, from: Paths.cullFile)
        ratings = cull?.ratings ?? [:]
        flags = cull?.flags ?? [:]
    }

    /// Whether a card is mounted. Stored (not computed off the @ObservationIgnored
    /// cardRootPath) so the sidebar's "SD Card" row reactively appears AND disappears
    /// — a computed getter over ignored state never re-evaluates when the card leaves.
    private(set) var hasCard: Bool
    var currentDir: URL? { pathStack.last }
    var rootURL: URL? { pathStack.first }

    /// Header title for the current source — the mounted volume's own name (so it
    /// reads correctly on anyone's machine, not a hard-coded NAS name), or "SD Card".
    var sourceTitle: String {
        switch source {
        case .favorites: return "Favorites"
        case .faces: return "Faces"
        case .card: return "SD Card"
        case .nas:
            guard let root = rootURL else { return "Photos" }
            return volumeTitle ?? root.lastPathComponent
        }
    }

    /// Breadcrumb labels (root shown as the source name).
    var breadcrumb: [(label: String, index: Int)] {
        pathStack.enumerated().map { i, url in
            (i == 0 ? (source == .nas ? "Photos" : "Card") : url.lastPathComponent, i)
        }
    }

    /// A human-readable label for the currently-open date folder, e.g.
    /// "Saturday, July 4th, 2026" for 2026/07/04, "July 2026" for a month,
    /// "2026" for a year — nil at the root or in a non-date folder (e.g. a card).
    var currentDateLabel: String? {
        guard source == .nas, let root = rootURL, let dir = currentDir, dir.path != root.path else { return nil }
        return DateFolders.headerLabel(folderPath: dir.path, rootPath: root.path, layouts: dateFolderLayouts)
    }

    func update(nasRootPath: String, cardRootPath: String?, dateFolderLayouts: [DateFolderLayout]? = nil,
                activeDateFolderLayout: DateFolderLayout? = nil) {
        let cardChanged = self.cardRootPath != cardRootPath
        if self.nasRootPath != nasRootPath || cardChanged { indexScopeTasks.removeAll() }
        self.nasRootPath = nasRootPath
        self.cardRootPath = cardRootPath
        if let dateFolderLayouts { self.dateFolderLayouts = dateFolderLayouts }
        if let activeDateFolderLayout { self.activeDateFolderLayout = activeDateFolderLayout }
        self.hasCard = cardRootPath != nil
        if source == .card && cardRootPath == nil {
            select(.nas)               // card ejected while viewing it
        } else if cardChanged && source == .card, let root = cardRootPath {
            openCardRoot(root)
        }
    }

    /// Apply the engine's identity-aware NAS verdict. A plain `statfs` is not
    /// enough here because a ghost local folder or the wrong mounted share must
    /// remain unavailable. When the expected share returns, reload the visible
    /// folder automatically instead of requiring a manual Refresh.
    func setNASAvailable(_ available: Bool) {
        guard source == .nas, let root = rootURL else { return }
        if !available {
            indexScopeTasks.removeAll()
            countTask?.cancel()
            browseTask?.cancel()
            browseEpoch += 1
            volumeTask?.cancel()
            volumeEpoch += 1
            mounted = false
            freeBytes = 0
            totalVolumeBytes = 0
            loading = false
            folderLoad = nil
            entries = []
            return
        }
        let wasMounted = mounted
        mounted = true
        refreshVolumeStats(root)
        guard !wasMounted, !loading else { return }
        loadEntries()
        startCount(root)
    }

    func select(_ newSource: Source) {
        guard newSource != source || pathStack.isEmpty else { return }
        browseTask?.cancel()
        browseEpoch += 1
        folderLoad = nil
        cardHomePending = false
        countTask?.cancel()
        volumeTask?.cancel()
        volumeEpoch += 1
        source = newSource
        switch newSource {
        case .nas:
            let root = URL(fileURLWithPath: nasRootPath, isDirectory: true)
            openRoot(root, deferBrowse: true)
            let epoch = browseEpoch
            let layout = activeDateFolderLayout
            browseTask?.cancel()
            browseTask = Task { [weak self] in
                let target = await BackgroundWork.run {
                    Self.nasHomeFolder(root: root, layout: layout)
                }
                guard let self, !Task.isCancelled, self.browseEpoch == epoch else { return }
                self.pathStack = Self.pathStack(from: root, to: target)
                self.loadEntries()
            }
        case .card:
            guard let card = cardRootPath else { return }
            openCardRoot(card)
        case .favorites:
            loadFavorites()
        case .faces:
            loadFaces()
        }
    }

    private func openCardRoot(_ path: String) {
        browseTask?.cancel()
        browseEpoch += 1
        let epoch = browseEpoch
        countTask?.cancel()
        volumeTask?.cancel()
        volumeEpoch += 1
        clearSelection()
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let dcim = root.appendingPathComponent("DCIM", isDirectory: true)
        pathStack = [root]
        entries = []
        searchText = ""
        searchResults = nil
        loading = true
        loadError = nil
        folderLoad = FolderLoad(stage: .findingFolder)
        cardHomePending = true
        let cardHasDCIM = self.cardHasDCIM
        browseTask = Task { [weak self] in
            let home = await BackgroundWork.run(priority: .userInitiated) { cardHasDCIM(dcim) ? dcim : root }
            guard let self, !Task.isCancelled, self.browseEpoch == epoch else { return }
            self.openRoot(home)
        }
    }

    // MARK: - Favorites

    func isFavorite(_ path: String) -> Bool { favoritePaths.contains(path) }

    /// Toggle a photo's favorite state (keyed by the shown photo's path), persist,
    /// and refresh the timeline if it's on screen.
    func toggleFavorite(_ item: DisplayItem) {
        let path = item.primary.id
        if favoritePaths.contains(path) { favoritePaths.remove(path) } else { favoritePaths.insert(path) }
        saveFavorites()
        if source == .favorites { loadFavorites() }
    }

    private func saveSnapshot<T: Encodable & Sendable>(_ value: T, to file: URL) {
        OrderedJSONWriter.shared.save(value, to: file) { [weak self] message in
            Task { @MainActor in self?.persistenceError = "Couldn’t save library changes. Retrying automatically. \(message)" }
        }
    }

    private func saveMetadata() async {
        let photoSaved = await photoIndex.save()
        let facesSaved = await faceIndex.save()
        let identitiesSaved = await identityIndex.save()
        if !photoSaved || !facesSaved || !identitiesSaved {
            persistenceError = "Couldn’t save photo or face metadata. Changes remain in memory. Free local disk space or check folder permissions, then choose Retry Save before quitting."
        }
    }

    func retryMetadataSave() {
        persistenceError = nil
        Task {
            await saveMetadata()
            let saved = await Task.detached { OrderedJSONWriter.shared.flush() }.value
            if !saved { persistenceError = "Couldn’t save library changes. Free local disk space or check folder permissions and retry." }
        }
    }

    private func saveFavorites() {
        let arr = Array(favoritePaths)
        saveSnapshot(arr, to: Paths.favoritesFile)
    }

    // MARK: - Culling (ratings + flags)

    func rating(for item: DisplayItem) -> Int {
        ratings[item.primary.id] ?? item.all.lazy.compactMap { self.ratings[$0.id] }.first ?? 0
    }
    func flag(for item: DisplayItem) -> PhotoFlag? {
        flags[item.primary.id] ?? item.all.lazy.compactMap { self.flags[$0.id] }.first
    }

    /// Set a star rating (0 clears). If the active filter would now hide it, the grid
    /// re-filters. Applies to the current selection if the item is part of it.
    func setRating(_ stars: Int, for item: DisplayItem) {
        let targets = selection.contains(item.id) && selection.count > 1
            ? photoItems.filter { selection.contains($0.id) } : [item]
        let clamped = max(0, min(5, stars))
        for t in targets {
            if clamped == 0 { ratings.removeValue(forKey: t.primary.id) } else { ratings[t.primary.id] = clamped }
        }
        saveCull()
        if minRating > 0 || sortOrder == .ratingDesc { rebuildDisplayed() }
    }

    /// Toggle a pick/reject flag (tapping the same flag clears it).
    func toggleFlag(_ flag: PhotoFlag, for item: DisplayItem) {
        let targets = selection.contains(item.id) && selection.count > 1
            ? photoItems.filter { selection.contains($0.id) } : [item]
        // If any target lacks this flag, set it on all; else clear it on all.
        let shouldSet = targets.contains { flags[$0.primary.id] != flag }
        for t in targets {
            if shouldSet { flags[t.primary.id] = flag } else { flags.removeValue(forKey: t.primary.id) }
        }
        saveCull()
        if flagFilter != .all { rebuildDisplayed() }
    }

    /// Rejected photos in the current folder (ignores the active filter, so you can
    /// still purge them even while "Hide rejected" is on).
    var rejectedInFolder: [DisplayItem] {
        Self.groupPhotos(displayedEntries.filter { !$0.isFolder }).filter { flags[$0.primary.id] == .reject }
    }

    func deleteRejected() async {
        let rejected = rejectedInFolder
        for item in rejected {
            await delete(item, scope: .all)
            flags.removeValue(forKey: item.primary.id)
            ratings.removeValue(forKey: item.primary.id)
        }
        saveCull()
    }

    /// Apply a rating to the whole current selection (for the selection bar / grid).
    func rateSelection(_ stars: Int) {
        let targets = photoItems.filter { selection.contains($0.id) }
        guard !targets.isEmpty else { return }
        let clamped = max(0, min(5, stars))
        for t in targets {
            if clamped == 0 { ratings.removeValue(forKey: t.primary.id) } else { ratings[t.primary.id] = clamped }
        }
        saveCull()
        if minRating > 0 || sortOrder == .ratingDesc { rebuildDisplayed() }
    }

    func flagSelection(_ flag: PhotoFlag) {
        let targets = photoItems.filter { selection.contains($0.id) }
        guard !targets.isEmpty else { return }
        let shouldSet = targets.contains { flags[$0.primary.id] != flag }
        for t in targets { if shouldSet { flags[t.primary.id] = flag } else { flags.removeValue(forKey: t.primary.id) } }
        saveCull()
        if flagFilter != .all { rebuildDisplayed() }
    }

    private func saveCull() {
        let data = CullData(ratings: ratings, flags: flags)
        saveSnapshot(data, to: Paths.cullFile)
    }

    /// Capture date for timeline grouping — parsed from any recognized date-folder
    /// layout, falling back to the file's modified date.
    func timelineDate(_ item: DisplayItem) -> Date {
        let folder = (item.primary.id as NSString).deletingLastPathComponent
        let comps = DateFolders.relComponents(folder, root: nasRootPath)
        return DateFolderLayout.firstParse(folderPath: comps.joined(separator: "/"), layouts: dateFolderLayouts)?.date
            ?? DateFolders.date(from: comps)
            ?? item.primary.modified
    }

    /// Build the Favorites timeline: resolve favorite paths to entries (dropping any
    /// currently unavailable), group RAW+JPEG, and sort oldest → newest by capture date.
    func loadFavorites() {
        source = .favorites
        browseTask?.cancel()
        browseEpoch += 1
        folderLoad = nil
        countTask?.cancel()
        volumeTask?.cancel()
        volumeEpoch += 1
        pathStack = []
        searchText = ""
        searchResults = nil
        loading = true
        favoriteItems = []
        let paths = Array(favoritePaths)
        let epoch = browseEpoch
        browseTask = Task { [weak self] in
            guard let self else { return }
            let existing = await Task.detached(priority: .userInitiated) {
                paths.filter { FileManager.default.fileExists(atPath: $0) }
            }.value
            let built = await self.entries(forPaths: existing)
            guard !Task.isCancelled, self.browseEpoch == epoch else { return }
            let photos = Self.groupPhotos(built).sorted { self.timelineDate($0) < self.timelineDate($1) }
            self.favoriteItems = photos
            self.totalMedia = photos.count
            self.totalBytes = photos.reduce(0) { acc, it in acc + it.all.reduce(0) { $0 + $1.size } }
            self.countComplete = true
            self.loading = false
        }
    }

    // MARK: - Faces gallery

    /// Show the Faces source: a gallery of every named person/pet. Loads the
    /// identities and their photo counts.
    func loadFaces() {
        source = .faces
        browseTask?.cancel()
        browseEpoch += 1
        folderLoad = nil
        countTask?.cancel()
        volumeTask?.cancel()
        volumeEpoch += 1
        pathStack = []
        searchText = ""
        searchResults = nil
        faceFilterLabel = nil
        Task { [weak self] in
            guard let self else { return }
            await self.refreshFaceState()
            // One pass over byPath, not one per identity.
            self.identityCounts = await self.faceIndex.identityCounts()
        }
    }

    /// Open a named person/pet: jump to the NAS source with that identity's filter
    /// applied — reuses the grid, viewer, and filter chip.
    func showIdentity(_ id: UUID) {
        if source != .nas { select(.nas) }
        filterByIdentity(id)
    }

    // MARK: - Pinned folders

    func isPinned(_ path: String) -> Bool { pinnedFolders.contains(path) }

    func togglePin(_ folder: DisplayItem) {
        let path = folder.primary.id
        if let i = pinnedFolders.firstIndex(of: path) { pinnedFolders.remove(at: i) }
        else { pinnedFolders.append(path) }
        savePinned()
    }

    func unpin(_ path: String) {
        pinnedFolders.removeAll { $0 == path }
        savePinned()
    }

    private func savePinned() {
        let arr = pinnedFolders
        saveSnapshot(arr, to: Paths.pinnedFoldersFile)
    }

    /// Short sidebar label for a pinned folder — a friendly date for a date folder,
    /// else the folder's own name.
    func pinLabel(_ path: String) -> String {
        let comps = DateFolders.relComponents(path, root: nasRootPath)
        if let parsed = DateFolderLayout.firstParse(folderPath: comps.joined(separator: "/"), layouts: dateFolderLayouts) {
            let d = parsed.date
            let f = DateFormatter(); f.locale = .current
            switch parsed.precision {
            case .year: f.setLocalizedDateFormatFromTemplate("yyyy")
            case .month: f.setLocalizedDateFormatFromTemplate("LLLyyyy")
            case .day: f.setLocalizedDateFormatFromTemplate("MMMdyyyy")
            }
            return f.string(from: d)
        }
        return (path as NSString).lastPathComponent
    }

    /// Navigate straight to a pinned folder (NAS source, full breadcrumb path).
    func openPinned(_ path: String) {
        let root = URL(fileURLWithPath: nasRootPath, isDirectory: true)
        source = .nas
        searchText = ""
        searchResults = nil
        faceFilterLabel = nil
        pathStack = Self.pathStack(from: root, to: URL(fileURLWithPath: path, isDirectory: true))
        refreshVolumeStats(root)
        loadEntries()
        startCount(root)
        refreshSuggestions()
        Task { await refreshFaceState() }
    }

    private static func pathStack(from root: URL, to target: URL) -> [URL] {
        let rootC = root.pathComponents, tgtC = target.pathComponents
        guard tgtC.count >= rootC.count, Array(tgtC.prefix(rootC.count)) == rootC else { return [root] }
        var stack = [root]; var cur = root
        for comp in tgtC[rootC.count...] {
            cur = cur.appendingPathComponent(comp, isDirectory: true)
            stack.append(cur)
        }
        return stack
    }

    /// Open a source root. `drillTo`, when given and under `root`, lands the view
    /// deeper in the tree while keeping `root` as the true root — so breadcrumbs,
    /// the library total, volume stats, and search prefixes all still key off the
    /// real root, only the *displayed* folder is the deeper one.
    private func openRoot(_ root: URL, drillTo target: URL? = nil, deferBrowse: Bool = false) {
        cardHomePending = false
        indexScopeTasks.removeAll()
        volumeTitle = nil
        pathStack = target.map { Self.pathStack(from: root, to: $0) } ?? [root]
        searchText = ""
        searchResults = nil
        refreshVolumeStats(root)
        if deferBrowse {
            loading = true
            loadError = nil
            folderLoad = FolderLoad(stage: .findingFolder)
            entries = []
        } else {
            loadEntries()
        }
        startCount(root)
        refreshSuggestions()
        Task { await refreshFaceState() }
    }

    /// Where the NAS view opens by default: the closest current-date parent folder
    /// when it already exists on the NAS (the daily driver's most-recent shoots),
    /// falling back to the root when it doesn't. Checked against the live
    /// filesystem so a not-yet-created month simply lands on root.
    nonisolated private static func nasHomeFolder(root: URL, layout: DateFolderLayout) -> URL {
        var comps = layout.folderPath(for: Date()).split(separator: "/").map(String.init)
        if comps.count <= 1 { return root }
        comps.removeLast()   // land at the closest stable parent, never a single day
        while !comps.isEmpty {
            let candidate = comps.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
            comps.removeLast()
        }
        return root
    }

    /// What the grid shows: content-search results when searching, else the
    /// current folder's contents.
    var displayedEntries: [LibraryEntry] { searchResults ?? entries }
    var isSearching: Bool { searchResults != nil }

    /// Grid items with RAW+JPEG pairs collapsed. Folders first, then photos.
    private func rebuildDisplayed() {
        let selectedGroups = Set(selection.map(Self.groupKey))
        let anchorGroup = anchorID.map(Self.groupKey)
        var folders: [DisplayItem] = []
        var media: [LibraryEntry] = []
        for e in displayedEntries {
            if e.isFolder { folders.append(DisplayItem(folder: e)) } else { media.append(e) }
        }
        let photos = applySort(applyCullFilter(Self.groupPhotos(media)))
        folderItems = folders
        photoItems = photos
        displayedItems = folders + photos
        if !selectedGroups.isEmpty {
            selection = Set(photos.filter { selectedGroups.contains(Self.groupKey($0.id)) }.map(\.id))
        }
        if let anchorGroup {
            anchorID = photos.first { Self.groupKey($0.id) == anchorGroup }?.id
        }
    }

    private func applyCullFilter(_ items: [DisplayItem]) -> [DisplayItem] {
        guard minRating > 0 || flagFilter != .all else { return items }
        return items.filter { item in
            if minRating > 0, rating(for: item) < minRating { return false }
            switch flagFilter {
            case .all: return true
            case .picks: return flag(for: item) == .pick
            case .unrejected: return flag(for: item) != .reject
            }
        }
    }

    private func applySort(_ items: [DisplayItem]) -> [DisplayItem] {
        switch sortOrder {
        case .nameAsc:  return items.sorted { $0.primary.name.localizedStandardCompare($1.primary.name) == .orderedAscending }
        case .nameDesc: return items.sorted { $0.primary.name.localizedStandardCompare($1.primary.name) == .orderedDescending }
        case .dateNewest: return items.sorted { $0.primary.modified > $1.primary.modified }
        case .dateOldest: return items.sorted { $0.primary.modified < $1.primary.modified }
        case .sizeDesc:   return items.sorted { $0.primary.size > $1.primary.size }
        case .ratingDesc: return items.sorted { rating(for: $0) > rating(for: $1) }
        }
    }

    /// Group a flat media list into photo DisplayItems (RAW+JPEG paired), preserving
    /// input order. Folders excluded. Shared by the grid, search, and favorites.
    nonisolated static func groupPhotos(_ media: [LibraryEntry]) -> [DisplayItem] {
        var byKey: [String: [LibraryEntry]] = [:]
        var order: [String] = []
        for e in media where !e.isFolder {
            let key = groupKey(e.id)
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(e)
        }
        return order.map { DisplayItem(group: byKey[$0]!) }
    }

    func tags(for entry: LibraryEntry) -> [String] { tagsByPath[entry.id] ?? [] }

    func allTags(for entry: LibraryEntry) async -> [String] {
        await photoIndex.record(entry.id)?.tags ?? []
    }

    func saveTags(_ tags: [String], for entry: LibraryEntry) async throws -> [String] {
        let saved = try await photoIndex.saveUserTags(path: entry.id, size: entry.size,
                                                      mtime: entry.modified, tags: tags)
        tagsByPath[entry.id] = Array(saved.prefix(3))
        refreshSuggestions()
        if isSearching { runSearch() }
        return saved
    }

    // MARK: - AI identification (on-demand, via the claude CLI)

    /// A previously-run identification for this photo, if any (so reopening shows it
    /// without spending another call).
    func existingIdentification(for item: DisplayItem) async -> PhotoIdentifier.Identification? {
        guard let r = await photoIndex.record(item.primary.id), let d = r.aiDescription else { return nil }
        return PhotoIdentifier.Identification(description: d, tags: r.aiTags ?? [])
    }

    /// Identify a photo with Claude vision, persist the result, and fold its tags into
    /// the searchable index + tile overlays. Throws on CLI/parse failure.
    func identify(_ item: DisplayItem) async throws -> PhotoIdentifier.Identification {
        let result = try await makeIdentifier().identify(imageURL: item.primary.url)
        await photoIndex.setAI(path: item.primary.id, size: item.primary.size,
                               mtime: item.primary.modified, tags: result.tags, description: result.description)
        await saveMetadata()
        tagsByPath[item.primary.id] = Array((await allTags(for: item.primary)).prefix(3))
        aiDonePaths.insert(item.primary.id)
        refreshSuggestions()
        return result
    }

    /// Directory + basename (no extension), so DSCF0037.JPG and DSCF0037.RAF group.
    nonisolated static func groupKey(_ path: String) -> String {
        let dir = (path as NSString).deletingLastPathComponent
        let base = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        return dir + "/" + base
    }

    nonisolated static func pickPrimary(_ group: [LibraryEntry]) -> LibraryEntry {
        group.first { if case .media(.photo) = $0.kind { return true }; return false }
            ?? group.first { if case .media(.video) = $0.kind { return true }; return false }
            ?? group[0]
    }

    /// One representative per RAW+JPEG group (JPEG preferred) — avoids analyzing
    /// a RAW when its JPEG twin carries the same content.
    nonisolated static func primaryEntries(_ media: [LibraryEntry]) -> [LibraryEntry] {
        var byKey: [String: [LibraryEntry]] = [:]
        var order: [String] = []
        for e in media {
            let key = groupKey(e.id)
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(e)
        }
        return order.map { pickPrimary(byKey[$0]!) }
    }

    // MARK: - Delete + RAW helpers

    /// Files a delete will remove: everything grouped into the tile, plus any
    /// on-disk RAW or sidecar (XMP/THM/…) that shares the basename. Deliberately
    /// does NOT sweep in unrelated same-stem files (a .txt/.mp3) or a video that
    /// wasn't already part of the tile. Does a directory listing — call off-main.
    nonisolated static func deleteTargets(for item: DisplayItem, scope: DeleteScope = .all) -> [URL] {
        switch scope {
        case .rawOnly:
            // Just the RAW file(s) — the JPEG (and its sidecars) stay.
            return item.all.compactMap { if case .media(.raw) = $0.kind { return $0.url }; return nil }
        case .jpegOnly:
            // Just the display photo — the RAW stays.
            return item.all.compactMap { if case .media(.photo) = $0.kind { return $0.url }; return nil }
        case .all:
            var set = Set(item.all.map(\.url))
            let primary = item.primary.url
            let dir = primary.deletingLastPathComponent()
            let base = primary.deletingPathExtension().lastPathComponent.lowercased()
            if let items = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for u in items where u.deletingPathExtension().lastPathComponent.lowercased() == base {
                    let ext = u.pathExtension.lowercased()
                    if MediaKind.rawExts.contains(ext) || MediaKind.sidecarExts.contains(ext) { set.insert(u) }
                }
            }
            return Array(set)
        }
    }

    func delete(_ item: DisplayItem, scope: DeleteScope = .all) async {
        await deleteItems([item], scope: scope)
    }

    // MARK: - Multi-selection

    var selection: Set<String> = []
    @ObservationIgnored private var anchorID: String?
    var selectedCount: Int { selection.count }
    /// The currently-selected photos (for "scan selected" in Analyze).
    var selectedItems: [DisplayItem] { photoItems.filter { selection.contains($0.id) } }

    /// Click behavior: plain = select only; ⌘ = toggle; ⇧ = range from anchor.
    /// Folders never select (they navigate).
    func handleTap(_ item: DisplayItem, command: Bool, shift: Bool) {
        guard !item.isFolder else { clearSelection(); return }
        let ids = photoItems.map(\.id)
        if shift, let anchor = anchorID,
           let a = ids.firstIndex(of: anchor), let b = ids.firstIndex(of: item.id) {
            selection = Set(ids[min(a, b)...max(a, b)])
        } else if command {
            if selection.contains(item.id) { selection.remove(item.id) } else { selection.insert(item.id) }
            anchorID = item.id
        } else {
            selection = [item.id]
            anchorID = item.id
        }
    }

    func clearSelection() { selection.removeAll(); anchorID = nil }

    func selectAllPhotos() {
        selection = Set(photoItems.map(\.id))
        anchorID = selection.first
    }

    func deleteSelection() async {
        await deleteItems(selectedItems, scope: .all)
    }

    private func deleteItems(_ items: [DisplayItem], scope: DeleteScope) async {
        guard !items.isEmpty, !deleting, source == .nas else { return }
        deleting = true
        defer { deleting = false }
        deleteError = nil
        deleteNotice = nil
        let root = URL(fileURLWithPath: nasRootPath, isDirectory: true)
        let targets = await Task.detached(priority: .userInitiated) {
            var urls = Set<URL>()
            for item in items { urls.formUnion(Self.deleteTargets(for: item, scope: scope)) }
            return urls
        }.value
        await removeURLs(targets, archiveRoot: root)
    }

    private func removeURLs(_ targets: Set<URL>, archiveRoot: URL) async {
        guard !targets.isEmpty else { return }
        let result = await LibraryTrash.move(targets, archiveRoot: archiveRoot)
        let removed = result.removed
        await photoIndex.remove(paths: removed.map(\.path))
        await saveMetadata()
        // Drop only the files that actually went away from the in-memory lists so
        // the grid/viewer reflect the removal synchronously (the authoritative
        // reload below reconciles the rest).
        entries.removeAll { removed.contains($0.url) }
        searchResults?.removeAll { removed.contains($0.url) }
        // Drop any deleted photos from favorites.
        let removedFav = favoritePaths.intersection(Set(removed.map(\.path)))
        if !removedFav.isEmpty { favoritePaths.subtract(removedFav); saveFavorites() }
        clearSelection()
        if !result.recovered.isEmpty {
            let n = result.recovered.count
            deleteNotice = "Moved \(n) file\(n == 1 ? "" : "s") to Deleted Photos for recovery."
        }
        if let first = result.failures.first {
            let n = result.failures.count
            deleteError = "Couldn't delete \(n) file\(n == 1 ? "" : "s"). Those originals are still in place.\n\n\(first.url.lastPathComponent): \(first.detail)"
        }
        if source == .favorites { loadFavorites() }
        else if isSearching { runSearch() }
        if let root = rootURL { refreshVolumeStats(root) }
    }

    func openDeletedPhotos() async {
        do {
            let root = URL(fileURLWithPath: nasRootPath, isDirectory: true)
            let folder = try await LibraryTrash.openRecoveryFolder(archiveRoot: root)
            LibraryWorkspace.open(folder) { [weak self] in
                self?.deleteError = "Couldn't open Deleted Photos in Finder. The files remain on the NAS at \(folder.path)."
            }
        } catch { deleteError = "Couldn't open Deleted Photos: \(error.localizedDescription)" }
    }

    // MARK: - Content search

    /// Share one background root resolution across search, suggestions and face
    /// filters. No per-photo filesystem calls or root resolution per keystroke.
    private func indexPrefixes(for path: String?) async -> [String]? {
        guard let path else { return nil }
        if let task = indexScopeTasks[path] { return await task.value }
        let browser = self.browser
        let task = Task {
            await BackgroundWork.run { browser.indexPrefixes(root: URL(fileURLWithPath: path)) }
        }
        indexScopeTasks[path] = task
        return await task.value
    }

    private func runSearch() {
        searchTask?.cancel()
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { searchResults = nil; faceFilterLabel = nil; return }
        faceFilterLabel = nil          // a content search replaces any active face filter
        guard let prefix = rootURL?.path else { return }
        let index = photoIndex
        let faces = faceIndex
        // Named people/pets whose name matches a query term (computed on the main
        // actor from the published list, then unioned into the content results).
        let terms = query.lowercased().split(separator: " ").map(String.init).filter { !$0.isEmpty }
        let namedMatches = Set(identities
            .filter { idn in terms.contains { idn.name.lowercased().contains($0) } }
            .map(\.id))
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))   // debounce typing
            guard let self, !Task.isCancelled else { return }
            let prefixes = await self.indexPrefixes(for: prefix)
            guard !Task.isCancelled else { return }
            var paths = await index.search(query, underPrefixes: prefixes)
            if !namedMatches.isEmpty {
                paths.formUnion(await faces.photos(withIdentities: namedMatches, underPrefixes: prefixes))
            }
            guard !Task.isCancelled else { return }
            let results = await self.entries(forPaths: Array(paths))
            guard !Task.isCancelled else { return }
            self.searchResults = results
        }
    }

    /// Build display entries for a set of paths (a content search or a face filter):
    /// use the content index where available, stat the rest.
    private func entries(forPaths paths: [String]) async -> [LibraryEntry] {
        let recs = await photoIndex.records(forPaths: paths)
        return await BackgroundWork.run {
            paths.compactMap { path -> LibraryEntry? in
                guard !Task.isCancelled else { return nil }
                let kind: LibraryEntry.Kind = MediaKind.classify(ext: (path as NSString).pathExtension)
                    .map { .media($0) } ?? .media(.photo)
                if let rec = recs[path] {
                    return LibraryEntry(id: path, name: (path as NSString).lastPathComponent,
                                        kind: kind, size: rec.size, modified: rec.mtime)
                }
                let vals = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                return LibraryEntry(id: path, name: (path as NSString).lastPathComponent, kind: kind,
                                    size: Int64(vals?.fileSize ?? 0), modified: vals?.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.name < $1.name }
        }
    }

    // MARK: - Faces filter (reuses searchResults to show matching photos)

    /// Show the photos that still have an unnamed face/pet to label.
    func reviewUnnamedFaces() {
        applyFaceFilter(label: "Faces to review") { faces, prefix in
            Set((await faces.unassigned(underPrefixes: prefix)).map(\.path))
        }
    }

    /// Show every photo containing a specific named person/pet.
    func filterByIdentity(_ id: UUID) {
        let label = identities.first { $0.id == id }?.name ?? "Person"
        applyFaceFilter(label: label) { faces, prefix in
            await faces.photos(withIdentity: id, underPrefixes: prefix)
        }
    }

    /// Show every photo containing any named identity of a kind (all people / all pets).
    func filterByKind(_ kind: Identity.Kind) {
        let ids = Set(identities.filter { $0.kind == kind }.map(\.id))
        applyFaceFilter(label: kind == .pet ? "All pets" : "All people") { faces, prefix in
            await faces.photos(withIdentities: ids, underPrefixes: prefix)
        }
    }

    func clearFaceFilter() {
        faceFilterLabel = nil
        searchResults = nil
    }

    private func applyFaceFilter(label: String,
                                 _ gather: @escaping @Sendable (FaceIndex, [String]?) async -> Set<String>) {
        searchTask?.cancel()
        searchText = ""            // face filter and text search are mutually exclusive
        faceFilterLabel = label    // set AFTER clearing searchText (its didSet nils this)
        let prefix = rootURL?.path
        let faces = faceIndex
        searchTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let prefixes = await self.indexPrefixes(for: prefix)
            guard !Task.isCancelled else { return }
            let paths = await gather(faces, prefixes)
            guard !Task.isCancelled else { return }
            let results = await self.entries(forPaths: Array(paths))
            guard !Task.isCancelled else { return }
            self.searchResults = results
        }
    }

    private func refreshSuggestions() {
        suggestionTask?.cancel()
        guard let prefix = rootURL?.path else { return }
        let index = photoIndex
        suggestionTask = Task { [weak self] in
            guard let self else { return }
            let prefixes = await self.indexPrefixes(for: prefix) ?? []
            guard !Task.isCancelled else { return }
            let tags = await index.topTags(underPrefixes: prefixes)
            guard !Task.isCancelled, self.rootURL?.path == prefix else { return }
            self.suggestions = tags
        }
    }

    // MARK: - AI analysis

    /// Deep-analyze every photo in the CURRENT folder (recursively, so a month/year
    /// view covers what's inside) — not the whole library.
    func aiAnalyzeAll() {
        guard !analyzing, let dir = currentDir else { return }
        analyzing = true; analyzeError = nil; analyzeDone = 0; analyzeTotal = 0
        analyzeEpoch += 1
        let epoch = analyzeEpoch
        let browser = self.browser
        analyzeTask = Task { [weak self] in
            let result = await BackgroundWork.run {
                Result { try browser.allMediaChecked(root: dir, isCancelled: { Task.isCancelled }) }
            }
            guard let self, !Task.isCancelled, self.analyzeEpoch == epoch else { return }
            self.analyzing = false
            switch result {
            case .success(let media): self.startAIAnalysis(Self.primaryEntries(media))
            case .failure(let error): self.analyzeError = "Couldn’t scan this folder: \(error.localizedDescription)"
            }
        }
    }

    /// AI-analyze a specific set of photos (the "scan selected" choice).
    func aiAnalyze(_ items: [DisplayItem]) {
        startAIAnalysis(items.filter { !$0.isFolder }.map(\.primary))
    }

    /// Core deep-analysis: identify each photo with Claude (per the AI provider
    /// setting). Bounded concurrency (AI calls are heavy), cancellable, skips photos
    /// already deep-analyzed, persists incrementally so a Stop keeps what's done, and
    /// folds tags into search + overlays. A fatal setup error (no CLI / no API key /
    /// bad key) stops the run and surfaces the message.
    private func startAIAnalysis(_ entries: [LibraryEntry]) {
        guard !analyzing, !entries.isEmpty else { return }
        analyzing = true; analyzeDone = 0; analyzeTotal = 0; analyzeError = nil
        analyzeEpoch += 1
        let epoch = analyzeEpoch
        let index = photoIndex
        let id = makeIdentifier()
        analyzeTask = Task { [weak self] in
            var todo: [LibraryEntry] = []
            for e in entries {
                if let r = await index.record(e.id), r.aiDescription != nil { continue }   // already deep-analyzed
                todo.append(e)
            }
            await MainActor.run { self?.analyzeTotal = todo.count }
            let width = 2
            var i = 0
            var fatal: String?
            var failures = 0
            var lastFailure: String?
            while i < todo.count, fatal == nil {
                if Task.isCancelled { break }
                let batch = Array(todo[i..<min(i + width, todo.count)])
                await withTaskGroup(of: (LibraryEntry, Result<PhotoIdentifier.Identification, Error>).self) { group in
                    for e in batch {
                        group.addTask {
                            do { return (e, .success(try await id.identify(imageURL: e.url))) }
                            catch { return (e, .failure(error)) }
                        }
                    }
                    for await (e, outcome) in group {
                        switch outcome {
                        case .success(let r):
                            await index.setAI(path: e.id, size: e.size, mtime: e.modified, tags: r.tags, description: r.description)
                            let effectiveTags = await index.record(e.id)?.tags ?? []
                            await MainActor.run { [weak self] in
                                self?.tagsByPath[e.id] = Array(effectiveTags.prefix(3))
                                self?.aiDonePaths.insert(e.id)
                            }
                        case .failure(let err):
                            if !(err is CancellationError) {
                                failures += 1
                                lastFailure = err.localizedDescription
                            }
                            if Self.isFatalAIError(err) { fatal = (err as? LocalizedError)?.errorDescription ?? "\(err)" }
                        }
                        await MainActor.run { [weak self] in self?.analyzeDone += 1 }
                    }
                }
                i += width
                if i % 10 == 0, !(await index.save()) { fatal = "Couldn’t save AI results. Free local disk space and retry saving before quitting." }   // persist every ~10 photos, not every batch (whole-file rewrite)
            }
            let indexSaved = await index.save()
            if !indexSaved { fatal = "Couldn’t save AI results. Free local disk space and retry saving before quitting." }
            guard let self else { return }
            await MainActor.run {
                guard self.analyzeEpoch == epoch else { return }
                self.analyzing = false
                if !indexSaved { self.persistenceError = fatal }
                self.analyzeError = fatal ?? (failures > 0 ? "\(failures) photo(s) could not be analyzed. \(lastFailure ?? "Try again.")" : nil)
                self.refreshSuggestions()
                if self.isSearching { self.runSearch() }
            }
        }
    }

    /// Build an identifier from the current AI settings (provider, model, and — in API
    /// mode — the key from the Keychain).
    private func makeIdentifier() -> PhotoIdentifier {
        let cfg = aiConfigProvider()
        let key = cfg.aiProvider == .api ? Keychain.get(service: Keychain.aiAPIKeyService) : nil
        return PhotoIdentifier(provider: cfg.aiProvider, apiKey: key, model: cfg.aiModel)
    }

    private static func isFatalAIError(_ err: Error) -> Bool {
        guard let e = err as? PhotoIdentifier.IDError else { return false }
        switch e {
        case .cliNotFound, .noAPIKey: return true
        case .apiError(let m), .cliFailed(let m):
            let l = m.lowercased()
            return l.contains("authentication") || l.contains("api key") || l.contains("401") || l.contains("invalid")
        default: return false
        }
    }

    func cancelAnalysis() {
        analyzeTask?.cancel()
        analyzing = false
        Task { await saveMetadata() }
    }

    // MARK: - Faces & pets (opt-in, on-device, local-only)

    /// Heavier than content Analyze: face detection needs a larger decode per
    /// photo, so it's a separate action. Detects faces/pets, embeds each, proposes
    /// (never auto-assigns) an identity, and stores the result locally.
    func findFaces() {
        guard !findingFaces, let root = rootURL else { return }
        findingFaces = true
        facesDone = 0
        facesTotal = 0
        faceEpoch += 1
        let epoch = faceEpoch
        let browser = self.browser
        let detector = self.faceDetector
        let faces = faceIndex
        let ids = identityIndex
        faceTask = Task { [weak self] in
            let media: [LibraryEntry]
            do { media = try await browser.refreshFaceInventory(root: root, index: faces) }
            catch {
                guard let self, !Task.isCancelled, self.faceEpoch == epoch else { return }
                self.persistenceError = "Face scan stopped; existing face data was kept. \(error.localizedDescription)"
                self.findingFaces = false
                return
            }
            guard !Task.isCancelled else { return }
            let primaries = Self.primaryEntries(media)
            var todo: [LibraryEntry] = []
            for e in primaries where await faces.needsScan(path: e.id) { todo.append(e) }
            await MainActor.run { [weak self] in self?.facesTotal = todo.count }

            let width = 2   // larger decode + per-crop embeds — go easier than Analyze
            var i = 0
            while i < todo.count {
                if Task.isCancelled { break }
                let batch = Array(todo[i..<min(i + width, todo.count)])
                await withTaskGroup(of: (String, [Detection]).self) { group in
                    for e in batch { group.addTask { (e.id, detector.detect(url: e.url)) } }
                    for await (path, dets) in group {
                        var stamped: [Detection] = []
                        for var d in dets {
                            if let s = await ids.suggest(for: d.embedding, embedderID: d.embedderID,
                                                         kind: d.identityKind, excluding: d.rejectedIDs) {
                                d.suggestedID = s.id
                            }
                            stamped.append(d)
                        }
                        await faces.setDetections(stamped, for: path)
                        await MainActor.run { [weak self] in self?.facesDone += 1 }
                    }
                }
                i += width
            }
            let saved = await faces.save()
            guard let self else { return }
            if !saved { self.persistenceError = "Couldn’t save face results. Use Retry Save after checking local storage." }
            await self.refreshFaceState()
            await MainActor.run {
                guard self.faceEpoch == epoch else { return }
                self.findingFaces = false
                if self.isSearching { self.runSearch() }
            }
        }
    }

    func cancelFindFaces() {
        faceTask?.cancel()
        findingFaces = false
        Task { await saveMetadata() }
    }

    /// Reload the named-identity list + unnamed count (after a scan or a label).
    func refreshFaceState() async {
        let rootPath = rootURL?.path
        let prefixes = await indexPrefixes(for: rootPath)
        let all = await identityIndex.all()
        let counts = await faceIndex.counts(underPrefixes: prefixes)
        guard rootURL?.path == rootPath else { return }
        identities = all
        faceUnnamed = counts.unnamed
    }

    /// Erase all locally-stored face/pet embeddings and names.
    func deleteAllFaceData() {
        Task {
            await faceIndex.deleteAll()
            await identityIndex.deleteAll()
            identities = []
            faceUnnamed = 0
        }
    }

    func detections(for path: String) async -> [Detection] {
        await faceIndex.detections(for: path)
    }

    func identityName(_ id: UUID?) -> String? {
        guard let id else { return nil }
        return identities.first { $0.id == id }?.name
    }

    /// Name a detection — reuse an existing identity of the same name+kind (and
    /// learn this exemplar) or create a new one, then confirm the assignment.
    func nameDetection(_ det: Detection, in path: String, as rawName: String) async {
        let name = rawName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let match = await identityIndex.all().first {
            $0.kind == det.identityKind && $0.embedderID == det.embedderID
                && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
        }
        let id: UUID
        if let match {
            await identityIndex.addExemplar(det.embedding, to: match.id, embedderID: det.embedderID)
            id = match.id
        } else {
            id = await identityIndex.create(name: name, kind: det.identityKind,
                                            embedderID: det.embedderID, exemplar: det.embedding, coverPath: path).id
        }
        await faceIndex.assign(detection: det.id, in: path, to: id)
        await saveMetadata()
        await refreshFaceState()
    }

    /// Confirm/assign a detection to an existing identity, learning the exemplar.
    func assignDetection(_ det: Detection, in path: String, to identityID: UUID) async {
        await identityIndex.addExemplar(det.embedding, to: identityID, embedderID: det.embedderID)
        await faceIndex.assign(detection: det.id, in: path, to: identityID)
        await saveMetadata()
        await refreshFaceState()
    }

    func confirmSuggestion(_ det: Detection, in path: String) async {
        guard let sid = det.suggestedID else { return }
        await assignDetection(det, in: path, to: sid)
    }

    func rejectSuggestion(_ det: Detection, in path: String) async {
        guard let sid = det.suggestedID else { return }
        await faceIndex.reject(detection: det.id, in: path, identity: sid)
        await saveMetadata()
        await refreshFaceState()
    }

    func unnameDetection(_ det: Detection, in path: String) async {
        await faceIndex.assign(detection: det.id, in: path, to: nil)
        await saveMetadata()
        await refreshFaceState()
    }

    func enter(_ entry: LibraryEntry) {
        guard entry.isFolder else { return }
        pathStack.append(entry.url)
        loadEntries()
    }

    func navigate(toBreadcrumb index: Int) {
        guard index < pathStack.count - 1 else { return }
        pathStack = Array(pathStack.prefix(index + 1))
        loadEntries()
    }

    /// Full refresh: re-scan the current folder, re-check free space, and recount
    /// the whole library (the item/GB totals). Use after external changes.
    func refresh() {
        guard source != .nas || mounted else { return }
        if source == .card, cardHomePending, let path = cardRootPath { openCardRoot(path); return }
        indexScopeTasks.removeAll()
        refreshSuggestions()
        Task { await refreshFaceState() }
        FolderStatsLoader.shared.invalidateAll()   // rebuild folder counts (catches deep-added photos)
        if let root = rootURL { refreshVolumeStats(root); startCount(root, force: true) }
        loadEntries()
    }

    /// Cheap re-scan of just the current folder — used to auto-pick-up external
    /// changes (e.g. files deleted in Finder) when the window regains focus,
    /// without paying for a full library recount.
    func reloadCurrentFolder() {
        guard currentDir != nil else { return }
        guard source != .nas || mounted else { return }
        if source == .card, cardHomePending, let path = cardRootPath { openCardRoot(path); return }
        loadEntries(preservingSelection: true)
    }

    @ObservationIgnored private var lastFocusReload = Date.distantPast
    /// Focus-return reload, throttled — re-listing the folder over SMB on every app
    /// activation is wasteful and makes the grid appear to rebuild constantly.
    func reloadOnFocus() {
        guard !loading, Date().timeIntervalSince(lastFocusReload) > 20 else { return }
        lastFocusReload = Date()
        reloadCurrentFolder()
    }

    @ObservationIgnored private var pendingCommits: [String: Int64] = [:]
    @ObservationIgnored private var commitTask: Task<Void, Never>?

    func libraryFileCommitted(path: String, size: Int64) {
        guard source == .nas, mounted,
              (path as NSString).deletingLastPathComponent == currentDir?.path else { return }
        pendingCommits[path] = size
        scheduleCommitMerge()
    }

    private func scheduleCommitMerge() {
        guard !pendingCommits.isEmpty, commitTask == nil else { return }
        commitTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(175))
            guard let self else { return }
            let folder = self.currentDir?.path
            let batch = self.pendingCommits.filter { ($0.key as NSString).deletingLastPathComponent == folder }
            self.pendingCommits.removeAll()
            let browser = self.browser
            let files = await BackgroundWork.run { browser.committedEntries(batch) }
            self.commitTask = nil
            if self.source == .nas, self.currentDir?.path == folder {
                if self.loading || self.deleting {
                    self.pendingCommits.merge(batch) { latest, _ in latest }
                } else {
                    let known = Set(self.entries.map(\.id))
                    let added = files.filter { !known.contains($0.id) }
                    if !added.isEmpty {
                        self.entries.append(contentsOf: added)
                        self.loadTagOverlays(for: added)
                    }
                }
            }
            self.scheduleCommitMerge()
        }
    }

    private func loadEntries(preservingSelection: Bool = false) {
        browseTask?.cancel()
        browseEpoch += 1
        let epoch = browseEpoch
        if !preservingSelection { clearSelection() }
        guard let dir = currentDir else { entries = []; loading = false; folderLoad = nil; return }
        loading = true
        folderLoad = FolderLoad(stage: .listing)
        loadError = nil
        if !preservingSelection { entries = [] }
        let browseDirectory = self.browseDirectory
        browseTask = Task { [weak self] in
            let updates = AsyncStream<FolderBrowseUpdate>(bufferingPolicy: .bufferingNewest(1)) { continuation in
                let worker = Task {
                    let result = await BackgroundWork.run(priority: .userInitiated) {
                        browseDirectory(dir) { continuation.yield(.progress($0)) }
                    }
                    continuation.yield(.finished(result))
                    continuation.finish()
                }
                continuation.onTermination = { _ in worker.cancel() }
            }
            for await update in updates {
                guard let self, !Task.isCancelled, self.browseEpoch == epoch else { return }
                switch update {
                case .progress(let progress):
                    self.folderLoad = FolderLoad(stage: .checking(progress))
                case .finished(let result):
                    self.loading = false
                    self.folderLoad = nil
                    switch result {
                    case .success(let entries):
                        self.entries = entries
                        self.loadTagOverlays(for: entries)
                    case .failure(let error):
                        self.loadError = error.localizedDescription
                    }
                }
            }
        }
    }

    func stopFolderLoad() {
        guard folderLoad != nil else { return }
        browseTask?.cancel()
        browseEpoch += 1
        folderLoad = nil
        loading = false
        loadError = "Folder loading stopped."
    }

    /// Populate tile tag overlays + the "deep analyzed" badge from the index for the
    /// photos now on screen — so analysis results show up on browse, not only right
    /// after an Analyze run. Fixes results appearing to vanish on revisit.
    private func loadTagOverlays(for entries: [LibraryEntry]) {
        let paths = entries.map(\.id)
        guard !paths.isEmpty else { return }
        let index = photoIndex
        Task { [weak self] in
            let recs = await index.records(forPaths: paths)
            await MainActor.run { [weak self] in
                guard let self else { return }
                for (p, r) in recs {
                    let tags = Array(r.tags.prefix(3))
                    self.tagsByPath[p] = tags
                    if r.aiDescription != nil { self.aiDonePaths.insert(p) }
                }
            }
        }
    }

    private func refreshVolumeStats(_ root: URL) {
        volumeTask?.cancel()
        volumeEpoch += 1
        let epoch = volumeEpoch
        volumeTask = Task { [weak self] in
            let result = await BackgroundWork.run {
                let fs = statfsInfo(path: root.path)
                let name = (try? root.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName
                return (fs?.freeBytes, fs?.totalBytes, name)
            }
            guard let self, !Task.isCancelled, self.volumeEpoch == epoch,
                  self.rootURL == root else { return }
            self.freeBytes = result.0 ?? 0
            self.totalVolumeBytes = result.1 ?? 0
            self.volumeTitle = result.2
            // NAS availability comes from the engine's identity-aware verdict.
            if self.source == .card { self.mounted = result.0 != nil }
        }
    }

    private func startCount(_ root: URL, force: Bool = false) {
        countTask?.cancel()
        countUnavailable = false
        let cached = LibraryIndex.load(rootPath: root.path)
        totalMedia = cached?.totalMedia
        totalBytes = cached?.totalBytes ?? 0
        // Skip the full-tree SMB walk when a complete total is already cached and the
        // caller didn't force it — otherwise every folder open re-counts the whole
        // library over the NAS and starves thumbnail loads. It's invalidated after an
        // offload and by Refresh, so the number stays accurate.
        if !force, let cached, cached.complete, cached.totalMedia > 0 {
            countComplete = true
            return
        }
        countComplete = false
        let browser = self.browser
        let isNAS = source == .nas
        countTask = Task { [weak self] in
            // Bridge the synchronous walk (on a utility thread) to the main
            // actor through a stream — no shared mutable state to race on.
            let stream = AsyncStream<(Int, Int64, Bool?)>(bufferingPolicy: .bufferingNewest(1)) { continuation in
                let worker = Task.detached(priority: .utility) {
                    let accumulator = LibraryCountAccumulator()
                    let complete = browser.countMedia(root: root, isCancelled: { Task.isCancelled }) { count, bytes in
                        accumulator.update(count, bytes)
                        continuation.yield((count, bytes, nil))
                    }
                    let final = accumulator.snapshot()
                    continuation.yield((final.0, final.1, complete))
                    continuation.finish()
                }
                continuation.onTermination = { _ in worker.cancel() }
            }
            var final: (count: Int, bytes: Int64) = (0, 0)
            var complete = false
            for await (count, bytes, finished) in stream {
                guard !Task.isCancelled else { return }
                if let finished { complete = finished }
                self?.totalMedia = count
                self?.totalBytes = bytes
                final = (count, bytes)
            }
            guard let self, !Task.isCancelled else { return }
            self.countComplete = complete
            self.countUnavailable = !complete
            guard complete else { return }
            if isNAS {
                LibraryIndex(rootPath: root.path, totalMedia: final.count, totalBytes: final.bytes,
                             updatedAt: Date(), complete: true).save()
            }
        }
    }
}
