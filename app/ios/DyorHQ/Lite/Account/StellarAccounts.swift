// The Stellar side of the signed-in account (docs/DESIGN-stellar-native.md §2.1, §2.2): accounts made from a Stellar key
// or a watched address, the passkey's key handed from its ceremony to the setup, and the account's one Stellar session.
#if STELLAR_LITE
import CryptoKit
import DyorKit
import DyorLite
import Foundation
import StellarKit

/// An account that never had a wallet on Monad: one made from a Stellar key of the user's own (a recovery phrase's
/// SEP-5 key or an S… secret key, kept in this iPhone's Keychain) or a watched Stellar address. `Session` restores it
/// at launch from here. Only public facts are kept: the address, the method and the internal id filed under.
enum StellarOnlyStore {
    private static let key = "session.stellarOnly"

    /// The id such an account is filed under where the app files by `Session.Account.address`: 20 bytes made from the
    /// Stellar address, so the same address always files under the same id. It names no wallet on any network and is
    /// never shown.
    static func internalID(for stellar: String) -> Address {
        let digest = SHA256.hash(data: Data("dyorhq/stellar-account/v1:\(stellar)".utf8))
        return Address(data: Data(digest.prefix(20)))!
    }

    /// Whether `account` is one of these: its id is the one made from its Stellar address.
    static func isStellarOnly(_ account: Session.Account) -> Bool {
        guard let stellar = account.stellar else { return false }
        return account.address == internalID(for: stellar)
    }

    /// The account kept here, when its key is still where it signs: an imported one needs its seed in the Keychain.
    static func load(defaults: UserDefaults = .standard) -> Session.Account? {
        guard let data = defaults.data(forKey: key), let account = try? JSONDecoder().decode(Session.Account.self, from: data),
              let stellar = account.stellar, isStellarOnly(account) else { return nil }
        switch account.method {
        case .watchOnly: return account
        case .imported: return StellarKeychain.hasSeed(account: stellar) ? account : nil
        default: return nil
        }
    }

    /// Keeps `signer`'s seed in the Keychain and the account here; nil when the Keychain refused the seed.
    static func keep(_ signer: StellarSigner, defaults: UserDefaults = .standard) -> Session.Account? {
        guard let seed = try? StrKey.decode(.seed, signer.secret),
              (try? StellarKeychain.saveSeed(seed, account: signer.address)) != nil else { return nil }
        let id = internalID(for: signer.address)
        try? StellarKeychain.saveAccount(signer.address, owner: id.checksummed)
        DyorHQLiteKeys.store(signer.address, for: id, defaults: defaults)
        let account = Session.Account(address: id, method: .imported, label: nil, stellar: signer.address)
        save(account, defaults: defaults)
        return account
    }

    /// A watched Stellar account. It reads at once, in the public view: there is nothing to set up for an address
    /// nobody here holds the key of.
    static func watch(_ stellar: String, defaults: UserDefaults = .standard) -> Session.Account {
        let id = internalID(for: stellar)
        DyorHQLiteKeys.store(stellar, for: id, defaults: defaults)
        // Nothing to set up on any network: watching reads at once on Mainnet and Testnet alike.
        for network in LiteSession.setUpNetworks { defaults.set(true, forKey: LiteSession.activatedKey(stellar, network: network)) }
        let account = Session.Account(address: id, method: .watchOnly, label: nil, stellar: stellar)
        save(account, defaults: defaults)
        return account
    }

    private static func save(_ account: Session.Account, defaults: UserDefaults) {
        defaults.set(try? JSONEncoder().encode(account), forKey: key)
    }

    static func clear(defaults: UserDefaults = .standard) { defaults.removeObject(forKey: key) }
}

/// A passkey account's Stellar key, in memory, from the ceremony that just made or opened the account until the setup
/// that follows takes it (docs/DESIGN-stellar-native.md §2.1): a new account is set up from one Face ID. It is held for
/// `lifetime` at most (dropped when it runs out, whether or not the setup took it), for that account only, given out
/// once, and dropped when the app leaves the foreground or the account signs out. Nothing is stored but the account's
/// Stellar address, which is public; any later signature asks for the passkey, as before.
@MainActor
final class StellarPasskeyHandoff {
    static let shared = StellarPasskeyHandoff()
    /// How long the setup has to take the key: as long as a setup run's own signer may sit idle.
    static let lifetime: TimeInterval = 120

    private var held: (owner: Address, signer: StellarSigner, until: Date)?
    private var expiry: Task<Void, Never>?
    var now: () -> Date = Date.init
    /// How long a key handed over waits for the setup (`Self.lifetime`; tests shorten it).
    var lifetime: TimeInterval = StellarPasskeyHandoff.lifetime

    /// The ceremony's account output for `account`: its recovery phrase is the Stellar key's too (SEP-5). An output
    /// that gives no phrase for this account hands nothing over, and the setup asks for the passkey itself.
    func opened(prf: Data, account: Address) {
        drop()
        guard let words = Mera.RecoveryPhrase.words(prf: prf, account: account),
              let signer = try? StellarDerivation.sep5(mnemonic: words.joined(separator: " ")) else { return }
        DyorHQLiteKeys.store(signer.address, for: account)
        held = (account, signer, now().addingTimeInterval(lifetime))
        // Dropped when its time runs out, even if no setup ever takes it (one that failed before `take`).
        expiry = Task { [weak self, lifetime] in
            try? await Task.sleep(for: .seconds(lifetime))
            guard !Task.isCancelled else { return }
            self?.held = nil
        }
    }

    /// The key for `owner`'s setup, once: nil when none was handed over for it, it was taken, or its time ran out.
    func take(for owner: Address) -> StellarSigner? {
        defer { held = nil }
        guard let held, held.owner == owner, held.until > now() else { return nil }
        return held.signer
    }

    /// Whether a key waits for `owner`'s setup: the setup can then start with no prompt.
    func waits(for owner: Address) -> Bool {
        guard let held else { return false }
        return held.owner == owner && held.until > now()
    }

    /// The app left the foreground, or the account signed out: nothing is held.
    func drop() {
        held = nil
        expiry?.cancel()
        expiry = nil
    }

    /// Whether a key is held at all, for any account (tests).
    var holdsKey: Bool { held != nil }
}

/// The signed-in account's Stellar session (`LiteSession`): one per account, made the first time it is asked for and
/// kept until another account signs in or this one signs out, so onboarding's setup and the app behind it are the same
/// session. Its key provider is the sign-in method's own, with nothing gating it: a passkey account's setup ceremony
/// derives its key (or takes the one its sign-in ceremony just gave), a Privy account's wallet is found or made at its
/// first run, a seed account's key is in the Keychain, a watched address signs nothing.
@MainActor
@Observable
final class StellarSessions {
    /// Made while the root's body is read: not observed, so making it never asks for that body again.
    @ObservationIgnored private(set) var current: (owner: Address, network: StellarNetwork, session: LiteSession)?

    /// Why an account can't use the app yet; nil when it can.
    enum Blocked: Equatable {
        /// An email & password account signed in before its Stellar key was derived: signing in again derives it.
        case signInAgain
        /// A wallet imported before its Stellar key was derived: importing it again derives it.
        case importAgain
        /// No API in this build.
        case notConfigured
    }

    static func blocked(_ account: Session.Account) -> Blocked? {
        guard LiteGate.apiURL != nil else { return .notConfigured }
        switch account.method {
        case .emailPassword: return account.stellar == nil ? .signInAgain : nil
        case .imported: return account.stellar == nil ? .importAgain : nil
        case .meraPasskey, .apple, .google, .email, .passkey: return nil
        case .watchOnly: return account.stellar == nil ? .importAgain : nil
        }
    }

    /// Whether `account` is set up on this iPhone on `network` (the one the app is on): its Stellar address is known and
    /// its setup on that network finished here. An account set up on Testnet has its Mainnet setup still ahead.
    static func isSetUp(_ account: Session.Account, network: StellarNetwork = LiteGate.network,
                        defaults: UserDefaults = .standard) -> Bool {
        guard let stellar = account.stellar else { return false }
        return defaults.bool(forKey: LiteSession.activatedKey(stellar, network: network.name))
    }

    /// The session of `account`, the one signed in to `app`, on the network the app is on (`LiteGate.network`): nil for
    /// an account that can't use the app yet (`blocked`). After a switch of network, the next read makes the account's
    /// session for the new network with the same key, and the old one goes: nobody signs in again.
    func session(for account: Session.Account, app: Session, settings: AppSettings,
                 network: StellarNetwork = LiteGate.network) -> LiteSession? {
        if let current, current.owner == account.address, current.network == network { return current.session }
        guard Self.blocked(account) == nil else {
            drop()
            return nil
        }
        // The other network's session stops renewing and signing (as when the app leaves the foreground), then goes.
        if let current {
            current.session.appDidEnterBackground()
            drop()
        }
        let made = Self.make(for: account, app: app, settings: settings)
        current = (account.address, network, made)
        StellarLiveSession.hold(made, owner: account.address)
        return made
    }

    /// Nobody is signed in, or another account is: the session kept goes.
    func drop() {
        guard current != nil else { return }
        current = nil
        StellarLiveSession.hold(nil, owner: nil)
        StellarPasskeyHandoff.shared.drop()
    }

    /// How `method`'s Stellar session signs in for its setup: a passkey ceremony (its first setup on an iPhone can read
    /// the account only inside it), Privy's Stellar wallet found at the first run, a seed in the Keychain, or nothing (a
    /// watched address, never set up). Onboarding's read before any setup depends on it.
    enum SignInKind: Equatable {
        case ceremony, privy, seed, watch
    }

    static func signInKind(_ method: Session.Method) -> SignInKind {
        switch method {
        case .meraPasskey: .ceremony
        case .apple, .google, .email, .passkey: .privy
        case .emailPassword, .imported: .seed
        case .watchOnly: .watch
        }
    }

    private static func make(for account: Session.Account, app: Session, settings: AppSettings) -> LiteSession {
        let owner = account.address
        // Passkey accounts only: a seed account's key is in the Keychain, and its setup never needs a ceremony.
        var setupKey: (@Sendable (String) async throws -> LiteSession.UnlockResult)?
        if signInKind(account.method) == .ceremony {
            setupKey = { [app] reason in try await DyorHQLiteKeys.setupKey(session: app, evm: owner, reason: reason) }
        }
        // Privy accounts only: their Stellar wallet is found, or made, and checked at the first run, with no prompt.
        var resolveKeys: (@Sendable () async throws -> LiteKeyProvider)?
        if signInKind(account.method) == .privy {
            resolveKeys = { [app] in
                let keys = try await DyorHQLiteKeys.resolvePrivy(session: app, evm: owner)
                await MainActor.run { app.refreshStellarAddress() }
                return keys
            }
        }
        let lite = LiteSession(env: LiteGate.environment,
                               stellarAddress: DyorHQLiteKeys.stellarAddress(for: owner),
                               keys: DyorHQLiteKeys.provider(session: app, settings: settings),
                               setupKey: setupKey,
                               resolveKeys: resolveKeys)
        StellarActivityRecorder.install(on: lite, owner: owner)
        // Sign out of Stellar signs out of both networks: the other network's session goes too, and its figures.
        let network = lite.env.pinned.network
        lite.onSignOut = { stellar in
            for other in LiteGate.networks where other != network { DyorHQLiteKeys.endSession(of: stellar, network: other) }
            for each in LiteGate.networks { StellarSaved.shared(for: each).forget(owner) }
        }
        return lite
    }
}
#endif
