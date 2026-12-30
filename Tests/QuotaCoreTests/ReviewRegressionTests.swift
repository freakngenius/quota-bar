import Foundation
import Testing

@testable import QuotaCore

/// Holds every read until the test opens the gate.
final class GatedReader: UsageReader {
    let gates = Box<[CheckedContinuation<Reading, any Error>]>([])
    func read(now: Date) async throws -> Reading {
        try await withCheckedThrowingContinuation { gate in gates.value.append(gate) }
    }
}

@MainActor func until(_ condition: () -> Bool) async {
    for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
}

/// A Polar account whose task moves through the given states, one per poll.
func polarServer(_ states: String..., starts: Box<Int>) -> FakeServer {
    let left = Box(states)
    return FakeServer { _, body in
        if body.contains("polar_start_task") {
            starts.value += 1
            return (200, toolAnswer(body, #"{"task_id":"t\#(starts.value)","state":"working"}"#))
        }
        guard body.contains("polar_get_task") else { return (200, toolAnswer(body, "")) }
        let state = left.value.removeFirst()
        if state == "offline" { return (503, "") }
        return (200, toolAnswer(body, #"{"task_id":"t1","state":"\#(state)","reply":"{\"left\": 40, \"total\": 100}"}"#))
    }
}

@MainActor @Suite struct ReviewRegressions {
    func polar(_ server: FakeServer, _ preferences: Preferences) -> PolarPageReader {
        PolarPageReader(
            service: .polar, client: MCPClient(service: .polar, secrets: signedIn(.polar), transport: server),
            preferences: preferences, maxChecks: 2)
    }

    @Test(arguments: ["waiting", "asking", "offline"]) func paidCheckIsCollectedLaterNotRepeated(_ first: String) async throws {
        let starts = Box(0)
        let clock = Box(now)
        let preferences = scratchPreferences()
        let store = UsageStore(
            readers: [.polar: polar(polarServer(first, "finished", starts: starts), preferences)], preferences: preferences,
            clock: { clock.value })
        await store.refresh(.polar)
        #expect(store.display(.polar).fraction == nil && preferences.pendingTask(.polar) == "t1")
        clock.value += 600
        #expect(store.isDue(.polar))
        await store.refresh(.polar)
        #expect(store.display(.polar).fraction == 0.4 && starts.value == 1)
        #expect(store.display(.polar).reading?.fetchedAt == now)
        clock.value += 600
        #expect(preferences.pendingTask(.polar) == nil && !store.isDue(.polar))
    }

    @Test func failedPaidCheckIsNotRetriedThatDay() async {
        let starts = Box(0)
        let preferences = scratchPreferences()
        let store = UsageStore(
            readers: [.polar: polar(polarServer("failed", starts: starts), preferences)], preferences: preferences,
            clock: { now.addingTimeInterval(starts.value > 0 ? 3600 : 0) })
        await store.refresh(.polar)
        #expect(preferences.pendingTask(.polar) == nil && !store.isDue(.polar))
    }

    @Test func typingAnAllowanceUsesTheWholeNumber() throws {
        let preferences = scratchPreferences()
        preferences.saveReading(
            .polar, try PolarPageReader.parse(#"{"left": 40}"#, service: .polar, now: now))
        let store = UsageStore(readers: [:], preferences: preferences, clock: { now })
        for value in [1.0, 10, 100, 1000] {
            preferences.setAllowance(.polar, value)
            store.settingsChanged(.polar)
        }
        #expect(store.display(.polar).fraction == 0.04)
        for day in [3, 9] {
            preferences.setRenewalDay(.polar, day)
            store.settingsChanged(.polar)
        }
        let reset = try #require(store.display(.polar).reading?.windows[0].resetsAt)
        #expect(Calendar.current.component(.day, from: reset) == 9)
    }

    @Test func typedValuesWinAndClearingRestoresThePage() throws {
        let preferences = scratchPreferences()
        let text = #"{"left": 40, "total": 100, "resets_on": "2027-01-14"}"#
        preferences.saveReading(.polar, try PolarPageReader.parse(text, service: .polar, now: now))
        let store = UsageStore(readers: [:], preferences: preferences, clock: { now })
        func day() -> Int { Calendar.current.component(.day, from: store.display(.polar).reading!.windows[0].resetsAt!) }
        preferences.setAllowance(.polar, 400)
        preferences.setRenewalDay(.polar, 5)
        store.settingsChanged(.polar)
        #expect(store.display(.polar).fraction == 0.1 && day() == 5)
        preferences.setAllowance(.polar, nil)
        preferences.setRenewalDay(.polar, nil)
        store.settingsChanged(.polar)
        #expect(store.display(.polar).fraction == 0.4 && day() == 14)
    }

    @Test func disconnectDuringRefreshStaysDisconnected() async throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let server = FakeServer { request, _ in
            if request.url!.path() == "/token" {
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
            }
            return (200, #"{"access_token":"new","refresh_token":"r2","expires_in":3600}"#)
        }
        let secrets = signedIn(.higgsfield, expires: .distantPast)
        let client = MCPClient(service: .higgsfield, secrets: secrets, transport: server)
        let read = Task.detached { try await client.call("balance", [:], timeout: 5) }
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                _ = entered.wait(timeout: .now() + 5)
                done.resume()
            }
        }
        try await client.disconnect()
        release.signal()
        await #expect(throws: ReaderError.needsSetup("Connect Higgsfield in Settings")) { try await read.value }
        #expect(secrets.get("higgsfield-tokens") == nil)
    }

    @Test func signOutClearsTheOldBalance() {
        let preferences = scratchPreferences()
        preferences.saveReading(.polar, sample(0.5, origin: .daily))
        preferences.setPendingTask(.midjourney, "old")
        let store = UsageStore(readers: [:], preferences: preferences, clock: { now })
        #expect(store.display(.polar).fraction == 0.5)
        store.accountRemoved(.polar)
        #expect(store.states[.polar] == .needsSetup("Connect Polar in Settings"))
        #expect(preferences.pendingTask(.midjourney) == nil)
    }

    @Test func restartKeepsAFailedCheckGray() {
        let preferences = scratchPreferences()
        preferences.saveReading(.polar, sample(0.5, at: now.addingTimeInterval(-86400), origin: .daily))
        preferences.setLastAttempt(.polar, now)
        let display = UsageStore(readers: [:], preferences: preferences, clock: { now }).display(.polar)
        #expect(display.fraction == nil && display.problem == "The last check did not finish")
    }

    @Test func lateAnswersFromTheOldAccountAreDropped() async {
        let reader = GatedReader()
        let store = UsageStore(readers: [.elevenlabs: reader], preferences: scratchPreferences(), clock: { now })
        let first = Task { await store.refresh(.elevenlabs) }
        await until { reader.gates.value.count == 1 }
        store.accountChanged(.elevenlabs)
        reader.gates.value[0].resume(returning: sample(0.9))
        await until { reader.gates.value.count == 2 }
        #expect(store.states[.elevenlabs] == .waiting)
        reader.gates.value[1].resume(throwing: ReaderError.needsSetup("Add key"))
        await first.value
        #expect(store.states[.elevenlabs] == .needsSetup("Add key"))
    }

    @Test func typedHoursBeatACheckAlreadyRunning() async {
        let reader = GatedReader()
        let store = UsageStore(readers: [.midjourney: reader], preferences: scratchPreferences(), clock: { now })
        let check = Task { await store.refresh(.midjourney) }
        await until { reader.gates.value.count == 1 }
        store.enter(.midjourney, left: 6, total: 30)
        reader.gates.value[0].resume(returning: sample(0.9, origin: .daily))
        await check.value
        #expect(store.display(.midjourney).fraction == 0.2)
    }

    @Test func checksThatStartTogetherShareOneSession() async throws {
        let server = FakeServer { _, body in (200, toolAnswer(body, "ok")) }
        let client = MCPClient(service: .polar, secrets: signedIn(.polar), transport: server)
        async let one: Void = client.prepare()
        async let two: Void = client.prepare()
        _ = try await (one, two)
        try await client.prepare()
        let bodies = server.requests.value.map { String(decoding: $0.httpBody!, as: UTF8.self) }
        #expect(bodies.filter { $0.contains("\"initialize\"") }.count == 1)
        #expect(bodies[1].contains("initialized"))
    }

    @Test func aStubbornToolIsStopped() async throws {
        let start = Date()
        let output = try await ProcessRunner().run(
            URL(fileURLWithPath: "/bin/sh"), ["-c", "trap '' TERM; echo ready; while :; do sleep 0.2; done"], timeout: 30,
            until: { $0 == "ready" })
        #expect(!output.timedOut && Date().timeIntervalSince(start) < 6)
    }

    @Test func exactlyTenPercentLeftIsAmber() throws {
        let reading = try ClaudeReader.parse(claudeAnswer("Current session: 90% used"), now: now)
        #expect(RingDisplay(state: .ok(reading), now: now).level == .low)
    }
}
