import SwiftUI

@main
struct AlbumsApp: App {
    @StateObject private var library = LibraryStore()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            AlbumsHome(store: library)
                .task {
                    #if DEBUG
                    // Unit-test hosts must never request access to a real photo library.
                    if NSClassFromString("XCTestCase") != nil ||
                        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
                    #endif
                    library.restore()
                }
                .onChange(of: phase) { _, phase in
                    if phase == .background { library.enteredBackground() }
                    if phase == .active { library.becameActive() }
                }
        }
    }
}
