import Foundation
import Synchronization

/// The environment for a local (STDIO) server process.
///
/// A local server starts from an empty environment.
/// Companion copies only the variables in ``inheritedVariables``,
/// sets `PATH` to ``searchPath(home:)``,
/// and then applies the server's own variables from its settings,
/// which can override or add anything, including `PATH`.
enum ServerEnvironment {
    /// The variables that a local server inherits from Companion's environment.
    ///
    /// The MCP TypeScript and Python SDKs start STDIO servers from
    /// `HOME`, `LOGNAME`, `PATH`, `SHELL`, `TERM`, and `USER`.
    /// Companion adds the variables that tools need to find temporary files,
    /// the SSH agent, the locale, proxies, and custom certificate authorities.
    /// When Companion starts from a terminal, Xcode, or an agent,
    /// its environment can hold secrets from that session;
    /// a server that needs one must set it in its own settings.
    static let inheritedVariables: [String] = [
        "HOME",
        "LOGNAME",
        "USER",
        "SHELL",
        "TERM",
        "TMPDIR",
        "SSH_AUTH_SOCK",
        "LANG",
        "LC_ALL",
        "LC_CTYPE",
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "NO_PROXY",
        "ALL_PROXY",
        "http_proxy",
        "https_proxy",
        "no_proxy",
        "all_proxy",
        "NODE_EXTRA_CA_CERTS",
        "SSL_CERT_FILE",
    ]

    /// The directories that a local server searches for commands.
    ///
    /// An app that starts from Finder gets a minimal `PATH`,
    /// so Companion adds the usual locations of package managers
    /// and version managers.
    /// Without a home directory, the path has only the system-wide locations.
    static func searchPath(home: String?) -> String {
        var directories = [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/opt/homebrew/opt/asdf/libexec/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
            "/usr/local/sbin",
            "/opt/local/bin",
            "/opt/local/sbin",
        ]
        guard let home else { return directories.joined(separator: ":") }
        directories += [
            "\(home)/.local/bin",
            "\(home)/.cargo/bin",
            "\(home)/.local/share/mise/shims",
            "\(home)/.asdf/shims",
            "\(home)/.pyenv/shims",
            "\(home)/.rbenv/shims",
            "\(home)/.volta/bin",
            "\(home)/.bun/bin",
            "\(home)/.deno/bin",
            "\(home)/.orbstack/bin",
        ]
        return directories.joined(separator: ":")
    }

    /// Returns `home` if it can form directories in `PATH`:
    /// an absolute path with no colon, which would split a directory in two.
    static func validHome(_ home: String?) -> String? {
        guard let home, home.hasPrefix("/"), !home.contains(":") else { return nil }
        return home
    }

    /// Returns the environment for a local server.
    ///
    /// - Parameters:
    ///   - processEnvironment: Companion's own environment.
    ///   - home: The home directory, used when `processEnvironment` has no valid `HOME`.
    ///   - serverEnvironment: The server's own variables from its settings.
    static func make(
        processEnvironment: [String: String],
        home: String,
        serverEnvironment: [String: String]?
    ) -> [String: String] {
        var environment: [String: String] = [:]
        for name in inheritedVariables {
            // Skip exported shell functions, as the MCP SDKs do.
            if let value = processEnvironment[name], !value.hasPrefix("()") {
                environment[name] = value
            }
        }

        environment["PATH"] = searchPath(
            home: validHome(environment["HOME"]) ?? validHome(home))

        for (name, value) in serverEnvironment ?? [:] {
            environment[name] = value
        }
        return environment
    }
}

/// Splits a stream of bytes into lines of text.
///
/// A local server's standard error arrives in chunks
/// that can end in the middle of a line.
/// The buffer keeps the incomplete part until the rest arrives,
/// up to ``maxLineLength`` bytes.
/// It cuts a longer line at that length, ends it with ``truncationMarker``,
/// and discards the rest of the line up to the next newline.
final class StandardErrorLineBuffer: Sendable {
    /// The text at the end of a line that the buffer cut.
    static let truncationMarker = " … [line truncated]"

    /// The most bytes of one line that the buffer keeps.
    let maxLineLength: Int

    private struct State {
        var pending = Data()
        var isDiscarding = false
    }

    private let state = Mutex(State())

    init(maxLineLength: Int = 8192) {
        precondition(maxLineLength > 0)
        self.maxLineLength = maxLineLength
    }

    /// The number of bytes that wait for the end of a line.
    var bufferedByteCount: Int {
        state.withLock { $0.pending.count }
    }

    /// Adds bytes and returns the lines that they complete.
    func append(_ data: Data) -> [String] {
        state.withLock { state in
            var lines: [String] = []
            var start = data.startIndex
            while start < data.endIndex {
                let newline = data[start...].firstIndex(of: UInt8(ascii: "\n"))
                let segment = data[start..<(newline ?? data.endIndex)]
                start = newline.map { data.index(after: $0) } ?? data.endIndex

                if state.isDiscarding {
                    if newline != nil { state.isDiscarding = false }
                    continue
                }

                let room = maxLineLength - state.pending.count
                if segment.count > room {
                    state.pending.append(segment.prefix(room))
                    lines.append(
                        Self.text(Self.droppingIncompleteScalar(state.pending))
                            + Self.truncationMarker)
                    state.pending = Data()
                    state.isDiscarding = newline == nil
                } else {
                    state.pending.append(segment)
                    if newline != nil {
                        lines.append(Self.text(state.pending))
                        state.pending.removeAll(keepingCapacity: true)
                    }
                }
            }
            return lines.filter { !$0.isEmpty }
        }
    }

    /// Returns the incomplete last line, if there is one, and empties the buffer.
    func flush() -> String? {
        state.withLock { state in
            let line = Self.text(state.pending)
            state.pending = Data()
            state.isDiscarding = false
            return line.isEmpty ? nil : line
        }
    }

    private static func text(_ data: Data) -> String {
        var line = String(decoding: data, as: UTF8.self)
        if line.hasSuffix("\r") { line.removeLast() }
        return line
    }

    /// Removes a UTF-8 sequence that a cut left incomplete at the end of `data`.
    private static func droppingIncompleteScalar(_ data: Data) -> Data {
        var end = data.endIndex
        var continuationBytes = 0
        while end > data.startIndex, continuationBytes < 3,
            data[data.index(before: end)] & 0xC0 == 0x80
        {
            end = data.index(before: end)
            continuationBytes += 1
        }
        guard end > data.startIndex else { return data }
        let lead = data[data.index(before: end)]
        let length: Int
        switch lead {
        case 0xF0...: length = 4
        case 0xE0...: length = 3
        case 0xC0...: length = 2
        default: length = 1
        }
        return length > continuationBytes + 1 ? data[..<data.index(before: end)] : data
    }
}

/// Lines of standard error that wait for delivery.
///
/// The queue holds at most ``maxLines`` lines.
/// When it is full, it drops the oldest lines and counts them.
/// After a drop, it keeps one place for the warning about the drop,
/// so a batch and its warning fit in ``maxLines`` log messages.
struct StandardErrorQueue: Sendable {
    /// The most lines that wait, including the warning about dropped lines.
    let maxLines: Int
    private(set) var lines: [String] = []
    /// The number of lines dropped since the last batch.
    private(set) var droppedLineCount = 0

    init(maxLines: Int) {
        precondition(maxLines > 1)
        self.maxLines = maxLines
    }

    mutating func append(_ newLines: [String]) {
        lines.append(contentsOf: newLines)
        var overflow = lines.count - maxLines
        if overflow > 0 || droppedLineCount > 0 {
            overflow = lines.count - (maxLines - 1)
        }
        if overflow > 0 {
            lines.removeFirst(overflow)
            droppedLineCount += overflow
        }
    }

    /// Removes and returns the waiting lines, or `nil` if nothing waits.
    mutating func takeBatch() -> StandardErrorReader.Batch? {
        guard !lines.isEmpty || droppedLineCount > 0 else { return nil }
        let batch = StandardErrorReader.Batch(lines: lines, droppedLineCount: droppedLineCount)
        lines = []
        droppedLineCount = 0
        return batch
    }
}

/// Reads a local server's standard error and delivers its lines in batches.
///
/// The reader takes data from the pipe as soon as it arrives,
/// so a server never blocks on a full pipe.
/// Lines wait in a ``StandardErrorQueue`` until the previous batch has been delivered.
///
/// The connection that starts a server owns its reader
/// and closes it when the connection ends.
/// A closed reader delivers nothing more,
/// even if a process that the server started keeps the pipe open.
final class StandardErrorReader: Sendable {
    /// Lines that the reader delivers together.
    struct Batch: Sendable, Equatable {
        var lines: [String]
        /// The number of lines dropped before these lines because the queue was full.
        var droppedLineCount: Int
    }

    /// The pipe to use as the server's standard error.
    ///
    /// Pass the pipe itself, not its write end, to `Process`,
    /// so that the process closes Companion's copy of the write end when it launches
    /// and the reader sees the end of the stream when the server exits.
    let pipe = Pipe()
    private let buffer: StandardErrorLineBuffer
    private let signals: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation

    private struct State {
        var queue: StandardErrorQueue
        var deliveryTask: Task<Void, Never>?
        var isClosed = false
        /// Whether the delivery task has delivered its last batch.
        var isDeliveryFinished = false
        var deliveryWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    }

    private let state: Mutex<State>

    /// Creates a reader.
    ///
    /// - Parameters:
    ///   - maxLineLength: The most bytes of one line that the reader keeps.
    ///   - maxPendingLines: The most lines that wait for delivery,
    ///     including the warning about dropped lines.
    init(maxLineLength: Int = 8192, maxPendingLines: Int = 500) {
        state = Mutex(State(queue: StandardErrorQueue(maxLines: maxPendingLines)))
        buffer = StandardErrorLineBuffer(maxLineLength: maxLineLength)
        (signals, signal) = AsyncStream.makeStream(
            of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    /// Whether the owner has closed the reader.
    var isClosed: Bool {
        state.withLock { $0.isClosed }
    }

    /// Starts reading the pipe and calls `deliver` with each batch, in order.
    ///
    /// The reader does not call `deliver` again until the previous call returns.
    func start(deliver: @escaping @Sendable (Batch) async -> Void) {
        pipe.fileHandleForReading.readabilityHandler = { [self] fileHandle in
            let data = fileHandle.availableData
            if data.isEmpty {
                fileHandle.readabilityHandler = nil
                enqueue(buffer.flush().map { [$0] } ?? [])
                signal.finish()
            } else {
                enqueue(buffer.append(data))
            }
        }

        let task = Task { [self] in
            for await _ in signals {
                if let batch = takeBatch() { await deliver(batch) }
            }
            if let batch = takeBatch() { await deliver(batch) }
            finishDelivery()
        }
        state.withLock { $0.deliveryTask = task }
    }

    /// Stops reading the pipe and delivering lines, and discards waiting lines.
    func close() {
        let task = state.withLock { state in
            state.isClosed = true
            state.queue = StandardErrorQueue(maxLines: state.queue.maxLines)
            return state.deliveryTask
        }
        pipe.fileHandleForReading.readabilityHandler = nil
        signal.finish()
        task?.cancel()
    }

    /// Waits up to `timeout` for the end of the stream
    /// and the delivery of the last lines, and then closes the reader.
    ///
    /// A connection that fails waits, so that the log can show why the server stopped.
    /// The wait ends at the deadline even if a delivery is still suspended,
    /// such as on a busy main actor.
    func close(afterWaitingUpTo timeout: Duration) async {
        if state.withLock({ $0.deliveryTask != nil }) {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await self.waitForDeliveryToFinish() }
                group.addTask { try? await Task.sleep(for: timeout) }
                await group.next()
                // Both children end when cancelled.
                group.cancelAll()
            }
        }
        close()
    }

    private func finishDelivery() {
        let waiters = state.withLock { state in
            state.isDeliveryFinished = true
            defer { state.deliveryWaiters = [:] }
            return Array(state.deliveryWaiters.values)
        }
        for waiter in waiters { waiter.resume() }
    }

    /// Returns when the delivery task has finished or the calling task is cancelled.
    private func waitForDeliveryToFinish() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let isDone = state.withLock { state in
                    if state.isDeliveryFinished || Task.isCancelled { return true }
                    state.deliveryWaiters[id] = continuation
                    return false
                }
                if isDone { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.deliveryWaiters.removeValue(forKey: id) }?.resume()
        }
    }

    private func enqueue(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        state.withLock { state in
            guard !state.isClosed else { return }
            state.queue.append(lines)
        }
        signal.yield()
    }

    private func takeBatch() -> Batch? {
        state.withLock { state in
            guard !state.isClosed else { return nil }
            return state.queue.takeBatch()
        }
    }
}

#if os(macOS)
    /// A running local server process and the pipes that connect to it.
    struct LocalServerProcess {
        let process: Process
        /// The pipe that Companion writes MCP messages to.
        let standardInput: Pipe
        /// The pipe that Companion reads MCP messages from.
        let standardOutput: Pipe

        /// Starts a local server through `/bin/sh -c`
        /// in the environment from ``ServerEnvironment/make(processEnvironment:home:serverEnvironment:)``.
        ///
        /// - Parameters:
        ///   - command: The command, which the shell interprets.
        ///   - arguments: Arguments that follow the command, separated by spaces.
        ///   - serverEnvironment: The server's own variables from its settings.
        ///   - standardError: The reader for the server's standard error,
        ///     or `nil` to discard it.
        ///   - processEnvironment: Companion's own environment.
        ///   - home: The home directory to use when `processEnvironment` has no valid `HOME`.
        static func launch(
            command: String,
            arguments: [String],
            serverEnvironment: [String: String]?,
            standardError: StandardErrorReader?,
            processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
            home: String = FileManager.default.homeDirectoryForCurrentUser.path
        ) throws -> LocalServerProcess {
            let process = Process()
            let standardInput = Pipe()
            let standardOutput = Pipe()

            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            let shellCommand =
                arguments.isEmpty ? command : "\(command) \(arguments.joined(separator: " "))"
            process.arguments = ["-c", shellCommand]
            process.environment = ServerEnvironment.make(
                processEnvironment: processEnvironment,
                home: home,
                serverEnvironment: serverEnvironment
            )
            process.currentDirectoryURL = URL(
                fileURLWithPath: FileManager.default.currentDirectoryPath)
            process.standardInput = standardInput
            process.standardOutput = standardOutput
            if let standardError {
                process.standardError = standardError.pipe
            } else {
                process.standardError = FileHandle.nullDevice
            }

            try process.run()
            return LocalServerProcess(
                process: process, standardInput: standardInput, standardOutput: standardOutput)
        }
    }
#endif
