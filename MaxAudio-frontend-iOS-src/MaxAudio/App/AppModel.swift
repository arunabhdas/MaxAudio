import Foundation
import Observation

enum AppTab: Hashable, Sendable {
    case listen
    case boost
    case devices
    case settings
}

/// The app's object graph. A single shared instance exists so that App
/// Intents (Control Center, Shortcuts, the Live Activity's Stop button) reach
/// the same controllers as the UI, even when the app was launched in the
/// background without any scene.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let session: AudioSessionController
    let liveListen: LiveListenController
    let player: BoostPlayer
    let library: LibraryStore
    let bluetooth: BluetoothLEManager

    var selectedTab: AppTab = .listen
    /// Set when a file opened from another app has been imported, so the
    /// Boost tab can navigate straight to it.
    var itemToOpen: UUID?
    var importError: String?

    @ObservationIgnored private var didBootstrap = false

    private init() {
        let session = AudioSessionController()
        let liveListen = LiveListenController(session: session)
        let player = BoostPlayer(session: session)
        let library = LibraryStore()
        self.session = session
        self.liveListen = liveListen
        self.player = player
        self.library = library
        bluetooth = BluetoothLEManager()

        // Live Listen and the player share one audio session, so starting
        // either one stops the other.
        liveListen.onWillStart = { [player] in
            player.pause()
        }
        player.onWillPlay = { [liveListen] in
            await liveListen.stop()
        }
        player.onSettingsChanged = { [library] id, settings in
            library.updateSettings(for: id, to: settings)
        }
    }

    /// One-time launch work. Safe to call more than once.
    func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true
        try? session.configure(.idle)
        liveListen.cleanUpStaleState()
        LiveListenBridge.setActive = { [liveListen] active in
            if active {
                try await liveListen.start()
            } else {
                await liveListen.stop()
            }
        }
    }

    /// Handles a file sent from another app ("Open in MaxAudio", share sheet).
    func importIncoming(_ url: URL) async {
        do {
            let item = try await library.importFile(at: url)
            // Files delivered to the app's Inbox are copies we now own.
            if url.path.contains("/Inbox/") {
                try? FileManager.default.removeItem(at: url)
            }
            selectedTab = .boost
            itemToOpen = item.id
        } catch {
            importError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
