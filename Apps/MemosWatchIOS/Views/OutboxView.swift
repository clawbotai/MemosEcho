// 让手机端构建时的应用意图元数据提取器找到系统框架。
import AppIntents
import MemosWatchCore
import SwiftUI

struct OutboxView: View {
    @EnvironmentObject private var phone: PhoneConnectivityManager
    let player: PhoneAudioPlayer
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
                    MemoCards(items: pending + synced, player: player, queue: true).equatable()
                    if phone.items.isEmpty && phone.receiving.isEmpty {
                        Text("暂无同步记录").memosFont(14).foregroundStyle(IOSTheme.secondary)
                    }
                }.padding(.horizontal, 14).padding(.vertical, 10)
            }
            .refreshable { await phone.refreshTranscriptions() }
            .overlay(alignment: .bottom) { NoticeToast() }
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

// 外层还需要控制录音和批量清理，播放进度变化时不重建列表和删除回调。
struct MemoCards: View, Equatable {
    let items: [RecordingItem]
    let player: PhoneAudioPlayer
    var queue = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.player === rhs.player && lhs.queue == rhs.queue && lhs.items == rhs.items
    }

    var body: some View {
        ForEach(items) { item in
            MemoCard(item: item, queue: queue, stopAudioIfPlaying: stopAudioIfPlaying)
        }
    }

    private func stopAudioIfPlaying(_ id: UUID) {
        guard player.current == id else { return }
        do { try player.stop() } catch { player.failure = error.localizedDescription }
    }
}

private struct MemoCard: View {
    @EnvironmentObject private var phone: PhoneConnectivityManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: RecordingItem
    let queue: Bool
    let stopAudioIfPlaying: (UUID) -> Void
    @State private var hasAudio = false
    @State private var expanded = false
    @State private var bodyExpanded = false
    @State private var deleting = false
    @State private var reviewing = false
    @State private var export: AudioExport?
    @State private var exporting = false
    private var completed: Bool { item.status.completed }
    private var content: String? {
        let body = item.kind == .text ? item.textContent : item.summary ?? item.textContent
        guard let body, !body.allSatisfy(\.isWhitespace) else { return nil }
        return body
    }
    private var bodyCollapsible: Bool {
        guard !queue, let body = content else { return false }
        return RecordingItem.shouldCollapseBody(body)
    }
    private var tags: [String] { item.tags ?? [item.selectedTag].compactMap { $0 } }
    private var audio: URL { phone.store.audioURL(item) }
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
            if !queue || ((completed || hasAudio) && expanded) {
                if !queue, let body = content {
                    CollapsibleMemoBody(text: body, collapsible: bodyCollapsible, expanded: $bodyExpanded)
                }
                if item.kind == .voice {
                    AudioTranscriptCard(item: item, url: hasAudio ? audio : nil, share: shareAudio)
                }
                if !tags.isEmpty { TagStrip(tags: tags) }
            }
            if item.status == .failed { failureRow }
        }
        .memoCard()
        .task(id: item.status) {
            guard item.kind == .voice else { return }
            let path = audio.path
            let exists = await Task.detached { FileManager.default.fileExists(atPath: path) }.value
            if !Task.isCancelled { hasAudio = exists }
        }
        .onChange(of: bodyCollapsible) { _, canCollapse in
            if !canCollapse && bodyExpanded { bodyExpanded = false }
        }
        .contextMenu { actions }
        .sheet(item: $export) { AudioShareSheet(export: $0) }
        .alert("服务端确认没有这条闪记？", isPresented: $reviewing) {
            Button("确认重传") { Task { await phone.retry(item.id) } }
            Button("取消", role: .cancel) {}
        } message: { Text("上次建卡结果未知，直接重传可能重复。") }
        .confirmationDialog("删除这条本地闪记和原声？", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除本地副本", role: .destructive) {
                Task {
                    stopAudioIfPlaying(item.id)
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
                if queue || !completed {
                    if queue { Spacer(minLength: 0) }
                    Text(status).foregroundStyle(queue && !completed ? IOSTheme.status : IOSTheme.secondary)
                }
                if !queue {
                    Spacer(minLength: 0)
                    headerTrailingActions
                }
            }.memosFont(13).foregroundStyle(IOSTheme.secondary)
                .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
            if queue, !expanded || content != nil {
                Text(content ?? item.transcript ?? "语音闪记 · \(MemosTheme.time(item.duration))")
                    .memosFont(15).lineSpacing(6).lineLimit(expanded ? nil : 2).multilineTextAlignment(.leading)
            }
        }
    }

    @ViewBuilder private var headerTrailingActions: some View {
        let showMenu = hasAudio || item.status != .uploading
        if showMenu || bodyCollapsible {
            HStack(spacing: 2) {
                if showMenu {
                    Menu { actions } label: {
                        Image(systemName: "ellipsis").foregroundStyle(IOSTheme.placeholder)
                            .frame(width: 34, height: 34).contentShape(Rectangle())
                    }.accessibilityLabel("更多")
                }
                if bodyCollapsible {
                    Button { toggleBodyExpanded() } label: {
                        HStack(spacing: 3) {
                            Text(bodyExpanded ? "收起" : "展开").foregroundStyle(IOSTheme.action)
                            Image(systemName: bodyExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(IOSTheme.secondary)
                        }.memosFont(12).fixedSize()
                            .padding(.horizontal, 4).frame(minHeight: 34).contentShape(Rectangle())
                    }.accessibilityHint(bodyExpanded ? "收起正文" : "展开完整正文")
                }
            }
            .padding(.vertical, -8)
            .padding(.trailing, bodyCollapsible ? -4 : -8)
        }
    }

    private func toggleBodyExpanded() {
        let longBody = (content?.count ?? 0) > 1200
        if reduceMotion || longBody {
            bodyExpanded.toggle()
        } else {
            withAnimation(.easeOut(duration: 0.16)) { bodyExpanded.toggle() }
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
        if let body = content {
            Button("复制正文", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = body
                phone.showToast("已复制正文")
            }
        }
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
}

private struct CollapsibleMemoBody: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var collapsedHeight: CGFloat = 148
    @State private var blocks: [String] = []
    let text: String
    let collapsible: Bool
    @Binding var expanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !collapsible {
                let inlineBlocks = RecordingItem.bodyBlocks(text)
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(inlineBlocks.indices, id: \.self) { index in
                        MemoMarkdownBlock(line: inlineBlocks[index]).equatable()
                    }
                }
                .textSelection(.enabled).tint(IOSTheme.ink)
            } else if expanded {
                let displayBlocks = blocks.isEmpty ? RecordingItem.bodyBlocks(text) : blocks
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(displayBlocks.indices, id: \.self) { [displayBlocks] index in
                        MemoMarkdownBlock(line: displayBlocks[index]).equatable()
                    }
                }
                .textSelection(.enabled).tint(IOSTheme.ink)
                HStack {
                    Spacer(minLength: 0)
                    Button {
                        if reduceMotion || displayBlocks.count > 8 {
                            expanded = false
                        } else {
                            withAnimation(.easeOut(duration: 0.16)) { expanded = false }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text("收起").foregroundStyle(IOSTheme.action)
                            Image(systemName: "chevron.up")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(IOSTheme.secondary)
                        }.memosFont(12).fixedSize().frame(minHeight: 30).contentShape(Rectangle())
                    }.accessibilityHint("收起正文")
                }
            } else {
                let previewBlocks = Array(RecordingItem.bodyBlocks(RecordingItem.bodyPreview(text)).prefix(6))
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(previewBlocks.indices, id: \.self) { index in
                        MemoMarkdownBlock(line: previewBlocks[index]).equatable()
                    }
                }
                .lineLimit(6)
                .frame(maxWidth: .infinity, maxHeight: collapsedHeight, alignment: .topLeading)
                .clipped()
                .overlay(alignment: .bottom) {
                    LinearGradient(colors: [.white.opacity(0), .white.opacity(0.95)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 24)
                        .allowsHitTesting(false)
                }
            }
        }
        .transaction { transaction in
            if reduceMotion || blocks.count > 8 { transaction.animation = nil }
        }
        .onChange(of: expanded) { _, isExpanded in
            if isExpanded && blocks.isEmpty {
                blocks = RecordingItem.bodyBlocks(text)
            }
        }
        .onChange(of: text) {
            blocks = expanded ? RecordingItem.bodyBlocks(text) : []
        }
    }
}

private struct MemoMarkdownBlock: View, Equatable {
    let line: String

    var body: some View {
        if let heading = strippedHeading(line) {
            MemoText(text: heading.text).equatable()
                .memosFont(heading.level <= 3 ? 15.5 : 14.5, .semibold)
                .lineSpacing(5)
                .foregroundStyle(IOSTheme.ink)
                .padding(.top, heading.level <= 3 ? 4 : 2)
        } else if let bullet = strippedBullet(line) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("•").memosFont(15).foregroundStyle(IOSTheme.secondary)
                MemoText(text: bullet).equatable()
                    .memosFont(15).lineSpacing(6).foregroundStyle(IOSTheme.ink)
            }
        } else {
            MemoText(text: line).equatable()
                .memosFont(15).lineSpacing(6).foregroundStyle(IOSTheme.ink)
        }
    }

    private func strippedHeading(_ raw: String) -> (level: Int, text: String)? {
        var hashes = 0
        var idx = raw.startIndex
        while idx < raw.endIndex, raw[idx] == "#", hashes < 6 {
            hashes += 1
            idx = raw.index(after: idx)
        }
        guard hashes > 0, idx < raw.endIndex, raw[idx] == " " else { return nil }
        let rest = raw[raw.index(after: idx)...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : (hashes, rest)
    }

    private func strippedBullet(_ raw: String) -> String? {
        guard raw.hasPrefix("- ") || raw.hasPrefix("* ") else { return nil }
        let rest = raw.dropFirst(2).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }
}

private struct MemoText: View, Equatable {
    let text: String

    var body: Text {
        do {
            return Text(try AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        } catch { return Text(verbatim: text) }
    }
}

private struct AudioTranscriptCard: View {
    @EnvironmentObject private var phone: PhoneConnectivityManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var transcriptExpanded = false
    @State private var chunks: [String] = []
    let item: RecordingItem
    let url: URL?
    let share: () -> Void

    private var pending: Bool { item.transcriptionStatus == "PENDING" }
    private var failed: Bool { item.transcriptionStatus == "FAILED" }
    private var busy: Bool { phone.busyTranscriptionIDs.contains(item.id) }
    private var remote: Bool { item.status.completed && item.memoName != nil }
    private var transcript: String? {
        guard let text = item.transcript, !text.allSatisfy(\.isWhitespace) else { return nil }
        return text
    }
    private var canExpand: Bool {
        remote || pending || failed || item.transcriptionStatus == "COMPLETED" || transcript != nil
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if let url {
                    AudioPlaybackStrip(id: item.id, duration: item.duration, url: url)
                } else {
                    Image(systemName: "waveform").font(.system(size: 12)).foregroundStyle(IOSTheme.missingWave)
                        .frame(width: 22, height: 22).background(IOSTheme.missingAudio, in: Circle())
                        .frame(width: 44).accessibilityHidden(true)
                    Text("本地未保留原声 · " + MemosTheme.time(item.duration))
                        .memosFont(12.5).foregroundStyle(IOSTheme.secondary).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if canExpand { toggle.padding(.leading, 10) }
            }.padding(.trailing, 10).frame(minHeight: 42)
            if canExpand && transcriptExpanded {
                IOSTheme.audioDivider.frame(height: 0.5)
                VStack(alignment: .leading, spacing: 10) {
                    transcription
                    if transcript != nil || remote || url != nil || item.transcriptionProvider != nil {
                        IOSTheme.divider.frame(height: 0.5)
                        toolbar
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 10)
            }
        }
        .background(IOSTheme.audio, in: shape)
        .overlay(shape.strokeBorder(IOSTheme.divider, lineWidth: 0.5))
        .tint(IOSTheme.action)
        .transaction { transaction in
            if reduceMotion || chunks.count > 1 { transaction.animation = nil }
        }
        .onChange(of: item.transcript) {
            chunks = transcriptExpanded ? RecordingItem.transcriptChunks(item.transcript ?? "") : []
        }
    }

    private var toggle: some View {
        Button {
            if !transcriptExpanded, chunks.isEmpty, let transcript {
                chunks = RecordingItem.transcriptChunks(transcript)
            }
            if reduceMotion || chunks.count > 1 {
                transcriptExpanded.toggle()
            } else {
                withAnimation(.easeOut(duration: 0.16)) { transcriptExpanded.toggle() }
            }
        } label: {
            HStack(spacing: 4) {
                if pending || busy {
                    ProgressView().controlSize(.mini).tint(IOSTheme.status)
                    Text("识别中").foregroundStyle(IOSTheme.secondary)
                } else {
                    Text(failed ? "识别失败" : transcriptExpanded ? "收起" : "展开")
                        .foregroundStyle(failed ? IOSTheme.error : IOSTheme.action)
                    Image(systemName: transcriptExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(failed ? IOSTheme.error : IOSTheme.secondary)
                }
            }.memosFont(12).fixedSize().frame(minWidth: 44, minHeight: 42).contentShape(Rectangle())
        }.accessibilityHint(transcriptExpanded ? "收起转写详情" : "展开转写详情")
    }

    @ViewBuilder private var transcription: some View {
        if pending {
            Text("服务端正在后台转写与总结，稍后自动同步…").memosFont(13).foregroundStyle(IOSTheme.secondary)
        } else if failed {
            Text(item.errorMessage ?? "服务端转写暂不可用，原声已保存，可稍后刷新或重试。")
                .memosFont(13).foregroundStyle(IOSTheme.error)
        }
        if transcript != nil {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(chunks.indices, id: \.self) { [chunks] index in
                    Text(verbatim: chunks[index]).memosFont(13.5).lineSpacing(5).textSelection(.enabled)
                        .foregroundStyle(pending || failed ? IOSTheme.status : IOSTheme.retry)
                }
            }
        } else if !pending && !failed {
            Text(item.transcriptionStatus == "COMPLETED" ? "未检测到有效语音内容" : "尚未转写语音内容")
                .memosFont(13).foregroundStyle(IOSTheme.secondary)
        }
    }

    private var toolbar: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) { actions; provider }
                    .labelStyle(.titleOnly).memosFont(12.5)
            } else {
                // 重新识别失败时可能同时保留旧原文、刷新、重试和分享四个操作。
                let fourActions = failed && remote && transcript != nil && url != nil
                HStack(spacing: 14) {
                    actions
                    if !fourActions { provider }
                }
                .labelStyle(TranscriptLabelStyle(showIcon: !fourActions && typeSize <= .large))
                .memosFont(12.5)
                .dynamicTypeSize(...(fourActions ? DynamicTypeSize.xLarge : .xxxLarge))
                if fourActions { provider.dynamicTypeSize(...DynamicTypeSize.xLarge) }
            }
        }.foregroundStyle(IOSTheme.tagText)
    }

    private struct TranscriptLabelStyle: LabelStyle {
        let showIcon: Bool

        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 2) {
                if showIcon { configuration.icon.imageScale(.small) }
                configuration.title
            }.fixedSize()
        }
    }

    @ViewBuilder private var actions: some View {
        if let transcript {
            Button("复制原文", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = transcript
                phone.showToast("已复制转写原文")
            }
        }
        if remote && (pending || failed) {
            Button("刷新状态", systemImage: "arrow.clockwise") {
                Task { await phone.refreshTranscription(item.id) }
            }.disabled(busy)
        }
        if remote && !pending {
            Button("重新识别", systemImage: "waveform") {
                Task { await phone.retranscribe(item.id) }
            }.disabled(busy)
        }
        if url != nil {
            Button("分享音频", systemImage: "square.and.arrow.up", action: share)
        }
    }

    @ViewBuilder private var provider: some View {
        if let name = item.transcriptionProvider {
            Text(name == "getnote" ? "Get笔记" : name == "paraformer-v2" ? "Paraformer" : name)
                .memosFont(11.5).foregroundStyle(IOSTheme.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

private struct AudioPlaybackStrip: View {
    @EnvironmentObject private var player: PhoneAudioPlayer
    @EnvironmentObject private var recorder: PhoneAudioRecorder
    let id: UUID
    let duration: TimeInterval
    let url: URL

    var body: some View {
        let current = player.current == id
        let playing = current && player.playing
        let progress = current ? player.progress : 0
        let total = MemosTheme.time(duration)
        return HStack(spacing: 0) {
            Button {
                do { try player.toggle(id, url: url) }
                catch { player.failure = error.localizedDescription }
            } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 10))
                    .foregroundStyle(.white).frame(width: 22, height: 22).background(IOSTheme.ink, in: Circle())
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }.disabled(recorder.state != .idle)
                .accessibilityLabel((playing ? "暂停原声 " : "播放原声 ") + total)
            GeometryReader { proxy in
                IOSTheme.track.overlay(alignment: .leading) {
                    IOSTheme.status.frame(width: proxy.size.width * progress)
                        .overlay(alignment: .trailing) {
                            if playing {
                                Circle().fill(IOSTheme.ink).frame(width: 7, height: 7).offset(x: 3.5)
                            }
                        }
                }
            }.frame(height: 2)
            Text(playing ? "\(MemosTheme.time(duration * progress)) / \(total)" : total)
                .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(IOSTheme.secondary)
                .fixedSize().padding(.leading, 10)
        }.frame(height: 42)
    }
}
