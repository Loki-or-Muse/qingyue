import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject var store: BookStore
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Bindable private var gs = GlobalSettings.shared
    /// 來源配置管理, 模組 and its pages, and 聚合設定 push `ExploreNavigationRoute` values. A page
    /// opened by `navigationDestination(isPresented:)` on a stack without a path is pushed again on
    /// top of a value pushed after it (模組 reappeared over 測試倉庫), so each is a value.
    /// 模組's 新增模組 (its toolbar), presented from this root: the one place a module is added.
    @StateObject private var moduleFlow = RuleModuleAddFlow()
    @State private var showDownloadManager = false
    @State private var showReplaceRules = false
    @State private var showBackupSync = false
    @State private var showCacheManagement = false
    @State private var showLanServer = false
    @State private var showTTSSettings = false
    @State private var showNetworkSettings = false
    @State private var showAISettings = false
    @State private var showCalibreWireless = false
    @State private var showScreenshotImport = false
    @Environment(\.appDependencies) private var appDependencies
    @State private var showLanguageRestartAlert = false
    #if DEBUG
    @State private var autoOpenDiagnostics = false
    #endif
    private let privacyPolicyURL = URL(string: "https://yuedureader.com/privacy")
    private let userAgreementURL = URL(string: "https://yuedureader.com/terms")
    private let paidTermsURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")
    private let sourceCodeURL = URL(string: "https://github.com/CHANG-JUI-LIN/Yuedu-reader/releases")

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    private var appearanceThemeName: String {
        gs.appearanceTheme(
            for: colorScheme,
            isProActive: subscriptionStore.hasAccess(.readerThemePacks)
        ).localizedName
    }

    var body: some View {
        NavigationStack {
                Form {
                    // 青阅设置首页五入口（2026-12-14 用户拍板）：子项进二级页，
                    // 首页只剩五条。登录卡、反馈中心已删；AI 助手在阅读设置里
                    // （接用户自己的 API，自用版去 Pro 锁）。
                    Section {
                        settingsHomeEntry(
                            icon: "paintpalette.fill",
                            title: localized("外觀主題"),
                            detail: appearanceThemeName
                        ) {
                            AppearanceThemeView()
                        }
                        .accessibilityIdentifier("settings_home_appearance")
                        // The first row measures the form's scroll for the title's fade.
                        .rootTabTitleScrollAnchor()

                        settingsHomeEntry(
                            icon: "books.vertical.fill",
                            title: localized("书源设置"),
                            detail: nil
                        ) {
                            settingsGroupPage(title: localized("书源设置")) {
                                sourceRows
                            }
                        }
                        .accessibilityIdentifier("settings_home_sources")

                        settingsHomeEntry(
                            icon: "text.book.closed.fill",
                            title: localized("阅读设置"),
                            detail: nil
                        ) {
                            settingsGroupPage(title: localized("阅读设置")) {
                                readingRows
                            }
                        }
                        .accessibilityIdentifier("settings_home_reading")

                        settingsHomeEntry(
                            icon: "externaldrive.fill",
                            title: localized("数据管理"),
                            detail: nil
                        ) {
                            settingsGroupPage(title: localized("数据管理")) {
                                dataRows
                            }
                        }
                        .accessibilityIdentifier("settings_home_data")

                        settingsHomeEntry(
                            icon: "info.circle.fill",
                            title: localized("关于青阅"),
                            detail: appVersion
                        ) {
                            AboutSupportView(
                                appVersion: appVersion,
                                privacyPolicyURL: privacyPolicyURL,
                                userAgreementURL: userAgreementURL,
                                paidTermsURL: paidTermsURL,
                                sourceCodeURL: sourceCodeURL
                            )
                        }
                        .accessibilityIdentifier("settings_home_about")
                    }
                    .interfaceSectionSurface()
                }
            .softScrollEdges()
            .themedAppSurface(for: .settings)
            // 标题统一（2026-12-20 qianliu）：与搜索页一致的居中小标题，
            // 不再左上大字；书架/发现无标题（底栏已写明）。
            .rootTabTitle(localized("设置"), onScroll: .minimizesBar, showsTitle: false, centeredTitle: true)
            .toolbar {
                // 右上中/EN：语言从外观里拆出来放首页右上，点选切换，
                // 重开 App 生效（AppleLanguages）。
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            setAppLanguage("zh-Hans")
                        } label: {
                            Label("中文", systemImage: isChineseAppLanguage ? "checkmark" : "character")
                        }
                        Button {
                            setAppLanguage("en")
                        } label: {
                            Label("English", systemImage: isChineseAppLanguage ? "character" : "checkmark")
                        }
                    } label: {
                        Text(isChineseAppLanguage ? "中" : "EN")
                            .font(DSFont.subheadline.weight(.semibold))
                            .foregroundStyle(DSColor.textPrimary)
                    }
                    .accessibilityLabel(localized("語言"))
                    .accessibilityIdentifier("settings_language_toggle")
                }
            }
            .alert(localized("語言"), isPresented: $showLanguageRestartAlert) {
                Button(localized("好"), role: .cancel) {}
            } message: {
                Text(localized("重開青阅後生效"))
            }
            // Back from 外觀主題: its 淺色／深色 preview ends here.
            .onAppear { gs.endAppearanceSlotPreview() }
            // 來源配置管理, 模組 and 聚合設定 are `ExploreNavigationRoute` values, as are 模組's own
            // pages (官方模組, 匯入的模組, a repository, a module). None of them opens a source's
            // page, the one route that goes out to the browser, so this stack has no browser to open.
            .exploreRouteDestinations(openBrowser: { _ in })
            #if DEBUG
            // Screenshot/driver hook: `-open-diagnostics` pushes 診斷紀錄 straight
            // from launch, so its appearance can be inspected without driving the tab bar.
            // Same shape as the
            // `-browser-overlay` launch flags in `yuedu_appApp.init()`, and compiled out
            // of Release.
            .navigationDestination(isPresented: $autoOpenDiagnostics) {
                DiagnosticsView()
            }
            .onAppear {
                let arguments = ProcessInfo.processInfo.arguments
                if arguments.contains("-open-diagnostics") {
                    autoOpenDiagnostics = true
                }
            }
            #endif
            .sheet(isPresented: $showDownloadManager) {
                DownloadManagementView()
                    .environmentObject(store)
            }
            .sheet(isPresented: $showNetworkSettings) {
                NetworkSettingsView()
            }
            .sheet(isPresented: $showAISettings) {
                AISettingsView()
            }
            .sheet(isPresented: $showReplaceRules) {
                ReplaceRuleListView()
            }
            .sheet(isPresented: $showBackupSync) {
                BackupSyncView()
            }
            .sheet(isPresented: $showCacheManagement) {
                CacheManagementView(service: CacheManagementService(coverOwner: store, retentionOwner: store))
            }
            .sheet(isPresented: $showLanServer) {
                LanServerView().environmentObject(store)
            }
            .sheet(isPresented: $showCalibreWireless) {
                AdaptiveSheetContainer(maxWidth: DSLayout.readableListWidth) {
                    NavigationStack {
                        CalibreWirelessView(store: store, service: appDependencies.calibreWireless)
                    }
                }
            }
            .sheet(isPresented: $showScreenshotImport) {
                ScreenshotImportView().environmentObject(store)
            }
            .sheet(isPresented: $showTTSSettings) {
                TTSSettingsView()
            }
            // The only file importer on this root (one per view: SwiftUI presents just one).
            .ruleModuleAddFlow(moduleFlow)
        }
        .environment(\.ruleModuleAddFlow, moduleFlow)
    }

    /// 设置首页一条入口：图标 + 标题 + 可选右侧详情，点进二级页。
    private func settingsHomeEntry<Destination: View>(
        icon: String,
        title: String,
        detail: String?,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack {
                Label(title, systemImage: icon)
                    .foregroundColor(DSColor.textPrimary)
                    .labelStyle(IconConsistentLabelStyle())
                Spacer(minLength: 12)
                if let detail {
                    Text(detail)
                        .font(DSFont.caption)
                        .foregroundColor(DSColor.textSecondary)
                }
            }
        }
    }

    /// 二级设置页：一组子项，和首页同表面同边距。
    private func settingsGroupPage<Rows: View>(
        title: String,
        footer: String? = nil,
        @ViewBuilder rows: @escaping () -> Rows
    ) -> some View {
        Form {
            Section {
                rows()
            } footer: {
                if let footer {
                    Text(footer)
                        .dsSectionFooter()
                }
            }
            .interfaceSectionSurface()
        }
        .softScrollEdges()
        .themedAppSurface(for: .settings)
        .navigationTitle(title)
        .toolbarTitleDisplayMode(.inline)
    }


    @ViewBuilder
    private var sourceRows: some View {
                    // 返回层级修复（2026-12-20）：二级页是 NavigationLink destination
                    // 不在 path 里，path.append 会越过它、返回直跳设置首页。
                    // 改 NavigationLink(value:) 让系统按栈返回上一层。
                    NavigationLink(value: ExploreNavigationRoute.sourceManager) {
                        Label(localized("书源导入"), systemImage: "books.vertical.fill")
                            .foregroundColor(DSColor.textPrimary)
                            .labelStyle(IconConsistentLabelStyle())
                    }
                    .accessibilityIdentifier("settings_sources")

                    // 模組入口隐藏（2026-12-20）：与书源发现重叠，先降级不删代码。

                    NavigationLink {
                        RemoteLibrarySettingsView()
                    } label: {
                        Label(localized("遠端書庫"), systemImage: "server.rack")
                            .foregroundColor(DSColor.textPrimary)
                            .labelStyle(IconConsistentLabelStyle())
                    }
                    .accessibilityIdentifier("settings_remote_libraries")

                    NavigationLink(value: ExploreNavigationRoute.aggregationSettings) {
                        Label(localized("聚合設定"), systemImage: "square.stack.3d.up.fill")
                            .foregroundColor(DSColor.textPrimary)
                            .labelStyle(IconConsistentLabelStyle())
                    }
                    .accessibilityIdentifier("settings_aggregation")

                    DSSettingsRow(
                        icon: "network",
                        title: localized("網路設定"),
                        action: { showNetworkSettings = true }
                    )
    }

    @ViewBuilder
    private var readingRows: some View {
                    DSSettingsRow(
                        icon: "waveform",
                        title: localized("語音朗讀設定"),
                        action: { showTTSSettings = true }
                    )

                    // 青阅自用版：AI 助手直达设置（填自己的 API Key），不走 Pro 付费墙。
                    // Named for what it is — the reader's panel is also called
                    // 「AI 助手」, and someone looking for 人物卡 went here first.
                    DSSettingsRow(
                        icon: "sparkles",
                        title: localized("AI 助手設定"),
                        detail: aiAssistantDetail,
                        action: { showAISettings = true }
                    )

                    DSSettingsRow(
                        icon: "text.magnifyingglass",
                        title: localized("替換規則"),
                        action: { showReplaceRules = true }
                    )

                    // FB-139: pushed, not a sheet like 替換規則 — its file importer needs a
                    // first-level presenter on iOS 17.
                    NavigationLink {
                        TXTTocRuleListView()
                    } label: {
                        Label(localized("TXT 分章規則"), systemImage: "list.number")
                            .foregroundColor(DSColor.textPrimary)
                            .labelStyle(IconConsistentLabelStyle())
                    }
                    .accessibilityIdentifier("settings_txt_toc_rules")
    }

    @ViewBuilder
    private var dataRows: some View {
                    DSSettingsRow(
                        icon: "desktopcomputer",
                        title: localized("電腦傳書"),
                        action: { showCalibreWireless = true }
                    )
                    DSSettingsRow(
                        icon: "text.viewfinder",
                        title: localized("截圖掃描匯入"),
                        action: { showScreenshotImport = true }
                    )
                    NavigationLink {
                        AIBookshelfOrganizerView().environmentObject(store)
                    } label: {
                        Label(localized("AI 整理書架"), systemImage: "sparkles")
                            .foregroundColor(DSColor.textPrimary)
                            .labelStyle(IconConsistentLabelStyle())
                    }
                    DSSettingsRow(
                        icon: "arrow.triangle.2.circlepath",
                        title: localized("備份與同步"),
                        detail: localized("WebDAV、本地备份"),
                        action: { showBackupSync = true }
                    )

                    DSSettingsRow(
                        icon: "arrow.down.circle.fill",
                        title: localized("下載管理"),
                        detail: String(format: localized("%d 本"), downloadedBooksCount),
                        action: { showDownloadManager = true }
                    )

                    DSSettingsRow(
                        icon: "externaldrive.fill",
                        title: localized("快取管理"),
                        action: { showCacheManagement = true }
                    )

                    DSSettingsRow(
                        icon: "wifi",
                        title: localized("局域網服務"),
                        action: { showLanServer = true }
                    )
    }

    private var isChineseAppLanguage: Bool {
        let preferred = UserDefaults.standard.stringArray(forKey: "AppleLanguages")?.first
            ?? Locale.preferredLanguages.first ?? "zh"
        return preferred.hasPrefix("zh")
    }

    private func setAppLanguage(_ code: String) {
        UserDefaults.standard.set([code], forKey: "AppleLanguages")
        showLanguageRestartAlert = true
    }

    private var downloadedBooksCount: Int {
        store.books.filter { $0.isOnline && $0.offlineDownloadState == .available }.count
    }

    /// Says whether AI is usable at a glance. A reader who has not set it up should not have
    /// to open the screen to find that out.
    private var aiAssistantDetail: String {
        AIProviderStore.shared.hasConfiguredProfile ? localized("已啟用") : localized("未設定")
    }

}

private struct AboutSupportView: View {
    @Environment(\.openURL) private var openURL
    @Environment(OnboardingState.self) private var onboarding: OnboardingState?
    let appVersion: String
    let privacyPolicyURL: URL?
    let userAgreementURL: URL?
    let paidTermsURL: URL?
    let sourceCodeURL: URL?

    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    Image("YueduLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 82, height: 82)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 4)

                    Text(localized("青阅"))
                        .font(DSFont.title3.weight(.semibold))
                        .foregroundStyle(DSColor.textPrimary)

                    Text(localized("版本資訊與政策協議"))
                        .font(DSFont.footnote)
                        .foregroundColor(DSColor.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            }
            .interfaceSectionSurface()

            Section(header: Text(localized("版本資訊")).foregroundStyle(DSColor.textSecondary)) {
                HStack {
                    Label(localized("版本"), systemImage: "number")
                        .foregroundColor(DSColor.textPrimary)
                        .labelStyle(IconConsistentLabelStyle())
                    Spacer(minLength: 12)
                    Text(appVersion)
                        .font(DSFont.caption)
                        .foregroundColor(DSColor.textSecondary)
                }

                if let onboarding {
                    actionRow(
                        icon: "hand.wave",
                        title: localized("新手導覽"),
                        detail: localized("再看一次 App 介紹和基本操作"),
                        trailingIcon: "chevron.right"
                    ) {
                        withAnimation(DSAnimation.standard) { onboarding.replay() }
                    }
                    .accessibilityIdentifier("about.onboarding")
                }
            }
            .interfaceSectionSurface()

            Section(header: Text(localized("開放原始碼")).foregroundStyle(DSColor.textSecondary)) {
                actionRow(
                    icon: "chevron.left.forwardslash.chevron.right",
                    title: localized("原始碼與開源授權"),
                    detail: localized("取得本版本對應原始碼與 MPL-2.0 授權"),
                    trailingIcon: "arrow.up.right"
                ) {
                    if let url = sourceCodeURL {
                        openURL(url)
                    }
                }
            }
            .interfaceSectionSurface()

            Section {
                actionRow(
                    icon: "hand.raised.fill",
                    title: localized("隱私權政策"),
                    detail: localized("本機資料、同步與第三方來源說明"),
                    trailingIcon: "arrow.up.right"
                ) {
                    if let url = privacyPolicyURL {
                        openURL(url)
                    }
                }

                actionRow(
                    icon: "doc.text.fill",
                    title: localized("使用者協議"),
                    detail: localized("使用規則、第三方內容與責任邊界"),
                    trailingIcon: "arrow.up.right"
                ) {
                    if let url = userAgreementURL {
                        openURL(url)
                    }
                }

                actionRow(
                    icon: "creditcard.fill",
                    title: localized("付費服務條款"),
                    detail: localized("未來付費功能、訂閱、退款與 Apple 付款規則"),
                    trailingIcon: "arrow.up.right"
                ) {
                    if let url = paidTermsURL {
                        openURL(url)
                    }
                }
            } header: {
                Text(localized("政策與協議"))
                    .foregroundStyle(DSColor.textSecondary)
            } footer: {
                Text(localized("使用來源配置、第三方服務與未來付費功能前，請先閱讀相關條款。"))
                    .dsSectionFooter()
            }
            .interfaceSectionSurface()
        }
        .softScrollEdges()
        .navigationTitle(localized("关于青阅"))
        .toolbarTitleDisplayMode(.inline)
        .themedAppSurface(for: .settings)
    }

    private func actionRow(
        icon: String,
        title: String,
        detail: String,
        trailingIcon: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                // Decorative, as the trailing one: VoiceOver reads the row's title and detail,
                // not the symbols' names.
                Image(systemName: icon)
                    .font(DSFont.fixed(size: 18, weight: .medium))
                    .frame(width: 28, height: 28)
                    .foregroundColor(DSColor.textPrimary)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .foregroundColor(DSColor.textPrimary)
                    Text(detail)
                        .font(DSFont.caption)
                        .foregroundColor(DSColor.textSecondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 12)

                Image(systemName: trailingIcon)
                    .font(DSFont.caption)
                    .foregroundColor(DSColor.textSecondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
    }
}

#Preview {
    SettingsView()
        .environmentObject(BookStore())
        .environmentObject(SubscriptionStore.shared)
}
