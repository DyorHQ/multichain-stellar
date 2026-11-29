// How the app's Stellar key providers ask for the device owner (docs/DESIGN-stellar-parity.md §1.1 decision 6, §5.8, §7.2,
// §8.7; docs/DESIGN-stellar-native.md §2.4): never to sign the sign-in, once per confirmed action whatever App Lock says
// (nothing on a phone with no passcode, whose actions sign on their Confirm), always to show the secret key, and a
// passkey account its passkey instead.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import XCTest

@MainActor
final class StellarKeysTests: XCTestCase {
    /// What the providers asked for, counted.
    @MainActor
    final class Asked {
        /// The owner's prompts (Face ID or the passcode).
        var prompts = 0
        /// Whether a passcode is set, asked.
        var passcodeChecks = 0
        /// Passkey ceremonies.
        var ceremonies = 0
    }

    private let seed = [UInt8](repeating: 3, count: 32)
    private var address: String { try! StellarSigner(seed: seed).address }

    private func seedKeys(passcode: Bool = true, allow: Bool = true, asked: Asked) -> GatedSeedKeyProvider {
        GatedSeedKeyProvider(
            address: address, methodLabel: "Email & Password", network: "testnet",
            seed: { [seed] in seed },
            ownerCheck: StellarOwnerCheck(canAuthenticate: { asked.passcodeChecks += 1; return passcode },
                                          authenticate: { _ in asked.prompts += 1; return allow }))
    }

    // MARK: Privy accounts' kept wallet

    private func privyDefaults() -> UserDefaults {
        let name = "StellarKeysTests.privy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    func testAPrivyAccountsWalletIsKeptInOneKeyAndReadFromTheEarlierBuildsForm() throws {
        let evm = Address(literal: "0x00000000000000000000000000000000000000aa")
        let defaults = privyDefaults()
        let wallet = PrivyStellarWallet(walletId: "wl1", address: address)
        XCTAssertNil(DyorHQLiteKeys.keptPrivyWallet(for: evm, defaults: defaults))
        XCTAssertTrue(DyorHQLiteKeys.keep(wallet, for: evm, epoch: PrivyLookupEpochs.shared.epoch(evm), defaults: defaults))
        XCTAssertEqual(defaults.dictionary(forKey: DyorHQLiteKeys.privyKey(evm)) as? [String: String], ["walletId": "wl1", "address": address])
        XCTAssertEqual(DyorHQLiteKeys.keptPrivyWallet(for: evm, defaults: defaults), wallet)
        XCTAssertEqual(DyorHQLiteKeys.stellarAddress(for: evm, defaults: defaults), address)

        // Internal builds before 2026-10-17: the id alone, beside the account's Stellar address.
        let earlier = privyDefaults()
        earlier.set("wl1", forKey: DyorHQLiteKeys.privyKey(evm))
        XCTAssertNil(DyorHQLiteKeys.keptPrivyWallet(for: evm, defaults: earlier), "no address, no wallet")
        DyorHQLiteKeys.store(address, for: evm, defaults: earlier)
        XCTAssertEqual(DyorHQLiteKeys.keptPrivyWallet(for: evm, defaults: earlier), wallet)
    }

    func testAPrivyLookupKeepsNothingOverAnotherWalletOrAfterTheAccountWasForgotten() throws {
        let evm = Address(literal: "0x00000000000000000000000000000000000000bb")
        let wallet = PrivyStellarWallet(walletId: "wl1", address: address)
        let other = PrivyStellarWallet(walletId: "wl2", address: try StellarSigner(seed: [UInt8](repeating: 9, count: 32)).address)

        // Another wallet already kept, or another Stellar address: never swapped.
        let kept = privyDefaults()
        XCTAssertTrue(DyorHQLiteKeys.keep(other, for: evm, epoch: PrivyLookupEpochs.shared.epoch(evm), defaults: kept))
        XCTAssertFalse(DyorHQLiteKeys.keep(wallet, for: evm, epoch: PrivyLookupEpochs.shared.epoch(evm), defaults: kept))
        XCTAssertEqual(DyorHQLiteKeys.keptPrivyWallet(for: evm, defaults: kept), other)
        let addressed = privyDefaults()
        DyorHQLiteKeys.store(other.address, for: evm, defaults: addressed)
        XCTAssertFalse(DyorHQLiteKeys.keep(wallet, for: evm, epoch: PrivyLookupEpochs.shared.epoch(evm), defaults: addressed))
        XCTAssertNil(DyorHQLiteKeys.keptPrivyWallet(for: evm, defaults: addressed))

        // A sign-out or erase while the lookup ran: what it found isn't written back.
        let forgotten = privyDefaults()
        let began = PrivyLookupEpochs.shared.epoch(evm)
        PrivyLookupEpochs.shared.forgot(evm)
        XCTAssertFalse(DyorHQLiteKeys.keep(wallet, for: evm, epoch: began, defaults: forgotten))
        XCTAssertNil(DyorHQLiteKeys.keptPrivyWallet(for: evm, defaults: forgotten))
        XCTAssertNil(DyorHQLiteKeys.stellarAddress(for: evm, defaults: forgotten))
    }

    /// The sign-in challenge as the API writes it (§5.8).
    private var challenge: String {
        "DyorHQ Lite sign-in\nNetwork: testnet\nAddress: \(address)\nNonce: abcdefghijklmnop1234\nIssued: 2026-10-15T09:41:00.000Z"
    }

    func testTheSignInIsSignedWithNoPrompt() async throws {
        let asked = Asked()
        let keys = seedKeys(asked: asked)
        XCTAssertTrue(keys.signsInSilently)
        let signature = try await keys.signInSignature(for: challenge)
        XCTAssertTrue(StellarSigner.verifyMessage(challenge, signature: signature, address: address), "a SEP-53 signature of the challenge")
        XCTAssertEqual(asked.prompts, 0, "the sign-in never asks for the owner")
    }

    func testAnActionAsksOnceWhateverAppLockSays() async throws {
        let on = Asked()
        let keys = seedKeys(asked: on)
        XCTAssertTrue(keys.approvalAuthenticates, "a phone with a passcode: every action asks")
        let run = try await keys.beginSigning(reason: "Confirm Swap")
        XCTAssertEqual(on.prompts, 1, "Face ID or the passcode once, at Confirm, App Lock on or off")
        for step in ["Enable USDC", "Swap", "Deposit"] {
            let signer = try await run.signer(reason: step)
            XCTAssertEqual(signer.address, address)
        }
        XCTAssertEqual(on.prompts, 1, "every step of the action signs with no prompt of its own")

        run.end()
        do {
            _ = try await run.signer(reason: "After")
            XCTFail("a run that ended gives no signer")
        } catch {
            XCTAssertEqual(error as? LiteSession.Failure, .cancelled)
        }

        // The next action asks again: once per confirmed action, nothing kept between them.
        _ = try await seedKeys(asked: on).beginSigning(reason: "Confirm Send")
        XCTAssertEqual(on.prompts, 2)
    }

    func testWithoutADevicePasscodeAnActionSignsOnItsConfirmAndSaysSo() async throws {
        let asked = Asked()
        let keys = seedKeys(passcode: false, asked: asked)
        XCTAssertFalse(keys.approvalAuthenticates, "the screens show the review and wait for Confirm")
        let run = try await keys.beginSigning(reason: "Confirm Swap")
        let signer = try await run.signer(reason: "Swap")
        XCTAssertEqual(signer.address, address)
        XCTAssertEqual(asked.prompts, 0, "nothing can check the owner: the Confirm is the approval")
    }

    func testACancelledPromptSignsNothing() async {
        let asked = Asked()
        do {
            _ = try await seedKeys(allow: false, asked: asked).beginSigning(reason: "Confirm Swap")
            XCTFail("a cancelled prompt starts no run")
        } catch {
            XCTAssertEqual(error as? LiteSession.Failure, .cancelled)
            XCTAssertTrue(StellarReviewRun.isCancellation(error), "the review leaves itself as it was: nothing was sent")
        }
        XCTAssertEqual(asked.prompts, 1)
    }

    func testShowingTheSecretKeyAlwaysAsks() async throws {
        let asked = Asked()
        let secret = try await seedKeys(asked: asked).revealSecret(reason: "Show Stellar secret key")
        XCTAssertEqual(secret, try StellarSigner(seed: seed).secret)
        XCTAssertEqual(asked.prompts, 1)
        let refused = Asked()
        do {
            _ = try await seedKeys(allow: false, asked: refused).revealSecret(reason: "Show Stellar secret key")
            XCTFail("a cancelled prompt shows nothing")
        } catch {
            XCTAssertEqual(error as? LiteSession.Failure, .cancelled)
        }
    }

    func testAnotherAccountsSeedSignsNothing() async throws {
        let asked = Asked()
        let keys = GatedSeedKeyProvider(address: address, methodLabel: "Imported wallet", network: "testnet",
                                        seed: { [UInt8](repeating: 4, count: 32) }, ownerCheck: StellarOwnerCheck(canAuthenticate: { true }, authenticate: { _ in true }))
        do {
            _ = try await keys.signInSignature(for: challenge)
            XCTFail("another account's seed")
        } catch {
            XCTAssertEqual(error as? KeyError, .badSeed)
        }
        let missing = GatedSeedKeyProvider(address: address, methodLabel: "Imported wallet", network: "testnet",
                                           seed: { nil }, ownerCheck: StellarOwnerCheck(canAuthenticate: { true }, authenticate: { _ in true }))
        let run = try await missing.beginSigning(reason: "Confirm Swap")
        do {
            _ = try await run.signer(reason: "Swap")
            XCTFail("no seed on this iPhone")
        } catch {
            XCTAssertEqual(error as? LiteSession.Failure, .keyNotOnDevice)
        }
        XCTAssertEqual(asked.prompts, 0)
    }

    func testThePasskeyProviderAsksItsPasskeyOncePerAction() async throws {
        let words = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        let stellar = try StellarDerivation.sep5(mnemonic: words).address
        let asked = Asked()
        let keys = try XCTUnwrap(DyorHQLiteKeys.make(method: .meraPasskey, stellar: stellar,
                                                     phrase: { _ in
                                                         await MainActor.run { asked.ceremonies += 1 }
                                                         return words
                                                     }))
        XCTAssertFalse(keys.signsInSilently)
        XCTAssertFalse(keys is GatedSeedKeyProvider)

        let run = try await keys.beginSigning(reason: "Confirm Swap")
        XCTAssertEqual(asked.ceremonies, 0, "starting the action asks nothing")
        for step in ["Enable USDC", "Swap"] {
            let signer = try await run.signer(reason: step)
            XCTAssertEqual(signer.address, stellar)
        }
        XCTAssertEqual(asked.ceremonies, 1, "the passkey once for the action: the run holds its key until it ends")
        XCTAssertEqual(asked.prompts, 0, "a passkey account's prompt is its passkey")
        XCTAssertTrue(keys.approvalAuthenticates)

        // The sign-in can't be signed silently: it needs the passkey (`LiteSession.signIn()`).
        do {
            _ = try await keys.signInSignature(for: challenge)
            XCTFail("a passkey account's sign-in needs its passkey")
        } catch {
            XCTAssertEqual(error as? LiteSession.Failure, LiteSession.Failure.needsPasskey)
        }
        XCTAssertEqual(asked.ceremonies, 1)
    }

    func testEachSignInMethodGetsItsProvider() {
        let none: @Sendable (String) async throws -> String = { _ in "" }
        for method in [Session.Method.emailPassword, .imported] {
            XCTAssertTrue(DyorHQLiteKeys.make(method: method, stellar: address, phrase: none) is GatedSeedKeyProvider, "\(method)")
        }
        XCTAssertTrue(DyorHQLiteKeys.make(method: .meraPasskey, stellar: address, phrase: none) is PhraseKeyProvider)
        for method in [Session.Method.apple, .google, .email, .passkey] {
            XCTAssertNil(DyorHQLiteKeys.make(method: method, stellar: address, phrase: none), "\(method): Privy's wallet")
        }
        let watched = DyorHQLiteKeys.make(method: .watchOnly, stellar: address, phrase: none)
        XCTAssertTrue(watched is WatchOnlyKeyProvider, "a watched address reads in the public view")
        XCTAssertEqual(watched?.canSign, false)
    }

    // MARK: The app's factories

    private func counted(_ asked: Asked, passcode: Bool = true, allow: Bool = true) -> StellarOwnerCheck {
        StellarOwnerCheck(canAuthenticate: { asked.passcodeChecks += 1; return passcode },
                          authenticate: { _ in asked.prompts += 1; return allow })
    }

    /// One action of `keys`, as `LiteSession.approve` starts it: the prompts it asked, or nil when it was refused.
    private func oneAction(_ keys: LiteKeyProvider) async -> LiteSession.Failure? {
        do {
            let run = try await keys.beginSigning(reason: "Confirm Send")
            run.end()
            return nil
        } catch {
            return error as? LiteSession.Failure
        }
    }

    /// The factories' default owner check is BiometricGate's, read from the source: the runtime comparison with
    /// `BiometricGate.canAuthenticateOwner` below can't tell a stub from it on a simulator without a passcode, where both
    /// say false.
    func testTheAppsDefaultOwnerCheckIsBiometricGatesOnAnyDevice() throws {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarKeysTests.swift → Tests → Internal → ios
        func source(_ path: String) throws -> String {
            try String(contentsOf: ios.appendingPathComponent("DyorHQ/Lite/\(path)"), encoding: .utf8)
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let keys = try source("DyorHQLiteKeys.swift")
        XCTAssertTrue(keys.contains("static let biometricGate = StellarOwnerCheck(canAuthenticate: { BiometricGate.canAuthenticateOwner }, authenticate: { reason in await BiometricGate.authenticate(reason: reason) })"))
        XCTAssertTrue(keys.contains("static func provider(for account: Session.Account, session: Session, owner: StellarOwnerCheck = .biometricGate) -> LiteKeyProvider? {"))
        XCTAssertTrue(keys.contains("static func make(method: Session.Method, stellar: String, owner: StellarOwnerCheck = .biometricGate,"))
        XCTAssertTrue(try source("PrivyStellar.swift").contains("recheck: Bool, owner: StellarOwnerCheck = .biometricGate) -> LiteKeyProvider {"))
        XCTAssertEqual(keys.components(separatedBy: "owner: StellarOwnerCheck =").count - 1, 2, "no other default owner check")
    }

    /// The providers the app makes for a signed-in account (`provider(session:settings:)` → `provider(for:session:)`,
    /// `privyProvider`) ask the device owner's check they're given once per action, a Privy account's as a seed account's;
    /// `approvalAuthenticates` follows it, so a screen runs an action on its tap only where a prompt will come; and the
    /// check they're given in the app is `BiometricGate`'s.
    func testTheAppsFactoriesAskTheOwnersCheckOncePerAction() async throws {
        let app = Session(config: .current, backend: SocialSession(config: .current))
        let seedOwner = Address(literal: "0x00000000000000000000000000000000000000cc")
        let privyOwner = Address(literal: "0x00000000000000000000000000000000000000dd")
        addTeardownBlock {
            for evm in [seedOwner, privyOwner] {
                UserDefaults.standard.removeObject(forKey: "lite.stellar.\(evm)")
                UserDefaults.standard.removeObject(forKey: DyorHQLiteKeys.privyKey(evm))
            }
        }
        DyorHQLiteKeys.store(address, for: seedOwner)
        XCTAssertTrue(DyorHQLiteKeys.keep(PrivyStellarWallet(walletId: "wl1", address: address), for: privyOwner,
                                          epoch: PrivyLookupEpochs.shared.epoch(privyOwner)))
        let accounts: [(Session.Account, Bool)] = [
            (Session.Account(address: seedOwner, method: .emailPassword, label: nil, stellar: address), false),
            (Session.Account(address: seedOwner, method: .imported, label: nil, stellar: address), false),
            (Session.Account(address: privyOwner, method: .apple, label: nil, stellar: address), true),
            (Session.Account(address: privyOwner, method: .google, label: nil, stellar: address), true),
        ]
        for (account, privy) in accounts {
            let label = "\(account.method)"
            let asked = Asked()
            let keys = try XCTUnwrap(DyorHQLiteKeys.provider(for: account, session: app, owner: counted(asked)), label)
            XCTAssertEqual(keys is RemoteKeyProvider, privy, label)
            XCTAssertEqual(keys is GatedSeedKeyProvider, !privy, label)
            XCTAssertTrue(keys.approvalAuthenticates, "\(label): a phone with a passcode asks, so the tap runs the action")
            let failure = await oneAction(keys)
            XCTAssertNil(failure, label)
            XCTAssertEqual(asked.prompts, 1, "\(label): once for the action")
            _ = await oneAction(keys)
            XCTAssertEqual(asked.prompts, 2, "\(label): and once for the next, nothing kept between them")

            let refused = Asked()
            let cancelled = await oneAction(try XCTUnwrap(DyorHQLiteKeys.provider(for: account, session: app, owner: counted(refused, allow: false))))
            XCTAssertEqual(cancelled, .cancelled, "\(label): a cancelled prompt starts nothing")

            let none = Asked()
            let unchecked = try XCTUnwrap(DyorHQLiteKeys.provider(for: account, session: app, owner: counted(none, passcode: false)))
            XCTAssertFalse(unchecked.approvalAuthenticates, "\(label): no passcode, so the screens show the review and wait for Confirm")
            let signedOnConfirm = await oneAction(unchecked)
            XCTAssertNil(signedOnConfirm, label)
            XCTAssertEqual(none.prompts, 0, label)

            // The app's own: BiometricGate's check, whatever this device says it can do.
            let appKeys = try XCTUnwrap(DyorHQLiteKeys.provider(for: account, session: app), label)
            XCTAssertEqual(appKeys.approvalAuthenticates, BiometricGate.canAuthenticateOwner, label)
        }

        // privyProvider itself, as `resolvePrivy` calls it.
        let asked = Asked()
        let wallet = PrivyStellarWallet(walletId: "wl1", address: address)
        let privy = DyorHQLiteKeys.privyProvider(session: app, method: .apple, evm: privyOwner, wallet: wallet, recheck: false, owner: counted(asked))
        XCTAssertTrue(privy.approvalAuthenticates)
        let failure = await oneAction(privy)
        XCTAssertNil(failure)
        XCTAssertEqual(asked.prompts, 1)
        XCTAssertFalse(DyorHQLiteKeys.privyProvider(session: app, method: .apple, evm: privyOwner, wallet: wallet, recheck: false,
                                                    owner: counted(Asked(), passcode: false)).approvalAuthenticates)
        XCTAssertEqual(DyorHQLiteKeys.privyProvider(session: app, method: .apple, evm: privyOwner, wallet: wallet, recheck: false).approvalAuthenticates,
                       BiometricGate.canAuthenticateOwner)
        XCTAssertEqual(DyorHQLiteKeys.make(method: .imported, stellar: address, phrase: { _ in "" })?.approvalAuthenticates,
                       BiometricGate.canAuthenticateOwner)
    }
}
