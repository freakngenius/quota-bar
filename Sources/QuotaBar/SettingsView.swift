import QuotaCore
import SwiftUI

@MainActor
final class Accounts: ObservableObject {
    let store: UsageStore
    let secrets: any SecretStore
    let clients: [ServiceID: MCPClient]
    @Published var connected: Set<ServiceID> = []
    @Published var busy: Set<ServiceID> = []
    @Published var problems: [ServiceID: String] = [:]

    init(store: UsageStore, secrets: any SecretStore, clients: [ServiceID: MCPClient]) {
        self.store = store
        self.secrets = secrets
        self.clients = clients
        Task { await reload() }
    }

    func reload() async {
        for (service, client) in clients { set(service, await client.isConnected()) }
        for service in store.services {
            if let name = keyName(service) { set(service, ((try? secrets.get(name)) ?? nil) != nil) }
        }
    }

    private func keyName(_ service: ServiceID) -> String? {
        service == .elevenlabs ? ElevenLabsReader.keyName : service.custom.flatMap { $0.needsKey ? $0.keyName : nil }
    }

    private func set(_ service: ServiceID, _ value: Bool) {
        if value { connected.insert(service) } else { connected.remove(service) }
    }

    private func attempt(_ service: ServiceID, removing: Bool = false, _ work: () async throws -> Void) async {
        busy.insert(service)
        problems[service] = nil
        do { try await work() } catch {
            problems[service] = (error as? ReaderError)?.message ?? "That did not work. Try again"
        }
        busy.remove(service)
        await reload()
        if removing && !connected.contains(service) { store.accountRemoved(service) } else { store.accountChanged(service) }
    }

    func connect(_ service: ServiceID) async {
        guard let client = clients[service] else { return }
        await attempt(service) {
            try await client.connect { url in await MainActor.run { _ = NSWorkspace.shared.open(url) } }
        }
    }

    func disconnect(_ service: ServiceID) async {
        guard let client = clients[service] else { return }
        await attempt(service, removing: true) { try await client.disconnect() }
    }

    func saveKey(_ service: ServiceID, _ key: String?) async {
        guard let name = keyName(service) else { return }
        await attempt(service, removing: key == nil) { try secrets.set(name, key.map { Data($0.utf8) }) }
    }

    /// Adds or replaces a subscription from pasted text and returns what to do next.
    func add(_ text: String) throws -> String {
        let definition = try Commands.checkIcon(CustomService.parse(text))
        try store.preferences.add(definition, secrets: secrets)
        store.reload()
        Task { await reload() }
        return "Added \(Commands.summary(definition))"
    }

    func remove(_ service: ServiceID) {
        guard let custom = service.custom else { return }
        problems[service] = nil
        do {
            try store.preferences.remove(custom, secrets: secrets)
            connected.remove(service)
        } catch { problems[service] = (error as? ReaderError)?.message ?? "That did not work. Try again" }
        store.reload()
    }
}

struct SettingsView: View {
    @ObservedObject var accounts: Accounts
    @ObservedObject var store: UsageStore
    @ObservedObject var options: BarOptions
    @State private var definition = ""
    @State private var added: (text: String, worked: Bool)?
    @State private var removing: ServiceID?
    @State private var version = 0

    private var preferences: Preferences { accounts.store.preferences }

    var body: some View {
        Form {
            Section("Bar") {
                Picker("Direction", selection: $options.vertical) {
                    Text("Horizontal").tag(false)
                    Text("Vertical").tag(true)
                }
                .pickerStyle(.segmented)
                Toggle("Pin to this desktop", isOn: $options.pinned)
                note("Shift-click the bar to pin it to its spot on one desktop. Shift-click again to release it.")
                note("Double-click an icon to open its app or website.")
            }
            Section("Subscriptions") {
                ForEach(options.order, id: \.self) { service in
                    HStack {
                        Toggle(
                            service.displayName,
                            isOn: Binding(get: { options.isOn(service) }, set: { options.setOn(service, $0) })
                        )
                        .disabled(options.shown == [service])
                        move(service, by: -1, "Move \(service.displayName) earlier", "chevron.up")
                            .disabled(service == options.order.first)
                        move(service, by: 1, "Move \(service.displayName) later", "chevron.down")
                            .disabled(service == options.order.last)
                    }
                }
                note("Off means hidden and not read. Its sign-in stays saved.")
            }
            Section("Add a subscription") {
                note("Copy the request, paste it into Claude or ChatGPT, and say what else you pay for. The chat does the setup, or gives you a definition to paste here.")
                CopyButton("Copy request for my AI chat") { Prompts.setup(command: Commands.path) }
                TextField("Definition", text: $definition, prompt: Text("Paste what the chat gave you"), axis: .vertical)
                    .lineLimit(1...6)
                Button("Add") {
                    do {
                        added = (try accounts.add(definition), true)
                        definition = ""
                    } catch { added = ((error as? ReaderError)?.message ?? "That did not work", false) }
                }
                .disabled(definition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let added { Text(added.text).foregroundStyle(added.worked ? Color.secondary : Color.red) }
            }
            ForEach(options.shown, id: \.self) { service in
                if let custom = service.custom { Section(service.displayName) { addedSection(service, custom) } }
            }
            if options.isOn(.claude) {
                Section("Claude") {
                    plan(.claude)
                    note("Read from Claude Code on this Mac. The price is the US list price of your plan.")
                    byHand { price(.claude) }
                }
            }
            if options.isOn(.chatgpt) {
                Section("ChatGPT") {
                    plan(.chatgpt)
                    note("Read from Codex on this Mac. It covers Codex limits, not regular chat messages.")
                    byHand { price(.chatgpt) }
                }
            }
            if options.isOn(.higgsfield) {
                Section("Higgsfield") {
                    connection(.higgsfield)
                    plan(.higgsfield)
                    priceProblem(.higgsfield)
                    daily(.higgsfield, "Look up my price once with Polar")
                    note("Balance, plan size and renewal come from Higgsfield. It does not report your price.")
                    byHand { price(.higgsfield) }
                }
            }
            if options.isOn(.polar) {
                Section("Polar") {
                    connection(.polar)
                    plan(.polar)
                    daily(.polar, "Check once a day with Polar")
                    note("Each check is a Polar task and costs credits. The first test cost 16.7. Polar must be open.")
                    byHand {
                        price(.polar)
                        allowance(.polar, "Monthly credits")
                        renewal(.polar)
                    }
                }
            }
            if options.isOn(.elevenlabs) {
                Section("ElevenLabs") {
                    KeyField(accounts: accounts, service: .elevenlabs)
                    if !accounts.connected.contains(.elevenlabs) {
                        Link("Open the ElevenLabs key page", destination: URL(string: "https://elevenlabs.io/app/developers/api-keys")!)
                        note("Create a key with only User read access. It is kept in the Mac Keychain.")
                    }
                    problem(.elevenlabs)
                    plan(.elevenlabs)
                    byHand { price(.elevenlabs) }
                }
            }
            if options.isOn(.midjourney) {
                Section("Midjourney") {
                    daily(.midjourney, "Check once a day with Polar")
                    note("Midjourney's terms ban automated tools. A daily check by Polar could get your account blocked.")
                    handOff(.midjourney)
                    plan(.midjourney)
                    byHand {
                        price(.midjourney)
                        renewal(.midjourney)
                        TypedBalance(store: store, service: .midjourney, name: "Fast hours")
                    }
                }
            }
            if options.isOn(.magnific) {
                Section("Magnific") {
                    daily(.magnific, "Check once a day with Polar")
                    note("Magnific's terms limit automated tools. A daily check by Polar could get your account blocked, and each check costs Polar credits.")
                    note("For accounts on magnific.ai. Its page shows only the tokens left, so type your plan's tokens, price and renewal day below.")
                    handOff(.magnific)
                    plan(.magnific)
                    byHand {
                        price(.magnific)
                        renewal(.magnific)
                        TypedBalance(store: store, service: .magnific, name: "Tokens")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 620)
    }

    @ViewBuilder private func addedSection(_ service: ServiceID, _ custom: CustomService) -> some View {
        switch custom.source {
        case .api:
            if custom.needsKey {
                KeyField(accounts: accounts, service: service)
                note("The key is kept in the Mac Keychain and sent only to \(custom.host).")
            } else {
                note("Read from \(custom.host).")
            }
        case .page:
            daily(service, "Check once a day with Polar")
            if !accounts.connected.contains(.polar) { note("Connect Polar first. Switch Polar on above to see its section.") }
            note("Polar opens \(custom.pageLink.absoluteString) in your signed-in browser. Each check costs Polar credits. Some services ban automated tools, so read their terms first.")
            handOff(service)
        case .report:
            handOff(service)
        }
        problem(service)
        plan(service)
        byHand {
            price(service)
            allowance(service, "\(service.unit.prefix(1).uppercased() + service.unit.dropFirst()) in plan")
            renewal(service)
        }
        Button("Remove \(service.displayName)", role: .destructive) { removing = service }
            .confirmationDialog(
                "Remove \(service.displayName)?", isPresented: Binding(get: { removing == service }, set: { if !$0 { removing = nil } })
            ) {
                Button("Remove", role: .destructive) { accounts.remove(service) }
            } message: {
                Text("This deletes its settings, its last reading and its key from this Mac.")
            }
    }

    /// For people who want another app to do the daily check.
    private func handOff(_ service: ServiceID) -> some View {
        DisclosureGroup("Use another app for the daily check") {
            note("Copy the text for your app and paste it there. It creates a task that reads the page once a day.")
            HStack {
                ForEach(Prompts.Helper.allCases, id: \.self) { helper in
                    CopyButton("Copy for \(helper.name)") { Prompts.daily(service, helper: helper, command: Commands.path) }
                }
            }
            PasteField { try accounts.store.report(service, $0) }
        }
    }

    private func move(_ service: ServiceID, by step: Int, _ label: String, _ symbol: String) -> some View {
        Button(label, systemImage: symbol) { withAnimation { options.move(service, by: step) } }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(label)
    }

    private func plan(_ service: ServiceID) -> some View {
        _ = version
        let text = Wording.plan(
            price: preferences.price(service), allowance: preferences.allowance(service),
            unit: service.unit, renewalDay: preferences.renewalDay(service))
        return LabeledContent("Plan") { Text(text ?? "Not found yet") }
    }

    /// Says why the one-time price lookup has no answer, for example when Polar waits for a reply.
    @ViewBuilder private func priceProblem(_ service: ServiceID) -> some View {
        if preferences.price(service) == nil, accounts.connected.contains(service) {
            if preferences.lookedUp(service) != nil {
                note("Polar found no price. You can type it below.")
            } else if let text = store.lookupProblems[service] {
                note("Price lookup: \(text)")
            }
        }
    }

    /// Typed values are optional. They replace what the app found.
    private func byHand<Content: View>(@ViewBuilder _ content: @escaping () -> Content) -> some View {
        DisclosureGroup("Type my own values", content: content)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private func problem(_ service: ServiceID) -> some View {
        if let text = accounts.problems[service] { Text(text).foregroundStyle(.red) }
    }

    /// Settings live outside SwiftUI, so each change bumps `version` to redraw.
    private func bind<T: Equatable>(_ get: @escaping () -> T, _ set: @escaping (T) -> Void) -> Binding<T> {
        Binding(
            get: {
                _ = version
                return get()
            },
            set: {
                // Number fields also report a value when they only gain focus.
                guard $0 != get() else { return }
                set($0)
                version += 1
                accounts.store.tick()
            })
    }

    private func price(_ service: ServiceID) -> some View {
        TextField(
            "Monthly price ($)", value: bind({ preferences.typedPrice(service) }, { preferences.setPrice(service, $0) }),
            format: .number, prompt: Text("Automatic"))
    }

    private func allowance(_ service: ServiceID, _ title: String) -> some View {
        TextField(
            title,
            value: bind(
                { preferences.typedAllowance(service) },
                {
                    preferences.setAllowance(service, $0)
                    accounts.store.settingsChanged(service)
                }), format: .number, prompt: Text("Automatic"))
    }

    private func renewal(_ service: ServiceID) -> some View {
        Picker(
            "Renews on day",
            selection: bind(
                { preferences.typedRenewalDay(service) ?? 0 },
                {
                    preferences.setRenewalDay(service, $0 == 0 ? nil : $0)
                    accounts.store.settingsChanged(service)
                })
        ) {
            Text("Automatic").tag(0)
            ForEach(1...31, id: \.self) { Text("\($0)").tag($0) }
        }
    }

    private func daily(_ service: ServiceID, _ title: String) -> some View {
        Toggle(
            title,
            isOn: bind({ preferences.dailyCheck(service) }, { preferences.setDailyCheck(service, $0) }))
    }

    @ViewBuilder private func connection(_ service: ServiceID) -> some View {
        LabeledContent("Account") {
            if accounts.busy.contains(service) {
                Text("Finish signing in in your browser").foregroundStyle(.secondary)
            } else if accounts.connected.contains(service) {
                Button("Disconnect") { Task { await accounts.disconnect(service) } }
            } else {
                Button("Connect") { Task { await accounts.connect(service) } }
            }
        }
        problem(service)
    }
}

/// What is left and the size of the plan, typed by the person.
private struct TypedBalance: View {
    let store: UsageStore
    let service: ServiceID
    let name: String
    @State private var left: Double?
    @State private var total: Double?

    var body: some View {
        TextField("\(name) left", value: $left, format: .number, prompt: Text("Not set"))
        TextField("\(name) in plan", value: $total, format: .number, prompt: Text("Not set"))
            .onAppear { total = store.preferences.typedAllowance(service) }
        Button("Save \(service.unit)") {
            if let left {
                store.enter(service, left: left, total: total)
            } else {
                // The size alone still helps a daily check, which only finds what is left.
                store.preferences.setAllowance(service, total)
                store.settingsChanged(service)
            }
        }
    }
}

private struct KeyField: View {
    @ObservedObject var accounts: Accounts
    let service: ServiceID
    @State private var key = ""

    var body: some View {
        if accounts.connected.contains(service) {
            LabeledContent("API key") { Button("Remove key") { Task { await accounts.saveKey(service, nil) } } }
        } else {
            HStack {
                SecureField("API key", text: $key)
                Button("Save") {
                    let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    key = ""
                    if !clean.isEmpty { Task { await accounts.saveKey(service, clean) } }
                }
            }
        }
    }
}

private struct CopyButton: View {
    let title: String
    let text: () -> String
    @State private var copied = false

    init(_ title: String, text: @escaping () -> String) {
        self.title = title
        self.text = text
    }

    var body: some View {
        Button(copied ? "Copied" : title) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text(), forType: .string)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        }
    }
}

/// Takes the line of numbers that a chat without access to this Mac returns.
private struct PasteField: View {
    let save: (String) throws -> Void
    @State private var text = ""
    @State private var problem: String?

    var body: some View {
        HStack {
            TextField("Numbers", text: $text, prompt: Text("Paste the line it returns"))
            Button("Save") {
                do {
                    try save(text)
                    (text, problem) = ("", nil)
                } catch { problem = (error as? ReaderError)?.message ?? "That did not work" }
            }
            .disabled(text.isEmpty)
        }
        if let problem { Text(problem).foregroundStyle(.red) }
    }
}
