// Profile on Stellar (docs/DESIGN-stellar-parity.md §8.12.2, §8.12.3; decisions 6 and 7): Profile's address, Manage
// Wallets and the side menu show the account's Stellar wallet (a Privy account's too) and the pinned Stellar network, the
// account page's minimum balance is the server's figure, Show Stellar secret key always asks for the device owner
// whatever App Lock says (and says Monad's words with no passcode), Sign out of Stellar asks nothing and erases the
// session and the saved figures so the next switch only signs in, and Recent Activity lists the server's activity with
// each row's fee and payer, linking to StellarExpert, with "Sign in with your passkey" for a passkey account with no
// session; Export Wallet is Monad's for the Stellar wallet (a passkey account's recovery phrase speaks of its G… address
// and Stellar's wallet apps, and shows only when the words restore it; every key, Privy's too, has Monad's warning), and
// an imported account's texts never send the user to Monad's exported key alone, which brings back a phrase import's
// Monad wallet but not its Stellar wallet; then the source rules the Profile pieces keep.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import SwiftUI
import UIKit
import Vision
import XCTest

@MainActor
final class StellarProfileTests: XCTestCase {
    /// What the key providers asked for, counted.
    @MainActor
    final class Asked {
        /// The owner's prompts (Face ID or the passcode).
        var prompts = 0
        /// Whether a passcode is set, asked.
        var passcodeChecks = 0
        /// Passkey ceremonies.
        var ceremonies = 0
        /// The accounts the session told its host it signed out (`LiteSession.onSignOut`).
        var signedOut: [String] = []
    }

    private let owner = Address(data: Data(repeating: 4, count: 20))!

    override func setUp() {
        super.setUp()
        URLProtocol.registerClass(ProfileStub.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(ProfileStub.self)
        super.tearDown()
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    /// A seed account's provider, its owner checks counted.
    private func seedKeys(seed: [UInt8], address: String, allow: Bool = true, asked: Asked) -> GatedSeedKeyProvider {
        GatedSeedKeyProvider(
            address: address, methodLabel: "Email & Password", network: "testnet",
            seed: { seed },
            ownerCheck: StellarOwnerCheck(canAuthenticate: { asked.passcodeChecks += 1; return true },
                                          authenticate: { _ in asked.prompts += 1; return allow }))
    }

    private func newSeed() throws -> (seed: [UInt8], address: String) {
        let seed = (0..<32).map { _ in UInt8.random(in: 0...255) }
        return (seed, try StellarSigner(seed: seed).address)
    }

    /// An account set up on this iPhone (so a switch to Stellar is instant), forgotten when the test ends.
    private func setUpOnThisIPhone(_ address: String) {
        UserDefaults.standard.set(true, forKey: LiteSession.activatedKey(address))
        addTeardownBlock {
            StellarKeychain.erase(account: address)
            UserDefaults.standard.removeObject(forKey: LiteSession.activatedKey(address))
            UserDefaults.standard.removeObject(forKey: LiteSession.signedOutKey(address))
        }
    }

    private func temporarySaved() -> StellarSaved {
        let folder = FileManager.default.temporaryDirectory.appending(path: "stellar-profile-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return StellarSaved(screens: SavedScreens(directory: folder, build: "test"))
    }

    private struct Figure: Codable, Sendable, Equatable { let total: Double }

    // MARK: - The account page

    func testTheMinimumBalanceIsTheServersFigure() throws {
        func xlm(minBalance: String, subentries: Int, sponsored: Int) throws -> StellarXLMPosition {
            try decode(StellarXLMPosition.self, """
                {"balance": "100000000000", "minBalance": "\(minBalance)", "sellingLiabilities": "0", "spendable": "99985000000",
                 "baseReserve": "5000000", "reserves": {"base": 2, "subentries": \(subentries), "sponsoring": 0, "sponsored": \(sponsored)}}
                """)
        }
        typealias MinimumBalance = StellarAccountView.MinimumBalance
        // One enabled asset (USDC): 1.5 XLM, the server's figure, as Stellar counts it.
        let testnet = try XCTUnwrap(MinimumBalance(xlm: try xlm(minBalance: "15000000", subentries: 1, sponsored: 0), baseReserve: nil, mainnet: false))
        XCTAssertEqual(testnet.total, 15_000_000)
        XCTAssertEqual(StellarFormat.xlm(stroops: try XCTUnwrap(testnet.total)), "1.5 XLM")
        XCTAssertEqual(StellarFormat.units(testnet.account), "1", "the account's own two base reserves")
        XCTAssertEqual(StellarFormat.units(testnet.perAsset), "0.5", "each enabled asset's")
        XCTAssertNil(testnet.setUpByDyorHQ, "testnet: Friendbot funds the account, nothing is sponsored")

        // The server's figure, never one worked out here: whatever the ledger counts (offers, sponsorships) is in it.
        let odd = try XCTUnwrap(MinimumBalance(xlm: try xlm(minBalance: "25000000", subentries: 1, sponsored: 0), baseReserve: nil, mainnet: false))
        XCTAssertEqual(odd.total, 25_000_000)

        // A sponsored account on testnet still shows no sponsorship row; on mainnet it shows DyorHQ's part.
        XCTAssertNil(MinimumBalance(xlm: try xlm(minBalance: "15000000", subentries: 1, sponsored: 3), baseReserve: nil, mainnet: false)?.setUpByDyorHQ)
        let mainnet = try XCTUnwrap(MinimumBalance(xlm: try xlm(minBalance: "15000000", subentries: 1, sponsored: 3), baseReserve: nil, mainnet: true))
        XCTAssertEqual(mainnet.setUpByDyorHQ, 15_000_000)
        XCTAssertNil(MinimumBalance(xlm: try xlm(minBalance: "15000000", subentries: 1, sponsored: 0), baseReserve: nil, mainnet: true)?.setUpByDyorHQ)

        // Before the account is read: no figure (the row waits), the footer from the network's base reserve.
        let unread = try XCTUnwrap(MinimumBalance(xlm: nil, baseReserve: 5_000_000, mainnet: false))
        XCTAssertNil(unread.total)
        XCTAssertEqual(unread.account, 10_000_000)
        XCTAssertEqual(unread.perAsset, 5_000_000)
        XCTAssertNil(MinimumBalance(xlm: nil, baseReserve: nil, mainnet: false), "nothing read at all: no footer")
    }

    func testShowingTheSecretKeyAlwaysAsks() async throws {
        let (seed, address) = try newSeed()
        do {
            let asked = Asked()
            let session = LiteSession(env: ProfileServer.unusedEnv, stellarAddress: address,
                                      keys: seedKeys(seed: seed, address: address, asked: asked))
            XCTAssertTrue(session.canExportSecret, "a seed account's key is on this iPhone")
            let shown = await StellarSecretKeySection.reveal(session: session, canAuthenticateOwner: true)
            XCTAssertEqual(shown, .shown(try StellarSigner(seed: seed).secret))
            XCTAssertEqual(asked.prompts, 1, "Face ID or the passcode, whatever App Lock says")
        }

        // A cancelled prompt shows nothing, and says so as Monad's key export does.
        let refused = Asked()
        let session = LiteSession(env: ProfileServer.unusedEnv, stellarAddress: address,
                                  keys: seedKeys(seed: seed, address: address, allow: false, asked: refused))
        let cancelled = await StellarSecretKeySection.reveal(session: session, canAuthenticateOwner: true)
        XCTAssertEqual(cancelled, .refused("\(BiometricGate.typeName) or your passcode is required to reveal your key."))
        XCTAssertEqual(refused.prompts, 1)

        // No device passcode: nothing to ask, so nothing is shown, in Monad's words, and the key is never read.
        let none = Asked()
        let noPasscode = LiteSession(env: ProfileServer.unusedEnv, stellarAddress: address,
                                     keys: seedKeys(seed: seed, address: address, asked: none))
        let outcome = await StellarSecretKeySection.reveal(session: noPasscode, canAuthenticateOwner: false)
        XCTAssertEqual(outcome, .refused("Set a device passcode in iOS Settings to reveal your key — it protects the key if your phone is lost."))
        XCTAssertEqual(none.prompts, 0)

        // A passkey account has no secret key to show: the page has no such row.
        let passkey = LiteSession(env: ProfileServer.unusedEnv, stellarAddress: address,
                                  keys: PhraseKeyProvider(address: address, methodLabel: "Passkey") { _ in "" })
        XCTAssertFalse(passkey.canExportSecret)
    }

    func testSignOutOfStellarAsksNothingErasesTheSessionAndFiguresAndTheNextSwitchOnlySignsIn() async throws {
        let server = ProfileServer()
        defer { server.stop() }
        let (seed, address) = try newSeed()
        setUpOnThisIPhone(address)
        let asked = Asked()
        let session = LiteSession(env: server.env, stellarAddress: address,
                                  keys: seedKeys(seed: seed, address: address, asked: asked))
        session.onSignOut = { asked.signedOut.append($0) }

        // A cold launch on Stellar: ready at once, then signed in silently.
        XCTAssertEqual(session.plan(), .instant)
        await session.resumeAtLaunch()
        XCTAssertEqual(session.home, .ready)
        XCTAssertEqual(session.access, .session)
        XCTAssertEqual(StellarKeychain.refreshToken(account: address, network: "testnet")?.token, "lrt_1", "the session is kept on this iPhone")
        let saved = temporarySaved()
        saved.save(Figure(total: 31.68), .home, owner: owner, savedAt: Date(), epoch: saved.epoch(for: owner))
        for _ in 0..<300 {
            if saved.load(Figure.self, .home, owner: owner) != nil { break }
            try await Task.sleep(for: .milliseconds(10)) // saves are written off the main thread
        }
        XCTAssertEqual(saved.load(Figure.self, .home, owner: owner)?.value, Figure(total: 31.68))

        await StellarAccountView.signOut(session: session, owner: owner, saved: saved)

        XCTAssertEqual(asked.prompts, 0, "signing out asks nothing")
        XCTAssertEqual(asked.passcodeChecks, 0)
        XCTAssertEqual(server.revoked, ["lrt_1"], "the refresh token's family is revoked")
        XCTAssertNil(StellarKeychain.refreshToken(account: address, network: "testnet"), "the saved session is erased")
        XCTAssertNil(saved.load(Figure.self, .home, owner: owner), "and the Stellar figures saved for the account")
        XCTAssertEqual(asked.signedOut, [address], "the host is told")
        XCTAssertNil(session.store)
        XCTAssertEqual(session.access, .publicView)
        XCTAssertEqual(session.plan(), .setup([.signIn]), "the next switch shows only the Sign in step")
        XCTAssertTrue(session.canSign, "the Stellar key stays where the account keeps it")
        XCTAssertTrue(session.canExportSecret)
    }

    // MARK: - Recent Activity

    func testRecentActivityListsTheServersActivityWithFeePayerAndExplorerLinks() async throws {
        let server = ProfileServer()
        defer { server.stop() }
        let (seed, address) = try newSeed()
        setUpOnThisIPhone(address)
        let asked = Asked()
        let session = LiteSession(env: server.env, stellarAddress: address,
                                  keys: seedKeys(seed: seed, address: address, asked: asked))
        await session.resumeAtLaunch()
        let store = try XCTUnwrap(session.store)
        XCTAssertEqual(StellarRecentActivityView.listing(status: store.status(.activity), hasItems: !store.activity.isEmpty, reading: false, failure: nil),
                       .loading, "before the first read: Loading activity…, never No Activity Yet")

        await store.refreshActivity()
        XCTAssertEqual(store.status(.activity), .read)
        XCTAssertEqual(store.activity.map(\.kind), ["swap", "activate"], "the server's order: newest first")
        XCTAssertEqual(StellarRecentActivityView.listing(status: store.status(.activity), hasItems: true, reading: false, failure: store.lastError),
                       .list(warning: nil))

        // Each row's fee and who paid it, and its transaction on StellarExpert, on the pinned network.
        let swap = StellarActivityPresenter.present(store.activity[0])
        XCTAssertEqual(swap.feeStroops, 154_000)
        XCTAssertFalse(swap.paidByDyorHQ)
        XCTAssertEqual(StellarFormat.xlm(stroops: try XCTUnwrap(swap.feeStroops)), "0.0154 XLM")
        let setup = StellarActivityPresenter.present(store.activity[1])
        XCTAssertTrue(setup.paidByDyorHQ, "the setup's fee: Fee paid by DyorHQ")
        XCTAssertNil(setup.feeStroops)
        let page = try XCTUnwrap(store.activity[0].hash.flatMap { StellarExplorer.transaction($0, network: .testnet) })
        XCTAssertEqual(page.absoluteString, "https://stellar.expert/explorer/testnet/tx/\(ProfileServer.swapHash)")
        let history = try XCTUnwrap(StellarAccountID(address)?.explorerURL(network: .testnet))
        XCTAssertEqual(history.absoluteString, "https://stellar.expert/explorer/testnet/account/\(address)", "Open full history on StellarExpert")
        // A row sent and not seen confirmed yet, or failed, says so as Monad's pending rows do.
        XCTAssertEqual(StellarActivityRow.symbol(status: "pending"), "clock")
        XCTAssertEqual(StellarActivityRow.symbol(status: "failed"), "xmark.circle")
        XCTAssertNil(StellarActivityRow.symbol(status: "success"))
        XCTAssertEqual(asked.prompts, 0, "reading the activity never prompts")
    }

    func testRecentActivityStates() {
        typealias Feed = StellarRecentActivityView
        XCTAssertEqual(Feed.listing(status: .unread, hasItems: false, reading: false, failure: nil), .loading)
        XCTAssertEqual(Feed.listing(status: .read, hasItems: false, reading: true, failure: nil), .loading, "a read under way")
        XCTAssertEqual(Feed.listing(status: .read, hasItems: false, reading: false, failure: nil), .empty, "No Activity Yet, with Start Trading")
        XCTAssertEqual(Feed.listing(status: .failed, hasItems: false, reading: false, failure: "No connection."), .failed("No connection."),
                       "the error with Retry, never No Activity Yet")
        XCTAssertEqual(Feed.listing(status: .failed, hasItems: false, reading: false, failure: nil),
                       .failed("Your Stellar activity couldn't be read just now. Pull to refresh."))
        XCTAssertEqual(Feed.listing(status: .failed, hasItems: true, reading: false, failure: "No connection."), .list(warning: "No connection."),
                       "the rows read before stay, under what went wrong")
        XCTAssertEqual(Feed.listing(status: .read, hasItems: true, reading: true, failure: nil), .list(warning: nil), "a pull keeps the rows")
        // Decision 6: a passkey account with no session gets the sign-in row, never a locked state.
        XCTAssertEqual(Feed.listing(status: .needsSignIn, hasItems: false, reading: false, failure: nil), .signIn)
        XCTAssertEqual(Feed.listing(status: .needsSignIn, hasItems: true, reading: false, failure: nil), .signIn)
    }

    func testAPasskeyAccountWithNoSessionSeesTheSignInRowAndNothingAsks() async throws {
        let server = ProfileServer()
        defer { server.stop() }
        let (_, address) = try newSeed()
        setUpOnThisIPhone(address)
        let asked = Asked()
        let keys = PhraseKeyProvider(address: address, methodLabel: "Passkey") { _ in
            await MainActor.run { asked.ceremonies += 1 }
            throw LiteSession.Failure.cancelled
        }
        let session = LiteSession(env: server.env, stellarAddress: address, keys: keys)
        await session.resumeAtLaunch()
        XCTAssertEqual(session.home, .ready, "viewing Stellar needs no session (decision 6)")
        let store = try XCTUnwrap(session.store)
        await store.refreshActivity()
        XCTAssertEqual(store.status(.activity), .needsSignIn)
        XCTAssertEqual(StellarRecentActivityView.listing(status: store.status(.activity), hasItems: !store.activity.isEmpty, reading: false, failure: store.lastError),
                       .signIn)
        XCTAssertEqual(asked.ceremonies, 0, "nothing prompts until Sign in with your passkey is tapped")
        XCTAssertEqual(server.activityReads, 0, "the activity isn't asked for with no session")
    }

    // MARK: - Source rules

    /// The Profile pieces' sources, read from this checkout: the account page, Recent Activity, Profile's Stellar rows and
    /// the Stellar extension of ProfileView.
    private func profileSources() throws -> [(name: String, text: String)] {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarProfileTests.swift → Tests → Internal → ios
        let lite = ios.appendingPathComponent("DyorHQ/Lite")
        var sources = try ["Profile/StellarAccountView.swift", "Profile/StellarManageWalletsView.swift", "Profile/StellarRecentActivityView.swift",
                           "StellarProfile.swift"].map {
            ($0, try String(contentsOf: lite.appendingPathComponent($0), encoding: .utf8))
        }
        let profile = try String(contentsOf: ios.appendingPathComponent("DyorHQ/Profile/ProfileView.swift"), encoding: .utf8)
        let start = try XCTUnwrap(profile.range(of: "#if STELLAR_LITE\n\nextension ProfileView {"))
        let end = try XCTUnwrap(profile.range(of: "#endif", range: start.upperBound..<profile.endIndex))
        sources.append(("ProfileView.swift (Stellar extension)", String(profile[start.lowerBound..<end.upperBound])))
        return sources
    }

    func testTheProfilePiecesAreMonadsWithNoSeamNoLegacyScreenAndNoFaucet() throws {
        for (name, text) in try profileSources() {
            for gone in ["SEAM(", "LiteLegacyScreens", "LiteAccountView", "LiteDepositSheet", "LiteWithdrawSheet", "liteStyle", "LiteStyle",
                         "LiteChrome", "Reserves paid by DyorHQ", "faucet", "Friendbot", "Fund with", "Add cash", "Cash out",
                         "unlock", "Unlock", "env.history", "confirmationDialog",
                         // No Learn more: the docs have no Stellar pages (docs/DESIGN-stellar-parity.md §1, §12 rule 6).
                         "LearnMoreLink", "DocsLinks", "dyorhq.gitbook.io"] {
                XCTAssertFalse(text.contains(gone), "\(name): \(gone)")
            }
        }
        let account = try XCTUnwrap(try profileSources().first { $0.name == "Profile/StellarAccountView.swift" }).text
        let wallets = try XCTUnwrap(try profileSources().first { $0.name == "Profile/StellarManageWalletsView.swift" }).text
        XCTAssertTrue(wallets.contains("session.revealSecret(reason:"), "the secret key only through the session")
        XCTAssertTrue(account.contains("StellarSecretKeySection(session: session)"), "the account page shows it as Export Wallet does")
        XCTAssertTrue(account.contains("await session.signOut()"))
        let wallet = try XCTUnwrap(try profileSources().last).text
        XCTAssertTrue(wallet.contains("NavigationLink { StellarRecentActivityView() }"), "Profile › Wallet's Recent Activity on Stellar")
        XCTAssertTrue(wallet.contains(#"LabeledContent("RPC", value: StellarAccountRow.rpcHost)"#), "the pinned phone RPC's host")
    }

    func testPasteboardDefaultsAndCoinValueRules() throws {
        let coinValue = try NSRegularExpression(pattern: #"priceNumber|LaunchpadMath\.marketCap\(|\b(launch|\$0|\$1)\.(price|marketCap)\b"#)
        for (name, text) in try profileSources() {
            XCTAssertNil(coinValue.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), name)
            XCTAssertFalse(text.contains("UIPasteboard"), "\(name): only StellarAccountID copies (the address's checksummed StrKey)")
            XCTAssertFalse(text.contains("UserDefaults"), name)
        }
    }

    func testTheRPCRowIsThePinnedOne() {
        XCTAssertEqual(StellarAccountRow.rpcHost, LiteGate.pinned.rpcURL.host())
        XCTAssertFalse(StellarAccountRow.rpcHost.isEmpty)
    }

    // MARK: - Manage Wallets and the account's address on Stellar

    /// On Stellar, Profile › Manage Wallets is Monad's screen for the account's Stellar wallet, never the Monad wallet's
    /// (the owner's report: "Network details for Monad … EVM address instead of Stellar address"); Profile's header and the
    /// side menu's account row show the Stellar address too. Monad's rows stay build 23's.
    func testOnStellarManageWalletsProfilesHeaderAndTheMenuShowTheStellarWallet() throws {
        let sources = try profileSources()
        let profile = try XCTUnwrap(sources.last).text
        XCTAssertTrue(profile.contains("NavigationLink { StellarManageWalletsView() }"), "Manage Wallets on Stellar")
        XCTAssertFalse(profile.contains("NavigationLink { ManageWalletsView() }"), "never Monad's: the app is Stellar's only")
        XCTAssertTrue(profile.contains("StellarAddressRow(title: \"Address\", address: wallet)"), "the header's address on Stellar")

        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarProfileTests.swift → Tests → Internal → ios
        let whole = try String(contentsOf: ios.appendingPathComponent("DyorHQ/Profile/ProfileView.swift"), encoding: .utf8)
        XCTAssertTrue(Self.contains(whole, lines: ["#if STELLAR_LITE", "manageWalletsRow", "#else",
                                                   #"NavigationLink { ManageWalletsView() } label: { SettingsRow("Manage Wallets", symbol: "wallet.bifold", tint: .accent) }"#,
                                                   "#endif"]),
                      "Profile's Settings row follows the network, build 23's in the #else")
        XCTAssertTrue(Self.contains(whole, lines: ["#if STELLAR_LITE", "addressRow(account)", "#else",
                                                   #"AddressRow(title: "Address", address: account.address)"#, "#endif"]),
                      "Profile's header follows the network, build 23's in the #else")
        XCTAssertTrue(Self.contains(whole, lines: ["#if STELLAR_LITE", "Text(headerName(account)).font(.title3.weight(.semibold))", "#else",
                                                   "Text(social.profile?.display_name ?? account.label ?? account.address.short).font(.title3.weight(.semibold))",
                                                   "#endif"]),
                      "the header's name, when it is the address, too")
        XCTAssertTrue(profile.contains("if let stellar = account.stellar, let id = StellarAccountID(stellar) { return id }"),
                      "the account's own Stellar address first (`Session.Account.stellar`)")
        let menu = try String(contentsOf: ios.appendingPathComponent("DyorHQ/Menu/SideMenuView.swift"), encoding: .utf8)
        let menuStellar = try XCTUnwrap(menu.range(of: "private var shortAddress: String? {"))
        XCTAssertTrue(menu[menuStellar.upperBound...].prefix(400).contains("StellarAccountID.wallet(of: owner, session: stellar)"))
        XCTAssertTrue(menu.contains("return shortAddress ?? tr(\"Not signed in\")"))
        XCTAssertTrue(menu.contains("let short = shortAddress ?? \"\""), "never the Monad address")
        XCTAssertTrue(menu[menuStellar.upperBound...].prefix(200).contains("session.account?.stellar"))

        let wallets = try XCTUnwrap(sources.first { $0.name == "Profile/StellarManageWalletsView.swift" }).text
        for monad in ["Monad.explorerAddress", "Monadscan", "Chain ID", "\"143\"", "env.config.rpcURL", "account.address.checksummed",
                      "AddressRow(title: \"Address\", address: account.address)", "{ WalletExportView() }", "MeraSessionSection"] {
            XCTAssertFalse(wallets.contains(monad), monad)
        }
        for stellar in ["StellarAddressRow(title: \"Address\", address: wallet)", "wallet.explorerURL()", "wallet.copy()",
                        "StellarWalletExportView(wallet: wallet)", "StellarChain.chainLabel", "network.passphrase", "network.rpcHost",
                        "network.horizonHost", "RecoveryPhraseView(stellarWallet: wallet)", "StellarSecretKeySection(session: stellar)"] {
            XCTAssertTrue(wallets.contains(stellar), stellar)
        }
        XCTAssertFalse(wallets.contains("RecoveryPhraseView()"), "never Monad's page as it is: it speaks of the Monad wallet")
    }

    func testManageWalletsNetworkRowsAreThePinnedNetwork() throws {
        typealias Network = StellarManageWalletsView.Network
        let testnet = Network(pinned: .testnet)
        XCTAssertEqual(testnet.passphrase, "Test SDF Network ; September 2015")
        XCTAssertEqual(testnet.rpcHost, "soroban-testnet.stellar.org")
        XCTAssertEqual(testnet.horizonHost, "horizon-testnet.stellar.org")
        XCTAssertEqual(Network.pinned, Network(pinned: LiteGate.pinned), "the build's pins, never the server's config")
        XCTAssertEqual(StellarAccountRow.rpcHost, Network.pinned.rpcHost, "Profile › Network's RPC row says the same")

        let mainnet = Network(pinned: PinnedContracts(network: .mainnet, sponsor: "", launchTokenWasmHash: "", roles: [:], setupAsset: "",
                                                      feePolicy: FeePolicy(maxFee: 6_000_000, maxInclusionFeePerOp: 10_000),
                                                      rpcURL: try XCTUnwrap(URL(string: "https://rpc.mainnet.example/soroban"))))
        XCTAssertEqual(mainnet.passphrase, "Public Global Stellar Network ; September 2015")
        XCTAssertEqual(mainnet.rpcHost, "rpc.mainnet.example")
        XCTAssertEqual(mainnet.horizonHost, "horizon.stellar.org")
        XCTAssertEqual(StellarChain.chainLabel, LiteGate.isTestnet ? "Stellar testnet" : "Stellar")
    }

    /// The wallet Profile shows on Stellar: the session's address (a seed account's, a passkey account's, the Privy wallet a
    /// Privy account's session signs with), else the one this iPhone stored for the account; never the Monad address.
    func testTheWalletShownIsTheAccountsStellarWalletIncludingAPrivyAccounts() throws {
        let owner = try XCTUnwrap(Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) })))
        addTeardownBlock { DyorHQLiteKeys.forget(evm: owner) }
        let (seed, address) = try newSeed()
        XCTAssertNil(StellarAccountID.wallet(of: owner, session: nil), "nothing before the account has one")

        DyorHQLiteKeys.store(address, for: owner)
        XCTAssertEqual(StellarAccountID.wallet(of: owner, session: nil)?.checksummed, address, "the one stored for the account")

        // A Privy account: its wallet is the one its session signs with, whose key stays with Privy (nothing to export).
        let privySigner = try StellarSigner(seed: (0..<32).map { _ in UInt8.random(in: 0...255) })
        let privy = LiteSession(env: ProfileServer.unusedEnv, stellarAddress: nil,
                                keys: RemoteKeyProvider(signer: privySigner, methodLabel: "Google", owner: LiteOwnerCheck(canAuthenticate: { true }, authenticate: { _ in })))
        XCTAssertEqual(StellarAccountID.wallet(of: owner, session: privy)?.checksummed, privySigner.address, "the session's wallet first")
        XCTAssertFalse(privy.canExportSecret, "Export Wallet says Privy holds it")

        let asked = Asked()
        let seedSession = LiteSession(env: ProfileServer.unusedEnv, stellarAddress: address,
                                      keys: seedKeys(seed: seed, address: address, asked: asked))
        let shown = try XCTUnwrap(StellarAccountID.wallet(of: owner, session: seedSession))
        XCTAssertEqual(shown.kind, .account)
        XCTAssertEqual(shown.checksummed, address)
        XCTAssertNotEqual(shown.short, owner.short, "never the Monad address")
        XCTAssertEqual(shown.explorerURL(network: .testnet)?.absoluteString, "https://stellar.expert/explorer/testnet/account/\(address)",
                       "View on StellarExpert")
        XCTAssertEqual(asked.prompts, 0, "showing the wallet asks nothing")
    }

    func testManageWalletsSaysHowEachKindOfAccountKeepsItsStellarKey() {
        typealias Wallets = StellarManageWalletsView
        for method: Session.Method in [.apple, .google, .email, .passkey] {
            XCTAssertEqual(Wallets.walletNote(method), "This is a Privy wallet on Stellar, secured by your \(method.title) sign-in. The same sign-in opens it on any device. DyorHQ never holds your keys.")
            XCTAssertEqual(Wallets.exportNote(method), "Your Stellar wallet's key is held by Privy, not DyorHQ.")
        }
        for method: Session.Method in [.emailPassword, .imported] {
            XCTAssertEqual(Wallets.walletNote(method), "This Stellar wallet was created on this device and is secured by your \(method.title) account. DyorHQ never holds your keys.")
        }
        XCTAssertEqual(Wallets.exportNote(.emailPassword), "Reveal this Stellar wallet's secret key to back it up or move it to another Stellar wallet. The key never leaves your device.")
        // An imported account's Stellar key comes from what was imported, which alone brings it back in DyorHQ; the secret
        // key is its backup (testAnImportedPhrasesStellarWalletComesBackOnlyFromThePhrase).
        XCTAssertEqual(Wallets.exportNote(.imported), "Reveal this Stellar wallet's secret key to back it up or move it to another Stellar wallet. The key never leaves your device. Only the recovery phrase or private key you imported brings this wallet back in DyorHQ.")
        XCTAssertEqual(Wallets.exportNote(.meraPasskey), "Show the 24-word recovery phrase your passkey derives. It also restores this Stellar wallet in Freighter, LOBSTR or xBull, without the passkey. It asks for your passkey every time and is never stored.")
        XCTAssertNotNil(Wallets.walletNote(.meraPasskey))
        XCTAssertNil(Wallets.walletNote(.watchOnly))
        XCTAssertNil(Wallets.exportNote(.watchOnly))
    }

    // MARK: - Export on Stellar: a passkey account's recovery phrase, the secret key, and signing out

    /// 24 new words, as a passkey's recovery phrase is, and their SEP-5 account (m/44'/148'/0'), the Stellar wallet a
    /// passkey account's setup stores (`DyorHQLiteKeys.setupKey`).
    private func newPhrase() throws -> (words: [String], wallet: StellarAccountID) {
        let phrase = try XCTUnwrap(Mnemonic.phrase(entropy: (0..<32).map { _ in UInt8.random(in: 0...255) }))
        let wallet = try XCTUnwrap(StellarAccountID(try StellarDerivation.sep5(mnemonic: phrase).address))
        return (phrase.split(separator: " ").map(String.init), wallet)
    }

    /// Stellar's Export Recovery Phrase is Monad's page said of what is true on Stellar: its footer names the G… address,
    /// and its lines say the words open this account's Stellar wallet again in DyorHQ through Import a wallet (a new
    /// imported account with that wallet, never the passkey account itself, so never that they restore the DyorHQ
    /// account). They name no Monad and no wallet app (no EVM wallet, nor a Stellar one: nothing here checks that another
    /// app restores the wallet from these words), and never the Monad wallet's address (the owner's report: "EVM address
    /// instead of Stellar address"), though the session has one. Opened without a Stellar wallet (Delete Account before
    /// this iPhone has the account's Stellar address, the Monad wallet's Export Key), the Stellar build's page says the
    /// same, its footer naming no address.
    func testOnStellarAPasskeyAccountsRecoveryPhraseSpeaksOfItsStellarWallet() async throws {
        let wallet = try XCTUnwrap(StellarAccountID(Self.shownWallet))
        let session = try sessionWithAnAddress()
        // The session's 0x… address as Vision reads it: its short form after "0x", which Vision may read "Ox".
        let monadAddress = String(try XCTUnwrap(session.address).short.dropFirst(2))
        let lines = ["again in DyorHQ through Import a wallet, even without your passkey.",
                     "full control of your funds, on Stellar and on every other network.",
                     "Only enter them into DyorHQ or a wallet you trust. A hardware wallet is safest."]
        let never = ["Monad", "MetaMask", "Rabby", "OKX", "Freighter", "LOBSTR", "xBull", "0x", "Ox", monadAddress, String(monadAddress.suffix(4)),
                     "DyorHQ account", "restore this"]

        let stellar = try await screenText(NavigationStack { RecoveryPhraseView(stellarWallet: wallet) }.environment(session))
        for line in lines + ["This is the phrase for \(wallet.short). DyorHQ never stores it."] {
            XCTAssertTrue(stellar.contains(line), "shows: \(line)\nshown: \(stellar)")
        }
        for monad in never + ["for your wallet"] {
            XCTAssertFalse(stellar.contains(monad), "never on Stellar: \(monad)\nshown: \(stellar)")
        }
        XCTAssertEqual(liteTr(StellarRecoveryPhraseWarning.trustedWallets), "Only enter them into DyorHQ or a wallet you trust. A hardware wallet is safest.")
        XCTAssertEqual(liteTr(StellarRecoveryPhraseWarning.fullControl), "Anyone with these words has full control of your funds, on Stellar and on every other network. Never share them — DyorHQ support will never ask for them.")
        XCTAssertEqual(liteTr(StellarRecoveryPhraseWarning.about(promptName: "your passkey")), "Your passkey is this wallet's key. These 24 words are a second way in: they open this account's Stellar wallet (its address and what it holds) again in DyorHQ through Import a wallet, even without your passkey. Showing them always asks for your passkey, and they hide after a minute unless you keep them showing.")

        // Without a Stellar wallet, the Stellar build's page says the same, never Monad's words or its 0x… address.
        let unnamed = try await screenText(NavigationStack { RecoveryPhraseView() }.environment(session))
        for line in lines + ["This is the phrase for your wallet. DyorHQ never stores it."] {
            XCTAssertTrue(unnamed.contains(line), "shows: \(line)\nshown: \(unnamed)")
        }
        for monad in never {
            XCTAssertFalse(unnamed.contains(monad), "never on Stellar: \(monad)\nshown: \(unnamed)")
        }
    }

    /// The Stellar build's recovery phrase page names no Monad and no wallet app other than DyorHQ (no MetaMask, Rabby or
    /// OKX) in any of the five languages, and each of its texts is in all five: every key the page writes in that build,
    /// read from its code (Monad's warning and footer, written outside `#if STELLAR_LITE` so their keys stay in use, are
    /// left out, and the build never shows them), and Stellar's warning and footers. The Stellar warning's own text speaks
    /// Korean in the app's friendly tone.
    func testOnStellarTheRecoveryPhrasePageNamesNoMonadOrOtherWalletInAnyLanguage() throws {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarProfileTests.swift → Tests → Internal → ios
        func source(_ path: String) throws -> String { try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8) }
        /// `text` without the declaration that starts with `declaration`, up to its closing brace at the type's indentation.
        func removing(_ declaration: String, from text: String) throws -> String {
            let start = try XCTUnwrap(text.range(of: declaration), declaration)
            let end = try XCTUnwrap(text.range(of: "\n    }\n", range: start.upperBound..<text.endIndex), declaration)
            return String(text[..<start.lowerBound] + text[end.upperBound...])
        }
        var page = StellarPublicProfileTests.stellarCode(try source("DyorHQ/Wallet/Mera/RecoveryPhraseView.swift"))
        page = try removing("    private var warningSection: some View {", from: page)
        page = try removing("    private var monadAbout: some View {", from: page)
        for monad in ["warningSection", "monadAbout"] {
            XCTAssertFalse(page.contains(monad), "\(monad): Monad's, never shown in the Stellar build")
        }
        XCTAssertTrue(page.contains("StellarRecoveryPhraseWarning(wallet: stellarWallet)"))
        XCTAssertTrue(page.contains("else { Paragraph(StellarRecoveryPhraseWarning.about(promptName: BiometricGate.promptName)) }"))
        let wallets = try source("DyorHQ/Lite/Profile/StellarManageWalletsView.swift")
        let warning = try XCTUnwrap(wallets.components(separatedBy: "struct StellarRecoveryPhraseWarning: View {").dropFirst().first?
            .components(separatedBy: "\n}\n").first, "StellarRecoveryPhraseWarning")

        var catalogs: [String: [String: Any]] = [:]
        for (table, path) in [("Localizable", "DyorHQ/Resources/Localizable.xcstrings"), ("StellarProfile", "Internal/Resources/StellarProfile.xcstrings")] {
            let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: ios.appendingPathComponent(path))) as? [String: Any])
            catalogs[table] = try XCTUnwrap(catalog["strings"] as? [String: Any])
        }
        let literal = try NSRegularExpression(pattern: #""((?:[^"\\]|\\.)*)""#)
        let named = try NSRegularExpression(pattern: #"(?<![A-Za-z])MON(?![A-Za-z])|Monad|MetaMask|Rabby|OKX|EVM|Freighter|LOBSTR|xBull"#)
        let formal = try NSRegularExpression(pattern: #"십시오|니다(?=$|[\s.!?:(])"#)
        var checked: [String: Int] = [:]
        for code in [page, warning] {
            for match in literal.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
                guard let range = Range(match.range(at: 1), in: code) else { continue }
                for table in ["Localizable", "StellarProfile"] {
                    // An interpolation is a %@ in the key, or a %lld for a whole number.
                    let found = ["%@", "%lld"].lazy.compactMap { specifier -> (String, [String: Any])? in
                        let key = Self.catalogKey(String(code[range]), specifier: specifier)
                        return (catalogs[table]?[key] as? [String: Any]).map { (key, $0) }
                    }.first
                    guard let found else { continue }
                    let (key, entry) = found
                    checked[table, default: 0] += 1
                    var values = ["en": key]
                    for (language, localization) in entry["localizations"] as? [String: Any] ?? [:] {
                        // A plain value, or each of a plural's or a device's variants.
                        func units(_ node: Any?) -> [String] {
                            guard let node = node as? [String: Any] else { return [] }
                            if let value = (node["stringUnit"] as? [String: Any])?["value"] as? String { return [value] }
                            return (node["variations"] as? [String: Any] ?? [:]).values.flatMap { axis in
                                (axis as? [String: Any] ?? [:]).values.flatMap { units($0) }
                            }
                        }
                        let found = units(localization)
                        if !found.isEmpty { values[language] = found.sorted().joined(separator: "\n") }
                    }
                    for language in ["en", "es", "fr", "ko", "zh-Hans"] {
                        let value = try XCTUnwrap(values[language], "\(key) [\(language)]")
                        XCTAssertFalse(value.isEmpty, "\(key) [\(language)]")
                        XCTAssertNil(named.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)), "\(key) [\(language)]: \(value)")
                    }
                    if table == "StellarProfile", let ko = values["ko"] {
                        XCTAssertNil(formal.firstMatch(in: ko, range: NSRange(ko.startIndex..., in: ko)), "\(key) [ko]: \(ko)")
                    }
                }
            }
        }
        XCTAssertEqual(checked["StellarProfile"], 3, "Stellar's three lines: what the words restore, who controls the funds, where to enter them")
        XCTAssertGreaterThanOrEqual(checked["Localizable", default: 0], 20, "the page's own text and its footers: \(checked)")
    }

    /// The catalog key a Swift literal names: each interpolation `specifier`, escaped quotes as quotes.
    private static func catalogKey(_ literal: String, specifier: String) -> String {
        var key = ""
        var rest = Substring(literal)
        while let start = rest.range(of: #"\("#) {
            key += rest[..<start.lowerBound]
            var depth = 1
            var index = start.upperBound
            while index < rest.endIndex, depth > 0 {
                if rest[index] == "(" { depth += 1 } else if rest[index] == ")" { depth -= 1 }
                index = rest.index(after: index)
            }
            key += specifier
            rest = rest[index...]
        }
        return (key + rest).replacingOccurrences(of: #"\""#, with: "\"")
    }

    /// A session with an account's address, as a signed-in one has (a watched address: the session's only way in without a
    /// key), and nothing of it left once the test ends. The address is one Vision reads without doubt in its short form.
    private func sessionWithAnAddress() throws -> Session {
        let watched = WatchOnlyStore.load()
        addTeardownBlock {
            if let watched { WatchOnlyStore.save(watched) } else { WatchOnlyStore.clear() }
        }
        let session = Session(config: .current, backend: SocialSession(config: .current))
        session.watch(try XCTUnwrap(Address("0x7a6b5c4d3e2f1a0b9c8d7e6f5a4b3c2d1e0f9a8b")))
        return session
    }

    /// The words show on Stellar only when they restore the Stellar wallet the page names (their SEP-5 account), as Monad's
    /// show only when they derive the Monad address (`MeraSession.revealPhrase`).
    func testTheRecoveryPhraseShowsOnStellarOnlyWhenItRestoresTheStellarWalletOnScreen() throws {
        let (words, wallet) = try newPhrase()
        XCTAssertEqual(words.count, 24)
        XCTAssertTrue(wallet.isRestored(byPhrase: words))
        XCTAssertFalse(try newPhrase().wallet.isRestored(byPhrase: words), "another wallet")
        XCTAssertFalse(wallet.isRestored(byPhrase: try newPhrase().words), "other words")
        XCTAssertFalse(wallet.isRestored(byPhrase: Array(words.dropLast())), "words missing")
        XCTAssertFalse(wallet.isRestored(byPhrase: []))
        // The account the words make with a passphrase, or at another index, isn't the wallet a passkey account's setup stores.
        let phrase = words.joined(separator: " ")
        XCTAssertFalse(try XCTUnwrap(StellarAccountID(try StellarDerivation.sep5(mnemonic: phrase, index: 1).address)).isRestored(byPhrase: words))
        XCTAssertFalse(try XCTUnwrap(StellarAccountID(try StellarDerivation.sep5(mnemonic: phrase, passphrase: "x").address)).isRestored(byPhrase: words))

        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarProfileTests.swift → Tests → Internal → ios
        let page = try String(contentsOf: ios.appendingPathComponent("DyorHQ/Wallet/Mera/RecoveryPhraseView.swift"), encoding: .utf8)
        XCTAssertTrue(Self.contains(page, lines: ["let words = try await session.mera.revealPhrase(expecting: address)", "#if STELLAR_LITE",
                                                  "// On Stellar the address on screen is the account's Stellar wallet: the words must restore it as well.",
                                                  "if let stellarWallet, !stellarWallet.isRestored(byPhrase: words) { throw MeraSession.Failure.phraseUnavailable }",
                                                  "#endif"]),
                      "checked before anything shows")
        XCTAssertTrue(Self.contains(page, lines: ["#if STELLAR_LITE", "// Stellar's warning, with or without the Stellar wallet the page is for: never Monad's.",
                                                  "StellarRecoveryPhraseWarning(wallet: stellarWallet)", "#else", "warningSection", "#endif"]))
    }

    /// Stellar's key export has Monad's sections: the "Private Key" header over the button, then both warning lines, the
    /// second with Stellar's wallet apps, and the footer naming the wallet's G… address.
    func testTheStellarSecretKeySectionHasMonadsHeaderAndWarnings() async throws {
        let (seed, _) = try newSeed()
        // Nothing is revealed: only the address the section names matters, so it is one Vision reads without doubt.
        let session = LiteSession(env: ProfileServer.unusedEnv, stellarAddress: Self.shownWallet,
                                  keys: seedKeys(seed: seed, address: Self.shownWallet, asked: Asked()))
        let wallet = try XCTUnwrap(StellarAccountID(Self.shownWallet))
        let shown = try await screenText(List { StellarSecretKeySection(session: session) })
        for line in ["Private Key", "Show Stellar secret key", "Never share it — DyorHQ support will never ask for it.",
                     "Only enter it into a wallet you trust (Freighter, LOBSTR, xBull…). A hardware wallet is safest.",
                     "This is the key for \(wallet.short). Treat it like the keys to a safe."] {
            XCTAssertTrue(shown.localizedCaseInsensitiveContains(line), "shows: \(line)\nshown: \(shown)")
        }
        let header = try XCTUnwrap(shown.range(of: "Private Key", options: .caseInsensitive))
        XCTAssertLessThan(header.lowerBound, try XCTUnwrap(shown.range(of: "Show Stellar secret key")).lowerBound, "the header over the button")
        XCTAssertFalse(shown.contains("MetaMask"), shown)
    }

    /// A key Privy holds has no export here, and Stellar's Export Wallet still shows Monad's warning under it, as Monad's
    /// does for a Privy wallet: both lines, and the footer naming the Stellar wallet, never the session's 0x… address.
    func testStellarsExportWalletWarnsOfAPrivyKeyAsMonadsDoes() async throws {
        let wallet = try XCTUnwrap(StellarAccountID(Self.shownWallet))
        let session = try sessionWithAnAddress()
        let privy = LiteSession(env: ProfileServer.unusedEnv, stellarAddress: nil,
                                keys: RemoteKeyProvider(signer: try StellarSigner(seed: try newSeed().seed), methodLabel: "Google", owner: LiteOwnerCheck(canAuthenticate: { true }, authenticate: { _ in })))
        XCTAssertFalse(privy.canExportSecret)
        let shown = try await screenText(NavigationStack { StellarWalletExportView(wallet: wallet) }
            .environment(session).environment(\.stellarSession, privy))
        for line in ["Key export for this wallet type isn't set up in this build yet.",
                     "Anyone with this key has full control of your funds. Never share it — DyorHQ support will never ask for it.",
                     "Only enter it into a wallet you trust (Freighter, LOBSTR, xBull…). A hardware wallet is safest.",
                     "This is the key for \(wallet.short). Treat it like the keys to a safe."] {
            XCTAssertTrue(shown.contains(line), "shows: \(line)\nshown: \(shown)")
        }
        let monadAddress = String(try XCTUnwrap(session.address).short.dropFirst(2)) // as Vision reads it, after "0x" or "Ox"
        for monad in ["MetaMask", "0x", "Ox", monadAddress, String(monadAddress.suffix(4)), "Show Stellar secret key"] {
            XCTAssertFalse(shown.contains(monad), "never: \(monad)\nshown: \(shown)")
        }
    }

    /// An imported account's Stellar wallet comes from what was imported (`LiteKeyBootstrap`, as `ImportWalletView` calls
    /// it): a recovery phrase's SEP-5 account, a private key's own. The app keeps no phrase, and Monad's Export Wallet shows
    /// the private key: imported again, a phrase import's key brings back its Monad wallet but another Stellar wallet, and a
    /// key import's brings back both. So no text sends the user to Monad's export alone: the texts ask for what was
    /// imported, and each wallet's own key as the backup.
    func testAnImportedPhrasesStellarWalletComesBackOnlyFromThePhrase() throws {
        let phrase = try XCTUnwrap(Mnemonic.phrase(entropy: (0..<16).map { _ in UInt8.random(in: 0...255) }))
        // The phrase's Monad account, whose private key is what Monad's Export Wallet reveals.
        let monad = try XCTUnwrap(WalletImport.account(fromMnemonic: phrase))
        addTeardownBlock { DyorHQLiteKeys.forget(evm: monad.address) }

        LiteKeyBootstrap.didImport(phrase: phrase, evm: monad.address)
        let fromPhrase = try XCTUnwrap(DyorHQLiteKeys.stellarAddress(for: monad.address))
        XCTAssertEqual(fromPhrase, try StellarDerivation.sep5(mnemonic: phrase).address, "the phrase's SEP-5 account")
        DyorHQLiteKeys.forget(evm: monad.address) // signed out: the seed and the address go

        LiteKeyBootstrap.didImport(privateKey: monad.privateKey, evm: monad.address)
        let fromExportedKey = try XCTUnwrap(DyorHQLiteKeys.stellarAddress(for: monad.address))
        XCTAssertNotEqual(fromExportedKey, fromPhrase, "Monad's exported key gives a phrase import another Stellar wallet")
        DyorHQLiteKeys.forget(evm: monad.address)

        LiteKeyBootstrap.didImport(privateKey: monad.privateKey, evm: monad.address)
        XCTAssertEqual(DyorHQLiteKeys.stellarAddress(for: monad.address), fromExportedKey, "a key import's key gives its Stellar wallet back")

        let texts = [try XCTUnwrap(ProfileView.stellarSignOutMessage(.imported)), try XCTUnwrap(StellarManageWalletsView.exportNote(.imported))]
        for text in texts {
            XCTAssertTrue(text.contains("Only the recovery phrase or private key you imported brings"), text)
            for claim in ["export it first", "export that on Monad", "restores this account"] {
                XCTAssertFalse(text.contains(claim), "never Monad's export alone: \(claim)\n\(text)")
            }
        }
        XCTAssertTrue(texts[0].contains("the Stellar secret key from Manage Wallets → Export Wallet, the Monad private key from Profile → Monad wallet"),
                      "each wallet's own key, where this app exports it: the Monad key from Profile's Monad wallet row")
        XCTAssertTrue(texts[1].contains("to back it up"), "the secret key is this wallet's backup")
    }

    /// Signing out of an imported account that has a Stellar wallet erases the imported key and that wallet, whichever
    /// network is on screen: only what was imported brings both back in DyorHQ, and without it each wallet's own key is the
    /// backup, exported on its network. Every other account's dialog is build 23's, which holds for it on Stellar too.
    func testOnStellarSigningOutOfAnImportedAccountSaysWhatBringsItsWalletsBack() throws {
        let imported = try XCTUnwrap(ProfileView.stellarSignOutMessage(.imported))
        XCTAssertEqual(imported, "This removes the imported key from this iPhone, and the Stellar wallet that comes from it. Only the recovery phrase or private key you imported brings both back in DyorHQ. If you haven't saved it, export each wallet's key first: the Stellar secret key from Manage Wallets → Export Wallet, the Monad private key from Profile → Monad wallet.")
        for method: Session.Method? in [nil, .watchOnly, .emailPassword, .meraPasskey, .apple, .google, .email, .passkey] {
            XCTAssertNil(ProfileView.stellarSignOutMessage(method), "build 23's dialog holds for \(String(describing: method))")
        }
        // A wallet imported from its Stellar phrase or secret key has no Monad wallet: its own key is its backup.
        let stellarOnly = try XCTUnwrap(ProfileView.stellarSignOutMessage(.imported, stellarOnly: true))
        XCTAssertFalse(stellarOnly.contains("Monad"), stellarOnly)
        XCTAssertTrue(stellarOnly.contains("recovery phrase or secret key you imported"), stellarOnly)

        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarProfileTests.swift → Tests → Internal → ios
        let profile = try String(contentsOf: ios.appendingPathComponent("DyorHQ/Profile/ProfileView.swift"), encoding: .utf8)
        XCTAssertTrue(Self.contains(profile, lines: ["private var signOutMessage: String {", "#if STELLAR_LITE",
                                                     "// Whichever network is on screen: signing out erases the account's Stellar wallet too.",
                                                     "if let account = session.account, DyorHQLiteKeys.stellarAddress(for: account.address) != nil,",
                                                     "let message = Self.stellarSignOutMessage(account.method, stellarOnly: StellarOnlyStore.isStellarOnly(account)) { return message }",
                                                     "#endif", "switch session.account?.method {"]),
                      "the dialog's text follows the account's Stellar wallet on either network, build 23's after the block")
    }

    /// A Stellar address the screen tests show: SEP-5's first test vector's, whose short form ("GDRX…JUJ6") Vision reads
    /// without doubt (no letter that reads as a digit).
    private static let shownWallet = "GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6"

    /// The text `view` shows, read off a picture of it with Vision's text recognition once it is laid out in a window of
    /// its own, as a person reads the screen (a test gets no accessibility tree from SwiftUI without VoiceOver): its lines
    /// in reading order joined with spaces, and an ellipsis however it reads ("…", "...", "…..") written "…".
    private func screenText<V: View>(_ view: V) async throws -> String {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 1800)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(500))
        let picture = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: try XCTUnwrap(picture.cgImage)).perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: " ").replacingOccurrences(of: #"…\.*|\.{2,}"#, with: "…", options: .regularExpression)
    }

    /// Whether `text` holds `lines` one after another, each as written apart from its indentation.
    private static func contains(_ text: String, lines: [String]) -> Bool {
        let all = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard all.count >= lines.count else { return false }
        return (0...(all.count - lines.count)).contains { start in Array(all[start..<(start + lines.count)]) == lines }
    }
}

/// A Lite server for one Profile test, on a host of its own under `.stellar-profile.test`: the config (no invite needed),
/// the fees, the sign-in, the account with its XLM, two rows of activity (a swap the account paid for, the setup DyorHQ
/// paid for) and the sign-out, whose refresh tokens it keeps.
final class ProfileServer: @unchecked Sendable {
    let host = "lite-\(UUID().uuidString.lowercased()).stellar-profile.test"
    private let lock = NSLock()
    private var address: String?
    private var issued = 0
    private var signOuts: [String] = []
    private var reads = 0

    static let swapHash = String(repeating: "ab", count: 32)
    static let setupHash = String(repeating: "cd", count: 32)

    /// An environment no request is sent to (`revealSecret` reads nothing).
    static var unusedEnv: LiteEnvironment {
        LiteEnvironment(apiURL: URL(string: "https://unused.stellar-profile.test/lite")!, pinned: .testnet, buildNumber: 1000)
    }

    init() {
        ProfileStub.serve(host: host) { [self] request in answer(request) }
    }

    var env: LiteEnvironment { LiteEnvironment(apiURL: URL(string: "https://\(host)/lite")!, pinned: .testnet, buildNumber: 1000) }

    /// The refresh tokens the sign-outs revoked, in order.
    var revoked: [String] { lock.withLock { signOuts } }

    /// How many times the activity was asked for.
    var activityReads: Int { lock.withLock { reads } }

    func stop() { ProfileStub.serve(host: host, nil) }

    private func answer(_ request: ProfileStub.Request) -> (status: Int, body: Data) {
        switch (request.method, request.path) {
        case ("GET", "/v1/config"): return (200, Self.config)
        case ("GET", "/v1/fees"): return (200, Self.fees)
        case ("POST", "/v1/auth/challenge"):
            let nonce = "profile-nonce-0123456789"
            let address = request.json["address"] ?? ""
            lock.withLock { self.address = address }
            let message = ["DyorHQ Lite sign-in", "Network: testnet", "Address: \(address)", "Nonce: \(nonce)",
                           "Issued: 2026-10-15T09:41:00.000Z"].joined(separator: "\n")
            return (200, Self.json(["nonce": nonce, "message": message, "expiresAt": Self.time(300)]))
        case ("POST", "/v1/auth/verify"):
            let issued = lock.withLock { self.issued += 1; return self.issued }
            var body: [String: Any] = ["token": "jwt\(issued)", "expiresAt": Self.time(3600), "refreshToken": "lrt_\(issued)",
                                       "refreshExpiresAt": Self.time(30 * 86_400)]
            body["tester"] = ["address": "G", "label": NSNull()]
            return (200, try! JSONSerialization.data(withJSONObject: body))
        case ("POST", "/v1/auth/signout"):
            lock.withLock { signOuts.append(request.json["refreshToken"] ?? "") }
            return (200, Data("{}".utf8))
        case ("GET", "/v1/account"):
            return (200, Self.account(address: lock.withLock { address } ?? "G"))
        case ("GET", "/v1/activity"):
            lock.withLock { reads += 1 }
            return (200, Self.activity)
        default:
            return (404, try! JSONSerialization.data(withJSONObject: ["error": ["code": "not_found", "message": "No such route."]]))
        }
    }

    private static let config = Data("""
    {"network":"testnet","passphrase":"Test SDF Network ; September 2015","rpcUrl":"http://127.0.0.1:9/rpc",
     "horizonUrl":"http://127.0.0.1:9/horizon","activation":"friendbot","sponsor":"\(PinnedContracts.testnet.sponsor)",
     "assets":[{"id":"XLM","code":"XLM","name":"Stellar Lumens","decimals":7,"contract":"CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC","classic":"native","note":null},
               {"id":"USDC","code":"USDC","name":"USD Coin","decimals":7,"contract":"CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA","classic":"USDC:G","note":null}],
     "contracts":{"launchpad":null,"soroswapRouter":"C","blendPools":[]},"allowlist":{},
     "bridge":{"routes":[],"monad":null},"flags":{"enabled":true},"minBuild":1,"inviteRequired":false,
     "faucet":{"amount":"10000"}}
    """.utf8)

    private static let fees = Data("""
    {"network":"testnet","baseReserve":"5000000","baseFee":"100","inclusionFee":{"classic":"100","soroban":"150"},
     "estimates":{"trust":"10000","payment":"10000"},"estimateBasis":{"trust":"default"},"updatedAt":null}
    """.utf8)

    /// A Friendbot-funded account with USDC enabled: 1.5 XLM kept as its minimum balance.
    private static func account(address: String) -> Data {
        Data("""
        {"address":"\(address)","exists":true,"network":"testnet","activation":"friendbot","sponsor":"G","reserves":null,"view":"owner",
         "balances":[{"asset":"XLM","code":"XLM","name":"Stellar Lumens","contract":"CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC","classic":"native","decimals":7,"balance":"100000000000","enabled":true},
                     {"asset":"USDC","code":"USDC","name":"USD Coin","contract":"CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA","classic":"USDC:G","decimals":7,"balance":"0","enabled":true}],
         "xlm":{"balance":"100000000000","minBalance":"15000000","sellingLiabilities":"0","spendable":"99985000000","baseReserve":"5000000",
                "reserves":{"base":2,"subentries":1,"sponsoring":0,"sponsored":0}}}
        """.utf8)
    }

    /// Newest first: a swap the account paid 0.0154 XLM for, then its setup, whose fee DyorHQ paid.
    private static let activity = Data("""
    {"items":[
      {"type":"tx","id":"swap-1","kind":"swap","summary":"Swapped XLM for USDC","status":"success","at":"2026-10-15T09:41:00.000Z",
       "section":"spot","hash":"\(swapHash)","feeCharged":"154000","feePayer":"user"},
      {"type":"tx","id":"activate-1","kind":"activate","summary":"Set up your account","status":"success","at":"2026-10-15T09:30:00.000Z",
       "section":"account","hash":"\(setupHash)","feeCharged":"100","feePayer":"sponsor"}
    ]}
    """.utf8)

    private static func json(_ fields: [String: String]) -> Data {
        try! JSONSerialization.data(withJSONObject: fields)
    }

    /// `seconds` from now, as the API writes times.
    private static func time(_ seconds: TimeInterval) -> String {
        ISO8601DateFormatter().string(from: Date().addingTimeInterval(seconds))
    }
}

/// Answers the requests to `.stellar-profile.test` hosts (`URLSession.shared`, which `LiteAPI` uses, asks the registered
/// protocols), each with its host's handler; every other request goes out as usual.
final class ProfileStub: URLProtocol {
    struct Request: Sendable {
        let method: String
        /// The path below the API's base: "/v1/account".
        let path: String
        let body: Data?

        var json: [String: String] { body.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:] }
    }

    typealias Handler = @Sendable (Request) -> (status: Int, body: Data)

    private static let lock = NSLock()
    private static var handlers: [String: Handler] = [:]

    static func serve(host: String, _ handler: Handler?) { lock.withLock { handlers[host] = handler } }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".stellar-profile.test") ?? false
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let seen = Request(method: request.httpMethod ?? "GET", path: url.path.replacingOccurrences(of: "/lite", with: ""), body: Self.body(of: request))
        guard let handler = Self.lock.withLock({ Self.handlers[url.host ?? ""] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (status, body) = handler(seen)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["content-type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
