import Foundation
import MyTermContinuity
import MyTermCore

/// The MyTerm server on this Mac, as far as conversations need it.
public protocol ConversationServer: Sendable {
    var files: ConversationServerFiles { get }
    /// Starts the server if it is not running. Never restarts one that is.
    func ensureRunning() async throws
    func makeTransport() -> any ConversationTransport
}

#if DEBUG || MYTERM_RUST_WORKSPACES
/// The same server, launch job and peer check the terminals use.
public struct LocalConversationServer: ConversationServer {
    public let files: ConversationServerFiles
    private let namespace: URL
    private let executable: URL?
    private let selectedExecutable: (@Sendable () throws -> URL?)?

    public init(namespace: URL, executable: URL?,
                selectedExecutable: (@Sendable () throws -> URL?)? = nil) {
        self.namespace = namespace
        self.executable = executable
        self.selectedExecutable = selectedExecutable
        let location = LocalRustWorkspaceServerLocation(
            namespace: namespace, appIdentifier: LocalRustTerminalEndpoint.appIdentifier, handoff: true)
        files = ConversationServerFiles(
            directory: location.runtime,
            durableDirectory: ConversationServerFiles.durableDirectory(besideRestoreDirectory: location.restoreDirectory))
    }

    public func ensureRunning() async throws {
        let endpoint = LocalRustTerminalEndpoint(
            namespace: namespace, bundledExecutable: executable, handoff: true,
            selectedExecutable: selectedExecutable)
        try await endpoint.connect(starting: true).disconnect()
    }

    public func makeTransport() -> any ConversationTransport {
        ConversationSocketTransport(path: files.hostSocket.path) { descriptor in
            try SessionHostServerAuthentication.localRustTerminalServer().authenticate(descriptor)
        }
    }
}
#endif
