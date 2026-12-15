import Combine
import SwiftUI
import UIKit

// 青阅 1.0 书架 Hero 轮播（2026-12-14 用户拍板：与映匣一模一样）。
//
// 版式借鉴映匣 WatchNow：封面通栏铺满上半屏、下部雾化溶入主色 paint、整页坐
// paint、白字大标题（浅色 paint 切深字）、进度一行、继续大胶囊按钮、自绘圆点。
// 取色投票 + 雾化烤图配方在 HeroArtwork.swift，本文件只做版式与轮播。
//
// 只吃数据和回调，不碰 store：调用方（下一步 HomeView）传最近阅读前 5 本、
// Hero 区高度，并接 onContinue（调 openBook）与 onSelectionChange（整页染色）。
//
// 待补（下一步 HomeView 接线时）：滑动中途整页交叉换色——需读内层 scroll
// offset 插值相邻两本 paint。iOS 17 的 onScrollGeometryChange 守卫与外层
// 纵向滚动合并一起做；本版先「选中即换色」，不写半成品插值。

/// Hero 纵向滚动偏移（映匣 DiscoverBackdrop 同款）：封面以 0.78 倍速跟随
/// 页面上滑（相对内容 +0.22 视差）、过 45% 高度后渐隐溶入 paint、下拉时
/// 锚定顶边拉伸。只有封面层观察它，滚动不重绘整页。
@MainActor
final class ShelfHeroScrollState: ObservableObject {
    @Published private(set) var offset: CGFloat = 0
    func update(offset: CGFloat, heroHeight: CGFloat) {
        // 过 Hero 底边后停住，网格滚动不再驱动封面（映匣同款截断）。
        let clamped = min(max(offset, -220), heroHeight)
        if clamped != self.offset { self.offset = clamped }
    }
}

/// 书架 Hero 轮播：横向分页滑最近在读的几本（调用方最多传 5 本）。
struct ShelfHeroView: View {
    let books: [ReadingBook]
    /// Hero 区高度（约 2/3 屏），由调用方按可用空间给，折叠动画也归调用方。
    let height: CGFloat
    var scrollState: ShelfHeroScrollState? = nil
    /// 点「继续读」：调用方调 HomeView.openBook，本视图不自己开书。
    var onContinue: (ReadingBook) -> Void
    /// 当前选中书与其素材（paint / 明暗）变化时报给父视图做整页染色；
    /// 素材未算好时 artwork 为 nil，父视图先保持上一色或主题底。
    var onSelectionChange: (ReadingBook?, HeroArtwork.Artwork?) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedID: UUID?
    /// 各本已算好的素材，按 book.id 存；选中本的 paint 由此上报。
    @State private var artworks: [UUID: HeroArtwork.Artwork] = [:]

    private var selectedBook: ReadingBook? {
        books.first { $0.id == selectedID } ?? books.first
    }

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(books) { book in
                    ShelfHeroPage(
                        book: book,
                        height: height,
                        scrollState: scrollState,
                        artwork: artworks[book.id],
                        onArtworkReady: { artwork in
                            artworks[book.id] = artwork
                            if book.id == selectedBook?.id { reportSelection() }
                        },
                        onContinue: { onContinue(book) }
                    )
                    .containerRelativeFrame(.horizontal)
                    // VoiceOver 只读当前页，翻页靠圆点按钮（同 shelfPager 的做法）。
                    .accessibilityHidden(book.id != selectedBook?.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $selectedID, anchor: .center)
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(height: height)
        .overlay(alignment: .bottom) {
            if books.count > 1 {
                pageDots
                    .padding(.bottom, 8)
            }
        }
        .onAppear {
            if selectedID == nil || !books.contains(where: { $0.id == selectedID }) {
                selectedID = books.first?.id
            }
            reportSelection()
        }
        .onChange(of: selectedID) { _, _ in reportSelection() }
        .onChange(of: books.map(\.id)) { _, ids in
            // 轮播池变化（读完一本、移出继续阅读）：选中本不在池里就回第一本。
            if let selectedID, !ids.contains(selectedID) {
                self.selectedID = ids.first
            }
            artworks = artworks.filter { ids.contains($0.key) }
            reportSelection()
        }
    }

    private func reportSelection() {
        let book = selectedBook
        onSelectionChange(book, book.flatMap { artworks[$0.id] })
    }

    /// 自绘圆点：颜色随当前 paint 明暗；点按切页，也是横滑与分组 pager
    /// 手势打架时的备选切页方式（方案五·2，真机验证后定）。
    private var pageDots: some View {
        let isLight = selectedBook.flatMap { artworks[$0.id] }?.isLightPage ?? false
        let dotColor = isLight ? ShelfHeroStyle.darkText : Color.white
        return HStack(spacing: 0) {
            ForEach(books) { book in
                let isSelected = book.id == selectedBook?.id
                Button {
                    withAnimation(reduceMotion ? nil : DSAnimation.standard) {
                        selectedID = book.id
                    }
                } label: {
                    Circle()
                        .fill(dotColor.opacity(isSelected ? 1 : 0.3))
                        .frame(width: 7, height: 7)
                        .frame(width: 18, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(book.title)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .animation(reduceMotion ? nil : DSAnimation.standard, value: selectedID)
    }
}

// MARK: - 单本 Hero 页

/// 一本书的 Hero 页：烤图通栏 + 白字（浅色 paint 深字）书名/作者/已读% +
/// 继续读大按钮。封面图经现有封面管线取得（BookshelfCoverStyle.artwork +
/// coverImageObserver 回报），与网格同源，不另开加载路径。
private struct ShelfHeroPage: View {
    let book: ReadingBook
    let height: CGFloat
    var scrollState: ShelfHeroScrollState? = nil
    let artwork: HeroArtwork.Artwork?
    var onArtworkReady: (HeroArtwork.Artwork) -> Void
    var onContinue: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 封面管线回报的当前封面图（自有/默认/生成封面都走这一条）。
    @State private var coverImage: UIImage?

    /// 素材未就绪时先坐占位灰、白字，算好后换 paint（映匣同款占位思路）。
    private var paint: CoverTint.RGB { artwork?.paint ?? CoverTint.placeholder }
    private var isLightPage: Bool { artwork?.isLightPage ?? false }
    private var primaryText: Color { isLightPage ? ShelfHeroStyle.darkText : .white }
    private var secondaryText: Color { primaryText.opacity(0.75) }

    var body: some View {
        GeometryReader { proxy in
            let size = CGSize(width: proxy.size.width, height: height)
            ZStack(alignment: .bottomLeading) {
                // 本页自己的 paint 底：横滑时每页带自己的色，整页底由父视图
                // 按选中本染，两者在选中页上同色、无缝。
                paint.color
                if let scrollState {
                    ParallaxCover(state: scrollState, height: height) { coverLayer(size: size) }
                } else {
                    coverLayer(size: size)
                }
                // 顶部模糊（用户 2026-12-15）：状态栏/按钮区封面渐变模糊，
                // 向下溶回清晰封面，不留色带边；再罩一层同明暗渐变保可读。
                VStack(spacing: 0) {
                    // 模糊范围照映匣克制：只罩状态栏+右上圆钮区（约 118pt），
                    // 上段实糊、下段渐溶，封面主体保持清晰。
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
                content
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .task(id: ArtworkTaskID(
                cover: coverImage.map(ObjectIdentifier.init),
                width: Int(size.width), height: Int(size.height),
                reduceTransparency: reduceTransparency
            )) {
                await computeArtwork(targetSize: size)
            }
        }
        .frame(height: height)
    }

    /// 烤图层。封面管线视图常驻底层：既是烤图未就绪时的占位画面，
    /// 也负责把封面图回报上来供取色/烤图（coverImageObserver）。
    @ViewBuilder
    private func coverView(size: CGSize) -> some View {
        BookshelfCoverStyle.artwork(
            for: book, colorScheme: colorScheme, displaySize: size
        )
        .environment(\.coverImageObserver, CoverImageBindingObserver(image: $coverImage))
    }

    @ViewBuilder
    private func coverLayer(size: CGSize) -> some View {
        if reduceTransparency {
            // 降级：不烤雾，封面完整显示在上部，下部 paint 纯色承托文字。
            coverView(size: size)
                .frame(width: size.width, height: size.height * 0.62)
                .clipped()
                .frame(width: size.width, height: size.height, alignment: .top)
                .accessibilityHidden(true)
        } else {
            ZStack {
                coverView(size: size)
                    .frame(width: size.width, height: size.height)
                    .clipped()
                if let baked = artwork?.bakedImage {
                    Image(uiImage: baked)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size.width, height: size.height)
                        .clipped()
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : DSAnimation.standard,
                       value: artwork?.bakedImage.map(ObjectIdentifier.init))
            .accessibilityHidden(true)
        }
    }

    /// 映匣版式：居中书名（收至 27pt、两行、长名自动缩小）→ 作者 · 已读%
    /// 一行小字 → 短胶囊继续按钮（进度环在钮内）。底部留圆点区。
    private var content: some View {
        VStack(spacing: 0) {
            Text(book.title)
                .font(DSFont.fixed(size: 27, weight: .bold))
                .foregroundStyle(primaryText)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.6)
                .frame(width: 320)
            Text(subtitleLine)
                .font(DSFont.fixed(size: 14))
                .foregroundStyle(secondaryText)
                .lineLimit(1)
                .padding(.top, 12)
            continueButton
                .padding(.top, 18)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 44)
        .frame(maxWidth: .infinity)
    }

    private var subtitleLine: String {
        let progress = book.currentPosition >= 0.99
            ? localized("已读完")
            : localized("已读") + " \(Int(book.currentPosition * 100))%"
        return [book.author, progress].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// 继续读短胶囊（映匣 Resume 同款）：居中、只包住文字，进度环在钮内
    /// 代替进度条；深色页白底深字，浅色页反转保对比。
    private var continueButton: some View {
        Button(action: onContinue) {
            HStack(spacing: 8) {
                let ink = isLightPage ? Color.white : ShelfHeroStyle.darkText
                ZStack {
                    Circle().stroke(ink.opacity(0.25), lineWidth: 3)
                    Circle()
                        .trim(from: 0, to: min(1, max(0.03, book.currentPosition)))
                        .stroke(ink, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 16, height: 16)
                Text(localized("继续读"))
            }
            .font(DSFont.headline)
            .foregroundStyle(isLightPage ? Color.white : ShelfHeroStyle.darkText)
            .padding(.horizontal, 26)
            .frame(height: 50)
            .background(isLightPage ? ShelfHeroStyle.darkText : Color.white,
                        in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(localized("继续读") + "《\(book.title)》")
        .accessibilityValue(subtitleLine)
    }

    private struct ArtworkTaskID: Hashable {
        var cover: ObjectIdentifier?
        var width: Int
        var height: Int
        var reduceTransparency: Bool
    }

    /// 封面图到手（或尺寸/降级开关变化）后离主线程算素材并上报。
    /// cache key 带封面标识，换封面自动失效；带尺寸与降级标记，
    /// 免得旋转/开关 Reduce Transparency 后吃到旧烤图。
    private func computeArtwork(targetSize: CGSize) async {
        guard let coverImage, targetSize.width > 1, targetSize.height > 1 else { return }
        let key = [
            book.id.uuidString,
            book.coverImagePath ?? "",
            book.customCoverUrl ?? "",
            book.coverUrl ?? "",
            "\(Int(targetSize.width))x\(Int(targetSize.height))",
            reduceTransparency ? "rt" : "fog",
        ].joined(separator: "|")
        if let cached = HeroArtwork.cached(key: key) {
            onArtworkReady(cached)
            return
        }
        let made = await HeroArtwork.artwork(
            key: key, cover: coverImage, targetSize: targetSize,
            reduceTransparency: reduceTransparency
        )
        guard !Task.isCancelled else { return }
        onArtworkReady(made)
    }
}

/// 封面视差层：只观察滚动偏移（映匣 DiscoverBackdrop 参数）——上滑时封面
/// 以 0.78 倍速跟随、过 45% 高度渐隐；下拉锚顶拉伸、顶边钉住。
private struct ParallaxCover<Content: View>: View {
    @ObservedObject var state: ShelfHeroScrollState
    let height: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        let offset = state.offset
        content()
            .scaleEffect(offset < 0 ? 1 + (-offset) / max(height, 1) : 1, anchor: .top)
            .offset(y: offset < 0 ? offset : offset * 0.22)
            .opacity(offset <= 0 ? 1
                     : max(0, 1 - max(0, offset - height * 0.45) / (height * 0.55)))
    }
}

// MARK: - 折叠续读条

/// 滚动折叠后常驻顶部的续读条：小封面 + 书名 + 已读% + 小「继续」，
/// 玻璃底随 paint 明暗换装（规范九）。下一步 HomeView 折叠时挂
/// safeAreaInset / overlay，书传当前选中本。
struct ShelfContinueStrip: View {
    let book: ReadingBook
    /// 当前 paint；nil（素材未就绪）时走中性玻璃 + 系统字色。
    var paint: CoverTint.RGB?
    var onContinue: (ReadingBook) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var isLightPage: Bool {
        paint.map { CoverTint.luminance($0) >= 0.58 } ?? (colorScheme == .light)
    }
    private var primaryText: Color {
        paint == nil ? DSColor.textPrimary
            : (isLightPage ? ShelfHeroStyle.darkText : .white)
    }
    private var secondaryText: Color { primaryText.opacity(0.72) }

    var body: some View {
        Button { onContinue(book) } label: {
            HStack(spacing: DSSpacing.md) {
                BookshelfCoverStyle.artwork(
                    for: book, colorScheme: colorScheme,
                    displaySize: CGSize(width: 34, height: 51)
                )
                .frame(width: 34, height: 51)
                .clipShape(RoundedRectangle(cornerRadius: DSRadius.sm, style: .continuous))
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                    Text(book.title)
                        .font(DSFont.subheadline.weight(.semibold))
                        .foregroundStyle(primaryText)
                        .lineLimit(1)
                    Text(book.currentPosition >= 0.99
                         ? localized("已读完")
                         : localized("已读") + " \(Int(book.currentPosition * 100))%")
                        .font(DSFont.caption)
                        .monospacedDigit()
                        .foregroundStyle(secondaryText)
                }
                Spacer(minLength: DSSpacing.sm)
                // 小「继续」玻璃 pill（规范五：高 32，13pt）。
                Text(localized("继续"))
                    .font(DSFont.fixed(size: 13, weight: .semibold))
                    .foregroundStyle(primaryText)
                    .padding(.horizontal, DSSpacing.md)
                    .frame(height: 32)
                    .background(primaryText.opacity(0.16), in: Capsule())
            }
            .padding(.horizontal, DSSpacing.md)
            .padding(.vertical, DSSpacing.sm)
            .background { stripBackground }
            .contentShape(RoundedRectangle(cornerRadius: DSRadius.xl, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(localized("继续读") + "《\(book.title)》")
    }

    /// 玻璃底：材质 + paint 薄染 + 1px 高光边；Reduce Transparency 时
    /// 降级不透明底（规范四），不许半透明糊字。
    @ViewBuilder
    private var stripBackground: some View {
        let shape = RoundedRectangle(cornerRadius: DSRadius.xl, style: .continuous)
        if reduceTransparency {
            shape.fill(paint?.color ?? DSColor.surface)
                .overlay { shape.strokeBorder(DSColor.separator, lineWidth: 1) }
        } else {
            shape.fill(.ultraThinMaterial)
                .overlay {
                    if let paint { shape.fill(paint.color.opacity(0.35)) }
                }
                .overlay {
                    shape.strokeBorder(primaryText.opacity(0.18), lineWidth: 1)
                }
        }
    }
}

// MARK: - 共用样式

private enum ShelfHeroStyle {
    /// 浅色 paint 页的深字（设计规范 1.2 text.primary / 1.4 素白兜底字色）。
    static let darkText = Color(red: 0x23 / 255, green: 0x42 / 255, blue: 0x3A / 255)
}

#if DEBUG
#Preview("书架 Hero") {
    ShelfHeroView(
        books: [
            ReadingBook(title: "归零拾荒人", author: "陈情难缺", contentFilename: "a.txt"),
            ReadingBook(title: "宿命之环", author: "爱潜水的乌贼", contentFilename: "b.txt"),
        ],
        height: 560,
        onContinue: { _ in }, onSelectionChange: { _, _ in }
    )
}

#Preview("续读条") {
    ShelfContinueStrip(
        book: ReadingBook(title: "归零拾荒人", author: "陈情难缺", contentFilename: "a.txt"),
        paint: CoverTint.RGB(red: 0.12, green: 0.30, blue: 0.27),
        onContinue: { _ in }
    )
    .padding()
}
#endif
