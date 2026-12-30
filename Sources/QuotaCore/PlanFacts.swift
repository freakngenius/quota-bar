import Foundation

/// What the app found out about a plan by itself. Values the user typed always win over these.
public struct PlanFacts: Codable, Equatable, Sendable {
    public var price: Double?
    public var allowance: Double?
    public var renewalDay: Int?
    /// The service's own name for the plan.
    public var plan: String?

    public init(price: Double? = nil, allowance: Double? = nil, renewalDay: Int? = nil, plan: String? = nil) {
        self.price = price
        self.allowance = allowance
        self.renewalDay = renewalDay
        self.plan = plan
    }

    /// Keeps an older fact when the newer source did not mention it.
    public func merged(over old: PlanFacts) -> PlanFacts {
        PlanFacts(
            price: price ?? old.price, allowance: allowance ?? old.allowance, renewalDay: renewalDay ?? old.renewalDay,
            plan: plan ?? old.plan)
    }
}

/// Typed values come first, then what the current reading reported, then what an earlier one found.
public struct PlanSettings: Equatable, Sendable {
    public var typed: PlanFacts
    public var found: PlanFacts

    public init(typed: PlanFacts = PlanFacts(), found: PlanFacts = PlanFacts()) {
        self.typed = typed
        self.found = found
    }
}

/// US list prices for plans whose tool names the plan but not its price. An unknown plan has no price.
public enum ListPrice {
    public static func claude(_ tier: String?) -> Double? { tier.flatMap { ["pro": 20, "max_5x": 100, "max_20x": 200][$0] } }
    public static func chatGPT(_ plan: String?) -> Double? { plan.flatMap { ["plus": 20, "prolite": 100, "pro": 200][$0] } }
}
