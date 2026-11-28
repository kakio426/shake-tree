import SwiftUI

struct UsageGridView: View, Equatable {
    let usages: [ProviderUsage]
    let isRefreshing: Bool
    let singleColumn: Bool
    let onRefreshProvider: (String) -> Void
    init(usages: [ProviderUsage], isRefreshing: Bool = false, singleColumn: Bool = false,
         onRefreshProvider: @escaping (String) -> Void = { _ in }) {
        self.usages = usages
        self.isRefreshing = isRefreshing
        self.singleColumn = singleColumn
        self.onRefreshProvider = onRefreshProvider
    }
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.usages == rhs.usages && lhs.isRefreshing == rhs.isRefreshing && lhs.singleColumn == rhs.singleColumn
    }
    static func visibleUsages(_ usages: [ProviderUsage]) -> [ProviderUsage] {
        usages.filter { !($0.provider == "gemini" && $0.isNotice) }
    }
    private var compactRows: [[ProviderUsage]] {
        let compact = Self.visibleUsages(usages).filter { $0.provider != "antigravity" }
        return stride(from: 0, to: compact.count, by: 2).map { Array(compact[$0..<min($0 + 2, compact.count)]) }
    }
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 12) {
              if singleColumn {
                ForEach(Self.visibleUsages(usages)) { usage in cell(usage, now: context.date) }
              } else {
                if let first = compactRows.first { compactRow(first, now: context.date) }
                if let antigravity = usages.first(where: { $0.provider == "antigravity" }) {
                    cell(antigravity, now: context.date)
                }
                ForEach(Array(compactRows.dropFirst().enumerated()), id: \.offset) { _, row in
                    compactRow(row, now: context.date)
                }
              }
            }
        }
    }
    private func cell(_ usage: ProviderUsage, now: Date) -> some View {
        ProviderUsageCell(usage: usage, now: now, isRefreshing: isRefreshing) {
            onRefreshProvider(usage.provider)
        }
    }
    private func compactRow(_ row: [ProviderUsage], now: Date) -> some View {
        HStack(alignment: .top, spacing: Theme.columnSpacing) {
            ForEach(row) { usage in
                cell(usage, now: now).frame(width: Theme.columnWidth, alignment: .topLeading)
            }
            if row.count == 1 { Color.clear.frame(width: Theme.columnWidth, height: 0) }
        }
    }
}

private struct ProviderUsageCell: View {
    let usage: ProviderUsage
    let now: Date
    let isRefreshing: Bool
    let onRefresh: () -> Void
    @State private var sparkExpanded = false
    private var groups: [String] {
        usage.windows.reduce(into: [String]()) { result, window in
            let group = usage.displayGroup(window.group) ?? "한도"
            if !result.contains(group) { result.append(group) }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(providerName).font(Theme.cardTitle).lineLimit(1)
                if let plan = usage.plan {
                    Text(plan).font(Theme.micro).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise").font(Theme.micro)
                }
                .buttonStyle(.plain).disabled(isRefreshing)
                .help("\(providerName) 새로고침").accessibilityLabel("\(providerName) 새로고침")
            }
            if let account = usage.account {
                Text(account).font(Theme.micro).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(account)
            }
            if usage.hasLastObservation {
                if usage.provider == "claude" {
                    claudeWindows
                } else {
                    observedWindows
                }
            } else {
                Text(usage.refreshState.isPending ? "새 사용량을 확인하고 있습니다." : "최신 사용량을 확인해 주세요.")
                    .font(Theme.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let credits = usage.codexCredits { creditSection(credits) }
            if let pending = usage.refreshState.text(at: now) {
                Text(pending).font(Theme.microDigit).foregroundStyle(.secondary)
            } else if let issue = usage.issue {
                Text(issue).font(Theme.micro).foregroundStyle(usage.isNotice ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let last = usage.lastObservationText(at: now) {
                Text(last).font(Theme.microDigit).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
    @ViewBuilder
    private var claudeWindows: some View {
        if !usage.claudeSharedWindows.isEmpty {
            Text("전체 모델 공통 한도").font(Theme.captionStrong).foregroundStyle(.secondary)
            ForEach(usage.claudeSharedWindows) { usageWindow($0) }
        }
        if !usage.claudeScopedWindows.isEmpty {
            Text("모델별·기타 한도").font(Theme.captionStrong).foregroundStyle(.secondary)
                .padding(.top, 3)
            ForEach(usage.claudeScopedWindows) { window in
                Text(usage.claudeScopeTitle(window)).font(Theme.micro).foregroundStyle(.secondary)
                usageWindow(window)
            }
        }
        if let extra = usage.claudeExtraUsage {
            let observation = extra.updatedAt ?? usage.fetchedAt
            let prior = usage.issue != nil || observation.map { now.timeIntervalSince($0) > 3600 } != false
                || extra.resetsAt.map { $0 <= now } == true
            let format = FloatingPointFormatStyle<Double>.Currency(code: extra.currencyCode)
            VStack(alignment: .leading, spacing: 3) {
                Text("추가 사용량 (요금)").font(Theme.captionStrong).foregroundStyle(.secondary)
                Text((prior ? "이전 · " : "") + extra.used.formatted(format)
                     + (extra.limit.map { " / " + $0.formatted(format) } ?? " 사용"))
                    .font(Theme.caption).foregroundStyle(prior ? Color.secondary : .primary)
                if let reset = extra.resetsAt, reset <= now {
                    Text("리셋 후 재조회 필요").font(Theme.micro).foregroundStyle(.secondary)
                }
                if let updatedAt = extra.updatedAt, updatedAt != usage.fetchedAt {
                    Text("요금 확인 " + updatedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(Theme.micro).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 3)
        }
    }
    @ViewBuilder
    private var observedWindows: some View {
        if usage.provider == "antigravity", groups.count > 1 {
            // Gemini plus a model-specific Gemini pool (e.g. "Gemini 4 Argon") side by side.
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .topLeading), GridItem(.flexible(), alignment: .topLeading)],
                      alignment: .leading, spacing: 9) {
                ForEach(groups, id: \.self) { group in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(group).font(Theme.captionStrong).foregroundStyle(.secondary)
                        ForEach(usage.windows.filter { (usage.displayGroup($0.group) ?? "한도") == group }) { usageWindow($0) }
                    }
                }
            }
        } else {
            ForEach(usage.windows) { window in
                if let group = usage.displayGroup(window.group), !(usage.provider == "antigravity" && group == "Gemini") {
                    Text(group).font(Theme.micro).foregroundStyle(.secondary)
                }
                usageWindow(window)
            }
        }
        if !usage.sparkWindows.isEmpty {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { sparkExpanded.toggle() }
            } label: {
                Label("Spark", systemImage: sparkExpanded ? "chevron.up" : "chevron.down")
                    .font(Theme.micro).foregroundStyle(.secondary)
            }.buttonStyle(.plain)
            if sparkExpanded { ForEach(usage.sparkWindows) { usageWindow($0) } }
        }
    }
    private func creditSection(_ credits: ProviderUsage.CodexCredits) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("크레딧").font(Theme.captionStrong).foregroundStyle(.secondary)
            if let remaining = credits.remaining {
                HStack(spacing: 4) {
                    Text("잔액").font(Theme.caption)
                    Spacer(minLength: 2)
                    Text("\(Theme.creditText(remaining)) 크레딧").font(Theme.captionStrong)
                }
            }
            if credits.resetsAvailable > 0 {
                HStack(spacing: 4) {
                    Text("한도 재설정권").font(Theme.caption)
                    Spacer(minLength: 2)
                    Text("\(credits.resetsAvailable)회").font(Theme.captionStrong).foregroundStyle(Color.accentColor)
                }
                Text(credits.resetExpiresAt.map { "주간·5시간 한도를 한 번 초기화 · \(CompactUsageView.shortDate($0))까지" }
                     ?? "주간·5시간 한도를 한 번 초기화")
                    .font(Theme.micro).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
        .accessibilityElement(children: .combine)
    }
    @ViewBuilder
    private func usageWindow(_ window: ProviderUsage.WindowDisplay) -> some View {
        let remaining = min(100, max(0, 100 - window.usedPercent))
        let presentation = usage.windowPresentation(window, at: now)
        switch presentation {
        case .current:
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(window.label).font(Theme.caption).lineLimit(1)
                    Spacer(minLength: 2)
                    Text(Theme.remainingText(remaining)).font(Theme.captionStrong)
                        .foregroundStyle(Theme.gaugeColor(remainingPercent: remaining)).lineLimit(1)
                }
                ThinProgressBar(value: remaining / 100,
                    color: Theme.gaugeColor(remainingPercent: remaining), height: 4)
                if let reset = window.resetText(at: now) {
                    Text(reset).font(Theme.microDigit).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
        case .previous, .resetPassed:
            HStack(spacing: 4) {
                Text(window.label).lineLimit(1)
                Spacer(minLength: 2)
                Text("이전 \(Theme.remainingText(remaining))").fixedSize()
            }
            .font(Theme.micro).foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            if presentation == .resetPassed {
                Text("리셋 후 재조회 필요").font(Theme.microDigit).foregroundStyle(.secondary)
            }
        case .unavailable:
            EmptyView()
        }
    }
    private var providerName: String {
        switch usage.provider {
        case "codex": "Codex"
        case "claude": "Claude Code"
        case "antigravity": "Gemini"
        case "grok": "Grok"
        case "gemini": "Gemini CLI"
        default: usage.provider.capitalized
        }
    }
}
