import AVFoundation
import SwiftUI

@MainActor
final class PhoneAudioPlayer: ObservableObject {
    @Published private(set) var current: UUID?
    @Published private(set) var progress = 0.0
    @Published private(set) var playing = false
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private let session = AVAudioSession.sharedInstance()

    func toggle(_ id: UUID, url: URL) throws {
        if current == id, playing {
            player?.pause()
            timer?.invalidate()
            playing = false
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            return
        }
        if current != id {
            try stop()
            player = try AVAudioPlayer(contentsOf: url)
        }
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        guard player?.play() == true else {
            try stop()
            throw CocoaError(.fileReadCorruptFile)
        }
        current = id
        playing = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playing, let player = self.player else { return }
                if player.isPlaying {
                    self.progress = player.currentTime / player.duration
                } else {
                    do { try self.stop() }
                    catch { self.failure = error.localizedDescription }
                }
            }
        }
    }

    @Published var failure: String?

    func stop() throws {
        guard let player else { return }
        timer?.invalidate()
        player.stop()
        self.player = nil
        current = nil
        playing = false
        progress = 0
        try session.setActive(false, options: .notifyOthersOnDeactivation)
    }
}
