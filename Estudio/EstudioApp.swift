import SwiftUI

@main
struct EstudioApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(ProjectStore.shared)
                .preferredColorScheme(.dark)
        }
    }
}
