import Foundation

// MARK: - 多源补章（自研，借思路不抄代码）
//
// 主源目录为骨架整本缓存，缺章/残章去最多 4 个备选源按章名配对补抓，
// 补齐的章写回主源章节缓存槽位并标注来源，补不上的残章明确标注不删章。
// 纯确定性算法，无 AI；AI 兜底判断不在本批。不做阅读中实时换源——
// 流程（qianliu 拍板）：搜书聚合保留同书多源候选，导入书架时留存候选，
// 读者开始读时后台补（`MultiSourceCompletionCoordinator`），优先补当前
// 章附近，可见状态不弹窗打断。

// MARK: - 章节完整性判定

enum ChapterCompleteness: Equatable, Sendable {
    case whole
    /// 有正文但不全（截断/挖洞/试读/残缺），reason 给诊断文案用。
    case incomplete(reason: String)
    /// 空章或整章只是换源通知，当没抓到。
    case empty

    var isWhole: Bool { self == .whole }
}

enum ChapterCompletenessJudge {

    /// 补章/残章标注行。判定前先剥掉，避免二次运行把自己写的标注
    /// 当正文再判一遍（幂等）。
    static let annotationMarkers = ["（本章由「", "（本章不全）", "（本章抓取失败）"]

    static func strippingAnnotations(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        while let last = lines.last {
            let trimmed = last.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || annotationMarkers.contains(where: { trimmed.hasPrefix($0) }) {
                lines.removeLast()
            } else {
                break
            }
        }
        return lines.joined(separator: "\n")
    }

    static func judge(_ rawText: String) -> ChapterCompleteness {
        let text = strippingAnnotations(rawText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .empty }

        let lines = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return .empty }
        let characterCount = text.count

        // 整章就是一句换源/失效通知：当空章，逼补抓去别源找真章。
        if characterCount < 120, lines.count <= 3,
           lines.contains(where: { line in
               noticePhrases.contains(where: { line.contains($0) })
           }) {
            return .empty
        }

        // 加密/乱码正文：前 4000 字可读字符占比太低。
        if readableRatio(of: String(text.prefix(4000))) < 0.8 {
            return .incomplete(reason: "正文疑似加密或乱码")
        }

        // 末行截断套路：还有下一页没读到。
        if let last = lines.last,
           truncationPhrases.contains(where: { last.contains($0) }) {
            return .incomplete(reason: "本章未完，还有分页未抓到")
        }

        // 正文中间被挖掉一块：防盗占位/转码失败的短行。
        // 只认短行——长段落里提到这些词是正文（作者求月票同理，不在此列）。
        if lines.contains(where: { line in
            line.count <= 40 && (strongGapPhrases.contains(where: { line.contains($0) })
                || (characterCount < 1500
                    && weakGapPhrases.contains(where: { line.contains($0) })))
        }) {
            return .incomplete(reason: "正文中间有防盗占位或转码失败")
        }

        // 试读截断：短章以省略号收尾。正常短章有完整句读结尾，不误杀。
        let endsWithEllipsis = text.hasSuffix("…") || text.hasSuffix("...")
            || text.hasSuffix("……")
        if endsWithEllipsis, characterCount < 800 {
            return .incomplete(reason: "疑似试读截断")
        }

        // 极短且没有一句完整话：残缺。短但句读完整的章放行。
        if characterCount < 200, !text.contains(where: { "。！？!?".contains($0) }) {
            return .incomplete(reason: "正文过短且无完整句子")
        }

        return .whole
    }

    private static let noticePhrases = [
        "请换源", "换个源", "本书已下架", "章节不存在", "内容已删除",
        "请到正版", "最新章节请访问", "本书来自", "手机阅读请访问",
    ]

    private static let truncationPhrases = [
        "本章未完", "点击下一页", "下一页继续", "请继续阅读下一页",
        "-->>", ">>本章", "本章尚未完",
    ]

    /// 强信号：任何长度都算挖洞。
    private static let strongGapPhrases = [
        "转码失败", "正在手打", "手打中", "章节内容缺失", "内容加载失败",
    ]
    /// 弱信号：长章里可能是广告行，只在短章算挖洞，防误杀完整章。
    private static let weakGapPhrases = [
        "请重新刷新", "刷新页面", "防盗", "请稍后重试",
        "本章内容正在", "更新中，请", "请使用正版",
    ]

    /// 可读字符占比：字母/数字/CJK/常用标点/空白算可读，
    /// U+FFFD 和控制字符算不可读。
    static func readableRatio(of text: String) -> Double {
        guard !text.isEmpty else { return 1 }
        var readable = 0
        var total = 0
        for scalar in text.unicodeScalars {
            total += 1
            if scalar == "\u{FFFD}" { continue }
            if CharacterSet.alphanumerics.contains(scalar)
                || CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.punctuationCharacters.contains(scalar)
                || (0x4E00...0x9FFF).contains(Int(scalar.value))
                || (0x3400...0x4DBF).contains(Int(scalar.value))
                || (0x3000...0x30FF).contains(Int(scalar.value)) {
                readable += 1
            }
        }
        return total == 0 ? 1 : Double(readable) / Double(total)
    }
}

// MARK: - 跨源章名配对

/// 主源目录 ↔ 备选源目录配对。绝不只按章号配（各站编号不同，
/// 错章进对位比留洞更糟），三级保守匹配，任何一级歧义就放弃该章，
/// 且结果必须单射：一个备选章最多补一个主源章。
enum ChapterPairing {

    struct Entry: Sendable {
        var index: Int
        var title: String
        var isVolume: Bool
    }

    /// 返回 [主源 index: 备选 index]。
    static func pair(main: [Entry], alternate: [Entry]) -> [Int: Int] {
        let mainChapters = main.filter { !$0.isVolume }
        let altChapters = alternate.filter { !$0.isVolume }
        guard !mainChapters.isEmpty, !altChapters.isEmpty else { return [:] }

        let mainNames = mainChapters.map { ChapterAlignment.purifiedTitle($0.title) }
        let altNames = altChapters.map { ChapterAlignment.purifiedTitle($0.title) }
        let mainNumbers = mainChapters.map { ChapterAlignment.chapterNumber(in: $0.title) }
        let altNumbers = altChapters.map { ChapterAlignment.chapterNumber(in: $0.title) }

        var result: [Int: Int] = [:]
        var usedAlt = Set<Int>()

        func claim(mainPos: Int, altPos: Int) {
            let mainIndex = mainChapters[mainPos].index
            let altIndex = altChapters[altPos].index
            guard result[mainIndex] == nil, !usedAlt.contains(altIndex) else { return }
            result[mainIndex] = altIndex
            usedAlt.insert(altIndex)
        }

        // 一级：归一章名在两边都唯一（≥2 字）。
        let mainNameCounts = Dictionary(mainNames.map { ($0, 1) }, uniquingKeysWith: +)
        let altNameCounts = Dictionary(altNames.map { ($0, 1) }, uniquingKeysWith: +)
        var altPosByUniqueName: [String: Int] = [:]
        for (pos, name) in altNames.enumerated() where name.count >= 2 && altNameCounts[name] == 1 {
            altPosByUniqueName[name] = pos
        }
        for (pos, name) in mainNames.enumerated() where name.count >= 2 && mainNameCounts[name] == 1 {
            if let altPos = altPosByUniqueName[name] {
                claim(mainPos: pos, altPos: altPos)
            }
        }

        // 二级：章号 + 归一章名同时对上（单字章名靠这个），
        // 且该组合在两边都唯一。
        func comboKey(number: Int?, name: String) -> String? {
            guard let number, !name.isEmpty else { return nil }
            return "\(number)|\(name)"
        }
        let mainCombos = zip(mainNumbers, mainNames).map { comboKey(number: $0, name: $1) }
        let altCombos = zip(altNumbers, altNames).map { comboKey(number: $0, name: $1) }
        let mainComboCounts = Dictionary(mainCombos.compactMap { $0 }.map { ($0, 1) }, uniquingKeysWith: +)
        let altComboCounts = Dictionary(altCombos.compactMap { $0 }.map { ($0, 1) }, uniquingKeysWith: +)
        var altPosByUniqueCombo: [String: Int] = [:]
        for (pos, combo) in altCombos.enumerated() {
            if let combo, altComboCounts[combo] == 1 {
                altPosByUniqueCombo[combo] = pos
            }
        }
        for (pos, combo) in mainCombos.enumerated() {
            guard result[mainChapters[pos].index] == nil,
                  let combo, mainComboCounts[combo] == 1,
                  let altPos = altPosByUniqueCombo[combo] else { continue }
            claim(mainPos: pos, altPos: altPos)
        }

        // 三级：章名末词（最后 2–4 字）两边唯一，且相对位置差 <10%
        // （卷名位置不同的站，归一后前面多一截、末尾对得上）。
        func tailKey(_ name: String) -> String? {
            guard name.count >= 4 else { return nil }
            return String(name.suffix(min(4, name.count - 1)))
        }
        let mainTails = mainNames.map(tailKey)
        let altTails = altNames.map(tailKey)
        let mainTailCounts = Dictionary(mainTails.compactMap { $0 }.map { ($0, 1) }, uniquingKeysWith: +)
        let altTailCounts = Dictionary(altTails.compactMap { $0 }.map { ($0, 1) }, uniquingKeysWith: +)
        var altPosByUniqueTail: [String: Int] = [:]
        for (pos, tail) in altTails.enumerated() {
            if let tail, altTailCounts[tail] == 1 {
                altPosByUniqueTail[tail] = pos
            }
        }
        for (pos, tail) in mainTails.enumerated() {
            guard result[mainChapters[pos].index] == nil,
                  let tail, mainTailCounts[tail] == 1,
                  let altPos = altPosByUniqueTail[tail] else { continue }
            let mainRatio = Double(pos) / Double(max(1, mainChapters.count - 1))
            let altRatio = Double(altPos) / Double(max(1, altChapters.count - 1))
            guard abs(mainRatio - altRatio) < 0.10 else { continue }
            // 末词对上还不够：章号都认得出时必须一致，防同名不同章。
            if let mainNumber = mainNumbers[pos], let altNumber = altNumbers[altPos],
               mainNumber != altNumber {
                continue
            }
            claim(mainPos: pos, altPos: altPos)
        }

        return result
    }
}

// MARK: - 补章编排

struct MultiSourceCompletionCandidate {
    var book: OnlineBook
    var source: BookSource
}

/// 一次补章运行的实时进度。语义固定，UI 直接读，不自己推算：
/// - `settledChapters`：已确认完整的章数（主源完整 + 已补齐并验写成功），只增不减。
/// - `processedChapters`：主源阶段已判定过的章数；补抓阶段等于总章数。
/// - `stillMissing`：当前已知仍缺的章数。主源阶段是已判定为残/空的章数
///   （未判定的不算缺，免得进度一开始就报全书缺章）；主源阶段结束后
///   `settledChapters + stillMissing == totalChapters`，补抓阶段随补齐递减。
/// - `filledChapters == filledBySource.values.reduce(0, +)`，只数本轮
///   真正写进主源缓存槽位并回读验证为完整的章。
struct MultiSourceCompletionProgress: Sendable {
    enum Phase: Sendable {
        case mainSource
        case filling(sourceName: String)
        case finished
    }
    var phase: Phase
    var totalChapters: Int
    var settledChapters: Int
    var processedChapters: Int
    var filledChapters: Int
    var stillMissing: Int
    var filledBySource: [String: Int] = [:]
    /// 本轮优先中心（读者当前章）；无阅读位置时为 nil。
    var focusChapterIndex: Int? = nil
}

struct MultiSourceCompletionReport: Sendable {
    var totalChapters: Int = 0
    var wholeFromMain: Int = 0
    /// 备选源名 → 本轮补齐章数。
    var filledBySource: [String: Int] = [:]
    /// 补完仍不全/抓不到的主源章 index（残章已标注，空章不写占位，见编排器注）。
    var stillMissing: [Int] = []
    /// 本轮真正尝试过的备选源名（按尝试顺序）。
    var attemptedSources: [String] = []
    /// 目录都拉不到的备选源名（弱网/源失效），与「拉到了但配不上」分开记，
    /// 降级文案和重试冷却靠这个区分。
    var failedSources: [String] = []
    /// 目录拉到了、但缺章一章都没配上的备选源名。
    var unpairedSources: [String] = []
    var cancelled: Bool = false

    var filledTotal: Int { filledBySource.values.reduce(0, +) }
    var summary: String {
        var parts = ["共 \(totalChapters) 章", "主源完整 \(wholeFromMain) 章"]
        if filledTotal > 0 {
            let detail = filledBySource.sorted { $0.key < $1.key }
                .map { "\($0.key) \($0.value) 章" }.joined(separator: "、")
            parts.append("补齐 \(filledTotal) 章（\(detail)）")
        }
        if !stillMissing.isEmpty {
            parts.append("仍缺 \(stillMissing.count) 章（已标注）")
        }
        if cancelled { parts.append("已取消") }
        return parts.joined(separator: "，")
    }
}

/// 优先顺序：离读者当前章越近越先补，同距离先补后面的章（读者往前读，
/// 下一章比上一章急）。纯函数，模拟测试直接验它。
enum MultiSourceCompletionPriority {
    static func sorted(_ indices: [Int], center: Int?) -> [Int] {
        guard let center else { return indices.sorted() }
        return indices.sorted { isAhead($0, of: $1, center: center) }
    }

    /// `pending` 里下一个该抓的章的位置（动态中心：读者追上缺章时，
    /// 下一个并发槽位立刻转去补他脚下那章，不用重启整轮）。
    static func nextPosition(in pending: [Int], center: Int?) -> Int? {
        guard !pending.isEmpty else { return nil }
        guard let center else {
            return pending.indices.min { pending[$0] < pending[$1] }
        }
        return pending.indices.min { isAhead(pending[$0], of: pending[$1], center: center) }
    }

    private static func isAhead(_ lhs: Int, of rhs: Int, center: Int) -> Bool {
        let leftDistance = abs(lhs - center)
        let rightDistance = abs(rhs - center)
        if leftDistance != rightDistance { return leftDistance < rightDistance }
        let leftForward = lhs >= center
        let rightForward = rhs >= center
        if leftForward != rightForward { return leftForward }
        return lhs < rhs
    }
}

/// 后台补章编排器。主源目录为骨架逐章判定（完整缓存跳过），残章/空章记
/// missing，依次去最多 4 个备选源按章名配对补抓，完整才替换并标注来源。
///
/// 与阅读的隔离（小弟评审要点）：
/// - 主源抓取由接线层注入 `mainFetch`，走阅读共用的 `ChapterFetchManager`
///   （同章去重、`.background` 优先级），不与读者当前章抢请求、不重复抓。
/// - 备选源正文先抓进隔离的临时缓存命名空间，判完整后才一次性写进主源
///   槽位；抓取途中主源槽位纹丝不动，阅读渲染永远读不到半成品或错源元数据。
/// - 写槽位前复查：读者若已把该章抓完整，不覆盖、不冒领补齐数；写后回读
///   验证为完整才计数，进度与缓存实际一致。
/// - 空章不写「抓取失败」占位进缓存：占位会被阅读的缓存优先路径当正文
///   返回，之后主源恢复了也永远重抓不到。残章（有正文但不全）才标注。
/// - 单章重试有上限（`maxAttemptsPerChapter`，退避），全源失败如实记进
///   report 交接线层降级冷却，不在本轮里无限重试。
struct MultiSourceCompletionEngine {
    var fetcher: BookSourceFetcher = .shared
    /// 备选源上限，防请求量失控。
    var maxAlternateSources = 4
    /// 单源内并发上限。后台补章压到 2：不影响阅读优先，源站限速另有
    /// `SourceRateLimit` 按源的 concurrentRate 兜底。
    var concurrency = 2
    /// 单章单源最多尝试次数（含首次）。
    var maxAttemptsPerChapter = 2

    /// 主源单章抓取。接线层注入走 `ChapterFetchManager` 的实现（与阅读
    /// 去重）；不注入时直调 fetcher（独立工具/测试路径）。
    typealias MainChapterFetch = @Sendable (OnlineChapterRef) async throws -> ChapterPackage

    func complete(
        bookId: UUID,
        mainSource: BookSource,
        mainChapters: [OnlineChapterRef],
        candidates: [MultiSourceCompletionCandidate],
        priorityCenter: @Sendable () -> Int? = { nil },
        mainFetch: MainChapterFetch? = nil,
        onProgress: @Sendable (MultiSourceCompletionProgress) -> Void = { _ in }
    ) async -> MultiSourceCompletionReport {
        let chapters = mainChapters
            .filter { !$0.shouldRenderAsVolumeSeparator }
            .sorted { $0.index < $1.index }
        var report = MultiSourceCompletionReport(totalChapters: chapters.count)
        guard !chapters.isEmpty else { return report }

        func emit(phase: MultiSourceCompletionProgress.Phase,
                  settled: Int, processed: Int, missing: Int) {
            onProgress(MultiSourceCompletionProgress(
                phase: phase, totalChapters: chapters.count,
                settledChapters: settled, processedChapters: processed,
                filledChapters: report.filledTotal, stillMissing: missing,
                filledBySource: report.filledBySource,
                focusChapterIndex: priorityCenter()))
        }

        // MARK: 主源骨架
        var missing: [OnlineChapterRef] = []
        let mainResults = await fetchChapters(
            chapters, bookId: bookId, source: mainSource,
            priorityCenter: priorityCenter, mainFetch: mainFetch
        ) { processed, settled, knownMissing in
            emit(phase: .mainSource, settled: settled,
                 processed: processed, missing: knownMissing)
        }
        if Task.isCancelled { report.cancelled = true }
        for chapter in chapters {
            switch mainResults[chapter.index] {
            case .whole:
                report.wholeFromMain += 1
            case .incomplete, .empty, .none:
                missing.append(chapter)
            }
        }
        emit(phase: .mainSource, settled: report.wholeFromMain,
             processed: chapters.count, missing: missing.count)

        // MARK: 备选源补抓（逐源串行，源内限并发）
        var seenCandidateKeys = Set<String>()
        let alternates = candidates.filter { candidate in
            guard candidate.source.id != mainSource.id else { return false }
            let key = ChangeSourceCache.originKey(
                sourceId: candidate.source.id, bookUrl: candidate.book.bookUrl)
            return seenCandidateKeys.insert(key).inserted
        }.prefix(max(0, maxAlternateSources))
        for candidate in alternates {
            if missing.isEmpty || Task.isCancelled { break }
            let sourceName = candidate.source.bookSourceName
            report.attemptedSources.append(sourceName)
            let missingBefore = missing.count
            var filledThisSource = 0
            emit(phase: .filling(sourceName: sourceName),
                 settled: report.wholeFromMain + report.filledTotal,
                 processed: chapters.count, missing: missing.count)
            let outcome = await fill(
                missing: missing, allMainChapters: chapters,
                bookId: bookId, candidate: candidate,
                priorityCenter: priorityCenter
            ) { _ in
                filledThisSource += 1
                // 计数只在 fillOne 回读验证成功后回调，进度不超前于缓存。
                var progress = MultiSourceCompletionProgress(
                    phase: .filling(sourceName: sourceName),
                    totalChapters: chapters.count,
                    settledChapters: report.wholeFromMain + report.filledTotal + filledThisSource,
                    processedChapters: chapters.count,
                    filledChapters: report.filledTotal + filledThisSource,
                    stillMissing: max(0, missingBefore - filledThisSource),
                    filledBySource: report.filledBySource,
                    focusChapterIndex: priorityCenter())
                progress.filledBySource[sourceName, default: 0] += filledThisSource
                onProgress(progress)
            }
            switch outcome {
            case .filled(let filled):
                if !filled.isEmpty {
                    report.filledBySource[sourceName, default: 0] += filled.count
                    missing.removeAll { filled.contains($0.index) }
                }
            case .noPairing:
                report.unpairedSources.append(sourceName)
            case .failed:
                report.failedSources.append(sourceName)
            }
            emit(phase: .filling(sourceName: sourceName),
                 settled: report.wholeFromMain + report.filledTotal,
                 processed: chapters.count, missing: missing.count)
        }
        if Task.isCancelled { report.cancelled = true }

        // MARK: 残章标注（不删章、不重编号，洞要看得见；空章不写占位）
        if !report.cancelled {
            for chapter in missing {
                annotateResidual(chapter: chapter, bookId: bookId)
            }
        }
        report.stillMissing = missing.map(\.index)
        emit(phase: .finished,
             settled: report.wholeFromMain + report.filledTotal,
             processed: chapters.count, missing: missing.count)
        return report
    }

    // MARK: 单源批量抓取

    /// 返回 index → 完整性。已有完整缓存直接判 whole 不重抓；残章缓存
    /// 要强制重抓一次主源（缓存优先路径会把残章原样返回，不清槽位永远
    /// 判残），重抓更差就恢复残章快照（有胜无、长胜短）。
    private func fetchChapters(
        _ chapters: [OnlineChapterRef],
        bookId: UUID,
        source: BookSource,
        priorityCenter: @Sendable () -> Int?,
        mainFetch: MainChapterFetch?,
        onProgress: (Int, Int, Int) -> Void = { _, _, _ in }
    ) async -> [Int: ChapterCompleteness] {
        var results: [Int: ChapterCompleteness] = [:]
        var pending: [OnlineChapterRef] = []
        for chapter in chapters {
            if let cached = fetcher.loadChapterPackageSync(
                bookId: bookId, chapterIndex: chapter.index,
                expectedSourceURL: chapter.url, expectedTOCTitle: chapter.title),
               cached.state == .cached,
               ChapterCompletenessJudge.judge(cached.content).isWhole {
                results[chapter.index] = .whole
            } else {
                pending.append(chapter)
            }
        }
        var processed = results.count
        var settled = results.count
        onProgress(processed, settled, 0)
        guard !pending.isEmpty else { return results }

        let fetcher = fetcher
        let maxAttempts = max(1, maxAttemptsPerChapter)
        let width = max(1, concurrency)
        // 结果汇总在任务组外串行做，进度计数不并发写。
        await withTaskGroup(of: (Int, ChapterCompleteness).self) { group in
            var remaining = pending
            // 每次取章都按最新优先中心选：读者追上缺章，下一个槽位就补那章。
            func takeNext() -> OnlineChapterRef? {
                guard !remaining.isEmpty, !Task.isCancelled else { return nil }
                let position = MultiSourceCompletionPriority.nextPosition(
                    in: remaining.map(\.index), center: priorityCenter()) ?? 0
                return remaining.remove(at: position)
            }
            for _ in 0..<min(width, remaining.count) {
                guard let chapter = takeNext() else { break }
                group.addTask(priority: .background) {
                    (chapter.index, await Self.fetchMainOne(
                        chapter: chapter, bookId: bookId, source: source,
                        fetcher: fetcher, mainFetch: mainFetch,
                        maxAttempts: maxAttempts))
                }
            }
            while let (index, verdict) = await group.next() {
                results[index] = verdict
                processed += 1
                if verdict.isWhole { settled += 1 }
                onProgress(processed, settled, processed - settled)
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let chapter = takeNext() {
                    group.addTask(priority: .background) {
                        (chapter.index, await Self.fetchMainOne(
                            chapter: chapter, bookId: bookId, source: source,
                            fetcher: fetcher, mainFetch: mainFetch,
                            maxAttempts: maxAttempts))
                    }
                }
            }
        }
        return results
    }

    private static func fetchMainOne(
        chapter: OnlineChapterRef,
        bookId: UUID,
        source: BookSource,
        fetcher: BookSourceFetcher,
        mainFetch: MainChapterFetch?,
        maxAttempts: Int
    ) async -> ChapterCompleteness {
        // 残章快照：强制重抓前先留底，重抓失败/更短就恢复。
        var residualSnapshot: String?
        if let cached = fetcher.loadChapterPackageSync(
            bookId: bookId, chapterIndex: chapter.index,
            expectedSourceURL: chapter.url, expectedTOCTitle: chapter.title),
           cached.state == .cached {
            let verdict = ChapterCompletenessJudge.judge(cached.content)
            if verdict.isWhole { return .whole }
            let body = ChapterCompletenessJudge.strippingAnnotations(cached.content)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { residualSnapshot = cached.content }
            // 清槽位逼真抓：不清的话缓存优先路径把残章/标注原样返回，
            // 主源修好了也永远拿不到。读者此刻打开这章会走阅读自己的
            // 抓取（与 mainFetch 同管理器去重），不会读到空槽位当正文。
            fetcher.clearChapterCache(bookId: bookId, chapterIndex: chapter.index)
        }

        var lastVerdict: ChapterCompleteness = residualSnapshot == nil ? .empty : .incomplete(reason: "主源重抓失败，保留残章")
        for attempt in 0..<maxAttempts {
            if Task.isCancelled { break }
            do {
                let package: ChapterPackage
                if let mainFetch {
                    package = try await mainFetch(chapter)
                } else {
                    package = try await fetcher.fetchChapterPackage(
                        ref: chapter, bookId: bookId, source: source)
                }
                let verdict = ChapterCompletenessJudge.judge(package.content)
                switch verdict {
                case .whole:
                    return .whole
                case .incomplete:
                    // 有正文的残章留着（还是故事），交给备选源补；
                    // 与快照比长短，短的那个不占槽位。
                    if let residualSnapshot,
                       strippedCount(residualSnapshot) > strippedCount(package.content) {
                        restore(residualSnapshot, chapter: chapter,
                                bookId: bookId, fetcher: fetcher)
                    }
                    return .incomplete(reason: "主源正文不全")
                case .empty:
                    // 换源通知/空正文占了槽位会堵死下一次抓取，清掉再重试。
                    fetcher.clearChapterCache(bookId: bookId, chapterIndex: chapter.index)
                    lastVerdict = .empty
                }
            } catch {
                if Task.isCancelled { break }
                lastVerdict = residualSnapshot == nil
                    ? .empty : .incomplete(reason: "主源重抓失败，保留残章")
            }
            if attempt + 1 < maxAttempts, !Task.isCancelled {
                // 退避：第 1 次失败等 0.8s，第 2 次起 2s 封顶，防弱网连打。
                let delay: UInt64 = attempt == 0 ? 800_000_000 : 2_000_000_000
                try? await Task.sleep(nanoseconds: delay)
            }
        }
        if let residualSnapshot {
            // 槽位里没有更好的正文时把残章放回去（有胜无）。
            let current = fetcher.loadChapterPackageSync(
                bookId: bookId, chapterIndex: chapter.index,
                expectedSourceURL: chapter.url, expectedTOCTitle: chapter.title)
            let currentIsBetter = current.map {
                ChapterCompletenessJudge.judge($0.content).isWhole
                    || strippedCount($0.content) >= strippedCount(residualSnapshot)
            } ?? false
            if !currentIsBetter {
                restore(residualSnapshot, chapter: chapter,
                        bookId: bookId, fetcher: fetcher)
            }
            return .incomplete(reason: "主源重抓失败，保留残章")
        }
        return lastVerdict
    }

    private static func strippedCount(_ text: String) -> Int {
        ChapterCompletenessJudge.strippingAnnotations(text)
            .trimmingCharacters(in: .whitespacesAndNewlines).count
    }

    private static func restore(
        _ content: String, chapter: OnlineChapterRef,
        bookId: UUID, fetcher: BookSourceFetcher
    ) {
        _ = try? fetcher.saveToCache(
            content: content, bookId: bookId, chapterIndex: chapter.index,
            sourceURL: chapter.url, tocTitle: chapter.title,
            extractedTitle: chapter.title)
    }

    // MARK: 备选源补一轮

    private enum FillOutcome {
        case filled(Set<Int>)
        case noPairing
        case failed
    }

    /// 返回本轮结果。备选正文只进隔离缓存，判完整、写主槽位、回读验证
    /// 三步都过才算补齐一章并回调 `onFilled`。
    private func fill(
        missing: [OnlineChapterRef],
        allMainChapters: [OnlineChapterRef],
        bookId: UUID,
        candidate: MultiSourceCompletionCandidate,
        priorityCenter: @Sendable () -> Int?,
        onFilled: (Int) -> Void = { _ in }
    ) async -> FillOutcome {
        // 详情解析拿真 tocUrl，再拉目录（与普通阅读同路径）。
        let altChapters: [OnlineChapterRef]
        do {
            let info = try await fetcher.fetchBookInfoPackage(
                url: candidate.book.bookUrl, source: candidate.source,
                knownBook: candidate.book)
            let toc = try await fetcher.fetchTOCPackage(
                tocUrl: info.tocUrl, source: candidate.source,
                runtimeVariables: info.runtimeVariables,
                detailPage: info.onlineBook.detailPage)
            altChapters = toc.chapters
        } catch {
            return .failed
        }
        guard !altChapters.isEmpty, !Task.isCancelled else {
            return Task.isCancelled ? .filled([]) : .failed
        }

        // 用全目录配对：三级配对的相对位置比要按整本书算，
        // 只拿 missing 子集算位置会错位。配完再过滤到 missing。
        let missingIndices = Set(missing.map(\.index))
        var pairing = ChapterPairing.pair(
            main: allMainChapters.map {
                ChapterPairing.Entry(index: $0.index, title: $0.title, isVolume: false)
            },
            alternate: altChapters.map {
                ChapterPairing.Entry(
                    index: $0.index, title: $0.title,
                    isVolume: $0.shouldRenderAsVolumeSeparator)
            })
        pairing = pairing.filter { missingIndices.contains($0.key) }
        guard !pairing.isEmpty else { return .noPairing }

        let altByIndex = Dictionary(
            altChapters.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
        let mainByIndex = Dictionary(
            missing.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })

        var targets: [(main: OnlineChapterRef, alt: OnlineChapterRef)] = []
        for (mainIndex, altIndex) in pairing {
            guard let main = mainByIndex[mainIndex], let alt = altByIndex[altIndex]
            else { continue }
            targets.append((main, alt))
        }
        guard !targets.isEmpty else { return .noPairing }

        // 隔离命名空间：备选抓取的缓存写入全落在这里，主源槽位只在
        // 判完整后被一次性覆盖。进程被杀时残留的隔离目录由下一轮
        // 同 book+source 的确定性 id 复用并在开工前清掉，不无限泄漏。
        let isolatedBookId = Self.isolatedCacheBookId(
            bookId: bookId, sourceId: candidate.source.id)
        fetcher.clearAllChapterCache(bookId: isolatedBookId)
        defer { fetcher.clearAllChapterCache(bookId: isolatedBookId) }

        let fetcher = fetcher
        let source = candidate.source
        let maxAttempts = max(1, maxAttemptsPerChapter)
        var filled: Set<Int> = []
        let width = max(1, concurrency)
        await withTaskGroup(of: Int?.self) { group in
            var remaining = targets
            func takeNext() -> (main: OnlineChapterRef, alt: OnlineChapterRef)? {
                guard !remaining.isEmpty, !Task.isCancelled else { return nil }
                let position = MultiSourceCompletionPriority.nextPosition(
                    in: remaining.map(\.main.index), center: priorityCenter()) ?? 0
                return remaining.remove(at: position)
            }
            for _ in 0..<min(width, remaining.count) {
                guard let target = takeNext() else { break }
                group.addTask(priority: .background) {
                    await Self.fillOne(
                        main: target.main, alt: target.alt, bookId: bookId,
                        isolatedBookId: isolatedBookId,
                        source: source, fetcher: fetcher,
                        maxAttempts: maxAttempts)
                }
            }
            while let done = await group.next() {
                if let done {
                    filled.insert(done)
                    onFilled(done)
                }
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let target = takeNext() {
                    group.addTask(priority: .background) {
                        await Self.fillOne(
                            main: target.main, alt: target.alt, bookId: bookId,
                            isolatedBookId: isolatedBookId,
                            source: source, fetcher: fetcher,
                            maxAttempts: maxAttempts)
                    }
                }
            }
        }
        return .filled(filled)
    }

    private static func fillOne(
        main: OnlineChapterRef,
        alt: OnlineChapterRef,
        bookId: UUID,
        isolatedBookId: UUID,
        source: BookSource,
        fetcher: BookSourceFetcher,
        maxAttempts: Int
    ) async -> Int? {
        // 备选章以主源 index 抓进隔离槽位，配对关系不靠缓存元数据记。
        var altRef = alt
        altRef.index = main.index
        for attempt in 0..<maxAttempts {
            if Task.isCancelled { return nil }
            do {
                let package = try await fetcher.fetchChapterPackage(
                    ref: altRef, bookId: isolatedBookId, source: source)
                let body = ChapterCompletenessJudge.strippingAnnotations(package.content)
                guard ChapterCompletenessJudge.judge(body).isWhole else {
                    // 备选也是残章：不替换、不重试同一源（正文不会自己变全），
                    // 清隔离槽位防下一轮缓存优先把残章原样返回。
                    fetcher.clearChapterCache(
                        bookId: isolatedBookId, chapterIndex: main.index)
                    return nil
                }
                // 写前复查：读者已把这章抓完整就不覆盖，也不冒领补齐数。
                if let current = fetcher.loadChapterPackageSync(
                    bookId: bookId, chapterIndex: main.index,
                    expectedSourceURL: main.url, expectedTOCTitle: main.title),
                   current.state == .cached,
                   ChapterCompletenessJudge.judge(current.content).isWhole {
                    return nil
                }
                let annotated = body.trimmingCharacters(in: .whitespacesAndNewlines)
                    + "\n\n（本章由「\(source.bookSourceName)」补齐）"
                try fetcher.saveToCache(
                    content: annotated, bookId: bookId,
                    chapterIndex: main.index, sourceURL: main.url,
                    tocTitle: main.title, extractedTitle: main.title)
                // 回读验证：写进去的必须是完整章，计数才与缓存实际一致。
                guard let verified = fetcher.loadChapterPackageSync(
                    bookId: bookId, chapterIndex: main.index,
                    expectedSourceURL: main.url, expectedTOCTitle: main.title),
                      verified.state == .cached,
                      ChapterCompletenessJudge.judge(verified.content).isWhole
                else { return nil }
                return main.index
            } catch {
                fetcher.clearChapterCache(
                    bookId: isolatedBookId, chapterIndex: main.index)
                if attempt + 1 < maxAttempts, !Task.isCancelled {
                    let delay: UInt64 = attempt == 0 ? 800_000_000 : 2_000_000_000
                    try? await Task.sleep(nanoseconds: delay)
                    continue
                }
                return nil
            }
        }
        return nil
    }

    /// 备选源隔离缓存的确定性 id：同书同源永远同一个，杀进程残留可复用清理，
    /// 且与任何真实 bookId 不同（异或常量翻转首字节）。
    static func isolatedCacheBookId(bookId: UUID, sourceId: UUID) -> UUID {
        var bookBytes: [UInt8] = []
        var sourceBytes: [UInt8] = []
        withUnsafeBytes(of: bookId.uuid) { bookBytes = Array($0) }
        withUnsafeBytes(of: sourceId.uuid) { sourceBytes = Array($0) }
        var bytes = zip(bookBytes, sourceBytes).map { $0 ^ $1 }
        bytes[0] ^= 0xA5
        bytes[15] ^= 0x5A
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    // MARK: 残章标注

    private func annotateResidual(chapter: OnlineChapterRef, bookId: UUID) {
        guard let cached = fetcher.loadChapterPackageSync(
            bookId: bookId, chapterIndex: chapter.index,
            expectedSourceURL: chapter.url, expectedTOCTitle: chapter.title),
              cached.state == .cached else {
            // 空章不写占位：占位进缓存会被阅读当正文返回，且堵死重抓。
            // 洞靠状态模型的仍缺数显形，不靠假正文。
            return
        }
        if ChapterCompletenessJudge.judge(cached.content).isWhole {
            return // 读者刚抓完整，别把标注盖回去。
        }
        let body = ChapterCompletenessJudge.strippingAnnotations(cached.content)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        let annotated = body + "\n\n（本章不全）"
        if cached.content == annotated { return }
        _ = try? fetcher.saveToCache(
            content: annotated, bookId: bookId, chapterIndex: chapter.index,
            sourceURL: chapter.url, tocTitle: chapter.title,
            extractedTitle: chapter.title)
    }
}
