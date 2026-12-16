//
//  SettingsView.swift
//  ehviewer apple
//
//  设置视图
//

import SwiftUI
import EhSettings
import EhAPI
import EhCookie
import EhDownload
import EhDatabase
import EhSpider
import UniformTypeIdentifiers
#if os(iOS)
import AppIntents
#endif
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct SettingsView: View {
    @State private var vm = SettingsViewModel()
    @Environment(AppState.self) private var appState: AppState?
    @State private var standaloneLoginState = AppState()
    @State private var signOut = AccountSignOut.shared
    @State private var iCloudSync = ICloudSyncManager.shared
    @State private var showICloudFolderPicker = false
    @State private var settingsRevision = 0
    @State private var newBlockedTag = ""
    @State private var informationSheet: InformationSheet?
    @State private var showGalleryUpdates = false
    @State private var showImageQuota = false
    @AppStorage("reader_adaptive_double_page") private var readerAdaptiveDoublePage = true
    @AppStorage("reader_filter_preset") private var readerFilterPresetRaw = ReaderFilterPreset.none.rawValue
    @AppStorage("reader_filter_intensity") private var readerFilterIntensity = 0.65
    @AppStorage("reader_filter_contrast") private var readerFilterContrast = 1.0
    @Environment(\.openURL) private var openURL

    private enum InformationSheet: String, Identifiable {
        case about, licenses
        var id: String { rawValue }
    }

    /// 被推入父导航栈时，不创建自己的 NavigationStack，避免嵌套
    private var isPushed: Bool = false

    init(isPushed: Bool = false) {
        self.isPushed = isPushed
    }

    /// AppSettings 中仍由 UserDefaults 承载的值需要显式触发一次视图刷新，
    /// 否则 macOS 的 Toggle/Picker 会在写入后继续显示旧快照。
    private func settingBinding<Value>(
        _ keyPath: ReferenceWritableKeyPath<AppSettings, Value>
    ) -> Binding<Value> {
        Binding(
            get: {
                _ = settingsRevision
                return AppSettings.shared[keyPath: keyPath]
            },
            set: { newValue in
                AppSettings.shared[keyPath: keyPath] = newValue
                settingsRevision &+= 1
            }
        )
    }

    var body: some View {
        if isPushed {
            settingsInnerContent
        } else {
            NavigationStack {
                settingsInnerContent
            }
        }
    }

    private var settingsInnerContent: some View {
        Group {
            #if os(macOS)
            // macOS Form 会把全部子项的理想高度反馈给 Settings 窗口，
            // 使窗口被内容撑大。List 提供有界视口和原生滚动。
            List {
                settingsSections
            }
            .listStyle(.inset)
            #else
            Form {
                settingsSections
            }
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("设置")
        .sheet(isPresented: $showGalleryUpdates) { GalleryUpdatesView() }
        .sheet(isPresented: $showImageQuota) { ImageQuotaView() }
        .sheet(item: $informationSheet) { destination in
            NavigationStack {
                Group {
                    switch destination {
                    case .about: aboutDetailView
                    case .licenses: licensesView
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { informationSheet = nil }
                            .adaptiveGlassButton(prominent: true)
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 460, idealWidth: 560, minHeight: 400, idealHeight: 560)
            #else
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            #endif
        }
        .onChange(of: vm.showLogin) { _, isPresented in
            if !isPresented { vm.checkLoginState() }
        }
        .centeredSecondaryNavigationTitle()
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    @ViewBuilder
    private var settingsSections: some View {
            accountSection
            iCloudSyncSection
            siteSection
            filterSection
            displaySection
            favoritesSection
            networkSection
            readingSection
            downloadSection
            cacheSection
            advancedSection
            #if os(iOS)
            shortcutsSection
            #endif
            aboutSection
    }

    // MARK: - Account

    private var accountSection: some View {
        Section("账号") {
            Button("图片配额", systemImage: "gauge.with.dots.needle.50percent") {
                showImageQuota = true
            }
            if vm.isLoggedIn {
                HStack {
                    Image(systemName: "person.circle.fill")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        if let name = vm.displayName, !name.isEmpty {
                            Text(name)
                                .font(.subheadline.bold())
                        } else {
                            Text("已登录（用户名不可用）")
                                .font(.subheadline.bold())
                        }
                        HStack(spacing: 8) {
                            if let uid = vm.userId, !uid.isEmpty {
                                Text("UID: \(uid)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Text(AppLocalization.localized(vm.hasExAccess ? "ExHentai 可用" : "仅 E-Hentai"))
                                .font(.caption)
                                .foregroundStyle(vm.hasExAccess ? Color.green : .secondary)
                        }
                    }
                }

                // 身份 Cookies (对齐 Android: identity_cookie)
                NavigationLink("身份 Cookies") {
                    identityCookiesView
                }
            }
            if signOut.isRunning {
                ProgressView("正在注销…")
            } else if vm.isLoggedIn || signOut.failure != nil {
                if let failure = signOut.failure {
                    Text(failure).foregroundStyle(.secondary)
                }
                Button("注销", role: .destructive) {
                    vm.showLogoutConfirm = true
                }
            } else {
                Button("登录") {
                    vm.showLogin = true
                }
            }
        }
        .confirmationDialog("确认注销？", isPresented: $vm.showLogoutConfirm, titleVisibility: .visible) {
            Button("注销", role: .destructive) {
                Task { await signOut.run() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AccountSignOut.didSignOut)) { _ in
            vm.checkLoginState()
            vm.gallerySite = EhSite.eHentai.rawValue
            standaloneLoginState.isSignedIn = false
        }
        .sheet(isPresented: $vm.showLogin) {
            LoginView()
                .environment(appState ?? standaloneLoginState)
        }
    }

    // MARK: - iCloud Sync

    private var iCloudSyncSection: some View {
        Section {
            Toggle(isOn: $iCloudSync.isEnabled) {
                Label("iCloud 云盘同步", systemImage: "icloud")
            }

            if iCloudSync.isEnabled {
                HStack {
                    Text("同步文件夹")
                    Spacer()
                    Text(iCloudSync.syncFolderName ?? AppLocalization.localized("未选择"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Button(iCloudSync.hasSyncFolder ? "更改…" : "选择…") {
                        showICloudFolderPicker = true
                    }
                    #if os(macOS)
                    .buttonStyle(.link)
                    #else
                    .buttonStyle(.borderless)
                    #endif
                    .fileImporter(
                        isPresented: $showICloudFolderPicker,
                        allowedContentTypes: [.folder],
                        allowsMultipleSelection: false
                    ) { result in
                        if case .success(let urls) = result, let url = urls.first {
                            iCloudSync.setSyncFolder(url)
                        }
                    }
                }

                HStack {
                    Text("同步状态")
                    Spacer()
                    if iCloudSync.isSyncing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(iCloudSync.statusText)
                            .font(.caption)
                            .foregroundStyle(iCloudStatusColor)
                            .multilineTextAlignment(.trailing)
                    }
                }

                if let summary = iCloudSync.lastSummary, !summary.isEmpty {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle("偏好设置与屏蔽标签", isOn: $iCloudSync.syncSettings)
                Toggle("阅读历史与阅读进度", isOn: $iCloudSync.syncHistoryAndProgress)
                Toggle("本地收藏与稍后再看", isOn: $iCloudSync.syncFavoritesAndWatchLater)
                Toggle("快捷搜索、书签与过滤器", isOn: $iCloudSync.syncQuickSearchesAndFilters)

                Button {
                    Task { await iCloudSync.syncNow() }
                } label: {
                    Label("立即同步", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(iCloudSync.isSyncing || !iCloudSync.hasSyncFolder)

                if iCloudSync.hasSyncFolder {
                    Button("解除同步文件夹", role: .destructive) {
                        iCloudSync.clearSyncFolder()
                    }
                }
            }
        } header: {
            Text("iCloud")
        } footer: {
            Text("无需付费开发者 iCloud 权限：在 iPhone、iPad 与 Mac 上选择 iCloud 云盘中的同一个文件夹即可自动同步设置与本地记录；登录 Cookie 与离线下载图片仅保存在本机。")
        }
    }

    private var iCloudStatusColor: Color {
        switch iCloudSync.status {
        case .succeeded: return .green
        case .needsFolder, .failed: return .orange
        case .idle, .syncing: return .secondary
        }
    }

    // MARK: - Site

    private var siteSection: some View {
        Section("站点") {
            Picker("默认站点", selection: $vm.gallerySite) {
                Text("E-Hentai").tag(0)
                Text("ExHentai").tag(1)
            }

            // EH 站点设置 (对齐 Android: u_config)
            Button {
                let site = AppSettings.shared.gallerySite
                let url = site == .exHentai
                    ? "https://exhentai.org/uconfig.php"
                    : "https://e-hentai.org/uconfig.php"
                openURL(URL(string: url)!)
            } label: {
                HStack {
                    Text("EH 站点设置")
                    Spacer()
                    Image(systemName: "arrow.up.right.square")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                Task { await vm.syncHiddenTags() }
            } label: {
                HStack {
                    Text("从“我的标签”同步屏蔽项")
                    Spacer()
                    if vm.isSyncingHiddenTags {
                        ProgressView().controlSize(.small)
                    } else if let result = vm.hiddenTagSyncResult {
                        Text(result)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(!vm.isLoggedIn || vm.isSyncingHiddenTags)

            // 我的标签 (对齐 Android: my_tags)
            Button {
                let site = AppSettings.shared.gallerySite
                let url = site == .exHentai
                    ? "https://exhentai.org/mytags"
                    : "https://e-hentai.org/mytags"
                openURL(URL(string: url)!)
            } label: {
                HStack {
                    Text("我的标签")
                    Spacer()
                    Image(systemName: "arrow.up.right.square")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Picker("列表模式", selection: $vm.listMode) {
                Text("列表").tag(0)
                Text("瀑布流").tag(1)
            }

            Toggle("显示日文标题", isOn: settingBinding(\.showJpnTitle))

            // 标签翻译设置
            Toggle("显示标签翻译", isOn: settingBinding(\.showTagTranslations))
            
            if AppSettings.shared.showTagTranslations {
                HStack {
                    Text("标签数据库")
                    Spacer()
                    if vm.isUpdatingTagDb {
                        ProgressView()
                            .scaleEffect(0.8)
                    } else {
                        Text(vm.tagDbStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                
                Button {
                    Task { await vm.updateTagDatabase() }
                } label: {
                    HStack {
                        Text("更新标签翻译数据库")
                        Spacer()
                        if vm.tagDbUpdateSuccess {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                }
                .disabled(vm.isUpdatingTagDb)

                // 标签翻译来源标注 (对齐 Android: tag_translations_source)
                Button {
                    openURL(URL(string: "https://github.com/EhTagTranslation")!)
                } label: {
                    HStack {
                        Text("补充翻译（由 EhTagTranslator 提供）")
                        Spacer()
                        Image(systemName: "arrow.up.right.square")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            NavigationLink {
                blockedTagsView
            } label: {
                HStack {
                    Text("已屏蔽标签")
                    Spacer()
                    Text("\(AppSettings.shared.blockedTags.count)")
                        .foregroundStyle(.secondary)
                }
            }

        }
    }

    // MARK: - Filter / Search (对齐 Android: 默认分类/排除标签命名空间/排除语言)
    private var filterSection: some View {
        Section("搜索过滤") {
            NavigationLink("默认搜索分类") {
                defaultCategoriesView
            }
            NavigationLink("排除的标签命名空间") {
                excludedNamespacesView
            }
            NavigationLink("排除的语言") {
                excludedLanguagesView
            }
        }
    }

    // MARK: - Network

    private var networkSection: some View {
        Section("网络") {
            Text("网络请求遵循 \(currentPlatformDescription) 的系统 DNS、代理与 VPN 设置。连接失败时会自动尝试内置地址回退。")
                .font(.caption)
                .foregroundStyle(.secondary)
            
            // 网络诊断按钮
            Button {
                vm.runNetworkDiagnostics()
            } label: {
                HStack {
                    Text("网络诊断")
                    Spacer()
                    if vm.isDiagnosing {
                        ProgressView()
                            .scaleEffect(0.8)
                    } else if !vm.diagnosisResult.isEmpty {
                        Image(systemName: vm.diagnosisSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(vm.diagnosisSuccess ? .green : .orange)
                    }
                }
            }
            .disabled(vm.isDiagnosing)
            
            if !vm.diagnosisResult.isEmpty {
                Text(vm.diagnosisResult)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Display (对齐 Android Settings: 外观)

    private var displaySection: some View {
        Section("外观") {
            Picker("界面语言", selection: settingBinding(\.appLanguage)) {
                Text("跟随系统").tag(AppLanguage.system)
                Text("简体中文").tag(AppLanguage.simplifiedChinese)
                Text("繁體中文（台灣）").tag(AppLanguage.traditionalChineseTaiwan)
                Text("English (United States)").tag(AppLanguage.englishUnitedStates)
            }

            // 深色模式 (对齐 Android Settings.KEY_THEME)
            Picker("主题", selection: settingBinding(\.theme)) {
                Text("跟随系统").tag(0)
                Text("浅色").tag(1)
                Text("深色").tag(2)
            }

            Picker("主题色", selection: settingBinding(\.accentColor)) {
                ForEach(AppAccentColor.allCases) { accent in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(accent.previewColor)
                            .frame(width: 10, height: 10)
                        Text(accent.displayName)
                    }
                    .tag(accent)
                }
            }

            // 启动页面 (对齐 Android Settings.KEY_LAUNCH_PAGE)
            Picker("启动页面", selection: settingBinding(\.launchPage)) {
                Text("首页").tag(0)
                Text("热门").tag(1)
                Text("排行榜").tag(2)
                Text("收藏").tag(3)
                Text("下载").tag(4)
                Text("历史").tag(5)
                Text("订阅").tag(6)
            }

            Toggle("显示画廊页数", isOn: settingBinding(\.showGalleryPages))

            Toggle("显示评论区", isOn: settingBinding(\.showGalleryComment))

            Toggle("显示评分", isOn: settingBinding(\.showGalleryRating))

            Toggle("兼容旧缩略图链接", isOn: settingBinding(\.fixThumbUrl))

            // iPad 横屏与窄窗口会即时响应，无需重新启动应用。
            Picker("大屏幕浏览布局", selection: settingBinding(\.wideScreenListMode)) {
                Text("自动双栏（列表+详情）").tag(0)
                Text("始终单栏").tag(1)
            }
        }
    }

    // MARK: - Favorites (对齐 Android Settings: 收藏)

    private var favoritesSection: some View {
        Section("收藏") {
            // 默认收藏夹 (对齐 Android Settings.KEY_DEFAULT_FAV_SLOT)
            Picker("默认收藏夹", selection: settingBinding(\.defaultFavSlot)) {
                Text("每次询问").tag(-2)
                ForEach(0..<10) { slot in
                    Text(AppSettings.shared.favCatName(slot)).tag(slot)
                }
            }

            NavigationLink("收藏夹名称") {
                favCatNamesView
            }
        }
    }

    private var favCatNamesView: some View {
        List {
            ForEach(0..<10, id: \.self) { slot in
                HStack {
                    Text("收藏夹 \(slot)")
                        .foregroundStyle(.secondary)
                    Spacer()
                    TextField("名称", text: Binding(
                        get: { AppSettings.shared.favCatName(slot) },
                        set: { AppSettings.shared.setFavCatName(slot, $0) }
                    ))
                    .multilineTextAlignment(.trailing)
                }
            }
        }
        .navigationTitle("收藏夹名称")
    }

    // MARK: - Reading

    private var activeReaderFilterPreset: ReaderFilterPreset {
        ReaderFilterPreset(rawValue: readerFilterPresetRaw) ?? .none
    }

    private var readingSection: some View {
        Section("阅读") {
            Picker("阅读方向", selection: settingBinding(\.readingDirection)) {
                Text("从左到右").tag(0)
                Text("从右到左").tag(1)
                Text("从上到下").tag(2)
            }

            Picker("页面缩放", selection: settingBinding(\.pageScaling)) {
                Text("原始大小").tag(0)
                Text("适应宽度").tag(1)
                Text("适应高度").tag(2)
                Text("适应屏幕").tag(3)
                Text("固定缩放").tag(4)
            }

            Picker("双页策略", selection: $readerAdaptiveDoublePage) {
                Text("自适应（宽图优化）").tag(true)
                Text("传统并排").tag(false)
            }

            Picker("阅读背景", selection: settingBinding(\.readerBackgroundMode)) {
                ForEach(ReaderBackgroundMode.allCases, id: \.rawValue) { mode in
                    Text(mode.label).tag(mode.rawValue)
                }
            }

            Picker("阅读滤镜", selection: $readerFilterPresetRaw) {
                ForEach(ReaderFilterPreset.allCases, id: \.rawValue) { preset in
                    Label(preset.label, systemImage: preset.icon).tag(preset.rawValue)
                }
            }

            if activeReaderFilterPreset.supportsIntensity {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("滤镜强度")
                        Spacer()
                        Text("\(Int((readerFilterIntensity * 100).rounded()))%")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $readerFilterIntensity, in: 0.2...1.0, step: 0.05)
                }
            }

            if activeReaderFilterPreset != .none || abs(readerFilterContrast - 1.0) >= 0.01 {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("画面对比度")
                        Spacer()
                        Text("\(Int((readerFilterContrast * 100).rounded()))%")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $readerFilterContrast, in: 0.8...1.3, step: 0.05)
                }

                Button("恢复原图滤镜") {
                    readerFilterPresetRaw = ReaderFilterPreset.none.rawValue
                    readerFilterIntensity = 0.65
                    readerFilterContrast = 1.0
                }
            }

            Picker("起始位置", selection: settingBinding(\.startPosition)) {
                Text("左上").tag(0)
                Text("右上").tag(1)
                Text("左下").tag(2)
                Text("右下").tag(3)
                Text("居中").tag(4)
            }

            Stepper("预加载页数: \(vm.preloadImage)", value: $vm.preloadImage, in: 1...10)

            #if os(iOS)
            Toggle("显示系统状态栏", isOn: Binding(
                get: {
                    _ = settingsRevision
                    return AppSettings.shared.showClock || AppSettings.shared.showBattery
                },
                set: { value in
                    AppSettings.shared.showClock = value
                    AppSettings.shared.showBattery = value
                    settingsRevision &+= 1
                }
            ))
            #else
            Toggle("全屏阅读", isOn: settingBinding(\.readingFullscreen))
            Toggle("显示时钟", isOn: settingBinding(\.showClock))
            #endif

            Toggle("显示浮动页码", isOn: settingBinding(\.showProgress))
            Toggle("纵向页面间距", isOn: settingBinding(\.showPageInterval))

            #if os(iOS)
            Picker("屏幕旋转", selection: Binding(
                get: {
                    _ = settingsRevision
                    return AppSettings.shared.screenRotation
                },
                set: { newValue in
                    AppSettings.shared.screenRotation = newValue
                    settingsRevision &+= 1
                    applyScreenRotation(newValue)
                }
            )) {
                Text("跟随系统").tag(0)
                Text("竖屏锁定").tag(1)
                Text("横屏锁定").tag(2)
            }

            Toggle("保持屏幕常亮", isOn: settingBinding(\.keepScreenOn))

            Toggle("自定义亮度", isOn: settingBinding(\.customScreenLightness))

            if AppSettings.shared.customScreenLightness {
                Slider(value: Binding(
                    get: { Double(AppSettings.shared.screenLightness) },
                    set: { AppSettings.shared.screenLightness = Int($0) }
                ), in: 0...100, step: 1) {
                    Text("亮度: \(AppSettings.shared.screenLightness)%")
                }
            }
            #endif

            Stepper("自动翻页间隔: \(vm.autoPageInterval) 秒", value: $vm.autoPageInterval, in: 1...60)
        }
    }

    // MARK: - Download

    private var downloadSection: some View {
        Section("下载") {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                Text("下载位置")
                Spacer()
                Text(vm.downloadPath)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 300, alignment: .trailing)

                #if os(macOS)
                Button("更改…") {
                    vm.chooseDownloadPath()
                }
                .buttonStyle(.link)
                #else
                Button("更改…") {
                    vm.showDownloadDirectoryPicker = true
                }
                .buttonStyle(.borderless)
                .fileImporter(
                    isPresented: $vm.showDownloadDirectoryPicker,
                    allowedContentTypes: [.folder],
                    allowsMultipleSelection: false
                ) { result in
                    vm.handleDownloadDirectorySelection(result)
                }
                #endif
                }

                HStack {
                    Text("更改位置会先暂停下载，已有文件不会自动移动。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if vm.hasCustomDownloadPath {
                        Button("恢复默认") {
                            vm.resetDownloadPath()
                        }
                        .font(.caption)
                    }
                }
            }

            Stepper("并发线程: \(vm.multiThread)", value: $vm.multiThread, in: 1...5)

            Stepper("超时 (秒): \(vm.downloadTimeout)", value: $vm.downloadTimeout, in: 10...120, step: 10)

            // 下载延迟 (对齐 Android Settings.KEY_DOWNLOAD_DELAY)
            Stepper("下载延迟: \(vm.downloadDelay) ms", value: $vm.downloadDelay, in: 0...2000, step: 100)

            // 下载原图 (对齐 Android Settings.KEY_DOWNLOAD_ORIGIN_IMAGE)
            Toggle("下载原始图片", isOn: settingBinding(\.downloadOriginImage))

            // 恢复下载项目 (对齐 Android: restore_download_items)
            Button {
                vm.restoreDownloadItems()
            } label: {
                HStack {
                    Text("恢复下载项目")
                    Spacer()
                    if vm.isRestoring {
                        ProgressView()
                            .scaleEffect(0.8)
                    }
                }
            }
            .disabled(vm.isRestoring || vm.isCleaning)

            if let msg = vm.restoreResultMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // 清除冗余数据 (对齐 Android: clean_redundancy)
            Button {
                vm.cleanRedundancy()
            } label: {
                HStack {
                    Text("清除下载冗余数据")
                    Spacer()
                    if vm.isCleaning {
                        ProgressView()
                            .scaleEffect(0.8)
                    }
                }
            }
            .disabled(vm.isCleaning || vm.isRestoring)
            .sheet(isPresented: $vm.showCleanConfirm, onDismiss: {
                if !vm.cleanPreviewItems.isEmpty {
                    vm.cancelClean()
                }
            }) {
                DownloadCleanupPreviewSheet(
                    title: AppLocalization.localized("清理冗余文件"),
                    notice: AppLocalization.localized("仅清除下载页和下载标记，将保留本地导入作品及其他文件。"),
                    items: vm.cleanPreviewItems,
                    totalBytes: vm.cleanOrphanTotalBytes,
                    confirmLabel: AppLocalization.localized("确认清理"),
                    onConfirm: { vm.confirmCleanRedundancy() },
                    onCancel: { vm.cancelClean() }
                )
            }

            if let msg = vm.cleanResultMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Cache

    private var cacheSection: some View {
        Section("缓存") {
            Picker("缩略图缓存上限", selection: settingBinding(\.thumbnailCacheSize)) {
                Text("240 MB").tag(240)
                Text("480 MB").tag(480)
                Text("640 MB").tag(640)
                Text("960 MB").tag(960)
            }
            .onChange(of: AppSettings.shared.thumbnailCacheSize) { _, megabytes in
                URLCache.shared.diskCapacity = megabytes * 1024 * 1024 * 2 / 3
                Task { await EhAPI.shared.updateImageCacheBudget(totalMegabytes: megabytes) }
                vm.calculateCacheSize()
            }

            // 阅读缓存大小 (对齐 Android Settings.KEY_READ_CACHE_SIZE)
            Picker("阅读缓存大小", selection: settingBinding(\.readCacheSize)) {
                Text("40 MB").tag(40)
                Text("80 MB").tag(80)
                Text("120 MB").tag(120)
                Text("160 MB").tag(160)
                Text("240 MB").tag(240)
                Text("320 MB").tag(320)
                Text("480 MB").tag(480)
                Text("640 MB").tag(640)
            }
            .onChange(of: AppSettings.shared.readCacheSize) { _, megabytes in
                SpiderDen.updateReadCacheLimit(megabytes: megabytes)
                vm.calculateCacheSize()
            }

            HStack {
                Text("缓存总计")
                Spacer()
                Text(vm.diskCacheSize)
                    .foregroundStyle(.secondary)
            }

            LabeledContent("网页与元数据", value: vm.documentCacheSize)
                .foregroundStyle(.secondary)
            LabeledContent("缩略图", value: vm.thumbnailCacheSize)
                .foregroundStyle(.secondary)
            LabeledContent("阅读图片", value: vm.readerCacheSize)
                .foregroundStyle(.secondary)

            // 清除内存缓存 (对齐 Android: clear_memory_cache)
            Button("清除内存缓存") {
                vm.clearMemoryCache()
            }

            Menu("清理磁盘缓存") {
                Button("清除网页与元数据") { vm.clearDocumentCache() }
                Button("清除缩略图") { vm.clearThumbnailCache() }
                Button("清除阅读图片") { vm.clearReaderCache() }
                Divider()
                Button("清除全部磁盘缓存", role: .destructive) { vm.clearCache() }
            }
            .disabled(vm.isClearingDiskCache)
        }
    }

    // MARK: - Advanced (对齐 Android Settings: 高级)

    private var advancedSection: some View {
        Section("高级") {
            Button("检查画廊更新", systemImage: "arrow.clockwise") {
                showGalleryUpdates = true
            }
            // 历史记录容量 (对齐 Android Settings.KEY_HISTORY_INFO_SIZE)
            Stepper("历史记录上限: \(vm.historyInfoSize)", value: $vm.historyInfoSize, in: 100...2000, step: 100)

            // 导出数据 (对齐 Android: export_data)
            Button("导出数据") {
                vm.exportData()
            }
            .fileExporter(
                isPresented: $vm.showExportPicker,
                document: SettingsExportDocument(data: vm.exportDataPayload),
                contentType: .json,
                defaultFilename: "ehviewer_settings"
            ) { result in
                if case .failure(let error) = result {
                    ErrorHandler.shared.handle(error, context: "ExportSettings")
                }
            }

            // 导入数据 (对齐 Android: import_data)
            Button("导入数据") {
                vm.importData()
            }
            .fileImporter(
                isPresented: $vm.showImportPicker,
                allowedContentTypes: [.json],
                allowsMultipleSelection: false
            ) { result in
                vm.handleImport(result)
            }

            // 从 Android EhViewer SQLite 备份单向导入本地收藏与阅读历史
            Button {
                vm.showAndroidBackupPicker = true
            } label: {
                HStack {
                    Text("导入 Android EhViewer 备份 (.db)")
                    Spacer()
                    if vm.isInspectingAndroidBackup {
                        ProgressView()
                            .scaleEffect(0.8)
                    }
                }
            }
            .disabled(vm.isInspectingAndroidBackup || vm.isImportingAndroidBackup)
            .fileImporter(
                isPresented: $vm.showAndroidBackupPicker,
                allowedContentTypes: AndroidBackupImporter.supportedContentTypes,
                allowsMultipleSelection: false
            ) { result in
                vm.handleAndroidBackupSelection(result)
            }
            .sheet(item: $vm.androidBackupPreview) { preview in
                AndroidBackupPreviewSheet(
                    preview: preview,
                    isImporting: vm.isImportingAndroidBackup,
                    onConfirm: { importFavorites, importHistory in
                        vm.confirmAndroidBackupImport(
                            importFavorites: importFavorites,
                            importHistory: importHistory
                        )
                    },
                    onCancel: {
                        vm.androidBackupPreview = nil
                    }
                )
            }

            if let msg = vm.androidBackupResultMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    #if os(iOS)
    private var shortcutsSection: some View {
        Section("Siri 与快捷指令") {
            ShortcutsLink()
                .shortcutsLinkStyle(.automatic)

            Text("可从快捷指令、Siri 或 Spotlight 搜索画廊、打开常用页面并继续阅读。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
    #endif

    // MARK: - About

    private var aboutSection: some View {
        Section("关于") {
            Button {
                informationSheet = .about
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "books.vertical.fill")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 38, height: 38)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("EhViewer")
                            .font(.headline)
                        Text("版本 \(appVersion) (构建 \(appBuild))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Button("开源协议") {
                informationSheet = .licenses
            }
        }
        .sheet(isPresented: $vm.showLogExport) {
            LogExportView()
        }
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }

    private var appBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    private var currentPlatformDescription: String {
        #if os(macOS)
        "macOS"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS"
        #endif
    }

    private var aboutDetailView: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "books.vertical.fill")
                        .font(.system(size: 46, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 82, height: 82)
                        .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 22))
                    Text("EhViewer")
                        .font(.title2.bold())
                    Text("适用于 Apple 平台的原生 E-Hentai / ExHentai 阅读器")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }

            Section("版本信息") {
                LabeledContent("版本", value: appVersion)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        vm.versionTapCount += 1
                        if vm.versionTapCount >= 5 {
                            vm.versionTapCount = 0
                            vm.showLogExport = true
                        }
                    }
                LabeledContent("构建", value: appBuild)
                LabeledContent("平台", value: currentPlatformDescription)
            }

            Section("项目") {
                LabeledContent("项目名称", value: "EhViewer Apple Native")
                LabeledContent("作者与维护者", value: "kGMia")
                LabeledContent("上游作者", value: "felixchaos")
                LabeledContent("开源协议", value: "Apache-2.0")
                Button {
                    openURL(URL(string: "https://github.com/kGMia/EhViewer-Apple-native")!)
                } label: {
                    Label("源代码", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                Button {
                    openURL(URL(string: "https://github.com/kGMia/EhViewer-Apple-native/issues")!)
                } label: {
                    Label("报告问题", systemImage: "exclamationmark.bubble")
                }
                Button {
                    openURL(URL(string: "https://github.com/felixchaos/EhViewer-Apple")!)
                } label: {
                    Label("上游项目", systemImage: "arrow.triangle.branch")
                }
                Text("基于 EhViewer-Apple 持续开发，专注于 Apple 平台的原生体验。感谢上游作者与所有贡献者。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                NavigationLink {
                    licensesView
                } label: {
                    Label("开源协议与致谢", systemImage: "doc.text")
                }
            }

            Section("隐私") {
                Label("不包含广告、跨应用跟踪或第三方分析 SDK", systemImage: "hand.raised")
                Text("登录 Cookie、阅读记录、收藏与下载数据保存在设备上；网络请求会直接发送到用户选择的 E-Hentai 或 ExHentai 站点。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("关于 EhViewer")
        .centeredSecondaryNavigationTitle()
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(isPresented: $vm.showLogExport) {
            LogExportView()
        }
    }

    private var licensesView: some View {
        List {
            // 本项目
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("EhViewer-Apple")
                            .font(.headline)
                        Spacer()
                        Text("Apache-2.0")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("Copyright © 2024–2026 felixchaos and contributors")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    LabeledContent("原生分支维护", value: "kGMia")
                        .font(.caption)
                    Text(verbatim: """
Licensed under the Apache License, Version 2.0 (the "License"); \
you may not use this file except in compliance with the License. \
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software \
distributed under the License is distributed on an "AS IS" BASIS, \
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. \
See the License for the specific language governing permissions and \
limitations under the License.
""")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } header: {
                Text("本项目")
            }

            // 致谢
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("EhViewer")
                        .font(.subheadline.bold())
                    Text("原始 Android EhViewer 项目")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("EhViewer_CN_SXJ")
                        .font(.subheadline.bold())
                    Text("EhViewer 中文分支，本项目参考了其 UI 设计与功能逻辑")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("EhPanda / JHenTai")
                        .font(.subheadline.bold())
                    Text("活跃的同类开源项目，为导航、阅读与网络交互提供了参考")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("致谢")
            }

            // 第三方库
            Section {
                ForEach(licensedLibraries, id: \.name) { lib in
                    DisclosureGroup {
                        Text(lib.licenseText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                    } label: {
                        HStack {
                            Text(lib.name)
                                .font(.subheadline)
                            Spacer()
                            Text(lib.license)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("第三方开源库")
            }
        }
        .navigationTitle("开源协议")
    }

    private struct LicensedLibrary {
        let name: String
        let license: String
        let licenseText: String
    }

    private var licensedLibraries: [LicensedLibrary] {
        [
            LicensedLibrary(
                name: "GRDB.swift",
                license: "MIT",
                licenseText: """
Copyright (C) 2015-2024 Gwendal Roué

Permission is hereby granted, free of charge, to any person obtaining a copy \
of this software and associated documentation files (the "Software"), to deal \
in the Software without restriction, including without limitation the rights \
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell \
copies of the Software, and to permit persons to whom the Software is \
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all \
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR \
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, \
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE \
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER \
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, \
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE \
SOFTWARE.
"""
            ),
            LicensedLibrary(
                name: "SwiftSoup",
                license: "MIT",
                licenseText: """
Copyright (c) 2016 Nabil Chatbi

Permission is hereby granted, free of charge, to any person obtaining a copy \
of this software and associated documentation files (the "Software"), to deal \
in the Software without restriction, including without limitation the rights \
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell \
copies of the Software, and to permit persons to whom the Software is \
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all \
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR \
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, \
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE \
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER \
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, \
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE \
SOFTWARE.
"""
            ),
        ]
    }

    // MARK: - Screen Rotation Helper

    #if os(iOS)
    /// 立即应用屏幕旋转设置 (对齐 Android setRequestedOrientation)
    private func applyScreenRotation(_ mode: Int) {
        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first else { return }

        let orientations: UIInterfaceOrientationMask
        switch mode {
        case 1:
            orientations = .portrait
        case 2:
            orientations = .landscape
        default:
            orientations = .allButUpsideDown
        }

        let geometryPreferences = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: orientations)
        windowScene.requestGeometryUpdate(geometryPreferences) { error in
            debugLog("[SettingsView] 旋转更新错误: \(error.localizedDescription)")
        }
    }
    #endif

    // MARK: - Identity Cookies View (对齐 Android: IdentityCookiePreference)

    private var identityCookiesView: some View {
        List {
            let ehCookies = HTTPCookieStorage.shared.cookies(for: URL(string: "https://e-hentai.org")!) ?? []
            let exCookies = HTTPCookieStorage.shared.cookies(for: URL(string: "https://exhentai.org")!) ?? []

            Section("E-Hentai Cookies") {
                ForEach(ehCookies, id: \.name) { cookie in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(cookie.name)
                            .font(.subheadline.bold())
                        Text(cookie.value)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .contextMenu {
                        Button("复制") {
                            #if os(iOS)
                            UIPasteboard.general.string = "\(cookie.name)=\(cookie.value)"
                            #else
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("\(cookie.name)=\(cookie.value)", forType: .string)
                            #endif
                        }
                    }
                }
                if ehCookies.isEmpty {
                    Text("无 Cookie")
                        .foregroundStyle(.secondary)
                }
            }

            Section("ExHentai Cookies") {
                ForEach(exCookies, id: \.name) { cookie in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(cookie.name)
                            .font(.subheadline.bold())
                        Text(cookie.value)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .contextMenu {
                        Button("复制") {
                            #if os(iOS)
                            UIPasteboard.general.string = "\(cookie.name)=\(cookie.value)"
                            #else
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("\(cookie.name)=\(cookie.value)", forType: .string)
                            #endif
                        }
                    }
                }
                if exCookies.isEmpty {
                    Text("无 Cookie")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("身份 Cookies")
    }

    // MARK: - Default Categories View (对齐 Android: DefaultCategoryActivity)

    private var defaultCategoriesView: some View {
        let allCategories: [(String, Int)] = [
            ("同人志 (Doujinshi)", 0x2),
            ("漫画 (Manga)", 0x4),
            ("画师CG (Artist CG)", 0x8),
            ("游戏CG (Game CG)", 0x10),
            ("欧美 (Western)", 0x200),
            ("非H (Non-H)", 0x100),
            ("图集 (Image Set)", 0x20),
            ("Cosplay", 0x40),
            ("亚洲 (Asian Porn)", 0x80),
            ("杂项 (Misc)", 0x1),
        ]

        return List {
            ForEach(allCategories, id: \.1) { name, bit in
                Toggle(name, isOn: Binding(
                    get: {
                        _ = settingsRevision
                        return (AppSettings.shared.defaultCategories & bit) != 0
                    },
                    set: { newValue in
                        if newValue {
                            AppSettings.shared.defaultCategories |= bit
                        } else {
                            AppSettings.shared.defaultCategories &= ~bit
                        }
                        settingsRevision &+= 1
                    }
                ))
            }
        }
        .navigationTitle("默认搜索分类")
    }

    private var blockedTagsView: some View {
        List {
            Section {
                HStack {
                    TextField("namespace:tag", text: $newBlockedTag)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addBlockedTag)
                    Button("添加", action: addBlockedTag)
                        .disabled(newBlockedTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } footer: {
                Text("屏蔽标签会应用到首页、热门、订阅和搜索结果。列表缺少标签摘要时，应用会通过图库 API 补全后再显示。")
            }

            Section("已屏蔽（\(AppSettings.shared.blockedTags.count)）") {
                if AppSettings.shared.blockedTags.isEmpty {
                    ContentUnavailableView("暂无屏蔽标签", systemImage: "eye.slash")
                } else {
                    ForEach(AppSettings.shared.blockedTags, id: \.self) { tag in
                        Text(tag)
                            .textSelection(.enabled)
                            .contextMenu {
                                Button("取消屏蔽", role: .destructive) {
                                    AppSettings.shared.unblockTag(tag)
                                }
                            }
                    }
                    .onDelete { offsets in
                        let tags = AppSettings.shared.blockedTags
                        for index in offsets where tags.indices.contains(index) {
                            AppSettings.shared.unblockTag(tags[index])
                        }
                    }
                }
            }

            if !AppSettings.shared.blockedTags.isEmpty {
                Section {
                    Button("清空屏蔽标签", role: .destructive) {
                        AppSettings.shared.blockedTags = []
                    }
                }
            }
        }
        .navigationTitle("已屏蔽标签")
    }

    private func addBlockedTag() {
        let tag = newBlockedTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty else { return }
        AppSettings.shared.blockTag(tag)
        newBlockedTag = ""
    }

    // MARK: - Excluded Tag Namespaces View (对齐 Android: ExcludedTagNamespacesActivity)

    private var excludedNamespacesView: some View {
        let namespaces: [(String, Int)] = [
            ("Reclass", 1),
            ("Language", 2),
            ("Parody", 4),
            ("Character", 8),
            ("Group", 16),
            ("Artist", 32),
            ("Male", 64),
            ("Female", 128),
            ("Mixed", 256),
            ("Cosplayer", 512),
            ("Other", 1024),
            ("Temp", 2048),
        ]

        return List {
            Section {
                Text("已选中的命名空间将从搜索结果的标签列表中排除")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(namespaces, id: \.1) { name, bit in
                Toggle(name, isOn: Binding(
                    get: {
                        _ = settingsRevision
                        return (AppSettings.shared.excludedTagNamespaces & bit) != 0
                    },
                    set: { newValue in
                        if newValue {
                            AppSettings.shared.excludedTagNamespaces |= bit
                        } else {
                            AppSettings.shared.excludedTagNamespaces &= ~bit
                        }
                        settingsRevision &+= 1
                    }
                ))
            }
        }
        .navigationTitle("排除的标签命名空间")
    }

    // MARK: - Excluded Languages View (对齐 Android: ExcludedLanguagesActivity)

    private var excludedLanguagesView: some View {
        let languages = [
            "Japanese", "English", "Chinese", "Dutch", "French",
            "German", "Hungarian", "Italian", "Korean", "Polish",
            "Portuguese", "Russian", "Spanish", "Thai", "Vietnamese",
            "N/A", "Other",
        ]

        return List {
            Section {
                Text("已选中的语言将从搜索结果中排除")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(Array(languages.enumerated()), id: \.offset) { index, lang in
                let bit = 1 << index
                Toggle(lang, isOn: Binding(
                    get: {
                        _ = settingsRevision
                        let current = Int(AppSettings.shared.excludedLanguages ?? "0") ?? 0
                        return (current & bit) != 0
                    },
                    set: { newValue in
                        var current = Int(AppSettings.shared.excludedLanguages ?? "0") ?? 0
                        if newValue {
                            current |= bit
                        } else {
                            current &= ~bit
                        }
                        AppSettings.shared.excludedLanguages = String(current)
                        settingsRevision &+= 1
                    }
                ))
            }
        }
        .navigationTitle("排除的语言")
    }
}

