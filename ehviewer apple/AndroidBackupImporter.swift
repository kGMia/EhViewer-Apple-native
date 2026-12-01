//
//  AndroidBackupImporter.swift
//  ehviewer apple
//
//  支持从 Android EhViewer 导出的 SQLite 备份单向导入本地收藏与阅读历史。
//  提供导入前预览，且绝不覆盖当前设备中已存在的收藏或历史记录。
//

import Foundation
import SwiftUI
import UniformTypeIdentifiers
import SQLite3
import EhDatabase

nonisolated enum AndroidBackupImporter {
    static let supportedContentTypes: [UTType] = [
        .database,
        UTType(filenameExtension: "db") ?? .data,
        UTType(filenameExtension: "sqlite") ?? .data,
        UTType(filenameExtension: "sqlite3") ?? .data,
        .data
    ]

    enum ImportError: LocalizedError {
        case accessDenied
        case cannotOpenDatabase(String)
        case unsupportedSchema

        var errorDescription: String? {
            switch self {
            case .accessDenied:
                return "无法访问所选的备份文件。"
            case .cannotOpenDatabase(let detail):
                return "无法以只读方式打开 SQLite 数据库：\(detail)"
            case .unsupportedSchema:
                return "未在所选 SQLite 文件中找到 Android EhViewer 的本地收藏（LOCAL_FAVORITES）或阅读历史（HISTORY）表。"
            }
        }
    }

    struct Preview: Identifiable, Sendable {
        let id = UUID()
        let fileName: String
        let localFavorites: [LocalFavoriteRecord]
        let newLocalFavoritesCount: Int
        let skippedLocalFavoritesCount: Int
        let history: [HistoryRecord]
        let newHistoryCount: Int
        let skippedHistoryCount: Int
        let sampleFavoriteTitles: [String]
        let sampleHistoryTitles: [String]

        var totalNewCount: Int {
            newLocalFavoritesCount + newHistoryCount
        }
    }

    struct ImportResult: Sendable {
        let importedFavorites: Int
        let skippedFavorites: Int
        let importedHistory: Int
        let skippedHistory: Int
    }

    /// 读取并解析 Android EhViewer 导出的 SQLite 备份，生成导入前预览。
    static func inspectBackup(at url: URL) throws -> Preview {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory
            .appendingPathComponent("EhAndroidBackup-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempDir) }

        let tempDBURL = tempDir.appendingPathComponent(url.lastPathComponent)
        do {
            try fileManager.copyItem(at: url, to: tempDBURL)
        } catch {
            throw ImportError.accessDenied
        }

        var db: OpaquePointer?
        let openCode = sqlite3_open_v2(tempDBURL.path, &db, SQLITE_OPEN_READONLY, nil)
        guard openCode == SQLITE_OK, let db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(openCode)"
            if let db { sqlite3_close(db) }
            throw ImportError.cannotOpenDatabase(msg)
        }
        defer { sqlite3_close(db) }

        let tables = fetchTableNames(in: db)
        let localFavTable = tables.first { $0.caseInsensitiveCompare("LOCAL_FAVORITES") == .orderedSame }
        let historyTable = tables.first { $0.caseInsensitiveCompare("HISTORY") == .orderedSame }

        guard localFavTable != nil || historyTable != nil else {
            throw ImportError.unsupportedSchema
        }

        let parsedFavorites = localFavTable.map { readLocalFavorites(from: db, table: $0) } ?? []
        let parsedHistory = historyTable.map { readHistory(from: db, table: $0) } ?? []

        let existingFavGIDs = (try? EhDatabase.shared.existingLocalFavoriteGIDs()) ?? []
        let existingHistoryGIDs = (try? EhDatabase.shared.existingHistoryGIDs()) ?? []

        let newFavorites = parsedFavorites.filter { !existingFavGIDs.contains($0.gid) }
        let newHistory = parsedHistory.filter { !existingHistoryGIDs.contains($0.gid) }

        return Preview(
            fileName: url.lastPathComponent,
            localFavorites: parsedFavorites,
            newLocalFavoritesCount: newFavorites.count,
            skippedLocalFavoritesCount: parsedFavorites.count - newFavorites.count,
            history: parsedHistory,
            newHistoryCount: newHistory.count,
            skippedHistoryCount: parsedHistory.count - newHistory.count,
            sampleFavoriteTitles: Array(newFavorites.prefix(3).map(\.title)),
            sampleHistoryTitles: Array(newHistory.prefix(3).map(\.title))
        )
    }

    /// 执行单向非覆盖导入，仅写入当前数据库不存在的 GID。
    static func applyImport(
        _ preview: Preview,
        importFavorites: Bool,
        importHistory: Bool
    ) throws -> ImportResult {
        let importedFavs: Int
        let skippedFavs: Int
        if importFavorites {
            importedFavs = try EhDatabase.shared.importLocalFavoritesIgnoringExisting(preview.localFavorites)
            skippedFavs = max(0, preview.localFavorites.count - importedFavs)
        } else {
            importedFavs = 0
            skippedFavs = preview.localFavorites.count
        }

        let importedHist: Int
        let skippedHist: Int
        if importHistory {
            importedHist = try EhDatabase.shared.importHistoryIgnoringExisting(preview.history)
            skippedHist = max(0, preview.history.count - importedHist)
        } else {
            importedHist = 0
            skippedHist = preview.history.count
        }

        return ImportResult(
            importedFavorites: importedFavs,
            skippedFavorites: skippedFavs,
            importedHistory: importedHist,
            skippedHistory: skippedHist
        )
    }

    // MARK: - SQLite 读取辅助

    private static func fetchTableNames(in db: OpaquePointer) -> [String] {
        var names: [String] = []
        var stmt: OpaquePointer?
        let sql = "SELECT name FROM sqlite_master WHERE type = 'table'"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let text = sqlite3_column_text(stmt, 0) {
                names.append(String(cString: text))
            }
        }
        return names
    }

    private static func readLocalFavorites(from db: OpaquePointer, table: String) -> [LocalFavoriteRecord] {
        var stmt: OpaquePointer?
        let sql = "SELECT * FROM \"\(table)\""
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        let columnMap = buildColumnIndexMap(stmt)
        var byGID: [Int64: LocalFavoriteRecord] = [:]

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let gid = readInt64(stmt, map: columnMap, keys: ["gid"]),
                  gid > 0 else { continue }
            let token = readString(stmt, map: columnMap, keys: ["token"]) ?? ""
            let title = readString(stmt, map: columnMap, keys: ["title"]) ?? "Gallery \(gid)"
            var record = LocalFavoriteRecord(
                gid: gid,
                token: token,
                title: title,
                category: Int(readInt64(stmt, map: columnMap, keys: ["category"]) ?? 0),
                pages: Int(readInt64(stmt, map: columnMap, keys: ["pages"]) ?? 0),
                date: readTimestamp(stmt, map: columnMap, keys: ["time", "date"]) ?? Date()
            )
            record.titleJpn = readString(stmt, map: columnMap, keys: ["title_jpn", "titlejpn"])
            record.thumb = readString(stmt, map: columnMap, keys: ["thumb"])
            record.posted = readString(stmt, map: columnMap, keys: ["posted"])
            record.uploader = readString(stmt, map: columnMap, keys: ["uploader"])
            record.rating = Float(readDouble(stmt, map: columnMap, keys: ["rating"]) ?? 0)
            record.simpleLanguage = readString(stmt, map: columnMap, keys: ["simple_language", "simplelanguage"])

            if let existing = byGID[gid], existing.date >= record.date {
                continue
            }
            byGID[gid] = record
        }

        return byGID.values.sorted { $0.date > $1.date }
    }

    private static func readHistory(from db: OpaquePointer, table: String) -> [HistoryRecord] {
        var stmt: OpaquePointer?
        let sql = "SELECT * FROM \"\(table)\""
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        let columnMap = buildColumnIndexMap(stmt)
        var byGID: [Int64: HistoryRecord] = [:]

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let gid = readInt64(stmt, map: columnMap, keys: ["gid"]),
                  gid > 0 else { continue }
            let token = readString(stmt, map: columnMap, keys: ["token"]) ?? ""
            let title = readString(stmt, map: columnMap, keys: ["title"]) ?? "Gallery \(gid)"
            let record = HistoryRecord(
                gid: gid,
                token: token,
                title: title,
                titleJpn: readString(stmt, map: columnMap, keys: ["title_jpn", "titlejpn"]),
                thumb: readString(stmt, map: columnMap, keys: ["thumb"]),
                category: Int(readInt64(stmt, map: columnMap, keys: ["category"]) ?? 0),
                posted: readString(stmt, map: columnMap, keys: ["posted"]),
                uploader: readString(stmt, map: columnMap, keys: ["uploader"]),
                rating: Float(readDouble(stmt, map: columnMap, keys: ["rating"]) ?? 0),
                simpleLanguage: readString(stmt, map: columnMap, keys: ["simple_language", "simplelanguage"]),
                pages: Int(readInt64(stmt, map: columnMap, keys: ["pages"]) ?? 0),
                mode: Int(readInt64(stmt, map: columnMap, keys: ["mode"]) ?? 0),
                date: readTimestamp(stmt, map: columnMap, keys: ["time", "date"]) ?? Date()
            )

            if let existing = byGID[gid], existing.date >= record.date {
                continue
            }
            byGID[gid] = record
        }

        return byGID.values.sorted { $0.date > $1.date }
    }

    private static func buildColumnIndexMap(_ stmt: OpaquePointer) -> [String: Int32] {
        let count = sqlite3_column_count(stmt)
        var map: [String: Int32] = [:]
        map.reserveCapacity(Int(count))
        for i in 0..<count {
            if let raw = sqlite3_column_name(stmt, i) {
                map[String(cString: raw).lowercased()] = i
            }
        }
        return map
    }

    private static func readString(_ stmt: OpaquePointer, map: [String: Int32], keys: [String]) -> String? {
        for key in keys {
            guard let idx = map[key], sqlite3_column_type(stmt, idx) != SQLITE_NULL else { continue }
            if let cStr = sqlite3_column_text(stmt, idx) {
                let value = String(cString: cStr)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    private static func readInt64(_ stmt: OpaquePointer, map: [String: Int32], keys: [String]) -> Int64? {
        for key in keys {
            guard let idx = map[key], sqlite3_column_type(stmt, idx) != SQLITE_NULL else { continue }
            return sqlite3_column_int64(stmt, idx)
        }
        return nil
    }

    private static func readDouble(_ stmt: OpaquePointer, map: [String: Int32], keys: [String]) -> Double? {
        for key in keys {
            guard let idx = map[key], sqlite3_column_type(stmt, idx) != SQLITE_NULL else { continue }
            return sqlite3_column_double(stmt, idx)
        }
        return nil
    }

    private static func readTimestamp(_ stmt: OpaquePointer, map: [String: Int32], keys: [String]) -> Date? {
        guard let raw = readInt64(stmt, map: map, keys: keys), raw > 0 else { return nil }
        // Android EhViewer 存储的是毫秒时间戳（> 10^10），同时兼容秒级时间戳
        let seconds = raw > 10_000_000_000 ? Double(raw) / 1000.0 : Double(raw)
        return Date(timeIntervalSince1970: seconds)
    }
}

// MARK: - 导入前预览面板

struct AndroidBackupPreviewSheet: View {
    let preview: AndroidBackupImporter.Preview
    let isImporting: Bool
    let onConfirm: (_ importFavorites: Bool, _ importHistory: Bool) -> Void
    let onCancel: () -> Void

    @State private var importFavorites = true
    @State private var importHistory = true

    private var selectedNewCount: Int {
        (importFavorites ? preview.newLocalFavoritesCount : 0)
            + (importHistory ? preview.newHistoryCount : 0)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("备份文件") {
                    LabeledContent("文件名", value: preview.fileName)
                    Text("单向导入：仅新增本机尚未保存的条目，已有本地收藏和阅读历史不会被覆盖。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("本地收藏") {
                    Toggle("导入本地收藏", isOn: $importFavorites)
                        .disabled(preview.newLocalFavoritesCount == 0)
                    LabeledContent("备份内总数", value: "\(preview.localFavorites.count)")
                    LabeledContent("将新增", value: "\(preview.newLocalFavoritesCount)")
                    if preview.skippedLocalFavoritesCount > 0 {
                        LabeledContent("已存在（将跳过）", value: "\(preview.skippedLocalFavoritesCount)")
                            .foregroundStyle(.secondary)
                    }
                    if !preview.sampleFavoriteTitles.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("新增示例")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(preview.sampleFavoriteTitles, id: \.self) { title in
                                Text("• \(title)")
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                        }
                    }
                }

                Section("阅读历史") {
                    Toggle("导入阅读历史", isOn: $importHistory)
                        .disabled(preview.newHistoryCount == 0)
                    LabeledContent("备份内总数", value: "\(preview.history.count)")
                    LabeledContent("将新增", value: "\(preview.newHistoryCount)")
                    if preview.skippedHistoryCount > 0 {
                        LabeledContent("已存在（将跳过）", value: "\(preview.skippedHistoryCount)")
                            .foregroundStyle(.secondary)
                    }
                    if !preview.sampleHistoryTitles.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("新增示例")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(preview.sampleHistoryTitles, id: \.self) { title in
                                Text("• \(title)")
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
            .navigationTitle("导入 Android 备份")
            .centeredSecondaryNavigationTitle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                        .disabled(isImporting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isImporting {
                        ProgressView()
                    } else {
                        Button("导入 (\(selectedNewCount))") {
                            onConfirm(importFavorites, importHistory)
                        }
                        .disabled(selectedNewCount == 0)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 500, minHeight: 420, idealHeight: 520)
        #endif
    }
}
