import Foundation
import MyTermCore
import MyTermRemote

struct CompanionAuthReference: Codable, Equatable {
    let relay: RelayEndpoint
    let accountID: UUID
    let deviceID: UUID
    var usesWorker: Bool?
}

@MainActor
final class CompanionConfigurationStore {
    private let defaults: UserDefaults
    private let channel: MyTermChannel
    private let namespace: String

    init(channel: MyTermChannel, namespace: String, defaults: UserDefaults = .standard) {
        self.channel = channel
        self.namespace = namespace
        self.defaults = defaults
    }

    var relayText: String {
        get { defaults.string(forKey: key("relay")) ?? "" }
        set { defaults.set(newValue, forKey: key("relay")) }
    }

    var connectionEnabled: Bool {
        get { defaults.bool(forKey: key("connection-enabled")) }
        set { defaults.set(newValue, forKey: key("connection-enabled")) }
    }

    func loadAuthReference() throws -> CompanionAuthReference? {
        guard let data = defaults.data(forKey: key("auth-reference")) else { return nil }
        do { return try JSONDecoder().decode(CompanionAuthReference.self, from: data) }
        catch { throw RemoteError.invalidResponse }
    }

    func saveAuthReference(_ value: CompanionAuthReference) throws {
        defaults.set(try JSONEncoder().encode(value), forKey: key("auth-reference"))
    }

    private func key(_ suffix: String) -> String {
        "\(channel.bundleIdentifier).companion.\(namespace).\(suffix)"
    }
}
