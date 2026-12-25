import CoreGraphics
import Foundation
import Testing
@testable import Ohana

/// Each person's consent to the family's AI provider: whose it is, for which provider, and that nothing
/// goes out without it.
@MainActor
struct AIConsentTests { // swiftlint:disable:this type_body_length - every way to the AI
    private func provider(_ host: String = TestConsent.host) -> AIProvider {
        AIProvider(configured: true, host: host, sortsWithoutAI: true)
    }

    // MARK: Kept

    @Test func isForOnePersonFamilyServerAndProvider() throws {
        let server = ConsentServer()
        let api = server.api()
        let consent = AIConsent(api: api)
        #expect(consent.agreement(with: provider()) == nil)
        #expect(consent.agree(to: provider())?.host == TestConsent.host)
        #expect(AIConsent(api: api).agreement(with: provider())?.host == TestConsent.host)
        // Another provider is asked for anew; back to the first, it counts again.
        #expect(consent.agreement(with: provider("other.example")) == nil)
        #expect(consent.agreement(with: provider()) != nil)
        // Another person, family or server.
        #expect(AIConsent(api: server.api(account: "u2")).agreement(with: provider()) == nil)
        #expect(AIConsent(api: FamilyAPI(client: api.client, familyID: "f2")).agreement(with: provider()) == nil)
        #expect(AIConsent(api: ConsentServer().api()).agreement(with: provider()) == nil)
        // Not known whose it would be: never.
        let nobody = AIConsent(api: server.api(account: nil))
        #expect(nobody.agree(to: provider()) == nil && nobody.agreement(with: provider()) == nil && !nobody.canAsk)
    }

    @Test func endsWithWithdrawingAndSigningOut() {
        let server = ConsentServer(), other = ConsentServer()
        let consent = AIConsent(api: server.api()), elsewhere = AIConsent(api: other.api())
        for each in [consent, elsewhere] {
            each.agree(to: provider())
            each.setShares(.calendars, true)
        }
        consent.withdraw()
        #expect(consent.agreement(with: provider()) == nil && !consent.shares(.calendars))
        // Asked for only when the person starts it, not by itself.
        #expect(consent.declined(provider()))
        #expect(elsewhere.agreement(with: provider()) != nil)
        AIConsent.forget(server: URL(string: "https://\(other.host)")!)
        #expect(elsewhere.agreement(with: provider()) == nil && !elsewhere.shares(.calendars))
        #expect(consent.declined(provider()))
    }

    @Test func theDemoIsNeverAsked() async {
        let api = FamilyAPI(client: APIClient(demo: DemoServer()), familyID: DemoServer.familyID)
        #expect(AIConsent(api: api).agreement(with: provider()) != nil)
        #expect(!AIConsent(api: api).shares(.calendars))
    }

    @Test func readsTheProvider() throws {
        let new = try JSONDecoder().decode(AssistantSettings.self, from: Data("""
        {"configured":true,"canEdit":false,"model":"m","allowWrites":true,"providerHost":"API.OpenAI.com",
         "documents":{"allowed":true,"at":"2026-12-25T10:00:00.000Z","by":"Anna"}}
        """.utf8))
        #expect(new.provider == AIProvider(configured: true, host: "api.openai.com", sortsWithoutAI: true))
        #expect(new.documents == .init(allowed: true, at: "2026-12-25T10:00:00.000Z", by: "Anna"))
        // An older server: from the address, which only editors get.
        let old = try JSONDecoder().decode(AssistantSettings.self, from: Data("""
        {"configured":true,"canEdit":true,"baseUrl":"https://api.mistral.ai/v1","model":"m","allowWrites":true}
        """.utf8))
        #expect(old.provider == AIProvider(configured: true, host: "api.mistral.ai", sortsWithoutAI: false))
        #expect(old.documents == nil)
        let home = AssistantSettings(configured: true, canEdit: true, baseUrl: "http://NAS.local:11434/v1", model: "m",
                                     allowWrites: true)
        #expect(home.provider.host == "nas.local:11434")
    }

    // MARK: Asking

    @Test func theSheetsAnswerReachesWhoWaits() async {
        let server = ConsentServer()
        let consent = AIConsent(api: server.api()), prompt = AIConsentPrompt()
        let refused = Task { await prompt.ask(provider(), consent: consent) }
        #expect(await until { prompt.request != nil })
        prompt.answer(false)
        #expect(prompt.request == nil)
        prompt.dismissed()
        #expect(await refused.value == nil && consent.declined(provider()))

        // Two who wait: one sheet.
        let first = Task { await prompt.ask(provider(), consent: consent) }
        let second = Task { await prompt.ask(provider(), consent: consent) }
        #expect(await until { prompt.request != nil })
        try? await Task.sleep(for: .milliseconds(20))
        prompt.answer(true)
        prompt.dismissed()
        #expect(await first.value?.host == TestConsent.host)
        #expect(await second.value?.host == TestConsent.host)
        // There by then: no sheet.
        #expect(await prompt.ask(provider(), consent: consent) != nil && prompt.request == nil)
    }

    // MARK: The device's calendars and reminders

    @Test func theDeviceIsReadOnlyWhenShared() async {
        let api = ConsentServer().api()
        let consent = AIConsent(api: api)
        var read = 0
        #expect(await consent.shared(.reminders) { read += 1; return "x" } == nil && read == 0)
        consent.setShares(.reminders, true)
        #expect(await consent.shared(.reminders) { read += 1; return "x" } == "x" && read == 1)
        // Each on its own.
        #expect(await consent.shared(.calendars) { read += 1; return "x" } == nil && read == 1)
        consent.setShares(.reminders, false)
        #expect(await AssistantRemindersContext.current(for: api) == nil)
        #expect(await AssistantCalendarContext.current(for: api) == nil)
    }

    // MARK: Chats

    private func store(_ server: ConsentServer, items: [AssistantItem] = [],
                       status: String = "idle") -> AssistantChatStore {
        server.assistant()
        let store = AssistantChatStore(api: server.api())
        store.setSettings(TestConsent.settings())
        store.show(AssistantChat(id: "c1", title: "C", status: status, items: items, rev: 1, usage: nil,
                                 page: "overview",
                                 queued: []))
        return store
    }

    @Test func aMessageWithoutConsentGoesNowhere() async {
        let server = ConsentServer()
        let store = store(server)
        #expect(!store.hasConsent)
        // Nobody looks at the chat: not asked, not sent.
        await #expect(throws: AssistantStoreError.notAgreed) { try await store.send("Hi") }
        // Not Now.
        store.addViewer()
        let sending = Task { try await store.send("Hi") }
        #expect(await until { store.consentPrompt.request != nil })
        #expect(store.consentPrompt.request?.provider.host == TestConsent.host)
        store.consentPrompt.answer(false)
        store.consentPrompt.dismissed()
        await #expect(throws: AssistantStoreError.notAgreed) { try await sending.value }
        #expect(store.current?.items.isEmpty == true && !store.sending)
        #expect(server.sent.isEmpty)
        store.unfollow()
    }

    @Test func aMessageGoesOutOnceAgreed() async throws {
        let server = ConsentServer()
        let store = store(server)
        store.addViewer()
        let sending = Task { try await store.send("Hi") }
        #expect(await until { store.consentPrompt.request != nil })
        store.consentPrompt.answer(true)
        store.consentPrompt.dismissed()
        try await sending.value
        #expect(await until { !server.sent("/ai/chats/c1/messages").isEmpty })
        let body = try #require(server.sent("/messages").first).json
        #expect(body["text"] as? String == "Hi")
        // Agreed, but nothing of the device is shared.
        #expect(body["appleCalendar"] == nil && body["reminders"] == nil)
        #expect(store.hasConsent)
        store.unfollow()
        // The provider changed: asked anew.
        store.setSettings(TestConsent.settings(host: "other.example"))
        #expect(!store.hasConsent)
    }

    @Test func aWaitingMessageAndCardsNeedItToo() async {
        let running = ConsentServer()
        let busy = store(running, items: [.user(text: "Hi", attachments: [])], status: "running")
        #expect(busy.busy)
        await #expect(throws: AssistantStoreError.notAgreed) { try await busy.send("More") }

        let server = ConsentServer()
        let question = AssistantQuestion(id: "q1", question: "Which?", options: ["A"], multiple: false, answer: nil,
                                         skipped: false)
        let asked = store(server, items: [.question(question)])
        asked.answer(selected: ["A"], text: "")
        #expect(asked.openQuestion() != nil && !asked.sending)

        let notes = AssistantNotesEdit(id: "n1", summary: "S", ops: [], answer: nil, skipped: false)
        let edited = store(server, items: [.notes(notes)])
        #expect(await edited.applyNotes("n1") == .notAgreed)
        edited.declineNotes("n1")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(edited.openNotesEdit() != nil)
        #expect(running.sent.isEmpty && server.sent.isEmpty)
    }

    @Test func pagesAreNotSentByThemselvesWithoutIt() async throws {
        let server = ConsentServer()
        let json = """
        {"id":"p1","summary":"Look","documentId":"d1","name":"A.pdf","path":"A.pdf","hash":"h",
         "pages":[1],"total":1,"auto":true}
        """
        let request = try JSONDecoder().decode(AssistantPagesRequest.self, from: Data(json.utf8))
        let store = store(server, items: [.pages(request)])
        store.addViewer()
        await store.sendPages("p1", asks: false)
        #expect(store.consentPrompt.request == nil && store.openPages() != nil && server.sent.isEmpty)
        store.unfollow()
    }

    // MARK: Transactions

    private func finance(_ server: ConsentServer) -> FinanceStore {
        server.answer("POST /ai/categorize",
                      #"{"changed":0,"matched":0,"considered":0,"remaining":0,"ai":false,"#
                          + #""inverse":[],"assignments":[]}"#)
        let family = FamilySummary(id: "f1", name: "Family", role: .editor, memberCount: 1)
        return FinanceStore(family: FamilyContext(family: family, api: server.api()))
    }

    @Test func importedTransactionsAreSortedLikeSimilarOnesWithoutIt() async throws {
        let server = ConsentServer()
        server.assistant()
        let store = finance(server)
        await store.categorize(ids: ["t1"])
        await store.categorizeReceipt("t2")
        // Sorted by itself: nobody is asked.
        #expect(store.consentPrompt.request == nil)
        #expect(server.sent("/ai/categorize").map { $0.json["similarOnly"] as? Bool } == [true, true])

        AIConsent(api: server.api()).agree(to: provider())
        await store.categorize(ids: ["t3"])
        #expect(server.sent("/ai/categorize").count == 3)
        #expect(server.sent("/ai/categorize").last?.json["similarOnly"] == nil)
    }

    @Test func sortingAsksAndNotNowSortsWithoutTheAI() async {
        let server = ConsentServer()
        server.assistant()
        let store = finance(server)
        let refused = Task { await store.autoCategorize() }
        #expect(await until { store.consentPrompt.request != nil })
        #expect(server.sent.isEmpty)
        store.consentPrompt.answer(false)
        store.consentPrompt.dismissed()
        await refused.value
        #expect(server.sent("/ai/categorize").map { $0.json["similarOnly"] as? Bool } == [true])
        let agreed = Task { await store.autoCategorize() }
        #expect(await until { store.consentPrompt.request != nil })
        store.consentPrompt.answer(true)
        store.consentPrompt.dismissed()
        await agreed.value
        #expect(server.sent("/ai/categorize").last?.json["similarOnly"] == nil)
    }

    @Test func anOlderServerGetsNothingToSort() async throws {
        // It ignores `similarOnly` and would ask its AI.
        let server = ConsentServer()
        server.assistant(old: true)
        await finance(server).categorize(ids: ["t1"])
        #expect(server.sent.isEmpty)
        // Without an AI it can't.
        let without = ConsentServer()
        without.assistant(configured: false, old: true)
        #expect(try await finance(without).sorting(asks: true) == .similarOnly)
    }

    // MARK: Letters

    @Test func aLetterWithoutConsentStaysOnTheDevice() async throws {
        let server = ConsentServer()
        server.assistant()
        server.answer("POST /ai/letter", #"{"ai":true,"items":[{"op":"task","title":"Sign"}]}"#)
        let review = LetterReview(images: [LetterFilingTests.image()], finder: FamilyLetterFinder(api: server.api()),
                                  settings: LetterFilingTests.settings(), today: LetterFindTests.today)
        review.took(LetterFindTests.pages(["Elternbrief", "Bis 12.11. unterschreiben"]))
        #expect(await until { review.consentPrompt.request != nil })
        review.consentPrompt.answer(false)
        review.consentPrompt.dismissed()
        await review.findTask?.value
        #expect(review.finding == .notAgreed && review.found.isEmpty && server.sent.isEmpty)
        // What was read on the device is there, and its suggestions still count.
        #expect(review.reading == .read && review.outcome.text != nil)
        review.apply(LetterSuggestion(title: "Elternbrief", date: nil, tags: [], person: nil), from: .heuristic)
        #expect(review.filing.name.contains("Elternbrief"))

        // The next letter isn't asked about by itself.
        let next = LetterReview(images: [LetterFilingTests.image()], finder: FamilyLetterFinder(api: server.api()),
                                settings: LetterFilingTests.settings(), today: LetterFindTests.today)
        next.took(LetterFindTests.pages(["Hallo"]))
        await next.findTask?.value
        #expect(next.finding == .notAgreed && next.consentPrompt.request == nil && server.sent.isEmpty)
        // Asked for by hand, and agreed.
        next.lookAgain()
        #expect(await until { next.consentPrompt.request != nil })
        next.consentPrompt.answer(true)
        next.consentPrompt.dismissed()
        await next.findTask?.value
        #expect(next.finding == .found && next.found.map(\.op.title) == ["Sign"])
        #expect(server.sent("/ai/letter").map { $0.json["text"] as? String } == ["Hallo"])
    }

    @Test func withoutAnAINobodyIsAsked() async {
        let server = ConsentServer()
        server.assistant(configured: false)
        let review = LetterReview(images: [LetterFilingTests.image()], finder: FamilyLetterFinder(api: server.api()),
                                  settings: LetterFilingTests.settings(), today: LetterFindTests.today)
        review.took(LetterFindTests.pages(["Hallo"]))
        await review.findTask?.value
        #expect(review.finding == .off && review.consentPrompt.request == nil && server.sent.isEmpty)
    }

    // MARK: Booklets

    @Test func aBookletGoesWithTheAgreement() async throws {
        let server = ConsentServer()
        server.answer("POST /health/scan", #"{"ai":true,"items":[]}"#)
        let api = server.api()
        let agreement = try #require(AIConsent(api: api).agree(to: provider()))
        _ = try await HealthStore().scan(api, member: "m1", pages: ["AAAA"], agreement: agreement)
        #expect(server.sent("/health/scan").first?.json["memberId"] as? String == "m1")
    }

    // MARK: The family's documents

    @Test func anEditorsHintShowsUntilClosed() {
        let needed = KnowledgeAIConsent(needed: true, allowed: false, host: TestConsent.host)
        #expect(KnowledgeConsentHint.shows(needed, canEdit: true, familyID: "f1", closed: ""))
        #expect(!KnowledgeConsentHint.shows(needed, canEdit: false, familyID: "f1", closed: ""))
        #expect(!KnowledgeConsentHint.shows(nil, canEdit: true, familyID: "f1", closed: ""))
        let allowed = KnowledgeAIConsent(needed: false, allowed: true, host: "x")
        #expect(!KnowledgeConsentHint.shows(allowed, canEdit: true, familyID: "f1", closed: ""))
        let closed = KnowledgeConsentHint.key(needed, "f1") + "\n"
        #expect(!KnowledgeConsentHint.shows(needed, canEdit: true, familyID: "f1", closed: closed))
        #expect(KnowledgeConsentHint.shows(needed, canEdit: true, familyID: "f2", closed: closed))
        #expect(KnowledgeConsentHint.shows(.init(needed: true, allowed: false, host: "other.example"), canEdit: true,
                                           familyID: "f1", closed: closed))
    }

    @Test func allowingNamesTheProvider() async throws {
        let server = ConsentServer()
        server.answer("PUT /ai/documents", """
        {"configured":true,"canEdit":true,"model":"m","allowWrites":true,"providerHost":"ai.example",
         "documents":{"allowed":true,"at":null,"by":"Anna"}}
        """)
        let answer = try await server.api().setDocumentsAllowed(true, host: "ai.example")
        #expect(answer.documents?.allowed == true)
        let body = try #require(server.sent("/ai/documents").first).json
        #expect(body["allowed"] as? Bool == true && body["host"] as? String == "ai.example")
    }

    @Test func theServersRefusalIsSaidInTheUsersLanguage() {
        let refusal = "No editor has allowed the family's AI to read the documents (Settings > Knowledge)"
        #expect(KnowledgeAIConsent.text(refusal).hasPrefix("An editor has to allow"))
        #expect(KnowledgeAIConsent.text("Gone") == "Gone")
    }

    @Test func pagePicturesOnlyOnceAllowed() throws {
        func capture(_ json: String) throws -> KnowledgeScanStatus {
            try JSONDecoder().decode(KnowledgeScanStatus.self, from: Data(json.utf8))
        }
        let allowed = try capture(#"{"scans":true,"aiConsent":{"needed":false,"allowed":true,"host":"ai.example"}}"#)
        #expect(allowed.capture == .all && !allowed.wantsWithoutConsent)
        let needed = try capture(#"{"scans":false,"aiConsent":{"needed":true,"allowed":false,"host":"ai.example"}}"#)
        #expect(needed.capture == .none && !needed.wantsWithoutConsent)
        // A server from before it, whatever its switch says.
        for old in [#"{"scans":true,"aiScans":true}"#, #"{"scans":true,"aiScans":false}"#] {
            let status = try capture(old)
            #expect(status.capture == .none && status.wantsWithoutConsent)
        }
        #expect(try !capture("{}").wantsWithoutConsent)
    }
}
