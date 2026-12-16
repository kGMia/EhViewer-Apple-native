//
//  ehviewer_appleTests.swift
//  ehviewer appleTests
//
//  Created by 晓卡 on 2026/2/12.
//

import Testing
import SQLite3
import CryptoKit
import AppKit
import ImageIO
import EhModels
import EhAPI
import EhParser
@testable import EhDatabase
import EhDownload
@testable import EhSettings
@testable import EhSpider
@testable import EhCookie
@testable import ehviewer_apple

private actor PreviewPaginationProbe {
    private(set) var requestedPages: [Int] = []
    private let delayedPage: Int?
    private var delayedStarted = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(delayedPage: Int? = nil) { self.delayedPage = delayedPage }

    func waitForDelayedRequest() async {
        if delayedStarted { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func load(_ url: String) async throws -> (PreviewSet, Int) {
        let components = URLComponents(string: url)
        let page = Int(components?.queryItems?.first(where: { $0.name == "p" })?.value ?? "0") ?? 0
        requestedPages.append(page)
        if page == delayedPage {
            delayedStarted = true
            waiter?.resume()
            waiter = nil
            // Simulate a transport that still delivers a cancelled response.
            try? await Task.sleep(for: .milliseconds(100))
        }
        return (Self.previews(page: page), 5)
    }

    nonisolated static func previews(page: Int) -> PreviewSet {
        .large((page * 4..<page * 4 + 4).map {
            LargePreview(position: $0, imageUrl: "https://unit.invalid/\($0).jpg", pageUrl: "")
        })
    }
}

private actor GalleryUpdateResponseGate {
    private var started = false
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private var responseWaiters: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func holdResponse() async {
        started = true
        startedWaiter?.resume()
        startedWaiter = nil
        guard !released else { return }
        await withCheckedContinuation { responseWaiters.append($0) }
    }

    func waitForRequest() async {
        if started { return }
        await withCheckedContinuation { startedWaiter = $0 }
    }

    func releaseResponse() {
        released = true
        let pending = responseWaiters
        responseWaiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private final class LockedTestBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { storage = value }
    var value: T {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

@Suite(.serialized)
struct ehviewer_appleTests {
    @Test func previewThumbnailHeightCapsTallImagesAndHandlesInvalidRatios() {
        #expect(PreviewThumbnailLayout.height(width: 120, aspectRatio: 2.0 / 3.0) == 180)
        #expect(PreviewThumbnailLayout.height(width: 120, aspectRatio: 2) == 60)
        #expect(PreviewThumbnailLayout.height(width: 120, aspectRatio: 0.001) == 240)
        #expect(PreviewThumbnailLayout.height(width: 120, aspectRatio: .leastNonzeroMagnitude) == 240)
        #expect(PreviewThumbnailLayout.height(width: 120, aspectRatio: .nan) == 180)
        #expect(PreviewThumbnailLayout.height(width: 120, aspectRatio: 0) == 180)
        #expect(PreviewThumbnailLayout.height(width: 0, aspectRatio: 1) == 0)
    }

    @Test func waterfallCacheDetectsInteriorSortAndMetadataChanges() {
        let original = (0..<160).map { GalleryInfo(gid: Int64($0), thumbWidth: 100, thumbHeight: 150) }
        let key = GalleryWaterfallLayoutKey(columnCount: 3, revision: 0, galleries: original)
        var reordered = original
        reordered.swapAt(12, 13) // count, first, middle, and last are unchanged
        #expect(key != GalleryWaterfallLayoutKey(columnCount: 3, revision: 0, galleries: reordered))
        var updated = original
        updated[12].thumbHeight = 90
        #expect(key != GalleryWaterfallLayoutKey(columnCount: 3, revision: 0, galleries: updated))
        updated = original
        updated[12].title = "Updated metadata"
        #expect(key != GalleryWaterfallLayoutKey(columnCount: 3, revision: 0, galleries: updated))
    }

    @Test func waterfallAppendPreservesColumnMembershipAndOrder() {
        let original = (0..<160).map {
            GalleryInfo(gid: Int64($0), thumbWidth: 100, thumbHeight: 100 + ($0 % 5) * 30)
        }
        let nextPage = (160..<200).map { GalleryInfo(gid: Int64($0), thumbWidth: 100, thumbHeight: 120) }
        let before = GalleryWaterfallLayoutBuilder.columns(for: original, columnCount: 3)
        let after = GalleryWaterfallLayoutBuilder.columns(for: original + nextPage, columnCount: 3)
        for index in before.indices {
            #expect(Array(after[index].prefix(before[index].count)) == before[index])
        }
        #expect(Set(after.flatMap { $0.map(\.gid) }).count == 200)
        #expect(after.reduce(0) { $0 + $1.count } == 200)
        #expect(GalleryWaterfallLayoutBuilder.columns(for: original, columnCount: 0).isEmpty)
    }

    @Test @MainActor func waterfallRebuildsMeasurementsForSortButNotPagination() {
        let original = (0..<160).map { GalleryInfo(gid: Int64($0), thumbWidth: 100, thumbHeight: 150) }
        let key = GalleryWaterfallLayoutKey(columnCount: 3, revision: 1, galleries: original, columnWidth: 180)
        let first = GalleryWaterfallSnapshot(
            key: key, columns: GalleryWaterfallLayoutBuilder.columns(for: original, columnCount: 3), previous: nil
        )
        let appended = GalleryWaterfallLayoutKey(columnCount: 3, revision: 1,
                                             galleries: original + [GalleryInfo(gid: 999)], columnWidth: 180)
        let next = GalleryWaterfallSnapshot(
            key: appended, columns: GalleryWaterfallLayoutBuilder.columns(for: appended.galleries, columnCount: 3),
            previous: first
        )
        #expect(next.generation == first.generation)
        let sortedKey = GalleryWaterfallLayoutKey(columnCount: 3, revision: 2,
                                                  galleries: Array(original.reversed()), columnWidth: 180)
        let sorted = GalleryWaterfallSnapshot(
            key: sortedKey, columns: GalleryWaterfallLayoutBuilder.columns(for: sortedKey.galleries, columnCount: 3),
            previous: next
        )
        #expect(sorted.generation != next.generation)
        #expect(sorted.key == sortedKey && sorted.columns.first?.first?.gid == 159)
        // Resizing within the same column count also invalidates measured heights.
        var resizedKey = sortedKey
        resizedKey.columnWidth = 200
        #expect(!resizedKey.preservesMeasurements(from: sortedKey))
        let interiorSort = GalleryWaterfallLayoutKey(columnCount: 3, revision: 1,
                                                     galleries: Array(original.reversed()), columnWidth: 180)
        #expect(!interiorSort.preservesMeasurements(from: key))
    }

    @Test func previewMarqueePausesAndReturnsWithoutJumping() {
        #expect(GalleryMarqueeMotion.offset(elapsed: 10, distance: 0) == 0)
        #expect(GalleryMarqueeMotion.offset(elapsed: 0.5, distance: 76) == 0)
        #expect(abs(GalleryMarqueeMotion.offset(elapsed: 1.7, distance: 76) + 38) < 0.001)
        #expect(GalleryMarqueeMotion.offset(elapsed: 3, distance: 76) == -76)
        #expect(abs(GalleryMarqueeMotion.offset(elapsed: 4.4, distance: 76) + 38) < 0.001)
        #expect(abs(GalleryMarqueeMotion.offset(elapsed: 5.4, distance: 76)) < 0.001)
    }

    @Test func favoriteIndexKeepsOriginalCoverDimensionsForEverySort() throws {
        let database = try EhDatabase(inMemory: true)
        let galleries = [
            GalleryInfo(gid: 901, token: "portrait", title: "Portrait", rating: 3,
                        thumbWidth: 300, thumbHeight: 900),
            GalleryInfo(gid: 902, token: "landscape", title: "Landscape", rating: 5,
                        thumbWidth: 800, thumbHeight: 320)
        ]
        let session = try database.openFavoriteIndex(account: "test")
        try database.saveFavoriteMetadataPage(galleries.enumerated().map { index, gallery in
            gallery.favoriteMetadataRecord(site: .eHentai, serverOrder: index, syncID: "dimensions")
        }, session: session)
        for sort in FavoriteMetadataSort.allCases {
            let records = try database.fetchFavoriteMetadata(site: EhSite.eHentai.rawValue, sort: sort, session: session)
            #expect(records.count == 2)
            for record in records {
                let source = try #require(galleries.first { $0.gid == record.gid })
                #expect(record.galleryInfo.thumbWidth == source.thumbWidth)
                #expect(record.galleryInfo.thumbHeight == source.thumbHeight)
            }
        }
    }

    @Test func legacyFavoriteIndexDecodesWithoutInventingDimensions() throws {
        let original = GalleryInfo(gid: 903, token: "legacy", title: "Legacy")
            .favoriteMetadataRecord(site: .eHentai, serverOrder: 0, syncID: "legacy")
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        json.removeValue(forKey: "thumbWidth")
        json.removeValue(forKey: "thumbHeight")
        let decoded = try JSONDecoder().decode(FavoriteMetadataRecord.self,
                                               from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.thumbWidth == nil && decoded.thumbHeight == nil)
        #expect(decoded.galleryInfo.thumbWidth == 0 && decoded.galleryInfo.thumbHeight == 0)
        let database = try EhDatabase(inMemory: true)
        let session = try database.openFavoriteIndex(account: "legacy")
        try database.saveFavoriteMetadataPage([decoded], session: session)
        let restored = try #require(database.fetchFavoriteMetadata(site: EhSite.eHentai.rawValue, session: session).first)
        #expect(restored.thumbWidth == nil && restored.thumbHeight == nil)
    }

    @Test func searchRecordsMatchPartialAndLocalizedQueries() {
        #expect(SearchRecordMatching.matches("Artist:SomeName", query: " somename "))
        #expect(SearchRecordMatching.matches("收藏的中文标题", query: "中文"))
        #expect(SearchRecordMatching.matches("Café", query: "cafe"))
        #expect(!SearchRecordMatching.matches("anything", query: "  "))
        #expect(!SearchRecordMatching.matches("artist:one", query: "artist:two"))
    }

    @Test func quickSearchStoreSerializesDuplicateSaves() async throws {
        let store = QuickSearchStore(database: try EhDatabase(inMemory: true))
        let record = QuickSearchRecord(name: "Saved", keyword: "artist:example")
        async let first = store.add(record)
        async let second = store.add(record)
        _ = try await (first, second)
        let saved = try await store.load()
        #expect(saved.count == 1)
        let id = try #require(saved.first?.id)
        let remaining = try await store.delete([id])
        #expect(remaining.isEmpty)
    }

    @Test @MainActor func quickSearchModelPublishesCompletedMutations() async throws {
        let store = QuickSearchStore(database: try EhDatabase(inMemory: true))
        let model = QuickSearchViewModel(store: store)
        await model.loadSearches()
        #expect(model.searches.isEmpty)
        await model.addSearch(QuickSearchRecord(keyword: "中文"))
        #expect(model.searches.count == 1 && !model.isMutating)
        let saved = model.searches
        await model.delete(searches: saved)
        #expect(model.searches.isEmpty && !model.isMutating)
        let stored = try await store.load()
        #expect(stored.isEmpty)
    }

    @Test func imageQuotaAcceptsIPModeWithoutInventingNumericLimits() throws {
        let body = """
        <h2>Image Limits</h2><p>You are currently using IP-based limits. No restrictions are currently in effect.</p>
        <p>Alternatively, you can unlock a high-resolution quota for 24 hours by spending 20,000 GP.</p>
        """
        let result = try HomeParser.parseQuota(body)
        #expect(result.limitMode == .ipBasedUnrestricted)
        #expect(result.resetCost == nil)
        let uncertain = try HomeParser.parseQuota("<p>You are currently using IP-based limits.</p>")
        #expect(uncertain.limitMode == .ipBased)
        do {
            _ = try HomeParser.parseQuota("<p>This page requires you to log on.</p>")
            Issue.record("Expected sign-in failure")
        } catch EhParseError.parseFailure(let reason) {
            #expect(reason == "Image quota requires sign-in")
        }
    }

    @Test @MainActor func imageQuotaIPModeIsNotReportedAsFailure() async {
        let vm = ImageQuotaViewModel(loader: { HomeDetail(limitMode: .ipBasedUnrestricted) }, context: { "test" })
        await vm.refresh().value
        #expect(vm.detail?.limitMode == .ipBasedUnrestricted)
        #expect(vm.updatedAt != nil && vm.errorMessage == nil)
    }

    @Test func imageSearchRedirectStaysOnChosenSite() throws {
        let base = try #require(URL(string: "https://upld.e-hentai.org/image_lookup.php"))
        let valid = "https://e-hentai.org/?f_shash=abcdef&fs_similar=1"
        #expect(EhAPI.imageSearchResultURL(valid, relativeTo: base, site: .eHentai)?.absoluteString == valid)
        #expect(EhAPI.imageSearchResultURL(valid, relativeTo: base, site: .exHentai) == nil)
        for bad in ["https://untrusted.invalid/?f_shash=abc", "http://e-hentai.org/?f_shash=abc", "https://e-hentai.org/?f_shash=", "https://e-hentai.org/bounce_login.php"] {
            #expect(EhAPI.imageSearchResultURL(bad, relativeTo: base, site: .eHentai) == nil)
        }
    }

    @Test @MainActor func imageSearchPreparationPreservesExactBytes() throws {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2400, pixelsHigh: 100,
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let image = try SearchImage.prepare(png)
        #expect(image.original == png && image.originalType == "image/png")
        #expect(image.thumbnail.width <= 1600 && image.thumbnail.height <= 1600)
        #expect(CGImageSourceCreateWithData(image.similarityData as CFData, nil) != nil)
        #expect(image.similarityData.starts(with: [0xff, 0xd8]))
        #expect(throws: (any Error).self) { try SearchImage.prepare(Data("not an image".utf8)) }
    }

    @Test @MainActor
    func previewArrowTargetsAccumulateAndRejectOldCompletion() {
        var navigation = PreviewPageNavigation()
        navigation.observe(page: 5)
        let first = navigation.begin(page: navigation.currentPage + 1, pageCount: 30)
        let second = navigation.begin(page: navigation.currentPage + 1, pageCount: 30)
        #expect(navigation.currentPage == 7)
        navigation.observe(page: 5)
        navigation.complete(first)
        #expect(navigation.currentPage == 7 && navigation.pending == second)
        navigation.complete(second)
        // A short last page may leave previous-page thumbnails visible. Their
        // layout callbacks must not undo an explicit selection.
        navigation.observe(page: 6)
        #expect(navigation.currentPage == 7)
        navigation.cancel() // user scrolling takes over
        navigation.observe(page: 6)
        #expect(navigation.currentPage == 6)
        let last = navigation.begin(page: 300, pageCount: 30)
        #expect(last.page == 29)
        let reverse = navigation.begin(page: navigation.currentPage - 1, pageCount: 30)
        navigation.complete(last)
        #expect(navigation.currentPage == 28 && navigation.pending == reverse)
        navigation.cancel()
        #expect(navigation.currentPage == 6)
    }

    @Test @MainActor
    func previewAdjacentArrowPreservesLoadedPages() async {
        let probe = PreviewPaginationProbe()
        let vm = GalleryPreviewsViewModel(loader: { try await probe.load($0) })
        vm.initialize(gid: 1, token: "test", totalPages: 5, initialPreviewSet: PreviewPaginationProbe.previews(page: 0))
        #expect(await vm.jump(to: 1) == 4)
        #expect(vm.allPreviews.map(\.position) == Array(0..<8))
        #expect(await vm.jump(to: 2) == 8)
        #expect(await vm.jump(to: 1) == 4)
        #expect(vm.allPreviews.map(\.position) == Array(0..<12))
        #expect(await probe.requestedPages == [1, 2])
    }

    @Test func imageQuotaParserHandlesFormattingAndMissingCost() throws {
        let modern = #"""
        <p>You are currently at <strong>1,234</strong> towards your account limit of
        <strong>10,000</strong>.</p> <p>You can reset your image quota by spending <strong>250</strong> GP.</p>
        """#
        let quota = try HomeParser.parseQuota(modern)
        #expect(quota.currentUsed == 1234 && quota.totalLimit == 10000 && quota.resetCost == 250)
        let legacy = #"<p>You are currently at <strong>0</strong> towards a limit of <strong>5,000</strong>.</p><p>Reset Cost: <strong>0</strong> GP</p>"#
        #expect(try HomeParser.parseQuota(legacy).resetCost == 0)
        let noCost = #"<p>You are currently at <strong>12,000</strong> towards your account limit of <strong>10,000</strong>.</p>"#
        #expect(try HomeParser.parseQuota(noCost).resetCost == nil)
        #expect(throws: (any Error).self) { try HomeParser.parseQuota("<html>Please log in</html>") }
        #expect(throws: (any Error).self) { try HomeParser.parseQuota("You are currently at 0 towards a limit of 0.") }
    }

    @Test @MainActor
    func imageQuotaRefreshFailureKeepsDatedSnapshot() async {
        var calls = 0
        let vm = ImageQuotaViewModel(loader: {
            calls += 1
            if calls > 1 { throw URLError(.notConnectedToInternet) }
            return HomeDetail(currentUsed: 120, totalLimit: 100)
        }, context: { "account" })
        await vm.refresh().value
        let date = vm.updatedAt
        #expect(vm.remaining == 0)
        #expect(vm.detail?.currentUsed == 120 && date != nil)
        await vm.refresh().value
        #expect(vm.updatedAt == date && vm.detail?.currentUsed == 120)
        #expect(vm.errorMessage != nil && !vm.isLoading)
    }

    @Test @MainActor
    func imageQuotaRejectsLateAccountResponse() async {
        let gate = GalleryUpdateResponseGate()
        let identity = LockedTestBox("old")
        let calls = LockedTestBox(0)
        let vm = ImageQuotaViewModel(loader: {
            calls.value += 1
            if calls.value == 1 {
                await gate.holdResponse()
                return HomeDetail(currentUsed: 90, totalLimit: 100)
            }
            return HomeDetail(currentUsed: 10, totalLimit: 100)
        }, context: { identity.value })
        let old = vm.refresh()
        await gate.waitForRequest()
        identity.value = "new"
        vm.invalidateIfNeeded()
        await vm.refresh().value
        await gate.releaseResponse()
        await old.value
        #expect(vm.detail?.currentUsed == 10 && vm.remaining == 90)
        #expect(!vm.isLoading)
    }

    @Test @MainActor
    func galleryUpdateResumeSkipsCompletedBatches() async {
        let galleries = (1...51).map { GalleryInfo(gid: Int64($0), token: "test") }
        var loads = 0
        var requests: [[Int64]] = []
        var shouldFail = true
        var pauses: [Duration] = []
        let checker = GalleryUpdateChecker(dependencies: .init(
            context: { "test" },
            load: { _ in loads += 1; return .init(galleries: galleries) },
            check: { batch, _ in
                requests.append(batch.map(\.gid))
                if batch.first?.gid == 26 && shouldFail {
                    shouldFail = false
                    throw URLError(.networkConnectionLost)
                }
                return batch.map { GalleryVersionCheck(gallery: $0, latest: $0.gid == 1 ? GalleryInfo(gid: 101, token: "new") : nil) }
            },
            pause: { pauses.append($0) }
        ))
        await checker.start()?.value
        #expect(checker.phase == .failed)
        #expect(checker.checkedCount == 25)
        #expect(checker.remainingCount == 26)
        #expect(checker.updates.count == 1)
        #expect(checker.canResume)
        await checker.resume()?.value
        #expect(checker.phase == .finished)
        #expect(checker.checkedCount == 51)
        #expect(checker.remainingCount == 0)
        #expect(checker.updates.count == 1)
        #expect(loads == 1)
        #expect(requests.compactMap(\.first) == [1, 26, 26, 51])
        #expect(pauses == [.milliseconds(500), .milliseconds(500), .milliseconds(500)])
        // A new manual pass still observes the cooldown from earlier attempts.
        await checker.start()?.value
        #expect(pauses[3] == .seconds(5))
    }

    @Test @MainActor
    func galleryUpdateRetryOnlyReplacesFailedItems() async {
        let galleries = (1...3).map { GalleryInfo(gid: Int64($0), token: "test") }
        var loads = 0
        var requests: [[Int64]] = []
        let checker = GalleryUpdateChecker(dependencies: .init(
            context: { "test" },
            load: { _ in loads += 1; return .init(galleries: galleries) },
            check: { batch, _ in
                requests.append(batch.map(\.gid))
                if requests.count == 1 {
                    return [GalleryVersionCheck(gallery: batch[0], latest: GalleryInfo(gid: 101, token: "new")),
                            GalleryVersionCheck(gallery: batch[1], error: "Temporary failure")]
                }
                return batch.map { GalleryVersionCheck(gallery: $0, latest: $0.gid == 2 ? GalleryInfo(gid: 102, token: "new") : nil) }
            },
            pause: { _ in }
        ))
        await checker.start()?.value
        #expect(checker.checkedCount == 3)
        #expect(checker.unavailable.map(\.gallery.gid) == [2, 3])
        #expect(checker.canRetryUnavailable)
        await checker.retryUnavailable()?.value
        #expect(requests == [[1, 2, 3], [2, 3]])
        #expect(loads == 1)
        #expect(checker.checkedCount == 3)
        #expect(checker.updates.map(\.gallery.gid) == [1, 2])
        #expect(checker.unavailable.isEmpty)
        #expect(!checker.canRetryUnavailable)
    }

    @Test @MainActor
    func galleryUpdateCancelledResponseCanBeResumed() async {
        let gate = GalleryUpdateResponseGate()
        var requests = 0
        var loads = 0
        let checker = GalleryUpdateChecker(dependencies: .init(
            context: { "test" },
            load: { _ in loads += 1; return .init(galleries: [GalleryInfo(gid: 1, token: "test")]) },
            check: { batch, _ in
                requests += 1
                if requests == 1 { await gate.holdResponse() }
                return batch.map { GalleryVersionCheck(gallery: $0) }
            },
            pause: { _ in }
        ))
        let first = checker.start()
        await gate.waitForRequest()
        checker.cancel()
        await gate.releaseResponse()
        await first?.value
        #expect(checker.phase == .cancelled)
        #expect(checker.checkedCount == 0)
        #expect(checker.remainingCount == 1)
        await checker.resume()?.value
        #expect(checker.phase == .finished)
        #expect(checker.checkedCount == 1)
        #expect(loads == 1 && requests == 2)
    }

    @Test @MainActor
    func galleryUpdateOldAccountCannotOverwriteNewRun() async {
        let gate = GalleryUpdateResponseGate()
        let identity = LockedTestBox("first")
        let checker = GalleryUpdateChecker(dependencies: .init(
            context: { identity.value },
            load: { _ in .init(galleries: [GalleryInfo(gid: identity.value == "first" ? 1 : 2, token: "test")]) },
            check: { batch, _ in
                if batch.first?.gid == 1 { await gate.holdResponse() }
                return batch.map { GalleryVersionCheck(gallery: $0, latest: GalleryInfo(gid: $0.gid + 100, token: "new")) }
            },
            pause: { _ in }
        ))
        let first = checker.start()
        await gate.waitForRequest()
        identity.value = "second"
        checker.invalidateIfNeeded()
        #expect(checker.phase == .idle && checker.updates.isEmpty)
        await checker.start()?.value
        await gate.releaseResponse()
        await first?.value
        #expect(checker.phase == .finished)
        #expect(checker.checkedCount == 1)
        #expect(checker.updates.map(\.gallery.gid) == [2])
        identity.value = "third"
        #expect(checker.resume() == nil)
        #expect(checker.phase == .idle && checker.updates.isEmpty)
    }

    @Test func galleryVersionChecksPreservePartialResults() throws {
        let galleries = (1...7).map { GalleryInfo(gid: Int64($0), token: "old-token") }
        let data = Data(#"""
        {"gmetadata":[
          {"gid":2,"current_gid":2,"current_key":"unchanged"},
          {"gid":1,"title":"Original title","current_gid":"101","current_key":"new-token"},
          {"gid":"3","current_gid":null,"current_key":null},
          {"gid":4,"error":"Gallery unavailable"},
          {"gid":5,"current_gid":105},
          {"gid":7,"current_gid":"invalid","current_key":"key"}
        ]}
        """#.utf8)
        let results = try GalleryApiParser.parseVersionChecks(data, galleries: galleries)
        #expect(results.map(\.gallery.gid) == galleries.map(\.gid))
        #expect(results[0].gallery.title == "Original title")
        #expect(results[0].latest?.gid == 101)
        #expect(results[0].latest?.token == "new-token")
        #expect(results[1].latest == nil && results[1].error == nil)
        #expect(results[2].latest == nil && results[2].error == nil)
        #expect(results[3].error == "Gallery unavailable")
        #expect(results[4].error == "Invalid gallery version metadata")
        #expect(results[4].latest == nil)
        #expect(results[5].error == "Missing gallery metadata")
        #expect(results[6].error == "Invalid gallery version metadata")
    }

    @Test func galleryUpdateCandidatesAreUniqueAndValid() {
        let source = [
            GalleryInfo(gid: 7, token: "download"),
            GalleryInfo(gid: 7, token: "favorite"),
            GalleryInfo(gid: 0, token: "invalid"),
            GalleryInfo(gid: 8, token: ""),
            GalleryInfo(gid: 9, token: "valid")
        ]
        let result = GalleryUpdateChecker.uniqueGalleries(source)
        #expect(result.map(\.gid) == [7, 9])
        #expect(result.first?.token == "download")
    }



    @Test @MainActor
    func previewJumpLoadsTargetThenBothNeighbors() async throws {
        let probe = PreviewPaginationProbe()
        let vm = GalleryPreviewsViewModel(loader: { try await probe.load($0) })
        vm.initialize(gid: 1, token: "test", totalPages: 5, initialPreviewSet: PreviewPaginationProbe.previews(page: 0))
        #expect(await vm.jump(to: 3) == 12)
        #expect(await probe.requestedPages == [3])
        #expect(vm.previousPage == 2)
        #expect(vm.nextPage == 4)
        await vm.loadAdjacent(page: 2)
        await vm.loadAdjacent(page: 4)
        await vm.loadAdjacent(page: 1)
        #expect(vm.allPreviews.map(\.position) == Array(4..<20))
        #expect(vm.page(containing: 12) == 3)
        #expect(vm.previousPage == 0)
        #expect(vm.nextPage == nil)
        #expect(await vm.jump(to: 0) == 0)
        #expect(await probe.requestedPages == [3, 2, 4, 1])
    }

    @Test
    func previewPagerDoesNotMistakeNextForLast() throws {
        for pagerClass in ["ptt", "ptb"] {
            let html = """
            <table class="\(pagerClass)"><tr>
              <td><a href="?p=18">&lt;</a></td>
              <td><a href="?p=0">1</a></td><td>…</td><td>20</td>
              <td><a href="?p=29">30</a></td>
              <td><a href="?p=20">&gt;</a></td>
            </tr></table>
            """
            #expect(try GalleryDetailParser.parsePreviewPages(html) == 30)
        }
        let last = #"<table class="ptb"><tr><td><a href="?p=28">&lt;</a></td><td>30</td><td>&gt;</td></tr></table>"#
        #expect(try GalleryDetailParser.parsePreviewPages(last) == 30)
        #expect(try GalleryDetailParser.parsePreviewPages("<html></html>") == 0)
    }

    @Test
    func previewCombinedParserPreservesImagesAndCount() throws {
        let html = #"""
        <div class="gdtl"><a href="https://e-hentai.org/s/test/1-77"><img alt="77" src="https://unit.invalid/77.jpg"></a></div>
        <table class="ptt"><tr><td>20</td><td><a href="?p=29">30</a></td><td><a href="?p=20">&gt;</a></td></tr></table>
        """#
        let (previews, count) = try GalleryDetailParser.parsePreviewPage(html)
        #expect(count == 30)
        guard case .large(let items) = previews else {
            Issue.record("Expected large previews")
            return
        }
        #expect(items.map(\.position) == [76])
        #expect(items.first?.imageUrl == "https://unit.invalid/77.jpg")
    }

    @Test @MainActor
    func previewJumpPreservesKnownTotalAndCanReachBothEnds() async {
        let vm = GalleryPreviewsViewModel(loader: { url in
            let page = Int(URLComponents(string: url)?.queryItems?.first(where: { $0.name == "p" })?.value ?? "0") ?? 0
            // Simulate a partial pager reporting just the selected page.
            return (PreviewPaginationProbe.previews(page: page), page + 1)
        })
        vm.initialize(gid: 1, token: "test", totalPages: 30, initialPreviewSet: PreviewPaginationProbe.previews(page: 0))
        #expect(await vm.jump(to: 19) == 76)
        #expect(vm.pageCount == 30)
        #expect(vm.previousPage == 18 && vm.nextPage == 20)
        await vm.loadAdjacent(page: 18)
        await vm.loadAdjacent(page: 20)
        #expect(vm.pageCount == 30)
        #expect(vm.allPreviews.map(\.position) == Array(72..<84))
        #expect(await vm.jump(to: 29) == 116)
        #expect(vm.pageCount == 30 && vm.nextPage == nil)
        #expect(await vm.jump(to: 0) == 0)
        #expect(vm.pageCount == 30 && vm.nextPage == 1)
    }

    @Test @MainActor
    func previewPageTotalCanGrowWhenNewMetadataArrives() async {
        let vm = GalleryPreviewsViewModel(loader: { _ in (PreviewPaginationProbe.previews(page: 1), 31) })
        vm.initialize(gid: 1, token: "test", totalPages: 2, initialPreviewSet: PreviewPaginationProbe.previews(page: 0))
        #expect(await vm.jump(to: 1) == 4)
        #expect(vm.pageCount == 31 && vm.nextPage == 2)
    }

    @Test @MainActor
    func previewFailedJumpPreservesCurrentWindow() async {
        let vm = GalleryPreviewsViewModel(loader: { _ in throw URLError(.notConnectedToInternet) })
        vm.initialize(gid: 1, token: "test", totalPages: 5, initialPreviewSet: PreviewPaginationProbe.previews(page: 0))
        #expect(await vm.jump(to: 4) == nil)
        #expect(vm.allPreviews.map(\.position) == Array(0..<4))
        #expect(vm.lowerPage == 0 && vm.upperPage == 0)
        #expect(vm.errors[4] != nil)
        #expect(!vm.isJumping)
    }

    @Test @MainActor
    func previewNewJumpRejectsLateResponse() async {
        let probe = PreviewPaginationProbe(delayedPage: 3)
        let vm = GalleryPreviewsViewModel(loader: { try await probe.load($0) })
        vm.initialize(gid: 1, token: "test", totalPages: 5, initialPreviewSet: PreviewPaginationProbe.previews(page: 0))
        let oldJump = Task { await vm.jump(to: 3) }
        await probe.waitForDelayedRequest()
        #expect(await vm.jump(to: 1) == 4)
        #expect(await oldJump.value == nil)
        #expect(vm.allPreviews.map(\.position) == Array(0..<8))
        #expect(vm.lowerPage == 0 && vm.upperPage == 1)
    }

    @Test
    func cookieSnapshotAcceptsDuplicateNames() throws {
        let first = try #require(HTTPCookie(properties: [
            .name: "ipb_member_id", .value: "first", .domain: "e-hentai.org", .path: "/",
        ]))
        let duplicate = try #require(HTTPCookie(properties: [
            .name: "ipb_member_id", .value: "second", .domain: ".e-hentai.org", .path: "/",
        ]))
        let pass = try #require(HTTPCookie(properties: [
            .name: "ipb_pass_hash", .value: "test-only", .domain: ".e-hentai.org", .path: "/",
        ]))
        let values = EhCookieManager.cookieValues([first, duplicate, pass])
        #expect(values["ipb_member_id"] == "first")
        #expect(values["ipb_pass_hash"] == "test-only")
        #expect(values.count == 2)
        #expect(EhCookieManager.cookieValues([]).isEmpty)
    }

    @Test
    func readerDiskCacheAccountsForOverwriteRemovalAndLimitChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = SimpleDiskCache(directory: directory, maxSize: 100)
        #expect(cache.set(Data(repeating: 1, count: 40), forKey: "first"))
        #expect(cache.set(Data(repeating: 2, count: 20), forKey: "first"))
        #expect(cache.usage() == 20)
        #expect(cache.set(Data(repeating: 3, count: 40), forKey: "second"))
        #expect(cache.usage() == 60)
        #expect(cache.remove(key: "first"))
        #expect(cache.usage() == 40)
        cache.updateLimit(maxSize: 20)
        #expect(cache.usage() <= 20)
        #expect(cache.set(Data(repeating: 4, count: 10), forKey: "third"))
        try cache.removeAll()
        #expect(cache.usage() == 0)
    }

    @Test
    func readerDiskCacheDoesNotTruncatePageIdentity() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = SimpleDiskCache(directory: directory, maxSize: 1024)
        let first = "original_123456789012345678_100"
        let second = "original_123456789012345678_101"
        #expect(cache.set(Data([1]), forKey: first))
        #expect(cache.set(Data([2]), forKey: second))
        #expect(cache.getData(forKey: first) == Data([1]))
        #expect(cache.getData(forKey: second) == Data([2]))
    }

    @Test @MainActor
    func readerUsesLocalDownloadInsteadOfScaledDiskCache() async throws {
        let gid = -Int64.random(in: 1...Int64.max)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            SpiderDen.clearCache(forGid: gid, pages: 1)
            try? FileManager.default.removeItem(at: directory)
        }
        SpiderDen.initialize()
        let scaled = try readerTestPNG(width: 4, height: 8)
        #expect(SpiderDen.cacheImageData(scaled, gid: gid, page: 0))
        let localURL = directory.appendingPathComponent("page.png")
        try readerTestPNG(width: 12, height: 4).write(to: localURL)
        let reader = ReaderViewModel()
        reader.gid = gid
        reader.totalPages = 1
        reader.isDownloaded = true
        reader.imageURLs[0] = localURL.absoluteString
        await reader.downloadImageData(0)
        let image = try #require(reader.image(at: 0))
        #expect(image.size.width > image.size.height)
        reader.cancelBackgroundWork()
    }

    @Test @MainActor
    func loadingOriginalDoesNotReuseScaledDiskCache() async throws {
        let gid = -Int64.random(in: 1...Int64.max)
        SpiderDen.initialize()
        defer { SpiderDen.clearCache(forGid: gid, pages: 1) }
        let scaled = try readerTestPNG(width: 4, height: 8)
        let original = try readerTestPNG(width: 12, height: 4)
        #expect(SpiderDen.cacheImageData(scaled, gid: gid, page: 0))
        #expect(SpiderDen.cacheImageData(original, gid: gid, page: 0, original: true))
        let reader = ReaderViewModel()
        reader.gid = gid
        reader.totalPages = 1
        reader.imageURLs[0] = "https://unit.invalid/scaled.png"
        reader.originalImageURLs[0] = "https://unit.invalid/original.png"
        await reader.downloadImageData(0)
        let before = try #require(reader.image(at: 0))
        #expect(before.size.width < before.size.height)
        await reader.loadOriginalImage(0)
        let after = try #require(reader.image(at: 0))
        #expect(after.size.width > after.size.height)
        #expect(reader.pagesUsingOriginalImage.contains(0))
        #expect(SpiderDen.cachedImageData(gid: gid, page: 0) == scaled)
        reader.cancelBackgroundWork()
    }

    @MainActor
    private func readerTestPNG(width: Int, height: Int) throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        for x in 0..<width {
            for y in 0..<height { bitmap.setColor(.white, atX: x, y: y) }
        }
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    @Test @MainActor
    func spritePreviewPipelineCropsCachedSheet() async throws {
        let width = 8
        let height = 4
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        context.setFillColor(NSColor.systemBlue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let sheet = try #require(context.makeImage())
        let png = try #require(
            NSBitmapImageRep(cgImage: sheet).representation(using: .png, properties: [:])
        )

        let url = try #require(URL(string: "https://unit.test/\(UUID().uuidString).png"))
        let referer = "https://e-hentai.org/"
        var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy)
        request.timeoutInterval = 30
        request.setValue(EhRequestBuilder.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        let response = try #require(HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "image/png"]
        ))
        URLCache.shared.storeCachedResponse(
            CachedURLResponse(response: response, data: png),
            for: request
        )

        let preview = NormalPreview(
            position: 0,
            imageUrl: url.absoluteString,
            pageUrl: "",
            offsetX: 2,
            offsetY: 1,
            clipWidth: 3,
            clipHeight: 2
        )
        let result = await SpritePreviewPipeline.shared.croppedImage(
            for: preview,
            referer: referer
        )

        #expect(result?.image.width == 3)
        #expect(result?.image.height == 2)
        URLCache.shared.removeCachedResponse(for: request)
    }

    @Test @MainActor
    func resizingReaderPreservesSecondaryPageAndIgnoresStaleSpread() {
        let model = ReaderViewModel()
        model.totalPages = 8
        model.firstPageStandalone = true
        model.synchronizePagePosition(2)
        model.updateLayout(screenWidth: 1100, screenHeight: 750)
        #expect(model.currentPage == 2)
        #expect(model.lazyCurrentPage == 2)
        #expect(model.pageTurnTarget(forSpreadID: model.currentSpreadIndex) == nil)
        #expect(model.pageTurnTarget(forSpreadID: 2) == 3)
        #expect(model.pageTurnTarget(forSpreadID: -1) == nil)
        #expect(model.pageTurnTarget(forSpreadID: 99) == nil)
        #expect(model.pageTurnTarget(forSpreadID: nil) == nil)
        model.updateLayout(screenWidth: 500, screenHeight: 850)
        #expect(model.currentPage == 2)
        #expect(model.verticalScrollPage == 2)
    }

    @Test @MainActor
    func doublePageLayoutCanPairTheFirstPage() {
        let viewModel = ReaderViewModel()
        viewModel.totalPages = 5
        viewModel.firstPageStandalone = true
        viewModel.updateLayout(screenWidth: 1100, screenHeight: 750)
        #expect(viewModel.spreads.map(\.pages) == [[0], [1, 2], [3, 4]])

        viewModel.firstPageStandalone = false
        viewModel.computeSpreads()
        #expect(viewModel.spreads.map(\.pages) == [[0, 1], [2, 3], [4]])
    }

    @Test
    func subscriptionURLUsesWatchedFeedForSelectedSite() {
        var builder = ListUrlBuilder()
        builder.mode = .subscription
        builder.category = 0x4
        builder.pageIndex = 2

        let eURL = builder.build(site: .eHentai)
        let exURL = builder.build(site: .exHentai)

        #expect(eURL.hasPrefix("https://e-hentai.org/watched?"))
        #expect(exURL.hasPrefix("https://exhentai.org/watched?"))
        #expect(eURL.contains("f_cats=1019"))
        #expect(eURL.contains("page=2"))
    }

    @Test @MainActor
    func subscriptionCanBeSelectedAsLaunchPage() {
        #expect(MainTabView.Tab.fromLaunchPage(6) == .subscription)
    }

    @Test @MainActor
    func myTagParserAndCanonicalizerHandleCurrentMarkupVariants() throws {
        let html = """
        <div id="usertags_outer">
          <div class="header">My Tags</div>
          <div class="wrapper">
            <div id="usertag_12">
              <a id="tagpreview_12" title='f:&quot;big breasts$&quot;'>preview</a>
              <input id="tagwatch_12" checked>
              <input id="taghide_12">
              <input id="tagcolor_12" placeholder="#ff0000">
              <input id="tagweight_12" value="5">
            </div>
          </div>
        </div>
        """

        let list = try MyTagListParser.parse(html)
        let tag = try #require(list.userTags.first)
        #expect(tag.tagName == "f:\"big breasts$\"")
        #expect(tag.watched)
        #expect(GalleryDetailViewModel.canonicalTag(tag.tagName) == "female:big breasts")
        #expect(GalleryDetailViewModel.canonicalTag("female:big   breasts") == "female:big breasts")
    }

    @Test
    func tagGalleryResponsePreservesVoteAndPowerState() throws {
        let tagPane = """
        <table><tbody><tr>
          <td class="tc">female:</td>
          <td><div>
            <a class="gt"><span class="tup"></span>glasses|12</a>
            <a class="gtw"><span class="tdn"></span>low power|2</a>
            <a class="gtl">neutral tag</a>
          </div></td>
        </tr></tbody></table>
        """
        let data = try JSONSerialization.data(withJSONObject: ["tagpane": tagPane])
        let groups = try GalleryDetailParser.parseVoteTagResponse(data)
        let female = try #require(groups.first)

        #expect(female.groupName == "female")
        #expect(female.tags == ["glasses", "low power", "neutral tag"])
        #expect(female.metadata["glasses"]?.vote == .up)
        #expect(female.metadata["glasses"]?.power == .solid)
        #expect(female.metadata["low power"]?.vote == .down)
        #expect(female.metadata["low power"]?.power == .weak)
        #expect(female.metadata["neutral tag"]?.vote == GalleryTagVoteStatus.none)
        #expect(female.metadata["neutral tag"]?.power == .active)
    }

    @Test @MainActor
    func galleryPaginationPrefersOpaqueCursorAndStopsOnDuplicatePage() {
        var state = GalleryPaginationState()
        let first = state.merge([
            GalleryInfo(gid: 1), GalleryInfo(gid: 1), GalleryInfo(gid: 2)
        ], replacing: true)
        state.consume(
            nextPage: 1,
            prevHref: nil,
            nextHref: "https://e-hentai.org/?next=opaque",
            totalPages: -1,
            loadedPage: 0,
            appendedCount: first.count,
            replacing: true
        )

        #expect(first.map(\.gid) == [1, 2])
        #expect(state.nextRequest == .href("https://e-hentai.org/?next=opaque"))

        let duplicatePage = state.merge([GalleryInfo(gid: 1), GalleryInfo(gid: 2)], replacing: false)
        state.consume(
            nextPage: nil,
            prevHref: nil,
            nextHref: "https://e-hentai.org/?next=same",
            totalPages: -1,
            loadedPage: 0,
            appendedCount: duplicatePage.count,
            replacing: false
        )
        #expect(duplicatePage.isEmpty)
        #expect(state.nextRequest == nil)
    }

    @Test @MainActor
    func galleryPaginationFallsBackToServerPageNumber() {
        var state = GalleryPaginationState()
        _ = state.merge([GalleryInfo(gid: 10)], replacing: true)
        state.consume(
            nextPage: 4,
            prevHref: nil,
            nextHref: nil,
            totalPages: 8,
            loadedPage: 3,
            appendedCount: 1,
            replacing: true
        )

        #expect(state.nextRequest == .page(4))
        #expect(state.totalPages == 8)
    }

    @Test @MainActor
    func galleryPaginationSnapshotPreservesBothLoadedBoundaries() throws {
        var state = GalleryPaginationState()
        let pageTwo = [GalleryInfo(gid: 20), GalleryInfo(gid: 21)]
        _ = state.merge(pageTwo, replacing: true)
        state.consume(
            nextPage: nil,
            firstHref: "https://e-hentai.org/",
            prevHref: "https://e-hentai.org/?prev=two",
            nextHref: "https://e-hentai.org/?next=two",
            lastHref: "https://e-hentai.org/?last=one",
            totalPages: 8,
            loadedPage: 2,
            appendedCount: pageTwo.count,
            replacing: true
        )

        let pageThree = [GalleryInfo(gid: 30)]
        _ = state.merge(pageThree, replacing: false)
        state.consume(
            nextPage: nil,
            prevHref: "ignored-after-append",
            nextHref: "https://e-hentai.org/?next=three",
            totalPages: 8,
            loadedPage: 3,
            appendedCount: pageThree.count,
            replacing: false
        )

        var restored = GalleryPaginationState()
        let allGalleries = pageTwo + pageThree
        restored.restore(state.snapshot, galleries: allGalleries)
        #expect(restored.firstLoadedPage == 2)
        #expect(restored.lastLoadedPage == 3)
        #expect(restored.prevHref == "https://e-hentai.org/?prev=two")
        #expect(restored.nextRequest == .href("https://e-hentai.org/?next=three"))
        #expect(restored.merge([GalleryInfo(gid: 21)], replacing: false).isEmpty)

        restored.consumePrepending(
            prevHref: "https://e-hentai.org/?prev=one",
            totalPages: 8,
            loadedPage: 1,
            prependedCount: 1
        )
        #expect(restored.firstLoadedPage == 1)
        #expect(restored.lastLoadedPage == 3)
        #expect(restored.prevHref == "https://e-hentai.org/?prev=one")
    }

    @Test @MainActor
    func systemGalleryDeepLinkRoundTripsIdentity() throws {
        let gallery = GalleryInfo(gid: 12345, token: "abcdef1234", title: "Test")
        let url = try #require(SystemGalleryIntegration.deepLink(for: gallery))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "ehviewer")
        #expect(components.host == "gallery")
        #expect(components.queryItems?.first(where: { $0.name == "gid" })?.value == "12345")
        #expect(components.queryItems?.first(where: { $0.name == "token" })?.value == "abcdef1234")
    }

    @Test
    func galleryMetadataSurvivesEveryPersistenceBridge() {
        let gallery = GalleryInfo(
            gid: 42,
            token: "token",
            title: "English title",
            titleJpn: "中文标题",
            thumb: "https://unit.test/cover.jpg",
            category: .manga,
            posted: "2026-08-21 10:00",
            uploader: "uploader",
            rating: 4.75,
            pages: 128,
            simpleLanguage: "ZH"
        )

        let restored = [
            gallery.historyRecord().galleryInfo,
            gallery.downloadRecord(state: 0).galleryInfo,
            gallery.localFavoriteRecord().galleryInfo,
        ]
        for value in restored {
            #expect(value.gid == gallery.gid)
            #expect(value.token == gallery.token)
            #expect(value.title == gallery.title)
            #expect(value.titleJpn == gallery.titleJpn)
            #expect(value.thumb == gallery.thumb)
            #expect(value.category == gallery.category)
            #expect(value.posted == gallery.posted)
            #expect(value.uploader == gallery.uploader)
            #expect(value.rating == gallery.rating)
            #expect(value.pages == gallery.pages)
            #expect(value.simpleLanguage == gallery.simpleLanguage)
        }
    }

    @Test
    func galleryTimestampParsesServerUTCAndGalleryAuthors() throws {
        let date = try #require(GalleryTimestamp.serverDate(from: "2026-08-21 12:34"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        #expect(components.year == 2026)
        #expect(components.month == 8)
        #expect(components.day == 21)
        #expect(components.hour == 12)
        #expect(components.minute == 34)

        let gallery = GalleryInfo(simpleTags: [
            "artist:Alice", "female:glasses", "artist:alice", "artist:Bob",
        ])
        #expect(gallery.authorNames == ["Alice", "Bob"])
    }

    @Test
    func downloadLifecycleRecoversAndCompletesDeterministically() {
        #expect(
            DownloadTaskLifecycle.recoveredState(from: DownloadManager.stateDownload)
                == DownloadManager.stateWait
        )
        #expect(
            DownloadTaskLifecycle.recoveredState(from: DownloadManager.stateFinish)
                == DownloadManager.stateFinish
        )
        #expect(DownloadTaskLifecycle.canResume(from: DownloadManager.stateNone))
        #expect(DownloadTaskLifecycle.canResume(from: DownloadManager.stateFailed))
        #expect(!DownloadTaskLifecycle.canResume(from: DownloadManager.stateWait))
        #expect(!DownloadTaskLifecycle.canResume(from: DownloadManager.stateDownload))
        #expect(!DownloadTaskLifecycle.canResume(from: DownloadManager.stateFinish))
        #expect(
            DownloadTaskLifecycle.completionState(finishedPages: 12, totalPages: 12)
                == DownloadManager.stateFinish
        )
        #expect(
            DownloadTaskLifecycle.completionState(finishedPages: 11, totalPages: 12)
                == DownloadManager.stateFailed
        )
        #expect(
            DownloadTaskLifecycle.completionState(finishedPages: 0, totalPages: 0)
                == DownloadManager.stateFailed
        )
    }

    @Test @MainActor
    func appSettingsClampValuesAndPersistVisibleToggles() {
        let settings = AppSettings.shared
        let originalPreload = settings.preloadImage
        let originalTimeout = settings.downloadTimeout
        let originalInterval = settings.autoPageInterval
        let originalPages = settings.showGalleryPages
        let originalRating = settings.showGalleryRating
        let originalFixThumb = settings.fixThumbUrl
        defer {
            settings.preloadImage = originalPreload
            settings.downloadTimeout = originalTimeout
            settings.autoPageInterval = originalInterval
            settings.showGalleryPages = originalPages
            settings.showGalleryRating = originalRating
            settings.fixThumbUrl = originalFixThumb
        }

        settings.preloadImage = -10
        #expect(settings.preloadImage == 1)
        settings.preloadImage = 99
        #expect(settings.preloadImage == 10)

        settings.downloadTimeout = 1
        #expect(settings.downloadTimeout == 10)
        settings.downloadTimeout = 999
        #expect(settings.downloadTimeout == 120)

        settings.autoPageInterval = 0
        #expect(settings.autoPageInterval == 1)
        settings.autoPageInterval = 99
        #expect(settings.autoPageInterval == 60)

        settings.showGalleryPages = !originalPages
        settings.showGalleryRating = !originalRating
        settings.fixThumbUrl = !originalFixThumb
        #expect(settings.showGalleryPages == !originalPages)
        #expect(settings.showGalleryRating == !originalRating)
        #expect(settings.fixThumbUrl == !originalFixThumb)
    }

    @Test @MainActor
    func readerPrefetchPlanIsBoundedOrderedAndClamped() {
        #expect(
            ReaderPrefetchPlanner.pages(
                around: 5,
                totalPages: 20,
                ahead: 3,
                behind: 1
            ) == [6, 4, 7, 8]
        )
        #expect(
            ReaderPrefetchPlanner.pages(
                around: 0,
                totalPages: 3,
                ahead: 10,
                behind: 2
            ) == [1, 2]
        )
        #expect(
            ReaderPrefetchPlanner.retainedPages(
                around: 9,
                totalPages: 10,
                radius: 2
            ) == Set([7, 8, 9])
        )
    }

    @Test @MainActor
    func continueReadingRouteRoundTripsWithoutPreviewPayload() throws {
        let route = ReaderWindowRoute(
            gid: 123,
            token: "token",
            pages: 40,
            previewSet: nil,
            initialPage: 17
        )
        let data = try #require(AppNavigationRequest.encodedReaderRoute(route))
        let decoded = try #require(AppNavigationRequest.readerRoute(from: data))

        #expect(decoded.gid == route.gid)
        #expect(decoded.token == route.token)
        #expect(decoded.pages == route.pages)
        #expect(decoded.initialPage == route.initialPage)
        #expect(decoded.previewSet == nil)
    }

    @Test @MainActor
    func prependingRetainsPartiallyVisibleGalleryPosition() throws {
        let retention = GalleryScrollRetention()
        retention.viewportHeight = 800
        retention.frames = [
            1: CGRect(x: 0, y: -200, width: 300, height: 100),
            2: CGRect(x: 0, y: -35, width: 300, height: 150),
            3: CGRect(x: 0, y: 130, width: 300, height: 200),
            4: CGRect(x: 0, y: 900, width: 300, height: 100)
        ]
        let anchor = try #require(retention.capture())
        #expect(anchor.id == 2)
        #expect(abs(anchor.alignment * (800 - 150) - (-35)) < 0.001)
        let oldOwner = UUID()
        let newOwner = UUID()
        let frame = try #require(retention.frames[2])
        retention.update(frame, id: 2, owner: oldOwner)
        retention.update(frame, id: 2, owner: newOwner)
        retention.remove(id: 2, owner: oldOwner)
        #expect(retention.capture()?.id == 2)
        retention.remove(id: 2, owner: newOwner)
        #expect(retention.capture()?.id == 3)
    }

    @Test @MainActor
    func prependAnchorHandlesEmptyAndViewportSizedItems() throws {
        let retention = GalleryScrollRetention()
        retention.viewportHeight = 600
        #expect(retention.capture() == nil)
        retention.frames[1] = CGRect(x: 0, y: 0, width: 300, height: 600)
        let anchor = try #require(retention.capture())
        #expect(anchor.alignment.isFinite)
        #expect(anchor.alignment == 0)
    }

    @Test @MainActor
    func waterfallAnchorSelectsLeadingCardDeterministically() throws {
        let retention = GalleryScrollRetention()
        retention.viewportHeight = 800
        retention.frames = [
            9: CGRect(x: 180, y: -20, width: 160, height: 240),
            4: CGRect(x: 0, y: -20, width: 160, height: 200)
        ]
        #expect(try #require(retention.capture()).id == 4)
    }

    @Test func savedSearchManualOrderPreservesDatesAndRejectsStaleDrop() throws {
        let database = try EhDatabase(inMemory: true)
        for index in 1...3 {
            try database.insertQuickSearch(QuickSearchRecord(
                keyword: "order-\(index)", date: Date(timeIntervalSince1970: Double(index))
            ))
        }
        let initial = try database.getAllQuickSearches()
        let ids = initial.compactMap(\.id)
        let dates = Dictionary(uniqueKeysWithValues: initial.map { ($0.id, $0.date) })
        try database.reorderQuickSearches(moving: [ids[2], ids[0]], before: ids[1])
        let moved = try database.getAllQuickSearches()
        #expect(moved.compactMap(\.id) == [ids[0], ids[2], ids[1]])
        #expect(moved.allSatisfy { dates[$0.id] == $0.date })
        try database.reorderQuickSearches(moving: [ids[0]], before: -999)
        #expect(try database.getAllQuickSearches() == moved)
        try database.reorderQuickSearches(moving: [-999], before: nil)
        #expect(try database.getAllQuickSearches() == moved)
    }

    @Test func downloadManualOrderSurvivesStateUpdates() throws {
        let database = try EhDatabase(inMemory: true)
        for id: Int64 in [1, 2, 3] {
            try database.insertDownload(DownloadRecord(
                gid: id, token: "token", title: "Order",
                state: id == 1 ? DownloadManager.stateDownload : DownloadManager.stateWait,
                date: Date(timeIntervalSince1970: Double(id))
            ))
        }
        try database.reorderDownloads(moving: [2], before: 3)
        #expect(try database.getAllDownloads().map(\.gid) == [2, 3, 1])
        #expect(try database.getDownload(gid: 1)?.state == DownloadManager.stateDownload)
        try database.updateDownloadState(gid: 2, state: DownloadManager.stateFailed)
        #expect(try database.getAllDownloads().map(\.gid) == [2, 3, 1])
        #expect(try database.getDownload(gid: 2)?.date == Date(timeIntervalSince1970: 2))
    }

    @Test func legacyQuickSearchDecodesWithoutManualOrder() throws {
        let record = QuickSearchRecord(keyword: "legacy")
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        json.removeValue(forKey: "sortIndex")
        let decoded = try JSONDecoder().decode(QuickSearchRecord.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.sortIndex == nil)
    }

    @Test func sqliteTagDatabaseSupportsExactPrefixAndChineseSubstringSearch() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EhTagDatabaseTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payload: [String: Any] = [
            "head": ["committer": ["when": "2026-12-04T00:00:00Z"]],
            "data": [
                [
                    "namespace": "female",
                    "data": [
                        "glasses": ["name": "眼镜娘"],
                        "pure love": ["name": "纯爱"],
                        "kimono": ["name": "和服少女"]
                    ]
                ],
                [
                    "namespace": "artist",
                    "data": [
                        "example author": ["name": "示例画师"]
                    ]
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let tagDB = try EhTagDatabase(directory: tempDir, jsonData: data)

        #expect(tagDB.isLoaded)
        #expect(tagDB.version == "2026-12-04T00:00:00Z")
        #expect(tagDB.getTranslation("female:glasses") == "眼镜娘")
        #expect(tagDB.getTranslation("f:pure love") == "纯爱")
        #expect(tagDB.getTranslation("nonexistent:tag") == nil)
        #expect(tagDB.translateTags(["female:kimono", "unknown"]) == ["和服少女", "unknown"])

        let prefixMatches = tagDB.suggest("a:ex")
        #expect(prefixMatches.contains { $0.english == "a:example author" && $0.chinese == "示例画师" })

        let shortChineseMatches = tagDB.suggest("纯爱")
        #expect(shortChineseMatches.contains { $0.chinese == "纯爱" })

        let trigramMatches = tagDB.suggest("眼镜娘")
        #expect(trigramMatches.contains { $0.chinese == "眼镜娘" })
    }

    @Test func syncTombstonesPreventDeletedRecordsFromResurrectingAndEmitObservations() async throws {
        let database = try EhDatabase(inMemory: true)
        var iterator = database.observeWatchLater().makeAsyncIterator()
        let initial = try await iterator.next()
        #expect(initial?.isEmpty == true)

        let item = WatchLaterRecord(
            gid: 4242,
            token: "abcdef1234",
            title: "Watch Later Native",
            date: Date(timeIntervalSince1970: 1_000)
        )
        try database.saveToWatchLater(item)
        let afterInsert = try await iterator.next()
        #expect(afterInsert?.map(\.gid) == [4242])
        #expect(try database.getAllSyncTombstones()["wl:4242"] == nil)

        try database.deleteWatchLater(gid: 4242)
        let afterDelete = try await iterator.next()
        #expect(afterDelete?.isEmpty == true)
        let tombstoneTime = try #require(try database.getAllSyncTombstones()["wl:4242"])
        #expect(tombstoneTime > 1_000)

        // Re-inserting clears the deletion tombstone cleanly
        try database.saveToWatchLater(item)
        #expect(try database.getAllSyncTombstones()["wl:4242"] == nil)
    }

    @Test @MainActor func errorHandlerSingleClaimPreventsDuplicateMultiWindowAlerts() {
        let handler = ErrorHandler(notificationCenter: NotificationCenter())
        let error = URLError(.timedOut)
        handler.handle(error, context: "UnitTest")
        let id = handler.currentError?.id
        #expect(id != nil)
        if let id {
            #expect(handler.consumeErrorIfAvailable(id) == true)
            #expect(handler.consumeErrorIfAvailable(id) == false)
        }
        handler.currentError = nil
    }

    @Test func databasePoolMixedQoSAccessesStayAtUserInitiatedFloor() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EhDatabasePoolQoSTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("pool.sqlite").path
        let database = try EhDatabase(customPath: dbPath)

        for idx in 1...12 {
            try database.insertHistory(HistoryRecord(
                gid: Int64(idx),
                token: "tok\(idx)",
                title: "Gallery \(idx)"
            ))
        }

        await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<12 {
                let priority: TaskPriority = (i % 2 == 0) ? .utility : .userInitiated
                group.addTask(priority: priority) {
                    try database.getAllHistory(limit: 20).count
                }
            }
            group.addTask(priority: .utility) {
                var iter = database.observeHistory(limit: 10).makeAsyncIterator()
                return (try await iter.next())?.count ?? 0
            }
            while let count = try? await group.next() {
                #expect(count >= 10)
            }
        }
    }

    // MARK: - Stability & Data Safety Regression Tests

    @Test func databaseQuarantinePreservesFilesWhenBackupFailsAndMovesOnSuccess() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EhDatabaseQuarantine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("eh.sqlite")
        let walURL = tempDir.appendingPathComponent("eh.sqlite-wal")
        let shmURL = tempDir.appendingPathComponent("eh.sqlite-shm")
        let payload = Data("important-user-data".utf8)
        try payload.write(to: dbURL)
        try Data("wal".utf8).write(to: walURL)
        try Data("shm".utf8).write(to: shmURL)

        // 使用普通文件路径作为备份父目录，模拟备份目录创建失败：原文件必须完整保留
        let blockingFile = tempDir.appendingPathComponent("not_a_directory")
        try Data("block".utf8).write(to: blockingFile)
        let failedBackup = EhDatabase.safelyQuarantineDatabaseFiles(
            at: dbURL.path,
            backupParentDirectory: blockingFile
        )
        #expect(failedBackup == nil)
        #expect(FileManager.default.fileExists(atPath: dbURL.path))
        #expect(FileManager.default.fileExists(atPath: walURL.path))
        #expect(FileManager.default.fileExists(atPath: shmURL.path))
        #expect(try Data(contentsOf: dbURL) == payload)

        // 备份父目录可用时：原子移动三件套至隔离备份目录
        let backupDir = try #require(EhDatabase.safelyQuarantineDatabaseFiles(at: dbURL.path))
        #expect(!FileManager.default.fileExists(atPath: dbURL.path))
        #expect(!FileManager.default.fileExists(atPath: walURL.path))
        #expect(!FileManager.default.fileExists(atPath: shmURL.path))
        #expect(try Data(contentsOf: backupDir.appendingPathComponent("eh.sqlite")) == payload)
        #expect(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("eh.sqlite-wal").path))
        #expect(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("eh.sqlite-shm").path))
    }

    @Test func downloadRedundancyVerificationIgnoresNonEhViewerDirectories() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EhRedundancyVerify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. 普通用户文件夹（即使形如 2025-vacation）无 .ehviewer 元数据，绝不能被识别为冗余下载
        let userFolder = tempDir.appendingPathComponent("2025-vacation", isDirectory: true)
        try FileManager.default.createDirectory(at: userFolder, withIntermediateDirectories: true)
        #expect(DownloadManager.verifiedDownloadGalleryGID(in: userFolder) == nil)

        // 2. 元数据 gid 与目录名前缀不匹配，拒绝清理
        let mismatchedFolder = tempDir.appendingPathComponent("12345-mismatched", isDirectory: true)
        try FileManager.default.createDirectory(at: mismatchedFolder, withIntermediateDirectories: true)
        try SpiderInfoFile.write(SpiderInfo(gid: 99999, token: "abcdef1234", pages: 5), to: mismatchedFolder)
        #expect(DownloadManager.verifiedDownloadGalleryGID(in: mismatchedFolder) == nil)

        // 3. 合法 .ehviewer 且 gid 与目录前缀一致，返回对应 gid
        let validFolder = tempDir.appendingPathComponent("12345-valid-gallery", isDirectory: true)
        try FileManager.default.createDirectory(at: validFolder, withIntermediateDirectories: true)
        try SpiderInfoFile.write(SpiderInfo(gid: 12345, token: "abcdef1234", pages: 10), to: validFolder)
        #expect(DownloadManager.verifiedDownloadGalleryGID(in: validFolder) == 12345)
    }

    @Test func iCloudSyncAbortsWithoutOverwritingCorruptedOrEmptyRemoteSnapshot() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EhICloudCorrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let snapshotURL = tempDir.appendingPathComponent("ehviewer_sync_snapshot_v1.json")
        let corruptedBytes = Data("{{{corrupted-cloud-snapshot".utf8)
        try corruptedBytes.write(to: snapshotURL)

        let db = try EhDatabase(inMemory: true)
        let input = ICloudSyncMergeInput(
            includeSettings: true,
            includeHistory: true,
            includeFavorites: true,
            includeQuickSearches: true,
            historyLimit: 100,
            localSettingsUpdatedAt: 0,
            localSettingsJSONData: nil,
            localBlockedTags: [],
            localTagTombstones: [:],
            localTagAddedAt: [:],
            localReadingProgress: [:]
        )

        // 0. 降级模式数据库默认必须拒绝同步写回，保护云端数据
        do {
            _ = try await ICloudSyncManager.syncSnapshotAtDirectory(tempDir, database: db, input: input)
            Issue.record("Expected degradedDatabase error")
        } catch is ICloudSyncError {
            // 预期拦截
        }
        #expect(try Data(contentsOf: snapshotURL) == corruptedBytes)

        // 1. 损坏 JSON 必须中止写入，云端原文件毫发无损
        do {
            _ = try await ICloudSyncManager.syncSnapshotAtDirectory(
                tempDir, database: db, input: input, allowDegradedDatabase: true
            )
            Issue.record("Expected corruptedRemoteSnapshot error")
        } catch is ICloudSyncError {
            // 预期中止写入
        }
        #expect(try Data(contentsOf: snapshotURL) == corruptedBytes)

        // 2. 0 字节空文件也必须视为异常中止写入，绝不能按空快照覆盖云端
        try Data().write(to: snapshotURL)
        do {
            _ = try await ICloudSyncManager.syncSnapshotAtDirectory(
                tempDir, database: db, input: input, allowDegradedDatabase: true
            )
            Issue.record("Expected corruptedRemoteSnapshot error for zero-byte file")
        } catch is ICloudSyncError {
            // 预期拒绝覆盖
        }
        #expect(try Data(contentsOf: snapshotURL).isEmpty)

        // 3. 未来更高版本快照也应拒绝降级覆盖
        let futureSnapshot = ICloudSyncSnapshot(schemaVersion: ICloudSyncSnapshot.currentSchemaVersion + 10)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let futureBytes = try encoder.encode(futureSnapshot)
        try futureBytes.write(to: snapshotURL)
        do {
            _ = try await ICloudSyncManager.syncSnapshotAtDirectory(
                tempDir, database: db, input: input, allowDegradedDatabase: true
            )
            Issue.record("Expected unsupportedSchemaVersion error")
        } catch is ICloudSyncError {
            // 预期拒绝覆盖
        }
        #expect(try Data(contentsOf: snapshotURL) == futureBytes)
    }

    @Test @MainActor func favoriteMetadataIndexClearsOnAccountSwitch() throws {
        let db = try EhDatabase(inMemory: true)
        let suiteName = "EhFavScopeTest-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = FavoriteMetadataIndexService()
        _ = service.ensureAccountScope(accountKey: "uid:1001", database: db, defaults: defaults)
        let rec = GalleryInfo(gid: 777, token: "tok", title: "Account A Fav")
            .favoriteMetadataRecord(site: .eHentai, serverOrder: 0, syncID: "s1")
        let first = try #require(service.session)
        try db.saveFavoriteMetadataPage([rec], session: first)
        #expect(try db.favoriteMetadataCount(site: EhSite.eHentai.rawValue, session: first) == 1)

        // 同一账号不应清空索引
        #expect(!service.ensureAccountScope(accountKey: "uid:1001", database: db, defaults: defaults))
        #expect(try db.favoriteMetadataCount(site: EhSite.eHentai.rawValue, session: first) == 1)

        // 切换到另一个账号后，旧账号云收藏索引必须被清空
        #expect(service.ensureAccountScope(accountKey: "uid:2002", database: db, defaults: defaults))
        let second = try #require(service.session)
        #expect(throws: CancellationError.self) { try db.saveFavoriteMetadataPage([rec], session: first) }
        #expect(throws: CancellationError.self) {
            _ = try db.fetchFavoriteMetadata(site: EhSite.eHentai.rawValue, session: first)
        }
        #expect(try db.favoriteMetadataCount(site: EhSite.eHentai.rawValue, session: second) == 0)
    }

    @Test func spiderQueenCancelAllStopsRemainingBatchPages() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EhSpiderCancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let gallery = GalleryInfo(gid: 88801, token: "tok", title: "Cancel Test", pages: 10)
        let info = SpiderInfo(gid: 88801, token: "tok", pages: 10)
        let completed = LockedTestBox<[Int]>([])
        let gate = GalleryUpdateResponseGate()

        let queen = SpiderQueen(
            galleryInfo: gallery,
            spiderInfo: info,
            mode: .download,
            downloadDir: tempDir,
            customPageLoader: { index in
                if index == 0 {
                    completed.value.append(index)
                    Task { await gate.holdResponse() }
                    return "file:///page0.jpg"
                }
                try await Task.sleep(for: .milliseconds(250))
                try Task.checkCancellation()
                completed.value.append(index)
                return "file:///page\(index).jpg"
            }
        )

        let downloadTask = Task { await queen.startDownload() }
        await gate.waitForRequest()
        await queen.cancelAll()
        await gate.releaseResponse()
        await downloadTask.value

        #expect(completed.value.contains(0))
        #expect(completed.value.count < 10)
    }

    @Test func downloadAndSpiderDenShareUnifiedLongTitleDirectoryName() {
        let longTitle = String(repeating: "A", count: 125)
        let dmName = DownloadManager.galleryDirectoryName(gid: 123456, title: longTitle)
        let denName = SpiderDen.galleryDirectoryName(gid: 123456, title: longTitle)
        #expect(dmName == denName)
        let baseDir = FileManager.default.temporaryDirectory
        let denURL = SpiderDen.getGalleryDownloadDir(gid: 123456, title: longTitle, baseDirectory: baseDir)
        #expect(denURL.lastPathComponent == dmName)
    }

    @Test func ehAPIDirectFallbackRejectsNonIdempotentPostRequests() throws {
        let url = try #require(URL(string: "https://e-hentai.org/api.php"))
        var getRequest = URLRequest(url: url)
        getRequest.httpMethod = "GET"
        var postRequest = URLRequest(url: url)
        postRequest.httpMethod = "POST"

        let timeout = URLError(.timedOut)
        let connLost = URLError(.cannotConnectToHost)
        #expect(EhAPI.shouldTryDirectFallback(for: getRequest, error: timeout))
        #expect(!EhAPI.shouldTryDirectFallback(for: postRequest, error: timeout))
        #expect(!EhAPI.shouldTryDirectFallback(for: postRequest, error: connLost))
    }

    @Test func spiderDenOriginalDownloadDoesNotCopyScaledCache() async throws {
        let gid = -Int64.random(in: 1000...Int64.max)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EhOriginalCache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        SpiderDen.initialize()
        defer {
            SpiderDen.clearCache(forGid: gid, pages: 2)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let scaledData = Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02])
        let originalData = Data([0x89, 0x50, 0x4E, 0x47, 0x09, 0x09, 0x09, 0x09])
        #expect(SpiderDen.cacheImageData(scaledData, gid: gid, page: 0, original: false))
        #expect(SpiderDen.cacheImageData(scaledData, gid: gid, page: 1, original: false))
        #expect(SpiderDen.cacheImageData(originalData, gid: gid, page: 1, original: true))

        let den = SpiderDen(galleryInfo: GalleryInfo(gid: gid, token: "tok", title: "Orig"), downloadDir: tempDir)
        await den.setMode(.download)

        // 第 0 页仅有缩放缓存时，开启原图下载绝不能误复用缩放缓存
        #expect(await den.contain(index: 0, preferOriginal: true) == false)
        // 第 1 页同时存在缩放与原图缓存时，开启原图下载必须保存原图字节
        #expect(await den.contain(index: 1, preferOriginal: true) == true)
        #expect(await den.read(index: 1) == originalData)
        try #require(await den.contain(index: 0, preferOriginal: false))
        SpiderDen.clearCache(forGid: gid, pages: 2)
        #expect(await den.contain(index: 0, preferOriginal: true) == false)
        #expect(await den.read(index: 0) == scaledData)
        #expect(await den.contain(index: 1, preferOriginal: true))
        #expect(await den.write(data: originalData, index: 0, extension: ".jpg", original: true))
        #expect(await den.contain(index: 0, preferOriginal: true))
        #expect(!FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("00000001.png").path))
    }

    @Test func iCloudSyncDisabledQuickSearchDoesNotWriteTombstones() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EhICloudCategory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let db = try EhDatabase(inMemory: true)
        try db.insertQuickSearch(QuickSearchRecord(name: "LocalOnly", keyword: "artist:secret"))
        let saved = try db.getAllQuickSearches()
        let id = try #require(saved.first?.id)
        try db.deleteQuickSearch(id: id)
        #expect(try db.getAllSyncTombstones().keys.contains { $0.hasPrefix("qs:") })

        let input = ICloudSyncMergeInput(
            includeSettings: false,
            includeHistory: true,
            includeFavorites: true,
            includeQuickSearches: false,
            historyLimit: 100,
            localSettingsUpdatedAt: 0,
            localSettingsJSONData: nil,
            localBlockedTags: [],
            localTagTombstones: [:],
            localTagAddedAt: [:],
            localReadingProgress: [:]
        )
        _ = try await ICloudSyncManager.syncSnapshotAtDirectory(
            tempDir, database: db, input: input, allowDegradedDatabase: true
        )

        let snapshotURL = tempDir.appendingPathComponent("ehviewer_sync_snapshot_v1.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(ICloudSyncSnapshot.self, from: try Data(contentsOf: snapshotURL))
        #expect(snapshot.tombstones.keys.filter { $0.hasPrefix("qs:") }.isEmpty)
    }

    @Test func iCloudSyncDeleteReaddKeepsRecordLocallyAndInCloud() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EhICloudReadd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshotURL = tempDir.appendingPathComponent("ehviewer_sync_snapshot_v1.json")

        // 使用近端相对时间戳（处于 90 天墓碑保留窗口内），避免被过期淘汰逻辑掩盖
        let now = Date().timeIntervalSince1970
        let oldTime = now - 300
        let deleteTime = now - 200
        let readdTime = now - 100

        let readded = LocalFavoriteRecord(gid: 555, token: "tok", title: "Readded", date: Date(timeIntervalSince1970: readdTime))
        let remoteSnapshot = ICloudSyncSnapshot(
            localFavorites: [readded],
            tombstones: [EhDatabase.localFavoriteTombstoneKey(gid: 555): deleteTime]
        )
        try encoder.encode(remoteSnapshot).write(to: snapshotURL)

        let db = try EhDatabase(inMemory: true)
        try db.insertLocalFavorite(LocalFavoriteRecord(gid: 555, token: "tok", title: "Old", date: Date(timeIntervalSince1970: oldTime)))

        let input = ICloudSyncMergeInput(
            includeSettings: false,
            includeHistory: false,
            includeFavorites: true,
            includeQuickSearches: false,
            historyLimit: 100,
            localSettingsUpdatedAt: 0,
            localSettingsJSONData: nil,
            localBlockedTags: [],
            localTagTombstones: [:],
            localTagAddedAt: [:],
            localReadingProgress: [:]
        )
        _ = try await ICloudSyncManager.syncSnapshotAtDirectory(
            tempDir, database: db, input: input, allowDegradedDatabase: true
        )

        // 本地与云端均必须保留该条重新添加的记录，且过期墓碑被清理
        let localAfter = try db.getAllLocalFavorites()
        #expect(localAfter.map(\.gid) == [555])
        #expect(localAfter.first?.title == "Readded")
        #expect(try db.getAllSyncTombstones()[EhDatabase.localFavoriteTombstoneKey(gid: 555)] == nil)

        let cloudAfter = try decoder.decode(ICloudSyncSnapshot.self, from: try Data(contentsOf: snapshotURL))
        #expect(cloudAfter.localFavorites.map(\.gid) == [555])
        #expect(cloudAfter.tombstones[EhDatabase.localFavoriteTombstoneKey(gid: 555)] == nil)
    }

    @Test func databaseQuarantineRollbackFailureKeepsBackupIntact() throws {
        final class FailingRollbackFM: FileManager, @unchecked Sendable {
            private var movedMainDB = false
            override func moveItem(at srcURL: URL, to dstURL: URL) throws {
                if srcURL.lastPathComponent.hasSuffix("-wal") {
                    throw NSError(domain: "RollbackTest", code: 1)
                }
                if movedMainDB {
                    throw NSError(domain: "RollbackTest", code: 2)
                }
                try super.moveItem(at: srcURL, to: dstURL)
                movedMainDB = true
            }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EhRollbackKeep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("eh.sqlite")
        let walURL = tempDir.appendingPathComponent("eh.sqlite-wal")
        let payload = Data("critical-sqlite-bytes".utf8)
        try payload.write(to: dbURL)
        try Data("wal".utf8).write(to: walURL)

        let result = EhDatabase.safelyQuarantineDatabaseFiles(
            at: dbURL.path,
            fileManager: FailingRollbackFM()
        )
        #expect(result == nil)

        // 回滚失败时，备份目录绝不能被删除，主库字节必须仍可在备份目录中找回
        let backups = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("eh.sqlite.corrupted_backup_") }
        #expect(backups.count == 1)
        let preservedDB = try #require(backups.first).appendingPathComponent("eh.sqlite")
        #expect(try Data(contentsOf: preservedDB) == payload)
    }

    @Test func spiderDenResolvesLegacySplitDirectoryContainingImages() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EhSplitDir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let gid: Int64 = 123456
        let longTitle = String(repeating: "B", count: 125)
        let canonical = tempDir.appendingPathComponent(SpiderDen.galleryDirectoryName(gid: gid, title: longTitle), isDirectory: true)
        let legacy = tempDir.appendingPathComponent(SpiderDen.sanitizeFilename("\(gid)-\(longTitle)"), isDirectory: true)
        #expect(canonical.lastPathComponent != legacy.lastPathComponent)

        // 旧版场景：canonical 仅有 .ehviewer 元数据，真实图片在 legacy 目录中
        try FileManager.default.createDirectory(at: canonical, withIntermediateDirectories: true)
        try SpiderInfoFile.write(SpiderInfo(gid: gid, token: "abcdef1234", pages: 1), to: canonical)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data([0xFF, 0xD8, 0xFF]).write(to: legacy.appendingPathComponent("00000001.jpg"))

        let resolved = SpiderDen.getGalleryDownloadDir(gid: gid, title: longTitle, baseDirectory: tempDir)
        #expect(resolved.lastPathComponent == legacy.lastPathComponent)
    }

    @Test func downloadManagerLifecycleGuardsDeleteResumeAndBackgroundExpiration() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EhDMLifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 场景 1：下载中途删除任务并删文件，退出中的任务绝不能重建目录或 .ehviewer
        do {
            let db = try EhDatabase(inMemory: true)
            let gate = GalleryUpdateResponseGate()
            let manager = DownloadManager(database: db, downloadDirectory: tempDir) { gallery, info, dir in
                SpiderQueen(galleryInfo: gallery, spiderInfo: info, mode: .download, downloadDir: dir) { _ in
                    await gate.holdResponse()
                    throw CancellationError()
                }
            }
            let gallery = GalleryInfo(gid: 9001, token: "tok", title: "DeleteRace", pages: 3)
            await manager.startDownload(gallery: gallery)
            await gate.waitForRequest()
            await manager.deleteDownload(gid: 9001, deleteFiles: true)
            await gate.releaseResponse()
            try? await Task.sleep(for: .milliseconds(80))

            let dir = manager.galleryDirectory(gid: 9001, title: "DeleteRace")
            #expect(!FileManager.default.fileExists(atPath: dir.path))
            #expect(await manager.getTaskState(gid: 9001) == DownloadManager.stateInvalid)
        }

        // 场景 2：暂停后立刻恢复，旧运行的退出绝不能把新运行改写为 stateFailed
        do {
            let db = try EhDatabase(inMemory: true)
            let runCount = LockedTestBox(0)
            let run1Gate = GalleryUpdateResponseGate()
            let run2Gate = GalleryUpdateResponseGate()
            let manager = DownloadManager(database: db, downloadDirectory: tempDir) { gallery, info, dir in
                let currentRun = runCount.value + 1
                runCount.value = currentRun
                return SpiderQueen(galleryInfo: gallery, spiderInfo: info, mode: .download, downloadDir: dir) { _ in
                    if currentRun == 1 {
                        await run1Gate.holdResponse()
                        throw CancellationError()
                    } else {
                        await run2Gate.holdResponse()
                        return "file:///ok.jpg"
                    }
                }
            }
            let gallery = GalleryInfo(gid: 9002, token: "tok", title: "ResumeRace", pages: 1)
            await manager.startDownload(gallery: gallery)
            await run1Gate.waitForRequest()
            await manager.pauseDownload(gid: 9002)
            await manager.resumeDownload(gid: 9002)
            await run2Gate.waitForRequest()
            await run1Gate.releaseResponse()
            try? await Task.sleep(for: .milliseconds(80))
            #expect(await manager.getTaskState(gid: 9002) == DownloadManager.stateDownload)
            await run2Gate.releaseResponse()
            try? await Task.sleep(for: .milliseconds(80))
            #expect(await manager.getTaskState(gid: 9002) == DownloadManager.stateFinish)
        }

        // 场景 3：后台过期触发 pauseActiveIfNeeded 后，任务保持 stateWait，绝不自动重启
        do {
            let db = try EhDatabase(inMemory: true)
            let starts = LockedTestBox(0)
            let gate = GalleryUpdateResponseGate()
            let manager = DownloadManager(database: db, downloadDirectory: tempDir) { gallery, info, dir in
                starts.value += 1
                return SpiderQueen(galleryInfo: gallery, spiderInfo: info, mode: .download, downloadDir: dir) { _ in
                    await gate.holdResponse()
                    throw CancellationError()
                }
            }
            let gallery = GalleryInfo(gid: 9003, token: "tok", title: "BgExpire", pages: 2)
            await manager.startDownload(gallery: gallery)
            await gate.waitForRequest()
            await manager.pauseActiveIfNeeded()
            await gate.releaseResponse()
            try? await Task.sleep(for: .milliseconds(80))

            #expect(starts.value == 1)
            #expect(await manager.getTaskState(gid: 9003) == DownloadManager.stateWait)
        }
    }

    nonisolated private func isolatedDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func signOutMatchesOnlySiteDomains() {
        #expect(EhCookieManager.isSiteDomain(".E-Hentai.org"))
        #expect(EhCookieManager.isSiteDomain("forums.e-hentai.org"))
        #expect(EhCookieManager.isSiteDomain("exhentai.org"))
        #expect(!EhCookieManager.isSiteDomain("unrelated-exhentai.org"))
        #expect(!EhCookieManager.isSiteDomain("e-hentai.org.example"))
    }

    @Test func truncatedSpiderInfoIsIgnored() {
        let lines = SpiderInfo(gid: 71, token: "tok", pages: 5).serialize().components(separatedBy: "\n")
        for count in 0..<lines.count {
            #expect(SpiderInfo.deserialize(from: lines.prefix(count).joined(separator: "\n")) == nil)
        }
        #expect(SpiderInfo.deserialize(from: lines.joined(separator: "\n"))?.pages == 5)
        #expect(SpiderInfo.deserialize(from: "0\n71\ntok\n1\n0\n5")?.pages == 5)
    }

    @Test func iCloudSnapshotChangedBeforeCommitPreservesNewBytes() throws {
        let root = try isolatedDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("snapshot.json")
        let previous = Data(#"{"schemaVersion":2}"#.utf8)
        for newer in [Data(#"{"schemaVersion":3}"#.utf8), Data(#"{"schemaVersion":2,"history":[]}"#.utf8)] {
            try newer.write(to: file)
            do {
                try ICloudSyncManager.commitSnapshot(previous, at: file, coordinator: NSFileCoordinator(),
                    snapshotDigest: SHA256.hash(data: previous), conflictDigests: [:])
                Issue.record("Changed snapshot was overwritten")
            } catch ICloudSyncError.snapshotChanged {}
            #expect(try Data(contentsOf: file) == newer)
        }
    }

    @Test func downloadDeleteIsIdempotentForUnrelatedFiles() async throws {
        let base = try isolatedDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let db = try EhDatabase(inMemory: true)
        let manager = DownloadManager(database: db, downloadDirectory: base)
        let gid = Int64.random(in: 1_000_000_000_000...1_999_999_999_999)
        let gallery = GalleryInfo(gid: gid, token: "tok", title: "test", pages: 1)
        try await manager.registerImportedGallery(gallery)
        let owned = manager.galleryDirectory(gid: gid, title: "test")
        try SpiderInfoFile.write(SpiderInfo(gid: gid, token: "tok", pages: 1), to: owned)
        let file = base.appendingPathComponent("\(gid)-notes.txt")
        let folder = base.appendingPathComponent("\(gid)-photos", isDirectory: true)
        let payload = Data("personal".utf8)
        try payload.write(to: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try payload.write(to: folder.appendingPathComponent("personal.jpg"))
        await manager.deleteDownload(gid: gid, deleteFiles: true)
        try #require(!FileManager.default.fileExists(atPath: owned.path))
        try #require(FileManager.default.fileExists(atPath: file.path))
        try #require(FileManager.default.fileExists(atPath: folder.path))
        await manager.deleteDownload(gid: gid, deleteFiles: true)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func localOfflineImportExcludedFromOrphanCleanup() throws {
        let base = try isolatedDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let dir = base.appendingPathComponent("-1000001-Local", isDirectory: true)
        try SpiderInfoFile.write(SpiderInfo(gid: -1000001, token: "offline", pages: 1), to: dir)
        try Data([1, 2, 3]).write(to: dir.appendingPathComponent("00000001.jpg"))
        #expect(DownloadManager.verifiedDownloadInfo(in: dir)?.gid == -1000001)
        #expect(DownloadManager.verifiedDownloadGalleryGID(in: dir) == nil)
    }

    @Test @MainActor func favoriteFailedClearMustNotSwitchIndexToNewAccount() throws {
        let root = try isolatedDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("fav.sqlite").path
        let db = try EhDatabase(customPath: path)
        let suite = "FavoriteSwitch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = FavoriteMetadataIndexService()
        _ = service.ensureAccountScope(accountKey: "uid:1001", database: db, defaults: defaults)
        let sample = GalleryInfo(gid: 900, token: "tok", title: "A only")
            .favoriteMetadataRecord(site: .eHentai, serverOrder: 0, syncID: "A")
        let first = try #require(service.session)
        try db.saveFavoriteMetadataPage([sample], session: first)
        var handle: OpaquePointer?
        try #require(sqlite3_open(path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        let trigger = "CREATE TRIGGER test_failure BEFORE DELETE ON favoriteMetadataIndex BEGIN SELECT RAISE(ABORT,'test failed clear'); END"
        try #require(sqlite3_exec(handle, trigger, nil, nil, nil) == SQLITE_OK)
        _ = service.ensureAccountScope(accountKey: "uid:2002", database: db, defaults: defaults)
        let persistedAccount = defaults.string(forKey: "favoriteMetadataIndex.activeAccount")
        #expect(service.session == nil)
        #expect(persistedAccount != "uid:2002")
        try #require(sqlite3_exec(handle, "DROP TRIGGER test_failure", nil, nil, nil) == SQLITE_OK)
        _ = service.ensureAccountScope(accountKey: "uid:2002", database: db, defaults: defaults)
        let second = try #require(service.session)
        let visibleTitles = try db.fetchFavoriteMetadata(site: EhSite.eHentai.rawValue, session: second).map(\.title)
        #expect(visibleTitles == [])
    }

    @Test func downloadFirstDeleteMustNotTargetUnownedLegacyPath() async throws {
        let base = try isolatedDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let db = try EhDatabase(inMemory: true)
        let manager = DownloadManager(database: db, downloadDirectory: base)
        let title = String(repeating: "L", count: 125)
        let gid = Int64.random(in: 2_000_000_000_000...2_999_999_999_999)
        let gallery = GalleryInfo(gid: gid, token: "tok", title: title, pages: 1)
        try await manager.registerImportedGallery(gallery)
        let canonical = base.appendingPathComponent(SpiderDen.galleryDirectoryName(gid: gid, title: title))
        try SpiderInfoFile.write(SpiderInfo(gid: gid, token: "tok", pages: 1), to: canonical)
        let legacy = base.appendingPathComponent(SpiderDen.sanitizeFilename("\(gid)-\(title)"))
        try #require(legacy != canonical)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let unrelated = canonical.appendingPathComponent("notes.txt")
        try Data("notes".utf8).write(to: unrelated)
        let personal = legacy.appendingPathComponent("family.jpg")
        try Data("keep".utf8).write(to: personal)
        try #require(DownloadManager.verifiedDownloadGalleryGID(in: legacy) == nil)
        await manager.deleteDownload(gid: gid, deleteFiles: true)
        #expect(FileManager.default.fileExists(atPath: personal.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    @Test func downloadCleanupPreservesUnrelatedFilesAndRejectsLinks() throws {
        let root = try isolatedDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("23-gallery")
        try SpiderInfoFile.write(SpiderInfo(gid: 23, token: "tok", pages: 1), to: dir)
        let alias = root.appendingPathComponent("23-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: dir)
        let page = dir.appendingPathComponent("00000001.jpg")
        let other = dir.appendingPathComponent("00000002.jpg")
        try Data([1]).write(to: page)
        try Data([2]).write(to: other)
        #expect(!DownloadManager.removeOwnedPages(in: alias, gid: 23, token: "tok"))
        #expect(!DownloadManager.removeOwnedPages(in: dir, gid: 23, token: "other"))
        #expect(try Data(contentsOf: page) == Data([1]))
        #expect(DownloadManager.removeOwnedPages(in: dir, gid: 23, token: "tok"))
        #expect(!FileManager.default.fileExists(atPath: page.path))
        #expect(try Data(contentsOf: other) == Data([2]))
    }

    @Test func rateLimiterPacesConcurrentApiRequests() async {
        let limiter = EhRateLimiter(apiBurstCapacity: 3, apiRefillRate: 10.0)
        let start = ContinuousClock.now
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { await limiter.waitApiSlot() }
            }
        }
        let elapsed = start.duration(to: .now)
        // 3 个突发令牌立即放行，其余 5 个按 10 req/s 需等待至少 ~500ms
        #expect(elapsed >= .milliseconds(420))
    }

}
