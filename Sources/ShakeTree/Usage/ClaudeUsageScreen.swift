import Foundation

/// Just enough of a VT100 to replay Claude Code's TUI into the text a person would see.
///
/// The screen cannot be read as a byte stream: Claude Code draws blanks with cursor moves
/// (`ESC[1C`) rather than spaces, and redraws changed lines in place after "Refreshing
/// usage…". Stripping escapes yields "Currentweek(allmodels)" and stale percentages.
/// Recorded streams only use relative cursor moves, erase-line and save/restore, so those
/// are emulated; colours, modes, titles and terminal queries are skipped.
struct TerminalScreen {
    let columns: Int
    let rows: Int
    private var lines: [[Character]] = [[]]
    private var row = 0
    private var column = 0
    private var saved = (row: 0, column: 0)
    private var pending: [UInt8] = []

    init(columns: Int, rows: Int) {
        self.columns = max(1, columns)
        self.rows = max(1, rows)
    }

    /// Everything drawn, including the banner once it has scrolled away.
    var text: String { Self.join(lines[...]) }

    /// What is on screen now. State checks use this so a "Refreshing usage…" line that
    /// scrolled away is not mistaken for one still showing.
    var visibleText: String { Self.join(lines.suffix(rows)) }

    private static func join(_ lines: ArraySlice<[Character]>) -> String {
        lines.map { line in
            var string = String(line)
            while string.last == " " { string.removeLast() }
            return string
        }.joined(separator: "\n")
    }

    /// The cursor cannot move above what is on the visible screen, like a real terminal.
    private var top: Int { max(0, lines.count - rows) }

    mutating func feed(_ data: Data) {
        pending.append(contentsOf: data)
        let bytes = pending
        var index = 0
        scan: while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case 0x1B:
                // An escape split across reads is completed by the next chunk.
                guard let length = escape(bytes, at: index) else { break scan }
                index += length
            case 0x0D: column = 0; index += 1
            case 0x0A: row += 1; index += 1
            case 0x08: column = max(0, column - 1); index += 1
            case 0x00...0x1F, 0x7F: index += 1
            default:
                let length = byte < 0xC0 ? 1 : byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : 4
                guard index + length <= bytes.count else { break scan }
                for character in String(decoding: bytes[index..<index + length], as: UTF8.self) {
                    put(character)
                }
                index += length
            }
        }
        pending.removeFirst(index)
        // A terminator that never comes must not hold every later byte hostage.
        if pending.count > 4096 { pending.removeAll() }
    }

    private mutating func ensureCursor() {
        while lines.count <= row { lines.append([]) }
        if lines[row].count < column {
            lines[row].append(contentsOf: repeatElement(" ", count: column - lines[row].count))
        }
    }

    private mutating func put(_ character: Character) {
        if column >= columns { column = 0; row += 1 }
        ensureCursor()
        if column < lines[row].count { lines[row][column] = character }
        else { lines[row].append(character) }
        column += 1
    }

    /// Returns the escape's length, or nil when it is not complete yet.
    private mutating func escape(_ bytes: [UInt8], at start: Int) -> Int? {
        guard start + 1 < bytes.count else { return nil }
        switch bytes[start + 1] {
        case UInt8(ascii: "["):
            var index = start + 2
            var isPrivate = false
            if index < bytes.count, [UInt8(ascii: "?"), UInt8(ascii: ">"), UInt8(ascii: "="), UInt8(ascii: "<")]
                .contains(bytes[index]) {
                isPrivate = true
                index += 1
            }
            var parameters: [Int] = []
            var current: Int?
            var hasIntermediate = false
            while index < bytes.count {
                let byte = bytes[index]
                if (0x30...0x39).contains(byte) {
                    current = (current ?? 0) * 10 + Int(byte - 0x30)
                } else if byte == UInt8(ascii: ";") {
                    parameters.append(current ?? 0)
                    current = nil
                } else if (0x20...0x2F).contains(byte) {
                    hasIntermediate = true
                } else if (0x40...0x7E).contains(byte) {
                    if let current { parameters.append(current) }
                    if !isPrivate && !hasIntermediate { control(byte, parameters) }
                    return index - start + 1
                } else {
                    return index - start + 1  // malformed: drop it rather than render junk
                }
                index += 1
            }
            return nil
        case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "^"), UInt8(ascii: "_"):
            var index = start + 2
            while index < bytes.count {
                if bytes[index] == 0x07 { return index - start + 1 }
                if bytes[index] == 0x1B, index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "\\") {
                    return index - start + 2
                }
                index += 1
            }
            return nil
        case UInt8(ascii: "7"):
            saved = (row, column)
            return 2
        case UInt8(ascii: "8"):
            (row, column) = saved
            return 2
        default:
            return 2
        }
    }

    private mutating func control(_ final: UInt8, _ parameters: [Int]) {
        let first = parameters.first ?? 0
        let count = max(1, first)
        switch final {
        case UInt8(ascii: "A"): row = max(top, row - count)
        case UInt8(ascii: "B"): row += count
        case UInt8(ascii: "C"): column = min(columns - 1, column + count)
        case UInt8(ascii: "D"): column = max(0, column - count)
        case UInt8(ascii: "G"): column = min(columns - 1, max(0, first - 1))
        case UInt8(ascii: "H"), UInt8(ascii: "f"):
            row = top + max(0, first - 1)
            column = min(columns - 1, max(0, (parameters.count > 1 ? parameters[1] : 1) - 1))
        case UInt8(ascii: "K"):
            ensureCursor()
            switch first {
            case 0: lines[row].removeSubrange(min(column, lines[row].count)...)
            case 1:
                for index in 0..<min(column + 1, lines[row].count) { lines[row][index] = " " }
            default: lines[row].removeAll()
            }
        case UInt8(ascii: "J") where first == 2 || first == 3:
            for index in top..<lines.count { lines[index].removeAll() }
        default: break
        }
    }
}

/// Reads Claude Code's own `/usage` screen. Only quotas that are actually on screen become
/// windows: plans without a five-hour limit show no "Current session" block, so none is made
/// up (codexbar 0.82 filled that slot with the weekly percentage). The "Session" heading above
/// them is this CLI run's token and cost counters, not a quota.
enum ClaudeUsageScreen {
    struct Block: Equatable {
        enum Kind: Equatable { case session, weekly, weeklyScoped(String) }
        let kind: Kind
        let usedPercent: Double
        let resetText: String?
    }

    static func needsUserDecision(_ text: String) -> Bool {
        // Never answered on the user's behalf. Leaving it to the fallback keeps behaviour
        // identical to before for a folder that has not been trusted, or a signed-out CLI.
        // Whole phrases only: the slash-command menu lists bare command names like "/login".
        ["trust this folder", "Quick safety check", "Select login method", "Not logged in",
         "Please run /login", "Invalid API key"].contains { text.contains($0) }
    }

    static func isPromptReady(_ text: String) -> Bool {
        guard text.contains("Claude Code"), !needsUserDecision(text) else { return false }
        return text.contains("\u{276F}")
            && ["shift+tab", "for shortcuts", "Try \""].contains { text.contains($0) }
    }

    /// Weekly quota is on screen and the CLI's own server refresh has finished, so the
    /// numbers are current rather than its cached first frame.
    static func isSettled(_ text: String) -> Bool {
        !text.contains("Refreshing usage")
            && blocks(in: text).contains { $0.kind == .weekly }
    }

    static func blocks(in text: String) -> [Block] {
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        var result: [Block] = []
        for (index, line) in lines.enumerated() {
            guard let header = kind(ofHeader: line) else { continue }
            var used: Double?
            var reset: String?
            for next in lines.dropFirst(index + 1).prefix(3) {
                if kind(ofHeader: next) != nil { break }
                if used == nil, let percent = percent(in: next) { used = percent; continue }
                if used != nil, next.hasPrefix("Resets ") {
                    reset = String(next.dropFirst("Resets ".count)).trimmingCharacters(in: .whitespaces)
                    break
                }
            }
            if let used { result.append(Block(kind: header, usedPercent: used, resetText: reset)) }
        }
        return result
    }

    /// Plan as Claude Code names it in its banner ("Opus 5.5 · Claude Pro").
    static func plan(in text: String) -> String? {
        for line in text.components(separatedBy: "\n") {
            guard let range = line.range(of: "· Claude ") else { continue }
            let name = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !name.contains("·") { return name }
        }
        return nil
    }

    /// The same JSON shape the bundled codexbar CLI prints, so decoding, grouping, caching
    /// and display stay on the one existing path.
    static func payload(from text: String, now: Date) -> Data? {
        let found = blocks(in: text)
        guard found.contains(where: { $0.kind == .weekly }) else { return nil }
        func window(_ block: Block, minutes: Int) -> [String: Any] {
            var value: [String: Any] = ["usedPercent": block.usedPercent, "windowMinutes": minutes]
            if let reset = block.resetText {
                value["resetDescription"] = "Resets \(reset)"
                if let date = resetDate(reset, now: now) {
                    value["resetsAt"] = ISO8601DateFormatter().string(from: date)
                }
            }
            return value
        }
        var usage: [String: Any] = ["updatedAt": ISO8601DateFormatter().string(from: now)]
        if let plan = plan(in: text) { usage["loginMethod"] = plan }
        // Later blocks are later redraws: an earlier frame left in scrollback must not win.
        var session: Block?
        var weekly: Block?
        var scoped: [(model: String, block: Block)] = []
        for block in found {
            switch block.kind {
            case .session: session = block
            case .weekly: weekly = block
            case .weeklyScoped(let model):
                scoped.removeAll { $0.model == model }
                scoped.append((model, block))
            }
        }
        if let session { usage["primary"] = window(session, minutes: 300) }
        if let weekly { usage["secondary"] = window(weekly, minutes: 10080) }
        if !scoped.isEmpty {
            usage["extraRateWindows"] = scoped.map { model, block in
                let slug = String(model.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" })
                return ["id": "claude-weekly-scoped-\(slug)", "title": "\(model) only",
                        "window": window(block, minutes: 10080)] as [String: Any]
            }
        }
        var labels: [String: String] = ["secondary": "Weekly"]
        if usage["primary"] != nil { labels["primary"] = "Session" }
        let entry: [String: Any] = ["provider": "claude", "source": "claude-usage-screen",
                                    "rateWindowLabels": labels, "usage": usage]
        return try? JSONSerialization.data(withJSONObject: [entry])
    }

    /// "Nov 22 at 7:59pm (Asia/Seoul)", "Nov 22 at 8pm", "3pm (Asia/Seoul)".
    static func resetDate(_ text: String, now: Date) -> Date? {
        let pattern = #"^(?:([A-Z][a-z]{2})[a-z]*\.?\s+(\d{1,2})(?:,\s*(\d{4}))?\s+at\s+)?(\d{1,2})(?::(\d{2}))?\s*([ap]m)\b(?:\s*\(([^)]+)\))?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return nil }
        func group(_ index: Int) -> String? {
            guard let range = Range(match.range(at: index), in: text) else { return nil }
            return String(text[range])
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = group(7).flatMap(TimeZone.init(identifier:)) ?? .current
        guard let hour12 = group(4).flatMap(Int.init), (1...12).contains(hour12) else { return nil }
        let minute = group(5).flatMap(Int.init) ?? 0
        let hour = hour12 % 12 + (group(6)?.lowercased() == "pm" ? 12 : 0)
        var parts = calendar.dateComponents([.year, .month, .day], from: now)
        parts.hour = hour
        parts.minute = minute
        parts.second = 0
        if let month = group(1), let day = group(2).flatMap(Int.init) {
            let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
            guard let number = months.firstIndex(of: month.lowercased()) else { return nil }
            parts.month = number + 1
            parts.day = day
            if let year = group(3).flatMap(Int.init) { parts.year = year }
            guard var date = calendar.date(from: parts) else { return nil }
            // A reset is always ahead; "Jan 2" read on Dec 30 belongs to next year.
            if group(3) == nil, date < now.addingTimeInterval(-180 * 86_400) {
                date = calendar.date(byAdding: .year, value: 1, to: date) ?? date
            }
            return date
        }
        guard var date = calendar.date(from: parts) else { return nil }
        if date < now.addingTimeInterval(-60) {
            date = calendar.date(byAdding: .day, value: 1, to: date) ?? date
        }
        return date
    }

    private static func kind(ofHeader line: String) -> Block.Kind? {
        if line == "Current session" { return .session }
        guard line.hasPrefix("Current week") else { return nil }
        let rest = line.dropFirst("Current week".count).trimmingCharacters(in: .whitespaces)
        if rest.isEmpty || rest == "(all models)" { return .weekly }
        guard rest.hasPrefix("("), rest.hasSuffix(")") else { return nil }
        let model = rest.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        return model.isEmpty ? nil : .weeklyScoped(model)
    }

    private static func percent(in line: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)%\s*used"#),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line),
              let value = Double(line[range]), (0...100).contains(value)
        else { return nil }
        return value
    }
}
