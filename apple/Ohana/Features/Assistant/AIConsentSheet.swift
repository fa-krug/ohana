import SwiftUI

extension View {
    /// Shows the consent sheet for what `prompt` asks. Attached where the person is: a sheet of the page
    /// under another sheet wouldn't show. `presents`: this view is the one on screen.
    func aiConsentSheet(_ prompt: AIConsentPrompt, presents: Bool = true) -> some View {
        modifier(AIConsentPresenter(prompt: prompt, presents: presents))
    }
}

private struct AIConsentPresenter: ViewModifier {
    let prompt: AIConsentPrompt
    let presents: Bool

    private var request: Binding<AIConsentPrompt.Request?> {
        Binding { presents ? prompt.request : nil } set: { if $0 == nil { prompt.answer(false) } }
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: request, onDismiss: prompt.dismissed) { request in
                AIConsentSheet(request: request, answer: prompt.answer).errorBanner()
            }
            // Gone with the question open (a notification led elsewhere): nobody is left to answer.
            .onDisappear { prompt.dismissed() }
    }
}

/// Before the first of a person's data goes to the family's AI provider: who gets it, what, and what of
/// this device to share. **Agree** or **Not Now** (Return and Esc on the Mac); swiping it away is Not Now.
struct AIConsentSheet: View {
    let request: AIConsentPrompt.Request
    let answer: (Bool) -> Void
    /// Kept only with Agree.
    @State private var calendars: Bool
    @State private var reminders: Bool

    init(request: AIConsentPrompt.Request, answer: @escaping (Bool) -> Void) {
        self.request = request
        self.answer = answer
        _calendars = State(initialValue: request.consent.shares(.calendars))
        _reminders = State(initialValue: request.consent.shares(.reminders))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("""
                        Your family uses an AI provider for the assistant. If you agree, what is listed here \
                        goes there through your family’s server, whenever you use these features.
                        """)
                        .fixedSize(horizontal: false, vertical: true)
                    if !request.provider.host.isEmpty { AIProviderRow(host: request.provider.host) }
                }
                Section("What Is Sent") {
                    row("Your messages and what you attach to them", "bubble.left.and.text.bubble.right")
                    row("""
                        What the assistant reads to answer you: the family’s names, ages and home address, \
                        calendar, chores, meals, finances, appointments, health records and, if an editor \
                        allowed it, documents
                        """,
                        "person.2")
                    row("The text of letters you scan", "doc.text.viewfinder")
                    row("Pages of a vaccination booklet you scan, with the name and birthday of whose it is", "syringe")
                    row("Transactions to sort into categories", "tag")
                }
                AISharingSection(calendars: $calendars, reminders: $reminders)
                Section {
                    PrivacyPolicyLink()
                } footer: {
                    Text("Without it Ohana works on, without the AI. You can change your mind in Settings → Assistant.")
                }
            }
            .formStyle(.grouped)
            .readableWidth()
            .navigationTitle("Use the AI?")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not Now") { answer(false) }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Agree", action: agree)
                        .buttonStyle(.glassProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 540, minHeight: 520, idealHeight: 680)
        #endif
    }

    private func row(_ text: LocalizedStringKey, _ systemImage: String) -> some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(ModuleTint.assistant).accessibilityHidden(true)
        }
    }

    private func agree() {
        request.consent.setShares(.calendars, calendars)
        request.consent.setShares(.reminders, reminders)
        answer(true)
    }
}

/// "AI provider  api.openai.com"
struct AIProviderRow: View {
    let host: String

    var body: some View {
        LabeledContent("AI provider") { Text(verbatim: host) }
    }
}

/// What of this device goes with every message to the assistant: two switches, off at first. Turning one
/// on asks for the system's permission if needed, and stays off without it.
struct AISharingSection: View {
    @Binding var calendars: Bool
    @Binding var reminders: Bool
    /// Turned on, but the system doesn't allow it.
    @State private var refused: Set<AIConsent.Sharing> = []

    var body: some View {
        Section {
            Toggle("Share my calendars", isOn: binding($calendars, .calendars))
            if refused.contains(.calendars) {
                refusal("Ohana has no access to your calendars.", DeviceCalendarStore.settingsURL)
            }
            Toggle("Share my reminders", isOn: binding($reminders, .reminders))
            if refused.contains(.reminders) {
                refusal("Ohana has no access to your reminders.", RemindersStore.settingsURL)
            }
        } header: {
            Text("This device")
        } footer: {
            Text("""
                If on, your events from a week back to three months ahead, or your open reminders, go with every \
                message, so the assistant can answer about them. The calendar sync and the shopping list work \
                without it.
                """)
        }
        .onAppear(perform: check)
    }

    private func refusal(_ text: LocalizedStringKey, _ settings: URL?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(text, systemImage: "exclamationmark.triangle").labelStyle(.status(.orange))
            if let settings { Link(destination: settings) { Label("Open Settings", systemImage: "gear") } }
        }
        .font(.callout)
    }

    private func binding(_ value: Binding<Bool>, _ sharing: AIConsent.Sharing) -> Binding<Bool> {
        Binding { value.wrappedValue } set: { isOn in
            value.wrappedValue = isOn
            refused.remove(sharing)
            guard isOn else { return }
            Task {
                if await Self.allowed(sharing) { return }
                value.wrappedValue = false
                refused.insert(sharing)
            }
        }
    }

    /// On, and the system's permission taken away since: nothing goes.
    private func check() {
        DeviceCalendarStore.shared.refreshAccess()
        RemindersStore.shared.refreshAccess()
        if calendars, !DeviceCalendarStore.shared.hasAccess { refused.insert(.calendars) }
        if reminders, !RemindersStore.shared.access.isGranted { refused.insert(.reminders) }
    }

    private static func allowed(_ sharing: AIConsent.Sharing) async -> Bool {
        switch sharing {
        case .calendars:
            return await AppleCalendarSync.shared.requestAccess()
        case .reminders:
            return (try? await RemindersStore.shared.requestAccess()) == true
        }
    }
}

/// Settings → Assistant: the person's own consent on this device (editors and viewers alike): whether
/// they agreed, what of the device is shared, and taking it back. Not in the demo.
struct AIConsentSettings: View {
    let api: FamilyAPI
    let provider: AIProvider
    @State private var prompt = AIConsentPrompt()
    @State private var withdrawing = false
    /// Grows with each change here: the consent is read anew.
    @State private var changes = 0

    private var consent: AIConsent { AIConsent(api: api) }

    var body: some View {
        if provider.configured, !api.client.isDemo {
            let _ = changes // swiftlint:disable:this redundant_discardable_let - a view builder
            let agreed = consent.agreement(with: provider) != nil
            Section {
                if !provider.host.isEmpty { AIProviderRow(host: provider.host) }
                if agreed {
                    Button("Withdraw Consent", role: .destructive) { withdrawing = true }
                } else {
                    Button("Review and Agree") {
                        Task {
                            _ = await prompt.ask(provider, consent: consent)
                            changes += 1
                        }
                    }
                }
                // Here: this row stays whatever the answer is.
                PrivacyPolicyLink()
                    .aiConsentSheet(prompt)
                    .alert("Withdraw your consent?", isPresented: $withdrawing) {
                        Button("Withdraw Consent", role: .destructive) {
                            consent.withdraw()
                            changes += 1
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("""
                            Nothing more is sent from this device. What was sent before stays with the provider \
                            and in your chats.
                            """)
                    }
            } header: {
                Text("Your Consent")
            } footer: {
                Text(agreed
                     ? """
                         You agreed that what you send to the assistant, and what it reads to answer, goes to \
                         this provider.
                         """
                     : "Nothing of yours goes to the AI provider from this device until you agree.")
            }
            if agreed { AISharingSection(calendars: shares(.calendars), reminders: shares(.reminders)) }
        }
    }

    private func shares(_ sharing: AIConsent.Sharing) -> Binding<Bool> {
        Binding { consent.shares(sharing) } set: { isOn in
            consent.setShares(sharing, isOn)
            changes += 1
        }
    }
}
