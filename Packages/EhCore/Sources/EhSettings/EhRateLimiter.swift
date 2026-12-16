//
//  EhRateLimiter.swift
//  EhCore
//
//  全局速率限制器 — 防止 IP 封禁 (V-08, V-09)
//  Token Bucket: API 请求 2 次/秒, burst 3
//  Semaphore: 图片下载全局最多 5 并发
//

import Foundation

/// 全局速率限制器 — 所有网络请求共享同一实例
/// - API 请求 (EhAPI): `await waitApiSlot()` → token bucket, 2 req/sec, burst 3
/// - 图片下载 (SpiderQueen): `await acquireImageSlot()` / `releaseImageSlot()` → 全局最多 5 并发
public actor EhRateLimiter {
    public static let shared = EhRateLimiter()

    // MARK: - Token Bucket (API)

    /// 桶容量 (burst 上限)
    private let apiBurstCapacity: Double
    /// 每秒填充速率 (tokens/sec)
    private let apiRefillRate: Double
    /// 当前可用 token 数（允许负值表示已预占的未来槽位，防止并发调用同时放行）
    private var apiTokens: Double
    /// 上次填充时间
    private var apiLastRefill: CFAbsoluteTime

    // MARK: - Semaphore (Image Downloads)

    /// 全局最大并发图片下载数
    private let maxImageConcurrent: Int
    /// 当前活跃下载数
    private var activeImageCount = 0
    /// 等待队列 — FIFO
    private var imageWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        apiBurstCapacity: Double = 3.0,
        apiRefillRate: Double = 2.0,
        maxImageConcurrent: Int = 5
    ) {
        self.apiBurstCapacity = max(1.0, apiBurstCapacity)
        self.apiRefillRate = max(0.1, apiRefillRate)
        self.apiTokens = self.apiBurstCapacity
        self.apiLastRefill = CFAbsoluteTimeGetCurrent()
        self.maxImageConcurrent = max(1, maxImageConcurrent)
    }

    // MARK: - API Slot

    /// 等待直到可用 API token — 每次调用先原子预占 1 token，再按赤字排队等待
    /// 即使高并发同时进入，也会按 `apiRefillRate` 严格错峰放行，避免 thundering herd
    public func waitApiSlot() async {
        refillApiTokens()

        // 先预占 1 个槽位；若仍有余量直接放行
        apiTokens -= 1.0
        if apiTokens >= 0.0 {
            return
        }

        // 计算该调用专属的等待时长（仅叠加微小正向抖动，避免低于限速下限）
        let deficit = -apiTokens
        let waitSeconds = deficit / apiRefillRate
        let jitter = Double.random(in: 0.0...min(0.05, 0.05 / apiRefillRate))
        let totalWait = waitSeconds + jitter

        do {
            try await Task.sleep(nanoseconds: UInt64(totalWait * 1_000_000_000))
        } catch {
            // 等待期间任务被取消，退还预占的槽位
            refillApiTokens()
            apiTokens = min(apiBurstCapacity, apiTokens + 1.0)
        }
    }

    /// 根据经过的时间填充 token
    private func refillApiTokens() {
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = max(0, now - apiLastRefill)
        apiLastRefill = now
        apiTokens = min(apiBurstCapacity, apiTokens + elapsed * apiRefillRate)
    }

    // MARK: - Image Slot

    /// 获取一个图片下载槽位 — 如果当前并发已满则挂起等待
    public func acquireImageSlot() async {
        if activeImageCount < maxImageConcurrent {
            activeImageCount += 1
            return
        }

        // 当前已满 → 挂起，加入等待队列
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            imageWaiters.append(cont)
        }
        // 被 resume 时 activeImageCount 已在 releaseImageSlot 中递增
    }

    /// 释放一个图片下载槽位 — 唤醒等待队列中的下一个
    public func releaseImageSlot() {
        if !imageWaiters.isEmpty {
            // 有等待者 → 不减 activeImageCount (槽位直接移交)
            let next = imageWaiters.removeFirst()
            // 注意: 不需要 activeImageCount 变化 — 槽位从释放者直接转移给等待者
            next.resume()
        } else {
            activeImageCount -= 1
        }
    }
}
