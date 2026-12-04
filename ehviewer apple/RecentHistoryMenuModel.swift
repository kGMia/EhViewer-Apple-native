import Foundation
import Observation
import EhDatabase

extension Notification.Name {
    static let ehHistoryDidChange = Notification.Name("ehViewerHistoryDidChange")
}

/// Small, independently refreshed snapshot used by the native macOS Browse menu.
/// Database work stays off the main actor so opening menus never waits on SQLite.
@MainActor
@Observable
final class RecentHistoryMenuModel {
    static let shared = RecentHistoryMenuModel()

    private(set) var records: [HistoryRecord] = []
    private var observationTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?

    private init() {}

    func startObserving() {
        guard observationTask == nil else { return }
        observationTask = Task { @MainActor [weak self] in
            do {
                for try await updated in EhDatabase.shared.observeHistory(limit: 10) {
                    guard !Task.isCancelled, let self else { break }
                    self.records = updated
                }
            } catch is CancellationError {
                // 任务取消时自动清理数据库监听
            } catch {
                debugLog("Failed to observe history menu: \(error)")
            }
            self?.observationTask = nil
        }
    }

    func refresh() async {
        startObserving()
        refreshTask?.cancel()
        let task = Task { @MainActor in
            do {
                let recent = try await Task.detached(priority: .utility) {
                    try EhDatabase.shared.getAllHistory(limit: 10)
                }.value
                guard !Task.isCancelled else { return }
                records = recent
            } catch {
                debugLog("Failed to refresh history menu: \(error)")
            }
        }
        refreshTask = task
        await task.value
    }
}
