import Foundation
import Testing

@testable import QuotaCore

let panama = TimeZone(identifier: "America/Panama")!
func date(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }
let now = date("2026-12-30T04:00:00Z")

func claudeAnswer(_ result: String) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: ["is_error": false, "result": result]), as: UTF8.self)
}

@Suite struct ClaudeParsing {
    @Test func readsAnswer() throws {
        let reading = try ClaudeReader.parse(
            claudeAnswer(
                """
                You are currently using your subscription to power your Claude Code usage

                Current session: 91% used · resets 11:30pm (America/Panama)
                Current week (all models): 42% used · day 4 of 7 · resets Jan 2, 2027 at 5am (America/Panama)
                Current week (Fable): 97% used · resets Jan 2, 2027 at 5am (America/Panama)

                Last 24h · 1000 requests · 20 sessions
                  93%  Start fresh when you switch tasks · run /clear
                """), now: now)
        #expect(reading.windows.map(\.label) == ["Session", "Weekly", "Weekly, Fable"])
        #expect(reading.windows[0].resetsAt == date("2026-12-30T04:30:00Z"))
        #expect(reading.windows[1].resetsAt == date("2027-01-02T10:00:00Z"))
        // The session is tightest. The one-model limit must not drive the ring.
        #expect(abs(reading.ringFraction! - 0.09) < 0.0001)
    }

    @Test func missingNumbersAreAnErrorNotZero() {
        #expect(throws: ReaderError.failed("Claude Code gave no usage numbers")) {
            try ClaudeReader.parse(claudeAnswer("All good"), now: now)
        }
        #expect(throws: ReaderError.needsSetup("Sign in to Claude Code")) {
            try ClaudeReader.parse(claudeAnswer("Not logged in. Please run /login"), now: now)
        }
        #expect(throws: ReaderError.failed("Claude Code gave no answer")) { try ClaudeReader.parse("", now: now) }
    }

    @Test func resetWithoutYearRollsForward() {
        #expect(ResetText.parse("Jan 2 at 5:30pm", zone: panama, now: now) == date("2027-01-02T22:30:00Z"))
        #expect(ResetText.parse("soon", zone: panama, now: now) == nil)
    }
}

@Suite struct OtherParsing {
    @Test func chatGPT() throws {
        let reading = try ChatGPTReader.parse(
            #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":17,"windowDurationMins":10080,"resetsAt":1799200000},"secondary":{"usedPercent":60,"windowDurationMins":300,"resetsAt":null},"planType":"prolite"}}}"#,
            now: now)
        #expect(reading.windows.map(\.label) == ["Codex weekly", "Codex 5-hour"])
        #expect(abs(reading.ringFraction! - 0.4) < 0.0001)
        #expect(throws: ReaderError.failed("Codex reported no limits")) {
            try ChatGPTReader.parse(#"{"id":2,"result":{"rateLimits":{"primary":null}}}"#, now: now)
        }
        #expect(throws: ReaderError.needsSetup("Sign in to Codex with ChatGPT")) {
            try ChatGPTReader.parse(#"{"id":2,"error":{"message":"authentication required"}}"#, now: now)
        }
    }

    @Test func elevenLabs() throws {
        let reading = try ElevenLabsReader.parse(
            Data(#"{"tier":"creator","character_count":120000,"character_limit":100000,"next_character_count_reset_unix":1799200000}"#.utf8),
            now: now)
        #expect(reading.ringFraction == 0)
        #expect(reading.windows[0].remaining == 0)
        #expect(throws: ReaderError.self) { try ElevenLabsReader.parse(Data("{}".utf8), now: now) }
    }

    @Test func polarPage() throws {
        func parse(_ text: String, _ service: ServiceID = .polar) throws -> Reading {
            try PolarPageReader.parse(text, service: service, now: now)
        }
        let reading = try parse(#"Here you go: {"left": 2500, "total": 10000, "resets_on": "2027-01-14"} Done."#)
        #expect(reading.ringFraction == 0.25 && reading.origin == .daily)
        #expect(Calendar.current.dateComponents([.day, .hour], from: reading.windows[0].resetsAt!) == DateComponents(day: 14, hour: 0))
        // An empty account, with no total.
        #expect(try parse(#"{"left": 0, "total": null, "resets_on": null}"#).ringFraction == 0)
        #expect(try parse(#"{"left": 5, "total": 10, "resets_on": "2027-02-31"}"#).windows[0].resetsAt == nil)
        for bad in ["", "no idea", #"{"left": null}"#, #"{"left": -4, "total": 10}"#] {
            #expect(throws: ReaderError.failed("Polar found no balance on the page")) { try parse(bad) }
        }
    }

    @Test func renewalDays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = panama
        #expect(Renewal.next(day: 31, after: date("2027-02-10T12:00:00Z"), calendar: calendar) == date("2027-02-28T05:00:00Z"))
        #expect(Renewal.next(day: 29, after: now, calendar: calendar) == date("2027-01-29T05:00:00Z"))
        #expect(Renewal.next(day: 0, after: now, calendar: calendar) == nil)
    }

    @Test func toastWording() {
        let window = UsageWindow(label: "Credits", remainingFraction: 0.2, used: 80000, remaining: 20000, unit: "credits", resetsAt: nil)
        #expect(Wording.usage(window) == "80,000 used, 20,000 credits left")
        #expect(Wording.reset(date("2027-01-02T10:00:00Z"), zone: panama).contains("Jan 2"))
        #expect(Wording.reset(nil) == "Reset date not known")
        #expect(Wording.price(20) == "$20/mo" && Wording.price(nil) == nil)
    }
}

@Suite struct Processes {
    @Test func timesOutAndStopsEarly() async throws {
        let start = Date()
        let slow = try await ProcessRunner().run(URL(fileURLWithPath: "/bin/sleep"), ["20"], timeout: 0.3)
        #expect(slow.timedOut)
        let early = try await ProcessRunner().run(
            URL(fileURLWithPath: "/bin/cat"), [], input: "one\ntwo\n", timeout: 10, until: { $0 == "two" })
        #expect(early.text == "one\ntwo\n" && !early.timedOut)
        #expect(Date().timeIntervalSince(start) < 8)
    }
}
