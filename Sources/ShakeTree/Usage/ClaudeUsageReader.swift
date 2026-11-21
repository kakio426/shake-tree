import Darwin
import Foundation

/// Opens Claude Code in a pseudo-terminal, asks for `/usage` and reads the screen.
///
/// The bundled codexbar 0.82 does the same, but does not recognise Claude Code 2.1.33x's
/// prompt footer and only proceeds after a ~26 s timeout (measured: ready at 0.4 s, quota on
/// screen at ~1 s, codexbar done at 31 s). Any failure here falls back to codexbar.
enum ClaudeUsageReader {
    enum Failure: Error { case unavailable, needsAttention, timeout, launch, tooMuchOutput }

    /// The folder the bundled codexbar helper already launches Claude Code in, so it has been
    /// trusted. A folder of our own would show the trust prompt, which is never answered here.
    static var probeDirectory: URL? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CodexBar/ClaudeProbe", isDirectory: true)
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
            ? url : nil
    }

    static var claudePath: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
                "\(home)/.claude/local/claude"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Returns codexbar-shaped JSON for the `claude` provider.
    static func read(timeout: TimeInterval = 10) async throws -> Data {
        guard let claude = claudePath, let directory = probeDirectory else { throw Failure.unavailable }
        let limiter = UsageProcessLimiter.shared
        try await limiter.acquire()
        do {
            try Task.checkCancellation()
            let job = ClaudeScreenJob(claude: claude, directory: directory, timeout: timeout)
            let text = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { job.start($0) }
            } onCancel: { job.cancel() }
            await limiter.release()
            guard let data = ClaudeUsageScreen.payload(from: text, now: Date()) else { throw Failure.unavailable }
            return data
        } catch {
            await limiter.release()
            throw error
        }
    }
}

/// All mutable state belongs to the serial queue, as in UsageProcessJob. The caller gets its
/// answer as soon as the screen is read; Claude Code is then closed in the background.
final class ClaudeScreenJob: @unchecked Sendable {
    private static let columns = 120
    private static let rows = 60
    private let queue = DispatchQueue(label: "dev.yubyeongju.shaketree.claude-usage", qos: .utility)
    private let process = Process()
    private let timeout: TimeInterval
    private let sessionDirectory: URL
    private var master: Int32 = -1
    private var screen = TerminalScreen(columns: ClaudeScreenJob.columns, rows: ClaudeScreenJob.rows)
    private var reader: DispatchSourceRead?
    private var ticker: DispatchSourceTimer?
    private var continuation: CheckedContinuation<String, any Error>?
    private var startedAt = Date()
    private var sentAt: Date?
    private var lastBlocks: [ClaudeUsageScreen.Block] = []
    private var blocksChangedAt = Date()
    private var received = 0
    private var cancelled = false
    private var finished = false
    private var cleaned = false
    private var sessionsBefore: Set<String> = []

    /// Where Claude Code keeps per-folder session files: every character other than an ASCII
    /// letter or digit in the folder path becomes "-".
    static func sessionDirectory(for directory: URL, configDirectory: URL) -> URL {
        let escaped = String(directory.path.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
        return configDirectory.appendingPathComponent("projects").appendingPathComponent(escaped)
    }

    init(claude: String, directory: URL, timeout: TimeInterval, configDirectory: URL? = nil) {
        self.timeout = timeout
        process.executableURL = URL(fileURLWithPath: claude)
        // No MCP servers, plugins or user hooks: none are needed to show /usage, and each
        // would otherwise start on every refresh.
        process.arguments = ["--strict-mcp-config", "--setting-sources", "local"]
        process.currentDirectoryURL = directory
        var environment = UsageProcess.environment().filter { key, _ in
            key == "CLAUDE_CONFIG_DIR" || !(key.hasPrefix("CLAUDE") || key.hasPrefix("ANTHROPIC"))
        }
        environment["TERM"] = "xterm-256color"
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        process.environment = environment
        // Claude Code writes a small session stub per launch under its projects folder.
        let config = configDirectory
            ?? environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        sessionDirectory = Self.sessionDirectory(for: directory, configDirectory: config)
    }

    func start(_ continuation: CheckedContinuation<String, any Error>) {
        queue.async {
            self.continuation = continuation
            if self.cancelled { self.finish(.failure(CancellationError())); return }
            self.launch()
        }
    }

    func cancel() {
        queue.async {
            self.cancelled = true
            if self.continuation != nil { self.finish(.failure(CancellationError())) }
        }
    }

    private func launch() {
        var slave: Int32 = -1
        var size = winsize(ws_row: UInt16(Self.rows), ws_col: UInt16(Self.columns), ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &size) == 0 else {
            finish(.failure(ClaudeUsageReader.Failure.launch)); return
        }
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
        sessionsBefore = sessionFiles()
        let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        process.standardInput = terminal
        process.standardOutput = terminal
        process.standardError = terminal
        // Strong capture on purpose: the job must outlive the caller until Claude Code exits,
        // or the escalation and the stub cleanup would never run. Cleared on exit.
        process.terminationHandler = { _ in self.queue.async { self.processExited() } }
        startedAt = Date()
        do { try process.run() }
        catch {
            close(slave)
            process.terminationHandler = nil
            finish(.failure(ClaudeUsageReader.Failure.launch)); return
        }
        close(slave)
        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        let descriptor = master
        source.setCancelHandler { close(descriptor) }
        reader = source
        source.resume()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.evaluate() }
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100),
                       leeway: .milliseconds(20))
        ticker = timer
        timer.resume()
    }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while reader != nil {
            let count = read(master, &buffer, buffer.count)
            if count > 0 {
                received += count
                screen.feed(Data(buffer[0..<count]))
                if received > 1_048_576 { finish(.failure(ClaudeUsageReader.Failure.tooMuchOutput)); return }
            } else if count < 0 && errno == EINTR {
                continue
            } else if count < 0 && errno == EAGAIN {
                break
            } else {
                // EOF, or EIO once Claude Code has closed its side. The cancel handler closes
                // the descriptor; forget the number so it is never closed a second time.
                reader?.cancel()
                reader = nil
                master = -1
            }
        }
        evaluate()
    }

    private func evaluate() {
        guard !finished else { return }
        let now = Date()
        let text = screen.visibleText
        if ClaudeUsageScreen.needsUserDecision(text) {
            finish(.failure(ClaudeUsageReader.Failure.needsAttention)); return
        }
        if sentAt == nil {
            // A changed footer must not cost a timeout: once the banner is up, input is read.
            if ClaudeUsageScreen.isPromptReady(text)
                || (text.contains("Claude Code") && now.timeIntervalSince(startedAt) > 3) {
                send()
            }
        } else {
            // Wait for the quota numbers to hold still, not for the screen to: below them a
            // "Scanning local sessions…" spinner keeps drawing for ~7 s after they are final.
            let blocks = ClaudeUsageScreen.blocks(in: text)
            if blocks != lastBlocks { lastBlocks = blocks; blocksChangedAt = now }
            if ClaudeUsageScreen.isSettled(text), now.timeIntervalSince(blocksChangedAt) >= 0.4 {
                finish(.success(screen.text)); return
            }
        }
        if now.timeIntervalSince(startedAt) >= timeout {
            // The weekly quota is on screen but the CLI never finished its own refresh: these
            // are the values it had just shown, which beats waiting on codexbar for 30 s.
            if sentAt != nil, ClaudeUsageScreen.blocks(in: text).contains(where: { $0.kind == .weekly }) {
                finish(.success(screen.text))
            } else {
                finish(.failure(ClaudeUsageReader.Failure.timeout))
            }
        }
    }

    private func send() {
        sentAt = Date()
        write("/usage")
        // Enter after the slash-command menu has settled on /usage.
        queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
            guard let self, !self.finished else { return }
            self.write("\r")
        }
    }

    private func write(_ string: String) {
        guard master >= 0, reader != nil else { return }
        let bytes = Array(string.utf8)
        _ = bytes.withUnsafeBufferPointer { Darwin.write(master, $0.baseAddress, $0.count) }
    }

    private func finish(_ result: Result<String, any Error>) {
        guard !finished else { return }
        finished = true
        ticker?.cancel()
        ticker = nil
        continuation?.resume(with: result)
        continuation = nil
        shutDown()
    }

    /// Closing the terminal and sending SIGHUP is what ends Claude Code promptly (0.8 s);
    /// it ignores SIGTERM and Ctrl-C without a controlling terminal for several seconds.
    private func shutDown() {
        write("\u{1B}")
        if let reader { reader.cancel() } else if master >= 0 { close(master) }
        reader = nil
        master = -1
        guard process.isRunning else {
            if process.processIdentifier != 0 { processExited() }
            return
        }
        let pid = process.processIdentifier
        kill(pid, SIGHUP)
        queue.asyncAfter(deadline: .now() + .milliseconds(1500)) { [self] in
            if process.isRunning && process.processIdentifier == pid { kill(pid, SIGKILL) }
        }
    }

    private func processExited() {
        process.terminationHandler = nil
        if !finished {
            drain()
            if !finished { finish(.failure(ClaudeUsageReader.Failure.launch)) }
        }
        removeLaunchStubs()
    }

    private func sessionFiles() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: sessionDirectory.path)) ?? []
        return Set(names.filter { $0.hasSuffix(".jsonl") })
    }

    /// Removes only session files this launch created that hold nothing but what running
    /// `/usage` writes, as codexbar does for its own runs.
    private func removeLaunchStubs() {
        guard !cleaned else { return }
        cleaned = true
        for name in sessionFiles().subtracting(sessionsBefore) {
            let url = sessionDirectory.appendingPathComponent(name)
            guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
                  size < 64 * 1024, let data = try? Data(contentsOf: url), Self.isOnlyUsageProbe(data)
            else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// True when a session file holds only launch bookkeeping and the `/usage` command with its
    /// result. Any message, any cost, or any record kind not seen in a probe keeps the file:
    /// an unknown kind is left behind rather than guessed to be safe to delete.
    static func isOnlyUsageProbe(_ data: Data) -> Bool {
        let bookkeeping: Set<String> = ["mode", "permission-mode", "session-owner", "data-flow-records", "last-prompt"]
        var records = 0
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D }) else { continue }
            guard let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let type = record["type"] as? String else { return false }
            records += 1
            switch type {
            case _ where bookkeeping.contains(type):
                continue
            case "cost-state":
                guard (record["totalCostUSD"] as? Double ?? 0) == 0 else { return false }
            case "system":
                let command = (record["commandRun"] as? [String: Any])?["command"] as? String
                let content = record["content"] as? String ?? ""
                guard record["subtype"] as? String == "local_command",
                      command == "usage" || content.contains("<command-name>/usage</command-name>")
                else { return false }
            default:
                return false
            }
        }
        return records > 0
    }
}
