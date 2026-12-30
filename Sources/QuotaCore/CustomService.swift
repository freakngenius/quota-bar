import Foundation

/// A subscription that the person, or their AI chat, added. It only says where numbers are. It can never run anything.
public struct CustomService: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable {
        /// The service's own API, read every 5 minutes.
        case api
        /// A page that the person's Polar browser reads once a day.
        case page
        /// Numbers that another app reports, or that the person pastes.
        case report
    }

    /// Where the numbers are in the API's JSON answer, as paths such as `data.usage.0.limit`.
    public struct API: Codable, Equatable, Sendable {
        public var url: String
        /// The header that carries the key. No header means the address needs no key.
        public var key_header: String?
        /// Text before the key, for example "Bearer ".
        public var key_prefix: String?
        /// Fixed headers that are not secret, such as a version.
        public var headers: [String: String]?
        public var left: String?
        public var used: String?
        public var total: String?
        public var price: String?
        public var resets_on: String?
    }

    public var id: String
    public var name: String
    public var website: String
    /// Bundle ID of the Mac app that a double-click opens.
    public var app: String?
    /// What the plan counts, for example "credits".
    public var unit: String?
    public var price: Double?
    public var allowance: Double?
    public var renewal_day: Int?
    public var source: Source
    public var api: API?
    /// The page with the numbers. The website when it is missing.
    public var page: String?
    /// The words the page uses for the balance.
    public var look_for: String?
    /// A PNG or SVG logo. The app shows the first letter when it is missing.
    public var icon: Data?

    public var link: URL { URL(string: website)! }
    public var pageLink: URL { URL(string: page ?? website)! }
    public var host: String { api.flatMap { URL(string: $0.url)?.host()?.lowercased() } ?? "" }
    public var needsKey: Bool { source == .api && api?.key_header != nil }
    /// The host is part of the name, so a changed definition cannot send a saved key anywhere else.
    /// Neither part can contain a slash, so two definitions never share a name.
    public var keyName: String { "custom/\(id)/\(host)" }
    /// False when the numbers come from another place or mean something else.
    func readsTheSame(as other: CustomService) -> Bool {
        (source, api, pageLink, look_for, unit) == (other.source, other.api, other.pageLink, other.look_for, other.unit)
    }
    public var facts: PlanFacts { PlanFacts(price: price, allowance: allowance, renewalDay: renewal_day) }

    static let limit = 24
    static let iconLimit = 200_000
    /// Used by saved settings, so no subscription may have these names.
    static let reserved: Set<String> = ["bar", "custom", "setup", "app"]

    /// Reads a definition from JSON, also when a chat put words around it.
    public static func parse(_ text: String) throws -> CustomService {
        let decoder = JSONDecoder()
        let service: CustomService
        do { service = try decoder.decode(CustomService.self, from: Data(text.utf8)) } catch let problem {
            guard let found = JSONText.decode(CustomService.self, in: text) else {
                throw ReaderError.failed(Self.explain(problem))
            }
            service = found
        }
        return try service.validated()
    }

    private static func explain(_ problem: any Error) -> String {
        switch problem as? DecodingError {
        case .keyNotFound(let key, _): return "The definition has no \"\(key.stringValue)\""
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            return "The value of \"\(context.codingPath.map(\.stringValue).joined(separator: "."))\" has the wrong type"
        case .dataCorrupted(let context) where context.codingPath.last?.stringValue == "source":
            return "\"source\" must be \"api\", \"page\" or \"report\""
        default: return "This is not a definition in JSON"
        }
    }

    public func validated() throws -> CustomService {
        func need(_ passed: Bool, _ problem: String) throws { if !passed { throw ReaderError.failed(problem) } }
        func address(_ text: String?) -> Bool {
            guard let text, text.count <= 300, text.wholeMatch(of: /[\x21-\x7E&&[^"'<>\\`]]+/) != nil, let parts = URLComponents(string: text), parts.scheme == "https" else { return false }
            return parts.host?.contains(".") == true && parts.user == nil && parts.password == nil && URL(string: text) != nil
        }
        func plain(_ text: String, _ length: Int) -> Bool {
            !text.trimmingCharacters(in: .whitespaces).isEmpty && text.count <= length
                && text.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        }
        try need(id.wholeMatch(of: /[a-z][a-z0-9-]{1,30}/) != nil, "\"id\" must be 2 to 31 small letters, digits or dashes")
        try need(ServiceID(rawValue: id) == nil && !Self.reserved.contains(id), "\"\(id)\" is already used by Quota Bar")
        try need(plain(name, 30), "\"name\" must be one line of up to 30 characters")
        try need(address(website), "\"website\" must be an https address")
        try need(page == nil || address(page), "\"page\" must be an https address")
        try need(unit.map { $0.wholeMatch(of: /[\p{L}][\p{L} -]{0,19}/) != nil } ?? true, "\"unit\" must be up to 20 letters")
        try need(app.map { $0.wholeMatch(of: /[A-Za-z0-9.-]{3,120}/) != nil } ?? true, "\"app\" must be a bundle ID")
        try need(price.map { $0 >= 0 && $0 < 100_000 } ?? true, "\"price\" must be a monthly price in dollars")
        try need(allowance.map { $0 > 0 && $0.isFinite } ?? true, "\"allowance\" must be more than zero")
        try need(renewal_day.map { (1...31).contains($0) } ?? true, "\"renewal_day\" must be 1 to 31")
        try need(icon.map { $0.count <= Self.iconLimit } ?? true, "The logo must be smaller than 200 KB")
        // This text goes into a request to a browser that is signed in to the person's accounts, so it stays a short label.
        try need(
            look_for.map { $0.wholeMatch(of: /[\p{L}\p{N} ,'()%\/&+-]{1,80}/) != nil } ?? true,
            "\"look_for\" must be up to 80 letters, digits and simple punctuation")
        guard source == .api else { return self }
        guard let api, address(api.url) else { throw ReaderError.failed("\"api.url\" must be an https address") }
        let token = /[A-Za-z0-9-]{1,60}/
        let barred: Set<String> = ["cookie", "host", "content-length", "connection"]
        for name in [api.key_header].compactMap({ $0 }) + (api.headers ?? [:]).keys {
            try need(name.wholeMatch(of: token) != nil && !barred.contains(name.lowercased()), "The header \"\(name)\" is not allowed")
        }
        for (name, value) in api.headers ?? [:] {
            try need(plain(value, 100), "The header \"\(name)\" must be one short line")
            try need(
                !["authorization", "x-api-key", "xi-api-key", "api-key"].contains(name.lowercased()),
                "Never put a key in a definition. Name its header in \"key_header\" and paste the key in Settings")
        }
        try need(api.key_prefix.map { $0.wholeMatch(of: /[A-Za-z]{0,20} ?/) != nil } ?? true, "\"key_prefix\" must be one word, such as \"Bearer \"")
        try need(api.left != nil || (api.used != nil && (api.total != nil || allowance != nil)), "\"api\" needs \"left\", or \"used\" and \"total\"")
        for path in [api.left, api.used, api.total, api.price, api.resets_on].compactMap({ $0 }) {
            try need(path.wholeMatch(of: /[A-Za-z0-9_$-]+(\.[A-Za-z0-9_$-]+){0,9}/) != nil, "\"\(path)\" is not a path such as data.credits")
        }
        return self
    }
}

/// Reads a balance from the address in a definition. It sends one GET request and follows no redirect.
public struct CustomReader: UsageReader {
    let service: ServiceID
    let definition: CustomService
    let secrets: any SecretStore
    let transport: any HTTPTransport
    let preferences: Preferences

    public init?(service: ServiceID, secrets: any SecretStore, transport: any HTTPTransport, preferences: Preferences) {
        guard let definition = service.custom, definition.source == .api else { return nil }
        self.service = service
        self.definition = definition
        self.secrets = secrets
        self.transport = transport
        self.preferences = preferences
    }

    public func read(now: Date) async throws -> Reading {
        guard let api = definition.api, let url = URL(string: api.url) else { throw ReaderError.failed("The definition has no address") }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in api.headers ?? [:] { request.setValue(value, forHTTPHeaderField: name) }
        if let header = api.key_header {
            guard let key = try secrets.get(definition.keyName), !key.isEmpty else {
                throw ReaderError.needsSetup("Add your \(definition.name) key in Settings")
            }
            request.setValue((api.key_prefix ?? "") + String(decoding: key, as: UTF8.self), forHTTPHeaderField: header)
        }
        let (body, response) = try await transport.send(request)
        switch response.statusCode {
        case 200: return try Self.parse(body, service: service, definition: definition, plan: preferences.plan(service), now: now)
        case 401, 403: throw ReaderError.needsSetup("\(definition.name) refused the key")
        default: throw ReaderError.failed("\(definition.name) answered with error \(response.statusCode)")
        }
    }

    static func parse(
        _ data: Data, service: ServiceID, definition: CustomService, plan: PlanSettings, now: Date, calendar: Calendar = .current
    ) throws -> Reading {
        guard let api = definition.api, let answer = try? JSONSerialization.jsonObject(with: data) else {
            throw ReaderError.failed("\(definition.name) changed its answer format")
        }
        func number(_ path: String?) -> Double? { path.flatMap { Self.number(Self.value(at: $0, in: answer)) } }
        let used = number(api.used)
        let total = number(api.total) ?? (api.left == nil ? definition.allowance : nil)
        guard let left = number(api.left) ?? used.flatMap({ used in total.map { $0 - used } }) else {
            throw ReaderError.failed("\(definition.name) did not report a balance")
        }
        let resets = api.resets_on.flatMap { date(value(at: $0, in: answer), calendar: calendar) }
        return Page(left: max(0, left), used: used, total: total, price: number(api.price)).reading(
            service, plan: plan, now: now, origin: .live, resets: resets.flatMap { $0 > now ? $0 : nil }, calendar: calendar)
    }

    static func value(at path: String, in answer: Any) -> Any? {
        path.split(separator: ".").reduce(answer as Any?) { current, part in
            if let list = current as? [Any] { return Int(part).flatMap { list.indices.contains($0) ? list[$0] : nil } }
            return (current as? [String: Any])?[String(part)]
        }
    }

    /// Some services write numbers as text. True and false are not numbers.
    static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return CFGetTypeID(number) == CFBooleanGetTypeID() ? nil : finite(number.doubleValue) }
        return (value as? String).flatMap(Double.init).flatMap(finite)
    }
    private static func finite(_ value: Double) -> Double? { value.isFinite ? value : nil }

    /// Takes seconds or milliseconds since 1970, an ISO 8601 time, or a plain day.
    static func date(_ value: Any?, calendar: Calendar) -> Date? {
        if let seconds = number(value) { return Date(timeIntervalSince1970: seconds > 100_000_000_000 ? seconds / 1000 : seconds) }
        guard let text = value as? String else { return nil }
        return PolarPageReader.day(text, calendar: calendar) ?? HiggsfieldReader.date(text)
    }
}
