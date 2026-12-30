import Foundation

public actor SyncEngine {
    private let store: OutboxStore
    private let config: AppConfig
    private let client: MemosAPIClient

    public init(store: OutboxStore, config: AppConfig, client: MemosAPIClient) {
        self.store = store
        self.config = config
        self.client = client
    }

    public static let maxTranscriptionAudioBytes = 25 * 1024 * 1024

    @discardableResult
    public func sync(_ id: UUID) async throws -> RecordingItem? {
        guard var item = try await store.claim(id) else { return nil }
        var creatingMemo = false
        item.needsReview = nil
        do {
            if let bound = item.targetServerURL, !bound.isEmpty, bound != config.serverURL {
                item.status = .failed
                item.errorMessage = "当前服务器与闪记目标（\(bound)）不一致，已阻止自动上传"
                try await store.update(item)
                return item
            }
            var attachment: String?
            var tags = item.tags ?? []
            if let tag = item.selectedTag { tags.append(tag) }
            if item.kind == .voice {
                if tags.isEmpty { tags = [config.defaultTag] }
                let audio = try await store.audio(item)
                let format = DateFormatter()
                format.locale = Locale(identifier: "en_US_POSIX")
                format.timeZone = .gmt
                let source = item.createdOnDevice == "iPhone" ? "iphone" : "watch"
                format.dateFormat = "'\(source)_'yyyyMMdd_HHmmss'.m4a'"
                let filename = format.string(from: item.recordedAt)
                attachment = try await client.upload(audio, filename: filename)
                if config.enableAITranscription {
                    if audio.count > Self.maxTranscriptionAudioBytes {
                        item.errorMessage = "音频超过 25 MiB 转写上限，已保留原声"
                    } else {
                        do {
                            let text = try await client.transcribe(audio, filename: filename)
                            if text.isEmpty {
                                item.errorMessage = "转写结果为空，已保留音频"
                            } else {
                                item.transcript = text
                            }
                        } catch {
                            item.errorMessage = "转写失败，已保留音频：\(error.localizedDescription)"
                        }
                    }
                }
            }
            let body = item.textContent ?? item.transcript
            if config.enableAISuggestTags, let text = body {
                do {
                    tags += try await client.suggestTags(content: text, candidateTags: config.quickTags)
                } catch {
                    item.errorMessage = "标签建议失败，已使用所选标签：\(error.localizedDescription)"
                }
            }
            tags = AppConfig.tags(tags)
            let inline = item.kind == .text ? RecordingItem.inlineTags(in: body ?? "") : []
            let header = tags.filter { !inline.contains($0) }.map { "#" + $0 }.joined(separator: " ")
            let content = [header, body].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            creatingMemo = true
            item.memoName = try await client.createMemo(content: content, recordedAt: item.recordedAt,
                                                        attachment: attachment)
            item.tags = tags
            item.status = item.kind == .voice && item.transcript == nil ? .syncedAudioOnly : .synced
        } catch {
            item.status = .failed
            item.errorMessage = error.localizedDescription
            if creatingMemo, let network = error as? URLError,
               network.code == .timedOut || network.code == .networkConnectionLost {
                item.needsReview = true
                item.errorMessage = "未收到建卡确认，请先核对服务端再重传：" + network.localizedDescription
            }
            item.transcript = nil
        }
        // 已经建卡后的本地清理失败不能阻断状态持久化与回执发送。
        try await store.update(item)
        if item.status.completed && config.autoDeleteSyncedAudio {
            do { try await store.deleteAudio(item) }
            catch {
                item.errorMessage = [item.errorMessage, "本地音频清理失败：" + error.localizedDescription]
                    .compactMap { $0 }.joined(separator: "；")
            }
        }
        return item
    }

    public func syncAllPending() async throws -> [RecordingItem] {
        var results: [RecordingItem] = []
        for item in try await store.list() where item.canRetryAutomatically {
            if let result = try await sync(item.id) { results.append(result) }
        }
        return results
    }
}
