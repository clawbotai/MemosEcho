import SwiftUI

@main
struct MemosWatchIOSApp: App {
    @StateObject private var phone = PhoneConnectivityManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(phone)
        }
    }
}
