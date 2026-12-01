//
//  BackgroundDownloadManager.swift
//  ehviewer apple
//
//  后台下载管理器 — 使用 URLSession background configuration
//

import Foundation
import BackgroundTasks
import EhDownload
import os

/// 后台下载管理器
/// 负责在 App 进入后台或被挂起时继续下载
nonisolated final class BackgroundDownloadManager: NSObject, @unchecked Sendable {
    static let shared = BackgroundDownloadManager()

    private let downloadTaskIdentifier = "Stellatrix.ehviewer-apple.download"
    private let refreshTaskIdentifier = "Stellatrix.ehviewer-apple.refresh"

    private let sessionLock = OSAllocatedUnfairLock<URLSession?>(initialState: nil)
    private let activeTasks = OSAllocatedUnfairLock<[Int: DownloadTaskInfo]>(initialState: [:])
    private let registrationState = OSAllocatedUnfairLock<Bool>(initialState: false)

    @MainActor private static var _backgroundCompletionHandler: (() -> Void)?

    /// 存储下载完成回调
    @MainActor var backgroundCompletionHandler: (() -> Void)? {
        get { Self._backgroundCompletionHandler }
        set { Self._backgroundCompletionHandler = newValue }
    }

    private var backgroundSession: URLSession {
        sessionLock.withLock { existing in
            if let existing { return existing }
            let config = URLSessionConfiguration.background(withIdentifier: "com.stellatrix.ehviewer.background")
            config.isDiscretionary = false
            config.sessionSendsLaunchEvents = true
            config.allowsCellularAccess = true
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            existing = session
            return session
        }
    }

    private override init() {
        super.init()
    }

    // MARK: - Background Task Registration

    /// 注册后台任务 (在 App 启动时调用, 仅注册一次)
    func registerBackgroundTasks() {
        let shouldRegister = registrationState.withLock { isRegistered in
            guard !isRegistered else { return false }
            isRegistered = true
            return true
        }
        guard shouldRegister else { return }

        #if os(iOS) && !targetEnvironment(simulator)
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: downloadTaskIdentifier,
            using: nil
        ) { [weak self] task in
            guard let processingTask = task as? BGProcessingTask else { return }
            self?.handleBackgroundDownload(task: processingTask)
        }

        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: refreshTaskIdentifier,
            using: nil
        ) { [weak self] task in
            guard let refreshTask = task as? BGAppRefreshTask else { return }
            self?.handleBackgroundRefresh(task: refreshTask)
        }
        #endif
    }

    /// 调度后台下载任务
    func scheduleBackgroundDownload() {
        #if os(iOS) && !targetEnvironment(simulator)
        let identifier = downloadTaskIdentifier
        Task.detached(priority: .utility) {
            let request = BGProcessingTaskRequest(identifier: identifier)
            request.requiresNetworkConnectivity = true
            request.requiresExternalPower = false
            do {
                if #available(iOS 27.0, *) {
                    try await BGTaskScheduler.shared.submitTaskRequest(request)
                } else {
                    try BGTaskScheduler.shared.submit(request)
                }
                debugLog("Background download task scheduled")
            } catch {
                debugLog("Failed to schedule background download: \(error)")
            }
        }
        #endif
    }

    /// 调度后台刷新任务
    func scheduleBackgroundRefresh() {
        #if os(iOS) && !targetEnvironment(simulator)
        let identifier = refreshTaskIdentifier
        Task.detached(priority: .utility) {
            let request = BGAppRefreshTaskRequest(identifier: identifier)
            request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
            do {
                if #available(iOS 27.0, *) {
                    try await BGTaskScheduler.shared.submitTaskRequest(request)
                } else {
                    try BGTaskScheduler.shared.submit(request)
                }
            } catch {
                debugLog("Failed to schedule background refresh: \(error)")
            }
        }
        #endif
    }

    // MARK: - Task Handlers

    #if os(iOS) && !targetEnvironment(simulator)
    /// 封装非 Sendable 的 `BGTask`，并通过锁保证 `setTaskCompleted` 仅调用一次。
    private final class BackgroundTaskBox: @unchecked Sendable {
        private let task: BGTask
        private let completed = OSAllocatedUnfairLock(initialState: false)

        init(_ task: BGTask) {
            self.task = task
        }

        func complete(success: Bool) {
            let shouldComplete = completed.withLock { alreadyCompleted -> Bool in
                guard !alreadyCompleted else { return false }
                alreadyCompleted = true
                return true
            }
            if shouldComplete {
                task.setTaskCompleted(success: success)
            }
        }
    }

    private func handleBackgroundDownload(task: BGProcessingTask) {
        scheduleBackgroundDownload() // 重新调度下次
        let box = BackgroundTaskBox(task)

        task.expirationHandler = {
            // BGProcessingTask 过期时, 暂停活跃下载 (保留 stateWait 以便恢复)
            Task {
                await DownloadManager.shared.pauseActiveIfNeeded()
                box.complete(success: false)
            }
        }

        // 恢复下载队列中等待的任务
        Task {
            await DownloadManager.shared.resumeAllWaiting()
            // 等待当前任务完成或被系统打断
            // BGProcessingTask 最多有几分钟的执行时间
            try? await Task.sleep(for: .seconds(2))
            box.complete(success: true)
        }
    }

    private func handleBackgroundRefresh(task: BGAppRefreshTask) {
        scheduleBackgroundRefresh() // 重新调度
        let box = BackgroundTaskBox(task)

        task.expirationHandler = {
            box.complete(success: false)
        }

        // 检查下载状态
        box.complete(success: true)
    }
    #endif

    private func pauseAllDownloads() {
        backgroundSession.getAllTasks { tasks in
            tasks.forEach { $0.suspend() }
        }
    }

    // MARK: - Download Methods

    /// 开始下载图片 (后台兼容)
    func downloadImage(url: URL, to destination: URL, completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        let task = backgroundSession.downloadTask(with: url)
        let taskInfo = DownloadTaskInfo(destinationURL: destination, completion: completion)
        activeTasks.withLock { $0[task.taskIdentifier] = taskInfo }
        task.resume()
    }
}

// MARK: - URLSessionDownloadDelegate

extension BackgroundDownloadManager: URLSessionDownloadDelegate {

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let taskInfo = activeTasks.withLock { $0[downloadTask.taskIdentifier] }
        guard let taskInfo else { return }

        do {
            // 如果目标文件已存在，先删除
            if FileManager.default.fileExists(atPath: taskInfo.destinationURL.path) {
                try FileManager.default.removeItem(at: taskInfo.destinationURL)
            }

            // 确保目录存在
            let dir = taskInfo.destinationURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            // 移动文件
            try FileManager.default.moveItem(at: location, to: taskInfo.destinationURL)
            taskInfo.completion(.success(taskInfo.destinationURL))
        } catch {
            taskInfo.completion(.failure(error))
        }

        _ = activeTasks.withLock { $0.removeValue(forKey: downloadTask.taskIdentifier) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskInfo = activeTasks.withLock { $0[task.taskIdentifier] }
        guard let error = error,
              let taskInfo else { return }

        // 保存 resume data 以支持断点续传
        if let nsError = error as NSError?,
           let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            // 存储 resume data，下次可以恢复下载
            let key = "resumeData_\(task.taskIdentifier)"
            UserDefaults.standard.set(resumeData, forKey: key)
            debugLog("[BackgroundDownload] 已保存 resume data (\(resumeData.count) bytes)，可断点续传")
        }

        taskInfo.completion(.failure(error))
        _ = activeTasks.withLock { $0.removeValue(forKey: task.taskIdentifier) }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // 后台下载完成，通知系统
        Task { @MainActor [weak self] in
            self?.backgroundCompletionHandler?()
            self?.backgroundCompletionHandler = nil
        }
    }
}

// MARK: - Download Task Info

private nonisolated struct DownloadTaskInfo: Sendable {
    let destinationURL: URL
    let completion: @Sendable (Result<URL, Error>) -> Void
}
