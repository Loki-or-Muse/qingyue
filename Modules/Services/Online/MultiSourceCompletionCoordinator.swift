import Combine
import Foundation

// MARK: - 多源补章接线（协调器 + 可见状态）
//
// 流程（qianliu 拍板，挚阅式）：
// 1. 搜书聚合已把同书多源合并成一个 `SearchBook`（`origins`）；详情页
//    加入书架 / 开始读时把 origins 交给这里留存，不再随搜索页销毁而丢。
// 2. 导入书架只登记状态（待阅读），不立刻整本抓取；读者开始读时
//    （`BookReaderContent.onAppear`）才后台启动编排器，不影响阅读。
// 3. 阅读中章节变化更新优先中心，编排器下一个并发槽位转去补读者脚下
//    附近的缺章；状态全程可见（详情页状态行 + 阅读器菜单栏小 pill），
//    不弹窗打断。
// 4. 状态与候选持久化：弱网/切后台/杀进程后状态显示为已中断，下次
//    打开阅读自动恢复（编排器靠缓存幂等续跑，进度以实际缓存重算）。
// 5. 全源失败降级：记明失败/配不上的源，指数冷却后才自动重试；读者
//    追上仍缺的章时可提前重试（有最小间隔，防连打源站）。

/// 一本书的补章状态，UI 直接读。计数语义与
/// `MultiSourceCompletionProgress` 一致；`filledChapters`/`filledBySource`
/// 是跨轮累计（来源归属），`settledChapters` 是当前确认完整的章数。
struct MultiSourceCompletionStatus: Codable, Equatable, Identifiable, Sendable {
    enum Phase: String, Codable, Sendable {
        /// 已导入书架、候选已留存，等开始阅读。
        case waitingToRead
        case queued
        case runningMain
        case filling
        /// 用户在详情页手动暂停，不自动恢复。
        case paused
        /// 进程被杀/切后台中断，下次打开阅读自动恢复。
        case interrupted
        case finished
        /// 备选源全失败或全配不上，仍缺章已标注，冷却后重试。
        case degraded
        case noCandidates
    }

    var bookId: UUID
    var phase: Phase
    var totalChapters: Int = 0
    var settledChapters: Int = 0
    var processedChapters: Int = 0
    /// 累计补齐章数（跨轮），等于 `filledBySource` 之和。
    var filledChapters: Int = 0
    var filledBySource: [String: Int] = [:]
    var stillMissing: Int = 0
    var stillMissingIndices: [Int] = []
    var candidateCount: Int = 0
    var mainSourceName: String = ""
    var fillingSourceName: String? = nil
    var focusChapterIndex: Int? = nil
    var message: String? = nil
    var consecutiveNoProgressRuns: Int = 0
    var lastFinishedAt: Date? = nil
    var nextRetryAfter: Date? = nil
    var updatedAt: Date = Date()

    var id: UUID { bookId }
    var isRunning: Bool { phase == .runningMain || phase == .filling || phase == .queued }
    var progressFraction: Double {
        guard totalChapters > 0 else { return 0 }
        return min(1, Double(settledChapters) / Double(totalChapters))
    }

    /// 一行状态文案，详情页与阅读器 pill 共用，说清进度与来源。
    var summaryText: String {
        switch phase {
        case .waitingToRead:
            return String(format: localized("已保留 %d 個備選源，開始閱讀後後台補章"), candidateCount)
        case .queued:
            return localized("補章排隊中")
        case .runningMain:
            return String(format: localized("補章中 %d/%d · 主源核對中"), settledChapters, totalChapters)
        case .filling:
            if let fillingSourceName, !fillingSourceName.isEmpty {
                return String(format: localized("補章中 %d/%d · 正在用「%@」補缺章"),
                              settledChapters, totalChapters, fillingSourceName)
            }
            return String(format: localized("補章中 %d/%d"), settledChapters, totalChapters)
        case .paused:
            return String(format: localized("補章已暫停 %d/%d"), settledChapters, totalChapters)
        case .interrupted:
            return String(format: localized("補章已中斷 %d/%d，繼續閱讀時恢復"), settledChapters, totalChapters)
        case .finished:
            if stillMissing > 0 {
                return String(format: localized("已補齊 %d 章，仍缺 %d 章（殘章已標註）"),
                              filledChapters, stillMissing)
            }
            if filledChapters > 0 {
                return String(format: localized("已補齊全書 %d 章（來源補齊 %d 章）"),
                              totalChapters, filledChapters)
            }
            return String(format: localized("全書完整 %d 章"), totalChapters)
        case .degraded:
            return message ?? String(format: localized("備選源暫時補不上，仍缺 %d 章（已標註）"), stillMissing)
        case .noCandidates:
            return localized("暫無備選源，換源搜尋後可補充候選")
        }
    }

    /// 来源明细，如「某源 12 章、另一源 3 章」；没有补齐记录时为 nil。
    var filledDetailText: String? {
        guard filledChapters > 0 else { return nil }
        return filledBySource.sorted { $0.key < $1.key }
            .map { "\($0.key) \($0.value) 章" }.joined(separator: "、")
    }
}

/// 自动重试决策（纯逻辑，模拟测试直接验）。
enum MultiSourceCompletionRetryPolicy {
    /// 无进展轮次的冷却：30 分钟 → 2 小时 → 12 小时 → 24 小时封顶。
    static func cooldown(noProgressRuns: Int) -> TimeInterval {
        switch noProgressRuns {
        case ..<1: return 1_800
        case 1: return 7_200
        case 2: return 43_200
        default: return 86_400
        }
    }

    /// 读者追上仍缺章时提前重试的最小间隔，防翻页连打源站。
    static let catchUpMinimumInterval: TimeInterval = 600

    static func shouldAutoStart(
        status: MultiSourceCompletionStatus?,
        now: Date,
        center: Int?,
        totalChapters: Int,
        hasCandidates: Bool
    ) -> Bool {
        guard hasCandidates else { return false }
        guard let status else { return true }
        switch status.phase {
        case .waitingToRead, .interrupted:
            return true
        case .queued, .runningMain, .filling, .paused:
            return false
        case .noCandidates:
            return true // 候选刚补上（hasCandidates 已确认）
        case .finished, .degraded:
            if status.stillMissing == 0 {
                // 全书完整后只在目录变长（新章）时再跑。
                return totalChapters > status.totalChapters
            }
            if let nextRetryAfter = status.nextRetryAfter, now < nextRetryAfter {
                // 冷却中：只有读者真的追上仍缺章、且距上轮结束够久才提前。
                guard let center, status.stillMissingIndices.contains(center),
                      let lastFinishedAt = status.lastFinishedAt,
                      now.timeIntervalSince(lastFinishedAt) >= catchUpMinimumInterval
                else { return false }
                return true
            }
            return true
        }
    }
}

/// 候选筛选（纯逻辑）：去重、排主源、失败源靠后、快的靠前、上限截断。
enum MultiSourceCompletionCandidateSelection {
    static func select(
        origins: [BookOrigin],
        excludingSourceId: UUID?,
        limit: Int,
        failedKeys: Set<String> = [],
        responseMs: [UUID: Double] = [:]
    ) -> [BookOrigin] {
        var seen = Set<String>()
        let usable = origins.enumerated().filter { _, origin in
            guard origin.sourceId != excludingSourceId,
                  !origin.bookUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return false }
            let key = ChangeSourceCache.originKey(
                sourceId: origin.sourceId, bookUrl: origin.bookUrl)
            return seen.insert(key).inserted
        }
        let ranked = usable.sorted { lhs, rhs in
            let leftFailed = failedKeys.contains(ChangeSourceCache.originKey(
                sourceId: lhs.element.sourceId, bookUrl: lhs.element.bookUrl))
            let rightFailed = failedKeys.contains(ChangeSourceCache.originKey(
                sourceId: rhs.element.sourceId, bookUrl: rhs.element.bookUrl))
            if leftFailed != rightFailed { return !leftFailed }
            let leftMs = responseMs[lhs.element.sourceId] ?? .greatestFiniteMagnitude
            let rightMs = responseMs[rhs.element.sourceId] ?? .greatestFiniteMagnitude
            if leftMs != rightMs { return leftMs < rightMs }
            return lhs.offset < rhs.offset
        }
        return Array(ranked.prefix(max(0, limit)).map(\.element))
    }
}

/// 优先中心共享盒：阅读器在主线程写，编排器后台读。
final class MultiSourceCompletionCenterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var centers: [UUID: Int] = [:]

    func set(_ center: Int?, for bookId: UUID) {
        lock.lock()
        defer { lock.unlock() }
        centers[bookId] = center
    }

    func center(for bookId: UUID) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return centers[bookId]
    }
}

@MainActor
final class MultiSourceCompletionCoordinator: ObservableObject {
    static let shared = MultiSourceCompletionCoordinator()

    @Published private(set) var statuses: [UUID: MultiSourceCompletionStatus] = [:]

    /// 留存候选上限（编排器每轮只用排名前 4，留余量给源失效/被删时替补）。
    static let storedCandidateLimit = 12
    static let runCandidateLimit = 4

    private var candidatesByBook: [UUID: [BookOrigin]] = [:]
    private var lastKnownBooks: [UUID: ReadingBook] = [:]
    private let centers = MultiSourceCompletionCenterBox()

    private struct Job {
        var book: ReadingBook
    }
    private var activeJob: (bookId: UUID, runId: UUID, task: Task<Void, Never>)?
    private var queue: [Job] = []
    private var pauseRequested: Set<UUID> = []
    /// 换源/删书后作废的运行：其进度与报告一律丢弃，不能覆盖重置后的状态
    /// （或给已删的书复活一条状态）。
    private var invalidatedRunIds: Set<UUID> = []
    private var lastProgressPublishAt: [UUID: Date] = [:]
    private var lastPersistAt = Date.distantPast

    private let directory: URL
    private var statusesFile: URL { directory.appendingPathComponent("statuses.json") }
    private var candidatesFile: URL { directory.appendingPathComponent("candidates.json") }

    init(directory: URL? = nil) {
        self.directory = directory
            ?? StorageLocations.support.appendingPathComponent(
                "MultiSourceCompletion", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: self.directory, withIntermediateDirectories: true)
        loadPersisted()
    }

    func status(for bookId: UUID) -> MultiSourceCompletionStatus? {
        statuses[bookId]
    }

    /// 只有书源文本书参与补章：漫画/有声/视频/模块/远程库不走这条链。
    static func isEligible(_ book: ReadingBook) -> Bool {
        book.isOnline
            && book.bookSourceId != nil
            && book.module == nil
            && book.remoteSource == nil
            && book.resolvedPipelineKind == .html
            && !(book.onlineChapters?.isEmpty ?? true)
    }

    // MARK: 候选留存

    /// 搜索聚合的同书多源候选留存到这本书名下（合并已有候选与换源缓存，
    /// 去重排序后截断）。导入书架、开始读、读完加入书架都走这里，
    /// 候选不再随搜索页销毁而丢。
    func retainCandidates(origins: [BookOrigin], for book: ReadingBook) {
        guard Self.isEligible(book) else { return }
        lastKnownBooks[book.id] = book
        let merged = mergeCandidates(origins, for: book)
        candidatesByBook[book.id] = merged
        // 只更新已有状态：状态的创建归 noteImported/readerDidOpen，
        // 免得开始读前的留存就冒出一条待读状态。
        if statuses[book.id] != nil {
            updateStatus(for: book) { status in
                status.candidateCount = merged.count
                if status.phase == .noCandidates, !merged.isEmpty {
                    status.phase = .waitingToRead
                }
            }
        }
        persist(force: true)
    }

    /// 导入书架：留存候选 + 登记可见状态，先不抓取（开始读才后台补，
    /// 免得刚加一本书就整本下载惊到用户）。
    func noteImported(book: ReadingBook, origins: [BookOrigin]) {
        guard Self.isEligible(book) else { return }
        retainCandidates(origins: origins, for: book)
        if statuses[book.id] == nil {
            let count = candidatesByBook[book.id]?.count ?? 0
            statuses[book.id] = MultiSourceCompletionStatus(
                bookId: book.id,
                phase: count > 0 ? .waitingToRead : .noCandidates,
                totalChapters: readableChapterCount(book),
                candidateCount: count,
                mainSourceName: mainSourceName(book))
            persist(force: true)
        }
    }

    // MARK: 阅读触发

    /// 读者开始读：合并换源缓存里已有的候选，按重试策略决定是否启动/恢复。
    func readerDidOpen(book: ReadingBook, center: Int?) {
        guard Self.isEligible(book), book.isInBookshelf else { return }
        lastKnownBooks[book.id] = book
        if let center { centers.set(center, for: book.id) }
        // 换源搜过的 origins 也是现成候选，不让用户白搜一次。
        let cachedOrigins = ChangeSourceCache.shared.entry(for: book.id)?.origins ?? []
        if !cachedOrigins.isEmpty {
            candidatesByBook[book.id] = mergeCandidates(cachedOrigins, for: book)
        }
        let candidates = candidatesByBook[book.id] ?? []
        guard !candidates.isEmpty else {
            if statuses[book.id] != nil {
                updateStatus(for: book) { $0.phase = .noCandidates; $0.candidateCount = 0 }
                persist(force: true)
            }
            return
        }
        if statuses[book.id] == nil {
            statuses[book.id] = MultiSourceCompletionStatus(
                bookId: book.id, phase: .waitingToRead,
                totalChapters: readableChapterCount(book),
                candidateCount: candidates.count,
                mainSourceName: mainSourceName(book),
                focusChapterIndex: center)
        }
        let shouldStart = MultiSourceCompletionRetryPolicy.shouldAutoStart(
            status: statuses[book.id], now: Date(), center: center,
            totalChapters: readableChapterCount(book), hasCandidates: true)
        if shouldStart {
            enqueue(book: book, front: true)
        } else {
            updateStatus(for: book) {
                $0.candidateCount = candidates.count
                $0.focusChapterIndex = center ?? $0.focusChapterIndex
            }
        }
    }

    /// 阅读中章节变化：更新优先中心；追上仍缺章且冷却允许时提前重试。
    func noteReadingChapter(bookId: UUID, chapterIndex: Int) {
        centers.set(chapterIndex, for: bookId)
        guard var status = statuses[bookId] else { return }
        if status.focusChapterIndex != chapterIndex {
            status.focusChapterIndex = chapterIndex
            status.updatedAt = Date()
            statuses[bookId] = status
        }
        guard status.phase == .finished || status.phase == .degraded,
              let book = lastKnownBooks[bookId],
              MultiSourceCompletionRetryPolicy.shouldAutoStart(
                  status: status, now: Date(), center: chapterIndex,
                  totalChapters: readableChapterCount(book),
                  hasCandidates: !(candidatesByBook[bookId]?.isEmpty ?? true))
        else { return }
        enqueue(book: book, front: true)
    }

    // MARK: 用户控制与失效

    func pause(bookId: UUID) {
        pauseRequested.insert(bookId)
        queue.removeAll { $0.book.id == bookId }
        if activeJob?.bookId == bookId {
            activeJob?.task.cancel()
        }
        if var status = statuses[bookId], status.isRunning {
            status.phase = .paused
            status.fillingSourceName = nil
            status.updatedAt = Date()
            statuses[bookId] = status
            persist(force: true)
        }
    }

    /// 详情页手动继续：无视冷却立刻排队（用户明确要求）。
    func resume(book: ReadingBook, center: Int? = nil) {
        guard Self.isEligible(book) else { return }
        lastKnownBooks[book.id] = book
        if let center { centers.set(center, for: book.id) }
        pauseRequested.remove(book.id)
        // 暂停的运行可能还在取消排空：新任务排在它后面，不能被吞。
        enqueue(book: book, front: true, queueBehindActive: true)
    }

    /// 换源后主源骨架变了：停掉在跑的，状态重置待下次阅读重跑；
    /// 候选保留（还是同一本书的源），累计补齐数清零（旧骨架的账）。
    func sourceDidSwitch(bookId: UUID) {
        pauseRequested.remove(bookId)
        queue.removeAll { $0.book.id == bookId }
        if let activeJob, activeJob.bookId == bookId {
            invalidatedRunIds.insert(activeJob.runId)
            activeJob.task.cancel()
        }
        guard var status = statuses[bookId] else { return }
        status.phase = (candidatesByBook[bookId]?.isEmpty ?? true)
            ? .noCandidates : .waitingToRead
        status.totalChapters = 0
        status.settledChapters = 0
        status.processedChapters = 0
        status.filledChapters = 0
        status.filledBySource = [:]
        status.stillMissing = 0
        status.stillMissingIndices = []
        status.fillingSourceName = nil
        status.message = nil
        status.consecutiveNoProgressRuns = 0
        status.nextRetryAfter = nil
        status.updatedAt = Date()
        statuses[bookId] = status
        persist(force: true)
    }

    func bookDeleted(bookId: UUID) {
        pauseRequested.remove(bookId)
        queue.removeAll { $0.book.id == bookId }
        if let activeJob, activeJob.bookId == bookId {
            invalidatedRunIds.insert(activeJob.runId)
            activeJob.task.cancel()
        }
        statuses[bookId] = nil
        candidatesByBook[bookId] = nil
        lastKnownBooks[bookId] = nil
        centers.set(nil, for: bookId)
        persist(force: true)
    }

    // MARK: 队列与运行

    private func enqueue(book: ReadingBook, front: Bool, queueBehindActive: Bool = false) {
        guard Self.isEligible(book) else { return }
        lastKnownBooks[book.id] = book
        if let activeJob, activeJob.bookId == book.id {
            // 正在取消排空的运行（暂停/换源作废）不算数：新任务排队等它结束，
            // 不能因为「已经在跑」把恢复请求吞掉。
            let draining = queueBehindActive
                || pauseRequested.contains(book.id)
                || invalidatedRunIds.contains(activeJob.runId)
            if !draining { return }
        }
        if let queuedIndex = queue.firstIndex(where: { $0.book.id == book.id }) {
            let job = queue.remove(at: queuedIndex)
            queue.insert(Job(book: book), at: front ? 0 : min(queuedIndex, queue.count))
            _ = job
        } else if front {
            queue.insert(Job(book: book), at: 0)
        } else {
            queue.append(Job(book: book))
        }
        updateStatus(for: book) { status in
            if !status.isRunning || status.phase == .queued {
                status.phase = .queued
            }
            status.candidateCount = candidatesByBook[book.id]?.count ?? status.candidateCount
            status.mainSourceName = mainSourceName(book)
            status.message = nil
        }
        persist(force: false)
        startNextIfIdle()
    }

    private func startNextIfIdle() {
        guard activeJob == nil, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        let runId = UUID()
        let task: Task<Void, Never> = Task(priority: .background) { [weak self] in
            await self?.run(job: job, runId: runId)
        }
        activeJob = (job.book.id, runId, task)
    }

    private func run(job: Job, runId: UUID) async {
        let book = job.book
        defer {
            invalidatedRunIds.remove(runId)
            if activeJob?.runId == runId { activeJob = nil }
            startNextIfIdle()
        }
        guard let mainSourceId = book.bookSourceId,
              let mainSource = BookSourceStore.shared.source(id: mainSourceId),
              let chapters = book.onlineChapters, !chapters.isEmpty
        else {
            finishWithDegradation(
                book: book, runId: runId,
                message: localized("主源已被刪除，補章暫停"))
            return
        }
        let failedKeys = Set(ChangeSourceCache.shared.entry(for: book.id)?.failedKeys ?? [])
        let stored = candidatesByBook[book.id] ?? []
        // 同一源可有多个候选（聚合源多频道），响应时间按源取一份即可。
        let responseMs = Dictionary(
            stored.map {
                ($0.sourceId, SourceHealthStore.shared.responseSortKey($0.sourceId))
            },
            uniquingKeysWith: { first, _ in first })
        // 先全量排名再解析源：排名靠前的源若已被删，后面的替补进来，
        // 不让本轮备选源无故少于上限。
        let ranked = MultiSourceCompletionCandidateSelection.select(
            origins: stored, excludingSourceId: mainSourceId,
            limit: stored.count, failedKeys: failedKeys,
            responseMs: responseMs)
        let candidates: [MultiSourceCompletionCandidate] = Array(ranked.compactMap { origin in
            guard let source = BookSourceStore.shared.source(id: origin.sourceId)
            else { return nil }
            return MultiSourceCompletionCandidate(
                book: OnlineBook(
                    name: book.title, author: book.author, intro: origin.intro,
                    coverUrl: origin.coverUrl, bookUrl: origin.bookUrl,
                    tocUrl: origin.tocUrl, wordCount: origin.wordCount,
                    lastChapter: origin.lastChapter, kind: origin.kind,
                    sourceId: origin.sourceId, sourceName: origin.sourceName,
                    runtimeVariables: origin.runtimeVariables,
                    infoHtml: origin.infoHtml),
                source: source)
        }.prefix(Self.runCandidateLimit))
        guard !candidates.isEmpty else {
            updateStatus(for: book) { $0.phase = .noCandidates; $0.candidateCount = 0 }
            persist(force: true)
            return
        }

        let previousStatus = statuses[book.id]
        let cumulativeFilledBySource = previousStatus?.filledBySource ?? [:]
        let centers = centers
        updateStatus(for: book) { status in
            status.phase = .runningMain
            status.totalChapters = readableChapterCount(book)
            status.processedChapters = 0
            status.candidateCount = stored.count
            status.mainSourceName = mainSource.bookSourceName
            status.fillingSourceName = nil
            status.message = nil
            status.focusChapterIndex = centers.center(for: book.id)
        }
        persist(force: true)

        let bookId = book.id
        let engine = MultiSourceCompletionEngine()
        let report = await engine.complete(
            bookId: bookId,
            mainSource: mainSource,
            mainChapters: chapters,
            candidates: candidates,
            priorityCenter: { centers.center(for: bookId) },
            mainFetch: { ref in
                // 与阅读共用抓取管理器：同章去重、后台优先级；
                // 失败不计隔离预算、不清缓存（见管理器注）。
                try await ChapterFetchManager.shared.fetchChapter(
                    book: book, chapterIndex: ref.index,
                    priority: .background, store: nil,
                    countsTowardFailureBudget: false)
            },
            onProgress: { [weak self] progress in
                Task { @MainActor in
                    self?.applyProgress(
                        progress, bookId: bookId, runId: runId,
                        cumulativeFilledBySource: cumulativeFilledBySource)
                }
            })

        guard activeJob?.runId == runId, !invalidatedRunIds.contains(runId) else { return }
        applyReport(report, book: book,
                    cumulativeFilledBySource: cumulativeFilledBySource)
    }

    private func applyProgress(
        _ progress: MultiSourceCompletionProgress,
        bookId: UUID, runId: UUID,
        cumulativeFilledBySource: [String: Int]
    ) {
        guard activeJob?.runId == runId, !invalidatedRunIds.contains(runId),
              var status = statuses[bookId] else { return }
        let phaseChanged: Bool
        switch progress.phase {
        case .mainSource:
            phaseChanged = status.phase != .runningMain
            status.phase = .runningMain
            status.fillingSourceName = nil
        case .filling(let sourceName):
            phaseChanged = status.phase != .filling
                || status.fillingSourceName != sourceName
            status.phase = .filling
            status.fillingSourceName = sourceName
        case .finished:
            return // 终局由 applyReport 用完整 report 落账。
        }
        // 进度回调经 Task 跳主线程，偶有乱序：倒退的事件直接丢，
        // 显示的 settled 只增不减，与实际缓存一致。
        if progress.processedChapters < status.processedChapters
            || (progress.processedChapters == status.processedChapters
                && progress.settledChapters < status.settledChapters) {
            return
        }
        // 发布节流：进度每章都来，UI 0.2s 刷新一次足够，阶段变化立刻发。
        let now = Date()
        if !phaseChanged,
           let last = lastProgressPublishAt[bookId],
           now.timeIntervalSince(last) < 0.2 {
            return
        }
        lastProgressPublishAt[bookId] = now
        status.totalChapters = progress.totalChapters
        status.settledChapters = progress.settledChapters
        status.processedChapters = progress.processedChapters
        status.stillMissing = progress.stillMissing
        status.focusChapterIndex = progress.focusChapterIndex ?? status.focusChapterIndex
        var merged = cumulativeFilledBySource
        for (name, count) in progress.filledBySource {
            merged[name, default: 0] += count
        }
        status.filledBySource = merged
        status.filledChapters = merged.values.reduce(0, +)
        status.updatedAt = now
        statuses[bookId] = status
        persist(force: false)
    }

    private func applyReport(
        _ report: MultiSourceCompletionReport,
        book: ReadingBook,
        cumulativeFilledBySource: [String: Int]
    ) {
        let now = Date()
        var status = statuses[book.id] ?? MultiSourceCompletionStatus(
            bookId: book.id, phase: .finished)
        var merged = cumulativeFilledBySource
        for (name, count) in report.filledBySource {
            merged[name, default: 0] += count
        }
        status.filledBySource = merged
        status.filledChapters = merged.values.reduce(0, +)
        status.totalChapters = report.totalChapters
        status.settledChapters = report.wholeFromMain + report.filledTotal
        status.processedChapters = report.totalChapters
        status.stillMissing = report.stillMissing.count
        status.stillMissingIndices = report.stillMissing
        status.fillingSourceName = nil
        status.updatedAt = now

        if report.cancelled {
            status.phase = pauseRequested.contains(book.id) ? .paused : .interrupted
            status.message = nil
        } else {
            status.lastFinishedAt = now
            if report.stillMissing.isEmpty {
                status.phase = .finished
                status.message = nil
                status.consecutiveNoProgressRuns = 0
                status.nextRetryAfter = nil
            } else {
                let madeProgress = report.filledTotal > 0
                status.consecutiveNoProgressRuns = madeProgress
                    ? 0 : status.consecutiveNoProgressRuns + 1
                status.nextRetryAfter = now.addingTimeInterval(
                    MultiSourceCompletionRetryPolicy.cooldown(
                        noProgressRuns: status.consecutiveNoProgressRuns))
                let allAlternatesUseless = !report.attemptedSources.isEmpty
                    && report.filledTotal == 0
                    && report.failedSources.count + report.unpairedSources.count
                        == report.attemptedSources.count
                if allAlternatesUseless {
                    status.phase = .degraded
                    status.message = report.failedSources.isEmpty
                        ? String(format: localized("備選源配不上缺章，仍缺 %d 章（已標註），稍後自動重試"),
                                 report.stillMissing.count)
                        : String(format: localized("備選源暫時連不上，仍缺 %d 章（已標註），稍後自動重試"),
                                 report.stillMissing.count)
                } else {
                    status.phase = .finished
                    status.message = nil
                }
            }
        }
        pauseRequested.remove(book.id)
        statuses[book.id] = status
        persist(force: true)
        AppLogger.info("⟐ multiSourceCompletion \(report.summary)", context: [
            "book": book.title,
            "attempted": report.attemptedSources.joined(separator: ","),
            "failed": report.failedSources.joined(separator: ","),
        ])
    }

    private func finishWithDegradation(book: ReadingBook, runId: UUID, message: String) {
        guard activeJob?.runId == runId, !invalidatedRunIds.contains(runId) else { return }
        updateStatus(for: book) { status in
            status.phase = .degraded
            status.message = message
            status.fillingSourceName = nil
            status.lastFinishedAt = Date()
            status.nextRetryAfter = Date().addingTimeInterval(
                MultiSourceCompletionRetryPolicy.cooldown(noProgressRuns: 1))
        }
        persist(force: true)
    }

    // MARK: 内部工具

    private func mergeCandidates(
        _ origins: [BookOrigin], for book: ReadingBook
    ) -> [BookOrigin] {
        let existing = candidatesByBook[book.id] ?? []
        // 新候选在前（搜索刚验证过能打开），旧候选补位。
        // 留存只留补章要用的字段：简介/封面不进持久化文件，免得文件虚胖。
        let slimmed = (origins + existing).map { origin in
            BookOrigin(
                sourceId: origin.sourceId, sourceName: origin.sourceName,
                bookUrl: origin.bookUrl, tocUrl: origin.tocUrl,
                coverUrl: "", intro: "", lastChapter: origin.lastChapter,
                wordCount: origin.wordCount, kind: origin.kind,
                runtimeVariables: origin.runtimeVariables,
                infoHtml: origin.infoHtml)
        }
        return MultiSourceCompletionCandidateSelection.select(
            origins: slimmed,
            excludingSourceId: book.bookSourceId,
            limit: Self.storedCandidateLimit)
    }

    private func readableChapterCount(_ book: ReadingBook) -> Int {
        (book.onlineChapters ?? []).filter { !$0.shouldRenderAsVolumeSeparator }.count
    }

    private func mainSourceName(_ book: ReadingBook) -> String {
        guard let sourceId = book.bookSourceId else { return "" }
        return BookSourceStore.shared.source(id: sourceId)?.bookSourceName ?? ""
    }

    private func updateStatus(
        for book: ReadingBook,
        mutate: (inout MultiSourceCompletionStatus) -> Void
    ) {
        var status = statuses[book.id] ?? MultiSourceCompletionStatus(
            bookId: book.id, phase: .waitingToRead,
            totalChapters: readableChapterCount(book),
            candidateCount: candidatesByBook[book.id]?.count ?? 0,
            mainSourceName: mainSourceName(book))
        mutate(&status)
        status.updatedAt = Date()
        statuses[book.id] = status
    }

    // MARK: 持久化（状态 + 候选，杀进程可恢复）

    private func loadPersisted() {
        if let data = try? Data(contentsOf: statusesFile),
           let decoded = try? JSONDecoder().decode(
               [String: MultiSourceCompletionStatus].self, from: data) {
            for (key, var status) in decoded {
                guard let bookId = UUID(uuidString: key) else { continue }
                // 上次进程里还在跑的，重启后如实显示已中断，下次阅读恢复。
                if status.phase == .runningMain || status.phase == .filling
                    || status.phase == .queued {
                    status.phase = .interrupted
                    status.fillingSourceName = nil
                }
                statuses[bookId] = status
            }
        }
        if let data = try? Data(contentsOf: candidatesFile),
           let decoded = try? JSONDecoder().decode(
               [String: [BookOrigin]].self, from: data) {
            for (key, origins) in decoded {
                guard let bookId = UUID(uuidString: key) else { continue }
                candidatesByBook[bookId] = origins
            }
        }
    }

    private func persist(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastPersistAt) >= 2 else { return }
        lastPersistAt = now
        let statusPayload = Dictionary(
            uniqueKeysWithValues: statuses.map { ($0.key.uuidString, $0.value) })
        if let data = try? JSONEncoder().encode(statusPayload) {
            try? data.write(to: statusesFile, options: .atomic)
        }
        let candidatePayload = Dictionary(
            uniqueKeysWithValues: candidatesByBook.map { ($0.key.uuidString, $0.value) })
        if let data = try? JSONEncoder().encode(candidatePayload) {
            try? data.write(to: candidatesFile, options: .atomic)
        }
    }
}
