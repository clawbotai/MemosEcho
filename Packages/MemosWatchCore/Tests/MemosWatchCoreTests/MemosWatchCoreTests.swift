import Foundation
import XCTest
@testable import MemosWatchCore

private final class MockProtocol: URLProtocol, @unchecked Sendable {
    struct Reply {
        let json: String
        let code: Int
        let headers: [String: String]
        init(_ json: String, _ code: Int = 200, _ headers: [String: String] = [:]) {
            self.json = json
            self.code = code
            self.headers = headers
        }
    }

    struct Call {
        let path: String
        let method: String
        let timeout: TimeInterval
        let body: [String: Any]
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var replies: [Reply] = []
    private nonisolated(unsafe) static var requests: [Call] = []
    static func prepare(_ responses: [Reply]) {
        lock.withLock {
            replies = responses
            requests = []
        }
    }
    static var calls: [Call] { lock.withLock { requests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true)
        let url = request.url!
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 8192)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
        }
        let body = data.isEmpty ? [:] : try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        let reply = Self.lock.withLock {
            Self.requests.append(Call(path: url.path, method: request.httpMethod!,
                                      timeout: request.timeoutInterval, body: body))
            if Self.replies.isEmpty {
                XCTFail("意外的请求 \(url.path)")
                return Reply("{}", 500)
            }
            return Self.replies.removeFirst()
        }
        if reply.code <= 0 {
            client?.urlProtocol(self, didFailWithError: URLError(reply.code == 0 ? .timedOut : .notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.code, httpVersion: nil,
                                       headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private actor Delays {
    var values: [TimeInterval] = []
    func add(_ delay: TimeInterval) { values.append(delay) }
}

final class MemosWatchCoreTests: XCTestCase, @unchecked Sendable {
    private typealias Reply = MockProtocol.Reply
    private let upload = Reply(#"{"name":"attachments/a"}"#)
    private let memo = Reply(#"{"name":"memos/b"}"#)
    private let text = Reply(#"{"text":"今天完成了测试"}"#)
    private let bytes = Data([1, 2, 3])
    private let item = RecordingItem(recordedAt: Date(timeIntervalSince1970: 1_700_000_000.125),
                                     duration: 2, selectedTag: " ##工作 ")
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let delays = Delays()

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func api(_ replies: [Reply]) throws -> MemosAPIClient {
        MockProtocol.prepare(replies)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockProtocol.self]
        let tokens = MemoryTokenStore()
        tokens.saveToken(UUID().uuidString)
        return try MemosAPIClient(serverURL: "https://example.invalid", tokens: tokens,
                                  session: URLSession(configuration: config)) { [delays] in
            await delays.add($0)
        }
    }

    private func runSync(_ replies: [Reply], config: AppConfig = AppConfig()) async throws -> RecordingItem {
        let store = OutboxStore(directory: directory)
        try await store.insert(item, audio: bytes)
        let engine = try SyncEngine(store: store, config: config, client: api(replies))
        let result = try await engine.sync(item.id)
        let saved = try await OutboxStore(directory: directory).item(item.id)
        XCTAssertEqual(saved, result)
        return try XCTUnwrap(saved)
    }

    func testConfigAndCredentials() throws {
        var config = AppConfig()
        XCTAssertEqual(config.defaultTag, "通勤复盘")
        XCTAssertEqual(config.quickTags, ["通勤复盘", "灵感", "工作", "待办", "随想"])
        XCTAssertTrue(config.autoRecordFromWidget && config.enableAITranscription)
        XCTAssertFalse(config.autoDeleteSyncedAudio || config.enableAISuggestTags)
        config.defaultTag = " ##灵感 "
        XCTAssertEqual(config.defaultTag, "灵感")
        let tokens = MemoryTokenStore()
        let value = UUID().uuidString
        tokens.saveToken(value)
        XCTAssertEqual(tokens.loadToken(), value)
        tokens.deleteToken()
        XCTAssertNil(tokens.loadToken())
        XCTAssertThrowsError(try MemosAPIClient(serverURL: "http://example.invalid", tokens: tokens))
    }

    func testProfile() async throws {
        let profile = try await api([Reply("""
        {"version":"26.11.3","instanceUrl":"https://example.invalid",
         "admin":{"name":"users/1","username":"moss"},
         "aiFeatures":{"transcription":true,"tagSuggestions":false}}
        """)]).profile()
        XCTAssertEqual(profile.version, "26.11.3")
        XCTAssertEqual(profile.instanceUrl, "https://example.invalid")
        XCTAssertEqual(profile.admin?.name, "users/1")
        XCTAssertEqual(profile.admin?.username, "moss")
        XCTAssertEqual(profile.aiFeatures?.transcription, true)
        XCTAssertEqual(profile.aiFeatures?.tagSuggestions, false)
        XCTAssertEqual(MockProtocol.calls.first?.path, "/api/instance/profile")
        XCTAssertEqual(MockProtocol.calls.first?.method, "GET")
    }

    func testMissingAdmin() async throws {
        do {
            _ = try await api([Reply(#"{"version":"26.11.3"}"#)]).profile()
            XCTFail("未拒绝缺失的身份信息")
        } catch MemosError.unauthorized {}
    }

    func testDirectUploadBelowThreshold() async throws {
        let data = Data(repeating: 7, count: 1_799_999)
        let name = try await api([upload]).upload(data, filename: "a.m4a")
        XCTAssertEqual(name, "attachments/a")
        let call = try XCTUnwrap(MockProtocol.calls.first)
        XCTAssertEqual(call.path, "/api/attachments")
        XCTAssertEqual(call.body["type"] as? String, "audio/mp4")
        XCTAssertTrue(call.body["content"] as? String == data.base64EncodedString())
    }

    func testChunkedUploadAtThresholdAndThreeParts() async throws {
        for size in [1_800_000, 2_000_000, 2_000_001] {
            var pattern = Data(count: size)
            for idx in stride(from: 0, to: size, by: 100_000) {
                pattern[idx] = UInt8((idx / 100_000 + 1) % 251)
            }
            let data = pattern
            let parts = (size + 999_999) / 1_000_000
            let replies = (0..<(parts - 1)).map { i in
                Reply(#"{"uploadId":"u","committedSize":"\#((i + 1) * 1_000_000)","maxChunkSize":1000000}"#)
            }
            let name = try await api(replies + [Reply(#"{"attachment":{"name":"attachments/a"}}"#)])
                .upload(data, filename: "a.m4a")
            XCTAssertEqual(name, "attachments/a")
            let calls = MockProtocol.calls
            XCTAssertEqual(calls.count, parts)
            var joined = Data()
            for (i, call) in calls.enumerated() {
                XCTAssertEqual(call.path, "/api/attachments:upload")
                XCTAssertEqual(call.body["writeOffset"] as? Int, i * 1_000_000)
                XCTAssertEqual(call.body["finishWrite"] as? Bool, i == parts - 1)
                if i == 0 {
                    let spec = try XCTUnwrap(call.body["spec"] as? [String: Any])
                    XCTAssertEqual(spec["totalSize"] as? Int, size)
                    XCTAssertEqual((spec["attachment"] as? [String: String])?["type"], "audio/mp4")
                } else {
                    XCTAssertEqual(call.body["uploadId"] as? String, "u")
                    XCTAssertNil(call.body["spec"])
                }
                let part = try XCTUnwrap(call.body["data"] as? String)
                joined.append(try XCTUnwrap(Data(base64Encoded: part)))
            }
            XCTAssertEqual(joined, data)
        }
    }

    func testCrossServerGuardBlocksUpload() async throws {
        let store = OutboxStore(directory: directory)
        let boundItem = RecordingItem(recordedAt: item.recordedAt, duration: 5,
                                      selectedTag: "通勤复盘", targetServerURL: "https://server-a.invalid")
        try await store.insert(boundItem, audio: bytes)
        var config = AppConfig()
        config.serverURL = "https://server-b.invalid"
        let engine = try SyncEngine(store: store, config: config, client: api([]))
        let result = try await engine.sync(boundItem.id)
        XCTAssertEqual(result?.status, .failed)
        XCTAssertTrue(result?.errorMessage?.contains("server-a.invalid") == true)
        XCTAssertTrue(MockProtocol.calls.isEmpty)
    }

    func testCorruptRelayDoesNotBlockValidRelay() async throws {
        let store = OutboxStore(directory: directory)
        let source = directory.appending(path: "valid.m4a")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.write(to: source)
        try store.stageRelay(file: source, metadata: Data("{bad json".utf8))
        try store.stageRelay(file: source, metadata: JSONEncoder().encode(item))
        let imported = try await store.importRelays()
        XCTAssertEqual(imported.map(\.id), [item.id])
    }

    func testFullSync() async throws {
        var config = AppConfig()
        config.enableAISuggestTags = true
        config.autoDeleteSyncedAudio = true
        let result = try await runSync([upload, text, Reply(##"{"tags":["#工作","灵感","灵感"]}"##), memo],
                                       config: config)
        XCTAssertEqual(result.status, .synced)
        XCTAssertEqual(result.memoName, "memos/b")
        XCTAssertEqual(result.transcript, "今天完成了测试")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: item.audioFileName).path))
        let calls = MockProtocol.calls
        XCTAssertEqual(calls.map(\.path), ["/api/attachments", "/api/ai:transcribe", "/api/ai:suggestTags", "/api/memos"])
        XCTAssertTrue(calls.allSatisfy { $0.method == "POST" })
        guard calls.count == 4 else { return }
        XCTAssertEqual(calls[0].body["type"] as? String, "audio/mp4")
        XCTAssertEqual(calls[0].timeout, 90)
        XCTAssertEqual(calls[1].timeout, 240)
        let audio = try XCTUnwrap(calls[1].body["audio"] as? [String: String])
        XCTAssertEqual(audio["contentType"], "audio/mp4")
        XCTAssertEqual(audio["filename"], "watch_20231114_221320.m4a")
        XCTAssertEqual(audio["content"], bytes.base64EncodedString())
        XCTAssertEqual(calls[2].body["candidateTags"] as? [String], config.quickTags)
        XCTAssertEqual(calls[2].body["content"] as? String, result.transcript)
        let body = calls[3].body
        XCTAssertEqual(body["visibility"] as? String, "PRIVATE")
        XCTAssertEqual(body["content"] as? String, "#工作 #灵感\n\n今天完成了测试")
        XCTAssertEqual(body["createTime"] as? String, "2023-11-14T22:13:20.125Z")
        XCTAssertEqual(body["createTime"] as? String, body["updateTime"] as? String)
        XCTAssertEqual(body["attachments"] as? [[String: String]], [["name": "attachments/a"]])
    }

    func testTranscriptionPrecondition() async throws {
        let result = try await runSync([upload, Reply(#"{"code":"FailedPrecondition"}"#, 400), memo])
        XCTAssertEqual(result.status, .syncedAudioOnly)
        XCTAssertTrue(result.errorMessage?.contains("转写失败") == true)
        XCTAssertEqual(MockProtocol.calls.last?.body["content"] as? String, "#工作")
        XCTAssertEqual(MockProtocol.calls.last?.body["attachments"] as? [[String: String]], [["name": "attachments/a"]])
    }

    func testTranscriptionTimeout() async throws {
        let result = try await runSync([upload, Reply("", 0), memo])
        XCTAssertEqual(result.status, .syncedAudioOnly)
        XCTAssertNotNil(result.errorMessage)
        XCTAssertEqual(result.memoName, "memos/b")
    }

    func testTagFailure() async throws {
        var config = AppConfig()
        config.enableAISuggestTags = true
        let result = try await runSync([upload, text, Reply("{}", 500), memo], config: config)
        XCTAssertEqual(result.status, .synced)
        XCTAssertEqual(MockProtocol.calls.last?.body["content"] as? String, "#工作\n\n今天完成了测试")
    }

    func testRetryAfterAndMetadata() async throws {
        let client = try api([Reply("{}", 429, ["Retry-After": "4"]),
                              Reply(#"{"details":[{"metadata":{"retry_after_seconds":"8"}}]}"#, 429), upload])
        _ = try await client.upload(bytes, filename: "a.m4a")
        let values = await delays.values
        XCTAssertEqual(values, [4, 8])
        XCTAssertEqual(MockProtocol.calls.count, 3)
    }

    func testFailedMemoRetainedAndBatchRetry() async throws {
        var config = AppConfig()
        config.enableAITranscription = false
        config.autoDeleteSyncedAudio = true
        let result = try await runSync([upload, Reply(#"{"name":""}"#)], config: config)
        XCTAssertEqual(result.status, .failed)
        let store = OutboxStore(directory: directory)
        let retained = try await store.audio(item)
        XCTAssertEqual(retained, bytes)
        var relay = RecordingItem(duration: 3)
        relay.status = .relayedToPhone
        try await store.insert(relay, audio: bytes)
        let engine = try SyncEngine(store: store, config: config, client: api([upload, memo]))
        let results = try await engine.syncAllPending()
        XCTAssertEqual(results.map(\.id), [item.id])
        XCTAssertEqual(results.first?.retryCount, 1)
        XCTAssertEqual(results.first?.status, .syncedAudioOnly)
        XCTAssertEqual(MockProtocol.calls.last?.body["content"] as? String, "#工作")
    }

    func testRelayStagingRecoveryAndDuplicateDelivery() async throws {
        let store = OutboxStore(directory: directory)
        let source = directory.appending(path: "incoming.m4a")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.write(to: source)
        var first = item
        first.status = .relayedToPhone
        let second = RecordingItem(duration: 5)
        for entry in [first, second, first] {
            try store.stageRelay(file: source, metadata: JSONEncoder().encode(entry))
        }
        try FileManager.default.removeItem(at: source)
        let phone = OutboxStore(directory: directory)
        async let batch1 = phone.importRelays()
        async let batch2 = phone.importRelays()
        let batches = try await (batch1, batch2)
        XCTAssertEqual(batches.0.count + batches.1.count, 3)
        let items = try await phone.list()
        XCTAssertEqual(items.map(\.id), [second.id, item.id])
        XCTAssertTrue(items.allSatisfy { $0.status == .pending })
        let copy = try await phone.audio(item)
        XCTAssertEqual(copy, bytes)
        first.status = .synced
        first.memoName = "memos/b"
        try await phone.update(first)
        try await phone.deleteAudio(first)
        try store.stageRelay(file: phone.audioURL(second), metadata: JSONEncoder().encode(item))
        let duplicate = try await phone.importRelays()
        XCTAssertEqual(duplicate, [first])
        XCTAssertFalse(FileManager.default.fileExists(atPath: phone.audioURL(first).path))
    }

    func testConcurrentEnginesCreateOnlyOneMemo() async throws {
        let store = OutboxStore(directory: directory)
        try await store.insert(item, audio: bytes)
        let client = try api([upload, text, memo])
        let a = SyncEngine(store: store, config: AppConfig(), client: client)
        let b = SyncEngine(store: store, config: AppConfig(), client: client)
        async let first = a.sync(item.id)
        async let second = b.sync(item.id)
        let results = try await [first, second].compactMap { $0 }
        XCTAssertEqual(results.map(\.status), [.synced])
        XCTAssertEqual(MockProtocol.calls.map(\.path), ["/api/attachments", "/api/ai:transcribe", "/api/memos"])
    }

    func testRateLimitStopsAfterThreeRetries() async throws {
        let result = try await runSync(Array(repeating: Reply("{}", 429), count: 4))
        XCTAssertEqual(result.status, .failed)
        let values = await delays.values
        XCTAssertEqual(values, [1, 2, 4])
        XCTAssertTrue(result.errorMessage?.contains("429") == true)
    }

    func testPersistenceClaimDedupAndCleanup() async throws {
        let store = OutboxStore(directory: directory)
        let next = RecordingItem(duration: 1)
        try await store.insert(item, audio: bytes)
        try await store.insert(next, audio: bytes)
        try await store.insert(item, audio: Data())
        let initial = try await store.list()
        XCTAssertEqual(initial.map(\.id), [next.id, item.id])
        let data = try await store.audio(item)
        XCTAssertEqual(data, bytes)
        _ = try await store.claim(next.id)
        let duplicate = try await store.claim(next.id)
        XCTAssertNil(duplicate)
        var synced = item
        synced.status = .synced
        try await store.update(synced)
        let reloaded = OutboxStore(directory: directory)
        let pending = try await reloaded.pendingCount()
        XCTAssertEqual(pending, 1)
        let recovered = try await reloaded.item(next.id)
        XCTAssertEqual(recovered?.status, .pending)
        try await reloaded.clearSynced()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioURL(item).path))
        try await reloaded.delete(next.id)
        let empty = try await reloaded.list()
        XCTAssertTrue(empty.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioURL(next).path))
    }

    func testTextSyncDeduplicatesTagsWithoutAttachments() async throws {
        let store = OutboxStore(directory: directory)
        let note = RecordingItem(textContent: "#工作 今天 #灵感，继续 #工作室", selectedTag: "#工作")
        try await store.insertText(note)
        try await store.insertText(note)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioURL(note).path))
        var config = AppConfig()
        config.enableAISuggestTags = true
        let engine = try SyncEngine(store: store, config: config,
                                    client: api([Reply(##"{"tags":["#工作","灵感","新","新"]}"##), memo]))
        let results = try await engine.syncAllPending()
        XCTAssertEqual(results.map(\.status), [.synced])
        XCTAssertEqual(results.first?.memoName, "memos/b")
        XCTAssertEqual(results.first?.createdOnDevice, "iPhone")
        XCTAssertEqual(MockProtocol.calls.map(\.path), ["/api/ai:suggestTags", "/api/memos"])
        let body = try XCTUnwrap(MockProtocol.calls.last?.body)
        XCTAssertNil(body["attachments"])
        XCTAssertEqual(body["content"] as? String, "#新\n\n#工作 今天 #灵感，继续 #工作室")
        try bytes.write(to: store.audioURL(note))
        try await store.clearSynced()
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.audioURL(note).path))
    }

    func testTextRetryUsesSavedContentAndIdentity() async throws {
        let store = OutboxStore(directory: directory)
        let note = RecordingItem(textContent: "想法 #工作室", selectedTag: "工作")
        try await store.insertText(note)
        let client = try api([Reply("", 0), memo])
        let failed = try await SyncEngine(store: store, config: AppConfig(), client: client).sync(note.id)
        XCTAssertEqual(failed?.status, .failed)
        let restored = OutboxStore(directory: directory)
        let saved = try await restored.item(note.id)
        XCTAssertEqual(saved?.textContent, note.textContent)
        let result = try await SyncEngine(store: restored, config: AppConfig(), client: client).sync(note.id)
        XCTAssertEqual(result?.status, .synced)
        XCTAssertEqual(result?.retryCount, 1)
        XCTAssertEqual(result?.id, note.id)
        XCTAssertEqual(MockProtocol.calls.last?.body["content"] as? String, "#工作\n\n想法 #工作室")
        XCTAssertEqual(RecordingItem.removingTag("工作", from: "#灵感 #工作 #工作室"), "#灵感 #工作室")
        XCTAssertEqual(RecordingItem.removingTag("工作", from: "#工作 "), "")
    }

    func testLegacyIndexWithoutKindLoadsAsVoice() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacy = """
        [{"id":"\(item.id)","audioFileName":"\(item.audioFileName)","recordedAt":42,
          "duration":3,"selectedTag":"工作","status":"failed","retryCount":2,
          "createdOnDevice":"Apple Watch","targetServerURL":"https://old.invalid"}]
        """
        try Data(legacy.utf8).write(to: directory.appending(path: "outbox.json"))
        let saved = try await OutboxStore(directory: directory).item(item.id)
        XCTAssertEqual(saved?.kind, .voice)
        XCTAssertEqual(saved?.retryCount, 2)
        XCTAssertEqual(saved?.targetServerURL, "https://old.invalid")
        XCTAssertNil(saved?.waveformSamples)
    }

    func testTextServerMismatchBlocksSuggestionsAndCreation() async throws {
        let store = OutboxStore(directory: directory)
        let note = RecordingItem(textContent: "私密文字", targetServerURL: "https://old.invalid")
        try await store.insertText(note)
        var config = AppConfig()
        config.enableAISuggestTags = true
        let result = try await SyncEngine(store: store, config: config, client: api([])).sync(note.id)
        XCTAssertEqual(result?.status, .failed)
        XCTAssertTrue(MockProtocol.calls.isEmpty)
    }

    func testWatchDraftAndConfirmedCopiesNeverUpload() async throws {
        let store = OutboxStore(directory: directory)
        var draft = RecordingItem(duration: 5)
        draft.status = .draft
        try await store.insert(draft, audio: bytes)
        var direct = item
        direct.status = .synced
        direct.memoName = "memos/direct"
        direct.waveformSamples = [0.2, 0.6, 0.1].waveformSummary
        let source = directory.appending(path: "source.m4a")
        try bytes.write(to: source)
        try store.stageRelay(file: source, metadata: JSONEncoder().encode(direct))
        let imported = try await store.importRelays()
        XCTAssertEqual(imported, [direct])
        XCTAssertEqual(imported.first?.waveformSamples?.count, 46)
        let audio = try await store.audio(direct)
        XCTAssertEqual(audio, bytes)
        var withoutAudio = RecordingItem(duration: 4)
        withoutAudio.status = .syncedAudioOnly
        withoutAudio.memoName = "memos/cleaned"
        try await store.importSynced(withoutAudio)
        let restored = OutboxStore(directory: directory)
        let engine = try SyncEngine(store: restored, config: AppConfig(), client: api([]))
        let results = try await engine.syncAllPending()
        XCTAssertTrue(results.isEmpty)
        XCTAssertTrue(MockProtocol.calls.isEmpty)
        try await restored.clearSynced(ids: [direct.id, draft.id])
        let remaining = try await restored.list()
        XCTAssertEqual(Set(remaining.map(\.id)), [draft.id, withoutAudio.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: restored.audioURL(direct).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: restored.audioURL(draft).path))
    }

    func testUnconfirmedCreationRequiresManualRetry() async throws {
        let store = OutboxStore(directory: directory)
        let note = RecordingItem(textContent: "可能已送达")
        try await store.insertText(note)
        let client = try api([Reply("", 0), memo])
        let failed = try await SyncEngine(store: store, config: AppConfig(), client: client).sync(note.id)
        XCTAssertEqual(failed?.needsReview, true)
        let engine = SyncEngine(store: OutboxStore(directory: directory), config: AppConfig(), client: client)
        let automatic = try await engine.syncAllPending()
        XCTAssertTrue(automatic.isEmpty)
        XCTAssertEqual(MockProtocol.calls.count, 1)
        let manual = try await engine.sync(note.id)
        XCTAssertEqual(manual?.status, .synced)
        XCTAssertNil(manual?.needsReview)
    }

    func testOfflineTextResumesWithoutAudioOrDefaultTag() async throws {
        let store = OutboxStore(directory: directory)
        let note = RecordingItem(textContent: "离线草稿")
        try await store.insertText(note)
        let engine = try SyncEngine(store: store, config: AppConfig(), client: api([Reply("", -1), memo]))
        let failed = try await engine.sync(note.id)
        XCTAssertEqual(failed?.status, .failed)
        XCTAssertTrue(failed?.canRetryAutomatically == true)
        let results = try await engine.syncAllPending()
        XCTAssertEqual(results.map(\.id), [note.id])
        XCTAssertEqual(results.first?.status, .synced)
        XCTAssertEqual(MockProtocol.calls.last?.body["content"] as? String, "离线草稿")
        XCTAssertNil(MockProtocol.calls.last?.body["attachments"])
        try await store.delete(note.id)
        let remaining = try await store.list()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testPhoneReceiptIsNotServerConfirmation() async throws {
        let store = OutboxStore(directory: directory)
        var relay = item
        relay.status = .relayedToPhone
        try await store.insert(relay, audio: bytes)
        try await store.markReceivedByPhone(item.id)
        let received = try await store.item(item.id)
        XCTAssertEqual(received?.receivedByPhone, true)
        XCTAssertEqual(received?.status, .relayedToPhone)
        try await store.clearSynced()
        let audio = try await store.audio(item)
        XCTAssertEqual(audio, bytes)
        relay.status = .synced
        relay.memoName = "memos/confirmed"
        try await store.update(relay)
        try await store.markReceivedByPhone(item.id)
        let confirmed = try await store.item(item.id)
        XCTAssertEqual(confirmed, relay)
    }

    func testPhoneVoiceUsesSavedWaveformAndMultipleTags() async throws {
        let store = OutboxStore(directory: directory)
        var phone = RecordingItem(duration: 3, selectedTag: "工作", createdOnDevice: "iPhone")
        phone.tags = ["工作", "灵感"]
        phone.waveformSamples = [0.15, 0.3, 0.2].waveformSummary
        try await store.insert(phone, audio: bytes)
        let engine = try SyncEngine(store: store, config: AppConfig(), client: api([upload, text, memo]))
        let result = try await engine.sync(phone.id)
        XCTAssertEqual(result?.status, .synced)
        XCTAssertTrue((MockProtocol.calls.first?.body["filename"] as? String)?.hasPrefix("iphone_") == true)
        XCTAssertEqual(MockProtocol.calls.last?.body["content"] as? String, "#工作 #灵感\n\n今天完成了测试")
        let restored = try await OutboxStore(directory: directory).item(phone.id)
        XCTAssertEqual(restored?.waveformSamples, phone.waveformSamples)
        let audio = try await store.audio(phone)
        XCTAssertEqual(audio, bytes)
    }
}
