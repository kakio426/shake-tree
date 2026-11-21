import Foundation
import XCTest
@testable import ShakeTree

/// The fixture is a real Claude Code 2.1.330 `/usage` session on a plan without a five-hour
/// limit, cut off before the per-machine usage breakdown. It draws blanks with cursor moves
/// and redraws after "Refreshing usage…", which is why the screen has to be replayed.
final class ClaudeUsageScreenTests: XCTestCase {
    private let now = CodexBarEntry.date("2026-11-21T03:00:00Z")!

    private func recording() throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "claude-usage-screen", withExtension: "bin",
                                                  subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    private func replay(_ data: Data, chunk: Int = .max) -> TerminalScreen {
        var screen = TerminalScreen(columns: 120, rows: 60)
        var index = data.startIndex
        while index < data.endIndex {
            let end = data.index(index, offsetBy: min(chunk, data.distance(from: index, to: data.endIndex)))
            screen.feed(data[index..<end])
            index = end
        }
        return screen
    }

    func testRecordedScreenReadsLikeTheTerminalShowsIt() throws {
        let text = replay(try recording()).visibleText
        XCTAssertTrue(text.contains("Current week (all models)"), "Blanks drawn as cursor moves must be spaces")
        XCTAssertTrue(text.contains("45% used"))
        XCTAssertTrue(text.contains("Resets Nov 22 at 8pm (Asia/Seoul)"))
        XCTAssertFalse(text.contains("Refreshing usage"), "Erased lines must not linger")
        XCTAssertTrue(ClaudeUsageScreen.isSettled(text))
    }

    func testSplitEscapesAndCharactersGiveTheSameScreen() throws {
        let data = try recording()
        let whole = replay(data).text
        XCTAssertEqual(replay(data, chunk: 1).text, whole)
        XCTAssertEqual(replay(data, chunk: 7).text, whole)
    }

    func testPlanWithoutFiveHourLimitShowsNoSessionWindow() throws {
        let text = replay(try recording()).text
        let payload = try XCTUnwrap(ClaudeUsageScreen.payload(from: text, now: now))
        let usage = try XCTUnwrap(UsageProvider.decode(payload, provider: "claude", now: now).usage)
        XCTAssertNil(usage.windows.first { $0.id == "claude-primary" },
                     "The 'Session' heading is token and cost counters; no five-hour quota is on screen")
        let weekly = try XCTUnwrap(usage.windows.first { $0.id == "claude-secondary" })
        XCTAssertEqual(weekly.usedPercent, 45)
        XCTAssertEqual(weekly.label, "1주일")
        XCTAssertEqual(weekly.resetsAt, CodexBarEntry.date("2026-11-22T11:00:00Z"))
        let fable = try XCTUnwrap((usage.windows + usage.sparkWindows).first { $0.group == "Fable only" })
        XCTAssertEqual(fable.usedPercent, 81)
        XCTAssertEqual(usage.claudeScopeTitle(fable), "Fable 전용")
        XCTAssertEqual(usage.plan, "Pro")
        XCTAssertEqual(usage.source, "claude-usage-screen")
    }

    func testSessionBlockWhenPresentBecomesTheFiveHourWindow() throws {
        let text = """
         ▐▛███▜▌   Claude Code v2.1.330
        ▝▜█████▛▘  Opus 5.5 · Claude Max 20x

          Current session
          ████▌                                              9% used
          Resets 3pm (Asia/Seoul)

          Current week (all models)
          ██████████▌                                        21% used
          Resets Nov 22 at 7:59pm (Asia/Seoul)
        """
        let payload = try XCTUnwrap(ClaudeUsageScreen.payload(from: text, now: now))
        let usage = try XCTUnwrap(UsageProvider.decode(payload, provider: "claude", now: now).usage)
        let session = try XCTUnwrap(usage.windows.first { $0.id == "claude-primary" })
        XCTAssertEqual(session.usedPercent, 9)
        XCTAssertEqual(session.label, "5시간")
        XCTAssertEqual(session.resetsAt, CodexBarEntry.date("2026-11-21T06:00:00Z"))
        XCTAssertEqual(usage.windows.first { $0.id == "claude-secondary" }?.usedPercent, 21)
        XCTAssertEqual(usage.plan, "Max 20x")
    }

    func testLaterRedrawWinsOverAnEarlierFrame() throws {
        let text = """
          Current week (all models)
          ████▌                                              43% used
          Resets Nov 22 at 8pm (Asia/Seoul)
          Current week (all models)
          █████▌                                             45% used
          Resets Nov 22 at 8pm (Asia/Seoul)
        """
        let payload = try XCTUnwrap(ClaudeUsageScreen.payload(from: text, now: now))
        XCTAssertEqual(UsageProvider.decode(payload, provider: "claude", now: now).usage?.windows.first?.usedPercent, 45)
    }

    func testResetTimesAreReadInTheirOwnZoneAndAlwaysLieAhead() {
        func reset(_ text: String, at now: String) -> Date? {
            ClaudeUsageScreen.resetDate(text, now: CodexBarEntry.date(now)!)
        }
        XCTAssertEqual(reset("Nov 22 at 7:59pm (Asia/Seoul)", at: "2026-11-21T03:00:00Z"),
                       CodexBarEntry.date("2026-11-22T10:59:00Z"))
        XCTAssertEqual(reset("3pm (Asia/Seoul)", at: "2026-11-21T03:00:00Z"),
                       CodexBarEntry.date("2026-11-21T06:00:00Z"), "Later today")
        XCTAssertEqual(reset("3pm (Asia/Seoul)", at: "2026-11-21T07:00:00Z"),
                       CodexBarEntry.date("2026-11-22T06:00:00Z"), "Already past today, so tomorrow")
        XCTAssertEqual(reset("12am (UTC)", at: "2026-11-21T03:00:00Z"),
                       CodexBarEntry.date("2026-11-22T00:00:00Z"))
        XCTAssertEqual(reset("Jan 2 at 9am (UTC)", at: "2026-12-30T12:00:00Z"),
                       CodexBarEntry.date("2027-01-02T09:00:00Z"), "Crossing into the new year")
        XCTAssertNil(reset("soon", at: "2026-11-21T03:00:00Z"))
    }

    func testPromptsNeedingTheUserAreNeverTreatedAsReady() {
        let trust = """
         Quick safety check: Is this a project you created or one you trust?
         ❯ 1. No, exit
           2. Yes, I trust this folder
         Enter to confirm · Esc to cancel
        """
        XCTAssertTrue(ClaudeUsageScreen.needsUserDecision(trust))
        XCTAssertFalse(ClaudeUsageScreen.isPromptReady(trust))
        let ready = "Claude Code v2.1.330\n❯ Try \"fix lint errors\"\n⏵⏵ auto mode on (shift+tab to cycle)"
        XCTAssertTrue(ClaudeUsageScreen.isPromptReady(ready))
        XCTAssertFalse(ClaudeUsageScreen.needsUserDecision(ready + "\n/login  Sign in"),
                       "The slash-command menu lists /login without asking anything")
    }

    func testRefreshInProgressIsNotSettled() {
        let text = "  Current week (all models)\n  ██▌   45% used\n  Resets Nov 22 at 8pm (Asia/Seoul)\n  Refreshing usage…"
        XCTAssertFalse(ClaudeUsageScreen.isSettled(text))
    }

    func testCodexbarSessionWithoutResetIsDroppedButARealOneIsKept() throws {
        let observed: [[String: Any]] = [[
            "provider": "claude", "source": "claude",
            "rateWindowLabels": ["primary": "Session", "secondary": "Weekly"],
            "usage": [
                "loginMethod": "Pro", "updatedAt": "2026-11-21T03:00:30Z",
                "primary": ["usedPercent": 44, "windowMinutes": 300],
                "secondary": ["usedPercent": 44, "windowMinutes": 10080, "resetsAt": "2026-11-22T10:59:00Z",
                              "resetDescription": "Resets Nov 22 at 7:59pm (Asia/Seoul)"],
            ],
        ]]
        var windows = try XCTUnwrap(UsageProvider.decode(JSONSerialization.data(withJSONObject: observed),
                                                         provider: "claude", now: now).usage?.windows)
        XCTAssertNotNil(windows.first { $0.id == "claude-primary" }, "codexbar 0.82 reports it")
        windows.removeAll(where: UsageProvider.isUnmeasuredClaudeSession)
        XCTAssertNil(windows.first { $0.id == "claude-primary" })
        XCTAssertEqual(windows.map(\.id), ["claude-secondary"])

        let real = ProviderUsage.WindowDisplay(id: "claude-primary", label: "5시간", group: nil, usedPercent: 12,
                                               resetsAt: now.addingTimeInterval(3600), resetDescription: nil)
        XCTAssertFalse(UsageProvider.isUnmeasuredClaudeSession(real))
    }

    /// The record kinds and shapes a real `/usage` probe leaves (values replaced).
    private func probeSessionFile(adding extra: [[String: Any]] = []) throws -> Data {
        let records: [[String: Any]] = [
            ["type": "mode", "mode": "normal", "sessionId": "s"],
            ["type": "permission-mode", "permissionMode": "auto", "sessionId": "s"],
            ["type": "session-owner", "accountUuid": "a", "organizationUuid": "o", "sessionId": "s"],
            ["type": "system", "subtype": "local_command", "level": "info", "isMeta": false, "sessionId": "s",
             "content": "<command-name>/usage</command-name>\n<command-message>usage</command-message>\n<command-args></command-args>"],
            ["type": "system", "subtype": "local_command", "level": "info", "sessionId": "s",
             "content": "<local-command-stdout>Settings dialog dismissed</local-command-stdout>",
             "commandRun": ["command": "usage", "args": ""]],
            ["type": "data-flow-records", "records": [], "v": 1, "sessionId": "s"],
            ["type": "last-prompt", "leafUuid": "l", "sessionId": "s"],
            ["type": "cost-state", "totalCostUSD": 0, "modelUsage": [:], "sessionId": "s"],
        ] + extra
        let lines = try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    func testOnlyAUsageProbeSessionFileCountsAsRemovable() throws {
        XCTAssertTrue(ClaudeScreenJob.isOnlyUsageProbe(try probeSessionFile()))
        let keep: [(String, [String: Any])] = [
            ("a message", ["type": "user", "message": ["role": "user", "content": "hi"]]),
            ("a reply", ["type": "assistant", "message": [:]]),
            ("another command", ["type": "system", "subtype": "local_command",
                                 "content": "<command-name>/clear</command-name>"]),
            ("another system record", ["type": "system", "subtype": "compact_boundary", "content": ""]),
            ("spending", ["type": "cost-state", "totalCostUSD": 0.01]),
            ("an unknown kind", ["type": "file-history-snapshot"]),
        ]
        for (reason, record) in keep {
            XCTAssertFalse(ClaudeScreenJob.isOnlyUsageProbe(try probeSessionFile(adding: [record])), reason)
        }
        XCTAssertFalse(ClaudeScreenJob.isOnlyUsageProbe(Data()))
        XCTAssertFalse(ClaudeScreenJob.isOnlyUsageProbe(Data("not json\n".utf8)))
    }

    @MainActor
    func testMadeUpSessionCachedBeforeTheFixIsNotShownAgain() throws {
        var cached = ProviderUsage(provider: "claude", plan: "Pro", source: "claude", fetchedAt: now)
        cached.windows = [
            .init(id: "claude-primary", label: "5시간", group: nil, usedPercent: 45, resetsAt: nil, resetDescription: nil),
            .init(id: "claude-secondary", label: "1주일", group: nil, usedPercent: 45,
                  resetsAt: now.addingTimeInterval(86_400), resetDescription: "Resets Nov 22 at 7:59pm (Asia/Seoul)"),
        ]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("usage-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let usages = try JSONSerialization.jsonObject(with: JSONEncoder().encode([cached]))
        try JSONSerialization.data(withJSONObject: ["version": 2, "usages": usages]).write(to: url)

        let claude = try XCTUnwrap(UsageProvider(cacheURL: url).usages.first { $0.provider == "claude" })
        XCTAssertEqual(claude.windows.map(\.id), ["claude-secondary"])
        XCTAssertEqual(claude.fetchedAt, now, "The real weekly reading is kept as it was")
    }

    func testSessionFolderNamingMatchesClaudeCode() {
        let folder = URL(fileURLWithPath: "/Users/someone/Library/Application Support/CodexBar/ClaudeProbe")
        let config = URL(fileURLWithPath: "/tmp/config")
        XCTAssertEqual(ClaudeScreenJob.sessionDirectory(for: folder, configDirectory: config).path,
                       "/tmp/config/projects/-Users-someone-Library-Application-Support-CodexBar-ClaudeProbe")
    }

    /// Drives the real pseudo-terminal job against a stand-in `claude` that waits for `/usage`,
    /// replays the recording and then would sit there for 30 s unless it is closed.
    func testTerminalJobReadsUsageClosesClaudeAndRemovesOnlyItsLaunchStub() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-usage-job-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let work = root.appendingPathComponent("probe", isDirectory: true)
        let config = root.appendingPathComponent("config", isDirectory: true)
        let sessions = ClaudeScreenJob.sessionDirectory(for: work, configDirectory: config)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let stub = try probeSessionFile()
        try stub.write(to: sessions.appendingPathComponent("earlier.jsonl"))
        let launchStub = root.appendingPathComponent("launch-template.jsonl")
        try stub.write(to: launchStub)
        let conversation = root.appendingPathComponent("conversation-template.jsonl")
        try probeSessionFile(adding: [["type": "user", "message": ["role": "user", "content": "keep me"]]])
            .write(to: conversation)
        let fixture = root.appendingPathComponent("screen.bin")
        try recording().write(to: fixture)
        let pidFile = root.appendingPathComponent("pid")
        let script = root.appendingPathComponent("claude")
        try """
        #!/bin/bash
        echo $$ > '\(pidFile.path)'
        printf ' Claude Code v9.9.9\\r\\n ❯ \\r\\n ? for shortcuts\\r\\n'
        IFS= read -r line
        [ "$line" = "/usage" ] || exit 3
        cp '\(launchStub.path)' '\(sessions.path)/launch.jsonl'
        cp '\(conversation.path)' '\(sessions.path)/conversation.jsonl'
        cat '\(fixture.path)'
        exec sleep 30
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let started = Date()
        let job = ClaudeScreenJob(claude: script.path, directory: work, timeout: 10, configDirectory: config)
        let text = try await withCheckedThrowingContinuation { job.start($0) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        let payload = try XCTUnwrap(ClaudeUsageScreen.payload(from: text, now: now))
        XCTAssertEqual(UsageProvider.decode(payload, provider: "claude", now: now).usage?
            .windows.first { $0.id == "claude-secondary" }?.usedPercent, 45)

        let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        var stubGone = false
        var waited = 0
        while waited < 40 && (!stubGone || kill(pid, 0) == 0) {
            try await Task.sleep(for: .milliseconds(100))
            stubGone = !FileManager.default.fileExists(atPath: sessions.appendingPathComponent("launch.jsonl").path)
            waited += 1
        }
        XCTAssertNotEqual(kill(pid, 0), 0, "The stand-in must be closed, not left for its 30 s sleep")
        XCTAssertTrue(stubGone, "The metadata stub this launch wrote is removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessions.appendingPathComponent("conversation.jsonl").path),
                      "Anything with content beyond launch metadata is kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessions.appendingPathComponent("earlier.jsonl").path),
                      "Files that existed before the launch are never touched")
    }

    /// Claude Code keeps animating "Scanning local sessions…" for seconds after the quota is
    /// final. Waiting for a quiet screen made each read take ~8 s instead of ~1.5 s.
    func testTerminalJobDoesNotWaitForTheSpinnerBelowTheQuota() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-usage-spinner-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fixture = root.appendingPathComponent("screen.bin")
        try recording().write(to: fixture)
        let script = root.appendingPathComponent("claude")
        try """
        #!/bin/bash
        printf ' Claude Code v9.9.9\\r\\n ❯ \\r\\n ? for shortcuts\\r\\n'
        IFS= read -r line
        cat '\(fixture.path)'
        while :; do for s in ✢ ✳ ✶ ✻ ✽; do printf '\\r  %s Scanning local sessions…' "$s"; sleep 0.1; done; done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let started = Date()
        let job = ClaudeScreenJob(claude: script.path, directory: root, timeout: 10,
                                  configDirectory: root.appendingPathComponent("config"))
        let text = try await withCheckedThrowingContinuation { job.start($0) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertNotNil(ClaudeUsageScreen.payload(from: text, now: now))
    }

    func testTerminalJobGivesUpOnAPromptInsteadOfAnsweringIt() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-usage-trust-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let answered = root.appendingPathComponent("answered")
        let script = root.appendingPathComponent("claude")
        try """
        #!/bin/bash
        printf ' Claude Code v9.9.9\\r\\n Quick safety check: Is this a project you created or one you trust?\\r\\n ❯ 1. No, exit\\r\\n   2. Yes, I trust this folder\\r\\n'
        IFS= read -r -t 5 line && touch '\(answered.path)'
        exec sleep 30
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let job = ClaudeScreenJob(claude: script.path, directory: root, timeout: 10,
                                  configDirectory: root.appendingPathComponent("config"))
        do {
            _ = try await withCheckedThrowingContinuation { job.start($0) }
            XCTFail("A trust prompt must fail the read so the existing fallback handles it")
        } catch ClaudeUsageReader.Failure.needsAttention {}
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(FileManager.default.fileExists(atPath: answered.path), "Nothing is typed into the prompt")
    }
}
