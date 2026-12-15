import PhotosUI
import SwiftUI
import UIKit
import Vision

// 懒人功能（2026-12-15 用户要求）：截图扫描导入——一张截图多本书，
// Vision OCR 识别书名，勾选后批量全源搜索、取目录、加书架。
// 识别不准的行可取消勾选；搜不到/失败逐行标注，不静默丢弃。

struct ScreenshotImportView: View {
@EnvironmentObject private var store: BookStore
@Environment(\.dismiss) private var dismiss
@State private var pickerItem: PhotosPickerItem?
@State private var image: UIImage?
@State private var candidates: [Candidate] = []
@State private var isRecognizing = false
@State private var isImporting = false

struct Candidate: Identifiable {
let id = UUID()
var title: String
var selected = true
var status: Status = .pending
enum Status: Equatable {
case pending, searching, added(String), failed(String)
}
}

var body: some View {
NavigationStack {
List {
Section {
PhotosPicker(selection: $pickerItem, matching: .images) {
Label(image == nil  ? localized("选择截图") : localized("换一张截图"),
systemImage: "photo.on.rectangle")
}
if let image {
Image(uiImage: image)
.resizable()
.scaledToFit()
.frame(maxHeight: 220)
.clipShape(RoundedRectangle(cornerRadius: 12, style:.continuous))
}
if isRecognizing {
HStack { ProgressView(); Text(localized("识别中…"))}
}
}
if !candidates.isEmpty {
Section(header: Text(String(format: localized("识别到 %d 本"), candidates.count))) {
ForEach($candidates) { $candidate in
HStack(spacing: 12) {
Button {
candidate.selected.toggle()
} label: {
Image(systemName: candidate.selected ? "checkmark.circle.fill" : "circle")
.foregroundStyle(candidate.selected ? DSColor.accent : DSColor.textSecondary)
}
.buttonStyle(.plain)
VStack(alignment:.leading, spacing: 2) {
TextField(localized("书名"), text: $candidate.title)
.lineLimit(1)
statusText(candidate.status)
}
}
}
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
Button(isImporting ? localized("导入中…") : localized("批量加书架")) {
Task { await importSelected()}
}
.disabled(isImporting || !candidates.contains { $0.selected})
}
}
.onChange(of: pickerItem) { _, item in
Task { await loadAndRecognize(item)}
}
}
}

@ViewBuilder
private func statusText(_ status: Candidate.Status) -> some View {
switch status {
case.pending: EmptyView()
case.searching:
Text(localized("搜索中…")).font(DSFont.caption).foregroundStyle(DSColor.textSecondary)
case.added(let author):
Text(localized("已加书架") + (author.isEmpty ? "" : " · \(author)"))
.font(DSFont.caption).foregroundStyle(.green)
case.failed(let reason):
Text(reason).font(DSFont.caption).foregroundStyle(.orange)
}
}

private func loadAndRecognize(_ item: PhotosPickerItem?) async {
guard let item,
let data = try? await item.loadTransferable(type: Data.self),
let uiImage = UIImage(data: data) else { return}
image = uiImage
isRecognizing = true
defer { isRecognizing = false}
let titles = await Self.recognizeTitles(in: uiImage)
candidates = titles.map { Candidate(title: $0)}
}

/// OCR 后清洗：去书名号/序号/标点，过滤过短过长与界面词，去重保序。
static func recognizeTitles(in image: UIImage) async -> [String] {
guard let cgImage = image.cgImage else { return []}
let lines: [String] = await Task.detached(priority:.userInitiated) {
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
request.usesLanguageCorrection = true
let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
try? handler.perform([request])
return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string}
}.value
let stopWords: Set<String> = ["书架", "发现", "搜索", "设置", "继续阅读", "最近阅读",
"排行榜", "热门", "推荐", "全部", "分类", "完结", "连载"]
var seen: Set<String> = []
return lines.compactMap { raw in
var title = raw.trimmingCharacters(in:.whitespacesAndNewlines)
if let match = title.range(of: "《([^》]{2,30})》", options:.regularExpression) {
title = String(title[match]).trimmingCharacters(in: CharacterSet(charactersIn: "《》"))
}
title = title.replacingOccurrences(
of: "^[0-9]+[.、:：)）\\s]*", with: "", options:.regularExpression)
title = title.trimmingCharacters(in: CharacterSet(charactersIn: "《》[]()（）·-—:：,，.。!！?？\"'“”"))
guard title.count >= 2, title.count <= 30,
!stopWords.contains(title),
title.contains(where: { $0.isLetter}),
seen.insert(title).inserted else { return nil}
return title
}
}

/// 批量：每本全源搜索（并发限流），书名精确匹配优先，取目录后加书架。
private func importSelected() async {
isImporting = true
defer { isImporting = false}
let sources = BookSourceStore.shared.enabledSources
for index in candidates.indices where candidates[index].selected {
let title = candidates[index].title.trimmingCharacters(in:.whitespaces)
guard !title.isEmpty else { continue}
candidates[index].status = .searching
candidates[index].status = await importOne(title: title, sources: sources)
}
}

private func importOne(title: String, sources: [BookSource]) async -> Candidate.Status {
guard !sources.isEmpty else { return .failed(localized("没有可用书源"))}
// 并发搜前 12 个源，精确书名命中即用；否则取第一个结果。
let found: OnlineBook? = await withTaskGroup(of: OnlineBook?.self) { group in
for source in sources.prefix(12) {
group.addTask {
let books = (try? await BookSourceFetcher.shared.search(query: title, in: source)) ?? []
return books.first { $0.name == title} ?? books.first
}
}
var fallback: OnlineBook?
for await book in group {
guard let book else { continue}
if book.name == title { group.cancelAll(); return book}
if fallback == nil { fallback = book}
}
return fallback
}
guard let book = found,
let source = sources.first(where: { $0.id == book.sourceId}) else {
return .failed(localized("没搜到"))
}
do {
let chapters = try await BookSourceFetcher.shared.fetchTOC(
tocUrl: book.tocUrl.isEmpty ? book.bookUrl : book.tocUrl,
source: source, runtimeVariables: book.runtimeVariables)
guard !chapters.isEmpty else { return .failed(localized("目录为空"))}
store.addOnlineBook(
name: book.name, author: book.author, sourceId: book.sourceId,
bookInfoURL: book.bookUrl, tocURL: book.tocUrl, coverUrl: book.coverUrl,
runtimeVariables: book.runtimeVariables, chapters: chapters)
return .added(book.author)
} catch {
return .failed(localized("取目录失败"))
}
}
}
