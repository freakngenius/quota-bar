import Foundation

public struct ProcessRunner: Sendable {
    public struct Output: Sendable {
        public var text: String
        public var exitCode: Int32
        public var timedOut: Bool
    }

    public init() {}

    /// Finds a command line tool without relying on the shell, since a Mac app starts with a bare PATH.
    public static func locate(_ name: String) -> URL? {
        locate(name, home: FileManager.default.homeDirectoryForCurrentUser.path, shared: ["/opt/homebrew/bin", "/usr/local/bin"])
    }

    /// The version managers keep their tools in the home folder, and nvm and fnm have one folder per Node version.
    static func locate(_ name: String, home: String, shared: [String]) -> URL? {
        func newestFirst(_ folder: String, _ inner: String) -> [String] {
            let versions = (try? FileManager.default.contentsOfDirectory(atPath: "\(home)/\(folder)")) ?? []
            return versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }.map { "\(home)/\(folder)/\($0)/\(inner)" }
        }
        let own = [
            ".volta/bin", ".asdf/shims", ".local/share/mise/shims", ".bun/bin", ".npm-global/bin", "Library/pnpm", ".claude/local",
        ].map { "\(home)/\($0)" }
        return
            (["\(home)/.local/bin"] + shared + own + newestFirst(".nvm/versions/node", "bin")
            + newestFirst(".local/share/fnm/node-versions", "installation/bin"))
            .map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Runs a tool and collects its output. With `until`, stops as soon as a line matches.
    public func run(
        _ tool: URL, _ arguments: [String], input: String? = nil, timeout: TimeInterval,
        until: (@Sendable (String) -> Bool)? = nil
    ) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(
                    with: Result {
                        try Self.runBlocking(tool, arguments, input: input, timeout: timeout, until: until)
                    })
            }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    private static func runBlocking(
        _ tool: URL, _ arguments: [String], input: String?, timeout: TimeInterval,
        until: (@Sendable (String) -> Bool)?
    ) throws -> Output {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.environment = [
            "HOME": home, "USER": NSUserName(), "LANG": "en_US.UTF-8", "TMPDIR": NSTemporaryDirectory(),
            // A tool that npm installed needs the Node beside it.
            "PATH": "\(tool.deletingLastPathComponent().path):\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
        ]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("quotabar-empty")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        process.currentDirectoryURL = folder

        let output = Pipe()
        let stdin = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = stdin
        // A tool that exits early must not kill this app with SIGPIPE.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        if let input { try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
        if until == nil { try? stdin.fileHandleForWriting.close() }

        let timedOut = Flag()
        let pid = process.processIdentifier
        let stopper = DispatchWorkItem {
            timedOut.set()
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stopper)

        var data = Data()
        var lineStart = data.startIndex
        var answered = false
        reading: while true {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            data.append(chunk)
            guard let until else { continue }
            while let end = data[lineStart...].firstIndex(of: 0x0A) {
                let line = String(decoding: data[lineStart..<end], as: UTF8.self)
                lineStart = data.index(after: end)
                if until(line) {
                    answered = true
                    break reading
                }
            }
        }
        try? stdin.fileHandleForWriting.close()
        if until != nil, process.isRunning {
            process.terminate()
            // Some tools ignore a polite stop, and waiting for them would freeze this reader.
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }
        process.waitUntilExit()
        stopper.cancel()
        return Output(
            text: String(decoding: data, as: UTF8.self), exitCode: process.terminationStatus,
            timedOut: !answered && timedOut.isSet)
    }
}
