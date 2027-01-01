import QuickLook
import MyTermRemote
import SwiftUI

/// Copies a file from a server a piece at a time.
enum ServerFileDownload {
    /// The whole file is held on the phone, and every piece crosses the relay.
    static let maximumBytes: Int64 = 64 * 1024 * 1024

    enum Failure: LocalizedError, Equatable {
        case tooLarge(Int64)
        case changed

        var errorDescription: String? {
            switch self {
            case let .tooLarge(size):
                "This file is \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)), "
                    + "too large to open here."
            case .changed: "The file changed while it was being read. Open it again."
            }
        }
    }

    /// Writes the file to `destination`, which holds nothing partial if this throws.
    @MainActor
    static func run(to destination: URL,
                    progress: @MainActor (Double) -> Void = { _ in },
                    parts: AsyncThrowingStream<AccountFileChunk, Error>) async throws {
        var contents = Data()
        var size: Int64?
        for try await chunk in parts {
            guard chunk.size <= maximumBytes else { throw Failure.tooLarge(chunk.size) }
            guard chunk.offset == Int64(contents.count), size == nil || chunk.size == size else {
                throw Failure.changed
            }
            size = chunk.size
            contents.append(chunk.data)
            progress(chunk.size == 0 ? 1 : Double(contents.count) / Double(chunk.size))
        }
        // A cancelled stream ends early without saying so.
        try Task.checkCancellation()
        guard Int64(contents.count) == size else { throw Failure.changed }
        try contents.write(to: destination, options: [.atomic, .completeFileProtection])
    }
}

struct ServerFileView: View {
    let scene: SceneModel
    let request: ServerFileRequest
    @Environment(\.dismiss) private var dismiss
    @State private var file: URL?
    @State private var preview: URL?
    @State private var progress = 0.0
    @State private var failure: String?
    @State private var attempt = 0

    private var name: String { URL(fileURLWithPath: request.path).lastPathComponent }

    var body: some View {
        NavigationStack {
            Group {
                if let file {
                    VStack(spacing: 16) {
                        Label(name, systemImage: "doc").font(.headline)
                        Button("Preview") { preview = file }.buttonStyle(.borderedProminent)
                        ShareLink(item: file) { Label("Share", systemImage: "square.and.arrow.up") }
                    }
                } else if let failure {
                    ContentUnavailableView {
                        Label("The file could not be opened", systemImage: "doc.badge.ellipsis")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button("Try again") { attempt += 1 }
                    }
                } else {
                    ProgressView("Reading \(name)", value: progress).padding()
                }
            }
            .navigationTitle(scene.account?.serverName(request.serverID) ?? name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .quickLookPreview($preview)
        }
        .task(id: attempt) { await download() }
        .onDisappear { remove() }
    }

    private func download() async {
        failure = nil
        progress = 0
        do {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("server-files-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent(name)
            try await ServerFileDownload.run(to: destination, progress: { progress = $0 },
                                             parts: try scene.fileContents(request))
            file = destination
            preview = destination
        } catch is CancellationError {
            return
        } catch {
            failure = error.localizedDescription
        }
    }

    private func remove() {
        // QuickLook covering this view also reports it as gone.
        guard preview == nil, let file else { return }
        do { try FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        catch {
            Task {
                await DiagnosticsLog.shared.record(category: "files", "temporary copy not removed",
                                                   detail: error.localizedDescription)
            }
        }
    }
}
