import AVFoundation
import Foundation
import MediaPlayer
import Observation

enum LibraryError: LocalizedError {
    case unsupported
    case copyFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupported: "MaxAudio can't play this file. It may be protected or in an unsupported format."
        case .copyFailed(let detail): "The file couldn't be added: \(detail)"
        }
    }
}

/// The persistent Boost library: imported files are copied into the app's
/// own storage and listed here together with their saved boost settings.
@MainActor
@Observable
final class LibraryStore {
    private(set) var items: [LibraryItem] = []

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var indexURL: URL { directory.appending(path: "library.json") }

    /// - Parameter directory: Where files and the index live. Defaults to
    ///   Application Support/Library; tests pass a temporary folder.
    init(directory: URL? = nil) {
        self.directory = directory ?? URL.applicationSupportDirectory.appending(path: "Library", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        load()
    }

    // MARK: - Adding

    /// Copies a file into the library. Handles security-scoped URLs from the
    /// Files picker, the share sheet and "Open in MaxAudio".
    @discardableResult
    func importFile(at url: URL, title: String? = nil) async throws -> LibraryItem {
        let id = UUID()
        let fileExtension = url.pathExtension.isEmpty ? "m4a" : url.pathExtension
        let name = "\(id.uuidString).\(fileExtension)"
        let destination = directory.appending(path: name)

        let details: FileDetails
        do {
            details = try await Self.copyAndInspect(from: url, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }

        let fallbackTitle = url.deletingPathExtension().lastPathComponent
        let item = LibraryItem(
            id: id,
            title: title ?? details.title ?? fallbackTitle,
            artist: details.artist,
            kind: details.hasVideo ? .video : .audio,
            source: .file(name: name),
            duration: details.duration,
            addedAt: .now,
            settings: BoostSettings()
        )
        items.insert(item, at: 0)
        save()
        return item
    }

    /// Adds Music library tracks by reference. Returns how many were skipped
    /// because they are protected or not downloaded.
    @discardableResult
    func addMediaItems(_ references: [MediaItemReference]) -> Int {
        var skipped = 0
        for reference in references {
            guard reference.isPlayable else {
                skipped += 1
                continue
            }
            let alreadyAdded = items.contains { $0.source == .mediaLibrary(persistentID: reference.persistentID) }
            guard !alreadyAdded else { continue }
            items.insert(LibraryItem(
                id: UUID(),
                title: reference.title,
                artist: reference.artist,
                kind: .audio,
                source: .mediaLibrary(persistentID: reference.persistentID),
                duration: reference.duration,
                addedAt: .now,
                settings: BoostSettings()
            ), at: 0)
        }
        save()
        return skipped
    }

    // MARK: - Editing

    func remove(_ item: LibraryItem) {
        if case .file(let name) = item.source {
            try? FileManager.default.removeItem(at: directory.appending(path: name))
        }
        items.removeAll { $0.id == item.id }
        save()
    }

    func updateSettings(for id: UUID, to settings: BoostSettings) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].settings != settings else { return }
        items[index].settings = settings
        save()
    }

    func item(withID id: UUID) -> LibraryItem? {
        items.first { $0.id == id }
    }

    // MARK: - Playback

    /// The URL to play or export, or nil if the underlying media has gone away.
    func mediaURL(for item: LibraryItem) -> URL? {
        switch item.source {
        case .file(let name):
            let url = directory.appending(path: name)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        case .mediaLibrary(let persistentID):
            let predicate = MPMediaPropertyPredicate(value: NSNumber(value: persistentID), forProperty: MPMediaItemPropertyPersistentID)
            return MPMediaQuery(filterPredicates: [predicate]).items?.first?.assetURL
        }
    }

    // MARK: - Persistence

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([LibraryItem].self, from: data)
        else { return }
        items = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    // MARK: - File work (off the main actor)

    private struct FileDetails: Sendable {
        let duration: Double
        let hasVideo: Bool
        let title: String?
        let artist: String?
    }

    private nonisolated static func copyAndInspect(from source: URL, to destination: URL) async throws -> FileDetails {
        let scoped = source.startAccessingSecurityScopedResource()
        defer {
            if scoped { source.stopAccessingSecurityScopedResource() }
        }
        do {
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            throw LibraryError.copyFailed(error.localizedDescription)
        }

        let asset = AVURLAsset(url: destination)
        guard let isPlayable = try? await asset.load(.isPlayable), isPlayable,
              let audioTracks = try? await asset.loadTracks(withMediaType: .audio), !audioTracks.isEmpty
        else {
            throw LibraryError.unsupported
        }
        let duration = (try? await asset.load(.duration)) ?? .zero
        let hasVideo = ((try? await asset.loadTracks(withMediaType: .video)) ?? []).isEmpty == false
        let metadata = (try? await asset.load(.commonMetadata)) ?? []
        return FileDetails(
            duration: duration.isNumeric ? duration.seconds : 0,
            hasVideo: hasVideo,
            title: await string(for: .commonIdentifierTitle, in: metadata),
            artist: await string(for: .commonIdentifierArtist, in: metadata)
        )
    }

    private nonisolated static func string(for identifier: AVMetadataIdentifier, in metadata: [AVMetadataItem]) async -> String? {
        guard let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: identifier).first,
              let value = try? await item.load(.stringValue), !value.isEmpty
        else { return nil }
        return value
    }
}
