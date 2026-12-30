import SwiftUI
import WidgetKit

@main
struct MemosWatchApp: App {
    @StateObject private var watch = WatchConnectivityManager()

    var body: some Scene {
        WindowGroup {
            RecorderView()
                .environmentObject(watch)
                .task {
                    WidgetCenter.shared.reloadAllTimelines()
                }
        }
    }
}
