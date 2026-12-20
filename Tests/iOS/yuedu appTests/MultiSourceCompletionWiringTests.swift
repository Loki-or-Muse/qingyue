import Foundation
import Testing
@testable import yuedu_app

/// 多源补章接线的纯逻辑：优先顺序、候选筛选、重试冷却、隔离缓存 id。
/// 编排器/协调器的状态机另有 Python 镜像模拟（无 Swift 工具链时跑），
/// 这里锁住能在真机/CI 上直接验的部分。
@Suite("Multi-source completion wiring")
struct MultiSourceCompletionWiringTests {

    @Test("priority: nearest chapter first, forward wins ties")
    func priorityOrder() {
        #expect(MultiSourceCompletionPriority.sorted([0, 1, 2, 3, 4, 5], center: 3).first == 3)
        #expect(MultiSourceCompletionPriority.sorted([2, 4], center: 3) == [4, 2])
        #expect(MultiSourceCompletionPriority.sorted(Array(0..<10), center: 5)
            == [5, 6, 4, 7, 3, 8, 2, 9, 1, 0])
        #expect(MultiSourceCompletionPriority.sorted([3, 1, 2], center: nil) == [1, 2, 3])
    }

    @Test("priority: dynamic center retargets the next slot")
    func dynamicCenter() {
        let pending = [10, 50, 90]
        let near = MultiSourceCompletionPriority.nextPosition(in: pending, center: 12)
        #expect(near.map { pending[$0] } == 10)
        let caughtUp = MultiSourceCompletionPriority.nextPosition(in: pending, center: 88)
        #expect(caughtUp.map { pending[$0] } == 90)
        #expect(MultiSourceCompletionPriority.nextPosition(in: [], center: 1) == nil)
    }

    private func origin(_ sourceId: UUID, _ url: String) -> BookOrigin {
        BookOrigin(
            sourceId: sourceId, sourceName: "源", bookUrl: url, tocUrl: "",
            coverUrl: "", intro: "", lastChapter: "", wordCount: "", kind: "",
            runtimeVariables: nil)
    }

    @Test("candidates: main source excluded, deduped, capped")
    func candidateSelection() {
        let main = UUID()
        let a = UUID(), b = UUID(), c = UUID(), d = UUID(), e = UUID()
        let origins = [
            origin(main, "https://a/1"), origin(a, "https://b/1"),
            origin(a, "https://b/1"), origin(b, ""),
            origin(c, "https://c/1"), origin(d, "https://d/1"),
            origin(e, "https://e/1"),
        ]
        let selected = MultiSourceCompletionCandidateSelection.select(
            origins: origins, excludingSourceId: main, limit: 4)
        #expect(selected.map(\.sourceId) == [a, c, d, e])
    }

    @Test("candidates: failed sources sink, faster sources rise")
    func candidateRanking() {
        let a = UUID(), c = UUID(), d = UUID(), e = UUID()
        let origins = [
            origin(a, "https://b/1"), origin(c, "https://c/1"),
            origin(d, "https://d/1"), origin(e, "https://e/1"),
        ]
        let failed: Set<String> = [
            ChangeSourceCache.originKey(sourceId: a, bookUrl: "https://b/1")
        ]
        let selected = MultiSourceCompletionCandidateSelection.select(
            origins: origins, excludingSourceId: nil, limit: 2,
            failedKeys: failed, responseMs: [c: 900, d: 100, e: 500])
        #expect(selected.map(\.sourceId) == [d, e])
    }

    @Test("retry: cooldown grows and caps")
    func cooldown() {
        #expect(MultiSourceCompletionRetryPolicy.cooldown(noProgressRuns: 0) == 1_800)
        #expect(MultiSourceCompletionRetryPolicy.cooldown(noProgressRuns: 1) == 7_200)
        #expect(MultiSourceCompletionRetryPolicy.cooldown(noProgressRuns: 2) == 43_200)
        #expect(MultiSourceCompletionRetryPolicy.cooldown(noProgressRuns: 9) == 86_400)
    }

    private func status(
        phase: MultiSourceCompletionStatus.Phase,
        stillMissing: Int = 3,
        total: Int = 100
    ) -> MultiSourceCompletionStatus {
        var status = MultiSourceCompletionStatus(
            bookId: UUID(), phase: phase, totalChapters: total,
            stillMissing: stillMissing, stillMissingIndices: [10, 20, 30])
        status.lastFinishedAt = Date(timeIntervalSince1970: 1_000)
        status.nextRetryAfter = Date(timeIntervalSince1970: 1_000 + 1_800)
        return status
    }

    @Test("retry: cooling down, catch-up override, finished book stays finished")
    func retryDecisions() {
        let finished = status(phase: .finished)
        // 冷却中、读者不在缺章处：不跑。
        #expect(!MultiSourceCompletionRetryPolicy.shouldAutoStart(
            status: finished, now: Date(timeIntervalSince1970: 1_500),
            center: 5, totalChapters: 100, hasCandidates: true))
        // 追上缺章但距上轮太近：不连打源站。
        #expect(!MultiSourceCompletionRetryPolicy.shouldAutoStart(
            status: finished, now: Date(timeIntervalSince1970: 1_500),
            center: 10, totalChapters: 100, hasCandidates: true))
        // 追上缺章且间隔够：提前重试。
        #expect(MultiSourceCompletionRetryPolicy.shouldAutoStart(
            status: finished, now: Date(timeIntervalSince1970: 1_700),
            center: 10, totalChapters: 100, hasCandidates: true))
        // 冷却结束：自动重试。
        #expect(MultiSourceCompletionRetryPolicy.shouldAutoStart(
            status: finished, now: Date(timeIntervalSince1970: 3_000),
            center: 5, totalChapters: 100, hasCandidates: true))
        // 全书完整：目录不变长不重跑，变长才跑。
        let complete = status(phase: .finished, stillMissing: 0)
        #expect(!MultiSourceCompletionRetryPolicy.shouldAutoStart(
            status: complete, now: Date(timeIntervalSince1970: 99_999),
            center: 10, totalChapters: 100, hasCandidates: true))
        #expect(MultiSourceCompletionRetryPolicy.shouldAutoStart(
            status: complete, now: Date(timeIntervalSince1970: 99_999),
            center: 10, totalChapters: 120, hasCandidates: true))
        // 手动暂停不自动恢复；中断自动恢复；无候选不跑。
        #expect(!MultiSourceCompletionRetryPolicy.shouldAutoStart(
            status: status(phase: .paused), now: Date(timeIntervalSince1970: 99_999),
            center: 10, totalChapters: 100, hasCandidates: true))
        #expect(MultiSourceCompletionRetryPolicy.shouldAutoStart(
            status: status(phase: .interrupted), now: Date(timeIntervalSince1970: 1_100),
            center: 5, totalChapters: 100, hasCandidates: true))
        #expect(!MultiSourceCompletionRetryPolicy.shouldAutoStart(
            status: nil, now: Date(), center: 0,
            totalChapters: 100, hasCandidates: false))
    }

    @Test("isolated cache id is deterministic and distinct from the book")
    func isolatedCacheId() {
        let bookId = UUID(), sourceId = UUID()
        let isolated = MultiSourceCompletionEngine.isolatedCacheBookId(
            bookId: bookId, sourceId: sourceId)
        #expect(isolated == MultiSourceCompletionEngine.isolatedCacheBookId(
            bookId: bookId, sourceId: sourceId))
        #expect(isolated != bookId)
        #expect(isolated != MultiSourceCompletionEngine.isolatedCacheBookId(
            bookId: bookId, sourceId: UUID()))
    }

    @Test("status survives a persistence round trip")
    func statusCodable() throws {
        var original = status(phase: .degraded)
        original.filledChapters = 5
        original.filledBySource = ["某源": 5]
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(
            MultiSourceCompletionStatus.self, from: data)
        #expect(decoded == original)
        #expect(decoded.filledDetailText == "某源 5 章")
    }
}
