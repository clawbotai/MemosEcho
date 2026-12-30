import MemosWatchCore
import SwiftUI

struct OutboxView: View {
    @EnvironmentObject private var phone: PhoneConnectivityManager
    @EnvironmentObject private var player: PhoneAudioPlayer
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var clearing = false
    @State private var cleanupIDs = Set<UUID>()
    @State private var retrying = false

    var body: some View {
        let failed = phone.items.filter { $0.status == .failed }
        let pending = failed + phone.items.filter { !$0.status.completed && $0.status != .failed }
        let synced = phone.items.filter { $0.status.completed }
        VStack(spacing: 0) {
            if typeSize.isAccessibilitySize {
                PageHeader(title: "同步队列")
                HStack {
                    Spacer()
                    queueActions
                }.padding(.horizontal, 16)
            } else {
                PageHeader(title: "同步队列")
                    .overlay(alignment: .trailing) { queueActions.padding(.trailing, 16) }
            }
            ScrollView {
                LazyVStack(spacing: 10) {
                    if !phone.receiving.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("手表")
                                Spacer()
                                Text("接力中").foregroundStyle(IOSTheme.status)
                            }
                            Text("正在从 Apple Watch 接收录音")
                        }.memosFont(13).foregroundStyle(IOSTheme.secondary).memoCard()
                    }
                    ForEach(pending + synced) { item in MemoCard(item: item, queue: true) }
                    if phone.items.isEmpty && phone.receiving.isEmpty {
                        Text("暂无同步记录").memosFont(14).foregroundStyle(IOSTheme.secondary)
                    }
                }.padding(.horizontal, 14).padding(.vertical, 10)
            }
            .refreshable { await phone.refreshTranscriptions() }
        }
        .background(IOSTheme.page.ignoresSafeArea()).toolbar(.hidden, for: .navigationBar)
        .confirmationDialog("清理本机已同步的 \(cleanupIDs.count) 条闪记？", isPresented: $clearing, titleVisibility: .visible) {
            Button("清理本地副本", role: .destructive) {
                Task {
                    do { try player.stop() } catch { player.failure = error.localizedDescription }
                    await phone.remove(syncedIDs: cleanupIDs)
                }
            }
        } message: { Text("清理后本机将无法回放这些原声，服务端闪记不受影响。") }
    }

    private var queueActions: some View {
        let failed = phone.items.filter { $0.status == .failed }
        let synced = phone.items.filter { $0.status.completed }
        return HStack(spacing: 14) {
            Button("全部重试") {
                retrying = true
                Task {
                    await phone.retry(failuresOnly: true)
                    retrying = false
                }
            }.disabled(!failed.contains(where: { $0.canRetryAutomatically }) || retrying || !phone.connected)
            Button("清理") {
                cleanupIDs = Set(synced.map(\.id))
                clearing = true
            }.disabled(synced.isEmpty)
        }.buttonStyle(HeaderAction()).fixedSize()
    }
}

struct MemoCard: View {
    @EnvironmentObject private var phone: PhoneConnectivityManager
    @EnvironmentObject private var player: PhoneAudioPlayer
    let item: RecordingItem
    var queue = false
    @State private var expanded = false
    @State private var deleting = false
    @State private var reviewing = false
    @State private var export: AudioExport?
    @State private var exporting = false
    private var completed: Bool { item.status.completed }
    private var content: String? { item.summary ?? item.textContent ?? item.transcript }
    private var tags: [String] { item.tags ?? [item.selectedTag].compactMap { $0 } }
    private var audio: URL { phone.store.audioURL(item) }
    private var hasAudio: Bool { item.kind == .voice && FileManager.default.fileExists(atPath: audio.path) }
    private var needsSettings: Bool {
        let reason = item.errorMessage ?? ""
        return ["令牌", "401", "403", "服务器与"].contains { reason.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Group {
                if queue && (completed || hasAudio) {
                    Button { expanded.toggle() } label: {
                        summary.contentShape(Rectangle().inset(by: expanded ? 0 : -16))
                    }.accessibilityHint(expanded ? "折叠" : "展开详情")
                } else { summary }
            }
            .overlay(alignment: .topTrailing) {
                if !queue && (hasAudio || item.status != .uploading) {
                    Menu { actions } label: {
                        Image(systemName: "ellipsis").foregroundStyle(IOSTheme.placeholder)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.padding(.top, -13).padding(.trailing, -12).accessibilityLabel("更多")
                }
            }
            if !queue || ((completed || hasAudio) && expanded) {
                if hasAudio {
                    AudioTrack(item: item, url: audio, share: shareAudio)
                } else if item.kind == .voice {
                    Text("本地未保留原声 · " + MemosTheme.time(item.duration))
                        .memosFont(12).foregroundStyle(IOSTheme.secondary)
                }
                if !queue, let body = content {
                    memoText(body).memosFont(15).lineSpacing(6).textSelection(.enabled).tint(IOSTheme.ink)
                }
                if let summary = item.summary, let transcript = item.transcript, transcript != summary {
                    DisclosureGroup("转写原文") {
                        Text(transcript).lineSpacing(4).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                    }.memosFont(13).foregroundStyle(IOSTheme.action).tint(IOSTheme.secondary)
                }
                if !tags.isEmpty { TagStrip(tags: tags) }
            }
            if item.status == .failed { failureRow }
        }
        .memoCard()
        .contextMenu { actions }
        .sheet(item: $export) { AudioShareSheet(export: $0) }
        .alert("服务端确认没有这条闪记？", isPresented: $reviewing) {
            Button("确认重传") { Task { await phone.retry(item.id) } }
            Button("取消", role: .cancel) {}
        } message: { Text("上次建卡结果未知，直接重传可能重复。") }
        .confirmationDialog("删除这条本地闪记和原声？", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除本地副本", role: .destructive) {
                Task {
                    if player.current == item.id {
                        do { try player.stop() } catch { player.failure = error.localizedDescription }
                    }
                    await phone.remove(item.id)
                }
            }
        }
    }

    private static let timeFormat = formatter("HH:mm")
    private static let dateFormat = formatter("M月d日 HH:mm")

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = format
        return formatter
    }

    private var timestamp: String {
        let formatter = Calendar.current.isDateInToday(item.recordedAt) ? Self.timeFormat : Self.dateFormat
        return formatter.string(from: item.recordedAt) + (item.createdOnDevice == "Apple Watch" ? " · 手表" : "")
    }

    private var status: String {
        switch item.status {
        case .synced, .syncedAudioOnly: "已同步"
        case .failed: "同步失败"
        case .uploading: "上传中"
        case .draft, .pending, .relayedToPhone: "待同步"
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(timestamp).monospacedDigit()
                if queue { Spacer(minLength: 0) }
                if queue || !completed {
                    Text(status).foregroundStyle(queue && !completed ? IOSTheme.status : IOSTheme.secondary)
                }
            }.memosFont(13).foregroundStyle(IOSTheme.secondary)
                .padding(.trailing, queue ? 0 : 32).frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
            if queue {
                Text(content ?? "语音闪记 · \(MemosTheme.time(item.duration))")
                    .memosFont(15).lineSpacing(6).lineLimit(expanded ? nil : 2).multilineTextAlignment(.leading)
            }
            if item.transcriptionStatus == "PENDING" {
                Text("服务端识别中…").memosFont(12).foregroundStyle(IOSTheme.secondary)
            } else if item.transcriptionStatus == "FAILED" {
                Text(item.errorMessage ?? "服务端识别失败").memosFont(12).foregroundStyle(IOSTheme.error)
            } else if let provider = item.transcriptionProvider {
                Text(provider == "getnote" ? "Get笔记" : provider == "paraformer-v2" ? "Paraformer" : provider)
                    .memosFont(12).foregroundStyle(IOSTheme.secondary)
            }
        }
    }

    private var failureRow: some View {
        HStack(spacing: 8) {
            if let error = item.errorMessage {
                Text(error).memosFont(12).foregroundStyle(IOSTheme.error).lineLimit(1)
            }
            Spacer(minLength: 0)
            let action = Text(needsSettings ? "去设置" : "重传")
                .font(.system(size: 13)).foregroundStyle(needsSettings || phone.connected ? IOSTheme.retry : IOSTheme.placeholder)
                .padding(.horizontal, 12).frame(height: 30).fixedSize()
                .background(.white).overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(IOSTheme.track, lineWidth: 1))
                .contentShape(Rectangle())
            if needsSettings {
                NavigationLink { SettingsView() } label: { action }
            } else {
                Button(action: retry) { action }.disabled(!phone.connected)
            }
        }
    }

    private func retry() {
        if item.needsReview == true { reviewing = true }
        else { Task { await phone.retry(item.id) } }
    }

    private func shareAudio() {
        guard !exporting else { return }
        exporting = true
        Task {
            defer { exporting = false }
            do { export = try await AudioExport(source: audio, recordedAt: item.recordedAt, tag: tags.first) }
            catch CocoaError.fileReadNoSuchFile { phone.failure = "本地原声已清理，无法分享音频" }
            catch { phone.failure = "无法导出音频：\(error.localizedDescription)" }
        }
    }

    @ViewBuilder private var actions: some View {
        if hasAudio {
            Button("分享音频", systemImage: "square.and.arrow.up", action: shareAudio)
        }
        if item.status.retryable {
            Button("重传", action: retry).disabled(!phone.connected)
        }
        if item.status != .uploading {
            Button("删除本地副本", role: .destructive) { deleting = true }
        }
    }

    private func memoText(_ text: String) -> Text {
        do {
            return Text(try AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        } catch { return Text(verbatim: text) }
    }
}

private struct AudioTrack: View {
    @EnvironmentObject private var player: PhoneAudioPlayer
    @EnvironmentObject private var recorder: PhoneAudioRecorder
    let item: RecordingItem
    let url: URL
    let share: () -> Void

    var body: some View {
        let current = player.current == item.id
        let playing = current && player.playing
        let progress = current ? player.progress : 0
        let remaining = max(0, item.duration - floor(item.duration * progress))
        HStack(spacing: 0) {
            Button {
                do { try player.toggle(item.id, url: url) }
                catch { player.failure = error.localizedDescription }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 10))
                        .foregroundStyle(.white).frame(width: 22, height: 22).background(IOSTheme.ink, in: Circle())
                    GeometryReader { proxy in
                        IOSTheme.track.overlay(alignment: .leading) {
                            IOSTheme.status.frame(width: proxy.size.width * progress)
                        }
                    }.frame(height: 2)
                    Text(MemosTheme.time(remaining))
                        .font(.system(size: 12, design: .monospaced)).foregroundStyle(IOSTheme.secondary).fixedSize()
                }.padding(.leading, 10).frame(height: 40).contentShape(Rectangle())
            }.disabled(recorder.state != .idle)
                .accessibilityLabel((playing ? "暂停原声 " : "播放原声 ") + MemosTheme.time(item.duration))
            Button(action: share) {
                Image(systemName: "square.and.arrow.up").font(.system(size: 14)).foregroundStyle(IOSTheme.secondary)
                    .frame(width: 40, height: 40).contentShape(Rectangle())
            }.accessibilityLabel("分享音频")
        }.background(IOSTheme.audio, in: RoundedRectangle(cornerRadius: 10))
    }
}
