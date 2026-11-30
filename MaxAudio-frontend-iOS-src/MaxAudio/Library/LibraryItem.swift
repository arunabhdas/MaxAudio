import Foundation

/// One entry in the Boost library, with the boost the user last chose for it.
struct LibraryItem: Identifiable, Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case audio
        case video
    }

    enum Source: Codable, Hashable, Sendable {
        /// A file copied into the app's library folder.
        case file(name: String)
        /// A DRM-free track that stays in the system Music library.
        case mediaLibrary(persistentID: UInt64)
    }

    let id: UUID
    var title: String
    var artist: String?
    var kind: Kind
    var source: Source
    var duration: Double
    var addedAt: Date
    var settings: BoostSettings

    var symbolName: String {
        kind == .video ? "film" : "music.note"
    }

    var subtitle: String {
        let length = Duration.seconds(duration).formatted(.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond))
        if let artist, !artist.isEmpty {
            return "\(artist) · \(length)"
        }
        return length
    }
}

/// What the Music library picker hands back for one chosen track.
struct MediaItemReference: Sendable {
    let persistentID: UInt64
    let title: String
    let artist: String?
    let duration: Double
    /// False for Apple Music streaming and other protected tracks.
    let isPlayable: Bool
}
