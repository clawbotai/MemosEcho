import SwiftUI
import WidgetKit

struct RecordEntry: TimelineEntry {
    let date: Date
}

struct RecordProvider: TimelineProvider {
    func placeholder(in context: Context) -> RecordEntry {
        RecordEntry(date: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (RecordEntry) -> Void) {
        completion(RecordEntry(date: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<RecordEntry>) -> Void) {
        let entry = RecordEntry(date: Date())
        completion(Timeline(entries: [entry], policy: .never))
    }
}

struct RecordWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: RecordEntry

    var body: some View {
        Group {
            switch family {
            case .accessoryCorner:
                Image(systemName: "mic.fill")
                    .font(.title3)
                    .widgetAccentable()
                    .widgetLabel {
                        Text("memos")
                    }
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    Image(systemName: "mic.fill")
                        .font(.title3)
                        .widgetAccentable()
                }
            case .accessoryInline:
                Label("memos 录音", systemImage: "mic.fill")
            default:
                HStack(spacing: 8) {
                    Image(systemName: "mic.fill")
                        .font(.title3)
                        .widgetAccentable()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("memos")
                            .font(.headline)
                        Text("轻点开始录音")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .accessibilityLabel("打开 memos 录音")
        .containerBackground(.fill.tertiary, for: .widget)
        .widgetURL(URL(string: "memoswatch://record")!)
    }
}

struct MemosWatchRecordWidget: Widget {
    let kind: String = "MemosWatchRecord"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: RecordProvider()) { entry in
            RecordWidgetView(entry: entry)
        }
        .configurationDisplayName("memos 语音")
        .description("轻点麦克风，快速录制语音到 memos。")
        .supportedFamilies([.accessoryCorner, .accessoryCircular, .accessoryInline, .accessoryRectangular])
    }
}

@main
struct MemosWatchWidgetsBundle: WidgetBundle {
    var body: some Widget {
        MemosWatchRecordWidget()
    }
}
