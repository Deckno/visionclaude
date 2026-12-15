import SwiftUI
import MWDATCore

@main
struct ClaudeVisionApp: App {
    init() {
        do {
            try Wearables.configure()
            print("[App] DAT SDK configured")
        } catch {
            print("[App] DAT SDK configuration failed: \(error)")
            RayBanManager.configureError = error.localizedDescription
        }
    }

    var body: some Scene {
        WindowGroup {
            // Meta AI registration/permission callbacks are handled in ContentView (RayBanManager.handleUrl).
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}
