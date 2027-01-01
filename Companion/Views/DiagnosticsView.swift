import SwiftUI

/// Shows what the connection has been doing and lets the user share it.
///
/// Collection is off until asked for, and nothing leaves the device until the user shares it.
struct DiagnosticsView: View {
    @AppStorage("collectDiagnostics") private var collectDiagnostics = false
    @State private var entries: [DiagnosticsEntry] = []
    @State private var exportURL: URL?

    var body: some View {
        List {
            Section {
                Toggle("Collect diagnostics", isOn: $collectDiagnostics)
                    .accessibilityIdentifier("collect-diagnostics")
            } footer: {
                Text("Records connection and control events. Terminal content and input stay private.")
                    .foregroundStyle(Color(uiColor: .label).opacity(0.82))
            }

            if let exportURL {
                Section {
                    ShareLink(item: exportURL) { Label("Share diagnostics", systemImage: "square.and.arrow.up") }
                        .accessibilityIdentifier("share-diagnostics")
                }
            }

            if !entries.isEmpty {
                Section("Recent") {
                    ForEach(entries.reversed()) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.message)
                                .font(.callout)
                            Text(entry.at, format: .dateTime.hour().minute().second())
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            if let detail = entry.detail {
                                Text(detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
            } else {
                Section {
                    ContentUnavailableView("Nothing recorded yet", systemImage: "waveform.path",
                                           description: Text(collectDiagnostics
                                               ? "Events appear here as the app connects and reconnects."
                                               : "Turn on Collect diagnostics to start recording."))
                }
            }
        }
        .navigationTitle("Diagnostics")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Clear", systemImage: "trash") {
                    Task {
                        await DiagnosticsLog.shared.clear()
                        // The export sits in a shared temporary directory, so clearing has to take
                        // it too rather than leave the entries readable after they are gone.
                        if let exportURL { try? FileManager.default.removeItem(at: exportURL) }
                        exportURL = nil
                        await reload()
                    }
                }
                .disabled(!collectDiagnostics && entries.isEmpty && exportURL == nil)
                .accessibilityIdentifier("clear-diagnostics")
            }
        }
        .task { await reload() }
        .onChange(of: collectDiagnostics) { _, enabled in
            Task {
                await DiagnosticsLog.shared.setEnabled(enabled)
                await reload()
            }
        }
        .refreshable { await reload() }
    }

    private func reload() async {
        entries = await DiagnosticsLog.shared.recent(limit: 200)
        exportURL = await writeExport()
    }

    /// Written to a file so the share sheet offers it as an attachment rather than a wall of text.
    private func writeExport() async -> URL? {
        let text = await DiagnosticsLog.shared.exportText()
        guard !text.isEmpty else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appending(path: "myterm-diagnostics.txt", directoryHint: .notDirectory)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }
}
