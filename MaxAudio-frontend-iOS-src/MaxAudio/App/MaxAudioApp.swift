import AppIntents
import SwiftUI

@main
struct MaxAudioApp: App {
    @State private var model = AppModel.shared

    init() {
        // Runs for background launches too (for example when the Control
        // Center toggle starts Live Listen), before any intent is performed.
        AppModel.shared.bootstrap()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onOpenURL { url in
                    Task { await model.importIncoming(url) }
                }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.selectedTab) {
            Tab("Listen", systemImage: "ear", value: AppTab.listen) {
                NavigationStack {
                    ListenView()
                }
            }
            Tab("Boost", systemImage: "waveform", value: AppTab.boost) {
                BoostLibraryView()
            }
            Tab("Devices", systemImage: "headphones", value: AppTab.devices) {
                NavigationStack {
                    DevicesView()
                }
            }
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                NavigationStack {
                    SettingsView()
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .alert("Couldn't Add File", isPresented: Binding(
            get: { model.importError != nil },
            set: { if !$0 { model.importError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.importError ?? "")
        }
    }
}

/// Makes Live Listen available to Siri, Spotlight, Shortcuts and the Action Button.
struct MaxAudioShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartLiveListenIntent(),
            phrases: [
                "Start Live Listen in \(.applicationName)",
                "Start listening with \(.applicationName)",
            ],
            shortTitle: "Start Live Listen",
            systemImageName: "ear"
        )
        AppShortcut(
            intent: StopLiveListenIntent(),
            phrases: [
                "Stop Live Listen in \(.applicationName)",
                "Stop listening with \(.applicationName)",
            ],
            shortTitle: "Stop Live Listen",
            systemImageName: "stop.fill"
        )
    }
}
