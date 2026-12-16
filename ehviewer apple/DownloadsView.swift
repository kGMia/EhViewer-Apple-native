//
//  DownloadsView.swift
//  ehviewer apple
//
//  下载管理视图 (对齐 Android DownloadsScene: 标签分组、搜索、批量操作、状态过滤)
//

import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import EhModels
import EhDownload
import EhSpider
import EhDatabase
import EhSettings
#if os(macOS)
import AppKit
#endif

// MARK: - 状态过滤枚举

enum DownloadStatusFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case downloading = "下载中"
    case waiting = "等待中"
    case paused = "已暂停"
    case finished = "已完成"
    case failed = "失败"

    var id: String { rawValue }
    var localizedTitle: String { AppLocalization.localized(rawValue) }
}

// MARK: - 清理预览数据与弹窗（下载页与设置页共用）

nonisolated struct DownloadCleanupPreviewItem: Identifiable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let sizeBytes: Int64
}

struct DownloadCleanupPreviewSheet: View {
    let title: String
    let notice: String
    let items: [DownloadCleanupPreviewItem]
    let totalBytes: Int64
    let confirmLabel: String
    var isExecuting: Bool = false
    let onConfirm: () -> Void
    let onCancel: () -> Void

    private var formattedTotalBytes: String {
        totalBytes.formatted(.byteCount(style: .file).locale(AppLocalization.locale))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("待清理项目")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(AppLocalization.format("%lld 项", items.count))
                                .font(.title3.weight(.semibold))
                                .monospacedDigit()
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 4) {
                            Text("预计释放空间")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(formattedTotalBytes)
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.orange)
                                .monospacedDigit()
                        }
                    }
                    .padding(.vertical, 4)

                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section(AppLocalization.format("待清理文件列表（%lld）", items.count)) {
                    ForEach(items) { item in
                        HStack(spacing: 10) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.subheadline)
                                    .lineLimit(2)
                                if !item.subtitle.isEmpty {
                                    Text(item.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 8)
                            Text(item.sizeBytes.formatted(.byteCount(style: .file).locale(AppLocalization.locale)))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle(title)
            .centeredSecondaryNavigationTitle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { onCancel() }
                        .disabled(isExecuting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmLabel, role: .destructive) { onConfirm() }
                        .disabled(isExecuting || items.isEmpty)
                }
            }
            .overlay {
                if isExecuting {
                    ProgressView("正在清理…")
                        .padding(20)
                        .adaptiveGlassSurface(in: RoundedRectangle(cornerRadius: 18))
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 520, minHeight: 360, idealHeight: 480)
        #else
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
    }
}

struct DownloadsView: View {
    @State private var vm = DownloadsViewModel()
    @Environment(\.readerPresentationAction) private var readerPresentationAction

    /// 嵌入父级导航栈时不再创建嵌套的 `NavigationStack`。
    private let isPushed: Bool

    init(isPushed: Bool = false) {
        self.isPushed = isPushed
    }

    private var floatingHeaderInset: CGFloat {
        #if os(macOS)
        148
        #else
        isPushed ? 148 : 88
        #endif
    }

    // MARK: - 标签/搜索/过滤
    @State private var labels: [DownloadLabelRecord] = []
    /// nil = 全部, "" = 默认(无标签), 其他 = 具体标签
    @State private var selectedLabel: String? = nil
    @State private var searchText = ""
    @State private var statusFilter: DownloadStatusFilter = .all

    // MARK: - 批量操作
    @State private var isSelectMode = false
    @State private var selectedGids: Set<Int64> = []
    @State private var showBatchDeleteConfirm = false
    /// 单项删除确认必须由页面持有。若把 confirmationDialog 放在可滑动行
    /// 内，List 收起 swipe 时可能重建/回收该行，菜单会随宿主一起消失。
    @State private var pendingDeleteTask: DownloadTask?
    @State private var showMoveLabelSheet = false
    @State private var showGalleryUpdates = false
    @State private var isExportingZip = false
    @State private var showOfflineImporter = false
    @State private var isImportingOffline = false
    @State private var offlineImportResultMessage: String?

    // MARK: - 标签管理
    @State private var showNewLabelAlert = false
    @State private var newLabelName = ""
    @State private var showRenameLabelAlert = false
    @State private var renamingLabel: DownloadLabelRecord?
    @State private var renameText = ""
    @State private var showDeleteLabelConfirm = false
    @State private var deletingLabel: DownloadLabelRecord?

    // MARK: - 阅读器与分享
    #if os(iOS)
    @State private var readerGallery: GalleryInfo?
    @State private var shareZipItem: ShareableZipItem?
    #else
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        Group {
            if isPushed {
                downloadsContent
            } else {
                NavigationStack {
                    downloadsContent
                }
            }
        }
        .task {
            await vm.loadTasks()
            await loadLabels()
        }
        .onDisappear {
            vm.stopRefreshing()
        }
    }

    private var downloadsContent: some View {
        ZStack(alignment: .top) {
            Group {
                // 内容
                if filteredTasks.isEmpty {
                    VStack(spacing: 0) {
                        if !vm.tasks.isEmpty {
                            downloadOverviewBar
                                .padding(.horizontal, 12)
                                .padding(.bottom, 8)
                        }
                        ContentUnavailableView(
                            emptyTitle,
                            systemImage: "arrow.down.circle",
                            description: Text(emptyDescription)
                        )
                        .frame(maxHeight: .infinity)
                    }
                    .padding(.top, floatingHeaderInset)
                } else {
                    downloadList
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 0) {
                if isPushed {
                    ContentColumnSearchBar(text: $searchText, prompt: "搜索下载", isFloating: true) {
                        mainToolbarMenu
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                } else {
                    #if os(macOS)
                    ContentColumnSearchBar(text: $searchText, prompt: "搜索下载", isFloating: true) {
                        mainToolbarMenu
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    #endif
                }

                // 标签选择栏
                labelPicker

                // 状态筛选栏（带数量徽标）
                statusFilterBar
            }
            .zIndex(10)
        }
        .navigationTitle("下载")
            .centeredSecondaryNavigationTitle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .searchableWhen(!isPushed, text: $searchText, prompt: "搜索下载")
            .toolbar {
                if !isPushed {
                    ToolbarItem(placement: .automatic) {
                        mainToolbarMenu
                    }
                }
            }
            #endif
            // 批量移动标签 Sheet
            .sheet(isPresented: $showMoveLabelSheet) {
                batchMoveLabelSheet
            }
            .sheet(isPresented: $showGalleryUpdates) { GalleryUpdatesView() }
            .sheet(item: $vm.cleanupPreview) { preview in
                DownloadCleanupPreviewSheet(
                    title: preview.title,
                    notice: preview.notice,
                    items: preview.items,
                    totalBytes: preview.totalBytes,
                    confirmLabel: preview.confirmLabel,
                    isExecuting: vm.isExecutingCleanup,
                    onConfirm: { vm.confirmCleanup() },
                    onCancel: { vm.cancelCleanup() }
                )
            }
            #if os(iOS)
            .sheet(item: $shareZipItem) { item in
                SystemShareSheet(items: [item.url])
            }
            #endif
            .fileImporter(
                isPresented: $showOfflineImporter,
                allowedContentTypes: OfflineGalleryImporter.supportedContentTypes,
                allowsMultipleSelection: true
            ) { result in
                handleOfflineImport(result)
            }
            .alert("离线导入", isPresented: Binding(
                get: { offlineImportResultMessage != nil },
                set: { if !$0 { offlineImportResultMessage = nil } }
            )) {
                Button("好", role: .cancel) { offlineImportResultMessage = nil }
            } message: {
                Text(offlineImportResultMessage ?? "")
            }
            .alert("清理下载", isPresented: Binding(
                get: { vm.cleanupResultMessage != nil },
                set: { if !$0 { vm.cleanupResultMessage = nil } }
            )) {
                Button("好", role: .cancel) { vm.cleanupResultMessage = nil }
            } message: {
                Text(vm.cleanupResultMessage ?? "")
            }
            .overlay {
                if isExportingZip || isImportingOffline || vm.isPreparingCleanup {
                    ProgressView(
                        vm.isPreparingCleanup
                            ? "正在扫描待清理文件…"
                            : (isImportingOffline ? "正在导入离线漫画…" : "正在打包纯图片 ZIP…")
                    )
                        .padding(20)
                        .glassEffect(.regular, in: .rect(cornerRadius: 18))
                }
            }
            // 批量删除确认
            .confirmationDialog("确认删除 \(selectedGids.count) 个下载？", isPresented: $showBatchDeleteConfirm, titleVisibility: .visible) {
                Button("仅删除记录", role: .destructive) {
                    batchDelete(withFiles: false)
                }
                Button("删除记录和文件", role: .destructive) {
                    batchDelete(withFiles: true)
                }
            }
            .confirmationDialog(
                "确认删除“\(pendingDeleteTask?.gallery.bestTitle ?? "该下载")”？",
                isPresented: Binding(
                    get: { pendingDeleteTask != nil },
                    set: { if !$0 { pendingDeleteTask = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("仅删除记录", role: .destructive) {
                    deletePendingTask(withFiles: false)
                }
                Button("删除记录和文件", role: .destructive) {
                    deletePendingTask(withFiles: true)
                }
                Button("取消", role: .cancel) {
                    pendingDeleteTask = nil
                }
            }
            // 新建标签
            .alert("新建标签", isPresented: $showNewLabelAlert) {
                TextField("标签名称", text: $newLabelName)
                Button("取消", role: .cancel) { newLabelName = "" }
                Button("创建") {
                    createLabel(newLabelName)
                    newLabelName = ""
                }
            }
            // 重命名标签
            .alert("重命名标签", isPresented: $showRenameLabelAlert) {
                TextField("新名称", text: $renameText)
                Button("取消", role: .cancel) { renameText = "" }
                Button("确定") {
                    if let label = renamingLabel {
                        renameLabel(label, newName: renameText)
                    }
                    renameText = ""
                }
            }
            // 删除标签确认
        .confirmationDialog("确认删除标签「\(deletingLabel?.label ?? "")」？\n该标签下的下载将移至默认分组。", isPresented: $showDeleteLabelConfirm, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let label = deletingLabel {
                        deleteLabel(label)
                    }
                }
        }
    }

    // MARK: - 顶部概览栏（下载速度、剩余任务、存储占用）

    private var downloadOverviewBar: some View {
        HStack(spacing: 0) {
            overviewMetric(
                icon: "speedometer",
                title: "下载速度",
                value: vm.formattedSpeed,
                tint: vm.hasActiveDownload ? .blue : .secondary
            )

            Divider()
                .frame(height: 28)

            overviewMetric(
                icon: "tray.and.arrow.down",
                title: "剩余任务",
                value: AppLocalization.format("%lld 项", vm.remainingTaskCount),
                tint: vm.remainingTaskCount > 0 ? .orange : .secondary
            )

            Divider()
                .frame(height: 28)

            overviewMetric(
                icon: "internaldrive",
                title: "存储占用",
                value: vm.formattedTotalStorage,
                tint: .secondary
            )
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 6)
        .adaptiveGlassSurface(in: RoundedRectangle(cornerRadius: 16))
    }

    private func overviewMetric(icon: String, title: String, value: String, tint: Color) -> some View {
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
                Text(AppLocalization.localized(title))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 过滤后的任务列表

    private var filteredTasks: [DownloadTask] {
        var tasks = vm.tasks

        // 标签过滤
        if let label = selectedLabel {
            if label.isEmpty {
                // "默认" = 无标签
                tasks = tasks.filter { $0.label == nil || $0.label?.isEmpty == true }
            } else {
                tasks = tasks.filter { $0.label == label }
            }
        }

        // 状态过滤
        switch statusFilter {
        case .all: break
        case .downloading:
            tasks = tasks.filter { $0.state == DownloadManager.stateDownload }
        case .waiting:
            tasks = tasks.filter { $0.state == DownloadManager.stateWait }
        case .paused:
            tasks = tasks.filter { $0.state == DownloadManager.stateNone }
        case .finished:
            tasks = tasks.filter { $0.state == DownloadManager.stateFinish }
        case .failed:
            tasks = tasks.filter { $0.state == DownloadManager.stateFailed }
        }

        // 搜索过滤
        if !searchText.isEmpty {
            tasks = tasks.filter {
                $0.gallery.bestTitle.localizedCaseInsensitiveContains(searchText)
            }
        }

        return tasks
    }

    private var emptyTitle: String {
        if selectedLabel != nil || statusFilter != .all || !searchText.isEmpty {
            return AppLocalization.localized("无匹配下载")
        }
        return AppLocalization.localized("暂无下载")
    }

    private var emptyDescription: String {
        if selectedLabel != nil || statusFilter != .all || !searchText.isEmpty {
            return AppLocalization.localized("试试更换筛选条件")
        }
        return AppLocalization.localized("在画廊详情页点击下载按钮")
    }

    // MARK: - 标签选择栏 (对齐 Android DownloadsScene Label Drawer)

    private var labelPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                // 全部
                labelChip(title: "全部", isSelected: selectedLabel == nil) {
                    selectedLabel = nil
                    exitSelectMode()
                }

                // 默认 (无标签)
                labelChip(title: "默认", isSelected: selectedLabel == "") {
                    selectedLabel = ""
                    exitSelectMode()
                }

                // 自定义标签
                ForEach(labels, id: \.id) { label in
                    labelChip(title: label.label, isSelected: selectedLabel == label.label) {
                        selectedLabel = label.label
                        exitSelectMode()
                    }
                    .contextMenu {
                        Button {
                            renamingLabel = label
                            renameText = label.label
                            showRenameLabelAlert = true
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }

                        Button(role: .destructive) {
                            deletingLabel = label
                            showDeleteLabelConfirm = true
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }

                // 新增标签按钮
                Button {
                    showNewLabelAlert = true
                } label: {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 30, height: 30)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 4)
        }
        .scrollClipDisabled()
    }

    private func labelChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        LiquidGlassFilterChip(isSelected: isSelected, action: action) {
            Text(title)
        }
    }

    // MARK: - 状态筛选栏（含数量徽标）

    private var statusFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(DownloadStatusFilter.allCases) { filter in
                        let count = countForFilter(filter)
                        let isSelected = statusFilter == filter
                        LiquidGlassFilterChip(isSelected: isSelected) {
                            statusFilter = filter
                            exitSelectMode()
                        } label: {
                            HStack(spacing: 5) {
                                Text(filter.localizedTitle)
                                Text("\(count)")
                                    .font(.caption2.weight(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(statusBadgeForeground(for: filter, count: count, isSelected: isSelected))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(
                                        statusBadgeBackground(for: filter, count: count, isSelected: isSelected),
                                        in: Capsule()
                                    )
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 6)
        }
        .scrollClipDisabled()
    }

    private func statusBadgeForeground(for filter: DownloadStatusFilter, count: Int, isSelected: Bool) -> Color {
        if isSelected { return .white }
        if count > 0 {
            switch filter {
            case .failed: return .red
            case .downloading: return .blue
            case .waiting: return .orange
            default: break
            }
        }
        return .secondary
    }

    private func statusBadgeBackground(for filter: DownloadStatusFilter, count: Int, isSelected: Bool) -> Color {
        if isSelected { return .white.opacity(0.22) }
        if count > 0 {
            switch filter {
            case .failed: return .red.opacity(0.14)
            case .downloading: return .blue.opacity(0.14)
            case .waiting: return .orange.opacity(0.14)
            default: break
            }
        }
        return .primary.opacity(0.08)
    }

    private func countForFilter(_ filter: DownloadStatusFilter) -> Int {
        // 先用标签+搜索过滤，再按状态计数
        var tasks = vm.tasks
        if let label = selectedLabel {
            if label.isEmpty {
                tasks = tasks.filter { $0.label == nil || $0.label?.isEmpty == true }
            } else {
                tasks = tasks.filter { $0.label == label }
            }
        }
        if !searchText.isEmpty {
            tasks = tasks.filter { $0.gallery.bestTitle.localizedCaseInsensitiveContains(searchText) }
        }

        switch filter {
        case .all: return tasks.count
        case .downloading: return tasks.filter { $0.state == DownloadManager.stateDownload }.count
        case .waiting: return tasks.filter { $0.state == DownloadManager.stateWait }.count
        case .paused: return tasks.filter { $0.state == DownloadManager.stateNone }.count
        case .finished: return tasks.filter { $0.state == DownloadManager.stateFinish }.count
        case .failed: return tasks.filter { $0.state == DownloadManager.stateFailed }.count
        }
    }

    // MARK: - 主工具栏菜单

    private var mainToolbarMenu: some View {
        Menu {
            if isSelectMode {
                // 选择模式工具
                Button {
                    let allGids = Set(filteredTasks.map { $0.gallery.gid })
                    if selectedGids == allGids {
                        selectedGids.removeAll()
                    } else {
                        selectedGids = allGids
                    }
                } label: {
                    let allGids = Set(filteredTasks.map { $0.gallery.gid })
                    Label(AppLocalization.localized(selectedGids == allGids ? "取消全选" : "全选"),
                          systemImage: selectedGids == allGids ? "square" : "checkmark.square")
                }

                Divider()

                Button {
                    batchResume()
                } label: {
                    Label("批量开始 (\(selectedGids.count))", systemImage: "play")
                }
                .disabled(selectedGids.isEmpty)

                Button {
                    batchPause()
                } label: {
                    Label("批量暂停 (\(selectedGids.count))", systemImage: "pause")
                }
                .disabled(selectedGids.isEmpty)

                // 移动标签
                if !labels.isEmpty {
                    Button {
                        showMoveLabelSheet = true
                    } label: {
                        Label("移动标签 (\(selectedGids.count))", systemImage: "tag")
                    }
                    .disabled(selectedGids.isEmpty)
                }

                Divider()

                Button(role: .destructive) {
                    showBatchDeleteConfirm = true
                } label: {
                    Label("批量删除 (\(selectedGids.count))", systemImage: "trash")
                }
                .disabled(selectedGids.isEmpty)

                Divider()

                Button {
                    exitSelectMode()
                } label: {
                    Label("退出选择", systemImage: "xmark.circle")
                }
            } else {
                // 普通模式
                Button("检查画廊更新", systemImage: "arrow.clockwise") {
                    showGalleryUpdates = true
                }
                Divider()

                // 状态过滤 (对齐 Android DownloadsScene 状态筛选)
                Picker("状态过滤", selection: $statusFilter) {
                    ForEach(DownloadStatusFilter.allCases) { filter in
                        let count = countForFilter(filter)
                        Text(AppLocalization.format("%@ (%lld)", filter.localizedTitle, count)).tag(filter)
                    }
                }

                Divider()

                Button {
                    showOfflineImporter = true
                } label: {
                    Label("导入离线漫画 (文件夹 / ZIP / CBZ)", systemImage: "folder.badge.plus")
                }
                .disabled(isImportingOffline)

                Button {
                    isSelectMode = true
                    selectedGids.removeAll()
                } label: {
                    Label("批量操作", systemImage: "checkmark.circle")
                }

                Divider()

                Button {
                    vm.resumeAll()
                } label: {
                    Label("全部开始", systemImage: "play.fill")
                }

                Button {
                    vm.pauseAll()
                } label: {
                    Label("全部暂停", systemImage: "pause.fill")
                }

                Divider()

                Button {
                    vm.prepareRedundancyCleanup()
                } label: {
                    Label("清理冗余文件", systemImage: "sparkles")
                }
                .disabled(vm.isPreparingCleanup || vm.isExecutingCleanup)

                Button(role: .destructive) {
                    vm.prepareFinishedCleanup()
                } label: {
                    Label("清空已完成", systemImage: "trash")
                }
                .disabled(vm.isPreparingCleanup || vm.isExecutingCleanup)
            }
        } label: {
            Label(
                AppLocalization.localized(isSelectMode ? "选择中" : "管理"),
                systemImage: isSelectMode ? "checkmark" : "slider.horizontal.3"
            )
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 13)
            .frame(height: 40)
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
    }

    // MARK: - 下载列表

    private var downloadList: some View {
        List {
            Color.clear
                .frame(height: floatingHeaderInset)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            downloadOverviewBar
                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 8, trailing: 12))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)

            if #available(iOS 27.0, macOS 27.0, *) {
                ForEach(filteredTasks, id: \.gallery.gid) { task in
                    downloadListRow(task)
                }
                .reorderable()
            } else {
                ForEach(filteredTasks, id: \.gallery.gid) { task in
                    downloadListRow(task)
                }
                .onMove { source, destination in
                    guard canReorderDownloads else { return }
                    handleLegacyMove(from: source, to: destination)
                }
            }
        }
        .adaptiveDownloadReorderContainer(isEnabled: canReorderDownloads) { movingIDs, before in
            Task { await vm.reorder(moving: movingIDs, before: before) }
        }
        .listStyle(.plain)
        .scrollEdgeEffectStyle(.soft, for: .top)
        #if os(iOS)
        .fullScreenCover(item: $readerGallery) { gallery in
            ImageReaderView(gid: gallery.gid, token: gallery.token, pages: gallery.pages)
                .id(gallery.gid)
        }
        #endif
    }

    // MARK: - 批量移动标签 Sheet

    private var batchMoveLabelSheet: some View {
        NavigationStack {
            List {
                // 移到默认 (无标签)
                Button {
                    batchChangeLabel(nil)
                    showMoveLabelSheet = false
                } label: {
                    Label("默认", systemImage: "tray")
                }

                // 具体标签
                ForEach(labels, id: \.id) { label in
                    Button {
                        batchChangeLabel(label.label)
                        showMoveLabelSheet = false
                    } label: {
                        Label(label.label, systemImage: "tag")
                    }
                }
            }
            .navigationTitle("移动到标签")
            .centeredSecondaryNavigationTitle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showMoveLabelSheet = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    // MARK: - 辅助

    private var canReorderDownloads: Bool {
        !isSelectMode && selectedLabel == nil && statusFilter == .all && searchText.isEmpty && !vm.isReordering
    }

    @ViewBuilder
    private func downloadListRow(_ task: DownloadTask) -> some View {
        if isSelectMode {
            HStack(spacing: 12) {
                Image(systemName: selectedGids.contains(task.gallery.gid) ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selectedGids.contains(task.gallery.gid) ? Color.accentColor : Color.secondary)

                DownloadTaskRow(
                    task: task,
                    diskStats: vm.diskStats[task.gallery.gid],
                    showsInlineControl: false,
                    isSelectMode: true,
                    onPause: { vm.pauseTask(gid: task.gallery.gid) },
                    onResume: { vm.resumeTask(gid: task.gallery.gid) },
                    onRequestDelete: { pendingDeleteTask = task }
                )
                .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onTapGesture { toggleSelection(gid: task.gallery.gid) }
        } else {
            // 点击打开阅读器 (使用 fullScreenCover 避免导航栏残留)
            DownloadTaskRow(
                task: task,
                diskStats: vm.diskStats[task.gallery.gid],
                onOpen: {
                    #if os(iOS)
                    let route = ReaderWindowRoute(
                        gid: task.gallery.gid,
                        token: task.gallery.token,
                        pages: task.gallery.pages,
                        previewSet: nil,
                        initialPage: nil
                    )
                    if let readerPresentationAction {
                        readerPresentationAction.present(route)
                    } else {
                        readerGallery = task.gallery
                    }
                    #else
                    openWindow(value: ReaderWindowRoute(
                        gid: task.gallery.gid,
                        token: task.gallery.token,
                        pages: task.gallery.pages,
                        previewSet: nil,
                        initialPage: nil
                    ))
                    #endif
                },
                onShareZip: task.state == DownloadManager.stateFinish ? { shareTaskAsZip(task) } : nil,
                onPause: { vm.pauseTask(gid: task.gallery.gid) },
                onResume: { vm.resumeTask(gid: task.gallery.gid) },
                onRequestDelete: { pendingDeleteTask = task }
            )
        }
    }

    private func shareTaskAsZip(_ task: DownloadTask) {
        guard !isExportingZip else { return }
        isExportingZip = true
        let gid = task.gallery.gid
        let title = task.gallery.bestTitle
        let directory = DownloadManager.shared.galleryDirectory(gid: gid, title: title)
        Task {
            defer { isExportingZip = false }
            do {
                let zipURL = try await Task.detached(priority: .userInitiated) {
                    try GalleryZipExporter.createPureImageZip(from: directory, gid: gid, title: title)
                }.value
                #if os(iOS)
                shareZipItem = ShareableZipItem(url: zipURL)
                #else
                MacSharePresenter.presentSharePicker(for: zipURL)
                #endif
            } catch {
                ErrorHandler.shared.handle(error, context: "ShareDownloadZip")
            }
        }
    }

    private func handleOfflineImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            ErrorHandler.shared.handle(error, context: "OfflineGalleryImport")
        case .success(let urls):
            guard !urls.isEmpty, !isImportingOffline else { return }
            let targetLabel = (selectedLabel?.isEmpty == false) ? selectedLabel : nil
            isImportingOffline = true
            Task {
                defer { isImportingOffline = false }
                let summary = await OfflineGalleryImporter.importItems(from: urls, label: targetLabel)
                await vm.loadTasks()
                if summary.imported.isEmpty, let firstFailure = summary.failures.first {
                    offlineImportResultMessage = "导入失败：\(firstFailure.name)（\(firstFailure.reason)）"
                } else if summary.failures.isEmpty {
                    offlineImportResultMessage = "已成功导入 \(summary.imported.count) 部离线漫画（共 \(summary.totalPages) 页）。"
                } else {
                    let failedNames = summary.failures.map { "\($0.name)：\($0.reason)" }.joined(separator: "\n")
                    offlineImportResultMessage = "已导入 \(summary.imported.count) 部（共 \(summary.totalPages) 页），以下项目未导入：\n\(failedNames)"
                }
            }
        }
    }

    private func handleLegacyMove(from source: IndexSet, to destination: Int) {
        let tasks = filteredTasks
        let movingIDs = source.compactMap { index in
            tasks.indices.contains(index) ? tasks[index].gallery.gid : nil
        }
        guard !movingIDs.isEmpty else { return }
        let beforeID = destination < tasks.count ? tasks[destination].gallery.gid : nil
        Task { await vm.reorder(moving: movingIDs, before: beforeID) }
    }

    private func toggleSelection(gid: Int64) {
        if selectedGids.contains(gid) {
            selectedGids.remove(gid)
        } else {
            selectedGids.insert(gid)
        }
    }

    private func exitSelectMode() {
        isSelectMode = false
        selectedGids.removeAll()
    }

    private func deletePendingTask(withFiles: Bool) {
        guard let task = pendingDeleteTask else { return }
        pendingDeleteTask = nil
        vm.deleteTask(gid: task.gallery.gid, withFiles: withFiles)
    }

    // MARK: - 标签管理

    private func loadLabels() async {
        labels = await Task.detached(priority: .userInitiated) {
            (try? EhDatabase.shared.getAllDownloadLabels()) ?? []
        }.value
    }

    private func createLabel(_ name: String) {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        try? EhDatabase.shared.insertDownloadLabel(name.trimmingCharacters(in: .whitespaces))
        Task { await loadLabels() }
    }

    private func renameLabel(_ record: DownloadLabelRecord, newName: String) {
        guard !newName.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let oldLabel = record.label
        var updated = record
        updated.label = newName.trimmingCharacters(in: .whitespaces)
        try? EhDatabase.shared.updateDownloadLabel(updated)

        // 更新使用旧标签的下载任务
        Task {
            let tasksWithOldLabel = await DownloadManager.shared.getAllTasks().filter { $0.label == oldLabel }
            await DownloadManager.shared.changeLabel(gids: tasksWithOldLabel.map { $0.gallery.gid }, label: updated.label)
            await vm.loadTasks()
        }

        if selectedLabel == oldLabel {
            selectedLabel = updated.label
        }
        Task { await loadLabels() }
    }

    private func deleteLabel(_ record: DownloadLabelRecord) {
        guard let id = record.id else { return }
        let labelName = record.label

        // 将该标签下的任务移至默认 (无标签)
        Task {
            let tasksWithLabel = await DownloadManager.shared.getAllTasks().filter { $0.label == labelName }
            await DownloadManager.shared.changeLabel(gids: tasksWithLabel.map { $0.gallery.gid }, label: nil)
            await vm.loadTasks()
        }

        try? EhDatabase.shared.deleteDownloadLabel(id: id)
        if selectedLabel == labelName { selectedLabel = nil }
        Task { await loadLabels() }
    }

    // MARK: - 批量操作

    private func batchPause() {
        Task {
            for gid in selectedGids {
                await DownloadManager.shared.pauseDownload(gid: gid)
            }
            await vm.loadTasks()
            exitSelectMode()
        }
    }

    private func batchResume() {
        Task {
            for gid in selectedGids {
                await DownloadManager.shared.resumeDownload(gid: gid)
            }
            await vm.loadTasks()
            exitSelectMode()
        }
    }

    private func batchDelete(withFiles: Bool) {
        Task {
            for gid in selectedGids {
                await DownloadManager.shared.deleteDownload(gid: gid, deleteFiles: withFiles)
            }
            await vm.loadTasks()
            exitSelectMode()
        }
    }

    private func batchChangeLabel(_ label: String?) {
        Task {
            await DownloadManager.shared.changeLabel(gids: Array(selectedGids), label: label)
            await vm.loadTasks()
            exitSelectMode()
        }
    }
}

// MARK: - 磁盘元数据（大小、画质、完整性）

nonisolated struct DownloadDiskStats: Sendable, Equatable {
    let fileSize: Int64
    let pageFileCount: Int
    let directoryExists: Bool
    let sampleMaxPixelDimension: Int?
}

// MARK: - Download Task Row

struct DownloadTaskRow: View {
    let task: DownloadTask
    let diskStats: DownloadDiskStats?
    var showsInlineControl = true
    var isSelectMode = false
    var onOpen: (() -> Void)?
    var onShareZip: (() -> Void)? = nil
    let onPause: () -> Void
    let onResume: () -> Void
    let onRequestDelete: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            // 封面
            coverThumbnail

            VStack(alignment: .leading, spacing: 6) {
                // 标题
                Text(task.gallery.bestTitle)
                    .font(.subheadline)
                    .lineLimit(2)

                // 状态 + 画质 + 完整性标签
                HStack(spacing: 6) {
                    statusIcon
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(task.state == DownloadManager.stateFailed ? .red : .secondary)

                    metadataPill(text: qualityBadge.text, tint: qualityBadge.tint)

                    if let integrity = integrityBadge {
                        metadataPill(text: integrity.text, icon: integrity.icon, tint: integrity.tint)
                    }

                    Spacer(minLength: 4)

                    Text(summaryText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                // 进度条 + 页数详情（下载中、等待中、已暂停、失败均展示进度）
                if task.state != DownloadManager.stateFinish {
                    VStack(spacing: 2) {
                        ProgressView(value: progress)
                            .tint(progressTint)
                        HStack {
                            Text("\(effectiveDownloadedPages)/\(task.gallery.pages)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            Spacer()
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
            }

            if showsInlineControl, !isSelectMode, task.state != DownloadManager.stateFinish {
                if task.state == DownloadManager.stateFailed {
                    Button {
                        onResume()
                    } label: {
                        Label("重试", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 34)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                    .adaptiveGlassSurface(in: Capsule(), interactive: true, tint: .red.opacity(0.14))
                    .help(AppLocalization.localized("重试下载"))
                    .accessibilityLabel(AppLocalization.localized("重试下载"))
                } else {
                    let controlSize: CGFloat = {
                        #if os(iOS)
                        44
                        #else
                        34
                        #endif
                    }()
                    Button {
                        isActive ? onPause() : onResume()
                    } label: {
                        Image(systemName: isActive ? "pause.fill" : "play.fill")
                            .font(.callout.weight(.semibold))
                            .frame(width: controlSize, height: controlSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(isActive ? .orange : .green)
                    .adaptiveGlassSurface(in: Circle(), interactive: true)
                    .help(AppLocalization.localized(isActive ? "暂停" : "开始"))
                    .accessibilityLabel(AppLocalization.localized(isActive ? "暂停下载" : "开始下载"))
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if !isSelectMode { onOpen?() }
        }
        .contextMenu {
            if !isSelectMode {
                // 暂停/恢复/重试
                if task.state == DownloadManager.stateDownload || task.state == DownloadManager.stateWait {
                    Button {
                        onPause()
                    } label: {
                        Label("暂停", systemImage: "pause")
                    }
                } else if task.state == DownloadManager.stateFailed {
                    Button {
                        onResume()
                    } label: {
                        Label("重试", systemImage: "arrow.clockwise")
                    }
                } else if task.state != DownloadManager.stateFinish {
                    Button {
                        onResume()
                    } label: {
                        Label("继续", systemImage: "play")
                    }
                }

                if task.state == DownloadManager.stateFinish, let onShareZip {
                    Button {
                        onShareZip()
                    } label: {
                        Label("隔空投送 / 分享 ZIP", systemImage: "square.and.arrow.up")
                    }
                }

                Divider()

                // 删除
                Button(role: .destructive) {
                    onRequestDelete()
                } label: {
                    Label("删除", systemImage: "trash")
                }

                #if os(macOS)
                // Mac: 在 Finder 中显示 (Fix A-3: 使用统一路径算法)
                if task.state == DownloadManager.stateFinish {
                    Button {
                        let dir = DownloadManager.shared.galleryDirectory(gid: task.gallery.gid, title: task.gallery.bestTitle)
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: dir.path)
                    } label: {
                        Label("在 Finder 中显示", systemImage: "folder")
                    }
                }
                #endif
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !isSelectMode {
                Button(role: .destructive) {
                    onRequestDelete()
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        }
        .swipeActions(edge: .leading) {
            if !isSelectMode {
                if task.state == DownloadManager.stateDownload || task.state == DownloadManager.stateWait {
                    Button {
                        onPause()
                    } label: {
                        Label("暂停", systemImage: "pause")
                    }
                    .tint(.orange)
                } else if task.state == DownloadManager.stateFailed {
                    Button {
                        onResume()
                    } label: {
                        Label("重试", systemImage: "arrow.clockwise")
                    }
                    .tint(.red)
                } else if task.state != DownloadManager.stateFinish {
                    Button {
                        onResume()
                    } label: {
                        Label("继续", systemImage: "play")
                    }
                    .tint(.green)
                }
            }
        }
    }

    private func metadataPill(text: String, icon: String? = nil, tint: Color) -> some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .semibold))
            }
            Text(text)
                .font(.caption2.weight(.medium))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(tint.opacity(0.12), in: Capsule())
        .lineLimit(1)
    }

    @ViewBuilder
    private var coverThumbnail: some View {
        let thumbnail = CachedAsyncImage(url: ThumbnailURLResolver.url(
            for: task.gallery.thumb,
            fixLegacy: AppSettings.shared.fixThumbUrl,
            site: AppSettings.shared.gallerySite
        )) { img in
            img.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            Color(.tertiarySystemFill)
        }
        .frame(width: 52, height: 72)
        .clipShape(RoundedRectangle(cornerRadius: 4))

        if !isSelectMode, task.state == DownloadManager.stateFinish {
            thumbnail.draggable(
                TransferableGalleryArchive(
                    gid: task.gallery.gid,
                    title: task.gallery.bestTitle,
                    directory: DownloadManager.shared.galleryDirectory(
                        gid: task.gallery.gid,
                        title: task.gallery.bestTitle
                    )
                )
            )
        } else {
            thumbnail
        }
    }

    private var isActive: Bool {
        task.state == DownloadManager.stateDownload || task.state == DownloadManager.stateWait
    }

    private var statusIcon: some View {
        Group {
            switch task.state {
            case DownloadManager.stateDownload:
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(.blue)
            case DownloadManager.stateWait:
                Image(systemName: "clock.fill")
                    .foregroundStyle(.orange)
            case DownloadManager.stateFinish:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case DownloadManager.stateFailed:
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.red)
            default:
                Image(systemName: "pause.circle.fill")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }

    private var statusText: String {
        switch task.state {
        case DownloadManager.stateDownload: return AppLocalization.localized("下载中")
        case DownloadManager.stateWait: return AppLocalization.localized("等待中")
        case DownloadManager.stateFinish: return AppLocalization.localized("已完成")
        case DownloadManager.stateFailed: return AppLocalization.localized("失败")
        default: return AppLocalization.localized("已暂停")
        }
    }

    private var effectiveDownloadedPages: Int {
        let diskPages = diskStats?.pageFileCount ?? 0
        let reported = max(task.downloadedPages, diskPages)
        return task.gallery.pages > 0 ? min(reported, task.gallery.pages) : reported
    }

    private var progress: Double {
        guard task.gallery.pages > 0 else { return 0 }
        return min(1.0, max(0.0, Double(effectiveDownloadedPages) / Double(task.gallery.pages)))
    }

    private var progressTint: Color {
        switch task.state {
        case DownloadManager.stateFailed: return .red
        case DownloadManager.stateNone: return .secondary
        default: return .accentColor
        }
    }

    private var qualityBadge: (text: String, tint: Color) {
        if task.gallery.gid < 0 {
            return (AppLocalization.localized("本地导入"), .teal)
        }
        if let maxDim = diskStats?.sampleMaxPixelDimension {
            if maxDim >= 2400 {
                return (AppLocalization.localized("原图"), .indigo)
            } else if maxDim >= 1280 {
                return (AppLocalization.localized("高清"), .blue)
            } else {
                return (AppLocalization.localized("标准"), .secondary)
            }
        }
        if AppSettings.shared.downloadOriginImage {
            return (AppLocalization.localized("原图"), .indigo)
        }
        return (AppLocalization.localized("标准"), .secondary)
    }

    private var integrityBadge: (text: String, icon: String, tint: Color)? {
        guard let stats = diskStats else {
            return task.state == DownloadManager.stateFinish
                ? (AppLocalization.localized("校验中"), "ellipsis.circle", .secondary)
                : nil
        }

        if task.state == DownloadManager.stateFinish {
            if !stats.directoryExists || stats.pageFileCount == 0 {
                return (AppLocalization.localized("文件缺失"), "exclamationmark.triangle.fill", .red)
            }
            if task.gallery.pages > 0 && stats.pageFileCount < task.gallery.pages {
                let missing = task.gallery.pages - stats.pageFileCount
                return (AppLocalization.format("缺 %lld 页", missing), "exclamationmark.triangle.fill", .orange)
            }
            return (AppLocalization.localized("完整"), "checkmark.seal.fill", .green)
        }

        if stats.pageFileCount > 0 && task.gallery.pages > 0 {
            return (AppLocalization.format("已存 %lld/%lld", stats.pageFileCount, task.gallery.pages), "doc.on.doc", .secondary)
        }
        return nil
    }

    private var summaryText: String {
        guard let fileSize = diskStats?.fileSize else {
            return AppLocalization.format("%lld 页", task.gallery.pages)
        }
        return AppLocalization.format(
            "%lld 页 · %@",
            task.gallery.pages,
            fileSize.formatted(.byteCount(style: .file).locale(AppLocalization.locale))
        )
    }
}

// MARK: - 清理预览状态模型

struct DownloadCleanupPreview: Identifiable {
    enum Mode {
        case finished(gids: [Int64])
        case redundancy(targets: [(dir: URL, gid: Int64, token: String)])
    }

    let id = UUID()
    let title: String
    let notice: String
    let confirmLabel: String
    let items: [DownloadCleanupPreviewItem]
    let totalBytes: Int64
    let mode: Mode
}

// MARK: - ViewModel

@MainActor
@Observable
class DownloadsViewModel {
    var tasks: [DownloadTask] = []
    /// 从磁盘异步计算的实际文件大小、已存页数与样本画质。不参与每秒任务状态轮询。
    var diskStats: [Int64: DownloadDiskStats] = [:]
    /// 当前实时下载速度（字节/秒）
    var currentSpeedBytesPerSecond: Int64 = 0
    /// 清理前预览弹窗数据
    var cleanupPreview: DownloadCleanupPreview?
    var isPreparingCleanup = false
    var isExecutingCleanup = false
    var cleanupResultMessage: String?

    /// 有活跃下载时运行的可取消进度刷新任务。
    private var refreshTask: Task<Void, Never>?
    private var diskStatsTask: Task<Void, Never>?
    private var refreshTick = 0

    private(set) var isReordering = false

    var hasActiveDownload: Bool {
        tasks.contains { $0.state == DownloadManager.stateDownload }
    }

    var remainingTaskCount: Int {
        tasks.filter {
            $0.state == DownloadManager.stateDownload || $0.state == DownloadManager.stateWait
        }.count
    }

    var totalStorageBytes: Int64 {
        diskStats.values.reduce(0) { $0 + $1.fileSize }
    }

    var formattedSpeed: String {
        if currentSpeedBytesPerSecond > 0 {
            let formatted = currentSpeedBytesPerSecond.formatted(.byteCount(style: .file).locale(AppLocalization.locale))
            return "\(formatted)/s"
        }
        return AppLocalization.localized(hasActiveDownload ? "准备中…" : "空闲")
    }

    var formattedTotalStorage: String {
        if !tasks.isEmpty && diskStats.isEmpty {
            return AppLocalization.localized("计算中…")
        }
        return totalStorageBytes.formatted(.byteCount(style: .file).locale(AppLocalization.locale))
    }

    func reorder(moving ids: [Int64], before destination: Int64?) async {
        guard !isReordering else { return }
        isReordering = true
        defer { isReordering = false }
        do {
            try await DownloadManager.shared.reorderDownloads(moving: ids, before: destination)
            await loadTasks()
        } catch { ErrorHandler.shared.handle(error, context: "ReorderDownloads") }
    }

    func loadTasks() async {
        let latestTasks = await DownloadManager.shared.getAllTasks()
        currentSpeedBytesPerSecond = await DownloadManager.shared.currentDownloadSpeed()
        apply(latestTasks)
        refreshDiskStats(for: latestTasks, includeActive: true)
        updateRefreshTimer()
    }

    /// 检查是否有活跃下载，有则启动定时刷新
    private func updateRefreshTimer() {
        let hasActive = tasks.contains(where: {
            $0.state == DownloadManager.stateDownload || $0.state == DownloadManager.stateWait
        })

        if hasActive && refreshTask == nil {
            refreshTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(1))
                    } catch {
                        return
                    }
                    guard let self else { return }
                    let latestTasks = await DownloadManager.shared.getAllTasks()
                    self.currentSpeedBytesPerSecond = await DownloadManager.shared.currentDownloadSpeed()
                    self.apply(latestTasks)
                    self.refreshTick += 1
                    if self.refreshTick.isMultiple(of: 3) {
                        self.refreshDiskStats(for: latestTasks, includeActive: true)
                    }
                    let stillActive = latestTasks.contains {
                        $0.state == DownloadManager.stateDownload || $0.state == DownloadManager.stateWait
                    }
                    if !stillActive {
                        self.currentSpeedBytesPerSecond = 0
                        self.refreshTask = nil
                        return
                    }
                }
            }
        } else if !hasActive {
            currentSpeedBytesPerSecond = 0
            stopRefreshing()
        }
    }

    func stopRefreshing() {
        refreshTask?.cancel()
        refreshTask = nil
        diskStatsTask?.cancel()
        diskStatsTask = nil
    }

    func pauseTask(gid: Int64) {
        Task {
            await DownloadManager.shared.pauseDownload(gid: gid)
            await loadTasks()
        }
    }

    func resumeTask(gid: Int64) {
        Task {
            await DownloadManager.shared.resumeDownload(gid: gid)
            await loadTasks()
        }
    }

    func deleteTask(gid: Int64, withFiles: Bool = false) {
        Task {
            await DownloadManager.shared.deleteDownload(gid: gid, deleteFiles: withFiles)
            await loadTasks()
        }
    }

    func pauseAll() {
        Task {
            for task in tasks where task.state == DownloadManager.stateDownload || task.state == DownloadManager.stateWait {
                await DownloadManager.shared.pauseDownload(gid: task.gallery.gid)
            }
            await loadTasks()
        }
    }

    func resumeAll() {
        Task {
            for task in tasks where task.state == DownloadManager.stateNone || task.state == DownloadManager.stateFailed {
                await DownloadManager.shared.resumeDownload(gid: task.gallery.gid)
            }
            await loadTasks()
        }
    }

    /// 清理已完成任务前先扫描文件列表与预计释放空间
    func prepareFinishedCleanup() {
        guard !isPreparingCleanup, !isExecutingCleanup else { return }
        let finished = tasks.filter { $0.state == DownloadManager.stateFinish }
        guard !finished.isEmpty else {
            cleanupResultMessage = AppLocalization.localized("没有已完成的下载项目")
            return
        }

        isPreparingCleanup = true
        let baseDirectory = DownloadManager.shared.downloadDirectory
        let inputs = finished.map {
            DiskStatInput(gid: $0.gallery.gid, title: $0.gallery.bestTitle, totalPages: $0.gallery.pages)
        }
        let cachedStats = diskStats

        Task {
            let measured = await Task.detached(priority: .utility) {
                var results: [Int64: DownloadDiskStats] = cachedStats
                let missing = inputs.filter { results[$0.gid] == nil }
                if !missing.isEmpty {
                    let newlyMeasured = Self.measureDiskStats(missing, in: baseDirectory)
                    results.merge(newlyMeasured, uniquingKeysWith: { _, latest in latest })
                }
                return results
            }.value

            self.diskStats.merge(measured, uniquingKeysWith: { _, latest in latest })
            let items: [DownloadCleanupPreviewItem] = finished.map { task in
                let stat = measured[task.gallery.gid]
                let size = stat?.fileSize ?? 0
                let pages = stat?.pageFileCount ?? task.gallery.pages
                return DownloadCleanupPreviewItem(
                    id: "finished-\(task.gallery.gid)",
                    title: task.gallery.bestTitle,
                    subtitle: AppLocalization.format("%lld 个图片文件", pages),
                    sizeBytes: size
                )
            }
            let totalBytes = items.reduce(0) { $0 + $1.sizeBytes }
            self.cleanupPreview = DownloadCleanupPreview(
                title: AppLocalization.localized("清空已完成"),
                notice: AppLocalization.localized("将删除以下已完成下载的记录及已下载图片文件，请确认后继续。"),
                confirmLabel: AppLocalization.localized("确认清空"),
                items: items,
                totalBytes: totalBytes,
                mode: .finished(gids: finished.map { $0.gallery.gid })
            )
            self.isPreparingCleanup = false
        }
    }

    /// 清理冗余文件前先扫描孤立目录列表与预计释放空间
    func prepareRedundancyCleanup() {
        guard !isPreparingCleanup, !isExecutingCleanup else { return }
        guard !EhDatabase.shared.isDegraded, !EhDatabase.shared.rebuiltAfterQuarantine else {
            cleanupResultMessage = AppLocalization.localized("本地数据库需要恢复，已暂停冗余清理以保护下载文件")
            return
        }

        isPreparingCleanup = true
        let downloadDir = DownloadManager.shared.downloadDirectory

        enum ScanOutcome: Sendable {
            case success(
                targets: [(dir: URL, gid: Int64, token: String)],
                items: [DownloadCleanupPreviewItem],
                totalBytes: Int64
            )
            case failure(String)
        }

        Task {
            let outcome: ScanOutcome = await Task.detached(priority: .utility) {
                let fm = FileManager.default
                guard let contents = try? fm.contentsOfDirectory(
                    at: downloadDir,
                    includingPropertiesForKeys: [.totalFileAllocatedSizeKey],
                    options: [.skipsHiddenFiles]
                ) else {
                    return .failure(AppLocalization.localized("无法读取下载目录"))
                }

                let dbGids: Set<Int64>
                do {
                    dbGids = Set(try EhDatabase.shared.getAllDownloads().map { $0.gid })
                } catch {
                    return .failure(AppLocalization.localized("数据库读取失败"))
                }

                var targets: [(dir: URL, gid: Int64, token: String)] = []
                var previewItems: [DownloadCleanupPreviewItem] = []
                var totalBytes: Int64 = 0

                for dir in contents where dir.hasDirectoryPath {
                    guard let info = DownloadManager.verifiedDownloadInfo(in: dir),
                          info.gid > 0, !dbGids.contains(info.gid),
                          let files = try? fm.contentsOfDirectory(
                              at: dir,
                              includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileSizeKey]
                          ) else { continue }

                    var dirBytes: Int64 = 0
                    var pageCount = 0
                    for file in files {
                        guard let page = SpiderInfoFile.pageIndex(of: file), page < info.pages else { continue }
                        pageCount += 1
                        let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
                        dirBytes += Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
                    }
                    targets.append((dir, info.gid, info.token))
                    previewItems.append(DownloadCleanupPreviewItem(
                        id: dir.path,
                        title: dir.lastPathComponent,
                        subtitle: AppLocalization.format("%lld 个冗余图片文件", pageCount),
                        sizeBytes: dirBytes
                    ))
                    totalBytes += dirBytes
                }

                return .success(targets: targets, items: previewItems, totalBytes: totalBytes)
            }.value

            self.isPreparingCleanup = false
            switch outcome {
            case .failure(let message):
                self.cleanupResultMessage = message
            case .success(let targets, let items, let totalBytes):
                if targets.isEmpty {
                    self.cleanupResultMessage = AppLocalization.localized("没有冗余数据")
                } else {
                    self.cleanupPreview = DownloadCleanupPreview(
                        title: AppLocalization.localized("清理冗余文件"),
                        notice: AppLocalization.localized("仅清除经校验的下载页和下载标记，将保留本地导入作品及其他文件。"),
                        confirmLabel: AppLocalization.localized("确认清理"),
                        items: items,
                        totalBytes: totalBytes,
                        mode: .redundancy(targets: targets)
                    )
                }
            }
        }
    }

    func confirmCleanup() {
        guard let preview = cleanupPreview, !isExecutingCleanup else { return }
        isExecutingCleanup = true

        Task {
            switch preview.mode {
            case .finished(let gids):
                for gid in gids {
                    await DownloadManager.shared.deleteDownload(gid: gid, deleteFiles: true)
                }
                await loadTasks()
                self.cleanupPreview = nil
                self.isExecutingCleanup = false
                self.cleanupResultMessage = AppLocalization.format(
                    "已清理 %lld 个已完成下载，预计释放 %@",
                    gids.count,
                    preview.totalBytes.formatted(.byteCount(style: .file).locale(AppLocalization.locale))
                )
            case .redundancy(let targets):
                let deletedCount: Int? = await Task.detached(priority: .utility) {
                    guard !EhDatabase.shared.isDegraded, !EhDatabase.shared.rebuiltAfterQuarantine else { return nil }
                    var deleted = 0
                    for item in targets {
                        do {
                            guard item.gid > 0, try EhDatabase.shared.getDownload(gid: item.gid) == nil else { continue }
                        } catch {
                            return nil
                        }
                        if DownloadManager.removeOwnedPages(in: item.dir, gid: item.gid, token: item.token) {
                            deleted += 1
                        }
                    }
                    return deleted
                }.value

                await loadTasks()
                self.cleanupPreview = nil
                self.isExecutingCleanup = false
                if let deletedCount {
                    self.cleanupResultMessage = AppLocalization.format(
                        "已清理 %lld 个冗余目录，释放 %@",
                        deletedCount,
                        preview.totalBytes.formatted(.byteCount(style: .file).locale(AppLocalization.locale))
                    )
                } else {
                    self.cleanupResultMessage = AppLocalization.localized("清除失败")
                }
            }
        }
    }

    func cancelCleanup() {
        guard !isExecutingCleanup else { return }
        cleanupPreview = nil
    }

    /// 只有展示相关字段发生变化时才替换数组，避免相同的一秒轮询结果
    /// 触发整个 List 重新求值和图片视图更新。
    private func apply(_ latestTasks: [DownloadTask]) {
        let hasSamePresentation = tasks.count == latestTasks.count
            && zip(tasks, latestTasks).allSatisfy { old, new in
                old.gallery.gid == new.gallery.gid
                    && old.gallery.bestTitle == new.gallery.bestTitle
                    && old.gallery.pages == new.gallery.pages
                    && old.state == new.state
                    && old.downloadedPages == new.downloadedPages
                    && old.label == new.label
            }

        if !hasSamePresentation {
            tasks = latestTasks
        }

        let liveGIDs = Set(latestTasks.map { $0.gallery.gid })
        if diskStats.keys.contains(where: { !liveGIDs.contains($0) }) {
            diskStats = diskStats.filter { liveGIDs.contains($0.key) }
        }
    }

    private func refreshDiskStats(for tasks: [DownloadTask], includeActive: Bool) {
        guard diskStatsTask == nil else { return }
        let baseDirectory = DownloadManager.shared.downloadDirectory
        let inputs = tasks.compactMap { task -> DiskStatInput? in
            let isActive = task.state == DownloadManager.stateDownload
                || task.state == DownloadManager.stateWait
            guard diskStats[task.gallery.gid] == nil || (includeActive && isActive) else {
                return nil
            }
            return DiskStatInput(
                gid: task.gallery.gid,
                title: task.gallery.bestTitle,
                totalPages: task.gallery.pages
            )
        }
        guard !inputs.isEmpty else { return }

        diskStatsTask = Task { [weak self] in
            let measured = await Task.detached(priority: .utility) {
                Self.measureDiskStats(inputs, in: baseDirectory)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.diskStats.merge(measured, uniquingKeysWith: { _, latest in latest })
            self.diskStatsTask = nil
        }
    }

    nonisolated private static func measureDiskStats(_ inputs: [DiskStatInput], in base: URL) -> [Int64: DownloadDiskStats] {
        let fileManager = FileManager.default
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey
        ]
        var result: [Int64: DownloadDiskStats] = [:]
        result.reserveCapacity(inputs.count)

        for input in inputs {
            let dir = SpiderDen.getGalleryDownloadDir(gid: input.gid, title: input.title, baseDirectory: base)
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
                result[input.gid] = DownloadDiskStats(
                    fileSize: 0,
                    pageFileCount: 0,
                    directoryExists: false,
                    sampleMaxPixelDimension: nil
                )
                continue
            }

            guard let contents = try? fileManager.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: Array(resourceKeys),
                options: [.skipsHiddenFiles]
            ) else {
                result[input.gid] = DownloadDiskStats(
                    fileSize: 0,
                    pageFileCount: 0,
                    directoryExists: true,
                    sampleMaxPixelDimension: nil
                )
                continue
            }

            var total: Int64 = 0
            var pageIndices = Set<Int>()
            var sampleImageURL: URL?

            for fileURL in contents {
                guard let values = try? fileURL.resourceValues(forKeys: resourceKeys),
                      values.isRegularFile == true else { continue }
                total += Int64(values.fileSize ?? 0)
                if let pageIndex = SpiderInfoFile.pageIndex(of: fileURL),
                   input.totalPages <= 0 || pageIndex < input.totalPages {
                    pageIndices.insert(pageIndex)
                    if sampleImageURL == nil {
                        sampleImageURL = fileURL
                    }
                }
            }

            let maxDim = sampleImageURL.flatMap { readImageMaxPixelDimension(at: $0) }
            result[input.gid] = DownloadDiskStats(
                fileSize: total,
                pageFileCount: pageIndices.count,
                directoryExists: true,
                sampleMaxPixelDimension: maxDim
            )
        }
        return result
    }

    /// 仅读取图片文件头元数据获取最大边像素，不解码像素缓冲。
    nonisolated private static func readImageMaxPixelDimension(at url: URL) -> Int? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let maxDim = max(width, height)
        return maxDim > 0 ? maxDim : nil
    }

    private nonisolated struct DiskStatInput: Sendable {
        let gid: Int64
        let title: String
        let totalPages: Int
    }
}

private extension View {
    @ViewBuilder
    func adaptiveDownloadReorderContainer(
        isEnabled: Bool,
        onReorder: @escaping @MainActor ([Int64], Int64?) -> Void
    ) -> some View {
        if #available(iOS 27.0, macOS 27.0, *) {
            self.reorderContainer(for: DownloadTask.self, itemID: \.gallery.gid, isEnabled: isEnabled) { difference in
                let before: Int64?
                switch difference.destination.position {
                case .before(let id): before = id
                case .end: before = nil
                }
                onReorder(difference.sources, before)
            }
        } else {
            self
        }
    }
}

#Preview {
    DownloadsView()
}
