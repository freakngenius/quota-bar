import AppKit
import QuotaCore

/// The commands that an AI chat uses to set up the app. None of them takes or shows a key.
@MainActor
enum Commands {
    static let help = """
        Quota Bar commands

          status                      Read every service that is on and print it
          list                        Show each service, its ID and whether it is on
          on ID / off ID              Show or hide a service. Off means it is not read
          check FILE                  Check a definition without adding it. Use - for standard input
          add FILE [--icon IMAGE]     Add a subscription, or replace the one with the same ID
          remove ID                   Remove an added subscription and its key
          test ID                     Read one service now and print it
          report ID JSON              Save the numbers of a daily service
          prompt setup                Print the text that asks an AI chat to add subscriptions
          prompt ID claude|chatgpt|polar   Print the text that creates a daily check
          help                        Show this text

        Keys are never typed here. Paste them into Settings.
        """

    static var path: String { Bundle.main.executablePath ?? CommandLine.arguments[0] }
    static func changed(_ base: String) -> Notification.Name { Notification.Name("\(base).changed") }

    /// Returns nil when the arguments are not a command, so the app opens.
    static func run(_ arguments: [String], store: UsageStore, secrets: any SecretStore, base: String) async -> Int32? {
        guard let name = arguments.first, !name.hasPrefix("-") || name == "--help" else { return nil }
        do {
            try await perform(name, Array(arguments.dropFirst()), store, secrets, base)
            return 0
        } catch {
            FileHandle.standardError.write(Data("\((error as? ReaderError)?.message ?? "That did not work")\n".utf8))
            return 1
        }
    }

    private static func perform(
        _ name: String, _ rest: [String], _ store: UsageStore, _ secrets: any SecretStore, _ base: String
    ) async throws {
        let preferences = store.preferences
        func service() throws -> ServiceID {
            guard let id = rest.first, let found = store.services.first(where: { $0.rawValue == id }) else {
                throw ReaderError.failed("Name one of these: \(store.services.map(\.rawValue).joined(separator: ", "))")
            }
            return found
        }
        func tellApp() {
            preferences.sync()
            DistributedNotificationCenter.default().postNotificationName(
                changed(base), object: nil, userInfo: nil, deliverImmediately: true)
        }
        switch name {
        case "status": await Report.printStatus(store)
        case "list":
            for service in store.services {
                let kind = service.custom.map { "added, \($0.source.rawValue)" } ?? "built in"
                print("\(preferences.isOn(service) ? "on " : "off")  \(service.rawValue)  \(service.displayName) (\(kind))")
            }
        case "on", "off":
            let service = try service()
            guard preferences.setOn(service, name == "on") else {
                throw ReaderError.failed("Turn on another service first. The bar needs one")
            }
            tellApp()
            print("\(service.displayName) is \(name)")
        case "check":
            print(summary(try definition(rest)))
        case "add":
            let definition = try definition(rest)
            try preferences.add(definition, secrets: secrets)
            tellApp()
            print("Added \(summary(definition))")
        case "remove":
            let service = try service()
            guard let custom = service.custom else {
                throw ReaderError.failed("\(service.displayName) is built in. Use: off \(service.rawValue)")
            }
            try preferences.remove(custom, secrets: secrets)
            tellApp()
            print("Removed \(service.displayName)")
        case "test":
            let service = try service()
            if service.isDaily {
                print("\(service.displayName) is read once a day, so this shows the last reading")
            } else {
                await store.refresh(service)
            }
            Report.printStatus(of: service, store)
            guard case .ok = store.states[service] else { throw ReaderError.failed("\(service.displayName) has no current reading") }
        case "report":
            let service = try service()
            let reading = try UsageStore.report(
                service, rest.dropFirst().joined(separator: " "), preferences: preferences, now: Date())
            tellApp()
            print("Saved. \(service.displayName): \(reading.windows.first.map(Wording.usage) ?? "")")
        case "prompt":
            if rest.first == "setup" { return print(Prompts.setup(command: path)) }
            let service = try service()
            guard service.isDaily else { throw ReaderError.failed("\(service.displayName) is read live and needs no daily check") }
            guard let helper = rest.dropFirst().first.flatMap(Prompts.Helper.init) else {
                throw ReaderError.failed("Name the app that will run the check: claude, chatgpt or polar")
            }
            if service.limitsTools {
                FileHandle.standardError.write(
                    Data("\(service.displayName)'s terms limit automated tools. A daily check could get the account blocked.\n".utf8))
            }
            print(Prompts.daily(service, helper: helper, command: path))
        case "help", "--help": print(help)
        default: throw ReaderError.failed("There is no command \"\(name)\".\n\n\(help)")
        }
    }

    private static func definition(_ arguments: [String]) throws -> CustomService {
        guard let file = arguments.first else { throw ReaderError.failed("Name the file with the definition") }
        let data = file == "-" ? FileHandle.standardInput.readDataToEndOfFile() : try read(file)
        var service = try CustomService.parse(String(decoding: data, as: UTF8.self))
        if let index = arguments.firstIndex(of: "--icon") {
            guard arguments.indices.contains(index + 1) else { throw ReaderError.failed("Name the logo file after --icon") }
            service.icon = try read(arguments[index + 1])
        }
        return try checkIcon(service)
    }

    static func checkIcon(_ service: CustomService) throws -> CustomService {
        if let icon = service.icon, icon.count > 200_000 || NSImage(data: icon)?.isValid != true {
            throw ReaderError.failed("The logo must be a PNG or SVG smaller than 200 KB")
        }
        return service
    }

    private static func read(_ file: String) throws -> Data {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)) else {
            throw ReaderError.failed("Could not read the file \(file)")
        }
        return data
    }

    /// Says where data and keys go, so that the person can see it before they paste a key.
    static func summary(_ service: CustomService) -> String {
        let source =
            switch service.source {
            case .api: "reads \(service.host) every 5 minutes" + (service.needsKey ? ". Paste its key in Settings" : "")
            case .page: "is read by Polar once a day at \(service.pageLink.absoluteString). Turn the check on in Settings"
            case .report: "waits for a daily report. Print the text that creates one with: prompt \(service.id) claude"
            }
        return "\(service.name) (\(service.id)). It \(source)"
    }
}
