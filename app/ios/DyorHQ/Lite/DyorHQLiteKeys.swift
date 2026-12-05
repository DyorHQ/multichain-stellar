// The account's Stellar key, from the secret it already has (docs/ARCHITECTURE.md §3.2), and how it signs: the sign-in
// silently, each action as Monad's Confirm does (docs/DESIGN-stellar-parity.md §1.1 decision 6, §5.8, §7.2, §8.7).
#if STELLAR_LITE
import DyorKit
import DyorLite
import Foundation
import StellarKit

enum DyorHQLiteKeys {
    /// The Stellar address of `evm`'s account on this iPhone (public), stored once its key was derived here; nil before.
    /// An email & password or imported account has it only with its seed in the Keychain (`LiteKeyBootstrap.save`), so
    /// for them it also says the Stellar key is on this iPhone (`LiteGate.availability`). After a reinstall, which deletes
    /// the app's preferences and keeps its Keychain (the account's Monad key with it), it is the seed's account the
    /// Keychain still holds for `evm` (`keptSeedAccount`), stored again here.
    static func stellarAddress(for evm: Address, defaults: UserDefaults = .standard) -> String? {
        if let stellar = defaults.string(forKey: key(evm)) {
            keepSeedAccount(stellar, for: evm)
            return stellar
        }
        guard let stellar = keptSeedAccount(for: evm) else { return nil }
        store(stellar, for: evm, defaults: defaults)
        return stellar
    }

    /// A seed kept before the Keychain also named its account (an import or a password sign-in on an earlier build):
    /// named now, beside it, so that a reinstall finds it as it finds one kept since (`LiteKeyBootstrap.save`). Looked at
    /// once per account each launch; an address with no seed here (a passkey or Privy account's) is never named.
    private static func keepSeedAccount(_ stellar: String, for evm: Address) {
        let owner = evm.checksummed
        guard SeedAccountChecks.shared.first(owner), StellarKeychain.account(owner: owner) == nil,
              StellarKeychain.hasSeed(account: stellar) else { return }
        try? StellarKeychain.saveAccount(stellar, owner: owner)
    }

    static func store(_ stellar: String, for evm: Address, defaults: UserDefaults = .standard) { defaults.set(stellar, forKey: key(evm)) }
    fileprivate static func key(_ evm: Address) -> String { "lite.stellar.\(evm)" }

    /// The Stellar account an import or a password sign-in kept a seed for, for `evm` (`LiteKeyBootstrap.save`), while
    /// that seed is still in the Keychain; nil otherwise.
    static func keptSeedAccount(for evm: Address) -> String? {
        guard let stellar = StellarKeychain.account(owner: evm.checksummed),
              let id = StellarAccountID(stellar), id.kind == .account, id.checksummed == stellar,
              StellarKeychain.hasSeed(account: stellar) else { return nil }
        return stellar
    }

    /// The network the Keychain files the sessions under: the one the app is on (seeds are filed per account, for
    /// every network).
    static var network: String { LiteGate.pinned.network.name }

    /// The provider for the signed-in account, made without a prompt; nil while its Stellar address isn't known (a passkey
    /// account before its setup ceremony, a Privy account before its first switch). A seed or Privy account signs its
    /// sign-in with no prompt and asks for Face ID or the passcode once per confirmed action, whatever App Lock says (App
    /// Lock governs opening the app; docs/DESIGN-stellar-native.md §2.4); a passkey account asks for its passkey once per
    /// confirmed action; a watched address signs nothing.
    @MainActor
    static func provider(session: Session, settings: AppSettings) -> LiteKeyProvider? {
        guard let account = session.account else { return nil }
        return provider(for: account, session: session)
    }

    /// `account`'s provider, as `provider(session:settings:)` makes it for the signed-in one; `owner` is the device
    /// owner's check its actions ask (the app's is `BiometricGate`; tests count theirs).
    @MainActor
    static func provider(for account: Session.Account, session: Session, owner: StellarOwnerCheck = .biometricGate) -> LiteKeyProvider? {
        guard let stellar = stellarAddress(for: account.address) else { return nil }
        let evm = account.address
        if isPrivy(account.method) {
            // A Privy account: its wallet, as this iPhone checked and kept it (`resolvePrivy`), confirmed at Privy again
            // before the session's first signature.
            guard let wallet = keptPrivyWallet(for: evm), wallet.address == stellar else { return nil }
            return privyProvider(session: session, method: account.method, evm: evm, wallet: wallet, recheck: true, owner: owner)
        }
        let mera = session.mera
        return make(method: account.method, stellar: stellar, owner: owner, phrase: { _ in try await passkeyPhrase(mera, evm: evm) })
    }

    /// The provider as hosts asked for it before decision 6.
    @available(*, deprecated, message: "Pass the app's settings.")
    @MainActor
    static func provider(session: Session) -> LiteKeyProvider? {
        guard let account = session.account, let stellar = stellarAddress(for: account.address) else { return nil }
        let evm = account.address
        let mera = session.mera
        return make(method: account.method, stellar: stellar, phrase: { _ in try await passkeyPhrase(mera, evm: evm) })
    }

    /// The provider for an account signed in with `method` whose Stellar address is `stellar`: the Keychain's seed for an
    /// email & password or imported account, which asks the device owner once per action; the passkey for a passkey
    /// account (`phrase` runs one ceremony and returns the words). Nil for the methods whose keys DyorHQ doesn't hold.
    /// `owner` is the device owner's check a seed account's actions ask (the app's is `BiometricGate`).
    static func make(method: Session.Method, stellar: String, owner: StellarOwnerCheck = .biometricGate,
                     phrase: @escaping @Sendable (String) async throws -> String) -> LiteKeyProvider? {
        switch method {
        case .meraPasskey:
            return PhraseKeyProvider(address: stellar, methodLabel: method.title, phrase: phrase)
        case .emailPassword, .imported:
            return GatedSeedKeyProvider(address: stellar, methodLabel: method.title, network: network, ownerCheck: owner)
        case .watchOnly:
            // A watched address: every screen reads it in the public view, and nothing signs.
            return WatchOnlyKeyProvider(address: stellar)
        case .apple, .google, .email, .passkey:
            return nil
        }
    }

    /// A passkey account's setup ceremony (`LiteSession`'s `setupKey`), for `evm`'s account only: one passkey prompt,
    /// whose words give the account's Stellar address, stored here, and the signer of that one run. Passkey accounts only:
    /// a seed account's key is in the Keychain, and its sign-in and setup never need a ceremony.
    @MainActor
    static func setupKey(session: Session, evm: Address, reason: String) async throws -> LiteSession.UnlockResult {
        guard let account = session.account, account.address == evm, account.method == .meraPasskey else {
            throw LiteSession.Failure.keyNotOnDevice
        }
        let mera = session.mera
        // The ceremony that just made or opened the account gave its key too: the setup right after it asks nothing
        // more (`StellarPasskeyHandoff`). Any other time, one ceremony.
        let signer: StellarSigner
        if let handed = StellarPasskeyHandoff.shared.take(for: evm) {
            signer = handed
        } else {
            signer = try StellarDerivation.sep5(mnemonic: try await passkeyPhrase(mera, evm: evm))
        }
        store(signer.address, for: evm)
        session.refreshStellarAddress()
        let keys = PhraseKeyProvider(address: signer.address, methodLabel: account.method.title) { _ in try await passkeyPhrase(mera, evm: evm) }
        return LiteSession.UnlockResult(keys: keys, signer: signer)
    }

    /// The setup ceremony as hosts named it before decision 6.
    @available(*, deprecated, renamed: "setupKey(session:evm:reason:)")
    @MainActor
    static func unlock(session: Session, evm: Address, reason: String) async throws -> LiteSession.UnlockResult {
        try await setupKey(session: session, evm: evm, reason: reason)
    }

    /// The passkey account's recovery phrase, from one ceremony pinned to `evm`'s passkey. A cancelled ceremony and another
    /// account's passkey are said as the setup run says them.
    @MainActor
    private static func passkeyPhrase(_ mera: MeraSession, evm: Address) async throws -> String {
        do {
            return try await mera.revealPhrase(expecting: evm).joined(separator: " ")
        } catch PasskeyCeremony.Failure.cancelled {
            throw LiteSession.Failure.cancelled
        } catch PasskeyCeremony.Failure.wrongCredential, MeraSession.Failure.differentPasskey {
            throw LiteSession.Failure.otherAccountsKey
        }
    }

    /// Sign-out and erase (`LiteKeyBootstrap.forget`): the session's refresh token family is revoked (in the background,
    /// best effort), then the Stellar seed, session and account kept for `evm` go, with DyorHQLite's notes about the account (set up,
    /// signed out of Stellar, the transfers it was told about, its own public profile and the accounts it blocked as
    /// `ProfileStore` saved them), the Stellar figures saved for it (`StellarSaved`), the remembered address, and what the
    /// network switch of earlier builds remembered for it. Call before UserDefaults is wiped: it holds the Stellar address
    /// the Keychain items are filed under.
    static func forget(evm: Address) {
        let defaults = UserDefaults.standard
        // A Privy wallet lookup under way keeps nothing now.
        PrivyLookupEpochs.shared.forgot(evm)
        if let stellar = stellarAddress(for: evm) {
            // Every network's: the app's sign-out signs out of Mainnet and Testnet alike.
            for network in LiteGate.networks { revokeSession(of: stellar, network: network) }
            StellarKeychain.erase(account: stellar)
            let setUp = LiteSession.setUpNetworks.map { LiteSession.activatedKey(stellar, network: $0) }
            for note in setUp + [LiteSession.signedOutKey(stellar), "lite.notified.\(stellar)", ProfileStore.savedKey(stellar)] {
                defaults.removeObject(forKey: note)
            }
        }
        StellarKeychain.eraseAccount(owner: evm.checksummed)
        for network in LiteGate.networks { StellarSaved.shared(for: network).forget(evm) }
        defaults.removeObject(forKey: key(evm))
        defaults.removeObject(forKey: privyKey(evm))
        // What the network switch of earlier builds kept for the account (its network, its intro, an older key).
        for note in ["network.\(evm)", "network.stellarIntroSeen.\(evm)", "lite.mode.\(evm)"] { defaults.removeObject(forKey: note) }
        StellarOnlyStore.clear(defaults: defaults)
    }

    /// Ends `stellar`'s session on `network` on this iPhone, as Sign out of Stellar does on the network the app is on:
    /// its refresh token is revoked (best effort) and the saved session goes. The key stays.
    static func endSession(of stellar: String, network: StellarNetwork) {
        revokeSession(of: stellar, network: network)
        StellarKeychain.eraseSession(account: stellar, network: network.name)
    }

    /// Asks `network`'s Lite API to revoke the refresh token kept for `stellar` there and the tokens it rotated into
    /// (§5.9): read now, before the Keychain item goes, and sent from a task of its own, so the sign-out never waits on
    /// the network.
    private static func revokeSession(of stellar: String, network: StellarNetwork) {
        guard let refresh = StellarKeychain.refreshToken(account: stellar, network: network.name)?.token,
              let api = LiteGate.apiURL(for: network) else { return }
        let name = network.name
        Task.detached(priority: .utility) {
            await LiteAPI(baseURL: api, network: name).revoke(refreshToken: refresh)
        }
    }
}

/// The Stellar seed of an email & password or imported account, kept in this iPhone's Keychain (`StellarKeychain`).
/// The sign-in challenge is signed with no prompt, as a SEP-53 message signature that can't stand for a transaction's
/// (§5.8); an action asks for Face ID or the passcode once, as it starts, whatever App Lock says
/// (docs/DESIGN-stellar-native.md §2.4), through `BiometricGate` so the privacy cover stays off behind the prompt
/// (RootView); a phone with no passcode can't check its owner, and its actions sign on the user's own Confirm
/// (`approvalAuthenticates`). Showing the secret key always asks. The seed is read for each signature and dropped with
/// its signer, so nothing secret outlives one signature.
struct GatedSeedKeyProvider: LiteKeyProvider {
    let address: String
    let methodLabel: String
    let network: String
    let canSign = true
    let canExportSecret = true
    let signsInSilently = true
    /// The account's seed, read from the Keychain for each signature.
    let seed: @Sendable () -> [UInt8]?
    /// The device owner's check: `BiometricGate` in the app; tests count theirs.
    let ownerCheck: StellarOwnerCheck

    init(address: String, methodLabel: String, network: String, seed: (@Sendable () -> [UInt8]?)? = nil,
         ownerCheck: StellarOwnerCheck = .biometricGate) {
        self.address = address
        self.methodLabel = methodLabel
        self.network = network
        self.seed = seed ?? { StellarKeychain.seed(account: address) }
        self.ownerCheck = ownerCheck
    }

    /// The sign-in challenge's SEP-53 signature, with no prompt: `LiteAPI.signIn` asks for nothing but a challenge of the
    /// exact expected shape, and checks the signature before it is sent.
    func signInSignature(for message: String) async throws -> String {
        try StellarSeedSigningRun.signer(seed: seed, address: address).signMessage(message)
    }

    /// Whether an action asks for Face ID or the passcode: wherever this iPhone can check its owner (a passcode is set).
    @MainActor var approvalAuthenticates: Bool { ownerCheck.canAuthenticate() }

    /// One confirmed action: Face ID or the passcode once, whatever App Lock says; a phone with no passcode asks nothing,
    /// and the action signs on the user's own Confirm (the screens wait for it: `approvalAuthenticates`). A cancelled
    /// prompt throws `.cancelled`: nothing was signed.
    func beginSigning(reason: String) async throws -> LiteSigningRun {
        if await ownerCheck.canAuthenticate() {
            guard await ownerCheck.authenticate(reason) else { throw LiteSession.Failure.cancelled }
        }
        return StellarSeedSigningRun(address: address, seed: seed)
    }

    /// The Stellar secret key (S…): always the device owner's check first, whatever App Lock says.
    func revealSecret(reason: String) async throws -> String {
        guard await ownerCheck.authenticate(reason) else { throw LiteSession.Failure.cancelled }
        return try StellarSeedSigningRun.signer(seed: seed, address: address).secret
    }
}

/// One confirmed action's signing for a seed account: each signer reads the Keychain, with no prompt (the action's one
/// owner's check, where the iPhone can make it, came before it), for one signature. After `end()` it gives none.
final class StellarSeedSigningRun: LiteSigningRun, @unchecked Sendable {
    private let address: String
    private let seed: @Sendable () -> [UInt8]?
    private let lock = NSLock()
    private var ended = false

    init(address: String, seed: @escaping @Sendable () -> [UInt8]?) {
        self.address = address
        self.seed = seed
    }

    func signer(reason: String) async throws -> any StellarHashSigner {
        guard !lock.withLock({ ended }) else { throw LiteSession.Failure.cancelled }
        return try Self.signer(seed: seed, address: address)
    }

    func end() { lock.withLock { ended = true } }

    /// The account's signer from its seed: no seed is no key on this iPhone, another account's seed is refused.
    static func signer(seed: () -> [UInt8]?, address: String) throws -> StellarSigner {
        guard let bytes = seed() else { throw LiteSession.Failure.keyNotOnDevice }
        let signer = try StellarSigner(seed: bytes)
        guard signer.address == address else { throw KeyError.badSeed }
        return signer
    }
}

/// The device owner's check an account's actions ask: `biometricGate` in the app, a counted one in tests.
struct StellarOwnerCheck: Sendable {
    /// Whether the device can verify its owner at all (a passcode is set).
    let canAuthenticate: @MainActor @Sendable () -> Bool
    /// The prompt, with its reason; false when it was cancelled or failed.
    let authenticate: @MainActor @Sendable (String) async -> Bool

    /// Face ID or the passcode through `BiometricGate`, so the privacy cover stays off behind the prompt.
    static let biometricGate = StellarOwnerCheck(canAuthenticate: { BiometricGate.canAuthenticateOwner },
                                                 authenticate: { reason in await BiometricGate.authenticate(reason: reason) })

    /// The same check as DyorLite's providers take it (a Privy account's `RemoteKeyProvider`): a cancelled or failed
    /// prompt throws `.cancelled`.
    var lite: LiteOwnerCheck {
        LiteOwnerCheck(canAuthenticate: canAuthenticate, authenticate: { [authenticate] reason in
            guard await authenticate(reason) else { throw LiteSession.Failure.cancelled }
        })
    }
}

/// The accounts `DyorHQLiteKeys.stellarAddress(for:)` has looked at for a seed the Keychain doesn't name yet, this launch.
final class SeedAccountChecks: @unchecked Sendable {
    static let shared = SeedAccountChecks()

    private let lock = NSLock()
    private var checked: Set<String> = []

    /// True the first time `owner` is asked about this launch.
    func first(_ owner: String) -> Bool { lock.withLock { checked.insert(owner).inserted } }
}

/// Hooks for the two sign-in paths that hold their secret only briefly (docs/INTEGRATION-ios.md §4): the email v2 log-in
/// and bind (`Session.logInWithPassword` / `bindEmailPassword`, where seed and pepper are in hand) and the import flow
/// (`ImportWalletView.runImport`, which still has the phrase or key) call these while they still have the secret.
enum LiteKeyBootstrap {
    static func didDeriveEmailWallet(seed: Data, pepper: Data, evm: Address) {
        guard let signer = try? StellarDerivation.emailV2(seed: [UInt8](seed), pepper: [UInt8](pepper)) else { return }
        save(signer, evm: evm)
    }

    static func didImport(privateKey: Data, evm: Address) {
        guard let signer = try? StellarDerivation.fromSecp256k1(privateKey: [UInt8](privateKey)) else { return }
        save(signer, evm: evm)
    }

    static func didImport(phrase: String, evm: Address) {
        // The words exactly as DyorKit's WalletImport reads them (lowercased, any whitespace), so the Stellar key comes
        // from the same BIP-39 seed as the imported Monad key.
        let words = phrase.lowercased().split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" })
        guard let signer = try? StellarDerivation.sep5(mnemonic: words.joined(separator: " ")) else { return }
        save(signer, evm: evm)
    }

    /// Sign-out and erase: everything Stellar kept for `evm` (`DyorHQLiteKeys.forget`). Call before UserDefaults is wiped.
    static func forget(evm: Address) {
        DyorHQLiteKeys.forget(evm: evm)
    }

    private static func save(_ signer: StellarSigner, evm: Address) {
        guard let seed = try? StrKey.decode(.seed, signer.secret) else { return }
        // Remember the address only once the seed is in the Keychain: an address without its seed can't sign.
        guard (try? StellarKeychain.saveSeed(seed, account: signer.address)) != nil else { return }
        // Beside the seed too, which a reinstall keeps as it keeps the account's Monad key (`stellarAddress(for:)`).
        try? StellarKeychain.saveAccount(signer.address, owner: evm.checksummed)
        DyorHQLiteKeys.store(signer.address, for: evm)
    }
}
#endif
