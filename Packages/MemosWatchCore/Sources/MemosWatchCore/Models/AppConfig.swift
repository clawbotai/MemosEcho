import Foundation

public struct AppConfig: Codable, Sendable, Equatable {
    public static var defaultServerURL: String {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "MemosDefaultServerURL") as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("https://") { return trimmed }
        }
        return "https://memos.example.com"
    }

    public var serverURL = AppConfig.defaultServerURL
    public var defaultTag = "通勤复盘" {
        didSet { defaultTag = Self.tag(defaultTag) ?? "通勤复盘" }
    }
    public var quickTags = ["通勤复盘", "灵感", "工作", "待办", "随想"]
    public var autoRecordFromWidget = true
    public var enableAITranscription = true
    public var enableAISuggestTags = false
    public var autoDeleteSyncedAudio = false

    public init() {}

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
