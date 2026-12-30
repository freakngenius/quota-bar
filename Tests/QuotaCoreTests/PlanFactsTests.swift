import CoreGraphics
import Foundation
import Testing

@testable import QuotaCore

func item(_ name: String, _ credits: Double, _ action: String, _ time: String) -> String {
    #"{"display_name":"\#(name)","credits":\#(credits),"action":"\#(action)","created_at":"\#(time)"}"#
}

/// Plays Higgsfield with a balance that tests can change and a two-page history.
func higgsfieldServer(balance: Box<Double>, history: Box<[String]>, historyWorks: Bool = true) -> FakeServer {
    FakeServer { _, body in
        if body.contains("\"balance\"") {
            return (200, toolAnswer(body, #"{"free_trial":{"status":null},"credits":\#(balance.value),"subscription_plan_type":"ultimate"}"#))
        }
        guard body.contains("\"transactions\"") else { return (200, toolAnswer(body, "")) }
        guard historyWorks else { return (500, "") }
        let page = body.contains("\"cursor\":100") ? 1 : 0
        let items = page < history.value.count ? history.value[page] : ""
        return (200, toolAnswer(body, #"{"items":[\#(items)],"next_cursor":\#(page == 0 ? "100" : "null")}"#))
    }
}

func calls(_ server: FakeServer, _ tool: String) -> Int {
    server.requests.value.filter { String(decoding: $0.httpBody ?? Data(), as: UTF8.self).contains("\"\(tool)\"") }.count
}

let december = [
    item("Nano Banana 3", -0.5, "spend", "2026-12-23T10:00:00.500000Z") + "," + item("Nano Banana 3", 0.5, "refund", "2026-12-23T09:00:00.500000Z"),
    item("Happy Wan Video", -60, "spend", "2026-12-19T10:00:00.500000Z") + "," + item("Subscription Credits", 1200, "grant", "2026-12-18T12:00:00.500000Z") + ","
        + item("Credit Package", 2000, "grant", "2026-12-08T10:00:00.500000Z") + "," + item("Old", -999, "spend", "2026-12-07T10:00:00Z"),
]

@Suite struct HiggsfieldPlan {
    func reader(_ server: FakeServer, _ preferences: Preferences) -> HiggsfieldReader {
        HiggsfieldReader(client: MCPClient(service: .higgsfield, secrets: signedIn(.higgsfield), transport: server), preferences: preferences)
    }

    /// The store saves the counted period after each good answer.
    func read(_ reader: HiggsfieldReader, _ time: Date) async throws -> Reading {
        let reading = try await reader.read(now: time)
        reader.preferences.setCycle(reading.cycle)
        return reading
    }

    @Test func findsPlanSizeUseAndRenewal() async throws {
        let server = higgsfieldServer(balance: Box(3140.5), history: Box(december))
        let reading = try await reader(server, scratchPreferences()).read(now: now)
        let window = reading.windows[0]
        #expect(window.remaining == 3140.5 && abs(window.used! - 60) < 0.001)
        #expect(abs(reading.ringFraction! - 3140.5 / 3200.5) < 0.0001)
        #expect(window.resetsAt == Calendar.current.date(byAdding: .month, value: 1, to: date("2026-12-18T12:00:00Z")))
        #expect(reading.facts?.allowance == 1200)
    }

    @Test func countsAgainOnlyWhenNeeded() async throws {
        let balance = Box(1000.0)
        let history = Box(december)
        let server = higgsfieldServer(balance: balance, history: history)
        let higgsfield = reader(server, scratchPreferences())
        _ = try await read(higgsfield, now)
        #expect(calls(server, "transactions") == 2)
        balance.value = 530
        let spent = try await read(higgsfield, now.addingTimeInterval(300))
        #expect(calls(server, "transactions") == 2 && abs(spent.ringFraction! - 0.5) < 0.0001)
        // A bought pack raises the balance.
        balance.value = 2530
        #expect(try await read(higgsfield, now.addingTimeInterval(600)).ringFraction! > 0.9)
        #expect(calls(server, "transactions") == 4)
    }

    @Test func renewalStartsAFreshRing() async throws {
        let balance = Box(100.0)
        let history = Box(december)
        let higgsfield = reader(higgsfieldServer(balance: balance, history: history), scratchPreferences())
        _ = try await read(higgsfield, now)
        let later = date("2027-01-21T00:00:00Z")
        // Renewal is due but not in the history yet: no made-up date.
        #expect(try await read(higgsfield, later).windows[0].resetsAt == nil)
        history.value = [item("Subscription Credits", 1200, "grant", "2027-01-20T21:00:00.5Z")]
        balance.value = 1200
        let fresh = try await read(higgsfield, later.addingTimeInterval(300))
        #expect(fresh.ringFraction == 1 && fresh.windows[0].resetsAt! > later)
    }

    @Test func missingHistoryKeepsTheBalance() async throws {
        let server = higgsfieldServer(balance: Box(42), history: Box([]), historyWorks: false)
        let reading = try await reader(server, scratchPreferences()).read(now: now)
        #expect(reading.windows[0].remaining == 42 && reading.ringFraction == nil)
    }
}

@MainActor @Suite struct AutomaticFacts {
    @Test func pricesComeFromThePlan() throws {
        #expect(ClaudeReader.facts(#"{"email":"a@b.c","planTier":"max_5x"}"#)?.price == 100)
        #expect(ClaudeReader.facts("nonsense") == nil && ListPrice.claude("new_tier") == nil)
        let codex = try ChatGPTReader.parse(#"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":1},"planType":"prolite"}}}"#, now: now)
        #expect(codex.facts?.price == 100)
        func eleven(_ billing: String) throws -> Double? {
            try ElevenLabsReader.parse(Data(#"{"character_count":1,"character_limit":10\#(billing)}"#.utf8), now: now).facts?.price
        }
        #expect(try eleven(#","next_invoice":{"amount_due_cents":2200},"billing_period":"monthly_period","currency":"usd""#) == 22)
        #expect(try eleven(#","next_invoice":{"amount_due_cents":22000},"billing_period":"annual_period","currency":"usd""#) == nil)
        #expect(try eleven(#","next_invoice":null,"billing_period":"monthly_period","currency":"usd""#) == nil)
    }

    @Test func pageFactsFillGapsAndTypedValuesWin() async throws {
        let preferences = scratchPreferences()
        func page(_ text: String) throws -> Reading {
            try PolarPageReader.parse(text, service: .polar, plan: preferences.plan(.polar), now: now)
        }
        let first = try page(#"{"left": 50, "total": 200, "price": 20, "resets_on": "2027-01-14"}"#)
        let store = UsageStore(readers: [.polar: FakeReader(.success(first))], preferences: preferences, clock: { now })
        await store.refresh(.polar)
        #expect(preferences.price(.polar) == 20 && preferences.allowance(.polar) == 200 && preferences.renewalDay(.polar) == 14)
        // The next page shows only the balance.
        #expect(try page(#"{"left": 20}"#).ringFraction == 0.1)
        preferences.setPrice(.polar, 25)
        #expect(preferences.price(.polar) == 25)
        preferences.setPrice(.polar, nil)
        #expect(preferences.price(.polar) == 20)
        store.accountRemoved(.polar)
        #expect(preferences.facts(.polar) == PlanFacts())
    }

    @Test func priceLookupRunsOnceAndWaitsADayAfterFailure() async throws {
        let clock = Box(now)
        let starts = Box(0)
        let preferences = scratchPreferences()
        let server = FakeServer { _, body in
            if body.contains("polar_start_task") {
                starts.value += 1
                return (200, toolAnswer(body, #"{"task_id":"t\#(starts.value)","state":"working"}"#))
            }
            guard body.contains("polar_get_task") else { return (200, toolAnswer(body, "")) }
            let done = #"{"state":"finished","reply":"{\"left\": 1, \"total\": 9, \"price\": 49}"}"#
            return (200, toolAnswer(body, starts.value == 1 ? #"{"state":"failed"}"# : done))
        }
        let lookup = PolarPageReader(
            service: .higgsfield, client: MCPClient(service: .polar, secrets: signedIn(.polar), transport: server), preferences: preferences)
        let live = Reading(windows: sample(0.5).windows, fetchedAt: now, origin: .live, facts: PlanFacts(allowance: 1200))
        let store = UsageStore(
            readers: [.higgsfield: FakeReader(.success(live))], lookups: [.higgsfield: lookup], preferences: preferences, clock: { clock.value })
        // Nothing is spent before Higgsfield itself works.
        #expect(!store.isLookupDue(.higgsfield))
        await store.refresh(.higgsfield)
        await until { store.lookupProblems[.higgsfield] != nil }
        clock.value = now.addingTimeInterval(3600)
        #expect(starts.value == 1 && !store.isLookupDue(.higgsfield))
        clock.value = now.addingTimeInterval(86400)
        #expect(store.isLookupDue(.higgsfield))
        await store.lookUp(.higgsfield)
        #expect(preferences.price(.higgsfield) == 49 && preferences.allowance(.higgsfield) == 1200)
        clock.value = now.addingTimeInterval(90 * 86400)
        #expect(starts.value == 2 && !store.isLookupDue(.higgsfield))
    }
}

@MainActor @Suite struct SecondReviewRegressions {
    func lookup(_ server: FakeServer, _ preferences: Preferences) -> PolarPageReader {
        PolarPageReader(service: .higgsfield, client: MCPClient(service: .polar, secrets: signedIn(.polar), transport: server), preferences: preferences)
    }

    func finishing(_ reply: String) -> FakeServer {
        FakeServer { _, body in
            if body.contains("polar_start_task") { return (200, toolAnswer(body, #"{"task_id":"t1","state":"working"}"#)) }
            guard body.contains("polar_get_task") else { return (200, toolAnswer(body, "")) }
            let answer = String(decoding: try! JSONSerialization.data(withJSONObject: ["state": "finished", "reply": reply]), as: UTF8.self)
            return (200, toolAnswer(body, answer))
        }
    }

    @Test(arguments: [(#"{"left": null, "price": 49}"#, 49.0), (#"{"left": 5, "price": null}"#, nil), ("Sorry, no page", nil)])
    func aFinishedLookupNeverPaysTwice(_ reply: String, _ price: Double?) async {
        let clock = Box(now)
        let preferences = scratchPreferences()
        preferences.setLastAttempt(.higgsfield, now)
        let store = UsageStore(
            readers: [.higgsfield: FakeReader(.success(sample(0.5)))], lookups: [.higgsfield: lookup(finishing(reply), preferences)],
            preferences: preferences, clock: { clock.value })
        await store.refresh(.higgsfield)
        await store.lookUp(.higgsfield)
        #expect(preferences.price(.higgsfield) == price)
        clock.value += 5 * 86400
        #expect(!store.isLookupDue(.higgsfield))
    }

    @Test func signOutDuringAScanDropsTheOldPeriod() async {
        let reader = GatedReader()
        let preferences = scratchPreferences()
        let store = UsageStore(readers: [.higgsfield: reader], preferences: preferences, clock: { now })
        let read = Task { await store.refresh(.higgsfield) }
        await until { reader.gates.value.count == 1 }
        store.accountRemoved(.higgsfield)
        var old = sample(0.5)
        old.cycle = HiggsfieldReader.Cycle(startedAt: now, allowance: 1200, pool: 1200, balance: 600, scannedAt: now)
        reader.gates.value[0].resume(returning: old)
        await until { reader.gates.value.count == 2 }
        #expect(preferences.cycle() == nil)
        reader.gates.value[1].resume(throwing: ReaderError.needsSetup("Connect"))
        await read.value
        #expect(preferences.cycle() == nil)
    }

    @Test func signOutDuringATaskStartForgetsTheTask() async {
        let preferences = scratchPreferences()
        let server = FakeServer { _, body in
            // The sign-out lands while the start call is on its way.
            if body.contains("polar_start_task") { preferences.setLastAttempt(.higgsfield, nil) }
            return (200, toolAnswer(body, #"{"task_id":"old","state":"working"}"#))
        }
        await #expect(throws: ReaderError.failed("The account changed during the check")) {
            try await lookup(server, preferences).read(now: now)
        }
        #expect(preferences.pendingTask(.higgsfield) == nil)
    }

    @Test func aTaskNobodyKnowsIsForgotten() async {
        let preferences = scratchPreferences()
        preferences.setPendingTask(.higgsfield, "lost")
        let server = FakeServer { _, body in body.contains("polar_get_task") ? (500, "") : (200, toolAnswer(body, "")) }
        _ = try? await lookup(server, preferences).read(now: now)
        #expect(preferences.pendingTask(.higgsfield) == nil)
    }

    @Test func aChangedPlanDropsTheOldPrice() async {
        func codex(_ plan: String) -> Reading {
            try! ChatGPTReader.parse(#"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":1},"planType":"\#(plan)"}}}"#, now: now)
        }
        func higgsfield(_ plan: String) -> Reading {
            Reading(windows: sample(0.5).windows, fetchedAt: now, origin: .live, facts: PlanFacts(allowance: 1200, plan: plan))
        }
        let preferences = scratchPreferences()
        preferences.setLastAttempt(.higgsfield, now)
        let store = UsageStore(
            readers: [
                .chatgpt: FakeReader(.success(codex("pro")), .success(codex("free"))),
                .higgsfield: FakeReader(.success(higgsfield("ultimate")), .success(higgsfield("ultimate")), .success(higgsfield("plus"))),
            ], lookups: [.higgsfield: lookup(finishing(#"{"price": 49}"#), preferences)], preferences: preferences, clock: { now })
        await store.refresh(.chatgpt)
        #expect(preferences.price(.chatgpt) == 200)
        await store.refresh(.chatgpt)
        #expect(preferences.price(.chatgpt) == nil)
        await store.refresh(.higgsfield)
        await store.lookUp(.higgsfield)
        await store.refresh(.higgsfield)
        #expect(preferences.price(.higgsfield) == 49)
        await store.refresh(.higgsfield)
        #expect(preferences.price(.higgsfield) == nil && preferences.lookedUp(.higgsfield) == nil)
    }

    @Test func aRenewalTodayEndsAtMidnight() throws {
        let day = Calendar.current.dateComponents([.year, .month, .day], from: now)
        let text = String(format: #"{"left": 5, "total": 10, "resets_on": "%04d-%02d-%02d"}"#, day.year!, day.month!, day.day!)
        let reset = try #require(try PolarPageReader.parse(text, service: .polar, now: now).windows[0].resetsAt)
        #expect(reset > now && reset.timeIntervalSince(now) <= 25 * 3600)
    }

    @Test func oneFailedHistoryCallKeepsTheRing() async throws {
        let preferences = scratchPreferences()
        preferences.setCycle(
            HiggsfieldReader.Cycle(startedAt: now.addingTimeInterval(-5 * 86400), allowance: 1200, pool: 1200, balance: 600, scannedAt: now.addingTimeInterval(-90000)))
        let server = higgsfieldServer(balance: Box(600), history: Box([]), historyWorks: false)
        let client = MCPClient(service: .higgsfield, secrets: signedIn(.higgsfield), transport: server)
        #expect(try await HiggsfieldReader(client: client, preferences: preferences).read(now: now).ringFraction == 0.5)
    }
}

@Suite struct RealAnswers {
    /// The exact shape Higgsfield sends to this app: a sentence as text, the numbers beside it.
    @Test func structuredNumbersWinOverTheSentence() throws {
        let body =
            "event: message\r\ndata: "
            + #"{"result":{"content":[{"type":"text","text":"Credits: 3140.5 | Plan: ultimate"}],"structuredContent":{"free_trial":{"status":null},"credits":3140.5,"subscription_plan_type":"ultimate"}},"jsonrpc":"2.0","id":7}"#
            + "\r\n\r\n"
        let text = try MCPClient.toolText(Data(body.utf8), id: 7, name: "Higgsfield")
        let balance = try #require(JSONText.decode(HiggsfieldReader.Balance.self, in: text))
        #expect(balance.credits == 3140.5 && balance.subscription_plan_type == "ultimate")
    }

    @MainActor @Test(arguments: [true, false])
    func switchingPolarAccountsFreesAnUnansweredCheck(_ answered: Bool) {
        let preferences = scratchPreferences()
        preferences.setDailyCheck(.midjourney, true)
        preferences.setLastAttempt(.midjourney, now)
        if answered { preferences.saveReading(.midjourney, sample(0.5)) }
        let store = UsageStore(readers: [:], preferences: preferences, clock: { now })
        store.accountRemoved(.polar)
        #expect((preferences.lastAttempt(.midjourney) == nil) == !answered)
    }

    /// The form of Polar's reply for the Midjourney page, with a sentence after the JSON.
    @Test func midjourneyPageAnswer() throws {
        let text = """
            {"left":14.25,"total":15,"price":30,"resets_on":"2027-01-14"}
            I found the Fast time under Usage details → Remaining Fast hours.
            """
        let read = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 10))!
        let reading = try PolarPageReader.parse(text, service: .midjourney, now: read)
        #expect(abs((reading.ringFraction ?? 0) - 0.95) < 0.0001)
        #expect(reading.facts?.price == 30 && reading.facts?.renewalDay == 14)
        #expect(reading.windows[0].resetsAt == Calendar.current.date(from: DateComponents(year: 2027, month: 1, day: 14)))
    }

    @Test func signedOutClaudeCodeSaysSo() {
        let usage = #"{"result":"Estimated cost: $0.0000\nTotal duration (API): 0s"}"#
        #expect(throws: ReaderError.needsSetup("Claude Code is signed out. Run claude auth login in Terminal")) {
            try ClaudeReader.reading(usage: usage, status: #"{"loggedIn":false,"authMethod":"none"}"#, now: now)
        }
        #expect(throws: ReaderError.failed("Claude Code gave no usage numbers")) {
            try ClaudeReader.reading(usage: usage, status: #"{"loggedIn":true}"#, now: now)
        }
    }

    /// The form of the Polar page: monthly credits all used, top-ups left.
    @Test func polarTopUpsCountOnTopOfThePlan() throws {
        let text = #"{"left":9000,"used":150000,"total":150000,"price":null,"resets_on":"2027-01-02"}"#
        let read = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 10))!
        let reading = try PolarPageReader.parse(text, service: .polar, now: read)
        #expect(reading.windows[0].used == 150_000 && reading.windows[0].remaining == 9000)
        #expect(abs((reading.ringFraction ?? 0) - 9000.0 / 159_000) < 0.0001)
        #expect(reading.facts?.allowance == 150_000 && reading.facts?.renewalDay == 2)
    }

    @Test func aRefusedTaskKeepsTheDayAndSaysWhy() async {
        let preferences = scratchPreferences()
        let server = FakeServer { _, body in
            guard body.contains("polar_start_task") else { return (200, toolAnswer(body, "")) }
            return (200, #"{"jsonrpc":"2.0","id":\#(messageID(body)),"result":{"isError":true,"content":[{"type":"text","text":"No device\n is online"}]}}"#)
        }
        let reader = PolarPageReader(
            service: .midjourney, client: MCPClient(service: .polar, secrets: signedIn(.polar), transport: server), preferences: preferences)
        await #expect(throws: ReaderError.refused("Polar says: No device is online")) { try await reader.read(now: now) }
        #expect(preferences.lastAttempt(.midjourney) == nil)
    }
}

@Suite struct BarSettings {
    @Test func orderKeepsEveryServiceOnce() {
        #expect(ServiceID.order(from: []) == ServiceID.allCases)
        #expect(
            ServiceID.order(from: ["polar", "gone", "polar", "claude"]) == [
                .polar, .claude, .chatgpt, .higgsfield, .elevenlabs, .midjourney, .magnific,
            ])
    }

    @Test func barChoicesAreSaved() {
        let preferences = scratchPreferences()
        #expect(!preferences.barVertical && !preferences.barPinned && preferences.barOrder == ServiceID.allCases)
        preferences.barVertical = true
        preferences.barPinned = true
        preferences.barOrder = ServiceID.allCases.reversed()
        #expect(preferences.barVertical && preferences.barPinned && preferences.barOrder == ServiceID.allCases.reversed())
    }

    @Test func barStaysOnTheScreenThatShowsIt() {
        let screens = [CGRect(x: 0, y: 0, width: 1440, height: 900), CGRect(x: 1440, y: 0, width: 1000, height: 900)]
        let bottom = CGRect(x: 1800, y: -120, width: 32, height: 176)
        #expect(BarPlacement.screen(for: bottom, in: screens) == 1)
        #expect(BarPlacement.inside(screens[1], origin: bottom.origin, size: bottom.size) == CGPoint(x: 1800, y: 0))
        #expect(BarPlacement.screen(for: CGRect(x: 2400, y: 500, width: 176, height: 32), in: screens) == 1)
        #expect(BarPlacement.screen(for: CGRect(x: 9000, y: 0, width: 176, height: 32), in: screens) == nil)
    }

    @Test func turningKeepsTheNearestCorner() {
        let area = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let topRight = CGRect(x: 1248, y: 831, width: 176, height: 32)
        #expect(
            BarPlacement.turned(topRight, to: CGSize(width: 32, height: 176), in: area)
                == CGRect(x: 1392, y: 687, width: 32, height: 176))
    }
}
