import Foundation

/// Asks the person's Polar browser to read one usage page and report numbers. Runs once a day because each task costs credits.
public struct PolarPageReader: UsageReader {
    let service: ServiceID
    let client: MCPClient
    let preferences: Preferences
    let maxChecks: Int

    public init(service: ServiceID, client: MCPClient, preferences: Preferences, maxChecks: Int = 12) {
        self.service = service
        self.client = client
        self.preferences = preferences
        self.maxChecks = maxChecks
    }

    var page: String {
        switch service {
        case .polar: "Polar's own Settings > Billing page (or \(service.usageURL.absoluteString)) and read my credits"
        case .midjourney: "\(service.usageURL.absoluteString) and read my Fast time in hours, shown under Usage details as Remaining Fast hours"
        case .magnific: "\(service.usageURL.absoluteString) and read my remaining tokens, shown under Account Details as Tokens"
        case _ where service.custom != nil:
            "\(service.usageURL.absoluteString) and read my remaining \(service.unit)"
                + (service.custom?.look_for.map { ", shown as \"\($0)\"" } ?? "")
        default: "\(service.usageURL.absoluteString), go to my account's subscription or billing page and read my credits"
        }
    }

    var prompt: String {
        """
        Read-only check. Open \(page). \(Page.readOnly) Reply with only one line of JSON and nothing else, using null \
        for anything the page does not show: \(Page.form). \(Page.meaning)
        """
    }

    struct Status: Decodable {
        var task_id: String?
        var state: String
        var reply: String?
    }

    public func read(now: Date) async throws -> Reading {
        let wasAllowed = preferences.allowsCheck(service)
        // Being offline or signed out must not use up the day's check, so prove the connection first.
        try await client.prepare()
        // The switch or the page may have changed while that ran, and a check costs credits.
        if wasAllowed || service.custom != nil, !preferences.allowsCheck(service) {
            throw ReaderError.failed("The daily check was switched off or changed")
        }
        let account = await client.account
        let id: String
        let startedAt: Date
        if let pending = preferences.pendingTask(service) {
            id = pending
            startedAt = preferences.lastAttempt(service) ?? .distantPast
        } else {
            startedAt = now
            // Recorded before the task starts, so a crash or a lost answer cannot make a paid check repeat.
            preferences.setLastAttempt(service, now)
            let text: String
            do { text = try await client.call("polar_start_task", ["prompt": prompt], timeout: 60) } catch ReaderError.refused(let reason) {
                // No task started, so the day's check is still available.
                preferences.setLastAttempt(service, nil)
                throw ReaderError.refused(reason)
            }
            guard let task = JSONText.decode(Status.self, in: text)?.task_id else {
                throw ReaderError.failed("Polar did not start the check")
            }
            // A sign-out during the call cleared the attempt. The task then belongs to the old account.
            guard await client.account == account, preferences.lastAttempt(service) != nil else {
                throw ReaderError.failed("The account changed during the check")
            }
            preferences.setPendingTask(service, task)
            id = task
        }
        let status = try await wait(for: id, startedAt: startedAt, now: now)
        switch status.state {
        // These can still finish later, so the task stays pending.
        case "asking": throw ReaderError.failed("Polar needs you. Open Polar to answer")
        case "waiting": throw ReaderError.failed("Polar is not open on this Mac")
        case "working": throw ReaderError.failed("Polar is still checking")
        case "finished":
            clear(id)
            if service == .higgsfield { return Self.parsePrice(status.reply ?? "", now: startedAt) }
            // The page was read some time after the start, so the start is the safe age to show.
            return try Self.parse(
                status.reply ?? "", service: service, plan: preferences.plan(service), now: startedAt)
        default:
            clear(id)
            throw ReaderError.failed("Polar's check failed. It may be out of credits")
        }
    }

    /// Leaves a newer task alone if the account changed while this one was being read.
    private func clear(_ id: String) {
        if preferences.pendingTask(service) == id { preferences.setPendingTask(service, nil) }
    }

    private func wait(for id: String, startedAt: Date, now: Date) async throws -> Status {
        var last = Status(task_id: id, state: "working", reply: nil)
        for _ in 0..<maxChecks where last.state == "working" {
            do {
                let text = try await client.call("polar_get_task", ["task_id": id, "wait_seconds": 45], timeout: 90)
                guard let next = JSONText.decode(Status.self, in: text) else {
                    throw ReaderError.failed("Polar changed its answer format")
                }
                last = next
            } catch {
                // A day-old task that Polar can no longer find must not block every later check.
                if now.timeIntervalSince(startedAt) >= 86400 { clear(id) }
                throw error
            }
        }
        return last
    }

    static func price(_ value: Double?) -> Double? { value.flatMap { $0 > 0 && $0 < 100_000 ? $0 : nil } }

    /// A price lookup counts as done even when the page shows no price, because asking again costs credits.
    static func parsePrice(_ text: String, now: Date) -> Reading {
        struct PriceOnly: Decodable { var price: Double? }
        let found = price(JSONText.decode(PriceOnly.self, in: text)?.price)
        return Reading(windows: [], fetchedAt: now, origin: .daily, facts: PlanFacts(price: found))
    }

    /// Only numbers and a date are taken from the page. Any other text is dropped.
    public static func parse(
        _ text: String, service: ServiceID, plan: PlanSettings = PlanSettings(), now: Date, calendar: Calendar = .current
    ) throws -> Reading {
        guard let reading = Page.reading(from: text, service: service, plan: plan, now: now, calendar: calendar) else {
            throw ReaderError.failed("Polar found no balance on the page")
        }
        return reading
    }

    static func day(_ text: String, calendar: Calendar) -> Date? {
        guard let match = text.wholeMatch(of: /(\d{4})-(\d{2})-(\d{2})/) else { return nil }
        let parts = DateComponents(year: Int(match.1), month: Int(match.2), day: Int(match.3))
        guard let date = calendar.date(from: parts), calendar.dateComponents([.month, .day], from: date).day == parts.day
        else { return nil }
        return date
    }
}
