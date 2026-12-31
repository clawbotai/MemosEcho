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
                item.attachmentName = attachment
                if config.enableAITranscription && !config.preferServerAsyncTranscription {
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
            let serverAsync = item.kind == .voice && config.preferServerAsyncTranscription
            let body = serverAsync ? nil : (item.textContent ?? item.transcript)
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
            if serverAsync {
                item.status = .synced
                item.transcriptionStatus = config.enableAITranscription ? "PENDING" : nil
            } else {
                item.status = item.kind == .voice && item.transcript == nil ? .syncedAudioOnly : .synced
            }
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

    public func refreshRemoteTranscription(for id: UUID, force: Bool = false) async throws -> RecordingItem? {
        guard let item = try await store.item(id) else { return nil }
        return try await refresh(item, force: force)
    }

    public func retranscribeRemote(for id: UUID) async throws -> RecordingItem? {
        guard let original = try await store.item(id), original.kind == .voice, original.status.completed else {
            return nil
        }
        if let bound = original.targetServerURL, !bound.isEmpty, bound != config.serverURL { return nil }

        var attachment = original.attachmentName
        if attachment?.nonBlank == nil, let memo = original.memoName {
            attachment = try await client.fetchMemo(name: memo).attachmentName
        }
        guard let name = attachment else { throw MemosError.invalidResponse }
        let result = try await client.transcribeAttachment(name: name)
        // 请求期间轮询可能已更新旧原文，按最新本地记录合并。
        guard var item = try await store.item(id) else { return nil }
        item.attachmentName = name
        item.transcriptionStatus = result.status ?? "PENDING"
        item.errorMessage = nil
        if result.status == "COMPLETED" {
            item.transcript = result.text?.nonBlank
            item.summary = result.summary?.nonBlank
            item.transcriptionProvider = result.provider?.nonBlank
        } else if result.status == "FAILED" {
            item.errorMessage = result.error?.nonBlank
        }
        try await store.update(item)
        return item
    }

    public func refreshPendingTranscriptions() async throws -> [RecordingItem] {
        var results: [RecordingItem] = []
        var missingMemo = false
        for item in try await store.list() {
            do {
                if let updated = try await refresh(item) { results.append(updated) }
            } catch MemosError.http(404) {
                // 单条闪记已被删除，先保存其余结果，再向调用方报告。
                missingMemo = true
            }
        }
        if missingMemo { throw MemosError.http(404) }
        return results
    }

    private func refresh(_ original: RecordingItem, force: Bool = false) async throws -> RecordingItem? {
        guard original.kind == .voice, original.status.completed,
              let name = original.memoName, !name.isEmpty,
              force || original.transcriptionStatus == "PENDING" || (original.transcript == nil && original.summary == nil)
        else { return nil }
        if let bound = original.targetServerURL, !bound.isEmpty, bound != config.serverURL { return nil }

        let snapshot = try await client.fetchMemo(name: name)
        var item = original
        item.attachmentName = snapshot.attachmentName ?? original.attachmentName
        item.transcriptionStatus = snapshot.transcriptionStatus
        let body = snapshot.content
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .filter { $0.wholeMatch(of: /\s*#[^\s#]+(?:\s+#[^\s#]+)*\s*/) == nil }
            .joined(separator: "\n").nonBlank
        let text = snapshot.transcriptionText?.nonBlank
        // 旧版同步可能直接将逐字稿写入正文，不能再把它当作摘要。
        let summary = snapshot.transcriptionSummary?.nonBlank
            ?? (body == text || body == original.transcript ? nil : body)
        if item.transcriptionStatus == "COMPLETED" {
            item.transcript = text
            item.summary = summary
            item.transcriptionProvider = snapshot.transcriptionProvider?.nonBlank
        } else {
            item.transcript = original.transcript ?? text
            item.summary = original.summary ?? summary
            item.transcriptionProvider = original.transcriptionProvider ?? snapshot.transcriptionProvider?.nonBlank
        }
        if item.transcriptionStatus == "FAILED" {
            item.errorMessage = snapshot.transcriptionError?.nonBlank
        } else if original.transcriptionStatus == "FAILED" || item.transcriptionStatus == "COMPLETED" {
            item.errorMessage = nil
        }
        if item != original {
            guard try await store.item(item.id) == original else { return nil }
            try await store.update(item)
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

private extension String {
    var nonBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
