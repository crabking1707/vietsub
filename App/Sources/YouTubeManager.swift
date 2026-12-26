import Foundation
import UIKit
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
            let firstHook = segments.first(where: { $0.vietnameseText.count >= 12 })?.vietnameseText ?? fallbackBaseName
            coreTitle = String(firstHook.prefix(48)).capitalized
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

    // MARK: - Auto 1280x720 Cinematic YouTube Thumbnail Generator (2 Viral Styles)
    nonisolated static func generateThumbnail(
        videoURL: URL,
        headline: String,
        episodeText: String,
        badgeText: String,
        styleRaw: String,
        outputURL: URL
    ) async -> URL? {
        let asset = AVURLAsset(url: videoURL)
        let dur = (try? await asset.load(.duration).seconds) ?? 10.0
        let grabSec = min(max(1.5, dur * 0.24), max(1.5, dur - 1.0))

        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1280, height: 720)

        guard let cgImg = try? gen.copyCGImage(at: CMTime(seconds: grabSec, preferredTimescale: 600), actualTime: nil) else {
            return nil
        }

        let brand = badgeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Cua vietsub" : badgeText.trimmingCharacters(in: .whitespacesAndNewlines)
        let epNum = Self.resolveEpisodeString(episodeInput: episodeText, fallbackName: headline)
        let split = Self.splitHeadlineTwoParts(headline, brand: brand)
        let isEmerald = (styleRaw == ThumbnailStyle.neonEmerald.rawValue)

        let size = CGSize(width: 1280, height: 720)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        let thumbImg = renderer.image { ctx in
            let cg = ctx.cgContext
            // 1. Aspect-fill video frame
            let srcW = CGFloat(cgImg.width)
            let srcH = CGFloat(cgImg.height)
            let scale = max(size.width / max(1, srcW), size.height / max(1, srcH))
            let drawW = srcW * scale
            let drawH = srcH * scale
            UIImage(cgImage: cgImg).draw(in: CGRect(x: (size.width - drawW) / 2, y: (size.height - drawH) / 2, width: drawW, height: drawH))

            // 2. Top + Bottom cinematic dark gradients so typography pops cleanly
            let topGradColors = [UIColor.black.withAlphaComponent(0.78).cgColor, UIColor.clear.cgColor] as CFArray
            if let gTop = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: topGradColors, locations: [0.0, 0.36]) {
                cg.drawLinearGradient(gTop, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: size.height), options: [])
            }
            let botGradColors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.84).cgColor] as CFArray
            if let gBot = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: botGradColors, locations: [0.52, 1.0]) {
                cg.drawLinearGradient(gBot, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: size.height), options: [])
            }

            let centerPara = NSMutableParagraphStyle()
            centerPara.alignment = .center
            centerPara.lineBreakMode = .byTruncatingTail

            if isEmerald {
                // STYLE 2: Xanh Ngọc Huyền Ảo (giống Huyền Vũ Tứ Tượng - Khôi Phục Sơn Hải)
                let greenTint = [UIColor(red: 0.04, green: 0.28, blue: 0.10, alpha: 0.35).cgColor, UIColor.clear.cgColor] as CFArray
                if let gTint = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: greenTint, locations: [0.0, 0.6]) {
                    cg.drawLinearGradient(gTint, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: 0, y: 0), options: [])
                }

                // Top bold dual-color headline: Neon Green part1 + Crisp White part2
                let fullTop = "\(split.top) - \(split.bottom)"
                var topFontSize: CGFloat = 78
                if fullTop.count > 26 { topFontSize = 62 }
                if fullTop.count > 36 { topFontSize = 52 }
                let baseTopFont = UIFont.systemFont(ofSize: topFontSize, weight: .black)
                let italicTop = baseTopFont.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]).map { UIFont(descriptor: $0, size: topFontSize) } ?? baseTopFont

                let greenGlow = NSShadow()
                greenGlow.shadowColor = UIColor(red: 0.25, green: 1.0, blue: 0.20, alpha: 0.95)
                greenGlow.shadowOffset = .zero
                greenGlow.shadowBlurRadius = 18

                let attrFull = NSMutableAttributedString(string: "\(split.top) ", attributes: [
                    .font: italicTop,
                    .foregroundColor: UIColor(red: 0.56, green: 1.0, blue: 0.22, alpha: 1.0),
                    .strokeColor: UIColor.black,
                    .strokeWidth: -5.5,
                    .paragraphStyle: centerPara,
                    .shadow: greenGlow
                ])
                attrFull.append(NSAttributedString(string: "- \(split.bottom)", attributes: [
                    .font: italicTop,
                    .foregroundColor: UIColor.white,
                    .strokeColor: UIColor.black,
                    .strokeWidth: -5.5,
                    .paragraphStyle: centerPara,
                    .shadow: greenGlow
                ]))
                attrFull.draw(in: CGRect(x: 30, y: 24, width: size.width - 60, height: 150))

                // Bottom-left: "TỔNG HỢP" + HUGE Neon Green episode range + "── cua vietsub ──"
                let leftPara = NSMutableParagraphStyle()
                leftPara.alignment = .left
                let thFont = UIFont.systemFont(ofSize: 44, weight: .black)
                let thItalic = thFont.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]).map { UIFont(descriptor: $0, size: 44) } ?? thFont
                NSString(string: "TỔNG HỢP").draw(at: CGPoint(x: 52, y: 510), withAttributes: [
                    .font: thItalic,
                    .foregroundColor: UIColor.white,
                    .strokeColor: UIColor.black,
                    .strokeWidth: -5.0
                ])

                let epFont = UIFont.systemFont(ofSize: 98, weight: .black)
                let epItalic = epFont.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]).map { UIFont(descriptor: $0, size: 98) } ?? epFont
                NSString(string: epNum).draw(at: CGPoint(x: 46, y: 552), withAttributes: [
                    .font: epItalic,
                    .foregroundColor: UIColor(red: 0.52, green: 1.0, blue: 0.22, alpha: 1.0),
                    .strokeColor: UIColor.black,
                    .strokeWidth: -6.0,
                    .shadow: greenGlow
                ])

                NSString(string: "── \(brand.lowercased()) ──").draw(at: CGPoint(x: 60, y: 668), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 28, weight: .bold),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.92),
                    .strokeColor: UIColor.black,
                    .strokeWidth: -3.0
                ])
            } else {
                // STYLE 1: Đỏ Hồng Kinh Dị (giống Sinh Tồn Ký Túc Xá 1-21 Cùng Hàn Beta)
                let redGlow = NSShadow()
                redGlow.shadowColor = UIColor(red: 0.95, green: 0.08, blue: 0.08, alpha: 1.0)
                redGlow.shadowOffset = .zero
                redGlow.shadowBlurRadius = 22

                var topSize: CGFloat = 104
                if split.top.count > 18 { topSize = 84 }
                if split.top.count > 26 { topSize = 68 }
                let topFont = UIFont.systemFont(ofSize: topSize, weight: .black)

                // Outer crimson glow stroke + bright red-white horror fill
                NSString(string: split.top).draw(in: CGRect(x: 28, y: 22, width: size.width - 56, height: 155), withAttributes: [
                    .font: topFont,
                    .foregroundColor: UIColor(red: 1.0, green: 0.22, blue: 0.22, alpha: 1.0),
                    .strokeColor: UIColor(red: 0.55, green: 0.0, blue: 0.0, alpha: 1.0),
                    .strokeWidth: -7.5,
                    .paragraphStyle: centerPara,
                    .shadow: redGlow
                ])

                // Left episode number badge (e.g. "1-21") in crisp white-pink with bold dark outline
                let epShadow = NSShadow()
                epShadow.shadowColor = UIColor.black
                epShadow.shadowOffset = CGSize(width: 4, height: 4)
                epShadow.shadowBlurRadius = 6
                NSString(string: epNum).draw(at: CGPoint(x: 58, y: 228), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 88, weight: .black),
                    .foregroundColor: UIColor(red: 1.0, green: 0.90, blue: 0.94, alpha: 1.0),
                    .strokeColor: UIColor(red: 0.18, green: 0.05, blue: 0.12, alpha: 1.0),
                    .strokeWidth: -6.5,
                    .shadow: epShadow
                ])

                // Bottom HUGE White-to-Pink headline with thick hot-pink outline (e.g. "CÙNG HÀN BETA")
                let pinkGlow = NSShadow()
                pinkGlow.shadowColor = UIColor(red: 0.92, green: 0.16, blue: 0.52, alpha: 0.95)
                pinkGlow.shadowOffset = CGSize(width: 0, height: 4)
                pinkGlow.shadowBlurRadius = 16

                var botSize: CGFloat = 104
                if split.bottom.count > 15 { botSize = 84 }
                if split.bottom.count > 22 { botSize = 68 }
                let botFont = UIFont.systemFont(ofSize: botSize, weight: .black)

                NSString(string: split.bottom).draw(in: CGRect(x: 32, y: size.height - 155, width: size.width - 64, height: 140), withAttributes: [
                    .font: botFont,
                    .foregroundColor: UIColor(red: 1.0, green: 0.94, blue: 0.97, alpha: 1.0),
                    .strokeColor: UIColor(red: 0.85, green: 0.15, blue: 0.48, alpha: 1.0),
                    .strokeWidth: -7.5,
                    .paragraphStyle: centerPara,
                    .shadow: pinkGlow
                ])
            }
        }

        guard let jpegData = thumbImg.jpegData(compressionQuality: 0.90) else { return nil }
        do {
            try jpegData.write(to: outputURL, options: .atomic)
            return outputURL
        } catch {
            return nil
        }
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
