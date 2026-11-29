import Foundation
import Observation
import StellarKit

/// Public profiles on Stellar (a unique @handle and a photo per address) as the screens show them, with the account's
/// own profile, the accounts it blocked and its reports. Made by `LiteStore` with the account (`LiteStore.profiles`,
/// also `LiteSession.profiles`) and gone with it at Sign out of Stellar.
///
/// - The own profile and the blocked addresses are read with the account (`LiteStore.refreshAll`, or `refresh()` on
///   demand) and saved on this iPhone per account (`savedKey(_:)`), so Home's avatar shows at launch before anything is
///   read, and a blocked account stays hidden even when a read goes out without the session's token. Sign out of
///   Stellar forgets them, and nothing still under way brings them back.
/// - Someone else's profile (`profile(for:)`) comes from memory, kept 5 minutes; asking schedules a read. The addresses
///   asked within a short window (`batchWindow`, 50 ms) go out together, at most 50 per request. A read that fails
///   leaves what is known as it is. The own address is answered from the own profile, which shows to its owner even
///   when DyorHQ hid it from everyone else (`StellarProfile.hidden`).
/// - A blocked address shows nothing, from the moment `block(_:)` is called, on this iPhone's own list: whether the
///   server left it out of a read or not.
/// - A read that started before a change made here (a save, a block, an unblock) never undoes it when it lands later.
/// - Until the server has profiles (a profile route answers 404, as one deployed before them does), `isAvailable` is
///   false: every address shows as its short form and the screens hide editing. The next `refresh()` asks again. An
///   action that meets such a 404 throws `notYetAvailable`, worded here rather than as the route's message.
///
/// The name shown for an address is `@handle`, else the short address ("GABC…WXYZ"): never an email
/// (`displayName(for:)`).
@MainActor
@Observable
public final class ProfileStore {
    /// Whether a handle can be had: the server's availability check, or the phone's own format check before it.
    public enum HandleCheck: Equatable, Sendable {
        case available
        /// Not available, and why; nil for a reason this build has no words for.
        case unavailable(HandleReason?)
    }

    /// Why a handle can't be had, by the server's own `reason` (`bad_handle`, `handle_taken` and the availability check
    /// send it). `LiteErrorText.handle(_:)` words each.
    public enum HandleReason: String, CaseIterable, Sendable {
        /// Not 3 to 20 of a–z, 0–9 and `_` with at least one letter or digit: the one rule the phone checks itself
        /// (`formatProblem(_:)`).
        case format
        /// A name DyorHQ keeps for itself (dyorhq, admin, support, …), or one that looks like it.
        case reserved
        /// A word DyorHQ doesn't allow in a handle.
        case blocked
        /// Another account's handle.
        case taken
        /// Given up by another account less than 14 days ago, and held for it.
        case held
    }

    /// What a refusal of `report(_:reason:note:)`, `block(_:)` or `unblock(_:)` is worded for
    /// (`LiteErrorText.describe(_:moderating:)`).
    public enum Moderation: Sendable { case report, block, unblock }

    /// The longest note a report takes, in characters (Unicode scalars once composed, as the server counts them): the
    /// report screen's counter. `report(_:reason:note:)` refuses a longer one before anything is sent.
    public nonisolated static let reportNoteMax = 200

    // MARK: - What the screens read

    /// The account's own Stellar address.
    public let owner: String
    /// The account's own profile: the server's last answer, or what this iPhone saved of it at an earlier launch. Nil
    /// while there is none. Its `hidden` says DyorHQ hid it from everyone else (it still shows to its owner here);
    /// `handleChangeableAt` when the handle may change again.
    public private(set) var own: StellarProfile?
    /// How the own profile's last read went: `.needsSignIn` for a passkey account reading in the public view (nothing
    /// asks), `.failed` when it couldn't be read; what was known stays either way.
    public private(set) var status: LiteReadStatus = .unread
    /// False once a profile route answered 404 (a server without profiles yet): the screens hide editing, and every
    /// address shows as its short form. True again once a profile read goes through (`refresh()`).
    public private(set) var isAvailable = true
    /// The addresses the account blocked: saved on this iPhone, read with the account, and changed at once by
    /// `block(_:)` and `unblock(_:)`.
    public private(set) var blocked: Set<String> = []

    /// Someone's public profile as last read, and when: nil when the server had none to show (no profile, a hidden
    /// one, or one the account blocked).
    struct Cached: Equatable {
        let profile: PublicProfile?
        let at: Date
    }

    /// Public profiles by address. Observed, so a row that asked redraws when its answer lands.
    private(set) var cache: [String: Cached] = [:]

    /// What this iPhone keeps of the account between launches (`savedKey(_:)`): its own profile and the addresses it
    /// blocked.
    struct Saved: Codable, Equatable {
        var profile: StellarProfile?
        var blocked: [String]?
    }

    // MARK: - Inside

    let api: LiteAPI
    /// Where the own profile and the blocks are saved between launches, per account: the session's defaults (nil saves
    /// nothing).
    @ObservationIgnored let defaults: UserDefaults?
    /// The store it belongs to: its upload path, its session's sign-in.
    @ObservationIgnored weak var store: LiteStore?
    /// The addresses waiting for the next read, in the order asked, and those being read now.
    @ObservationIgnored private var pending: [String] = []
    @ObservationIgnored private var inFlight: Set<String> = []
    /// When a read of each address last failed: it isn't asked again before `retryAfter`.
    @ObservationIgnored private var failedAt: [String: Date] = [:]
    @ObservationIgnored private var flush: Task<Void, Never>?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    /// Sign out of Stellar happened (`forget()`): an answer still under way changes nothing, here or on this iPhone,
    /// and nothing more is asked.
    @ObservationIgnored private var retired = false
    /// Counts the own profile's saves (and its deletion) as each ends: a read of the own profile that started before
    /// one ended answers from before it, so it isn't kept.
    @ObservationIgnored private var ownWrites = 0
    /// Counts each address's blocks and unblocks as each starts and ends, and how many are under way: a read that
    /// started before one (a public profile, or the blocked list) keeps what this iPhone has for that address.
    @ObservationIgnored private var changes: [String: Int] = [:]
    @ObservationIgnored private var changing: [String: Int] = [:]
    /// Counts deletions of the profile, which take every block with them: a blocked list read before one isn't kept.
    @ObservationIgnored private var blocksCleared = 0
    /// How long requests are gathered before they go out together.
    @ObservationIgnored var batchWindow: Duration = .milliseconds(50)
    /// How long a public profile read is shown before it is read again.
    @ObservationIgnored var lifetime: TimeInterval = 5 * 60
    /// How long an address whose read failed waits before it is asked again.
    @ObservationIgnored var retryAfter: TimeInterval = 30
    /// The wait before a photo save the server answered "still pending" is tried again, once.
    @ObservationIgnored var pendingRetryDelay: Duration = .milliseconds(1500)
    @ObservationIgnored var now: () -> Date = { Date() }

    /// The most addresses one public read asks for: the server's cap.
    static let batchSize = 50

    init(owner: String, api: LiteAPI, defaults: UserDefaults?) {
        self.owner = owner
        self.api = api
        self.defaults = defaults
        let saved = Self.saved(owner: owner, defaults: defaults)
        own = saved?.profile
        blocked = Set(saved?.blocked ?? [])
    }

    // MARK: - Display

    /// The public profile to show for `address`: what is known now (the own profile for the account's own address,
    /// hidden or not, since a hidden profile still shows to its owner), and a read scheduled when nothing is known or
    /// what is known is older than 5 minutes (the old answer shows meanwhile). Nil for someone else's hidden, blocked or
    /// unknown profile, and while profiles are unavailable. Safe to call while a view draws: the read starts after it.
    public func profile(for address: String) -> PublicProfile? {
        guard isAvailable, !retired else { return nil }
        if address == owner, let own {
            return PublicProfile(address: own.address, handle: own.handle, avatarUrl: own.avatarUrl)
        }
        guard !blocked.contains(address) else { return nil }
        let known = cache[address]
        if known.map({ now().timeIntervalSince($0.at) >= lifetime }) ?? true { want(address) }
        return known?.profile
    }

    /// The handle to show for `address`, without its @; nil for someone else's hidden, blocked or unknown profile, and
    /// while profiles are unavailable.
    public func handle(for address: String) -> String? {
        profile(for: address)?.handle.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The name to show for `address`: "@handle", else the short address ("GABC…WXYZ"). Never an email.
    public func displayName(for address: String) -> String {
        handle(for: address).map { "@" + $0 } ?? LiteFormat.short(address)
    }

    /// The photo to show for `address`, when its profile has one at an https URL.
    public func avatarURL(for address: String) -> URL? {
        guard let text = profile(for: address)?.avatarUrl, let url = URL(string: text), url.scheme == "https" else { return nil }
        return url
    }

    /// Schedules a read of every address in `addresses` not known now (or known for more than 5 minutes), as a list does
    /// before its rows draw: they go out together.
    public func prefetch(_ addresses: some Sequence<String>) {
        guard isAvailable else { return }
        for address in addresses { _ = profile(for: address) }
    }

    /// Asks for `address` with the next read: a G… not blocked, not asked already, and not refused a moment ago.
    private func want(_ address: String) {
        guard !retired, StrKey.isValid(.accountID, address), !inFlight.contains(address), !pending.contains(address) else { return }
        if let failed = failedAt[address], now().timeIntervalSince(failed) < retryAfter { return }
        pending.append(address)
        guard flush == nil else { return }
        let window = batchWindow
        flush = Task { [weak self] in
            // Cancelled (Sign out of Stellar): nothing is read.
            guard (try? await Task.sleep(for: window)) != nil else { return }
            await self?.readPending()
        }
    }

    /// The addresses gathered in the window, read in requests of at most 50, one after the other.
    private func readPending() async {
        flush = nil
        let asked = pending
        pending = []
        guard isAvailable, !retired, !asked.isEmpty else { return }
        inFlight.formUnion(asked)
        for start in stride(from: 0, to: asked.count, by: Self.batchSize) {
            guard !retired else { return }
            await read(Array(asked[start..<min(start + Self.batchSize, asked.count)]))
        }
    }

    /// One public read: each address asked is known from now on, with its profile or with none. A failure leaves what
    /// was known as it was. An address blocked or unblocked here while the read was under way may have been answered as
    /// it was before: its answer isn't kept, and it is asked again unless it is blocked now.
    private func read(_ batch: [String]) async {
        let asked = batch.map { changes[$0, default: 0] }
        let answer: Result<[PublicProfile], Error>
        do {
            answer = .success(try await api.profiles(addresses: batch))
        } catch {
            answer = .failure(error)
        }
        inFlight.subtract(batch)
        guard !retired else { return }
        switch answer {
        case .success(let found):
            let byAddress = Dictionary(found.map { ($0.address, $0) }, uniquingKeysWith: { first, _ in first })
            let at = now()
            var again: [String] = []
            for (address, count) in zip(batch, asked) {
                guard changes[address, default: 0] == count else {
                    again.append(address)
                    continue
                }
                cache[address] = Cached(profile: byAddress[address], at: at)
                failedAt[address] = nil
            }
            isAvailable = true
            for address in again where !blocked.contains(address) { want(address) }
        case .failure(let error):
            if Self.isMissingRoute(error) { isAvailable = false }
            let at = now()
            for address in batch { failedAt[address] = at }
        }
    }

    // MARK: - The own profile and the blocks

    /// Reads the own profile and the blocked addresses again (with the account: `LiteStore.refreshAll`). With no
    /// session a seed account signs in silently first; a passkey account that can't renew by itself reads its own public
    /// profile instead and says `.needsSignIn`, and nothing asks (the blocks this iPhone saved stay in use). A 404 makes
    /// profiles unavailable; any other failure leaves what was known, and the blocks are read even when the own profile
    /// couldn't be. A call while a read is under way waits for it.
    public func refresh() async {
        guard !retired else { return }
        if let refreshing { return await refreshing.value }
        let task = Task { await readOwn() }
        refreshing = task
        await task.value
        if refreshing == task { refreshing = nil }
    }

    private func readOwn() async {
        if let session = store?.session, session.access == .publicView {
            if session.needsSignIn { return await readPublicOwn(.needsSignIn) }
            try? await session.renew()
        }
        guard !retired else { return }
        let writes = ownWrites
        do {
            let profile = try await api.profile()
            guard !retired else { return }
            guard profile.address == owner else {
                status = .failed
                return
            }
            // A save that ended while this read was under way is newer than its answer: the save's stays.
            if ownWrites == writes { adopt(profile) }
            isAvailable = true
            status = .read
        } catch LiteAPIError.notSignedIn {
            return await readPublicOwn(store?.session?.needsSignIn == true ? .needsSignIn : .failed)
        } catch {
            guard !retired else { return }
            status = .failed
            // A server without profiles has no blocks to read either.
            if Self.isMissingRoute(error) {
                isAvailable = false
                return
            }
        }
        await readBlocks()
    }

    /// The blocked addresses as the server holds them, with what changed here since they were asked kept as it is here:
    /// an address blocked or unblocked meanwhile, or still being blocked or unblocked, keeps this iPhone's answer.
    private func readBlocks() async {
        let asked = changes
        let cleared = blocksCleared
        do {
            let list = try await api.blocks()
            guard !retired, blocksCleared == cleared else { return }
            var merged = Set(list)
            for (address, count) in changes where count != asked[address] || changing[address, default: 0] > 0 {
                if blocked.contains(address) { merged.insert(address) } else { merged.remove(address) }
            }
            blocked = merged
            remember()
        } catch {
            guard !retired else { return }
            if Self.isMissingRoute(error) { isAvailable = false }
        }
    }

    /// No session: the own profile as everyone sees it, which also asks the server again whether it has profiles.
    /// `status`: why the own read couldn't be made.
    private func readPublicOwn(_ status: LiteReadStatus) async {
        guard !retired else { return }
        self.status = status
        cache[owner] = nil
        failedAt[owner] = nil
        await read([owner])
    }

    /// Sets the handle (`typed`, as `handle(_:)` reads it: spaces around it and one leading @ dropped, lower-cased),
    /// or clears it with nil or nothing typed. One that doesn't pass the format check is refused before anything is
    /// sent, as the server refuses it (400 `bad_handle`, `detail.reason` "format"); the handle the profile has already
    /// sends nothing. Signs in first when needed (a passkey account's passkey, since the user tapped Save).
    public func save(handle typed: String?) async throws {
        let change: StellarFieldChange<String>
        if let typed, !typed.trimmingCharacters(in: Self.asciiSpace).isEmpty {
            guard let handle = Self.handle(typed) else { throw Self.refusal(400, "bad_handle", detail: ["reason": HandleReason.format.rawValue]) }
            if handle == own?.handle { return }
            change = .set(handle)
        } else {
            if own != nil, own?.handle == nil { return }
            change = .cleared
        }
        try await write { try await self.api.saveProfile(handle: change) }
    }

    /// Sets the photo: `jpeg` (already re-encoded, so it carries no EXIF or location) uploaded through the store's own
    /// upload path as image/jpeg, then saved as the profile's `avatarUrl`. Right after the upload the server may not see
    /// the file yet (400 `bad_image`, `detail.state` "pending"): the save is tried once more after a short wait.
    public func setAvatar(jpeg: Data) async throws {
        guard isAvailable else { throw Self.notYetAvailable }
        guard let store else { throw LiteAPIError.notSignedIn }
        try await store.ensureSession()
        let url = try await store.upload(jpeg, contentType: "image/jpeg")
        try await write {
            do {
                return try await self.api.saveProfile(avatarUrl: .set(url))
            } catch let error as LiteAPIError where error.code == "bad_image" && error.detail?["state"] == "pending" {
                try await Task.sleep(for: self.pendingRetryDelay)
                return try await self.api.saveProfile(avatarUrl: .set(url))
            }
        }
    }

    /// Removes the photo. A profile known to have none sends nothing.
    public func removeAvatar() async throws {
        if own != nil, own?.avatarUrl == nil { return }
        try await write { try await self.api.saveProfile(avatarUrl: .cleared) }
    }

    /// Deletes the account's profile on the server, its photo, its reports and its blocks (account deletion), and
    /// forgets them here and on this iPhone. A server without profiles has nothing to delete: its 404 counts as done.
    public func deleteProfile() async throws {
        try await ensureSession()
        do {
            try await api.deleteProfile()
        } catch let error where Self.isMissingRoute(error) {
            isAvailable = false
        }
        ownWrites += 1
        blocksCleared += 1
        guard !retired else { return }
        own = nil
        blocked = []
        defaults?.removeObject(forKey: Self.savedKey(owner))
    }

    /// A save: signed in first, the answer kept as the own profile and saved on this iPhone. Once it ends, a read of
    /// the own profile still under way is from before it and isn't kept.
    private func write(_ save: () async throws -> StellarProfile) async throws {
        try await ensureSession()
        defer { ownWrites += 1 }
        do {
            let profile = try await save()
            guard !retired else { return }
            guard profile.address == owner else { throw LiteAPIError.decoding("the profile") }
            adopt(profile)
            isAvailable = true
            status = .read
        } catch {
            throw thrown(error)
        }
    }

    /// Blocks `address`: hidden at once (its profile dropped from what is shown, `blocked` updated and saved before the
    /// server answers), and shown again if the server refuses. The account's own address, or anything that isn't a G…,
    /// is refused before anything is sent (400 `bad_arg`, as the server refuses it).
    public func block(_ address: String) async throws {
        guard canModerate(address) else { throw Self.refusal(400, "bad_arg", detail: ["reason": "address"], moderating: .block) }
        let added = blocked.insert(address).inserted
        cache[address] = nil
        begin(address)
        remember()
        do {
            try await ensureSession()
            try await api.block(address)
            end(address)
        } catch {
            end(address)
            if !retired, added {
                blocked.remove(address)
                remember()
            }
            throw thrown(error)
        }
    }

    /// Unblocks `address`: shown again at once (`blocked` updated and saved before the server answers), and hidden again
    /// if the server refuses. Its profile is read afresh once the server has the unblock, since a read made before then
    /// may have been answered without it. An address the server doesn't hold as blocked (404 `not_found`) is done.
    public func unblock(_ address: String) async throws {
        let removed = blocked.remove(address) != nil
        cache[address] = nil
        failedAt[address] = nil
        begin(address)
        remember()
        do {
            try await ensureSession()
            try await api.unblock(address)
        } catch LiteAPIError.server(404, "not_found", _, _) {
            // Not blocked on the server: unblocked already.
        } catch {
            end(address)
            if !retired, removed {
                blocked.insert(address)
                remember()
            }
            throw thrown(error)
        }
        end(address)
        guard !retired else { return }
        // A read answered while the unblock was under way may have left the profile out: asked again now. A read still
        // under way is asked again when it lands (`read(_:)`).
        if cache[address].map({ $0.profile == nil }) ?? true {
            cache[address] = nil
            failedAt[address] = nil
            want(address)
        }
    }

    /// Reports `address`'s profile to DyorHQ, with an optional note (`reportNote(_:)`: spaces around it dropped, at
    /// most `reportNoteMax` characters with no control or invisible character other than a line break; nothing typed
    /// sends none). The account's own address, anything that isn't a G…, or a note the server would refuse, is refused
    /// before anything is sent (400 `bad_arg`, `detail.reason` "address" or "note").
    public func report(_ address: String, reason: StellarReportReason, note: String? = nil) async throws {
        guard canModerate(address) else { throw Self.refusal(400, "bad_arg", detail: ["reason": "address"], moderating: .report) }
        let note = try Self.reportNote(note)
        try await ensureSession()
        do {
            try await api.report(address: address, reason: reason, note: note)
        } catch {
            throw thrown(error)
        }
    }

    /// Whether `typed` could be the account's handle now (the screen debounces as the user types): the phone's format
    /// check first, which asks nothing; the profile's own handle is available to it; otherwise the server's check, which
    /// carries the session's token while one is held, so a handle the account gave up less than 14 days ago is available
    /// to it too. Throws when the server can't be asked.
    public func handleAvailability(_ typed: String) async throws -> HandleCheck {
        guard let handle = Self.handle(typed) else { return .unavailable(.format) }
        if handle == own?.handle { return .available }
        do {
            let answer = try await api.handleAvailable(handle)
            return answer.available ? .available : .unavailable(answer.reason.flatMap(HandleReason.init(rawValue:)))
        } catch {
            throw thrown(error)
        }
    }

    // MARK: - The handle's format, and a report's note, on the phone

    /// The handle `typed` stands for: spaces, tabs and line breaks around it and one leading @ dropped, then 3 to 20
    /// ASCII letters, digits or `_` with at least one letter or digit (underscores alone read as nothing), lower-cased.
    /// Nil when it isn't one. Only those ASCII spaces are dropped: an invisible character typed or pasted with it (a
    /// zero-width space) fails the check, as on the server. Checked before lower-casing, which turns some letters outside
    /// ASCII into ASCII ones (the Kelvin sign into "k").
    public nonisolated static func handle(_ typed: String) -> String? {
        var text = typed.trimmingCharacters(in: asciiSpace)
        if text.hasPrefix("@") { text.removeFirst() }
        let scalars = text.unicodeScalars
        let letterOrDigit = { (s: Unicode.Scalar) in ("a"..."z").contains(s) || ("A"..."Z").contains(s) || ("0"..."9").contains(s) }
        guard (3...20).contains(scalars.count), scalars.allSatisfy({ letterOrDigit($0) || $0 == "_" }), scalars.contains(where: letterOrDigit) else { return nil }
        return text.lowercased()
    }

    private nonisolated static let asciiSpace = CharacterSet(charactersIn: " \t\n\r")

    /// The server's format rule, on the phone, for live feedback as the user types: nil when `typed` passes, `.format`
    /// (the server's reason) when it doesn't. The other reasons only the server knows.
    public nonisolated static func formatProblem(_ typed: String) -> HandleReason? {
        handle(typed) == nil ? .format : nil
    }

    /// A report's note as the server takes it: spaces and line breaks around it dropped, then composed (Unicode NFC);
    /// nil when nothing is left. Refused (400 `bad_arg`, `detail.reason` "note") when it is longer than `reportNoteMax`
    /// characters as the server counts them (Unicode scalars), or holds a control, format or other invisible character
    /// other than a line break. A joiner (U+200D) and a variation selector are left for the server to judge, which
    /// takes them inside an emoji.
    nonisolated static func reportNote(_ typed: String?) throws -> String? {
        guard let note = typed?.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping, !note.isEmpty else { return nil }
        guard note.unicodeScalars.count <= reportNoteMax, !note.unicodeScalars.contains(where: isHidden) else {
            throw refusal(400, "bad_arg", detail: ["reason": "note"], moderating: .report)
        }
        return note
    }

    /// A character the server refuses in a note: a control character other than "\n", a format character, a line or
    /// paragraph separator, a character with no glyph of its own (default ignorable, as the Hangul fillers), a
    /// noncharacter, or the blank braille pattern; but for the joiner and the variation selectors emoji use.
    private nonisolated static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "\n" || scalar == "\u{200D}" || scalar.properties.isVariationSelector { return false }
        switch scalar.properties.generalCategory {
        case .control, .format, .surrogate, .lineSeparator, .paragraphSeparator: return true
        default: break
        }
        return scalar.properties.isDefaultIgnorableCodePoint || scalar.properties.isNoncharacterCodePoint
            || [0x034F, 0x115F, 0x1160, 0x3164, 0xFFA0, 0x2800, 0x16FE4].contains(scalar.value)
    }

    // MARK: - Saved, and forgotten

    /// Where the own profile and the blocked addresses are saved between launches, per Stellar address. Sign out of
    /// Stellar removes it; the host removes `lite.profile.*` with `lite.activated.*` at sign-out and erase.
    public nonisolated static func savedKey(_ address: String) -> String { "lite.profile.\(address)" }

    private static func saved(owner: String, defaults: UserDefaults?) -> Saved? {
        guard let data = defaults?.data(forKey: savedKey(owner)), var saved = try? JSONDecoder().decode(Saved.self, from: data) else { return nil }
        if saved.profile?.address != owner { saved.profile = nil }
        saved.blocked = saved.blocked?.filter { $0 != owner && StrKey.isValid(.accountID, $0) }
        return saved
    }

    private func adopt(_ profile: StellarProfile) {
        own = profile
        remember()
    }

    /// Saves the own profile and the blocked addresses on this iPhone (nothing once Sign out of Stellar happened);
    /// nothing to keep removes what was saved.
    private func remember() {
        guard !retired, let defaults else { return }
        guard own != nil || !blocked.isEmpty else { return defaults.removeObject(forKey: Self.savedKey(owner)) }
        if let data = try? JSONEncoder().encode(Saved(profile: own, blocked: blocked.sorted())) { defaults.set(data, forKey: Self.savedKey(owner)) }
    }

    /// Sign out of Stellar: the own profile, the blocks and every profile read go, here and on this iPhone, and for
    /// good: a read or a save still under way changes nothing when it lands, and nothing more is asked.
    func forget() {
        retired = true
        flush?.cancel()
        flush = nil
        refreshing?.cancel()
        refreshing = nil
        pending = []
        inFlight = []
        own = nil
        blocked = []
        cache = [:]
        failedAt = [:]
        status = .unread
        defaults?.removeObject(forKey: Self.savedKey(owner))
    }

    // MARK: - Helpers

    private func ensureSession() async throws {
        guard let store else { throw LiteAPIError.notSignedIn }
        try await store.ensureSession()
    }

    private func canModerate(_ address: String) -> Bool {
        address != owner && StrKey.isValid(.accountID, address)
    }

    /// A block or an unblock of `address` starts, or ends: see `changes`.
    private func begin(_ address: String) {
        changes[address, default: 0] += 1
        changing[address, default: 0] += 1
    }

    private func end(_ address: String) {
        changes[address, default: 0] += 1
        changing[address, default: 0] -= 1
        if changing[address] == 0 { changing[address] = nil }
    }

    /// A 404 from a server without profiles yet (`no_route`, or a 404 with no error body). A route that answers
    /// `not_found` exists.
    nonisolated static func isMissingRoute(_ error: Error) -> Bool {
        guard case let .server(404, code, _, _)? = error as? LiteAPIError else { return false }
        return code != "not_found"
    }

    /// What a profile action throws on a server without profiles yet (`isMissingRoute`), and Edit Profile's photo while
    /// profiles are unavailable: 404 `no_route` with this package's own words as its message ("This isn't available yet.
    /// Try again later."), so `localizedDescription` and `LiteErrorText.describe(_:)` show them, never the route's
    /// technical message. `LiteErrorText` gives `no_route` no words of its own, since Swap's quote sends that code with a
    /// message worth showing ("No route from XLM to USDC right now."): profiles word it here, for their routes only.
    public nonisolated static var notYetAvailable: LiteAPIError {
        .server(status: 404, code: "no_route", message: tr("This isn't available yet. Try again later."), detail: nil)
    }

    /// `error` as a profile action throws it: a server without profiles yet (`isMissingRoute`) as `notYetAvailable`,
    /// profiles unavailable from then on (`isAvailable`; not after Sign out of Stellar); any other as it is.
    private func thrown(_ error: Error) -> Error {
        guard Self.isMissingRoute(error) else { return error }
        if !retired { isAvailable = false }
        return Self.notYetAvailable
    }

    /// A refusal the phone makes itself, as the server would answer it, with the words the screens show as its message,
    /// so `localizedDescription` and `LiteErrorText.describe(_:)` show them too (`moderating`: a report's, a block's or
    /// an unblock's own words, `LiteErrorText.describe(_:moderating:)`).
    private nonisolated static func refusal(_ status: Int, _ code: String, detail: [String: String]? = nil, moderating action: Moderation? = nil) -> LiteAPIError {
        let bare = LiteAPIError.server(status: status, code: code, message: "", detail: detail)
        let words = action.map { LiteErrorText.describe(bare, moderating: $0) } ?? LiteErrorText.describe(bare)
        return .server(status: status, code: code, message: words, detail: detail)
    }
}
