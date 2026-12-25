import SwiftUI
import AVFoundation

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var storage: FileStorageManager

    var vietnameseVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.language.lowercased().hasPrefix("vi") }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Chữ góc video (Watermark)") {
                    Toggle("Hiển thị chữ góc trên trái", isOn: $settings.showWatermark)
                    TextField("Nội dung chữ (VD: Cua vietsub)", text: $settings.watermarkText)
                }

                Section("Giọng lồng tiếng & Âm thanh") {
                    Picker("Giọng đọc tiếng Việt", selection: $settings.voiceIdentifier) {
                        Text("Mặc định iPhone (vi-VN)").tag("")
                        ForEach(vietnameseVoices, id: \.identifier) { voice in
                            Text("\(voice.name) (\(voice.quality == .enhanced ? "Nâng cao" : "Tiêu chuẩn"))")
                                .tag(voice.identifier)
                        }
                    }

                    VStack(alignment: .leading) {
                        HStack {
                            Text("Tốc độ đọc")
                            Spacer()
                            Text(String(format: "%.2fx", settings.speechRate / 0.5))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $settings.speechRate, in: 0.42...0.65)
                    }

                    VStack(alignment: .leading) {
                        HStack {
                            Text("Âm lượng nhạc nền/SFX gốc")
                            Spacer()
                            Text("\(Int(settings.bgmVolume * 100))%")
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $settings.bgmVolume, in: 0.0...0.5)
                    }
                }

                Section("Tối ưu Video Dài (1 - 2+ Tiếng)") {
                    Picker("Độ phân giải xuất", selection: $settings.exportQuality) {
                        ForEach(ExportResolution.allCases) { res in
                            Text(res.rawValue).tag(res.rawValue)
                        }
                    }

                    Stepper("Chia đoạn xử lý: \(settings.chunkMinutes) phút/đoạn", value: $settings.chunkMinutes, in: 5...15)

                    Picker("Ngôn ngữ video gốc", selection: $settings.sourceLanguage) {
                        Text("Tiếng Trung (Phổ thông)").tag("zh-CN")
                        Text("Tiếng Anh").tag("en-US")
                        Text("Tiếng Nhật").tag("ja-JP")
                        Text("Tiếng Hàn").tag("ko-KR")
                    }
                }

                Section("Dịch mượt chuẩn Review Truyện (Tuỳ chọn)") {
                    SecureField("Dán Gemini API Key (để trống vẫn chạy miễn phí)", text: $settings.geminiAPIKey)
                    Text("Nếu nhập Gemini API Key miễn phí từ Google AI Studio, bản dịch sẽ tự nhiên và hài hước như kênh review truyện chuyên nghiệp. Để trống app vẫn tự dịch miễn phí.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Vị trí lưu trên iPhone") {
                    Text("Mở ứng dụng Tệp (Files) → Trên iPhone → Cua Vietsub → Video Đã Xong")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Dọn bộ nhớ tạm ngay", role: .destructive) {
                        storage.clearTempCache()
                    }
                }
            }
            .navigationTitle("Cài Đặt")
        }
    }
}
