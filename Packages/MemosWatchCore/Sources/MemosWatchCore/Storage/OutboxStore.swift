import Foundation

public actor OutboxStore {
    public nonisolated let directory: URL
    private var cache: [RecordingItem]?
    private var index: URL { directory.appendingPathComponent("outbox.json") }

    public init(directory: URL = URL.applicationSupportDirectory.appending(path: "Outbox")) {
        self.directory = directory
    }

    public func list() throws -> [RecordingItem] {
        if let cache { return cache }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var items: [RecordingItem] = []
        if FileManager.default.fileExists(atPath: index.path) {
            items = try JSONDecoder().decode([RecordingItem].self, from: Data(contentsOf: index))
            // 进程退出后旧的上传任务已不存在，允许再次认领。
            for i in items.indices where items[i].status == .uploading {
                items[i].status = .pending
            }
        }
        cache = items
        return items
    }

    private func commit(_ items: [RecordingItem]) throws {
        let sorted = items.sorted { $0.recordedAt > $1.recordedAt }
        try JSONEncoder().encode(sorted).write(to: index, options: .atomic)
        cache = sorted
    }

    public func pendingCount() throws -> Int {
        try list().filter { !$0.status.completed }.count
    }

    public func item(_ id: UUID) throws -> RecordingItem? {
        try list().first { $0.id == id }
    }

    public nonisolated func audioURL(_ item: RecordingItem) -> URL {
        directory.appendingPathComponent(item.id.uuidString + ".m4a")
    }

    public func audio(_ item: RecordingItem) throws -> Data {
        try Data(contentsOf: audioURL(item), options: .mappedIfSafe)
    }

    @discardableResult
    public func insert(_ item: RecordingItem, audio: Data) throws -> RecordingItem {
        let items = try list()
        if let existing = items.first(where: { $0.id == item.id }) { return existing }
        try audio.write(to: audioURL(item), options: .atomic)
        try commit(items + [item])
        return item
    }

    @discardableResult
    public func insertText(_ item: RecordingItem) throws -> RecordingItem {
        let items = try list()
        if let existing = items.first(where: { $0.id == item.id }) { return existing }
        try commit(items + [item])
        return item
    }

    // 表端直传成功且已按偏好清理音频时，只同步已确认的记录。
    public func importSynced(_ item: RecordingItem) throws {
        guard item.status.completed, item.memoName?.hasPrefix("memos/") == true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if let existing = try self.item(item.id) {
            if existing.status.retryable { try update(item) }
        } else {
            try commit(list() + [item])
        }
    }

    // WCSession 回调返回后源文件即失效。元数据写成后，该目录才可被导入。
    public nonisolated func stageRelay(file: URL, metadata: Data) throws {
        let folder = directory.appending(path: "Relay").appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: file, to: folder.appending(path: "audio.m4a"))
        try metadata.write(to: folder.appending(path: "item.json"), options: .atomic)
    }

    public func importRelays() throws -> [RecordingItem] {
        let inbox = directory.appending(path: "Relay")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        var imported: [RecordingItem] = []
        for folder in try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil) {
            let info = folder.appending(path: "item.json")
            guard FileManager.default.fileExists(atPath: info.path) else { continue }
            do {
                var item = try JSONDecoder().decode(RecordingItem.self, from: Data(contentsOf: info))
                if item.status.completed {
                    guard item.memoName?.hasPrefix("memos/") == true else { throw CocoaError(.fileReadCorruptFile) }
                } else {
                    item.status = .pending
                    item.errorMessage = nil
                }
                let audio = try Data(contentsOf: folder.appending(path: "audio.m4a"), options: .mappedIfSafe)
                if item.status.completed, let existing = try self.item(item.id), existing.status.retryable {
                    try update(item)
                    imported.append(item)
                } else {
                    imported.append(try insert(item, audio: audio))
                }
                try? FileManager.default.removeItem(at: folder)
            } catch {
                // 单条接力数据损坏或暂不可读时跳过，不阻塞其余录音导入。
                continue
            }
        }
        return imported
    }

    public func update(_ item: RecordingItem) throws {
        var items = try list()
        guard let i = items.firstIndex(where: { $0.id == item.id }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        items[i] = item
        try commit(items)
    }

    public func markReceivedByPhone(_ id: UUID) throws {
        guard var item = try item(id), item.status == .relayedToPhone else { return }
        item.receivedByPhone = true
        try update(item)
    }

    public func claim(_ id: UUID) throws -> RecordingItem? {
        guard var item = try item(id), item.status.retryable else { return nil }
        if item.status == .failed { item.retryCount += 1 }
        item.status = .uploading
        item.errorMessage = nil
        try update(item)
        return item
    }

    public func deleteAudio(_ item: RecordingItem) throws {
        guard item.kind == .voice else { return }
        let url = audioURL(item)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    @discardableResult
    public func delete(_ id: UUID) throws -> RecordingItem? {
        guard let item = try item(id), item.status != .uploading else { return nil }
        try deleteAudio(item)
        try commit(list().filter { $0.id != id })
        return item
    }

    public func clearSynced(ids: Set<UUID>? = nil) throws {
        let items = try list()
        let selected = items.filter { $0.status.completed && (ids?.contains($0.id) ?? true) }
        let removed = Set(selected.map(\.id))
        for item in selected { try deleteAudio(item) }
        try commit(items.filter { !removed.contains($0.id) })
    }
}
