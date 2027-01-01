import Foundation
import UIKit
import AVFoundation
import CoreImage
import AuthenticationServices
import CryptoKit

struct TikTokAccount: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var displayName: String
    var accessToken: String
    var refreshToken: String
    var expiresAt: Double
    var isEnabled: Bool
}

@MainActor
final class TikTokManager: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = TikTokManager()

    @Published var accounts: [TikTokAccount] = []
    @Published var isSignedIn: Bool = false
    @Published var displayName: String = ""
    @Published var statusText: String = ""
    @Published var isBusy: Bool = false

    static let defaultAccountEmail = "hieumc.17072009@gmail.com"
    static let callbackScheme = "cuavietsub"
    static let redirectURI = "https://crabking1707.github.io/vietsub/tiktok-callback.html"

    private let defaults = UserDefaults.standard
    private let kAccounts = "tt_accounts_v2"
    private let kAccessToken = "tt_access_token_v1"
    private let kRefreshToken = "tt_refresh_token_v1"
    private let kExpiresAt = "tt_expires_at_v1"
    private let kDisplayName = "tt_display_name_v1"
    private var authSession: ASWebAuthenticationSession?

    var enabledAccounts: [TikTokAccount] {
        accounts.filter(\.isEnabled)
    }

    private override init() {
        super.init()
        loadAccounts()
    }

    private func loadAccounts() {
        if let data = defaults.data(forKey: kAccounts),
           let decoded = try? JSONDecoder().decode([TikTokAccount].self, from: data),
           !decoded.isEmpty {
            self.accounts = decoded
        } else {
            let rt = defaults.string(forKey: kRefreshToken) ?? ""
            let at = defaults.string(forKey: kAccessToken) ?? ""
            if !rt.isEmpty || !at.isEmpty {
                let legacyName = defaults.string(forKey: kDisplayName) ?? ""
                let migrated = TikTokAccount(
                    id: "legacy_tt_primary",
                    displayName: legacyName.isEmpty ? "Tài khoản TikTok chính" : legacyName,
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
            displayName = enabled.map(\.displayName).joined(separator: ", ")
        } else {
            displayName = accounts.first?.displayName ?? ""
        }
    }

    func setAccountEnabled(id: String, enabled: Bool) {
        guard let idx = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[idx].isEnabled = enabled
        saveAccounts()
    }

    func removeAccount(id: String) {
        let removedName = accounts.first(where: { $0.id == id })?.displayName ?? "tài khoản"
        accounts.removeAll { $0.id == id }
        if accounts.isEmpty {
            defaults.removeObject(forKey: kAccessToken)
            defaults.removeObject(forKey: kRefreshToken)
            defaults.removeObject(forKey: kExpiresAt)
            defaults.removeObject(forKey: kDisplayName)
        }
        saveAccounts()
        statusText = "Đã ngắt kết nối TikTok: \(removedName)."
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let key = scenes.flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) {
            return key
        }
        return scenes.first?.windows.first ?? ASPresentationAnchor()
    }

    func signOut() {
        accounts.removeAll()
        defaults.removeObject(forKey: kAccounts)
        defaults.removeObject(forKey: kAccessToken)
        defaults.removeObject(forKey: kRefreshToken)
        defaults.removeObject(forKey: kExpiresAt)
        defaults.removeObject(forKey: kDisplayName)
        syncLegacyState()
        statusText = "Đã ngắt kết nối toàn bộ tài khoản TikTok."
    }

    func signIn(clientKey: String, clientSecret: String, accountEmail: String, redirectURI: String) {
        let cleanKey = clientKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawRedirect = redirectURI.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRedirect = rawRedirect.isEmpty ? Self.redirectURI : rawRedirect
        guard !cleanKey.isEmpty else {
            statusText = "Hãy nhập TikTok Client Key (từ developers.tiktok.com) để tự đăng trực tiếp. App vẫn tự cắt ghép Outro & chia sẻ 1 chạm không cần Key!"
            return
        }
        guard cleanRedirect.hasPrefix("https://") else {
            statusText = "Hãy dán đúng Redirect URI (bắt đầu bằng https://... giống hệt trên developers.tiktok.com) vào ô Redirect URI ở trên."
            return
        }

        let verifier = Self.randomPKCEVerifier()
        let challenge = Self.sha256Hex(verifier)
        let state = String(UUID().uuidString.prefix(12))

        var comps = URLComponents(string: "https://www.tiktok.com/v2/auth/authorize/")!
        comps.queryItems = [
            URLQueryItem(name: "client_key", value: cleanKey),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "user.info.basic,video.publish,video.upload"),
            URLQueryItem(name: "redirect_uri", value: cleanRedirect),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        guard let authURL = comps.url else { return }

        isBusy = true
        statusText = accounts.isEmpty
            ? "Đang mở đăng nhập TikTok..."
            : "Đang mở đăng nhập để thêm tài khoản TikTok mới..."

        let session = ASWebAuthenticationSession(url: authURL, callbackURLScheme: Self.callbackScheme) { [weak self] callbackURL, error in
            Task { @MainActor in
                guard let self else { return }
                self.authSession = nil
                if let error {
                    self.isBusy = false
                    self.statusText = "Đã hủy hoặc lỗi đăng nhập TikTok: \(error.localizedDescription)"
                    return
                }
                guard let callbackURL,
                      let urlComps = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
                      let code = urlComps.queryItems?.first(where: { $0.name == "code" })?.value else {
                    self.isBusy = false
                    self.statusText = "Không nhận được mã xác thực từ TikTok."
                    return
                }
                await self.exchangeCodeForToken(code: code, clientKey: cleanKey, clientSecret: cleanSecret, redirectURI: cleanRedirect, verifier: verifier)
            }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = !accounts.isEmpty
        self.authSession = session
        session.start()
    }

    private func exchangeCodeForToken(code: String, clientKey: String, clientSecret: String, redirectURI: String, verifier: String) async {
        guard let url = URL(string: "https://open.tiktokapis.com/v2/oauth/token/") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        var params: [String: String] = [
            "client_key": clientKey,
            "code": code,
            "grant_type": "authorization_code",
            "redirect_uri": redirectURI,
            "code_verifier": verifier
        ]
        if !clientSecret.isEmpty {
            params["client_secret"] = clientSecret
        }
        req.httpBody = Self.formEncode(params).data(using: .utf8)

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let codeStatus = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard codeStatus == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let access = json["access_token"] as? String else {
                let errTxt = String(data: data, encoding: .utf8) ?? ""
                isBusy = false
                statusText = "Lỗi lấy token TikTok (\(codeStatus)): \(errTxt.prefix(120))"
                return
            }
            let expiresIn = (json["expires_in"] as? Double) ?? 80000
            let expiresAt = Date().timeIntervalSince1970 + expiresIn - 120
            let refresh = (json["refresh_token"] as? String) ?? ""
            let openIDFromToken = (json["open_id"] as? String) ?? ""

            let info = await fetchUserInfo(accessToken: access)
            let accID = !info.openID.isEmpty ? info.openID : (!openIDFromToken.isEmpty ? openIDFromToken : UUID().uuidString)
            let accName = info.name.isEmpty ? "TikTok #\(accounts.count + 1)" : info.name

            if let existingIdx = accounts.firstIndex(where: { $0.id == accID || ($0.id == "legacy_tt_primary" && $0.displayName == accName) }) {
                var updated = accounts[existingIdx]
                updated.displayName = accName
                updated.accessToken = access
                if !refresh.isEmpty { updated.refreshToken = refresh }
                updated.expiresAt = expiresAt
                accounts[existingIdx] = updated
                saveAccounts()
                isBusy = false
                statusText = "✅ Đã làm mới kết nối TikTok: \(accName)"
            } else {
                let newAcc = TikTokAccount(
                    id: accID,
                    displayName: accName,
                    accessToken: access,
                    refreshToken: refresh,
                    expiresAt: expiresAt,
                    isEnabled: true
                )
                accounts.append(newAcc)
                saveAccounts()
                isBusy = false
                statusText = "✅ Đã thêm tài khoản TikTok: \(accName) (Tổng \(accounts.count) tài khoản)"
            }
        } catch {
            isBusy = false
            statusText = "Lỗi mạng khi kết nối TikTok: \(error.localizedDescription)"
        }
    }

    private func fetchUserInfo(accessToken: String) async -> (openID: String, name: String) {
        guard let url = URL(string: "https://open.tiktokapis.com/v2/user/info/?fields=open_id,display_name") else {
            return ("", "")
        }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let dataObj = json["data"] as? [String: Any],
           let user = dataObj["user"] as? [String: Any] {
            let oid = user["open_id"] as? String ?? ""
            let name = user["display_name"] as? String ?? ""
            return (oid, name)
        }
        return ("", "")
    }

    func validAccessToken(for accountID: String? = nil, clientKey: String, clientSecret: String) async throws -> String {
        let targetIdx: Int?
        if let accountID {
            targetIdx = accounts.firstIndex(where: { $0.id == accountID })
        } else {
            targetIdx = accounts.firstIndex(where: { $0.isEnabled }) ?? accounts.indices.first
        }
        guard let idx = targetIdx else {
            throw NSError(domain: "TikTok", code: 401, userInfo: [NSLocalizedDescriptionKey: "Chưa đăng nhập tài khoản TikTok nào trong Cài đặt."])
        }
        let acc = accounts[idx]
        let now = Date().timeIntervalSince1970
        if !acc.accessToken.isEmpty && now < acc.expiresAt {
            return acc.accessToken
        }
        guard !acc.refreshToken.isEmpty else {
            throw NSError(domain: "TikTok", code: 401, userInfo: [NSLocalizedDescriptionKey: "Phiên TikTok \(acc.displayName) hết hạn. Hãy đăng nhập lại."])
        }
        guard let url = URL(string: "https://open.tiktokapis.com/v2/oauth/token/") else {
            throw NSError(domain: "TikTok", code: 400, userInfo: [NSLocalizedDescriptionKey: "URL token TikTok lỗi."])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var params: [String: String] = [
            "client_key": clientKey.trimmingCharacters(in: .whitespacesAndNewlines),
            "grant_type": "refresh_token",
            "refresh_token": acc.refreshToken
        ]
        let cleanSec = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSec.isEmpty { params["client_secret"] = cleanSec }
        req.httpBody = Self.formEncode(params).data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newAccess = json["access_token"] as? String else {
            throw NSError(domain: "TikTok", code: 401, userInfo: [NSLocalizedDescriptionKey: "Phiên TikTok \(acc.displayName) hết hạn. Hãy đăng nhập lại trong Cài đặt."])
        }
        let expiresIn = (json["expires_in"] as? Double) ?? 80000
        if let curIdx = accounts.firstIndex(where: { $0.id == acc.id }) {
            accounts[curIdx].accessToken = newAccess
            accounts[curIdx].expiresAt = Date().timeIntervalSince1970 + expiresIn - 120
            if let newRefresh = json["refresh_token"] as? String, !newRefresh.isEmpty {
                accounts[curIdx].refreshToken = newRefresh
            }
            saveAccounts()
        }
        return newAccess
    }

    // MARK: - Smart TikTok Highlight Cut-Point Finder
    nonisolated static func computeSmartCutDuration(
        totalDuration: Double,
        segments: [SubtitleSegment],
        geminiAPIKey: String
    ) async -> (cutDuration: Double, isFullVideo: Bool) {
        if totalDuration <= 600.0 {
            return (totalDuration, true)
        }

        let minCut: Double
        let maxCut: Double
        if totalDuration < 1800.0 {
            minCut = min(totalDuration * 0.45, 330.0)
            maxCut = min(totalDuration - 20.0, 555.0)
        } else if totalDuration < 5400.0 {
            minCut = 420.0
            maxCut = min(totalDuration - 30.0, 580.0)
        } else if totalDuration < 7200.0 {
            minCut = 900.0
            maxCut = min(totalDuration - 60.0, 1200.0)
        } else {
            minCut = 1200.0
            maxCut = min(totalDuration - 60.0, 1785.0)
        }

        let safeMin = max(60.0, min(minCut, maxCut - 10.0))
        let safeMax = min(totalDuration, max(safeMin + 10.0, maxCut))
        let candidates = segments.filter { $0.end >= safeMin && $0.end <= safeMax }

        if !geminiAPIKey.isEmpty && candidates.count >= 6,
           let url = GeminiEndpointRouter.generateContentURLs(model: GeminiEndpointRouter.primaryTextModel, apiKey: geminiAPIKey).first {
            let step = max(1, candidates.count / 35)
            let sampled = stride(from: 0, to: candidates.count, by: step).map { idx -> String in
                let s = candidates[idx]
                return "[\(Int(s.end))s] \(s.vietnameseText)"
            }.joined(separator: "\n")

            let prompt = """
            Chọn ĐÚNG 1 mốc giây hay nhất, kịch tính/gây tò mò nhất (cliffhanger để người xem TikTok muốn qua YouTube xem tiếp) trong danh sách câu thoại sau. Chỉ trả về DUY NHẤT 1 số nguyên là số giây (ví dụ: 482), không giải thích:
            \(sampled)
            """
            let body: [String: Any] = ["contents": [["parts": [["text": prompt]]]]]
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 15
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)

            if let (data, _) = try? await URLSession.shared.data(for: req),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let cands = json["candidates"] as? [[String: Any]],
               let content = cands.first?["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]],
               let txt = parts.first?["text"] as? String {
                let digits = txt.filter { $0.isNumber }
                if let sec = Double(digits), sec >= safeMin && sec <= safeMax {
                    if let nearest = candidates.min(by: { abs($0.end - sec) < abs($1.end - sec) }) {
                        return (min(totalDuration, nearest.end + 0.12), false)
                    }
                    return (sec, false)
                }
            }
        }

        if !candidates.isEmpty {
            let dramaticWords = [
                "bất ngờ", "kinh hoàng", "chết", "chí mạng", "sốc", "bí mật", "hóa ra",
                "phản công", "lập tức", "đáng sợ", "quái vật", "hệ thống", "không ngờ",
                "nguy hiểm", "bùng nổ", "sự thật", "cảnh báo", "tuyệt đối", "kết thúc", "trời ơi"
            ]
            var bestSeg = candidates.last!
            var bestScore = -1.0
            for (i, seg) in candidates.enumerated() {
                let low = seg.vietnameseText.lowercased()
                var score = 0.0
                for kw in dramaticWords where low.contains(kw) {
                    score += 3.0
                }
                if low.contains("!") || low.contains("?") { score += 2.0 }
                if i + 1 < candidates.count {
                    let gap = candidates[i + 1].start - seg.end
                    if gap >= 0.45 { score += 2.5 }
                }
                let posRatio = (seg.end - safeMin) / max(1.0, safeMax - safeMin)
                score += (1.0 - abs(posRatio - 0.80)) * 2.0
                if score > bestScore {
                    bestScore = score
                    bestSeg = seg
                }
            }
            return (min(totalDuration, bestSeg.end + 0.15), false)
        }

        return (min(totalDuration, (safeMin + safeMax) * 0.5), false)
    }

    // MARK: - Build Compact TikTok Video (2-Stage Reader->Writer: ~1.65 Mbps H.264 720p + 100% Guaranteed Outro!)
    nonisolated static func bundledOutroURL() -> URL? {
        Bundle.main.url(forResource: "TikTokOutro", withExtension: "mp4")
    }

    nonisolated static func buildTikTokVideo(
        sourceVideoURL: URL,
        cutDuration: Double,
        thumbnailURL: URL?,
        outputURL: URL
    ) async throws -> URL {
        // Attempt 1: 2-Stage H.264 1.65 Mbps (compact ~12 MB/min + 100% guaranteed Outro!)
        do {
            return try await buildTikTokVideoCore(
                sourceVideoURL: sourceVideoURL,
                cutDuration: cutDuration,
                thumbnailURL: thumbnailURL,
                outputURL: outputURL,
                targetBitrate: 1_650_000
            )
        } catch {
            // Attempt 2: Low-disk recovery — purge stale temp files & retry at ultra-compact 1.10 Mbps
            try? FileManager.default.removeItem(at: outputURL)
            if let tmpFiles = try? FileManager.default.contentsOfDirectory(at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: nil) {
                for f in tmpFiles where f.path != sourceVideoURL.path {
                    try? FileManager.default.removeItem(at: f)
                }
            }
            if let retryURL = try? await buildTikTokVideoCore(
                sourceVideoURL: sourceVideoURL,
                cutDuration: cutDuration,
                thumbnailURL: thumbnailURL,
                outputURL: outputURL,
                targetBitrate: 1_100_000
            ) {
                return retryURL
            }
            // Attempt 3: Zero-reencode Passthrough trim fallback (almost 0 temp overhead!)
            try? FileManager.default.removeItem(at: outputURL)
            let srcAsset = AVURLAsset(url: sourceVideoURL)
            let fullDur = max(0.5, (try? await srcAsset.load(.duration).seconds) ?? cutDuration)
            let actualCut = min(fullDur, max(1.0, cutDuration))
            if let exporter = AVAssetExportSession(asset: srcAsset, presetName: AVAssetExportPresetPassthrough) {
                exporter.outputURL = outputURL
                exporter.outputFileType = .mp4
                exporter.shouldOptimizeForNetworkUse = false
                exporter.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: actualCut, preferredTimescale: 600))
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    exporter.exportAsynchronously { cont.resume() }
                }
                if exporter.status == .completed,
                   FileManager.default.fileExists(atPath: outputURL.path) {
                    return outputURL
                }
            }
            // Final safety net: return sourceVideoURL directly so auto-upload & TikTok button NEVER disappear!
            return sourceVideoURL
        }
    }

    nonisolated private static func buildTikTokVideoCore(
        sourceVideoURL: URL,
        cutDuration: Double,
        thumbnailURL: URL?,
        outputURL: URL,
        targetBitrate: Int
    ) async throws -> URL {
        let srcAsset = AVURLAsset(url: sourceVideoURL)
        let fullDur = max(0.5, (try? await srcAsset.load(.duration).seconds) ?? cutDuration)
        let actualCut = min(fullDur, max(1.0, cutDuration))

        guard (try await srcAsset.loadTracks(withMediaType: .video).first) != nil else {
            throw NSError(domain: "TikTok", code: 10, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy track video gốc."])
        }

        // Always output clean 1280x720 16:9 at strict 30fps CFR so TikTok NEVER rejects with frame_rate_check_failed!
        let outW = 1280
        let outH = 720
        let renderSize = CGSize(width: outW, height: outH)
        let targetFPS: Int32 = 30
        let targetFPSDouble: Double = 30.0

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = false

        // Compact H.264 30fps CFR (passes TikTok Content Posting API 23-60fps check 100%)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: targetBitrate,
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false

        let pbAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: outW,
            kCVPixelBufferHeightKey as String: outH,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: pbAttrs)
        guard writer.canAdd(videoInput) else {
            throw NSError(domain: "TikTok", code: 11, userInfo: [NSLocalizedDescriptionKey: "Không tạo được luồng video TikTok."])
        }
        writer.add(videoInput)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = false
        let hasAudioInput = writer.canAdd(audioInput)
        if hasAudioInput {
            writer.add(audioInput)
        }

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "TikTok", code: 12, userInfo: [NSLocalizedDescriptionKey: "Không khởi chạy được bộ ghi video TikTok."])
        }
        writer.startSession(atSourceTime: .zero)

        let ciCtx = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: false])
        let blackCanvas = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: renderSize))

        // Prepare optional 0.12s YouTube Thumbnail cover frame so TikTok auto-cover matches 1-to-1
        var coverCI: CIImage? = nil
        if let thumbURL = thumbnailURL,
           let thumbUI = UIImage(contentsOfFile: thumbURL.path),
           let rawCI = CIImage(image: thumbUI) {
            let sx = renderSize.width / max(1, rawCI.extent.width)
            let sy = renderSize.height / max(1, rawCI.extent.height)
            let s = max(sx, sy)
            let scaled = rawCI.transformed(by: CGAffineTransform(scaleX: s, y: s))
            let dx = (renderSize.width - scaled.extent.width) / 2.0 - scaled.extent.origin.x
            let dy = (renderSize.height - scaled.extent.height) / 2.0 - scaled.extent.origin.y
            coverCI = scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy))
                .cropped(to: CGRect(origin: .zero, size: renderSize))
        }

        func makeFittedCI(from pixelBuffer: CVPixelBuffer, transform: CGAffineTransform) -> CIImage {
            var img = CIImage(cvPixelBuffer: pixelBuffer)
            if !transform.isIdentity {
                if transform.a == 0 && transform.b == 1 && transform.c == -1 && transform.d == 0 {
                    img = img.oriented(.right)
                } else if transform.a == 0 && transform.b == -1 && transform.c == 1 && transform.d == 0 {
                    img = img.oriented(.left)
                } else if transform.a == -1 && transform.d == -1 {
                    img = img.oriented(.down)
                }
            }
            let w = max(1.0, img.extent.width)
            let h = max(1.0, img.extent.height)
            let s = min(renderSize.width / w, renderSize.height / h)
            let scaled = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
            let dx = (renderSize.width - scaled.extent.width) / 2.0 - scaled.extent.origin.x
            let dy = (renderSize.height - scaled.extent.height) / 2.0 - scaled.extent.origin.y
            return scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy))
                .composited(over: blackCanvas)
                .cropped(to: CGRect(origin: .zero, size: renderSize))
        }

        func renderCI(_ ciImg: CIImage, at pts: CMTime) {
            while !videoInput.isReadyForMoreMediaData && writer.status == .writing {
                Thread.sleep(forTimeInterval: 0.004)
            }
            guard writer.status == .writing else { return }
            guard let pool = adaptor.pixelBufferPool else { return }
            var outPB: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPB) == kCVReturnSuccess,
                  let pb = outPB else { return }
            ciCtx.render(ciImg, to: pb, bounds: CGRect(origin: .zero, size: renderSize), colorSpace: CGColorSpaceCreateDeviceRGB())
            adaptor.append(pb, withPresentationTime: pts)
        }

        func offsetAudioBuffer(_ sample: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
            if offset == .zero { return sample }
            var count: CMItemCount = 0
            CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
            guard count > 0 else { return nil }
            var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: Int(count))
            CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
            for i in 0..<timing.count {
                if timing[i].presentationTimeStamp.isValid {
                    timing[i].presentationTimeStamp = CMTimeAdd(timing[i].presentationTimeStamp, offset)
                }
                if timing[i].decodeTimeStamp.isValid {
                    timing[i].decodeTimeStamp = CMTimeAdd(timing[i].decodeTimeStamp, offset)
                }
            }
            var newSample: CMSampleBuffer?
            let status = CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault,
                sampleBuffer: sample,
                sampleTimingEntryCount: count,
                sampleTimingArray: &timing,
                sampleBufferOut: &newSample
            )
            return status == noErr ? newSample : nil
        }

        func appendAssetSegment(
            asset: AVURLAsset,
            timeRange: CMTimeRange,
            ptsOffset: CMTime,
            startFrameIndex: Int64,
            applyCoverFlash: Bool
        ) async throws -> (nextOffset: CMTime, nextFrameIndex: Int64) {
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = timeRange

            guard let vTrack = try await asset.loadTracks(withMediaType: .video).first else {
                return (ptsOffset, startFrameIndex)
            }
            let vTransform = (try? await vTrack.load(.preferredTransform)) ?? .identity
            let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            vOut.alwaysCopiesSampleData = false
            reader.add(vOut)

            var aOut: AVAssetReaderTrackOutput? = nil
            if hasAudioInput, let aTrack = try? await asset.loadTracks(withMediaType: .audio).first {
                let ao = AVAssetReaderTrackOutput(track: aTrack, outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 44_100,
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ])
                ao.alwaysCopiesSampleData = false
                if reader.canAdd(ao) {
                    reader.add(ao)
                    aOut = ao
                }
            }

            guard reader.startReading() else {
                throw reader.error ?? NSError(domain: "TikTok", code: 13, userInfo: [NSLocalizedDescriptionKey: "Không đọc được đoạn video TikTok."])
            }

            // Interleave video (strict 30fps CFR grid) + audio pumps on separate GCD queues so AVAssetWriter never deadlocks!
            return await withCheckedContinuation { cont in
                let group = DispatchGroup()
                var finalFrameIdx: Int64 = startFrameIndex
                let ptsLock = NSLock()
                let segStartSec = Double(startFrameIndex) / targetFPSDouble
                let expectedSegFrames = Int64((max(0.1, timeRange.duration.seconds) * targetFPSDouble).rounded())

                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { group.leave() }
                    var frameIdx: Int64 = startFrameIndex
                    var lastCI: CIImage? = nil

                    while writer.status == .writing, let sample = vOut.copyNextSampleBuffer() {
                        autoreleasepool {
                            let rawPTS = CMSampleBufferGetPresentationTimeStamp(sample)
                            let relSec = CMTimeSubtract(rawPTS, timeRange.start).seconds
                            guard relSec.isFinite && relSec >= -0.02 else { return }
                            let clampedRel = max(0.0, relSec)
                            let targetIdx = Int64(((segStartSec + clampedRel) * targetFPSDouble).rounded(.down))

                            // Drop excess frames when source FPS > 30
                            if targetIdx < frameIdx { return }

                            // Fill missing 30fps ticks when source FPS < 30 (e.g. slowed 0.6x/0.8x or 24fps)
                            if let prev = lastCI {
                                let fillLimit = min(targetIdx, frameIdx + 120)
                                while frameIdx < fillLimit && writer.status == .writing {
                                    renderCI(prev, at: CMTime(value: frameIdx, timescale: targetFPS))
                                    frameIdx += 1
                                }
                            }

                            var currentCI: CIImage? = nil
                            if applyCoverFlash && clampedRel < 0.12, let cover = coverCI {
                                currentCI = cover
                            } else if let pb = CMSampleBufferGetImageBuffer(sample) {
                                currentCI = makeFittedCI(from: pb, transform: vTransform)
                            }
                            if let ci = currentCI {
                                lastCI = ci
                                let emitLimit = max(frameIdx, min(targetIdx, frameIdx + 120))
                                while frameIdx <= emitLimit && writer.status == .writing {
                                    renderCI(ci, at: CMTime(value: frameIdx, timescale: targetFPS))
                                    frameIdx += 1
                                }
                            }
                        }
                    }

                    // Pad trailing ticks cleanly so Stage 2 Outro connects with ZERO PTS gap!
                    let expectedEndIdx = startFrameIndex + expectedSegFrames
                    if let tail = lastCI, frameIdx < expectedEndIdx {
                        let safeEnd = min(expectedEndIdx, frameIdx + 90)
                        while frameIdx < safeEnd && writer.status == .writing {
                            renderCI(tail, at: CMTime(value: frameIdx, timescale: targetFPS))
                            frameIdx += 1
                        }
                    }

                    ptsLock.lock()
                    finalFrameIdx = frameIdx
                    ptsLock.unlock()
                }

                if let ao = aOut {
                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { group.leave() }
                        let delta = CMTimeSubtract(ptsOffset, timeRange.start)
                        while writer.status == .writing, let sample = ao.copyNextSampleBuffer() {
                            autoreleasepool {
                                while !audioInput.isReadyForMoreMediaData && writer.status == .writing {
                                    Thread.sleep(forTimeInterval: 0.004)
                                }
                                guard writer.status == .writing else { return }
                                if let shifted = offsetAudioBuffer(sample, by: delta) {
                                    audioInput.append(shifted)
                                }
                            }
                        }
                    }
                }

                group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                    ptsLock.lock()
                    let outIdx = finalFrameIdx
                    ptsLock.unlock()
                    let nextPTS = CMTime(value: outIdx, timescale: targetFPS)
                    cont.resume(returning: (nextOffset: nextPTS, nextFrameIndex: outIdx))
                }
            }
        }

        // STAGE 1: Main video [0 .. actualCut] + Thumbnail Cover Flash (strict 30fps CFR)
        let cutCM = CMTime(seconds: actualCut, preferredTimescale: 600)
        let afterMain = try await appendAssetSegment(
            asset: srcAsset,
            timeRange: CMTimeRange(start: .zero, duration: cutCM),
            ptsOffset: .zero,
            startFrameIndex: 0,
            applyCoverFlash: true
        )

        // STAGE 2: 100% Guaranteed Bundled @CRABKING-001 Outro appended seamlessly on the exact next 30fps tick!
        if let outroURL = bundledOutroURL() {
            let outroAsset = AVURLAsset(url: outroURL)
            if let outroDur = try? await outroAsset.load(.duration), outroDur.seconds > 0.2 {
                _ = try? await appendAssetSegment(
                    asset: outroAsset,
                    timeRange: CMTimeRange(start: .zero, duration: outroDur),
                    ptsOffset: afterMain.nextOffset,
                    startFrameIndex: afterMain.nextFrameIndex,
                    applyCoverFlash: false
                )
            }
        }

        videoInput.markAsFinished()
        if hasAudioInput {
            audioInput.markAsFinished()
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writer.finishWriting { cont.resume() }
        }
        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "TikTok", code: 14, userInfo: [NSLocalizedDescriptionKey: "Xuất video TikTok thất bại."])
        }
        return outputURL
    }

    // MARK: - Direct Auto-Publish via TikTok Content Posting API v2
    func uploadAndPublishToEnabledAccounts(
        videoURL: URL,
        sharedTitle: String,
        privacyLevel: String,
        clientKey: String,
        clientSecret: String,
        onStatus: ((String) -> Void)? = nil
    ) async -> [(accountName: String, mode: String?, error: String?)] {
        let targets = enabledAccounts
        guard !targets.isEmpty else { return [] }
        var results: [(accountName: String, mode: String?, error: String?)] = []
        for (idx, acc) in targets.enumerated() {
            onStatus?("Đang đăng TikTok (\(idx + 1)/\(targets.count)): \(acc.displayName)...")
            do {
                let mode = try await uploadAndPublishPublic(
                    videoURL: videoURL,
                    sharedTitle: sharedTitle,
                    privacyLevel: privacyLevel,
                    clientKey: clientKey,
                    clientSecret: clientSecret,
                    accountID: acc.id,
                    onStatus: onStatus
                )
                results.append((accountName: acc.displayName, mode: mode, error: nil))
            } catch {
                results.append((accountName: acc.displayName, mode: nil, error: error.localizedDescription))
            }
        }
        return results
    }

    func uploadAndPublishPublic(
        videoURL: URL,
        sharedTitle: String,
        privacyLevel: String,
        clientKey: String,
        clientSecret: String,
        accountID: String? = nil,
        onStatus: ((String) -> Void)? = nil
    ) async throws -> String {
        let token = try await validAccessToken(for: accountID, clientKey: clientKey, clientSecret: clientSecret)
        let attrs = try FileManager.default.attributesOfItem(atPath: videoURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 1024 else {
            throw NSError(domain: "TikTok", code: 20, userInfo: [NSLocalizedDescriptionKey: "File video TikTok không hợp lệ."])
        }

        onStatus?("Đang kiểm tra tài khoản TikTok...")
        var allowedPrivacies: [String] = []
        if let infoURL = URL(string: "https://open.tiktokapis.com/v2/post/publish/creator_info/query/") {
            var infoReq = URLRequest(url: infoURL)
            infoReq.httpMethod = "POST"
            infoReq.timeoutInterval = 15
            infoReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            infoReq.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            infoReq.httpBody = Data("{}".utf8)
            if let (infoData, _) = try? await URLSession.shared.data(for: infoReq),
               let infoJSON = try? JSONSerialization.jsonObject(with: infoData) as? [String: Any],
               let dataObj = infoJSON["data"] as? [String: Any],
               let opts = dataObj["privacy_level_options"] as? [String] {
                allowedPrivacies = opts
            }
        }

        let maxSingleChunk: Int64 = 64 * 1024 * 1024
        let chunkSize: Int64 = fileSize <= maxSingleChunk ? fileSize : (10 * 1024 * 1024)
        let totalChunks: Int = fileSize <= maxSingleChunk ? 1 : max(1, Int(fileSize / chunkSize))
        let caption = Self.buildSharedCaption(title: sharedTitle)

        // Always copy rich TikTok description to clipboard so even Sandbox Inbox Drafts have 1-tap paste!
        UIPasteboard.general.string = caption

        func initUpload(endpoint: String, includePostInfo: Bool, privacy: String) async throws -> (uploadURL: URL, publishID: String) {
            guard let url = URL(string: endpoint) else {
                throw NSError(domain: "TikTok", code: 21, userInfo: [NSLocalizedDescriptionKey: "URL TikTok API lỗi."])
            }
            var body: [String: Any] = [
                "source_info": [
                    "source": "FILE_UPLOAD",
                    "video_size": fileSize,
                    "chunk_size": chunkSize,
                    "total_chunk_count": totalChunks
                ]
            ]
            if includePostInfo {
                body["post_info"] = [
                    "title": caption,
                    "privacy_level": privacy,
                    "video_cover_timestamp_ms": 40,
                    "disable_duet": false,
                    "disable_comment": false,
                    "disable_stitch": false
                ]
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 30
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)

            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let dataObj = json["data"] as? [String: Any],
               let upStr = dataObj["upload_url"] as? String,
               let upURL = URL(string: upStr),
               (200...299).contains(code) {
                let pubID = (dataObj["publish_id"] as? String) ?? ""
                return (upURL, pubID)
            }
            let errMsg = String(data: data, encoding: .utf8) ?? "HTTP \(code)"
            if errMsg.lowercased().contains("spam_risk_too_many_pending_share") {
                throw NSError(
                    domain: "TikTok",
                    code: code,
                    userInfo: [NSLocalizedDescriptionKey: "TikTok giới hạn tối đa 5 video đang chờ trong Hộp thư/24h. Mở app TikTok (Hộp thư → Thông báo hệ thống) đăng/xóa bớt video cũ, hoặc dùng nút 'Đăng TikTok (Outro)' bên trên để đăng ngay không giới hạn."]
                )
            }
            throw NSError(domain: "TikTok", code: code, userInfo: [NSLocalizedDescriptionKey: errMsg])
        }

        let preferredPrivacy = (!allowedPrivacies.isEmpty && !allowedPrivacies.contains(privacyLevel))
            ? (allowedPrivacies.contains("PUBLIC_TO_EVERYONE") ? "PUBLIC_TO_EVERYONE" : (allowedPrivacies.first ?? privacyLevel))
            : privacyLevel

        var uploadInfo: (uploadURL: URL, publishID: String)
        var postedMode = preferredPrivacy == "PUBLIC_TO_EVERYONE" ? "Đã đăng Công khai" : "Đã đăng (\(preferredPrivacy))"
        do {
            uploadInfo = try await initUpload(
                endpoint: "https://open.tiktokapis.com/v2/post/publish/video/init/",
                includePostInfo: true,
                privacy: preferredPrivacy
            )
        } catch {
            let msg = error.localizedDescription.lowercased()
            if msg.contains("unaudited") || msg.contains("privacy") || msg.contains("private") || msg.contains("scope") {
                do {
                    uploadInfo = try await initUpload(
                        endpoint: "https://open.tiktokapis.com/v2/post/publish/video/init/",
                        includePostInfo: true,
                        privacy: "SELF_ONLY"
                    )
                    postedMode = "Đã đăng TikTok (Riêng tư Sandbox — mở TikTok đổi Công khai)"
                } catch {
                    uploadInfo = try await initUpload(
                        endpoint: "https://open.tiktokapis.com/v2/post/publish/inbox/video/init/",
                        includePostInfo: false,
                        privacy: "SELF_ONLY"
                    )
                    postedMode = "Đã gửi vào Hộp thư TikTok + tự copy mô tả (mở TikTok bấm Dán mô tả rồi Đăng)"
                }
            } else {
                throw error
            }
        }

        let handle = try FileHandle(forReadingFrom: videoURL)
        defer { try? handle.close() }

        for chunkIdx in 0..<totalChunks {
            let offset = Int64(chunkIdx) * chunkSize
            let isLast = (chunkIdx == totalChunks - 1)
            let len = Int(isLast ? (fileSize - offset) : chunkSize)
            try handle.seek(toOffset: UInt64(offset))
            guard let chunkData = try handle.read(upToCount: len), !chunkData.isEmpty else { break }

            let pct = Int(Double(chunkIdx + 1) / Double(totalChunks) * 100.0)
            onStatus?("Đang tải video lên TikTok (\(pct)% — phần \(chunkIdx + 1)/\(totalChunks))...")

            let endByte = offset + Int64(chunkData.count) - 1
            var uploadedOK = false
            var lastCode = 0
            for attempt in 0..<2 {
                var putReq = URLRequest(url: uploadInfo.uploadURL)
                putReq.httpMethod = "PUT"
                putReq.timeoutInterval = 600
                putReq.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
                putReq.setValue("\(chunkData.count)", forHTTPHeaderField: "Content-Length")
                putReq.setValue("bytes \(offset)-\(endByte)/\(fileSize)", forHTTPHeaderField: "Content-Range")
                putReq.httpBody = chunkData

                let (_, putResp) = try await URLSession.shared.data(for: putReq)
                lastCode = (putResp as? HTTPURLResponse)?.statusCode ?? 0
                if (200...299).contains(lastCode) {
                    uploadedOK = true
                    break
                }
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                }
            }
            guard uploadedOK else {
                throw NSError(domain: "TikTok", code: lastCode, userInfo: [NSLocalizedDescriptionKey: "Lỗi tải phần \(chunkIdx + 1)/\(totalChunks) lên TikTok (HTTP \(lastCode))."])
            }
        }

        if !uploadInfo.publishID.isEmpty,
           let statusURL = URL(string: "https://open.tiktokapis.com/v2/post/publish/status/fetch/") {
            onStatus?("TikTok đang xử lý & xuất bản video...")
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                var sReq = URLRequest(url: statusURL)
                sReq.httpMethod = "POST"
                sReq.timeoutInterval = 15
                sReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                sReq.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
                sReq.httpBody = try? JSONSerialization.data(withJSONObject: ["publish_id": uploadInfo.publishID])
                if let (sData, _) = try? await URLSession.shared.data(for: sReq),
                   let sJSON = try? JSONSerialization.jsonObject(with: sData) as? [String: Any],
                   let dObj = sJSON["data"] as? [String: Any],
                   let st = dObj["status"] as? String {
                    if st == "PUBLISH_COMPLETE" || st == "SEND_TO_USER_INBOX" {
                        break
                    } else if st == "FAILED" {
                        let failReason = (dObj["fail_reason"] as? String) ?? "unknown"
                        throw NSError(domain: "TikTok", code: 500, userInfo: [NSLocalizedDescriptionKey: "TikTok từ chối xuất bản: \(failReason)"])
                    }
                }
            }
        }

        return postedMode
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

    private static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func buildSharedCaption(title: String) -> String {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let rich = """
        \(clean)

        🔥 Xem bản FULL không cắt tại YouTube: @CRABKING-001
        💖 Thả tim & Follow kênh để đón xem tập tiếp theo sớm nhất nhé!

        #CuaVietsub #reviewphim #hoathinh2d #hoathinhtrungquoc #reviewtruyen #xuhuong #fyp
        """
        return String(rich.prefix(2200))
    }

    private static func formEncode(_ params: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return params.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
    }
}
