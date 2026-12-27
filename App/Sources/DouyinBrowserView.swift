import SwiftUI
import WebKit
import AVFoundation
import AVKit

enum BrowsePlatform: String, CaseIterable, Identifiable {
    case douyin = "Douyin"
    case bilibili = "Bili Trung"
    var id: String { rawValue }
}

struct DouyinQueueItem: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let title: String
    let durationSeconds: Double

    var formattedDuration: String {
        let total = Int(max(0, durationSeconds))
        let m = total / 60
        let s = total % 60
        return String(format: "%02d:%02d", m, s)
    }
}

struct DouyinTopicChip: Identifiable {
    let id = UUID()
    let label: String
    let zhQuery: String
}

enum DouyinSearchStyle: String, CaseIterable, Identifiable {
    case chibiShadiao = "Kiểu Hàn Beta (2D)"
    case manhua2D = "Truyện 2D (Manhua)"
    case anime3D = "Hoạt Hình 3D"
    case rawFree = "Tìm Tự Do"

    var id: String { rawValue }

    var zhSuffix: String {
        switch self {
        case .chibiShadiao: return "沙雕动画"
        case .manhua2D: return "动态漫画 漫剧"
        case .anime3D: return "国漫3D 动漫解说"
        case .rawFree: return ""
        }
    }

    var shortLabel: String {
        switch self {
        case .chibiShadiao: return "Kiểu Hàn Beta"
        case .manhua2D: return "Truyện 2D"
        case .anime3D: return "3D Trung"
        case .rawFree: return "Tự Do"
        }
    }
}

final class DouyinWebController: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    @Published var currentPageURL: String
    @Published var detectedVideoURL: String = ""
    @Published var detectedTitle: String = ""
    @Published var canGoBack: Bool = false
    @Published var isLoading: Bool = false

    weak var webView: WKWebView?

    init(initialURL: String = "https://www.douyin.com/search/%E6%B2%99%E9%9B%95%E5%8A%A8%E7%94%BB?type=video") {
        self.currentPageURL = initialURL
        super.init()
    }

    func loadURL(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        webView?.load(URLRequest(url: url))
    }

    func goBack() {
        webView?.goBack()
    }

    func reload() {
        webView?.reload()
    }

    func fetchCookieHeader(for urlString: String) async -> String {
        guard let wv = webView, let targetHost = URL(string: urlString)?.host?.lowercased() else { return "" }
        return await withCheckedContinuation { cont in
            DispatchQueue.main.async {
                wv.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                    let matched = cookies.filter { c in
                        let dom = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                        return targetHost.hasSuffix(dom) || dom.contains("douyin") || dom.contains("bilibili")
                    }
                    let header = matched.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                    cont.resume(returning: header)
                }
            }
        }
    }

    func scanActiveVideoNow() {
        let js = """
        (function() {
            var vids = Array.from(document.querySelectorAll('video'));
            var best = null;
            for (var i = 0; i < vids.length; i++) {
                var v = vids[i];
                var s = v.currentSrc || v.src || (v.querySelector('source') ? v.querySelector('source').src : '');
                if (s && s.indexOf('http') === 0) {
                    if (!v.paused) { best = s; break; }
                    if (!best) best = s;
                }
            }
            if (best && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.videoSniffer) {
                window.webkit.messageHandlers.videoSniffer.postMessage({
                    videoUrl: best,
                    title: document.title || '',
                    pageUrl: window.location.href || ''
                });
            }
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "videoSniffer",
              let dict = message.body as? [String: Any] else { return }
        DispatchQueue.main.async {
            if let vUrl = dict["videoUrl"] as? String, vUrl.hasPrefix("http") {
                self.detectedVideoURL = vUrl
            }
            if let t = dict["title"] as? String, !t.isEmpty {
                self.detectedTitle = t
            }
            if let p = dict["pageUrl"] as? String, !p.isEmpty {
                self.currentPageURL = p
            }
        }
    }

    private func isBlockedAppRedirectURL(_ url: URL) -> Bool {
        let scheme = (url.scheme ?? "").lowercased()
        if scheme != "http" && scheme != "https" && scheme != "about" && scheme != "blob" && scheme != "data" {
            return true
        }
        let host = (url.host ?? "").lowercased()
        let full = url.absoluteString.lowercased()
        let blockedHosts = [
            "apps.apple.com",
            "itunes.apple.com",
            "d.bilibili.com",
            "app.bilibili.com",
            "dl.hdslb.com",
            "ulink.bilibili.com",
            "z.douyin.com",
            "d.douyin.com",
            "apps.douyin.com"
        ]
        if blockedHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return true
        }
        if host.contains("bilibili.com") || host.contains("b23.tv") {
            let badTokens = [
                "/download",
                "app-download",
                "callapp",
                "openapp",
                "wakeup",
                "blackboard/download",
                "blackboard/activity-app",
                "h5/download",
                "app.html"
            ]
            if badTokens.contains(where: { full.contains($0) }) {
                return true
            }
        }
        return false
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        // 1. Block all custom schemes (bilibili://, snssdk1128://, itms-apps://) & App Store / Bilibili download redirects
        if isBlockedAppRedirectURL(url) {
            decisionHandler(.cancel)
            return
        }
        // 2. Intercept user-tapped links & target=_blank so iOS Universal Links NEVER jump out to Bilibili/Douyin app
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
            decisionHandler(.cancel)
            return
        }
        if navigationAction.navigationType == .linkActivated,
           let host = url.host?.lowercased(),
           (host.contains("bilibili.com") || host.contains("b23.tv") || host.contains("douyin.com")) {
            webView.load(URLRequest(url: url))
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url, !isBlockedAppRedirectURL(url) {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        DispatchQueue.main.async {
            self.isLoading = true
            self.canGoBack = webView.canGoBack
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        DispatchQueue.main.async {
            self.isLoading = false
            self.canGoBack = webView.canGoBack
            if let u = webView.url?.absoluteString {
                self.currentPageURL = u
                if u.contains("so.douyin.com") && !u.contains("tab=video") {
                    let clickVideoTabJS = """
                    (function() {
                        if (window.__cuaClickedVideoTab) return;
                        var els = Array.from(document.querySelectorAll('a, div, span, li'));
                        for (var i = 0; i < els.length; i++) {
                            var t = (els[i].innerText || '').trim();
                            if (t === '视频' && els[i].getBoundingClientRect().top > 40 && els[i].getBoundingClientRect().top < 220) {
                                window.__cuaClickedVideoTab = true;
                                els[i].click();
                                break;
                            }
                        }
                    })();
                    """
                    webView.evaluateJavaScript(clickVideoTabJS, completionHandler: nil)
                }
            }
            self.scanActiveVideoNow()
        }
    }
}

struct DouyinWebViewRepresentable: UIViewRepresentable {
    @ObservedObject var controller: DouyinWebController

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let snifferJS = """
        (function() {
            function report(url) {
                if (!url || typeof url !== 'string') return;
                if (url.indexOf('http') !== 0) return;
                if (url.indexOf('douyinvod') !== -1 || url.indexOf('zjcdn') !== -1 || url.indexOf('amemv') !== -1 || url.indexOf('bytecdn') !== -1 || url.indexOf('toutiaovod') !== -1 || url.indexOf('bilivideo') !== -1 || url.indexOf('akamaized') !== -1 || url.indexOf('upos-') !== -1 || url.indexOf('.mp4') !== -1 || url.indexOf('video_id=') !== -1) {
                    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.videoSniffer) {
                        window.webkit.messageHandlers.videoSniffer.postMessage({
                            videoUrl: url,
                            title: document.title || '',
                            pageUrl: window.location.href || ''
                        });
                    }
                }
            }
            setInterval(function() {
                var vids = document.querySelectorAll('video');
                for (var i = 0; i < vids.length; i++) {
                    var v = vids[i];
                    var s = v.currentSrc || v.src || (v.querySelector('source') ? v.querySelector('source').src : '');
                    if (s && s.indexOf('http') === 0) {
                        if (!v.paused || vids.length === 1) {
                            report(s);
                            break;
                        }
                    }
                }
            }, 1200);
        })();
        """
        let antiJumpJS = """
        (function() {
            var badPatterns = ['bilibili://', 'snssdk', 'itms-apps', 'apps.apple.com', 'itunes.apple.com', 'd.bilibili.com', 'app.bilibili.com', 'dl.hdslb.com', 'ulink.bilibili.com', '/download', 'callapp', 'openapp'];
            function isBadUrl(u) {
                if (!u || typeof u !== 'string') return false;
                var l = u.toLowerCase();
                for (var i = 0; i < badPatterns.length; i++) {
                    if (l.indexOf(badPatterns[i]) !== -1) return true;
                }
                return false;
            }
            // Block window.open to App Store / Bilibili download
            var origOpen = window.open;
            window.open = function(url) {
                if (isBadUrl(url)) return null;
                if (url && typeof url === 'string' && url.indexOf('http') === 0) {
                    window.location.href = url;
                    return null;
                }
                return origOpen ? origOpen.apply(window, arguments) : null;
            };
            // Block hidden iframe scheme wakeups (bilibili://)
            var origAppend = Node.prototype.appendChild;
            Node.prototype.appendChild = function(el) {
                try {
                    if (el && el.tagName === 'IFRAME' && isBadUrl(el.src || el.getAttribute('src'))) {
                        return el;
                    }
                } catch (e) {}
                return origAppend.apply(this, arguments);
            };
            // On Bilibili mobile: hide "Mở App / Tải ứng dụng" banners & keep recommended video taps inside web
            if (location.hostname.indexOf('bilibili.com') !== -1) {
                var style = document.createElement('style');
                style.textContent = [
                    '.m-nav-openapp, .m-float-openapp, .open-app-btn, .launch-app-btn, .bili-open-app, .download-app-bar, .open-app-dialog { display: none !important; pointer-events: none !important; }'
                ].join(' ');
                (document.head || document.documentElement).appendChild(style);

                document.addEventListener('click', function(e) {
                    var el = e.target;
                    var bvFound = null;
                    var isAppPrompt = false;
                    var depth = 0;
                    while (el && depth < 7) {
                        var href = (el.getAttribute && (el.getAttribute('href') || el.getAttribute('data-url') || el.getAttribute('data-href'))) || '';
                        if (isBadUrl(href)) {
                            isAppPrompt = true;
                            break;
                        }
                        var m = href.match(/(BV[0-9A-Za-z]{8,14})/);
                        if (m && !bvFound) bvFound = m[1];
                        var cls = (el.className && typeof el.className === 'string') ? el.className.toLowerCase() : '';
                        var txt = (el.innerText || '').trim();
                        if (txt === 'Tải ứng dụng' || txt === 'Mở trong ứng dụng' || txt === 'Tải ứng dụng Bilibili' || txt === '打开App' || txt === '下载App' || txt === '打开App观看' || txt.indexOf('Mở App') === 0 || txt.indexOf('Tải về') === 0 || cls.indexOf('m-nav-openapp') !== -1 || cls.indexOf('m-float-openapp') !== -1 || cls.indexOf('open-app-btn') !== -1) {
                            isAppPrompt = true;
                            break;
                        }
                        el = el.parentElement;
                        depth++;
                    }
                    if (isAppPrompt) {
                        e.preventDefault();
                        e.stopImmediatePropagation();
                        return false;
                    }
                    if (bvFound) {
                        e.preventDefault();
                        e.stopImmediatePropagation();
                        window.location.href = 'https://m.bilibili.com/video/' + bvFound;
                        return false;
                    }
                }, true);
            }
        })();
        """
        let antiJumpScript = WKUserScript(source: antiJumpJS, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        config.userContentController.addUserScript(antiJumpScript)

        let script = WKUserScript(source: snifferJS, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
        config.userContentController.addUserScript(script)
        config.userContentController.add(controller, name: "videoSniffer")

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = controller
        wv.uiDelegate = controller
        wv.allowsBackForwardNavigationGestures = true
        wv.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
        controller.webView = wv

        if let initialURL = URL(string: controller.currentPageURL) {
            wv.load(URLRequest(url: initialURL))
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct DouyinBrowserView: View {
    @EnvironmentObject var storage: FileStorageManager
    @StateObject private var douyinWeb = DouyinWebController(initialURL: "https://www.douyin.com/search/%E6%B2%99%E9%9B%95%E5%8A%A8%E7%94%BB?type=video")
    @StateObject private var biliWeb = DouyinWebController(initialURL: "https://m.bilibili.com/search?keyword=%E6%B2%99%E9%9B%95%E5%8A%A8%E7%94%BB%20%E5%90%88%E9%9B%86")

    private var web: DouyinWebController {
        platform == .douyin ? douyinWeb : biliWeb
    }

    @State private var platform: BrowsePlatform = .douyin
    @State private var searchText: String = ""
    @State private var selectedStyle: DouyinSearchStyle = .chibiShadiao
    @State private var lastBuiltZhQuery: String = ""
    @State private var showNativePreviewPlayer: Bool = false
    @State private var nativePreviewPlayer: AVPlayer? = nil
    @State private var nativePreviewTitle: String = ""
    @State private var isLoadingPreviewPlayer: Bool = false
    @State private var isTranslatingSearch: Bool = false
    @State private var isDownloading: Bool = false
    @State private var downloadMessage: String = ""
    @State private var queue: [DouyinQueueItem] = []
    @State private var showQueueSheet: Bool = false
    @State private var showPasteLinkAlert: Bool = false
    @State private var pastedDouyinLink: String = ""
    @State private var isMerging: Bool = false
    @State private var mergeProgressText: String = ""

    private let topics: [DouyinTopicChip] = [
        DouyinTopicChip(label: "Hàn Bối Tháp / Chibi", zhQuery: "沙雕动画 合集"),
        DouyinTopicChip(label: "Cổ Chân Nhân / Phương Nguyên", zhQuery: "蛊真人 方源 动画"),
        DouyinTopicChip(label: "Học Đường Tình Yêu", zhQuery: "沙雕动画 校园 恋爱 甜宠"),
        DouyinTopicChip(label: "Ký Túc Xá Sinh Tồn", zhQuery: "沙雕动画 宿舍 生存"),
        DouyinTopicChip(label: "Quy Tắc Quái Đàm", zhQuery: "沙雕动画 规则怪谈 合集"),
        DouyinTopicChip(label: "Sơn Hải Kinh", zhQuery: "山海经 沙雕动画 合集"),
        DouyinTopicChip(label: "Mạt Thế / Xuyên Không", zhQuery: "沙雕动画 末世 重生"),
        DouyinTopicChip(label: "Truyện 2D Ngôn Tình", zhQuery: "动态漫画 校园 恋爱"),
        DouyinTopicChip(label: "Tu Tiên / Hệ Thống", zhQuery: "沙雕动画 修仙 系统")
    ]

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                // Top Sub-Tabs (Douyin | Bili Trung) + Search Bar (Independent Persistent Pages!)
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        ForEach(BrowsePlatform.allCases) { p in
                            let active = (platform == p)
                            Button {
                                platform = p
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: p == .douyin ? "music.note" : "tv.fill")
                                        .font(.caption.weight(.bold))
                                    Text(p.rawValue)
                                        .font(.subheadline.weight(.bold))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(active ? (p == .douyin ? Color.cyan : Color.pink) : Color(UIColor.tertiarySystemBackground))
                                .foregroundColor(active ? (p == .douyin ? .black : .white) : .primary)
                                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        if web.canGoBack {
                            Button {
                                web.goBack()
                            } label: {
                                Image(systemName: "chevron.left")
                                    .font(.headline)
                                    .foregroundColor(platform == .douyin ? .cyan : .pink)
                                    .padding(8)
                                    .background(Color(UIColor.tertiarySystemBackground))
                                    .clipShape(Circle())
                            }
                        }

                        Button {
                            if platform == .douyin {
                                douyinWeb.loadURL("https://www.douyin.com/search/%E6%B2%99%E9%9B%95%E5%8A%A8%E7%94%BB?type=video")
                            } else {
                                biliWeb.loadURL("https://m.bilibili.com/")
                            }
                        } label: {
                            Image(systemName: "house.fill")
                                .font(.subheadline)
                                .foregroundColor(platform == .douyin ? .cyan : .pink)
                                .padding(8)
                                .background(Color(UIColor.tertiarySystemBackground))
                                .clipShape(Circle())
                        }

                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .foregroundColor(.secondary)
                            TextField(platform == .douyin ? "Tìm trên Douyin (gõ tiếng Việt/Trung)..." : "Tìm trên Bili Trung (gõ tiếng Việt/Trung)...", text: $searchText)
                                .font(.subheadline)
                                .submitLabel(.search)
                                .onSubmit { performSearch() }
                            if !searchText.isEmpty {
                                Button {
                                    searchText = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(Color(UIColor.tertiarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                        Button {
                            performSearch()
                        } label: {
                            if isTranslatingSearch {
                                ProgressView().frame(width: 24, height: 24)
                            } else {
                                Text("Tìm")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundColor(platform == .douyin ? .black : .white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(platform == .douyin ? Color.cyan : Color.pink)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        }
                    }

                    // Auto Style Booster (locks Douyin / Bilibili results to sample video genre!)
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.caption2)
                            .foregroundColor(.yellow)
                        Text("Lọc mẫu:")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(DouyinSearchStyle.allCases) { style in
                                    let active = (selectedStyle == style)
                                    Button {
                                        selectedStyle = style
                                        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            performSearch()
                                        }
                                    } label: {
                                        Text(style.shortLabel)
                                            .font(.caption2.weight(.bold))
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 4)
                                            .background(active ? Color.yellow : Color(UIColor.tertiarySystemBackground))
                                            .foregroundColor(active ? .black : .primary)
                                            .clipShape(Capsule())
                                    }
                                }
                            }
                        }
                    }

                    // Preset Chinese Anime / Storytelling Topic Chips
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(topics) { chip in
                                Button {
                                    openPlatformSearch(zhQuery: chip.zhQuery)
                                } label: {
                                    Text(chip.label)
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .background(Color.cyan.opacity(0.16))
                                        .foregroundColor(.cyan)
                                        .clipShape(Capsule())
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(UIColor.secondarySystemBackground))

                // Two Independent Persistent Web Browsers (Douyin & Bili Trung stay alive when switching!)
                ZStack(alignment: .top) {
                    DouyinWebViewRepresentable(controller: douyinWeb)
                        .opacity(platform == .douyin ? 1 : 0)
                        .allowsHitTesting(platform == .douyin)

                    DouyinWebViewRepresentable(controller: biliWeb)
                        .opacity(platform == .bilibili ? 1 : 0)
                        .allowsHitTesting(platform == .bilibili)

                    if web.isLoading {
                        ProgressView()
                            .padding(8)
                            .background(.ultraThinMaterial)
                            .clipShape(Circle())
                            .padding(.top, 10)
                    }
                }

                // Bottom Action Bar: Download Current Video + Paste Share Link + Multi-Video Merge Queue
                VStack(spacing: 6) {
                    if !downloadMessage.isEmpty {
                        Text(downloadMessage)
                            .font(.caption.weight(.medium))
                            .foregroundColor(.cyan)
                            .lineLimit(1)
                    }

                    let hasPlayableVideo = !web.detectedVideoURL.isEmpty
                        || web.currentPageURL.contains("bilibili.com/video/")
                        || web.currentPageURL.contains("b23.tv")
                        || web.currentPageURL.contains("/video/")

                    HStack(spacing: 8) {
                        Button {
                            openNativePreviewPlayerForCurrentPage()
                        } label: {
                            HStack(spacing: 4) {
                                if isLoadingPreviewPlayer {
                                    ProgressView().tint(.white)
                                } else {
                                    Image(systemName: "play.fill")
                                }
                                Text("Xem")
                                    .font(.subheadline.weight(.bold))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 11)
                            .background(hasPlayableVideo ? Color.pink : Color(UIColor.tertiarySystemBackground))
                            .foregroundColor(hasPlayableVideo ? .white : .secondary)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .disabled(isLoadingPreviewPlayer || isDownloading)

                        Button {
                            web.scanActiveVideoNow()
                            downloadCurrentDetectedVideo()
                        } label: {
                            HStack(spacing: 6) {
                                if isDownloading {
                                    ProgressView().tint(.black)
                                } else {
                                    Image(systemName: "arrow.down.circle.fill")
                                }
                                Text(isDownloading ? "Đang tải..." : "Tải & Chọn (#\(queue.count + 1))")
                                    .font(.subheadline.weight(.bold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(hasPlayableVideo ? Color.green : Color.gray.opacity(0.35))
                            .foregroundColor(hasPlayableVideo ? .black : .white)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .disabled(isDownloading)

                        Button {
                            pastedDouyinLink = UIPasteboard.general.string ?? ""
                            showPasteLinkAlert = true
                        } label: {
                            Image(systemName: "link.badge.plus")
                                .font(.headline)
                                .padding(11)
                                .background(Color.purple.opacity(0.22))
                                .foregroundColor(.purple)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .disabled(isDownloading)

                        Button {
                            showQueueSheet = true
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "rectangle.stack.badge.plus")
                                Text("\(queue.count)")
                                    .font(.subheadline.weight(.bold))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 11)
                            .background(queue.isEmpty ? Color(UIColor.tertiarySystemBackground) : Color.cyan)
                            .foregroundColor(queue.isEmpty ? .primary : .black)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color(UIColor.secondarySystemBackground))
            }
            .navigationBarHidden(true)
            .sheet(isPresented: $showQueueSheet) {
                queueSheetView
            }
            .sheet(isPresented: $showPasteLinkAlert) {
                pasteLinkSheetView
            }
            .sheet(isPresented: $showNativePreviewPlayer, onDismiss: {
                nativePreviewPlayer?.pause()
                nativePreviewPlayer = nil
            }) {
                NavigationView {
                    ZStack {
                        Color.black.ignoresSafeArea()
                        if let player = nativePreviewPlayer {
                            VideoPlayer(player: player)
                                .ignoresSafeArea(edges: .bottom)
                                .onAppear { player.play() }
                        } else {
                            ProgressView("Đang mở video...")
                                .tint(.white)
                                .foregroundColor(.white)
                        }
                    }
                    .navigationTitle(nativePreviewTitle.isEmpty ? "Xem Video" : nativePreviewTitle)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) {
                            Button("Đóng") {
                                nativePreviewPlayer?.pause()
                                showNativePreviewPlayer = false
                            }
                        }
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button {
                                nativePreviewPlayer?.pause()
                                showNativePreviewPlayer = false
                                downloadCurrentDetectedVideo()
                            } label: {
                                Text("Tải & Chọn").fontWeight(.bold)
                            }
                        }
                    }
                }
                .navigationViewStyle(.stack)
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: - Queue Sheet (Reorder + Merge N Videos in Selected Order -> Send Directly to Studio!)
    private var queueSheetView: some View {
        NavigationView {
            VStack(spacing: 12) {
                if queue.isEmpty {
                    VStack(spacing: 10) {
                        Spacer()
                        Image(systemName: "film.stack")
                            .font(.system(size: 46))
                            .foregroundColor(.secondary)
                        Text("Chưa có video nào trong danh sách ghép")
                            .font(.headline)
                        Text("Xem video trên tab Douyin, thấy ổn thì bấm \"Tải & Chọn\" để gom nhiều tập theo thứ tự.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Spacer()
                    }
                } else {
                    List {
                        ForEach(Array(queue.enumerated()), id: \.element.id) { idx, item in
                            HStack(spacing: 10) {
                                Text("#\(idx + 1)")
                                    .font(.caption.weight(.black))
                                    .foregroundColor(.black)
                                    .frame(width: 28, height: 28)
                                    .background(Color.cyan)
                                    .clipShape(Circle())

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Text("Thời lượng: \(item.formattedDuration)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                Spacer()

                                if idx > 0 {
                                    Button {
                                        queue.swapAt(idx, idx - 1)
                                    } label: {
                                        Image(systemName: "arrow.up.circle.fill")
                                            .foregroundColor(.cyan)
                                    }
                                    .buttonStyle(.plain)
                                }
                                if idx < queue.count - 1 {
                                    Button {
                                        queue.swapAt(idx, idx + 1)
                                    } label: {
                                        Image(systemName: "arrow.down.circle.fill")
                                            .foregroundColor(.cyan)
                                    }
                                    .buttonStyle(.plain)
                                }
                                Button {
                                    try? FileManager.default.removeItem(at: item.url)
                                    queue.remove(at: idx)
                                } label: {
                                    Image(systemName: "trash.circle.fill")
                                        .foregroundColor(.red)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 4)
                        }
                    }

                    if !mergeProgressText.isEmpty {
                        Text(mergeProgressText)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.cyan)
                    }

                    Button {
                        mergeQueueAndSendToStudio()
                    } label: {
                        HStack(spacing: 8) {
                            if isMerging {
                                ProgressView().tint(.black)
                            } else {
                                Image(systemName: "wand.and.stars")
                            }
                            Text(queue.count == 1
                                 ? "Đưa 1 video sang Tạo Video ngay"
                                 : "Ghép \(queue.count) video theo thứ tự → Tạo Video")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.cyan)
                        .foregroundColor(.black)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .disabled(isMerging)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
            }
            .navigationTitle("Danh Sách Ghép (\(queue.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if !queue.isEmpty && !isMerging {
                        Button("Xóa hết", role: .destructive) {
                            for item in queue { try? FileManager.default.removeItem(at: item.url) }
                            queue.removeAll()
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Đóng") { showQueueSheet = false }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: - Paste Douyin Share Link Sheet (Watermark-Free Fallback!)
    private var pasteLinkSheetView: some View {
        NavigationView {
            VStack(spacing: 16) {
                Text("Dán link chia sẻ Douyin hoặc Bilibili (VD: v.douyin.com, b23.tv, bilibili.com/video/BV...)")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                TextField("Dán link Douyin / Bilibili vào đây...", text: $pastedDouyinLink)
                    .textFieldStyle(.roundedBorder)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)

                Button {
                    let link = pastedDouyinLink.trimmingCharacters(in: .whitespacesAndNewlines)
                    showPasteLinkAlert = false
                    if !link.isEmpty {
                        downloadViaDouyinURL(link)
                    }
                } label: {
                    Text("Tải video không logo & Thêm vào hàng đợi")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(Color.cyan)
                        .foregroundColor(.black)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                Spacer()
            }
            .padding(18)
            .navigationTitle("Tải bằng Link Douyin / Bilibili")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Hủy") { showPasteLinkAlert = false }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: - Search (Auto-translates Vietnamese topic -> Chinese Douyin search!)
    private func performSearch() {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }

        // If user pasted a direct Douyin link in the search bar, download it directly!
        if q.contains("douyin.com") || q.contains("iesdouyin.com") || q.contains("bilibili.com") || q.contains("b23.tv") {
            downloadViaDouyinURL(q)
            return
        }

        // Check if query already contains Chinese characters
        let hasCJK = q.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        if hasCJK {
            openPlatformSearch(zhQuery: q)
            return
        }

        isTranslatingSearch = true
        Task {
            let zh = await translateVietnameseToChinese(q)
            await MainActor.run {
                self.isTranslatingSearch = false
                self.openPlatformSearch(zhQuery: zh)
            }
        }
    }

    private func openPlatformSearch(zhQuery: String) {
        lastBuiltZhQuery = zhQuery
        let encoded = zhQuery.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? zhQuery
        switch platform {
        case .douyin:
            douyinWeb.loadURL("https://www.douyin.com/search/\(encoded)?type=video")
        case .bilibili:
            biliWeb.loadURL("https://m.bilibili.com/search?keyword=\(encoded)")
        }
    }

    // MARK: - Native AVPlayer Preview (Fixes "không xem được video" on Bilibili & Douyin!)
    private func openNativePreviewPlayerForCurrentPage() {
        web.scanActiveVideoNow()
        let streamURL = web.detectedVideoURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageURL = web.currentPageURL.trimmingCharacters(in: .whitespacesAndNewlines)

        isLoadingPreviewPlayer = true
        downloadMessage = "Đang mở trình phát video..."

        Task {
            let cookieHeader = await web.fetchCookieHeader(for: pageURL.isEmpty ? streamURL : pageURL)
            var resolvedURLStr = ""
            var resolvedTitle = web.detectedTitle
            var referer = "https://www.douyin.com/"

            if pageURL.contains("bilibili.com") || pageURL.contains("b23.tv") {
                referer = "https://www.bilibili.com/"
                if let biliID = await resolveBilibiliVideoID(from: pageURL),
                   let (mp4, title) = try? await fetchBilibiliHTML5MP4(bvid: biliID.bvid, aid: biliID.aid, pageIndex: biliID.pageIndex, cookieHeader: cookieHeader) {
                    resolvedURLStr = mp4
                    resolvedTitle = title
                } else if !streamURL.isEmpty {
                    resolvedURLStr = streamURL
                }
            } else if !streamURL.isEmpty {
                resolvedURLStr = streamURL
                referer = pageURL.hasPrefix("http") ? pageURL : "https://www.douyin.com/"
            } else if pageURL.contains("douyin.com") || pageURL.contains("iesdouyin.com") {
                if let (play, title) = try? await resolveDouyinMP4MultiSource(shareURL: pageURL) {
                    resolvedURLStr = play
                    resolvedTitle = title
                }
            }

            await MainActor.run {
                self.isLoadingPreviewPlayer = false
                guard let url = URL(string: resolvedURLStr), !resolvedURLStr.isEmpty else {
                    self.downloadMessage = "Chưa tìm thấy luồng video để phát. Hãy mở trang chi tiết video (BV... trên Bilibili TQ hoặc clip Douyin) rồi bấm Xem!"
                    return
                }
                self.downloadMessage = ""
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                try? AVAudioSession.sharedInstance().setActive(true)
                var headers: [String: String] = [
                    "Referer": referer,
                    "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
                ]
                if referer.contains("bilibili") {
                    headers["Origin"] = "https://www.bilibili.com"
                }
                if !cookieHeader.isEmpty {
                    headers["Cookie"] = cookieHeader
                }
                let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                let item = AVPlayerItem(asset: asset)
                self.nativePreviewPlayer = AVPlayer(playerItem: item)
                self.nativePreviewTitle = String(resolvedTitle.prefix(34))
                self.showNativePreviewPlayer = true
            }
        }
    }

    private func translateVietnameseToChinese(_ text: String) async -> String {
        let style = selectedStyle
        let lower = text.lowercased()

        // 1. Auto-detect if user explicitly mentioned 2D chibi / 3D / manhua, and strip generic filler words
        //    that make Google Translate output "二维卡通" (which returns 3D Pixar AI slop on Douyin!)
        var cleaned = lower
        let fillerPhrases = [
            "phim hoạt hình 2d", "phim hoat hinh 2d",
            "phim hoạt hình 3d", "phim hoat hinh 3d",
            "hoạt hình 2d", "hoat hinh 2d",
            "hoạt hình 3d", "hoat hinh 3d",
            "phim hoạt hình trung quốc", "hoạt hình trung quốc",
            "phim hoạt hình", "phim hoat hinh",
            "hoạt hình", "hoat hinh",
            "trung quốc", "trung quoc",
            "review phim", "vietsub", "video", "phim", "2d", "3d"
        ]
        for f in fillerPhrases {
            cleaned = cleaned.replacingOccurrences(of: f, with: " ")
        }

        // 2. Map common Vietnamese anime/storytelling terms to REAL Douyin Chinese tags
        let douyinGlossary: [(String, String)] = [
            ("hàn beta", "韩贝塔"),
            ("han beta", "韩贝塔"),
            ("ký túc xá", "宿舍"),
            ("ky tuc xa", "宿舍"),
            ("sinh tồn", "生存"),
            ("sinh ton", "生存"),
            ("quy tắc quái đàm", "规则怪谈"),
            ("quy tac quai dam", "规则怪谈"),
            ("quy tắc", "规则怪谈"),
            ("quái đàm", "规则怪谈"),
            ("sơn hải kinh", "山海经"),
            ("son hai kinh", "山海经"),
            ("huyền vũ tứ tượng", "玄武 四象 山海经"),
            ("học sinh", "校园"),
            ("hoc sinh", "校园"),
            ("học đường", "校园"),
            ("hoc duong", "校园"),
            ("trường học", "校园"),
            ("tình yêu", "恋爱 甜宠"),
            ("tinh yeu", "恋爱 甜宠"),
            ("ngôn tình", "恋爱 甜宠"),
            ("yêu đương", "恋爱"),
            ("mạt thế", "末世"),
            ("mat the", "末世"),
            ("tận thế", "末世"),
            ("xuyên không", "穿越"),
            ("xuyen khong", "穿越"),
            ("trọng sinh", "重生"),
            ("trong sinh", "重生"),
            ("tu tiên", "修仙"),
            ("tu tien", "修仙"),
            ("huyền huyễn", "玄幻"),
            ("hệ thống", "系统"),
            ("he thong", "系统"),
            ("tổng tài", "霸总"),
            ("vả mặt", "打脸 逆袭"),
            ("phản công", "逆袭"),
            ("kinh dị", "恐怖 灵异"),
            ("kinh di", "恐怖 灵异"),
            ("hài hước", "搞笑"),
            ("hài", "搞笑"),
            ("tổng hợp", "合集"),
            ("full", "合集")
        ]

        var matchedTags: [String] = []
        for (vi, zh) in douyinGlossary {
            if cleaned.contains(vi) {
                if !matchedTags.contains(zh) {
                    matchedTags.append(zh)
                }
                cleaned = cleaned.replacingOccurrences(of: vi, with: " ")
            }
        }

        // Clean leftover whitespace
        let leftover = cleaned
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        var translatedLeftover = ""
        if !leftover.isEmpty,
           let encoded = leftover.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: "https://translate.googleapis.com/translate_a/single?client=gtx&sl=vi&tl=zh-CN&dt=t&q=\(encoded)") {
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                if let arr = try JSONSerialization.jsonObject(with: data) as? [Any],
                   let first = arr.first as? [Any] {
                    translatedLeftover = first.compactMap { ($0 as? [Any])?.first as? String }.joined()
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            } catch {}
        }

        // 3. Assemble crisp Douyin-native query: [Style Tag] + [Matched Niche Tags] + [Translated Topic]
        var parts: [String] = []
        if !style.zhSuffix.isEmpty {
            parts.append(style.zhSuffix)
        }
        parts.append(contentsOf: matchedTags)
        if !translatedLeftover.isEmpty {
            parts.append(translatedLeftover)
        }

        let finalQuery = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return finalQuery.isEmpty ? (style.zhSuffix.isEmpty ? text : style.zhSuffix) : finalQuery
    }

    // MARK: - Download Current Sniffed Video Stream OR Page Link (Douyin + Bilibili!)
    private func downloadCurrentDetectedVideo() {
        web.scanActiveVideoNow()
        let streamURL = web.detectedVideoURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageURL = web.currentPageURL.trimmingCharacters(in: .whitespacesAndNewlines)

        // If user is currently viewing a Bilibili video page, Bilibili HTML5 API gives clean 720p MP4 with audio!
        if pageURL.contains("bilibili.com/video/") || pageURL.contains("b23.tv") {
            downloadViaDouyinURL(pageURL)
            return
        }

        if streamURL.isEmpty {
            if pageURL.contains("/video/") || pageURL.contains("v.douyin.com") || pageURL.contains("iesdouyin.com") || pageURL.contains("bilibili.com") {
                downloadViaDouyinURL(pageURL)
            } else {
                downloadMessage = "Hãy mở & phát 1 video trên trang rồi bấm Tải & Chọn (hoặc bấm nút link tím dán link chia sẻ)."
            }
            return
        }

        isDownloading = true
        downloadMessage = "Đang tải video #\(queue.count + 1)..."

        Task {
            let cookieHeader = await web.fetchCookieHeader(for: streamURL)
            let referer = pageURL.contains("bilibili") ? "https://www.bilibili.com/" : (pageURL.hasPrefix("http") ? pageURL : "https://www.douyin.com/")
            do {
                let savedURL = try await downloadMP4File(from: streamURL, referer: referer, cookieHeader: cookieHeader)
                let dur = await loadDuration(savedURL)
                let title = web.detectedTitle.isEmpty ? "Clip_\(queue.count + 1)" : String(web.detectedTitle.prefix(36))
                await MainActor.run {
                    self.queue.append(DouyinQueueItem(url: savedURL, title: title, durationSeconds: dur))
                    self.isDownloading = false
                    self.downloadMessage = "✅ Đã tải & thêm #\(self.queue.count) vào danh sách ghép!"
                    FileStorageManager.shared.refresh()
                }
            } catch {
                // Automatic fallback to native Douyin / Bilibili page API resolver!
                if pageURL.contains("douyin.com") || pageURL.contains("iesdouyin.com") || pageURL.contains("bilibili.com") || pageURL.contains("b23.tv") {
                    await MainActor.run {
                        self.isDownloading = false
                        self.downloadViaDouyinURL(pageURL)
                    }
                } else {
                    await MainActor.run {
                        self.isDownloading = false
                        self.downloadMessage = "Không tải trực tiếp được (\(error.localizedDescription)). Bấm nút link tím để dán link chia sẻ!"
                    }
                }
            }
        }
    }

    private func downloadViaDouyinURL(_ rawText: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        isDownloading = true
        downloadMessage = "Đang phân tích link video..."

        Task {
            do {
                // 1. Check for Bilibili Trung Quốc (URL, b23.tv, BV ID, av ID, ?p=N, or Base64 Bilibili kouling!)
                if let biliID = await resolveBilibiliVideoID(from: trimmed) {
                    await MainActor.run { self.downloadMessage = "Đang tải video Bilibili TQ (\(biliID.display))..." }
                    let cookieHeader = await web.fetchCookieHeader(for: "https://www.bilibili.com/")
                    let (mp4URL, title) = try await fetchBilibiliHTML5MP4(
                        bvid: biliID.bvid,
                        aid: biliID.aid,
                        pageIndex: biliID.pageIndex,
                        cookieHeader: cookieHeader
                    )
                    let referer = biliID.bvid.map { "https://www.bilibili.com/video/\($0)/" } ?? "https://www.bilibili.com/"
                    let savedURL = try await downloadMP4File(from: mp4URL, referer: referer, cookieHeader: cookieHeader)
                    let dur = await loadDuration(savedURL)
                    await MainActor.run {
                        self.queue.append(DouyinQueueItem(url: savedURL, title: title, durationSeconds: dur))
                        self.isDownloading = false
                        self.downloadMessage = "✅ Đã tải video Bilibili TQ (#\(self.queue.count)) vào danh sách ghép!"
                        FileStorageManager.shared.refresh()
                    }
                    return
                }

                // 2. Extract first https:// URL for Douyin / TikTok
                let extracted: String
                if let range = trimmed.range(of: #"https?://[^\s\u4e00-\u9fff\"'<>]+"#, options: .regularExpression) {
                    extracted = String(trimmed[range])
                } else if trimmed.hasPrefix("http") {
                    extracted = trimmed
                } else {
                    throw NSError(domain: "Downloader", code: 1, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy link https:// Douyin hoặc Bilibili hợp lệ."])
                }

                await MainActor.run { self.downloadMessage = "Đang tách link MP4 không logo từ Douyin..." }
                let (playURL, title) = try await resolveDouyinMP4MultiSource(shareURL: extracted)
                let savedURL = try await downloadMP4File(from: playURL, referer: "https://www.douyin.com/", cookieHeader: "")
                let dur = await loadDuration(savedURL)
                await MainActor.run {
                    self.queue.append(DouyinQueueItem(url: savedURL, title: title, durationSeconds: dur))
                    self.isDownloading = false
                    self.downloadMessage = "✅ Đã tải & thêm #\(self.queue.count) vào danh sách ghép!"
                    FileStorageManager.shared.refresh()
                }
            } catch {
                await MainActor.run {
                    self.isDownloading = false
                    self.downloadMessage = "Lỗi tải video: \(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - Bilibili Trung Quốc Native HTML5 Resolver (Supports bilibili.com, b23.tv, BV..., av..., ?p=N, and Base64 kouling!)
    private struct BiliID {
        let bvid: String?
        let aid: String?
        let pageIndex: Int
        var display: String { bvid ?? (aid.map { "av\($0)" } ?? "Bilibili") }
    }

    private func extractBilibiliPageNumber(from text: String) -> Int {
        if let r = text.range(of: #"[?&]p=(\d+)"#, options: .regularExpression) {
            let digits = String(text[r]).filter(\.isNumber)
            if let n = Int(digits), n >= 1 { return n }
        }
        return 1
    }

    private func resolveBilibiliVideoID(from text: String) async -> BiliID? {
        let pageIdx = extractBilibiliPageNumber(from: text)
        // Direct BV id in text or URL
        if let r = text.range(of: #"BV[0-9A-Za-z]{10}"#, options: .regularExpression) {
            return BiliID(bvid: String(text[r]), aid: nil, pageIndex: pageIdx)
        }
        // Direct bilibili.com/video/av12345
        if let r = text.range(of: #"bilibili\.com/video/av(\d+)"#, options: .regularExpression) {
            let sub = String(text[r])
            if let numRange = sub.range(of: #"\d+$"#, options: .regularExpression) {
                return BiliID(bvid: nil, aid: String(sub[numRange]), pageIndex: pageIdx)
            }
        }
        // Short b23.tv link -> follow redirect to get BV id
        if let r = text.range(of: #"https?://b23\.tv/[0-9A-Za-z]+"#, options: .regularExpression) {
            let shortStr = String(text[r])
            if let finalURL = await followRedirect(urlString: shortStr) {
                let p2 = extractBilibiliPageNumber(from: finalURL)
                if let bv = finalURL.range(of: #"BV[0-9A-Za-z]{10}"#, options: .regularExpression) {
                    return BiliID(bvid: String(finalURL[bv]), aid: nil, pageIndex: p2)
                }
                if let av = finalURL.range(of: #"av(\d+)"#, options: .regularExpression) {
                    let digits = String(finalURL[av]).replacingOccurrences(of: "av", with: "")
                    return BiliID(bvid: nil, aid: digits, pageIndex: p2)
                }
            }
        }
        // Base64 Bilibili app kouling (e.g. "2233 DGYSNSYmlsaWJp..." -> contains base64 "bilibili://video/11582...")
        let tokens = text.components(separatedBy: CharacterSet.whitespacesAndNewlines)
        for tok in tokens where tok.count >= 16 {
            for offset in 0..<min(8, tok.count) {
                let idx = tok.index(tok.startIndex, offsetBy: offset)
                var candidate = String(tok[idx...])
                let rem = candidate.count % 4
                if rem != 0 { candidate += String(repeating: "=", count: 4 - rem) }
                if let decodedData = Data(base64Encoded: candidate),
                   let decoded = String(data: decodedData, encoding: .utf8) {
                    if let bv = decoded.range(of: #"BV[0-9A-Za-z]{10}"#, options: .regularExpression) {
                        return BiliID(bvid: String(decoded[bv]), aid: nil, pageIndex: 1)
                    }
                    if let vidRange = decoded.range(of: #"video/(\d+)"#, options: .regularExpression) {
                        let digits = String(decoded[vidRange]).replacingOccurrences(of: "video/", with: "")
                        return BiliID(bvid: nil, aid: digits, pageIndex: 1)
                    }
                }
            }
        }
        return nil
    }

    private func fetchBilibiliHTML5MP4(bvid: String?, aid: String?, pageIndex: Int = 1, cookieHeader: String = "") async throws -> (String, String) {
        let queryParam: String
        if let b = bvid {
            queryParam = "bvid=\(b)"
        } else if let a = aid {
            queryParam = "aid=\(a)"
        } else {
            throw NSError(domain: "Bilibili", code: 1, userInfo: [NSLocalizedDescriptionKey: "Thiếu mã video Bilibili Trung Quốc."])
        }

        let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
        guard let viewURL = URL(string: "https://api.bilibili.com/x/web-interface/view?\(queryParam)") else {
            throw NSError(domain: "Bilibili", code: 2, userInfo: [NSLocalizedDescriptionKey: "URL API Bilibili không hợp lệ."])
        }
        var viewReq = URLRequest(url: viewURL)
        viewReq.timeoutInterval = 18
        viewReq.setValue(ua, forHTTPHeaderField: "User-Agent")
        viewReq.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        viewReq.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
        if !cookieHeader.isEmpty { viewReq.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }

        let (viewData, _) = try await URLSession.shared.data(for: viewReq)
        guard let vJson = try JSONSerialization.jsonObject(with: viewData) as? [String: Any],
              let d = vJson["data"] as? [String: Any] else {
            throw NSError(domain: "Bilibili", code: 3, userInfo: [NSLocalizedDescriptionKey: "Không lấy được thông tin video Bilibili Trung Quốc."])
        }

        // Select exact cid for multi-part Bilibili videos (?p=2, ?p=3...)
        var cid: Int64? = (d["cid"] as? Int64) ?? (d["cid"] as? Int).map({ Int64($0) })
        if let pages = d["pages"] as? [[String: Any]], !pages.isEmpty {
            let safeIdx = max(0, min(pages.count - 1, pageIndex - 1))
            if let pCid = (pages[safeIdx]["cid"] as? Int64) ?? (pages[safeIdx]["cid"] as? Int).map({ Int64($0) }) {
                cid = pCid
            }
        }
        guard let resolvedCid = cid else {
            throw NSError(domain: "Bilibili", code: 3, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy cid video Bilibili."])
        }

        let resolvedBvid = (d["bvid"] as? String) ?? bvid ?? ""
        let title = (d["title"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(36)) } ?? "Bilibili_\(resolvedBvid)"
        let playParam = !resolvedBvid.isEmpty ? "bvid=\(resolvedBvid)" : queryParam
        let referer = !resolvedBvid.isEmpty ? "https://www.bilibili.com/video/\(resolvedBvid)/" : "https://www.bilibili.com/"

        // Cascade across 720p HTML5 -> 480p HTML5 -> PC MP4 so Bilibili China videos ALWAYS resolve cleanly!
        let endpoints = [
            "https://api.bilibili.com/x/player/playurl?\(playParam)&cid=\(resolvedCid)&qn=64&fnval=1&platform=html5&high_quality=1",
            "https://api.bilibili.com/x/player/playurl?\(playParam)&cid=\(resolvedCid)&qn=32&fnval=1&platform=html5",
            "https://api.bilibili.com/x/player/playurl?\(playParam)&cid=\(resolvedCid)&qn=64&fnval=1"
        ]

        for ep in endpoints {
            guard let playAPI = URL(string: ep) else { continue }
            var playReq = URLRequest(url: playAPI)
            playReq.timeoutInterval = 18
            playReq.setValue(ua, forHTTPHeaderField: "User-Agent")
            playReq.setValue(referer, forHTTPHeaderField: "Referer")
            playReq.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
            if !cookieHeader.isEmpty { playReq.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }

            if let (playData, _) = try? await URLSession.shared.data(for: playReq),
               let pJson = try? JSONSerialization.jsonObject(with: playData) as? [String: Any],
               let pd = pJson["data"] as? [String: Any],
               let durl = pd["durl"] as? [[String: Any]],
               let first = durl.first {
                if let mp4 = first["url"] as? String, !mp4.isEmpty {
                    return (mp4, title)
                }
                if let backups = first["backup_url"] as? [String], let b = backups.first, !b.isEmpty {
                    return (b, title)
                }
            }
        }
        throw NSError(domain: "Bilibili", code: 5, userInfo: [NSLocalizedDescriptionKey: "Video Bilibili này không hỗ trợ MP4 công khai (có thể cần đăng nhập hoặc là phim VIP)."])
    }

    // MARK: - Douyin 3-Source Watermark-Free Resolver
    private func resolveDouyinMP4MultiSource(shareURL: String) async throws -> (String, String) {
        let finalURL = await followRedirect(urlString: shareURL) ?? shareURL

        // Extract numeric aweme_id (18-20 digits)
        var awemeID: String?
        if let r = finalURL.range(of: #"(?:video|note|slides)/(\d{15,21})"#, options: .regularExpression) {
            let sub = String(finalURL[r])
            if let d = sub.range(of: #"\d{15,21}"#, options: .regularExpression) {
                awemeID = String(sub[d])
            }
        } else if let r = finalURL.range(of: #"modal_id=(\d{15,21})"#, options: .regularExpression) {
            let sub = String(finalURL[r])
            if let d = sub.range(of: #"\d{15,21}"#, options: .regularExpression) {
                awemeID = String(sub[d])
            }
        }

        // Source 1: Direct mobile iesdouyin.com/share/video/<awemeID>/ HTML parse (no third-party server needed!)
        if let id = awemeID, let (directPlay, directTitle) = await fetchDirectIesDouyin(awemeID: id) {
            return (directPlay, directTitle)
        }

        // Source 2: tikwm.com POST API (handles both short v.douyin.com & full URLs)
        if let (tikPlay, tikTitle) = await fetchViaTikWM(urlString: shareURL) {
            return (tikPlay, tikTitle)
        }
        if finalURL != shareURL, let (tikPlay2, tikTitle2) = await fetchViaTikWM(urlString: finalURL) {
            return (tikPlay2, tikTitle2)
        }

        // Source 3: api.douyin.wtf hybrid endpoint
        if let encoded = shareURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let apiURL = URL(string: "https://api.douyin.wtf/api/hybrid/video_data?url=\(encoded)&minimal=false") {
            var req = URLRequest(url: apiURL)
            req.timeoutInterval = 18
            if let (data, _) = try? await URLSession.shared.data(for: req),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let d = json["data"] as? [String: Any],
               let video = d["video"] as? [String: Any],
               let playAddr = video["play_addr"] as? [String: Any],
               let urlList = playAddr["url_list"] as? [String],
               let firstURL = urlList.first, !firstURL.isEmpty {
                let title = (d["desc"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(36)) } ?? "Douyin_\(awemeID ?? "Clip")"
                return (firstURL.replacingOccurrences(of: "playwm", with: "play"), title)
            }
        }

        throw NSError(domain: "Douyin", code: 2, userInfo: [NSLocalizedDescriptionKey: "Không tách được MP4 từ link này. Hãy thử mở trực tiếp video trên Douyin rồi bấm Tải & Chọn!"])
    }

    private func fetchDirectIesDouyin(awemeID: String) async -> (String, String)? {
        guard let url = URL(string: "https://www.iesdouyin.com/share/video/\(awemeID)/") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let html = String(data: data, encoding: .utf8) else { return nil }

        // Look for "video_id":"v0..." or "uri":"v0..." inside _ROUTER_DATA JSON
        if let r = html.range(of: #""play_addr":."uri":"([^"]+)""#, options: .regularExpression) {
            let sub = String(html[r])
            if let uriRange = sub.range(of: #"v[0-9a-zA-Z_-]{10,}"#, options: .regularExpression) {
                let vid = String(sub[uriRange])
                let playURL = "https://aweme.snssdk.com/aweme/v1/play/?video_id=\(vid)&ratio=720p&line=0"
                var title = "Douyin_\(awemeID.suffix(6))"
                if let dr = html.range(of: #""desc":"([^"]{1,60})""#, options: .regularExpression) {
                    let rawDesc = String(html[dr]).replacingOccurrences(of: "\"desc\":\"", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    if !rawDesc.isEmpty { title = String(rawDesc.prefix(36)) }
                }
                return (playURL, title)
            }
        }
        return nil
    }

    private func fetchViaTikWM(urlString: String) async -> (String, String)? {
        guard let apiURL = URL(string: "https://www.tikwm.com/api/") else { return nil }
        var req = URLRequest(url: apiURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 18
        req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        let enc = urlString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? urlString
        req.httpBody = "url=\(enc)&hd=1".data(using: .utf8)

        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = json["data"] as? [String: Any],
              let playURL = (d["hdplay"] as? String) ?? (d["play"] as? String),
              !playURL.isEmpty else {
            return nil
        }
        let title = (d["title"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(36)) } ?? "Douyin_Clip_\(queue.count + 1)"
        return (playURL, title)
    }

    private func followRedirect(urlString: String) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        guard let (_, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        return resp.url?.absoluteString
    }

    private func downloadMP4File(from urlString: String, referer: String, cookieHeader: String) async throws -> URL {
        guard let url = URL(string: urlString) else {
            throw NSError(domain: "Downloader", code: 10, userInfo: [NSLocalizedDescriptionKey: "URL video không hợp lệ."])
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 180
        req.setValue(referer, forHTTPHeaderField: "Referer")
        if referer.contains("bilibili") {
            req.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
        }
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        if !cookieHeader.isEmpty {
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }

        let (tempURL, resp) = try await URLSession.shared.download(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
        guard (200...299).contains(code) else {
            throw NSError(domain: "Downloader", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"])
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: tempURL.path)[.size] as? Int64) ?? 0
        guard size > 20_000 else {
            throw NSError(domain: "Downloader", code: 11, userInfo: [NSLocalizedDescriptionKey: "File tải về quá nhỏ (bị chặn tải trực tiếp)."])
        }

        let dest = FileStorageManager.shared.douyinFolderURL
            .appendingPathComponent("Video_\(Int(Date().timeIntervalSince1970))_\(Int.random(in: 100...999)).mp4")
        if FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.moveItem(at: tempURL, to: dest)
        return dest
    }

    private func loadDuration(_ url: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        return (try? await asset.load(.duration).seconds) ?? 0
    }

    // MARK: - Merge Multiple Selected Videos in Exact Chosen Order -> Send to Studio!
    private func mergeQueueAndSendToStudio() {
        guard !queue.isEmpty else { return }
        if queue.count == 1 {
            let singleURL = queue[0].url
            showQueueSheet = false
            storage.pendingStudioVideoURL = singleURL
            storage.selectedTab = 0
            return
        }

        isMerging = true
        UIApplication.shared.isIdleTimerDisabled = true
        mergeProgressText = "Đang ghép \(queue.count) video theo đúng thứ tự..."
        let urlsToMerge = queue.map(\.url)

        Task {
            do {
                let mergedURL = try await Self.mergeVideosSequentially(urls: urlsToMerge)
                await MainActor.run {
                    self.isMerging = false
                    UIApplication.shared.isIdleTimerDisabled = false
                    self.mergeProgressText = ""
                    self.showQueueSheet = false
                    self.storage.pendingStudioVideoURL = mergedURL
                    self.storage.selectedTab = 0
                    FileStorageManager.shared.refresh()
                }
            } catch {
                await MainActor.run {
                    self.isMerging = false
                    UIApplication.shared.isIdleTimerDisabled = false
                    self.mergeProgressText = "Lỗi ghép video: \(error.localizedDescription)"
                }
            }
        }
    }

    nonisolated private static func mergeVideosSequentially(urls: [URL]) async throws -> URL {
        let comp = AVMutableComposition()
        guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "DouyinMerge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Không tạo được track ghép video."])
        }

        var cursor = CMTime.zero
        var firstTransform: CGAffineTransform = .identity
        var setTransform = false

        for url in urls {
            let asset = AVURLAsset(url: url)
            let dur = try await asset.load(.duration)
            guard dur.isNumeric && dur.seconds > 0.1 else { continue }
            let range = CMTimeRange(start: .zero, duration: dur)
            if let sv = try? await asset.loadTracks(withMediaType: .video).first {
                try vTrack.insertTimeRange(range, of: sv, at: cursor)
                if !setTransform {
                    firstTransform = (try? await sv.load(.preferredTransform)) ?? .identity
                    setTransform = true
                }
            }
            if let sa = try? await asset.loadTracks(withMediaType: .audio).first {
                try? aTrack.insertTimeRange(range, of: sa, at: cursor)
            }
            cursor = CMTimeAdd(cursor, dur)
        }
        vTrack.preferredTransform = firstTransform

        let outURL = await MainActor.run {
            FileStorageManager.shared.douyinFolderURL
                .appendingPathComponent("Douyin_Ghep_\(urls.count)_Tap_\(Int(Date().timeIntervalSince1970)).mp4")
        }
        if FileManager.default.fileExists(atPath: outURL.path) {
            try? FileManager.default.removeItem(at: outURL)
        }

        // Try instant zero-reencode Passthrough merge first (0.5s, 0% size bloat, 0% quality loss!),
        // then fall back to compact HEVC / 720p only if clips have incompatible codecs/resolutions.
        let presets = [AVAssetExportPresetPassthrough, AVAssetExportPresetHEVCHighestQuality, AVAssetExportPreset1280x720]
        var lastError: Error? = nil

        for preset in presets {
            if FileManager.default.fileExists(atPath: outURL.path) {
                try? FileManager.default.removeItem(at: outURL)
            }
            guard let exporter = AVAssetExportSession(asset: comp, presetName: preset) else { continue }
            exporter.outputURL = outURL
            exporter.outputFileType = .mp4
            exporter.shouldOptimizeForNetworkUse = false

            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                exporter.exportAsynchronously { cont.resume() }
            }
            if exporter.status == .completed,
               let size = (try? outURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
               size > 4096 {
                return outURL
            }
            lastError = exporter.error
        }

        throw lastError ?? NSError(domain: "DouyinMerge", code: 3, userInfo: [NSLocalizedDescriptionKey: "Xuất video ghép thất bại."])
    }
}
