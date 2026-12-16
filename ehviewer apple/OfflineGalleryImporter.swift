//
//  OfflineGalleryImporter.swift
//  ehviewer apple
//
//  支持从本地图片文件夹、ZIP 或 CBZ 压缩包导入离线画廊，
//  直接复用现有下载目录结构与阅读器本地加载管线。
//

import Foundation
import UniformTypeIdentifiers
import zlib
import EhModels
import EhDownload
import EhSpider

nonisolated enum OfflineGalleryImporter {
    static let cbzContentType: UTType = UTType(filenameExtension: "cbz") ?? .zip
    static let supportedContentTypes: [UTType] = [.folder, .zip, cbzContentType]

    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "heic", "avif", "bmp"
    ]

    enum ImportError: LocalizedError {
        case accessDenied
        case unsupportedFormat
        case noImagesFound
        case invalidArchive(String)

        var errorDescription: String? {
            switch self {
            case .accessDenied:
                return "无法访问所选文件或文件夹。"
            case .unsupportedFormat:
                return "仅支持图片文件夹、ZIP 或 CBZ 压缩包。"
            case .noImagesFound:
                return "所选目录或压缩包中未找到受支持的图片文件。"
            case .invalidArchive(let detail):
                return "解析压缩包失败：\(detail)"
            }
        }
    }

    struct ImportedGallerySummary: Sendable {
        let gid: Int64
        let title: String
        let pageCount: Int
    }

    struct BatchImportSummary: Sendable {
        let imported: [ImportedGallerySummary]
        let failures: [(name: String, reason: String)]

        var totalPages: Int {
            imported.reduce(0) { $0 + $1.pageCount }
        }
    }

    static func importItems(from urls: [URL], label: String? = nil) async -> BatchImportSummary {
        var imported: [ImportedGallerySummary] = []
        var failures: [(name: String, reason: String)] = []

        for url in urls {
            let displayName = url.lastPathComponent
            do {
                let summary = try await importSingleItem(from: url, label: label)
                imported.append(summary)
            } catch {
                failures.append((name: displayName, reason: error.localizedDescription))
            }
        }

        return BatchImportSummary(imported: imported, failures: failures)
    }

    static func importSingleItem(from url: URL, label: String? = nil) async throws -> ImportedGallerySummary {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

        let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
        let isDirectory = values?.isDirectory == true
        let ext = url.pathExtension.lowercased()

        guard isDirectory || ext == "zip" || ext == "cbz" else {
            throw ImportError.unsupportedFormat
        }

        let gid = await DownloadManager.shared.nextOfflineImportGID()
        let rawTitle = isDirectory
            ? url.lastPathComponent
            : url.deletingPathExtension().lastPathComponent
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "离线导入 \(abs(gid))"
            : rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)

        let destinationDir = DownloadManager.shared.galleryDirectory(gid: gid, title: title)

        let (pageCount, firstPageURL): (Int, URL) = try await Task.detached(priority: .userInitiated) {
            if isDirectory {
                return try importFromFolder(url, to: destinationDir)
            } else {
                return try importFromArchive(url, to: destinationDir)
            }
        }.value

        var spiderInfo = SpiderInfo()
        spiderInfo.startPage = 0
        spiderInfo.gid = gid
        spiderInfo.token = "offline"
        spiderInfo.pages = pageCount
        try SpiderInfoFile.write(spiderInfo, to: destinationDir)

        let gallery = GalleryInfo(
            gid: gid,
            token: "offline",
            title: title,
            thumb: firstPageURL.absoluteString,
            category: .misc,
            pages: pageCount
        )
        try await DownloadManager.shared.registerImportedGallery(gallery, label: label)

        return ImportedGallerySummary(gid: gid, title: title, pageCount: pageCount)
    }

    // MARK: - 文件夹导入

    private static func importFromFolder(_ folderURL: URL, to destinationDir: URL) throws -> (Int, URL) {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            throw ImportError.accessDenied
        }

        var sourceImages: [URL] = []
        for case let fileURL as URL in enumerator {
            if fileURL.pathComponents.contains("__MACOSX") { continue }
            let ext = fileURL.pathExtension.lowercased()
            guard imageExtensions.contains(ext) else { continue }
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            sourceImages.append(fileURL)
        }

        sourceImages.sort { lhs, rhs in
            lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }

        guard !sourceImages.isEmpty else {
            throw ImportError.noImagesFound
        }

        // 只在新建的目录内写入和回滚，避免覆盖尚未恢复的离线作品。
        try fileManager.createDirectory(at: destinationDir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: destinationDir, withIntermediateDirectories: false)

        var firstPageURL: URL?
        do {
            for (index, sourceURL) in sourceImages.enumerated() {
                let normalizedExt = normalizedExtension(sourceURL.pathExtension)
                let targetFilename = String(format: "%08d.%@", index + 1, normalizedExt)
                let targetURL = destinationDir.appendingPathComponent(targetFilename)
                try fileManager.copyItem(at: sourceURL, to: targetURL)
                if index == 0 {
                    firstPageURL = targetURL
                }
            }
        } catch {
            try? fileManager.removeItem(at: destinationDir)
            throw error
        }

        guard let firstPageURL else {
            throw ImportError.noImagesFound
        }
        return (sourceImages.count, firstPageURL)
    }

    // MARK: - ZIP / CBZ 导入

    private static func importFromArchive(_ archiveURL: URL, to destinationDir: URL) throws -> (Int, URL) {
        let archiveData = try Data(contentsOf: archiveURL, options: .mappedIfSafe)
        let reader = try SimpleZipArchiveReader(data: archiveData)

        let imageEntries = reader.entries
            .filter { entry in
                guard !entry.isDirectory else { return false }
                let components = entry.path.split(separator: "/")
                guard !components.isEmpty else { return false }
                if components.contains("__MACOSX") || components.contains("..") { return false }
                if let last = components.last, last.hasPrefix(".") { return false }
                let ext = (entry.path as NSString).pathExtension.lowercased()
                return imageExtensions.contains(ext)
            }
            .sorted { lhs, rhs in
                lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
            }

        guard !imageEntries.isEmpty else {
            throw ImportError.noImagesFound
        }

        let fileManager = FileManager.default
        // 只在新建的目录内写入和回滚，避免覆盖尚未恢复的离线作品。
        try fileManager.createDirectory(at: destinationDir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: destinationDir, withIntermediateDirectories: false)

        var firstPageURL: URL?
        do {
            for (index, entry) in imageEntries.enumerated() {
                let imageData = try reader.extract(entry)
                let rawExt = (entry.path as NSString).pathExtension
                let normalizedExt = normalizedExtension(rawExt)
                let targetFilename = String(format: "%08d.%@", index + 1, normalizedExt)
                let targetURL = destinationDir.appendingPathComponent(targetFilename)
                try imageData.write(to: targetURL, options: .atomic)
                if index == 0 {
                    firstPageURL = targetURL
                }
            }
        } catch {
            try? fileManager.removeItem(at: destinationDir)
            throw error
        }

        guard let firstPageURL else {
            throw ImportError.noImagesFound
        }
        return (imageEntries.count, firstPageURL)
    }

    private static func normalizedExtension(_ raw: String) -> String {
        let lower = raw.lowercased()
        return lower == "jpeg" ? "jpg" : lower
    }
}

// MARK: - 零依赖 ZIP / CBZ 只读解析器（支持 Stored + Deflate）

private nonisolated struct SimpleZipArchiveReader {
    struct Entry {
        let path: String
        let compressionMethod: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int

        var isDirectory: Bool {
            path.hasSuffix("/")
        }
    }

    private let data: Data
    let entries: [Entry]

    init(data: Data) throws {
        self.data = data
        guard data.count >= 22 else {
            throw OfflineGalleryImporter.ImportError.invalidArchive("文件过小，不是有效的 ZIP 压缩包。")
        }

        let eocdOffset = try Self.findEndOfCentralDirectory(in: data)
        let centralDirSize = Int(Self.readUInt32(in: data, at: eocdOffset + 12))
        let centralDirOffset = Int(Self.readUInt32(in: data, at: eocdOffset + 16))
        let totalEntries = Int(Self.readUInt16(in: data, at: eocdOffset + 10))

        guard centralDirOffset >= 0,
              centralDirSize >= 0,
              centralDirOffset + centralDirSize <= data.count else {
            throw OfflineGalleryImporter.ImportError.invalidArchive("中央目录偏移超出文件范围。")
        }

        var parsed: [Entry] = []
        parsed.reserveCapacity(totalEntries)
        var cursor = centralDirOffset
        let end = centralDirOffset + centralDirSize

        while cursor + 46 <= end {
            let sig = Self.readUInt32(in: data, at: cursor)
            guard sig == 0x02014b50 else { break }

            let compressionMethod = Self.readUInt16(in: data, at: cursor + 10)
            let compressedSize = Int(Self.readUInt32(in: data, at: cursor + 20))
            let uncompressedSize = Int(Self.readUInt32(in: data, at: cursor + 24))
            let nameLength = Int(Self.readUInt16(in: data, at: cursor + 28))
            let extraLength = Int(Self.readUInt16(in: data, at: cursor + 30))
            let commentLength = Int(Self.readUInt16(in: data, at: cursor + 32))
            let localHeaderOffset = Int(Self.readUInt32(in: data, at: cursor + 42))

            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLength
            guard nameEnd <= end else { break }

            let nameData = data.subdata(in: nameStart..<nameEnd)
            let path = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1)
                ?? ""

            parsed.append(Entry(
                path: path,
                compressionMethod: compressionMethod,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localHeaderOffset: localHeaderOffset
            ))

            cursor = nameEnd + extraLength + commentLength
        }

        self.entries = parsed
    }

    func extract(_ entry: Entry) throws -> Data {
        let headerOffset = entry.localHeaderOffset
        guard headerOffset >= 0, headerOffset + 30 <= data.count else {
            throw OfflineGalleryImporter.ImportError.invalidArchive("条目 \(entry.path) 头部偏移无效。")
        }
        guard Self.readUInt32(in: data, at: headerOffset) == 0x04034b50 else {
            throw OfflineGalleryImporter.ImportError.invalidArchive("条目 \(entry.path) 缺少本地文件头签名。")
        }

        let nameLength = Int(Self.readUInt16(in: data, at: headerOffset + 26))
        let extraLength = Int(Self.readUInt16(in: data, at: headerOffset + 28))
        let payloadStart = headerOffset + 30 + nameLength + extraLength
        let payloadEnd = payloadStart + entry.compressedSize

        guard payloadStart >= 0, payloadEnd <= data.count, payloadStart <= payloadEnd else {
            throw OfflineGalleryImporter.ImportError.invalidArchive("条目 \(entry.path) 数据范围越界。")
        }

        let compressed = data.subdata(in: payloadStart..<payloadEnd)
        switch entry.compressionMethod {
        case 0:
            return compressed
        case 8:
            return try Self.inflateRawDeflate(compressed, expectedSize: entry.uncompressedSize)
        default:
            throw OfflineGalleryImporter.ImportError.invalidArchive("暂不支持压缩方式 \(entry.compressionMethod)（\(entry.path)）。")
        }
    }

    private static func findEndOfCentralDirectory(in data: Data) throws -> Int {
        let minOffset = max(0, data.count - 65_557)
        var offset = data.count - 22
        while offset >= minOffset {
            if readUInt32(in: data, at: offset) == 0x06054b50 {
                return offset
            }
            offset -= 1
        }
        throw OfflineGalleryImporter.ImportError.invalidArchive("未找到 ZIP 结束目录标记。")
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) throws -> Data {
        if compressed.isEmpty { return Data() }

        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            -MAX_WBITS,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw OfflineGalleryImporter.ImportError.invalidArchive("zlib 初始化失败 (\(initStatus))。")
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        output.reserveCapacity(max(expectedSize, compressed.count))

        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let finalStatus: Int32 = compressed.withUnsafeBytes { rawInput in
            guard let base = rawInput.bindMemory(to: Bytef.self).baseAddress else {
                return Z_DATA_ERROR
            }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(compressed.count)

            var status: Int32 = Z_OK
            repeat {
                status = buffer.withUnsafeMutableBytes { rawOut in
                    guard let outBase = rawOut.bindMemory(to: Bytef.self).baseAddress else {
                        return Z_BUF_ERROR
                    }
                    stream.next_out = outBase
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_NO_FLUSH)
                }

                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    output.append(buffer, count: produced)
                }
            } while status == Z_OK

            return status
        }

        guard finalStatus == Z_STREAM_END else {
            throw OfflineGalleryImporter.ImportError.invalidArchive("Deflate 解压失败 (\(finalStatus))。")
        }
        return output
    }

    private static func readUInt16(in data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(in data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
