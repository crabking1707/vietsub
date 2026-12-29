import Foundation
import UIKit
import AVFoundation
import CoreImage

struct FacebookPageAccount: Codable, Identifiable, Equatable, Sendable {
    let id: String          // Facebook Page ID
    var pageName: String
    var pageAccessToken: String
    var isEnabled: Bool
}

@MainActor
final class FacebookManager: ObservableObject {
    static let shared = FacebookManager()

    @Published var accounts: [FacebookPageAccount] = []
    @Published var statusText: String = ""
    @Published var isBusy: Bool = false

    private let defaults = UserDefaults.standard
    private let kAccounts = "fb_accounts_v2"

    var isSignedIn: Bool { !accounts.isEmpty }
    var enabledAccounts: [FacebookPageAccount] { accounts.filter(\.isEnabled) }

    private init() {
        loadAccounts()
    }

    private func loadAccounts() {
        if let data = defaults.data(forKey: kAccounts),
           let decoded = try? JSONDecoder().decode([FacebookPageAccount].self, from: data),
           !decoded.isEmpty {
            self.accounts = decoded
        } else {
            // Tự động chuyển Page cũ (v1) sang danh sách nhiều tài khoản (v2)
            let legacyID = (defaults.string(forKey: "facebookPageID_v1") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let legacyTok = (defaults.string(forKey: "facebookPageAccessToken_v1") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let legacyName = (defaults.string(forKey: "facebookPageName_v1") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !legacyID.isEmpty && !legacyTok.isEmpty {
                let migrated = FacebookPageAccount(
                    id: legacyID,
                    pageName: legacyName.isEmpty ? "Page \(legacyID)" : legacyName,
                    pageAccessToken: legacyTok,
                    isEnabled: true
                )
                self.accounts = [migrated]
                saveAccounts()
            }
        }
    }

    private func saveAccounts() {
        if let data = try? JSONEncoder().encode(accounts) {
            defaults.set(data, forKey: kAccounts)
        }
    }

    func setAccountEnabled(id: String, enabled: Bool) {
        guard let idx = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[idx].isEnabled = enabled
        saveAccounts()
    }

    func removeAccount(id: String) {
        let removed = accounts.first(where: { $0.id == id })?.pageName ?? "Page"
        accounts.removeAll { $0.id == id }
        saveAccounts()
        statusText = "Đã ngắt kết nối Facebook: \(removed)."
    }

    func addOrUpdatePageAccount(pageID: String, accessToken: String) async -> Bool {
        let pid = pageID.trimmingCharacters(in: .whitespacesAndNewlines)
        let tok = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let check = await verifyPageCredentials(pageID: pid, accessToken: tok)
        guard check.ok else { return false }
        let cleanName = check.pageName.isEmpty ? "Page \(pid)" : check.pageName
        if let idx = accounts.firstIndex(where: { $0.id == pid }) {
            accounts[idx].pageName = cleanName
            accounts[idx].pageAccessToken = tok
            saveAccounts()
            statusText = "✅ Đã cập nhật Page Facebook: \(cleanName)"
        } else {
            accounts.append(FacebookPageAccount(id: pid, pageName: cleanName, pageAccessToken: tok, isEnabled: true))
            saveAccounts()
            statusText = "✅ Đã thêm Page Facebook: \(cleanName) (Tổng \(accounts.count) trang)"
        }
        return true
    }

    func uploadVideoToEnabledPages(
        videoURL: URL,
        title: String,
        description: String,
        onPageStatus: ((String) -> Void)? = nil
    ) async -> [(pageName: String, url: String?, error: String?)] {
        let targets = enabledAccounts
        guard !targets.isEmpty else { return [] }
        var results: [(pageName: String, url: String?, error: String?)] = []
        for (idx, page) in targets.enumerated() {
            onPageStatus?("Đang đăng Facebook (\(idx + 1)/\(targets.count)): \(page.pageName)...")
            do {
                let link = try await Self.uploadVideoToFacebookPage(
                    videoURL: videoURL,
                    title: title,
                    description: description,
                    pageID: page.id,
                    pageAccessToken: page.pageAccessToken
                )
                results.append((pageName: page.pageName, url: link, error: nil))
            } catch {
                results.append((pageName: page.pageName, url: nil, error: error.localizedDescription))
            }
        }
        return results
    }

    // MARK: - Build Facebook Description (YouTube Description + Enabled YouTube Channel Links)
    nonisolated static func buildFacebookDescription(
        youtubeDescription: String,
        enabledChannels: [YouTubeChannelAccount]
    ) -> String {
        let base = youtubeDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !enabledChannels.isEmpty else {
            return base
        }

        var linkLines: [String] = []
        for ch in enabledChannels {
            let cleanHandle = ch.channelHandle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanHandle.isEmpty {
                let withAt = cleanHandle.hasPrefix("@") ? cleanHandle : "@\(cleanHandle)"
                linkLines.append("👉 \(ch.channelTitle): https://www.youtube.com/\(withAt)")
            } else if ch.id.hasPrefix("UC") {
                linkLines.append("👉 \(ch.channelTitle): https://www.youtube.com/channel/\(ch.id)")
            } else {
                let slug = ch.channelTitle.replacingOccurrences(of: " ", with: "")
                linkLines.append("👉 \(ch.channelTitle): https://www.youtube.com/@\(slug)")
            }
        }

        let ytSection = """
        🎬 Xem FULL tập mới nhất trên YouTube:
        \(linkLines.joined(separator: "\n"))
        """

        if base.isEmpty {
            return ytSection
        }
        return "\(base)\n\n\(ytSection)"
    }

    // MARK: - Dynamic 5s Facebook Outro Text ("Xem full trên kênh YouTube @<handle> hoặc link ở phần mô tả")
    nonisolated static func buildOutroBannerText(enabledChannels: [YouTubeChannelAccount]) -> (line1: String, handleLine: String, line2: String) {
        var handles: [String] = []
        for ch in enabledChannels {
            let rawH = ch.channelHandle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawH.isEmpty {
                handles.append(rawH.hasPrefix("@") ? rawH : "@\(rawH)")
            } else {
                let fallback = ch.channelTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !fallback.isEmpty {
                    handles.append(fallback.hasPrefix("@") ? fallback : "@\(fallback)")
                }
            }
        }
        let handleText = handles.isEmpty ? "@crabking" : handles.joined(separator: " • ")
        return (
            line1: "Xem full trên kênh YouTube",
            handleLine: handleText,
            line2: "hoặc link ở phần mô tả"
        )
    }

    // MARK: - Verify Facebook Page ID & Access Token
    func verifyPageCredentials(pageID: String, accessToken: String) async -> (ok: Bool, pageName: String, message: String) {
        let pid = pageID.trimmingCharacters(in: .whitespacesAndNewlines)
        let tok = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pid.isEmpty, !tok.isEmpty else {
            return (false, "", "Hãy nhập đủ Facebook Page ID và Page Access Token.")
        }
        guard var comps = URLComponents(string: "https://graph.facebook.com/v21.0/\(pid)") else {
            return (false, "", "Page ID không hợp lệ.")
        }
        comps.queryItems = [
            URLQueryItem(name: "fields", value: "id,name"),
            URLQueryItem(name: "access_token", value: tok)
        ]
        guard let url = comps.url else { return (false, "", "URL không hợp lệ.") }

        isBusy = true
        defer { isBusy = false }
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let name = json["name"] as? String {
                statusText = "✅ Đã kết nối Page Facebook: \(name)"
                return (true, name, statusText)
            }
            let errMsg = String(data: data, encoding: .utf8) ?? "Lỗi HTTP \(code)"
            statusText = "❌ Lỗi kết nối Page (\(code)): \(errMsg.prefix(120))"
            return (false, "", statusText)
        } catch {
            statusText = "❌ Lỗi mạng: \(error.localizedDescription)"
            return (false, "", statusText)
        }
    }

    // MARK: - Build Facebook Video (Highlight Cut + 5.0-Second Dynamic YouTube CTA Outro)
    nonisolated static func buildFacebookVideo(
        sourceVideoURL: URL,
        cutDuration: Double,
        thumbnailURL: URL?,
        enabledChannels: [YouTubeChannelAccount],
        outputURL: URL
    ) async throws -> URL {
        let outroLines = buildOutroBannerText(enabledChannels: enabledChannels)
        do {
            return try await buildFacebookVideoCore(
                sourceVideoURL: sourceVideoURL,
                cutDuration: cutDuration,
                thumbnailURL: thumbnailURL,
                outroLines: outroLines,
                outputURL: outputURL,
                targetBitrate: 1_650_000
            )
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            if let retry = try? await buildFacebookVideoCore(
                sourceVideoURL: sourceVideoURL,
                cutDuration: cutDuration,
                thumbnailURL: thumbnailURL,
                outroLines: outroLines,
                outputURL: outputURL,
                targetBitrate: 1_100_000
            ) {
                return retry
            }
            return sourceVideoURL
        }
    }

    nonisolated private static func buildFacebookVideoCore(
        sourceVideoURL: URL,
        cutDuration: Double,
        thumbnailURL: URL?,
        outroLines: (line1: String, handleLine: String, line2: String),
        outputURL: URL,
        targetBitrate: Int
    ) async throws -> URL {
        let srcAsset = AVURLAsset(url: sourceVideoURL)
        let fullDur = max(0.5, (try? await srcAsset.load(.duration).seconds) ?? cutDuration)
        let actualCut = min(fullDur, max(1.0, cutDuration))

        guard let srcV = try await srcAsset.loadTracks(withMediaType: .video).first else {
            throw NSError(domain: "Facebook", code: 10, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy track video gốc."])
        }
        let srcTransform = (try? await srcV.load(.preferredTransform)) ?? .identity
        let srcNatural = (try? await srcV.load(.naturalSize)) ?? CGSize(width: 1280, height: 720)
        let transformed = srcNatural.applying(srcTransform)
        let rawW = max(320.0, abs(transformed.width))
        let rawH = max(240.0, abs(transformed.height))

        let maxSide: CGFloat = 1280.0
        let scaleCap = min(1.0, maxSide / max(rawW, rawH))
        let outW = max(320, Int((rawW * scaleCap).rounded()) & ~1)
        let outH = max(240, Int((rawH * scaleCap).rounded()) & ~1)
        let renderSize = CGSize(width: outW, height: outH)

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = false

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: targetBitrate,
                AVVideoMaxKeyFrameIntervalKey: 60,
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
            throw NSError(domain: "Facebook", code: 11, userInfo: [NSLocalizedDescriptionKey: "Không tạo được luồng video Facebook."])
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
            throw writer.error ?? NSError(domain: "Facebook", code: 12, userInfo: [NSLocalizedDescriptionKey: "Không khởi chạy được bộ ghi video Facebook."])
        }
        writer.startSession(atSourceTime: .zero)

        let ciCtx = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: false])
        let blackCanvas = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: renderSize))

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
            guard writer.status == .writing, let pool = adaptor.pixelBufferPool else { return }
            var pbOpt: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOpt)
            guard let outPB = pbOpt else { return }
            ciCtx.render(ciImg, to: outPB, bounds: CGRect(origin: .zero, size: renderSize), colorSpace: CGColorSpaceCreateDeviceRGB())
            adaptor.append(outPB, withPresentationTime: pts)
        }

        func offsetAudioBuffer(_ sample: CMSampleBuffer, by delta: CMTime) -> CMSampleBuffer? {
            var count: CMItemCount = 0
            guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr,
                  count > 0 else { return nil }
            var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
            guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count, arrayToFill: &timings, entriesNeededOut: &count) == noErr else {
                return nil
            }
            for i in 0..<count {
                if timings[i].presentationTimeStamp.isValid {
                    timings[i].presentationTimeStamp = CMTimeAdd(timings[i].presentationTimeStamp, delta)
                }
                if timings[i].decodeTimeStamp.isValid {
                    timings[i].decodeTimeStamp = CMTimeAdd(timings[i].decodeTimeStamp, delta)
                }
            }
            var outBuf: CMSampleBuffer?
            CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault,
                sampleBuffer: sample,
                sampleTimingEntryCount: count,
                sampleTimingArray: &timings,
                sampleBufferOut: &outBuf
            )
            return outBuf
        }

        // Stage 1: Pump Main Cut Video + Audio
        let mainRange = CMTimeRange(start: .zero, duration: CMTime(seconds: actualCut, preferredTimescale: 600))
        let reader = try AVAssetReader(asset: srcAsset)
        reader.timeRange = mainRange

        let vOut = AVAssetReaderTrackOutput(track: srcV, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        vOut.alwaysCopiesSampleData = false
        reader.add(vOut)

        var aOut: AVAssetReaderTrackOutput? = nil
        if hasAudioInput, let aTrack = try? await srcAsset.loadTracks(withMediaType: .audio).first {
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
            throw reader.error ?? NSError(domain: "Facebook", code: 13, userInfo: [NSLocalizedDescriptionKey: "Không đọc được video gốc."])
        }

        let mainEndPTS: CMTime = await withCheckedContinuation { cont in
            let group = DispatchGroup()
            var maxVideoPTS = CMTime.zero
            var maxAudioPTS = CMTime.zero
            let ptsLock = NSLock()

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                var lastPTS = CMTime(seconds: -1, preferredTimescale: 600)
                while writer.status == .writing, let sample = vOut.copyNextSampleBuffer() {
                    autoreleasepool {
                        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sample)
                        guard rawPTS.seconds >= -0.01 else { return }
                        let finalPTS = max(.zero, rawPTS)
                        if finalPTS <= lastPTS { return }
                        lastPTS = finalPTS
                        if finalPTS.seconds < 0.12, let cover = coverCI {
                            renderCI(cover, at: finalPTS)
                        } else if let pb = CMSampleBufferGetImageBuffer(sample) {
                            let ciImg = makeFittedCI(from: pb, transform: srcTransform)
                            renderCI(ciImg, at: finalPTS)
                        }
                        ptsLock.lock()
                        if finalPTS > maxVideoPTS { maxVideoPTS = finalPTS }
                        ptsLock.unlock()
                    }
                }
            }

            if let ao = aOut {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { group.leave() }
                    while writer.status == .writing, let sample = ao.copyNextSampleBuffer() {
                        autoreleasepool {
                            while !audioInput.isReadyForMoreMediaData && writer.status == .writing {
                                Thread.sleep(forTimeInterval: 0.004)
                            }
                            guard writer.status == .writing else { return }
                            let endP = CMTimeAdd(
                                CMSampleBufferGetPresentationTimeStamp(sample),
                                CMSampleBufferGetDuration(sample)
                            )
                            audioInput.append(sample)
                            ptsLock.lock()
                            if endP.isValid && endP > maxAudioPTS { maxAudioPTS = endP }
                            ptsLock.unlock()
                        }
                    }
                }
            }

            group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                let endPTS = max(maxVideoPTS, maxAudioPTS)
                cont.resume(returning: endPTS > .zero ? endPTS : CMTime(seconds: actualCut, preferredTimescale: 600))
            }
        }

        // Stage 2: Append 5.0-Second Dynamic Facebook Outro (24fps = 120 frames, matching TikTokOutro vibe + custom YouTube @handle text!)
        let outroDuration: Double = 5.0
        let outroFPS: Int = 24
        let totalOutroFrames = Int(outroDuration * Double(outroFPS))
        let outroStartPTS = CMTimeAdd(mainEndPTS, CMTime(value: 1, timescale: 24))

        // Pump optional TikTokOutro.mp4 audio track (trimmed/looped to 5.0s) in parallel with 5s outro frames
        let bundledOutroURL = TikTokManager.bundledOutroURL()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()

            // Video frames for 5s Outro
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                // Pre-render 12 smooth animation phase frames (0.5s cycle) and reuse across 120 frames -> ultra-fast on iPhone!
                let cycleCount = 12
                var cachedFrames: [CIImage] = []
                cachedFrames.reserveCapacity(cycleCount)
                for c in 0..<cycleCount {
                    let phase = Double(c) / Double(cycleCount)
                    cachedFrames.append(Self.renderFacebookOutroFrame(size: renderSize, lines: outroLines, pulsePhase: phase))
                }
                for f in 0..<totalOutroFrames {
                    autoreleasepool {
                        guard writer.status == .writing else { return }
                        let pts = CMTimeAdd(outroStartPTS, CMTime(value: CMTimeValue(f), timescale: CMTimeScale(outroFPS)))
                        renderCI(cachedFrames[f % cycleCount], at: pts)
                    }
                }
            }

            // Audio for 5s Outro (reuse bundled TikTokOutro.mp4 audio if present)
            if hasAudioInput, let outroURL = bundledOutroURL {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { group.leave() }
                    let outroAsset = AVURLAsset(url: outroURL)
                    let sem = DispatchSemaphore(value: 0)
                    var outroAudioTrack: AVAssetTrack? = nil
                    var outroTrackDur: Double = 0
                    Task {
                        outroAudioTrack = try? await outroAsset.loadTracks(withMediaType: .audio).first
                        outroTrackDur = (try? await outroAsset.load(.duration).seconds) ?? 0
                        sem.signal()
                    }
                    sem.wait()
                    guard let oTrack = outroAudioTrack, outroTrackDur > 0.2 else { return }

                    var filledSec: Double = 0
                    while filledSec < outroDuration - 0.05 && writer.status == .writing {
                        let sliceDur = min(outroTrackDur, outroDuration - filledSec)
                        guard let oReader = try? AVAssetReader(asset: outroAsset) else { break }
                        oReader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: sliceDur, preferredTimescale: 600))
                        let oOut = AVAssetReaderTrackOutput(track: oTrack, outputSettings: [
                            AVFormatIDKey: kAudioFormatLinearPCM,
                            AVSampleRateKey: 44_100,
                            AVNumberOfChannelsKey: 2,
                            AVLinearPCMBitDepthKey: 16,
                            AVLinearPCMIsFloatKey: false,
                            AVLinearPCMIsBigEndianKey: false,
                            AVLinearPCMIsNonInterleaved: false
                        ])
                        oOut.alwaysCopiesSampleData = false
                        guard oReader.canAdd(oOut) else { break }
                        oReader.add(oOut)
                        guard oReader.startReading() else { break }

                        let delta = CMTimeAdd(outroStartPTS, CMTime(seconds: filledSec, preferredTimescale: 600))
                        while writer.status == .writing, let sample = oOut.copyNextSampleBuffer() {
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
                        filledSec += sliceDur
                    }
                }
            }

            group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                cont.resume()
            }
        }

        videoInput.markAsFinished()
        if hasAudioInput { audioInput.markAsFinished() }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writer.finishWriting { cont.resume() }
        }
        guard writer.status == .completed, FileManager.default.fileExists(atPath: outputURL.path) else {
            throw writer.error ?? NSError(domain: "Facebook", code: 14, userInfo: [NSLocalizedDescriptionKey: "Xuất video Facebook thất bại."])
        }
        return outputURL
    }

    /// Renders a crisp, neon-anime 5s Facebook Outro frame matching TikTokOutro's dark bold style
    nonisolated private static func renderFacebookOutroFrame(
        size: CGSize,
        lines: (line1: String, handleLine: String, line2: String),
        pulsePhase: Double
    ) -> CIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let pulse = CGFloat(0.5 + 0.5 * sin(pulsePhase * Double.pi * 2.0))

        let uiImg = renderer.image { ctx in
            let cg = ctx.cgContext
            let rect = CGRect(origin: .zero, size: size)

            // 1. Dark Neon Anime Gradient Backdrop
            let colors = [
                UIColor(red: 0.03, green: 0.05, blue: 0.14, alpha: 1.0).cgColor,
                UIColor(red: 0.08, green: 0.03, blue: 0.18, alpha: 1.0).cgColor,
                UIColor(red: 0.02, green: 0.02, blue: 0.06, alpha: 1.0).cgColor
            ] as CFArray
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.52, 1.0]) {
                cg.drawLinearGradient(grad, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }

            // 2. Subtle pulsing neon aura behind center card
            let glowRadius = min(size.width, size.height) * (0.42 + 0.06 * pulse)
            let glowColors = [
                UIColor(red: 1.0, green: 0.12, blue: 0.25, alpha: 0.28 + 0.14 * pulse).cgColor,
                UIColor(red: 0.03, green: 0.48, blue: 1.0, alpha: 0.14).cgColor,
                UIColor.clear.cgColor
            ] as CFArray
            if let rad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: glowColors, locations: [0.0, 0.55, 1.0]) {
                let center = CGPoint(x: size.width / 2.0, y: size.height / 2.0)
                cg.drawRadialGradient(rad, startCenter: center, startRadius: 10, endCenter: center, endRadius: glowRadius, options: [])
            }

            // 3. Center Glass Card
            let cardW = size.width * 0.84
            let cardH = size.height * 0.62
            let cardRect = CGRect(x: (size.width - cardW) / 2.0, y: (size.height - cardH) / 2.0, width: cardW, height: cardH)
            let cardPath = UIBezierPath(roundedRect: cardRect, cornerRadius: max(22, size.height * 0.04))
            UIColor(red: 0.05, green: 0.06, blue: 0.11, alpha: 0.78).setFill()
            cardPath.fill()
            UIColor(red: 1.0, green: 0.22, blue: 0.35, alpha: 0.65 + 0.25 * pulse).setStroke()
            cardPath.lineWidth = max(3.0, size.height * 0.006)
            cardPath.stroke()

            // 4. Red YouTube Play Badge at top of card
            let badgeW = min(size.width, size.height) * 0.17
            let badgeH = badgeW * 0.70
            let badgeRect = CGRect(
                x: (size.width - badgeW) / 2.0,
                y: cardRect.minY + cardH * 0.10,
                width: badgeW,
                height: badgeH
            )
            let badgePath = UIBezierPath(roundedRect: badgeRect, cornerRadius: badgeH * 0.26)
            UIColor(red: 0.95, green: 0.08, blue: 0.14, alpha: 1.0).setFill()
            badgePath.fill()

            let tri = UIBezierPath()
            let tx = badgeRect.midX - badgeW * 0.11
            let ty = badgeRect.midY
            let th = badgeH * 0.28
            tri.move(to: CGPoint(x: tx, y: ty - th))
            tri.addLine(to: CGPoint(x: tx + badgeW * 0.27, y: ty))
            tri.addLine(to: CGPoint(x: tx, y: ty + th))
            tri.close()
            UIColor.white.setFill()
            tri.fill()

            // 5. Crisp Typography
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            para.lineBreakMode = .byWordWrapping

            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.9)
            shadow.shadowOffset = CGSize(width: 2, height: 3)
            shadow.shadowBlurRadius = 6

            let f1 = max(24, min(size.width * 0.040, size.height * 0.062))
            let fHandle = max(28, min(size.width * 0.052, size.height * 0.082))
            let f2 = max(22, min(size.width * 0.036, size.height * 0.056))

            let attrs1: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: f1, weight: .heavy),
                .foregroundColor: UIColor.white,
                .paragraphStyle: para,
                .shadow: shadow
            ]
            let attrsHandle: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: fHandle, weight: .black),
                .foregroundColor: UIColor(red: 1.0, green: 0.85, blue: 0.18, alpha: 1.0),
                .strokeColor: UIColor.black,
                .strokeWidth: -3.0,
                .paragraphStyle: para,
                .shadow: shadow
            ]
            let attrs2: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: f2, weight: .bold),
                .foregroundColor: UIColor(red: 0.65, green: 0.92, blue: 1.0, alpha: 1.0),
                .paragraphStyle: para,
                .shadow: shadow
            ]

            let textPad = cardW * 0.06
            let textW = cardW - textPad * 2
            let y1 = badgeRect.maxY + cardH * 0.08
            NSString(string: lines.line1).draw(
                in: CGRect(x: cardRect.minX + textPad, y: y1, width: textW, height: f1 * 1.6),
                withAttributes: attrs1
            )

            let yHandle = y1 + f1 * 1.45
            NSString(string: lines.handleLine).draw(
                in: CGRect(x: cardRect.minX + textPad, y: yHandle, width: textW, height: fHandle * 1.8),
                withAttributes: attrsHandle
            )

            let y2 = yHandle + fHandle * 1.45
            let bounceY = sin(pulsePhase * Double.pi * 2.0) * 5.0
            NSString(string: "▼ \(lines.line2) ▼").draw(
                in: CGRect(x: cardRect.minX + textPad, y: y2 + CGFloat(bounceY), width: textW, height: f2 * 1.8),
                withAttributes: attrs2
            )

            _ = rect
        }

        return CIImage(image: uiImg) ?? CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
    }

    // MARK: - Auto-Upload Video to Facebook Page via Graph API (Resumable Chunked Upload)
    nonisolated static func uploadVideoToFacebookPage(
        videoURL: URL,
        title: String,
        description: String,
        pageID: String,
        pageAccessToken: String
    ) async throws -> String {
        let pid = pageID.trimmingCharacters(in: .whitespacesAndNewlines)
        let tok = pageAccessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pid.isEmpty, !tok.isEmpty else {
            throw NSError(domain: "Facebook", code: 401, userInfo: [NSLocalizedDescriptionKey: "Chưa nhập Facebook Page ID / Page Access Token."])
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: videoURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 0 else {
            throw NSError(domain: "Facebook", code: 400, userInfo: [NSLocalizedDescriptionKey: "File video Facebook bị rỗng."])
        }

        guard let endpoint = URL(string: "https://graph-video.facebook.com/v21.0/\(pid)/videos") else {
            throw NSError(domain: "Facebook", code: 400, userInfo: [NSLocalizedDescriptionKey: "URL Graph API không hợp lệ."])
        }

        // Phase 1: START resumable session
        var startReq = URLRequest(url: endpoint)
        startReq.httpMethod = "POST"
        startReq.timeoutInterval = 30
        startReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        startReq.httpBody = formEncode([
            "upload_phase": "start",
            "file_size": "\(fileSize)",
            "access_token": tok
        ]).data(using: .utf8)

        let (startData, startResp) = try await URLSession.shared.data(for: startReq)
        guard let startHTTP = startResp as? HTTPURLResponse, (200...299).contains(startHTTP.statusCode),
              let startJSON = try? JSONSerialization.jsonObject(with: startData) as? [String: Any],
              let sessionID = startJSON["upload_session_id"] as? String else {
            let msg = String(data: startData, encoding: .utf8) ?? "Không mở được phiên đăng Facebook"
            throw NSError(domain: "Facebook", code: 402, userInfo: [NSLocalizedDescriptionKey: "Facebook từ chối mở phiên: \(msg.prefix(140))"])
        }

        let videoID = (startJSON["video_id"] as? String) ?? ""
        var startOffset = Int64((startJSON["start_offset"] as? String) ?? "0") ?? 0
        var endOffset = Int64((startJSON["end_offset"] as? String) ?? "\(min(fileSize, 4_194_304))") ?? min(fileSize, 4_194_304)

        // Phase 2: TRANSFER chunks (streaming from disk so iPhone RAM stays tiny!)
        let handle = try FileHandle(forReadingFrom: videoURL)
        defer { try? handle.close() }

        while startOffset < fileSize {
            try Task.checkCancellation()
            let chunkLen = Int(max(1, min(endOffset - startOffset, fileSize - startOffset)))
            try handle.seek(toOffset: UInt64(startOffset))
            let chunkData = handle.readData(ofLength: chunkLen)
            if chunkData.isEmpty { break }

            let boundary = "Boundary-\(UUID().uuidString)"
            var body = Data()
            func addField(_ name: String, _ value: String) {
                body.append("--\(boundary)\r\n".data(using: .utf8)!)
                body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
                body.append("\(value)\r\n".data(using: .utf8)!)
            }
            addField("upload_phase", "transfer")
            addField("upload_session_id", sessionID)
            addField("start_offset", "\(startOffset)")
            addField("access_token", tok)
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"video_file_chunk\"; filename=\"chunk.mp4\"\r\n".data(using: .utf8)!)
            body.append("Content-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
            body.append(chunkData)
            body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

            var xferReq = URLRequest(url: endpoint)
            xferReq.httpMethod = "POST"
            xferReq.timeoutInterval = 120
            xferReq.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            xferReq.httpBody = body

            let (xData, xResp) = try await URLSession.shared.data(for: xferReq)
            guard let xHTTP = xResp as? HTTPURLResponse, (200...299).contains(xHTTP.statusCode),
                  let xJSON = try? JSONSerialization.jsonObject(with: xData) as? [String: Any] else {
                let msg = String(data: xData, encoding: .utf8) ?? "Lỗi gửi chunk Facebook"
                throw NSError(domain: "Facebook", code: 403, userInfo: [NSLocalizedDescriptionKey: "Lỗi tải video lên Facebook: \(msg.prefix(120))"])
            }
            let nextStart = Int64((xJSON["start_offset"] as? String) ?? "\(fileSize)") ?? fileSize
            let nextEnd = Int64((xJSON["end_offset"] as? String) ?? "\(fileSize)") ?? fileSize
            if nextStart <= startOffset { break }
            startOffset = nextStart
            endOffset = nextEnd
        }

        // Phase 3: FINISH & PUBLISH
        var finReq = URLRequest(url: endpoint)
        finReq.httpMethod = "POST"
        finReq.timeoutInterval = 45
        finReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        finReq.httpBody = formEncode([
            "upload_phase": "finish",
            "upload_session_id": sessionID,
            "title": title,
            "description": description,
            "published": "true",
            "access_token": tok
        ]).data(using: .utf8)

        let (finData, finResp) = try await URLSession.shared.data(for: finReq)
        guard let finHTTP = finResp as? HTTPURLResponse, (200...299).contains(finHTTP.statusCode) else {
            let msg = String(data: finData, encoding: .utf8) ?? "Lỗi hoàn tất đăng Facebook"
            throw NSError(domain: "Facebook", code: 404, userInfo: [NSLocalizedDescriptionKey: "Facebook không xuất bản được: \(msg.prefix(140))"])
        }
        if !videoID.isEmpty {
            return "https://www.facebook.com/\(pid)/videos/\(videoID)"
        }
        return "https://www.facebook.com/\(pid)/videos"
    }

    nonisolated private static func formEncode(_ params: [String: String]) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        return params.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
    }
}
