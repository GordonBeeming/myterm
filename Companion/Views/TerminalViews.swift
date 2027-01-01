import MyTermCore
import MyTermRemote
import MyTermUI
import PhotosUI
import OSLog
import SwiftTerm
import SwiftUI
import UIKit

struct TerminalUITestFixture: UIViewRepresentable {
    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero)
        view.sendsTerminalResponses = false
        view.font = .monospacedSystemFont(ofSize: 15, weight: .regular)
        view.acceptsUserInput = false
        view.automaticallyResizesTerminal = false
        view.backgroundColor = .black
        view.feed(text: "\u{001B}[1;36mMyTerm Companion\u{001B}[0m\r\n\r\n$ renderer fixture\r\n✓ SwiftTerm output\r\n$ _")
        view.accessibilityIdentifier = "terminal-fixture"
        return view
    }

    func updateUIView(_ uiView: TerminalView, context: Context) {}
}

/// Touch fixture for UI tests: a terminal configured like the mirrored one, whose
/// input loops back as visible text and whose link opens are recorded. Gestures
/// can then be verified on a simulator without a server.
struct TerminalTouchUITestFixture: View {
    @State private var model = TouchFixtureModel()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TouchFixtureTerminal(model: model)
                Text(model.inputLog)
                    .font(.caption2)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("fixture-input")
                Text(model.openedLink ?? "none")
                    .font(.caption2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("fixture-link")
                // The test runner is another process, and iOS refuses it the
                // pasteboard, so the app reports its own copies here.
                Text(model.copiedText ?? "none")
                    .font(.caption2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("fixture-copied")
            }
            .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in
                model.copiedText = UIPasteboard.general.string
            }
            .navigationTitle("Touch fixture")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) { HideKeyboardButton() }
            }
        }
    }
}

@Observable @MainActor
final class TouchFixtureModel {
    var inputLog = ""
    var openedLink: String?
    var copiedText: String?
}

private struct TouchFixtureTerminal: UIViewRepresentable {
    let model: TouchFixtureModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero)
        view.terminalDelegate = context.coordinator
        view.sendsTerminalResponses = false
        view.acceptsUserInput = true
        view.automaticallyResizesTerminal = true
        view.font = .monospacedSystemFont(ofSize: 15, weight: .regular)
        view.backgroundColor = .black
        view.accessibilityIdentifier = "touch-fixture"
        return view
    }

    func updateUIView(_ uiView: TerminalView, context: Context) {}

    final class Coordinator: NSObject, TerminalViewDelegate, @unchecked Sendable {
        let model: TouchFixtureModel
        private var didFeed = false
        init(model: TouchFixtureModel) { self.model = model }

        // Content goes in once the view has its real grid, so nothing wraps.
        // A steady cursor keeps the app idle for XCUITest, which otherwise
        // waits out the repeating blink animation at every step.
        nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            MainActor.assumeIsolated {
                guard !didFeed, newCols >= 40 else { return }
                didFeed = true
                source.feed(text: "\u{001B}[2 qdocs: https://example.com/myterm-docs\r\nword: SELECTME_fixture\r\n"
                            + "\u{001B}[?1000h\u{001B}[?1006h")
            }
        }
        nonisolated func setTerminalTitle(source: TerminalView, title: String) {}
        nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        nonisolated func scrolled(source: TerminalView, position: Double) {}
        nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

        // SwiftTerm calls these from UIKit event handling, on the main thread.
        nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let visible = data.map { byte -> String in
                if byte == 0x1b { return "^[" }
                if byte < 0x20 { return "^" + String(UnicodeScalar(byte + 0x40)) }
                return String(UnicodeScalar(byte))
            }.joined()
            MainActor.assumeIsolated {
                model.inputLog += visible
                source.feed(text: visible)
            }
        }

        nonisolated func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            MainActor.assumeIsolated { model.openedLink = link }
        }
    }
}

struct TerminalScreen: View {
    @AppStorage("showTerminalKeys") private var showTerminalKeys = false
    let scene: SceneModel
    let route: TerminalRoute
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.self) private var environment
    @State private var focusedRouteID: TerminalSurfaceID?

    var body: some View {
        VStack(spacing: 0) {
            if horizontalSizeClass == .regular, let secondary = scene.secondaryTerminal,
               secondary.id != route.id {
                ReservedRegionSplitView(horizontal: true, itemCount: 2) { index in
                    terminalPane(index == 0 ? route : secondary)
                }
            } else {
                terminalPane(route)
            }
        }
        .background(Color.black)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if environment.usesVerticalToolbar, let state = scene.terminalStates[focusedRoute.id] {
                ToolbarItem(placement: .primaryAction) {
                    TerminalControlBar(scene: scene, state: state).toolbarMenu
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                HideKeyboardButton()
                Button(showTerminalKeys ? "Hide terminal keys" : "Show terminal keys", systemImage: "command") {
                    showTerminalKeys.toggle()
                }
                .accessibilityIdentifier("toggle-terminal-keys")
                .accessibilityValue(showTerminalKeys ? "Shown" : "Hidden")
                if horizontalSizeClass == .regular {
                    Menu("Terminal layout", systemImage: "rectangle.split.2x1") {
                        Menu("Primary terminal") {
                            ForEach(primaryTerminalChoices) { value in
                                Button(value.title) { selectPrimary(value) }
                            }
                        }
                        .disabled(primaryTerminalChoices.isEmpty)
                        Menu("Second terminal") {
                            Button("Single terminal") { setSecondary(nil) }
                            ForEach(otherTerminals) { value in
                                Button(value.title) { setSecondary(value) }
                            }
                        }
                    }
                }
                Button("Terminal actions", systemImage: "ellipsis.circle") {
                    let selected = environment.usesVerticalToolbar ? focusedRoute : route
                    scene.sheet = .terminalActions(scene.terminalStates[selected.id]?.route ?? selected)
                }
            }
        }
        .task(id: horizontalSizeClass) {
            if horizontalSizeClass != .regular, let secondary = scene.secondaryTerminal,
               secondary.id != route.id, scene.terminalStates[secondary.id] != nil {
                // Release the hidden surface while keeping its route for the next unfold.
                scene.detach(secondary)
            }
            for visibleRoute in scene.terminalScreenRoutes(route, includesSecondary: horizontalSizeClass == .regular) {
                scene.attach(visibleRoute)
            }
        }
        .onDisappear {
            scene.terminalScreenDidDisappear(route, secondary: scene.secondaryTerminal,
                                             includesSecondary: horizontalSizeClass == .regular)
        }
    }

    private func terminalPane(_ value: TerminalRoute) -> some View {
        CompanionTerminalPane(scene: scene, route: value, showTerminalKeys: showTerminalKeys,
                              showsControlBar: !environment.usesVerticalToolbar,
                              isFocusedPane: focusedRoute.id == value.id)
            .simultaneousGesture(TapGesture().onEnded { focusedRouteID = value.id })
    }

    private var focusedRoute: TerminalRoute {
        scene.terminalScreenRoutes(route, includesSecondary: horizontalSizeClass == .regular)
            .first { $0.id == focusedRouteID } ?? route
    }

    private var otherTerminals: [TerminalRoute] {
        scene.projection?.workspaces.flatMap { workspace in
            workspace.groups.flatMap { group in
                group.tabs.compactMap { scene.terminalRoute(for: $0, groupID: group.id, workspaceID: workspace.id) }
            }
        }.filter { $0.id != route.id } ?? []
    }

    private var primaryTerminalChoices: [TerminalRoute] {
        otherTerminals.filter { $0.workspaceID == route.workspaceID }
    }

    private func setSecondary(_ value: TerminalRoute?) {
        scene.setSecondaryTerminal(value)
    }

    private func selectPrimary(_ value: TerminalRoute) {
        let current = scene.terminalStates[route.id]?.route ?? route
        scene.selectPrimaryTerminal(value, replacing: current)
    }
}

extension EnvironmentValues {
    var usesVerticalToolbar: Bool {
        if #available(iOS 27.1, *) { return toolbarVerticalEdge != nil }
        return false
    }
}

/// Resigns the on-screen keyboard so the terminal can use the whole screen.
/// Tapping the terminal brings the keyboard back.
struct HideKeyboardButton: View {
    var body: some View {
        Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                            to: nil, from: nil, for: nil)
        }
        .accessibilityIdentifier("hide-keyboard")
    }
}

/// Take control automatically asks for control when a pane that owes a request becomes ready.
private struct ControlOnViewTrigger: Equatable {
    let routeID: TerminalSurfaceID
    let isActive: Bool
}

/// A line above the terminal that waits to be read without taking anything from the person.
private struct TerminalInputNotice: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
            Text(text).frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
        }
        .font(.footnote)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.thinMaterial)
        .accessibilityIdentifier("terminal-input-notice")
    }
}

struct CompanionTerminalPane: View {
    let scene: SceneModel
    let route: TerminalRoute
    let showTerminalKeys: Bool
    var showsControlBar = true
    var requestsKeyboardFocus = true
    /// The pane the person last tapped, where a screen shows more than one terminal.
    var isFocusedPane = true
    var onToggleMaximise: (() -> Void)?
    @State private var owesControlRequest = false
    @AppStorage(CompanionTerminalSettings.fitsTerminalToScreenKey) private var fitsTerminalToScreen = false
    @AppStorage(CompanionTerminalSettings.matchesDeviceAppearanceKey) private var matchesDeviceAppearance = false
    @AppStorage(AutomaticRemoteControl.settingKey) private var takesControlAutomatically = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let state = scene.terminalStates[route.id] {
            let allowsAutomaticControl = takesControlAutomatically
            let currentRoute = state.route
            let palette = TerminalAppearancePalette.palette(matchesDeviceAppearance: matchesDeviceAppearance,
                                                            colorScheme: colorScheme)
            VStack(spacing: 0) {
                if showsControlBar {
                    TerminalControlBar(scene: scene, state: state)
                }
                if let notice = state.inputNotice {
                    TerminalInputNotice(text: notice) { state.inputNotice = nil }
                }
                RemoteTerminalView(state: state,
                                   requestsKeyboardFocus: requestsKeyboardFocus && scene.sheet == nil,
                                   fitsToScreen: fitsTerminalToScreen,
                                   palette: palette,
                                   takesControlAutomatically: allowsAutomaticControl,
                                   onToggleMaximise: onToggleMaximise,
                                   onFollowUpInput: { data in
                    Task {
                        await scene.sendTypedInput(data, route: currentRoute,
                                                   takesControlAutomatically: allowsAutomaticControl,
                                                   asksForControl: false)
                    }
                }) { data in
                    Task {
                        await scene.sendTypedInput(data, route: currentRoute,
                                                   takesControlAutomatically: allowsAutomaticControl)
                    }
                } onPasteImage: { data in
                    Task {
                        do { try await scene.pasteImage(data, route: currentRoute) }
                        catch { scene.errorMessage = error.localizedDescription }
                    }
                } onNativeResize: { geometry in
                    Task { await scene.resize(geometry, route: currentRoute) }
                } onResync: { error in
                    scene.errorMessage = "The terminal view could not be restored: \(error.localizedDescription)"
                    scene.restoreAgain(currentRoute)
                } onCheckpointImported: { revision in
                    Task { await scene.checkpointImported(currentRoute, revision: revision) }
                } onOpenFile: { path in
                    scene.openFileFromTerminal(path, route: currentRoute)
                } onOpenServerPage: { url in
                    Task { await scene.openFromTerminal(url, route: currentRoute) }
                }
                .id(currentRoute.id)
                .padding(.horizontal, 8)
                .padding(.top, 3)
                .background(TerminalAppearancePalette.paneBackground(palette))
                .modifier(FindBarAbove(state: state))
                .background {
                    if isFocusedPane {
                        Button("Find in terminal") { state.isFinding = true }
                            .keyboardShortcut("f", modifiers: .command)
                            .hidden()
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if state.showsHorizontalScrollHint && !state.isAwaitingCheckpoint {
                        Label("Scroll sideways", systemImage: "arrow.left.and.right")
                            .font(.caption)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.92), in: Capsule())
                            .padding(7)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if allowsAutomaticControl {
                        SizedByAnotherDeviceStatus(scene: scene, state: state)
                    }
                }
                // Opening or focusing the pane owes one request. A checkpoint reload does not, so
                // a viewer stays a viewer after a resync.
                .onChange(of: allowsAutomaticControl && requestsKeyboardFocus && isFocusedPane,
                          initial: true) { _, opened in
                    owesControlRequest = opened
                }
                .onChange(of: ControlOnViewTrigger(routeID: currentRoute.id,
                                                   isActive: owesControlRequest && !state.isAwaitingCheckpoint),
                          initial: true) { _, trigger in
                    guard trigger.isActive else { return }
                    owesControlRequest = false
                    Task { await scene.takeControlOnView(currentRoute, takesControlAutomatically: true) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !state.isFollowingOutput {
                        Button("Jump to live", systemImage: "arrow.down.to.line") {
                            state.resumeFollowingOutput()
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("terminal-jump-to-live")
                        .padding(12)
                    }
                }
                if showTerminalKeys {
                    TerminalAccessoryBar(state: state) { bytes in
                        Task {
                            await scene.sendTypedInput(bytes, route: currentRoute,
                                                       takesControlAutomatically: allowsAutomaticControl)
                        }
                    }
                    // With Take control automatically on, a key here asks for control like typing does.
                    .disabled(!state.ownsControl && !(allowsAutomaticControl && !state.isAwaitingCheckpoint))
                    .accessibilityIdentifier("terminal-keys")
                }
            }
        } else {
            if let problem = scene.serverProblem(route.serverID) {
                ContentUnavailableView(problem, systemImage: "network.slash",
                                       description: Text("This terminal resumes once the server is ready."))
            } else {
                ProgressView("Attaching terminal")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task(id: route.id) { scene.attach(route) }
            }
        }
    }
}

/// Take control automatically: the quiet status a terminal shows while another device sizes it.
/// It never moves the layout, and Take over is the same request as Take control.
/// Gives the find bar its own row. Laid over the terminal it hides the first lines, and a match
/// there can't be scrolled out from under it.
private struct FindBarAbove: ViewModifier {
    let state: TerminalSurfaceState

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            if state.isFinding { TerminalFindBar(state: state) }
            content
        }
    }
}

/// Searches the lines this terminal holds, through the terminal view's own search.
private struct TerminalFindBar: View {
    let state: TerminalSurfaceState
    @State private var term = ""
    @State private var found = true
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            TextField("Find", text: $term)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($isFocused)
                .onSubmit { search(backwards: true) }
                .onChange(of: term) { search(backwards: true) }
                .accessibilityIdentifier("terminal-find-field")
            if !found {
                Text("No matches").font(.caption).foregroundStyle(.secondary)
            }
            Button("Previous match", systemImage: "chevron.up") { search(backwards: true) }
            Button("Next match", systemImage: "chevron.down") { search(backwards: false) }
            Button("Close find", systemImage: "xmark") {
                state.keyInput?.clearSearch()
                state.isFinding = false
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .padding(8)
        .background(.bar)
        .onAppear { isFocused = true }
    }

    private func search(backwards: Bool) {
        guard let view = state.keyInput, !term.isEmpty else {
            state.keyInput?.clearSearch()
            found = true
            return
        }
        found = backwards ? view.findPrevious(term) : view.findNext(term)
    }
}

struct SizedByAnotherDeviceStatus: View {
    let scene: SceneModel
    let state: TerminalSurfaceState

    var body: some View {
        if !state.ownsControl, state.controllerConnectionID != nil, !state.isAwaitingCheckpoint,
           state.restoreFailure == nil, scene.serverProblem(state.route.serverID) == nil {
            HStack(spacing: 6) {
                Text("Sized by another device")
                    .foregroundStyle(.secondary)
                if state.isControlRequestPending {
                    ProgressView().controlSize(.mini)
                } else {
                    Button("Take over") {
                        Task { await scene.requestControl(.takeover, route: state.route) }
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("terminal-take-over")
                }
            }
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: Capsule())
            .padding(6)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("terminal-sized-by-status")
        }
    }
}

struct TerminalControlBar: View {
    let scene: SceneModel
    let state: TerminalSurfaceState

    var body: some View {
        ViewThatFits(in: .horizontal) {
            inlineControls
                .fixedSize(horizontal: true, vertical: false)
            HStack {
                Text(status)
                    .font(.footnote)
                    .lineLimit(2)
                Spacer()
                toolbarMenu.labelStyle(.iconOnly)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(uiColor: .secondarySystemBackground))
        .accessibilityElement(children: .contain)
    }

    private var inlineControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isStalled {
                Label(status, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(statusIdentifier)
                HStack(spacing: 10) {
                    Spacer()
                    auxiliaryActions.labelStyle(.iconOnly).tint(.primary)
                    Button("Retry", systemImage: "arrow.clockwise", action: retry)
                        .buttonStyle(.bordered)
                        .tint(.primary)
                        .controlSize(.small)
                        .accessibilityIdentifier("retry-terminal-attach")
                }
            } else {
                HStack(spacing: 10) {
                    Label(status, systemImage: state.ownsControl ? "keyboard.fill" : "eye")
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(statusIdentifier)
                    Spacer()
                    auxiliaryActions.labelStyle(.iconOnly).tint(.primary)
                    if state.isAwaitingCheckpoint || state.isControlRequestPending {
                        ProgressView().controlSize(.small)
                    } else if state.ownsControl {
                        Button("Release") { request(.release) }
                            .buttonStyle(.bordered)
                            .tint(.primary)
                            .controlSize(.small)
                    } else if state.controllerConnectionID == nil {
                        controlAction("Take control", action: .acquire)
                    } else {
                        controlAction("Take control", action: .takeover)
                    }
                }
            }
        }
    }

    var toolbarMenu: some View {
        Menu("Terminal control, \(status)", systemImage: statusIcon) {
            Section {
                if isStalled {
                    Button("Retry", systemImage: "arrow.clockwise", action: retry)
                } else if !state.isAwaitingCheckpoint && !state.isControlRequestPending {
                    if state.ownsControl {
                        Button("Release control", systemImage: "keyboard.chevron.compact.down") {
                            request(.release)
                        }
                    } else if state.controllerConnectionID == nil {
                        Button("Take control", systemImage: "keyboard") { request(.acquire) }
                    } else {
                        Button("Take control", systemImage: "keyboard") { request(.takeover) }
                    }
                }
            } header: {
                Text(status)
            }
            Section {
                auxiliaryActions
            }
        }
        .accessibilityIdentifier("terminal-control-menu")
    }

    private var statusIcon: String {
        if isStalled { return "exclamationmark.circle" }
        if state.isAwaitingCheckpoint || state.isControlRequestPending { return "clock" }
        return state.ownsControl ? "keyboard.fill" : "eye"
    }

    private func request(_ action: ControlAction) {
        Task { await scene.requestControl(action, route: state.route) }
    }

    private func retry() {
        scene.retryTerminal(state.route)
    }

    private func controlAction(_ title: String, action: ControlAction) -> some View {
        Button { request(action) } label: { Text(title).foregroundStyle(Theme.onAccent) }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .controlSize(.small)
    }

    @ViewBuilder private var auxiliaryActions: some View {
        Button("Compose", systemImage: "square.and.pencil") {
            scene.sheet = .terminalComposer(state.route)
        }
        .accessibilityIdentifier("compose-terminal-text")
        Button("Upload image", systemImage: "photo.badge.plus") {
            scene.sheet = .terminalImageUpload(state.route)
        }
        .disabled(!state.ownsControl || state.isAwaitingCheckpoint || isStalled)
        .accessibilityIdentifier("upload-terminal-image")
    }

    /// True when nothing is going to arrive without something being retried, which is when the bar
    /// offers the retry rather than a spinner.
    private var isStalled: Bool { serverProblem != nil || state.restoreFailure != nil }

    private var serverProblem: String? { scene.serverProblem(state.route.serverID) }

    /// Names the tab, so a test can tell which session the pane shows and read its state.
    private var statusIdentifier: String { "terminal-status-\(state.route.tabID)" }

    /// The connection is consulted ahead of `isAwaitingCheckpoint`, because that flag stays set when
    /// a restore never lands. Reporting it as progress is what made a dropped connection look like a
    /// terminal that was still busy restoring.
    private var status: String {
        if let serverProblem { return "Paused. \(serverProblem)." }
        if let failure = state.restoreFailure { return "Paused. \(failure)" }
        if state.isAwaitingCheckpoint { return "Restoring terminal…" }
        if state.isControlRequestPending { return "Requesting control…" }
        if state.ownsControl { return "You have control" }
        if state.controllerConnectionID != nil, !state.holdsLease { return "View only — another device has control" }
        return "View only"
    }
}

struct NativeTerminalResize: Equatable {
    let columns: UInt16
    let rows: UInt16
    let cellWidth: UInt16
    let cellHeight: UInt16

    @MainActor init?(fitting view: TerminalView) {
        guard view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        let fitted = view.fittedTerminalGeometry()
        let metrics = view.imageRenderingGeometry
        let width = min(1_024, max(1, Int((metrics.cellSize.width * metrics.displayScale).rounded())))
        let height = min(1_024, max(1, Int((metrics.cellSize.height * metrics.displayScale).rounded())))
        let columns = min(fitted.columns, 1_000, Int(UInt16.max) / width)
        let rows = min(fitted.rows, 1_000, Int(UInt16.max) / height, 262_144 / columns)
        self.columns = UInt16(columns)
        self.rows = UInt16(rows)
        cellWidth = UInt16(width)
        cellHeight = UInt16(height)
    }
}

struct RemoteTerminalView: UIViewRepresentable {
    private static let logger = Logger(subsystem: AppConfiguration.bundleIdentifier, category: "TerminalRendering")
    let state: TerminalSurfaceState
    var requestsKeyboardFocus = true
    /// Fit terminal to screen: a view-only terminal shrinks its text to show every column.
    var fitsToScreen = false
    /// Match device light or dark mode. `nil` keeps the terminal's own colors.
    var palette: TerminalAppearancePalette?
    /// Take control automatically: a view-only terminal takes keys, and typing asks for control.
    var takesControlAutomatically = false
    var onToggleMaximise: (() -> Void)?
    /// Take control automatically: key releases and repeats on a view-only terminal. They go with
    /// a held press, but they never ask for control by themselves.
    var onFollowUpInput: ((Data) -> Void)?
    let onInput: (Data) -> Void
    let onPasteImage: (Data) -> Void
    var onNativeResize: ((NativeTerminalResize) -> Void)?
    let onResync: (Error) -> Void
    var onCheckpointImported: ((Int) -> Void)?
    var onOpenFile: ((String) -> Void)?
    var onOpenServerPage: ((URL) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> TerminalView {
        let view = ClipboardTerminalView(frame: .zero)
        view.onPasteImage = { [weak coordinator = context.coordinator] data in
            coordinator?.parent.onPasteImage(data)
        }
        view.onToggleMaximise = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onToggleMaximise?()
        }
        view.onLayoutGeometryChanged = { [weak coordinator = context.coordinator] view in
            coordinator?.requestNativeResize(from: view)
        }
        view.onWidthChanged = { [weak coordinator = context.coordinator] view in
            coordinator?.recordDisplay("width changed", view: view)
            coordinator?.refitFont(view)
        }
        view.terminalDelegate = context.coordinator
        view.sendsTerminalResponses = false
        view.acceptsUserInput = false
        view.automaticallyResizesTerminal = false
        view.usesIndependentViewport = true
        view.coalescesInteractiveOutput = true
        view.onFollowOutputChanged = { [weak coordinator = context.coordinator, weak view] _ in
            guard let view else { return }
            coordinator?.synchronizeViewport(from: view)
        }
        view.onViewportChanged = { [weak coordinator = context.coordinator, weak view] in
            guard let view else { return }
            coordinator?.synchronizeViewport(from: view)
        }
        view.accessibilityIdentifier = "remote-terminal"
        // The pane's own TerminalAccessoryBar carries the extra keys. SwiftTerm's accessory
        // spans the whole screen on iPad, so it would cover the sidebar and the other columns.
        view.inputAccessoryView = nil
        context.coordinator.observeControlModifierReset(on: view)
        state.keyInput = view
        return view
    }

    static func dismantleUIView(_ view: TerminalView, coordinator: Coordinator) {
        let state = coordinator.parent.state
        if state.keyInput === view, state.checkpoint != nil {
            state.lastPreviewText = view.getTerminal().tabPreviewText()
        }
        coordinator.finishViewportCapture(from: view)
        coordinator.pendingResize?.cancel()
        coordinator.pendingResize = nil
        (view as? ClipboardTerminalView)?.onLayoutGeometryChanged = nil
        (view as? ClipboardTerminalView)?.onWidthChanged = nil
        view.onFollowOutputChanged = nil
        view.onViewportChanged = nil
        view.terminalDelegate = nil
        if coordinator.parent.state.keyInput === view { coordinator.parent.state.keyInput = nil }
        if let observer = coordinator.controlModifierObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        view.updateUiClosed()
    }

    func updateUIView(_ view: TerminalView, context: Context) {
        context.coordinator.parent = self
        if let clipboardView = view as? ClipboardTerminalView {
            clipboardView.canMaximise = onToggleMaximise != nil
        }
        if view.controlModifier != state.controlModifier {
            view.controlModifier = state.controlModifier
        }
        let acceptsControl = state.ownsControl && !state.isAwaitingCheckpoint
        // With Take control automatically on, a view-only terminal takes keys too. The coordinator
        // passes on only typed keys, and the scene holds them until the server grants control.
        let acceptsKeys = acceptsControl || (takesControlAutomatically && !state.isAwaitingCheckpoint)
        let gainedControl = !context.coordinator.hadControl && acceptsControl
        let gainedKeys = !view.acceptsUserInput && acceptsKeys
        context.coordinator.hadControl = acceptsControl
        let gainedFocus = requestsKeyboardFocus && !context.coordinator.requestedFocus
        context.coordinator.requestedFocus = requestsKeyboardFocus
        let fontSize = context.coordinator.displayFontSize(for: view)
        let changedFont = view.font.pointSize != fontSize
        if changedFont {
            let previous = view.font.pointSize
            view.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
            context.coordinator.recordDisplay("font set \(previous)->\(fontSize)", view: view)
        }
        // A view-only pane cannot reach the application, so its pans scroll the
        // local scrollback instead of being reported as wheel movement.
        view.allowMouseReporting = acceptsControl
        if context.coordinator.checkpointRevision != state.checkpointRevision,
           state.checkpoint != nil {
            do {
                let viewport = context.coordinator.checkpointRevision < 0
                    ? state.viewport ?? view.captureViewport() : view.captureViewport()
                try state.restoreScreen(into: view)
                context.coordinator.applyAppearance(to: view, importedCheckpoint: true)
                view.restoreViewport(viewport)
                context.coordinator.checkpointRevision = state.checkpointRevision
                context.coordinator.outputIndex = 0
                feedPendingOutput(into: view, coordinator: context.coordinator)
                onCheckpointImported?(state.checkpointRevision)
            } catch {
                view.acceptsUserInput = false
                context.coordinator.hadControl = false
                if context.coordinator.failedCheckpointRevision != state.checkpointRevision {
                    context.coordinator.failedCheckpointRevision = state.checkpointRevision
                    let onResync = onResync
                    Task { @MainActor in onResync(error) }
                }
                return
            }
        } else {
            feedPendingOutput(into: view, coordinator: context.coordinator)
        }
        // The controller's grid can change while the output is applied.
        context.coordinator.refitFont(view)
        // After the output, so a program's own colors are seen and kept.
        context.coordinator.applyAppearance(to: view)
        if context.coordinator.followOutputRevision.map({ $0 != state.followOutputRevision }) ?? state.isFollowingOutput {
            view.followOutput()
        }
        context.coordinator.followOutputRevision = state.followOutputRevision
        context.coordinator.synchronizeViewport(from: view)
        view.acceptsUserInput = acceptsKeys
        if !acceptsControl {
            context.coordinator.pendingResize?.cancel()
            context.coordinator.lastRequestedNativeSize = nil
        } else if gainedControl || gainedFocus || changedFont {
            context.coordinator.requestNativeResize(from: view)
        }
        if requestsKeyboardFocus && (gainedControl || gainedKeys || gainedFocus) {
            let coordinator = context.coordinator
            Task { @MainActor in
                guard coordinator.wantsKeys, coordinator.parent.requestsKeyboardFocus,
                      view.window != nil else { return }
                _ = view.becomeFirstResponder()
            }
        } else if (!acceptsKeys || !requestsKeyboardFocus), view.isFirstResponder,
                  !context.coordinator.resignRequested {
            let coordinator = context.coordinator
            coordinator.resignRequested = true
            // UIKit can ask the hosting view for focus while resigning. Defer that
            // work until SwiftUI has finished its representable update.
            Task { @MainActor in
                defer { coordinator.resignRequested = false }
                guard view.window != nil, view.isFirstResponder,
                      !coordinator.wantsKeys || !coordinator.parent.requestsKeyboardFocus else { return }
                _ = view.resignFirstResponder()
            }
        }
    }

    private func feedPendingOutput(into view: TerminalView, coordinator: Coordinator) {
        guard coordinator.outputIndex <= state.renderUpdates.count else {
            coordinator.outputIndex = 0
            return
        }
        if coordinator.outputIndex < state.renderUpdates.count {
            for update in state.renderUpdates[coordinator.outputIndex...] {
                switch update {
                case .output(let bytes):
                    let array = Array(bytes)
                    view.feed(byteArray: array[...])
                    if palette != nil || coordinator.appliedPalette != nil {
                        coordinator.programColors.scan(array)
                    }
                case .geometry(let columns, let rows):
                    view.applyTerminalGeometry(columns: columns, rows: rows)
                }
            }
            coordinator.outputIndex = state.renderUpdates.count
            if state.needsOutputCompaction,
               !coordinator.compactionPending {
                do {
                    let checkpoint = try view.getTerminal().exportCheckpoint()
                    let sequence = state.sequence
                    let revision = state.checkpointRevision
                    coordinator.compactionPending = true
                    Task { @MainActor in
                        defer { coordinator.compactionPending = false }
                        if state.compactRenderedOutput(checkpoint: checkpoint, sequence: sequence, revision: revision) {
                            coordinator.checkpointRevision = state.checkpointRevision
                            coordinator.outputIndex = 0
                        }
                    }
                } catch {
                    Self.logger.warning("Local terminal compaction failed; retaining the display and buffered output.")
                    let revision = state.checkpointRevision
                    coordinator.compactionPending = true
                    Task { @MainActor in
                        defer { coordinator.compactionPending = false }
                        if state.checkpointRevision == revision { state.recordCompactionFailure() }
                    }
                }
            }
        }
    }

    final class Coordinator: NSObject, TerminalViewDelegate, @unchecked Sendable {
        var parent: RemoteTerminalView
        var controlModifierObserver: NSObjectProtocol?
        var requestedFocus = false
        var resignRequested = false
        var checkpointRevision = -1
        var compactionPending = false
        var outputIndex = 0
        var lastRequestedNativeSize: NativeTerminalResize?
        /// Coalesces viewport changes so only a size the view settles on reaches the server.
        var pendingResize: Task<Void, Never>?
        var failedCheckpointRevision = -1
        var followOutputRevision: Int?
        var viewportUpdatePending = false
        var isDismantled = false
        /// The palette last given to the view. `nil` while the view keeps SwiftTerm's own colors.
        var appliedPalette: TerminalAppearancePalette?
        /// Whether a program set the default colors with OSC 10 or 11 since the last checkpoint.
        var programColors = ProgramColorTracker()

        /// Whether the last update found this device in control. Kept apart from the view's
        /// `acceptsUserInput`, which Take control automatically also turns on for a viewer.
        var hadControl = false

        /// Whether this terminal should hold the keyboard: it has control, or it takes control on
        /// typing.
        @MainActor var wantsKeys: Bool {
            let state = parent.state
            return !state.isAwaitingCheckpoint && (state.ownsControl || parent.takesControlAutomatically)
        }

        init(parent: RemoteTerminalView) { self.parent = parent }

        /// The person's text size, or with Fit terminal to screen on and another device in
        /// control, the size that shows every column of that device's grid.
        @MainActor func displayFontSize(for view: TerminalView) -> CGFloat {
            let state = parent.state
            guard parent.fitsToScreen else { return state.fontSize }
            let scale = view.traitCollection.displayScale
            return TerminalFontFit.effectiveFontSize(
                preferred: state.fontSize, fitsToScreen: true, hasControl: state.ownsControl,
                availableWidth: view.bounds.width, columns: view.getTerminal().getDims().cols
            ) { size in TerminalFontFit.measuredCellWidth(fontSize: size, displayScale: scale) }
        }

        @MainActor func refitFont(_ view: TerminalView) {
            guard parent.fitsToScreen, !isDismantled else { return }
            let size = displayFontSize(for: view)
            if view.font.pointSize != size {
                let previous = view.font.pointSize
                view.font = .monospacedSystemFont(ofSize: size, weight: .regular)
                recordDisplay("font refit \(previous)->\(size)", view: view)
            }
        }

        /// Records the geometry that decides the sideways hint and the fitted text size.
        @MainActor func recordDisplay(_ message: String, view: TerminalView) {
            let state = parent.state
            let dims = view.getTerminal().getDims()
            let detail = "boundsW=\(view.bounds.width) contentW=\(view.contentSize.width)"
                + " offsetX=\(view.contentOffset.x) cols=\(dims.cols) cellW=\(dims.cols > 0 ? view.contentSize.width / CGFloat(dims.cols) : 0)"
                + " font=\(view.font.pointSize) owns=\(state.ownsControl) fit=\(parent.fitsToScreen)"
                + " awaiting=\(state.isAwaitingCheckpoint) inWindow=\(view.window != nil)"
            Task { await DiagnosticsLog.shared.record(category: "display", message, detail: detail) }
        }

        /// Recolors the terminal's default text and background for the device appearance.
        ///
        /// A checkpoint carries the server's colors, which are its theme's defaults, so the palette
        /// replaces them after `importedCheckpoint`. A color a program sets later with OSC 10 or 11
        /// stays until the next checkpoint, and the palette still recolors the other one. A
        /// terminal reset puts SwiftTerm's own defaults back, which are not a program's choice, so
        /// the palette applies again.
        @MainActor func applyAppearance(to view: TerminalView, importedCheckpoint: Bool = false) {
            // Also with the setting off, so turning it on later recolors this checkpoint.
            if importedCheckpoint { programColors.reset() }
            let palette = parent.palette
            guard palette != nil || appliedPalette != nil else { return }
            let keepsForeground = programColors.programSetForeground
            let keepsBackground = programColors.programSetBackground
            // Turning the setting off puts back the colors the view started with.
            let target = palette ?? .dark
            // Compared with the requested palette, not the target: turning the setting off while
            // the dark palette is on must still clear the reverse-video option.
            guard palette != appliedPalette
                    || (!keepsForeground && !TerminalAppearancePalette.sameColor(view.nativeForegroundColor, target.foreground))
                    || (!keepsBackground && view.nativeBackgroundColor.cgColor.alpha > 0)
            else { return }
            if !keepsForeground { view.nativeForegroundColor = target.foreground }
            if !keepsBackground {
                view.layer.backgroundColor = target.background.cgColor
                view.indicatorStyle = target.indicatorStyle
            }
            // Reverse video needs an opaque color for the clear default background.
            view.inverseDefaultBackgroundColor = palette?.background
            // SwiftTerm paints default-background cells clear over the layer's color. Setting it
            // again also makes SwiftTerm drop its cached text attributes and redraw in the new colors.
            view.nativeBackgroundColor = keepsBackground ? view.nativeBackgroundColor : .clear
            appliedPalette = palette
        }

        /// SwiftTerm clears its control modifier after it applies it to one key, so the
        /// bar's ctrl key must clear too.
        @MainActor func observeControlModifierReset(on view: TerminalView) {
            controlModifierObserver = NotificationCenter.default.addObserver(
                forName: .terminalViewControlModifierReset, object: view, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.parent.state.controlModifier = false }
            }
        }

        @MainActor func finishViewportCapture(from view: TerminalView) {
            isDismantled = true
            // Do not replace cached history with an empty view that never restored it.
            guard checkpointRevision >= 0 else { return }
            let state = parent.state
            if let revision = followOutputRevision, revision != state.followOutputRevision { view.followOutput() }
            let viewport = view.captureViewport()
            state.viewport = viewport
            state.isFollowingOutput = viewport.followsOutput
        }

        @MainActor func synchronizeViewport(from view: TerminalView) {
            guard !isDismantled else { return }
            parent.state.viewport = view.captureViewport()
            guard !viewportUpdatePending else { return }
            viewportUpdatePending = true
            Task { @MainActor [weak self, weak view] in
                guard let self else { return }
                defer { self.viewportUpdatePending = false }
                guard let view, !self.isDismantled else { return }
                let state = self.parent.state
                state.viewport = view.captureViewport()
                if state.isFollowingOutput != view.followsOutput { state.isFollowingOutput = view.followsOutput }
                if let canScrollSideways = TerminalScrollHint.showsHint(
                    contentWidth: view.contentSize.width, boundsWidth: view.bounds.width,
                    offsetX: view.contentOffset.x, isInWindow: view.window != nil
                ), state.showsHorizontalScrollHint != canScrollSideways {
                    state.showsHorizontalScrollHint = canScrollSideways
                    self.recordDisplay(canScrollSideways ? "sideways hint shown" : "sideways hint hidden", view: view)
                }
                let bracketed = view.getTerminal().bracketedPasteMode
                if state.bracketedPasteMode != bracketed { state.bracketedPasteMode = bracketed }
            }
        }

        @MainActor func requestNativeResize(from view: TerminalView) {
            guard parent.state.ownsControl, !parent.state.isAwaitingCheckpoint,
                  parent.requestsKeyboardFocus, !isDismantled else { return }
            pendingResize?.cancel()
            pendingResize = Task { @MainActor [weak self, weak view] in
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, let view, !Task.isCancelled, !self.isDismantled,
                      self.parent.state.ownsControl,
                      !self.parent.state.isAwaitingCheckpoint, self.parent.requestsKeyboardFocus,
                      let geometry = NativeTerminalResize(fitting: view),
                      geometry != self.lastRequestedNativeSize else { return }
                self.lastRequestedNativeSize = geometry
                self.parent.onNativeResize?(geometry)
            }
        }

        // The grid comes from the server. This device asks for a size through `requestNativeResize`.
        nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}

        nonisolated func setTerminalTitle(source: TerminalView, title: String) {}
        nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let value = Data(data)
            // Read now: the flags are set only while UIKit delivers a key to the view.
            let origin: ClipboardTerminalView.InputOrigin = Thread.isMainThread ? MainActor.assumeIsolated {
                (source as? ClipboardTerminalView)?.inputOrigin ?? .terminal
            } : .terminal
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Take control automatically: a view-only terminal sends focus reports too. Only
                // typing may ask for control.
                if self.parent.takesControlAutomatically, !self.parent.state.ownsControl {
                    switch origin {
                    case .typed: self.parent.onInput(value)
                    case .keyFollowUp: self.parent.onFollowUpInput?(value)
                    case .terminal: return
                    }
                    return
                }
                self.parent.onInput(value)
            }
        }
        nonisolated func scrolled(source: TerminalView, position: Double) {
            Task { @MainActor [weak self, weak source] in
                guard let source else { return }
                self?.synchronizeViewport(from: source)
            }
        }
        nonisolated func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let path = TerminalLinks.serverPath(link) {
                Task { @MainActor [weak self] in self?.parent.onOpenFile?(path) }
                return
            }
            guard let url = TerminalLinks.openableURL(link) else { return }
            Task { @MainActor [weak self] in
                if await TerminalLinks.isOnServer(url) { self?.parent.onOpenServerPage?(url) }
                else { await UIApplication.shared.open(url) }
            }
        }
        nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

extension Terminal {
    func tabPreviewText() -> String {
        let dimensions = getDims()
        let lines = (0..<dimensions.rows).map {
            getLine(row: $0)?.translateToString(trimRight: true, endCol: min(dimensions.cols, 64),
                                                skipNullCellsFollowingWide: true,
                                                characterProvider: getCharacter(for:)) ?? ""
        }
        return lines.drop(while: \.isEmpty).reversed().drop(while: \.isEmpty).prefix(6)
            .reversed().joined(separator: "\n")
    }
}

enum TerminalLinks {
    /// Only web and mail links open from terminal text. Anything else stays in
    /// the terminal, so a printed custom scheme cannot launch another app.
    static func openableURL(_ link: String) -> URL? {
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased(),
              ["http", "https", "mailto"].contains(scheme) else { return nil }
        return url
    }

    /// Whether only the terminal's server can reach the page, so this device must not open it itself.
    /// Whether the terminal's server has to load this page: its own addresses, and names that this
    /// device cannot find or that lead to a private network.
    static func isOnServer(_ url: URL, resolve: RemoteNameResolver = RemoteNames.system) async -> Bool {
        guard let host = url.host(percentEncoded: false) else { return false }
        return await RemoteLoopback.placement(of: host, resolve: resolve) == .server
    }

    /// The file on the terminal's server that a link names, or nil when it names none. Anything
    /// without a scheme is a path there.
    static func serverPath(_ link: String) -> String? {
        let value = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.hasPrefix("/") { return value }
        guard let scheme = URLComponents(string: value)?.scheme else { return value }
        guard scheme.lowercased() == "file", let url = URL(string: value), !url.path.isEmpty else { return nil }
        return url.path
    }
}

private struct TerminalAccessoryBar: View {
    let state: TerminalSurfaceState
    let send: (Data) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                key("esc", [0x1b])
                controlKey
                key("ctrl-c", [0x03])
                key("tab", [0x09])
                text("~")
                text("|")
                text("/")
                text("-")
                arrow("↑", 0x41)
                arrow("↓", 0x42)
                arrow("←", 0x44)
                arrow("→", 0x43)
                functionKeys
                Button("Paste") {
                    if let text = UIPasteboard.general.string { send(Data(text.utf8)) }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(8)
        }
        .background(.bar)
    }

    /// A sticky modifier: SwiftTerm applies it to the next key typed on the keyboard.
    @ViewBuilder private var controlKey: some View {
        let isOn = state.controlModifier
        Button("ctrl") { state.controlModifier.toggle() }
            .fontWeight(isOn ? .bold : .regular)
            .background(Capsule().fill(isOn ? Color.accentColor.opacity(0.35) : .clear))
            .accessibilityLabel("Control modifier")
            .accessibilityValue(isOn ? "On" : "Off")
            .accessibilityIdentifier("terminal-key-ctrl")
    }

    private var functionKeys: some View {
        Menu("Fn") {
            ForEach(Self.functionKeySequences, id: \.title) { entry in
                Button(entry.title) { send(Data(entry.bytes)) }
                    .accessibilityLabel("Send \(entry.title)")
            }
        }
        .accessibilityLabel("Function keys")
    }

    /// xterm sequences, the same ones SwiftTerm's own accessory sends.
    private static let functionKeySequences: [(title: String, bytes: [UInt8])] = [
        ("F1", [0x1b, 0x4f, 0x50]), ("F2", [0x1b, 0x4f, 0x51]),
        ("F3", [0x1b, 0x4f, 0x52]), ("F4", [0x1b, 0x4f, 0x53]),
        ("F5", Array("\u{1b}[15~".utf8)), ("F6", Array("\u{1b}[17~".utf8)),
        ("F7", Array("\u{1b}[18~".utf8)), ("F8", Array("\u{1b}[19~".utf8)),
        ("F9", Array("\u{1b}[20~".utf8)), ("F10", Array("\u{1b}[21~".utf8)),
    ]

    private func key(_ title: String, _ bytes: [UInt8]) -> some View {
        Button(title) { send(Data(bytes)) }.accessibilityLabel("Send \(title)")
    }

    /// Printable keys go through SwiftTerm's text input, which applies the negotiated keyboard
    /// protocol and keeps its composition state correct.
    private func text(_ character: String) -> some View {
        Button(character) {
            if let view = state.keyInput as? ClipboardTerminalView {
                view.typeFromAccessory(character)
            } else if let view = state.keyInput {
                view.insertTextFromAccessory(character)
            } else {
                send(Data(character.utf8))
            }
        }
        .accessibilityLabel("Send \(character)")
    }

    /// Applications that turn on application-cursor mode (DECCKM) expect `ESC O` arrows.
    private func arrow(_ title: String, _ final: UInt8) -> some View {
        Button(title) {
            let applicationCursor = state.keyInput?.getTerminal().applicationCursor ?? false
            send(Data([0x1b, applicationCursor ? 0x4f : 0x5b, final]))
        }
        .accessibilityLabel("Send \(title)")
        // A held arrow repeats only with control. On a view-only terminal a repeat would start
        // another takeover after a failed one, without a new press.
        .buttonRepeatBehavior(state.ownsControl ? .enabled : .disabled)
    }
}

struct TerminalActionsView: View {
    let scene: SceneModel
    let route: TerminalRoute
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var running: [String]?
    @State private var tabIndex = 0
    @State private var isSendingImage = false
    @State private var newSplit: NewTabRequest?

    init(scene: SceneModel, route: TerminalRoute) {
        self.scene = scene
        self.route = route
        _title = State(initialValue: route.title)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Control") {
                    if let surface {
                        Text(surface.ownsControl ? "You have control." : "This terminal is view only.")
                            .foregroundStyle(.secondary)
                        if surface.isControlRequestPending {
                            ProgressView("Requesting control")
                        } else if surface.ownsControl {
                            Button("Release control") {
                                Task { await scene.requestControl(.release, route: surface.route) }
                            }
                        } else if surface.controllerConnectionID == nil {
                            Button("Take control") {
                                Task { await scene.requestControl(.acquire, route: surface.route) }
                            }
                        } else {
                            Button("Take control") {
                                Task { await scene.requestControl(.takeover, route: surface.route) }
                            }
                            Text("Taking control makes the other device view only.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Open this terminal before requesting control.")
                            .foregroundStyle(.secondary)
                    }
                }
                Section("Tab") {
                    if let note = scene.account?.agentResumeNote(forTab: route.tabID) {
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("agent-resume-note")
                    }
                    TextField("Title", text: $title)
                    Button("Rename") {
                        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        let tabID = route.tabID
                        Task { await edit { try $0.updateTab(tabID) { $0.customTitle = value } } }
                    }
                    .disabled(!RenameRule.accepts(title))
                    Stepper("Position \(tabIndex + 1)", value: $tabIndex, in: 0...max(0, ownTabs.count - 1))
                        // Starting anywhere else would move the tab when the button is pressed unchanged.
                        .onAppear { tabIndex = ownTabs.firstIndex { $0.id.rawValue == route.tabID } ?? 0 }
                    Button("Move to position") {
                        let tabID = route.tabID
                        let index = tabIndex
                        Task { await edit { try $0.reorderTab(tabID, to: index) } }
                    }
                    Menu("Move to group") {
                        ForEach(Array(destinationGroups.enumerated()), id: \.element.id) { index, group in
                            Button("Group \(index + 1)") {
                                let tabID = route.tabID
                                let groupID = group.id.rawValue
                                Task { await edit { try $0.moveTab(tabID, toGroup: groupID) } }
                            }
                        }
                    }
                    Menu("Split tab") {
                        ForEach([PaneEdge.left, .right, .top, .bottom], id: \.self) { edge in
                            Button(String(describing: edge).capitalized) {
                                let tabID = route.tabID
                                let groupID = route.groupID
                                let newGroup = UUID().uuidString
                                let split = UUID().uuidString
                                Task {
                                    await edit {
                                        try $0.splitTab(tabID, beside: groupID, edge: edge,
                                                        newGroupID: newGroup, splitID: split)
                                    }
                                }
                            }
                        }
                    }
                    Menu("New split") {
                        ForEach([PaneEdge.left, .right, .top, .bottom], id: \.self) { edge in
                            Button(String(describing: edge).capitalized) {
                                newSplit = NewTabRequest(
                                    kind: .terminal, groupID: TabGroupID(rawValue: route.groupID),
                                    workspaceID: WorkspaceID(rawValue: route.workspaceID), splitEdge: edge)
                            }
                        }
                    }
                    Button("Close tab", role: .destructive) { Task { await close(confirmed: false) } }
                }
                if let surface {
                    Section {
                        Button("Find in terminal", systemImage: "magnifyingglass") {
                            surface.isFinding = true
                            dismiss()
                        }
                    }
                    Section("Text size") {
                        Stepper("Text size: \(Int(surface.fontSize))", onIncrement: {
                            surface.fontSize = min(28, surface.fontSize + 1)
                        }, onDecrement: {
                            surface.fontSize = max(8, surface.fontSize - 1)
                        })
                        Button("Reset text size") { surface.fontSize = 13 }
                    }
                }
                Section("Paste image") {
                    TerminalImageUploadControls(scene: scene, route: route, isUploading: $isSendingImage)
                }
            }
            .navigationTitle("Terminal actions")
            .toolbar { Button("Done") { dismiss() }.disabled(isSendingImage) }
            .interactiveDismissDisabled(isSendingImage)
            .serverChooser($newSplit, account: scene.account) { request, serverID in
                Task { await create(request, on: serverID) }
            }
            .closeConfirmation($running, title: "Close active terminal?") {
                Task { await close(confirmed: true) }
            }
        }
    }

    private var surface: TerminalSurfaceState? { scene.terminalStates[route.id] }

    private func create(_ request: NewTabRequest, on serverID: String) async {
        do {
            _ = try await scene.createTab(request.kind, in: request.groupID, of: request.workspaceID,
                                          on: serverID, splitting: request.splitEdge)
            dismiss()
        } catch { scene.errorMessage = error.localizedDescription }
    }

    private var ownTabs: [RemoteTabProjection] {
        scene.projection?.workspaces.first(where: { $0.id.rawValue == route.workspaceID })?
            .groups.first(where: { $0.id.rawValue == route.groupID })?.tabs ?? []
    }

    private var destinationGroups: [RemoteTabGroupProjection] {
        scene.projection?.workspaces.first(where: { $0.id.rawValue == route.workspaceID })?
            .groups.filter { $0.id.rawValue != route.groupID } ?? []
    }

    private func edit(_ change: @escaping @Sendable (inout AccountLayout) throws -> Void) async {
        do {
            guard let account = scene.account else { throw AccountModelError.notConnected }
            try await account.edit(change)
        } catch { scene.errorMessage = error.localizedDescription }
    }

    private func close(confirmed: Bool) async {
        do {
            switch try await scene.closeTab(TabID(rawValue: route.tabID), confirmed: confirmed) {
            case .closed: dismiss()
            case let .needsConfirmation(names): running = names
            }
        } catch { scene.errorMessage = error.localizedDescription }
    }
}

@MainActor
final class ClipboardTerminalView: TerminalView {
    var onPasteImage: ((Data) -> Void)?
    var onToggleMaximise: (() -> Void)?
    var onLayoutGeometryChanged: ((TerminalView) -> Void)?
    var onWidthChanged: ((TerminalView) -> Void)?
    var canMaximise = false
    var clipboard: UIPasteboard = .general
    private var lastLayoutGeometry: TerminalImageGeometry?
    private var lastLayoutWidth: CGFloat?

    /// `TerminalView` is a `UIScrollView`, and UIKit rewinds the active scroll view to the top when
    /// the status bar is tapped. A tap anywhere near the title then threw the scrollback back to
    /// its first line, and the next write scrolled it down again. Live output is not a document
    /// with a top worth returning to, so this view never offers itself for that gesture.
    override init(frame: CGRect) {
        super.init(frame: frame)
        scrollsToTop = false
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        scrollsToTop = false
    }

    /// True while UIKit delivers a typed key or text, so the input it sends can be told apart
    /// from the focus reports the terminal sends by itself.
    private(set) var isDeliveringTypedInput = false
    /// Hardware keys that are down. SwiftTerm sends their repeats from a timer.
    private var keysDown = Set<UIKeyboardHIDUsage>()
    private var isEndingPresses = false

    enum InputOrigin { case typed, keyFollowUp, terminal }

    /// Where the input the view sends right now comes from.
    var inputOrigin: InputOrigin {
        if isDeliveringTypedInput { return .typed }
        if isEndingPresses || !keysDown.isEmpty { return .keyFollowUp }
        return .terminal
    }

    private func deliveringTypedInput(_ body: () -> Void) {
        let previous = isDeliveringTypedInput
        isDeliveringTypedInput = true
        defer { isDeliveringTypedInput = previous }
        body()
    }

    override func insertText(_ text: String) {
        deliveringTypedInput { super.insertText(text) }
    }

    /// The software keyboard's autocorrect and replacement edits are typing too.
    override func replace(_ range: UITextRange, withText text: String) {
        deliveringTypedInput { super.replace(range, withText: text) }
    }

    /// A key bar key is typed by the person, the same as the keyboard.
    func typeFromAccessory(_ text: String) {
        deliveringTypedInput { insertTextFromAccessory(text) }
    }

    override func deleteBackward() {
        deliveringTypedInput { super.deleteBackward() }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses { if let key = press.key { keysDown.insert(key.keyCode) } }
        deliveringTypedInput { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        endingPresses(presses) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        endingPresses(presses) { super.pressesCancelled(presses, with: event) }
    }

    private func endingPresses(_ presses: Set<UIPress>, _ body: () -> Void) {
        isEndingPresses = true
        body()
        isEndingPresses = false
        for press in presses { if let key = press.key { keysDown.remove(key.keyCode) } }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width != lastLayoutWidth {
            lastLayoutWidth = bounds.width
            onWidthChanged?(self)
        }
        guard let onLayoutGeometryChanged else { return }
        let geometry = imageRenderingGeometry
        guard geometry != lastLayoutGeometry else { return }
        lastLayoutGeometry = geometry
        onLayoutGeometryChanged(self)
    }

    override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []
        let paste = UIKeyCommand(input: "v", modifierFlags: .command, action: #selector(paste(_:)))
        paste.wantsPriorityOverSystemBehavior = true
        commands.append(paste)
        if canMaximise {
            let maximise = UIKeyCommand(input: "\r", modifierFlags: [.command, .shift], action: #selector(toggleMaximise(_:)))
            maximise.wantsPriorityOverSystemBehavior = true
            commands.append(maximise)
        }
        return commands
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(toggleMaximise(_:)) { return canMaximise }
        if action == #selector(paste(_:)) { return acceptsUserInput }
        return super.canPerformAction(action, withSender: sender)
    }

    @objc private func toggleMaximise(_ sender: Any?) { onToggleMaximise?() }

    override func paste(_ sender: Any?) {
        guard acceptsUserInput else { return }
        if let text = clipboard.string, !text.isEmpty {
            // A paste is the person's input, the same as typing it. It arrives as one send, so a
            // takeover holds or drops the whole paste, never an opening delimiter on its own.
            deliveringTypedInput { super.paste(sender) }
        } else if clipboard.hasImages, let image = clipboard.image,
           let data = image.pngData() {
            onPasteImage?(data)
        } else {
            super.paste(sender)
        }
    }
}

struct TerminalImageUploadSheet: View {
    let scene: SceneModel
    let route: TerminalRoute
    @Environment(\.dismiss) private var dismiss
    @State private var isUploading = false

    var body: some View {
        NavigationStack {
            Form {
                Section(route.title) {
                    TerminalImageUploadControls(scene: scene, route: route, isUploading: $isUploading)
                }
            }
            .navigationTitle("Upload image")
            .toolbar { Button("Done") { dismiss() }.disabled(isUploading) }
            .interactiveDismissDisabled(isUploading)
        }
    }
}

private struct TerminalImageUploadControls: View {
    let scene: SceneModel
    let route: TerminalRoute
    @Binding var isUploading: Bool
    @State private var imageItem: PhotosPickerItem?
    @State private var isCancelling = false
    @State private var imageTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var status: String?

    private var surface: TerminalSurfaceState? { scene.terminalStates[route.id] }
    private var isOnline: Bool {
        scene.serverProblem(route.serverID) == nil && surface?.isAwaitingCheckpoint == false
    }
    private var canPaste: Bool { isOnline && surface?.ownsControl == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PhotosPicker(selection: $imageItem, matching: .images, preferredItemEncoding: .compatible) {
                Label("Choose image", systemImage: "photo.badge.plus")
            }
            .disabled(!canPaste || isUploading)
            .accessibilityIdentifier("choose-terminal-image")
            if !isOnline {
                Text("Reconnect to this terminal before uploading an image.").foregroundStyle(.secondary)
            } else if surface?.ownsControl != true, let surface {
                Button("Take control") {
                    Task { await scene.requestControl(surface.controllerConnectionID == nil ? .acquire : .takeover,
                                                      route: surface.route) }
                }
                .disabled(surface.isControlRequestPending)
                Text("Terminal control is required to paste the image.").font(.footnote)
            }
            if isUploading {
                ProgressView(isCancelling ? "Cancelling upload…" : "Uploading image…")
                Button("Cancel upload", role: .destructive) {
                    isCancelling = true
                    imageTask?.cancel()
                }
                .disabled(isCancelling)
            }
            if let errorMessage { Text(errorMessage).foregroundStyle(.red).accessibilityIdentifier("image-upload-error") }
            if let controlError = scene.errorMessage, controlError != errorMessage {
                Text(controlError).foregroundStyle(.red)
            }
            if let status { Text(status).foregroundStyle(.secondary) }
            Text("Images are copied to the terminal's server and their path is typed into the terminal. Large photos are resized and HEIC photos are converted automatically. No Return is sent.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .onChange(of: imageItem) { _, item in
            guard let item else { return }
            guard !isUploading else { imageItem = nil; return }
            // Take the gate before starting the task so repeated selection callbacks cannot upload twice.
            isUploading = true
            errorMessage = nil
            status = nil
            imageTask = Task { @MainActor in
                defer { isUploading = false; isCancelling = false; imageItem = nil; imageTask = nil }
                do {
                    let loadedData = try await item.loadTransferable(type: Data.self)
                    try Task.checkCancellation()
                    guard let data = loadedData else {
                        throw NSError(domain: "MyTermImagePaste", code: 2,
                                      userInfo: [NSLocalizedDescriptionKey: "The selected photo could not be loaded. Choose another image."])
                    }
                    try Task.checkCancellation()
                    try await scene.pasteImage(data, route: route)
                    status = "Image path typed into the terminal. Check the terminal to confirm the agent accepted it."
                } catch {
                    if error is CancellationError || Task.isCancelled {
                        status = "Upload cancelled. Check the terminal before trying again; text already typed cannot be undone."
                    } else { errorMessage = error.localizedDescription }
                }
            }
        }
        .onDisappear { imageTask?.cancel() }
    }
}
