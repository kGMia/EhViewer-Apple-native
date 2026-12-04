//
//  GalleryZipExporter.swift
//  ehviewer apple
//
//  将已完成下载的画廊打包为纯图片 ZIP（不含 .ehviewer 等下载元数据），
//  支持同名画廊防覆盖命名与隔空投送 / 系统分享。
//

import Foundation
import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers
import EhDownload
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

nonisolated enum GalleryZipExporter {
    enum ExportError: LocalizedError {
        case directoryNotFound
        case noImagesFound
        case archivingFailed(String)

        var errorDescription: String? {
            switch self {
            case .directoryNotFound:
                return "未找到该画廊的本地下载目录。"
            case .noImagesFound:
                return "下载目录中未找到可分享的图片文件。"
            case .archivingFailed(let detail):
                return "生成 ZIP 压缩包失败：\(detail)"
            }
        }
    }

    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "heic", "avif", "bmp", "tif", "tiff"
    ]

    /// 将指定画廊目录中的图片打包为纯图片 ZIP，返回可用于分享或保存的临时文件 URL。
    /// 同名画廊会附带 GID 与防冲突序号，不会覆盖此前导出的 ZIP。
    static func createPureImageZip(
        from sourceDirectory: URL,
        gid: Int64,
        title: String
    ) throws -> URL {
        let fileManager = FileManager.default
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: sourceDirectory.path, isDirectory: &isDir),
              isDir.boolValue else {
            throw ExportError.directoryNotFound
        }

        let entries = try fileManager.contentsOfDirectory(
            at: sourceDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )

        let imageFiles = entries
            .filter { url in
                guard !url.lastPathComponent.hasPrefix(".") else { return false }
                let ext = url.pathExtension.lowercased()
                guard imageExtensions.contains(ext) else { return false }
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
                return values?.isRegularFile == true
            }
            .sorted { lhs, rhs in
                lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
            }

        guard !imageFiles.isEmpty else {
            throw ExportError.noImagesFound
        }

        let sanitizedTitle = sanitizedArchiveStem(title: title, gid: gid)
        let stagingRoot = fileManager.temporaryDirectory
            .appendingPathComponent("EhViewerZipStaging-\(UUID().uuidString)", isDirectory: true)
        let stagingFolder = stagingRoot.appendingPathComponent(sanitizedTitle, isDirectory: true)

        try fileManager.createDirectory(at: stagingFolder, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: stagingRoot) }

        for fileURL in imageFiles {
            let destination = stagingFolder.appendingPathComponent(fileURL.lastPathComponent)
            do {
                try fileManager.linkItem(at: fileURL, to: destination)
            } catch {
                try fileManager.copyItem(at: fileURL, to: destination)
            }
        }

        let exportsDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("EhViewerExports", isDirectory: true)
        try fileManager.createDirectory(at: exportsDirectory, withIntermediateDirectories: true)

        let outputURL = uniqueZipURL(in: exportsDirectory, stem: sanitizedTitle)

        var coordinatorError: NSError?
        var copyError: Error?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(
            readingItemAt: stagingFolder,
            options: .forUploading,
            error: &coordinatorError
        ) { zippedURL in
            do {
                if fileManager.fileExists(atPath: outputURL.path) {
                    try fileManager.removeItem(at: outputURL)
                }
                try fileManager.copyItem(at: zippedURL, to: outputURL)
            } catch {
                copyError = error
            }
        }

        if let coordinatorError {
            throw ExportError.archivingFailed(coordinatorError.localizedDescription)
        }
        if let copyError {
            throw ExportError.archivingFailed(copyError.localizedDescription)
        }

        return outputURL
    }

    static func sanitizedArchiveStem(title: String, gid: Int64) -> String {
        let cleaned = DownloadManager.sanitizeFilename(title)
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let stem = cleaned.isEmpty ? "Gallery" : String(cleaned.prefix(96))
        return "\(stem) [\(gid)]"
    }

    static func uniqueZipURL(in directory: URL, stem: String) -> URL {
        let fileManager = FileManager.default
        var candidate = directory.appendingPathComponent("\(stem).zip")
        var suffix = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(stem) (\(suffix)).zip")
            suffix += 1
        }
        return candidate
    }
}

nonisolated struct TransferableGalleryArchive: Transferable, Sendable {
    let gid: Int64
    let title: String
    let directory: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .zip) { archive in
            let zipURL = try await Task.detached(priority: .userInitiated) {
                try GalleryZipExporter.createPureImageZip(
                    from: archive.directory,
                    gid: archive.gid,
                    title: archive.title
                )
            }.value
            return SentTransferredFile(zipURL)
        }
        .suggestedFileName { archive in
            "\(GalleryZipExporter.sanitizedArchiveStem(title: archive.title, gid: archive.gid)).zip"
        }
    }
}

struct ShareableZipItem: Identifiable {
    let id = UUID()
    let url: URL
}

#if os(iOS)
struct SystemShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = controller.popoverPresentationController, popover.sourceView == nil {
            let windowScene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
                ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            if let rootView = windowScene?.keyWindow?.rootViewController?.view {
                popover.sourceView = rootView
                popover.sourceRect = CGRect(x: rootView.bounds.midX, y: rootView.bounds.midY, width: 1, height: 1)
                popover.permittedArrowDirections = []
            }
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#elseif os(macOS)
@MainActor
enum MacSharePresenter {
    static func presentSharePicker(for url: URL) {
        let picker = NSSharingServicePicker(items: [url])
        if let event = NSApp.currentEvent,
           let eventWindow = event.window,
           let contentView = eventWindow.contentView {
            let pt = contentView.convert(event.locationInWindow, from: nil)
            let anchorRect = NSRect(x: pt.x, y: pt.y, width: 1, height: 1)
            picker.show(relativeTo: anchorRect, of: contentView, preferredEdge: .minY)
            return
        }
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
              let contentView = window.contentView else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return
        }
        let anchorRect = NSRect(
            x: contentView.bounds.midX,
            y: contentView.bounds.midY,
            width: 1,
            height: 1
        )
        picker.show(relativeTo: anchorRect, of: contentView, preferredEdge: .minY)
    }
}
#endif
