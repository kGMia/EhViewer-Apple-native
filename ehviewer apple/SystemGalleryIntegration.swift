import Foundation
import CoreSpotlight
import UniformTypeIdentifiers
import EhModels
import EhDatabase
import EhDownload
import EhSpider

/// Native discovery and continuity hooks shared by Spotlight and Handoff.
enum SystemGalleryIntegration {
    static let activityType = "kgmia.ehviewer-apple.view-gallery"
    private static let spotlightDomain = "kgmia.ehviewer-apple.galleries"

    nonisolated static func deepLink(for gallery: GalleryInfo) -> URL? {
        var components = URLComponents()
        components.scheme = "ehviewer"
        components.host = "gallery"
        components.queryItems = [
            URLQueryItem(name: "gid", value: String(gallery.gid)),
            URLQueryItem(name: "token", value: gallery.token)
        ]
        return components.url
    }

    static func configure(_ activity: NSUserActivity, gallery: GalleryInfo) {
        activity.title = gallery.bestTitle
        var userInfo: [String: Any] = [
            "gid": gallery.gid,
            "token": gallery.token,
            "pages": gallery.pages,
            "category": gallery.category.rawValue
        ]
        if let title = gallery.title { userInfo["title"] = title }
        if let titleJpn = gallery.titleJpn { userInfo["titleJpn"] = titleJpn }
        if let thumb = gallery.thumb { userInfo["thumb"] = thumb }
        if let uploader = gallery.uploader { userInfo["uploader"] = uploader }
        activity.userInfo = userInfo
        activity.requiredUserInfoKeys = ["gid", "token"]
        // Do not publish a website fallback. On a second Apple device this made
        // Handoff advertise the activity as Safari instead of EhViewer.
        activity.webpageURL = nil
        activity.isEligibleForHandoff = true
        activity.isEligibleForSearch = true
        activity.isEligibleForPublicIndexing = false
        activity.persistentIdentifier = NSUserActivityPersistentIdentifier("gallery-\(gallery.gid)")
        activity.contentAttributeSet = attributes(for: gallery)
    }

    static func gallery(from activity: NSUserActivity) -> GalleryInfo? {
        guard activity.activityType == activityType else { return nil }
        let rawGID = activity.userInfo?["gid"]
        let gid = (rawGID as? Int64)
            ?? (rawGID as? NSNumber)?.int64Value
            ?? (rawGID as? String).flatMap(Int64.init)
        guard let gid,
              let token = activity.userInfo?["token"] as? String,
              !token.isEmpty
        else { return nil }
        let userInfo = activity.userInfo
        let pages = (userInfo?["pages"] as? NSNumber)?.intValue
            ?? (userInfo?["pages"] as? Int)
            ?? 0
        let categoryRaw = (userInfo?["category"] as? NSNumber)?.intValue
            ?? (userInfo?["category"] as? Int)
            ?? EhCategory.misc.rawValue
        let identity = GalleryInfo(
            gid: gid,
            token: token,
            title: userInfo?["title"] as? String ?? activity.title,
            titleJpn: userInfo?["titleJpn"] as? String,
            thumb: userInfo?["thumb"] as? String,
            category: EhCategory(rawValue: categoryRaw),
            uploader: userInfo?["uploader"] as? String,
            pages: pages
        )
        return GalleryCache.shared.mergeCachedMetadata(into: [identity]).first ?? identity
    }

    static func index(_ gallery: GalleryInfo) async {
        let localCover = await Task.detached(priority: .utility) {
            localCoverURL(for: gallery)
        }.value
        let item = CSSearchableItem(
            uniqueIdentifier: "gallery-\(gallery.gid)",
            domainIdentifier: spotlightDomain,
            attributeSet: attributes(for: gallery, localCoverURL: localCover)
        )
        do {
            try await CSSearchableIndex.default().indexSearchableItems([item])
        } catch {
            debugLog("[Spotlight] Failed to index gallery \(gallery.gid): \(error)")
        }
    }

    static func indexRecentHistory(limit: Int = 100) async {
        let entries: [(gallery: GalleryInfo, localCoverURL: URL?)] = await Task.detached(priority: .utility) {
            let downloads = (try? EhDatabase.shared.getAllDownloads()) ?? []
            let localFavorites = (try? EhDatabase.shared.getAllLocalFavorites()) ?? []
            let watchLater = (try? EhDatabase.shared.getAllWatchLater()) ?? []
            let history = (try? EhDatabase.shared.getAllHistory(limit: limit)) ?? []

            var seenGIDs = Set<Int64>()
            var galleries: [GalleryInfo] = []

            func appendUnique(_ gallery: GalleryInfo) {
                guard seenGIDs.insert(gallery.gid).inserted else { return }
                galleries.append(gallery)
            }

            for record in downloads { appendUnique(record.galleryInfo) }
            for record in localFavorites { appendUnique(record.galleryInfo) }
            for record in watchLater { appendUnique(record.galleryInfo) }
            for record in history { appendUnique(record.galleryInfo) }

            return galleries.map { gallery in
                (gallery: gallery, localCoverURL: localCoverURL(for: gallery))
            }
        }.value

        guard !entries.isEmpty else { return }
        let items = entries.map { entry in
            CSSearchableItem(
                uniqueIdentifier: "gallery-\(entry.gallery.gid)",
                domainIdentifier: spotlightDomain,
                attributeSet: attributes(for: entry.gallery, localCoverURL: entry.localCoverURL)
            )
        }
        do {
            try await CSSearchableIndex.default().indexSearchableItems(items)
        } catch {
            debugLog("[Spotlight] Failed to index galleries: \(error)")
        }
    }

    nonisolated private static func localCoverURL(for gallery: GalleryInfo) -> URL? {
        if let thumb = gallery.thumb,
           let thumbURL = URL(string: thumb),
           thumbURL.isFileURL,
           FileManager.default.fileExists(atPath: thumbURL.path) {
            return thumbURL
        }
        let dir = DownloadManager.shared.galleryDirectory(gid: gallery.gid, title: gallery.bestTitle)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir),
              isDir.boolValue else {
            return nil
        }
        return SpiderDen.findImageFile(in: dir, index: 0)
    }

    nonisolated private static func attributes(
        for gallery: GalleryInfo,
        localCoverURL: URL? = nil
    ) -> CSSearchableItemAttributeSet {
        let attributes = CSSearchableItemAttributeSet(contentType: .content)
        attributes.title = gallery.bestTitle
        attributes.displayName = gallery.bestTitle
        attributes.contentDescription = [gallery.uploader, gallery.simpleLanguage]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        attributes.keywords = gallery.simpleTags
        attributes.contentURL = deepLink(for: gallery)
        if let localCoverURL {
            attributes.thumbnailURL = localCoverURL
        } else if let thumb = gallery.thumb.flatMap(URL.init(string:)) {
            attributes.thumbnailURL = thumb
        }
        return attributes
    }
}
