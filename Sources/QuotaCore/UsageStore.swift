import Combine
import Foundation

@MainActor
public final class UsageStore: ObservableObject {
    @Published public private(set) var states: [ServiceID: ServiceState]
    public let preferences: Preferences
    /// Why a plan lookup has not worked yet.
    @Published public private(set) var lookupProblems: [ServiceID: String] = [:]
    /// Every service in bar order, also those that are off.
    @Published public private(set) var services: [ServiceID] = []
    private var readers: [ServiceID: any UsageReader]
    /// Makes the reader for an added subscription, or nil when its numbers come from outside.
    private let makeReader: (ServiceID) -> (any UsageReader)?
    /// Paid page checks that find the price of a live service whose connection does not report it.
    private let lookups: [ServiceID: any UsageReader]
    /// Off for commands, which end before anyone could collect a paid answer.
    private let startsLookups: Bool
    private var lookingUp: Set<ServiceID> = []
    private var lastLookupTry: [ServiceID: Date] = [:]
    private let clock: () -> Date
    private var running: Set<ServiceID> = []
    private var lastLiveAttempt: [ServiceID: Date] = [:]
    /// Goes up when the account or a typed value changes, so an answer already on its way is dropped.
    private var versions: [ServiceID: Int] = [:]
    private var timer: Timer?

    static let livePeriod: TimeInterval = 5 * 60
    static let hoverPeriod: TimeInterval = 60
    static let dailyPeriod: TimeInterval = 24 * 3600

    public init(
        readers: [ServiceID: any UsageReader], lookups: [ServiceID: any UsageReader] = [:], startsLookups: Bool = true,
        preferences: Preferences,
        clock: @escaping () -> Date = { Date() }, makeReader: @escaping (ServiceID) -> (any UsageReader)? = { _ in nil }
    ) {
        self.readers = readers
        self.lookups = lookups
        self.startsLookups = startsLookups
        self.preferences = preferences
        self.clock = clock
        self.makeReader = makeReader
        states = [:]
        services = preferences.barOrder
        for service in services { prepare(service) }
    }

    private func prepare(_ service: ServiceID) {
        if service.custom != nil { readers[service] = makeReader(service) }
        states[service] = service.isDaily ? restingState(service) : .waiting
    }

    public var active: [ServiceID] { services.filter(preferences.isOn) }

    /// Picks up subscriptions, switches and reported numbers that a command or Settings changed.
    public func reload() {
        preferences.sync()
        let old = Dictionary(uniqueKeysWithValues: services.map { ($0.rawValue, $0) })
        services = preferences.barOrder
        for gone in old.values where !services.contains(gone) {
            versions[gone, default: 0] += 1
            readers[gone] = nil
            states[gone] = nil
        }
        for service in services {
            if let before = old[service.rawValue], before.custom == service.custom {
                // A command may have saved a newer reading.
                if service.isDaily, !running.contains(service) { states[service] = restingState(service) }
                continue
            }
            versions[service, default: 0] += 1
            lastLiveAttempt[service] = nil
            prepare(service)
        }
        tick()
    }

    /// Returns false when the service is the only one left on the bar.
    @discardableResult public func setOn(_ service: ServiceID, _ value: Bool) -> Bool {
        guard preferences.setOn(service, value) else { return false }
        tick()
        return true
    }

    /// Saves the numbers from a daily task in another app, or from an answer that the person pasted.
    public static func report(_ service: ServiceID, _ text: String, preferences: Preferences, now: Date) throws -> Reading {
        guard service.isDaily else { throw ReaderError.failed("\(service.displayName) is read live, so it takes no reports") }
        guard let reading = Page.reading(from: text, service: service, plan: preferences.plan(service), now: now) else {
            throw ReaderError.failed("The report needs JSON with at least \"left\" as a number")
        }
        if let facts = reading.facts { preferences.setFacts(service, facts.merged(over: preferences.facts(service))) }
        preferences.saveReading(service, reading)
        preferences.sync()
        return reading
    }

    public func report(_ service: ServiceID, _ text: String) throws {
        let reading = try Self.report(service, text, preferences: preferences, now: clock())
        versions[service, default: 0] += 1
        states[service] = .ok(reading)
    }

    public func display(_ service: ServiceID) -> RingDisplay {
        RingDisplay(state: states[service] ?? .waiting, now: clock())
    }

    public func isRunning(_ service: ServiceID) -> Bool { running.contains(service) }

    private func restingState(_ service: ServiceID) -> ServiceState {
        if let saved = preferences.savedReading(service) {
            let attempt = preferences.lastAttempt(service) ?? .distantPast
            return attempt.timeIntervalSince(saved.fetchedAt) > 1
                ? .failed("The last check did not finish", last: saved) : .ok(saved)
        }
        return switch service {
        case .polar: .needsSetup("Connect Polar in Settings")
        case .midjourney: .needsSetup("Enter Fast hours or turn on the daily check in Settings")
        case .magnific: .needsSetup("Enter tokens or turn on the daily check in Settings")
        default:
            .needsSetup(service.usesPolar ? "Turn on the daily check in Settings" : "Waiting for the first daily report")
        }
    }

    public func start() {
        tick()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Starts every reading that is due.
    public func tick() {
        objectWillChange.send()
        for service in active where isDue(service) { Task { await refresh(service) } }
        for service in lookups.keys where isLookupDue(service) { Task { await lookUp(service) } }
    }

    public func isDue(_ service: ServiceID) -> Bool {
        guard preferences.isOn(service) else { return false }
        if service.custom != nil, readers[service] == nil { return false }
        if service.isDaily {
            guard preferences.dailyCheck(service) else { return false }
            // The second check spaces out retries while Polar is offline or signed out.
            let wanted = preferences.pendingTask(service) != nil || elapsed(since: preferences.lastAttempt(service)) >= Self.dailyPeriod
            return wanted
                && elapsed(since: lastLiveAttempt[service]) >= Self.livePeriod
        }
        return elapsed(since: lastLiveAttempt[service]) >= Self.livePeriod
    }

    /// A lookup costs credits. It stops once it worked, and runs at most once a day until then.
    public func isLookupDue(_ service: ServiceID) -> Bool {
        guard startsLookups, lookups[service] != nil, preferences.isOn(service), preferences.dailyCheck(service), case .ok = states[service],
            elapsed(since: lastLookupTry[service]) >= Self.livePeriod
        else { return false }
        if preferences.pendingTask(service) != nil { return true }
        if preferences.lookedUp(service) != nil || preferences.typedPrice(service) != nil { return false }
        return elapsed(since: preferences.lastAttempt(service)) >= Self.dailyPeriod
    }

    public func lookUp(_ service: ServiceID) async {
        guard let reader = lookups[service], !lookingUp.contains(service) else { return }
        lookingUp.insert(service)
        lastLookupTry[service] = clock()
        let before = [versions[service, default: 0], versions[.polar, default: 0]]
        let result: Result<Reading, any Error>
        do { result = .success(try await reader.read(now: clock())) } catch { result = .failure(error) }
        lookingUp.remove(service)
        guard before == [versions[service, default: 0], versions[.polar, default: 0]] else { return }
        switch result {
        case .success(let reading):
            lookupProblems[service] = nil
            preferences.setLookedUp(service, clock())
            // The live connection is the better source for everything else.
            learn(service, PlanFacts(price: reading.facts?.price))
        case .failure(let error):
            lookupProblems[service] = (error as? ReaderError)?.message ?? "The price lookup failed"
        }
    }

    private func learn(_ service: ServiceID, _ facts: PlanFacts) {
        var old = preferences.facts(service)
        let new: PlanFacts
        if service.isDaily {
            new = facts.merged(over: old)
        } else if lookups[service] != nil {
            if let name = facts.plan, let before = old.plan, name != before {
                // Another plan has another price, so it is looked up again.
                old.price = nil
                preferences.setLookedUp(service, nil)
            }
            new = facts.merged(over: old)
        } else {
            // These report the whole plan each time. A plan without a known price must not keep the last one.
            new = facts
        }
        if new != old || new != preferences.facts(service) { preferences.setFacts(service, new) }
    }

    /// A clock that moved backwards counts as due, so a wrong date cannot stop readings for good.
    private func elapsed(since date: Date?) -> TimeInterval {
        guard let date else { return .infinity }
        let seconds = clock().timeIntervalSince(date)
        return seconds < 0 ? .infinity : seconds
    }

    public func hovered(_ service: ServiceID) {
        guard !service.isDaily, elapsed(since: lastLiveAttempt[service]) >= Self.hoverPeriod else { return }
        Task { await refresh(service) }
    }

    public func refresh(_ service: ServiceID) async {
        guard let reader = readers[service], !running.contains(service) else { return }
        running.insert(service)
        lastLiveAttempt[service] = clock()
        let version = versions[service, default: 0]
        let result: Result<Reading, any Error>
        do { result = .success(try await reader.read(now: clock())) } catch { result = .failure(error) }
        running.remove(service)
        guard services.contains(service) else { return }
        guard version == versions[service, default: 0] else {
            // The answer belongs to the old account. Daily services wait for their own schedule.
            // The definition may have changed too, so the current one decides.
            if let current = services.first(where: { $0 == service }), !current.isDaily, preferences.isOn(current) { await refresh(current) }
            return
        }
        switch result {
        case .success(let reading):
            if let facts = reading.facts { learn(service, facts) }
            if service == .higgsfield { preferences.setCycle(reading.cycle) }
            if service.isDaily { preferences.saveReading(service, reading) }
            states[service] = .ok(reading)
            if isLookupDue(service) { Task { await lookUp(service) } }
        case .failure(let error):
            let problem = error as? ReaderError ?? .failed("Reading failed")
            let last = reading(of: service)
            if case .needsSetup(let text) = problem, last == nil {
                states[service] = .needsSetup(text)
            } else {
                states[service] = .failed(problem.message, last: last)
            }
        }
    }

    private func reading(of service: ServiceID) -> Reading? {
        switch states[service] {
        case .ok(let reading): reading
        case .failed(_, let last): last
        default: preferences.savedReading(service)
        }
    }

    /// Stores a value the user typed.
    public func enter(_ service: ServiceID, left: Double, total: Double?) {
        let now = clock()
        versions[service, default: 0] += 1
        preferences.setAllowance(service, total)
        var window = UsageWindow(
            label: service.windowLabel, remainingFraction: nil, remaining: max(0, left), unit: service.unit, resetsAt: nil)
        window.followsSettings = true
        window.applySettings(preferences.plan(service), from: now)
        let reading = Reading(windows: [window], fetchedAt: now, origin: .manual)
        preferences.saveReading(service, reading)
        states[service] = .ok(reading)
    }

    /// Applies a changed allowance or renewal day to the reading already held, without a new check.
    public func settingsChanged(_ service: ServiceID) {
        guard var reading = reading(of: service), !reading.windows.isEmpty else { return }
        reading.windows[0].applySettings(preferences.plan(service), from: reading.fetchedAt)
        if service.isDaily { preferences.saveReading(service, reading) }
        switch states[service] {
        case .ok: states[service] = .ok(reading)
        case .failed(let text, _): states[service] = .failed(text, last: reading)
        default: break
        }
    }

    /// Called after a sign-in or a new key.
    public func accountChanged(_ service: ServiceID) {
        versions[service, default: 0] += 1
        lastLiveAttempt[service] = nil
        lastLookupTry = [:]
        lookupProblems = [:]
        states[service] = service.isDaily ? restingState(service) : .waiting
        tick()
    }

    /// Called after a sign-out. Nothing from the old account may stay on screen.
    public func accountRemoved(_ service: ServiceID) {
        preferences.saveReading(service, nil)
        preferences.setLastAttempt(service, nil)
        preferences.setPendingTask(service, nil)
        preferences.setFacts(service, nil)
        preferences.setLookedUp(service, nil)
        if service == .higgsfield { preferences.setCycle(nil) }
        if service == .polar {
            // The other page checks run in the same Polar account.
            for other in services where other != .polar {
                preferences.setPendingTask(other, nil)
                // A check that never got an answer may run again in the next account today.
                let answered =
                    other.isDaily ? (preferences.savedReading(other)?.fetchedAt ?? .distantPast) >= (preferences.lastAttempt(other) ?? .distantPast) : preferences.lookedUp(other) != nil
                if !answered { preferences.setLastAttempt(other, nil) }
            }
        }
        accountChanged(service)
    }
}
