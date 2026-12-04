//
//  QuickSearchView.swift
//  ehviewer apple
//
//  快速搜索管理视图
//

import SwiftUI
import EhModels
import EhDatabase
import EhSettings

enum SearchPanelKeyboardAction: Equatable {
    case previous
    case next
    case confirm
}

struct SearchPanelKeyboardCommand: Equatable {
    let id = UUID()
    let action: SearchPanelKeyboardAction
}

/// 全屏原生搜索候选内容视图（对齐 Apple Books / 系统应用搜索体验）：
/// 聚焦搜索框时全屏展示搜索历史、已保存搜索与实时标签候选，
/// 使用轻量 ScrollView + LazyVStack 避免 iOS 搜索框弹出时的 UICollectionView 挂载卡顿，
/// 并以不透明全屏背景覆盖安全区，确保 iPad / iPhone / macOS 下完全遮挡底层页面。
struct SearchRecordsPanelContent: View {
    @Bindable var vm: QuickSearchViewModel
    @Binding var selectedSearch: QuickSearchRecord?
    let searchHistory: [String]
    let currentSearch: QuickSearchRecord
    let searchText: String
    let suggestions: [(chinese: String, english: String)]
    let onSelectHistory: (String) -> Void
    let onDeleteHistory: (String) -> Void
    var onClearHistory: (() -> Void)? = nil
    let onSelectSuggestion: (String) -> Void
    let onSubmitCurrentSearch: () -> Void
    let onDismiss: () -> Void
    var keyboardCommand: SearchPanelKeyboardCommand? = nil
    var canSaveCurrentSearch = true

    private var panelBackgroundColor: Color {
        #if os(iOS)
        Color(.systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    var body: some View {
        ZStack {
            panelBackgroundColor
                .ignoresSafeArea()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if currentKeyword.isEmpty {
                        sectionHeader(
                            title: "搜索历史",
                            trailingActionTitle: searchHistory.isEmpty ? nil : "清除",
                            trailingAction: onClearHistory
                        )

                        if recentSearchHistory.isEmpty {
                            emptyRow("暂无搜索历史")
                        } else {
                            ForEach(Array(recentSearchHistory.enumerated()), id: \.element) { index, term in
                                historyRow(term)
                                if index < recentSearchHistory.count - 1 {
                                    rowDivider
                                }
                            }
                        }

                        sectionHeader(title: "已保存的搜索")
                            .padding(.top, 14)

                        if vm.searches.isEmpty {
                            emptyRow("暂无已保存搜索")
                        } else {
                            ForEach(Array(vm.searches.enumerated()), id: \.element.id) { index, search in
                                savedSearchRow(search)
                                if index < vm.searches.count - 1 {
                                    rowDivider
                                }
                            }
                        }
                    } else {
                        Button {
                            onSubmitCurrentSearch()
                            onDismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "magnifyingglass")
                                    .font(.body)
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 22)
                                Text("搜索 “\(currentKeyword)”")
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 46)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if canSaveCurrentSearch && !isCurrentSearchSaved {
                            rowDivider
                            Button(action: saveCurrentSearch) {
                                HStack(spacing: 12) {
                                    Image(systemName: "bookmark")
                                        .font(.body)
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 22)
                                    Text("保存当前搜索")
                                        .foregroundStyle(Color.accentColor)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: 46)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(vm.isMutating)
                        }

                        if !suggestions.isEmpty {
                            sectionHeader(title: "候选标签")
                                .padding(.top, 12)
                            ForEach(Array(suggestions.enumerated()), id: \.offset) { index, suggestion in
                                suggestionRow(suggestion)
                                if index < suggestions.count - 1 {
                                    rowDivider
                                }
                            }
                        }

                        if !matchingHistory.isEmpty {
                            sectionHeader(title: "搜索历史")
                                .padding(.top, 12)
                            ForEach(Array(matchingHistory.enumerated()), id: \.element) { index, term in
                                historyRow(term)
                                if index < matchingHistory.count - 1 {
                                    rowDivider
                                }
                            }
                        }

                        if !matchingSavedSearches.isEmpty {
                            sectionHeader(title: "已保存的搜索")
                                .padding(.top, 12)
                            ForEach(Array(matchingSavedSearches.enumerated()), id: \.element.id) { index, search in
                                savedSearchRow(search)
                                if index < matchingSavedSearches.count - 1 {
                                    rowDivider
                                }
                            }
                        }
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("quickSearch.panel")
        .task {
            if !vm.hasLoaded {
                await vm.loadSearches()
            }
        }
    }

    private var rowDivider: some View {
        Divider()
            .padding(.leading, 50)
    }

    private func sectionHeader(
        title: String,
        trailingActionTitle: String? = nil,
        trailingAction: (() -> Void)? = nil
    ) -> some View {
        HStack {
            Text(AppLocalization.localized(title))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            if let trailingActionTitle, let trailingAction {
                Button(AppLocalization.localized(trailingActionTitle), action: trailingAction)
                    .font(.footnote)
                    .foregroundStyle(Color.accentColor)
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func emptyRow(_ title: String) -> some View {
        Text(AppLocalization.localized(title))
            .font(.callout)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
    }

    private var currentKeyword: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var recentSearchHistory: [String] {
        Array(searchHistory.prefix(15))
    }

    private var matchingHistory: [String] {
        Array(searchHistory.filter { SearchRecordMatching.matches($0, query: currentKeyword) }.prefix(10))
    }

    private var matchingSavedSearches: [QuickSearchRecord] {
        vm.searches.filter { search in
            SearchRecordMatching.matches(search.keyword ?? "", query: currentKeyword)
                || SearchRecordMatching.matches(search.name ?? "", query: currentKeyword)
        }
    }

    private var isCurrentSearchSaved: Bool {
        vm.searches.contains { vm.isEquivalent($0, to: currentSearch) }
    }

    private func historyRow(_ term: String) -> some View {
        HStack(spacing: 8) {
            Button {
                onSelectHistory(term)
                onDismiss()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "clock")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(width: 22)
                    Text(term)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            deleteButton(help: "删除历史记录 \(term)") {
                onDeleteHistory(term)
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .contextMenu {
            Button(role: .destructive) {
                onDeleteHistory(term)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func savedSearchRow(_ search: QuickSearchRecord) -> some View {
        HStack(spacing: 8) {
            Button {
                selectedSearch = search
                onDismiss()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "bookmark")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(search.name ?? search.keyword ?? "未命名")
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let keyword = search.keyword, !keyword.isEmpty,
                           search.name != nil {
                            Text(keyword)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            deleteButton(help: "删除已保存搜索") {
                Task { await vm.delete(searches: [search]) }
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .contextMenu {
            Button(role: .destructive) {
                Task { await vm.delete(searches: [search]) }
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func suggestionRow(_ suggestion: (chinese: String, english: String)) -> some View {
        Button {
            onSelectSuggestion(suggestion.english)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "tag")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(suggestion.chinese)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(suggestion.english)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func deleteButton(help: String, action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) {
            Image(systemName: "xmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .disabled(vm.isMutating)
    }

    private func saveCurrentSearch() {
        guard canSaveCurrentSearch, !currentKeyword.isEmpty, !isCurrentSearchSaved else { return }
        Task { await vm.addSearch(currentSearch) }
    }
}

// MARK: - ViewModel

/// Disk operations run on this serial actor, never while laying out a panel.
actor QuickSearchStore {
    static let shared = QuickSearchStore()
    private let database: EhDatabase?

    init(database: EhDatabase? = nil) { self.database = database }

    func load() throws -> [QuickSearchRecord] {
        try (database ?? .shared).getAllQuickSearches()
    }

    func add(_ record: QuickSearchRecord) throws -> [QuickSearchRecord] {
        let database = database ?? .shared
        if try !database.getAllQuickSearches().contains(where: { SearchRecordMatching.equivalent($0, record) }) {
            try database.insertQuickSearch(record)
        }
        return try database.getAllQuickSearches()
    }

    func reorder(moving ids: [Int64], before destination: Int64?) throws -> [QuickSearchRecord] {
        let database = database ?? .shared
        try database.reorderQuickSearches(moving: ids, before: destination)
        return try database.getAllQuickSearches()
    }

    func delete(_ ids: Set<Int64>) throws -> [QuickSearchRecord] {
        let database = database ?? .shared
        for id in ids { try database.deleteQuickSearch(id: id) }
        return try database.getAllQuickSearches()
    }
}

enum SearchRecordMatching {
    nonisolated static func matches(_ value: String, query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return !query.isEmpty && value.localizedStandardContains(query)
    }

    nonisolated static func equivalent(_ lhs: QuickSearchRecord, _ rhs: QuickSearchRecord) -> Bool {
        lhs.mode == rhs.mode && lhs.category == rhs.category
            && lhs.keyword?.trimmingCharacters(in: .whitespacesAndNewlines)
                == rhs.keyword?.trimmingCharacters(in: .whitespacesAndNewlines)
            && lhs.advanceSearch == rhs.advanceSearch && lhs.minRating == rhs.minRating
            && lhs.pageFrom == rhs.pageFrom && lhs.pageTo == rhs.pageTo
    }
}

@MainActor
@Observable
final class QuickSearchViewModel {
    private(set) var searches: [QuickSearchRecord] = []
    private(set) var isMutating = false
    private(set) var hasLoaded = false
    @ObservationIgnored private let store: QuickSearchStore
    @ObservationIgnored private var generation = 0

    init(store: QuickSearchStore = .shared) { self.store = store }

    func loadSearches() async {
        guard !isMutating else { return }
        generation &+= 1
        let request = generation
        do {
            let records = try await store.load()
            guard request == generation, !Task.isCancelled else { return }
            searches = records
            hasLoaded = true
        } catch { debugLog("Failed to load quick searches: \(error)") }
    }

    func addSearch(_ record: QuickSearchRecord) async {
        guard !isMutating else { return }
        isMutating = true
        generation &+= 1 // invalidate a panel load already in flight
        defer { isMutating = false }
        do { searches = try await store.add(record) }
        catch { debugLog("Failed to add quick search: \(error)") }
    }

    func reorder(moving ids: [Int64], before destination: Int64?) async {
        guard !isMutating else { return }
        isMutating = true
        generation &+= 1
        defer { isMutating = false }
        do { searches = try await store.reorder(moving: ids, before: destination) }
        catch { ErrorHandler.shared.handle(error, context: "ReorderQuickSearch") }
    }

    func isEquivalent(_ lhs: QuickSearchRecord, to rhs: QuickSearchRecord) -> Bool {
        SearchRecordMatching.equivalent(lhs, rhs)
    }

    func delete(searches records: [QuickSearchRecord]) async {
        guard !isMutating else { return }
        isMutating = true
        generation &+= 1
        defer { isMutating = false }
        do { searches = try await store.delete(Set(records.compactMap(\.id))) }
        catch {
            // Reload after a possible partial failure, so the UI agrees with
            // what was actually deleted. Never automatically retry a write.
            debugLog("Failed to delete quick search: \(error)")
            if let remaining = try? await store.load() { searches = remaining }
        }
    }
}

private extension View {
    @ViewBuilder
    func adaptiveQuickSearchReorderContainer(
        isEnabled: Bool,
        onReorder: @escaping @MainActor ([Int64], Int64?) -> Void
    ) -> some View {
        if #available(iOS 27.0, macOS 27.0, *) {
            self.reorderContainer(for: QuickSearchRecord.self, isEnabled: isEnabled) { difference in
                let before: Int64?
                switch difference.destination.position {
                case .before(let id): before = id
                case .end: before = nil
                }
                onReorder(difference.sources.compactMap { $0 }, before)
            }
        } else {
            self
        }
    }
}
