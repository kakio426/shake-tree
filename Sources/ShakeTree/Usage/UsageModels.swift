import Foundation

struct UsageFetchResult: Sendable {
    let provider: String
    var usage: ProviderUsage? = nil
    var issue: String? = nil
}

enum UsageRefreshState: Equatable, Sendable {
    case idle
    case queued
    case loading(Date)
    var isPending: Bool { self != .idle }
    func text(at _: Date) -> String? {
        switch self {
        case .idle: nil
        case .queued: "갱신 대기"
        case .loading(_): "갱신 중"
        }
    }
}

struct UsageRefreshProgress: Equatable, Sendable {
    let startedAt: Date
    let total: Int
    let completed: Int
    func text(at _: Date) -> String {
        "백그라운드 갱신 · \(completed)/\(total)"
    }
}

struct ProviderUsage: Sendable, Identifiable, Codable, Equatable {
    var displayName: String {
        switch provider {
        case "codex": "Codex"
        case "claude": "Claude Code"
        // Antigravity is where the Gemini quota is read; to the user it is Gemini usage.
        case "antigravity": "Gemini"
        case "gemini": "Gemini CLI"
        case "grok": "Grok"
        default: provider
        }
    }
    static let geminiMigrationNotice = "개인 계정 한도는 Antigravity에서 확인"
    static let externalSharedGroupTitle = "외부 모델 공유 한도"
    var id: String { provider }
    let provider: String
    var plan: String? = nil
    var account: String? = nil
    var source: String? = nil
    var fetchedAt: Date? = nil
    var windows: [WindowDisplay] = []
    var sparkWindows: [WindowDisplay] = []
    var claudeExtraUsage: ClaudeExtraUsage? = nil
    var issue: String? = nil
    // Transient scheduling state is never written into the quota cache.
    var refreshState: UsageRefreshState = .idle
    var codexCredits: CodexCredits? = nil
    private enum CodingKeys: String, CodingKey {
        case provider, plan, account, source, fetchedAt, windows, sparkWindows, claudeExtraUsage, codexCredits, issue
    }
    var isNotice: Bool { issue == Self.geminiMigrationNotice }

    /// Keep the provider's raw quota identity intact, including older cached values.
    /// Only the user-facing name changes; no model-specific usage is inferred.
    func displayGroup(_ raw: String?) -> String? {
        guard provider == "antigravity", let raw,
              ["Claude / GPT", "Claude/GPT", "Claude and GPT", "Claude and GPT models"].contains(raw)
        else { return raw }
        return Self.externalSharedGroupTitle
    }

    static func isClaudeSharedLabel(_ label: String?) -> Bool {
        let normalized = label?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return [nil, "", "all", "all models", "all models weekly", "all models session",
                "current session", "session", "weekly", "primary", "secondary"].contains(normalized)
    }
    func isClaudeSharedWindow(_ window: WindowDisplay) -> Bool {
        guard provider == "claude" else { return false }
        return window.group != nil && Self.isClaudeSharedLabel(window.group)
            || window.group == nil && ["claude-primary", "claude-secondary"].contains(window.id)
    }
    var claudeSharedWindows: [WindowDisplay] {
        windows.filter { isClaudeSharedWindow($0) }
    }
    var claudeScopedWindows: [WindowDisplay] {
        (windows + sparkWindows).filter { !isClaudeSharedWindow($0) }
    }
    func claudeScopeTitle(_ window: WindowDisplay) -> String {
        let group = window.group?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let group, !group.isEmpty else { return "기타 한도" }
        if group.lowercased().hasSuffix(" only") { return String(group.dropLast(5)) + " 전용" }
        return group
    }
    /// What Codex grants besides the rate limits: a credit balance for extra usage, and
    /// one-off resets of the session and weekly limits ("무료 요청 한도 재설정").
    struct CodexCredits: Sendable, Codable, Equatable {
        let remaining: Double?  // nil when the helper could not read the balance
        let resetsAvailable: Int
        let resetExpiresAt: Date?
    }
    struct ClaudeExtraUsage: Sendable, Codable, Equatable {
        let used: Double
        let limit: Double?
        let currencyCode: String
        let updatedAt: Date?
        let resetsAt: Date?
    }
    struct WindowDisplay: Sendable, Identifiable, Codable, Equatable {
        let id: String
        let label: String
        let group: String?
        let usedPercent: Double
        let resetsAt: Date?
        let resetDescription: String?
        func resetText(at now: Date = Date()) -> String? {
            guard let resetsAt else { return resetDescription }
            if resetsAt <= now { return "리셋 후 재조회 필요" }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "ko_KR")
            formatter.dateFormat = Calendar.current.isDate(resetsAt, inSameDayAs: now) ? "HH:mm" : "M/d HH:mm"
            return formatter.string(from: resetsAt)
        }
    }
    func isStale(at now: Date = Date()) -> Bool {
        guard let fetchedAt else { return true }
        return now.timeIntervalSince(fetchedAt) > 3600
    }
    func canShow(_ window: WindowDisplay, at now: Date = Date()) -> Bool {
        guard !isStale(at: now) else { return false }
        if let resetsAt = window.resetsAt, resetsAt <= now { return false }
        return true
    }
    enum WindowPresentation: Equatable {
        case current, previous, resetPassed, unavailable
    }
    func windowPresentation(_ window: WindowDisplay, at now: Date) -> WindowPresentation {
        guard fetchedAt != nil else { return .unavailable }
        if let resetsAt = window.resetsAt, resetsAt <= now { return .resetPassed }
        return issue == nil && canShow(window, at: now) ? .current : .previous
    }
    static func isExternalModelGroup(_ raw: String?) -> Bool {
        ["Claude / GPT", "Claude/GPT", "Claude and GPT", "Claude and GPT models", externalSharedGroupTitle]
            .contains(raw ?? "")
    }

    /// A reading cached by an earlier build, brought under the current display rules: the
    /// Antigravity external-model pool is dropped and an epoch reset date becomes unknown.
    func normalizedForDisplay() -> ProviderUsage {
        func fix(_ window: WindowDisplay) -> WindowDisplay? {
            if provider == "antigravity", Self.isExternalModelGroup(window.group) { return nil }
            guard let reset = window.resetsAt, reset < CodexBarEntry.earliestPlausibleDate else { return window }
            return WindowDisplay(id: window.id, label: window.label, group: window.group,
                                 usedPercent: window.usedPercent, resetsAt: nil,
                                 resetDescription: window.resetDescription)
        }
        var copy = self
        copy.windows = windows.compactMap(fix)
        copy.sparkWindows = sparkWindows.compactMap(fix)
        return copy
    }

    var hasLastObservation: Bool {
        fetchedAt != nil && (!windows.isEmpty || !sparkWindows.isEmpty || claudeExtraUsage != nil)
    }
    func hasCurrentValues(at now: Date) -> Bool {
        (windows + sparkWindows).contains { canShow($0, at: now) }
    }
    func lastObservationText(at now: Date) -> String? {
        guard let fetchedAt else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = Calendar.current.isDate(fetchedAt, inSameDayAs: now) ? "HH:mm" : "M/d HH:mm"
        return "마지막 확인 \(formatter.string(from: fetchedAt))"
    }
    func freshnessText(at now: Date = Date()) -> String {
        guard let fetchedAt else { return issue ?? "아직 조회 전" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = Calendar.current.isDate(fetchedAt, inSameDayAs: now) ? "HH:mm" : "M/d HH:mm"
        let prefix = issue != nil || isStale(at: now) ? "이전 값" : "조회"
        return "\(prefix) \(formatter.string(from: fetchedAt))"
    }
}

struct CodexBarEntry: Decodable, Sendable {
    let provider: String
    let source: String?
    let usage: Usage?
    let error: CLIError?
    let rateWindowLabels: Labels?
    let credits: Credits?
    let resetCredits: ResetCredits?
    struct CLIError: Decodable, Sendable { let message: String }
    struct Credits: Decodable, Sendable {
        let remaining: Double?
        let balanceReadSucceeded: Bool?
    }
    struct ResetCredits: Decodable, Sendable {
        let available: Int?
        let nextExpiresAt: String?
    }
    private enum CodingKeys: String, CodingKey {
        case provider, source, usage, error, rateWindowLabels, credits, resetCredits
    }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        provider = try container.decode(String.self, forKey: .provider)
        source = try container.decodeIfPresent(String.self, forKey: .source)
        usage = try container.decodeIfPresent(Usage.self, forKey: .usage)
        error = try container.decodeIfPresent(CLIError.self, forKey: .error)
        rateWindowLabels = try container.decodeIfPresent(Labels.self, forKey: .rateWindowLabels)
        // Extras: an unexpected shape loses only the credit line, not the quota reading.
        credits = try? container.decodeIfPresent(Credits.self, forKey: .credits)
        resetCredits = try? container.decodeIfPresent(ResetCredits.self, forKey: .resetCredits)
    }
    struct Labels: Decodable, Sendable {
        let primary: String?
        let secondary: String?
        let tertiary: String?
    }
    struct Identity: Decodable, Sendable {
        let accountEmail: String?
        let loginMethod: String?
    }
    struct Usage: Decodable, Sendable {
        let loginMethod: String?
        let identity: Identity?
        let updatedAt: String?
        let primary: Window?
        let secondary: Window?
        let tertiary: Window?
        let providerCost: ProviderCost?
        let extraRateWindows: [ExtraWindow]?
        private enum CodingKeys: String, CodingKey {
            case loginMethod, identity, updatedAt, primary, secondary, tertiary, providerCost, extraRateWindows
        }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            loginMethod = try container.decodeIfPresent(String.self, forKey: .loginMethod)
            identity = try container.decodeIfPresent(Identity.self, forKey: .identity)
            updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt)
            primary = try? container.decode(Window.self, forKey: .primary)
            secondary = try? container.decode(Window.self, forKey: .secondary)
            tertiary = try? container.decode(Window.self, forKey: .tertiary)
            providerCost = try? container.decode(ProviderCost.self, forKey: .providerCost)
            extraRateWindows = try? container.decode([ExtraWindow].self, forKey: .extraRateWindows)
        }
    }
    struct ProviderCost: Decodable, Sendable {
        let used: Double
        let limit: Double?
        let currencyCode: String
        let updatedAt: String?
        let resetsAt: String?
    }
    struct Window: Decodable, Sendable {
        let usedPercent: Double
        let title: String?
        let resetsAt: String?
        let resetDescription: String?
        let windowMinutes: Int?
        let isSyntheticPlaceholder: Bool?
        var isMeasured: Bool {
            isSyntheticPlaceholder != true && usedPercent.isFinite && (0...100).contains(usedPercent)
        }
    }
    struct ExtraWindow: Decodable, Sendable {
        let id: String?
        let title: String?
        let window: Window?
        let usageKnown: Bool?
        private enum CodingKeys: String, CodingKey { case id, title, window, usageKnown }
        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            id = try? container?.decode(String.self, forKey: .id)
            title = try? container?.decode(String.self, forKey: .title)
            window = try? container?.decode(Window.self, forKey: .window)
            usageKnown = try? container?.decode(Bool.self, forKey: .usageKnown)
        }
    }
    /// Helpers send the Unix epoch for a window that has no reset yet (Antigravity's unused
    /// external-model pool reads 1970-01-01). Taken at face value it is a reset long passed,
    /// and the row turned grey with "reset, check again" forever. Nothing here predates 2020.
    nonisolated static let earliestPlausibleDate = Date(timeIntervalSince1970: 1_577_836_800)
    nonisolated static func date(_ string: String?) -> Date? {
        guard let string else { return nil }
        let formatter = ISO8601DateFormatter()
        var parsed = formatter.date(from: string)
        if parsed == nil {
            formatter.formatOptions.insert(.withFractionalSeconds)
            parsed = formatter.date(from: string)
        }
        return parsed.flatMap { $0 >= earliestPlausibleDate ? $0 : nil }
    }
    nonisolated func display(now: Date) -> ProviderUsage? {
        guard let usage else { return nil }
        var result = ProviderUsage(provider: provider,
            plan: usage.identity?.loginMethod ?? usage.loginMethod,
            account: usage.identity?.accountEmail, source: source,
            fetchedAt: Self.date(usage.updatedAt).map { min($0, now) } ?? now)
        if provider == "codex" {
            let remaining = credits.flatMap { $0.balanceReadSucceeded == false ? nil : $0.remaining }
                .flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            let resets = max(0, resetCredits?.available ?? 0)
            if remaining != nil || resets > 0 {
                result.codexCredits = .init(remaining: remaining, resetsAvailable: resets,
                                            resetExpiresAt: Self.date(resetCredits?.nextExpiresAt))
            }
        }
        if provider == "claude", let cost = usage.providerCost,
           cost.used.isFinite, cost.used >= 0,
           cost.currencyCode.range(of: #"^[A-Z]{3}$"#, options: .regularExpression) != nil {
            result.claudeExtraUsage = .init(used: cost.used,
               limit: cost.limit.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
               currencyCode: cost.currencyCode,
               updatedAt: Self.date(cost.updatedAt).map { min($0, now) },
               resetsAt: Self.date(cost.resetsAt))
        }
        var added: [(group: String?, window: Window)] = []
        func period(_ window: Window) -> String {
            guard let minutes = window.windowMinutes, minutes > 0 else { return "한도" }
            if minutes < 60 { return "\(minutes)분" }
            if minutes < 1440 { return "\(minutes / 60)시간" }
            if minutes % 10080 == 0 { return "\(minutes / 10080)주일" }
            return "\(minutes / 1440)일"
        }
        func groupName(_ title: String?, id: String = "") -> String? {
            if provider == "claude" {
                return ProviderUsage.isClaudeSharedLabel(title) ? nil : title
            }
            guard provider == "antigravity" else {
                if ["Session", "Weekly", "Monthly", "Primary", "Secondary"].contains(title ?? "") { return nil }
                return title
            }
            let name = title?.replacingOccurrences(
                of: #"\s+(5[- ]hour|weekly|monthly|session|daily)$"#,
                with: "", options: .regularExpression)
            if ["Claude/GPT", "Claude and GPT", "Claude and GPT models"].contains(name ?? "") { return "Claude / GPT" }
            if ["Gemini", "Gemini Models"].contains(name ?? "") { return "Gemini" }
            if let name, !name.isEmpty { return name }
            if id.contains("-3p-") { return "Claude / GPT" }
            if id.contains("gemini") { return "Gemini" }
            return nil
        }
        func append(_ window: Window?, id: String, group: String?, spark: Bool = false, namedShared: Bool = false) {
            guard let window, window.isMeasured else { return }
            // Antigravity's pool for Claude/GPT run inside Antigravity is not Gemini usage and
            // is not the Claude Code or ChatGPT subscription either; the user asked for it gone.
            if provider == "antigravity", ProviderUsage.isExternalModelGroup(group) { return }
            // Same reset time alone does not establish the same model/quota.
            if added.contains(where: { existing in
                existing.group == group && existing.window.windowMinutes == window.windowMinutes
                    && existing.window.usedPercent == window.usedPercent
                    && existing.window.resetsAt == window.resetsAt
            }) { return }
            let display = ProviderUsage.WindowDisplay(id: "\(provider)-\(id)", label: period(window),
                group: namedShared ? "All models" : group, usedPercent: window.usedPercent, resetsAt: Self.date(window.resetsAt),
                resetDescription: window.resetDescription)
            if spark { result.sparkWindows.append(display) } else { result.windows.append(display) }
            added.append((group, window))
        }
        // Keep other providers' existing ordering and quota identity. For Claude show shared
        // windows first and keep model-only windows distinctly labeled even if values match.
        func appendSlots() {
            func group(_ window: Window?, label: String?, antigravityDefault: String? = nil) -> String? {
                groupName(label ?? (provider == "claude" ? window?.title : nil)
                          ?? (provider == "antigravity" ? antigravityDefault : nil))
            }
            append(usage.primary, id: "primary",
                   group: group(usage.primary, label: rateWindowLabels?.primary, antigravityDefault: "Gemini"))
            append(usage.secondary, id: "secondary",
                   group: group(usage.secondary, label: rateWindowLabels?.secondary, antigravityDefault: "Claude / GPT"))
            append(usage.tertiary, id: "tertiary", group: group(usage.tertiary, label: rateWindowLabels?.tertiary))
        }
        if provider == "claude" { appendSlots() }
        for extra in usage.extraRateWindows ?? [] {
            guard let id = extra.id, !id.isEmpty, extra.usageKnown != false else { continue }
            let title = extra.title ?? extra.window?.title
            let group = groupName(title, id: id)
            let namedShared = provider == "claude" && title?.isEmpty == false && group == nil
            append(extra.window, id: id, group: group, spark: id.lowercased().contains("spark"),
                   namedShared: namedShared)
        }
        if provider != "claude" { appendSlots() }
        return result
    }
}
