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
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

enum ProcessingStage: String {
    case idle = "Sẵn sàng"
    case preparing = "Đang phân tích & chia đoạn video..."
    case transcribing = "Đang tách lời thoại gốc..."
    case translating = "Đang dịch sang tiếng Việt..."
    case dubbing = "Đang tạo giọng lồng tiếng AI..."
    case rendering = "Đang làm mờ sub, chèn chữ & xuất GPU..."
    case merging = "Đang ghép các đoạn thành video hoàn chỉnh..."
    case completed = "Hoàn tất!"
    case failed = "Có lỗi xảy ra"
    case cancelled = "Đã hủy"
}

enum ExportResolution: String, CaseIterable, Identifiable {
    case hd720 = "720p (Nhanh - Khuyên dùng cho video 1-2 tiếng)"
    case fullHD = "1080p (Nét cao)"
    var id: String { rawValue }
}

final class AppSettings: ObservableObject {
    @AppStorage("watermarkText") var watermarkText: String = "Cua vietsub"
    @AppStorage("showWatermark") var showWatermark: Bool = true
    @AppStorage("sourceLanguage") var sourceLanguage: String = "zh-CN"
    @AppStorage("speechRate") var speechRate: Double = 0.56
    @AppStorage("bgmVolume") var bgmVolume: Double = 0.16
    @AppStorage("blurTopRatio") var blurTopRatio: Double = 0.79
    @AppStorage("blurHeightRatio") var blurHeightRatio: Double = 0.145
    @AppStorage("chunkMinutes") var chunkMinutes: Int = 10
    @AppStorage("exportQuality") var exportQuality: String = ExportResolution.hd720.rawValue
    @AppStorage("geminiAPIKey") var geminiAPIKey: String = ""
    @AppStorage("voiceIdentifier") var voiceIdentifier: String = ""
}
