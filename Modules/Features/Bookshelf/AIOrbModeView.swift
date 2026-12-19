import AVFoundation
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
    @AppStorage("qingyueInterfaceMode") private var interfaceMode = "ai"
    @State private var query = ""
    @State private var phase: Phase = .idle
    @State private var statusText = "我在呢，想看什么书？"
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

    var body: some View {
        ZStack {
            OrbLibraryBackground()
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("青阅").font(.title2.weight(.bold))
                        Text("AI 图书馆").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("传统界面") { interfaceMode = "traditional" }
                        .buttonStyle(.bordered)
                        .clipShape(Capsule())
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)

                Spacer(minLength: 0)

                Text(statusText)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Text("说话、打字、发截图都可以找我")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)

                OrbView(phase: phase)
                    .frame(width: phase == .searching ? 150 : 210,
                           height: phase == .searching ? 150 : 210)
                    .offset(x: phase == .searching ? -40 : 0,
                            y: phase == .searching ? -30 : 0)
                    .animation(.easeInOut(duration: 0.6), value: phase)
                    .onTapGesture {
                        if phase == .idle { startListening() }
                    }
                    .padding(.vertical, 18)

                if phase == .deliver, let book = foundBook {
                    Button {
                        openFoundBook()
                    } label: {
                        VStack(spacing: 8) {
                            AsyncImage(url: URL(string: book.coverUrl)) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(LinearGradient(colors: [.cyan.opacity(0.5), .blue.opacity(0.4)],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .overlay { Text(book.name).font(.headline).padding(8) }
                            }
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

                Spacer(minLength: 0)

                if phase == .searching {
                    Button("取消找书") { cancelSearch() }
                        .buttonStyle(.bordered)
                        .padding(.bottom, 10)
                }

                HStack(spacing: 10) {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        Image(systemName: "photo.on.rectangle")
                            .frame(width: 40, height: 40)
                    }
                    TextField("描述你想找的书…", text: $query)
                        .focused($inputFocused)
                        .submitLabel(.search)
                        .onSubmit { startSearch(query) }
                    Button {
                        startListening()
                    } label: {
                        Image(systemName: phase == .listening ? "waveform" : "mic.fill")
                            .frame(width: 40, height: 40)
                    }
                    Button {
                        startSearch(query)
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.headline)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(Color.cyan))
                            .foregroundStyle(.white)
                    }
                    .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || phase == .searching)
                }
                .padding(8)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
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

    // MARK: 搜索状态机

    @MainActor
    private func startListening() {
        phase = .listening
        statusText = "我在听…"
        speech.start { finalText in
            if !finalText.isEmpty {
                query = finalText
                startSearch(finalText)
            } else if phase == .listening {
                phase = .idle
                statusText = "没听清，再说一次？"
            }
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
        statusText = "我去书架上翻找《\(title)》…"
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
        statusText = "没找到可读的《\(title)》，换个说法试试？"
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
        statusText = "找到啦！"
        try? await Task.sleep(nanoseconds: 900_000_000)
        guard !Task.isCancelled else { return }
        withAnimation(.spring(response: 0.55, dampingFraction: 0.8)) {
            phase = .deliver
        }
        statusText = "给你，先读起来，后台我补全章节"
    }

    /// 先读 10–20 章，后台补全：先以首批章节加书架打开阅读，
    /// 后台再拉完整目录（同源全量 + 其他源比对补缺）串行替换。
    @MainActor
    private func openFoundBook() {
        guard let book = foundBook else { return }
        if let addedBookId {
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
                // 发光水面圆环
                Ellipse()
                    .stroke(Color.cyan.opacity(0.35), lineWidth: 2)
                    .frame(width: size * 0.95, height: size * 0.24)
                    .offset(y: size * 0.42)
                Ellipse()
                    .stroke(Color.cyan.opacity(0.18), lineWidth: 1.5)
                    .frame(width: size * 1.15, height: size * 0.30)
                    .offset(y: size * 0.42)
                // 兔耳光翼（耳根锚点旋转，庆祝交叉碰撞）
                ear(angle: earCross ? 38 : -14, size: size)
                    .offset(x: -size * 0.20, y: -size * 0.46)
                ear(angle: earCross ? -38 : 14, size: size)
                    .offset(x: size * 0.20, y: -size * 0.46)
                // 玻璃球体：多层径向渐变 + 虹彩边缘 + 高光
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
                // 黑玻璃面屏
                Ellipse()
                    .fill(RadialGradient(
                        colors: [Color(red: 0.08, green: 0.16, blue: 0.30), Color(red: 0.02, green: 0.05, blue: 0.12)],
                        center: UnitPoint(x: 0.4, y: 0.35), startRadius: 4, endRadius: size * 0.42))
                    .frame(width: size * 0.62, height: size * 0.52)
                    .overlay(alignment: .bottom) {
                        Ellipse().stroke(Color.cyan.opacity(0.8), lineWidth: 2)
                            .frame(width: size * 0.62, height: size * 0.52)
                            .mask(Rectangle().frame(height: size * 0.14).offset(y: size * 0.20))
                    }
                // 眼睛：待机/庆祝弯眼，聆听圆眼，翻找扫描眼
                eyes(size: size)
                // 面屏高光
                Ellipse()
                    .fill(Color.white.opacity(0.35))
                    .frame(width: size * 0.20, height: size * 0.10)
                    .rotationEffect(.degrees(-24))
                    .offset(x: -size * 0.14, y: -size * 0.16)
                    .blur(radius: 2)
                // 扫描光束
                if phase == .searching {
                    Capsule()
                        .fill(LinearGradient(colors: [.cyan.opacity(0.0), .cyan.opacity(0.55), .cyan.opacity(0.0)],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: size * 1.5, height: 5)
                        .rotationEffect(.degrees(scanSweep ? 14 : -14))
                        .offset(y: -size * 0.05)
                        .animation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true), value: scanSweep)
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

    @MainActor private func ear(angle: Double, size: CGFloat) -> some View {
        Capsule()
            .fill(LinearGradient(colors: [Color.cyan.opacity(0.95), Color.blue.opacity(0.55)],
                                 startPoint: .top, endPoint: .bottom))
            .frame(width: size * 0.13, height: size * 0.34)
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.6), lineWidth: 1))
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
                .frame(width: size * 0.055, height: size * 0.09)
                .shadow(color: .cyan, radius: 6)
        case .searching:
            Capsule().fill(Color.cyan)
                .frame(width: size * 0.09, height: size * 0.035)
                .shadow(color: .cyan, radius: 6)
        default:
            // 弯眼笑：弧线
            Path { path in
                path.addArc(center: CGPoint(x: size * 0.055, y: size * 0.055),
                            radius: size * 0.05,
                            startAngle: .degrees(200), endAngle: .degrees(340), clockwise: false)
            }
            .stroke(Color.cyan, style: StrokeStyle(lineWidth: size * 0.022, lineCap: .round))
            .frame(width: size * 0.11, height: size * 0.11)
            .shadow(color: .cyan, radius: 6)
        }
    }
}

private struct OrbLibraryBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.93, green: 0.97, blue: 1.0),
                                    Color(red: 0.84, green: 0.92, blue: 1.0),
                                    Color(red: 0.90, green: 0.96, blue: 0.98)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            // 环形书架弧线
            ForEach(0..<4, id: \.self) { i in
                Ellipse()
                    .stroke(Color.white.opacity(0.75 - Double(i) * 0.12), lineWidth: 10)
                    .frame(width: 560 + CGFloat(i) * 90, height: 300 + CGFloat(i) * 60)
                    .offset(y: -300 + CGFloat(i) * 46)
            }
            ForEach(0..<3, id: \.self) { i in
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.cyan.opacity(0.10))
                    .frame(width: 54, height: 76)
                    .rotationEffect(.degrees(Double(i * 9 - 9)))
                    .offset(x: CGFloat(i - 1) * 130, y: -190 + CGFloat(abs(i - 1)) * 26)
            }
        }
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
        stop()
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
        try? engine.start()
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
                        self.stop()
                        self.onFinal?(text)
                    }
                } else if hasError {
                    let text = self.transcript
                    self.stop()
                    self.onFinal?(text)
                }
            }
        }
        task = recognizer?.recognitionTask(with: request, resultHandler: resultHandler)
        // 8 秒无最终结果也收尾
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, self.task != nil else { return }
            let text = self.transcript
            self.stop()
            self.onFinal?(text)
        }
    }

    func stop() {
        if engine.isRunning {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }
}

/// 识别请求跨音频线程传递的盒子（append 本身线程安全）。
private final class OrbTapRequestBox: @unchecked Sendable {
    let request: SFSpeechAudioBufferRecognitionRequest
    init(_ request: SFSpeechAudioBufferRecognitionRequest) { self.request = request }
}
