import AVFoundation
import MemosWatchCore
import SwiftUI

@MainActor
final class PhoneAudioRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    enum State { case idle, preparing, recording, paused, saving, saveFailed }
    @Published private(set) var state = State.idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var window = [Double]()
    @Published private(set) var denied = false
    @Published var failure: String?
    private let session = AVAudioSession.sharedInstance()
    private var recorder: AVAudioRecorder?
    private var samples = [Double]()
    private var started = Date()
    private var timer: Timer?

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted),
            name: AVAudioSession.interruptionNotification, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(routeChanged),
            name: AVAudioSession.routeChangeNotification, object: session)
    }

    @objc nonisolated private func interrupted(_ note: Notification) {
        guard note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
        Task { @MainActor in pause() }
    }

    @objc nonisolated private func routeChanged(_ note: Notification) {
        let disconnected = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
        Task { @MainActor in
            if disconnected || recorder?.isRecording == false { pause() }
        }
    }

    func start(player: PhoneAudioPlayer) async {
        guard state == .idle else { return }
        state = .preparing
        denied = false
        failure = nil
        do {
            try player.stop()
            guard await AVAudioApplication.requestRecordPermission() else {
                state = .idle
                denied = true
                failure = "请在系统设置中允许使用麦克风"
                return
            }
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true)
            let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".m4a")
            let audio = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000
            ])
            audio.delegate = self
            audio.isMeteringEnabled = true
            started = Date()
            guard audio.record() else { throw CocoaError(.fileWriteUnknown) }
            recorder = audio
            elapsed = 0
            samples = []
            window = []
            startMetering()
        } catch {
            failure = "录音启动失败：\(error.localizedDescription)"
            state = .idle
            deactivate()
        }
    }

    private func startMetering() {
        state = .recording
        timer = Timer.scheduledTimer(withTimeInterval: 0.065, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        guard state == .recording, let recorder else { return }
        guard recorder.isRecording else { pause(); return }
        elapsed = max(elapsed, recorder.currentTime)
        recorder.updateMeters()
        let level = max(0, (Double(recorder.averagePower(forChannel: 0)) + 50) / 50)
        samples.append(level)
        window = Array(samples.suffix(47))
    }

    func pause() {
        guard state == .recording, let recorder else { return }
        elapsed = max(elapsed, recorder.currentTime)
        recorder.pause()
        timer?.invalidate()
        state = .paused
    }

    func resume() {
        guard state == .paused, let recorder else { return }
        do {
            try session.setActive(true)
            guard recorder.record() else { throw CocoaError(.fileWriteUnknown) }
            failure = nil
            startMetering()
        } catch { failure = "无法继续录音：\(error.localizedDescription)" }
    }

    func finish(using phone: PhoneConnectivityManager, tags: [String]) async {
        guard let recorder, state == .recording || state == .paused || state == .saveFailed else { return }
        if state == .recording { tick() }
        guard elapsed > 0 else { failure = "尚未录到声音，请继续录音"; return }
        if state != .saveFailed {
            state = .saving
            timer?.invalidate()
            recorder.stop()
            deactivate()
        }
        state = .saving
        do {
            try await phone.sendVoice(audioURL: recorder.url, recordedAt: started, duration: elapsed,
                                      selectedTag: tags.first, waveform: samples.waveformSummary,
                                      additionalTags: Array(tags.dropFirst()))
            discardFile()
        } catch {
            state = .saveFailed
            failure = "保存失败，原声仍在，完成键可重试：\(error.localizedDescription)"
        }
    }

    func cancel() {
        timer?.invalidate()
        recorder?.stop()
        deactivate()
        discardFile()
    }

    private func discardFile() {
        guard let recorder else { return }
        self.recorder = nil
        state = .idle
        failure = nil
        do { try FileManager.default.removeItem(at: recorder.url) }
        catch { failure = "清理临时录音失败：\(error.localizedDescription)" }
    }

    private func deactivate() {
        do { try session.setActive(false, options: .notifyOthersOnDeactivation) }
        catch { failure = error.localizedDescription }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        let message = error?.localizedDescription ?? "录音编码失败"
        Task { @MainActor in
            pause()
            failure = message
        }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        guard !flag else { return }
        Task { @MainActor in
            pause()
            failure = "录音异常结束，请检查并保存已有内容"
        }
    }
}
