import Foundation

/// Text for the toast, kept here so it can be tested.
public enum Wording {
    public static func amount(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US")))
    }

    public static func usage(_ window: UsageWindow) -> String {
        let left = window.remaining.map(amount)
        if window.unit == "%" {
            return "\(window.used.map(amount) ?? "?")% used, \(left ?? "?")% left"
        }
        guard let left else { return "Unknown" }
        guard let used = window.used else { return "\(left) \(window.unit) left" }
        return "\(amount(used)) used, \(left) \(window.unit) left"
    }

    public static func reset(_ date: Date?, zone: TimeZone = .current) -> String {
        guard let date else { return "Reset date not known" }
        var style = Date.FormatStyle(locale: Locale(identifier: "en_US"), timeZone: zone)
            .weekday(.abbreviated).month(.abbreviated).day().hour().minute()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        if calendar.startOfDay(for: date) == date {
            style = Date.FormatStyle(locale: Locale(identifier: "en_US"), timeZone: zone)
                .weekday(.abbreviated).month(.abbreviated).day()
        }
        return "Resets \(date.formatted(style))"
    }

    public static func age(_ reading: Reading, now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(reading.fetchedAt) / 60))
        let age =
            switch minutes {
            case 0: "just now"
            case ..<60: "\(minutes) min ago"
            case ..<2880: "\(minutes / 60) hr ago"
            default: "\(minutes / 1440) days ago"
            }
        return switch reading.origin {
        case .live: "Live, read \(age)"
        case .daily: "Daily check, read \(age)"
        case .manual: "Typed by you \(age)"
        }
    }

    /// One line with what the app knows about the plan, or nil when it knows nothing.
    public static func plan(price: Double?, allowance: Double?, unit: String, renewalDay: Int?) -> String? {
        let amount = allowance.map { $0.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US"))) }
        let parts = [Self.price(price), amount.map { "\($0) \(unit) a month" }, renewalDay.map { "renews on day \($0)" }]
        let text = parts.compactMap { $0 }.joined(separator: ", ")
        return text.isEmpty ? nil : text
    }

    public static func price(_ value: Double?) -> String? {
        value.map { "$" + $0.formatted(.number.precision(.fractionLength($0 == $0.rounded() ? 0 : 2)).locale(Locale(identifier: "en_US"))) + "/mo" }
    }
}
