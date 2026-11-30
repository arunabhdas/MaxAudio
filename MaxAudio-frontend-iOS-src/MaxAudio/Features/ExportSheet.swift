import SwiftUI
import Synchronization

/// Saves a copy of a library item with the boost baked into its audio track.
struct ExportSheet: View {
    let item: LibraryItem
    let settings: BoostSettings

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @AppStorage(ExportPreferences.formatKey) private var formatRaw = ExportAudioFormat.aac.rawValue

    @State private var phase: Phase = .ready
    @State private var exportTask: Task<Void, Never>?

    private enum Phase {
        case ready
        case exporting(Double)
        case finished(URL)
        case failed(String)
    }

    private var format: ExportAudioFormat {
        ExportAudioFormat(rawValue: formatRaw) ?? .aac
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("File", value: item.title)
                    LabeledContent("Boost", value: formatDecibels(settings.gainDB))
                    if item.kind == .audio {
                        Picker("Audio Format", selection: $formatRaw) {
                            ForEach(ExportAudioFormat.allCases) { format in
                                Text(format.title).tag(format.rawValue)
                            }
                        }
                        .disabled(isBusy)
                    } else {
                        LabeledContent("Audio Format", value: "AAC")
                    }
                } footer: {
                    Text(item.kind == .video
                        ? "The video is copied without re-encoding, so picture quality is unchanged. Only the audio track is replaced."
                        : "The original file is not changed.")
                }

                Section {
                    switch phase {
                    case .ready:
                        Button("Create Boosted Copy", systemImage: "wand.and.sparkles") {
                            start()
                        }
                    case .exporting(let progress):
                        ProgressView(value: progress) {
                            Text("Creating boosted copy…")
                        } currentValueLabel: {
                            Text(progress, format: .percent.precision(.fractionLength(0)))
                        }
                    case .finished(let url):
                        Label("Boosted copy is ready", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        ShareLink(item: url) {
                            Label("Share or Save…", systemImage: "square.and.arrow.up")
                        }
                    case .failed(let reason):
                        Label(reason, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Button("Try Again", systemImage: "arrow.clockwise") {
                            start()
                        }
                    }
                }
            }
            .navigationTitle("Save Boosted Copy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isFinished ? "Done" : "Cancel") {
                        exportTask?.cancel()
                        dismiss()
                    }
                }
            }
        }
        .interactiveDismissDisabled(isBusy)
        .presentationDetents([.medium, .large])
    }

    private var isBusy: Bool {
        if case .exporting = phase { return true }
        return false
    }

    private var isFinished: Bool {
        if case .finished = phase { return true }
        return false
    }

    private func start() {
        guard let source = model.library.mediaURL(for: item) else {
            phase = .failed("The original file or track is no longer on this device.")
            return
        }
        phase = .exporting(0)
        let relay = ProgressRelay { value in
            if case .exporting = phase {
                phase = .exporting(value)
            }
        }
        let settings = settings
        let format = format
        let baseName = ExportPreferences.fileName(for: item.title, gainDB: settings.gainDB)

        exportTask = Task {
            do {
                let result = try await BoostExporter.export(
                    source: source,
                    settings: settings,
                    audioFormat: format,
                    directory: ExportPreferences.directory,
                    baseName: baseName,
                    progress: { relay.report($0) }
                )
                phase = .finished(result.url)
            } catch is CancellationError {
                phase = .ready
            } catch {
                phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }
}

enum ExportPreferences {
    static let formatKey = "export.audioFormat"

    /// Finished exports wait here until the user shares or saves them.
    static var directory: URL {
        URL.temporaryDirectory.appending(path: "Exports", directoryHint: .isDirectory)
    }

    static func fileName(for title: String, gainDB: Double) -> String {
        let cleaned = title
            .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(cleaned.isEmpty ? "Audio" : cleaned) (Boosted \(formatDecibels(gainDB)))"
    }
}

/// Forwards export progress from the background export queue to the main
/// actor, at most once per percentage point.
private final class ProgressRelay: Sendable {
    private let lastReported = Mutex<Double>(-1)
    private let handler: @MainActor (Double) -> Void

    init(handler: @escaping @MainActor (Double) -> Void) {
        self.handler = handler
    }

    func report(_ value: Double) {
        let shouldForward = lastReported.withLock { last in
            guard value - last >= 0.01 || value >= 1 else { return false }
            last = value
            return true
        }
        guard shouldForward else { return }
        Task { @MainActor in
            handler(value)
        }
    }
}
