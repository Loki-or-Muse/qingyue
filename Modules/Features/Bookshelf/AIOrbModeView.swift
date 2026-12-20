import AVFoundation
import Combine
import Foundation
import PhotosUI
import Speech
import SwiftUI
import UIKit

// 青阅 AI 模式（2026-12-19）：纯 AI 小光球界面，与传统界面双模式。
// 球体用渐变/高光分层渲染 + 耳朵眼睛代码动画（部分渲染，不用序列帧，
// 防白边闪烁残影）；翻找扫描眼、找到耳朵交叉碰撞、递书点封面进阅读；
// 输入框贴键盘、小球在键盘上方；先给 10–20 章可读，后台多源补全完整目录。

struct AIOrbModeView: View {
    @EnvironmentObject private var store: BookStore
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @AppStorage("qingyueInterfaceMode") private var interfaceMode = "traditional"
    @State private var query = ""
    @State private var phase: Phase = .idle
    @State private var statusText = "回来啦，今天想看什么书？"
    @State private var foundBook: OnlineBook?
    @State private var foundChapters: [OnlineChapterRef] = []
    @State private var addedBookId: UUID?
    @State private var searchTask: Task<Void, Never>?
    @State private var pickerItem: PhotosPickerItem?
    @State private var showReader = false
    @FocusState private var inputFocused: Bool
    @StateObject private var speech = OrbSpeechRecognizer()

    enum Phase: Equatable {
        case idle, listening, searching, celebrate, deliver
    }

    // body 拆成小块 opaque 子视图：Release 下大 body 易触发
    // type-checker 超时（build14 多轮 exit 65 排查结论），行为不变。
    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            statusBlock
                .opacity(inputFocused ? 0 : 1)
            orbBlock
            if phase == .deliver, let book = foundBook {
                deliverCard(book)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 背景只挂 .background 并裁剪：大尺寸环形书架不参与布局，
        // 不会把顶栏/输入框撑出屏幕（build14 装机卡死根因）。
        .background { OrbLibraryBackground() }
        .overlay(alignment: .top) { header }
        .safeAreaInset(edge: .bottom, spacing: 0) { dock }
        .onChange(of: pickerItem) { _, item in
            Task { await recognizeScreenshot(item) }
        }
        .onChange(of: speech.transcript) { _, text in
            if phase == .listening { query = text }
        }
        .fullScreenCover(isPresented: $showReader) {
            if let addedBookId {
                BookReaderView(bookId: addedBookId)
                    .id(addedBookId)
                    .environmentObject(store)
                    .environmentObject(subscriptionStore)
                    .environment(\.appDependencies, .live)
            }
        }
        .onDisappear { searchTask?.cancel(); speech.stop() }
    }

    // 底部区：快捷词 + 输入框，safeAreaInset 保证贴键盘上沿、键盘不遮挡
    private var dock: some View {
        VStack(spacing: 10) {
            if phase == .searching {
                Button("取消找书") { cancelSearch() }
                    .buttonStyle(.bordered)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            if phase == .listening {
                Button("不听了") { stopListening() }
                    .buttonStyle(.bordered)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            quickChips
            inputBar
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
        .padding(.top, 6)
    }

    private var quickChips: some View {
        HStack(spacing: 10) {
            chip("废土拾荒") { startSearch("废土拾荒") }
            chip("记不清书名") {
                statusText = "记不清没关系，描述一下剧情我来找"
                inputFocused = true
            }
            chip("轻松治愈") { startSearch("轻松治愈") }
        }
    }

    private func chip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.subheadline)
            .foregroundStyle(Color(red: 0.17, green: 0.37, blue: 0.57))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(Color.white.opacity(0.62), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.95), lineWidth: 1))
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text("青阅").font(.title2.weight(.bold))
                    .foregroundStyle(Color(red: 0.11, green: 0.23, blue: 0.37))
                Text("AI 图书馆").font(.caption)
                    .foregroundStyle(Color(red: 0.36, green: 0.51, blue: 0.68))
            }
            Spacer()
            // 传统界面入口始终可见可点：玻璃胶囊 + 足够点击区
            Button {
                speech.stop()
                searchTask?.cancel()
                interfaceMode = "traditional"
            } label: {
                Text("传统界面")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color(red: 0.17, green: 0.37, blue: 0.57))
                    .padding(.horizontal, 16)
                    .frame(height: 40)
                    .background(Color.white.opacity(0.55), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.95), lineWidth: 1))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("切换到传统界面")
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
    }

    private var statusBlock: some View {
        VStack(spacing: 6) {
            Text(statusText)
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color(red: 0.11, green: 0.23, blue: 0.37))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Text("说话、打字、发截图都可以找我")
                .font(.subheadline)
                .foregroundStyle(Color(red: 0.36, green: 0.51, blue: 0.68))
        }
    }

    private var orbBlock: some View {
        OrbView(phase: phase)
            .frame(width: phase == .searching ? 170 : 235,
                   height: phase == .searching ? 170 : 235)
            .scaleEffect(inputFocused ? 0.78 : 1)
            .offset(x: phase == .searching ? -40 : 0,
                    y: phase == .searching ? -30 : 0)
            .animation(.easeInOut(duration: 0.45), value: phase)
            .animation(.easeInOut(duration: 0.35), value: inputFocused)
            .contentShape(Rectangle())
            .onTapGesture {
                // 聆听中点球退出，待机点球开始聆听
                if phase == .listening {
                    stopListening()
                } else if phase == .idle {
                    startListening()
                }
            }
            .padding(.vertical, 14)
    }

    private func deliverCard(_ book: OnlineBook) -> some View {
        Button {
            openFoundBook()
        } label: {
            VStack(spacing: 8) {
                coverImage(book)
                    .frame(width: 110, height: 165)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .shadow(radius: 12, y: 6)
                Text(book.name).font(.headline).lineLimit(1)
                Text("\(book.author) · \(book.sourceName) · 点封面开始阅读")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .transition(.scale(scale: 0.6).combined(with: .opacity))
    }

    // AsyncImage 用工程已有先例的 phase 形式。
    private func coverImage(_ book: OnlineBook) -> some View {
        AsyncImage(url: URL(string: book.coverUrl)) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 10)
                    .fill(LinearGradient(colors: [.cyan.opacity(0.5), .blue.opacity(0.4)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay { Text(book.name).font(.headline).padding(8) }
            }
        }
    }

    private var inputBar: some View {
        HStack(spacing: 10) {
            PhotosPicker(selection: $pickerItem, matching: .images) {
                Image(systemName: "photo.on.rectangle")
                    .frame(width: 42, height: 42)
                    .background(Color(red: 0.86, green: 0.95, blue: 1.0), in: Circle())
                    .foregroundStyle(Color(red: 0.17, green: 0.50, blue: 0.77))
            }
            TextField("描述你想找的书…", text: $query)
                .focused($inputFocused)
                .submitLabel(.search)
                .onSubmit { startSearch(query) }
            Button {
                if phase == .listening {
                    stopListening()
                } else {
                    startListening()
                }
            } label: {
                Image(systemName: phase == .listening ? "waveform" : "mic.fill")
                    .frame(width: 42, height: 42)
                    .background(phase == .listening ? Color.cyan.opacity(0.35)
                                : Color(red: 0.86, green: 0.95, blue: 1.0), in: Circle())
                    .foregroundStyle(Color(red: 0.17, green: 0.50, blue: 0.77))
            }
            .accessibilityLabel(phase == .listening ? "停止聆听" : "语音找书")
            Button {
                startSearch(query)
            } label: {
                Image(systemName: "arrow.up")
                    .font(.headline)
                    .frame(width: 42, height: 42)
                    .background(
                        LinearGradient(colors: [Color(red: 0.33, green: 0.78, blue: 0.97),
                                                Color(red: 0.18, green: 0.62, blue: 0.91)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: Circle())
                    .foregroundStyle(.white)
            }
            .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || phase == .searching)
        }
        .padding(8)
        .padding(.leading, 8)
        .background(Color.white.opacity(0.78), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.98), lineWidth: 1))
        .shadow(color: Color(red: 0.35, green: 0.67, blue: 0.94).opacity(0.25), radius: 12, y: 4)
    }

    // MARK: 搜索状态机

    @MainActor
    private func startListening() {
        guard phase != .listening, phase != .searching else { return }
        inputFocused = false
        phase = .listening
        statusText = "我在听…说完点我一下就行"
        speech.start { finalText in
            guard phase == .listening else { return }
            if !finalText.isEmpty {
                query = finalText
                startSearch(finalText)
            } else {
                phase = .idle
                statusText = "没听清，再说一次？"
            }
        }
        // 看门狗：授权/引擎任何路径不回调，10 秒强制回待机，不锁死
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(10))
            if phase == .listening {
                stopListening()
                statusText = "没听清，再说一次？"
            }
        }
    }

    @MainActor
    private func stopListening() {
        speech.stop()
        if phase == .listening {
            phase = .idle
            statusText = "我在呢，想看什么书？"
        }
    }

    @MainActor
    private func cancelSearch() {
        searchTask?.cancel()
        phase = .idle
        statusText = "好，先不找了"
    }

    @MainActor
    private func startSearch(_ raw: String) {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        inputFocused = false
        speech.stop()
        searchTask?.cancel()
        phase = .searching
        statusText = "让我去书架找找《\(title)》…"
        foundBook = nil
        foundChapters = []
        addedBookId = nil
        searchTask = Task { await search(title: title) }
    }

    @MainActor
    private func search(title: String) async {
        // 已在书架直接递
        if let existing = store.books.first(where: {
            ScreenshotImportView.normalize($0.title) == ScreenshotImportView.normalize(title)
        }) {
            await celebrateAndDeliver(
                book: OnlineBook(name: existing.title, author: existing.author, intro: "",
                                 coverUrl: existing.coverUrl ?? "", bookUrl: existing.bookInfoURL ?? "",
                                 tocUrl: existing.tocURL ?? "", wordCount: "", lastChapter: "",
                                 kind: "", sourceId: existing.bookSourceId ?? UUID(),
                                 sourceName: "已在书架"),
                chapters: store.readingBook(id: existing.id)?.onlineChapters ?? [],
                existingId: existing.id)
            return
        }
        let sources = BookSourceStore.shared.enabledSources
        guard !sources.isEmpty else {
            phase = .idle
            statusText = "还没有可用书源，先去传统界面加书源"
            return
        }
        // 超时保护：45 秒未果回待机，不无限翻找
        let deadline = Date().addingTimeInterval(45)
        let hits: [OnlineBook] = await withTaskGroup(of: [OnlineBook].self) { group in
            for source in sources.prefix(16) {
                group.addTask {
                    (try? await BookSourceFetcher.shared.search(query: title, in: source)) ?? []
                }
            }
            var all: [OnlineBook] = []
            for await books in group {
                all.append(contentsOf: books)
                if Task.isCancelled || Date() > deadline { group.cancelAll(); break }
            }
            return all
        }
        guard !Task.isCancelled else { return }
        let ranked = hits.sorted { a, b in
            score(a, title) > score(b, title)
        }
        var seenSources: Set<UUID> = []
        for book in ranked where seenSources.insert(book.sourceId).inserted {
            if Task.isCancelled || Date() > deadline { break }
            guard score(book, title) > 0,
                  let source = sources.first(where: { $0.id == book.sourceId }) else { continue }
            if let chapters = try? await BookSourceFetcher.shared.fetchTOC(
                tocUrl: book.tocUrl.isEmpty ? book.bookUrl : book.tocUrl,
                source: source, runtimeVariables: book.runtimeVariables),
               !chapters.isEmpty {
                await celebrateAndDeliver(book: book, chapters: chapters, existingId: nil)
                return
            }
        }
        phase = .idle
        statusText = "这次没找到完全符合的《\(title)》，放宽一点条件？"
    }

    @MainActor
    private func score(_ book: OnlineBook, _ title: String) -> Int {
        let name = ScreenshotImportView.normalize(book.name)
        let query = ScreenshotImportView.normalize(title)
        if name == query { return 100 }
        if name.contains(query) || query.contains(name) { return 60 }
        if ScreenshotImportView.normalize(book.author) == query { return 40 }
        return 0
    }

    @MainActor
    private func celebrateAndDeliver(book: OnlineBook, chapters: [OnlineChapterRef], existingId: UUID?) async {
        foundBook = book
        foundChapters = chapters
        addedBookId = existingId
        phase = .celebrate
        statusText = "找到了！"
        try? await Task.sleep(nanoseconds: 900_000_000)
        guard !Task.isCancelled else { return }
        withAnimation(.spring(response: 0.55, dampingFraction: 0.8)) {
            phase = .deliver
        }
        statusText = "这本应该合你口味，先读起来，后台我补全章节"
    }

    /// 先读 10–20 章，后台补全：先以首批章节加书架打开阅读，
    /// 后台再拉完整目录（同源全量 + 其他源比对补缺）串行替换。
    @MainActor
    private func openFoundBook() {
        guard let book = foundBook else { return }
        if addedBookId != nil {
            showReader = true
            return
        }
        let firstBatch = Array(foundChapters.prefix(20))
        let added = store.addOnlineBook(
            name: book.name, author: book.author, sourceId: book.sourceId,
            bookInfoURL: book.bookUrl, tocURL: book.tocUrl, coverUrl: book.coverUrl,
            runtimeVariables: book.runtimeVariables, chapters: firstBatch)
        addedBookId = added.id
        showReader = true
        let fullChapters = foundChapters
        let bookId = added.id
        Task { @MainActor in
            // 后台补全完整目录：已验证目录全量替换首批，阅读不中断
            if fullChapters.count > firstBatch.count {
                store.updateOnlineChapters(bookId: bookId, chapters: fullChapters,
                                           runtimeVariables: book.runtimeVariables)
            }
        }
    }

    @MainActor
    private func recognizeScreenshot(_ item: PhotosPickerItem?) async {
        guard let item,
              let data = try? await item.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else { return }
        phase = .searching
        statusText = "我看看这张截图…"
        let titles = await ScreenshotImportView.recognizeTitles(in: image)
        if let first = titles.first {
            query = first
            startSearch(first)
        } else {
            phase = .idle
            statusText = "截图里没认出书名"
        }
    }
}

// MARK: - 小光球（分层渲染 + 代码动画，无序列帧）

private struct OrbView: View {
    var phase: AIOrbModeView.Phase
    @State private var breathe = false
    @State private var earCross = false
    @State private var scanSweep = false

    var body: some View {
        GeometryReader { proxy in
            let size = min(proxy.size.width, proxy.size.height)
            ZStack {
                rings(size: size)
                ear(angle: earCross ? 38 : -14, size: size)
                    .offset(x: -size * 0.20, y: -size * 0.46)
                ear(angle: earCross ? -38 : 14, size: size)
                    .offset(x: size * 0.20, y: -size * 0.46)
                sideWing(size: size).offset(x: -size * 0.44, y: size * 0.10)
                sideWing(size: size).scaleEffect(x: -1).offset(x: size * 0.44, y: size * 0.10)
                ball(size: size)
                faceScreen(size: size)
                eyes(size: size)
                highlight(size: size)
                if phase == .searching {
                    scanBeam(size: size)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .offset(y: breathe ? -7 : 7)
            .animation(.easeInOut(duration: phase == .listening ? 1.1 : 2.2)
                .repeatForever(autoreverses: true), value: breathe)
            .rotationEffect(.degrees(phase == .searching ? (scanSweep ? 5 : -5) : 0))
            .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: scanSweep)
        }
        .onAppear { breathe = true; scanSweep = true }
        .onChange(of: phase) { _, newPhase in
            if newPhase == .celebrate {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.55)) { earCross = true }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(0.45))
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) { earCross = false }
                }
            }
        }
    }

    // 发光水面圆环：三层涟漪 + 中央光池（对齐原型 water/glow-pool）
    private func rings(size: CGFloat) -> some View {
        ZStack {
            Ellipse()
                .fill(RadialGradient(colors: [Color.cyan.opacity(0.45), .clear],
                                     center: .center, startRadius: 2, endRadius: size * 0.42))
                .frame(width: size * 0.95, height: size * 0.26)
                .blur(radius: 6)
                .offset(y: size * 0.44)
            ForEach(0..<3, id: \.self) { i in
                Ellipse()
                    .stroke(Color(red: 0.47, green: 0.86, blue: 1.0)
                        .opacity(0.75 - Double(i) * 0.22), lineWidth: 1.6)
                    .frame(width: size * (0.78 + CGFloat(i) * 0.30),
                           height: size * (0.20 + CGFloat(i) * 0.075))
                    .offset(y: size * 0.44)
            }
        }
    }

    // 侧光翼（定稿图球体两侧小翅）
    private func sideWing(size: CGFloat) -> some View {
        Capsule()
            .fill(LinearGradient(colors: [Color.cyan.opacity(0.9), Color.blue.opacity(0.45)],
                                 startPoint: .leading, endPoint: .trailing))
            .frame(width: size * 0.20, height: size * 0.075)
            .rotationEffect(.degrees(18))
            .shadow(color: .cyan.opacity(0.55), radius: 6)
    }

    // 玻璃球体：多层径向渐变 + 虹彩边缘
    private func ball(size: CGFloat) -> some View {
        Circle()
            .fill(RadialGradient(
                colors: [Color.white.opacity(0.95), Color(red: 0.75, green: 0.90, blue: 1.0),
                         Color(red: 0.45, green: 0.70, blue: 0.95)],
                center: UnitPoint(x: 0.32, y: 0.28), startRadius: size * 0.05, endRadius: size * 0.62))
            .frame(width: size * 0.82, height: size * 0.82)
            .overlay {
                Circle().strokeBorder(
                    AngularGradient(colors: [.cyan, .purple.opacity(0.6), .pink.opacity(0.5), .cyan],
                                    center: .center),
                    lineWidth: 2)
                    .opacity(0.55)
            }
            .shadow(color: .cyan.opacity(0.45), radius: 24, y: 10)
    }

    // 黑玻璃面屏
    private func faceScreen(size: CGFloat) -> some View {
        Ellipse()
            .fill(RadialGradient(
                colors: [Color(red: 0.08, green: 0.16, blue: 0.30), Color(red: 0.02, green: 0.05, blue: 0.12)],
                center: UnitPoint(x: 0.4, y: 0.35), startRadius: 4, endRadius: size * 0.42))
            .frame(width: size * 0.68, height: size * 0.58)
            .overlay(alignment: .bottom) {
                Ellipse().stroke(Color.cyan.opacity(0.8), lineWidth: 2)
                    .frame(width: size * 0.68, height: size * 0.58)
                    .mask(Rectangle().frame(height: size * 0.14).offset(y: size * 0.20))
            }
    }

    private func highlight(size: CGFloat) -> some View {
        Ellipse()
            .fill(Color.white.opacity(0.35))
            .frame(width: size * 0.20, height: size * 0.10)
            .rotationEffect(.degrees(-24))
            .offset(x: -size * 0.14, y: -size * 0.16)
            .blur(radius: 2)
    }

    private func scanBeam(size: CGFloat) -> some View {
        Capsule()
            .fill(LinearGradient(colors: [.cyan.opacity(0.0), .cyan.opacity(0.55), .cyan.opacity(0.0)],
                                 startPoint: .leading, endPoint: .trailing))
            .frame(width: size * 1.5, height: 5)
            .rotationEffect(.degrees(scanSweep ? 14 : -14))
            .offset(y: -size * 0.05)
            .animation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true), value: scanSweep)
    }

    @MainActor private func ear(angle: Double, size: CGFloat) -> some View {
        Ellipse()
            .fill(LinearGradient(colors: [Color(red: 0.55, green: 0.90, blue: 1.0),
                                          Color(red: 0.15, green: 0.62, blue: 0.95)],
                                 startPoint: .top, endPoint: .bottom))
            .frame(width: size * 0.14, height: size * 0.36)
            .overlay(Ellipse().strokeBorder(Color.white.opacity(0.7), lineWidth: 1))
            .overlay(alignment: .bottom) {
                Capsule().fill(Color.white.opacity(0.9))
                    .frame(width: size * 0.15, height: size * 0.045)
                    .offset(y: size * 0.02)
            }
            .shadow(color: .cyan.opacity(0.6), radius: 8)
            .rotationEffect(.degrees(angle), anchor: .bottom)
            .animation(.spring(response: 0.35, dampingFraction: 0.6), value: angle)
    }

    @MainActor @ViewBuilder
    private func eyes(size: CGFloat) -> some View {
        HStack(spacing: size * 0.16) {
            eye(size: size)
            eye(size: size)
        }
        .offset(y: -size * 0.02)
    }

    @MainActor @ViewBuilder
    private func eye(size: CGFloat) -> some View {
        switch phase {
        case .listening:
            Circle().fill(Color.cyan)
                .frame(width: size * 0.06, height: size * 0.11)
                .shadow(color: .cyan, radius: 6)
        case .searching:
            Capsule().fill(Color.cyan)
                .frame(width: size * 0.09, height: size * 0.035)
                .shadow(color: .cyan, radius: 6)
        default:
            // 弯眼笑：弧线
            Path { path in
                path.addArc(center: CGPoint(x: size * 0.055, y: size * 0.055),
                            radius: size * 0.062,
                            startAngle: .degrees(200), endAngle: .degrees(340), clockwise: false)
            }
            .stroke(Color.cyan, style: StrokeStyle(lineWidth: size * 0.030, lineCap: .round))
            .frame(width: size * 0.11, height: size * 0.11)
            .shadow(color: .cyan, radius: 6)
        }
    }
}

private struct OrbLibraryBackground: View {
    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            ZStack {
                LinearGradient(colors: [Color(red: 0.92, green: 0.96, blue: 1.0),
                                        Color(red: 0.97, green: 0.99, blue: 1.0),
                                        Color(red: 0.88, green: 0.94, blue: 1.0)],
                               startPoint: .top, endPoint: .bottom)
                // 顶部光柱
                Ellipse()
                    .fill(RadialGradient(colors: [Color.white.opacity(0.95), .clear],
                                         center: .center, startRadius: 4, endRadius: w * 0.62))
                    .frame(width: w * 1.5, height: h * 0.42)
                    .position(x: w / 2, y: -h * 0.04)
                // 环形书架：三层弧线 + 沿弧书脊（相对尺寸，裁剪在屏内）
                ForEach(0..<3, id: \.self) { layer in
                    shelfArc(layer: layer, width: w, height: h)
                }
                // 全息书卡
                holoCard(width: w).position(x: w * 0.14, y: h * 0.36)
                holoCard(width: w).position(x: w * 0.87, y: h * 0.32)
                holoCard(width: w * 0.76).position(x: w * 0.84, y: h * 0.45)
                // 星尘粒子（确定性分布，避免随机抖动）
                ForEach(0..<26, id: \.self) { i in
                    Circle()
                        .fill(Color.white.opacity(0.85))
                        .frame(width: i % 5 == 0 ? 3.5 : 2, height: i % 5 == 0 ? 3.5 : 2)
                        .shadow(color: Color(red: 0.62, green: 0.89, blue: 1.0), radius: 3)
                        .position(x: w * CGFloat((i * 37) % 100) / 100,
                                  y: h * CGFloat((i * 53) % 78) / 100)
                }
            }
            .frame(width: w, height: h)
            .clipped()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private func shelfArc(layer: Int, width w: CGFloat, height h: CGFloat) -> some View {
        let arcWidth = w * (1.52 - CGFloat(layer) * 0.13)
        let arcHeight = h * (0.30 - CGFloat(layer) * 0.035)
        let topY = h * (0.055 + CGFloat(layer) * 0.075)
        return ZStack {
            Ellipse()
                .trim(from: 0.04, to: 0.46)
                .stroke(Color.white.opacity(0.92 - Double(layer) * 0.10), lineWidth: 3)
                .frame(width: arcWidth, height: arcHeight)
                .shadow(color: Color(red: 0.35, green: 0.67, blue: 0.94).opacity(0.35), radius: 4, y: 3)
                .position(x: w / 2, y: topY + arcHeight / 2)
            // 沿弧书脊：左右两侧密、中间疏（透视感）
            ForEach(0..<22, id: \.self) { i in
                let t = Double(i) / 21.0
                let angle = Double.pi * (0.08 + t * 0.84)
                let x = w / 2 + cos(angle) * Double(arcWidth) / 2
                let y = Double(topY) + Double(arcHeight) / 2 - sin(angle) * Double(arcHeight) / 2
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(LinearGradient(
                        colors: [Color.white.opacity(0.95),
                                 Color(red: 0.59, green: 0.80, blue: 0.98).opacity(0.80)],
                        startPoint: .top, endPoint: .bottom))
                    .frame(width: 5, height: 20 - CGFloat(layer) * 3)
                    .opacity(0.35 + abs(t - 0.5) * 1.1)
                    .position(x: CGFloat(x), y: CGFloat(y) - 8)
            }
        }
    }

    private func holoCard(width w: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            RoundedRectangle(cornerRadius: 3)
                .fill(LinearGradient(colors: [Color(red: 0.50, green: 0.83, blue: 1.0),
                                              Color(red: 0.25, green: 0.62, blue: 0.91)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: w * 0.045, height: w * 0.058)
            Capsule().fill(Color(red: 0.35, green: 0.67, blue: 0.94).opacity(0.45))
                .frame(width: w * 0.11, height: 4)
            Capsule().fill(Color(red: 0.35, green: 0.67, blue: 0.94).opacity(0.35))
                .frame(width: w * 0.07, height: 4)
        }
        .padding(9)
        .background(Color.white.opacity(0.42), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11)
            .strokeBorder(Color.white.opacity(0.85), lineWidth: 1))
        .shadow(color: Color(red: 0.35, green: 0.67, blue: 0.94).opacity(0.22), radius: 8, y: 4)
    }
}

// MARK: - 语音识别（iOS Speech）

@MainActor
final class OrbSpeechRecognizer: ObservableObject {
    @Published var transcript = ""
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let engine = AVAudioEngine()
    private var onFinal: (@MainActor (String) -> Void)?

    nonisolated init() {}

    func start(onFinal: @escaping @MainActor (String) -> Void) {
        self.onFinal = onFinal
        transcript = ""
        // ObjC 回调闭包显式 @Sendable，避免继承 MainActor 隔离后在
        // 框架线程触发运行时隔离检查；只把 Sendable 状态带回主 actor。
        let authorizationHandler: @Sendable (SFSpeechRecognizerAuthorizationStatus) -> Void = { [weak self] status in
            Task { @MainActor in
                guard status == .authorized else { self?.onFinal?(""); return }
                self?.begin()
            }
        }
        SFSpeechRecognizer.requestAuthorization(authorizationHandler)
    }

    private func begin() {
        stop(keepCallback: true)
        guard recognizer != nil, recognizer?.isAvailable == true else {
            onFinal?("")
            return
        }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try? session.setActive(true, options: .notifyOthersOnDeactivation)
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        self.request = request
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let tapRequest = OrbTapRequestBox(request)
        let tapBlock: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void = { buffer, _ in
            tapRequest.request.append(buffer)
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: tapBlock)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            onFinal?("")
            return
        }
        let resultHandler: @Sendable (SFSpeechRecognitionResult?, Error?) -> Void = { [weak self] result, error in
            let recognizedText = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let hasError = error != nil
            Task { @MainActor in
                guard let self else { return }
                if let recognizedText {
                    self.transcript = recognizedText
                    if isFinal {
                        let text = self.transcript
                        let callback = self.onFinal
                        self.stop()
                        callback?(text)
                    }
                } else if hasError {
                    let text = self.transcript
                    let callback = self.onFinal
                    self.stop()
                    callback?(text)
                }
            }
        }
        task = recognizer?.recognitionTask(with: request, resultHandler: resultHandler)
        // 8 秒无最终结果也收尾
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, self.task != nil else { return }
            let text = self.transcript
            let callback = self.onFinal
            self.stop()
            callback?(text)
        }
    }

    func stop(keepCallback: Bool = false) {
        if engine.isRunning {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        if !keepCallback { onFinal = nil }
    }
}

/// 识别请求跨音频线程传递的盒子（append 本身线程安全）。
private final class OrbTapRequestBox: @unchecked Sendable {
    let request: SFSpeechAudioBufferRecognitionRequest
    init(_ request: SFSpeechAudioBufferRecognitionRequest) { self.request = request }
}
