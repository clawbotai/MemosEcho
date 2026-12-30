import MemosWatchCore
import Network
import SwiftUI
import WatchConnectivity
import WatchKit

@MainActor
final class WatchConnectivityManager: NSObject, ObservableObject, WCSessionDelegate {
    @Published private(set) var config = AppConfig()
    @Published private(set) var items: [RecordingItem] = []
    @Published var failure: String?
    let store = OutboxStore()
    private let session = WCSession.default
    private let monitor = NWPathMonitor()
    private var active = Set<UUID>()

    override init() {
        super.init()
        do { config = try AppConfig.load() } catch { failure = error.localizedDescription }
        session.delegate = self
        session.activate()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                guard let self else { return }
                await self.refresh()
                for item in self.items where item.status == .failed && item.canRetryAutomatically { await self.sync(item.id) }
            }
        }
        monitor.start(queue: DispatchQueue(label: "MemosWatch.network"))
        Task {
            await refresh()
            for item in items where item.status == .pending { await sync(item.id) }
        }
    }

    func refresh() async {
        do { items = try await store.list() } catch { failure = error.localizedDescription }
    }

    func remove(_ item: RecordingItem) async {
        do {
            try await store.delete(item.id)
            await refresh()
        } catch { failure = error.localizedDescription }
    }

    func retryPendingAndFailed() async {
        await refresh()
        for item in items where item.canRetryAutomatically {
            await sync(item.id)
        }
    }

    func forceRetry(_ id: UUID) async {
        guard !active.contains(id) else { return }
        do {
            if var item = try await store.item(id), item.status == .relayedToPhone || item.status == .draft {
                item.status = .pending
                item.errorMessage = nil
                try await store.update(item)
                await refresh()
            }
        } catch { failure = error.localizedDescription }
        await sync(id)
    }

    func sync(_ id: UUID) async {
        guard active.insert(id).inserted else { return }
        defer { active.remove(id) }
        do {
            let client = try MemosAPIClient(serverURL: config.serverURL, tokens: KeychainStore(server: config.serverURL))
            let engine = SyncEngine(store: store, config: config, client: client)
            if let index = items.firstIndex(where: { $0.id == id }) { items[index].status = .uploading }
            if let result = try await engine.sync(id), result.status.completed {
                // 服务端已确认。手机只收副本，不再执行建卡。
                if session.activationState == .activated {
                    let metadata = try JSONEncoder().encode(result)
                    if FileManager.default.fileExists(atPath: store.audioURL(result).path) {
                        session.transferFile(store.audioURL(result), metadata: ["synced": metadata])
                    } else {
                        session.transferUserInfo(["synced": metadata])
                    }
                }
            } else if var result = try await store.item(id), result.status == .failed, result.canRetryAutomatically {
                if session.activationState == .activated {
                    result.status = .relayedToPhone
                    result.receivedByPhone = nil
                    result.errorMessage = nil
                    let metadata = try JSONEncoder().encode(result)
                    try await store.update(result)
                    session.transferFile(store.audioURL(result), metadata: ["item": metadata])
                } else {
                    WKInterfaceDevice.current().play(.failure)
                }
            }
        } catch {
            failure = error.localizedDescription
            WKInterfaceDevice.current().play(.failure)
        }
        await refresh()
    }

    private func apply(_ data: Data) {
        do {
            let received = try JSONDecoder().decode(AppConfig.self, from: data)
            try received.save()
            config = received
        } catch { failure = error.localizedDescription }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        let data = session.receivedApplicationContext["config"] as? Data
        Task { @MainActor in
            if let error { failure = error.localizedDescription; return }
            if let data { apply(data) }
            await retryPendingAndFailed()
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        guard let data = context["config"] as? Data else { return }
        Task { @MainActor in
            apply(data)
            await retryPendingAndFailed()
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo info: [String: Any]) {
        if let token = info["token"] as? String, let server = info["server"] as? String {
            do {
                let keys = KeychainStore(server: server)
                if token.isEmpty { try keys.deleteToken() } else { try keys.saveToken(token) }
                if !token.isEmpty {
                    Task { @MainActor in await retryPendingAndFailed() }
                }
            } catch { Task { @MainActor in failure = error.localizedDescription } }
            return
        }
        if let raw = info["receivedId"] as? String, let id = UUID(uuidString: raw) {
            Task { @MainActor in
                do {
                    try await store.markReceivedByPhone(id)
                    await refresh()
                } catch { failure = error.localizedDescription }
            }
            return
        }
        guard let raw = info["recordingId"] as? String, let id = UUID(uuidString: raw),
              let value = info["status"] as? String, let status = SyncStatus(rawValue: value) else { return }
        let name = info["memoName"] as? String
        guard status == .failed || (status.completed && name?.hasPrefix("memos/") == true) else { return }
        let transcript = info["transcript"] as? String
        let message = info["errorMessage"] as? String
        Task { @MainActor in
            do {
                guard var item = try await store.item(id), item.status == .relayedToPhone else { return }
                item.status = status
                item.memoName = name
                item.transcript = transcript
                item.errorMessage = message
                try await store.update(item)
                if status.completed && config.autoDeleteSyncedAudio { try await store.deleteAudio(item) }
                await refresh()
            } catch { failure = error.localizedDescription }
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        guard let error, let metadata = fileTransfer.file.metadata,
              let data = (metadata["item"] ?? metadata["synced"]) as? Data else { return }
        Task { @MainActor in
            do {
                let transferred = try JSONDecoder().decode(RecordingItem.self, from: data)
                if transferred.status.completed {
                    failure = "已同步到服务，手机副本传输失败：" + error.localizedDescription
                    return
                }
                let id = transferred.id
                guard var item = try await store.item(id), item.status == .relayedToPhone else { return }
                item.status = .failed
                item.errorMessage = "接力失败：\(error.localizedDescription)"
                try await store.update(item)
                await refresh()
                WKInterfaceDevice.current().play(.failure)
            } catch { failure = error.localizedDescription }
        }
    }
}
