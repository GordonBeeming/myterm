import SwiftUI
import UIKit

@main
struct MyTermCompanionApp: App {
    @UIApplicationDelegateAdaptor(CompanionAppDelegate.self) private var appDelegate
    @State private var services = CompanionServices()

    #if MYTERM_ISOLATED_RUST_WORKSPACES && MYTERM_TEST_RELAY_HOOK && targetEnvironment(simulator)
    init() { TestRelayHook.installOrExit() }
    #endif

    var body: some Scene {
        WindowGroup {
            Group {
                if UITestConfiguration.showsTerminalFixture {
                    TerminalUITestFixture()
                } else if UITestConfiguration.showsTouchFixture {
                    TerminalTouchUITestFixture()
                } else if UITestConfiguration.showsConversationFixture {
                    #if DEBUG
                    ConversationUITestFixture()
                    #endif
                } else if UITestConfiguration.showsWorkspaceFixture {
                    #if DEBUG
                    WorkspaceUITestFixture()
                    #endif
                } else {
                    SceneRootView(services: services)
                }
            }
                .task {
                    // Recording follows the stored preference from launch, so a reconnect that
                    // happens before Settings is ever opened is still captured.
                    await DiagnosticsLog.shared
                        .setEnabled(UserDefaults.standard.bool(forKey: "collectDiagnostics"))
                    await services.load()
                }

        }
    }
}

final class CompanionAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        #if DEBUG
        // Cleared before any view reads it, so a fixture run starts without remembered panes.
        if UITestConfiguration.forgetsPaneSelection {
            PaneSelectionStore().clear(for: AccountUITestFixture.workspaceID)
        }
        #endif
        return true
    }
}
