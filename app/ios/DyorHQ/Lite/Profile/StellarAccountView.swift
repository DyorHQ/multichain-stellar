// Profile's Stellar account page (docs/DESIGN-stellar-parity.md §8.12.2; decisions 6 and 7). Internal builds only
// (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// Profile › Network › Stellar account, pushed in Profile's stack and drawn as Profile is (a grouped list of its rows): the
/// Stellar address to copy, how it is secured and the network; the minimum balance Stellar keeps in the account, as the
/// server reads it; the secret key, for an account whose Stellar seed is on this iPhone; and Sign out of Stellar. Test
/// XLM isn't offered here (Home and Deposit offer it, once: decision 7), and no row credits the reserves to DyorHQ.
struct StellarAccountView: View {
    @Environment(\.stellarSession) private var session
    @Environment(Session.self) private var monad
    @Environment(\.dismiss) private var dismiss
    @State private var signingOut = false
    /// Whether the page is still pushed: a sign-out that already took it off screen doesn't dismiss again.
    @State private var onScreen = false

    var body: some View {
        List {
            if let session {
                accountSection(session)
                minimumBalanceSection(session)
                if session.canExportSecret { StellarSecretKeySection(session: session) }
                signOutSection(session)
            } else {
                ProgressView()
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(StellarAccountRow.title)
        .navigationBarTitleDisplayMode(.inline)
        // The minimum balance is the server's figure for the account (`/v1/account`), read again on opening.
        .task(id: session?.store.map(ObjectIdentifier.init)) { await session?.store?.refreshAccount() }
        .refreshable { await session?.store?.refreshAccount() }
        .onAppear { onScreen = true }
        .onDisappear { onScreen = false }
    }

    // MARK: The account

    private func accountSection(_ session: LiteSession) -> some View {
        Section {
            if let address = session.address.flatMap(StellarAccountID.init) {
                StellarAddressRow(resource: LocalizedStringResource("Stellar address", table: "StellarProfile", comment: "The Stellar account page in Profile: the row of the account's Stellar address (G…), which copies it. Stellar is never translated"), address: address)
            }
            if let method = session.methodLabel, !method.isEmpty {
                LabeledContent {
                    Text(verbatim: method)
                } label: {
                    Text("Secured by", tableName: "StellarProfile", comment: "The Stellar account page in Profile: the row naming how the account's Stellar key is kept, its value the sign-in method (Email & Password, an imported wallet, a passkey)")
                }
            }
            LabeledContent {
                HStack(spacing: 6) {
                    Text(verbatim: "Stellar")
                    if session.isTestnet { TestnetBadge() }
                }
            } label: {
                Text("Network")
            }
        }
    }

    // MARK: Minimum balance

    @ViewBuilder private func minimumBalanceSection(_ session: LiteSession) -> some View {
        let account = session.store?.account
        let reserve = MinimumBalance(xlm: account?.xlm, baseReserve: session.store?.fees.flatMap { Int64($0.baseReserve) } ?? session.baseReserve,
                                     mainnet: !session.isTestnet)
        Section {
            LabeledContent {
                if let total = reserve?.total {
                    Text(verbatim: StellarFormat.xlm(stroops: total)).monospacedDigit()
                } else if account != nil {
                    // Read, and the ledger has no such account: nothing to keep.
                    Text(verbatim: "—")
                } else {
                    Text(verbatim: "1 XLM").unreadFigure(true)
                }
            } label: {
                Text("Minimum balance", tableName: "StellarProfile", comment: "The Stellar account page in Profile: the row of the XLM the Stellar network keeps in the account (its minimum balance), which can't be sent")
            }
            if let sponsored = reserve?.setUpByDyorHQ {
                LabeledContent {
                    Text(verbatim: StellarFormat.xlm(stroops: sponsored)).monospacedDigit()
                } label: {
                    Text("Set up by DyorHQ", tableName: "StellarProfile", comment: "The Stellar account page in Profile, on Stellar's main network only: the row of the part of the minimum balance DyorHQ provided when it set the account up. DyorHQ is never translated")
                }
            }
        } footer: {
            if let reserve {
                let perAccount = StellarFormat.units(reserve.account)
                let perAsset = StellarFormat.units(reserve.perAsset)
                Paragraph(LocalizedStringResource("Stellar keeps this much XLM in every account: \(perAccount) XLM for the account and \(perAsset) XLM for each enabled asset. It's returned when you remove the asset.", table: "StellarProfile", comment: "The Stellar account page in Profile, under the minimum balance: why the network keeps it. The first value is the account's own share (1), the second each enabled asset's (0.5). Stellar and XLM are never translated"))
            }
        }
    }

    // MARK: Sign out of Stellar

    private func signOutSection(_ session: LiteSession) -> some View {
        Section {
            Button(role: .destructive) {
                signOut(session)
            } label: {
                HStack {
                    Label {
                        Text("Sign out of Stellar", tableName: "StellarProfile", comment: "Button on the Stellar account page in Profile: ends DyorHQ's Stellar session on this iPhone, with no prompt, and goes back to Monad. Stellar is never translated")
                    } icon: {
                        Image(systemName: "rectangle.portrait.and.arrow.right")
                    }
                    Spacer()
                    if signingOut { ProgressView().controlSize(.small) }
                }
            }
            .disabled(signingOut)
        } footer: {
            Paragraph(LocalizedStringResource("Your Stellar key and funds stay with your account. The next time you switch to Stellar, you sign in again.", table: "StellarProfile", comment: "The Stellar account page in Profile, under Sign out of Stellar: signing out keeps the key and the funds, and the next switch to the Stellar network signs in again. Stellar is never translated"))
        }
    }

    /// No prompt (the Stellar key stays where the account keeps it): the session goes, and Profile is back on Monad.
    private func signOut(_ session: LiteSession) {
        Haptics.tap()
        signingOut = true
        let owner = monad.address
        Task {
            await Self.signOut(session: session, owner: owner)
            signingOut = false
            if onScreen { dismiss() }
        }
    }
}

extension StellarAccountView {
    /// The minimum balance as the page shows it: the server's figure for the account, and how Stellar counts it.
    struct MinimumBalance: Equatable {
        /// What the account must keep, in stroops: the server's figure (`xlm.minBalance`); nil until the account is read.
        let total: Int64?
        /// The account's own share, in stroops: its base reserves (two).
        let account: Int64
        /// Each enabled asset's share, in stroops: one base reserve.
        let perAsset: Int64
        /// On Stellar's main network, the reserves DyorHQ provided at the account's setup (its sponsored entries), in
        /// stroops; nil on testnet, where nothing is sponsored, and when there are none.
        let setUpByDyorHQ: Int64?

        /// From the account's XLM (`/v1/account`'s `xlm`), else the network's base reserve (`/v1/fees`); nil with neither.
        init?(xlm: StellarXLMPosition?, baseReserve: Int64?, mainnet: Bool) {
            if let xlm, let base = Int64(xlm.baseReserve), let total = Int64(xlm.minBalance) {
                self.total = total
                account = Int64(xlm.reserves.base) * base
                perAsset = base
                setUpByDyorHQ = mainnet && xlm.reserves.sponsored > 0 ? Int64(xlm.reserves.sponsored) * base : nil
            } else if let baseReserve {
                total = nil
                account = 2 * baseReserve
                perAsset = baseReserve
                setUpByDyorHQ = nil
            } else {
                return nil
            }
        }
    }

    /// Sign out of Stellar (§7.2): the session revokes its refresh token (best effort) and erases itself, the next switch
    /// to Stellar runs the sign-in step only, and its host goes back to Monad (`LiteSession.onSignOut`, NetworkRoot). The
    /// Stellar figures saved for `owner` go here too, whoever hosts the session. Nothing asks: the Stellar key stays where
    /// the account keeps it.
    @MainActor
    static func signOut(session: LiteSession, owner: Address?, saved: StellarSaved = .shared) async {
        await session.signOut()
        if let owner { saved.forget(owner) }
    }
}
#endif
