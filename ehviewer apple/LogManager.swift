//
//  LogManager.swift
//  ehviewer apple
//
//  本地日志管理器 — 替代 print(), 将关键日志写入沙盒 .log 文件
//  支持: OSLog 统一日志 + 文件持久化 + 导出分享
//

import Foundation
import os
import os.log
import OSLog
#if canImport(MetricKit)
import MetricKit
#endif
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 日志级别

public enum LogLevel: String, Sendable {
    case debug   = "DEBUG"
    case info    = "INFO"
    case warning = "WARN"
    case error   = "ERROR"
    case fault   = "FAULT"

    var osLogType: OSLogType {
        switch self {
        case .debug:   return .debug
        case .info:    return .info
        case .warning: return .default
        case .error:   return .error
        case .fault:   return .fault
        }
    }
}

// MARK: - LogManager

/// 线程安全的日志管理器
/// 同时输出到 OSLog (系统统一日志) 和沙盒文件 (用户可导出)
nonisolated public final class LogManager: Sendable {
    public static let shared = LogManager()

    /// 日志文件目录
    private let logDirectory: URL
    /// 当前日志文件路径
    private let currentLogFile: URL
    /// 最大单文件大小 (2MB)
    private let maxFileSize: Int = 2 * 1024 * 1024
    /// 最多保留日志文件数
    private let maxFileCount: Int = 5
    /// 最多保留 MetricKit 诊断报告数
    private let maxDiagnosticFileCount: Int = 10

    /// 动态 Subsystem (对齐 Bundle Identifier)
    private let subsystem: String
    /// OSLog 分类
    private let osLogger: Logger

    /// 线程安全复用的 ISO8601 格式器
    private static let iso8601Style = Date.ISO8601FormatStyle()

    /// 串行队列, 保证文件写入线程安全
    private let queue = DispatchQueue(label: "com.ehviewer.log", qos: .utility)

    #if canImport(MetricKit)
    private let diagnosticsSubscriberState = OSAllocatedUnfairLock<(started: Bool, subscriber: (any Sendable)?)>(
        initialState: (false, nil)
    )
    #endif

    private init() {
        let resolvedSubsystem = Bundle.main.bundleIdentifier ?? "kgmia.ehviewer-apple"
        subsystem = resolvedSubsystem
        osLogger = Logger(subsystem: resolvedSubsystem, category: "App")

        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        logDirectory = cacheDir.appendingPathComponent("logs")
        currentLogFile = logDirectory.appendingPathComponent("ehviewer.log")

        // 确保目录存在
        try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        startDiagnosticsSubscriber()
    }

    /// 启动 MetricKit 诊断订阅器 (捕获挂起、CPU/磁盘异常与崩溃报告)
    public func startDiagnosticsSubscriber() {
        #if canImport(MetricKit)
        if #available(iOS 14.0, macOS 12.0, *) {
            let newSubscriber: MetricKitDiagnosticsSubscriber? = diagnosticsSubscriberState.withLock { state in
                guard !state.started else { return nil }
                state.started = true
                let subscriber = MetricKitDiagnosticsSubscriber(
                    logDirectory: logDirectory,
                    queue: queue,
                    maxDiagnosticFileCount: maxDiagnosticFileCount,
                    logger: osLogger
                )
                state.subscriber = subscriber
                return subscriber
            }
            if let newSubscriber {
                MXMetricManager.shared.add(newSubscriber)
            }
        }
        #endif
    }

    // MARK: - 公共 API

    /// 记录调试日志 (仅 DEBUG 构建写入文件)
    public func debug(_ message: String, category: String = "General", file: String = #fileID, line: Int = #line) {
        osLogger.debug("[\(category)] \(message)")
        #if DEBUG
        writeToFile(level: .debug, category: category, message: message, file: file, line: line)
        #endif
    }

    /// 记录信息日志
    public func info(_ message: String, category: String = "General", file: String = #fileID, line: Int = #line) {
        osLogger.info("[\(category)] \(message)")
        writeToFile(level: .info, category: category, message: message, file: file, line: line)
    }

    /// 记录警告日志
    public func warning(_ message: String, category: String = "General", file: String = #fileID, line: Int = #line) {
        osLogger.warning("[\(category)] \(message)")
        writeToFile(level: .warning, category: category, message: message, file: file, line: line)
    }

    /// 记录错误日志
    public func error(_ message: String, category: String = "General", file: String = #fileID, line: Int = #line) {
        osLogger.error("[\(category)] \(message)")
        writeToFile(level: .error, category: category, message: message, file: file, line: line)
    }

    /// 记录严重错误 (SadPanda, 数据库崩溃等)
    public func fault(_ message: String, category: String = "General", file: String = #fileID, line: Int = #line) {
        osLogger.fault("[\(category)] \(message)")
        writeToFile(level: .fault, category: category, message: message, file: file, line: line)
    }

    // MARK: - 文件管理

    /// 获取所有日志文件 URL (用于导出)
    public func allLogFiles() -> [URL] {
        Self.sortedFiles(in: logDirectory) { $0.pathExtension == "log" }
    }

    /// 将所有日志合并为一个临时文件 (用于 ShareSheet 导出)
    public func exportCombinedLog() -> URL? {
        let files = allLogFiles()
        let osLogEntries = recentOSLogEntries()
        let diagnosticFiles = allDiagnosticFiles()
        guard !files.isEmpty || !osLogEntries.isEmpty || !diagnosticFiles.isEmpty else { return nil }

        let exportURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ehviewer_logs_\(Self.makeDateStamp()).log")

        var combined = """
        ═══════════════════════════════════════
        EhViewer Apple — 诊断日志
        导出时间: \(Date().formatted(Self.iso8601Style))
        系统: \(systemInfo())
        App 版本: \(appVersion())
        Subsystem: \(subsystem)
        ═══════════════════════════════════════\n\n
        """

        for file in files.reversed() {
            if let content = try? String(contentsOf: file, encoding: .utf8) {
                combined += "── \(file.lastPathComponent) ──\n"
                combined += content
                combined += "\n\n"
            }
        }

        if !osLogEntries.isEmpty {
            combined += "── OSLog (最近 24 小时) ──\n"
            combined += osLogEntries.joined(separator: "\n")
            combined += "\n\n"
        }

        for file in diagnosticFiles.reversed() {
            if let content = try? String(contentsOf: file, encoding: .utf8) {
                combined += "── MetricKit 诊断报告: \(file.lastPathComponent) ──\n"
                combined += content
                combined += "\n\n"
            }
        }

        try? combined.write(to: exportURL, atomically: true, encoding: .utf8)
        return exportURL
    }

    /// 清除所有日志与诊断报告
    public func clearLogs() {
        queue.async { [logDirectory] in
            let fm = FileManager.default
            if let files = try? fm.contentsOfDirectory(at: logDirectory, includingPropertiesForKeys: nil) {
                for file in files where file.pathExtension == "log"
                    || (file.lastPathComponent.hasPrefix("diagnostics_") && file.pathExtension == "json") {
                    try? fm.removeItem(at: file)
                }
            }
        }
    }

    /// 日志文件总大小 (字节)
    public func totalLogSize() -> Int64 {
        let files = allLogFiles()
        return files.reduce(0) { sum, file in
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
            return sum + size
        }
    }

    // MARK: - 内部实现

    private func writeToFile(level: LogLevel, category: String, message: String, file: String, line: Int) {
        queue.async { [self] in
            rotateIfNeeded()

            let timestamp = Date().formatted(Self.iso8601Style)
            let sourceFile = URL(fileURLWithPath: file).lastPathComponent
            let entry = "[\(timestamp)] [\(level.rawValue)] [\(category)] \(message) ← \(sourceFile):\(line)\n"

            if let data = entry.data(using: .utf8) {
                if FileManager.default.fileExists(atPath: currentLogFile.path) {
                    if let handle = try? FileHandle(forWritingTo: currentLogFile) {
                        handle.seekToEndOfFile()
                        handle.write(data)
                        handle.closeFile()
                    }
                } else {
                    try? data.write(to: currentLogFile)
                }
            }
        }
    }

    /// 日志轮转: 当前文件超过 maxFileSize 时归档
    private func rotateIfNeeded() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: currentLogFile.path),
              let attrs = try? fm.attributesOfItem(atPath: currentLogFile.path),
              let size = attrs[.size] as? Int64,
              size > maxFileSize else { return }

        // 归档: ehviewer.log → ehviewer_20260216_120000.log
        let archiveName = "ehviewer_\(Self.makeDateStamp()).log"
        let archiveURL = logDirectory.appendingPathComponent(archiveName)
        try? fm.moveItem(at: currentLogFile, to: archiveURL)

        // 清理旧文件
        pruneOldFiles()
    }

    /// 删除超出 maxFileCount 的最旧日志
    private func pruneOldFiles() {
        let files = allLogFiles().filter { $0.lastPathComponent != "ehviewer.log" }
        if files.count > maxFileCount {
            let toDelete = files.suffix(from: maxFileCount)
            for file in toDelete {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func allDiagnosticFiles() -> [URL] {
        Self.sortedFiles(in: logDirectory) {
            $0.lastPathComponent.hasPrefix("diagnostics_") && $0.pathExtension == "json"
        }
    }

    fileprivate static func sortedFiles(in directory: URL, matching predicate: (URL) -> Bool) -> [URL] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return []
        }
        return files
            .filter(predicate)
            .sorted { a, b in
                let dateA = (try? a.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let dateB = (try? b.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return dateA > dateB
            }
    }

    private func recentOSLogEntries() -> [String] {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else {
            return []
        }
        let since = Date(timeIntervalSinceNow: -24 * 60 * 60)
        let position = store.position(date: since)
        let predicate = NSPredicate(format: "subsystem == %@", subsystem)
        guard let entries = try? store.getEntries(at: position, matching: predicate) else {
            return []
        }

        var lines: [String] = []
        for entry in entries {
            guard let logEntry = entry as? OSLogEntryLog else { continue }
            let timestamp = logEntry.date.formatted(Self.iso8601Style)
            let levelLabel = osLogLevelLabel(logEntry.level)
            lines.append("[\(timestamp)] [\(levelLabel)] [\(logEntry.category)] \(logEntry.composedMessage)")
        }
        return lines
    }

    private func osLogLevelLabel(_ level: OSLogEntryLog.Level) -> String {
        switch level {
        case .undefined: return "UNDEFINED"
        case .debug:     return "DEBUG"
        case .info:      return "INFO"
        case .notice:    return "NOTICE"
        case .error:     return "ERROR"
        case .fault:     return "FAULT"
        @unknown default: return "UNKNOWN"
        }
    }

    fileprivate static func makeDateStamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f.string(from: Date())
    }

    private func systemInfo() -> String {
        #if os(iOS)
        return "iOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
        #else
        return "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
        #endif
    }

    private func appVersion() -> String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}

#if canImport(MetricKit)
@available(iOS 14.0, macOS 12.0, *)
private nonisolated final class MetricKitDiagnosticsSubscriber: NSObject, MXMetricManagerSubscriber, Sendable {
    private let logDirectory: URL
    private let queue: DispatchQueue
    private let maxDiagnosticFileCount: Int
    private let logger: Logger

    init(logDirectory: URL, queue: DispatchQueue, maxDiagnosticFileCount: Int, logger: Logger) {
        self.logDirectory = logDirectory
        self.queue = queue
        self.maxDiagnosticFileCount = maxDiagnosticFileCount
        self.logger = logger
        super.init()
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        // 仅持久化诊断负载（挂起、CPU/磁盘异常、崩溃）
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard !payloads.isEmpty else { return }

        var hangCount = 0
        var cpuCount = 0
        var diskCount = 0
        var crashCount = 0
        var jsonPayloads: [Data] = []
        jsonPayloads.reserveCapacity(payloads.count)

        for payload in payloads {
            hangCount += payload.hangDiagnostics?.count ?? 0
            cpuCount += payload.cpuExceptionDiagnostics?.count ?? 0
            diskCount += payload.diskWriteExceptionDiagnostics?.count ?? 0
            crashCount += payload.crashDiagnostics?.count ?? 0
            jsonPayloads.append(payload.jsonRepresentation())
        }

        logger.warning(
            "MetricKit received diagnostic payloads: hangs=\(hangCount), cpu=\(cpuCount), disk=\(diskCount), crash=\(crashCount)"
        )

        let directory = logDirectory
        let limit = maxDiagnosticFileCount
        let serializedPayloads = jsonPayloads
        queue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let timestamp = LogManager.makeDateStamp()
            for (index, data) in serializedPayloads.enumerated() {
                let suffix = serializedPayloads.count > 1 ? "_\(index)" : ""
                let fileURL = directory.appendingPathComponent("diagnostics_\(timestamp)\(suffix).json")
                try? data.write(to: fileURL, options: .atomic)
            }

            let diagnostics = LogManager.sortedFiles(in: directory) {
                $0.lastPathComponent.hasPrefix("diagnostics_") && $0.pathExtension == "json"
            }
            if diagnostics.count > limit {
                for file in diagnostics.suffix(from: limit) {
                    try? fm.removeItem(at: file)
                }
            }
        }
    }
}
#endif

// MARK: - 全局便捷函数

/// 全局日志函数 — 替代 print() 使用
nonisolated public func Log(_ message: String, level: LogLevel = .info, category: String = "General",
                            file: String = #fileID, line: Int = #line) {
    switch level {
    case .debug:
        LogManager.shared.debug(message, category: category, file: file, line: line)
    case .info:
        LogManager.shared.info(message, category: category, file: file, line: line)
    case .warning:
        LogManager.shared.warning(message, category: category, file: file, line: line)
    case .error:
        LogManager.shared.error(message, category: category, file: file, line: line)
    case .fault:
        LogManager.shared.fault(message, category: category, file: file, line: line)
    }
}

nonisolated public func LogError(_ message: String, category: String = "General",
                                 file: String = #fileID, line: Int = #line) {
    LogManager.shared.error(message, category: category, file: file, line: line)
}

nonisolated public func LogWarning(_ message: String, category: String = "General",
                                   file: String = #fileID, line: Int = #line) {
    LogManager.shared.warning(message, category: category, file: file, line: line)
}
