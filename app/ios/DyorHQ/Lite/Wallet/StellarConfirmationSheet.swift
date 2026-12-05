// Stellar copy of ios/DyorHQ/Wallet/TransactionRun.swift ConfirmationSheet (42cd8c7 sha256:102b8f61ad33)
// The Stellar review sheet (docs/DESIGN-stellar-parity.md §8.7, §4.6). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// The confirm → progress → done sheet of every Stellar write, as Monad's `ConfirmationSheet` is of every Monad one. The
/// plan is built by an async closure (`LiteStore`'s `…Plan` calls: verified and priced on the phone), so the sheet shows
/// "Preparing transaction" first, then the review, the Confirm button, and live progress.
///
/// The review shows what the phone holds the transaction to before it signs (§5.2), from the plan's limits and the
/// user's own form (`StellarBoundRows`): every amount the user pays ("You pay", or "You pay at most" where the contract
/// may take less) and the least it must bring back as the phone enforces it ("Minimum": the form's own minimum, under
/// the asset the form chose, or for a new coin the name the form gave it), never a figure, or an asset, that only a
/// step's intent claims. Then the account it pays, unless the plan may pay only the user's own: the address the user
/// typed or confirmed, which every step is held to, with its memo; or, for a change the contract already holds
/// (applying a pending fee recipient change, `PlanBindings.Destination.unchecked`), the address the step's intent
/// names, which the transaction doesn't carry and so nothing holds the step to.
/// The caller's `details` add what the plan can't say (a route, a rate); Swap's review puts them in Monad's order
/// instead (`receives`). Then each asset the plan enables and its reserve, any archived data it restores, its network
/// fees, and whether the account's XLM covers it all. The fees follow this build's pins (`StellarReviewFees`): with fee
/// ceilings (mainnet) the most they can come to, each checked again before it is signed; without them (testnet) about
/// what they will cost, with no most to state; either way "Paid by DyorHQ" where the phone checked that DyorHQ pays.
///
/// Signing follows Monad's Confirm (decision 6): Confirm runs the plan (`LiteStore.run`), whose key provider asks for Face
/// ID or the passcode once, only while App Lock applies, for a seed account, and for the passkey once per signed step for
/// a passkey account. The sheet adds no prompt of its own. A cancelled prompt leaves the sheet as it was: nothing was sent.
/// Notifications come from the store as the plan settles (`LiteSession.onSettled`), never from the sheet.
struct StellarConfirmationSheet<Details: View>: View {
    let title: LocalizedStringResource
    let confirmTitle: LocalizedStringResource
    var build: () async throws -> PreparedAction
    /// The caller's cleanup (clear the form, reload) once the plan settled: on Done, or when the settled sheet is swiped
    /// away.
    let onDone: () -> Void
    /// Fired once when the run ends, with the plan and where each of its steps got: when it settled, and when it stopped
    /// after something was sent (never for a run that sent nothing, which Confirm can start again). A screen that pays
    /// many in several transactions (Disperse) says from it who was paid.
    var onEnded: ((PreparedAction, StellarPlanProgress) -> Void)? = nil
    /// Fired once with the plan's transactions the moment it settles, not on Done, so a swipe-dismiss or an OS kill on the
    /// Done screen can't lose it (GL-3).
    var onCompleted: (([TxStatus]) -> Void)? = nil
    /// When set, a step's "View" calls this with the transaction's hash instead of opening StellarExpert.
    var onView: ((String) -> Void)? = nil
    /// The caller's own guard on the built plan (terms that changed since the form was filled): its
    /// message, and Confirm stays off; nil when the plan may go.
    var check: ((PreparedAction) -> LocalizedStringResource?)? = nil
    /// Swap's review (§8.6.1): what the quote brings, shown in Monad's swap order. The plan's spends ("You pay"), then
    /// "You receive" with this amount, then the plan's minimum as "Minimum received", then `details`. Nil for every other
    /// review: `details`, then the plan's rows.
    var receives: String? = nil
    /// What the caller's screen called the assets it trades, by id and contract (Swap's two sides): they name the plan's
    /// rows for an asset the registry doesn't list (`StellarBoundRows.named`).
    var named: [String: StellarBoundRows.Name] = [:]
    /// Set for a swap whose price impact is 10% or more: Confirm is held for `HoldToConfirmButton.duration`, not tapped,
    /// and VoiceOver's action asks this question first.
    var holdToConfirm: String? = nil
    @ViewBuilder var details: Details

    init(title: LocalizedStringResource, confirmTitle: LocalizedStringResource, build: @escaping () async throws -> PreparedAction,
         onDone: @escaping () -> Void, onEnded: ((PreparedAction, StellarPlanProgress) -> Void)? = nil,
         onCompleted: (([TxStatus]) -> Void)? = nil, onView: ((String) -> Void)? = nil,
         check: ((PreparedAction) -> LocalizedStringResource?)? = nil, receives: String? = nil, named: [String: StellarBoundRows.Name] = [:],
         holdToConfirm: String? = nil, @ViewBuilder details: () -> Details) {
        self.title = title
        self.confirmTitle = confirmTitle
        self.build = build
        self.onDone = onDone
        self.onEnded = onEnded
        self.onCompleted = onCompleted
        self.onView = onView
        self.check = check
        self.receives = receives
        self.named = named
        self.holdToConfirm = holdToConfirm
        self.details = details()
    }

    @Environment(Session.self) private var session
    @Environment(\.stellarSession) private var stellar
    @Environment(\.stellarActions) private var actions
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var run = StellarReviewRun()
    @State private var action: PreparedAction?
    @State private var buildError: String?
    @State private var preparing = true
    /// Where the sheet's own read of the account stands: the preflight, and Confirm, wait for one that went through.
    @State private var accountCheck = AccountCheck.reading
    /// Counts the sheet's reads of the account: when two overlap, the later one decides.
    @State private var accountReads = 0
    /// `onCompleted` fired / `onDone` ran: each once per sheet.
    @State private var ended = false
    @State private var completed = false
    @State private var cleanedUp = false

    /// The sheet's read of the account's XLM (§4.6): on appear, and again on return to the app.
    private enum AccountCheck { case reading, read, failed }

    private var store: LiteStore? { stellar?.store }
    private var isPasskey: Bool { session.isPasskeyAccount }
    /// Whether the review describes fee ceilings: from the pins this build signs with (`StellarReviewFees.ceilings`),
    /// never from the session's store, which a review can outlive (a sign-out under an open sheet), so a testnet review
    /// never falls back to mainnet's "checked again" wording.
    private var ceilings: Bool { StellarReviewFees.ceilings() }

    /// The caller's guard, on the plan built.
    private var checkFailure: LocalizedStringResource? { action.flatMap { check?($0) } }

    /// What the account's XLM can't cover (§4.6), once the sheet's own read of the account went through; nil when it covers
    /// the plan, and until then (Confirm stays off meanwhile).
    private var shortage: StellarXLMShortage? {
        guard accountCheck == .read, let action, let store, let position = store.account?.xlm.flatMap({ XLMReserve($0) }) else { return nil }
        return StellarXLMShortage.of(fees: store.feeKeepBack(action.fees), newReserves: action.fees.newReserves, limits: action.limits,
                                     position: position, isXLM: { Self.isXLM($0, store: store) })
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let receives {
                        // Monad's swap rows, in Monad's order.
                        if let action { StellarBoundRows(action: action, store: store, parts: [.spends], named: named) }
                        DetailRow("You receive", verbatim: receives)
                        if let action { StellarBoundRows(action: action, store: store, parts: [.minimums], minimumReceived: true, named: named) }
                        details
                        if let action { StellarBoundRows(action: action, store: store, parts: [.destination]) }
                    } else {
                        details
                        if let action { StellarBoundRows(action: action, store: store, named: named) }
                    }
                } header: {
                    // Every review names its network, Mainnet or Testnet: the app runs on both.
                    StellarNetworkLine()
                } footer: {
                    if action != nil, !run.isDone {
                        if ceilings {
                            Paragraph(LocalizedStringResource("Your phone checks every transaction against this review before it signs, and refuses anything else.", table: "StellarReview", comment: "The Stellar review sheet, under what the transaction does: the phone signs only what this review shows"))
                        } else {
                            // No fee ceilings (testnet): say what the phone checks, and that the fee isn't among it.
                            Paragraph(LocalizedStringResource("Your phone checks what every transaction spends, receives and pays against this review before it signs, and refuses anything else. On testnet it doesn't check the network fee.", table: "StellarReview", comment: "The Stellar review sheet on testnet, under what the transaction does: what the phone checks before it signs, and that it doesn't check the network fee there"))
                        }
                    }
                }
                if let action, !run.isDone {
                    enableSection(action)
                    restoreSection(action)
                    feeSection(action)
                }
                if let shortage, !run.isRunning, !run.isDone {
                    shortageSection(shortage)
                }
                if action != nil, !run.isRunning, !run.isDone {
                    accountCheckSection
                }
                if let checkFailure, !run.isDone {
                    Section { InlineError(message: checkFailure) }.listRowBackground(Color.clear)
                }
                if preparing {
                    Section {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Preparing transaction").foregroundStyle(.secondary) }
                    }
                }
                if let buildError {
                    Section { InlineError(message: buildError) }.listRowBackground(Color.clear)
                }
                if !run.progress.isEmpty {
                    Section("Progress") { StellarTransactionProgress(steps: run.progress.steps, onView: onView) }
                }
                if case .failed(let message) = run.phase {
                    Section { InlineError(message: message) }.listRowBackground(Color.clear)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(tr(title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(run.isDone ? "Done" : "Cancel") { finish() }
                        .disabled(run.isRunning)
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    if run.isDone {
                        PrimaryButton(title: "Done", systemImage: "checkmark") { finish() }
                    } else if case .failed = run.phase, run.progress.reachedNetwork {
                        // Something already reached the network: no Confirm again from this sheet (it would start the plan
                        // over). Check the sent step with View, then start again from the form.
                        Text(TransactionRun.alreadySent)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        PrimaryButton(title: "Close", systemImage: "xmark") { finish() }
                    } else if stellar?.canSign == false {
                        Paragraph(SessionError.readOnly.localizedDescription)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    } else {
                        let off = preparing || action == nil || buildError != nil || checkFailure != nil || accountCheck != .read || shortage != nil
                        let go = { Task { await confirm() } }
                        if let holdToConfirm {
                            HoldToConfirmButton(title: tr(confirmTitle), question: holdToConfirm, isBusy: run.isRunning, isDisabled: off) { _ = go() }
                        } else {
                            PrimaryButton(title: Text(verbatim: tr(confirmTitle)), isBusy: run.isRunning, isDisabled: off) { _ = go() }
                        }
                    }
                }
                .padding()
                .frame(maxWidth: .infinity)
                .background(.bar)
            }
            // Only while running. A settled sheet may be swiped away: `onCompleted` ran when it settled, and `onDisappear`
            // runs the cleanup Done would have.
            .interactiveDismissDisabled(run.isRunning)
        }
        .onDisappear { cleanUp() }
        // A tapped banner never tears a review down, running or not (the Stellar root's gate).
        .holdsTappedBanners()
        .presentationDetents([.medium, .large])
        // Opaque on purpose: the list fades under the footer, and a translucent sheet would show the presenting screen's
        // dark primary button through that fade.
        .presentationBackground(Color(.systemGroupedBackground))
        .sensoryFeedback(.success, trigger: run.isDone) { _, done in done }
        .sensoryFeedback(.error, trigger: run.failures)
        .task {
            do { action = try await build() } catch { buildError = LiteErrorText.describe(error) }
            preparing = false
        }
        // A fresh read of the account's XLM for the preflight, alongside the plan's build: the review never decides from a
        // stale balance, or from none.
        .task { await readAccount() }
        // Back from Deposit, or from anywhere else: the account is read again, and the preflight with it.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, !run.isRunning, !run.isDone else { return }
            Task { await readAccount() }
        }
    }

    /// Reads the account again for the preflight. The store keeps its last figures when a read fails, and says that one
    /// went through only by moving `LiteStore.updatedAt` (which a holdings read landing meanwhile moves too): Confirm waits
    /// for that, and a read that failed says so, with Try Again.
    private func readAccount() async {
        accountReads += 1
        let read = accountReads
        accountCheck = .reading
        guard let store else {
            accountCheck = .failed
            return
        }
        let started = Date()
        await store.refreshAccount()
        guard read == accountReads else { return }
        accountCheck = store.updatedAt.map { $0 >= started } == true ? .read : .failed
    }

    // MARK: Sections

    /// Each asset the plan enables (a trustline), before the action, with what it holds of the account's XLM, or, for the
    /// account's setup as the phone checked it (§4.3), that DyorHQ pays it: one row and one reserve per trustline, read
    /// from the transactions themselves (`enableRows`).
    @ViewBuilder private func enableSection(_ action: PreparedAction) -> some View {
        let rows = Self.enableRows(action.plan.steps, names: action.names) { step in
            if case .dyorHQ(.setup)? = action.fees.step(step.id)?.payer { return true }
            return false
        }
        if !rows.isEmpty {
            let reserve = baseReserve.map { StellarFormat.units($0) }
            Section {
                ForEach(rows) { row in
                    DetailRow(Text("Enable", tableName: "StellarReview", comment: "The Stellar review: a row for an asset this transaction enables (a Stellar trustline), so the account can hold it. The value is the asset's code (USDC)"),
                              Text(verbatim: row.code))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(reserve.map { Text("Enable \(row.code). Holds \($0) XLM while enabled.", tableName: "StellarReview", comment: "VoiceOver: the review's row for an asset this transaction enables. The first value is its code (USDC), the second an amount of XLM (0.5)") }
                            ?? Text(verbatim: row.code))
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(rows) { row in
                        // The setup's reserve is the sponsor's, never the account's balance.
                        if row.sponsored {
                            Paragraph(LocalizedStringResource("DyorHQ pays this reserve.", table: "StellarReview", comment: "The Stellar review on mainnet, under the asset the account's setup enables: DyorHQ pays the XLM Stellar holds for it. DyorHQ is never translated"))
                        } else if let reserve {
                            Paragraph(LocalizedStringResource("Stellar holds \(reserve) XLM of your balance while \(row.code) is enabled. It's returned if you remove it.", table: "StellarReview", comment: "The Stellar review, under an asset this transaction enables: the minimum balance Stellar keeps for it. The first value is an amount of XLM (0.5), the second the asset's code (USDC)"))
                        }
                    }
                }
            }
        }
    }

    /// Each archived entry the plan brings back first, paid by the user like any other step (§4.9), whatever the step's
    /// label says (`restores`).
    @ViewBuilder private func restoreSection(_ action: PreparedAction) -> some View {
        let restores = action.plan.steps.filter(Self.restores)
        if !restores.isEmpty {
            Section {
                ForEach(restores) { step in
                    Text("Restore archived data for \(Self.restored(step))", tableName: "StellarReview", comment: "The Stellar review: a step that first brings back data the Stellar network archived. The value is what it belongs to (a coin's symbol, an asset's code)")
                }
            }
        }
    }

    /// The most the plan's network fees can come to, or that DyorHQ pays, as the phone checked it (§4.3, §4.6). Where the
    /// build's network has no fee ceilings (testnet's pins), about what they will cost instead, with no "most" to state.
    @ViewBuilder private func feeSection(_ action: PreparedAction) -> some View {
        let summary = StellarFeeSummary(action.fees)
        Section {
            if ceilings {
                DetailRow(Text("Max network fee"), Text(verbatim: StellarFormat.feeSummary(summary)))
            } else {
                DetailRow(Text("Network fee", tableName: "StellarReview", comment: "The Stellar review, on testnet: the row with about what the network fees will cost"),
                          Text(verbatim: StellarFormat.feeEstimate(summary, stroops: StellarFeeSummary.estimatedTotal(action.fees, estimates: store?.fees))))
            }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if !ceilings, summary.value != .paidByDyorHQ {
                    Paragraph(LocalizedStringResource("An estimate. The network sets each fee as its transaction is built, and on testnet nothing caps it.", table: "StellarReview", comment: "The Stellar review on testnet, under the network fee's estimate: it is an estimate, and nothing caps the fee there"))
                }
                if ceilings, summary.value != .paidByDyorHQ {
                    Paragraph("The most the network can charge. Each transaction's fee is checked again before it's signed, and refused if it's unusually high.")
                }
                switch summary.sponsorReason {
                case .setup?:
                    Paragraph(LocalizedStringResource("DyorHQ pays this one: your account's setup.", table: "StellarReview", comment: "The Stellar review, under the network fee DyorHQ pays: it pays the fee of the account's setup only. DyorHQ is never translated"))
                case .starterSwap?, nil:
                    // A starter swap's "Paid by DyorHQ" says it all; every other step's fee is the user's own
                    // (docs/DESIGN-stellar-native.md §2.4).
                    EmptyView()
                }
            }
        }
    }

    /// The account's XLM doesn't cover the plan: Monad's "Not enough MON to pay for gas.", with the way to add some. Confirm
    /// stays off until a read of the account says it does.
    @ViewBuilder private func shortageSection(_ shortage: StellarXLMShortage) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                if shortage.fee {
                    InlineError(message: LocalizedStringResource("Not enough XLM for the network fee.", table: "StellarReview", comment: "The Stellar review: the account's XLM can't pay this transaction's network fee (and what it spends). XLM is never translated"))
                } else {
                    InlineError(message: LocalizedStringResource("Not enough XLM for Stellar's minimum balance.", table: "StellarReview", comment: "The Stellar review: the account's XLM pays the fee, but not the minimum balance Stellar keeps for what this transaction adds. Stellar and XLM are never translated"))
                }
                Paragraph(LocalizedStringResource("You need about \(StellarFormat.units(shortage.need)) XLM and can spend \(StellarFormat.units(shortage.spendable)) XLM. Your account keeps \(StellarFormat.units(shortage.minBalance)) XLM to stay open.", table: "StellarReview", comment: "The Stellar review, when the account's XLM is short. The values are amounts of XLM: what the transaction needs, what the account can spend, and the minimum balance Stellar keeps in it"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    Haptics.tap()
                    actions.addFunds()
                } label: {
                    Text("Add XLM", tableName: "StellarReview", comment: "Button in the Stellar review when the account's XLM is short: opens Deposit to add XLM. XLM is never translated")
                }
                .buttonStyle(.bordered)
            }
        }
        .listRowBackground(Color.clear)
    }

    /// The sheet's read of the account, while it is under way or when it failed: Confirm waits for it either way.
    @ViewBuilder private var accountCheckSection: some View {
        switch accountCheck {
        case .reading:
            Section {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Reading your balances…").foregroundStyle(.secondary) }
            }
        case .failed:
            Section {
                InlineError(message: "Couldn’t check your wallet’s balance. Check your connection and try again.")
                Button("Try Again", systemImage: "arrow.clockwise") { Task { await readAccount() } }
            }
        case .read:
            EmptyView()
        }
    }

    // MARK: Running

    /// The plan, through the store's own task (it goes on if the sheet closes, and settles once): the key provider asks
    /// what Monad's Confirm would (App Lock once when it applies, or the passkey per step), with the confirm title as the
    /// prompt's reason.
    private func confirm() async {
        guard let action, let store, !run.isRunning else { return }
        let reason = tr("Confirm \(tr(confirmTitle))")
        // The run applies every event before it returns, so its progress is where it got: a run that stopped after
        // reaching the network ends here too, and the screen records what may have been paid.
        let results = await run.start(action, store: store, reason: reason, passkey: isPasskey)
        if !ended, results != nil || run.progress.reachedNetwork {
            ended = true
            onEnded?(action, run.progress)
        }
        guard let results, !completed else { return }
        completed = true
        onCompleted?(results)
    }

    /// Dismiss and, when the plan settled, run the caller's cleanup. `onCompleted` already ran at settlement, before this on
    /// purpose: callers clear their input in `onDone`, and `onCompleted` may read that live input to record the action.
    private func finish() {
        dismiss()
        cleanUp()
    }

    private func cleanUp() {
        guard run.isDone, !cleanedUp else { return }
        cleanedUp = true
        onDone()
    }

    // MARK: Reading the plan

    /// The ledger's base reserve, in stroops, from the last read of the fees or the account.
    private var baseReserve: Int64? {
        store?.fees.flatMap { Int64($0.baseReserve) } ?? store?.account?.xlm.flatMap { Int64($0.baseReserve) }
    }

    /// What a built step's transaction itself does that the review names: the trustlines its changeTrust operations add or
    /// keep (CODE:ISSUER, each once; a limit of 0 removes one and enables nothing), and whether it restores archived data.
    struct Built: Equatable {
        var trustlines: [String] = []
        var restores = false
    }

    /// The step's transaction as the review reads it; nil for a step not built yet, and for a transaction that doesn't
    /// read (the run never signs that one).
    static func built(_ step: PlanStep) -> Built? {
        guard let xdr = step.xdr, let envelope = try? TransactionEnvelope(base64: xdr) else { return nil }
        var built = Built()
        var seen = Set<String>()
        for op in envelope.transaction.operations {
            switch op.body {
            case .changeTrust(let asset, let limit) where limit != 0:
                if seen.insert(asset.spec).inserted { built.trustlines.append(asset.spec) }
            case .restoreFootprint:
                built.restores = true
            default:
                break
            }
        }
        return built
    }

    /// One asset the review says the plan enables.
    struct EnableRow: Identifiable, Equatable {
        /// The trustline (CODE:ISSUER); for an Enable step with nothing to read yet, that step's id.
        let id: String
        let code: String
        /// The account's setup enables it, and DyorHQ pays its reserve.
        let sponsored: Bool
    }

    /// What the plan enables, one row per trustline, whatever a step's label says: each a built step's transaction changes
    /// (its changeTrust operations), else what a step's intent lists (the run holds the transaction to it), else, for an
    /// Enable step with no intent yet, one row by its label. Named as the screen named an asset the registry doesn't list
    /// (`names`, `PreparedAction.names`: Blend's test USDC), else by its code.
    static func enableRows(_ steps: [PlanStep], names: [String: String], sponsored: (PlanStep) -> Bool) -> [EnableRow] {
        var rows: [EnableRow] = []
        var seen = Set<String>()
        func add(_ classic: String, _ step: PlanStep) {
            guard classic != "native", seen.insert(classic).inserted else { return }
            let code = LiteSpendAsset.code(ofClassic: classic)
            rows.append(EnableRow(id: classic, code: names[code] ?? code, sponsored: sponsored(step)))
        }
        for step in steps {
            if let built = built(step) {
                for classic in built.trustlines { add(classic, step) }
            } else if let trust = step.intent?.trust, !trust.isEmpty {
                for classic in trust { add(classic, step) }
            } else if (step.stepKind ?? step.intent?.kind) == "trust" {
                let code = code(of: step)
                rows.append(EnableRow(id: step.id, code: names[code] ?? code, sponsored: sponsored(step)))
            }
        }
        return rows
    }

    /// Whether a step brings back archived data: its transaction restores, or its intent is a restore or lists the
    /// operation, or, with no intent yet, its label says so.
    static func restores(_ step: PlanStep) -> Bool {
        if built(step)?.restores == true { return true }
        guard let intent = step.intent else { return step.stepKind == "restore" }
        return intent.kind == "restore" || (intent.ops ?? []).contains("restoreFootprint")
    }

    /// The code of the asset an Enable step with nothing to read enables, as its intent or its label names it.
    static func code(of step: PlanStep) -> String {
        if case .string(let asset)? = step.intent?.display?["asset"], !asset.isEmpty { return asset }
        if let trust = step.intent?.trust?.first {
            return trust == "native" ? "XLM" : String(trust.split(separator: ":").first ?? Substring(trust))
        }
        return step.label
    }

    /// What a restore step brings back, as its intent names it.
    static func restored(_ step: PlanStep) -> String {
        for key in ["symbol", "asset", "name"] {
            if case .string(let name)? = step.intent?.display?[key], !name.isEmpty { return name }
        }
        return step.label
    }

    /// Whether `id` (a limit's asset: a registry id or its contract) is XLM.
    static func isXLM(_ id: String, store: LiteStore) -> Bool {
        id == "XLM" || id == "native" || store.asset("XLM")?.contract == id
    }
}

/// The fee rules the review describes: those of the pins this build signs with (`LiteGate.pinned`), which never change
/// while the app runs, rather than the session's store, which a review can outlive.
enum StellarReviewFees {
    /// Whether `pinned`'s network holds the user's own fees to ceilings (`FeePolicy.userCeilings`: mainnet's pins do,
    /// testnet's don't). With them the review shows "Max network fee", the most the fees can come to, and says each is
    /// checked again before it is signed and refused if unusually high; without them, "Network fee", about what they
    /// cost, that nothing caps them, and that the phone doesn't check the fee there.
    static func ceilings(_ pinned: PinnedContracts = LiteGate.pinned) -> Bool { pinned.feePolicy.userCeilings }
}

extension StellarFormat {
    /// The Max network fee row's value when the phone checked that DyorHQ pays every step of the plan (§4.3): written
    /// only here, with the review's sponsored rows.
    static var sponsoredFee: String {
        liteTr(LocalizedStringResource("Paid by DyorHQ", table: "StellarReview", comment: "The review's Max network fee row, when DyorHQ pays this transaction's network fee (a new account's setup, or a first swap into XLM). DyorHQ is never translated"))
    }
}

/// Where the review's run stands: Monad's `TransactionRun`, for a Stellar plan.
@Observable
@MainActor
final class StellarReviewRun {
    enum Phase: Equatable { case idle, running, done, failed(String) }

    private(set) var phase: Phase = .idle
    private(set) var progress = StellarPlanProgress()
    /// Counts failures, for the error haptic.
    private(set) var failures = 0

    var isRunning: Bool { phase == .running }
    var isDone: Bool { phase == .done }

    /// Runs `action` and returns its transactions once it settles; nil when it didn't. A plan that sent something is never
    /// started again from the same sheet (`TransactionRun.alreadySent`): a call that already landed would land twice.
    func start(_ action: PreparedAction, store: LiteStore, reason: String, passkey: Bool) async -> [TxStatus]? {
        var titles: [String: String] = [:]
        for step in action.plan.steps where titles[step.id] == nil { titles[step.id] = action.title(of: step) }
        return await start(titles: titles, title: action.title, passkey: passkey, failure: { LiteErrorText.describe($0, for: action) }) { onEvent in
            try await store.run(action, reason: reason, onEvent: onEvent)
        }
    }

    /// The run through `run` (the store's, or a test's): each step's progress row titled from `titles` (else `title`).
    /// Every event `run` reports is applied before this returns, whether it settled or stopped: what the caller reads of
    /// `progress` then, such as whether anything reached the network, is where the run got.
    func start(titles: [String: String], title: String, passkey: Bool, failure: (Error) -> String,
               run: (@escaping @Sendable (PlanRunner.Event) -> Void) async throws -> [TxStatus]) async -> [TxStatus]? {
        guard !isRunning else { return nil }
        guard !progress.reachedNetwork else {
            fail(TransactionRun.alreadySent)
            return nil
        }
        phase = .running
        progress = StellarPlanProgress()
        // A lock or an app switch mid-plan suspends it: the time iOS grants lets the step in flight still be sent and seen
        // (GL-2).
        let background = BackgroundTime("Transaction") // not localized: the background task's name, never shown
        defer { background.end() }
        // The runner reports from its own task; its events are applied here, in order, and all of them before the run's end
        // is read.
        let (events, sink) = AsyncStream.makeStream(of: PlanRunner.Event.self)
        let applying = Task { @MainActor in
            for await event in events { self.record(event, titles: titles, title: title, passkey: passkey) }
        }
        func applied() async {
            sink.finish()
            await applying.value
        }
        do {
            let results = try await run { event in sink.yield(event) }
            await applied()
            phase = .done
            return results
        } catch where Self.isCancellation(error) {
            await applied()
            // A prompt the person dismissed: say plainly what did and didn't happen.
            fail(progress.reachedNetwork ? tr("Stopped at \(BiometricGate.promptName). Only the steps above were sent.") : TransactionRun.notSent)
        } catch {
            await applied()
            fail(failure(error))
        }
        return nil
    }

    private func record(_ event: PlanRunner.Event, titles: [String: String], title: String, passkey: Bool) {
        let id: String
        switch event {
        case .building(let step, _), .signing(let step, _), .signed(let step, _, _), .submitted(let step, _), .confirmed(let step, _): id = step
        }
        progress.apply(event, title: titles[id] ?? title, passkey: passkey)
    }

    private func fail(_ message: String) {
        phase = .failed(message)
        failures += 1
    }

    /// A Face ID, passcode or passkey prompt the person dismissed: nothing was signed by it.
    static func isCancellation(_ error: Error) -> Bool {
        (error as? LiteSession.Failure) == .cancelled || error is CancellationError
    }
}

/// What the account's XLM can't cover in a plan, before anything is signed (§4.6): the counterpart of Monad's "Not enough
/// MON to pay for gas."
struct StellarXLMShortage: Equatable {
    /// The network fee (with the XLM the plan spends) can't be paid; false when only the reserves it adds can't be held.
    let fee: Bool
    /// About what the plan needs, in stroops: the user's fees, the XLM it spends and the reserves it adds.
    let need: Int64
    let spendable: Int64
    /// What the account keeps to stay open.
    let minBalance: Int64

    /// Nil when `position` covers a plan's network fees (`fees`: what they keep back, `LiteStore.feeKeepBack(_:)`, the
    /// figure Max keeps too), the XLM among its `limits` (`PreparedAction`'s) and the `newReserves` it adds.
    static func of(fees: Int64, newReserves: Int, limits: [String: Int64], position: XLMReserve, isXLM: (String) -> Bool) -> StellarXLMShortage? {
        let spent = limits.filter { isXLM($0.key) }.values.reduce(Int64(0)) { sum($0, max(0, $1)) }
        let payable = sum(max(0, fees), spent)
        let need = sum(payable, position.reserves(newReserves))
        guard position.spendable < need else { return nil }
        return StellarXLMShortage(fee: position.spendable < payable, need: need, spendable: position.spendable, minBalance: position.minBalance)
    }

    private static func sum(_ a: Int64, _ b: Int64) -> Int64 {
        let (value, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : value
    }
}

/// The review's rows from the plan and the user's own form (§5.2): what the user pays (the plan's limits), the least it
/// must bring back, the account it pays and its memo. Each figure is the least the phone enforces, from the user's own
/// form (`PlanBindings`), never a figure only a step's intent claims; and a minimum is named by the asset the form
/// bound it to, or by what the form called a coin that has no contract yet, never by an asset only an intent names.
/// "To" is the address the user typed or confirmed (`.confirmed`), which every step is held to, as its memo is. The
/// one exception is a change the contract already holds (applying a pending fee recipient change, `.unchecked`): there
/// "To" is the address the step's intent names, which the transaction doesn't carry, so nothing holds the step to it,
/// and that review shows beside it the proposed recipient its own screen read. An asset is called what the registry,
/// else the review's screen, else a step's intent calls it (`name`).
struct StellarBoundRows: View {
    /// The plan's rows, in the order they show.
    enum Part { case spends, minimums, destination }

    let action: PreparedAction
    let store: LiteStore?
    /// The rows shown: every one, unless a review places them among its own (Swap's, in Monad's order).
    var parts: Set<Part> = [.spends, .minimums, .destination]
    /// The minimum's label: Monad's swap says "Minimum received"; every other review "Minimum".
    var minimumReceived = false
    /// What the review's own screen called an asset, by its id and the contract the phone derives from it (Swap's two
    /// sides, as Monad's review names both by symbol): it names a row for an asset the registry doesn't list (a DyorHQ
    /// coin, a pasted asset, or Blend's test USDC, which the registry holds unlisted under Circle's code) before anything
    /// a step's intent says, and reads its units at the decimals that screen used. Under `PlanBindings.anyAsset`: the
    /// coin a minimum bound for whatever a step brings is for (Create's new coin, by its ticker), which names that row.
    var named: [String: Name] = [:]

    /// An asset as a row names it: its code, and the decimals its units are read at.
    struct Name: Equatable {
        let code: String
        var decimals = StellarFormat.decimals
    }

    var body: some View {
        if parts.contains(.spends) {
            ForEach(spends, id: \.asset) { spend in
                DetailRow(spend.atMost
                          ? Text("You pay at most", tableName: "StellarReview", comment: "The Stellar review: the most this transaction may spend of an asset (the contract may take less)")
                          : Text("You pay"),
                          Text(verbatim: amount(spend)))
            }
        }
        if parts.contains(.minimums) {
            ForEach(Self.minimumRows(action.bindings, store: store, named: named, intents: intents, spent: action.spendNames), id: \.asset) { minimum in
                DetailRow(minimumReceived ? Text("Minimum received") : Text("Minimum"), Text(verbatim: minimum.text))
            }
        }
        if parts.contains(.destination) { destination }
    }

    /// The account the plan pays and its memo. No "To" for a plan the run holds to the user's own account (`.own`, as a
    /// swap's): every step may pay only the user, so there is no other address to check.
    @ViewBuilder private var destination: some View {
        if let to = Self.recipientAddress(action.bindings, intents: intents) {
            // The whole address the transaction pays, never a short form: a look-alike address can share its first and
            // last characters, so the user checks every one (§5.2). Monospaced, selectable, read out character by character.
            LabeledContent {
                StellarAddressText(to, whole: true).foregroundStyle(.secondary)
            } label: {
                Text("To")
            }
            .font(.subheadline)
        }
        if let memo = intents.lazy.compactMap(\.memo).first {
            DetailRow(Text("Memo", tableName: "StellarReview", comment: "The Stellar review: the memo this transaction carries, as the recipient (an exchange, a cash provider) asked for it"),
                      Text(verbatim: memo.value))
                .textSelection(.enabled)
        }
    }

    /// The address the review shows as "To": the first a step's intent names, unless the plan is bound to the user's own
    /// account (`PlanBindings.Destination.own`), under which the run refuses any other address.
    static func recipient(_ bindings: PlanBindings, intents: [Intent]) -> String? {
        guard bindings.destination != .own else { return nil }
        return intents.lazy.compactMap(\.to).first
    }

    /// `recipient` as the "To" row shows it: a G… or C… address whose checksum holds, the only kind a Stellar transaction
    /// pays and the only kind a form confirms. Anything else is no address of a Stellar payment, and is never shown as one.
    static func recipientAddress(_ bindings: PlanBindings, intents: [Intent]) -> StellarAccountID? {
        recipient(bindings, intents: intents).flatMap(StellarAccountID.init)
    }

    private var intents: [Intent] { action.plan.steps.compactMap(\.intent) }

    private struct Line: Equatable {
        let asset: String
        let units: Int64
        var atMost = false
    }

    /// Every limit the user confirms (`PreparedAction.limits`): exact, unless a step that spends it may take less (a
    /// curve buy refunds what the curve didn't use; a launch's developer buy likewise).
    private var spends: [Line] {
        action.limits.sorted { $0.key < $1.key }.map { asset, units in
            let atMost = action.plan.steps.contains { step in
                guard let intent = step.intent, intent.spend[asset] != nil else { return false }
                return ["launch_buy", "launch_create"].contains(intent.kind)
            }
            return Line(asset: asset, units: units, atMost: atMost)
        }
    }

    /// The least each asset must bring back, as the phone enforces it, from the user's own form alone: the minimum the
    /// form computed (`PlanBindings.minimums`), or where the plan is bound as a starter the lesser figure a starter step
    /// the review held built is held to (`PlanBindings.starterMinimums`). A minimum for whatever a step brings
    /// (`PlanBindings.anyAsset`: a launch's developer buy, of a coin that has no contract until it is launched) stays
    /// under that key: the run holds whatever a step receives to it, and nothing binds the asset a step's intent keys
    /// it by, so its row is named from the form (`anyAssetAmount`). No step's intent is read here: a step can't show more
    /// than the run holds it to, nor name the asset a minimum is for.
    static func minimums(_ bindings: PlanBindings) -> [String: Int64] {
        var found: [String: Int64] = [:]
        for (asset, least) in bindings.minimums where least > 0 {
            found[asset] = bindings.starterMinimums?[asset].map { min($0, least) } ?? least
        }
        return found
    }

    /// A minimum row: the asset it is for (`PlanBindings.anyAsset` for whatever a step brings), and its figure as the
    /// review writes it.
    struct MinimumRow: Equatable {
        let asset: String
        let text: String
    }

    /// The review's minimum rows, in a steady order: each the least the phone enforces (`minimums`, from the user's form
    /// alone), named as the plan's spends are (`amount(_:of:…)`), so a minimum bound for whatever a step brings is named
    /// from the review's screen alone. `spent`: `PreparedAction.spendNames`.
    static func minimumRows(_ bindings: PlanBindings, store: LiteStore?, named: [String: Name], intents: [Intent],
                            spent: [String: LiteSpendName]) -> [MinimumRow] {
        minimums(bindings).sorted { $0.key < $1.key }.map { asset, units in
            MinimumRow(asset: asset, text: amount(units, of: asset, store: store, named: named, intents: intents, spent: spent))
        }
    }

    private func amount(_ line: Line) -> String {
        Self.amount(line.units, of: line.asset, store: store, named: named, intents: intents, spent: action.spendNames)
    }

    /// An amount of `asset` as a row writes it. A minimum bound for whatever a step brings is named from the review's
    /// screen alone (`anyAssetAmount`), never from a step's intent. What the plan may spend is named, and read at the
    /// decimals it was signed at, from what the screen showed (`spent`, `PreparedAction.spendNames`): never from the
    /// server's config. Any other asset as `name` names it.
    static func amount(_ units: Int64, of asset: String, store: LiteStore?, named: [String: Name], intents: [Intent],
                       spent: [String: LiteSpendName]) -> String {
        if asset == PlanBindings.anyAsset { return anyAssetAmount(units, named: named) }
        if let shown = spent[asset] { return StellarFormat.amount(units, code: shown.code, decimals: shown.decimals) }
        let name = Self.name(asset, store: store, named: named, intents: intents)
        return StellarFormat.amount(units, code: name.code, decimals: name.decimals)
    }

    /// A minimum bound for whatever a step brings (`PlanBindings.anyAsset`), as its row writes it: under the coin the
    /// review's screen named (`named[PlanBindings.anyAsset]`: Create's new coin, by the ticker the form launches it with),
    /// read at that screen's decimals; with no coin named, the figure alone. Never under an asset a step's intent names:
    /// the verifiers hold the call's minimum to the figure, whatever asset the intent keys it by.
    static func anyAssetAmount(_ units: Int64, named: [String: Name]) -> String {
        guard let coin = named[PlanBindings.anyAsset] else { return StellarFormat.units(units) }
        return StellarFormat.amount(units, code: coin.code, decimals: coin.decimals)
    }

    /// An asset's name: the registry's code (for an asset it holds unlisted, the screen's name first), else what the
    /// review's screen called it (`named`), else what a step's intent calls it, else its short contract id.
    static func name(_ asset: String, store: LiteStore?, named: [String: Name], intents: [Intent]) -> Name {
        name(asset, registry: store?.asset(asset), named: named, intents: intents)
    }

    /// The same, given the registry's entry for the asset (nil when it has none). An asset the registry holds but doesn't
    /// list (Blend's test USDC, under Circle's code) is named as the review's screen called it, when it did: its code
    /// alone would read as the asset the registry lists under that code. A listed asset is always the registry's code.
    static func name(_ asset: String, registry: AssetInfo?, named: [String: Name], intents: [Intent]) -> Name {
        if let registry, registry.listed != false { return Name(code: registry.code) }
        if let shown = named[asset] { return shown }
        if let registry { return Name(code: registry.code) }
        for intent in intents {
            let display = intent.display ?? [:]
            if case .string(let token)? = display["token"], token == asset, case .string(let symbol)? = display["symbol"] { return Name(code: symbol) }
        }
        if asset == "native" { return Name(code: "XLM") }
        return Name(code: StellarAccountID(asset)?.short ?? asset)
    }
}
/// A Confirm that is held, not tapped: the brand's full fill while it can be held, a darker fill sweeping across while
/// it is pressed, and it confirms once held for `duration`. VoiceOver's double tap asks `question` first, then confirms
/// (`HoldToConfirmFlow`). Disabled, it takes the neutral fill PrimaryButton uses.
struct HoldToConfirmButton: View {
    static let duration: Double = 1.5
    let title: String
    let question: String
    var isBusy = false
    var isDisabled = false
    let action: () -> Void
    @State private var holding = false
    @State private var flow = HoldToConfirmFlow()

    var body: some View {
        let unavailable = isDisabled && !isBusy
        ZStack(alignment: .leading) {
            // Enabled: the brand's full fill, as Confirm's own. Unavailable: the neutral fill PrimaryButton uses.
            Capsule().fill(unavailable ? Color(.systemGray5) : Color.brand)
            // While held, a darker fill sweeps across in `duration`: where it reaches the end, the swap is sent.
            GeometryReader { geo in
                Capsule().fill(Color.black.opacity(0.28))
                    .frame(width: holding ? geo.size.width : 0)
                    .animation(holding ? .linear(duration: Self.duration) : .easeOut(duration: 0.2), value: holding)
            }
            HStack(spacing: 8) {
                Spacer()
                if isBusy { ProgressView().tint(.white) } else {
                    Image(systemName: "hand.tap.fill")
                    Text(verbatim: liteTr(LocalizedStringResource("Hold to \(title)", table: "StellarSwap", comment: "[tight] The Stellar review's button for a swap with a large price impact: it confirms only when held. The value is the button's action (Swap)")))
                        .font(.headline)
                }
                Spacer()
            }
            .foregroundStyle(unavailable ? Color(.secondaryLabel) : Color.white)
        }
        .frame(height: 54)
        .clipShape(Capsule())
        .contentShape(Capsule())
        .onLongPressGesture(minimumDuration: Self.duration, maximumDistance: 40) {
            guard flow.held(enabled: !isDisabled && !isBusy) else { return }
            Haptics.success()
            action()
        } onPressingChanged: { pressing in
            holding = pressing && !isDisabled && !isBusy
        }
        .accessibilityElement()
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { flow.voiceOverActivate(enabled: !isDisabled && !isBusy) }
        .confirmationDialog(Text(verbatim: question), isPresented: $flow.asking, titleVisibility: .visible) {
            Button(title) { if flow.answer(confirm: true, enabled: !isDisabled && !isBusy) { action() } }
        }
        .disabled(isDisabled)
    }
}

/// What HoldToConfirmButton does, apart from how it looks: a hold that lasts its whole duration confirms; VoiceOver's
/// action never confirms on its own, it asks (`asking`), and only the question's own button confirms. Nothing happens
/// while the button is disabled or busy.
struct HoldToConfirmFlow {
    /// The question is on screen (the dialog's own binding, which SwiftUI clears as it closes).
    var asking = false
    /// VoiceOver's action asked, and the question has had no answer yet.
    private(set) var asked = false

    /// A hold that lasted the whole duration: whether it confirms.
    func held(enabled: Bool) -> Bool { enabled }

    /// VoiceOver's activate: asks first.
    mutating func voiceOverActivate(enabled: Bool) {
        guard enabled else { return }
        asked = true
        asking = true
    }

    /// The question's answer: whether it confirms (only a yes to a question that was asked, while still enabled).
    mutating func answer(confirm: Bool, enabled: Bool) -> Bool {
        defer { asked = false; asking = false }
        return asked && confirm && enabled
    }
}
#endif
