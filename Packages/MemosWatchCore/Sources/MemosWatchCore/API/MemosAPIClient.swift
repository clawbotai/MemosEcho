import Foundation

public struct InstanceProfile: Codable, Sendable {
    public struct Features: Codable, Sendable {
        public let transcription: Bool?
        public let tagSuggestions: Bool?
    }
    public struct AdminUser: Codable, Sendable, Equatable {
        public let name: String?
        public let username: String?

        private enum CodingKeys: String, CodingKey {
            case name, username
        }

        public init(name: String? = nil, username: String? = nil) {
            self.name = name
            self.username = username
        }

        public init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer(),
               let raw = try? single.decode(String.self) {
                self.name = raw
                self.username = nil
                return
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.name = try container.decodeIfPresent(String.self, forKey: .name)
            self.username = try container.decodeIfPresent(String.self, forKey: .username)
        }

        public var isPresent: Bool {
            (name?.isEmpty == false) || (username?.isEmpty == false)
        }
    }
    public let version: String
    public let instanceUrl: String?
    public let admin: AdminUser?
    public let aiFeatures: Features?
}

public enum MemosError: LocalizedError {
    case invalidServer, missingToken, unauthorized, invalidResponse, http(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidServer: "请输入完整的 HTTPS 服务器地址"
        case .missingToken: "请在手机配置访问令牌并同步到手表"
        case .unauthorized: "未确认管理员身份，请检查访问令牌"
        case .invalidResponse: "服务器返回的资源名称或数据无效"
        case .http(let status): "Memos 请求失败（HTTP \(status)）"
        }
    }
}

public struct RemoteMemoSnapshot: Sendable, Equatable {
    public let name: String
    public let content: String
    public let attachmentName: String?
    public let transcriptionStatus: String?
    public let transcriptionText: String?
    public let transcriptionSummary: String?
    public let transcriptionProvider: String?
    public let transcriptionError: String?
}

public struct RemoteTranscriptionResult: Sendable, Equatable {
    public let status, text, summary, provider, error: String?
}

public struct MemosAPIClient: Sendable {
    private let server: URL
    private let tokens: any TokenStoring
    private let session: URLSession
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let mime = "audio/mp4"

    public init(serverURL: String, tokens: any TokenStoring, session: URLSession = .shared,
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
                    try await Task.sleep(for: .seconds($0))
                }) throws {
        guard let url = URL(string: serverURL), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw MemosError.invalidServer
        }
        server = url
        self.tokens = tokens
        self.session = session
        self.sleep = sleep
    }

    private func request<T: Decodable>(_ path: String, _ body: [String: Any]? = nil,
                                       timeout: TimeInterval = 60) async throws -> T {
        guard let token = try tokens.loadToken(), !token.isEmpty else { throw MemosError.missingToken }
        var request = URLRequest(url: server.appendingPathComponent("api/" + path))
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        var retries = 0
        while true {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw MemosError.invalidResponse }
            if http.statusCode == 429, retries < 3 {
                let delay = Self.retryDelay(http, data) ?? pow(2.0, Double(retries))
                try await sleep(delay)
                retries += 1
                continue
            }
            guard http.statusCode == 200 else { throw MemosError.http(http.statusCode) }
            return try JSONDecoder().decode(T.self, from: data)
        }
    }

    private static func retryDelay(_ response: HTTPURLResponse, _ data: Data) -> TimeInterval? {
        if let value = response.value(forHTTPHeaderField: "Retry-After") {
            if let seconds = Double(value), seconds.isFinite, seconds >= 0 { return seconds }
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let date = format.date(from: value) { return max(0, date.timeIntervalSinceNow) }
        }
        // 网关也可能返回 HTML，此时按指数退避。
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let details = json["details"] as? [[String: Any]] else { return nil }
        for detail in details {
            if let metadata = detail["metadata"] as? [String: Any],
               let value = metadata["retry_after_seconds"],
               let seconds = Double(String(describing: value)), seconds.isFinite, seconds >= 0 {
                return seconds
            }
        }
        return nil
    }

    public func profile() async throws -> InstanceProfile {
        let result: InstanceProfile = try await request("instance/profile")
        guard result.admin?.isPresent == true else { throw MemosError.unauthorized }
        return result
    }

    private struct Attachment: Decodable {
        struct Status: Decodable {
            let value: String

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                let raw: String
                do { raw = try container.decode(String.self) }
                catch DecodingError.typeMismatch { raw = String(try container.decode(Int.self)) }
                value = switch raw {
                case "0": "STATUS_UNSPECIFIED"
                case "1": "PENDING"
                case "2": "COMPLETED"
                case "3": "FAILED"
                default: raw
                }
            }
        }
        struct Transcription: Decodable {
            let status: Status?
            let text, summary, provider, error: String?
        }
        let name, type: String?
        let transcription: Transcription?

        var normalizedName: String? {
            guard let path = name?.drop(while: { $0 == "/" }), !path.allSatisfy(\.isWhitespace) else { return nil }
            return String(path)
        }
    }

    public func fetchMemo(name: String) async throws -> RemoteMemoSnapshot {
        struct Memo: Decodable {
            let name: String
            let content: String?
            let attachments: [Attachment]?
        }

        let path = String(name.drop(while: { $0 == "/" }))
        guard path.wholeMatch(of: #/memos/[A-Za-z0-9_-]+/#) != nil else { throw MemosError.invalidResponse }
        let memo: Memo = try await request(path)
        guard memo.name == path else { throw MemosError.invalidResponse }
        let audio = memo.attachments?.first {
            $0.type?.hasPrefix("audio/") ?? ($0.transcription != nil)
        }
        let result = audio?.transcription
        return RemoteMemoSnapshot(name: memo.name, content: memo.content ?? "",
                                  attachmentName: audio?.normalizedName,
                                  transcriptionStatus: result?.status?.value, transcriptionText: result?.text,
                                  transcriptionSummary: result?.summary, transcriptionProvider: result?.provider,
                                  transcriptionError: result?.error)
    }

    public func transcribeAttachment(name: String) async throws -> RemoteTranscriptionResult {
        let path = String(name.drop(while: { $0 == "/" }))
        guard path.wholeMatch(of: #/attachments/[A-Za-z0-9_-]+/#) != nil else { throw MemosError.invalidResponse }
        let attachment: Attachment = try await request(path + ":transcribe", [:])
        let result = attachment.transcription
        return RemoteTranscriptionResult(status: result?.status?.value, text: result?.text,
                                         summary: result?.summary, provider: result?.provider, error: result?.error)
    }

    private struct Resource: Decodable { let name: String }
    private struct FlexibleInt: Decodable {
        let value: Int
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let intVal = try? container.decode(Int.self) {
                value = intVal
            } else if let strVal = try? container.decode(String.self), let parsed = Int(strVal) {
                value = parsed
            } else {
                throw DecodingError.typeMismatch(
                    Int.self,
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected Int or numeric String")
                )
            }
        }
    }
    private struct Chunk: Decodable {
        let uploadId: String?
        let committedSize: FlexibleInt?
        let maxChunkSize: FlexibleInt?
        let attachment: Resource?
    }

    public func upload(_ audio: Data, filename: String) async throws -> String {
        let info = ["filename": filename, "type": mime]
        let name: String
        if audio.count < 1_800_000 {
            var body = info
            body["content"] = audio.base64EncodedString()
            let result: Resource = try await request("attachments", body, timeout: 90)
            name = result.name
        } else {
            var uploadId: String?
            var attachment: Resource?
            var offset = 0
            var chunkSize = 1_000_000
            while offset < audio.count {
                let end = min(offset + chunkSize, audio.count)
                let final = end == audio.count
                var body: [String: Any] = [
                    "writeOffset": offset, "data": audio[offset..<end].base64EncodedString(),
                    "finishWrite": final
                ]
                if let uploadId {
                    body["uploadId"] = uploadId
                } else {
                    body["spec"] = ["attachment": info, "totalSize": audio.count] as [String: Any]
                }
                let chunk: Chunk = try await request("attachments:upload", body, timeout: 90)
                if let maxChunk = chunk.maxChunkSize?.value, maxChunk > 0 {
                    chunkSize = min(chunkSize, maxChunk)
                }
                if final {
                    attachment = chunk.attachment
                    break
                } else {
                    uploadId = chunk.uploadId ?? uploadId
                    guard uploadId?.isEmpty == false else { throw MemosError.invalidResponse }
                    let nextOffset = chunk.committedSize?.value ?? end
                    guard nextOffset > offset else { throw MemosError.invalidResponse }
                    offset = nextOffset
                }
            }
            guard let attachment else { throw MemosError.invalidResponse }
            name = attachment.name
        }
        guard name.hasPrefix("attachments/"), name.count > "attachments/".count else {
            throw MemosError.invalidResponse
        }
        return name
    }

    public func transcribe(_ audio: Data, filename: String) async throws -> String {
        struct Response: Decodable { let text: String }
        let response: Response = try await request("ai:transcribe", [
            "audio": ["content": audio.base64EncodedString(), "filename": filename, "contentType": mime]
        ], timeout: 240)
        return response.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func suggestTags(content: String, candidateTags: [String]) async throws -> [String] {
        struct Response: Decodable { let tags: [String] }
        let response: Response = try await request("ai:suggestTags", [
            "content": content, "candidateTags": candidateTags
        ])
        return response.tags
    }

    public func createMemo(content: String, recordedAt: Date, attachment: String? = nil) async throws -> String {
        let timestamp = recordedAt.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        var body: [String: Any] = [
            "content": content, "visibility": "PRIVATE", "createTime": timestamp, "updateTime": timestamp
        ]
        if let attachment { body["attachments"] = [["name": attachment]] }
        let result: Resource = try await request("memos", body)
        guard result.name.hasPrefix("memos/"), result.name.count > "memos/".count else {
            throw MemosError.invalidResponse
        }
        return result.name
    }
}
