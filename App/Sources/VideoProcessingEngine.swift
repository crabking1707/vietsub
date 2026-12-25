import Foundation
import AVFoundation
import CoreImage
import Speech
import UIKit

@MainActor
final class VideoProcessingEngine: ObservableObject {
    @Published var isProcessing: Bool = false
    @Published var stage: ProcessingStage = .idle
    @Published var progress: Double = 0.0
    @Published var statusDetail: String = ""
    @Published var currentChunkInfo: String = ""
    @Published var lastOutputURL: URL?
    @Published var errorMessage: String?

    private var currentTask: Task<Void, Never>?

    // Keep strong reference to active synthesizer to prevent ARC deallocation crash!
    private var activeSynthesizer: AVSpeechSynthesizer?

    func cancel() {
        currentTask?.cancel()
        currentTask = nil
        activeSynthesizer?.stopSpeaking(at: .immediate)
        activeSynthesizer = nil
        isProcessing = false
        stage = .cancelled
        statusDetail = "Đã dừng và dọn bộ nhớ tạm."
        FileStorageManager.shared.clearTempCache()
    }

    func startProcessing(videoURL: URL, settings: AppSettings) {
        guard !isProcessing else { return }
        isProcessing = true
        errorMessage = nil
        lastOutputURL = nil
        progress = 0.01
        stage = .preparing
        statusDetail = "Đang đọc thông tin video..."

        let watermarkText = settings.watermarkText
        let showWatermark = settings.showWatermark
        let sourceLang = settings.sourceLanguage
        let speechRate = Float(settings.speechRate)
        let bgmVolume = Float(settings.bgmVolume)
        let blurTopRatio = settings.blurTopRatio
        let blurHeightRatio = settings.blurHeightRatio
        let isLowRAM = ProcessInfo.processInfo.physicalMemory < 3_000_000_000
        let chunkMinutes = isLowRAM ? min(5, settings.chunkMinutes) : max(3, min(15, settings.chunkMinutes))
        let useFullHD = !isLowRAM && (settings.exportQuality == ExportResolution.fullHD.rawValue)
        let geminiKey = settings.geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let voiceId = settings.voiceIdentifier

        currentTask = Task {
            let jobTempDir = FileStorageManager.shared.tempFolderURL
                .appendingPathComponent("job_\(UUID().uuidString.prefix(8))", isDirectory: true)
            try? FileManager.default.createDirectory(at: jobTempDir, withIntermediateDirectories: true)

            defer {
                try? FileManager.default.removeItem(at: jobTempDir)
                self.activeSynthesizer = nil
                FileStorageManager.shared.refresh()
            }

            do {
                let asset = AVURLAsset(url: videoURL)
                let totalDuration = try await asset.load(.duration).seconds
                guard totalDuration.isFinite && totalDuration > 0.5 else {
                    throw NSError(domain: "CuaVietsub", code: 1, userInfo: [NSLocalizedDescriptionKey: "Video không hợp lệ hoặc quá ngắn."])
                }

                let chunkLen = Double(chunkMinutes * 60)
                let totalChunks = max(1, Int(ceil(totalDuration / chunkLen)))
                var exportedChunkURLs: [URL] = []
                var allGlobalSegments: [SubtitleSegment] = []

                for chunkIdx in 0..<totalChunks {
                    try Task.checkCancellation()
                    let chunkStart = Double(chunkIdx) * chunkLen
                    let chunkEnd = min(totalDuration, chunkStart + chunkLen)
                    let chunkDur = chunkEnd - chunkStart
                    let baseProgress = Double(chunkIdx) / Double(totalChunks)
                    let chunkWeight = 0.92 / Double(totalChunks)

                    currentChunkInfo = totalChunks > 1
                        ? "Đoạn \(chunkIdx + 1)/\(totalChunks) (\(Self.formatClock(chunkStart)) – \(Self.formatClock(chunkEnd)))"
                        : "Thời lượng: \(Self.formatClock(totalDuration))"

                    let chunkDir = jobTempDir.appendingPathComponent("chunk_\(chunkIdx)", isDirectory: true)
                    try FileManager.default.createDirectory(at: chunkDir, withIntermediateDirectories: true)

                    // 1. Transcribe chunk in 48s slices
                    stage = .transcribing
                    statusDetail = "Đang tách lời thoại gốc..."
                    let rawSegments = try await transcribeChunk(
                        asset: asset,
                        chunkStart: chunkStart,
                        chunkDuration: chunkDur,
                        sourceLang: sourceLang,
                        workDir: chunkDir
                    ) { frac in
                        Task { @MainActor in
                            self.progress = baseProgress * 0.92 + frac * chunkWeight * 0.30
                        }
                    }

                    try Task.checkCancellation()

                    // 2. Translate to Vietnamese
                    stage = .translating
                    statusDetail = rawSegments.isEmpty
                        ? "Đoạn này không có lời thoại, giữ nguyên âm thanh gốc..."
                        : "Đang dịch \(rawSegments.count) câu thoại sang tiếng Việt..."
                    var translated = try await translateSegments(rawSegments, geminiAPIKey: geminiKey) { frac in
                        Task { @MainActor in
                            self.progress = baseProgress * 0.92 + chunkWeight * (0.30 + frac * 0.15)
                        }
                    }

                    try Task.checkCancellation()

                    // 3. Offline Vietnamese AI Dubbing
                    stage = .dubbing
                    statusDetail = "Đang tạo giọng lồng tiếng Việt (\(translated.count) câu)..."
                    for i in 0..<translated.count {
                        try Task.checkCancellation()
                        let cafURL = chunkDir.appendingPathComponent("tts_\(i).caf")
                        let ok = await synthesizeSpeechToFile(
                            text: translated[i].vietnameseText,
                            outputURL: cafURL,
                            rate: speechRate,
                            voiceIdentifier: voiceId
                        )
                        if ok {
                            translated[i].audioFileName = cafURL.lastPathComponent
                        }
                        self.progress = baseProgress * 0.92 + chunkWeight * (0.45 + (Double(i + 1) / Double(max(1, translated.count))) * 0.20)
                    }

                    for seg in translated {
                        allGlobalSegments.append(SubtitleSegment(
                            start: seg.start + chunkStart,
                            end: seg.end + chunkStart,
                            sourceText: seg.sourceText,
                            vietnameseText: seg.vietnameseText
                        ))
                    }

                    try Task.checkCancellation()

                    // 4. GPU Render chunk (Blur pill + Watermark + Vietsub + Audio mix)
                    stage = .rendering
                    statusDetail = "Đang làm mờ sub, chèn \(watermarkText) & xuất video GPU..."
                    let chunkOutURL = jobTempDir.appendingPathComponent("rendered_\(chunkIdx).mp4")
                    try await renderChunk(
                        sourceAsset: asset,
                        chunkStart: chunkStart,
                        chunkDuration: chunkDur,
                        segments: translated,
                        chunkDir: chunkDir,
                        outputURL: chunkOutURL,
                        watermarkText: showWatermark ? watermarkText : "",
                        bgmVolume: bgmVolume,
                        blurTopRatio: blurTopRatio,
                        blurHeightRatio: blurHeightRatio,
                        useFullHD: useFullHD
                    ) { frac in
                        Task { @MainActor in
                            self.progress = baseProgress * 0.92 + chunkWeight * (0.65 + frac * 0.35)
                        }
                    }

                    exportedChunkURLs.append(chunkOutURL)
                    try? FileManager.default.removeItem(at: chunkDir)
                }

                try Task.checkCancellation()

                // 5. Merge chunks with zero-reencode passthrough
                let rawName = videoURL.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: #"^(input|picked)_[A-Za-z0-9]+_"#, with: "", options: .regularExpression)
                let baseName = rawName + "_CuaVietsub"
                let finalVideoURL = FileStorageManager.shared.uniqueOutputURL(baseName: baseName, ext: "mp4", in: .completed)

                if exportedChunkURLs.count == 1 {
                    try FileManager.default.moveItem(at: exportedChunkURLs[0], to: finalVideoURL)
                } else {
                    stage = .merging
                    statusDetail = "Đang ghép \(exportedChunkURLs.count) đoạn thành video hoàn chỉnh..."
                    progress = 0.95
                    try await mergeChunksPassthrough(chunkURLs: exportedChunkURLs, outputURL: finalVideoURL)
                }

                let srtURL = FileStorageManager.shared.uniqueOutputURL(baseName: baseName, ext: "srt", in: .subtitles)
                try writeSRT(segments: allGlobalSegments, to: srtURL)

                progress = 1.0
                stage = .completed
                statusDetail = "Đã lưu vào Trên iPhone → Cua Vietsub → Video Đã Xong"
                lastOutputURL = finalVideoURL
                isProcessing = false
                FileStorageManager.shared.refresh()

            } catch is CancellationError {
                isProcessing = false
                stage = .cancelled
                statusDetail = "Đã hủy tác vụ."
            } catch {
                isProcessing = false
                stage = .failed
                errorMessage = error.localizedDescription
                statusDetail = error.localizedDescription
            }
        }
    }

    // MARK: - Stage 1: Chunked Speech Recognition (Thread-safe + iOS 15-18 safe)
    private func transcribeChunk(
        asset: AVURLAsset,
        chunkStart: Double,
        chunkDuration: Double,
        sourceLang: String,
        workDir: URL,
        onProgress: @escaping (Double) -> Void
    ) async throws -> [SubtitleSegment] {
        let auth: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
        guard auth == .authorized else {
            throw NSError(domain: "CuaVietsub", code: 401, userInfo: [NSLocalizedDescriptionKey: "Bạn chưa cấp quyền Nhận diện Giọng nói. Hãy vào Cài đặt iPhone → Cua Vietsub → bật Nhận diện giọng nói."])
        }

        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: sourceLang))
        guard let recognizer, recognizer.isAvailable else {
            throw NSError(domain: "CuaVietsub", code: 402, userInfo: [NSLocalizedDescriptionKey: "Bộ nhận diện ngôn ngữ \(sourceLang) tạm thời không khả dụng. Hãy kiểm tra kết nối mạng."])
        }

        let sliceLen = 48.0
        let sliceCount = max(1, Int(ceil(chunkDuration / sliceLen)))
        var segments: [SubtitleSegment] = []

        for sIdx in 0..<sliceCount {
            try Task.checkCancellation()
            let relStart = Double(sIdx) * sliceLen
            let relDur = min(sliceLen, chunkDuration - relStart)
            let absStart = chunkStart + relStart

            let sliceAudioURL = workDir.appendingPathComponent("slice_\(sIdx).m4a")
            try await exportAudioSlice(asset: asset, start: absStart, duration: relDur, outputURL: sliceAudioURL)

            let sliceSegs = await recognizeAudioSlice(recognizer: recognizer, audioURL: sliceAudioURL, offsetInChunk: relStart)
            segments.append(contentsOf: sliceSegs)
            try? FileManager.default.removeItem(at: sliceAudioURL)
            onProgress(Double(sIdx + 1) / Double(sliceCount))
        }

        return segments
    }

    private func exportAudioSlice(asset: AVURLAsset, start: Double, duration: Double, outputURL: URL) async throws {
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw NSError(domain: "CuaVietsub", code: 10, userInfo: [NSLocalizedDescriptionKey: "Không thể tách âm thanh từ video."])
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .m4a
        exporter.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: duration, preferredTimescale: 600)
        )
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously { cont.resume() }
        }
        if exporter.status != .completed {
            throw exporter.error ?? NSError(domain: "CuaVietsub", code: 11, userInfo: [NSLocalizedDescriptionKey: "Lỗi tách đoạn âm thanh."])
        }
    }

    private func recognizeAudioSlice(recognizer: SFSpeechRecognizer, audioURL: URL, offsetInChunk: Double) async -> [SubtitleSegment] {
        await withCheckedContinuation { cont in
            let req = SFSpeechURLRecognitionRequest(url: audioURL)
            req.shouldReportPartialResults = false
            req.taskHint = .dictation

            let lock = NSLock()
            var finished = false
            func finishOnce(_ result: [SubtitleSegment]) {
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                cont.resume(returning: result)
            }

            let task = recognizer.recognitionTask(with: req) { result, error in
                if error != nil {
                    finishOnce([])
                    return
                }
                guard let result, result.isFinal else { return }

                let words = result.bestTranscription.segments
                var lines: [SubtitleSegment] = []
                var currentText = ""
                var lineStart: Double?
                var lineEnd: Double = 0

                for w in words {
                    if lineStart == nil { lineStart = w.timestamp }
                    let gap = (lineEnd > 0) ? (w.timestamp - lineEnd) : 0
                    let curDur = (w.timestamp + w.duration) - (lineStart ?? w.timestamp)

                    if !currentText.isEmpty && (gap > 0.65 || curDur > 4.2 || currentText.count > 26) {
                        lines.append(SubtitleSegment(
                            start: offsetInChunk + (lineStart ?? 0),
                            end: offsetInChunk + max((lineStart ?? 0) + 0.8, lineEnd),
                            sourceText: currentText.trimmingCharacters(in: .whitespaces),
                            vietnameseText: ""
                        ))
                        currentText = w.substring
                        lineStart = w.timestamp
                    } else {
                        currentText += (currentText.isEmpty ? "" : " ") + w.substring
                    }
                    lineEnd = w.timestamp + w.duration
                }
                if !currentText.isEmpty, let st = lineStart {
                    lines.append(SubtitleSegment(
                        start: offsetInChunk + st,
                        end: offsetInChunk + max(st + 0.8, lineEnd),
                        sourceText: currentText.trimmingCharacters(in: .whitespaces),
                        vietnameseText: ""
                    ))
                }
                finishOnce(lines)
            }

            // Safety timeout (35s per 48s slice) so Speech API can never hang forever
            DispatchQueue.global().asyncAfter(deadline: .now() + 35) {
                task.cancel()
                finishOnce([])
            }
        }
    }

    // MARK: - Stage 2: Translation (Gemini Pro Mode or Free Instant Mode)
    private func translateSegments(_ segments: [SubtitleSegment], geminiAPIKey: String, onProgress: @escaping (Double) -> Void) async throws -> [SubtitleSegment] {
        guard !segments.isEmpty else { return [] }
        var output = segments

        if !geminiAPIKey.isEmpty {
            let batchSize = 25
            let totalBatches = Int(ceil(Double(segments.count) / Double(batchSize)))
            for b in 0..<totalBatches {
                try Task.checkCancellation()
                let lo = b * batchSize
                let hi = min(segments.count, lo + batchSize)
                let slice = Array(segments[lo..<hi])
                let translatedLines = await translateBatchWithGemini(lines: slice.map(\.sourceText), apiKey: geminiKeyOrEmpty(geminiAPIKey))
                for i in 0..<slice.count {
                    output[lo + i].vietnameseText = i < translatedLines.count ? translatedLines[i] : slice[i].sourceText
                }
                onProgress(Double(b + 1) / Double(totalBatches))
            }
            return output
        }

        for i in 0..<output.count {
            try Task.checkCancellation()
            output[i].vietnameseText = await translateSingleFree(text: output[i].sourceText)
            onProgress(Double(i + 1) / Double(output.count))
        }
        return output
    }

    private func geminiKeyOrEmpty(_ s: String) -> String { s }

    private func translateBatchWithGemini(lines: [String], apiKey: String) async -> [String] {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent?key=\(apiKey)") else {
            return lines
        }
        let numbered = lines.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        let prompt = "Dịch các câu thoại hoạt hình/truyện sau sang tiếng Việt tự nhiên, súc tích, đúng phong cách lồng tiếng review truyện (Cua vietsub). Giữ nguyên đúng số thứ tự và số dòng (\(lines.count) dòng), chỉ trả về bản dịch tiếng Việt, mỗi dòng 1 câu, không giải thích thêm:\n" + numbered
        let body: [String: Any] = ["contents": [["parts": [["text": prompt]]]]]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let candidates = json["candidates"] as? [[String: Any]],
               let content = candidates.first?["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]],
               let text = parts.first?["text"] as? String {
                let rawLines = text.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .map { line -> String in
                        if let range = line.range(of: #"^\d+[\.\)\:]\s*"#, options: .regularExpression) {
                            return String(line[range.upperBound...])
                        }
                        return line
                    }
                if rawLines.count == lines.count { return rawLines }
            }
        } catch {}

        var fallback: [String] = []
        for l in lines { fallback.append(await translateSingleFree(text: l)) }
        return fallback
    }

    private func translateSingleFree(text: String) async -> String {
        guard let encoded = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=vi&dt=t&q=\(encoded)") else {
            return text
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            if let arr = try JSONSerialization.jsonObject(with: data) as? [Any],
               let first = arr.first as? [Any] {
                let joined = first.compactMap { ($0 as? [Any])?.first as? String }.joined()
                if !joined.isEmpty { return joined }
            }
        } catch {}
        return text
    }

    // MARK: - Stage 3: Offline Native Vietnamese Speech Synthesis (ARC-safe & Lock-safe)
    private func synthesizeSpeechToFile(text: String, outputURL: URL, rate: Float, voiceIdentifier: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let synth = AVSpeechSynthesizer()
        self.activeSynthesizer = synth

        return await withCheckedContinuation { cont in
            let utterance = AVSpeechUtterance(string: trimmed)
            if !voiceIdentifier.isEmpty, let v = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
                utterance.voice = v
            } else {
                utterance.voice = AVSpeechSynthesisVoice(language: "vi-VN")
            }
            utterance.rate = min(max(rate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
            utterance.pitchMultiplier = 1.04

            let lock = NSLock()
            var audioFile: AVAudioFile?
            var didResume = false

            func finishOnce(_ ok: Bool) {
                lock.lock()
                defer { lock.unlock() }
                guard !didResume else { return }
                didResume = true
                audioFile = nil
                cont.resume(returning: ok)
            }

            synth.write(utterance) { buffer in
                guard let pcmBuffer = buffer as? AVAudioPCMBuffer else { return }
                if pcmBuffer.frameLength == 0 {
                    finishOnce(FileManager.default.fileExists(atPath: outputURL.path))
                    return
                }
                lock.lock()
                defer { lock.unlock() }
                guard !didResume else { return }
                do {
                    if audioFile == nil {
                        audioFile = try AVAudioFile(
                            forWriting: outputURL,
                            settings: pcmBuffer.format.settings,
                            commonFormat: pcmBuffer.format.commonFormat,
                            interleaved: pcmBuffer.format.isInterleaved
                        )
                    }
                    try audioFile?.write(from: pcmBuffer)
                } catch {}
            }

            DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                finishOnce(FileManager.default.fileExists(atPath: outputURL.path))
            }
        }
    }

    // MARK: - Stage 4: GPU CoreImage Compositing + Hardware VideoToolbox Export (iOS 15-18)
    private func renderChunk(
        sourceAsset: AVURLAsset,
        chunkStart: Double,
        chunkDuration: Double,
        segments: [SubtitleSegment],
        chunkDir: URL,
        outputURL: URL,
        watermarkText: String,
        bgmVolume: Float,
        blurTopRatio: Double,
        blurHeightRatio: Double,
        useFullHD: Bool,
        onProgress: @escaping (Double) -> Void
    ) async throws {
        let composition = AVMutableComposition()
        let timeRange = CMTimeRange(
            start: CMTime(seconds: chunkStart, preferredTimescale: 600),
            duration: CMTime(seconds: chunkDuration, preferredTimescale: 600)
        )

        guard let srcVideoTrack = try await sourceAsset.loadTracks(withMediaType: .video).first,
              let compVideoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "CuaVietsub", code: 20, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy track hình ảnh."])
        }
        try compVideoTrack.insertTimeRange(timeRange, of: srcVideoTrack, at: .zero)
        let preferredTransform = try await srcVideoTrack.load(.preferredTransform)
        compVideoTrack.preferredTransform = preferredTransform

        var audioMixParams: [AVMutableAudioMixInputParameters] = []

        if let srcAudioTrack = try await sourceAsset.loadTracks(withMediaType: .audio).first,
           let compBGMTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try? compBGMTrack.insertTimeRange(timeRange, of: srcAudioTrack, at: .zero)
            let bgmParam = AVMutableAudioMixInputParameters(track: compBGMTrack)
            bgmParam.setVolume(segments.isEmpty ? 1.0 : bgmVolume, at: .zero)
            audioMixParams.append(bgmParam)
        }

        if !segments.isEmpty,
           let dubTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            for (idx, seg) in segments.enumerated() {
                guard let fname = seg.audioFileName else { continue }
                let clipURL = chunkDir.appendingPathComponent(fname)
                guard FileManager.default.fileExists(atPath: clipURL.path) else { continue }
                let clipAsset = AVURLAsset(url: clipURL)
                guard let clipTrack = try? await clipAsset.loadTracks(withMediaType: .audio).first else { continue }
                let clipDur = (try? await clipAsset.load(.duration).seconds) ?? 0
                guard clipDur > 0.05 else { continue }

                let nextStart = (idx + 1 < segments.count) ? segments[idx + 1].start : chunkDuration
                let maxSlot = max(0.5, min(seg.end - seg.start + 0.35, nextStart - seg.start - 0.05))
                let insertAt = CMTime(seconds: max(0, seg.start), preferredTimescale: 600)
                let srcRange = CMTimeRange(start: .zero, duration: CMTime(seconds: clipDur, preferredTimescale: 600))

                do {
                    try dubTrack.insertTimeRange(srcRange, of: clipTrack, at: insertAt)
                    if clipDur > maxSlot {
                        let targetDur = CMTime(seconds: max(clipDur / 1.45, maxSlot), preferredTimescale: 600)
                        dubTrack.scaleTimeRange(CMTimeRange(start: insertAt, duration: srcRange.duration), toDuration: targetDur)
                    }
                } catch {}
            }
            let dubParam = AVMutableAudioMixInputParameters(track: dubTrack)
            dubParam.setVolume(1.0, at: .zero)
            audioMixParams.append(dubParam)
        }

        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = audioMixParams

        let naturalSize = try await srcVideoTrack.load(.naturalSize)
        let transformed = naturalSize.applying(preferredTransform)
        let renderSize = CGSize(width: max(320, abs(transformed.width)), height: max(240, abs(transformed.height)))

        let pillMaskCI = Self.makePillMaskCIImage(size: renderSize, topRatio: blurTopRatio, heightRatio: blurHeightRatio)
        let pillTintCI = Self.makePillTintCIImage(size: renderSize, topRatio: blurTopRatio, heightRatio: blurHeightRatio)
        let watermarkCI = watermarkText.isEmpty ? nil : Self.makeWatermarkCIImage(size: renderSize, text: watermarkText)

        var subImageCache: [Int: CIImage] = [:]
        for (idx, seg) in segments.enumerated() {
            subImageCache[idx] = Self.makeSubtitleCIImage(
                size: renderSize,
                text: seg.vietnameseText.uppercased(),
                topRatio: blurTopRatio,
                heightRatio: blurHeightRatio
            )
        }

        let videoComp = AVMutableVideoComposition(asset: composition) { request in
            autoreleasepool {
                let source = request.sourceImage.clampedToExtent()
                let rect = request.sourceImage.extent
                let t = request.compositionTime.seconds

                let blurred = source
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 18.0])
                    .cropped(to: rect)

                var output = blurred.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: request.sourceImage,
                    kCIInputMaskImageKey: pillMaskCI
                ])

                output = pillTintCI.composited(over: output)

                if let wm = watermarkCI {
                    output = wm.composited(over: output)
                }

                if let activeIdx = segments.firstIndex(where: { t >= $0.start && t <= $0.end }),
                   let subImg = subImageCache[activeIdx] {
                    output = subImg.composited(over: output)
                }

                request.finish(with: output.cropped(to: rect), context: nil)
            }
        }

        let preset = useFullHD ? AVAssetExportPreset1920x1080 : AVAssetExportPreset1280x720
        guard let exporter = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw NSError(domain: "CuaVietsub", code: 21, userInfo: [NSLocalizedDescriptionKey: "Không thể khởi tạo bộ xuất video."])
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        exporter.videoComposition = videoComp
        exporter.audioMix = audioMix

        let progressTask = Task {
            while !Task.isCancelled && exporter.status == .exporting {
                onProgress(Double(exporter.progress))
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously { cont.resume() }
        }
        progressTask.cancel()

        if exporter.status != .completed {
            throw exporter.error ?? NSError(domain: "CuaVietsub", code: 22, userInfo: [NSLocalizedDescriptionKey: "Xuất video thất bại."])
        }
    }

    // MARK: - Stage 5: Instant Passthrough Merge (Zero Re-encoding!)
    private func mergeChunksPassthrough(chunkURLs: [URL], outputURL: URL) async throws {
        let comp = AVMutableComposition()
        guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "CuaVietsub", code: 30, userInfo: [NSLocalizedDescriptionKey: "Không thể tạo track ghép video."])
        }

        var cursor = CMTime.zero
        for url in chunkURLs {
            let asset = AVURLAsset(url: url)
            let dur = try await asset.load(.duration)
            let range = CMTimeRange(start: .zero, duration: dur)
            if let sv = try await asset.loadTracks(withMediaType: .video).first {
                try vTrack.insertTimeRange(range, of: sv, at: cursor)
            }
            if let sa = try await asset.loadTracks(withMediaType: .audio).first {
                try aTrack.insertTimeRange(range, of: sa, at: cursor)
            }
            cursor = CMTimeAdd(cursor, dur)
        }

        guard let exporter = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(domain: "CuaVietsub", code: 31, userInfo: [NSLocalizedDescriptionKey: "Không thể ghép các đoạn video."])
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously { cont.resume() }
        }
        if exporter.status != .completed {
            throw exporter.error ?? NSError(domain: "CuaVietsub", code: 32, userInfo: [NSLocalizedDescriptionKey: "Lỗi ghép video cuối."])
        }
    }

    // MARK: - Safe CoreImage Overlay Generators
    private static func makePillMaskCIImage(size: CGSize, topRatio: Double, heightRatio: Double) -> CIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let img = renderer.image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let rect = CGRect(
                x: size.width * 0.10,
                y: size.height * topRatio,
                width: size.width * 0.80,
                height: size.height * heightRatio
            )
            let path = UIBezierPath(roundedRect: rect, cornerRadius: rect.height * 0.45)
            UIColor.white.setFill()
            path.fill()
        }
        guard let ci = CIImage(image: img) else { return CIImage.empty() }
        return ci
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 8.0])
            .cropped(to: CGRect(origin: .zero, size: size))
    }

    private static func makePillTintCIImage(size: CGSize, topRatio: Double, heightRatio: Double) -> CIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let img = renderer.image { _ in
            let rect = CGRect(
                x: size.width * 0.10,
                y: size.height * topRatio,
                width: size.width * 0.80,
                height: size.height * heightRatio
            )
            let path = UIBezierPath(roundedRect: rect, cornerRadius: rect.height * 0.45)
            UIColor(white: 0.06, alpha: 0.28).setFill()
            path.fill()
        }
        return CIImage(image: img) ?? CIImage.empty()
    }

    private static func makeWatermarkCIImage(size: CGSize, text: String) -> CIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let fontSize = max(20, size.height * 0.047)
        let img = renderer.image { _ in
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.85)
            shadow.shadowOffset = CGSize(width: 2, height: 2)
            shadow.shadowBlurRadius = 3

            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: fontSize, weight: .bold),
                .foregroundColor: UIColor.white,
                .strokeColor: UIColor.black.withAlphaComponent(0.75),
                .strokeWidth: -3.0,
                .shadow: shadow
            ]
            let origin = CGPoint(x: size.width * 0.024, y: size.height * 0.028)
            NSString(string: text).draw(at: origin, withAttributes: attrs)
        }
        return CIImage(image: img) ?? CIImage.empty()
    }

    private static func makeSubtitleCIImage(size: CGSize, text: String, topRatio: Double, heightRatio: Double) -> CIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let fontSize = max(18, size.height * 0.041)
        let baseFont = UIFont.systemFont(ofSize: fontSize, weight: .heavy)
        let italicDesc = baseFont.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic])
        let font = italicDesc.map { UIFont(descriptor: $0, size: fontSize) } ?? baseFont

        let img = renderer.image { _ in
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            para.lineBreakMode = .byWordWrapping

            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.9)
            shadow.shadowOffset = CGSize(width: 1.5, height: 1.5)
            shadow.shadowBlurRadius = 2.5

            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.white,
                .strokeColor: UIColor.black,
                .strokeWidth: -5.0,
                .paragraphStyle: para,
                .shadow: shadow
            ]

            let boxW = size.width * 0.76
            let boxH = size.height * heightRatio
            let boxX = size.width * 0.12
            let boxY = size.height * topRatio
            let nsStr = NSString(string: text)
            let measured = nsStr.boundingRect(
                with: CGSize(width: boxW, height: boxH),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs,
                context: nil
            )
            let drawY = boxY + max(0, (boxH - measured.height) / 2.0)
            nsStr.draw(in: CGRect(x: boxX, y: drawY, width: boxW, height: boxH), withAttributes: attrs)
        }
        return CIImage(image: img) ?? CIImage.empty()
    }

    private func writeSRT(segments: [SubtitleSegment], to url: URL) throws {
        var lines: [String] = []
        for (i, seg) in segments.enumerated() {
            lines.append("\(i + 1)")
            lines.append("\(Self.formatSRTTime(seg.start)) --> \(Self.formatSRTTime(seg.end))")
            lines.append(seg.vietnameseText)
            lines.append("")
        }
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private static func formatSRTTime(_ sec: Double) -> String {
        let totalMs = Int(max(0, sec) * 1000)
        let h = totalMs / 3_600_000
        let m = (totalMs % 3_600_000) / 60_000
        let s = (totalMs % 60_000) / 1000
        let ms = totalMs % 1000
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }

    private static func formatClock(_ sec: Double) -> String {
        let t = Int(max(0, sec))
        let h = t / 3600
        let m = (t % 3600) / 60
        let s = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
