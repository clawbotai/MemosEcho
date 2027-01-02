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
        let hasBody: Bool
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
                                      timeout: request.timeoutInterval, body: body, hasBody: !data.isEmpty))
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

    func testLegacyConfigDefaultsToServerAsyncAndPersistsOptOut() throws {
        let json = """
        {"serverURL":"https://old.invalid","defaultTag":"灵感","quickTags":["灵感"],
         "autoRecordFromWidget":false,"enableAITranscription":false,
         "enableAISuggestTags":true,"autoDeleteSyncedAudio":true}
        """
        var config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertTrue(config.preferServerAsyncTranscription)
        XCTAssertEqual(config.kaneoURL, AppConfig.defaultKaneoURL)
        XCTAssertTrue(config.keepKaneoAlive)
        XCTAssertEqual(config.serverURL, "https://old.invalid")
        XCTAssertEqual(config.defaultTag, "灵感")
        XCTAssertFalse(config.enableAITranscription)
        config.preferServerAsyncTranscription = false
        XCTAssertEqual(try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config)), config)
    }

    func testKaneoURLValidation() {
        let base = "https://todo.example.com"
        XCTAssertEqual(AppConfig.validatedKaneoURL(base), base)
        let board = base + "/workspace/project/board?view=all#today"
        XCTAssertEqual(AppConfig.validatedKaneoURL(" \(board)\n"), board)
        for invalid in ["", " \n ", "http://todo.example.com", "https:///board", "todo.example.com",
                        "https://user@todo.example.com", "https://user:pass@todo.example.com"] {
            XCTAssertNil(AppConfig.validatedKaneoURL(invalid), invalid)
        }
        XCTAssertNil(AppConfig.validatedKaneoURL(nil))
    }

    func testKaneoConfigRoundTrip() throws {
        var config = AppConfig()
        XCTAssertTrue(config.keepKaneoAlive)
        config.kaneoURL = "https://todo.example.com/board"
        config.keepKaneoAlive = false
        XCTAssertEqual(try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config)), config)
    }

    func testClearedKaneoURLIsExplicitNull() throws {
        var config = AppConfig()
        config.kaneoURL = nil
        let data = try JSONEncoder().encode(config)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertTrue(json["kaneoURL"] is NSNull)
        XCTAssertNil(try JSONDecoder().decode(AppConfig.self, from: data).kaneoURL)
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

    func testServerAsyncUploadsAndCreatesTagOnlyMemoWithoutClientTranscription() async throws {
        let result = try await runSync([upload, memo])
        XCTAssertEqual(result.status, .synced)
        XCTAssertEqual(result.memoName, "memos/b")
        XCTAssertEqual(result.attachmentName, "attachments/a")
        XCTAssertEqual(result.transcriptionStatus, "PENDING")
        XCTAssertNil(result.transcript)
        let calls = MockProtocol.calls
        XCTAssertEqual(calls.filter { $0.path == "/api/ai:transcribe" }.count, 0)
        XCTAssertEqual(calls.map(\.path), ["/api/attachments", "/api/memos"])
        XCTAssertEqual(calls.first?.body["filename"] as? String, "watch_20231114_221320.m4a")
        XCTAssertEqual(calls.first?.body["content"] as? String, bytes.base64EncodedString())
        XCTAssertEqual(calls.last?.body["content"] as? String, "#工作")
        XCTAssertEqual(calls.last?.body["attachments"] as? [[String: String]], [["name": "attachments/a"]])
    }

    func testFetchMemoReadsFirstAudioAndRejectsInvalidNames() async throws {
        let client = try api([Reply("""
        {"name":"memos/b","content":"#工作\\n\\n正文","attachments":[
          {"type":"image/jpeg","name":"attachments/image"},
          {"type":"audio/mp4","name":"/attachments/a","transcription":{"status":"FAILED","text":"上次原文",
           "summary":"上次摘要","provider":"getnote","error":"识别超时"}},
          {"type":"audio/wav","transcription":{"status":"PENDING"}}]}
        """)])
        let snapshot = try await client.fetchMemo(name: "/memos/b")
        XCTAssertEqual(snapshot, RemoteMemoSnapshot(name: "memos/b", content: "#工作\n\n正文",
            attachmentName: "attachments/a",
            transcriptionStatus: "FAILED", transcriptionText: "上次原文", transcriptionSummary: "上次摘要",
            transcriptionProvider: "getnote", transcriptionError: "识别超时"))
        for invalid in ["attachments/a", "memos/", "memos/../users", "memos/b/attachments"] {
            do {
                _ = try await client.fetchMemo(name: invalid)
                XCTFail("不应接受资源名 \(invalid)")
            } catch MemosError.invalidResponse {}
        }
        XCTAssertEqual(MockProtocol.calls.map(\.path), ["/api/memos/b"])
        XCTAssertEqual(MockProtocol.calls.first?.method, "GET")
    }

    func testTranscribeAttachmentValidatesPathAndPostsEmptyObject() async throws {
        let client = try api([Reply("{}", 429), Reply("""
        {"transcription":{"status":"COMPLETED","text":"原文","summary":"摘要","provider":"getnote"}}
        """)])
        for invalid in ["memos/a", "attachments/", "attachments/../a", "attachments/a/b",
                        "attachments/a?b", "attachments/a:transcribe", "attachments/a%2Fb"] {
            do {
                _ = try await client.transcribeAttachment(name: invalid)
                XCTFail("不应接受附件名 \(invalid)")
            } catch MemosError.invalidResponse {}
        }
        XCTAssertTrue(MockProtocol.calls.isEmpty)
        let result = try await client.transcribeAttachment(name: "/attachments/A-1_b")
        XCTAssertEqual(result, RemoteTranscriptionResult(status: "COMPLETED", text: "原文", summary: "摘要",
                                                         provider: "getnote", error: nil))
        XCTAssertEqual(MockProtocol.calls.map(\.method), ["POST", "POST"])
        for call in MockProtocol.calls {
            XCTAssertEqual(call.path, "/api/attachments/A-1_b:transcribe")
            XCTAssertTrue(call.hasBody)
            XCTAssertTrue(call.body.isEmpty)
        }
    }

    func testTranscribeAttachmentNumericStatuses() async throws {
        for (number, expected) in ["STATUS_UNSPECIFIED", "PENDING", "COMPLETED", "FAILED"].enumerated() {
            let client = try api([Reply("""
            {"transcription":{"status":\(number)}}
            """)])
            let result = try await client.transcribeAttachment(name: "attachments/a")
            XCTAssertEqual(result.status, expected)
        }
    }

    func testFetchMemoNumericAndOmittedStatus() async throws {
        for (number, expected) in ["STATUS_UNSPECIFIED", "PENDING", "COMPLETED", "FAILED"].enumerated() {
            let client = try api([Reply("""
            {"name":"memos/b","attachments":[{"type":"audio/mp4","transcription":{"status":\(number)}}]}
            """)])
            let snapshot = try await client.fetchMemo(name: "memos/b")
            XCTAssertEqual(snapshot.transcriptionStatus, expected)
        }
        let client = try api([Reply(#"{"name":"memos/b","attachments":[{"type":"audio/mp4","transcription":{}}]}"#)])
        let snapshot = try await client.fetchMemo(name: "memos/b")
        XCTAssertNil(snapshot.transcriptionStatus)
    }

    func testRefreshCompletedPersistsSummaryTranscriptAndProvider() async throws {
        let store = OutboxStore(directory: directory)
        try await store.insert(item, audio: bytes)
        let client = try api([upload, memo, Reply("""
        {"name":"memos/b","content":"#工作\\n\\n正文","attachments":[{"type":"audio/mp4",
         "transcription":{"status":"COMPLETED","summary":"摘要","text":"完整原文","provider":"getnote"}}]}
        """)])
        let engine = SyncEngine(store: store, config: AppConfig(), client: client)
        let uploaded = try await engine.sync(item.id)
        XCTAssertEqual(uploaded?.transcriptionStatus, "PENDING")
        let result = try await engine.refreshRemoteTranscription(for: item.id)
        XCTAssertEqual(result?.transcriptionStatus, "COMPLETED")
        XCTAssertEqual(result?.summary, "摘要")
        XCTAssertEqual(result?.transcript, "完整原文")
        XCTAssertEqual(result?.transcriptionProvider, "getnote")
        let saved = try await OutboxStore(directory: directory).item(item.id)
        XCTAssertEqual(saved, result)
        let remaining = try await engine.refreshPendingTranscriptions()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(MockProtocol.calls.map(\.method), ["POST", "POST", "GET"])
    }

    func testRefreshFailedKeepsMemoSyncedAndIgnoresTagOnlyBody() async throws {
        _ = try await runSync([upload, memo])
        let client = try api([Reply("""
        {"name":"memos/b","content":"#工作 #随想\\n\\n#通勤/复盘","attachments":[{"type":"audio/mp4",
         "transcription":{"status":"FAILED","text":"","summary":" ","error":"额度不足"}}]}
        """)])
        let engine = SyncEngine(store: OutboxStore(directory: directory), config: AppConfig(), client: client)
        let result = try await engine.refreshRemoteTranscription(for: item.id)
        XCTAssertEqual(result?.status, .synced)
        XCTAssertEqual(result?.transcriptionStatus, "FAILED")
        XCTAssertEqual(result?.errorMessage, "额度不足")
        XCTAssertNil(result?.summary)
        XCTAssertNil(result?.transcript)
        let saved = try await OutboxStore(directory: directory).item(item.id)
        XCTAssertEqual(saved, result)
    }

    func testForceRefreshFailedAndCompletedBackfillsNameAndPersistsSilence() async throws {
        let store = OutboxStore(directory: directory)
        var voice = item
        voice.status = .synced
        voice.memoName = "memos/b"
        voice.transcriptionStatus = "FAILED"
        voice.transcript = "旧原文"
        voice.summary = "旧摘要"
        voice.errorMessage = "超时"
        try await store.importSynced(voice)
        let client = try api([Reply("""
        {"name":"memos/b","attachments":[{"type":"audio/mp4","name":"/attachments/a",
         "transcription":{"status":2,"text":"新原文","summary":"新摘要"}}]}
        """), Reply("""
        {"name":"memos/b","attachments":[{"type":"audio/mp4","transcription":{"status":"COMPLETED","text":""}}]}
        """)])
        let engine = SyncEngine(store: store, config: AppConfig(), client: client)
        let skipped = try await engine.refreshRemoteTranscription(for: item.id)
        XCTAssertNil(skipped)
        let updated = try await engine.refreshRemoteTranscription(for: item.id, force: true)
        XCTAssertEqual(updated?.attachmentName, "attachments/a")
        XCTAssertEqual(updated?.transcript, "新原文")
        XCTAssertEqual(updated?.summary, "新摘要")
        XCTAssertNil(updated?.errorMessage)
        let silent = try await engine.refreshRemoteTranscription(for: item.id, force: true)
        let saved = try await OutboxStore(directory: directory).item(item.id)
        XCTAssertEqual(saved, silent)
        XCTAssertEqual(saved?.transcriptionStatus, "COMPLETED")
        XCTAssertEqual(saved?.attachmentName, "attachments/a")
        XCTAssertNil(saved?.transcript)
        XCTAssertNil(saved?.summary)
        XCTAssertEqual(MockProtocol.calls.map(\.method), ["GET", "GET"])
    }

    func testRefreshDoesNotPromoteLegacyTranscriptToSummary() async throws {
        let store = OutboxStore(directory: directory)
        var voice = item
        voice.status = .synced
        voice.memoName = "memos/b"
        voice.transcript = "旧原文"
        try await store.importSynced(voice)
        let client = try api([Reply("""
        {"name":"memos/b","content":"#工作\\n\\n旧原文","attachments":[{"type":"audio/mp4",
         "transcription":{"status":"COMPLETED","text":"新原文"}}]}
        """)])
        let engine = SyncEngine(store: store, config: AppConfig(), client: client)
        let updated = try await engine.refreshRemoteTranscription(for: item.id, force: true)
        XCTAssertEqual(updated?.transcript, "新原文")
        XCTAssertNil(updated?.summary)
    }

    func testRetranscribePreservesPreviousResultThroughPollingAndFailure() async throws {
        let store = OutboxStore(directory: directory)
        var voice = item
        voice.status = .synced
        voice.memoName = "memos/b"
        voice.attachmentName = "attachments/a"
        voice.transcriptionStatus = "FAILED"
        voice.errorMessage = "超时"
        voice.transcript = "旧原文"
        voice.summary = "旧摘要"
        voice.transcriptionProvider = "getnote"
        try await store.importSynced(voice)
        let client = try api([Reply(#"{"transcription":{"status":"PENDING"}}"#), Reply("""
        {"name":"memos/b","attachments":[{"type":"audio/mp4","transcription":{"status":1}}]}
        """), Reply("""
        {"name":"memos/b","attachments":[{"type":"audio/mp4","transcription":{"status":3,"error":"失败"}}]}
        """)])
        let engine = SyncEngine(store: store, config: AppConfig(), client: client)
        let pending = try await engine.retranscribeRemote(for: item.id)
        XCTAssertEqual(MockProtocol.calls.map(\.path), ["/api/attachments/a:transcribe"])
        voice.transcriptionStatus = "PENDING"
        voice.errorMessage = nil
        XCTAssertEqual(pending, voice)
        let polled = try await engine.refreshPendingTranscriptions()
        XCTAssertEqual(polled, [voice])
        let failed = try await engine.refreshRemoteTranscription(for: item.id)
        voice.transcriptionStatus = "FAILED"
        voice.errorMessage = "失败"
        XCTAssertEqual(failed, voice)
        let saved = try await OutboxStore(directory: directory).item(item.id)
        XCTAssertEqual(saved, voice)
    }

    func testRetranscribeDiscoversLegacyAttachmentAndDefaultsToPending() async throws {
        let store = OutboxStore(directory: directory)
        var voice = item
        voice.status = .syncedAudioOnly
        voice.memoName = "memos/b"
        try await store.importSynced(voice)
        let client = try api([Reply("""
        {"name":"memos/b","attachments":[{"type":"audio/mp4","name":"/attachments/a"}]}
        """), Reply(#"{"name":"attachments/a"}"#)])
        let engine = SyncEngine(store: store, config: AppConfig(), client: client)
        let pending = try await engine.retranscribeRemote(for: item.id)
        XCTAssertEqual(pending?.transcriptionStatus, "PENDING")
        XCTAssertEqual(pending?.attachmentName, "attachments/a")
        let saved = try await OutboxStore(directory: directory).item(item.id)
        XCTAssertEqual(saved, pending)
        XCTAssertEqual(MockProtocol.calls.map(\.path), ["/api/memos/b", "/api/attachments/a:transcribe"])
        XCTAssertEqual(MockProtocol.calls.map(\.method), ["GET", "POST"])
    }

    func testRetranscribeRejectsWrongServerAndMissingAttachment() async throws {
        let store = OutboxStore(directory: directory)
        var voice = item
        voice.status = .synced
        voice.memoName = "memos/b"
        voice.targetServerURL = "https://other.invalid"
        try await store.importSynced(voice)
        let client = try api([Reply(#"{"name":"memos/b","attachments":[{"type":"audio/mp4","name":"/"}]}"#)])
        let engine = SyncEngine(store: store, config: AppConfig(), client: client)
        let blocked = try await engine.retranscribeRemote(for: voice.id)
        XCTAssertNil(blocked)
        XCTAssertTrue(MockProtocol.calls.isEmpty)
        voice.targetServerURL = nil
        try await store.update(voice)
        do {
            _ = try await engine.retranscribeRemote(for: voice.id)
            XCTFail("缺少有效附件名时不能提交识别")
        } catch MemosError.invalidResponse {}
        XCTAssertEqual(MockProtocol.calls.map(\.method), ["GET"])
    }

    func testBatchRefreshUsesBodyAndSkipsUnrelatedItems() async throws {
        let store = OutboxStore(directory: directory)
        var voice = item
        voice.status = .synced
        voice.memoName = "memos/b"
        try await store.importSynced(voice)
        var other = RecordingItem(duration: 1, targetServerURL: "https://other.invalid")
        other.status = .synced
        other.memoName = "memos/private"
        try await store.importSynced(other)
        var note = RecordingItem(textContent: "文字")
        note.status = .synced
        note.memoName = "memos/text"
        try await store.insertText(note)
        try await store.insert(RecordingItem(duration: 1), audio: bytes)
        let client = try api([Reply("""
        {"name":"memos/b","content":"#工作 #灵感\\n\\n# 会议标题\\n\\n正文 #标签",
         "attachments":[{"type":"audio/mp4","transcription":{"status":2,"provider":"paraformer-v2","text":"原文"}}]}
        """)])
        let engine = SyncEngine(store: store, config: AppConfig(), client: client)
        let results = try await engine.refreshPendingTranscriptions()
        XCTAssertEqual(results.map(\.id), [voice.id])
        XCTAssertEqual(results.first?.summary, "# 会议标题\n\n正文 #标签")
        XCTAssertEqual(results.first?.transcript, "原文")
        XCTAssertEqual(MockProtocol.calls.map(\.path), ["/api/memos/b"])
    }

    func testMissingRemoteMemoReportsErrorWithoutBlockingOtherResults() async throws {
        let store = OutboxStore(directory: directory)
        var first = RecordingItem(recordedAt: item.recordedAt.addingTimeInterval(1), duration: 2)
        first.status = .synced
        first.memoName = "memos/deleted"
        first.transcriptionStatus = "PENDING"
        try await store.importSynced(first)
        var second = item
        second.status = .synced
        second.memoName = "memos/b"
        second.transcriptionStatus = "PENDING"
        try await store.importSynced(second)
        let client = try api([Reply("{}", 404), Reply("""
        {"name":"memos/b","attachments":[{"type":"audio/mp4","transcription":{"status":"COMPLETED","text":"原文"}}]}
        """)])
        let engine = SyncEngine(store: store, config: AppConfig(), client: client)
        do {
            _ = try await engine.refreshPendingTranscriptions()
            XCTFail("应报告闪记不存在")
        } catch MemosError.http(404) {}
        let saved = try await store.item(second.id)
        XCTAssertEqual(saved?.transcript, "原文")
        XCTAssertEqual(MockProtocol.calls.map(\.path), ["/api/memos/deleted", "/api/memos/b"])
    }

    func testLegacyFullSync() async throws {
        var config = AppConfig()
        config.preferServerAsyncTranscription = false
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
        var config = AppConfig()
        config.preferServerAsyncTranscription = false
        let result = try await runSync([upload, Reply(#"{"code":"FailedPrecondition"}"#, 400), memo], config: config)
        XCTAssertEqual(result.status, .syncedAudioOnly)
        XCTAssertTrue(result.errorMessage?.contains("转写失败") == true)
        XCTAssertEqual(MockProtocol.calls.last?.body["content"] as? String, "#工作")
        XCTAssertEqual(MockProtocol.calls.last?.body["attachments"] as? [[String: String]], [["name": "attachments/a"]])
    }

    func testTranscriptionTimeout() async throws {
        var config = AppConfig()
        config.preferServerAsyncTranscription = false
        let result = try await runSync([upload, Reply("", 0), memo], config: config)
        XCTAssertEqual(result.status, .syncedAudioOnly)
        XCTAssertNotNil(result.errorMessage)
        XCTAssertEqual(result.memoName, "memos/b")
    }

    func testTagFailure() async throws {
        var config = AppConfig()
        config.preferServerAsyncTranscription = false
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
        XCTAssertEqual(results.first?.status, .synced)
        XCTAssertNil(results.first?.transcriptionStatus)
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
        let client = try api([upload, memo])
        let a = SyncEngine(store: store, config: AppConfig(), client: client)
        let b = SyncEngine(store: store, config: AppConfig(), client: client)
        async let first = a.sync(item.id)
        async let second = b.sync(item.id)
        let results = try await [first, second].compactMap { $0 }
        XCTAssertEqual(results.map(\.status), [.synced])
        XCTAssertEqual(MockProtocol.calls.map(\.path), ["/api/attachments", "/api/memos"])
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

    func testTranscriptChunksKeepShortParagraphAndExactLimit() {
        let short = "  第一段。保留空格  "
        let exact = String(repeating: "短。", count: 180)
        XCTAssertEqual(RecordingItem.transcriptChunks(short), [short])
        XCTAssertEqual(RecordingItem.transcriptChunks(exact), [exact])
    }

    func testTranscriptChunksPreserveNonblankParagraphs() {
        let text = "\n 第一段 \r\n\t \n第二段\r第三段\n\n"
        XCTAssertEqual(RecordingItem.transcriptChunks(text), [" 第一段 ", "第二段", "第三段"])
        XCTAssertEqual(RecordingItem.transcriptChunks(""), [])
        XCTAssertEqual(RecordingItem.transcriptChunks(" \t\n　\r\n"), [])
    }

    func testTranscriptChunksPreferSentenceEndAfterTarget() {
        let first = String(repeating: "甲", count: 199) + "。" + String(repeating: "乙", count: 99) + "！"
        let second = String(repeating: "丙", count: 100)
        XCTAssertEqual(RecordingItem.transcriptChunks(first + second), [first, second])
    }

    func testTranscriptChunksIncludeSentenceEndsAtBothLimits() {
        for mark in "。！？；.!?;" {
            for length in [6, 8] {
                let first = String(repeating: "字", count: length - 1) + String(mark)
                let rest = "剩余内容"
                XCTAssertEqual(RecordingItem.transcriptChunks(first + rest, targetLength: 6, maxLength: 8),
                               [first, rest])
            }
        }
    }

    func testTranscriptChunksSearchBackOnlyToHalfTarget() {
        XCTAssertEqual(RecordingItem.transcriptChunks("甲乙。丙丁戊己庚辛", targetLength: 6, maxLength: 8),
                       ["甲乙。", "丙丁戊己庚辛"])
        XCTAssertEqual(RecordingItem.transcriptChunks("甲。乙丙丁戊己庚辛", targetLength: 6, maxLength: 8),
                       ["甲。乙丙丁戊己庚", "辛"])
    }

    func testTranscriptChunksSplitLongUnpunctuatedTextWithoutLoss() {
        let text = String(repeating: "甲乙丙丁戊己庚辛壬癸", count: 440)
        let chunks = RecordingItem.transcriptChunks(text)
        XCTAssertEqual(chunks.map(\.count), Array(repeating: 360, count: 12) + [80])
        XCTAssertEqual(chunks.joined(), text)
    }

    func testTranscriptChunksKeepGraphemeClustersAndSpaces() {
        let text = "甲👨‍👩‍👧‍👦🇨🇳e\u{301} 👍🏽 乙"
        let chunks = RecordingItem.transcriptChunks(text, targetLength: 2, maxLength: 3)
        XCTAssertEqual(chunks, ["甲👨‍👩‍👧‍👦🇨🇳", "e\u{301} 👍🏽", " 乙"])
        XCTAssertEqual(Array(chunks.joined().utf8), Array(text.utf8))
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

    func testAttachmentNameRoundTrip() throws {
        var recording = item
        recording.attachmentName = "attachments/a"
        let encoded = try JSONEncoder().encode(recording)
        XCTAssertEqual(try JSONDecoder().decode(RecordingItem.self, from: encoded), recording)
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
        XCTAssertNil(saved?.attachmentName)
        XCTAssertNil(saved?.summary)
        XCTAssertNil(saved?.transcriptionStatus)
        XCTAssertNil(saved?.transcriptionProvider)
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
        let engine = try SyncEngine(store: store, config: AppConfig(), client: api([upload, memo]))
        let result = try await engine.sync(phone.id)
        XCTAssertEqual(result?.status, .synced)
        XCTAssertTrue((MockProtocol.calls.first?.body["filename"] as? String)?.hasPrefix("iphone_") == true)
        XCTAssertEqual(MockProtocol.calls.last?.body["content"] as? String, "#工作 #灵感")
        let restored = try await OutboxStore(directory: directory).item(phone.id)
        XCTAssertEqual(restored?.waveformSamples, phone.waveformSamples)
        let audio = try await store.audio(phone)
        XCTAssertEqual(audio, bytes)
    }

    func testCollapsibleBodyHelpers() {
        XCTAssertFalse(RecordingItem.shouldCollapseBody(""))
        XCTAssertFalse(RecordingItem.shouldCollapseBody("简短闪记\n第二行"))
        XCTAssertTrue(RecordingItem.shouldCollapseBody(String(repeating: "字", count: 181)))
        XCTAssertTrue(RecordingItem.shouldCollapseBody("1\n2\n3\n4\n5\n6\n7"))

        let summary = """
        ### 📑 智能总结

        #### 录音信息
        - **时长**：约 21 分钟
        - **参与人数**：约 1 人
        - **内容类型**：个人反思

        #### 录音总结
        \(String(repeating: "这是很长的智能总结正文。", count: 60))
        """
        XCTAssertTrue(RecordingItem.shouldCollapseBody(summary))
        let preview = RecordingItem.bodyPreview(summary)
        XCTAssertFalse(preview.isEmpty)
        XCTAssertLessThanOrEqual(preview.count, 360)

        let blocks = RecordingItem.bodyBlocks(summary)
        XCTAssertEqual(blocks.first, "### 📑 智能总结")
        XCTAssertTrue(blocks.allSatisfy { !$0.isEmpty && $0.count <= 480 })
        XCTAssertGreaterThan(blocks.count, 5)
    }
}
