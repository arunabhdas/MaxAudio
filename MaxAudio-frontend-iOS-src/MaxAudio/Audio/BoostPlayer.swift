import AVFoundation
import Foundation
import MediaPlayer
import Observation

/// Plays one library item (audio or video) through the boost tap.
@MainActor
@Observable
final class BoostPlayer {
    let player = AVPlayer()

    private(set) var item: LibraryItem?
    private(set) var isPlaying = false
    private(set) var isLoading = false
    private(set) var hasVideo = false
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var meters = MeterReading.silent
    private(set) var lastError: String?

    var settings = BoostSettings() {
        didSet {
            guard settings != oldValue else { return }
            tap?.update(settings)
            if let item, !isApplyingItemSettings {
                onSettingsChanged?(item.id, settings)
            }
        }
    }

    /// Called just before playback starts, so Live Listen can stop.
    @ObservationIgnored var onWillPlay: (@MainActor () async -> Void)?
    /// Called when the user changes the boost for the loaded item.
    @ObservationIgnored var onSettingsChanged: (@MainActor (UUID, BoostSettings) -> Void)?

    @ObservationIgnored private let session: AudioSessionController
    @ObservationIgnored private let observers = NotificationObserver()
    @ObservationIgnored private var tap: AudioTapContext?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var isApplyingItemSettings = false
    @ObservationIgnored private var loadGeneration = 0

    init(session: AudioSessionController) {
        self.session = session
        // Keep audio flowing through the tap instead of handing video to AirPlay.
        player.allowsExternalPlayback = false

        player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, time.isNumeric else { return }
                self.currentTime = time.seconds
            }
        }
        statusObservation = player.observe(\.timeControlStatus) { [weak self] player, _ in
            let playing = player.timeControlStatus != .paused
            Task { @MainActor in
                self?.playbackStateChanged(playing)
            }
        }
        observers.observe(AVPlayerItem.didPlayToEndTimeNotification) { [weak self] in
            guard let self else { return }
            self.player.pause()
            self.player.seek(to: .zero)
            self.currentTime = 0
        }
        configureRemoteCommands()
    }

    // MARK: - Loading

    func load(_ item: LibraryItem, url: URL) async {
        if self.item?.id == item.id, player.currentItem != nil { return }
        unload()
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        lastError = nil
        self.item = item
        isApplyingItemSettings = true
        settings = item.settings
        isApplyingItemSettings = false

        do {
            let asset = AVURLAsset(url: url)
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            let assetDuration = try await asset.load(.duration)
            guard generation == loadGeneration else { return }

            let playerItem = AVPlayerItem(asset: asset)
            if let track = audioTracks.first {
                let tap = AudioTapContext(settings: settings)
                playerItem.audioMix = tap.makeAudioMix(for: track)
                self.tap = tap
            }
            hasVideo = !videoTracks.isEmpty
            duration = assetDuration.isNumeric ? assetDuration.seconds : item.duration
            currentTime = 0
            player.replaceCurrentItem(with: playerItem)
            updateNowPlaying()
        } catch {
            guard generation == loadGeneration else { return }
            lastError = "This file couldn't be opened: \(error.localizedDescription)"
            self.item = nil
        }
        isLoading = false
    }

    func unload() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        tap = nil
        item = nil
        hasVideo = false
        currentTime = 0
        duration = 0
        meters = .silent
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: - Transport

    func play() async {
        guard player.currentItem != nil else { return }
        await onWillPlay?()
        do {
            try session.configure(.playback)
            try await session.activate()
            player.play()
        } catch {
            lastError = "Playback couldn't start: \(error.localizedDescription)"
        }
    }

    func pause() {
        player.pause()
    }

    func togglePlayPause() async {
        if isPlaying {
            pause()
        } else {
            await play()
        }
    }

    func seek(to seconds: Double) {
        let clamped = min(max(seconds, 0), duration)
        currentTime = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        updateNowPlaying()
    }

    func skip(by seconds: Double) {
        seek(to: currentTime + seconds)
    }

    // MARK: - State

    private func playbackStateChanged(_ playing: Bool) {
        guard playing != isPlaying else { return }
        isPlaying = playing
        updateNowPlaying()
        if playing {
            startMetering()
        } else {
            meterTask?.cancel()
            meterTask = nil
            meters = .silent
        }
    }

    private func startMetering() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, !Task.isCancelled else { return }
                self.meters = self.tap?.readMeters() ?? .silent
            }
        }
    }

    // MARK: - Lock Screen and Control Center

    private func updateNowPlaying() {
        guard let item else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: item.title,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let artist = item.artist {
            info[MPMediaItemPropertyArtist] = artist
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in await self?.play() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in await self?.togglePlayPause() }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(by: 15) }
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(by: -15) }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else {
                return .commandFailed
            }
            Task { @MainActor in self?.seek(to: position) }
            return .success
        }
    }
}
