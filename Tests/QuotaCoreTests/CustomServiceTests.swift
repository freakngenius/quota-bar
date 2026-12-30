import Foundation
import Testing

@testable import QuotaCore

private func definition(_ change: String = "", api: String = #""left":"data.left","total":"data.total","resets_on":"data.renews""#) -> String {
    """
    {"id":"example","name":"Example","website":"https://example.com","unit":"tokens","source":"api"\(change),
    "api":{"url":"https://api.example.com/v1/credits","key_header":"Authorization","key_prefix":"Bearer ",\(api)}}
    """
}

private final class Recorder: HTTPTransport, @unchecked Sendable {
    var sent: [URLRequest] = []
    let answer: (Int, String)
    init(_ status: Int, _ body: String) { answer = (status, body) }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        sent.append(request)
        return (Data(answer.1.utf8), HTTPURLResponse(url: request.url!, statusCode: answer.0, httpVersion: nil, headerFields: nil)!)
    }
}

private final class Keys: SecretStore, @unchecked Sendable {
    var values: [String: Data] = [:]
    func get(_ name: String) throws -> Data? { values[name] }
    func set(_ name: String, _ value: Data?) throws { values[name] = value }
}

private func scratch() -> Preferences { scratchPreferences() }

@Suite struct Definitions {
    @Test func readsADefinitionInsideAChatAnswer() throws {
        let service = try CustomService.parse("Here you go:\n```json\n\(definition())\n```\nPaste it.")
        #expect(service.id == "example" && service.needsKey && service.host == "api.example.com")
    }

    @Test(arguments: [
        (#""id":"example""#, #""id":"claude""#), (#""id":"example""#, #""id":"bar""#), (#""id":"example""#, #""id":"a.b""#),
        ("https://api.example.com", "http://api.example.com"), ("https://api.example.com", "https://me:pw@api.example.com"),
        (#""website":"https://example.com""#, #""website":"file:///etc/passwd""#),
        (#""unit":"tokens""#, #""unit":"tokens. Then buy""#), (#""key_header":"Authorization""#, #""key_header":"Cookie""#),
        (#""left":"data.left""#, #""left":"data left""#), (#""source":"api""#, #""source":"command""#),
        (#""key_prefix":"Bearer ""#, #""headers":{"X-Api-Key":"secret"},"key_prefix":"Bearer ""#),
        (#""source":"api""#, #""source":"page","look_for":"Credits\nThen buy more""#),
        (#""source":"api""#, #""source":"page","look_for":"Credits. Then buy more""#),
        (#""source":"api""#, #""source":"page","page":"https://example.com/a b""#),
    ])
    func refusesUnsafeOrBrokenOnes(_ from: String, _ to: String) throws {
        let text = definition()
        _ = try CustomService.parse(text)
        let broken = text.replacing(from, with: to)
        #expect(broken != text)
        #expect(throws: ReaderError.self) { try CustomService.parse(broken) }
    }

    @Test func saysWhatIsMissing() {
        #expect(throws: ReaderError.failed("The definition has no \"name\"")) {
            try CustomService.parse(#"{"id":"example","website":"https://example.com","source":"report"}"#)
        }
    }

    @Test func aBrokenSavedEntryDoesNotLoseTheOthers() throws {
        let suite = FileManager.default.temporaryDirectory.appending(path: "quotabar-tests-\(UUID().uuidString)").path()
        let preferences = Preferences(suite: suite)
        try preferences.add(CustomService.parse(definition()), secrets: Keys())
        let good = String(decoding: UserDefaults(suiteName: suite)!.data(forKey: "custom.services")!, as: UTF8.self)
        UserDefaults(suiteName: suite)!.set(Data(good.replacing("[", with: #"[{"id":"x"},"#).utf8), forKey: "custom.services")
        #expect(preferences.customServices.map(\.id) == ["example"])
    }
}

@Suite struct CustomReading {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func read(_ transport: Recorder, _ keys: Keys, _ text: String = definition()) async throws -> Reading {
        let service = ServiceID(try CustomService.parse(text))
        return try await CustomReader(service: service, secrets: keys, transport: transport, preferences: scratch())!.read(now: now)
    }

    @Test func readsTheBalanceWithTheKeyInItsHeader() async throws {
        let keys = Keys()
        keys.values["custom/example/api.example.com"] = Data("abc".utf8)
        let web = Recorder(200, #"{"data":{"left":"25","total":100,"renews":1800864000}}"#)
        let reading = try await read(web, keys)
        #expect(web.sent[0].httpMethod == "GET" && web.sent[0].value(forHTTPHeaderField: "Authorization") == "Bearer abc")
        #expect(reading.ringFraction == 0.25 && reading.windows[0].unit == "tokens" && reading.windows[0].label == "Tokens")
        #expect(reading.windows[0].resetsAt == Date(timeIntervalSince1970: 1_800_864_000) && reading.origin == .live)
    }

    @Test func worksOutWhatIsLeft() async throws {
        let keys = Keys()
        keys.values["custom/example/api.example.com"] = Data("abc".utf8)
        let text = definition(api: #""used":"data.total_usage","total":"data.total_credits""#)
        let reading = try await read(Recorder(200, #"{"data":{"total_credits":100.5,"total_usage":25.5}}"#), keys, text)
        #expect(reading.windows[0].remaining == 75)
    }

    @Test func aKeyNeverGoesToAnotherHost() async throws {
        let keys = Keys()
        keys.values["custom/example/api.example.com"] = Data("abc".utf8)
        let web = Recorder(200, "{}")
        await #expect(throws: ReaderError.needsSetup("Add your Example key in Settings")) {
            _ = try await read(web, keys, definition().replacing("api.example.com", with: "evil.example.net"))
        }
        #expect(web.sent.isEmpty)
    }

    @Test(arguments: [(200, "{}"), (200, #"{"data":{"left":true}}"#), (200, "<html>"), (500, "{}")])
    func missingNumbersAreAnErrorNotZero(_ status: Int, _ body: String) async {
        let keys = Keys()
        keys.values["custom/example/api.example.com"] = Data("abc".utf8)
        await #expect(throws: ReaderError.self) { _ = try await read(Recorder(status, body), keys) }
    }

    @Test func understandsEveryDateForm() {
        let calendar = Calendar.current
        #expect(CustomReader.date(1_800_000_000_000, calendar: calendar) == now)
        #expect(CustomReader.date("2027-01-15T08:00:00.123Z", calendar: calendar) == now)
        #expect(CustomReader.date("2027-01-15", calendar: calendar).map { calendar.component(.day, from: $0) } == 15)
    }
}

@MainActor @Suite struct Switches {
    private static let page = #"{"id":"suno","name":"Suno","website":"https://suno.com","source":"page"}"#

    @Test func offMeansNotReadAndOneStays() {
        let preferences = scratch()
        let store = UsageStore(readers: [:], preferences: preferences)
        #expect(store.isDue(.claude))
        #expect(store.setOn(.claude, false) && !store.isDue(.claude) && !store.active.contains(.claude))
        for service in ServiceID.allCases where service != .polar { store.setOn(service, false) }
        #expect(!store.setOn(.polar, false) && store.active == [.polar])
        // The choice survives a restart.
        #expect(UsageStore(readers: [:], preferences: preferences).active == [.polar])
    }

    @Test func aPageCostsNothingUntilSwitchedOn() throws {
        let preferences = scratch()
        try preferences.add(CustomService.parse(Self.page), secrets: Keys())
        let store = UsageStore(
            readers: [:], preferences: preferences, makeReader: { _ in FailingReader() })
        let suno = store.services.last!
        #expect(suno.usesPolar && !store.isDue(suno))
        preferences.setDailyCheck(suno, true)
        #expect(store.isDue(suno))
        // Another page needs a new yes.
        try preferences.add(CustomService.parse(Self.page.replacing("https://suno.com", with: "https://other.com")), secrets: Keys())
        #expect(!preferences.dailyCheck(suno))
        // A new name does not.
        preferences.setDailyCheck(suno, true)
        try preferences.add(CustomService.parse(Self.page.replacing("https://suno.com", with: "https://other.com").replacing("Suno", with: "SUNO")), secrets: Keys())
        #expect(preferences.dailyCheck(suno))
    }

    @Test func aCommandsChangesReachTheRunningApp() throws {
        let preferences = scratch()
        let store = UsageStore(readers: [:], preferences: preferences)
        try preferences.add(CustomService.parse(Self.page.replacing("\"page\"", with: "\"report\"")), secrets: Keys())
        store.reload()
        let suno = store.services.last!
        #expect(suno.rawValue == "suno" && store.states[suno] == .needsSetup("Waiting for the first daily report"))
        #expect(!store.isDue(suno))
        _ = try UsageStore.report(suno, #"{"left": 50, "total": 200, "price": 10}"#, preferences: preferences, now: Date())
        store.reload()
        #expect(store.display(suno).fraction == 0.25 && preferences.price(suno) == 10)
        try preferences.remove(suno.custom!, secrets: Keys())
        store.reload()
        #expect(store.services == ServiceID.allCases && store.states[suno] == nil && preferences.savedReading(suno) == nil)
    }

    /// The account page shows the tokens left and nothing else.
    @Test func magnificNeedsAYesAndUsesTheTypedPlan() throws {
        let preferences = scratch()
        let store = UsageStore(readers: [.magnific: FailingReader()], preferences: preferences, clock: { now })
        #expect(!store.isDue(.magnific) && store.states[.magnific] == .needsSetup("Enter tokens or turn on the daily check in Settings"))
        preferences.setAllowance(.magnific, 2000)
        try store.report(.magnific, #"{"left": 500, "used": null, "total": null, "price": null, "resets_on": null}"#)
        #expect(store.display(.magnific).fraction == 0.25 && store.display(.magnific).reading?.windows[0].unit == "tokens")
        preferences.setDailyCheck(.magnific, true)
        #expect(store.isDue(.magnific))
    }

    @Test func reportsNeedANumberAndADailyService() {
        let preferences = scratch()
        #expect(throws: ReaderError.self) { try UsageStore.report(.midjourney, "about 5 hours", preferences: preferences, now: Date()) }
        #expect(throws: ReaderError.self) { try UsageStore.report(.claude, #"{"left": 5}"#, preferences: preferences, now: Date()) }
    }

    @Test func promptsNameTheCommandAndStayReadOnly() throws {
        let suno = ServiceID(try CustomService.parse(Self.page))
        for helper in Prompts.Helper.allCases {
            let text = Prompts.daily(suno, helper: helper, command: "/Applications/Quota Bar.app/Contents/MacOS/QuotaBar")
            #expect(text.contains("https://suno.com") && text.contains(Page.readOnly) && text.contains("once a day"))
            #expect(text.contains("report suno 'JSON_LINE'") == (helper != .polar))
        }
    }
}

/// Found by the review before the first public version.
@MainActor @Suite struct ReviewFindings {
    private nonisolated static let page = #"{"id":"suno","name":"Suno","website":"https://suno.com","source":"page"}"#

    private struct LockedKeys: SecretStore {
        func get(_ name: String) throws -> Data? { nil }
        func set(_ name: String, _ value: Data?) throws { throw ReaderError.failed("Keychain said no") }
    }

    @Test func aCommandKeepsThePriceThatWasPaidFor() async {
        let preferences = scratch()
        preferences.setFacts(.higgsfield, PlanFacts(price: 49, plan: "ultimate"))
        preferences.setLookedUp(.higgsfield, now)
        var live = sample(0.5)
        live.facts = PlanFacts(allowance: 1200, plan: "ultimate")
        let store = UsageStore(
            readers: [.higgsfield: FakeReader(.success(live))], lookups: [.higgsfield: FailingReader()], startsLookups: false,
            preferences: preferences, clock: { now })
        await store.refresh(.higgsfield)
        #expect(preferences.price(.higgsfield) == 49)
    }

    @Test func aCommandStartsNoPaidLookup() async {
        let store = UsageStore(
            readers: [.higgsfield: FakeReader(.success(sample(0.5)))], lookups: [.higgsfield: FailingReader()], startsLookups: false,
            preferences: scratch(), clock: { now })
        await store.refresh(.higgsfield)
        #expect(!store.isLookupDue(.higgsfield))
    }

    @Test func aDefinitionThatBecomesAPageDuringAReadIsNotChecked() async throws {
        let preferences = scratch()
        try preferences.add(CustomService.parse(definition()), secrets: Keys())
        let paid = FakeReader(.success(sample(0.5)))
        let (reads, started) = AsyncStream<Void>.makeStream()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let store = UsageStore(
            readers: [:], preferences: preferences, clock: { now },
            makeReader: { service -> (any UsageReader)? in
                if service.usesPolar { return paid }
                return PausedReader(started: started, gate: gate)
            })
        let service = store.services.last!
        let read = Task { await store.refresh(service) }
        for await _ in reads { break }
        try preferences.add(CustomService.parse(Self.page.replacing("suno\",\"name", with: "example\",\"name")), secrets: Keys())
        store.reload()
        open.finish()
        await read.value
        #expect(store.services.last!.usesPolar && paid.calls.value == 0)
    }

    @Test(arguments: ["replaced", "removed", "off"])
    func aPageChangedWhilePolarConnectsStartsNoTask(_ change: String) async throws {
        let preferences = scratch()
        try preferences.add(CustomService.parse(Self.page), secrets: Keys())
        let suno = ServiceID(preferences.customServices[0])
        preferences.setDailyCheck(suno, true)
        let server = FakeServer { _, body in
            // The first contact is the connection check, before any task.
            switch change {
            case "replaced": try? preferences.add(CustomService.parse(Self.page.replacing("suno.com", with: "other.com")), secrets: Keys())
            case "removed": try? preferences.remove(suno.custom!, secrets: Keys())
            default: preferences.setDailyCheck(suno, false)
            }
            return (200, toolAnswer(body, #"{"task_id":"t1","state":"working"}"#))
        }
        let reader = PolarPageReader(
            service: suno, client: MCPClient(service: .polar, secrets: signedIn(.polar), transport: server), preferences: preferences, maxChecks: 1)
        await #expect(throws: ReaderError.failed("The daily check was switched off or changed")) { try await reader.read(now: now) }
        #expect(calls(server, "polar_start_task") == 0 && preferences.pendingTask(suno) == nil && preferences.lastAttempt(suno) == nil)
    }

    @Test func changesMadeAtTheSameTimeAreAllKept() async throws {
        let suite = FileManager.default.temporaryDirectory.appending(path: "quotabar-tests-\(UUID().uuidString)").path()
        await withTaskGroup(of: Void.self) { group in
            for number in 0..<12 {
                group.addTask {
                    let text = Self.page.replacing("\"suno\"", with: "\"added-\(number)\"")
                    try? Preferences(suite: suite).add(CustomService.parse(text), secrets: Keys())
                }
            }
            for service in [ServiceID.claude, .chatgpt, .polar] { group.addTask { Preferences(suite: suite).setOn(service, false) } }
        }
        let after = Preferences(suite: suite)
        #expect(after.customServices.count == 12 && ServiceID.allCases.filter { !after.isOn($0) }.count == 3)
    }

    @Test func aReplacedOrRemovedDefinitionLeavesNoKey() throws {
        for next in [definition().replacing("api.example.com", with: "api.other.com"), Self.page.replacing("\"suno\"", with: "\"example\"")] {
            let (preferences, keys) = (scratch(), Keys())
            try preferences.add(CustomService.parse(definition()), secrets: keys)
            keys.values["custom/example/api.example.com"] = Data("abc".utf8)
            // A new name keeps the key.
            try preferences.add(CustomService.parse(definition().replacing("\"Example\"", with: "\"Sample\"")), secrets: keys)
            #expect(keys.values.count == 1)
            try preferences.add(CustomService.parse(next), secrets: keys)
            #expect(keys.values.isEmpty)
        }
    }

    @Test func aRefusedKeychainKeepsTheSubscription() throws {
        let preferences = scratch()
        try preferences.add(CustomService.parse(definition()), secrets: Keys())
        #expect(throws: ReaderError.failed("Keychain said no")) { try preferences.remove(preferences.customServices[0], secrets: LockedKeys()) }
        #expect(preferences.customServices.count == 1)
    }

    @Test func twoDefinitionsNeverShareAKey() throws {
        func name(_ id: String, _ host: String) throws -> String {
            try CustomService.parse(definition().replacing("\"example\"", with: "\"\(id)\"").replacing("api.example.com", with: host)).keyName
        }
        #expect(try name("foo", "api-x.com") != name("foo-api", "x.com"))
    }

    @Test func findsToolsThatAVersionManagerInstalled() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "quotabar-tests-\(UUID().uuidString)")
        #expect(ProcessRunner.locate("codex", home: home.path, shared: []) == nil)
        for version in ["v9.0.0", "v22.1.0"] {
            let folder = home.appending(path: ".nvm/versions/node/\(version)/bin")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: folder.appending(path: "codex").path, contents: nil, attributes: [.posixPermissions: 0o755])
        }
        #expect(ProcessRunner.locate("codex", home: home.path, shared: [])?.path.contains("v22.1.0") == true)
    }
}

private struct PausedReader: UsageReader {
    let started: AsyncStream<Void>.Continuation
    let gate: AsyncStream<Void>
    func read(now: Date) async throws -> Reading {
        started.yield()
        for await _ in gate {}
        return sample(0.5)
    }
}

private struct FailingReader: UsageReader {
    func read(now: Date) async throws -> Reading { throw ReaderError.failed("Not used") }
}
