import AppKit
import Observation
import OffloadCore
import OffloadEngine
import SwiftUI

struct DevelopFrame {
    let display: NSImage
    let histogram: RGBHistogram?

    init(_ image: CGImage, histogram: RGBHistogram?) {
        display = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        self.histogram = histogram
    }
}

@MainActor @Observable
final class InspectorAdjustments {
    private struct SuspendedDraft {
        let recipe: DevelopRecipe
        let asset: DevelopAsset?
    }

    private struct PresetStep {
        let originalLook: DevelopRecipe
        let appliedLook: DevelopRecipe
    }

    enum Operation { case saving, choosingFolder, exporting }
    private let store: DevelopStore
    @ObservationIgnored private var drafts: [LibraryEntry: SuspendedDraft] = [:]
    @ObservationIgnored private var preparation: Task<DevelopSource, Error>?
    @ObservationIgnored private var source: DevelopSource?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var pending: RenderInput?
    @ObservationIgnored private var renderCycle = UUID()

    struct RenderInput: Equatable, Sendable {
        let entry: LibraryEntry
        let recipe: DevelopRecipe
        let rotation: Int
        let importActive: Bool
    }

    private(set) var entry: LibraryEntry?
    private(set) var frame: DevelopFrame?
    private var originalFrame: DevelopFrame?
    private var originalRotation = 0
    private(set) var document: DevelopDocument?
    private(set) var renderedRecipe = DevelopRecipe()
    private(set) var renderedRotation = 0
    private(set) var loading = false
    private(set) var unsupportedRAW = false
    private(set) var operation: Operation?
    private(set) var error: String?
    private(set) var exported: URL?
    private(set) var status: String?
    private var presetStep: PresetStep?
    var draft = DevelopRecipe()
    var showBefore = false

    init(store: DevelopStore = .shared) { self.store = store }

    var savedRecipe: DevelopRecipe { document?.current?.recipe ?? DevelopRecipe() }
    var hasChanges: Bool { draft != savedRecipe }
    var canAdjust: Bool { entry != nil && !loading && !unsupportedRAW && operation == nil }

    func displayedFrame(rotation: Int) -> DevelopFrame? {
        if showBefore || draft == DevelopRecipe() {
            return originalRotation == rotation ? originalFrame : nil
        }
        return frame
    }

    func select(_ next: LibraryEntry?) async {
        guard entry != next else { return }
        suspend()
        let selection = generation
        entry = next
        document = nil
        draft = DevelopRecipe()
        renderedRecipe = DevelopRecipe()
        renderedRotation = 0
        frame = nil
        error = nil
        status = nil
        exported = nil
        loading = next != nil
        unsupportedRAW = false
        operation = nil
        showBefore = false
        guard let next else { return }

        let pending = drafts[next]
        let hasRecipe = await store.mayHaveRecipe(for: next.url)
        guard generation == selection, !Task.isCancelled else { return }
        guard pending != nil || hasRecipe else {
            loading = false
            return
        }
        // Dispatch the metadata check before enabling a previously edited file.
        do {
            let opened = try await preparedSource(for: next)
            let stored = try await store.load(opened.asset)
            try Task.checkCancellation()
            guard generation == selection else { return }
            document = stored
            if let pending, pending.asset == nil || pending.asset == opened.asset {
                draft = pending.recipe
            } else {
                draft = stored?.current?.recipe ?? DevelopRecipe()
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == selection else { return }
            setError(error)
        }
        if generation == selection { loading = false }
    }

    func suspend() {
        rememberDraft()
        preparation?.cancel()
        preparation = nil
        source = nil
        generation = UUID()
        cancelRender()
        frame = nil
        originalFrame = nil
        exportTask?.cancel()
        exportTask = nil
        entry = nil
        loading = false
        presetStep = nil
    }

    func schedule(_ input: RenderInput?) {
        guard let input, entry == input.entry, !loading, !unsupportedRAW else { return }
        if input.recipe == DevelopRecipe() {
            cancelRender()
            frame = nil
            renderedRecipe = input.recipe
            renderedRotation = input.rotation
            return
        }
        if renderTask == nil, renderedRecipe == input.recipe, renderedRotation == input.rotation { return }
        pending = input
        guard renderTask == nil else { return }
        let cycle = renderCycle
        let selection = generation
        renderTask = Task(priority: .utility) {
            defer { if renderCycle == cycle { renderTask = nil } }
            while let queued = pending, !Task.isCancelled, generation == selection {
                do { try await Task.sleep(for: DevelopPreviewCadence.delay(importActive: queued.importActive)) }
                catch { return }
                guard renderCycle == cycle, let next = pending else { return }
                pending = nil
                await render(next, selection: selection)
            }
        }
    }

    private func cancelRender() {
        renderCycle = UUID()
        renderTask?.cancel()
        renderTask = nil
        pending = nil
    }

    private func render(_ input: RenderInput, selection: UUID) async {
        do {
            let opened = try await preparedSource(for: input.entry)
            let next = try await Self.renderFrame(opened.image, recipe: input.recipe, rotation: input.rotation)
            let original = originalRotation == input.rotation ? originalFrame : nil
            let before: DevelopFrame
            if let original {
                before = original
            } else {
                before = try await Self.renderFrame(opened.image, recipe: DevelopRecipe(), rotation: input.rotation)
            }
            try Task.checkCancellation()
            guard generation == selection, entry == input.entry else { return }
            // Jobs run in order. Retain the last completed frame for this photo
            // while the latest slider value waits for its turn.
            originalFrame = before
            originalRotation = input.rotation
            frame = next
            renderedRecipe = input.recipe
            renderedRotation = input.rotation
        } catch is CancellationError {
            return
        } catch {
            guard generation == selection else { return }
            setError(error)
        }
    }

    private static func renderFrame(_ source: CGImage, recipe: DevelopRecipe, rotation: Int) async throws -> DevelopFrame {
        let image = try await DevelopRenderer.preview.render(source, recipe: recipe)
        let result = try await BackgroundWork.run {
            Result {
                guard let rotated = OrientedImageDecoder.rotated(image, quarterTurns: rotation) else {
                    throw DevelopError.renderFailed
                }
                return (rotated, HistogramComputer.compute(image: rotated))
            }
        }.get()
        return DevelopFrame(result.0, histogram: result.1)
    }

    var canUndoPreset: Bool {
        canAdjust && presetStep?.appliedLook == draft.unframed
    }

    func apply(_ preset: DevelopPreset) {
        guard canAdjust else { return }
        let original = draft.unframed
        if original != preset.look {
            presetStep = PresetStep(originalLook: original, appliedLook: preset.look)
            draft = preset.apply(to: draft)
        }
        showBefore = false
        error = nil
    }

    func undoPreset() {
        guard canUndoPreset, let presetStep else { return }
        draft = presetStep.originalLook.framedLike(draft)
        self.presetStep = nil
        showBefore = false
        error = nil
    }

    func discard() {
        presetStep = nil
        draft = savedRecipe
        showBefore = false
        error = nil
        if let entry { drafts.removeValue(forKey: entry) }
    }

    func reset() {
        presetStep = nil
        draft = DevelopRecipe()
        showBefore = false
        error = nil
    }

    func restore(_ version: DevelopVersion) {
        presetStep = nil
        draft = version.recipe
        showBefore = false
        error = nil
    }

    func rememberDraft() {
        guard let entry else { return }
        if hasChanges { drafts[entry] = SuspendedDraft(recipe: draft, asset: source?.asset) }
        else { drafts.removeValue(forKey: entry) }
    }

    func save() async {
        guard canAdjust, hasChanges, let entry else { return }
        let recipe = draft
        let previous = document?.current?.id
        let selection = generation
        operation = .saving
        error = nil
        defer { if generation == selection { operation = nil } }
        do {
            let asset = try await preparedSource(for: entry).asset
            try await BackgroundWork.run { Result { try DevelopSource.check(asset) } }.get()
            let saved = try await store.save(recipe, asset: asset, expecting: previous)
            if drafts[entry]?.recipe == recipe { drafts.removeValue(forKey: entry) }
            guard generation == selection else { return }
            document = saved
            status = "Adjustments saved"
        } catch {
            guard generation == selection else { return }
            setError(error)
        }
    }

    func chooseExportFolder() {
        guard canAdjust, let entry else { return }
        let selection = generation
        let recipe = draft
        error = nil
        exported = nil
        operation = .choosingFolder

        let panel = NSOpenPanel()
        panel.title = "Export Adjusted JPEG"
        panel.message = "Choose a folder for a new sRGB JPEG."
        panel.prompt = "Export JPEG"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, self.generation == selection else { return }
            guard response == .OK, let folder = panel.url else {
                self.operation = nil
                return
            }
            self.operation = .exporting
            self.exportTask = Task {
                defer {
                    if self.generation == selection {
                        self.operation = nil
                        self.exportTask = nil
                    }
                }
                do {
                    let asset = try await self.preparedSource(for: entry).asset
                    let exported = try await DevelopExport.write(asset: asset, recipe: recipe, folder: folder)
                    if self.generation == selection { self.exported = exported }
                } catch is CancellationError {
                    if self.generation == selection { self.status = "Export canceled" }
                } catch {
                    if self.generation == selection { self.setError(error) }
                }
            }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }

    func cancelExport() { exportTask?.cancel() }

    private func preparedSource(for expected: LibraryEntry) async throws -> DevelopSource {
        guard entry == expected else { throw CancellationError() }
        if let source { return source }
        let selection = generation
        if preparation == nil {
            preparation = Task(priority: .utility) {
                try await BackgroundWork.run {
                    Result { try DevelopSource.read(expected.url) }
                }.get()
            }
        }
        guard let task = preparation else { throw CancellationError() }
        let result = await task.result
        guard generation == selection, entry == expected else { throw CancellationError() }
        preparation = nil
        let opened = try result.get()
        source = opened
        return opened
    }

    private func setError(_ failure: Error) {
        if case DevelopError.unsupportedRAW = failure { unsupportedRAW = true }
        error = failure.localizedDescription
    }
}

struct DevelopInspector: View {
    @Bindable var adjustments: InspectorAdjustments
    let entry: LibraryEntry
    let variants: [LibraryEntry]
    let thumbnailSource: CGImage?
    let importActive: Bool
    let onVariant: (LibraryEntry) -> Void
    @AppStorage("offload.viewer.showPresets") private var showPresets = true

    private var available: Bool { adjustments.entry == entry && adjustments.canAdjust }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Adjustments").font(.system(size: 13, weight: .semibold))
                Spacer()
                if !variants.isEmpty {
                    Picker("Photo source", selection: Binding(get: { entry.id }, set: { id in
                        if let picked = variants.first(where: { $0.id == id }) { onVariant(picked) }
                    })) {
                        ForEach(variants) { item in
                            Text(DevelopSource.isRAW(item.url) ? "RAW" : "JPEG").tag(item.id)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }
            }
            Picker("Preview", selection: $adjustments.showBefore) {
                Text("Before").tag(true)
                Text("After").tag(false)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .disabled(!available)
            DevelopPresetStrip(adjustments: adjustments, entry: entry, thumbnailSource: thumbnailSource,
                               importActive: importActive, expanded: $showPresets)
                .disabled(!available)
            Divider()
            DevelopAdjustmentControls(draft: $adjustments.draft)
                .disabled(!available)
            HStack {
                Button("Reset", action: adjustments.reset)
                    .disabled(!available || adjustments.draft == DevelopRecipe())
                Button("Discard", action: adjustments.discard)
                    .disabled(!available || !adjustments.hasChanges)
                Spacer(minLength: 4)
                Menu("History") {
                    ForEach(Array((adjustments.document?.versions ?? []).enumerated()), id: \.element.id) { index, version in
                        Button((index == 0 ? "Current" : "Previous \(index)") + " · "
                               + version.date.formatted(date: .abbreviated, time: .standard)) {
                            adjustments.restore(version)
                        }
                    }
                }
                .fixedSize()
                .disabled(!available || (adjustments.document?.versions.count ?? 0) < 2)
            }
            .controlSize(.small)
        }
    }

    static let width: CGFloat = 268
}

struct DevelopInspectorFooter: View {
    let adjustments: InspectorAdjustments
    let entry: LibraryEntry

    private var available: Bool { adjustments.entry == entry && adjustments.canAdjust }
    private var message: String {
        if adjustments.entry != entry || adjustments.loading { return "Loading adjustments…" }
        if let error = adjustments.error { return error }
        if adjustments.operation == .saving { return "Saving adjustments…" }
        if adjustments.operation == .exporting { return "Rendering JPEG…" }
        if let exported = adjustments.exported { return exported.lastPathComponent }
        if adjustments.hasChanges { return "Unsaved adjustments" }
        return adjustments.status ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Button("Save Adjustments") { Task { await adjustments.save() } }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(!available || !adjustments.hasChanges)
                Spacer(minLength: 0)
                Button(adjustments.operation == .exporting ? "Cancel Export" : "Export JPEG…") {
                    if adjustments.operation == .exporting { adjustments.cancelExport() }
                    else { adjustments.chooseExportFolder() }
                }
                .disabled(!available && adjustments.operation != .exporting)
            }
            .controlSize(.small)
            .frame(height: 22)
            HStack(spacing: 5) {
                Text(message)
                    .foregroundStyle(adjustments.error == nil ? Color.secondary : Color.orange)
                    .lineLimit(1)
                    .help(message)
                if let exported = adjustments.exported {
                    Button { NSWorkspace.shared.activateFileViewerSelecting([exported]) } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.plain)
                    .help("Show the exported JPEG in Finder")
                }
            }
            .font(.system(size: 11))
            .frame(height: 15, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

enum DevelopPreviewCadence {
    static func delay(importActive: Bool) -> Duration {
        .milliseconds(importActive ? 150 : 65)
    }
}

struct DevelopPreviewRequest: Sendable {
    let asset: DevelopAsset
    let recipe: DevelopRecipe

    func matches(asset: DevelopAsset?, recipe: DevelopRecipe) -> Bool {
        asset == self.asset && recipe == self.recipe
    }
}

struct DevelopAdjustmentControls: View {
    @Binding var draft: DevelopRecipe

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 7) {
                heading("Tone")
                slider("Exposure", \.exposure, -3...3, step: 0.1, suffix: " EV")
                slider("Contrast", \.contrast)
                slider("Highlights", \.highlights)
                slider("Shadows", \.shadows)
                slider("Whites", \.whites)
                slider("Blacks", \.blacks)
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                heading("Color")
                slider("Temperature", \.temperature)
                slider("Tint", \.tint)
                slider("Saturation", \.saturation)
                slider("Vibrance", \.vibrance)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                heading("Framing")
                Picker("Center crop", selection: $draft.crop) {
                    ForEach(DevelopRecipe.Crop.allCases, id: \.self) { crop in
                        Text(crop.title).tag(crop)
                    }
                }
                HStack {
                    Text("Rotate").font(.system(size: 12))
                    Spacer()
                    Button {
                        draft.rotate(by: -1)
                    } label: { Label("Rotate left 90°", systemImage: "rotate.left").labelStyle(.iconOnly) }
                    Button {
                        draft.rotate(by: 1)
                    } label: { Label("Rotate right 90°", systemImage: "rotate.right").labelStyle(.iconOnly) }
                }
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.system(size: 12, weight: .semibold))
    }

    private func slider(_ name: String, _ key: WritableKeyPath<DevelopRecipe, Double>,
                        _ range: ClosedRange<Double> = -1...1, step: Double = 0.01, suffix: String = "") -> some View {
        let value = draft[keyPath: key]
        let formatted = suffix.isEmpty ? String(Int((value * 100).rounded())) : String(format: "%+.1f", value) + suffix
        return HStack(spacing: 6) {
            Text(name).frame(width: 78, alignment: .leading)
            Slider(value: $draft[dynamicMember: key], in: range, step: step)
                .controlSize(.small)
                .frame(minWidth: 68, maxWidth: .infinity)
                .accessibilityLabel(name)
                .accessibilityValue(formatted)
            Text(formatted).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 43, alignment: .trailing)
        }
        .font(.system(size: 11))
    }

}
