import SwiftUI

/// The menubar is a compact overview. Graphs, accounts and individual quotas live in inspectors.
struct MainPanelView: View {
    @ObservedObject var model: AppModel
    var maximumHeight: CGFloat = 700
    let onClose: () -> Void
    let onHeightChange: (CGFloat) -> Void
    @State private var contentHeight: CGFloat = 100

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Shake Tree").font(Theme.captionStrong).foregroundStyle(.secondary)
                    Spacer()
                    Button("설정…") { model.openSettings(.general) }
                        .font(Theme.caption).buttonStyle(.plain).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 8)
                if model.resources.systemEnabled {
                    Button { model.openDetails(.system) } label: {
                        CompactSystemView(state: model.systemState)
                    }
                    .buttonStyle(.plain).help("시스템 자세히")
                    .padding(.horizontal, 14).padding(.bottom, 12)
                    Divider()
                }
                if model.resources.usageEnabled {
                    CompactUsageView(model: model).padding(.horizontal, 14).padding(.vertical, 8)
                    Divider()
                }
                awakeMenu.padding(.horizontal, 14).padding(.vertical, 8)
                Divider()
                Button { model.showHistory() } label: {
                    HStack {
                        Label("클립보드", systemImage: "doc.on.clipboard")
                        Spacer()
                        Text("⇧⌘V").foregroundStyle(.tertiary)
                    }
                    .font(Theme.body).contentShape(Rectangle())
                    .padding(.horizontal, 14).padding(.vertical, 10)
                }
                .buttonStyle(.plain)
            }
            .frame(width: Theme.panelWidth)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
        }
        .frame(width: Theme.panelWidth, height: min(max(contentHeight, 100), max(180, maximumHeight)))
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.cornerRadius))
        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius).strokeBorder(.separator, lineWidth: 1))
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { onHeightChange($0) }
    }

    private var awakeMenu: some View {
      HStack(spacing: 6) {
        Menu {
            if model.awake.active { Button("잠자기 방지 끄기") { model.disableAwake() }; Divider() }
            Button("무기한") { model.enableAwake(minutes: nil) }
            ForEach([30, 60, 120, 240], id: \.self) { minutes in
                Button(minutes < 60 ? "\(minutes)분" : "\(minutes / 60)시간") { model.enableAwake(minutes: minutes) }
            }
            Divider()
            Button("시간·화면 설정…") { model.openSettings(.awake) }
        } label: {
            Label("잠들지 않기", systemImage: "moon.zzz")
        }
        .menuStyle(.borderlessButton).controlSize(.small).fixedSize()
        Spacer(minLength: 4)
        AwakeStatusView(state: model.awake)
      }
    }
}

private struct CompactSystemView: View {
    @ObservedObject var state: SystemStateModel
    private var snapshot: SystemSnapshot { state.snapshot }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 5) {
                    metric("CPU", Theme.percentText(snapshot.cpuFraction))
                    Sparkline(values: snapshot.cpuHistory, color: Theme.color(for: SystemThresholds.cpuLevel(snapshot.cpuFraction)))
                        .frame(height: 18)
                }
                VStack(alignment: .leading, spacing: 5) {
                    metric("RAM", String(format: "%.1f/%.0fGB", snapshot.memUsedGB, snapshot.memTotalGB))
                    Sparkline(values: snapshot.memHistory, color: Theme.color(for: snapshot.memLevel)).frame(height: 18)
                }
                VStack(alignment: .leading, spacing: 5) {
                    metric("저장", snapshot.diskTotalGB > 0 ? String(format: "%.0f/%.0fGB", snapshot.diskUsedGB, snapshot.diskTotalGB) : "확인 중")
                    storageMeter.frame(height: 5).frame(height: 18)
                }
            }
            if snapshot.diskTotalGB > 0 {
                HStack(spacing: 6) {
                    Text(String(format: "파일·시스템 %.1fGB", snapshot.storage.fileSystemGB))
                    Spacer(minLength: 0)
                    Text(String(format: "스왑 파일 %.1fGB", snapshot.storage.swapGB))
                        .foregroundStyle(.blue)
                }
                .font(Theme.microDigit).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
    private var storageMeter: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.15))
                HStack(spacing: 0) {
                    Rectangle().fill(Theme.color(for: SystemThresholds.diskLevel(snapshot.diskFraction)))
                        .frame(width: proxy.size.width * snapshot.storage.ordinaryFraction)
                    Rectangle().fill(Color.blue).frame(width: proxy.size.width * snapshot.storage.swapFraction)
                    Rectangle().fill(Color.secondary.opacity(0.4)).frame(width: proxy.size.width * snapshot.storage.purgeableFraction)
                }
            }
            .clipShape(Capsule())
        }
    }
    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(Theme.caption).foregroundStyle(.secondary)
            Text(value).font(Theme.number).lineLimit(1).minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CompactUsageView: View {
    @ObservedObject var model: AppModel
    struct QuotaRow: Identifiable, Equatable {
        let id: String
        let label: String
        let remaining: Double
        let presentation: ProviderUsage.WindowPresentation
        var isCurrent: Bool { presentation == .current }
        var barFraction: Double { remaining / 100 }
        var displayLabel: String {
            (isCurrent ? "" : "이전 · ") + label
        }
    }
    static func quotaRows(_ usage: ProviderUsage, at now: Date) -> [QuotaRow] {
        guard usage.hasLastObservation else { return [] }
        let windows = usage.provider == "claude"
            ? usage.claudeSharedWindows + usage.claudeScopedWindows
            : usage.windows + usage.sparkWindows
        let sparkIDs = Set(usage.sparkWindows.map(\.id))
        var seen = Set<String>()
        return windows.compactMap { window in
            guard window.usedPercent.isFinite, (0...100).contains(window.usedPercent),
                  seen.insert(window.id).inserted else { return nil }
            let scope: String?
            if usage.provider == "claude" {
                scope = usage.isClaudeSharedWindow(window) ? "공통" : usage.claudeScopeTitle(window)
            } else if sparkIDs.contains(window.id) {
                scope = "Spark"
            } else if usage.provider == "antigravity", window.group == "Gemini" {
                scope = nil  // the card is already titled Gemini
            } else {
                scope = usage.displayGroup(window.group)
            }
            return QuotaRow(id: window.id,
                            label: [scope, window.label].compactMap { $0 }.joined(separator: " · "),
                            remaining: 100 - window.usedPercent,
                            presentation: usage.windowPresentation(window, at: now))
        }
    }
    private static let quotaRowHeight: CGFloat = 26
    private static let quotaRowSpacing: CGFloat = 2

    var body: some View {
        TimelineView(.periodic(from: .now, by: model.usage.isRefreshing ? 15 : 60)) { context in
            VStack(alignment: .leading, spacing: 1) {
                HStack {
                    Text("AI 남은 한도").font(Theme.captionStrong).foregroundStyle(.secondary)
                    Spacer()
                    if let progress = model.usage.progress {
                        Text(progress.text(at: context.date)).font(Theme.microDigit).foregroundStyle(.secondary)
                    }
                    Button {
                        model.usage.isRefreshing ? model.cancelUsageRefresh?() : model.refreshUsage?()
                    } label: {
                        Image(systemName: model.usage.isRefreshing ? "xmark" : "arrow.clockwise")
                            .font(Theme.caption).frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain).accessibilityLabel(model.usage.isRefreshing ? "사용량 조회 취소" : "사용량 새로고침")
                }
                let providers = UsageGridView.visibleUsages(model.usage.usages)
                let cards = providers.map { ($0, Self.quotaRows($0, at: context.date)) }
                Grid(alignment: .topLeading, horizontalSpacing: 8, verticalSpacing: 6) {
                    ForEach(Array(stride(from: 0, to: cards.count, by: 2)), id: \.self) { index in
                        let end = min(index + 2, cards.count)
                        let rowCount = max(1, cards[index..<end].map { $0.1.count }.max() ?? 0)
                        GridRow(alignment: .top) {
                            summaryCard(cards[index].0, rows: cards[index].1, rowCount: rowCount, now: context.date)
                            if index + 1 < end {
                                summaryCard(cards[index + 1].0, rows: cards[index + 1].1, rowCount: rowCount, now: context.date)
                            } else {
                                Color.clear.frame(maxWidth: .infinity).frame(height: 0).accessibilityHidden(true)
                            }
                        }
                    }
                }
            }
        }
    }
    private func summaryCard(_ usage: ProviderUsage, rows: [QuotaRow], rowCount: Int, now: Date) -> some View {
        Button { model.openDetails(.usage(usage.provider)) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(usage.displayName).font(Theme.cardTitle).lineLimit(1)
                    if usage.issue != nil && !usage.isNotice {
                        Image(systemName: "exclamationmark.circle").font(Theme.caption).foregroundStyle(.orange)
                    }
                    Spacer(minLength: 0)
                    // On the title line rather than a line of its own: the four cards have to
                    // fit a short overview without scrolling.
                    if let credits = usage.codexCredits { creditBadge(credits) }
                    Image(systemName: "chevron.right").font(.system(size: 7)).foregroundStyle(.tertiary)
                }
                .frame(height: 15)
                VStack(alignment: .leading, spacing: Self.quotaRowSpacing) {
                    if rows.isEmpty {
                        Text(usage.refreshState.isPending ? "백그라운드 확인 중" : "재조회 필요")
                            .font(Theme.caption).foregroundStyle(.secondary)
                            .frame(height: Self.quotaRowHeight, alignment: .topLeading)
                    } else {
                        ForEach(rows) { quotaRow($0) }
                    }
                }
                .frame(minHeight: CGFloat(rowCount) * Self.quotaRowHeight
                       + CGFloat(rowCount - 1) * Self.quotaRowSpacing, alignment: .topLeading)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help((usage.lastObservationText(at: now) ?? "아직 조회 전") + " · 이전 값은 회색으로 표시 · 눌러서 전체 한도 확인")
    }
    private func creditBadge(_ credits: ProviderUsage.CodexCredits) -> some View {
        HStack(spacing: 4) {
            if let remaining = credits.remaining {
                Text("\(Theme.compactCreditText(remaining)) 크레딧")
            }
            if credits.resetsAvailable > 0 {
                HStack(spacing: 1) {
                    Image(systemName: "arrow.counterclockwise").font(.system(size: 8, weight: .semibold))
                    Text("\(credits.resetsAvailable)")
                }
                .foregroundStyle(Color.accentColor)
            }
        }
        .font(Theme.microDigit).foregroundStyle(.secondary).lineLimit(1).fixedSize()
        .help(Self.creditHelp(credits))
        .accessibilityElement(children: .ignore).accessibilityLabel(Self.creditHelp(credits))
    }
    static func creditHelp(_ credits: ProviderUsage.CodexCredits) -> String {
        var parts: [String] = []
        if let remaining = credits.remaining { parts.append("크레딧 잔액 \(Theme.creditText(remaining))") }
        if credits.resetsAvailable > 0 {
            let expiry = credits.resetExpiresAt.map { " · \(Self.shortDate($0))까지" } ?? ""
            parts.append("한도 재설정권 \(credits.resetsAvailable)회\(expiry)")
        }
        return parts.joined(separator: " · ")
    }
    static func shortDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = "M/d"
        return formatter.string(from: date)
    }
    private func quotaRow(_ row: QuotaRow) -> some View {
        let color = row.isCurrent ? Theme.gaugeColor(remainingPercent: row.remaining) : Color.secondary
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Text(row.displayLabel).font(Theme.micro).foregroundStyle(.secondary)
                    .lineLimit(2).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                Text(Theme.remainingText(row.remaining)).font(Theme.captionStrong)
                    .foregroundStyle(color).fixedSize()
            }
            .frame(height: 20, alignment: .center)
            ThinProgressBar(value: row.barFraction, color: color, height: 4)
                .opacity(row.isCurrent ? 1 : 0.55)
                .accessibilityHidden(true)
        }
        .frame(height: Self.quotaRowHeight, alignment: .top)
        .accessibilityElement(children: .combine)
        .help(row.presentation == .resetPassed ? row.label + " · 리셋 후 재조회 필요" : row.displayLabel)
    }

}

struct AwakeStatusView: View {
    let state: AppModel.AwakeState
    private var detail: String {
        guard state.lidEnabled else { return state.mode.title }
        switch state.lidStatus {
        case .active, .external: return "덮개 유지"
        case .preparing, .stopping: return "덮개 확인 중"
        case .failed: return "덮개 유지 실패"
        case .off: return state.mode.title
        }
    }
    var body: some View {
        Group {
            if state.active, let end = state.endsAt {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    let minutes = max(0, Int(ceil(end.timeIntervalSince(context.date) / 60)))
                    Text("\(minutes)분 · \(detail)").help("\(Theme.clockText(end))까지 · \(state.mode.title)")
                }
            } else {
                Text(state.active ? "무기한 · \(detail)" : inactiveText).help(state.mode.title)
            }
        }
        .font(Theme.caption).foregroundStyle({
            if case .failed = state.lidStatus { return Color.orange }
            return state.active ? Color.accentColor : Color.secondary
        }())
    }
    private var inactiveText: String {
        if case .failed = state.lidStatus { return "해제 확인 필요" }
        return "꺼짐"
    }
}
