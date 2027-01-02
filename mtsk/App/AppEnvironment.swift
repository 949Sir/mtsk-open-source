//
//  AppEnvironment.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation
import UIKit

extension Notification.Name {
    static let bookshelfDidChange = Notification.Name("bookshelf.didChange")
    static let readerFontDidChange = Notification.Name("reader.font.didChange")
    static let lanReadingProgressDidSync = Notification.Name("lanReading.progressDidSync")
}

/// 局域网协同（网页 / KOReader）写入阅读进度后的广播载荷，供前台阅读器实时同步跳转。
struct LANExternalProgressSyncEvent: Equatable, Sendable {
    let bookID: String
    let isLocal: Bool
    let chapterIndex: Int
    let chapterTitle: String
    let textOffset: Int

    var chapterURL: String = ""
    /// 在线书已提交的书源 ID 与目录版本指纹（本地书为 `nil`）。
    var sourceID: String? = nil
    var catalogVersion: String? = nil

    init(
        bookID: String,
        isLocal: Bool,
        chapterIndex: Int,
        chapterTitle: String,
        textOffset: Int,
        chapterURL: String = "",
        sourceID: String? = nil,
        catalogVersion: String? = nil
    ) {
        self.bookID = bookID
        self.isLocal = isLocal
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        self.textOffset = textOffset
        self.chapterURL = chapterURL
        self.sourceID = Self.normalizedOptional(sourceID)
        self.catalogVersion = Self.normalizedOptional(catalogVersion)
    }

    func resolveChapter(in chapters: [ChapterItem]) -> ChapterItem? {
        if !chapterURL.isEmpty {
            let matches = chapters.filter { !$0.isVolume && $0.url == chapterURL }
            return matches.count == 1 ? matches[0] : nil
        }
        // Older notifications use the visible LAN catalog, which omits volume headings.
        let visible = LANOnlineReading.visibleChapters(from: chapters)
        return visible.indices.contains(chapterIndex) ? visible[chapterIndex] : nil
    }

    var displayChapterTitle: String {
        let trimmed = chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "第 \(chapterIndex + 1) 章" : trimmed
    }

    private static let bookIDKey = "bookID"
    private static let isLocalKey = "isLocal"
    private static let chapterIndexKey = "chapterIndex"
    private static let chapterTitleKey = "chapterTitle"
    private static let chapterURLKey = "chapterURL"
    private static let sourceIDKey = "sourceID"
    private static let catalogVersionKey = "catalogVersion"
    private static let textOffsetKey = "textOffset"

    private static func normalizedOptional(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func post(_ event: LANExternalProgressSyncEvent, center: NotificationCenter = .default) {
        var userInfo: [AnyHashable: Any] = [
            bookIDKey: event.bookID,
            isLocalKey: event.isLocal,
            chapterIndexKey: event.chapterIndex,
            chapterTitleKey: event.chapterTitle,
            chapterURLKey: event.chapterURL,
            textOffsetKey: event.textOffset
        ]
        if let sourceID = event.sourceID { userInfo[sourceIDKey] = sourceID }
        if let catalogVersion = event.catalogVersion { userInfo[catalogVersionKey] = catalogVersion }
        center.post(
            name: .lanReadingProgressDidSync,
            object: event.bookID,
            userInfo: userInfo
        )
    }

    static func decode(from notification: Notification) -> LANExternalProgressSyncEvent? {
        guard let userInfo = notification.userInfo,
              let bookID = (userInfo[bookIDKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bookID.isEmpty,
              let isLocal = userInfo[isLocalKey] as? Bool,
              let chapterIndex = userInfo[chapterIndexKey] as? Int,
              let textOffset = userInfo[textOffsetKey] as? Int else {
            return nil
        }
        return LANExternalProgressSyncEvent(
            bookID: bookID,
            isLocal: isLocal,
            chapterIndex: chapterIndex,
            chapterTitle: userInfo[chapterTitleKey] as? String ?? "",
            textOffset: max(0, textOffset),
            chapterURL: userInfo[chapterURLKey] as? String ?? "",
            sourceID: userInfo[sourceIDKey] as? String,
            catalogVersion: userInfo[catalogVersionKey] as? String
        )
    }
}

/// 跨端实时进度同步任务协调器（在线与本地阅读器共用）：
/// 统一接管事件接入、待落盘旧进度取消、近当前位置判定、单调递增 `generation` 与独立 `token` 保护，
/// 避免近当前位置事件绕过代次递增让在途旧任务落页，也避免已取消旧任务从暂停点恢复退出时清空新任务锁或覆写临时状态。
@MainActor
final class LANExternalSyncCoordinator {
    static let nearCurrentOffsetTolerance = 16

    struct TaskContext {
        let isCurrent: @MainActor () -> Bool
        /// 标记当前同步任务已提交临时目录、章节或渲染状态变更，
        /// 强制后续近当前位置事件走完整确认路径而不能直接免导航跳过。
        let markTransientStateCommitted: @MainActor () -> Void
        /// 标记当前最新同步事件已将界面/目录状态确认到位，清除未确认的临时状态标记。
        let markStateConfirmed: @MainActor () -> Void
    }

    enum IntakeAction: Equatable {
        case skipNavigation
        case notifyOnly
        case scheduleNavigation
    }

    private(set) var generation: UInt64 = 0
    private var activeToken: UUID?
    private var activeTask: Task<Void, Never>?
    private(set) var hasUnconfirmedTransientState = false

    var isApplyingExternalSync: Bool { activeToken != nil }
    var canPersistLocalProgress: Bool { !isApplyingExternalSync }

    @discardableResult
    func schedule(
        _ operation: @escaping @MainActor (_ isCurrent: @escaping @MainActor () -> Bool) async -> Void
    ) -> UUID {
        scheduleWithContext { context in
            await operation(context.isCurrent)
        }
    }

    @discardableResult
    func scheduleWithContext(
        _ operation: @escaping @MainActor (TaskContext) async -> Void
    ) -> UUID {
        activeTask?.cancel()
        generation &+= 1
        let expectedGeneration = generation
        let token = UUID()
        activeToken = token
        let isCurrent: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return !Task.isCancelled
                && self.generation == expectedGeneration
                && self.activeToken == token
        }
        let markTransientStateCommitted: @MainActor () -> Void = { [weak self] in
            self?.hasUnconfirmedTransientState = true
        }
        let markStateConfirmed: @MainActor () -> Void = { [weak self] in
            guard let self, isCurrent() else { return }
            self.hasUnconfirmedTransientState = false
        }
        let context = TaskContext(
            isCurrent: isCurrent,
            markTransientStateCommitted: markTransientStateCommitted,
            markStateConfirmed: markStateConfirmed
        )
        activeTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.activeToken == token {
                    self.activeToken = nil
                    self.activeTask = nil
                }
            }
            guard isCurrent() else { return }
            await operation(context)
        }
        return token
    }

    @discardableResult
    func handleOnlineEvent(
        event: LANExternalProgressSyncEvent,
        currentChapter: @escaping @MainActor () -> ChapterItem,
        chapters: @escaping @MainActor () -> [ChapterItem],
        currentTextOffset: () -> Int,
        isCurrentPageSettledOnCurrentChapter: () -> Bool,
        isBlockedByLocalMode: Bool,
        cancelPendingLocalSaves: () -> Void,
        prepareForNavigation: @escaping @MainActor () -> Void,
        refreshCatalog: @escaping @MainActor (
            _ preferredURL: String?,
            _ preferredTitle: String?,
            _ onCatalogCommitted: @escaping @MainActor () -> Void
        ) async -> Bool,
        jumpToChapter: @escaping @MainActor (_ chapter: ChapterItem) async -> Bool,
        applyOffsetOnCurrentChapter: @escaping @MainActor (
            _ textOffset: Int,
            _ isCurrent: @escaping @MainActor () -> Bool,
            _ markTransientStateCommitted: @escaping @MainActor () -> Void
        ) async -> Bool,
        isReaderStillActive: @escaping @MainActor () -> Bool,
        onNotifyOnly: @escaping @MainActor (_ summary: String) -> Void,
        onJumpFailed: @escaping @MainActor (_ summary: String) -> Void,
        onSynced: @escaping @MainActor (_ summary: String) -> Void
    ) -> IntakeAction {
        // 任何有效新同步事件必先取消待落盘旧进度，避免近当前位置或并发跳转期间覆盖远端细微偏移。
        cancelPendingLocalSaves()
        let summary = event.displayChapterTitle
        let initialResolution = LANOnlineChapterSyncResolver.resolve(
            event: event,
            currentChapter: currentChapter(),
            chapters: chapters()
        )

        if case .sourceMismatch = initialResolution {
            invalidateActiveTaskOnly()
            onNotifyOnly(summary)
            return .notifyOnly
        }
        if case .ambiguousIdentity = initialResolution {
            invalidateActiveTaskOnly()
            onNotifyOnly(summary)
            return .notifyOnly
        }

        // 仅当当前页稳定停留在目标章容差内、且前序同步未提交过未确认临时目录/渲染状态时才免导航跳过；
        // 跳过前仍须先递增代次并取消旧同步任务，阻止在途旧任务释放后落页。
        let isCleanNearCurrent: Bool
        if case .sameChapter = initialResolution,
           isCurrentPageSettledOnCurrentChapter(),
           abs(currentTextOffset() - event.textOffset) <= Self.nearCurrentOffsetTolerance {
            isCleanNearCurrent = true
        } else {
            isCleanNearCurrent = false
        }
        if isCleanNearCurrent && !hasUnconfirmedTransientState {
            invalidateActiveTaskOnly()
            return .skipNavigation
        }

        if isBlockedByLocalMode {
            invalidateActiveTaskOnly()
            onNotifyOnly(summary)
            return .notifyOnly
        }

        scheduleWithContext { context in
            prepareForNavigation()

            var resolution = LANOnlineChapterSyncResolver.resolve(
                event: event,
                currentChapter: currentChapter(),
                chapters: chapters()
            )
            if case .needsCatalogRefresh = resolution {
                let preferredURL = event.chapterURL.trimmingCharacters(in: .whitespacesAndNewlines)
                _ = await refreshCatalog(
                    preferredURL.isEmpty ? nil : preferredURL,
                    event.chapterTitle,
                    context.markTransientStateCommitted
                )
                guard context.isCurrent(), isReaderStillActive() else { return }
                resolution = LANOnlineChapterSyncResolver.resolve(
                    event: event,
                    currentChapter: currentChapter(),
                    chapters: chapters()
                )
            }

            switch resolution {
            case .sameChapter:
                break
            case .jumpToChapter(let chapter):
                let opened = await jumpToChapter(chapter)
                guard context.isCurrent(), isReaderStillActive() else { return }
                let landed = currentChapter()
                let currentChapters = chapters()
                let sameIDCount = currentChapters.filter { !$0.isVolume && $0.id == chapter.id }.count
                let urlUnique = currentChapters.filter {
                    !$0.isVolume
                        && (landed.sourceID.isEmpty || $0.sourceID.isEmpty || $0.sourceID == landed.sourceID)
                        && chapterURLMatches($0.url, chapter.url)
                }.count == 1
                let landedMatchesTarget: Bool
                if sameIDCount > 1 {
                    // 底层 ChapterItem.id 不唯一时，ReaderStore 无法安全区分同 id 目录项，绝不误判落页成功。
                    landedMatchesTarget = false
                } else if urlUnique {
                    landedMatchesTarget = landed.id == chapter.id || chapterURLMatches(landed.url, chapter.url)
                } else {
                    landedMatchesTarget = landed.id == chapter.id
                        && landed.index == chapter.index
                        && normalizedBookMatchText(landed.title) == normalizedBookMatchText(chapter.title)
                }
                guard opened, landedMatchesTarget else {
                    onJumpFailed(summary)
                    return
                }
                context.markTransientStateCommitted()
            case .needsCatalogRefresh, .sourceMismatch, .ambiguousIdentity:
                // 目录版本不一致、重复 URL 无法消歧或底层 ChapterItem.id 重复无法唯一寻址：
                // 仅提示，不跳章、不报告成功、不反写错误进度。
                onNotifyOnly(summary)
                return
            }

            guard context.isCurrent(), isReaderStillActive() else { return }
            let applied = await applyOffsetOnCurrentChapter(
                event.textOffset,
                context.isCurrent,
                context.markTransientStateCommitted
            )
            guard applied, context.isCurrent(), isReaderStillActive() else { return }
            context.markStateConfirmed()
            onSynced(summary)
        }
        return .scheduleNavigation
    }

    @discardableResult
    func handleLocalEvent(
        event: LANExternalProgressSyncEvent,
        currentChapterIndex: () -> Int,
        currentTextOffset: () -> Int?,
        isCurrentChapterSettled: () -> Bool,
        isBlockedByLocalMode: Bool,
        cancelPendingLocalSaves: () -> Void,
        prepareForNavigation: @escaping @MainActor () -> Void,
        prepareChapter: @escaping @MainActor (
            _ chapterIndex: Int,
            _ onTransientStateCommitted: @escaping @MainActor () -> Void
        ) async -> Bool,
        applyChapterAndOffset: @escaping @MainActor (
            _ chapterIndex: Int,
            _ textOffset: Int,
            _ markTransientStateCommitted: @escaping @MainActor () -> Void
        ) -> Void,
        isReaderStillActive: @escaping @MainActor () -> Bool,
        onNotifyOnly: @escaping @MainActor (_ summary: String) -> Void,
        onJumpFailed: @escaping @MainActor (_ summary: String) -> Void,
        onSynced: @escaping @MainActor (_ summary: String) -> Void
    ) -> IntakeAction {
        // 任何有效新同步事件必先取消待落盘旧进度，避免近当前位置或并发跳转期间覆盖远端细微偏移。
        cancelPendingLocalSaves()
        let summary = event.displayChapterTitle

        let isCleanNearCurrent: Bool
        if currentChapterIndex() == event.chapterIndex,
           let offset = currentTextOffset(),
           abs(offset - event.textOffset) <= Self.nearCurrentOffsetTolerance,
           isCurrentChapterSettled() {
            isCleanNearCurrent = true
        } else {
            isCleanNearCurrent = false
        }

        if isCleanNearCurrent && !hasUnconfirmedTransientState {
            invalidateActiveTaskOnly()
            return .skipNavigation
        }

        if isBlockedByLocalMode {
            invalidateActiveTaskOnly()
            onNotifyOnly(summary)
            return .notifyOnly
        }

        scheduleWithContext { context in
            prepareForNavigation()
            let ready = await prepareChapter(event.chapterIndex, context.markTransientStateCommitted)
            guard context.isCurrent(), isReaderStillActive() else { return }
            guard ready else {
                onJumpFailed(summary)
                return
            }
            applyChapterAndOffset(event.chapterIndex, event.textOffset, context.markTransientStateCommitted)
            guard context.isCurrent(), isReaderStillActive() else { return }
            context.markStateConfirmed()
            onSynced(summary)
        }
        return .scheduleNavigation
    }

    func cancelAll() {
        invalidateActiveTaskOnly()
        hasUnconfirmedTransientState = false
    }

    private func invalidateActiveTaskOnly() {
        generation &+= 1
        activeToken = nil
        activeTask?.cancel()
        activeTask = nil
    }
}

/// 在线阅读器跨端同步的稳定章节身份与目录版本解析器：
/// 复用 `LANOnlineReading.catalogRevision` 校验目录版本，优先按 `(sourceID, chapterURL)` 唯一匹配，
/// 防止两端目录增删、重排或同源重复/归一化同 URL 时按漂移下标错跳或误判同章。
enum LANOnlineChapterSyncResolver {
    enum Resolution: Equatable {
        case sameChapter(ChapterItem)
        case jumpToChapter(ChapterItem)
        case needsCatalogRefresh
        case sourceMismatch
        /// 同源目录存在完全相同的 `ChapterItem.id`（`sourceID`/`bookUrl`/`url` 全同），
        /// 底层 `ReaderStore` 无法按 `id` 安全切换或寻址该目录项，必须拒绝跳转并仅提示。
        case ambiguousIdentity
    }

    nonisolated static func catalogVersion(for chapters: [ChapterItem]) -> String {
        LANOnlineReading.catalogRevision(LANOnlineReading.visibleChapters(from: chapters))
    }

    static func resolve(
        event: LANExternalProgressSyncEvent,
        currentChapter: ChapterItem,
        chapters: [ChapterItem]
    ) -> Resolution {
        if let eventSourceID = event.sourceID,
           !currentChapter.sourceID.isEmpty,
           eventSourceID != currentChapter.sourceID {
            return .sourceMismatch
        }

        let hasUniqueAddressableID: (ChapterItem) -> Bool = { target in
            chapters.filter { !$0.isVolume && $0.id == target.id }.count == 1
        }
        let unaddressableResolution: () -> Resolution = {
            if let eventVersion = event.catalogVersion,
               eventVersion == catalogVersion(for: chapters) {
                return .ambiguousIdentity
            }
            return .needsCatalogRefresh
        }

        let trimmedURL = event.chapterURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedURL.isEmpty {
            let sourceMatches: (ChapterItem) -> Bool = { chapter in
                guard let eventSourceID = event.sourceID, !chapter.sourceID.isEmpty else { return true }
                return chapter.sourceID == eventSourceID
            }
            let isSameDisambiguatedChapter: (ChapterItem) -> Bool = { candidate in
                candidate.id == currentChapter.id
                    && candidate.index == currentChapter.index
                    && normalizedBookMatchText(candidate.title) == normalizedBookMatchText(currentChapter.title)
            }
            let candidates = chapters.filter {
                !$0.isVolume && sourceMatches($0) && chapterURLMatches($0.url, trimmedURL)
            }
            if candidates.count == 1, let matched = candidates.first {
                guard hasUniqueAddressableID(matched) else {
                    return unaddressableResolution()
                }
                // 先确认 URL 在同源目录中唯一，再允许命中当前章 URL 快路径
                // （兼容旧快照缺少 bookUrl 或仅规范化差异导致的 id 不同）。
                if matched.id == currentChapter.id {
                    return .sameChapter(currentChapter)
                }
                let normalizedMatchedTitle = normalizedBookMatchText(matched.title)
                let normalizedCurrentTitle = normalizedBookMatchText(currentChapter.title)
                let titlesCompatible = normalizedMatchedTitle.isEmpty
                    || normalizedCurrentTitle.isEmpty
                    || normalizedMatchedTitle == normalizedCurrentTitle
                if sourceMatches(currentChapter),
                   chapterURLMatches(currentChapter.url, trimmedURL),
                   titlesCompatible {
                    return .sameChapter(currentChapter)
                }
                return .jumpToChapter(matched)
            }
            if candidates.count > 1 {
                // 同源目录出现重复或归一化后相同的 URL：底层正文请求的磁盘缓存与在途键都按
                // 归一化 URL 寻址（ChapterCacheEntry.id / ChapterContentInFlightStore.key），
                // 不同原始 URL 的章节无法保证正文身份可区分，因此不得跨章跳转；
                // 仅在目标唯一命中当前章自身时允许视为同章，其余一律拒跳/仅提示。
                let normalizedEventTitle = normalizedBookMatchText(event.chapterTitle)
                let titleMatches = normalizedEventTitle.isEmpty
                    ? []
                    : candidates.filter { normalizedBookMatchText($0.title) == normalizedEventTitle }
                if titleMatches.count == 1, let matched = titleMatches.first {
                    guard hasUniqueAddressableID(matched) else {
                        return unaddressableResolution()
                    }
                    if isSameDisambiguatedChapter(matched) {
                        return .sameChapter(currentChapter)
                    }
                    return unaddressableResolution()
                }
                if let eventVersion = event.catalogVersion,
                   eventVersion == catalogVersion(for: chapters) {
                    let visible = LANOnlineReading.visibleChapters(from: chapters)
                    if visible.indices.contains(event.chapterIndex) {
                        let exact = visible[event.chapterIndex]
                        let matchesCandidate = candidates.contains {
                            $0.id == exact.id
                                && $0.index == exact.index
                                && normalizedBookMatchText($0.title) == normalizedBookMatchText(exact.title)
                        }
                        let normalizedExactTitle = normalizedBookMatchText(exact.title)
                        let titleCompatible = normalizedEventTitle.isEmpty
                            || normalizedExactTitle.isEmpty
                            || normalizedEventTitle == normalizedExactTitle
                        if matchesCandidate && titleCompatible {
                            guard hasUniqueAddressableID(exact) else {
                                return .ambiguousIdentity
                            }
                            if isSameDisambiguatedChapter(exact) {
                                return .sameChapter(currentChapter)
                            }
                            return .ambiguousIdentity
                        }
                    }
                }
                return .needsCatalogRefresh
            }
            return .needsCatalogRefresh
        }

        // 兼容未携带 chapterURL 的旧事件：若携带了目录版本且与本机不一致，不得盲信下标。
        if let eventVersion = event.catalogVersion,
           eventVersion != catalogVersion(for: chapters) {
            return .needsCatalogRefresh
        }
        guard let indexed = event.resolveChapter(in: chapters) else {
            return .needsCatalogRefresh
        }
        let normalizedEventTitle = normalizedBookMatchText(event.chapterTitle)
        let normalizedIndexedTitle = normalizedBookMatchText(indexed.title)
        if !normalizedEventTitle.isEmpty,
           !normalizedIndexedTitle.isEmpty,
           normalizedEventTitle != normalizedIndexedTitle {
            return .needsCatalogRefresh
        }
        guard hasUniqueAddressableID(indexed) else {
            return unaddressableResolution()
        }
        // 所有跳章路径共用正文地址唯一性 guard：旧事件即使未携带 chapterURL，也不能绕过
        // 归一化同 URL 拒绝跨章跳转的约束（磁盘缓存/在途请求按归一化 URL 寻址，正文身份不可区分）。
        let contentAddressSiblings = chapters.filter { chapter in
            !chapter.isVolume
                && (chapter.sourceID.isEmpty || indexed.sourceID.isEmpty || chapter.sourceID == indexed.sourceID)
                && chapterURLMatches(chapter.url, indexed.url)
        }
        if contentAddressSiblings.count > 1 {
            let isCurrentChapter = indexed.id == currentChapter.id
                && indexed.index == currentChapter.index
                && normalizedIndexedTitle == normalizedBookMatchText(currentChapter.title)
            return isCurrentChapter ? .sameChapter(currentChapter) : unaddressableResolution()
        }
        return indexed.id == currentChapter.id ? .sameChapter(currentChapter) : .jumpToChapter(indexed)
    }
}

/// 书架变更通知的事件语义，用于区分单书进度更新、单书增改/移除与批量重载。
/// 未携带事件载荷的旧通知按 `.bulkReload` 兜底，保持向后兼容。
enum BookshelfChangeEvent: Equatable, Sendable {
    case progressUpdated(bookID: String)
    case bookUpserted(bookID: String)
    case bookRemoved(bookID: String)
    case bulkReload

    private static let kindKey = "bookshelfChangeKind"
    private static let bookIDKey = "bookID"

    static func post(_ event: BookshelfChangeEvent, center: NotificationCenter = .default) {
        switch event {
        case .progressUpdated(let bookID):
            center.post(
                name: .bookshelfDidChange,
                object: bookID,
                userInfo: [kindKey: "progressUpdated", bookIDKey: bookID]
            )
        case .bookUpserted(let bookID):
            center.post(
                name: .bookshelfDidChange,
                object: bookID,
                userInfo: [kindKey: "bookUpserted", bookIDKey: bookID]
            )
        case .bookRemoved(let bookID):
            center.post(
                name: .bookshelfDidChange,
                object: bookID,
                userInfo: [kindKey: "bookRemoved", bookIDKey: bookID]
            )
        case .bulkReload:
            center.post(
                name: .bookshelfDidChange,
                object: nil,
                userInfo: [kindKey: "bulkReload"]
            )
        }
    }

    static func decode(from notification: Notification) -> BookshelfChangeEvent {
        let kind = notification.userInfo?[kindKey] as? String
        let bookID = (notification.userInfo?[bookIDKey] as? String ?? notification.object as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case "progressUpdated":
            if let bookID, !bookID.isEmpty { return .progressUpdated(bookID: bookID) }
            return .bulkReload
        case "bookUpserted":
            if let bookID, !bookID.isEmpty { return .bookUpserted(bookID: bookID) }
            return .bulkReload
        case "bookRemoved":
            if let bookID, !bookID.isEmpty { return .bookRemoved(bookID: bookID) }
            return .bulkReload
        case "bulkReload":
            return .bulkReload
        default:
            return .bulkReload
        }
    }

    var affectedBookID: String? {
        switch self {
        case .progressUpdated(let id), .bookUpserted(let id), .bookRemoved(let id):
            return id
        case .bulkReload:
            return nil
        }
    }

    /// 是否可能影响「搜索结果是否在书架」的成员集合或书名/作者键。
    var affectsMembershipOrIdentity: Bool {
        switch self {
        case .progressUpdated:
            return false
        case .bookUpserted, .bookRemoved, .bulkReload:
            return true
        }
    }
}

enum BuildFlavor: String, Codable, Sendable {
    case capability
    case `public`
}

struct SiteSpecificWebViewRule: Hashable, Sendable {
    let hostContains: [String]
    let actionIDs: [String]
    let skipURLContains: [String]
    let defaultWebViewJs: String
    let minimumDelay: TimeInterval
    let finishOnCommit: Bool

    init(
        hostContains: [String],
        actionIDs: [String],
        skipURLContains: [String] = [],
        defaultWebViewJs: String = "document.documentElement.outerHTML",
        minimumDelay: TimeInterval = 0,
        finishOnCommit: Bool = false
    ) {
        self.hostContains = hostContains
        self.actionIDs = actionIDs
        self.skipURLContains = skipURLContains
        self.defaultWebViewJs = defaultWebViewJs
        self.minimumDelay = minimumDelay
        self.finishOnCommit = finishOnCommit
    }

    func matches(descriptorURL: String, actionID: String, actionHost: String) -> Bool {
        let loweredURL = descriptorURL.lowercased()
        if skipURLContains.contains(where: { loweredURL.contains($0.lowercased()) }) {
            return false
        }

        if !actionIDs.isEmpty,
           !actionIDs.contains(where: { $0.caseInsensitiveCompare(actionID) == .orderedSame }) {
            return false
        }

        let resolvedHost = URL(string: descriptorURL)?.host?.lowercased()
            ?? URL(string: actionHost)?.host?.lowercased()
            ?? ""
        return hostContains.isEmpty
            || hostContains.contains { resolvedHost.contains($0.lowercased()) }
    }

    static let defaultRules: [SiteSpecificWebViewRule] = [
        SiteSpecificWebViewRule(
            hostContains: ["linovelib.com", "bilinovel.com"],
            actionIDs: ["chapterList"],
            skipURLContains: ["/api/"],
            minimumDelay: 5,
            finishOnCommit: true
        )
    ]
}

struct AppEnvironment: Sendable {
    let buildFlavor: BuildFlavor
    let maxSearchConcurrency: Int
    let maxChapterPageCount: Int
    let requestTimeout: TimeInterval
    let javaScriptTimeout: TimeInterval
    let siteSpecificWebViewRules: [SiteSpecificWebViewRule]

    init(
        buildFlavor: BuildFlavor,
        maxSearchConcurrency: Int,
        maxChapterPageCount: Int,
        requestTimeout: TimeInterval,
        javaScriptTimeout: TimeInterval,
        siteSpecificWebViewRules: [SiteSpecificWebViewRule] = SiteSpecificWebViewRule.defaultRules
    ) {
        self.buildFlavor = buildFlavor
        self.maxSearchConcurrency = maxSearchConcurrency
        self.maxChapterPageCount = maxChapterPageCount
        self.requestTimeout = requestTimeout
        self.javaScriptTimeout = javaScriptTimeout
        self.siteSpecificWebViewRules = siteSpecificWebViewRules
    }

    var allowsInsecureHTTP: Bool {
        buildFlavor == .capability
    }

    /// 书源流量不校验证书，与 Android Legado 对齐：它的 OkHttp 客户端全局装的是
    /// `SSLHelper.unsafeSSLSocketFactory + unsafeTrustManager + unsafeHostnameVerifier`
    /// （`HttpHelper.kt:63-66`），所有书源请求都不校验证书。
    ///
    /// 之前只有 capability 构建放开，证书过期/自签的站点在正式版直接连不上：2026-10-24 的
    /// 86 源实测里，m.manhuatai.com、m.iyouman.com、www.8kana.com 普通校验全部失败，
    /// 关掉校验就是 200/301（docs/SOURCE_PACK_COMPATIBILITY_2026-10-24.md）。用户据此决定对齐 Legado。
    ///
    /// 范围仅限书源流量（`LegadoHTTPTransport` 与 JS 桥接的原生会话）；App 自身的更新检查、
    /// WebDAV 备份等不走这条链路，仍按系统默认校验。
    var allowsInsecureCertificates: Bool { true }

    static let current = AppEnvironment(
        buildFlavor: {
            #if DEBUG
            return .capability
            #else
            return .public
            #endif
        }(),
        // 与 Legado 默认 threadCount 一致。iPhone SE（A9，双核）实测 86 源搜索：9 → 约 92 秒，
        // 32 → 约 49 秒，结果数和失败数不变。约一半的源是死源，每个都占着一个并发位等超时；
        // 同步 JS 仍由 `SourcePipelineAdmission` 按核数限流，所以调高不会压垮 CPU。
        maxSearchConcurrency: 32,
        maxChapterPageCount: 5,
        requestTimeout: 60,
        javaScriptTimeout: 3
    )
}

enum BookshelfSortMode: String, CaseIterable, Identifiable {
    case mixed = "3"
    case readingTime = "0"
    case addedTime = "1"
    case updateTime = "2"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .readingTime:
            return String(localized: "按阅读时间")
        case .addedTime:
            return String(localized: "按添加时间")
        case .updateTime:
            return String(localized: "按更新时间")
        case .mixed:
            return String(localized: "综合排序")
        }
    }

    static func fromPersistedValue(_ value: String?) -> BookshelfSortMode {
        BookshelfSortMode(rawValue: value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? .mixed
    }
}

enum BookshelfUpdatePolicy: String, CaseIterable, Identifiable {
    case disabled = "0"
    case onLaunch = "-1"
    case everyTenMinutes = "600"
    case everyHalfHour = "1800"
    case everyHour = "3600"
    case everyDay = "86400"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .disabled:
            return String(localized: "不自动更新")
        case .onLaunch:
            return String(localized: "启动App时更新")
        case .everyTenMinutes:
            return String(localized: "十分钟更新一次")
        case .everyHalfHour:
            return String(localized: "半小时更新一次")
        case .everyHour:
            return String(localized: "一个小时更新一次")
        case .everyDay:
            return String(localized: "二十四小时更新一次")
        }
    }

    static func fromPersistedValue(_ value: String?) -> BookshelfUpdatePolicy {
        BookshelfUpdatePolicy(rawValue: value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? .everyHalfHour
    }

    /// 追更提醒 PR1：后台定时检查的间隔。`disabled`/`onLaunch` 不参与后台调度——
    /// 选了这两项时，追更只在打开本书或手动下拉书架时发生，不会被系统唤醒到后台检查。
    var backgroundRefreshInterval: TimeInterval? {
        switch self {
        case .disabled, .onLaunch: return nil
        case .everyTenMinutes, .everyHalfHour, .everyHour, .everyDay: return TimeInterval(rawValue)
        }
    }
}

enum ReaderChineseConversionMode: Int, CaseIterable, Identifiable {
    case original = 0
    case simplified = 1
    case traditional = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .original:
            return String(localized: "保持原文")
        case .simplified:
            return String(localized: "简体")
        case .traditional:
            return String(localized: "繁体")
        }
    }
}

enum ReaderStatusBarMode: Int, CaseIterable, Identifiable {
    case hidden = 0
    case light = 1
    case dark = 3
    case automatic = 4

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .hidden:
            return String(localized: "不显示")
        case .light:
            return String(localized: "白色状态栏")
        case .dark:
            return String(localized: "黑色状态栏")
        case .automatic:
            return String(localized: "随背景")
        }
    }
}

enum ReaderPopGestureMode: Int, CaseIterable, Identifiable {
    case disabled = 0
    case guarded = 1
    case always = 2

    static let comicPopGestureKey = "cr_popGestureType"

    /// 旧的侧滑偏好只迁移到漫画，小说动作完全由四向手势决定。
    static func migrateComicPopGestureIfNeeded(defaults: UserDefaults = .standard) {
        if defaults.object(forKey: comicPopGestureKey) == nil,
           let legacy = defaults.object(forKey: "r_popGestureType") as? Int {
            defaults.set(legacy, forKey: comicPopGestureKey)
        }
    }

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .disabled:
            return String(localized: "禁用")
        case .guarded:
            return String(localized: "工具栏显示后返回")
        case .always:
            return String(localized: "始终允许边缘返回")
        }
    }
}

struct ReaderFontOption: Identifiable, Hashable {
    let title: String
    let fontName: String
    let detail: String
    let previewImage: String?

    var id: String { fontName }

    var isAvailable: Bool { fontName.isEmpty || !Self.normalizedFontName(fontName).isEmpty }

    static let presets: [ReaderFontOption] = [
        ReaderFontOption(title: String(localized: "系统默认"), fontName: "", detail: String(localized: "常规"), previewImage: nil),
        ReaderFontOption(title: String(localized: "苹方"), fontName: "PingFangSC-Regular", detail: String(localized: "常规"), previewImage: "PingFangSC-Regular"),
        ReaderFontOption(title: String(localized: "宋体"), fontName: "STSong", detail: String(localized: "华文"), previewImage: "STSong"),
        ReaderFontOption(title: String(localized: "细黑"), fontName: "STXihei", detail: String(localized: "华文"), previewImage: "STXihei"),
        ReaderFontOption(title: String(localized: "楷体"), fontName: "STKaiti", detail: String(localized: "华文"), previewImage: "STKaiti"),
        ReaderFontOption(title: String(localized: "隶变"), fontName: "STLibianSC-Regular", detail: String(localized: "华文"), previewImage: "STLibianSC-Regular"),
        ReaderFontOption(title: String(localized: "圆体"), fontName: "STYuanti-SC-Regular", detail: String(localized: "华文"), previewImage: "STYuanti-SC-Regular"),
        ReaderFontOption(title: String(localized: "兰亭"), fontName: "FZLTXHK--GBK1-0", detail: String(localized: "方正"), previewImage: "FZLTXHK--GBK1-0"),
        ReaderFontOption(title: String(localized: "翩翩体"), fontName: "HanziPenSC-W3", detail: String(localized: "华康"), previewImage: "HanziPenSC-W3"),
        ReaderFontOption(title: String(localized: "娃娃体"), fontName: "DFWaWaSC-W5", detail: String(localized: "华康"), previewImage: "DFWaWaSC-W5"),
        ReaderFontOption(title: String(localized: "手札体"), fontName: "HannotateSC-W5", detail: String(localized: "华康"), previewImage: "HannotateSC-W5"),
        ReaderFontOption(title: String(localized: "雅痞体"), fontName: "YuppySC-Regular", detail: String(localized: "蒙纳"), previewImage: "YuppySC-Regular"),
        ReaderFontOption(title: String(localized: "凌慧体"), fontName: "MLingWaiMedium-SC", detail: String(localized: "蒙纳"), previewImage: "MLingWaiMedium-SC")
    ]

    static func title(for fontName: String) -> String {
        presets.first(where: { $0.fontName == normalizedFontName(fontName) })?.title
            ?? (normalizedFontName(fontName).isEmpty ? String(localized: "系统默认") : fontName)
    }

    static func normalizedFontName(_ fontName: String) -> String {
        switch fontName {
        case "STHeitiSC-Light":
            return UIFont(name: "STXihei", size: 20) != nil ? "STXihei" : ""
        default:
            return !fontName.isEmpty && UIFont(name: fontName, size: 20) != nil ? fontName : ""
        }
    }
}
