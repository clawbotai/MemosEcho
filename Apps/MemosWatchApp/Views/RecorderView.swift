import MemosWatchCore
import SwiftUI

struct RecorderView: View {
    @EnvironmentObject private var watch: WatchConnectivityManager
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @StateObject private var recorder = WatchAudioRecorder()
    @State private var showQueue = false
    @State private var autoStart = false
    @State private var discard = false

    var body: some View {
        NavigationStack {
            Group {
                switch recorder.state {
                case .idle: idle
                case .starting: ProgressView("准备录音")
                case .saving: ProgressView("保存中")
                case .saveFailed:
                    VStack {
                        Button("重新保存") { Task { await recorder.persist(using: watch) } }
                            .buttonStyle(SendStyle())
                        Button("取消", role: .destructive) { discard = true }
                    }
                case .recording, .paused: recording
                case .confirming: confirmation
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
            .background(MemosTheme.black.ignoresSafeArea())
            .buttonStyle(.plain)
            .navigationDestination(isPresented: $showQueue) { WatchOutboxView() }
        }
        .onOpenURL { url in
            guard url.scheme == "memoswatch", url.host == "record" else { return }
            showQueue = false
            autoStart = watch.config.autoRecordFromWidget && recorder.state == .idle
            handlePhase()
        }
        .onChange(of: phase, initial: true) { handlePhase() }
        .confirmationDialog("放弃本次录音？", isPresented: $discard, titleVisibility: .visible) {
            Button("放弃录音", role: .destructive) { recorder.cancel() }
        }
        .alert("录音与同步", isPresented: Binding(get: {
            recorder.failure != nil || watch.failure != nil
        }, set: { if !$0 { recorder.failure = nil; watch.failure = nil } })) {
            Button("好") {}
        } message: { Text(recorder.failure ?? watch.failure ?? "") }
    }

    private var idle: some View {
        let count = watch.items.filter { !$0.status.completed }.count
        return VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text("#" + watch.config.defaultTag).memosFont(13, .medium)
                    .foregroundStyle(MemosTheme.glow).lineLimit(1)
                Spacer(minLength: 0)
                Button { showQueue = true } label: {
                    Label("\(count)", systemImage: "icloud.and.arrow.up")
                        .memosFont(12, .medium).pill(MemosTheme.coal, .white, height: 25, inset: 8)
                        .overlay(Capsule().strokeBorder(MemosTheme.rim))
                }.accessibilityLabel("本地队列，\(count) 条待传")
            }.padding(.horizontal, 13)
            Spacer(minLength: 0)
            Button { Task { await recorder.start() } } label: {
                HStack(spacing: 7) {
                    ForEach(0..<3) { index in
                        Capsule().fill(.white).frame(width: 8, height: index == 1 ? 49 : 27)
                    }
                }
                .frame(width: 100, height: 100)
                .background(MemosTheme.gradient, in: Circle())
                .overlay(Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.45), .clear],
                                                              startPoint: .top, endPoint: .center), lineWidth: 1))
                .shadow(color: MemosTheme.jade.opacity(0.30), radius: 28)
                .contentShape(Circle())
            }.background { Rings(animated: !reduceMotion && phase == .active) }
                .accessibilityLabel("开始录音")
            Spacer(minLength: 0)
            Text("轻点开始").memosFont(13, .medium).foregroundStyle(MemosTheme.fog)
                .frame(minHeight: 18).padding(.bottom, 18)
        }
    }

    private var recording: some View {
        let paused = recorder.state == .paused
        let levels = recorder.recentLevels
        return VStack(spacing: 0) {
            HStack(spacing: 5) {
                RecordLight(paused: paused)
                Text(paused ? "已暂停" : "录音中").memosFont(13, .medium)
            }.frame(maxWidth: .infinity, minHeight: 32)
                .overlay(alignment: .leading) {
                    Button { discard = true } label: {
                        Image(systemName: "xmark").memosFont(15, .medium).frame(width: 32, height: 32)
                            .background(MemosTheme.coal, in: Circle())
                    }.padding(.leading, 10).accessibilityLabel("取消录音")
                }
            Text(MemosTheme.time(recorder.elapsed)).memosFont(46, .medium, rounded: true)
                .monospacedDigit().tracking(-1.5).lineLimit(1).minimumScaleFactor(0.55)
                .frame(maxHeight: 53)
            HStack(spacing: 5) {
                ForEach(0..<7) { index in
                    let distance = abs(3 - index)
                    let level = levels.indices.contains(distance) ? levels[distance] : recorder.level
                    let peak: CGFloat = [46, 34, 24, 12][distance]
                    let color = distance == 0 ? MemosTheme.coral : distance == 1 ? MemosTheme.glow : MemosTheme.jade
                    Capsule().fill(paused ? MemosTheme.amber : color)
                        .frame(width: 6, height: peak * CGFloat(0.22 + 0.78 * level))
                }
            }.frame(maxHeight: 48).accessibilityHidden(true)
            Spacer(minLength: 2)
            HStack(spacing: 20) {
                Button { recorder.togglePause() } label: {
                    Image(systemName: paused ? "play.fill" : "pause.fill")
                        .frame(width: 56, height: 56).background(MemosTheme.pause, in: Circle())
                }.accessibilityLabel(paused ? "继续" : "暂停")
                Button { Task { await recorder.stop(using: watch) } } label: {
                    Image(systemName: "checkmark")
                        .frame(width: 56, height: 56).background(MemosTheme.gradient, in: Circle())
                }.accessibilityLabel("完成保存")
            }.memosFont(23, .bold).padding(.bottom, 12)
        }
    }

    private var confirmation: some View {
        VStack(spacing: 0) {
            Text("已录 \(MemosTheme.time(recorder.elapsed)) · 本地已存")
                .monospacedDigit().memosFont(12, .medium).foregroundStyle(MemosTheme.glow)
                .lineLimit(1).minimumScaleFactor(0.75).frame(minHeight: 20)
            Spacer(minLength: 3)
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible())], spacing: 7) {
                    ForEach(AppConfig.tags([watch.config.defaultTag] + watch.config.quickTags), id: \.self) { tag in
                        let selected = tag == recorder.tag
                        Button { recorder.tag = tag } label: {
                            Text("#" + tag).memosFont(14, .medium).tracking(-0.35)
                                .lineLimit(2).minimumScaleFactor(0.75).padding(.horizontal, 3)
                                .frame(maxWidth: .infinity, minHeight: 43)
                                .background(selected ? (contrast == .increased ? MemosTheme.leaf : MemosTheme.jade)
                                            : MemosTheme.coal, in: Capsule())
                                .overlay(Capsule().strokeBorder(MemosTheme.rim))
                        }.accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }.padding(.horizontal, 6)
            }.frame(maxHeight: 93)
            Spacer(minLength: 4)
            Button { Task { await recorder.confirm(using: watch) } } label: {
                Text("发送至 memos").frame(maxWidth: .infinity)
            }.buttonStyle(SendStyle(height: 46)).padding(.horizontal, 11).padding(.bottom, 20)
        }
    }

    private func handlePhase() {
        recorder.sceneChanged(phase)
        if phase == .active, autoStart {
            autoStart = false
            Task { await recorder.start() }
        }
    }
}

private struct Rings: View {
    let animated: Bool
    @State private var expanded = false
    var body: some View {
        ZStack {
            Circle().stroke(MemosTheme.light.opacity(0.26)).frame(width: 134, height: 134)
            Circle().stroke(MemosTheme.light.opacity(0.49)).frame(width: 118, height: 118)
        }.scaleEffect(expanded ? 1.035 : 1)
            .onChange(of: animated, initial: true) { _, active in
                withAnimation(active ? .easeInOut(duration: 1.4).repeatForever() : nil) { expanded = active }
            }.accessibilityHidden(true).allowsHitTesting(false)
    }
}
