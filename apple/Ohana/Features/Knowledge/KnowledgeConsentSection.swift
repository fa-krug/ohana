import SwiftUI

/// Settings → Knowledge: whether the family's documents go to its AI provider, which only an editor
/// allows, for that provider alone (another one is asked for anew). Viewers see how it is. Nothing
/// without the AI set up and with a server from before it.
struct KnowledgeConsentSection: View {
    let consent: KnowledgeAIConsent?
    /// The status after a change.
    let reload: () async -> Void
    @Environment(FamilyContext.self) private var family
    @State private var busy = false
    @State private var stopping = false
    /// Who allowed it and when (GET /ai/settings).
    @State private var given: AssistantSettings.Documents?

    var body: some View {
        if let consent, consent.needed || consent.allowed {
            Section {
                if let host = consent.host, !host.isEmpty { AIProviderRow(host: host) }
                Text("""
                    Every document’s text, and every page of PDFs and pictures as an image, go to this provider \
                    by themselves: for summaries, search words and reading scans. The assistant then finds what \
                    is in them.
                    """)
                    .fixedSize(horizontal: false, vertical: true)
                if consent.allowed {
                    if let name = given?.by, !name.isEmpty { LabeledContent("Allowed by") { Text(verbatim: name) } }
                    if let date = given?.at.flatMap(Date.server) {
                        LabeledContent("Allowed on") { Text(date, format: .dateTime.day().month().year()) }
                    }
                }
                if family.knowledgeEditable {
                    if consent.allowed {
                        Button("Stop Allowing", role: .destructive) { stopping = true }
                            .disabled(busy)
                    } else {
                        Button("Allow") { set(true, consent) }
                            .disabled(busy)
                    }
                    PrivacyPolicyLink()
                }
            } header: {
                Text("Documents and the AI")
            } footer: {
                if consent.allowed {
                    Text("Allowed for the whole family, also for documents added later.")
                } else if family.knowledgeEditable {
                    Text("Nothing goes there until an editor allows it. Searching the documents works without it.")
                } else {
                    Text("Not allowed: none of the documents go there. An editor of the family can allow it.")
                }
            }
            .task(id: consent) { await loadGiven(consent) }
            .alert("Stop sending documents to the AI?", isPresented: $stopping) {
                Button("Stop Allowing", role: .destructive) { set(false, consent) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("""
                    Nothing more is sent, and the assistant no longer finds what is in the documents. Summaries \
                    written so far stay.
                    """)
            }
        }
    }

    private func loadGiven(_ consent: KnowledgeAIConsent) async {
        guard consent.allowed else {
            given = nil
            return
        }
        given = try? await AssistantChatStore.settingsRequest(family.api).fetchOrSaved().documents
    }

    private func set(_ allowed: Bool, _ consent: KnowledgeAIConsent) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await family.api.setDocumentsAllowed(allowed, host: consent.host)
            } catch APIError.http(status: 409, _) {
                // Named after the reload: it has to be seen before it is allowed.
                ErrorBanner.shared.show(String(localized: """
                    The family uses another AI provider now. Check it and allow it again.
                    """))
            } catch {
                ErrorBanner.shared.show(error)
            }
            family.knowledge.forgetScanStatus()
            family.knowledgeFiles?.scanStatus.forget()
            await reload()
            family.didChange(.knowledge, .settings)
            // The pages of what was read without them are asked for now.
            if allowed { family.indexKnowledge(force: true) }
        }
    }
}

/// On the knowledge page, for editors while nobody allowed the documents to go to the AI: a quiet row
/// that leads to the settings, until it's closed on this device (another provider asks once more).
struct KnowledgeConsentHint: View {
    let consent: KnowledgeAIConsent?
    /// The list's column.
    let width: CGFloat
    @Environment(FamilyContext.self) private var family
    /// The families whose hint was closed, "<family>|<host>".
    @AppStorage("knowledgeConsentHintClosed") private var closed = ""

    static func shows(_ consent: KnowledgeAIConsent?, canEdit: Bool, familyID: String, closed: String) -> Bool {
        guard let consent, consent.needed, canEdit else { return false }
        return !closed.split(separator: "\n").contains { $0 == key(consent, familyID) }
    }

    static func key(_ consent: KnowledgeAIConsent, _ familyID: String) -> String {
        "\(familyID)|\(consent.host ?? "")"
    }

    var body: some View {
        if let consent, Self.shows(consent, canEdit: family.knowledgeEditable, familyID: family.api.familyID,
                                   closed: closed) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Button(action: openSettings) { label }
                    .accessibilityHint(Text("Opens the settings"))
                Button("Dismiss", systemImage: "xmark") { close(consent) }
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: width)
            .frame(maxWidth: .infinity)
        }
    }

    private var label: some View {
        Label("Summaries need an editor’s consent to the AI provider.", systemImage: "sparkles")
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
    }

    private func openSettings() { family.open(.settings(.knowledge)) }

    private func close(_ consent: KnowledgeAIConsent) {
        closed += Self.key(consent, family.api.familyID) + "\n"
    }
}
