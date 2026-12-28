import UniformTypeIdentifiers
import SwiftUI
import PhotosUI
import AVFoundation
import UIKit

struct VideoPhotoPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    var onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onError: onError)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .videos
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPick: (URL) -> Void
        let onError: (String) -> Void

        init(onPick: @escaping (URL) -> Void, onError: @escaping (String) -> Void) {
            self.onPick = onPick
            self.onError = onError
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider else { return }
            let typeId = UTType.movie.identifier
            guard provider.hasItemConformingToTypeIdentifier(typeId) else {
                DispatchQueue.main.async { self.onError("Tệp đã chọn không phải định dạng video hợp lệ.") }
                return
            }

            provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, error in
                if let error {
                    DispatchQueue.main.async { self.onError("Không thể tải video: \(error.localizedDescription)") }
                    return
                }
                guard let url else { return }
                let fm = FileManager.default
                let tempDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
                    .appendingPathComponent("Tạm", isDirectory: true)
                try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let dest = tempDir.appendingPathComponent("input_\(UUID().uuidString.prefix(6))_\(url.lastPathComponent)")
                do {
                    if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                    try fm.copyItem(at: url, to: dest)
                    DispatchQueue.main.async { self.onPick(dest) }
                } catch {
                    DispatchQueue.main.async { self.onError("Lỗi sao chép video: \(error.localizedDescription)") }
                }
            }
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

enum ThumbnailHelper {
    static func generateThumbnail(for url: URL) async -> UIImage? {
        await Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 640, height: 360)
            let time = CMTime(seconds: 1.0, preferredTimescale: 600)
            if let cg = try? gen.copyCGImage(at: time, actualTime: nil) {
                return UIImage(cgImage: cg)
            }
            if let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) {
                return UIImage(cgImage: cg)
            }
            return nil
        }.value
    }
}

struct VideoDocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    var onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onError: onError)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .audiovisualContent, .item]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onError: (String) -> Void

        init(onPick: @escaping (URL) -> Void, onError: @escaping (String) -> Void) {
            self.onPick = onPick
            self.onError = onError
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let picked = urls.first else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                let accessed = picked.startAccessingSecurityScopedResource()
                defer { if accessed { picked.stopAccessingSecurityScopedResource() } }

                let fm = FileManager.default
                let tempDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
                    .appendingPathComponent("Tạm", isDirectory: true)
                try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

                let ext = picked.pathExtension.isEmpty ? "mp4" : picked.pathExtension
                let safeBase = picked.deletingPathExtension().lastPathComponent
                let dest = tempDir.appendingPathComponent("input_\(UUID().uuidString.prefix(6))_\(safeBase).\(ext)")
                do {
                    if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                    try fm.copyItem(at: picked, to: dest)
                    DispatchQueue.main.async { self.onPick(dest) }
                } catch {
                    DispatchQueue.main.async { self.onError("Không thể đọc tệp video: \(error.localizedDescription)") }
                }
            }
        }
    }
}


struct ImagePhotoPicker: UIViewControllerRepresentable {
    var onPick: (UIImage) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPick: (UIImage) -> Void

        init(onPick: @escaping (UIImage) -> Void) {
            self.onPick = onPick
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider,
                  provider.canLoadObject(ofClass: UIImage.self) else { return }
            provider.loadObject(ofClass: UIImage.self) { obj, _ in
                if let img = obj as? UIImage {
                    DispatchQueue.main.async {
                        self.onPick(img)
                    }
                }
            }
        }
    }
}


struct AudioDocumentPicker: UIViewControllerRepresentable {
    var onPick: ([BackgroundMusicTrack]) -> Void
    var onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onError: onError)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = [.audio, .mp3, .mpeg4Audio, .wav, .aiff]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([BackgroundMusicTrack]) -> Void
        let onError: (String) -> Void

        init(onPick: @escaping ([BackgroundMusicTrack]) -> Void, onError: @escaping (String) -> Void) {
            self.onPick = onPick
            self.onError = onError
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !urls.isEmpty else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                let fm = FileManager.default
                let musicDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
                    .appendingPathComponent("NhacNen", isDirectory: true)
                try? fm.createDirectory(at: musicDir, withIntermediateDirectories: true)

                var added: [BackgroundMusicTrack] = []
                for picked in urls {
                    let accessed = picked.startAccessingSecurityScopedResource()
                    defer { if accessed { picked.stopAccessingSecurityScopedResource() } }

                    let ext = picked.pathExtension.isEmpty ? "m4a" : picked.pathExtension
                    let rawTitle = picked.deletingPathExtension().lastPathComponent
                    let safeName = "user_\(UUID().uuidString.prefix(6))_\(rawTitle).\(ext)"
                    let dest = musicDir.appendingPathComponent(safeName)
                    do {
                        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                        try fm.copyItem(at: picked, to: dest)
                        added.append(BackgroundMusicTrack(
                            id: UUID().uuidString,
                            title: rawTitle,
                            fileName: safeName,
                            isBundled: false
                        ))
                    } catch {
                        DispatchQueue.main.async {
                            self.onError("Không thể thêm nhạc \(rawTitle): \(error.localizedDescription)")
                        }
                    }
                }
                if !added.isEmpty {
                    DispatchQueue.main.async {
                        self.onPick(added)
                    }
                }
            }
        }
    }
}


struct SRTDocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL, String) -> Void
    var onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onError: onError)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = [.plainText, .utf8PlainText, .text, .data, .item]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL, String) -> Void
        let onError: (String) -> Void

        init(onPick: @escaping (URL, String) -> Void, onError: @escaping (String) -> Void) {
            self.onPick = onPick
            self.onError = onError
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let picked = urls.first else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                let accessed = picked.startAccessingSecurityScopedResource()
                defer { if accessed { picked.stopAccessingSecurityScopedResource() } }

                let fm = FileManager.default
                let tempDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
                    .appendingPathComponent("Tạm", isDirectory: true)
                try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

                let origName = picked.lastPathComponent
                let dest = tempDir.appendingPathComponent("srt_\(UUID().uuidString.prefix(6))_\(origName)")
                do {
                    if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                    try fm.copyItem(at: picked, to: dest)
                    DispatchQueue.main.async { self.onPick(dest, origName) }
                } catch {
                    DispatchQueue.main.async { self.onError("Không thể đọc file SRT: \(error.localizedDescription)") }
                }
            }
        }
    }
}
