import Foundation
import Synchronization
import Testing

@testable import Companion

@Suite("Server environment")
struct ServerEnvironmentTests {
    private let processEnvironment = [
        "HOME": "/Users/test",
        "USER": "test",
        "LANG": "en_US.UTF-8",
        "SSH_AUTH_SOCK": "/tmp/agent.sock",
        "https_proxy": "http://proxy.example:8080",
        "NODE_EXTRA_CA_CERTS": "/etc/ca.pem",
        "PATH": "/custom/session/bin:/usr/bin",
        "GITHUB_TOKEN": "ghp_secret",
        "OPENAI_API_KEY": "sk-secret",
    ]

    @Test func doesNotPassVariablesOutsideTheAllowlist() {
        let environment = ServerEnvironment.make(
            processEnvironment: processEnvironment, home: "/fallback", serverEnvironment: nil)
        #expect(environment["GITHUB_TOKEN"] == nil)
        #expect(environment["OPENAI_API_KEY"] == nil)
    }

    @Test func passesAllowlistedVariables() {
        let environment = ServerEnvironment.make(
            processEnvironment: processEnvironment, home: "/fallback", serverEnvironment: nil)
        #expect(environment["HOME"] == "/Users/test")
        #expect(environment["USER"] == "test")
        #expect(environment["LANG"] == "en_US.UTF-8")
        #expect(environment["SSH_AUTH_SOCK"] == "/tmp/agent.sock")
        #expect(environment["https_proxy"] == "http://proxy.example:8080")
        #expect(environment["NODE_EXTRA_CA_CERTS"] == "/etc/ca.pem")
        #expect(environment["TMPDIR"] == nil)
    }

    @Test func skipsExportedShellFunctions() {
        var processEnvironment = processEnvironment
        processEnvironment["SHELL"] = "() { :; }; echo injected"
        let environment = ServerEnvironment.make(
            processEnvironment: processEnvironment, home: "/fallback", serverEnvironment: nil)
        #expect(environment["SHELL"] == nil)
    }

    @Test func replacesPathWithSearchPathFromHome() throws {
        let environment = ServerEnvironment.make(
            processEnvironment: processEnvironment, home: "/fallback", serverEnvironment: nil)
        let path = try #require(environment["PATH"])
        let directories = path.split(separator: ":").map(String.init)
        #expect(!directories.contains("/custom/session/bin"))
        #expect(!directories.contains { $0.contains("postgresql") })
        #expect(directories.contains("/Users/test/.local/share/mise/shims"))
        #expect(directories.contains("/Users/test/.volta/bin"))
        #expect(directories.contains("/Users/test/.deno/bin"))
        #expect(directories.contains("/Users/test/.orbstack/bin"))
    }

    @Test func usesFallbackHomeWhenHomeIsUnset() throws {
        let environment = ServerEnvironment.make(
            processEnvironment: [:], home: "/fallback", serverEnvironment: nil)
        let path = try #require(environment["PATH"])
        #expect(path.contains("/fallback/.cargo/bin"))
        #expect(environment["HOME"] == nil)
    }

    @Test(arguments: ["", "relative/home", "/Users/te:st", "() { :; }"])
    func usesFallbackHomeWhenHomeIsInvalid(home: String) throws {
        let environment = ServerEnvironment.make(
            processEnvironment: ["HOME": home], home: "/fallback", serverEnvironment: nil)
        let directories = try #require(environment["PATH"]).split(separator: ":")
        #expect(directories.contains("/fallback/.local/bin"))
        #expect(directories.allSatisfy { $0.hasPrefix("/") })
        #expect(!directories.contains { $0.hasPrefix("/Users/te") })
    }

    @Test(arguments: ["", "relative/home", "/Users/te:st"])
    func omitsHomeDirectoriesWithoutAValidHome(fallback: String) throws {
        let environment = ServerEnvironment.make(
            processEnvironment: ["HOME": "relative"], home: fallback, serverEnvironment: nil)
        let directories = try #require(environment["PATH"]).split(separator: ":")
        #expect(directories.contains("/usr/bin"))
        #expect(directories.allSatisfy { $0.hasPrefix("/") && !$0.hasSuffix("/.local/bin") })
        #expect(!directories.contains { $0.hasPrefix("/Users/te") })
        #expect(directories.count == ServerEnvironment.searchPath(home: nil).split(separator: ":").count)
    }

    @Test func serverVariablesOverrideAndAdd() {
        let environment = ServerEnvironment.make(
            processEnvironment: processEnvironment,
            home: "/fallback",
            serverEnvironment: [
                "PATH": "/server/bin",
                "LANG": "C",
                "API_KEY": "server-value",
            ]
        )
        #expect(environment["PATH"] == "/server/bin")
        #expect(environment["LANG"] == "C")
        #expect(environment["API_KEY"] == "server-value")
    }
}

@Suite("Standard error line buffer")
struct StandardErrorLineBufferTests {
    @Test func joinsLinesAcrossChunks() {
        let buffer = StandardErrorLineBuffer()
        #expect(buffer.append(Data("Missing API_K".utf8)) == [])
        #expect(buffer.append(Data("EY\r\nstarting\n\npartial".utf8)) == ["Missing API_KEY", "starting"])
        #expect(buffer.flush() == "partial")
        #expect(buffer.flush() == nil)
    }

    @Test func cutsALongLineAndDiscardsTheRestUntilTheNextNewline() {
        let buffer = StandardErrorLineBuffer(maxLineLength: 16)
        let chunk = Data(repeating: UInt8(ascii: "x"), count: 64 * 1024)

        #expect(
            buffer.append(chunk)
                == [String(repeating: "x", count: 16) + StandardErrorLineBuffer.truncationMarker])
        for _ in 0..<16 {
            #expect(buffer.append(chunk) == [])
            #expect(buffer.bufferedByteCount == 0)
        }
        #expect(buffer.append(Data("end of long line\nnext\npartial".utf8)) == ["next"])
        #expect(buffer.bufferedByteCount == "partial".utf8.count)
        #expect(buffer.flush() == "partial")
    }

    @Test func keepsALineOfExactlyTheMaximumLength() {
        let buffer = StandardErrorLineBuffer(maxLineLength: 4)
        #expect(buffer.append(Data("ab".utf8)) == [])
        #expect(buffer.append(Data("cd".utf8)) == [])
        #expect(buffer.append(Data("\nefghi\n".utf8)) == [
            "abcd", "efgh" + StandardErrorLineBuffer.truncationMarker,
        ])
    }

    @Test func cutsALongLineAtACharacterBoundary() {
        let buffer = StandardErrorLineBuffer(maxLineLength: 5)
        #expect(
            buffer.append(Data("abcdé\n".utf8))
                == ["abcd" + StandardErrorLineBuffer.truncationMarker])
    }
}

@Suite("Standard error reader", .timeLimit(.minutes(1)))
struct StandardErrorReaderTests {
    @Test func drainsABurstOfShortLinesWhileDeliveryIsBlocked() async throws {
        let reader = StandardErrorReader(maxPendingLines: 100)
        let recorder = BatchRecorder()
        recorder.isBlocked = true
        reader.start(deliver: recorder.deliver)

        // 10,000 lines are larger than the pipe's buffer,
        // so the writes finish only if the reader keeps draining the pipe
        // while the first batch waits for delivery.
        let lineCount = 10_000
        let text = (0..<lineCount).map { "line \($0)\n" }.joined()
        try reader.pipe.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        try reader.pipe.fileHandleForWriting.close()

        try await waitUntil("the first batch arrives") { recorder.batches.count == 1 }
        recorder.isBlocked = false
        try await waitUntil("the last line arrives") {
            recorder.lines.last == "line \(lineCount - 1)"
        }

        let batches = recorder.batches
        #expect(batches.allSatisfy { $0.logMessages.count <= 100 })
        #expect(recorder.droppedLineCount > 0)
        #expect(recorder.lines.count + recorder.droppedLineCount == lineCount)
        #expect(recorder.lines == recorder.lines.sorted { lineNumber($0) < lineNumber($1) })
    }

    @Test func deliversTheLastLineWithoutANewlineAtTheEnd() async throws {
        let reader = StandardErrorReader()
        let recorder = BatchRecorder()
        reader.start(deliver: recorder.deliver)

        try reader.pipe.fileHandleForWriting.write(contentsOf: Data("first\nsecond".utf8))
        try reader.pipe.fileHandleForWriting.close()

        try await waitUntil("both lines arrive") { recorder.lines == ["first", "second"] }
    }

    #if os(macOS)
        @Test func seesTheEndOfStandardErrorWhenAProcessExits() async throws {
            let reader = StandardErrorReader()
            let recorder = BatchRecorder()
            reader.start(deliver: recorder.deliver)

            // The second line has no newline, so it arrives only at the end of the stream,
            // which needs the process to close Companion's copy of the write end.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "printf 'first\\nsecond' >&2"]
            process.environment = [:]
            process.standardError = reader.pipe
            try process.run()

            try await waitUntil("both lines arrive") { recorder.lines == ["first", "second"] }
        }
    #endif

    @Test func restartDropsOutputFromTheEarlierConnection() async throws {
        // Both readers deliver to one recorder, as both connections
        // of a restarted server deliver to one server log.
        let log = BatchRecorder()
        let oldReader = StandardErrorReader()
        oldReader.start(deliver: log.deliver)
        let oldWriter = oldReader.pipe.fileHandleForWriting
        try oldWriter.write(contentsOf: Data("old early\n".utf8))
        try await waitUntil("the old connection's line arrives") { log.lines == ["old early"] }

        // Teardown closes the old reader, but a process that the old server
        // started still holds the write end and keeps writing.
        oldReader.close()
        let newReader = StandardErrorReader()
        defer { newReader.close() }
        newReader.start(deliver: log.deliver)
        try oldWriter.write(contentsOf: Data("old late\n".utf8))
        try newReader.pipe.fileHandleForWriting.write(contentsOf: Data("new\n".utf8))

        try await waitUntil("the new connection's line arrives") { log.lines.contains("new") }
        try await Task.sleep(for: .milliseconds(200))
        try oldWriter.write(contentsOf: Data("old later\n".utf8))
        try await Task.sleep(for: .milliseconds(200))
        #expect(log.lines == ["old early", "new"])
        #expect(oldReader.isClosed)
        #expect(!newReader.isClosed)
        try oldWriter.close()
    }

    @Test func closingAfterAWaitDeliversTheLastLines() async throws {
        let reader = StandardErrorReader()
        let recorder = BatchRecorder()
        reader.start(deliver: recorder.deliver)

        try reader.pipe.fileHandleForWriting.write(contentsOf: Data("Missing API_KEY\nexit".utf8))
        try reader.pipe.fileHandleForWriting.close()
        await reader.close(afterWaitingUpTo: .seconds(5))

        #expect(recorder.lines == ["Missing API_KEY", "exit"])
        #expect(reader.isClosed)
    }

    @Test func closingAfterAWaitReturnsWhileADeliveryStaysSuspended() async throws {
        let reader = StandardErrorReader()
        let recorder = BatchRecorder()
        recorder.isBlocked = true
        reader.start(deliver: recorder.deliver)
        try reader.pipe.fileHandleForWriting.write(contentsOf: Data("waiting\n".utf8))
        try reader.pipe.fileHandleForWriting.close()
        try await waitUntil("the delivery starts") { recorder.batches.count == 1 }

        let hasReturned = Flag()
        let closing = Task {
            await reader.close(afterWaitingUpTo: .milliseconds(200))
            hasReturned.set()
        }
        try await waitUntil("the close returns", timeout: .seconds(3)) { hasReturned.isSet }
        #expect(reader.isClosed)

        recorder.isBlocked = false
        await closing.value
    }

    @Test func closingAfterAWaitStopsWhenTheWriteEndStaysOpen() async throws {
        let reader = StandardErrorReader()
        let recorder = BatchRecorder()
        reader.start(deliver: recorder.deliver)
        let writer = reader.pipe.fileHandleForWriting
        try writer.write(contentsOf: Data("starting\n".utf8))

        let clock = ContinuousClock()
        let start = clock.now
        await reader.close(afterWaitingUpTo: .milliseconds(300))
        #expect(clock.now - start < .seconds(5))

        try writer.write(contentsOf: Data("still running\n".utf8))
        try await Task.sleep(for: .milliseconds(200))
        #expect(recorder.lines == ["starting"])
        try writer.close()
    }

    private func lineNumber(_ line: String) -> Int {
        Int(line.dropFirst("line ".count)) ?? -1
    }
}

#if os(macOS)
    @Suite("Local server launch", .timeLimit(.minutes(1)))
    struct LocalServerProcessTests {
        /// A server launch must replace Companion's environment.
        /// The test sets a variable in Companion's own environment;
        /// a launch that inherits that environment passes the variable to the server.
        @Test func launchesInTheLimitedEnvironmentAndReadsStandardError() async throws {
            let name = "COMPANION_TEST_PARENT_VARIABLE"
            setenv(name, "inherited from Companion", 1)
            defer { unsetenv(name) }

            let reader = StandardErrorReader()
            let recorder = BatchRecorder()
            reader.start(deliver: recorder.deliver)

            let launched = try LocalServerProcess.launch(
                command: "printf '%s\\n%s\\n' \"${\(name)-unset}\" \"$SERVER_VARIABLE\" >&2",
                arguments: [],
                serverEnvironment: ["SERVER_VARIABLE": "from the server settings"],
                standardError: reader
            )

            try await waitUntil("both lines arrive") { recorder.lines.count == 2 }
            #expect(recorder.lines == ["unset", "from the server settings"])
            try await waitUntil("the process exits") { !launched.process.isRunning }
            #expect(launched.process.terminationStatus == 0)
        }
    }
#endif

#if os(macOS)
    @Suite("Local server connection", .timeLimit(.minutes(1)))
    struct LocalServerConnectionTests {
        /// The server writes to its standard error and never answers the MCP handshake,
        /// so the handshake stays pending after its task is cancelled.
        @Test func cancelStopsAPendingHandshakeAndItsStandardError() async throws {
            let connections = MCPServerConnections()
            let lines = LineRecorder()
            await connections.setEventHandler { event in
                if case .standardError(_, _, let messages) = event {
                    lines.append(messages.map(\.text))
                }
            }
            let server = Companion.Server(
                name: "Silent",
                configuration: .init(
                    stdio: "while :; do echo waiting >&2; sleep 0.05; done"))
            let attemptID = UUID()

            let hasReturned = Flag()
            let connecting = Task {
                defer { hasReturned.set() }
                return try await connections.connect(server, attemptID: attemptID)
            }
            try await waitUntil("the server writes to its standard error") { lines.count > 0 }
            connecting.cancel()
            await connections.cancelConnection(attemptID: attemptID)

            try await waitUntil("the connect call returns", timeout: .seconds(5)) {
                hasReturned.isSet
            }
            await #expect(throws: CancellationError.self) { try await connecting.value }

            let count = lines.count
            try await Task.sleep(for: .milliseconds(300))
            #expect(lines.count == count)
        }
    }
#endif

/// Records lines of standard error from server events.
final class LineRecorder: Sendable {
    private let lines = Mutex<[String]>([])

    var count: Int { lines.withLock { $0.count } }

    func append(_ newLines: [String]) { lines.withLock { $0.append(contentsOf: newLines) } }
}

/// Records the batches that a standard error reader delivers,
/// and can hold a delivery to act as a busy interface.
/// A held delivery ignores cancellation, as a wait for the main actor does.
final class BatchRecorder: Sendable {
    private struct State {
        var batches: [StandardErrorReader.Batch] = []
        var isBlocked = false
        var heldDeliveries: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    var batches: [StandardErrorReader.Batch] {
        state.withLock { $0.batches }
    }

    var lines: [String] {
        batches.flatMap(\.lines)
    }

    var droppedLineCount: Int {
        batches.reduce(0) { $0 + $1.droppedLineCount }
    }

    var isBlocked: Bool {
        get { state.withLock { $0.isBlocked } }
        set {
            let held = state.withLock { state in
                state.isBlocked = newValue
                defer { if !newValue { state.heldDeliveries = [] } }
                return newValue ? [] : state.heldDeliveries
            }
            for delivery in held { delivery.resume() }
        }
    }

    @Sendable func deliver(_ batch: StandardErrorReader.Batch) async {
        await withCheckedContinuation { continuation in
            let isHeld = state.withLock { state in
                state.batches.append(batch)
                if state.isBlocked { state.heldDeliveries.append(continuation) }
                return state.isBlocked
            }
            if !isHeld { continuation.resume() }
        }
    }
}

/// A flag that one task sets and another reads.
final class Flag: Sendable {
    private let value = Mutex(false)

    var isSet: Bool { value.withLock { $0 } }

    func set() { value.withLock { $0 = true } }
}

func waitUntil(
    _ description: String,
    timeout: Duration = .seconds(10),
    condition: () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline {
            Issue.record("Timed out waiting until \(description)")
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}
