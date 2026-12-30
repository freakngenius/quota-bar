import Foundation
import Testing

@testable import QuotaCore

final class MemorySecrets: SecretStore {
    let items = Box<[String: Data]>([:])
    func get(_ name: String) -> Data? { items.value[name] }
    func set(_ name: String, _ value: Data?) { items.value[name] = value }
}

/// Plays the service. Every request is recorded.
final class FakeServer: HTTPTransport {
    let requests = Box<[URLRequest]>([])
    let answer: @Sendable (URLRequest, String) -> (Int, String)
    init(_ answer: @escaping @Sendable (URLRequest, String) -> (Int, String)) { self.answer = answer }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.value.append(request)
        let (status, body) = answer(request, String(decoding: request.httpBody ?? Data(), as: UTF8.self))
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Mcp-Session-Id": "s1"])!)
    }
}

func messageID(_ body: String) -> Int {
    ((try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any])?["id"] as? Int ?? 0
}

func toolAnswer(_ body: String, _ text: String, stream: Bool = false) -> String {
    let object: [String: Any] = ["jsonrpc": "2.0", "id": messageID(body), "result": ["content": [["type": "text", "text": text]]]]
    let json = String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    return stream ? "event: message\r\ndata: \(json)\r\n\r\n" : json
}

func signedIn(_ service: MCPService, expires: Date? = nil) -> MemorySecrets {
    let secrets = MemorySecrets()
    let tokens = Tokens(
        access: "old", refresh: "r1", expiresAt: expires, clientID: "c1", tokenEndpoint: URL(string: "https://\(service.trustedDomain)/token")!)
    secrets.set(service.secretName, try! JSONEncoder().encode(tokens))
    return secrets
}

@Suite struct Connections {
    @Test func signInEndToEnd() async throws {
        let server = FakeServer { request, body in
            switch request.url!.path() {
            case "/.well-known/oauth-protected-resource": (200, #"{"authorization_servers":["https://higgsfield.ai/_clerk"]}"#)
            case "/_clerk/.well-known/oauth-authorization-server":
                (200, #"{"authorization_endpoint":"https://higgsfield.ai/a","token_endpoint":"https://higgsfield.ai/t","registration_endpoint":"https://higgsfield.ai/r"}"#)
            case "/r": (201, #"{"client_id":"new"}"#)
            case "/t": body.contains("code=good") ? (200, #"{"access_token":"tok","refresh_token":"ref","expires_in":3600}"#) : (400, "{}")
            default: (404, "")
            }
        }
        let secrets = MemorySecrets()
        let client = MCPClient(service: .higgsfield, secrets: secrets, transport: server)
        try await client.connect { page in
            let items = URLComponents(url: page, resolvingAgainstBaseURL: false)!.queryItems!
            func item(_ name: String) -> String { items.first { $0.name == name }!.value! }
            #expect(item("code_challenge_method") == "S256")
            // A forged return trip with the wrong state arrives first and must be ignored.
            for query in ["state=forged&code=evil", "state=\(item("state"))&code=good"] {
                _ = try? await URLSession.shared.data(from: URL(string: "\(item("redirect_uri"))?\(query)")!)
            }
        }
        let saved = try JSONDecoder().decode(Tokens.self, from: secrets.get("higgsfield-tokens")!)
        #expect(saved.access == "tok" && saved.refresh == "ref" && saved.clientID == "new")
    }

    @Test func refusesForeignSignInSites() async {
        let server = FakeServer { _, _ in (200, #"{"authorization_servers":["https://higgsfield.ai.evil.com"]}"#) }
        let client = MCPClient(service: .higgsfield, secrets: MemorySecrets(), transport: server)
        await #expect(throws: ReaderError.failed("Higgsfield pointed to an unknown sign-in site")) { try await client.connect { _ in } }
        #expect(server.requests.value.count == 1)
        #expect(!MCPService.polar.trusts(URL(string: "http://polarbrowser.com")!))
        #expect(!MCPService.polar.trusts(URL(string: "https://notpolarbrowser.com")!))
    }

    @Test func refreshesAnExpiredSignInAndReadsAStream() async throws {
        let server = FakeServer { request, body in
            if request.url!.path() == "/token" { return (200, #"{"access_token":"new","expires_in":3600}"#) }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer new" else { return (401, "") }
            return (200, toolAnswer(body, #"{"credits":10}"#, stream: true))
        }
        let secrets = signedIn(.higgsfield, expires: .distantPast)
        let client = MCPClient(service: .higgsfield, secrets: secrets, transport: server)
        #expect(try await client.call("balance", [:], timeout: 5) == #"{"credits":10}"#)
        // The service sent no new refresh token, so the old one is kept.
        #expect(try JSONDecoder().decode(Tokens.self, from: secrets.get("higgsfield-tokens")!).refresh == "r1")
    }

    @Test func rejectedSignInAsksForSetup() async {
        let client = MCPClient(service: .polar, secrets: signedIn(.polar), transport: FakeServer { _, _ in (401, "") })
        await #expect(throws: ReaderError.needsSetup("Sign in to Polar again in Settings")) { try await client.prepare() }
    }
}

@Suite struct PolarChecks {
    func reader(_ server: FakeServer, _ preferences: Preferences) -> PolarPageReader {
        PolarPageReader(
            service: .polar, client: MCPClient(service: .polar, secrets: signedIn(.polar), transport: server),
            preferences: preferences, maxChecks: 3)
    }

    @Test func runsOneTaskAndWaitsForIt() async throws {
        let polls = Box(0)
        let server = FakeServer { _, body in
            if body.contains("polar_start_task") { return (200, toolAnswer(body, #"{"task_id":"t1","state":"working"}"#)) }
            if body.contains("polar_get_task") {
                polls.value += 1
                let done = #"{"task_id":"t1","state":"finished","reply":"{\"left\": 40, \"total\": 100, \"resets_on\": null}"}"#
                return (200, toolAnswer(body, polls.value < 2 ? #"{"task_id":"t1","state":"working"}"# : done))
            }
            return (200, toolAnswer(body, ""))
        }
        let preferences = scratchPreferences()
        #expect(try await reader(server, preferences).read(now: now).ringFraction == 0.4)
        #expect(polls.value == 2 && preferences.lastAttempt(.polar) == now)
    }

    @Test func offlineDoesNotUseUpTheDayButAFailedTaskDoes() async {
        let offline = scratchPreferences()
        await #expect(throws: ReaderError.self) { try await reader(FakeServer { _, _ in (503, "") }, offline).read(now: now) }
        #expect(offline.lastAttempt(.polar) == nil)

        let failed = scratchPreferences()
        let server = FakeServer { _, body in (200, toolAnswer(body, #"{"task_id":"t1","state":"failed"}"#)) }
        await #expect(throws: ReaderError.self) { try await reader(server, failed).read(now: now) }
        #expect(failed.lastAttempt(.polar) == now)
    }
}
