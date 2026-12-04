//
//  GalleryCommentsView.swift
//  ehviewer apple
//
//  评论列表页面 (对齐 Android GalleryCommentsScene)
//

import SwiftUI
import EhModels
import EhAPI
import EhCookie
import EhSettings
import Translation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct GalleryCommentsView: View {
    let gid: Int64
    let token: String
    let apiUid: Int64
    let apiKey: String
    let initialComments: [GalleryComment]
    let hasMore: Bool
    var onCommentsChange: ((GalleryCommentList) async -> Void)? = nil
    var onClose: (() -> Void)? = nil
    
    @State private var vm = GalleryCommentsViewModel()
    @State private var commentText = ""
    @State private var linkedGallery: GalleryInfo?
    @State private var translationText = ""
    @State private var showsTranslation = false
    @State private var dockedKeyboardHeight: CGFloat = 0
    @Environment(\.responsiveLayout) private var responsiveLayout

    private var isPadDevice: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad || responsiveLayout.horizontalSizeClass == .regular
        #else
        false
        #endif
    }

    private var horizontalContentInset: CGFloat {
        responsiveLayout.horizontalSizeClass == .regular
            && (responsiveLayout.height > responsiveLayout.width
                || AppSettings.shared.wideScreenListMode == 1) ? 24 : 0
    }
    
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(vm.comments.indices, id: \.self) { index in
                    let comment = vm.comments[index]
                    commentRow(comment)
                    
                    if index < vm.comments.index(before: vm.comments.endIndex) {
                        Divider()
                            .padding(.leading)
                    }
                }
                
                // 加载更多
                if vm.hasMore {
                    Button {
                        Task { await vm.loadAllComments(gid: gid, token: token) }
                    } label: {
                        HStack {
                            if vm.isLoading {
                                ProgressView()
                                    .scaleEffect(0.8)
                            }
                            Text(AppLocalization.localized(vm.isLoading ? "加载中..." : "加载全部评论"))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color(.tertiarySystemFill))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .padding()
                    .disabled(vm.isLoading)
                }
            }
            .padding(.horizontal, horizontalContentInset)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .navigationTitle("评论 (\(vm.comments.count)\(vm.hasMore ? "+" : ""))")
        .centeredSecondaryNavigationTitle()
        .navigationDestination(item: $linkedGallery) { gallery in
            GalleryDetailView(gallery: gallery)
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        #endif
        .translationPresentation(
            isPresented: $showsTranslation,
            text: translationText
        )
        .task(id: gid) {
            vm.setInitialComments(initialComments, hasMore: hasMore)
            vm.isSignedIn = EhCookieManager.shared.isSignedIn
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            commentComposer
                .padding(.horizontal, 12 + horizontalContentInset)
                .padding(.bottom, 10 + (isPadDevice ? dockedKeyboardHeight : 0))
        }
        #if os(iOS)
        .ignoresSafeArea(isPadDevice ? .keyboard : [], edges: .bottom)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { notification in
            guard isPadDevice else { return }
            updateDockedKeyboardHeight(from: notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            guard isPadDevice else { return }
            dockedKeyboardHeight = 0
        }
        #endif
        .alert("评论操作失败", isPresented: Binding(
            get: { vm.errorMessage != nil },
            set: { if !$0 { vm.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { vm.errorMessage = nil }
        } message: {
            Text(vm.errorMessage ?? "未知错误")
        }
    }

    @ViewBuilder
    private var commentComposer: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    if vm.isSignedIn {
                        TextField("撰写评论（支持 BBCode）", text: $commentText, axis: .vertical)
                            .textFieldStyle(.plain)
                            .lineLimit(1...3)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 38)

                        Button {
                            let submittedText = commentText
                            Task {
                                if let updated = await vm.postComment(
                                    submittedText,
                                    gid: gid,
                                    token: token
                                ) {
                                    commentText = ""
                                    await onCommentsChange?(updated)
                                }
                            }
                        } label: {
                            if vm.isPostingComment {
                                ProgressView()
                                    .controlSize(.small)
                                    #if os(iOS)
                                    .frame(width: 38, height: 38)
                                    #else
                                    .frame(width: 70, height: 38)
                                    #endif
                            } else {
                                #if os(iOS)
                                Image(systemName: "paperplane.fill")
                                    .frame(width: 38, height: 38)
                                    .accessibilityLabel("发表评论")
                                #else
                                Label("发表评论", systemImage: "paperplane.fill")
                                    .padding(.horizontal, 12)
                                    .frame(height: 38)
                                #endif
                            }
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white)
                        #if os(iOS)
                        .glassEffect(.regular.tint(Color.accentColor).interactive(), in: .circle)
                        .frame(width: 38, height: 38)
                        #else
                        .glassEffect(.regular.tint(Color.accentColor).interactive(), in: .capsule)
                        .frame(height: 38)
                        #endif
                        .disabled(
                            vm.isPostingComment
                                || commentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    } else {
                        Label("登录后可发表评论", systemImage: "person.crop.circle.badge.exclamationmark")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                    }
                }
                .padding(5)
                .adaptiveGlassSurface(in: Capsule())
                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)

                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .adaptiveGlassSurface(in: Circle(), interactive: true)
                    .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                    .keyboardShortcut(.cancelAction)
                    .help("关闭")
                    .accessibilityLabel("关闭")
                }
            }
        }
    }
    
    // MARK: - 单条评论
    
    private func commentRow(_ comment: GalleryComment) -> some View {
        let attributedComment = vm.attributedText(for: comment)
        let plainComment = String(attributedComment.characters)

        return VStack(alignment: .leading, spacing: 8) {
            // 头部：用户名、时间、分数
            HStack {
                Text(comment.user)
                    .font(.subheadline.bold())
                
                Spacer()
                
                Text(GalleryTimestamp.localizedString(from: comment.time))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                
                if comment.score != 0 {
                    Text(comment.score > 0 ? "+\(comment.score)" : "\(comment.score)")
                        .font(.caption)
                        .foregroundStyle(comment.score > 0 ? .green : .red)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(comment.score > 0 ? Color.green.opacity(0.1) : Color.red.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            }
            
            // 评论内容 (HTML 转纯文本，完整显示)
            Text(attributedComment)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .contextMenu {
                    Button {
                        copyComment(plainComment)
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                    }

                    ShareLink(item: plainComment) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }

                    Divider()

                    Button {
                        translationText = plainComment
                        showsTranslation = true
                    } label: {
                        Label("翻译", systemImage: "translate")
                    }
                }
                .environment(\.openURL, OpenURLAction { url in
                    guard let gallery = GalleryCommentLinks.gallery(from: url) else {
                        return .systemAction
                    }
                    linkedGallery = gallery
                    return .handled
                })
            
            // 投票按钮
            if comment.voteUpAble || comment.voteDownAble {
                HStack(spacing: 16) {
                    if comment.voteUpAble {
                        Button {
                            Task {
                                await vm.voteComment(
                                    apiUid: apiUid, apiKey: apiKey,
                                    gid: gid, token: token,
                                    commentId: comment.id,
                                    // EH toggles a comment vote when the same
                                    // direction is submitted again; `0` is not
                                    // a valid cancel request on all edge nodes.
                                    vote: 1
                                )
                            }
                        } label: {
                            if vm.isVoting(comment.id) {
                                ProgressView().controlSize(.small)
                            } else {
                                Label(AppLocalization.localized(comment.voteUpEd ? "取消赞同" : "赞同"), systemImage: comment.voteUpEd ? "hand.thumbsup.fill" : "hand.thumbsup")
                                    .font(.caption)
                            }
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)
                        .disabled(vm.isVoting(comment.id))
                    }
                    
                    if comment.voteDownAble {
                        Button {
                            Task {
                                await vm.voteComment(
                                    apiUid: apiUid, apiKey: apiKey,
                                    gid: gid, token: token,
                                    commentId: comment.id,
                                    vote: -1
                                )
                            }
                        } label: {
                            if vm.isVoting(comment.id) {
                                ProgressView().controlSize(.small)
                            } else {
                                Label(AppLocalization.localized(comment.voteDownEd ? "取消反对" : "反对"), systemImage: comment.voteDownEd ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                                    .font(.caption)
                            }
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)
                        .disabled(vm.isVoting(comment.id))
                    }
                }
            }
            
            // 编辑信息
            if let lastEdited = comment.lastEdited {
                Text("最后编辑：\(GalleryTimestamp.localizedString(from: lastEdited))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }

    #if os(iOS)
    /// 仅在 iPad 使用底部停靠键盘时抬升输入框；悬浮键盘（宽度明显小于窗口或未贴底）
    /// 返回 0，避免悬浮键盘出现或拖动时评论输入框跳动。
    private func updateDockedKeyboardHeight(from notification: Notification) {
        guard let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              let windowScene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = windowScene.keyWindow ?? windowScene.windows.first else {
            dockedKeyboardHeight = 0
            return
        }
        let windowBounds = window.bounds
        let frameInWindow = window.convert(endFrame, from: nil)
        let isFloatingKeyboard = frameInWindow.width < windowBounds.width - 40
            || frameInWindow.maxY < windowBounds.height - 20
        if isFloatingKeyboard {
            dockedKeyboardHeight = 0
        } else {
            let overlap = max(0, windowBounds.maxY - frameInWindow.minY - window.safeAreaInsets.bottom)
            dockedKeyboardHeight = overlap
        }
    }
    #endif

    private func copyComment(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

// MARK: - ViewModel

@Observable
@MainActor
final class GalleryCommentsViewModel {
    var comments: [GalleryComment] = []
    var hasMore = false
    var isLoading = false
    var isPostingComment = false
    var isSignedIn = false
    var errorMessage: String?
    private var votingCommentIDs: Set<Int64> = []

    @ObservationIgnored
    private var attributedBodies: [GalleryCommentTextKey: AttributedString] = [:]
    
    func setInitialComments(_ comments: [GalleryComment], hasMore: Bool) {
        rebuildPlainTextCache(for: comments)
        self.comments = comments
        self.hasMore = hasMore
    }

    func attributedText(for comment: GalleryComment) -> AttributedString {
        attributedBodies[GalleryCommentTextKey(comment)]
            ?? GalleryCommentLinks.attributedText(fromHTML: comment.comment)
    }

    func isVoting(_ commentId: Int64) -> Bool {
        votingCommentIDs.contains(commentId)
    }
    
    func loadAllComments(gid: Int64, token: String) async {
        guard !isLoading else { return }
        isLoading = true
        
        do {
            let result = try await EhAPI.shared.getAllComments(gid: gid, token: token)
            try Task.checkCancellation()
            rebuildPlainTextCache(for: result.comments)
            comments = result.comments
            hasMore = result.hasMore
            isLoading = false
        } catch is CancellationError {
            isLoading = false
        } catch {
            errorMessage = EhError.localizedMessage(for: error)
            isLoading = false
        }
    }

    @discardableResult
    func postComment(_ text: String, gid: Int64, token: String) async -> GalleryCommentList? {
        let comment = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSignedIn, !comment.isEmpty, !isPostingComment else { return nil }

        isPostingComment = true
        defer { isPostingComment = false }

        do {
            let site = AppSettings.shared.gallerySite
            let url = EhURL.galleryDetailUrl(gid: gid, token: token, site: site)
            let result = try await EhAPI.shared.commentGallery(url: url, comment: comment)
            rebuildPlainTextCache(for: result.comments)
            comments = result.comments
            hasMore = result.hasMore
            errorMessage = nil

            if var cachedDetail = GalleryCache.shared.getDetail(gid: gid) {
                cachedDetail.comments = result
                GalleryCache.shared.putDetail(cachedDetail)
            }
            Haptics.success()
            return result
        } catch {
            errorMessage = EhError.localizedMessage(for: error)
            return nil
        }
    }

    /// 评论投票 — 连通 EhAPI.voteComment (对齐 Android GalleryCommentsScene.voteComment)
    func voteComment(
        apiUid: Int64, apiKey: String,
        gid: Int64, token: String,
        commentId: Int64, vote: Int
    ) async {
        guard !votingCommentIDs.contains(commentId) else { return }
        votingCommentIDs.insert(commentId)
        defer { votingCommentIDs.remove(commentId) }

        do {
            var resolvedUid = apiUid
            var resolvedKey = apiKey

            // 详情缓存可能生成于登录前，此时评论仍可显示，但缓存中的 API
            // 凭据为空。投票前自动刷新详情，避免按钮看似可用却始终失败。
            if resolvedUid <= 0 || resolvedKey.isEmpty {
                let site = AppSettings.shared.gallerySite
                let url = EhURL.galleryDetailUrl(gid: gid, token: token, site: site)
                let detail = try await EhAPI.shared.getGalleryDetail(url: url)
                resolvedUid = detail.apiUid
                resolvedKey = detail.apiKey
            }

            guard resolvedUid > 0, !resolvedKey.isEmpty else {
                errorMessage = AppLocalization.localized("登录凭据不可用，请重新登录后再投票。")
                return
            }

            let result = try await EhAPI.shared.voteComment(
                apiUid: resolvedUid, apiKey: resolvedKey,
                gid: gid, token: token,
                commentId: commentId, commentVote: vote
            )
            // 更新本地评论状态
            if let idx = comments.firstIndex(where: { $0.id == commentId }) {
                comments[idx].score = result.score
                // vote == 1 → 用户点赞; vote == -1 → 用户点踩
                // result.vote: 服务端返回的最终投票状态 (1 = 已赞, -1 = 已踩, 0 = 取消)
                comments[idx].voteUpEd = result.vote == 1
                comments[idx].voteDownEd = result.vote == -1
            }
        } catch {
            errorMessage = EhError.localizedMessage(for: error)
        }
    }

    private func rebuildPlainTextCache(for comments: [GalleryComment]) {
        var cache: [GalleryCommentTextKey: AttributedString] = [:]
        cache.reserveCapacity(comments.count)

        for comment in comments {
            cache[GalleryCommentTextKey(comment)] = GalleryCommentLinks.attributedText(
                fromHTML: comment.comment
            )
        }
        attributedBodies = cache
    }
}

private struct GalleryCommentTextKey: Hashable {
    let id: Int64
    let body: String

    init(_ comment: GalleryComment) {
        id = comment.id
        body = comment.comment
    }
}



#Preview {
    NavigationStack {
        GalleryCommentsView(
            gid: 12345,
            token: "abc123",
            apiUid: -1,
            apiKey: "",
            initialComments: [],
            hasMore: true
        )
    }
}
