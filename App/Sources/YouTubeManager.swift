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

    // MARK: - Auto Title, Description & Tags Generator
    nonisolated static func generateMetadata(
        segments: [SubtitleSegment],
        watermarkText: String,
        fallbackBaseName: String,
        geminiAPIKey: String
    ) async -> YouTubeMetadata {
        let brand = watermarkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Cua vietsub" : watermarkText
        let sampleScript = segments.prefix(35).map(\.vietnameseText).joined(separator: " ")

        if !geminiAPIKey.isEmpty && !sampleScript.isEmpty,
           let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent?key=\(geminiAPIKey)") {
            let prompt = """
            Dựa vào đoạn kịch bản review truyện sau, hãy tạo tiêu đề YouTube thật cuốn hút (dưới 88 ký tự, có tiền tố [\(brand)]) và mô tả ngắn 3-4 dòng hấp dẫn kèm hashtag.
            Trả về đúng JSON hợp lệ dạng: {"title":"...","description":"...","tags":["...","..."]}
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
                   let obj = try? JSONSerialization.jsonObject(with: jData) as? [String: Any],
                   let t = obj["title"] as? String,
                   let d = obj["description"] as? String {
                    let tags = (obj["tags"] as? [String]) ?? ["cuavietsub", "reviewtruyen", "vietsub", "longtieng"]
                    return YouTubeMetadata(title: String(t.prefix(98)), description: d, tags: tags)
                }
            }
        }

        // Fast built-in offline metadata generator
        let firstHook = segments.first(where: { $0.vietnameseText.count >= 14 })?.vietnameseText ?? fallbackBaseName
        let shortHook = String(firstHook.prefix(62))
        let title = String("[\(brand)] \(shortHook) | Review Truyện Hay".prefix(98))
        let previewLines = segments.prefix(6).map(\.vietnameseText).joined(separator: " ")
        let desc = """
        \(title)

        Tóm tắt mở đầu:
        \(previewLines)

        Cảm ơn các bạn đã xem video trên kênh \(brand)! Nhớ nhấn Đăng Ký và bật chuông để đón xem các tập mới nhất nhé.

        #cuavietsub #reviewtruyen #truyentranh #vietsub #longtieng
        """
        return YouTubeMetadata(
            title: title,
            description: desc,
            tags: ["cuavietsub", "review truyen", "truyen tranh", "vietsub", "long tieng"]
        )
    }

    // MARK: - Auto 1280x720 YouTube Thumbnail Generator
    nonisolated static func generateThumbnail(
        videoURL: URL,
        headline: String,
        badgeText: String,
        outputURL: URL
    ) async -> URL? {
        let asset = AVURLAsset(url: videoURL)
        let dur = (try? await asset.load(.duration).seconds) ?? 10.0
        let grabSec = min(max(1.5, dur * 0.22), max(1.5, dur - 1.0))

        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1280, height: 720)

        guard let cgImg = try? gen.copyCGImage(at: CMTime(seconds: grabSec, preferredTimescale: 600), actualTime: nil) else {
            return nil
        }

        let size = CGSize(width: 1280, height: 720)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        let thumbImg = renderer.image { ctx in
            let rect = CGRect(origin: .zero, size: size)
            // Aspect-fill frame
            let srcW = CGFloat(cgImg.width)
            let srcH = CGFloat(cgImg.height)
            let scale = max(size.width / max(1, srcW), size.height / max(1, srcH))
            let drawW = srcW * scale
            let drawH = srcH * scale
            UIImage(cgImage: cgImg).draw(in: CGRect(x: (size.width - drawW) / 2, y: (size.height - drawH) / 2, width: drawW, height: drawH))

            // Bottom cinematic gradient for bold readable headline
            let colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.86).cgColor] as CFArray
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.35, 1.0]) {
                ctx.cgContext.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: size.height), options: [])
            }

            // Top-left channel badge
            let badge = (badgeText.isEmpty ? "CUA VIETSUB" : badgeText).uppercased()
            let badgeAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 34, weight: .black),
                .foregroundColor: UIColor.white
            ]
            let bSize = NSString(string: badge).size(withAttributes: badgeAttrs)
            let pillRect = CGRect(x: 42, y: 36, width: bSize.width + 44, height: bSize.height + 20)
            let pillPath = UIBezierPath(roundedRect: pillRect, cornerRadius: 16)
            UIColor(red: 0.90, green: 0.12, blue: 0.22, alpha: 0.95).setFill()
            pillPath.fill()
            NSString(string: badge).draw(at: CGPoint(x: pillRect.minX + 22, y: pillRect.minY + 10), withAttributes: badgeAttrs)

            // Big yellow-white outlined YouTube headline at bottom
            let cleanTitle = headline
                .replacingOccurrences(of: "[\(badgeText)]", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .uppercased()
            let shortTitle = String(cleanTitle.prefix(54))

            let para = NSMutableParagraphStyle()
            para.alignment = .center
            para.lineBreakMode = .byWordWrapping

            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black
            shadow.shadowOffset = CGSize(width: 4, height: 4)
            shadow.shadowBlurRadius = 6

            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 64, weight: .black),
                .foregroundColor: UIColor(red: 1.0, green: 0.92, blue: 0.20, alpha: 1.0),
                .strokeColor: UIColor.black,
                .strokeWidth: -6.0,
                .paragraphStyle: para,
                .shadow: shadow
            ]
            NSString(string: shortTitle).draw(in: CGRect(x: 56, y: size.height - 220, width: size.width - 112, height: 195), withAttributes: titleAttrs)
        }

        guard let jpegData = thumbImg.jpegData(compressionQuality: 0.88) else { return nil }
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
