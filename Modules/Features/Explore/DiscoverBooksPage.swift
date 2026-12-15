import SwiftUI
import UIKit

// 青阅发现页（书籍版，2026-12-15 用户拍板）：复刻映匣发现页——榜单前八
// 大图轮播（封面 backdrop 染色 + 书名/作者/简介，映匣 Discover 参数），
// 下面横排同榜单。数据源用青阅自带书源发现通道（DiscoverViewModel），
// 不接豆瓣；右上菜单可切换书源与榜单分类，选择持久化。点书进详情加书架。

struct DiscoverBooksPage: View {
    @ObservedObject private var sourceStore = BookSourceStore.shared
    @AppStorage("discover.books.sourceURL") private var selectedSourceURL = ""
    @AppStorage("discover.books.categoryKey") private var selectedCategoryKey = ""

    private var sources: [BookSource] {
        // 不看 enabledExplore 开关：起点等源常关着，过滤掉就进不去；
        // 只要启用且有 exploreUrl 就能进发现页。
        sourceStore.sources.filter {
            $0.enabled && $0.exploreUrl.contains(where: { !$0.isWhitespace })
        }
    }

    private var source: BookSource? {
        sources.first { $0.bookSourceUrl == selectedSourceURL } ?? sources.first
    }

    var body: some View {
        NavigationStack {
            Group {
                if let source {
                    DiscoverBooksContent(
                        source: source,
                        sources: sources,
                        selectedSourceURL: $selectedSourceURL,
                        selectedCategoryKey: $selectedCategoryKey
                    )
                    .id(source.bookSourceUrl)
                } else {
                    ContentUnavailableView {
                        Label(localized("发现"), systemImage: "compass")
                    } description: {
                        Text(localized("暂无带发现页的书源，导入书源后这里会出现榜单"))
                    }
                    .themedAppSurface(for: .global)
                }
            }
            .rootTabTitleScrollAnchor()
            .rootTabTitle(localized("发现"), onScroll: .minimizesBar, showsTitle: false)
            .exploreRouteDestinations(openBrowser: { _ in })
        }
    }
}

private struct DiscoverBooksContent: View {
    let source: BookSource
    let sources: [BookSource]
    @Binding var selectedSourceURL: String
    @Binding var selectedCategoryKey: String

    @StateObject private var model: DiscoverViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var selectedID: UUID?
    @State private var artworks: [UUID: HeroArtwork.Artwork] = [:]
    @State private var pushedBook: OnlineBook?
    @State private var showSwitcher = false
    @State private var sourceQuery = ""
    @State private var railShownCount = 24
    /// 下拉伸缩/模糊联动与书架 Hero 同一套（ShelfHeroScrollState）。
    @StateObject private var heroScroll = ShelfHeroScrollState()
    /// 常用源收藏置顶（逗号分隔 URL）。
    @AppStorage("discover.books.pinnedSourceURLs") private var pinnedSourceURLs = ""

    init(source: BookSource, sources: [BookSource],
         selectedSourceURL: Binding<String>, selectedCategoryKey: Binding<String>) {
        self.source = source
        self.sources = sources
        _selectedSourceURL = selectedSourceURL
        _selectedCategoryKey = selectedCategoryKey
        _model = StateObject(wrappedValue: DiscoverViewModel(source: source))
    }

    /// 当前榜单：用户选过的分类优先，否则第一个榜单类（ranked），再否则第一个分类。
    private var section: DiscoverShowcaseSection? {
        model.sections.first { $0.item.stableKey == selectedCategoryKey }
            ?? model.sections.first { $0.style == .ranked }
            ?? model.sections.first
    }

    private var topBooks: [DiscoverBookDisplay] {
        Array((section?.books ?? []).prefix(8))
    }

    private var selectedBook: DiscoverBookDisplay? {
        topBooks.first { $0.id == selectedID } ?? topBooks.first
    }

    private var paint: CoverTint.RGB? {
        selectedBook.flatMap { artworks[$0.id] }?.paint
    }

    private var isLightPage: Bool {
        selectedBook.flatMap { artworks[$0.id] }?.isLightPage ?? true
    }

    var body: some View {
        GeometryReader { proxy in
            // 映匣 DiscoverLayout.heroHeight：宽 < 600 时 width×1.5。
            let heroHeight = min(proxy.size.width * 1.5, 640)
            ScrollView {
                VStack(alignment: .leading, spacing: 30) {
                    if !topBooks.isEmpty, let section {
                        hero(section: section, width: proxy.size.width, height: heroHeight)
                        rail(section: section)
                    } else {
                        stateView
                            .frame(width: proxy.size.width, height: heroHeight)
                    }
                }
                .padding(.bottom, 110)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.always, axes: .vertical)
            .coordinateSpace(.named("discover-hero-scroll"))
            .modifier(HeroScrollGeometryReporter { offset in
                heroScroll.update(offset: offset, heroHeight: heroHeight)
            })
            .onPreferenceChange(DiscoverHeroOffsetKey.self) { minY in
                if #unavailable(iOS 18.0) {
                    heroScroll.update(offset: -minY, heroHeight: heroHeight)
                }
            }
            .ignoresSafeArea(edges: .top)
            .background(alignment: .top) {
                // 映匣/Hero 架构：backdrop 在 ScrollView 之外钉顶，下拉整图
                // 等比缩放顶边不动、模糊独立层同系数联动，不再断边露底。
                if !topBooks.isEmpty, let section {
                    backdrop(section: section, width: proxy.size.width, height: heroHeight)
                        .ignoresSafeArea(.container, edges: .top)
                }
            }
            .background {
                if let paint { paint.color.ignoresSafeArea() }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: paint)
            .refreshable { model.reload(forceRefresh: true) }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { switcherMenu }
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .navigationDestination(item: $pushedBook) { book in
            OnlineBookDetailDestination(.book(book))
        }
        .onAppear {
            if model.sections.isEmpty { model.reload() }
            loadSelectedSection()
        }
        .onChange(of: model.sections.map(\.id)) { _, _ in loadSelectedSection() }
        .onChange(of: selectedCategoryKey) { _, _ in
            selectedID = nil
            railShownCount = 24
            loadSelectedSection()
        }
        .onChange(of: topBooks.map(\.id)) { _, ids in
            if selectedID == nil || !ids.contains(selectedID!) {
                selectedID = ids.first
            }
        }
    }

    private func loadSelectedSection() {
        if let section { model.loadSection(section.id) }
    }

    // MARK: - 轮播（映匣 backdrop + 透明 pager 页）

    private func hero(section: DiscoverShowcaseSection, width: CGFloat, height: CGFloat) -> some View {
        ZStack(alignment: .top) {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(topBooks) { display in
                        page(display: display, section: section, width: width, height: height)
                            .containerRelativeFrame(.horizontal)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $selectedID, anchor: .center)
            .scrollIndicators(.hidden)
            if topBooks.count > 1 {
                dots.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 8)
            }
        }
        .frame(width: width, height: height)
        .background {
            GeometryReader { geo in
                Color.clear.preference(
                    key: DiscoverHeroOffsetKey.self,
                    value: geo.frame(in: .named("discover-hero-scroll")).minY
                )
            }
        }
    }

    @ViewBuilder
    private func backdrop(section: DiscoverShowcaseSection, width: CGFloat, height: CGFloat) -> some View {
        let display = selectedBook
        let artwork = display.flatMap { artworks[$0.id] }
        ZStack(alignment: .top) {
          ZStack(alignment: .top) {
            (artwork?.paint ?? CoverTint.RGB(red: 0.93, green: 0.95, blue: 0.94)).color
            if let baked = artwork?.bakedImage {
                Image(uiImage: baked)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipped()
            } else if let display {
                BookCoverImage(
                    coverURL: display.book.coverUrl,
                    title: display.book.name,
                    author: display.book.author,
                    sourceBaseURL: section.coverBaseURL,
                    sourceHeaders: section.coverHeaders,
                    sourceID: source.id
                )
                .frame(width: width, height: height * 0.62)
                .clipped()
                .frame(width: width, height: height, alignment: .top)
            }
          }
          .frame(width: width, height: height)
          .clipped()
          .modifier(HeroBackdropParallax(state: heroScroll, height: height))
          // 顶部模糊独立层（同 Hero）：图上方、不进 clipped/parallax，
          // 下拉同系数锚顶联动缩放，渐溶带随图长不断层。
          topBlur
            .modifier(HeroBlurLinkedScale(state: heroScroll, height: height))
        }
        .frame(width: width, height: height)
        .id(display?.id)
        .transition(.opacity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: selectedID)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var topBlur: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(.ultraThinMaterial)
                .frame(height: 118)
                .mask {
                    LinearGradient(stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.45),
                        .init(color: .black.opacity(0), location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                }
                .overlay {
                    LinearGradient(
                        colors: [
                            (isLightPage ? Color.white : Color.black).opacity(0.30),
                            (isLightPage ? Color.white : Color.black).opacity(0),
                        ],
                        startPoint: .top, endPoint: .bottom
                    )
                }
            Spacer(minLength: 0)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func page(display: DiscoverBookDisplay, section: DiscoverShowcaseSection,
                      width: CGFloat, height: CGFloat) -> some View {
        let ink = isLightPageFor(display) ? Color(red: 0x23 / 255, green: 0x42 / 255, blue: 0x3A / 255) : Color.white
        return ZStack(alignment: .bottom) {
            // 隐藏封面加载器：回报图片算 paint/烤图给 backdrop，本页透明。
            DiscoverCoverLoader(display: display, section: section, sourceID: source.id,
                                size: CGSize(width: width, height: height)) { artwork in
                artworks[display.id] = artwork
            }
            .frame(width: width, height: height)
            .opacity(0.001)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            VStack(spacing: 0) {
                Text([display.book.kind, display.book.author].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 14))
                    .foregroundStyle(ink.opacity(0.85))
                    .lineLimit(1)
                Text(display.book.name)
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(ink)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .frame(width: width * 0.8)
                    .padding(.top, 10)
                if !display.intro.isEmpty {
                    Text(display.intro)
                        .font(.system(size: 15))
                        .foregroundStyle(ink.opacity(0.9))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .frame(width: width * 0.86)
                        .padding(.top, 12)
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 44)
            .frame(maxWidth: .infinity)
        }
        .frame(width: width, height: height)
        .contentShape(Rectangle())
        .onTapGesture { pushedBook = display.book }
        .accessibilityLabel(display.book.name)
    }

    private func isLightPageFor(_ display: DiscoverBookDisplay) -> Bool {
        artworks[display.id]?.isLightPage ?? true
    }

    private var dots: some View {
        HStack(spacing: 0) {
            ForEach(topBooks) { display in
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.35)) {
                        selectedID = display.id
                    }
                } label: {
                    Circle()
                        .fill((isLightPage ? Color.black : Color.white)
                            .opacity(display.id == selectedBook?.id ? 1 : 0.3))
                        .frame(width: 7, height: 7)
                        .frame(width: 18, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(display.book.name)
            }
        }
    }

    // MARK: - 横排（映匣 DiscoverLayout：gutter 17 / spacing 13 / 封面宽 116）

    private func rail(section: DiscoverShowcaseSection) -> some View {
        let ink = isLightPage ? Color.black : Color.white
        let shown = Array(section.books.prefix(railShownCount))
        return VStack(alignment: .leading, spacing: 0) {
            Text(section.title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ink)
                .padding(.horizontal, 17)
                .frame(height: 32, alignment: .top)
            // 全部书籍网格下滑分页：先 24 本，滑到底自动加 24。
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 13, alignment: .top), count: 3),
                spacing: 18
            ) {
                ForEach(shown) { display in
                    NavigationLink(value: ExploreNavigationRoute.book(display.book)) {
                        VStack(alignment: .leading, spacing: 0) {
                            DiscoverCover(display: display, section: section,
                                          size: CGSize(width: 116, height: 174))
                            Text(display.book.name)
                                .font(.system(size: 13))
                                .foregroundStyle(ink)
                                .lineLimit(1)
                                .padding(.top, 6)
                            Text(display.book.author.isEmpty ? " " : display.book.author)
                                .font(.system(size: 11, design: .rounded))
                                .foregroundStyle(ink.opacity(0.56))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .onAppear {
                        if display.id == shown.last?.id {
                            if railShownCount < section.books.count || section.hasMore {
                                railShownCount += 24
                            } else {
                                model.loadMoreSection(section.id)
                                railShownCount += 24
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 17)
            if railShownCount < section.books.count || section.hasMore {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            }
        }
    }

    // MARK: - 状态 / 切换

    @ViewBuilder
    private var stateView: some View {
        if model.isLoadingItems || section?.phase == .loading || section?.phase == .idle {
            ProgressView(localized("榜单加载中…"))
        } else if section?.phase == .failed {
            ContentUnavailableView {
                Label(localized("榜单加载失败"), systemImage: "wifi.slash")
            } description: {
                Text(section?.errorReason ?? localized("换个书源或榜单试试"))
            } actions: {
                Button(localized("重试")) {
                    if let section { model.retrySection(section.id) }
                }
            }
        } else {
            ContentUnavailableView {
                Label(localized("发现"), systemImage: "compass")
            } description: {
                Text(model.exploreError ?? localized("这个书源暂时没有榜单内容，换个书源试试"))
            }
        }
    }

    private var switcherMenu: some View {
        Button { showSwitcher = true } label: {
            Image(systemName: "slider.horizontal.3")
        }
        .accessibilityLabel(localized("切换书源与榜单"))
        .sheet(isPresented: $showSwitcher) { switcherSheet }
    }

    /// 切源页：源太多加搜索框（输起点即筛），下方榜单分类。
    private var switcherSheet: some View {
        NavigationStack {
            List {
                if !pinnedSources.isEmpty {
                    Section(localized("常用")) {
                        ForEach(pinnedSources, id: \.bookSourceUrl) { candidate in
                            sourceRow(candidate)
                        }
                    }
                }
                Section(localized("书源")) {
                    ForEach(filteredSources, id: \.bookSourceUrl) { candidate in
                        sourceRow(candidate)
                    }
                }
                if !model.sections.isEmpty {
                    Section(localized("榜单")) {
                        ForEach(model.sections) { candidate in
                            Button {
                                selectedCategoryKey = candidate.item.stableKey
                                showSwitcher = false
                            } label: {
                                HStack {
                                    Text(candidate.title)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if candidate.id == section?.id {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $sourceQuery,
                        prompt: localized("搜索书源，如起点"))
            .navigationTitle(localized("切换书源与榜单"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }

    private var pinnedURLs: [String] {
        pinnedSourceURLs.split(separator: ",").map(String.init)
    }
    private var pinnedSources: [BookSource] {
        pinnedURLs.compactMap { url in sources.first { $0.bookSourceUrl == url } }
    }

    private func sourceRow(_ candidate: BookSource) -> some View {
        Button {
            selectedCategoryKey = ""
            selectedSourceURL = candidate.bookSourceUrl
            showSwitcher = false
        } label: {
            HStack {
                Text(candidate.bookSourceName)
                    .foregroundStyle(.primary)
                Spacer()
                if candidate.bookSourceUrl == source.bookSourceUrl {
                    Image(systemName: "checkmark")
                }
            }
        }
        .swipeActions(edge: .leading) {
            let pinned = pinnedURLs.contains(candidate.bookSourceUrl)
            Button {
                togglePin(candidate)
            } label: {
                Label(localized(pinned ? "取消置顶" : "置顶"),
                      systemImage: pinned ? "pin.slash" : "pin")
            }
            .tint(.orange)
        }
        .contextMenu {
            Button {
                togglePin(candidate)
            } label: {
                Label(localized(pinnedURLs.contains(candidate.bookSourceUrl) ? "取消置顶" : "置顶常用"),
                      systemImage: "pin")
            }
        }
    }

    private func togglePin(_ candidate: BookSource) {
        var urls = pinnedURLs
        if let index = urls.firstIndex(of: candidate.bookSourceUrl) {
            urls.remove(at: index)
        } else {
            urls.insert(candidate.bookSourceUrl, at: 0)
        }
        pinnedSourceURLs = urls.joined(separator: ",")
    }

    private var filteredSources: [BookSource] {
        let query = sourceQuery.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return sources }
        return sources.filter {
            $0.bookSourceName.localizedCaseInsensitiveContains(query)
                || $0.bookSourceUrl.localizedCaseInsensitiveContains(query)
        }
    }
}

/// 隐藏封面加载器：BookCoverImage 回报图片后算 Hero 素材（与书架同配方）。
private struct DiscoverCoverLoader: View {
    let display: DiscoverBookDisplay
    let section: DiscoverShowcaseSection
    var sourceID: UUID? = nil
    let size: CGSize
    var onArtworkReady: (HeroArtwork.Artwork) -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var coverImage: UIImage?

    var body: some View {
        BookCoverImage(
            coverURL: display.book.coverUrl,
            title: display.book.name,
            author: display.book.author,
            sourceBaseURL: section.coverBaseURL,
            sourceHeaders: section.coverHeaders,
            sourceID: sourceID
        )
        .environment(\.coverImageObserver, CoverImageBindingObserver(image: $coverImage))
        .task(id: coverImage.map(ObjectIdentifier.init)) {
            guard let coverImage, size.width > 1, size.height > 1 else { return }
            let key = "discover|\(display.book.coverUrl)|\(Int(size.width))x\(Int(size.height))"
            if let cached = HeroArtwork.cached(key: key) {
                onArtworkReady(cached)
                return
            }
            let made = await HeroArtwork.artwork(
                key: key, cover: coverImage, targetSize: size,
                reduceTransparency: reduceTransparency
            )
            guard !Task.isCancelled else { return }
            onArtworkReady(made)
        }
    }
}


/// iOS 17 兜底：Hero 顶部在滚动坐标系的位置。
private struct DiscoverHeroOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}
