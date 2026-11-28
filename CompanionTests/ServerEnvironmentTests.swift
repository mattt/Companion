import Foundation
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
}
