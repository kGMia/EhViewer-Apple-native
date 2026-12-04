//
//  AdvancedSearchView.swift
//  ehviewer apple
//
//  搜索面板 — 100% 复刻 Android SearchLayout + AdvanceSearchTable + CategoryTable
//

import SwiftUI
import EhModels
import EhDatabase
import EhSettings

// MARK: - 搜索模式

enum SearchMode: Int, CaseIterable {
    case normal = 0
    case subscription = 1
    case uploader = 2
    case tag = 3

    var label: String {
        switch self {
        // 这里返回的是动态 String，SwiftUI 不会像字符串字面量一样自动
        // 通过 LocalizedStringKey 查表；直接使用当前首选语言可确保分段控件
        // 与原生菜单保持一致。后续增加语言时只需把它改为 String(localized:)。
        case .normal:       return AppLocalization.localized("普通搜索")
        case .subscription: return AppLocalization.localized("订阅搜索")
        case .uploader:     return AppLocalization.localized("指定上传者")
        case .tag:          return AppLocalization.localized("指定标签")
        }
    }

    var listMode: Int {
        switch self {
        case .normal:       return 0
        case .subscription: return 5
        case .uploader:     return 1
        case .tag:          return 2
        }
    }
}

// MARK: - 分类定义

private struct CategoryItem: Identifiable {
    let id = UUID()
    let category: EhCategory
    let name: String
    let color: Color
}

private let categoryGrid: [[CategoryItem]] = [
    [CategoryItem(category: .doujinshi, name: "同人志", color: Color(red: 0.957, green: 0.263, blue: 0.212)),
     CategoryItem(category: .manga,     name: "漫画",   color: Color(red: 1.0,   green: 0.596, blue: 0.0))],
    [CategoryItem(category: .artistCG,  name: "画师 CG", color: Color(red: 0.984, green: 0.753, blue: 0.176)),
     CategoryItem(category: .gameCG,    name: "游戏 CG", color: Color(red: 0.298, green: 0.686, blue: 0.314))],
    [CategoryItem(category: .western,   name: "欧美", color: Color(red: 0.545, green: 0.765, blue: 0.290)),
     CategoryItem(category: .nonH,      name: "非 H", color: Color(red: 0.129, green: 0.588, blue: 0.953))],
    [CategoryItem(category: .imageSet,  name: "图集", color: Color(red: 0.247, green: 0.318, blue: 0.710)),
     CategoryItem(category: .cosplay,   name: "Cosplay",   color: Color(red: 0.612, green: 0.153, blue: 0.690))],
    [CategoryItem(category: .asianPorn, name: "亚洲", color: Color(red: 0.585, green: 0.459, blue: 0.804)),
     CategoryItem(category: .misc,      name: "杂项", color: Color(red: 0.941, green: 0.384, blue: 0.573))],
]

// MARK: - 高级筛选胶囊标签

struct AdvancedFilterChip: Identifiable, Equatable {
    enum Action: Equatable {
        case resetSearchMode
        case resetCategories
        case resetMinRating
        case resetPageRange
        case resetOnlyWithTorrents
        case resetSearchDescription
        case resetSearchTorrentFilenames
        case resetSearchLowPowerTags
        case resetSearchDownvotedTags
        case resetSearchExpunged
        case resetDisabledSiteFilters
        case resetTitleTagScope
    }

    let id: String
    let label: String
    let systemImage: String
    let action: Action
}

// MARK: - AdvancedSearchState

@Observable
class AdvancedSearchState {
    var searchMode: SearchMode = .normal
    var selectedCategories: Int = EhCategory.all.rawValue
    var enableAdvance = false

    var searchGalleryName = true
    var searchGalleryTags = true
    var searchGalleryDescription = false
    var searchTorrentFilenames = false
    var onlyShowWithTorrents = false
    var searchLowPowerTags = false
    var searchDownvotedTags = false
    var searchExpungedGalleries = false
    var disableLanguageFilter = false
    var disableUploaderFilter = false
    var disableTagFilter = false

    var enableMinRating = false
    var minRating = 2

    var enablePageRange = false
    var pageFrom = ""
    var pageTo = ""

    var isEnabled: Bool { enableAdvance }

    var hasActiveFilters: Bool {
        !activeFilterChips.isEmpty
    }

    var activeFilterChips: [AdvancedFilterChip] {
        var chips: [AdvancedFilterChip] = []

        if searchMode != .normal {
            chips.append(AdvancedFilterChip(
                id: "mode.\(searchMode.rawValue)",
                label: searchMode.label,
                systemImage: "magnifyingglass",
                action: .resetSearchMode
            ))
        }

        if selectedCategories != EhCategory.all.rawValue {
            let selectedNames = categoryGrid.flatMap { $0 }
                .filter { isCategorySelected($0.category) }
                .map { AppLocalization.localized($0.name) }
            let label: String
            if selectedNames.isEmpty {
                label = AppLocalization.localized("未选分类")
            } else if selectedNames.count <= 2 {
                label = selectedNames.joined(separator: "、")
            } else {
                label = AppLocalization.format("已选 %lld 类", Int64(selectedNames.count))
            }
            chips.append(AdvancedFilterChip(
                id: "categories.\(selectedCategories)",
                label: label,
                systemImage: "square.grid.2x2",
                action: .resetCategories
            ))
        }

        if enableAdvance {
            if enableMinRating {
                chips.append(AdvancedFilterChip(
                    id: "rating.\(minRating)",
                    label: minRating >= 5
                        ? AppLocalization.localized("5 星")
                        : AppLocalization.format("%lld 星及以上", Int64(minRating)),
                    systemImage: "star.fill",
                    action: .resetMinRating
                ))
            }

            let trimmedFrom = pageFrom.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedTo = pageTo.trimmingCharacters(in: .whitespacesAndNewlines)
            if enablePageRange && (!trimmedFrom.isEmpty || !trimmedTo.isEmpty) {
                let rangeText: String
                if !trimmedFrom.isEmpty && !trimmedTo.isEmpty {
                    rangeText = "\(trimmedFrom)–\(trimmedTo) 页"
                } else if !trimmedFrom.isEmpty {
                    rangeText = "≥\(trimmedFrom) 页"
                } else {
                    rangeText = "≤\(trimmedTo) 页"
                }
                chips.append(AdvancedFilterChip(
                    id: "pages.\(trimmedFrom).\(trimmedTo)",
                    label: rangeText,
                    systemImage: "doc.text",
                    action: .resetPageRange
                ))
            }

            if onlyShowWithTorrents {
                chips.append(AdvancedFilterChip(
                    id: "torrents",
                    label: AppLocalization.localized("仅含种子"),
                    systemImage: "arrow.down.doc",
                    action: .resetOnlyWithTorrents
                ))
            }

            if searchGalleryDescription {
                chips.append(AdvancedFilterChip(
                    id: "desc",
                    label: AppLocalization.localized("搜简介"),
                    systemImage: "text.alignleft",
                    action: .resetSearchDescription
                ))
            }

            if searchTorrentFilenames {
                chips.append(AdvancedFilterChip(
                    id: "torrentNames",
                    label: AppLocalization.localized("搜种子名"),
                    systemImage: "doc.badge.gearshape",
                    action: .resetSearchTorrentFilenames
                ))
            }

            if searchLowPowerTags {
                chips.append(AdvancedFilterChip(
                    id: "lowPower",
                    label: AppLocalization.localized("低权重标签"),
                    systemImage: "tag",
                    action: .resetSearchLowPowerTags
                ))
            }

            if searchDownvotedTags {
                chips.append(AdvancedFilterChip(
                    id: "downvoted",
                    label: AppLocalization.localized("被踩标签"),
                    systemImage: "hand.thumbsdown",
                    action: .resetSearchDownvotedTags
                ))
            }

            if searchExpungedGalleries {
                chips.append(AdvancedFilterChip(
                    id: "expunged",
                    label: AppLocalization.localized("含已删除"),
                    systemImage: "trash",
                    action: .resetSearchExpunged
                ))
            }

            if disableLanguageFilter || disableUploaderFilter || disableTagFilter {
                chips.append(AdvancedFilterChip(
                    id: "disableSiteFilters",
                    label: AppLocalization.localized("禁用站点过滤"),
                    systemImage: "line.3.horizontal.decrease",
                    action: .resetDisabledSiteFilters
                ))
            }

            if !searchGalleryName || !searchGalleryTags {
                chips.append(AdvancedFilterChip(
                    id: "scope",
                    label: AppLocalization.localized("自定义搜索范围"),
                    systemImage: "slider.horizontal.3",
                    action: .resetTitleTagScope
                ))
            }
        }

        return chips
    }

    func removeFilter(_ action: AdvancedFilterChip.Action) {
        switch action {
        case .resetSearchMode:
            searchMode = .normal
        case .resetCategories:
            selectedCategories = EhCategory.all.rawValue
        case .resetMinRating:
            enableMinRating = false
            minRating = 2
        case .resetPageRange:
            enablePageRange = false
            pageFrom = ""
            pageTo = ""
        case .resetOnlyWithTorrents:
            onlyShowWithTorrents = false
        case .resetSearchDescription:
            searchGalleryDescription = false
        case .resetSearchTorrentFilenames:
            searchTorrentFilenames = false
        case .resetSearchLowPowerTags:
            searchLowPowerTags = false
        case .resetSearchDownvotedTags:
            searchDownvotedTags = false
        case .resetSearchExpunged:
            searchExpungedGalleries = false
        case .resetDisabledSiteFilters:
            disableLanguageFilter = false
            disableUploaderFilter = false
            disableTagFilter = false
        case .resetTitleTagScope:
            searchGalleryName = true
            searchGalleryTags = true
        }

        if enableAdvance
            && !enableMinRating
            && !enablePageRange
            && !onlyShowWithTorrents
            && !searchGalleryDescription
            && !searchTorrentFilenames
            && !searchLowPowerTags
            && !searchDownvotedTags
            && !searchExpungedGalleries
            && !disableLanguageFilter
            && !disableUploaderFilter
            && !disableTagFilter
            && searchGalleryName
            && searchGalleryTags {
            enableAdvance = false
        }
    }

    /// Keep the persistent Search section's controls in sync with a search submitted
    /// from another feed. Values are copied rather than sharing the source view's state.
    func copyValues(from source: AdvancedSearchState) {
        searchMode = source.searchMode
        selectedCategories = source.selectedCategories
        enableAdvance = source.enableAdvance
        searchGalleryName = source.searchGalleryName
        searchGalleryTags = source.searchGalleryTags
        searchGalleryDescription = source.searchGalleryDescription
        searchTorrentFilenames = source.searchTorrentFilenames
        onlyShowWithTorrents = source.onlyShowWithTorrents
        searchLowPowerTags = source.searchLowPowerTags
        searchDownvotedTags = source.searchDownvotedTags
        searchExpungedGalleries = source.searchExpungedGalleries
        disableLanguageFilter = source.disableLanguageFilter
        disableUploaderFilter = source.disableUploaderFilter
        disableTagFilter = source.disableTagFilter
        enableMinRating = source.enableMinRating
        minRating = source.minRating
        enablePageRange = source.enablePageRange
        pageFrom = source.pageFrom
        pageTo = source.pageTo
    }


    func copyValues(from record: QuickSearchRecord) {
        selectedCategories = record.category == 0 ? EhCategory.all.rawValue : record.category
        enableAdvance = record.advanceSearch > 0
        searchGalleryName = record.advanceSearch < 0 || record.advanceSearch & 0x001 != 0
        searchGalleryTags = record.advanceSearch < 0 || record.advanceSearch & 0x002 != 0
        searchGalleryDescription = record.advanceSearch & 0x004 != 0
        searchTorrentFilenames = record.advanceSearch & 0x008 != 0
        onlyShowWithTorrents = record.advanceSearch & 0x010 != 0
        searchLowPowerTags = record.advanceSearch & 0x020 != 0
        searchDownvotedTags = record.advanceSearch & 0x040 != 0
        searchExpungedGalleries = record.advanceSearch & 0x080 != 0
        disableLanguageFilter = record.advanceSearch & 0x100 != 0
        disableUploaderFilter = record.advanceSearch & 0x200 != 0
        disableTagFilter = record.advanceSearch & 0x400 != 0
        enableMinRating = record.minRating > 0
        minRating = max(1, record.minRating)
        enablePageRange = record.pageFrom > 0 || record.pageTo > 0
        pageFrom = record.pageFrom > 0 ? String(record.pageFrom) : ""
        pageTo = record.pageTo > 0 ? String(record.pageTo) : ""
        switch record.mode {
        case 5: searchMode = .subscription
        case 1: searchMode = .uploader
        case 2: searchMode = .tag
        default: searchMode = .normal
        }
    }

    func isCategorySelected(_ cat: EhCategory) -> Bool {
        selectedCategories & cat.rawValue != 0
    }

    func toggleCategory(_ cat: EhCategory) {
        selectedCategories ^= cat.rawValue
    }

    func longPressCategory(_ cat: EhCategory) {
        if isCategorySelected(cat) {
            selectedCategories = cat.rawValue
        } else {
            selectedCategories = EhCategory.all.rawValue & ~cat.rawValue
        }
    }

    var advanceSearchValue: Int {
        guard enableAdvance else { return -1 }
        var value = 0
        if searchGalleryName { value |= 0x001 }
        if searchGalleryTags { value |= 0x002 }
        if searchGalleryDescription { value |= 0x004 }
        if searchTorrentFilenames { value |= 0x008 }
        if onlyShowWithTorrents { value |= 0x010 }
        if searchLowPowerTags { value |= 0x020 }
        if searchDownvotedTags { value |= 0x040 }
        if searchExpungedGalleries { value |= 0x080 }
        if disableLanguageFilter { value |= 0x100 }
        if disableUploaderFilter { value |= 0x200 }
        if disableTagFilter { value |= 0x400 }
        return value
    }

    var categoryValue: Int { selectedCategories == EhCategory.all.rawValue ? 0 : selectedCategories }

    var minRatingValue: Int {
        guard enableAdvance, enableMinRating else { return -1 }
        return minRating
    }

    var pageFromValue: Int {
        guard enableAdvance, enablePageRange else { return -1 }
        return Int(pageFrom) ?? -1
    }

    var pageToValue: Int {
        guard enableAdvance, enablePageRange else { return -1 }
        return Int(pageTo) ?? -1
    }

    func restore(advanceSearch: Int, minRating: Int, pageFrom: Int, pageTo: Int) {
        if advanceSearch >= 0 {
            enableAdvance = true
            searchGalleryName = advanceSearch & 0x001 != 0
            searchGalleryTags = advanceSearch & 0x002 != 0
            searchGalleryDescription = advanceSearch & 0x004 != 0
            searchTorrentFilenames = advanceSearch & 0x008 != 0
            onlyShowWithTorrents = advanceSearch & 0x010 != 0
            searchLowPowerTags = advanceSearch & 0x020 != 0
            searchDownvotedTags = advanceSearch & 0x040 != 0
            searchExpungedGalleries = advanceSearch & 0x080 != 0
            disableLanguageFilter = advanceSearch & 0x100 != 0
            disableUploaderFilter = advanceSearch & 0x200 != 0
            disableTagFilter = advanceSearch & 0x400 != 0
        } else {
            enableAdvance = false
        }
        if minRating >= 2 && minRating <= 5 {
            enableMinRating = true
            self.minRating = minRating
        } else {
            enableMinRating = false
        }
        if pageFrom > 0 || pageTo > 0 {
            enablePageRange = true
            self.pageFrom = pageFrom > 0 ? String(pageFrom) : ""
            self.pageTo = pageTo > 0 ? String(pageTo) : ""
        } else {
            enablePageRange = false
        }
    }

    func reset() {
        searchMode = .normal
        selectedCategories = EhCategory.all.rawValue
        enableAdvance = false
        searchGalleryName = true
        searchGalleryTags = true
        searchGalleryDescription = false
        searchTorrentFilenames = false
        onlyShowWithTorrents = false
        searchLowPowerTags = false
        searchDownvotedTags = false
        searchExpungedGalleries = false
        disableLanguageFilter = false
        disableUploaderFilter = false
        disableTagFilter = false
        enableMinRating = false
        minRating = 2
        enablePageRange = false
        pageFrom = ""
        pageTo = ""
    }
}

// MARK: - AdvancedSearchView

struct AdvancedSearchView: View {
    @Bindable var state: AdvancedSearchState
    @Environment(\.dismiss) private var dismiss

    private var allCategories: [CategoryItem] {
        categoryGrid.flatMap { $0 }
    }

    private var selectedCategoryCount: Int {
        allCategories.filter { state.isCategorySelected($0.category) }.count
    }

    private var isAllCategoriesSelected: Bool {
        selectedCategoryCount == allCategories.count
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 8) {
                        Button("全选") {
                            state.selectedCategories = EhCategory.all.rawValue
                        }
                        .adaptiveGlassButton()
                        .disabled(isAllCategoriesSelected)

                        Button("全不选") {
                            state.selectedCategories = 0
                        }
                        .adaptiveGlassButton()
                        .disabled(selectedCategoryCount == 0)

                        Button("反选") {
                            state.selectedCategories = EhCategory.all.rawValue ^ state.selectedCategories
                        }
                        .adaptiveGlassButton()
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 2)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
                    .listRowSeparator(.hidden)

                    GlassEffectContainer(spacing: 10) {
                        VStack(spacing: 10) {
                            ForEach(Array(categoryGrid.enumerated()), id: \.offset) { _, row in
                                HStack(spacing: 10) {
                                    ForEach(row) { item in
                                        categoryGlassButton(item)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 10, trailing: 16))
                } header: {
                    HStack {
                        Text("画廊分类")
                        Spacer()
                        Text("\(selectedCategoryCount)/\(allCategories.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("轻点切换分类；长按或右键单个分类可快速「仅选择此分类」。")
                }

                Section("搜索模式") {
                    Picker("搜索范围", selection: $state.searchMode) {
                        ForEach(SearchMode.allCases, id: \.rawValue) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                }

                Section("高级选项") {
                    Toggle("启用高级选项", isOn: $state.enableAdvance)

                    if state.enableAdvance {
                        Toggle("搜索画廊名称", isOn: $state.searchGalleryName)
                        Toggle("搜索画廊标签", isOn: $state.searchGalleryTags)
                        Toggle("搜索画廊简介", isOn: $state.searchGalleryDescription)
                        Toggle("搜索种子文件名", isOn: $state.searchTorrentFilenames)
                        Toggle("仅显示包含种子的画廊", isOn: $state.onlyShowWithTorrents)
                        Toggle("搜索低权重标签", isOn: $state.searchLowPowerTags)
                        Toggle("搜索被踩标签", isOn: $state.searchDownvotedTags)
                        Toggle("搜索已删除画廊", isOn: $state.searchExpungedGalleries)
                    }
                }

                if state.enableAdvance {
                    Section("评分与页数") {
                        Toggle("限制最低评分", isOn: $state.enableMinRating)

                        if state.enableMinRating {
                            Picker("最低评分", selection: $state.minRating) {
                                Text("2 星及以上").tag(2)
                                Text("3 星及以上").tag(3)
                                Text("4 星及以上").tag(4)
                                Text("5 星").tag(5)
                            }
                        }

                        Toggle("限制页数范围", isOn: $state.enablePageRange)

                        if state.enablePageRange {
                            HStack(spacing: 10) {
                                Text("页数")
                                Spacer()
                                TextField("起始", text: $state.pageFrom)
                                    #if os(iOS)
                                    .keyboardType(.numberPad)
                                    #endif
                                    .multilineTextAlignment(.trailing)
                                    .frame(width: 72)
                                Text("–")
                                    .foregroundStyle(.secondary)
                                TextField("结束", text: $state.pageTo)
                                    #if os(iOS)
                                    .keyboardType(.numberPad)
                                    #endif
                                    .multilineTextAlignment(.trailing)
                                    .frame(width: 72)
                            }
                        }
                    }

                    Section("禁用站点默认过滤") {
                        Toggle("禁用语言过滤", isOn: $state.disableLanguageFilter)
                        Toggle("禁用上传者过滤", isOn: $state.disableUploaderFilter)
                        Toggle("禁用标签过滤", isOn: $state.disableTagFilter)
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .toggleStyle(.switch)
            #endif
            .navigationTitle("搜索选项")
            .centeredSecondaryNavigationTitle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .adaptiveGlassButton(prominent: true)
                }
                #if os(iOS)
                ToolbarItem(placement: .bottomBar) {
                    Button(role: .destructive) {
                        state.reset()
                    } label: {
                        Label("重置所有选项", systemImage: "arrow.counterclockwise")
                    }
                    .tint(.red)
                }
                #else
                ToolbarItem(placement: .automatic) {
                    Button(role: .destructive) {
                        state.reset()
                    } label: {
                        Label("重置所有选项", systemImage: "arrow.counterclockwise")
                    }
                    .tint(.red)
                }
                #endif
            }
        }
        #if os(iOS)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        #endif
    }

    private func categoryGlassButton(_ item: CategoryItem) -> some View {
        let isSelected = state.isCategorySelected(item.category)
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return Button {
            Haptics.select()
            state.toggleCategory(item.category)
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(isSelected ? Color.white : item.color)
                    .frame(width: 8, height: 8)
                Text(LocalizedStringKey(item.name))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .adaptiveGlassSurface(
            in: shape,
            interactive: true,
            tint: isSelected ? item.color : nil
        )
        .contextMenu {
            Button("仅选择此分类") {
                state.selectedCategories = item.category.rawValue
            }
            Button("排除此分类") {
                state.selectedCategories = EhCategory.all.rawValue & ~item.category.rawValue
            }
        }
    }
}

// MARK: - 首页与订阅信息流筛选（语言 / 类型 / 评分）

enum FeedLanguageFilter: String, CaseIterable, Identifiable {
    case all
    case chinese
    case english
    case japanese
    case korean
    case russian
    case french
    case german
    case spanish
    case portuguese
    case italian
    case thai
    case vietnamese

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return AppLocalization.localized("全部语言")
        case .chinese: return AppLocalization.localized("中文")
        case .english: return AppLocalization.localized("英语")
        case .japanese: return AppLocalization.localized("日语")
        case .korean: return AppLocalization.localized("韩语")
        case .russian: return AppLocalization.localized("俄语")
        case .french: return AppLocalization.localized("法语")
        case .german: return AppLocalization.localized("德语")
        case .spanish: return AppLocalization.localized("西班牙语")
        case .portuguese: return AppLocalization.localized("葡萄牙语")
        case .italian: return AppLocalization.localized("意大利语")
        case .thai: return AppLocalization.localized("泰语")
        case .vietnamese: return AppLocalization.localized("越南语")
        }
    }

    var searchTag: String? {
        switch self {
        case .all: return nil
        default: return "language:\(rawValue)$"
        }
    }
}

struct FeedFilterChip: Identifiable, Equatable {
    enum Action: Equatable {
        case resetLanguage
        case resetCategories
        case resetMinRating
    }

    let id: String
    let label: String
    let systemImage: String
    let action: Action
}

@Observable
final class FeedFilterState {
    var language: FeedLanguageFilter = .all
    /// nil 表示跟随设置中的「默认搜索分类」
    var selectedCategories: Int? = nil
    /// 0 表示不限制；2...5 表示最低星级
    var minRating: Int = 0

    var effectiveCategories: Int {
        selectedCategories ?? AppSettings.shared.defaultCategories
    }

    var hasActiveFilters: Bool {
        !activeChips.isEmpty
    }

    var activeChips: [FeedFilterChip] {
        var chips: [FeedFilterChip] = []
        if language != .all {
            chips.append(FeedFilterChip(
                id: "lang.\(language.rawValue)",
                label: language.label,
                systemImage: "globe",
                action: .resetLanguage
            ))
        }
        if let cats = selectedCategories, cats != AppSettings.shared.defaultCategories {
            let names = categoryGrid.flatMap { $0 }
                .filter { (cats & $0.category.rawValue) != 0 }
                .map { AppLocalization.localized($0.name) }
            let label: String
            if names.isEmpty {
                label = AppLocalization.localized("未选分类")
            } else if names.count <= 2 {
                label = names.joined(separator: "、")
            } else {
                label = AppLocalization.format("已选 %lld 类", Int64(names.count))
            }
            chips.append(FeedFilterChip(
                id: "cats.\(cats)",
                label: label,
                systemImage: "square.grid.2x2",
                action: .resetCategories
            ))
        }
        if minRating >= 2 {
            chips.append(FeedFilterChip(
                id: "rating.\(minRating)",
                label: minRating >= 5
                    ? AppLocalization.localized("5 星")
                    : AppLocalization.format("%lld 星及以上", Int64(minRating)),
                systemImage: "star.fill",
                action: .resetMinRating
            ))
        }
        return chips
    }

    func removeFilter(_ action: FeedFilterChip.Action) {
        switch action {
        case .resetLanguage:
            language = .all
        case .resetCategories:
            selectedCategories = nil
        case .resetMinRating:
            minRating = 0
        }
    }

    func reset() {
        language = .all
        selectedCategories = nil
        minRating = 0
    }
}

struct FeedFilterSheet: View {
    @Bindable var state: FeedFilterState
    let onApply: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var allCategories: [CategoryItem] {
        categoryGrid.flatMap { $0 }
    }

    private var currentCategories: Int {
        state.effectiveCategories
    }

    private var selectedCategoryCount: Int {
        allCategories.filter { (currentCategories & $0.category.rawValue) != 0 }.count
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("语言") {
                    Picker("筛选语言", selection: $state.language) {
                        ForEach(FeedLanguageFilter.allCases) { lang in
                            Text(lang.label).tag(lang)
                        }
                    }
                }

                Section {
                    HStack(spacing: 8) {
                        Button("全选") {
                            state.selectedCategories = EhCategory.all.rawValue
                        }
                        .adaptiveGlassButton()
                        .disabled(selectedCategoryCount == allCategories.count)

                        Button("全不选") {
                            state.selectedCategories = 0
                        }
                        .adaptiveGlassButton()
                        .disabled(selectedCategoryCount == 0)

                        Button("反选") {
                            state.selectedCategories = EhCategory.all.rawValue ^ currentCategories
                        }
                        .adaptiveGlassButton()
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 2)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
                    .listRowSeparator(.hidden)

                    GlassEffectContainer(spacing: 10) {
                        VStack(spacing: 10) {
                            ForEach(Array(categoryGrid.enumerated()), id: \.offset) { _, row in
                                HStack(spacing: 10) {
                                    ForEach(row) { item in
                                        categoryButton(item)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 10, trailing: 16))
                } header: {
                    HStack {
                        Text("类型")
                        Spacer()
                        Text("\(selectedCategoryCount)/\(allCategories.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("轻点切换类型；长按或右键单个类型可快速「仅选择此类型」。")
                }

                Section("评分") {
                    Picker("最低评分", selection: $state.minRating) {
                        Text("全部评分").tag(0)
                        Text("2 星及以上").tag(2)
                        Text("3 星及以上").tag(3)
                        Text("4 星及以上").tag(4)
                        Text("5 星").tag(5)
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            #endif
            .navigationTitle("筛选信息流")
            .centeredSecondaryNavigationTitle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        onApply()
                        dismiss()
                    }
                    .adaptiveGlassButton(prominent: true)
                }
                #if os(iOS)
                ToolbarItem(placement: .bottomBar) {
                    Button(role: .destructive) {
                        state.reset()
                    } label: {
                        Label("重置筛选", systemImage: "arrow.counterclockwise")
                    }
                    .tint(.red)
                    .disabled(!state.hasActiveFilters)
                }
                #else
                ToolbarItem(placement: .automatic) {
                    Button(role: .destructive) {
                        state.reset()
                    } label: {
                        Label("重置筛选", systemImage: "arrow.counterclockwise")
                    }
                    .tint(.red)
                    .disabled(!state.hasActiveFilters)
                }
                #endif
            }
        }
        #if os(iOS)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        #endif
    }

    private func categoryButton(_ item: CategoryItem) -> some View {
        let isSelected = (currentCategories & item.category.rawValue) != 0
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return Button {
            Haptics.select()
            state.selectedCategories = currentCategories ^ item.category.rawValue
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(isSelected ? Color.white : item.color)
                    .frame(width: 8, height: 8)
                Text(LocalizedStringKey(item.name))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .adaptiveGlassSurface(
            in: shape,
            interactive: true,
            tint: isSelected ? item.color : nil
        )
        .contextMenu {
            Button("仅选择此类型") {
                state.selectedCategories = item.category.rawValue
            }
            Button("排除此类型") {
                state.selectedCategories = EhCategory.all.rawValue & ~item.category.rawValue
            }
        }
    }
}

// MARK: - macOS compat

#if os(macOS)
extension NSColor {
    static var systemGroupedBackground: NSColor { .windowBackgroundColor }
    static var secondarySystemGroupedBackground: NSColor { .controlBackgroundColor }
    static var systemGray5: NSColor { .separatorColor }
}
#endif

#Preview {
    AdvancedSearchView(state: AdvancedSearchState())
}
