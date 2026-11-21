import AppKit
import SwiftUI
import XCTest
@testable import ShakeTree

@MainActor
final class UsageRefreshPresentationTests: XCTestCase {
    func testDetailPresentationKeepsLastReadingWhileRefreshingAndReplacesItOnSuccess() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let cached = ProviderUsage.WindowDisplay(id: "weekly", label: "1주일", group: nil,
            usedPercent: 52, resetsAt: now.addingTimeInterval(60), resetDescription: nil)
        var usage = ProviderUsage(provider: "claude")
        usage.refreshState = .loading(now)
        XCTAssertFalse(usage.hasLastObservation)
        XCTAssertEqual(usage.windowPresentation(cached, at: now), .unavailable)
        XCTAssertNil(usage.lastObservationText(at: now))

        usage.fetchedAt = now.addingTimeInterval(-7200)
        usage.windows = [cached]
        XCTAssertTrue(usage.hasLastObservation)
        XCTAssertEqual(usage.windowPresentation(cached, at: now), .previous)
        XCTAssertNotNil(usage.lastObservationText(at: now))
        XCTAssertEqual(usage.windowPresentation(cached, at: now.addingTimeInterval(60)), .resetPassed)
        usage.issue = "네트워크 연결 확인 필요"
        usage.refreshState = .idle
        XCTAssertEqual(usage.windowPresentation(cached, at: now), .previous)

        let fresh = ProviderUsage.WindowDisplay(id: "weekly", label: "1주일", group: nil,
            usedPercent: 65, resetsAt: now.addingTimeInterval(3600), resetDescription: nil)
        usage = ProviderUsage(provider: "claude", fetchedAt: now, windows: [fresh])
        XCTAssertEqual(usage.windowPresentation(fresh, at: now), .current)
        XCTAssertEqual(usage.windows.first?.usedPercent, 65)
    }

    func testClaudeQuotaDetailIncludesAllMeasuredBucketsAndScrolls() throws {
        _ = NSApplication.shared
        let now = try XCTUnwrap(CodexBarEntry.date("2026-11-15T01:00:00Z"))
        let file = try XCTUnwrap(Bundle.module.url(forResource: "claude-multi-window", withExtension: "json", subdirectory: "Fixtures"))
        let usage = try XCTUnwrap(UsageProvider.decode(Data(contentsOf: file), provider: "claude", now: now).usage)
        XCTAssertEqual(usage.claudeSharedWindows.map(\.label), ["5시간", "1주일"])
        XCTAssertEqual(usage.claudeSharedWindows.map(\.usedPercent), [32, 16])
        XCTAssertEqual(usage.claudeScopedWindows.map { usage.claudeScopeTitle($0) }, ["Sonnet 전용", "Fable 전용", "Opus 전용"])
        XCTAssertEqual(usage.claudeExtraUsage?.used, 12)
        XCTAssertEqual(usage.claudeExtraUsage?.limit, 25)
        let cache = try JSONDecoder().decode(ProviderUsage.self, from: JSONEncoder().encode(usage))
        XCTAssertEqual(cache, usage)

        let model = AppModel(keepAwake: KeepAwake(defaults: nil), defaults: nil)
        model.updateUsage([usage], statusText: "확인 완료")
        let host = NSHostingView(rootView: DetailWindowView(model: model, page: .usage("claude"))
            .frame(width: 350, height: 260))
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 350, height: 260),
            styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = host
        panel.orderFront(nil)
        defer { panel.orderOut(nil); panel.contentView = nil; panel.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        let scroll = try XCTUnwrap(scrollViews(host).first)
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 90))
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
    }

    func testUnifiedOverviewShowsEveryMeasuredRowAndScrollsOnSmallScreens() throws {
        _ = NSApplication.shared
        let now = Date()
        func window(_ id: String, _ label: String, _ used: Double, group: String? = nil) -> ProviderUsage.WindowDisplay {
            .init(id: id, label: label, group: group, usedPercent: used, resetsAt: now.addingTimeInterval(3600), resetDescription: nil)
        }
        let codex = ProviderUsage(provider: "codex", fetchedAt: now,
            windows: [window("codex-5h", "5시간", 60), window("codex-week", "1주일", 20)],
            sparkWindows: [window("codex-spark", "5시간", 95)])
        let claude = ProviderUsage(provider: "claude", fetchedAt: now,
            windows: [window("claude-fable", "1주일", 30, group: "Fable only"),
                      window("claude-primary", "5시간", 70), window("claude-secondary", "1주일", 40)])
        let antigravity = ProviderUsage(provider: "antigravity", fetchedAt: now,
            windows: [window("agy-gemini-5h", "5시간", 35, group: "Gemini"),
                      window("agy-gemini-week", "1주일", 20, group: "Gemini"),
                      window("agy-external-5h", "5시간", 90, group: "Claude / GPT"),
                      window("agy-external-week", "1주일", 10, group: "Claude / GPT"),
                      window("agy-argon-week", "1주일", 45, group: "Gemini 4 Argon")])
        var grok = ProviderUsage(provider: "grok")
        grok.refreshState = .queued
        let cases = [codex, claude, antigravity, grok]
        let rows = cases.map { CompactUsageView.quotaRows($0, at: now) }
        XCTAssertEqual(rows.map(\.count), [3, 3, 5, 0])
        XCTAssertEqual(rows[0].map(\.label), ["5시간", "1주일", "Spark · 5시간"])
        XCTAssertEqual(rows[1].map(\.label), ["공통 · 5시간", "공통 · 1주일", "Fable 전용 · 1주일"])
        XCTAssertEqual(rows[1].map(\.barFraction), [0.30, 0.60, 0.70])
        XCTAssertEqual(rows[2].map(\.label), ["Gemini · 5시간", "Gemini · 1주일", "외부 모델 · 5시간",
                                              "외부 모델 · 1주일", "Gemini 4 Argon · 1주일"])

        let model = AppModel(keepAwake: KeepAwake(defaults: nil), defaults: nil)
        model.updateUsage(cases, statusText: "확인 완료")
        let controller = MainPanelController(model: model, maximumHeight: 290)
        controller.show()
        defer { controller.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        let host = try XCTUnwrap(controller.hostedViewForDiagnostics)
        func findScroll(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(findScroll).first
        }
        let scroll = try XCTUnwrap(findScroll(host))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertLessThanOrEqual(host.frame.height, 290)
        XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.frame.height))
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0, "The AI rows are reachable within the height-capped menu")

        if let directory = ProcessInfo.processInfo.environment["SHAKETREE_QA_OUTPUT"] {
            let snapshot = NSHostingView(rootView: CompactUsageView(model: model).padding(14).frame(width: Theme.panelWidth)
                .background(Color(nsColor: .windowBackgroundColor)))
            snapshot.appearance = NSAppearance(named: .aqua)
            snapshot.setFrameSize(snapshot.fittingSize)
            let panel = NSWindow(contentRect: snapshot.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.contentView = snapshot
            panel.orderFront(nil)
            defer { panel.orderOut(nil); panel.contentView = nil; panel.close() }
            snapshot.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            let bitmap = try XCTUnwrap(snapshot.bitmapImageRepForCachingDisplay(in: snapshot.bounds))
            snapshot.cacheDisplay(in: snapshot.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("unified-usage-overview.png"))
        }
    }

    func testOvernightLoadingPresentationIsCompactAndHasNoUnsupportedCard() throws {
        _ = NSApplication.shared
        let now = Date()
        let window = ProviderUsage.WindowDisplay(id: "weekly", label: "1주일", group: nil,
            usedPercent: 52, resetsAt: now.addingTimeInterval(86400), resetDescription: nil)
        let codex = ProviderUsage(provider: "codex", plan: "pro", fetchedAt: now, windows: [window])
        var claude = ProviderUsage(provider: "claude", plan: "Pro", fetchedAt: now.addingTimeInterval(-86400), windows: [window])
        claude.refreshState = .loading(now.addingTimeInterval(-12))
        let url = try XCTUnwrap(Bundle.module.url(forResource: "antigravity-0.82", withExtension: "json", subdirectory: "Fixtures"))
        var antigravity = try XCTUnwrap(UsageProvider.decode(Data(contentsOf: url), provider: "antigravity", now: now).usage)
        antigravity.fetchedAt = now.addingTimeInterval(-86400)
        antigravity.refreshState = .queued
        var grok = ProviderUsage(provider: "grok", fetchedAt: now.addingTimeInterval(-86400), windows: [window])
        grok.refreshState = .queued
        let notice = ProviderUsage(provider: "gemini", issue: ProviderUsage.geminiMigrationNotice)
        let usages = [codex, claude, antigravity, notice, grok]
        XCTAssertEqual(UsageGridView.visibleUsages(usages).map(\.provider), ["codex", "claude", "antigravity", "grok"])
        XCTAssertFalse(claude.hasCurrentValues(at: now))
        XCTAssertFalse(antigravity.hasCurrentValues(at: now))
        let view = UsageGridView(usages: usages, isRefreshing: true)
            .padding(10).frame(width: 320).fixedSize(horizontal: false, vertical: true)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .aqua)
        let size = host.fittingSize
        XCTAssertGreaterThan(size.height, 100)
        XCTAssertLessThan(size.height, 440, "Overnight state must not expand every expired quota into repeated warnings")
        host.setFrameSize(size)
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = host
        panel.orderFront(nil)
        defer { panel.orderOut(nil); panel.contentView = nil; panel.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        if let directory = ProcessInfo.processInfo.environment["SHAKETREE_QA_OUTPUT"] {
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("overnight-loading.png"))
        }
    }
}
