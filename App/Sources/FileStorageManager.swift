import Foundation
import AVFoundation
import Photos
import SwiftUI

@MainActor
final class FileStorageManager: ObservableObject {
    static let shared = FileStorageManager()

    @Published var completedVideos: [SavedMediaItem] = []
    @Published var tiktokVideos: [SavedMediaItem] = []
    @Published var facebookVideos: [SavedMediaItem] = []
    @Published var downloadedVideos: [SavedMediaItem] = []
    @Published var subtitleFiles: [SavedMediaItem] = []
    @Published var totalUsedBytes: Int64 = 0
    @Published var tempCacheBytes: Int64 = 0
    @Published var selectedTab: Int = 0
    @Published var pendingStudioVideoURL: URL?
    @Published var pendingStudioTitle: String?
    @Published var pendingStudioEpisode: String?

    private let metaMapKey = "downloadedVideoMetaMap_v1"

    func saveDownloadedMeta(fileName: String, title: String, episode: String) {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanEp = episode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty || !cleanEp.isEmpty else { return }
        var map = (UserDefaults.standard.dictionary(forKey: metaMapKey) as? [String: [String: String]]) ?? [:]
        map[fileName] = ["title": cleanTitle, "episode": cleanEp]
        UserDefaults.standard.set(map, forKey: metaMapKey)
    }

    func loadDownloadedMeta(fileName: String) -> (title: String, episode: String)? {
        guard let map = UserDefaults.standard.dictionary(forKey: metaMapKey) as? [String: [String: String]],
              let entry = map[fileName] else { return nil }
        return (entry["title"] ?? "", entry["episode"] ?? "")
    }

    let documentsURL: URL
    let completedFolderURL: URL
    let tiktokFolderURL: URL
    let facebookFolderURL: URL
    let subtitlesFolderURL: URL
    let thumbnailsFolderURL: URL
    let douyinFolderURL: URL
    let tempFolderURL: URL

    private init() {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.documentsURL = docs
        self.completedFolderURL = docs.appendingPathComponent(LibraryFolder.completed.rawValue, isDirectory: true)
        self.tiktokFolderURL = docs.appendingPathComponent("TikTok Đã Cắt", isDirectory: true)
        self.facebookFolderURL = docs.appendingPathComponent("Facebook Đã Cắt", isDirectory: true)
        self.subtitlesFolderURL = docs.appendingPathComponent(LibraryFolder.subtitles.rawValue, isDirectory: true)
        self.thumbnailsFolderURL = docs.appendingPathComponent("Thumbnails", isDirectory: true)
        self.douyinFolderURL = docs.appendingPathComponent("Douyin Đã Tải", isDirectory: true)
        self.tempFolderURL = docs.appendingPathComponent("Tạm", isDirectory: true)

        ensureFoldersExist()
        refresh()
    }

    func ensureFoldersExist() {
        let fm = FileManager.default
        for folder in [completedFolderURL, tiktokFolderURL, facebookFolderURL, subtitlesFolderURL, thumbnailsFolderURL, douyinFolderURL, tempFolderURL] {
            if !fm.fileExists(atPath: folder.path) {
                try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            }
        }
    }

    func refresh() {
        ensureFoldersExist()
        let compURL = completedFolderURL
        let ttURL = tiktokFolderURL
        let fbURL = facebookFolderURL
        let dlURL = douyinFolderURL
        let subURL = subtitlesFolderURL
        let tmpURL = tempFolderURL
        Task.detached(priority: .userInitiated) {
            let videos = Self.scanFolder(compURL, folder: .completed)
            let ttVideos = Self.scanFolder(ttURL, folder: .tiktok)
            let fbVideos = Self.scanFolder(fbURL, folder: .facebook)
            let downloads = Self.scanFolder(dlURL, folder: .downloaded)
            let subs = Self.scanFolder(subURL, folder: .subtitles)
            let tempBytes = Self.folderSize(tmpURL)
            let totalBytes = videos.reduce(0) { $0 + $1.sizeBytes }
                + ttVideos.reduce(0) { $0 + $1.sizeBytes }
                + downloads.reduce(0) { $0 + $1.sizeBytes }
                + subs.reduce(0) { $0 + $1.sizeBytes }
                + tempBytes

            await MainActor.run {
                self.completedVideos = videos
                self.tiktokVideos = ttVideos
                self.facebookVideos = fbVideos
                self.downloadedVideos = downloads
                self.subtitleFiles = subs
                self.tempCacheBytes = tempBytes
                self.totalUsedBytes = totalBytes
            }
        }
    }

    nonisolated private static func scanFolder(_ dir: URL, folder: LibraryFolder) -> [SavedMediaItem] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var items: [SavedMediaItem] = []
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let size = Int64(values?.fileSize ?? 0)
            let date = values?.creationDate ?? Date()
            var duration: Double = 0
            if folder == .completed || folder == .downloaded || folder == .tiktok || folder == .facebook {
                let asset = AVURLAsset(url: url)
                let cm = asset.duration
                if cm.isNumeric && cm.seconds.isFinite {
                    duration = cm.seconds
                }
            }
            items.append(SavedMediaItem(
                id: UUID(),
                url: url,
                name: url.lastPathComponent,
                sizeBytes: size,
                createdAt: date,
                durationSeconds: duration,
                folder: folder
            ))
        }
        return items.sorted { $0.createdAt > $1.createdAt }
    }

    nonisolated private static func folderSize(_ dir: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    func deleteItems(_ items: [SavedMediaItem]) {
        let fm = FileManager.default
        for item in items { try? fm.removeItem(at: item.url) }
        refresh()
    }

    func deleteItem(_ item: SavedMediaItem) {
        try? FileManager.default.removeItem(at: item.url)
        refresh()
    }

    func deleteAll(in folder: LibraryFolder) {
        let target: URL
        switch folder {
        case .completed: target = completedFolderURL
        case .tiktok: target = tiktokFolderURL
        case .facebook: target = facebookFolderURL
        case .downloaded: target = douyinFolderURL
        case .subtitles: target = subtitlesFolderURL
        }
        let fm = FileManager.default
        if let urls = try? fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil) {
            for u in urls { try? fm.removeItem(at: u) }
        }
        refresh()
    }

    func clearTempCache() {
        let fm = FileManager.default
        if let urls = try? fm.contentsOfDirectory(at: tempFolderURL, includingPropertiesForKeys: nil) {
            for u in urls { try? fm.removeItem(at: u) }
        }
        refresh()
    }

    func saveToPhotos(videoURL: URL) async throws {
        let status: PHAuthorizationStatus = await withCheckedContinuation { cont in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { st in cont.resume(returning: st) }
        }
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "CuaVietsub", code: 403, userInfo: [NSLocalizedDescriptionKey: "Chưa cấp quyền lưu vào Thư viện Ảnh."])
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: videoURL)
        }
    }

    func uniqueOutputURL(baseName: String, ext: String, in folder: LibraryFolder) -> URL {
        let dir: URL
        switch folder {
        case .completed: dir = completedFolderURL
        case .tiktok: dir = tiktokFolderURL
        case .facebook: dir = facebookFolderURL
        case .downloaded: dir = douyinFolderURL
        case .subtitles: dir = subtitlesFolderURL
        }
        let cleanBase = baseName
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        var candidate = dir.appendingPathComponent("\(cleanBase).\(ext)")
        var index = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(cleanBase)_\(index).\(ext)")
            index += 1
        }
        return candidate
    }
}
