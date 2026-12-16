import Foundation
import Observation
import EhAPI
import EhCookie
import EhDatabase
import EhModels
import EhSettings

/// Incrementally mirrors cloud-favorite list metadata into GRDB. Network pages
/// are committed one at a time, while stale rows are pruned only after the
/// complete cursor chain succeeds.
@MainActor
@Observable
final class FavoriteMetadataIndexService {
    static let shared = FavoriteMetadataIndexService()

    enum SyncOutcome {
        case complete, unchanged, busy, cancelled
        case failed(String)
    }

    private static let activeAccountDefaultsKey = "favoriteMetadataIndex.activeAccount"
    private static let lastSyncKeyPrefix = "favoriteMetadataIndex.lastSync."

    private(set) var isSyncing = false
    private(set) var indexedCount = 0
    private(set) var completedPages = 0
    private(set) var lastError: String?
    private(set) var revision = 0

    @ObservationIgnored private var syncTask: Task<Void, Never>?
    private(set) var session: UUID?
    private var activeAccount: String?

    var currentSession: UUID? {
        activeAccount == Self.currentAccountKey() ? session : nil
    }
    @ObservationIgnored private let refreshInterval: TimeInterval = 6 * 60 * 60

    static func currentAccountKey() -> String {
        if let memberId = EhCookieManager.shared.memberId, !memberId.isEmpty {
            return "uid:\(memberId)"
        }
        return "anonymous"
    }

    /// Ensures the local cloud-favorite metadata cache belongs to `accountKey`.
    /// When the active account changes (switch or sign-out), stale rows from the
    /// previous account are cleared immediately so they are never leaked.
    @discardableResult
    func ensureAccountScope(
        accountKey: String = FavoriteMetadataIndexService.currentAccountKey(),
        database: EhDatabase = .shared,
        defaults: UserDefaults = .standard
    ) -> Bool {
        let previousAccount = defaults.string(forKey: Self.activeAccountDefaultsKey)
        guard activeAccount != accountKey || session == nil else { return false }
        session = nil
        activeAccount = nil
        indexedCount = 0
        completedPages = 0
        do {
            session = try database.openFavoriteIndex(account: accountKey)
            activeAccount = accountKey
        } catch {
            defaults.removeObject(forKey: Self.activeAccountDefaultsKey)
            lastError = error.localizedDescription
            return false
        }
        if previousAccount != accountKey { Self.clearLastSyncTimestamps(in: defaults) }
        defaults.set(accountKey, forKey: Self.activeAccountDefaultsKey)
        lastError = nil
        revision &+= 1
        return true
    }

    /// Cancels any in-flight sync and wipes cached cloud-favorite metadata when
    /// signing out or switching accounts.
    func invalidateForAccountChange(
        database: EhDatabase = .shared,
        defaults: UserDefaults = .standard
    ) {
        activeAccount = nil
        session = nil
        syncTask?.cancel()
        syncTask = nil
        do {
            try database.clearAllFavoriteMetadata()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        Self.clearLastSyncTimestamps(in: defaults)
        defaults.removeObject(forKey: Self.activeAccountDefaultsKey)
        indexedCount = 0
        completedPages = 0
        revision &+= 1
    }

    private static func clearLastSyncTimestamps(in defaults: UserDefaults) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(lastSyncKeyPrefix) {
            defaults.removeObject(forKey: key)
        }
    }

    @discardableResult
    func syncIfNeeded(force: Bool = false) async -> SyncOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard !AccountSignOut.shared.isRunning, EhCookieManager.shared.isSignedIn else { return .cancelled }
        let accountKey = Self.currentAccountKey()
        guard accountKey != "anonymous" else { return .cancelled }
        ensureAccountScope(accountKey: accountKey)
        guard let session = currentSession else {
            return .failed(lastError ?? AppLocalization.localized("数据库读取失败"))
        }
        guard !isSyncing else { return .busy }

        let site = AppSettings.shared.gallerySite
        let defaultsKey = "\(Self.lastSyncKeyPrefix)\(accountKey).\(site.rawValue)"
        let lastSync = UserDefaults.standard.object(forKey: defaultsKey) as? Date
        let siteValue = site.rawValue
        let existingCount = await Task.detached(priority: .utility) {
            (try? EhDatabase.shared.favoriteMetadataCount(site: siteValue, session: session)) ?? 0
        }.value
        guard !Task.isCancelled else { return .cancelled }
        guard !isSyncing else { return .busy }
        guard currentSession == session else { return .cancelled }
        indexedCount = existingCount
        guard force || existingCount == 0 || lastSync.map({ Date().timeIntervalSince($0) > refreshInterval }) != false else {
            return .unchanged
        }

        isSyncing = true
        defer { isSyncing = false }
        completedPages = 0
        lastError = nil
        let syncID = UUID().uuidString
        let syncedAt = Date()

        do {
            var href = FavListUrlBuilder(favCat: -1).build(site: site)
            var visited: Set<String> = []
            var serverOrder = 0
            var reachedEnd = false

            while visited.insert(href).inserted, completedPages < 2_000 {
                try Task.checkCancellation()
                guard currentSession == session else { return .cancelled }
                let result = try await EhAPI.shared.getGalleryList(url: href)
                try Task.checkCancellation()
                guard currentSession == session else { return .cancelled }

                let records = result.galleries.map { gallery in
                    defer { serverOrder += 1 }
                    return gallery.favoriteMetadataRecord(
                        site: site,
                        serverOrder: serverOrder,
                        syncID: syncID,
                        syncedAt: syncedAt
                    )
                }
                try await Task.detached(priority: .utility) {
                    try EhDatabase.shared.saveFavoriteMetadataPage(records, session: session)
                }.value
                guard currentSession == session else {
                    return .cancelled
                }
                completedPages += 1

                guard let next = result.nextHref, !next.isEmpty else {
                    reachedEnd = true
                    break
                }
                href = resolved(next, site: site)
                // Be courteous to EH and keep this background mirror below
                // interactive browsing traffic.
                try await Task.sleep(for: .milliseconds(100))
            }

            // A repeated cursor or safety limit is incomplete, not an empty
            // final page. Never prune the previous index in that situation.
            guard reachedEnd else { throw URLError(.badServerResponse) }
            try Task.checkCancellation()
            guard currentSession == session else { return .cancelled }
            try await Task.detached(priority: .utility) {
                try EhDatabase.shared.finishFavoriteMetadataSync(site: siteValue, syncID: syncID, session: session)
            }.value
            guard currentSession == session else {
                return .cancelled
            }
            let finalCount = try await Task.detached(priority: .utility) {
                try EhDatabase.shared.favoriteMetadataCount(site: siteValue, session: session)
            }.value
            guard currentSession == session else { return .cancelled }
            indexedCount = finalCount
            UserDefaults.standard.set(Date(), forKey: defaultsKey)
            revision &+= 1
            return .complete
        } catch is CancellationError {
            // A later appearance or explicit refresh resumes with a fresh
            // generation; the last complete index remains queryable.
            return .cancelled
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return .cancelled }
            guard currentSession == session else { return .cancelled }
            lastError = error.localizedDescription
            let fallbackCount = await Task.detached(priority: .utility) {
                try? EhDatabase.shared.favoriteMetadataCount(site: siteValue, session: session)
            }.value
            guard currentSession == session else { return .cancelled }
            indexedCount = fallbackCount ?? indexedCount
            return .failed(error.localizedDescription)
        }
    }

    func forceSync() {
        guard !isSyncing else { return }
        syncTask?.cancel()
        syncTask = Task { _ = await syncIfNeeded(force: true) }
    }

    private func resolved(_ href: String, site: EhSite) -> String {
        if let url = URL(string: href), url.scheme != nil { return url.absoluteString }
        return URL(string: href, relativeTo: URL(string: EhURL.host(for: site)))?
            .absoluteURL.absoluteString ?? href
    }
}
