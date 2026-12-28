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

@MainActor
final class YouTubeManager: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = YouTubeManager()

    @Published var isSignedIn: Bool = false
    @Published var channelTitle: String = ""
    @Published var statusText: String = ""
    @Published var isBusy: Bool = false

    private let defaults = UserDefaults.standard
    private let kAccessToken = "yt_access_token_v1"
    private let kRefreshToken = "yt_refresh_token_v1"
    private let kExpiresAt = "yt_expires_at_v1"
    private let kChannelTitle = "yt_channel_title_v1"
    private var authSession: ASWebAuthenticationSession?

    private override init() {
        super.init()
        let rt = defaults.string(forKey: kRefreshToken) ?? ""
        let at = defaults.string(forKey: kAccessToken) ?? ""
        self.isSignedIn = !rt.isEmpty || !at.isEmpty
        self.channelTitle = defaults.string(forKey: kChannelTitle) ?? ""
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
        defaults.removeObject(forKey: kAccessToken)
        defaults.removeObject(forKey: kRefreshToken)
        defaults.removeObject(forKey: kExpiresAt)
        defaults.removeObject(forKey: kChannelTitle)
        isSignedIn = false
        channelTitle = ""
        statusText = "Đã ngắt kết nối YouTube."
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
            URLQueryItem(name: "prompt", value: "consent")
        ]
        guard let authURL = comps.url else { return }

        isBusy = true
        statusText = "Đang mở trang đăng nhập Google..."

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
        session.prefersEphemeralWebBrowserSession = false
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
            defaults.set(access, forKey: kAccessToken)
            defaults.set(Date().timeIntervalSince1970 + expiresIn - 60, forKey: kExpiresAt)
            if let refresh = json["refresh_token"] as? String, !refresh.isEmpty {
                defaults.set(refresh, forKey: kRefreshToken)
            }
            isSignedIn = true
            await fetchChannelTitle(accessToken: access)
            isBusy = false
            statusText = channelTitle.isEmpty ? "✅ Đã kết nối YouTube!" : "✅ Đã kết nối kênh: \(channelTitle)"
        } catch {
            isBusy = false
            statusText = "Lỗi mạng khi kết nối Google: \(error.localizedDescription)"
        }
    }

    private func fetchChannelTitle(accessToken: String) async {
        guard let url = URL(string: "https://www.googleapis.com/youtube/v3/channels?part=snippet&mine=true") else { return }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let items = json["items"] as? [[String: Any]],
           let snippet = items.first?["snippet"] as? [String: Any],
           let title = snippet["title"] as? String {
            defaults.set(title, forKey: kChannelTitle)
            self.channelTitle = title
        }
    }

    func validAccessToken(clientID: String) async throws -> String {
        let now = Date().timeIntervalSince1970
        let exp = defaults.double(forKey: kExpiresAt)
        if let current = defaults.string(forKey: kAccessToken), !current.isEmpty, now < exp {
            return current
        }
        guard let refresh = defaults.string(forKey: kRefreshToken), !refresh.isEmpty else {
            throw NSError(domain: "YouTube", code: 401, userInfo: [NSLocalizedDescriptionKey: "Chưa đăng nhập YouTube trong Cài đặt."])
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
            "refresh_token": refresh,
            "grant_type": "refresh_token"
        ]).data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newAccess = json["access_token"] as? String else {
            throw NSError(domain: "YouTube", code: 401, userInfo: [NSLocalizedDescriptionKey: "Phiên đăng nhập YouTube hết hạn. Hãy đăng nhập lại trong Cài đặt."])
        }
        let expiresIn = (json["expires_in"] as? Double) ?? 3500
        defaults.set(newAccess, forKey: kAccessToken)
        defaults.set(Date().timeIntervalSince1970 + expiresIn - 60, forKey: kExpiresAt)
        return newAccess
    }

    // MARK: - Auto Title, Description & Tags Generator (Format: Tập X | Tên Truyện | Cua vietsub)
    nonisolated static func generateMetadata(
        segments: [SubtitleSegment],
        watermarkText: String,
        episodeInput: String,
        seriesTitleInput: String,
        fallbackBaseName: String,
        geminiAPIKey: String
    ) async -> YouTubeMetadata {
        let brand = watermarkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Cua vietsub"
            : watermarkText.trimmingCharacters(in: .whitespacesAndNewlines)

        // Extract episode number from user input or filename (e.g. "1-21", "402-588", "152")
        let epClean = Self.resolveEpisodeString(episodeInput: episodeInput, fallbackName: fallbackBaseName)
        let manualTitle = seriesTitleInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let sampleScript = segments.prefix(35).map(\.vietnameseText).joined(separator: " ")

        var coreTitle = manualTitle
        var descSummary = ""
        var tags = ["cuavietsub", "reviewtruyen", "truyentranh", "vietsub", "longtieng"]

        if !geminiAPIKey.isEmpty && !sampleScript.isEmpty,
           let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent?key=\(geminiAPIKey)") {
            let titleRule = manualTitle.isEmpty
                ? "Tạo 1 tên truyện/tiêu đề chính thật cuốn hút (6 đến 10 từ, viết hoa chữ cái đầu mỗi từ, KHÔNG ghi chữ Tập hay tên kênh, ví dụ: 'Sinh Tồn Ký Túc Xá Cùng Hàn Beta' hoặc 'Huyền Vũ Tứ Tượng - Khôi Phục Trật Tự Sơn Hải')."
                : "Giữ nguyên tên truyện chính là: '\(manualTitle)'."
            let prompt = """
            Dựa vào kịch bản review truyện sau:
            \(titleRule)
            Đồng thời viết mô tả ngắn 2-3 câu hấp dẫn.
            Trả về đúng JSON hợp lệ: {"seriesTitle":"...","summary":"...","tags":["...","..."]}
            Kịch bản:
            \(String(sampleScript.prefix(1800)))
            """
            let body: [String: Any] = ["contents": [["parts": [["text": prompt]]]]]
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 20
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
                    if let sm = obj["summary"] as? String, !sm.isEmpty {
                        descSummary = sm.trimmingCharacters(in: .whitespacesAndNewlines)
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

        // Exact requested YouTube format: Tập <Số tập> | <Tên Truyện> | Crabking vietsub
        let finalTitle = String("Tập \(epClean) | \(coreTitle) | \(brand)".prefix(98))
        let desc = """
        Mình là crabking đây,chúc mọi người xem vui vẻ

        Tập \(epClean) l \(coreTitle) | Crabking vietsub

        #phimhoathinh #hoathinh3d #hoathinhtrungquoc #subphimdouyin #xuhuong2024 #thinhhanh #abcxyz #xyzbca #anime #hoathinhtrungquoc #fyp #phimhay #xhtiktok #trending #laligachampion #phimhaymoingay #trendingvideo #vairal #viral_video #hoathinh3dtrungquoc #xuhuong #hoathinhtrungquoc #hieusenpai

        © Copyright by crabking Vietsub - Do not reup !
        © All Music , Pictures, Videos and Sounds That Appear In This Video Are Owned By Their Respective Owners
        © Copyright Disclaimer, Under Section 107 of the Copyright Act 1976, allowance is made for 'fair use' for purposes such as criticism, comment, news reporting, teaching, scholarship, and research. Fair use is a use permitted by copyright statute that might otherwise be infringing. Non-profit, educational or personal use tips the balance in favor of fair use
        """
        return YouTubeMetadata(title: finalTitle, description: desc, tags: tags)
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
        forceAIEnhance: Bool = false
    ) async -> ThumbnailGenerationResult {
        let isTuTienRed = (styleRaw == ThumbnailStyle.tuTienRed.rawValue)
        let isMangaMulti = (styleRaw == ThumbnailStyle.mangaMultiGlow.rawValue)
        let isNeonAnime3D = (styleRaw == ThumbnailStyle.neonAnime3D.rawValue)
        let isAIRedraw = (styleRaw == ThumbnailStyle.aiAnimePro.rawValue)
        let isEmerald = (styleRaw == ThumbnailStyle.neonEmerald.rawValue)
        let isGolden = (styleRaw == ThumbnailStyle.goldenFlame.rawValue)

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
            if frameOffsetSeed > 0 {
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

        // For Manga Split-Panel style, grab 3 extra dramatic side-panel frames from the video!
        if isMangaMulti || isNeonAnime3D {
            let panelFracs: [Double] = [0.17, 0.51, 0.81]
            let shift = Double(frameOffsetSeed % 3) * 0.05
            for f in panelFracs {
                let frac = min(0.94, max(0.05, f + shift))
                if let pcg = try? gen.copyCGImage(at: CMTime(seconds: dur * frac, preferredTimescale: 600), actualTime: nil) {
                    extraPanelCGs.append(Self.enhanceFrameAISharp(pcg) ?? pcg)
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

        // On-Device AI-Sharp Enhancement (Unsharp Mask + Vibrance + Shadow Lift + Subtle Anime Bloom)
        let enhancedCG = Self.enhanceFrameAISharp(rawCG) ?? rawCG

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
            let zoomMul: CGFloat = isNeonAnime3D ? 1.16 : 1.08
            let yOffset: CGFloat = isNeonAnime3D ? -22 : 16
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
                let cyanGlow: UIColor? = isNeonAnime3D ? UIColor(red: 0.0, green: 0.80, blue: 1.0, alpha: 1.0) : nil
                let purpleGlow: UIColor? = isNeonAnime3D ? UIColor(red: 0.72, green: 0.20, blue: 1.0, alpha: 1.0) : nil
                let p0 = extraPanelCGs[0]
                drawComicPanel(p0, in: CGRect(x: -8, y: 14, width: 312, height: 258), angleDeg: -3.5, neonGlow: cyanGlow)
                if extraPanelCGs.count > 1 {
                    drawComicPanel(extraPanelCGs[1], in: CGRect(x: -8, y: 306, width: 296, height: 248), angleDeg: 3.5, neonGlow: cyanGlow)
                }
                if extraPanelCGs.count > 2 {
                    let rightY: CGFloat = isNeonAnime3D ? 128 : 14
                    let rightH: CGFloat = isNeonAnime3D ? 278 : 350
                    drawComicPanel(extraPanelCGs[2], in: CGRect(x: 966, y: rightY, width: 318, height: rightH), angleDeg: 4.0, neonGlow: purpleGlow)
                }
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
            let topAlpha: CGFloat = (isTuTienRed || isAIRedraw || isMangaMulti || isNeonAnime3D) ? 0.36 : 0.72
            let botAlpha: CGFloat = (isTuTienRed || isAIRedraw || isMangaMulti || isNeonAnime3D) ? 0.58 : 0.80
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

            // Helper: Triple-Pass Viral Typography (Outer Neon Aura -> Thick Solid Black Outline -> Crisp Fill)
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
                extraSlant: Bool = false
            ) {
                cg.saveGState()
                if extraSlant {
                    // Subtle dynamic anime poster slant around rect center
                    let cx = rect.midX
                    let cy = rect.midY
                    cg.translateBy(x: cx, y: cy)
                    cg.concatenate(CGAffineTransform(a: 1, b: 0, c: -0.10, d: 1, tx: 0, ty: 0))
                    cg.translateBy(x: -cx, y: -cy)
                }
                let para = NSMutableParagraphStyle()
                para.alignment = alignment
                para.lineBreakMode = .byTruncatingTail

                // Pass 1: Intense Outer Neon Glow Aura
                let aura = NSShadow()
                aura.shadowColor = glowColor
                aura.shadowOffset = .zero
                aura.shadowBlurRadius = glowBlur
                let auraAttrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .strokeColor: glowColor,
                    .strokeWidth: strokeWidth + 6.0,
                    .paragraphStyle: para,
                    .shadow: aura
                ]
                NSString(string: text).draw(in: rect, withAttributes: auraAttrs)

                // Pass 2: Thick Razor-Sharp Black Outline
                let strokeAttrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .strokeColor: strokeColor,
                    .strokeWidth: strokeWidth,
                    .paragraphStyle: para
                ]
                NSString(string: text).draw(in: rect, withAttributes: strokeAttrs)

                // Pass 3: Pure Crisp Fill on top
                let fillAttrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: fillColor,
                    .paragraphStyle: para
                ]
                NSString(string: text).draw(in: rect, withAttributes: fillAttrs)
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
                // STYLE: Neon Anime 3D (Khung Glow Xanh-Tím + Sticker Anime + Badge Đỏ Cọ Vẽ + Chữ 3 Màu Trắng-Vàng-Hồng 3D)
                let fullHeadline = (split.top + " " + split.bottom)
                    .replacingOccurrences(of: brand.uppercased(), with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let words = fullHeadline.split(separator: " ").map(String.init)
                let displayHeadline = fullHeadline.isEmpty ? split.top : fullHeadline

                // 1. Anime Comic Stickers (Hearts, Exclamation !!, Anger Mark)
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
                    cg.setShadow(offset: .zero, blur: 14, color: UIColor(red: 1.0, green: 0.12, blue: 0.72, alpha: 0.95).cgColor)
                    UIColor.white.setStroke()
                    p.lineWidth = max(4.0, hs * 0.13)
                    p.lineJoinStyle = .round
                    p.stroke()
                    cg.setShadow(offset: .zero, blur: 0, color: nil)
                    UIColor(red: 1.0, green: 0.16, blue: 0.68, alpha: 1.0).setFill()
                    p.fill()
                    cg.restoreGState()
                }

                func drawAngerVein(center: CGPoint, radius r: CGFloat) {
                    cg.saveGState()
                    cg.translateBy(x: center.x, y: center.y)
                    let arcs: [(CGPoint, CGPoint, CGPoint)] = [
                        (CGPoint(x: -r * 0.85, y: -r * 0.25), CGPoint(x: -r * 0.25, y: -r * 0.85), CGPoint(x: -r * 0.18, y: -r * 0.18)),
                        (CGPoint(x: r * 0.25, y: -r * 0.85), CGPoint(x: r * 0.85, y: -r * 0.25), CGPoint(x: r * 0.18, y: -r * 0.18)),
                        (CGPoint(x: -r * 0.85, y: r * 0.25), CGPoint(x: -r * 0.25, y: r * 0.85), CGPoint(x: -r * 0.18, y: r * 0.18)),
                        (CGPoint(x: r * 0.25, y: r * 0.85), CGPoint(x: r * 0.85, y: r * 0.25), CGPoint(x: r * 0.18, y: r * 0.18))
                    ]
                    for (p1, p2, ctrl) in arcs {
                        let ap = UIBezierPath()
                        ap.move(to: p1)
                        ap.addQuadCurve(to: p2, controlPoint: ctrl)
                        ap.lineCapStyle = .round
                        UIColor.white.setStroke()
                        ap.lineWidth = 10.5
                        ap.stroke()
                        UIColor(red: 0.95, green: 0.08, blue: 0.12, alpha: 1.0).setStroke()
                        ap.lineWidth = 5.5
                        ap.stroke()
                    }
                    cg.restoreGState()
                }

                // Place stickers around panels & characters like viral anime thumbnails
                drawNeonHeart(center: CGPoint(x: 865, y: 66), size: 54, angleDeg: -10)
                drawNeonHeart(center: CGPoint(x: 1228, y: 125), size: 46, angleDeg: 14)
                drawNeonHeart(center: CGPoint(x: 560, y: 360), size: 42, angleDeg: -16)
                drawNeonHeart(center: CGPoint(x: 595, y: 405), size: 28, angleDeg: 12)
                drawNeonHeart(center: CGPoint(x: 1148, y: 492), size: 46, angleDeg: -8)
                drawAngerVein(center: CGPoint(x: 342, y: 205), radius: 26)

                // Bold yellow "!!" comic exclamation near top-left panel
                drawViralText(
                    "!!",
                    in: CGRect(x: 285, y: 12, width: 110, height: 95),
                    font: heavyItalicFont(66),
                    fillColor: UIColor(red: 1.0, green: 0.88, blue: 0.05, alpha: 1.0),
                    strokeColor: .black,
                    strokeWidth: 13.0,
                    glowColor: UIColor(red: 1.0, green: 0.72, blue: 0.0, alpha: 0.85),
                    glowBlur: 14,
                    alignment: .center,
                    extraSlant: true
                )

                // 2. Top-Right Red Jagged Brush Ribbon + Bright Yellow "TẬP ..."
                let epTitle = "TẬP \(epSpaced)"
                let epFont = heavyItalicFont(62)
                let epTextW = NSString(string: epTitle).size(withAttributes: [.font: epFont]).width
                let badgeW = min(430, max(270, epTextW + 76))
                let badgeRect = CGRect(x: size.width - badgeW - 18, y: 18, width: badgeW, height: 86)
                cg.saveGState()
                cg.translateBy(x: badgeRect.midX, y: badgeRect.midY)
                cg.rotate(by: -2.2 * .pi / 180.0)
                let br = CGRect(x: -badgeRect.width / 2, y: -badgeRect.height / 2, width: badgeRect.width, height: badgeRect.height)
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
                cg.setShadow(offset: CGSize(width: 0, height: 4), blur: 18, color: UIColor(red: 1.0, green: 0.05, blue: 0.12, alpha: 0.95).cgColor)
                UIColor(red: 0.92, green: 0.04, blue: 0.10, alpha: 0.96).setFill()
                brushPath.fill()
                cg.restoreGState()

                drawViralText(
                    epTitle,
                    in: CGRect(x: badgeRect.minX + 6, y: badgeRect.minY + 4, width: badgeRect.width - 12, height: badgeRect.height),
                    font: epFont,
                    fillColor: UIColor(red: 1.0, green: 0.90, blue: 0.08, alpha: 1.0),
                    strokeColor: .black,
                    strokeWidth: 14.0,
                    glowColor: UIColor(red: 1.0, green: 0.25, blue: 0.0, alpha: 0.75),
                    glowBlur: 12,
                    alignment: .center,
                    extraSlant: true
                )

                // 3. Bottom Electric Cyan-Blue -> Neon Magenta Energy Splash behind Title
                cg.saveGState()
                let splashRect = CGRect(x: 10, y: 562, width: size.width - 20, height: 138)
                let splashPath = UIBezierPath(roundedRect: splashRect, cornerRadius: 42)
                cg.setShadow(offset: .zero, blur: 32, color: UIColor(red: 0.0, green: 0.78, blue: 1.0, alpha: 0.85).cgColor)
                splashPath.addClip()
                let splashColors = [
                    UIColor(red: 0.0, green: 0.76, blue: 1.0, alpha: 0.78).cgColor,
                    UIColor(red: 0.38, green: 0.32, blue: 1.0, alpha: 0.72).cgColor,
                    UIColor(red: 1.0, green: 0.10, blue: 0.78, alpha: 0.82).cgColor
                ] as CFArray
                if let sg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: splashColors, locations: [0.0, 0.48, 1.0]) {
                    cg.drawLinearGradient(
                        sg,
                        start: CGPoint(x: splashRect.minX, y: splashRect.midY),
                        end: CGPoint(x: splashRect.maxX, y: splashRect.midY),
                        options: []
                    )
                }
                cg.restoreGState()

                // 4. Bottom 3-Color Bold Italic 3D Headline (Trắng Glow Xanh -> Vàng Gold -> Hồng Neon)
                var botSize: CGFloat = 94
                if displayHeadline.count > 18 { botSize = 78 }
                if displayHeadline.count > 28 { botSize = 62 }
                if displayHeadline.count > 38 { botSize = 52 }
                let botRect = CGRect(x: 24, y: 568, width: size.width - 48, height: 136)

                if words.count >= 3 {
                    let c1 = max(1, Int((Double(words.count) * 0.40).rounded()))
                    let c2 = max(c1 + 1, min(words.count - 1, Int((Double(words.count) * 0.80).rounded())))
                    let seg1 = words[0..<c1].joined(separator: " ")
                    let seg2 = words[c1..<c2].joined(separator: " ")
                    let seg3 = words[c2...].joined(separator: " ")

                    let parts: [(text: String, fill: UIColor, glow: UIColor)] = [
                        (seg1 + " ", .white, UIColor(red: 0.0, green: 0.82, blue: 1.0, alpha: 1.0)),
                        (seg2 + " ", UIColor(red: 1.0, green: 0.88, blue: 0.08, alpha: 1.0), UIColor(red: 1.0, green: 0.56, blue: 0.0, alpha: 1.0)),
                        (seg3, UIColor(red: 1.0, green: 0.30, blue: 0.90, alpha: 1.0), UIColor(red: 1.0, green: 0.05, blue: 0.68, alpha: 1.0))
                    ]

                    var fittedFontSize = botSize
                    var fittedFont = heavyItalicFont(fittedFontSize)
                    var totalW = parts.reduce(CGFloat(0)) { acc, p in
                        acc + NSString(string: p.text).size(withAttributes: [.font: fittedFont]).width
                    }
                    let maxAllowedW = size.width - 56.0
                    if totalW > maxAllowedW && totalW > 1 {
                        fittedFontSize = max(34.0, (botSize * (maxAllowedW / totalW)).rounded(.down))
                        fittedFont = heavyItalicFont(fittedFontSize)
                        totalW = parts.reduce(CGFloat(0)) { acc, p in
                            acc + NSString(string: p.text).size(withAttributes: [.font: fittedFont]).width
                        }
                    }

                    var cursorX = max(24.0, (size.width - totalW) / 2.0)
                    for part in parts {
                        let w = NSString(string: part.text).size(withAttributes: [.font: fittedFont]).width + 18
                        drawViralText(
                            part.text,
                            in: CGRect(x: cursorX, y: botRect.minY, width: w, height: botRect.height),
                            font: fittedFont,
                            fillColor: part.fill,
                            strokeColor: .black,
                            strokeWidth: 17.0,
                            glowColor: part.glow,
                            glowBlur: 28,
                            alignment: .left,
                            extraSlant: true
                        )
                        cursorX += w - 18
                    }
                } else {
                    drawViralText(
                        displayHeadline,
                        in: botRect,
                        font: heavyItalicFont(botSize),
                        fillColor: .white,
                        strokeColor: .black,
                        strokeWidth: 17.0,
                        glowColor: UIColor(red: 0.0, green: 0.82, blue: 1.0, alpha: 1.0),
                        glowBlur: 28,
                        alignment: .center,
                        extraSlant: true
                    )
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

                // Bottom HUGE 3-Color Neon Glow Headline (Vàng -> Tím -> Đỏ)
                var botSize: CGFloat = 96
                if displayHeadline.count > 18 { botSize = 78 }
                if displayHeadline.count > 28 { botSize = 62 }
                if displayHeadline.count > 38 { botSize = 52 }
                let mFont = heavyItalicFont(botSize)
                let botRect = CGRect(x: 24, y: 562, width: size.width - 48, height: 145)

                if words.count >= 3 {
                    let c1 = max(1, words.count / 3)
                    let c2 = max(c1 + 1, (words.count * 2) / 3)
                    let seg1 = words[0..<c1].joined(separator: " ")
                    let seg2 = words[c1..<c2].joined(separator: " ")
                    let seg3 = words[c2...].joined(separator: " ")
                    let parts: [(String, UIColor)] = [
                        (seg1 + " ", UIColor(red: 1.0, green: 0.88, blue: 0.05, alpha: 1.0)),
                        (seg2 + " ", UIColor(red: 0.72, green: 0.15, blue: 1.0, alpha: 1.0)),
                        (seg3, UIColor(red: 1.0, green: 0.08, blue: 0.12, alpha: 1.0))
                    ]
                    var fittedFontSize = botSize
                    var fittedFont = mFont
                    var totalW = parts.reduce(CGFloat(0)) { acc, p in
                        acc + NSString(string: p.0).size(withAttributes: [.font: fittedFont]).width
                    }
                    let maxAllowedW = size.width - 56.0
                    if totalW > maxAllowedW && totalW > 1 {
                        fittedFontSize = max(34.0, (botSize * (maxAllowedW / totalW)).rounded(.down))
                        fittedFont = heavyItalicFont(fittedFontSize)
                        totalW = parts.reduce(CGFloat(0)) { acc, p in
                            acc + NSString(string: p.0).size(withAttributes: [.font: fittedFont]).width
                        }
                    }
                    var cursorX = max(24.0, (size.width - totalW) / 2.0)
                    for (txt, gCol) in parts {
                        let w = NSString(string: txt).size(withAttributes: [.font: fittedFont]).width + 18
                        drawViralText(
                            txt,
                            in: CGRect(x: cursorX, y: botRect.minY, width: w, height: botRect.height),
                            font: fittedFont,
                            fillColor: .white,
                            strokeColor: .black,
                            strokeWidth: 16.0,
                            glowColor: gCol,
                            glowBlur: 30,
                            alignment: .left,
                            extraSlant: true
                        )
                        cursorX += w - 18
                    }
                } else {
                    drawViralText(
                        displayHeadline,
                        in: botRect,
                        font: mFont,
                        fillColor: .white,
                        strokeColor: .black,
                        strokeWidth: 16.0,
                        glowColor: UIColor(red: 0.78, green: 0.16, blue: 1.0, alpha: 1.0),
                        glowBlur: 30,
                        alignment: .center,
                        extraSlant: true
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
            return ThumbnailGenerationResult(url: outputURL, usedAI: usedAI, statusMessage: aiStatusMsg)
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

        let editPrompt = """
        Strictly preserve the exact layout, composition, comic panel borders, character faces, hairstyles, outfits, poses, and background positions from image 0 without changing or replacing any subject or structure. Upgrade image 0 to ultra-sharp 4K anime illustration quality: crisp clean lineart, vibrant saturated colors, luminous cinematic rim lighting, subtle glowing atmosphere, smooth anti-aliased shading, remove blurry compression artifacts and remove any Chinese subtitle text at the bottom edge. Output 16:9 widescreen, no new text or watermarks. Additional user preference: \(userPrompt)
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

    // MARK: - Resumable Video Upload + Public Publish + Auto Thumbnail Set
    func uploadAndPublish(
        videoURL: URL,
        thumbnailURL: URL?,
        metadata: YouTubeMetadata,
        privacyStatus: String,
        clientID: String
    ) async throws -> String {
        let token = try await validAccessToken(clientID: clientID)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: videoURL.path)
        let fileSize = (fileAttrs[.size] as? NSNumber)?.int64Value ?? 0

        // Step 1: Initiate YouTube Resumable Upload session
        guard let initURL = URL(string: "https://www.googleapis.com/upload/youtube/v3/videos?uploadType=resumable&part=snippet,status") else {
            throw NSError(domain: "YouTube", code: 1, userInfo: [NSLocalizedDescriptionKey: "URL upload không hợp lệ."])
        }
        let bodyObj: [String: Any] = [
            "snippet": [
                "title": metadata.title,
                "description": metadata.description,
                "tags": metadata.tags,
                "categoryId": "24",
                "defaultLanguage": "vi"
            ],
            "status": [
                "privacyStatus": privacyStatus,
                "selfDeclaredMadeForKids": false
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
