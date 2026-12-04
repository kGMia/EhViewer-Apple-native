//
//  BackgroundDownloadManager.swift
//  ehviewer apple
//
//  后台下载管理器 — 使用 URLSession background configuration
//

import Foundation
import BackgroundTasks
import CryptoKit
import EhDownload
import os

/// 后台下载管理器
/// 负责在 App 进入后台或被挂起时继续下载
nonisolated final class BackgroundDownloadManager: NSObject, @unchecked Sendable {
    static let shared = BackgroundDownloadManager()

    private static let bundleID = Bundle.main.bundleIdentifier ?? "kgmia.ehviewer-apple"
    private let downloadTaskIdentifier = "\(bundleID).download"
    private let refreshTaskIdentifier = "\(bundleID).refresh"
    private let backgroundSessionIdentifier = "\(bundleID).background-session"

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
            let config = URLSessionConfiguration.background(withIdentifier: backgroundSessionIdentifier)
            config.isDiscretionary = false
            config.sessionSendsLaunchEvents = true
            config.allowsCellularAccess = true
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            existing = session
            return session
        }
    }

    private var resumeDataDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("background_resume_data", isDirectory: true)
    }

    private func resumeDataURL(for sourceURL: URL) -> URL {
        let digest = SHA256.hash(data: Data(sourceURL.absoluteString.utf8))
        let filename = digest.map { String(format: "%02x", $0) }.joined()
        return resumeDataDirectory.appendingPathComponent("\(filename).resumedata", isDirectory: false)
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
        Task.detached(priority: .utility) { [self] in
            await self.scheduleBackgroundDownloadIfNeeded()
        }
        #endif
    }

    /// 仅在存在待处理下载任务时提交后台下载请求
    func scheduleBackgroundDownloadIfNeeded() async {
        #if os(iOS) && !targetEnvironment(simulator)
        guard await DownloadManager.shared.hasPendingWork() else { return }
        let request = BGProcessingTaskRequest(identifier: downloadTaskIdentifier)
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
        let box = BackgroundTaskBox(task)

        // 恢复下载队列中等待的任务，并等待其完成或被系统过期中断
        let workTask = Task {
            guard await DownloadManager.shared.hasPendingWork() else {
                box.complete(success: true)
                return
            }
            await DownloadManager.shared.resumeAllWaiting()
            await DownloadManager.shared.waitForBackgroundCompletion()
            if !Task.isCancelled {
                box.complete(success: true)
            }
        }

        task.expirationHandler = { [weak self] in
            workTask.cancel()
            // BGProcessingTask 过期时, 暂停活跃下载 (保留 stateWait 以便恢复) 并按需重新调度
            Task {
                await DownloadManager.shared.pauseActiveIfNeeded()
                await self?.scheduleBackgroundDownloadIfNeeded()
                box.complete(success: false)
            }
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

    /// 开始下载图片 (后台兼容，支持基于磁盘的断点续传)
    func downloadImage(url: URL, to destination: URL, completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        let resumeFileURL = resumeDataURL(for: url)
        let task: URLSessionDownloadTask
        if let resumeData = try? Data(contentsOf: resumeFileURL), !resumeData.isEmpty {
            try? FileManager.default.removeItem(at: resumeFileURL)
            task = backgroundSession.downloadTask(withResumeData: resumeData)
        } else {
            task = backgroundSession.downloadTask(with: url)
        }
        let taskInfo = DownloadTaskInfo(sourceURL: url, destinationURL: destination, completion: completion)
        activeTasks.withLock { $0[task.taskIdentifier] = taskInfo }
        task.resume()
    }
}

// MARK: - URLSessionDownloadDelegate

extension BackgroundDownloadManager: URLSessionDownloadDelegate {

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let taskInfo = activeTasks.withLock { $0[downloadTask.taskIdentifier] }
        guard let taskInfo else { return }

        try? FileManager.default.removeItem(at: resumeDataURL(for: taskInfo.sourceURL))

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

        // 将 resume data 持久化到 Caches 目录以支持断点续传
        if let nsError = error as NSError?,
           let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            let resumeFileURL = resumeDataURL(for: taskInfo.sourceURL)
            try? FileManager.default.createDirectory(at: resumeDataDirectory, withIntermediateDirectories: true)
            try? resumeData.write(to: resumeFileURL, options: .atomic)
            debugLog("[BackgroundDownload] 已保存 resume data (\(resumeData.count) bytes) 到磁盘，可断点续传")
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
    let sourceURL: URL
    let destinationURL: URL
    let completion: @Sendable (Result<URL, Error>) -> Void
}
