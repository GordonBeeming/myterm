import Foundation
import ImageIO
import UniformTypeIdentifiers
import MyTermCore
import MyTermRemote
import XCTest
import UIKit
@testable import MyTermCompanion

private final class TestSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

private actor VisibilityEventRecorder {
    private var values: [String] = []
    func append(_ value: String) { values.append(value) }
    func snapshot() -> [String] { values }
}

@MainActor
final class SceneStateTests: XCTestCase {
    func testSceneReleasesSynchronouslyInsideTaskLocalScope() {
        weak var releasedScene: SceneModel?
        SceneLifetimeContext.$marker.withValue(1) {
            autoreleasepool {
                let scene = SceneModel()
                releasedScene = scene
                XCTAssertNotNil(releasedScene)
            }
        }
        XCTAssertNil(releasedScene)
    }

    func testForegroundReconnectWaitsForHostAuthenticationBeforeAttaching() {
        let scene = SceneModel()
        let relayConnection = UUID()
        scene.connectionID = relayConnection
        for phase in [ConnectionPhase.transportOnline, .authenticating] {
            scene.connectionPhase = phase
            XCTAssertNil(scene.terminalAttachmentConnectionID,
                         "A relay connection cannot attach a terminal before the Mac handshake completes")
        }
        let waitingIdentity = scene.terminalAttachmentConnectionID
        scene.connectionPhase = .online
        XCTAssertEqual(scene.terminalAttachmentConnectionID, relayConnection)
        XCTAssertNotEqual(scene.terminalAttachmentConnectionID, waitingIdentity,
                          "Finishing authentication must restart the terminal view's attachment task")
    }

    func testReturningToATerminalScreenRestoresBothVisiblePanes() {
        let scene = SceneModel()
        let connectionID = testConnection()
        let primary = testTerminalRoute(connectionID: connectionID)
        let secondary = testTerminalRoute(connectionID: connectionID)
        scene.secondaryTerminal = secondary
        scene.terminalStates.removeAll()

        XCTAssertEqual(scene.terminalScreenRoutes(primary, includesSecondary: true), [primary, secondary])
        XCTAssertEqual(scene.terminalScreenRoutes(primary, includesSecondary: false), [primary])
        scene.secondaryTerminal = primary
        XCTAssertEqual(scene.terminalScreenRoutes(primary, includesSecondary: true), [primary])
    }

    func testCancelledUploadCancelsDetachedImagePreparation() async throws {
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }
        let data = try XCTUnwrap(photo.pngData())
        let work = Task { try await CompanionImagePreparation.prepareForUpload(data) }
        work.cancel()
        do {
            _ = try await work.value
            XCTFail("Cancelled preparation must not return an image")
        } catch is CancellationError {
            // Cancellation reaches the worker before even a small photo is prepared.
        }
    }

    func testImagePreparationPreservesPNGAndJPEGAndRejectsInvalidOrOversizedData() throws {
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }
        let png = try XCTUnwrap(photo.pngData())
        let jpeg = try XCTUnwrap(photo.jpegData(compressionQuality: 0.8))
        XCTAssertEqual(try CompanionImagePreparation.prepare(png).data, png)
        XCTAssertEqual(try CompanionImagePreparation.prepare(jpeg).data, jpeg)
        XCTAssertThrowsError(try CompanionImagePreparation.prepare(Data("not an image".utf8)))
        XCTAssertThrowsError(try CompanionImagePreparation.prepare(Data()))
        var oversized = png
        oversized.append(Data(repeating: 0, count: RemoteImageChunkPayload.maximumTotalBytes))
        let resized = try CompanionImagePreparation.prepare(oversized)
        XCTAssertEqual(resized.contentType, .png, "Resizing must retain PNG transparency")
        XCTAssertLessThanOrEqual(resized.data.count, RemoteImageChunkPayload.maximumTotalBytes)
        XCTAssertThrowsError(try CompanionImagePreparation.prepare(Data(repeating: 0, count: 32 * 1_024 * 1_024 + 1)))
    }

    func testDetailedLargeJPEGIsCompressedUntilItFitsTheUploadLimit() throws {
        let size = 3500
        var pixels = Data(count: size * size * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let words = buffer.bindMemory(to: UInt64.self)
            var seed: UInt64 = 0x123456789abcdef
            for index in words.indices {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                words[index] = seed | 0xff000000ff000000
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        let image = try XCTUnwrap(CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let jpeg = try XCTUnwrap(UIImage(cgImage: image).jpegData(compressionQuality: 0.95))
        XCTAssertLessThanOrEqual(jpeg.count, 32 * 1_024 * 1_024)
        XCTAssertGreaterThan(jpeg.count, RemoteImageChunkPayload.maximumTotalBytes)
        let prepared = try CompanionImagePreparation.prepare(jpeg)
        XCTAssertEqual(prepared.contentType, .jpeg)
        XCTAssertLessThanOrEqual(prepared.data.count, RemoteImageChunkPayload.maximumTotalBytes)
        XCTAssertNotNil(UIImage(data: prepared.data))
    }

    func testPhotoPickerHEICIsConvertedToAcceptedJPEG() throws {
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = true
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(photo.cgImage), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let prepared = try CompanionImagePreparation.prepare(data as Data)
        XCTAssertEqual(prepared.contentType, .jpeg)
        XCTAssertTrue(prepared.data.starts(with: [0xff, 0xd8, 0xff]))
        XCTAssertNotNil(UIImage(data: prepared.data))
    }

    func testClipboardImagePasteRequiresControlAndUsesPNG() throws {
        let view = ClipboardTerminalView(frame: .zero)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        let clipboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: clipboard.name) }
        view.clipboard = clipboard
        clipboard.image = image
        var pasted: Data?
        view.onPasteImage = { pasted = $0 }
        view.acceptsUserInput = false
        view.paste(nil)
        XCTAssertNil(pasted)
        view.acceptsUserInput = true
        view.paste(nil)
        XCTAssertTrue(pasted?.starts(with: [0x89, 0x50, 0x4e, 0x47]) == true)
        pasted = nil
        clipboard.items = [["public.utf8-plain-text": "text with a preview",
                            "public.png": try XCTUnwrap(image.pngData())]]
        view.paste(nil)
        XCTAssertNil(pasted)

        view.canMaximise = true
        let command = view.keyCommands?.first { $0.input == "\r" && $0.modifierFlags == [.command, .shift] }
        XCTAssertTrue(command?.wantsPriorityOverSystemBehavior == true)
        XCTAssertTrue(view.canPerformAction(try XCTUnwrap(command?.action), withSender: nil))
    }

    func testRenderedOutputCompactionRejectsStaleRenderAndPreservesControl() async throws {
        let route = testTerminalRoute(connectionID: testConnection())
        let state = TerminalSurfaceState(route: route)
        let generation = UUID()
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(), sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(transferID: UUID(), generation: generation, sequence: 0,
                chunkIndex: 0, chunkCount: 1, totalBytes: 1, bytes: Data([1])))
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        let revision = state.checkpointRevision
        XCTAssertTrue(state.append(output: OutputParameters(generation: generation, sequence: 1, bytes: Data([2]))))
        state.ownsControl = true
        XCTAssertFalse(state.compactRenderedOutput(checkpoint: Data([3]), sequence: 0, revision: revision))
        XCTAssertEqual(state.bufferedOutputBytes, 1)
        XCTAssertTrue(state.compactRenderedOutput(checkpoint: Data([3]), sequence: 1, revision: revision))
        XCTAssertTrue(state.ownsControl)
        XCTAssertFalse(state.isAwaitingCheckpoint)
        XCTAssertEqual(state.bufferedOutputBytes, 0)
        XCTAssertEqual(state.checkpoint, Data([3]))
        XCTAssertTrue(state.append(output: OutputParameters(generation: generation, sequence: 2, bytes: Data([4]))))
    }

    func testCompactionFailureKeepsDisplayAndControlUntilNewCheckpoint() async throws {
        let route = testTerminalRoute(connectionID: testConnection())
        let state = TerminalSurfaceState(route: route)
        let generation = UUID()
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(), sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(transferID: UUID(), generation: generation, sequence: 0,
                chunkIndex: 0, chunkCount: 1, totalBytes: 1, bytes: Data([1])))
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        let bytes = Data(repeating: 2, count: 1_024 * 1_024)
        XCTAssertTrue(state.append(output: OutputParameters(generation: generation, sequence: 1, bytes: bytes)))
        state.ownsControl = true
        let leaseID = UUID()
        state.leaseID = leaseID
        XCTAssertTrue(state.needsOutputCompaction)
        state.recordCompactionFailure()
        XCTAssertFalse(state.needsOutputCompaction)
        XCTAssertFalse(state.isAwaitingCheckpoint)
        XCTAssertTrue(state.ownsControl)
        XCTAssertEqual(state.leaseID, leaseID)
        XCTAssertEqual(state.checkpoint, Data([1]))
        XCTAssertEqual(state.renderUpdates, [.output(bytes)])
        XCTAssertTrue(state.append(output: OutputParameters(generation: generation, sequence: 2, bytes: Data([3]))))
        XCTAssertFalse(state.needsOutputCompaction)
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        XCTAssertTrue(state.append(output: OutputParameters(generation: generation, sequence: 1, bytes: bytes)))
        XCTAssertTrue(state.needsOutputCompaction)
    }

    func testCachedTerminalRetainsDisplayButDropsControlUntilFreshCheckpoint() async throws {
        let route = testTerminalRoute(connectionID: testConnection())
        let scene = SceneModel()
        let state = TerminalSurfaceState(route: route)
        let generation = UUID()
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(), sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(transferID: UUID(), generation: generation, sequence: 0,
                chunkIndex: 0, chunkCount: 1, totalBytes: 1, bytes: Data([1])))
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        XCTAssertTrue(state.append(output: OutputParameters(generation: generation, sequence: 1, bytes: Data([2]))))
        state.ownsControl = true
        state.leaseID = UUID()
        scene.terminalStates[route.id] = state
        scene.cacheTerminalSurface(route.id)
        XCTAssertNil(scene.terminalStates[route.id])
        XCTAssertEqual(state.checkpoint, Data([1]))
        XCTAssertEqual(state.renderUpdates, [.output(Data([2]))])
        XCTAssertTrue(state.isAwaitingCheckpoint)
        XCTAssertFalse(state.ownsControl)
        XCTAssertNil(state.leaseID)
        XCTAssertFalse(state.append(output: OutputParameters(generation: generation, sequence: 2, bytes: Data([3]))))
    }

    /// A scene whose iOS background time is recorded instead of requested.
    private final class BackgroundTimeRecorder {
        var begun = 0
        var ended = 0
        var expire: (@MainActor () -> Void)?
    }

    private func backgroundScene(graceEnds: Bool) -> (SceneModel, BackgroundTimeRecorder, TerminalSurfaceState) {
        let scene = SceneModel()
        let recorder = BackgroundTimeRecorder()
        scene.beginBackgroundTime = { expired in
            recorder.begun += 1
            recorder.expire = expired
            return { recorder.ended += 1 }
        }
        if graceEnds {
            scene.backgroundGraceSleep = { _ in }
        } else {
            scene.backgroundGraceSleep = { _ in try await Task.sleep(for: .seconds(3_600)) }
        }
        scene.connectionPhase = .online
        let route = testTerminalRoute(connectionID: testConnection())
        let state = TerminalSurfaceState(route: route)
        scene.terminalStates[route.id] = state
        return (scene, recorder, state)
    }

    private func waitForGraceToEnd(_ scene: SceneModel) async {
        for _ in 0..<1_000 where scene.isInBackgroundGrace { await Task.yield() }
    }

    func testComingBackInsideTheGracePeriodKeepsTheConnection() async {
        let (scene, recorder, state) = backgroundScene(graceEnds: false)
        let services = CompanionServices(secrets: TestSecretStore())
        await scene.sceneDidEnterBackground(services: services)
        XCTAssertTrue(scene.isInBackgroundGrace)
        XCTAssertEqual(scene.connectionPhase, .online, "leaving the app does not disconnect at once")
        XCTAssertEqual(recorder.begun, 1)

        await scene.sceneDidBecomeActive(services: services)
        XCTAssertFalse(scene.isInBackgroundGrace)
        XCTAssertEqual(scene.connectionPhase, .online)
        XCTAssertTrue(scene.terminalStates.values.contains { $0 === state }, "nothing to reattach")
        XCTAssertEqual(recorder.ended, 1, "the background time goes back to iOS")
    }

    func testTheConnectionClosesWhenTheGracePeriodEnds() async {
        let (scene, recorder, _) = backgroundScene(graceEnds: true)
        await scene.sceneDidEnterBackground(services: CompanionServices(secrets: TestSecretStore()))
        await waitForGraceToEnd(scene)
        XCTAssertFalse(scene.isInBackgroundGrace)
        XCTAssertEqual(scene.connectionPhase, .disconnected)
        XCTAssertEqual(recorder.ended, 1)
    }

    func testTheConnectionClosesWhenIOSTakesTheBackgroundTimeBack() async throws {
        let (scene, recorder, _) = backgroundScene(graceEnds: false)
        await scene.sceneDidEnterBackground(services: CompanionServices(secrets: TestSecretStore()))
        try XCTUnwrap(recorder.expire)()
        await waitForGraceToEnd(scene)
        XCTAssertEqual(scene.connectionPhase, .disconnected)
        XCTAssertEqual(recorder.ended, 1)
    }

    func testASecondBackgroundNoticeDoesNotStartASecondGracePeriod() async {
        let (scene, recorder, _) = backgroundScene(graceEnds: false)
        let services = CompanionServices(secrets: TestSecretStore())
        await scene.sceneDidEnterBackground(services: services)
        await scene.sceneDidEnterBackground(services: services)
        XCTAssertEqual(recorder.begun, 1)
        await scene.sceneDidBecomeActive(services: services)
        XCTAssertEqual(recorder.ended, 1)
    }

    func testComingBackAfterTheGracePeriodReconnectsAsBefore() async {
        let (scene, recorder, _) = backgroundScene(graceEnds: true)
        let services = CompanionServices(secrets: TestSecretStore())
        await scene.sceneDidEnterBackground(services: services)
        await waitForGraceToEnd(scene)
        XCTAssertEqual(scene.connectionPhase, .disconnected)
        await scene.sceneDidBecomeActive(services: services)
        // The scene is active again, so leaving once more starts a new grace period.
        scene.backgroundGraceSleep = { _ in try await Task.sleep(for: .seconds(3_600)) }
        await scene.sceneDidEnterBackground(services: services)
        XCTAssertEqual(recorder.begun, 2)
        XCTAssertTrue(scene.isInBackgroundGrace)
    }

    func testRepeatedActiveNotificationDoesNotResetTerminal() async {
        let scene = SceneModel()
        scene.connectionPhase = .online
        let route = testTerminalRoute(connectionID: testConnection())
        let state = TerminalSurfaceState(route: route)
        scene.terminalStates[route.id] = state
        await scene.setSceneActive(true, services: CompanionServices(secrets: TestSecretStore()))
        XCTAssertTrue(scene.terminalStates[route.id] === state)
    }

    func testSelectingWorkspaceUsesDetailRootWithoutPushingDuplicate() {
        let scene = SceneModel()
        let workspaceID = UUID()
        scene.navigateToWorkspace(workspaceID)
        XCTAssertEqual(scene.selectedWorkspaceID, workspaceID)
        XCTAssertTrue(scene.path.isEmpty)
        scene.navigateToWorkspace(workspaceID)
        XCTAssertTrue(scene.path.isEmpty)
    }

    func testTerminalOutputRequiresCheckpointGenerationAndSequence() async throws {
        let route = TerminalRoute(connectionID: testConnection(), workspaceID: UUID(), groupID: UUID(),
                                  tabID: UUID(), sessionID: UUID(), title: "Shell")
        let state = TerminalSurfaceState(route: route)
        let generation = UUID()
        let transferID = UUID()
        let checkpointBytes = Data("checkpoint".utf8)
        let assembler = CheckpointAssembler()
        let metadata = MessageMetadata(hostID: route.hostID, runtimeID: UUID(),
                                       sessionID: route.sessionID)
        let checkpoint = try await assembler.ingest(
            metadata: metadata,
            chunk: CheckpointChunkParameters(
                transferID: transferID, generation: generation, sequence: 10,
                chunkIndex: 0, chunkCount: 1, totalBytes: checkpointBytes.count,
                bytes: checkpointBytes
            )
        )
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        state.append(output: OutputParameters(generation: UUID(), sequence: 11,
                                              bytes: Data("wrong".utf8)))
        state.append(output: OutputParameters(generation: generation, sequence: 12,
                                              bytes: Data("gap".utf8)))
        XCTAssertTrue(state.renderUpdates.isEmpty)
        state.append(output: OutputParameters(generation: generation, sequence: 11,
                                              bytes: Data("accepted".utf8)))
        XCTAssertEqual(state.renderUpdates, [.output(Data("accepted".utf8))])
    }

    func testNativeContinuityRequiresSameShellAndCurrentCheckpoint() throws {
        var continuity = NativeTerminalContinuity()
        try continuity.accept(shellPID: 123, checkpointSequence: 80, displayedSequence: 0)
        XCTAssertThrowsError(try continuity.accept(shellPID: 456, checkpointSequence: 8, displayedSequence: 80)) {
            XCTAssertEqual($0 as? RemoteError, .sessionUnavailable)
        }
        XCTAssertThrowsError(try continuity.accept(shellPID: 123, checkpointSequence: 79, displayedSequence: 80)) {
            XCTAssertEqual($0 as? RemoteError, .invalidMessage)
        }

        try continuity.accept(shellPID: 123, checkpointSequence: 81, displayedSequence: 80)
    }

    func testNativeConnectionLossPreservesDisplayAndDisablesWritesUntilResynchronized() throws {
        let state = TerminalSurfaceState(route: testTerminalRoute(connectionID: testConnection()))
        state.usesNativeRelay = true
        let client = UUID()
        let controller = NativeTerminalWire.Controller(owner: client, revision: 7, ownerConnected: true)
        let checkpoint = Data([1, 2, 3])
        state.presentNativeCheckpoint(checkpoint, sequence: 30, generation: UUID())
        state.applyNativeControl(controller, ownClient: client)
        state.finishNativeCheckpoint(ownClient: client)
        XCTAssertFalse(state.ownsControl, "A fresh selection starts as a viewer even if this device owned the last connection.")
        state.beginNativeControlRequest(take: true)
        XCTAssertFalse(state.ownsControl, "Input stays disabled until the server confirms.")
        state.applyNativeControl(controller, ownClient: client)
        try state.appendNativeOutput(Data([4]))
        XCTAssertTrue(state.ownsControl)

        state.nativeConnectionInterrupted()

        XCTAssertTrue(state.isAwaitingCheckpoint)
        XCTAssertFalse(state.ownsControl)
        XCTAssertNil(state.nativeController)
        XCTAssertEqual(state.checkpoint, checkpoint)
        XCTAssertEqual(state.renderUpdates, [.output(Data([4]))])
    }

    func testNativeBacklogPreservesCachedDisplayWhileCheckpointFencesInput() throws {
        let state = TerminalSurfaceState(route: testTerminalRoute(connectionID: testConnection()))
        state.usesNativeRelay = true
        let client = UUID()
        let owner = NativeTerminalWire.Controller(owner: client, revision: 7, ownerConnected: true)
        let original = Data([1, 2, 3])
        state.beginNativeControlRequest(take: true)
        state.presentNativeCheckpoint(original, sequence: 30, generation: UUID())
        state.applyNativeControl(owner, ownClient: client)
        state.finishNativeCheckpoint(ownClient: client)
        XCTAssertTrue(state.ownsControl)
        try state.appendNativeOutput(Data([4]))
        XCTAssertThrowsError(try state.appendNativeOutput(Data(count: TerminalSurfaceState.maximumBufferedOutputBytes))) {
            XCTAssertEqual($0 as? RemoteError, .terminalOutputBehind)
        }
        let backlogAt = ContinuousClock.now
        XCTAssertTrue(state.suspendNativeForCheckpoint(now: backlogAt))

        XCTAssertTrue(state.isAwaitingCheckpoint)
        XCTAssertFalse(state.ownsControl)
        XCTAssertEqual(state.checkpoint, original)
        XCTAssertEqual(state.renderUpdates, [.output(Data([4]))])
        state.applyNativeControl(owner, ownClient: client)
        XCTAssertFalse(state.ownsControl)

        let replacement = Data([5])
        state.presentNativeCheckpoint(replacement, sequence: 40, generation: UUID())
        state.applyNativeControl(owner, ownClient: client)
        XCTAssertFalse(state.ownsControl)
        XCTAssertEqual(state.beginNativeCheckpointAcknowledgment(revision: state.checkpointRevision), 40)
        let appliedAt = backlogAt.advanced(by: .seconds(61))
        state.finishNativeCheckpoint(ownClient: client, now: appliedAt)
        XCTAssertTrue(state.ownsControl)
        XCTAssertEqual(state.checkpoint, replacement)
        XCTAssertTrue(state.renderUpdates.isEmpty)
        XCTAssertTrue(state.suspendNativeForCheckpoint(now: appliedAt.advanced(by: .seconds(5))))
        XCTAssertFalse(state.ownsControl)
    }

    func testRepeatedNativeBacklogNeedsExplicitRetryAfterRecoveryStops() {
        let state = TerminalSurfaceState(route: testTerminalRoute(connectionID: testConnection()))
        let client = UUID()
        let backlogAt = ContinuousClock.now
        XCTAssertTrue(state.suspendNativeForCheckpoint(now: backlogAt))
        state.presentNativeCheckpoint(Data([1]), sequence: 30, generation: UUID())
        XCTAssertEqual(state.beginNativeCheckpointAcknowledgment(revision: state.checkpointRevision), 30)
        state.finishNativeCheckpoint(ownClient: client, now: backlogAt)

        XCTAssertFalse(state.suspendNativeForCheckpoint(now: backlogAt.advanced(by: .seconds(4))))
        XCTAssertFalse(state.suspendNativeForCheckpoint(now: backlogAt.advanced(by: .seconds(60))))
        XCTAssertTrue(state.isAwaitingCheckpoint)
        XCTAssertEqual(state.checkpoint, Data([1]))

        state.prepareForReattachment()
        XCTAssertTrue(state.suspendNativeForCheckpoint())
    }

    func testNativeGeometryIsRenderedInOrderWithOutputAndInvalidatesStaleCompaction() throws {
        let state = TerminalSurfaceState(route: testTerminalRoute(connectionID: testConnection()))
        state.usesNativeRelay = true
        state.presentNativeCheckpoint(Data([1]), sequence: 0, generation: UUID())
        state.finishNativeCheckpoint(ownClient: UUID())
        try state.appendNativeOutput(Data([2]))
        let beforeResize = state.sequence
        try state.appendNativeGeometry(columns: 90, rows: 28)
        XCTAssertFalse(state.compactRenderedOutput(checkpoint: Data([3]), sequence: beforeResize,
                                                   revision: state.checkpointRevision))
        try state.appendNativeOutput(Data([4]))
        XCTAssertEqual(state.renderUpdates, [.output(Data([2])), .geometry(columns: 90, rows: 28), .output(Data([4]))])
    }

    func testControllerOwnershipUsesConnectionID() async throws {
        let route = TerminalRoute(connectionID: testConnection(), workspaceID: UUID(), groupID: UUID(),
                                  tabID: UUID(), sessionID: UUID(), title: "Shell")
        let state = TerminalSurfaceState(route: route)
        let generation = UUID()
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(),
                                      sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(
                transferID: UUID(), generation: generation, sequence: 0,
                chunkIndex: 0, chunkCount: 1, totalBytes: 1, bytes: Data([0])
            )
        )
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        let ownConnection = UUID()
        state.apply(control: ControlStateParameters(controllerConnectionID: ownConnection,
                                                    leaseID: UUID(), expiresAt: .now,
                                                    generation: generation, columns: 80, rows: 24),
                    ownConnectionID: ownConnection)
        XCTAssertTrue(state.ownsControl)
        state.apply(control: ControlStateParameters(controllerConnectionID: UUID(),
                                                    leaseID: UUID(), expiresAt: .now,
                                                    generation: generation, columns: 80, rows: 24),
                    ownConnectionID: ownConnection)
        XCTAssertFalse(state.ownsControl)
    }

    func testFreeTerminalWaitsForUserControlRequestAfterCheckpoint() async throws {
        let route = testTerminalRoute(connectionID: testConnection())
        let state = TerminalSurfaceState(route: route)
        XCTAssertFalse(state.isControlRequestPending)

        let generation = UUID()
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(),
                                      sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(
                transferID: UUID(), generation: generation, sequence: 0,
                chunkIndex: 0, chunkCount: 1, totalBytes: 1, bytes: Data([0])
            )
        )
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        XCTAssertTrue(state.apply(control: ControlStateParameters(
            controllerConnectionID: nil, leaseID: nil, expiresAt: nil,
            generation: generation, columns: 80, rows: 24
        ), ownConnectionID: UUID()))

        XCTAssertFalse(state.ownsControl)
        XCTAssertFalse(state.isControlRequestPending, "Opening a terminal must remain view-only")
        state.controlRequestFailed()
        XCTAssertFalse(state.isControlRequestPending)
        state.beginUserControlRequest()
        XCTAssertTrue(state.isControlRequestPending)
    }

    func testRenewableControlIsBoundToConnectionLeaseGenerationAndExpiry() async throws {
        let route = testTerminalRoute(connectionID: testConnection())
        let state = TerminalSurfaceState(route: route)
        let generation = UUID()
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(),
                                      sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(
                transferID: UUID(), generation: generation, sequence: 0,
                chunkIndex: 0, chunkCount: 1, totalBytes: 1, bytes: Data([0])
            )
        )
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        let connectionID = UUID()
        let leaseID = UUID()
        let now = Date(timeIntervalSince1970: 100)
        XCTAssertTrue(state.apply(control: ControlStateParameters(
            controllerConnectionID: connectionID, leaseID: leaseID,
            expiresAt: now.addingTimeInterval(30), generation: generation,
            columns: 80, rows: 24
        ), ownConnectionID: connectionID))

        XCTAssertTrue(state.hasRenewableControl(
            connectionID: connectionID, leaseID: leaseID,
            generation: generation, now: now
        ))
        XCTAssertFalse(state.hasRenewableControl(
            connectionID: UUID(), leaseID: leaseID,
            generation: generation, now: now
        ))
        XCTAssertFalse(state.hasRenewableControl(
            connectionID: connectionID, leaseID: UUID(),
            generation: generation, now: now
        ))
        XCTAssertFalse(state.hasRenewableControl(
            connectionID: connectionID, leaseID: leaseID,
            generation: UUID(), now: now
        ))
        XCTAssertFalse(state.hasRenewableControl(
            connectionID: connectionID, leaseID: leaseID,
            generation: generation, now: now.addingTimeInterval(31)
        ))
    }

    func testControlBroadcastCannotReenableInputWhileCheckpointIsPending() async throws {
        let route = testTerminalRoute(connectionID: testConnection())
        let state = TerminalSurfaceState(route: route)
        let generation = UUID()
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(),
                                      sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(
                transferID: UUID(), generation: generation, sequence: 0,
                chunkIndex: 0, chunkCount: 1, totalBytes: 1, bytes: Data([0])
            )
        )
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        let connectionID = UUID()
        let leaseID = UUID()
        let control = ControlStateParameters(
            controllerConnectionID: connectionID, leaseID: leaseID,
            expiresAt: .now.addingTimeInterval(30), generation: generation,
            columns: 80, rows: 24
        )
        XCTAssertTrue(state.apply(control: control, ownConnectionID: connectionID))
        XCTAssertTrue(state.ownsControl)

        XCTAssertTrue(state.invalidateForCheckpoint())
        XCTAssertTrue(state.apply(control: control, ownConnectionID: connectionID))

        XCTAssertTrue(state.isAwaitingCheckpoint)
        XCTAssertFalse(state.ownsControl)
        XCTAssertFalse(state.hasRenewableControl(
            connectionID: connectionID, leaseID: leaseID, generation: generation
        ))
    }

    func testGapInvalidatesSurfaceAndDisablesControlUntilFreshCheckpoint() async throws {
        let route = TerminalRoute(connectionID: testConnection(), workspaceID: UUID(), groupID: UUID(),
                                  tabID: UUID(), sessionID: UUID(), title: "Shell")
        let state = TerminalSurfaceState(route: route)
        let generation = UUID()
        let bytes = Data([1])
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(),
                                      sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(transferID: UUID(), generation: generation,
                                             sequence: 3, chunkIndex: 0, chunkCount: 1,
                                             totalBytes: 1, bytes: bytes)
        )
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        let ownConnection = UUID()
        state.apply(control: ControlStateParameters(controllerConnectionID: ownConnection,
                                                    leaseID: UUID(),
                                                    expiresAt: .now.addingTimeInterval(60),
                                                    generation: generation, columns: 80, rows: 24),
                    ownConnectionID: ownConnection)
        XCTAssertFalse(state.append(output: OutputParameters(generation: generation,
                                                             sequence: 5, bytes: bytes)))
        XCTAssertTrue(state.invalidateForCheckpoint())
        XCTAssertFalse(state.ownsControl, "Input stays suspended while the buffer is stale")
        XCTAssertNotNil(state.leaseID,
                        "The lease is kept: a missed output chunk is a resync, not the Mac taking control")
        XCTAssertFalse(state.invalidateForCheckpoint())

        // A full-screen program redrawing after a resize produces exactly such a gap, so control
        // has to come back with the fresh checkpoint rather than needing to be asked for again.
        let resumed = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(),
                                      sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(transferID: UUID(), generation: generation,
                                             sequence: 9, chunkIndex: 0, chunkCount: 1,
                                             totalBytes: 1, bytes: bytes)
        )
        state.apply(checkpoint: try XCTUnwrap(resumed))
        XCTAssertTrue(state.ownsControl, "Control returns with the checkpoint it was waiting on")
    }

    func testBufferedOutputHasHardMemoryBound() async throws {
        let route = TerminalRoute(connectionID: testConnection(), workspaceID: UUID(), groupID: UUID(),
                                  tabID: UUID(), sessionID: UUID(), title: "Shell")
        let state = TerminalSurfaceState(route: route)
        let generation = UUID()
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(),
                                      sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(transferID: UUID(), generation: generation,
                                             sequence: 0, chunkIndex: 0, chunkCount: 1,
                                             totalBytes: 1, bytes: Data([0]))
        )
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        let full = Data(repeating: 1, count: TerminalSurfaceState.maximumBufferedOutputBytes)
        XCTAssertTrue(state.append(output: OutputParameters(generation: generation,
                                                            sequence: 1, bytes: full)))
        XCTAssertFalse(state.append(output: OutputParameters(generation: generation,
                                                             sequence: 2, bytes: Data([2]))))
    }

    func testMaximumCheckpointSequenceRequestsResyncWithoutOverflow() async throws {
        let route = TerminalRoute(connectionID: testConnection(), workspaceID: UUID(),
                                  groupID: UUID(), tabID: UUID(), sessionID: UUID(),
                                  title: "Shell")
        let state = TerminalSurfaceState(route: route)
        let generation = UUID()
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(),
                                      sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(transferID: UUID(), generation: generation,
                                             sequence: UInt64.max, chunkIndex: 0,
                                             chunkCount: 1, totalBytes: 1, bytes: Data([0]))
        )
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        XCTAssertFalse(state.append(output: OutputParameters(generation: generation,
                                                             sequence: 0, bytes: Data([1]))))
        XCTAssertTrue(state.invalidateForCheckpoint())
    }

    func testAuthoritativeGridChangesAreGenerationBound() async throws {
        let route = TerminalRoute(connectionID: testConnection(), workspaceID: UUID(), groupID: UUID(),
                                  tabID: UUID(), sessionID: UUID(), title: "Shell")
        let state = TerminalSurfaceState(route: route)
        let generation = UUID()
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(),
                                      sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(transferID: UUID(), generation: generation,
                                             sequence: 0, chunkIndex: 0, chunkCount: 1,
                                             totalBytes: 1, bytes: Data([0]))
        )
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        let originalRevision = state.gridRevision
        XCTAssertTrue(state.apply(control: ControlStateParameters(
            controllerConnectionID: nil, leaseID: nil, expiresAt: nil,
            generation: generation, columns: 132, rows: 44
        ), ownConnectionID: UUID()))
        XCTAssertEqual(state.authoritativeColumns, 132)
        XCTAssertEqual(state.authoritativeRows, 44)
        XCTAssertGreaterThan(state.gridRevision, originalRevision)
        XCTAssertFalse(state.apply(control: ControlStateParameters(
            controllerConnectionID: nil, leaseID: nil, expiresAt: nil,
            generation: UUID(), columns: 80, rows: 24
        ), ownConnectionID: UUID()))
        XCTAssertEqual(state.authoritativeColumns, 132)
    }

    func testSavedConnectionsWithSameHostIDRemainDistinct() {
        let hostID = UUID()
        let first = SavedConnectionID(relayOrigin: "https://one.example.test",
                                      accountID: UUID(), hostID: hostID)
        let second = SavedConnectionID(relayOrigin: "https://two.example.test",
                                       accountID: UUID(), hostID: hostID)
        XCTAssertNotEqual(first, second)
        let states = [first: ConnectionPhase.online, second: ConnectionPhase.disconnected]
        XCTAssertEqual(states.count, 2)
    }

    func testScenesShareOneTokenManagerForPartition() throws {
        let services = CompanionServices(secrets: TestSecretStore())
        let relay = try RelayEndpoint(XCTUnwrap(URL(string: "https://relay.example.test")))
        let record = TokenRecord(relay: relay, accountID: UUID(), deviceID: UUID(),
                                 accessToken: "access", refreshToken: "refresh",
                                 expiresAt: .distantFuture)
        let first = try services.tokenManager(for: record)
        let second = try services.tokenManager(for: record)
        XCTAssertTrue(first === second)
    }

    func testNotificationDestinationIsClaimedByOnlyOneScene() {
        let destination = NotificationDestination(connectionID: testConnection(),
                                                  workspaceID: UUID(), tabID: UUID(),
                                                  sessionID: UUID())
        NotificationRouteBroker.shared.publish(destination)
        XCTAssertNotNil(NotificationRouteBroker.shared.claim())
        XCTAssertNil(NotificationRouteBroker.shared.claim())
    }

    func testHostSwitchClearsNavigationWhileSameHostReconnectPreservesIt() {
        let scene = SceneModel()
        let first = testConnection()
        let route = testTerminalRoute(connectionID: first)
        scene.selectedConnectionID = first
        scene.selectedWorkspaceID = route.workspaceID
        scene.path = [.terminal(route)]
        scene.secondaryTerminal = route
        scene.projection = RemoteWorkspaceProjection(folders: [], workspaces: [])

        scene.prepareNavigation(replacing: first, with: first)
        XCTAssertEqual(scene.path, [.terminal(route)])
        XCTAssertEqual(scene.selectedWorkspaceID, route.workspaceID)
        XCTAssertEqual(scene.secondaryTerminal, route)
        XCTAssertNotNil(scene.projection)

        scene.selectedConnectionID = testConnection()
        XCTAssertTrue(scene.path.isEmpty)
        XCTAssertNil(scene.selectedWorkspaceID)
        XCTAssertNil(scene.secondaryTerminal)
        XCTAssertNil(scene.projection)
    }

    func testExplicitDisconnectClearsSelectionNavigationAndSurfaces() async {
        let scene = SceneModel()
        let connectionID = testConnection()
        let route = testTerminalRoute(connectionID: connectionID)
        scene.selectedConnectionID = connectionID
        scene.selectedWorkspaceID = route.workspaceID
        scene.path = [.terminal(route)]
        scene.secondaryTerminal = route
        scene.terminalStates[route.id] = TerminalSurfaceState(route: route)

        await scene.disconnect()

        XCTAssertNil(scene.selectedConnectionID)
        XCTAssertNil(scene.selectedWorkspaceID)
        XCTAssertTrue(scene.path.isEmpty)
        XCTAssertNil(scene.secondaryTerminal)
        XCTAssertTrue(scene.terminalStates.isEmpty)
    }

    func testWorkspaceSelectionPreservesNotificationTerminalAndBrowserRoutes() {
        let scene = SceneModel()
        let connectionID = testConnection()
        let terminal = testTerminalRoute(connectionID: connectionID)
        scene.path = [.terminal(terminal)]
        scene.navigateToWorkspace(terminal.workspaceID)
        XCTAssertEqual(scene.path, [.terminal(terminal)])

        let browser = BrowserRoute(connectionID: connectionID,
                                   workspaceID: terminal.workspaceID,
                                   groupID: UUID(), tabID: UUID(),
                                   title: "Docs", url: nil)
        scene.path = [.browser(browser)]
        scene.navigateToWorkspace(browser.workspaceID)
        XCTAssertEqual(scene.path, [.browser(browser)])

        let otherWorkspace = UUID()
        scene.navigateToWorkspace(otherWorkspace)
        XCTAssertTrue(scene.path.isEmpty)
        XCTAssertEqual(scene.selectedWorkspaceID, otherWorkspace)
    }

    func testAttachmentRegistryDeduplicatesImplicitAttachAndAllowsExplicitRefresh() {
        var registry = AttachedRouteRegistry()
        let route = testTerminalRoute(connectionID: testConnection())
        XCTAssertTrue(registry.register(route))
        XCTAssertFalse(registry.register(route))
        XCTAssertTrue(registry.register(route, requestingFreshCheckpoint: true))

        let moved = TerminalRoute(connectionID: route.connectionID,
                                  workspaceID: UUID(), groupID: UUID(), tabID: UUID(),
                                  sessionID: route.sessionID, title: "Moved")
        XCTAssertFalse(registry.register(moved))
        XCTAssertEqual(registry.route(sessionID: route.sessionID), moved)

        registry.remove(sessionID: route.sessionID)
        XCTAssertTrue(registry.register(moved),
                      "A failed refresh must make the next normal attach send again")
    }

    func testMovedTerminalRecreationDoesNotDetachStableSession() async {
        let scene = SceneModel()
        let original = testTerminalRoute(connectionID: testConnection())
        let moved = TerminalRoute(connectionID: original.connectionID,
                                  workspaceID: UUID(), groupID: UUID(), tabID: UUID(),
                                  sessionID: original.sessionID, title: "Moved")
        let state = TerminalSurfaceState(route: original)
        state.route = moved
        scene.terminalStates[original.id] = state
        scene.path = [.terminal(moved)]

        await scene.terminalScreenDidDisappear(original, secondary: nil)
        XCTAssertTrue(scene.terminalStates[original.id] === state)

        scene.path.removeAll()
        await scene.terminalScreenDidDisappear(moved, secondary: nil)
        XCTAssertNil(scene.terminalStates[original.id])
    }

    func testLateDisappearanceDoesNotStrandTheReturnedTerminalAtRestoring() async throws {
        let scene = SceneModel()
        let route = testTerminalRoute(connectionID: testConnection())
        scene.selectedConnectionID = route.connectionID
        scene.path = [.terminal(route)]
        let state = TerminalSurfaceState(route: route)
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(), sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(transferID: UUID(), generation: UUID(), sequence: 0,
                chunkIndex: 0, chunkCount: 1, totalBytes: 1, bytes: Data([1]))
        )
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        scene.terminalStates[route.id] = state

        // A replaced view's onDisappear task can arrive after this route is visible again.
        await scene.terminalScreenDidDisappear(route, secondary: nil)

        XCTAssertTrue(scene.terminalStates[route.id] === state)
        XCTAssertFalse(state.isAwaitingCheckpoint,
                       "A late disappearance must not put the current screen back on Restoring terminal")
    }

    func testOldSecondaryCleanupCannotDetachTheNewPrimary() async {
        let scene = SceneModel()
        let connectionID = testConnection()
        let oldPrimary = testTerminalRoute(connectionID: connectionID)
        let newPrimary = testTerminalRoute(connectionID: connectionID)
        scene.selectedConnectionID = connectionID
        scene.path = [.terminal(newPrimary)]
        let state = TerminalSurfaceState(route: newPrimary)
        scene.terminalStates[newPrimary.id] = state

        await scene.terminalScreenDidDisappear(oldPrimary, secondary: newPrimary)

        XCTAssertTrue(scene.terminalStates[newPrimary.id] === state)
    }

    func testCompactDisappearanceDetachesTheRememberedSecondaryWhenItLeavesScreen() async {
        let scene = SceneModel()
        let connectionID = testConnection()
        let remembered = testTerminalRoute(connectionID: connectionID)
        let current = testTerminalRoute(connectionID: connectionID)
        scene.selectedConnectionID = connectionID
        await scene.setSecondaryTerminal(remembered)
        scene.path = [.terminal(current)]
        scene.terminalStates[remembered.id] = TerminalSurfaceState(route: remembered)
        let currentState = TerminalSurfaceState(route: current)
        scene.terminalStates[current.id] = currentState

        await scene.terminalScreenDidDisappear(remembered, secondary: remembered, includesSecondary: false)

        XCTAssertNil(scene.terminalStates[remembered.id])
        XCTAssertEqual(scene.secondaryTerminal, remembered)
        XCTAssertTrue(scene.terminalStates[current.id] === currentState)
    }

    func testDisappearanceDetachesATerminalCoveredByABrowserRoute() async {
        let scene = SceneModel()
        let route = testTerminalRoute(connectionID: testConnection())
        scene.selectedConnectionID = route.connectionID
        let browser = BrowserRoute(connectionID: route.connectionID, workspaceID: route.workspaceID,
            groupID: UUID(), tabID: UUID(), title: "Browser", url: nil)
        scene.path = [.terminal(route), .browser(browser)]
        scene.terminalStates[route.id] = TerminalSurfaceState(route: route)

        await scene.terminalScreenDidDisappear(route, secondary: nil)

        XCTAssertNil(scene.terminalStates[route.id])
    }

    /// A reconnect to the same Mac keeps the workspaces it last reported. Dropping them emptied
    /// both columns on an iPad, which left nothing to tap when one session was breaking the
    /// connection over and over.
    func testReconnectingToTheSameMacKeepsTheLastKnownWorkspaces() {
        let scene = SceneModel()
        let connectionID = testConnection()
        scene.projection = oneWorkspaceProjection(title: "Keep me")

        scene.prepareNavigation(replacing: connectionID, with: connectionID)

        XCTAssertEqual(scene.projection?.workspaces.first?.title, "Keep me")
    }

    func testOpeningADifferentMacDropsTheWorkspacesOfTheOneBefore() {
        let scene = SceneModel()
        scene.projection = oneWorkspaceProjection(title: "Other Mac")

        scene.prepareNavigation(replacing: testConnection(), with: testConnection())

        XCTAssertNil(scene.projection,
                     "Another Mac's workspaces are the wrong list, not a stale view of this one")
    }

    func testLeavingAMacEntirelyDropsTheWorkspaces() {
        let scene = SceneModel()
        scene.projection = oneWorkspaceProjection(title: "Going away")

        scene.clearSelectionAndNavigation()

        XCTAssertNil(scene.projection)
    }

    /// A list retained across a reconnect is good enough to read and to tap, but not to decide
    /// that something a notification names is gone, so it is not treated as this connection's own
    /// until this connection sends one.
    func testAListSetOutsideAConnectionIsNotTreatedAsFresh() {
        let scene = SceneModel()

        scene.projection = oneWorkspaceProjection(title: "Stale")

        XCTAssertFalse(scene.hasFreshProjection,
                       "Only a workspaces response from the live connection makes the list fresh")
    }

    private func oneWorkspaceProjection(title: String) -> RemoteWorkspaceProjection {
        RemoteWorkspaceProjection(folders: [], workspaces: [
            RemoteWorkspaceItem(id: WorkspaceID(rawValue: UUID()), title: title, folderID: nil,
                                isPinned: false, color: nil, emoji: nil,
                                groups: [RemoteTabGroupProjection(id: TabGroupID(rawValue: UUID()),
                                                                  tabs: [])])
        ])
    }

    func testBrowserRouteReconcilesAfterMovingGroups() async throws {
        let scene = SceneModel()
        let connectionID = testConnection()
        let tabID = UUID()
        let old = BrowserRoute(connectionID: connectionID, workspaceID: UUID(),
                               groupID: UUID(), tabID: tabID, title: "Old", url: nil)
        scene.selectedConnectionID = connectionID
        scene.path = [.browser(old)]
        let workspaceID = UUID()
        let groupID = UUID()
        let url = try XCTUnwrap(URL(string: "https://example.test/new"))
        let projection = RemoteWorkspaceProjection(folders: [], workspaces: [
            RemoteWorkspaceItem(
                id: WorkspaceID(rawValue: workspaceID), title: "Web", folderID: nil,
                isPinned: false, color: nil, emoji: nil,
                groups: [RemoteTabGroupProjection(
                    id: TabGroupID(rawValue: groupID),
                    tabs: [RemoteTabProjection(
                        id: TabID(rawValue: tabID), title: "New", kind: .browser,
                        terminalSessionID: nil, browserURL: url
                    )]
                )]
            )
        ])

        await scene.reconcileRoutes(in: projection)

        guard case .browser(let updated) = try XCTUnwrap(scene.path.last) else {
            return XCTFail("Expected the browser route to remain selected")
        }
        XCTAssertEqual(updated.workspaceID, workspaceID)
        XCTAssertEqual(updated.groupID, groupID)
        XCTAssertEqual(updated.title, "New")
        XCTAssertEqual(updated.url, url)
    }

    func testClearingSecondaryDetachesItsSurfaceBeforeDroppingSelection() async {
        let scene = SceneModel()
        let route = testTerminalRoute(connectionID: testConnection())
        scene.secondaryTerminal = route
        scene.terminalStates[route.id] = TerminalSurfaceState(route: route)

        await scene.setSecondaryTerminal(nil)

        XCTAssertNil(scene.secondaryTerminal)
        XCTAssertNil(scene.terminalStates[route.id])
    }

    func testProjectionClearsAClosedSecondaryRememberedWhileCompact() async throws {
        let scene = SceneModel()
        let route = testTerminalRoute(connectionID: testConnection())
        scene.selectedConnectionID = route.connectionID
        scene.secondaryTerminal = route
        let state = TerminalSurfaceState(route: route)
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(), sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(transferID: UUID(), generation: UUID(), sequence: 0,
                chunkIndex: 0, chunkCount: 1, totalBytes: 1, bytes: Data([1]))
        )
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        scene.terminalStates[route.id] = state
        await scene.detach(route)
        XCTAssertTrue(scene.terminalPreviewState(for: route) === state)

        await scene.reconcileRoutes(in: oneWorkspaceProjection(title: "Remaining workspace"))

        XCTAssertNil(scene.secondaryTerminal)
        XCTAssertNil(scene.terminalPreviewState(for: route))
    }

    func testSelectingPrimaryDetachesSecondaryBeforeReplacingNavigation() async {
        let scene = SceneModel()
        let connectionID = testConnection()
        let current = testTerminalRoute(connectionID: connectionID)
        let secondary = testTerminalRoute(connectionID: connectionID)
        let replacement = testTerminalRoute(connectionID: connectionID)
        scene.selectedConnectionID = connectionID
        scene.path = [.terminal(current)]
        scene.secondaryTerminal = secondary
        scene.terminalStates[secondary.id] = TerminalSurfaceState(route: secondary)

        await scene.selectPrimaryTerminal(replacement, replacing: current)

        XCTAssertNil(scene.secondaryTerminal)
        XCTAssertNil(scene.terminalStates[secondary.id])
        XCTAssertEqual(scene.path, [.terminal(replacement)])
    }

    func testWorkspaceVisibilitySupportsFourPanesAndDetachesRemovedRoutes() async {
        let scene = SceneModel()
        let connectionID = testConnection()
        scene.selectedConnectionID = connectionID
        let routes = (0..<4).map { _ in testTerminalRoute(connectionID: connectionID) }
        let ownerID = UUID()

        await scene.configureVisibleWorkspaceTerminals(routes, ownerID: ownerID)

        XCTAssertEqual(scene.configuredWorkspaceTerminalIDs, Set(routes.map(\.id)))
        for route in routes {
            scene.terminalStates[route.id] = TerminalSurfaceState(route: route)
        }

        await scene.configureVisibleWorkspaceTerminals(
            Array(routes.prefix(2)), ownerID: ownerID
        )

        XCTAssertEqual(scene.configuredWorkspaceTerminalIDs, Set(routes.prefix(2).map(\.id)))
        XCTAssertNotNil(scene.terminalStates[routes[0].id])
        XCTAssertNotNil(scene.terminalStates[routes[1].id])
        XCTAssertNil(scene.terminalStates[routes[2].id])
        XCTAssertNil(scene.terminalStates[routes[3].id])
    }

    func testWorkspaceVisibilityRejectsForeignConnectionWithoutChangingCurrentSet() async {
        let scene = SceneModel()
        let connectionID = testConnection()
        scene.selectedConnectionID = connectionID
        let current = testTerminalRoute(connectionID: connectionID)
        let ownerID = UUID()
        await scene.configureVisibleWorkspaceTerminals([current], ownerID: ownerID)
        let foreign = testTerminalRoute(connectionID: testConnection())

        await scene.configureVisibleWorkspaceTerminals([foreign], ownerID: ownerID)

        XCTAssertEqual(scene.configuredWorkspaceTerminalIDs, Set([current.id]))
    }

    func testStaleWorkspaceOwnerCannotClearReplacementVisibility() async {
        let scene = SceneModel()
        let connectionID = testConnection()
        scene.selectedConnectionID = connectionID
        let first = testTerminalRoute(connectionID: connectionID)
        let replacement = testTerminalRoute(connectionID: connectionID)
        let firstOwner = UUID()
        let replacementOwner = UUID()
        await scene.configureVisibleWorkspaceTerminals([first], ownerID: firstOwner)
        await scene.configureVisibleWorkspaceTerminals(
            [replacement], ownerID: replacementOwner
        )

        await scene.clearVisibleWorkspaceTerminals(ownerID: firstOwner)

        XCTAssertEqual(scene.configuredWorkspaceTerminalIDs, Set([replacement.id]))
    }

    func testLegacyAttachRevokesAdaptiveVisibilityOwnership() async {
        let scene = SceneModel()
        let connectionID = testConnection()
        scene.selectedConnectionID = connectionID
        let adaptive = (0..<4).map { _ in testTerminalRoute(connectionID: connectionID) }
        await scene.configureVisibleWorkspaceTerminals(adaptive, ownerID: UUID())
        let legacy = testTerminalRoute(connectionID: connectionID)

        await scene.attach(legacy)

        XCTAssertTrue(scene.configuredWorkspaceTerminalIDs.isEmpty)
    }

    func testLegacyScreenDisappearanceCannotDetachAdaptiveSameSession() async {
        let scene = SceneModel()
        let connectionID = testConnection()
        scene.selectedConnectionID = connectionID
        let route = testTerminalRoute(connectionID: connectionID)
        await scene.configureVisibleWorkspaceTerminals([route], ownerID: UUID())
        let state = TerminalSurfaceState(route: route)
        scene.terminalStates[route.id] = state

        await scene.terminalScreenDidDisappear(route, secondary: nil)

        XCTAssertTrue(scene.terminalStates[route.id] === state)
        XCTAssertEqual(scene.configuredWorkspaceTerminalIDs, Set([route.id]))
    }

    func testWorkspaceVisibilityGateSerializesOverlappingWireOperations() async {
        let gate = WorkspaceVisibilityGate()
        let events = VisibilityEventRecorder()
        let first = Task {
            await gate.acquire()
            await events.append("first-start")
            try? await Task.sleep(for: .milliseconds(50))
            await events.append("first-end")
            await gate.release()
        }
        await Task.yield()
        let second = Task {
            await gate.acquire()
            await events.append("second-start")
            await gate.release()
        }

        await first.value
        await second.value

        let recorded = await events.snapshot()
        XCTAssertEqual(recorded, ["first-start", "first-end", "second-start"])
    }

    func testPrimarySelectionDoesNotAppendAfterNavigationChanges() async {
        let scene = SceneModel()
        let connectionID = testConnection()
        let current = testTerminalRoute(connectionID: connectionID)
        let replacement = testTerminalRoute(connectionID: connectionID)
        scene.selectedConnectionID = connectionID
        let workspaceID = UUID()
        scene.selectedWorkspaceID = workspaceID
        scene.path = []

        await scene.selectPrimaryTerminal(replacement, replacing: current)

        XCTAssertTrue(scene.path.isEmpty)
        XCTAssertEqual(scene.selectedWorkspaceID, workspaceID)
    }
}

/// Covers the state behind "Restoring terminal…". The pane showed that message whenever
/// `isAwaitingCheckpoint` was set, including when the connection was down or the restore had already
/// failed, so a dead terminal looked like a busy one.
@MainActor
final class TerminalRestoreStateTests: XCTestCase {
    func testOnlyApplesSuccessPageCountsAsInternet() {
        let success = Data("<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>".utf8)
        XCTAssertTrue(InternetProbe.reachedInternet(data: success, statusCode: 200))
        XCTAssertFalse(InternetProbe.reachedInternet(data: success, statusCode: 302))
        XCTAssertFalse(InternetProbe.reachedInternet(data: Data("<html>Sign in to Wi-Fi</html>".utf8), statusCode: 200))
        XCTAssertFalse(InternetProbe.reachedInternet(data: nil, statusCode: nil))
    }

    private func startedGeneration(_ request: DeviceInternetState.ProbeRequest,
                                   file: StaticString = #filePath, line: UInt = #line) -> Int? {
        guard case .start(let generation) = request else {
            XCTFail("Expected a check to start, got \(request)", file: file, line: line)
            return nil
        }
        return generation
    }

    private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    func testAFailedCheckOnAJoinedNetworkMeansNoInternet() throws {
        var state = DeviceInternetState()
        let generation = try XCTUnwrap(startedGeneration(state.requestProbe(now: at(0))))
        state.finishProbe(generation: generation, reachedInternet: false)
        XCTAssertTrue(state.isOffline)
        state.relayReached()
        XCTAssertFalse(state.isOffline)
    }

    func testAWorkingInternetLeavesTheFaultWithTheRelay() throws {
        var state = DeviceInternetState()
        let generation = try XCTUnwrap(startedGeneration(state.requestProbe(now: at(0))))
        state.finishProbe(generation: generation, reachedInternet: true)
        XCTAssertFalse(state.isOffline)
    }

    func testACheckThatStartedBeforeTheRelayAnsweredCannotMarkTheDeviceOffline() throws {
        var state = DeviceInternetState()
        let generation = try XCTUnwrap(startedGeneration(state.requestProbe(now: at(0))))
        state.relayReached()
        state.finishProbe(generation: generation, reachedInternet: false)
        XCTAssertFalse(state.isOffline)
    }

    func testEveryPhaseInWhichTheRelayAnsweredCountsAsRelayEvidence() {
        XCTAssertTrue(ConnectionPhase.transportOnline.provesRelayAnswered)
        XCTAssertTrue(ConnectionPhase.authenticating.provesRelayAnswered)
        XCTAssertTrue(ConnectionPhase.online.provesRelayAnswered)
        XCTAssertFalse(ConnectionPhase.connecting.provesRelayAnswered)
        XCTAssertFalse(ConnectionPhase.disconnected.provesRelayAnswered)
        XCTAssertFalse(ConnectionPhase.failed("x").provesRelayAnswered)
    }

    func testAFailureInsideTheIntervalGetsOneCheckWhenItEnds() throws {
        var state = DeviceInternetState()
        let first = try XCTUnwrap(startedGeneration(state.requestProbe(now: at(0))))
        state.finishProbe(generation: first, reachedInternet: true)
        XCTAssertEqual(state.requestProbe(now: at(5)), .deferred(until: at(10)))
        XCTAssertEqual(state.requestProbe(now: at(6)), DeviceInternetState.ProbeRequest.none)
        let deferred = try XCTUnwrap(state.deferredProbeDue(now: at(10)))
        state.finishProbe(generation: deferred, reachedInternet: false)
        XCTAssertTrue(state.isOffline)
    }

    func testAPutOffCheckIsDroppedWhenTheRelayAnswersFirst() throws {
        var state = DeviceInternetState()
        _ = try XCTUnwrap(startedGeneration(state.requestProbe(now: at(0))))
        XCTAssertEqual(state.requestProbe(now: at(5)), .deferred(until: at(10)))
        state.relayReached()
        XCTAssertNil(state.deferredProbeDue(now: at(10)))
    }

    func testNoCheckRunsWithoutANetwork() {
        var state = DeviceInternetState()
        state.pathChanged(satisfied: false)
        XCTAssertTrue(state.isOffline)
        XCTAssertEqual(state.requestProbe(now: at(100)), DeviceInternetState.ProbeRequest.none)
        XCTAssertNil(state.deferredProbeDue(now: at(110)))
    }

    func testANewNetworkForgetsTheLastFailedCheck() throws {
        var state = DeviceInternetState()
        let generation = try XCTUnwrap(startedGeneration(state.requestProbe(now: at(0))))
        state.finishProbe(generation: generation, reachedInternet: false)
        state.pathChanged(satisfied: true)
        XCTAssertFalse(state.isOffline)
        XCTAssertNotNil(startedGeneration(state.requestProbe(now: at(1))))
    }

    func testAnOfflineDeviceNamesItselfRatherThanTheConnection() {
        XCTAssertEqual(ConnectionPhase.failed("The relay could not be reached.").title(deviceOffline: true),
                       "No internet connection")
        XCTAssertEqual(ConnectionPhase.connecting.title(deviceOffline: true), "No internet connection")
        XCTAssertEqual(ConnectionPhase.online.title(deviceOffline: true), "Online")
        XCTAssertEqual(ConnectionPhase.failed("x").title(deviceOffline: false), "Connection failed")
    }

    func testAPhaseThatIsDownIsDistinguishableFromOneOnItsWayUp() {
        XCTAssertTrue(ConnectionPhase.disconnected.isDown)
        XCTAssertTrue(ConnectionPhase.failed("relay unreachable").isDown)
        XCTAssertTrue(ConnectionPhase.failed("relay unreachable").hasFailed)
        XCTAssertFalse(ConnectionPhase.disconnected.hasFailed)

        for phase: ConnectionPhase in [.connecting, .transportOnline, .authenticating, .online] {
            XCTAssertFalse(phase.isDown, "\(phase) is on its way up, not down")
            XCTAssertFalse(phase.hasFailed, "\(phase) has not failed")
        }
    }

    func testARestoreFailureIsHeldSeparatelyFromStillAwaiting() {
        let state = TerminalSurfaceState(route: testTerminalRoute(connectionID: testConnection()))
        XCTAssertTrue(state.isAwaitingCheckpoint)
        XCTAssertNil(state.restoreFailure)

        state.recordRestoreFailure("This terminal did not finish restoring.")

        XCTAssertEqual(state.restoreFailure, "This terminal did not finish restoring.")
        XCTAssertTrue(state.isAwaitingCheckpoint,
                      "Still awaiting, which is why the failure needs somewhere of its own to live")

        state.clearRestoreFailure()
        XCTAssertNil(state.restoreFailure)
    }

    func testReattachmentClearsAStaleFailure() {
        let state = TerminalSurfaceState(route: testTerminalRoute(connectionID: testConnection()))
        state.recordRestoreFailure("gone wrong")

        state.prepareForReattachment()

        XCTAssertNil(state.restoreFailure, "A cached surface must not come back wearing an old error")
        XCTAssertTrue(state.isAwaitingCheckpoint)
    }

    func testApplyingACheckpointClearsTheFailureAndStopsAwaiting() async throws {
        let route = testTerminalRoute(connectionID: testConnection())
        let state = TerminalSurfaceState(route: route)
        state.recordRestoreFailure("gone wrong")
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(),
                                      sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(transferID: UUID(), generation: UUID(), sequence: 3,
                chunkIndex: 0, chunkCount: 1, totalBytes: 1, bytes: Data([1])))

        state.apply(checkpoint: try XCTUnwrap(checkpoint))

        XCTAssertNil(state.restoreFailure)
        XCTAssertFalse(state.isAwaitingCheckpoint)
    }
}

private func testConnection(hostID: UUID = UUID()) -> SavedConnectionID {
    SavedConnectionID(relayOrigin: "https://relay.example.test", accountID: UUID(), hostID: hostID)
}

private func testTerminalRoute(connectionID: SavedConnectionID) -> TerminalRoute {
    TerminalRoute(connectionID: connectionID, workspaceID: UUID(), groupID: UUID(),
                  tabID: UUID(), sessionID: UUID(), title: "Shell")
}

private enum SceneLifetimeContext {
    @TaskLocal static var marker = 0
}
