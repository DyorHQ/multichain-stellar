import Foundation
@_exported import LiteClient
@_exported import StellarCore

#if canImport(Security)
import Security

/// Where Lite keeps what it needs between launches, per account (the seed) and per account and network (the session):
/// - the Stellar seed for accounts whose secret isn't re-derivable at signing time (email & password, imported key):
///   Keychain, `WhenUnlockedThisDeviceOnly`, never synced, never backed up;
/// - the Lite session: its access token and the refresh token that renews it (not keys: a session only reads and
///   builds; every transaction still needs the seed). Same attributes as the seed.
/// - which Stellar account a seed was kept for, by the app's account it belongs to (public: an address names the
///   other), so that a reinstall, which keeps the Keychain, finds it. Same attributes as the seed.
/// Passkey (Mera) and phrase accounts never store a Stellar seed: it is derived from the phrase inside the signing
/// session and dropped with it.
public enum StellarKeychain {
    static let service = "fun.dyorhq.lite"

    /// The seed is filed once per account, for every network: a Stellar key is the same on mainnet and testnet, so the
    /// network toggle opens the same account on both without a second import. Builds before the toggle filed it per
    /// network (`seed.testnet.<account>`); `seed` and `hasSeed` move such an item to the network-free entry the first
    /// time they meet it, so the update needs no step of its own.
    public static func saveSeed(_ seed: [UInt8], account: String) throws {
        try save(Data(seed), key: seedKey(account))
        for network in legacyNetworks { delete(key: legacySeedKey(account, network: network)) }
    }

    public static func seed(account: String) -> [UInt8]? {
        migrateLegacySeed(account: account)
        return load(key: seedKey(account)).map { [UInt8]($0) }
    }

    /// Whether a seed is kept for `account`, without reading it (a legacy item is moved first, which reads it once).
    public static func hasSeed(account: String) -> Bool {
        migrateLegacySeed(account: account)
        return exists(key: seedKey(account))
    }

    /// Moves a seed filed per network by an earlier build to the network-free entry: testnet's first (every earlier
    /// build pinned testnet), then mainnet's. Nothing moves when the entry already exists; the legacy items are deleted
    /// only once the move is saved, so a failed save loses nothing. Returns whether a seed moved.
    @discardableResult
    public static func migrateLegacySeed(account: String) -> Bool {
        let legacy = legacyNetworks.map { legacySeedKey(account, network: $0) }.filter(exists(key:))
        guard !legacy.isEmpty else { return false }
        if !exists(key: seedKey(account)) {
            guard let data = load(key: legacy[0]), (try? save(data, key: seedKey(account))) != nil else { return false }
        }
        for key in legacy { delete(key: key) }
        return true
    }

    static let legacyNetworks = ["testnet", "mainnet"]
    static func seedKey(_ account: String) -> String { "seed.\(account)" }
    static func legacySeedKey(_ account: String, network: String) -> String { "seed.\(network).\(account)" }

    /// The Stellar account whose seed was kept for `owner` (the app's account it belongs to), kept beside that seed: iOS
    /// deletes an app's preferences with the app and keeps its Keychain items, so after a reinstall this is how the app
    /// finds the seed it kept for the account. Public, like the address it names.
    public static func saveAccount(_ account: String, owner: String) throws {
        try save(Data(account.utf8), key: "account.\(owner)")
    }

    public static func account(owner: String) -> String? {
        load(key: "account.\(owner)").flatMap { String(data: $0, encoding: .utf8) }
    }

    public static func eraseAccount(owner: String) {
        delete(key: "account.\(owner)")
    }

    /// The session, replacing the stored one whole: its access token, and the refresh token that renews it (single use,
    /// so each refresh saves its successor here). The item is this device's only, like the seed; its format is
    /// `LiteSavedSession`'s.
    public static func saveSession(token: String, expiresAt: Date, refreshToken: String? = nil, refreshExpiresAt: Date? = nil, account: String, network: String) throws {
        let saved = LiteSavedSession(token: token, expiresAt: expiresAt, refreshToken: refreshToken, refreshExpiresAt: refreshExpiresAt)
        try save(try saved.data(), key: "session.\(network).\(account)")
    }

    /// The access token. A session saved without a refresh token (or before there were any) loads the same.
    public static func session(account: String, network: String) -> (token: String, expiresAt: Date)? {
        savedSession(account: account, network: network).map { ($0.token, $0.expiresAt) }
    }

    /// The refresh token saved with the session, and when it lapses (nil when its answer didn't say); nil when the
    /// session has none.
    public static func refreshToken(account: String, network: String) -> (token: String, expiresAt: Date?)? {
        guard let saved = savedSession(account: account, network: network), let token = saved.refreshToken else { return nil }
        return (token, saved.refreshExpiresAt)
    }

    /// The session alone, refresh token included (signing out of Stellar on this iPhone): the stored seed stays, so the
    /// account signs in again without its secret being entered again.
    public static func eraseSession(account: String, network: String) {
        delete(key: "session.\(network).\(account)")
    }

    private static func savedSession(account: String, network: String) -> LiteSavedSession? {
        load(key: "session.\(network).\(account)").flatMap(LiteSavedSession.init(data:))
    }

    /// Everything Lite stored for `account`, sessions and their refresh tokens included (sign-out, account deletion,
    /// "erase this device").
    public static func erase(account: String) {
        delete(key: seedKey(account))
        for network in legacyNetworks {
            delete(key: legacySeedKey(account, network: network))
            delete(key: "session.\(network).\(account)")
        }
    }

    // ---------------------------------------------------------------------------------------------- Keychain

    private static func base(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
    }

    private static func save(_ data: Data, key: String) throws {
        delete(key: key)
        var q = base(key)
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        q[kSecAttrSynchronizable as String] = false
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    private static func load(key: String) -> Data? {
        var q = base(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    private static func exists(key: String) -> Bool {
        var q = base(key)
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    private static func delete(key: String) {
        SecItemDelete(base(key) as CFDictionary)
    }
}
#endif
