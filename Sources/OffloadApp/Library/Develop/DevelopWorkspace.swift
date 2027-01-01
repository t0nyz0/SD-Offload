import AppKit
import OffloadCore
import OffloadEngine
import SwiftUI

struct DevelopWorkspace: View {
    let entry: LibraryEntry
    var store = DevelopStore.shared
    var importActive = false
    var openJPEG: (() -> Void)?
    var onClose: (Bool) -> Void

    @State private var source: DevelopSource?
    @State private var beforeImage: DevelopFrame?
    @State private var afterImage: DevelopFrame?
    @State private var renderedRecipe: DevelopRecipe?
    @State private var document: DevelopDocument?
    @State private var draft = DevelopRecipe()
    @State private var showBefore = false
    @State private var savedDuringVisit = false
    @State private var loading = true
    @State private var unsupportedRAW = false
    @State private var operation: Operation?
    @State private var exportTask: Task<Void, Never>?
    @State private var error: String?
    @State private var exported: URL?
    @State private var status: String?

    private enum Operation { case saving, choosingFolder, exporting }
    private var hasChanges: Bool { draft != (document?.current?.recipe ?? DevelopRecipe()) }
    private var displayedImage: DevelopFrame? { showBefore ? beforeImage : afterImage }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                preview.frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                inspector
                    .frame(width: 282)
            }
        }
        .background(Color(white: 0.08))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .task(id: entry.id) { await load() }
        .task(id: draft, priority: .utility) {
            guard let source, renderedRecipe != draft else { return }
            await render(source: source, recipe: draft)
        }
        .onDisappear { exportTask?.cancel() }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Button {
                onClose(savedDuringVisit)
            } label: {
                Label(hasChanges ? "Cancel" : "Done", systemImage: "chevron.left")
            }
            .keyboardShortcut(.cancelAction)
            .disabled(operation != nil)
            VStack(alignment: .leading, spacing: 2) {
                Text("Develop").font(.system(size: 14, weight: .semibold))
                Text([entry.name, source?.rendition.label].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 12)
            Picker("Preview", selection: $showBefore) {
                Text("Before").tag(true)
                Text("After").tag(false)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .disabled(source == nil)
            Spacer(minLength: 12)
            Button("Export JPEG…", action: chooseExportFolder)
                .disabled(source == nil || operation != nil)
            Button("Save Adjustments") { Task { await save() } }
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(source == nil || !hasChanges || operation != nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var preview: some View {
        ZStack(alignment: .topLeading) {
            Color.black
            if let image = displayedImage {
                ZoomPanSurface(image: image.display, preserveMagnification: true)
                Text(showBefore ? "Before" : "After")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(.black.opacity(0.8), in: Capsule())
                    .padding(12)
            } else if loading {
                ProgressView("Opening photo…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    Text(unsupportedRAW ? "Native RAW preview unavailable" : "Preview unavailable")
                        .foregroundStyle(.secondary)
                    if unsupportedRAW, let openJPEG {
                        Button("Develop JPEG Companion", action: openJPEG)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .accessibilityLabel(showBefore ? "Original preview" : "Adjusted preview")
    }

    private var inspector: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HistogramView(image: displayedImage?.pixels)
                    if !showBefore && source != nil && renderedRecipe != draft {
                        Text("Updating preview…").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    Divider()
                    DevelopAdjustmentControls(draft: $draft)
                }
                .padding(16)
                .disabled(source == nil || operation != nil)
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Button("Reset") {
                        draft = DevelopRecipe()
                        showBefore = false
                        error = nil
                    }
                    .help("Reset the draft to the original rendition. Save to keep the reset.")
                    .disabled(source == nil || operation != nil || draft == DevelopRecipe())
                    if let versions = document?.versions, versions.count > 1 {
                        Menu("History") {
                            ForEach(Array(versions.enumerated()), id: \.element.id) { index, version in
                                Button((index == 0 ? "Current" : "Previous \(index)") + " · "
                                       + version.date.formatted(date: .abbreviated, time: .standard)) {
                                    draft = version.recipe
                                    showBefore = false
                                    error = nil
                                }
                            }
                        }
                        .fixedSize()
                        .help("Copy a saved version into the current draft.")
                        .disabled(operation != nil)
                    }
                    Spacer(minLength: 0)
                }
                if let error {
                    Text(error).foregroundStyle(.orange)
                } else if operation == .exporting {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Rendering full-resolution JPEG…")
                        Button("Cancel") { exportTask?.cancel() }.buttonStyle(.link)
                    }
                } else if let exported {
                    Text(exported.lastPathComponent).lineLimit(2)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([exported]) }
                        .buttonStyle(.link)
                } else {
                    Text(hasChanges ? "Unsaved adjustments" : status ?? "Adjustments are stored on this Mac.")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 11))
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(white: 0.12))
    }

    @MainActor private func load() async {
        loading = true
        defer { loading = false }
        do {
            let url = entry.url
            let opened = try await BackgroundWork.run(priority: .userInitiated) {
                Result { try DevelopSource.read(url) }
            }.get()
            let stored = try await store.load(opened.asset)
            let recipe = stored?.current?.recipe ?? DevelopRecipe()
            let original = try await DevelopRenderer.preview.render(opened.image, recipe: DevelopRecipe())
            let adjusted = recipe == DevelopRecipe()
                ? original
                : try await DevelopRenderer.preview.render(opened.image, recipe: recipe)
            try Task.checkCancellation()
            source = opened
            beforeImage = DevelopFrame(original)
            afterImage = DevelopFrame(adjusted)
            document = stored
            renderedRecipe = recipe
            draft = recipe
        } catch is CancellationError {
            return
        } catch DevelopError.unsupportedRAW {
            unsupportedRAW = true
            error = DevelopError.unsupportedRAW.localizedDescription
        } catch {
            self.error = error.localizedDescription
        }
    }

    @MainActor private func render(source: DevelopSource, recipe: DevelopRecipe) async {
        do {
            try await Task.sleep(for: DevelopPreviewCadence.delay(importActive: importActive))
            let rendered: DevelopFrame?
            if recipe == DevelopRecipe() {
                rendered = beforeImage
            } else {
                rendered = DevelopFrame(try await DevelopRenderer.preview.render(source.image, recipe: recipe))
            }
            try Task.checkCancellation()
            guard DevelopPreviewRequest(asset: source.asset, recipe: recipe)
                .matches(asset: self.source?.asset, recipe: draft) else { return }
            afterImage = rendered
            renderedRecipe = recipe
        } catch is CancellationError {
            return
        } catch {
            guard draft == recipe else { return }
            self.error = error.localizedDescription
        }
    }

    @MainActor private func save() async {
        guard let asset = source?.asset, hasChanges, operation == nil else { return }
        let recipe = draft
        let revision = document?.current?.id
        operation = .saving
        error = nil
        defer { operation = nil }
        do {
            try await BackgroundWork.run { Result { try DevelopSource.check(asset) } }.get()
            document = try await store.save(recipe, asset: asset, expecting: revision)
            savedDuringVisit = true
            status = "Adjustments saved on this Mac."
        } catch {
            self.error = error.localizedDescription
        }
    }

    @MainActor private func chooseExportFolder() {
        guard let asset = source?.asset, operation == nil else { return }
        let recipe = draft
        error = nil
        exported = nil
        operation = .choosingFolder
        let panel = NSOpenPanel()
        panel.title = "Export Adjusted JPEG"
        panel.message = "Choose a folder for a new sRGB JPEG. Creator and copyright fields are retained when present."
        panel.prompt = "Export JPEG"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first

        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let folder = panel.url else {
                operation = nil
                return
            }
            operation = .exporting
            exportTask = Task {
                defer { operation = nil; exportTask = nil }
                do {
                    exported = try await DevelopExport.write(asset: asset, recipe: recipe, folder: folder)
                } catch is CancellationError {
                    status = "Export canceled."
                } catch {
                    self.error = error.localizedDescription
                }
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }
}

private struct DevelopFrame {
    let pixels: CGImage
    let display: NSImage

    init(_ image: CGImage) {
        pixels = image
        display = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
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
