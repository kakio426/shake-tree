import Foundation
import XCTest
@testable import ShakeTree

private actor Calls {
    private(set) var names: [String] = []
    private var running = 0
    private(set) var maximum = 0
    func enter(_ name: String) { names.append(name); running += 1; maximum = max(maximum, running) }
    func leave() { running -= 1 }
}

/// Holds one fetch until released; a release that comes first is not lost.
private actor Gate {
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async {
        if released { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func release() { released = true; waiter?.resume(); waiter = nil }
}

@MainActor
final class UsageFreshnessTests: XCTestCase {
    private let now = CodexBarEntry.date("2026-11-28T03:00:00Z")!  // 12:00 in Seoul

    nonisolated private static func reading(_ name: String) -> UsageFetchResult {
        UsageFetchResult(provider: name, usage: ProviderUsage(provider: name, fetchedAt: Date(), windows: [
            .init(id: name, label: "1주일", group: nil, usedPercent: 30, resetsAt: nil, resetDescription: nil),
        ]))
    }
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !condition() && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }

    // MARK: Opening the panel on current values

    func testClosedPanelRefreshPeriodFollowsPowerAndPausesWhileSuspended() {
        func interval(_ settings: ResourceSettings = ResourceSettings(), power: PowerSnapshot = PowerSnapshot(),
                      suspended: Bool = false) -> TimeInterval? {
            ResourcePolicy(settings: settings, power: power, visible: false, suspended: suspended).usageRefreshInterval
        }
        var full = ResourceSettings()
        full.economy = false
        XCTAssertEqual(interval(), 1200, "Economy is on by default")
        XCTAssertEqual(interval(full), 600)
        XCTAssertEqual(interval(full, power: PowerSnapshot(onBattery: true)), 1200)
        XCTAssertEqual(interval(full, power: PowerSnapshot(lowPower: true)), 1800)
        XCTAssertNil(interval(suspended: true), "Screen off or locked: nothing to show it to")
        var off = ResourceSettings()
        off.usageEnabled = false
        XCTAssertNil(interval(off))
    }

    func testClosedPanelIsRefreshedSoItOpensOnCurrentValues() async throws {
        let calls = Calls()
        let provider = UsageProvider(cacheURL: nil, cliPath: "fixture", fetcher: { name, _ in
            await calls.enter(name); await calls.leave(); return Self.reading(name)
        })
        defer { provider.stop() }
        provider.start()
        try await Task.sleep(for: .milliseconds(50))
        let beforeConfigured = await calls.names
        XCTAssertTrue(beforeConfigured.isEmpty, "Without a period it behaves as before: nothing while closed")

        provider.configureBackgroundRefresh(interval: 1200)
        try await wait { !provider.isRefreshing && provider.usages.allSatisfy { $0.fetchedAt != nil } }
        let fetched = await calls.names
        XCTAssertEqual(Set(fetched), Set(UsageProvider.providerOrder), "Stale readings are caught up at once, panel closed")
        XCTAssertTrue(provider.usages.flatMap { CompactUsageView.quotaRows($0, at: Date()) }.allSatisfy(\.isCurrent),
                      "Opening now shows colour, not grey 'previous' rows")

        provider.configureBackgroundRefresh(interval: nil)
        provider.configureBackgroundRefresh(interval: 1200)
        try await Task.sleep(for: .milliseconds(50))
        let again = await calls.names
        XCTAssertEqual(again.count, fetched.count, "Readings younger than the period are not read again")
    }

    func testPeriodChangesDoNotPostponeTheNextRefresh() async throws {
        // 18+ minutes old: inside a 20-minute period's catch-up age, past its 90 % due age.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("usage-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let aging = UsageProvider.providerOrder.map { name in
            ProviderUsage(provider: name, fetchedAt: Date().addingTimeInterval(-1100), windows: [
                .init(id: name, label: "1주일", group: nil, usedPercent: 30, resetsAt: nil, resetDescription: nil)])
        }
        let usages = try JSONSerialization.jsonObject(with: JSONEncoder().encode(aging))
        try JSONSerialization.data(withJSONObject: ["version": 2, "schema": UsageProvider.readingSchema,
                                                    "usages": usages]).write(to: url)
        let calls = Calls()
        let provider = UsageProvider(cacheURL: url, cliPath: "fixture", checkCadence: 0.05, fetcher: { name, _ in
            await calls.enter(name); await calls.leave(); return Self.reading(name)
        })
        defer { provider.stop() }
        provider.start()
        provider.configureBackgroundRefresh(interval: 1200)
        let afterCatchUp = await calls.names
        XCTAssertTrue(afterCatchUp.isEmpty, "Younger than the period: no catch-up")
        for flip in [1800.0, 1200, 1800, 1200] {  // thermal or power state going back and forth
            provider.configureBackgroundRefresh(interval: flip)
        }
        try await wait { !provider.isRefreshing && provider.usages.allSatisfy { ($0.fetchedAt ?? .distantPast) > Date().addingTimeInterval(-60) } }
        let names = await calls.names
        XCTAssertEqual(Set(names), Set(UsageProvider.providerOrder),
                       "The periodic check still finds them due; flips must not restart a 20-minute countdown")
    }

    func testSuspendedProviderDoesNotRefreshWhileClosed() async throws {
        let calls = Calls()
        let provider = UsageProvider(cacheURL: nil, cliPath: "fixture", fetcher: { name, _ in
            await calls.enter(name); await calls.leave(); return Self.reading(name)
        })
        defer { provider.stop() }
        provider.configureBackgroundRefresh(interval: nil)
        provider.start()
        try await Task.sleep(for: .milliseconds(50))
        let names = await calls.names
        XCTAssertTrue(names.isEmpty)
    }

    func testReadingsFromAnOlderBuildAreReadAgainOnce() async throws {
        // The installed build's cache held a 6-minute-old Codex reading without credits; it was
        // "fresh", so the credits did not appear until it went stale.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("usage-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let young = ProviderUsage(provider: "codex", fetchedAt: Date().addingTimeInterval(-360), windows: [
            .init(id: "codex-secondary", label: "1주일", group: nil, usedPercent: 47, resetsAt: nil, resetDescription: nil)])
        let usages = try JSONSerialization.jsonObject(with: JSONEncoder().encode([young]))
        try JSONSerialization.data(withJSONObject: ["version": 2, "usages": usages]).write(to: url)

        let calls = Calls()
        func make() -> UsageProvider {
            UsageProvider(cacheURL: url, cliPath: "fixture", fetcher: { name, _ in
                await calls.enter(name); await calls.leave(); return Self.reading(name)
            })
        }
        let first = make()
        first.start()
        first.configureBackgroundRefresh(interval: 1200)
        try await wait { !first.isRefreshing && (first.usages.first { $0.provider == "codex" }?.fetchedAt ?? .distantPast) > Date().addingTimeInterval(-60) }
        let fetched = await calls.names
        XCTAssertTrue(fetched.contains("codex"), "Young but written by an older build: read again")
        first.stop()

        let second = make()
        defer { second.stop() }
        second.start()
        second.configureBackgroundRefresh(interval: 1200)
        try await Task.sleep(for: .milliseconds(100))
        let after = await calls.names
        XCTAssertEqual(after.filter { $0 == "codex" }.count, 1, "Once: the rewritten cache carries the current schema")
    }

    func testOpeningThePanelRightAfterABackgroundRoundStillReadsTheRest() async throws {
        let calls = Calls()
        let gate = Gate()
        let provider = UsageProvider(cacheURL: nil, cliPath: "fixture", fetcher: { name, _ in
            await calls.enter(name)
            if name == "antigravity" { await gate.wait() }
            await calls.leave()
            return Self.reading(name)
        })
        defer { provider.stop() }
        provider.refresh(providers: ["antigravity"])  // the launch catch-up, still running
        try await Task.sleep(for: .milliseconds(30))
        provider.refreshIfStale(maxAge: 300)          // the panel opens meanwhile
        await gate.release()
        try await wait { provider.usages.filter { $0.fetchedAt != nil }.count == UsageProvider.providerOrder.count }
        let names = await calls.names
        XCTAssertEqual(Set(names), Set(UsageProvider.providerOrder), "Queued behind the running round, not dropped")
        XCTAssertEqual(names.filter { $0 == "antigravity" }.count, 1)

        let before = names.count
        provider.refreshIfStale(maxAge: 300)
        try await Task.sleep(for: .milliseconds(50))
        let again = await calls.names
        XCTAssertEqual(again.count, before, "Nothing due, nothing read")
    }

    func testOpeningThePanelJustAfterABackgroundRoundReadsTheRest() async throws {
        let calls = Calls()
        let provider = UsageProvider(cacheURL: nil, cliPath: "fixture", fetcher: { name, _ in
            await calls.enter(name); await calls.leave(); return Self.reading(name)
        })
        defer { provider.stop() }
        provider.refresh(providers: ["antigravity"])  // the launch catch-up, finished seconds ago
        try await wait { !provider.isRefreshing }
        provider.refreshIfStale(maxAge: 300)          // what happened when the credits did not show
        try await wait { provider.usages.filter { $0.fetchedAt != nil }.count == UsageProvider.providerOrder.count }
        let names = await calls.names
        XCTAssertEqual(Set(names), Set(UsageProvider.providerOrder),
                       "A round for one provider a moment ago must not block the others")
    }

    // MARK: Gemini card

    func testEpochResetIsUnknownNotLongPassed() throws {
        XCTAssertNil(CodexBarEntry.date("1970-01-01T00:00:00Z"))
        XCTAssertNotNil(CodexBarEntry.date("2026-11-28T03:00:00Z"))
        let json: [[String: Any]] = [["provider": "antigravity", "usage": ["extraRateWindows": [
            ["id": "antigravity-quota-summary-gemini-5h", "title": "Gemini 5-hour",
             "window": ["usedPercent": 17, "windowMinutes": 300, "resetsAt": "1970-01-01T00:00:00Z"]],
        ]]]]
        let usage = try XCTUnwrap(UsageProvider.decode(JSONSerialization.data(withJSONObject: json),
                                                       provider: "antigravity", now: now).usage)
        let window = try XCTUnwrap(usage.windows.first)
        XCTAssertNil(window.resetsAt)
        XCTAssertEqual(usage.windowPresentation(window, at: now), .current)
    }

    func testReadingsCachedByEarlierBuildsAreBroughtUnderCurrentRules() throws {
        let epoch = Date(timeIntervalSince1970: 0)
        var cached = ProviderUsage(provider: "antigravity", fetchedAt: now)
        cached.windows = [
            .init(id: "g5", label: "5시간", group: "Gemini", usedPercent: 17, resetsAt: epoch, resetDescription: nil),
            .init(id: "x5", label: "5시간", group: "Claude / GPT", usedPercent: 0, resetsAt: epoch, resetDescription: nil),
            .init(id: "xw", label: "1주일", group: "Claude / GPT", usedPercent: 0, resetsAt: epoch, resetDescription: nil),
        ]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("usage-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let usages = try JSONSerialization.jsonObject(with: JSONEncoder().encode([cached]))
        try JSONSerialization.data(withJSONObject: ["version": 2, "usages": usages]).write(to: url)

        let gemini = try XCTUnwrap(UsageProvider(cacheURL: url).usages.first { $0.provider == "antigravity" })
        XCTAssertEqual(gemini.windows.map(\.id), ["g5"], "The external-model pool is gone from cached readings too")
        XCTAssertNil(gemini.windows.first?.resetsAt)
    }

    // MARK: Codex credits

    private func codexJSON(credits: Any? = ["remaining": 39_428.05165075, "balanceReadSucceeded": true,
                                            "creditsAvailable": true, "events": []],
                           resets: Any? = ["available": 1, "nextExpiresAt": "2026-12-26T05:45:23Z"]) throws -> Data {
        var entry: [String: Any] = ["provider": "codex", "source": "oauth", "usage": [
            "loginMethod": "plus", "updatedAt": "2026-11-28T03:00:00Z",
            "primary": ["usedPercent": 100, "windowMinutes": 300, "resetsAt": "2026-11-28T05:35:00Z"],
            "secondary": ["usedPercent": 47, "windowMinutes": 10080, "resetsAt": "2026-12-04T15:18:00Z"],
        ]]
        if let credits { entry["credits"] = credits }
        if let resets { entry["resetCredits"] = resets }
        return try JSONSerialization.data(withJSONObject: [entry])
    }

    func testCodexCreditBalanceAndLimitResetsAreRead() throws {
        let usage = try XCTUnwrap(UsageProvider.decode(codexJSON(), provider: "codex", now: now).usage)
        let credits = try XCTUnwrap(usage.codexCredits)
        XCTAssertEqual(credits.remaining ?? -1, 39_428.05165075, accuracy: 0.0001)
        XCTAssertEqual(credits.resetsAvailable, 1)
        XCTAssertEqual(credits.resetExpiresAt, CodexBarEntry.date("2026-12-26T05:45:23Z"))
        XCTAssertEqual(usage.windows.count, 2, "Credits sit beside the rate limits, not in place of them")
        XCTAssertEqual(Theme.creditText(39_428.95), "39,428", "A balance is what is left: rounded down")
        XCTAssertEqual(Theme.compactCreditText(39_428.95), "3.9만", "Short enough to share the card title line")
        XCTAssertEqual(Theme.compactCreditText(30_000), "3만")
        XCTAssertEqual(Theme.compactCreditText(394_280), "39만")
        XCTAssertEqual(Theme.compactCreditText(862.36), "862")
        XCTAssertEqual(CompactUsageView.creditHelp(credits), "크레딧 잔액 39,428 · 한도 재설정권 1회 · 12/26까지")
    }

    func testUnreadableOrAbsentCreditsShowNothingRatherThanZero() throws {
        let unread = try XCTUnwrap(UsageProvider.decode(
            codexJSON(credits: ["remaining": 0, "balanceReadSucceeded": false], resets: ["available": 0]),
            provider: "codex", now: now).usage)
        XCTAssertNil(unread.codexCredits, "A failed balance read is not a balance of 0")
        let none = try XCTUnwrap(UsageProvider.decode(codexJSON(credits: nil, resets: nil), provider: "codex", now: now).usage)
        XCTAssertNil(none.codexCredits)
        let malformed = try XCTUnwrap(UsageProvider.decode(codexJSON(credits: "n/a", resets: 3), provider: "codex", now: now).usage,
                                      "An unexpected credit shape must not cost the quota reading")
        XCTAssertNil(malformed.codexCredits)
        XCTAssertEqual(malformed.windows.count, 2)
        let resetsOnly = try XCTUnwrap(UsageProvider.decode(codexJSON(credits: nil), provider: "codex", now: now).usage)
        XCTAssertNil(resetsOnly.codexCredits?.remaining)
        XCTAssertEqual(resetsOnly.codexCredits?.resetsAvailable, 1)
    }

    func testCreditsAreCachedSoThePanelOpensWithThem() throws {
        let usage = try XCTUnwrap(UsageProvider.decode(codexJSON(), provider: "codex", now: now).usage)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("usage-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let usages = try JSONSerialization.jsonObject(with: JSONEncoder().encode([usage]))
        try JSONSerialization.data(withJSONObject: ["version": 2, "usages": usages]).write(to: url)
        let cached = UsageProvider(cacheURL: url).usages.first { $0.provider == "codex" }
        XCTAssertEqual(cached?.codexCredits, usage.codexCredits)
    }
}
