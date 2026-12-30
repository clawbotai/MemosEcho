import MemosWatchCore
import SwiftUI

struct WatchOutboxView: View {
    @EnvironmentObject private var watch: WatchConnectivityManager
    @State private var direct: RecordingItem?
    @State private var deleting: RecordingItem?

    var body: some View {
        List(watch.items) { item in
            card(item)
                .listRowInsets(EdgeInsets(top: 4, leading: 5, bottom: 4, trailing: 5))
                .listRowBackground(Color.black)
                .swipeActions {
                    if item.status != .uploading && item.status != .relayedToPhone {
                        Button("删除", role: .destructive) { deleting = item }
                    }
                }
        }
        .listStyle(.plain).navigationTitle("本地队列")
        .overlay { if watch.items.isEmpty { Text("暂无录音").foregroundStyle(MemosTheme.fog) } }
        .task { await watch.refresh() }
        .alert("确认手表直传？", isPresented: Binding(get: { direct != nil }, set: { if !$0 { direct = nil } }),
               presenting: direct) { item in
            Button("直传") {
                Task {
                    if item.status == .relayedToPhone { await watch.forceRetry(item.id) }
                    else { await watch.sync(item.id) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("手机可能仍在上传，请先核对服务端，避免重复。") }
        .alert("删除本机录音？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { item in
            Button("删除", role: .destructive) { Task { await watch.remove(item) } }
            Button("取消", role: .cancel) {}
        }
    }

    private func card(_ item: RecordingItem) -> some View {
        let failed = item.status == .failed
        let relayed = item.status == .relayedToPhone
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Circle().fill(failed ? MemosTheme.coral : item.status == .pending ? MemosTheme.muted : MemosTheme.jade)
                    .frame(width: 6, height: 6)
                Text(item.recordedAt, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute())
                    .memosFont(14, .medium).monospacedDigit().fixedSize()
                Text(relayed ? (item.receivedByPhone == true ? "手机已收" : "接力中") : item.status.label)
                    .memosFont(11, .medium).foregroundStyle(failed ? MemosTheme.coral : MemosTheme.fog)
                Spacer(minLength: 0)
                Text(MemosTheme.time(item.duration)).monospacedDigit()
                    .memosFont(12, .medium).foregroundStyle(MemosTheme.fog).fixedSize()
            }
            HStack(spacing: 4) {
                Text("#" + (item.selectedTag ?? watch.config.defaultTag)).memosFont(13, .medium)
                    .foregroundStyle(MemosTheme.glow)
                Spacer(minLength: 0)
                if item.status.retryable || relayed || item.status == .draft {
                    Button {
                        if relayed || item.needsReview == true { direct = item }
                        else if item.status == .draft { Task { await watch.forceRetry(item.id) } }
                        else { Task { await watch.sync(item.id) } }
                    } label: {
                        Text(relayed ? "直传" : item.status == .draft ? "发送" : "重传")
                            .memosFont(12, .medium).pill(MemosTheme.jade.opacity(0.22), MemosTheme.glow, height: 27)
                    }.buttonStyle(.plain).fixedSize()
                }
            }.frame(minHeight: 27)
            if let message = item.errorMessage {
                Text(message).memosFont(11).foregroundStyle(MemosTheme.fog).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(.horizontal, 10).padding(.vertical, 11).frame(minHeight: 75)
            .background(MemosTheme.coal, in: shape).overlay(shape.strokeBorder(MemosTheme.rim))
    }
}
