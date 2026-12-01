import MyTermCore
import MyTermUI
import SwiftUI

struct WebLinkDestinationPicker: View {
    let title: String
    @Binding var destination: WebLinkDestination
    let installedBrowsers: [ExternalBrowser]

    var body: some View {
        Picker(title, selection: $destination) {
            Text("MyTerm").tag(WebLinkDestination.myterm)
            Text("Default browser").tag(WebLinkDestination.systemDefaultBrowser)
            if !installedBrowsers.isEmpty {
                Divider()
                ForEach(installedBrowsers) { browser in
                    Text(browser.name)
                        .tag(WebLinkDestination.application(bundleIdentifier: browser.bundleIdentifier))
                }
            }
            if case .application(let bundleIdentifier) = destination,
               !installedBrowsers.contains(where: { $0.bundleIdentifier == bundleIdentifier }) {
                Divider()
                Text("\(bundleIdentifier) (not installed)").tag(destination)
            }
        }
        .labelsHidden()
    }
}

struct WebLinkRulesControl: View {
    @Binding var rules: [WebLinkRule]
    let installedBrowsers: [ExternalBrowser]
    @State private var isEditing = false

    var body: some View {
        Button(rules.isEmpty ? "Add Rules…" : "Edit Rules (\(rules.count))…") {
            isEditing = true
        }
        .sheet(isPresented: $isEditing) {
            WebLinkRulesEditor(rules: $rules, installedBrowsers: installedBrowsers)
        }
    }
}

private struct WebLinkRulesEditor: View {
    private struct Draft: Identifiable {
        let id = UUID()
        var rule: WebLinkRule
    }

    @Environment(\.dismiss) private var dismiss
    @Binding private var rules: [WebLinkRule]
    @State private var drafts: [Draft]
    @State private var domainToFocus: UUID?
    @FocusState private var focusedDomain: UUID?
    private let installedBrowsers: [ExternalBrowser]

    init(rules: Binding<[WebLinkRule]>, installedBrowsers: [ExternalBrowser]) {
        _rules = rules
        let existing = rules.wrappedValue
        _drafts = State(initialValue: existing.isEmpty
                        ? [Draft(rule: WebLinkRule(domain: "", destination: .myterm))]
                        : existing.map { Draft(rule: $0) })
        self.installedBrowsers = installedBrowsers
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Browser rules")
                .font(Theme.Font.ui(16, weight: .semibold))
            Text("Rules match an exact domain. A path like /docs also matches /docs/start. Leave the path blank for the whole domain. The longest path wins, then the first rule if tied.")
                .font(Theme.Font.ui(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if !drafts.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach($drafts) { $draft in
                                ruleRow($draft.rule, id: draft.id)
                                    .id(draft.id)
                                    .onAppear {
                                        if domainToFocus == draft.id {
                                            focusedDomain = draft.id
                                            domainToFocus = nil
                                        }
                                    }
                            }
                        }
                        .padding(4)
                    }
                    .onChange(of: drafts.count) { previousCount, count in
                        if count > previousCount, let id = drafts.last?.id {
                            proxy.scrollTo(id, anchor: .bottom)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }

            HStack {
                Button("Add Rule", systemImage: "plus") {
                    let draft = Draft(rule: WebLinkRule(domain: "", destination: .myterm))
                    domainToFocus = draft.id
                    drafts.append(draft)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    rules = drafts.map(\.rule)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(drafts.map(\.rule) == rules
                          || drafts.contains { !$0.rule.hasValidDomain || !$0.rule.hasValidPath })
            }
        }
        .padding(20)
        .frame(width: 610)
    }

    private func ruleRow(_ rule: Binding<WebLinkRule>, id: UUID) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                TextField("Domain", text: rule.domain, prompt: Text("example.com"))
                    .labelsHidden()
                    .focused($focusedDomain, equals: id)
                    .modifier(SettingsFieldOutline())
                TextField("Path prefix", text: rule.pathPrefix, prompt: Text("/docs (optional)"))
                    .labelsHidden()
                    .modifier(SettingsFieldOutline())
                WebLinkDestinationPicker(
                    title: "Browser for this rule",
                    destination: rule.destination,
                    installedBrowsers: installedBrowsers
                )
                .frame(width: 170)
                Button {
                    drafts.removeAll { $0.id == id }
                } label: {
                    Image(systemName: "minus.circle")
                }
                .accessibilityLabel("Remove rule for \(rule.wrappedValue.domain)")
                .help("Remove rule")
            }
            if !rule.wrappedValue.hasValidDomain {
                Text("Enter a domain such as example.com.")
                    .foregroundStyle(Theme.textSecondary)
            } else if !rule.wrappedValue.hasValidPath {
                Text("Enter a valid URL path such as /docs. Omit the query and fragment.")
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .font(Theme.Font.ui(12))
    }
}
