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
    static func searchPath(home: String) -> String {
        [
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
        ].joined(separator: ":")
    }

    /// Returns the environment for a local server.
    ///
    /// - Parameters:
    ///   - processEnvironment: Companion's own environment.
    ///   - home: The home directory, used when `processEnvironment` has no `HOME`.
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

        environment["PATH"] = searchPath(home: processEnvironment["HOME"] ?? home)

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
/// The buffer keeps the incomplete part until the rest arrives.
final class StandardErrorLineBuffer: Sendable {
    private let pending = Mutex(Data())

    /// Adds bytes and returns the lines that they complete.
    func append(_ data: Data) -> [String] {
        pending.withLock { pending in
            pending.append(data)
            var lines: [String] = []
            while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                let line = pending[pending.startIndex..<newline]
                pending.removeSubrange(pending.startIndex...newline)
                lines.append(Self.text(line))
            }
            return lines.filter { !$0.isEmpty }
        }
    }

    /// Returns the incomplete last line, if there is one, and empties the buffer.
    func flush() -> String? {
        pending.withLock { pending in
            let line = Self.text(pending)
            pending.removeAll()
            return line.isEmpty ? nil : line
        }
    }

    private static func text(_ data: Data) -> String {
        var line = String(decoding: data, as: UTF8.self)
        if line.hasSuffix("\r") { line.removeLast() }
        return line
    }
}
