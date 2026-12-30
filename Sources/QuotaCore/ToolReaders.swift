import Foundation

/// Reads the Claude plan limits from Claude Code's own `/usage` command. No model runs and no login is touched.
public struct ClaudeReader: UsageReader {
    public init() {}

    public func read(now: Date) async throws -> Reading {
        guard let tool = ProcessRunner.locate("claude") else {
            throw ReaderError.needsSetup("Install Claude Code to read this")
        }
        let output = try await ProcessRunner().run(
            tool,
            [
                "-p", "/usage", "--output-format", "json", "--no-session-persistence", "--strict-mcp-config",
                "--settings", #"{"disableAllHooks":true}"#,
            ], timeout: 45)
        if output.timedOut { throw ReaderError.failed("Claude Code took too long to answer") }
        // The price is a bonus. Failing to find it must not lose the reading.
        let status = try? await ProcessRunner().run(tool, ["auth", "status", "--json"], timeout: 15)
        return try Self.reading(usage: output.text, status: status?.text, now: now)
    }

    /// Signed out, Claude Code still answers, only without usage lines. The status says which case it is.
    static func reading(usage: String, status: String?, now: Date) throws -> Reading {
        struct Status: Decodable { var loggedIn: Bool? }
        do {
            var reading = try parse(usage, now: now)
            reading.facts = status.flatMap(facts)
            return reading
        } catch {
            if let status, JSONText.decode(Status.self, in: status)?.loggedIn == false {
                throw ReaderError.needsSetup("Claude Code is signed out. Run claude auth login in Terminal")
            }
            throw error
        }
    }

    public static func parse(_ text: String, now: Date) throws -> Reading {
        struct Envelope: Decodable {
            var result: String?
            var is_error: Bool?
        }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(text.utf8)),
            let result = envelope.result
        else { throw ReaderError.failed("Claude Code gave no answer") }
        let windows = result.split(separator: "\n").compactMap { window(String($0), now: now) }
        if windows.isEmpty {
            let lower = result.lowercased()
            if lower.contains("log in") || lower.contains("/login") {
                throw ReaderError.needsSetup("Sign in to Claude Code")
            }
            throw ReaderError.failed("Claude Code gave no usage numbers")
        }
        return Reading(windows: windows, fetchedAt: now, origin: .live)
    }

    /// Takes only the plan tier. The answer also names the account, which is not decoded.
    static func facts(_ text: String) -> PlanFacts? {
        struct Status: Decodable { var planTier: String? }
        guard let tier = JSONText.decode(Status.self, in: text)?.planTier else { return nil }
        return PlanFacts(price: ListPrice.claude(tier), plan: tier)
    }

    static func window(_ line: String, now: Date) -> UsageWindow? {
        guard let match = line.firstMatch(of: /^\s*Current ([^:]+): (\d+(?:\.\d+)?)% used(.*)$/),
            let used = Double(match.2)
        else { return nil }
        let name = String(match.1)
        var resets: Date?
        if let reset = String(match.3).firstMatch(of: /resets (.+?)(?: \(([^)]+)\))?\s*$/) {
            let zone = reset.2.flatMap { TimeZone(identifier: String($0)) } ?? .current
            resets = ResetText.parse(String(reset.1), zone: zone, now: now)
        }
        let wide = name == "session" || name.contains("all models") || name == "week"
        let label =
            name == "session"
            ? "Session" : name.replacing("week (all models)", with: "Weekly").replacing(/^week \((.+)\)$/) { "Weekly, \($0.1)" }
        return UsageWindow(
            label: label, remainingFraction: (100 - used) / 100, used: used, remaining: max(0, 100 - used),
            unit: "%", resetsAt: resets, drivesRing: wide)
    }
}

enum ResetText {
    /// Handles "Jan 2, 2027 at 5am", "Jan 2 at 5:30pm" and "5pm".
    static func parse(_ text: String, zone: TimeZone, now: Date) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        formatter.calendar = calendar
        let clean = text.trimmingCharacters(in: .whitespaces).uppercased()

        for format in ["MMM d, yyyy 'AT' h:mma", "MMM d, yyyy 'AT' ha"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: clean) { return date }
        }
        for format in ["MMM d 'AT' h:mma", "MMM d 'AT' ha", "h:mma", "ha"] {
            formatter.dateFormat = format
            guard let date = formatter.date(from: clean) else { continue }
            let units: Set<Calendar.Component> = format.hasPrefix("MMM") ? [.month, .day, .hour, .minute] : [.hour, .minute]
            return calendar.nextDate(
                after: now, matching: calendar.dateComponents(units, from: date), matchingPolicy: .nextTime)
        }
        return nil
    }
}

/// Reads ChatGPT plan limits from the signed-in Codex tool.
public struct ChatGPTReader: UsageReader {
    public init() {}

    static let requests =
        [
            #"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"quota-bar","version":"1.0.0"}}}"#,
            #"{"method":"initialized"}"#,
            #"{"id":2,"method":"account/rateLimits/read"}"#,
        ].joined(separator: "\n") + "\n"

    static func isAnswer(_ line: String) -> Bool {
        struct Header: Decodable { var id: Int? }
        return (try? JSONDecoder().decode(Header.self, from: Data(line.utf8)))?.id == 2
    }

    public func read(now: Date) async throws -> Reading {
        guard let tool = ProcessRunner.locate("codex") else {
            throw ReaderError.needsSetup("Install Codex to read this")
        }
        let output = try await ProcessRunner().run(
            tool, ["app-server"], input: Self.requests, timeout: 30, until: Self.isAnswer)
        guard let line = output.text.split(separator: "\n").map(String.init).last(where: Self.isAnswer) else {
            throw ReaderError.failed(output.timedOut ? "Codex took too long to answer" : "Codex gave no answer")
        }
        return try Self.parse(line, now: now)
    }

    public static func parse(_ line: String, now: Date) throws -> Reading {
        struct Window: Decodable {
            var usedPercent: Double
            var windowDurationMins: Int?
            var resetsAt: Double?
        }
        struct Limits: Decodable {
            var primary: Window?
            var secondary: Window?
            var planType: String?
        }
        struct Result: Decodable { var rateLimits: Limits }
        struct Failure: Decodable { var message: String }
        struct Answer: Decodable {
            var result: Result?
            var error: Failure?
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: Data(line.utf8)) else {
            throw ReaderError.failed("Codex changed its answer format")
        }
        if let error = answer.error {
            let signedOut = error.message.lowercased().contains("auth") || error.message.lowercased().contains("login")
            throw signedOut
                ? ReaderError.needsSetup("Sign in to Codex with ChatGPT") : ReaderError.failed("Codex could not read limits")
        }
        let limits = answer.result?.rateLimits
        let windows = [limits?.primary, limits?.secondary].compactMap { $0 }.map { window in
            UsageWindow(
                label: "Codex \(name(minutes: window.windowDurationMins))",
                remainingFraction: (100 - window.usedPercent) / 100, used: window.usedPercent,
                remaining: max(0, 100 - window.usedPercent), unit: "%",
                resetsAt: window.resetsAt.map { Date(timeIntervalSince1970: $0) })
        }
        if windows.isEmpty { throw ReaderError.failed("Codex reported no limits") }
        return Reading(
            windows: windows, plan: limits?.planType, fetchedAt: now, origin: .live,
            facts: PlanFacts(price: ListPrice.chatGPT(limits?.planType)))
    }

    static func name(minutes: Int?) -> String {
        switch minutes {
        case nil: "limit"
        case 10080: "weekly"
        case let value? where value % 1440 == 0: "\(value / 1440)-day"
        case let value? where value % 60 == 0: "\(value / 60)-hour"
        case let value?: "\(value)-minute"
        }
    }
}
