import Foundation
import PhotosUI
import SwiftUI
import UIKit
import Vision

// 截图扫描导入（2026-12-19 overhaul）：
// 旧版 OCR 清洗太薄（界面词混入、书名碎片、作者粘连）、且导入时才搜书，
// 搜到什么源、目录能不能读全靠运气，还会重复加已在书架的书。
// 新版流程：选截图 → Vision OCR（带 boundingBox / confidence）→ 清洗
// （界面词黑名单、去书名号/序号、作者后缀截断、纯数字过滤、同列紧邻碎片
// 拼回、归一化去重）→ 逐本验证（已在书架直接标已存在；并发搜前 12 个源，
// 只留书名精确/包含命中，精确优先逐个 fetchTOC 验目录，首个可读的源才算
// verified 并存下 book + chapters）→ 批量加书架只加 verified 且勾选的，
// 加入前再按书名+作者去重。未找到/目录不可读的不可勾选，不静默丢弃、
// 逐行标注原因；改了书名会回到待验证，可点「验证/重试」重新验。

struct ScreenshotImportView: View {
@EnvironmentObject private var store: BookStore
@Environment(\.dismiss) private var dismiss

@State private var pickerItem: PhotosPickerItem?
@State private var image: UIImage?
@State private var candidates: [Candidate] = []
@State private var isRecognizing = false
@State private var isVerifying = false
@State private var verifyDone = 0
@State private var verifyTotal = 0
/// 验证任务代次：换图/重试时递增，旧任务的结果与进度一律作废，
/// 避免旧任务收尾时把新一轮的 isVerifying / 进度冲掉。
@State private var verifyGeneration = 0
@State private var verifyTask: Task<Void, Never>?

struct Candidate: Identifiable {
let id = UUID()
var title: String
/// 只有 verified 默认勾选；其余状态一律不勾且不可勾。
var selected = false
var status: Status = .pending
/// 验证通过时存下的书与目录，批量加入时直接用，不再二次搜索。
var verifiedBook: OnlineBook?
var verifiedChapters: [OnlineChapterRef] = []
/// 验证时用的查询书名，编辑书名后与之比对判断是否要重新验证。
var verifiedQuery: String?

enum Status: Equatable {
case pending
case verifying
/// ✓源名 · 作者 · N章
case verified(sourceName: String, author: String, chapterCount: Int)
case exists
case failed(String)
case added(sourceName: String, author: String, chapterCount: Int)
}

var isSelectable: Bool {
if case .verified = status { return true}
return false
}
}

private var selectableCheckedCount: Int {
candidates.filter { $0.selected && $0.isSelectable}.count
}

var body: some View {
NavigationStack {
List {
Section {
PhotosPicker(selection: $pickerItem, matching:.images) {
Label(
image == nil ? localized("选择截图"): localized("换一张截图"),
systemImage: "photo.on.rectangle"
)
}
if let image {
Image(uiImage: image)
.resizable()
.scaledToFit()
.frame(maxHeight: 220)
.clipShape(RoundedRectangle(cornerRadius: 12, style:.continuous))
}
if isRecognizing {
HStack(spacing: 8) {
ProgressView()
Text(localized("识别中…"))
.font(DSFont.caption)
.foregroundStyle(DSColor.textSecondary)
}
}
if isVerifying {
VStack(alignment:.leading, spacing: 6) {
ProgressView(
value: Double(verifyDone),
total: Double(max(verifyTotal, 1))
)
Text(String(
format: localized("验证中 %d/%d…"),
verifyDone, verifyTotal
))
.font(DSFont.caption)
.foregroundStyle(DSColor.textSecondary)
}
}
if image != nil,!isRecognizing, candidates.isEmpty {
Text(localized("没识别到书名，换一张更清晰的截图试试"))
.font(DSFont.caption)
.foregroundStyle(DSColor.textSecondary)
}
}

if !candidates.isEmpty {
Section {
ForEach($candidates) { $candidate in
screenshotImportCandidateRow($candidate)
}
} header: {
Text(String(
format: localized("识别到 %d 本，可加入 %d 本"),
candidates.count, selectableCheckedCount
))
} footer: {
Text(localized("只有目录验证可读的书能勾选加入；改了书名需重新验证"))
}
}
}
.navigationTitle(localized("截图扫描导入"))
.toolbarTitleDisplayMode(.inline)
.toolbar {
ToolbarItem(placement:.cancellationAction) {
Button(localized("关闭")) { dismiss()}
}
ToolbarItem(placement:.confirmationAction) {
Button(localized("批量加书架")) {
addSelectedToShelf()
}
.disabled(isRecognizing || isVerifying || selectableCheckedCount == 0)
}
}
.onChange(of: pickerItem) { _, item in
Task { await loadAndRecognize(item)}
}
.onDisappear {
verifyTask?.cancel()
}
}
}

// MARK: - 候选行

@MainActor @ViewBuilder
private func screenshotImportCandidateRow(_ candidate: Binding<Candidate>) -> some View {
HStack(spacing: 12) {
Button {
candidate.wrappedValue.selected.toggle()
} label: {
Image(systemName: checkIconName(candidate.wrappedValue))
.foregroundStyle(checkIconColor(candidate.wrappedValue))
.opacity(candidate.wrappedValue.isSelectable || isAdded(candidate.wrappedValue) ? 1 : 0.35)
}
.buttonStyle(.plain)
.disabled(!candidate.wrappedValue.isSelectable)

VStack(alignment:.leading, spacing: 2) {
TextField(localized("书名"), text: candidate.title)
.lineLimit(1)
.autocorrectionDisabled()
.disabled(isAdded(candidate.wrappedValue))
.onChange(of: candidate.wrappedValue.title) { _, newTitle in
handleTitleEdit(id: candidate.wrappedValue.id, newTitle: newTitle)
}
HStack(spacing: 8) {
statusText(candidate.wrappedValue.status)
Spacer(minLength: 0)
if needsRetry(candidate.wrappedValue),!isVerifying {
Button(retryLabel(candidate.wrappedValue)) {
startVerification(ids: [candidate.wrappedValue.id])
}
.font(DSFont.caption)
.buttonStyle(.borderless)
}
}
}
}
}

private func isAdded(_ candidate: Candidate) -> Bool {
if case .added = candidate.status { return true}
return false
}

private func needsRetry(_ candidate: Candidate) -> Bool {
switch candidate.status {
case .pending, .failed: return true
default: return false
}
}

private func retryLabel(_ candidate: Candidate) -> String {
if case .failed = candidate.status { return localized("重试")}
return localized("验证")
}

private func checkIconName(_ candidate: Candidate) -> String {
if isAdded(candidate) { return "checkmark.circle.fill"}
return candidate.selected && candidate.isSelectable ? "checkmark.circle.fill" : "circle"
}

private func checkIconColor(_ candidate: Candidate) -> Color {
if isAdded(candidate) { return.green}
return candidate.selected && candidate.isSelectable ? DSColor.accent : DSColor.textSecondary
}

@MainActor @ViewBuilder
private func statusText(_ status: Candidate.Status) -> some View {
switch status {
case .pending:
Text(localized("待验证"))
.font(DSFont.caption)
.foregroundStyle(DSColor.textSecondary)
case .verifying:
Text(localized("验证中…"))
.font(DSFont.caption)
.foregroundStyle(DSColor.accent)
case .verified(let sourceName, let author, let chapterCount):
Text("✓" + verifiedDetail(sourceName: sourceName, author: author, chapterCount: chapterCount))
.font(DSFont.caption)
.foregroundStyle(.green)
.lineLimit(1)
case .exists:
Text(localized("已在书架"))
.font(DSFont.caption)
.foregroundStyle(DSColor.textSecondary)
case .failed(let reason):
Text(reason)
.font(DSFont.caption)
.foregroundStyle(.orange)
.lineLimit(1)
case .added(let sourceName, let author, let chapterCount):
Text(localized("已加书架") + " · "
+ verifiedDetail(sourceName: sourceName, author: author, chapterCount: chapterCount))
.font(DSFont.caption)
.foregroundStyle(.green)
.lineLimit(1)
}
}

private func verifiedDetail(sourceName: String, author: String, chapterCount: Int) -> String {
var parts = [sourceName]
if !author.isEmpty { parts.append(author)}
parts.append(String(format: localized("%d章"), chapterCount))
return parts.joined(separator: " · ")
}

/// 改书名后旧验证结果不再可信：回到待验证、取消勾选、清掉存下的
/// book/chapters。验证中/已加入的不动（验证中靠标题快照比对作废结果）。
@MainActor
private func handleTitleEdit(id: UUID, newTitle: String) {
guard let index = candidates.firstIndex(where: { $0.id == id}) else { return}
switch candidates[index].status {
case .added, .verifying, .pending:
return
case .verified:
let normalized = Self.normalize(newTitle)
if normalized == Self.normalize(candidates[index].verifiedQuery ?? "")
|| normalized == Self.normalize(candidates[index].verifiedBook?.name ?? "") {
return
}
case .exists, .failed:
break
}
candidates[index].status = .pending
candidates[index].selected = false
candidates[index].verifiedBook = nil
candidates[index].verifiedChapters = []
candidates[index].verifiedQuery = nil
}

// MARK: - 识别

@MainActor
private func loadAndRecognize(_ item: PhotosPickerItem?) async {
guard let item,
let data = try? await item.loadTransferable(type: Data.self),
let uiImage = UIImage(data: data) else { return}
// 换图先作废上一轮验证，避免旧结果落到新候选上。
verifyTask?.cancel()
verifyGeneration += 1
isVerifying = false
image = uiImage
candidates = []
isRecognizing = true
let titles = await Self.recognizeTitles(in: uiImage)
isRecognizing = false
candidates = titles.map { Candidate(title: $0)}
if !candidates.isEmpty {
startVerification(ids: candidates.map(\.id))
}
}

/// Vision OCR：保留 boundingBox 与 confidence 供碎片拼回和低置信过滤，
/// 再清洗成候选书名（清洗规则见 cleanTitle / mergeFragments）。
nonisolated static func recognizeTitles(in image: UIImage) async -> [String] {
guard let cgImage = image.cgImage else { return []}
// CGImage 不可变但 SDK 未标注 Sendable，直接被 Task.detached 捕获在
// Swift 6 complete 下报 capture of non-Sendable；用盒子传递。
let imageBox = ScreenshotCGImageBox(image: cgImage)
let fragments: [ScreenshotOCRFragment] = await Task.detached(priority:.userInitiated) {
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
request.usesLanguageCorrection = true
let handler = VNImageRequestHandler(cgImage: imageBox.image, options: [:])
try? handler.perform([request])
return (request.results ?? []).compactMap { observation in
guard let top = observation.topCandidates(1).first else { return nil}
return ScreenshotOCRFragment(
text: top.string,
box: observation.boundingBox,
confidence: top.confidence
)
}
}.value

// 低置信多半是封面花字/背景噪声；带书名号的即使低置信也留给清洗判断。
let kept = fragments.filter { $0.confidence >= 0.3 || $0.text.contains("《")}
let merged = mergeFragments(kept)
var seen: Set<String> = []
return merged.compactMap { fragment in
guard let title = cleanTitle(fragment.text) else { return nil}
let key = normalize(title)
guard !key.isEmpty, seen.insert(key).inserted else { return nil}
return title
}
}

// MARK: - OCR 碎片拼回

/// 同列紧邻碎片拼回：书名在网格里折成两行、或同一行被 OCR 切成两段时，
/// 按位置拼回一整行。保守合并——作者行字号通常更小（高度比不符）、
/// 元数据/界面词不参与、上下两行还要像「未完 + 续行」，避免把上下两本
/// 书的标题误拼成一本。
nonisolated private static func mergeFragments(
_ fragments: [ScreenshotOCRFragment]
) -> [ScreenshotOCRFragment] {
// 阅读顺序：自上而下（Vision 坐标原点在左下，maxY 大者在上），同排左→右。
let sorted = fragments.sorted { a, b in
let rowA = Int(a.box.maxY / 0.05)
let rowB = Int(b.box.maxY / 0.05)
if rowA != rowB { return rowA > rowB}
return a.box.minX < b.box.minX
}
var merged: [ScreenshotOCRFragment] = []
for fragment in sorted {
if let parentIndex = merged.indices.last(where: {
canMerge(merged[$0], fragment)
}) {
let parent = merged[parentIndex]
merged[parentIndex] = ScreenshotOCRFragment(
text: joinFragments(parent.text, fragment.text),
box: parent.box.union(fragment.box),
confidence: min(parent.confidence, fragment.confidence)
)
} else {
merged.append(fragment)
}
}
return merged
}

nonisolated private static func canMerge(
_ upper: ScreenshotOCRFragment,
_ lower: ScreenshotOCRFragment
) -> Bool {
// 界面词/元数据/作者行不参与拼接，留给清洗阶段单独过滤。
guard !isNonTitleLine(upper.text),!isNonTitleLine(lower.text) else { return false}
let combinedCount = upper.text.count + lower.text.count
guard combinedCount <= 32 else { return false}
let heightRatio = upper.box.height / max(lower.box.height, 0.0001)
guard heightRatio >= 0.65, heightRatio <= 1.5 else { return false}

// 同一行被切成左右两段：纵向重叠过半、横向间隙小。
let yOverlap = min(upper.box.maxY, lower.box.maxY)
- max(upper.box.minY, lower.box.minY)
let xGap = lower.box.minX - upper.box.maxX
if yOverlap > 0.5 * min(upper.box.height, lower.box.height),
xGap >= -0.01, xGap <= 0.03 {
return true
}

// 上下折行：同列（左缘对齐或横向重叠过半）、行距紧（小于 0.6 倍行高，
// 两本独立书的标题之间通常有作者行/留白隔开，达不到这么紧）。
let xOverlap = min(upper.box.maxX, lower.box.maxX)
- max(upper.box.minX, lower.box.minX)
let sameColumn = abs(upper.box.minX - lower.box.minX) < 0.025
|| xOverlap > 0.5 * min(upper.box.width, lower.box.width)
let yGap = upper.box.minY - lower.box.maxY
let avgHeight = (upper.box.height + lower.box.height) / 2
guard sameColumn, yGap >= -0.005, yGap <= 0.6 * avgHeight else { return false}
// 还要像折行：上行以未完的词结尾、下行以续行词开头，
// 或下行明显更短（折行尾巴），或上行够宽像顶满了列宽。
let upperTrimmed = upper.text.trimmingCharacters(in:.whitespaces)
let lowerTrimmed = lower.text.trimmingCharacters(in:.whitespaces)
let incompleteEndings = ["的", "之", "与", "和", "在", "是", "了", "《", "（", "(", "·", "—", "-"]
let continuationStarts = ["》", "）", ")", "】", "的", "之", "与", "和"]
if incompleteEndings.contains(where: { upperTrimmed.hasSuffix($0)}) { return true}
if continuationStarts.contains(where: { lowerTrimmed.hasPrefix($0)}) { return true}
if lowerTrimmed.count <= 4, upperTrimmed.count >= 4 { return true}
if upper.box.width > 0.18, lowerTrimmed.count <= upperTrimmed.count { return true}
return false
}

nonisolated private static func joinFragments(_ a: String, _ b: String) -> String {
let left = a.trimmingCharacters(in:.whitespaces)
let right = b.trimmingCharacters(in:.whitespaces)
// 两边都是西文才补空格，中文直接拼。
let needsSpace = (left.last?.isASCII ?? false) && (right.first?.isASCII ?? false)
&& (left.last?.isLetter ?? false) && (right.first?.isLetter ?? false)
return needsSpace ? left + " " + right: left + right
}

// MARK: - 书名清洗

/// 界面词黑名单：各阅读 App 的导航/栏目/状态词与 App 名本身。
nonisolated private static let uiBlacklist: Set<String> = [
"书架", "我的书架", "发现", "搜索", "设置", "正在追", "正在追读", "追读",
"待看新书", "待看", "新书", "继续阅读", "最近阅读", "阅读记录", "历史记录",
"排行榜", "榜单", "热门", "热门推荐", "推荐", "为你推荐", "猜你喜欢",
"全部", "分类", "完结", "连载", "已完结", "连载中", "免费", "书城",
"首页", "我的", "收藏", "我的收藏", "加入书架", "开始阅读", "立即阅读",
"目录", "简介", "详情", "评论", "书评", "评分", "字数", "最新章节",
"章节目录", "作品信息", "作者说", "本章说", "书友圈", "换一换",
"热门搜索", "搜索历史", "清空", "取消", "确定", "返回", "编辑", "删除",
"全选", "已选", "筛选", "排序", "男生", "女生", "出版", "漫画", "有声",
"听书", "精选", "月票", "推荐票", "打赏", "订阅", "活动", "福利",
"签到", "任务", "书单", "专题", "强推", "三江", "封推", "编辑推荐",
"本周强推", "登录", "注册", "关注", "粉丝", "点赞", "分享", "更多",
"会员", "下载", "缓存", "离线", "阅读", "书库", "文库", "完本",
// App 名
"起点读书", "起点中文网", "番茄小说", "晋江", "晋江文学城", "长佩",
"长佩文学", "微信读书", "QQ阅读", "掌阅", "书旗小说", "七猫小说",
"塔读小说", "纵横中文网", "潇湘书院", "红袖添香", "咪咕阅读",
"喜马拉雅", "得间小说", "疯读小说", "河马小说", "飞卢小说", "刺猬猫",
]

/// 包含匹配用的界面长短语：辨识度高，占整行绝大部分时整行丢弃。
nonisolated private static let uiPhraseBlacklist: [String] = [
"正在追", "待看新书", "继续阅读", "最近阅读", "阅读记录", "历史记录",
"加入书架", "开始阅读", "立即阅读", "热门推荐", "为你推荐", "猜你喜欢",
"热门搜索", "搜索历史", "章节目录", "作品信息", "编辑推荐", "本周强推",
"本章说", "书友圈", "我的书架", "我的收藏", "起点读书", "起点中文网",
"番茄小说", "晋江文学城", "长佩文学", "微信读书", "书旗小说", "七猫小说",
"塔读小说", "纵横中文网", "潇湘书院", "红袖添香", "咪咕阅读",
]

/// 元数据行特征：字数/评分/更新时间/热度等，整行不是书名。
nonisolated private static let metadataKeywords = [
"万字", "千字", "评分", "人气", "收藏数", "点击量", "更新于",
"分钟前", "小时前", "天前", "刚刚更新", "字数：", "字数:",
"作者：", "作者:", "著者：", "著者:",
]

nonisolated private static func isNonTitleLine(_ raw: String) -> Bool {
let trimmed = raw.trimmingCharacters(in:.whitespacesAndNewlines)
if uiBlacklist.contains(trimmed) { return true}
if metadataKeywords.contains(where: { trimmed.contains($0)}) { return true}
return false
}

/// 清洗一行 OCR 文本成候选书名；不是书名的返回 nil。
nonisolated static func cleanTitle(_ raw: String) -> String? {
var title = raw.trimmingCharacters(in:.whitespacesAndNewlines)
guard !title.isEmpty else { return nil}

// 有《书名》就只取书名号内（行里常带作者/状态等尾巴）。
if let match = title.range(of: "《[^》]{2,30}》", options:.regularExpression) {
title = String(title[match])
.trimmingCharacters(in: CharacterSet(charactersIn: "《》"))
}

// 去序号前缀：[1] / 1. / 1、 / 一、 / No.1 / TOP1 / 榜单圆点等。
let serialPatterns = [
"^\\[\\s*\\d{1,3}\\s*\\]\\s*",
"^[\\u3010(（]\\s*\\d{1,3}\\s*[\\u3011)）]\\s*",
"^\\d{1,3}\\s*[.、:：)）]\\s*",
"^\\d{1,3}\\s+",
"^[一二三四五六七八九十百]{1,3}\\s*[.、:：)）]\\s*",
"(?i)^no\\.?\\s*\\d+\\s*",
"(?i)^top\\s*\\d+\\s*",
"^[•·\\-—*★☆◆◇■□▲△►>]\\s*",
]
for pattern in serialPatterns {
title = title.replacingOccurrences(
of: pattern, with: "", options:.regularExpression
)
}

// 作者后缀截断：书名 作者：X / 书名 X著 / 书名 / X / 书名 - X / 书名（X著）。
// 截完至少剩 2 字才生效，防止把书名本身截没。
let authorPatterns = [
"\\s*(作者|著者)\\s*[:：].*$",
"\\s+\\S{1,10}\\s*著\\s*$",
"\\s*[/／|｜]\\s*\\S{1,12}\\s*$",
"\\s+[-—–]\\s+(?!上册|下册|中册|全本|完结)\\S{1,12}\\s*$",
"\\s*[（(][^）)]{0,10}(著|作者)[）)]\\s*$",
]
for pattern in authorPatterns {
let stripped = title.replacingOccurrences(
of: pattern, with: "", options:.regularExpression
).trimmingCharacters(in:.whitespaces)
if stripped.count >= 2 { title = stripped}
}

// 状态/章节尾巴：更新至…、第X章…、（完结）等。
let tailPatterns = [
"\\s*(更新至|更新到|连载至|最新章节|已完结|连载中).*$",
"\\s*第\\s*\\d+\\s*[章节回].*$",
"(?i)\\s*[（(](完结|连载|全本|免费|vip)[）)]\\s*$",
]
for pattern in tailPatterns {
let stripped = title.replacingOccurrences(
of: pattern, with: "", options:.regularExpression
).trimmingCharacters(in:.whitespaces)
if stripped.count >= 2 { title = stripped}
}

// 中文之间的空格多半是 OCR 切分，合上；西文空格保留。
title = title.replacingOccurrences(
of: "(?<=[\\u4e00-\\u9fff])\\s+(?=[\\u4e00-\\u9fff])",
with: "", options:.regularExpression
)
title = title.trimmingCharacters(
in: CharacterSet(charactersIn: "《》[]()（）·-—:：,，.。!！?？\"'“”‘’|/／").union(.whitespaces)
)

// 过滤：长度、纯数字/日期/时间、无字母、数字占比过高、简介句。
guard title.count >= 2, title.count <= 30 else { return nil}
guard title.contains(where: { $0.isLetter}) else { return nil}
let digitCount = title.filter { $0.isNumber}.count
guard Double(digitCount) / Double(title.count) <= 0.6 else { return nil}
if title.range(of: "^\\d+(\\.\\d+)?(分|万|亿|%|w|W)?$",
options:.regularExpression) != nil { return nil}
if title.range(of: "^\\d{4}[-/.年]\\d{1,2}([-/.月]\\d{1,2}日?)?$",
options:.regularExpression) != nil { return nil}
if title.contains("。") { return nil}
let lowered = title.lowercased()
if lowered.contains("http") || lowered.contains(".com") { return nil}

// 界面词：精确命中整行丢弃；包含匹配只用辨识度高的长短语（如「正在追读(3)」），
// 短词如「我的/阅读」只做精确匹配，否则会误杀「我的总裁」这类正常书名。
if uiBlacklist.contains(title) { return nil}
let normalized = normalize(title)
if uiPhraseBlacklist.contains(where: {
normalized.contains(normalize($0)) && normalized.count <= normalize($0).count + 4
}) { return nil}
if metadataKeywords.contains(where: { title.contains($0)}) { return nil}

return title
}

/// 归一化：全半角/大小写折叠后只留字母数字（含汉字），
/// 用于去重、已在书架比对、搜索命中比对。
nonisolated static func normalize(_ text: String) -> String {
let folded = text.folding(
options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
locale: nil
)
return String(folded.unicodeScalars.filter {
CharacterSet.alphanumerics.contains($0)
})
}

// MARK: - 逐本验证

@MainActor
private func startVerification(ids: [UUID]) {
guard !ids.isEmpty,!isVerifying else { return}
verifyTask?.cancel()
verifyGeneration += 1
let generation = verifyGeneration
verifyTask = Task { await verifyCandidates(ids: ids, generation: generation)}
}

@MainActor
private func verifyCandidates(ids: [UUID], generation: Int) async {
isVerifying = true
verifyTotal = ids.count
verifyDone = 0
defer {
if generation == verifyGeneration { isVerifying = false}
}
let sources = BookSourceStore.shared.enabledSources

for id in ids {
guard generation == verifyGeneration,!Task.isCancelled else { return}
guard let index = candidates.firstIndex(where: { $0.id == id}) else { continue}
let title = candidates[index].title
.trimmingCharacters(in:.whitespacesAndNewlines)

// 已在书架（归一化书名相同）：直接标已存在，不搜、不勾。
let shelfTitles = Set(store.books.map { Self.normalize($0.title)})
if title.isEmpty || shelfTitles.contains(Self.normalize(title)) {
candidates[index].status = title.isEmpty ? .failed(localized("书名为空")) : .exists
candidates[index].selected = false
verifyDone += 1
continue
}

candidates[index].status = .verifying
candidates[index].selected = false
let outcome = await Self.verifyOne(title: title, sources: sources)

guard generation == verifyGeneration,!Task.isCancelled else { return}
guard let current = candidates.firstIndex(where: { $0.id == id}) else { continue}
// 验证期间用户改了书名：结果作废，回到待验证等重试。
guard candidates[current].title
.trimmingCharacters(in:.whitespacesAndNewlines) == title else {
candidates[current].status = .pending
candidates[current].selected = false
verifyDone += 1
continue
}

switch outcome {
case .verified(let book, let chapters):
// 命中书的书名已在书架（包含命中时书名可能与识别行不同）同样算已存在。
let currentShelfTitles = Set(store.books.map { Self.normalize($0.title)})
if currentShelfTitles.contains(Self.normalize(book.name)) {
candidates[current].status = .exists
candidates[current].selected = false
} else {
candidates[current].status = .verified(
sourceName: book.sourceName,
author: book.author,
chapterCount: chapters.count
)
candidates[current].verifiedBook = book
candidates[current].verifiedChapters = chapters
candidates[current].verifiedQuery = title
candidates[current].selected = true
}
case .failed(let reason):
candidates[current].status = .failed(reason)
candidates[current].selected = false
candidates[current].verifiedBook = nil
candidates[current].verifiedChapters = []
candidates[current].verifiedQuery = nil
}
verifyDone += 1
}
}

/// 单本验证：并发搜前 12 个源，只留书名精确/包含命中，精确优先、
/// 长度最接近次之，逐个 fetchTOC 验目录，首个目录可读的源胜出。
nonisolated private static func verifyOne(
title: String,
sources: [BookSource]
) async -> ScreenshotVerifyOutcome {
guard !sources.isEmpty else {
return .failed("没有可用书源")
}
let query = normalize(title)
guard !query.isEmpty else { return .failed("书名为空")}

// 并发搜索前 12 源，带上源序作排序的最后依据。
let hits: [(order: Int, book: OnlineBook)] = await withTaskGroup(
of: [(order: Int, book: OnlineBook)].self
) { group in
for (order, source) in sources.prefix(12).enumerated() {
group.addTask {
let books = (try? await BookSourceFetcher.shared.search(
query: title, in: source
)) ?? []
return books.compactMap { book in
let name = normalize(book.name)
guard name == query
|| name.contains(query)
|| (name.count >= 2 && query.contains(name)) else { return nil}
return (order: order, book: book)
}
}
}
var collected: [(order: Int, book: OnlineBook)] = []
for await batch in group { collected.append(contentsOf: batch)}
return collected
}
guard !hits.isEmpty else { return .failed("未找到")}

// 同源同书去重后排序：精确命中优先，其次书名长度最接近，最后源序。
var seenKeys: Set<String> = []
let ranked = hits
.filter { hit in
let key = hit.book.sourceId.uuidString + "|"
+ (hit.book.bookUrl.isEmpty
? normalize(hit.book.name) + "|" + normalize(hit.book.author) : hit.book.bookUrl)
return seenKeys.insert(key).inserted
}
.sorted { a, b in
let nameA = normalize(a.book.name)
let nameB = normalize(b.book.name)
let exactA = nameA == query
let exactB = nameB == query
if exactA != exactB { return exactA}
let diffA = abs(nameA.count - query.count)
let diffB = abs(nameB.count - query.count)
if diffA != diffB { return diffA < diffB}
return a.order < b.order
}

// 逐个验目录：能取到非空章节才算可读，失败就换下一个命中。
for hit in ranked {
if Task.isCancelled { return .failed("已取消")}
guard let source = sources.first(where: { $0.id == hit.book.sourceId})
else { continue}
let tocUrl = hit.book.tocUrl.isEmpty ? hit.book.bookUrl: hit.book.tocUrl
guard !tocUrl.isEmpty else { continue}
if let chapters = try? await BookSourceFetcher.shared.fetchTOC(
tocUrl: tocUrl,
source: source,
runtimeVariables: hit.book.runtimeVariables
),!chapters.isEmpty {
return.verified(hit.book, chapters)
}
}
return .failed("目录不可读")
}

// MARK: - 批量加书架

/// 只加 verified 且勾选的；加入前按归一化书名+作者再去重
/// （含与书架现有书、以及本批内重复），成功逐行标已加。
@MainActor
private func addSelectedToShelf() {
guard !isVerifying else { return}
for index in candidates.indices {
guard candidates[index].selected,
candidates[index].isSelectable,
let book = candidates[index].verifiedBook,
!candidates[index].verifiedChapters.isEmpty else { continue}
let key = Self.normalize(book.name) + "|" + Self.normalize(book.author)
let shelfKeys = Set(store.books.map {
Self.normalize($0.title) + "|" + Self.normalize($0.author)
})
if shelfKeys.contains(key) {
candidates[index].status = .exists
candidates[index].selected = false
continue
}
store.addOnlineBook(
name: book.name,
author: book.author,
sourceId: book.sourceId,
bookInfoURL: book.bookUrl,
tocURL: book.tocUrl.isEmpty ? book.bookUrl: book.tocUrl,
coverUrl: book.coverUrl,
runtimeVariables: book.runtimeVariables,
chapters: candidates[index].verifiedChapters
)
candidates[index].status = .added(
sourceName: book.sourceName,
author: book.author,
chapterCount: candidates[index].verifiedChapters.count
)
candidates[index].selected = false
}
}
}

/// CGImage 跨 Task.detached 传递的盒子（CGImage 不可变、线程安全，
/// 只是 SDK 未标注 Sendable）。
private struct ScreenshotCGImageBox: @unchecked Sendable {
let image: CGImage
}

/// OCR 一行：文本 + 归一化 boundingBox（原点左下）+ 置信度。
private struct ScreenshotOCRFragment: Sendable {
var text: String
var box: CGRect
var confidence: Float
}

private enum ScreenshotVerifyOutcome {
case verified(OnlineBook, [OnlineChapterRef])
case failed(String)
}
