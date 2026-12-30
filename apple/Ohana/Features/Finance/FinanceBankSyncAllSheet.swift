import SwiftUI

/// Syncs every linked account at once (Sync All): starts them on the server, which runs those
/// with the same bank login one after the other on one session, so the bank asks for one TAN for
/// them all; polls them about once a second and lists each account's state, with what the bank
/// asks for on top. An older server without it gets the accounts synced one after the other
/// (each asking for its own TAN). When all have ended the new transactions are sorted into
/// categories, as after a single sync. Cancel stops them all on the server too.
struct FinanceBankSyncAllSheet: View {
    @Bindable var store: FinanceStore
    /// The linked accounts, in the accounts' order.
    let accounts: [FinanceAccount]
    @Environment(\.dismiss) private var dismiss
    @Environment(FamilyContext.self) private var family

    /// Each account's latest sync, by account id.
    @State private var syncs: [String: FinanceBankSync] = [:]
    /// Starting or asking failed (the server refused, or couldn't be reached).
    @State private var problem: String?
    /// Grows with Try Again: the syncs start over.
    @State private var attempt = 0
    /// Whether the loop still runs (until every account's sync has ended).
    @State private var working = true
    @State private var tan = ""
    @State private var sending = false
    /// The new transactions of every round (Try Again starts another), sorted once the sheet is gone.
    @State private var unsorted: [String] = []

    private var running: Bool { problem == nil && working }
    private var canSort: Bool { family.isEnabled(.assistant) && !store.categories.isEmpty }
    /// The sync the bank asks a TAN for, if any.
    private var asking: FinanceBankSync? { ordered.first { $0.status == .tan && $0.tan != nil } }
    private var ordered: [FinanceBankSync] { accounts.compactMap { syncs[$0.id] } }
    private var results: [FinanceBankSync.Result] { ordered.compactMap { $0.status == .done ? $0.result : nil } }

    var body: some View {
        NavigationStack {
            Form { content }
                .animation(Motion.change, value: asking?.id)
                .formStyle(.grouped)
                .readableWidth()
                .navigationTitle("Sync All Accounts")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar { toolbar }
                .task(id: attempt) { await run() }
        }
        .errorBanner()
        // Swiping it away would leave the syncs waiting on the server: Cancel stops them.
        .interactiveDismissDisabled(running)
        .onDisappear(perform: sortNew)
        .presentationDetents([.medium, .large])
        .financeSheetFrame(minWidth: 420, minHeight: 440)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if running {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    Task {
                        await store.cancelAllSyncs()
                        dismiss()
                    }
                }
            }
        } else {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let problem {
            Section {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                Button("Try again", systemImage: "arrow.clockwise") { attempt += 1 }
            }
        } else {
            if let asking, let challenge = asking.tan {
                FinanceBankChallengeSections(challenge: challenge, bank: bankName(of: asking.accountId),
                                             tan: $tan, sending: sending) { send(to: asking.accountId) }
            }
            if !running {
                Section {
                    let added = results.reduce(0) { $0 + $1.added }
                    Label(FinanceText.inflected("^[\(added) new transaction](inflect: true)"),
                          systemImage: "checkmark.circle.fill")
                        .font(.headline)
                    if ordered.contains(where: { $0.status == .failed }) {
                        Button("Try again", systemImage: "arrow.clockwise") { attempt += 1 }
                    }
                }
            }
            Section("Accounts") {
                ForEach(accounts) { account in
                    row(account, sync: syncs[account.id])
                }
            }
        }
    }

    private func row(_ account: FinanceAccount, sync: FinanceBankSync?) -> some View {
        LabeledContent {
            status(of: sync, bank: account.bank?.providerName ?? "")
        } label: {
            Text(account.label)
        }
    }

    @ViewBuilder
    private func status(of sync: FinanceBankSync?, bank: String) -> some View {
        switch sync?.status {
        case .done:
            Label("\(sync?.result?.added ?? 0) new", systemImage: "checkmark.circle.fill")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(.secondary)
        case .failed:
            Label(sync?.error ?? String(localized: "The sync failed."), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red)
                .multilineTextAlignment(.trailing)
        case .tan:
            Text("Waiting for the confirmation").foregroundStyle(.secondary)
        case .running:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(sync?.progressText(bank: bank) ?? "").foregroundStyle(.secondary)
            }
        case .waiting, nil:
            Text(running ? String(localized: "Waiting") : "—").foregroundStyle(.secondary)
        }
    }

    private func bankName(of accountId: String) -> String {
        accounts.first { $0.id == accountId }?.bank?.providerName ?? ""
    }

    // MARK: Work

    /// Starts the syncs (the server answers those under way, if any), then asks again while any
    /// runs. Ends when the sheet goes away (the task is cancelled).
    private func run() async {
        problem = nil
        syncs = [:]
        tan = ""
        working = true
        defer { if !Task.isCancelled { working = false } }
        do {
            guard let started = try await store.startAllSyncs() else {
                try await runOneByOne()
                await finished()
                return
            }
            let ids = Set(started.map(\.id))
            take(started)
            while syncs.values.contains(where: \.isRunning) {
                try await Task.sleep(for: FinanceBankSyncSheet.pollInterval)
                do {
                    // Only the ones started here (a sync started meanwhile elsewhere aside).
                    take(try await store.allSyncStatus().filter { ids.contains($0.id) })
                } catch where APIError.isTemporary(error) && !Task.isCancelled {
                    continue // a moment without the server: ask again
                }
            }
            await finished()
        } catch {
            if error is CancellationError || Task.isCancelled { return }
            problem = error.localizedDescription
        }
    }

    /// An older server without Sync All: each account's sync after the one before has ended.
    private func runOneByOne() async throws {
        for account in accounts {
            var sync: FinanceBankSync
            do {
                sync = try await store.startSync(account.id)
            } catch let error as APIError where error.status == 409 {
                // A refusal (a lockout guard): that account's answer, the others go on.
                syncs[account.id] = FinanceBankSync(id: UUID().uuidString, accountId: account.id, status: .failed,
                                                    error: error.localizedDescription)
                continue
            }
            syncs[account.id] = sync
            while sync.isRunning {
                try await Task.sleep(for: FinanceBankSyncSheet.pollInterval)
                do {
                    sync = try await store.syncStatus(account.id)
                    syncs[account.id] = sync
                } catch where APIError.isTemporary(error) && !Task.isCancelled {
                    continue
                }
            }
        }
    }

    private func take(_ list: [FinanceBankSync]) {
        for sync in list { syncs[sync.accountId] = sync }
    }

    /// Everything reloads, the toast offers to take the new transactions out again.
    private func finished() async {
        let results = results
        guard !results.isEmpty else { return }
        unsorted += results.flatMap(\.ids)
        await store.synced(.merged(results))
    }

    private func send(to accountId: String) {
        let tan = tan.trimmingCharacters(in: .whitespaces)
        guard !tan.isEmpty, !sending else { return }
        sending = true
        Task {
            defer { sending = false }
            do {
                let answer = try await store.sendTan(accountId, tan)
                // A late poll may have seen the end already.
                if syncs[accountId]?.isRunning != false { syncs[accountId] = answer }
                self.tan = ""
            } catch {
                ErrorBanner.shared.show(error)
            }
        }
    }

    /// Once the sheet is gone (Done, or swiped away) the new transactions are sorted, like after a
    /// CSV import (sorting goes through the assistant's routes: not without it; the toast offers Undo).
    private func sortNew() {
        let ids = unsorted
        if canSort, !ids.isEmpty {
            Task { await store.categorize(ids: ids) }
        }
    }
}

extension FinanceBankSync {
    /// A sync this app made up (an older server's refusal to start one).
    init(id: String, accountId: String, status: Status, error: String?) {
        self.init(id: id, accountId: accountId, status: status, step: nil, tan: nil, result: nil, error: error,
                  createdAt: nil, updatedAt: nil, full: nil)
    }
}

extension FinanceBankSync.Result {
    /// The results of several syncs as one (Sync All's toast).
    static func merged(_ results: [Self]) -> Self {
        Self(added: results.reduce(0) { $0 + $1.added },
             duplicates: results.reduce(0) { $0 + $1.duplicates },
             transfers: results.reduce(0) { $0 + $1.transfers },
             splits: results.reduce(0) { $0 + $1.splits },
             ids: results.flatMap(\.ids))
    }
}
