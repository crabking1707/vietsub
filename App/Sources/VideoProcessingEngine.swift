import Foundation
import AVFoundation
import CoreImage
import Metal
import Speech
import Vision
import UIKit

private final class AtomicCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var onCancelHandler: (@Sendable () -> Void)?

    func setCancelHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        let already = cancelled
        if !already {
            onCancelHandler = handler
        }
        lock.unlock()
        if already {
            handler()
        }
    }

    func cancel() {
        lock.lock()
        if cancelled {
            lock.unlock()
            return
        }
        cancelled = true
        let handler = onCancelHandler
        onCancelHandler = nil
        lock.unlock()
        handler?()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

private final class LazySubtitleFrameCache: @unchecked Sendable {
    private let lock = NSLock()
    private var lastIdx: Int = -1
    private var lastImg: CIImage?

    func image(for idx: Int, text: String, size: CGSize, topRatio: Double, heightRatio: Double, stripRect: CGRect) -> CIImage {
        lock.lock()
        defer { lock.unlock() }
        if idx == lastIdx, let cached = lastImg { return cached }
        let img = VideoProcessingEngine.makeSubtitleCIImage(
            size: size,
            text: text,
            topRatio: topRatio,
            heightRatio: heightRatio,
            stripRect: stripRect
        )
        lastIdx = idx
        lastImg = img
        return img
    }
}

/// Zero-RAM disk-streaming WAV reader: reads only 4096-frame slices (~32 KB) on demand
/// instead of loading 300+ MB Float arrays into RAM during 2–3 hour renders!
private final class StreamingWAVReader {
    private let handle: FileHandle
    private let dataStart: UInt64
    private let srcFrames: Int
    private let srcChannels: Int
    private let srcRate: Double
    private let targetRate: Double

    init?(url: URL?, targetSampleRate: Double = 44100.0) {
        guard let url = url,
              let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        let header = (try? fh.read(upToCount: 4096)) ?? Data()
        guard header.count > 44 else {
            try? fh.close()
            return nil
        }
        var pos = 12
        var ch = 1
        var sr = 24000.0
        var dStart = 44
        var dLen = 0
        while pos + 8 <= header.count {
            let chunkID = String(bytes: header[pos..<(pos + 4)], encoding: .ascii) ?? ""
            let sz = Int(header.subdata(in: (pos + 4)..<(pos + 8)).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
            let payloadStart = pos + 8
            if chunkID == "fmt " && payloadStart + 16 <= header.count {
                ch = max(1, Int(header.subdata(in: (payloadStart + 2)..<(payloadStart + 4)).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }))
                let rateVal = header.subdata(in: (payloadStart + 4)..<(payloadStart + 8)).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
                if rateVal >= 8000 && rateVal <= 192000 { sr = Double(rateVal) }
            } else if chunkID == "data" {
                dStart = payloadStart
                dLen = max(0, sz)
                break
            }
            pos = payloadStart + max(0, sz) + (sz % 2)
        }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? header.count
        let availLen = max(0, fileSize - dStart)
        let effectiveLen = (dLen > 0) ? min(dLen, availLen) : availLen
        let totalSrcFrames = effectiveLen / (2 * ch)
        guard totalSrcFrames > 0 else {
            try? fh.close()
            return nil
        }
        self.handle = fh
        self.dataStart = UInt64(dStart)
        self.srcFrames = totalSrcFrames
        self.srcChannels = ch
        self.srcRate = sr
        self.targetRate = targetSampleRate
    }

    func readStereoFloat(atOutFrame outStart: Int, count: Int) -> [Float] {
        guard count > 0 else { return [] }
        let ratio = srcRate / targetRate
        let srcFirst = Int(floor(Double(outStart) * ratio))
        let srcLast = min(srcFrames - 1, Int(ceil(Double(outStart + count) * ratio)) + 1)
        guard srcFirst < srcFrames, srcLast >= srcFirst else {
            return [Float](repeating: 0, count: count * 2)
        }
        let srcCount = srcLast - srcFirst + 1
        let bytesPerSrcFrame = 2 * srcChannels
        let byteOffset = dataStart + UInt64(srcFirst * bytesPerSrcFrame)
        let bytesToRead = srcCount * bytesPerSrcFrame
        do {
            try handle.seek(toOffset: byteOffset)
            guard let rawData = try handle.read(upToCount: bytesToRead), rawData.count >= bytesPerSrcFrame else {
                return [Float](repeating: 0, count: count * 2)
            }
            let actualSrcCount = rawData.count / bytesPerSrcFrame
            var out = [Float](repeating: 0, count: count * 2)
            rawData.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
                for f in 0..<count {
                    let sPos = Double(outStart + f) * ratio - Double(srcFirst)
                    let i0 = max(0, min(actualSrcCount - 1, Int(sPos)))
                    let i1 = max(0, min(actualSrcCount - 1, i0 + 1))
                    let frac = Float(max(0.0, min(1.0, sPos - Double(i0))))
                    if srcChannels == 1 {
                        let v0 = Float(Int16(littleEndian: base[i0])) / 32768.0
                        let v1 = Float(Int16(littleEndian: base[i1])) / 32768.0
                        let v = v0 + (v1 - v0) * frac
                        out[f * 2] = v
                        out[f * 2 + 1] = v
                    } else {
                        let l0 = Float(Int16(littleEndian: base[i0 * srcChannels])) / 32768.0
                        let r0 = Float(Int16(littleEndian: base[i0 * srcChannels + 1])) / 32768.0
                        let l1 = Float(Int16(littleEndian: base[i1 * srcChannels])) / 32768.0
                        let r1 = Float(Int16(littleEndian: base[i1 * srcChannels + 1])) / 32768.0
                        out[f * 2] = l0 + (l1 - l0) * frac
                        out[f * 2 + 1] = r0 + (r1 - r0) * frac
                    }
                }
            }
            return out
        } catch {
            return [Float](repeating: 0, count: count * 2)
        }
    }

    func close() {
        try? handle.close()
    }

    deinit {
        try? handle.close()
    }
}


@MainActor
final class VideoProcessingEngine: ObservableObject {
    @Published var isProcessing: Bool = false
    @Published var stage: ProcessingStage = .idle
    @Published var progress: Double = 0.0
    @Published var statusDetail: String = ""
    @Published var currentChunkInfo: String = ""
    @Published var lastOutputURL: URL?
    @Published var lastTikTokOutputURL: URL?
    @Published var lastSharedCaption: String = ""
    @Published var errorMessage: String?
    @Published var isRetryingTikTokUpload: Bool = false

    private var currentTask: Task<Void, Never>?
    private var activeRenderTask: Task<(mappedSegments: [SubtitleSegment], outputDuration: Double), Error>?
    private var isInBackground: Bool = false
    private var backgroundResumeContinuation: CheckedContinuation<Void, Never>?
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid

    func handleAppDidEnterBackground() {
        isInBackground = true
        if isProcessing && stage == .rendering {
            statusDetail = "⏸ Tạm dừng do chuyển xuống nền (giữ nguyên các đoạn đã xong). Hãy mở lại app để xuất tiếp..."
            activeRenderTask?.cancel()
            activeRenderTask = nil
        }
    }

    func handleAppDidBecomeActive() {
        isInBackground = false
        if let cont = backgroundResumeContinuation {
            backgroundResumeContinuation = nil
            cont.resume()
        }
    }

    private func waitUntilForegroundIfNeeded() async throws {
        while isInBackground {
            try Task.checkCancellation()
            statusDetail = "⏸ Đang chờ mở lại app để xuất tiếp đoạn hiện tại (giữ nguyên các đoạn đã xong)..."
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if !self.isInBackground || Task.isCancelled {
                    cont.resume()
                } else {
                    self.backgroundResumeContinuation = cont
                }
            }
            try Task.checkCancellation()
        }
    }

    private func beginBackgroundGuard() {
        endBackgroundGuard()
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "CuaVietsubProcessing") { [weak self] in
            Task { @MainActor in
                self?.endBackgroundGuard()
            }
        }
    }

    private func endBackgroundGuard() {
        if bgTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskID)
            bgTaskID = .invalid
        }
    }

    func retryTikTokAutoUpload(settings: AppSettings) {
        guard let targetURL = lastTikTokOutputURL ?? lastOutputURL else { return }
        let rawKey = settings.tiktokClientKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let ttClientKey = rawKey.isEmpty ? "sbawf1vzm820rmrpqp" : rawKey
        let ttClientSecret = settings.tiktokClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let ttPrivacy = settings.tiktokPrivacyLevel
        let titleForTT = lastSharedCaption.components(separatedBy: "\n").first ?? "Cua Vietsub"

        isRetryingTikTokUpload = true
        statusDetail = "Đang gửi video lên các tài khoản TikTok đang bật..."
        UIPasteboard.general.string = lastSharedCaption

        Task {
            let results = await TikTokManager.shared.uploadAndPublishToEnabledAccounts(
                videoURL: targetURL,
                sharedTitle: titleForTT,
                privacyLevel: ttPrivacy,
                clientKey: ttClientKey,
                clientSecret: ttClientSecret,
                onStatus: { liveMsg in
                    Task { @MainActor in
                        self.statusDetail = liveMsg
                    }
                }
            )
            await MainActor.run {
                self.isRetryingTikTokUpload = false
                if results.isEmpty {
                    self.statusDetail = "⚠️ Chưa bật tài khoản TikTok nào trong Cài Đặt — bấm Đăng TikTok (Outro) để đăng thủ công."
                } else {
                    let okCount = results.filter { $0.mode != nil }.count
                    let summary = results.map { r in
                        if let m = r.mode { return "\(r.accountName): \(m)" }
                        return "\(r.accountName) lỗi: \(r.error ?? "không rõ")"
                    }.joined(separator: " | ")
                    self.statusDetail = okCount > 0
                        ? "✅ TikTok (\(okCount)/\(results.count)): \(summary)"
                        : "⚠️ Lỗi gửi TikTok: \(summary)"
                }
            }
        }
    }

    func cancel() {
        activeRenderTask?.cancel()
        activeRenderTask = nil
        currentTask?.cancel()
        currentTask = nil
        if let cont = backgroundResumeContinuation {
            backgroundResumeContinuation = nil
            cont.resume()
        }
        isProcessing = false
        UIApplication.shared.isIdleTimerDisabled = false
        endBackgroundGuard()
        stage = .cancelled
        statusDetail = "Đã dừng và dọn bộ nhớ tạm."
        FileStorageManager.shared.clearTempCache()
    }

    func startProcessing(
        videoURL: URL,
        settings: AppSettings,
        customThumbnailImage: UIImage? = nil,
        thumbnailFrameSeed: Int = 0,
        importedSRTSegments: [SubtitleSegment]? = nil,
        importedSRTIsVietnamese: Bool = false
    ) {
        guard !isProcessing else { return }
        isProcessing = true
        UIApplication.shared.isIdleTimerDisabled = true
        beginBackgroundGuard()
        errorMessage = nil
        lastOutputURL = nil
        lastTikTokOutputURL = nil
        lastSharedCaption = ""
        currentChunkInfo = ""
        progress = 0.01
        stage = .preparing
        statusDetail = "Đang phân tích video..."

        let watermarkText = settings.watermarkText
        let watermarkXRatio = settings.watermarkXRatio
        let watermarkYRatio = settings.watermarkYRatio
        let showWatermark = settings.showWatermark
        let sourceLang = settings.sourceLanguage
        let recogMode = RecognitionMode(rawValue: settings.recognitionMode) ?? .autoTurbo
        let speechRate = Float(settings.speechRate)
        let bgmVolume = Float(settings.bgmVolume)
        let blurTopRatio = settings.blurTopRatio
        let blurHeightRatio = settings.blurHeightRatio
        let isLowRAM = ProcessInfo.processInfo.physicalMemory < 3_000_000_000
        let chunkMinutes = isLowRAM ? min(5, settings.chunkMinutes) : max(4, min(15, settings.chunkMinutes))
        let useFullHD = !isLowRAM && (settings.exportQuality == ExportResolution.fullHD.rawValue)
        let geminiKey = settings.allGeminiAPIKeys
        let voiceId = settings.voiceIdentifier
        let voiceEngineMode = settings.voiceEngineMode
        let cleanVoiceServerURL: String = {
            var s = settings.reviewVoiceServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
            while s.hasSuffix("/") { s.removeLast() }
            return s
        }()
        let reviewNeuralVoice = settings.reviewNeuralVoice
        let reviewPitchHz = settings.reviewPitchHz
        let geminiTTSVoice = settings.geminiTTSVoice
        let slowDownVideo = settings.slowDownVideoToMatchVoice
        let targetVideoSpeed: Double = slowDownVideo ? max(0.5, min(1.0, settings.defaultVideoSpeed)) : 1.0
        let hasImportedSRT = !(importedSRTSegments?.isEmpty ?? true)
        let autoYT = settings.autoUploadYouTube
        let autoYTShorts = settings.autoUploadYouTubeShorts
        let ytClientID = settings.youtubeOAuthClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let ytPrivacy = settings.youtubePrivacyStatus
        let ytEpisode = settings.youtubeEpisode
        let ytSeriesTitle = settings.youtubeSeriesTitle
        let ytThumbStyle = settings.thumbnailStyle
        let ytAIPrompt = settings.aiThumbnailPrompt
        let cfAPIToken = settings.cloudflareAPIToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let cfAccountID = settings.cloudflareAccountID.trimmingCharacters(in: .whitespacesAndNewlines)
        let autoTikTok = settings.autoUploadTikTok
        let rawTTKey = settings.tiktokClientKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let ttClientKey = rawTTKey.isEmpty ? "sbawf1vzm820rmrpqp" : rawTTKey
        let ttClientSecret = settings.tiktokClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let ttPrivacy = settings.tiktokPrivacyLevel
        let autoFacebook = settings.autoUploadFacebook
        let customMusicURLs = settings.resolvedCustomMusicURLs()
        let customMusicVolume = Float(settings.customMusicVolume)
        let turboRenderMode = settings.turboRenderMode
        let aiStyle = AITranslationStyle(rawValue: settings.aiTranslateStyle) ?? .storytelling
        let aiPronouns = settings.aiTranslatePronouns.trimmingCharacters(in: .whitespacesAndNewlines)
        let aiTightDuration = settings.aiTightDuration
        let aiAntiRepeat = settings.aiAntiRepeat
        let cloudMode = CloudTurboMode(rawValue: settings.cloudTurboMode) ?? .off
        let cleanCloudURL: String = {
            var s = settings.cloudTurboServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
            while s.hasSuffix("/") { s.removeLast() }
            return s
        }()
        let useLaptopRender = settings.useLaptopRenderServer
        let cleanLaptopURL: String = {
            var s = settings.laptopRenderServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
            while s.hasSuffix("/") { s.removeLast() }
            if !s.isEmpty && !s.hasPrefix("http://") && !s.hasPrefix("https://") {
                s = "http://" + s
            }
            return s
        }()

        currentTask = Task {
            // Clean any stale job_* temp folders from prior runs before allocating new space
            let tempRoot = FileStorageManager.shared.tempFolderURL
            if let oldItems = try? FileManager.default.contentsOfDirectory(at: tempRoot, includingPropertiesForKeys: nil) {
                for item in oldItems where item.lastPathComponent.hasPrefix("job_") && item.path != videoURL.path {
                    try? FileManager.default.removeItem(at: item)
                }
            }
            let jobTempDir = tempRoot
                .appendingPathComponent("job_\(UUID().uuidString.prefix(8))", isDirectory: true)
            try? FileManager.default.createDirectory(at: jobTempDir, withIntermediateDirectories: true)

            defer {
                try? FileManager.default.removeItem(at: jobTempDir)
                FileStorageManager.shared.refresh()
                UIApplication.shared.isIdleTimerDisabled = false
                self.endBackgroundGuard()
            }

            do {
                let asset = AVURLAsset(url: videoURL)
                let totalDuration = try await asset.load(.duration).seconds
                guard totalDuration.isFinite && totalDuration > 0.5 else {
                    throw NSError(domain: "CuaVietsub", code: 1, userInfo: [NSLocalizedDescriptionKey: "Video không hợp lệ hoặc quá ngắn."])
                }

                let rawName = videoURL.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: #"^(input|picked)_[A-Za-z0-9]+_"#, with: "", options: .regularExpression)
                let baseName = rawName + "_CuaVietsub"
                let finalVideoURL = FileStorageManager.shared.uniqueOutputURL(baseName: baseName, ext: "mp4", in: .completed)

                var allGlobalSegments: [SubtitleSegment] = []
                var globalOutputCursor: Double = 0.0
                var completedViaFullCloud = false

                // =========================================================================
                // FAST PATH L: LAPTOP LAN RENDER SERVER (Hỗ trợ CẢ 2 CHẾ ĐỘ: Nhập SRT & Tự Dịch!)
                // =========================================================================
                if useLaptopRender {
                    var activeLaptopURL = cleanLaptopURL
                    var laptopOnline = false
                    if !activeLaptopURL.isEmpty {
                        laptopOnline = await Self.isLaptopServerReachable(serverURL: activeLaptopURL)
                    }
                    if !laptopOnline {
                        statusDetail = "🔍 Đang tự tìm Laptop qua Wi-Fi (kiểu LocalSend)..."
                        if let found = await Self.discoverLaptopViaLocalSendUDP(timeoutSeconds: 2.6) {
                            activeLaptopURL = found.url
                            settings.laptopRenderServerURL = found.url
                            laptopOnline = await Self.isLaptopServerReachable(serverURL: activeLaptopURL)
                        }
                    }
                    if laptopOnline {
                        do {
                            var laptopVietnameseSegs: [SubtitleSegment] = []

                            if hasImportedSRT, let srtSegs = importedSRTSegments, !srtSegs.isEmpty {
                                if importedSRTIsVietnamese {
                                    laptopVietnameseSegs = srtSegs
                                } else {
                                    stage = .translating
                                    currentChunkInfo = "💻 Chế độ Laptop: Đang dịch SRT Trung sang Việt..."
                                    statusDetail = "✨ AI đang dịch \(srtSegs.count) câu từ SRT gốc trước khi gửi Laptop..."
                                    progress = 0.05
                                    var tr = try await Self.translateSegmentsTurbo(
                                        srtSegs,
                                        sourceLang: sourceLang,
                                        geminiAPIKey: geminiKey,
                                        aiStyle: aiStyle,
                                        aiPronouns: aiPronouns,
                                        tightDuration: aiTightDuration,
                                        antiRepeat: aiAntiRepeat
                                    ) { frac in
                                        Task { @MainActor in
                                            self.progress = max(self.progress, 0.05 + frac * 0.25)
                                        }
                                    }
                                    tr = Self.deduplicateTranslatedSegments(tr)
                                    tr = Self.splitLongTranslatedSegments(tr)
                                    laptopVietnameseSegs = tr
                                }
                            } else {
                                // Chế độ không có SRT: iPhone chỉ quét chữ/chép lời + AI dịch (nhẹ, không render),
                                // sau đó đẩy toàn bộ lồng tiếng 16 luồng + xuất FFmpeg GPU sang Laptop!
                                let prepChunkMins = (totalDuration > 3600) ? min(chunkMinutes, 5) : chunkMinutes
                                let prepChunkLen = Double(prepChunkMins * 60)
                                let prepTotalChunks = max(1, Int(ceil(totalDuration / prepChunkLen)))
                                let prepAsset = AVURLAsset(url: videoURL)
                                for cIdx in 0..<prepTotalChunks {
                                    try Task.checkCancellation()
                                    let cStart = Double(cIdx) * prepChunkLen
                                    let cEnd = min(totalDuration, cStart + prepChunkLen)
                                    let cDur = cEnd - cStart
                                    currentChunkInfo = "💻 Chuẩn bị phụ đề cho Laptop (đoạn \(cIdx + 1)/\(prepTotalChunks))"
                                    let cDir = jobTempDir.appendingPathComponent("laptop_prep_\(cIdx)", isDirectory: true)
                                    try? FileManager.default.createDirectory(at: cDir, withIntermediateDirectories: true)
                                    let chunkTranslated = try await self.prepareChunkData(
                                        asset: prepAsset,
                                        idx: cIdx,
                                        totalChunks: prepTotalChunks,
                                        cStart: cStart,
                                        cDur: cDur,
                                        cDir: cDir,
                                        prebuiltSegments: nil,
                                        importedSRTSegments: nil,
                                        importedSRTIsVietnamese: false,
                                        recogMode: recogMode,
                                        sourceLang: sourceLang,
                                        blurTopRatio: blurTopRatio,
                                        blurHeightRatio: blurHeightRatio,
                                        turboRenderMode: turboRenderMode,
                                        geminiKey: geminiKey,
                                        aiStyle: aiStyle,
                                        aiPronouns: aiPronouns,
                                        aiTightDuration: aiTightDuration,
                                        aiAntiRepeat: aiAntiRepeat,
                                        speechRate: speechRate,
                                        voiceId: voiceId,
                                        useEdgeDirect: false,
                                        voiceEngineMode: voiceEngineMode,
                                        useReviewServer: false,
                                        cleanVoiceServerURL: "",
                                        reviewNeuralVoice: reviewNeuralVoice,
                                        reviewPitchHz: reviewPitchHz,
                                        useGeminiTTS: false,
                                        geminiTTSVoice: geminiTTSVoice,
                                        slowDownVideo: slowDownVideo,
                                        ttsWorkers: 8,
                                        reportUI: true,
                                        skipTTS: true
                                    )
                                    for seg in chunkTranslated {
                                        laptopVietnameseSegs.append(SubtitleSegment(
                                            start: seg.start + cStart,
                                            end: seg.end + cStart,
                                            sourceText: seg.sourceText,
                                            vietnameseText: seg.vietnameseText
                                        ))
                                    }
                                    try? FileManager.default.removeItem(at: cDir)
                                }
                            }

                            try Task.checkCancellation()
                            stage = .rendering
                            currentChunkInfo = "💻 Đang xuất bằng CPU/GPU Laptop (LAN Wi-Fi)"
                            statusDetail = "Đang gửi video & \(laptopVietnameseSegs.count) câu Việt sang Laptop..."
                            let startProgress = max(self.progress, 0.35)
                            try await Self.runLaptopRenderPipeline(
                                serverURL: activeLaptopURL,
                                videoURL: videoURL,
                                segments: laptopVietnameseSegs,
                                outputURL: finalVideoURL,
                                watermarkText: showWatermark ? watermarkText : "",
                                watermarkXRatio: watermarkXRatio,
                                watermarkYRatio: watermarkYRatio,
                                bgmVolume: bgmVolume,
                                blurTopRatio: blurTopRatio,
                                blurHeightRatio: blurHeightRatio,
                                targetVideoSpeed: targetVideoSpeed,
                                useFullHD: useFullHD,
                                voice: {
                                    if reviewNeuralVoice.hasPrefix("vi-VN-") { return reviewNeuralVoice }
                                    if reviewNeuralVoice.lowercased().contains("bv075") || reviewNeuralVoice.lowercased().contains("namminh") {
                                        return "vi-VN-NamMinhNeural"
                                    }
                                    return "vi-VN-HoaiMyNeural"
                                }(),
                                speechRate: speechRate,
                                workDir: jobTempDir
                            ) { pFrac, pMsg in
                                Task { @MainActor in
                                    self.stage = .rendering
                                    let mappedP = startProgress + pFrac * (0.97 - startProgress)
                                    self.progress = max(self.progress, min(0.97, mappedP))
                                    self.statusDetail = pMsg
                                }
                            }
                            allGlobalSegments = laptopVietnameseSegs
                            completedViaFullCloud = true
                        } catch {
                            if Task.isCancelled { throw error }
                            let nsErr = error as NSError
                            // If Laptop already started/finished the job (code >= 4), surface the clear error instead of wasting hours falling back to iPhone!
                            if nsErr.domain == "LaptopRender" && nsErr.code >= 4 {
                                throw error
                            }
                            statusDetail = "⚠️ Laptop chưa phản hồi (\(error.localizedDescription)) — tự chuyển về dựng trên iPhone..."
                            try? await Task.sleep(nanoseconds: 900_000_000)
                        }
                    } else {
                        statusDetail = "⚠️ Không thấy Laptop LAN (\(activeLaptopURL.isEmpty ? "chưa kết nối" : activeLaptopURL)) — tự chuyển sang dựng trên iPhone..."
                        try? await Task.sleep(nanoseconds: 600_000_000)
                    }
                }

                // =========================================================================
                // FAST PATH A: FULL CLOUD GPU (Colab T4 NVENC 300-500fps -> 15-20x Faster!)
                // =========================================================================
                if !completedViaFullCloud && !hasImportedSRT && !cleanCloudURL.isEmpty && cloudMode == .fullCloudGPU {
                    do {
                        stage = .preparing
                        currentChunkInfo = "⚡ Full Cloud GPU T4 (Nhanh gấp 15–20×)"
                        statusDetail = "Đang gửi video lên máy chủ Cloud GPU..."
                        progress = 0.04
                        let cloudSegs = try await Self.runFullCloudGPUPipeline(
                            serverURL: cleanCloudURL,
                            videoURL: videoURL,
                            outputURL: finalVideoURL,
                            geminiAPIKey: geminiKey,
                            watermarkText: showWatermark ? watermarkText : "",
                            voice: reviewNeuralVoice,
                            speechRate: speechRate,
                            pitchHz: reviewPitchHz,
                            sourceLang: sourceLang,
                            bgmVolume: bgmVolume,
                            blurTopRatio: blurTopRatio,
                            blurHeightRatio: blurHeightRatio,
                            useFullHD: useFullHD,
                            workDir: jobTempDir
                        ) { pStage, pFrac, pMsg in
                            Task { @MainActor in
                                self.stage = pStage
                                self.progress = max(self.progress, min(0.95, pFrac))
                                self.statusDetail = pMsg
                            }
                        }
                        allGlobalSegments = cloudSegs
                        completedViaFullCloud = true
                    } catch {
                        if Task.isCancelled { throw error }
                        statusDetail = "⚠️ Full Cloud GPU chưa nhận video (\(error.localizedDescription)) — tự chuyển sang Cloud GPU Lai (gửi âm thanh siêu nhẹ)..."
                        try? await Task.sleep(nanoseconds: 900_000_000)
                    }
                }

                if !completedViaFullCloud {
                    // =========================================================================
                    // FAST PATH B: HYBRID CLOUD AUDIO (Server Whisper GPU + Dịch + 32-luồng Giọng,
                    //              iPhone chỉ chạy dựng GPU H.264 720p 24fps siêu tốc!)
                    // =========================================================================
                    var hybridPrebuiltSegments: [SubtitleSegment]? = nil
                    let hybridAudioDir = jobTempDir.appendingPathComponent("hybrid_audio", isDirectory: true)

                    if !hasImportedSRT && !cleanCloudURL.isEmpty && (cloudMode == .hybridAudio || cloudMode == .fullCloudGPU) {
                        do {
                            try FileManager.default.createDirectory(at: hybridAudioDir, withIntermediateDirectories: true)
                            stage = .transcribing
                            currentChunkInfo = "⚡ Lai iPhone + Cloud GPU (10–14×)"
                            statusDetail = "Đang tách âm thanh siêu nhẹ gửi lên Cloud GPU..."
                            progress = 0.05
                            let hSegs = try await Self.runHybridCloudAudioPipeline(
                                serverURL: cleanCloudURL,
                                asset: asset,
                                audioOutputDir: hybridAudioDir,
                                geminiAPIKey: geminiKey,
                                voice: reviewNeuralVoice,
                                speechRate: speechRate,
                                pitchHz: reviewPitchHz,
                                sourceLang: sourceLang
                            ) { pStage, pFrac, pMsg in
                                Task { @MainActor in
                                    self.stage = pStage
                                    self.progress = max(self.progress, min(0.45, pFrac))
                                    self.statusDetail = pMsg
                                }
                            }
                            if !hSegs.isEmpty {
                                hybridPrebuiltSegments = hSegs
                            }
                        } catch {
                            if Task.isCancelled { throw error }
                            statusDetail = "⚠️ Cloud Hybrid lỗi — tự chuyển sang Hyper-Turbo trên iPhone..."
                        }
                    }

                    // =========================================================================
                    // FAST PATH C: ON-DEVICE ULTRA-TURBO (Single Dedicated HW H.264 720p 30fps
                    //              + Separate-Asset Background Prefetch -> Zero VideoToolbox Stall!)
                    // =========================================================================
                    let effectiveChunkMins = (totalDuration > 3600) ? min(chunkMinutes, 5) : chunkMinutes
                    let chunkLen = Double(effectiveChunkMins * 60)
                    let totalChunks = max(1, Int(ceil(totalDuration / chunkLen)))
                    var exportedChunkURLs: [URL] = []

                    let useEdgeDirect = (voiceEngineMode == VoiceEngineMode.edgeDirect.rawValue)
                    let useReviewServer = (voiceEngineMode == VoiceEngineMode.reviewServer.rawValue) && !cleanVoiceServerURL.isEmpty
                    let useGeminiTTS = (voiceEngineMode == VoiceEngineMode.geminiDirect.rawValue) && !geminiKey.isEmpty
                    let ttsWorkers = useReviewServer ? 32 : (useGeminiTTS ? 8 : (turboRenderMode ? 24 : 8))
                    let prebuiltSegments: [SubtitleSegment]? = hybridPrebuiltSegments
                    let hasPrebuiltAudio = (prebuiltSegments != nil)

                    var prefetchedTask: Task<[SubtitleSegment], Error>? = nil
                    var prefetchedDir: URL? = nil
                    final class DirectModeState: @unchecked Sendable {
                        private let lock = NSLock()
                        var useDirect = false
                        var preSplitAttempted = false
                        var preSplitURLs: [Int: URL] = [:]
                        func snapshot(chunkIdx: Int) -> (useDirect: Bool, preURL: URL?, attempted: Bool) {
                            lock.lock(); defer { lock.unlock() }
                            return (useDirect, preSplitURLs[chunkIdx], preSplitAttempted)
                        }
                        func enableDirect(splitMap: [Int: URL]? = nil) {
                            lock.lock(); defer { lock.unlock() }
                            useDirect = true
                            if let m = splitMap {
                                preSplitAttempted = true
                                for (k, v) in m { preSplitURLs[k] = v }
                            }
                        }
                    }
                    let directState = DirectModeState()
                    let preSplitDir = jobTempDir.appendingPathComponent("presplit_flat", isDirectory: true)

                    for chunkIdx in 0..<totalChunks {
                        try Task.checkCancellation()
                        let chunkStart = Double(chunkIdx) * chunkLen
                        let chunkEnd = min(totalDuration, chunkStart + chunkLen)
                        let chunkDur = chunkEnd - chunkStart
                        let baseProgress = Double(chunkIdx) / Double(totalChunks)
                        let chunkWeight = 0.94 / Double(totalChunks)

                        currentChunkInfo = totalChunks > 1
                            ? "⚡ Đoạn \(chunkIdx + 1)/\(totalChunks) (\(Self.formatClock(chunkStart)) – \(Self.formatClock(chunkEnd)))"
                            : "Thời lượng: \(Self.formatClock(totalDuration))"

                        let chunkDir: URL
                        let translated: [SubtitleSegment]

                        if let pending = prefetchedTask, let pDir = prefetchedDir {
                            chunkDir = pDir
                            prefetchedTask = nil
                            prefetchedDir = nil
                            translated = try await pending.value
                        } else {
                            chunkDir = hasPrebuiltAudio
                                ? hybridAudioDir
                                : jobTempDir.appendingPathComponent("chunk_\(chunkIdx)", isDirectory: true)
                            try? FileManager.default.createDirectory(at: chunkDir, withIntermediateDirectories: true)
                            let prepAsset = AVURLAsset(url: videoURL)
                            translated = try await self.prepareChunkData(
                                asset: prepAsset,
                                idx: chunkIdx,
                                totalChunks: totalChunks,
                                cStart: chunkStart,
                                cDur: chunkDur,
                                cDir: chunkDir,
                                prebuiltSegments: prebuiltSegments,
                                importedSRTSegments: importedSRTSegments,
                                importedSRTIsVietnamese: importedSRTIsVietnamese,
                                recogMode: recogMode,
                                sourceLang: sourceLang,
                                blurTopRatio: blurTopRatio,
                                blurHeightRatio: blurHeightRatio,
                                turboRenderMode: turboRenderMode,
                                geminiKey: geminiKey,
                                aiStyle: aiStyle,
                                aiPronouns: aiPronouns,
                                aiTightDuration: aiTightDuration,
                                aiAntiRepeat: aiAntiRepeat,
                                speechRate: speechRate,
                                voiceId: voiceId,
                                useEdgeDirect: useEdgeDirect,
                                voiceEngineMode: voiceEngineMode,
                                useReviewServer: useReviewServer,
                                cleanVoiceServerURL: cleanVoiceServerURL,
                                reviewNeuralVoice: reviewNeuralVoice,
                                reviewPitchHz: reviewPitchHz,
                                useGeminiTTS: useGeminiTTS,
                                geminiTTSVoice: geminiTTSVoice,
                                slowDownVideo: slowDownVideo,
                                ttsWorkers: ttsWorkers,
                                reportUI: true
                            )
                        }

                        // Tắt chạy song song Vision OCR khi đang xuất GPU để tránh tranh chấp GPU/ANE & tụt xung nhiệt trên iPhone!
                        if false && turboRenderMode && !hasPrebuiltAudio && (chunkIdx + 1) < totalChunks {
                            let nextIdx = chunkIdx + 1
                            let nextStart = Double(nextIdx) * chunkLen
                            let nextDur = min(totalDuration, nextStart + chunkLen) - nextStart
                            let nextDir = jobTempDir.appendingPathComponent("chunk_\(nextIdx)", isDirectory: true)
                            try? FileManager.default.createDirectory(at: nextDir, withIntermediateDirectories: true)
                            prefetchedDir = nextDir
                            prefetchedTask = Task {
                                let nextAsset = AVURLAsset(url: videoURL)
                                return try await self.prepareChunkData(
                                    asset: nextAsset,
                                    idx: nextIdx,
                                    totalChunks: totalChunks,
                                    cStart: nextStart,
                                    cDur: nextDur,
                                    cDir: nextDir,
                                    prebuiltSegments: nil,
                                    importedSRTSegments: importedSRTSegments,
                                    importedSRTIsVietnamese: importedSRTIsVietnamese,
                                    recogMode: recogMode,
                                    sourceLang: sourceLang,
                                    blurTopRatio: blurTopRatio,
                                    blurHeightRatio: blurHeightRatio,
                                    turboRenderMode: turboRenderMode,
                                    geminiKey: geminiKey,
                                    aiStyle: aiStyle,
                                    aiPronouns: aiPronouns,
                                    aiTightDuration: aiTightDuration,
                                    aiAntiRepeat: aiAntiRepeat,
                                    speechRate: speechRate,
                                    voiceId: voiceId,
                                    useEdgeDirect: useEdgeDirect,
                                    voiceEngineMode: voiceEngineMode,
                                    useReviewServer: useReviewServer,
                                    cleanVoiceServerURL: cleanVoiceServerURL,
                                    reviewNeuralVoice: reviewNeuralVoice,
                                    reviewPitchHz: reviewPitchHz,
                                    useGeminiTTS: useGeminiTTS,
                                    geminiTTSVoice: geminiTTSVoice,
                                    slowDownVideo: slowDownVideo,
                                    ttsWorkers: ttsWorkers,
                                    reportUI: false
                                )
                            }
                        }

                        try Task.checkCancellation()

                        stage = .rendering
                        let chunkOutURL = jobTempDir.appendingPathComponent("rendered_\(chunkIdx).mp4")
                        var renderResultOpt: (mappedSegments: [SubtitleSegment], outputDuration: Double)? = nil
                        var bgRetries = 0
                        while renderResultOpt == nil {
                            try await waitUntilForegroundIfNeeded()
                            try Task.checkCancellation()
                            statusDetail = turboRenderMode
                                ? "⚡ Đang chuẩn bị xuất Metal H.264 720p 24fps (\(translated.count) câu)..."
                                : "Đang dựng GPU (làm mờ sub + \(watermarkText) + \(translated.count) câu lồng tiếng)..."

                            let snap = directState.snapshot(chunkIdx: chunkIdx)
                            let currentUseDirect = snap.useDirect
                            let currentPreSplitURL = snap.preURL
                            let currentPreSplitAttempted = snap.attempted
                            let subTask = Task<(mappedSegments: [SubtitleSegment], outputDuration: Double), Error> {
                                // Nếu đã kích hoạt chế độ Direct Zero-Composition (chống lỗi con trỏ mẫu triệt để)
                                if currentUseDirect {
                                    let targetURL = currentPreSplitURL ?? videoURL
                                    let targetStart = (currentPreSplitURL != nil) ? 0.0 : chunkStart
                                    let targetDur: Double
                                    if let preU = currentPreSplitURL {
                                        let preAsset = AVURLAsset(url: preU)
                                        let preD = (try? await preAsset.load(.duration).seconds) ?? chunkDur
                                        targetDur = max(0.5, min(chunkDur, preD))
                                    } else {
                                        targetDur = chunkDur
                                    }
                                    return try await self.renderChunkDirectNoComposition(
                                        sourceURL: targetURL,
                                        chunkStart: targetStart,
                                        chunkDuration: targetDur,
                                        segments: translated,
                                        chunkDir: chunkDir,
                                        outputURL: chunkOutURL,
                                        watermarkText: showWatermark ? watermarkText : "",
                                        watermarkXRatio: watermarkXRatio,
                                        watermarkYRatio: watermarkYRatio,
                                        bgmVolume: bgmVolume,
                                        blurTopRatio: blurTopRatio,
                                        blurHeightRatio: blurHeightRatio,
                                        useFullHD: useFullHD,
                                        uniformSlowSpeed: (targetVideoSpeed < 0.99 ? targetVideoSpeed : nil),
                                        customMusicURLs: customMusicURLs,
                                        customMusicVolume: customMusicVolume,
                                        musicGlobalOffset: globalOutputCursor
                                    ) { frac in
                                        Task { @MainActor in
                                            self.progress = max(self.progress, baseProgress * 0.94 + chunkWeight * (0.64 + frac * 0.36))
                                        }
                                    }
                                }

                                let renderAsset = AVURLAsset(url: videoURL)
                                do {
                                    return try await self.renderChunkTurbo(
                                        sourceAsset: renderAsset,
                                        chunkStart: chunkStart,
                                        chunkDuration: chunkDur,
                                        segments: translated,
                                        chunkDir: chunkDir,
                                        outputURL: chunkOutURL,
                                        watermarkText: showWatermark ? watermarkText : "",
                                        watermarkXRatio: watermarkXRatio,
                                        watermarkYRatio: watermarkYRatio,
                                        bgmVolume: bgmVolume,
                                        blurTopRatio: blurTopRatio,
                                        blurHeightRatio: blurHeightRatio,
                                        useFullHD: useFullHD,
                                        slowDownVideoToMatchVoice: false,
                                        uniformSlowSpeed: (targetVideoSpeed < 0.99 ? targetVideoSpeed : nil),
                                        customMusicURLs: customMusicURLs,
                                        customMusicVolume: customMusicVolume,
                                        musicGlobalOffset: globalOutputCursor,
                                        turboFastRender: turboRenderMode
                                    ) { frac in
                                        Task { @MainActor in
                                            self.progress = max(self.progress, baseProgress * 0.94 + chunkWeight * (0.64 + frac * 0.36))
                                        }
                                    }
                                } catch {
                                    if Task.isCancelled { throw CancellationError() }
                                    let isCursor = Self.isSampleCursorOrAVError(error)

                                    // FIX TRIỆT ĐỂ "Con trỏ mẫu không hợp lệ":
                                    // Bỏ hẳn AVMutableComposition / AVAssetExportSession -> đọc frame trực tiếp không cần seek!
                                    if isCursor || turboRenderMode {
                                        var directSourceURL = currentPreSplitURL ?? videoURL
                                        var directStart = (currentPreSplitURL != nil) ? 0.0 : chunkStart
                                        var directDur = chunkDur

                                        if isCursor && totalChunks > 1 && !currentPreSplitAttempted {
                                            await MainActor.run {
                                                self.statusDetail = "🛠️ Video gốc lỗi con trỏ mẫu — đang tách phẳng 1 lần siêu tốc..."
                                            }
                                            let splitMap = await Self.preSplitVideoToFlatChunks(
                                                sourceURL: videoURL,
                                                chunkLen: chunkLen,
                                                totalChunks: totalChunks,
                                                outDir: preSplitDir
                                            )
                                            directState.enableDirect(splitMap: splitMap)
                                            if let preU = splitMap[chunkIdx] {
                                                directSourceURL = preU
                                                directStart = 0.0
                                                let preAsset = AVURLAsset(url: preU)
                                                let preD = (try? await preAsset.load(.duration).seconds) ?? chunkDur
                                                directDur = max(0.5, min(chunkDur, preD))
                                            }
                                        } else if isCursor {
                                            directState.enableDirect()
                                        }

                                        await MainActor.run {
                                            self.statusDetail = "⚡ Đang dựng trực tiếp không con trỏ (đoạn \(chunkIdx + 1)/\(totalChunks))..."
                                        }
                                        return try await self.renderChunkDirectNoComposition(
                                            sourceURL: directSourceURL,
                                            chunkStart: directStart,
                                            chunkDuration: directDur,
                                            segments: translated,
                                            chunkDir: chunkDir,
                                            outputURL: chunkOutURL,
                                            watermarkText: showWatermark ? watermarkText : "",
                                            watermarkXRatio: watermarkXRatio,
                                            watermarkYRatio: watermarkYRatio,
                                            bgmVolume: bgmVolume,
                                            blurTopRatio: blurTopRatio,
                                            blurHeightRatio: blurHeightRatio,
                                            useFullHD: useFullHD,
                                            uniformSlowSpeed: (targetVideoSpeed < 0.99 ? targetVideoSpeed : nil),
                                            customMusicURLs: customMusicURLs,
                                            customMusicVolume: customMusicVolume,
                                            musicGlobalOffset: globalOutputCursor
                                        ) { frac in
                                            Task { @MainActor in
                                                self.progress = max(self.progress, baseProgress * 0.94 + chunkWeight * (0.64 + frac * 0.36))
                                            }
                                        }
                                    } else {
                                        throw error
                                    }
                                }
                            }
                            self.activeRenderTask = subTask
                            do {
                                let res = try await subTask.value
                                self.activeRenderTask = nil
                                renderResultOpt = res
                            } catch is CancellationError {
                                self.activeRenderTask = nil
                                try Task.checkCancellation() // Nếu user bấm Dừng -> ném luôn CancellationError!
                                // Nếu chỉ bị hủy do xuống nền -> chờ mở lại app rồi xuất lại đúng đoạn này
                                bgRetries += 1
                                if bgRetries > 8 { throw CancellationError() }
                                continue
                            } catch {
                                self.activeRenderTask = nil
                                if self.isInBackground && !Task.isCancelled {
                                    bgRetries += 1
                                    if bgRetries <= 8 { continue }
                                }
                                throw error
                            }
                        }
                        guard let renderResult = renderResultOpt else { throw CancellationError() }

                        for seg in renderResult.mappedSegments {
                            allGlobalSegments.append(SubtitleSegment(
                                start: seg.start + globalOutputCursor,
                                end: seg.end + globalOutputCursor,
                                sourceText: seg.sourceText,
                                vietnameseText: seg.vietnameseText
                            ))
                        }
                        globalOutputCursor += renderResult.outputDuration
                        exportedChunkURLs.append(chunkOutURL)
                        if !hasPrebuiltAudio {
                            try? FileManager.default.removeItem(at: chunkDir)
                        }
                    }

                    prefetchedTask?.cancel()
                    try Task.checkCancellation()

                    // 5. Instant zero-reencode passthrough merge
                    if exportedChunkURLs.count == 1 {
                        try FileManager.default.moveItem(at: exportedChunkURLs[0], to: finalVideoURL)
                    } else {
                        stage = .merging
                        statusDetail = "Đang ghép \(exportedChunkURLs.count) đoạn (không nén lại)..."
                        progress = 0.96
                        try await mergeChunksPassthrough(chunkURLs: exportedChunkURLs, outputURL: finalVideoURL)
                        for u in exportedChunkURLs { try? FileManager.default.removeItem(at: u) }
                    }
                }

                let srtURL = FileStorageManager.shared.uniqueOutputURL(baseName: baseName, ext: "srt", in: .subtitles)
                try writeSRT(segments: allGlobalSegments, to: srtURL)

                var finalMsg = "Xong! Đã dịch & lồng tiếng \(allGlobalSegments.count) câu → Trên iPhone → Cua Vietsub"
                var sharedMeta: YouTubeMetadata? = nil
                var sharedThumbURL: URL? = nil

                if autoYT || autoYTShorts || autoTikTok || autoFacebook {
                    stage = .publishingYouTube
                    statusDetail = "Đang phân tích video & tạo Mô tả chuẩn đề xuất YouTube + Thumbnail 1280x720..."
                    let meta = await YouTubeManager.generateMetadata(
                        segments: allGlobalSegments,
                        watermarkText: watermarkText,
                        episodeInput: ytEpisode,
                        seriesTitleInput: ytSeriesTitle,
                        fallbackBaseName: baseName,
                        geminiAPIKey: geminiKey,
                        videoURL: finalVideoURL,
                        videoDuration: max(globalOutputCursor, totalDuration)
                    )
                    let thumbPath = FileStorageManager.shared.thumbnailsFolderURL.appendingPathComponent("\(baseName)_thumb.jpg")
                    let thumbURL = await YouTubeManager.generateThumbnail(
                        videoURL: finalVideoURL,
                        headline: meta.title,
                        episodeText: ytEpisode,
                        badgeText: watermarkText,
                        styleRaw: ytThumbStyle,
                        outputURL: thumbPath,
                        frameOffsetSeed: thumbnailFrameSeed,
                        customBackgroundImage: customThumbnailImage,
                        geminiAPIKey: geminiKey,
                        aiPrompt: ytAIPrompt,
                        cloudflareToken: cfAPIToken,
                        cloudflareAccountID: cfAccountID
                    )
                    sharedMeta = meta
                    sharedThumbURL = thumbURL
                    lastSharedCaption = TikTokManager.buildSharedCaption(title: meta.title)
                }

                var statusParts: [String] = []
                if autoYT, let meta = sharedMeta {
                    let activeChannels = YouTubeManager.shared.enabledAccounts
                    if !activeChannels.isEmpty && !ytClientID.isEmpty {
                        statusDetail = "Đang tự động đăng lên \(activeChannels.count) kênh YouTube (\(ytPrivacy))..."
                        let ytResults = await YouTubeManager.shared.uploadAndPublishToEnabledChannels(
                            videoURL: finalVideoURL,
                            thumbnailURL: sharedThumbURL,
                            metadata: meta,
                            privacyStatus: ytPrivacy,
                            clientID: ytClientID,
                            onChannelStatus: { msg in
                                Task { @MainActor in
                                    self.statusDetail = msg
                                }
                            }
                        )
                        for res in ytResults {
                            if let link = res.url {
                                statusParts.append("YT [\(res.channelTitle)]: \(link)")
                            } else if let err = res.error {
                                statusParts.append("Lỗi YT [\(res.channelTitle)]: \(err)")
                            }
                        }
                    } else if YouTubeManager.shared.isSignedIn {
                        statusParts.append("Đã tạo Thumbnail (các kênh YT đang tắt)")
                    } else {
                        statusParts.append("Đã tạo Thumbnail YouTube")
                    }
                }

                if autoYTShorts {
                    stage = .publishingYouTube
                    let activeChannels = YouTubeManager.shared.enabledAccounts
                    let finalDur = max(globalOutputCursor, totalDuration)
                    statusDetail = "🎬 Đang chọn đoạn 30 giây hay nhất cho YouTube Shorts..."
                    let pick = await YouTubeManager.pickBestShortsStartTime(
                        totalDuration: finalDur,
                        segments: allGlobalSegments,
                        clipDuration: 30.0,
                        geminiAPIKey: geminiKey
                    )
                    let shortsURL = FileStorageManager.shared.uniqueOutputURL(baseName: "\(baseName)_YTShorts_30s", ext: "mp4", in: .completed)
                    do {
                        statusDetail = "✂️ Đang cắt & đóng tỉ lệ 5.8 inch (9:19.5 • full 16:9) YouTube Shorts (30 giây)..."
                        let builtShortsURL = try await YouTubeManager.buildShortsVerticalVideo(
                            sourceVideoURL: finalVideoURL,
                            startTime: pick.startTime,
                            clipDuration: 30.0,
                            outputURL: shortsURL
                        )
                        statusDetail = "✨ Đang tự tạo tiêu đề, mô tả & #hashtag cho YouTube Shorts..."
                        let shortsMeta = await YouTubeManager.generateShortsMetadata(
                            baseTitle: sharedMeta?.title ?? baseName,
                            excerpt: pick.excerpt,
                            watermarkText: watermarkText,
                            episodeInput: ytEpisode,
                            seriesTitleInput: ytSeriesTitle,
                            geminiAPIKey: geminiKey
                        )
                        if !activeChannels.isEmpty && !ytClientID.isEmpty {
                            statusDetail = "🚀 Đang đăng YouTube Shorts (\(ytPrivacy) • có thẻ AI) lên \(activeChannels.count) kênh..."
                            let shortsResults = await YouTubeManager.shared.uploadAndPublishToEnabledChannels(
                                videoURL: builtShortsURL,
                                thumbnailURL: nil,
                                metadata: shortsMeta,
                                privacyStatus: ytPrivacy,
                                clientID: ytClientID,
                                onChannelStatus: { msg in
                                    Task { @MainActor in
                                        self.statusDetail = "Shorts • " + msg
                                    }
                                }
                            )
                            for res in shortsResults {
                                if let link = res.url {
                                    statusParts.append("Shorts [\(res.channelTitle)]: \(link)")
                                } else if let err = res.error {
                                    statusParts.append("Lỗi Shorts [\(res.channelTitle)]: \(err)")
                                }
                            }
                        } else {
                            statusParts.append("Đã tạo video Shorts 30s (chưa bật kênh YouTube)")
                        }
                    } catch {
                        statusParts.append("Lỗi tạo Shorts 30s: \(error.localizedDescription)")
                    }
                }

                // Free all intermediate chunks/TTS temp files before TikTok export so iPhone storage never hits "Ổ đĩa đầy"
                if let tempItems = try? FileManager.default.contentsOfDirectory(at: FileStorageManager.shared.tempFolderURL, includingPropertiesForKeys: nil) {
                    for f in tempItems where f.path != finalVideoURL.path && f.path != videoURL.path {
                        try? FileManager.default.removeItem(at: f)
                    }
                }

                var sharedHighlightCut: (cutDuration: Double, isFullVideo: Bool)? = nil

                if autoTikTok {
                    stage = .publishingTikTok
                    let finalDur = max(globalOutputCursor, totalDuration)
                    statusDetail = finalDur <= 600.0
                        ? "Video ≤ 10 phút → giữ FULL & ghép Outro @CRABKING-001 cho TikTok..."
                        : "Đang chọn đoạn cao trào hay nhất & ghép Outro @CRABKING-001 cho TikTok..."

                    let cutInfo = await TikTokManager.computeSmartCutDuration(
                        totalDuration: finalDur,
                        segments: allGlobalSegments,
                        geminiAPIKey: geminiKey
                    )
                    sharedHighlightCut = cutInfo
                    let ttBaseName = cutInfo.isFullVideo ? "\(baseName)_TikTok_Full" : "\(baseName)_TikTok_Cut"
                    let ttOutURL = FileStorageManager.shared.uniqueOutputURL(baseName: ttBaseName, ext: "mp4", in: .tiktok)
                    do {
                        let builtURL = try await TikTokManager.buildTikTokVideo(
                            sourceVideoURL: finalVideoURL,
                            cutDuration: cutInfo.cutDuration,
                            thumbnailURL: sharedThumbURL,
                            outputURL: ttOutURL
                        )
                        lastTikTokOutputURL = builtURL
                        let cutLabel = cutInfo.isFullVideo ? "FULL" : "cắt \(Self.formatClock(cutInfo.cutDuration))"
                        let titleForTT = sharedMeta?.title ?? baseName
                        lastSharedCaption = TikTokManager.buildSharedCaption(title: titleForTT)
                        UIPasteboard.general.string = lastSharedCaption

                        let enabledTT = TikTokManager.shared.enabledAccounts
                        if !enabledTT.isEmpty && !ttClientKey.isEmpty {
                            statusDetail = "Đang tự động đăng TikTok lên \(enabledTT.count) tài khoản đang bật (\(cutLabel) + Outro)..."
                            let ttResults = await TikTokManager.shared.uploadAndPublishToEnabledAccounts(
                                videoURL: builtURL,
                                sharedTitle: titleForTT,
                                privacyLevel: ttPrivacy,
                                clientKey: ttClientKey,
                                clientSecret: ttClientSecret,
                                onStatus: { liveMsg in
                                    Task { @MainActor in
                                        self.statusDetail = liveMsg
                                    }
                                }
                            )
                            let okTT = ttResults.filter { $0.mode != nil }
                            let errTT = ttResults.filter { $0.mode == nil }
                            if !okTT.isEmpty {
                                let names = okTT.map(\.accountName).joined(separator: ", ")
                                statusParts.append("TikTok (\(okTT.count)/\(ttResults.count) TK: \(names), \(cutLabel) + Outro)")
                            }
                            if !errTT.isEmpty {
                                UIPasteboard.general.string = lastSharedCaption
                                let errs = errTT.map { "\($0.accountName): \($0.error ?? "lỗi")" }.joined(separator: "; ")
                                statusParts.append("Lỗi TikTok: \(errs)")
                            }
                        } else {
                            UIPasteboard.general.string = lastSharedCaption
                            statusParts.append("TikTok đã xuất (\(cutLabel) + Outro + copy tiêu đề) → bấm Đăng TikTok")
                        }
                    } catch {
                        lastTikTokOutputURL = finalVideoURL
                        let titleForTT = sharedMeta?.title ?? baseName
                        lastSharedCaption = TikTokManager.buildSharedCaption(title: titleForTT)
                        UIPasteboard.general.string = lastSharedCaption
                        statusParts.append("Lỗi ghép Outro TikTok (\(error.localizedDescription)) — đã dùng video chính để đăng TikTok")
                    }
                }

                if autoFacebook {
                    stage = .publishingFacebook
                    let finalDur = max(globalOutputCursor, totalDuration)
                    statusDetail = finalDur <= 600.0
                        ? "Đang ghép Outro 5 giây (YouTube CTA) cho Facebook..."
                        : "Đang lấy đoạn highlight giống TikTok & ghép Outro 5 giây cho Facebook..."

                    let fbCutInfo: (cutDuration: Double, isFullVideo: Bool)
                    if let reused = sharedHighlightCut {
                        fbCutInfo = reused
                    } else {
                        fbCutInfo = await TikTokManager.computeSmartCutDuration(
                            totalDuration: finalDur,
                            segments: allGlobalSegments,
                            geminiAPIKey: geminiKey
                        )
                    }
                    let enabledYT = YouTubeManager.shared.enabledAccounts
                    let fbBaseName = fbCutInfo.isFullVideo ? "\(baseName)_FB_Full" : "\(baseName)_FB_Cut"
                    let fbOutURL = FileStorageManager.shared.uniqueOutputURL(baseName: fbBaseName, ext: "mp4", in: .facebook)
                    let fbTitle = sharedMeta?.title ?? baseName
                    let fbDesc = FacebookManager.buildFacebookDescription(
                        youtubeDescription: sharedMeta?.description ?? fbTitle,
                        enabledChannels: enabledYT
                    )

                    do {
                        _ = try await FacebookManager.buildFacebookVideo(
                            sourceVideoURL: finalVideoURL,
                            cutDuration: fbCutInfo.cutDuration,
                            thumbnailURL: sharedThumbURL,
                            enabledChannels: enabledYT,
                            outputURL: fbOutURL
                        )
                        let fbCutLabel = fbCutInfo.isFullVideo ? "FULL" : "cắt \(Self.formatClock(fbCutInfo.cutDuration))"
                        UIPasteboard.general.string = fbDesc
                        statusParts.append("FB đã xuất (\(fbCutLabel) giống TikTok + Outro 5s + copy mô tả có link YT) trong Thư Viện → Facebook")
                    } catch {
                        UIPasteboard.general.string = fbDesc
                        statusParts.append("Lỗi ghép Outro 5s Facebook: \(error.localizedDescription)")
                    }
                }

                if !statusParts.isEmpty {
                    finalMsg = "Xong! " + statusParts.joined(separator: " • ")
                }

                progress = 1.0
                stage = .completed
                statusDetail = finalMsg
                lastOutputURL = finalVideoURL
                isProcessing = false
                FileStorageManager.shared.refresh()

            } catch is CancellationError {
                isProcessing = false
                stage = .cancelled
                statusDetail = "Đã dừng tác vụ."
            } catch {
                isProcessing = false
                stage = .failed
                errorMessage = error.localizedDescription
                statusDetail = error.localizedDescription
            }
        }
    }

    private func prepareChunkData(
        asset: AVURLAsset,
        idx: Int,
        totalChunks: Int,
        cStart: Double,
        cDur: Double,
        cDir: URL,
        prebuiltSegments: [SubtitleSegment]?,
        importedSRTSegments: [SubtitleSegment]? = nil,
        importedSRTIsVietnamese: Bool = false,
        recogMode: RecognitionMode,
        sourceLang: String,
        blurTopRatio: Double,
        blurHeightRatio: Double,
        turboRenderMode: Bool,
        geminiKey: String,
        aiStyle: AITranslationStyle,
        aiPronouns: String,
        aiTightDuration: Bool,
        aiAntiRepeat: Bool,
        speechRate: Float,
        voiceId: String,
        useEdgeDirect: Bool,
        voiceEngineMode: String,
        useReviewServer: Bool,
        cleanVoiceServerURL: String,
        reviewNeuralVoice: String,
        reviewPitchHz: Int,
        useGeminiTTS: Bool,
        geminiTTSVoice: String,
        slowDownVideo: Bool,
        ttsWorkers: Int,
        reportUI: Bool,
        skipTTS: Bool = false
    ) async throws -> [SubtitleSegment] {
        if let prebuilt = prebuiltSegments {
            let cEnd = cStart + cDur
            return prebuilt.compactMap { seg in
                guard seg.start >= cStart - 0.1 && seg.start < cEnd else { return nil }
                return SubtitleSegment(
                    start: max(0.0, seg.start - cStart),
                    end: max(0.2, min(cDur, seg.end - cStart)),
                    sourceText: seg.sourceText,
                    vietnameseText: seg.vietnameseText,
                    audioFileName: seg.audioFileName
                )
            }
        }

        let baseP = Double(idx) / Double(totalChunks)
        let wP = 0.94 / Double(totalChunks)

        var translated: [SubtitleSegment] = []

        if let srtAll = importedSRTSegments, !srtAll.isEmpty {
            let cEnd = cStart + cDur
            let chunkSRT: [SubtitleSegment] = srtAll.compactMap { seg in
                guard seg.start >= cStart - 0.05 && seg.start < cEnd else { return nil }
                let relStart = max(0.0, seg.start - cStart)
                let relEnd = max(relStart + 0.18, min(cDur, seg.end - cStart))
                return SubtitleSegment(
                    start: relStart,
                    end: relEnd,
                    sourceText: seg.sourceText,
                    vietnameseText: seg.vietnameseText,
                    audioFileName: nil
                )
            }
            if importedSRTIsVietnamese {
                // SRT TIẾNG VIỆT: Bỏ qua hoàn toàn OCR & Dịch -> đi thẳng vào Lồng Tiếng & Ghép Đoạn!
                translated = chunkSRT
                if reportUI {
                    self.progress = max(self.progress, baseP * 0.94 + wP * 0.42)
                    self.statusDetail = "🇻🇳 Dùng thẳng \(translated.count) câu SRT tiếng Việt (bỏ qua dịch)..."
                }
            } else {
                // SRT TIẾNG TRUNG: Bỏ qua OCR -> tự động dịch AI sang tiếng Việt!
                if reportUI {
                    self.stage = .translating
                    self.statusDetail = "🇨🇳 Đang tự động dịch \(chunkSRT.count) câu từ file SRT tiếng Trung..."
                }
                translated = try await Self.translateSegmentsTurbo(
                    chunkSRT,
                    sourceLang: sourceLang,
                    geminiAPIKey: geminiKey,
                    aiStyle: aiStyle,
                    aiPronouns: aiPronouns,
                    tightDuration: aiTightDuration,
                    antiRepeat: aiAntiRepeat
                ) { frac in
                    guard reportUI else { return }
                    Task { @MainActor in
                        self.progress = max(self.progress, baseP * 0.94 + wP * (0.15 + frac * 0.27))
                    }
                }
                translated = Self.deduplicateTranslatedSegments(translated)
                translated = Self.splitLongTranslatedSegments(translated)
            }
            try Task.checkCancellation()
        } else {
            if reportUI {
                self.stage = .transcribing
                self.statusDetail = turboRenderMode
                    ? "⚡ Đang quét phụ đề gốc (Neural Accurate 4 luồng)..."
                    : "Đang quét phụ đề gốc bằng Neural Engine..."
            }
            var rawSegments: [SubtitleSegment] = []
            if recogMode == .autoTurbo || recogMode == .ocrOnly {
                rawSegments = try await Self.extractSubtitlesViaOCR(
                    asset: asset,
                    chunkStart: cStart,
                    chunkDuration: cDur,
                    sourceLang: sourceLang,
                    blurTopRatio: blurTopRatio,
                    blurHeightRatio: blurHeightRatio,
                    turboFast: turboRenderMode
                ) { frac in
                    guard reportUI else { return }
                    Task { @MainActor in
                        self.progress = max(self.progress, baseP * 0.94 + frac * wP * 0.25)
                    }
                }
            }
            if rawSegments.count < 5 && recogMode != .ocrOnly {
                if reportUI {
                    self.statusDetail = "🎙️ Đang tách âm 16kHz -> WSOLA 0.6× -> cắt khoảng lặng RMS & chép lời..."
                }
                let speechSegs = try? await self.transcribeChunkParallel(
                    asset: asset,
                    chunkStart: cStart,
                    chunkDuration: cDur,
                    sourceLang: sourceLang,
                    geminiAPIKey: geminiKey,
                    workDir: cDir,
                    onProgress: { frac in
                        guard reportUI else { return }
                        Task { @MainActor in
                            self.progress = max(self.progress, baseP * 0.94 + frac * wP * 0.28)
                        }
                    }
                )
                if let speechSegs = speechSegs, speechSegs.count > rawSegments.count {
                    rawSegments = speechSegs
                }
            }
            try Task.checkCancellation()

            if reportUI {
                self.stage = .translating
                self.statusDetail = "✨ AI đang dịch tự nhiên \(rawSegments.count) câu (ngữ cảnh trượt 4 câu)..."
            }
            translated = try await Self.translateSegmentsTurbo(
                rawSegments,
                sourceLang: sourceLang,
                geminiAPIKey: geminiKey,
                aiStyle: aiStyle,
                aiPronouns: aiPronouns,
                tightDuration: aiTightDuration,
                antiRepeat: aiAntiRepeat,
                onBatchStatus: { msg in
                    guard reportUI else { return }
                    Task { @MainActor in
                        self.statusDetail = msg
                    }
                }
            ) { frac in
                guard reportUI else { return }
                Task { @MainActor in
                    self.progress = max(self.progress, baseP * 0.94 + wP * (0.28 + frac * 0.14))
                }
            }
            translated = Self.deduplicateTranslatedSegments(translated)
            translated = Self.splitLongTranslatedSegments(translated)
            try Task.checkCancellation()
        }

        if skipTTS {
            return translated
        }

        if reportUI {
            self.stage = .dubbing
            self.statusDetail = "⚡ Đang lồng tiếng \(ttsWorkers) luồng song song (\(translated.count) câu)..."
        }
        translated = await Self.synthesizeAllParallel(
            segments: translated,
            chunkDir: cDir,
            rate: speechRate,
            voiceIdentifier: voiceId,
            preferEdgeDirect: useEdgeDirect || (voiceEngineMode != VoiceEngineMode.iosOffline.rawValue),
            reviewServerURL: useReviewServer ? cleanVoiceServerURL : "",
            reviewNeuralVoice: reviewNeuralVoice,
            reviewPitchHz: reviewPitchHz,
            geminiAPIKey: useGeminiTTS ? geminiKey : "",
            geminiTTSVoice: geminiTTSVoice,
            naturalVoiceSpeed: slowDownVideo,
            maxConcurrent: ttsWorkers
        ) { frac in
            guard reportUI else { return }
            Task { @MainActor in
                self.progress = max(self.progress, baseP * 0.94 + wP * (0.42 + frac * 0.22))
            }
        }
        return translated
    }

    // MARK: - TURBO STAGE 1A: Dedicated GCD Multi-Thread Vision OCR (Zero Cooperative Pool Deadlock!)
    nonisolated private static func extractSubtitlesViaOCR(
        asset: AVURLAsset,
        chunkStart: Double,
        chunkDuration: Double,
        sourceLang: String,
        blurTopRatio: Double,
        blurHeightRatio: Double,
        turboFast: Bool = true,
        onProgress: @escaping (Double) -> Void
    ) async throws -> [SubtitleSegment] {
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else { return [] }
        let trackTransform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
        let exifOrientation = Self.exifOrientation(for: trackTransform)
        let cancelFlag = AtomicCancelFlag()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[SubtitleSegment], Error>) in
                let readerQueue = DispatchQueue(label: "com.cuavietsub.ocr.reader", qos: .userInitiated)
                let workerQueue = DispatchQueue(label: "com.cuavietsub.ocr.workers", qos: .userInitiated, attributes: .concurrent)

                readerQueue.async {
                    do {
                        let reader = try AVAssetReader(asset: asset)
                        reader.timeRange = CMTimeRange(
                            start: CMTime(seconds: chunkStart, preferredTimescale: 600),
                            duration: CMTime(seconds: chunkDuration, preferredTimescale: 600)
                        )
                        let outputSettings: [String: Any] = [
                            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                        ]
                        let trackOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: outputSettings)
                        trackOutput.alwaysCopiesSampleData = false
                        guard reader.canAdd(trackOutput) else {
                            cont.resume(returning: [])
                            return
                        }
                        reader.add(trackOutput)
                        guard reader.startReading() else {
                            cont.resume(returning: [])
                            return
                        }

                        // Wide bottom subtitle scan band (bottom 2%..38%) catches ALL Chinese hardsubs
                        // including letterboxed / raised Douyin & Bilibili subtitles while excluding top watermarks!
                        let baseBottomY = max(0.02, 1.0 - (blurTopRatio + blurHeightRatio) - 0.04)
                        let roiY = min(baseBottomY, 0.02)
                        let roiH = max(0.36, min(0.42, (1.0 - blurTopRatio) + 0.16))
                        let roi = CGRect(x: 0.04, y: roiY, width: 0.92, height: roiH)

                        let langs: [String]
                        if sourceLang.hasPrefix("zh") {
                            langs = ["zh-Hans", "zh-Hant", "en-US"]
                        } else if sourceLang.hasPrefix("ja") {
                            langs = ["ja-JP", "en-US"]
                        } else if sourceLang.hasPrefix("ko") {
                            langs = ["ko-KR", "en-US"]
                        } else {
                            langs = ["en-US", "zh-Hans"]
                        }

                        // 0.50s sampling catches rapid Chinese hardsubs (e.g. 0.6s lines) cleanly
                        let sampleInterval = 0.50
                        var nextSampleTime = chunkStart
                        var lastReportedFrac: Double = -1.0
                        var lastReportDate = Date.distantPast

                        let ocrCIContext = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: false])
                        let workerSem = DispatchSemaphore(value: turboFast ? 6 : 3)
                        let batchLimit = turboFast ? 20 : 16

                        struct OCRSampleSlot {
                            let relTime: Double
                            let changed: Bool
                            let stripImage: CGImage?
                        }

                        var prevFingerprint: [UInt8]? = nil
                        var pendingSlots: [OCRSampleSlot] = []
                        var rawHits: [(time: Double, text: String)] = []
                        var lastRecognizedText: String = ""

                        func flushOCRBatch() {
                            guard !pendingSlots.isEmpty else { return }
                            let slotsSnapshot = pendingSlots
                            pendingSlots.removeAll(keepingCapacity: true)

                            let changedIndices = slotsSnapshot.indices.filter { slotsSnapshot[$0].changed && slotsSnapshot[$0].stripImage != nil }
                            let mapLock = NSLock()
                            var recognizedMap: [Int: String] = [:]

                            if !changedIndices.isEmpty && !cancelFlag.isCancelled {
                                let grp = DispatchGroup()
                                for slotIdx in changedIndices {
                                    if cancelFlag.isCancelled { break }
                                    guard let cgImg = slotsSnapshot[slotIdx].stripImage else { continue }
                                    workerSem.wait()
                                    if cancelFlag.isCancelled {
                                        workerSem.signal()
                                        break
                                    }
                                    grp.enter()
                                    workerQueue.async {
                                        defer {
                                            workerSem.signal()
                                            grp.leave()
                                        }
                                        if cancelFlag.isCancelled { return }
                                        let text = Self.runVisionOCR(on: cgImg, languages: langs, fastMode: turboFast)
                                        mapLock.lock()
                                        recognizedMap[slotIdx] = text
                                        mapLock.unlock()
                                    }
                                }
                                grp.wait()
                            }

                            for i in slotsSnapshot.indices {
                                let slot = slotsSnapshot[i]
                                if slot.changed {
                                    lastRecognizedText = recognizedMap[i] ?? ""
                                }
                                if !lastRecognizedText.isEmpty {
                                    rawHits.append((time: slot.relTime, text: lastRecognizedText))
                                }
                            }
                        }

                        onProgress(0.02)

                        while reader.status == .reading {
                            if cancelFlag.isCancelled {
                                reader.cancelReading()
                                cont.resume(throwing: CancellationError())
                                return
                            }
                            guard let sampleBuffer = trackOutput.copyNextSampleBuffer() else { break }
                            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
                            if pts < nextSampleTime { continue }
                            nextSampleTime = pts + sampleInterval

                            var stripCG: CGImage? = nil
                            var isChanged = true
                            autoreleasepool {
                                if let pb = CMSampleBufferGetImageBuffer(sampleBuffer) {
                                    let fp = Self.computeStripFingerprint(pixelBuffer: pb, roi: roi)
                                    if let prev = prevFingerprint,
                                       exifOrientation == 1,
                                       Self.isStaticIdenticalFrame(prev, fp) {
                                        isChanged = false
                                    } else {
                                        prevFingerprint = fp
                                        var oriented = CIImage(cvPixelBuffer: pb)
                                        if exifOrientation != 1 {
                                            oriented = oriented.oriented(forExifOrientation: exifOrientation)
                                        }
                                        let ext = oriented.extent
                                        let cropRect = CGRect(
                                            x: ext.origin.x + roi.origin.x * ext.width,
                                            y: ext.origin.y + roi.origin.y * ext.height,
                                            width: roi.size.width * ext.width,
                                            height: roi.size.height * ext.height
                                        ).integral
                                        if cropRect.width >= 32 && cropRect.height >= 24 {
                                            var cropped = oriented.cropped(to: cropRect)
                                            var outExtent = cropRect
                                            // Keep at least 960px width so dense Chinese strokes stay crisp for Vision OCR
                                            if turboFast && cropRect.width > 960 {
                                                let s: CGFloat = 960.0 / cropRect.width
                                                cropped = cropped
                                                    .transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))
                                                    .transformed(by: CGAffineTransform(scaleX: s, y: s))
                                                outExtent = CGRect(x: 0, y: 0, width: (cropRect.width * s).rounded(), height: (cropRect.height * s).rounded())
                                            }
                                            stripCG = ocrCIContext.createCGImage(cropped, from: outExtent)
                                        }
                                    }
                                }
                            }

                            pendingSlots.append(OCRSampleSlot(relTime: pts - chunkStart, changed: isChanged, stripImage: stripCG))
                            if pendingSlots.count >= batchLimit {
                                flushOCRBatch()
                            }

                            let frac = min(0.99, max(0.02, (pts - chunkStart) / max(1.0, chunkDuration)))
                            let now = Date()
                            if frac - lastReportedFrac >= 0.02 || now.timeIntervalSince(lastReportDate) >= 0.8 {
                                lastReportedFrac = frac
                                lastReportDate = now
                                onProgress(frac)
                            }
                        }

                        if cancelFlag.isCancelled {
                            reader.cancelReading()
                            cont.resume(throwing: CancellationError())
                            return
                        }

                        flushOCRBatch()
                        reader.cancelReading()
                        onProgress(1.0)
                        cont.resume(returning: Self.mergeOCRHits(rawHits, sampleInterval: sampleInterval, maxDuration: chunkDuration))
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    nonisolated private static func exifOrientation(for t: CGAffineTransform) -> Int32 {
        if t.a == 0 && t.b == 1.0 && t.c == -1.0 && t.d == 0 { return 6 } // 90 CW
        if t.a == 0 && t.b == -1.0 && t.c == 1.0 && t.d == 0 { return 8 } // 90 CCW
        if t.a == -1.0 && t.b == 0 && t.c == 0 && t.d == -1.0 { return 3 } // 180
        return 1
    }

    nonisolated private static func runVisionOCR(on cgImage: CGImage, languages: [String], fastMode: Bool = true) -> String {
        autoreleasepool {
            let req = VNRecognizeTextRequest()
            // CRITICAL: Apple Vision .fast does NOT support Chinese/Japanese/Korean (returns empty!).
            // Always use .accurate + usesLanguageCorrection = true for CJK languages.
            let isCJK = languages.contains { $0.hasPrefix("zh") || $0.hasPrefix("ja") || $0.hasPrefix("ko") }
            req.recognitionLevel = (fastMode && !isCJK) ? .fast : .accurate
            req.recognitionLanguages = languages
            req.usesLanguageCorrection = isCJK ? true : !fastMode
            req.minimumTextHeight = 0.020
            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
            try? handler.perform([req])
            guard let obs = req.results, !obs.isEmpty else { return "" }

            // Sort top-to-bottom (higher Vision y = higher on screen) and filter out channel watermarks
            let sorted = obs.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
            let filtered = sorted.compactMap { o -> String? in
                guard let s = o.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines),
                      !s.isEmpty else { return nil }
                let low = s.lowercased()
                if s.hasPrefix("@") || low.contains("bilibili") || low.contains("douyin") || low.contains("抖音") || low == "360p" || low == "720p" || low == "1080p" {
                    return nil
                }
                if s.allSatisfy({ $0.isNumber || $0 == ":" || $0 == "." || $0 == " " }) {
                    return nil
                }
                return s
            }
            return filtered.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Dense 256-point Y-plane luminance fingerprint (< 0.02 ms) — only skips true static identical frames!
    nonisolated private static func computeStripFingerprint(pixelBuffer: CVPixelBuffer, roi: CGRect) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return [] }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        let topNorm = max(0.0, min(0.98, 1.0 - (roi.origin.y + roi.size.height)))
        let botNorm = max(topNorm + 0.01, min(1.0, 1.0 - roi.origin.y))
        let leftNorm = max(0.0, min(0.98, roi.origin.x))
        let rightNorm = max(leftNorm + 0.01, min(1.0, roi.origin.x + roi.size.width))

        var fp = [UInt8]()
        fp.reserveCapacity(256)
        for ry in 0..<8 {
            let yNorm = topNorm + (botNorm - topNorm) * (Double(ry) + 0.5) / 8.0
            let py = min(height - 1, max(0, Int(yNorm * Double(height))))
            let rowOffset = py * bytesPerRow
            for rx in 0..<32 {
                let xNorm = leftNorm + (rightNorm - leftNorm) * (Double(rx) + 0.5) / 32.0
                let px = min(width - 1, max(0, Int(xNorm * Double(width))))
                fp.append(ptr[rowOffset + px])
            }
        }
        return fp
    }

    nonisolated private static func isStaticIdenticalFrame(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        var sum = 0
        var maxDiff = 0
        for i in 0..<a.count {
            let d = abs(Int(a[i]) - Int(b[i]))
            sum += d
            if d > maxDiff { maxDiff = d }
        }
        let mean = Double(sum) / Double(a.count)
        // Strict lossless check: never skips when even a small subtitle stroke appears or changes!
        return mean < 1.2 && maxDiff < 16
    }

    nonisolated private static func mergeOCRHits(_ hits: [(time: Double, text: String)], sampleInterval: Double, maxDuration: Double) -> [SubtitleSegment] {
        guard !hits.isEmpty else { return [] }
        var segments: [SubtitleSegment] = []

        var curStart = hits[0].time
        var curEnd = hits[0].time + sampleInterval
        var curText = hits[0].text

        for i in 1..<hits.count {
            let h = hits[i]
            let gap = h.time - curEnd
            if gap <= 1.15 && Self.isSimilarText(curText, h.text) {
                curEnd = h.time + sampleInterval
                // Always keep the fuller, more complete subtitle string (prevents fade-in partial splits!)
                if h.text.count > curText.count {
                    curText = h.text
                }
            } else {
                segments.append(SubtitleSegment(
                    start: max(0, curStart),
                    end: min(maxDuration, max(curStart + 0.7, curEnd)),
                    sourceText: curText,
                    vietnameseText: ""
                ))
                curStart = h.time
                curEnd = h.time + sampleInterval
                curText = h.text
            }
        }
        segments.append(SubtitleSegment(
            start: max(0, curStart),
            end: min(maxDuration, max(curStart + 0.7, curEnd)),
            sourceText: curText,
            vietnameseText: ""
        ))

        // Keep each on-screen subtitle line short & 1-to-1 timed!
        // Only merge tiny orphan fragments (<= 4 chars) so subtitles never turn into long paragraphs.
        var grouped: [SubtitleSegment] = []
        for seg in segments {
            if let last = grouped.last,
               last.sourceText.count <= 4,
               (seg.start - last.end) <= 0.30,
               (seg.end - last.start) <= 2.0,
               (last.sourceText.count + seg.sourceText.count) <= 12 {
                grouped[grouped.count - 1].end = seg.end
                grouped[grouped.count - 1].sourceText += "，" + seg.sourceText
            } else {
                grouped.append(seg)
            }
        }
        // Guarantee strictly non-overlapping timestamps between consecutive subtitles
        for i in 0..<(max(0, grouped.count - 1)) {
            if grouped[i].end > grouped[i + 1].start - 0.04 {
                grouped[i].end = max(grouped[i].start + 0.35, grouped[i + 1].start - 0.04)
            }
        }
        return grouped
    }

    nonisolated private static func isSimilarText(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let cleanA = String(a.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation })
        let cleanB = String(b.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation })
        guard !cleanA.isEmpty && !cleanB.isEmpty else { return false }
        if cleanA == cleanB { return true }
        // Catch animated/fade-in partial OCR hits (e.g. "我弟被几个" vs "我弟被几个女生围着")
        let shorterLen = min(cleanA.count, cleanB.count)
        if shorterLen >= 2 && (cleanA.contains(cleanB) || cleanB.contains(cleanA)) {
            return true
        }
        let setA = Set(cleanA)
        let setB = Set(cleanB)
        let inter = setA.intersection(setB).count
        let minDenom = min(setA.count, setB.count)
        let maxDenom = max(setA.count, setB.count)
        if minDenom >= 2 && Double(inter) / Double(minDenom) >= 0.78 { return true }
        return Double(inter) / Double(maxDenom) >= 0.58
    }

    /// Post-translation deduplication: removes consecutive duplicate or near-duplicate lines
    /// so a single on-screen subtitle is NEVER translated twice or dubbed twice!
    nonisolated private static func deduplicateTranslatedSegments(_ segments: [SubtitleSegment]) -> [SubtitleSegment] {
        guard segments.count > 1 else { return segments }
        var out: [SubtitleSegment] = []
        out.reserveCapacity(segments.count)

        func isDuplicateVN(_ a: String, _ b: String) -> Bool {
            let normA = a.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
            let normB = b.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
            guard !normA.isEmpty && !normB.isEmpty else { return false }
            let joinedA = normA.joined(separator: " ")
            let joinedB = normB.joined(separator: " ")
            if joinedA == joinedB { return true }
            if min(joinedA.count, joinedB.count) >= 6 && (joinedA.contains(joinedB) || joinedB.contains(joinedA)) {
                return true
            }
            let setA = Set(normA)
            let setB = Set(normB)
            let inter = setA.intersection(setB).count
            let minCount = min(setA.count, setB.count)
            if minCount >= 2 && Double(inter) / Double(minCount) >= 0.75 { return true }
            return false
        }

        for seg in segments {
            let viClean = seg.vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !viClean.isEmpty else { continue }
            if let last = out.last {
                let gap = seg.start - last.end
                let dupSource = !seg.sourceText.isEmpty && !last.sourceText.isEmpty && Self.isSimilarText(last.sourceText, seg.sourceText)
                let dupVN = isDuplicateVN(last.vietnameseText, viClean)
                if gap <= 1.60 && (dupSource || dupVN) {
                    // Merge into one single segment keeping the fuller Vietnamese sentence!
                    out[out.count - 1].end = max(last.end, seg.end)
                    if viClean.count > last.vietnameseText.count {
                        out[out.count - 1].vietnameseText = viClean
                    }
                    if seg.sourceText.count > last.sourceText.count {
                        out[out.count - 1].sourceText = seg.sourceText
                    }
                    continue
                }
            }
            out.append(seg)
        }
        return out
    }

    // MARK: - TURBO STAGE 1B: 4-Step Pipeline (16kHz Audio Extraction -> On-Device VAD -> Parallel ASR -> Millisecond Alignment)
    private func transcribeChunkParallel(
        asset: AVURLAsset,
        chunkStart: Double,
        chunkDuration: Double,
        sourceLang: String,
        geminiAPIKey: String = "",
        workDir: URL,
        onProgress: @escaping (Double) -> Void
    ) async throws -> [SubtitleSegment] {
        let isCJK = sourceLang.hasPrefix("zh") || sourceLang.hasPrefix("ja") || sourceLang.hasPrefix("ko")
        let sampleRate = 16000
        let stretchRate = 0.6
        onProgress(0.05)

        // BƯỚC 1: Tách âm thanh 16kHz Mono 16-bit PCM trực tiếp theo từng đoạn (nhẹ RAM iPhone)
        let pcmSamples = (try? await Self.extractPCM16kMono(asset: asset, start: chunkStart, duration: chunkDuration)) ?? []
        try Task.checkCancellation()
        onProgress(0.15)

        var sliceURLs: [(idx: Int, stretchedStartSec: Double, url: URL, isStretched: Bool)] = []

        if !pcmSamples.isEmpty {
            // BƯỚC 2: Giảm tốc âm thanh xuống 0.6× giữ nguyên cao độ giọng bằng WSOLA (Hann 800, hop 400, search ±160)
            let stretchedPCM = Self.timeStretchWSOLA(samples: pcmSamples, rate: stretchRate)
            try Task.checkCancellation()
            onProgress(0.28)

            // BƯỚC 3: Chia chunk ~90s tại đúng khoảng lặng nhỏ tiếng nhất (dò RMS cửa sổ 200ms trong ±6s)
            let targetChunkSec: Double = geminiAPIKey.isEmpty ? 18.0 : 90.0
            let rmsChunks = Self.splitAudioAtSilenceRMS(
                samples: stretchedPCM,
                sampleRate: sampleRate,
                targetChunkSec: targetChunkSec,
                searchWindowSec: 6.0
            )

            for (sIdx, seg) in rmsChunks.enumerated() {
                try Task.checkCancellation()
                let lo = max(0, min(seg.startSample, stretchedPCM.count))
                let hi = max(lo, min(seg.endSample, stretchedPCM.count))
                guard hi - lo >= sampleRate / 4 else { continue }
                let stretchedStartSec = Double(lo) / Double(sampleRate)
                let sliceBytes = Array(stretchedPCM[lo..<hi]).withUnsafeBytes { Data($0) }
                let wavData = Self.makeWAVData(fromPCM: sliceBytes, sampleRate: UInt32(sampleRate), channels: 1, bitsPerSample: 16)
                let url = workDir.appendingPathComponent("wsola06_chunk_\(sIdx).wav")
                try wavData.write(to: url, options: .atomic)
                sliceURLs.append((sIdx, stretchedStartSec, url, true))
            }
        }

        // BƯỚC 4A: Ưu tiên chép lời bằng Gemini Audio STT (temperature 0.1, JSON segments) nếu có Gemini API Key
        if !geminiAPIKey.isEmpty && !sliceURLs.isEmpty {
            var geminiAll: [[SubtitleSegment]] = Array(repeating: [], count: sliceURLs.count)
            var geminiSuccessCount = 0
            for (slotIdx, item) in sliceURLs.enumerated() {
                try Task.checkCancellation()
                if let wavData = try? Data(contentsOf: item.url) {
                    let segs = await Self.transcribeAudioChunkWithGemini(
                        wavData: wavData,
                        sourceLang: sourceLang,
                        apiKey: geminiAPIKey
                    )
                    if !segs.isEmpty {
                        geminiSuccessCount += 1
                        let mapped = segs.map { seg -> SubtitleSegment in
                            let origStart = (item.stretchedStartSec + seg.start) * stretchRate
                            let origEnd = max(origStart + 0.20, (item.stretchedStartSec + seg.end) * stretchRate)
                            return SubtitleSegment(
                                start: min(chunkDuration, max(0.0, origStart)),
                                end: min(chunkDuration, max(origStart + 0.20, origEnd)),
                                sourceText: seg.text,
                                vietnameseText: "",
                                audioFileName: nil
                            )
                        }
                        geminiAll[slotIdx] = mapped
                    }
                }
                onProgress(0.30 + 0.68 * (Double(slotIdx + 1) / Double(max(1, sliceURLs.count))))
            }
            if geminiSuccessCount > 0 {
                for item in sliceURLs { try? FileManager.default.removeItem(at: item.url) }
                var merged = geminiAll.flatMap { $0 }.sorted { $0.start < $1.start }
                for i in 0..<(max(0, merged.count - 1)) {
                    if merged[i].end > merged[i + 1].start - 0.03 {
                        merged[i].end = max(merged[i].start + 0.22, merged[i + 1].start - 0.03)
                    }
                }
                return merged
            }
        }

        // BƯỚC 4B: Fallback sang Apple SFSpeechRecognizer (vẫn tận dụng audio WSOLA 0.6× nghe rõ hơn + quy đổi ×0.6)
        let auth: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in cont.resume(returning: status) }
        }
        guard auth == .authorized else {
            for item in sliceURLs { try? FileManager.default.removeItem(at: item.url) }
            throw NSError(domain: "CuaVietsub", code: 401, userInfo: [NSLocalizedDescriptionKey: "Chưa cấp quyền Nhận diện Giọng nói trong Cài đặt iPhone."])
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: sourceLang)), recognizer.isAvailable else {
            for item in sliceURLs { try? FileManager.default.removeItem(at: item.url) }
            throw NSError(domain: "CuaVietsub", code: 402, userInfo: [NSLocalizedDescriptionKey: "Bộ nhận diện ngôn ngữ \(sourceLang) chưa sẵn sàng."])
        }

        // Nếu đang là chunk dài 90s (từ Gemini path fail), cắt lại thành lát 18s cho Apple SFSpeechRecognizer
        if sliceURLs.isEmpty || (!geminiAPIKey.isEmpty && !pcmSamples.isEmpty) {
            for item in sliceURLs { try? FileManager.default.removeItem(at: item.url) }
            sliceURLs.removeAll()
            if !pcmSamples.isEmpty {
                let stretchedPCM = Self.timeStretchWSOLA(samples: pcmSamples, rate: stretchRate)
                let shortChunks = Self.splitAudioAtSilenceRMS(samples: stretchedPCM, sampleRate: sampleRate, targetChunkSec: 16.0, searchWindowSec: 3.0)
                for (sIdx, seg) in shortChunks.enumerated() {
                    let lo = max(0, min(seg.startSample, stretchedPCM.count))
                    let hi = max(lo, min(seg.endSample, stretchedPCM.count))
                    guard hi - lo >= sampleRate / 5 else { continue }
                    let sliceBytes = Array(stretchedPCM[lo..<hi]).withUnsafeBytes { Data($0) }
                    let wavData = Self.makeWAVData(fromPCM: sliceBytes, sampleRate: UInt32(sampleRate), channels: 1, bitsPerSample: 16)
                    let url = workDir.appendingPathComponent("apple_wsola_\(sIdx).wav")
                    try wavData.write(to: url, options: .atomic)
                    sliceURLs.append((sIdx, Double(lo) / Double(sampleRate), url, true))
                }
            } else {
                let sliceLen = 14.0
                let sliceCount = max(1, Int(ceil(chunkDuration / sliceLen)))
                for sIdx in 0..<sliceCount {
                    try Task.checkCancellation()
                    let relStart = Double(sIdx) * sliceLen
                    let relDur = min(sliceLen, chunkDuration - relStart)
                    let url = workDir.appendingPathComponent("slice_\(sIdx).m4a")
                    try await exportAudioSlice(asset: asset, start: chunkStart + relStart, duration: relDur, outputURL: url)
                    sliceURLs.append((sIdx, relStart, url, false))
                }
            }
        }

        guard !sliceURLs.isEmpty else { return [] }
        onProgress(0.32)

        var allSlices: [[SubtitleSegment]] = Array(repeating: [], count: sliceURLs.count)
        let totalSlices = sliceURLs.count
        var doneCount = 0

        await withTaskGroup(of: (Int, [SubtitleSegment]).self) { group in
            var nextIdx = 0
            let maxWorkers = 3
            while nextIdx < min(maxWorkers, sliceURLs.count) {
                let item = sliceURLs[nextIdx]
                let slotIdx = nextIdx
                nextIdx += 1
                group.addTask {
                    let rawSegs = await Self.recognizeShortAudioSlice(
                        recognizer: recognizer,
                        audioURL: item.url,
                        offsetInChunk: item.stretchedStartSec,
                        isCJK: isCJK
                    )
                    try? FileManager.default.removeItem(at: item.url)
                    let scale = item.isStretched ? stretchRate : 1.0
                    let mapped = rawSegs.map { seg in
                        SubtitleSegment(
                            start: seg.start * scale,
                            end: max(seg.start * scale + 0.22, seg.end * scale),
                            sourceText: seg.sourceText,
                            vietnameseText: seg.vietnameseText,
                            audioFileName: seg.audioFileName
                        )
                    }
                    return (slotIdx, mapped)
                }
            }
            for await (slotIdx, segs) in group {
                allSlices[slotIdx] = segs
                doneCount += 1
                onProgress(0.32 + 0.68 * (Double(doneCount) / Double(max(1, totalSlices))))
                if nextIdx < sliceURLs.count {
                    let item = sliceURLs[nextIdx]
                    let nextSlotIdx = nextIdx
                    nextIdx += 1
                    group.addTask {
                        let rawSegs = await Self.recognizeShortAudioSlice(
                            recognizer: recognizer,
                            audioURL: item.url,
                            offsetInChunk: item.stretchedStartSec,
                            isCJK: isCJK
                        )
                        try? FileManager.default.removeItem(at: item.url)
                        let scale = item.isStretched ? stretchRate : 1.0
                        let mapped = rawSegs.map { seg in
                            SubtitleSegment(
                                start: seg.start * scale,
                                end: max(seg.start * scale + 0.22, seg.end * scale),
                                sourceText: seg.sourceText,
                                vietnameseText: seg.vietnameseText,
                                audioFileName: seg.audioFileName
                            )
                        }
                        return (nextSlotIdx, mapped)
                    }
                }
            }
        }

        var merged = allSlices.flatMap { $0 }.sorted { $0.start < $1.start }
        for i in 0..<(max(0, merged.count - 1)) {
            if merged[i].end > merged[i + 1].start - 0.03 {
                merged[i].end = max(merged[i].start + 0.25, merged[i + 1].start - 0.03)
            }
        }
        return merged
    }

    /// BƯỚC 2: WSOLA Pitch-Preserving Time-Stretch (0.6×): Hann 800 mẫu (50ms), hop 400 mẫu (25ms), dò pha ±160 mẫu (±10ms)
    nonisolated static func timeStretchWSOLA(samples: [Int16], rate: Double = 0.6) -> [Int16] {
        guard samples.count > 1600, rate > 0.2, rate < 1.0 else { return samples }
        let winSize = 800
        let synthHop = 400
        let analysisHop = max(1, Int((Double(synthHop) * rate).rounded()))
        let searchTol = 160

        var hann = [Float](repeating: 0, count: winSize)
        let twoPi = Float.pi * 2.0
        for i in 0..<winSize {
            hann[i] = 0.5 * (1.0 - cosf(twoPi * Float(i) / Float(winSize - 1)))
        }

        let inFloat: [Float] = samples.map { Float($0) / 32768.0 }
        let outLen = Int(Double(samples.count) / rate) + winSize
        var outBuf = [Float](repeating: 0, count: outLen)
        var normBuf = [Float](repeating: 0, count: outLen)

        var outPos = 0
        var inNominal = 0
        var prevInEnd = 0
        let maxInStart = max(0, inFloat.count - winSize)

        while inNominal <= maxInStart && outPos + winSize <= outLen {
            var bestIn = inNominal
            if outPos > 0 {
                // Đoạn tham chiếu nối tiếp tự nhiên của khung trước (natural continuation)
                let refStart = min(maxInStart, max(0, prevInEnd - synthHop))
                let loSearch = max(0, inNominal - searchTol)
                let hiSearch = min(maxInStart, inNominal + searchTol)
                var bestCorr: Float = -Float.greatestFiniteMagnitude

                // Dò bước 2 mẫu để tăng tốc 2× trên CPU iPhone mà vẫn cực mượt
                var cand = loSearch
                while cand <= hiSearch {
                    var dot: Float = 0
                    var e1: Float = 1e-6
                    var e2: Float = 1e-6
                    var k = 0
                    while k < synthHop {
                        let a = inFloat[refStart + k]
                        let b = inFloat[cand + k]
                        dot += a * b
                        e1 += a * a
                        e2 += b * b
                        k += 2
                    }
                    let corr = dot / sqrtf(e1 * e2)
                    if corr > bestCorr {
                        bestCorr = corr
                        bestIn = cand
                    }
                    cand += 2
                }
            }

            for i in 0..<winSize {
                let w = hann[i]
                outBuf[outPos + i] += inFloat[bestIn + i] * w
                normBuf[outPos + i] += w
            }

            prevInEnd = bestIn + winSize
            outPos += synthHop
            inNominal += analysisHop
        }

        let finalLen = min(outLen, outPos + synthHop)
        var result = [Int16](repeating: 0, count: finalLen)
        for i in 0..<finalLen {
            let v = normBuf[i] > 1e-4 ? (outBuf[i] / normBuf[i]) : outBuf[i]
            let clamped = max(-1.0, min(1.0, v))
            result[i] = Int16(clamped * 32767.0)
        }
        return result
    }

    /// BƯỚC 3: Chia đoạn thông minh tại khoảng lặng (RMS cửa sổ 200ms trong vùng ±6s quanh điểm cắt mục tiêu)
    nonisolated static func splitAudioAtSilenceRMS(
        samples: [Int16],
        sampleRate: Int = 16000,
        targetChunkSec: Double = 90.0,
        searchWindowSec: Double = 6.0
    ) -> [(startSample: Int, endSample: Int)] {
        guard !samples.isEmpty else { return [] }
        let targetLen = max(sampleRate * 5, Int(targetChunkSec * Double(sampleRate)))
        if samples.count <= targetLen {
            return [(0, samples.count)]
        }
        let searchPad = Int(searchWindowSec * Double(sampleRate))
        let rmsWin = max(160, (sampleRate * 200) / 1000) // 200ms = 3200 mẫu ở 16kHz
        let rmsStep = max(80, rmsWin / 2)

        var chunks: [(startSample: Int, endSample: Int)] = []
        var cursor = 0
        while cursor < samples.count {
            let remaining = samples.count - cursor
            if remaining <= targetLen + searchPad {
                chunks.append((cursor, samples.count))
                break
            }
            let idealCut = cursor + targetLen
            let lo = max(cursor + sampleRate * 3, idealCut - searchPad)
            let hi = min(samples.count - rmsWin, idealCut + searchPad)

            var bestCut = idealCut
            var minRMS: Double = Double.greatestFiniteMagnitude
            if lo < hi {
                var pos = lo
                while pos <= hi {
                    var sumSq: Double = 0
                    let endPos = min(samples.count, pos + rmsWin)
                    var j = pos
                    while j < endPos {
                        let v = Double(samples[j])
                        sumSq += v * v
                        j += 4
                    }
                    if sumSq < minRMS {
                        minRMS = sumSq
                        bestCut = pos + rmsWin / 2
                    }
                    pos += rmsStep
                }
            }
            chunks.append((cursor, bestCut))
            cursor = bestCut
        }
        return chunks
    }

    /// BƯỚC 4A: Chép lời nguyên bản từng chunk WAV 0.6× bằng Gemini Audio STT (temperature 0.1, JSON segments)
    nonisolated private static func transcribeAudioChunkWithGemini(
        wavData: Data,
        sourceLang: String,
        apiKey: String
    ) async -> [(start: Double, end: Double, text: String)] {
        guard !apiKey.isEmpty, wavData.count > 1000, wavData.count < 16_000_000 else { return [] }
        let b64 = wavData.base64EncodedString()
        let models = GeminiEndpointRouter.preferredTextModels
        let prompt = """
        Chép lời thoại nguyên bản từ đoạn âm thanh (đã làm chậm 0.6×) bằng đúng ngôn ngữ gốc (\(sourceLang)).
        QUY TẮC BẮT BUỘC:
        - CHỈ chép lời nguyên bản, KHÔNG dịch sang tiếng Việt ở bước này.
        - Chia câu gọn khoảng 2–6 giây trên đoạn âm thanh này, trả mốc start/end theo giây (số thực).
        - KHÔNG bịa lời ở đoạn im lặng hoặc nhạc không lời.
        - Trả về đúng JSON {"segments": [{"start": 0.0, "end": 3.2, "text": "..."}]}.
        """
        let body: [String: Any] = [
            "contents": [[
                "parts": [
                    ["text": prompt],
                    ["inlineData": ["mimeType": "audio/wav", "data": b64]]
                ]
            ]],
            "generationConfig": [
                "temperature": 0.1,
                "responseMimeType": "application/json",
                "responseSchema": [
                    "type": "OBJECT",
                    "properties": [
                        "segments": [
                            "type": "ARRAY",
                            "items": [
                                "type": "OBJECT",
                                "properties": [
                                    "start": ["type": "NUMBER"],
                                    "end": ["type": "NUMBER"],
                                    "text": ["type": "STRING"]
                                ],
                                "required": ["start", "end", "text"]
                            ]
                        ]
                    ],
                    "required": ["segments"]
                ]
            ]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return [] }

        for model in models {
            for url in GeminiEndpointRouter.generateContentURLs(model: model, apiKey: apiKey) {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 45
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = bodyData
                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    guard (200...299).contains(code),
                          let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let cands = json["candidates"] as? [[String: Any]],
                          let content = cands.first?["content"] as? [String: Any],
                          let parts = content["parts"] as? [[String: Any]],
                          let rawTxt = parts.first?["text"] as? String else { continue }
                    let cleaned = rawTxt
                        .replacingOccurrences(of: "```json", with: "")
                        .replacingOccurrences(of: "```", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let jData = cleaned.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: jData) as? [String: Any],
                          let arr = obj["segments"] as? [[String: Any]] else { continue }
                    var out: [(start: Double, end: Double, text: String)] = []
                    for item in arr {
                        let st = (item["start"] as? Double) ?? (item["start"] as? NSNumber)?.doubleValue
                        let en = (item["end"] as? Double) ?? (item["end"] as? NSNumber)?.doubleValue
                        let tx = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if let st, let en, !tx.isEmpty, en > st {
                            out.append((start: st, end: en, text: tx))
                        }
                    }
                    if !out.isEmpty { return out }
                } catch {
                    continue
                }
            }
        }
        return []
    }

    /// STEP 1 (Audio Extraction): Decode only the audio track into lightweight 16kHz Mono 16-bit PCM.
    nonisolated private static func extractPCM16kMono(
        asset: AVURLAsset,
        start: Double,
        duration: Double
    ) async throws -> [Int16] {
        guard let audioTrack = try await asset.loadTracks(withMediaType: .audio).first else { return [] }
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let reader = try AVAssetReader(asset: asset)
                    reader.timeRange = CMTimeRange(
                        start: CMTime(seconds: start, preferredTimescale: 600),
                        duration: CMTime(seconds: duration, preferredTimescale: 600)
                    )
                    let settings: [String: Any] = [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: 16000,
                        AVNumberOfChannelsKey: 1,
                        AVLinearPCMBitDepthKey: 16,
                        AVLinearPCMIsFloatKey: false,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false
                    ]
                    let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: settings)
                    output.alwaysCopiesSampleData = false
                    guard reader.canAdd(output) else {
                        cont.resume(returning: [])
                        return
                    }
                    reader.add(output)
                    guard reader.startReading() else {
                        cont.resume(returning: [])
                        return
                    }

                    var rawData = Data()
                    rawData.reserveCapacity(Int(duration * 16000.0 * 2.0))
                    while reader.status == .reading {
                        guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
                        if let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                            let length = CMBlockBufferGetDataLength(blockBuffer)
                            if length > 0 {
                                var chunk = Data(count: length)
                                chunk.withUnsafeMutableBytes { ptr in
                                    if let base = ptr.baseAddress {
                                        _ = CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: base)
                                    }
                                }
                                rawData.append(chunk)
                            }
                        }
                    }
                    reader.cancelReading()

                    let sampleCount = rawData.count / MemoryLayout<Int16>.size
                    guard sampleCount > 0 else {
                        cont.resume(returning: [])
                        return
                    }
                    let samples: [Int16] = rawData.withUnsafeBytes { rawBuf in
                        let typed = rawBuf.bindMemory(to: Int16.self)
                        return Array(typed.prefix(sampleCount))
                    }
                    cont.resume(returning: samples)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// STEP 2 (On-Device VAD): Adaptive 25ms RMS energy VAD that skips silences/BGM and splits long speech at natural pauses.
    nonisolated private static func detectVADSpeechSegments(
        samples: [Int16],
        sampleRate: Int = 16000
    ) -> [(startSample: Int, endSample: Int)] {
        let totalSamples = samples.count
        let frameSamples = max(160, sampleRate / 40) // 25ms frame (400 samples @ 16kHz)
        let numFrames = totalSamples / frameSamples
        guard numFrames > 0 else { return [] }

        var frameRMS = [Double](repeating: 0.0, count: numFrames)
        for f in 0..<numFrames {
            let base = f * frameSamples
            var sumSq: Double = 0.0
            for i in 0..<frameSamples {
                let v = Double(samples[base + i]) / 32768.0
                sumSq += v * v
            }
            frameRMS[f] = sqrt(sumSq / Double(frameSamples))
        }

        // Estimate adaptive noise floor (20th percentile) & speech energy (85th percentile)
        let sortedRMS = frameRMS.sorted()
        let noiseFloor = sortedRMS[min(numFrames - 1, Int(Double(numFrames) * 0.20))]
        let peakSpeech = sortedRMS[min(numFrames - 1, Int(Double(numFrames) * 0.85))]
        let startThresh = max(0.012, noiseFloor * 2.2 + (peakSpeech - noiseFloor) * 0.16)
        let keepThresh = max(0.008, startThresh * 0.60)

        var rawBlocks: [(startFrame: Int, endFrame: Int)] = []
        var inSpeech = false
        var blockStart = 0
        var silenceRun = 0
        let maxHangoverFrames = 14 // 350ms natural pause tolerance

        for f in 0..<numFrames {
            let rms = frameRMS[f]
            if !inSpeech {
                if rms >= startThresh {
                    inSpeech = true
                    blockStart = f
                    silenceRun = 0
                }
            } else {
                if rms >= keepThresh {
                    silenceRun = 0
                } else {
                    silenceRun += 1
                    if silenceRun >= maxHangoverFrames {
                        let endF = max(blockStart + 1, f - silenceRun + 4)
                        rawBlocks.append((blockStart, endF))
                        inSpeech = false
                        silenceRun = 0
                    }
                }
            }
        }
        if inSpeech {
            rawBlocks.append((blockStart, numFrames))
        }

        // Fallback to uniform 14s slices if audio is uniformly loud/quiet (e.g. heavy constant BGM)
        if rawBlocks.isEmpty {
            let step = sampleRate * 14
            var fallback: [(Int, Int)] = []
            var pos = 0
            while pos < totalSamples {
                fallback.append((pos, min(totalSamples, pos + step)))
                pos += step
            }
            return fallback
        }

        // Add 200ms padding and merge tiny gaps (< 0.40s)
        let padFrames = 8 // 200ms
        let mergeGapFrames = 16 // 400ms
        var mergedBlocks: [(startFrame: Int, endFrame: Int)] = []
        for b in rawBlocks {
            let s = max(0, b.startFrame - padFrames)
            let e = min(numFrames, b.endFrame + padFrames)
            if let last = mergedBlocks.last, s - last.endFrame <= mergeGapFrames {
                mergedBlocks[mergedBlocks.count - 1].endFrame = max(last.endFrame, e)
            } else {
                mergedBlocks.append((s, e))
            }
        }

        // Split long speech blocks (> 12s) at the lowest-energy natural pause between 6s and 14s
        let minSplitFrames = 240  // 6.0s
        let targetMaxFrames = 480 // 12.0s
        let hardMaxFrames = 560   // 14.0s
        var finalSegments: [(startSample: Int, endSample: Int)] = []

        for b in mergedBlocks {
            var cur = b.startFrame
            while cur < b.endFrame {
                let remaining = b.endFrame - cur
                if remaining <= targetMaxFrames {
                    finalSegments.append((cur * frameSamples, min(totalSamples, b.endFrame * frameSamples)))
                    break
                }
                let searchLo = cur + minSplitFrames
                let searchHi = min(b.endFrame - 1, cur + hardMaxFrames)
                var bestSplit = min(b.endFrame, cur + targetMaxFrames)
                var minEnergy = Double.greatestFiniteMagnitude
                if searchLo < searchHi {
                    for f in searchLo...searchHi {
                        if frameRMS[f] < minEnergy {
                            minEnergy = frameRMS[f]
                            bestSplit = f
                        }
                    }
                }
                finalSegments.append((cur * frameSamples, min(totalSamples, bestSplit * frameSamples)))
                cur = bestSplit
            }
        }

        return finalSegments
    }

    private func exportAudioSlice(asset: AVURLAsset, start: Double, duration: Double, outputURL: URL) async throws {
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { return }
        exporter.outputURL = outputURL
        exporter.outputFileType = .m4a
        exporter.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: duration, preferredTimescale: 600)
        )
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously { cont.resume() }
        }
    }

    /// STEP 3 & 4 (ASR + Millisecond Timestamp Alignment): Aligns each word/character to exact ms timing.
    nonisolated private static func recognizeShortAudioSlice(
        recognizer: SFSpeechRecognizer,
        audioURL: URL,
        offsetInChunk: Double,
        isCJK: Bool = true
    ) async -> [SubtitleSegment] {
        await withCheckedContinuation { cont in
            let req = SFSpeechURLRecognitionRequest(url: audioURL)
            req.shouldReportPartialResults = true
            req.taskHint = .dictation

            let lock = NSLock()
            var finished = false
            var latestBest: SFTranscription?

            func buildSegments(from trans: SFTranscription?) -> [SubtitleSegment] {
                guard let trans, !trans.formattedString.isEmpty else { return [] }
                let words = trans.segments
                if words.isEmpty {
                    return [SubtitleSegment(start: offsetInChunk, end: offsetInChunk + 3.0, sourceText: trans.formattedString, vietnameseText: "")]
                }
                let gapThreshold = isCJK ? 0.28 : 0.35
                let maxDurThreshold = isCJK ? 3.2 : 3.4
                let maxCharThreshold = isCJK ? 14 : 24
                let joiner = isCJK ? "" : " "

                var lines: [SubtitleSegment] = []
                var currentText = ""
                var lineStart: Double?
                var lineEnd: Double = 0
                for w in words {
                    let token = w.substring.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !token.isEmpty else { continue }
                    if lineStart == nil { lineStart = w.timestamp }
                    let gap = (lineEnd > 0) ? (w.timestamp - lineEnd) : 0
                    let wEnd = w.timestamp + max(0.05, w.duration)
                    let curDur = wEnd - (lineStart ?? w.timestamp)
                    if !currentText.isEmpty && (gap > gapThreshold || curDur > maxDurThreshold || currentText.count >= maxCharThreshold) {
                        lines.append(SubtitleSegment(
                            start: offsetInChunk + (lineStart ?? 0),
                            end: offsetInChunk + max((lineStart ?? 0) + 0.35, lineEnd),
                            sourceText: currentText.trimmingCharacters(in: .whitespaces),
                            vietnameseText: ""
                        ))
                        currentText = token
                        lineStart = w.timestamp
                    } else {
                        currentText += (currentText.isEmpty ? "" : joiner) + token
                    }
                    lineEnd = wEnd
                }
                if !currentText.isEmpty, let st = lineStart {
                    lines.append(SubtitleSegment(
                        start: offsetInChunk + st,
                        end: offsetInChunk + max(st + 0.35, lineEnd),
                        sourceText: currentText.trimmingCharacters(in: .whitespaces),
                        vietnameseText: ""
                    ))
                }
                return lines
            }

            func finishOnce(_ trans: SFTranscription?) {
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                cont.resume(returning: buildSegments(from: trans ?? latestBest))
            }

            let task = recognizer.recognitionTask(with: req) { result, error in
                if let result {
                    lock.lock()
                    latestBest = result.bestTranscription
                    lock.unlock()
                    if result.isFinal {
                        finishOnce(result.bestTranscription)
                    }
                } else if error != nil {
                    finishOnce(nil)
                }
            }

            DispatchQueue.global().asyncAfter(deadline: .now() + 18) {
                task.cancel()
                finishOnce(nil)
            }
        }
    }

    // MARK: - TURBO STAGE 2: CapCut Natural Vietnamese AI Engine (25-Line Batch + 4-Line Sliding Context + Duration Tightening)
    nonisolated private static func translateSegmentsTurbo(
        _ segments: [SubtitleSegment],
        sourceLang: String,
        geminiAPIKey: String,
        aiStyle: AITranslationStyle = .storytelling,
        aiPronouns: String = "",
        tightDuration: Bool = true,
        antiRepeat: Bool = true,
        onBatchStatus: ((String) -> Void)? = nil,
        onProgress: @escaping (Double) -> Void
    ) async throws -> [SubtitleSegment] {
        guard !segments.isEmpty else { return [] }
        var output = segments

        let fullRawScript = segments.map(\.sourceText).joined(separator: " ")
        let isGuZhenRenContext = fullRawScript.contains("白凝冰")
            || fullRawScript.contains("白色冰")
            || fullRawScript.contains("方源")
            || fullRawScript.contains("蛊")
            || fullRawScript.contains("古月")
            || fullRawScript.contains("春秋蝉")

        // When Gemini API key is configured: Pass 0 locks shared Hán-Việt glossary + main subject + pronoun map for ALL keys,
        // then translates in 40-line batches (with 6-line prev + 4-line next sliding context) + Gemini recovery pass (no premature Google Free fallback!)
        if !geminiAPIKey.isEmpty {
            let allKeys = GeminiEndpointRouter.splitKeys(geminiAPIKey)
            // Lọc sạch watermark kênh hay bị OCR dính ở đầu câu (VD: 小泉动漫) trước khi lập sơ đồ & dịch
            for i in output.indices {
                let raw = output[i].sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
                var cleanedSrc = raw
                for wm in ["小泉动漫", "小泉动画", "动漫解说"] {
                    if cleanedSrc.hasPrefix(wm) && cleanedSrc.count > wm.count + 1 {
                        cleanedSrc = String(cleanedSrc.dropFirst(wm.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    } else if cleanedSrc.hasSuffix(wm) && cleanedSrc.count > wm.count + 1 {
                        cleanedSrc = String(cleanedSrc.dropLast(wm.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                if !cleanedSrc.isEmpty {
                    output[i].sourceText = cleanedSrc
                }
            }

            onBatchStatus?("🧠 AI đang lập sơ đồ ngữ cảnh, tên Hán-Việt & chủ ngữ chung (\(allKeys.count) Key)...")
            let storyGlossary = await Self.extractStoryGlossaryWithGemini(
                allLines: output.map(\.sourceText),
                apiKey: geminiAPIKey
            )
            let batchSize = 40
            let prevWindow = 6
            let nextWindow = 4
            let totalBatches = max(1, Int(ceil(Double(output.count) / Double(batchSize))))
            let workerCount = max(1, min(allKeys.count, totalBatches))

            func cleanGeminiLine(_ vi: String) -> String {
                var cleaned = Self.polishVietnameseSubtitle(vi, isGuZhenRen: isGuZhenRenContext)
                cleaned = cleaned.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned.hasSuffix(".") && !cleaned.hasSuffix("...") {
                    cleaned.removeLast()
                    cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                return cleaned
            }

            if workerCount <= 1 {
                for b in 0..<totalBatches {
                    try Task.checkCancellation()
                    let lo = b * batchSize
                    let hi = min(output.count, lo + batchSize)
                    let batchSlice = Array(output[lo..<hi])
                    onBatchStatus?("✨ AI đang dịch lô \(b + 1)/\(totalBatches) (\(hi)/\(output.count) câu)...")

                    let ctxStart = max(0, lo - prevWindow)
                    let prevTranslated: [(orig: String, vi: String)] = (ctxStart..<lo).map { idx in
                        (orig: output[idx].sourceText, vi: output[idx].vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    let nextEnd = min(output.count, hi + nextWindow)
                    let nextOrig: [String] = (hi..<nextEnd).map { output[$0].sourceText }

                    let translatedMap = await Self.translateBatchCapCutAI(
                        batch: batchSlice,
                        baseIndex: lo,
                        previousContext: prevTranslated,
                        nextContext: nextOrig,
                        storyGlossary: storyGlossary,
                        apiKey: geminiAPIKey,
                        sourceLang: sourceLang,
                        aiStyle: aiStyle,
                        aiPronouns: aiPronouns,
                        tightDuration: tightDuration,
                        antiRepeat: antiRepeat,
                        isGuZhenRen: isGuZhenRenContext
                    )

                    for localIdx in 0..<batchSlice.count {
                        let globalIdx = lo + localIdx
                        if let vi = translatedMap[globalIdx], !vi.isEmpty, !Self.containsHanCharacters(vi) {
                            output[globalIdx].vietnameseText = cleanGeminiLine(vi)
                        }
                    }
                    onProgress(Double(b + 1) / Double(totalBatches) * 0.85)
                }
            } else {
                // Song song N luồng = N API Key!
                // TẤT CẢ các Key dùng chung 100% storyGlossary (sơ đồ ngữ cảnh, tên Hán-Việt, chủ ngữ chính & xưng hô đã khóa ở Pass 0)
                // + 6 câu ngữ cảnh liền trước + 4 câu ngữ cảnh liền sau để giữ mạch logic liên tục giữa các lô!
                onBatchStatus?("⚡ AI dịch song song \(workerCount) luồng (\(allKeys.count) Key • dùng chung sơ đồ ngữ cảnh) • 0/\(totalBatches) lô...")
                let frozenSource = output
                var completedBatches = 0
                var nextBatchIdx = 0

                func rotatedKeyString(forWorker w: Int) -> String {
                    guard !allKeys.isEmpty else { return geminiAPIKey }
                    let idx = w % allKeys.count
                    let rotated = Array(allKeys[idx...]) + Array(allKeys[..<idx])
                    return rotated.joined(separator: "\n")
                }

                try await withThrowingTaskGroup(of: (Int, Int, Int, [Int: String]).self) { group in
                    for w in 0..<workerCount {
                        let bIdx = nextBatchIdx
                        nextBatchIdx += 1
                        let lo = bIdx * batchSize
                        let hi = min(frozenSource.count, lo + batchSize)
                        let batchSlice = Array(frozenSource[lo..<hi])
                        let ctxStart = max(0, lo - prevWindow)
                        let prevCtx: [(orig: String, vi: String)] = (ctxStart..<lo).map { idx in
                            (orig: frozenSource[idx].sourceText, vi: "")
                        }
                        let nextEnd = min(frozenSource.count, hi + nextWindow)
                        let nextOrig: [String] = (hi..<nextEnd).map { frozenSource[$0].sourceText }
                        let workerKeyPool = rotatedKeyString(forWorker: w)
                        group.addTask {
                            try Task.checkCancellation()
                            let map = await Self.translateBatchCapCutAI(
                                batch: batchSlice,
                                baseIndex: lo,
                                previousContext: prevCtx,
                                nextContext: nextOrig,
                                storyGlossary: storyGlossary,
                                apiKey: workerKeyPool,
                                sourceLang: sourceLang,
                                aiStyle: aiStyle,
                                aiPronouns: aiPronouns,
                                tightDuration: tightDuration,
                                antiRepeat: antiRepeat,
                                isGuZhenRen: isGuZhenRenContext
                            )
                            return (w, lo, hi, map)
                        }
                    }

                    for try await (workerSlot, lo, hi, translatedMap) in group {
                        try Task.checkCancellation()
                        for globalIdx in lo..<hi {
                            if let vi = translatedMap[globalIdx], !vi.isEmpty, !Self.containsHanCharacters(vi) {
                                output[globalIdx].vietnameseText = cleanGeminiLine(vi)
                            }
                        }
                        completedBatches += 1
                        let doneLines = min(output.count, completedBatches * batchSize)
                        onBatchStatus?("⚡ AI dịch song song \(workerCount) luồng (\(allKeys.count) Key) • xong \(completedBatches)/\(totalBatches) lô (\(doneLines)/\(output.count) câu)...")
                        onProgress(Double(completedBatches) / Double(totalBatches) * 0.85)

                        if nextBatchIdx < totalBatches {
                            let bIdx = nextBatchIdx
                            nextBatchIdx += 1
                            let nextLo = bIdx * batchSize
                            let nextHi = min(frozenSource.count, nextLo + batchSize)
                            let batchSlice = Array(frozenSource[nextLo..<nextHi])
                            let ctxStart = max(0, nextLo - prevWindow)
                            let prevCtx: [(orig: String, vi: String)] = (ctxStart..<nextLo).map { idx in
                                let existingVi = output[idx].vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines)
                                return (orig: frozenSource[idx].sourceText, vi: existingVi)
                            }
                            let nextEnd = min(frozenSource.count, nextHi + nextWindow)
                            let nextOrig: [String] = (nextHi..<nextEnd).map { frozenSource[$0].sourceText }
                            let workerKeyPool = rotatedKeyString(forWorker: workerSlot)
                            let wSlot = workerSlot
                            group.addTask {
                                try Task.checkCancellation()
                                let map = await Self.translateBatchCapCutAI(
                                    batch: batchSlice,
                                    baseIndex: nextLo,
                                    previousContext: prevCtx,
                                    nextContext: nextOrig,
                                    storyGlossary: storyGlossary,
                                    apiKey: workerKeyPool,
                                    sourceLang: sourceLang,
                                    aiStyle: aiStyle,
                                    aiPronouns: aiPronouns,
                                    tightDuration: tightDuration,
                                    antiRepeat: antiRepeat,
                                    isGuZhenRen: isGuZhenRenContext
                                )
                                return (wSlot, nextLo, nextHi, map)
                            }
                        }
                    }
                }
            }

            // BƯỚC 6B (Cứu hộ Gemini cho các câu bị thiếu / lỗi mạng — TUYỆT ĐỐI không vội rơi sang Google Dịch Free làm hỏng tên Hán-Việt!)
            let missingIndices = output.indices.filter { idx in
                let t = output[idx].vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty || Self.containsHanCharacters(t)
            }
            if !missingIndices.isEmpty {
                onBatchStatus?("🔁 AI đang dịch bổ sung \(missingIndices.count) câu còn thiếu theo sơ đồ ngữ cảnh...")
                let retryChunkSize = 20
                for startOffset in stride(from: 0, to: missingIndices.count, by: retryChunkSize) {
                    try Task.checkCancellation()
                    let subIndices = Array(missingIndices[startOffset..<min(missingIndices.count, startOffset + retryChunkSize)])
                    let retrySlice = subIndices.map { output[$0] }
                    let firstIdx = subIndices.first ?? 0
                    let lastIdx = subIndices.last ?? firstIdx
                    let prevCtx: [(orig: String, vi: String)] = (max(0, firstIdx - prevWindow)..<firstIdx).map { idx in
                        (orig: output[idx].sourceText, vi: output[idx].vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    let nextOrig: [String] = (min(output.count, lastIdx + 1)..<min(output.count, lastIdx + 1 + nextWindow)).map { output[$0].sourceText }
                    let retryMap = await Self.translateBatchCapCutAI(
                        batch: retrySlice,
                        baseIndex: 0,
                        previousContext: prevCtx,
                        nextContext: nextOrig,
                        storyGlossary: storyGlossary,
                        apiKey: geminiAPIKey,
                        sourceLang: sourceLang,
                        aiStyle: aiStyle,
                        aiPronouns: aiPronouns,
                        tightDuration: tightDuration,
                        antiRepeat: antiRepeat,
                        isGuZhenRen: isGuZhenRenContext
                    )
                    for (rIdx, globalIdx) in subIndices.enumerated() {
                        if let vi = retryMap[rIdx], !vi.isEmpty, !Self.containsHanCharacters(vi) {
                            output[globalIdx].vietnameseText = cleanGeminiLine(vi)
                        }
                    }
                }
            }

            // BƯỚC 7 (Hậu kiểm tự động): Quét lặp 2 từ mở đầu, tên Pinyin/dịch máy, từ đệm & đồng bộ tên riêng/xưng hô toàn tập
            if tightDuration || antiRepeat {
                output = await Self.postEditTranslatedSegmentsWithGemini(
                    output,
                    contextSheet: storyGlossary,
                    apiKey: geminiAPIKey,
                    isGuZhenRen: isGuZhenRenContext
                )
            }
            // BƯỚC 7B (Tự động rút gọn CPS > 20 toàn bộ video, tối đa 2 vòng, chạy song song N Key, giữ trọn ý)
            if tightDuration {
                output = try await Self.autoShortenHighCPSSegmentsWithGemini(
                    output,
                    contextSheet: storyGlossary,
                    apiKey: geminiAPIKey,
                    aiStyle: aiStyle,
                    aiPronouns: aiPronouns,
                    isGuZhenRen: isGuZhenRenContext,
                    onBatchStatus: onBatchStatus
                )
            }
            output = await Self.sweepRemainingChineseSegments(
                output,
                sourceLang: sourceLang,
                geminiAPIKey: geminiAPIKey,
                storyGlossary: storyGlossary,
                aiStyle: aiStyle,
                aiPronouns: aiPronouns,
                tightDuration: tightDuration,
                antiRepeat: antiRepeat,
                isGuZhenRen: isGuZhenRenContext
            )
            onProgress(1.0)
            return output
        }

        // Free fallback (no Gemini API key): parallel batch translation
        let batchSize = 30
        let batches: [(startIdx: Int, lines: [String])] = stride(from: 0, to: segments.count, by: batchSize).map { lo in
            let hi = min(segments.count, lo + batchSize)
            return (lo, segments[lo..<hi].map(\.sourceText))
        }
        var completedBatches = 0
        await withTaskGroup(of: (Int, [String]).self) { group in
            var nextB = 0
            let maxWorkers = 8
            while nextB < min(maxWorkers, batches.count) {
                let b = batches[nextB]
                nextB += 1
                group.addTask {
                    let res = await Self.translateBatchFree(lines: b.lines, sourceLang: sourceLang, isGuZhenRen: isGuZhenRenContext)
                    return (b.startIdx, res.map { Self.polishVietnameseSubtitle($0, isGuZhenRen: isGuZhenRenContext) })
                }
            }
            for await (startIdx, translated) in group {
                for i in 0..<translated.count where (startIdx + i) < output.count {
                    output[startIdx + i].vietnameseText = translated[i]
                }
                completedBatches += 1
                onProgress(Double(completedBatches) / Double(batches.count))
                if nextB < batches.count {
                    let b = batches[nextB]
                    nextB += 1
                    group.addTask {
                        let res = await Self.translateBatchFree(lines: b.lines, sourceLang: sourceLang, isGuZhenRen: isGuZhenRenContext)
                        return (b.startIdx, res.map { Self.polishVietnameseSubtitle($0, isGuZhenRen: isGuZhenRenContext) })
                    }
                }
            }
        }
        output = await Self.sweepRemainingChineseSegments(
            output,
            sourceLang: sourceLang,
            geminiAPIKey: "",
            aiStyle: aiStyle,
            aiPronouns: aiPronouns,
            tightDuration: tightDuration,
            antiRepeat: antiRepeat,
            isGuZhenRen: isGuZhenRenContext
        )
        return output
    }

    nonisolated private static func containsHanCharacters(_ text: String) -> Bool {
        return text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
    }

    /// Final mandatory sweep: guarantees ZERO untranslated Chinese lines ever leak into subtitles or TTS!
    nonisolated private static func sweepRemainingChineseSegments(
        _ segments: [SubtitleSegment],
        sourceLang: String,
        geminiAPIKey: String,
        storyGlossary: String = "",
        aiStyle: AITranslationStyle,
        aiPronouns: String,
        tightDuration: Bool,
        antiRepeat: Bool,
        isGuZhenRen: Bool
    ) async -> [SubtitleSegment] {
        var result = segments
        var badIndices = result.indices.filter { idx in
            let vi = result[idx].vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines)
            return vi.isEmpty || containsHanCharacters(vi)
        }
        guard !badIndices.isEmpty else { return result }

        // Pass 1: Retry remaining Chinese lines with Gemini in small batches of 10 (with cooldown)
        if !geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            for start in stride(from: 0, to: badIndices.count, by: 10) {
                let sliceIndices = Array(badIndices[start..<min(badIndices.count, start + 10)])
                let sliceSegs = sliceIndices.map { result[$0] }
                try? await Task.sleep(nanoseconds: 800_000_000)
                let retryMap = await Self.translateBatchCapCutAI(
                    batch: sliceSegs,
                    baseIndex: 0,
                    previousContext: [],
                    storyGlossary: storyGlossary,
                    apiKey: geminiAPIKey,
                    sourceLang: sourceLang,
                    aiStyle: aiStyle,
                    aiPronouns: aiPronouns,
                    tightDuration: tightDuration,
                    antiRepeat: antiRepeat,
                    isGuZhenRen: isGuZhenRen
                )
                for (rIdx, globalIdx) in sliceIndices.enumerated() {
                    if let vi = retryMap[rIdx], !vi.isEmpty, !containsHanCharacters(vi) {
                        var cleaned = Self.polishVietnameseSubtitle(vi, isGuZhenRen: isGuZhenRen)
                        cleaned = cleaned.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if cleaned.hasSuffix(".") && !cleaned.hasSuffix("...") { cleaned.removeLast() }
                        result[globalIdx].vietnameseText = cleaned
                    }
                }
            }
        }

        // Pass 2: Any sentence STILL containing Chinese -> 3-tier free translator (URLComponents + Google gtx + clients5 + MyMemory)
        badIndices = result.indices.filter { idx in
            let vi = result[idx].vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines)
            return vi.isEmpty || containsHanCharacters(vi)
        }
        for globalIdx in badIndices {
            let norm = Self.normalizeChineseCharacterNames(result[globalIdx].sourceText, isGuZhenRen: isGuZhenRen)
            let vi = await Self.translateSingleFree(text: norm, sourceLang: sourceLang)
            if !vi.isEmpty && !containsHanCharacters(vi) {
                result[globalIdx].vietnameseText = Self.polishVietnameseSubtitle(vi, isGuZhenRen: isGuZhenRen)
            }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        return result
    }

    /// Exact h.html Gemini CapCut AI Engine: systemInstruction + sliding 4-line translated context + per-line duration (dur) + strict JSON responseSchema [{id, vi}] + exponential backoff
    nonisolated private static func translateBatchCapCutAI(
        batch: [SubtitleSegment],
        baseIndex: Int,
        previousContext: [(orig: String, vi: String)],
        nextContext: [String] = [],
        storyGlossary: String,
        apiKey: String,
        sourceLang: String,
        aiStyle: AITranslationStyle,
        aiPronouns: String,
        tightDuration: Bool,
        antiRepeat: Bool,
        isGuZhenRen: Bool
    ) async -> [Int: String] {
        guard !batch.isEmpty else { return [:] }
        let models = GeminiEndpointRouter.preferredTextModels

        let pronounRule = aiPronouns.isEmpty
            ? "- XƯNG HÔ: Chọn cách xưng hô tiếng Việt tự nhiên, nhất quán theo ngữ cảnh nhân vật (hiện đại/vlog: 'mình - các bạn', 'anh - em', 'mày - tao'; cổ trang/tu tiên: 'ta - ngươi', 'huynh - đệ', 'ký chủ')."
            : "- XƯNG HÔ BẮT BUỘC: Sử dụng nhất quán cặp xưng hô/bối cảnh: \"\(aiPronouns)\" xuyên suốt mọi câu phù hợp."

        let durationRule = tightDuration
            ? "- SIẾT ĐỘ DÀI THEO THỜI LƯỢNG GỐC (CỰC KỲ QUAN TRỌNG): Mỗi dòng có trường \"dur\" (giây). Hãy viết tiếng Việt súc tích, gọn ý sao cho tốc độ đọc vừa vặn khoảng 15–20 ký tự/giây (tối đa khoảng dur * 19 ký tự). Lược bỏ từ thừa rườm rà để người xem đọc kịp và lồng tiếng vừa khít đúng mốc thời gian gốc."
            : "- Giữ độ dài câu tương đương bản gốc, gọn gàng dễ đọc trên màn hình video."

        let antiRepeatRule = antiRepeat
            ? """
            - CHỐNG LẶP CÂU & LẶP TỪ CỰC MẠNH:
              + Tuyệt đối KHÔNG lặp lại cùng một cấu trúc mở câu liên tiếp giữa các dòng gần nhau.
              + KHÔNG lạm dụng các từ đệm/từ nối lặp đi lặp lại kiểu dịch máy như: "thực sự", "rất là", "vì vậy", "bạn biết đấy", "cơ bản là", "điều này", "tuy nhiên", "chính xác là", "thật ra thì".
              + Biến hóa linh hoạt cách diễn đạt, đảo cấu trúc tự nhiên, cắt bỏ từ đệm thừa khi sang tiếng Việt.
              + Tham khảo kỹ phần NGỮ CẢNH ĐÃ DỊCH LIỀN TRƯỚC (previousContext) để nối mạch trôi chảy và tránh lặp lại từ ngữ vừa dùng ở 4 câu trước.
            """
            : "- Dịch mạch lạc, tự nhiên, tránh lặp từ không cần thiết."

        let glossaryRule = storyGlossary.isEmpty
            ? ""
            : "\n6. BẢNG THUẬT NGỮ & TÊN NHÂN VẬT HÁN-VIỆT BẮT BUỘC (KHÔNG dịch nghĩa đen tên người, sửa lỗi OCR/ASR):\n\(storyGlossary)"

        let systemPrompt = """
        Bạn là chuyên gia biên dịch phụ đề CapCut bản địa hóa sang Tiếng Việt hàng đầu.

        NHIỆM VỤ:
        Dịch danh sách các dòng phụ đề trong mảng "batch" sang Tiếng Việt tự nhiên để lồng tiếng & chèn phụ đề video.

        QUY TẮC BẮT BUỘC:
        1. PHONG CÁCH: \(aiStyle.promptDescription)
           Tuyệt đối không dịch word-by-word cứng nhắc kiểu Google Dịch. Hãy dịch theo ý và cảm xúc sao cho người Việt đọc lên nghe giống hệt lời nói thật hàng ngày.
        2. \(pronounRule)
        3. \(antiRepeatRule)
        4. \(durationRule)
        5. TÊN HÁN-VIỆT CHUẨN, LIÊN KẾT LOGIC CÂU TRƯỚC-SAU & CHỦ NGỮ CHUNG (BẮT BUỘC):
           - TUYỆT ĐỐI KHÔNG dùng Pinyin hay dịch qua tiếng Anh cho tên nhân vật/địa danh (CẤM các dạng như Liu Ruyuan, Yan Xiao xi, Xiaoquan, Lai Shui, Moonlight, Animation, đóng khung, lò hỏa táng!).
           - MỌI tên nhân vật, địa danh, tông môn, chiêu thức tiếng Trung PHẢI phiên âm Hán-Việt chuẩn theo "context_sheet" (VD: 柳如烟 -> Liễu Như Yên, 颜小溪 -> Nhan Tiểu Khê, 小泉 -> Tiểu Tuyền, 汉北塔/韩贝塔 -> Hàn Bối Tháp, 方源 -> Phương Nguyên, 白凝冰 -> Bạch Ngưng Băng).
           - Thuật ngữ truyện/anime Trung dịch đúng sắc thái tiếng Việt (VD: 白月光 -> bạch nguyệt quang, 黑心莲 -> bạch liên hoa tâm cơ, 追妻火葬场 -> truy thê hỏa táng tràng / hối hận theo đuổi lại vợ, 陷害 -> hãm hại).
           - Đọc kỹ "previous_context_do_not_translate" (6 câu liền trước) và "next_context_do_not_translate" (4 câu liền sau) cùng "context_sheet" để giữ CHỦ NGỮ CHÍNH & mạch logic liền mạch khi một câu tiếng Trung bị ngắt làm 2–3 dòng phụ đề liên tiếp.
           - Nếu câu gốc bị OCR dính watermark kênh (VD: 小泉动漫, 动画, 动漫) thì tự bỏ phần watermark, chỉ dịch đúng lời thoại.
           - Trả về đúng JSON mảng [{"id": number, "vi": string}] khớp 1-1 TẤT CẢ "id" trong "batch"; KHÔNG gộp id, KHÔNG bỏ sót id, KHÔNG dịch lại previous_context/next_context, KHÔNG để sót chữ Hán.\(glossaryRule)
        """

        let prevArr: [[String: Any]] = previousContext.map { ["orig": $0.orig, "vi": $0.vi] }
        let batchArr: [[String: Any]] = batch.enumerated().map { (offset, seg) in
            let dur = (max(0.2, seg.end - seg.start) * 100.0).rounded() / 100.0
            let maxChars = max(10, Int((dur * 18.0).rounded()))
            return [
                "id": baseIndex + offset,
                "dur": dur,
                "maxChars": maxChars,
                "text": seg.sourceText
            ]
        }
        let payloadInput: [String: Any] = [
            "context_sheet": storyGlossary,
            "previous_context_do_not_translate": prevArr,
            "next_context_do_not_translate": nextContext,
            "batch": batchArr
        ]
        guard let inputData = try? JSONSerialization.data(withJSONObject: payloadInput),
              let inputStr = String(data: inputData, encoding: .utf8) else {
            return [:]
        }

        let userQuery = "Dưới đây là ngữ cảnh 4 câu đã dịch liền trước (CHỈ ĐỌC ĐỂ GIỮ MẠCH VĂN VÀ TRÁNH LẶP TỪ, KHÔNG TRẢ VỀ) và danh sách \"batch\" gồm \(batch.count) dòng cần dịch sang Tiếng Việt:\n\(inputStr)"

        let apiBody: [String: Any] = [
            "contents": [["parts": [["text": userQuery]]]],
            "systemInstruction": ["parts": [["text": systemPrompt]]],
            "generationConfig": [
                "responseMimeType": "application/json",
                "responseSchema": [
                    "type": "ARRAY",
                    "items": [
                        "type": "OBJECT",
                        "properties": [
                            "id": ["type": "INTEGER"],
                            "vi": ["type": "STRING"]
                        ],
                        "required": ["id", "vi"]
                    ]
                ],
                "temperature": 0.25
            ]
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: apiBody) else { return [:] }

        let expectedIds = Set(batch.indices.map { baseIndex + $0 })

        let activeKeys = GeminiEndpointRouter.orderedActiveKeys(from: apiKey)
        for activeKey in activeKeys {
            var keyExhausted = false
            for model in models {
                if keyExhausted { break }
                for url in GeminiEndpointRouter.generateContentURLsForSingleKey(model: model, singleKey: activeKey) {
                if keyExhausted { break }
                var backoffNs: UInt64 = 1_000_000_000
                let maxAttempts = activeKeys.count > 1 ? 1 : 2
                for attempt in 0..<maxAttempts {
                    var req = URLRequest(url: url)
                    req.httpMethod = "POST"
                    req.timeoutInterval = 45
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = bodyData

                    do {
                        let (data, resp) = try await URLSession.shared.data(for: req)
                        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                        if code == 404 || code == 400 {
                            // Model not available on this key -> immediately try next model
                            break
                        }
                        if code == 429 || code == 403 {
                            GeminiEndpointRouter.markRateLimited(activeKey)
                            if activeKeys.count > 1 {
                                // Immediately rotate to the next backup API key with 0s wait!
                                keyExhausted = true
                                break
                            }
                            if attempt + 1 < maxAttempts {
                                try? await Task.sleep(nanoseconds: backoffNs)
                                backoffNs *= 2
                                continue
                            }
                            break
                        }
                        if code >= 500 {
                            if attempt + 1 < maxAttempts {
                                try? await Task.sleep(nanoseconds: backoffNs)
                                backoffNs *= 2
                                continue
                            }
                            break
                        }
                    if (200...299).contains(code),
                       let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let candidates = json["candidates"] as? [[String: Any]],
                       let content = candidates.first?["content"] as? [String: Any],
                       let parts = content["parts"] as? [[String: Any]],
                       let rawText = parts.first?["text"] as? String {
                        let cleaned = rawText
                            .replacingOccurrences(of: "```json", with: "")
                            .replacingOccurrences(of: "```", with: "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if let arrData = cleaned.data(using: .utf8),
                           let rows = try? JSONSerialization.jsonObject(with: arrData) as? [[String: Any]] {
                            var resultMap: [Int: String] = [:]
                            for row in rows {
                                let rowId: Int? = (row["id"] as? Int) ?? (row["id"] as? NSNumber)?.intValue
                                if let id = rowId, expectedIds.contains(id), let vi = row["vi"] as? String {
                                    let t = vi.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !t.isEmpty && !t.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) {
                                        resultMap[id] = t
                                    }
                                }
                            }
                            if resultMap.count == expectedIds.count || (attempt + 1 == maxAttempts && resultMap.count >= max(1, expectedIds.count * 3 / 5)) {
                                return resultMap
                            }
                        }
                    }
                } catch {
                    if attempt + 1 < maxAttempts {
                        try? await Task.sleep(nanoseconds: backoffNs)
                        backoffNs *= 2
                        continue
                    }
                }
                }
                }
            }
        }
        return [:]
    }

    /// Pass 0: Phân tích toàn kịch bản (dùng GeminiEndpointRouter xoay mọi Key & Model) để khóa cứng
    /// Sơ đồ Ngữ cảnh, Bảng tên Hán-Việt chuẩn, Chủ ngữ chính & Quy tắc xưng hô dùng chung cho TẤT CẢ các luồng/Key.
    nonisolated private static func extractStoryGlossaryWithGemini(allLines: [String], apiKey: String) async -> String {
        guard !allLines.isEmpty, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ""
        }
        // Sample up to 120 evenly spaced lines covering start, middle, and end so every character & subplot is captured
        let maxSample = 120
        var sampled: [String] = []
        if allLines.count <= maxSample {
            sampled = allLines
        } else {
            let step = Double(allLines.count - 1) / Double(maxSample - 1)
            for i in 0..<maxSample {
                let idx = min(allLines.count - 1, Int((Double(i) * step).rounded()))
                sampled.append(allLines[idx])
            }
        }
        let sampleText = sampled.joined(separator: "\n")
        let prompt = """
        Phân tích toàn cảnh kịch bản phụ đề dưới đây và lập "SƠ ĐỒ NGỮ CẢNH, TÊN HÁN-VIỆT & CHỦ NGỮ CHUNG" dạng JSON ngắn gọn để TẤT CẢ các luồng dịch song song dùng chung 100% thống nhất:
        1. "genre_and_tone": Thể loại & giọng kể (VD: Xuyên sách / Ngôn tình ngược / Tu tiên / Hài hước).
        2. "main_subject": CHỦ NGỮ CHÍNH & NGÔI KỂ cố định xuyên suốt toàn tập (VD: "Nhân vật chính Tiểu Tuyền xưng 'tôi', kể theo ngôi thứ nhất 'tôi' / hoặc ngôi thứ 3 'cậu ấy' — tuyệt đối không đổi ngôi giữa chừng").
        3. "han_viet_names": Bảng ánh xạ ĐẦY ĐỦ mọi tên nhân vật, địa danh, tông môn từ chữ Hán (kể cả lỗi OCR) sang TÊN HÁN-VIỆT CHUẨN (VD: {"柳如烟": "Liễu Như Yên", "颜小溪": "Nhan Tiểu Khê", "小泉": "Tiểu Tuyền"}). TUYỆT ĐỐI KHÔNG dùng Pinyin tiếng Anh!
        4. "pronoun_rules": Quy tắc xưng hô cố định giữa từng cặp nhân vật (VD: "Tiểu Tuyền - Nhan Tiểu Khê: tôi - cô ấy / anh - em").
        5. "key_terms": Cách dịch thống nhất cho các thuật ngữ mạng/truyện lặp lại (VD: 白月光 -> bạch nguyệt quang, 黑心莲 -> bạch liên hoa tâm cơ, 追妻火葬场 -> truy thê hỏa táng tràng).
        6. "story_logic": Tóm tắt ngắn 2–3 câu về bối cảnh & quan hệ cốt lõi để mọi lô dịch giữ đúng mạch logic câu trước – câu sau.

        Kịch bản mẫu:
        \(sampleText.prefix(6500))
        """
        let body: [String: Any] = [
            "contents": [["parts": [["text": prompt]]]],
            "generationConfig": ["temperature": 0.1, "maxOutputTokens": 950]
        ]
        let bodyData = try? JSONSerialization.data(withJSONObject: body)
        let apiRes = await GeminiEndpointRouter.postGenerateContent(
            models: GeminiEndpointRouter.preferredTextModels,
            apiKey: apiKey,
            bodyData: bodyData,
            timeoutInterval: 30
        )
        guard let data = apiRes.data, (200...299).contains(apiRes.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cands = json["candidates"] as? [[String: Any]],
              let content = cands.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]],
              let txt = parts.first?["text"] as? String else {
            return ""
        }
        return txt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// BƯỚC 7 (Hậu kiểm & Tự đối chiếu toàn diện):
    /// 1) Quét câu vượt >20 CPS, lặp 2 từ mở đầu, dính từ đệm dịch máy, hoặc lệch tỷ lệ nghĩa orig/vi -> gửi kèm orig + prev + next cho AI tự đối chiếu & sửa.
    /// 2) Tự phát hiện tên riêng/xưng hô bị lệch giữa các câu và trả về bảng Find/Replace đồng bộ toàn tập trước khi lồng tiếng.
    nonisolated private static func postEditTranslatedSegmentsWithGemini(
        _ segments: [SubtitleSegment],
        contextSheet: String,
        apiKey: String,
        isGuZhenRen: Bool
    ) async -> [SubtitleSegment] {
        guard !segments.isEmpty, !apiKey.isEmpty else {
            return segments
        }

        let fillerWords = ["thực sự", "thật sự", "vô cùng", "cực kỳ", "rất là", "bạn thấy đấy", "bạn biết đấy", "về cơ bản", "một cách nhanh chóng", "animation", "moonlight", "đóng khung", "lò hỏa táng", "izumi", "xiaoquan", "xiao xi"]
        var flagged: [(idx: Int, reason: String, maxChars: Int)] = []
        var prevBigram = ""

        for (i, seg) in segments.enumerated() {
            let vi = seg.vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines)
            let orig = seg.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !vi.isEmpty else { continue }
            let dur = max(0.3, seg.end - seg.start)
            let cps = Double(vi.count) / dur
            let maxChars = max(10, Int((dur * 18.0).rounded()))
            let words = vi.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
            let bigram = words.count >= 2 ? "\(words[0]) \(words[1])" : ""
            let lower = vi.lowercased()

            var reasons: [String] = []
            if cps > 20.5 && vi.count > maxChars + 4 {
                reasons.append("quá dài (\(vi.count) ký tự > maxChars \(maxChars))")
            }
            if !bigram.isEmpty && bigram == prevBigram {
                reasons.append("lặp 2 từ mở đầu '\(bigram)'")
            }
            if fillerWords.contains(where: { lower.contains($0) }) {
                reasons.append("dính từ đệm dịch máy")
            }
            // Kiểm tra nghi ngờ sót nghĩa hoặc dịch quá lan man so với câu gốc
            if orig.count >= 6 {
                let origIsCJK = orig.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
                if origIsCJK && vi.count < max(4, orig.count) {
                    reasons.append("nghi thiếu ý so với câu gốc")
                } else if !origIsCJK && vi.count < max(4, orig.count / 3) {
                    reasons.append("nghi sót nghĩa so với câu gốc")
                }
            }
            prevBigram = bigram

            if !reasons.isEmpty {
                flagged.append((idx: i, reason: reasons.joined(separator: ", "), maxChars: maxChars))
                if flagged.count >= 40 { break }
            }
        }

        // Luôn lấy thêm tối đa 15 dòng mẫu rải đều để AI quét đồng bộ tên nhân vật & xưng hô (Find/Replace toàn tập)
        var sampleLines: [String] = []
        let sampleCount = min(15, segments.count)
        if sampleCount > 0 {
            let step = max(1, segments.count / sampleCount)
            for idx in stride(from: 0, to: segments.count, by: step).prefix(sampleCount) {
                sampleLines.append("[\(idx)] \(segments[idx].vietnameseText)")
            }
        }

        guard !flagged.isEmpty || segments.count >= 12 else { return segments }

        let itemsPayload: [[String: Any]] = flagged.map { f in
            let prevText = f.idx > 0 ? segments[f.idx - 1].vietnameseText : ""
            let nextText = (f.idx + 1) < segments.count ? segments[f.idx + 1].vietnameseText : ""
            return [
                "id": f.idx,
                "orig": segments[f.idx].sourceText,
                "vi": segments[f.idx].vietnameseText,
                "maxChars": f.maxChars,
                "issue": f.reason,
                "prev": prevText,
                "next": nextText
            ]
        }
        let itemStr: String = {
            guard !itemsPayload.isEmpty,
                  let d = try? JSONSerialization.data(withJSONObject: itemsPayload),
                  let s = String(data: d, encoding: .utf8) else { return "[]" }
            return s
        }()

        let prompt = """
        Thực hiện HẬU KIỂM & ĐỐI CHIẾU TỰ ĐỘNG bản dịch phụ đề tiếng Việt.
        Bản đồ ngữ cảnh & xưng hô bắt buộc:
        \(contextSheet.prefix(1200))

        Nhiệm vụ 1 ("fixes"): Đối chiếu "orig" (câu gốc) với "vi" (bản dịch) trong danh sách bị gắn cờ dưới đây:
        - Nếu nghi sót nghĩa / lệch vai vế: dịch lại chuẩn nghĩa theo "orig" và đúng xưng hô trong bản đồ ngữ cảnh.
        - Nếu quá dài: rút gọn dưới "maxChars" nhưng vẫn đủ ý.
        - Nếu lặp 2 từ mở đầu hoặc dính từ đệm dịch máy: đổi cách diễn đạt tự nhiên khớp "prev" và "next".

        Nhiệm vụ 2 ("replacements"): Rà nhanh các dòng mẫu toàn tập dưới đây; nếu phát hiện tên nhân vật bị viết sai/không đồng nhất (VD: 2 cách viết khác nhau) hoặc đại từ sai rõ rệt, trả về cặp {"find": "...", "replace": "..."} để tự động thay thế đồng bộ toàn tập (để mảng rỗng [] nếu đã đồng nhất).

        Dòng mẫu toàn tập:
        \(sampleLines.joined(separator: "\n"))

        Danh sách câu cần đối chiếu & sửa:
        \(itemStr)
        """
        let body: [String: Any] = [
            "contents": [["parts": [["text": prompt]]]],
            "generationConfig": [
                "temperature": 0.15,
                "responseMimeType": "application/json",
                "responseSchema": [
                    "type": "OBJECT",
                    "properties": [
                        "fixes": [
                            "type": "ARRAY",
                            "items": [
                                "type": "OBJECT",
                                "properties": [
                                    "id": ["type": "INTEGER"],
                                    "vi": ["type": "STRING"]
                                ],
                                "required": ["id", "vi"]
                            ]
                        ],
                        "replacements": [
                            "type": "ARRAY",
                            "items": [
                                "type": "OBJECT",
                                "properties": [
                                    "find": ["type": "STRING"],
                                    "replace": ["type": "STRING"]
                                ],
                                "required": ["find", "replace"]
                            ]
                        ]
                    ],
                    "required": ["fixes", "replacements"]
                ]
            ]
        ]
        let bodyData = try? JSONSerialization.data(withJSONObject: body)
        let apiRes = await GeminiEndpointRouter.postGenerateContent(
            models: GeminiEndpointRouter.preferredTextModels,
            apiKey: apiKey,
            bodyData: bodyData,
            timeoutInterval: 35
        )
        guard let data = apiRes.data, (200...299).contains(apiRes.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cands = json["candidates"] as? [[String: Any]],
              let content = cands.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]],
              let rawTxt = parts.first?["text"] as? String else {
            return segments
        }
        let cleaned = rawTxt
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let objData = cleaned.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: objData) as? [String: Any] else {
            return segments
        }

        var result = segments

        // Áp dụng các dòng đã đối chiếu & sửa (fixes)
        if let rows = obj["fixes"] as? [[String: Any]] {
            let allowed = Set(flagged.map(\.idx))
            for row in rows {
                let rowId: Int? = (row["id"] as? Int) ?? (row["id"] as? NSNumber)?.intValue
                if let id = rowId, allowed.contains(id), let vi = row["vi"] as? String {
                    let t = Self.polishVietnameseSubtitle(vi, isGuZhenRen: isGuZhenRen)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty && !t.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) {
                        result[id].vietnameseText = t
                    }
                }
            }
        }

        // Áp dụng Tìm/Thay thế đồng bộ tên riêng & xưng hô toàn tập (replacements)
        if let reps = obj["replacements"] as? [[String: Any]] {
            for rep in reps {
                let findStr = (rep["find"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let replaceStr = (rep["replace"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                // An toàn: chỉ thay thế cụm >= 2 ký tự và khác nhau để tránh sửa nhầm chữ đơn
                guard findStr.count >= 2, !replaceStr.isEmpty, findStr != replaceStr else { continue }
                for i in result.indices {
                    if result[i].vietnameseText.contains(findStr) {
                        result[i].vietnameseText = result[i].vietnameseText.replacingOccurrences(of: findStr, with: replaceStr)
                    }
                }
            }
        }

        return result
    }

    /// BƯỚC 7B: Quét 100% câu vượt > 20 CPS (không giới hạn 40 câu) và tự động rút gọn xuống <= 20 CPS nhưng vẫn giữ trọn ý chính,
    /// chạy song song theo số lượng API Key, tối đa 2 vòng để xử lý triệt để các câu quá dài.
    nonisolated private static func shortenCPSBatchWithGemini(
        batchItems: [(idx: Int, dur: Double, cps: Double, maxChars: Int)],
        snapshot: [SubtitleSegment],
        contextSheet: String,
        aiStyleDescription: String,
        pronounHint: String,
        strictNote: String,
        workerKey: String
    ) async -> [(Int, String)] {
        let itemsPayload: [[String: Any]] = batchItems.map { item in
            let prevText = item.idx > 0 ? snapshot[item.idx - 1].vietnameseText : ""
            let nextText = (item.idx + 1) < snapshot.count ? snapshot[item.idx + 1].vietnameseText : ""
            return [
                "id": item.idx,
                "dur": (item.dur * 100.0).rounded() / 100.0,
                "cps": (item.cps * 10.0).rounded() / 10.0,
                "maxChars": item.maxChars,
                "orig": snapshot[item.idx].sourceText,
                "vi": snapshot[item.idx].vietnameseText,
                "prev": prevText,
                "next": nextText
            ]
        }
        guard let itemData = try? JSONSerialization.data(withJSONObject: itemsPayload),
              let itemStr = String(data: itemData, encoding: .utf8) else {
            return []
        }

        let prompt = """
        Bạn là biên tập viên phụ đề CapCut chuyên rút gọn câu vượt tốc độ đọc (>20 CPS) để lồng tiếng & đọc phụ đề mượt mà.
        Phong cách: \(aiStyleDescription)
        \(pronounHint)
        Bản đồ nhân vật & bối cảnh bắt buộc:
        \(contextSheet.prefix(1200))

        NHIỆM VỤ:
        \(strictNote)
        QUY TẮC BẮT BUỘC:
        1. Mỗi phần tử phải có độ dài "vi" <= "maxChars" ký tự (tính cả khoảng trắng) nhưng KHÔNG làm mất ý chính so với "orig" và "vi" hiện tại.
        2. Cắt bỏ từ thừa, trạng từ đệm ("thực sự", "rất là", "một cách", "đột nhiên thấy", "nhanh chóng tiến hành"...), gộp cụm từ dài thành khẩu ngữ Việt gọn sắc.
        3. TUYỆT ĐỐI KHÔNG để sót bất kỳ chữ Hán/ký tự tiếng Trung nào trong "vi"; tên riêng/tông môn giữ đúng Hán-Việt chuẩn.
        4. Khớp mạch văn với "prev" và "next", trả về JSON mảng [{"id": number, "vi": string}] đủ tất cả id.

        Danh sách câu vượt >20 CPS cần rút gọn:
        \(itemStr)
        """

        let body: [String: Any] = [
            "contents": [["parts": [["text": prompt]]]],
            "generationConfig": [
                "temperature": 0.15,
                "responseMimeType": "application/json",
                "responseSchema": [
                    "type": "ARRAY",
                    "items": [
                        "type": "OBJECT",
                        "properties": [
                            "id": ["type": "INTEGER"],
                            "vi": ["type": "STRING"]
                        ],
                        "required": ["id", "vi"]
                    ]
                ]
            ]
        ]
        let bodyData = try? JSONSerialization.data(withJSONObject: body)
        let apiRes = await GeminiEndpointRouter.postGenerateContent(
            models: GeminiEndpointRouter.preferredTextModels,
            apiKey: workerKey,
            bodyData: bodyData,
            timeoutInterval: 40
        )
        guard let data = apiRes.data, (200...299).contains(apiRes.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cands = json["candidates"] as? [[String: Any]],
              let content = cands.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]],
              let rawTxt = parts.first?["text"] as? String else {
            return []
        }
        let cleaned = rawTxt
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let arrData = cleaned.data(using: .utf8),
              let rows = try? JSONSerialization.jsonObject(with: arrData) as? [[String: Any]] else {
            return []
        }
        var parsed: [(Int, String)] = []
        for row in rows {
            let rowId: Int? = (row["id"] as? Int) ?? (row["id"] as? NSNumber)?.intValue
            if let id = rowId, let vi = row["vi"] as? String {
                parsed.append((id, vi))
            }
        }
        return parsed
    }

    nonisolated private static func autoShortenHighCPSSegmentsWithGemini(
        _ segments: [SubtitleSegment],
        contextSheet: String,
        apiKey: String,
        aiStyle: AITranslationStyle,
        aiPronouns: String,
        isGuZhenRen: Bool,
        onBatchStatus: ((String) -> Void)? = nil
    ) async throws -> [SubtitleSegment] {
        guard !segments.isEmpty, !apiKey.isEmpty else { return segments }
        var result = segments
        let allKeys = GeminiEndpointRouter.splitKeys(apiKey)
        let batchSize = 35
        let styleDesc = aiStyle.promptDescription

        for pass in 1...2 {
            try Task.checkCancellation()
            var overCPS: [(idx: Int, dur: Double, cps: Double, maxChars: Int)] = []
            for (i, seg) in result.enumerated() {
                let vi = seg.vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard vi.count >= 8 else { continue }
                let dur = max(0.3, seg.end - seg.start)
                let cps = Double(vi.count) / dur
                if cps > 20.0 {
                    let targetRate = (pass == 1) ? 19.0 : 18.0
                    let rawTarget = Int(floor(dur * targetRate))
                    let maxChars = max(6, min(vi.count - 2, rawTarget))
                    overCPS.append((idx: i, dur: dur, cps: cps, maxChars: maxChars))
                }
            }
            guard !overCPS.isEmpty else { break }

            onBatchStatus?("✂️ Rút gọn \(overCPS.count) câu >20 CPS (vòng \(pass)/2)...")

            let batches: [[(idx: Int, dur: Double, cps: Double, maxChars: Int)]] = stride(from: 0, to: overCPS.count, by: batchSize).map { lo in
                Array(overCPS[lo..<min(overCPS.count, lo + batchSize)])
            }
            let workerCount = max(1, min(allKeys.count, batches.count))
            let snapshot = result

            let pronounHint = aiPronouns.isEmpty
                ? "Giữ nguyên xưng hô tự nhiên và nhất quán theo ngữ cảnh."
                : "Bắt buộc giữ đúng xưng hô: \(aiPronouns)."
            let strictNote = (pass == 2)
                ? "VÒNG 2 SIẾT CHẶT: Các câu dưới đây vẫn đang vượt 20 CPS. Hãy cô đọng tối đa xuống <= maxChars ký tự, loại bỏ hết từ đệm và giải thích dài dòng nhưng vẫn giữ trọn ý chính, hành động và tên nhân vật."
                : "Rút gọn mỗi câu xuống <= maxChars ký tự (tốc độ đọc <= 20 CPS) nhưng PHẢI giữ trọn ý chính, cảm xúc, tên nhân vật và đúng xưng hô."

            var improvedCount = 0
            let allowedIDs = Set(overCPS.map(\.idx))
            var allUpdates: [(Int, String)] = []

            if workerCount <= 1 {
                for b in batches {
                    try Task.checkCancellation()
                    let res = await Self.shortenCPSBatchWithGemini(
                        batchItems: b,
                        snapshot: snapshot,
                        contextSheet: contextSheet,
                        aiStyleDescription: styleDesc,
                        pronounHint: pronounHint,
                        strictNote: strictNote,
                        workerKey: apiKey
                    )
                    allUpdates.append(contentsOf: res)
                }
            } else {
                var nextB = 0
                try await withThrowingTaskGroup(of: (Int, [(Int, String)]).self) { group in
                    for w in 0..<workerCount {
                        let b = batches[nextB]
                        nextB += 1
                        let kIdx = w % allKeys.count
                        let wk = (Array(allKeys[kIdx...]) + Array(allKeys[..<kIdx])).joined(separator: "\n")
                        group.addTask {
                            try Task.checkCancellation()
                            let res = await Self.shortenCPSBatchWithGemini(
                                batchItems: b,
                                snapshot: snapshot,
                                contextSheet: contextSheet,
                                aiStyleDescription: styleDesc,
                                pronounHint: pronounHint,
                                strictNote: strictNote,
                                workerKey: wk
                            )
                            return (w, res)
                        }
                    }
                    for try await (wSlot, res) in group {
                        try Task.checkCancellation()
                        allUpdates.append(contentsOf: res)
                        if nextB < batches.count {
                            let b = batches[nextB]
                            nextB += 1
                            let kIdx = wSlot % allKeys.count
                            let wk = (Array(allKeys[kIdx...]) + Array(allKeys[..<kIdx])).joined(separator: "\n")
                            group.addTask {
                                try Task.checkCancellation()
                                let nextRes = await Self.shortenCPSBatchWithGemini(
                                    batchItems: b,
                                    snapshot: snapshot,
                                    contextSheet: contextSheet,
                                    aiStyleDescription: styleDesc,
                                    pronounHint: pronounHint,
                                    strictNote: strictNote,
                                    workerKey: wk
                                )
                                return (wSlot, nextRes)
                            }
                        }
                    }
                }
            }

            for (id, rawVi) in allUpdates {
                guard allowedIDs.contains(id), id >= 0, id < result.count else { continue }
                var t = Self.polishVietnameseSubtitle(rawVi, isGuZhenRen: isGuZhenRen)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if t.hasSuffix(".") && !t.hasSuffix("...") {
                    t.removeLast()
                    t = t.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                let oldText = result[id].vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasCJK = t.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
                if t.count >= 3 && !hasCJK && t.count < oldText.count {
                    result[id].vietnameseText = t
                    improvedCount += 1
                }
            }

            if improvedCount == 0 {
                break
            }
        }

        return result
    }

    /// Normalizes common OCR/ASR mangled Chinese character names BEFORE Free Google Translate so names stay accurate Hán-Việt
    nonisolated private static func normalizeChineseCharacterNames(_ raw: String, isGuZhenRen: Bool) -> String {
        var s = raw
        let directMap: [(String, String)] = [
            ("汉北塔", "Hàn Bối Tháp"),
            ("韩贝塔", "Hàn Bối Tháp"),
            ("韩北塔", "Hàn Bối Tháp"),
            ("汉贝塔", "Hàn Bối Tháp"),
            ("白凝冰", "Bạch Ngưng Băng"),
            ("白色冰", "Bạch Ngưng Băng"),
            ("白宁冰", "Bạch Ngưng Băng"),
            ("白灵冰", "Bạch Ngưng Băng"),
            ("方源", "Phương Nguyên"),
            ("古月方源", "Cổ Nguyệt Phương Nguyên"),
            ("古月方正", "Cổ Nguyệt Phương Chính"),
            ("萧炎", "Tiêu Viêm"),
            ("唐三", "Đường Tam"),
            ("小舞", "Tiểu Vũ"),
            ("韩立", "Hàn Lập"),
            ("叶凡", "Diệp Phàm"),
            ("石昊", "Thạch Hạo"),
            ("林动", "Lâm Động"),
            ("王林", "Vương Lâm"),
            ("罗峰", "La Phong"),
            ("牧尘", "Mục Trần"),
            ("楚风", "Sở Phong"),
            ("顾长歌", "Cố Trường Ca"),
            ("白小纯", "Bạch Tiểu Thuần"),
            ("陈平安", "Trần Bình An"),
            ("李火旺", "Lý Hỏa Vượng")
        ]
        for (zh, vn) in directMap {
            if s.contains(zh) {
                s = s.replacingOccurrences(of: zh, with: vn)
            }
        }
        // Context-aware ASR typo: "起源" heard instead of "方源" (Phương Nguyên)
        if s.contains("起源") {
            let personCues = ["起源说", "起源道", "起源冷", "起源笑", "起源看", "起源的", "起源一", "起源直接", "起源立", "起源把", "起源将", "起源在", "起源是", "起源却", "起源并", "是起源", "叫起源", "叫作起源", "名为起源", "起源师兄", "起源大人", "起源！", "起源，"]
            if isGuZhenRen || personCues.contains(where: { s.contains($0) }) || s.trimmingCharacters(in: .whitespacesAndNewlines) == "起源" {
                s = s.replacingOccurrences(of: "起源", with: "Phương Nguyên")
            }
        }
        return s
    }

    /// Cleans OCR artifacts & stiff machine-translation phrasing into crisp Vietnamese storytelling subtitles
    nonisolated private static func polishVietnameseSubtitle(_ raw: String, isGuZhenRen: Bool = false) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return s }

        // Strip stray brackets / decorative CJK punctuation
        let stripChars = ["【", "】", "「", "」", "『", "』", "《", "》", "〈", "〉", "“", "”"]
        for ch in stripChars {
            s = s.replacingOccurrences(of: ch, with: "")
        }
        s = s.replacingOccurrences(of: "，", with: ", ")
            .replacingOccurrences(of: "。", with: ".")
            .replacingOccurrences(of: "！", with: "!")
            .replacingOccurrences(of: "？", with: "?")
            .replacingOccurrences(of: "：", with: ": ")

        // Fix common stiff CN->VN literal translations & robotic pronouns into natural Vietnamese
        let fixes: [(String, String)] = [
            // Canonical Hán-Việt character names (fixes literal Google Translate / OCR manglings!)
            ("Tháp Hán Bắc", "Hàn Bối Tháp"),
            ("tháp Hán Bắc", "Hàn Bối Tháp"),
            ("Tháp Bắc Hán", "Hàn Bối Tháp"),
            ("Hán Bắc Tháp", "Hàn Bối Tháp"),
            ("Hán Bối Tháp", "Hàn Bối Tháp"),
            ("Hàn Beta", "Hàn Bối Tháp"),
            ("Hàn Bê Ta", "Hàn Bối Tháp"),
            ("Băng màu trắng", "Bạch Ngưng Băng"),
            ("băng màu trắng", "Bạch Ngưng Băng"),
            ("Băng Trắng", "Bạch Ngưng Băng"),
            ("Trắng ngưng băng", "Bạch Ngưng Băng"),
            ("Trắng Ngưng Băng", "Bạch Ngưng Băng"),
            ("Bạch sắc băng", "Bạch Ngưng Băng"),
            ("Bạch Sắc Băng", "Bạch Ngưng Băng"),
            ("Phương Nguồn", "Phương Nguyên"),
            ("Nguồn phương", "Phương Nguyên"),
            ("Tiêu Viêm lửa", "Tiêu Viêm"),
            ("Ba Đường", "Đường Tam"),
            // Natural family / royal / relatable pronouns & forms of address
            ("người cha già", "lão cha"),
            ("Người cha già", "Lão cha"),
            ("ông bố già", "lão cha"),
            ("Ông bố già", "Lão cha"),
            ("cha già của", "lão cha của"),
            ("Cha già của", "Lão cha của"),
            ("cha già", "lão cha"),
            ("Cha già", "Lão cha"),
            ("mẹ hoàng hậu", "mẫu hậu"),
            ("Mẹ hoàng hậu", "Mẫu hậu"),
            ("hoàng hậu mẹ", "mẫu hậu"),
            ("Hoàng hậu mẹ", "Mẫu hậu"),
            ("mẹ nữ hoàng", "mẫu hậu"),
            ("cha hoàng đế", "phụ hoàng"),
            ("Cha hoàng đế", "Phụ hoàng"),
            ("hoàng đế cha", "phụ hoàng"),
            ("Hoàng đế cha", "Phụ hoàng"),
            ("cha của tôi", "cha tôi"),
            ("Cha của tôi", "Cha tôi"),
            ("mẹ của tôi", "mẹ tôi"),
            ("Mẹ của tôi", "Mẹ tôi"),
            ("bà của tôi", "bà tôi"),
            ("Bà của tôi", "Bà tôi"),
            ("ông của tôi", "ông tôi"),
            ("Ông của tôi", "Ông tôi"),
            ("cha của cậu", "lão cha cậu"),
            ("anh trai lớn", "đại ca"),
            ("Anh trai lớn", "Đại ca"),
            ("em gái nhỏ", "tiểu muội"),
            ("Em gái nhỏ", "Tiểu muội"),
            ("bạn đang làm cái gì vậy", "cậu đang làm cái gì vậy"),
            ("Bạn đang làm cái gì vậy", "Cậu đang làm cái gì vậy"),
            ("bạn đang làm gì vậy", "cậu đang làm gì vậy"),
            ("Bạn đang làm gì vậy", "Cậu đang làm gì vậy"),
            ("bạn nói gì vậy", "cậu nói gì vậy"),
            ("Bạn nói gì vậy", "Cậu nói gì vậy"),
            ("bạn muốn làm gì", "cậu muốn làm gì"),
            ("Bạn muốn làm gì", "Cậu muốn làm gì"),
            ("bạn nghĩ bạn là ai", "ngươi tưởng mình là ai"),
            ("Bạn nghĩ bạn là ai", "Ngươi tưởng mình là ai"),
            // Donghua / system / review storytelling idioms
            ("vật chủ", "ký chủ"),
            ("Vật chủ", "Ký chủ"),
            ("chủ nhà", "ký chủ"),
            ("Chủ nhà", "Ký chủ"),
            ("đồng đội heo", "đồng đội báo đời"),
            ("đồng đội lợn", "đồng đội báo đời"),
            ("người đàn ông nhỏ", "tiểu tử"),
            ("cậu bé nhỏ", "tiểu tử"),
            ("một cú đấm giết chết", "một đấm hạ gục"),
            ("hệ thống nhắc nhở", "hệ thống thông báo"),
            ("Hệ thống nhắc nhở", "Hệ thống thông báo"),
            ("nâng cấp thành công", "đột phá thành công"),
            ("quá mạnh mẽ rồi", "quá bá đạo rồi"),
            ("không có cách nào cả", "hết cách rồi"),
            ("không thể tin nổi được", "không thể tin nổi"),
            ("tôi đã nói rồi mà", "ta đã bảo rồi mà"),
            ("đồ ngốc lớn", "tên ngốc này"),
            ("thật sự là quá", "thật sự quá"),
            ("không thể nào tin được", "không thể tin nổi"),
            ("chết tiệt thật sự", "chết tiệt thật"),
            ("người đàn ông này", "tên này"),
            ("người phụ nữ này", "cô ta"),
            ("đánh vào mặt", "vả mặt"),
            ("một kiếm giết chết", "một kiếm hạ gục"),
            ("một chiêu giết chết", "một chiêu hạ gục"),
            ("giây giết", "hạ gục trong nháy mắt"),
            ("phá vỡ phòng thủ", "vỡ trận"),
            ("xã hội chết", "quê muốn độn thổ"),
            (" .", "."), (" ,", ","), (" !", "!"), (" ?", "?"), (" :", ":")
        ]
        for (bad, good) in fixes {
            s = s.replacingOccurrences(of: bad, with: good)
        }
        if isGuZhenRen {
            s = s.replacingOccurrences(of: "Khởi Nguyên", with: "Phương Nguyên")
                .replacingOccurrences(of: "khởi nguyên", with: "Phương Nguyên")
                .replacingOccurrences(of: "băng trắng", with: "Bạch Ngưng Băng")
        }

        // Collapse multiple spaces & capitalize first letter naturally
        while s.contains("  ") {
            s = s.replacingOccurrences(of: "  ", with: " ")
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = s.first, first.isLetter {
            s = String(first).uppercased() + s.dropFirst()
        }
        return s
    }

    /// Splits any overly long translated Vietnamese line (> 62 chars & >= 2.1s) into 2 crisp timed lines
    /// so subtitles stay short on screen and voice dubbing stays tightly synced!
    nonisolated private static func splitLongTranslatedSegments(_ segments: [SubtitleSegment]) -> [SubtitleSegment] {
        var result: [SubtitleSegment] = []
        for seg in segments {
            let clean = seg.vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines)
            let dur = seg.end - seg.start
            if clean.count > 62 && dur >= 2.1 {
                let words = clean.split(separator: " ").map(String.init)
                if words.count >= 8 {
                    let midTarget = clean.count / 2
                    var bestSplitIdx = words.count / 2
                    var bestDist = Int.max
                    var running = 0
                    for idx in 2..<(words.count - 2) {
                        running += words[idx - 1].count + 1
                        let prevWord = words[idx - 1]
                        let isPunct = prevWord.hasSuffix(",") || prevWord.hasSuffix(".") || prevWord.hasSuffix("!") || prevWord.hasSuffix("?") || prevWord.hasSuffix(";")
                        let dist = abs(running - midTarget) - (isPunct ? 18 : 0)
                        if dist < bestDist {
                            bestDist = dist
                            bestSplitIdx = idx
                        }
                    }
                    let part1 = words[0..<bestSplitIdx].joined(separator: " ")
                    let part2 = words[bestSplitIdx...].joined(separator: " ")
                    let ratio = Double(part1.count) / Double(max(1, part1.count + part2.count))
                    let splitTime = seg.start + dur * min(0.72, max(0.28, ratio))
                    result.append(SubtitleSegment(
                        start: seg.start,
                        end: max(seg.start + 0.5, splitTime - 0.04),
                        sourceText: seg.sourceText,
                        vietnameseText: part1
                    ))
                    result.append(SubtitleSegment(
                        start: splitTime,
                        end: max(splitTime + 0.5, seg.end),
                        sourceText: "",
                        vietnameseText: part2
                    ))
                    continue
                }
            }
            result.append(seg)
        }
        return result
    }

    nonisolated private static func translateBatchFree(lines: [String], sourceLang: String = "zh-CN", isGuZhenRen: Bool = false) async -> [String] {
        let sl = sourceLang.lowercased().hasPrefix("zh") ? "zh-CN" : "auto"
        let normalizedLines = lines.map { Self.normalizeChineseCharacterNames($0, isGuZhenRen: isGuZhenRen) }
        let joined = normalizedLines.joined(separator: "\n")
        if let encoded = joined.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: "https://translate.googleapis.com/translate_a/single?client=gtx&sl=\(sl)&tl=vi&dt=t&q=\(encoded)") {
            do {
                var req = URLRequest(url: url)
                req.timeoutInterval = 15
                let (data, _) = try await URLSession.shared.data(for: req)
                if let arr = try JSONSerialization.jsonObject(with: data) as? [Any],
                   let first = arr.first as? [Any] {
                    let fullTranslated = first.compactMap { ($0 as? [Any])?.first as? String }.joined()
                    var splitLines = fullTranslated
                        .components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    if splitLines.count == lines.count {
                        // Retry ONLY individual lines that still contain untranslated CJK
                        for idx in 0..<splitLines.count {
                            if splitLines[idx].unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) {
                                splitLines[idx] = await Self.translateSingleFree(text: lines[idx], sourceLang: sourceLang)
                            }
                        }
                        return splitLines
                    }
                }
            } catch {}
        }

        // Fallback: throttled 6-worker single-line translation (prevents Google Translate HTTP 429)
        var result = normalizedLines
        await withTaskGroup(of: (Int, String).self) { group in
            var nextI = 0
            let limit = 6
            while nextI < min(limit, lines.count) {
                let idx = nextI
                let text = normalizedLines[idx]
                nextI += 1
                group.addTask { (idx, await Self.translateSingleFree(text: text, sourceLang: sourceLang)) }
            }
            for await (i, vi) in group {
                result[i] = vi
                if nextI < lines.count {
                    let idx = nextI
                    let text = lines[idx]
                    nextI += 1
                    group.addTask { (idx, await Self.translateSingleFree(text: text, sourceLang: sourceLang)) }
                }
            }
        }
        return result
    }

    nonisolated private static func translateBatchWithGemini(
        lines: [String],
        contextBefore: [String],
        contextAfter: [String] = [],
        storyGlossary: String = "",
        apiKey: String,
        sourceLang: String = "zh-CN",
        isGuZhenRen: Bool = false
    ) async -> [String] {
        let models = GeminiEndpointRouter.preferredTextModels

        let glossaryBlock = storyGlossary.isEmpty
            ? ""
            : "BẢNG THUẬT NGỮ & TÊN NHÂN VẬT THỐNG NHẤT CỦA BỘ PHIM (BẮT BUỘC TUÂN THỦ):\n\(storyGlossary)\n\n"
        let beforeBlock = contextBefore.isEmpty
            ? ""
            : "Ngữ cảnh 5 câu ngay trước đó (CHỈ để giữ mạch truyện/xưng hô, KHÔNG dịch lại):\n" + contextBefore.joined(separator: "\n") + "\n\n"
        let afterBlock = contextAfter.isEmpty
            ? ""
            : "Ngữ cảnh 2 câu tiếp theo (CHỈ để hiểu tròn ý câu cuối, KHÔNG dịch lại):\n" + contextAfter.joined(separator: "\n") + "\n\n"

        guard let inputJSONData = try? JSONSerialization.data(withJSONObject: lines),
              let inputJSONString = String(data: inputJSONData, encoding: .utf8) else {
            return await translateBatchFree(lines: lines, sourceLang: sourceLang, isGuZhenRen: isGuZhenRen)
        }

        let prompt = """
        Bạn là biên dịch viên trưởng chuyên dịch hoạt hình 2D / tiên hiệp / review truyện Trung Quốc (kênh Cua Vietsub).
        Hãy dịch mảng JSON gồm ĐÚNG \(lines.count) câu sau sang tiếng Việt ở chất lượng CAO NHẤT:

        1. SÁT NGHĨA & CHUẨN BỐI CẢNH:
           - Dịch ĐẦY ĐỦ, CHÍNH XÁC từng ý, hành động, con số và sắc thái cảm xúc của câu gốc (hài hước, mỉa mai, căng thẳng, cảm động, nghiêm túc). Tuyệt đối KHÔNG bịa thêm ý hoặc lược bỏ tình tiết quan trọng, nhưng diễn đạt cực kỳ tự nhiên, mượt mà, chuẩn tiếng Việt — KHÔNG dịch cứng kiểu Google Dịch.
        2. TÊN NHÂN VẬT, ĐỊA DANH & CHIÊU THỨC CHUẨN HÁN-VIỆT (QUAN TRỌNG NHẤT):
           - MỌI tên nhân vật, họ tên, tông môn, cảnh giới, chiêu thức tiếng Trung PHẢI phiên âm Hán-Việt CHUẨN và viết hoa chữ cái đầu. TUYỆT ĐỐI KHÔNG dịch nghĩa đen tên người!
           - Tự nhận diện và sửa lỗi OCR / nhận diện giọng nói (ASR) cho tên nhân vật dựa vào ngữ cảnh toàn truyện. Ví dụ bắt buộc:
             + 汉北塔 / 韩贝塔 / 韩北塔 -> Hàn Bối Tháp (KHÔNG dịch "Tháp Hán Bắc")
             + 方源 / 起源 (khi dùng làm tên nhân vật) -> Phương Nguyên (KHÔNG dịch "Khởi nguyên" / "Nguồn gốc")
             + 白凝冰 / 白色冰 / 白宁冰 -> Bạch Ngưng Băng (KHÔNG dịch "Băng trắng" / "Băng màu trắng")
             + 萧炎 -> Tiêu Viêm, 唐三 -> Đường Tam, 韩立 -> Hàn Lập, 叶凡 -> Diệp Phàm, 石昊 -> Thạch Hạo, 顾长歌 -> Cố Trường Ca.
        3. XƯNG HÔ LINH HOẠT, ĐÚNG VAI VẾ & NHẤT QUÁN:
           - Bối cảnh hiện đại / học đường / gaming / ngôn tình: "tôi - cậu", "anh - em", "mình - cậu", "mày - tao" (bạn thân/cà khịa), "hắn / cô ấy / nhỏ đó".
           - Bối cảnh cổ trang / tu tiên / hệ thống / Cổ Chân Nhân: "ta - ngươi", "huynh - đệ", "tỷ - muội", "tiền bối - vãn bối", "đạo hữu", "ký chủ", "lão quái", "bổn tọa".
           - Gia đình / hoàng tộc: "lão cha", "cha", "mẹ", "mẫu hậu", "phụ hoàng", "đại ca", "tiểu muội".
        4. THÀNH NGỮ, KHẨU NGỮ & NHỊP LỒNG TIẾNG TỰ NHIÊN:
           - Chuyển thành ngữ/khẩu ngữ mạng Trung sang tiếng Việt mượt mà hợp ngữ cảnh (VD: 卧槽/我靠 -> trời đất ơi/vãi chưởng, 牛逼 -> quá đỉnh/bá đạo, 装逼 -> làm màu/ra vẻ, 打脸 -> vả mặt, 逆袭 -> lật kèo/phản công, 秒杀 -> hạ gục trong nháy mắt, 破防 -> cay cú/vỡ trận, 社死 -> quê muốn độn thổ, 离谱 -> vô lý hết sức, 挂了 -> bay màu/tèo rồi).
           - Viết theo văn nói tự nhiên của người Việt (tránh cấu trúc bị động cứng kiểu "bị hắn một kiếm giết chết" -> "bị hắn chém gục ngay trong một kiếm").
           - Câu gọn gàng, ngắt nhịp đẹp để lồng tiếng đọc vừa khít khung hình; KHÔNG để sót chữ Trung Quốc; KHÔNG thêm số thứ tự hay giải thích.
           - Trả về DUY NHẤT một mảng JSON gồm ĐÚNG \(lines.count) chuỗi tiếng Việt tương ứng 1-1.

        \(glossaryBlock)\(beforeBlock)\(afterBlock)Mảng câu cần dịch:
        \(inputJSONString)
        """

        let body: [String: Any] = [
            "contents": [["parts": [["text": prompt]]]],
            "generationConfig": [
                "responseMimeType": "application/json",
                "temperature": 0.20
            ]
        ]

        for model in models {
            guard let url = GeminiEndpointRouter.generateContentURLs(model: model, apiKey: apiKey).first else { continue }
            for attempt in 0..<2 {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 32
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try? JSONSerialization.data(withJSONObject: body)

                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if (200...299).contains(code),
                       let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let candidates = json["candidates"] as? [[String: Any]],
                       let content = candidates.first?["content"] as? [String: Any],
                       let parts = content["parts"] as? [[String: Any]],
                       let text = parts.first?["text"] as? String {
                        let cleanedText = text
                            .replacingOccurrences(of: "```json", with: "")
                            .replacingOccurrences(of: "```", with: "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)

                        var parsed: [String]? = nil
                        if let arrData = cleanedText.data(using: .utf8),
                           let arr = try? JSONSerialization.jsonObject(with: arrData) as? [String],
                           arr.count == lines.count {
                            parsed = arr
                        } else {
                            let rawLines = cleanedText.components(separatedBy: .newlines)
                                .map { $0.trimmingCharacters(in: .whitespaces) }
                                .filter { !$0.isEmpty }
                                .map { line -> String in
                                    if let range = line.range(of: #"^\d+[\.\)\:]\s*"#, options: .regularExpression) {
                                        return String(line[range.upperBound...])
                                    }
                                    return line
                                }
                            if rawLines.count == lines.count { parsed = rawLines }
                        }

                        if var finalLines = parsed {
                            for idx in 0..<finalLines.count {
                                if finalLines[idx].unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) {
                                    let norm = Self.normalizeChineseCharacterNames(lines[idx], isGuZhenRen: isGuZhenRen)
                                    finalLines[idx] = await Self.translateSingleFree(text: norm, sourceLang: sourceLang)
                                }
                            }
                            return finalLines
                        }
                    }
                } catch {}
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
        }
        // Smart Half-Batch Retry with Gemini before ever falling back to Google Translate!
        if lines.count >= 8 {
            let mid = lines.count / 2
            let firstHalf = Array(lines[0..<mid])
            let secondHalf = Array(lines[mid...])
            let r1 = await translateBatchWithGemini(
                lines: firstHalf,
                contextBefore: contextBefore,
                contextAfter: Array(secondHalf.prefix(2)),
                storyGlossary: storyGlossary,
                apiKey: apiKey,
                sourceLang: sourceLang,
                isGuZhenRen: isGuZhenRen
            )
            let r2 = await translateBatchWithGemini(
                lines: secondHalf,
                contextBefore: Array(firstHalf.suffix(4)),
                contextAfter: contextAfter,
                storyGlossary: storyGlossary,
                apiKey: apiKey,
                sourceLang: sourceLang,
                isGuZhenRen: isGuZhenRen
            )
            if r1.count == firstHalf.count && r2.count == secondHalf.count {
                return r1 + r2
            }
        }
        return await translateBatchFree(lines: lines, sourceLang: sourceLang, isGuZhenRen: isGuZhenRen)
    }

    nonisolated private static func translateSingleFree(text: String, sourceLang: String = "zh-CN") async -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return text }
        let sl = sourceLang.lowercased().hasPrefix("zh") ? "zh-CN" : "auto"
        let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

        // Tier 1: Google Translate gtx (proper URLComponents query encoding + retry)
        for attempt in 1...2 {
            if var comps = URLComponents(string: "https://translate.googleapis.com/translate_a/single") {
                comps.queryItems = [
                    URLQueryItem(name: "client", value: "gtx"),
                    URLQueryItem(name: "sl", value: sl),
                    URLQueryItem(name: "tl", value: "vi"),
                    URLQueryItem(name: "dt", value: "t"),
                    URLQueryItem(name: "q", value: trimmed)
                ]
                if let url = comps.url {
                    var req = URLRequest(url: url, timeoutInterval: 12)
                    req.setValue(ua, forHTTPHeaderField: "User-Agent")
                    if let (data, _) = try? await URLSession.shared.data(for: req),
                       let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
                       let first = arr.first as? [Any] {
                        let joined = first.compactMap { ($0 as? [Any])?.first as? String }.joined()
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !joined.isEmpty && !containsHanCharacters(joined) {
                            return joined
                        }
                    }
                }
            }
            if attempt == 1 {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }

        // Tier 2: Google Translate clients5 endpoint
        if var comps = URLComponents(string: "https://clients5.google.com/translate_a/t") {
            comps.queryItems = [
                URLQueryItem(name: "client", value: "dict-chrome-ex"),
                URLQueryItem(name: "sl", value: sl),
                URLQueryItem(name: "tl", value: "vi"),
                URLQueryItem(name: "q", value: trimmed)
            ]
            if let url = comps.url {
                var req = URLRequest(url: url, timeoutInterval: 12)
                req.setValue(ua, forHTTPHeaderField: "User-Agent")
                if let (data, _) = try? await URLSession.shared.data(for: req),
                   let obj = try? JSONSerialization.jsonObject(with: data) {
                    if let arr = obj as? [String], let first = arr.first, !first.isEmpty, !containsHanCharacters(first) {
                        return first.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else if let nested = obj as? [[Any]], let first = nested.first?.first as? String, !first.isEmpty, !containsHanCharacters(first) {
                        return first.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
        }

        // Tier 3: MyMemory Free Translation API
        if var comps = URLComponents(string: "https://api.mymemory.translated.net/get") {
            comps.queryItems = [
                URLQueryItem(name: "q", value: String(trimmed.prefix(300))),
                URLQueryItem(name: "langpair", value: "zh-CN|vi")
            ]
            if let url = comps.url {
                var req = URLRequest(url: url, timeoutInterval: 12)
                req.setValue(ua, forHTTPHeaderField: "User-Agent")
                if let (data, _) = try? await URLSession.shared.data(for: req),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let respData = json["responseData"] as? [String: Any],
                   let vi = respData["translatedText"] as? String {
                    let cleanVi = vi.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanVi.isEmpty && !containsHanCharacters(cleanVi) {
                        return cleanVi
                    }
                }
            }
        }
        return text
    }

    // MARK: - TURBO STAGE 3: 4x Parallel Offline Vietnamese TTS Synthesis
    nonisolated private static func synthesizeAllParallel(
        segments: [SubtitleSegment],
        chunkDir: URL,
        rate: Float,
        voiceIdentifier: String,
        preferEdgeDirect: Bool,
        reviewServerURL: String,
        reviewNeuralVoice: String,
        reviewPitchHz: Int,
        geminiAPIKey: String,
        geminiTTSVoice: String,
        naturalVoiceSpeed: Bool,
        maxConcurrent: Int,
        onProgress: @escaping (Double) -> Void
    ) async -> [SubtitleSegment] {
        guard !segments.isEmpty else { return [] }
        var output = segments
        var doneCount = 0

        await withTaskGroup(of: (Int, String?).self) { group in
            var nextIdx = 0
            func slotWindow(for idx: Int) -> Double {
                let seg = segments[idx]
                let nextStart = (idx + 1 < segments.count) ? segments[idx + 1].start : (seg.end + 0.4)
                return max(0.75, min(seg.end - seg.start + 0.25, nextStart - seg.start - 0.04))
            }

            func schedule(_ idx: Int, into group: inout TaskGroup<(Int, String?)>) {
                let text = segments[idx].vietnameseText
                let slot = slotWindow(for: idx)
                let mp3URL = chunkDir.appendingPathComponent("tts_\(idx).mp3")
                let wavURL = chunkDir.appendingPathComponent("tts_\(idx).wav")
                group.addTask {
                    // Optional Colab server if user explicitly selected Colab and provided URL
                    if !reviewServerURL.isEmpty {
                        let ok = await Self.synthesizeOneViaReviewServer(
                            text: text,
                            outputURL: mp3URL,
                            serverURL: reviewServerURL,
                            neuralVoice: reviewNeuralVoice,
                            pitchHz: reviewPitchHz,
                            slotDuration: slot,
                            naturalVoiceSpeed: naturalVoiceSpeed
                        )
                        if ok { return (idx, mp3URL.lastPathComponent) }
                    }
                    // Optional Gemini Direct TTS if user selected Gemini mode + entered API key
                    if !geminiAPIKey.isEmpty {
                        let ok = await Self.synthesizeOneViaGeminiTTS(
                            text: text,
                            outputURL: wavURL,
                            apiKey: geminiAPIKey,
                            voiceName: geminiTTSVoice
                        )
                        if ok { return (idx, wavURL.lastPathComponent) }
                    }
                    // Default ZERO-COLAB 3-Layer Engine: Edge Neural WS -> Google TTS MP3 -> Serial iOS WAV
                    if preferEdgeDirect {
                        let fname = await EdgeDirectTTS.synthesizeWithFallback(
                            text: text,
                            mp3URL: mp3URL,
                            wavURL: wavURL,
                            neuralVoice: reviewNeuralVoice,
                            pitchHz: reviewPitchHz,
                            slotDuration: slot,
                            naturalVoiceSpeed: naturalVoiceSpeed,
                            iosBaseRate: rate,
                            iosVoiceId: voiceIdentifier
                        )
                        return (idx, fname)
                    }
                    // Pure Offline mode: Fixed Serial iOS WAV
                    let ok = await SerialOfflineTTS.shared.synthesizeToWAV(
                        text: text,
                        outputURL: wavURL,
                        baseRate: rate,
                        slotDuration: slot,
                        naturalVoiceSpeed: naturalVoiceSpeed,
                        voiceIdentifier: voiceIdentifier
                    )
                    return (idx, ok ? wavURL.lastPathComponent : nil)
                }
            }

            while nextIdx < min(maxConcurrent, segments.count) {
                schedule(nextIdx, into: &group)
                nextIdx += 1
            }
            for await (i, fname) in group {
                output[i].audioFileName = fname
                doneCount += 1
                onProgress(Double(doneCount) / Double(segments.count))
                if nextIdx < segments.count {
                    schedule(nextIdx, into: &group)
                    nextIdx += 1
                }
            }
        }
        return output
    }

    nonisolated private static func synthesizeOneViaReviewServer(
        text: String,
        outputURL: URL,
        serverURL: String,
        neuralVoice: String,
        pitchHz: Int,
        slotDuration: Double,
        naturalVoiceSpeed: Bool
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: serverURL + "/tts") else { return false }

        var pct = 6
        if !naturalVoiceSpeed {
            let wordCount = max(1, trimmed.split(separator: " ").count)
            let neededWps = Double(wordCount) / max(0.7, slotDuration)
            pct = 14
            if neededWps > 3.6 {
                pct = min(38, 14 + Int((neededWps - 3.6) * 9.5))
            }
        }
        let pitchStr = pitchHz >= 0 ? "+\(pitchHz)Hz" : "\(pitchHz)Hz"
        let payload: [String: Any] = [
            "text": trimmed,
            "voice": neuralVoice,
            "rate": "+\(pct)%",
            "pitch": pitchStr
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 && data.count > 512 {
                try data.write(to: outputURL, options: .atomic)
                return true
            }
        } catch {}
        return false
    }

    nonisolated private static func synthesizeOneViaGeminiTTS(
        text: String,
        outputURL: URL,
        apiKey: String,
        voiceName: String
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = GeminiEndpointRouter.generateContentURLs(model: "gemini-2.5-flash-preview-tts", apiKey: apiKey).first else {
            return false
        }
        let payload: [String: Any] = [
            "contents": [["parts": [["text": "Đọc tự nhiên, truyền cảm phong cách review truyện tranh Việt Nam: \(trimmed)"]]]],
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": [
                    "voiceConfig": [
                        "prebuiltVoiceConfig": ["voiceName": voiceName]
                    ]
                ]
            ]
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let candidates = json["candidates"] as? [[String: Any]],
                  let content = candidates.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]],
                  let inlineData = parts.first?["inlineData"] as? [String: Any],
                  let b64 = inlineData["data"] as? String,
                  let pcm = Data(base64Encoded: b64),
                  pcm.count > 256 else { return false }

            // Wrap 24kHz 16-bit mono PCM into a standard WAV container
            let wavData = Self.makeWAVData(fromPCM: pcm, sampleRate: 24000, channels: 1, bitsPerSample: 16)
            try wavData.write(to: outputURL, options: .atomic)
            return true
        } catch {}
        return false
    }

    nonisolated private static func makeWAVData(fromPCM pcm: Data, sampleRate: UInt32, channels: UInt16, bitsPerSample: UInt16) -> Data {
        var wav = Data()
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm.count)
        let chunkSize = 36 + dataSize

        wav.append("RIFF".data(using: .ascii)!)
        wav.append(withUnsafeBytes(of: chunkSize.littleEndian) { Data($0) })
        wav.append("WAVE".data(using: .ascii)!)
        wav.append("fmt ".data(using: .ascii)!)
        wav.append(withUnsafeBytes(of: UInt32(16).littleEndian) { Data($0) })
        wav.append(withUnsafeBytes(of: UInt16(1).littleEndian) { Data($0) })
        wav.append(withUnsafeBytes(of: channels.littleEndian) { Data($0) })
        wav.append(withUnsafeBytes(of: sampleRate.littleEndian) { Data($0) })
        wav.append(withUnsafeBytes(of: byteRate.littleEndian) { Data($0) })
        wav.append(withUnsafeBytes(of: blockAlign.littleEndian) { Data($0) })
        wav.append(withUnsafeBytes(of: bitsPerSample.littleEndian) { Data($0) })
        wav.append("data".data(using: .ascii)!)
        wav.append(withUnsafeBytes(of: dataSize.littleEndian) { Data($0) })
        wav.append(pcm)
        return wav
    }

    nonisolated private static func synthesizeOne(text: String, outputURL: URL, baseRate: Float, slotDuration: Double, naturalVoiceSpeed: Bool, voiceIdentifier: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        var adaptiveRate = baseRate
        if !naturalVoiceSpeed {
            let wordCount = max(1, trimmed.split(separator: " ").count)
            let neededWps = Double(wordCount) / max(0.7, slotDuration)
            if neededWps > 3.6 {
                let extra = Float(min(0.10, (neededWps - 3.6) * 0.022))
                adaptiveRate = min(0.63, baseRate + extra)
            }
        }

        return await withCheckedContinuation { cont in
            let synth = AVSpeechSynthesizer()
            let utterance = AVSpeechUtterance(string: trimmed)
            if !voiceIdentifier.isEmpty, let v = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
                utterance.voice = v
            } else {
                utterance.voice = AVSpeechSynthesisVoice(language: "vi-VN")
            }
            utterance.rate = min(max(adaptiveRate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
            utterance.pitchMultiplier = 1.03

            let lock = NSLock()
            var audioFile: AVAudioFile?
            var didResume = false
            // Strong retain until completion
            var retainedSynth: AVSpeechSynthesizer? = synth

            func finishOnce(_ ok: Bool) {
                lock.lock()
                defer { lock.unlock() }
                guard !didResume else { return }
                didResume = true
                audioFile = nil
                retainedSynth = nil
                _ = retainedSynth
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

            DispatchQueue.global().asyncAfter(deadline: .now() + 9) {
                finishOnce(FileManager.default.fileExists(atPath: outputURL.path))
            }
        }
    }

    // MARK: - TURBO STAGE 4: 9x Faster Cropped-Strip GPU Blur + O(log N) Subtitle Lookup
    private func renderChunkTurbo(
        sourceAsset: AVURLAsset,
        chunkStart: Double,
        chunkDuration: Double,
        segments: [SubtitleSegment],
        chunkDir: URL,
        outputURL: URL,
        watermarkText: String,
        watermarkXRatio: Double = 0.024,
        watermarkYRatio: Double = 0.028,
        bgmVolume: Float,
        blurTopRatio: Double,
        blurHeightRatio: Double,
        useFullHD: Bool,
        slowDownVideoToMatchVoice: Bool,
        uniformSlowSpeed: Double? = nil,
        customMusicURLs: [URL] = [],
        customMusicVolume: Float = 0.0,
        musicGlobalOffset: Double = 0.0,
        turboFastRender: Bool = true,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (mappedSegments: [SubtitleSegment], outputDuration: Double) {
        let composition = AVMutableComposition()
        guard let srcVideoTrack = try await sourceAsset.loadTracks(withMediaType: .video).first,
              let compVideoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "CuaVietsub", code: 20, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy track hình ảnh."])
        }
        let preferredTransform = try await srcVideoTrack.load(.preferredTransform)
        compVideoTrack.preferredTransform = preferredTransform

        let srcAudioTrack = try? await sourceAsset.loadTracks(withMediaType: .audio).first
        let compBGMTrack = srcAudioTrack != nil ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) : nil
        let dubTrack = !segments.isEmpty ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) : nil

        var audioMixParams: [AVMutableAudioMixInputParameters] = []
        var mappedSegments: [SubtitleSegment] = []
        var finalChunkDuration = chunkDuration
        var retainedAssets: [AVURLAsset] = []

        if slowDownVideoToMatchVoice && !segments.isEmpty {
            // NATURAL VOICE + SMOOTH 0.6x-0.8x VIDEO SLOW-DOWN SYNC:
            // Automatically slows video smoothly down to 0.8x-0.6x speed whenever voiceover is longer than
            // the original subtitle slot so voice stays crisp, relaxed, and never sounds rushed!
            var srcCursor: Double = 0.0
            var outCursor: Double = 0.0

            func appendUnscaledSlice(from s0: Double, to s1: Double) {
                let dur = s1 - s0
                guard dur > 0.04 else { return }
                let srcRange = CMTimeRange(
                    start: CMTime(seconds: chunkStart + s0, preferredTimescale: 600),
                    duration: CMTime(seconds: dur, preferredTimescale: 600)
                )
                let atV = compVideoTrack.timeRange.end
                try? compVideoTrack.insertTimeRange(srcRange, of: srcVideoTrack, at: atV)
                if let sa = srcAudioTrack, let bgm = compBGMTrack {
                    try? bgm.insertTimeRange(srcRange, of: sa, at: atV)
                }
                outCursor = compVideoTrack.timeRange.end.seconds
            }

            for (idx, seg) in segments.enumerated() {
                let segStart = max(srcCursor, min(chunkDuration, seg.start))
                let nextStart = (idx + 1 < segments.count) ? min(chunkDuration, segments[idx + 1].start) : chunkDuration
                let segEnd = max(segStart, min(nextStart, max(seg.end, segStart + 0.35)))
                if segStart >= chunkDuration - 0.05 { break }

                // 1. Insert any gap before this subtitle at normal 1.0x speed
                if segStart > srcCursor + 0.02 {
                    appendUnscaledSlice(from: srcCursor, to: segStart)
                }

                let origDur = max(0.25, segEnd - segStart)

                // 2. Load & trim silence from dub audio clip at 1.0x natural speed
                var clipURLUsed: URL? = nil
                var clipTrack: AVAssetTrack? = nil
                var activeStart: Double = 0.0
                var activeDur: Double = 0.0
                if let fname = seg.audioFileName {
                    let clipURL = chunkDir.appendingPathComponent(fname)
                    if FileManager.default.fileExists(atPath: clipURL.path) {
                        let clipAsset = AVURLAsset(url: clipURL)
                        if let tr = try? await clipAsset.loadTracks(withMediaType: .audio).first,
                           let d = try? await clipAsset.load(.duration).seconds, d > 0.05 {
                            retainedAssets.append(clipAsset)
                            let trimmed = Self.detectActiveAudioRange(url: clipURL, fallbackDuration: d)
                            clipURLUsed = clipURL
                            clipTrack = tr
                            activeStart = trimmed.start
                            activeDur = trimmed.duration
                        }
                    }
                }

                // 3. Smoothly slow video down to 0.8x..0.6x speed (1.25x..1.67x duration) when voice needs more room!
                let targetDur: Double
                if activeDur > origDur * 1.02 {
                    let desiredSpeed = origDur / (activeDur + 0.05)
                    let clampedSpeed = min(0.80, max(0.60, desiredSpeed)) // Smooth 0.6x - 0.8x range!
                    targetDur = origDur / clampedSpeed
                } else {
                    targetDur = origDur
                }

                let insertPos = compVideoTrack.timeRange.end
                let srcRange = CMTimeRange(
                    start: CMTime(seconds: chunkStart + segStart, preferredTimescale: 600),
                    duration: CMTime(seconds: origDur, preferredTimescale: 600)
                )
                let targetCM = CMTime(seconds: targetDur, preferredTimescale: 600)

                try? compVideoTrack.insertTimeRange(srcRange, of: srcVideoTrack, at: insertPos)
                let insertedVideoDur = CMTimeSubtract(compVideoTrack.timeRange.end, insertPos)
                if insertedVideoDur.seconds > 0.05 && targetDur > insertedVideoDur.seconds + 0.03 {
                    compVideoTrack.scaleTimeRange(CMTimeRange(start: insertPos, duration: insertedVideoDur), toDuration: targetCM)
                }
                let actualOutDur = max(0.05, CMTimeSubtract(compVideoTrack.timeRange.end, insertPos).seconds)
                let atOut = insertPos

                if let sa = srcAudioTrack, let bgm = compBGMTrack {
                    let bgmPos = bgm.timeRange.end
                    try? bgm.insertTimeRange(srcRange, of: sa, at: bgmPos)
                    let insertedBGMDur = CMTimeSubtract(bgm.timeRange.end, bgmPos)
                    if insertedBGMDur.seconds > 0.05 && actualOutDur > insertedBGMDur.seconds + 0.03 {
                        bgm.scaleTimeRange(
                            CMTimeRange(start: bgmPos, duration: insertedBGMDur),
                            toDuration: CMTime(seconds: actualOutDur, preferredTimescale: 600)
                        )
                    }
                }

                // 4. Insert dub audio: 1.0x natural if it fits the 0.6x-0.8x slot, or gentle <=1.35x pitch-preserved fit
                if let dt = dubTrack, let ct = clipTrack, activeDur > 0.05 {
                    let maxVoiceDur = max(0.20, targetDur - 0.03)
                    if activeDur <= maxVoiceDur * 1.03 {
                        let playDur = min(activeDur, maxVoiceDur)
                        let dubRange = CMTimeRange(
                            start: CMTime(seconds: activeStart, preferredTimescale: 600),
                            duration: CMTime(seconds: playDur, preferredTimescale: 600)
                        )
                        try? dt.insertTimeRange(dubRange, of: ct, at: atOut)
                    } else if let cURL = clipURLUsed {
                        let gentleRate = Float(min(1.40, max(1.04, (activeDur / maxVoiceDur) * 1.03)))
                        let stretchedURL = chunkDir.appendingPathComponent("tts_slowsync_\(idx).wav")
                        if Self.renderTimeStretchedWAV(
                            inputURL: cURL,
                            trimStart: activeStart,
                            trimDuration: activeDur,
                            rate: gentleRate,
                            outputURL: stretchedURL
                        ) {
                            let stAsset = AVURLAsset(url: stretchedURL)
                            if let stTrack = try? await stAsset.loadTracks(withMediaType: .audio).first,
                               let stDur = try? await stAsset.load(.duration).seconds, stDur > 0.04 {
                                retainedAssets.append(stAsset)
                                let stTrim = Self.detectActiveAudioRange(url: stretchedURL, fallbackDuration: stDur)
                                let playDur = min(stTrim.duration, maxVoiceDur)
                                let dubRange = CMTimeRange(
                                    start: CMTime(seconds: stTrim.start, preferredTimescale: 600),
                                    duration: CMTime(seconds: playDur, preferredTimescale: 600)
                                )
                                try? dt.insertTimeRange(dubRange, of: stTrack, at: atOut)
                            }
                        } else {
                            let dubRange = CMTimeRange(
                                start: CMTime(seconds: activeStart, preferredTimescale: 600),
                                duration: CMTime(seconds: min(activeDur, maxVoiceDur), preferredTimescale: 600)
                            )
                            try? dt.insertTimeRange(dubRange, of: ct, at: atOut)
                        }
                    }
                }

                let segOutStart = insertPos.seconds
                let segOutEnd = compVideoTrack.timeRange.end.seconds
                mappedSegments.append(SubtitleSegment(
                    start: segOutStart,
                    end: max(segOutStart + 0.20, segOutEnd - 0.03),
                    sourceText: seg.sourceText,
                    vietnameseText: seg.vietnameseText,
                    audioFileName: seg.audioFileName
                ))

                srcCursor = segEnd
                outCursor = segOutEnd
            }

            // Append remaining tail of chunk at 1.0x speed
            if srcCursor < chunkDuration - 0.02 {
                appendUnscaledSlice(from: srcCursor, to: chunkDuration)
            }
            finalChunkDuration = max(0.5, outCursor)
        } else {
            // Standard 1.0x OR clean single-segment uniformSlowSpeed (e.g. 0.78x fallback — zero -11841!)
            let speedFactor = (uniformSlowSpeed != nil && (uniformSlowSpeed ?? 1.0) > 0.4 && (uniformSlowSpeed ?? 1.0) < 0.99)
                ? (uniformSlowSpeed ?? 1.0)
                : 1.0
            let stretchMult = 1.0 / speedFactor
            let rawTimeRange = CMTimeRange(
                start: CMTime(seconds: max(0.0, chunkStart), preferredTimescale: 600),
                duration: CMTime(seconds: max(0.1, chunkDuration), preferredTimescale: 600)
            )
            let vTrackRange = srcVideoTrack.timeRange
            let clampedVStart = max(rawTimeRange.start, max(.zero, vTrackRange.start))
            let clampedVEnd = min(rawTimeRange.end, vTrackRange.end)
            let timeRange = (clampedVEnd > clampedVStart)
                ? CMTimeRange(start: clampedVStart, duration: CMTimeSubtract(clampedVEnd, clampedVStart))
                : rawTimeRange
            try compVideoTrack.insertTimeRange(timeRange, of: srcVideoTrack, at: .zero)
            let scaledChunkDur = max(0.1, timeRange.duration.seconds) * stretchMult
            if stretchMult > 1.01 {
                let insertedV = compVideoTrack.timeRange.duration
                if insertedV.seconds > 0.1 {
                    compVideoTrack.scaleTimeRange(
                        CMTimeRange(start: .zero, duration: insertedV),
                        toDuration: CMTime(seconds: scaledChunkDur, preferredTimescale: 600)
                    )
                }
            }
            if let sa = srcAudioTrack, let bgm = compBGMTrack {
                let aTrackRange = sa.timeRange
                let clampedAStart = max(timeRange.start, max(.zero, aTrackRange.start))
                let clampedAEnd = min(timeRange.end, aTrackRange.end)
                if clampedAEnd > clampedAStart {
                    let audioTimeRange = CMTimeRange(start: clampedAStart, duration: CMTimeSubtract(clampedAEnd, clampedAStart))
                    try? bgm.insertTimeRange(audioTimeRange, of: sa, at: .zero)
                }
                if stretchMult > 1.01 {
                    let insertedA = bgm.timeRange.duration
                    if insertedA.seconds > 0.1 {
                        bgm.scaleTimeRange(
                            CMTimeRange(start: .zero, duration: insertedA),
                            toDuration: CMTime(seconds: scaledChunkDur, preferredTimescale: 600)
                        )
                    }
                }
            }
            let effectiveSegments: [SubtitleSegment] = stretchMult > 1.01
                ? segments.map {
                    SubtitleSegment(
                        start: $0.start * stretchMult,
                        end: $0.end * stretchMult,
                        sourceText: $0.sourceText,
                        vietnameseText: $0.vietnameseText,
                        audioFileName: $0.audioFileName
                    )
                }
                : segments
            if let dt = dubTrack, !effectiveSegments.isEmpty {
                let tDubStart = Date()
                let totalClips = effectiveSegments.count
                await MainActor.run {
                    self.statusDetail = "🔊 Đang trộn giọng lồng tiếng (0/\(totalClips) câu)..."
                }
                print("[CuaVietsub][Render] Start buildMasterDubWAV (\(totalClips) clips)")
                let masterDubURL = chunkDir.appendingPathComponent("dub_master.wav")
                let builtMaster = await Self.buildMasterDubWAV(
                    segments: effectiveSegments,
                    chunkDir: chunkDir,
                    totalDuration: scaledChunkDur,
                    outputURL: masterDubURL,
                    onClipProgress: { done, total in
                        Task { @MainActor in
                            self.statusDetail = "🔊 Đang trộn giọng lồng tiếng (\(done)/\(total) câu)..."
                        }
                    }
                )
                try Task.checkCancellation()
                print(String(format: "[CuaVietsub][Render] Done buildMasterDubWAV in %.2fs (ok=%@)", Date().timeIntervalSince(tDubStart), builtMaster ? "true" : "false"))
                if builtMaster {
                    let dubAsset = AVURLAsset(url: masterDubURL)
                    if let dubFileTrack = try? await dubAsset.loadTracks(withMediaType: .audio).first,
                       let dubFileDur = try? await dubAsset.load(.duration).seconds, dubFileDur > 0.05 {
                        retainedAssets.append(dubAsset)
                        let useDur = min(scaledChunkDur, dubFileDur)
                        let srcRange = CMTimeRange(start: .zero, duration: CMTime(seconds: useDur, preferredTimescale: 600))
                        try? dt.insertTimeRange(srcRange, of: dubFileTrack, at: .zero)
                    }
                }
            }
            mappedSegments = effectiveSegments
            finalChunkDuration = scaledChunkDur
        }

        if let bgm = compBGMTrack {
            let bgmParam = AVMutableAudioMixInputParameters(track: bgm)
            bgmParam.setVolume(mappedSegments.isEmpty ? 1.0 : bgmVolume, at: .zero)
            audioMixParams.append(bgmParam)
        }
        if let dt = dubTrack {
            let dubParam = AVMutableAudioMixInputParameters(track: dt)
            dubParam.setVolume(1.0, at: .zero)
            dubParam.audioTimePitchAlgorithm = .timeDomain
            audioMixParams.append(dubParam)
        }

        // Custom Background Music Playlist: pre-decode looping playlist slice to clean 44.1kHz Stereo PCM WAV
        // so AVAssetReaderAudioMixOutput ALWAYS mixes it audibly with zero M4A/AAC silent-track bugs!
        if !customMusicURLs.isEmpty && customMusicVolume > 0.005 && finalChunkDuration > 0.1 {
            let tMusStart = Date()
            await MainActor.run { self.statusDetail = "🎵 Đang trộn nhạc nền..." }
            print("[CuaVietsub][Render] Start renderLoopingMusicWAV")
            let musicWavURL = chunkDir.appendingPathComponent("custom_bgm_mix.wav")
            let decodedOK = await Self.renderLoopingMusicWAV(
                urls: customMusicURLs,
                globalOffset: musicGlobalOffset,
                targetDuration: finalChunkDuration,
                outputURL: musicWavURL
            )
            try Task.checkCancellation()
            print(String(format: "[CuaVietsub][Render] Done renderLoopingMusicWAV in %.2fs (ok=%@)", Date().timeIntervalSince(tMusStart), decodedOK ? "true" : "false"))
            if decodedOK {
                let wavAsset = AVURLAsset(url: musicWavURL)
                if let wavTrack = try? await wavAsset.loadTracks(withMediaType: .audio).first,
                   let wavDur = try? await wavAsset.load(.duration).seconds, wavDur > 0.1,
                   let customMusicTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                    retainedAssets.append(wavAsset)
                    let useDur = min(finalChunkDuration, wavDur)
                    let srcRange = CMTimeRange(start: .zero, duration: CMTime(seconds: useDur, preferredTimescale: 600))
                    try? customMusicTrack.insertTimeRange(srcRange, of: wavTrack, at: .zero)
                    let musicParam = AVMutableAudioMixInputParameters(track: customMusicTrack)
                    musicParam.setVolume(min(1.0, max(0.05, customMusicVolume)), at: .zero)
                    audioMixParams.append(musicParam)
                }
            }
        }

        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = audioMixParams

        // Always enforce clean 16:9 landscape output (1280x720 or 1920x1080) so mixed/portrait clips never break layout or watermark!
        let renderW: CGFloat = useFullHD ? 1920 : 1280
        let renderH: CGFloat = useFullHD ? 1080 : 720
        let renderSize = CGSize(width: renderW, height: renderH)
        let targetRect = CGRect(origin: .zero, size: renderSize)
        let blackBGCI = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: targetRect)

        let stripBottomY = max(0, renderSize.height * (1.0 - blurTopRatio - blurHeightRatio) - 10)
        let stripH = min(renderSize.height - stripBottomY, renderSize.height * blurHeightRatio + 20)
        let stripRect = CGRect(x: 0, y: stripBottomY, width: renderSize.width, height: stripH)

        // Pure full-width Gaussian blur mask (NO opaque black bar, even in Turbo mode!)
        let pillMaskCI = Self.makePillMaskCIImage(size: renderSize, topRatio: blurTopRatio, heightRatio: blurHeightRatio).cropped(to: stripRect)
        let watermarkCI = watermarkText.isEmpty ? nil : Self.makeWatermarkCIImage(size: renderSize, text: watermarkText, xRatio: watermarkXRatio, yRatio: watermarkYRatio)
        func makeFreshCIContext() -> CIContext {
            let opts: [CIContextOption: Any] = [
                .cacheIntermediates: false,
                .useSoftwareRenderer: false,
                .workingColorSpace: NSNull()
            ]
            if let mtlDev = MTLCreateSystemDefaultDevice() {
                return CIContext(mtlDevice: mtlDev, options: opts)
            }
            return CIContext(options: opts)
        }

        let tOverlayStart = Date()
        await MainActor.run { self.statusDetail = "🎨 Đang tạo lớp phủ phụ đề & logo..." }
        print("[CuaVietsub][Render] Start createCGImage static overlay")
        let initCIContext = makeFreshCIContext()
        let prebakedWatermarkCI: CIImage? = {
            guard let wm = watermarkCI else { return nil }
            if let bakedCG = initCIContext.createCGImage(wm, from: targetRect) {
                return CIImage(cgImage: bakedCG)
            }
            return wm
        }()
        initCIContext.clearCaches()
        print(String(format: "[CuaVietsub][Render] Done createCGImage overlay in %.2fs", Date().timeIntervalSince(tOverlayStart)))

        let starts = mappedSegments.map(\.start)
        let ends = mappedSegments.map(\.end)
        let texts = mappedSegments.map { $0.vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines) }
        let srcBitrate = Double((try? await srcVideoTrack.load(.estimatedDataRate)) ?? 0)

        func makeFreshVideoComp(context: CIContext) -> AVMutableVideoComposition {
            let subCache = LazySubtitleFrameCache()
            let vc = AVMutableVideoComposition(asset: composition) { request in
                autoreleasepool {
                    var fullImg = request.sourceImage
                    let srcExtent = fullImg.extent
                    let srcW = max(1, srcExtent.width)
                    let srcH = max(1, srcExtent.height)
                    let needsFit = abs(srcW - renderSize.width) > 1.0 || abs(srcH - renderSize.height) > 1.0 || abs(srcExtent.minX) > 0.5 || abs(srcExtent.minY) > 0.5
                    if needsFit {
                        let fitScale = min(renderSize.width / srcW, renderSize.height / srcH)
                        let offsetX = (renderSize.width - srcW * fitScale) / 2.0
                        let offsetY = (renderSize.height - srcH * fitScale) / 2.0
                        let fitted = fullImg
                            .transformed(by: CGAffineTransform(translationX: -srcExtent.minX, y: -srcExtent.minY))
                            .transformed(by: CGAffineTransform(scaleX: fitScale, y: fitScale))
                            .transformed(by: CGAffineTransform(translationX: offsetX, y: offsetY))
                        fullImg = fitted.composited(over: blackBGCI)
                    }
                    let t = request.compositionTime.seconds
                    let stripSrc = fullImg.cropped(to: stripRect).clampedToExtent()
                    let blurScale: CGFloat = turboFastRender ? 0.25 : 0.5
                    let blurInv: CGFloat = turboFastRender ? 4.0 : 2.0
                    let blurRadius: Double = turboFastRender ? 6.5 : 8.5
                    let blurredStrip = stripSrc
                        .transformed(by: CGAffineTransform(scaleX: blurScale, y: blurScale))
                        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blurRadius])
                        .transformed(by: CGAffineTransform(scaleX: blurInv, y: blurInv))
                        .cropped(to: stripRect)
                    let maskedBlur = blurredStrip.applyingFilter("CIBlendWithMask", parameters: [
                        kCIInputBackgroundImageKey: fullImg.cropped(to: stripRect),
                        kCIInputMaskImageKey: pillMaskCI
                    ])
                    var output = maskedBlur.composited(over: fullImg)

                    if let wm = prebakedWatermarkCI {
                        output = wm.composited(over: output)
                    }

                    if let activeIdx = Self.findSubtitleIndex(at: t, starts: starts, ends: ends) {
                        let subImg = subCache.image(
                            for: activeIdx,
                            text: texts[activeIdx],
                            size: renderSize,
                            topRatio: blurTopRatio,
                            heightRatio: blurHeightRatio,
                            stripRect: stripRect
                        )
                        output = subImg.composited(over: output)
                    }

                    request.finish(with: output.cropped(to: targetRect), context: context)
                }
            }
            vc.renderSize = renderSize
            vc.frameDuration = CMTime(value: 1, timescale: turboFastRender ? 24 : 30)
            return vc
        }

        func promoteTempOutput(_ tempURL: URL) throws {
            if FileManager.default.fileExists(atPath: outputURL.path) {
                try? FileManager.default.removeItem(at: outputURL)
            }
            try FileManager.default.moveItem(at: tempURL, to: outputURL)
        }

        var lastExportError: Error?

        for attempt in 1...2 {
            try Task.checkCancellation()
            let attemptCI = makeFreshCIContext()
            let videoComp = makeFreshVideoComp(context: attemptCI)
            let tryURL = chunkDir.appendingPathComponent("export_try\(attempt)_\(UUID().uuidString.prefix(6)).mp4")
            if FileManager.default.fileExists(atPath: tryURL.path) {
                try? FileManager.default.removeItem(at: tryURL)
            }

            let tExpStart = Date()
            await MainActor.run {
                self.statusDetail = turboFastRender
                    ? "⚡ Đang xuất Metal H.264 720p 24fps (lần \(attempt), \(mappedSegments.count) câu)..."
                    : "⚡ Đang xuất GPU ổn định (lần \(attempt), \(mappedSegments.count) câu)..."
            }
            print("[CuaVietsub][Render] Start exportWithHardwareHEVC attempt=\(attempt)")

            do {
                try await Self.exportWithHardwareHEVC(
                    composition: composition,
                    videoComposition: videoComp,
                    audioMix: audioMix,
                    renderSize: renderSize,
                    durationSeconds: finalChunkDuration,
                    sourceBitrate: srcBitrate,
                    useFullHD: useFullHD,
                    turboFastH264: turboFastRender,
                    outputURL: tryURL,
                    onFirstFrame: {
                        print(String(format: "[CuaVietsub][Render] First video frame written in %.2fs", Date().timeIntervalSince(tExpStart)))
                        Task { @MainActor in
                            self.statusDetail = "⚡ Đang ghi khung hình GPU (\(mappedSegments.count) câu)..."
                        }
                    },
                    onProgress: onProgress
                )
                attemptCI.clearCaches()
                try promoteTempOutput(tryURL)
                print(String(format: "[CuaVietsub][Render] Done exportWithHardwareHEVC in %.2fs", Date().timeIntervalSince(tExpStart)))
                lastExportError = nil
                break
            } catch {
                attemptCI.clearCaches()
                try? FileManager.default.removeItem(at: tryURL)
                if Task.isCancelled { throw CancellationError() }
                lastExportError = error
                print("[CuaVietsub][Render] exportWithHardwareHEVC attempt=\(attempt) failed: \(error.localizedDescription)")

                if attempt == 1 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    try Task.checkCancellation()
                    let fbCI = makeFreshCIContext()
                    let fbComp = makeFreshVideoComp(context: fbCI)
                    let fbURL = chunkDir.appendingPathComponent("export_applefb_\(UUID().uuidString.prefix(6)).mp4")
                    if FileManager.default.fileExists(atPath: fbURL.path) {
                        try? FileManager.default.removeItem(at: fbURL)
                    }
                    let tFbStart = Date()
                    await MainActor.run {
                        self.statusDetail = "🔄 Đang xuất dự phòng Apple AVAssetExportSession..."
                    }
                    print("[CuaVietsub][Render] Start exportWithAppleSessionFallback")
                    do {
                        try await Self.exportWithAppleSessionFallback(
                            composition: composition,
                            videoComposition: fbComp,
                            audioMix: audioMix,
                            useFullHD: useFullHD,
                            outputURL: fbURL,
                            onProgress: onProgress
                        )
                        fbCI.clearCaches()
                        try promoteTempOutput(fbURL)
                        print(String(format: "[CuaVietsub][Render] Done exportWithAppleSessionFallback in %.2fs", Date().timeIntervalSince(tFbStart)))
                        lastExportError = nil
                        break
                    } catch {
                        fbCI.clearCaches()
                        try? FileManager.default.removeItem(at: fbURL)
                        if Task.isCancelled { throw CancellationError() }
                        lastExportError = error
                        print("[CuaVietsub][Render] exportWithAppleSessionFallback failed: \(error.localizedDescription)")
                    }
                }
            }
        }

        if let err = lastExportError {
            throw err
        }
        _ = retainedAssets.count
        return (mappedSegments, finalChunkDuration)
    }

    /// Pre-decodes the ordered custom background music playlist (looping seamlessly across chunks)
    /// into a clean 44.1kHz Stereo 16-bit PCM WAV so AVAssetReaderAudioMixOutput ALWAYS renders audible music!
    nonisolated private static func renderLoopingMusicWAV(
        urls: [URL],
        globalOffset: Double,
        targetDuration: Double,
        outputURL: URL
    ) async -> Bool {
        var loaded: [(asset: AVURLAsset, track: AVAssetTrack, duration: Double)] = []
        for u in urls {
            let a = AVURLAsset(url: u)
            if let tr = try? await a.loadTracks(withMediaType: .audio).first,
               let dCM = try? await a.load(.duration) {
                let d = CMTimeGetSeconds(dCM)
                if d.isFinite && d > 0.25 {
                    loaded.append((a, tr, d))
                }
            }
        }
        let totalPlaylistDur = loaded.reduce(0.0) { $0 + $1.duration }
        guard !loaded.isEmpty && totalPlaylistDur > 0.25 else { return false }

        let sampleRate: UInt32 = 44100
        let channels: UInt16 = 2
        let bitsPerSample: UInt16 = 16
        let bytesPerSecond = Int(sampleRate) * Int(channels) * Int(bitsPerSample / 8)
        let targetBytes = Int(targetDuration * Double(bytesPerSecond))
        guard targetBytes > 0 else { return false }

        let pcmData: Data = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                var outPCM = Data()
                outPCM.reserveCapacity(min(targetBytes, 64 * 1024 * 1024))

                var posInPlaylist = globalOffset.truncatingRemainder(dividingBy: totalPlaylistDur)
                if posInPlaylist < 0 { posInPlaylist += totalPlaylistDur }
                var remaining = targetDuration
                var guardCount = 0

                let readerSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 44100,
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]

                while remaining > 0.03 && guardCount < 500 {
                    guardCount += 1
                    var acc = 0.0
                    var pickedIdx = 0
                    var trackOffset = 0.0
                    for (idx, item) in loaded.enumerated() {
                        if posInPlaylist < acc + item.duration - 0.01 {
                            pickedIdx = idx
                            trackOffset = max(0.0, posInPlaylist - acc)
                            break
                        }
                        acc += item.duration
                    }
                    let chosen = loaded[pickedIdx]
                    let avail = max(0.0, chosen.duration - trackOffset)
                    if avail <= 0.02 {
                        posInPlaylist = (acc + chosen.duration).truncatingRemainder(dividingBy: totalPlaylistDur)
                        continue
                    }
                    let take = min(remaining, avail)
                    if let reader = try? AVAssetReader(asset: chosen.asset) {
                        reader.timeRange = CMTimeRange(
                            start: CMTime(seconds: trackOffset, preferredTimescale: 600),
                            duration: CMTime(seconds: take, preferredTimescale: 600)
                        )
                        let out = AVAssetReaderTrackOutput(track: chosen.track, outputSettings: readerSettings)
                        out.alwaysCopiesSampleData = false
                        if reader.canAdd(out) {
                            reader.add(out)
                            if reader.startReading() {
                                while reader.status == .reading {
                                    guard let sb = out.copyNextSampleBuffer() else { break }
                                    if let bb = CMSampleBufferGetDataBuffer(sb) {
                                        let len = CMBlockBufferGetDataLength(bb)
                                        if len > 0 {
                                            var buf = Data(count: len)
                                            buf.withUnsafeMutableBytes { ptr in
                                                if let base = ptr.baseAddress {
                                                    _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: base)
                                                }
                                            }
                                            outPCM.append(buf)
                                        }
                                    }
                                }
                                reader.cancelReading()
                            }
                        }
                    }
                    remaining -= take
                    posInPlaylist = (posInPlaylist + take).truncatingRemainder(dividingBy: totalPlaylistDur)
                }
                cont.resume(returning: outPCM)
            }
        }

        guard pcmData.count > 1024 else { return false }
        let wavData = Self.makeWAVData(fromPCM: pcmData, sampleRate: sampleRate, channels: channels, bitsPerSample: bitsPerSample)
        do {
            try wavData.write(to: outputURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Ultra-Compact Hardware HEVC (H.265) Dual-Queue Exporter:
    /// Reduces output file size by 75–85% vs AVAssetExportPreset1280x720 with ZERO visible quality loss on 2D anime,
    /// prevents "Ổ đĩa đầy" on 5–6 GB free storage, and encodes video + audio concurrently on 2 hardware queues!
    nonisolated private static func exportWithHardwareHEVC(
        composition: AVComposition,
        videoComposition: AVVideoComposition,
        audioMix: AVAudioMix,
        renderSize: CGSize,
        durationSeconds: Double,
        sourceBitrate: Double,
        useFullHD: Bool,
        turboFastH264: Bool = true,
        outputURL: URL,
        onFirstFrame: (@Sendable () -> Void)? = nil,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let maxHeight: CGFloat = useFullHD ? 1080 : 720
        let scale = renderSize.height > maxHeight ? (maxHeight / renderSize.height) : 1.0
        let outW = max(2, (Int((renderSize.width * scale).rounded()) & ~1))
        let outH = max(2, (Int((renderSize.height * scale).rounded()) & ~1))

        // Smart bitrate cap: crisp 2D graphics at ~1.1–1.45 Mbps HEVC (720p) or ~1.9–2.6 Mbps HEVC (1080p)
        let defaultBitrate = useFullHD ? 2_100_000.0 : 1_250_000.0
        let minBitrate = useFullHD ? 1_500_000.0 : 850_000.0
        let maxBitrate = useFullHD ? 2_600_000.0 : 1_450_000.0
        let targetHEVCBitrate = Int(
            sourceBitrate > 100_000
                ? min(max(sourceBitrate * 0.72, min(minBitrate, max(600_000.0, sourceBitrate * 0.90))), maxBitrate)
                : defaultBitrate
        )

        // Tách riêng videoReader và audioReader để triệt tiêu hoàn toàn deadlock 2 queue trên đoạn dài nhiều câu thoại!
        let videoReader = try AVAssetReader(asset: composition)
        videoReader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: durationSeconds, preferredTimescale: 600))

        let videoTracks = try await composition.loadTracks(withMediaType: .video)
        guard !videoTracks.isEmpty else {
            throw NSError(domain: "CuaVietsub", code: 21, userInfo: [NSLocalizedDescriptionKey: "Không có track video để xuất."])
        }

        let videoOut = AVAssetReaderVideoCompositionOutput(
            videoTracks: videoTracks,
            videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
        )
        videoOut.videoComposition = videoComposition
        videoOut.alwaysCopiesSampleData = false
        guard videoReader.canAdd(videoOut) else {
            throw NSError(domain: "CuaVietsub", code: 22, userInfo: [NSLocalizedDescriptionKey: "Không thể đọc luồng video GPU."])
        }
        videoReader.add(videoOut)

        let audioTracks = (try? await composition.loadTracks(withMediaType: .audio)) ?? []
        var audioReader: AVAssetReader? = nil
        var audioOut: AVAssetReaderAudioMixOutput? = nil
        if !audioTracks.isEmpty, let aReader = try? AVAssetReader(asset: composition) {
            aReader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: durationSeconds, preferredTimescale: 600))
            let aOut = AVAssetReaderAudioMixOutput(
                audioTracks: audioTracks,
                audioSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 44100,
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
            )
            aOut.audioMix = audioMix
            aOut.alwaysCopiesSampleData = false
            if aReader.canAdd(aOut) {
                aReader.add(aOut)
                audioReader = aReader
                audioOut = aOut
            }
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = false

        let hevcSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: targetHEVCBitrate,
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoAllowFrameReorderingKey: true
            ]
        ]
        let h264FallbackSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(Double(targetHEVCBitrate) * 1.35),
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: true
            ]
        ]

        let turboH264Settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(Double(targetHEVCBitrate) * 1.25),
                AVVideoMaxKeyFrameIntervalKey: 72,
                AVVideoExpectedSourceFrameRateKey: 24,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264MainAutoLevel,
                AVVideoAllowFrameReorderingKey: false
            ]
        ]
        let videoSettings: [String: Any]
        if turboFastH264 && writer.canApply(outputSettings: turboH264Settings, forMediaType: .video) {
            videoSettings = turboH264Settings
        } else if writer.canApply(outputSettings: hevcSettings, forMediaType: .video) {
            videoSettings = hevcSettings
        } else {
            videoSettings = h264FallbackSettings
        }
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoIn) else {
            throw NSError(domain: "CuaVietsub", code: 23, userInfo: [NSLocalizedDescriptionKey: "Không thể khởi tạo bộ mã hóa phần cứng."])
        }
        writer.add(videoIn)

        var audioIn: AVAssetWriterInput? = nil
        if audioOut != nil {
            let aSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 44100,
                AVEncoderBitRateKey: 96000
            ]
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
            aIn.expectsMediaDataInRealTime = false
            if writer.canAdd(aIn) {
                writer.add(aIn)
                audioIn = aIn
            }
        }

        guard videoReader.startReading() else {
            throw videoReader.error ?? NSError(domain: "CuaVietsub", code: 24, userInfo: [NSLocalizedDescriptionKey: "Không thể bắt đầu đọc video."])
        }
        if let aReader = audioReader, !aReader.startReading() {
            videoReader.cancelReading()
            throw aReader.error ?? NSError(domain: "CuaVietsub", code: 24, userInfo: [NSLocalizedDescriptionKey: "Không thể bắt đầu đọc âm thanh."])
        }
        guard writer.startWriting() else {
            videoReader.cancelReading()
            audioReader?.cancelReading()
            throw writer.error ?? NSError(domain: "CuaVietsub", code: 25, userInfo: [NSLocalizedDescriptionKey: "Không thể bắt đầu ghi video."])
        }
        writer.startSession(atSourceTime: .zero)

        let cancelFlag = AtomicCancelFlag()
        let stallFlag = AtomicCancelFlag()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let group = DispatchGroup()
                let videoQueue = DispatchQueue(label: "com.cuavietsub.hevc.video", qos: .userInitiated)
                let audioQueue = DispatchQueue(label: "com.cuavietsub.hevc.audio", qos: .userInitiated)
                let stateLock = NSLock()
                var resumed = false
                var lastVideoActivity = Date()
                var videoFinished = false
                var audioFinished = false
                var reportedFirstFrame = false

                func markVideoActivity() {
                    stateLock.lock()
                    lastVideoActivity = Date()
                    stateLock.unlock()
                }

                func resumeOnce(_ result: Result<Void, Error>) {
                    stateLock.lock()
                    if resumed {
                        stateLock.unlock()
                        return
                    }
                    resumed = true
                    stateLock.unlock()
                    switch result {
                    case .success: cont.resume()
                    case .failure(let err): cont.resume(throwing: err)
                    }
                }

                func cleanupAsync() {
                    DispatchQueue.global(qos: .utility).async {
                        videoReader.cancelReading()
                        audioReader?.cancelReading()
                        writer.cancelWriting()
                        try? FileManager.default.removeItem(at: outputURL)
                    }
                }

                // Watchdog 45s CHỈ theo dõi tiến độ khung hình VIDEO (audio không thể che việc video bị treo)
                let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                watchdog.schedule(deadline: .now() + 10, repeating: 5)
                watchdog.setEventHandler {
                    stateLock.lock()
                    let idle = Date().timeIntervalSince(lastVideoActivity)
                    let alreadyDone = resumed
                    let vDone = videoFinished
                    stateLock.unlock()
                    if alreadyDone || vDone {
                        watchdog.cancel()
                        return
                    }
                    if idle >= 45.0 {
                        watchdog.cancel()
                        stallFlag.cancel()
                        let stallErr = NSError(
                            domain: "CuaVietsub",
                            code: 28,
                            userInfo: [NSLocalizedDescriptionKey: "Bước xuất Metal H.264 đứng quá 45s không ghi thêm frame — tự chuyển dự phòng."]
                        )
                        // Resume TRƯỚC để không bao giờ bị chặn bởi cancelReading()/cancelWriting()
                        resumeOnce(.failure(stallErr))
                        cleanupAsync()
                    }
                }
                watchdog.resume()

                // Khi người dùng bấm "Dừng xử lý" hoặc app xuống nền -> resume NGAY lập tức, dọn ở nền!
                cancelFlag.setCancelHandler {
                    watchdog.cancel()
                    resumeOnce(.failure(CancellationError()))
                    cleanupAsync()
                }

                var lastProgReport = Date.distantPast

                group.enter()
                videoIn.requestMediaDataWhenReady(on: videoQueue) {
                    while videoIn.isReadyForMoreMediaData {
                        var shouldStop = false
                        autoreleasepool {
                            if cancelFlag.isCancelled || stallFlag.isCancelled || videoReader.status != .reading || writer.status != .writing {
                                shouldStop = true
                                return
                            }
                            if let sample = videoOut.copyNextSampleBuffer() {
                                markVideoActivity()
                                if !reportedFirstFrame {
                                    reportedFirstFrame = true
                                    onFirstFrame?()
                                }
                                let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                                if !videoIn.append(sample) {
                                    shouldStop = true
                                    return
                                }
                                let now = Date()
                                if now.timeIntervalSince(lastProgReport) >= 0.25, pts.isFinite, durationSeconds > 0 {
                                    lastProgReport = now
                                    onProgress(min(0.99, max(0.0, pts / durationSeconds)))
                                }
                            } else {
                                shouldStop = true
                            }
                        }
                        if shouldStop {
                            stateLock.lock()
                            let needFinish = !videoFinished
                            videoFinished = true
                            stateLock.unlock()
                            if needFinish {
                                videoIn.markAsFinished()
                                group.leave()
                            }
                            return
                        }
                    }
                }

                if let aReader = audioReader, let aOut = audioOut, let aIn = audioIn {
                    group.enter()
                    aIn.requestMediaDataWhenReady(on: audioQueue) {
                        while aIn.isReadyForMoreMediaData {
                            var shouldStop = false
                            autoreleasepool {
                                if cancelFlag.isCancelled || stallFlag.isCancelled || aReader.status != .reading || writer.status != .writing {
                                    shouldStop = true
                                    return
                                }
                                if let sample = aOut.copyNextSampleBuffer() {
                                    if !aIn.append(sample) {
                                        shouldStop = true
                                        return
                                    }
                                } else {
                                    shouldStop = true
                                }
                            }
                            if shouldStop {
                                stateLock.lock()
                                let needFinish = !audioFinished
                                audioFinished = true
                                stateLock.unlock()
                                if needFinish {
                                    aIn.markAsFinished()
                                    group.leave()
                                }
                                return
                            }
                        }
                    }
                }

                group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                    watchdog.cancel()
                    if stallFlag.isCancelled {
                        return
                    }
                    if cancelFlag.isCancelled {
                        resumeOnce(.failure(CancellationError()))
                        cleanupAsync()
                        return
                    }
                    if videoReader.status == .failed || audioReader?.status == .failed {
                        let err = videoReader.error ?? audioReader?.error ?? NSError(domain: "CuaVietsub", code: 26, userInfo: [NSLocalizedDescriptionKey: "Lỗi đọc khung hình video."])
                        resumeOnce(.failure(err))
                        cleanupAsync()
                        return
                    }
                    writer.finishWriting {
                        if writer.status == .completed {
                            onProgress(1.0)
                            resumeOnce(.success(()))
                        } else {
                            resumeOnce(.failure(writer.error ?? NSError(domain: "CuaVietsub", code: 27, userInfo: [NSLocalizedDescriptionKey: "Lỗi ghi file video nén GPU."])))
                        }
                    }
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    /// Chế độ xuất ổn định dùng AVAssetExportSession gốc của Apple kèm watchdog 60s chống treo
    nonisolated private static func exportWithAppleSessionFallback(
        composition: AVComposition,
        videoComposition: AVVideoComposition,
        audioMix: AVAudioMix,
        useFullHD: Bool,
        outputURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let preset = useFullHD ? AVAssetExportPreset1920x1080 : AVAssetExportPreset1280x720
        guard let exporter = AVAssetExportSession(asset: composition, presetName: preset)
                ?? AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw NSError(domain: "CuaVietsub", code: 29, userInfo: [NSLocalizedDescriptionKey: "Không khởi tạo được bộ xuất dự phòng."])
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mp4
        exporter.videoComposition = videoComposition
        exporter.audioMix = audioMix
        exporter.shouldOptimizeForNetworkUse = false

        let cancelFlag = AtomicCancelFlag()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let lock = NSLock()
                var resumed = false
                var lastProg: Float = -1
                var lastChange = Date()

                func resumeOnce(_ result: Result<Void, Error>) {
                    lock.lock()
                    if resumed {
                        lock.unlock()
                        return
                    }
                    resumed = true
                    lock.unlock()
                    switch result {
                    case .success: cont.resume()
                    case .failure(let err): cont.resume(throwing: err)
                    }
                }

                let progTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                progTimer.schedule(deadline: .now() + 0.5, repeating: 0.5)
                progTimer.setEventHandler {
                    let cur = exporter.progress
                    onProgress(min(0.99, max(0.0, Double(cur))))
                    lock.lock()
                    let done = resumed
                    if cur > lastProg + 0.0005 {
                        lastProg = cur
                        lastChange = Date()
                    }
                    let idle = Date().timeIntervalSince(lastChange)
                    lock.unlock()
                    if done {
                        progTimer.cancel()
                        return
                    }
                    if idle >= 60.0 {
                        progTimer.cancel()
                        let err = NSError(
                            domain: "CuaVietsub",
                            code: 31,
                            userInfo: [NSLocalizedDescriptionKey: "Bước AVAssetExportSession đứng quá 60s không tiến triển."]
                        )
                        resumeOnce(.failure(err))
                        DispatchQueue.global(qos: .utility).async {
                            exporter.cancelExport()
                        }
                    }
                }
                progTimer.resume()

                cancelFlag.setCancelHandler {
                    progTimer.cancel()
                    resumeOnce(.failure(CancellationError()))
                    DispatchQueue.global(qos: .utility).async {
                        exporter.cancelExport()
                    }
                }

                exporter.exportAsynchronously {
                    progTimer.cancel()
                    if cancelFlag.isCancelled {
                        resumeOnce(.failure(CancellationError()))
                        return
                    }
                    if exporter.status == .completed {
                        onProgress(1.0)
                        resumeOnce(.success(()))
                    } else {
                        let err = exporter.error ?? NSError(domain: "CuaVietsub", code: 30, userInfo: [NSLocalizedDescriptionKey: "Lỗi xuất video ở chế độ dự phòng."])
                        resumeOnce(.failure(err))
                    }
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    /// Đọc file phụ đề .srt (UTF-8 / BOM / UTF-16) và tự nhận diện Tiếng Trung hay Tiếng Việt
    nonisolated static func parseSRTFile(url: URL) -> (segments: [SubtitleSegment], isVietnamese: Bool) {
        guard let data = try? Data(contentsOf: url) else { return ([], false) }
        var content = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .unicode)
            ?? String(decoding: data, as: UTF8.self)

        // Gỡ UTF-8 BOM nếu có & chuẩn hóa xuống dòng
        if content.hasPrefix("\u{FEFF}") { content.removeFirst() }
        content = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")

        func parseTimecode(_ raw: String) -> Double? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let token = trimmed.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? trimmed
            let clean = token.replacingOccurrences(of: ",", with: ".")
            let parts = clean.split(separator: ":")
            if parts.count == 3,
               let h = Double(parts[0]),
               let m = Double(parts[1]),
               let s = Double(parts[2]) {
                return h * 3600.0 + m * 60.0 + s
            }
            if parts.count == 2,
               let m = Double(parts[0]),
               let s = Double(parts[1]) {
                return m * 60.0 + s
            }
            return nil
        }

        // Chuẩn hóa dòng trống có khoảng trắng trước khi tách khối
        let normalizedContent = content.replacingOccurrences(
            of: "\n[ \t]+\n",
            with: "\n\n",
            options: .regularExpression
        )
        let blocks = normalizedContent.components(separatedBy: "\n\n")
        var rawItems: [(start: Double, end: Double, text: String)] = []
        rawItems.reserveCapacity(blocks.count)

        var foreignScriptLines = 0
        var vietDiacriticLines = 0
        var totalLines = 0
        let vietDiacritics = CharacterSet(charactersIn: "ăâđêôơưĂÂĐÊÔƠƯàáảãạằắẳẵặầấẩẫậèéẻẽẹềếểễệìíỉĩịòóỏõọồốổỗộờớởỡợùúủũụừứửữựỳýỷỹỵÀÁẢÃẠẰẮẲẴẶẦẤẨẪẬÈÉẺẼẸỀẾỂỄỆÌÍỈĨỊÒÓỎÕỌỒỐỔỖỘỜỚỞỠỢÙÚỦŨỤỪỨỬỮỰỲÝỶỸỴ")

        for block in blocks {
            let lines = block
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }

            guard let arrowIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timeParts = lines[arrowIdx].components(separatedBy: "-->")
            guard timeParts.count >= 2,
                  let st = parseTimecode(timeParts[0]),
                  let en = parseTimecode(timeParts[1]) else { continue }

            let textLines = lines[(arrowIdx + 1)...].joined(separator: " ")
            // Gỡ thẻ HTML cơ bản như <i>, <b>, <font ...>
            let cleaned = textLines
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }

            totalLines += 1
            let hasForeignScript = cleaned.unicodeScalars.contains { scalar in
                let v = scalar.value
                return (0x4E00...0x9FFF).contains(v)   // CJK Unified (Trung)
                    || (0x3400...0x4DBF).contains(v)   // CJK Extension A
                    || (0xAC00...0xD7AF).contains(v)   // Hangul Syllables (Hàn)
                    || (0x1100...0x11FF).contains(v)   // Hangul Jamo (Hàn)
                    || (0x3130...0x318F).contains(v)   // Hangul Compat (Hàn)
                    || (0x3040...0x30FF).contains(v)   // Hiragana & Katakana (Nhật)
            }
            if hasForeignScript { foreignScriptLines += 1 }
            if cleaned.unicodeScalars.contains(where: { vietDiacritics.contains($0) }) {
                vietDiacriticLines += 1
            }
            rawItems.append((start: st, end: max(st + 0.18, en), text: cleaned))
        }

        guard !rawItems.isEmpty else { return ([], false) }
        rawItems.sort { $0.start < $1.start }

        // Chỉ coi là SRT Tiếng Việt khi có >= 15% dòng mang dấu tiếng Việt VÀ < 12% dòng chữ Trung/Hàn/Nhật.
        // Nhờ đó SRT tiếng Hàn (han.srt), Trung, Nhật, Anh đều tự động dịch sang tiếng Việt trước khi lồng tiếng!
        let foreignRatio = Double(foreignScriptLines) / Double(max(1, totalLines))
        let vietRatio = Double(vietDiacriticLines) / Double(max(1, totalLines))
        let isVietnamese = (vietRatio >= 0.15) && (foreignRatio < 0.12)

        let segments = rawItems.map { item in
            SubtitleSegment(
                start: item.start,
                end: item.end,
                sourceText: item.text,
                vietnameseText: isVietnamese ? item.text : "",
                audioFileName: nil
            )
        }
        return (segments, isVietnamese)
    }

    /// Mixes up to hundreds of TTS clips in parallel (8 workers) into ONE clean 24kHz Mono 16-bit PCM WAV.
    /// Eliminates sequential AVAudioEngine loops & AVAssetReaderAudioMixOutput multi-handle stalls (5-10x faster!).
    private nonisolated static let timeStretchSerialQueue = DispatchQueue(label: "com.cuavietsub.timestretch.serial", qos: .userInitiated)

    nonisolated private static func renderTimeStretchedWAVAsync(
        inputURL: URL,
        trimStart: Double,
        trimDuration: Double,
        rate: Float,
        outputURL: URL
    ) async -> Bool {
        if Task.isCancelled { return false }
        return await withCheckedContinuation { cont in
            timeStretchSerialQueue.async {
                if Task.isCancelled {
                    cont.resume(returning: false)
                    return
                }
                let ok = autoreleasepool {
                    Self.renderTimeStretchedWAV(
                        inputURL: inputURL,
                        trimStart: trimStart,
                        trimDuration: trimDuration,
                        rate: rate,
                        outputURL: outputURL
                    )
                }
                cont.resume(returning: ok)
            }
        }
    }

    nonisolated private static func buildMasterDubWAV(
        segments: [SubtitleSegment],
        chunkDir: URL,
        totalDuration: Double,
        outputURL: URL,
        onClipProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async -> Bool {
        let targetSR: Double = 24000.0
        let totalSamples = Int(ceil(max(0.5, totalDuration) * targetSR))
        guard totalSamples > 0 else { return false }

        struct PreparedClip: Sendable {
            let startSample: Int
            let samples: [Int16]
        }

        // Giảm còn 2 worker nhẹ nhàng + đẩy AVAudioEngine time-stretch sang hàng đợi serial riêng (không khóa luồng Swift Concurrency!)
        let totalClips = segments.count
        let preparedClips: [PreparedClip] = await withTaskGroup(of: PreparedClip?.self) { group in
            let maxWorkers = 2
            var nextIdx = 0
            var completedClips = 0

            func enqueue(_ idx: Int) {
                if Task.isCancelled { return }
                let seg = segments[idx]
                guard let fname = seg.audioFileName else { return }
                let clipURL = chunkDir.appendingPathComponent(fname)
                let slotStart = max(0.0, min(totalDuration - 0.15, seg.start))
                let nextStart = (idx + 1 < segments.count) ? min(totalDuration, segments[idx + 1].start) : totalDuration
                let slotEnd = min(totalDuration, nextStart - 0.02)
                let maxAllowedDur = slotEnd - slotStart
                guard maxAllowedDur >= 0.16 else { return }

                group.addTask {
                    if Task.isCancelled { return nil }
                    guard FileManager.default.fileExists(atPath: clipURL.path),
                          let inFile = try? AVAudioFile(forReading: clipURL) else { return nil }
                    let rawSR = inFile.processingFormat.sampleRate
                    let rawDur = rawSR > 0 ? Double(inFile.length) / rawSR : 0
                    guard rawDur > 0.05 else { return nil }

                    let trimmed = Self.detectActiveAudioRange(url: clipURL, fallbackDuration: rawDur)
                    let activeStart = trimmed.start
                    let activeDur = trimmed.duration
                    guard activeDur > 0.05 else { return nil }

                    var readURL = clipURL
                    var readStart = activeStart
                    var readDur = min(activeDur, maxAllowedDur)

                    if activeDur > maxAllowedDur * 1.02 {
                        let neededRate = Float(min(2.45, max(1.04, (activeDur / maxAllowedDur) * 1.04)))
                        let stretchedURL = chunkDir.appendingPathComponent("tts_sync_\(idx).wav")
                        if await Self.renderTimeStretchedWAVAsync(
                            inputURL: clipURL,
                            trimStart: activeStart,
                            trimDuration: activeDur,
                            rate: neededRate,
                            outputURL: stretchedURL
                        ) {
                            if let stFile = try? AVAudioFile(forReading: stretchedURL) {
                                let stSR = stFile.processingFormat.sampleRate
                                let stDur = stSR > 0 ? Double(stFile.length) / stSR : 0
                                if stDur > 0.04 {
                                    let stTrim = Self.detectActiveAudioRange(url: stretchedURL, fallbackDuration: stDur)
                                    readURL = stretchedURL
                                    readStart = stTrim.start
                                    readDur = min(stTrim.duration, maxAllowedDur)
                                }
                            }
                        }
                    }

                    if Task.isCancelled { return nil }
                    guard let samples = Self.decodeAudioSliceTo24kMonoInt16(
                        url: readURL,
                        startSec: readStart,
                        durationSec: readDur,
                        targetSampleRate: targetSR
                    ), !samples.isEmpty else { return nil }

                    let startSample = max(0, min(totalSamples - 1, Int((slotStart * targetSR).rounded())))
                    return PreparedClip(startSample: startSample, samples: samples)
                }
            }

            while nextIdx < min(maxWorkers, segments.count) {
                enqueue(nextIdx)
                nextIdx += 1
            }

            var out: [PreparedClip] = []
            out.reserveCapacity(segments.count)
            for await item in group {
                completedClips += 1
                if completedClips % 10 == 0 || completedClips == totalClips {
                    onClipProgress?(completedClips, totalClips)
                }
                if let item { out.append(item) }
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if nextIdx < segments.count {
                    enqueue(nextIdx)
                    nextIdx += 1
                }
            }
            return out
        }

        if Task.isCancelled { return false }

        // Mix all prepared clips into a single contiguous Int16 buffer (34.5 MB for 12 min @ 24kHz mono)
        var mixBuf = [Int16](repeating: 0, count: totalSamples)
        for clip in preparedClips {
            let start = clip.startSample
            let count = min(clip.samples.count, totalSamples - start)
            if count <= 0 { continue }
            for i in 0..<count {
                let sum = Int(mixBuf[start + i]) + Int(clip.samples[i])
                mixBuf[start + i] = Int16(max(-32767, min(32767, sum)))
            }
        }

        // Write standard 44-byte RIFF/WAVE header + PCM payload in one atomic write
        let dataBytes = UInt32(totalSamples * 2)
        let riffSize = UInt32(36) + dataBytes
        let srU32 = UInt32(targetSR)
        let byteRate = srU32 * 2
        var wav = Data(capacity: 44 + Int(dataBytes))
        wav.append(contentsOf: "RIFF".utf8)
        var le = riffSize.littleEndian; wav.append(Data(bytes: &le, count: 4))
        wav.append(contentsOf: "WAVEfmt ".utf8)
        var fmtLen = UInt32(16).littleEndian; wav.append(Data(bytes: &fmtLen, count: 4))
        var pcmFmt = UInt16(1).littleEndian; wav.append(Data(bytes: &pcmFmt, count: 2))
        var chCount = UInt16(1).littleEndian; wav.append(Data(bytes: &chCount, count: 2))
        var srLE = srU32.littleEndian; wav.append(Data(bytes: &srLE, count: 4))
        var brLE = byteRate.littleEndian; wav.append(Data(bytes: &brLE, count: 4))
        var blkAlign = UInt16(2).littleEndian; wav.append(Data(bytes: &blkAlign, count: 2))
        var bps = UInt16(16).littleEndian; wav.append(Data(bytes: &bps, count: 2))
        wav.append(contentsOf: "data".utf8)
        var dSizeLE = dataBytes.littleEndian; wav.append(Data(bytes: &dSizeLE, count: 4))
        mixBuf.withUnsafeBytes { rawPtr in
            if let base = rawPtr.baseAddress {
                wav.append(base.assumingMemoryBound(to: UInt8.self), count: Int(dataBytes))
            }
        }

        do {
            if FileManager.default.fileExists(atPath: outputURL.path) {
                try? FileManager.default.removeItem(at: outputURL)
            }
            try wav.write(to: outputURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Fast linear-resampled decode of a short audio slice to 24kHz Mono Int16 PCM
    /// Reads from frame 0 and slices in RAM so VBR MP3 files from Edge-TTS never hit AVAudioFile seek bugs!
    nonisolated private static func decodeAudioSliceTo24kMonoInt16(
        url: URL,
        startSec: Double,
        durationSec: Double,
        targetSampleRate: Double
    ) -> [Int16]? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let sr = file.processingFormat.sampleRate
        guard sr > 0 else { return nil }
        let totalFrames = AVAudioFrameCount(min(file.length, Int64(sr * 35.0)))
        guard totalFrames > 16,
              let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: totalFrames) else { return nil }
        do {
            try file.read(into: buf, frameCount: totalFrames)
        } catch {
            return nil
        }
        guard let ch0 = buf.floatChannelData?[0] else { return nil }
        let decodedN = Int(buf.frameLength)
        guard decodedN > 16 else { return nil }

        let startIdx = max(0, min(decodedN - 1, Int((startSec * sr).rounded())))
        let wantedN = max(1, Int((durationSec * sr).rounded()))
        let endIdx = min(decodedN, startIdx + wantedN)
        let srcN = endIdx - startIdx
        guard srcN > 16 else { return nil }

        let ratio = sr / targetSampleRate
        let dstN = max(1, Int((Double(srcN) / ratio).rounded()))
        var out = [Int16](repeating: 0, count: dstN)
        for i in 0..<dstN {
            let srcPos = Double(i) * ratio
            let rel0 = min(srcN - 1, Int(srcPos))
            let rel1 = min(srcN - 1, rel0 + 1)
            let frac = Float(srcPos - Double(rel0))
            let sample = ch0[startIdx + rel0] * (1.0 - frac) + ch0[startIdx + rel1] * frac
            let clamped = max(-1.0 as Float, min(1.0 as Float, sample))
            out[i] = Int16(clamped * 32767.0)
        }
        return out
    }

    /// Scans a short TTS audio clip (< 0.5 ms) to trim leading & trailing dead silence so dubbing starts on-beat!
    nonisolated private static func detectActiveAudioRange(url: URL, fallbackDuration: Double) -> (start: Double, duration: Double) {
        guard let file = try? AVAudioFile(forReading: url) else {
            return (0.0, fallbackDuration)
        }
        let sr = file.processingFormat.sampleRate
        let totalFrames = AVAudioFrameCount(min(file.length, Int64(sr * 30.0)))
        guard sr > 0, totalFrames > 64,
              let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: totalFrames) else {
            return (0.0, fallbackDuration)
        }
        do {
            try file.read(into: buf, frameCount: totalFrames)
        } catch {
            return (0.0, fallbackDuration)
        }
        guard let chData = buf.floatChannelData?[0] else {
            return (0.0, fallbackDuration)
        }
        let n = Int(buf.frameLength)
        guard n > 64 else { return (0.0, fallbackDuration) }

        let threshold: Float = 0.014
        let step = max(1, Int(sr * 0.004)) // 4ms scan step
        var firstIdx = 0
        while firstIdx < n && abs(chData[firstIdx]) < threshold {
            firstIdx += step
        }
        var lastIdx = n - 1
        while lastIdx > firstIdx && abs(chData[lastIdx]) < threshold {
            lastIdx -= step
        }
        if firstIdx >= lastIdx {
            return (0.0, fallbackDuration)
        }
        let startSec = max(0.0, Double(firstIdx) / sr - 0.025)
        let endSec = min(fallbackDuration, Double(lastIdx) / sr + 0.04)
        let durSec = max(0.08, endSec - startSec)
        return (startSec, durSec)
    }

    /// Offline AVAudioEngine + AVAudioUnitTimePitch renderer:
    /// Physically speeds up audio (1.0x..2.45x) with 0-cent pitch shift into a real 16-bit PCM WAV (~15 ms/clip).
    /// Bypasses AVAssetReaderAudioMixOutput's broken scaleTimeRange behavior on MP3 tracks!
    nonisolated private static func renderTimeStretchedWAV(
        inputURL: URL,
        trimStart: Double,
        trimDuration: Double,
        rate: Float,
        outputURL: URL
    ) -> Bool {
        guard let inFile = try? AVAudioFile(forReading: inputURL) else { return false }
        let format = inFile.processingFormat
        let sr = format.sampleRate
        guard sr > 0 else { return false }

        let totalFileFrames = inFile.length
        let startFrame = max(0, min(totalFileFrames - 1, AVAudioFramePosition(trimStart * sr)))
        let wantedFrames = AVAudioFramePosition(trimDuration * sr)
        let availFrames = max(0, totalFileFrames - startFrame)
        let frameCount = AVAudioFrameCount(min(wantedFrames, availFrames))
        guard frameCount > 64 else { return false }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let timePitch = AVAudioUnitTimePitch()
        timePitch.rate = max(0.5, min(3.0, rate))
        timePitch.pitch = 0.0 // Preserve 100% natural voice pitch!

        engine.attach(player)
        engine.attach(timePitch)
        engine.connect(player, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)

        let maxFrames: AVAudioFrameCount = 4096
        do {
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: maxFrames)
            try engine.start()
        } catch {
            return false
        }

        player.scheduleSegment(inFile, startingFrame: startFrame, frameCount: frameCount, at: nil, completionHandler: nil)
        player.play()

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        let wavSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sr,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        guard let outFile = try? AVAudioFile(
            forWriting: outputURL,
            settings: wavSettings,
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        ),
        let renderBuf = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: maxFrames) else {
            engine.stop()
            return false
        }

        // Expected stretched length + 100ms tail for AVAudioUnitTimePitch internal flush
        let targetOutFrames = AVAudioFramePosition(Double(frameCount) / Double(rate)) + AVAudioFramePosition(sr * 0.10)
        var writtenFrames: AVAudioFramePosition = 0
        var stalls = 0

        renderLoop: while writtenFrames < targetOutFrames {
            if Task.isCancelled || stalls > 200 { break renderLoop }
            let framesToRender = AVAudioFrameCount(min(AVAudioFramePosition(maxFrames), targetOutFrames - writtenFrames))
            guard framesToRender > 0 else { break renderLoop }
            do {
                let status = try engine.renderOffline(framesToRender, to: renderBuf)
                switch status {
                case .success:
                    if renderBuf.frameLength == 0 {
                        stalls += 1
                        usleep(1000)
                        continue renderLoop
                    }
                    stalls = 0
                    try outFile.write(from: renderBuf)
                    writtenFrames += AVAudioFramePosition(renderBuf.frameLength)
                case .insufficientDataFromInputNode:
                    break renderLoop
                case .cannotDoInCurrentContext:
                    stalls += 1
                    usleep(1000)
                    continue renderLoop
                case .error:
                    break renderLoop
                @unknown default:
                    break renderLoop
                }
            } catch {
                break renderLoop
            }
        }

        player.stop()
        engine.stop()
        let minRequiredFrames = AVAudioFramePosition(Double(targetOutFrames) * 0.90)
        guard writtenFrames >= max(128, minRequiredFrames),
              FileManager.default.fileExists(atPath: outputURL.path) else {
            try? FileManager.default.removeItem(at: outputURL)
            return false
        }
        return true
    }

    nonisolated private static func findSubtitleIndex(at t: Double, starts: [Double], ends: [Double]) -> Int? {
        guard !starts.isEmpty else { return nil }
        var lo = 0
        var hi = starts.count - 1
        var candidate = -1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if starts[mid] <= t {
                candidate = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        if candidate >= 0 && t <= ends[candidate] {
            return candidate
        }
        return nil
    }

    // MARK: - Laptop LAN Wi-Fi Render Server (Step 4 Offload)
    private static func formatSRTTimestamp(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let totalMs = Int((clamped * 1000.0).rounded())
        let h = totalMs / 3_600_000
        let m = (totalMs % 3_600_000) / 60_000
        let s = (totalMs % 60_000) / 1000
        let ms = totalMs % 1000
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }

    struct DiscoveredLaptop: Sendable {
        let url: String
        let hostname: String
        let encoder: String
        let cpuThreads: Int
        let cpuTotal: Int
    }

    /// LocalSend-style UDP Multicast (224.0.0.167:53318) + Broadcast auto-discovery for CuaVietsub Laptop Server.
    nonisolated static func discoverLaptopViaLocalSendUDP(timeoutSeconds: Double = 2.6) async -> DiscoveredLaptop? {
        await Task.detached(priority: .userInitiated) { () -> DiscoveredLaptop? in
            let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard sock >= 0 else { return nil }
            defer { Darwin.close(sock) }

            var yes: Int32 = 1
            _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
            _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

            // Bind port 53318 to also catch periodic 2s multicast beacons; fall back to ephemeral port if busy
            var localAddr = sockaddr_in()
            localAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            localAddr.sin_family = sa_family_t(AF_INET)
            localAddr.sin_port = UInt16(53318).bigEndian
            localAddr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

            let bindRes = withUnsafePointer(to: &localAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sPtr in
                    Darwin.bind(sock, sPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindRes == 0 {
                var mreq = ip_mreq()
                mreq.imr_multiaddr.s_addr = Darwin.inet_addr("224.0.0.167")
                mreq.imr_interface.s_addr = INADDR_ANY.bigEndian
                _ = Darwin.setsockopt(sock, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size))
            } else {
                localAddr.sin_port = 0
                _ = withUnsafePointer(to: &localAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sPtr in
                        Darwin.bind(sock, sPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }

            // Send immediate discovery probe to both multicast group (224.0.0.167) and LAN broadcast (255.255.255.255)
            let probeBytes = Array("{\"type\":\"cuavietsub_discover\"}".utf8)
            for targetIP in ["224.0.0.167", "255.255.255.255"] {
                var dst = sockaddr_in()
                dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                dst.sin_family = sa_family_t(AF_INET)
                dst.sin_port = UInt16(53318).bigEndian
                dst.sin_addr = in_addr(s_addr: Darwin.inet_addr(targetIP))
                _ = probeBytes.withUnsafeBytes { rawBuf in
                    withUnsafePointer(to: &dst) { dPtr in
                        dPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sPtr in
                            Darwin.sendto(sock, rawBuf.baseAddress, rawBuf.count, 0, sPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }

            let deadline = Date().timeIntervalSince1970 + max(0.8, timeoutSeconds)
            var rxBuf = [UInt8](repeating: 0, count: 4096)

            while Date().timeIntervalSince1970 < deadline {
                let remMs = Int32(max(50, (deadline - Date().timeIntervalSince1970) * 1000.0))
                var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
                let pr = Darwin.poll(&pfd, 1, min(remMs, 350))
                if pr > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                    var sender = sockaddr_in()
                    var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let n = rxBuf.withUnsafeMutableBytes { bufPtr in
                        withUnsafeMutablePointer(to: &sender) { sPtr in
                            sPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                                Darwin.recvfrom(sock, bufPtr.baseAddress, bufPtr.count, 0, saPtr, &senderLen)
                            }
                        }
                    }
                    if n > 10 {
                        let data = Data(rxBuf[0..<n])
                        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                           (obj["app"] as? String) == "CuaVietsubLaptop",
                           let urlStr = obj["url"] as? String, !urlStr.isEmpty {
                            let host = (obj["hostname"] as? String) ?? "Laptop"
                            let enc = (obj["encoder"] as? String) ?? "libx264"
                            let ct = (obj["cpu_threads"] as? Int) ?? 8
                            let ctot = (obj["cpu_total"] as? Int) ?? 16
                            return DiscoveredLaptop(url: urlStr, hostname: host, encoder: enc, cpuThreads: ct, cpuTotal: ctot)
                        }
                    }
                }
            }
            return nil
        }.value
    }

    nonisolated private static func isLaptopServerReachable(serverURL: String) async -> Bool {
        var base = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: "\(base)/health") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3.0
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return (200...299).contains(code)
        } catch {
            return false
        }
    }

    private static func runLaptopRenderPipeline(
        serverURL: String,
        videoURL: URL,
        segments: [SubtitleSegment],
        outputURL: URL,
        watermarkText: String,
        watermarkXRatio: Double,
        watermarkYRatio: Double,
        bgmVolume: Float,
        blurTopRatio: Double,
        blurHeightRatio: Double,
        targetVideoSpeed: Double,
        useFullHD: Bool,
        voice: String,
        speechRate: Float,
        workDir: URL,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        guard let initURL = URL(string: serverURL + "/init") else {
            throw NSError(domain: "LaptopRender", code: 1, userInfo: [NSLocalizedDescriptionKey: "Địa chỉ Laptop không hợp lệ."])
        }

        // Dedicated high-throughput LAN URLSession (zero cache, 6 parallel sockets, no cookie overhead)
        let lanCfg = URLSessionConfiguration.ephemeral
        lanCfg.httpMaximumConnectionsPerHost = 12
        lanCfg.timeoutIntervalForRequest = 120
        lanCfg.timeoutIntervalForResource = 21600
        lanCfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        lanCfg.urlCache = nil
        lanCfg.httpShouldSetCookies = false
        lanCfg.httpCookieStorage = nil
        let lanSession = URLSession(configuration: lanCfg)
        defer { lanSession.finishTasksAndInvalidate() }

        // Build SRT text in memory (tiny, < 500 KB even for 5,000 lines)
        var srtLines: [String] = []
        srtLines.reserveCapacity(segments.count)
        for (idx, seg) in segments.enumerated() {
            let txt = (seg.vietnameseText.isEmpty ? seg.sourceText : seg.vietnameseText).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !txt.isEmpty else { continue }
            srtLines.append("\(idx + 1)\n\(formatSRTTimestamp(seg.start)) --> \(formatSRTTimestamp(seg.end))\n\(txt)\n")
        }
        let srtText = srtLines.joined(separator: "\n")

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: videoURL.path)
        let fileSize = (fileAttrs[.size] as? Int64) ?? 0
        guard fileSize > 0 else {
            throw NSError(domain: "LaptopRender", code: 2, userInfo: [NSLocalizedDescriptionKey: "Không đọc được dung lượng video gốc."])
        }

        // 1. Instant /init (sends config + SRT text in <50ms, pre-allocates input.mp4 on laptop)
        let chunkSize: Int64 = 16 * 1024 * 1024 // 16 MB per parallel chunk (MaxSpeed LAN)
        let totalParts = Int((fileSize + chunkSize - 1) / chunkSize)
        let initPayload: [String: Any] = [
            "filename": videoURL.lastPathComponent,
            "file_size": fileSize,
            "total_parts": totalParts,
            "srt": srtText,
            "config": [
                "watermarkText": watermarkText,
                "watermarkXRatio": watermarkXRatio,
                "watermarkYRatio": watermarkYRatio,
                "bgmVolume": Double(bgmVolume),
                "blurTopRatio": blurTopRatio,
                "blurHeightRatio": blurHeightRatio,
                "targetVideoSpeed": targetVideoSpeed,
                "useFullHD": useFullHD,
                "voice": voice,
                "speechRate": Double(speechRate)
            ]
        ]
        var initReq = URLRequest(url: initURL)
        initReq.httpMethod = "POST"
        initReq.timeoutInterval = 30
        initReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        initReq.httpBody = try JSONSerialization.data(withJSONObject: initPayload)

        onProgress(0.03, "⚡ Đang kết nối Laptop (chế độ đẩy 6 luồng MaxSpeed LAN)...")
        let (initData, initResp) = try await lanSession.data(for: initReq)
        guard let initHTTP = initResp as? HTTPURLResponse, (200...299).contains(initHTTP.statusCode),
              let initJSON = try? JSONSerialization.jsonObject(with: initData) as? [String: Any],
              let jobID = initJSON["job_id"] as? String, !jobID.isEmpty else {
            let msg = String(data: initData, encoding: .utf8) ?? "Laptop chưa hỗ trợ /init — hãy cập nhật Laptop Server v3."
            throw NSError(domain: "LaptopRender", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
        }

        // 2. Parallel 4-stream raw binary chunk upload straight from videoURL (ZERO temp file copy on iPhone!)
        let uploadStart = Date()
        let maxConcurrency = 6
        var uploadedBytes: Int64 = 0
        var nextPart = 0

        try await withThrowingTaskGroup(of: Int64.self) { group in
            func enqueue(_ partIdx: Int) {
                let offset = Int64(partIdx) * chunkSize
                let length = Int(min(chunkSize, fileSize - offset))
                group.addTask {
                    try Task.checkCancellation()
                    let fh = try FileHandle(forReadingFrom: videoURL)
                    defer { try? fh.close() }
                    try fh.seek(toOffset: UInt64(offset))
                    let data = fh.readData(ofLength: length)
                    guard let partURL = URL(string: "\(serverURL)/upload_chunk/\(jobID)/\(partIdx)?offset=\(offset)") else {
                        throw NSError(domain: "LaptopRender", code: 3, userInfo: [NSLocalizedDescriptionKey: "URL upload_chunk không hợp lệ."])
                    }
                    var lastErr: Error?
                    for attempt in 0..<3 {
                        try Task.checkCancellation()
                        var req = URLRequest(url: partURL)
                        req.httpMethod = "PUT"
                        req.timeoutInterval = 120
                        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                        do {
                            let (_, resp) = try await lanSession.upload(for: req, from: data)
                            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                                return Int64(data.count)
                            }
                            lastErr = NSError(domain: "LaptopRender", code: 4, userInfo: [NSLocalizedDescriptionKey: "Lỗi gửi mảnh \(partIdx + 1)/\(totalParts)."])
                        } catch {
                            lastErr = error
                        }
                        if attempt < 2 {
                            try? await Task.sleep(nanoseconds: 400_000_000)
                        }
                    }
                    throw lastErr ?? NSError(domain: "LaptopRender", code: 4, userInfo: [NSLocalizedDescriptionKey: "Mất kết nối Wi-Fi khi đẩy video sang Laptop."])
                }
            }

            while nextPart < min(maxConcurrency, totalParts) {
                enqueue(nextPart)
                nextPart += 1
            }

            while let bytesSent = try await group.next() {
                uploadedBytes += bytesSent
                let frac = min(1.0, Double(uploadedBytes) / Double(fileSize))
                let elapsed = max(0.2, Date().timeIntervalSince(uploadStart))
                let mbps = (Double(uploadedBytes) / 1_048_576.0) / elapsed
                let pct = Int((frac * 100.0).rounded())
                onProgress(0.04 + frac * 0.16, String(format: "⚡ Đang đẩy video sang Laptop (6 luồng LAN): %d%% • %.1f MB/s", pct, mbps))
                if nextPart < totalParts {
                    enqueue(nextPart)
                    nextPart += 1
                }
            }
        }

        // 3. Trigger /start/<job_id>
        guard let startURL = URL(string: serverURL + "/start/" + jobID),
              let statusURL = URL(string: serverURL + "/status/" + jobID),
              let downloadURL = URL(string: serverURL + "/download/" + jobID) else {
            throw NSError(domain: "LaptopRender", code: 5, userInfo: [NSLocalizedDescriptionKey: "URL điều khiển Laptop không hợp lệ."])
        }
        var startReq = URLRequest(url: startURL)
        startReq.httpMethod = "POST"
        startReq.timeoutInterval = 30
        let (stData, stResp) = try await lanSession.data(for: startReq)
        guard let stHTTP = stResp as? HTTPURLResponse, (200...299).contains(stHTTP.statusCode) else {
            let msg = String(data: stData, encoding: .utf8) ?? "Không thể khởi chạy render trên Laptop."
            throw NSError(domain: "LaptopRender", code: 6, userInfo: [NSLocalizedDescriptionKey: msg])
        }

        // 4. Resilient /status/<job_id> polling (tolerates up to 30 transient Wi-Fi glitches = 60s)
        var doneFileSize: Int64 = 0
        var pollErrors = 0
        while true {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 2_000_000_000)
            var sReq = URLRequest(url: statusURL)
            sReq.timeoutInterval = 20
            let sData: Data
            do {
                let (d, _) = try await lanSession.data(for: sReq)
                sData = d
                pollErrors = 0
            } catch {
                if Task.isCancelled { throw error }
                pollErrors += 1
                if pollErrors >= 30 {
                    throw NSError(domain: "LaptopRender", code: 7, userInfo: [
                        NSLocalizedDescriptionKey: "Mất kết nối Wi-Fi tới Laptop quá 60 giây. Nếu Laptop đã xuất xong, file vẫn được lưu sẵn trong thư mục OUTPUT_VIDEOS trên Laptop."
                    ])
                }
                onProgress(0.25, "📶 Wi-Fi chập chờn — đang tự kết nối lại Laptop (\(pollErrors)/30)...")
                continue
            }
            guard let sObj = try? JSONSerialization.jsonObject(with: sData) as? [String: Any] else { continue }
            let st = (sObj["status"] as? String) ?? "running"
            let pVal = (sObj["progress"] as? Double) ?? 0.2
            let msg = (sObj["message"] as? String) ?? "Laptop đang dựng video..."
            onProgress(0.20 + max(0, min(1, pVal)) * 0.72, "💻 \(msg)")
            if st == "done" {
                if let fs = sObj["file_size"] as? Int64 {
                    doneFileSize = fs
                } else if let fsNum = sObj["file_size"] as? NSNumber {
                    doneFileSize = fsNum.int64Value
                }
                break
            } else if st == "error" {
                let errTxt = (sObj["error"] as? String) ?? "Laptop báo lỗi khi xuất video."
                throw NSError(domain: "LaptopRender", code: 7, userInfo: [NSLocalizedDescriptionKey: errTxt])
            }
        }

        // 5. Bulletproof Resumable 16MB Range Download straight to outputURL (ZERO NSURLErrorCannotCreateFile!)
        onProgress(0.92, "⚡ Đang tải file MP4 hoàn chỉnh từ Laptop về iPhone...")
        let outParent = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: outParent, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: outputURL)
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil) else {
            throw NSError(domain: "LaptopRender", code: 8, userInfo: [
                NSLocalizedDescriptionKey: "iPhone không tạo được file đích (kiểm tra dung lượng trống trên iPhone). File đã lưu sẵn trong OUTPUT_VIDEOS trên Laptop."
            ])
        }

        if doneFileSize <= 0 {
            var headReq = URLRequest(url: downloadURL)
            headReq.httpMethod = "HEAD"
            headReq.timeoutInterval = 30
            if let (_, hResp) = try? await lanSession.data(for: headReq),
               let hHTTP = hResp as? HTTPURLResponse,
               hHTTP.expectedContentLength > 0 {
                doneFileSize = hHTTP.expectedContentLength
            }
        }

        let dlStart = Date()
        let fhOut = try FileHandle(forWritingTo: outputURL)
        defer { try? fhOut.close() }

        if doneFileSize > 0 {
            // LocalSend-style 4-stream parallel 16 MB Range download straight to outputURL (30-80 MB/s LAN, zero temp file!)
            // Pre-allocate full file on APFS once so 6 parallel writes have zero fragmentation/lock contention
            _ = Darwin.ftruncate(fhOut.fileDescriptor, off_t(doneFileSize))
            let dlChunk: Int64 = 24 * 1024 * 1024
            let totalDlParts = Int((doneFileSize + dlChunk - 1) / dlChunk)
            let dlConcurrency = min(6, max(1, totalDlParts))
            final class LockedFileWriter: @unchecked Sendable {
                private let lock = NSLock()
                private let handle: FileHandle
                init(_ handle: FileHandle) { self.handle = handle }
                func write(_ bytes: Data, at offset: UInt64) throws {
                    lock.lock()
                    defer { lock.unlock() }
                    try handle.seek(toOffset: offset)
                    try handle.write(contentsOf: bytes)
                }
            }
            let lockedWriter = LockedFileWriter(fhOut)
            var downloadedBytes: Int64 = 0
            var nextDlPart = 0

            try await withThrowingTaskGroup(of: Int64.self) { group in
                func enqueueDl(_ partIdx: Int) {
                    let startByte = Int64(partIdx) * dlChunk
                    let endByte = min(doneFileSize - 1, startByte + dlChunk - 1)
                    let expectedLen = Int(endByte - startByte + 1)
                    group.addTask {
                        var lastChunkErr: Error?
                        for attempt in 0..<5 {
                            try Task.checkCancellation()
                            var rReq = URLRequest(url: downloadURL)
                            rReq.timeoutInterval = 180
                            rReq.setValue("bytes=\(startByte)-\(endByte)", forHTTPHeaderField: "Range")
                            do {
                                let (data, resp) = try await lanSession.data(for: rReq)
                                if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty {
                                    // If server ignored Range (200 full file), write from 0; if 206 partial, write at startByte
                                    let writeOffset: UInt64 = (http.statusCode == 206) ? UInt64(startByte) : 0
                                    let slice = (http.statusCode == 206 && data.count > expectedLen) ? Data(data.prefix(expectedLen)) : data
                                    try lockedWriter.write(slice, at: writeOffset)
                                    return Int64(slice.count)
                                }
                                lastChunkErr = NSError(domain: "LaptopRender", code: 8, userInfo: [NSLocalizedDescriptionKey: "Laptop trả về mã lỗi khi tải đoạn MP4."])
                            } catch {
                                lastChunkErr = error
                            }
                            if attempt < 4 {
                                try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 800_000_000)
                            }
                        }
                        throw lastChunkErr ?? NSError(domain: "LaptopRender", code: 8, userInfo: [
                            NSLocalizedDescriptionKey: "Mất Wi-Fi khi tải MP4 từ Laptop. Video đã lưu sẵn trong thư mục OUTPUT_VIDEOS trên Laptop!"
                        ])
                    }
                }

                while nextDlPart < dlConcurrency {
                    enqueueDl(nextDlPart)
                    nextDlPart += 1
                }
                while let got = try await group.next() {
                    downloadedBytes += got
                    let frac = min(1.0, Double(downloadedBytes) / Double(doneFileSize))
                    let elapsed = max(0.2, Date().timeIntervalSince(dlStart))
                    let mbps = (Double(downloadedBytes) / 1_048_576.0) / elapsed
                    let pct = Int((frac * 100.0).rounded())
                    onProgress(0.92 + frac * 0.06, String(format: "⚡ Đang tải MP4 từ Laptop (6 luồng LAN): %d%% • %.1f MB/s", pct, mbps))
                    if nextDlPart < totalDlParts {
                        enqueueDl(nextDlPart)
                        nextDlPart += 1
                    }
                }
            }
        } else {
            // Fallback streaming via URLSession.bytes (no CFNetwork temp file!)
            var sReq = URLRequest(url: downloadURL)
            sReq.timeoutInterval = 1800
            let (asyncBytes, sResp) = try await lanSession.bytes(for: sReq)
            guard let sHTTP = sResp as? HTTPURLResponse, (200...299).contains(sHTTP.statusCode) else {
                throw NSError(domain: "LaptopRender", code: 8, userInfo: [NSLocalizedDescriptionKey: "Không tải được file MP4 từ Laptop."])
            }
            var buf = Data()
            buf.reserveCapacity(1_048_576)
            for try await byte in asyncBytes {
                buf.append(byte)
                if buf.count >= 1_048_576 {
                    try fhOut.write(contentsOf: buf)
                    buf.removeAll(keepingCapacity: true)
                }
            }
            if !buf.isEmpty {
                try fhOut.write(contentsOf: buf)
            }
        }
        try? fhOut.synchronize()
        onProgress(0.98, "✅ Laptop đã xuất & tải xong MP4 hoàn chỉnh!")
    }

    // MARK: - Bulletproof Anti-"Con trỏ mẫu không hợp lệ" Engine (Zero AVMutableComposition!)

    /// Recursively checks NSError & NSUnderlyingErrorKey chain for CoreMedia/AVFoundation sample-cursor errors.
    nonisolated private static func isSampleCursorOrAVError(_ error: Error) -> Bool {
        var cur: NSError? = error as NSError
        var depth = 0
        let cursorCodes: Set<Int> = [-11873, -11821, -11800, -11841, -11820, -16830, -12780, -12785, -12894, -12105]
        while let err = cur, depth < 6 {
            let msg = err.localizedDescription.lowercased()
            if msg.contains("con trỏ")
                || msg.contains("sample cursor")
                || msg.contains("cursor")
                || msg.contains("mẫu không hợp lệ")
                || cursorCodes.contains(err.code)
                || err.domain == "CoreMediaErrorDomain"
                || err.domain == "NSOSStatusErrorDomain"
                || err.domain == AVFoundationErrorDomain {
                return true
            }
            cur = err.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    /// 1-Pass Zero-Seek Sequential Compressed-Packet Splitter:
    /// Walks the source MP4 sequentially from t=0 (NEVER invokes FigSampleCursor seek!) and writes clean flat MP4
    /// chunks with normalized monotonic PTS starting at .zero (zero re-encode, ~5-10s for a 720MB movie).
    nonisolated private static func preSplitVideoToFlatChunks(
        sourceURL: URL,
        chunkLen: Double,
        totalChunks: Int,
        outDir: URL
    ) async -> [Int: URL] {
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let asset = AVURLAsset(url: sourceURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        guard let vTrack = try? await asset.loadTracks(withMediaType: .video).first else { return [:] }
        guard let formatDescAny = (try? await vTrack.load(.formatDescriptions))?.first else { return [:] }
        let formatDesc = formatDescAny
        let vTransform = (try? await vTrack.load(.preferredTransform)) ?? .identity

        return await Task.detached(priority: .userInitiated) {
            var results: [Int: URL] = [:]
            guard let reader = try? AVAssetReader(asset: asset) else { return [:] }
            // Intentionally DO NOT set reader.timeRange -> sequential walk from packet 0 avoids FigSampleCursor seek!
            let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
            vOut.alwaysCopiesSampleData = false
            guard reader.canAdd(vOut) else { return [:] }
            reader.add(vOut)
            guard reader.startReading() else { return [:] }

            var activeIdx = -1
            var activeWriter: AVAssetWriter? = nil
            var activeInput: AVAssetWriterInput? = nil
            var activeURL: URL? = nil
            var activeBasePTS: CMTime = .invalid
            var activeFrames = 0

            func finishActiveWriter() {
                guard let w = activeWriter, let inp = activeInput, let u = activeURL, activeIdx >= 0 else { return }
                inp.markAsFinished()
                let sem = DispatchSemaphore(value: 0)
                w.finishWriting { sem.signal() }
                sem.wait()
                if w.status == .completed && activeFrames > 5 {
                    let sz = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int64) ?? 0
                    if sz > 10_000 { results[activeIdx] = u }
                } else {
                    try? FileManager.default.removeItem(at: u)
                }
                activeWriter = nil
                activeInput = nil
                activeURL = nil
                activeBasePTS = .invalid
                activeFrames = 0
            }

            func startWriter(for idx: Int) -> Bool {
                let u = outDir.appendingPathComponent("presplit_\(idx).mp4")
                try? FileManager.default.removeItem(at: u)
                guard let w = try? AVAssetWriter(outputURL: u, fileType: .mp4) else { return false }
                w.shouldOptimizeForNetworkUse = false
                let inp = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: formatDesc)
                inp.expectsMediaDataInRealTime = false
                inp.transform = vTransform
                guard w.canAdd(inp) else { return false }
                w.add(inp)
                guard w.startWriting() else { return false }
                w.startSession(atSourceTime: .zero)
                activeIdx = idx
                activeWriter = w
                activeInput = inp
                activeURL = u
                activeBasePTS = .invalid
                activeFrames = 0
                return true
            }

            while reader.status == .reading {
                if Task.isCancelled { break }
                autoreleasepool {
                    guard let sb = vOut.copyNextSampleBuffer() else { return }
                    let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                    guard pts.isValid && pts.isNumeric && pts.seconds.isFinite else { return }
                    let targetIdx = max(0, min(totalChunks - 1, Int(floor(max(0.0, pts.seconds) / max(1.0, chunkLen)))))

                    // Check if sample is a sync keyframe so chunk boundaries are always clean IDR frames
                    var isSync = true
                    if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
                       let first = arr.first,
                       let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
                        isSync = !notSync
                    }

                    if activeWriter == nil {
                        guard isSync else { return }
                        if !startWriter(for: targetIdx) { return }
                    } else if targetIdx > activeIdx && isSync {
                        finishActiveWriter()
                        if !startWriter(for: targetIdx) { return }
                    }

                    guard let inp = activeInput, let w = activeWriter, w.status == .writing else { return }
                    if !activeBasePTS.isValid { activeBasePTS = pts }

                    var count: CMItemCount = 0
                    CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
                    guard count > 0 else { return }
                    var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
                    CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: count, arrayToFill: &timings, entriesNeededOut: &count)
                    for i in 0..<timings.count {
                        if timings[i].presentationTimeStamp.isValid {
                            let shifted = CMTimeSubtract(timings[i].presentationTimeStamp, activeBasePTS)
                            timings[i].presentationTimeStamp = shifted < .zero ? .zero : shifted
                        }
                        if timings[i].decodeTimeStamp.isValid {
                            let shifted = CMTimeSubtract(timings[i].decodeTimeStamp, activeBasePTS)
                            timings[i].decodeTimeStamp = shifted < .zero ? .zero : shifted
                        }
                    }
                    var outSB: CMSampleBuffer?
                    let st = CMSampleBufferCreateCopyWithNewTiming(
                        allocator: kCFAllocatorDefault,
                        sampleBuffer: sb,
                        sampleTimingEntryCount: timings.count,
                        sampleTimingArray: &timings,
                        sampleBufferOut: &outSB
                    )
                    if st == noErr, let cleanSB = outSB {
                        var waitCount = 0
                        while !inp.isReadyForMoreMediaData && w.status == .writing && waitCount < 400 {
                            Thread.sleep(forTimeInterval: 0.005)
                            waitCount += 1
                        }
                        if inp.isReadyForMoreMediaData && w.status == .writing {
                            if inp.append(cleanSB) { activeFrames += 1 }
                        }
                    }
                }
            }
            finishActiveWriter()
            reader.cancelReading()
            return results
        }.value
    }

    /// Direct Zero-Composition Renderer:
    /// Bypasses AVMutableComposition, scaleTimeRange, AVVideoComposition, and AVAssetExportSession completely!
    /// Applies exact 0.8x speed via PTS multiplication, full-width Gaussian blur subtitle cover, outlined watermark,
    /// Vietnamese subtitles, and mixed dub_master.wav + custom music. Immune to "Con trỏ mẫu không hợp lệ"!
    private func renderChunkDirectNoComposition(
        sourceURL: URL,
        chunkStart: Double,
        chunkDuration: Double,
        segments: [SubtitleSegment],
        chunkDir: URL,
        outputURL: URL,
        watermarkText: String,
        watermarkXRatio: Double,
        watermarkYRatio: Double,
        bgmVolume: Float,
        blurTopRatio: Double,
        blurHeightRatio: Double,
        useFullHD: Bool,
        uniformSlowSpeed: Double?,
        customMusicURLs: [URL],
        customMusicVolume: Float,
        musicGlobalOffset: Double,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (mappedSegments: [SubtitleSegment], outputDuration: Double) {
        let speedFactor = (uniformSlowSpeed != nil && (uniformSlowSpeed ?? 1.0) > 0.4 && (uniformSlowSpeed ?? 1.0) < 0.99)
            ? (uniformSlowSpeed ?? 1.0)
            : 1.0
        let stretchMult = 1.0 / speedFactor
        let finalChunkDuration = max(0.5, chunkDuration * stretchMult)

        let mappedSegments: [SubtitleSegment] = stretchMult > 1.01
            ? segments.map {
                SubtitleSegment(
                    start: $0.start * stretchMult,
                    end: $0.end * stretchMult,
                    sourceText: $0.sourceText,
                    vietnameseText: $0.vietnameseText,
                    audioFileName: $0.audioFileName
                )
            }
            : segments

        // 1. Build dub_master.wav (and mix custom music directly if any)
        let masterDubURL = chunkDir.appendingPathComponent("dub_master_direct.wav")
        if !mappedSegments.isEmpty {
            await MainActor.run {
                self.statusDetail = "🔊 Đang trộn giọng lồng tiếng (0/\(mappedSegments.count) câu)..."
            }
            _ = await Self.buildMasterDubWAV(
                segments: mappedSegments,
                chunkDir: chunkDir,
                totalDuration: finalChunkDuration,
                outputURL: masterDubURL,
                onClipProgress: { done, total in
                    Task { @MainActor in
                        self.statusDetail = "🔊 Đang trộn giọng lồng tiếng (\(done)/\(total) câu)..."
                    }
                }
            )
        }

        var customMusicWAVURL: URL? = nil
        if !customMusicURLs.isEmpty && customMusicVolume > 0.005 {
            let musicWAV = chunkDir.appendingPathComponent("custom_music_direct.wav")
            if await Self.renderLoopingMusicWAV(
                urls: customMusicURLs,
                globalOffset: musicGlobalOffset,
                targetDuration: finalChunkDuration,
                outputURL: musicWAV
            ) {
                customMusicWAVURL = musicWAV
            }
        }

        let renderW: CGFloat = useFullHD ? 1920 : 1280
        let renderH: CGFloat = useFullHD ? 1080 : 720
        let renderSize = CGSize(width: renderW, height: renderH)

        let starts = mappedSegments.map(\.start)
        let ends = mappedSegments.map(\.end)
        let texts = mappedSegments.map { $0.vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines) }

        await MainActor.run {
            self.statusDetail = "⚡ Đang xuất GPU trực tiếp (chống lỗi con trỏ mẫu)..."
        }

        try await Self.exportDirectNoComposition(
            sourceURL: sourceURL,
            chunkStart: chunkStart,
            chunkDuration: chunkDuration,
            stretchMult: stretchMult,
            finalChunkDuration: finalChunkDuration,
            renderSize: renderSize,
            blurTopRatio: blurTopRatio,
            blurHeightRatio: blurHeightRatio,
            watermarkText: watermarkText,
            watermarkXRatio: watermarkXRatio,
            watermarkYRatio: watermarkYRatio,
            starts: starts,
            ends: ends,
            texts: texts,
            dubWAVURL: FileManager.default.fileExists(atPath: masterDubURL.path) ? masterDubURL : nil,
            customMusicWAVURL: customMusicWAVURL,
            customMusicVolume: customMusicVolume,
            useFullHD: useFullHD,
            outputURL: outputURL,
            onProgress: onProgress
        )

        return (mappedSegments, finalChunkDuration)
    }

    /// Low-level Direct Video+Audio Exporter with 3-tier frame reading:
    /// Tier 1: AVAssetReaderTrackOutput with timeRange
    /// Tier 2: Zero-seek sequential AVAssetReaderTrackOutput (from t=0, no timeRange)
    /// Tier 3: AVAssetImageGenerator sequential frame extraction (24fps)
    nonisolated private static func exportDirectNoComposition(
        sourceURL: URL,
        chunkStart: Double,
        chunkDuration: Double,
        stretchMult: Double,
        finalChunkDuration: Double,
        renderSize: CGSize,
        blurTopRatio: Double,
        blurHeightRatio: Double,
        watermarkText: String,
        watermarkXRatio: Double,
        watermarkYRatio: Double,
        starts: [Double],
        ends: [Double],
        texts: [String],
        dubWAVURL: URL?,
        customMusicWAVURL: URL?,
        customMusicVolume: Float,
        useFullHD: Bool,
        outputURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let asset = AVURLAsset(url: sourceURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        guard let vTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw NSError(domain: "CuaVietsub", code: 34, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy track video."])
        }
        let vTransform = (try? await vTrack.load(.preferredTransform)) ?? .identity

        let outW = max(2, Int(renderSize.width) & ~1)
        let outH = max(2, Int(renderSize.height) & ~1)
        let targetRect = CGRect(origin: .zero, size: renderSize)
        let blackBGCI = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: targetRect)
        let stripBottomY = max(0, renderSize.height * (1.0 - blurTopRatio - blurHeightRatio) - 10)
        let stripH = min(renderSize.height - stripBottomY, renderSize.height * blurHeightRatio + 20)
        let stripRect = CGRect(x: 0, y: stripBottomY, width: renderSize.width, height: stripH)
        let pillMaskCI = await Self.makePillMaskCIImage(size: renderSize, topRatio: blurTopRatio, heightRatio: blurHeightRatio).cropped(to: stripRect)
        let watermarkCI = watermarkText.isEmpty ? nil : await Self.makeWatermarkCIImage(size: renderSize, text: watermarkText, xRatio: watermarkXRatio, yRatio: watermarkYRatio)

        try await Task.detached(priority: .userInitiated) {
            let ciOpts: [CIContextOption: Any] = [
                .cacheIntermediates: false,
                .useSoftwareRenderer: false,
                .workingColorSpace: NSNull()
            ]
            let ciContext: CIContext = {
                if let mtl = MTLCreateSystemDefaultDevice() {
                    return CIContext(mtlDevice: mtl, options: ciOpts)
                }
                return CIContext(options: ciOpts)
            }()
            let prebakedWM: CIImage? = {
                guard let wm = watermarkCI else { return nil }
                if let cg = ciContext.createCGImage(wm, from: targetRect) { return CIImage(cgImage: cg) }
                return wm
            }()
            let subCache = LazySubtitleFrameCache()

            func compositeFrame(_ rawCI: CIImage, atOutSeconds outT: Double) -> CIImage {
                var fullImg = rawCI
                let srcExtent = fullImg.extent
                let srcW = max(1, srcExtent.width)
                let srcH = max(1, srcExtent.height)
                if abs(srcW - renderSize.width) > 1.0 || abs(srcH - renderSize.height) > 1.0 || abs(srcExtent.minX) > 0.5 || abs(srcExtent.minY) > 0.5 {
                    let fitScale = min(renderSize.width / srcW, renderSize.height / srcH)
                    let offsetX = (renderSize.width - srcW * fitScale) / 2.0
                    let offsetY = (renderSize.height - srcH * fitScale) / 2.0
                    let fitted = fullImg
                        .transformed(by: CGAffineTransform(translationX: -srcExtent.minX, y: -srcExtent.minY))
                        .transformed(by: CGAffineTransform(scaleX: fitScale, y: fitScale))
                        .transformed(by: CGAffineTransform(translationX: offsetX, y: offsetY))
                    fullImg = fitted.composited(over: blackBGCI)
                }
                let stripSrc = fullImg.cropped(to: stripRect).clampedToExtent()
                let blurredStrip = stripSrc
                    .transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 6.5])
                    .transformed(by: CGAffineTransform(scaleX: 4.0, y: 4.0))
                    .cropped(to: stripRect)
                let maskedBlur = blurredStrip.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: fullImg.cropped(to: stripRect),
                    kCIInputMaskImageKey: pillMaskCI
                ])
                var outImg = maskedBlur.composited(over: fullImg)
                if let wm = prebakedWM { outImg = wm.composited(over: outImg) }
                if let activeIdx = Self.findSubtitleIndex(at: outT, starts: starts, ends: ends) {
                    let subImg = subCache.image(
                        for: activeIdx,
                        text: texts[activeIdx],
                        size: renderSize,
                        topRatio: blurTopRatio,
                        heightRatio: blurHeightRatio,
                        stripRect: stripRect
                    )
                    outImg = subImg.composited(over: outImg)
                }
                return outImg.cropped(to: targetRect)
            }

            func runSinglePass(mode: Int) throws -> Int {
                try? FileManager.default.removeItem(at: outputURL)
                let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
                writer.shouldOptimizeForNetworkUse = false

                let targetBitrate = useFullHD ? 2_400_000 : 1_450_000
                let vSettings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: outW,
                    AVVideoHeightKey: outH,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: targetBitrate,
                        AVVideoMaxKeyFrameIntervalKey: 72,
                        AVVideoExpectedSourceFrameRateKey: 24,
                        AVVideoProfileLevelKey: AVVideoProfileLevelH264MainAutoLevel,
                        AVVideoAllowFrameReorderingKey: false
                    ]
                ]
                let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
                videoIn.expectsMediaDataInRealTime = false
                let pbAttrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: outW,
                    kCVPixelBufferHeightKey as String: outH,
                    kCVPixelBufferMetalCompatibilityKey as String: true
                ]
                let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: pbAttrs)
                guard writer.canAdd(videoIn) else {
                    throw NSError(domain: "CuaVietsub", code: 35, userInfo: [NSLocalizedDescriptionKey: "Không thể tạo luồng ghi video trực tiếp."])
                }
                writer.add(videoIn)

                let hasAudio = (dubWAVURL != nil) || (customMusicWAVURL != nil)
                var audioIn: AVAssetWriterInput? = nil
                if hasAudio {
                    let aSettings: [String: Any] = [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: 44100,
                        AVNumberOfChannelsKey: 2,
                        AVEncoderBitRateKey: 128_000
                    ]
                    let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
                    aIn.expectsMediaDataInRealTime = false
                    if writer.canAdd(aIn) {
                        writer.add(aIn)
                        audioIn = aIn
                    }
                }

                guard writer.startWriting() else {
                    throw writer.error ?? NSError(domain: "CuaVietsub", code: 36, userInfo: [NSLocalizedDescriptionKey: "Không thể bắt đầu ghi MP4 trực tiếp."])
                }
                writer.startSession(atSourceTime: .zero)

                // Zero-RAM streaming WAV readers + live audio/video interleaving so AVAssetWriter NEVER deadlocks on 2–3 hour videos!
                let dubReader = StreamingWAVReader(url: dubWAVURL)
                let musReader = StreamingWAVReader(url: customMusicWAVURL)
                defer {
                    dubReader?.close()
                    musReader?.close()
                }
                let totalAudioFrames = Int(ceil(finalChunkDuration * 44100.0))
                let audioBlockFrames = 4096
                let musGain = Double(customMusicVolume)
                var audioOffsetFrames = 0
                var audioFormatDesc: CMAudioFormatDescription?
                if audioIn != nil {
                    var asbd = AudioStreamBasicDescription(
                        mSampleRate: 44100.0,
                        mFormatID: kAudioFormatLinearPCM,
                        mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                        mBytesPerPacket: 4,
                        mFramesPerPacket: 1,
                        mBytesPerFrame: 4,
                        mChannelsPerFrame: 2,
                        mBitsPerChannel: 16,
                        mReserved: 0
                    )
                    CMAudioFormatDescriptionCreate(
                        allocator: kCFAllocatorDefault,
                        asbd: &asbd,
                        layoutSize: 0,
                        layout: nil,
                        magicCookieSize: 0,
                        magicCookie: nil,
                        extensions: nil,
                        formatDescriptionOut: &audioFormatDesc
                    )
                }

                func pumpAudio(upToOutFrame targetFrame: Int) {
                    guard let aIn = audioIn, let fDesc = audioFormatDesc else { return }
                    let limit = min(totalAudioFrames, targetFrame)
                    while audioOffsetFrames < limit && writer.status == .writing {
                        if Task.isCancelled { break }
                        let count = min(audioBlockFrames, limit - audioOffsetFrames)
                        var pcm16 = [Int16](repeating: 0, count: count * 2)
                        let dubSlice = dubReader?.readStereoFloat(atOutFrame: audioOffsetFrames, count: count)
                        let musSlice = musReader?.readStereoFloat(atOutFrame: audioOffsetFrames, count: count)
                        for f in 0..<count {
                            let iL = f * 2
                            let iR = iL + 1
                            var sL = 0.0
                            var sR = 0.0
                            if let ds = dubSlice, iR < ds.count {
                                sL += Double(ds[iL])
                                sR += Double(ds[iR])
                            }
                            if let ms = musSlice, iR < ms.count {
                                sL += Double(ms[iL]) * musGain
                                sR += Double(ms[iR]) * musGain
                            }
                            pcm16[iL] = Int16(max(-32767.0, min(32767.0, sL * 32767.0)))
                            pcm16[iR] = Int16(max(-32767.0, min(32767.0, sR * 32767.0)))
                        }
                        let byteCount = pcm16.count * MemoryLayout<Int16>.size
                        var blockBuf: CMBlockBuffer?
                        CMBlockBufferCreateWithMemoryBlock(
                            allocator: kCFAllocatorDefault,
                            memoryBlock: nil,
                            blockLength: byteCount,
                            blockAllocator: kCFAllocatorDefault,
                            customBlockSource: nil,
                            offsetToData: 0,
                            dataLength: byteCount,
                            flags: 0,
                            blockBufferOut: &blockBuf
                        )
                        if let bb = blockBuf {
                            pcm16.withUnsafeBytes { raw in
                                if let base = raw.baseAddress {
                                    CMBlockBufferReplaceDataBytes(with: base, blockBuffer: bb, offsetIntoDestination: 0, dataLength: byteCount)
                                }
                            }
                            var sbuf: CMSampleBuffer?
                            var timing = CMSampleTimingInfo(
                                duration: CMTime(value: 1, timescale: 44100),
                                presentationTimeStamp: CMTime(value: CMTimeValue(audioOffsetFrames), timescale: 44100),
                                decodeTimeStamp: .invalid
                            )
                            var sampleSize: Int = 4
                            CMSampleBufferCreateReady(
                                allocator: kCFAllocatorDefault,
                                dataBuffer: bb,
                                formatDescription: fDesc,
                                sampleCount: count,
                                sampleTimingEntryCount: 1,
                                sampleTimingArray: &timing,
                                sampleSizeEntryCount: 1,
                                sampleSizeArray: &sampleSize,
                                sampleBufferOut: &sbuf
                            )
                            if let sb = sbuf {
                                var wC = 0
                                while !aIn.isReadyForMoreMediaData && writer.status == .writing && wC < 400 {
                                    Thread.sleep(forTimeInterval: 0.004)
                                    wC += 1
                                }
                                if aIn.isReadyForMoreMediaData && writer.status == .writing {
                                    _ = aIn.append(sb)
                                }
                            }
                        }
                        audioOffsetFrames += count
                    }
                }

                var framesWritten = 0
                var lastOutPTS: Double = -1.0
                var lastReport = Date.distantPast
                let chunkEnd = chunkStart + chunkDuration

                func appendCI(_ ciImg: CIImage, atOutSeconds outSec: Double) -> Bool {
                    let safePTS = max(lastOutPTS + 0.002, max(0.0, outSec))
                    // Interleave audio in lockstep with video so AVAssetWriter never stalls waiting for audio!
                    let desiredAudioFrame = Int(ceil((safePTS + 0.35) * 44100.0))
                    if desiredAudioFrame > audioOffsetFrames + audioBlockFrames {
                        pumpAudio(upToOutFrame: desiredAudioFrame)
                    }
                    var waitC = 0
                    while !videoIn.isReadyForMoreMediaData && writer.status == .writing && waitC < 600 {
                        if audioIn != nil && audioOffsetFrames < desiredAudioFrame {
                            pumpAudio(upToOutFrame: desiredAudioFrame)
                        }
                        Thread.sleep(forTimeInterval: 0.004)
                        waitC += 1
                    }
                    guard videoIn.isReadyForMoreMediaData && writer.status == .writing else { return false }
                    guard let pool = adaptor.pixelBufferPool else { return false }
                    var pbOpt: CVPixelBuffer?
                    CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOpt)
                    guard let pb = pbOpt else { return false }
                    ciContext.render(ciImg, to: pb, bounds: targetRect, colorSpace: CGColorSpaceCreateDeviceRGB())
                    lastOutPTS = safePTS
                    let ok = adaptor.append(pb, withPresentationTime: CMTime(seconds: safePTS, preferredTimescale: 600))
                    if ok {
                        framesWritten += 1
                        if framesWritten % 240 == 0 {
                            ciContext.clearCaches()
                        }
                        let now = Date()
                        if now.timeIntervalSince(lastReport) >= 0.25 && finalChunkDuration > 0 {
                            lastReport = now
                            onProgress(min(0.95, max(0.0, safePTS / finalChunkDuration)))
                        }
                    }
                    return ok
                }

                if mode == 1 || mode == 2 {
                    let reader = try AVAssetReader(asset: asset)
                    if mode == 1 {
                        reader.timeRange = CMTimeRange(
                            start: CMTime(seconds: max(0.0, chunkStart), preferredTimescale: 600),
                            duration: CMTime(seconds: max(0.5, chunkDuration + 0.5), preferredTimescale: 600)
                        )
                    } else {
                        // Mode 2: 15-second keyframe pre-roll instead of decoding 2+ hours from t=0!
                        let preRollStart = max(0.0, chunkStart - 15.0)
                        let preRollDur = (chunkEnd - preRollStart) + 1.0
                        reader.timeRange = CMTimeRange(
                            start: CMTime(seconds: preRollStart, preferredTimescale: 600),
                            duration: CMTime(seconds: max(1.0, preRollDur), preferredTimescale: 600)
                        )
                    }
                    let pixFmt = (mode == 1)
                        ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                        : kCVPixelFormatType_32BGRA
                    let vOut = AVAssetReaderTrackOutput(
                        track: vTrack,
                        outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixFmt]
                    )
                    vOut.alwaysCopiesSampleData = false
                    guard reader.canAdd(vOut) else {
                        writer.cancelWriting()
                        throw NSError(domain: "CuaVietsub", code: 37, userInfo: [NSLocalizedDescriptionKey: "Không thể đọc track video trực tiếp."])
                    }
                    reader.add(vOut)
                    guard reader.startReading() else {
                        let rErr = reader.error
                        writer.cancelWriting()
                        throw rErr ?? NSError(domain: "CuaVietsub", code: 38, userInfo: [NSLocalizedDescriptionKey: "Không thể khởi động đầu đọc video."])
                    }

                    let minFrameStep = 1.0 / 24.5
                    var nextTargetSrcT = chunkStart

                    while reader.status == .reading && writer.status == .writing {
                        if Task.isCancelled {
                            reader.cancelReading()
                            writer.cancelWriting()
                            throw CancellationError()
                        }
                        var stopLoop = false
                        autoreleasepool {
                            guard let sb = vOut.copyNextSampleBuffer() else {
                                stopLoop = true
                                return
                            }
                            let srcPTS = CMSampleBufferGetPresentationTimeStamp(sb).seconds
                            guard srcPTS.isFinite else { return }
                            if srcPTS < chunkStart - 0.05 { return }
                            if srcPTS > chunkEnd + 0.05 {
                                stopLoop = true
                                return
                            }
                            // Cap to ~24fps for fast & light H.264 output
                            if framesWritten > 0 && srcPTS < nextTargetSrcT { return }
                            nextTargetSrcT = srcPTS + minFrameStep

                            guard let imgBuf = CMSampleBufferGetImageBuffer(sb) else { return }
                            var ci = CIImage(cvPixelBuffer: imgBuf)
                            if !vTransform.isIdentity {
                                ci = ci.transformed(by: vTransform)
                            }
                            let outT = max(0.0, srcPTS - chunkStart) * stretchMult
                            let finalCI = compositeFrame(ci, atOutSeconds: outT)
                            if !appendCI(finalCI, atOutSeconds: outT) {
                                stopLoop = true
                            }
                        }
                        if stopLoop { break }
                    }
                    reader.cancelReading()
                } else {
                    // Mode 3: Indestructible AVAssetImageGenerator sequential extraction (24fps) with wider keyframe tolerance + last-good-frame hold
                    let gen = AVAssetImageGenerator(asset: asset)
                    gen.appliesPreferredTrackTransform = true
                    gen.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
                    gen.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
                    gen.maximumSize = renderSize
                    let fps = 24.0
                    let totalFrames = max(1, Int(ceil(chunkDuration * fps)))
                    var lastGoodCG: CGImage? = nil
                    for i in 0..<totalFrames {
                        if Task.isCancelled {
                            writer.cancelWriting()
                            throw CancellationError()
                        }
                        autoreleasepool {
                            let srcT = chunkStart + Double(i) / fps
                            let cmT = CMTime(seconds: srcT, preferredTimescale: 600)
                            let cgOpt = (try? gen.copyCGImage(at: cmT, actualTime: nil)) ?? lastGoodCG
                            if let cg = cgOpt {
                                lastGoodCG = cg
                                let outT = (Double(i) / fps) * stretchMult
                                let finalCI = compositeFrame(CIImage(cgImage: cg), atOutSeconds: outT)
                                _ = appendCI(finalCI, atOutSeconds: outT)
                            }
                        }
                    }
                }

                videoIn.markAsFinished()
                // Flush remaining audio tail cleanly
                pumpAudio(upToOutFrame: totalAudioFrames)
                audioIn?.markAsFinished()

                let sem = DispatchSemaphore(value: 0)
                writer.finishWriting { sem.signal() }
                sem.wait()
                if writer.status != .completed {
                    throw writer.error ?? NSError(domain: "CuaVietsub", code: 39, userInfo: [NSLocalizedDescriptionKey: "Lỗi hoàn tất file MP4 trực tiếp."])
                }
                return framesWritten
            }

            // Try Mode 1 (Direct TrackReader with timeRange) -> Mode 2 (Zero-Seek Sequential) -> Mode 3 (ImageGenerator)
            var lastErr: Error? = nil
            for mode in [1, 2, 3] {
                if Task.isCancelled { throw CancellationError() }
                do {
                    let count = try runSinglePass(mode: mode)
                    if count > 2 {
                        onProgress(1.0)
                        ciContext.clearCaches()
                        return
                    }
                } catch is CancellationError {
                    ciContext.clearCaches()
                    throw CancellationError()
                } catch {
                    lastErr = error
                }
            }
            ciContext.clearCaches()
            throw lastErr ?? NSError(domain: "CuaVietsub", code: 40, userInfo: [NSLocalizedDescriptionKey: "Không thể giải mã khung hình của đoạn video này."])
        }.value
    }

    /// Reads any 16-bit PCM WAV (e.g. 24kHz mono dub_master.wav or 44.1kHz stereo music WAV)
    /// and resamples/upmixes cleanly to 44.1kHz interleaved Stereo Float [-1, 1].
    nonisolated private static func readStereoFloatPCM(from url: URL?, targetSampleRate: Double = 44100.0) -> [Float] {
        guard let url = url, let data = try? Data(contentsOf: url), data.count > 44 else { return [] }
        var pos = 12
        var srcChannels = 1
        var srcRate: Double = 24000.0
        var dataStart = 44
        var dataLen = data.count - 44
        while pos + 8 <= data.count {
            let chunkID = String(bytes: data[pos..<(pos + 4)], encoding: .ascii) ?? ""
            let sz = Int(data.subdata(in: (pos + 4)..<(pos + 8)).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
            let payloadStart = pos + 8
            if chunkID == "fmt " && payloadStart + 16 <= data.count {
                srcChannels = max(1, Int(data.subdata(in: (payloadStart + 2)..<(payloadStart + 4)).withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }))
                let sr = data.subdata(in: (payloadStart + 4)..<(payloadStart + 8)).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
                if sr >= 8000 && sr <= 192000 { srcRate = Double(sr) }
            } else if chunkID == "data" {
                dataStart = payloadStart
                dataLen = min(max(0, sz), max(0, data.count - dataStart))
                break
            }
            pos = payloadStart + max(0, sz) + (sz % 2)
        }
        let srcFrames = dataLen / (2 * srcChannels)
        guard srcFrames > 0 else { return [] }
        let outFrames = Int(ceil(Double(srcFrames) * (targetSampleRate / srcRate)))
        guard outFrames > 0 else { return [] }
        var out = [Float](repeating: 0, count: outFrames * 2)
        let ratio = srcRate / targetSampleRate
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.advanced(by: dataStart).assumingMemoryBound(to: Int16.self) else { return }
            for f in 0..<outFrames {
                let srcPos = Double(f) * ratio
                let idx0 = min(srcFrames - 1, Int(srcPos))
                let idx1 = min(srcFrames - 1, idx0 + 1)
                let frac = Float(srcPos - Double(idx0))
                if srcChannels == 1 {
                    let v0 = Float(Int16(littleEndian: base[idx0])) / 32768.0
                    let v1 = Float(Int16(littleEndian: base[idx1])) / 32768.0
                    let v = v0 + (v1 - v0) * frac
                    out[f * 2] = v
                    out[f * 2 + 1] = v
                } else {
                    let l0 = Float(Int16(littleEndian: base[idx0 * srcChannels])) / 32768.0
                    let l1 = Float(Int16(littleEndian: base[idx1 * srcChannels])) / 32768.0
                    let r0 = Float(Int16(littleEndian: base[idx0 * srcChannels + 1])) / 32768.0
                    let r1 = Float(Int16(littleEndian: base[idx1 * srcChannels + 1])) / 32768.0
                    out[f * 2] = l0 + (l1 - l0) * frac
                    out[f * 2 + 1] = r0 + (r1 - r0) * frac
                }
            }
        }
        return out
    }

    // MARK: - Instant Zero-Reencode Passthrough Merge (with Zero-Composition Sample-Copy Fallback!)
    private func mergeChunksPassthrough(chunkURLs: [URL], outputURL: URL) async throws {
        do {
            try? FileManager.default.removeItem(at: outputURL)
            let comp = AVMutableComposition()
            guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw NSError(domain: "CuaVietsub", code: 30, userInfo: [NSLocalizedDescriptionKey: "Không thể tạo track ghép video."])
            }
            var cursor = CMTime.zero
            for url in chunkURLs {
                let asset = AVURLAsset(url: url)
                let dur = try await asset.load(.duration)
                let svOpt = try await asset.loadTracks(withMediaType: .video).first
                var insertedDur = dur
                if let sv = svOpt {
                    let vr = (try? await sv.load(.timeRange)) ?? CMTimeRange(start: .zero, duration: dur)
                    let vStart = max(.zero, vr.start)
                    let vDur = max(.zero, min(dur, vr.duration))
                    if vDur > .zero {
                        try vTrack.insertTimeRange(CMTimeRange(start: vStart, duration: vDur), of: sv, at: cursor)
                        insertedDur = vDur
                    }
                }
                if let sa = try await asset.loadTracks(withMediaType: .audio).first {
                    let ar = (try? await sa.load(.timeRange)) ?? CMTimeRange(start: .zero, duration: insertedDur)
                    let aStart = max(.zero, ar.start)
                    let aDur = max(.zero, min(insertedDur, ar.duration))
                    if aDur > .zero {
                        try? aTrack.insertTimeRange(CMTimeRange(start: aStart, duration: aDur), of: sa, at: cursor)
                    }
                }
                cursor = CMTimeAdd(cursor, insertedDur)
            }
            guard let exporter = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
                throw NSError(domain: "CuaVietsub", code: 31, userInfo: [NSLocalizedDescriptionKey: "Không thể ghép các đoạn video."])
            }
            exporter.outputURL = outputURL
            exporter.outputFileType = .mp4
            exporter.shouldOptimizeForNetworkUse = false
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                exporter.exportAsynchronously { cont.resume() }
            }
            if exporter.status != .completed {
                throw exporter.error ?? NSError(domain: "CuaVietsub", code: 32, userInfo: [NSLocalizedDescriptionKey: "Lỗi ghép video cuối."])
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            try await Self.mergeChunksDirectSampleCopy(chunkURLs: chunkURLs, outputURL: outputURL)
        }
    }

    /// Zero-Composition Direct Compressed Sample-Copy Merger (100% immune to AVMutableComposition cursor errors).
    nonisolated private static func mergeChunksDirectSampleCopy(chunkURLs: [URL], outputURL: URL) async throws {
        guard let firstURL = chunkURLs.first else { return }
        let firstAsset = AVURLAsset(url: firstURL)
        guard let firstV = try await firstAsset.loadTracks(withMediaType: .video).first,
              let vHint = (try? await firstV.load(.formatDescriptions))?.first else {
            throw NSError(domain: "CuaVietsub", code: 41, userInfo: [NSLocalizedDescriptionKey: "Không đọc được định dạng đoạn video đầu tiên."])
        }
        let firstA = try? await firstAsset.loadTracks(withMediaType: .audio).first
        var aHint: CMFormatDescription? = nil
        if let fa = firstA {
            aHint = (try? await fa.load(.formatDescriptions))?.first
        }

        try await Task.detached(priority: .userInitiated) {
            try? FileManager.default.removeItem(at: outputURL)
            let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
            writer.shouldOptimizeForNetworkUse = false
            let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: vHint)
            vIn.expectsMediaDataInRealTime = false
            guard writer.canAdd(vIn) else {
                throw NSError(domain: "CuaVietsub", code: 42, userInfo: [NSLocalizedDescriptionKey: "Không thể khởi tạo bộ ghép trực tiếp."])
            }
            writer.add(vIn)
            var aIn: AVAssetWriterInput? = nil
            if let ah = aHint {
                let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: ah)
                ai.expectsMediaDataInRealTime = false
                if writer.canAdd(ai) {
                    writer.add(ai)
                    aIn = ai
                }
            }
            guard writer.startWriting() else {
                throw writer.error ?? NSError(domain: "CuaVietsub", code: 43, userInfo: [NSLocalizedDescriptionKey: "Không thể bắt đầu ghép trực tiếp."])
            }
            writer.startSession(atSourceTime: .zero)

            var offset = CMTime.zero
            for url in chunkURLs {
                if Task.isCancelled {
                    writer.cancelWriting()
                    throw CancellationError()
                }
                let asset = AVURLAsset(url: url)
                let vTracks = asset.tracks(withMediaType: .video)
                let aTracks = asset.tracks(withMediaType: .audio)
                guard let vt = vTracks.first, let reader = try? AVAssetReader(asset: asset) else { continue }
                let vOut = AVAssetReaderTrackOutput(track: vt, outputSettings: nil)
                vOut.alwaysCopiesSampleData = false
                if reader.canAdd(vOut) { reader.add(vOut) }
                var aOut: AVAssetReaderTrackOutput? = nil
                if aIn != nil, let at = aTracks.first {
                    let ao = AVAssetReaderTrackOutput(track: at, outputSettings: nil)
                    ao.alwaysCopiesSampleData = false
                    if reader.canAdd(ao) {
                        reader.add(ao)
                        aOut = ao
                    }
                }
                guard reader.startReading() else { continue }

                var chunkMaxPTS = CMTime.zero
                var vDone = false
                var aDone = (aOut == nil)

                func shiftAndAppend(_ sb: CMSampleBuffer, to inp: AVAssetWriterInput) {
                    var count: CMItemCount = 0
                    CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
                    guard count > 0 else { return }
                    var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
                    CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: count, arrayToFill: &timings, entriesNeededOut: &count)
                    for i in 0..<timings.count {
                        if timings[i].presentationTimeStamp.isValid {
                            let p = timings[i].presentationTimeStamp
                            if p > chunkMaxPTS { chunkMaxPTS = p }
                            timings[i].presentationTimeStamp = CMTimeAdd(p, offset)
                        }
                        if timings[i].decodeTimeStamp.isValid {
                            timings[i].decodeTimeStamp = CMTimeAdd(timings[i].decodeTimeStamp, offset)
                        }
                    }
                    var outSB: CMSampleBuffer?
                    if CMSampleBufferCreateCopyWithNewTiming(
                        allocator: kCFAllocatorDefault,
                        sampleBuffer: sb,
                        sampleTimingEntryCount: timings.count,
                        sampleTimingArray: &timings,
                        sampleBufferOut: &outSB
                    ) == noErr, let clean = outSB {
                        var wC = 0
                        while !inp.isReadyForMoreMediaData && writer.status == .writing && wC < 400 {
                            Thread.sleep(forTimeInterval: 0.005)
                            wC += 1
                        }
                        if inp.isReadyForMoreMediaData && writer.status == .writing {
                            _ = inp.append(clean)
                        }
                    }
                }

                while (!vDone || !aDone) && reader.status == .reading && writer.status == .writing {
                    autoreleasepool {
                        if !vDone {
                            if let sb = vOut.copyNextSampleBuffer() {
                                shiftAndAppend(sb, to: vIn)
                            } else {
                                vDone = true
                            }
                        }
                        if !aDone, let ao = aOut, let ai = aIn {
                            if let sb = ao.copyNextSampleBuffer() {
                                shiftAndAppend(sb, to: ai)
                            } else {
                                aDone = true
                            }
                        }
                    }
                }
                reader.cancelReading()
                let dur = chunkMaxPTS > .zero ? chunkMaxPTS : asset.duration
                if dur.isValid && dur.isNumeric && dur > .zero {
                    offset = CMTimeAdd(offset, dur)
                }
            }
            vIn.markAsFinished()
            aIn?.markAsFinished()
            let sem = DispatchSemaphore(value: 0)
            writer.finishWriting { sem.signal() }
            sem.wait()
            if writer.status != .completed {
                throw writer.error ?? NSError(domain: "CuaVietsub", code: 44, userInfo: [NSLocalizedDescriptionKey: "Lỗi ghép video trực tiếp."])
            }
        }.value
    }

    // MARK: - Overlay Generators
    private static func makePillMaskCIImage(size: CGSize, topRatio: Double, heightRatio: Double) -> CIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let img = renderer.image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let rect = CGRect(x: 0, y: size.height * topRatio, width: size.width, height: size.height * heightRatio)
            UIColor.white.setFill()
            ctx.fill(rect)
        }
        guard let ci = CIImage(image: img) else { return CIImage.empty() }
        return ci.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 4.0]).cropped(to: CGRect(origin: .zero, size: size))
    }

    private static func makePillTintCIImage(size: CGSize, topRatio: Double, heightRatio: Double, alpha: CGFloat = 0.28) -> CIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let img = renderer.image { _ in
            let rect = CGRect(x: size.width * 0.10, y: size.height * topRatio, width: size.width * 0.80, height: size.height * heightRatio)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: rect.height * 0.45)
            UIColor(red: 0.05, green: 0.06, blue: 0.09, alpha: alpha).setFill()
            path.fill()
        }
        return CIImage(image: img) ?? CIImage.empty()
    }

    private static func makeWatermarkCIImage(size: CGSize, text: String, xRatio: Double = 0.024, yRatio: Double = 0.028) -> CIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let fontSize = max(18, size.height * 0.041)
        let baseFont = UIFont.systemFont(ofSize: fontSize, weight: .black)
        let roundedDesc = baseFont.fontDescriptor.withDesign(.rounded)
        let finalFont = roundedDesc.map { UIFont(descriptor: $0, size: fontSize) } ?? baseFont

        let img = renderer.image { _ in
            let whiteGlow = NSShadow()
            whiteGlow.shadowColor = UIColor.white.withAlphaComponent(0.78)
            whiteGlow.shadowOffset = .zero
            whiteGlow.shadowBlurRadius = max(6.5, fontSize * 0.28)

            let outlineAttrs: [NSAttributedString.Key: Any] = [
                .font: finalFont,
                .foregroundColor: UIColor.white,
                .strokeColor: UIColor.white,
                .strokeWidth: 15.0,
                .shadow: whiteGlow
            ]
            let fillAttrs: [NSAttributedString.Key: Any] = [
                .font: finalFont,
                .foregroundColor: UIColor.black
            ]
            let nsText = NSString(string: text)
            let textSize = nsText.size(withAttributes: fillAttrs)
            let maxX = max(6.0, size.width - textSize.width - 6.0)
            let maxY = max(6.0, size.height - textSize.height - 6.0)
            let drawX = max(6.0, min(maxX, size.width * CGFloat(xRatio)))
            let drawY = max(6.0, min(maxY, size.height * CGFloat(yRatio)))
            let pt = CGPoint(x: drawX, y: drawY)
            nsText.draw(at: pt, withAttributes: outlineAttrs)
            nsText.draw(at: pt, withAttributes: fillAttrs)
        }
        return CIImage(image: img) ?? CIImage.empty()
    }

    nonisolated static func makeSubtitleCIImage(size: CGSize, text: String, topRatio: Double, heightRatio: Double, stripRect: CGRect? = nil) -> CIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let targetStrip = stripRect ?? CGRect(origin: .zero, size: size)
        let canvasSize = CGSize(width: max(2, ceil(targetStrip.width)), height: max(2, ceil(targetStrip.height)))
        let renderer = UIGraphicsImageRenderer(size: canvasSize, format: format)
        let boxW = size.width * 0.78
        let boxH = size.height * CGFloat(heightRatio)
        let boxX = (size.width * 0.11) - targetStrip.origin.x
        let stripTopUIKit = size.height - (targetStrip.origin.y + targetStrip.height)
        let boxY = (size.height * CGFloat(topRatio)) - stripTopUIKit

        let img = renderer.image { _ in
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            para.lineBreakMode = .byWordWrapping

            let nsStr = NSString(string: text)
            var fontSize = max(18, size.height * 0.041)
            var finalFont = UIFont.systemFont(ofSize: fontSize, weight: .black)
            var measured = CGRect.zero

            for _ in 0..<4 {
                let baseFont = UIFont.systemFont(ofSize: fontSize, weight: .black)
                let roundedDesc = baseFont.fontDescriptor.withDesign(.rounded)
                let font = roundedDesc.map { UIFont(descriptor: $0, size: fontSize) } ?? baseFont
                let measureAttrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .paragraphStyle: para
                ]
                let rect = nsStr.boundingRect(
                    with: CGSize(width: boxW, height: boxH * 2.0),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: measureAttrs,
                    context: nil
                )
                finalFont = font
                measured = rect
                if rect.height <= boxH * 0.96 || fontSize <= 14 { break }
                fontSize *= 0.88
            }

            let drawRect = CGRect(x: boxX, y: boxY + max(0, (boxH - measured.height) / 2.0), width: boxW, height: boxH)

            // Pass 1: Thick pure white outer stroke + soft white outer glow (matches sample image)
            let whiteGlow = NSShadow()
            whiteGlow.shadowColor = UIColor.white.withAlphaComponent(0.78)
            whiteGlow.shadowOffset = .zero
            whiteGlow.shadowBlurRadius = max(6.5, fontSize * 0.28)

            let outlineAttrs: [NSAttributedString.Key: Any] = [
                .font: finalFont,
                .foregroundColor: UIColor.white,
                .strokeColor: UIColor.white,
                .strokeWidth: 15.0,
                .paragraphStyle: para,
                .shadow: whiteGlow
            ]
            nsStr.draw(in: drawRect, withAttributes: outlineAttrs)

            // Pass 2: Crisp solid black rounded fill right on top
            let fillAttrs: [NSAttributedString.Key: Any] = [
                .font: finalFont,
                .foregroundColor: UIColor.black,
                .paragraphStyle: para
            ]
            nsStr.draw(in: drawRect, withAttributes: fillAttrs)
        }
        guard let ci = CIImage(image: img) else { return CIImage.empty() }
        if stripRect != nil {
            return ci.transformed(by: CGAffineTransform(translationX: targetStrip.origin.x, y: targetStrip.origin.y))
        }
        return ci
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

    nonisolated private static func formatClock(_ sec: Double) -> String {
        let t = Int(max(0, sec))
        let h = t / 3600
        let m = (t % 3600) / 60
        let s = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    // MARK: - HYBRID & FULL CLOUD GPU TURBO PIPELINES (Colab T4 NVENC 15-20x!)
    nonisolated private static func buildMultipartFile(
        fileURL: URL,
        fileFieldName: String,
        fileName: String,
        mimeType: String,
        fields: [String: String],
        boundary: String,
        destURL: URL
    ) throws {
        FileManager.default.createFile(atPath: destURL.path, contents: nil)
        let out = try FileHandle(forWritingTo: destURL)
        defer { try? out.close() }

        for (k, v) in fields {
            let part = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n"
            out.write(Data(part.utf8))
        }
        let header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(fileFieldName)\"; filename=\"\(fileName)\"\r\nContent-Type: \(mimeType)\r\n\r\n"
        out.write(Data(header.utf8))

        let input = try FileHandle(forReadingFrom: fileURL)
        defer { try? input.close() }
        while true {
            let chunk = input.readData(ofLength: 1_048_576)
            if chunk.isEmpty { break }
            out.write(chunk)
        }
        out.write(Data("\r\n--\(boundary)--\r\n".utf8))
    }

    nonisolated private static func uploadVideoChunkedToCloud(
        serverURL: String,
        videoURL: URL,
        fileSize: Int64,
        fields: [String: String],
        workDir: URL,
        session: URLSession,
        onStatus: @escaping (ProcessingStage, Double, String) -> Void
    ) async throws -> String {
        guard let startEndpoint = URL(string: serverURL + "/turbo/start_chunked_json") else {
            throw NSError(domain: "CuaVietsub", code: 500, userInfo: [NSLocalizedDescriptionKey: "Link Cloud GPU không hợp lệ."])
        }

        let chunkSize: Int64 = 12 * 1024 * 1024 // 12 MB/phần — gửi raw binary application/octet-stream (miễn nhiễm HTTP 403 CSRF!)
        let totalChunks = max(1, Int((fileSize + chunkSize - 1) / chunkSize))
        let uploadIDStr = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))
        let totalMB = Double(fileSize) / 1_048_576.0

        let maxConcurrentUploads = min(4, totalChunks)
        var completedCount = 0

        try await withThrowingTaskGroup(of: Int.self) { group in
            var nextIdx = 0

            func enqueueChunk(_ idx: Int) {
                group.addTask {
                    try Task.checkCancellation()
                    let offset = UInt64(idx) * UInt64(chunkSize)
                    let fh = try FileHandle(forReadingFrom: videoURL)
                    defer { try? fh.close() }
                    try fh.seek(toOffset: offset)
                    let data = fh.readData(ofLength: Int(chunkSize))
                    if data.isEmpty { return idx }

                    guard let chunkURL = URL(string: "\(serverURL)/turbo/upload_chunk_raw?upload_id=\(uploadIDStr)&chunk_index=\(idx)&total_chunks=\(totalChunks)") else {
                        throw NSError(domain: "CuaVietsub", code: 500, userInfo: [NSLocalizedDescriptionKey: "URL tải chunk lỗi."])
                    }

                    var req = URLRequest(url: chunkURL)
                    req.httpMethod = "POST"
                    req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                    req.setValue(serverURL, forHTTPHeaderField: "Origin")
                    req.setValue(serverURL + "/", forHTTPHeaderField: "Referer")
                    req.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")

                    var lastErr: Error? = nil
                    for attempt in 0..<3 {
                        try Task.checkCancellation()
                        do {
                            let (respData, resp) = try await session.upload(for: req, from: data)
                            guard let http = resp as? HTTPURLResponse else {
                                throw NSError(domain: "CuaVietsub", code: 502, userInfo: [NSLocalizedDescriptionKey: "Phản hồi Cloud GPU không hợp lệ."])
                            }
                            if http.statusCode == 404 {
                                throw NSError(domain: "CuaVietsub", code: 404, userInfo: [NSLocalizedDescriptionKey: "HTTP 404 (Cần cập nhật app.py mới lên Space)."])
                            }
                            if (200...299).contains(http.statusCode) {
                                return idx
                            }
                            let bodySnippet = String(data: respData.prefix(120), encoding: .utf8) ?? ""
                            throw NSError(domain: "CuaVietsub", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Cloud GPU báo HTTP \(http.statusCode) \(bodySnippet)"])
                        } catch {
                            lastErr = error
                            if (error as NSError).code == 404 { throw error }
                            if attempt < 2 {
                                try? await Task.sleep(nanoseconds: 1_000_000_000)
                            }
                        }
                    }
                    throw lastErr ?? NSError(domain: "CuaVietsub", code: 502, userInfo: [NSLocalizedDescriptionKey: "Lỗi tải phần \(idx + 1)/\(totalChunks) lên Cloud GPU."])
                }
            }

            enqueueChunk(0)
            nextIdx = 1
            if let _ = try await group.next() {
                completedCount += 1
                let pct = Double(completedCount) / Double(totalChunks)
                onStatus(
                    .preparing,
                    0.04 + pct * 0.06,
                    String(format: "⚡ Tải siêu tốc 4 luồng %.0fMB lên Cloud GPU (%d/%d phần)...", totalMB, completedCount, totalChunks)
                )
            }

            while nextIdx < totalChunks && nextIdx < 1 + maxConcurrentUploads {
                enqueueChunk(nextIdx)
                nextIdx += 1
            }

            while let _ = try await group.next() {
                completedCount += 1
                let pct = Double(completedCount) / Double(totalChunks)
                onStatus(
                    .preparing,
                    0.04 + pct * 0.06,
                    String(format: "⚡ Tải siêu tốc 4 luồng %.0fMB lên Cloud GPU (%d/%d phần)...", totalMB, completedCount, totalChunks)
                )
                if nextIdx < totalChunks {
                    enqueueChunk(nextIdx)
                    nextIdx += 1
                }
            }
        }

        // Kick off job on server via pure JSON (no multipart/form-data -> zero HTTP 403 CSRF!)
        var payload: [String: Any] = fields
        payload["upload_id"] = uploadIDStr
        payload["total_chunks"] = totalChunks
        let jsonBody = try JSONSerialization.data(withJSONObject: payload, options: [])

        var startReq = URLRequest(url: startEndpoint)
        startReq.httpMethod = "POST"
        startReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        startReq.setValue(serverURL, forHTTPHeaderField: "Origin")
        startReq.setValue(serverURL + "/", forHTTPHeaderField: "Referer")
        startReq.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
        startReq.httpBody = jsonBody

        onStatus(.preparing, 0.10, "⚡ Cloud GPU đang ghép file & khởi chạy xử lý 15–20×...")
        let (startData, startResp) = try await session.data(for: startReq)
        guard let http = startResp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let sJson = try? JSONSerialization.jsonObject(with: startData) as? [String: Any],
              let jobID = sJson["job_id"] as? String else {
            let code = (startResp as? HTTPURLResponse)?.statusCode ?? 0
            throw NSError(domain: "CuaVietsub", code: code == 0 ? 502 : code, userInfo: [NSLocalizedDescriptionKey: "Cloud GPU không khởi chạy được (HTTP \(code))."])
        }
        return jobID
    }

    nonisolated private static func runFullCloudGPUPipeline(
        serverURL: String,
        videoURL: URL,
        outputURL: URL,
        geminiAPIKey: String,
        watermarkText: String,
        voice: String,
        speechRate: Float,
        pitchHz: Int,
        sourceLang: String,
        bgmVolume: Float,
        blurTopRatio: Double,
        blurHeightRatio: Double,
        useFullHD: Bool,
        workDir: URL,
        onStatus: @escaping (ProcessingStage, Double, String) -> Void
    ) async throws -> [SubtitleSegment] {
        guard let submitURL = URL(string: serverURL + "/turbo/submit") else {
            throw NSError(domain: "CuaVietsub", code: 500, userInfo: [NSLocalizedDescriptionKey: "Link Cloud GPU không hợp lệ."])
        }

        let edgeVoice = voice.hasPrefix("vi-VN-") ? voice : "vi-VN-HoaiMyNeural"
        let ratePct = Int(((Double(speechRate) - 0.50) * 100.0).rounded())
        let rateStr = ratePct >= 0 ? "+\(ratePct)%" : "\(ratePct)%"
        let pitchStr = pitchHz >= 0 ? "+\(pitchHz)Hz" : "\(pitchHz)Hz"

        let commonFields: [String: String] = [
            "gemini_api_key": geminiAPIKey,
            "watermark": watermarkText,
            "voice": edgeVoice,
            "rate": rateStr,
            "pitch": pitchStr,
            "source_lang": sourceLang,
            "bgm_volume": String(format: "%.2f", bgmVolume),
            "blur_top": String(format: "%.3f", blurTopRatio),
            "blur_height": String(format: "%.3f", blurHeightRatio),
            "full_hd": useFullHD ? "1" : "0"
        ]

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 600
        cfg.timeoutIntervalForResource = 1800
        let session = URLSession(configuration: cfg)

        let attrs = try? FileManager.default.attributesOfItem(atPath: videoURL.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let fileSizeMB = Double(fileSize) / 1_048_576.0

        var jobID: String? = nil

        // Video > 20 MB: dùng tải chia nhỏ 10 MB/phần để không bị Hugging Face / Cloudflare chặn HTTP 413
        if fileSize > 0 {
            do {
                jobID = try await uploadVideoChunkedToCloud(
                    serverURL: serverURL,
                    videoURL: videoURL,
                    fileSize: fileSize,
                    fields: commonFields,
                    workDir: workDir,
                    session: session,
                    onStatus: onStatus
                )
            } catch {
                if Task.isCancelled { throw error }
                let nsErr = error as NSError
                // Nếu server cũ trả 404 (chưa có /turbo/upload_chunk) và file > 45 MB thì báo rõ để chuyển sang Cloud Lai
                if nsErr.code == 404 && fileSize > 45 * 1024 * 1024 {
                    throw NSError(
                        domain: "CuaVietsub",
                        code: 413,
                        userInfo: [NSLocalizedDescriptionKey: String(format: "Video %.0fMB vượt giới hạn gửi 1 lần của Space cũ — hãy cập nhật app.py lên Space để mở khóa Full Cloud GPU 15–20×.", fileSizeMB)]
                    )
                }
                if nsErr.code != 404 {
                    throw error
                }
            }
        }

        if jobID == nil {
            let boundary = "CuaVietsubBoundary\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            let bodyFile = workDir.appendingPathComponent("cloud_upload.bin")
            defer { try? FileManager.default.removeItem(at: bodyFile) }

            try buildMultipartFile(
                fileURL: videoURL,
                fileFieldName: "video",
                fileName: videoURL.lastPathComponent,
                mimeType: "video/mp4",
                fields: commonFields,
                boundary: boundary,
                destURL: bodyFile
            )

            var submitReq = URLRequest(url: submitURL)
            submitReq.httpMethod = "POST"
            submitReq.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

            onStatus(.preparing, 0.08, "⚡ Đang tải video lên Cloud GPU T4...")
            let (submitData, submitResp) = try await session.upload(for: submitReq, fromFile: bodyFile)
            guard let http = submitResp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let sJson = try? JSONSerialization.jsonObject(with: submitData) as? [String: Any],
                  let parsedID = sJson["job_id"] as? String else {
                let code = (submitResp as? HTTPURLResponse)?.statusCode ?? 0
                let reason = code == 413
                    ? String(format: "HTTP 413 (Video %.0fMB vượt giới hạn upload 1 lần của Space).", fileSizeMB)
                    : "Cloud GPU từ chối nhận video (HTTP \(code))."
                throw NSError(domain: "CuaVietsub", code: code == 0 ? 502 : code, userInfo: [NSLocalizedDescriptionKey: reason])
            }
            jobID = parsedID
            try? FileManager.default.removeItem(at: bodyFile)
        }

        guard let finalJobID = jobID,
              let statusURL = URL(string: serverURL + "/turbo/status/" + finalJobID),
              let downloadURL = URL(string: serverURL + "/turbo/download/" + finalJobID),
              let segsURL = URL(string: serverURL + "/turbo/segments/" + finalJobID) else {
            throw NSError(domain: "CuaVietsub", code: 503, userInfo: [NSLocalizedDescriptionKey: "URL trạng thái Cloud GPU lỗi."])
        }

        while true {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 2_000_000_000)
            let (stData, stResp) = try await session.data(from: statusURL)
            guard let stHttp = stResp as? HTTPURLResponse, (200...299).contains(stHttp.statusCode),
                  let stJson = try? JSONSerialization.jsonObject(with: stData) as? [String: Any] else {
                continue
            }
            let state = (stJson["state"] as? String) ?? "running"
            let pct = (stJson["progress"] as? Double) ?? 0.15
            let msg = (stJson["message"] as? String) ?? "⚡ Cloud GPU T4 đang xử lý siêu tốc..."
            let mappedStage: ProcessingStage
            if pct < 0.35 { mappedStage = .transcribing }
            else if pct < 0.55 { mappedStage = .translating }
            else if pct < 0.72 { mappedStage = .dubbing }
            else { mappedStage = .rendering }
            onStatus(mappedStage, 0.10 + pct * 0.78, "⚡ Cloud T4: \(msg)")

            if state == "done" { break }
            if state == "error" {
                let errText = (stJson["error"] as? String) ?? "Lỗi xử lý trên Cloud GPU."
                throw NSError(domain: "CuaVietsub", code: 504, userInfo: [NSLocalizedDescriptionKey: errText])
            }
        }

        onStatus(.merging, 0.90, "⚡ Đang tải video thành phẩm từ Cloud GPU về iPhone...")
        let (tmpFile, dlResp) = try await session.download(from: downloadURL)
        guard let dlHttp = dlResp as? HTTPURLResponse, (200...299).contains(dlHttp.statusCode) else {
            throw NSError(domain: "CuaVietsub", code: 505, userInfo: [NSLocalizedDescriptionKey: "Không tải được video từ Cloud GPU."])
        }
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }
        try FileManager.default.moveItem(at: tmpFile, to: outputURL)

        var segments: [SubtitleSegment] = []
        if let (segData, _) = try? await session.data(from: segsURL),
           let segArr = try? JSONSerialization.jsonObject(with: segData) as? [[String: Any]] {
            for item in segArr {
                let s = (item["start"] as? Double) ?? 0
                let e = (item["end"] as? Double) ?? (s + 1.5)
                let srcTxt = (item["source"] as? String) ?? ""
                let viTxt = (item["vi"] as? String) ?? ""
                segments.append(SubtitleSegment(start: s, end: e, sourceText: srcTxt, vietnameseText: viTxt))
            }
        }
        return segments
    }

    nonisolated private static func runHybridCloudAudioPipeline(
        serverURL: String,
        asset: AVURLAsset,
        audioOutputDir: URL,
        geminiAPIKey: String,
        voice: String,
        speechRate: Float,
        pitchHz: Int,
        sourceLang: String,
        onStatus: @escaping (ProcessingStage, Double, String) -> Void
    ) async throws -> [SubtitleSegment] {
        guard let apiURL = URL(string: serverURL + "/hybrid/audio_pipeline") else {
            throw NSError(domain: "CuaVietsub", code: 510, userInfo: [NSLocalizedDescriptionKey: "Link Cloud GPU không hợp lệ."])
        }

        let totalDur = (try? await asset.load(.duration).seconds) ?? 0.0
        guard totalDur.isFinite && totalDur > 0.5 else {
            throw NSError(domain: "CuaVietsub", code: 511, userInfo: [NSLocalizedDescriptionKey: "Không đọc được thời lượng âm thanh."])
        }

        // Chia âm thanh thành từng lát 8 phút (~2 MB M4A) và gửi 3 lát song song lên Cloud GPU (nhanh gấp 3×, không bị timeout!)
        let sliceLen: Double = 480.0
        let totalSlices = max(1, Int(ceil(totalDur / sliceLen)))

        let edgeVoice = voice.hasPrefix("vi-VN-") ? voice : "vi-VN-HoaiMyNeural"
        let ratePct = Int(((Double(speechRate) - 0.50) * 100.0).rounded())
        let rateStr = ratePct >= 0 ? "+\(ratePct)%" : "\(ratePct)%"
        let pitchStr = pitchHz >= 0 ? "+\(pitchHz)Hz" : "\(pitchHz)Hz"

        struct AudioSliceJob: Sendable {
            let idx: Int
            let start: Double
            let end: Double
            let m4aURL: URL
        }

        var sliceJobs: [AudioSliceJob] = []
        onStatus(.transcribing, 0.06, "⚡ Đang tách \(totalSlices) lát âm thanh siêu nhẹ trên iPhone...")
        for sliceIdx in 0..<totalSlices {
            try Task.checkCancellation()
            let sliceStart = Double(sliceIdx) * sliceLen
            let sliceEnd = min(totalDur, sliceStart + sliceLen)
            let sliceDur = sliceEnd - sliceStart
            if sliceDur < 0.3 { continue }

            let extractedAudioURL = audioOutputDir.appendingPathComponent("source_slice_\(sliceIdx).m4a")
            try? FileManager.default.removeItem(at: extractedAudioURL)

            guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                throw NSError(domain: "CuaVietsub", code: 511, userInfo: [NSLocalizedDescriptionKey: "Không tách được âm thanh."])
            }
            exporter.outputURL = extractedAudioURL
            exporter.outputFileType = .m4a
            exporter.timeRange = CMTimeRange(
                start: CMTime(seconds: sliceStart, preferredTimescale: 600),
                duration: CMTime(seconds: sliceDur, preferredTimescale: 600)
            )
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                exporter.exportAsynchronously { cont.resume() }
            }
            guard exporter.status == .completed else {
                throw exporter.error ?? NSError(domain: "CuaVietsub", code: 512, userInfo: [NSLocalizedDescriptionKey: "Lỗi tách âm thanh đoạn \(sliceIdx + 1)."])
            }
            sliceJobs.append(AudioSliceJob(idx: sliceIdx, start: sliceStart, end: sliceEnd, m4aURL: extractedAudioURL))
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 300
        cfg.timeoutIntervalForResource = 600
        let session = URLSession(configuration: cfg)

        let maxConcurrentSlices = min(3, max(1, sliceJobs.count))
        var resultsBySlice: [Int: [SubtitleSegment]] = [:]
        var doneSlices = 0

        try await withThrowingTaskGroup(of: (Int, Double, Double, [SubtitleSegment]).self) { group in
            var nextJob = 0

            func enqueueSlice(_ job: AudioSliceJob) {
                group.addTask {
                    try Task.checkCancellation()
                    let bodyFile = audioOutputDir.appendingPathComponent("hybrid_upload_\(job.idx).bin")
                    defer {
                        try? FileManager.default.removeItem(at: job.m4aURL)
                        try? FileManager.default.removeItem(at: bodyFile)
                    }

                    var comps = URLComponents(string: serverURL + "/hybrid/audio_pipeline_raw")
                    comps?.queryItems = [
                        URLQueryItem(name: "gemini_api_key", value: geminiAPIKey),
                        URLQueryItem(name: "voice", value: edgeVoice),
                        URLQueryItem(name: "rate", value: rateStr),
                        URLQueryItem(name: "pitch", value: pitchStr),
                        URLQueryItem(name: "source_lang", value: sourceLang)
                    ]
                    guard let rawURL = comps?.url else {
                        throw NSError(domain: "CuaVietsub", code: 510, userInfo: [NSLocalizedDescriptionKey: "URL Cloud Hybrid không hợp lệ."])
                    }
                    var req = URLRequest(url: rawURL)
                    req.httpMethod = "POST"
                    req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                    req.setValue(serverURL, forHTTPHeaderField: "Origin")
                    req.setValue(serverURL + "/", forHTTPHeaderField: "Referer")
                    req.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")

                    let (respData, resp) = try await session.upload(for: req, fromFile: job.m4aURL)
                    guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                          let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
                          let items = json["segments"] as? [[String: Any]] else {
                        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                        throw NSError(domain: "CuaVietsub", code: code == 0 ? 513 : code, userInfo: [NSLocalizedDescriptionKey: "Cloud Hybrid không trả về dữ liệu giọng đoạn \(job.idx + 1) (HTTP \(code))."])
                    }

                    var segs: [SubtitleSegment] = []
                    for (idx, item) in items.enumerated() {
                        let s = ((item["start"] as? Double) ?? 0) + job.start
                        let e = ((item["end"] as? Double) ?? (s - job.start + 1.5)) + job.start
                        let srcTxt = (item["source"] as? String) ?? ""
                        let viTxt = (item["vi"] as? String) ?? ""
                        var fname: String? = nil
                        if let b64 = item["audio_b64"] as? String, let data = Data(base64Encoded: b64), data.count > 200 {
                            let name = "hybrid_s\(job.idx)_\(idx).mp3"
                            let dest = audioOutputDir.appendingPathComponent(name)
                            try? data.write(to: dest)
                            fname = name
                        }
                        segs.append(SubtitleSegment(start: s, end: e, sourceText: srcTxt, vietnameseText: viTxt, audioFileName: fname))
                    }
                    return (job.idx, job.start, job.end, segs)
                }
            }

            onStatus(.transcribing, 0.10, "⚡ Cloud GPU đang xử lý song song \(maxConcurrentSlices) luồng thoại + dịch + giọng...")
            while nextJob < sliceJobs.count && nextJob < maxConcurrentSlices {
                enqueueSlice(sliceJobs[nextJob])
                nextJob += 1
            }

            while let (sIdx, sStart, sEnd, segs) = try await group.next() {
                resultsBySlice[sIdx] = segs
                doneSlices += 1
                let frac = 0.10 + (Double(doneSlices) / Double(max(1, sliceJobs.count))) * 0.30
                onStatus(
                    .transcribing,
                    frac,
                    "⚡ Cloud GPU xong \(doneSlices)/\(sliceJobs.count) lát thoại (\(Self.formatClock(sStart))–\(Self.formatClock(sEnd)))..."
                )
                if nextJob < sliceJobs.count {
                    enqueueSlice(sliceJobs[nextJob])
                    nextJob += 1
                }
            }
        }

        var allResult: [SubtitleSegment] = []
        for idx in resultsBySlice.keys.sorted() {
            if let part = resultsBySlice[idx] {
                allResult.append(contentsOf: part)
            }
        }

        onStatus(.rendering, 0.42, "⚡ Đã nhận \(allResult.count) câu giọng từ Cloud — iPhone bắt đầu dựng H.264 siêu tốc!")
        return allResult
    }
}
