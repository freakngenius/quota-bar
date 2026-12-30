import Foundation

/// Text that a person pastes into an AI chat. Kept here so that Settings and the command line give the same words.
public enum Prompts {
    public static let repository = "https://github.com/freakngenius/quota-bar"

    public enum Helper: String, CaseIterable, Sendable {
        case claude, chatgpt, polar
        public var name: String {
            switch self {
            case .claude: "Claude"
            case .chatgpt: "ChatGPT"
            case .polar: "Polar"
            }
        }
    }

    /// Asks a chat to add subscriptions. A chat that can run commands does the work. Any other returns a definition to paste.
    public static func setup(command: String) -> String {
        """
        Set up Quota Bar for my AI subscriptions. Quota Bar is a Mac app that shows what is left of each one.

        I also pay for: [LIST YOUR OTHER SUBSCRIPTIONS HERE]

        Read \(repository)/blob/main/skills/quota-bar/SKILL.md and follow it. The app is installed. Its command is:
        '\(command)'

        If you can run commands on this Mac, run them, and give me numbered steps only for what I must do myself. If you \
        cannot, give me one definition in JSON per subscription. I will paste each one into Settings, under Add a subscription. \
        Look up each service's official documentation for a balance address before you choose. Do not guess an address. \
        Never ask me for a key or a password in this chat.

        A definition looks like this:
        {"id": "example", "name": "Example", "website": "https://example.com", "unit": "credits", "source": "api", \
        "api": {"url": "https://api.example.com/v1/credits", "key_header": "Authorization", "key_prefix": "Bearer ", \
        "left": "data.remaining", "total": "data.limit", "resets_on": "data.renews_at"}}
        Without such an address, use "source": "page" with "page": "https://example.com/account/usage" and "look_for": \
        "Credits remaining" if I have the Polar browser, or else "source": "report" with the same "page".
        """
    }

    /// Asks an AI app to create the daily check for one service.
    public static func daily(_ service: ServiceID, helper: Helper, command: String) -> String {
        let builtIn: [ServiceID: String] = [
            .midjourney: "\"Remaining Fast hours\" under Usage details", .magnific: "\"Tokens\" under Account Details",
        ]
        let look = service.custom?.look_for.map { "\"\($0)\"" } ?? builtIn[service]
        let read = """
            1. Open \(service.usageURL.absoluteString) in my browser, where I am signed in to \(service.displayName).
            2. Find my remaining \(service.unit)\(look.map { ", shown as \($0)" } ?? "").
            3. This is read-only. \(Page.readOnly) If the page asks for a sign-in or a check that you are human, stop and tell me.
            4. Write one line of JSON with only numbers and a date, and null for anything the page does not show:
               \(Page.form)
               \(Page.meaning)
            """
        let paste = "Show me only that line. I will paste it into Quota Bar's Settings, under \(service.displayName)."
        switch helper {
        case .claude:
            return """
                Create a scheduled task on this Mac that runs once a day at 9:00 and is named "Quota Bar: \(service.displayName)". \
                It must run on this Mac, not in the cloud, because it uses my browser and a local command. Each run does this:

                \(read)
                5. Run this command, with the JSON in place of JSON_LINE:
                   '\(command)' report \(service.rawValue) 'JSON_LINE'
                   It must answer "Saved". If it does not, tell me what it said.

                Run it once now so that I can see it work.
                """
        case .chatgpt:
            return """
                Create a task that runs once a day at 9:00 and is named "Quota Bar: \(service.displayName)". Each run does this:

                \(read)
                5. If you can run commands on this Mac, run this one, with the JSON in place of JSON_LINE:
                   '\(command)' report \(service.rawValue) 'JSON_LINE'
                   It must answer "Saved".
                6. If you cannot run commands on this Mac: \(paste)

                Run it once now so that I can see it work.
                """
        case .polar:
            return """
                Create a workflow that runs once a day at 9:00 and is named "Quota Bar: \(service.displayName)". Each run does this:

                \(read)
                5. \(paste)

                Run it once now so that I can see it work.
                """
        }
    }
}
