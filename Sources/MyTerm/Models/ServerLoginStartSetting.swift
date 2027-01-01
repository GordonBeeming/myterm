import Foundation
import Observation

/// Whether this Mac's server starts when its user logs in, without MyTerm being opened.
@MainActor
@Observable
final class ServerLoginStartSetting {
    private(set) var isEnabled: Bool
    private(set) var errorDescription: String?
    private let read: () -> Bool
    private let write: (Bool) throws -> Void

    init(read: @escaping () -> Bool, write: @escaping (Bool) throws -> Void) {
        self.read = read
        self.write = write
        isEnabled = read()
    }

    func set(_ enabled: Bool) {
        do {
            try write(enabled)
            errorDescription = nil
        } catch {
            errorDescription = "Could not change the login setting. \(error.localizedDescription)"
        }
        isEnabled = read()
    }
}
