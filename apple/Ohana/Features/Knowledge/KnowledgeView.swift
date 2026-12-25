import SwiftUI

/// The knowledge base: the family's documents (the files of its knowledge folder the server has
/// read), newest first, as a list in a readable column (`columnWidth`): each row with its date,
/// whose it is and its tags; narrowed by person (a menu in a bar under
/// the navigation bar, as wide as the list) and tag (a list beside it on a wide page,
/// `tagColumnFrom`, else a menu in the bar), the left-out ones on request. (Searching them is
/// the search page's: its `knowledge` hits.) A row opens the document
/// (`KnowledgeDocumentView`); its menu shares the file (editors also edit it), a drag takes the file
/// into another app, and *Select* shares several at once. Every member (in the demo without the
/// files and the settings, `FamilyContext.knowledgeOnDevice`);
/// viewers read only (no left-out ones, no *Read Now*); inside the shell's navigation stack. With the
/// family's files on the server: what the inbox brought (*New*, a badge and a filter) and *Recently
/// Deleted*.
struct KnowledgeView: View {
    @Environment(FamilyContext.self) private var family

    var body: some View {
        Group {
            if family.knowledgeAvailable {
                KnowledgeList(indexer: family.knowledge)
            } else {
                ContentUnavailableView("Not available", systemImage: "books.vertical")
            }
        }
        // Any size: an empty state alone would otherwise shrink the page (and its background)
        // to the message's size.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .ohanaBackground(ModuleTint.knowledge)
        .navigationTitle("Knowledge")
    }
}

/// What the knowledge page pushes: a document, optionally at a page of its text with a quote
/// marked in it.
struct KnowledgeDocumentTarget: Hashable {
    var id: String
    var page: Int?
    var quote: String?
}

/// A member of the family as the knowledge base shows them (whose a document is): an account or a
/// person without one, with their color and photo (GET /household).
struct KnowledgeMember: Identifiable, Hashable {
    let id: String
    let name: String
    let color: String?
    let photo: String?

    static func all(_ household: FamilyHousehold) -> [KnowledgeMember] {
        household.members.map { KnowledgeMember(id: $0.userId, name: $0.label, color: $0.color, photo: $0.photo) }
            + household.people.map { KnowledgeMember(id: $0.id, name: $0.name, color: $0.color, photo: $0.photo) }
    }

    /// The members of `api`'s family: the server's, or the copy on the device.
    static func load(_ api: FamilyAPI) async -> [KnowledgeMember]? {
        (try? await FamilySettingsModel.request(api).fetchOrSaved()).map(all)
    }
}

private struct KnowledgeList: View {
    @Environment(FamilyContext.self) private var family
    @Environment(\.scenePhase) private var scenePhase
    /// False while the iPhone's family page covers the page (`shellPageVisible`).
    @Environment(\.shellPageVisible) private var pageVisible
    let indexer: KnowledgeIndexer

    /// Every document loaded for `query` (its pages after the first included).
    @State private var state: LoadState<KnowledgeDocumentsPage> = .idle
    /// The query `state` belongs to: another one starts from nothing.
    @State private var shownQuery: KnowledgeDocumentQuery?
    @State private var query = KnowledgeDocumentQuery()
    @State private var status: KnowledgeStatusInfo?
    @State private var tags: [KnowledgeTagsResponse.Tag] = []
    @State private var members: [KnowledgeMember] = []
    @State private var folder: KnowledgeFolder.State = .none
    @State private var pushed: KnowledgeDocumentTarget?
    @State private var showsTrash = false
    @State private var opener = KnowledgeOriginalOpener()
    @State private var batch = KnowledgeShareBatch()
    /// *Select*: the documents picked to be shared, by id; nil while none are picked.
    @State private var selection: Set<String>?
    /// A row's *Edit*.
    @State private var editing: KnowledgeDocumentSummary?
    /// A row's *Move to Trash*, waiting for the alert's answer.
    @State private var trashing: KnowledgeFileActions.Target?

    private var documents: [KnowledgeDocumentSummary] { state.value?.documents ?? [] }

    /// The next page's; none for the copy on the device.
    private var cursor: String? { state.isSaved ? nil : state.value?.nextCursor }

    /// Something shown waits for the server's worker (its text, or its first card where cards are
    /// made: that may bring its date and whose it is; one written again is no reason to poll).
    private var waiting: Bool {
        documents.contains {
            ($0.status == .pending && !$0.unread)
                || ($0.status == .ready && $0.cardStatus == .pending && $0.summary == nil && status?.makesCards == true)
        }
    }

    private struct LoadKey: Hashable {
        var query: KnowledgeDocumentQuery
        var revision: Int
    }

    private struct PollKey: Hashable {
        var waiting: Bool
        var active: Bool
        var visible: Bool
    }

    /// The page is wide enough for the tags in a column beside the list (`tagColumnFrom`).
    @State private var wide = false

    /// The filters show once there is something to narrow (or a filter to take back).
    private var showsFilters: Bool {
        state.value != nil && (!documents.isEmpty || query.isFiltered)
    }

    /// Files the inbox brought that no editor has looked at yet.
    private var newFiles: Int { family.knowledgeEditable ? status?.files?.new ?? 0 : 0 }

    private var hasTags: Bool { !tags.isEmpty || query.tag != nil }

    /// On a wide page the tags are a list beside the documents, else a menu chip in the bar.
    private var showsTagColumn: Bool { wide && showsFilters && hasTags }

    /// The bar has a chip to show (`filterBar`).
    private var hasChips: Bool {
        query.excluded || newFiles > 0 || query.new || !members.isEmpty || (hasTags && !showsTagColumn)
    }

    var body: some View {
        HStack(spacing: 0) {
            listColumn
            if showsTagColumn { tagColumn }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width >= Self.tagColumnFrom } action: { wide = $0 }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { toolbar }
        .knowledgeOriginal(opener)
        .knowledgeShareBatch(batch)
        .focusedSceneValue(\.moduleMenu, ModuleMenu(title: "Knowledge") { moduleMenu })
        .onChange(of: query) {
            // Another query: never the last one's documents under it, nor picked.
            shownQuery = query
            state = .idle
            selection = selection.map { _ in [] }
        }
        .task(id: LoadKey(query: query, revision: family.revision(.knowledge))) {
            if shownQuery != query {
                shownQuery = query
                state = .idle
            }
            await refresh(full: true)
        }
        .task(id: PollKey(waiting: waiting, active: scenePhase == .active, visible: pageVisible)) {
            // The worker reads what was just sent: looked at again now and then while it shows and
            // the app is in front.
            guard scenePhase == .active, pageVisible else { return }
            while waiting, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { return }
                await refresh(full: false)
            }
        }
        .onChange(of: scenePhase) {
            if scenePhase == .active { Task { await refresh(full: true) } }
        }
        .onChange(of: pageVisible) {
            // Back on screen (iPhone): what changed meanwhile.
            if pageVisible { Task { await refresh(full: true) } }
        }
        .onChange(of: indexer.phase) { _, phase in
            // A run (or its uploads) finished: the server has more.
            switch phase {
            case .idle, .failed: Task { await refresh(full: true) }
            case .scanning, .hashing, .uploading: break
            }
        }
        .onChange(of: family.pendingRoute, initial: true) {
            guard let route = family.takeRoute(for: .knowledge) else { return }
            if case let .knowledgeDocument(id, page, quote) = route {
                pushed = KnowledgeDocumentTarget(id: id, page: page, quote: quote)
            } else {
                pushed = nil
            }
        }
        .navigationDestination(for: KnowledgeDocumentTarget.self) {
            KnowledgeDocumentView(target: $0).shellPageItems()
        }
        // `.id`: another route replaces the pushed page with a fresh one.
        .navigationDestination(item: $pushed) { KnowledgeDocumentView(target: $0).id($0).shellPageItems() }
        .navigationDestination(isPresented: $showsTrash) { KnowledgeTrashView().shellPageItems() }
        .sheet(item: $editing) { KnowledgeDocumentEditor(document: $0) }
        .alert("Move “\(trashing?.name ?? "")” to the trash?",
               isPresented: Binding(get: { trashing != nil }, set: { if !$0 { trashing = nil } }),
               presenting: trashing) { target in
            Button("Move to Trash", role: .destructive) { trash(target) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It can be restored for 30 days.")
        }
    }

    // MARK: Loading

    /// Loads the documents again (as many as are loaded); `full`: with the folder's state, the
    /// status, the tags and the members (not when polling).
    ///
    /// The side loads run in a task of their own: the page's task is cancelled when the page goes
    /// away (the launch builds it behind the loading screen; the revision changes at start), and
    /// cancelled they found nothing, so the chips' bar stayed without people and tags until the
    /// page appeared again.
    private func refresh(full: Bool) async {
        guard full else { return await loadDocuments() }
        let side = Task { await loadSide() }
        await loadDocuments()
        await side.value
    }

    private func loadDocuments() async {
        let current = query
        let loaded = state.value
        let limit = KnowledgeDocumentsPage.refreshLimit(loaded: loaded?.documents.count ?? 0)
        // The first page is kept on the device; more isn't.
        let cached = limit == KnowledgeDocumentQuery.pageSize
        let get = family.api.knowledgeDocuments(current)
        switch state {
        case .idle, .loading, .failed:
            // The copy is read and decoded off the main thread; shown only while it's still this
            // query's turn and nothing came in meanwhile.
            let copy = cached ? await get.savedOffMain() : nil
            guard current == query else { return }
            switch state {
            case .idle, .loading, .failed:
                if let copy {
                    state = .saved(copy.value, date: copy.date, updating: true)
                } else if !state.isLoading {
                    state = .loading
                }
            case .loaded, .saved:
                break
            }
        case let .saved(value, date, _):
            state = .saved(value, date: date, updating: true)
        case .loaded:
            break
        }
        do {
            let fresh: KnowledgeDocumentsPage = cached
                ? try await get.fetch()
                : try await family.api.get("/knowledge/documents", query: current.items(limit: limit))
            // An answer for an older query (polling, becoming active, the indexer) is dropped.
            guard current == query else { return }
            let merged = loaded.map { $0.refreshed(with: fresh, limit: limit) } ?? fresh
            // Polling (every 15 s while something waits): the same list isn't assigned again.
            if case let .loaded(shown) = state, shown == merged { return }
            // Rows trashed, renamed or new take their places; the first answer just shows.
            withAnimation(loaded == nil ? nil : Motion.change) { state = .loaded(merged) }
        } catch {
            guard current == query, !Task.isCancelled, !(error is CancellationError) else { return }
            state = state.failing(error)
        }
    }

    /// The device's folder, the server's status (folder, cards), the tags and the members.
    private func loadSide() async {
        folder = indexer.folder.state()
        async let info = loadStatus()
        async let answer = loadTags()
        async let found = loadMembers()
        if let info = await info, info != status { status = info }
        if let answer = await answer, answer.tags != tags { tags = answer.tags }
        if let found = await found, found != members { members = found }
    }

    private func loadStatus() async -> KnowledgeStatusInfo? {
        try? await family.api.knowledgeStatus().fetchOrSaved()
    }

    private func loadTags() async -> KnowledgeTagsResponse? {
        try? await family.api.knowledgeTags().fetchOrSaved()
    }

    private func loadMembers() async -> [KnowledgeMember]? {
        await KnowledgeMember.load(family.api)
    }

    private func loadMore(after next: String) async {
        let current = query
        do {
            let page = try await family.api.knowledgeDocuments(current, cursor: next)
            guard current == query, case let .loaded(value) = state, value.nextCursor == next else { return }
            state = .loaded(value.appending(page))
        } catch {
            guard current == query, !Task.isCancelled, case let .loaded(value) = state, value.nextCursor == next else { return }
            state = .loaded(KnowledgeDocumentsPage(documents: value.documents, nextCursor: nil))
            ErrorBanner.shared.showUnlessUnreachable(error)
        }
    }

    // MARK: Content

    /// The documents with the person (/ tag) chips above them. The bar is plain layout above the
    /// list, not a `safeAreaBar`: one whose content came after the page's first layout (the
    /// documents, people and tags load then) stayed hidden until a pushed page went back.
    private var listColumn: some View {
        VStack(spacing: 0) {
            if state.value != nil { KnowledgeConsentHint(consent: status?.aiConsent, width: Self.columnWidth) }
            if showsFilters, hasChips { filterBar }
            LoadStateView(state: state, retry: { await refresh(full: true) }, keepsContent: true,
                          content: { _ in content })
        }
    }

    @ViewBuilder
    private var content: some View {
        if documents.isEmpty {
            emptyState
        } else {
            documentList
        }
    }

    private var documentList: some View {
        List {
            ForEach(documents) { document in
                documentLink(document)
            }
            if let cursor {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .task(id: cursor) { await loadMore(after: cursor) }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
        .readableWidth(Self.columnWidth)
        .refreshable { await refresh(full: true) }
    }

    /// A row opening its document. On the Mac a `NavigationLink` in a `List` only follows the
    /// list's selection, and this one has none: a click did nothing. A button pushes it there.
    @ViewBuilder
    private func documentLink(_ document: KnowledgeDocumentSummary) -> some View {
        let target = KnowledgeDocumentTarget(id: document.id)
        if selection != nil {
            KnowledgeSelectableRow(id: document.id, selection: $selection) { row(document) }
        } else {
            #if os(macOS)
            Button { pushed = target } label: { row(document) }
                .buttonStyle(.plain)
                .onDrag { dragged(document) }
                .contextMenu { rowMenu(document) }
            #else
            NavigationLink(value: target) { row(document) }
                .onDrag { dragged(document) }
                .contextMenu { rowMenu(document) }
                .swipeActions(edge: .leading) { reviewedButton(document) }
                .swipeActions(edge: .trailing) {
                    // "Delete" (asked first, to the trash): as short as Share, so both are round.
                    if let target = trashTarget(document) {
                        SwipeDeleteButton { trashing = target }
                    }
                    Button("Share", systemImage: "square.and.arrow.up") {
                        opener.share(family.original(of: document), name: document.name)
                    }
                    .tint(.indigo)
                }
            #endif
        }
    }

    @ViewBuilder
    private func rowMenu(_ document: KnowledgeDocumentSummary) -> some View {
        reviewedButton(document)
        Button("Share", systemImage: "square.and.arrow.up") {
            opener.share(family.original(of: document), name: document.name)
        }
        if family.knowledgeEditable {
            Button("Edit", systemImage: "pencil") { editing = document }
        }
        if let target = trashTarget(document) {
            Section {
                Button("Move to Trash", systemImage: "trash", role: .destructive) { trashing = target }
            }
        }
    }

    /// What *Move to Trash* takes: an editor's document whose file is on the server. Also while the
    /// list is the device's copy (shown silently, often for long): the action names the file by its
    /// id, and a file gone meanwhile is the server's refusal in the banner.
    private func trashTarget(_ document: KnowledgeDocumentSummary) -> KnowledgeFileActions.Target? {
        guard family.files != nil, family.knowledgeEditable else { return nil }
        return KnowledgeFileActions.Target(document)
    }

    private func trash(_ target: KnowledgeFileActions.Target) {
        perform {
            guard let files = family.files else { return }
            try await files.trash(target.node)
            family.didChange(.knowledge)
        }
    }

    private func shareItem(_ document: KnowledgeDocumentSummary) -> KnowledgeShareItem {
        KnowledgeShareItem(name: document.name, size: document.size, source: family.original(of: document))
    }

    private func dragged(_ document: KnowledgeDocumentSummary) -> NSItemProvider {
        KnowledgeFileDrag.provider(for: shareItem(document), online: Connectivity.shared.isOnline)
    }

    private func row(_ document: KnowledgeDocumentSummary) -> some View {
        KnowledgeDocumentRow(document: document, members: members, marksNew: family.knowledgeEditable,
                             unreadable: family.knowledgeFiles?.reader.unreadable[document.path])
    }

    /// *Mark as Reviewed* on what the inbox brought.
    @ViewBuilder
    private func reviewedButton(_ document: KnowledgeDocumentSummary) -> some View {
        if document.isNew, let node = document.nodeId, let server = family.knowledgeFiles {
            Button("Mark as Reviewed", systemImage: "checkmark.circle") {
                perform {
                    try await server.files.update(node, FilesPatch(reviewed: true))
                    family.didChange(.knowledge)
                }
            }
            .tint(ModuleTint.knowledge)
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if query.isFiltered {
            ContentUnavailableView("No documents", systemImage: "doc.text.magnifyingglass")
        } else if family.files != nil, folder.url == nil {
            KnowledgeNoFiles()
        } else if status?.folder == nil, !family.knowledgeEditable {
            ContentUnavailableView {
                Label("Nothing read yet", systemImage: "books.vertical")
            } description: {
                Text("An editor of the family chooses its folder of letters and papers.")
            }
        } else if folder.url == nil, status?.folder == nil {
            ContentUnavailableView {
                Label("No knowledge folder", systemImage: "books.vertical")
            } description: {
                Text("Choose the family’s folder of letters and papers on this device: Ohana reads it and keeps its text, never the files.")
            } actions: {
                Button("Choose Folder") { family.open(.settings(.knowledge)) }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            // Read by itself: nothing to press.
            ContentUnavailableView("Nothing read yet", systemImage: "tray")
        }
    }

    // MARK: Filters

    /// The list's column (and its filter bar's) on a wide window.
    nonisolated static let columnWidth: CGFloat = 680
    /// The tags' column beside the list.
    nonisolated static let tagColumnWidth: CGFloat = 220
    /// From this page width on the tags are a column beside the list: the list keeps its column
    /// and a margin on each side.
    nonisolated static let tagColumnFrom: CGFloat = columnWidth + tagColumnWidth + 48

    private var filterBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                if query.excluded { leftOutChip }
                if newFiles > 0 || query.new { newChip }
                if !members.isEmpty { personMenu }
                if hasTags, !showsTagColumn { tagMenu }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        // Never a scroll bar under the chips (the Mac's "always show" setting too).
        .scrollIndicators(.never)
        // Its chips' height: a horizontal scroll view takes any height, half the page's beside the list.
        .fixedSize(horizontal: false, vertical: true)
        // As wide as the list below, not the window.
        .frame(maxWidth: Self.columnWidth)
        .frame(maxWidth: .infinity)
    }

    /// What the inbox brought, on and off.
    private var newChip: some View {
        toggleChip(newFiles > 0 ? Text("New: \(newFiles)") : Text("New"), systemImage: "tray.and.arrow.down",
                   isOn: $query.new)
    }

    /// Only the left-out ones show (the More menu's *Show Left Out*): said here, and taken back.
    private var leftOutChip: some View {
        toggleChip(Text("Left Out"), systemImage: "eye.slash", isOn: $query.excluded)
    }

    private func toggleChip(_ title: Text, systemImage: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                title
            }
            .font(.subheadline)
            .foregroundStyle(isOn.wrappedValue ? ModuleTint.knowledge : .primary)
            .chip(tint: isOn.wrappedValue ? ModuleTint.knowledge : nil)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }

    private var personMenu: some View {
        let selected = members.first { $0.id == query.person }
        return Menu {
            Button("Everyone", systemImage: query.person == nil ? "checkmark" : "person.2") { query.person = nil }
            Section {
                ForEach(members) { member in
                    Button(member.name, systemImage: member.id == query.person ? "checkmark" : "person") {
                        query.person = member.id
                    }
                }
            }
        } label: {
            filterChip(selected.map { Text(verbatim: $0.name) } ?? Text("Everyone"),
                       systemImage: "person", selected: selected != nil)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    private var tagMenu: some View {
        Menu {
            Button("All Tags", systemImage: query.tag == nil ? "checkmark" : "tag") { query.tag = nil }
            Section {
                ForEach(tags, id: \.tag) { tag in
                    Button(tag.tag, systemImage: tag.tag == query.tag ? "checkmark" : "tag") { query.tag = tag.tag }
                }
            }
        } label: {
            filterChip(query.tag.map { Text(verbatim: $0) } ?? Text("Tags"), systemImage: "tag",
                       selected: query.tag != nil)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    /// The tags as a list of filters beside the documents (wide pages): All Tags, then each tag
    /// with its number of documents; a tap picks one, a tap on the picked one takes it back.
    private var tagColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                Text("Tags")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 4)
                tagRow(nil, title: Text("All Tags"), count: nil)
                ForEach(tags, id: \.tag) { tag in
                    tagRow(tag.tag, title: Text(verbatim: tag.tag), count: tag.count)
                }
                // A tag picked earlier that's no longer listed: still there to take back.
                if let current = query.tag, !tags.contains(where: { $0.tag == current }) {
                    tagRow(current, title: Text(verbatim: current), count: nil)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(width: Self.tagColumnWidth)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func tagRow(_ tag: String?, title: Text, count: Int?) -> some View {
        let selected = query.tag == tag
        return Button {
            query.tag = selected ? nil : tag
        } label: {
            HStack(spacing: 8) {
                Image(systemName: selected && tag != nil ? "tag.fill" : "tag")
                    .frame(width: 18)
                title.lineLimit(1)
                Spacer(minLength: 4)
                if let count {
                    Text(count, format: .number)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
            .foregroundStyle(selected ? ModuleTint.knowledge : .primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(ModuleTint.knowledge.opacity(0.18))
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func filterChip(_ title: Text, systemImage: String, selected: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
            title
            Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
        }
        .font(.subheadline)
        .foregroundStyle(selected ? ModuleTint.knowledge : .primary)
        .chip(tint: selected ? ModuleTint.knowledge : nil)
    }

    // MARK: Toolbar and menus

    /// While selecting: *Share* with how many, and *Done*.
    @ToolbarContentBuilder
    private func selectionToolbar(_ selection: Set<String>) -> some ToolbarContent {
        // Of the ones still there.
        let picked = documents.filter { selection.contains($0.id) }
        ToolbarItem(placement: .primaryAction) {
            // The symbol, with how many as its badge: a narrow iPad window has no room for more.
            Button { batch.share(picked.map(shareItem)) } label: {
                Label {
                    picked.isEmpty ? Text("Share") : Text("Share (\(picked.count))")
                } icon: {
                    Image(systemName: "square.and.arrow.up")
                }
            }
            .badge(picked.count)
            .help("Share")
            .disabled(picked.isEmpty || batch.progress != nil)
        }
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") {
                batch.cancel()
                self.selection = nil
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if let selection {
            selectionToolbar(selection)
        } else if family.files != nil {
            ToolbarItem(placement: .primaryAction) {
                Menu { moreItems } label: { Label("More", systemImage: "ellipsis") }
            }
        } else {
            folderToolbar
        }
    }

    /// With the family's files on the server: the page's More menu, and the menu bar's.
    @ViewBuilder
    private var moreItems: some View {
        if !documents.isEmpty {
            Section {
                Button("Select", systemImage: "checkmark.circle") { selection = [] }
            }
        }
        Section {
            if family.knowledgeEditable {
                Toggle("Show Left Out", systemImage: "eye.slash", isOn: $query.excluded)
                Button("Recently Deleted", systemImage: "trash") { showsTrash = true }
            }
            if FilesDomains.shared.shows(familyID: family.api.familyID) {
                FilesShowButton().environment(family)
            }
        }
        Section {
            Button("Knowledge Settings", systemImage: "gearshape") { family.open(.settings(.knowledge)) }
        }
    }

    @ToolbarContentBuilder
    private var folderToolbar: some ToolbarContent {
        // Two plain buttons rather than a More menu: there's nothing else to put in one.
        ToolbarItemGroup(placement: .primaryAction) {
            // Left out documents are the editors' (the server refuses them to viewers).
            if family.knowledgeEditable {
                Toggle(isOn: $query.excluded) {
                    Label("Show Left Out", systemImage: "eye.slash")
                }
                .help("Show Left Out")
            }
            if family.knowledgeOnDevice {
                Button("Knowledge Settings", systemImage: "gearshape") { family.open(.settings(.knowledge)) }
                    .help("Knowledge Settings")
            }
        }
    }

    @ViewBuilder
    private var moduleMenu: some View {
        if family.files != nil {
            moreItems
        } else {
            if family.knowledgeEditable {
                Toggle("Show Left Out", systemImage: "eye.slash", isOn: $query.excluded)
            }
            if family.knowledgeOnDevice {
                Section {
                    // Reading the folder again: Settings → Knowledge (and the empty list) have Read Now.
                    Button("Knowledge Settings", systemImage: "gearshape") { family.open(.settings(.knowledge)) }
                }
            }
        }
    }
}

/// No file on the server yet: an editor chooses an inbox, or scans a letter.
private struct KnowledgeNoFiles: View {
    @Environment(FamilyContext.self) private var family

    var body: some View {
        ContentUnavailableView {
            Label("No files yet", systemImage: "books.vertical")
        } description: {
            if family.knowledgeEditable {
                Text("Choose an inbox: what lands in it is imported. Or scan a letter.")
            }
        } actions: {
            if family.knowledgeEditable {
                Button("Choose Inbox") { family.open(.settings(.knowledge)) }
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

/// A document as a row of the list, made to be skimmed: what it is (a title from its name, without
/// the date, person and extension the row shows anyway) and its date, then one quiet line with
/// whose it is and its tags. Nothing more: the summary is on the document's page.
struct KnowledgeDocumentRow: View {
    let document: KnowledgeDocumentSummary
    let members: [KnowledgeMember]
    /// Says which ones an inbox just brought (an editor's to look at).
    var marksNew = false
    /// Why this device can't read it, if it tried.
    var unreadable: KnowledgeIndexer.Unreadable?

    private var status: KnowledgeDocumentStatus { KnowledgeWording.status(document, unreadable: unreadable) }
    private var isNew: Bool { marksNew && document.isNew }
    private var context: String {
        KnowledgeWording.context(document, members: members)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: KnowledgeWording.title(document, members: members))
                    .font(.body.weight(.semibold))
                    .lineLimit(2)
                Spacer(minLength: 0)
                Text(verbatim: KnowledgeWording.dateText(document))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize()
            }
            if !document.people.isEmpty || !context.isEmpty || isNew || status != .ready {
                HStack(alignment: .center, spacing: 5) {
                    if isNew { KnowledgeNewBadge() }
                    KnowledgeStatusBadge(status: status)
                    if !document.people.isEmpty {
                        KnowledgePeopleLabel(people: document.people, members: members, size: 16)
                            .layoutPriority(1)
                    }
                    if !context.isEmpty {
                        if !document.people.isEmpty { Text(verbatim: "·") }
                        Text(verbatim: context)
                            .lineLimit(1)
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
    }
}

/// Whose a document is: their avatar (the family's member by id, else the name the server sent).
struct KnowledgePersonIcon: View {
    let person: KnowledgePerson
    let members: [KnowledgeMember]
    var size: CGFloat = 18

    var body: some View {
        let member = members.first { $0.id == person.id }
        MemberIcon(name: member?.name ?? person.name, color: member?.color, photo: member?.photo, size: size)
    }
}

/// Whose a document is: their avatars side by side, then their names ("Anna, Ben").
struct KnowledgePeopleLabel: View {
    let people: [KnowledgePerson]
    let members: [KnowledgeMember]
    var size: CGFloat = 18

    var body: some View {
        let names = KnowledgeWording.peopleNames(people, members: members)
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                ForEach(people, id: \.id) { KnowledgePersonIcon(person: $0, members: members, size: size) }
            }
            Text(verbatim: names)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: names))
    }
}

/// *New*: an inbox brought it.
struct KnowledgeNewBadge: View {
    var body: some View {
        Text("New")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(ModuleTint.knowledge)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(ModuleTint.knowledge.opacity(0.18), in: .capsule)
            .fixedSize()
    }
}

/// A document's status where it isn't simply there: waiting, failed, missing, left out.
struct KnowledgeStatusBadge: View {
    let status: KnowledgeDocumentStatus

    var body: some View {
        switch status {
        case .ready:
            EmptyView()
        case .pending:
            badge("Waiting", systemImage: "clock", tint: .secondary)
        case .failed:
            badge("Failed", systemImage: "exclamationmark.triangle", tint: .orange)
        case .missing:
            badge("Missing", systemImage: "questionmark.folder", tint: .orange)
        case .excluded:
            badge("Left Out", systemImage: "eye.slash", tint: .secondary)
        }
    }

    /// The size of the tags beside it. Icon and text by hand, never a `Label`: in the list's flow
    /// layout iOS drew that as a tall capsule with the icon only.
    private func badge(_ title: LocalizedStringKey, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: systemImage)
                .imageScale(.small)
            Text(title)
        }
        .font(.caption2.weight(.medium))
        .lineLimit(1)
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(tint.opacity(0.18), in: .capsule)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

extension Text {
    /// A file's name, broken after "_" or anywhere, never with a hyphen it doesn't have.
    init(fileName: String) {
        var name = AttributedString(fileName.replacingOccurrences(of: "_", with: "_\u{200B}"))
        name.languageIdentifier = "zxx"
        self.init(name)
    }
}

/// How the knowledge base words a document's details.
enum KnowledgeWording {
    /// The day it was filed under (a date the name starts with, "2026-03-12_Anna_Befund.pdf"), else
    /// the document's own date (the card's), else its file's. The server lists them by the same rule.
    static func date(_ document: KnowledgeDocumentSummary) -> Date {
        (nameDay(document.name) ?? document.docDate.flatMap { Day($0) })?.date ?? document.modified
    }

    /// A real date (YYYY-MM-DD) at the start of a file's name.
    static func nameDay(_ name: String) -> Day? {
        let head = String(name.prefix(10))
        guard head.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) != nil, let day = Day(head),
              DateComponents(year: day.year, month: day.month, day: day.day).isValidDate(in: Day.calendar)
        else { return nil }
        return day
    }

    /// What the list calls a document: its name without the extension, and without a leading date
    /// and the name of whose it is ("2023-07-03_Michi_2._Leistungserhebung.pdf" →
    /// "2. Leistungserhebung"), underscores as spaces.
    static func title(_ document: KnowledgeDocumentSummary, members: [KnowledgeMember]) -> String {
        let full = document.name
        var name = full
        if let dot = name.lastIndex(of: "."), name.distance(from: dot, to: name.endIndex) <= 6, dot != name.startIndex {
            name = String(name[..<dot])
        }
        let separators = CharacterSet(charactersIn: "_- ")
        var rest = Substring(name)
        if nameDay(full) != nil {
            rest = rest.dropFirst(10).drop { $0.unicodeScalars.allSatisfy(separators.contains) }
            let family = NameMatch.firstNames(document.people.map { personName($0, members: members) }
                + members.map(\.name))
            if let end = rest.firstIndex(where: { $0 == "_" || $0 == " " }),
               family.contains(where: { NameMatch.isVariant(String(rest[..<end]), of: $0, family: family) }) {
                let after = rest[end...].drop { $0.unicodeScalars.allSatisfy(separators.contains) }
                if !after.isEmpty { rest = after }
            }
        }
        let title = rest.replacingOccurrences(of: "_", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return title.isEmpty ? name : title
    }

    /// Whose it is, by the name the family knows them by.
    static func personName(_ person: KnowledgePerson, members: [KnowledgeMember]) -> String {
        members.first { $0.id == person.id }?.name ?? person.name
    }

    /// "Anna, Ben".
    static func peopleNames(_ people: [KnowledgePerson], members: [KnowledgeMember]) -> String {
        people.map { personName($0, members: members) }.formatted(.list(type: .and, width: .narrow))
    }

    /// How it is tagged, as one line (not the tag naming whose it is: the row shows them).
    static func context(_ document: KnowledgeDocumentSummary, members: [KnowledgeMember]) -> String {
        let family = NameMatch.firstNames(members.map(\.name))
        let people = NameMatch.firstNames(document.people.map { personName($0, members: members) })
        let tags = document.tags.filter { tag in
            !people.contains { NameMatch.isVariant(tag, of: $0, family: family) }
        }
        return tags.joined(separator: " · ")
    }

    static func dateText(_ document: KnowledgeDocumentSummary) -> String {
        date(document).formatted(date: .abbreviated, time: .omitted)
    }

    /// How it is marked in the list: a file whose kind has no text to read doesn't wait for a reader,
    /// and one this device couldn't read has failed.
    static func status(_ document: KnowledgeDocumentSummary,
                       unreadable: KnowledgeIndexer.Unreadable?) -> KnowledgeDocumentStatus {
        guard document.status == .pending, document.unread else { return document.status }
        if !canRead(document) { return .ready }
        return unreadable == nil ? .pending : .failed
    }

    /// Why a document failed: that its text couldn't be indexed, and the reason where there is one.
    static func failure(_ document: KnowledgeDocumentSummary) -> String {
        let what = String(localized: "Its text couldn’t be indexed.")
        // An older server's own sentence says all of it.
        guard let problem = document.problem else { return document.error ?? what }
        guard problem.code != "failed", let why = problem.text() else { return what }
        return "\(what) \(why)"
    }

    /// Whether Ohana reads text from files of its kind.
    static func canRead(_ document: KnowledgeDocumentSummary) -> Bool {
        KnowledgeText.canRead(URL(filePath: "/" + document.name))
    }
}
