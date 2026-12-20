import SwiftUI

/// 多源补章的可见状态行（详情页）：进度、来源、仍缺数一目了然，
/// 可暂停/继续。不弹窗、不打断阅读——做了就得让人看见，靠的是这一行
/// 和阅读器菜单栏的小 pill（`MultiSourceCompletionReaderPill`）。
struct MultiSourceCompletionStatusView: View {
    let bookId: UUID
    /// 手动继续需要带目录的书快照，由详情页提供。
    let onResume: () -> Void
    @ObservedObject private var coordinator = MultiSourceCompletionCoordinator.shared

    var body: some View {
        if let status = coordinator.status(for: bookId) {
            VStack(alignment: .leading, spacing: DSSpacing.sm) {
                HStack(spacing: DSSpacing.sm) {
                    Image(systemName: iconName(for: status.phase))
                        .foregroundStyle(DSColor.accent)
                        .accessibilityHidden(true)
                    Text(localized("多源補章"))
                        .font(DSFont.subheadline.weight(.semibold))
                    Spacer()
                    if status.isRunning {
                        Button(localized("暫停")) {
                            coordinator.pause(bookId: bookId)
                        }
                        .font(DSFont.subheadline)
                    } else if status.phase == .paused
                        || status.phase == .interrupted
                        || status.phase == .degraded
                        || status.phase == .waitingToRead {
                        Button(localized("繼續")) { onResume() }
                            .font(DSFont.subheadline)
                    }
                }
                Text(status.summaryText)
                    .font(DSFont.subheadline)
                    .foregroundStyle(.secondary)
                if status.totalChapters > 0,
                   status.phase != .waitingToRead,
                   status.phase != .noCandidates {
                    ProgressView(
                        value: Double(status.settledChapters),
                        total: Double(max(1, status.totalChapters)))
                }
                if let detail = status.filledDetailText {
                    Text(String(format: localized("補齊來源：%@"), detail))
                        .font(DSFont.caption)
                        .foregroundStyle(.secondary)
                }
                if status.candidateCount > 0 {
                    Text(String(format: localized("備選源 %d 個 · 主源「%@」"),
                                status.candidateCount, status.mainSourceName))
                        .font(DSFont.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, DSSpacing.lg)
            .padding(.vertical, DSSpacing.md)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(status.summaryText)
        }
    }

    private func iconName(for phase: MultiSourceCompletionStatus.Phase) -> String {
        switch phase {
        case .waitingToRead, .queued: return "clock"
        case .runningMain, .filling: return "arrow.triangle.2.circlepath"
        case .paused, .interrupted: return "pause.circle"
        case .finished: return "checkmark.circle"
        case .degraded, .noCandidates: return "exclamationmark.circle"
        }
    }
}

/// 阅读器里的小 pill：只在菜单栏显示时出现（不遮正文、不弹窗），
/// 让读者知道后台补章补到哪了。无状态或已结束且无缺章时不显示。
struct MultiSourceCompletionReaderPill: View {
    let bookId: UUID
    let colorScheme: ColorScheme
    @ObservedObject private var coordinator = MultiSourceCompletionCoordinator.shared

    var body: some View {
        if let status = coordinator.status(for: bookId), shouldShow(status) {
            HStack(spacing: DSSpacing.sm) {
                if status.isRunning {
                    ProgressView()
                } else {
                    Image(systemName: "books.vertical")
                        .foregroundStyle(DSColor.accent)
                        .accessibilityHidden(true)
                }
                Text(status.summaryText)
                    .lineLimit(1)
            }
            .font(DSFont.caption.weight(.semibold))
            .padding(.horizontal, DSSpacing.md)
            .padding(.vertical, DSSpacing.sm)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: DSColor.shadow, radius: DSSpacing.sm, y: DSSpacing.xs)
            .environment(\.colorScheme, colorScheme)
            .accessibilityHidden(true)
        }
    }

    private func shouldShow(_ status: MultiSourceCompletionStatus) -> Bool {
        switch status.phase {
        case .queued, .runningMain, .filling, .paused, .interrupted, .degraded:
            return true
        case .finished:
            return status.stillMissing > 0
        case .waitingToRead, .noCandidates:
            return false
        }
    }
}
