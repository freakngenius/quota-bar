import Foundation

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Keeps nothing on disk and never follows a redirect, so a key or token cannot be carried to another host.
public final class WebTransport: NSObject, HTTPTransport, URLSessionTaskDelegate {
    private let session: URLSession

    override public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        // A cached answer would show an old balance as fresh.
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpAdditionalHeaders = ["User-Agent": "QuotaBar/1.0"]
        session = URLSession(configuration: configuration)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request, delegate: self)
            guard let http = response as? HTTPURLResponse else { throw ReaderError.failed("No answer from the service") }
            return (data, http)
        } catch let error as URLError {
            let offline = [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost].contains(error.code)
            throw ReaderError.failed(offline ? "No internet connection" : "The service did not answer")
        }
    }

    public func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}

public protocol SecretStore: Sendable {
    func get(_ name: String) throws -> Data?
    func set(_ name: String, _ value: Data?) throws
}

public struct KeychainStore: SecretStore {
    let service: String

    public init(service: String) { self.service = service }

    private func query(_ name: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: name]
    }

    public func get(_ name: String) throws -> Data? {
        var request = query(name)
        request[kSecReturnData] = true
        var item: CFTypeRef?
        switch SecItemCopyMatching(request as CFDictionary, &item) {
        case errSecSuccess: return item as? Data
        case errSecItemNotFound: return nil
        default: throw ReaderError.failed("The Mac Keychain refused access")
        }
    }

    public func set(_ name: String, _ value: Data?) throws {
        guard let value else {
            let status = SecItemDelete(query(name) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw ReaderError.failed("The Mac Keychain refused access")
            }
            return
        }
        var status = SecItemUpdate(query(name) as CFDictionary, [kSecValueData: value] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(name)
            item[kSecValueData] = value
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ReaderError.failed("The Mac Keychain refused access") }
    }
}

public struct ElevenLabsReader: UsageReader {
    public static let keyName = "elevenlabs-key"
    let secrets: any SecretStore
    let transport: any HTTPTransport

    public init(secrets: any SecretStore, transport: any HTTPTransport) {
        self.secrets = secrets
        self.transport = transport
    }

    public func read(now: Date) async throws -> Reading {
        guard let data = try secrets.get(Self.keyName), !data.isEmpty else {
            throw ReaderError.needsSetup("Add your ElevenLabs key in Settings")
        }
        var request = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/user/subscription")!, timeoutInterval: 20)
        request.setValue(String(decoding: data, as: UTF8.self), forHTTPHeaderField: "xi-api-key")
        let (body, response) = try await transport.send(request)
        switch response.statusCode {
        case 200: return try Self.parse(body, now: now)
        case 401, 403: throw ReaderError.needsSetup("ElevenLabs refused the key. It needs User read access")
        default: throw ReaderError.failed("ElevenLabs answered with error \(response.statusCode)")
        }
    }

    public static func parse(_ data: Data, now: Date) throws -> Reading {
        struct Subscription: Decodable {
            var tier: String?
            var character_count: Double
            var character_limit: Double
            var next_character_count_reset_unix: Double?
        }
        guard let value = try? JSONDecoder().decode(Subscription.self, from: data) else {
            throw ReaderError.failed("ElevenLabs changed its answer format")
        }
        let left = max(0, value.character_limit - value.character_count)
        return Reading(
            windows: [
                UsageWindow(
                    label: "Credits", remainingFraction: value.character_limit > 0 ? left / value.character_limit : nil,
                    used: value.character_count, remaining: left, unit: "credits",
                    resetsAt: value.next_character_count_reset_unix.map { Date(timeIntervalSince1970: $0) })
            ], plan: value.tier, fetchedAt: now, origin: .live, facts: PlanFacts(price: price(data)))
    }

    /// The next bill, when it is a monthly one in dollars. Decoded apart so a change here cannot lose the balance.
    static func price(_ data: Data) -> Double? {
        struct Billing: Decodable {
            struct Invoice: Decodable { var amount_due_cents: Double }
            var next_invoice: Invoice
            var billing_period: String
            var currency: String
        }
        guard let billing = try? JSONDecoder().decode(Billing.self, from: data), billing.billing_period == "monthly_period",
            billing.currency == "usd", billing.next_invoice.amount_due_cents > 0
        else { return nil }
        return billing.next_invoice.amount_due_cents / 100
    }
}

public enum Renewal {
    /// The next local midnight on the given day of the month. Day 31 means the last day of shorter months.
    public static func next(day: Int, after now: Date, calendar: Calendar = .current) -> Date? {
        guard (1...31).contains(day) else { return nil }
        for offset in 0...1 {
            guard let month = calendar.date(byAdding: .month, value: offset, to: now),
                let start = calendar.dateInterval(of: .month, for: month)?.start,
                let days = calendar.range(of: .day, in: .month, for: start)?.count,
                let date = calendar.date(byAdding: .day, value: min(day, days) - 1, to: start)
            else { continue }
            if date > now { return date }
        }
        return nil
    }
}

public struct HiggsfieldReader: UsageReader {
    let client: MCPClient
    let preferences: Preferences

    public init(client: MCPClient, preferences: Preferences) {
        self.client = client
        self.preferences = preferences
    }

    /// The current monthly period, worked out from the credit history.
    struct Cycle: Codable, Equatable, Sendable {
        var startedAt: Date
        /// What the plan adds each month.
        var allowance: Double
        /// Everything there was to spend in this period: what is left plus what was used since the renewal.
        var pool: Double
        var balance: Double
        var scannedAt: Date

        func renews(calendar: Calendar = .current) -> Date? { calendar.date(byAdding: .month, value: 1, to: startedAt) }

        /// A higher balance means a renewal, a refund or a bought pack, so the pool must be counted again.
        func isStale(balance now: Double, at date: Date) -> Bool {
            now > balance || date.timeIntervalSince(scannedAt) >= 86400 || date < scannedAt
                || (renews().map { $0 <= date } ?? true)
        }
    }

    struct Balance: Decodable {
        var credits: Double
        var subscription_plan_type: String?
    }

    struct Page: Decodable {
        struct Item: Decodable {
            var display_name: String
            var credits: Double
            var action: String
            var created_at: String
        }
        var items: [Item]
        var next_cursor: Int?
    }

    static let pageLimit = 40

    public func read(now: Date) async throws -> Reading {
        let text = try await client.call("balance", [:], timeout: 30)
        guard let value = JSONText.decode(Balance.self, in: text) else {
            throw ReaderError.failed("Higgsfield changed its answer format")
        }
        var cycle: Cycle? = preferences.cycle()
        if cycle?.isStale(balance: value.credits, at: now) ?? true {
            do { cycle = try await scan(balance: value.credits, now: now) } catch {
                // One failed call must not lose a period that still holds. Without one, only the ring stays empty.
                let holds = cycle.map { value.credits <= $0.balance && ($0.renews() ?? .distantPast) > now } ?? false
                if !holds { cycle = nil }
            }
        }
        cycle?.balance = value.credits
        var reading = Self.reading(value, cycle: cycle, now: now)
        reading.cycle = cycle
        return reading
    }

    /// Reads back, newest first, to the last monthly grant and adds up what was used since.
    private func scan(balance: Double, now: Date) async throws -> Cycle? {
        var used = 0.0
        var cursor: Int?
        for _ in 0..<Self.pageLimit {
            var arguments: [String: any Sendable] = ["size": 100]
            if let cursor { arguments["cursor"] = cursor }
            let text = try await client.call("transactions", arguments, timeout: 30)
            guard let page = JSONText.decode(Page.self, in: text) else { return nil }
            for item in page.items {
                if item.action == "grant", item.display_name == "Subscription Credits" {
                    guard let start = Self.date(item.created_at), item.credits > 0 else { return nil }
                    return Cycle(
                        startedAt: start, allowance: item.credits, pool: balance + max(0, used), balance: balance,
                        scannedAt: now)
                }
                if item.action == "spend" || item.action == "refund" { used -= item.credits }
            }
            guard let next = page.next_cursor, next > cursor ?? 0 else { return nil }
            cursor = next
        }
        return nil
    }

    static func date(_ text: String) -> Date? {
        try? Date(text.replacing(/\.\d+/, with: ""), strategy: .iso8601)
    }

    static func reading(_ value: Balance, cycle: Cycle?, now: Date) -> Reading {
        let left = max(0, value.credits)
        // A renewal that is due but not in the history yet has no known date.
        let resets = cycle?.renews().flatMap { $0 > now ? $0 : nil }
        let window = UsageWindow(
            label: "Credits", remainingFraction: cycle.map { $0.pool > 0 ? left / $0.pool : 0 },
            used: cycle.map { max(0, $0.pool - left) }, remaining: left, unit: "credits", resetsAt: resets)
        let facts = PlanFacts(
            allowance: cycle?.allowance, renewalDay: resets.map { Calendar.current.component(.day, from: $0) }, plan: value.subscription_plan_type)
        return Reading(
            windows: [window], plan: value.subscription_plan_type, fetchedAt: now, origin: .live, facts: facts)
    }
}

public enum JSONText {
    /// Finds the first JSON object in text that decodes as the wanted type. Services sometimes add words around it.
    public static func decode<T: Decodable>(_ type: T.Type, in text: String) -> T? {
        let bytes = Array(text.utf8)
        for start in bytes.indices where bytes[start] == UInt8(ascii: "{") {
            var depth = 0
            var inString = false
            var escaped = false
            for index in start..<bytes.count {
                let byte = bytes[index]
                if inString {
                    if escaped { escaped = false } else if byte == UInt8(ascii: "\\") { escaped = true } else if byte == UInt8(ascii: "\"") { inString = false }
                    continue
                }
                if byte == UInt8(ascii: "\"") { inString = true }
                if byte == UInt8(ascii: "{") { depth += 1 }
                if byte == UInt8(ascii: "}") { depth -= 1 }
                if depth == 0 {
                    if let value = try? JSONDecoder().decode(type, from: Data(bytes[start...index])) { return value }
                    break
                }
            }
        }
        return nil
    }
}
