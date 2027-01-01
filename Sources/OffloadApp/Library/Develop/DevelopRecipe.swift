import CryptoKit
import Foundation
import OffloadCore

/// All values are neutral at zero. They describe a rendition, never a file edit.
struct DevelopRecipe: Codable, Equatable, Hashable, Sendable {
    var exposure = 0.0
    var contrast = 0.0
    var highlights = 0.0
    var shadows = 0.0
    var whites = 0.0
    var blacks = 0.0
    var temperature = 0.0
    var tint = 0.0
    var saturation = 0.0
    var vibrance = 0.0
    var quarterTurns = 0
    var crop: Crop = .original

    enum Crop: String, Codable, CaseIterable, Sendable {
        case original, square, portrait, landscape, wide

        var title: String {
            switch self {
            case .original: "Original"
            case .square: "1:1"
            case .portrait: "4:5"
            case .landscape: "3:2"
            case .wide: "16:9"
            }
        }

        var ratio: Double? {
            switch self {
            case .original: nil
            case .square: 1
            case .portrait: 4.0 / 5
            case .landscape: 3.0 / 2
            case .wide: 16.0 / 9
            }
        }
    }

    var isValid: Bool {
        (-3...3).contains(exposure) && (0...3).contains(quarterTurns)
        && [contrast, highlights, shadows, whites, blacks, temperature, tint, saturation, vibrance]
            .allSatisfy { (-1...1).contains($0) }
    }

    mutating func rotate(by turns: Int) {
        quarterTurns = (quarterTurns + turns + 4) % 4
    }
}

/// The library path distinguishes neighboring assets, even when their bytes match.
/// The digest keeps a replacement at the same path from inheriting any adjustments.
struct DevelopAsset: Equatable, Sendable {
    let source: URL
    let digest: String

    static func directoryKey(for url: URL) -> String {
        SHA256.hash(data: Data(url.standardizedFileURL.path.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

struct DevelopVersion: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let date: Date
    let recipe: DevelopRecipe
}

struct DevelopDocument: Codable, Equatable, Sendable {
    let schema: Int
    let digest: String
    /// Newest first. Restoring a version copies it into the draft.
    var versions: [DevelopVersion]

    var current: DevelopVersion? { versions.first }
}

enum DevelopError: LocalizedError {
    case unsupportedSource, unsupportedRAW, sourceChanged, sourceTooLarge, invalidRecipe, invalidDocument
    case conflictingSave, renderFailed, encodeFailed, destinationChanged, publicationUnsupported

    var errorDescription: String? {
        switch self {
        case .unsupportedSource: "Develop supports JPEG and camera RAW originals."
        case .unsupportedRAW: "Apple’s native decoder could not render this RAW. If there is a JPEG companion, open it in Develop."
        case .sourceChanged: "The source photo changed. Reopen it before saving or exporting."
        case .sourceTooLarge: "This source exceeds Develop’s 80 megapixel or 128 MiB limit."
        case .invalidRecipe: "These adjustment values are out of range."
        case .invalidDocument: "The local adjustment file cannot be read by this version of SD Offload."
        case .conflictingSave: "Adjustments were saved in another window. Reopen Develop to see the latest version."
        case .renderFailed: "SD Offload couldn’t render this photo."
        case .encodeFailed: "SD Offload couldn’t encode the JPEG export."
        case .destinationChanged: "The export folder changed. Choose the folder again."
        case .publicationUnsupported: "Choose a folder that supports publishing a new file without replacing an existing file, such as a local Mac folder."
        }
    }
}

/// Lookups are per asset. Browsing the gallery never enumerates recipe files.
actor DevelopStore {
    static let shared = DevelopStore()
    private let overrideRoot: URL?

    init(root: URL? = nil) { overrideRoot = root }

    private var root: URL {
        overrideRoot ?? Paths.appSupport.appendingPathComponent("Develop Recipes", isDirectory: true)
    }

    private func directory(for source: URL) -> URL {
        root.appendingPathComponent(DevelopAsset.directoryKey(for: source), isDirectory: true)
    }

    func mayHaveRecipe(for source: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory(for: source).path)
    }

    func load(_ asset: DevelopAsset) throws -> DevelopDocument? {
        let file = file(for: asset)
        let document: DevelopDocument
        do {
            document = try JSONIO.load(DevelopDocument.self, from: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        guard document.schema == 1, document.digest == asset.digest, !document.versions.isEmpty,
              document.versions.allSatisfy({ $0.recipe.isValid }) else { throw DevelopError.invalidDocument }
        return document
    }

    func save(_ recipe: DevelopRecipe, asset: DevelopAsset, expecting revision: UUID?) throws -> DevelopDocument {
        try Task.checkCancellation()
        guard recipe.isValid else { throw DevelopError.invalidRecipe }
        var document = try load(asset) ?? DevelopDocument(schema: 1, digest: asset.digest, versions: [])
        guard document.current?.id == revision else { throw DevelopError.conflictingSave }
        if document.current?.recipe == recipe { return document }
        document.versions.insert(DevelopVersion(id: UUID(), date: .now, recipe: recipe), at: 0)
        document.versions = Array(document.versions.prefix(12))
        let file = file(for: asset)
        try JSONIO.saveDurable(document, to: file)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return document
    }

    private func file(for asset: DevelopAsset) -> URL {
        directory(for: asset.source).appendingPathComponent(asset.digest + ".json")
    }
}
