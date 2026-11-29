import Foundation

// Public profiles (docs/API-lite.md: profile, profiles, handle, reports, blocks): a unique @handle and a photo per
// Stellar address, the account's blocks and its reports. The JSON is camelCase. A field the server adds later is
// ignored, and an optional one it leaves out reads as unset, so a newer or older server's answer still decodes.

/// `GET /v1/profile` and `POST /v1/profile` (session): the account's own profile. Every field but the address is nil
/// while unset.
public struct StellarProfile: Codable, Equatable, Hashable, Sendable {
    public let address: String
    /// The handle without its @: 3 to 20 of a–z, 0–9 and `_`, stored lowercase.
    public let handle: String?
    /// The photo's public URL: always one of the account's own uploads, and shown only once the server checked it.
    public let avatarUrl: String?
    /// DyorHQ hid this profile from everyone else (moderation). Its owner still reads it here. False when the server
    /// leaves it out.
    public let hidden: Bool
    /// When the handle may change again (one change a day once it is first set), ISO 8601; nil when it may change now.
    public let handleChangeableAt: String?

    public init(address: String, handle: String? = nil, avatarUrl: String? = nil, hidden: Bool = false, handleChangeableAt: String? = nil) {
        self.address = address
        self.handle = handle
        self.avatarUrl = avatarUrl
        self.hidden = hidden
        self.handleChangeableAt = handleChangeableAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        address = try c.decode(String.self, forKey: .address)
        handle = try c.decodeIfPresent(String.self, forKey: .handle)
        avatarUrl = try c.decodeIfPresent(String.self, forKey: .avatarUrl)
        hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
        handleChangeableAt = try c.decodeIfPresent(String.self, forKey: .handleChangeableAt)
    }
}

/// `GET /v1/profiles` (public): another account's public face. A hidden profile, and with the session's token one the
/// account blocked, is never in the answer.
public struct PublicProfile: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let address: String
    public let handle: String?
    public let avatarUrl: String?

    public var id: String { address }

    public init(address: String, handle: String? = nil, avatarUrl: String? = nil) {
        self.address = address
        self.handle = handle
        self.avatarUrl = avatarUrl
    }
}

/// One field of a profile save (`LiteAPI.saveProfile`): left as it is, which leaves it out of the request; cleared,
/// which sends it as null; or set to a value.
public enum StellarFieldChange<Value: Encodable & Equatable & Sendable>: Equatable, Sendable {
    case unchanged
    case cleared
    case set(Value)

    /// Writes the field as the server reads it: nothing for `unchanged`, null for `cleared`, the value for `set`.
    func encode<Key: CodingKey>(into container: inout KeyedEncodingContainer<Key>, forKey key: Key) throws {
        switch self {
        case .unchanged: break
        case .cleared: try container.encodeNil(forKey: key)
        case .set(let value): try container.encode(value, forKey: key)
        }
    }
}

/// What a report says a profile is (`POST /v1/reports`).
public enum StellarReportReason: String, Codable, CaseIterable, Sendable {
    case spam, impersonation, offensive, other
}

/// `GET /v1/handle/:handle/available` (public). `reason` when it isn't: "format", "reserved", "blocked", "taken" or
/// "held" (given up by another account less than 14 days ago); a reason a newer server adds reads as it is sent.
public struct StellarHandleAvailability: Codable, Equatable, Sendable {
    public let available: Bool
    public let reason: String?

    public init(available: Bool, reason: String? = nil) {
        self.available = available
        self.reason = reason
    }
}

extension LiteAPI {
    /// The body of `POST /v1/profile`: only the fields that change, a cleared one as null.
    struct ProfileSave: Encodable {
        let handle: StellarFieldChange<String>
        let avatarUrl: StellarFieldChange<String>

        enum CodingKeys: String, CodingKey { case handle, avatarUrl }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try handle.encode(into: &container, forKey: .handle)
            try avatarUrl.encode(into: &container, forKey: .avatarUrl)
        }
    }

    /// The account's own profile (a session read).
    public func profile() async throws -> StellarProfile { try await request("GET", "profile") }

    /// Saves the account's own profile and returns it as it now stands: a field left `unchanged` stays as it is, a
    /// `cleared` one goes. `avatarUrl` must be one of the account's own uploads (`uploadTicket`'s `publicUrl`) that the
    /// server has checked: right after the upload it may still answer 400 `bad_image` with `detail.state` "pending".
    public func saveProfile(handle: StellarFieldChange<String> = .unchanged, avatarUrl: StellarFieldChange<String> = .unchanged) async throws -> StellarProfile {
        try await request("POST", "profile", body: ProfileSave(handle: handle, avatarUrl: avatarUrl))
    }

    /// Deletes the account's profile, its photo, the reports it made and the blocks it made (account deletion). The
    /// answer has no body.
    public func deleteProfile() async throws { try await call("DELETE", "profile") }

    /// Other accounts' public profiles, at most 50 addresses per request (the server's cap): an address with none to
    /// show (no profile, a hidden one, or one the account blocked) is left out of the answer. A public read that carries
    /// the session's token while one is held, so the server can leave out the account's blocked users
    /// (`Access.publicPending`). The answer without the token may be cached for everyone at the same URL, so this read
    /// is never answered from this iPhone's URL cache. No addresses asks nothing.
    public func profiles(addresses: [String]) async throws -> [PublicProfile] {
        struct R: Decodable { let profiles: [PublicProfile] }
        guard !addresses.isEmpty else { return [] }
        let r: R = try await request("GET", Self.path("profiles", ["addresses": addresses.joined(separator: ",")]), access: .publicPending, fresh: true)
        return r.profiles
    }

    /// Whether `handle` (without its @) could be had now. Public, with the session's token while one is held
    /// (`Access.publicPending`): the server then answers for the account, so its own handle, and a handle it gave up
    /// less than 14 days ago (held for it), are available to it.
    public func handleAvailable(_ handle: String) async throws -> StellarHandleAvailability {
        try await request("GET", "handle/\(Self.segment(handle))/available", access: .publicPending)
    }

    /// Reports `address`'s profile to DyorHQ, with an optional note (the server takes up to 200 characters). A nil note
    /// is left out of the request. The answer has no body.
    public func report(address: String, reason: StellarReportReason, note: String? = nil) async throws {
        struct Body: Encodable { let address: String; let reason: StellarReportReason; let note: String? }
        try await call("POST", "reports", body: Body(address: address, reason: reason, note: note))
    }

    /// Blocks `address`: its handle and photo are left out of the account's public reads from then on.
    public func block(_ address: String) async throws { try await call("POST", "blocks", body: ["address": address]) }

    public func unblock(_ address: String) async throws { try await call("DELETE", "blocks/\(Self.segment(address))") }

    /// The addresses the account blocked.
    public func blocks() async throws -> [String] {
        struct R: Decodable { let blocked: [String] }
        let r: R = try await request("GET", "blocks")
        return r.blocked
    }

    /// A call whose answer has no body to read (204), as its route's class has it.
    func call(_ method: String, _ path: String, access: Access = .session, timeout: TimeInterval = 60) async throws {
        _ = try await send(method, path, body: nil, access: access, timeout: timeout)
    }

    func call<B: Encodable>(_ method: String, _ path: String, body: B, access: Access = .session, timeout: TimeInterval = 60) async throws {
        _ = try await send(method, path, body: try JSONEncoder().encode(body), access: access, timeout: timeout)
    }
}
