import SwiftUI
import WebKit
import AVFoundation
import AVKit
import CryptoKit
import Network

enum BrowsePlatform: String, CaseIterable, Identifiable {
    case douyin = "Douyin"
    case bilibili = "Bili Trung"
    var id: String { rawValue }
}

struct DouyinQueueItem: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let title: String
    let episode: String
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

struct SavedVideoType: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var label: String
    var zhQuery: String
    var platformRaw: String = "all" // "all" | "douyin" | "bilibili"
    var videoURL: String? = nil     // Lưu luôn link trang video để ấn lại mở đúng video cũ!
    var createdAt: Date = Date()

    var hasVideoURL: Bool {
        guard let u = videoURL?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return u.hasPrefix("http://") || u.hasPrefix("https://")
    }
}

final class SavedVideoTypeStore: ObservableObject {
    static let shared = SavedVideoTypeStore()
    private let key = "cua_saved_video_types_v1"

    @Published var items: [SavedVideoType] = []

    private init() {
        load()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([SavedVideoType].self, from: data) else {
            items = []
            return
        }
        items = decoded
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    func add(label: String, zhQuery: String, platformRaw: String = "all", videoURL: String? = nil) {
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanQuery = zhQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = videoURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validURL = (cleanURL?.hasPrefix("http") == true) ? cleanURL : nil
        guard !cleanQuery.isEmpty || validURL != nil else { return }
        let finalLabel = cleanLabel.isEmpty ? String((cleanQuery.isEmpty ? (validURL ?? "Video đã lưu") : cleanQuery).prefix(28)) : cleanLabel
        let dupIdx = items.firstIndex { item in
            if let v = validURL, let ev = item.videoURL, !v.isEmpty, ev.lowercased() == v.lowercased() {
                return true
            }
            if validURL == nil && !item.hasVideoURL && !cleanQuery.isEmpty {
                return item.zhQuery.lowercased() == cleanQuery.lowercased() && item.platformRaw == platformRaw
            }
            return false
        }
        if let idx = dupIdx {
            items[idx].label = finalLabel
            items[idx].zhQuery = cleanQuery
            items[idx].platformRaw = platformRaw
            items[idx].videoURL = validURL
            items[idx].createdAt = Date()
            let updated = items.remove(at: idx)
            items.insert(updated, at: 0)
        } else {
            items.insert(SavedVideoType(label: finalLabel, zhQuery: cleanQuery, platformRaw: platformRaw, videoURL: validURL), at: 0)
        }
        persist()
    }

    func containsURL(_ url: String) -> Bool {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard u.hasPrefix("http") else { return false }
        return items.contains { ($0.videoURL ?? "").lowercased() == u }
    }

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        persist()
    }

    func contains(query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return false }
        return items.contains { $0.zhQuery.lowercased() == q || $0.label.lowercased() == q }
    }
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
    var isNativeOverrideActive: Bool = false
    @Published var detectedVideoURL: String = ""
    @Published var detectedTitle: String = ""
    @Published var canGoBack: Bool = false
    @Published var isLoading: Bool = false
    @Published var desktopMode: Bool = false
    @Published var isPageTranslated: Bool = false
    @Published var isTranslatingPage: Bool = false

    private var translationCache: [String: String] = [:]
    private var translateLoopTask: Task<Void, Never>? = nil

    func togglePageTranslateVN() {
        if isPageTranslated {
            disablePageTranslateVN()
        } else {
            enablePageTranslateVN()
        }
    }

    func disablePageTranslateVN() {
        translateLoopTask?.cancel()
        translateLoopTask = nil
        isPageTranslated = false
        isTranslatingPage = false
        let restoreJS = """
        (function(){
            try {
                if (!window.__cuaOrigMap) return;
                var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, null, false);
                var n;
                while ((n = walker.nextNode())) {
                    if (window.__cuaOrigMap.has(n)) {
                        n.nodeValue = window.__cuaOrigMap.get(n);
                        window.__cuaOrigMap.delete(n);
                    }
                }
            } catch (e) {}
        })();
        """
        webView?.evaluateJavaScript(restoreJS, completionHandler: nil)
    }

    func enablePageTranslateVN() {
        isPageTranslated = true
        translateLoopTask?.cancel()
        translateLoopTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            await self.translateCurrentPagePass(showSpinner: true)
            while !Task.isCancelled && self.isPageTranslated {
                try? await Task.sleep(nanoseconds: 2_200_000_000)
                if Task.isCancelled || !self.isPageTranslated { break }
                await self.translateCurrentPagePass(showSpinner: false)
            }
        }
    }

    @MainActor
    private func translateCurrentPagePass(showSpinner: Bool) async {
        guard let wv = webView else { return }
        if showSpinner { isTranslatingPage = true }
        defer { if showSpinner { isTranslatingPage = false } }

        let collectJS = """
        (function(){
            try {
                if (!window.__cuaOrigMap) window.__cuaOrigMap = new WeakMap();
                var seen = {};
                var list = [];
                var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, null, false);
                var n;
                var reZh = /[\\u4e00-\\u9fff]/;
                while ((n = walker.nextNode())) {
                    var p = n.parentElement;
                    if (!p) continue;
                    var tag = (p.tagName || '').toUpperCase();
                    if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'TEXTAREA' || tag === 'INPUT') continue;
                    var raw = n.nodeValue || '';
                    var trimmed = raw.trim();
                    if (trimmed.length < 1 || trimmed.length > 260) continue;
                    if (!reZh.test(trimmed)) continue;
                    if (!seen[trimmed]) {
                        seen[trimmed] = true;
                        list.push(trimmed);
                        if (list.length >= 220) break;
                    }
                }
                return JSON.stringify(list);
            } catch (e) { return '[]'; }
        })();
        """

        let collected: [String] = await withCheckedContinuation { cont in
            wv.evaluateJavaScript(collectJS) { res, _ in
                if let jsonStr = res as? String,
                   let data = jsonStr.data(using: .utf8),
                   let arr = try? JSONSerialization.jsonObject(with: data) as? [String] {
                    cont.resume(returning: arr)
                } else {
                    cont.resume(returning: [])
                }
            }
        }
        guard !collected.isEmpty else { return }

        let missing = collected.filter { translationCache[$0] == nil }
        if !missing.isEmpty {
            let translatedMap = await Self.batchTranslateZhToVi(missing)
            for (k, v) in translatedMap {
                translationCache[k] = v
            }
        }

        var applyDict: [String: String] = [:]
        for item in collected {
            if let vi = translationCache[item], !vi.isEmpty, vi != item {
                applyDict[item] = vi
            }
        }
        guard !applyDict.isEmpty,
              let dictData = try? JSONSerialization.data(withJSONObject: applyDict),
              let dictJSON = String(data: dictData, encoding: .utf8) else { return }

        let applyJS = """
        (function(dict){
            try {
                if (!window.__cuaOrigMap) window.__cuaOrigMap = new WeakMap();
                var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, null, false);
                var n;
                while ((n = walker.nextNode())) {
                    var p = n.parentElement;
                    if (!p) continue;
                    var tag = (p.tagName || '').toUpperCase();
                    if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'TEXTAREA' || tag === 'INPUT') continue;
                    var raw = n.nodeValue || '';
                    var trimmed = raw.trim();
                    if (dict[trimmed]) {
                        if (!window.__cuaOrigMap.has(n)) {
                            window.__cuaOrigMap.set(n, raw);
                        }
                        var lead = raw.slice(0, raw.indexOf(trimmed));
                        var trail = raw.slice(raw.indexOf(trimmed) + trimmed.length);
                        n.nodeValue = lead + dict[trimmed] + trail;
                    }
                }
            } catch (e) {}
        })(\(dictJSON));
        """
        wv.evaluateJavaScript(applyJS, completionHandler: nil)
    }

    nonisolated private static func batchTranslateZhToVi(_ strings: [String]) async -> [String: String] {
        var batches: [[String]] = []
        var cur: [String] = []
        var curLen = 0
        for s in strings {
            let clean = s.replacingOccurrences(of: "\n", with: " ")
            if !cur.isEmpty && (curLen + clean.count > 850 || cur.count >= 24) {
                batches.append(cur)
                cur = []
                curLen = 0
            }
            cur.append(s)
            curLen += clean.count + 2
        }
        if !cur.isEmpty { batches.append(cur) }

        return await withTaskGroup(of: [String: String].self) { group in
            for batch in batches {
                group.addTask {
                    let joined = batch.map { $0.replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\n")
                    guard let q = joined.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                          let url = URL(string: "https://translate.googleapis.com/translate_a/single?client=gtx&sl=zh-CN&tl=vi&dt=t&q=\(q)") else {
                        return [:]
                    }
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 10
                    req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                    guard let (data, resp) = try? await URLSession.shared.data(for: req),
                          (resp as? HTTPURLResponse)?.statusCode == 200,
                          let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
                          let segs = arr.first as? [Any] else {
                        return [:]
                    }
                    var fullVi = ""
                    for seg in segs {
                        if let pair = seg as? [Any], let part = pair.first as? String {
                            fullVi += part
                        }
                    }
                    let lines = fullVi.components(separatedBy: "\n")
                    var out: [String: String] = [:]
                    for i in 0..<min(lines.count, batch.count) {
                        let vi = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
                        if !vi.isEmpty { out[batch[i]] = vi }
                    }
                    return out
                }
            }
            var merged: [String: String] = [:]
            for await partial in group {
                for (k, v) in partial { merged[k] = v }
            }
            return merged
        }
    }

    weak var webView: WKWebView?

    static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"
    static let mobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    func rewriteToDesktopDouyinURL(_ urlStr: String) -> String {
        var s = urlStr
        if let range = s.range(of: #"(?:m\.douyin\.com|www\.iesdouyin\.com|iesdouyin\.com)/share/user/([^/?#&]+)"#, options: .regularExpression) {
            let matched = String(s[range])
            if let uidPart = matched.components(separatedBy: "/share/user/").last, !uidPart.isEmpty {
                return "https://www.douyin.com/user/\(uidPart)"
            }
        }
        s = s.replacingOccurrences(of: "://m.douyin.com/", with: "://www.douyin.com/")
        s = s.replacingOccurrences(of: "://www.iesdouyin.com/", with: "://www.douyin.com/")
        s = s.replacingOccurrences(of: "://iesdouyin.com/", with: "://www.douyin.com/")
        return s
    }

    func setDesktopMode(_ enabled: Bool, reloadNow: Bool = true) {
        let changed = (desktopMode != enabled)
        desktopMode = enabled
        guard let wv = webView else { return }
        wv.customUserAgent = enabled ? Self.desktopUA : Self.mobileUA
        wv.configuration.defaultWebpagePreferences.preferredContentMode = enabled ? .desktop : .mobile
        if reloadNow || changed {
            let cur = wv.url?.absoluteString ?? currentPageURL
            let target = enabled ? rewriteToDesktopDouyinURL(cur) : cur
            if let u = URL(string: target) {
                wv.load(URLRequest(url: u))
            } else {
                wv.reload()
            }
        }
    }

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
        guard let targetHost = URL(string: urlString)?.host?.lowercased() else { return "" }
        let isBili = targetHost.contains("bilibili") || targetHost.contains("bilivideo")
        let isDouyin = targetHost.contains("douyin") || targetHost.contains("iesdouyin")
        return await withCheckedContinuation { cont in
            DispatchQueue.main.async {
                let store = self.webView?.configuration.websiteDataStore.httpCookieStore ?? WKWebsiteDataStore.default().httpCookieStore
                store.getAllCookies { cookies in
                    var byName: [String: HTTPCookie] = [:]
                    for c in cookies {
                        let dom = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                        let ok: Bool
                        if isBili {
                            ok = dom.contains("bilibili.com") || dom.contains("bilivideo.com") || targetHost.hasSuffix(dom)
                        } else if isDouyin {
                            ok = dom.contains("douyin") || dom.contains("iesdouyin") || targetHost.hasSuffix(dom)
                        } else {
                            ok = targetHost.hasSuffix(dom)
                        }
                        guard ok, !c.name.isEmpty, !c.value.isEmpty else { continue }
                        if let existing = byName[c.name] {
                            // Prefer root domain cookie (e.g. .bilibili.com) or newer expiry
                            let newIsRoot = c.domain.lowercased() == ".bilibili.com"
                            let oldIsRoot = existing.domain.lowercased() == ".bilibili.com"
                            if newIsRoot && !oldIsRoot {
                                byName[c.name] = c
                            } else if newIsRoot == oldIsRoot {
                                let newExp = c.expiresDate ?? Date.distantFuture
                                let oldExp = existing.expiresDate ?? Date.distantPast
                                if newExp >= oldExp { byName[c.name] = c }
                            }
                        } else {
                            byName[c.name] = c
                        }
                    }
                    let header = byName.values
                        .sorted { $0.name < $1.name }
                        .map { "\($0.name)=\($0.value)" }
                        .joined(separator: "; ")
                    cont.resume(returning: header)
                }
            }
        }
    }

    private static let activeVideoScanJS = #"""
    (function() {
        if (typeof window.__cuaFindActiveVideo === 'function') {
            return window.__cuaFindActiveVideo(true);
        }
        var payload = { videoUrl: '', title: document.title || '', pageUrl: window.location.href || '' };
        var vids = Array.from(document.querySelectorAll('video'));
        var vw = window.innerWidth || 390, vh = window.innerHeight || 844;
        var bestVid = null, bestScore = -1e9;
        for (var i = 0; i < vids.length; i++) {
            var v = vids[i];
            var r = v.getBoundingClientRect ? v.getBoundingClientRect() : null;
            if (!r || r.width < 60 || r.height < 60) continue;
            var visW = Math.max(0, Math.min(r.right, vw) - Math.max(r.left, 0));
            var visH = Math.max(0, Math.min(r.bottom, vh) - Math.max(r.top, 0));
            if (visW < 40 || visH < 40) continue;
            var sc = (visW * visH) / 100
                + ((!v.paused && !v.ended) ? 50000 : 0)
                + ((v.currentTime && v.currentTime > 0.1) ? 15000 : 0)
                + ((v.duration && isFinite(v.duration) && v.duration > 1) ? 5000 : 0)
                - Math.abs((r.top + r.bottom) / 2 - vh / 2) * 2;
            if (sc > bestScore) { bestScore = sc; bestVid = v; }
        }
        if (bestVid) {
            var s = bestVid.currentSrc || bestVid.src || (bestVid.querySelector('source') ? bestVid.querySelector('source').src : '');
            if (s && s.indexOf('http') === 0) payload.videoUrl = s;
        }
        if (!payload.videoUrl) {
            var m = (window.location.href || '').match(/(?:video|note|modal_id=)\/?(\d{15,22})/);
            if (m && m[1]) payload.videoUrl = 'https://www.douyin.com/video/' + m[1];
        }
        if (payload.videoUrl && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.videoSniffer) {
            window.webkit.messageHandlers.videoSniffer.postMessage(payload);
        }
        return payload;
    })();
    """#

    func scanActiveVideoNow() {
        webView?.evaluateJavaScript(Self.activeVideoScanJS, completionHandler: nil)
    }

    @MainActor
    func scanActiveVideoAsync() async -> (videoUrl: String, title: String, pageUrl: String) {
        if isNativeOverrideActive {
            return (detectedVideoURL, detectedTitle, currentPageURL)
        }
        guard let wv = webView else {
            return (detectedVideoURL, detectedTitle, currentPageURL)
        }
        return await withCheckedContinuation { cont in
            wv.evaluateJavaScript(Self.activeVideoScanJS) { [weak self] result, _ in
                if let dict = result as? [String: Any] {
                    let vUrl = (dict["videoUrl"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let title = (dict["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let pageUrl = (dict["pageUrl"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !vUrl.isEmpty { self?.detectedVideoURL = vUrl }
                    if !title.isEmpty { self?.detectedTitle = title }
                    if !pageUrl.isEmpty { self?.currentPageURL = pageUrl }
                    cont.resume(returning: (
                        vUrl.isEmpty ? (self?.detectedVideoURL ?? "") : vUrl,
                        title.isEmpty ? (self?.detectedTitle ?? "") : title,
                        pageUrl.isEmpty ? (self?.currentPageURL ?? "") : pageUrl
                    ))
                } else {
                    cont.resume(returning: (self?.detectedVideoURL ?? "", self?.detectedTitle ?? "", self?.currentPageURL ?? ""))
                }
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "videoSniffer",
              let dict = message.body as? [String: Any] else { return }
        DispatchQueue.main.async {
            if self.isNativeOverrideActive { return }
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
            "bilibili.tv",
            "www.bilibili.tv",
            "intl.bilibili.com",
            "global.bilibili.com",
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
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        preferences.preferredContentMode = desktopMode ? .desktop : .mobile
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow, preferences)
            return
        }
        // 1. Block all custom schemes (bilibili://, snssdk1128://, itms-apps://) & App Store / Bilibili download redirects
        if isBlockedAppRedirectURL(url) {
            decisionHandler(.cancel, preferences)
            return
        }
        // 1b. In PC Full mode, auto-upgrade m.douyin.com / iesdouyin.com profile links to www.douyin.com (removes 12-video wall!)
        if desktopMode {
            let abs = url.absoluteString
            let upgraded = rewriteToDesktopDouyinURL(abs)
            if upgraded != abs, let u2 = URL(string: upgraded) {
                webView.load(URLRequest(url: u2))
                decisionHandler(.cancel, preferences)
                return
            }
        }
        // 2. Intercept user-tapped links & target=_blank so iOS Universal Links NEVER jump out to Bilibili/Douyin app
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
            decisionHandler(.cancel, preferences)
            return
        }
        if navigationAction.navigationType == .linkActivated,
           let host = url.host?.lowercased(),
           (host.contains("bilibili.com") || host.contains("b23.tv") || host.contains("douyin.com")) {
            webView.load(URLRequest(url: url))
            decisionHandler(.cancel, preferences)
            return
        }
        decisionHandler(.allow, preferences)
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
                if !self.isNativeOverrideActive {
                    self.currentPageURL = u
                }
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
            if self.desktopMode {
                let vpJS = """
                (function(){
                  var m = document.querySelector('meta[name="viewport"]');
                  if (!m) { m = document.createElement('meta'); m.name = 'viewport'; document.head && document.head.appendChild(m); }
                  if (m) { m.content = 'width=1100, initial-scale=0.36, minimum-scale=0.25, maximum-scale=3.0, user-scalable=yes'; }
                })();
                """
                webView.evaluateJavaScript(vpJS, completionHandler: nil)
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

        let snifferJS = #"""
        (function() {
            if (window.__cuaSnifferInstalled) return;
            window.__cuaSnifferInstalled = true;
            window.__cuaAwemeMap = window.__cuaAwemeMap || {};
            window.__cuaUrlToAweme = window.__cuaUrlToAweme || {};

            function isMediaUrl(u) {
                if (!u || typeof u !== 'string' || u.indexOf('http') !== 0) return false;
                var l = u.toLowerCase();
                if (l.indexOf('.jpg') !== -1 || l.indexOf('.jpeg') !== -1 || l.indexOf('.png') !== -1 ||
                    l.indexOf('.webp') !== -1 || l.indexOf('.gif') !== -1 || l.indexOf('.js') !== -1 ||
                    l.indexOf('.css') !== -1 || l.indexOf('.woff') !== -1) return false;
                return l.indexOf('douyinvod') !== -1 || l.indexOf('zjcdn') !== -1 || l.indexOf('amemv') !== -1 ||
                       l.indexOf('bytecdn') !== -1 || l.indexOf('toutiaovod') !== -1 || l.indexOf('snssdk') !== -1 ||
                       l.indexOf('bytevcloud') !== -1 || l.indexOf('volccdn') !== -1 || l.indexOf('bilivideo') !== -1 ||
                       l.indexOf('akamaized') !== -1 || l.indexOf('upos-') !== -1 || l.indexOf('.mp4') !== -1 ||
                       l.indexOf('video_id=') !== -1 || l.indexOf('mime_type=video') !== -1 || l.indexOf('/video/tos/') !== -1;
            }

            function cleanTitle(t) {
                if (!t || typeof t !== 'string') return '';
                return t.replace(/\s+/g, ' ').trim().slice(0, 120);
            }

            function isGenericSearchTitle(t) {
                if (!t) return true;
                var l = t.toLowerCase();
                return l.indexOf('抖音搜索') !== -1 || l.indexOf('抖音-记录美好生活') !== -1 ||
                       l === '抖音' || l.indexOf('douyin') === 0 || l.indexOf('搜索') === 0;
            }

            function indexAwemeItem(item) {
                if (!item || typeof item !== 'object') return;
                var id = item.aweme_id || item.awemeId || item.item_id;
                if (!id) return;
                id = String(id);
                if (!/^\d{15,22}$/.test(id)) return;
                var desc = cleanTitle(item.desc || item.title || '');
                var rawDur = (item.video && item.video.duration) || item.duration || 0;
                var durSec = (typeof rawDur === 'number' && rawDur > 0) ? (rawDur >= 1000 ? rawDur / 1000.0 : rawDur) : 0;
                var urls = [];
                if (item.video) {
                    if (item.video.play_addr && Array.isArray(item.video.play_addr.url_list)) {
                        urls = urls.concat(item.video.play_addr.url_list);
                    }
                    if (Array.isArray(item.video.bit_rate) && item.video.bit_rate.length > 0) {
                        for (var b = 0; b < item.video.bit_rate.length; b++) {
                            var br = item.video.bit_rate[b];
                            if (br && br.play_addr && Array.isArray(br.play_addr.url_list)) {
                                urls = urls.concat(br.play_addr.url_list);
                            }
                        }
                    }
                    if (item.video.download_addr && Array.isArray(item.video.download_addr.url_list)) {
                        urls = urls.concat(item.video.download_addr.url_list);
                    }
                }
                var bestUrl = '';
                for (var u = 0; u < urls.length; u++) {
                    if (urls[u] && typeof urls[u] === 'string' && urls[u].indexOf('http') === 0) {
                        if (!bestUrl) bestUrl = urls[u];
                        window.__cuaUrlToAweme[urls[u]] = id;
                    }
                }
                var prev = window.__cuaAwemeMap[id] || {};
                window.__cuaAwemeMap[id] = {
                    id: id,
                    url: bestUrl || prev.url || '',
                    title: desc || prev.title || '',
                    durationSec: durSec || prev.durationSec || 0,
                    updatedAt: Date.now()
                };
            }

            // Lập chỉ mục TẤT CẢ video trong phản hồi API Douyin (KHÔNG báo cáo mù list[0] hay preload)
            function extractFromDouyinText(txt) {
                if (!txt || txt.length < 40) return;
                try {
                    var j = JSON.parse(txt);
                    if (!j || typeof j !== 'object') return;
                    if (j.aweme_detail) indexAwemeItem(j.aweme_detail);
                    if (j.aweme_info) indexAwemeItem(j.aweme_info);
                    if (Array.isArray(j.aweme_list)) {
                        for (var i = 0; i < j.aweme_list.length; i++) indexAwemeItem(j.aweme_list[i]);
                    }
                    if (j.data && Array.isArray(j.data.aweme_list)) {
                        for (var k = 0; k < j.data.aweme_list.length; k++) indexAwemeItem(j.data.aweme_list[k]);
                    }
                    if (Array.isArray(j.data)) {
                        for (var d = 0; d < j.data.length; d++) {
                            var entry = j.data[d];
                            if (!entry || typeof entry !== 'object') continue;
                            if (entry.aweme_info) indexAwemeItem(entry.aweme_info);
                            if (entry.aweme_id) indexAwemeItem(entry);
                            if (Array.isArray(entry.aweme_list)) {
                                for (var m = 0; m < entry.aweme_list.length; m++) indexAwemeItem(entry.aweme_list[m]);
                            }
                            if (entry.aweme_mix_info && Array.isArray(entry.aweme_mix_info.aweme_list)) {
                                for (var x = 0; x < entry.aweme_mix_info.aweme_list.length; x++) indexAwemeItem(entry.aweme_mix_info.aweme_list[x]);
                            }
                        }
                    }
                    if (j.cards && Array.isArray(j.cards)) {
                        for (var c = 0; c < j.cards.length; c++) {
                            if (j.cards[c] && j.cards[c].aweme) {
                                try { indexAwemeItem(typeof j.cards[c].aweme === 'string' ? JSON.parse(j.cards[c].aweme) : j.cards[c].aweme); } catch (e2) {}
                            }
                        }
                    }
                } catch (e) {}
            }

            function getVisibleActiveVideo() {
                var vids = Array.from(document.querySelectorAll('video'));
                var vw = window.innerWidth || 390;
                var vh = window.innerHeight || 844;
                var bestVid = null;
                var bestScore = -1e9;
                for (var i = 0; i < vids.length; i++) {
                    var v = vids[i];
                    var r = v.getBoundingClientRect ? v.getBoundingClientRect() : null;
                    if (!r || r.width < 60 || r.height < 60) continue;
                    var visW = Math.max(0, Math.min(r.right, vw) - Math.max(r.left, 0));
                    var visH = Math.max(0, Math.min(r.bottom, vh) - Math.max(r.top, 0));
                    if (visW < 40 || visH < 40) continue;
                    try {
                        var cs = window.getComputedStyle(v);
                        if (cs && (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0')) continue;
                    } catch (e) {}
                    var s = v.currentSrc || v.src || (v.querySelector('source') ? v.querySelector('source').src : '');
                    var distY = Math.abs((r.top + r.bottom) / 2 - vh / 2);
                    var score = (visW * visH) / 100
                        + ((!v.paused && !v.ended) ? 50000 : 0)
                        + ((v.currentTime && v.currentTime > 0.1) ? 15000 : 0)
                        + ((v.duration && isFinite(v.duration) && v.duration > 1) ? 5000 : 0)
                        + ((s && s.indexOf('http') === 0) ? 2000 : 0)
                        - distY * 2;
                    if (score > bestScore) {
                        bestScore = score;
                        bestVid = v;
                    }
                }
                return bestVid;
            }

            function extractAwemeIdFromAncestors(el) {
                var cur = el;
                for (var depth = 0; depth < 12 && cur && cur !== document.body; depth++) {
                    if (cur.getAttribute) {
                        var attrs = ['data-aweme-id', 'data-e2e-vid', 'data-vid', 'data-item-id', 'aweme-id'];
                        for (var a = 0; a < attrs.length; a++) {
                            var val = cur.getAttribute(attrs[a]) || '';
                            if (/^\d{15,22}$/.test(val)) return val;
                        }
                        var idAttr = cur.getAttribute('id') || '';
                        var im = idAttr.match(/(\d{15,22})/);
                        if (im && im[1]) return im[1];
                    }
                    // Chỉ quét link /video/ bên trong thẻ card chứa đúng 1 video này
                    if (depth <= 6 && cur.querySelectorAll) {
                        var vCount = cur.querySelectorAll('video').length;
                        if (vCount === 1) {
                            var link = cur.querySelector('a[href*="/video/"]');
                            if (link) {
                                var lh = link.getAttribute('href') || '';
                                var lm = lh.match(/\/video\/(\d{15,22})/);
                                if (lm && lm[1]) return lm[1];
                            }
                        }
                    }
                    // Thử đọc awemeId từ React props/fiber nếu Douyin ẩn trên DOM
                    try {
                        var keys = Object.keys(cur);
                        for (var k = 0; k < keys.length; k++) {
                            var kn = keys[k];
                            if (kn.indexOf('__reactProps$') === 0 || kn.indexOf('__reactFiber$') === 0) {
                                var obj = cur[kn];
                                var cand = obj && (obj.awemeId || obj.aweme_id ||
                                    (obj.awemeInfo && (obj.awemeInfo.awemeId || obj.awemeInfo.aweme_id)) ||
                                    (obj.memoizedProps && (obj.memoizedProps.awemeId || obj.memoizedProps.aweme_id ||
                                        (obj.memoizedProps.awemeInfo && (obj.memoizedProps.awemeInfo.awemeId || obj.memoizedProps.awemeInfo.aweme_id)) ||
                                        (obj.memoizedProps.data && (obj.memoizedProps.data.awemeId || obj.memoizedProps.data.aweme_id)))));
                                if (cand && /^\d{15,22}$/.test(String(cand))) return String(cand);
                            }
                        }
                    } catch (e) {}
                    cur = cur.parentElement;
                }
                return '';
            }

            function extractCardTitle(el) {
                var cur = el;
                for (var depth = 0; depth < 8 && cur && cur !== document.body; depth++) {
                    if (cur.querySelectorAll && cur.querySelectorAll('video').length === 1) {
                        var sels = ['[data-e2e="video-desc"]', '[data-e2e="detail-video-info"] h1', '[class*="video-info-detail"]', '[class*="desc"]', 'h1'];
                        for (var s = 0; s < sels.length; s++) {
                            var node = cur.querySelector(sels[s]);
                            if (node && node.innerText) {
                                var txt = cleanTitle(node.innerText);
                                if (txt.length >= 4 && !isGenericSearchTitle(txt)) return txt;
                            }
                        }
                    }
                    cur = cur.parentElement;
                }
                return '';
            }

            function matchByDuration(targetDurSec) {
                if (!targetDurSec || !isFinite(targetDurSec) || targetDurSec < 2) return null;
                var map = window.__cuaAwemeMap || {};
                var ids = Object.keys(map);
                var best = null;
                var bestDiff = 3.5; // sai số tối đa 3.5 giây để không bao giờ nhầm video khác
                for (var i = 0; i < ids.length; i++) {
                    var item = map[ids[i]];
                    if (!item || !item.durationSec) continue;
                    var diff = Math.abs(item.durationSec - targetDurSec);
                    if (diff < bestDiff - 0.25 || (Math.abs(diff - bestDiff) <= 0.25 && best && item.updatedAt > best.updatedAt)) {
                        bestDiff = diff;
                        best = item;
                    }
                }
                return best;
            }

            function findNearestVisibleDomAwemeId() {
                var vw = window.innerWidth || 390, vh = window.innerHeight || 844;
                var els = document.querySelectorAll('[data-aweme-id], [data-e2e-vid], a[href*="/video/"]');
                var bestId = '', bestDist = 1e9;
                for (var i = 0; i < els.length; i++) {
                    var el = els[i];
                    var r = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
                    if (!r || r.width < 20 || r.height < 20) continue;
                    if (r.bottom < 0 || r.top > vh || r.right < 0 || r.left > vw) continue;
                    var id = el.getAttribute('data-aweme-id') || el.getAttribute('data-e2e-vid') || '';
                    if (!/^\d{15,22}$/.test(id)) {
                        var lh = el.getAttribute('href') || '';
                        var lm = lh.match(/\/video\/(\d{15,22})/);
                        id = (lm && lm[1]) ? lm[1] : '';
                    }
                    if (!id) continue;
                    var dist = Math.abs((r.top + r.bottom) / 2 - vh / 2);
                    if (dist < bestDist) { bestDist = dist; bestId = id; }
                }
                return bestId;
            }

            window.__cuaFindActiveVideo = function(forcePost) {
                var pageUrl = window.location.href || '';
                var activeVid = getVisibleActiveVideo();
                var bestUrl = '';
                var bestTitle = '';
                var cardTitle = activeVid ? extractCardTitle(activeVid) : '';

                // 1. Ưu tiên tuyệt đối: src HTTP trực tiếp trên chính thẻ <video> đang hiển thị
                if (activeVid) {
                    var directSrc = activeVid.currentSrc || activeVid.src || (activeVid.querySelector('source') ? activeVid.querySelector('source').src : '');
                    if (directSrc && directSrc.indexOf('http') === 0 && isMediaUrl(directSrc)) {
                        bestUrl = directSrc;
                        var mappedId = window.__cuaUrlToAweme[directSrc] || '';
                        if (mappedId && window.__cuaAwemeMap[mappedId] && window.__cuaAwemeMap[mappedId].title) {
                            bestTitle = window.__cuaAwemeMap[mappedId].title;
                        }
                    }
                }

                // 2. Xác định aweme_id từ URL trang (modal_id / /video/) hoặc tổ tiên của activeVid
                var hrefMatch = pageUrl.match(/(?:video|note|modal_id=)\/?(\d{15,22})/);
                var awemeId = (activeVid ? extractAwemeIdFromAncestors(activeVid) : '') || (hrefMatch && hrefMatch[1] ? hrefMatch[1] : '');
                if (!bestUrl && awemeId) {
                    var itemById = window.__cuaAwemeMap[awemeId];
                    if (itemById && itemById.url) {
                        bestUrl = itemById.url;
                        bestTitle = itemById.title || bestTitle;
                    } else {
                        bestUrl = 'https://www.douyin.com/video/' + awemeId;
                        if (itemById && itemById.title) bestTitle = itemById.title;
                    }
                }

                // 3. Nếu activeVid dùng blob: (MSE) và chưa có aweme_id, khớp CHÍNH XÁC theo thời lượng (duration) trong __cuaAwemeMap
                if (!bestUrl && activeVid && activeVid.duration && isFinite(activeVid.duration) && activeVid.duration > 2) {
                    var durMatch = matchByDuration(activeVid.duration);
                    if (durMatch) {
                        bestUrl = durMatch.url || ('https://www.douyin.com/video/' + durMatch.id);
                        bestTitle = durMatch.title || bestTitle;
                    }
                }

                // 4. Nếu vẫn chưa có và tìm được tiêu đề card trên màn hình, thử khớp trong __cuaAwemeMap
                if (!bestUrl && cardTitle) {
                    var mapKeys = Object.keys(window.__cuaAwemeMap || {});
                    for (var mk = 0; mk < mapKeys.length; mk++) {
                        var it = window.__cuaAwemeMap[mapKeys[mk]];
                        if (it && it.title && (it.title.indexOf(cardTitle.slice(0, 18)) !== -1 || cardTitle.indexOf(it.title.slice(0, 18)) !== -1)) {
                            bestUrl = it.url || ('https://www.douyin.com/video/' + it.id);
                            bestTitle = it.title;
                            break;
                        }
                    }
                }

                // 5. Fallback: phần tử aweme_id đang hiện gần tâm màn hình nhất (KHÔNG bao giờ lấy links[0])
                if (!bestUrl) {
                    var nearId = findNearestVisibleDomAwemeId();
                    if (nearId) {
                        var nearItem = window.__cuaAwemeMap[nearId];
                        bestUrl = (nearItem && nearItem.url) ? nearItem.url : ('https://www.douyin.com/video/' + nearId);
                        if (nearItem && nearItem.title) bestTitle = nearItem.title;
                    }
                }

                // 6. Chỉ dùng performance entries khi KHÔNG có thẻ <video> nào trên màn hình (trang không phải feed Douyin)
                if (!bestUrl && !activeVid && window.performance && performance.getEntriesByType) {
                    var entries = performance.getEntriesByType('resource') || [];
                    for (var j = entries.length - 1; j >= 0; j--) {
                        var n = entries[j] && entries[j].name ? entries[j].name : '';
                        if (isMediaUrl(n)) { bestUrl = n; break; }
                    }
                }

                if (!bestTitle) bestTitle = cardTitle;
                if (!bestTitle && awemeId && window.__cuaAwemeMap[awemeId] && window.__cuaAwemeMap[awemeId].title) {
                    bestTitle = window.__cuaAwemeMap[awemeId].title;
                }
                if (!bestTitle && activeVid && activeVid.duration && isFinite(activeVid.duration)) {
                    var dmTitle = matchByDuration(activeVid.duration);
                    if (dmTitle && dmTitle.title) bestTitle = dmTitle.title;
                }
                if (!bestTitle) bestTitle = cleanTitle(document.title || '');

                var payload = { videoUrl: bestUrl || '', title: bestTitle, pageUrl: pageUrl };
                if ((forcePost || bestUrl) && bestUrl && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.videoSniffer) {
                    window.webkit.messageHandlers.videoSniffer.postMessage(payload);
                }
                return payload;
            };

            // Hook fetch CHỈ để lập chỉ mục JSON API Douyin (không báo cáo mù link preload nền)
            if (window.fetch) {
                var origFetch = window.fetch;
                window.fetch = function() {
                    var arg0 = arguments[0];
                    var reqUrl = (typeof arg0 === 'string') ? arg0 : (arg0 && arg0.url ? arg0.url : '');
                    return origFetch.apply(this, arguments).then(function(resp) {
                        try {
                            if (reqUrl && (reqUrl.indexOf('/aweme/') !== -1 || reqUrl.indexOf('search') !== -1 || reqUrl.indexOf('feed') !== -1 || reqUrl.indexOf('mix') !== -1)) {
                                resp.clone().text().then(extractFromDouyinText).catch(function(){});
                            }
                        } catch (e) {}
                        return resp;
                    });
                };
            }

            // Hook XMLHttpRequest CHỈ để lập chỉ mục JSON API Douyin
            if (window.XMLHttpRequest) {
                var origOpen = XMLHttpRequest.prototype.open;
                XMLHttpRequest.prototype.open = function(m, u) {
                    this.__cuaUrl = u || '';
                    return origOpen.apply(this, arguments);
                };
                var origSend = XMLHttpRequest.prototype.send;
                XMLHttpRequest.prototype.send = function() {
                    this.addEventListener('load', function() {
                        try {
                            var u = this.__cuaUrl || '';
                            if (u.indexOf('/aweme/') !== -1 || u.indexOf('search') !== -1 || u.indexOf('feed') !== -1 || u.indexOf('mix') !== -1) {
                                extractFromDouyinText(this.responseText || '');
                            }
                        } catch (e) {}
                    });
                    return origSend.apply(this, arguments);
                };
            }

            // Quét định kỳ 1 giây CHỈ báo cáo đúng video đang hiển thị trên màn hình
            setInterval(function() {
                try { window.__cuaFindActiveVideo(false); } catch (e) {}
            }, 1000);
        })();
        """#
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
            // On Bilibili mobile: hide "Mở App / APP内打开 / 请至哔哩哔哩APP内体验" banners & track SPA URL changes
            if (location.hostname.indexOf('bilibili.com') !== -1) {
                var style = document.createElement('style');
                style.textContent = [
                    '.m-nav-openapp, .m-float-openapp, .open-app-btn, .launch-app-btn, .bili-open-app, .download-app-bar, .open-app-dialog, .m-video-main-launchapp, .m-toast, [class*="openapp"], [class*="open-app"], [class*="launch-app"], [class*="call-app"] { display: none !important; pointer-events: none !important; opacity: 0 !important; }'
                ].join(' ');
                (document.head || document.documentElement).appendChild(style);

                var __cuaLastBiliHref = '';
                function __cuaCleanBiliNags() {
                    try {
                        if (location.href !== __cuaLastBiliHref) {
                            __cuaLastBiliHref = location.href;
                            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.videoSniffer) {
                                window.webkit.messageHandlers.videoSniffer.postMessage({ pageUrl: location.href });
                            }
                        }
                        var nodes = document.querySelectorAll('div, span, a, button');
                        for (var i = 0; i < nodes.length; i++) {
                            var n = nodes[i];
                            if (!n || n.id === 'cua-bili-native-wrap' || n.id === 'cua-bili-native-video') continue;
                            var t = (n.innerText || '').trim();
                            if (t.length > 0 && t.length <= 28 && (t.indexOf('请至哔哩哔哩APP内体验') !== -1 || t.indexOf('APP内打开') !== -1 || t.indexOf('App内打开') !== -1 || t === '打开App')) {
                                var cs = window.getComputedStyle(n);
                                if (cs && (cs.position === 'fixed' || cs.position === 'absolute' || t.indexOf('请至哔哩哔哩APP内体验') !== -1)) {
                                    n.style.setProperty('display', 'none', 'important');
                                }
                            }
                        }
                    } catch (e) {}
                }
                setInterval(__cuaCleanBiliNags, 600);
                setTimeout(__cuaCleanBiliNags, 150);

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
                        if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.videoSniffer) {
                            window.webkit.messageHandlers.videoSniffer.postMessage({
                                pageUrl: 'https://m.bilibili.com/video/' + bvFound
                            });
                        }
                        return false;
                    }
                }, true);
            }
        })();
        """
        let antiJumpScript = WKUserScript(source: antiJumpJS, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        config.userContentController.addUserScript(antiJumpScript)

        let script = WKUserScript(source: snifferJS, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        config.userContentController.addUserScript(script)
        config.userContentController.add(controller, name: "videoSniffer")

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = controller
        wv.uiDelegate = controller
        wv.allowsBackForwardNavigationGestures = true
        wv.configuration.defaultWebpagePreferences.preferredContentMode = controller.desktopMode ? .desktop : .mobile
        wv.customUserAgent = controller.desktopMode ? DouyinWebController.desktopUA : DouyinWebController.mobileUA
        controller.webView = wv

        if let initialURL = URL(string: controller.currentPageURL) {
            wv.load(URLRequest(url: initialURL))
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}



// MARK: - Local 127.0.0.1 HTTP Proxy for Bilibili DASH (.m4s -> .mp4/.m4a with video/mp4 MIME & Referer!)
// Fixes iOS AVURLAsset rejecting remote .m4s URLs (application/octet-stream) so 3+ hour videos play natively!
private final class BiliLocalDASHProxy {
    static let shared = BiliLocalDASHProxy()

    private struct StreamSpec {
        let upstreamURL: URL
        let contentType: String
        let headers: [String: String]
    }

    private let lock = NSLock()
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var routes: [String: StreamSpec] = [:]
    private var staticRoutes: [String: (data: Data, contentType: String)] = [:]
    private let queue = DispatchQueue(label: "com.cuavietsub.bili.dashproxy", qos: .userInitiated)

    private init() {}

    func ensureStarted() -> UInt16 {
        lock.lock()
        if port > 0 && listener != nil {
            let p = port
            lock.unlock()
            return p
        }
        lock.unlock()

        let sem = DispatchSemaphore(value: 0)
        var resolvedPort: UInt16 = 0
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
            let l = try NWListener(using: params)
            l.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let p = l.port?.rawValue {
                        self?.lock.lock()
                        self?.port = p
                        self?.lock.unlock()
                        resolvedPort = p
                    }
                    sem.signal()
                case .failed, .cancelled:
                    self?.lock.lock()
                    self?.port = 0
                    self?.listener = nil
                    self?.lock.unlock()
                    sem.signal()
                default:
                    break
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            lock.lock()
            self.listener = l
            lock.unlock()
            l.start(queue: queue)
            _ = sem.wait(timeout: .now() + 2.0)
        } catch {
            return 0
        }
        return resolvedPort
    }

    func registerSingle(mediaURL: URL, contentType: String = "video/mp4", ext: String = "mp4", headers: [String: String]) -> URL? {
        let p = ensureStarted()
        guard p > 0 else { return nil }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        let path = "/bili/\(token)/seg.\(ext)"
        lock.lock()
        if routes.count > 60 { routes.removeAll() }
        routes[path] = StreamSpec(upstreamURL: mediaURL, contentType: contentType, headers: headers)
        lock.unlock()
        return URL(string: "http://127.0.0.1:\(p)\(path)")
    }

    func registerHLSBundle(
        videoURL: URL,
        audioURL: URL,
        videoPlaylist: String,
        audioPlaylist: String,
        masterPlaylist: String,
        headers: [String: String]
    ) -> URL? {
        let p = ensureStarted()
        guard p > 0 else { return nil }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        let base = "/bili/\(token)"
        let mPath = "\(base)/master.m3u8"
        let vpPath = "\(base)/video.m3u8"
        let apPath = "\(base)/audio.m3u8"
        let vPath = "\(base)/video.m4s"
        let aPath = "\(base)/audio.m4s"
        lock.lock()
        if routes.count > 40 { routes.removeAll() }
        if staticRoutes.count > 60 { staticRoutes.removeAll() }
        routes[vPath] = StreamSpec(upstreamURL: videoURL, contentType: "video/mp4", headers: headers)
        routes[aPath] = StreamSpec(upstreamURL: audioURL, contentType: "audio/mp4", headers: headers)
        staticRoutes[mPath] = (Data(masterPlaylist.utf8), "application/vnd.apple.mpegurl")
        staticRoutes[vpPath] = (Data(videoPlaylist.utf8), "application/vnd.apple.mpegurl")
        staticRoutes[apPath] = (Data(audioPlaylist.utf8), "application/vnd.apple.mpegurl")
        lock.unlock()
        return URL(string: "http://127.0.0.1:\(p)\(mPath)")
    }

    func registerPair(videoURL: URL, audioURL: URL, headers: [String: String]) -> (video: URL, audio: URL)? {
        let p = ensureStarted()
        guard p > 0 else { return nil }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        let vPath = "/bili/\(token)/video.mp4"
        let aPath = "/bili/\(token)/audio.m4a"
        lock.lock()
        if routes.count > 40 { routes.removeAll() }
        routes[vPath] = StreamSpec(upstreamURL: videoURL, contentType: "video/mp4", headers: headers)
        routes[aPath] = StreamSpec(upstreamURL: audioURL, contentType: "audio/mp4", headers: headers)
        lock.unlock()
        guard let lv = URL(string: "http://127.0.0.1:\(p)\(vPath)"),
              let la = URL(string: "http://127.0.0.1:\(p)\(aPath)") else { return nil }
        return (lv, la)
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHTTPRequest(conn: conn, buffer: Data())
    }

    private func receiveHTTPRequest(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self = self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }
            var acc = buffer
            if let d = data { acc.append(d) }
            if let sep = acc.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = acc[..<sep.lowerBound]
                self.processRequest(headerData: headerData, conn: conn)
                return
            }
            if isComplete || acc.count > 32768 {
                conn.cancel()
                return
            }
            self.receiveHTTPRequest(conn: conn, buffer: acc)
        }
    }

    private func processRequest(headerData: Data, conn: NWConnection) {
        guard let reqText = String(data: headerData, encoding: .utf8) else {
            conn.cancel(); return
        }
        let lines = reqText.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else { conn.cancel(); return }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { conn.cancel(); return }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let pathOnly = rawPath.split(separator: "?").first.map(String.init) ?? rawPath

        var rangeHeader: String? = nil
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = line.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        lock.lock()
        let staticEntry = staticRoutes[pathOnly]
        let spec = routes[pathOnly]
        lock.unlock()

        if let st = staticEntry {
            let head = "HTTP/1.1 200 OK\r\nContent-Type: \(st.contentType)\r\nContent-Length: \(st.data.count)\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
            var payload = Data(head.utf8)
            if method != "HEAD" { payload.append(st.data) }
            conn.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        guard let spec = spec else {
            let resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        var upstreamReq = URLRequest(url: spec.upstreamURL)
        // Bilibili CDN frequently rejects HEAD with 403; translate HEAD -> GET Range: bytes=0-0 and return real Content-Length
        upstreamReq.httpMethod = "GET"
        upstreamReq.httpShouldHandleCookies = false
        upstreamReq.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        upstreamReq.timeoutInterval = 30
        for (k, v) in spec.headers {
            upstreamReq.setValue(v, forHTTPHeaderField: k)
        }
        if method == "HEAD" {
            upstreamReq.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        } else if let rng = rangeHeader, !rng.isEmpty {
            upstreamReq.setValue(rng, forHTTPHeaderField: "Range")
        }

        let relay = BiliProxyRelay(conn: conn, contentType: spec.contentType, isHead: method == "HEAD", headers: spec.headers)
        relay.start(request: upstreamReq)
    }
}

private final class BiliProxyRelay: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    private let conn: NWConnection
    private let contentType: String
    private let isHead: Bool
    private let extraHeaders: [String: String]
    private var session: URLSession?
    private var finished = false

    init(conn: NWConnection, contentType: String, isHead: Bool, headers: [String: String]) {
        self.conn = conn
        self.contentType = contentType
        self.isHead = isHead
        self.extraHeaders = headers
        super.init()
    }

    func start(request: URLRequest) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 3600
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        self.session = s
        conn.stateUpdateHandler = { [weak self] st in
            if case .cancelled = st { self?.cleanup() }
            if case .failed(_) = st { self?.cleanup() }
        }
        let task = s.dataTask(with: request)
        task.resume()
    }

    private func cleanup() {
        if finished { return }
        finished = true
        session?.invalidateAndCancel()
        session = nil
    }

    // Preserve Referer/Origin/UA across CDN 302 redirects!
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        var redirected = request
        for (k, v) in extraHeaders {
            redirected.setValue(v, forHTTPHeaderField: k)
        }
        completionHandler(redirected)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            conn.cancel()
            completionHandler(.cancel)
            return
        }
        if finished {
            completionHandler(.cancel)
            return
        }
        let rawStatus = http.statusCode
        let cr = http.value(forHTTPHeaderField: "Content-Range")
        var totalLength: String? = nil
        if let cr = cr, let slashIdx = cr.lastIndex(of: "/") {
            let tail = cr[cr.index(after: slashIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if Int64(tail) != nil { totalLength = tail }
        }
        if isHead {
            let headStatus = (rawStatus == 206 || rawStatus == 200) ? 200 : rawStatus
            let reason = HTTPURLResponse.localizedString(forStatusCode: headStatus)
            var head = "HTTP/1.1 \(headStatus) \(reason)\r\n"
            head += "Content-Type: \(contentType)\r\n"
            head += "Accept-Ranges: bytes\r\n"
            if let total = totalLength {
                head += "Content-Length: \(total)\r\n"
            } else if let cl = http.value(forHTTPHeaderField: "Content-Length") {
                head += "Content-Length: \(cl)\r\n"
            }
            head += "Connection: close\r\n\r\n"
            finished = true
            conn.send(content: Data(head.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.conn.cancel()
                self?.cleanup()
            })
            completionHandler(.cancel)
            return
        }
        let reason = HTTPURLResponse.localizedString(forStatusCode: rawStatus)
        var head = "HTTP/1.1 \(rawStatus) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Accept-Ranges: bytes\r\n"
        if let cr = cr {
            head += "Content-Range: \(cr)\r\n"
        }
        if let cl = http.value(forHTTPHeaderField: "Content-Length") {
            head += "Content-Length: \(cl)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        conn.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] err in
            if err != nil {
                self?.cleanup()
                self?.conn.cancel()
            }
        })
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if finished || data.isEmpty { return }
        conn.send(content: data, completion: .contentProcessed { [weak self] err in
            if err != nil {
                self?.cleanup()
                self?.conn.cancel()
            }
        })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if finished { return }
        finished = true
        conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.conn.cancel()
            self?.cleanup()
        })
    }
}


// MARK: - Bilibili Guest Fingerprint Cookie Provider (buvid3/buvid4 - unlocks full-length DASH without login!)
private actor BiliGuestCookieManager {
    static let shared = BiliGuestCookieManager()

    private var cachedBuvid3: String = ""
    private var cachedBuvid4: String = ""
    private var cachedAt: Date = .distantPast

    func enrichedCookie(base: String) async -> String {
        var result = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.contains("buvid3=") && result.contains("b_nut=") {
            return result
        }
        if cachedBuvid3.isEmpty || Date().timeIntervalSince(cachedAt) > 21600 {
            if let url = URL(string: "https://api.bilibili.com/x/frontend/finger/spi") {
                var req = URLRequest(url: url, timeoutInterval: 10)
                req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
                req.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
                if let (data, _) = try? await URLSession.shared.data(for: req),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let d = json["data"] as? [String: Any] {
                    if let b3 = d["b_3"] as? String, !b3.isEmpty { cachedBuvid3 = b3 }
                    if let b4 = d["b_4"] as? String, !b4.isEmpty { cachedBuvid4 = b4 }
                    cachedAt = Date()
                }
            }
            if cachedBuvid3.isEmpty {
                cachedBuvid3 = "\(UUID().uuidString)infoc"
                cachedAt = Date()
            }
        }
        var extras: [String] = []
        if !result.contains("buvid3=") && !cachedBuvid3.isEmpty {
            extras.append("buvid3=\(cachedBuvid3)")
        }
        if !result.contains("buvid4=") && !cachedBuvid4.isEmpty {
            extras.append("buvid4=\(cachedBuvid4)")
        }
        if !result.contains("b_nut=") {
            extras.append("b_nut=\(Int(Date().timeIntervalSince1970))")
        }
        if !result.contains("CURRENT_FNVAL=") {
            extras.append("CURRENT_FNVAL=4048")
        }
        if !result.contains("CURRENT_QUALITY=") {
            extras.append("CURRENT_QUALITY=64")
        }
        if extras.isEmpty { return result }
        return result.isEmpty ? extras.joined(separator: "; ") : "\(result); \(extras.joined(separator: "; "))"
    }
}

// MARK: - Bilibili WBI Request Signer (Unlocks full-length DASH fnval=16 on /x/player/wbi/playurl!)
private actor BiliWBISigner {
    static let shared = BiliWBISigner()

    private static let mixinKeyEncTab: [Int] = [
        46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
        27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
        37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
        22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52
    ]

    private var cachedMixinKey: String = ""
    private var cachedAt: Date = .distantPast

    private func fetchMixinKey(cookieHeader: String) async -> String? {
        if !cachedMixinKey.isEmpty && Date().timeIntervalSince(cachedAt) < 1800 {
            return cachedMixinKey
        }
        guard let url = URL(string: "https://api.bilibili.com/x/web-interface/nav") else { return nil }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let sess = URLSession(configuration: cfg)
        defer { sess.finishTasksAndInvalidate() }
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.httpShouldHandleCookies = false
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        if !cookieHeader.isEmpty { req.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }
        guard let (data, _) = try? await sess.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = json["data"] as? [String: Any],
              let wbiImg = d["wbi_img"] as? [String: Any],
              let imgURL = wbiImg["img_url"] as? String,
              let subURL = wbiImg["sub_url"] as? String else { return nil }

        func keyPart(_ s: String) -> String {
            let last = s.split(separator: "/").last.map(String.init) ?? ""
            return last.split(separator: ".").first.map(String.init) ?? ""
        }
        let raw = Array(keyPart(imgURL) + keyPart(subURL))
        guard raw.count >= 64 else { return nil }
        let mixed = String(Self.mixinKeyEncTab.prefix(32).map { raw[$0] })
        cachedMixinKey = mixed
        cachedAt = Date()
        return mixed
    }

    func signedQuery(params: [String: String], cookieHeader: String) async -> String? {
        guard let mixinKey = await fetchMixinKey(cookieHeader: cookieHeader) else { return nil }
        var all = params
        all["wts"] = String(Int(Date().timeIntervalSince1970))
        let badChars = CharacterSet(charactersIn: "!'()*")
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        let sortedKeys = all.keys.sorted()
        let query = sortedKeys.map { k -> String in
            let cleaned = (all[k] ?? "").components(separatedBy: badChars).joined()
            let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let ev = cleaned.addingPercentEncoding(withAllowedCharacters: allowed) ?? cleaned
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
        let digest = Insecure.MD5.hash(data: Data((query + mixinKey).utf8))
        let wRid = digest.map { String(format: "%02x", $0) }.joined()
        return "\(query)&w_rid=\(wRid)"
    }
}

struct BiliRelatedVideo: Identifiable {
    let id: String
    let bvid: String
    let aid: Int64
    let title: String
    let picURL: String
    let author: String
    let durationSec: Int
    let viewCount: Int

    var durationText: String {
        let total = max(0, durationSec)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    var viewText: String {
        if viewCount >= 10000 {
            return String(format: "%.1f万", Double(viewCount) / 10000.0)
        }
        return "\(max(0, viewCount))"
    }
}

private final class BiliThumbCache {
    static let shared = NSCache<NSString, UIImage>()
}

private struct BiliThumbImage: View {
    let urlString: String
    @State private var uiImage: UIImage? = nil

    var body: some View {
        ZStack {
            Color(UIColor.secondarySystemBackground)
            if let img = uiImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "play.rectangle.fill")
                    .font(.title3)
                    .foregroundColor(.gray.opacity(0.45))
            }
        }
        .clipped()
        .onAppear { loadIfNeeded() }
        .onChange(of: urlString) { _ in
            uiImage = nil
            loadIfNeeded()
        }
    }

    private func loadIfNeeded() {
        let key = urlString as NSString
        if let cached = BiliThumbCache.shared.object(forKey: key) {
            uiImage = cached
            return
        }
        guard let url = URL(string: urlString) else { return }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data = data, let img = UIImage(data: data) else { return }
            BiliThumbCache.shared.setObject(img, forKey: key)
            DispatchQueue.main.async {
                self.uiImage = img
            }
        }.resume()
    }
}

private struct DouyinLoginWebView: UIViewRepresentable {
    let urlString: String
    let desktopMode: Bool
    let onCookiesChanged: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCookiesChanged: onCookiesChanged)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences.preferredContentMode = desktopMode ? .desktop : .mobile

        // Force wide desktop viewport when desktopMode is ON so Douyin ALWAYS displays the QR code (扫码登录)!
        let desktopViewportJS = """
        (function(){
          if (window.__cuaDesktopViewportApplied) return;
          window.__cuaDesktopViewportApplied = true;
          function applyVP(){
            var m = document.querySelector('meta[name="viewport"]');
            if (!m) { m = document.createElement('meta'); m.name = 'viewport'; document.head && document.head.appendChild(m); }
            if (m) { m.content = 'width=1180, initial-scale=0.33, minimum-scale=0.25, maximum-scale=3.0, user-scalable=yes'; }
          }
          if (document.head) applyVP();
          document.addEventListener('DOMContentLoaded', applyVP);
          setTimeout(applyVP, 600);
        })();
        """
        if desktopMode {
            let vpScript = WKUserScript(source: desktopViewportJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
            config.userContentController.addUserScript(vpScript)
        }

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = context.coordinator
        wv.uiDelegate = context.coordinator
        wv.allowsBackForwardNavigationGestures = true
        wv.customUserAgent = desktopMode
            ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"
            : "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
        context.coordinator.lastLoadedURL = urlString
        context.coordinator.lastDesktopMode = desktopMode
        if let u = URL(string: urlString) {
            wv.load(URLRequest(url: u))
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.lastDesktopMode != desktopMode || context.coordinator.lastLoadedURL != urlString {
            context.coordinator.lastDesktopMode = desktopMode
            context.coordinator.lastLoadedURL = urlString
            uiView.configuration.defaultWebpagePreferences.preferredContentMode = desktopMode ? .desktop : .mobile
            uiView.customUserAgent = desktopMode
                ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"
                : "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
            if let u = URL(string: urlString) {
                uiView.load(URLRequest(url: u))
            }
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let onCookiesChanged: () -> Void
        var lastLoadedURL: String = ""
        var lastDesktopMode: Bool = true

        init(onCookiesChanged: @escaping () -> Void) {
            self.onCookiesChanged = onCookiesChanged
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            preferences: WKWebpagePreferences,
            decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
        ) {
            preferences.preferredContentMode = lastDesktopMode ? .desktop : .mobile
            if let url = navigationAction.request.url {
                let scheme = (url.scheme ?? "").lowercased()
                if scheme != "http" && scheme != "https" && scheme != "about" {
                    decisionHandler(.cancel, preferences)
                    return
                }
                let host = (url.host ?? "").lowercased()
                if host.contains("apps.apple.com") || host.contains("itunes.apple.com") {
                    decisionHandler(.cancel, preferences)
                    return
                }
            }
            decisionHandler(.allow, preferences)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if lastDesktopMode {
                let js = """
                (function(){
                  var m = document.querySelector('meta[name="viewport"]');
                  if (!m) { m = document.createElement('meta'); m.name = 'viewport'; document.head && document.head.appendChild(m); }
                  if (m) { m.content = 'width=1180, initial-scale=0.33, minimum-scale=0.25, maximum-scale=3.0, user-scalable=yes'; }
                })();
                """
                webView.evaluateJavaScript(js, completionHandler: nil)
            }
            onCookiesChanged()
        }
    }
}

struct DouyinBrowserView: View {
    @EnvironmentObject var storage: FileStorageManager
    @EnvironmentObject var settings: AppSettings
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
    @State private var activeDownloadTask: Task<Void, Never>? = nil
    @State private var verifiedPreviewStreamURL: String = ""
    @State private var verifiedPreviewPageURL: String = ""
    @State private var verifiedPreviewTitle: String = ""
    @State private var verifiedPreviewAt: Date = .distantPast
    @State private var downloadMessage: String = ""
    @State private var queue: [DouyinQueueItem] = []
    @State private var showQueueSheet: Bool = false
    @State private var selectedQueueIDs: Set<UUID> = []
    @State private var showPasteLinkAlert: Bool = false
    @State private var pastedDouyinLink: String = ""
    @State private var isMerging: Bool = false
    @State private var mergeProgressText: String = ""
    @State private var lastInjectedBiliKey: String = ""
    @State private var showInlineBiliPlayer: Bool = false
    @State private var inlineBiliPlayer: AVPlayer? = nil
    @State private var inlineBiliTitle: String = ""
    @State private var inlineBiliLoading: Bool = false
    @State private var inlineBiliError: String = ""
    @State private var inlineBiliRelated: [BiliRelatedVideo] = []
    @State private var inlineBiliRelatedLoading: Bool = false
    @State private var inlineBiliHistory: [(bvid: String, title: String)] = []
    @State private var inlineBiliLoadID: UUID = UUID()
    @State private var inlineBiliLoadTask: Task<Void, Never>? = nil
    @StateObject private var savedTypesStore = SavedVideoTypeStore.shared
    @State private var showSaveTypeSheet: Bool = false
    @State private var showSavedTypesManager: Bool = false
    @State private var showDouyinLoginSheet: Bool = false
    @State private var isDouyinLoggedIn: Bool = false
    @State private var douyinLoginDesktopMode: Bool = true
    @State private var saveTypeLabelDraft: String = ""
    @State private var saveTypeQueryDraft: String = ""
    @State private var saveTypePlatformDraft: String = "all"
    @State private var saveTypeURLDraft: String = ""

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
                        if web.canGoBack || (platform == .bilibili && showInlineBiliPlayer) {
                            Button {
                                if platform == .bilibili && showInlineBiliPlayer {
                                    if inlineBiliHistory.count > 1 {
                                        inlineBiliHistory.removeLast()
                                        if let prev = inlineBiliHistory.last {
                                            playBilibiliByID(bvid: prev.bvid, title: prev.title, pushHistory: false)
                                        }
                                    } else {
                                        closeInlineBiliPlayer(navigateBackIfVideo: true)
                                    }
                                } else {
                                    web.goBack()
                                }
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
                                closeInlineBiliPlayer(navigateBackIfVideo: false)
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

                        if platform == .douyin {
                            Button {
                                showDouyinLoginSheet = true
                                refreshDouyinLoginStatus()
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: isDouyinLoggedIn ? "person.crop.circle.badge.checkmark" : "person.crop.circle.badge.plus")
                                        .font(.caption2.weight(.bold))
                                    Text(isDouyinLoggedIn ? "Đã ĐN" : "ĐN")
                                        .font(.caption2.weight(.bold))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 8)
                                .background(isDouyinLoggedIn ? Color.green.opacity(0.22) : Color.cyan.opacity(0.22))
                                .foregroundColor(isDouyinLoggedIn ? .green : .cyan)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }

                            Button {
                                douyinWeb.setDesktopMode(!douyinWeb.desktopMode, reloadNow: true)
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: douyinWeb.desktopMode ? "desktopcomputer" : "iphone")
                                        .font(.caption2.weight(.bold))
                                    Text(douyinWeb.desktopMode ? "PC Full" : "PC")
                                        .font(.caption2.weight(.bold))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 8)
                                .background(douyinWeb.desktopMode ? Color.cyan.opacity(0.25) : Color.white.opacity(0.10))
                                .foregroundColor(douyinWeb.desktopMode ? .cyan : .white.opacity(0.8))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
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
                            openSaveVideoTypeSheetFromCurrentContext()
                        } label: {
                            let activeQ = currentSavableQuery()
                            let isSaved = savedTypesStore.containsURL(web.currentPageURL) || savedTypesStore.contains(query: activeQ)
                            Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(isSaved ? .yellow : .primary)
                                .padding(8)
                                .background(Color(UIColor.tertiarySystemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }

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

                    // Preset Chinese Anime / Storytelling Topic Chips + Saved Video Types + Pinned Page Translate VN
                    HStack(spacing: 8) {
                        Button {
                            web.togglePageTranslateVN()
                        } label: {
                            HStack(spacing: 4) {
                                if web.isTranslatingPage {
                                    ProgressView()
                                        .scaleEffect(0.65)
                                        .tint(.white)
                                } else {
                                    Image(systemName: web.isPageTranslated ? "checkmark.circle.fill" : "globe")
                                        .font(.caption2.weight(.bold))
                                }
                                Text(web.isTranslatingPage ? "Đang dịch..." : (web.isPageTranslated ? "Đã dịch" : "Dịch VN"))
                                    .font(.caption.weight(.bold))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(web.isPageTranslated ? Color.green.opacity(0.26) : Color.blue.opacity(0.26))
                            .foregroundColor(web.isPageTranslated ? .green : .cyan)
                            .clipShape(Capsule())
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                            Button {
                                showSavedTypesManager = true
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "bookmark.fill")
                                        .font(.caption2)
                                    Text(savedTypesStore.items.isEmpty ? "Đã lưu" : "Đã lưu (\(savedTypesStore.items.count))")
                                        .font(.caption.weight(.bold))
                                }
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(Color.yellow.opacity(0.22))
                                .foregroundColor(.yellow)
                                .clipShape(Capsule())
                            }

                            ForEach(savedTypesStore.items) { saved in
                                Button {
                                    runSavedVideoType(saved)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: saved.hasVideoURL ? "play.circle.fill" : "star.fill")
                                            .font(.system(size: 10))
                                        Text(saved.label)
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(saved.hasVideoURL ? Color.pink.opacity(0.22) : Color.orange.opacity(0.20))
                                    .foregroundColor(saved.hasVideoURL ? .pink : .orange)
                                    .clipShape(Capsule())
                                }
                                .contextMenu {
                                    if saved.hasVideoURL && !saved.zhQuery.isEmpty {
                                        Button {
                                            runSavedVideoType(saved, forceKeywordSearch: true)
                                        } label: {
                                            Label("Tìm theo từ khóa", systemImage: "magnifyingglass")
                                        }
                                    }
                                    Button(role: .destructive) {
                                        savedTypesStore.remove(id: saved.id)
                                    } label: {
                                        Label("Xóa mục đã lưu", systemImage: "trash")
                                    }
                                }
                            }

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
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(UIColor.secondarySystemBackground))

                // Native 16:9 Inline Bilibili Player (bypasses m.bilibili.com grey TV box & bilibili.tv "Phát ngay" stub!)
                if platform == .bilibili && showInlineBiliPlayer {
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            Image(systemName: "play.tv.fill")
                                .font(.caption)
                                .foregroundColor(.pink)
                            Text(inlineBiliTitle.isEmpty ? "Đang tải video Bili Trung..." : inlineBiliTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                            Spacer()
                            if !inlineBiliError.isEmpty {
                                Button("Thử lại") {
                                    lastInjectedBiliKey = ""
                                    autoInjectBilibiliPlayerIfNeeded(for: biliWeb.currentPageURL)
                                }
                                .font(.caption2.weight(.bold))
                                .foregroundColor(.cyan)
                            }
                            Button {
                                openSaveVideoTypeSheetFromVideoTitle(inlineBiliTitle)
                            } label: {
                                Image(systemName: "bookmark.circle.fill")
                                    .font(.system(size: 18))
                                    .foregroundColor(.yellow)
                            }
                            Button {
                                closeInlineBiliPlayer(navigateBackIfVideo: true)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 18))
                                    .foregroundColor(.gray)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.92))

                        if !inlineBiliError.isEmpty && inlineBiliPlayer != nil {
                            Text(inlineBiliError)
                                .font(.caption2)
                                .foregroundColor(.orange)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.orange.opacity(0.14))
                        }

                        ZStack {
                            Color.black
                            if let p = inlineBiliPlayer {
                                VideoPlayer(player: p)
                            } else if inlineBiliLoading {
                                VStack(spacing: 8) {
                                    ProgressView().tint(.pink)
                                    Text("Đang mở luồng MP4 Bili Trung...")
                                        .font(.caption)
                                        .foregroundColor(.white.opacity(0.85))
                                }
                            } else if !inlineBiliError.isEmpty {
                                Text(inlineBiliError)
                                    .font(.caption)
                                    .foregroundColor(.orange)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 16)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .clipped()
                    }
                    .background(Color.black)
                }

                // Two Independent Persistent Web Browsers (Douyin & Bili Trung stay alive when switching!)
                ZStack(alignment: .top) {
                    DouyinWebViewRepresentable(controller: douyinWeb)
                        .opacity(platform == .douyin ? 1 : 0)
                        .allowsHitTesting(platform == .douyin)

                    DouyinWebViewRepresentable(controller: biliWeb)
                        .opacity(platform == .bilibili && !showInlineBiliPlayer ? 1 : 0)
                        .allowsHitTesting(platform == .bilibili && !showInlineBiliPlayer)

                    if platform == .bilibili && showInlineBiliPlayer {
                        biliRelatedFeedView
                    }

                    if web.isLoading && !(platform == .bilibili && showInlineBiliPlayer) {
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

                        if isDownloading {
                            HStack(spacing: 6) {
                                HStack(spacing: 6) {
                                    ProgressView().tint(.black)
                                    Text("Đang tải...")
                                        .font(.subheadline.weight(.bold))
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(Color.green.opacity(0.75))
                                .foregroundColor(.black)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                                Button {
                                    cancelActiveDownload()
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "xmark.circle.fill")
                                        Text("Hủy tải")
                                            .font(.subheadline.weight(.bold))
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 11)
                                    .background(Color.red)
                                    .foregroundColor(.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                            }
                        } else {
                            Button {
                                downloadCurrentDetectedVideo()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.down.circle.fill")
                                    Text("Tải & Chọn (#\(queue.count + 1))")
                                        .font(.subheadline.weight(.bold))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(hasPlayableVideo ? Color.green : Color.gray.opacity(0.35))
                                .foregroundColor(hasPlayableVideo ? .black : .white)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                        }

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
            .onChange(of: biliWeb.currentPageURL) { newURL in
                autoInjectBilibiliPlayerIfNeeded(for: newURL)
            }
            .onChange(of: platform) { newPlatform in
                if newPlatform != .bilibili {
                    inlineBiliPlayer?.pause()
                }
                if newPlatform == .douyin {
                    refreshDouyinLoginStatus()
                }
            }
            .onAppear {
                refreshDouyinLoginStatus()
            }
            .onDisappear {
                inlineBiliLoadTask?.cancel()
                inlineBiliPlayer?.pause()
            }
            .sheet(isPresented: $showQueueSheet) {
                queueSheetView
            }
            .sheet(isPresented: $showPasteLinkAlert) {
                pasteLinkSheetView
            }
            .sheet(isPresented: $showSaveTypeSheet) {
                saveVideoTypeSheetView
            }
            .sheet(isPresented: $showSavedTypesManager) {
                savedVideoTypesManagerSheet
            }
            .sheet(isPresented: $showDouyinLoginSheet, onDismiss: {
                refreshDouyinLoginStatus()
                if platform == .douyin {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        if isDouyinLoggedIn && !douyinWeb.desktopMode {
                            douyinWeb.setDesktopMode(true, reloadNow: true)
                        } else {
                            douyinWeb.webView?.reload()
                        }
                    }
                }
            }) {
                douyinLoginSheetView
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
                            let isSelected = selectedQueueIDs.contains(item.id)
                            HStack(spacing: 10) {
                                Button {
                                    if isSelected {
                                        selectedQueueIDs.remove(item.id)
                                    } else {
                                        selectedQueueIDs.insert(item.id)
                                    }
                                } label: {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 22))
                                        .foregroundColor(isSelected ? .cyan : .gray)
                                }
                                .buttonStyle(.plain)

                                Text("#\(idx + 1)")
                                    .font(.caption2.weight(.black))
                                    .foregroundColor(.black)
                                    .frame(width: 24, height: 24)
                                    .background(isSelected ? Color.cyan : Color.gray.opacity(0.65))
                                    .clipShape(Circle())

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(2)
                                    Text("Thời lượng: \(item.formattedDuration)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                Spacer()

                                // Nút gửi riêng 1 video này thẳng sang phần dịch (Tạo Video)
                                Button {
                                    sendSingleQueueItemToStudio(item)
                                } label: {
                                    Text("Dịch")
                                        .font(.caption.weight(.bold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(Color.green)
                                        .foregroundColor(.black)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(isMerging)

                                VStack(spacing: 4) {
                                    if idx > 0 {
                                        Button {
                                            queue.swapAt(idx, idx - 1)
                                        } label: {
                                            Image(systemName: "arrow.up.circle.fill")
                                                .font(.system(size: 16))
                                                .foregroundColor(.cyan)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    if idx < queue.count - 1 {
                                        Button {
                                            queue.swapAt(idx, idx + 1)
                                        } label: {
                                            Image(systemName: "arrow.down.circle.fill")
                                                .font(.system(size: 16))
                                                .foregroundColor(.cyan)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }

                                Button {
                                    selectedQueueIDs.remove(item.id)
                                    try? FileManager.default.removeItem(at: item.url)
                                    queue.remove(at: idx)
                                } label: {
                                    Image(systemName: "trash.circle.fill")
                                        .font(.system(size: 20))
                                        .foregroundColor(.red)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if selectedQueueIDs.contains(item.id) {
                                    selectedQueueIDs.remove(item.id)
                                } else {
                                    selectedQueueIDs.insert(item.id)
                                }
                            }
                        }
                    }

                    if !mergeProgressText.isEmpty {
                        Text(mergeProgressText)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.cyan)
                    }

                    let chosenItems = queue.filter { selectedQueueIDs.contains($0.id) }
                    let effectiveItems = chosenItems.isEmpty ? queue : chosenItems

                    Button {
                        mergeQueueAndSendToStudio(items: effectiveItems)
                    } label: {
                        HStack(spacing: 8) {
                            if isMerging {
                                ProgressView().tint(.black)
                            } else {
                                Image(systemName: "wand.and.stars")
                            }
                            Text(chosenItems.isEmpty
                                 ? (queue.count == 1 ? "Đưa 1 video sang Tạo Video ngay" : "Ghép tất cả \(queue.count) video → Tạo Video")
                                 : (chosenItems.count == 1 ? "Đưa 1 video đã chọn sang Tạo Video" : "Ghép \(chosenItems.count) video đã chọn → Tạo Video"))
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(chosenItems.isEmpty ? Color.cyan : Color.green)
                        .foregroundColor(.black)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .disabled(isMerging || queue.isEmpty)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
            }
            .navigationTitle("Danh Sách (\(queue.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if !queue.isEmpty && !isMerging {
                        HStack(spacing: 12) {
                            Button(selectedQueueIDs.count == queue.count ? "Bỏ chọn" : "Chọn hết") {
                                if selectedQueueIDs.count == queue.count {
                                    selectedQueueIDs.removeAll()
                                } else {
                                    selectedQueueIDs = Set(queue.map(\.id))
                                }
                            }
                            Button("Xóa hết", role: .destructive) {
                                for item in queue { try? FileManager.default.removeItem(at: item.url) }
                                queue.removeAll()
                                selectedQueueIDs.removeAll()
                            }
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

    // MARK: - Saved Video Types / Genres (Quick Search Later!)
    private func currentSavableQuery() -> String {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty { return q }
        let last = lastBuiltZhQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !last.isEmpty { return last }
        if platform == .bilibili && !inlineBiliTitle.isEmpty {
            return extractVideoGenreKeyword(from: inlineBiliTitle)
        }
        return ""
    }

    private func extractVideoGenreKeyword(from title: String) -> String {
        var cleaned = title
            .replacingOccurrences(of: #"【[^】]*】"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\[[^\]]*\]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"#[^\s#]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count > 24 {
            cleaned = String(cleaned.prefix(24)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return cleaned
    }

    private func currentSavableVideoURL() -> String {
        let page = web.currentPageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard page.hasPrefix("http://") || page.hasPrefix("https://") else { return "" }
        if page.contains("/video/") || page.contains("modal_id=") || page.contains("b23.tv") || page.contains("v.douyin.com") || page.contains("iesdouyin.com") {
            return page
        }
        return ""
    }

    private func openSaveVideoTypeSheetFromCurrentContext() {
        let lastZh = lastBuiltZhQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let typed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let curVideoURL = currentSavableVideoURL()
        let activeTitle = (platform == .bilibili && !inlineBiliTitle.isEmpty) ? inlineBiliTitle : web.detectedTitle
        let fallbackTitle = !activeTitle.isEmpty ? extractVideoGenreKeyword(from: activeTitle) : ""
        saveTypeQueryDraft = !typed.isEmpty ? typed : (!lastZh.isEmpty ? lastZh : fallbackTitle)
        saveTypeLabelDraft = (!curVideoURL.isEmpty && !fallbackTitle.isEmpty)
            ? fallbackTitle
            : (!typed.isEmpty ? String(typed.prefix(24)) : (!lastZh.isEmpty ? String(lastZh.prefix(24)) : fallbackTitle))
        saveTypePlatformDraft = (platform == .douyin) ? "douyin" : "bilibili"
        saveTypeURLDraft = curVideoURL
        showSaveTypeSheet = true
    }

    private func openSaveVideoTypeSheetFromVideoTitle(_ title: String) {
        let kw = extractVideoGenreKeyword(from: title)
        let lastZh = lastBuiltZhQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeBV = inlineBiliHistory.last?.bvid.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let curPage = biliWeb.currentPageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let exactBiliURL: String
        if !activeBV.isEmpty {
            exactBiliURL = "https://www.bilibili.com/video/\(activeBV)/"
        } else if curPage.contains("bilibili.com/video/") || curPage.contains("b23.tv/") {
            exactBiliURL = curPage
        } else {
            exactBiliURL = ""
        }
        saveTypeQueryDraft = !lastZh.isEmpty ? lastZh : kw
        saveTypeLabelDraft = !kw.isEmpty ? kw : String(saveTypeQueryDraft.prefix(24))
        saveTypePlatformDraft = (platform == .douyin) ? "douyin" : "bilibili"
        saveTypeURLDraft = exactBiliURL
        showSaveTypeSheet = true
    }

    private func runSavedVideoType(_ saved: SavedVideoType, forceKeywordSearch: Bool = false) {
        if saved.platformRaw == "douyin" {
            platform = .douyin
        } else if saved.platformRaw == "bilibili" {
            platform = .bilibili
        }

        // Nếu có lưu link video cũ (và không chọn tìm từ khóa), nhảy thẳng lại đúng trang xem video đó!
        if !forceKeywordSearch,
           let rawURL = saved.videoURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           rawURL.hasPrefix("http") {
            let isBili = rawURL.contains("bilibili.com") || rawURL.contains("b23.tv")
            if isBili {
                platform = .bilibili
                if let r = rawURL.range(of: #"BV[0-9A-Za-z]{10}"#, options: .regularExpression) {
                    let bv = String(rawURL[r])
                    playBilibiliByID(bvid: bv, title: saved.label, pushHistory: true)
                } else {
                    closeInlineBiliPlayer(navigateBackIfVideo: false)
                    biliWeb.loadURL(rawURL)
                }
            } else {
                platform = .douyin
                douyinWeb.loadURL(rawURL)
            }
            downloadMessage = "▶️ Đã mở lại video đã lưu: \(saved.label)"
            return
        }

        searchText = saved.zhQuery
        let hasCJK = saved.zhQuery.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        if hasCJK {
            openPlatformSearch(zhQuery: saved.zhQuery)
        } else {
            performSearch()
        }
    }

    private var douyinLoginSheetView: some View {
        NavigationView {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: isDouyinLoggedIn ? "checkmark.circle.fill" : "person.crop.circle")
                        .foregroundColor(isDouyinLoggedIn ? .green : .cyan)
                    Text(isDouyinLoggedIn ? "Đã đăng nhập tài khoản Douyin" : "Đăng nhập Douyin (SĐT / QR) — tự đồng bộ với trình duyệt")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(isDouyinLoggedIn ? .green : .secondary)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        douyinLoginDesktopMode.toggle()
                    } label: {
                        Text(douyinLoginDesktopMode ? "Đổi sang Mobile" : "Mở Mã QR (PC)")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.cyan.opacity(0.18))
                            .foregroundColor(.cyan)
                            .clipShape(Capsule())
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(UIColor.secondarySystemBackground))

                DouyinLoginWebView(
                    urlString: douyinLoginDesktopMode
                        ? "https://creator.douyin.com/"
                        : "https://www.douyin.com/user/self",
                    desktopMode: douyinLoginDesktopMode,
                    onCookiesChanged: {
                        refreshDouyinLoginStatus()
                    }
                )
                .id(douyinLoginDesktopMode ? "dy_login_qr_pc" : "dy_login_mobile")
            }
            .navigationTitle("Tài Khoản Douyin")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if isDouyinLoggedIn {
                        Button("Đăng xuất") {
                            logoutDouyinAccount()
                        }
                        .foregroundColor(.red)
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Xong") {
                        refreshDouyinLoginStatus()
                        showDouyinLoginSheet = false
                    }
                    .font(.headline)
                }
            }
        }
    }

    private func refreshDouyinLoginStatus() {
        let store = douyinWeb.webView?.configuration.websiteDataStore.httpCookieStore ?? WKWebsiteDataStore.default().httpCookieStore
        store.getAllCookies { cookies in
            let loggedIn = cookies.contains { c in
                let dom = c.domain.lowercased()
                guard dom.contains("douyin.com") || dom.contains("iesdouyin.com") else { return false }
                let n = c.name.lowercased()
                if (n == "sessionid" || n == "sessionid_ss" || n == "sid_tt" || n == "uid_tt") && !c.value.isEmpty {
                    return true
                }
                if n == "passport_auth_status" && !c.value.isEmpty && c.value != "0" {
                    return true
                }
                return false
            }
            DispatchQueue.main.async {
                self.isDouyinLoggedIn = loggedIn
            }
        }
    }

    private func logoutDouyinAccount() {
        let store = douyinWeb.webView?.configuration.websiteDataStore.httpCookieStore ?? WKWebsiteDataStore.default().httpCookieStore
        store.getAllCookies { cookies in
            let group = DispatchGroup()
            for c in cookies {
                let dom = c.domain.lowercased()
                if dom.contains("douyin.com") || dom.contains("iesdouyin.com") {
                    group.enter()
                    store.delete(c) { group.leave() }
                }
            }
            group.notify(queue: .main) {
                self.isDouyinLoggedIn = false
                self.downloadMessage = "Đã đăng xuất tài khoản Douyin."
                self.douyinWeb.webView?.reload()
            }
        }
    }

    private var saveVideoTypeSheetView: some View {
        NavigationView {
            Form {
                Section(header: Text("Tên gợi nhớ (hiển thị trên nút)")) {
                    TextField("VD: Quái đàm hài, Ngôn tình 2D...", text: $saveTypeLabelDraft)
                }
                Section(header: Text("Link video đã lưu (ấn lại mở đúng video này)")) {
                    TextField("Tự động điền khi đang xem video (hoặc dán link)", text: $saveTypeURLDraft)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                }
                Section(header: Text("Từ khóa tìm kiếm kèm theo")) {
                    TextField("VD: 沙雕动画 规则怪谈 合集", text: $saveTypeQueryDraft)
                }
                Section(header: Text("Nền tảng")) {
                    Picker("Nền tảng", selection: $saveTypePlatformDraft) {
                        Text("Tất cả").tag("all")
                        Text("Douyin").tag("douyin")
                        Text("Bili Trung").tag("bilibili")
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    Button {
                        savedTypesStore.add(
                            label: saveTypeLabelDraft,
                            zhQuery: saveTypeQueryDraft,
                            platformRaw: saveTypePlatformDraft,
                            videoURL: saveTypeURLDraft
                        )
                        showSaveTypeSheet = false
                        let hasLink = saveTypeURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("http")
                        downloadMessage = hasLink
                            ? "▶️ Đã lưu video & link: \(saveTypeLabelDraft.isEmpty ? saveTypeQueryDraft : saveTypeLabelDraft)"
                            : "⭐ Đã lưu dạng video: \(saveTypeLabelDraft.isEmpty ? saveTypeQueryDraft : saveTypeLabelDraft)"
                    } label: {
                        HStack {
                            Spacer()
                            Label(saveTypeURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("http") ? "Lưu video & từ khóa này" : "Lưu dạng video này", systemImage: "bookmark.fill")
                                .font(.headline)
                            Spacer()
                        }
                    }
                    .disabled(saveTypeQueryDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !saveTypeURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("http"))
                }
            }
            .navigationTitle("Lưu video / Dạng video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Đóng") { showSaveTypeSheet = false }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var savedVideoTypesManagerSheet: some View {
        NavigationView {
            Group {
                if savedTypesStore.items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "bookmark.slash")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text("Chưa lưu video hoặc dạng nào.")
                            .font(.headline)
                        Text("Đang xem video hay tìm kiếm, bấm dấu trang (🔖) để lưu luôn link video và từ khóa — sau ấn lại mở ngay trang xem video cũ.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Button {
                            showSavedTypesManager = false
                            openSaveVideoTypeSheetFromCurrentContext()
                        } label: {
                            Label("Thêm mục mới", systemImage: "plus.circle.fill")
                                .font(.headline)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .background(Color.yellow)
                                .foregroundColor(.black)
                                .clipShape(Capsule())
                        }
                        .padding(.top, 6)
                    }
                } else {
                    List {
                        ForEach(savedTypesStore.items) { saved in
                            Button {
                                showSavedTypesManager = false
                                runSavedVideoType(saved)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: saved.hasVideoURL ? "play.circle.fill" : "star.fill")
                                        .font(.title3)
                                        .foregroundColor(saved.hasVideoURL ? .pink : .orange)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(saved.label)
                                            .font(.subheadline.weight(.bold))
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                        if saved.hasVideoURL {
                                            Text(saved.videoURL ?? "")
                                                .font(.caption2)
                                                .foregroundColor(.cyan)
                                                .lineLimit(1)
                                        }
                                        if !saved.zhQuery.isEmpty {
                                            Text(saved.zhQuery)
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    VStack(alignment: .trailing, spacing: 3) {
                                        Text(saved.platformRaw == "douyin" ? "Douyin" : (saved.platformRaw == "bilibili" ? "Bili" : "Tất cả"))
                                            .font(.caption2.weight(.bold))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .background(Color(UIColor.tertiarySystemBackground))
                                            .foregroundColor(saved.platformRaw == "douyin" ? .cyan : (saved.platformRaw == "bilibili" ? .pink : .yellow))
                                            .clipShape(Capsule())
                                        if saved.hasVideoURL {
                                            Text("Mở video")
                                                .font(.system(size: 9, weight: .semibold))
                                                .foregroundColor(.pink)
                                        }
                                    }
                                }
                            }
                            .contextMenu {
                                if saved.hasVideoURL && !saved.zhQuery.isEmpty {
                                    Button {
                                        showSavedTypesManager = false
                                        runSavedVideoType(saved, forceKeywordSearch: true)
                                    } label: {
                                        Label("Tìm theo từ khóa", systemImage: "magnifyingglass")
                                    }
                                }
                                Button(role: .destructive) {
                                    savedTypesStore.remove(id: saved.id)
                                } label: {
                                    Label("Xóa mục này", systemImage: "trash")
                                }
                            }
                        }
                        .onDelete { offsets in
                            let ids = offsets.map { savedTypesStore.items[$0].id }
                            for id in ids { savedTypesStore.remove(id: id) }
                        }
                    }
                }
            }
            .navigationTitle("Đã lưu (\(savedTypesStore.items.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        showSavedTypesManager = false
                        openSaveVideoTypeSheetFromCurrentContext()
                    } label: {
                        Image(systemName: "plus")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Đóng") { showSavedTypesManager = false }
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
            closeInlineBiliPlayer(navigateBackIfVideo: false)
            biliWeb.loadURL("https://m.bilibili.com/search?keyword=\(encoded)")
        }
    }

    // MARK: - Native Bilibili Recommended Videos Feed (Replaces bilibili.tv "Phát ngay" stub!)
    private var biliRelatedFeedView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "flame.fill")
                    .font(.caption)
                    .foregroundColor(.pink)
                Text(inlineBiliRelated.isEmpty ? "Video đề xuất Bili Trung" : "Video đề xuất (\(inlineBiliRelated.count))")
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(.white)
                Spacer()
                Button {
                    closeInlineBiliPlayer(navigateBackIfVideo: true)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass")
                        Text("Về danh sách")
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color(UIColor.tertiarySystemBackground))
                    .foregroundColor(.cyan)
                    .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(UIColor.secondarySystemBackground))

            if inlineBiliRelatedLoading && inlineBiliRelated.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    ProgressView().tint(.pink)
                    Text("Đang tải danh sách video đề xuất...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
            } else if inlineBiliRelated.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Text("Không tải được video đề xuất cho tập này.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button("Tải lại đề xuất") {
                        lastInjectedBiliKey = ""
                        autoInjectBilibiliPlayerIfNeeded(for: biliWeb.currentPageURL)
                    }
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.pink)
                    .foregroundColor(.white)
                    .clipShape(Capsule())
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 12) {
                        ForEach(inlineBiliRelated) { item in
                            Button {
                                playBilibiliByID(bvid: item.bvid, title: item.title, pushHistory: true)
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    ZStack(alignment: .bottom) {
                                        Color(UIColor.secondarySystemBackground)
                                            .aspectRatio(16.0 / 9.0, contentMode: .fit)
                                            .overlay(
                                                BiliThumbImage(urlString: item.picURL)
                                            )
                                            .clipped()
                                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                        LinearGradient(
                                            colors: [Color.clear, Color.black.opacity(0.78)],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                        .frame(height: 28)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                        HStack(spacing: 4) {
                                            Image(systemName: "play.fill")
                                                .font(.system(size: 8))
                                            Text(item.viewText)
                                                .font(.system(size: 10, weight: .semibold))
                                            Spacer()
                                            Text(item.durationText)
                                                .font(.system(size: 10, weight: .semibold))
                                        }
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.bottom, 4)
                                    }

                                    Text(item.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(.white)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)

                                    if !item.author.isEmpty {
                                        Text(item.author)
                                            .font(.caption2)
                                            .foregroundColor(.gray)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(6)
                                .background(Color(UIColor.secondarySystemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                }
                .background(Color.black)
            }
        }
        .background(Color.black)
    }

    private func stopAndReleaseInlineBiliPlayer() {
        inlineBiliLoadTask?.cancel()
        inlineBiliLoadTask = nil
        inlineBiliLoadID = UUID()
        if let p = inlineBiliPlayer {
            p.pause()
            p.replaceCurrentItem(with: nil)
        }
        inlineBiliPlayer = nil
    }

    private func muteHiddenBiliWebView() {
        biliWeb.webView?.evaluateJavaScript(
            "document.querySelectorAll('video,audio').forEach(function(m){try{m.pause();m.muted=true;}catch(e){}});",
            completionHandler: nil
        )
    }

    private func closeInlineBiliPlayer(navigateBackIfVideo: Bool) {
        biliWeb.isNativeOverrideActive = false
        stopAndReleaseInlineBiliPlayer()
        showInlineBiliPlayer = false
        inlineBiliLoading = false
        lastInjectedBiliKey = ""
        inlineBiliHistory.removeAll()
        if navigateBackIfVideo {
            let cur = biliWeb.currentPageURL
            if (cur.contains("/video/") || cur.contains("bilibili.tv")) && biliWeb.canGoBack {
                biliWeb.goBack()
            }
        }
    }

    private func playBilibiliByID(bvid: String, title: String, pushHistory: Bool) {
        let cleanBV = bvid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBV.isEmpty else { return }
        let targetURL = "https://m.bilibili.com/video/\(cleanBV)"
        if pushHistory && inlineBiliHistory.last?.bvid != cleanBV {
            inlineBiliHistory.append((bvid: cleanBV, title: title))
            if inlineBiliHistory.count > 20 { inlineBiliHistory.removeFirst() }
        }
        // Dừng ngay player cũ + giữ khung 16:9 ổn định (không sập layout, không chồng tiếng)
        stopAndReleaseInlineBiliPlayer()
        muteHiddenBiliWebView()
        biliWeb.isNativeOverrideActive = true
        showInlineBiliPlayer = true
        inlineBiliLoading = true
        inlineBiliError = ""
        inlineBiliTitle = title
        biliWeb.detectedTitle = title
        biliWeb.detectedVideoURL = ""
        lastInjectedBiliKey = ""
        // Gọi autoInject TRƯỚC khi cập nhật currentPageURL để onChange không kích hoạt trùng lần 2!
        autoInjectBilibiliPlayerIfNeeded(for: targetURL)
        biliWeb.currentPageURL = targetURL
    }

    private func fetchBilibiliRelatedVideos(bvid: String?, aid: String?, cookieHeader: String) async -> [BiliRelatedVideo] {
        var endpoints: [String] = []
        if let bv = bvid, !bv.isEmpty {
            endpoints.append("https://api.bilibili.com/x/web-interface/archive/related?bvid=\(bv)")
        } else if let a = aid, !a.isEmpty {
            endpoints.append("https://api.bilibili.com/x/web-interface/archive/related?aid=\(a)")
        }
        endpoints.append("https://api.bilibili.com/x/web-interface/index/top/rcmd?ps=20")

        for ep in endpoints {
            guard let url = URL(string: ep) else { continue }
            var req = URLRequest(url: url, timeoutInterval: 12)
            req.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
            req.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
            if !cookieHeader.isEmpty {
                req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            }
            guard let (data, _) = try? await URLSession.shared.data(for: req),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let code = obj["code"] as? Int, code == 0 else {
                continue
            }

            var rawList: [[String: Any]] = []
            if let arr = obj["data"] as? [[String: Any]] {
                rawList = arr
            } else if let dict = obj["data"] as? [String: Any],
                      let items = dict["item"] as? [[String: Any]] {
                rawList = items
            }

            var results: [BiliRelatedVideo] = []
            var seen = Set<String>()
            for item in rawList {
                guard let bv = item["bvid"] as? String, !bv.isEmpty, !seen.contains(bv) else { continue }
                seen.insert(bv)
                let aidVal: Int64 = (item["aid"] as? Int64) ?? Int64((item["aid"] as? Int) ?? (item["id"] as? Int) ?? 0)
                let rawTitle = (item["title"] as? String) ?? ""
                let cleanTitle = rawTitle.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                var pic = (item["pic"] as? String) ?? ""
                if pic.hasPrefix("//") {
                    pic = "https:" + pic
                } else if pic.hasPrefix("http://") {
                    pic = "https://" + pic.dropFirst(7)
                }
                let owner = item["owner"] as? [String: Any]
                let author = (owner?["name"] as? String) ?? ""
                let dur = (item["duration"] as? Int) ?? 0
                let stat = item["stat"] as? [String: Any]
                let views = (stat?["view"] as? Int) ?? 0
                results.append(BiliRelatedVideo(
                    id: bv,
                    bvid: bv,
                    aid: aidVal,
                    title: cleanTitle,
                    picURL: pic,
                    author: author,
                    durationSec: dur,
                    viewCount: views
                ))
                if results.count >= 30 { break }
            }
            if !results.isEmpty {
                return results
            }
        }
        return []
    }

    // MARK: - Native Inline 16:9 Bilibili Player (Full-Length DASH + MP4, Zero Audio Echo!)
    private static func formatDurationShort(_ seconds: Int) -> String {
        let s = max(0, seconds)
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
        return String(format: "%d:%02d", m, sec)
    }

    private func extractQuickBiliKey(from urlStr: String) -> String? {
        if let r = urlStr.range(of: #"BV[0-9A-Za-z]{10}"#, options: .regularExpression) {
            let bv = String(urlStr[r])
            var p = 1
            if let pr = urlStr.range(of: #"[?&]p=(\d+)"#, options: .regularExpression),
               let nr = String(urlStr[pr]).range(of: #"\d+"#, options: .regularExpression),
               let n = Int(String(urlStr[pr])[nr]), n > 0 {
                p = n
            }
            return "\(bv)_p\(p)"
        }
        return nil
    }

    private struct SIDXSegment {
        let offset: UInt64
        let size: UInt64
        let durationSec: Double
    }

    private static func parseByteRange(_ s: String) -> (start: UInt64, end: UInt64)? {
        let parts = s.split(separator: "-")
        guard parts.count == 2,
              let a = UInt64(parts[0].trimmingCharacters(in: .whitespaces)),
              let b = UInt64(parts[1].trimmingCharacters(in: .whitespaces)),
              b >= a else { return nil }
        return (a, b)
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        return (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(data, at: offset))
        let lo = UInt64(readUInt32BE(data, at: offset + 4))
        return (hi << 32) | lo
    }

    private static func parseSIDXBox(data: Data, sidxEndByte: UInt64) -> [SIDXSegment] {
        // Locate "sidx" 4CC inside data
        let sig = Data([0x73, 0x69, 0x64, 0x78])
        guard let sigRange = data.range(of: sig), sigRange.lowerBound >= 4 else { return [] }
        let boxStart = sigRange.lowerBound - 4
        let versionOffset = boxStart + 8
        guard versionOffset + 12 <= data.count else { return [] }
        let version = data[versionOffset]
        let timescale = Double(readUInt32BE(data, at: versionOffset + 8))
        guard timescale > 0 else { return [] }
        var pos = versionOffset + 12
        let firstOffset: UInt64
        if version == 0 {
            guard pos + 8 <= data.count else { return [] }
            firstOffset = UInt64(readUInt32BE(data, at: pos + 4))
            pos += 8
        } else {
            guard pos + 16 <= data.count else { return [] }
            firstOffset = readUInt64BE(data, at: pos + 8)
            pos += 16
        }
        guard pos + 4 <= data.count else { return [] }
        let refCount = Int((UInt16(data[pos + 2]) << 8) | UInt16(data[pos + 3]))
        pos += 4
        guard refCount > 0 && refCount < 20000 else { return [] }

        var segs: [SIDXSegment] = []
        segs.reserveCapacity(refCount)
        var byteCursor = sidxEndByte + 1 + firstOffset
        for _ in 0..<refCount {
            guard pos + 12 <= data.count else { break }
            let w0 = readUInt32BE(data, at: pos)
            let subDur = readUInt32BE(data, at: pos + 4)
            let refSize = UInt64(w0 & 0x7FFFFFFF)
            let durSec = Double(subDur) / timescale
            if refSize > 0 && durSec > 0.01 {
                segs.append(SIDXSegment(offset: byteCursor, size: refSize, durationSec: durSec))
            }
            byteCursor += refSize
            pos += 12
        }
        return segs
    }

    private static func buildMediaM3U8(mediaFilename: String, initRange: (start: UInt64, end: UInt64), segments: [SIDXSegment]) -> String {
        let maxDur = max(1, Int(ceil(segments.map(\.durationSec).max() ?? 6.0)))
        let initLen = initRange.end - initRange.start + 1
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(maxDur)",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-MAP:URI=\"\(mediaFilename)\",BYTERANGE=\"\(initLen)@\(initRange.start)\""
        ]
        for seg in segments {
            lines.append(String(format: "#EXTINF:%.3f,", seg.durationSec))
            lines.append("#EXT-X-BYTERANGE:\(seg.size)@\(seg.offset)")
            lines.append(mediaFilename)
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    private func buildNativeHLSFromDASH(
        videoMeta: BiliDASHTrackMeta,
        audioMeta: BiliDASHTrackMeta,
        headers: [String: String]
    ) async -> (url: URL, durationSec: Double)? {
        guard let vInit = Self.parseByteRange(videoMeta.initRange),
              let vIdx = Self.parseByteRange(videoMeta.indexRange),
              let aInit = Self.parseByteRange(audioMeta.initRange),
              let aIdx = Self.parseByteRange(audioMeta.indexRange) else { return nil }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let sess = URLSession(configuration: cfg)
        defer { sess.finishTasksAndInvalidate() }

        func fetchRange(urls: [String], range: (start: UInt64, end: UInt64)) async -> (URL, Data)? {
            for uStr in urls.prefix(3) {
                guard let u = URL(string: uStr) else { continue }
                var req = URLRequest(url: u, timeoutInterval: 12)
                req.httpShouldHandleCookies = false
                req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
                req.setValue("bytes=\(range.start)-\(range.end)", forHTTPHeaderField: "Range")
                if let (data, resp) = try? await sess.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200...299).contains(http.statusCode),
                   data.count >= 24 {
                    return (u, data)
                }
            }
            return nil
        }

        async let vResTask = fetchRange(urls: videoMeta.urls, range: vIdx)
        async let aResTask = fetchRange(urls: audioMeta.urls, range: aIdx)
        guard let (vURL, vSidxData) = await vResTask,
              let (aURL, aSidxData) = await aResTask else { return nil }

        let vSegs = Self.parseSIDXBox(data: vSidxData, sidxEndByte: vIdx.end)
        let aSegs = Self.parseSIDXBox(data: aSidxData, sidxEndByte: aIdx.end)
        guard !vSegs.isEmpty, !aSegs.isEmpty else { return nil }

        let totalDur = vSegs.reduce(0.0) { $0 + $1.durationSec }
        let vM3U8 = Self.buildMediaM3U8(mediaFilename: "video.m4s", initRange: vInit, segments: vSegs)
        let aM3U8 = Self.buildMediaM3U8(mediaFilename: "audio.m4s", initRange: aInit, segments: aSegs)
        let bw = max(500_000, videoMeta.bandwidth + audioMeta.bandwidth)
        let resAttr = (videoMeta.width > 0 && videoMeta.height > 0) ? ",RESOLUTION=\(videoMeta.width)x\(videoMeta.height)" : ""
        let masterM3U8 = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"Audio\",DEFAULT=YES,AUTOSELECT=YES,URI=\"audio.m3u8\"",
            "#EXT-X-STREAM-INF:BANDWIDTH=\(bw)\(resAttr),AUDIO=\"aud\"",
            "video.m3u8",
            ""
        ].joined(separator: "\n")

        guard let masterURL = BiliLocalDASHProxy.shared.registerHLSBundle(
            videoURL: vURL,
            audioURL: aURL,
            videoPlaylist: vM3U8,
            audioPlaylist: aM3U8,
            masterPlaylist: masterM3U8,
            headers: headers
        ) else { return nil }

        return (masterURL, totalDur)
    }

    private func buildDASHComposition(videoURLs: [String], audioURLs: [String], headers: [String: String]) async -> AVMutableComposition? {
        let vCandidates = videoURLs.prefix(3).compactMap { URL(string: $0) }
        let aCandidates = audioURLs.prefix(3).compactMap { URL(string: $0) }
        for vURL in vCandidates {
            for aURL in aCandidates {
                if Task.isCancelled { return nil }
                // Định tuyến .m4s qua proxy cục bộ 127.0.0.1 (.mp4 / .m4a + MIME video/mp4) để iOS AVURLAsset đọc trọn vẹn video dài 3+ tiếng!
                guard let proxied = BiliLocalDASHProxy.shared.registerPair(videoURL: vURL, audioURL: aURL, headers: headers) else {
                    continue
                }
                do {
                    let vAsset = AVURLAsset(url: proxied.video)
                    let aAsset = AVURLAsset(url: proxied.audio)
                    async let vTracksTask = vAsset.loadTracks(withMediaType: .video)
                    async let aTracksTask = aAsset.loadTracks(withMediaType: .audio)
                    async let vDurTask = vAsset.load(.duration)
                    async let aDurTask = aAsset.load(.duration)
                    let (vTracks, aTracks, vDur, aDur) = try await (vTracksTask, aTracksTask, vDurTask, aDurTask)
                    guard let vTrack = vTracks.first, let aTrack = aTracks.first,
                          vDur.isNumeric && vDur.seconds > 1 else { continue }
                    let finalDur = (aDur.isNumeric && aDur.seconds > 1) ? CMTimeMinimum(vDur, aDur) : vDur
                    let comp = AVMutableComposition()
                    if let compV = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
                        try compV.insertTimeRange(CMTimeRange(start: .zero, duration: finalDur), of: vTrack, at: .zero)
                        if let pref = try? await vTrack.load(.preferredTransform) {
                            compV.preferredTransform = pref
                        }
                    }
                    if let compA = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                        try compA.insertTimeRange(CMTimeRange(start: .zero, duration: finalDur), of: aTrack, at: .zero)
                    }
                    return comp
                } catch {
                    continue
                }
            }
        }
        return nil
    }

    private func buildMultiSegmentComposition(segments: [BiliDurlSegment], headers: [String: String]) async -> AVMutableComposition? {
        guard !segments.isEmpty else { return nil }
        let comp = AVMutableComposition()
        guard let compV = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            return nil
        }
        let compA = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor: CMTime = .zero
        var insertedAny = false
        for seg in segments {
            if Task.isCancelled { return nil }
            var loaded = false
            for uStr in seg.urls.prefix(3) {
                guard let remoteURL = URL(string: uStr),
                      let localURL = BiliLocalDASHProxy.shared.registerSingle(mediaURL: remoteURL, contentType: "video/mp4", ext: "mp4", headers: headers) else { continue }
                do {
                    let asset = AVURLAsset(url: localURL)
                    let dur = try await asset.load(.duration)
                    guard dur.isNumeric && dur.seconds > 0.5 else { continue }
                    let vTracks = try await asset.loadTracks(withMediaType: .video)
                    guard let vt = vTracks.first else { continue }
                    let range = CMTimeRange(start: .zero, duration: dur)
                    try compV.insertTimeRange(range, of: vt, at: cursor)
                    if !insertedAny, let pref = try? await vt.load(.preferredTransform) {
                        compV.preferredTransform = pref
                    }
                    if let ca = compA, let at = (try? await asset.loadTracks(withMediaType: .audio).first) {
                        try? ca.insertTimeRange(range, of: at, at: cursor)
                    }
                    cursor = CMTimeAdd(cursor, dur)
                    insertedAny = true
                    loaded = true
                    break
                } catch {
                    continue
                }
            }
            if !loaded {
                // Nếu thiếu 1 mảnh giữa chừng thì không trả về bản cắt cụt
                return nil
            }
        }
        return insertedAny ? comp : nil
    }

    private func autoInjectBilibiliPlayerIfNeeded(for pageURL: String) {
        let trimmed = pageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("bilibili.com/video/") || trimmed.contains("b23.tv") else {
            return
        }
        // Chặn gọi trùng đồng bộ ngay trên MainActor (ngăn phát 2 tiếng song song khi onChange + tap cùng chạy!)
        if let quickKey = extractQuickBiliKey(from: trimmed),
           self.lastInjectedBiliKey == quickKey,
           self.showInlineBiliPlayer,
           (self.inlineBiliPlayer != nil || self.inlineBiliLoading) {
            return
        }

        stopAndReleaseInlineBiliPlayer()
        muteHiddenBiliWebView()
        let loadID = UUID()
        self.inlineBiliLoadID = loadID
        if let quickKey = extractQuickBiliKey(from: trimmed) {
            self.lastInjectedBiliKey = quickKey
        }
        self.biliWeb.isNativeOverrideActive = true
        self.biliWeb.detectedVideoURL = ""
        self.showInlineBiliPlayer = true
        self.inlineBiliLoading = true
        self.inlineBiliError = ""
        self.inlineBiliRelatedLoading = true

        self.inlineBiliLoadTask = Task {
            guard let biliID = await resolveBilibiliVideoID(from: trimmed) else {
                await MainActor.run {
                    guard self.inlineBiliLoadID == loadID else { return }
                    self.inlineBiliLoading = false
                    self.inlineBiliError = "Không nhận diện được mã video Bilibili."
                }
                return
            }
            if Task.isCancelled { return }
            let key = "\(biliID.display)_p\(biliID.pageIndex)"

            await MainActor.run {
                guard self.inlineBiliLoadID == loadID else { return }
                self.lastInjectedBiliKey = key
                if let bv = biliID.bvid, !bv.isEmpty {
                    if self.inlineBiliHistory.last?.bvid != bv {
                        self.inlineBiliHistory.append((bvid: bv, title: self.inlineBiliTitle))
                        if self.inlineBiliHistory.count > 20 {
                            self.inlineBiliHistory.removeFirst()
                        }
                    }
                }
            }

            let rawCookie = await biliWeb.fetchCookieHeader(for: "https://www.bilibili.com/")
            let cookieHeader = await BiliGuestCookieManager.shared.enrichedCookie(base: rawCookie)
            if Task.isCancelled { return }

            Task {
                let related = await self.fetchBilibiliRelatedVideos(
                    bvid: biliID.bvid,
                    aid: biliID.aid,
                    cookieHeader: cookieHeader
                )
                await MainActor.run {
                    if self.inlineBiliLoadID == loadID {
                        self.inlineBiliRelated = related
                        self.inlineBiliRelatedLoading = false
                    }
                }
            }

            do {
                let stream = try await fetchBilibiliStream(
                    bvid: biliID.bvid,
                    aid: biliID.aid,
                    pageIndex: biliID.pageIndex,
                    cookieHeader: cookieHeader
                )
                if Task.isCancelled { return }

                let referer = biliID.bvid.map { "https://www.bilibili.com/video/\($0)/" } ?? "https://www.bilibili.com/"
                var headers: [String: String] = [
                    "Referer": referer,
                    "Origin": "https://www.bilibili.com",
                    "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"
                ]
                if !cookieHeader.isEmpty {
                    headers["Cookie"] = cookieHeader
                }

                var readyItem: AVPlayerItem? = nil
                var detectedURLForUI = ""

                var actualLoadedDuration: Double = stream.resolvedDurationSec
                // Ưu tiên 0 (Chuẩn Apple Native HLS v7 fMP4 từ sidx): phát đủ 100% thời lượng 20p–10 tiếng không qua AVMutableComposition!
                if let vm = stream.dashVideoMeta, let am = stream.dashAudioMeta {
                    if let hls = await buildNativeHLSFromDASH(videoMeta: vm, audioMeta: am, headers: headers) {
                        let hlsAsset = AVURLAsset(url: hls.url)
                        readyItem = AVPlayerItem(asset: hlsAsset)
                        detectedURLForUI = stream.dashVideoURLs.first ?? ""
                        if hls.durationSec > 1 { actualLoadedDuration = hls.durationSec }
                    }
                }
                // Ưu tiên 1: DASH đầy đủ 100% thời lượng (fallback AVMutableComposition qua proxy cục bộ)
                if readyItem == nil && !stream.dashVideoURLs.isEmpty && !stream.dashAudioURLs.isEmpty {
                    if let comp = await buildDASHComposition(videoURLs: stream.dashVideoURLs, audioURLs: stream.dashAudioURLs, headers: headers) {
                        readyItem = AVPlayerItem(asset: comp)
                        detectedURLForUI = stream.dashVideoURLs.first ?? ""
                        let d = comp.duration.seconds
                        if d.isFinite && d > 1 { actualLoadedDuration = d }
                    }
                }
                // Ưu tiên 2: Nhiều mảnh durl ghép liền mạch đủ 100% thời lượng (VD 21:30 = 3 mảnh)
                if readyItem == nil && stream.durlSegments.count >= 2 {
                    if let comp = await buildMultiSegmentComposition(segments: stream.durlSegments, headers: headers) {
                        readyItem = AVPlayerItem(asset: comp)
                        detectedURLForUI = stream.durlSegments.first?.urls.first ?? ""
                        let d = comp.duration.seconds
                        if d.isFinite && d > 1 { actualLoadedDuration = d }
                    }
                }
                // Ưu tiên 3: MP4 đơn đầy đủ thời lượng (qua proxy cục bộ để giữ nguyên Cookie SESSDATA + Referer qua 302 redirect)
                if readyItem == nil, let fullMP4 = stream.directMP4URLs.first, let url = URL(string: fullMP4) {
                    let playURL = BiliLocalDASHProxy.shared.registerSingle(mediaURL: url, contentType: "video/mp4", ext: "mp4", headers: headers) ?? url
                    let asset = AVURLAsset(url: playURL, options: playURL == url ? ["AVURLAssetHTTPHeaderFieldsKey": headers] : nil)
                    readyItem = AVPlayerItem(asset: asset)
                    detectedURLForUI = fullMP4
                }
                // Ưu tiên 4: fallback MP4 nếu Bilibili chỉ trả về 1 luồng duy nhất
                if readyItem == nil, let fb = stream.fallbackMP4URLs.first, let url = URL(string: fb) {
                    let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                    readyItem = AVPlayerItem(asset: asset)
                    detectedURLForUI = fb
                }

                guard let finalItem = readyItem else {
                    throw NSError(domain: "Bilibili", code: 404, userInfo: [NSLocalizedDescriptionKey: "Không lấy được luồng phát từ Bilibili."])
                }

                await MainActor.run {
                    guard self.inlineBiliLoadID == loadID, !Task.isCancelled, self.showInlineBiliPlayer else { return }
                    self.muteHiddenBiliWebView()
                    if let oldP = self.inlineBiliPlayer {
                        oldP.pause()
                        oldP.replaceCurrentItem(with: nil)
                    }
                    self.biliWeb.detectedVideoURL = detectedURLForUI
                    if !stream.title.isEmpty {
                        self.biliWeb.detectedTitle = stream.title
                        self.inlineBiliTitle = stream.title
                    }
                    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                    try? AVAudioSession.sharedInstance().setActive(true)

                    let player = AVPlayer(playerItem: finalItem)
                    self.inlineBiliPlayer = player
                    self.inlineBiliLoading = false
                    let expectedSec = Double(stream.expectedDurationSec)
                    let reallyTruncated = expectedSec > 30 && actualLoadedDuration > 1 && actualLoadedDuration < expectedSec * 0.90
                    if reallyTruncated {
                        let gotStr = Self.formatDurationShort(Int(actualLoadedDuration.rounded()))
                        let expStr = Self.formatDurationShort(stream.expectedDurationSec)
                        if stream.isChargingLocked {
                            self.inlineBiliError = "🔒 Video hội viên thu phí (充电专属) — Bilibili chỉ cho xem thử \(gotStr)/\(expStr). Hãy chọn video miễn phí khác!"
                        } else {
                            let hasLogin = cookieHeader.contains("SESSDATA=") ? "Có" : "Chưa"
                            self.inlineBiliError = "⚠️ Bị cắt \(gotStr)/\(expStr) • Nguồn: \(stream.sourceLabel) • Login: \(hasLogin)"
                        }
                    } else {
                        self.inlineBiliError = ""
                    }
                    player.play()
                }
            } catch {
                await MainActor.run {
                    guard self.inlineBiliLoadID == loadID, !Task.isCancelled else { return }
                    self.inlineBiliLoading = false
                    self.inlineBiliError = "Không mở được video Bilibili: \(error.localizedDescription)"
                    self.lastInjectedBiliKey = ""
                }
            }
        }
    }

    // MARK: - Native Full-Screen Preview Player (Bypasses Bilibili/Douyin HTML5 Mobile Limits!)
    private func openNativePreviewPlayerForCurrentPage() {
        inlineBiliPlayer?.pause()
        web.scanActiveVideoNow()
        let streamURL = web.detectedVideoURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageURL = web.currentPageURL.trimmingCharacters(in: .whitespacesAndNewlines)

        isLoadingPreviewPlayer = true
        downloadMessage = "Đang mở trình phát video..."

        Task {
            let cookieHeader = await web.fetchCookieHeader(for: pageURL.isEmpty ? streamURL : pageURL)
            var resolvedTitle = web.detectedTitle
            var resolvedDirectStreamURL = ""
            var readyItem: AVPlayerItem? = nil

            if pageURL.contains("bilibili.com") || pageURL.contains("b23.tv") {
                var headers: [String: String] = [
                    "Referer": "https://www.bilibili.com/",
                    "Origin": "https://www.bilibili.com",
                    "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"
                ]
                if !cookieHeader.isEmpty { headers["Cookie"] = cookieHeader }
                let fullBiliCookie = await BiliGuestCookieManager.shared.enrichedCookie(base: cookieHeader)
                headers["Cookie"] = fullBiliCookie
                if let biliID = await resolveBilibiliVideoID(from: pageURL),
                   let stream = try? await fetchBilibiliStream(bvid: biliID.bvid, aid: biliID.aid, pageIndex: biliID.pageIndex, cookieHeader: fullBiliCookie) {
                    if !stream.title.isEmpty { resolvedTitle = stream.title }
                    if !stream.dashVideoURLs.isEmpty && !stream.dashAudioURLs.isEmpty,
                       let comp = await buildDASHComposition(videoURLs: stream.dashVideoURLs, audioURLs: stream.dashAudioURLs, headers: headers) {
                        readyItem = AVPlayerItem(asset: comp)
                    } else if stream.durlSegments.count >= 2,
                              let comp = await buildMultiSegmentComposition(segments: stream.durlSegments, headers: headers) {
                        readyItem = AVPlayerItem(asset: comp)
                    } else if let mp4 = stream.directMP4URLs.first, let u = URL(string: mp4) {
                        readyItem = AVPlayerItem(asset: AVURLAsset(url: u, options: ["AVURLAssetHTTPHeaderFieldsKey": headers]))
                    } else if let fb = stream.fallbackMP4URLs.first, let u = URL(string: fb) {
                        readyItem = AVPlayerItem(asset: AVURLAsset(url: u, options: ["AVURLAssetHTTPHeaderFieldsKey": headers]))
                    }
                } else if let u = URL(string: streamURL), !streamURL.isEmpty {
                    readyItem = AVPlayerItem(asset: AVURLAsset(url: u, options: ["AVURLAssetHTTPHeaderFieldsKey": headers]))
                }
            } else {
                var resolvedURLStr = streamURL
                let referer = pageURL.hasPrefix("http") ? pageURL : "https://www.douyin.com/"
                if resolvedURLStr.isEmpty && (pageURL.contains("douyin.com") || pageURL.contains("iesdouyin.com")) {
                    if let (play, title) = try? await resolveDouyinMP4MultiSource(shareURL: pageURL) {
                        resolvedURLStr = play
                        resolvedTitle = title
                    }
                }
                if let u = URL(string: resolvedURLStr), !resolvedURLStr.isEmpty {
                    resolvedDirectStreamURL = resolvedURLStr
                    var headers: [String: String] = [
                        "Referer": referer,
                        "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
                    ]
                    if !cookieHeader.isEmpty { headers["Cookie"] = cookieHeader }
                    readyItem = AVPlayerItem(asset: AVURLAsset(url: u, options: ["AVURLAssetHTTPHeaderFieldsKey": headers]))
                }
            }

            await MainActor.run {
                self.isLoadingPreviewPlayer = false
                guard let item = readyItem else {
                    self.downloadMessage = "Chưa tìm thấy luồng video để phát. Hãy mở trang chi tiết video (BV... trên Bilibili TQ hoặc clip Douyin) rồi bấm Xem!"
                    return
                }
                self.downloadMessage = ""
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                try? AVAudioSession.sharedInstance().setActive(true)
                self.nativePreviewPlayer?.pause()
                self.nativePreviewPlayer?.replaceCurrentItem(with: nil)
                self.nativePreviewPlayer = AVPlayer(playerItem: item)
                self.verifiedPreviewStreamURL = resolvedDirectStreamURL
                self.verifiedPreviewPageURL = pageURL
                self.verifiedPreviewTitle = resolvedTitle
                self.verifiedPreviewAt = Date()
                self.nativePreviewTitle = resolvedTitle.isEmpty ? "Xem nhanh Video" : resolvedTitle
                self.showNativePreviewPlayer = true
                self.nativePreviewPlayer?.play()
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

    private func cancelActiveDownload() {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        isDownloading = false
        UIApplication.shared.isIdleTimerDisabled = false
        downloadMessage = "⏹️ Đã hủy tải video."
        if let items = try? FileManager.default.contentsOfDirectory(at: FileStorageManager.shared.tempFolderURL, includingPropertiesForKeys: nil) {
            for f in items where f.lastPathComponent.hasPrefix("dlpart_") {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    // MARK: - Download Current Sniffed Video Stream OR Page Link (Douyin + Bilibili!)
    private func downloadCurrentDetectedVideo() {
        let currentPageNow = web.currentPageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        // PRIORITY #1: Nếu user vừa bấm nút "Xem" để kiểm tra video trên đúng trang này trong vòng 2 phút -> khóa cứng đúng luồng video đó, TUYỆT ĐỐI không quét lại DOM để tránh tải nhầm video preload phía dưới!
        if !verifiedPreviewStreamURL.isEmpty,
           verifiedPreviewPageURL == currentPageNow,
           Date().timeIntervalSince(verifiedPreviewAt) <= 120 {
            let lockedStream = verifiedPreviewStreamURL
            let lockedPage = verifiedPreviewPageURL
            verifiedPreviewStreamURL = ""
            downloadMessage = "🎯 Đang tải đúng video vừa kiểm tra trong Xem..."
            startDirectStreamDownload(streamURL: lockedStream, pageURL: lockedPage)
            return
        }

        Task { @MainActor in
            let scanned = await web.scanActiveVideoAsync()
            let streamURL = scanned.videoUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            let pageURL = scanned.pageUrl.trimmingCharacters(in: .whitespacesAndNewlines)

            // If user is currently viewing a Bilibili video page, Bilibili HTML5 API gives clean 720p MP4 with audio!
            if pageURL.contains("bilibili.com/video/") || pageURL.contains("b23.tv") {
                downloadViaDouyinURL(pageURL)
                return
            }

            // Nếu bắt được link trang video Douyin (khi player dùng blob:), tự tách MP4 trực tiếp qua API Douyin
            if streamURL.contains("douyin.com/video/") || streamURL.contains("iesdouyin.com/share/video/") {
                downloadViaDouyinURL(streamURL)
                return
            }

            if streamURL.isEmpty {
                if pageURL.contains("/video/") || pageURL.contains("modal_id=") || pageURL.contains("v.douyin.com") || pageURL.contains("iesdouyin.com") || pageURL.contains("bilibili.com") {
                    downloadViaDouyinURL(pageURL)
                } else {
                    downloadMessage = "Chưa thấy luồng MP4 — hãy bấm phát video 1–2 giây rồi bấm lại Tải & Chọn (hoặc bấm nút link tím dán link chia sẻ)."
                }
                return
            }

            startDirectStreamDownload(streamURL: streamURL, pageURL: pageURL)
        }
    }

    private func startDirectStreamDownload(streamURL: String, pageURL: String) {

        isDownloading = true
        downloadMessage = "Đang tải video #\(queue.count + 1)..."

        let geminiKey = settings.allGeminiAPIKeys
        UIApplication.shared.isIdleTimerDisabled = true
        activeDownloadTask?.cancel()
        activeDownloadTask = Task {
            defer { Task { @MainActor in UIApplication.shared.isIdleTimerDisabled = false; self.activeDownloadTask = nil } }
            let cookieHeader = await web.fetchCookieHeader(for: streamURL)
            let referer = pageURL.contains("bilibili") ? "https://www.bilibili.com/" : (pageURL.hasPrefix("http") ? pageURL : "https://www.douyin.com/")
            do {
                let savedURL = try await downloadMP4Turbo(urls: [streamURL], referer: referer, cookieHeader: cookieHeader, label: "video")
                let dur = await loadDuration(savedURL)
                let rawTitle = web.detectedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                await MainActor.run { self.downloadMessage = "Đang dịch tiêu đề sát nghĩa sang tiếng Việt..." }
                let translated = await Self.translateVideoTitleForStudio(rawTitle: rawTitle, geminiAPIKey: geminiKey)
                let displayTitle = translated.title.isEmpty ? "Clip_\(queue.count + 1)" : translated.title
                await MainActor.run {
                    FileStorageManager.shared.saveDownloadedMeta(fileName: savedURL.lastPathComponent, title: displayTitle, episode: translated.episode)
                    if !displayTitle.isEmpty { self.settings.youtubeSeriesTitle = displayTitle }
                    if !translated.episode.isEmpty { self.settings.youtubeEpisode = translated.episode }
                    self.queue.append(DouyinQueueItem(url: savedURL, title: displayTitle, episode: translated.episode, durationSeconds: dur))
                    self.isDownloading = false
                    self.downloadMessage = "✅ Đã tải #\(self.queue.count) • Tự điền tên: \(displayTitle)"
                    FileStorageManager.shared.refresh()
                }
            } catch {
                if Task.isCancelled || (error is CancellationError) || (error as NSError).code == NSURLErrorCancelled {
                    await MainActor.run {
                        self.isDownloading = false
                        self.downloadMessage = "⏹️ Đã hủy tải video."
                    }
                    return
                }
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

        let geminiKey = settings.allGeminiAPIKeys
        UIApplication.shared.isIdleTimerDisabled = true
        activeDownloadTask?.cancel()
        activeDownloadTask = Task {
            defer { Task { @MainActor in UIApplication.shared.isIdleTimerDisabled = false; self.activeDownloadTask = nil } }
            do {
                // 1. Check for Bilibili Trung Quốc (URL, b23.tv, BV ID, av ID, ?p=N, or Base64 Bilibili kouling!)
                if let biliID = await resolveBilibiliVideoID(from: trimmed) {
                    await MainActor.run { self.downloadMessage = "Đang kết nối máy chủ Bili Trung nhanh nhất (\(biliID.display))..." }
                    let rawCookie = await web.fetchCookieHeader(for: "https://www.bilibili.com/")
                    let cookieHeader = await BiliGuestCookieManager.shared.enrichedCookie(base: rawCookie)
                    let stream = try await fetchBilibiliStream(
                        bvid: biliID.bvid,
                        aid: biliID.aid,
                        pageIndex: biliID.pageIndex,
                        cookieHeader: cookieHeader
                    )
                    let rawTitle = stream.title
                    let referer = biliID.bvid.map { "https://www.bilibili.com/video/\($0)/" } ?? "https://www.bilibili.com/"
                    let savedURL: URL
                    if !stream.dashVideoURLs.isEmpty && !stream.dashAudioURLs.isEmpty {
                        await MainActor.run { self.downloadMessage = "Đang tải luồng hình đầy đủ Bili Trung (\(stream.sourceLabel))..." }
                        let vFile = try await downloadMP4Turbo(
                            urls: stream.dashVideoURLs,
                            referer: referer,
                            cookieHeader: cookieHeader,
                            label: "hình Bili Trung"
                        )
                        await MainActor.run { self.downloadMessage = "Đang tải luồng tiếng đầy đủ Bili Trung..." }
                        let aFile = try await downloadMP4Turbo(
                            urls: stream.dashAudioURLs,
                            referer: referer,
                            cookieHeader: cookieHeader,
                            label: "tiếng Bili Trung"
                        )
                        await MainActor.run { self.downloadMessage = "Đang ghép hình & tiếng gốc (không giảm chất lượng)..." }
                        savedURL = try await muxLocalVideoAndAudio(videoURL: vFile, audioURL: aFile)
                        try? FileManager.default.removeItem(at: vFile)
                        try? FileManager.default.removeItem(at: aFile)
                    } else if stream.durlSegments.count >= 2 {
                        var partURLs: [URL] = []
                        for (sIdx, seg) in stream.durlSegments.enumerated() {
                            await MainActor.run { self.downloadMessage = "Đang tải đoạn \(sIdx + 1)/\(stream.durlSegments.count) Bili Trung..." }
                            let pFile = try await downloadMP4Turbo(
                                urls: seg.urls,
                                referer: referer,
                                cookieHeader: cookieHeader,
                                label: "đoạn \(sIdx + 1)"
                            )
                            partURLs.append(pFile)
                        }
                        await MainActor.run { self.downloadMessage = "Đang ghép \(partURLs.count) đoạn thành video đầy đủ..." }
                        savedURL = try await Self.mergeVideosSequentially(urls: partURLs)
                        for p in partURLs { try? FileManager.default.removeItem(at: p) }
                    } else if !stream.directMP4URLs.isEmpty {
                        savedURL = try await downloadMP4Turbo(
                            urls: stream.directMP4URLs,
                            referer: referer,
                            cookieHeader: cookieHeader,
                            label: "Bili Trung"
                        )
                    } else if !stream.fallbackMP4URLs.isEmpty {
                        savedURL = try await downloadMP4Turbo(
                            urls: stream.fallbackMP4URLs,
                            referer: referer,
                            cookieHeader: cookieHeader,
                            label: "Bili Trung"
                        )
                    } else {
                        throw NSError(domain: "Bilibili", code: 404, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy luồng tải từ Bilibili."])
                    }
                    let dur = await loadDuration(savedURL)
                    await MainActor.run { self.downloadMessage = "Đang dịch sát nghĩa tiêu đề video sang tiếng Việt..." }
                    let translated = await Self.translateVideoTitleForStudio(rawTitle: rawTitle, geminiAPIKey: geminiKey)
                    let finalTitle = translated.title.isEmpty ? rawTitle : translated.title
                    await MainActor.run {
                        FileStorageManager.shared.saveDownloadedMeta(fileName: savedURL.lastPathComponent, title: finalTitle, episode: translated.episode)
                        if !finalTitle.isEmpty { self.settings.youtubeSeriesTitle = finalTitle }
                        if !translated.episode.isEmpty { self.settings.youtubeEpisode = translated.episode }
                        self.queue.append(DouyinQueueItem(url: savedURL, title: finalTitle, episode: translated.episode, durationSeconds: dur))
                        self.isDownloading = false
                        let epNote = translated.episode.isEmpty ? "" : " [Tập \(translated.episode)]"
                        self.downloadMessage = "✅ Đã tải Bili Trung #\(self.queue.count)\(epNote): \(finalTitle)"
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
                let (playURL, rawTitle) = try await resolveDouyinMP4MultiSource(shareURL: extracted)
                let savedURL = try await downloadMP4Turbo(urls: [playURL], referer: "https://www.douyin.com/", cookieHeader: "", label: "Douyin")
                let dur = await loadDuration(savedURL)
                await MainActor.run { self.downloadMessage = "Đang dịch sát nghĩa tiêu đề video sang tiếng Việt..." }
                let translated = await Self.translateVideoTitleForStudio(rawTitle: rawTitle, geminiAPIKey: geminiKey)
                let finalTitle = translated.title.isEmpty ? rawTitle : translated.title
                await MainActor.run {
                    FileStorageManager.shared.saveDownloadedMeta(fileName: savedURL.lastPathComponent, title: finalTitle, episode: translated.episode)
                    if !finalTitle.isEmpty { self.settings.youtubeSeriesTitle = finalTitle }
                    if !translated.episode.isEmpty { self.settings.youtubeEpisode = translated.episode }
                    self.queue.append(DouyinQueueItem(url: savedURL, title: finalTitle, episode: translated.episode, durationSeconds: dur))
                    self.isDownloading = false
                    self.downloadMessage = "✅ Đã tải Douyin #\(self.queue.count): \(finalTitle)"
                    FileStorageManager.shared.refresh()
                }
            } catch {
                if Task.isCancelled || (error is CancellationError) || (error as NSError).code == NSURLErrorCancelled {
                    await MainActor.run {
                        self.isDownloading = false
                        self.downloadMessage = "⏹️ Đã hủy tải video."
                    }
                    return
                }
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

    private struct BiliDurlSegment {
        let urls: [String]
        let lengthSec: Double
    }

    private struct BiliDASHTrackMeta {
        let urls: [String]
        let initRange: String
        let indexRange: String
        let bandwidth: Int
        let width: Int
        let height: Int
        let codecs: String
    }

    private struct BiliStreamResult {
        let title: String
        let expectedDurationSec: Int
        let resolvedDurationSec: Double
        let directMP4URLs: [String]
        let durlSegments: [BiliDurlSegment]
        let dashVideoURLs: [String]
        let dashAudioURLs: [String]
        let dashVideoMeta: BiliDASHTrackMeta?
        let dashAudioMeta: BiliDASHTrackMeta?
        let fallbackMP4URLs: [String]
        let isPreviewTruncated: Bool
        let isChargingLocked: Bool
        let sourceLabel: String
    }

    private func muxLocalVideoAndAudio(videoURL: URL, audioURL: URL) async throws -> URL {
        let vAsset = AVURLAsset(url: videoURL)
        let aAsset = AVURLAsset(url: audioURL)
        let vTracks = try await vAsset.loadTracks(withMediaType: .video)
        let aTracks = try await aAsset.loadTracks(withMediaType: .audio)
        let vDur = try await vAsset.load(.duration)
        let aDur = try await aAsset.load(.duration)
        guard let vTrack = vTracks.first, let aTrack = aTracks.first else {
            throw NSError(domain: "Bilibili", code: 21, userInfo: [NSLocalizedDescriptionKey: "Thiếu luồng hình hoặc tiếng khi ghép MP4."])
        }
        let finalDur = (aDur.isNumeric && aDur.seconds > 1) ? CMTimeMinimum(vDur, aDur) : vDur
        let comp = AVMutableComposition()
        if let compV = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try compV.insertTimeRange(CMTimeRange(start: .zero, duration: finalDur), of: vTrack, at: .zero)
            if let pref = try? await vTrack.load(.preferredTransform) {
                compV.preferredTransform = pref
            }
        }
        if let compA = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try compA.insertTimeRange(CMTimeRange(start: .zero, duration: finalDur), of: aTrack, at: .zero)
        }
        let outURL = FileStorageManager.shared.douyinFolderURL
            .appendingPathComponent("Video_\(Int(Date().timeIntervalSince1970))_\(Int.random(in: 100...999)).mp4")
        if FileManager.default.fileExists(atPath: outURL.path) {
            try? FileManager.default.removeItem(at: outURL)
        }
        guard let exporter = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(domain: "Bilibili", code: 22, userInfo: [NSLocalizedDescriptionKey: "Không khởi tạo được bộ ghép MP4."])
        }
        exporter.outputURL = outURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously { cont.resume() }
        }
        guard exporter.status == .completed else {
            throw exporter.error ?? NSError(domain: "Bilibili", code: 23, userInfo: [NSLocalizedDescriptionKey: "Ghép video và âm thanh Bilibili thất bại."])
        }
        return outURL
    }

    private func fetchBilibiliStream(bvid: String?, aid: String?, pageIndex: Int = 1, cookieHeader: String = "") async throws -> BiliStreamResult {
        let queryParam: String
        if let b = bvid {
            queryParam = "bvid=\(b)"
        } else if let a = aid {
            queryParam = "aid=\(a)"
        } else {
            throw NSError(domain: "Bilibili", code: 1, userInfo: [NSLocalizedDescriptionKey: "Thiếu mã video Bilibili Trung Quốc."])
        }

        let enrichedCookie = await BiliGuestCookieManager.shared.enrichedCookie(base: cookieHeader)
        let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
        let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"
        guard let viewURL = URL(string: "https://api.bilibili.com/x/web-interface/view?\(queryParam)") else {
            throw NSError(domain: "Bilibili", code: 2, userInfo: [NSLocalizedDescriptionKey: "URL API Bilibili không hợp lệ."])
        }
        // Dùng URLSession riêng tắt httpCookieStorage & cache để Cookie SESSDATA từ WKWebView LUÔN được gửi chính xác (không bị URLSession.shared ghi đè hay dính cache 5:50 cũ!)
        let biliCfg = URLSessionConfiguration.ephemeral
        biliCfg.httpShouldSetCookies = false
        biliCfg.httpCookieStorage = nil
        biliCfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        biliCfg.urlCache = nil
        let biliSession = URLSession(configuration: biliCfg)
        defer { biliSession.finishTasksAndInvalidate() }

        var viewReq = URLRequest(url: viewURL)
        viewReq.timeoutInterval = 18
        viewReq.httpShouldHandleCookies = false
        viewReq.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        viewReq.setValue(desktopUA, forHTTPHeaderField: "User-Agent")
        viewReq.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        viewReq.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
        if !enrichedCookie.isEmpty { viewReq.setValue(enrichedCookie, forHTTPHeaderField: "Cookie") }

        let (viewData, _) = try await biliSession.data(for: viewReq)
        guard let vJson = try JSONSerialization.jsonObject(with: viewData) as? [String: Any],
              let d = vJson["data"] as? [String: Any] else {
            throw NSError(domain: "Bilibili", code: 3, userInfo: [NSLocalizedDescriptionKey: "Không lấy được thông tin video Bilibili Trung Quốc."])
        }

        var cid: Int64? = (d["cid"] as? Int64) ?? (d["cid"] as? Int).map({ Int64($0) })
        var expectedDurSec: Int = (d["duration"] as? Int) ?? 0
        if let pages = d["pages"] as? [[String: Any]], !pages.isEmpty {
            let safeIdx = max(0, min(pages.count - 1, pageIndex - 1))
            if let pCid = (pages[safeIdx]["cid"] as? Int64) ?? (pages[safeIdx]["cid"] as? Int).map({ Int64($0) }) {
                cid = pCid
            }
            if let pDur = pages[safeIdx]["duration"] as? Int, pDur > 0 {
                expectedDurSec = pDur
            }
        }
        guard let resolvedCid = cid else {
            throw NSError(domain: "Bilibili", code: 3, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy cid video Bilibili."])
        }

        let isUpowerExclusive = (d["is_upower_exclusive"] as? Bool) ?? false
        let isUpowerPlay = (d["is_upower_play"] as? Bool) ?? false
        let isUpowerPreview = (d["is_upower_preview"] as? Bool) ?? false
        let rights = d["rights"] as? [String: Any]
        let isUgcPay = ((rights?["ugc_pay"] as? Int) ?? 0) == 1 || ((rights?["pay"] as? Int) ?? 0) == 1
        let isChargingLocked = (isUpowerExclusive && !isUpowerPlay) || (isUpowerPreview && !isUpowerPlay) || isUgcPay
        let resolvedBvid = (d["bvid"] as? String) ?? bvid ?? ""
        let title = (d["title"] as? String).flatMap { $0.isEmpty ? nil : $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? "Bilibili_\(resolvedBvid)"
        let playParam = !resolvedBvid.isEmpty ? "bvid=\(resolvedBvid)" : queryParam
        let referer = !resolvedBvid.isEmpty ? "https://www.bilibili.com/video/\(resolvedBvid)/" : "https://www.bilibili.com/"
        let minFullSec = expectedDurSec > 20 ? Double(expectedDurSec) * 0.90 : 0.0

        func queryPlayAPI(_ urlStr: String, userAgent: String) async -> [String: Any]? {
            guard let playAPI = URL(string: urlStr) else { return nil }
            var req = URLRequest(url: playAPI)
            req.timeoutInterval = 18
            req.httpShouldHandleCookies = false
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            req.setValue(referer, forHTTPHeaderField: "Referer")
            req.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
            if !enrichedCookie.isEmpty { req.setValue(enrichedCookie, forHTTPHeaderField: "Cookie") }
            guard let (data, _) = try? await biliSession.data(for: req),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let code = json["code"] as? Int, code == 0,
                  let pd = json["data"] as? [String: Any] else { return nil }
            return pd
        }

        func fetchPlayInfoFromHTML() async -> [String: Any]? {
            guard !resolvedBvid.isEmpty else { return nil }
            let pSuffix = pageIndex > 1 ? "?p=\(pageIndex)" : ""
            guard let htmlURL = URL(string: "https://www.bilibili.com/video/\(resolvedBvid)/\(pSuffix)") else { return nil }
            var req = URLRequest(url: htmlURL)
            req.timeoutInterval = 18
            req.httpShouldHandleCookies = false
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            req.setValue(desktopUA, forHTTPHeaderField: "User-Agent")
            req.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
            if !enrichedCookie.isEmpty { req.setValue(enrichedCookie, forHTTPHeaderField: "Cookie") }
            guard let (data, _) = try? await biliSession.data(for: req),
                  let html = String(data: data, encoding: .utf8) else { return nil }
            let marker = "window.__playinfo__="
            guard let mRange = html.range(of: marker) else { return nil }
            let after = html[mRange.upperBound...]
            guard let endRange = after.range(of: "</script>") else { return nil }
            let jsonStr = String(after[..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let jData = jsonStr.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: jData) as? [String: Any],
                  let pd = json["data"] as? [String: Any] else { return nil }
            return pd
        }

        func extractAllDurlSegments(_ pd: [String: Any]) -> (segments: [BiliDurlSegment], totalSec: Double) {
            guard let durl = pd["durl"] as? [[String: Any]], !durl.isEmpty else { return ([], 0) }
            var segs: [BiliDurlSegment] = []
            var totalMs: Double = 0
            for entry in durl {
                var cands: [String] = []
                if let mp4 = entry["url"] as? String, !mp4.isEmpty { cands.append(mp4) }
                if let backups = entry["backup_url"] as? [String] {
                    for b in backups where !b.isEmpty && !cands.contains(b) { cands.append(b) }
                }
                if !cands.isEmpty {
                    let lenMs = (entry["length"] as? Double) ?? Double((entry["length"] as? Int) ?? 0)
                    totalMs += lenMs
                    segs.append(BiliDurlSegment(urls: cands, lengthSec: lenMs / 1000.0))
                }
            }
            let apiTL = ((pd["timelength"] as? Double) ?? Double((pd["timelength"] as? Int) ?? 0)) / 1000.0
            let sumSec = totalMs / 1000.0
            let effectiveDur = (apiTL > 1 && sumSec > 1) ? min(apiTL, sumSec) : max(apiTL, sumSec)
            return (segs, effectiveDur)
        }

        func extractDASH(_ pd: [String: Any]) -> (videoURLs: [String], audioURLs: [String], videoMeta: BiliDASHTrackMeta?, audioMeta: BiliDASHTrackMeta?, durSec: Double) {
            guard let dash = pd["dash"] as? [String: Any],
                  let videos = dash["video"] as? [[String: Any]],
                  let audios = dash["audio"] as? [[String: Any]],
                  !videos.isEmpty, !audios.isEmpty else { return ([], [], nil, nil, 0) }

            let avcVideos = videos.filter { ($0["codecid"] as? Int) == 7 }
            let pool = avcVideos.isEmpty ? videos : avcVideos
            let preferredQNs = [64, 32, 80, 16]
            let chosenVideo = pool.sorted { a, b in
                let qa = (a["id"] as? Int) ?? 0
                let qb = (b["id"] as? Int) ?? 0
                let ia = preferredQNs.firstIndex(of: qa) ?? 99
                let ib = preferredQNs.firstIndex(of: qb) ?? 99
                if ia != ib { return ia < ib }
                return qa > qb
            }.first

            let chosenAudio = audios.sorted { a, b in
                ((a["id"] as? Int) ?? 0) > ((b["id"] as? Int) ?? 0)
            }.first

            func urlsFrom(_ dict: [String: Any]?) -> [String] {
                guard let dict = dict else { return [] }
                var out: [String] = []
                for k in ["baseUrl", "base_url"] {
                    if let u = dict[k] as? String, !u.isEmpty, !out.contains(u) { out.append(u) }
                }
                for k in ["backupUrl", "backup_url"] {
                    if let arr = dict[k] as? [String] {
                        for u in arr where !u.isEmpty && !out.contains(u) { out.append(u) }
                    }
                }
                return out
            }
            func metaFrom(_ dict: [String: Any]?) -> BiliDASHTrackMeta? {
                guard let dict = dict else { return nil }
                let urls = urlsFrom(dict)
                guard !urls.isEmpty else { return nil }
                let sb = (dict["SegmentBase"] as? [String: Any]) ?? (dict["segment_base"] as? [String: Any]) ?? [:]
                let initR = (sb["Initialization"] as? String) ?? (sb["initialization"] as? String) ?? ""
                let idxR = (sb["indexRange"] as? String) ?? (sb["index_range"] as? String) ?? ""
                let bw = (dict["bandwidth"] as? Int) ?? 1_500_000
                let w = (dict["width"] as? Int) ?? 0
                let h = (dict["height"] as? Int) ?? 0
                let codecs = (dict["codecs"] as? String) ?? ""
                return BiliDASHTrackMeta(urls: urls, initRange: initR, indexRange: idxR, bandwidth: bw, width: w, height: h, codecs: codecs)
            }
            let dashDur = (dash["duration"] as? Double) ?? Double((dash["duration"] as? Int) ?? 0)
            let tlDur = ((pd["timelength"] as? Double) ?? Double((pd["timelength"] as? Int) ?? 0)) / 1000.0
            return (urlsFrom(chosenVideo), urlsFrom(chosenAudio), metaFrom(chosenVideo), metaFrom(chosenAudio), max(dashDur, tlDur))
        }

        // Lưu kết quả tốt nhất (thời lượng dài nhất!) qua TẤT CẢ các nguồn — tuyệt đối không dừng ở bản cắt 8:30/9:30/10:00!
        var bestResult: BiliStreamResult? = nil
        func consider(_ candidate: BiliStreamResult) {
            if let cur = bestResult {
                if candidate.resolvedDurationSec > cur.resolvedDurationSec + 5.0 {
                    bestResult = candidate
                }
            } else {
                bestResult = candidate
            }
        }

        // BƯỚC 1 (Ưu tiên cao nhất — chuẩn yt-dlp): WBI-signed DASH fnval=4048 & 16 -> phát Native HLS v7 fMP4 đủ 100% thời lượng!
        var wbiEndpoints: [(String, String, String)] = []
        for fnvalStr in ["4048", "16"] {
            var wbiParams: [String: String] = [
                "cid": String(resolvedCid),
                "qn": "80",
                "fnval": fnvalStr,
                "fnver": "0",
                "fourk": "1"
            ]
            if !enrichedCookie.contains("SESSDATA=") {
                wbiParams["try_look"] = "1"
            }
            if !resolvedBvid.isEmpty { wbiParams["bvid"] = resolvedBvid }
            else if let a = aid { wbiParams["avid"] = a }
            if let signedQ = await BiliWBISigner.shared.signedQuery(params: wbiParams, cookieHeader: enrichedCookie) {
                wbiEndpoints.append(("https://api.bilibili.com/x/player/wbi/playurl?\(signedQ)", desktopUA, "WBI-DASH-\(fnvalStr)"))
            }
        }
        wbiEndpoints.append(contentsOf: [
            ("https://api.bilibili.com/x/player/playurl?\(playParam)&cid=\(resolvedCid)&qn=64&fnval=4048&fnver=0&fourk=0&try_look=1", desktopUA, "DASH-4048"),
            ("https://api.bilibili.com/x/player/playurl?\(playParam)&cid=\(resolvedCid)&qn=64&fnval=16&fnver=0&fourk=0&try_look=1", desktopUA, "DASH-16"),
            ("https://api.bilibili.com/x/player/playurl?\(playParam)&cid=\(resolvedCid)&qn=32&fnval=16&fnver=0&try_look=1", ua, "DASH-16-480p")
        ])

        for (epURL, epUA, label) in wbiEndpoints {
            if let pd = await queryPlayAPI(epURL, userAgent: epUA) {
                let dash = extractDASH(pd)
                if !dash.videoURLs.isEmpty && !dash.audioURLs.isEmpty {
                    let cand = BiliStreamResult(
                        title: title,
                        expectedDurationSec: expectedDurSec,
                        resolvedDurationSec: dash.durSec,
                        directMP4URLs: [],
                        durlSegments: [],
                        dashVideoURLs: dash.videoURLs,
                        dashAudioURLs: dash.audioURLs,
                        dashVideoMeta: dash.videoMeta,
                        dashAudioMeta: dash.audioMeta,
                        fallbackMP4URLs: [],
                        isPreviewTruncated: (minFullSec > 0 && dash.durSec > 1 && dash.durSec < minFullSec),
                        isChargingLocked: isChargingLocked,
                        sourceLabel: label
                    )
                    consider(cand)
                    if minFullSec == 0 || dash.durSec >= minFullSec {
                        return cand
                    }
                }
            }
        }

        // BƯỚC 2: Quét trực tiếp window.__playinfo__ từ trang HTML desktop Bilibili (giống yt-dlp!)
        if let htmlPD = await fetchPlayInfoFromHTML() {
            let dash = extractDASH(htmlPD)
            if !dash.videoURLs.isEmpty && !dash.audioURLs.isEmpty {
                let cand = BiliStreamResult(
                    title: title,
                    expectedDurationSec: expectedDurSec,
                    resolvedDurationSec: dash.durSec,
                    directMP4URLs: [],
                    durlSegments: [],
                    dashVideoURLs: dash.videoURLs,
                    dashAudioURLs: dash.audioURLs,
                    dashVideoMeta: dash.videoMeta,
                    dashAudioMeta: dash.audioMeta,
                    fallbackMP4URLs: [],
                    isPreviewTruncated: (minFullSec > 0 && dash.durSec > 1 && dash.durSec < minFullSec),
                    isChargingLocked: isChargingLocked,
                    sourceLabel: "HTML-DASH"
                )
                consider(cand)
                if minFullSec == 0 || dash.durSec >= minFullSec {
                    return cand
                }
            }
            let durlInfo = extractAllDurlSegments(htmlPD)
            if !durlInfo.segments.isEmpty {
                let cand = BiliStreamResult(
                    title: title,
                    expectedDurationSec: expectedDurSec,
                    resolvedDurationSec: durlInfo.totalSec,
                    directMP4URLs: durlInfo.segments.count == 1 ? durlInfo.segments[0].urls : [],
                    durlSegments: durlInfo.segments,
                    dashVideoURLs: [],
                    dashAudioURLs: [],
                    dashVideoMeta: nil,
                    dashAudioMeta: nil,
                    fallbackMP4URLs: durlInfo.segments[0].urls,
                    isPreviewTruncated: (minFullSec > 0 && durlInfo.totalSec > 1 && durlInfo.totalSec < minFullSec),
                    isChargingLocked: isChargingLocked,
                    sourceLabel: durlInfo.segments.count > 1 ? "HTML-Multi(\(durlInfo.segments.count))" : "HTML-MP4"
                )
                consider(cand)
                if minFullSec == 0 || durlInfo.totalSec >= minFullSec {
                    return cand
                }
            }
        }

        // BƯỚC 3: Thử API MP4 / FLV đa đoạn (GIỮ NGUYÊN TẤT CẢ các đoạn durl[0..N], không bao giờ bỏ đoạn!)
        let multiEndpoints: [(String, String, String)] = [
            ("https://api.bilibili.com/x/player/playurl?\(playParam)&cid=\(resolvedCid)&qn=80&fnval=1&high_quality=1&platform=pc", desktopUA, "PC-MP4-80"),
            ("https://api.bilibili.com/x/player/playurl?\(playParam)&cid=\(resolvedCid)&qn=64&fnval=1&high_quality=1&platform=pc&try_look=1", desktopUA, "PC-MP4-64"),
            ("https://api.bilibili.com/x/player/playurl?\(playParam)&cid=\(resolvedCid)&qn=64&fnval=0&platform=pc&try_look=1", desktopUA, "PC-FLV"),
            ("https://api.bilibili.com/x/player/playurl?\(playParam)&cid=\(resolvedCid)&qn=64&fnval=1&platform=html5&high_quality=1", ua, "H5-720p")
        ]
        for (epURL, epUA, label) in multiEndpoints {
            if let pd = await queryPlayAPI(epURL, userAgent: epUA) {
                let durlInfo = extractAllDurlSegments(pd)
                if !durlInfo.segments.isEmpty {
                    let cand = BiliStreamResult(
                        title: title,
                        expectedDurationSec: expectedDurSec,
                        resolvedDurationSec: durlInfo.totalSec,
                        directMP4URLs: durlInfo.segments.count == 1 ? durlInfo.segments[0].urls : [],
                        durlSegments: durlInfo.segments,
                        dashVideoURLs: [],
                        dashAudioURLs: [],
                        dashVideoMeta: nil,
                        dashAudioMeta: nil,
                        fallbackMP4URLs: durlInfo.segments[0].urls,
                        isPreviewTruncated: (minFullSec > 0 && durlInfo.totalSec > 1 && durlInfo.totalSec < minFullSec),
                        isChargingLocked: isChargingLocked,
                        sourceLabel: durlInfo.segments.count > 1 ? "\(label)(\(durlInfo.segments.count))" : label
                    )
                    consider(cand)
                    if minFullSec == 0 || durlInfo.totalSec >= minFullSec {
                        return cand
                    }
                }
            }
        }

        if let best = bestResult {
            return best
        }
        throw NSError(domain: "Bilibili", code: 5, userInfo: [NSLocalizedDescriptionKey: "Video Bilibili này không hỗ trợ phát/tải công khai (có thể cần đăng nhập hoặc là phim VIP)."])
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

    // MARK: - Turbo 6-Connection Parallel HTTP Range Downloader + Mirror Failover + Live Progress
    private func makeDownloadSession() -> URLSession {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 45
        cfg.timeoutIntervalForResource = 1800
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.waitsForConnectivity = true
        return URLSession(configuration: cfg)
    }

    private func makeMediaRequest(url: URL, referer: String, cookieHeader: String, rangeHeader: String? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.timeoutInterval = 45
        req.setValue(referer, forHTTPHeaderField: "Referer")
        if referer.contains("bilibili") {
            req.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
        }
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        if !cookieHeader.isEmpty {
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        if let r = rangeHeader {
            req.setValue(r, forHTTPHeaderField: "Range")
        }
        return req
    }

    private func probeFastestMirror(urls: [String], referer: String, cookieHeader: String, session: URLSession) async -> (url: URL, totalSize: Int64, supportsRange: Bool)? {
        let validURLs = urls.compactMap { URL(string: $0) }
        guard !validURLs.isEmpty else { return nil }
        for u in validURLs {
            let req = makeMediaRequest(url: u, referer: referer, cookieHeader: cookieHeader, rangeHeader: "bytes=0-1")
            if let (_, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode) {
                if http.statusCode == 206,
                   let cr = http.value(forHTTPHeaderField: "Content-Range"),
                   let slash = cr.lastIndex(of: "/"),
                   let total = Int64(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)),
                   total > 20_000 {
                    return (u, total, true)
                }
                let cl = http.expectedContentLength
                return (u, max(0, cl), false)
            }
        }
        return (validURLs[0], 0, false)
    }

    private func downloadMP4Turbo(urls: [String], referer: String, cookieHeader: String, label: String) async throws -> URL {
        let validURLs = urls.compactMap { URL(string: $0) }
        guard !validURLs.isEmpty else {
            throw NSError(domain: "Downloader", code: 10, userInfo: [NSLocalizedDescriptionKey: "URL video không hợp lệ."])
        }
        try Task.checkCancellation()
        let session = makeDownloadSession()
        defer {
            if Task.isCancelled {
                session.invalidateAndCancel()
            } else {
                session.finishTasksAndInvalidate()
            }
        }

        let dest = FileStorageManager.shared.douyinFolderURL
            .appendingPathComponent("Video_\(Int(Date().timeIntervalSince1970))_\(Int.random(in: 100...999)).mp4")
        if FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.removeItem(at: dest)
        }

        // Probe server for total file size & HTTP Range support
        if let probe = await probeFastestMirror(urls: urls, referer: referer, cookieHeader: cookieHeader, session: session),
           probe.supportsRange,
           probe.totalSize >= 4_000_000 {
            let totalSize = probe.totalSize
            let partCount = totalSize >= 30_000_000 ? 6 : 4
            let chunkSize = (totalSize + Int64(partCount) - 1) / Int64(partCount)
            let startTime = Date()
            let progressLock = NSLock()
            var completedBytes: Int64 = 0
            var lastUIUpdate = Date.distantPast

            // Reorder mirror list putting fastest probed URL first
            var orderedMirrors = [probe.url]
            for u in validURLs where u != probe.url { orderedMirrors.append(u) }

            let totalMB = Double(totalSize) / (1024.0 * 1024.0)
            await MainActor.run {
                self.downloadMessage = String(format: "Tăng tốc %d luồng %@ (%.1f MB)...", partCount, label, totalMB)
            }

            let partFiles: [URL?] = try await withThrowingTaskGroup(of: (Int, URL).self) { group in
                for idx in 0..<partCount {
                    let startByte = Int64(idx) * chunkSize
                    let endByte = min(totalSize - 1, startByte + chunkSize - 1)
                    if startByte > endByte { continue }
                    let expectedLen = endByte - startByte + 1
                    group.addTask {
                        let rangeVal = "bytes=\(startByte)-\(endByte)"
                        var lastErr: Error = NSError(domain: "Downloader", code: 12, userInfo: [NSLocalizedDescriptionKey: "Lỗi tải phân đoạn #\(idx + 1)"])
                        for attempt in 0..<3 {
                            let mirrorURL = orderedMirrors[(idx + attempt) % orderedMirrors.count]
                            let req = self.makeMediaRequest(url: mirrorURL, referer: referer, cookieHeader: cookieHeader, rangeHeader: rangeVal)
                            do {
                                let (tmpURL, resp) = try await session.download(for: req)
                                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                                guard code == 206 || code == 200 else {
                                    throw NSError(domain: "Downloader", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"])
                                }
                                let fSize = (try? FileManager.default.attributesOfItem(atPath: tmpURL.path)[.size] as? Int64) ?? 0
                                guard fSize >= expectedLen - 4 else {
                                    try? FileManager.default.removeItem(at: tmpURL)
                                    throw NSError(domain: "Downloader", code: 13, userInfo: [NSLocalizedDescriptionKey: "Phân đoạn bị thiếu byte"])
                                }
                                let partDest = FileStorageManager.shared.tempFolderURL
                                    .appendingPathComponent("dlpart_\(UUID().uuidString.prefix(6))_\(idx).bin")
                                try? FileManager.default.removeItem(at: partDest)
                                try FileManager.default.moveItem(at: tmpURL, to: partDest)

                                let (done, now, shouldUpdate): (Int64, Date, Bool) = {
                                    progressLock.lock()
                                    defer { progressLock.unlock() }
                                    completedBytes += fSize
                                    let d = completedBytes
                                    let t = Date()
                                    let upd = t.timeIntervalSince(lastUIUpdate) >= 0.35 || d >= totalSize
                                    if upd { lastUIUpdate = t }
                                    return (d, t, upd)
                                }()

                                if shouldUpdate {
                                    let pct = min(99, Int((Double(done) / Double(totalSize)) * 100.0))
                                    let doneMB = Double(done) / (1024.0 * 1024.0)
                                    let elapsed = max(0.3, now.timeIntervalSince(startTime))
                                    let speed = doneMB / elapsed
                                    await MainActor.run {
                                        self.downloadMessage = String(format: "Đang tải %@: %d%% (%.1f/%.1f MB • %.1f MB/s)", label, pct, doneMB, totalMB, speed)
                                    }
                                }
                                return (idx, partDest)
                            } catch {
                                lastErr = error
                                try? await Task.sleep(nanoseconds: 400_000_000)
                            }
                        }
                        throw lastErr
                    }
                }
                var ordered = [URL?](repeating: nil, count: partCount)
                for try await (idx, url) in group {
                    ordered[idx] = url
                }
                return ordered
            }

            // Stream-merge downloaded parts sequentially into final MP4 (1 MB RAM buffer!)
            FileManager.default.createFile(atPath: dest.path, contents: nil)
            let outHandle = try FileHandle(forWritingTo: dest)
            defer {
                try? outHandle.close()
                for p in partFiles.compactMap({ $0 }) {
                    try? FileManager.default.removeItem(at: p)
                }
            }
            for p in partFiles.compactMap({ $0 }) {
                let inHandle = try FileHandle(forReadingFrom: p)
                defer { try? inHandle.close() }
                while true {
                    let chunk = inHandle.readData(ofLength: 1_048_576)
                    if chunk.isEmpty { break }
                    outHandle.write(chunk)
                }
            }
            let finalSize = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
            if finalSize > 20_000 {
                return dest
            }
            try? FileManager.default.removeItem(at: dest)
        }

        // Single-stream fallback with mirror failover (30-min timeout)
        var lastError: Error = NSError(domain: "Downloader", code: 14, userInfo: [NSLocalizedDescriptionKey: "Không tải được video từ máy chủ."])
        for u in validURLs {
            let req = makeMediaRequest(url: u, referer: referer, cookieHeader: cookieHeader)
            do {
                let (tempURL, resp) = try await session.download(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
                guard (200...299).contains(code) else {
                    throw NSError(domain: "Downloader", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"])
                }
                let size = (try? FileManager.default.attributesOfItem(atPath: tempURL.path)[.size] as? Int64) ?? 0
                guard size > 20_000 else {
                    throw NSError(domain: "Downloader", code: 11, userInfo: [NSLocalizedDescriptionKey: "File tải về quá nhỏ (bị chặn tải trực tiếp)."])
                }
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tempURL, to: dest)
                return dest
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    // MARK: - Faithful Video Title & Episode Range Translator (Auto-fills Studio Title & Episode!)
    nonisolated static func containsChineseChars(_ text: String) -> Bool {
        return text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
    }

    nonisolated static func freeTranslateZhToVi(_ text: String) async -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

        // Fallback 1: Google Translate gtx (proper URLComponents encoding!)
        if var comps = URLComponents(string: "https://translate.googleapis.com/translate_a/single") {
            comps.queryItems = [
                URLQueryItem(name: "client", value: "gtx"),
                URLQueryItem(name: "sl", value: "auto"),
                URLQueryItem(name: "tl", value: "vi"),
                URLQueryItem(name: "dt", value: "t"),
                URLQueryItem(name: "q", value: trimmed)
            ]
            if let url = comps.url {
                var req = URLRequest(url: url, timeoutInterval: 12)
                req.setValue(ua, forHTTPHeaderField: "User-Agent")
                if let (data, _) = try? await URLSession.shared.data(for: req),
                   let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
                   let first = arr.first as? [Any] {
                    let vi = first.compactMap { ($0 as? [Any])?.first as? String }.joined()
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !vi.isEmpty && !containsChineseChars(vi) {
                        return vi
                    }
                }
            }
        }

        // Fallback 2: Google Translate clients5 endpoint
        if var comps = URLComponents(string: "https://clients5.google.com/translate_a/t") {
            comps.queryItems = [
                URLQueryItem(name: "client", value: "dict-chrome-ex"),
                URLQueryItem(name: "sl", value: "zh-CN"),
                URLQueryItem(name: "tl", value: "vi"),
                URLQueryItem(name: "q", value: trimmed)
            ]
            if let url = comps.url {
                var req = URLRequest(url: url, timeoutInterval: 12)
                req.setValue(ua, forHTTPHeaderField: "User-Agent")
                if let (data, _) = try? await URLSession.shared.data(for: req),
                   let obj = try? JSONSerialization.jsonObject(with: data) {
                    if let arr = obj as? [String], let first = arr.first, !first.isEmpty, !containsChineseChars(first) {
                        return first.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else if let nested = obj as? [[Any]], let first = nested.first?.first as? String, !first.isEmpty, !containsChineseChars(first) {
                        return first.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
        }

        // Fallback 3: MyMemory Free Translation API
        if var comps = URLComponents(string: "https://api.mymemory.translated.net/get") {
            comps.queryItems = [
                URLQueryItem(name: "q", value: String(trimmed.prefix(300))),
                URLQueryItem(name: "langpair", value: "zh-CN|vi")
            ]
            if let url = comps.url {
                var req = URLRequest(url: url, timeoutInterval: 12)
                req.setValue(ua, forHTTPHeaderField: "User-Agent")
                if let (data, _) = try? await URLSession.shared.data(for: req),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let respData = json["responseData"] as? [String: Any],
                   let vi = respData["translatedText"] as? String {
                    let cleanVi = vi.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanVi.isEmpty && !containsChineseChars(cleanVi) {
                        return cleanVi
                    }
                }
            }
        }
        return ""
    }

    nonisolated static func translateVideoTitleForStudio(rawTitle: String, geminiAPIKey: String) async -> (title: String, episode: String) {
        let cleaned = rawTitle
            .replacingOccurrences(of: "_哔哩哔哩_bilibili", with: "")
            .replacingOccurrences(of: "-哔哩哔哩", with: "")
            .replacingOccurrences(of: " - 抖音", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return ("", "") }

        // 1. Extract Episode range via regex (e.g. "1-22集", "第1-22集", "1~22集", "全22集", "EP1-22", "第5集")
        var detectedEp = ""
        let rangePatterns = [
            #"(?:第|EP|ep|Tập|tập)?\s*(\d{1,4})\s*[-~—–到至]\s*(\d{1,4})\s*(?:集|话|期|合集)?"#,
            #"全\s*(\d{1,4})\s*(?:集|话|期)"#,
            #"(?:第|EP|ep)\s*(\d{1,4})\s*(?:集|话|期)?"#
        ]
        for (pIdx, pat) in rangePatterns.enumerated() {
            if let rx = try? NSRegularExpression(pattern: pat),
               let m = rx.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) {
                if pIdx == 0 && m.numberOfRanges >= 3,
                   let r1 = Range(m.range(at: 1), in: cleaned),
                   let r2 = Range(m.range(at: 2), in: cleaned) {
                    detectedEp = "\(cleaned[r1])-\(cleaned[r2])"
                    break
                } else if pIdx == 1 && m.numberOfRanges >= 2,
                          let r1 = Range(m.range(at: 1), in: cleaned) {
                    detectedEp = "1-\(cleaned[r1])"
                    break
                } else if pIdx == 2 && m.numberOfRanges >= 2,
                          let r1 = Range(m.range(at: 1), in: cleaned) {
                    detectedEp = String(cleaned[r1])
                    break
                }
            }
        }
        if detectedEp.isEmpty && (cleaned.contains("完结") || cleaned.contains("全集") || cleaned.contains("合集") || cleaned.contains("一口气")) {
            detectedEp = "Full"
        }

        // 2. If Gemini API Key is available, translate faithfully & naturally into Vietnamese
        let trimmedKey = geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            let prompt = """
            Dịch sát nghĩa, tự nhiên và chuẩn văn phong tiêu đề phim/truyện hoạt hình tiếng Việt cuốn hút trên YouTube/TikTok cho tiêu đề video Trung Quốc sau.
            Ví dụ mẫu:
            - Đầu vào: "效神之徒1-22集 原创合集作品"
            - Đầu ra JSON: {"episode": "1-22", "title": "Kẻ Bắt Chước Thần: Tuyển Tập Tác Phẩm Gốc"}
            - Đầu vào: "【甜文完结】十个馒头换来鸡排饭，一场意外改变人生"
            - Đầu ra JSON: {"episode": "Full", "title": "Mười Chiếc Bánh Bao Đổi Lấy Cơm Gà Rán, Một Sự Cố Thay Đổi Cả Cuộc Đời"}

            Quy tắc:
            - "episode": chỉ ghi số tập, khoảng tập (VD: "1-22", "5") hoặc "Full" nếu là bản hoàn kết/hợp tập. Nếu không có để "".
            - "title": dịch 100% sang tiếng Việt (TUYỆT ĐỐI KHÔNG còn chữ Trung Quốc hay ngoặc 【】), bỏ chữ "Tập 1-22" vì app đã có ô số tập riêng. Tên nhân vật/truyện phiên âm Hán-Việt chuẩn.
            - Trả về DUY NHẤT JSON: {"episode": "...", "title": "..."}

            Tiêu đề gốc: "\(cleaned)"
            """
            let body: [String: Any] = [
                "contents": [["parts": [["text": prompt]]]],
                "generationConfig": [
                    "responseMimeType": "application/json",
                    "temperature": 0.2
                ]
            ]
            for model in GeminiEndpointRouter.preferredTextModels {
                guard let url = GeminiEndpointRouter.generateContentURLs(model: model, apiKey: trimmedKey).first else { continue }
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 15
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try? JSONSerialization.data(withJSONObject: body)
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let cands = json["candidates"] as? [[String: Any]],
                   let content = cands.first?["content"] as? [String: Any],
                   let parts = content["parts"] as? [[String: Any]],
                   let text = parts.first?["text"] as? String {
                    let cleanJSON = text
                        .replacingOccurrences(of: "```json", with: "")
                        .replacingOccurrences(of: "```", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let d = cleanJSON.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        let t = (obj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let ep = (obj["episode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if !t.isEmpty && !containsChineseChars(t) {
                            return (t, ep.isEmpty ? detectedEp : ep)
                        }
                    }
                }
            }
        }

        // 3. Free Triple-Fallback Translator: strip decorative Chinese tags & episode tags, translate zh-CN -> vi
        var stripped = cleaned
        stripped = stripped.replacingOccurrences(of: #"【[^】]*】"#, with: " ", options: .regularExpression)
        stripped = stripped.replacingOccurrences(of: #"\[[^\]]*\]"#, with: " ", options: .regularExpression)
        for pat in rangePatterns {
            stripped = stripped.replacingOccurrences(of: pat, with: " ", options: .regularExpression)
        }
        stripped = stripped.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let toTranslate = stripped.isEmpty ? cleaned : stripped

        let vi = await freeTranslateZhToVi(toTranslate)
        if !vi.isEmpty {
            return (vi, detectedEp)
        }
        return (cleaned, detectedEp)
    }

    private func loadDuration(_ url: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        return (try? await asset.load(.duration).seconds) ?? 0
    }

    // MARK: - Merge Multiple Selected Videos in Exact Chosen Order -> Send to Studio!
    private func sendSingleQueueItemToStudio(_ item: DouyinQueueItem) {
        showQueueSheet = false
        storage.pendingStudioTitle = item.title
        storage.pendingStudioEpisode = item.episode
        storage.pendingStudioVideoURL = item.url
        storage.selectedTab = 0
    }

    private func mergeQueueAndSendToStudio(items: [DouyinQueueItem]? = nil) {
        let targets = (items ?? queue).filter { !$0.url.path.isEmpty }
        guard !targets.isEmpty else { return }
        if targets.count == 1 {
            sendSingleQueueItemToStudio(targets[0])
            return
        }

        isMerging = true
        UIApplication.shared.isIdleTimerDisabled = true
        mergeProgressText = "Đang ghép \(targets.count) video theo đúng thứ tự..."
        let urlsToMerge = targets.map(\.url)
        let mergedTitle = targets.first?.title ?? ""
        let mergedEp = targets.first?.episode.isEmpty == false ? targets.first!.episode : "1-\(targets.count)"

        Task {
            do {
                let mergedURL = try await Self.mergeVideosSequentially(urls: urlsToMerge)
                await MainActor.run {
                    FileStorageManager.shared.saveDownloadedMeta(fileName: mergedURL.lastPathComponent, title: mergedTitle, episode: mergedEp)
                    self.isMerging = false
                    UIApplication.shared.isIdleTimerDisabled = false
                    self.mergeProgressText = ""
                    self.showQueueSheet = false
                    self.storage.pendingStudioTitle = mergedTitle
                    self.storage.pendingStudioEpisode = mergedEp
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
        struct ClipInfo {
            let asset: AVURLAsset
            let duration: CMTime
            let videoTrack: AVAssetTrack
            let audioTrack: AVAssetTrack?
            let naturalSize: CGSize
            let preferredTransform: CGAffineTransform
            let displaySize: CGSize
            let displayRect: CGRect
        }

        var clips: [ClipInfo] = []
        for url in urls {
            let asset = AVURLAsset(url: url)
            let dur = try await asset.load(.duration)
            guard dur.isNumeric && dur.seconds > 0.1 else { continue }
            guard let sv = try? await asset.loadTracks(withMediaType: .video).first else { continue }
            let sa = try? await asset.loadTracks(withMediaType: .audio).first
            let nat = (try? await sv.load(.naturalSize)) ?? CGSize(width: 1280, height: 720)
            let prefT = (try? await sv.load(.preferredTransform)) ?? .identity
            let dRect = CGRect(origin: .zero, size: nat).applying(prefT)
            let dSize = CGSize(width: max(1, abs(dRect.width)), height: max(1, abs(dRect.height)))
            clips.append(ClipInfo(
                asset: asset,
                duration: dur,
                videoTrack: sv,
                audioTrack: sa,
                naturalSize: nat,
                preferredTransform: prefT,
                displaySize: dSize,
                displayRect: dRect
            ))
        }

        guard !clips.isEmpty else {
            throw NSError(domain: "DouyinMerge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Không có video hợp lệ để ghép."])
        }

        let targetSize = CGSize(width: 1280, height: 720)
        let targetAspect = targetSize.width / targetSize.height

        // Only allow instant Passthrough if ALL clips already share the exact same 16:9 landscape dimensions & transform
        let refSize = clips[0].displaySize
        let refTransform = clips[0].preferredTransform
        let allSame16x9 = clips.allSatisfy { clip in
            let aspect = clip.displaySize.width / max(1, clip.displaySize.height)
            let is16x9 = clip.displaySize.width > clip.displaySize.height && abs(aspect - targetAspect) < 0.08
            let sameW = abs(clip.displaySize.width - refSize.width) < 2.0
            let sameH = abs(clip.displaySize.height - refSize.height) < 2.0
            let sameT = abs(clip.preferredTransform.a - refTransform.a) < 0.01 &&
                        abs(clip.preferredTransform.b - refTransform.b) < 0.01 &&
                        abs(clip.preferredTransform.c - refTransform.c) < 0.01 &&
                        abs(clip.preferredTransform.d - refTransform.d) < 0.01
            return is16x9 && sameW && sameH && sameT
        }

        let outURL = await MainActor.run {
            FileStorageManager.shared.douyinFolderURL
                .appendingPathComponent("Douyin_Ghep_\(urls.count)_Tap_\(Int(Date().timeIntervalSince1970)).mp4")
        }
        if FileManager.default.fileExists(atPath: outURL.path) {
            try? FileManager.default.removeItem(at: outURL)
        }

        // Fast Path: identical 16:9 landscape clips -> instant zero-reencode Passthrough
        if allSame16x9 {
            let fastComp = AVMutableComposition()
            if let vTrack = fastComp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
               let aTrack = fastComp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                var cursor = CMTime.zero
                for clip in clips {
                    let range = CMTimeRange(start: .zero, duration: clip.duration)
                    try? vTrack.insertTimeRange(range, of: clip.videoTrack, at: cursor)
                    if let sa = clip.audioTrack {
                        try? aTrack.insertTimeRange(range, of: sa, at: cursor)
                    }
                    cursor = CMTimeAdd(cursor, clip.duration)
                }
                vTrack.preferredTransform = refTransform
                if let exporter = AVAssetExportSession(asset: fastComp, presetName: AVAssetExportPresetPassthrough) {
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
                }
            }
        }

        // Normalized 16:9 Path: handles mixed portrait/landscape/resolutions cleanly with centered aspect-fit & black bars
        let normComp = AVMutableComposition()
        guard let aTrack = normComp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
              let laneA = normComp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let laneB = normComp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "DouyinMerge", code: 2, userInfo: [NSLocalizedDescriptionKey: "Không tạo được track chuẩn hoá 16:9."])
        }

        var cursor = CMTime.zero
        var instructions: [AVMutableVideoCompositionInstruction] = []
        let blackBG = CGColor(red: 0, green: 0, blue: 0, alpha: 1)

        for (idx, clip) in clips.enumerated() {
            let vLane = (idx % 2 == 0) ? laneA : laneB
            let range = CMTimeRange(start: .zero, duration: clip.duration)
            let segRange = CMTimeRange(start: cursor, duration: clip.duration)
            let segEnd = CMTimeAdd(cursor, clip.duration)

            try vLane.insertTimeRange(range, of: clip.videoTrack, at: cursor)
            if let sa = clip.audioTrack {
                try? aTrack.insertTimeRange(range, of: sa, at: cursor)
            }

            let dispW = max(1, clip.displaySize.width)
            let dispH = max(1, clip.displaySize.height)
            let fitScale = min(targetSize.width / dispW, targetSize.height / dispH)
            let offsetX = (targetSize.width - dispW * fitScale) / 2.0
            let offsetY = (targetSize.height - dispH * fitScale) / 2.0

            let normTransform = clip.preferredTransform
                .concatenating(CGAffineTransform(translationX: -clip.displayRect.minX, y: -clip.displayRect.minY))
                .concatenating(CGAffineTransform(scaleX: fitScale, y: fitScale))
                .concatenating(CGAffineTransform(translationX: offsetX, y: offsetY))

            let instr = AVMutableVideoCompositionInstruction()
            instr.timeRange = segRange
            instr.backgroundColor = blackBG

            let layerInstr = AVMutableVideoCompositionLayerInstruction(assetTrack: vLane)
            layerInstr.setTransform(normTransform, at: cursor)
            layerInstr.setOpacity(1.0, at: cursor)
            layerInstr.setOpacity(0.0, at: segEnd)
            instr.layerInstructions = [layerInstr]
            instructions.append(instr)

            cursor = segEnd
        }

        let videoComp = AVMutableVideoComposition()
        videoComp.renderSize = targetSize
        videoComp.frameDuration = CMTime(value: 1, timescale: 30)
        videoComp.instructions = instructions

        let presets = [AVAssetExportPreset1280x720, AVAssetExportPresetHighestQuality]
        var lastError: Error? = nil

        for preset in presets {
            if FileManager.default.fileExists(atPath: outURL.path) {
                try? FileManager.default.removeItem(at: outURL)
            }
            guard let exporter = AVAssetExportSession(asset: normComp, presetName: preset) else { continue }
            exporter.outputURL = outURL
            exporter.outputFileType = .mp4
            exporter.videoComposition = videoComp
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

        throw lastError ?? NSError(domain: "DouyinMerge", code: 3, userInfo: [NSLocalizedDescriptionKey: "Xuất video ghép 16:9 thất bại."])
    }
}
