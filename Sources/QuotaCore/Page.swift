import Foundation

/// The numbers from one usage page. Polar, a daily task in another app, and pasted answers all use this one form.
struct Page: Decodable {
    var left: Double?
    var used: Double?
    var total: Double?
    var price: Double?
    var resets_on: String?

    static let form = #"{"left": number, "used": number, "total": number, "price": number, "resets_on": "YYYY-MM-DD"}"#
    static let meaning = """
        "left" is everything that remains now, extra or top-up credits included, "used" is what I used this cycle, \
        "total" is what my plan gives me each month without extras, "price" is what I pay per month in US dollars \
        (a yearly price divided by 12), and "resets_on" is the next renewal date, worked out from today if the page \
        only says how many days are left.
        """
    static let readOnly =
        "Do not generate, buy, change or upgrade anything, and do not click anything that alters the account."

    /// Only numbers and a date are taken from the text. Everything else is dropped.
    static func reading(
        from text: String, service: ServiceID, plan: PlanSettings, now: Date, calendar: Calendar = .current
    ) -> Reading? {
        guard let page = JSONText.decode(Page.self, in: text), let left = page.left, left.isFinite, left >= 0 else { return nil }
        let renewal = page.resets_on.flatMap { PolarPageReader.day($0, calendar: calendar) }.flatMap {
            $0 >= calendar.startOfDay(for: now) ? $0 : nil
        }
        // The page gives a day without a time. A renewal today may still be ahead, so the reading holds until midnight.
        let resets = renewal.flatMap { $0 > now ? $0 : calendar.date(byAdding: .day, value: 1, to: $0) }
        return page.reading(service, plan: plan, now: now, origin: .daily, resets: resets, renewal: renewal, calendar: calendar)
    }

    func reading(
        _ service: ServiceID, plan: PlanSettings, now: Date, origin: ReadingOrigin, resets: Date?, renewal: Date? = nil,
        calendar: Calendar
    ) -> Reading {
        let left = left ?? 0
        let total = total.flatMap { $0 > 0 && $0.isFinite ? $0 : nil }
        // Top-ups come on top of the plan, so the full ring is what was used plus what is left when that is more.
        let used = used.flatMap { $0 >= 0 && $0.isFinite ? $0 : nil }
        let pool = total.map { max($0, (used ?? 0) + left) }
        var window = UsageWindow(
            label: service.windowLabel, remainingFraction: nil, remaining: left, unit: service.unit, resetsAt: nil)
        window.followsSettings = true
        window.reportedTotal = pool
        window.reportedReset = resets
        window.applySettings(plan, from: now, calendar: calendar)
        let facts = PlanFacts(
            price: PolarPageReader.price(price), allowance: total,
            renewalDay: (renewal ?? resets).map { calendar.component(.day, from: $0) })
        return Reading(windows: [window], fetchedAt: now, origin: origin, facts: facts)
    }
}
