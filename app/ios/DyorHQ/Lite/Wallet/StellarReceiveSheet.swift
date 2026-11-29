// Stellar copy of ios/DyorHQ/Profile/ProfileView.swift ReceiveSheet (42cd8c7 sha256:31352d6d366d)
// Deposit on Stellar (docs/DESIGN-stellar-parity.md §8.8.1; decisions 6 and 7). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// What Deposit offers besides the address, from the account as the server last read it. Nothing here is gated
/// (decision 6), and nothing offers cash (decision 7).
enum StellarDeposit {
    /// Friendbot's grant in XLM ("10000") while Deposit offers "Fund with Friendbot": on testnet only, once per address,
    /// ever, for an account that exists, while the server says the claim is open (`firstFunding.faucet.claimed` false).
    /// Nil once claimed, while the server can't say (`claimed` nil: the public view), off testnet, before the account is
    /// read, and while the account isn't open yet: the setup's account step is a new account's claim (decision 7), and
    /// the faucet refuses an account that doesn't exist.
    static func friendbot(isTestnet: Bool, account: AccountView?, config: LiteConfig?) -> String? {
        guard isTestnet, let account, account.exists, let faucet = account.firstFunding?.faucet, faucet.claimed == false else { return nil }
        let amount = faucet.amount.isEmpty ? config?.faucet?.amount : faucet.amount
        return amount.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The asset to enable before the account can receive it: the registry's USDC, while the account exists and hasn't
    /// enabled it (`/v1/account` lists every registry asset, held or not, and whether it is enabled). Nil until the
    /// account is read.
    static func toEnable(_ account: AccountView?) -> BalanceRow? {
        guard let account, account.exists else { return nil }
        return account.balances.first { row in
            guard row.asset == "USDC", !row.enabled, let classic = row.classic else { return false }
            return classic != "native"
        }
    }

    /// The issuing account of a classic asset ("CODE:G…"); nil for XLM and anything else.
    static func issuer(_ classic: String?) -> StellarAccountID? {
        guard let classic, classic != "native", let issuer = classic.split(separator: ":").last else { return nil }
        return StellarAccountID(String(issuer)).flatMap { $0.kind == .account ? $0 : nil }
    }

    /// The whole address as Deposit shows it: `count` fixed parts of equal length, one to a line (two halves of 28
    /// characters, or four quarters of 14 at the largest text sizes). Its 56 characters are wider than the sheet at
    /// Monad's footnote size, and a line break the system chose inside them adds a hyphen, which reads as part of the
    /// address.
    static func addressLines(_ address: StellarAccountID, count: Int = 2) -> [String] {
        let text = Array(address.checksummed)
        let length = text.count / count
        return (0..<count).map { String(text[($0 * length)..<($0 == count - 1 ? text.count : ($0 + 1) * length)]) }
    }
}

/// Deposit, as Monad's Receive: the account's Stellar address as a QR code on a white plate and in full, Copy and Share,
/// then "Fund with Friendbot" on testnet while the address may still claim it, and "Enable USDC to receive it" while USDC
/// isn't enabled. Every row is always enabled (decision 6): the faucet needs a session, which a seed account always has
/// (silent renewal) and a passkey account gets with one passkey sign-in when it taps the row (`LiteStore.faucet`). No row
/// offers cash (decision 7), and none a bridge: Stellar has none for now.
struct StellarReceiveSheet: View {
    @Environment(\.stellarSession) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    /// The asset whose Enable review is open.
    @State private var enabling: BalanceRow?
    @State private var claiming = false
    /// Friendbot's grant once this sheet claimed it: "%@ test XLM added" in the row's place.
    @State private var claimed: String?
    @State private var failure: String?

    private var store: LiteStore? { session?.store }
    private var address: StellarAccountID? { (session?.address).flatMap { StellarAccountID($0) } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    if let address {
                        addressBlock(address)
                    } else {
                        ProgressView().padding(.top, 40)
                    }
                    if let store { rows(store) }
                }
                .padding(.top, 24)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(tr("Receive"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sensoryFeedback(.success, trigger: copied)
            // The rows follow the account as the server holds it now: Friendbot's claim, USDC enabled.
            .task { await store?.refreshAccount() }
            .sheet(item: $enabling) { asset in enableReview(asset) }
        }
        .presentationDetents([.large])
    }

    // MARK: The address

    @ViewBuilder private func addressBlock(_ address: StellarAccountID) -> some View {
        if let image = QRCode.image(for: address.checksummed) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: 220, height: 220)
                .padding(16)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .accessibilityIgnoresInvertColors()
                .accessibilityLabel("QR code of your address")
        }
        VStack(spacing: 8) {
            StellarDepositAddress(address: address) { copy(address) }
            Paragraph(LocalizedStringResource("Send XLM or any Stellar asset you've enabled to this address. No memo needed: this address is yours alone.", table: "StellarWallet", comment: "Deposit on Stellar, under the account's address: what can be sent to it, and that no memo is needed (an exchange may ask for one when it sends to a shared address; this one is the user's own). XLM and Stellar are never translated"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal)
        HStack(spacing: 12) {
            Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") { copy(address) }
                .buttonStyle(.bordered)
            ShareLink(item: address.checksummed) { Label("Share", systemImage: "square.and.arrow.up") }
                .buttonStyle(.bordered)
        }
    }

    /// The whole address on the pasteboard, as Copy and the address's own menu put it there.
    private func copy(_ address: StellarAccountID) {
        UIPasteboard.general.string = address.checksummed
        copied = true
    }

    // MARK: The rows

    /// Friendbot's one claim (testnet) and Enable USDC, on one card while either applies (Monad's Receive has no card).
    /// Neither is ever disabled.
    @ViewBuilder private func rows(_ store: LiteStore) -> some View {
        let friendbot = StellarDeposit.friendbot(isTestnet: session?.isTestnet ?? false, account: store.account, config: store.config)
        let enable = StellarDeposit.toEnable(store.account)
        let funding = friendbot != nil || claimed != nil
        if funding || enable != nil {
            card(store, friendbot: friendbot, enable: enable, funding: funding)
        }
        if let failure {
            InlineError(message: failure)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
        }
    }

    /// The card's rows: Friendbot's claim (or what it added), then Enable USDC, a divider between them.
    private func card(_ store: LiteStore, friendbot: String?, enable: BalanceRow?, funding: Bool) -> some View {
        VStack(spacing: 0) {
            if let amount = friendbot {
                Button {
                    Haptics.tap()
                    Task { await claim(store, amount: amount) }
                } label: {
                    StellarDepositRow(symbol: "drop",
                                      title: Text("Fund with Friendbot", tableName: "StellarWallet", comment: "Deposit on Stellar's test network: claims Stellar's Friendbot faucet's free test XLM for the account, once per address, ever. Friendbot is never translated"),
                                      detail: Text("Get \(StellarFunding.grant(amount)) free test XLM, once", tableName: "StellarWallet", comment: "Deposit on Stellar's test network, under Fund with Friendbot: what the one claim gives. %@ is an amount of XLM. XLM is never translated"),
                                      busy: claiming)
                }
                .buttonStyle(.plain)
                .disabled(claiming)
            } else if let claimed {
                StellarDepositRow(symbol: "checkmark.circle.fill",
                                  title: Text("\(StellarFunding.grant(claimed)) test XLM added", tableName: "StellarWallet", comment: "Deposit on Stellar's test network, once Friendbot's free test XLM reached the account. %@ is an amount of XLM. XLM is never translated"),
                                  tint: .positive, showsChevron: false)
                    .accessibilityElement(children: .combine)
            }
            if let enable {
                if funding { Divider().padding(.leading, 56) }
                Button {
                    Haptics.tap()
                    enabling = enable
                } label: {
                    StellarDepositRow(symbol: "plus.circle",
                                      title: Text("Enable \(enable.code) to receive it", tableName: "StellarWallet", comment: "Deposit on Stellar: a row that opens the review enabling an asset (a Stellar trustline), which the account needs before it can receive that asset. %@ is the asset's code (USDC), never translated"),
                                      detail: Text("Stellar accounts hold an asset only once it's enabled", tableName: "StellarWallet", comment: "Deposit on Stellar, under Enable USDC to receive it: why the asset must be enabled first. Stellar is never translated"))
                }
                .buttonStyle(.plain)
            }
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal)
    }

    /// Friendbot's one claim. A seed account signs in silently if it must; a passkey account without a session gets its
    /// one passkey sign-in, then the claim goes on. The account is read again whatever the answer, so the row goes once
    /// the server holds the claim; a refusal ("You already claimed your test XLM.") is said under the card.
    private func claim(_ store: LiteStore, amount: String) async {
        claiming = true
        failure = nil
        defer { claiming = false }
        do {
            try await store.faucet()
            claimed = amount
            Haptics.success()
        } catch {
            // A dismissed passkey prompt is the user's choice: nothing to say. Anything else, as the screens say it.
            if (error as? LiteSession.Failure) != .cancelled { failure = LiteErrorText.describe(error) }
        }
    }

    /// The review that enables `asset`: its Enable section names the asset and the XLM it holds while enabled.
    private func enableReview(_ asset: BalanceRow) -> some View {
        let store = store
        return StellarConfirmationSheet(
            title: LocalizedStringResource("Enable \(asset.code)", table: "StellarWallet", comment: "The title of the Stellar review that enables an asset (a trustline), so the account can hold it. %@ is the asset's code (USDC), never translated"),
            confirmTitle: LocalizedStringResource("Enable", table: "StellarWallet", comment: "The confirm button of the Stellar review that enables an asset (a trustline), so the account can hold it [tight]"),
            build: {
                guard let store else { throw LiteAPIError.notSignedIn }
                // The review's Issuer row is this row's: the plan enables that asset, or nothing.
                return try await store.enablePlan(asset: asset.asset, shown: asset.classic)
            },
            onDone: { enabling = nil }
        ) {
            DetailRow(Text("Asset", tableName: "StellarWallet", comment: "A Stellar review's row: the asset the transaction is about. The value is its code and name (USDC · USD Coin)"),
                      Text(verbatim: "\(asset.code) · \(asset.name)"))
            if let issuer = StellarDeposit.issuer(asset.classic) { StellarIssuerRow(issuer: issuer) }
        }
    }
}

/// Deposit's address in full, in Monad's monospaced footnote: its two halves (`StellarDeposit.addressLines`) while a
/// half fits the line at the user's text size, else its four quarters (at the largest accessibility sizes a half is
/// wider than the sheet even at half size: 762 points at 44), each on a line of its own that shrinks to fit before it
/// would wrap or be cut. VoiceOver reads it whole, character by character; a long press offers Copy, which copies it
/// whole, where Monad's selectable address offers its own.
struct StellarDepositAddress: View {
    let address: StellarAccountID
    let copy: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            lines(2)
            lines(4)
        }
        .font(.footnote.monospaced())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: address.checksummed).speechSpellsOutCharacters())
        .contextMenu { Button("Copy", systemImage: "doc.on.doc", action: copy) }
    }

    private func lines(_ count: Int) -> some View {
        VStack(spacing: 2) {
            ForEach(Array(StellarDeposit.addressLines(address, count: count).enumerated()), id: \.offset) { _, line in
                Text(verbatim: line).lineLimit(1).minimumScaleFactor(0.5)
            }
        }
    }
}

/// A review's Issuer row: the whole address of the account that issues a classic asset, as the review shows the address
/// a transaction pays, since an asset is named by its code and its issuer and anyone can issue any code.
struct StellarIssuerRow: View {
    let issuer: StellarAccountID

    var body: some View {
        LabeledContent {
            StellarAddressText(issuer, whole: true).foregroundStyle(.secondary)
        } label: {
            Text("Issuer", tableName: "StellarWallet", comment: "A Stellar review's row: the account that issues the asset (a classic Stellar asset is named by its code and its issuer). The value is the issuer's whole address")
        }
        .font(.subheadline)
    }
}

/// One row of Deposit's card: its symbol, its title and what it does, and a chevron (a spinner while it runs).
private struct StellarDepositRow: View {
    let symbol: String
    let title: Text
    var detail: Text?
    var busy = false
    var tint: Color = .accent
    var showsChevron = true

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(tint)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                title.font(.body).foregroundStyle(.primary)
                if let detail { detail.font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            if busy {
                ProgressView().controlSize(.small)
            } else if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}
#endif
