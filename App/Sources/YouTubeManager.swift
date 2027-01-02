import Foundation
import UIKit
import CoreImage
import AVFoundation
import AuthenticationServices
import CryptoKit

struct YouTubeMetadata {
    let title: String
    let description: String
    let tags: [String]
}

struct YouTubeChannelAccount: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var channelTitle: String
    var channelHandle: String
    var accessToken: String
    var refreshToken: String
    var expiresAt: Double
    var isEnabled: Bool
}

@MainActor
final class YouTubeManager: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = YouTubeManager()

    @Published var accounts: [YouTubeChannelAccount] = []
    @Published var isSignedIn: Bool = false
    @Published var channelTitle: String = ""
    @Published var statusText: String = ""
    @Published var isBusy: Bool = false

    private let defaults = UserDefaults.standard
    private let kAccounts = "yt_accounts_v2"
    private let kAccessToken = "yt_access_token_v1"
    private let kRefreshToken = "yt_refresh_token_v1"
    private let kExpiresAt = "yt_expires_at_v1"
    private let kChannelTitle = "yt_channel_title_v1"
    private var authSession: ASWebAuthenticationSession?

    var enabledAccounts: [YouTubeChannelAccount] {
        accounts.filter(\.isEnabled)
    }

    private override init() {
        super.init()
        loadAccounts()
    }

    private func loadAccounts() {
        if let data = defaults.data(forKey: kAccounts),
           let decoded = try? JSONDecoder().decode([YouTubeChannelAccount].self, from: data),
           !decoded.isEmpty {
            self.accounts = decoded
        } else {
            // Tự động di chuyển tài khoản YouTube cũ (v1) sang danh sách nhiều kênh (v2)
            let rt = defaults.string(forKey: kRefreshToken) ?? ""
            let at = defaults.string(forKey: kAccessToken) ?? ""
            if !rt.isEmpty || !at.isEmpty {
                let legacyTitle = defaults.string(forKey: kChannelTitle) ?? ""
                let migrated = YouTubeChannelAccount(
                    id: "legacy_primary",
                    channelTitle: legacyTitle.isEmpty ? "Kênh YouTube chính" : legacyTitle,
                    channelHandle: "",
                    accessToken: at,
                    refreshToken: rt,
                    expiresAt: defaults.double(forKey: kExpiresAt),
                    isEnabled: true
                )
                self.accounts = [migrated]
                saveAccounts()
            }
        }
        syncLegacyState()
    }

    private func saveAccounts() {
        if let data = try? JSONEncoder().encode(accounts) {
            defaults.set(data, forKey: kAccounts)
        }
        syncLegacyState()
    }

    private func syncLegacyState() {
        isSignedIn = !accounts.isEmpty
        let enabled = accounts.filter(\.isEnabled)
        if !enabled.isEmpty {
            channelTitle = enabled.map(\.channelTitle).joined(separator: ", ")
        } else {
            channelTitle = accounts.first?.channelTitle ?? ""
        }
    }

    func setAccountEnabled(id: String, enabled: Bool) {
        guard let idx = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[idx].isEnabled = enabled
        saveAccounts()
    }

    func removeAccount(id: String) {
        let removedName = accounts.first(where: { $0.id == id })?.channelTitle ?? "kênh"
        accounts.removeAll { $0.id == id }
        if accounts.isEmpty {
            defaults.removeObject(forKey: kAccessToken)
            defaults.removeObject(forKey: kRefreshToken)
            defaults.removeObject(forKey: kExpiresAt)
            defaults.removeObject(forKey: kChannelTitle)
        }
        saveAccounts()
        statusText = "Đã ngắt kết nối kênh: \(removedName)."
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let key = scenes.flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) {
            return key
        }
        return scenes.first?.windows.first ?? ASPresentationAnchor()
    }

    static func reversedClientScheme(from clientID: String) -> String? {
        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(".apps.googleusercontent.com") else { return nil }
        let prefix = trimmed.replacingOccurrences(of: ".apps.googleusercontent.com", with: "")
        guard !prefix.isEmpty else { return nil }
        return "com.googleusercontent.apps.\(prefix)"
    }

    func signOut() {
        accounts.removeAll()
        defaults.removeObject(forKey: kAccounts)
        defaults.removeObject(forKey: kAccessToken)
        defaults.removeObject(forKey: kRefreshToken)
        defaults.removeObject(forKey: kExpiresAt)
        defaults.removeObject(forKey: kChannelTitle)
        syncLegacyState()
        statusText = "Đã ngắt kết nối toàn bộ kênh YouTube."
    }

    func signIn(clientID: String) {
        let cleanID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scheme = Self.reversedClientScheme(from: cleanID) else {
            statusText = "Client ID chưa đúng định dạng (...apps.googleusercontent.com)."
            return
        }

        let verifier = Self.randomPKCEVerifier()
        let challenge = Self.sha256Base64URL(verifier)
        let redirectURI = "\(scheme):/oauth2redirect/google"

        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: cleanID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "https://www.googleapis.com/auth/youtube.upload https://www.googleapis.com/auth/youtube.force-ssl"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "select_account consent")
        ]
        guard let authURL = comps.url else { return }

        isBusy = true
        statusText = accounts.isEmpty
            ? "Đang mở trang đăng nhập Google..."
            : "Đang mở chọn tài khoản Google để thêm kênh mới..."

        let session = ASWebAuthenticationSession(url: authURL, callbackURLScheme: scheme) { [weak self] callbackURL, error in
            Task { @MainActor in
                guard let self else { return }
                self.authSession = nil
                if let error {
                    self.isBusy = false
                    self.statusText = "Đã hủy hoặc lỗi đăng nhập: \(error.localizedDescription)"
                    return
                }
                guard let callbackURL,
                      let urlComps = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
                      let code = urlComps.queryItems?.first(where: { $0.name == "code" })?.value else {
                    self.isBusy = false
                    self.statusText = "Không nhận được mã xác thực từ Google."
                    return
                }
                await self.exchangeCodeForToken(code: code, clientID: cleanID, redirectURI: redirectURI, verifier: verifier)
            }
        }
        session.presentationContextProvider = self
        // Khi đã có >= 1 tài khoản, bật phiên ẩn danh tạm để Google luôn cho phép chọn/đăng nhập Gmail khác dễ dàng
        session.prefersEphemeralWebBrowserSession = !accounts.isEmpty
        self.authSession = session
        session.start()
    }

    private func exchangeCodeForToken(code: String, clientID: String, redirectURI: String, verifier: String) async {
        guard let url = URL(string: "https://oauth2.googleapis.com/token") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let params = [
            "client_id": clientID,
            "code": code,
            "code_verifier": verifier,
            "grant_type": "authorization_code",
            "redirect_uri": redirectURI
        ]
        req.httpBody = Self.formEncode(params).data(using: .utf8)

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let codeStatus = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard codeStatus == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let access = json["access_token"] as? String else {
                let errTxt = String(data: data, encoding: .utf8) ?? ""
                isBusy = false
                statusText = "Lỗi lấy token Google (\(codeStatus)): \(errTxt.prefix(120))"
                return
            }
            let expiresIn = (json["expires_in"] as? Double) ?? 3500
            let expiresAt = Date().timeIntervalSince1970 + expiresIn - 60
            let refresh = (json["refresh_token"] as? String) ?? ""

            let info = await fetchChannelInfo(accessToken: access)
            let chId = info.id.isEmpty ? UUID().uuidString : info.id
            let chTitle = info.title.isEmpty ? "Kênh YouTube #\(accounts.count + 1)" : info.title
            let chHandle = info.handle

            if let existingIdx = accounts.firstIndex(where: { $0.id == chId || ($0.id == "legacy_primary" && $0.channelTitle == chTitle) }) {
                var updated = accounts[existingIdx]
                updated.channelTitle = chTitle
                if !chHandle.isEmpty { updated.channelHandle = chHandle }
                updated.accessToken = access
                if !refresh.isEmpty { updated.refreshToken = refresh }
                updated.expiresAt = expiresAt
                accounts[existingIdx] = updated
                saveAccounts()
                isBusy = false
                statusText = "✅ Đã làm mới kết nối kênh: \(chTitle)"
            } else {
                let newAcc = YouTubeChannelAccount(
                    id: chId,
                    channelTitle: chTitle,
                    channelHandle: chHandle,
                    accessToken: access,
                    refreshToken: refresh,
                    expiresAt: expiresAt,
                    isEnabled: true
                )
                accounts.append(newAcc)
                saveAccounts()
                isBusy = false
                statusText = "✅ Đã thêm kênh: \(chTitle) (Tổng \(accounts.count) kênh)"
            }
        } catch {
            isBusy = false
            statusText = "Lỗi mạng khi kết nối Google: \(error.localizedDescription)"
        }
    }

    private func fetchChannelInfo(accessToken: String) async -> (id: String, title: String, handle: String) {
        guard let url = URL(string: "https://www.googleapis.com/youtube/v3/channels?part=snippet&mine=true") else {
            return ("", "", "")
        }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let items = json["items"] as? [[String: Any]],
           let first = items.first {
            let cid = first["id"] as? String ?? ""
            let snippet = first["snippet"] as? [String: Any]
            let title = snippet?["title"] as? String ?? ""
            let handle = snippet?["customUrl"] as? String ?? ""
            return (cid, title, handle)
        }
        return ("", "", "")
    }

    func validAccessToken(for accountID: String? = nil, clientID: String) async throws -> String {
        let targetIdx: Int?
        if let accountID {
            targetIdx = accounts.firstIndex(where: { $0.id == accountID })
        } else {
            targetIdx = accounts.firstIndex(where: { $0.isEnabled }) ?? accounts.indices.first
        }
        guard let idx = targetIdx else {
            throw NSError(domain: "YouTube", code: 401, userInfo: [NSLocalizedDescriptionKey: "Chưa đăng nhập kênh YouTube nào trong Cài đặt."])
        }

        let acc = accounts[idx]
        let now = Date().timeIntervalSince1970
        if !acc.accessToken.isEmpty && now < acc.expiresAt {
            return acc.accessToken
        }
        guard !acc.refreshToken.isEmpty else {
            throw NSError(domain: "YouTube", code: 401, userInfo: [NSLocalizedDescriptionKey: "Phiên kênh \(acc.channelTitle) hết hạn. Hãy đăng nhập lại."])
        }
        let cleanID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "https://oauth2.googleapis.com/token") else {
            throw NSError(domain: "YouTube", code: 400, userInfo: [NSLocalizedDescriptionKey: "URL token lỗi."])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.formEncode([
            "client_id": cleanID,
            "refresh_token": acc.refreshToken,
            "grant_type": "refresh_token"
        ]).data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newAccess = json["access_token"] as? String else {
            throw NSError(domain: "YouTube", code: 401, userInfo: [NSLocalizedDescriptionKey: "Phiên kênh \(acc.channelTitle) hết hạn. Hãy đăng nhập lại trong Cài đặt."])
        }
        let expiresIn = (json["expires_in"] as? Double) ?? 3500
        if let curIdx = accounts.firstIndex(where: { $0.id == acc.id }) {
            accounts[curIdx].accessToken = newAccess
            accounts[curIdx].expiresAt = Date().timeIntervalSince1970 + expiresIn - 60
            saveAccounts()
        }
        return newAccess
    }

    // MARK: - Auto Title, Description & Tags Generator (Phân tích Video + Kịch bản toàn tập chuẩn Đề Xuất YouTube)
    private nonisolated static func formatChapterTimestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    /// Trích xuất 3 khung hình đại diện (15%, 50%, 82%) dạng JPEG nhẹ (~25KB/ảnh) để Gemini nhìn trực tiếp thể loại & nhân vật video
    private nonisolated static func sampleVideoKeyframesBase64(videoURL: URL, durationHint: Double) -> [String] {
        let asset = AVURLAsset(url: videoURL)
        let durSec = durationHint > 1.0 ? durationHint : CMTimeGetSeconds(asset.duration)
        guard durSec.isFinite && durSec > 3.0 else { return [] }

        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 512, height: 512)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 2.0, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 2.0, preferredTimescale: 600)

        let fractions: [Double] = [0.15, 0.50, 0.82]
        var result: [String] = []
        for frac in fractions {
            let t = CMTime(seconds: max(1.0, min(durSec - 1.0, durSec * frac)), preferredTimescale: 600)
            if let cg = try? gen.copyCGImage(at: t, actualTime: nil) {
                let ui = UIImage(cgImage: cg)
                if let jpeg = ui.jpegData(compressionQuality: 0.62) {
                    result.append(jpeg.base64EncodedString())
                }
            }
        }
        return result
    }

    /// Lấy mẫu kịch bản trải đều từ đầu → giữa → cao trào → cuối kèm mốc thời gian để AI hiểu trọn nội dung & chia Chương YouTube
    private nonisolated static func buildTimelineScriptSample(segments: [SubtitleSegment], maxChars: Int = 3800) -> String {
        guard !segments.isEmpty else { return "" }
        let total = segments.count
        var pickedIndices: [Int] = []
        if total <= 60 {
            pickedIndices = Array(0..<total)
        } else {
            // 5 vùng thời gian trải đều toàn bộ video: 0%, 22%, 45%, 68%, 88%
            let anchors = [0.0, 0.22, 0.45, 0.68, 0.88]
            let perAnchor = 12
            var seen = Set<Int>()
            for a in anchors {
                let startIdx = min(total - 1, max(0, Int(Double(total) * a)))
                let endIdx = min(total, startIdx + perAnchor)
                for idx in startIdx..<endIdx where !seen.contains(idx) {
                    seen.insert(idx)
                    pickedIndices.append(idx)
                }
            }
            pickedIndices.sort()
        }

        var lines: [String] = []
        var usedChars = 0
        for idx in pickedIndices {
            let seg = segments[idx]
            let clean = seg.vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            let line = "[\(formatChapterTimestamp(seg.start))] \(clean)"
            if usedChars + line.count + 1 > maxChars { break }
            lines.append(line)
            usedChars += line.count + 1
        }
        return lines.joined(separator: "\n")
    }

    nonisolated static func generateMetadata(
        segments: [SubtitleSegment],
        watermarkText: String,
        episodeInput: String,
        seriesTitleInput: String,
        fallbackBaseName: String,
        geminiAPIKey: String,
        videoURL: URL? = nil,
        videoDuration: Double = 0
    ) async -> YouTubeMetadata {
        let brand = watermarkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Cua vietsub"
            : watermarkText.trimmingCharacters(in: .whitespacesAndNewlines)

        // Extract episode number from user input or filename (e.g. "1-21", "402-588", "152")
        let epClean = Self.resolveEpisodeString(episodeInput: episodeInput, fallbackName: fallbackBaseName)
        let manualTitle = seriesTitleInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveDuration: Double = {
            if videoDuration > 1.0 { return videoDuration }
            return segments.last?.end ?? 0
        }()
        let timelineScript = Self.buildTimelineScriptSample(segments: segments, maxChars: 3800)

        var coreTitle = manualTitle
        var hookLine = ""
        var descSummary = ""
        var chapters: [(time: String, title: String)] = []
        var ctaQuestion = ""
        var dynamicHashtags: [String] = []
        var tags = [
            "hoạt hình trung quốc", "hoạt hình 2d", "hoạt hình thuyết minh",
            "phim hoạt hình vietsub", "review truyện tranh", "hoạt hình hài hước",
            "truyện tranh thuyết minh", "vietsub", "lồng tiếng", "crabking vietsub"
        ]

        if !geminiAPIKey.isEmpty && (!timelineScript.isEmpty || videoURL != nil),
           let url = GeminiEndpointRouter.generateContentURLs(model: GeminiEndpointRouter.primaryTextModel, apiKey: geminiAPIKey).first {
            let titleRule = manualTitle.isEmpty
                ? "Tạo 1 tên truyện/tiêu đề chính thật cuốn hút (6 đến 10 từ, viết hoa chữ cái đầu, KHÔNG ghi chữ Tập hay tên kênh, ví dụ: 'Sinh Tồn Ký Túc Xá Cùng Hàn Beta')."
                : "Giữ nguyên tên truyện chính là: '\(manualTitle)'."
            let includeChaptersRule = effectiveDuration >= 180.0
                ? "Tạo 4 đến 5 mốc thời gian (chapters) dựa đúng trên các mốc [MM:SS] có thật trong kịch bản, bắt buộc mốc đầu tiên là '00:00' (mỗi tiêu đề chương ngắn gọn 4-8 từ, hấp dẫn)."
                : "Để mảng chapters rỗng []."

            let prompt = """
            Bạn là chuyên gia SEO & thuật toán đề xuất YouTube Việt Nam chuyên về phim hoạt hình, anime, manhua/truyện tranh thuyết minh.
            Hãy phân tích ĐỒNG THỜI các khung hình trích từ video (để nhận diện chính xác phong cách 2D/3D/anime/chibi, bối cảnh, nhân vật) VÀ kịch bản toàn tập có mốc thời gian bên dưới.

            Yêu cầu:
            - \(titleRule)
            - hook: 1 câu mở đầu cực cuốn (15-28 từ) xuất hiện ngay 2 dòng đầu mô tả YouTube, chứa tự nhiên tên truyện + thể loại thật của video + tình tiết tò mò nhất để giữ chân người xem.
            - summary: 3-4 câu tóm tắt mạch truyện hấp dẫn (KHÔNG spoil cái kết), mô tả đúng nhân vật, xung đột và thể loại thật (VD: xuyên không, học đường, hệ thống, tu tiên, đô thị, hài hước, dị năng...).
            - chapters: \(includeChaptersRule)
            - ctaQuestion: 1 câu hỏi ngắn kích thích người xem bình luận về tình tiết trong tập phim này (tăng tương tác đẩy đề xuất).
            - hashtags: Đúng 5 hashtag viết liền không dấu, bắt đầu bằng #, khớp 100% với thể loại thật của video (VD: ["#hoathinh2d", "#xuyenkhong", "#hoathinhtrungquoc", "#thuyetminh", "#vietsub"]). TUYỆT ĐỐI KHÔNG dùng hashtag spam/không liên quan (như #fyp, #xyzbca, #xhtiktok, #hoathinh3d nếu video là 2D).
            - tags: 12-15 từ khóa tìm kiếm tiếng Việt (không dấu #) sát nội dung video mà khán giả YouTube Việt Nam hay gõ tìm.

            Trả về DUY NHẤT JSON hợp lệ theo cấu trúc:
            {"seriesTitle":"...","hook":"...","summary":"...","chapters":[{"time":"00:00","title":"..."}],"ctaQuestion":"...","hashtags":["#..."],"tags":["..."]}

            Thời lượng video: \(Self.formatChapterTimestamp(effectiveDuration))
            Kịch bản trích đều toàn tập:
            \(timelineScript)
            """

            var reqParts: [[String: Any]] = [["text": prompt]]
            if let vURL = videoURL {
                let frameB64s = Self.sampleVideoKeyframesBase64(videoURL: vURL, durationHint: effectiveDuration)
                for b64 in frameB64s {
                    reqParts.append([
                        "inlineData": [
                            "mimeType": "image/jpeg",
                            "data": b64
                        ]
                    ])
                }
            }

            let body: [String: Any] = [
                "contents": [["parts": reqParts]],
                "generationConfig": [
                    "temperature": 0.55,
                    "responseMimeType": "application/json"
                ]
            ]
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 35
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)

            if let (data, _) = try? await URLSession.shared.data(for: req),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let candidates = json["candidates"] as? [[String: Any]],
               let content = candidates.first?["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]],
               let rawText = parts.first?["text"] as? String {
                let cleaned = rawText
                    .replacingOccurrences(of: "```json", with: "")
                    .replacingOccurrences(of: "```", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let jData = cleaned.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: jData) as? [String: Any] {
                    if coreTitle.isEmpty, let st = obj["seriesTitle"] as? String, !st.isEmpty {
                        coreTitle = st.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if let hk = obj["hook"] as? String, !hk.isEmpty {
                        hookLine = hk.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if let sm = obj["summary"] as? String, !sm.isEmpty {
                        descSummary = sm.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if let cq = obj["ctaQuestion"] as? String, !cq.isEmpty {
                        ctaQuestion = cq.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if let chArr = obj["chapters"] as? [[String: Any]] {
                        var parsedCh: [(time: String, title: String)] = []
                        for item in chArr {
                            let tm = (item["time"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            let tt = (item["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            if !tm.isEmpty && !tt.isEmpty {
                                parsedCh.append((time: tm, title: tt))
                            }
                        }
                        if parsedCh.count >= 3 && (parsedCh.first?.time == "00:00" || parsedCh.first?.time == "0:00") {
                            chapters = Array(parsedCh.prefix(6))
                        }
                    }
                    if let ht = obj["hashtags"] as? [String], !ht.isEmpty {
                        var validHT: [String] = []
                        var seenHT = Set<String>()
                        for rawH in ht {
                            let cleanH = rawH.trimmingCharacters(in: .whitespacesAndNewlines)
                                .replacingOccurrences(of: " ", with: "")
                            let withHash = cleanH.hasPrefix("#") ? cleanH : "#\(cleanH)"
                            let key = withHash.lowercased()
                            if withHash.count >= 3 && !seenHT.contains(key) {
                                seenHT.insert(key)
                                validHT.append(withHash)
                            }
                            if validHT.count >= 5 { break }
                        }
                        dynamicHashtags = validHT
                    }
                    if let t = obj["tags"] as? [String], !t.isEmpty {
                        tags = t
                    }
                }
            }
        }

        if coreTitle.isEmpty {
            coreTitle = Self.inferSmartSeriesTitle(segments: segments, fallbackBaseName: fallbackBaseName)
        }
        if descSummary.isEmpty {
            descSummary = segments.prefix(6).map(\.vietnameseText).joined(separator: " ")
        }

        // Viết hoa chữ cái đầu tiêu đề nếu người dùng gõ chữ thường
        if let firstChar = coreTitle.first, firstChar.isLowercase {
            coreTitle = firstChar.uppercased() + coreTitle.dropFirst()
        }

        // Chuẩn hóa danh sách tags: loại trùng, bổ sung từ khóa chuẩn SEO YouTube VN, giới hạn tổng <= 460 ký tự
        let baseSEOTags = [
            coreTitle,
            "hoạt hình trung quốc",
            "hoạt hình 2d",
            "hoạt hình thuyết minh",
            "phim hoạt hình vietsub",
            "truyện tranh thuyết minh",
            brand
        ]
        var mergedTags: [String] = []
        var seenLower = Set<String>()
        var totalTagChars = 0
        for rawTag in (tags + baseSEOTags) {
            let clean = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "#", with: "")
            let key = clean.lowercased()
            guard !clean.isEmpty, clean.count <= 40, !seenLower.contains(key) else { continue }
            if totalTagChars + clean.count + 2 > 460 { break }
            seenLower.insert(key)
            mergedTags.append(clean)
            totalTagChars += clean.count + 2
        }

        // Exact requested YouTube format: Tập <Số tập> | <Tên Truyện> | <Brand>
        let finalTitle = String("Tập \(epClean) | \(coreTitle) | \(brand)".prefix(98))
        let cleanSummary = descSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let hashtagLine = dynamicHashtags.isEmpty
            ? "#hoathinh2d #hoathinhtrungquoc #hoathinhthuyetminh #vietsub #phimhoathinh"
            : dynamicHashtags.joined(separator: " ")

        var sections: [String] = []
        if !hookLine.isEmpty {
            sections.append("🔥 \(hookLine)\n🎬 Tập \(epClean) | \(coreTitle) | \(brand)")
        } else {
            sections.append("🎬 Tập \(epClean) | \(coreTitle) | \(brand)")
        }

        if !cleanSummary.isEmpty {
            sections.append("📖 Nội dung tập \(epClean):\n\(cleanSummary)")
        }

        if !chapters.isEmpty {
            let chLines = chapters.map { "\($0.time) \($0.title)" }.joined(separator: "\n")
            sections.append("⏱️ Mốc thời gian nổi bật:\n\(chLines)")
        }

        if !ctaQuestion.isEmpty {
            sections.append("💬 \(ctaQuestion)\n👉 Mình là \(brand) đây! Nhớ bấm Đăng Ký kênh và bật chuông thông báo để không bỏ lỡ các tập mới nhất nhé.")
        } else {
            sections.append("👉 Mình là \(brand) đây, chúc mọi người xem phim hoạt hình thuyết minh vui vẻ! Nhớ bấm Đăng Ký kênh và bật chuông thông báo để xem các tập mới nhất nhé.")
        }

        sections.append(hashtagLine)
        sections.append("""
        © Copyright by \(brand) - Do not reup!
        © All Music, Pictures, Videos and Sounds That Appear In This Video Are Owned By Their Respective Owners.
        © Copyright Disclaimer Under Section 107 of the Copyright Act 1976, allowance is made for 'fair use' for purposes such as criticism, comment, news reporting, teaching, scholarship, and research.
        """)

        let desc = sections.joined(separator: "\n\n")
        return YouTubeMetadata(title: finalTitle, description: desc, tags: mergedTags)
    }

    nonisolated static func resolveEpisodeString(episodeInput: String, fallbackName: String) -> String {
        let trimmed = episodeInput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "Tập ", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "Tap ", with: "", options: .caseInsensitive)
        if !trimmed.isEmpty { return trimmed }

        if let range = fallbackName.range(of: #"\d+\s*[-–]\s*\d+"#, options: .regularExpression) {
            return String(fallbackName[range]).replacingOccurrences(of: " ", with: "")
        }
        if let range = fallbackName.range(of: #"(?i)(?:tập|tap|ep)\s*(\d+)"#, options: .regularExpression) {
            let found = String(fallbackName[range])
            let digits = found.filter(\.isNumber)
            if !digits.isEmpty { return digits }
        }
        return "1"
    }

    nonisolated private static func splitHeadlineTwoParts(_ rawTitle: String, brand: String) -> (top: String, bottom: String) {
        // Strip "Tập ... |" and "| Cua vietsub" to get the pure series headline
        var core = rawTitle
        let partsByPipe = rawTitle.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if partsByPipe.count >= 2 {
            core = partsByPipe[1]
        } else {
            core = core.replacingOccurrences(of: brand, with: "", options: .caseInsensitive)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Split on dash " - " or " cùng " or midpoint for strong top + bottom graphic layout
        for sep in [" - ", " – ", " : "] {
            if let r = core.range(of: sep) {
                let p1 = String(core[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                let p2 = String(core[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !p1.isEmpty && !p2.isEmpty { return (p1.uppercased(), p2.uppercased()) }
            }
        }
        if let r = core.range(of: " cùng ", options: .caseInsensitive) {
            let p1 = String(core[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
            let p2 = String(core[r.lowerBound...]).trimmingCharacters(in: .whitespaces)
            if !p1.isEmpty && !p2.isEmpty { return (p1.uppercased(), p2.uppercased()) }
        }
        let words = core.split(separator: " ").map(String.init)
        if words.count >= 4 {
            let keepTogether: Set<String> = [
                "cô gái", "chàng trai", "anh yêu", "em yêu", "tu tiên", "xuyên không",
                "phản phái", "nữ đế", "hệ thống", "ký túc", "sinh tồn", "học đường",
                "tình yêu", "ngôn tình", "mạt thế", "trọng sinh", "sơn hải", "quái đàm",
                "quy tắc", "bệnh nhân", "ma nữ", "đầu quân", "bồi dưỡng", "hoạt hình"
            ]
            var mid = max(1, words.count / 2)
            if mid > 0 && mid < words.count {
                let pair = (words[mid - 1] + " " + words[mid]).lowercased()
                if keepTogether.contains(pair) {
                    if mid - 1 >= 1 {
                        mid -= 1
                    } else if mid + 1 < words.count {
                        mid += 1
                    }
                }
            }
            let p1 = words[0..<mid].joined(separator: " ")
            let p2 = words[mid...].joined(separator: " ")
            if !p1.isEmpty && !p2.isEmpty {
                return (p1.uppercased(), p2.uppercased())
            }
        }
        return (core.uppercased(), brand.uppercased())
    }

    // MARK: - Smart Series Title Synthesizer (Works even WITHOUT Gemini API Key!)
    nonisolated static func inferSmartSeriesTitle(segments: [SubtitleSegment], fallbackBaseName: String) -> String {
        let joined = segments.prefix(60).map(\.vietnameseText).joined(separator: " ").lowercased()
        let lowerFile = fallbackBaseName.lowercased()
        let haystack = joined + " " + lowerFile

        // Detect iconic themes & characters to craft a punchy viral Vietnamese series title
        let hasHanBeta = haystack.contains("hàn beta") || haystack.contains("han beita") || haystack.contains("hàn bái") || haystack.contains("韩贝塔")
        let hasKyTucXa = haystack.contains("ký túc xá") || haystack.contains("宿舍")
        let hasSinhTon = haystack.contains("sinh tồn") || haystack.contains("生存")
        let hasQuaiDam = haystack.contains("quy tắc") || haystack.contains("quái đàm") || haystack.contains("phó bản") || haystack.contains("规则怪谈")
        let hasSonHai = haystack.contains("sơn hải") || haystack.contains("huyền vũ") || haystack.contains("tứ tượng") || haystack.contains("山海经")
        let hasMatThe = haystack.contains("mạt thế") || haystack.contains("tận thế") || haystack.contains("zombie") || haystack.contains("末世")
        let hasHocDuong = haystack.contains("học sinh") || haystack.contains("học đường") || haystack.contains("lớp học") || haystack.contains("trường học") || haystack.contains("校园")
        let hasTinhYeu = haystack.contains("tình yêu") || haystack.contains("yêu") || haystack.contains("hôn") || haystack.contains("bạn gái") || haystack.contains("恋爱")
        let hasXuyenKhong = haystack.contains("xuyên không") || haystack.contains("trọng sinh") || haystack.contains("hệ thống") || haystack.contains("穿越") || haystack.contains("重生")
        let hasTuTien = haystack.contains("tu tiên") || haystack.contains("cảnh giới") || haystack.contains("tông môn") || haystack.contains("linh khí") || haystack.contains("修仙")

        if hasHanBeta && hasKyTucXa { return "Sinh Tồn Ký Túc Xá Cùng Hàn Beta" }
        if hasHanBeta && hasQuaiDam { return "Phá Đảo Quy Tắc Quái Đàm Cùng Hàn Beta" }
        if hasHanBeta { return "Hành Trình Sinh Tồn Đỉnh Cao Cùng Hàn Beta" }
        if hasSonHai { return "Huyền Vũ Tứ Tượng - Khôi Phục Trật Tự Sơn Hải" }
        if hasKyTucXa && (hasSinhTon || hasQuaiDam) { return "Sinh Tồn Ký Túc Xá - Phó Bản Quỷ Dị" }
        if hasQuaiDam { return "Giải Mã Quy Tắc Quái Đàm - Sinh Tồn Phó Bản" }
        if hasMatThe && hasXuyenKhong { return "Trọng Sinh Mạt Thế - Thức Tỉnh Hệ Thống Tối Cường" }
        if hasMatThe { return "Sinh Tồn Mạt Thế - Đế Chế Kẻ Mạnh Nhất" }
        if hasHocDuong && hasTinhYeu { return "Chuyện Tình Học Đường Ngọt Ngào Khó Đỡ" }
        if hasHocDuong { return "Bá Chủ Học Đường - Màn Phản Công Cực Gắt" }
        if hasTuTien { return "Phế Vật Nghịch Thiên - Đỉnh Cao Tu Tiên Giới" }
        if hasXuyenKhong { return "Xuyên Không Thức Tỉnh Hệ Thống Vô Địch" }

        // Clean fallback from filename if meaningful, otherwise best dramatic sentence
        let cleanedFile = fallbackBaseName
            .replacingOccurrences(of: #"input_[A-Za-z0-9]+_"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"Douyin_Ghep_\d+_Tap_\d+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"Video_\d+_\d+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if cleanedFile.count >= 6 && !cleanedFile.allSatisfy({ $0.isNumber || $0 == " " }) {
            return String(cleanedFile.prefix(44)).capitalized
        }
        return "Siêu Phẩm Hoạt Hình Trung Quốc Cực Cuốn"
    }

    struct ThumbnailGenerationResult {
        let url: URL?
        let usedAI: Bool
        let statusMessage: String?
    }

    // MARK: - Pro 1280x720 AI-Sharp Multi-Style YouTube & TikTok Thumbnail Generator (v2.9.1)
    nonisolated static func generateThumbnail(
        videoURL: URL,
        headline: String,
        episodeText: String,
        badgeText: String,
        styleRaw: String,
        outputURL: URL,
        frameOffsetSeed: Int = 0,
        customBackgroundImage: UIImage? = nil,
        geminiAPIKey: String = "",
        aiPrompt: String = "",
        cloudflareToken: String = "",
        cloudflareAccountID: String = "",
        forceAIEnhance: Bool = false
    ) async -> URL? {
        let res = await generateThumbnailDetailed(
            videoURL: videoURL,
            headline: headline,
            episodeText: episodeText,
            badgeText: badgeText,
            styleRaw: styleRaw,
            outputURL: outputURL,
            frameOffsetSeed: frameOffsetSeed,
            customBackgroundImage: customBackgroundImage,
            geminiAPIKey: geminiAPIKey,
            aiPrompt: aiPrompt,
            cloudflareToken: cloudflareToken,
            cloudflareAccountID: cloudflareAccountID,
            forceAIEnhance: forceAIEnhance
        )
        return res.url
    }

    nonisolated static func generateThumbnailDetailed(
        videoURL: URL,
        headline: String,
        episodeText: String,
        badgeText: String,
        styleRaw: String,
        outputURL: URL,
        frameOffsetSeed: Int = 0,
        customBackgroundImage: UIImage? = nil,
        geminiAPIKey: String = "",
        aiPrompt: String = "",
        cloudflareToken: String = "",
        cloudflareAccountID: String = "",
        forceAIEnhance: Bool = false,
        pinnedFrameTime: Double? = nil
    ) async -> ThumbnailGenerationResult {
        let isTuTienRed = (styleRaw == ThumbnailStyle.tuTienRed.rawValue)
        let isMangaMulti = (styleRaw == ThumbnailStyle.mangaMultiGlow.rawValue)
        let isNeonAnime3D = (styleRaw == ThumbnailStyle.neonAnime3D.rawValue)
        let isAIRedraw = (styleRaw == ThumbnailStyle.aiAnimePro.rawValue)
        let isEmerald = (styleRaw == ThumbnailStyle.neonEmerald.rawValue)
        let isGolden = (styleRaw == ThumbnailStyle.goldenFlame.rawValue)
        let isViralBrush = (styleRaw == ThumbnailStyle.viralBrushRedYellow.rawValue)

        // Normalize UIImage orientation so portrait/rotated iPhone Photos never render sideways
        var bestCG: CGImage? = nil
        var extraPanelCGs: [CGImage] = []

        if let customImg = customBackgroundImage {
            let normFmt = UIGraphicsImageRendererFormat()
            normFmt.scale = 1
            let targetSz = CGSize(width: 1280, height: 720)
            let scale = max(targetSz.width / max(1, customImg.size.width), targetSz.height / max(1, customImg.size.height))
            let drawW = customImg.size.width * scale
            let drawH = customImg.size.height * scale
            let normImg = UIGraphicsImageRenderer(size: targetSz, format: normFmt).image { _ in
                customImg.draw(in: CGRect(x: (targetSz.width - drawW) / 2, y: (targetSz.height - drawH) / 2, width: drawW, height: drawH))
            }
            // Khi người dùng nhập ảnh bìa có sẵn từ Thư viện Ảnh (và không bấm tạo lại bằng AI),
            // giữ nguyên 100% ảnh gốc chuẩn 1280x720 — KHÔNG vẽ đè chữ/nhãn lên làm bị chồng!
            if !forceAIEnhance {
                if let jpgData = normImg.jpegData(compressionQuality: 0.92) {
                    try? jpgData.write(to: outputURL, options: .atomic)
                    return ThumbnailGenerationResult(
                        url: outputURL,
                        usedAI: false,
                        statusMessage: "Đã giữ nguyên ảnh gốc từ Thư viện (không chèn chữ đè)."
                    )
                }
            }
            bestCG = normImg.cgImage
        }

        let asset = AVURLAsset(url: videoURL)
        let dur = max(2.0, (try? await asset.load(.duration).seconds) ?? 10.0)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1280, height: 720)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.6, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.6, preferredTimescale: 600)

        if bestCG == nil {
            if let pinSec = pinnedFrameTime, pinSec.isFinite {
                let clamped = min(max(0.0, pinSec), max(0.0, dur - 0.05))
                gen.requestedTimeToleranceBefore = CMTime(seconds: 0.08, preferredTimescale: 600)
                gen.requestedTimeToleranceAfter = CMTime(seconds: 0.08, preferredTimescale: 600)
                bestCG = try? gen.copyCGImage(at: CMTime(seconds: clamped, preferredTimescale: 600), actualTime: nil)
                if bestCG == nil {
                    gen.requestedTimeToleranceBefore = CMTime(seconds: 0.8, preferredTimescale: 600)
                    gen.requestedTimeToleranceAfter = CMTime(seconds: 0.8, preferredTimescale: 600)
                    bestCG = try? gen.copyCGImage(at: CMTime(seconds: clamped, preferredTimescale: 600), actualTime: nil)
                }
            } else if frameOffsetSeed > 0 {
                let scenePool: [Double] = [0.06, 0.14, 0.22, 0.30, 0.38, 0.46, 0.54, 0.62, 0.70, 0.78, 0.86, 0.92]
                let frac = scenePool[(frameOffsetSeed - 1) % scenePool.count]
                let sec = min(max(0.8, dur * frac), max(0.8, dur - 0.8))
                bestCG = try? gen.copyCGImage(at: CMTime(seconds: sec, preferredTimescale: 600), actualTime: nil)
            } else {
                let sampleFractions: [Double] = [0.12, 0.25, 0.40, 0.58, 0.74]
                var bestScore: Double = -1.0
                for frac in sampleFractions {
                    let sec = min(max(1.0, dur * frac), max(1.0, dur - 0.8))
                    if let cg = try? gen.copyCGImage(at: CMTime(seconds: sec, preferredTimescale: 600), actualTime: nil) {
                        let score = Self.scoreThumbnailFrame(cg)
                        if score > bestScore {
                            bestScore = score
                            bestCG = cg
                        }
                    }
                }
            }
            if bestCG == nil {
                bestCG = try? gen.copyCGImage(at: CMTime(seconds: min(1.0, dur * 0.5), preferredTimescale: 600), actualTime: nil)
            }
        }
        guard let rawCG = bestCG else { return ThumbnailGenerationResult(url: nil, usedAI: false, statusMessage: "Không trích xuất được khung hình video.") }

        // For Viral Brush style, grab 1 extra Polaroid photo frame from the video!
        if isViralBrush {
            let pFrac = min(0.92, max(0.08, 0.62 + Double(frameOffsetSeed % 4) * 0.06))
            if let pcg = try? gen.copyCGImage(at: CMTime(seconds: dur * pFrac, preferredTimescale: 600), actualTime: nil) {
                let cleaned = Self.cropBottomSubtitles(pcg, cropBottomFraction: 0.14)
                extraPanelCGs.append(Self.enhanceFrameAISharp(cleaned) ?? cleaned)
            }
        }
        // For Manga Split-Panel style, grab 3 extra dramatic side-panel frames from the video!
        if isMangaMulti || isNeonAnime3D {
            let panelFracs: [Double] = [0.17, 0.51, 0.81]
            let shift = Double(frameOffsetSeed % 3) * 0.05
            for f in panelFracs {
                let frac = min(0.94, max(0.05, f + shift))
                if let pcg = try? gen.copyCGImage(at: CMTime(seconds: dur * frac, preferredTimescale: 600), actualTime: nil) {
                    let cleanedPanel = isNeonAnime3D ? Self.cropBottomSubtitles(pcg, cropBottomFraction: 0.16) : pcg
                    let enhancedPanel = isNeonAnime3D
                        ? (Self.enhanceFrameNeonAnime4K(cleanedPanel) ?? cleanedPanel)
                        : (Self.enhanceFrameAISharp(cleanedPanel) ?? cleanedPanel)
                    extraPanelCGs.append(enhancedPanel)
                }
            }
        }

        let brand = badgeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Cua vietsub" : badgeText.trimmingCharacters(in: .whitespacesAndNewlines)
        let epNum = Self.resolveEpisodeString(episodeInput: episodeText, fallbackName: headline)
        let epSpaced = epNum.replacingOccurrences(of: "-", with: " - ")
        let split = Self.splitHeadlineTwoParts(headline, brand: brand)

        let cleanCFToken = cloudflareToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCFAccountID = cloudflareAccountID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanGeminiKey = geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)

        let shouldRunAI = isAIRedraw || forceAIEnhance

        // On-Device AI-Sharp Enhancement:
        // Với Neon Anime 3D: cắt sạch dải phụ đề Trung Quốc đáy ảnh (~17%) + tăng nét/tương phản/bão hòa chuẩn 4K anime
        let preparedMainCG = isNeonAnime3D ? Self.cropBottomSubtitles(rawCG, cropBottomFraction: 0.17) : rawCG
        let enhancedCG = isNeonAnime3D
            ? (Self.enhanceFrameNeonAnime4K(preparedMainCG) ?? preparedMainCG)
            : (Self.enhanceFrameAISharp(preparedMainCG) ?? preparedMainCG)
        let adaptiveNeonMood: NeonAnimeMood = isNeonAnime3D
            ? Self.detectNeonAnimeMood(for: enhancedCG, seed: frameOffsetSeed)
            : .sakuraRomantic

        let size = CGSize(width: 1280, height: 720)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        // Step A: Compose the EXACT base layout (including Manga 3 side panels if selected) BEFORE AI enhancement,
        // so Cloudflare FLUX.2 Image-to-Image preserves 100% of characters, panels, and structure!
        let baseArtworkImg = renderer.image { ctx in
            let cg = ctx.cgContext
            let srcW = CGFloat(enhancedCG.width)
            let srcH = CGFloat(enhancedCG.height)
            let zoomMul: CGFloat = isNeonAnime3D ? 1.08 : 1.08
            let yOffset: CGFloat = isNeonAnime3D ? 0 : 16
            let scale = max(size.width / max(1, srcW), size.height / max(1, srcH)) * zoomMul
            let drawW = srcW * scale
            let drawH = srcH * scale
            UIImage(cgImage: enhancedCG).draw(in: CGRect(
                x: (size.width - drawW) / 2,
                y: (size.height - drawH) / 2 + yOffset,
                width: drawW,
                height: drawH
            ))

            func drawComicPanel(_ panelCG: CGImage, in rect: CGRect, angleDeg: CGFloat, neonGlow: UIColor? = nil) {
                cg.saveGState()
                let center = CGPoint(x: rect.midX, y: rect.midY)
                cg.translateBy(x: center.x, y: center.y)
                cg.rotate(by: angleDeg * .pi / 180.0)
                let localRect = CGRect(x: -rect.width / 2, y: -rect.height / 2, width: rect.width, height: rect.height)
                let path = UIBezierPath(roundedRect: localRect, cornerRadius: neonGlow != nil ? 12 : 8)
                if let glow = neonGlow {
                    cg.setShadow(offset: .zero, blur: 24, color: glow.cgColor)
                    glow.withAlphaComponent(0.95).setStroke()
                    path.lineWidth = 8.0
                    path.stroke()
                } else {
                    cg.setShadow(offset: CGSize(width: 0, height: 4), blur: 12, color: UIColor.black.withAlphaComponent(0.75).cgColor)
                }
                UIColor.white.setFill()
                path.fill()
                cg.setShadow(offset: .zero, blur: 0, color: nil)

                let inner = localRect.insetBy(dx: 7, dy: 7)
                cg.saveGState()
                UIBezierPath(roundedRect: inner, cornerRadius: 4).addClip()
                let pw = CGFloat(panelCG.width)
                let ph = CGFloat(panelCG.height)
                let ps = max(inner.width / max(1, pw), inner.height / max(1, ph)) * 1.15
                UIImage(cgImage: panelCG).draw(in: CGRect(
                    x: inner.midX - (pw * ps) / 2,
                    y: inner.midY - (ph * ps) / 2,
                    width: pw * ps,
                    height: ph * ps
                ))
                cg.restoreGState()

                UIColor.black.setStroke()
                let borderPath = UIBezierPath(roundedRect: inner, cornerRadius: 4)
                borderPath.lineWidth = 3.0
                borderPath.stroke()
                cg.restoreGState()
            }

            if (isMangaMulti || isNeonAnime3D) && !extraPanelCGs.isEmpty {
                // Viền glow khung truyện tự biến hóa theo tone màu của chính ảnh nền
                let leftGlow: UIColor? = isNeonAnime3D ? adaptiveNeonMood.panelLeftGlow : nil
                let rightGlow: UIColor? = isNeonAnime3D ? adaptiveNeonMood.panelRightGlow : nil
                let angleBoost: CGFloat = (isNeonAnime3D && adaptiveNeonMood == .infernoAction) ? 1.8 : 0.0
                let p0 = extraPanelCGs[0]
                drawComicPanel(p0, in: CGRect(x: -8, y: 18, width: 292, height: 238), angleDeg: -3.2 - angleBoost, neonGlow: leftGlow)
                if extraPanelCGs.count > 1 {
                    drawComicPanel(extraPanelCGs[1], in: CGRect(x: -8, y: 292, width: 282, height: 234), angleDeg: 3.0 + angleBoost, neonGlow: leftGlow)
                }
                if extraPanelCGs.count > 2 {
                    let rightY: CGFloat = isNeonAnime3D ? 132 : 14
                    let rightH: CGFloat = isNeonAnime3D ? 262 : 350
                    drawComicPanel(extraPanelCGs[2], in: CGRect(x: 982, y: rightY, width: 302, height: rightH), angleDeg: 3.5 + angleBoost, neonGlow: rightGlow)
                }
            }
            if isViralBrush, let polaroidCG = extraPanelCGs.first {
                // Polaroid photo card tilted on bottom-right (above red brush banner)
                cg.saveGState()
                let cardRect = CGRect(x: 958, y: 248, width: 288, height: 274)
                cg.translateBy(x: cardRect.midX, y: cardRect.midY)
                cg.rotate(by: 7.5 * .pi / 180.0)
                let local = CGRect(x: -cardRect.width / 2, y: -cardRect.height / 2, width: cardRect.width, height: cardRect.height)
                let cardPath = UIBezierPath(roundedRect: local, cornerRadius: 4)
                cg.setShadow(offset: CGSize(width: 0, height: 8), blur: 18, color: UIColor.black.withAlphaComponent(0.75).cgColor)
                UIColor.white.setFill()
                cardPath.fill()
                cg.setShadow(offset: .zero, blur: 0, color: nil)

                let photoRect = CGRect(x: local.minX + 11, y: local.minY + 11, width: local.width - 22, height: local.height - 34)
                cg.saveGState()
                UIBezierPath(rect: photoRect).addClip()
                let pw = CGFloat(polaroidCG.width)
                let ph = CGFloat(polaroidCG.height)
                let ps = max(photoRect.width / max(1, pw), photoRect.height / max(1, ph)) * 1.06
                UIImage(cgImage: polaroidCG).draw(in: CGRect(
                    x: photoRect.midX - (pw * ps) / 2,
                    y: photoRect.midY - (ph * ps) / 2,
                    width: pw * ps,
                    height: ph * ps
                ))
                cg.restoreGState()
                cg.restoreGState()
            }
        }

        var cfUsedAI = false
        var cfStatusMsg: String? = nil
        var activeArtworkImg = baseArtworkImg

        // Step B: Cloudflare Workers AI Image-to-Image (FLUX.2 Klein 9B / 4B / Dev)
        // Sends the EXACT baseArtworkImg via multipart/form-data so structure, characters & comic panels stay 100% intact!
        if shouldRunAI && !cleanCFToken.isEmpty {
            let effectivePrompt = aiPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "chỉnh ảnh 4k, đổi phông chữ và màu để làm nổi bật và thu hút người xem, tỷ lệ 16:9, mà không đổi cấu trúc ảnh"
                : aiPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let (cfImg, usedModel, cfErr) = await Self.enhanceArtworkWithCloudflareImg2Img(
                inputArtwork: baseArtworkImg,
                userPrompt: effectivePrompt,
                moodDirective: isNeonAnime3D ? adaptiveNeonMood.aiStyleDirective : nil,
                token: cleanCFToken,
                accountID: cleanCFAccountID
            )
            if let cfImg {
                activeArtworkImg = cfImg
                cfUsedAI = true
                cfStatusMsg = "✨ Đã nâng cấp ảnh 4K 16:9 giữ nguyên cấu trúc bằng Cloudflare (\(usedModel))!"
            } else {
                cfStatusMsg = "⚠️ Cloudflare AI chưa nâng cấp được (\(cfErr ?? "lỗi kết nối")) — đang giữ nguyên ảnh gốc."
            }
        }

        let thumbImg = renderer.image { ctx in
            let cg = ctx.cgContext

            // Draw the exact (original or FLUX.2-enhanced) 1280x720 artwork
            let aw = activeArtworkImg.size.width
            let ah = activeArtworkImg.size.height
            let sA = max(size.width / max(1, aw), size.height / max(1, ah))
            let dw = aw * sA
            let dh = ah * sA
            activeArtworkImg.draw(in: CGRect(
                x: (size.width - dw) / 2,
                y: (size.height - dh) / 2,
                width: dw,
                height: dh
            ))

            // 2. Subtle luminous top/bottom contrast vignette (keeps anime bright & vivid, never muddy!)
            let topAlpha: CGFloat = (isTuTienRed || isAIRedraw || isMangaMulti || isNeonAnime3D || isViralBrush) ? 0.34 : 0.72
            let botAlpha: CGFloat = (isTuTienRed || isAIRedraw || isMangaMulti || isNeonAnime3D || isViralBrush) ? 0.62 : 0.80
            let topGrad = [UIColor.black.withAlphaComponent(topAlpha).cgColor, UIColor.clear.cgColor] as CFArray
            if let gTop = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: topGrad, locations: [0.0, 0.28]) {
                cg.drawLinearGradient(gTop, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: size.height), options: [])
            }
            let botGrad = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(botAlpha).cgColor] as CFArray
            if let gBot = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: botGrad, locations: [0.64, 1.0]) {
                cg.drawLinearGradient(gBot, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: size.height), options: [])
            }

            // Helper: Heavy Bold Italic font with true display impact
            func heavyItalicFont(_ pt: CGFloat) -> UIFont {
                let base = UIFont.systemFont(ofSize: pt, weight: .black)
                return base.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]).map {
                    UIFont(descriptor: $0, size: pt)
                } ?? base
            }

            // Helper: Split a long title cleanly into 2 balanced lines at word boundaries (never mid-word)
            func splitBalancedTwoLines(_ raw: String) -> (String, String) {
                let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let words = cleaned.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                guard words.count >= 2 else { return (cleaned, "") }
                let totalChars = words.reduce(0) { $0 + $1.count } + max(0, words.count - 1)
                let target = totalChars / 2
                var bestIdx = 1
                var bestDiff = Int.max
                var acc = 0
                for i in 0..<(words.count - 1) {
                    acc += words[i].count + (i > 0 ? 1 : 0)
                    let rem = totalChars - acc - 1
                    let diff = abs(acc - rem)
                    // Slight preference for punctuation break (comma/dash/colon) near midpoint
                    let punctBonus = (words[i].hasSuffix(",") || words[i].hasSuffix(":") || words[i].hasSuffix("-")) ? -4 : 0
                    if diff + punctBonus < bestDiff {
                        bestDiff = diff + punctBonus
                        bestIdx = i + 1
                    }
                }
                return (words[0..<bestIdx].joined(separator: " "), words[bestIdx...].joined(separator: " "))
            }

            // Helper: Condensed bold display font (crisp impact for Viral Brush style)
            func heavyCondensedFont(_ pt: CGFloat, italic: Bool = false) -> UIFont {
                let base = UIFont.systemFont(ofSize: pt, weight: .black)
                var traits: UIFontDescriptor.SymbolicTraits = [.traitBold, .traitCondensed]
                if italic { traits.insert(.traitItalic) }
                if let desc = base.fontDescriptor.withSymbolicTraits(traits) {
                    return UIFont(descriptor: desc, size: pt)
                }
                return italic ? heavyItalicFont(pt) : base
            }

            // Helper: Triple-Pass Viral Typography with Smart Auto-Fit & Word-Wrap (ZERO '...' truncation, ZERO edge clipping!)
            func drawViralText(
                _ text: String,
                in rect: CGRect,
                font: UIFont,
                fillColor: UIColor,
                strokeColor: UIColor,
                strokeWidth: CGFloat,
                glowColor: UIColor,
                glowBlur: CGFloat,
                alignment: NSTextAlignment,
                extraSlant: Bool = false,
                singleLine: Bool = false,
                minFontSize: CGFloat = 22.0
            ) {
                let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanText.isEmpty else { return }

                // Account for slant horizontal lean + stroke padding so outer glyphs never touch/clip edges
                let safeW = max(20.0, rect.width - (extraSlant ? 26.0 : 12.0))
                let safeH = max(20.0, rect.height)
                let origPt = font.pointSize
                var fittedPt = origPt
                var fittedFont = font

                let para = NSMutableParagraphStyle()
                para.alignment = alignment
                para.lineBreakMode = .byWordWrapping
                para.lineSpacing = 2.0

                let ns = NSString(string: cleanText)
                while fittedPt > minFontSize {
                    fittedFont = font.withSize(fittedPt)
                    if singleLine {
                        let sz = ns.size(withAttributes: [.font: fittedFont])
                        if sz.width <= safeW && sz.height <= safeH + 6.0 {
                            break
                        }
                    } else {
                        let bbox = ns.boundingRect(
                            with: CGSize(width: safeW, height: CGFloat.greatestFiniteMagnitude),
                            options: [.usesLineFragmentOrigin, .usesFontLeading],
                            attributes: [.font: fittedFont, .paragraphStyle: para],
                            context: nil
                        )
                        if bbox.width <= safeW + 2.0 && bbox.height <= safeH + 4.0 {
                            break
                        }
                    }
                    fittedPt -= 2.0
                }
                fittedFont = font.withSize(max(minFontSize, fittedPt))

                // Measure final fitted height so text is vertically centered inside rect
                let finalBox = singleLine
                    ? CGRect(origin: .zero, size: ns.size(withAttributes: [.font: fittedFont]))
                    : ns.boundingRect(
                        with: CGSize(width: safeW, height: CGFloat.greatestFiniteMagnitude),
                        options: [.usesLineFragmentOrigin, .usesFontLeading],
                        attributes: [.font: fittedFont, .paragraphStyle: para],
                        context: nil
                    )
                let drawRect = CGRect(
                    x: rect.minX + (rect.width - safeW) / 2.0,
                    y: rect.minY + max(0.0, (rect.height - finalBox.height) / 2.0),
                    width: safeW,
                    height: min(rect.height + 10.0, ceil(finalBox.height) + 8.0)
                )
                let scaleRatio = min(1.0, fittedFont.pointSize / max(1.0, origPt))
                let effStroke = max(5.0, strokeWidth * scaleRatio)

                cg.saveGState()
                if extraSlant {
                    let cx = drawRect.midX
                    let cy = drawRect.midY
                    cg.translateBy(x: cx, y: cy)
                    cg.concatenate(CGAffineTransform(a: 1, b: 0, c: -0.09, d: 1, tx: 0, ty: 0))
                    cg.translateBy(x: -cx, y: -cy)
                }

                // Pass 1: Intense Outer Neon Glow Aura
                let aura = NSShadow()
                aura.shadowColor = glowColor
                aura.shadowOffset = .zero
                aura.shadowBlurRadius = glowBlur * max(0.6, scaleRatio)
                let auraAttrs: [NSAttributedString.Key: Any] = [
                    .font: fittedFont,
                    .strokeColor: glowColor,
                    .strokeWidth: effStroke + 5.0,
                    .paragraphStyle: para,
                    .shadow: aura
                ]
                ns.draw(in: drawRect, withAttributes: auraAttrs)

                // Pass 2: Thick Razor-Sharp Black Outline
                let strokeAttrs: [NSAttributedString.Key: Any] = [
                    .font: fittedFont,
                    .strokeColor: strokeColor,
                    .strokeWidth: effStroke,
                    .paragraphStyle: para
                ]
                ns.draw(in: drawRect, withAttributes: strokeAttrs)

                // Pass 3: Pure Crisp Fill on top
                let fillAttrs: [NSAttributedString.Key: Any] = [
                    .font: fittedFont,
                    .foregroundColor: fillColor,
                    .paragraphStyle: para
                ]
                ns.draw(in: drawRect, withAttributes: fillAttrs)
                cg.restoreGState()
            }

            if isTuTienRed || isAIRedraw {
                // STYLE A: Tu Tiên Đỏ Rực / AI Vẽ Lại Siêu Nét (Exact match to XUYÊN KHÔNG TU TIÊN GIỚI / 1 - 7 / TÔI ĐẦU QUÂN...)
                var topSize: CGFloat = 88
                if split.top.count > 18 { topSize = 74 }
                if split.top.count > 26 { topSize = 60 }
                drawViralText(
                    split.top,
                    in: CGRect(x: 24, y: 18, width: size.width - 48, height: 130),
                    font: heavyItalicFont(topSize),
                    fillColor: .white,
                    strokeColor: .black,
                    strokeWidth: 16.0,
                    glowColor: UIColor(red: 1.0, green: 0.06, blue: 0.08, alpha: 1.0),
                    glowBlur: 28,
                    alignment: .center,
                    extraSlant: true
                )

                // Right-middle iconic Episode Badge (1 - 7) with thick black stroke + crimson glow
                drawViralText(
                    epSpaced,
                    in: CGRect(x: size.width - 340, y: 312, width: 310, height: 110),
                    font: heavyItalicFont(76),
                    fillColor: .white,
                    strokeColor: .black,
                    strokeWidth: 15.0,
                    glowColor: UIColor(red: 1.0, green: 0.08, blue: 0.10, alpha: 1.0),
                    glowBlur: 24,
                    alignment: .right,
                    extraSlant: true
                )

                // Bottom HUGE Full-Width Headline with thick black stroke + intense red glow
                var botSize: CGFloat = 92
                if split.bottom.count > 18 { botSize = 76 }
                if split.bottom.count > 26 { botSize = 62 }
                if split.bottom.count > 34 { botSize = 52 }
                drawViralText(
                    split.bottom,
                    in: CGRect(x: 20, y: 586, width: size.width - 40, height: 126),
                    font: heavyItalicFont(botSize),
                    fillColor: .white,
                    strokeColor: .black,
                    strokeWidth: 17.0,
                    glowColor: UIColor(red: 1.0, green: 0.05, blue: 0.08, alpha: 1.0),
                    glowBlur: 30,
                    alignment: .center,
                    extraSlant: true
                )
            } else if isNeonAnime3D {
                // STYLE: Neon Anime 3D Adaptive (Tự động phân tích màu & độ sáng ảnh để chọn 1 trong 5 phong cách Neon 3D!)
                let mood = adaptiveNeonMood
                let cPrimary = mood.primaryEdge
                let cSecondary = mood.secondaryEdge
                let cAccent = mood.accentColor
                let cGold = UIColor(red: 1.0, green: 0.824, blue: 0.102, alpha: 1.0)

                let fullHeadline = (split.top + " " + split.bottom)
                    .replacingOccurrences(of: brand.uppercased(), with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let words = fullHeadline.split(separator: " ").map(String.init)
                let displayHeadline = fullHeadline.isEmpty ? split.top : fullHeadline

                // 1. Viền sáng Neon quanh khung ảnh tự phối theo mood ảnh
                cg.saveGState()
                let leftEdgeGrad = [cPrimary.withAlphaComponent(0.32).cgColor, UIColor.clear.cgColor] as CFArray
                if let gL = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: leftEdgeGrad, locations: [0.0, 1.0]) {
                    cg.drawLinearGradient(gL, start: CGPoint(x: 0, y: size.height / 2), end: CGPoint(x: 115, y: size.height / 2), options: [])
                }
                let rightEdgeGrad = [cSecondary.withAlphaComponent(0.32).cgColor, UIColor.clear.cgColor] as CFArray
                if let gR = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: rightEdgeGrad, locations: [0.0, 1.0]) {
                    cg.drawLinearGradient(gR, start: CGPoint(x: size.width, y: size.height / 2), end: CGPoint(x: size.width - 115, y: size.height / 2), options: [])
                }
                let outerFrame = UIBezierPath(roundedRect: CGRect(x: 5, y: 5, width: size.width - 10, height: size.height - 10), cornerRadius: mood == .cyberMidnight ? 4 : 10)
                cg.setShadow(offset: .zero, blur: 18, color: cPrimary.withAlphaComponent(0.9).cgColor)
                cPrimary.withAlphaComponent(0.78).setStroke()
                outerFrame.lineWidth = mood == .cyberMidnight ? 3.5 : 4.0
                outerFrame.stroke()
                cg.restoreGState()

                // 2. Các hàm vẽ hiệu ứng hậu cảnh/viền riêng cho từng phong cách (tuyệt đối không che khuôn mặt trung tâm)
                func drawBokehOrb(center: CGPoint, radius: CGFloat, color: UIColor, alpha: CGFloat) {
                    cg.saveGState()
                    let colors = [color.withAlphaComponent(alpha).cgColor, color.withAlphaComponent(0.0).cgColor] as CFArray
                    if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0]) {
                        cg.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
                    }
                    cg.restoreGState()
                }
                func drawSakuraPetal(center: CGPoint, scale s: CGFloat, angleDeg: CGFloat, alpha: CGFloat) {
                    cg.saveGState()
                    cg.translateBy(x: center.x, y: center.y)
                    cg.rotate(by: angleDeg * .pi / 180.0)
                    let p = UIBezierPath()
                    p.move(to: CGPoint(x: 0, y: -14 * s))
                    p.addCurve(to: CGPoint(x: 11 * s, y: 0), controlPoint1: CGPoint(x: 10 * s, y: -12 * s), controlPoint2: CGPoint(x: 13 * s, y: -4 * s))
                    p.addCurve(to: CGPoint(x: 0, y: 14 * s), controlPoint1: CGPoint(x: 9 * s, y: 8 * s), controlPoint2: CGPoint(x: 4 * s, y: 12 * s))
                    p.addCurve(to: CGPoint(x: -11 * s, y: 0), controlPoint1: CGPoint(x: -4 * s, y: 12 * s), controlPoint2: CGPoint(x: -9 * s, y: 8 * s))
                    p.addCurve(to: CGPoint(x: 0, y: -14 * s), controlPoint1: CGPoint(x: -13 * s, y: -4 * s), controlPoint2: CGPoint(x: -10 * s, y: -12 * s))
                    p.close()
                    cg.setShadow(offset: .zero, blur: 8, color: cAccent.withAlphaComponent(alpha * 0.85).cgColor)
                    UIColor(red: 1.0, green: 0.72, blue: 0.88, alpha: alpha).setFill()
                    p.fill()
                    cg.restoreGState()
                }
                func drawNeonHeart(center: CGPoint, size hs: CGFloat, angleDeg: CGFloat) {
                    cg.saveGState()
                    cg.translateBy(x: center.x, y: center.y)
                    cg.rotate(by: angleDeg * .pi / 180.0)
                    let p = UIBezierPath()
                    p.move(to: CGPoint(x: 0, y: hs * 0.45))
                    p.addCurve(to: CGPoint(x: -hs * 0.52, y: -hs * 0.15),
                               controlPoint1: CGPoint(x: -hs * 0.55, y: hs * 0.18),
                               controlPoint2: CGPoint(x: -hs * 0.55, y: -hs * 0.05))
                    p.addCurve(to: CGPoint(x: 0, y: -hs * 0.18),
                               controlPoint1: CGPoint(x: -hs * 0.48, y: -hs * 0.48),
                               controlPoint2: CGPoint(x: -hs * 0.08, y: -hs * 0.42))
                    p.addCurve(to: CGPoint(x: hs * 0.52, y: -hs * 0.15),
                               controlPoint1: CGPoint(x: hs * 0.08, y: -hs * 0.42),
                               controlPoint2: CGPoint(x: hs * 0.48, y: -hs * 0.48))
                    p.addCurve(to: CGPoint(x: 0, y: hs * 0.45),
                               controlPoint1: CGPoint(x: hs * 0.55, y: -hs * 0.05),
                               controlPoint2: CGPoint(x: hs * 0.55, y: hs * 0.18))
                    p.close()
                    cg.setShadow(offset: .zero, blur: 16, color: cAccent.withAlphaComponent(0.95).cgColor)
                    UIColor.white.setStroke()
                    p.lineWidth = max(3.5, hs * 0.12)
                    p.lineJoinStyle = .round
                    p.stroke()
                    cg.setShadow(offset: .zero, blur: 0, color: nil)
                    cAccent.setFill()
                    p.fill()
                    cg.restoreGState()
                }
                func drawSparkleStar(center: CGPoint, radius r: CGFloat, color: UIColor) {
                    cg.saveGState()
                    cg.translateBy(x: center.x, y: center.y)
                    let p = UIBezierPath()
                    let inner = r * 0.22
                    p.move(to: CGPoint(x: 0, y: -r))
                    p.addQuadCurve(to: CGPoint(x: r, y: 0), controlPoint: CGPoint(x: inner, y: -inner))
                    p.addQuadCurve(to: CGPoint(x: 0, y: r), controlPoint: CGPoint(x: inner, y: inner))
                    p.addQuadCurve(to: CGPoint(x: -r, y: 0), controlPoint: CGPoint(x: -inner, y: inner))
                    p.addQuadCurve(to: CGPoint(x: 0, y: -r), controlPoint: CGPoint(x: -inner, y: -inner))
                    p.close()
                    cg.setShadow(offset: .zero, blur: 12, color: color.cgColor)
                    UIColor.white.withAlphaComponent(0.95).setFill()
                    p.fill()
                    cg.restoreGState()
                }
                func drawEnergyStreak(from p1: CGPoint, to p2: CGPoint, width: CGFloat, color: UIColor) {
                    cg.saveGState()
                    let p = UIBezierPath()
                    p.move(to: p1)
                    p.addLine(to: p2)
                    p.lineCapStyle = .round
                    cg.setShadow(offset: .zero, blur: 12, color: color.cgColor)
                    color.withAlphaComponent(0.72).setStroke()
                    p.lineWidth = width
                    p.stroke()
                    cg.restoreGState()
                }
                func drawMagicArc(center: CGPoint, radius r: CGFloat, color: UIColor) {
                    cg.saveGState()
                    cg.setShadow(offset: .zero, blur: 14, color: color.cgColor)
                    color.withAlphaComponent(0.45).setStroke()
                    let outer = UIBezierPath(arcCenter: center, radius: r, startAngle: 0, endAngle: .pi * 2, clockwise: true)
                    outer.lineWidth = 2.5
                    outer.stroke()
                    let inner = UIBezierPath(arcCenter: center, radius: r * 0.80, startAngle: 0, endAngle: .pi * 2, clockwise: true)
                    inner.lineWidth = 1.5
                    let dash: [CGFloat] = [8, 6]
                    inner.setLineDash(dash, count: 2, phase: 0)
                    inner.stroke()
                    cg.restoreGState()
                }

                // Vẽ họa tiết đặc trưng riêng theo từng phong cách ảnh
                switch mood {
                case .sakuraRomantic:
                    drawBokehOrb(center: CGPoint(x: 340, y: 74), radius: 52, color: cPrimary, alpha: 0.28)
                    drawBokehOrb(center: CGPoint(x: 840, y: 68), radius: 58, color: cSecondary, alpha: 0.26)
                    drawBokehOrb(center: CGPoint(x: 1180, y: 470), radius: 54, color: cAccent, alpha: 0.26)
                    drawSakuraPetal(center: CGPoint(x: 325, y: 42), scale: 1.0, angleDeg: -28, alpha: 0.88)
                    drawSakuraPetal(center: CGPoint(x: 378, y: 88), scale: 0.72, angleDeg: 22, alpha: 0.78)
                    drawSakuraPetal(center: CGPoint(x: 855, y: 46), scale: 0.95, angleDeg: 35, alpha: 0.85)
                    drawSakuraPetal(center: CGPoint(x: 912, y: 98), scale: 0.68, angleDeg: -40, alpha: 0.76)
                    drawSakuraPetal(center: CGPoint(x: 1236, y: 445), scale: 1.05, angleDeg: 18, alpha: 0.86)
                    drawSakuraPetal(center: CGPoint(x: 1152, y: 515), scale: 0.78, angleDeg: -25, alpha: 0.76)
                    drawNeonHeart(center: CGPoint(x: 1232, y: 152), size: 38, angleDeg: 14)
                    drawNeonHeart(center: CGPoint(x: 1196, y: 472), size: 34, angleDeg: -12)

                case .infernoAction:
                    drawEnergyStreak(from: CGPoint(x: 295, y: 20), to: CGPoint(x: 385, y: 90), width: 3.5, color: cGold)
                    drawEnergyStreak(from: CGPoint(x: 890, y: 25), to: CGPoint(x: 825, y: 95), width: 3.5, color: cPrimary)
                    drawEnergyStreak(from: CGPoint(x: 1255, y: 420), to: CGPoint(x: 1145, y: 525), width: 4.0, color: cSecondary)
                    drawBokehOrb(center: CGPoint(x: 330, y: 505), radius: 44, color: cSecondary, alpha: 0.34)
                    drawBokehOrb(center: CGPoint(x: 1205, y: 485), radius: 52, color: cPrimary, alpha: 0.36)
                    let embers: [(CGPoint, CGFloat)] = [
                        (CGPoint(x: 318, y: 66), 6), (CGPoint(x: 360, y: 112), 4),
                        (CGPoint(x: 860, y: 54), 5), (CGPoint(x: 915, y: 108), 4),
                        (CGPoint(x: 1228, y: 438), 6), (CGPoint(x: 1170, y: 502), 5),
                        (CGPoint(x: 312, y: 535), 5)
                    ]
                    for (pt, rad) in embers {
                        drawBokehOrb(center: pt, radius: rad * 3.2, color: cGold, alpha: 0.85)
                    }

                case .cyberMidnight:
                    cg.saveGState()
                    cg.setShadow(offset: .zero, blur: 14, color: cPrimary.cgColor)
                    cPrimary.withAlphaComponent(0.92).setStroke()
                    let hud = UIBezierPath()
                    hud.lineWidth = 4.0
                    hud.move(to: CGPoint(x: 292, y: 18)); hud.addLine(to: CGPoint(x: 358, y: 18))
                    hud.move(to: CGPoint(x: 1258, y: 418)); hud.addLine(to: CGPoint(x: 1258, y: 528)); hud.addLine(to: CGPoint(x: 1182, y: 528))
                    hud.stroke()
                    cg.restoreGState()
                    drawBokehOrb(center: CGPoint(x: 335, y: 78), radius: 56, color: cPrimary, alpha: 0.30)
                    drawBokehOrb(center: CGPoint(x: 860, y: 70), radius: 60, color: cSecondary, alpha: 0.30)
                    drawSparkleStar(center: CGPoint(x: 356, y: 58), radius: 16, color: cPrimary)
                    drawSparkleStar(center: CGPoint(x: 882, y: 66), radius: 18, color: cSecondary)
                    drawSparkleStar(center: CGPoint(x: 1218, y: 468), radius: 20, color: cPrimary)

                case .emeraldFantasy:
                    drawMagicArc(center: CGPoint(x: 895, y: 78), radius: 64, color: cPrimary)
                    drawMagicArc(center: CGPoint(x: 1215, y: 485), radius: 74, color: cSecondary)
                    drawBokehOrb(center: CGPoint(x: 335, y: 70), radius: 50, color: cPrimary, alpha: 0.28)
                    drawBokehOrb(center: CGPoint(x: 1195, y: 475), radius: 56, color: cSecondary, alpha: 0.28)
                    drawSparkleStar(center: CGPoint(x: 342, y: 48), radius: 15, color: cGold)
                    drawSparkleStar(center: CGPoint(x: 865, y: 42), radius: 17, color: cPrimary)
                    drawSparkleStar(center: CGPoint(x: 1228, y: 446), radius: 19, color: cGold)
                    drawSparkleStar(center: CGPoint(x: 1165, y: 512), radius: 13, color: cPrimary)

                case .goldenDrama:
                    drawBokehOrb(center: CGPoint(x: 340, y: 68), radius: 66, color: cPrimary, alpha: 0.34)
                    drawBokehOrb(center: CGPoint(x: 855, y: 64), radius: 70, color: cAccent, alpha: 0.30)
                    drawBokehOrb(center: CGPoint(x: 1200, y: 470), radius: 62, color: cPrimary, alpha: 0.32)
                    drawSparkleStar(center: CGPoint(x: 332, y: 52), radius: 20, color: cGold)
                    drawSparkleStar(center: CGPoint(x: 382, y: 98), radius: 12, color: cAccent)
                    drawSparkleStar(center: CGPoint(x: 878, y: 56), radius: 22, color: cGold)
                    drawSparkleStar(center: CGPoint(x: 1225, y: 452), radius: 20, color: cAccent)
                    drawSparkleStar(center: CGPoint(x: 1162, y: 505), radius: 14, color: cGold)
                }

                // Dấu "!!" nổi bật ở khe trống góc trên-trái (chỉ hiện cho phong cách Action / Sakura / Drama)
                if mood == .sakuraRomantic || mood == .infernoAction || mood == .goldenDrama {
                    drawViralText(
                        "!!",
                        in: CGRect(x: 282, y: 10, width: 96, height: 84),
                        font: heavyItalicFont(58),
                        fillColor: cGold,
                        strokeColor: .black,
                        strokeWidth: 12.0,
                        glowColor: cPrimary.withAlphaComponent(0.9),
                        glowBlur: 14,
                        alignment: .center,
                        extraSlant: true
                    )
                }

                // 3. Nhãn "TẬP ..." góc trên-phải (biến hóa màu & dáng cọ vẽ theo từng mood)
                let epTitle = "TẬP \(epSpaced)"
                let epFont = heavyItalicFont(60)
                let epTextW = NSString(string: epTitle).size(withAttributes: [.font: epFont]).width
                let badgeW = min(430, max(265, epTextW + 74))
                let badgeRect = CGRect(x: size.width - badgeW - 18, y: 18, width: badgeW, height: 84)
                cg.saveGState()
                cg.translateBy(x: badgeRect.midX, y: badgeRect.midY)
                cg.rotate(by: (mood == .cyberMidnight ? 0.0 : -2.0) * .pi / 180.0)
                let br = CGRect(x: -badgeRect.width / 2, y: -badgeRect.height / 2, width: badgeRect.width, height: badgeRect.height)
                if mood == .cyberMidnight {
                    let slantPath = UIBezierPath()
                    slantPath.move(to: CGPoint(x: br.minX + 18, y: br.minY))
                    slantPath.addLine(to: CGPoint(x: br.maxX, y: br.minY))
                    slantPath.addLine(to: CGPoint(x: br.maxX - 18, y: br.maxY))
                    slantPath.addLine(to: CGPoint(x: br.minX, y: br.maxY))
                    slantPath.close()
                    cg.setShadow(offset: .zero, blur: 18, color: cPrimary.cgColor)
                    mood.badgeFill.setFill()
                    slantPath.fill()
                    cPrimary.setStroke()
                    slantPath.lineWidth = 3.5
                    slantPath.stroke()
                } else {
                    let brushPath = UIBezierPath()
                    brushPath.move(to: CGPoint(x: br.minX + 12, y: br.minY + 6))
                    brushPath.addLine(to: CGPoint(x: br.maxX - 4, y: br.minY))
                    brushPath.addLine(to: CGPoint(x: br.maxX - 14, y: br.midY - 6))
                    brushPath.addLine(to: CGPoint(x: br.maxX + 4, y: br.midY + 8))
                    brushPath.addLine(to: CGPoint(x: br.maxX - 10, y: br.maxY - 2))
                    brushPath.addLine(to: CGPoint(x: br.minX, y: br.maxY + 4))
                    brushPath.addLine(to: CGPoint(x: br.minX + 16, y: br.midY + 6))
                    brushPath.addLine(to: CGPoint(x: br.minX - 6, y: br.midY - 10))
                    brushPath.close()
                    cg.setShadow(offset: CGSize(width: 0, height: 4), blur: 18, color: mood.badgeFill.withAlphaComponent(0.95).cgColor)
                    mood.badgeFill.setFill()
                    brushPath.fill()
                }
                cg.restoreGState()

                drawViralText(
                    epTitle,
                    in: CGRect(x: badgeRect.minX + 6, y: badgeRect.minY + 4, width: badgeRect.width - 12, height: badgeRect.height),
                    font: epFont,
                    fillColor: mood == .cyberMidnight ? .white : cGold,
                    strokeColor: .black,
                    strokeWidth: 14.0,
                    glowColor: cPrimary.withAlphaComponent(0.8),
                    glowBlur: 12,
                    alignment: .center,
                    extraSlant: true
                )

                // 4. Hào quang Neon Mềm phía sau chữ đáy ảnh (tự phối 3 màu theo mood, KHÔNG hộp chữ nhật cứng!)
                cg.saveGState()
                let glowCenters: [(CGPoint, UIColor, CGFloat)] = [
                    (CGPoint(x: size.width * 0.22, y: 645), cPrimary, 260),
                    (CGPoint(x: size.width * 0.52, y: 645), cSecondary, 280),
                    (CGPoint(x: size.width * 0.80, y: 645), cAccent, 260)
                ]
                for (pt, col, rad) in glowCenters {
                    let gColors = [col.withAlphaComponent(0.42).cgColor, col.withAlphaComponent(0.0).cgColor] as CFArray
                    if let rg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: gColors, locations: [0.0, 1.0]) {
                        cg.drawRadialGradient(rg, startCenter: pt, startRadius: 10, endCenter: pt, endRadius: rad, options: [])
                    }
                }
                cg.restoreGState()

                // Helper: Chữ 3D Nổi Khối Thật (Drop Shadow -> 4 lớp Extrude 3D -> Outer Neon Rim -> Viền đen dày -> Mặt chữ rực rỡ)
                func draw3DNeonText(
                    _ text: String,
                    in rect: CGRect,
                    font: UIFont,
                    fillColor: UIColor,
                    neonRimColor: UIColor,
                    alignment: NSTextAlignment
                ) {
                    cg.saveGState()
                    let cx = rect.midX
                    let cy = rect.midY
                    cg.translateBy(x: cx, y: cy)
                    cg.concatenate(CGAffineTransform(a: 1, b: 0, c: -0.11, d: 1, tx: 0, ty: 0))
                    cg.translateBy(x: -cx, y: -cy)

                    let para = NSMutableParagraphStyle()
                    para.alignment = alignment
                    para.lineBreakMode = .byTruncatingTail

                    let dropShadow = NSShadow()
                    dropShadow.shadowColor = UIColor.black.withAlphaComponent(0.92)
                    dropShadow.shadowOffset = CGSize(width: 5, height: 11)
                    dropShadow.shadowBlurRadius = 14
                    NSString(string: text).draw(in: rect, withAttributes: [
                        .font: font,
                        .strokeColor: UIColor.black,
                        .strokeWidth: 18.0,
                        .paragraphStyle: para,
                        .shadow: dropShadow
                    ])

                    let extrudeColor = UIColor(red: 0.05, green: 0.02, blue: 0.12, alpha: 1.0)
                    for step in stride(from: 9.0, through: 2.0, by: -2.2) {
                        let exRect = rect.offsetBy(dx: step * 0.65, dy: step)
                        NSString(string: text).draw(in: exRect, withAttributes: [
                            .font: font,
                            .strokeColor: extrudeColor,
                            .strokeWidth: 16.0,
                            .foregroundColor: extrudeColor,
                            .paragraphStyle: para
                        ])
                    }

                    let neonAura = NSShadow()
                    neonAura.shadowColor = neonRimColor
                    neonAura.shadowOffset = .zero
                    neonAura.shadowBlurRadius = 22
                    NSString(string: text).draw(in: rect, withAttributes: [
                        .font: font,
                        .strokeColor: neonRimColor,
                        .strokeWidth: 20.0,
                        .paragraphStyle: para,
                        .shadow: neonAura
                    ])

                    NSString(string: text).draw(in: rect, withAttributes: [
                        .font: font,
                        .strokeColor: UIColor.white.withAlphaComponent(0.95),
                        .strokeWidth: 17.5,
                        .paragraphStyle: para
                    ])
                    NSString(string: text).draw(in: rect, withAttributes: [
                        .font: font,
                        .strokeColor: UIColor.black,
                        .strokeWidth: 13.5,
                        .paragraphStyle: para
                    ])

                    NSString(string: text).draw(in: rect, withAttributes: [
                        .font: font,
                        .foregroundColor: fillColor,
                        .paragraphStyle: para
                    ])
                    cg.restoreGState()
                }

                // 5. Tiêu đề 3D 3 Màu tự động tách 2 dòng cân đối nếu mô tả dài (KHÔNG cắt chữ, KHÔNG tràn mép!)
                let maxAllowedW = size.width - 72.0
                func draw3DMultiColorLine(_ lineText: String, y: CGFloat, maxH: CGFloat, startSize: CGFloat, c1Fill: UIColor, c1Rim: UIColor, c2Fill: UIColor, c2Rim: UIColor) {
                    let lw = lineText.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                    var pt = startSize
                    var f = heavyItalicFont(pt)
                    while pt > 22.0 && NSString(string: lineText).size(withAttributes: [.font: f]).width > maxAllowedW {
                        pt -= 2.0
                        f = heavyItalicFont(pt)
                    }
                    if lw.count >= 2 {
                        let mid = max(1, lw.count / 2)
                        let p1 = lw[0..<mid].joined(separator: " ") + " "
                        let p2 = lw[mid...].joined(separator: " ")
                        let w1 = NSString(string: p1).size(withAttributes: [.font: f]).width
                        let w2 = NSString(string: p2).size(withAttributes: [.font: f]).width
                        let totalW = w1 + w2
                        let startX = max(24.0, (size.width - totalW) / 2.0)
                        draw3DNeonText(p1, in: CGRect(x: startX, y: y, width: w1 + 24, height: maxH), font: f, fillColor: c1Fill, neonRimColor: c1Rim, alignment: .left)
                        draw3DNeonText(p2, in: CGRect(x: startX + w1, y: y, width: w2 + 24, height: maxH), font: f, fillColor: c2Fill, neonRimColor: c2Rim, alignment: .left)
                    } else {
                        draw3DNeonText(lineText, in: CGRect(x: 28, y: y, width: size.width - 56, height: maxH), font: f, fillColor: c1Fill, neonRimColor: c1Rim, alignment: .center)
                    }
                }

                let testSingleW = NSString(string: displayHeadline).size(withAttributes: [.font: heavyItalicFont(52)]).width
                if testSingleW > maxAllowedW && words.count >= 4 {
                    let (line1, line2) = splitBalancedTwoLines(displayHeadline)
                    draw3DMultiColorLine(line1, y: 526, maxH: 88, startSize: 64, c1Fill: mood.textFill1, c1Rim: mood.textRim1, c2Fill: mood.textFill2, c2Rim: mood.textRim2)
                    draw3DMultiColorLine(line2, y: 608, maxH: 88, startSize: 64, c1Fill: mood.textFill2, c1Rim: mood.textRim2, c2Fill: mood.textFill3, c2Rim: mood.textRim3)
                } else if words.count >= 3 {
                    let c1 = max(1, Int((Double(words.count) * 0.38).rounded()))
                    let c2 = max(c1 + 1, min(words.count - 1, Int((Double(words.count) * 0.76).rounded())))
                    let seg1 = words[0..<c1].joined(separator: " ")
                    let seg2 = words[c1..<c2].joined(separator: " ")
                    let seg3 = words[c2...].joined(separator: " ")
                    let parts: [(text: String, fill: UIColor, rim: UIColor)] = [
                        (seg1 + " ", mood.textFill1, mood.textRim1),
                        (seg2 + " ", mood.textFill2, mood.textRim2),
                        (seg3, mood.textFill3, mood.textRim3)
                    ]
                    var pt: CGFloat = 88
                    var fittedFont = heavyItalicFont(pt)
                    var totalW = parts.reduce(CGFloat(0)) { $0 + NSString(string: $1.text).size(withAttributes: [.font: fittedFont]).width }
                    while pt > 24.0 && totalW > maxAllowedW {
                        pt -= 2.0
                        fittedFont = heavyItalicFont(pt)
                        totalW = parts.reduce(CGFloat(0)) { $0 + NSString(string: $1.text).size(withAttributes: [.font: fittedFont]).width }
                    }
                    var cursorX = max(24.0, (size.width - totalW) / 2.0)
                    for part in parts {
                        let w = NSString(string: part.text).size(withAttributes: [.font: fittedFont]).width + 20
                        draw3DNeonText(part.text, in: CGRect(x: cursorX, y: 556, width: w, height: 120), font: fittedFont, fillColor: part.fill, neonRimColor: part.rim, alignment: .left)
                        cursorX += w - 20
                    }
                } else {
                    draw3DMultiColorLine(displayHeadline, y: 556, maxH: 120, startSize: 88, c1Fill: mood.textFill2, c1Rim: mood.textRim1, c2Fill: mood.textFill3, c2Rim: mood.textRim3)
                }
            } else if isMangaMulti {
                // STYLE B: Manga Chia Khung + Multi-Color Rainbow Neon Glow (Gold -> Purple -> Red like TÔI "ĂN" LUÔN CẢ BỆNH NHÂN!)
                let fullHeadline = (split.top + " " + split.bottom)
                    .replacingOccurrences(of: brand.uppercased(), with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let words = fullHeadline.split(separator: " ").map(String.init)
                let displayHeadline = fullHeadline.isEmpty ? split.top : fullHeadline

                // Top-right crisp Episode pill
                drawViralText(
                    "TẬP \(epSpaced)",
                    in: CGRect(x: size.width - 360, y: 20, width: 332, height: 90),
                    font: heavyItalicFont(62),
                    fillColor: UIColor(red: 1.0, green: 0.94, blue: 0.25, alpha: 1.0),
                    strokeColor: .black,
                    strokeWidth: 14.0,
                    glowColor: UIColor(red: 1.0, green: 0.18, blue: 0.55, alpha: 1.0),
                    glowBlur: 22,
                    alignment: .right,
                    extraSlant: true
                )

                // Bottom HUGE 3-Color Neon Glow Headline (Vàng -> Tím -> Đỏ), tự tách 2 dòng cân đối khi mô tả dài!
                let maxAllowedW = size.width - 72.0
                let cGoldGlow = UIColor(red: 1.0, green: 0.88, blue: 0.05, alpha: 1.0)
                let cPurpleGlow = UIColor(red: 0.72, green: 0.15, blue: 1.0, alpha: 1.0)
                let cRedGlow = UIColor(red: 1.0, green: 0.08, blue: 0.12, alpha: 1.0)

                func drawMangaRainbowLine(_ lineText: String, y: CGFloat, maxH: CGFloat, startSize: CGFloat, g1: UIColor, g2: UIColor) {
                    let lw = lineText.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                    var pt = startSize
                    var f = heavyItalicFont(pt)
                    while pt > 22.0 && NSString(string: lineText).size(withAttributes: [.font: f]).width > maxAllowedW {
                        pt -= 2.0
                        f = heavyItalicFont(pt)
                    }
                    if lw.count >= 2 {
                        let mid = max(1, lw.count / 2)
                        let p1 = lw[0..<mid].joined(separator: " ") + " "
                        let p2 = lw[mid...].joined(separator: " ")
                        let w1 = NSString(string: p1).size(withAttributes: [.font: f]).width
                        let w2 = NSString(string: p2).size(withAttributes: [.font: f]).width
                        let startX = max(24.0, (size.width - (w1 + w2)) / 2.0)
                        drawViralText(p1, in: CGRect(x: startX, y: y, width: w1 + 28, height: maxH), font: f, fillColor: .white, strokeColor: .black, strokeWidth: 15.0, glowColor: g1, glowBlur: 26, alignment: .left, extraSlant: true, singleLine: true)
                        drawViralText(p2, in: CGRect(x: startX + w1, y: y, width: w2 + 28, height: maxH), font: f, fillColor: .white, strokeColor: .black, strokeWidth: 15.0, glowColor: g2, glowBlur: 26, alignment: .left, extraSlant: true, singleLine: true)
                    } else {
                        drawViralText(lineText, in: CGRect(x: 24, y: y, width: size.width - 48, height: maxH), font: f, fillColor: .white, strokeColor: .black, strokeWidth: 15.0, glowColor: g1, glowBlur: 26, alignment: .center, extraSlant: true, singleLine: true)
                    }
                }

                let testW = NSString(string: displayHeadline).size(withAttributes: [.font: heavyItalicFont(52)]).width
                if testW > maxAllowedW && words.count >= 4 {
                    let (line1, line2) = splitBalancedTwoLines(displayHeadline)
                    drawMangaRainbowLine(line1, y: 534, maxH: 84, startSize: 64, g1: cGoldGlow, g2: cPurpleGlow)
                    drawMangaRainbowLine(line2, y: 616, maxH: 84, startSize: 64, g1: cPurpleGlow, g2: cRedGlow)
                } else if words.count >= 3 {
                    let c1 = max(1, words.count / 3)
                    let c2 = max(c1 + 1, (words.count * 2) / 3)
                    let seg1 = words[0..<c1].joined(separator: " ")
                    let seg2 = words[c1..<c2].joined(separator: " ")
                    let seg3 = words[c2...].joined(separator: " ")
                    let parts: [(String, UIColor)] = [
                        (seg1 + " ", cGoldGlow),
                        (seg2 + " ", cPurpleGlow),
                        (seg3, cRedGlow)
                    ]
                    var pt: CGFloat = 92
                    var fittedFont = heavyItalicFont(pt)
                    var totalW = parts.reduce(CGFloat(0)) { $0 + NSString(string: $1.0).size(withAttributes: [.font: fittedFont]).width }
                    while pt > 24.0 && totalW > maxAllowedW {
                        pt -= 2.0
                        fittedFont = heavyItalicFont(pt)
                        totalW = parts.reduce(CGFloat(0)) { $0 + NSString(string: $1.0).size(withAttributes: [.font: fittedFont]).width }
                    }
                    var cursorX = max(24.0, (size.width - totalW) / 2.0)
                    for (txt, gCol) in parts {
                        let w = NSString(string: txt).size(withAttributes: [.font: fittedFont]).width + 26
                        drawViralText(txt, in: CGRect(x: cursorX, y: 562, width: w, height: 138), font: fittedFont, fillColor: .white, strokeColor: .black, strokeWidth: 16.0, glowColor: gCol, glowBlur: 28, alignment: .left, extraSlant: true, singleLine: true)
                        cursorX += w - 26
                    }
                } else {
                    drawViralText(displayHeadline, in: CGRect(x: 24, y: 562, width: size.width - 48, height: 145), font: heavyItalicFont(88), fillColor: .white, strokeColor: .black, strokeWidth: 16.0, glowColor: cPurpleGlow, glowBlur: 30, alignment: .center, extraSlant: true)
                }
            } else if isViralBrush {
                // STYLE F: Viral Brush Đỏ-Vàng (Nhãn xanh lá góc trên-trái + Polaroid góc phải + 2 dòng cọ quẹt đỏ rực: Trắng & Vàng)
                // 1. Nhãn góc trên-trái: FULL VERSION (hoặc TẬP ...) màu xanh lá nổi bật
                let epClean = epSpaced.trimmingCharacters(in: .whitespacesAndNewlines)
                let topBadgeLabel: String = {
                    let up = epClean.uppercased()
                    if up.isEmpty || up == "FULL" || up == "FULL VERSION" || up == "TRỌN BỘ" {
                        return "FULL VERSION"
                    }
                    return "TẬP \(epClean)"
                }()
                let badgeFont = heavyCondensedFont(48, italic: true)
                let badgeTextW = NSString(string: topBadgeLabel).size(withAttributes: [.font: badgeFont]).width
                let badgeW = min(440, max(260, badgeTextW + 52))
                let badgeRect = CGRect(x: 20, y: 18, width: badgeW, height: 68)

                cg.saveGState()
                cg.translateBy(x: badgeRect.midX, y: badgeRect.midY)
                cg.rotate(by: -4.2 * .pi / 180.0)
                let br = CGRect(x: -badgeRect.width / 2, y: -badgeRect.height / 2, width: badgeRect.width, height: badgeRect.height)
                let greenBrush = UIBezierPath()
                greenBrush.move(to: CGPoint(x: br.minX + 6, y: br.minY + 4))
                greenBrush.addLine(to: CGPoint(x: br.maxX - 4, y: br.minY))
                greenBrush.addLine(to: CGPoint(x: br.maxX + 6, y: br.midY - 6))
                greenBrush.addLine(to: CGPoint(x: br.maxX - 8, y: br.midY + 6))
                greenBrush.addLine(to: CGPoint(x: br.maxX - 2, y: br.maxY - 2))
                greenBrush.addLine(to: CGPoint(x: br.minX - 4, y: br.maxY + 2))
                greenBrush.addLine(to: CGPoint(x: br.minX + 8, y: br.midY + 4))
                greenBrush.addLine(to: CGPoint(x: br.minX - 6, y: br.midY - 8))
                greenBrush.close()
                cg.setShadow(offset: CGSize(width: 0, height: 4), blur: 16, color: UIColor(red: 0.25, green: 0.95, blue: 0.08, alpha: 0.9).cgColor)
                UIColor(red: 0.32, green: 0.88, blue: 0.06, alpha: 1.0).setFill()
                greenBrush.fill()
                cg.setShadow(offset: .zero, blur: 0, color: nil)
                UIColor.black.setStroke()
                greenBrush.lineWidth = 4.0
                greenBrush.stroke()
                cg.restoreGState()

                cg.saveGState()
                cg.translateBy(x: badgeRect.midX, y: badgeRect.midY)
                cg.rotate(by: -4.2 * .pi / 180.0)
                let localBadgeTextRect = CGRect(x: -badgeRect.width / 2 + 8, y: -badgeRect.height / 2 + 2, width: badgeRect.width - 16, height: badgeRect.height - 4)
                drawViralText(
                    topBadgeLabel,
                    in: localBadgeTextRect,
                    font: badgeFont,
                    fillColor: .white,
                    strokeColor: .black,
                    strokeWidth: 11.0,
                    glowColor: UIColor(red: 0.10, green: 0.45, blue: 0.0, alpha: 0.9),
                    glowBlur: 6,
                    alignment: .center,
                    extraSlant: false,
                    singleLine: true
                )
                cg.restoreGState()

                // 2. Helper vẽ vệt cọ quẹt màu đỏ rực (jagged red brush stroke) phía sau từng dòng chữ
                func drawRedBrushStroke(in bRect: CGRect) {
                    cg.saveGState()
                    let path = UIBezierPath()
                    let l = bRect.minX
                    let r = bRect.maxX
                    let t = bRect.minY
                    let b = bRect.maxY
                    let h = bRect.height
                    // Top jagged edge
                    path.move(to: CGPoint(x: l + 16, y: t + 4))
                    path.addLine(to: CGPoint(x: l + 80, y: t))
                    path.addLine(to: CGPoint(x: r - 70, y: t + 2))
                    path.addLine(to: CGPoint(x: r - 12, y: t + 5))
                    // Right spiky paint bristles
                    path.addLine(to: CGPoint(x: r + 18, y: t + h * 0.20))
                    path.addLine(to: CGPoint(x: r - 4, y: t + h * 0.34))
                    path.addLine(to: CGPoint(x: r + 26, y: t + h * 0.50))
                    path.addLine(to: CGPoint(x: r - 2, y: t + h * 0.68))
                    path.addLine(to: CGPoint(x: r + 16, y: t + h * 0.84))
                    path.addLine(to: CGPoint(x: r - 14, y: b - 3))
                    // Bottom edge
                    path.addLine(to: CGPoint(x: r - 90, y: b))
                    path.addLine(to: CGPoint(x: l + 75, y: b - 2))
                    path.addLine(to: CGPoint(x: l + 12, y: b - 4))
                    // Left spiky paint bristles
                    path.addLine(to: CGPoint(x: l - 18, y: t + h * 0.82))
                    path.addLine(to: CGPoint(x: l + 4, y: t + h * 0.66))
                    path.addLine(to: CGPoint(x: l - 24, y: t + h * 0.48))
                    path.addLine(to: CGPoint(x: l + 2, y: t + h * 0.32))
                    path.addLine(to: CGPoint(x: l - 16, y: t + h * 0.16))
                    path.close()

                    cg.setShadow(offset: CGSize(width: 0, height: 6), blur: 18, color: UIColor.black.withAlphaComponent(0.85).cgColor)
                    UIColor(red: 0.88, green: 0.04, blue: 0.08, alpha: 0.96).setFill()
                    path.fill()
                    // Inner brighter crimson highlight slash
                    cg.setShadow(offset: .zero, blur: 0, color: nil)
                    let innerSlash = UIBezierPath(roundedRect: bRect.insetBy(dx: 14, dy: 12), cornerRadius: 8)
                    UIColor(red: 0.96, green: 0.10, blue: 0.12, alpha: 0.55).setFill()
                    innerSlash.fill()
                    cg.restoreGState()
                }

                // 3. Tiêu đề 2 dòng đáy ảnh (giữ nguyên hoa/thường dễ đọc, tự co chữ vừa khít 100%)
                let rawTitle = headline.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanTitle = rawTitle.isEmpty ? (split.top + " " + split.bottom) : rawTitle
                let (bLine1, bLine2) = splitBalancedTwoLines(cleanTitle)
                let maxLineW = size.width - 76.0

                func fittedBrushLine(_ txt: String, maxStartPt: CGFloat) -> (font: UIFont, width: CGFloat) {
                    var pt = maxStartPt
                    var f = heavyCondensedFont(pt, italic: false)
                    while pt > 24.0 && NSString(string: txt).size(withAttributes: [.font: f]).width > maxLineW {
                        pt -= 2.0
                        f = heavyCondensedFont(pt, italic: false)
                    }
                    let w = min(maxLineW, NSString(string: txt).size(withAttributes: [.font: f]).width)
                    return (f, w)
                }

                if !bLine2.isEmpty {
                    let (f1, w1) = fittedBrushLine(bLine1, maxStartPt: 76)
                    let (f2, w2) = fittedBrushLine(bLine2, maxStartPt: 76)
                    // Match visual weight slightly so lines look balanced
                    let unifiedPt = min(f1.pointSize, f2.pointSize + 6.0)
                    let finalF1 = heavyCondensedFont(unifiedPt, italic: false)
                    let finalF2 = heavyCondensedFont(min(f2.pointSize, unifiedPt), italic: false)
                    let finalW1 = min(maxLineW, NSString(string: bLine1).size(withAttributes: [.font: finalF1]).width)
                    let finalW2 = min(maxLineW, NSString(string: bLine2).size(withAttributes: [.font: finalF2]).width)

                    let brush1W = min(size.width - 44.0, finalW1 + 78.0)
                    let brush2W = min(size.width - 44.0, finalW2 + 78.0)
                    let row1Y: CGFloat = 524
                    let row2Y: CGFloat = 614
                    let rowH: CGFloat = 86

                    drawRedBrushStroke(in: CGRect(x: (size.width - brush1W) / 2.0, y: row1Y + 4, width: brush1W, height: rowH - 8))
                    drawRedBrushStroke(in: CGRect(x: (size.width - brush2W) / 2.0, y: row2Y + 4, width: brush2W, height: rowH - 8))

                    // Dòng 1: Chữ trắng viền đen sắc nét
                    drawViralText(
                        bLine1,
                        in: CGRect(x: 34, y: row1Y, width: size.width - 68, height: rowH),
                        font: finalF1,
                        fillColor: .white,
                        strokeColor: .black,
                        strokeWidth: 15.0,
                        glowColor: UIColor.black.withAlphaComponent(0.9),
                        glowBlur: 8,
                        alignment: .center,
                        extraSlant: false,
                        singleLine: true
                    )
                    // Dòng 2: Chữ vàng rực viền đen sắc nét
                    drawViralText(
                        bLine2,
                        in: CGRect(x: 34, y: row2Y, width: size.width - 68, height: rowH),
                        font: finalF2,
                        fillColor: UIColor(red: 1.0, green: 0.90, blue: 0.08, alpha: 1.0),
                        strokeColor: .black,
                        strokeWidth: 15.0,
                        glowColor: UIColor.black.withAlphaComponent(0.9),
                        glowBlur: 8,
                        alignment: .center,
                        extraSlant: false,
                        singleLine: true
                    )
                } else {
                    let (f1, w1) = fittedBrushLine(bLine1, maxStartPt: 86)
                    let brushW = min(size.width - 44.0, w1 + 88.0)
                    drawRedBrushStroke(in: CGRect(x: (size.width - brushW) / 2.0, y: 586, width: brushW, height: 96))
                    drawViralText(
                        bLine1,
                        in: CGRect(x: 34, y: 580, width: size.width - 68, height: 108),
                        font: f1,
                        fillColor: UIColor(red: 1.0, green: 0.90, blue: 0.08, alpha: 1.0),
                        strokeColor: .black,
                        strokeWidth: 16.0,
                        glowColor: UIColor.black.withAlphaComponent(0.9),
                        glowBlur: 10,
                        alignment: .center,
                        extraSlant: false,
                        singleLine: true
                    )
                }
            } else if isEmerald {
                // STYLE C: Xanh Ngọc Huyền Ảo (Sơn Hải / Huyền Huyễn)
                let greenTint = [UIColor(red: 0.02, green: 0.34, blue: 0.12, alpha: 0.32).cgColor, UIColor.clear.cgColor] as CFArray
                if let gTint = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: greenTint, locations: [0.0, 0.52]) {
                    cg.drawLinearGradient(gTint, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: 0, y: 0), options: [])
                }

                let fullTop = "\(split.top) - \(split.bottom)"
                var topFontSize: CGFloat = 82
                if fullTop.count > 24 { topFontSize = 66 }
                if fullTop.count > 34 { topFontSize = 54 }
                drawViralText(
                    fullTop,
                    in: CGRect(x: 28, y: 20, width: size.width - 56, height: 150),
                    font: heavyItalicFont(topFontSize),
                    fillColor: UIColor(red: 0.56, green: 1.0, blue: 0.24, alpha: 1.0),
                    strokeColor: .black,
                    strokeWidth: 15.0,
                    glowColor: UIColor(red: 0.15, green: 1.0, blue: 0.28, alpha: 1.0),
                    glowBlur: 24,
                    alignment: .center,
                    extraSlant: true
                )

                drawViralText(
                    "TỔNG HỢP",
                    in: CGRect(x: 48, y: 495, width: 420, height: 60),
                    font: heavyItalicFont(44),
                    fillColor: .white,
                    strokeColor: .black,
                    strokeWidth: 11.0,
                    glowColor: .black,
                    glowBlur: 10,
                    alignment: .left
                )

                drawViralText(
                    epSpaced,
                    in: CGRect(x: 44, y: 540, width: 640, height: 130),
                    font: heavyItalicFont(106),
                    fillColor: UIColor(red: 0.56, green: 1.0, blue: 0.24, alpha: 1.0),
                    strokeColor: .black,
                    strokeWidth: 16.0,
                    glowColor: UIColor(red: 0.15, green: 1.0, blue: 0.20, alpha: 1.0),
                    glowBlur: 24,
                    alignment: .left,
                    extraSlant: true
                )

                let brandFont = UIFont.systemFont(ofSize: 30, weight: .bold)
                drawViralText(
                    "── \(brand.lowercased()) ──",
                    in: CGRect(x: 48, y: 662, width: 520, height: 42),
                    font: brandFont,
                    fillColor: UIColor(white: 0.96, alpha: 0.96),
                    strokeColor: .black,
                    strokeWidth: 7.0,
                    glowColor: .black,
                    glowBlur: 5,
                    alignment: .left
                )
            } else if isGolden {
                // STYLE D: Vàng Lửa Kịch Tính (Hành Động / Bá Đạo)
                var topSize: CGFloat = 92
                if split.top.count > 16 { topSize = 76 }
                if split.top.count > 24 { topSize = 62 }
                drawViralText(
                    split.top,
                    in: CGRect(x: 28, y: 18, width: size.width - 56, height: 145),
                    font: heavyItalicFont(topSize),
                    fillColor: UIColor(red: 1.0, green: 0.90, blue: 0.20, alpha: 1.0),
                    strokeColor: .black,
                    strokeWidth: 16.0,
                    glowColor: UIColor(red: 1.0, green: 0.42, blue: 0.0, alpha: 1.0),
                    glowBlur: 26,
                    alignment: .center,
                    extraSlant: true
                )

                drawViralText(
                    "TẬP \(epSpaced)",
                    in: CGRect(x: size.width - 420, y: 310, width: 390, height: 120),
                    font: heavyItalicFont(82),
                    fillColor: .white,
                    strokeColor: .black,
                    strokeWidth: 15.0,
                    glowColor: UIColor.orange,
                    glowBlur: 22,
                    alignment: .right,
                    extraSlant: true
                )

                var botSize: CGFloat = 92
                if split.bottom.count > 14 { botSize = 74 }
                if split.bottom.count > 22 { botSize = 58 }
                drawViralText(
                    split.bottom,
                    in: CGRect(x: 28, y: 576, width: size.width - 56, height: 132),
                    font: heavyItalicFont(botSize),
                    fillColor: .white,
                    strokeColor: .black,
                    strokeWidth: 16.0,
                    glowColor: UIColor(red: 1.0, green: 0.30, blue: 0.0, alpha: 1.0),
                    glowBlur: 26,
                    alignment: .center,
                    extraSlant: true
                )
            } else {
                // STYLE E: Đỏ Hồng Viral (Sinh Tồn / Kinh Dị)
                var topSize: CGFloat = 94
                if split.top.count > 16 { topSize = 78 }
                if split.top.count > 24 { topSize = 62 }
                drawViralText(
                    split.top,
                    in: CGRect(x: 28, y: 18, width: size.width - 56, height: 150),
                    font: heavyItalicFont(topSize),
                    fillColor: .white,
                    strokeColor: .black,
                    strokeWidth: 16.0,
                    glowColor: UIColor(red: 1.0, green: 0.08, blue: 0.12, alpha: 1.0),
                    glowBlur: 26,
                    alignment: .center,
                    extraSlant: true
                )

                drawViralText(
                    epSpaced,
                    in: CGRect(x: size.width - 360, y: 310, width: 330, height: 120),
                    font: heavyItalicFont(84),
                    fillColor: .white,
                    strokeColor: .black,
                    strokeWidth: 15.0,
                    glowColor: UIColor(red: 1.0, green: 0.25, blue: 0.65, alpha: 1.0),
                    glowBlur: 22,
                    alignment: .right,
                    extraSlant: true
                )

                var botSize: CGFloat = 94
                if split.bottom.count > 14 { botSize = 76 }
                if split.bottom.count > 22 { botSize = 60 }
                drawViralText(
                    split.bottom,
                    in: CGRect(x: 28, y: 576, width: size.width - 56, height: 132),
                    font: heavyItalicFont(botSize),
                    fillColor: .white,
                    strokeColor: .black,
                    strokeWidth: 16.0,
                    glowColor: UIColor(red: 0.98, green: 0.15, blue: 0.60, alpha: 1.0),
                    glowBlur: 26,
                    alignment: .center,
                    extraSlant: true
                )
            }
        }

        var finalThumbImg = thumbImg
        var usedAI = cfUsedAI
        var aiStatusMsg: String? = cfStatusMsg

        if shouldRunAI && !cfUsedAI && cleanCFToken.isEmpty {
            let cleanKey = cleanGeminiKey
            if cleanKey.isEmpty {
                aiStatusMsg = "⚠️ Chưa nhập Cloudflare API Token (hoặc Gemini Key) trong Cài Đặt — đang dùng ảnh thường."
            } else {
                let effectivePrompt = aiPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "chỉnh ảnh 4k, đổi phông chữ và màu để làm nổi bật, tỷ lệ 16:9"
                    : aiPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                let (aiImg, errMsg) = await Self.enhanceThumbnailWithGeminiAI(
                    draftThumbnail: thumbImg,
                    topText: split.top,
                    bottomText: split.bottom,
                    episodeText: epSpaced,
                    userPrompt: effectivePrompt,
                    apiKey: cleanKey
                )
                if let aiImg {
                    // Normalize Gemini's finished 16:9 artwork cleanly to 1280x720 (no plain text drawn on top!)
                    let normFmt = UIGraphicsImageRendererFormat()
                    normFmt.scale = 1
                    let targetSz = CGSize(width: 1280, height: 720)
                    let s = max(targetSz.width / max(1, aiImg.size.width), targetSz.height / max(1, aiImg.size.height))
                    let dw = aiImg.size.width * s
                    let dh = aiImg.size.height * s
                    finalThumbImg = UIGraphicsImageRenderer(size: targetSz, format: normFmt).image { _ in
                        aiImg.draw(in: CGRect(x: (targetSz.width - dw) / 2, y: (targetSz.height - dh) / 2, width: dw, height: dh))
                    }
                    usedAI = true
                    aiStatusMsg = "✨ Đã tạo ảnh bìa 4K 16:9 bằng Gemini AI!"
                } else {
                    aiStatusMsg = "⚠️ Gemini AI chưa tạo được (\(errMsg ?? "lỗi kết nối")) — đang dùng ảnh thường."
                }
            }
        }

        guard let jpegData = finalThumbImg.jpegData(compressionQuality: 0.93) else {
            return ThumbnailGenerationResult(url: nil, usedAI: false, statusMessage: "Không thể nén ảnh bìa JPEG.")
        }
        do {
            try jpegData.write(to: outputURL, options: .atomic)
            let finalStatus = aiStatusMsg ?? (isNeonAnime3D ? "✨ Tự phối Neon 3D theo ảnh: \(adaptiveNeonMood.displayName)" : nil)
            return ThumbnailGenerationResult(url: outputURL, usedAI: usedAI, statusMessage: finalStatus)
        } catch {
            return ThumbnailGenerationResult(url: nil, usedAI: false, statusMessage: error.localizedDescription)
        }
    }

    // MARK: - Cloudflare Workers AI Image Generator (10,000 Neurons/day Free)
    nonisolated static func resolveCloudflareAccountID(token: String) async -> (accountID: String?, error: String?) {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty, let url = URL(string: "https://api.cloudflare.com/client/v4/accounts?per_page=5") else {
            return (nil, "Token trống")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.setValue("Bearer \(cleanToken)", forHTTPHeaderField: "Authorization")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = json["result"] as? [[String: Any]],
               let firstID = list.first?["id"] as? String, !firstID.isEmpty {
                UserDefaults.standard.set(firstID, forKey: "cf_cached_account_id_v1")
                return (firstID, nil)
            }
            if let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let errs = j["errors"] as? [[String: Any]],
               let msg = errs.first?["message"] as? String {
                return (nil, "HTTP \(code): \(String(msg.prefix(80)))")
            }
            return (nil, "HTTP \(code)")
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    nonisolated static func verifyCloudflareToken(token: String, manualAccountID: String) async -> (ok: Bool, accountID: String?, message: String) {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanManualID = manualAccountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else {
            return (false, nil, "Vui lòng dán Cloudflare API Token (cfut_...) trước.")
        }
        var tokenVerified = false
        if let verifyURL = URL(string: "https://api.cloudflare.com/client/v4/user/tokens/verify") {
            var req = URLRequest(url: verifyURL)
            req.httpMethod = "GET"
            req.timeoutInterval = 12
            req.setValue("Bearer \(cleanToken)", forHTTPHeaderField: "Authorization")
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ok = json["success"] as? Bool, ok {
                tokenVerified = true
            }
        }
        if !cleanManualID.isEmpty {
            UserDefaults.standard.set(cleanManualID, forKey: "cf_cached_account_id_v1")
            return (true, cleanManualID, tokenVerified
                    ? "✅ Token Cloudflare hợp lệ! Sẵn sàng tạo ảnh bìa AI (FLUX.1 Schnell / Lucid Origin)."
                    : "✅ Đã lưu Token & Account ID Cloudflare! Bấm tạo ảnh AI để dùng ngay.")
        }
        let (foundID, err) = await resolveCloudflareAccountID(token: cleanToken)
        if let foundID, !foundID.isEmpty {
            return (true, foundID, "✅ Đã kết nối Cloudflare! Tự nhận Account ID: \(foundID.prefix(8))•••")
        }
        if tokenVerified {
            return (false, nil, "⚠️ Token hợp lệ nhưng thiếu quyền đọc Account ID — hãy dán thêm Cloudflare Account ID vào ô bên dưới.")
        }
        return (false, nil, "❌ Không xác thực được Token Cloudflare (\(err ?? "kiểm tra lại token")).")
    }

    /// Cloudflare Workers AI Image-to-Image (FLUX.2 Klein 9B / 4B / Dev via multipart/form-data):
    /// Sends the exact current thumbnail artwork as `input_image_0` so layout, characters, and comic panels
    /// stay 100% preserved while upgrading to 4K crisp anime lighting, colors, and detail!
    nonisolated private static func enhanceArtworkWithCloudflareImg2Img(
        inputArtwork: UIImage,
        userPrompt: String,
        moodDirective: String? = nil,
        token: String,
        accountID: String
    ) async -> (image: UIImage?, modelName: String, error: String?) {
        var resolvedAccountID = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedAccountID.isEmpty {
            if let cached = UserDefaults.standard.string(forKey: "cf_cached_account_id_v1"), !cached.isEmpty {
                resolvedAccountID = cached
            } else {
                let (foundID, err) = await resolveCloudflareAccountID(token: token)
                if let foundID, !foundID.isEmpty {
                    resolvedAccountID = foundID
                } else {
                    return (nil, "", "Thiếu Cloudflare Account ID (\(err ?? "hãy dán Account ID vào Cài Đặt"))")
                }
            }
        }

        // Resize input cleanly to 1024x576 (chuẩn 16:9, chỉ 4 tile 512x512 -> tiết kiệm tối đa Neurons, ~75-80 ảnh/ngày!)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        let resized = UIGraphicsImageRenderer(size: CGSize(width: 1024, height: 576), format: fmt).image { _ in
            inputArtwork.draw(in: CGRect(x: 0, y: 0, width: 1024, height: 576))
        }
        guard let imgJPEG = resized.jpegData(compressionQuality: 0.88) else {
            return (nil, "", "Không nén được ảnh gốc đầu vào")
        }

        let paletteClause = moodDirective ?? "vibrant neon blue (#087BFF), neon purple (#842BFF), neon pink (#FF35BC), and bright gold (#FFD21A) lighting palette with subtle anime rim lighting, drifting sakura petals, and light bokeh particles"
        let editPrompt = """
        Edit image 0 into a professional 16:9 4K UHD anime YouTube thumbnail while strictly preserving the exact main characters, faces, expressions, hairstyles, outfits, poses, comic panel layout, and anime art style from image 0. Completely remove all Chinese characters, subtitles, and speech-bubble text and naturally inpaint the background behind them. Enhance sharpness, clarity, contrast, brightness, and color saturation to crisp 4K anime illustration quality. Apply \(paletteClause) layered cleanly behind characters without ever obstructing faces. Output 16:9 widescreen, no invented text, no Chinese text, and no watermarks. User preference: \(userPrompt)
        """

        // FLUX.2 family natively supports multipart/form-data image editing (`input_image_0`) on Cloudflare Workers AI!
        // Ưu tiên FLUX.2 Klein 4B trước (rẻ hơn ~10x so với 9B, đủ ~75-80 ảnh/ngày miễn phí mà vẫn giữ nguyên cấu trúc)
        let models: [(id: String, shortName: String)] = [
            ("@cf/black-forest-labs/flux-2-klein-4b", "FLUX.2 Klein 4B"),
            ("@cf/black-forest-labs/flux-2-klein-9b", "FLUX.2 Klein 9B")
        ]

        var lastErr = "không nhận được ảnh từ Cloudflare"
        for m in models {
            guard let url = URL(string: "https://api.cloudflare.com/client/v4/accounts/\(resolvedAccountID)/ai/run/\(m.id)") else { continue }
            let boundary = "Boundary-\(UUID().uuidString)"
            var body = Data()

            func appendField(_ name: String, _ value: String) {
                body.append("--\(boundary)\r\n".data(using: .utf8)!)
                body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
                body.append("\(value)\r\n".data(using: .utf8)!)
            }

            appendField("prompt", editPrompt)
            appendField("width", "1024")
            appendField("height", "576")
            appendField("guidance", "3.5")

            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"input_image_0\"; filename=\"input.jpg\"\r\n".data(using: .utf8)!)
            body.append("Content-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
            body.append(imgJPEG)
            body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 55
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.httpBody = body

            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (200...299).contains(code) {
                    // Case A: JSON response {"result": {"image": "<base64>"}}
                    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let res = json["result"] as? [String: Any],
                       let imgB64 = res["image"] as? String,
                       let imgData = Data(base64Encoded: imgB64, options: .ignoreUnknownCharacters),
                       let uiImg = UIImage(data: imgData) {
                        return (uiImg, m.shortName, nil)
                    }
                    // Case B: Direct binary image response
                    if let uiImg = UIImage(data: data) {
                        return (uiImg, m.shortName, nil)
                    }
                    lastErr = "\(m.shortName) trả về dữ liệu không phải ảnh"
                } else {
                    if code == 429 {
                        return (nil, "", "Hết hạn mức 10.000 Neurons miễn phí hôm nay (tự nạp lại lúc 07:00 sáng)")
                    }
                    if let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let errs = j["errors"] as? [[String: Any]],
                       let msg = errs.first?["message"] as? String {
                        lastErr = "HTTP \(code): \(String(msg.prefix(90)))"
                    } else {
                        lastErr = "HTTP \(code)"
                    }
                }
            } catch {
                lastErr = error.localizedDescription
            }
        }
        return (nil, "", lastErr)
    }

    /// Real Gemini AI 4K 16:9 Thumbnail Designer: sends the composed draft thumbnail + exact user prompt
    /// ("chỉnh ảnh 4k, đổi phông chữ và màu để làm nổi bật, tỷ lệ 16:9") so Gemini redraws BOTH the artwork
    /// in ultra-sharp 4K anime quality AND transforms the Vietnamese typography/colors/glow dramatically!
    nonisolated private static func enhanceThumbnailWithGeminiAI(
        draftThumbnail: UIImage,
        topText: String,
        bottomText: String,
        episodeText: String,
        userPrompt: String,
        apiKey: String
    ) async -> (UIImage?, String?) {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        let resized = UIGraphicsImageRenderer(size: CGSize(width: 960, height: 540), format: fmt).image { _ in
            draftThumbnail.draw(in: CGRect(x: 0, y: 0, width: 960, height: 540))
        }
        guard let jpg = resized.jpegData(compressionQuality: 0.84) else {
            return (nil, "không nén được ảnh đầu vào")
        }
        let b64 = jpg.base64EncodedString()

        let fullPrompt = """
        \(userPrompt)

        Yêu cầu chi tiết để tạo ảnh bìa YouTube / TikTok anime 2D siêu nét 4K tỷ lệ 16:9:
        - Nâng cấp toàn bộ nhân vật và bối cảnh từ ảnh gốc lên độ nét 4K chuẩn minh họa anime/chibi chuyên nghiệp: nét vẽ sắc bén, ánh sáng điện ảnh (rim light), hiệu ứng hạt sáng lấp lánh, màu sắc rực rỡ, có chiều sâu, xóa sạch phụ đề mờ thừa nếu có.
        - Đổi phông chữ và phối màu chữ cực kỳ nổi bật, bắt mắt, phong cách bìa truyện/anime viral (chữ 3D hoặc chữ in đậm nghiêng nghệ thuật, viền đen dày sắc nét, hào quang phát sáng rực rỡ hòa hợp với tông màu ảnh).
        - Giữ CHÍNH XÁC 100% chính tả và dấu tiếng Việt của các dòng chữ sau (không viết sai dấu, không thêm chữ thừa):
          + Dòng trên: "\(topText)"
          + Dòng dưới: "\(bottomText)"
          + Số tập (bên phải): "\(episodeText)"
        - Bắt buộc xuất ảnh tỷ lệ ngang chuẩn 16:9 tràn viền, không viền đen.
        """

        let models = [
            "gemini-3.1-flash-image",
            "gemini-3.1-flash-lite-image",
            "gemini-2.5-flash-image",
            "gemini-3-pro-image"
        ]

        var lastError = "không nhận được ảnh từ Gemini"
        var bestMeaningfulError: String? = nil

        for model in models {
            let candidateURLs = GeminiEndpointRouter.generateContentURLs(model: model, apiKey: apiKey)
            for url in candidateURLs {

            // Try with imageConfig(aspectRatio: "16:9") first, fallback without imageConfig if model rejects it
            let configs: [[String: Any]] = [
                [
                    "responseModalities": ["TEXT", "IMAGE"],
                    "imageConfig": ["aspectRatio": "16:9"]
                ],
                [
                    "responseModalities": ["TEXT", "IMAGE"]
                ]
            ]

            for genCfg in configs {
                let body: [String: Any] = [
                    "contents": [[
                        "role": "user",
                        "parts": [
                            ["inlineData": ["mimeType": "image/jpeg", "data": b64]],
                            ["text": fullPrompt]
                        ]
                    ]],
                    "generationConfig": genCfg
                ]
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 45
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try? JSONSerialization.data(withJSONObject: body)

                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if (200...299).contains(code),
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let cands = json["candidates"] as? [[String: Any]],
                       let content = cands.first?["content"] as? [String: Any],
                       let parts = content["parts"] as? [[String: Any]] {
                        for p in parts {
                            let inline = (p["inlineData"] as? [String: Any]) ?? (p["inline_data"] as? [String: Any])
                            if let imgB64 = inline?["data"] as? String,
                               let imgData = Data(base64Encoded: imgB64, options: .ignoreUnknownCharacters),
                               let outUI = UIImage(data: imgData) {
                                return (outUI, nil)
                            }
                        }
                        lastError = "\(model) trả về không có ảnh"
                        break
                    } else {
                        let rawErr = String(data: data, encoding: .utf8) ?? "HTTP \(code)"
                        if let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                           let eObj = j["error"] as? [String: Any],
                           let msg = eObj["message"] as? String {
                            lastError = "HTTP \(code): \(String(msg.prefix(90)))"
                        } else {
                            lastError = "HTTP \(code)"
                        }
                        if code == 429 {
                            bestMeaningfulError = "HTTP 429: Key hết hạn mức tạo ảnh miễn phí (cần bật Billing trên Google Cloud/AI Studio)."
                        } else if code != 404 && bestMeaningfulError == nil {
                            bestMeaningfulError = lastError
                        }
                        // Only retry without imageConfig if it was a 400 mentioning imageConfig/aspectRatio
                        if code == 400 && (rawErr.lowercased().contains("imageconfig") || rawErr.lowercased().contains("aspect")) {
                            continue
                        }
                        break
                    }
                } catch {
                    lastError = error.localizedDescription
                    break
                }
            }
            }
        }
        return (nil, bestMeaningfulError ?? lastError)
    }

    nonisolated private static let sharedThumbCIContext = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: false])

    nonisolated private static func scoreThumbnailFrame(_ cgImage: CGImage) -> Double {
        let ci = CIImage(cgImage: cgImage)
        let extent = ci.extent
        let ctx = sharedThumbCIContext
        guard let avgFilter = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: ci,
            kCIInputExtentKey: CIVector(cgRect: extent)
        ]), let out = avgFilter.outputImage else { return 0.5 }
        var bitmap = [UInt8](repeating: 0, count: 4)
        ctx.render(out, toBitmap: &bitmap, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        let r = Double(bitmap[0]) / 255.0
        let g = Double(bitmap[1]) / 255.0
        let b = Double(bitmap[2]) / 255.0
        let luma = 0.299 * r + 0.587 * g + 0.114 * b
        let colorfulness = max(r, g, b) - min(r, g, b)
        let lumaScore = 1.0 - abs(luma - 0.52) * 1.8
        return max(0.0, lumaScore) + colorfulness * 1.4
    }

    /// On-Device AI-Sharp Pipeline: Unsharp Mask + Shadow Lift + Vibrance + Anime Bloom
    nonisolated private static func enhanceFrameAISharp(_ cgImage: CGImage) -> CGImage? {
        var img = CIImage(cgImage: cgImage)
        let extent = img.extent

        if let shadow = CIFilter(name: "CIHighlightShadowAdjust") {
            shadow.setValue(img, forKey: kCIInputImageKey)
            shadow.setValue(0.32, forKey: "inputShadowAmount")
            shadow.setValue(0.92, forKey: "inputHighlightAmount")
            if let o = shadow.outputImage { img = o }
        }
        if let vib = CIFilter(name: "CIVibrance") {
            vib.setValue(img, forKey: kCIInputImageKey)
            vib.setValue(0.45, forKey: "inputAmount")
            if let o = vib.outputImage { img = o }
        }
        if let color = CIFilter(name: "CIColorControls") {
            color.setValue(img, forKey: kCIInputImageKey)
            color.setValue(1.24, forKey: kCIInputSaturationKey)
            color.setValue(1.13, forKey: kCIInputContrastKey)
            color.setValue(0.03, forKey: kCIInputBrightnessKey)
            if let o = color.outputImage { img = o }
        }
        if let sharp = CIFilter(name: "CIUnsharpMask") {
            sharp.setValue(img, forKey: kCIInputImageKey)
            sharp.setValue(2.2, forKey: kCIInputRadiusKey)
            sharp.setValue(0.85, forKey: kCIInputIntensityKey)
            if let o = sharp.outputImage { img = o }
        }
        if let bloom = CIFilter(name: "CIBloom") {
            bloom.setValue(img, forKey: kCIInputImageKey)
            bloom.setValue(6.0, forKey: kCIInputRadiusKey)
            bloom.setValue(0.16, forKey: kCIInputIntensityKey)
            if let o = bloom.outputImage { img = o.cropped(to: extent) }
        }
        return sharedThumbCIContext.createCGImage(img, from: extent)
    }

    /// 5 phong cách Neon Anime 3D tự động chọn theo màu sắc & độ sáng của từng khung hình ảnh
    private enum NeonAnimeMood: CaseIterable, Sendable {
        case sakuraRomantic   // Tông sáng/hồng/pastel: Xanh #087BFF + Tím #842BFF + Hồng #FF35BC + Hoa anh đào & Tim
        case infernoAction    // Tông đỏ/cam/chiến đấu: Đỏ rực #FF2A3C + Cam lửa #FF7A00 + Vàng #FFD21A + Tàn lửa & Tia tốc độ
        case cyberMidnight    // Tông tối/đêm/xanh lạnh: Cyan điện #00E5FF + Xanh #087BFF + Tím #A020F0 + Khung HUD Cyberpunk
        case emeraldFantasy   // Tông xanh lá/thiên nhiên/phép thuật: Ngọc lục bảo #00E676 + Aqua #00C8FF + Vòng ma thuật
        case goldenDrama      // Tông vàng rực/nắng ấm/kịch tính: Vàng kim #FFD21A + Hồng san hô #FF4081 + Tím hoàng gia #7C4DFF

        var displayName: String {
            switch self {
            case .sakuraRomantic: return "Sakura Neon Hồng–Xanh"
            case .infernoAction:  return "Chiến Đấu Lửa Đỏ–Vàng"
            case .cyberMidnight:  return "Cyberpunk Đêm Xanh–Tím"
            case .emeraldFantasy: return "Phép Thuật Ngọc Lục Bảo"
            case .goldenDrama:    return "Hoàng Hôn Vàng–Hồng"
            }
        }

        var primaryEdge: UIColor {
            switch self {
            case .sakuraRomantic: return UIColor(red: 0.031, green: 0.482, blue: 1.0, alpha: 1.0)
            case .infernoAction:  return UIColor(red: 1.0, green: 0.165, blue: 0.235, alpha: 1.0)
            case .cyberMidnight:  return UIColor(red: 0.0, green: 0.898, blue: 1.0, alpha: 1.0)
            case .emeraldFantasy: return UIColor(red: 0.0, green: 0.902, blue: 0.463, alpha: 1.0)
            case .goldenDrama:    return UIColor(red: 1.0, green: 0.824, blue: 0.102, alpha: 1.0)
            }
        }

        var secondaryEdge: UIColor {
            switch self {
            case .sakuraRomantic: return UIColor(red: 0.518, green: 0.169, blue: 1.0, alpha: 1.0)
            case .infernoAction:  return UIColor(red: 1.0, green: 0.478, blue: 0.0, alpha: 1.0)
            case .cyberMidnight:  return UIColor(red: 0.627, green: 0.125, blue: 0.941, alpha: 1.0)
            case .emeraldFantasy: return UIColor(red: 0.0, green: 0.784, blue: 1.0, alpha: 1.0)
            case .goldenDrama:    return UIColor(red: 0.486, green: 0.302, blue: 1.0, alpha: 1.0)
            }
        }

        var accentColor: UIColor {
            switch self {
            case .sakuraRomantic: return UIColor(red: 1.0, green: 0.208, blue: 0.737, alpha: 1.0)
            case .infernoAction:  return UIColor(red: 1.0, green: 0.824, blue: 0.102, alpha: 1.0)
            case .cyberMidnight:  return UIColor(red: 0.031, green: 0.482, blue: 1.0, alpha: 1.0)
            case .emeraldFantasy: return UIColor(red: 1.0, green: 0.824, blue: 0.102, alpha: 1.0)
            case .goldenDrama:    return UIColor(red: 1.0, green: 0.251, blue: 0.506, alpha: 1.0)
            }
        }

        var panelLeftGlow: UIColor { primaryEdge }
        var panelRightGlow: UIColor { secondaryEdge }

        var badgeFill: UIColor {
            switch self {
            case .sakuraRomantic: return UIColor(red: 0.92, green: 0.04, blue: 0.10, alpha: 0.96)
            case .infernoAction:  return UIColor(red: 0.80, green: 0.02, blue: 0.06, alpha: 0.97)
            case .cyberMidnight:  return UIColor(red: 0.07, green: 0.10, blue: 0.26, alpha: 0.94)
            case .emeraldFantasy: return UIColor(red: 0.04, green: 0.46, blue: 0.24, alpha: 0.96)
            case .goldenDrama:    return UIColor(red: 0.86, green: 0.10, blue: 0.34, alpha: 0.96)
            }
        }

        var textFill1: UIColor {
            switch self {
            case .sakuraRomantic: return .white
            case .infernoAction:  return UIColor(red: 1.0, green: 0.88, blue: 0.12, alpha: 1.0)
            case .cyberMidnight:  return UIColor(red: 0.35, green: 0.96, blue: 1.0, alpha: 1.0)
            case .emeraldFantasy: return .white
            case .goldenDrama:    return UIColor(red: 1.0, green: 0.88, blue: 0.14, alpha: 1.0)
            }
        }
        var textRim1: UIColor { primaryEdge }

        var textFill2: UIColor {
            switch self {
            case .sakuraRomantic: return UIColor(red: 1.0, green: 0.824, blue: 0.102, alpha: 1.0)
            case .infernoAction:  return .white
            case .cyberMidnight:  return .white
            case .emeraldFantasy: return UIColor(red: 1.0, green: 0.86, blue: 0.14, alpha: 1.0)
            case .goldenDrama:    return .white
            }
        }
        var textRim2: UIColor { secondaryEdge }

        var textFill3: UIColor {
            switch self {
            case .sakuraRomantic: return UIColor(red: 1.0, green: 0.208, blue: 0.737, alpha: 1.0)
            case .infernoAction:  return UIColor(red: 1.0, green: 0.30, blue: 0.22, alpha: 1.0)
            case .cyberMidnight:  return UIColor(red: 0.82, green: 0.45, blue: 1.0, alpha: 1.0)
            case .emeraldFantasy: return UIColor(red: 0.25, green: 1.0, blue: 0.62, alpha: 1.0)
            case .goldenDrama:    return UIColor(red: 1.0, green: 0.32, blue: 0.60, alpha: 1.0)
            }
        }
        var textRim3: UIColor { accentColor }

        var aiStyleDirective: String {
            switch self {
            case .sakuraRomantic:
                return "a vibrant neon blue (#087BFF), neon purple (#842BFF), neon pink (#FF35BC), and bright gold (#FFD21A) lighting palette with subtle anime rim lighting, drifting sakura petals, glowing pink accents, and soft light bokeh"
            case .infernoAction:
                return "an intense fiery anime action palette of crimson red (#FF2A3C), flame orange (#FF7A00), and bright gold (#FFD21A) with dramatic rim lighting, floating fire embers, and subtle dynamic energy aura"
            case .cyberMidnight:
                return "a sleek cyberpunk midnight palette of electric cyan (#00E5FF), deep neon blue (#087BFF), and violet (#A020F0) with crisp futuristic rim lighting, soft neon reflections, and glowing bokeh particles"
            case .emeraldFantasy:
                return "a luminous fantasy palette of emerald neon (#00E676), aqua cyan (#00C8FF), and warm gold (#FFD21A) with magical rim lighting, floating glowing mana fireflies, and subtle arcane light aura"
            case .goldenDrama:
                return "a dramatic golden sunset anime palette of solar gold (#FFD21A), coral pink (#FF4081), and royal purple (#7C4DFF) with warm sunbeam rim lighting, glowing lens-flare bokeh, and crisp sparkles"
            }
        }
    }

    /// Phân tích nhanh bảng màu & độ sáng thực tế của ảnh (32x18) để tự chọn phong cách Neon 3D hợp nhất
    nonisolated private static func detectNeonAnimeMood(for cgImage: CGImage, seed: Int) -> NeonAnimeMood {
        let w = 32
        let h = 18
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return .sakuraRomantic
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        let count = Double(w * h)
        var sumR = 0.0, sumG = 0.0, sumB = 0.0
        var darkCount = 0.0, greenCount = 0.0, fieryCount = 0.0, pinkCount = 0.0, goldCount = 0.0

        for idx in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[idx]) / 255.0
            let g = Double(pixels[idx + 1]) / 255.0
            let b = Double(pixels[idx + 2]) / 255.0
            sumR += r; sumG += g; sumB += b
            let luma = 0.299 * r + 0.587 * g + 0.114 * b
            if luma < 0.28 { darkCount += 1 }
            if g > r + 0.08 && g > b + 0.06 { greenCount += 1 }
            if r > 0.55 && r > g + 0.14 && r > b + 0.18 { fieryCount += 1 }
            if r > 0.55 && b > 0.45 && (r + b) * 0.5 > g + 0.10 { pinkCount += 1 }
            if r > 0.65 && g > 0.52 && b < 0.42 { goldCount += 1 }
        }

        let avgR = sumR / count
        let avgG = sumG / count
        let avgB = sumB / count
        let avgLuma = 0.299 * avgR + 0.587 * avgG + 0.114 * avgB
        let darkRatio = darkCount / count
        let greenRatio = greenCount / count
        let fieryRatio = fieryCount / count
        let pinkRatio = pinkCount / count
        let goldRatio = goldCount / count

        if greenRatio > 0.18 {
            return .emeraldFantasy
        }
        if darkRatio > 0.42 || (avgLuma < 0.36 && avgB >= avgR - 0.03) {
            return .cyberMidnight
        }
        if fieryRatio > 0.16 && pinkRatio < 0.14 {
            return .infernoAction
        }
        if goldRatio > 0.18 && avgLuma > 0.48 {
            return .goldenDrama
        }
        if pinkRatio > 0.12 {
            return .sakuraRomantic
        }

        let warmBias = (avgR - avgB)
        if warmBias > 0.08 {
            return (seed % 2 == 0) ? .goldenDrama : .infernoAction
        } else if warmBias < -0.05 {
            return (seed % 2 == 0) ? .cyberMidnight : .sakuraRomantic
        }
        let neutralPool: [NeonAnimeMood] = [.sakuraRomantic, .goldenDrama, .cyberMidnight, .emeraldFantasy, .infernoAction]
        return neutralPool[abs(seed) % neutralPool.count]
    }

    /// Cắt sạch dải phụ đề tiếng Trung ở mép dưới khung hình (Bước 2 quy trình thumbnail anime)
    nonisolated private static func cropBottomSubtitles(_ cgImage: CGImage, cropBottomFraction: CGFloat) -> CGImage {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 32, h > 32, cropBottomFraction > 0, cropBottomFraction < 0.35 else { return cgImage }
        let keepH = max(32, Int(CGFloat(h) * (1.0 - cropBottomFraction)))
        let cropRect = CGRect(x: 0, y: 0, width: w, height: keepH)
        return cgImage.cropping(to: cropRect) ?? cgImage
    }

    /// Tăng nét, độ sáng, tương phản, bão hòa & clarity chuẩn Bước 5 quy trình thumbnail anime 4K
    nonisolated private static func enhanceFrameNeonAnime4K(_ cgImage: CGImage) -> CGImage? {
        var img = CIImage(cgImage: cgImage)
        let extent = img.extent

        // Highlight -10, Shadow +12
        if let hs = CIFilter(name: "CIHighlightShadowAdjust") {
            hs.setValue(img, forKey: kCIInputImageKey)
            hs.setValue(0.90, forKey: "inputHighlightAmount")
            hs.setValue(0.14, forKey: "inputShadowAmount")
            if let o = hs.outputImage { img = o }
        }
        // Độ sáng +10, Tương phản +24, Bão hòa +22
        if let color = CIFilter(name: "CIColorControls") {
            color.setValue(img, forKey: kCIInputImageKey)
            color.setValue(0.05, forKey: kCIInputBrightnessKey)
            color.setValue(1.24, forKey: kCIInputContrastKey)
            color.setValue(1.22, forKey: kCIInputSaturationKey)
            if let o = color.outputImage { img = o }
        }
        // Vibrance mượt để màu da không cháy mà màu neon bật mạnh
        if let vib = CIFilter(name: "CIVibrance") {
            vib.setValue(img, forKey: kCIInputImageKey)
            vib.setValue(0.32, forKey: "inputAmount")
            if let o = vib.outputImage { img = o }
        }
        // Độ nét +35..+45 (Luminance Sharpen + Unsharp Mask Clarity)
        if let sharpLum = CIFilter(name: "CISharpenLuminance") {
            sharpLum.setValue(img, forKey: kCIInputImageKey)
            sharpLum.setValue(0.65, forKey: kCIInputSharpnessKey)
            if let o = sharpLum.outputImage { img = o }
        }
        if let unsharp = CIFilter(name: "CIUnsharpMask") {
            unsharp.setValue(img, forKey: kCIInputImageKey)
            unsharp.setValue(1.8, forKey: kCIInputRadiusKey)
            unsharp.setValue(0.75, forKey: kCIInputIntensityKey)
            if let o = unsharp.outputImage { img = o }
        }
        // Bloom anime nhẹ
        if let bloom = CIFilter(name: "CIBloom") {
            bloom.setValue(img, forKey: kCIInputImageKey)
            bloom.setValue(5.0, forKey: kCIInputRadiusKey)
            bloom.setValue(0.14, forKey: kCIInputIntensityKey)
            if let o = bloom.outputImage { img = o.cropped(to: extent) }
        }
        return sharedThumbCIContext.createCGImage(img, from: extent)
    }


    // MARK: - YouTube Shorts Auto-Highlight (30s, 9:16 Vertical, Auto Description & #Hashtags, AI Tag)

    /// Picks the most engaging 30-second window from the video using Gemini AI (if key available)
    /// with a smart local Vietnamese highlight keyword + dialogue-density scorer fallback.
    static func pickBestShortsStartTime(
        totalDuration: Double,
        segments: [SubtitleSegment],
        clipDuration: Double = 30.0,
        geminiAPIKey: String
    ) async -> (startTime: Double, excerpt: String) {
        let dur = max(1.0, totalDuration)
        guard dur > clipDuration + 2.0 else {
            let ex = segments.prefix(6)
                .map { $0.vietnameseText.isEmpty ? $0.sourceText : $0.vietnameseText }
                .joined(separator: " ")
            return (0.0, ex)
        }

        let minStart = min(max(4.0, dur * 0.06), max(0.0, dur - clipDuration - 1.0))
        let maxStart = max(minStart, dur - clipDuration - 2.0)

        func excerptAround(_ startSec: Double) -> String {
            let endSec = startSec + clipDuration
            let lines = segments.filter { $0.start >= startSec - 1.0 && $0.start <= endSec }
                .map { ($0.vietnameseText.isEmpty ? $0.sourceText : $0.vietnameseText).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return lines.prefix(10).joined(separator: " ")
        }

        // 1) Try Gemini AI to pinpoint the single most dramatic/hooky 30-second peak
        let cleanKey = geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanKey.isEmpty && !segments.isEmpty {
            let maxLines = 95
            let step = max(1, segments.count / maxLines)
            var sampled: [String] = []
            var idx = 0
            while idx < segments.count && sampled.count < maxLines {
                let seg = segments[idx]
                if seg.start >= minStart && seg.start <= maxStart {
                    let txt = (seg.vietnameseText.isEmpty ? seg.sourceText : seg.vietnameseText).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !txt.isEmpty {
                        sampled.append(String(format: "[%.0fs] %@", seg.start, String(txt.prefix(80))))
                    }
                }
                idx += step
            }
            if !sampled.isEmpty {
                let prompt = """
                Chọn ĐÚNG 1 mốc thời gian bắt đầu (giây) để cắt đoạn YouTube Shorts dài 30 giây HAY NHẤT, CAO TRÀO NHẤT, dễ giữ chân người xem nhất từ danh sách lời thoại sau (tổng thời lượng \(Int(dur)) giây, chọn trong khoảng \(Int(minStart))..\(Int(maxStart))).
                Chỉ trả về JSON thuần: {"startSec": 120}

                Lời thoại:
                \(sampled.joined(separator: "\n"))
                """
                let payload: [String: Any] = [
                    "contents": [["parts": [["text": prompt]]]],
                    "generationConfig": ["temperature": 0.2, "responseMimeType": "application/json"]
                ]
                let bodyData = try? JSONSerialization.data(withJSONObject: payload)
                let res = await GeminiEndpointRouter.postGenerateContent(apiKey: cleanKey, bodyData: bodyData, timeoutInterval: 18)
                if let data = res.data,
                   let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let cands = root["candidates"] as? [[String: Any]],
                   let content = cands.first?["content"] as? [String: Any],
                   let parts = content["parts"] as? [[String: Any]],
                   let rawText = parts.first?["text"] as? String {
                    let cleaned = rawText
                        .replacingOccurrences(of: "```json", with: "")
                        .replacingOccurrences(of: "```", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let jData = cleaned.data(using: .utf8),
                       let jObj = try? JSONSerialization.jsonObject(with: jData) as? [String: Any] {
                        let parsedStart = (jObj["startSec"] as? Double)
                            ?? Double(jObj["startSec"] as? Int ?? -1)
                        if parsedStart >= minStart && parsedStart <= maxStart {
                            return (parsedStart, excerptAround(parsedStart))
                        }
                    }
                }
            }
        }

        // 2) Smart local Vietnamese highlight scorer (zero API key needed)
        if !segments.isEmpty {
            let hookKeywords = [
                "không thể nào", "bất ngờ", "cảnh báo", "hệ thống", "nguy hiểm",
                "bí mật", "thức tỉnh", "đột phá", "sức mạnh", "chết", "quá mạnh",
                "phản công", "trời ơi", "điên rồi", "cứu", "kinh khủng", "siêu cấp",
                "tuyệt chiêu", "chấn động", "tấn công", "phát hiện", "chính là"
            ]
            var bestStart = minStart + (maxStart - minStart) * 0.25
            var bestScore = -1.0
            var cursor = minStart
            while cursor <= maxStart {
                let winEnd = cursor + clipDuration
                let inWin = segments.filter { $0.start >= cursor && $0.start < winEnd }
                var score = 0.0
                let count = inWin.count
                if count >= 4 && count <= 22 {
                    score += Double(min(count, 16)) * 1.4
                } else {
                    score += Double(min(count, 10)) * 0.6
                }
                for seg in inWin {
                    let low = (seg.vietnameseText.isEmpty ? seg.sourceText : seg.vietnameseText).lowercased()
                    if low.contains("!") || low.contains("?") { score += 1.8 }
                    for kw in hookKeywords where low.contains(kw) {
                        score += 4.5
                    }
                }
                if score > bestScore {
                    bestScore = score
                    bestStart = cursor
                }
                cursor += 5.0
            }
            return (bestStart, excerptAround(bestStart))
        }

        let fallbackStart = min(maxStart, max(minStart, dur * 0.25))
        return (fallbackStart, "")
    }

    /// Exports a crisp 30-second 9:16 vertical (720x1280) YouTube Shorts MP4 with blurred anime backdrop
    /// so widescreen 16:9 content never gets awkwardly cropped or letterboxed with black bars.
    static func buildShortsVerticalVideo(
        sourceVideoURL: URL,
        startTime: Double,
        clipDuration: Double = 30.0,
        outputURL: URL
    ) async throws -> URL {
        let asset = AVURLAsset(url: sourceVideoURL)
        let totalDur = try await asset.load(.duration).seconds
        guard totalDur.isFinite && totalDur > 0.5 else {
            throw NSError(domain: "YouTubeShorts", code: 1, userInfo: [NSLocalizedDescriptionKey: "Video nguồn không hợp lệ để cắt Shorts."])
        }

        let clampedStart = max(0.0, min(startTime, max(0.0, totalDur - 1.0)))
        let actualDur = min(clipDuration, max(1.0, totalDur - clampedStart))
        let timeRange = CMTimeRange(
            start: CMTime(seconds: clampedStart, preferredTimescale: 600),
            duration: CMTime(seconds: actualDur, preferredTimescale: 600)
        )

        let comp = AVMutableComposition()
        guard let srcV = try await asset.loadTracks(withMediaType: .video).first,
              let dstV = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "YouTubeShorts", code: 2, userInfo: [NSLocalizedDescriptionKey: "Không đọc được track video để cắt Shorts."])
        }
        try dstV.insertTimeRange(timeRange, of: srcV, at: .zero)
        dstV.preferredTransform = try await srcV.load(.preferredTransform)

        if let srcA = try await asset.loadTracks(withMediaType: .audio).first,
           let dstA = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try? dstA.insertTimeRange(timeRange, of: srcA, at: .zero)
        }

        // Tỉ lệ chuẩn CapCut 5.8" (9:19.5 -> 720x1560), nền đen gọn gàng, giữ FULL 100% khung hình ngang 16:9 ở giữa!
        let targetW: CGFloat = 720
        let targetH: CGFloat = 1560
        let targetRect = CGRect(x: 0, y: 0, width: targetW, height: targetH)

        let videoComp = AVMutableVideoComposition(asset: comp) { request in
            let ext = request.sourceImage.extent
            let srcW = max(1.0, ext.width)
            let srcH = max(1.0, ext.height)

            // 1. Nền đen chuẩn CapCut 5.8"
            let bg = CIImage(color: .black).cropped(to: targetRect)

            // 2. Giữ FULL 100% video 16:9 theo chiều ngang, căn giữa theo chiều dọc (không crop mất 2 bên)
            let fitScale = min(targetW / srcW, targetH / srcH)
            let fgW = srcW * fitScale
            let fgH = srcH * fitScale
            let fgX = (targetW - fgW) * 0.5
            let fgY = (targetH - fgH) * 0.5
            let fg = request.sourceImage
                .transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
                .transformed(by: CGAffineTransform(scaleX: fitScale, y: fitScale))
                .transformed(by: CGAffineTransform(translationX: fgX, y: fgY))

            let composed = fg.composited(over: bg).cropped(to: targetRect)
            request.finish(with: composed, context: nil)
        }
        videoComp.renderSize = CGSize(width: targetW, height: targetH)
        videoComp.frameDuration = CMTime(value: 1, timescale: 30)

        try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: outputURL)

        guard let exporter = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else {
            throw NSError(domain: "YouTubeShorts", code: 3, userInfo: [NSLocalizedDescriptionKey: "Không khởi tạo được bộ xuất YouTube Shorts."])
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mp4
        exporter.videoComposition = videoComp
        exporter.shouldOptimizeForNetworkUse = true

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously {
                cont.resume()
            }
        }
        if exporter.status != .completed {
            throw exporter.error ?? NSError(domain: "YouTubeShorts", code: 4, userInfo: [NSLocalizedDescriptionKey: "Xuất video YouTube Shorts thất bại."])
        }
        return outputURL
    }

    /// Generates Shorts-optimized Title (with #shorts), catchy Description, and relevant #hashtags + SEO tags.
    static func generateShortsMetadata(
        baseTitle: String,
        excerpt: String,
        watermarkText: String,
        episodeInput: String,
        seriesTitleInput: String,
        geminiAPIKey: String
    ) async -> YouTubeMetadata {
        let brand = watermarkText.trimmingCharacters(in: .whitespacesAndNewlines)
        let brandTag = brand.isEmpty ? "CuaVietsub" : brand
        let cleanSeries = seriesTitleInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanEp = episodeInput.trimmingCharacters(in: .whitespacesAndNewlines)

        var shortTitle = cleanSeries.isEmpty ? baseTitle : (cleanEp.isEmpty ? cleanSeries : "Tập \(cleanEp) | \(cleanSeries)")
        var hookLine = excerpt.isEmpty
            ? "Đoạn cao trào cực cuốn trong \(shortTitle)! Xem bản FULL trên kênh \(brandTag) nhé!"
            : "🔥 \(String(excerpt.prefix(160)))..."
        var hashtags: [String] = ["#shorts", "#hoathinh2d", "#hoathinhtrungquoc", "#vietsub", "#reviewphim", "#anime"]
        var tags: [String] = ["shorts", "youtube shorts", "hoạt hình 2d", "hoạt hình trung quốc", "vietsub", "thuyết minh", brandTag]

        let cleanKey = geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanKey.isEmpty {
            let prompt = """
            Tạo metadata chuẩn viral YouTube Shorts tiếng Việt cho đoạn cắt 30 giây từ video "\(shortTitle)".
            Trích đoạn thoại trong 30 giây: "\(String(excerpt.prefix(260)))"
            Trả về JSON thuần:
            {"title":"Tiêu đề ngắn giật tít dưới 75 ký tự (không chứa #shorts)","hook":"2 câu mô tả cực cuốn gây tò mò để khán giả bấm xem bản Full trên kênh","hashtags":["#shorts","#...","#...","#...","#...","#..."],"tags":["từ khóa 1","từ khóa 2","..."]}
            """
            let payload: [String: Any] = [
                "contents": [["parts": [["text": prompt]]]],
                "generationConfig": ["temperature": 0.6, "responseMimeType": "application/json"]
            ]
            let bodyData = try? JSONSerialization.data(withJSONObject: payload)
            let res = await GeminiEndpointRouter.postGenerateContent(apiKey: cleanKey, bodyData: bodyData, timeoutInterval: 18)
            if let data = res.data,
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let cands = root["candidates"] as? [[String: Any]],
               let content = cands.first?["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]],
               let rawText = parts.first?["text"] as? String {
                let cleaned = rawText
                    .replacingOccurrences(of: "```json", with: "")
                    .replacingOccurrences(of: "```", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let jData = cleaned.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: jData) as? [String: Any] {
                    if let t = obj["title"] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        shortTitle = t.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if let h = obj["hook"] as? String, !h.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        hookLine = h.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if let ht = obj["hashtags"] as? [String], !ht.isEmpty {
                        var valid = ht.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { $0.hasPrefix("#") && $0.count > 2 }
                        if !valid.contains(where: { $0.lowercased() == "#shorts" }) {
                            valid.insert("#shorts", at: 0)
                        }
                        if !valid.isEmpty { hashtags = Array(valid.prefix(7)) }
                    }
                    if let tg = obj["tags"] as? [String], !tg.isEmpty {
                        tags = Array((["shorts", "youtube shorts"] + tg + [brandTag]).prefix(15))
                    }
                }
            }
        }

        // Ensure title <= 95 chars and ends with #shorts
        let cleanTitle = shortTitle.replacingOccurrences(of: "#shorts", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = String(cleanTitle.prefix(85)) + " #shorts"
        let hashtagLine = hashtags.joined(separator: " ")
        let desc = """
        \(hookLine)

        👉 Xem bản FULL trọn bộ tại kênh \(brandTag) — nhớ Đăng ký & bật chuông để không bỏ lỡ tập mới nhé!

        \(hashtagLine)
        """
        return YouTubeMetadata(title: finalTitle, description: desc, tags: tags)
    }

    // MARK: - Resumable Video Upload + Public Publish + Auto Thumbnail Set
    func uploadAndPublishToEnabledChannels(
        videoURL: URL,
        thumbnailURL: URL?,
        metadata: YouTubeMetadata,
        privacyStatus: String,
        clientID: String,
        onChannelStatus: ((String) -> Void)? = nil
    ) async -> [(channelTitle: String, url: String?, error: String?)] {
        let targets = enabledAccounts
        guard !targets.isEmpty else { return [] }
        var results: [(channelTitle: String, url: String?, error: String?)] = []
        for (idx, ch) in targets.enumerated() {
            onChannelStatus?("Đang đăng YouTube (\(idx + 1)/\(targets.count)): \(ch.channelTitle)...")
            do {
                let link = try await uploadAndPublish(
                    videoURL: videoURL,
                    thumbnailURL: thumbnailURL,
                    metadata: metadata,
                    privacyStatus: privacyStatus,
                    clientID: clientID,
                    accountID: ch.id
                )
                results.append((channelTitle: ch.channelTitle, url: link, error: nil))
            } catch {
                results.append((channelTitle: ch.channelTitle, url: nil, error: error.localizedDescription))
            }
        }
        return results
    }

    func uploadAndPublish(
        videoURL: URL,
        thumbnailURL: URL?,
        metadata: YouTubeMetadata,
        privacyStatus: String,
        clientID: String,
        accountID: String? = nil
    ) async throws -> String {
        let token = try await validAccessToken(for: accountID, clientID: clientID)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: videoURL.path)
        let fileSize = (fileAttrs[.size] as? NSNumber)?.int64Value ?? 0

        // Step 1: Initiate YouTube Resumable Upload session
        guard let initURL = URL(string: "https://www.googleapis.com/upload/youtube/v3/videos?uploadType=resumable&part=snippet,status&notifySubscribers=true") else {
            throw NSError(domain: "YouTube", code: 1, userInfo: [NSLocalizedDescriptionKey: "URL upload không hợp lệ."])
        }
        let bodyObj: [String: Any] = [
            "snippet": [
                "title": metadata.title,
                "description": metadata.description,
                "tags": metadata.tags,
                "categoryId": "1",
                "defaultLanguage": "vi",
                "defaultAudioLanguage": "vi"
            ],
            "status": [
                "privacyStatus": privacyStatus,
                "selfDeclaredMadeForKids": false,
                "containsSyntheticMedia": true,
                "embeddable": true,
                "publicStatsViewable": true
            ]
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: bodyObj)

        var initReq = URLRequest(url: initURL)
        initReq.httpMethod = "POST"
        initReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        initReq.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        initReq.setValue("video/mp4", forHTTPHeaderField: "X-Upload-Content-Type")
        initReq.setValue("\(fileSize)", forHTTPHeaderField: "X-Upload-Content-Length")
        initReq.httpBody = bodyData

        let (initData, initResp) = try await URLSession.shared.data(for: initReq)
        guard let httpInit = initResp as? HTTPURLResponse,
              (200...299).contains(httpInit.statusCode),
              let locationStr = httpInit.value(forHTTPHeaderField: "Location"),
              let uploadURL = URL(string: locationStr) else {
            let msg = String(data: initData, encoding: .utf8) ?? "Không tạo được phiên upload YouTube."
            throw NSError(domain: "YouTube", code: 2, userInfo: [NSLocalizedDescriptionKey: "YouTube từ chối upload: \(msg.prefix(150))"])
        }

        // Step 2: Stream MP4 file directly from disk (low RAM for long videos!)
        var putReq = URLRequest(url: uploadURL)
        putReq.httpMethod = "PUT"
        putReq.timeoutInterval = 3600
        putReq.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
        putReq.setValue("\(fileSize)", forHTTPHeaderField: "Content-Length")

        let (upData, upResp) = try await URLSession.shared.upload(for: putReq, fromFile: videoURL)
        guard let httpUp = upResp as? HTTPURLResponse,
              (200...299).contains(httpUp.statusCode),
              let upJSON = try? JSONSerialization.jsonObject(with: upData) as? [String: Any],
              let videoID = upJSON["id"] as? String else {
            let msg = String(data: upData, encoding: .utf8) ?? "Upload video thất bại."
            throw NSError(domain: "YouTube", code: 3, userInfo: [NSLocalizedDescriptionKey: "Lỗi tải video lên YouTube: \(msg.prefix(150))"])
        }

        // Step 3: Upload generated 1280x720 Thumbnail (best-effort; requires verified YouTube channel)
        if let thumbURL = thumbnailURL,
           let thumbData = try? Data(contentsOf: thumbURL),
           let setThumbURL = URL(string: "https://www.googleapis.com/upload/youtube/v3/thumbnails/set?videoId=\(videoID)&uploadType=media") {
            var tReq = URLRequest(url: setThumbURL)
            tReq.httpMethod = "POST"
            tReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            tReq.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
            tReq.httpBody = thumbData
            _ = try? await URLSession.shared.data(for: tReq)
        }

        return "https://youtu.be/\(videoID)"
    }

    // MARK: - PKCE & Encoding Helpers
    private static func randomPKCEVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func sha256Base64URL(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func formEncode(_ params: [String: String]) -> String {
        params.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
    }
}
