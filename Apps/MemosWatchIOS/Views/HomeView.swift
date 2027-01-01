import MemosWatchCore
import SwiftUI

private enum HomeTab { case memos, kaneo }

struct HomeView: View {
    @EnvironmentObject private var phone: PhoneConnectivityManager
    @EnvironmentObject private var recorder: PhoneAudioRecorder
    let player: PhoneAudioPlayer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tab = HomeTab.memos
    @State private var showingSettings = false
    // 仅让看板和工具栏订阅网页进度，首页持有同一个控制器。
    @State private var kaneo = KaneoWebController()
    @State private var draft = ""
    @State private var voiceTags = [String]()
    @State private var saving = false
    @State private var showingTags = false
    @FocusState private var editing: Bool

    private var kaneoURL: String? { AppConfig.validatedKaneoURL(phone.config.kaneoURL) }
    private var selected: [String] { AppConfig.tags(RecordingItem.inlineTags(in: draft)) }
    private var expanded: Bool { recorder.state != .idle && recorder.state != .preparing }
    private var blank: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            navigation
            ZStack {
                memos.opacity(tab == .memos ? 1 : 0)
                    .allowsHitTesting(tab == .memos).accessibilityHidden(tab != .memos)
                if let kaneoURL, let url = URL(string: kaneoURL),
                   tab == .kaneo || (phone.config.keepKaneoAlive && kaneo.hasCreatedWebView) {
                    KaneoBoardView(kaneo: kaneo, baseURL: url)
                        .opacity(tab == .kaneo ? 1 : 0)
                        .allowsHitTesting(tab == .kaneo).accessibilityHidden(tab != .kaneo)
                }
            }
        }
        .background(IOSTheme.page.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(isPresented: $showingSettings) { SettingsView() }
        .onChange(of: kaneoURL, initial: true) { _, url in
            if let url, tab == .kaneo {
                kaneo.ensureLoaded(urlString: url)
            } else if kaneo.hasCreatedWebView && url != kaneo.loadedBaseURL {
                tab = .memos
                kaneo.reset()
            }
        }
        .onChange(of: phone.config.keepKaneoAlive, initial: true) { _, keep in
            if !keep && tab == .memos && kaneo.hasCreatedWebView { kaneo.reset() }
        }
        .onChange(of: recorder.state, initial: true) { _, state in
            if state != .idle && tab == .kaneo { showMemos() }
        }
    }

    private var memos: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                MemoCards(items: phone.items, player: player).equatable()
            }.padding(.horizontal, 14).padding(.vertical, 10)
        }
        .overlay {
            if phone.items.isEmpty {
                Text("还没有闪记").memosFont(14).foregroundStyle(IOSTheme.secondary)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await phone.refreshTranscriptions() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            composer.overlay(alignment: .top) {
                NoticeToast().alignmentGuide(.top) { $0[.bottom] }
            }
        }
    }

    private func showMemos() {
        kaneo.webView?.endEditing(true)
        tab = .memos
        if !phone.config.keepKaneoAlive { kaneo.reset() }
    }

    private var navigation: some View {
        HStack(spacing: 0) {
            if let kaneoURL {
                HStack(spacing: 18) {
                    tabButton("Memos", .memos, action: showMemos)
                    tabButton("Kaneo", .kaneo) {
                        editing = false
                        kaneo.ensureLoaded(urlString: kaneoURL)
                        tab = .kaneo
                    }
                }
            } else {
                Text("memos").font(.system(size: 22, weight: .semibold)).tracking(-0.75).foregroundStyle(.black)
            }
            Spacer()
            if tab == .kaneo, let kaneoURL, let url = URL(string: kaneoURL) {
                KaneoActions(kaneo: kaneo, baseURL: url, showingSettings: $showingSettings)
            } else {
                memosActions
            }
        }.font(.system(size: 20)).foregroundStyle(IOSTheme.navigation)
            .padding(.leading, 20).padding(.trailing, 8).frame(height: 50)
            .disabled(recorder.state != .idle || saving)
    }

    private func tabButton(_ title: String, _ target: HomeTab, action: @escaping () -> Void) -> some View {
        let active = tab == target
        return Button(action: action) {
            Text(title).font(.system(size: active ? 22 : 19, weight: active ? .semibold : .regular))
                .tracking(active ? -0.75 : 0).foregroundStyle(active ? .black : IOSTheme.secondary)
                .frame(height: 44).contentShape(Rectangle())
        }.accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder private var memosActions: some View {
        NavigationLink { OutboxView(player: player) } label: {
            Image(systemName: "list.bullet.rectangle").frame(width: 44, height: 44).contentShape(Rectangle())
                .overlay {
                    if !phone.receiving.isEmpty || phone.items.contains(where: { $0.status == .failed }) {
                        Circle().fill(IOSTheme.navigation).frame(width: 5, height: 5)
                            .padding(1.5).background(IOSTheme.page, in: Circle()).offset(x: 11, y: -9)
                    }
                }
        }.accessibilityLabel("同步队列")
        Button { showingSettings = true } label: {
            Image(systemName: "gearshape").frame(width: 44, height: 44).contentShape(Rectangle())
        }.accessibilityLabel("设置")
    }

    private var composer: some View {
        VStack(spacing: 0) {
            if let message = recorder.failure {
                HStack {
                    Text(message).foregroundStyle(IOSTheme.error)
                    if recorder.denied {
                        Link("打开设置", destination: URL(string: UIApplication.openSettingsURLString)!)
                            .foregroundStyle(IOSTheme.action).fixedSize()
                    }
                }.memosFont(12).padding(.horizontal, 20).padding(.top, 12)
            }
            if expanded {
                VoicePanel(tags: voiceTags)
            } else {
                VStack(spacing: 8) {
                    if showingTags { quickTags }
                    TextField("", text: $draft, prompt: Text("现在的想法是…").foregroundColor(IOSTheme.placeholder),
                              axis: .vertical)
                        .memosFont(16).lineSpacing(4).lineLimit(1...5).focused($editing)
                        .tint(IOSTheme.ink).padding(.horizontal, 20)
                    tools
                }.padding(.top, 16).padding(.bottom, 6).disabled(saving || recorder.state != .idle)
            }
        }
        .frame(maxWidth: .infinity)
        .background(.white, ignoresSafeAreaEdges: .bottom)
        .overlay(alignment: .top) { IOSTheme.edge.frame(height: 0.5) }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: expanded)
    }

    private var tools: some View {
        HStack(spacing: 0) {
            Button { showingTags.toggle() } label: {
                Image(systemName: "number").frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityLabel(showingTags ? "收起快捷标签" : "展开快捷标签")
            Button {
                editing = false
                voiceTags = selected.isEmpty ? [phone.config.defaultTag] : selected
                Task { await recorder.start(player: player) }
            } label: {
                Image(systemName: "mic").frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("录制语音")
            Spacer()
            Button("发送") {
                saving = true
                Task {
                    defer { saving = false }
                    do {
                        try await phone.sendText(content: draft, selectedTag: selected.first)
                        draft = ""
                        showingTags = false
                        recorder.failure = nil
                    } catch { recorder.failure = "保存失败：\(error.localizedDescription)" }
                }
            }.buttonStyle(PrimaryStyle(width: 70, height: 36)).disabled(blank)
        }.font(.system(size: 20)).foregroundStyle(IOSTheme.action)
            .padding(.leading, 8).padding(.trailing, 20)
    }

    private var quickTags: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(AppConfig.tags([phone.config.defaultTag] + phone.config.quickTags), id: \.self) { tag in
                    let on = selected.contains(tag)
                    Button {
                        if on {
                            draft = RecordingItem.removingTag(tag, from: draft)
                        } else {
                            if draft.last?.isWhitespace == false { draft += " " }
                            draft += "#\(tag) "
                        }
                        editing = true
                    } label: {
                        Text("#" + tag).tagStyle()
                    }.accessibilityAddTraits(on ? .isSelected : [])
                }
            }.padding(.horizontal, 20)
        }
    }
}

private struct KaneoActions: View {
    @ObservedObject var kaneo: KaneoWebController
    let baseURL: URL
    @Binding var showingSettings: Bool
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button(action: kaneo.reload) {
            Image(systemName: "arrow.clockwise").frame(width: 44, height: 44).contentShape(Rectangle())
        }.accessibilityLabel("刷新")
        Menu {
            Button("后退", systemImage: "chevron.backward", action: kaneo.goBack).disabled(!kaneo.canGoBack)
            Button("前进", systemImage: "chevron.forward", action: kaneo.goForward).disabled(!kaneo.canGoForward)
            Button("在 Safari 中打开", systemImage: "safari") { openURL(kaneo.currentURL ?? baseURL) }
            Button("设置", systemImage: "gearshape") { showingSettings = true }
        } label: {
            Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
        }.accessibilityLabel("更多")
    }
}

struct NoticeToast: View {
    @EnvironmentObject private var phone: PhoneConnectivityManager

    var body: some View {
        if let toast = phone.toast, !toast.message.isEmpty {
            Text(toast.message).memosFont(12.5).foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.vertical, 7).padding(.horizontal, 14)
                .background(IOSTheme.ink.opacity(0.9), in: Capsule())
                .padding(.horizontal, 16).padding(.bottom, 12)
                .allowsHitTesting(false)
                .task(id: toast.id) {
                    do {
                        try await Task.sleep(for: .milliseconds(1800))
                        if phone.toast?.id == toast.id { phone.toast = nil }
                    } catch is CancellationError { return }
                    catch { phone.failure = error.localizedDescription }
                }
        }
    }
}

private struct VoicePanel: View {
    @EnvironmentObject private var phone: PhoneConnectivityManager
    @EnvironmentObject private var recorder: PhoneAudioRecorder
    @State private var confirmDiscard = false
    let tags: [String]
    private var paused: Bool { recorder.state != .recording }

    var body: some View {
        VStack(spacing: 20) {
            HStack(spacing: 8) {
                TagStrip(tags: tags)
                HStack(spacing: 6) {
                    Circle().fill(IOSTheme.dot).frame(width: 6, height: 6)
                    Text(paused ? "已暂停" : "录音中").memosFont(13).foregroundStyle(IOSTheme.secondary)
                }.fixedSize()
            }
            Text(MemosTheme.time(recorder.elapsed)).font(.system(size: 50, weight: .medium))
                .monospacedDigit().tracking(-1).lineLimit(1).minimumScaleFactor(0.6)
            waveform
            ZStack {
                HStack(spacing: 0) {
                    Button { confirmDiscard = true } label: {
                        Text("取消").font(.system(size: 15)).foregroundStyle(IOSTheme.action)
                            .frame(minWidth: 44, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                    }
                    Spacer()
                    Button(recorder.state == .saving ? "保存中" : "完成发送") {
                        Task { await recorder.finish(using: phone, tags: tags) }
                    }.buttonStyle(PrimaryStyle(width: 92, height: 38))
                }
                if recorder.state != .saveFailed {
                    Button {
                        if paused { recorder.resume() } else { recorder.pause() }
                    } label: {
                        Image(systemName: paused ? "play.fill" : "pause.fill")
                            .foregroundStyle(IOSTheme.ink).frame(width: 48, height: 48)
                            .background(IOSTheme.disabled, in: Circle())
                    }.accessibilityLabel(paused ? "继续" : "暂停")
                }
            }.disabled(recorder.state == .saving)
        }
        .padding(.horizontal, 20).padding(.top, 22).padding(.bottom, 12)
        .confirmationDialog("放弃本次录音？", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("放弃录音", role: .destructive) { recorder.cancel() }
        }
    }

    private var waveform: some View {
        let samples = Array(recorder.window.suffix(35))
        return Canvas { context, size in
            for i in 0..<35 {
                let index = i + samples.count - 35
                let level = index < 0 ? 0 : samples[index]
                let height = 3 + 31 * min(1, level)
                let x = (size.width - 1.5) * CGFloat(i) / 34
                let rect = CGRect(x: x, y: (size.height - height) / 2, width: 1.5, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 0.75), with: .color(IOSTheme.wave))
            }
        }.frame(width: 240, height: 34).accessibilityHidden(true)
    }
}
