import MyTermUI
import SwiftUI

/// Asks for a folder on another server: one used before, or one found by browsing it.
struct ServerFolderSheet: View {
    let request: ServerFolderPicks.Request
    let choose: (String?) -> Void
    @State private var browser = ServerFolderBrowser()
    @State private var filter = ""
    @State private var typedPath = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose a folder on \(request.serverName)").font(.headline)
            TextField("Filter folders, start with . for hidden", text: $filter)
                .onSubmit { browser.filter(filter) }
            TextField("Full path, then Return", text: $typedPath)
                .onSubmit { browser.go(to: typedPath) }
            HStack {
                Button("Up", systemImage: "arrow.up") { browser.goUp() }
                    .disabled(browser.path == "/")
                Text(browser.path).lineLimit(1).truncationMode(.head)
            }
            List {
                if !request.usedFolders.isEmpty {
                    Section("Used before") {
                        ForEach(request.usedFolders, id: \.self) { folder in
                            Button(folder) { choose(folder) }.buttonStyle(.plain)
                        }
                    }
                }
                Section("Folders") {
                    if let problem = browser.problem {
                        Text(problem).foregroundStyle(.secondary)
                        Button("Retry") { browser.reload() }
                    } else if browser.isLoading {
                        ProgressView().controlSize(.small)
                    }
                    ForEach(browser.names, id: \.self) { name in
                        Button(name, systemImage: "folder") { browser.open(name) }.buttonStyle(.plain)
                    }
                    if browser.isTruncated {
                        Text("Only the first folders are listed.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { choose(nil) }.keyboardShortcut(.cancelAction)
                Button("Use This Folder") { choose(browser.path) }.disabled(browser.path == "/")
            }
        }
        .padding()
        .frame(width: 460, height: 480)
        .onChange(of: browser.path) { filter = "" }
        .task(id: browser.request) { await browser.load(from: request.session) }
    }
}
