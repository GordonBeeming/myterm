import Foundation

public enum AccountError: Error, LocalizedError, Equatable, Sendable {
    /// The sealed layout would not fit in the account's storage. The stored copy is unchanged.
    case layoutTooLarge(bytes: Int, limit: Int)
    /// No layout has been loaded from the account or the cache yet, so there is nothing to edit.
    case layoutNotLoaded
    /// The stored layout was written by a newer MyTerm.
    case layoutReadOnly
    /// The layout key this device holds does not open the stored layout.
    case layoutKeyNeeded(generation: UInt32)
    case layoutUndecryptable
    case invalidLayoutKey
    /// The server answered that it would not do the request; the text is its own.
    case refused(String)
    case unsupportedServer
    case invalidServerKey
    /// Every connection the server allows this device is in use.
    case tooManyConnections
    case fileChanged

    public var errorDescription: String? {
        switch self {
        case .layoutTooLarge(let bytes, let limit):
            "These workspaces need \(bytes) bytes and the account holds \(limit). Close some tabs and try again."
        case .layoutNotLoaded: "The account's workspaces have not loaded yet."
        case .layoutReadOnly: "These workspaces were saved by a newer MyTerm. Update this app to change them."
        case .layoutKeyNeeded: "This device needs the account's new workspace key. Connect to one of your servers."
        case .layoutUndecryptable: "The account's saved workspaces could not be read."
        case .invalidLayoutKey: "The workspace key is not valid."
        case .refused(let reason): reason
        case .unsupportedServer: "Update MyTerm on this server to use it with your account."
        case .invalidServerKey: "The saved identity of this server is not valid."
        case .tooManyConnections: AccountWire.capacityRefusal
        case .fileChanged: "The file changed while it was being read. Open it again."
        }
    }
}
