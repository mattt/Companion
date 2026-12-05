import Foundation
import MCP
import Testing

@testable import Companion

// MARK: - Fakes

actor FakeServerConnection: ServerConnecting {
    var result: ServerConnectionResult
    var connectError: (any Error)?
    var connectDelay: Duration = .zero
    var tools: [MCP.Tool]
    var completionValues: [String] = ["alpha", "alpine"]
    /// Lines that the fake reports as standard error while it connects.
    var startupStandardError: [String] = []

    private(set) var connectCalls: [String] = []
    private(set) var connectAttemptIDs: [UUID] = []
    private(set) var connectConfigurations: [Companion.Server.Configuration] = []
    private(set) var cancelledAttemptIDs: [UUID] = []
    /// Whether a handshake waits until the test completes it.
    /// A held handshake ignores task cancellation, as the MCP SDK's handshake does.
    var holdsHandshakes = false
    /// Whether `cancelConnection` ends a held handshake, as the live connection does.
    var cancelEndsHandshake = true
    private var heldHandshakes: [UUID: CheckedContinuation<ServerConnectionResult, any Error>] =
        [:]
    var heldAttemptIDs: Set<UUID> { Set(heldHandshakes.keys) }
    private(set) var disconnectCalls: [String] = []
    private(set) var testCalls: [(server: Companion.Server, settings: ServerConnectionSettings)] = []
    private(set) var cancelledTest = false
    private(set) var pingCalls: [String] = []
    private(set) var loggingLevels: [MCP.LogLevel] = []
    private(set) var subscribedURIs: [String] = []
    private(set) var unsubscribedURIs: [String] = []
    private(set) var rootsChangedCalls: [String] = []

    private var eventHandler: (@Sendable (ServerEvent) async -> Void)?

    var hasEventHandler: Bool { eventHandler != nil }

    func setEventHandler(_ handler: (@Sendable (ServerEvent) async -> Void)?) async {
        eventHandler = handler
    }

    func emit(_ event: ServerEvent) async {
        await eventHandler?(event)
    }

    init(result: ServerConnectionResult = .stub) {
        self.result = result
        self.tools = result.tools
    }

    func setConnectDelay(_ delay: Duration) { connectDelay = delay }
    func setConnectError(_ error: (any Error)?) { connectError = error }
    func setTools(_ tools: [MCP.Tool]) { self.tools = tools }
    func setStartupStandardError(_ lines: [String]) { startupStandardError = lines }
    func setHoldsHandshakes(_ holds: Bool, cancelEndsHandshake: Bool = true) {
        holdsHandshakes = holds
        self.cancelEndsHandshake = cancelEndsHandshake
    }

    /// Completes a held handshake with the stub result.
    func completeHandshake(attemptID: UUID) {
        heldHandshakes.removeValue(forKey: attemptID)?.resume(returning: result)
    }

    func cancelConnection(attemptID: UUID) async {
        cancelledAttemptIDs.append(attemptID)
        if cancelEndsHandshake {
            heldHandshakes.removeValue(forKey: attemptID)?.resume(throwing: CancellationError())
        }
    }

    func connect(_ server: Companion.Server, attemptID: UUID) async throws
        -> ServerConnectionResult
    {
        connectCalls.append(server.id)
        connectAttemptIDs.append(attemptID)
        connectConfigurations.append(server.configuration)
        if !startupStandardError.isEmpty {
            let batch = StandardErrorReader.Batch(lines: startupStandardError, droppedLineCount: 0)
            await emit(
                .standardError(
                    serverID: server.id, attemptID: attemptID, messages: batch.logMessages))
        }
        if holdsHandshakes {
            return try await withCheckedThrowingContinuation { continuation in
                heldHandshakes[attemptID] = continuation
            }
        }
        if connectDelay > .zero {
            try await Task.sleep(for: connectDelay)
        }
        if let connectError {
            throw connectError
        }
        return result
    }

    func disconnect(serverID: String) async {
        disconnectCalls.append(serverID)
    }

    func testConnection(_ server: Companion.Server, settings: ServerConnectionSettings) async throws {
        testCalls.append((server, settings))
        do {
            try await Task.sleep(for: connectDelay)
        } catch is CancellationError {
            cancelledTest = true
            throw CancellationError()
        }
        if let connectError {
            throw connectError
        }
    }

    func listTools(serverID: String) async throws -> [MCP.Tool] { tools }
    func listPrompts(serverID: String) async throws -> [MCP.Prompt] { result.prompts }
    func listResources(serverID: String) async throws -> [MCP.Resource] { result.resources }
    func listResourceTemplates(serverID: String) async throws -> [MCP.Resource.Template] {
        result.resourceTemplates
    }

    func ping(serverID: String) async throws {
        pingCalls.append(serverID)
    }

    func callTool(
        serverID: String, name: String, arguments: [String: Value],
        progressHandler: (@Sendable (ToolProgress) -> Void)?
    ) async throws -> MCP.CallTool.Result {
        progressHandler?(ToolProgress(progress: 1, total: 2, message: "Halfway"))
        return MCP.CallTool.Result(
            content: [.text(text: "ok", annotations: nil, _meta: nil)],
            structuredContent: .object(["answer": .int(42)]),
            isError: false)
    }

    func setLoggingLevel(serverID: String, level: MCP.LogLevel) async throws {
        loggingLevels.append(level)
    }

    func completePromptArgument(
        serverID: String, promptName: String, argumentName: String,
        argumentValue: String, context: [String: String]?
    ) async throws -> MCP.Complete.Result.Completion {
        MCP.Complete.Result.Completion(values: completionValues)
    }

    func completeResourceArgument(
        serverID: String, resourceURI: String, argumentName: String,
        argumentValue: String, context: [String: String]?
    ) async throws -> MCP.Complete.Result.Completion {
        MCP.Complete.Result.Completion(values: completionValues)
    }

    func subscribeToResource(serverID: String, uri: String) async throws {
        subscribedURIs.append(uri)
    }

    func unsubscribeFromResource(serverID: String, uri: String) async throws {
        unsubscribedURIs.append(uri)
    }

    func notifyRootsChanged(serverID: String) async {
        rootsChangedCalls.append(serverID)
    }

    func getPrompt(serverID: String, name: String, arguments: [String: String]) async throws
        -> MCP.GetPrompt.Result
    {
        MCP.GetPrompt.Result(description: "desc", messages: [])
    }

    func readResource(serverID: String, uri: String) async throws -> MCP.ReadResource.Result {
        MCP.ReadResource.Result(contents: [])
    }
}

extension ServerConnectionResult {
    static var stub: ServerConnectionResult {
        ServerConnectionResult(
            serverInfo: MCP.Server.Info(name: "Fake", version: "1.0"),
            protocolVersion: "2025-03-26",
            capabilities: MCP.Server.Capabilities(
                prompts: .init(), resources: .init(), tools: .init()),
            instructions: nil,
            tools: [Tool(name: "echo", description: "Echo", inputSchema: .object([:]))],
            prompts: [],
            resources: [],
            resourceTemplates: []
        )
    }
}

final class InMemoryConfigStore: ServerConfigStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ConfigFile
    private(set) var savedConfigs: [ConfigFile] = []

    init(stored: ConfigFile = .empty) {
        self.stored = stored
    }

    func load() throws -> ConfigFile {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func save(_ config: ConfigFile) throws {
        lock.lock()
        defer { lock.unlock() }
        stored = config
        savedConfigs.append(config)
    }
}

private final class InMemoryServerSettings: ServerSettingsStoring {
    var values: [String: ServerSidecarSettings] = [:]

    func settings(forServerNamed name: String) -> ServerSidecarSettings {
        values[name] ?? ServerSidecarSettings()
    }

    func save(_ settings: ServerSidecarSettings, forServerNamed name: String) {
        values[name] = settings
    }

    func removeSettings(forServerNamed name: String) {
        values.removeValue(forKey: name)
    }

    func rename(from oldName: String, to newName: String) {
        if let settings = values.removeValue(forKey: oldName) { values[newName] = settings }
    }
}

private final class InMemoryServerSecrets: ServerSecretStoring {
    var values: [String: String] = [:]

    func string(for account: String) -> String? { values[account] }
    func setString(_ value: String?, for account: String) { values[account] = value }
    func delete(account: String) { values.removeValue(forKey: account) }

    func rename(from oldAccount: String, to newAccount: String) {
        if let value = values.removeValue(forKey: oldAccount) { values[newAccount] = value }
    }
}

// MARK: - Helpers

@MainActor
private func eventually(
    _ description: String,
    timeout: Duration = .seconds(5),
    condition: @MainActor () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline {
            Issue.record("Timed out waiting for: \(description)")
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

private func eventuallyAsync(
    _ description: String,
    timeout: Duration = .seconds(5),
    condition: @Sendable () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !(await condition()) {
        if ContinuousClock.now > deadline {
            Issue.record("Timed out waiting for: \(description)")
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

// MARK: - Tests

@MainActor
struct ServerStoreTests {
    private func makeStore(
        connection: FakeServerConnection = FakeServerConnection(),
        configStore: InMemoryConfigStore = InMemoryConfigStore(),
        settings: InMemoryServerSettings = InMemoryServerSettings(),
        secrets: InMemoryServerSecrets = InMemoryServerSecrets()
    ) -> ServerStore {
        ServerStore(
            connection: connection, configStore: configStore,
            settingsStore: settings, keychain: secrets)
    }

    @Test func loadsServersFromConfigStore() {
        let config = ConfigFile(servers: [
            Server(name: "Saved", configuration: .init(stdio: "node"))
        ])
        let store = makeStore(configStore: InMemoryConfigStore(stored: config))

        #expect(store.servers.map(\.name) == ["Saved"])
        #expect(store.servers.first?.status == .disconnected)
    }

    @Test func addServerPersistsSelectsAndConnects() async throws {
        let configStore = InMemoryConfigStore()
        let store = makeStore(configStore: configStore)

        store.addServer(name: "Echo", configuration: .init(stdio: "echo-server"))
        let server = try #require(store.servers.first)

        #expect(store.selection == .server(server))
        #expect(configStore.savedConfigs.last?.servers.map(\.name) == ["Echo"])

        try await eventually("server connects") {
            store.server(id: server.id)?.status == .connected
        }

        let connected = try #require(store.server(id: server.id))
        #expect(connected.availableTools.map(\.name) == ["echo"])
        #expect(connected.serverInfo?.name == "Fake")
        #expect(connected.isConnecting == false)
    }

    @Test func duplicateNamesPreserveBothSavedEntries() throws {
        let original = ConfigFile(entries: ["One": .init(stdio: "one"), "Two": .init(stdio: "two")])
        let config = InMemoryConfigStore(stored: original)
        let settings = InMemoryServerSettings()
        let secrets = InMemoryServerSecrets()
        let store = makeStore(configStore: config, settings: settings, secrets: secrets)
        let one = try #require(store.servers.first { $0.name == "One" })
        let draft = ServerConnectionSettings(
            sidecar: .init(useOAuth: true), bearerToken: "fixture", oauthClientSecret: "fixture")

        store.addServer(name: "Two", configuration: .init(stdio: "new"), settings: draft)
        store.updateServer(id: one.id, name: "Two", configuration: .init(stdio: "new"), settings: draft)

        #expect(store.servers.map(\.name) == ["One", "Two"])
        #expect(config.savedConfigs.isEmpty)
        #expect(settings.values.isEmpty)
        #expect(secrets.values.isEmpty)
        #expect(store.selection == nil)

        store.updateServer(id: one.id, name: "One", configuration: .init(stdio: "edited"))
        let saved = try #require(config.savedConfigs.last)
        let decoded = try JSONDecoder().decode(ConfigFile.self, from: JSONEncoder().encode(saved))
        #expect(decoded.entries == ["One": .init(stdio: "edited"), "Two": .init(stdio: "two")])

        store.updateServer(id: one.id, name: "Three", configuration: .init(stdio: "edited"))
        #expect(try config.load().entries == ["Three": .init(stdio: "edited"), "Two": .init(stdio: "two")])
    }

    @Test func reusingARenamedServersOldNameKeepsBothEntriesEditable() throws {
        let transport = Server.Configuration(stdio: "fixture")
        let config = InMemoryConfigStore(stored: ConfigFile(entries: ["First": transport]))
        let store = makeStore(configStore: config)
        let original = try #require(store.servers.first)
        store.updateServer(id: original.id, name: "Second", configuration: transport)
        store.addServer(name: "First", configuration: transport)
        let added = try #require(store.servers.first { $0.name == "First" })

        #expect(added.id != original.id)
        store.updateServer(id: original.id, name: "First", configuration: transport)
        store.updateServer(id: added.id, name: "First", configuration: .init(stdio: "edited"))
        #expect(try config.load().entries == ["First": .init(stdio: "edited"), "Second": transport])
    }

    @Test(arguments: [false, true])
    func discardingTestConnectionPreservesActiveServer(cancelDuringTest: Bool) async throws {
        let connection = FakeServerConnection()
        let config = InMemoryConfigStore()
        let settings = InMemoryServerSettings()
        let secrets = InMemoryServerSecrets()
        let store = makeStore(
            connection: connection, configStore: config, settings: settings, secrets: secrets)
        let saved = ServerConnectionSettings(
            sidecar: .init(oauthClientID: "saved-id"), bearerToken: "saved-token",
            oauthClientSecret: "saved-secret")
        let transport = Server.Configuration(http: "https://fixture.invalid")
        store.addServer(name: "Fixture", configuration: transport, settings: saved)
        let server = try #require(store.servers.first)
        try await eventually("saved server connects") {
            store.server(id: server.id)?.status == .connected
        }
        let savedSettings = settings.values
        let savedSecrets = secrets.values

        let draft = ServerConnectionSettings(
            sidecar: .init(roots: [.init(uri: "file:///fixture")], useOAuth: true, oauthClientID: "draft-id"),
            bearerToken: "draft-token", oauthClientSecret: "draft-secret")
        let model = ConnectionTestModel()
        if cancelDuringTest { await connection.setConnectDelay(.seconds(60)) }
        let draftTransport = cancelDuringTest ? transport : .init(http: "https://draft.invalid")
        model.test(name: server.name, configuration: draftTransport, settings: draft, using: store)
        try await eventuallyAsync("draft reaches the connection") {
            await connection.testCalls.count == 1
        }
        if cancelDuringTest {
            model.cancel()
            try await eventuallyAsync("draft connection cancelled") { await connection.cancelledTest }
        } else {
            try await eventually("draft connection succeeds") { model.hasSucceeded }
        }
        model.reset()

        let call = try #require(await connection.testCalls.first)
        #expect(call.server.id != server.id)
        #expect(call.server.configuration == draftTransport)
        #expect(call.settings == draft)
        #expect(settings.values == savedSettings)
        #expect(secrets.values == savedSecrets)
        #expect(config.savedConfigs.count == 1)
        #expect(try config.load().entries == [server.name: transport])
        #expect(await connection.connectCalls == [server.id])
        #expect(await connection.disconnectCalls.isEmpty)
        #expect(await connection.rootsChangedCalls.isEmpty)
        #expect(store.server(id: server.id)?.status == .connected)
    }

    @Test func connectFailureSetsErrorStatus() async throws {
        let connection = FakeServerConnection()
        await connection.setConnectError(
            NSError(
                domain: "Fake", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "boom"]))
        let store = makeStore(connection: connection)

        store.addServer(name: "Bad", configuration: .init(stdio: "nope"))
        let server = try #require(store.servers.first)

        try await eventually("server reports error") {
            store.server(id: server.id)?.errorMessage == "boom"
        }

        let failed = try #require(store.server(id: server.id))
        #expect(failed.status == .error("boom"))
        #expect(failed.isConnecting == false)
    }

    @Test func connectFailureKeepsStandardErrorInTheLog() async throws {
        let connection = FakeServerConnection()
        await connection.setStartupStandardError(["Missing API_KEY"])
        await connection.setConnectError(
            NSError(
                domain: "Fake", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "boom"]))
        let store = makeStore(connection: connection)
        try await eventuallyAsync("event handler registered") {
            await connection.hasEventHandler
        }

        store.addServer(name: "Bad", configuration: .init(stdio: "nope"))
        let server = try #require(store.servers.first)
        try await eventually("server reports error") {
            store.server(id: server.id)?.errorMessage == "boom"
        }

        let failed = try #require(store.server(id: server.id))
        #expect(failed.logMessages.map(\.text) == ["Missing API_KEY"])
        #expect(failed.logMessages.first?.logger == "stderr")
        #expect(failed.showsLog)
        #expect(!failed.acceptsLogLevel)
    }

    @Test func logLevelNeedsAConnectedServerWithMCPLogging() {
        var server = Companion.Server(name: "Log", configuration: .init(stdio: "log-server"))
        #expect(!server.showsLog)

        server.logMessages = [
            ServerLogMessage(level: .info, logger: "stderr", data: .string("starting"))
        ]
        server.status = .connected
        #expect(server.showsLog)
        #expect(!server.acceptsLogLevel)

        server.capabilities = MCP.Server.Capabilities(logging: .init())
        #expect(server.acceptsLogLevel)

        server.status = .disconnected
        #expect(!server.acceptsLogLevel)
    }

    @Test func cancellingOneConnectDoesNotCancelAnother() async throws {
        let connection = FakeServerConnection()
        await connection.setConnectDelay(.seconds(1))
        let store = makeStore(connection: connection)

        store.addServer(name: "First", configuration: .init(stdio: "one"))
        store.addServer(name: "Second", configuration: .init(stdio: "two"))
        let first = try #require(store.servers.first { $0.name == "First" })
        let second = try #require(store.servers.first { $0.name == "Second" })

        store.cancelConnect(serverID: first.id)

        try await eventually("first server is disconnected") {
            let s = store.server(id: first.id)
            return s?.status == .disconnected && s?.isConnecting == false
        }
        try await eventually("second server still connects") {
            store.server(id: second.id)?.status == .connected
        }
    }

    @Test func disconnectClearsRuntimeData() async throws {
        let store = makeStore()

        store.addServer(name: "Echo", configuration: .init(stdio: "echo-server"))
        let server = try #require(store.servers.first)
        try await eventually("server connects") {
            store.server(id: server.id)?.status == .connected
        }

        store.disconnect(serverID: server.id)

        let disconnected = try #require(store.server(id: server.id))
        #expect(disconnected.status == .disconnected)
        #expect(disconnected.availableTools.isEmpty)
    }

    @Test func removeServerPersistsAndClearsSelection() async throws {
        let configStore = InMemoryConfigStore()
        let store = makeStore(configStore: configStore)

        store.addServer(name: "Echo", configuration: .init(stdio: "echo-server"))
        let server = try #require(store.servers.first)

        store.removeServer(id: server.id)

        #expect(store.servers.isEmpty)
        #expect(store.selection == nil)
        #expect(configStore.savedConfigs.last?.entries.isEmpty == true)
    }

    @Test func refreshReplacesToolList() async throws {
        let connection = FakeServerConnection()
        let store = makeStore(connection: connection)

        store.addServer(name: "Echo", configuration: .init(stdio: "echo-server"))
        let server = try #require(store.servers.first)
        try await eventually("server connects") {
            store.server(id: server.id)?.status == .connected
        }

        await connection.setTools([
            Tool(name: "shout", description: "Shout", inputSchema: .object([:]))
        ])
        store.refresh(serverID: server.id)

        try await eventually("tool list refreshes") {
            store.server(id: server.id)?.availableTools.map(\.name) == ["shout"]
        }
        #expect(store.server(id: server.id)?.isLoadingData == false)
    }

    @Test func updateWithChangedConfigurationReconnects() async throws {
        let connection = FakeServerConnection()
        let store = makeStore(connection: connection)

        store.addServer(name: "Echo", configuration: .init(stdio: "old"))
        let server = try #require(store.servers.first)
        try await eventually("server connects") {
            store.server(id: server.id)?.status == .connected
        }

        store.updateServer(
            id: server.id, name: "Echo", configuration: .init(stdio: "new"))

        let serverID = server.id
        try await eventuallyAsync("server disconnects and reconnects") {
            let disconnects = await connection.disconnectCalls
            let connects = await connection.connectCalls
            return disconnects == [serverID] && connects == [serverID, serverID]
        }
        try await eventually("server is connected with new configuration") {
            let s = store.server(id: server.id)
            return s?.status == .connected && s?.configuration.command == "new"
        }
    }

    // MARK: - Server events

    private func connectedStore(
        connection: FakeServerConnection
    ) async throws -> (store: ServerStore, serverID: String) {
        let store = makeStore(connection: connection)
        store.addServer(name: "Echo", configuration: .init(stdio: "echo-server"))
        let server = try #require(store.servers.first)
        try await eventually("server connects") {
            store.server(id: server.id)?.status == .connected
        }
        try await eventuallyAsync("event handler registered") {
            await connection.hasEventHandler
        }
        return (store, server.id)
    }

    @Test func toolsListChangedEventRefreshesTools() async throws {
        let connection = FakeServerConnection()
        let (store, serverID) = try await connectedStore(connection: connection)

        await connection.setTools([
            Tool(name: "shout", description: "Shout", inputSchema: .object([:]))
        ])
        await connection.emit(.toolsListChanged(serverID: serverID))

        try await eventually("tool list refreshes from event") {
            store.server(id: serverID)?.availableTools.map(\.name) == ["shout"]
        }
    }

    @Test func logMessageEventAppendsToServerLog() async throws {
        let connection = FakeServerConnection()
        let (store, serverID) = try await connectedStore(connection: connection)

        await connection.emit(
            .logMessage(
                serverID: serverID,
                message: ServerLogMessage(
                    level: .warning, logger: "test", data: .string("careful"))))

        try await eventually("log message appears") {
            store.server(id: serverID)?.logMessages.count == 1
        }
        let message = try #require(store.server(id: serverID)?.logMessages.first)
        #expect(message.level == .warning)
        #expect(message.text == "careful")
    }

    @Test func logKeepsTheWarningAboutDroppedStandardError() async throws {
        let connection = FakeServerConnection()
        let (store, serverID) = try await connectedStore(connection: connection)
        let limit = ServerStore.maxLogMessages

        // Ten lines are delivered, and then 2,000 lines arrive at once,
        // more than the queue holds.
        var queue = StandardErrorQueue(maxLines: limit)
        queue.append((0..<10).map { "early \($0)" })
        let firstBatch = queue.takeBatch()
        let first = try #require(firstBatch)
        queue.append((0..<2_000).map { "line \($0)" })
        let overflowBatch = queue.takeBatch()
        let overflow = try #require(overflowBatch)
        #expect(overflow.logMessages.count == limit)
        #expect(overflow.lines.count + overflow.droppedLineCount == 2_000)

        let attemptID = try #require(await connection.connectAttemptIDs.last)
        for batch in [first, overflow] {
            await connection.emit(
                .standardError(
                    serverID: serverID, attemptID: attemptID, messages: batch.logMessages))
        }

        let log = try #require(store.server(id: serverID)?.logMessages)
        #expect(log.count == limit)
        #expect(log.first?.logger == "Companion")
        #expect(log.first?.level == .warning)
        #expect(log.first?.text.hasPrefix("Skipped \(overflow.droppedLineCount) lines") == true)
        #expect(log.dropFirst().first?.text == "line \(overflow.droppedLineCount)")
        #expect(log.last?.text == "line 1999")
    }

    @Test func replacementDuringAPendingHandshakeDropsTheOldStandardError() async throws {
        let connection = FakeServerConnection()
        await connection.setConnectDelay(.seconds(30))
        let store = makeStore(connection: connection)
        try await eventuallyAsync("event handler registered") {
            await connection.hasEventHandler
        }

        store.addServer(name: "Slow", configuration: .init(stdio: "slow-server"))
        let oldServer = try #require(store.servers.first)
        try await eventuallyAsync("the first attempt starts") {
            await connection.connectAttemptIDs.count == 1
        }

        // The old handshake is still pending when the server is removed and added again.
        store.removeServer(id: oldServer.id)
        store.addServer(name: "Slow", configuration: .init(stdio: "slow-server"))
        let newServer = try #require(store.servers.first)
        #expect(newServer.id == oldServer.id)
        try await eventuallyAsync("the second attempt starts") {
            await connection.connectAttemptIDs.count == 2
        }
        let attempts = await connection.connectAttemptIDs

        await connection.emit(
            .standardError(
                serverID: newServer.id, attemptID: attempts[0], messages: stderr("old")))
        await connection.emit(
            .standardError(
                serverID: newServer.id, attemptID: attempts[1], messages: stderr("new")))

        #expect(store.server(id: newServer.id)?.logMessages.map(\.text) == ["new"])
        store.disconnect(serverID: newServer.id)
    }

    @Test func cancelEndsAHandshakeThatIgnoresCancellation() async throws {
        let connection = FakeServerConnection()
        await connection.setHoldsHandshakes(true)
        let store = makeStore(connection: connection)
        try await eventuallyAsync("event handler registered") {
            await connection.hasEventHandler
        }

        store.addServer(name: "Slow", configuration: .init(stdio: "slow-server"))
        let serverID = try #require(store.servers.first).id
        try await eventuallyAsync("the handshake starts") {
            await connection.heldAttemptIDs.count == 1
        }
        let attempt = try #require(await connection.connectAttemptIDs.first)

        store.cancelConnect(serverID: serverID)
        try await eventuallyAsync("the connection ends the attempt") {
            await connection.cancelledAttemptIDs == [attempt]
        }
        try await eventually("the server is disconnected") {
            let server = store.server(id: serverID)
            return server?.status == .disconnected && server?.isConnecting == false
        }

        // A line that the server writes after the cancel does not reach the log.
        await connection.emit(
            .standardError(serverID: serverID, attemptID: attempt, messages: stderr("late")))
        #expect(store.server(id: serverID)?.logMessages.isEmpty == true)

        // The server can connect again.
        store.connect(serverID: serverID)
        try await eventuallyAsync("a new handshake starts") {
            await connection.heldAttemptIDs.count == 1
        }
        let newAttempt = try #require(await connection.connectAttemptIDs.last)
        #expect(newAttempt != attempt)
        await connection.completeHandshake(attemptID: newAttempt)
        try await eventually("the server connects") {
            store.server(id: serverID)?.status == .connected
        }
    }

    @Test func editsDuringStartupKeepTheLatestConnection() async throws {
        let connection = FakeServerConnection()
        // Each handshake ends only when the test completes it,
        // so a superseded handshake can still succeed late.
        await connection.setHoldsHandshakes(true, cancelEndsHandshake: false)
        let store = makeStore(connection: connection)
        try await eventuallyAsync("event handler registered") {
            await connection.hasEventHandler
        }

        store.addServer(name: "Slow", configuration: .init(stdio: "first"))
        let serverID = try #require(store.servers.first).id
        try await eventuallyAsync("the first handshake starts") {
            await connection.connectAttemptIDs.count == 1
        }
        store.updateServer(id: serverID, name: "Slow", configuration: .init(stdio: "second"))
        try await eventuallyAsync("the second handshake starts") {
            await connection.connectAttemptIDs.count == 2
        }
        store.updateServer(id: serverID, name: "Slow", configuration: .init(stdio: "third"))
        try await eventuallyAsync("the third handshake starts") {
            await connection.connectAttemptIDs.count == 3
        }
        let attempts = await connection.connectAttemptIDs
        #expect(await connection.connectConfigurations.map(\.command) == ["first", "second", "third"])

        // The latest handshake completes first, and the oldest completes last.
        await connection.completeHandshake(attemptID: attempts[2])
        try await eventually("the latest connection is active") {
            store.server(id: serverID)?.status == .connected
        }
        await connection.completeHandshake(attemptID: attempts[1])
        await connection.completeHandshake(attemptID: attempts[0])
        try await eventuallyAsync("the store ends both late connections") {
            let cancelled = await connection.cancelledAttemptIDs
            return cancelled.filter { $0 == attempts[0] }.count == 2
                && cancelled.filter { $0 == attempts[1] }.count == 2
        }

        let server = try #require(store.server(id: serverID))
        #expect(server.status == .connected)
        #expect(server.isConnecting == false)
        #expect(server.configuration.command == "third")
        #expect(await connection.cancelledAttemptIDs.contains(attempts[2]) == false)

        await connection.emit(
            .standardError(serverID: serverID, attemptID: attempts[0], messages: stderr("old")))
        await connection.emit(
            .standardError(serverID: serverID, attemptID: attempts[2], messages: stderr("new")))
        #expect(store.server(id: serverID)?.logMessages.map(\.text) == ["new"])
    }

    @Test func restartDropsABatchThatWaitsForDelivery() async throws {
        let connection = FakeServerConnection()
        let (store, serverID) = try await connectedStore(connection: connection)
        let oldAttempt = try #require(await connection.connectAttemptIDs.last)

        // The batch is on its way to the main actor when the restart begins.
        let lateBatch = Task {
            await connection.emit(
                .standardError(serverID: serverID, attemptID: oldAttempt, messages: stderr("old")))
        }
        store.restart(serverID: serverID)
        await lateBatch.value

        try await eventuallyAsync("the new attempt starts") {
            await connection.connectAttemptIDs.count == 2
        }
        try await eventually("the server reconnects") {
            store.server(id: serverID)?.status == .connected
        }
        let newAttempt = try #require(await connection.connectAttemptIDs.last)
        await connection.emit(
            .standardError(serverID: serverID, attemptID: newAttempt, messages: stderr("new")))

        #expect(store.server(id: serverID)?.logMessages.map(\.text) == ["new"])
    }

    @Test func disconnectDropsStandardErrorFromTheEndedAttempt() async throws {
        let connection = FakeServerConnection()
        let (store, serverID) = try await connectedStore(connection: connection)
        let attempt = try #require(await connection.connectAttemptIDs.last)

        store.disconnect(serverID: serverID)
        await connection.emit(
            .standardError(serverID: serverID, attemptID: attempt, messages: stderr("late")))

        #expect(store.server(id: serverID)?.logMessages.isEmpty == true)
    }

    private func stderr(_ line: String) -> [ServerLogMessage] {
        [ServerLogMessage(level: .info, logger: "stderr", data: .string(line))]
    }

    @Test func resourceUpdatedEventMarksResourceAndReadClearsIt() async throws {
        let connection = FakeServerConnection()
        let (store, serverID) = try await connectedStore(connection: connection)

        await connection.emit(
            .resourceUpdated(serverID: serverID, uri: "file:///tmp/a.txt"))

        try await eventually("resource marked updated") {
            store.server(id: serverID)?.updatedResourceURIs.contains("file:///tmp/a.txt")
                == true
        }

        _ = try await store.readResource(serverID: serverID, uri: "file:///tmp/a.txt")
        #expect(
            store.server(id: serverID)?.updatedResourceURIs.contains("file:///tmp/a.txt")
                == false)
    }

    // MARK: - New calls

    @Test func pingReachesConnection() async throws {
        let connection = FakeServerConnection()
        let (store, serverID) = try await connectedStore(connection: connection)

        try await store.ping(serverID: serverID)

        #expect(await connection.pingCalls == [serverID])
    }

    @Test func setLoggingLevelUpdatesServerAndConnection() async throws {
        let connection = FakeServerConnection()
        let (store, serverID) = try await connectedStore(connection: connection)

        try await store.setLoggingLevel(serverID: serverID, level: .error)

        #expect(store.server(id: serverID)?.logLevel == .error)
        #expect(await connection.loggingLevels == [.error])
    }

    @Test func subscribeAndUnsubscribeUpdateServerState() async throws {
        let connection = FakeServerConnection()
        let (store, serverID) = try await connectedStore(connection: connection)

        try await store.subscribeToResource(serverID: serverID, uri: "file:///tmp/a.txt")
        #expect(
            store.server(id: serverID)?.subscribedResourceURIs.contains("file:///tmp/a.txt")
                == true)

        try await store.unsubscribeFromResource(
            serverID: serverID, uri: "file:///tmp/a.txt")
        #expect(
            store.server(id: serverID)?.subscribedResourceURIs.contains("file:///tmp/a.txt")
                == false)
        #expect(await connection.subscribedURIs == ["file:///tmp/a.txt"])
        #expect(await connection.unsubscribedURIs == ["file:///tmp/a.txt"])
    }

    @Test func completionsReturnValues() async throws {
        let connection = FakeServerConnection()
        let (store, serverID) = try await connectedStore(connection: connection)

        let completion = try await store.completePromptArgument(
            serverID: serverID, promptName: "greet", argumentName: "name",
            argumentValue: "al")
        #expect(completion.values == ["alpha", "alpine"])
    }

    @Test func connectAllServersConnectsDisconnectedServers() async throws {
        let connection = FakeServerConnection()
        let config = InMemoryConfigStore(
            stored: ConfigFile(
                servers: [
                    Server(name: "One", configuration: .init(stdio: "one")),
                    Server(name: "Two", configuration: .init(stdio: "two")),
                ]))
        let store = ServerStore(connection: connection, configStore: config)

        store.connectAllServers()

        try await eventually("both servers connect") {
            store.servers.allSatisfy { $0.status == .connected }
        }
        #expect(await connection.connectCalls.count == 2)

        // A second call does not reconnect healthy servers.
        store.connectAllServers()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await connection.connectCalls.count == 2)
    }

    @Test func callToolReturnsStructuredContent() async throws {
        let connection = FakeServerConnection()
        let (store, serverID) = try await connectedStore(connection: connection)

        let result = try await store.callTool(
            serverID: serverID, name: "echo", arguments: [:])
        #expect(result.structuredContent == .object(["answer": .int(42)]))
    }
}
