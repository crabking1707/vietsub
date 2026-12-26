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

        // Exact requested YouTube format: Tập <Số tập> | <Tên Truyện> | Cua vietsub
        let finalTitle = String("Tập \(epClean) | \(coreTitle) | \(brand)".prefix(98))
        let desc = """
        Mình là Cua đây,chúc mọi người xem vui vẻ

        \(finalTitle)

        #phimhoathinh #hoathinh3d #hoathinhtrungquoc #subphimdouyin #xuhuong2026 #thinhhanh #reviewphimtrungquoc  #reviewphim
        #thiêntuyếtvietsub #fullcókết e #hoathinhtrungquoc #fyp #phimhay #xhtiktok #trending #laligachampion #phimhaymoingay #trendingvideo #vairal #viral_video #hoathinh3dtrungquoc #xuhuong #hoathinhtrungquoc #cuavietsub
        💖 Cảm ơn mọi người đã dành thời gian xem video của Cua!
        Sự ủng hộ của mọi người là động lực lớn nhất để Cua tiếp tục làm ra những nội dung hay hơn. Hãy like, share và đừng quên subscribe để không bỏ lỡ video mới nhé! 🎬✨
        #độiđặtnhiệmlangnha #phóbảnquỷdị #reviewphimtrungquoc  
        🎥 Cảm ơn bạn đã ghé thăm kênh của Cua!
        Nếu thích video này, hãy để lại một like, một bình luận để mình có động lực làm thêm nhiều nội dung hay hơn nhé!

        © Copyright by Cua Vietsub - Do not reup !
        © All Music , Pictures, Videos and Sounds That Appear In This Video Are Owned By Their Respective Owners
        © Copyright Disclaimer, Under Section 107 of the Copyright Act 1976, allowance is made for 'fair use' for purposes such as criticism, comment, news reporting, teaching, scholarship, and research. Fair use is a use permitted by copyright statute that might otherwise be infringing. Non-profit, educational or personal use tips the balance in favor of fair user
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
        if words.count >= 5 {
            let mid = max(2, words.count - 3)
            let p1 = words[0..<mid].joined(separator: " ")
            let p2 = words[mid...].joined(separator: " ")
            return (p1.uppercased(), p2.uppercased())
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

    // MARK: - Pro 1280x720 Cinematic YouTube Thumbnail Generator (Best-Frame + Color-Pop + Double-Pass Typography)
    nonisolated static func generateThumbnail(
        videoURL: URL,
        headline: String,
        episodeText: String,
        badgeText: String,
        styleRaw: String,
        outputURL: URL,
        frameOffsetSeed: Int = 0,
        customBackgroundImage: UIImage? = nil
    ) async -> URL? {
        // Normalize UIImage orientation so portrait/rotated iPhone Photos never render sideways
        var bestCG: CGImage? = nil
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

        if bestCG == nil {
            let asset = AVURLAsset(url: videoURL)
            let dur = max(2.0, (try? await asset.load(.duration).seconds) ?? 10.0)

            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 1280, height: 720)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 0.6, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.6, preferredTimescale: 600)

            if frameOffsetSeed > 0 {
                // Cycle through 12 distinct video scenes so every tap of "Đổi ảnh khác" gives a fresh frame!
                let scenePool: [Double] = [0.06, 0.14, 0.22, 0.30, 0.38, 0.46, 0.54, 0.62, 0.70, 0.78, 0.86, 0.92]
                let frac = scenePool[(frameOffsetSeed - 1) % scenePool.count]
                let sec = min(max(0.8, dur * frac), max(0.8, dur - 0.8))
                bestCG = try? gen.copyCGImage(at: CMTime(seconds: sec, preferredTimescale: 600), actualTime: nil)
            } else {
                // Smart Best-Frame Picker: sample 5 moments & choose the brightest, sharpest, non-black frame!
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
        guard let rawCG = bestCG else { return nil }

        // Color-Pop Enhancement (vibrant saturation + crisp contrast so anime pops on YouTube!)
        let enhancedCG = Self.enhanceFrameColorPop(rawCG) ?? rawCG

        let brand = badgeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Cua vietsub" : badgeText.trimmingCharacters(in: .whitespacesAndNewlines)
        let epNum = Self.resolveEpisodeString(episodeInput: episodeText, fallbackName: headline)
        let split = Self.splitHeadlineTwoParts(headline, brand: brand)
        let isEmerald = (styleRaw == ThumbnailStyle.neonEmerald.rawValue)
        let isGolden = (styleRaw == ThumbnailStyle.goldenFlame.rawValue)

        let size = CGSize(width: 1280, height: 720)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        let thumbImg = renderer.image { ctx in
            let cg = ctx.cgContext

            // 1. Aspect-fill with slight 1.07x zoom shifted upward to crop out bottom Chinese hardsubs!
            let srcW = CGFloat(enhancedCG.width)
            let srcH = CGFloat(enhancedCG.height)
            let scale = max(size.width / max(1, srcW), size.height / max(1, srcH)) * 1.07
            let drawW = srcW * scale
            let drawH = srcH * scale
            UIImage(cgImage: enhancedCG).draw(in: CGRect(
                x: (size.width - drawW) / 2,
                y: (size.height - drawH) / 2 + 16,
                width: drawW,
                height: drawH
            ))

            // 2. Cinematic Top + Bottom Vignette Gradients
            let topGrad = [UIColor.black.withAlphaComponent(0.84).cgColor, UIColor.clear.cgColor] as CFArray
            if let gTop = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: topGrad, locations: [0.0, 0.36]) {
                cg.drawLinearGradient(gTop, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: size.height), options: [])
            }
            let botGrad = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.88).cgColor] as CFArray
            if let gBot = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: botGrad, locations: [0.54, 1.0]) {
                cg.drawLinearGradient(gBot, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: size.height), options: [])
            }

            // Helper for razor-sharp Double-Pass Stroke + Glow text (outer thick outline first, solid fill second!)
            func drawViralText(
                _ text: String,
                in rect: CGRect,
                font: UIFont,
                fillColor: UIColor,
                strokeColor: UIColor,
                strokeWidth: CGFloat,
                glowColor: UIColor,
                glowBlur: CGFloat,
                alignment: NSTextAlignment
            ) {
                let para = NSMutableParagraphStyle()
                para.alignment = alignment
                para.lineBreakMode = .byTruncatingTail

                // Pass 1: Thick outer stroke + colored glow
                let glow = NSShadow()
                glow.shadowColor = glowColor
                glow.shadowOffset = .zero
                glow.shadowBlurRadius = glowBlur

                let strokeAttrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .strokeColor: strokeColor,
                    .strokeWidth: strokeWidth,
                    .paragraphStyle: para,
                    .shadow: glow
                ]
                NSString(string: text).draw(in: rect, withAttributes: strokeAttrs)

                // Pass 2: Clean vibrant fill on top
                let fillAttrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: fillColor,
                    .paragraphStyle: para
                ]
                NSString(string: text).draw(in: rect, withAttributes: fillAttrs)
            }

            if isEmerald {
                // STYLE 2: Xanh Ngọc Huyền Ảo (giống Huyền Vũ Tứ Tượng - Khôi Phục Sơn Hải)
                let greenTint = [UIColor(red: 0.02, green: 0.34, blue: 0.12, alpha: 0.36).cgColor, UIColor.clear.cgColor] as CFArray
                if let gTint = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: greenTint, locations: [0.0, 0.58]) {
                    cg.drawLinearGradient(gTint, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: 0, y: 0), options: [])
                }

                let fullTop = "\(split.top) - \(split.bottom)"
                var topFontSize: CGFloat = 82
                if fullTop.count > 24 { topFontSize = 66 }
                if fullTop.count > 34 { topFontSize = 54 }
                let baseF = UIFont.systemFont(ofSize: topFontSize, weight: .black)
                let italicF = baseF.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]).map { UIFont(descriptor: $0, size: topFontSize) } ?? baseF

                drawViralText(
                    fullTop,
                    in: CGRect(x: 28, y: 20, width: size.width - 56, height: 150),
                    font: italicF,
                    fillColor: UIColor(red: 0.56, green: 1.0, blue: 0.24, alpha: 1.0),
                    strokeColor: .black,
                    strokeWidth: 14.0,
                    glowColor: UIColor(red: 0.20, green: 1.0, blue: 0.25, alpha: 0.95),
                    glowBlur: 20,
                    alignment: .center
                )

                let thBase = UIFont.systemFont(ofSize: 44, weight: .black)
                let thFont = thBase.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]).map { UIFont(descriptor: $0, size: 44) } ?? thBase
                drawViralText(
                    "TỔNG HỢP",
                    in: CGRect(x: 48, y: 495, width: 420, height: 60),
                    font: thFont,
                    fillColor: .white,
                    strokeColor: .black,
                    strokeWidth: 11.0,
                    glowColor: .black,
                    glowBlur: 8,
                    alignment: .left
                )

                let epBase = UIFont.systemFont(ofSize: 108, weight: .black)
                let epFont = epBase.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]).map { UIFont(descriptor: $0, size: 108) } ?? epBase
                drawViralText(
                    epNum,
                    in: CGRect(x: 44, y: 540, width: 640, height: 130),
                    font: epFont,
                    fillColor: UIColor(red: 0.56, green: 1.0, blue: 0.24, alpha: 1.0),
                    strokeColor: .black,
                    strokeWidth: 16.0,
                    glowColor: UIColor(red: 0.15, green: 1.0, blue: 0.20, alpha: 0.95),
                    glowBlur: 22,
                    alignment: .left
                )

                let brandFont = UIFont.systemFont(ofSize: 30, weight: .bold)
                drawViralText(
                    "── \(brand.lowercased()) ──",
                    in: CGRect(x: 48, y: 662, width: 520, height: 42),
                    font: brandFont,
                    fillColor: UIColor(white: 0.95, alpha: 0.95),
                    strokeColor: .black,
                    strokeWidth: 7.0,
                    glowColor: .black,
                    glowBlur: 5,
                    alignment: .left
                )
            } else if isGolden {
                // STYLE 3: Vàng Lửa Kịch Tính (Hành Động / Tu Tiên / Mạt Thế)
                var topSize: CGFloat = 94
                if split.top.count > 16 { topSize = 78 }
                if split.top.count > 24 { topSize = 62 }
                let topF = UIFont.systemFont(ofSize: topSize, weight: .black)
                drawViralText(
                    split.top,
                    in: CGRect(x: 28, y: 18, width: size.width - 56, height: 145),
                    font: topF,
                    fillColor: UIColor(red: 1.0, green: 0.88, blue: 0.18, alpha: 1.0),
                    strokeColor: UIColor(red: 0.55, green: 0.08, blue: 0.02, alpha: 1.0),
                    strokeWidth: 16.0,
                    glowColor: UIColor(red: 1.0, green: 0.45, blue: 0.0, alpha: 0.95),
                    glowBlur: 22,
                    alignment: .center
                )

                let epF = UIFont.systemFont(ofSize: 94, weight: .black)
                drawViralText(
                    "TẬP \(epNum)",
                    in: CGRect(x: 44, y: 260, width: 540, height: 120),
                    font: epF,
                    fillColor: .white,
                    strokeColor: .black,
                    strokeWidth: 14.0,
                    glowColor: UIColor.orange,
                    glowBlur: 18,
                    alignment: .left
                )

                var botSize: CGFloat = 92
                if split.bottom.count > 14 { botSize = 74 }
                if split.bottom.count > 22 { botSize = 58 }
                let botF = UIFont.systemFont(ofSize: botSize, weight: .black)
                drawViralText(
                    split.bottom,
                    in: CGRect(x: 28, y: 572, width: size.width - 56, height: 132),
                    font: botF,
                    fillColor: .white,
                    strokeColor: UIColor(red: 0.88, green: 0.25, blue: 0.0, alpha: 1.0),
                    strokeWidth: 16.0,
                    glowColor: UIColor.black,
                    glowBlur: 16,
                    alignment: .center
                )
            } else {
                // STYLE 1: Đỏ Hồng Viral (giống SINH TỒN KÝ TÚC XÁ / 1-21 / CÙNG HÀN BETA)
                var topSize: CGFloat = 96
                if split.top.count > 16 { topSize = 80 }
                if split.top.count > 24 { topSize = 64 }
                let topBase = UIFont.systemFont(ofSize: topSize, weight: .black)
                let topFont = topBase.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]).map { UIFont(descriptor: $0, size: topSize) } ?? topBase

                drawViralText(
                    split.top,
                    in: CGRect(x: 28, y: 18, width: size.width - 56, height: 150),
                    font: topFont,
                    fillColor: .white,
                    strokeColor: UIColor(red: 0.85, green: 0.05, blue: 0.05, alpha: 1.0),
                    strokeWidth: 16.0,
                    glowColor: UIColor(red: 1.0, green: 0.08, blue: 0.08, alpha: 0.98),
                    glowBlur: 24,
                    alignment: .center
                )

                // Mid-left BIG Episode number (1-21) with white fill + crisp pink/black outline
                let epFont = UIFont.systemFont(ofSize: 96, weight: .black)
                drawViralText(
                    epNum,
                    in: CGRect(x: 48, y: 240, width: 460, height: 130),
                    font: epFont,
                    fillColor: UIColor(red: 1.0, green: 0.92, blue: 0.96, alpha: 1.0),
                    strokeColor: UIColor(red: 0.22, green: 0.05, blue: 0.14, alpha: 1.0),
                    strokeWidth: 14.0,
                    glowColor: UIColor(red: 1.0, green: 0.35, blue: 0.70, alpha: 0.90),
                    glowBlur: 16,
                    alignment: .left
                )

                // Bottom HUGE White text with vibrant Pink outline (CÙNG HÀN BETA)
                var botSize: CGFloat = 96
                if split.bottom.count > 14 { botSize = 78 }
                if split.bottom.count > 22 { botSize = 62 }
                let botFont = UIFont.systemFont(ofSize: botSize, weight: .black)
                drawViralText(
                    split.bottom,
                    in: CGRect(x: 28, y: 572, width: size.width - 56, height: 132),
                    font: botFont,
                    fillColor: .white,
                    strokeColor: UIColor(red: 0.94, green: 0.20, blue: 0.62, alpha: 1.0),
                    strokeWidth: 17.0,
                    glowColor: UIColor(red: 0.96, green: 0.15, blue: 0.58, alpha: 0.90),
                    glowBlur: 18,
                    alignment: .center
                )
            }
        }

        guard let jpegData = thumbImg.jpegData(compressionQuality: 0.92) else { return nil }
        do {
            try jpegData.write(to: outputURL, options: .atomic)
            return outputURL
        } catch {
            return nil
        }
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
        // Prefer well-lit colorful scenes (luma ~0.35..0.75), penalize near-black or washed-out white frames
        let lumaScore = 1.0 - abs(luma - 0.52) * 1.8
        return max(0.0, lumaScore) + colorfulness * 1.4
    }

    nonisolated private static func enhanceFrameColorPop(_ cgImage: CGImage) -> CGImage? {
        let ci = CIImage(cgImage: cgImage)
        guard let color = CIFilter(name: "CIColorControls") else { return nil }
        color.setValue(ci, forKey: kCIInputImageKey)
        color.setValue(1.22, forKey: kCIInputSaturationKey)
        color.setValue(1.12, forKey: kCIInputContrastKey)
        color.setValue(0.02, forKey: kCIInputBrightnessKey)
        guard let out = color.outputImage else { return nil }
        return sharedThumbCIContext.createCGImage(out, from: ci.extent)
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
