import SwiftUI

@main
struct AlbumsApp: App {
    @StateObject private var library = LibraryStore()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            AlbumsHome(store: library)
                .task { library.restore() }
                .onChange(of: phase) { _, phase in
                    if phase == .active { library.becameActive() }
                    else if phase == .background { Task { await ViewingHistory.shared.flush() } }
                }
        }
    }
}
