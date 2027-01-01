import CoreGraphics
import OffloadCore
import SwiftUI

/// Built-in looks set the tone and color sliders. Framing belongs to the photo.
struct DevelopPreset: Identifiable, Sendable {
    enum Category: String, CaseIterable, Identifiable {
        case everyday = "Everyday"
        case color = "Color"
        case monochrome = "B&W"

        var id: Self { self }
    }

    let id: String
    let title: String
    let category: Category
    let look: DevelopRecipe

    static let all: [Self] = [
        .init(id: "clean", title: "Clean", category: .everyday, look: .init()),
        .init(id: "natural", title: "Natural", category: .everyday,
              look: .init(contrast: 0.12, highlights: -0.18, shadows: 0.17, vibrance: 0.17)),
        .init(id: "daylight", title: "Sunlit", category: .color,
              look: .init(exposure: 0.2, contrast: 0.08, highlights: -0.22, shadows: 0.15,
                          whites: 0.06, temperature: 0.21, vibrance: 0.10)),
        .init(id: "coastal", title: "Coastal", category: .color,
              look: .init(exposure: 0.1, contrast: -0.15, highlights: -0.12, shadows: 0.26,
                          blacks: 0.10, temperature: -0.27, tint: 0.06, saturation: -0.13)),
        .init(id: "vivid", title: "Color Pop", category: .color,
              look: .init(contrast: 0.29, highlights: -0.12, shadows: 0.06, blacks: -0.12,
                          saturation: 0.12, vibrance: 0.41)),
        .init(id: "portrait", title: "Soft Portrait", category: .everyday,
              look: .init(exposure: 0.1, contrast: -0.27, highlights: -0.24, shadows: 0.27,
                          blacks: 0.10, temperature: 0.07, tint: 0.065, saturation: -0.12)),
        .init(id: "golden-hour", title: "Golden Hour", category: .color,
              look: .init(exposure: 0.1, contrast: 0.20, highlights: -0.30, shadows: 0.10,
                          temperature: 0.43, tint: 0.08, vibrance: 0.17)),
        .init(id: "cinema", title: "Quiet Cinema", category: .color,
              look: .init(exposure: -0.2, contrast: 0.25, highlights: -0.42, shadows: -0.06,
                          whites: -0.14, blacks: 0.21, temperature: -0.09, tint: -0.14, saturation: -0.37)),
        .init(id: "copper", title: "Copper", category: .color,
              look: .init(exposure: -0.1, contrast: 0.38, highlights: -0.24, shadows: -0.19,
                          whites: -0.11, blacks: -0.19, temperature: 0.32, tint: 0.21, saturation: -0.26)),
        .init(id: "fade", title: "Faded Color", category: .everyday,
              look: .init(exposure: 0.1, contrast: -0.39, highlights: -0.10, shadows: 0.19,
                          whites: -0.10, blacks: 0.49, temperature: 0.11, saturation: -0.28)),
        .init(id: "silver", title: "Silver", category: .monochrome,
              look: .init(contrast: 0.62, highlights: -0.16, shadows: -0.27, blacks: -0.28, saturation: -1)),
        .init(id: "matte-bw", title: "Matte B&W", category: .monochrome,
              look: .init(contrast: -0.29, highlights: -0.25, shadows: 0.33, whites: -0.13,
                          blacks: 0.56, saturation: -1)),
    ]

    func apply(to recipe: DevelopRecipe) -> DevelopRecipe { look.framedLike(recipe) }
}

extension DevelopRecipe {
    func framedLike(_ recipe: Self) -> Self {
        var result = self
        result.crop = recipe.crop
        result.quarterTurns = recipe.quarterTurns
        return result
    }

    var unframed: Self { framedLike(Self()) }
}

struct DevelopPresetStrip: View {
    let adjustments: InspectorAdjustments
    let entry: LibraryEntry
    let thumbnailSource: CGImage?
    let importActive: Bool
    @Binding var expanded: Bool
    @State private var category: DevelopPreset.Category?
    @State private var batch: ThumbnailBatch?

    private struct SourceID: Equatable {
        let entry: LibraryEntry
        let pixels: ObjectIdentifier
    }

    private struct ThumbnailBatch {
        let source: SourceID
        var images: [String: CGImage]
    }

    private struct Request: Equatable {
        let source: SourceID?
        let enabled: Bool
        let importActive: Bool
    }

    private var sourceID: SourceID? { thumbnailSource.map { SourceID(entry: entry, pixels: ObjectIdentifier($0)) } }
    private var request: Request { Request(source: sourceID, enabled: expanded, importActive: importActive) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Button {
                    expanded.toggle()
                } label: {
                    Label("Presets", systemImage: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.plain)
                .help(expanded ? "Collapse presets" : "Expand presets")
                Spacer(minLength: 0)
                if expanded {
                    Picker("Preset category", selection: $category) {
                        Text("All Looks").tag(DevelopPreset.Category?.none)
                        ForEach(DevelopPreset.Category.allCases) { group in
                            Text(group.rawValue).tag(Optional(group))
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 85)
                    Button {
                        adjustments.undoPreset()
                    } label: {
                        Label("Undo preset", systemImage: "arrow.uturn.backward").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help("Undo the last preset")
                    .disabled(!adjustments.canUndoPreset)
                    .frame(width: 22)
                }
            }
            .frame(height: 20)
            if expanded {
                ScrollView(.horizontal) {
                    HStack(spacing: 7) {
                        ForEach(DevelopPreset.all.filter { category == nil || $0.category == category }) { preset in
                            card(preset)
                        }
                    }
                    .padding(.vertical, 1)
                }
                .scrollIndicators(.hidden)
                .frame(height: 71)
                .id(category)
            }
        }
        .task(id: request) { await renderThumbnails() }
    }

    private func card(_ preset: DevelopPreset) -> some View {
        let active = adjustments.draft.unframed == preset.look
        let rendered = batch?.source == sourceID ? batch?.images[preset.id] : nil
        return Button {
            adjustments.apply(preset)
        } label: {
            VStack(spacing: 3) {
                RoundedRectangle(cornerRadius: 5)
                    .fill(.white.opacity(0.08))
                    .frame(width: 67, height: 42)
                    .overlay {
                        if let rendered {
                            Image(decorative: rendered, scale: 1)
                                .resizable().scaledToFill()
                                .frame(width: 67, height: 42)
                                .clipped()
                        } else {
                            Image(systemName: "photo")
                                .font(.system(size: 13))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .overlay(alignment: .topTrailing) {
                        if active {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.white, Color.accentColor)
                                .padding(3)
                        }
                    }
                    .overlay(RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(active ? Color.accentColor : .white.opacity(0.13), lineWidth: active ? 2 : 1))
                Text(preset.title)
                    .font(.system(size: 10, weight: active ? .semibold : .regular))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(width: 67, height: 24, alignment: .top)
            }
        }
        .buttonStyle(.plain)
        .help("Apply \(preset.title)")
        .accessibilityLabel(preset.title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func renderThumbnails() async {
        guard expanded, let thumbnailSource, let sourceID, !Task.isCancelled else { return }
        if batch?.source == sourceID, batch?.images.count == DevelopPreset.all.count { return }
        // Start after the useful photo is already visible. Use its pixels without
        // reopening the source. Thumbnail renders never queue ahead of photo edits.
        do {
            try await Task.sleep(for: .milliseconds(importActive ? 650 : 250))
            let small = try await DevelopRenderer.thumbnails.smallVersion(thumbnailSource)
            var images = batch?.source == sourceID ? batch?.images ?? [:] : [:]
            for preset in DevelopPreset.all where images[preset.id] == nil {
                try Task.checkCancellation()
                if importActive { try await Task.sleep(for: .milliseconds(28)) }
                let image = try await DevelopRenderer.thumbnails.render(small, recipe: preset.look)
                try Task.checkCancellation()
                images[preset.id] = image
                batch = ThumbnailBatch(source: sourceID, images: images)
            }
        } catch {
            // A missing preview leaves its button and the actual photo edit usable.
        }
    }
}
