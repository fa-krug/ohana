import SwiftUI

/// One document of the knowledge base: where it is in the folder, its date, whose it is (one or more
/// of the family) and its tags; its card (the summary and the facts, each with the quote it rests on: a
/// tap opens the original at that quote; the values it reports, by their section, a tap opens the
/// original at their page); where it stands when it isn't simply there; and its text page by page
/// (collapsed; a route's page open, its quote marked; pages the family's AI transcribed from their
/// image marked "Read by the assistant"). *Open Original* in the toolbar, the rest in its More menu:
/// *Share*, *History* (`KnowledgeHistoryView`) and what else a file on the server has, *Edit* for
/// editors (`KnowledgeFileMenu`; on the Mac also a toolbar button), *Show in Finder* (Mac), *Read
/// Again* and *Read Again with the Assistant* (this device reads the file now and sends it,
/// `KnowledgeIndexer.reread`; the latter sends every page's image to the family's AI too), *Leave Out*
/// / *Include Again*: those only for editors (`knowledgeEditable`), a viewer reads.
struct KnowledgeDocumentView: View {
    let target: KnowledgeDocumentTarget
    @Environment(FamilyContext.self) private var family
    @State private var state: LoadState<KnowledgeDocumentDetail> = .idle
    @State private var members: [KnowledgeMember] = []
    /// The server makes cards (the family's AI is set up): a missing summary is on its way.
    @State private var makesCards = false
    /// The family's AI can transcribe page images (*Read Again with the Assistant*).
    @State private var readsScans = false
    /// *Read Again* runs.
    @State private var rereading = false
    /// What the last *Read Again* came to, said quietly.
    @State private var rereadNote: String?
    @State private var opener = KnowledgeOriginalOpener()
    /// The pages whose text is open.
    @State private var expanded: Set<Int> = []
    @State private var leavingOut = false
    /// The inbox brought it: how to file it is offered as long as the page is open (opening it counts
    /// as having looked).
    @State private var filesNew = false
    /// What an editor does to the file on the server, with its alerts and sheets.
    @State private var fileActions = KnowledgeFileActions()

    var body: some View {
        LoadStateView(state: state, retry: load, keepsContent: true) { detail in
            content(detail)
        }
        .ohanaBackground(ModuleTint.knowledge)
        .navigationTitle(Text(verbatim: state.value?.document.name ?? ""))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { toolbar(state.value?.document) }
        .task(id: family.revision(.knowledge)) { await load() }
        .onAppear { if let page = target.page { expanded.insert(page) } }
        .knowledgeOriginal(opener)
        .knowledgeFileActions(fileActions)
        .navigationDestination(isPresented: $fileActions.showsHistory) {
            if let document = state.value?.document { KnowledgeHistoryView(document: document).shellPageItems() }
        }
        .alert(Text("Leave “\(state.value?.document.name ?? "")” out of the knowledge base?"),
               isPresented: $leavingOut) {
            Button("Leave Out", role: .destructive) { setExcluded(true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            if state.value?.document.nodeId != nil {
                Text("Its text leaves the index and viewers no longer see it; the file stays.")
            } else {
                Text("Its text leaves the index; the file stays in the folder.")
            }
        }
    }

    /// The document, whether cards are made (the status' copy on the device, else the server's)
    /// and the members, side by side.
    private func load() async {
        guard !fileActions.trashed else { return }
        async let status = statusInfo()
        async let found = loadMembers()
        await LoadState.run($state, family.api.knowledgeDocument(target.id)) { $0.document }
        if let status = await status {
            makesCards = status.makesCards
            readsScans = status.readsScans
        }
        if let found = await found { members = found }
        await looked()
    }

    /// An editor opened a file the inbox brought: it's no longer *New*.
    private func looked() async {
        guard case let .loaded(detail) = state, detail.document.isNew, let node = detail.document.nodeId,
              let server = family.knowledgeFiles else { return }
        filesNew = true
        guard (try? await server.files.update(node, FilesPatch(reviewed: true))) != nil else { return }
        family.didChange(.knowledge)
    }

    /// The index's status: the copy on the device, else the server's.
    private func statusInfo() async -> KnowledgeStatusInfo? {
        let status = family.api.knowledgeStatus()
        if let saved = await status.savedOffMain() { return saved.value }
        return try? await status.fetchOrSaved()
    }

    private func loadMembers() async -> [KnowledgeMember]? {
        await KnowledgeMember.load(family.api)
    }

    // MARK: Content

    private func content(_ detail: KnowledgeDocumentDetail) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let server = family.knowledgeFiles, filesNew || detail.document.isNew {
                        KnowledgeNewNote(detail: detail, server: server) { header(detail.document) }
                    } else {
                        header(detail.document)
                    }
                    statusNote(detail.document)
                    rereadStatus
                    scansNote(detail)
                    card(detail)
                    values(detail)
                    text(detail)
                }
                .padding()
                .frame(maxWidth: 820)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await load() }
            .task {
                // A route's page: its text in view.
                guard let page = target.page else { return }
                try? await Task.sleep(for: .milliseconds(250))
                withAnimation(Motion.scroll) { proxy.scrollTo(page, anchor: .top) }
            }
        }
    }

    private func header(_ document: KnowledgeDocumentSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(verbatim: KnowledgePath.breadcrumb(document.path))
                    .font(.subheadline)
                    .textSelection(.enabled)
            } icon: {
                Image(systemName: document.kind.systemImage)
                    .foregroundStyle(ModuleTint.knowledge)
            }
            RecipeFlowLayout(spacing: 14) {
                Label(KnowledgeWording.dateText(document), systemImage: "calendar")
                if !document.people.isEmpty {
                    KnowledgePeopleLabel(people: document.people, members: members, size: 20)
                }
                if document.pages > 0 {
                    Label("\(document.pages) pages", systemImage: "doc.on.doc")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            if !document.tags.isEmpty {
                RecipeFlowLayout(spacing: 6) {
                    ForEach(document.tags, id: \.self) { tag in
                        Label(tag, systemImage: "tag")
                            .font(.caption)
                            .chip()
                    }
                }
            }
        }
        .contentCard()
    }

    /// Where the document stands, when it isn't simply there (and its card, while one is made).
    @ViewBuilder
    private func statusNote(_ document: KnowledgeDocumentSummary) -> some View {
        switch document.status {
        case .failed:
            Label(KnowledgeWording.failure(document), systemImage: "exclamationmark.triangle")
                .labelStyle(.status(.orange))
                .contentCard()
        case .pending where document.unread && !KnowledgeWording.canRead(document):
            Label("Ohana can’t read this kind of file. It’s found by its name and tags.", systemImage: "info.circle")
                .foregroundStyle(.secondary)
                .contentCard()
        case .pending where document.unread && unreadable(document) != nil:
            Label(unreadable(document)?.reason ?? "", systemImage: "exclamationmark.triangle")
                .labelStyle(.status(.orange))
                .contentCard()
        case .pending where document.unread:
            Label("A device of the family’s editors reads its text next.", systemImage: "clock")
                .foregroundStyle(.secondary)
                .contentCard()
        case .pending:
            Label("Waiting to be read", systemImage: "clock")
                .foregroundStyle(.secondary)
                .contentCard()
        case .missing:
            Label("The file isn’t in the folder any more.", systemImage: "questionmark.folder")
                .labelStyle(.status(.orange))
                .contentCard()
        case .excluded:
            Label("Left out of the knowledge base", systemImage: "eye.slash")
                .foregroundStyle(.secondary)
                .contentCard()
        case .ready:
            cardNote(document)
        }
    }

    /// Why this device can't read it, if it tried.
    private func unreadable(_ document: KnowledgeDocumentSummary) -> KnowledgeIndexer.Unreadable? {
        family.knowledgeFiles?.reader.unreadable[document.path]
    }

    /// The card of a document that is there: being written, or why it couldn't be.
    @ViewBuilder
    private func cardNote(_ document: KnowledgeDocumentSummary) -> some View {
        switch document.cardStatus {
        case .pending where makesCards && document.summary == nil:
            Label("Summary is being written", systemImage: "sparkles")
                .foregroundStyle(.secondary)
                .contentCard()
        case .failed:
            VStack(alignment: .leading, spacing: 6) {
                Text("No summary could be written.")
                if let reason = KnowledgeProblem.reason(document.cardProblem, document.cardError) {
                    Text(verbatim: reason)
                }
                if family.knowledgeEditable {
                    Button("Write Summary Again", systemImage: "sparkles") { rewriteCard() }
                        .disabled(state.isSaved)
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
        default:
            EmptyView()
        }
    }

    /// *Read Again* under way, or what it came to.
    @ViewBuilder
    private var rereadStatus: some View {
        if rereading {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Reading the file again…")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
        } else if let rereadNote {
            Label(rereadNote, systemImage: "arrow.clockwise")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
        }
    }

    /// The pages' images the family's AI hasn't transcribed yet, or couldn't: said quietly.
    @ViewBuilder
    private func scansNote(_ detail: KnowledgeDocumentDetail) -> some View {
        let waiting = detail.scans.filter { $0.status == .waiting || $0.status == .running }.map(\.page).sorted()
        let failed = detail.scans.filter { $0.status == .failed }.sorted { $0.page < $1.page }
        if !waiting.isEmpty || !failed.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                if !waiting.isEmpty {
                    Label("Pages waiting for the assistant: \(Self.pageList(waiting))", systemImage: "sparkles")
                }
                ForEach(failed, id: \.page) { scan in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("The assistant couldn’t read page \(scan.page).")
                        if let reason = KnowledgeProblem.reason(scan.problem, scan.error) {
                            Text(verbatim: reason)
                        }
                    }
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
        }
    }

    /// "1, 3, 4".
    private static func pageList(_ pages: [Int]) -> String {
        pages.map { $0.formatted() }.joined(separator: ", ")
    }

    /// The summary and the facts.
    @ViewBuilder
    private func card(_ detail: KnowledgeDocumentDetail) -> some View {
        let summary = detail.document.summary.flatMap { $0.isEmpty ? nil : $0 }
        let facts = detail.facts ?? []
        if summary != nil || !facts.isEmpty {
            // Written by the assistant: said once, quietly; the facts keep their quote and page.
            CardSection("Summary", systemImage: "sparkles", tint: ModuleTint.knowledge) {
                Text("By the assistant")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } content: {
                if let summary {
                    Text(verbatim: summary)
                        .textSelection(.enabled)
                }
                ForEach(Array(facts.enumerated()), id: \.offset) { index, fact in
                    if index > 0 || summary != nil { Divider() }
                    factRow(fact, document: detail.document)
                }
            }
        }
    }

    private func factRow(_ fact: KnowledgeFact, document: KnowledgeDocumentSummary) -> some View {
        Button {
            opener.open(family.original(of: document), name: document.name, page: fact.page, quote: fact.quote)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: fact.text)
                        .foregroundStyle(.primary)
                    if !fact.quote.isEmpty {
                        Text(verbatim: "“\(fact.quote)”")
                            .font(.footnote)
                            .italic()
                            .foregroundStyle(.secondary)
                    }
                    if let page = fact.page {
                        Text("Page \(page)")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "arrow.up.forward.square")
                    .foregroundStyle(ModuleTint.knowledge)
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Opens the original at this passage"))
    }

    /// The values the document reports (lab results, grades, readings …), by their section in
    /// the document's order.
    @ViewBuilder
    private func values(_ detail: KnowledgeDocumentDetail) -> some View {
        if !detail.values.isEmpty {
            CardSection("Values", systemImage: "list.number", tint: ModuleTint.knowledge) {
                Text("By the assistant")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } content: {
                ForEach(Array(Self.valueGroups(detail.values).enumerated()), id: \.offset) { index, group in
                    if index > 0 { Divider() }
                    if let title = group.title {
                        Text(verbatim: title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(group.values.enumerated()), id: \.offset) { _, value in
                        valueRow(value, document: detail.document)
                    }
                }
            }
        }
    }

    /// Values one after the other under the same section, together.
    private static func valueGroups(_ values: [KnowledgeValue]) -> [(title: String?, values: [KnowledgeValue])] {
        var groups: [(title: String?, values: [KnowledgeValue])] = []
        for value in values {
            let title = value.group.flatMap { $0.isEmpty ? nil : $0 }
            if let last = groups.last, last.title == title {
                groups[groups.count - 1].values.append(value)
            } else {
                groups.append((title, [value]))
            }
        }
        return groups
    }

    private func valueRow(_ value: KnowledgeValue, document: KnowledgeDocumentSummary) -> some View {
        Button {
            opener.open(family.original(of: document), name: document.name, page: value.page, quote: value.name)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: value.name)
                        .foregroundStyle(.primary)
                    let details = Self.valueDetails(value)
                    if !details.isEmpty {
                        Text(verbatim: details)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: value.valueWithUnit)
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(value.note == nil ? Color.primary : ModuleTint.knowledge)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text("Opens the original at this passage"))
    }

    /// "Range 12–16 · H · 3 Mar 2026 · Page 2".
    private static func valueDetails(_ value: KnowledgeValue) -> String {
        var parts: [String] = []
        if let range = value.range, !range.isEmpty { parts.append(String(localized: "Range \(range)")) }
        if let note = value.note, !note.isEmpty { parts.append(note) }
        if let day = value.date.flatMap({ Day($0) }) {
            parts.append(day.date.formatted(date: .abbreviated, time: .omitted))
        }
        if let page = value.page { parts.append(String(localized: "Page \(page)")) }
        return parts.joined(separator: " · ")
    }

    /// The text by page, collapsed.
    @ViewBuilder
    private func text(_ detail: KnowledgeDocumentDetail) -> some View {
        let pages = detail.textByPage
        if !pages.isEmpty {
            CardSection("Text", systemImage: "doc.plaintext", tint: ModuleTint.knowledge) {
                ForEach(Array(pages.enumerated()), id: \.element.page) { index, page in
                    if index > 0 { Divider() }
                    DisclosureGroup(isExpanded: expandedBinding(page.page)) {
                        // Only an open page's text is made (and marked): not every page's on each redraw.
                        if expanded.contains(page.page) {
                            Text(marked(page.text, quote: page.page == target.page ? target.quote : nil))
                                .font(.callout)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 6)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Text("Page \(page.page)")
                            if detail.document.aiPages.contains(page.page) {
                                Label("Read by the assistant", systemImage: "sparkles")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                            }
                        }
                    }
                    .id(page.page)
                }
            }
        }
    }

    private func expandedBinding(_ page: Int) -> Binding<Bool> {
        Binding {
            expanded.contains(page)
        } set: { open in
            if open { expanded.insert(page) } else { expanded.remove(page) }
        }
    }

    /// `text` with `quote` marked (`KnowledgeQuoteMatch`).
    private func marked(_ text: String, quote: String?) -> AttributedString {
        var result = AttributedString(text)
        guard let quote, let range = KnowledgeQuoteMatch.range(of: quote, in: text),
              let marked = Range<AttributedString.Index>(range, in: result) else { return result }
        result[marked].backgroundColor = Color.yellow.opacity(0.35)
        return result
    }

    // MARK: Toolbar

    /// The items are there from the start, disabled until the document is loaded: they don't wait
    /// for the server's answer to appear, nor shift the toolbar when it comes.
    @ToolbarContentBuilder
    private func toolbar(_ document: KnowledgeDocumentSummary?) -> some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button("Open Original", systemImage: "arrow.up.forward.square") {
                guard let document else { return }
                opener.open(family.original(of: document), name: document.name, page: target.page, quote: target.quote)
            }
            .disabled(document == nil || opener.loading)
        }
        #if os(macOS)
        if family.knowledgeEditable {
            ToolbarItem(placement: .primaryAction) {
                if let document {
                    KnowledgeEditButton(document: document, actions: fileActions)
                        .disabled(state.isSaved)
                } else {
                    Button("Edit", systemImage: "pencil") {}
                        .disabled(true)
                }
            }
        }
        #endif
        ToolbarItem(placement: .primaryAction) {
            Menu {
                if let document { moreItems(document) }
            } label: {
                Label("More", systemImage: "ellipsis")
            }
            .disabled(document == nil)
        }
    }

    @ViewBuilder
    private func moreItems(_ document: KnowledgeDocumentSummary) -> some View {
        Button("Share", systemImage: "square.and.arrow.up") {
            opener.share(family.original(of: document), name: document.name)
        }
        .disabled(opener.loading)
        #if os(macOS)
        if family.knowledgeOnDevice, family.files == nil || document.nodeId == nil {
            Button("Show in Finder", systemImage: "folder") { showInFinder(document) }
        }
        #endif
        KnowledgeFileMenu(document: document, actions: fileActions, disabled: state.isSaved)
        if family.knowledgeEditable {
            if ![.excluded, .missing].contains(document.status), KnowledgeWording.canRead(document) {
                Button("Read Again", systemImage: "arrow.clockwise") { reread(document, assistant: false) }
                    .disabled(state.isSaved || rereading)
                if readsScans {
                    Button("Read Again with the Assistant", systemImage: "sparkles") { reread(document, assistant: true) }
                        .disabled(state.isSaved || rereading)
                }
            }
            if document.status == .ready, makesCards {
                Button("Write Summary Again", systemImage: "sparkles") { rewriteCard() }
                    .disabled(state.isSaved || document.cardStatus == .pending)
            }
            if document.status == .excluded {
                Button("Include Again", systemImage: "eye") { setExcluded(false) }
                    .disabled(state.isSaved)
            } else {
                Button("Leave Out", systemImage: "eye.slash", role: .destructive) { leavingOut = true }
                    .disabled(state.isSaved)
            }
        }
    }

    #if os(macOS)
    private func showInFinder(_ document: KnowledgeDocumentSummary) {
        do {
            try KnowledgeOriginal.showInFinder(path: document.path, folder: family.knowledge.folder)
        } catch let error as KnowledgeOriginalError {
            opener.failure = error
        } catch {
            ErrorBanner.shared.show(error)
        }
    }
    #endif

    /// Reads the file again on this device now and sends it (`assistant`: every page's image to the
    /// family's AI too). Without this device's folder or the file in it: the original's alert, which
    /// offers Settings → Knowledge.
    private func reread(_ document: KnowledgeDocumentSummary, assistant: Bool) {
        guard !rereading else { return }
        rereading = true
        rereadNote = nil
        Task {
            defer { rereading = false }
            do {
                switch try await readAgain(document, assistant: assistant) {
                case .sent:
                    rereadNote = assistant ? String(localized: "Read again. The assistant reads its pages next.")
                        : String(localized: "Read again on this device.")
                    family.didChange(.knowledge)
                case .waiting:
                    rereadNote = String(localized: "Read again. It’s sent once there’s a connection.")
                case let .unreadable(reason):
                    rereadNote = reason.reason
                }
            } catch let error as KnowledgeOriginalError {
                opener.failure = error
            } catch {
                ErrorBanner.shared.show(error)
            }
        }
    }

    /// From the server where the file is there, else from the folder linked here.
    private func readAgain(_ document: KnowledgeDocumentSummary,
                           assistant: Bool) async throws -> KnowledgeIndexer.RereadOutcome {
        if let node = document.nodeId, let server = family.knowledgeFiles {
            return try await server.reader.reread(node, assistant: assistant)
        }
        return try await family.knowledge.reread(path: document.path, assistant: assistant)
    }

    /// The card written again (the server's 409, e.g. without the assistant, goes to the banner).
    private func rewriteCard() {
        perform {
            try await family.api.rewriteKnowledgeCard(target.id)
            family.didChange(.knowledge)
        }
    }

    private func setExcluded(_ excluded: Bool) {
        perform {
            try await family.api.setKnowledgeDocumentExcluded(target.id, excluded)
            family.didChange(.knowledge)
        }
    }
}
