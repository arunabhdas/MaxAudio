import MediaPlayer
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct BoostLibraryView: View {
    @Environment(AppModel.self) private var model

    @State private var path: [UUID] = []
    @State private var showsFileImporter = false
    @State private var showsMusicPicker = false
    @State private var showsPhotosPicker = false
    @State private var photoSelection: [PhotosPickerItem] = []
    @State private var isImporting = false
    @State private var message: String?

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(model.library.items) { item in
                    NavigationLink(value: item.id) {
                        LibraryRow(item: item, isCurrent: model.player.item?.id == item.id && model.player.isPlaying)
                    }
                }
                .onDelete(perform: delete)
            }
            .overlay {
                if model.library.items.isEmpty {
                    ContentUnavailableView {
                        Label("No Media Yet", systemImage: "waveform")
                    } description: {
                        Text("Add audio or video to play it louder than iOS allows, and save boosted copies.")
                    } actions: {
                        addMenu(title: "Add Media")
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle("Boost")
            .navigationDestination(for: UUID.self) { id in
                PlayerView(itemID: id)
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    if isImporting {
                        ProgressView()
                    } else {
                        addMenu(title: "Add")
                            .labelStyle(.iconOnly)
                    }
                }
            }
        }
        .fileImporter(isPresented: $showsFileImporter, allowedContentTypes: [.audio, .movie], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            importFiles(urls)
        }
        .sheet(isPresented: $showsMusicPicker) {
            MusicLibraryPicker { references in
                showsMusicPicker = false
                let skipped = model.library.addMediaItems(references)
                if skipped > 0 {
                    message = "\(skipped) track\(skipped == 1 ? " was" : "s were") skipped. Apple Music and other protected tracks can't be boosted by any app."
                }
            }
            .ignoresSafeArea()
        }
        .photosPicker(isPresented: $showsPhotosPicker, selection: $photoSelection, matching: .videos)
        .onChange(of: photoSelection) { _, selection in
            guard !selection.isEmpty else { return }
            photoSelection = []
            importVideos(selection)
        }
        .onChange(of: model.itemToOpen, initial: true) { _, id in
            guard let id else { return }
            model.itemToOpen = nil
            path = [id]
        }
        .alert("Boost Library", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }

    private func addMenu(title: String) -> some View {
        Menu {
            Button("Files", systemImage: "folder") { showsFileImporter = true }
            Button("Music Library", systemImage: "music.note.list") { showsMusicPicker = true }
            Button("Videos from Photos", systemImage: "photo.on.rectangle") { showsPhotosPicker = true }
        } label: {
            Label(title, systemImage: "plus")
        }
    }

    private func delete(at offsets: IndexSet) {
        for item in offsets.map({ model.library.items[$0] }) {
            if model.player.item?.id == item.id {
                model.player.unload()
            }
            model.library.remove(item)
        }
    }

    private func importFiles(_ urls: [URL]) {
        isImporting = true
        Task {
            var failures: [String] = []
            for url in urls {
                do {
                    try await model.library.importFile(at: url)
                } catch {
                    failures.append(url.lastPathComponent)
                }
            }
            isImporting = false
            if !failures.isEmpty {
                message = "Couldn't add: \(failures.joined(separator: ", ")). The file may be protected or in an unsupported format."
            }
        }
    }

    private func importVideos(_ selection: [PhotosPickerItem]) {
        isImporting = true
        Task {
            var failed = 0
            for picked in selection {
                guard let movie = try? await picked.loadTransferable(type: PickedMovie.self) else {
                    failed += 1
                    continue
                }
                do {
                    try await model.library.importFile(at: movie.url, title: movie.name)
                } catch {
                    failed += 1
                }
                try? FileManager.default.removeItem(at: movie.url)
            }
            isImporting = false
            if failed > 0 {
                message = "\(failed) video\(failed == 1 ? "" : "s") couldn't be added."
            }
        }
    }
}

private struct LibraryRow: View {
    let item: LibraryItem
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: isCurrent ? "speaker.wave.2.fill" : item.symbolName)
                .font(.title3)
                .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .lineLimit(1)
                Text(item.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if item.settings.gainDB > 0 {
                Text(formatDecibels(item.settings.gainDB))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.tint.opacity(0.15), in: Capsule())
                    .foregroundStyle(.tint)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A video handed over by the Photos picker, copied somewhere we can read it.
private struct PickedMovie: Transferable {
    let url: URL
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let copy = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).\(received.file.pathExtension)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy, name: received.file.deletingPathExtension().lastPathComponent)
        }
    }
}

/// The system Music library picker.
private struct MusicLibraryPicker: UIViewControllerRepresentable {
    let onFinish: ([MediaItemReference]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    func makeUIViewController(context: Context) -> MPMediaPickerController {
        let picker = MPMediaPickerController(mediaTypes: .anyAudio)
        picker.allowsPickingMultipleItems = true
        // Streaming and DRM-protected tracks cannot be processed, so don't offer them.
        picker.showsCloudItems = false
        picker.showsItemsWithProtectedAssets = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: MPMediaPickerController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, @preconcurrency MPMediaPickerControllerDelegate {
        private let onFinish: ([MediaItemReference]) -> Void

        init(onFinish: @escaping ([MediaItemReference]) -> Void) {
            self.onFinish = onFinish
        }

        func mediaPicker(_ mediaPicker: MPMediaPickerController, didPickMediaItems mediaItemCollection: MPMediaItemCollection) {
            onFinish(mediaItemCollection.items.map { item in
                MediaItemReference(
                    persistentID: item.persistentID,
                    title: item.title ?? "Untitled",
                    artist: item.artist,
                    duration: item.playbackDuration,
                    isPlayable: item.assetURL != nil && !item.hasProtectedAsset
                )
            })
        }

        func mediaPickerDidCancel(_ mediaPicker: MPMediaPickerController) {
            onFinish([])
        }
    }
}
