import AVFoundation
import Combine
import Foundation
import os
import PhotosUI
import Speech
import SwiftUI
import UIKit

// 青阅 AI图书馆（2026-12-20 改名）：AI 是开关任意界面出现，
// 图书馆是契合小光球的沉浸场景模式，与列表/网格/Coverflow 同级。
// 球体用渐变/高光分层渲染 + 耳朵眼睛代码动画（部分渲染，不用序列帧，
// 防白边闪烁残影）；翻找扫描眼、找到耳朵交叉碰撞、递书点封面进阅读；
// 输入框贴键盘、小球在键盘上方；先给 10–20 章可读，后台多源补全完整目录。

struct AIOrbModeView: View {
    /// embedded=true：AI开关开启时在任意界面原地展开的版本——无图书馆背景、
    /// 无顶栏模式/设置（底下界面自带），右上关闭回原界面；找书流程与AI图书馆同一套。
    var embedded = false
    var onClose: (() -> Void)? = nil
    @EnvironmentObject private var store: BookStore
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @AppStorage("qingyueInterfaceMode") private var interfaceMode = "traditional"
    @AppStorage("qingyueAIOrbEnabled") private var aiOrbEnabled = false
    @AppStorage("bookLayoutMode") private var layoutMode = "grid"
    /// AI图书馆单独独立背景（2026-12-20 qianliu）：只管本场景，
    /// 不读/不写书架主题背景，其他模式背景不受影响。
    /// rotate=三张轮换，bg1/bg2/bg3=固定一张，custom=用户自选图。
    @AppStorage("qingyueOrbLibraryBgChoice") private var libraryBgChoice = "rotate"
    @AppStorage("qingyueOrbLibraryBgCustomVersion") private var libraryBgCustomVersion = 0
    @State private var showLibraryBgPicker = false
    @State private var libraryBgPickerItem: PhotosPickerItem?
    @State private var showLibraryBgSaveFailed = false
    @State private var showAddSheet = false
    @State private var showAllSettings = false
    @State private var query = ""
    @State private var phase: Phase = .idle
    @State private var statusText = "回来啦，今天想看什么书？"
    @State private var foundBook: OnlineBook?
    @State private var foundChapters: [OnlineChapterRef] = []
    @State private var addedBookId: UUID?
    @State private var searchTask: Task<Void, Never>?
    @State private var pickerItem: PhotosPickerItem?
    @State private var showReader = false
    @State private var inputOpen = false
    @FocusState private var inputFocused: Bool
    @StateObject private var speech = OrbSpeechRecognizer()

    enum Phase: Equatable {
        case idle, listening, searching, celebrate, deliver
    }

    // body 拆成小块 opaque 子视图：Release 下大 body 易触发
    // type-checker 超时（build14 多轮 exit 65 排查结论），行为不变。
    var body: some View {
        // 素材版（2026-12-20 定调）：干干净净只有小光球在下方、下面空荡荡，
        // 点击才升起输入框；无快捷词、无标题文案、无书卡选择项。
        GeometryReader { proxy in
            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if inputOpen, phase == .idle {
                            withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
                                inputOpen = false
                            }
                            inputFocused = false
                        }
                    }
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    if phase == .searching || phase == .celebrate || phase == .deliver || phase == .listening {
                        Text(statusText)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(Color(red: 0.11, green: 0.23, blue: 0.37))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                            .padding(.top, 64)
                            .padding(.bottom, 8)
                            .lineLimit(2)
                    }
                    orbBlock
                    if phase == .deliver, let book = foundBook {
                        deliverCard(book)
                        Button {
                            openFoundBook()
                        } label: {
                            Text("开始阅读")
                                .font(.headline)
                                .foregroundStyle(Color(red: 0.11, green: 0.35, blue: 0.62))
                                .frame(width: 220, height: 52)
                        }
                        .modifier(OrbLiquidGlassCapsule())
                        .padding(.top, 14)
                        .transition(.opacity)
                    }
                    Spacer(minLength: 0)
                        .frame(height: proxy.size.height * (phase == .deliver ? 0.04 : 0.20))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .background {
            if embedded {
                // 原地展开：蓝白半透明底透出原界面，不进图书馆场景
                LinearGradient(colors: [Color(red: 0.88, green: 0.95, blue: 1.0).opacity(0.92),
                                        Color.white.opacity(0.88)],
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
            } else {
                // 独立背景：轮换只在待机且没开输入框时走，
                // 找书/递书/打字时停住，不换场景分心；
                // 固定/自定义则一直停在用户选的那张
                OrbLibraryBackground(choice: libraryBgChoice,
                                     customVersion: libraryBgCustomVersion,
                                     rotating: phase == .idle && !inputOpen)
            }
        }
        .overlay(alignment: .bottom) {
            // 水波光圈只在AI图书馆场景；原地展开不带，避免层级遮脸（第14条待确认）
            if !embedded { OrbWaterRings().padding(.bottom, 150) }
        }
        .animation(.easeInOut(duration: 0.45), value: phase)
        .overlay(alignment: .top) { header }
        .safeAreaInset(edge: .bottom, spacing: 0) { dock }
        .onChange(of: pickerItem) { _, item in
            Task { await recognizeScreenshot(item) }
        }
        .photosPicker(isPresented: $showLibraryBgPicker,
                      selection: $libraryBgPickerItem,
                      matching: .images)
        .onChange(of: libraryBgPickerItem) { _, item in
            Task { await saveCustomLibraryBackground(item) }
        }
        .alert(localized("这张图没存上，换一张试试？"),
               isPresented: $showLibraryBgSaveFailed) {
            Button(localized("好"), role: .cancel) {}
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
        .sheet(isPresented: $showAddSheet) {
            AdaptiveSheetContainer(maxWidth: DSLayout.readableListWidth) {
                AddBookView().environmentObject(store)
            }
        }
        .sheet(isPresented: $showAllSettings) {
            SettingsView()
                .environmentObject(store)
                .environmentObject(subscriptionStore)
        }
        .onAppear {
            // 自愈：选了自定义但图没了（删文件/容器迁移）回轮换，
            // 免得 Picker 无对勾、背景对不上选择
            if !embedded, libraryBgChoice == "custom",
               !OrbLibraryCustomBackgroundStore.exists {
                libraryBgChoice = "rotate"
            }
            // 由常驻小光球点开：直接升输入框并聚焦（点击才出的同一步）
            if embedded {
                inputOpen = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    if embedded { inputFocused = true }
                }
            }
        }
        .onDisappear { searchTask?.cancel(); speech.stop() }
    }

    // 底部区：点击小光球才升起输入框，贴键盘上沿
    @ViewBuilder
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
            if inputOpen || phase == .listening {
                inputBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
        .padding(.top, 6)
    }

    // 顶栏一致性（2026-12-20 qianliu）：四模式顶栏一样——左上模式切换、
    // 右上设置，不再有单独的「传统界面」按钮；切回传统走模式菜单。
    private var header: some View {
        HStack {
            if embedded {
                Spacer()
                Button { onClose?() } label: { topBarIcon("xmark") }
                    .accessibilityLabel(localized("关闭"))
                    .accessibilityIdentifier("ai_orb_embedded_close")
            } else {
                modeMenu
                Spacer()
                settingsMenu
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
    }

    private func topBarIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(DSFont.toolbarIcon)
            .foregroundStyle(Color(red: 0.11, green: 0.23, blue: 0.37))
            .frame(width: 44, height: 44)
            .modifier(OrbLiquidGlassCircle())
            .contentShape(Circle())
    }

    private var modeMenu: some View {
        Menu {
            Button { switchToTraditional(layout: "list") } label: {
                Label("List", systemImage: "list.bullet")
            }
            Button { switchToTraditional(layout: "grid") } label: {
                Label("Gallery", systemImage: "square.grid.2x2")
            }
            Button { switchToTraditional(layout: "coverflow") } label: {
                Label("Coverflow", systemImage: "rectangle.on.rectangle.angled")
            }
            Button {} label: {
                Label(localized("AI图书馆"), systemImage: "checkmark")
            }
            .disabled(true)
            Divider()
            // AI开关：开则小光球在任意界面常驻（AI图书馆只是场景模式）
            Toggle(isOn: $aiOrbEnabled) {
                Label(localized("AI小光球"), systemImage: "sparkles")
            }
        } label: {
            topBarIcon("sparkles")
        }
        .accessibilityLabel(localized("書架樣式"))
        .accessibilityIdentifier("ai_layout_style_menu")
    }

    private func switchToTraditional(layout: String) {
        speech.stop()
        searchTask?.cancel()
        layoutMode = layout
        interfaceMode = "traditional"
    }

    // 设置菜单与传统一致的第一/第二项 + AI图书馆独立背景子菜单；
    // 选取/排序等书架专属项不在 AI 界面出现。
    private var settingsMenu: some View {
        Menu {
            Button {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    showAddSheet = true
                }
            } label: {
                Label(localized("本地导入"), systemImage: "folder")
            }
            Button {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    showAllSettings = true
                }
            } label: {
                Label(localized("全部设置"), systemImage: "gearshape")
            }
            Divider()
            // AI图书馆独立背景：三张都合适，用户自己选；只改本场景，
            // 不动书架/发现/搜索等其他模式的背景
            Menu {
                Picker(localized("图书馆背景"), selection: $libraryBgChoice) {
                    Label(localized("三张轮换"), systemImage: "photo.stack")
                        .tag("rotate")
                    Label(localized("穹顶图书馆"), systemImage: "photo")
                        .tag("bg1")
                    Label(localized("弧形书架"), systemImage: "photo")
                        .tag("bg2")
                    Label(localized("圆窗书房"), systemImage: "photo")
                        .tag("bg3")
                    if OrbLibraryCustomBackgroundStore.exists {
                        Label(localized("自定义"), systemImage: "person.crop.rectangle")
                            .tag("custom")
                    }
                }
                Divider()
                Button {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        showLibraryBgPicker = true
                    }
                } label: {
                    Label(localized("选择自定义图片…"), systemImage: "photo.badge.plus")
                }
                if OrbLibraryCustomBackgroundStore.exists {
                    Button(role: .destructive) {
                        OrbLibraryCustomBackgroundStore.remove()
                        libraryBgCustomVersion += 1
                        if libraryBgChoice == "custom" {
                            libraryBgChoice = "rotate"
                        }
                    } label: {
                        Label(localized("移除自定义背景"), systemImage: "trash")
                    }
                }
            } label: {
                Label(localized("图书馆背景"), systemImage: "photo.on.rectangle.angled")
            }
        } label: {
            topBarIcon("gearshape")
        }
        .accessibilityLabel(localized("设置"))
        .accessibilityIdentifier("ai_settings_menu")
    }

    /// 自定义背景存 AI图书馆自己的文件（压缩后），不进书架主题；
    /// 失败不切换选择，免得选了 custom 却没图可看。
    @MainActor
    private func saveCustomLibraryBackground(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        defer { libraryBgPickerItem = nil }
        guard let data = try? await item.loadTransferable(type: Data.self),
              OrbLibraryCustomBackgroundStore.save(data) else {
            showLibraryBgSaveFailed = true
            return
        }
        libraryBgCustomVersion += 1
        libraryBgChoice = "custom"
    }

    private var orbBlock: some View {
        OrbV8View(phase: phase, embedded: embedded)
            // v8 画布留白多（球体约占宽 2/3），框放大到与 build18 视觉大小接近
            .frame(width: phase == .searching ? 232 : 248,
                   height: phase == .searching ? 248 : 265)
            .offset(x: phase == .searching ? -40 : 0,
                    y: phase == .searching ? -30 : 0)
            .animation(.easeInOut(duration: 0.45), value: phase)
            .contentShape(Rectangle())
            .onTapGesture {
                // 点击小光球才出输入框；聆听中点球退出
                if phase == .listening {
                    stopListening()
                } else if phase == .idle || phase == .deliver {
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                        inputOpen.toggle()
                    }
                    if inputOpen { inputFocused = true } else { inputFocused = false }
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
                Text("\(book.author) · \(book.sourceName)")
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
        // 输入框液态玻璃（2026-12-20 qianliu）：同书架玻璃按钮/搜索框材质
        .modifier(OrbLiquidGlassCapsule())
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
        // 等书源加载完，冷启动不读空
        for _ in 0..<50 where !BookSourceStore.shared.isLoaded {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let sources = BookSourceStore.shared.enabledSources
        guard !sources.isEmpty else {
            phase = .idle
            statusText = "还没有可用书源，先从右上设置加书源"
            return
        }
        // 全源流式搜索（复用普通搜索 fan-out），45 秒真超时竞速
        let deadline = Date().addingTimeInterval(45)
        // 锁盒子收集命中：sending 闭包不能捕获可变 var（data race），
        // 超时取消后已搜到的也保留在盒子里。
        let hitsBox = OSAllocatedUnfairLock(initialState: [OnlineBook]())
        let fanOut = BookSourceSearchFanOut(
            concurrency: NetworkSearchSettings.clampedConcurrency(GlobalSettings.shared.searchConcurrency),
            timeout: 20)
        await withTaskGroup(of: Void.self) { group in
            // 不标 @MainActor：fanOut 本身 MainActor 隔离，await 会自动跳转；
            // 标了反而让闭包成 strongly transferred、捕获全成 data race。
            group.addTask {
                await fanOut.run(query: title, sources: sources,
                                 request: .firstPage(onBatch: { _, _ in })) { _, answer in
                    hitsBox.withLock { $0.append(contentsOf: answer.books) }
                    return Date() < deadline && !Task.isCancelled
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(45))
            }
            _ = await group.next()
            group.cancelAll()
        }
        guard !Task.isCancelled else { return }
        let hits = hitsBox.withLock { $0 }
        let ranked = hits.sorted { score($0, title) > score($1, title) }
        var tocFailures = 0
        for book in ranked.prefix(24) {
            if Task.isCancelled || Date() > deadline.addingTimeInterval(30) { break }
            guard score(book, title) > 0,
                  let source = sources.first(where: { $0.id == book.sourceId }) else { continue }
            // 先详情解析拿真 tocUrl，再验目录（与普通详情页同路径）
            guard let info = try? await BookSourceFetcher.shared.fetchBookInfoPackage(
                url: book.bookUrl, source: source,
                runtimeVariables: book.runtimeVariables, knownBook: book) else {
                tocFailures += 1; continue
            }
            let tocUrl = info.tocUrl.isEmpty ? book.bookUrl : info.tocUrl
            if let pkg = try? await BookSourceFetcher.shared.fetchTOCPackage(
                tocUrl: tocUrl, source: source,
                runtimeVariables: info.runtimeVariables,
                detailPage: info.onlineBook.detailPage),
               !pkg.chapters.isEmpty {
                await celebrateAndDeliver(book: info.onlineBook, chapters: pkg.chapters, existingId: nil)
                return
            }
            tocFailures += 1
        }
        phase = .idle
        statusText = hits.isEmpty
            ? "搜了\(sources.count)个书源，没找到《\(title)》"
            : "找到\(hits.count)本，但目录都读不了（\(tocFailures)个源失败）"
        return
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

// MARK: - 液态玻璃材质（同 BookSearchView 搜索框/书架玻璃按钮）
// iOS 26 用 glassEffect 真液态玻璃，旧系统退 regularMaterial；
// 蓝白色系，不带绿色。

private struct OrbLiquidGlassCapsule: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.95), lineWidth: 1))
        }
        #else
        content
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.95), lineWidth: 1))
        #endif
    }
}

private struct OrbLiquidGlassCircle: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.95), lineWidth: 1))
        }
        #else
        content
            .background(.regularMaterial, in: Circle())
            .overlay(Circle().strokeBorder(Color.white.opacity(0.95), lineWidth: 1))
        #endif
    }
}

// 小光球本体见 OrbV8View.swift（v8 分层复刻，motion+face 分离）。

private struct OrbWaterRings: View {
    var body: some View {
        ZStack {
            Ellipse()
                .fill(RadialGradient(colors: [Color.cyan.opacity(0.40), .clear],
                                     center: .center, startRadius: 2, endRadius: 110))
                .frame(width: 240, height: 64)
                .blur(radius: 8)
            ForEach(0..<4, id: \.self) { i in
                Ellipse()
                    .stroke(Color(red: 0.47, green: 0.86, blue: 1.0)
                        .opacity(0.70 - Double(i) * 0.16), lineWidth: 1.6)
                    .frame(width: 190 + CGFloat(i) * 52,
                           height: 50 + CGFloat(i) * 14)
            }
        }
        .allowsHitTesting(false)
    }
}

/// AI图书馆单独独立背景（2026-12-20 qianliu「都合适，之后让用户
/// 自己选择吧，可以自定义，但是不会改变其他模式的背景，单独独立背景」）：
/// 三张预设可轮换/固定，也可自定义图；只在非 embedded 的 AI图书馆
/// 场景渲染，不读不写书架主题，其他模式背景完全不受影响。
private struct OrbLibraryBackground: View {
    /// rotate / bg1 / bg2 / bg3 / custom
    var choice: String
    /// 自定义图换了就 +1，逼背景重读文件
    var customVersion: Int
    /// 待机轮换开关（父层给）：找书/递书/打字时 false，背景停住
    var rotating: Bool
    /// 上次轮换停在哪张，跨进出 AI图书馆接着轮，不从头来
    @AppStorage("qingyueOrbLibraryBgIndex") private var storedIndex = 0
    /// 本次进入只推进一张：sheet/阅读盖住再回来 onAppear 重触发也不乱跳
    @State private var advancedOnEntry = false
    @State private var customImage: UIImage?

    /// qianliu 2026-12-20 给的三张蓝白书架图：
    /// 1 穹顶落地窗、2 弧形环绕书架、3 圆形光环两侧书架。
    /// 书脊看得见、不模糊、不厚遮罩，翻找时有地方找书。
    private static let names = ["orb-library-bg-1",
                                "orb-library-bg-2",
                                "orb-library-bg-3"]

    private var rotateIndex: Int {
        ((storedIndex % Self.names.count) + Self.names.count) % Self.names.count
    }

    /// 当前该显示哪张预设；custom 且图在时为 nil（走自定义图），
    /// custom 但图丢了回退轮换，不留空白场景。
    private var presetIndex: Int? {
        switch choice {
        case "bg1": return 0
        case "bg2": return 1
        case "bg3": return 2
        case "custom": return customImage == nil ? rotateIndex : nil
        default: return rotateIndex
        }
    }

    var body: some View {
        Group {
            if let presetIndex {
                Image(Self.names[presetIndex])
                    .resizable()
                    .scaledToFill()
                    .id("preset-\(presetIndex)")
                    .transition(.opacity)
            } else if let customImage {
                Image(uiImage: customImage)
                    .resizable()
                    .scaledToFill()
                    .id("custom-\(customVersion)")
                    .transition(.opacity)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 1.2), value: presetIndex)
        .animation(.easeInOut(duration: 1.2), value: customVersion)
        .onAppear {
            reloadCustomImage()
            guard choice == "rotate", !advancedOnEntry else { return }
            advancedOnEntry = true
            advance()
        }
        .onChange(of: choice) { _, _ in reloadCustomImage() }
        .onChange(of: customVersion) { _, _ in reloadCustomImage() }
        .task(id: "\(rotating)-\(choice)") {
            // 只有轮换模式待机停留时每 15 秒交叉淡入下一张；
            // 固定/自定义不换，找书/递书/打字 rotating 变 false 停住
            guard rotating, choice == "rotate" else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                if Task.isCancelled { break }
                advance()
            }
        }
    }

    private func reloadCustomImage() {
        customImage = OrbLibraryCustomBackgroundStore.load()
    }

    private func advance() {
        withAnimation(.easeInOut(duration: 1.2)) {
            storedIndex = (rotateIndex + 1) % Self.names.count
        }
    }
}

/// 自定义背景的独立存储：Application Support 下自己的文件，
/// 与书架主题/封面染色等其他模式背景互不读写。
private enum OrbLibraryCustomBackgroundStore {
    private static var fileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory,
                                 in: .userDomainMask).first?
            .appendingPathComponent("QingyueOrbLibrary", isDirectory: true)
            .appendingPathComponent("custom-background.jpg")
    }

    static var exists: Bool {
        guard let fileURL else { return false }
        return FileManager.default.fileExists(atPath: fileURL.path)
    }

    static func load() -> UIImage? {
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL) else { return nil }
        return UIImage(data: data)
    }

    /// 长边压到 1600 再存 JPEG：背景够清，也不把原图几 MB 塞进沙盒。
    static func save(_ data: Data) -> Bool {
        guard let fileURL, let image = UIImage(data: data) else { return false }
        let maxSide: CGFloat = 1600
        let size = image.size
        let scale = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { context in
            // 透明 PNG 转 JPEG 先铺白，免黑底
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: target))
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        guard let jpeg = resized.jpegData(compressionQuality: 0.85) else { return false }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try jpeg.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func remove() {
        guard let fileURL else { return }
        try? FileManager.default.removeItem(at: fileURL)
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
