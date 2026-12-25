import SwiftUI

/// Finance (web/components/finance/finance-page.tsx): the period, account balances, the
/// transactions and the overview. Lives inside the shell's NavigationStack.
struct FinanceView: View {
    @Environment(FamilyContext.self) private var family
    @Environment(\.pageStores) private var pageStores
    @State private var store: FinanceStore?

    var body: some View {
        Group {
            if let store, store.family === family {
                FinanceScreen(store: store)
            } else {
                PageLoadingView()
            }
        }
        .ohanaBackground(ModuleTint.finance)
        .navigationTitle("Finance")
        // Before the first frame: a kept store shows at once.
        .onAppear(perform: takeStore)
        .onChange(of: ObjectIdentifier(family), takeStore)
    }

    /// The shell's store of the family, so the page built again shows what it showed.
    private func takeStore() {
        guard store?.family !== family else { return }
        store = pageStores?.store(for: family) { FinanceStore(family: family) } ?? FinanceStore(family: family)
    }
}

enum FinanceTab: String, Hashable, CaseIterable {
    case transactions, overview

    var title: LocalizedStringKey {
        switch self {
        case .transactions: "Transactions"
        case .overview: "Overview"
        }
    }
}

struct FinanceScreen: View {
    @Bindable var store: FinanceStore
    @Environment(FamilyContext.self) private var family
    @Environment(\.undoManager) private var undoManager
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @AppStorage("finance.tab") private var tab = FinanceTab.transactions
    @State private var editing: FinanceEditTarget?
    /// The bank statement the import sheet shows (picked or dropped).
    @State private var importing: FinanceImportFile?
    @State private var choosingFile = false
    /// The linked account the sync sheet syncs.
    @State private var syncing: FinanceAccount?
    /// The sheet syncing every linked account (Sync All).
    @State private var syncingAll = false
    /// What the file picker is for: a receipt (a photo or PDF), else a bank statement.
    @State private var choosingReceipt = false
    @State private var scanningReceipt = false
    @State private var readingReceipt = false
    @State private var findingTransfers = false
    @State private var dropping = false
    @State private var query: String
    #if os(iOS)
    @State private var editMode = EditMode.inactive
    #endif

    init(store: FinanceStore) {
        self.store = store
        // A kept store's search (the page built again, `ShellPageStores`).
        _query = State(initialValue: store.filter.q)
    }

    private var selecting: Bool {
        #if os(iOS)
        editMode.isEditing
        #else
        true
        #endif
    }

    /// iPhone (and a narrow iPad window): the period, balances and totals scroll with the list,
    /// the filters are a toolbar menu.
    private var compact: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }

    var body: some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if !compact {
                    FinancePeriodBar(store: store)
                        .padding(.horizontal)
                        .padding(.vertical, 6)
                }
            }
            #if os(iOS)
            // On the iPhone the view's segments sit under the navigation bar (as in Meals): in
            // it they can't shrink, and iOS put the buttons that didn't fit beside them into a
            // menu of its own, with More as a submenu.
            .safeAreaBar(edge: .top) {
                if compact && !selecting { viewPicker.padding(.horizontal).padding(.vertical, 8) }
            }
            #endif
            .reloadsWhenReconnected(stale: store.couldNotUpdate) { await store.reloadAll() }
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
            .overlay { ZStack { if dropping { dropHint } }.animation(Motion.fade, value: dropping) }
            // A bank statement dragged from the Finder or Files opens the import with it.
            .dropDestination(for: FinanceImportFile.self) { files, _ in
                guard store.canEdit, let file = files.first else { return false }
                importing = file
                return true
            } isTargeted: { over in
                dropping = over && store.canEdit
            }
            // Not on the iPhone: its search button took the assistant's place at the top right
            // (the search tab finds transactions too).
            .financeSearch(compact ? nil : $query, shown: tab == .transactions)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task(id: query) {
                // Search as you type, a moment after the last key.
                if query != store.filter.q { try? await Task.sleep(for: .milliseconds(250)) }
                guard !Task.isCancelled else { return }
                await store.setFilter { $0.q = query }
            }
            .task(id: family.revision(.finance)) { await store.revisionChanged(family.revision(.finance)) }
            .refreshable { await store.reloadAll() }
            .toolbar { toolbar }
            .sheet(item: $editing) { target in
                FinanceTransactionEditor(store: store, target: target)
            }
            .sheet(item: $importing) { file in FinanceImportSheet(store: store, file: file) }
            .sheet(item: $syncing) { account in FinanceBankSyncSheet(store: store, account: account) }
            .sheet(isPresented: $syncingAll) { FinanceBankSyncAllSheet(store: store, accounts: store.linkedAccounts) }
            .sheet(isPresented: $findingTransfers) { FinanceTransferSheet(store: store) }
            .aiConsentSheet(store.consentPrompt)
            // One file picker for both (two on one view don't both work).
            .fileImporter(isPresented: $choosingFile,
                          allowedContentTypes: choosingReceipt ? ReceiptReader.fileTypes : FinanceImportFile.contentTypes) { result in
                do {
                    let url = try result.get()
                    if choosingReceipt {
                        read(needsCrop: true) { try await ReceiptReader.images(at: url) }
                    } else {
                        importing = try FinanceImportFile(url: url)
                    }
                } catch {
                    ErrorBanner.shared.show(error)
                }
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $scanningReceipt) {
                DocumentCamera(maxPages: ReceiptReader.maxPages) { pages in
                    scanningReceipt = false
                    if !pages.isEmpty { read(needsCrop: false) { pages } }
                }
                .ignoresSafeArea()
            }
            #endif
            .overlay { if readingReceipt { readingHint } }
            #if os(iOS)
            .environment(\.editMode, $editMode)
            .onChange(of: editMode.isEditing) { _, editing in if !editing { store.selected = [] } }
            .onChange(of: tab) { editMode = .inactive }
            // A copy on the device that can't be updated takes the changes away.
            .onChange(of: store.canEdit) { _, canEdit in if !canEdit { editMode = .inactive } }
            // Selecting on the iPhone: the selection's actions take the tab bar's place.
            .toolbar(compact && selecting ? .hidden : .automatic, for: .tabBar)
            #endif
            // Edit → Undo / Redo (⌘Z, ⇧⌘Z) for the changes made here, while the page is shown.
            .onChange(of: undoManager, initial: true) { store.undoRegistry.attach(undoManager) }
            .onDisappear { store.undoRegistry.forgetAll() }
            .onChange(of: family.pendingRoute, initial: true) {
                guard let route = family.takeRoute(for: .finance) else { return }
                open(route)
            }
            // File ▸ New Transaction (⌘N) and the Finance menu.
            .focusedSceneValue(\.newItem, store.canEdit ? NewItemAction(title: "New Transaction") { editing = .new } : nil)
            .focusedSceneValue(\.moduleMenu, ModuleMenu(title: "Finance") { moduleMenu })
    }

    // MARK: Receipts

    /// The document camera, or the file picker where there is none (the Mac, the Simulator).
    private func scanReceipt() {
        #if os(iOS)
        if DocumentCamera.isSupported {
            scanningReceipt = true
            return
        }
        #endif
        chooseFile(receipt: true)
    }

    private func chooseFile(receipt: Bool) {
        choosingReceipt = receipt
        choosingFile = true
    }

    /// Reads the receipt's pages on the device (cropped to the paper when picked: the camera
    /// crops itself), then opens the editor filled in with them.
    private func read(needsCrop: Bool, _ images: @escaping () async throws -> [CGImage]) {
        readingReceipt = true
        Task {
            defer { readingReceipt = false }
            do {
                let pages = try await ReceiptReader.read(images(), needsCrop: needsCrop)
                editing = .scanned(ScannedReceipt(scan: ReceiptParser.scan(pages), pages: pages,
                                                  filing: ScanFiling(kind: .receipt, knowledge: family.scanKnowledge)))
            } catch {
                ErrorBanner.shared.show(error)
            }
        }
    }

    private var readingHint: some View {
        ProgressView("Reading the receipt…")
            .padding()
            .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }

    /// A place in Finance another module (or a link) sends the user to.
    private func open(_ route: AppRoute) {
        tab = .transactions
        editing = nil
        query = ""
        #if os(iOS)
        editMode = .inactive
        #endif
        switch route {
        case let .financeTransactions(categoryID):
            Task { await store.showTransactions(category: categoryID) }
        case let .financeTransaction(id, day):
            Task {
                if let transaction = await store.showTransaction(id, on: day) { editing = .existing(transaction) }
            }
        default:
            break
        }
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .transactions:
            FinanceTransactionsView(store: store, selecting: selecting) { editing = .existing($0) }
        case .overview:
            FinanceSummaryView(store: store, showsPeriod: compact, actions: overviewActions)
        }
    }

    /// What the overview's numbers and findings open: the transactions behind them, a
    /// transaction's editor, the suggested transfers.
    private var overviewActions: FinanceOverviewActions {
        var actions = FinanceOverviewActions(
            showTransactions: { filter, period in
                tab = .transactions
                editing = nil
                query = ""
                Task { await store.showTransactions(filter, period: period) }
            },
            edit: { editing = .existing($0) }
        )
        if store.canEdit { actions.findTransfers = { findingTransfers = true } }
        return actions
    }

    /// Shown while a file is dragged over the page.
    private var dropHint: some View {
        Label("Drop a bank statement (CSV) to import it", systemImage: "square.and.arrow.down")
            .font(.headline)
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .glassEffect(.regular.tint(ModuleTint.finance.opacity(0.2)), in: .capsule)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(ModuleTint.finance, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .padding(8)
            }
            .allowsHitTesting(false)
            .transition(.opacity)
    }

    /// Its animations are its own: around the page they also animated the list's changes that came
    /// with a toast, every row of them.
    private var bottomBar: some View {
        VStack(spacing: 0) { bottomBarContent }
            .animation(Motion.banner, value: store.toast)
            .animation(Motion.banner, value: store.hasSelection)
    }

    @ViewBuilder
    private var bottomBarContent: some View {
        #if os(macOS)
        let showSelection = store.canEdit && store.hasSelection && tab == .transactions
        #else
        // iOS shows the selection's actions in the bottom toolbar.
        let showSelection = false
        #endif
        if showSelection || store.toast != nil || store.categorizing != nil {
            VStack(spacing: 8) {
                if let progress = store.categorizing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(progress.total > 0 ? String(localized: "Sorting… \(progress.done) of \(progress.total)")
                             : String(localized: "Sorting…"))
                            .font(.callout.monospacedDigit())
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
                }
                if let toast = store.toast {
                    FinanceToastView(store: store, toast: toast)
                        .transition(.banner(edge: .bottom))
                }
                #if os(macOS)
                if showSelection {
                    FinanceSelectionBar(store: store)
                        .transition(.banner(edge: .bottom))
                }
                #endif
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
            .frame(maxWidth: 640)
            .liftsAssistantButton()
        }
    }

    // MARK: Toolbar and menus

    private var viewPicker: some View {
        Picker("View", selection: $tab) {
            ForEach(FinanceTab.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        #if os(macOS)
        // Beside the title: centred, it left too little room on its right in a narrower window,
        // and the page's buttons (the More menu among them) didn't show.
        ToolbarItem(placement: .navigation) { viewPicker.fixedSize() }
        #else
        if !compact {
            ToolbarItem(placement: .principal) { viewPicker.fixedSize() }
        }
        #endif
        #if os(iOS)
        if selecting && tab == .transactions {
            selectionToolbar
        } else {
            pageToolbar
        }
        #else
        pageToolbar
        #endif
    }

    @ToolbarContentBuilder
    private var pageToolbar: some ToolbarContent {
        if store.canEdit {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    editing = .new
                } label: {
                    Label("New Transaction", systemImage: "plus")
                }
                .help("New Transaction (⌘N)")
                // On the iPhone and the Mac these are in More.
                if !intakeInMore { addFromMenu }
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
        if tab == .transactions {
            ToolbarItem(placement: .primaryAction) { FinanceFilterMenu(store: store) }
        }
        // Viewers would find only the settings in it: those are in Settings and the Finance menu.
        if store.canEdit {
            ToolbarItem(placement: .primaryAction) { moreMenu }
        }
    }

    #if os(iOS)
    /// While selecting (the iOS edit mode): Select All and Done at the top, what can be done
    /// with the selection at the bottom.
    @ToolbarContentBuilder
    private var selectionToolbar: some ToolbarContent {
        let all = Set(store.list?.transactions.map(\.id) ?? [])
        let selected = store.selectedTransactions
        ToolbarItem(placement: .topBarLeading) {
            if !all.isEmpty && store.selected == all {
                Button("Deselect All") { store.selected = [] }
            } else {
                Button("Select All") { store.selected = all }
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Done") { withAnimation(Motion.change) { editMode = .inactive } }
        }
        ToolbarItem(placement: .bottomBar) {
            Menu {
                FinanceCategoryMenuItems(tree: store.tree, selection: nil) { id in
                    Task { await store.setCategory(selected.map(\.id), to: id) }
                }
            } label: {
                Label("Category", systemImage: "tag")
            }
            .disabled(selected.isEmpty)
        }
        ToolbarItem(placement: .bottomBar) {
            Menu {
                FinanceCombineButtons(store: store, selected: selected)
            } label: {
                Label("Combine", systemImage: "link")
            }
            .disabled(selected.count < 2)
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .status) {
            if !selected.isEmpty { FinanceSelectionSummary(store: store) }
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button("Delete", systemImage: "trash", role: .destructive) {
                Task { await store.delete(selected.map(\.id)) }
            }
            .disabled(selected.isEmpty)
        }
    }
    #endif

    /// The intake's items are a section of More (the iPhone; the Mac, whose toolbar has little
    /// room beside the search fields), else a menu of their own (iPad).
    private var intakeInMore: Bool {
        #if os(macOS)
        true
        #else
        compact
        #endif
    }

    /// Bringing transactions in (iPad): one menu of the receipt scan and the intake.
    private var addFromMenu: some View {
        Menu {
            intakeItems
        } label: {
            Label("Add from", systemImage: "square.and.arrow.down")
        }
        .help("Add transactions from a receipt or the bank")
    }

    /// Bringing transactions in, as menu items (More on the iPhone and the Mac, the Add from
    /// menu): a receipt; then Import CSV, for a linked account shown its sync instead, with linked
    /// accounts elsewhere both (`FinanceIntake`); with several linked accounts Sync All.
    @ViewBuilder
    private var intakeItems: some View {
        Button("Scan Receipt", systemImage: "doc.text.viewfinder") { scanReceipt() }
            .disabled(readingReceipt)
        switch store.intake {
        case .importCSV:
            Button("Import CSV", systemImage: "square.and.arrow.down") { chooseFile(receipt: false) }
        case let .sync(account):
            Button("Sync \(account.name)", systemImage: "arrow.triangle.2.circlepath") { syncing = account }
        case let .choice(linked):
            Button("Import CSV", systemImage: "square.and.arrow.down") { chooseFile(receipt: false) }
            ForEach(linked) { account in
                Button("Sync \(account.name)", systemImage: "arrow.triangle.2.circlepath") { syncing = account }
            }
        }
        if store.linkedAccounts.count > 1 {
            Button("Sync All Accounts", systemImage: "arrow.triangle.2.circlepath") { syncingAll = true }
        }
    }

    /// Everything the toolbar has no button for, in one list: selecting, adding, tidying up,
    /// the settings.
    private var moreMenu: some View {
        // Only for editors (the toolbar leaves it out for viewers).
        Menu {
            #if os(iOS)
            if tab == .transactions {
                Section {
                    Button("Select", systemImage: "checkmark.circle") {
                        withAnimation(Motion.change) { editMode = .active }
                    }
                }
            }
            #endif
            if intakeInMore {
                Section { intakeItems }
            }
            Section { editActions }
            Section {
                Button("Finance settings", systemImage: "gearshape") { family.open(.settings(.finance)) }
            }
        } label: {
            Label("More", systemImage: "ellipsis")
        }
    }

    @ViewBuilder
    private var editActions: some View {
        // Sorting goes through the assistant's routes (POST /ai/categorize): not without it.
        if !store.categories.isEmpty, family.isEnabled(.assistant) {
            Button {
                Task { await store.autoCategorize() }
            } label: {
                Label("Sort into categories", systemImage: "sparkles")
                Text(store.aiConfigured
                     ? String(localized: "Like similar earlier ones, the rest with AI")
                     : String(localized: "Like similar earlier ones (set up the assistant for the rest)"))
            }
            .disabled(store.categorizing != nil)
        }
        Button("Find transfers", systemImage: "arrow.left.arrow.right") { findingTransfers = true }
        Button {
            Task { await store.autoCombine() }
        } label: {
            Label("Combine automatically", systemImage: "wand.and.stars")
            Text("All split bookings and likely transfers of this period, without review")
        }
    }

    /// The Finance menu (Mac menu bar, the iPad's ⌘-hold list).
    @ViewBuilder
    private var moduleMenu: some View {
        Picker("View", selection: $tab) {
            ForEach(FinanceTab.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.inline)
        Divider()
        Button("Previous Period") { Task { await store.step(-1) } }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(store.period.mode == .all)
        Button("Next Period") { Task { await store.step(1) } }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(store.period.mode == .all)
        Button("Today") { Task { await store.goToToday() } }
        if store.canEdit {
            Divider()
            switch store.intake {
            case .importCSV:
                Button("Import CSV") { chooseFile(receipt: false) }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
            case let .sync(account):
                Button("Sync \(account.name)") { syncing = account }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
            case let .choice(linked):
                Button("Import CSV") { chooseFile(receipt: false) }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                ForEach(linked) { account in
                    Button("Sync \(account.name)") { syncing = account }
                }
            }
            if store.linkedAccounts.count > 1 {
                Button("Sync All Accounts") { syncingAll = true }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            Button("Scan Receipt") { scanReceipt() }
                .disabled(readingReceipt)
            Button("Find Transfers") { findingTransfers = true }
            if family.isEnabled(.assistant) {
                Button("Sort into Categories") { Task { await store.autoCategorize() } }
                    .disabled(store.categories.isEmpty || store.categorizing != nil)
            }
            Button("Combine Automatically") { Task { await store.autoCombine() } }
        }
        Divider()
        Button("Finance Settings") { family.open(.settings(.finance)) }
    }
}

private extension View {
    /// The list's search field, when there is one (on the Mac only while the list shows: it
    /// filters the list, and the toolbar has little room).
    @ViewBuilder
    func financeSearch(_ query: Binding<String>?, shown: Bool) -> some View {
        if let query {
            pageSearchable(text: query, prompt: Text("Search payee, description, note"), shown: shown)
        } else {
            self
        }
    }
}
