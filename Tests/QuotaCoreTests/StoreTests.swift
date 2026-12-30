import Foundation
import Testing

@testable import QuotaCore

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

struct FakeReader: UsageReader {
    let results: Box<[Result<Reading, ReaderError>]>
    let calls = Box(0)
    init(_ results: Result<Reading, ReaderError>...) { self.results = Box(results) }
    func read(now: Date) async throws -> Reading {
        calls.value += 1
        guard !results.value.isEmpty else { throw ReaderError.needsSetup("No more test answers") }
        return try results.value.removeFirst().get()
    }
}

func sample(_ fraction: Double, at time: Date = now, origin: ReadingOrigin = .live, resets: Date? = nil) -> Reading {
    Reading(
        windows: [UsageWindow(label: "Weekly", remainingFraction: fraction, unit: "%", resetsAt: resets)], fetchedAt: time,
        origin: origin)
}

/// A full path keeps test settings in the temporary folder instead of the user's Preferences folder.
func scratchPreferences() -> Preferences {
    Preferences(suite: FileManager.default.temporaryDirectory.appending(path: "quotabar-tests-\(UUID().uuidString)").path())
}

@Suite struct Rings {
    @Test func colorsFollowWhatIsLeft() {
        func level(_ value: Double) -> RingLevel { RingDisplay(state: .ok(sample(value)), now: now).level }
        #expect([level(0.25), level(0.249), level(0.10), level(0.099), level(0)] == [.good, .low, .low, .critical, .critical])
    }

    @Test func oldOrResetReadingsGoGray() {
        let old = RingDisplay(state: .ok(sample(0.5, at: now.addingTimeInterval(-3600))), now: now)
        #expect(old.fraction == nil && old.level == .unknown && old.problem == "Reading is out of date")
        let reset = RingDisplay(state: .ok(sample(0.5, origin: .daily, resets: now.addingTimeInterval(-1))), now: now)
        #expect(reset.fraction == nil && reset.problem == "Allowance has reset since this reading")
        let failed = RingDisplay(state: .failed("No internet connection", last: sample(0.5)), now: now)
        #expect(failed.fraction == nil && failed.reading != nil)
    }
}

@MainActor @Suite struct Scheduling {
    @Test func failureKeepsLastReadingButNotAsCurrent() async {
        let store = UsageStore(
            readers: [.claude: FakeReader(.success(sample(0.5)), .failure(.failed("Down")))],
            preferences: scratchPreferences(), clock: { now })
        await store.refresh(.claude)
        #expect(store.display(.claude).fraction == 0.5)
        await store.refresh(.claude)
        #expect(store.states[.claude] == .failed("Down", last: sample(0.5)))
        #expect(store.display(.claude).fraction == nil)
    }

    @Test func liveAndDailyPeriods() async {
        let clock = Box(now)
        let preferences = scratchPreferences()
        let store = UsageStore(
            readers: [.claude: FakeReader(.success(sample(0.5)))], preferences: preferences, clock: { clock.value })
        #expect(store.isDue(.claude))
        await store.refresh(.claude)
        clock.value = now.addingTimeInterval(299)
        #expect(!store.isDue(.claude))
        clock.value = now.addingTimeInterval(300)
        #expect(store.isDue(.claude))

        #expect(store.isDue(.polar))
        preferences.setLastAttempt(.polar, clock.value)
        #expect(!store.isDue(.polar))
        clock.value += 86399
        #expect(!store.isDue(.polar))
        clock.value += 1
        #expect(store.isDue(.polar))
    }

    @Test func midjourneyNeverChecksUntilSwitchedOn() {
        let preferences = scratchPreferences()
        let store = UsageStore(readers: [:], preferences: preferences, clock: { now })
        #expect(!store.isDue(.midjourney))
        preferences.setDailyCheck(.midjourney, true)
        #expect(store.isDue(.midjourney))
    }

    @Test func typedHoursSurviveRestartAndFollowSettings() {
        let preferences = scratchPreferences()
        let store = UsageStore(readers: [:], preferences: preferences, clock: { now })
        store.enter(.midjourney, left: 3, total: 30)
        #expect(store.display(.midjourney).fraction == 0.1)
        preferences.setAllowance(.midjourney, 15)
        preferences.setRenewalDay(.midjourney, 21)
        store.settingsChanged(.midjourney)
        let again = UsageStore(readers: [:], preferences: preferences, clock: { now }).display(.midjourney)
        #expect(again.fraction == 0.2 && again.reading?.origin == .manual && again.reading?.windows[0].resetsAt != nil)
    }
}
