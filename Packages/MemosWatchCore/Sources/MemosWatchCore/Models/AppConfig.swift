import Foundation

public struct AppConfig: Codable, Sendable, Equatable {
    public static var defaultServerURL: String {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "MemosDefaultServerURL") as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("https://") { return trimmed }
        }
        return "https://memos.example.com"
    }

    public static var defaultKaneoURL: String? {
        Self.validatedKaneoURL(Bundle.main.object(forInfoDictionaryKey: "MemosDefaultKaneoURL") as? String)
    }

    public static func validatedKaneoURL(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty,
              let url = URL(string: value), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return value
    }

    public var serverURL = AppConfig.defaultServerURL
    public var kaneoURL: String? = AppConfig.defaultKaneoURL
    public var keepKaneoAlive = true
    public var defaultTag = "通勤复盘" {
        didSet { defaultTag = Self.tag(defaultTag) ?? "通勤复盘" }
    }
    public var quickTags = ["通勤复盘", "灵感", "工作", "待办", "随想"]
    public var autoRecordFromWidget = true
    public var enableAITranscription = true
    public var preferServerAsyncTranscription = true
    public var enableAISuggestTags = false
    public var autoDeleteSyncedAudio = false

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case serverURL, kaneoURL, keepKaneoAlive, defaultTag, quickTags, autoRecordFromWidget
        case enableAITranscription, preferServerAsyncTranscription, enableAISuggestTags, autoDeleteSyncedAudio
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        serverURL = try values.decode(String.self, forKey: .serverURL)
        if values.contains(.kaneoURL) {
            kaneoURL = try values.decodeIfPresent(String.self, forKey: .kaneoURL)
        }
        keepKaneoAlive = try values.decodeIfPresent(Bool.self, forKey: .keepKaneoAlive) ?? true
        defaultTag = try values.decode(String.self, forKey: .defaultTag)
        quickTags = try values.decode([String].self, forKey: .quickTags)
        autoRecordFromWidget = try values.decode(Bool.self, forKey: .autoRecordFromWidget)
        enableAITranscription = try values.decode(Bool.self, forKey: .enableAITranscription)
        preferServerAsyncTranscription = try values.decodeIfPresent(Bool.self, forKey: .preferServerAsyncTranscription) ?? true
        enableAISuggestTags = try values.decode(Bool.self, forKey: .enableAISuggestTags)
        autoDeleteSyncedAudio = try values.decode(Bool.self, forKey: .autoDeleteSyncedAudio)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(serverURL, forKey: .serverURL)
        // 显式写入 null，只有旧配置缺少该键时才沿用构建默认地址。
        if let kaneoURL {
            try values.encode(kaneoURL, forKey: .kaneoURL)
        } else {
            try values.encodeNil(forKey: .kaneoURL)
        }
        try values.encode(keepKaneoAlive, forKey: .keepKaneoAlive)
        try values.encode(defaultTag, forKey: .defaultTag)
        try values.encode(quickTags, forKey: .quickTags)
        try values.encode(autoRecordFromWidget, forKey: .autoRecordFromWidget)
        try values.encode(enableAITranscription, forKey: .enableAITranscription)
        try values.encode(preferServerAsyncTranscription, forKey: .preferServerAsyncTranscription)
        try values.encode(enableAISuggestTags, forKey: .enableAISuggestTags)
        try values.encode(autoDeleteSyncedAudio, forKey: .autoDeleteSyncedAudio)
    }

    public static func tag(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "#")))
        return value.isEmpty ? nil : value
    }

    public static func tags(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        return raw.compactMap(tag).filter { seen.insert($0).inserted }
    }

    public static func load() throws -> Self {
        guard let data = UserDefaults.standard.data(forKey: "config") else { return Self() }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    public func save() throws {
        UserDefaults.standard.set(try JSONEncoder().encode(self), forKey: "config")
    }
}
