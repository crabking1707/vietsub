import Foundation
import SwiftUI

struct SubtitleSegment: Identifiable, Codable {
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
    case subtitles = "Phụ Đề SRT"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .completed: return "film.stack.fill"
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

enum RecognitionMode: String, CaseIterable, Identifiable {
    case autoTurbo = "Tự động Siêu Tốc (Quét sub + Giọng)"
    case ocrOnly = "Chỉ quét sub gốc (Nhanh nhất cho phim Trung)"
    case speechOnly = "Chỉ nhận diện giọng nói (Video không có sub)"
    var id: String { rawValue }
}

enum ProcessingStage: String {
    case idle = "Sẵn sàng"
    case preparing = "Đang phân tích video..."
    case transcribing = "Bước 1/4: Quét sub / tách thoại"
    case translating = "Bước 2/4: Dịch siêu tốc tiếng Việt"
    case dubbing = "Bước 3/4: Lồng tiếng AI đa luồng"
    case rendering = "Bước 4/4: Xuất GPU siêu tốc"
    case merging = "Đang ghép video hoàn chỉnh..."
    case completed = "Hoàn tất!"
    case failed = "Có lỗi xảy ra"
    case cancelled = "Đã dừng"

    var stepIndex: Int {
        switch self {
        case .transcribing: return 1
        case .translating: return 2
        case .dubbing: return 3
        case .rendering, .merging, .completed: return 4
        default: return 0
        }
    }
}

enum ExportResolution: String, CaseIterable, Identifiable {
    case hd720 = "720p (Siêu nhanh - Video 1-2 tiếng)"
    case fullHD = "1080p (Nét cao)"
    var id: String { rawValue }
}

final class AppSettings: ObservableObject {
    @AppStorage("watermarkText") var watermarkText: String = "Cua vietsub"
    @AppStorage("showWatermark") var showWatermark: Bool = true
    @AppStorage("sourceLanguage") var sourceLanguage: String = "zh-CN"
    @AppStorage("recognitionMode") var recognitionMode: String = RecognitionMode.autoTurbo.rawValue
    @AppStorage("speechRate") var speechRate: Double = 0.57
    @AppStorage("bgmVolume") var bgmVolume: Double = 0.16
    @AppStorage("blurTopRatio") var blurTopRatio: Double = 0.79
    @AppStorage("blurHeightRatio") var blurHeightRatio: Double = 0.145
    @AppStorage("chunkMinutes") var chunkMinutes: Int = 10
    @AppStorage("exportQuality") var exportQuality: String = ExportResolution.hd720.rawValue
    @AppStorage("geminiAPIKey") var geminiAPIKey: String = ""
    @AppStorage("voiceIdentifier") var voiceIdentifier: String = ""

    // Tendou Alice (Blue Archive) RVC Voice Conversion Settings
    @AppStorage("useTendouAliceRVC") var useTendouAliceRVC: Bool = false
    @AppStorage("rvcServerURL") var rvcServerURL: String = ""
    @AppStorage("rvcPitch") var rvcPitch: Int = 0
    @AppStorage("rvcIndexRate") var rvcIndexRate: Double = 0.75
    @AppStorage("rvcBaseVoice") var rvcBaseVoice: String = "vi-VN-HoaiMyNeural"

    static let tendouAliceModelURL = "https://huggingface.co/Kuromi15/Voices/resolve/main/Tendou%20Alice%20-%20Blue%20Archive%20-%20Weights%20Model.zip?download=true"
}
