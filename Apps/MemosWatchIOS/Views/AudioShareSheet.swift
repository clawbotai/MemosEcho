import SwiftUI
import UIKit

struct AudioExport: Identifiable, Sendable {
    let id = UUID()
    let file: URL

    init(source: URL, recordedAt: Date, tag: String? = nil) async throws {
        let exportID = id
        let fileURL: URL = try await Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            let root = manager.temporaryDirectory.appendingPathComponent("MemosShare", isDirectory: true)
            Self.cleanupStaleExports(in: root, manager: manager)

            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .autoupdatingCurrent
            formatter.dateFormat = "yyyyMMdd-HHmm"

            let suffix: String
            if let cleanTag = Self.sanitizeTag(tag) {
                suffix = "-\(cleanTag)"
            } else {
                suffix = ""
            }
            let directory = root.appendingPathComponent(exportID.uuidString, isDirectory: true)
            let destination = directory.appendingPathComponent("memos-\(formatter.string(from: recordedAt))\(suffix).m4a")
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            do {
                try manager.copyItem(at: source, to: destination)
            } catch {
                try? manager.removeItem(at: directory)
                throw error
            }
            return destination
        }.value
        self.file = fileURL
    }

    func remove() throws {
        let directory = file.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }

    private static func sanitizeTag(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|#").union(.whitespacesAndNewlines).union(.controlCharacters)
        let cleaned = raw.components(separatedBy: forbidden).joined()
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(20))
    }

    private static func cleanupStaleExports(in root: URL, manager: FileManager) {
        guard let entries = try? manager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for entry in entries {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if modified < cutoff {
                try? manager.removeItem(at: entry)
            }
        }
    }
}

struct AudioShareSheet: UIViewControllerRepresentable {
    @EnvironmentObject private var phone: PhoneConnectivityManager
    let export: AudioExport

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [export.file], applicationActivities: nil)
        controller.completionWithItemsHandler = { [export, phone] _, _, _, error in
            let message = error?.localizedDescription
            Task { @MainActor in
                if let message { phone.failure = "分享音频失败：\(message)" }
                do { try export.remove() }
                catch { phone.failure = "清理分享副本失败：\(error.localizedDescription)" }
            }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
