import AVFoundation
import MemosWatchCore
import SwiftUI
import WatchKit

@MainActor
final class WatchAudioRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate {
    enum State { case idle, starting, recording, paused, saving, saveFailed, confirming }
    @Published private(set) var state = State.idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var level = 0.0
    private var samples: [Double] = []
    var recentLevels: [Double] { Array(samples.suffix(4).reversed()) }
    @Published var failure: String?
    @Published var tag = ""
    private var recorder: AVAudioRecorder?
    private var item: RecordingItem?
    private var timer: Timer?
    private let session = AVAudioSession.sharedInstance()
    private let device = WKInterfaceDevice.current()
    private var isActive = false

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(onInterruption(_:)),
                           name: AVAudioSession.interruptionNotification, object: session)
        center.addObserver(self, selector: #selector(onRouteChange(_:)),
                           name: AVAudioSession.routeChangeNotification, object: session)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc nonisolated private func onInterruption(_ note: Notification) {
        let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
        Task { @MainActor in
            self.handleInterruption(typeValue: typeValue, optionsValue: optionsValue)
        }
    }

    @objc nonisolated private func onRouteChange(_ note: Notification) {
        Task { @MainActor in self.handleRouteChange() }
    }

    private func handleInterruption(typeValue: UInt?, optionsValue: UInt?) {
        guard let typeValue, let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        switch type {
        case .began:
            guard state == .recording, let recorder else { return }
            elapsed = max(elapsed, recorder.currentTime)
            recorder.pause()
            state = .paused
            updateTimer()
            device.play(.notification)
        case .ended:
            guard state == .paused, let optionsValue,
                  AVAudioSession.InterruptionOptions(rawValue: optionsValue).contains(.shouldResume),
                  let recorder else { return }
            do {
                try session.setActive(true)
                if recorder.record() {
                    state = .recording
                    updateTimer()
                    device.play(.start)
                }
            } catch {
                fail("中断后无法恢复录音，请点击结束保存已有内容")
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange() {
        guard state == .recording, let recorder, !recorder.isRecording else { return }
        state = .paused
        updateTimer()
        fail("音频输入中断，已暂停并保留已录内容")
    }

    func sceneChanged(_ phase: ScenePhase) {
        isActive = phase == .active
        updateTimer()
    }

    private func updateTimer() {
        timer?.invalidate()
        timer = nil
        guard isActive, state == .recording else { return }
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        guard let recorder, state == .recording else { return }
        if !recorder.isRecording {
            state = .paused
            updateTimer()
            fail("录音被系统中断，已保留已录内容")
            return
        }
        elapsed = max(elapsed, recorder.currentTime)
        recorder.updateMeters()
        level = max(0, (Double(recorder.averagePower(forChannel: 0)) + 50) / 50)
        samples.append(level)
    }

    func start() async {
        guard state == .idle, isActive else { return }
        state = .starting
        guard await AVAudioApplication.requestRecordPermission() else {
            state = .idle
            fail("请在设置中允许使用麦克风")
            return
        }
        guard isActive else { state = .idle; return }
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.duckOthers])
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try session.setActive(true)
            let id = UUID()
            let url = URL.temporaryDirectory.appending(path: id.uuidString + ".m4a")
            let audio = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000
            ])
            audio.delegate = self
            audio.isMeteringEnabled = true
            let recordedAt = Date()
            device.play(.start)
            guard audio.record() else {
                state = .idle
                deactivate()
                fail("无法启动录音")
                return
            }
            elapsed = 0
            samples = []
            level = 0
            item = RecordingItem(id: id, recordedAt: recordedAt, duration: 0)
            recorder = audio
            state = .recording
            updateTimer()
        } catch {
            state = .idle
            deactivate()
            fail(error.localizedDescription)
        }
    }

    func togglePause() {
        guard let recorder else { return }
        if state == .recording {
            elapsed = max(elapsed, recorder.currentTime)
            recorder.pause()
            state = .paused
            device.play(.click)
        } else {
            try? session.setActive(true)
            if recorder.record() {
                state = .recording
                device.play(.start)
            } else {
                fail("无法继续录音")
            }
        }
        updateTimer()
    }

    func stop(using watch: WatchConnectivityManager) async {
        guard let recorder, var item, state == .recording || state == .paused else { return }
        if state == .recording && recorder.isRecording {
            elapsed = max(elapsed, recorder.currentTime)
        }
        state = .saving
        updateTimer()
        recorder.stop()
        deactivate()
        tag = watch.config.defaultTag
        item.status = .draft
        item.waveformSamples = samples.waveformSummary
        item.duration = elapsed
        item.selectedTag = tag
        item.targetServerURL = watch.config.serverURL
        self.item = item
        await persist(using: watch)
    }

    func persist(using watch: WatchConnectivityManager) async {
        guard let item, let recorder else { return }
        state = .saving
        do {
            let audio = try Data(contentsOf: recorder.url, options: .mappedIfSafe)
            try await watch.store.insert(item, audio: audio)
        } catch {
            state = .saveFailed
            fail("本地保存：\(error.localizedDescription)")
            return
        }
        self.recorder = nil
        state = .confirming
        device.play(.success)
        do { try FileManager.default.removeItem(at: recorder.url) }
        catch { fail("清理临时录音失败：\(error.localizedDescription)") }
        await watch.refresh()
    }

    func confirm(using watch: WatchConnectivityManager) async {
        guard var item, state == .confirming else { return }
        state = .saving
        item.selectedTag = tag
        item.status = .pending
        do {
            try await watch.store.update(item)
            self.item = nil
            state = .idle
            await watch.refresh()
            await watch.sync(item.id)
        } catch {
            state = .confirming
            fail(error.localizedDescription)
        }
    }

    func cancel() {
        guard let recorder else { return }
        recorder.stop()
        state = .idle
        updateTimer()
        deactivate()
        do { try FileManager.default.removeItem(at: recorder.url) } catch { fail(error.localizedDescription) }
        self.recorder = nil
        item = nil
        device.play(.click)
    }

    private func deactivate() {
        do { try session.setActive(false, options: .notifyOthersOnDeactivation) }
        catch { fail(error.localizedDescription) }
    }

    private func fail(_ message: String) {
        failure = message
        device.play(.failure)
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor in
            if state == .recording {
                state = .paused
                updateTimer()
            }
            fail(error?.localizedDescription ?? "录音编码失败")
        }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in
            if state == .recording {
                state = .paused
                updateTimer()
                if !flag { fail("录音异常结束，请点击结束保存已有内容") }
            }
        }
    }
}
