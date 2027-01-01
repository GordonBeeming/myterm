import Foundation
import MyTermCore
import MyTermRemote
import MyTermUI
import Observation
import SwiftTerm

@MainActor
@Observable
final class TerminalSurfaceState {
    enum RenderUpdate: Equatable {
        case output(Data)
        case geometry(columns: Int, rows: Int)
    }

    var route: TerminalRoute
    var isFollowingOutput = true
    var followOutputRevision = 0
    var showsHorizontalScrollHint = false
    var bracketedPasteMode = false
    var isFinding = false
    @ObservationIgnored var viewport: TerminalViewportState?
    @ObservationIgnored var lastPreviewText: String?

    func resumeFollowingOutput() {
        isFollowingOutput = true
        followOutputRevision += 1
    }
    private(set) var nativeCheckpointSequence: UInt64?
    @ObservationIgnored var inputDoubt = TerminalInputDoubt()
    /// Shown quietly in the pane until dismissed. Nothing is ever sent again on the person's behalf.
    var inputNotice: String?
    /// Set while `checkpoint` is the server's screen, which is a different format from the
    /// snapshot this device takes of its own terminal to compact output.
    private(set) var serverScreenSequence: UInt64?
    private(set) var nativeController: NativeTerminalWire.Controller?
    @ObservationIgnored private var nextNativeRecovery: ContinuousClock.Instant? = .now

    func presentNativeCheckpoint(_ bytes: Data, sequence: UInt64, generation: UUID) {
        checkpoint = bytes
        self.sequence = sequence
        self.generation = generation
        nativeCheckpointSequence = sequence
        serverScreenSequence = sequence
        renderUpdates.removeAll()
        bufferedOutputBytes = 0
        checkpointRevision += 1
        isAwaitingCheckpoint = true
        restoreFailure = nil
        clearControl()
    }

    /// Replaces what the view shows with `checkpoint`.
    func restoreScreen(into view: TerminalView) throws {
        guard let checkpoint else { return }
        // The server's screen is JSON; this device's own snapshot is a property list.
        if checkpoint.first == UInt8(ascii: "{"), let serverScreenSequence {
            try view.importWezTermCheckpoint(checkpoint, expectedSequence: serverScreenSequence,
                                             adoptingServerGeometry: true)
        } else {
            try view.getTerminal().importCheckpoint(checkpoint)
            try view.invalidateAfterCheckpointImport()
        }
    }

    func finishNativeCheckpoint(ownClient: UUID, now: ContinuousClock.Instant = .now) {
        isAwaitingCheckpoint = false
        if nextNativeRecovery == nil {
            // A checkpoint that repeatedly falls behind immediately after import needs an explicit retry.
            nextNativeRecovery = now.advanced(by: .seconds(5))
        }
        if let nativeController { applyNativeControl(nativeController, ownClient: ownClient) }
    }

    func beginNativeCheckpointAcknowledgment(revision: Int) -> UInt64? {
        guard checkpointRevision == revision, let sequence = nativeCheckpointSequence else { return nil }
        nativeCheckpointSequence = nil
        return sequence
    }

    private var nativeControlRequested = false
    /// The controller revision this device held when its connection was lost. Control comes back
    /// with the connection unless someone else took it meanwhile.
    private var lostControlRevision: UInt64?
    /// The server has no record of the lease this device held, so it has to be asked for again.
    private(set) var needsControlBack = false

    /// This device started the session, so the lease the server reports is one it asked for.
    func expectLaunchControl() { nativeControlRequested = true }

    func beginNativeControlRequest(take: Bool) {
        nativeControlRequested = take
        lostControlRevision = nil
        needsControlBack = false
        if !take { ownsControl = false }
        beginUserControlRequest()
    }

    func nativeControlWasDenied() {
        nativeControlRequested = false
        lostControlRevision = nil
        needsControlBack = false
        ownsControl = false
        heldInput.drop()
    }

    func applyNativeControl(_ controller: NativeTerminalWire.Controller, ownClient: UUID, rejected: Bool = false) {
        if rejected { nativeControlWasDenied() }
        if let held = lostControlRevision {
            if controller.owner == ownClient {
                nativeControlRequested = true
                lostControlRevision = nil
            } else if controller.owner == nil, controller.revision <= held {
                // A server that started over counts from the beginning again.
                lostControlRevision = nil
                needsControlBack = true
            } else {
                lostControlRevision = nil
            }
        }
        nativeController = controller
        controllerConnectionID = controller.owner
        holdsLease = controller.owner == ownClient && controller.ownerConnected
        ownsControl = nativeControlRequested && !isAwaitingCheckpoint && holdsLease
        isControlRequestPending = false
    }

    @discardableResult
    func suspendNativeForCheckpoint(now: ContinuousClock.Instant = .now) -> Bool {
        nativeCheckpointSequence = nil
        isAwaitingCheckpoint = true
        restoreFailure = nil
        ownsControl = false
        isControlRequestPending = false
        // A second gap before the replacement checkpoint is acknowledged needs an explicit retry.
        let ready = nextNativeRecovery
        nextNativeRecovery = nil
        return ready.map { now >= $0 } ?? false
    }

    func appendNativeOutput(_ bytes: Data) throws {
        try appendNativeUpdate(.output(bytes), cost: bytes.count + MemoryLayout<RenderUpdate>.stride)
    }

    func appendNativeGeometry(columns: Int, rows: Int) throws {
        guard (2...1_000).contains(columns), (1...1_000).contains(rows), columns * rows <= 262_144 else {
            throw RemoteError.invalidMessage
        }
        try appendNativeUpdate(.geometry(columns: columns, rows: rows), cost: MemoryLayout<RenderUpdate>.stride)
    }

    private func appendNativeUpdate(_ update: RenderUpdate, cost: Int) throws {
        guard sequence < UInt64.max, cost <= Self.maximumBufferedOutputBytes - bufferedOutputBytes else {
            throw RemoteError.terminalOutputBehind
        }
        sequence += 1
        renderUpdates.append(update)
        bufferedOutputBytes += cost
        outputRevision += 1
    }

    var checkpoint: Data?
    var checkpointRevision = 0
    static let maximumBufferedOutputBytes = 4 * 1_024 * 1_024
    private(set) var renderUpdates: [RenderUpdate] = []
    private(set) var bufferedOutputBytes = 0
    var outputRevision = 0
    var generation: UUID?
    var sequence: UInt64 = 0
    var controllerConnectionID: UUID?
    /// Whether the server's last word was that this device holds the lease. Kept across a buffer
    /// resync so control comes back with the checkpoint instead of being lost.
    private(set) var holdsLease = false
    var ownsControl = false
    private(set) var isControlRequestPending = false
    var fontSize: CGFloat = 13
    /// Take control automatically: keys typed on this view-only terminal while its takeover is in flight.
    @ObservationIgnored private(set) var heldInput = HeldInput<Data>()
    /// The key bar's sticky ctrl. The terminal view applies it to the next typed key, then clears it.
    var controlModifier = false
    /// The live terminal view, while one is on screen. The key bar types through it so that
    /// keys follow the emulator's current modes.
    @ObservationIgnored weak var keyInput: TerminalView?
    private(set) var isAwaitingCheckpoint = true
    /// Why this terminal is not showing anything, when the answer is not "a checkpoint is on its
    /// way". Set when the server reports an attach it cannot complete, or when a restore runs out of
    /// time. The pane shows this instead of a progress message, because nothing is in flight.
    private(set) var restoreFailure: String?
    var authoritativeColumns = 80
    var authoritativeRows = 24
    var gridRevision = 0

    init(route: TerminalRoute) { self.route = route }

    private var failedCompactionRevision: Int?

    var needsOutputCompaction: Bool {
        bufferedOutputBytes >= 1_024 * 1_024 && !isAwaitingCheckpoint
            && failedCompactionRevision != checkpointRevision
    }

    func recordCompactionFailure() {
        failedCompactionRevision = checkpointRevision
    }

    @discardableResult
    func compactRenderedOutput(checkpoint: Data, sequence: UInt64, revision: Int) -> Bool {
        guard !isAwaitingCheckpoint, self.sequence == sequence, checkpointRevision == revision else { return false }
        self.checkpoint = checkpoint
        serverScreenSequence = nil
        renderUpdates.removeAll()
        bufferedOutputBytes = 0
        checkpointRevision += 1
        return true
    }

    func nativeConnectionInterrupted() {
        if nativeControlRequested, holdsLease { lostControlRevision = nativeController?.revision }
        nativeControlRequested = false
        nativeCheckpointSequence = nil
        nativeController = nil
        isAwaitingCheckpoint = true
        clearControl()
    }

    func prepareForReattachment() {
        nextNativeRecovery = .now
        restoreFailure = nil
        nativeConnectionInterrupted()
    }

    func recordRestoreFailure(_ reason: String) {
        restoreFailure = reason
    }

    func clearRestoreFailure() {
        restoreFailure = nil
    }

    /// - Parameter supersedesHeldInput: an explicit Take control, Take over or Release. Keys held
    ///   for an earlier automatic request are dropped, because their deadline belongs to that request.
    func beginUserControlRequest(requestID: UUID? = nil, supersedesHeldInput: Bool = false) {
        isControlRequestPending = true
        controlRequestSerial &+= 1
        pendingControlRequestID = requestID
        if supersedesHeldInput { heldInput.drop() }
    }

    /// The relay request ID of the control request in flight, so a denial ends only that request.
    @ObservationIgnored private(set) var pendingControlRequestID: UUID?

    /// Counts control requests, so a timeout acts only on the request it was started for.
    @ObservationIgnored private(set) var controlRequestSerial = 0

    /// The request `serial` got no grant in time: stop waiting, and drop the keys held for it.
    /// A control update that does not answer the request can clear the pending flag first, so
    /// only the serial and a grant decide.
    func expireControlRequest(serial: Int) {
        // Holding the lease is the grant, including while a resync has control suspended.
        guard serial == controlRequestSerial, !holdsLease else { return }
        nativeControlWasDenied()
        isControlRequestPending = false
        heldInput.drop()
    }

    /// Take control automatically: whether a terminal this device just opened asks for control.
    var takesControlOnView: Bool {
        !ownsControl && !isControlRequestPending && !isAwaitingCheckpoint && restoreFailure == nil
    }

    func controlRequestFailed() {
        isControlRequestPending = false
        pendingControlRequestID = nil
        heldInput.drop()
    }

    /// The server denied the request `requestID`. A denial of any other request changes nothing here.
    func controlRequestFailed(requestID: UUID) {
        guard requestID == pendingControlRequestID else { return }
        controlRequestFailed()
    }

    enum TypedInputOutcome: Equatable {
        /// This device has control: send these bytes, which include any input held for the takeover.
        case send(Data)
        /// The first key on a view-only terminal: ask for control. The key waits for the answer.
        case requestControl(attempt: Int)
        case held
        case dropped
    }

    /// Take control automatically. A key typed while another device has control is held, and the
    /// first one asks for control. Nothing typed here reaches the terminal before the server accepts.
    func receiveTypedInput(_ data: Data, asksForControl: Bool = true) -> TypedInputOutcome {
        if ownsControl, !isAwaitingCheckpoint {
            return .send(heldInput.release().reduce(into: Data()) { $0.append($1) } + data)
        }
        guard !isAwaitingCheckpoint, restoreFailure == nil else { return .dropped }
        guard asksForControl || heldInput.isHolding else { return .dropped }
        switch heldInput.hold(data) {
        case .requestControl: return .requestControl(attempt: heldInput.attempt)
        case .held: return .held
        case .dropped: return .dropped
        }
    }

    /// The held input, once, after the server accepted the takeover.
    func releaseAcceptedInput() -> Data? {
        guard heldInput.isHolding, ownsControl, !isAwaitingCheckpoint else { return nil }
        return heldInput.release().reduce(into: Data()) { $0.append($1) }
    }

    func dropHeldInput(attempt: Int) {
        heldInput.drop(attempt: attempt)
    }

    func clearControl() {
        controllerConnectionID = nil
        holdsLease = false
        ownsControl = false
        isControlRequestPending = false
        heldInput.drop()
    }
}

