// Stellar copy of ios/DyorHQ/Profile/Settings.swift ManageWalletsView (42cd8c7 sha256:7a4ba83e6251)
// Profile › Manage Wallets while Stellar is the network, and its Export Wallet (docs/DESIGN-stellar-parity.md §8.12.2).
// Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// Profile › Manage Wallets on Stellar: Monad's screen for the account's Stellar wallet. This Wallet is its G… address
/// (copied as its checksummed StrKey), how it signs in and the account's name; then View on StellarExpert and Copy
/// Address; Export Wallet, which asks for the device owner as Monad's export does (a passkey account's recovery phrase,
/// which restores its Stellar wallet too); and the network: Stellar testnet, its passphrase, and the RPC and Horizon hosts
/// the build pins, never the server's. A Privy account's Stellar wallet is the one this iPhone checked at Privy.
struct StellarManageWalletsView: View {
    @Environment(Session.self) private var session
    @Environment(\.stellarSession) private var stellar

    var body: some View {
        List {
            if let account = session.account {
                let wallet = StellarAccountID.wallet(of: account.address, session: stellar)
                Section {
                    if let wallet {
                        StellarAddressRow(title: "Address", address: wallet)
                    }
                    LabeledContent {
                        Text(verbatim: account.method.title)
                    } label: {
                        Text("Sign-in")
                    }
                    if let label = account.label { LabeledContent("Account", value: label) }
                } header: {
                    Text("This Wallet")
                } footer: {
                    if let note = Self.walletNote(account.method) { Paragraph(verbatim: note) }
                }

                if let wallet {
                    Section {
                        if let page = wallet.explorerURL() {
                            Link(destination: page) {
                                Label {
                                    Text("View on StellarExpert", tableName: "StellarCommon", comment: "A menu item and a link: opens this address, contract or transaction on StellarExpert, a Stellar block explorer. StellarExpert is never translated")
                                } icon: {
                                    Image(systemName: "safari")
                                }
                            }
                        }
                        Button("Copy Address", systemImage: "doc.on.doc") { wallet.copy() }
                    }
                }

                if account.canSign, let wallet {
                    Section {
                        NavigationLink { StellarWalletExportView(wallet: wallet) } label: {
                            Label(account.method == .meraPasskey ? "Export Recovery Phrase" : "Export Wallet", systemImage: "key.horizontal")
                        }
                    } footer: {
                        if let note = Self.exportNote(account.method) { Paragraph(verbatim: note) }
                    }
                }
            }
            Section("Network") {
                let network = Network.pinned
                LabeledContent("Chain", value: StellarChain.chainLabel)
                LabeledContent {
                    Text(verbatim: network.passphrase).multilineTextAlignment(.trailing)
                } label: {
                    Text("Network passphrase", tableName: "StellarProfile", comment: "Profile › Manage Wallets on Stellar, the Network section: the row of the Stellar network's passphrase (its identifier, which every signature commits to, as a chain ID on Monad). Stellar is never translated")
                }
                LabeledContent("RPC", value: network.rpcHost)
                LabeledContent {
                    Text(verbatim: network.horizonHost)
                } label: {
                    Text(verbatim: "Horizon")
                }
            }
        }
        .navigationTitle(tr("Manage Wallets"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension StellarManageWalletsView {
    /// The network rows: the build's pinned network (`LiteGate.pinned`), never one the server names.
    struct Network: Equatable {
        /// The network's passphrase, which every signature commits to: Stellar's chain ID.
        let passphrase: String
        /// The host of the RPC this iPhone sends Stellar transactions to.
        let rpcHost: String
        /// The host of the network's public Horizon, which DyorHQ's server reads balances and history from: SDF's, for the
        /// pinned network.
        let horizonHost: String

        init(pinned: PinnedContracts) {
            passphrase = pinned.network.passphrase
            rpcHost = pinned.rpcURL.host() ?? pinned.rpcURL.absoluteString
            horizonHost = pinned.network == .mainnet ? "horizon.stellar.org" : "horizon-testnet.stellar.org"
        }

        static var pinned: Network { Network(pinned: LiteGate.pinned) }
    }

    /// What This Wallet's footer says of the account's Stellar wallet, by how the account signs in, as Monad's says of its
    /// wallet; nil for a watched address, which has no Stellar wallet.
    static func walletNote(_ method: Session.Method) -> String? {
        switch method {
        case .meraPasskey:
            liteTr(LocalizedStringResource("This Stellar wallet is derived from your passkey each time it signs; its key is never stored, on this device or on a server. The same passkey gives the same wallet on any device.", table: "StellarProfile", comment: "Profile › Manage Wallets on Stellar, under This Wallet, for an account that signs in with a passkey: where its Stellar wallet's key comes from. Stellar is never translated"))
        case .apple, .google, .email, .passkey:
            liteTr(LocalizedStringResource("This is a Privy wallet on Stellar, secured by your \(method.title) sign-in. The same sign-in opens it on any device. DyorHQ never holds your keys.", table: "StellarProfile", comment: "Profile › Manage Wallets on Stellar, under This Wallet, for an account whose keys Privy holds. %@ is the sign-in method (Apple, Google, Email, Passkey (Privy)). Privy, Stellar and DyorHQ are never translated"))
        case .emailPassword, .imported:
            liteTr(LocalizedStringResource("This Stellar wallet was created on this device and is secured by your \(method.title) account. DyorHQ never holds your keys.", table: "StellarProfile", comment: "Profile › Manage Wallets on Stellar, under This Wallet, for an account whose Stellar key is kept on this iPhone. %@ is the sign-in method (Email & Password, Imported wallet). Stellar and DyorHQ are never translated"))
        case .watchOnly:
            nil
        }
    }

    /// What Export Wallet's footer says, by how the account signs in, as Monad's says; nil for a watched address.
    static func exportNote(_ method: Session.Method) -> String? {
        switch method {
        case .meraPasskey:
            liteTr(LocalizedStringResource("Show the 24-word recovery phrase your passkey derives. It also restores this Stellar wallet in Freighter, LOBSTR or xBull, without the passkey. It asks for your passkey every time and is never stored.", table: "StellarProfile", comment: "Profile › Manage Wallets on Stellar, under Export Recovery Phrase, for a passkey account: the phrase restores the account's Stellar wallet in another Stellar wallet app. Stellar, Freighter, LOBSTR and xBull are never translated"))
        case .apple, .google, .email, .passkey:
            liteTr(LocalizedStringResource("Your Stellar wallet's key is held by Privy, not DyorHQ.", table: "StellarProfile", comment: "Profile › Manage Wallets on Stellar, under Export Wallet, for an account whose keys Privy holds. Privy, Stellar and DyorHQ are never translated"))
        case .emailPassword:
            liteTr(LocalizedStringResource("Reveal this Stellar wallet's secret key to back it up or move it to another Stellar wallet. The key never leaves your device.", table: "StellarProfile", comment: "Profile › Manage Wallets on Stellar, under Export Wallet, for an account whose Stellar key is on this iPhone. Stellar is never translated"))
        case .imported:
            // Its Stellar key comes from the imported phrase (SEP-5) or key, and the app keeps no phrase: the secret key
            // backs this wallet up, and only what was imported brings it back in DyorHQ: Monad's Export Wallet shows a
            // private key, which brings back a phrase import's Monad wallet but not this one (ProfileView's sign-out too).
            liteTr(LocalizedStringResource("Reveal this Stellar wallet's secret key to back it up or move it to another Stellar wallet. The key never leaves your device. Only the recovery phrase or private key you imported brings this wallet back in DyorHQ.", table: "StellarProfile", comment: "Profile › Manage Wallets on Stellar, under Export Wallet, for an account imported from a recovery phrase or private key: the Stellar secret key backs the Stellar wallet up or moves it to another Stellar wallet app; in DyorHQ only the phrase or key the user imported restores it. Stellar and DyorHQ are never translated"))
        case .watchOnly:
            nil
        }
    }
}

extension StellarAccountID {
    /// `owner`'s Stellar wallet as Profile shows it: the address of the account's Stellar session, else the one this iPhone
    /// stored for the account (a seed's, a passkey's first setup, the Privy wallet it checked); nil before either exists.
    @MainActor
    static func wallet(of owner: Address, session: LiteSession?) -> StellarAccountID? {
        (session?.address ?? DyorHQLiteKeys.stellarAddress(for: owner)).flatMap(StellarAccountID.init)
    }

    /// Whether `words` restore this wallet: their SEP-5 account (m/44'/148'/0'), which is how a passkey account's Stellar
    /// wallet comes from its recovery phrase (`DyorHQLiteKeys.setupKey`). The key is derived for this comparison only.
    func isRestored(byPhrase words: [String]) -> Bool {
        kind == .account && (try? StellarDerivation.sep5(mnemonic: words.joined(separator: " ")).address) == checksummed
    }
}

// Stellar copy of ios/DyorHQ/Wallet/WalletExportView.swift WalletExportView (42cd8c7 sha256:5050106e26c6)
/// Manage Wallets › Export Wallet on Stellar, as Monad's export does it for each kind of account: a key on this iPhone
/// (email & password, imported) is shown behind Face ID or the passcode, whatever App Lock says (`StellarSecretKeySection`);
/// a passkey account's export is its recovery phrase (Monad's `RecoveryPhraseView`, one passkey prompt each time), from
/// which its Stellar key comes, said of `wallet` (`StellarRecoveryPhraseWarning`); a Privy account's key stays with Privy,
/// under Monad's warning all the same. No "Learn more": the docs have no Stellar pages, and Monad's would describe Monad's
/// export (docs/DESIGN-stellar-parity.md §1).
struct StellarWalletExportView: View {
    /// The account's Stellar wallet, as Manage Wallets shows it.
    let wallet: StellarAccountID
    @Environment(Session.self) private var session
    @Environment(\.stellarSession) private var stellar

    var body: some View {
        if session.account?.method == .meraPasskey {
            RecoveryPhraseView(stellarWallet: wallet)
        } else {
            List {
                if let stellar, stellar.canExportSecret {
                    StellarSecretKeySection(session: stellar)
                } else {
                    Section {
                        Label("Export in Secure View", systemImage: "lock.rectangle.on.rectangle")
                            .foregroundStyle(.secondary)
                    } header: {
                        Text("Private Key")
                    } footer: {
                        Paragraph("Key export for this wallet type isn't set up in this build yet.")
                    }
                    StellarKeyWarningSection(wallet: wallet)
                }
            }
            .navigationTitle(tr("Export Wallet"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// The account's Stellar secret key (S…), as Monad's key export reveals its key (WalletExportView): Face ID or the
/// passcode every time, whatever App Lock says (`LiteSession.revealSecret`, through the account's key provider), and
/// refused in Monad's words with no device passcode. It is shown, never copied (the Stellar screens put only addresses on
/// the pasteboard), hidden while the screen is recorded, and gone once the app leaves the foreground or the page closes.
/// For an account whose Stellar key is on this iPhone (`LiteSession.canExportSecret`).
struct StellarSecretKeySection: View {
    let session: LiteSession
    @Environment(\.scenePhase) private var scenePhase
    /// The secret key while it is shown.
    @State private var secret: String?
    /// The screen is being recorded, mirrored or AirPlayed: the key is hidden meanwhile.
    @State private var isCaptured = false
    @State private var revealing = false
    @State private var failure: String?

    var body: some View {
        Group {
            Section {
                if let secret {
                    // Hidden while the screen is being recorded or mirrored; no text selection, as Monad's key export: the
                    // system's Copy has no expiry and syncs to other devices.
                    (isCaptured ? Text("Hidden while the screen is being recorded") : Text(verbatim: secret))
                        .speechSpellsOutCharacters(!isCaptured)
                        .font(.footnote.monospaced())
                        .privacySensitive()
                        .padding(.vertical, 4)
                        .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in
                            isCaptured = UIScreen.main.isCaptured
                        }
                        .onAppear { isCaptured = UIScreen.main.isCaptured }
                    Button("Hide", systemImage: "eye.slash") { self.secret = nil }
                } else {
                    Button {
                        reveal()
                    } label: {
                        HStack {
                            Label {
                                Text("Show Stellar secret key", tableName: "StellarProfile", comment: "Button on the Stellar account page and in Manage Wallets › Export Wallet on Stellar: shows the account's Stellar secret key (S…), after Face ID or the passcode. Stellar is never translated")
                            } icon: {
                                Image(systemName: "key.horizontal")
                            }
                            Spacer()
                            if revealing { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(revealing)
                }
            } header: {
                Text("Private Key")
            } footer: {
                if let failure {
                    InlineError(message: failure)
                } else {
                    Paragraph(LocalizedStringResource("Import it into any Stellar wallet (Freighter, LOBSTR, xBull) to reach the same account.", table: "StellarProfile", comment: "Under Show Stellar secret key, on the Stellar account page and in Manage Wallets › Export Wallet on Stellar: the key opens the same account in another Stellar wallet app. Stellar, Freighter, LOBSTR and xBull are never translated"))
                }
            }
            StellarKeyWarningSection(wallet: session.address.flatMap(StellarAccountID.init))
        }
        // Never leave the key on screen once the app leaves the foreground (app-switcher snapshot, screen recording).
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { secret = nil }
        }
        .onDisappear { secret = nil }
    }

    private func reveal() {
        revealing = true
        failure = nil
        Task {
            switch await Self.reveal(session: session, canAuthenticateOwner: BiometricGate.canAuthenticateOwner) {
            case .shown(let key):
                secret = key
                Haptics.warning()
            case .refused(let why):
                failure = why
            }
            revealing = false
        }
    }
}

extension StellarSecretKeySection {
    /// What Show Stellar secret key came to.
    enum Reveal: Equatable {
        case shown(String)
        /// Why nothing is shown, in the app's language.
        case refused(String)
    }

    /// The secret key, as Monad's key export reveals its key (WalletExportView): always Face ID or the passcode, whatever
    /// App Lock says (`LiteSession.revealSecret`, through the account's key provider), and refused with Monad's words when
    /// the device has no passcode to ask for.
    @MainActor
    static func reveal(session: LiteSession, canAuthenticateOwner: Bool) async -> Reveal {
        guard canAuthenticateOwner else {
            return .refused(tr("Set a device passcode in iOS Settings to reveal your key — it protects the key if your phone is lost."))
        }
        do {
            let reason = liteTr(LocalizedStringResource("Show your Stellar secret key", table: "StellarProfile", comment: "The Face ID or passcode prompt before the Stellar account page or Manage Wallets › Export Wallet on Stellar shows the account's Stellar secret key. Stellar is never translated"))
            return .shown(try await session.revealSecret(reason: reason))
        } catch LiteSession.Failure.cancelled {
            let name = BiometricGate.typeName
            return .refused(tr("\(name) or your passcode is required to reveal your key."))
        } catch {
            return .refused(LiteErrorText.describe(error))
        }
    }
}

/// The warning under a Stellar wallet's key, as Monad's key export shows it under every wallet's (WalletExportView's
/// `warningSection`): its two lines, the second with Stellar's wallet apps, and the footer naming `wallet` (its G…
/// address), "your wallet" while none is known. On Stellar's Export Wallet, whoever holds the key, and the account page.
struct StellarKeyWarningSection: View {
    /// The wallet whose key it is.
    let wallet: StellarAccountID?

    var body: some View {
        Section {
            Label("Anyone with this key has full control of your funds. Never share it — DyorHQ support will never ask for it.", systemImage: "exclamationmark.triangle.fill")
                .font(.footnote).foregroundStyle(Color.attention)
            Label {
                Text(Self.trustedWallets)
            } icon: {
                Image(systemName: "hand.raised.fill")
            }
            .font(.footnote).foregroundStyle(.secondary)
        } footer: {
            if let short = wallet?.short {
                Paragraph("This is the key for \(short). Treat it like the keys to a safe.")
            } else {
                Paragraph("This is the key for your wallet. Treat it like the keys to a safe.")
            }
        }
    }

    /// The warning's second line, Monad's with Stellar's wallet apps.
    static var trustedWallets: LocalizedStringResource {
        LocalizedStringResource("Only enter it into a wallet you trust (Freighter, LOBSTR, xBull…). A hardware wallet is safest.", table: "StellarProfile", comment: "The warning under a Stellar wallet's key, in Manage Wallets › Export Wallet on Stellar and on the Stellar account page: import the secret key only into a trusted Stellar wallet app. Freighter, LOBSTR and xBull are never translated")
    }
}

/// The warning under the recovery phrase screen (`RecoveryPhraseView`) in the Stellar build, wherever it opens (Manage
/// Wallets › Export Recovery Phrase, Delete Account, the Monad wallet's Export Key): Monad's two lines and footer, said of
/// what is true here. The account's Stellar wallet is the words' SEP-5 account (m/44'/148'/0', `DyorHQLiteKeys.setupKey`),
/// so Import a wallet in DyorHQ opens that wallet, its address and what it holds, from them (`Session.importStellar`), as
/// a new imported account, not the passkey account itself: the text says the words open the Stellar wallet again, never
/// that they restore the DyorHQ account. No other wallet app is named: none is checked here to restore that wallet from
/// these words. Never Monad, never EVM wallet apps, never the 0x… address: the footer names `wallet`'s G… address when the
/// page is opened for it. `about(promptName:)` is the start section's footer.
struct StellarRecoveryPhraseWarning: View {
    /// The account's Stellar wallet, when the page is opened for it; nil otherwise.
    let wallet: StellarAccountID?

    var body: some View {
        Section {
            Label {
                Text(Self.fullControl)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .font(.footnote).foregroundStyle(Color.attention)
            Label {
                Text(Self.trustedWallets)
            } icon: {
                Image(systemName: "hand.raised.fill")
            }
            .font(.footnote).foregroundStyle(.secondary)
        } footer: {
            if let wallet {
                Paragraph("This is the phrase for \(wallet.short). DyorHQ never stores it.")
            } else {
                Paragraph("This is the phrase for your wallet. DyorHQ never stores it.")
            }
        }
    }

    /// The start section's footer: what the words open (this account's Stellar wallet, again in DyorHQ through Import a
    /// wallet), and that showing them asks for `promptName` (the passkey).
    static func about(promptName: String) -> LocalizedStringResource {
        LocalizedStringResource("Your passkey is this wallet's key. These 24 words are a second way in: they open this account's Stellar wallet (its address and what it holds) again in DyorHQ through Import a wallet, even without your passkey. Showing them always asks for \(promptName), and they hide after a minute unless you keep them showing.", table: "StellarProfile", comment: "The recovery phrase screen on Stellar, for an account that signs in with a DyorHQ passkey, above the button that shows the phrase: even without the passkey, the 24 words open this account's Stellar wallet (its address and the funds in it) again in the DyorHQ app, on its Import a wallet screen (named as that screen's title is translated). They bring back the Stellar wallet, not the passkey account itself. %@ is what showing them asks for (your passkey). DyorHQ and Stellar are never translated")
    }

    /// The warning's first line: Monad's, naming Stellar and every other network.
    static var fullControl: LocalizedStringResource {
        LocalizedStringResource("Anyone with these words has full control of your funds, on Stellar and on every other network. Never share them — DyorHQ support will never ask for them.", table: "StellarProfile", comment: "The recovery phrase screen on Stellar, for an account that signs in with a DyorHQ passkey: whoever has the 24 words controls the account's funds on Stellar and on any other blockchain network. Stellar and DyorHQ are never translated")
    }

    /// The warning's second line: Monad's, naming no wallet app (`StellarRecoveryPhraseWarning`).
    static var trustedWallets: LocalizedStringResource {
        LocalizedStringResource("Only enter them into DyorHQ or a wallet you trust. A hardware wallet is safest.", table: "StellarProfile", comment: "The recovery phrase screen on Stellar, for an account that signs in with a DyorHQ passkey: type the 24 words only into the DyorHQ app or another wallet the user trusts; a hardware wallet is the safest place. DyorHQ is never translated")
    }
}
#endif
