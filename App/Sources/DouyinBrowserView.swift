import SwiftUI
import WebKit
import AVFoundation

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

final class DouyinWebController: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    @Published var currentPageURL: String = "https://www.douyin.com/search/%E6%B2%99%E9%9B%95%E5%8A%A8%E7%94%BB?type=video"
    @Published var detectedVideoURL: String = ""
    @Published var detectedTitle: String = ""
    @Published var canGoBack: Bool = false
    @Published var isLoading: Bool = false

    weak var webView: WKWebView?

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
                if (url.indexOf('douyinvod') !== -1 || url.indexOf('zjcdn') !== -1 || url.indexOf('amemv') !== -1 || url.indexOf('.mp4') !== -1 || url.indexOf('video_id=') !== -1) {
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
        let script = WKUserScript(source: snifferJS, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
        config.userContentController.addUserScript(script)
        config.userContentController.add(controller, name: "videoSniffer")

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = controller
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
    @StateObject private var web = DouyinWebController()

    @State private var searchText: String = ""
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
        DouyinTopicChip(label: "Hài Chibi (Hàn Beta)", zhQuery: "沙雕动画"),
        DouyinTopicChip(label: "Quy Tắc Quái Đàm", zhQuery: "规则怪谈动画"),
        DouyinTopicChip(label: "Sơn Hải Kinh", zhQuery: "山海经动画"),
        DouyinTopicChip(label: "Mạt Thế Sinh Tồn", zhQuery: "末世生存动画"),
        DouyinTopicChip(label: "Tu Tiên / Huyền Huyễn", zhQuery: "玄幻动漫解说"),
        DouyinTopicChip(label: "Hoạt Hình 3D", zhQuery: "国漫3D解说")
    ]

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                // Top Search Bar (Type Vietnamese or Chinese -> Auto opens Douyin video search!)
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        if web.canGoBack {
                            Button {
                                web.goBack()
                            } label: {
                                Image(systemName: "chevron.left")
                                    .font(.headline)
                                    .foregroundColor(.cyan)
                                    .padding(8)
                                    .background(Color(UIColor.tertiarySystemBackground))
                                    .clipShape(Circle())
                            }
                        }

                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .foregroundColor(.secondary)
                            TextField("Tìm phim hoạt hình (VD: sinh tồn ký túc xá...)", text: $searchText)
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
                                    .foregroundColor(.black)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(Color.cyan)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        }
                    }

                    // Preset Chinese Anime / Storytelling Topic Chips
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(topics) { chip in
                                Button {
                                    openDouyinSearch(zhQuery: chip.zhQuery)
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

                // Embedded Douyin Web Browser
                ZStack(alignment: .top) {
                    DouyinWebViewRepresentable(controller: web)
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

                    HStack(spacing: 8) {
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
                            .background(web.detectedVideoURL.isEmpty ? Color.gray.opacity(0.35) : Color.green)
                            .foregroundColor(web.detectedVideoURL.isEmpty ? .white : .black)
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
                Text("Dán link chia sẻ Douyin (VD: https://v.douyin.com/...)")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                TextField("Dán link Douyin vào đây...", text: $pastedDouyinLink)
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
            .navigationTitle("Tải bằng Link Douyin")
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
        if q.contains("douyin.com") || q.contains("iesdouyin.com") {
            downloadViaDouyinURL(q)
            return
        }

        // Check if query already contains Chinese characters
        let hasCJK = q.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        if hasCJK {
            openDouyinSearch(zhQuery: q)
            return
        }

        isTranslatingSearch = true
        Task {
            let zh = await translateVietnameseToChinese(q)
            await MainActor.run {
                self.isTranslatingSearch = false
                self.openDouyinSearch(zhQuery: zh)
            }
        }
    }

    private func openDouyinSearch(zhQuery: String) {
        let encoded = zhQuery.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? zhQuery
        web.loadURL("https://www.douyin.com/search/\(encoded)?type=video")
    }

    private func translateVietnameseToChinese(_ text: String) async -> String {
        guard let encoded = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=zh-CN&dt=t&q=\(encoded)") else {
            return text
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            if let arr = try JSONSerialization.jsonObject(with: data) as? [Any],
               let first = arr.first as? [Any] {
                let zh = first.compactMap { ($0 as? [Any])?.first as? String }.joined()
                if !zh.isEmpty { return zh + " 动画" }
            }
        } catch {}
        return text
    }

    // MARK: - Download Current Sniffed Video Stream OR Page Link
    private func downloadCurrentDetectedVideo() {
        let streamURL = web.detectedVideoURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageURL = web.currentPageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if streamURL.isEmpty {
            if pageURL.contains("/video/") || pageURL.contains("v.douyin.com") {
                downloadViaDouyinURL(pageURL)
            } else {
                downloadMessage = "Hãy bấm phát 1 video trên Douyin rồi bấm Tải & Chọn (hoặc bấm nút link tím để dán link)."
            }
            return
        }

        isDownloading = true
        downloadMessage = "Đang tải video Douyin #\(queue.count + 1)..."

        Task {
            do {
                let savedURL = try await downloadMP4File(from: streamURL, referer: "https://www.douyin.com/")
                let dur = await loadDuration(savedURL)
                let title = web.detectedTitle.isEmpty ? "Douyin_Clip_\(queue.count + 1)" : String(web.detectedTitle.prefix(36))
                await MainActor.run {
                    self.queue.append(DouyinQueueItem(url: savedURL, title: title, durationSeconds: dur))
                    self.isDownloading = false
                    self.downloadMessage = "✅ Đã thêm #\(self.queue.count) vào danh sách ghép!"
                    FileStorageManager.shared.refresh()
                }
            } catch {
                // Fallback to share-link resolver if direct CDN stream was signed/blocked
                if pageURL.contains("douyin.com") {
                    await MainActor.run {
                        self.isDownloading = false
                        self.downloadViaDouyinURL(pageURL)
                    }
                } else {
                    await MainActor.run {
                        self.isDownloading = false
                        self.downloadMessage = "Không tải trực tiếp được, thử bấm nút link tím dán link chia sẻ Douyin!"
                    }
                }
            }
        }
    }

    private func downloadViaDouyinURL(_ rawText: String) {
        // Extract first https:// URL from Douyin share text
        let extracted: String
        if let range = rawText.range(of: #"https?://[^\s]+"#, options: .regularExpression) {
            extracted = String(rawText[range])
        } else {
            extracted = rawText
        }

        isDownloading = true
        downloadMessage = "Đang tách link MP4 không logo từ Douyin..."

        Task {
            do {
                guard let encoded = extracted.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                      let apiURL = URL(string: "https://www.tikwm.com/api/?url=\(encoded)") else {
                    throw NSError(domain: "Douyin", code: 1, userInfo: [NSLocalizedDescriptionKey: "Link không hợp lệ."])
                }
                let (data, _) = try await URLSession.shared.data(from: apiURL)
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let d = json["data"] as? [String: Any],
                      let playURL = (d["hdplay"] as? String) ?? (d["play"] as? String),
                      !playURL.isEmpty else {
                    throw NSError(domain: "Douyin", code: 2, userInfo: [NSLocalizedDescriptionKey: "Không tách được video từ link này."])
                }
                let title = (d["title"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(36)) } ?? "Douyin_Clip_\(queue.count + 1)"
                let savedURL = try await downloadMP4File(from: playURL, referer: "https://www.douyin.com/")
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
                    self.downloadMessage = "Lỗi tải link Douyin: \(error.localizedDescription)"
                }
            }
        }
    }

    private func downloadMP4File(from urlString: String, referer: String) async throws -> URL {
        guard let url = URL(string: urlString) else {
            throw NSError(domain: "Douyin", code: 10, userInfo: [NSLocalizedDescriptionKey: "URL video không hợp lệ."])
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 120
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")

        let (tempURL, resp) = try await URLSession.shared.download(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
        guard (200...299).contains(code) else {
            throw NSError(domain: "Douyin", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"])
        }
        let dest = FileStorageManager.shared.douyinFolderURL
            .appendingPathComponent("Douyin_\(Int(Date().timeIntervalSince1970))_\(Int.random(in: 100...999)).mp4")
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
        mergeProgressText = "Đang ghép \(queue.count) video theo đúng thứ tự..."
        let urlsToMerge = queue.map(\.url)

        Task {
            do {
                let mergedURL = try await Self.mergeVideosSequentially(urls: urlsToMerge)
                await MainActor.run {
                    self.isMerging = false
                    self.mergeProgressText = ""
                    self.showQueueSheet = false
                    self.storage.pendingStudioVideoURL = mergedURL
                    self.storage.selectedTab = 0
                    FileStorageManager.shared.refresh()
                }
            } catch {
                await MainActor.run {
                    self.isMerging = false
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

        // Use 1280x720 hardware re-encode so clips with slightly different codecs/bitrates merge 100% smoothly!
        guard let exporter = AVAssetExportSession(asset: comp, presetName: AVAssetExportPreset1280x720) else {
            throw NSError(domain: "DouyinMerge", code: 2, userInfo: [NSLocalizedDescriptionKey: "Không khởi tạo được bộ ghép video."])
        }
        exporter.outputURL = outURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously { cont.resume() }
        }
        guard exporter.status == .completed else {
            throw exporter.error ?? NSError(domain: "DouyinMerge", code: 3, userInfo: [NSLocalizedDescriptionKey: "Xuất video ghép thất bại."])
        }
        return outURL
    }
}
