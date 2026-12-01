//
//  DownloadLiveActivity.swift
//  ehviewer apple
//

#if os(iOS)
import ActivityKit
import Foundation
import EhSettings

nonisolated struct DownloadActivityAttributes: ActivityAttributes {
    nonisolated struct ContentState: Codable, Hashable, Sendable {
        var progress: Double
        var downloadedPages: Int
        var totalPages: Int
        var speed: Int64
        var statusText: String
    }

    var gid: Int64
    var title: String
}

/// 下载队列当前串行执行，因此一次只保留一个 Live Activity。
/// 每秒最多推送一次状态，减少 ActivityKit/Widget 刷新与电量消耗。
@MainActor
final class DownloadLiveActivityManager {
    static let shared = DownloadLiveActivityManager()

    private var currentActivityID: String?
    private var currentGID: Int64?
    private var lastUpdateTime: Date = .distantPast
    private var latestDownloaded = 0
    private var latestTotal = 0
    private var lastPublishedState: DownloadActivityAttributes.ContentState?
    private let updateInterval: TimeInterval = 1

    private init() {
        if let activity = Activity<DownloadActivityAttributes>.activities.first {
            currentActivityID = activity.id
            currentGID = activity.attributes.gid
        }
    }

    func startActivity(gid: Int64, title: String) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if currentGID == gid, currentActivityID != nil { return }
        endActivity()

        let attributes = DownloadActivityAttributes(gid: gid, title: title)
        let state = DownloadActivityAttributes.ContentState(
            progress: 0,
            downloadedPages: 0,
            totalPages: 0,
            speed: 0,
            statusText: AppLocalization.localized("正在下载")
        )
        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: .init(state: state, staleDate: .now.addingTimeInterval(90)),
                pushType: nil
            )
            currentActivityID = activity.id
            currentGID = gid
            lastUpdateTime = .distantPast
            latestDownloaded = 0
            latestTotal = 0
            lastPublishedState = state
        } catch {
            debugLog("[LiveActivity] 启动失败: \(error)")
        }
    }

    func updateProgress(gid: Int64, downloaded: Int, total: Int, speed: Int64) {
        guard gid == currentGID, let activityID = currentActivityID else { return }
        latestDownloaded = downloaded
        latestTotal = total

        let now = Date()
        guard now.timeIntervalSince(lastUpdateTime) >= updateInterval else { return }
        lastUpdateTime = now
        let progress = total > 0 ? min(1, max(0, Double(downloaded) / Double(total))) : 0
        let state = DownloadActivityAttributes.ContentState(
            progress: progress,
            downloadedPages: downloaded,
            totalPages: total,
            speed: max(0, speed),
            statusText: AppLocalization.localized("正在下载")
        )
        guard state != lastPublishedState else { return }
        lastPublishedState = state
        let staleDate = now.addingTimeInterval(90)
        Task {
            await Self.performUpdate(activityID: activityID, state: state, staleDate: staleDate)
        }
    }

    func finishActivity(gid: Int64, success: Bool) {
        guard gid == currentGID, let activityID = currentActivityID else { return }
        let state = DownloadActivityAttributes.ContentState(
            progress: success ? 1 : (latestTotal > 0 ? Double(latestDownloaded) / Double(latestTotal) : 0),
            downloadedPages: success ? max(latestDownloaded, latestTotal) : latestDownloaded,
            totalPages: latestTotal,
            speed: 0,
            statusText: AppLocalization.localized(success ? "下载完成" : "下载失败")
        )
        currentActivityID = nil
        currentGID = nil
        lastPublishedState = nil
        let dismissAfterSeconds: TimeInterval? = success ? 8 : nil
        Task {
            await Self.performEnd(
                activityID: activityID,
                state: state,
                dismissAfterSeconds: dismissAfterSeconds
            )
        }
    }

    func endActivity(gid: Int64? = nil) {
        guard gid == nil || gid == currentGID else { return }
        let activityID = currentActivityID
        currentActivityID = nil
        currentGID = nil
        lastPublishedState = nil
        guard let activityID else { return }
        Task {
            await Self.performEndImmediate(activityID: activityID)
        }
    }

    private nonisolated static func performUpdate(
        activityID: String,
        state: DownloadActivityAttributes.ContentState,
        staleDate: Date
    ) async {
        guard let activity = Activity<DownloadActivityAttributes>.activities.first(where: { $0.id == activityID }) else {
            return
        }
        await activity.update(.init(state: state, staleDate: staleDate))
    }

    private nonisolated static func performEnd(
        activityID: String,
        state: DownloadActivityAttributes.ContentState,
        dismissAfterSeconds: TimeInterval?
    ) async {
        guard let activity = Activity<DownloadActivityAttributes>.activities.first(where: { $0.id == activityID }) else {
            return
        }
        let policy: ActivityUIDismissalPolicy = dismissAfterSeconds.map { .after(.now + $0) } ?? .default
        await activity.end(.init(state: state, staleDate: nil), dismissalPolicy: policy)
    }

    private nonisolated static func performEndImmediate(activityID: String) async {
        guard let activity = Activity<DownloadActivityAttributes>.activities.first(where: { $0.id == activityID }) else {
            return
        }
        await activity.end(nil, dismissalPolicy: .immediate)
    }
}
#endif
