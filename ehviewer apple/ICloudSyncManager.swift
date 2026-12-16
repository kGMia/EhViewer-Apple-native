//
//  ICloudSyncManager.swift
//  ehviewer apple
//
//  跨设备 iCloud 云盘同步服务（兼容个人开发者免费签名，无需付费 iCloud Capability）：
//  - 用户在 iPhone / iPad / Mac 上通过系统文件选择器指定同一个 iCloud 云盘文件夹（安全书签持久化）
//  - 通过 NSFileCoordinator 协调读写 ehviewer_sync_snapshot_v1.json，自动触发 iCloud 云盘跨设备上传/下载
//  - 同步内容：偏好设置、屏蔽标签、阅读进度、阅读历史、本地收藏、稍后再看、快捷搜索、书签与过滤器
//

import Foundation
import CryptoKit
import Observation
import EhDatabase
import EhSettings
#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension Notification.Name {
    static let icloudSyncDidComplete = Notification.Name("ehViewerICloudSyncDidComplete")
}

// MARK: - Sync Snapshot Models

nonisolated struct ICloudReadingProgressEntry: Codable, Sendable, Equatable {
    let page: Int
    let updatedAt: TimeInterval
}

nonisolated enum ICloudSyncError: LocalizedError {
    case downloadingRemoteSnapshot
    case corruptedRemoteSnapshot(String)
    case unsupportedSchemaVersion(Int)
    case snapshotChanged
    case degradedDatabase

    var errorDescription: String? {
        switch self {
        case .downloadingRemoteSnapshot:
            return AppLocalization.localized("iCloud 云盘正在下载远端同步快照，请稍候重试")
        case .corruptedRemoteSnapshot(let detail):
            return AppLocalization.format("云端同步快照解析失败，已中止覆盖写入以保护云端数据：%@", detail)
        case .unsupportedSchemaVersion(let version):
            return AppLocalization.format("云端同步快照版本（v%lld）高于当前客户端，请更新应用后再同步", version)
        case .snapshotChanged:
            return AppLocalization.localized("同步期间云端文件已更改，已保留新版本，请重新同步")
        case .degradedDatabase:
            return AppLocalization.localized("本地数据库需要恢复，已暂停 iCloud 同步以保护云端数据")
        }
    }
}

nonisolated final class SyncFilePresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue
    private let onRemoteChange: @Sendable () -> Void

    init(directoryURL: URL, onRemoteChange: @escaping @Sendable () -> Void) {
        self.presentedItemURL = directoryURL
        let queue = OperationQueue()
        queue.name = "com.ehviewer.icloud.filePresenter"
        queue.maxConcurrentOperationCount = 1
        self.presentedItemOperationQueue = queue
        self.onRemoteChange = onRemoteChange
        super.init()
    }

    func presentedItemDidChange() {
        onRemoteChange()
    }

    func presentedSubitemDidChange(at url: URL) {
        let name = url.lastPathComponent
        guard name == "ehviewer_sync_snapshot_v1.json" || name == ".ehviewer_sync_snapshot_v1.json.icloud" else {
            return
        }
        onRemoteChange()
    }
}

nonisolated struct ICloudSyncSnapshot: Codable, Sendable {
    static let currentSchemaVersion = 2

    var schemaVersion: Int = Self.currentSchemaVersion
    var updatedAt: Date = Date()
    var settingsUpdatedAt: TimeInterval = 0
    var settingsJSONData: Data?
    var blockedTags: [String] = []
    var tagTombstones: [String: TimeInterval] = [:]
    var tagAddedAt: [String: TimeInterval] = [:]
    var readingProgress: [String: ICloudReadingProgressEntry] = [:]
    var history: [HistoryRecord] = []
    var localFavorites: [LocalFavoriteRecord] = []
    var watchLater: [WatchLaterRecord] = []
    var quickSearches: [QuickSearchRecord] = []
    var bookmarks: [BookmarkRecord] = []
    var filters: [FilterRecord] = []
    var tombstones: [String: TimeInterval] = [:]

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        updatedAt: Date = Date(),
        settingsUpdatedAt: TimeInterval = 0,
        settingsJSONData: Data? = nil,
        blockedTags: [String] = [],
        tagTombstones: [String: TimeInterval] = [:],
        tagAddedAt: [String: TimeInterval] = [:],
        readingProgress: [String: ICloudReadingProgressEntry] = [:],
        history: [HistoryRecord] = [],
        localFavorites: [LocalFavoriteRecord] = [],
        watchLater: [WatchLaterRecord] = [],
        quickSearches: [QuickSearchRecord] = [],
        bookmarks: [BookmarkRecord] = [],
        filters: [FilterRecord] = [],
        tombstones: [String: TimeInterval] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.settingsUpdatedAt = settingsUpdatedAt
        self.settingsJSONData = settingsJSONData
        self.blockedTags = blockedTags
        self.tagTombstones = tagTombstones
        self.tagAddedAt = tagAddedAt
        self.readingProgress = readingProgress
        self.history = history
        self.localFavorites = localFavorites
        self.watchLater = watchLater
        self.quickSearches = quickSearches
        self.bookmarks = bookmarks
        self.filters = filters
        self.tombstones = tombstones
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        settingsUpdatedAt = try container.decodeIfPresent(TimeInterval.self, forKey: .settingsUpdatedAt) ?? 0
        settingsJSONData = try container.decodeIfPresent(Data.self, forKey: .settingsJSONData)
        blockedTags = try container.decodeIfPresent([String].self, forKey: .blockedTags) ?? []
        tagTombstones = try container.decodeIfPresent([String: TimeInterval].self, forKey: .tagTombstones) ?? [:]
        tagAddedAt = try container.decodeIfPresent([String: TimeInterval].self, forKey: .tagAddedAt) ?? [:]
        readingProgress = try container.decodeIfPresent([String: ICloudReadingProgressEntry].self, forKey: .readingProgress) ?? [:]
        history = try container.decodeIfPresent([HistoryRecord].self, forKey: .history) ?? []
        localFavorites = try container.decodeIfPresent([LocalFavoriteRecord].self, forKey: .localFavorites) ?? []
        watchLater = try container.decodeIfPresent([WatchLaterRecord].self, forKey: .watchLater) ?? []
        quickSearches = try container.decodeIfPresent([QuickSearchRecord].self, forKey: .quickSearches) ?? []
        bookmarks = try container.decodeIfPresent([BookmarkRecord].self, forKey: .bookmarks) ?? []
        filters = try container.decodeIfPresent([FilterRecord].self, forKey: .filters) ?? []
        tombstones = try container.decodeIfPresent([String: TimeInterval].self, forKey: .tombstones) ?? [:]
    }
}

nonisolated struct ICloudSyncMergeInput: Sendable {
    let includeSettings: Bool
    let includeHistory: Bool
    let includeFavorites: Bool
    let includeQuickSearches: Bool
    let historyLimit: Int
    let localSettingsUpdatedAt: TimeInterval
    let localSettingsJSONData: Data?
    let localBlockedTags: [String]
    let localTagTombstones: [String: TimeInterval]
    let localTagAddedAt: [String: TimeInterval]
    let localReadingProgress: [String: ICloudReadingProgressEntry]
}

nonisolated struct ICloudSyncOutcome: Sendable {
    let appliedRemoteSettingsData: Data?
    let appliedRemoteSettingsUpdatedAt: TimeInterval?
    let mergedBlockedTags: [String]?
    let mergedTagTombstones: [String: TimeInterval]?
    let mergedTagAddedAt: [String: TimeInterval]?
    let remoteReadingProgressToApply: [String: ICloudReadingProgressEntry]
    let refreshedBookmarkData: Data?
    let historyCount: Int
    let localFavoriteCount: Int
    let watchLaterCount: Int
    let quickSearchCount: Int
    let appliedRemoteHistory: Bool
    let appliedRemoteFavorites: Bool
    let appliedRemoteWatchLater: Bool
}

// MARK: - ICloudSyncManager

@MainActor
@Observable
final class ICloudSyncManager {
    static let shared = ICloudSyncManager()

    enum SyncStatus: Equatable {
        case idle
        case syncing
        case succeeded(Date)
        case needsFolder
        case failed(String)
    }

    private enum DefaultsKey {
        static let enabled = "icloud_sync_enabled"
        static let syncSettings = "icloud_sync_settings"
        static let syncHistoryAndProgress = "icloud_sync_history_progress"
        static let syncFavoritesAndWatchLater = "icloud_sync_favorites_watch_later"
        static let syncQuickSearchesAndFilters = "icloud_sync_quick_searches_filters"
        static let lastSyncTimestamp = "icloud_sync_last_timestamp"
        static let localSettingsUpdatedAt = "icloud_sync_local_settings_updated_at"
        static let folderBookmark = "icloud_sync_folder_bookmark"
        static let folderName = "icloud_sync_folder_name"
    }

    static let syncableSettingKeys: [String] = [
        "gallery_site", "multi_thread_download", "preload_image",
        "download_delay", "download_timeout", "download_origin_image",
        "read_cache_size", "thumbnail_cache_size", "list_mode", "show_jpn_title",
        "show_tag_translations", "show_gallery_comment", "show_gallery_pages",
        "show_gallery_rating", "wide_screen_list_mode", "default_categories",
        "excluded_tag_namespaces", "excluded_languages",
        "reading_direction", "page_scaling", "start_position",
        "keep_screen_on", "reading_fullscreen", "reader_background_mode",
        "reader_filter_preset", "reader_filter_intensity", "reader_filter_contrast",
        "reader_page_display_mode", "reader_adaptive_double_page", "reader_first_page_standalone", "reader_page_animation",
        "gallery_show_clock", "gallery_show_progress", "gallery_show_battery",
        "show_page_interval", "auto_page_interval", "default_favorite_2",
        "fix_thumb_url", "history_info_size", "app_language", "accent_color",
        "theme", "launch_page",
    ] + (0..<10).map { "fav_cat_\($0)" }

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: DefaultsKey.enabled)
            if isEnabled {
                startObserversIfNeeded()
                refreshFilePresenter()
                Task { await syncNow() }
            } else {
                debounceTask?.cancel()
                unregisterFilePresenter()
                status = .idle
            }
        }
    }

    var syncSettings: Bool {
        didSet {
            guard syncSettings != oldValue else { return }
            UserDefaults.standard.set(syncSettings, forKey: DefaultsKey.syncSettings)
            scheduleDebouncedSync()
        }
    }

    var syncHistoryAndProgress: Bool {
        didSet {
            guard syncHistoryAndProgress != oldValue else { return }
            UserDefaults.standard.set(syncHistoryAndProgress, forKey: DefaultsKey.syncHistoryAndProgress)
            scheduleDebouncedSync()
        }
    }

    var syncFavoritesAndWatchLater: Bool {
        didSet {
            guard syncFavoritesAndWatchLater != oldValue else { return }
            UserDefaults.standard.set(syncFavoritesAndWatchLater, forKey: DefaultsKey.syncFavoritesAndWatchLater)
            scheduleDebouncedSync()
        }
    }

    var syncQuickSearchesAndFilters: Bool {
        didSet {
            guard syncQuickSearchesAndFilters != oldValue else { return }
            UserDefaults.standard.set(syncQuickSearchesAndFilters, forKey: DefaultsKey.syncQuickSearchesAndFilters)
            scheduleDebouncedSync()
        }
    }

    private(set) var status: SyncStatus = .idle
    private(set) var lastSyncDate: Date?
    private(set) var lastSummary: String?
    private(set) var syncFolderName: String?

    var hasSyncFolder: Bool {
        UserDefaults.standard.data(forKey: DefaultsKey.folderBookmark) != nil
    }

    var isSyncing: Bool {
        if case .syncing = status { return true }
        return false
    }

    var statusText: String {
        switch status {
        case .idle:
            if !isEnabled {
                return AppLocalization.localized("已关闭")
            }
            if !hasSyncFolder {
                return AppLocalization.localized("请选择 iCloud 云盘同步文件夹")
            }
            if let lastSyncDate {
                return AppLocalization.format("上次同步：%@", Self.relativeDateFormatter.localizedString(for: lastSyncDate, relativeTo: Date()))
            }
            return AppLocalization.localized("等待同步")
        case .syncing:
            return AppLocalization.localized("正在与 iCloud 云盘同步…")
        case .succeeded(let date):
            return AppLocalization.format("已同步 · %@", Self.timeFormatter.string(from: date))
        case .needsFolder:
            return AppLocalization.localized("请先在 iCloud 云盘中选择同步文件夹")
        case .failed(let message):
            return AppLocalization.format("同步失败：%@", message)
        }
    }

    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private var observersRegistered = false
    @ObservationIgnored private var isApplyingRemoteChanges = false
    @ObservationIgnored private var isWritingInternalSyncKey = false
    @ObservationIgnored private var isWritingSnapshot = false
    @ObservationIgnored private var lastObservedSettingsDigest: Int = 0
    @ObservationIgnored private var lastObservedReadingProgressDigest: Int = 0
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var activeSyncTask: Task<Void, Never>?
    @ObservationIgnored private var observerTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var filePresenter: SyncFilePresenter?
    @ObservationIgnored private var presenterStopScope: (() -> Void)?

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f
    }()

    private init() {
        let defaults = UserDefaults.standard
        self.isEnabled = defaults.bool(forKey: DefaultsKey.enabled)
        self.syncSettings = defaults.object(forKey: DefaultsKey.syncSettings) as? Bool ?? true
        self.syncHistoryAndProgress = defaults.object(forKey: DefaultsKey.syncHistoryAndProgress) as? Bool ?? true
        self.syncFavoritesAndWatchLater = defaults.object(forKey: DefaultsKey.syncFavoritesAndWatchLater) as? Bool ?? true
        self.syncQuickSearchesAndFilters = defaults.object(forKey: DefaultsKey.syncQuickSearchesAndFilters) as? Bool ?? true
        self.syncFolderName = defaults.string(forKey: DefaultsKey.folderName)
        let ts = defaults.double(forKey: DefaultsKey.lastSyncTimestamp)
        if ts > 0 {
            self.lastSyncDate = Date(timeIntervalSince1970: ts)
        }
    }

    // MARK: - Sync Folder Management

    func setSyncFolder(_ url: URL) {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

        do {
            #if os(macOS)
            let bookmark = try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            #else
            let bookmark = try url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            #endif
            UserDefaults.standard.set(bookmark, forKey: DefaultsKey.folderBookmark)
            let displayName = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
            UserDefaults.standard.set(displayName, forKey: DefaultsKey.folderName)
            syncFolderName = displayName
            if isEnabled {
                refreshFilePresenter()
                Task { await syncNow() }
            }
        } catch {
            status = .failed(error.localizedDescription)
            debugLog("[ICloudSync] Failed to bookmark sync folder: \(error)")
        }
    }

    func clearSyncFolder() {
        unregisterFilePresenter()
        UserDefaults.standard.removeObject(forKey: DefaultsKey.folderBookmark)
        UserDefaults.standard.removeObject(forKey: DefaultsKey.folderName)
        syncFolderName = nil
        lastSummary = nil
        status = isEnabled ? .needsFolder : .idle
    }

    // MARK: - Lifecycle

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        guard isEnabled else { return }
        startObserversIfNeeded()
        refreshFilePresenter()
        Task { await syncNow() }
    }

    private func refreshFilePresenter() {
        unregisterFilePresenter()
        guard isEnabled,
              let bookmarkData = UserDefaults.standard.data(forKey: DefaultsKey.folderBookmark) else {
            return
        }
        do {
            let resolved = try Self.resolveSyncDirectory(bookmarkData: bookmarkData)
            if let refreshed = resolved.refreshedBookmarkData {
                isWritingInternalSyncKey = true
                UserDefaults.standard.set(refreshed, forKey: DefaultsKey.folderBookmark)
                isWritingInternalSyncKey = false
            }
            let presenter = SyncFilePresenter(directoryURL: resolved.url) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.isEnabled,
                          !self.isWritingSnapshot,
                          !self.isApplyingRemoteChanges,
                          self.activeSyncTask == nil else { return }
                    self.scheduleDebouncedSync()
                }
            }
            NSFileCoordinator.addFilePresenter(presenter)
            filePresenter = presenter
            presenterStopScope = resolved.stopScope
        } catch {
            debugLog("[ICloudSync] Failed to register NSFilePresenter: \(error)")
        }
    }

    private func unregisterFilePresenter() {
        if let filePresenter {
            NSFileCoordinator.removeFilePresenter(filePresenter)
            self.filePresenter = nil
        }
        presenterStopScope?()
        presenterStopScope = nil
    }

    private func startObserversIfNeeded() {
        guard !observersRegistered else { return }
        observersRegistered = true

        let center = NotificationCenter.default
        let dataMutationNotifications: [Notification.Name] = [
            .ehHistoryDidChange,
            .watchLaterChanged,
            .galleryFavoriteChanged,
        ]
        for name in dataMutationNotifications {
            observerTokens.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.isEnabled, !self.isApplyingRemoteChanges else { return }
                        self.scheduleDebouncedSync()
                    }
                }
            )
        }

        lastObservedSettingsDigest = computeSettingsDigest()
        lastObservedReadingProgressDigest = computeReadingProgressDigest()
        observerTokens.append(
            center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.isEnabled,
                          !self.isApplyingRemoteChanges,
                          !self.isWritingInternalSyncKey else { return }
                    let currentSettingsDigest = self.computeSettingsDigest()
                    let currentProgressDigest = self.computeReadingProgressDigest()
                    let settingsChanged = currentSettingsDigest != self.lastObservedSettingsDigest
                    let progressChanged = currentProgressDigest != self.lastObservedReadingProgressDigest
                    guard settingsChanged || progressChanged else { return }
                    if settingsChanged {
                        self.lastObservedSettingsDigest = currentSettingsDigest
                        self.isWritingInternalSyncKey = true
                        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: DefaultsKey.localSettingsUpdatedAt)
                        self.isWritingInternalSyncKey = false
                    }
                    if progressChanged {
                        self.lastObservedReadingProgressDigest = currentProgressDigest
                    }
                    self.scheduleDebouncedSync()
                }
            }
        )

        #if os(macOS)
        let foregroundName = NSApplication.didBecomeActiveNotification
        #else
        let foregroundName = UIApplication.willEnterForegroundNotification
        #endif
        observerTokens.append(
            center.addObserver(forName: foregroundName, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isEnabled else { return }
                    await self.syncNow()
                }
            }
        )
    }

    func scheduleDebouncedSync() {
        guard isEnabled, !isApplyingRemoteChanges else { return }
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, let self, self.isEnabled else { return }
            await self.syncNow()
        }
    }

    // MARK: - Sync Orchestration

    func syncNow() async {
        guard isEnabled else {
            status = .idle
            return
        }
        if let activeSyncTask {
            await activeSyncTask.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performFullSync()
        }
        activeSyncTask = task
        await task.value
        activeSyncTask = nil
    }

    private func performFullSync() async {
        guard !EhDatabase.shared.isDegraded, !EhDatabase.shared.rebuiltAfterQuarantine else {
            status = .failed(ICloudSyncError.degradedDatabase.localizedDescription)
            return
        }
        guard let bookmarkData = UserDefaults.standard.data(forKey: DefaultsKey.folderBookmark) else {
            status = .needsFolder
            return
        }

        if filePresenter == nil {
            refreshFilePresenter()
        }

        status = .syncing
        let input = buildMergeInput()
        let presenter = filePresenter
        isWritingSnapshot = true
        defer { isWritingSnapshot = false }

        do {
            let outcome = try await Task.detached(priority: .utility) {
                try await Self.coordinateSyncSnapshot(
                    bookmarkData: bookmarkData,
                    input: input,
                    filePresenter: presenter
                )
            }.value

            isApplyingRemoteChanges = true
            defer { isApplyingRemoteChanges = false }

            if let refreshedBookmark = outcome.refreshedBookmarkData {
                isWritingInternalSyncKey = true
                UserDefaults.standard.set(refreshedBookmark, forKey: DefaultsKey.folderBookmark)
                isWritingInternalSyncKey = false
            }
            if let remoteSettingsData = outcome.appliedRemoteSettingsData,
               let remoteUpdatedAt = outcome.appliedRemoteSettingsUpdatedAt {
                applyRemoteSettingsJSON(remoteSettingsData, remoteUpdatedAt: remoteUpdatedAt)
            }
            if let mergedBlocked = outcome.mergedBlockedTags {
                AppSettings.shared.applySyncedBlockedTags(
                    mergedBlocked,
                    tombstones: outcome.mergedTagTombstones ?? [:],
                    addedAt: outcome.mergedTagAddedAt ?? [:]
                )
            }
            if !outcome.remoteReadingProgressToApply.isEmpty {
                let defaults = UserDefaults.standard
                for (gidStr, entry) in outcome.remoteReadingProgressToApply {
                    defaults.set(entry.page, forKey: "reading_progress_\(gidStr)")
                    defaults.set(entry.updatedAt, forKey: "reading_progress_ts_\(gidStr)")
                }
            }
            if outcome.appliedRemoteHistory {
                NotificationCenter.default.post(name: .ehHistoryDidChange, object: nil)
            }
            if outcome.appliedRemoteFavorites {
                NotificationCenter.default.post(name: .galleryFavoriteChanged, object: nil)
            }
            if outcome.appliedRemoteWatchLater {
                NotificationCenter.default.post(name: .watchLaterChanged, object: nil)
            }
            lastObservedSettingsDigest = computeSettingsDigest()
            lastObservedReadingProgressDigest = computeReadingProgressDigest()

            let now = Date()
            lastSyncDate = now
            isWritingInternalSyncKey = true
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: DefaultsKey.lastSyncTimestamp)
            isWritingInternalSyncKey = false

            var parts: [String] = []
            if syncHistoryAndProgress {
                parts.append(AppLocalization.format("历史 %lld", outcome.historyCount))
            }
            if syncFavoritesAndWatchLater {
                parts.append(AppLocalization.format("本地收藏 %lld", outcome.localFavoriteCount))
                parts.append(AppLocalization.format("稍后再看 %lld", outcome.watchLaterCount))
            }
            if syncQuickSearchesAndFilters {
                parts.append(AppLocalization.format("快捷搜索 %lld", outcome.quickSearchCount))
            }
            lastSummary = parts.isEmpty ? AppLocalization.localized("偏好设置已同步") : parts.joined(separator: " · ")

            status = .succeeded(now)
            NotificationCenter.default.post(name: .icloudSyncDidComplete, object: nil)
        } catch {
            status = .failed(error.localizedDescription)
            debugLog("[ICloudSync] Sync failed: \(error)")
        }
    }

    private func buildMergeInput() -> ICloudSyncMergeInput {
        let defaults = UserDefaults.standard

        var settingsDict: [String: Any] = [:]
        for key in Self.syncableSettingKeys {
            if let value = defaults.object(forKey: key) {
                settingsDict[key] = value
            }
        }
        let settingsData: Data? = JSONSerialization.isValidJSONObject(settingsDict)
            ? (try? JSONSerialization.data(withJSONObject: settingsDict, options: []))
            : nil

        let prefix = "reading_progress_"
        let tsPrefix = "reading_progress_ts_"
        var localProgress: [String: ICloudReadingProgressEntry] = [:]
        for (key, value) in defaults.dictionaryRepresentation()
        where key.hasPrefix(prefix) && !key.hasPrefix(tsPrefix) {
            let gidStr = String(key.dropFirst(prefix.count))
            guard Int64(gidStr) != nil else { continue }
            if let page = value as? Int, page >= 0 {
                let updatedAt = defaults.double(forKey: "\(tsPrefix)\(gidStr)")
                localProgress[gidStr] = ICloudReadingProgressEntry(page: page, updatedAt: updatedAt)
            }
        }

        return ICloudSyncMergeInput(
            includeSettings: syncSettings,
            includeHistory: syncHistoryAndProgress,
            includeFavorites: syncFavoritesAndWatchLater,
            includeQuickSearches: syncQuickSearchesAndFilters,
            historyLimit: AppSettings.shared.historyInfoSize,
            localSettingsUpdatedAt: defaults.double(forKey: DefaultsKey.localSettingsUpdatedAt),
            localSettingsJSONData: settingsData,
            localBlockedTags: AppSettings.shared.blockedTags.map { $0.lowercased() },
            localTagTombstones: AppSettings.shared.blockedTagTombstones,
            localTagAddedAt: AppSettings.shared.blockedTagAddedAt,
            localReadingProgress: localProgress
        )
    }

    private func computeSettingsDigest() -> Int {
        let defaults = UserDefaults.standard
        var hasher = Hasher()
        for key in Self.syncableSettingKeys {
            hasher.combine(key)
            if let value = defaults.object(forKey: key) {
                hasher.combine(String(describing: value))
            }
        }
        hasher.combine(defaults.stringArray(forKey: "blocked_gallery_tags") ?? [])
        return hasher.finalize()
    }

    private func computeReadingProgressDigest() -> Int {
        let defaults = UserDefaults.standard
        var hasher = Hasher()
        hasher.combine(defaults.object(forKey: "eh_last_reading_gid") as? Int64 ?? 0)
        hasher.combine(defaults.double(forKey: "eh_last_reading_time"))
        let progressTimestamps = defaults.dictionaryRepresentation()
            .filter { $0.key.hasPrefix("reading_progress_ts_") }
            .sorted { $0.key < $1.key }
        for (key, value) in progressTimestamps {
            hasher.combine(key)
            hasher.combine(String(describing: value))
        }
        return hasher.finalize()
    }

    private func applyRemoteSettingsJSON(_ data: Data, remoteUpdatedAt: TimeInterval) {
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let defaults = UserDefaults.standard
        let allowed = Set(Self.syncableSettingKeys)
        for (key, value) in dict where allowed.contains(key) {
            defaults.set(value, forKey: key)
        }
        defaults.set(remoteUpdatedAt, forKey: DefaultsKey.localSettingsUpdatedAt)
    }

    // MARK: - Coordinated iCloud Drive File Sync

    private nonisolated static func resolveSyncDirectory(
        bookmarkData: Data
    ) throws -> (url: URL, refreshedBookmarkData: Data?, stopScope: () -> Void) {
        var isStale = false
        #if os(macOS)
        let url = try URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        #else
        let url = try URL(
            resolvingBookmarkData: bookmarkData,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        #endif
        let accessed = url.startAccessingSecurityScopedResource()
        var refreshedBookmarkData: Data?
        if isStale {
            #if os(macOS)
            refreshedBookmarkData = try? url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            #else
            refreshedBookmarkData = try? url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            #endif
        }
        return (url, refreshedBookmarkData, {
            if accessed { url.stopAccessingSecurityScopedResource() }
        })
    }

    private nonisolated static func coordinateSyncSnapshot(
        bookmarkData: Data,
        input: ICloudSyncMergeInput,
        filePresenter: SyncFilePresenter?
    ) async throws -> ICloudSyncOutcome {
        let resolved = try resolveSyncDirectory(bookmarkData: bookmarkData)
        defer { resolved.stopScope() }
        return try await syncSnapshotAtDirectory(
            resolved.url,
            database: EhDatabase.shared,
            input: input,
            filePresenter: filePresenter,
            refreshedBookmarkData: resolved.refreshedBookmarkData
        )
    }

    nonisolated static func isTombstoneKeyEnabled(_ key: String, input: ICloudSyncMergeInput) -> Bool {
        if key == EhDatabase.historyClearedTombstoneKey || key.hasPrefix("hist:") {
            return input.includeHistory
        }
        if key.hasPrefix("fav:") || key.hasPrefix("wl:") {
            return input.includeFavorites
        }
        if key.hasPrefix("qs:") || key.hasPrefix("bm:") || key.hasPrefix("flt:") {
            return input.includeQuickSearches
        }
        return true
    }

    nonisolated static func commitSnapshot(
        _ encodedData: Data, at snapshotURL: URL, coordinator: NSFileCoordinator,
        snapshotDigest: SHA256.Digest?, conflictDigests: [URL: SHA256.Digest]
    ) throws {
        let fm = FileManager.default
        let placeholderURL = snapshotURL.deletingLastPathComponent()
            .appendingPathComponent(".\(snapshotURL.lastPathComponent).icloud")
        var writeCoordError: NSError?
        var writeError: Error?
        coordinator.coordinate(writingItemAt: snapshotURL, options: .forReplacing, error: &writeCoordError) { url in
            do {
                // 合并期间其他设备可能已写入。持有协调写权限后同时复核主文件及每份冲突。
                let current = fm.fileExists(atPath: url.path) ? try SHA256.hash(data: Data(contentsOf: url)) : nil
                let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []
                guard current == snapshotDigest, conflicts.count == conflictDigests.count,
                      !fm.fileExists(atPath: placeholderURL.path) else {
                    throw ICloudSyncError.snapshotChanged
                }
                for version in conflicts {
                    let digest = try SHA256.hash(data: Data(contentsOf: version.url))
                    guard conflictDigests[version.url] == digest else { throw ICloudSyncError.snapshotChanged }
                }
                try Task.checkCancellation()
                try encodedData.write(to: url, options: .atomic)
                for version in conflicts { version.isResolved = true }
            } catch {
                writeError = error
            }
        }
        if let writeCoordError { throw writeCoordError }
        if let writeError { throw writeError }
    }

    nonisolated static func syncSnapshotAtDirectory(
        _ directoryURL: URL,
        database db: EhDatabase = .shared,
        input: ICloudSyncMergeInput,
        filePresenter: SyncFilePresenter? = nil,
        refreshedBookmarkData: Data? = nil,
        allowDegradedDatabase: Bool = false
    ) async throws -> ICloudSyncOutcome {
        if db.rebuiltAfterQuarantine || (db.isDegraded && !allowDegradedDatabase) {
            throw ICloudSyncError.degradedDatabase
        }
        let fm = FileManager.default
        if !fm.fileExists(atPath: directoryURL.path) {
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
        let snapshotFilename = "ehviewer_sync_snapshot_v1.json"
        let snapshotURL = directoryURL.appendingPathComponent(snapshotFilename)
        let placeholderURL = directoryURL.appendingPathComponent(".\(snapshotFilename).icloud")

        func needsUbiquitousDownload() -> Bool {
            if fm.fileExists(atPath: placeholderURL.path) {
                return true
            }
            if fm.fileExists(atPath: snapshotURL.path),
               let values = try? snapshotURL.resourceValues(
                   forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
               ),
               values.isUbiquitousItem == true,
               values.ubiquitousItemDownloadingStatus != .current {
                return true
            }
            return false
        }

        if needsUbiquitousDownload() {
            try? fm.startDownloadingUbiquitousItem(at: snapshotURL)
            if fm.fileExists(atPath: placeholderURL.path) {
                try? fm.startDownloadingUbiquitousItem(at: placeholderURL)
            }
            let deadline = Date().addingTimeInterval(8.0)
            while Date() < deadline {
                try Task.checkCancellation()
                if !needsUbiquitousDownload() && fm.fileExists(atPath: snapshotURL.path) {
                    break
                }
                try await Task.sleep(for: .milliseconds(300))
            }
            if needsUbiquitousDownload() || !fm.fileExists(atPath: snapshotURL.path) {
                throw ICloudSyncError.downloadingRemoteSnapshot
            }
        }

        var remoteSnapshot: ICloudSyncSnapshot?
        var snapshotDigest: SHA256.Digest?
        var conflictDigests: [URL: SHA256.Digest] = [:]
        let coordinator = NSFileCoordinator(filePresenter: filePresenter)
        var readCoordError: NSError?
        var decodeError: Error?
        var maxSeenSchemaVersion = 0

        coordinator.coordinate(readingItemAt: snapshotURL, options: [], error: &readCoordError) { url in
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            if fm.fileExists(atPath: url.path) {
                do {
                    let data = try Data(contentsOf: url)
                    snapshotDigest = SHA256.hash(data: data)
                    if data.isEmpty {
                        decodeError = ICloudSyncError.corruptedRemoteSnapshot("空快照文件（0 字节）")
                    } else {
                        let decoded = try decoder.decode(ICloudSyncSnapshot.self, from: data)
                        maxSeenSchemaVersion = max(maxSeenSchemaVersion, decoded.schemaVersion)
                        remoteSnapshot = decoded
                    }
                } catch {
                    decodeError = error
                }
            }

            if decodeError == nil,
               let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: url),
               !conflicts.isEmpty {
                for version in conflicts {
                    do {
                        let conflictData = try Data(contentsOf: version.url)
                        if conflictData.isEmpty {
                            decodeError = ICloudSyncError.corruptedRemoteSnapshot("冲突快照为空（0 字节）")
                            break
                        }
                        let conflictSnapshot = try decoder.decode(ICloudSyncSnapshot.self, from: conflictData)
                        maxSeenSchemaVersion = max(maxSeenSchemaVersion, conflictSnapshot.schemaVersion)
                        if conflictSnapshot.schemaVersion > ICloudSyncSnapshot.currentSchemaVersion {
                            break
                        }
                        if let existing = remoteSnapshot {
                            remoteSnapshot = mergeSnapshots(existing, conflictSnapshot)
                        } else {
                            remoteSnapshot = conflictSnapshot
                        }
                        conflictDigests[version.url] = SHA256.hash(data: conflictData)
                    } catch {
                        debugLog("[ICloudSync] Failed to decode conflict version: \(error)")
                        decodeError = error
                        break
                    }
                }
            }
        }
        if let readCoordError { throw readCoordError }
        if let decodeError {
            debugLog("[ICloudSync] Aborting sync because remote snapshot failed to decode: \(decodeError)")
            if let syncError = decodeError as? ICloudSyncError { throw syncError }
            throw ICloudSyncError.corruptedRemoteSnapshot(decodeError.localizedDescription)
        }
        if maxSeenSchemaVersion > ICloudSyncSnapshot.currentSchemaVersion {
            throw ICloudSyncError.unsupportedSchemaVersion(maxSeenSchemaVersion)
        }

        let remote = remoteSnapshot ?? ICloudSyncSnapshot()

        var appliedRemoteSettingsData: Data?
        var appliedRemoteSettingsUpdatedAt: TimeInterval?
        let finalSettingsData: Data?
        let finalSettingsUpdatedAt: TimeInterval
        let mergedBlockedTags: [String]
        let mergedTagTombstones: [String: TimeInterval]
        let mergedTagAddedAt: [String: TimeInterval]

        if input.includeSettings {
            if remote.settingsUpdatedAt > input.localSettingsUpdatedAt,
               let remoteData = remote.settingsJSONData {
                appliedRemoteSettingsData = remoteData
                appliedRemoteSettingsUpdatedAt = remote.settingsUpdatedAt
                finalSettingsData = remoteData
                finalSettingsUpdatedAt = remote.settingsUpdatedAt
            } else {
                finalSettingsData = input.localSettingsJSONData
                if input.localSettingsUpdatedAt > 0 {
                    finalSettingsUpdatedAt = input.localSettingsUpdatedAt
                } else {
                    finalSettingsUpdatedAt = input.localSettingsJSONData != nil ? Date().timeIntervalSince1970 : 0
                }
            }
            let tagOutcome = mergeBlockedTags(
                localTags: input.localBlockedTags,
                localTombstones: input.localTagTombstones,
                localAddedAt: input.localTagAddedAt,
                localSettingsUpdatedAt: input.localSettingsUpdatedAt,
                remoteTags: remote.blockedTags,
                remoteTombstones: remote.tagTombstones,
                remoteAddedAt: remote.tagAddedAt
            )
            mergedBlockedTags = tagOutcome.tags
            mergedTagTombstones = tagOutcome.tombstones
            mergedTagAddedAt = tagOutcome.addedAt
        } else {
            finalSettingsData = remote.settingsJSONData
            finalSettingsUpdatedAt = remote.settingsUpdatedAt
            mergedBlockedTags = remote.blockedTags
            mergedTagTombstones = remote.tagTombstones
            mergedTagAddedAt = remote.tagAddedAt
        }

        var mergedProgress = remote.readingProgress
        var remoteProgressToApply: [String: ICloudReadingProgressEntry] = [:]
        if input.includeHistory {
            for (gidStr, localEntry) in input.localReadingProgress {
                if let remoteEntry = remote.readingProgress[gidStr] {
                    if shouldPrefer(localEntry, over: remoteEntry) {
                        mergedProgress[gidStr] = localEntry
                    } else if shouldPrefer(remoteEntry, over: localEntry) {
                        remoteProgressToApply[gidStr] = remoteEntry
                        mergedProgress[gidStr] = remoteEntry
                    } else {
                        mergedProgress[gidStr] = remoteEntry
                    }
                } else {
                    mergedProgress[gidStr] = localEntry
                }
            }
            for (gidStr, remoteEntry) in remote.readingProgress where input.localReadingProgress[gidStr] == nil {
                remoteProgressToApply[gidStr] = remoteEntry
            }
            if mergedProgress.count > 1000 {
                let trimmed = mergedProgress.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(1000)
                mergedProgress = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
            }
        }

        var mergedTombstones = try db.mergeSyncTombstones(
            remote.tombstones,
            isKeyEnabled: { Self.isTombstoneKeyEnabled($0, input: input) }
        )
        let localHistory = try db.getAllHistory(limit: max(input.historyLimit, 2000))
        let localFavorites = try db.getAllLocalFavorites()
        let localWatchLater = try db.getAllWatchLater()
        let localQuickSearches = try db.getAllQuickSearches()
        let localBookmarks = try db.getAllBookmarks()
        let localFilters = try db.getAllFilters()

        var historyGIDsToDeleteLocally: [Int64] = []
        var localFavoriteGIDsToDeleteLocally: [Int64] = []
        var watchLaterGIDsToDeleteLocally: [Int64] = []
        var bookmarkGIDsToDeleteLocally: [Int64] = []
        var quickSearchIDsToDeleteLocally: [Int64] = []
        var filterIDsToDeleteLocally: [Int64] = []
        var obsoleteTombstoneKeys: Set<String> = []

        var historyToApply: [HistoryRecord] = []
        var favoritesToApply: [LocalFavoriteRecord] = []
        var watchLaterToApply: [WatchLaterRecord] = []
        var quickSearchesToApply: [QuickSearchRecord] = []
        var bookmarksToApply: [BookmarkRecord] = []
        var filtersToApply: [FilterRecord] = []

        var appliedRemoteHistory = false
        var appliedRemoteFavorites = false
        var appliedRemoteWatchLater = false

        let mergedHistory: [HistoryRecord]
        if input.includeHistory {
            let histClearedAt = mergedTombstones[EhDatabase.historyClearedTombstoneKey] ?? 0
            let isHistoryDeleted: (HistoryRecord) -> Bool = { record in
                let ts = record.date.timeIntervalSince1970
                if histClearedAt >= ts { return true }
                if let deletedAt = mergedTombstones[EhDatabase.historyTombstoneKey(gid: record.gid)],
                   deletedAt >= ts {
                    return true
                }
                return false
            }
            let (merged, toApply, toDelete) = filterAndMergeByGID(
                local: localHistory,
                remote: remote.history,
                gid: \.gid,
                date: \.date,
                isDeleted: isHistoryDeleted
            )
            let applyGIDs = Set(toApply.map(\.gid))
            historyGIDsToDeleteLocally = toDelete.filter { !applyGIDs.contains($0) }
            historyToApply = toApply
            if !historyGIDsToDeleteLocally.isEmpty || !toApply.isEmpty { appliedRemoteHistory = true }
            for record in merged {
                let key = EhDatabase.historyTombstoneKey(gid: record.gid)
                if let deletedAt = mergedTombstones[key], record.date.timeIntervalSince1970 > deletedAt {
                    obsoleteTombstoneKeys.insert(key)
                }
            }
            mergedHistory = Array(merged.sorted { $0.date > $1.date }.prefix(input.historyLimit))
        } else {
            mergedHistory = remote.history
        }

        let mergedFavorites: [LocalFavoriteRecord]
        let mergedWatchLater: [WatchLaterRecord]
        if input.includeFavorites {
            let isFavDeleted: (LocalFavoriteRecord) -> Bool = { record in
                guard let deletedAt = mergedTombstones[EhDatabase.localFavoriteTombstoneKey(gid: record.gid)] else {
                    return false
                }
                return deletedAt >= record.date.timeIntervalSince1970
            }
            let (favMerged, favToApply, favToDelete) = filterAndMergeByGID(
                local: localFavorites,
                remote: remote.localFavorites,
                gid: \.gid,
                date: \.date,
                isDeleted: isFavDeleted
            )
            let favApplyGIDs = Set(favToApply.map(\.gid))
            localFavoriteGIDsToDeleteLocally = favToDelete.filter { !favApplyGIDs.contains($0) }
            favoritesToApply = favToApply
            if !localFavoriteGIDsToDeleteLocally.isEmpty || !favToApply.isEmpty { appliedRemoteFavorites = true }
            for record in favMerged {
                let key = EhDatabase.localFavoriteTombstoneKey(gid: record.gid)
                if let deletedAt = mergedTombstones[key], record.date.timeIntervalSince1970 > deletedAt {
                    obsoleteTombstoneKeys.insert(key)
                }
            }
            mergedFavorites = favMerged.sorted { $0.date > $1.date }

            let isWLDeleted: (WatchLaterRecord) -> Bool = { record in
                guard let deletedAt = mergedTombstones[EhDatabase.watchLaterTombstoneKey(gid: record.gid)] else {
                    return false
                }
                return deletedAt >= record.date.timeIntervalSince1970
            }
            let (wlMerged, wlToApply, wlToDelete) = filterAndMergeByGID(
                local: localWatchLater,
                remote: remote.watchLater,
                gid: \.gid,
                date: \.date,
                isDeleted: isWLDeleted
            )
            let wlApplyGIDs = Set(wlToApply.map(\.gid))
            watchLaterGIDsToDeleteLocally = wlToDelete.filter { !wlApplyGIDs.contains($0) }
            watchLaterToApply = wlToApply
            if !watchLaterGIDsToDeleteLocally.isEmpty || !wlToApply.isEmpty { appliedRemoteWatchLater = true }
            for record in wlMerged {
                let key = EhDatabase.watchLaterTombstoneKey(gid: record.gid)
                if let deletedAt = mergedTombstones[key], record.date.timeIntervalSince1970 > deletedAt {
                    obsoleteTombstoneKeys.insert(key)
                }
            }
            mergedWatchLater = wlMerged.sorted { $0.date > $1.date }
        } else {
            mergedFavorites = remote.localFavorites
            mergedWatchLater = remote.watchLater
        }

        let mergedQuickSearches: [QuickSearchRecord]
        let mergedBookmarks: [BookmarkRecord]
        let mergedFilters: [FilterRecord]
        if input.includeQuickSearches {
            let isQSDeleted: (QuickSearchRecord) -> Bool = { record in
                guard let deletedAt = mergedTombstones[EhDatabase.quickSearchTombstoneKey(record)] else {
                    return false
                }
                return deletedAt >= record.date.timeIntervalSince1970
            }
            var survivingLocalQS: [QuickSearchRecord] = []
            for record in localQuickSearches {
                if isQSDeleted(record) {
                    if let id = record.id { quickSearchIDsToDeleteLocally.append(id) }
                } else {
                    survivingLocalQS.append(record)
                }
            }
            var localQSKeys = Set(survivingLocalQS.map(EhDatabase.quickSearchTombstoneKey))
            var combinedQS = survivingLocalQS
            for remoteQS in remote.quickSearches where !isQSDeleted(remoteQS) {
                if localQSKeys.insert(EhDatabase.quickSearchTombstoneKey(remoteQS)).inserted {
                    var copy = remoteQS
                    copy.id = nil
                    quickSearchesToApply.append(copy)
                    combinedQS.append(copy)
                }
            }
            for record in combinedQS {
                let key = EhDatabase.quickSearchTombstoneKey(record)
                if let deletedAt = mergedTombstones[key], record.date.timeIntervalSince1970 > deletedAt {
                    obsoleteTombstoneKeys.insert(key)
                }
            }
            mergedQuickSearches = combinedQS

            let isBMDeleted: (BookmarkRecord) -> Bool = { record in
                guard let deletedAt = mergedTombstones[EhDatabase.bookmarkTombstoneKey(gid: record.gid)] else {
                    return false
                }
                return deletedAt >= record.date.timeIntervalSince1970
            }
            let (bmMerged, bmToApply, bmToDelete) = filterAndMergeByGID(
                local: localBookmarks,
                remote: remote.bookmarks,
                gid: \.gid,
                date: \.date,
                isDeleted: isBMDeleted
            )
            let bmApplyGIDs = Set(bmToApply.map(\.gid))
            bookmarkGIDsToDeleteLocally = bmToDelete.filter { !bmApplyGIDs.contains($0) }
            bookmarksToApply = bmToApply
            for record in bmMerged {
                let key = EhDatabase.bookmarkTombstoneKey(gid: record.gid)
                if let deletedAt = mergedTombstones[key], record.date.timeIntervalSince1970 > deletedAt {
                    obsoleteTombstoneKeys.insert(key)
                }
            }
            mergedBookmarks = bmMerged.sorted { $0.date > $1.date }

            let isFilterDeleted: (FilterRecord) -> Bool = { record in
                guard let deletedAt = mergedTombstones[EhDatabase.filterTombstoneKey(record)] else {
                    return false
                }
                return deletedAt >= record.date.timeIntervalSince1970
            }
            var survivingLocalFilters: [FilterRecord] = []
            for record in localFilters {
                if isFilterDeleted(record) {
                    if let id = record.id { filterIDsToDeleteLocally.append(id) }
                } else {
                    survivingLocalFilters.append(record)
                }
            }
            var localFilterKeys = Set(survivingLocalFilters.map(EhDatabase.filterTombstoneKey))
            var combinedFilters = survivingLocalFilters
            for remoteFilter in remote.filters where !isFilterDeleted(remoteFilter) {
                if localFilterKeys.insert(EhDatabase.filterTombstoneKey(remoteFilter)).inserted {
                    var copy = remoteFilter
                    copy.id = nil
                    filtersToApply.append(copy)
                    combinedFilters.append(copy)
                }
            }
            for record in combinedFilters {
                let key = EhDatabase.filterTombstoneKey(record)
                if let deletedAt = mergedTombstones[key], record.date.timeIntervalSince1970 > deletedAt {
                    obsoleteTombstoneKeys.insert(key)
                }
            }
            mergedFilters = combinedFilters
        } else {
            mergedQuickSearches = remote.quickSearches
            mergedBookmarks = remote.bookmarks
            mergedFilters = remote.filters
        }

        // 先按墓碑清理本地过期记录，再写入新到达/重新添加的远端记录，避免先写后删导致本地记录丢失
        try db.purgeRecordsMatchingSyncTombstones(
            historyGIDs: historyGIDsToDeleteLocally,
            localFavoriteGIDs: localFavoriteGIDsToDeleteLocally,
            watchLaterGIDs: watchLaterGIDsToDeleteLocally,
            bookmarkGIDs: bookmarkGIDsToDeleteLocally,
            quickSearchIDs: quickSearchIDsToDeleteLocally,
            filterIDs: filterIDsToDeleteLocally
        )

        for record in historyToApply {
            try db.insertHistory(record)
        }
        if appliedRemoteHistory {
            try db.trimHistory(maxCount: input.historyLimit)
        }
        for record in favoritesToApply {
            try db.insertLocalFavorite(record)
        }
        for record in watchLaterToApply {
            try db.saveToWatchLater(record)
        }
        for record in quickSearchesToApply {
            try db.insertQuickSearch(record)
        }
        for record in bookmarksToApply {
            try db.insertBookmark(record)
        }
        for record in filtersToApply {
            try db.insertFilter(record)
        }

        if !obsoleteTombstoneKeys.isEmpty {
            for key in obsoleteTombstoneKeys {
                mergedTombstones.removeValue(forKey: key)
            }
            try db.deleteSyncTombstones(Array(obsoleteTombstoneKeys))
        }

        let updatedSnapshot = ICloudSyncSnapshot(
            schemaVersion: ICloudSyncSnapshot.currentSchemaVersion,
            updatedAt: Date(),
            settingsUpdatedAt: finalSettingsUpdatedAt,
            settingsJSONData: finalSettingsData,
            blockedTags: mergedBlockedTags,
            tagTombstones: mergedTagTombstones,
            tagAddedAt: mergedTagAddedAt,
            readingProgress: mergedProgress,
            history: mergedHistory,
            localFavorites: mergedFavorites,
            watchLater: mergedWatchLater,
            quickSearches: mergedQuickSearches,
            bookmarks: mergedBookmarks,
            filters: mergedFilters,
            tombstones: mergedTombstones
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let encodedData = try encoder.encode(updatedSnapshot)

        try commitSnapshot(encodedData, at: snapshotURL, coordinator: coordinator,
                           snapshotDigest: snapshotDigest, conflictDigests: conflictDigests)

        return ICloudSyncOutcome(
            appliedRemoteSettingsData: appliedRemoteSettingsData,
            appliedRemoteSettingsUpdatedAt: appliedRemoteSettingsUpdatedAt,
            mergedBlockedTags: input.includeSettings ? mergedBlockedTags : nil,
            mergedTagTombstones: input.includeSettings ? mergedTagTombstones : nil,
            mergedTagAddedAt: input.includeSettings ? mergedTagAddedAt : nil,
            remoteReadingProgressToApply: remoteProgressToApply,
            refreshedBookmarkData: refreshedBookmarkData,
            historyCount: mergedHistory.count,
            localFavoriteCount: mergedFavorites.count,
            watchLaterCount: mergedWatchLater.count,
            quickSearchCount: mergedQuickSearches.count,
            appliedRemoteHistory: appliedRemoteHistory,
            appliedRemoteFavorites: appliedRemoteFavorites,
            appliedRemoteWatchLater: appliedRemoteWatchLater
        )
    }

    // MARK: - Merge Helpers

    private nonisolated static func shouldPrefer(
        _ candidate: ICloudReadingProgressEntry,
        over existing: ICloudReadingProgressEntry
    ) -> Bool {
        if candidate.updatedAt != existing.updatedAt {
            return candidate.updatedAt > existing.updatedAt
        }
        return candidate.page > existing.page
    }

    private nonisolated static func mergeTimestampDictionaries(
        _ lhs: [String: TimeInterval],
        _ rhs: [String: TimeInterval],
        cutoff: TimeInterval? = nil,
        lowercasingKeys: Bool = false
    ) -> [String: TimeInterval] {
        var merged: [String: TimeInterval] = [:]
        for (rawKey, ts) in lhs {
            let key = lowercasingKeys ? rawKey.lowercased() : rawKey
            if let cutoff, ts < cutoff { continue }
            merged[key] = max(merged[key] ?? 0, ts)
        }
        for (rawKey, ts) in rhs {
            let key = lowercasingKeys ? rawKey.lowercased() : rawKey
            if let cutoff, ts < cutoff { continue }
            merged[key] = max(merged[key] ?? 0, ts)
        }
        return merged
    }

    private nonisolated static func mergeBlockedTags(
        localTags: [String],
        localTombstones: [String: TimeInterval],
        localAddedAt: [String: TimeInterval],
        localSettingsUpdatedAt: TimeInterval,
        remoteTags: [String],
        remoteTombstones: [String: TimeInterval],
        remoteAddedAt: [String: TimeInterval]
    ) -> (tags: [String], tombstones: [String: TimeInterval], addedAt: [String: TimeInterval]) {
        let retentionSeconds: TimeInterval = 90 * 86400
        let cutoff = Date().timeIntervalSince1970 - retentionSeconds

        var tombstones = mergeTimestampDictionaries(
            localTombstones,
            remoteTombstones,
            cutoff: cutoff,
            lowercasingKeys: true
        )
        var addedAt = mergeTimestampDictionaries(
            localAddedAt,
            remoteAddedAt,
            lowercasingKeys: true
        )

        let localSet = Set(localTags.map { $0.lowercased() }.filter { !$0.isEmpty })
        let remoteSet = Set(remoteTags.map { $0.lowercased() }.filter { !$0.isEmpty })
        let candidates = localSet.union(remoteSet)

        var surviving: Set<String> = []
        for tag in candidates {
            if let deletedAt = tombstones[tag] {
                if let explicitAdded = addedAt[tag] {
                    if explicitAdded > deletedAt {
                        surviving.insert(tag)
                        tombstones.removeValue(forKey: tag)
                    }
                } else if localSet.contains(tag) && deletedAt < localSettingsUpdatedAt {
                    // Legacy local tag without per-tag addedAt, updated more recently than the tombstone
                    surviving.insert(tag)
                }
            } else {
                surviving.insert(tag)
            }
        }

        addedAt = addedAt.filter { surviving.contains($0.key) }
        return (surviving.sorted(), tombstones, addedAt)
    }

    private nonisolated static func mergeSnapshots(
        _ base: ICloudSyncSnapshot,
        _ incoming: ICloudSyncSnapshot
    ) -> ICloudSyncSnapshot {
        let cutoff = Date().timeIntervalSince1970 - 90 * 86400
        let mergedTombstones = mergeTimestampDictionaries(base.tombstones, incoming.tombstones, cutoff: cutoff)

        let useIncomingSettings = incoming.settingsUpdatedAt > base.settingsUpdatedAt && incoming.settingsJSONData != nil
        let mergedSettingsData = useIncomingSettings ? incoming.settingsJSONData : base.settingsJSONData
        let mergedSettingsUpdatedAt = max(base.settingsUpdatedAt, incoming.settingsUpdatedAt)

        let tagOutcome = mergeBlockedTags(
            localTags: base.blockedTags,
            localTombstones: base.tagTombstones,
            localAddedAt: base.tagAddedAt,
            localSettingsUpdatedAt: base.settingsUpdatedAt,
            remoteTags: incoming.blockedTags,
            remoteTombstones: incoming.tagTombstones,
            remoteAddedAt: incoming.tagAddedAt
        )

        var mergedProgress = base.readingProgress
        for (gidStr, entry) in incoming.readingProgress {
            if let existing = mergedProgress[gidStr] {
                if shouldPrefer(entry, over: existing) {
                    mergedProgress[gidStr] = entry
                }
            } else {
                mergedProgress[gidStr] = entry
            }
        }

        let mergedHistory = mergeByGID(local: base.history, remote: incoming.history, gid: \.gid, date: \.date).merged
        let mergedFavorites = mergeByGID(local: base.localFavorites, remote: incoming.localFavorites, gid: \.gid, date: \.date).merged
        let mergedWatchLater = mergeByGID(local: base.watchLater, remote: incoming.watchLater, gid: \.gid, date: \.date).merged
        let mergedBookmarks = mergeByGID(local: base.bookmarks, remote: incoming.bookmarks, gid: \.gid, date: \.date).merged

        var qsByKey: [String: QuickSearchRecord] = [:]
        for item in base.quickSearches + incoming.quickSearches {
            let key = EhDatabase.quickSearchTombstoneKey(item)
            if let existing = qsByKey[key] {
                if item.date > existing.date { qsByKey[key] = item }
            } else {
                qsByKey[key] = item
            }
        }

        var filterByKey: [String: FilterRecord] = [:]
        for item in base.filters + incoming.filters {
            let key = EhDatabase.filterTombstoneKey(item)
            if let existing = filterByKey[key] {
                if item.date > existing.date { filterByKey[key] = item }
            } else {
                filterByKey[key] = item
            }
        }

        return ICloudSyncSnapshot(
            schemaVersion: max(base.schemaVersion, incoming.schemaVersion),
            updatedAt: max(base.updatedAt, incoming.updatedAt),
            settingsUpdatedAt: mergedSettingsUpdatedAt,
            settingsJSONData: mergedSettingsData,
            blockedTags: tagOutcome.tags,
            tagTombstones: tagOutcome.tombstones,
            tagAddedAt: tagOutcome.addedAt,
            readingProgress: mergedProgress,
            history: mergedHistory,
            localFavorites: mergedFavorites,
            watchLater: mergedWatchLater,
            quickSearches: Array(qsByKey.values),
            bookmarks: mergedBookmarks,
            filters: Array(filterByKey.values),
            tombstones: mergedTombstones
        )
    }

    private nonisolated static func filterAndMergeByGID<T>(
        local: [T],
        remote: [T],
        gid: KeyPath<T, Int64>,
        date: KeyPath<T, Date>,
        isDeleted: (T) -> Bool
    ) -> (merged: [T], toApplyLocally: [T], gidsToDeleteLocally: [Int64]) {
        var survivingLocal: [T] = []
        var gidsToDeleteLocally: [Int64] = []
        for item in local {
            if isDeleted(item) {
                gidsToDeleteLocally.append(item[keyPath: gid])
            } else {
                survivingLocal.append(item)
            }
        }
        let survivingRemote = remote.filter { !isDeleted($0) }
        let (merged, toApply) = mergeByGID(local: survivingLocal, remote: survivingRemote, gid: gid, date: date)
        return (merged, toApply, gidsToDeleteLocally)
    }

    private nonisolated static func mergeByGID<T>(
        local: [T],
        remote: [T],
        gid: KeyPath<T, Int64>,
        date: KeyPath<T, Date>
    ) -> (merged: [T], remoteToApplyLocally: [T]) {
        var byGID: [Int64: T] = [:]
        for item in local {
            byGID[item[keyPath: gid]] = item
        }
        var toApply: [T] = []
        for remoteItem in remote {
            let key = remoteItem[keyPath: gid]
            if let existing = byGID[key] {
                if remoteItem[keyPath: date] > existing[keyPath: date] {
                    byGID[key] = remoteItem
                    toApply.append(remoteItem)
                }
            } else {
                byGID[key] = remoteItem
                toApply.append(remoteItem)
            }
        }
        return (Array(byGID.values), toApply)
    }
}
