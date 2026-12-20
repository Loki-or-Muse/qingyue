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
// 球体用 OpenBone 分层骨骼自己驱动（不用序列帧）；翻找转身飞到
// 书架旁巡游（近大远小）、找到转回正面耳朵交叉碰撞、递书点封面进阅读；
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
    /// 回 idle 的诊断/提示也要气泡露出（没找到/目录读不了），不能默默回待机像空壳
    @State private var statusNotice = false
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
                    if phase != .idle || statusNotice {
                        OrbSpeechBubble(text: statusText)
                            .padding(.horizontal, 36)
                            .padding(.bottom, 2)
                            .opacity(phase == .searching ? 0 : 1)
                            .animation(phase == .searching
                                       ? .easeOut(duration: 0.25)
                                       : .easeIn(duration: 0.3).delay(0.35),
                                       value: phase)
                            .transition(.scale(scale: 0.85, anchor: .bottom)
                                .combined(with: .opacity))
                    }
                    orbBlock(screenHeight: proxy.size.height)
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
                        Button {
                            resetToIdle()
                        } label: {
                            Text("先不看了，回待机")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color(red: 0.11, green: 0.35, blue: 0.62))
                                .padding(.horizontal, 18)
                                .frame(height: 40)
                        }
                        .modifier(OrbLiquidGlassCapsule())
                        .padding(.top, 10)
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
                // 水波涟漪在背景层、球后脚下固定，不遮脸不跟球飞；
                // 原地展开不带（透出原界面）
                ZStack(alignment: .bottom) {
                    // 独立背景：轮换只在待机且没开输入框时走，
                    // 找书/递书/打字时停住，不换场景分心；
                    // 固定/自定义则一直停在用户选的那张
                    OrbLibraryBackground(choice: libraryBgChoice,
                                         customVersion: libraryBgCustomVersion,
                                         rotating: phase == .idle && !inputOpen)
                    OrbWaterRings().padding(.bottom, 150)
                        .opacity(phase == .searching ? 0.35 : 1)
                        .animation(.easeInOut(duration: 0.6), value: phase)
                }
            }
        }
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
        .onChange(of: speech.transcript) { _, text in
            if phase == .listening { query = text }
        }
        .fullScreenCover(isPresented: $showReader, onDismiss: {
            // 关阅读回默认待机，不卡在递书页（onDismiss，不用 onDisappear 防误触发）
            if phase == .deliver { resetToIdle() }
        }) {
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
            if (inputOpen && phase == .idle) || phase == .listening {
                inputBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
        .padding(.top, 6)
        .overlay(alignment: .top) {
            if phase == .searching {
                Text(statusText)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color(red: 0.11, green: 0.23, blue: 0.37))
                    .lineLimit(1)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .modifier(OrbLiquidGlassCapsule())
                    .offset(y: -52)
                    .transition(.opacity)
            }
        }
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

    // 设置菜单与传统一致的第一/第二项；选取/排序等书架专属项不在 AI 界面出现。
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
            statusText = "这张图没存上，换一张试试？"
            statusNotice = true
            return
        }
        libraryBgCustomVersion += 1
        libraryBgChoice = "custom"
    }

    private func orbBlock(screenHeight: CGFloat) -> some View {
        // 翻找飞行参数（视觉 pt）：转身飞到书架旁变小（远），
        // embedded 无书架背景飞得低一点、大一点，行为一致不像移位 bug
        OrbLayeredView(phase: phase,
                       flyScale: embedded ? 0.56 : 0.48,
                       flyOffsetY: -(embedded ? 0.16 : 0.22) * screenHeight,
                       patrolRange: embedded ? 36 : 55)
            .frame(width: 205, height: 242)
            .contentShape(Rectangle())
            .onTapGesture {
                // 点击小光球才出输入框；聆听中点球退出
                if phase == .listening {
                    stopListening()
                } else if phase == .deliver {
                    resetToIdle()
                } else if phase == .idle {
                    statusNotice = false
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

    /// 回默认待机：收键盘、关输入框、清递书态（2026-12-20 qianliu：
    /// 递书后没办法回待机、键盘输入框横压封面）。
    @MainActor
    private func resetToIdle() {
        searchTask?.cancel()
        speech.stop()
        inputFocused = false
        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
            phase = .idle
            inputOpen = false
            statusNotice = false
        }
        foundBook = nil
        foundChapters = []
        addedBookId = nil
        query = ""
        statusText = "我在呢，想看什么书？"
    }

    /// 进搜索/递书先收键盘关输入框，封面和开始阅读完整露出
    @MainActor
    private func dismissInput() {
        inputFocused = false
        if inputOpen {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
                inputOpen = false
            }
        }
    }

    @MainActor
    private func startListening() {
        guard phase != .listening, phase != .searching else { return }
        inputFocused = false
        statusNotice = false
        phase = .listening
        statusText = "我在听…说完点我一下就行"
        speech.start { finalText in
            guard phase == .listening else { return }
            if !finalText.isEmpty {
                query = finalText
                startSearch(finalText)
            } else {
                phase = .idle
                statusNotice = true
                statusText = "没听清，再说一次？"
            }
        }
        // 看门狗：授权/引擎任何路径不回调，10 秒强制回待机，不锁死
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(10))
            if phase == .listening {
                stopListening()
                statusNotice = true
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
        statusNotice = true
        statusText = "好，先不找了"
    }

    @MainActor
    private func startSearch(_ raw: String) {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        dismissInput()
        statusNotice = false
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
            statusNotice = true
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
        statusNotice = true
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
        dismissInput()
        foundBook = book
        foundChapters = chapters
        addedBookId = existingId
        phase = .celebrate
        statusText = "找到了！"
        try? await Task.sleep(nanoseconds: 1_250_000_000)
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
            statusNotice = true
            statusText = "截图里没认出书名"
        }
    }
}

// MARK: - 气泡对话框（2026-12-20 qianliu：字卡在那里没设计感）
// 小光球说话走气泡：蓝白玻璃圆角气泡 + 尾巴朝下指球，贴球上方不顶天。

private struct OrbSpeechBubble: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color(red: 0.11, green: 0.23, blue: 0.37))
            .multilineTextAlignment(.center)
            .lineLimit(3)
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 22) // 给尾巴留位
            .frame(maxWidth: 320, minHeight: 54)
            .background {
                // 气泡+尾巴一笔画轮廓，描边无接缝
                OrbBubbleShape()
                    .fill(.regularMaterial)
                    .overlay { OrbBubbleShape().fill(Color(red: 0.86, green: 0.94, blue: 1.0).opacity(0.55)) }
                    .overlay { OrbBubbleShape().stroke(Color.white.opacity(0.95), lineWidth: 1) }
                    .shadow(color: Color(red: 0.35, green: 0.67, blue: 0.94).opacity(0.28),
                            radius: 14, y: 5)
            }
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
    }
}

private struct OrbBubbleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let tailH: CGFloat = 12
        let tailW: CGFloat = 22
        let body = CGRect(x: rect.minX, y: rect.minY,
                          width: rect.width, height: rect.height - tailH)
        var path = Path(roundedRect: body, cornerRadius: 20, style: .continuous)
        var tail = Path()
        tail.move(to: CGPoint(x: rect.midX - tailW / 2, y: body.maxY - 1))
        tail.addLine(to: CGPoint(x: rect.midX + tailW / 2, y: body.maxY - 1))
        tail.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        tail.closeSubpath()
        path.addPath(tail)
        return path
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

// MARK: - 小光球（OpenBone 分层骨骼，自己制作驱动，2026-12-20 qianliu 拍板）
// 素材：Hark mascot_openbone_v2 分层（body/双耳/双鳍/三套眼睛/floor_glow）
// + layout.json 画布坐标与枢轴；不用未实测的 OpenBone Swift 运行时，
// SwiftUI 分层叠放 + 枢轴旋转自己驱动骨骼。形象正、双耳对称、
// floor_glow 与水波都在球后脚下，不遮脸。序列帧图集退役（资产保留未删）。

/// 分层骨骼小光球，AI图书馆/原地展开/常驻小球共用同一套。
struct OrbLayeredView: View {
    var phase: AIOrbModeView.Phase
    /// 常驻小球：只漂浮眨眼，不跑翻找等大幅动作，省电
    var compact = false
    /// 翻找飞行（视觉 pt，父层按 embedded/屏高给）：飞向书架变小=远
    var flyScale: CGFloat = 1
    var flyOffsetY: CGFloat = 0
    var patrolRange: CGFloat = 55
    @State private var swing = false
    @State private var searchStart: Date?
    @State private var blinking = false
    @State private var blinkTask: Task<Void, Never>?

    // layout.json 画布 1036×1222，各层中心/尺寸/枢轴（画布坐标）
    private struct Layer {
        let name: String; let w: CGFloat; let h: CGFloat
        let cx: CGFloat; let cy: CGFloat; let px: CGFloat; let py: CGFloat
    }
    private static let glow = Layer(name: "orb-layer-floor-glow", w: 585, h: 110, cx: 518, cy: 1118, px: 518, py: 1118)
    private static let earL = Layer(name: "orb-layer-ear-left", w: 192, h: 280, cx: 338.2, cy: 312.35, px: 377.2, py: 433.25)
    private static let earR = Layer(name: "orb-layer-ear-right", w: 182, h: 282, cx: 694.4, cy: 311.05, px: 659.3, py: 436.5)
    private static let finL = Layer(name: "orb-layer-fin-left", w: 152, h: 133, cx: 136.05, cy: 846, px: 187.4, py: 846)
    private static let finR = Layer(name: "orb-layer-fin-right", w: 143, h: 129, cx: 902.4, cy: 845.35, px: 849.1, py: 846)
    private static let bodyL = Layer(name: "orb-layer-body", w: 728, h: 729, cx: 518.9, cy: 745.25, px: 518.25, py: 1083.25)
    private static let eyes = Layer(name: "orb-layer-eyes-happy", w: 493, h: 146, cx: 520.85, cy: 688.7, px: 521.175, py: 688.7)

    private var searching: Bool { phase == .searching && !compact }

    var body: some View {
        // 巡游用时间轴算（中心起步、0.45s 后幅度渐入），不与
        // repeatForever/phase 动画抢属性；常驻 TimelineView 只暂停
        // 非翻找时的时间轴，避免 if/else 分支切换让飞行/转身动画 snap
        TimelineView(.animation(paused: !searching)) { context in
            content(searching ? patrol(at: context.date) : (x: 0, bobY: 0, microScale: 1))
        }
        .aspectRatio(1036.0 / 1222.0, contentMode: .fit)
        .onAppear { startSwing(); startBlink() }
        .onChange(of: phase) { _, newPhase in
            searchStart = newPhase == .searching ? Date() : nil
            startSwing()
        }
        .onDisappear { blinkTask?.cancel() }
    }

    /// 书架前巡游：左右横移 + 上下 bob + 微缩放同相位（上=远=小、下=近=大）
    private func patrol(at date: Date) -> (x: CGFloat, bobY: CGFloat, microScale: CGFloat) {
        guard let searchStart else { return (0, 0, 1) }
        let t = date.timeIntervalSince(searchStart) - 0.45 // 先转身飞升，再巡游
        guard t > 0 else { return (0, 0, 1) }
        let gate = min(1, t / 0.8)
        let sway = sin(t * 2 * .pi / 4.8) // 巡游全程 4.8s
        let lift = sin(t * 2 * .pi / 2.4) // bob/远近 2.4s
        return (x: patrolRange * gate * sway,
                bobY: -7 * gate * lift,
                microScale: 1 - 0.06 * gate * lift)
    }

    private func content(_ patrol: (x: CGFloat, bobY: CGFloat, microScale: CGFloat)) -> some View {
        GeometryReader { proxy in
            let s = proxy.size.width / 1036
            ZStack {
                // 光晕在球后脚下固定，不跟球飞、不遮脸；飞走时淡掉不剥离成影子
                layer(Self.glow, s, angle: 0)
                    .opacity(searching ? 0.12 : (swing ? 0.95 : 0.65))
                    .scaleEffect(swing ? 1.06 : 0.96, anchor: .bottom)
                Group {
                    layer(Self.earL, s, angle: earAngle(left: true))
                    layer(Self.earR, s, angle: earAngle(left: false))
                    layer(Self.finL, s, angle: finAngle(left: true))
                    layer(Self.finR, s, angle: finAngle(left: false))
                    layer(Self.bodyL, s, angle: 0)
                    eyesLayer(s)
                }
                .scaleEffect(bodyScale, anchor: .bottom)
                .rotationEffect(.degrees(bodyTilt), anchor: .bottom)
                .offset(y: bodyY * proxy.size.width)
                // 转身：Y 轴翻 180° 背对镜头去书架翻找（无背面素材，
                // 过 90° 藏眼睛+分层压暗读作背面；镜像近对称可接受）
                .rotation3DEffect(.degrees(searching ? 180 : 0),
                                  axis: (x: 0, y: 1, z: 0), perspective: 0.55)
                .animation(.easeInOut(duration: 0.55), value: phase)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        // 分层变换互不抢属性：微缩放/巡游（时间轴）→ 飞行缩放/升空（phase）
        .scaleEffect(patrol.microScale, anchor: .center)
        .offset(x: patrol.x, y: patrol.bobY)
        .scaleEffect(searching ? flyScale : 1, anchor: .center)
        .offset(y: searching ? flyOffsetY : 0)
        .animation(.spring(response: 0.65, dampingFraction: 0.85), value: phase)
    }

    private func layer(_ l: Layer, _ s: CGFloat, angle: Double) -> some View {
        Image(l.name)
            .resizable()
            .brightness(searching ? (l.name == Self.bodyL.name ? -0.16 : -0.06) : 0)
            .saturation(searching ? 0.85 : 1)
            .frame(width: l.w * s, height: l.h * s)
            // 枢轴在图内的相对位置，耳朵/鳍绕根部转，不绕图片中心
            .rotationEffect(.degrees(angle),
                            anchor: UnitPoint(x: (l.px - (l.cx - l.w / 2)) / l.w,
                                              y: (l.py - (l.cy - l.h / 2)) / l.h))
            .position(x: l.cx * s, y: l.cy * s)
    }

    private func eyesLayer(_ s: CGFloat) -> some View {
        let name: String
        if blinking {
            name = "orb-layer-eyes-closed"
        } else {
            switch phase {
            case .listening, .searching: name = "orb-layer-eyes-open"
            case .idle, .celebrate, .deliver: name = "orb-layer-eyes-happy"
            }
        }
        let l = Self.eyes
        return Image(name)
            .resizable()
            .frame(width: l.w * s, height: l.h * s)
            .position(x: l.cx * s, y: l.cy * s)
            .opacity(searching ? 0 : 1)
            .animation(.easeInOut(duration: 0.12).delay(0.22), value: phase)
    }

    // MARK: 骨骼姿态（swing 在两端往复，phase 决定幅度）

    private var bodyScale: CGFloat {
        if compact { return 1 }
        switch phase {
        case .searching: return 1 // 远近由飞行 scale+巡游微缩放
        case .celebrate: return swing ? 1.05 : 0.98
        default: return 1
        }
    }
    private var bodyTilt: Double {
        if compact { return 0 }
        switch phase {
        case .searching: return swing ? 3.5 : -3.5 // 背对巡游微倾，不浪
        case .listening: return swing ? 2 : -2
        default: return swing ? 1.5 : -1.5
        }
    }
    private var bodyY: CGFloat {
        if compact { return swing ? -0.02 : 0.02 }
        switch phase {
        case .searching: return 0 // 上下由巡游 bob
        case .celebrate: return swing ? -0.07 : 0
        case .listening: return swing ? -0.03 : 0.01
        default: return swing ? -0.035 : 0.035
        }
    }
    private func earAngle(left: Bool) -> Double {
        let sign: Double = left ? 1 : -1
        if compact { return sign * (swing ? 3 : -3) }
        switch phase {
        case .celebrate: return sign * 30 // 双耳交叉碰撞
        case .deliver: return sign * (swing ? 10 : -4)
        case .searching: return sign * (swing ? 8 : -8)
        case .listening: return sign * -6 // 竖耳聆听
        case .idle: return sign * (swing ? 4 : -4)
        }
    }
    private func finAngle(left: Bool) -> Double {
        let sign: Double = left ? 1 : -1
        if compact { return sign * (swing ? 5 : -5) }
        switch phase {
        case .searching: return sign * (swing ? 24 : -24) // 背对划水翻找
        case .celebrate, .deliver: return sign * -32 // 双鳍上举递书
        case .listening: return sign * (swing ? 8 : -8)
        case .idle: return sign * (swing ? 6 : -6)
        }
    }

    /// phase 切换先无动画复位再起往复，避免 repeatForever 残留叠加
    private func startSwing() {
        var reset = Transaction()
        reset.disablesAnimations = true
        withTransaction(reset) { swing = false }
        let duration: Double
        switch phase {
        case .searching: duration = compact ? 2.4 : 0.75 // 鳍/耳快摆，与巡游解耦
        case .celebrate: duration = 0.45
        case .listening: duration = 1.1
        case .idle, .deliver: duration = 2.4
        }
        withAnimation(.easeInOut(duration: duration).repeatForever(autoreverses: true)) {
            swing = true
        }
    }

    private func startBlink() {
        blinkTask?.cancel()
        blinkTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(3400))
                if Task.isCancelled { break }
                blinking = true
                try? await Task.sleep(for: .milliseconds(160))
                blinking = false
            }
        }
    }
}

private struct OrbWaterRings: View {
    @State private var expand = false
    var body: some View {
        ZStack {
            Ellipse()
                .fill(RadialGradient(colors: [Color.cyan.opacity(0.35), .clear],
                                     center: .center, startRadius: 2, endRadius: 110))
                .frame(width: 240, height: 64)
                .blur(radius: 8)
            // 水波涟漪：扩散椭圆环，固定底部、球后（背景层渲染）
            ForEach(0..<4, id: \.self) { i in
                Ellipse()
                    .stroke(Color(red: 0.47, green: 0.86, blue: 1.0)
                        .opacity((0.70 - Double(i) * 0.16) * (expand ? 0.55 : 1)),
                            lineWidth: 2.2)
                    .frame(width: 190 + CGFloat(i) * 52,
                           height: 50 + CGFloat(i) * 14)
                    .scaleEffect(expand ? 1.14 : 0.92)
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.easeOut(duration: 2.2).repeatForever(autoreverses: false)) {
                expand = true
            }
        }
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
