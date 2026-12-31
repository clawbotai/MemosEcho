import Foundation

public enum MemoKind: String, Codable, Sendable { case voice, text }

public enum SyncStatus: String, Codable, Sendable {
    case draft, pending, uploading, relayedToPhone, synced, syncedAudioOnly, failed

    public var completed: Bool { self == .synced || self == .syncedAudioOnly }
    public var retryable: Bool { self == .pending || self == .failed }
    public var label: String {
        switch self {
        case .draft: "本地已存"
        case .pending: "待同步"
        case .uploading: "上传中"
        case .relayedToPhone: "已交给手机"
        case .synced: "已同步"
        case .syncedAudioOnly: "仅保存音频"
        case .failed: "同步失败"
        }
    }
}

public struct RecordingItem: Codable, Identifiable, Sendable, Equatable {
    public var kind: MemoKind = .voice
    public var textContent: String?
    public var waveformSamples: [Double]?
    public var tags: [String]?
    public let id: UUID
    public let audioFileName: String
    public let recordedAt: Date
    public var duration: TimeInterval
    public var selectedTag: String?
    public var status: SyncStatus = .pending
    public var memoName: String?
    public var attachmentName: String?
    public var transcript: String?
    public var summary: String?
    public var transcriptionStatus: String?
    public var transcriptionProvider: String?
    public var errorMessage: String?
    public var retryCount = 0
    public var receivedByPhone: Bool?
    public var needsReview: Bool?
    public var canRetryAutomatically: Bool { status.retryable && needsReview != true }
    public let createdOnDevice: String
    public var targetServerURL: String?

    public init(id: UUID = UUID(), recordedAt: Date = Date(), duration: TimeInterval,
                selectedTag: String? = nil, createdOnDevice: String = "Apple Watch",
                targetServerURL: String? = nil) {
        self.id = id
        self.audioFileName = id.uuidString + ".m4a"
        self.recordedAt = recordedAt
        self.duration = duration
        self.selectedTag = selectedTag.flatMap(AppConfig.tag)
        self.createdOnDevice = createdOnDevice
        self.targetServerURL = targetServerURL?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public init(id: UUID = UUID(), textContent: String, recordedAt: Date = Date(),
                selectedTag: String? = nil, targetServerURL: String? = nil) {
        self.init(id: id, recordedAt: recordedAt, duration: 0, selectedTag: selectedTag,
                  createdOnDevice: "iPhone", targetServerURL: targetServerURL)
        kind = .text
        self.textContent = textContent
        tags = AppConfig.tags(Self.inlineTags(in: textContent) + [self.selectedTag].compactMap { $0 })
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        kind = try values.decodeIfPresent(MemoKind.self, forKey: .kind) ?? .voice
        textContent = try values.decodeIfPresent(String.self, forKey: .textContent)
        waveformSamples = try values.decodeIfPresent([Double].self, forKey: .waveformSamples)
        tags = try values.decodeIfPresent([String].self, forKey: .tags)
        id = try values.decode(UUID.self, forKey: .id)
        audioFileName = try values.decode(String.self, forKey: .audioFileName)
        recordedAt = try values.decode(Date.self, forKey: .recordedAt)
        duration = try values.decode(TimeInterval.self, forKey: .duration)
        selectedTag = try values.decodeIfPresent(String.self, forKey: .selectedTag)
        status = try values.decode(SyncStatus.self, forKey: .status)
        memoName = try values.decodeIfPresent(String.self, forKey: .memoName)
        attachmentName = try values.decodeIfPresent(String.self, forKey: .attachmentName)
        transcript = try values.decodeIfPresent(String.self, forKey: .transcript)
        summary = try values.decodeIfPresent(String.self, forKey: .summary)
        transcriptionStatus = try values.decodeIfPresent(String.self, forKey: .transcriptionStatus)
        transcriptionProvider = try values.decodeIfPresent(String.self, forKey: .transcriptionProvider)
        errorMessage = try values.decodeIfPresent(String.self, forKey: .errorMessage)
        receivedByPhone = try values.decodeIfPresent(Bool.self, forKey: .receivedByPhone)
        needsReview = try values.decodeIfPresent(Bool.self, forKey: .needsReview)
        retryCount = try values.decode(Int.self, forKey: .retryCount)
        createdOnDevice = try values.decode(String.self, forKey: .createdOnDevice)
        targetServerURL = try values.decodeIfPresent(String.self, forKey: .targetServerURL)
    }

    /// 将转写文本按非空段落和句末标点切分为展示块（仅用于分段渲染，不保留原始换行符；复制请使用原始 `transcript`）。
    public static func transcriptChunks(_ text: String, targetLength: Int = 280, maxLength: Int = 360) -> [String] {
        precondition(targetLength > 0 && maxLength > 0)
        let target = min(targetLength, maxLength)
        let endings: Set<Character> = Set("。！？；.!?;")
        var chunks: [String] = []
        for paragraph in text.split(whereSeparator: \.isNewline) where !paragraph.allSatisfy(\.isWhitespace) {
            var rest = paragraph
            while let limit = rest.index(rest.startIndex, offsetBy: maxLength, limitedBy: rest.endIndex),
                  limit != rest.endIndex {
                // 目标之前保留最近的句末，目标之后遇到第一个句末就切分。
                var cut = limit
                for (offset, index) in rest[..<limit].indices.enumerated() {
                    let length = offset + 1
                    if length >= target / 2 && endings.contains(rest[index]) {
                        cut = rest.index(after: index)
                        if length >= target { break }
                    }
                }
                chunks.append(String(rest[..<cut]))
                rest = rest[cut...]
            }
            chunks.append(String(rest))
        }
        return chunks
    }

    public static func inlineTags(in text: String) -> [String] {
        text.matches(of: /(?:^|\s)#([^\s#，。！？、：；,.!?;:]+)/).map { String($0.1) }
    }

    public static func removingTag(_ tag: String, from text: String) -> String {
        var result = text
        for match in text.matches(of: /(?:^|\s)(#[^\s#，。！？、：；,.!?;:]+)/).reversed() where match.1 == "#" + tag {
            let start = match.1.startIndex
            var end = match.1.endIndex
            if end < result.endIndex, result[end] == " " { end = result.index(after: end) }
            result.removeSubrange(start..<end)
        }
        return result
    }
}

public extension Array where Element == Double {
    var waveformSummary: [Double] {
        guard !isEmpty else { return [] }
        return (0..<46).map { i in
            let start = i * count / 46
            let end = Swift.max(start + 1, (i + 1) * count / 46)
            return self[start..<end].max()!
        }
    }
}
