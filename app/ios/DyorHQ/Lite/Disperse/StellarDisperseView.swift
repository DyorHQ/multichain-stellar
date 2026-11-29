// Disperse, a full-screen cover over the tabs: pay many addresses in one confirmation (docs/DESIGN-stellar-native.md §3.5, §2.5). Internal
// builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI
import UniformTypeIdentifiers

/// Disperse: one token, a list of recipients and their amounts, one review. The list is built here (a row at a time,
/// a pasted or imported list, amounts typed or split equally), with everything that would stop it said before the
/// review: an address listed twice, an amount missing, more than the account can send, a recipient that can't receive
/// the token (`LiteStore.disperseCheck`). The review confirms the whole list once; the phone then signs only
/// transactions that pay exactly these addresses these amounts (`LiteStore.dispersePlan`). A long list goes in batches,
/// one transaction after another, and the result says who each one paid.
struct StellarDisperseView: View {
    @Environment(\.stellarSession) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss
    /// The list and the last run's result: the shell's, one per account (`StellarDisperseLists`), so closing the window
    /// keeps them.
    let model: StellarDisperseModel
    /// Shown over the tabs: a Close button, as Portfolio has.
    var closes = false
    @State private var draftAddress = ""
    @State private var draftAmount = ""
    @State private var draftProblem: String?
    @State private var pasting: StellarDispersePaste?
    @State private var splitting = false
    @State private var importing = false
    @State private var importProblem: String?
    @State private var confirmClear = false
    @State private var review: StellarDisperseReview?
    @State private var reading = false
    @State private var keyboardUp = false

    /// Whether this build signs for a Disperse contract: only for the one it pins.
    static var isAvailable: Bool { !LiteGate.pinned.contracts("disperse").isEmpty }

    private var store: LiteStore? { session?.store }
    private var canSign: Bool { session?.canSign ?? false }
    private var ranked: [StellarSendAsset] { store?.holdings.map(StellarSendAssets.ranked) ?? [] }
    private var choice: StellarSendAsset? { model.choice(in: ranked) }

    /// The account's XLM, recomputed from its parts.
    private var position: XLMReserve? {
        (store?.account?.xlm ?? store?.holdings?.xlm).flatMap { XLMReserve($0) }
    }

    /// What the account can send of the token: for XLM what its minimum balance leaves, else its balance.
    private var available: Int64? {
        guard let choice else { return nil }
        if choice.isXLM { return position?.spendable }
        return choice.units
    }

    private var issues: [DisperseList.Issue] {
        model.list.issues(available: available, checks: model.currentChecks, xlm: choice?.isXLM ?? false, own: session?.address, lost: lost)
    }

    private var canReview: Bool {
        guard canSign, let choice, choice.units > 0, model.checksCover else { return false }
        return model.list.canReview(available: available, checks: model.currentChecks, xlm: choice.isXLM, own: session?.address, lost: lost)
    }

    /// The addresses whatever is paid to is lost for good: the token's own contract (the one the plan is capped by) and
    /// the Disperse contract this build pins.
    private var lost: Set<String> {
        var out = Set(LiteGate.pinned.contracts("disperse"))
        if let token = choice?.spend.key(network: LiteGate.pinned.network)?.contract { out.insert(token) }
        return out
    }

    var body: some View {
        NavigationStack {
            Group {
                if !Self.isAvailable {
                    unavailable
                } else if let result = model.result, review == nil {
                    StellarDisperseResultView(result: result) {
                        withAnimation(Motion.spring(reduceMotion: reduceMotion)) { model.leaveResult() }
                    }
                    .transition(.opacity)
                } else {
                    editor.transition(.opacity)
                }
            }
            .navigationTitle(StellarDisperseText.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if closes {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { Haptics.tap(); dismiss() } label: { Image(systemName: "xmark").fontWeight(.semibold) }
                            .accessibilityLabel(Text("Close"))
                    }
                }
            }
        }
    }

    private var unavailable: some View {
        ContentUnavailableView {
            Label {
                Text("Disperse isn't on this network yet", tableName: "StellarDisperse", comment: "Disperse on Stellar, when this build has no Disperse contract to sign for on the network it uses")
            } icon: {
                Image(systemName: "arrow.triangle.branch")
            }
        } description: {
            Text("It opens here once its contract is live.", tableName: "StellarDisperse", comment: "Disperse on Stellar, under “Disperse isn't on this network yet”: the feature appears once its contract is deployed")
        }
    }

    // MARK: The list's screen

    private var editor: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.group) {
                if StellarChain.isTestnet { StellarNetworkLine().font(.footnote).foregroundStyle(.secondary) }
                tokenCard
                recipientsCard
                actions
                issuesCard
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, Space.close)
            .padding(.bottom, Space.wide)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color(.systemGroupedBackground))
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    Text("Clear", tableName: "StellarDisperse", comment: "[tight] Disperse on Stellar, a button: empties the list of recipients (after asking), or the box a list is pasted in")
                }
                .disabled(model.list.isEmpty)
            }
        }
        .keyboardDoneButton()
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardUp = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
        // The account's holdings (the token list and its balances) and its XLM position, read fresh.
        .task { await read() }
        .onChange(of: store?.holdings, initial: true) { _, holdings in model.reconcile(holdings) }
        .onChange(of: store?.config?.limits?.disperseMax, initial: true) { _, limit in
            model.adopt(limit: limit ?? DisperseList.maxRecipients, minimum: store?.config?.limits?.disperseMin)
        }
        .onChange(of: store?.config?.limits?.disperseMin) { _, minimum in model.adopt(limit: nil, minimum: minimum) }
        .task(id: model.checkKey) { await model.check(store: store) }
        .sheet(item: $pasting) { paste in
            StellarDispersePasteSheet(list: model.list, code: choice?.code, text: paste.text) { reviewed in
                let added = model.apply(reviewed)
                if added { Haptics.success() }
                return added
            }
        }
        .sheet(isPresented: $splitting) {
            if let choice {
                StellarDisperseSplitSheet(count: model.list.count, asset: choice, available: available,
                                          max: {
                                              // Each batch is its own transaction, with its own fee: Max keeps one back for every batch.
                                              let batches = StellarDisperseModel.transactions(count: model.list.count,
                                                                                              batch: store?.config?.limits?.disperseBatch)
                                              return store?.maxAmount(asset: choice.sendID, stepKind: "disperse", transactions: batches) ?? available ?? 0
                                          }) { total in
                    withAnimation(Motion.spring(reduceMotion: reduceMotion)) { model.split(total) }
                    Haptics.success()
                }
            }
        }
        .sheet(item: $review) { review in reviewSheet(review) }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.commaSeparatedText, .tabSeparatedText, .plainText]) { result in
            readImport(result)
        }
        .confirmationDialog(Text("Remove every recipient from the list?", tableName: "StellarDisperse", comment: "The Disperse screen on Stellar: the question asked before Clear empties the list"),
                            isPresented: $confirmClear, titleVisibility: .visible) {
            Button(role: .destructive) {
                withAnimation(Motion.spring(reduceMotion: reduceMotion)) { model.clear() }
            } label: {
                Text("Clear list", tableName: "StellarDisperse", comment: "The Disperse screen on Stellar: the button that confirms removing every recipient from the list")
            }
        }
        .alert(Text("That file couldn't be read", tableName: "StellarDisperse", comment: "The Disperse screen on Stellar: the title of the alert when an imported file can't be opened or isn't text"),
               isPresented: Binding(get: { importProblem != nil }, set: { if !$0 { importProblem = nil } })) {
            Button("Close") { importProblem = nil }
        } message: {
            Text(verbatim: importProblem ?? "")
        }
    }

    private func header(_ text: Text) -> some View {
        text.font(.headline).accessibilityAddTraits(.isHeader)
    }

    // MARK: The token

    private var tokenCard: some View {
        VStack(alignment: .leading, spacing: Space.close) {
            header(Text("Token", tableName: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar: the heading of the card where the token to send is chosen"))
            tokenRow
            if let choice, let available {
                Text("Available: \(StellarFormat.units(available, decimals: choice.decimals)) \(choice.code)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(Space.base)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
    }

    /// The token to send, as a row that opens the list of everything the account holds; while that list is read, a
    /// progress row; a read that failed says so with Retry, never as an empty account. As Send's.
    @ViewBuilder private var tokenRow: some View {
        let status = store?.status(.spot) ?? .unread
        if store?.holdings == nil {
            if status == .failed, !reading {
                VStack(alignment: .leading, spacing: Space.tight) {
                    InlineError(message: "Your balances couldn't be read. Check your connection and try again.")
                    Button("Retry", systemImage: "arrow.clockwise") { Task { await read() } }
                }
            } else {
                readingRow
            }
        } else if ranked.isEmpty {
            if reading {
                readingRow
            } else {
                Paragraph(LocalizedStringResource("This account holds nothing on Stellar yet, so there's nothing to send.", table: "StellarWallet", comment: "Send on Stellar, where the asset to send is chosen: the account holds no asset. Stellar is never translated"))
                    .foregroundStyle(.secondary)
            }
        } else {
            NavigationLink {
                StellarSendAssetPicker(assets: ranked, selected: choice?.id) { pick in model.pick(pick) }
            } label: {
                HStack(spacing: Space.tight) {
                    if let choice { StellarSendAssetRow(asset: choice) } else { Text("Choose a token").frame(maxWidth: .infinity, alignment: .leading) }
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                .frame(minHeight: 44)
            }
            .foregroundStyle(.primary)
            if let dropped = model.droppedChoice, choice == nil {
                Paragraph(LocalizedStringResource("Your account no longer holds the \(dropped) you picked. Choose another.", table: "StellarWallet", comment: "Send on Stellar: the asset the user had picked is no longer in the account (it was sent, or swapped). %@ is its code (USDC), never translated"))
                    .font(.footnote)
                    .foregroundStyle(Color.attention)
            }
        }
    }

    private var readingRow: some View {
        HStack(spacing: Space.tight) {
            ProgressView().controlSize(.small)
            Text("Reading your wallet…").foregroundStyle(.secondary)
        }
        .frame(minHeight: 44)
    }

    // MARK: Recipients and amounts

    private var recipientsCard: some View {
        let own = session?.address
        let checks = model.currentChecks
        let xlm = choice?.isXLM ?? false
        let flagged = Self.flagged(issues)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                header(Text("Recipients & amounts", tableName: "StellarDisperse", comment: "The Disperse screen on Stellar: the heading of the list of who is paid and how much"))
                Spacer(minLength: Space.tight)
                Text(verbatim: "\(model.list.count)/\(model.list.limit)")
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text("\(model.list.count) of \(model.list.limit) recipients", tableName: "StellarDisperse", comment: "VoiceOver, the Disperse screen on Stellar: how many recipients the list holds, of the most a dispersal takes (12 of 500)"))
            }
            .padding(.horizontal, Space.base)
            .padding(.top, Space.base)
            .padding(.bottom, Space.close)
            if model.list.isEmpty {
                Text("No one yet. Add an address below, or paste a list.", tableName: "StellarDisperse", comment: "The Disperse screen on Stellar: the list of recipients is empty")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Space.base)
                    .padding(.bottom, Space.close)
            }
            LazyVStack(spacing: 0) {
                ForEach(Array(model.list.recipients.enumerated()), id: \.element.id) { index, recipient in
                    let check = checks[recipient.address]
                    StellarDisperseRow(number: index + 1, recipient: recipient, code: choice?.code, decimals: model.list.decimals,
                                       flagged: flagged.contains(recipient.address),
                                       isOwn: recipient.address == own,
                                       createsAccount: xlm && check?.kind == "account" && check?.exists == false,
                                       rewrites: model.rewrites,
                                       onAmount: { model.setAmount(recipient.id, text: $0) },
                                       onRemove: { remove(recipient.id) })
                        .background(Color(.secondarySystemGroupedBackground))
                        .swipeToRemove(named: Text("Remove", tableName: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar: what swiping a recipient's row away does, also VoiceOver's name for it")) {
                            remove(recipient.id)
                        } revealed: {
                            removeBackdrop
                        }
                        .transition(.opacity)
                    Divider().padding(.leading, Space.base)
                }
            }
            addRow
        }
        .cardBackground()
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    /// What shows behind a row as it is swiped away.
    private var removeBackdrop: some View {
        HStack {
            Spacer()
            Label {
                Text("Remove", tableName: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar: what swiping a recipient's row away does, also VoiceOver's name for it")
            } icon: {
                Image(systemName: "trash.fill")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.trailing, Space.base)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.negative)
        .accessibilityHidden(true)
    }

    /// The addresses an issue that blocks the review names: their rows are marked.
    static func flagged(_ issues: [DisperseList.Issue]) -> Set<String> {
        var out = Set<String>()
        for issue in issues {
            switch issue {
            case .duplicate(let address, _), .noTrustline(let address), .noAccount(let address), .belowNewAccountMinimum(let address),
                 .noContract(let address), .lost(let address):
                out.insert(address)
            case .needsAmount, .totalTooLarge, .overBalance, .ownAddress, .contracts, .createsAccounts:
                break
            }
        }
        return out
    }

    /// A recipient being typed: its address (or a pasted one), its amount if it has one yet, and Add.
    private var addRow: some View {
        VStack(alignment: .leading, spacing: Space.close) {
            HStack(alignment: .center, spacing: Space.tight) {
                TextField("Address", text: $draftAddress, axis: .vertical)
                    .font(.subheadline.monospaced())
                    .lineLimit(1...3)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: draftAddress) { _, _ in draftProblem = nil }
                    .frame(minHeight: 44)
                Button {
                    pasteFromClipboard()
                } label: {
                    Image(systemName: "doc.on.clipboard").frame(width: 44, height: 44)
                }
                .accessibilityLabel(Text("Paste"))
            }
            HStack(spacing: Space.tight) {
                TextField("Amount", text: $draftAmount)
                    .keyboardType(.decimalPad)
                    .monospacedDigit()
                    .onChange(of: draftAmount) { _, _ in draftProblem = nil }
                    .frame(minHeight: 44)
                if let code = choice?.code { Text(verbatim: code).font(.subheadline).foregroundStyle(.secondary) }
                Button {
                    addDraft()
                } label: {
                    Label {
                        Text("Add", tableName: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar: the button that adds the address and amount typed to the list of recipients")
                    } icon: {
                        Image(systemName: "plus")
                    }
                    .fontWeight(.semibold)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .disabled(draftAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let draftProblem {
                Text(verbatim: draftProblem).font(.footnote).foregroundStyle(Color.attention)
            }
        }
        .padding(Space.base)
    }

    // MARK: Actions

    private var actions: some View {
        StellarFlow(spacing: Space.tight) {
            chip(Text("Paste list", tableName: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar, a button: opens a box to paste many recipients at once, one per line"), "doc.on.clipboard") {
                pasting = StellarDispersePaste(text: "")
            }
            chip(Text("Import", tableName: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar, a button: reads recipients from a CSV or text file"), "square.and.arrow.down") {
                importing = true
            }
            ShareLink(item: model.export, preview: SharePreview(model.export.name)) {
                chipLabel(Text("Export", tableName: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar, a button: shares or saves the list of recipients as a CSV file"), "square.and.arrow.up")
            }
            .buttonStyle(.plain)
            .disabled(model.list.isEmpty)
            chip(Text("Split equally", tableName: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar, a button: divides one total equally among the recipients"), "divide") {
                splitting = true
            }
            .disabled(model.list.isEmpty || choice == nil)
            chip(Text("Merge duplicates", tableName: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar, a button: turns every address listed more than once into one row with the amounts added up"), "arrow.triangle.merge") {
                withAnimation(Motion.spring(reduceMotion: reduceMotion)) { model.merge() }
                Haptics.success()
            }
            .disabled(model.list.duplicates.isEmpty)
        }
    }

    private func chip(_ title: Text, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            chipLabel(title, symbol)
        }
        .buttonStyle(.plain)
    }

    private func chipLabel(_ title: Text, _ symbol: String) -> some View {
        StellarDisperseChip(title: title, symbol: symbol)
    }

    // MARK: Issues

    @ViewBuilder private var issuesCard: some View {
        let issues = issues
        let blocking = issues.filter(\.blocks)
        let notes = issues.filter { !$0.blocks }
        let code = choice?.code ?? ""
        if !blocking.isEmpty {
            VStack(alignment: .leading, spacing: Space.close) {
                Label {
                    Text("\(blocking.count) issues to fix", tableName: "StellarDisperse", comment: "The Disperse screen on Stellar: the heading of the card that lists what stops the list from being reviewed. The value is how many")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.headline)
                .foregroundStyle(Color.attention)
                .accessibilityAddTraits(.isHeader)
                ForEach(Array(blocking.prefix(Self.issuesShown).enumerated()), id: \.offset) { _, issue in
                    HStack(alignment: .firstTextBaseline, spacing: Space.tight) {
                        Text(verbatim: StellarDisperseText.describe(issue, code: code, decimals: model.list.decimals))
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if case .duplicate(let address, _) = issue {
                            Button {
                                withAnimation(Motion.spring(reduceMotion: reduceMotion)) { model.merge(only: address) }
                                Haptics.success()
                            } label: {
                                Text("Merge", tableName: "StellarDisperse", comment: "[tight] Disperse on Stellar, a button beside an address listed more than once: makes it one row with the amounts added up")
                            }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                        }
                    }
                }
                if blocking.count > Self.issuesShown {
                    Text("And \(blocking.count - Self.issuesShown) more.", tableName: "StellarDisperse", comment: "The Disperse screen on Stellar, at the end of the issues listed: how many more there are than the card shows")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(Space.base)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardBackground()
            .entering(from: .bottom, reduceMotion: reduceMotion)
        }
        if !notes.isEmpty || model.checking == .checking || model.checking == .failed {
            VStack(alignment: .leading, spacing: Space.tight) {
                switch model.checking {
                case .checking:
                    HStack(spacing: Space.tight) {
                        ProgressView().controlSize(.small)
                        Text("Checking that everyone can receive it…", tableName: "StellarDisperse", comment: "The Disperse screen on Stellar: the server is being asked whether each recipient exists and has enabled the token")
                    }
                case .failed:
                    Text("Couldn't check whether everyone can receive it.", tableName: "StellarDisperse", comment: "The Disperse screen on Stellar: the check of the recipients (that each exists and has enabled the token) couldn't be made. Review stays off until it can")
                        .foregroundStyle(Color.attention)
                    Button("Retry", systemImage: "arrow.clockwise") { Task { await model.check(store: store) } }
                case .idle, .checked:
                    EmptyView()
                }
                ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                    Text(verbatim: StellarDisperseText.describe(note, code: code, decimals: model.list.decimals))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, Space.hair)
        }
    }

    /// How many issues the card lists before it counts the rest.
    static let issuesShown = 6

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: Space.close) {
            if let removed = model.removed {
                undoBanner(removed.recipient)
            }
            if keyboardUp {
                // Typing: the figures on one line, so the list keeps the room.
                HStack {
                    Text(verbatim: totalText).fontWeight(.semibold)
                    Spacer()
                    Text(verbatim: StellarDisperseText.recipients(model.list.count)).foregroundStyle(.secondary)
                }
                .font(.footnote)
                .monospacedDigit()
            } else {
                stats
                if !canSign {
                    Paragraph(SessionError.readOnly.localizedDescription)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                } else {
                    PrimaryButton(title: "Review", isDisabled: !canReview) {
                        startReview()
                    }
                    // A dispersal pays at least `minimum` (the server's `disperseMin`): Review waits until the list does.
                    // One recipient, as a run that stopped can leave, is paid with Send.
                    if model.list.count < model.list.minimum, model.list.minimum > 1 {
                        Group {
                            if model.list.count == 1, model.list.minimum == 2 {
                                Text("Add another recipient, or pay this one with Send", tableName: "StellarDisperse", comment: "The Disperse screen on Stellar, under Review while the list has one recipient: a dispersal pays at least two, so one is paid with Send, the app's own action of that name")
                            } else {
                                Text("Add at least \(model.list.minimum) recipients", tableName: "StellarDisperse", comment: "The Disperse screen on Stellar, under Review while the list has fewer recipients than a dispersal pays. The value is that least number (2)")
                            }
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    }
                }
            }
        }
        .padding(.horizontal, Space.gutter)
        .padding(.vertical, Space.close)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .animation(Motion.spring(reduceMotion: reduceMotion), value: model.removed?.recipient.id)
    }

    private var totalText: String {
        guard let total = model.list.total else { return "—" }
        return StellarFormat.amount(total, code: choice?.code ?? "", decimals: model.list.decimals).trimmingCharacters(in: .whitespaces)
    }

    /// What the account holds of the token once the list is sent; a dash while that can't be said, or would be under 0.
    private var afterText: (text: String, short: Bool) {
        guard let choice, let left = model.list.balanceAfter(choice.units) else { return ("—", false) }
        guard left >= 0 else { return ("—", true) }
        return (StellarFormat.units(left, decimals: choice.decimals), false)
    }

    @ViewBuilder private var stats: some View {
        let after = afterText
        let total = Text("Total to send", tableName: "StellarDisperse", comment: "[tight] The Disperse screen's footer on Stellar: the label over the sum of every recipient's amount")
        let recipients = Text("Recipients", tableName: "StellarDisperse", comment: "[tight] Disperse on Stellar: the label of the number of recipients, in the screen's footer and in the review")
        let balance = Text("Balance after", tableName: "StellarDisperse", comment: "[tight] The Disperse screen's footer on Stellar: the label over what the account will hold of the token once the list is sent")
        if typeSize.isAccessibilitySize {
            VStack(spacing: Space.hair) {
                DetailRow(total, Text(verbatim: totalText))
                DetailRow(recipients, Text(verbatim: "\(model.list.count)"))
                DetailRow(balance, Text(verbatim: after.text), tint: after.short ? .attention : .primary)
            }
        } else {
            HStack(alignment: .top, spacing: Space.close) {
                stat(total, totalText, alignment: .leading)
                stat(recipients, "\(model.list.count)", alignment: .center)
                stat(balance, after.text, alignment: .trailing, tint: after.short ? Color.attention : .primary)
            }
        }
    }

    private func stat(_ label: Text, _ value: String, alignment: HorizontalAlignment, tint: Color = .primary) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            label.font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            Text(verbatim: value)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .contentTransition(.numericText())
        }
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
        .accessibilityElement(children: .combine)
    }

    /// What a removed row leaves, for a moment: who it was, and Undo. It comes up from the bottom and goes back down,
    /// by a swipe or on its own.
    private func undoBanner(_ recipient: DisperseList.Recipient) -> some View {
        HStack(spacing: Space.close) {
            Text("Removed \(recipient.address.stellarShort)", tableName: "StellarDisperse", comment: "The Disperse screen on Stellar, a banner after a recipient was removed from the list. The value is its short Stellar address (GBQ4…7ZKD)")
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                Haptics.tap()
                withAnimation(Motion.spring(reduceMotion: reduceMotion)) { model.undoRemove() }
            } label: {
                Text("Undo", tableName: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar, a button on the banner shown after a recipient was removed: puts it back where it was")
                    .fontWeight(.semibold)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, Space.base)
        .frame(minHeight: 44)
        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .swipeDownToDismiss(named: Text("Dismiss", tableName: "StellarDisperse", comment: "[tight] VoiceOver, the Disperse screen on Stellar: the action that puts away the banner shown after a recipient was removed")) {
            model.forgetRemoved()
        }
        .entering(from: .bottom, reduceMotion: reduceMotion)
        .id(recipient.id)
        .task(id: recipient.id) {
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.spring(reduceMotion: reduceMotion)) { model.forgetRemoved() }
        }
    }

    // MARK: What the buttons do

    private func read() async {
        guard let store else { return }
        reading = true
        async let holdings: Void = store.refreshHoldings()
        async let account: Void = store.refreshAccount()
        _ = await (holdings, account)
        reading = false
    }

    private func remove(_ id: Int) {
        Haptics.tap()
        withAnimation(Motion.spring(reduceMotion: reduceMotion)) { model.remove(id) }
    }

    private func addDraft() {
        if let problem = model.add(address: draftAddress, amount: draftAmount) {
            draftProblem = StellarDisperseText.describe(problem)
            Haptics.warning()
            return
        }
        Haptics.tap()
        draftAddress = ""
        draftAmount = ""
        draftProblem = nil
    }

    /// The clipboard, pasted: one address goes in the field; anything longer (a line with an amount, several lines)
    /// opens Paste list with it, where each line is checked.
    private func pasteFromClipboard() {
        guard let pasted = UIPasteboard.general.string else { return }
        let cleaned = Address.cleanedInput(pasted).text
        if case .success(let address) = DisperseList.address(cleaned) {
            draftAddress = address
            draftProblem = nil
        } else if cleaned.contains(where: { $0.isNewline || $0 == "," || $0 == ";" || $0 == "\t" || $0 == " " }) {
            pasting = StellarDispersePaste(text: pasted)
        } else {
            draftAddress = cleaned
        }
    }

    private func readImport(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), data.count <= Self.largestImport,
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
            importProblem = liteTr(LocalizedStringResource("Choose a CSV or text file with one recipient per line.", table: "StellarDisperse", comment: "The Disperse screen on Stellar: the message of the alert when an imported file can't be opened, isn't text, or is too large"))
            return
        }
        pasting = StellarDispersePaste(text: text)
    }

    /// The largest file Import reads: far more than the most recipients a dispersal takes.
    static let largestImport = 1_000_000

    private func startReview() {
        guard canReview, let choice else { return }
        dismissKeyboard()
        let checks = model.currentChecks
        var seen = Set<String>()
        let unique = model.list.recipients.filter { seen.insert($0.address).inserted }
        let created = choice.isXLM ? unique.filter { checks[$0.address]?.kind == "account" && checks[$0.address]?.exists == false }.count : 0
        review = StellarDisperseReview(asset: choice, list: model.list,
                                       batchSize: store?.config?.limits?.disperseBatch ?? DisperseList.batchSize,
                                       contracts: unique.filter(\.isContract).count, created: created)
    }

    // MARK: Review

    /// The review: the plan the server builds, bound on the phone to this list (who is paid, how much, in this order).
    /// These rows say what the plan's own can't: how many it pays and in how many transactions, with a way to read every
    /// address whole.
    private func reviewSheet(_ review: StellarDisperseReview) -> some View {
        let store = store
        let batches = review.list.batches(of: review.batchSize)
        return StellarConfirmationSheet(
            title: LocalizedStringResource("Disperse \(review.asset.code)", table: "StellarDisperse", comment: "The title of the review of a dispersal on Stellar. The value is the token's code (USDC), never translated"),
            confirmTitle: "Send",
            build: {
                guard let store else { throw LiteAPIError.notSignedIn }
                return try await store.dispersePlan(asset: review.asset.sendID, list: review.list, spending: review.asset.spend)
            },
            onDone: {},
            onEnded: { action, progress in model.ended(review, action: action, progress: progress) }
        ) {
            DetailRow(Text("Recipients", tableName: "StellarDisperse", comment: "[tight] Disperse on Stellar: the label of the number of recipients, in the screen's footer and in the review"),
                      Text(verbatim: "\(review.list.count)"))
            if batches.count > 1 {
                DetailRow(Text("Transactions", tableName: "StellarDisperse", comment: "[tight] The review of a dispersal on Stellar: the label of how many transactions the list is sent in"),
                          Text(verbatim: "\(batches.count)"))
            }
            NavigationLink {
                StellarDisperseRecipientsPage(asset: review.asset, list: review.list, batches: batches)
            } label: {
                Text("Read every address and amount", tableName: "StellarDisperse", comment: "The review of a dispersal on Stellar: a row that opens the whole list of recipients, each address in full")
            }
            if review.contracts > 0 {
                DetailRow(Text("Contracts, not wallets", tableName: "StellarDisperse", comment: "[tight] The review of a dispersal on Stellar: the label of how many recipients are contract addresses"),
                          Text(verbatim: "\(review.contracts)"), tint: .attention)
            }
            if review.created > 0 {
                DetailRow(Text("Accounts this creates", tableName: "StellarDisperse", comment: "[tight] The review of a dispersal of XLM on Stellar: the label of how many recipients' accounts don't exist yet and are created by it"),
                          Text(verbatim: "\(review.created)"))
            }
            // In full, like Send's: a look-alike can share a short form.
            if let issuer = review.asset.issuer {
                StellarIssuerRow(issuer: issuer)
            } else if !review.asset.isXLM {
                DetailRow("Token contract", review.asset.contract, spellsOut: true)
            }
            if review.asset.looksAlike {
                DetailRow(Text("Token"), Text("Not the real \(review.asset.imitated ?? review.asset.code)", tableName: "StellarCommon", comment: "[tight] A warning badge on a Stellar look-alike token: the value is the code it imitates (USDC), never translated"), tint: .attention)
            } else if review.asset.unverified {
                DetailRow("Token", "Unverified", tint: .attention)
            }
            if batches.count > 1 {
                Text("Sent as \(batches.count) transactions, one after another. If one fails, the ones after it aren't sent, and you'll see who was paid.", tableName: "StellarDisperse", comment: "The review of a dispersal on Stellar that is too long for one transaction. The value is the number of transactions (2 or more)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Text to open Paste list with: nothing, the clipboard's, or a file's.
struct StellarDispersePaste: Identifiable {
    let id = UUID()
    let text: String
}

// MARK: - A recipient's row

/// One recipient: its number, its short address (marked when something about it stops the review), what it is (a
/// contract, an account the XLM creates, the user's own), the address whole in groups of four, its amount in a field,
/// and Remove. VoiceOver reads the address whole, character by character.
struct StellarDisperseRow: View {
    let number: Int
    let recipient: DisperseList.Recipient
    let code: String?
    let decimals: Int
    let flagged: Bool
    let isOwn: Bool
    let createsAccount: Bool
    /// Changes when amounts were written from outside the fields (`StellarDisperseModel.rewrites`).
    let rewrites: Int
    let onAmount: (String) -> Void
    let onRemove: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var text = ""
    @FocusState private var focused: Bool

    /// Whether the field holds something that isn't an amount.
    private var unreadable: Bool {
        let typed = text.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return false }
        if case .failure = DisperseList.amount(typed, decimals: decimals) { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.tight) {
            if typeSize.isAccessibilitySize {
                identity
                HStack(spacing: Space.tight) {
                    amountField
                    removeButton
                }
            } else {
                HStack(alignment: .center, spacing: Space.tight) {
                    identity
                    Spacer(minLength: Space.tight)
                    amountField
                    removeButton
                }
            }
            tags
            Text(verbatim: recipient.address.stellarGrouped)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Space.base)
        .padding(.vertical, Space.close)
        .onAppear { text = written }
        .onChange(of: rewrites) { _, _ in text = written }
        .onChange(of: decimals) { _, _ in text = written }
        .onChange(of: text) { _, typed in
            guard typed != written else { return }
            onAmount(typed)
        }
    }

    /// The amount as the list holds it, as a field writes it; nothing for one still to enter.
    private var written: String {
        recipient.amount > 0 ? DisperseList.plain(recipient.amount, decimals: decimals) : ""
    }

    private var identity: some View {
        HStack(spacing: 6) {
            Text(verbatim: "\(number)")
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            // Its place is kept in every row, so the amount fields line up down the list.
            Image(systemName: "exclamationmark.circle.fill").font(.footnote).foregroundStyle(Color.attention).opacity(flagged ? 1 : 0)
            Text(verbatim: recipient.address.stellarShort)
                .font(.subheadline.weight(.semibold).monospaced())
                .lineLimit(1)
                .fixedSize()
        }
        .layoutPriority(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Recipient \(number)", tableName: "StellarDisperse", comment: "VoiceOver, the Disperse screen on Stellar: a recipient's row, by its number in the list. Its address is read out after it"))
        .accessibilityValue(Text(verbatim: recipient.address))
        .speechSpellsOutCharacters()
    }

    /// What the recipient is, when it is worth a word: the user's own address, a contract, or an account the XLM creates.
    @ViewBuilder private var tags: some View {
        if isOwn {
            tag(Text("You", tableName: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar, a tag on a recipient's row: this address is the user's own"))
        } else if recipient.isContract {
            tag(Text("Contract", tableName: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar, a tag on a recipient's row: this address is a contract (C…), not a wallet"))
        } else if createsAccount {
            tag(Text("New account", tableName: "StellarDisperse", comment: "[tight] The Disperse screen on Stellar, a tag on a recipient's row: this account doesn't exist yet, and the XLM sent creates it"))
        }
    }

    private func tag(_ text: Text) -> some View {
        text.font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color(.tertiarySystemFill), in: Capsule())
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private var amountField: some View {
        HStack(spacing: 6) {
            TextField(text: $text, prompt: Text(verbatim: "0")) {
                Text("Amount for recipient \(number)", tableName: "StellarDisperse", comment: "VoiceOver, the Disperse screen on Stellar: the amount field of a recipient's row, by its number in the list")
            }
            .keyboardType(.decimalPad)
            .multilineTextAlignment(.trailing)
            .font(.body.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(unreadable ? Color.attention : .primary)
            .focused($focused)
            .frame(minWidth: 48, maxWidth: typeSize.isAccessibilitySize ? .infinity : 110)
            if let code {
                Text(verbatim: code).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.horizontal, Space.close)
        .frame(minHeight: 44)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            if focused { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.brand, lineWidth: 1.5) }
        }
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
    }

    private var removeButton: some View {
        Button(action: onRemove) {
            Image(systemName: "xmark.circle.fill")
                .font(.title3)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
                .frame(width: 36, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Remove recipient \(number)", tableName: "StellarDisperse", comment: "VoiceOver, the Disperse screen on Stellar: the button that removes a recipient's row, by its number in the list"))
    }
}

/// One of the list's actions, as a capsule: its symbol and its name.
struct StellarDisperseChip: View {
    let title: Text
    let symbol: String
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.footnote.weight(.semibold))
            title.font(.subheadline.weight(.medium)).lineLimit(1)
        }
        .padding(.horizontal, Space.close)
        .frame(minHeight: 44)
        .background(Color(.secondarySystemGroupedBackground), in: Capsule())
        .foregroundStyle(.primary)
        .opacity(isEnabled ? 1 : 0.4)
        .contentShape(Capsule())
    }
}

/// Lays its views out in rows, starting a new one when the next doesn't fit: the actions, at any text size.
struct StellarFlow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(in: proposal.width ?? .infinity, subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(in: bounds.width, subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
                subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func rows(in width: CGFloat, _ subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil))
            let needed = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            if !row.indices.isEmpty, needed > width {
                rows.append(row)
                row = Row()
            }
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}

// MARK: - The review's list

/// Every recipient of a dispersal about to be confirmed, each address whole, by the transaction that pays it.
struct StellarDisperseRecipientsPage: View {
    let asset: StellarSendAsset
    let list: DisperseList
    let batches: [[DisperseList.Recipient]]

    var body: some View {
        List {
            ForEach(Array(batches.enumerated()), id: \.offset) { index, batch in
                Section {
                    ForEach(batch) { recipient in
                        VStack(alignment: .leading, spacing: Space.hair) {
                            // In fours, as the rows show it: a long address set whole is broken with hyphens it doesn't have.
                            Text(verbatim: recipient.address.stellarGrouped)
                                .font(.footnote.monospaced())
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel(Text(verbatim: recipient.address))
                                .speechSpellsOutCharacters()
                            // Exact, never rounded: this is what each recipient is paid.
                            Text(verbatim: StellarDisperseText.exact(recipient.amount, code: asset.code, decimals: list.decimals))
                                .font(.subheadline.weight(.semibold))
                                .monospacedDigit()
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    if batches.count > 1 {
                        Text("Transaction \(index + 1) of \(batches.count)", tableName: "StellarDisperse", comment: "Disperse on Stellar: the heading of the recipients one transaction of a long dispersal pays. The values are its number and how many there are")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(StellarDisperseText.recipients(list.count))
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
