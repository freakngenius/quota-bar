import Foundation

/// Plain settings and past readings. Keys and tokens never go here.
public final class Preferences: @unchecked Sendable {
    private let store: UserDefaults
    private let lockFile: String

    public init(suite: String? = nil) {
        store = suite.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        // A test suite is a full path, and its lock stays beside it.
        let name = suite ?? "com.kylekesterson.quotabar"
        lockFile = name.hasPrefix("/") ? "\(name).lock" : URL.cachesDirectory.appending(path: "\(name).lock").path(percentEncoded: false)
    }

    /// Lets one process at a time read a list, change it and write it back. An AI chat often runs several commands at once.
    /// Must not be nested: the inner call would wait for the outer one.
    private func exclusively<T>(_ change: () throws -> T) rethrows -> T {
        let file = open(lockFile, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if file >= 0 { flock(file, LOCK_EX) }
        store.synchronize()
        defer {
            store.synchronize()
            if file >= 0 { close(file) }
        }
        return try change()
    }

    private func key(_ name: String, _ service: ServiceID) -> String { "\(service.rawValue).\(name)" }
    private func number(_ name: String, _ service: ServiceID) -> Double? {
        store.object(forKey: key(name, service)) as? Double
    }
    private func value<T: Decodable>(_ name: String, _ service: ServiceID) -> T? {
        store.data(forKey: key(name, service)).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    /// Found by the app itself, never typed.
    public func facts(_ service: ServiceID) -> PlanFacts { value("facts", service) ?? PlanFacts() }
    public func setFacts(_ service: ServiceID, _ facts: PlanFacts?) {
        store.set(facts.flatMap { try? JSONEncoder().encode($0) }, forKey: key("facts", service))
    }

    /// Each value is the typed one, or else the one the app found.
    public func price(_ service: ServiceID) -> Double? { typedPrice(service) ?? plan(service).found.price }
    public func allowance(_ service: ServiceID) -> Double? { typedAllowance(service) ?? plan(service).found.allowance }
    public func renewalDay(_ service: ServiceID) -> Int? { typedRenewalDay(service) ?? plan(service).found.renewalDay }

    public func plan(_ service: ServiceID) -> PlanSettings {
        PlanSettings(
            typed: PlanFacts(price: typedPrice(service), allowance: typedAllowance(service), renewalDay: typedRenewalDay(service)),
            found: facts(service).merged(over: service.custom?.facts ?? PlanFacts()))
    }

    public func typedPrice(_ service: ServiceID) -> Double? { number("price", service) }
    public func setPrice(_ service: ServiceID, _ value: Double?) { store.set(value, forKey: key("price", service)) }

    public func typedAllowance(_ service: ServiceID) -> Double? { number("allowance", service) }
    public func setAllowance(_ service: ServiceID, _ value: Double?) { store.set(value, forKey: key("allowance", service)) }

    public func typedRenewalDay(_ service: ServiceID) -> Int? { store.object(forKey: key("renewalDay", service)) as? Int }
    public func setRenewalDay(_ service: ServiceID, _ value: Int?) { store.set(value, forKey: key("renewalDay", service)) }

    /// Polar's own daily check and Higgsfield's one-time price lookup are on once connected. Midjourney's check starts
    /// off because its terms ban automated tools. An added page starts off because each check costs credits.
    public func dailyCheck(_ service: ServiceID) -> Bool {
        store.object(forKey: key("dailyCheck", service)) as? Bool ?? (service != .midjourney && service.custom == nil)
    }
    public func setDailyCheck(_ service: ServiceID, _ value: Bool) { store.set(value, forKey: key("dailyCheck", service)) }

    public func lastAttempt(_ service: ServiceID) -> Date? { store.object(forKey: key("lastAttempt", service)) as? Date }
    public func setLastAttempt(_ service: ServiceID, _ value: Date?) { store.set(value, forKey: key("lastAttempt", service)) }

    /// The Polar task whose answer has not arrived yet. Kept so a paid check is collected, not repeated.
    public func pendingTask(_ service: ServiceID) -> String? { store.string(forKey: key("pendingTask", service)) }
    public func setPendingTask(_ service: ServiceID, _ id: String?) { store.set(id, forKey: key("pendingTask", service)) }

    /// When a one-time price lookup last worked.
    public func lookedUp(_ service: ServiceID) -> Date? { store.object(forKey: key("lookedUp", service)) as? Date }
    public func setLookedUp(_ service: ServiceID, _ value: Date?) { store.set(value, forKey: key("lookedUp", service)) }

    func cycle() -> HiggsfieldReader.Cycle? { value("cycle", .higgsfield) }
    func setCycle(_ cycle: HiggsfieldReader.Cycle?) {
        store.set(cycle.flatMap { try? JSONEncoder().encode($0) }, forKey: key("cycle", .higgsfield))
    }

    public func savedReading(_ service: ServiceID) -> Reading? { value("reading", service) }
    public func saveReading(_ service: ServiceID, _ reading: Reading?) {
        store.set(reading.flatMap { try? JSONEncoder().encode($0) }, forKey: key("reading", service))
    }

    public var barVertical: Bool {
        get { store.bool(forKey: "bar.vertical") }
        set { store.set(newValue, forKey: "bar.vertical") }
    }
    public var barPinned: Bool {
        get { store.bool(forKey: "bar.pinned") }
        set { store.set(newValue, forKey: "bar.pinned") }
    }
    public var barOrder: [ServiceID] {
        get { ServiceID.order(from: store.stringArray(forKey: "bar.order") ?? [], custom: customServices) }
        set { store.set(newValue.map(\.rawValue), forKey: "bar.order") }
    }

    /// Services that the person switched off. Their sign-ins and saved values stay.
    public func isOn(_ service: ServiceID) -> Bool { !(store.stringArray(forKey: "bar.off") ?? []).contains(service.rawValue) }

    /// The bar needs one ring, or nothing is left to right-click. Returns false when this is the last one.
    @discardableResult public func setOn(_ service: ServiceID, _ value: Bool) -> Bool {
        exclusively {
            if !value, isLast(service) { return false }
            var off = store.stringArray(forKey: "bar.off") ?? []
            off.removeAll { $0 == service.rawValue }
            if !value { off.append(service.rawValue) }
            store.set(off, forKey: "bar.off")
            return true
        }
    }

    private func isLast(_ service: ServiceID) -> Bool { barOrder.filter(isOn) == [service] }

    /// Checked again on every load, because other programs can write settings.
    public var customServices: [CustomService] {
        guard let data = store.data(forKey: "custom.services"), let all = try? JSONDecoder().decode([Kept].self, from: data) else { return [] }
        var seen: Set<String> = []
        return all.compactMap { try? $0.service?.validated() }.filter { seen.insert($0.id).inserted }
    }

    /// One broken entry must not lose the others.
    private struct Kept: Decodable {
        var service: CustomService?
        init(from decoder: any Decoder) throws { service = try? CustomService(from: decoder) }
    }

    /// Adds a subscription, or replaces the one with the same ID. A key that the new definition cannot use is deleted.
    public func add(_ service: CustomService, secrets: any SecretStore) throws {
        let service = try service.validated()
        try exclusively { try replace(service, secrets) }
    }

    private func replace(_ service: CustomService, _ secrets: any SecretStore) throws {
        var all = customServices
        if let index = all.firstIndex(where: { $0.id == service.id }) {
            let old = all[index]
            // Numbers from another place do not belong to this one, and a new page needs a new yes before it costs credits.
            if old.needsKey, !service.needsKey || old.keyName != service.keyName { try secrets.set(old.keyName, nil) }
            if !old.readsTheSame(as: service) { forget(ServiceID(old)) }
            all[index] = service
        } else {
            if all.count >= CustomService.limit { throw ReaderError.failed("Quota Bar holds up to \(CustomService.limit) added subscriptions") }
            all.append(service)
        }
        store.set(try JSONEncoder().encode(all), forKey: "custom.services")
    }

    /// The key goes first. If the Keychain refuses, the subscription stays, so the person can try again.
    public func remove(_ service: CustomService, secrets: any SecretStore) throws {
        try exclusively {
            if isLast(ServiceID(service)) { throw ReaderError.failed("Turn on another service first. The bar needs one") }
            let all = customServices
            for old in all where old.id == service.id && old.needsKey { try secrets.set(old.keyName, nil) }
            store.set(try JSONEncoder().encode(all.filter { $0.id != service.id }), forKey: "custom.services")
            forget(ServiceID(service))
            for list in ["bar.order", "bar.off"] {
                store.set((store.stringArray(forKey: list) ?? []).filter { $0 != service.id }, forKey: list)
            }
        }
    }

    /// False once a check was switched off, or once its definition was removed or now reads something else.
    func allowsCheck(_ service: ServiceID) -> Bool {
        guard isOn(service), dailyCheck(service) else { return false }
        guard let custom = service.custom else { return true }
        return customServices.contains { $0.id == custom.id && $0.readsTheSame(as: custom) }
    }

    private func forget(_ service: ServiceID) {
        for name in ["facts", "price", "allowance", "renewalDay", "dailyCheck", "lastAttempt", "pendingTask", "lookedUp", "reading"] {
            store.removeObject(forKey: key(name, service))
        }
    }

    /// Makes changes by the app visible to a command, and the other way round.
    public func sync() { store.synchronize() }

    /// True until the first launch has shown Settings. A saved position means the app was in use before this existed.
    public var isFirstLaunch: Bool { !store.bool(forKey: "setup.shown") && barOrigin == nil }
    public func finishFirstLaunch() { store.set(true, forKey: "setup.shown") }

    public var barOrigin: CGPoint? {
        get {
            guard let pair = store.array(forKey: "bar.origin") as? [Double], pair.count == 2 else { return nil }
            return CGPoint(x: pair[0], y: pair[1])
        }
        set { store.set(newValue.map { [Double($0.x), Double($0.y)] }, forKey: "bar.origin") }
    }
}
