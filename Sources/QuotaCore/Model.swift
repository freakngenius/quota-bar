import Foundation

/// One subscription. Two values are equal when their IDs match, also after a definition changed.
public struct ServiceID: Hashable, Sendable {
    public let rawValue: String
    /// Set for subscriptions that the person added.
    public let custom: CustomService?
    private let builtIn: BuiltIn?

    struct BuiltIn: Sendable {
        var name: String
        var usage: String
        var home: String
        /// Mac apps to open first, best match first. Empty means the service only has a website here.
        var apps: [String] = []
        /// Read once a day by a Polar task. The rest are polled.
        var daily = false
        var unit = "credits"
        var label = "Credits"
        /// The terms ban or limit automated tools, so a daily check waits for the person's own yes.
        var limitsTools = false
    }

    private init(_ id: String, _ builtIn: BuiltIn) {
        rawValue = id
        self.builtIn = builtIn
        custom = nil
    }

    public init(_ custom: CustomService) {
        rawValue = custom.id
        self.custom = custom
        builtIn = nil
    }

    /// Finds a built-in service.
    public init?(rawValue: String) {
        guard let found = Self.allCases.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = found
    }

    public static let claude = ServiceID(
        "claude",
        BuiltIn(
            name: "Claude", usage: "https://claude.ai/settings/usage", home: "https://claude.ai",
            apps: ["com.anthropic.claudefordesktop"]))
    public static let chatgpt = ServiceID(
        "chatgpt",
        BuiltIn(
            name: "ChatGPT", usage: "https://chatgpt.com/codex/settings/usage", home: "https://chatgpt.com",
            apps: ["com.openai.codex", "com.openai.chat"]))
    public static let higgsfield = ServiceID(
        "higgsfield", BuiltIn(name: "Higgsfield", usage: "https://higgsfield.ai", home: "https://higgsfield.ai"))
    public static let polar = ServiceID(
        "polar",
        BuiltIn(
            name: "Polar", usage: "https://polarbrowser.com/dashboard/billing", home: "https://polarbrowser.com",
            apps: ["com.polar.browser"], daily: true))
    public static let elevenlabs = ServiceID(
        "elevenlabs",
        BuiltIn(name: "ElevenLabs", usage: "https://elevenlabs.io/app/subscription", home: "https://elevenlabs.io/app"))
    public static let midjourney = ServiceID(
        "midjourney",
        BuiltIn(
            name: "Midjourney", usage: "https://www.midjourney.com/account", home: "https://www.midjourney.com", daily: true,
            unit: "hours", label: "Fast time", limitsTools: true))
    /// The older magnific.ai accounts, which count tokens. Accounts on magnific.com are separate and are not read.
    public static let magnific = ServiceID(
        "magnific",
        BuiltIn(
            name: "Magnific", usage: "https://magnific.ai/account/", home: "https://magnific.ai/editor/", daily: true,
            unit: "tokens", label: "Tokens", limitsTools: true))

    /// The built-in services.
    public static let allCases: [ServiceID] = [.claude, .chatgpt, .higgsfield, .polar, .elevenlabs, .midjourney, .magnific]

    public static func == (first: ServiceID, second: ServiceID) -> Bool { first.rawValue == second.rawValue }
    public func hash(into hasher: inout Hasher) { hasher.combine(rawValue) }

    public var displayName: String { builtIn?.name ?? custom?.name ?? rawValue }
    public var usageURL: URL { builtIn.map { URL(string: $0.usage)! } ?? custom!.pageLink }
    public var homeURL: URL { builtIn.map { URL(string: $0.home)! } ?? custom!.link }
    public var appIDs: [String] { builtIn?.apps ?? [custom?.app].compactMap { $0 } }
    public var isDaily: Bool { builtIn?.daily ?? (custom?.source != .api) }
    public var unit: String { builtIn?.unit ?? custom?.unit ?? "credits" }
    public var limitsTools: Bool { builtIn?.limitsTools ?? false }
    var windowLabel: String { builtIn?.label ?? (unit.prefix(1).uppercased() + unit.dropFirst()) }
    /// Whether the app can read this one through Polar.
    public var usesPolar: Bool { builtIn?.daily ?? (custom?.source == .page) }

    /// Every service exactly once: the saved ones in their order, then any the saved list does not know.
    public static func order(from saved: [String], custom: [CustomService] = []) -> [ServiceID] {
        let all = allCases + custom.map { ServiceID($0) }
        var result: [ServiceID] = []
        for service in saved.compactMap({ id in all.first { $0.rawValue == id } }) + all where !result.contains(service) {
            result.append(service)
        }
        return result
    }
}

public struct UsageWindow: Codable, Equatable, Sendable {
    public var label: String
    public var remainingFraction: Double?
    public var used: Double?
    public var remaining: Double?
    public var unit: String
    public var resetsAt: Date?
    /// False for limits that cover one model only. They show in the toast but do not drive the ring.
    public var drivesRing: Bool
    /// True when typed plan values apply to this limit.
    public var followsSettings = false
    /// What the service itself said, kept so that clearing a typed value brings it back.
    public var reportedTotal: Double?
    public var reportedReset: Date?

    /// Works out the share left and the reset date. Safe to repeat whenever a setting changes.
    public mutating func applySettings(_ plan: PlanSettings, from date: Date, calendar: Calendar = .current) {
        guard followsSettings, let left = remaining else { return }
        let limit = [plan.typed.allowance, reportedTotal, plan.found.allowance].compactMap { $0 }.first { $0 > 0 && $0.isFinite }
        // Zero left is empty whatever the allowance is.
        remainingFraction = left <= 0 ? 0 : limit.map { min(1, left / $0) }
        used = limit.map { max(0, $0 - left) }
        func next(_ day: Int?) -> Date? { day.flatMap { Renewal.next(day: $0, after: date, calendar: calendar) } }
        resetsAt = next(plan.typed.renewalDay) ?? reportedReset ?? next(plan.found.renewalDay)
    }

    public init(
        label: String, remainingFraction: Double?, used: Double? = nil, remaining: Double? = nil,
        unit: String, resetsAt: Date?, drivesRing: Bool = true
    ) {
        self.label = label
        self.remainingFraction = remainingFraction.map { min(1, max(0, $0)) }
        self.used = used
        self.remaining = remaining
        self.unit = unit
        self.resetsAt = resetsAt
        self.drivesRing = drivesRing
    }
}

public enum ReadingOrigin: String, Codable, Sendable { case live, daily, manual }

public struct Reading: Codable, Equatable, Sendable {
    public var windows: [UsageWindow]
    public var plan: String?
    public var fetchedAt: Date
    public var origin: ReadingOrigin
    /// Plan details that came with this reading.
    public var facts: PlanFacts?
    /// Higgsfield's counted period. The store saves it, so an answer for a signed-out account is dropped whole.
    var cycle: HiggsfieldReader.Cycle?

    public init(windows: [UsageWindow], plan: String? = nil, fetchedAt: Date, origin: ReadingOrigin, facts: PlanFacts? = nil) {
        self.windows = windows
        self.plan = plan
        self.fetchedAt = fetchedAt
        self.origin = origin
        self.facts = facts
    }

    /// Why this reading must not be shown as current, or nil when it is still good.
    public func outdatedReason(now: Date) -> String? {
        if windows.contains(where: { $0.drivesRing && ($0.resetsAt.map { $0 <= now } ?? false) }) {
            return "Allowance has reset since this reading"
        }
        let limit: TimeInterval =
            switch origin {
            case .live: 15 * 60
            case .daily: 48 * 3600
            case .manual: 31 * 86400
            }
        return now.timeIntervalSince(fetchedAt) > limit ? "Reading is out of date" : nil
    }

    /// The tightest limit decides the ring.
    public var ringFraction: Double? {
        windows.filter(\.drivesRing).compactMap(\.remainingFraction).min()
    }
}

public enum ReaderError: Error, Equatable, Sendable {
    case needsSetup(String)
    case failed(String)
    /// The service answered that it will not do this, so nothing was started or charged.
    case refused(String)

    public var message: String {
        switch self {
        case .needsSetup(let text), .failed(let text), .refused(let text): text
        }
    }
}

public enum ServiceState: Equatable, Sendable {
    case waiting
    case ok(Reading)
    case needsSetup(String)
    case failed(String, last: Reading?)
}

public enum RingLevel: String, Sendable { case good, low, critical, unknown }

public struct RingDisplay: Equatable, Sendable {
    public var fraction: Double?
    public var level: RingLevel
    public var problem: String?
    public var reading: Reading?

    public init(state: ServiceState, now: Date) {
        fraction = nil
        level = .unknown
        switch state {
        case .waiting: problem = "Reading now"
        case .needsSetup(let text): problem = text
        case .failed(let text, let last):
            problem = text
            reading = last
        case .ok(let current):
            reading = current
            problem = current.outdatedReason(now: now)
            guard problem == nil, let value = current.ringFraction else { return }
            fraction = value
            level = value < 0.10 ? .critical : value < 0.25 ? .low : .good
        }
    }
}

public protocol UsageReader: Sendable {
    func read(now: Date) async throws -> Reading
}
