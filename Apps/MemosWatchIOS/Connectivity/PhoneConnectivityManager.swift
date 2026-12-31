import MemosWatchCore
import Network
import SwiftUI
import WatchConnectivity

@MainActor
final class PhoneConnectivityManager: NSObject, ObservableObject, WCSessionDelegate {
    struct TransientToast: Equatable {
        let id = UUID()
        let message: String
    }

    @Published private(set) var config = AppConfig()
    @Published private(set) var items: [RecordingItem] = []
    @Published private(set) var paired = false
    @Published private(set) var installed = false
    @Published private(set) var reachable = false
    @Published var notice: String?
    @Published var toast: TransientToast?
    @Published var failure: String?
    @Published private(set) var profile: InstanceProfile?
    @Published private(set) var receiving = Set<UUID>()
    @Published private(set) var busyTranscriptionIDs = Set<UUID>()
    @Published private(set) var online = false
    @Published private(set) var connected = true
    let store = OutboxStore()
    private var active = Set<UUID>()
    private var refreshingTranscriptions = false
    private let monitor = NWPathMonitor()
    private let session = WCSession.isSupported() ? WCSession.default : nil
    private var pendingReceipts: [String: [String: String]] = {
        guard let data = UserDefaults.standard.data(forKey: "pendingReceiptsV2"),
              let decoded = try? JSONDecoder().decode([String: [String: String]].self, from: data) else {
            return [:]
        }
        return decoded
    }() {
        didSet {
            if let data = try? JSONEncoder().encode(pendingReceipts) {
                UserDefaults.standard.set(data, forKey: "pendingReceiptsV2")
            }
        }
    }

    override init() {
        super.init()
        do { config = try AppConfig.load() } catch { failure = error.localizedDescription }
        if let data = UserDefaults.standard.data(forKey: "profile:" + config.serverURL) {
            do { profile = try JSONDecoder().decode(InstanceProfile.self, from: data) }
            catch { failure = error.localizedDescription }
        }
        session?.delegate = self
        session?.activate()
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                self.connected = available
                self.online = false
                if available {
                    async let sync: Void = self.retry()
                    await self.checkConnection()
                    await sync
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "MemosWatch.network"))
        Task { await importFiles() }
    }

    private func checkConnection() async {
        let server = config.serverURL
        do {
            let checked = try await client().profile()
            guard server == config.serverURL, connected else { return }
            profile = checked
            online = true
        } catch {
            guard server == config.serverURL else { return }
            online = false
            notice = error.localizedDescription
        }
    }

    func save(_ settings: AppConfig, token: String, checked: InstanceProfile) throws {
        let data = try JSONEncoder().encode(checked)
        try KeychainStore(server: settings.serverURL).saveToken(token)
        try settings.save()
        config = settings
        UserDefaults.standard.set(data, forKey: "profile:" + settings.serverURL)
        profile = checked
        online = true
        notice = "已保存到手机"
        do { try sendConfig() }
        catch { failure = "手机已保存，手表配置同步失败：" + error.localizedDescription }
        Task { await retry() }
    }

    func savePreferences(_ settings: AppConfig) throws {
        var next = settings
        next.serverURL = config.serverURL
        try next.save()
        config = next
        try sendConfig()
    }

    func sendText(content: String, selectedTag: String?) async throws {
        let item = RecordingItem(textContent: content, selectedTag: selectedTag, targetServerURL: config.serverURL)
        try await store.insertText(item)
        items = try await store.list()
        Task { await retry(item.id) }
    }

    func sendVoice(audioURL: URL, recordedAt: Date, duration: TimeInterval, selectedTag: String?,
                   waveform: [Double], additionalTags: [String] = []) async throws {
        var item = RecordingItem(recordedAt: recordedAt, duration: duration, selectedTag: selectedTag,
                                 createdOnDevice: "iPhone", targetServerURL: config.serverURL)
        item.waveformSamples = waveform
        item.tags = AppConfig.tags([item.selectedTag ?? config.defaultTag] + additionalTags)
        let audio = try Data(contentsOf: audioURL, options: .mappedIfSafe)
        guard !audio.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        try await store.insert(item, audio: audio)
        items = try await store.list()
        Task { await retry(item.id) }
    }

    func client() throws -> MemosAPIClient {
        try MemosAPIClient(serverURL: config.serverURL, tokens: KeychainStore(server: config.serverURL))
    }

    func sendConfig() throws {
        guard let session, session.activationState == .activated, session.isWatchAppInstalled else {
            notice = "已保存到手机，待手表应用安装并连接后同步"
            return
        }
        let token = try KeychainStore(server: config.serverURL).loadToken()
        try session.updateApplicationContext(["config": try JSONEncoder().encode(config)])
        session.transferUserInfo(["server": config.serverURL, "token": token ?? ""])
        notice = "配置已加入传输队列"
    }

    private func updateWatchState() {
        guard let session, session.activationState == .activated else {
            paired = false
            installed = false
            reachable = false
            return
        }
        paired = session.isPaired
        installed = session.isWatchAppInstalled
        reachable = session.isReachable
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        Task { @MainActor in
            updateWatchState()
            if let error { failure = error.localizedDescription; return }
            do {
                if installed { try sendConfig() }
                flushPendingReceipts()
            } catch { failure = error.localizedDescription }
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        Task { @MainActor in updateWatchState() }
    }

    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in
            updateWatchState()
            do { if installed { try sendConfig() } } catch { failure = error.localizedDescription }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in updateWatchState() }
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        // 回调结束后系统会移除源文件。先在本机持久化，再异步导入队列。
        let transfer = UUID()
        let start = Task { @MainActor in receiving.insert(transfer) }
        do {
            guard let info = file.metadata, let metadata = (info["item"] ?? info["synced"]) as? Data else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try store.stageRelay(file: file.fileURL, metadata: metadata)
            Task {
                _ = await start.value
                await importFiles(transfer)
            }
        } catch {
            Task { @MainActor in
                _ = await start.value
                receiving.remove(transfer)
                failure = error.localizedDescription
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo info: [String: Any]) {
        guard let data = info["synced"] as? Data else { return }
        Task { @MainActor in
            do {
                try await store.importSynced(JSONDecoder().decode(RecordingItem.self, from: data))
                items = try await store.list()
            } catch { failure = error.localizedDescription }
        }
    }

    private func importFiles(_ transfer: UUID? = nil) async {
        var background: UIBackgroundTaskIdentifier = .invalid
        background = UIApplication.shared.beginBackgroundTask(withName: "接力录音") {
            let taskToEnd = background
            background = .invalid
            if taskToEnd != .invalid {
                UIApplication.shared.endBackgroundTask(taskToEnd)
            }
        }
        defer {
            if background != .invalid {
                UIApplication.shared.endBackgroundTask(background)
                background = .invalid
            }
        }
        do {
            let imported = try await store.importRelays()
            if let transfer { receiving.remove(transfer) }
            confirmImports(imported)
            await retry()
        } catch {
            if let transfer { receiving.remove(transfer) }
            failure = error.localizedDescription
        }
    }

    nonisolated func session(_ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer,
                             error: Error?) {
        guard let error else { return }
        let rawPayload = userInfoTransfer.userInfo.compactMapValues { $0 as? String }
        Task { @MainActor in
            if let id = rawPayload["recordingId"] {
                pendingReceipts[id] = rawPayload
            }
            failure = "手表传输失败：\(error.localizedDescription)"
        }
    }

    private func sendReceipt(_ payload: [String: String]) {
        guard let id = payload["recordingId"] else { return }
        guard let session, session.activationState == .activated else {
            pendingReceipts[id] = payload
            return
        }
        pendingReceipts.removeValue(forKey: id)
        session.transferUserInfo(payload)
    }

    private func flushPendingReceipts() {
        let queued = Array(pendingReceipts.values)
        for payload in queued { sendReceipt(payload) }
    }

    private func confirmImports(_ imported: [RecordingItem]) {
        for item in imported {
            if item.status.completed {
                acknowledge(item)
            } else if session?.activationState == .activated {
                session?.transferUserInfo(["receivedId": item.id.uuidString])
            }
        }
    }

    private func acknowledge(_ item: RecordingItem) {
        guard item.createdOnDevice == "Apple Watch", let name = item.memoName else { return }
        var info = ["recordingId": item.id.uuidString, "status": item.status.rawValue, "memoName": name]
        if let transcript = item.transcript { info["transcript"] = transcript }
        if let message = item.errorMessage { info["errorMessage"] = message }
        sendReceipt(info)
    }

    func retry(_ id: UUID? = nil, failuresOnly: Bool = false) async {
        do {
            let imported = try await store.importRelays()
            confirmImports(imported)
            items = try await store.list()
            flushPendingReceipts()
            guard connected else { return }
            for item in items where item.status.retryable && (id == nil || item.id == id) {
                if id == nil && !item.canRetryAutomatically { continue }
                if failuresOnly && item.status != .failed { continue }
                let engine = try SyncEngine(store: store, config: config, client: client())
                guard connected, active.insert(item.id).inserted else { continue }
                defer { active.remove(item.id) }
                if let index = items.firstIndex(where: { $0.id == item.id }) { items[index].status = .uploading }
                if let result = try await engine.sync(item.id) {
                    if result.status.completed { acknowledge(result) }
                    if result.targetServerURL == config.serverURL {
                        online = connected && result.status.completed
                    }
                }
                items = try await store.list()
            }
        } catch { failure = error.localizedDescription }
    }

    var pendingTranscriptionIDs: [UUID] {
        items.filter { $0.transcriptionStatus == "PENDING" }.map(\.id)
    }

    func showToast(_ message: String) {
        toast = TransientToast(message: message)
    }

    func refreshTranscription(_ id: UUID) async {
        guard connected else { showToast("当前离线，无法刷新状态"); return }
        guard busyTranscriptionIDs.insert(id).inserted else { return }
        defer { busyTranscriptionIDs.remove(id) }
        do {
            let engine = try SyncEngine(store: store, config: config, client: client())
            let result = try await engine.refreshRemoteTranscription(for: id, force: true)
            items = try await store.list()
            // 自动轮询并发写回时 CAS 会返回 nil，此时按最新本地状态反馈即可。
            let resolved = result ?? items.first {
                $0.id == id && $0.kind == .voice && $0.status.completed && $0.memoName != nil &&
                    ($0.targetServerURL?.isEmpty != false || $0.targetServerURL == config.serverURL)
            }
            guard let resolved else { showToast("无法刷新，请检查记录和目标服务器"); return }
            let message = switch resolved.transcriptionStatus {
            case "COMPLETED": "已更新识别结果"
            case "PENDING": "仍在识别中，请稍候"
            case "FAILED": "识别失败，可重新识别"
            default: "已刷新状态"
            }
            showToast(message)
        } catch { failure = "刷新状态失败：" + error.localizedDescription }
    }

    func retranscribe(_ id: UUID) async {
        guard connected else { showToast("当前离线，无法重新识别"); return }
        guard busyTranscriptionIDs.insert(id).inserted else { return }
        defer { busyTranscriptionIDs.remove(id) }
        do {
            let engine = try SyncEngine(store: store, config: config, client: client())
            let result = try await engine.retranscribeRemote(for: id)
            items = try await store.list()
            guard let result else { showToast("无法重新识别，请检查记录和目标服务器"); return }
            showToast(result.transcriptionStatus == "FAILED" ? "重新识别失败" : "已提交重新识别")
        } catch { failure = "重新识别失败：" + error.localizedDescription }
    }

    func pollTranscriptions() async {
        guard !pendingTranscriptionIDs.isEmpty else { return }
        do {
            for delay in [8, 12] {
                try await Task.sleep(for: .seconds(delay))
                await refreshTranscriptions(automatic: true)
            }
        } catch is CancellationError {
            return
        } catch {
            notice = error.localizedDescription
        }
    }

    func refreshTranscriptions(automatic: Bool = false) async {
        guard connected, !refreshingTranscriptions else { return }
        refreshingTranscriptions = true
        defer { refreshingTranscriptions = false }
        do {
            let engine = try SyncEngine(store: store, config: config, client: client())
            _ = try await engine.refreshPendingTranscriptions()
        } catch {
            if !Task.isCancelled {
                let message = "刷新识别结果失败：" + error.localizedDescription
                if automatic { notice = message } else { failure = message }
            }
        }
        do { items = try await store.list() }
        catch { failure = error.localizedDescription }
    }

    func remove(_ id: UUID? = nil, syncedIDs: Set<UUID> = []) async {
        do {
            if let id {
                if let item = try await store.item(id), item.status.retryable {
                    guard let deleted = try await store.delete(id), deleted.status.retryable else { return }
                    if deleted.createdOnDevice == "Apple Watch" {
                        sendReceipt(["recordingId": id.uuidString, "status": SyncStatus.failed.rawValue,
                                     "errorMessage": "手机已删除接力任务，可重新上传"])
                    }
                } else {
                    try await store.delete(id)
                }
            } else {
                try await store.clearSynced(ids: syncedIDs)
            }
            items = try await store.list()
        } catch { failure = error.localizedDescription }
    }
}
