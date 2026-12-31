import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var phone: PhoneConnectivityManager
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var player = PhoneAudioPlayer()
    @StateObject private var recorder = PhoneAudioRecorder()

    var body: some View {
        NavigationStack { HomeView(player: player) }
            .environmentObject(player).environmentObject(recorder)
            .foregroundStyle(IOSTheme.ink).buttonStyle(.plain)
            .preferredColorScheme(.light)
            .task(id: scenePhase) {
                if scenePhase == .active { await phone.refreshTranscriptions(automatic: true) }
            }
            .task(id: scenePhase == .active ? phone.pendingTranscriptionIDs : []) {
                if scenePhase == .active { await phone.pollTranscriptions() }
            }
            .alert("操作失败", isPresented: Binding(get: {
                phone.failure != nil || player.failure != nil
            }, set: { if !$0 { phone.failure = nil; player.failure = nil } })) {
                Button("好") {}
            } message: { Text(phone.failure ?? player.failure ?? "") }
    }
}
