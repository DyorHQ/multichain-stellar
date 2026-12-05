// Signing in to Stellar, setting an account up and coming back to it (docs/DESIGN-stellar-parity.md §1.1 decisions 6 and
// 7, §5.8, §5.9, §6.18, §8.12.2, §8.14): what the app's own glue does with a seed account (an imported wallet), from the
// import to the setup, a relaunch, Sign out of Stellar and the next sign-in, a reinstall, the app's sign-out and an import
// again.
@testable import DyorHQ
import DyorKit
import DyorLite
import Security
import StellarKit
import XCTest

@MainActor
final class StellarSignInTests: XCTestCase {
    // MARK: A reinstall

    /// What deleting the app and installing it again leaves: iOS deletes the app's preferences and keeps its Keychain
    /// items, so the imported wallet's Monad key comes back at launch (`ImportedWalletStore`) and so must its Stellar
    /// account, whose seed is kept in the Keychain beside it: Stellar is offered again, never "Import this wallet again".
    func testAReinstallFindsTheStellarAccountKeptBesideItsSeed() throws {
        try requireKeychain()
        let privateKey = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let evm = try XCTUnwrap(Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) })))
        addTeardownBlock { @MainActor in LiteKeyBootstrap.forget(evm: evm) }
        LiteKeyBootstrap.didImport(privateKey: privateKey, evm: evm)
        let stellar = try XCTUnwrap(DyorHQLiteKeys.stellarAddress(for: evm))

        // The reinstall: the preferences go, the Keychain stays.
        UserDefaults.standard.removeObject(forKey: "lite.stellar.\(evm)")
        let fresh = try freshDefaults()
        XCTAssertEqual(DyorHQLiteKeys.stellarAddress(for: evm, defaults: fresh), stellar)
        XCTAssertEqual(fresh.string(forKey: "lite.stellar.\(evm)"), stellar, "kept in the preferences again")
        XCTAssertEqual(DyorHQLiteKeys.stellarAddress(for: evm), stellar)
        XCTAssertNotNil(DyorHQLiteKeys.make(method: .imported, stellar: stellar, phrase: { _ in "" }))

        // The app's sign-out forgets it, Keychain included: the next launch finds nothing.
        LiteKeyBootstrap.forget(evm: evm)
        XCTAssertNil(StellarKeychain.account(owner: evm.checksummed))
        XCTAssertNil(DyorHQLiteKeys.stellarAddress(for: evm, defaults: try freshDefaults()))
    }

    /// A wallet imported on a build that kept its Stellar seed but didn't name the account beside it (build 30 and before):
    /// the first look at its address after the update names it, so a reinstall after that finds it too. An address
    /// without its seed here (a passkey or Privy account's) is never named.
    func testAWalletImportedOnAnEarlierBuildIsFoundAfterAReinstallToo() throws {
        try requireKeychain()
        let evm = try XCTUnwrap(Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) })))
        let seed = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let stellar = try StellarSigner(seed: seed).address
        let updated = try freshDefaults()
        addTeardownBlock { @MainActor in
            StellarKeychain.eraseAccount(owner: evm.checksummed)
            StellarKeychain.erase(account: stellar)
        }
        // What the earlier build's import left: the seed in the Keychain and the address in the preferences.
        try StellarKeychain.saveSeed(seed, account: stellar)
        DyorHQLiteKeys.store(stellar, for: evm, defaults: updated)
        XCTAssertNil(StellarKeychain.account(owner: evm.checksummed))

        XCTAssertEqual(DyorHQLiteKeys.stellarAddress(for: evm, defaults: updated), stellar)
        XCTAssertEqual(StellarKeychain.account(owner: evm.checksummed), stellar, "named beside its seed")
        XCTAssertEqual(DyorHQLiteKeys.stellarAddress(for: evm, defaults: try freshDefaults()), stellar, "found after a reinstall")

        let passkey = try XCTUnwrap(Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) })))
        let passkeyStellar = try StellarSigner(seed: (0..<32).map { _ in UInt8.random(in: 0...255) }).address
        let defaults = try freshDefaults()
        DyorHQLiteKeys.store(passkeyStellar, for: passkey, defaults: defaults)
        XCTAssertEqual(DyorHQLiteKeys.stellarAddress(for: passkey, defaults: defaults), passkeyStellar)
        XCTAssertNil(StellarKeychain.account(owner: passkey.checksummed), "no seed, never named")
    }

    /// A Stellar account the Keychain names for an account is used only with its seed beside it, and only as the exact
    /// G… it was kept as: an address without its seed can't sign, and the network row would offer what can't be used.
    func testAKeptAccountWithoutItsSeedIsNeverOffered() throws {
        try requireKeychain()
        let evm = try XCTUnwrap(Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) })))
        let seed = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let stellar = try StellarSigner(seed: seed).address
        addTeardownBlock { @MainActor in
            StellarKeychain.eraseAccount(owner: evm.checksummed)
            StellarKeychain.erase(account: stellar)
        }
        try StellarKeychain.saveAccount(stellar, owner: evm.checksummed)
        XCTAssertNil(DyorHQLiteKeys.stellarAddress(for: evm, defaults: try freshDefaults()), "no seed")
        try StellarKeychain.saveSeed(seed, account: stellar)
        XCTAssertTrue(StellarKeychain.hasSeed(account: stellar))
        XCTAssertEqual(DyorHQLiteKeys.stellarAddress(for: evm, defaults: try freshDefaults()), stellar)
        try StellarKeychain.saveAccount(stellar.lowercased(), owner: evm.checksummed)
        XCTAssertNil(DyorHQLiteKeys.stellarAddress(for: evm, defaults: try freshDefaults()), "not the exact G…")
    }

    // MARK: One key for both networks

    /// A seed filed per network by a build before the network toggle (`seed.testnet.<account>`) moves to the network-free
    /// entry the first time it is read, so the same imported account opens on mainnet and testnet without a second
    /// import (mainnet plan, section 2). The legacy item is gone after the move, and a move never overwrites a seed
    /// already in the new entry.
    func testASeedFiledPerNetworkMovesToTheNetworkFreeEntry() throws {
        try requireKeychain()
        let seed = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let stellar = try StellarSigner(seed: seed).address
        addTeardownBlock { @MainActor in StellarKeychain.erase(account: stellar) }
        try saveLegacySeed(seed, account: stellar, network: "testnet")
        XCTAssertTrue(legacySeedExists(account: stellar, network: "testnet"))

        XCTAssertTrue(StellarKeychain.hasSeed(account: stellar), "found through the legacy item")
        XCTAssertEqual(StellarKeychain.seed(account: stellar), seed)
        XCTAssertFalse(legacySeedExists(account: stellar, network: "testnet"), "moved, not copied")
        XCTAssertFalse(StellarKeychain.migrateLegacySeed(account: stellar), "nothing left to move")

        // A leftover legacy item never replaces the seed already in the new entry; it is only removed.
        let other = (0..<32).map { _ in UInt8.random(in: 0...255) }
        try saveLegacySeed(other, account: stellar, network: "mainnet")
        XCTAssertTrue(StellarKeychain.migrateLegacySeed(account: stellar))
        XCTAssertEqual(StellarKeychain.seed(account: stellar), seed)
        XCTAssertFalse(legacySeedExists(account: stellar, network: "mainnet"))

        // Erasing the account removes every form of the seed.
        try saveLegacySeed(other, account: stellar, network: "testnet")
        StellarKeychain.erase(account: stellar)
        XCTAssertNil(StellarKeychain.seed(account: stellar))
        XCTAssertFalse(legacySeedExists(account: stellar, network: "testnet"))
    }

    /// A seed item as builds before the toggle wrote it, with the same service and attributes.
    private func saveLegacySeed(_ seed: [UInt8], account: String, network: String) throws {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "fun.dyorhq.lite",
            kSecAttrAccount as String: "seed.\(network).\(account)",
        ]
        SecItemDelete(item as CFDictionary)
        var add = item
        add[kSecValueData as String] = Data(seed)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        add[kSecAttrSynchronizable as String] = false
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    private func legacySeedExists(account: String, network: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "fun.dyorhq.lite",
            kSecAttrAccount as String: "seed.\(network).\(account)", kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    /// These tests keep items in the Keychain, as the app does. A test host built without signing
    /// (CODE_SIGNING_ALLOWED=NO) has no Keychain to keep them in (errSecMissingEntitlement): there they are skipped, and
    /// run with a signed host.
    private func requireKeychain() throws {
        let probe = "StellarSignInTests.\(UUID().uuidString)"
        do {
            try StellarKeychain.saveAccount(probe, owner: probe)
            StellarKeychain.eraseAccount(owner: probe)
        } catch let error as NSError where error.domain == NSOSStatusErrorDomain && error.code == Int(errSecMissingEntitlement) {
            throw XCTSkip("This test host has no Keychain (built without signing): run it with a signed host.")
        }
    }

    /// Preferences as a new install finds them: empty.
    private func freshDefaults() throws -> UserDefaults {
        let name = "StellarSignInTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    // MARK: - Against a Lite server on testnet

    /// An imported wallet whose Stellar account already exists (made outside DyorHQ, with Friendbot's XLM) and has never
    /// claimed DyorHQ's grant, against a Lite server on testnet (TEST_RUNNER_LITE_API): its setup's tap enables USDC
    /// through DyorHQ's sponsored trustline and claims nothing; its first task claims the grant Friendbot's amount
    /// promises, once, with no prompt; nothing offers test XLM again.
    func testAnImportedWalletsExistingAccountIsSetUpThenClaimsItsTestXLMOnce() async throws {
        guard let base = ProcessInfo.processInfo.environment["LITE_API"].flatMap(URL.init(string:)) else { throw XCTSkip("LITE_API not set") }
        let evm = try XCTUnwrap(Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) })))
        addTeardownBlock { @MainActor in LiteKeyBootstrap.forget(evm: evm) }
        LiteKeyBootstrap.didImport(privateKey: Data((0..<32).map { _ in UInt8.random(in: 0...255) }), evm: evm)
        let stellar = try XCTUnwrap(DyorHQLiteKeys.stellarAddress(for: evm))
        let friendbot = try XCTUnwrap(URL(string: "https://friendbot.stellar.org/?addr=\(stellar)"))
        let (_, response) = try await URLSession.shared.data(from: friendbot)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "Friendbot made the account outside DyorHQ")
        let owner = OwnerPrompts()
        let keys = try XCTUnwrap(DyorHQLiteKeys.make(method: .imported, stellar: stellar, owner: owner.check, phrase: { _ in "" }))
        let session = LiteSession(env: LiteEnvironment(apiURL: base, pinned: .testnet, buildNumber: 1_000_000), stellarAddress: stellar,
                                  keys: keys)
        await session.run()
        XCTAssertEqual(session.state, .waiting(.setUp), "steps: \(session.steps)")
        let store = try XCTUnwrap(session.store)
        let before = try XCTUnwrap(store.account)
        XCTAssertTrue(before.exists)
        XCTAssertEqual(before.firstFunding?.faucet?.claimed, false)
        XCTAssertEqual(session.testXLMAmount, "10000")
        XCTAssertTrue(session.canClaimTestXLM, "the account's one claim is still open")
        let held = Int64(before.xlm?.balance ?? "") ?? 0

        await session.setUp(invite: nil)
        XCTAssertEqual(session.state, .ready, "steps: \(session.steps)")
        await store.refreshAccount()
        let setUp = try XCTUnwrap(store.account)
        XCTAssertEqual(setUp.balances.first { $0.asset == "USDC" }?.enabled, true)
        XCTAssertEqual(setUp.firstFunding?.faucet?.claimed, false, "the setup claims nothing: the claim is the first task")
        XCTAssertTrue(store.canClaimFriendbot)

        // The first task: the grant, once, signing nothing.
        try await store.faucet()
        let after = try XCTUnwrap(store.account)
        XCTAssertGreaterThanOrEqual(Int64(after.xlm?.balance ?? "") ?? 0, held + 9_999 * 10_000_000, "Friendbot's grant, as the amount said")
        XCTAssertEqual(after.firstFunding?.faucet?.claimed, true)
        XCTAssertNil(StellarDeposit.friendbot(isTestnet: true, account: after, config: store.config), "never offered again")
        XCTAssertEqual(owner.count, 1, "the setup's tap asked the owner once; the sign-in and the claim asked nothing")
    }

    /// Session renewal against a server whose sessions are short (TEST_RUNNER_LITE_API_SHORT_SESSIONS, a local stack started
    /// with --short-sessions: access tokens last 120 s, refresh tokens 600 s), for an imported wallet through the app's own
    /// glue, and never with a prompt (decision 6, §6.18): while the app is in front the session renews half-way through
    /// its token; away, nothing renews and the token ends; back in front, it renews at once, and DyorHQ's own history reads
    /// again. App Lock is never even consulted: nothing was signed but the sign-in challenges.
    func testASessionRenewsWithNoPromptInFrontAndAfterTheBackground() async throws {
        guard let base = ProcessInfo.processInfo.environment["LITE_API_SHORT_SESSIONS"].flatMap(URL.init(string:)) else {
            throw XCTSkip("LITE_API_SHORT_SESSIONS not set")
        }
        let evm = try XCTUnwrap(Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) })))
        addTeardownBlock { @MainActor in LiteKeyBootstrap.forget(evm: evm) }
        LiteKeyBootstrap.didImport(privateKey: Data((0..<32).map { _ in UInt8.random(in: 0...255) }), evm: evm)
        let stellar = try XCTUnwrap(DyorHQLiteKeys.stellarAddress(for: evm))
        let owner = OwnerPrompts()
        let keys = try XCTUnwrap(DyorHQLiteKeys.make(method: .imported, stellar: stellar, owner: owner.check, phrase: { _ in "" }))
        let session = LiteSession(env: LiteEnvironment(apiURL: base, pinned: .testnet, buildNumber: 1_000_000), stellarAddress: stellar,
                                  keys: keys)
        await session.run()
        await session.setUp(invite: nil)
        XCTAssertEqual(session.state, .ready, "steps: \(session.steps)")
        XCTAssertEqual(owner.count, 1, "the setup asked the owner once")
        func saved() throws -> (token: String, expiresAt: Date) { try XCTUnwrap(StellarKeychain.session(account: stellar, network: "testnet")) }
        let first = try saved()
        XCTAssertLessThanOrEqual(first.expiresAt.timeIntervalSinceNow, 125, "a short-lived session")

        // In front: renewed half-way through the token, with no prompt.
        try await Task.sleep(for: .seconds(80))
        let renewed = try saved()
        XCTAssertNotEqual(renewed.token, first.token, "renewed in front")
        XCTAssertGreaterThan(renewed.expiresAt, first.expiresAt)
        XCTAssertEqual(session.access, .session)

        // Away past the token's end: nothing renews.
        session.appDidEnterBackground()
        try await Task.sleep(for: .seconds(renewed.expiresAt.timeIntervalSinceNow + 10))
        XCTAssertEqual(try saved().token, renewed.token, "nothing renews in the background")

        // Back in front: renewed at once, and the history reads with the new session.
        session.appDidBecomeActive()
        var back = try saved()
        for _ in 0..<20 where back.token == renewed.token {
            try await Task.sleep(for: .seconds(1))
            back = try saved()
        }
        XCTAssertNotEqual(back.token, renewed.token, "renewed on becoming active")
        XCTAssertGreaterThan(back.expiresAt, Date())
        let store = try XCTUnwrap(session.store)
        await store.refreshActivity()
        XCTAssertEqual(store.status(.activity), .read)
        XCTAssertEqual(session.access, .session)
        XCTAssertEqual(owner.count, 1, "no renewal asks the owner")
    }

    /// The device owner's prompts, counted: a passcode is set, and every prompt is approved.
    @MainActor
    private final class OwnerPrompts {
        var count = 0
        var check: StellarOwnerCheck { StellarOwnerCheck(canAuthenticate: { true }, authenticate: { [self] _ in count += 1; return true }) }
    }

    /// An imported wallet's first use of Stellar, against a Lite server on testnet (TEST_RUNNER_LITE_API, a package's local
    /// stack), through the app's own glue: the import keeps the Stellar seed in the Keychain (`LiteKeyBootstrap`), the
    /// account's provider reads it from there (`DyorHQLiteKeys.make`), and Setup signs in with no prompt, then waits for
    /// the account step's tap. That tap is DyorHQ's sponsored activation: the account with 0 XLM and USDC enabled. The
    /// first task then claims Friendbot's test XLM, once, and nothing offers it again (the faucet answers "You already
    /// claimed your test XLM."). A
    /// relaunch is ready at once from what this iPhone kept, with its session; Sign out of Stellar revokes that session on
    /// the server and the next switch is a silent sign-in only; the app's sign-out forgets everything Stellar kept for the
    /// account, and importing the wallet again finds the account set up, with no tap.
    func testAnImportedWalletSignsInSetsUpOnceAndComesBackSignedIn() async throws {
        guard let base = ProcessInfo.processInfo.environment["LITE_API"].flatMap(URL.init(string:)) else { throw XCTSkip("LITE_API not set") }
        let env = LiteEnvironment(apiURL: base, pinned: .testnet, buildNumber: 1_000_000)
        let privateKey = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let evm = try XCTUnwrap(Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) })))
        addTeardownBlock { @MainActor in LiteKeyBootstrap.forget(evm: evm) }

        // The import: the seed in the Keychain, the address remembered for the account.
        LiteKeyBootstrap.didImport(privateKey: privateKey, evm: evm)
        let stellar = try XCTUnwrap(DyorHQLiteKeys.stellarAddress(for: evm), "the import keeps the Stellar key")
        XCTAssertEqual(stellar, try StellarDerivation.fromSecp256k1(privateKey: [UInt8](privateKey)).address)
        XCTAssertNotNil(StellarKeychain.seed(account: stellar))
        let owner = OwnerPrompts()
        func keys() throws -> LiteKeyProvider {
            try XCTUnwrap(DyorHQLiteKeys.make(method: .imported, stellar: stellar, owner: owner.check, phrase: { _ in "" }))
        }
        print("WP-56 imported wallet \(stellar)")

        // Setup: the silent sign-in, then the account step waits for its tap, priced and with Friendbot's amount.
        let session = LiteSession(env: env, stellarAddress: stellar, keys: try keys())
        XCTAssertEqual(session.plan(), .setup([.signIn, .setUp]))
        await session.run()
        XCTAssertEqual(session.state, .waiting(.setUp), "steps: \(session.steps)")
        XCTAssertEqual(session.steps.map(\.step), [.signIn, .setUp])
        XCTAssertEqual(session.steps.first?.status, .done)
        XCTAssertEqual(session.access, .session)
        XCTAssertEqual(session.testXLMAmount, "10000")
        XCTAssertEqual(session.baseReserve, 5_000_000)
        XCTAssertNotNil(session.setupFee)
        let store = try XCTUnwrap(session.store)
        XCTAssertEqual(store.account?.exists, false, "nothing is written before the tap")

        // The tap: DyorHQ's sponsored activation creates the account with 0 XLM and enables USDC, at DyorHQ's cost.
        await session.setUp(invite: nil)
        XCTAssertEqual(session.state, .ready, "steps: \(session.steps)")
        XCTAssertEqual(session.home, .ready)
        XCTAssertEqual(session.plan(), .instant)
        await store.refreshAccount()
        let created = try XCTUnwrap(store.account)
        XCTAssertTrue(created.exists)
        XCTAssertEqual(created.balances.first { $0.asset == "USDC" }?.enabled, true)
        XCTAssertEqual(Int64(created.xlm?.balance ?? ""), 0, "DyorHQ's activation: 0 XLM, its reserves sponsored")
        XCTAssertEqual(created.firstFunding?.faucet?.claimed, false, "the setup claims nothing: the claim is the first task")
        XCTAssertTrue(store.canClaimFriendbot)
        XCTAssertEqual(owner.count, 1, "the setup's tap asked the owner once; the sign-in asked nothing")

        // The first task: Friendbot's test XLM, the address's one claim, signing nothing.
        try await store.faucet()
        let account = try XCTUnwrap(store.account)
        XCTAssertEqual(account.firstFunding?.faucet?.claimed, true, "the address's one claim")
        XCTAssertGreaterThan(Int64(account.xlm?.balance ?? "") ?? 0, 9_990 * 10_000_000)
        XCTAssertEqual(owner.count, 1, "the claim asked nothing")

        // Nothing offers test XLM again: not Deposit, not Home's card, not the faucet.
        XCTAssertNil(StellarDeposit.friendbot(isTestnet: true, account: account, config: store.config))
        XCTAssertNil(StellarFunding.reading(account, prices: [:], isTestnet: true, traded: false)?.friendbot)
        XCTAssertFalse(store.canClaimFriendbot)
        do {
            try await store.faucet()
            XCTFail("a second claim")
        } catch let error as LiteAPIError {
            XCTAssertEqual(error.code, "faucet_used")
            XCTAssertEqual(LiteErrorText.describe(error), "You already claimed your test XLM.")
        }

        // A relaunch: another session for the account, ready at once from what this iPhone kept, its session included.
        let relaunched = LiteSession(env: env, stellarAddress: stellar, keys: try keys())
        XCTAssertEqual(relaunched.plan(), .instant)
        await relaunched.resumeAtLaunch()
        XCTAssertEqual(relaunched.state, .ready)
        XCTAssertEqual(relaunched.home, .ready)
        XCTAssertEqual(relaunched.access, .session)
        let mine = try XCTUnwrap(relaunched.store)
        await mine.refreshActivity()
        XCTAssertEqual(mine.status(.activity), .read, "DyorHQ's own history, with the kept session")
        XCTAssertEqual(mine.activity.filter { $0.kind == "faucet" }.count, 1, "\(mine.activity.map(\.kind))")

        // Sign out of Stellar: the session's refresh token is revoked on the server and erased here; the account stays set
        // up, and the next switch only signs in, with no prompt.
        let refresh = try XCTUnwrap(StellarKeychain.refreshToken(account: stellar, network: "testnet")?.token)
        await relaunched.signOut()
        XCTAssertNil(StellarKeychain.refreshToken(account: stellar, network: "testnet"))
        XCTAssertEqual(relaunched.access, .publicView)
        XCTAssertNil(relaunched.store)
        XCTAssertEqual(relaunched.plan(), .setup([.signIn]))
        do {
            _ = try await LiteAPI(baseURL: base).refresh(address: stellar, refreshToken: refresh, timeout: 20)
            XCTFail("a signed-out session renewed")
        } catch let error as LiteAPIError {
            XCTAssertEqual(error.code, "refresh_invalid", "\(error)")
        }
        await relaunched.run()
        XCTAssertEqual(relaunched.state, .ready, "steps: \(relaunched.steps)")
        XCTAssertEqual(relaunched.steps.map(\.step), [.signIn])
        XCTAssertEqual(relaunched.access, .session)
        XCTAssertEqual(relaunched.plan(), .instant)

        // A reinstall: the preferences go and the Keychain stays, so the account's Stellar key is found again, and the
        // switch signs in and finds the account set up, with no tap and nothing spent.
        for key in ["lite.stellar.\(evm)", LiteSession.activatedKey(stellar), LiteSession.signedOutKey(stellar)] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        XCTAssertEqual(DyorHQLiteKeys.stellarAddress(for: evm), stellar)
        let reinstalled = LiteSession(env: env, stellarAddress: DyorHQLiteKeys.stellarAddress(for: evm), keys: try keys())
        XCTAssertEqual(reinstalled.plan(), .setup([.signIn, .setUp]))
        await reinstalled.run()
        XCTAssertEqual(reinstalled.state, .ready, "steps: \(reinstalled.steps)")
        XCTAssertEqual(reinstalled.plan(), .instant)

        // The app's sign-out: everything Stellar kept for the account goes (the Keychain's seed and session, the notes).
        await StellarLiveSession.signOut(owner: evm)
        LiteKeyBootstrap.forget(evm: evm)
        XCTAssertNil(DyorHQLiteKeys.stellarAddress(for: evm))
        XCTAssertNil(StellarKeychain.seed(account: stellar))
        XCTAssertNil(StellarKeychain.refreshToken(account: stellar, network: "testnet"))
        XCTAssertFalse(UserDefaults.standard.bool(forKey: LiteSession.activatedKey(stellar)))

        // Imported again (or on a fresh install): the same Stellar account, found set up after the silent sign-in, so the
        // switch ends with no tap and nothing spent.
        LiteKeyBootstrap.didImport(privateKey: privateKey, evm: evm)
        XCTAssertEqual(DyorHQLiteKeys.stellarAddress(for: evm), stellar)
        let again = LiteSession(env: env, stellarAddress: stellar, keys: try keys())
        XCTAssertEqual(again.plan(), .setup([.signIn, .setUp]))
        await again.run()
        XCTAssertEqual(again.state, .ready, "steps: \(again.steps)")
        XCTAssertEqual(again.steps.first { $0.step == .setUp }?.status, .done)
        let before = Int64(account.xlm?.balance ?? "") ?? 0
        await again.store?.refreshAccount()
        XCTAssertLessThanOrEqual(Int64(again.store?.account?.xlm?.balance ?? "") ?? .max, before, "no new claim")
        XCTAssertEqual(owner.count, 1, "the relaunch, sign-ins, reinstall and second import signed nothing but challenges")
    }
}
