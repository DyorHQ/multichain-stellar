// Stellar copy of ios/DyorHQ/Profile/ProfileView.swift SendSheet (42cd8c7 sha256:b67d3a77b569)
// Stellar copy of ios/DyorHQ/Profile/ProfileView.swift SendAssetPicker (42cd8c7 sha256:5c80694776f7)
// Stellar copy of ios/DyorHQ/Profile/ProfileView.swift SendAssetRow (42cd8c7 sha256:5700d390e70e)
// Withdraw on Stellar (docs/DESIGN-stellar-parity.md §8.8.2, §5.2; decision 7). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import BigInt
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

// MARK: - The form's rules

/// One asset the account can send, as the picker lists it: a classic asset (XLM, USDC, any other trustline) from the
/// account's holdings, or a DyorHQ launch's coin.
struct StellarSendAsset: Identifiable, Equatable {
    /// The registry's id ("XLM", "USDC"), another classic asset's "CODE:ISSUER", or a coin's contract.
    let id: String
    let code: String
    let name: String
    /// The asset's contract: a classic asset's Stellar Asset Contract, or the coin itself.
    let contract: String
    /// "native" or "CODE:ISSUER" for a classic asset; nil for a coin.
    let classic: String?
    let decimals: Int
    let units: Int64
    let valueUsd: Double?
    /// A launch's art (DyorHQ's media only, `StellarImages`).
    let image: String?
    /// What its row says about where it came from (`StellarTokenBadge`); nil for XLM and the listed assets.
    let badge: StellarTokenBadge.Kind?
    /// One of the registry's assets, which a send names by its id.
    let isRegistry: Bool

    var isXLM: Bool { classic == "native" }
    /// A classic asset goes as a payment to a G… address; a coin, or anything to a C… address, through the token's transfer.
    var isClassic: Bool { classic != nil }
    /// What a send names it by: the registry's id, else its contract, which the server resolves and which the spend the
    /// user confirms is keyed by.
    var sendID: String { isRegistry ? id : contract }
    /// An asset DyorHQ doesn't list.
    var unverified: Bool { badge == .unverified }
    /// Its code reads as a listed asset's without being it.
    var looksAlike: Bool { imitated != nil }
    /// The listed code a look-alike reads as ("U5DC" reads as "USDC"), which its warning names; nil for any other asset.
    var imitated: String? {
        if case .imitation(let code) = badge { return code }
        return nil
    }
    /// Its code shows as what it is (`SymbolSafety`): no hidden character, no letter drawn like another.
    var plainCode: Bool { SymbolSafety.isDisplaySafe(code) }
    /// The amount held, in whole units.
    var amount: Double { Double(units) / pow(10, Double(decimals)) }
    /// The issuing account of a classic asset other than XLM.
    var issuer: StellarAccountID? { StellarDeposit.issuer(classic) }
    /// A row that could pass for another asset also shows who issued it, or its contract.
    var showsOrigin: Bool { unverified || looksAlike || !plainCode }

    /// The asset as the review shows it, which the plan's cap is keyed by (`LiteSpendAsset`): a classic asset by its
    /// classic form, whose code and issuer the review shows; any other token by the contract it shows in full.
    var spend: LiteSpendAsset {
        classic.map { .classic($0) } ?? .token(contract: contract, code: code, decimals: decimals)
    }
}

/// The Send list as Monad's (`WalletHoldings`): every asset the account holds, highest dollar value first.
enum StellarSendAssets {
    /// Everything `holdings` holds a balance of: the enabled classic assets, then the launches' coins, ranked (`precedes`).
    static func ranked(_ holdings: StellarHoldings) -> [StellarSendAsset] {
        let spot = holdings.spot.filter { $0.enabled && $0.units > 0 }.map { row in
            // A classic asset's code is its own and it has 7 decimals, whatever the read says: the amount typed is read,
            // shown and signed in the asset the review names (`LiteSpendAsset`).
            StellarSendAsset(id: row.id, code: row.classic.map(LiteSpendAsset.code(ofClassic:)) ?? row.code, name: row.name ?? row.code,
                             contract: row.contract, classic: row.classic,
                             decimals: row.classic == nil ? row.decimals : LiteSpendAsset.classicDecimals, units: row.units, valueUsd: row.valueUsd,
                             image: nil,
                             badge: StellarTokenBadge.kind(badges: row.badges, verified: row.verified, code: row.code),
                             isRegistry: row.kind == "registry")
        }
        let coins = holdings.launch.compactMap { row -> StellarSendAsset? in
            guard let units = Int64(row.balance), units > 0 else { return nil }
            return StellarSendAsset(id: row.token, code: row.symbol, name: row.name, contract: row.token, classic: nil,
                                    decimals: StellarFormat.decimals, units: units, valueUsd: row.valueUsd, image: row.image,
                                    // A look-alike someone sent the account keeps the server's warning, as Search and Swap show it.
                                    badge: row.lookAlike == true ? .imitation(row.imitates ?? row.symbol) : .launch, isRegistry: false)
        }
        var seen = Set<String>()
        return (spot + coins).filter { seen.insert($0.id).inserted }.sorted(by: precedes)
    }

    /// The Send list's order (`WalletHoldings.precedes`):
    /// 1. dollar value, highest first; every asset with no price comes after every priced one, never ranked as $0;
    /// 2. then the listed assets before Unverified ones;
    /// 3. then the larger amount held (whole units);
    /// 4. then code A–Z, ignoring case, then contract, so the order never depends on the order of the reads.
    static func precedes(_ a: StellarSendAsset, _ b: StellarSendAsset) -> Bool {
        switch (a.valueUsd, b.valueUsd) {
        case let (x?, y?) where x != y: return x > y
        case (.some, nil): return true
        case (nil, .some): return false
        default: break
        }
        if a.unverified != b.unverified { return !a.unverified }
        if a.amount != b.amount { return a.amount > b.amount }
        switch a.code.compare(b.code, options: .caseInsensitive) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return a.contract < b.contract
        }
    }

    /// The asset a send starts on: `preferred` (an id, a contract or a classic "CODE:ISSUER") when the account holds it;
    /// else the highest-ranked priced one that is listed, isn't a look-alike and has a plain code. Never an Unverified or
    /// look-alike asset unasked: when every asset held is one, or nothing is, there is none and the user picks.
    static func initial(preferred: String?, in ranked: [StellarSendAsset]) -> StellarSendAsset? {
        if let preferred, let held = ranked.first(where: { $0.id == preferred || $0.contract == preferred || $0.classic == preferred }) {
            return held
        }
        return ranked.first { ($0.valueUsd ?? 0) > 0 && !$0.unverified && !$0.looksAlike && $0.plainCode }
    }

    /// The assets a search matches, in list order: a pasted address matches that contract or that issuer only; other text
    /// matches the code or the name.
    static func matching(_ assets: [StellarSendAsset], query: String) -> [StellarSendAsset] {
        let text = Address.cleanedInput(query).text
        guard !text.isEmpty else { return assets }
        if let address = StellarAccountID(text) {
            return assets.filter { $0.contract == address.checksummed || $0.issuer == address }
        }
        return assets.filter { $0.code.localizedCaseInsensitiveContains(text) || $0.name.localizedCaseInsensitiveContains(text) }
    }
}

/// What the To field holds, after `Address.cleanedInput`.
enum StellarRecipientInput: Equatable {
    case empty
    /// A G… account or C… contract whose checksum holds.
    case address(StellarAccountID)
    /// A muxed M… address, which DyorHQ doesn't send to: the G… address and the memo instead.
    case muxed
    /// An S… secret key, which must never be pasted anywhere.
    case secretKey
    case invalid

    init(_ text: String) {
        let upper = text.uppercased()
        if text.isEmpty {
            self = .empty
        } else if let address = StellarAccountID(text) {
            self = .address(address)
        } else if upper.hasPrefix("M"), upper.count == 69 {
            self = .muxed
        } else if upper.hasPrefix("S"), upper.count == 56 {
            self = .secretKey
        } else {
            self = .invalid
        }
    }

    var address: StellarAccountID? {
        if case .address(let address) = self { return address }
        return nil
    }
}

/// The memo the user typed, as the send binds it (`LiteStore.sendPlan`'s `memoType`): an ID for a number that fits 64
/// bits, a hash for 32 bytes in hex or base64, text otherwise.
struct StellarMemoInput: Equatable {
    enum Kind: String { case text, id, hash }

    let value: String
    let kind: Kind

    /// Nil for no memo: an empty field, or blanks only.
    init?(_ typed: String) {
        let value = Address.cleanedInput(typed).text
        guard !value.isEmpty else { return nil }
        self.value = value
        if value.count <= 20, value.allSatisfy({ $0.isASCII && $0.isNumber }), UInt64(value) != nil {
            kind = .id
        } else if value.count == 64, value.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
            kind = .hash
        } else if value.count == 44, Data(base64Encoded: value)?.count == 32 {
            kind = .hash
        } else {
            kind = .text
        }
    }

    /// A text memo holds at most 28 bytes.
    var tooLong: Bool { kind == .text && value.utf8.count > 28 }
}

/// What stands in the way of a send, in words the user can act on.
enum StellarSendProblem: Equatable {
    case notAnAddress
    case muxed
    case secretKey
    /// The account doesn't exist, and only XLM creates it.
    case missingAccount(code: String)
    /// The account hasn't enabled the asset (no trustline).
    case noTrustline(code: String)
    /// No contract exists at that C… address.
    case noContract
    /// XLM to an account that doesn't exist yet: under the 1 XLM that creates it.
    case belowNewAccountMinimum
    /// A memo goes only with a classic payment to a G… address.
    case memoNotSent
    case memoTooLong
    /// More than the account can send: its balance, or for XLM what its minimum balance leaves.
    case moreThanAvailable(units: Int64, code: String, decimals: Int)

    var text: String {
        switch self {
        case .notAnAddress:
            return liteTr(LocalizedStringResource("That isn't a Stellar address.", table: "StellarWallet", comment: "Send on Stellar, under the To field: what was typed or pasted isn't a Stellar account (G…) or contract (C…) address. Stellar is never translated"))
        case .muxed:
            return LiteErrorText.describe(LiteAPIError.server(status: 400, code: "muxed_unsupported", message: "", detail: nil))
        case .secretKey:
            return liteTr(LocalizedStringResource("That's a secret key, not an address. Never paste it anywhere, and never share it.", table: "StellarWallet", comment: "Send on Stellar, under the To field: what was pasted is a Stellar secret key (S…), which controls an account and must never be shared"))
        case .missingAccount(let code):
            return LiteErrorText.describe(LiteAPIError.server(status: 409, code: "recipient_missing", message: "", detail: ["assetCode": code]))
        case .noTrustline(let code):
            return LiteErrorText.describe(LiteAPIError.server(status: 409, code: "recipient_no_trust", message: "", detail: ["assetCode": code]))
        case .noContract:
            return liteTr(LocalizedStringResource("No contract exists at this address, so nothing sent there could come back.", table: "StellarWallet", comment: "Send on Stellar, under the To field: the C… address the user entered has no contract deployed"))
        case .belowNewAccountMinimum:
            return liteTr(LocalizedStringResource("Send at least 1 XLM: that's what creates this account.", table: "StellarWallet", comment: "Send on Stellar, under the amount: the recipient account doesn't exist yet, and an XLM payment of at least 1 XLM creates it. XLM is never translated"))
        case .memoNotSent:
            return liteTr(LocalizedStringResource("A memo goes only with XLM or another Stellar asset sent to a G… address. Clear it to send this.", table: "StellarWallet", comment: "Send on Stellar, under the memo: a memo can't go with a send to a contract (C…) or with a launch's coin. XLM and Stellar are never translated"))
        case .memoTooLong:
            return liteTr(LocalizedStringResource("A text memo holds at most 28 bytes.", table: "StellarWallet", comment: "Send on Stellar, under the memo: the text typed is too long for a Stellar memo"))
        case let .moreThanAvailable(units, code, decimals):
            return tr("More than your \(StellarFormat.units(units, decimals: decimals)) \(code).")
        }
    }
}

/// A send's form, read as the user filled it in: the problems it says and whether it can be reviewed.
struct StellarSendForm {
    var to: StellarRecipientInput
    var asset: StellarSendAsset?
    /// The amount typed, in the asset's base units; nil while empty or unreadable.
    var amount: Int64?
    var memo: StellarMemoInput?
    /// The recipient check's answer, for `to` and `asset` (`LiteStore.recipient`); nil until it answers.
    var recipient: StellarRecipient?
    /// What the account can send of `asset`: its balance, or for XLM what its minimum balance leaves.
    var available: Int64?

    /// What is wrong with the address, under To; nil while it is empty, or fine.
    var addressProblem: StellarSendProblem? {
        switch to {
        case .empty, .address: break
        case .muxed: return .muxed
        case .secretKey: return .secretKey
        case .invalid: return .notAnAddress
        }
        guard let recipient, let asset else { return nil }
        if recipient.kind == "contract" {
            return recipient.exists ? nil : .noContract
        }
        if !recipient.exists { return asset.isXLM ? nil : .missingAccount(code: asset.code) }
        if recipient.trusts == false { return .noTrustline(code: asset.code) }
        return nil
    }

    /// What is wrong with the memo; nil without one.
    var memoProblem: StellarSendProblem? {
        guard let memo else { return nil }
        if to.address?.kind == .contract || asset.map({ !$0.isClassic }) == true { return .memoNotSent }
        return memo.tooLong ? .memoTooLong : nil
    }

    /// What is wrong with the amount, under it; nil while it is empty, or fine.
    var amountProblem: StellarSendProblem? {
        guard let amount, amount > 0, let asset else { return nil }
        if let available, amount > available {
            return .moreThanAvailable(units: available, code: asset.code, decimals: asset.decimals)
        }
        if createsAccount, amount < Self.newAccountMinimum { return .belowNewAccountMinimum }
        return nil
    }

    /// XLM to a G… account that doesn't exist yet: the payment creates it.
    var createsAccount: Bool { recipient?.kind == "account" && recipient?.exists == false && asset?.isXLM == true }

    /// A contract recipient: the user acknowledges it before Review.
    var isContract: Bool { recipient?.kind == "contract" && recipient?.exists == true }

    /// The step kind a send of `asset` to `to` is priced as, for Max: a classic payment to a G… address, else the token's
    /// transfer.
    var stepKind: String { asset?.isClassic == true && to.address?.kind != .contract ? "payment" : "payment_token" }

    /// 1 XLM, in stroops: what an account that doesn't exist yet needs to be created.
    static let newAccountMinimum: Int64 = 10_000_000
}

// MARK: - Send

/// Send XLM, another Stellar asset or a DyorHQ coin to another Stellar address, as Monad's Send: the address (pasted
/// without hidden characters, checked: a G… account or a C… contract, never an M… or a secret key), an optional memo, the
/// asset from a ranked list and the amount, with Max. Before Review the recipient is checked (`LiteStore.recipient`): an
/// account that doesn't exist yet takes XLM only, and at least 1 XLM creates it; an account that hasn't enabled the asset
/// can't receive it; a contract needs "Send to this contract anyway". The review binds the address and memo typed here
/// (`LiteStore.sendPlan`: the phone refuses to sign anything that pays another or carries another memo) and shows the
/// whole address. Nothing here offers cash (decision 7).
struct StellarSendSheet: View {
    let asset: String?
    @Environment(\.stellarSession) private var session
    @Environment(\.dismiss) private var dismiss
    /// The asset to send, as the list showed it when it was chosen: the preferred or highest-value one once the list is read
    /// (`StellarSendAssets.initial`), then the user's pick. Nil before that, when nothing can be picked for the user, and
    /// when a new read no longer holds it: the user picks.
    @State private var picked: StellarSendAsset?
    /// Whether a pick was made, by the user or for them: a pick is made for the user once, at the first read that offers one.
    @State private var pickedForUser = false
    /// The code of a pick a new read no longer held: it was cleared, with the amount, and the user picks again.
    @State private var droppedChoice: String?
    @State private var recipient = ""
    @State private var amount = ""
    @State private var memo = ""
    /// The pasted text hidden characters were removed from, while it is still what the field holds.
    @State private var cleanedPaste: String?
    @State private var check = RecipientCheck.unchecked
    /// The recipient and asset whose check finished: coming back from the asset list neither checks them again nor
    /// clears the acknowledgement given for them.
    @State private var checkedKey: RecipientKey?
    /// Sending to a contract (or to an address that couldn't be checked) takes this acknowledgement.
    @State private var sendToContract = false
    /// What the review shows and signs, frozen when Review is tapped: a Max that lands late or an edit behind the sheet
    /// can't change what is signed after it was shown.
    @State private var review: StellarSendReview?
    @State private var reading = false

    init(asset: String? = nil) {
        self.asset = asset
    }

    /// Where the recipient check stands.
    private enum RecipientCheck: Equatable {
        case unchecked, checking, failed
        case checked(StellarRecipient)
    }

    /// What a recipient check is for.
    private struct RecipientKey: Equatable {
        let address: String
        let asset: String
    }

    private var store: LiteStore? { session?.store }
    /// Every asset the account holds, ranked, as last read.
    private var ranked: [StellarSendAsset] { store?.holdings.map(StellarSendAssets.ranked) ?? [] }
    /// The pick, with its balance as last read.
    private var choice: StellarSendAsset? {
        guard let picked else { return nil }
        return ranked.first { $0.id == picked.id } ?? picked
    }
    /// What was typed or pasted, without surrounding whitespace or invisible characters.
    private var recipientText: String { Address.cleanedInput(recipient).text }
    private var toInput: StellarRecipientInput { StellarRecipientInput(recipientText) }
    private var rawAmount: Int64? {
        guard let choice else { return nil }
        return Amount.parse(amount, decimals: choice.decimals).flatMap { Int64(exactly: $0) }
    }
    private var recipientKey: RecipientKey? {
        guard let to = toInput.address, let choice else { return nil }
        return RecipientKey(address: to.checksummed, asset: choice.sendID)
    }

    /// The account's XLM, recomputed from its parts.
    private var position: XLMReserve? {
        (store?.account?.xlm ?? store?.holdings?.xlm).flatMap { XLMReserve($0) }
    }

    /// What the account can send of the pick: for XLM what its minimum balance leaves (`spendable`), else its balance.
    private var available: Int64? {
        guard let choice else { return nil }
        if choice.isXLM { return position?.spendable }
        return choice.units
    }

    private var form: StellarSendForm {
        var recipient: StellarRecipient?
        if case .checked(let answer) = check, checkedKey == recipientKey { recipient = answer }
        return StellarSendForm(to: toInput, asset: choice, amount: rawAmount, memo: StellarMemoInput(memo), recipient: recipient,
                               available: available)
    }

    /// A contract recipient, or one that couldn't be checked, needs the acknowledgement.
    private var needsAcknowledgement: Bool { form.isContract || check == .failed }

    private var valid: Bool {
        let form = form
        guard let choice, choice.units > 0, form.to.address != nil, let raw = form.amount, raw > 0 else { return false }
        guard form.addressProblem == nil, form.memoProblem == nil, form.amountProblem == nil else { return false }
        // Only the check made for this recipient and asset: a new one starts as either changes.
        guard checkedKey == recipientKey else { return false }
        switch check {
        case .unchecked, .checking: return false // still checking
        case .failed: return sendToContract
        case .checked: return !form.isContract || sendToContract
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Address", text: $recipient)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Paste", systemImage: "doc.on.clipboard") {
                        guard let pasted = UIPasteboard.general.string else { return }
                        let cleaned = Address.cleanedInput(pasted)
                        recipient = cleaned.text
                        cleanedPaste = cleaned.removedInvisible ? cleaned.text : nil
                    }
                    if needsAcknowledgement {
                        Toggle(form.isContract ? "Send to this contract anyway" : "Send without that check", isOn: $sendToContract)
                            .tint(Color.attention)
                    }
                } header: {
                    Text("To")
                } footer: {
                    toFooter
                }
                Section {
                    TextField(text: $memo, prompt: Text("Memo (optional)", tableName: "StellarWallet", comment: "Send on Stellar: the placeholder of the memo field, which an exchange may ask for")) {
                        Text("Memo (optional)", tableName: "StellarWallet", comment: "Send on Stellar: the placeholder of the memo field, which an exchange may ask for")
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                } footer: {
                    memoFooter
                }
                Section {
                    assetRow
                    StellarAmountField(title: "Amount", text: $amount, code: choice?.code) { useMax() }
                        .disabled(choice == nil)
                } header: {
                    Text("Amount")
                } footer: {
                    amountFooter
                }
            }
            .navigationTitle(tr("Send"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Review") {
                        guard valid, let choice, let to = toInput.address, let raw = rawAmount else { return }
                        review = StellarSendReview(asset: choice, to: to, amount: raw, memo: StellarMemoInput(memo), toContract: form.isContract)
                    }
                    .disabled(!valid)
                }
            }
            // The account's holdings (the list and the balances) and its XLM position (Available and Max), read fresh.
            .task { await read() }
            .onChange(of: store?.holdings, initial: true) { _, _ in reconcile() }
            .task(id: recipientKey) { await checkRecipient() }
            .sheet(item: $review) { review in reviewSheet(review) }
        }
    }

    // MARK: Footers

    @ViewBuilder private var toFooter: some View {
        let form = form
        if let cleanedPaste, cleanedPaste == recipient { Paragraph("Hidden characters were removed from the pasted address. Check it matches the source.") }
        if let problem = form.addressProblem {
            Paragraph(verbatim: problem.text).foregroundStyle(Color.attention)
        } else {
            if let to = form.to.address, to.checksummed == session?.address { Text("That's your own address.") }
            if form.createsAccount {
                Paragraph(LocalizedStringResource("This account doesn't exist yet. Sending at least 1 XLM creates it.", table: "StellarWallet", comment: "Send on Stellar, under the To field: the recipient account isn't on the network yet; an XLM payment of at least 1 XLM creates it. XLM is never translated"))
            }
            if form.isContract {
                if let choice {
                    Paragraph("This address is a contract, not a wallet. Most contracts can't send tokens back, so funds sent to the wrong one are lost. Send only if you know this contract accepts \(choice.code).")
                } else {
                    Paragraph("This address is a contract, not a wallet. Most contracts can't send tokens back, so funds sent to the wrong one are lost. Send only if you know this contract accepts this token.")
                }
            } else if check == .failed {
                Paragraph(LocalizedStringResource("Couldn't check whether this address can receive it. Check it before sending.", table: "StellarWallet", comment: "Send on Stellar, under the To field: the check of the recipient (that it exists and has enabled the asset) couldn't be made"))
            }
        }
    }

    @ViewBuilder private var memoFooter: some View {
        let form = form
        if let problem = form.memoProblem {
            Paragraph(verbatim: problem.text).foregroundStyle(Color.attention)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Paragraph(LocalizedStringResource("Exchanges often need a memo to credit you. Use the one they give you.", table: "StellarWallet", comment: "Send on Stellar, under the memo field: an exchange's deposit address is shared, and its memo says whose account to credit"))
                switch form.memo?.kind {
                case .id?: Text("Sent as a memo ID.", tableName: "StellarWallet", comment: "Send on Stellar, under the memo: the number typed goes as a Stellar ID memo, the kind most exchanges ask for")
                case .hash?: Text("Sent as a hash memo.", tableName: "StellarWallet", comment: "Send on Stellar, under the memo: the 32 bytes typed (hex or base64) go as a Stellar hash memo")
                case .text?: Text("Sent as a text memo.", tableName: "StellarWallet", comment: "Send on Stellar, under the memo: the text typed goes as a Stellar text memo")
                case nil: EmptyView()
                }
            }
        }
    }

    @ViewBuilder private var amountFooter: some View {
        if let problem = form.amountProblem {
            Paragraph(verbatim: problem.text).foregroundStyle(Color.attention)
        } else if let choice, let available {
            if choice.isXLM, let position {
                let spendable = StellarFormat.units(available)
                let locked = StellarFormat.units(max(0, position.balance - position.spendable))
                Text("Available: \(spendable) XLM · \(locked) locked", tableName: "StellarWallet", comment: "Send on Stellar, under the amount of XLM: what the account can send, then what Stellar's minimum balance keeps in it. The values are amounts of XLM; XLM is never translated")
                    .accessibilityLabel(Text("Available: \(spendable) XLM. \(locked) XLM is locked as Stellar's minimum balance.", tableName: "StellarWallet", comment: "VoiceOver, Send on Stellar, under the amount of XLM: what the account can send, then the part of its balance Stellar's minimum balance keeps. The values are amounts of XLM; XLM and Stellar are never translated"))
            } else {
                Text("Available: \(StellarFormat.units(available, decimals: choice.decimals)) \(choice.code)")
            }
        }
    }

    // MARK: The asset

    /// The asset to send, as a row that opens the list of everything the account holds; while the list is read, a progress
    /// row; a read that failed says so with Retry, never as an empty account.
    @ViewBuilder private var assetRow: some View {
        let status = store?.status(.spot) ?? .unread
        if store?.holdings == nil {
            if status == .failed, !reading {
                VStack(alignment: .leading, spacing: 8) {
                    InlineError(message: "Your balances couldn't be read. Check your connection and try again.")
                    Button("Retry", systemImage: "arrow.clockwise") { Task { await read() } }
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reading your wallet…").foregroundStyle(.secondary)
                }
            }
        } else if ranked.isEmpty {
            if reading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reading your wallet…").foregroundStyle(.secondary)
                }
            } else {
                Paragraph(LocalizedStringResource("This account holds nothing on Stellar yet, so there's nothing to send.", table: "StellarWallet", comment: "Send on Stellar, where the asset to send is chosen: the account holds no asset. Stellar is never translated"))
                    .foregroundStyle(.secondary)
            }
        } else {
            NavigationLink {
                StellarSendAssetPicker(assets: ranked, selected: choice?.id) { pick in
                    picked = pick
                    pickedForUser = true
                    droppedChoice = nil
                }
            } label: {
                if let choice { StellarSendAssetRow(asset: choice) } else { Text("Choose a token") }
            }
            if let droppedChoice, choice == nil {
                Paragraph(LocalizedStringResource("Your account no longer holds the \(droppedChoice) you picked. Choose another.", table: "StellarWallet", comment: "Send on Stellar: the asset the user had picked is no longer in the account (it was sent, or swapped). %@ is its code (USDC), never translated"))
                    .font(.footnote)
                    .foregroundStyle(Color.attention)
            }
            if status == .failed, !reading {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Part of your wallet couldn't be read, so a token may be missing from the list.").font(.footnote).foregroundStyle(.secondary)
                    Button("Retry", systemImage: "arrow.clockwise") { Task { await read() } }
                }
            }
        }
    }

    // MARK: Reading

    /// The holdings (the list) and the account (its XLM position), side by side.
    private func read() async {
        guard let store else { return }
        reading = true
        async let holdings: Void = store.refreshHoldings()
        async let account: Void = store.refreshAccount()
        _ = await (holdings, account)
        reading = false
    }

    /// After a read of the holdings: the first pick, made once (`StellarSendAssets.initial`), and tried again on each read
    /// until there is one to make; a pick the account still holds stays, with its new balance; a pick it no longer holds
    /// is cleared, with the amount, never swapped for another asset under an amount already typed. A part the server
    /// couldn't read clears nothing.
    private func reconcile() {
        guard let holdings = store?.holdings else { return }
        let ranked = StellarSendAssets.ranked(holdings)
        guard let current = picked else {
            guard !pickedForUser, let first = StellarSendAssets.initial(preferred: asset, in: ranked) else { return }
            pickedForUser = true
            picked = first
            return
        }
        let part = current.isClassic ? "spot" : "launch"
        guard holdings.parts[part] != "failed", !ranked.contains(where: { $0.id == current.id }) else { return }
        droppedChoice = current.code
        picked = nil
        amount = ""
    }

    /// Whether the recipient can receive the asset (`LiteStore.recipient`): an account that exists, and has enabled a
    /// classic asset; a contract that exists. A check that finished for this recipient and asset stands: coming back from
    /// the asset list runs this again, and must not clear the acknowledgement.
    private func checkRecipient() async {
        let key = recipientKey
        if let key, key == checkedKey { return }
        check = .unchecked
        sendToContract = false
        checkedKey = nil
        guard let key, let store else { return }
        check = .checking
        do {
            let answer = try await store.recipient(key.address, asset: key.asset)
            guard !Task.isCancelled, key == recipientKey else { return }
            check = .checked(answer)
            checkedKey = key
        } catch {
            guard !Task.isCancelled, key == recipientKey else { return }
            check = .failed
            checkedKey = key
        }
    }

    /// The whole balance; for XLM what the account can send and still pay the send's fee and keep its minimum balance
    /// (`LiteStore.maxAmount`).
    private func useMax() {
        guard let store, let choice else { return }
        Haptics.selection()
        amount = StellarFormat.plain(units: store.maxAmount(asset: choice.sendID, stepKind: form.stepKind), decimals: choice.decimals)
    }

    // MARK: Review

    /// The review, titled as Monad's ("Send USDC"): the plan the server builds, bound on the phone to the address and memo
    /// typed here, which it shows in full (`StellarConfirmationSheet`'s To and Memo, with what the user pays). These rows
    /// say what the plan can't.
    private func reviewSheet(_ review: StellarSendReview) -> some View {
        let store = store
        return StellarConfirmationSheet(
            title: "Send \(review.asset.code)",
            confirmTitle: "Send",
            build: {
                guard let store else { throw LiteAPIError.notSignedIn }
                return try await store.sendPlan(asset: review.asset.sendID, to: review.to.checksummed, amount: review.amount,
                                                memo: review.memo?.value, memoType: review.memo?.kind.rawValue, spending: review.asset.spend)
            },
            onDone: { dismiss() }
        ) {
            if review.toContract { DetailRow("Recipient", "A contract, not a wallet", tint: .attention) }
            // In full, like the recipient: a look-alike can share a short form.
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
        }
    }
}

/// A send as the review sheet shows and signs it, frozen when Review is tapped.
private struct StellarSendReview: Identifiable {
    let id = UUID()
    let asset: StellarSendAsset
    let to: StellarAccountID
    let amount: Int64
    let memo: StellarMemoInput?
    let toContract: Bool
}

// MARK: - The asset list

/// Every asset the account holds, highest dollar value first (`StellarSendAssets.ranked`), searchable by code, name or
/// pasted address. Unverified assets are listed where their value puts them, marked. Disperse picks its token from it too.
struct StellarSendAssetPicker: View {
    let assets: [StellarSendAsset]
    let selected: String?
    let onPick: (StellarSendAsset) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let shown = StellarSendAssets.matching(assets, query: query)
        List {
            Section {
                ForEach(shown) { asset in
                    Button {
                        Haptics.selection()
                        onPick(asset)
                        dismiss()
                    } label: {
                        HStack(spacing: 8) {
                            StellarSendAssetRow(asset: asset)
                            if asset.id == selected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityLabel("Selected") }
                        }
                    }
                    .foregroundStyle(.primary)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    if shown.isEmpty {
                        Text("No token in this wallet matches.")
                    } else if shown.contains(where: \.unverified) {
                        Paragraph(LocalizedStringResource("Unverified assets aren't listed by DyorHQ. Anyone can issue an asset with any code, a real one's included. Check the issuer before you send.", table: "StellarWallet", comment: "Send on Stellar, under the list of assets to send: what an Unverified badge means. DyorHQ is never translated"))
                    } else if shown.contains(where: \.looksAlike) {
                        Paragraph(LocalizedStringResource("Some assets here carry the code of another asset but have another issuer. Check the issuer before you send.", table: "StellarWallet", comment: "Send on Stellar, under the list of assets to send: some carry a listed asset's code (a look-alike) but aren't it"))
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $query, prompt: Text("Symbol, name or address"))
        .navigationTitle(tr("Choose a Token"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One held asset: logo, code with its label (`StellarTokenBadge`: DyorHQ Launch, Unverified, a look-alike's "Not the real
/// USDC", Blend test), name, balance and dollar value, or "No price". An asset that could pass for another also shows its
/// issuer, or its contract.
struct StellarSendAssetRow: View {
    let asset: StellarSendAsset

    var body: some View {
        HStack(spacing: 12) {
            // By its issuer (`classic`) or a launch's own art, never by its code: a look-alike "USDC" gets letters. Written
            // through `init`, as Home's rows write it: DyorKit's DyorCoinWiringTests refuses the text of a symbol-keyed
            // Monad logo call, which a direct call of this initializer reads as.
            StellarTokenLogo.init(symbol: asset.code, classic: asset.classic, image: asset.image, size: 32)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(verbatim: asset.code).font(.headline).lineLimit(1)
                    if let badge = asset.badge { StellarTokenBadge(badge) }
                }
                // So a look-alike's name is never all there is to go on.
                Text(verbatim: subtitle)
                    .font(.footnote)
                    .foregroundStyle(asset.looksAlike ? AnyShapeStyle(Color.attention) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                Text(verbatim: StellarFormat.units(asset.units, decimals: asset.decimals, compact: true)).monospacedDigit()
                Text(verbatim: valueText)
                    .font(.footnote)
                    .foregroundStyle(asset.valueUsd == nil ? HierarchicalShapeStyle.tertiary : .secondary)
                    .monospacedDigit()
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        guard asset.showsOrigin else { return asset.name }
        let origin = asset.issuer?.short ?? StellarAccountID(asset.contract)?.short ?? asset.contract
        return "\(asset.name) · \(origin)"
    }

    private var valueText: String {
        guard let value = asset.valueUsd else { return tr("No price") }
        return PriceFormat.usdValue(value)
    }
}
#endif
