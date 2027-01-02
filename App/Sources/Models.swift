import Foundation
import SwiftUI

struct SubtitleSegment: Identifiable, Codable, Sendable {
    let id: UUID
    var start: Double
    var end: Double
    var sourceText: String
    var vietnameseText: String
    var audioFileName: String?

    init(id: UUID = UUID(), start: Double, end: Double, sourceText: String, vietnameseText: String, audioFileName: String? = nil) {
        self.id = id
        self.start = start
        self.end = end
        self.sourceText = sourceText
        self.vietnameseText = vietnameseText
        self.audioFileName = audioFileName
    }
}

enum LibraryFolder: String, CaseIterable, Identifiable {
    case completed = "Video Đã Xong"
    case tiktok = "TikTok"
    case facebook = "Facebook"
    case downloaded = "Đã Tải"
    case subtitles = "Phụ Đề SRT"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .completed: return "film.stack.fill"
        case .tiktok: return "music.note.tv.fill"
        case .facebook: return "globe"
        case .downloaded: return "arrow.down.circle.fill"
        case .subtitles: return "captions.bubble.fill"
        }
    }
}

struct SavedMediaItem: Identifiable, Hashable {
    let id: UUID
    let url: URL
    let name: String
    let sizeBytes: Int64
    let createdAt: Date
    let durationSeconds: Double
    let folder: LibraryFolder

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    var formattedDuration: String {
        guard durationSeconds > 0 else { return "" }
        let total = Int(durationSeconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

enum RecognitionMode: String, CaseIterable, Identifiable, Sendable {
    case autoTurbo = "Tự động Siêu Tốc (Quét sub + Giọng)"
    case ocrOnly = "Chỉ quét sub gốc (Nhanh nhất cho phim Trung)"
    case speechOnly = "Chỉ nhận diện giọng nói (WSOLA 0.6× + AI STT)"
    var id: String { rawValue }
}

enum VoiceEngineMode: String, CaseIterable, Identifiable, Sendable {
    case edgeDirect = "Giọng Review Neural Trực Tiếp trên iPhone (Không cần Colab)"
    case geminiDirect = "Giọng AI Review Trực Tiếp (Gemini API Key)"
    case reviewServer = "Giọng Review qua Server Colab (Tùy chọn)"
    case iosOffline = "Giọng iPhone Offline (Không cần mạng)"
    var id: String { rawValue }
}

enum ProcessingStage: String, Sendable {
    case idle = "Sẵn sàng"
    case preparing = "Đang phân tích video..."
    case transcribing = "Bước 1/4: Quét sub / tách thoại"
    case translating = "Bước 2/4: Dịch siêu tốc tiếng Việt"
    case dubbing = "Bước 3/4: Lồng tiếng chuẩn Review Truyện"
    case rendering = "Bước 4/4: Đồng bộ & Xuất GPU siêu tốc"
    case merging = "Đang ghép video hoàn chỉnh..."
    case publishingYouTube = "Đang tạo Thumbnail & đăng YouTube..."
    case publishingTikTok = "Đang cắt ghép Outro & đăng TikTok..."
    case publishingFacebook = "Đang cắt ghép Outro 5s & đăng Facebook..."
    case completed = "Hoàn tất!"
    case failed = "Có lỗi xảy ra"
    case cancelled = "Đã dừng"

    var stepIndex: Int {
        switch self {
        case .transcribing: return 1
        case .translating: return 2
        case .dubbing: return 3
        case .rendering, .merging, .publishingYouTube, .publishingTikTok, .completed: return 4
        default: return 0
        }
    }
}

enum ThumbnailStyle: String, CaseIterable, Identifiable {
    case tuTienRed = "Tu Tiên Đỏ Rực (Chữ Nghiêng Glow Đỏ)"
    case mangaMultiGlow = "Manga Chia Khung (Glow Vàng-Tím-Đỏ)"
    case neonAnime3D = "Neon Anime 3D (Khung Glow Xanh-Tím + Chữ 3 Màu)"
    case viralBrushRedYellow = "Viral Brush Đỏ-Vàng (Cọ Quẹt + Full Version)"
    case aiAnimePro = "AI 4K 16:9 (Gemini Chỉnh Nét + Đổi Chữ & Màu)"
    case crimsonPink = "Đỏ Hồng (Sinh Tồn / Kinh Dị)"
    case neonEmerald = "Xanh Ngọc (Huyền Ảo / Sơn Hải)"
    case goldenFlame = "Vàng Lửa (Hành Động / Tu Tiên)"

    var id: String { rawValue }

    var shortName: String {
        switch self {
        case .tuTienRed: return "Tu Tiên Đỏ"
        case .mangaMultiGlow: return "Manga Đa Sắc"
        case .neonAnime3D: return "Neon Anime 3D"
        case .viralBrushRedYellow: return "Viral Đỏ-Vàng"
        case .aiAnimePro: return "AI 4K 16:9"
        case .crimsonPink: return "Đỏ Hồng"
        case .neonEmerald: return "Xanh Ngọc"
        case .goldenFlame: return "Vàng Lửa"
        }
    }
}

enum ExportResolution: String, CaseIterable, Identifiable {
    case hd720 = "720p (Siêu nhanh - Video 1-2 tiếng)"
    case fullHD = "1080p (Nét cao)"
    var id: String { rawValue }
}


struct BackgroundMusicTrack: Identifiable, Codable, Equatable {
    let id: String
    var title: String
    var fileName: String
    var isBundled: Bool

    var resolvedURL: URL? {
        if isBundled {
            let base = (fileName as NSString).deletingPathExtension
            let ext = (fileName as NSString).pathExtension
            let finalExt = ext.isEmpty ? "m4a" : ext
            if let u = Bundle.main.url(forResource: base, withExtension: finalExt) { return u }
            if let u = Bundle.main.url(forResource: base, withExtension: finalExt, subdirectory: "Resources") { return u }
            if let resDir = Bundle.main.resourceURL {
                let candidate = resDir.appendingPathComponent(fileName)
                if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            }
            return nil
        }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("NhacNen", isDirectory: true)
        let url = dir.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static let bundledPresets: [BackgroundMusicTrack] = [
        BackgroundMusicTrack(
            id: "bundled_vu_ai",
            title: "Vũ Ái Remix — Châu Kiệt Luân",
            fileName: "BGM_VuAi_Remix.m4a",
            isBundled: true
        ),
        BackgroundMusicTrack(
            id: "bundled_bien_hoa",
            title: "Biển Hoa Remix — Châu Kiệt Luân",
            fileName: "BGM_BienHoa_Remix.m4a",
            isBundled: true
        ),
        BackgroundMusicTrack(
            id: "bundled_anh_la_ai_da_lo_yeu",
            title: "Anh Là Ai × Đã Lỡ Yêu Em Nhiều (Pegasus Mashup)",
            fileName: "BGM_AnhLaAi_DaLoYeuEmNhieu.m4a",
            isBundled: true
        ),
        BackgroundMusicTrack(
            id: "bundled_day_bien",
            title: "Đáy Biển (海底) — Nhất Chi Lựu Liên",
            fileName: "BGM_DayBien_NhatChiLuuLien.m4a",
            isBundled: true
        )
    ]
}


final class GeminiKeyPool: @unchecked Sendable {
    static let shared = GeminiKeyPool()
    private let lock = NSLock()
    private var rateLimitedUntil: [String: Date] = [:]

    func markRateLimited(_ key: String, cooldownSeconds: TimeInterval = 65) {
        lock.lock()
        rateLimitedUntil[key] = Date().addingTimeInterval(cooldownSeconds)
        lock.unlock()
    }

    func orderedKeys(from keys: [String]) -> [String] {
        let now = Date()
        lock.lock()
        var ready: [String] = []
        var cooled: [(key: String, until: Date)] = []
        for k in keys {
            if let until = rateLimitedUntil[k], until > now {
                cooled.append((k, until))
            } else {
                ready.append(k)
            }
        }
        lock.unlock()
        let sortedCooled = cooled.sorted { $0.until < $1.until }.map(\.key)
        return ready + sortedCooled
    }
}

enum GeminiEndpointRouter {
    /// Active Gemini text/multimodal models ordered by verified speed & Free Tier reliability (2027+).
    static let preferredTextModels: [String] = [
        "gemini-3.5-flash-lite",
        "gemini-3.8-flash",
        "gemini-2.5-flash-lite"
    ]
    static let primaryTextModel: String = "gemini-3.5-flash-lite"

    /// Splits a single or multi-line/comma-separated Gemini API key string into clean unique keys.
    static func splitKeys(_ raw: String) -> [String] {
        let parts = raw.components(separatedBy: CharacterSet(charactersIn: "\n\r,;"))
        var seen = Set<String>()
        var result: [String] = []
        for p in parts {
            let trimmed = p.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !seen.contains(trimmed) {
                seen.insert(trimmed)
                result.append(trimmed)
            }
        }
        return result
    }

    static func orderedActiveKeys(from raw: String) -> [String] {
        return GeminiKeyPool.shared.orderedKeys(from: splitKeys(raw))
    }

    static func markRateLimited(_ key: String, cooldownSeconds: TimeInterval = 65) {
        GeminiKeyPool.shared.markRateLimited(key, cooldownSeconds: cooldownSeconds)
    }

    /// Tries all available API keys + models + endpoints with automatic 429 key-failover and 404 model-fallback.
    static func postGenerateContent(
        models: [String] = preferredTextModels,
        apiKey: String,
        bodyData: Data?,
        timeoutInterval: TimeInterval = 18
    ) async -> (data: Data?, statusCode: Int, modelUsed: String?, surface: String?, errorMessage: String?) {
        let keys = orderedActiveKeys(from: apiKey)
        guard !keys.isEmpty, let payload = bodyData else {
            return (nil, 0, nil, nil, nil)
        }
        var lastCode = 0
        var lastErrorMessage: String? = nil

        for key in keys {
            var keyExhausted = false
            for model in models {
                if keyExhausted { break }
                let urls = generateContentURLsForSingleKey(model: model, singleKey: key)
                for url in urls {
                    var req = URLRequest(url: url)
                    req.httpMethod = "POST"
                    req.timeoutInterval = timeoutInterval
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = payload
                    do {
                        let (data, resp) = try await URLSession.shared.data(for: req)
                        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                        lastCode = code
                        if (200...299).contains(code) {
                            let surface = url.host?.contains("aiplatform") == true ? "Vertex AI Express" : "Google AI Studio"
                            return (data, code, model, surface, nil)
                        }
                        if let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                           let errObj = j["error"] as? [String: Any],
                           let msg = errObj["message"] as? String, !msg.isEmpty {
                            lastErrorMessage = msg
                        }
                        if code == 429 || code == 403 {
                            markRateLimited(key)
                            keyExhausted = true
                            break
                        }
                    } catch {
                        if lastCode == 0 { lastCode = -1 }
                    }
                }
            }
        }
        return (nil, lastCode, nil, nil, lastErrorMessage)
    }

    static func generateContentURLsForSingleKey(model: String, singleKey: String) -> [URL] {
        let cleaned = singleKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              let encoded = cleaned.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return []
        }
        var urls: [URL] = []
        if cleaned.hasPrefix("AQ.") {
            if let u1 = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent?key=\(encoded)") {
                urls.append(u1)
            }
            if let u2 = URL(string: "https://aiplatform.googleapis.com/v1/publishers/google/models/\(model):generateContent?key=\(encoded)") {
                urls.append(u2)
            }
        } else {
            if let u = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent?key=\(encoded)") {
                urls.append(u)
            }
        }
        return urls
    }

    /// Returns candidate generateContent URLs using the highest-priority non-rate-limited API key.
    static func generateContentURLs(model: String, apiKey: String) -> [URL] {
        guard let activeKey = orderedActiveKeys(from: apiKey).first else {
            return []
        }
        return generateContentURLsForSingleKey(model: model, singleKey: activeKey)
    }
}

enum AITranslationStyle: String, CaseIterable, Identifiable, Sendable {
    case storytelling = "Kể chuyện, review mượt mà (Storytelling)"
    case casual = "Gần gũi, đời thường (TikTok / Vlog / Reels)"
    case podcast = "Chia sẻ kiến thức, podcast thân thiện"
    case genz = "Hài hước, trẻ trung (Gen Z)"
    var id: String { rawValue }

    var promptDescription: String {
        switch self {
        case .casual:
            return "Gần gũi, đời thường như người Việt nói chuyện ngoài đời trên TikTok/Vlog/Reels. Tự nhiên, ấm áp, dễ nghe, không kiểu cách sách vở."
        case .storytelling:
            return "Kể chuyện, review mượt mà, giàu cảm xúc, nhịp câu uyển chuyển và cuốn hút người xem."
        case .podcast:
            return "Chia sẻ kiến thức thân thiện, điềm đạm, mạch lạc như cuộc trò chuyện podcast chuyên nghiệp nhưng vẫn gần gũi."
        case .genz:
            return "Trẻ trung, hài hước, bắt trend nhẹ nhàng đúng chất Gen Z Việt Nam nhưng vẫn dễ hiểu, không lố hay gượng gạo."
        }
    }
}

enum CloudTurboMode: String, CaseIterable, Identifiable, Sendable {
    case fullCloudGPU = "Full Cloud GPU (Server T4 trọn gói 15–20×)"
    case hybridAudio = "Lai Máy + Cloud (Server tách thoại & giọng, iPhone dựng)"
    case off = "Chỉ dùng iPhone (Hyper-Turbo 5–8×)"
    var id: String { rawValue }
}

final class AppSettings: ObservableObject {
    @AppStorage("watermarkText") var watermarkText: String = "Cua vietsub"
    @AppStorage("showWatermark") var showWatermark: Bool = true
    @AppStorage("watermarkXRatio_v1") var watermarkXRatio: Double = 0.024
    @AppStorage("watermarkYRatio_v1") var watermarkYRatio: Double = 0.028
    @AppStorage("sourceLanguage") var sourceLanguage: String = "zh-CN"
    @AppStorage("recognitionMode") var recognitionMode: String = RecognitionMode.autoTurbo.rawValue
    @AppStorage("speechRate") var speechRate: Double = 0.55
    @AppStorage("bgmVolume") var bgmVolume: Double = 0.16
    @AppStorage("blurTopRatio") var blurTopRatio: Double = 0.79
    @AppStorage("blurHeightRatio") var blurHeightRatio: Double = 0.145
    @AppStorage("chunkMinutes_v2") var chunkMinutes: Int = 5
    @AppStorage("exportQuality") var exportQuality: String = ExportResolution.hd720.rawValue
    // Hyper-Turbo 5-8x On-Device + 15-20x Hybrid Cloud GPU (Colab T4)
    @AppStorage("turboRenderMode_v3") var turboRenderMode: Bool = true
    @AppStorage("cloudTurboServerURL_v3") var cloudTurboServerURL: String = ""
    @AppStorage("cloudTurboMode_v3") var cloudTurboMode: String = CloudTurboMode.off.rawValue
    // Laptop Render Server (LAN Wi-Fi Bước 4: dùng CPU/GPU laptop xuất MP4)
    @AppStorage("useLaptopRenderServer_v1") var useLaptopRenderServer: Bool = false
    @AppStorage("laptopRenderServerURL_v1") var laptopRenderServerURL: String = ""
    // AI Dich Tieng Viet Tu Nhien (tich hop tu engine CapCut AI Sliding-Context)
    @AppStorage("aiTranslateStyle_v3") var aiTranslateStyle: String = AITranslationStyle.storytelling.rawValue
    @AppStorage("aiTranslatePronouns_v3") var aiTranslatePronouns: String = ""
    @AppStorage("aiTightDuration_v3") var aiTightDuration: Bool = true
    // Cloudflare Workers AI Thumbnail Generator (10,000 Neurons/day free)
    @AppStorage("cloudflareAPIToken_v1") var cloudflareAPIToken: String = ""
    @AppStorage("cloudflareAccountID_v1") var cloudflareAccountID: String = ""
    @AppStorage("aiAntiRepeat_v3") var aiAntiRepeat: Bool = true
    @AppStorage("geminiAPIKey") var geminiAPIKey: String = ""
    @AppStorage("geminiBackupAPIKeys_v1") var geminiBackupAPIKeys: String = ""

    var backupGeminiKeyList: [String] {
        GeminiEndpointRouter.splitKeys(geminiBackupAPIKeys)
    }

    var allGeminiAPIKeys: String {
        let combined = ([geminiAPIKey] + backupGeminiKeyList)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        let unique = combined.filter { seen.insert($0).inserted }
        return unique.joined(separator: "\n")
    }
    @AppStorage("voiceIdentifier") var voiceIdentifier: String = ""

    // Pro Vietnamese Review Storytelling Voice — Direct on iPhone by default (ZERO Colab!)
    @AppStorage("voiceEngineMode_v2") var voiceEngineMode: String = VoiceEngineMode.edgeDirect.rawValue
    @AppStorage("reviewVoiceServerURL") var reviewVoiceServerURL: String = ""
    @AppStorage("reviewNeuralVoice") var reviewNeuralVoice: String = "tiktok:BV074_streaming"
    @AppStorage("reviewPitchHz") var reviewPitchHz: Int = 0
    @AppStorage("tiktokTTSSessionID") var tiktokTTSSessionID: String = ""
    @AppStorage("geminiTTSVoice") var geminiTTSVoice: String = "Charon"

    // Automatically slow down video (0.6x-0.8x) when needed so Vietnamese voiceover stays natural & never rushed!
    @AppStorage("slowDownVideoToMatchVoice_v3") var slowDownVideoToMatchVoice: Bool = true
    @AppStorage("defaultVideoSpeed_v2") var defaultVideoSpeed: Double = 0.8

    // YouTube Auto-Publish (Official Google OAuth 2.0 — never stores passwords!)
    @AppStorage("autoUploadYouTube") var autoUploadYouTube: Bool = true
    @AppStorage("autoUploadYouTubeShorts_v1") var autoUploadYouTubeShorts: Bool = false
    @AppStorage("youtubeOAuthClientID") var youtubeOAuthClientID: String = "525660306074-igoq14001guqdrcrjjmpt67m3r43b9j1.apps.googleusercontent.com"
    @AppStorage("youtubePrivacyStatus") var youtubePrivacyStatus: String = "public"
    @AppStorage("youtubeEpisode") var youtubeEpisode: String = "1-21"
    @AppStorage("youtubeSeriesTitle") var youtubeSeriesTitle: String = ""
    @AppStorage("thumbnailStyle") var thumbnailStyle: String = ThumbnailStyle.tuTienRed.rawValue
    @AppStorage("aiThumbnailPrompt_v2") var aiThumbnailPrompt: String = "chỉnh ảnh 4k, đổi phông chữ và màu để làm nổi bật và thu hút người xem, tỷ lệ 16:9, mà không đổi cấu trúc ảnh"

    // TikTok Auto-Cut + Default Outro + Shared YouTube Title/Thumbnail + Public Auto-Publish
    @AppStorage("autoUploadTikTok") var autoUploadTikTok: Bool = true
    @AppStorage("tiktokAccountEmail") var tiktokAccountEmail: String = "hieumc.17072009@gmail.com"
    @AppStorage("tiktokClientKey") var tiktokClientKey: String = ""
    @AppStorage("tiktokClientSecret") var tiktokClientSecret: String = ""
    @AppStorage("tiktokRedirectURI") var tiktokRedirectURI: String = "https://crabking1707.github.io/vietsub/tiktok-callback.html"
    @AppStorage("tiktokPrivacyLevel") var tiktokPrivacyLevel: String = "PUBLIC_TO_EVERYONE"
    @AppStorage("autoUploadFacebook_v1") var autoUploadFacebook: Bool = false
    @AppStorage("facebookPageID_v1") var facebookPageID: String = ""
    @AppStorage("facebookPageAccessToken_v1") var facebookPageAccessToken: String = ""
    @AppStorage("facebookPageName_v1") var facebookPageName: String = ""

    // Custom Background Music Playlist (ordered + auto-loop across full video)
    @AppStorage("enableCustomMusic") var enableCustomMusic: Bool = false
    @AppStorage("customMusicVolume") var customMusicVolume: Double = 0.20
    @AppStorage("customMusicPlaylistJSON") var customMusicPlaylistJSON: String = ""

    var selectedMusicTracks: [BackgroundMusicTrack] {
        get {
            guard !customMusicPlaylistJSON.isEmpty,
                  let data = customMusicPlaylistJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([BackgroundMusicTrack].self, from: data) else {
                return []
            }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue),
               let str = String(data: data, encoding: .utf8) {
                customMusicPlaylistJSON = str
            }
        }
    }

    func resolvedCustomMusicURLs() -> [URL] {
        guard enableCustomMusic else { return [] }
        let tracks = selectedMusicTracks.isEmpty ? BackgroundMusicTrack.bundledPresets : selectedMusicTracks
        return tracks.compactMap { $0.resolvedURL }
    }
}
