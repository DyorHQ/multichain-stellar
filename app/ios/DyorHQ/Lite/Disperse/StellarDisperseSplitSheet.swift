// Split equally, and what a dispersal did once it ran (docs/DESIGN-stellar-native.md §3.5). Internal builds only
// (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// Split equally: one total, divided among the list's recipients in whole base units. What doesn't divide goes one
/// unit each to the first recipients, so the amounts add up to the total exactly.
struct StellarDisperseSplitSheet: View {
    let count: Int
    let asset: StellarSendAsset
    /// What the account can send of the token.
    let available: Int64?
    /// The most it can send, for Max.
    let max: () -> Int64
    let onApply: (Int64) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var total = ""
    @FocusState private var focused: Bool

    private var units: Int64? { try? DisperseList.amount(total, decimals: asset.decimals).get() }

    private var share: (each: Int64, extra: Int)? {
        guard let units, count > 0 else { return nil }
        return (units / Int64(count), Int(units % Int64(count)))
    }

    private var overAvailable: Bool {
        guard let units, let available else { return false }
        return units > available
    }

    /// A total that leaves someone with nothing: fewer base units than recipients.
    private var tooSmall: Bool { share.map { $0.each == 0 } ?? false }

    private var canApply: Bool { units != nil && !overAvailable && !tooSmall }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    StellarAmountField(placeholder: LocalizedStringResource("Total", table: "StellarDisperse", comment: "[tight] Split equally, in Disperse on Stellar: the placeholder of the field for the total to divide among the recipients"),
                                       text: $total, code: asset.code) {
                        Haptics.selection()
                        total = StellarFormat.plain(units: max(), decimals: asset.decimals)
                    }
                    .focused($focused)
                } header: {
                    Text("Split a total across \(count) recipients", tableName: "StellarDisperse", comment: "Split equally, in Disperse on Stellar: the heading over the total. The value is how many recipients the list holds")
                } footer: {
                    VStack(alignment: .leading, spacing: Space.tight) {
                        if overAvailable, let available {
                            Text("More than your \(StellarFormat.units(available, decimals: asset.decimals)) \(asset.code).").foregroundStyle(Color.attention)
                        } else if tooSmall {
                            Text("That's too little to give everyone something.", tableName: "StellarDisperse", comment: "Split equally, in Disperse on Stellar: the total is smaller than one smallest unit per recipient")
                                .foregroundStyle(Color.attention)
                        } else if let share {
                            Text("\(StellarFormat.plain(units: share.each, decimals: asset.decimals)) \(asset.code) each", tableName: "StellarDisperse", comment: "Split equally, in Disperse on Stellar: what each recipient gets. The first value is an amount, the second the token's code (USDC)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .monospacedDigit()
                            if share.extra > 0 {
                                Text("The first \(share.extra) get the smallest unit more, so it adds up exactly.", tableName: "StellarDisperse", comment: "Split equally, in Disperse on Stellar: the total doesn't divide evenly, so this many recipients at the top of the list get one more of the token's smallest unit")
                            }
                        } else if let available {
                            Text("Available: \(StellarFormat.units(available, decimals: asset.decimals)) \(asset.code)")
                        }
                    }
                }
            }
            .navigationTitle(tr(LocalizedStringResource("Split equally", table: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar, a button: divides one total equally among the recipients")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        guard canApply, let units else { return }
                        onApply(units)
                        dismiss()
                    } label: {
                        Text("Apply", tableName: "StellarDisperse", comment: "[tight] Split equally, in Disperse on Stellar: the button that writes each recipient's share into the list")
                    }
                    .disabled(!canApply)
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - The result

/// What a dispersal did: sent to everyone, or where it stopped and who that leaves. Each transaction is listed with who
/// it pays and a link to it; what was paid can be exported. Done starts a new list after a full run; after one that
/// stopped, the list is left holding only who wasn't seen paid.
struct StellarDisperseResultView: View {
    let result: StellarDisperseResult
    let onDone: () -> Void

    private var paid: [DisperseList.Recipient] { result.recipients(.paid) }
    private var sent: [DisperseList.Recipient] { result.recipients(.sent) }
    private var unknown: [DisperseList.Recipient] { result.recipients(.unknown) }
    private var notSent: [DisperseList.Recipient] { result.recipients(.notSent) }

    private func amount(_ state: StellarDisperseResult.Batch.State) -> String {
        StellarFormat.amount(result.total(state), code: result.code, decimals: result.decimals)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Space.group) {
                hero
                summary
                transactions
                if !result.isComplete { explanation }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.wide)
            .padding(.bottom, Space.wide)
        }
        .background(Color(.systemGroupedBackground))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: Space.close) {
                if !paid.isEmpty {
                    ShareLink(item: StellarDisperseExport(name: DisperseList.exportName(on: Date()), csv: result.paidCSV),
                              preview: SharePreview(DisperseList.exportName(on: Date()))) {
                        Label {
                            Text("Export what was paid", tableName: "StellarDisperse", comment: "The result of a dispersal on Stellar, a button: shares or saves a CSV file of the recipients that were paid and their amounts")
                        } icon: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
                if result.isComplete {
                    PrimaryButton(title: "Done", systemImage: "checkmark") { onDone() }
                } else {
                    PrimaryButton(title: Text("Back to the list", tableName: "StellarDisperse", comment: "The result of a dispersal on Stellar that stopped partway, a button: returns to the list, which now holds only the recipients who weren't paid")) { onDone() }
                }
            }
            .padding(.horizontal, Space.gutter)
            .padding(.vertical, Space.close)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
    }

    private var hero: some View {
        VStack(spacing: Space.close) {
            Image(systemName: result.isComplete ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 52))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(result.isComplete ? Color.positive : Color.attention)
                .accessibilityHidden(true)
            if result.isComplete {
                Text("Sent to everyone", tableName: "StellarDisperse", comment: "The result of a dispersal on Stellar: every recipient on the list was paid")
                    .font(.title2.weight(.bold))
            } else {
                Text("It stopped partway", tableName: "StellarDisperse", comment: "The result of a dispersal on Stellar: one of its transactions failed, so only some recipients were paid")
                    .font(.title2.weight(.bold))
            }
            if !paid.isEmpty {
                Text("\(amount(.paid)) to \(StellarDisperseText.recipients(paid.count))", tableName: "StellarDisperse", comment: "The result of a dispersal on Stellar: what was paid and to whom. The first value is an amount with its code (120 XLM), the second a count of recipients already in the app's language (12 recipients)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var summary: some View {
        if !result.isComplete {
            VStack(spacing: Space.close) {
                DetailRow(Text("Paid", tableName: "StellarDisperse", comment: "[tight] The result of a dispersal on Stellar: the label of the recipients a confirmed transaction paid"),
                          Text(verbatim: line(paid.count, .paid)), tint: paid.isEmpty ? .secondary : .positive)
                if !sent.isEmpty {
                    DetailRow(Text("Sent, not confirmed", tableName: "StellarDisperse", comment: "[tight] The result of a dispersal on Stellar: the label of the recipients of a transaction that was sent but not seen confirmed"),
                              Text(verbatim: line(sent.count, .sent)), tint: .attention)
                }
                if !unknown.isEmpty {
                    DetailRow(Text("Outcome unknown", tableName: "StellarDisperse", comment: "[tight] The result of a dispersal on Stellar: the label of the recipients of a transaction that was signed and handed over, with no answer back, so it may or may not be on the network"),
                              Text(verbatim: line(unknown.count, .unknown)), tint: .attention)
                }
                DetailRow(Text("Not paid", tableName: "StellarDisperse", comment: "[tight] The result of a dispersal on Stellar: the label of the recipients whose transaction was never sent"),
                          Text(verbatim: line(notSent.count, .notSent)), tint: notSent.isEmpty ? .secondary : .attention)
            }
            .padding(Space.base)
            .cardBackground()
        }
    }

    private func line(_ count: Int, _ state: StellarDisperseResult.Batch.State) -> String {
        count == 0 ? "0" : "\(StellarDisperseText.recipients(count)) · \(amount(state))"
    }

    private var transactions: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(result.batches) { batch in
                HStack(alignment: .center, spacing: Space.close) {
                    Image(systemName: symbol(batch.state))
                        .foregroundStyle(tint(batch.state))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        if result.batches.count > 1 {
                            Text("Transaction \(batch.id) of \(result.batches.count)", tableName: "StellarDisperse", comment: "Disperse on Stellar: the heading of the recipients one transaction of a long dispersal pays. The values are its number and how many there are")
                                .font(.subheadline.weight(.semibold))
                        } else {
                            state(batch.state).font(.subheadline.weight(.semibold))
                        }
                        Text(verbatim: "\(StellarDisperseText.recipients(batch.recipients.count)) · \(StellarFormat.amount(batch.total, code: result.code, decimals: result.decimals))")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        if result.batches.count > 1 {
                            state(batch.state).font(.footnote).foregroundStyle(tint(batch.state))
                        }
                    }
                    Spacer(minLength: Space.tight)
                    if let hash = batch.hash, let page = StellarExplorer.transaction(hash, network: LiteGate.pinned.network) {
                        Link("View", destination: page).font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                    }
                }
                .padding(.horizontal, Space.base)
                .padding(.vertical, Space.close)
                .accessibilityElement(children: .combine)
                if batch.id != result.batches.last?.id { Divider().padding(.leading, Space.base) }
            }
        }
        .cardBackground()
    }

    private func symbol(_ state: StellarDisperseResult.Batch.State) -> String {
        switch state {
        case .paid: "checkmark.circle.fill"
        case .sent: "paperplane.circle.fill"
        case .unknown: "questionmark.circle.fill"
        case .notSent: "circle.dashed"
        }
    }

    private func tint(_ state: StellarDisperseResult.Batch.State) -> Color {
        switch state {
        case .paid: .positive
        case .sent, .unknown: .attention
        case .notSent: .secondary
        }
    }

    private func state(_ state: StellarDisperseResult.Batch.State) -> Text {
        switch state {
        case .paid: Text("Paid", tableName: "StellarDisperse", comment: "[tight] The result of a dispersal on Stellar: the label of the recipients a confirmed transaction paid")
        case .sent: Text("Sent, not confirmed", tableName: "StellarDisperse", comment: "[tight] The result of a dispersal on Stellar: the label of the recipients of a transaction that was sent but not seen confirmed")
        case .unknown: Text("Outcome unknown", tableName: "StellarDisperse", comment: "[tight] The result of a dispersal on Stellar: the label of the recipients of a transaction that was signed and handed over, with no answer back, so it may or may not be on the network")
        case .notSent: Text("Not paid", tableName: "StellarDisperse", comment: "[tight] The result of a dispersal on Stellar: the label of the recipients whose transaction was never sent")
        }
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: Space.tight) {
            if result.needsChecking {
                // Said only when it is true: a batch sent, or signed with no answer, may be paid already.
                if !notSent.isEmpty {
                    Text("Your list now holds only the recipients no transaction was signed for.", tableName: "StellarDisperse", comment: "The result of a dispersal on Stellar that stopped partway, with a transaction whose outcome isn't known: what Back to the list returns to")
                }
                Text("Some recipients may be paid already. Open their transaction with View and check it before you pay them again: they aren't in your list.", tableName: "StellarDisperse", comment: "The result of a dispersal on Stellar that stopped partway: a transaction was sent, or signed with no answer back, and its outcome isn't known yet. View is the button beside it, translated as in the app")
                    .foregroundStyle(Color.attention)
            } else {
                Text("Your list now holds only the recipients who weren't paid, so sending again pays no one twice.", tableName: "StellarDisperse", comment: "The result of a dispersal on Stellar that stopped partway: what Back to the list returns to")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.hair)
    }
}
#endif
