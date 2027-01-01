import SwiftUI
import WebKit

@MainActor
final class KaneoWebController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published private(set) var progress: Double = 0
    @Published private(set) var loading = false
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var loadError: String?
    @Published private(set) var currentURL: URL?
    @Published private(set) var webView: WKWebView?
    private(set) var loadedBaseURL: String?
    private var observations = [NSKeyValueObservation]()
    private var failedURL: URL?

    var hasCreatedWebView: Bool { webView != nil }

    func ensureLoaded(urlString: String) {
        guard loadedBaseURL != urlString, let url = URL(string: urlString) else { return }
        if hasCreatedWebView { reset() }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        webView = view
        loadedBaseURL = urlString
        // WebKit 在主线程更新这些属性，观察令牌释放时自动注销。
        observations = [
            view.observe(\.estimatedProgress) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.progress = view.estimatedProgress }
            },
            view.observe(\.isLoading) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.loading = view.isLoading }
            },
            view.observe(\.canGoBack) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.canGoBack = view.canGoBack }
            },
            view.observe(\.canGoForward) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.canGoForward = view.canGoForward }
            },
            view.observe(\.url) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.currentURL = view.url }
            }
        ]
        view.load(URLRequest(url: url))
    }

    func reset() {
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView?.stopLoading()
        webView = nil
        loadedBaseURL = nil
        currentURL = nil
        failedURL = nil
        loadError = nil
        progress = 0
        loading = false
        canGoBack = false
        canGoForward = false
    }

    func reload() {
        loadError = nil
        if webView?.url != nil {
            failedURL = nil
            webView?.reload()
        } else if let target = failedURL ?? loadedBaseURL.flatMap(URL.init(string:)) {
            webView?.load(URLRequest(url: target))
        }
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        failedURL = nil
        loadError = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showFailure(error as NSError)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showFailure(error as NSError)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        reload()
    }

    private func showFailure(_ error: NSError) {
        if error.domain == NSURLErrorDomain && error.code == URLError.cancelled.rawValue { return }
        if error.domain == "WebKitErrorDomain" && error.code == 102 { return }
        failedURL = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? currentURL ?? loadedBaseURL.flatMap(URL.init(string:))
        loadError = "请检查网络或确认 Kaneo 服务在线"
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        switch navigationAction.request.url?.scheme?.lowercased() {
        case "http", "https", "about": return .allow
        default: return .cancel
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { return nil }
        let currentHost = (webView.url?.host ?? loadedBaseURL.flatMap(URL.init(string:))?.host)?.lowercased()
        if let currentHost, url.host?.lowercased() == currentHost {
            webView.load(navigationAction.request)
        } else {
            UIApplication.shared.open(url)
        }
        return nil
    }
}

struct KaneoBoardView: View {
    @ObservedObject var kaneo: KaneoWebController
    @Environment(\.openURL) private var openURL
    let baseURL: URL

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let webView = kaneo.webView {
                KaneoWebViewRepresentable(webView: webView).id(ObjectIdentifier(webView))
                    .opacity(kaneo.loadError == nil ? 1 : 0)
                    .allowsHitTesting(kaneo.loadError == nil)
                    .accessibilityHidden(kaneo.loadError != nil)
            }
            if let error = kaneo.loadError {
                IOSTheme.page.ignoresSafeArea()
                failureCard(error)
            }
            if kaneo.loading && kaneo.progress > 0 && kaneo.progress < 1 {
                GeometryReader { bounds in
                    IOSTheme.ink.opacity(0.65).frame(width: bounds.size.width * kaneo.progress)
                }.frame(height: 2).allowsHitTesting(false)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func failureCard(_ error: String) -> some View {
        VStack(spacing: 0) {
            Image(systemName: "wifi.slash").font(.system(size: 38, weight: .light))
                .foregroundStyle(IOSTheme.wave).frame(height: 42).padding(.bottom, 21)
            Text("无法加载看板页面").font(.system(size: 17, weight: .semibold)).padding(.bottom, 7)
            Text(error).memosFont(13.5).foregroundStyle(IOSTheme.secondary).multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button(action: kaneo.reload) {
                    Text("重新加载").frame(maxWidth: .infinity, minHeight: 40)
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(IOSTheme.track))
                        .contentShape(Rectangle())
                }
                Button { openURL(kaneo.currentURL ?? baseURL) } label: {
                    Text("用 Safari 打开").foregroundStyle(.white).frame(maxWidth: .infinity, minHeight: 40)
                        .background(.black, in: RoundedRectangle(cornerRadius: 8))
                }
            }.font(.system(size: 14, weight: .medium)).padding(.top, 30)
        }.padding(.horizontal, 6).padding(.top, 46).padding(.bottom, 30)
            .memoCard(vertical: 0).padding(.horizontal, 14).padding(.top, 38)
    }
}

private struct KaneoWebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
