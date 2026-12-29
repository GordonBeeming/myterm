import Foundation
import MyTermRemote

enum AppConfiguration {
    #if DEBUG
    static let bundleIdentifier = "com.gordonbeeming.myterm.companion.dev"
    static let urlScheme = "myterm-companion-dev"
    static let defaultHostedRelay: MyTermHostedRelay = .development
    static let hostedRelays: [MyTermHostedRelay] = [.development, .beta, .production]
    #else
    static let bundleIdentifier = "com.gordonbeeming.myterm.companion"
    static let urlScheme = "myterm-companion"
    static let defaultHostedRelay: MyTermHostedRelay = .production
    static let hostedRelays: [MyTermHostedRelay] = [.production, .beta]
    #endif
    static let sharedKeychainGroup = Bundle.main.object(
        forInfoDictionaryKey: "MyTermKeychainAccessGroup"
    ) as? String

    static var pushGateway: RelayEndpoint? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "MyTermPushGatewayOrigin") as? String,
              let url = URL(string: raw) else { return nil }
        return try? RelayEndpoint(url)
    }
}

enum UITestConfiguration {
    static var isIsolated: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-MyTermUITestIsolated")
        #else
        false
        #endif
    }

    static var showsTerminalFixture: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-MyTermUITestTerminalFixture")
        #else
        false
        #endif
    }

    static var showsTouchFixture: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-MyTermUITestTouchFixture")
        #else
        false
        #endif
    }

    /// Opens on a server entry backed by a recorded conversation.
    static var showsConversationFixture: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-MyTermUITestConversationFixture")
        #else
        false
        #endif
    }

    static var showsWorkspaceFixture: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-MyTermUITestWorkspaceFixture")
        #else
        false
        #endif
    }

    /// The workspace fixture with a split layout, so the regular-width arrangement and its toolbar
    /// can be driven on iPad and the iPhone Duo inner display without a paired Mac.
    static var showsSplitWorkspaceFixture: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-MyTermUITestWorkspaceSplitLayout")
        #else
        false
        #endif
    }

    static var forgetsPaneSelection: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-MyTermUITestForgetPaneSelection")
        #else
        false
        #endif
    }

    /// Seeds two paired Macs so the machine list can be driven without a relay.
    static var showsMachineFixture: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-MyTermUITestMachineFixture")
        #else
        false
        #endif
    }

    static var showsWorkspaceSidebarFixture: Bool {
        #if DEBUG
        isIsolated && showsMachineFixture
            && ProcessInfo.processInfo.arguments.contains("-MyTermUITestWorkspaceSidebarFixture")
        #else
        false
        #endif
    }
}

extension Notification.Name {
    static let myTermAPNSToken = Notification.Name("MyTermAPNSToken")
    static let myTermAPNSOwnershipChallenge = Notification.Name("MyTermAPNSOwnershipChallenge")
    static let myTermNotificationRoute = Notification.Name("MyTermNotificationRoute")
}
