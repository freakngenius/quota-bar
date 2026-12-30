import CryptoKit
import Foundation
import Network

public struct MCPService: Sendable {
    public var name: String
    public var endpoint: URL
    public var scope: String
    /// Sign-in pages and token requests may only go to this host or its subdomains.
    public var trustedDomain: String

    public static let higgsfield = MCPService(
        name: "Higgsfield", endpoint: URL(string: "https://mcp.higgsfield.ai/mcp")!,
        scope: "openid email offline_access", trustedDomain: "higgsfield.ai")
    public static let polar = MCPService(
        name: "Polar", endpoint: URL(string: "https://api.polarbrowser.com/mcp")!,
        scope: "tasks", trustedDomain: "polarbrowser.com")

    public func trusts(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host()?.lowercased() else { return false }
        return host == trustedDomain || host.hasSuffix("." + trustedDomain)
    }

    var secretName: String { "\(name.lowercased())-tokens" }
}

struct Tokens: Codable, Sendable {
    var access: String
    var refresh: String?
    var expiresAt: Date?
    var clientID: String
    var tokenEndpoint: URL
}

/// Signs in to a remote MCP server with the browser and calls its tools.
public actor MCPClient {
    let service: MCPService
    let secrets: any SecretStore
    let transport: any HTTPTransport
    private var sessionID: String?
    private var ready = false
    private var nextID = 1
    private var refreshing: Task<Tokens, any Error>?
    private var starting: Task<Void, any Error>?
    /// Goes up when the account changes, so work begun for the old account cannot save anything.
    private(set) var account = 0

    public init(service: MCPService, secrets: any SecretStore, transport: any HTTPTransport) {
        self.service = service
        self.secrets = secrets
        self.transport = transport
    }

    public func isConnected() -> Bool { ((try? secrets.get(service.secretName)) ?? nil) != nil }

    public func disconnect() throws {
        try secrets.set(service.secretName, nil)
        accountChanged()
    }

    private func accountChanged() {
        account += 1
        refreshing = nil
        resetSession()
    }

    private func resetSession() {
        sessionID = nil
        ready = false
        starting = nil
    }

    // MARK: Sign in

    private struct AuthServer: Decodable {
        var authorization_endpoint: URL
        var token_endpoint: URL
        var registration_endpoint: URL?
    }

    private func getJSON<T: Decodable>(_ type: T.Type, _ url: URL) async throws -> T {
        guard service.trusts(url) else { throw ReaderError.failed("\(service.name) pointed to an unknown sign-in site") }
        let (data, response) = try await transport.send(URLRequest(url: url, timeoutInterval: 20))
        guard response.statusCode == 200, let value = try? JSONDecoder().decode(type, from: data) else {
            throw ReaderError.failed("\(service.name) sign-in is not available")
        }
        return value
    }

    private func discover() async throws -> AuthServer {
        struct Resource: Decodable { var authorization_servers: [URL] }
        var parts = URLComponents(url: service.endpoint, resolvingAgainstBaseURL: false)!
        parts.path = "/.well-known/oauth-protected-resource"
        let resource = try await getJSON(Resource.self, parts.url!)
        guard let issuer = resource.authorization_servers.first else {
            throw ReaderError.failed("\(service.name) sign-in is not available")
        }
        let server = try await getJSON(
            AuthServer.self, issuer.appending(path: ".well-known/oauth-authorization-server"))
        let endpoints = [server.authorization_endpoint, server.token_endpoint, server.registration_endpoint].compactMap { $0 }
        guard endpoints.allSatisfy(service.trusts) else {
            throw ReaderError.failed("\(service.name) pointed to an unknown sign-in site")
        }
        return server
    }

    /// Opens the service's own sign-in page. The user signs in there; this app never sees the password.
    public func connect(open: @Sendable (URL) async -> Void) async throws {
        let server = try await discover()
        guard let registration = server.registration_endpoint else {
            throw ReaderError.failed("\(service.name) sign-in is not available")
        }
        let listener = try LoopbackListener()
        defer { listener.stop() }
        let redirect = "http://127.0.0.1:\(try await listener.start())/callback"

        struct Registered: Decodable { var client_id: String }
        var register = URLRequest(url: registration, timeoutInterval: 20)
        register.httpMethod = "POST"
        register.setValue("application/json", forHTTPHeaderField: "Content-Type")
        register.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_name": "Quota Bar", "redirect_uris": [redirect], "token_endpoint_auth_method": "none",
            "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"], "scope": service.scope,
        ])
        let (data, response) = try await transport.send(register)
        guard (200...201).contains(response.statusCode),
            let client = try? JSONDecoder().decode(Registered.self, from: data)
        else { throw ReaderError.failed("\(service.name) did not accept this app") }

        let verifier = Self.randomText()
        let state = Self.randomText()
        var page = URLComponents(url: server.authorization_endpoint, resolvingAgainstBaseURL: false)!
        page.queryItems =
            (page.queryItems ?? []) + [
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "client_id", value: client.client_id),
                URLQueryItem(name: "redirect_uri", value: redirect),
                URLQueryItem(name: "scope", value: service.scope),
                URLQueryItem(name: "state", value: state),
                URLQueryItem(name: "code_challenge", value: Self.challenge(verifier)),
                URLQueryItem(name: "code_challenge_method", value: "S256"),
                URLQueryItem(name: "resource", value: service.endpoint.absoluteString),
            ]
        await open(page.url!)
        let code = try await listener.code(state: state, timeout: 300)
        let tokens = try await requestTokens(
            server.token_endpoint, clientID: client.client_id,
            [
                "grant_type": "authorization_code", "code": code, "redirect_uri": redirect, "code_verifier": verifier,
            ], oldRefresh: nil)
        try save(tokens)
        accountChanged()
    }

    static func randomText() -> String {
        Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }).base64URL
    }

    static func challenge(_ verifier: String) -> String { Data(SHA256.hash(data: Data(verifier.utf8))).base64URL }

    static func formBody(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(
            fields.sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
                .joined(separator: "&").utf8)
    }

    private func requestTokens(
        _ endpoint: URL, clientID: String, _ fields: [String: String], oldRefresh: String?
    ) async throws -> Tokens {
        guard service.trusts(endpoint) else { throw ReaderError.failed("\(service.name) pointed to an unknown sign-in site") }
        struct Granted: Decodable {
            var access_token: String
            var refresh_token: String?
            var expires_in: Double?
        }
        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formBody(
            fields.merging(["client_id": clientID, "resource": service.endpoint.absoluteString]) { first, _ in first })
        let (data, response) = try await transport.send(request)
        if [400, 401, 403].contains(response.statusCode) {
            throw ReaderError.needsSetup("Sign in to \(service.name) again in Settings")
        }
        guard response.statusCode == 200, let value = try? JSONDecoder().decode(Granted.self, from: data) else {
            throw ReaderError.failed("\(service.name) sign-in is not available")
        }
        return Tokens(
            access: value.access_token, refresh: value.refresh_token ?? oldRefresh,
            expiresAt: value.expires_in.map { Date().addingTimeInterval($0) }, clientID: clientID, tokenEndpoint: endpoint)
    }

    private func save(_ tokens: Tokens) throws { try secrets.set(service.secretName, JSONEncoder().encode(tokens)) }

    private func currentTokens(forceRefresh: Bool = false) async throws -> Tokens {
        guard let data = try secrets.get(service.secretName),
            let tokens = try? JSONDecoder().decode(Tokens.self, from: data)
        else { throw ReaderError.needsSetup("Connect \(service.name) in Settings") }
        let fresh = tokens.expiresAt.map { $0 > Date().addingTimeInterval(60) } ?? true
        if fresh && !forceRefresh { return tokens }
        guard let refresh = tokens.refresh else {
            throw ReaderError.needsSetup("Sign in to \(service.name) again in Settings")
        }
        // Refresh tokens can be single use, so parallel calls share one refresh.
        if let refreshing { return try await refreshing.value }
        let owner = account
        let task = Task {
            let renewed = try await requestTokens(
                tokens.tokenEndpoint, clientID: tokens.clientID,
                ["grant_type": "refresh_token", "refresh_token": refresh], oldRefresh: refresh)
            guard owner == account else { throw ReaderError.needsSetup("Connect \(service.name) in Settings") }
            try save(renewed)
            return renewed
        }
        refreshing = task
        defer { if refreshing == task { refreshing = nil } }
        return try await task.value
    }

    // MARK: Tools

    private func post(_ message: [String: Any], timeout: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        let body = try JSONSerialization.data(withJSONObject: message)
        for attempt in 0...1 {
            let tokens = try await currentTokens(forceRefresh: attempt > 0)
            var request = URLRequest(url: service.endpoint, timeoutInterval: timeout)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(tokens.access)", forHTTPHeaderField: "Authorization")
            if ready || sessionID != nil { request.setValue("2025-06-18", forHTTPHeaderField: "MCP-Protocol-Version") }
            if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
            let answer = try await transport.send(request)
            if answer.1.statusCode != 401 { return answer }
        }
        throw ReaderError.needsSetup("Sign in to \(service.name) again in Settings")
    }

    /// Checks that the service is reachable and the sign-in is good, without calling a tool.
    public func prepare() async throws {
        guard ready else { return try await start() }
        let used = sessionID
        nextID += 1
        let (_, response) = try await post(["jsonrpc": "2.0", "id": nextID, "method": "ping"], timeout: 30)
        if response.statusCode == 404 {
            if sessionID == used { resetSession() }
            return try await start()
        }
        guard response.statusCode == 200 else {
            throw ReaderError.failed("\(service.name) answered with error \(response.statusCode)")
        }
    }

    /// Polar and Midjourney share this client, so calls that arrive together share one start.
    private func start() async throws {
        if ready { return }
        if let starting { return try await starting.value }
        let task = Task { try await openSession() }
        starting = task
        defer { if starting == task { starting = nil } }
        try await task.value
    }

    private func openSession() async throws {
        let owner = account
        nextID += 1
        let (_, response) = try await post(
            [
                "jsonrpc": "2.0", "id": nextID, "method": "initialize",
                "params": [
                    "protocolVersion": "2025-06-18", "capabilities": [String: Any](),
                    "clientInfo": ["name": "Quota Bar", "version": "1.0.0"],
                ],
            ], timeout: 30)
        guard response.statusCode == 200 else {
            throw ReaderError.failed("\(service.name) answered with error \(response.statusCode)")
        }
        guard owner == account else { throw ReaderError.needsSetup("Connect \(service.name) in Settings") }
        sessionID = response.value(forHTTPHeaderField: "Mcp-Session-Id")
        _ = try await post(["jsonrpc": "2.0", "method": "notifications/initialized"], timeout: 30)
        guard owner == account else { throw ReaderError.needsSetup("Connect \(service.name) in Settings") }
        ready = true
    }

    /// Explains a connection problem without starting any task. Prints codes and error text, never tokens.
    public func diagnose(tool: String) async -> [String] {
        do {
            let text = try await call(tool, [:], timeout: 30)
            // Digits are hidden because the answer can hold balances.
            return ["\(service.name) \(tool): " + text.replacing(/\d/, with: "#").replacing("\n", with: " ").prefix(500)]
        } catch {
            return ["\(service.name) \(tool) failed: \((error as? ReaderError)?.message ?? "\(type(of: error))")"]
        }
    }

    /// Calls one tool and returns its text.
    public func call(_ tool: String, _ arguments: [String: any Sendable], timeout: TimeInterval) async throws -> String {
        for attempt in 0...1 {
            try await start()
            let used = sessionID
            nextID += 1
            let id = nextID
            let (data, response) = try await post(
                [
                    "jsonrpc": "2.0", "id": id, "method": "tools/call",
                    "params": ["name": tool, "arguments": arguments],
                ], timeout: timeout)
            // 404 means the server forgot the session. The call did not run, so one new start is safe.
            if response.statusCode == 404 && attempt == 0 {
                if sessionID == used { resetSession() }
                continue
            }
            guard response.statusCode == 200 else {
                throw ReaderError.failed("\(service.name) answered with error \(response.statusCode)")
            }
            return try Self.toolText(data, id: id, name: service.name)
        }
        throw ReaderError.failed("\(service.name) did not answer")
    }

    /// Accepts a plain JSON answer or an event stream.
    static func toolText(_ data: Data, id: Int, name: String) throws -> String {
        struct Part: Decodable { var text: String? }
        struct Result: Decodable {
            var content: [Part]?
            var isError: Bool?
            var structuredContent: Anything?
            var isStructured: Bool { structuredContent != nil }
        }
        /// Accepts any value. Only its presence matters.
        struct Anything: Decodable { init(from decoder: any Decoder) throws {} }
        struct Problem: Decodable { var message: String? }
        struct Answer: Decodable {
            var id: Int?
            var result: Result?
            var error: Problem?
        }
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        var candidates = [text]
        candidates += text.components(separatedBy: "\n\n").map { event in
            event.split(separator: "\n").filter { $0.hasPrefix("data:") }
                .map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
        }
        for candidate in candidates {
            let bytes = Data(candidate.utf8)
            guard let answer = try? JSONDecoder().decode(Answer.self, from: bytes), answer.id == id else { continue }
            let words = (answer.result?.content ?? []).compactMap(\.text).joined(separator: "\n")
            guard answer.error == nil, let result = answer.result, result.isError != true else {
                let reason = (answer.error?.message ?? words).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                throw ReaderError.refused(reason.isEmpty ? "\(name) could not answer" : "\(name) says: \(reason.prefix(140))")
            }
            // Some tools put the numbers here and only a sentence in the text.
            if result.isStructured, let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                let inner = (object["result"] as? [String: Any])?["structuredContent"] as? [String: Any],
                let json = try? JSONSerialization.data(withJSONObject: inner)
            {
                return String(decoding: json, as: UTF8.self)
            }
            return words
        }
        throw ReaderError.failed("\(name) changed its answer format")
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Catches the browser's return trip on this Mac only.
final class LoopbackListener: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "quotabar.signin")
    private let stream: AsyncStream<[String: String]>
    private let arrivals: AsyncStream<[String: String]>.Continuation

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        (stream, arrivals) = AsyncStream.makeStream()
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [arrivals, queue] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let query = Self.callbackQuery(data ?? Data())
                let body = query == nil ? "Not found" : "Quota Bar received the sign-in. You can close this tab."
                let status = query == nil ? "404 Not Found" : "200 OK"
                let page =
                    "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                connection.send(content: Data(page.utf8), completion: .contentProcessed { _ in connection.cancel() })
                if let query { arrivals.yield(query) }
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed, .cancelled, .waiting:
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: ReaderError.failed("Could not open the sign-in return address"))
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    static func callbackQuery(_ data: Data) -> [String: String]? {
        let words = String(decoding: data, as: UTF8.self).prefix { $0 != "\r" && $0 != "\n" }.split(separator: " ")
        guard words.count >= 2, words[0] == "GET", let parts = URLComponents(string: String(words[1])),
            parts.path == "/callback"
        else { return nil }
        return Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { first, _ in first }
    }

    /// Ignores any request whose state does not match, so another page cannot finish the sign-in.
    func code(state: String, timeout: TimeInterval) async throws -> String {
        let timer = Task { [arrivals] in
            try await Task.sleep(for: .seconds(timeout))
            arrivals.finish()
        }
        defer { timer.cancel() }
        for await query in stream where query["state"] == state {
            if let code = query["code"], !code.isEmpty { return code }
            throw ReaderError.needsSetup("Sign-in was declined")
        }
        throw ReaderError.needsSetup("Sign-in timed out. Try again")
    }

    func stop() {
        listener.cancel()
        arrivals.finish()
    }
}
