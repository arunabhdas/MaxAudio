import AVKit
import SwiftUI

struct PlayerView: View {
    let itemID: UUID

    @Environment(AppModel.self) private var model
    @State private var scrubTime: Double?
    @State private var showsExport = false
    @State private var isMissing = false

    private var item: LibraryItem? {
        model.library.item(withID: itemID)
    }

    private var isLoaded: Bool {
        model.player.item?.id == itemID
    }

    var body: some View {
        @Bindable var player = model.player

        Form {
            if isMissing {
                ContentUnavailableView(
                    "Media Unavailable",
                    systemImage: "exclamationmark.triangle",
                    description: Text("The original file or track is no longer on this device.")
                )
            } else {
                Section {
                    VStack(spacing: 16) {
                        artwork
                        VStack(spacing: 2) {
                            Text(item?.title ?? "")
                                .font(.headline)
                                .multilineTextAlignment(.center)
                            if let artist = item?.artist {
                                Text(artist)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        scrubber
                        transport
                        MeterView(meters: player.meters, isActive: isLoaded && player.isPlaying)
                    }
                    .padding(.vertical, 8)

                    if let error = player.lastError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }

                Section("Boost") {
                    BoostControls(settings: $player.settings)
                }
                .disabled(!isLoaded)

                Section {
                    Button("Save Boosted Copy…", systemImage: "square.and.arrow.down") {
                        showsExport = true
                    }
                    .disabled(!isLoaded)
                } footer: {
                    Text("Creates a new file with this boost applied. The original is not changed.")
                }
            }
        }
        .navigationTitle(item?.kind == .video ? "Video" : "Audio")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: itemID) {
            await load()
        }
        .sheet(isPresented: $showsExport) {
            if let item {
                ExportSheet(item: item, settings: model.player.settings)
            }
        }
    }

    @ViewBuilder
    private var artwork: some View {
        if isLoaded, model.player.hasVideo {
            VideoPlayer(player: model.player.player)
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        } else {
            RoundedRectangle(cornerRadius: 16)
                .fill(.quaternary)
                .frame(width: 140, height: 140)
                .overlay {
                    if model.player.isLoading {
                        ProgressView()
                    } else {
                        Image(systemName: item?.symbolName ?? "music.note")
                            .font(.system(size: 52))
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityHidden(true)
        }
    }

    private var scrubber: some View {
        let player = model.player
        let duration = max(isLoaded ? player.duration : (item?.duration ?? 0), 1)
        let position = scrubTime ?? (isLoaded ? player.currentTime : 0)
        return VStack(spacing: 2) {
            Slider(
                value: Binding(get: { min(position, duration) }, set: { scrubTime = $0 }),
                in: 0...duration
            ) {
                Text("Position")
            } onEditingChanged: { editing in
                if !editing, let scrubTime {
                    player.seek(to: scrubTime)
                    self.scrubTime = nil
                }
            }
            .accessibilityValue(timeString(position))
            HStack {
                Text(timeString(position))
                Spacer()
                Text("-" + timeString(max(duration - position, 0)))
            }
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        .disabled(!isLoaded)
    }

    private var transport: some View {
        let player = model.player
        return HStack(spacing: 36) {
            Button("Back 15 Seconds", systemImage: "gobackward.15") {
                player.skip(by: -15)
            }
            .font(.title2)

            Button(player.isPlaying && isLoaded ? "Pause" : "Play", systemImage: player.isPlaying && isLoaded ? "pause.fill" : "play.fill") {
                Task { await player.togglePlayPause() }
            }
            .font(.system(size: 40))
            .contentTransition(.symbolEffect(.replace))

            Button("Forward 15 Seconds", systemImage: "goforward.15") {
                player.skip(by: 15)
            }
            .font(.title2)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .disabled(!isLoaded)
    }

    private func load() async {
        guard let item, let url = model.library.mediaURL(for: item) else {
            isMissing = true
            return
        }
        isMissing = false
        await model.player.load(item, url: url)
    }

    private func timeString(_ seconds: Double) -> String {
        Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}
