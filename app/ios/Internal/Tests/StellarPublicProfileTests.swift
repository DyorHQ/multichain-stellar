// Public profiles on Stellar in the app (a unique @handle and a photo per account): the signed-in account's identity on
// Profile, Home, the side menu and My Launchpad is its @handle, else its short Stellar address, never its email; Edit
// Profile checks a handle as it is typed and says why one can't be had in plain words, turns Save off where it can't
// save (a server without profiles, a handle that can't change yet), asks before a handle is cleared and says when DyorHQ
// hid the profile; another account's row (a creator on a launch's or a token's page, a trade, an activity row) names it by
// its handle and offers Report and Block, never the account's own; Profile › Blocked Accounts lists the accounts blocked,
// each with Unblock; Home's avatar and the side menu's row read the handle to VoiceOver; sign-out forgets the profile
// saved on this iPhone; account deletion deletes the Stellar profile before anything else, only a failure a moment's
// wait can fix stops it, never a refusal, and a refusal for good is said on the screen the deletion ends on; it signs in
// to DyorHQ's social backend and deletes there only for an account with a social identity (never one made from a
// Stellar key, nor a watched address), sign-in method by sign-in method; Delete Account lists only what the deletion
// does, so an account made from a Stellar key is told of no social data and no signature, and that what the Monad version
// of DyorHQ holds isn't affected; every account is told what stays on the Stellar network, and Delete Account names
// neither Monad (but for that one line) nor Moments, in any language, and speaks Korean in the app's friendly tone; a
// DyorHQ passkey account's Delete Account shows its Stellar address and moves funds out with Stellar's Send; a sign-in
// prompt closed during an unblock changes nothing; and the new text is in all five languages.
@testable import DyorHQ
import DyorKit
import DyorLite
import PrivySDK
import Security
import StellarKit
import SwiftUI
import XCTest

@MainActor
final class StellarPublicProfileTests: XCTestCase {
    override func setUp() {
        super.setUp()
        URLProtocol.registerClass(IdentityStub.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(IdentityStub.self)
        super.tearDown()
    }

    /// A seed account set up on this iPhone, on `server`, signed in silently at launch, with its store (or, not
    /// `resumed`, as signed out of Stellar: no session and no store); what it kept is forgotten when the test ends.
    private func signedIn(on server: IdentityServer, resumed: Bool = true) async throws -> (session: LiteSession, address: String) {
        let seed = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let address = try StellarSigner(seed: seed).address
        UserDefaults.standard.set(true, forKey: LiteSession.activatedKey(address))
        addTeardownBlock {
            StellarKeychain.erase(account: address)
            for key in [LiteSession.activatedKey(address), LiteSession.signedOutKey(address), ProfileStore.savedKey(address)] {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        let keys = GatedSeedKeyProvider(address: address, methodLabel: "Email & Password", network: "testnet", seed: { seed },
                                        ownerCheck: StellarOwnerCheck(canAuthenticate: { true }, authenticate: { _ in true }))
        let session = LiteSession(env: server.env, stellarAddress: address, keys: keys)
        guard resumed else { return (session, address) }
        await session.resumeAtLaunch()
        XCTAssertNotNil(session.store, "set up on this iPhone: the store is made at launch")
        return (session, address)
    }

    /// The DyorHQ account a deletion is for: signed in with `method`, its Stellar address `stellar`.
    private func account(_ stellar: String?, method: Session.Method = .google) throws -> Session.Account {
        Session.Account(address: try XCTUnwrap(Address(data: Data(repeating: 9, count: 20))), method: method, label: nil, stellar: stellar)
    }

    private func newAddress() throws -> String {
        try StellarSigner(seed: (0..<32).map { _ in UInt8.random(in: 0...255) }).address
    }

    /// Waits until `condition` holds (a batched read lands after its short window), for at most two seconds.
    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - The identity

    func testTheIdentityIsTheHandleElseTheShortAddress() throws {
        let address = try newAddress()
        let short = "\(address.prefix(4))…\(address.suffix(4))"

        let named = StellarIdentity(address: address, handle: "sky_lark", avatar: "https://example.com/a.jpg")
        XCTAssertEqual(named.name, "@sky_lark")
        XCTAssertEqual(named.handle, "sky_lark")
        XCTAssertEqual(named.avatar, "https://example.com/a.jpg")
        XCTAssertEqual(named.initials, "SL", "a letter from each of the handle's first two parts")
        XCTAssertEqual(StellarIdentity(address: address, handle: "skylark42", avatar: nil).initials, "S")

        let unnamed = StellarIdentity(address: address, handle: nil, avatar: nil)
        XCTAssertEqual(unnamed.name, short, "no handle: the short Stellar address")
        XCTAssertNil(unnamed.handle)
        XCTAssertNil(unnamed.avatar)
        XCTAssertEqual(unnamed.initials, String(address.dropFirst().prefix(2)), "the two characters after the address's G")
        XCTAssertEqual(StellarIdentity(address: address, handle: "", avatar: "").name, short, "an empty handle is none")
        XCTAssertNil(StellarIdentity(address: address, handle: "", avatar: "").avatar)
        XCTAssertEqual(StellarIdentity(address: nil, handle: nil, avatar: nil), StellarIdentity(address: nil, handle: nil, avatar: nil))
        XCTAssertEqual(StellarIdentity(address: nil, handle: nil, avatar: nil).name, "")
        XCTAssertEqual(StellarIdentity(address: nil, handle: nil, avatar: nil).initials, "", "the person symbol")

        // A photo anywhere but DyorHQ's own uploads is never loaded.
        XCTAssertFalse(StellarAvatar.shows("https://example.com/a.jpg"))
        XCTAssertFalse(StellarAvatar.shows(nil))
        XCTAssertFalse(StellarAvatar.shows(""))
    }

    /// One of the account's own uploads under the build's media base, as the upload ticket names it
    /// (`uploads/<address>/<uuid>.jpg`), is shown at every size the screens draw it: a trade's or an activity row's 12 pt,
    /// the creator's row's 22 pt, Home's and the menu's 44 pt, My Launchpad's 56 pt and Edit Profile's 68 pt; the largest
    /// source is the upload itself.
    func testTheAccountsOwnUploadIsShownAtEverySize() throws {
        let address = try newAddress()
        let upload = "\(LiteGate.mediaBase.absoluteString)uploads/\(address)/\(UUID().uuidString.lowercased()).jpg"
        for size: CGFloat in [12, 22, 32, 44, 56, 68] {
            XCTAssertTrue(StellarAvatar.shows(upload, size: size), "\(size) pt")
            XCTAssertEqual(StellarImages.sources(upload, pointSize: size).last?.url.absoluteString, upload, "\(size) pt")
        }
        let identity = StellarIdentity(address: address, handle: "sky_lark", avatar: upload)
        XCTAssertEqual(identity.avatar, upload, "the profile's photo, as the server named it")
        XCTAssertTrue(StellarAvatar.shows(identity.avatar))
        // The same file on another host is never loaded.
        XCTAssertFalse(StellarAvatar.shows("https://elsewhere.example/uploads/\(address)/\(UUID().uuidString.lowercased()).jpg"))
    }

    /// The signed-in account's name is never its sign-in's email or name, nor its letters taken from the email: before its
    /// profile is read, without one, and on a server without profiles, its short Stellar address; with one, its handle.
    func testTheSignedInAccountIsNamedByItsHandleNeverItsEmail() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        let (session, address) = try await signedIn(on: server)
        let account = Session.Account(address: try XCTUnwrap(Address(data: Data(repeating: 7, count: 20))), method: .google,
                                      label: "pat.lee@example.com", stellar: address)
        let short = "\(address.prefix(4))…\(address.suffix(4))"

        let before = StellarIdentity.signedIn(account, session: session)
        XCTAssertEqual(before.name, short)
        XCTAssertNotEqual(before.initials, "PE", "never the email's letters")
        XCTAssertFalse(before.name.contains("pat.lee") || before.name.contains("example.com"))

        let photo = "https://media.stellar-identity.test/uploads/\(address)/\(UUID().uuidString.lowercased()).jpg"
        server.configure { $0.handle = "joy"; $0.avatarUrl = photo }
        let profiles = try XCTUnwrap(session.profiles)
        await profiles.refresh()
        let named = StellarIdentity.signedIn(account, session: session)
        XCTAssertEqual(named.name, "@joy")
        XCTAssertEqual(named.avatar, photo, "the profile's photo")
        XCTAssertEqual(named.initials, "J")
        XCTAssertEqual(StellarIdentity.signedIn(account, session: nil).name, short, "no session: the short address")
        XCTAssertEqual(StellarIdentity.signedIn(nil, session: session).name, "", "nobody signed in")
    }

    func testOnAServerWithoutProfilesEveryAccountShowsItsShortAddress() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        server.configure { $0.profilesMissing = true }
        let (session, address) = try await signedIn(on: server)
        let profiles = try XCTUnwrap(session.profiles)
        await profiles.refresh()
        XCTAssertFalse(profiles.isAvailable)
        XCTAssertEqual(StellarIdentity(address: address, profiles: profiles).name, "\(address.prefix(4))…\(address.suffix(4))")
        XCTAssertNil(StellarIdentity(address: address, profiles: profiles).avatar)
        XCTAssertEqual(StellarIdentity(address: address, profiles: nil).name, "\(address.prefix(4))…\(address.suffix(4))")
    }

    /// Profile's header, Home's avatar, the side menu and My Launchpad read the account's identity from its Stellar
    /// profile (`StellarIdentity`), never the Monad profile or the sign-in's label (its email), in the Stellar build; the
    /// header opens Edit Profile, with Edit beside the name.
    func testTheIdentityScreensReadTheStellarProfileNeverTheEmail() throws {
        let profile = try Self.source("DyorHQ/Profile/ProfileView.swift")
        let home = try Self.source("DyorHQ/Home/HomeView.swift")
        let header = try XCTUnwrap(home.components(separatedBy: "struct HomeHeader: View {").last?.components(separatedBy: "\n}\n").first)
        let menu = try Self.source("DyorHQ/Menu/SideMenuView.swift")
        let launchpad = try Self.source("DyorHQ/Lite/Launch/StellarLaunchpadProfileView.swift")
        for (name, text) in [("ProfileView", profile), ("HomeHeader", header), ("SideMenuView", menu), ("StellarLaunchpadProfileView", launchpad)] {
            let stellar = Self.stellarCode(text)
            for read in ["social.profile", "account.label", "account?.label", "Avatar(url:"] {
                XCTAssertFalse(stellar.contains(read), "\(name): \(read) in the Stellar build")
            }
            XCTAssertTrue(stellar.contains("StellarIdentity"), name)
            XCTAssertTrue(stellar.contains("StellarAvatar(uri: identity"), name)
        }
        XCTAssertTrue(profile.contains("NavigationLink { StellarEditProfileView() } label: { headerRow(account) }"), "the header opens Edit Profile")
        XCTAssertTrue(profile.contains(#"Text("Edit", tableName: "StellarProfile""#))
        XCTAssertTrue(ProfileView.opensEditor(Session.Account(address: try XCTUnwrap(Address(data: Data(repeating: 8, count: 20))), method: .google, label: nil)))
        XCTAssertFalse(ProfileView.opensEditor(Session.Account(address: try XCTUnwrap(Address(data: Data(repeating: 8, count: 20))), method: .watchOnly, label: nil)),
                       "a watched address has no profile of its own")
        // The sign-in method's line stays under the name, the email never.
        XCTAssertTrue(menu.contains("if displayName == short { return tr(\"Signed in with \\(account.method.nameInSentence)\") }"))
    }

    /// An activity row naming another account (a send's recipient, a deposit's sender) names it by its handle when the row
    /// knows one, else by its short address as before; the rows' accounts are read together (`counterparties`).
    func testActivityRowsNameTheOtherAccountByItsHandle() async throws {
        let other = try newAddress()
        let short = "\(other.prefix(4))…\(other.suffix(4))"
        XCTAssertEqual(StellarActivityRow.counterparty(.to(address: other, amount: nil)), other)
        XCTAssertEqual(StellarActivityRow.counterparty(.from(address: other, amount: nil)), other)
        XCTAssertNil(StellarActivityRow.counterparty(.pool("Blend TestnetV2")))
        XCTAssertNil(StellarActivityRow.counterparty(.name("Cat")))
        XCTAssertEqual(StellarActivityRow.subtitle(.to(address: other, amount: nil)), Text(verbatim: short), "no handle known: the short address")
        XCTAssertEqual(StellarActivityRow.subtitle(.to(address: other, amount: nil), name: { _ in "@bob" }), Text(verbatim: "@bob"))
        XCTAssertEqual(StellarActivityRow.subtitle(.from(address: other, amount: nil), name: { _ in "@bob" }), Text(verbatim: "@bob"))

        let server = IdentityServer()
        defer { server.stop() }
        server.configure { $0.publicProfiles = [other: ["address": other, "handle": "bob"]] }
        let (session, _) = try await signedIn(on: server)
        let profiles = try XCTUnwrap(session.profiles)
        profiles.prefetch([other])
        try await eventually { profiles.handle(for: other) != nil }
        XCTAssertEqual(StellarIdentity(address: other, profiles: profiles).name, "@bob", "what the row names the account by")
        let source = try Self.source("DyorHQ/Lite/Design/StellarActivityRow.swift")
        XCTAssertTrue(source.contains("Self.subtitle(subtitle, name: { identity?.name ?? StellarIdentity.short($0) })"))
        let feed = try Self.source("DyorHQ/Lite/Profile/StellarRecentActivityView.swift")
        XCTAssertTrue(feed.contains(".onChange(of: model.counterparties, initial: true) { _, addresses in session?.profiles?.prefetch(addresses) }"))
    }

    /// Anyone can send a payment to any address, and so put their handle and photo in its activity: an activity row
    /// naming someone else's account offers Report, and Block or Unblock, for it in its context menu, as the creator's
    /// and the trades' rows do, on every screen that lists activity rows. A row whose status line stands in place of the
    /// name, or that names no account, offers nothing.
    func testActivityRowsOfferReportAndBlockForTheAccountTheyName() throws {
        let other = try newAddress()
        XCTAssertEqual(StellarActivityRow.named(status: "success", subtitle: .from(address: other, amount: nil)), other, "a deposit's sender")
        XCTAssertEqual(StellarActivityRow.named(status: "success", subtitle: .to(address: other, amount: nil)), other, "a send's recipient")
        XCTAssertNil(StellarActivityRow.named(status: "pending", subtitle: .to(address: other, amount: nil)), "the status line, not the name")
        XCTAssertNil(StellarActivityRow.named(status: "failed", subtitle: .to(address: other, amount: nil)))
        XCTAssertNil(StellarActivityRow.named(status: "success", subtitle: .pool("Blend TestnetV2")))
        XCTAssertNil(StellarActivityRow.named(status: "success", subtitle: nil))

        let row = try Self.source("DyorHQ/Lite/Design/StellarActivityRow.swift")
        XCTAssertTrue(row.contains("if let named { StellarModerationItems(address: named) }"), "a row that opens its transaction: in its menu")
        XCTAssertTrue(row.contains("content.stellarModerationMenu(for: named)"), "a row without a page: a menu of its own")
        for path in ["DyorHQ/Lite/Profile/StellarRecentActivityView.swift", "DyorHQ/Lite/Launch/StellarLaunchpadProfileView.swift",
                     "DyorHQ/Lite/Trade/StellarEarnView.swift"] {
            let screen = try Self.source(path)
            XCTAssertTrue(screen.contains("StellarActivityRow(item: item)"), path)
            XCTAssertTrue(screen.contains(".stellarModeration()"), "\(path): the screen offers moderation")
        }
    }

    // MARK: - Edit Profile

    typealias EditForm = StellarEditProfileModel

    func testTheEditorSaysWhyAHandleCantBeHadInPlainWords() {
        XCTAssertEqual(EditForm.note(.idle), .hint)
        XCTAssertEqual(EditForm.note(.checking("joy")), .checking)
        XCTAssertEqual(EditForm.note(.done("joy", .available)), .available)
        for reason in ProfileStore.HandleReason.allCases {
            XCTAssertEqual(EditForm.note(.done("joy", .unavailable(reason))), .unavailable(LiteErrorText.handle(reason)), reason.rawValue)
        }
        XCTAssertEqual(EditForm.note(.done("joy", .unavailable(nil))), .unavailable(LiteErrorText.handle(nil)))
        XCTAssertEqual(EditForm.note(.failed("joy", "No connection.")), .failed("No connection."))
        XCTAssertEqual(LiteErrorText.handle(.taken), "That handle is taken. Choose another.")
        XCTAssertEqual(LiteErrorText.handle(.reserved), "That handle is reserved. Choose another.")
        XCTAssertEqual(LiteErrorText.handle(.held), "That handle was used recently and isn't free yet. Choose another.")
        XCTAssertEqual(liteTr(EditForm.availableNote), "This handle is available.")
    }

    func testSaveNeedsProfilesAFreeHandleAndNoCooldown() {
        func canSave(available: Bool = true, busy: Bool = false, typed: String = "joy", own: String? = nil,
                     check: EditForm.Check = .done("joy", .available), coolingDown: Bool = false) -> Bool {
            EditForm.canSave(available: available, busy: busy, typed: typed, own: own, check: check, coolingDown: coolingDown)
        }
        XCTAssertTrue(canSave(), "a free handle")
        XCTAssertTrue(canSave(typed: " @Joy "), "typed with an @ and capitals: the same handle")
        XCTAssertFalse(canSave(available: false), "a server without profiles: Save is off")
        XCTAssertFalse(canSave(busy: true))
        XCTAssertFalse(canSave(coolingDown: true), "the handle can't change yet")
        XCTAssertFalse(canSave(own: "joy"), "the handle the profile has already")
        XCTAssertFalse(canSave(check: .checking("joy")))
        XCTAssertFalse(canSave(check: .idle))
        XCTAssertFalse(canSave(check: .done("joy_b", .available)), "an answer for another handle")
        for reason in ProfileStore.HandleReason.allCases {
            XCTAssertFalse(canSave(check: .done("joy", .unavailable(reason))), reason.rawValue)
        }
        XCTAssertTrue(canSave(check: .failed("joy", "No connection.")), "unchecked: the save asks the server, which decides")
        XCTAssertFalse(canSave(typed: "jo", check: .done("jo", .unavailable(.format))), "the format rule")
        XCTAssertTrue(canSave(typed: "", own: "joy", check: .idle), "an empty field clears the handle")
        XCTAssertFalse(canSave(typed: "  ", own: nil, check: .idle), "nothing to clear")
        XCTAssertFalse(canSave(available: false, typed: "", own: "joy", check: .idle))
    }

    func testTheEditorSaysWhenDyorHQHidTheProfileAndWhenTheHandleMayChangeAgain() throws {
        let now = Date()
        let address = try newAddress()
        XCTAssertTrue(EditForm.showsHiddenNote(StellarProfile(address: address, hidden: true)))
        XCTAssertFalse(EditForm.showsHiddenNote(StellarProfile(address: address)))
        XCTAssertFalse(EditForm.showsHiddenNote(nil))
        XCTAssertEqual(liteTr(EditForm.hiddenNote), "DyorHQ has hidden your profile from other people. You still see it here.")

        let later = ISO8601DateFormatter().string(from: now.addingTimeInterval(3 * 3600))
        let earlier = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
        let until = try XCTUnwrap(EditForm.changeableAt(StellarProfile(address: address, handle: "joy", handleChangeableAt: later), now: now))
        XCTAssertEqual(until.timeIntervalSince(now), 3 * 3600, accuracy: 1)
        XCTAssertNil(EditForm.changeableAt(StellarProfile(address: address, handle: "joy", handleChangeableAt: earlier), now: now), "it may change now")
        XCTAssertNil(EditForm.changeableAt(StellarProfile(address: address, handle: "joy"), now: now))
        XCTAssertNil(EditForm.changeableAt(nil, now: now))
        XCTAssertTrue(EditForm.cooldownNote(until).hasPrefix("You can change your handle again after "))
        XCTAssertEqual(liteTr(EditForm.unavailableNote),
                       "Profiles aren't available on DyorHQ yet, so your handle and photo can't be saved for now. Your short Stellar address shows in their place.",
                       "the note says why Save and the photo are off")
    }

    /// The handle is checked with the server once the typing stops, for the latest text only; one the phone's own format
    /// rule refuses asks nothing; the server's reason is said in plain words.
    func testTheEditorChecksTheHandleOnceTheTypingStops() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        server.configure { $0.availability = ["taken_one": (false, "taken"), "dyorhq_fan": (false, "reserved")] }
        let (session, _) = try await signedIn(on: server)
        let profiles = try XCTUnwrap(session.profiles)
        let form = EditForm()
        form.debounce = .milliseconds(80)

        form.typed = "joy"
        form.typedChanged(profiles)
        XCTAssertEqual(form.check, .checking("joy"))
        form.typed = "joy_b"
        form.typedChanged(profiles)
        try await eventually { form.check == .done("joy_b", .available) }
        XCTAssertEqual(form.check, .done("joy_b", .available))
        XCTAssertEqual(server.availabilityAsked, ["joy_b"], "only the text left in the field once the typing stopped")
        XCTAssertTrue(form.canSave(profiles, now: Date()))

        form.typed = "taken_one"
        form.typedChanged(profiles)
        try await eventually { form.check != .checking("taken_one") }
        XCTAssertEqual(form.check, .done("taken_one", .unavailable(.taken)))
        XCTAssertEqual(EditForm.note(form.check), .unavailable("That handle is taken. Choose another."))
        XCTAssertFalse(form.canSave(profiles, now: Date()))

        form.typed = "dyorhq_fan"
        form.typedChanged(profiles)
        try await eventually { form.check != .checking("dyorhq_fan") }
        XCTAssertEqual(form.check, .done("dyorhq_fan", .unavailable(.reserved)))

        form.typed = "ab"
        form.typedChanged(profiles)
        XCTAssertEqual(form.check, .done("ab", .unavailable(.format)), "the phone's own rule, at once")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.availabilityAsked, ["joy_b", "taken_one", "dyorhq_fan"], "a handle the format refuses asks nothing")
        form.stop()
    }

    func testSavingTheHandleSendsItAndSaysSo() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        let (session, _) = try await signedIn(on: server)
        let profiles = try XCTUnwrap(session.profiles)
        await profiles.refresh()
        let form = EditForm()
        form.debounce = .zero
        form.start(profiles)
        form.typed = "joy"
        form.typedChanged(profiles)
        try await eventually { form.check == .done("joy", .available) }
        await form.save(profiles)
        XCTAssertNil(form.error)
        XCTAssertEqual(form.notice, "Profile saved.")
        XCTAssertEqual(profiles.own?.handle, "joy")
        XCTAssertEqual(server.savedHandles, ["joy"])

        // A refusal says why in plain words, and keeps what was typed.
        server.configure { $0.saveRefusal = (409, "handle_taken", ["reason": "taken"]) }
        form.typed = "bob"
        form.typedChanged(profiles)
        try await eventually { form.check == .done("bob", .available) }
        await form.save(profiles)
        XCTAssertEqual(form.error, "That handle is taken. Choose another.")
        XCTAssertEqual(form.typed, "bob")
        XCTAssertEqual(profiles.own?.handle, "joy")
    }

    /// Save Profile with the field emptied asks first, since no handle can be set again for a day; the handle is cleared
    /// only once that is confirmed. A new handle asks nothing. While a change can be saved, the field says the handle
    /// changes once a day.
    func testClearingTheHandleAsksFirst() async throws {
        XCTAssertTrue(EditForm.clears(typed: "", own: "joy"))
        XCTAssertTrue(EditForm.clears(typed: "  ", own: "joy"))
        XCTAssertFalse(EditForm.clears(typed: "", own: nil), "no handle to clear")
        XCTAssertFalse(EditForm.clears(typed: "bob", own: "joy"))

        let server = IdentityServer()
        defer { server.stop() }
        server.configure { $0.handle = "joy" }
        let (session, _) = try await signedIn(on: server)
        let profiles = try XCTUnwrap(session.profiles)
        await profiles.refresh()
        let form = EditForm()
        form.debounce = .zero
        form.start(profiles)
        XCTAssertEqual(form.typed, "joy")
        XCTAssertFalse(form.canSave(profiles, now: Date()), "nothing changed: no Save, and no once-a-day line")

        form.typed = ""
        form.typedChanged(profiles)
        XCTAssertTrue(form.canSave(profiles, now: Date()), "an empty field clears the handle: the once-a-day line shows")
        await form.save(profiles)
        XCTAssertTrue(form.confirmingClear, "asked first")
        XCTAssertFalse(server.requests.contains("POST /v1/profile"), "nothing sent before the answer")
        XCTAssertEqual(profiles.own?.handle, "joy")

        await form.save(profiles, clearConfirmed: true)
        XCTAssertFalse(form.confirmingClear)
        XCTAssertTrue(server.requests.contains("POST /v1/profile"))
        XCTAssertNil(profiles.own?.handle, "cleared once confirmed")
        XCTAssertNil(form.error)
        XCTAssertEqual(form.notice, "Profile saved.")

        form.typed = "bob"
        form.typedChanged(profiles)
        try await eventually { form.check == .done("bob", .available) }
        await form.save(profiles)
        XCTAssertFalse(form.confirmingClear, "a new handle asks nothing")
        XCTAssertEqual(profiles.own?.handle, "bob")

        XCTAssertEqual(liteTr(EditForm.onceADayNote), "You can change your handle once a day.")
        XCTAssertEqual(liteTr(EditForm.clearTitle), "Clear your handle?")
        let editor = try Self.source("DyorHQ/Lite/Profile/StellarEditProfileView.swift")
        XCTAssertTrue(editor.contains("if model.canSave(profiles, now: Date()) {\n                        Paragraph(StellarEditProfileModel.onceADayNote)"),
                      "under the field while a change can be saved")
        XCTAssertTrue(editor.contains(".confirmationDialog(Text(StellarEditProfileModel.clearTitle), isPresented: $model.confirmingClear"))
        XCTAssertTrue(editor.contains("await model.save(profiles, clearConfirmed: true)"), "the dialog's Clear Handle")
    }

    /// A server without profiles: the editor's Save and photo picker are off, with the note at the top saying why.
    func testAServerWithoutProfilesTurnsSaveAndThePhotoPickerOff() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        server.configure { $0.profilesMissing = true }
        let (session, _) = try await signedIn(on: server)
        let profiles = try XCTUnwrap(session.profiles)
        await profiles.refresh()
        XCTAssertFalse(profiles.isAvailable)
        let form = EditForm()
        form.typed = "joy"
        XCTAssertFalse(form.canSave(profiles, now: Date()))
        XCTAssertFalse(EditForm.canSave(available: profiles.isAvailable, busy: false, typed: "joy", own: nil, check: .done("joy", .available), coolingDown: false))

        XCTAssertEqual(EditForm.unavailable(profiles), .notYet, "the note says profiles aren't on DyorHQ yet")

        let editor = try Self.source("DyorHQ/Lite/Profile/StellarEditProfileView.swift")
        XCTAssertTrue(editor.contains("if let unavailable = StellarEditProfileModel.unavailable(profiles) {"), "the note")
        XCTAssertTrue(editor.contains("Paragraph(unavailable.note)"))
        let picker = try XCTUnwrap(editor.components(separatedBy: "PhotosPicker(selection: $photoItem, matching: .images)").dropFirst().first?
            .components(separatedBy: "if identity.avatar != nil").first, "the photo picker")
        XCTAssertTrue(picker.contains(".disabled(!available || model.photoBusy)"), "the photo picker is off")
        XCTAssertTrue(editor.contains(".disabled(!model.canSave(profiles, now: Date()))"), "Save follows canSave")
        XCTAssertTrue(editor.contains("image.avatarJPEG()"), "the photo is re-encoded, its location and camera details gone")
        XCTAssertTrue(editor.contains("try await profiles.setAvatar(jpeg: jpeg)"))
        XCTAssertFalse(editor.contains("StellarConfirmationSheet"), "nothing is signed: no review")
    }

    /// Edit Profile opened where the account's Stellar session has no profiles (Stellar isn't set up for the account on
    /// this iPhone, or it signed out of Stellar here) says so, never that profiles aren't on DyorHQ yet, and Save is off;
    /// once the session has its store and the server has profiles, there is no note.
    func testTheEditorSaysToSetUpStellarWhenTheSessionHasNoProfiles() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        let (session, _) = try await signedIn(on: server, resumed: false)
        XCTAssertNil(session.profiles, "signed out of Stellar here: no store")
        XCTAssertEqual(EditForm.unavailable(session.profiles), .notOnThisIPhone)
        XCTAssertEqual(liteTr(EditForm.Unavailable.notOnThisIPhone.note),
                       "Your handle and photo can be changed once Stellar is set up for your account on this iPhone. If you signed out of Stellar here, sign in again first.")
        XCTAssertEqual(liteTr(EditForm.Unavailable.notYet.note), liteTr(EditForm.unavailableNote))
        let form = EditForm()
        form.typed = "joy"
        XCTAssertFalse(form.canSave(session.profiles, now: Date()))

        try await session.signIn()
        let profiles = try XCTUnwrap(session.profiles, "the sign-in makes the store")
        await profiles.refresh()
        XCTAssertNil(EditForm.unavailable(profiles), "nothing to say: profiles can be saved")
        // An editor left open while that store appears reads its profile then, as it does on opening.
        let editor = try Self.source("DyorHQ/Lite/Profile/StellarEditProfileView.swift")
        XCTAssertTrue(editor.contains(".task(id: profiles.map(ObjectIdentifier.init)) {"), "the editor's read follows the session's store")
    }

    /// A handle that changed less than a day ago can't change yet: Save stays off for a new one, whatever the check said.
    func testAHandleInItsCooldownCantBeSaved() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        server.configure {
            $0.handle = "joy"
            $0.changeableAt = ISO8601DateFormatter().string(from: Date().addingTimeInterval(6 * 3600))
        }
        let (session, _) = try await signedIn(on: server)
        let profiles = try XCTUnwrap(session.profiles)
        await profiles.refresh()
        XCTAssertNotNil(EditForm.changeableAt(profiles.own, now: Date()))
        let form = EditForm()
        form.debounce = .zero
        form.start(profiles)
        XCTAssertEqual(form.typed, "joy", "the field starts from the profile's handle")
        form.typed = "joy_new"
        form.typedChanged(profiles)
        try await eventually { form.check == .done("joy_new", .available) }
        XCTAssertFalse(form.canSave(profiles, now: Date()))
    }

    // MARK: - Report and block

    func testReportAndBlockAreOfferedOnlyOnAnotherAccountsRow() throws {
        let owner = try newAddress()
        let other = try newAddress()
        typealias Moderation = StellarModeration
        XCTAssertEqual(Moderation.offered(for: owner, owner: owner, blocked: false, available: true, canSign: true), [], "never on the account's own")
        XCTAssertEqual(Moderation.offered(for: owner.lowercased(), owner: owner, blocked: false, available: true, canSign: true), [],
                       "the own address however it is written")
        XCTAssertEqual(Moderation.offered(for: other, owner: owner, blocked: false, available: true, canSign: true), [.report, .block])
        XCTAssertEqual(Moderation.offered(for: other, owner: owner, blocked: true, available: true, canSign: true), [.report, .unblock])
        XCTAssertEqual(Moderation.offered(for: other, owner: owner, blocked: false, available: false, canSign: true), [], "a server without profiles")
        XCTAssertEqual(Moderation.offered(for: other, owner: owner, blocked: false, available: true, canSign: false), [], "a watched address")
        XCTAssertEqual(Moderation.offered(for: other, owner: nil, blocked: false, available: true, canSign: true), [])
        XCTAssertEqual(Moderation.offered(for: "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC", owner: owner, blocked: false,
                                          available: true, canSign: true), [], "a contract has no profile")
        XCTAssertEqual(Moderation.offered(for: "not an address", owner: owner, blocked: false, available: true, canSign: true), [])
        XCTAssertEqual(Moderation.offered(for: other, session: nil), [])
        XCTAssertEqual(liteTr(Moderation.report.title), "Report")
        XCTAssertEqual(liteTr(Moderation.block.title), "Block")
        XCTAssertEqual(liteTr(Moderation.unblock.title), "Unblock")

        // The creator's row, each trade's row: the menu, through the screen's moderation.
        let detail = try Self.source("DyorHQ/Lite/Launch/StellarLaunchDetailView.swift")
        XCTAssertTrue(detail.contains("StellarProfileRow(title: \"Creator\", address: creator)"))
        XCTAssertTrue(detail.contains(".stellarModerationMenu(for: trade.trader)"))
        XCTAssertTrue(detail.contains(".stellarModeration()"))
        XCTAssertTrue(detail.contains("StellarProfileName(address: trade.trader, avatarSize: 12)"), "the trader by its handle")
        let moderation = try Self.source("DyorHQ/Lite/Profile/StellarModeration.swift")
        XCTAssertTrue(moderation.contains("ForEach(StellarModeration.offered(for: address, session: session), id: \\.self)"))
        XCTAssertTrue(moderation.contains("try await profiles.report(address, reason: reason, note: note)"))
        // Written decomposed (an e, then the combining accent): five scalars as typed, four once composed, as the server
        // counts it.
        XCTAssertEqual("cafe\u{301}".unicodeScalars.count, 5)
        XCTAssertEqual(StellarReportSheet.noteLength("  cafe\u{301}  "), 4, "counted as the server counts it, composed")
    }

    /// A blocked account shows its short address and no photo at once, everywhere; unblocked, Block is offered again.
    func testBlockingHidesTheHandleAndPhotoAtOnce() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        let other = try newAddress()
        server.configure { $0.publicProfiles = [other: ["address": other, "handle": "bob", "avatarUrl": "https://example.com/b.jpg"]] }
        let (session, _) = try await signedIn(on: server)
        let profiles = try XCTUnwrap(session.profiles)
        await profiles.refresh()
        profiles.prefetch([other])
        try await eventually { profiles.handle(for: other) != nil }
        XCTAssertEqual(StellarIdentity(address: other, profiles: profiles).name, "@bob")
        XCTAssertEqual(StellarModeration.offered(for: other, session: session), [.report, .block])

        try await profiles.block(other)
        let blocked = StellarIdentity(address: other, profiles: profiles)
        XCTAssertEqual(blocked.name, "\(other.prefix(4))…\(other.suffix(4))")
        XCTAssertNil(blocked.avatar)
        XCTAssertEqual(StellarModeration.offered(for: other, session: session), [.report, .unblock])
        XCTAssertTrue(server.requests.contains("POST /v1/blocks"))

        try await profiles.unblock(other)
        XCTAssertEqual(StellarModeration.offered(for: other, session: session), [.report, .block])
        try await profiles.report(other, reason: .impersonation, note: "Says it is DyorHQ")
        XCTAssertEqual(server.reports, ["\(other) impersonation"])
    }

    /// A launch coin's token page names its creator by its public profile, as the launch page does, with Report, and
    /// Block or Unblock, on someone else's coin: the row is `StellarProfileRow`, and the page offers moderation.
    func testTheTokenPageOffersReportAndBlockForTheCreator() throws {
        let token = try Self.source("DyorHQ/Lite/Home/StellarTokenDetailView.swift")
        XCTAssertTrue(token.contains("StellarProfileRow(title: \"Creator\", address: creator)"), "the creator by its handle and photo")
        XCTAssertFalse(token.contains("StellarAddressRow(title: \"Creator\""), "never the bare address row, which offers neither")
        XCTAssertTrue(token.contains(".stellarModeration()"), "the page offers moderation")
    }

    /// Every screen that draws another account's handle or photo offers Report, and Block or Unblock, for it: a screen
    /// with a creator's row (`StellarProfileRow`) or activity rows offers moderation (`stellarModeration()`), and a row
    /// that names another account by its profile (`StellarProfileName`, `StellarIdentity(address:)`) carries the menu.
    /// Only the screens that show the signed-in account's own identity are left out.
    func testEveryScreenThatShowsAnotherAccountsProfileOffersReportAndBlock() throws {
        let root = Self.ios.appendingPathComponent("DyorHQ")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL])
            .filter { $0.pathExtension == "swift" }
        // Where the views that draw a profile are defined, with their own menus.
        let definitions: Set = ["StellarIdentity.swift", "StellarModeration.swift"]
        // The signed-in account's own identity only.
        let own: Set = ["ProfileView.swift", "StellarEditProfileView.swift", "StellarLaunchpadProfileView.swift"]
        var checked: [String] = []
        for file in files where !definitions.contains(file.lastPathComponent) {
            let text = Self.stellarCode(try String(contentsOf: file, encoding: .utf8))
            let name = file.lastPathComponent
            if text.contains("StellarProfileRow(") || text.contains("StellarActivityRow(item:") {
                XCTAssertTrue(text.contains(".stellarModeration()"), "\(name): rows that name other accounts, on a screen without moderation")
                checked.append(name)
            }
            if !own.contains(name), text.contains("StellarProfileName(address:") || text.contains("StellarIdentity(address:") {
                XCTAssertTrue(text.contains(".stellarModerationMenu(for:") || text.contains("StellarModerationItems(address:"),
                              "\(name): another account's handle or photo without Report and Block")
                checked.append(name)
            }
        }
        for screen in ["StellarTokenDetailView.swift", "StellarLaunchDetailView.swift", "StellarActivityRow.swift", "StellarRecentActivityView.swift",
                       "StellarEarnView.swift", "StellarLaunchpadProfileView.swift"] {
            XCTAssertTrue(checked.contains(screen), "\(screen) checked")
        }
    }

    // MARK: - Blocked accounts

    /// Profile › Blocked Accounts lists the accounts blocked by their short addresses (a blocked account's handle and
    /// photo stay hidden), each with Unblock as a swipe action and a button; an unblock takes its row away at once and
    /// says so. Profile lists the screen where blocks can change or are there to see: an account that signs, with its
    /// session's profiles, on a server that has them or with accounts blocked; an unblock sends nothing while the server
    /// has no profiles.
    func testBlockedAccountsListsEachBlockWithUnblock() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        let other = try newAddress()
        server.configure { $0.publicProfiles = [other: ["address": other, "handle": "bob"]] }
        let (session, address) = try await signedIn(on: server)
        let profiles = try XCTUnwrap(session.profiles)
        XCTAssertTrue(StellarBlockedAccountsView.listed(account: try account(address), session: session))
        XCTAssertEqual(StellarBlockedAccountsView.rows(profiles.blocked), [], "nothing blocked: the empty screen")

        try await profiles.block(other)
        XCTAssertEqual(StellarBlockedAccountsView.rows(profiles.blocked), [other])
        XCTAssertEqual(StellarIdentity(address: other, profiles: profiles).name, "\(other.prefix(4))…\(other.suffix(4))",
                       "by its short address: a blocked account's handle stays hidden")

        let model = StellarBlockedAccountsModel()
        await model.unblock(other, profiles)
        XCTAssertEqual(StellarBlockedAccountsView.rows(profiles.blocked), [], "its row goes")
        XCTAssertTrue(server.requests.contains("DELETE /v1/blocks/\(other)"))
        XCTAssertEqual(model.notice, "Unblocked.")
        XCTAssertNil(model.error)
        XCTAssertTrue(model.unblocking.isEmpty)
        let first = try newAddress()
        let second = try newAddress()
        XCTAssertEqual(StellarBlockedAccountsView.rows([first, second]), [first, second].sorted(), "a stable order")

        // Not listed: a watched address, no Stellar session, nobody signed in, a server without profiles.
        XCTAssertFalse(StellarBlockedAccountsView.listed(account: try account(address, method: .watchOnly), session: session))
        XCTAssertFalse(StellarBlockedAccountsView.listed(account: try account(address), session: nil))
        XCTAssertFalse(StellarBlockedAccountsView.listed(account: nil, session: session))
        let missing = IdentityServer()
        defer { missing.stop() }
        missing.configure { $0.profilesMissing = true }
        let (old, oldAddress) = try await signedIn(on: missing)
        await old.profiles?.refresh()
        XCTAssertFalse(StellarBlockedAccountsView.listed(account: try account(oldAddress), session: old))
        let asked = missing.requests.count
        await StellarBlockedAccountsModel().unblock(other, old.profiles)
        XCTAssertEqual(missing.requests.count, asked, "nothing sent while profiles aren't there")

        let profile = try Self.source("DyorHQ/Profile/ProfileView.swift")
        XCTAssertTrue(profile.contains("if StellarBlockedAccountsView.listed(account: session.account, session: stellarSession) {"))
        XCTAssertTrue(profile.contains("NavigationLink(value: ProfileScreen.blockedAccounts)"), "Profile › Blocked Accounts")
        let screen = try Self.source("DyorHQ/Lite/Profile/StellarBlockedAccountsView.swift")
        XCTAssertTrue(screen.contains(".swipeActions(edge: .trailing, allowsFullSwipe: true)"), "Unblock as a swipe action")
        XCTAssertTrue(screen.contains("try await profiles.unblock(address)"))
        XCTAssertTrue(screen.contains("ContentUnavailableView"), "the empty screen")
        XCTAssertTrue(screen.contains("Paragraph(Self.unavailableNote)"), "why the list can't change without profiles")
        XCTAssertTrue(screen.contains("Paragraph(Self.emptyMessage)"), "the empty screen's text wraps by word in Korean")
        XCTAssertFalse(screen.contains("Text(Self.emptyMessage)"))
        XCTAssertEqual(liteTr(StellarBlockedAccountsView.emptyTitle), "No Blocked Accounts")
    }

    /// Blocked Accounts stays open when the server turns out to have no profiles while it is shown, so its note and an
    /// unblock's error show: Profile pushes it by value, from a destination on Profile's list that doesn't depend on
    /// the row staying listed, and the row stays listed while accounts are blocked. An unblock that meets a server
    /// without profiles keeps the account blocked and says why; with nothing blocked there, the row goes.
    func testBlockedAccountsStaysOpenWhenProfilesBecomeUnavailable() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        let other = try newAddress()
        let (session, address) = try await signedIn(on: server)
        let profiles = try XCTUnwrap(session.profiles)
        let owner = try account(address)
        try await profiles.block(other)
        XCTAssertTrue(StellarBlockedAccountsView.listed(account: owner, session: session))

        // An unblock that meets a server without profiles: the account stays blocked, the row stays, the reason shows.
        server.configure { $0.profilesMissing = true }
        let model = StellarBlockedAccountsModel()
        await model.unblock(other, profiles)
        XCTAssertFalse(profiles.isAvailable)
        XCTAssertEqual(StellarBlockedAccountsView.rows(profiles.blocked), [other], "still blocked")
        XCTAssertEqual(model.error, "This isn't available yet. Try again later.")
        XCTAssertTrue(StellarBlockedAccountsView.listed(account: owner, session: session), "listed while an account is blocked")

        // The screen's own refresh meeting the same server: still listed, with the block it saved.
        await profiles.refresh()
        XCTAssertFalse(profiles.isAvailable)
        XCTAssertTrue(StellarBlockedAccountsView.listed(account: owner, session: session))
        // A watched address still never lists it.
        XCTAssertFalse(StellarBlockedAccountsView.listed(account: try account(address, method: .watchOnly), session: session))

        // Nothing blocked on a server without profiles: nothing to see or change, so the row goes.
        let missing = IdentityServer()
        defer { missing.stop() }
        missing.configure { $0.profilesMissing = true }
        let (old, oldAddress) = try await signedIn(on: missing)
        await old.profiles?.refresh()
        XCTAssertEqual(old.profiles?.blocked, [])
        XCTAssertFalse(StellarBlockedAccountsView.listed(account: try account(oldAddress), session: old))

        // The screen doesn't depend on its row: pushed by value, its destination on Profile's list, outside the row's
        // condition.
        let profile = Self.stellarCode(try Self.source("DyorHQ/Profile/ProfileView.swift"))
        XCTAssertFalse(profile.contains("NavigationLink { StellarBlockedAccountsView() }"), "a link whose destination goes with its row")
        let row = try XCTUnwrap(profile.components(separatedBy: "@ViewBuilder private var blockedAccountsRow: some View {").last?
            .components(separatedBy: "\n    }\n").first)
        XCTAssertTrue(row.contains("NavigationLink(value: ProfileScreen.blockedAccounts)"))
        XCTAssertFalse(row.contains("StellarBlockedAccountsView()"), "the destination isn't inside the row")
        let body = try XCTUnwrap(profile.components(separatedBy: "var body: some View {").dropFirst().first)
        let destination = try XCTUnwrap(body.range(of: ".navigationDestination(for: ProfileScreen.self) { destination in"), "on Profile's list")
        XCTAssertNotNil(body[destination.upperBound...].range(of: "case .blockedAccounts: StellarBlockedAccountsView()"))
    }

    /// An unblock whose sign-in prompt is closed (a passkey account with no session, whose Stellar sign-in's passkey sheet
    /// is dismissed: `LiteSession.Failure.cancelled`) says nothing and changes nothing: the account stays blocked, its row
    /// stays, and nothing is sent. Block and Unblock from a row's menu read a closed prompt the same way.
    func testAClosedSignInPromptLeavesTheUnblockAsItWas() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        let address = try newAddress()
        let other = try newAddress()
        let saved = try JSONSerialization.data(withJSONObject: ["blocked": [other]])
        UserDefaults.standard.set(true, forKey: LiteSession.activatedKey(address))
        UserDefaults.standard.set(saved, forKey: ProfileStore.savedKey(address))
        addTeardownBlock {
            StellarKeychain.erase(account: address)
            for key in [LiteSession.activatedKey(address), LiteSession.signedOutKey(address), ProfileStore.savedKey(address)] {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        // A passkey account set up on this iPhone with no session: an unblock signs in first, and the passkey sheet is closed.
        let prompts = PromptCount()
        let keys = PhraseKeyProvider(address: address, methodLabel: "Passkey") { _ in
            prompts.add()
            throw LiteSession.Failure.cancelled
        }
        let session = LiteSession(env: server.env, stellarAddress: address, keys: keys, setupKey: { _ in
            prompts.add()
            throw LiteSession.Failure.cancelled
        })
        await session.resumeAtLaunch()
        let profiles = try XCTUnwrap(session.profiles)
        XCTAssertEqual(StellarBlockedAccountsView.rows(profiles.blocked), [other], "the block saved on this iPhone")

        let model = StellarBlockedAccountsModel()
        await model.unblock(other, profiles)
        XCTAssertEqual(prompts.value, 1, "the sign-in's passkey prompt, closed")
        XCTAssertEqual(StellarBlockedAccountsView.rows(profiles.blocked), [other], "still blocked: the row stays")
        XCTAssertNil(model.error, "a closed prompt isn't an error")
        XCTAssertNil(model.notice)
        XCTAssertTrue(model.unblocking.isEmpty)
        XCTAssertFalse(server.requests.contains("DELETE /v1/blocks/\(other)"), "nothing sent")

        // A closed prompt, for Unblock as for the deletion: the Stellar sign-in's own, the passkey sheet, a task cancelled.
        for closed in [LiteSession.Failure.cancelled, PasskeyCeremony.Failure.cancelled, CancellationError()] as [Error] {
            XCTAssertTrue(AccountDeletion.isCancellation(closed), "\(closed)")
        }
        XCTAssertFalse(AccountDeletion.isCancellation(LiteSession.Failure.offline))
        // Both unblock paths: Blocked Accounts, and a row's menu.
        let screen = try Self.source("DyorHQ/Lite/Profile/StellarBlockedAccountsView.swift")
        XCTAssertTrue(screen.contains("} catch where AccountDeletion.isCancellation(error) {"))
        let moderation = try Self.source("DyorHQ/Lite/Profile/StellarModeration.swift")
        let perform = try XCTUnwrap(moderation.components(separatedBy: "private func perform(_ action: StellarModeration, on address: String) {").last?
            .components(separatedBy: "\n    }\n").first)
        XCTAssertTrue(perform.contains("} catch where AccountDeletion.isCancellation(error) {"))
        XCTAssertFalse(perform.contains("isUserCancellation"))
    }

    // MARK: - VoiceOver and sign-out

    /// VoiceOver reads Home's avatar and the side menu's profile row as "Profile, @handle", else "Profile, GABC…WXYZ":
    /// never the email; "Profile" alone before the account has a Stellar wallet.
    func testTheProfileButtonsReadTheHandleToVoiceOver() throws {
        let address = try newAddress()
        let short = "\(address.prefix(4))…\(address.suffix(4))"
        XCTAssertEqual(StellarIdentity(address: address, handle: "walker_one", avatar: nil).profileButtonLabel, "Profile, @walker_one")
        XCTAssertEqual(StellarIdentity(address: address, handle: nil, avatar: nil).profileButtonLabel, "Profile, \(short)")
        XCTAssertEqual(StellarIdentity(address: nil, handle: nil, avatar: nil).profileButtonLabel, "Profile")
        let account = Session.Account(address: try XCTUnwrap(Address(data: Data(repeating: 7, count: 20))), method: .google,
                                      label: "pat.lee@example.com", stellar: address)
        XCTAssertEqual(StellarIdentity.signedIn(account, session: nil).profileButtonLabel, "Profile, \(short)", "never the email")

        let home = try Self.source("DyorHQ/Home/HomeView.swift")
        let header = Self.stellarCode(try XCTUnwrap(home.components(separatedBy: "struct HomeHeader: View {").last?.components(separatedBy: "\n}\n").first))
        XCTAssertTrue(header.contains(".accessibilityLabel(Text(verbatim: StellarIdentity.signedIn(session.account, session: stellar).profileButtonLabel))"))
        XCTAssertFalse(header.contains(".accessibilityLabel(\"Profile\")"), "not the bare word in the Stellar build")
        let menu = Self.stellarCode(try Self.source("DyorHQ/Menu/SideMenuView.swift"))
        XCTAssertTrue(menu.contains(".accessibilityLabel(Text(verbatim: identity.profileButtonLabel))"))
        XCTAssertFalse(menu.contains(".accessibilityLabel(\"Profile\")"))
    }

    /// Sign-out and erasing this device (`DyorHQLiteKeys.forget`) remove the profile and the blocks `ProfileStore` saved
    /// on this iPhone for the account's Stellar address, with the account's other notes.
    func testSignOutForgetsTheProfileSavedOnThisIPhone() throws {
        let evm = try XCTUnwrap(Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) })))
        let stellar = try newAddress()
        let defaults = UserDefaults.standard
        addTeardownBlock {
            for key in [ProfileStore.savedKey(stellar), LiteSession.activatedKey(stellar)] { UserDefaults.standard.removeObject(forKey: key) }
        }
        DyorHQLiteKeys.store(stellar, for: evm)
        defaults.set(try JSONEncoder().encode(["profile": ["address": stellar, "handle": "joy"]]), forKey: ProfileStore.savedKey(stellar))
        defaults.set(true, forKey: LiteSession.activatedKey(stellar))
        XCTAssertEqual(DyorHQLiteKeys.stellarAddress(for: evm), stellar)

        DyorHQLiteKeys.forget(evm: evm)
        XCTAssertNil(defaults.object(forKey: ProfileStore.savedKey(stellar)), "the saved profile and blocks go")
        XCTAssertNil(defaults.object(forKey: LiteSession.activatedKey(stellar)))
        XCTAssertNil(DyorHQLiteKeys.stellarAddress(for: evm))
    }

    // MARK: - Account deletion

    /// What the screen a deletion ends on says of a public Stellar profile DyorHQ's Stellar service refused to delete.
    private static var profileNotRemoved: String {
        "DyorHQ couldn't remove your public Stellar profile. Contact support at \(SupportLinks.supportEmail) to have it removed."
    }

    func testAccountDeletionDeletesTheStellarProfile() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        server.configure { $0.handle = "joy" }
        let (session, address) = try await signedIn(on: server)
        let profiles = try XCTUnwrap(session.profiles)
        await profiles.refresh()
        XCTAssertEqual(profiles.own?.handle, "joy")

        let deleted = try await AccountDeletion.deleteStellarProfile(session, account: try account(address), setUpHere: true)
        XCTAssertTrue(server.requests.contains("DELETE /v1/profile"))
        XCTAssertNil(profiles.own, "forgotten on this iPhone too")
        XCTAssertEqual(deleted, .removed)
        XCTAssertNil(AccountDeletion.stellarProfileNotice(deleted), "deleted: nothing more to say once the account is deleted")

        // A watched address's profile is its owner's, never this account's, and an account with no Stellar address
        // never used Stellar here: nothing asked, and the deletion goes on.
        let asked = server.requests.count
        let watched = try await AccountDeletion.deleteStellarProfile(session, account: try account(address, method: .watchOnly), setUpHere: true)
        let noStellar = try await AccountDeletion.deleteStellarProfile(session, account: try account(nil), setUpHere: true)
        let nobody = try await AccountDeletion.deleteStellarProfile(nil, account: nil, setUpHere: false)
        XCTAssertEqual(server.requests.count, asked)
        XCTAssertEqual(watched, .skipped)
        XCTAssertEqual(noStellar, .skipped)
        XCTAssertEqual(nobody, .skipped)
    }

    /// An account with a Stellar address whose profile this iPhone can't reach lets the deletion go on, asking nothing:
    /// no Stellar session kept for it, a session whose key can't sign here, or an account not set up on this iPhone
    /// (whose store, through which the profile is reached, is made only there). Deleting the account is never blocked
    /// by its Stellar profile.
    func testAProfileThisIPhoneCantReachLetsTheDeletionGoOn() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        let (session, address) = try await signedIn(on: server)
        let keyless = LiteSession(env: server.env, stellarAddress: address, keys: nil)
        XCTAssertFalse(keyless.canSign)
        let asked = server.requests.count
        for (name, lite, setUpHere) in [("no session", nil, true), ("a key that can't sign", keyless, true), ("not set up here", session, false)] as [(String, LiteSession?, Bool)] {
            do {
                let deletion = try await AccountDeletion.deleteStellarProfile(lite, account: try account(address), setUpHere: setUpHere)
                XCTAssertEqual(deletion, .skipped, name)
                XCTAssertNil(AccountDeletion.stellarProfileNotice(deletion), "\(name): Delete Account says so beforehand")
            } catch {
                XCTFail("\(name): the deletion goes on, but it stopped: \(error.localizedDescription)")
            }
        }
        XCTAssertEqual(server.requests.count, asked, "nothing asked")
    }

    /// Signed out of Stellar on this iPhone (a session with no store), an account set up here signs in again, which
    /// makes its store, then deletes its profile.
    func testDeletionSignsInAgainWhenSignedOutOfStellar() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        server.configure { $0.handle = "joy" }
        let (session, address) = try await signedIn(on: server, resumed: false)
        XCTAssertNil(session.profiles, "no store")
        try await AccountDeletion.deleteStellarProfile(session, account: try account(address), setUpHere: true)
        let requests = server.requests
        let signIn = try XCTUnwrap(requests.firstIndex(of: "POST /v1/auth/verify"), "signed in again")
        let deleted = try XCTUnwrap(requests.firstIndex(of: "DELETE /v1/profile"), "then the profile deleted")
        XCTAssertLessThan(signIn, deleted)
        XCTAssertNotNil(session.profiles, "the store, made by the sign-in")
    }

    /// A tester whose access to Stellar was turned off is refused everything with 403 `access_revoked`, the profile's
    /// deletion included: the account's deletion goes on, since asking again would get the same answer, and the screen
    /// it ends on says the profile stays and who can remove it.
    func testRevokedStellarAccessLetsTheDeletionGoOn() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        server.configure { $0.deleteRefusal = (403, "access_revoked") }
        let (session, address) = try await signedIn(on: server)
        let deletion = try await AccountDeletion.deleteStellarProfile(session, account: try account(address), setUpHere: true)
        XCTAssertTrue(server.requests.contains("DELETE /v1/profile"), "asked, and refused")
        XCTAssertEqual(deletion, .notRemoved)
        XCTAssertEqual(AccountDeletion.stellarProfileNotice(deletion), Self.profileNotRemoved, "said once the account is deleted")
    }

    /// The session refused (401) and not renewed: the deletion goes on, and the screen it ends on says the profile stays.
    func testARefusedSessionLetsTheDeletionGoOn() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        server.configure { $0.deleteRefusal = (401, "unauthorized") }
        let (session, address) = try await signedIn(on: server)
        let deletion = try await AccountDeletion.deleteStellarProfile(session, account: try account(address), setUpHere: true)
        XCTAssertTrue(server.requests.contains("DELETE /v1/profile"))
        XCTAssertEqual(deletion, .notRemoved)
        XCTAssertEqual(AccountDeletion.stellarProfileNotice(deletion), Self.profileNotRemoved, "said once the account is deleted")
    }

    /// Every other definitive answer lets the deletion go on too: another 403, a profile already gone (404 `not_found`),
    /// another refusal (400), and a server without profiles at all (every profile route 404 `no_route`). A refusal leaves
    /// the profile, which the screen the deletion ends on says; a 404 had nothing to delete, and says nothing.
    func testAnyOtherRefusalLetsTheDeletionGoOn() async throws {
        let expected: [(Int, String, AccountDeletion.StellarProfileDeletion)] = [(403, "forbidden", .notRemoved), (404, "not_found", .notThere),
                                                                                 (400, "bad_arg", .notRemoved), (409, "conflict", .notRemoved)]
        for (status, code, outcome) in expected {
            let server = IdentityServer()
            defer { server.stop() }
            server.configure { $0.deleteRefusal = (status, code) }
            let (session, address) = try await signedIn(on: server)
            let deletion = try await AccountDeletion.deleteStellarProfile(session, account: try account(address), setUpHere: true)
            XCTAssertTrue(server.requests.contains("DELETE /v1/profile"), "\(status) \(code): asked")
            XCTAssertEqual(deletion, outcome, "\(status) \(code)")
            XCTAssertEqual(AccountDeletion.stellarProfileNotice(deletion), outcome == .notRemoved ? Self.profileNotRemoved : nil, "\(status) \(code)")
        }
        let missing = IdentityServer()
        defer { missing.stop() }
        missing.configure { $0.profilesMissing = true }
        let (old, oldAddress) = try await signedIn(on: missing)
        let done = try await AccountDeletion.deleteStellarProfile(old, account: try account(oldAddress), setUpHere: true)
        XCTAssertTrue(missing.requests.contains("DELETE /v1/profile"), "asked, and its 404 counts as done")
        XCTAssertNil(AccountDeletion.stellarProfileNotice(done), "a server without profiles has nothing to delete")
    }

    /// No connection when the profile is to be deleted: the deletion stops with nothing deleted, and says to try again,
    /// since the profile can still be deleted once the connection is back.
    func testNoConnectionStopsTheDeletionUntilTriedAgain() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        server.configure { $0.deleteRefusal = (IdentityServer.connectionLost, "") }
        let (session, address) = try await signedIn(on: server)
        do {
            try await AccountDeletion.deleteStellarProfile(session, account: try account(address), setUpHere: true)
            XCTFail("no connection stops the deletion")
        } catch let error as AccountDeletion.StellarProfileNotDeleted {
            XCTAssertEqual(error, .connection)
            XCTAssertEqual(error.localizedDescription,
                           "Nothing was deleted: your Stellar profile couldn't be deleted because there's no connection. Check your network, then try again.")
        }
        XCTAssertTrue(server.requests.contains("DELETE /v1/profile"))
    }

    /// A server error (5xx) or too many requests (429) stops the deletion too, with nothing deleted, to be tried again in
    /// a few minutes.
    func testAServerErrorOrTooManyRequestsStopsTheDeletion() async throws {
        for (status, code) in [(500, "internal"), (503, "unavailable"), (429, "rate_limited")] {
            let server = IdentityServer()
            defer { server.stop() }
            server.configure { $0.deleteRefusal = (status, code) }
            let (session, address) = try await signedIn(on: server)
            do {
                try await AccountDeletion.deleteStellarProfile(session, account: try account(address), setUpHere: true)
                XCTFail("\(status): the deletion stops")
            } catch let error as AccountDeletion.StellarProfileNotDeleted {
                XCTAssertEqual(error, .busy, "\(status)")
                XCTAssertTrue(error.localizedDescription.hasSuffix("Wait a few minutes, then try again."), error.localizedDescription)
            }
        }
    }

    /// What stops the deletion, failure by failure: a closed passkey prompt as itself; no connection, a timeout, a server
    /// error and too many requests as `StellarProfileNotDeleted`; every definitive answer, nothing.
    func testOnlyAFailureAMomentsWaitCanFixStopsTheDeletion() {
        typealias Stop = AccountDeletion.StellarProfileNotDeleted
        func stop(_ error: Error) -> Stop? { AccountDeletion.stellarProfileStop(error) as? Stop }
        XCTAssertEqual(stop(LiteAPIError.transport("offline")), .connection)
        XCTAssertEqual(stop(URLError(.timedOut)), .connection, "a timeout")
        XCTAssertEqual(stop(URLError(.notConnectedToInternet)), .connection)
        XCTAssertEqual(stop(LiteSession.Failure.offline), .connection)
        XCTAssertEqual(stop(PrivyAPIError.transport("offline")), .connection)
        for status in [500, 502, 503, 504, 429] {
            XCTAssertEqual(stop(LiteAPIError.server(status: status, code: "x", message: "")), .busy, "\(status)")
        }
        XCTAssertEqual(stop(LiteSession.Failure.rateLimited), .busy)
        // A Privy account's silent Stellar sign-in signs through Privy: Privy's wallet API answering 429 or 5xx, or the
        // Privy SDK behind it, is a wait too.
        for status in [429, 503, 500] {
            XCTAssertEqual(stop(PrivyAPIError.unavailable(status: status)), .busy, "Privy \(status)")
            XCTAssertEqual(stop(ApiError.networkError(responseCode: status, description: nil)), .busy, "Privy SDK \(status)")
            XCTAssertEqual(stop(ApiError.apiError(httpCode: status, errorCode: "x", description: "")), .busy, "Privy SDK \(status)")
        }
        // A lost connection or a timeout wrapped in another error.
        XCTAssertEqual(stop(NSError(domain: "fun.dyorhq.test", code: 1, userInfo: [NSUnderlyingErrorKey: URLError(.timedOut)])), .connection)
        for (name, error) in [("401", LiteAPIError.server(status: 401, code: "unauthorized", message: "")),
                              ("403 access_revoked", LiteAPIError.server(status: 403, code: "access_revoked", message: "")),
                              ("403", LiteAPIError.server(status: 403, code: "forbidden", message: "")),
                              ("404", LiteAPIError.server(status: 404, code: "not_found", message: "")),
                              ("400", LiteAPIError.server(status: 400, code: "bad_arg", message: "")),
                              ("not signed in", LiteAPIError.notSignedIn), ("unreadable", LiteAPIError.decoding("the profile")),
                              ("access revoked", LiteSession.Failure.accessRevoked), ("no key here", LiteSession.Failure.keyNotOnDevice),
                              ("Privy 401", PrivyAPIError.refused(status: 401, code: nil)), ("Privy unreadable", PrivyAPIError.decoding("the signature")),
                              ("Privy SDK 403", ApiError.apiError(httpCode: 403, errorCode: "forbidden", description: "")),
                              ("Privy SDK 400", ApiError.networkError(responseCode: 400, description: nil)),
                              ("wrapped refusal", NSError(domain: "fun.dyorhq.test", code: 1, userInfo: [NSUnderlyingErrorKey: LiteAPIError.notSignedIn]))] as [(String, Error)] {
            XCTAssertNil(AccountDeletion.stellarProfileStop(error), "\(name): the deletion goes on")
        }
        // A closed passkey prompt stops it as itself.
        XCTAssertEqual(AccountDeletion.stellarProfileStop(LiteSession.Failure.cancelled) as? LiteSession.Failure, .cancelled)
        XCTAssertTrue(AccountDeletion.stellarProfileStop(PasskeyCeremony.Failure.cancelled) is PasskeyCeremony.Failure)
        XCTAssertTrue(AccountDeletion.stellarProfileStop(CancellationError()) is CancellationError)
    }

    /// What Delete Account shows when the deletion stopped. A passkey (Mera) account's server step runs inside
    /// `Mera.AccountDeletion.run`, which wraps what stopped it in `ServerDataNotDeleted`: the Stellar profile's own words
    /// still show, and a closed prompt (the Stellar sign-in's passkey, `LiteSession.Failure.cancelled`, or the passkey
    /// sheet) still says nothing, as for every other account. Any other server failure keeps Mera's words.
    func testDeleteAccountLooksThroughAPasskeyAccountsServerStep() async throws {
        typealias Stop = AccountDeletion.StellarProfileNotDeleted
        let address = try XCTUnwrap(Address(data: Data(repeating: 9, count: 20)))
        let signal = NoSignal()
        func stopped(by error: Error) async -> Error? {
            do {
                _ = try await Mera.AccountDeletion.run(account: address,
                                                       confirm: { Mera.AccountDeletion.Confirmation(credentialID: Data([1]), address: address) },
                                                       deleteServerData: { throw error }, signal: signal, eraseLocalData: {})
                return nil
            } catch {
                return error
            }
        }
        for stop in [Stop.busy, Stop.connection] {
            let wrapped = try await XCTUnwrapAsync(await stopped(by: stop))
            XCTAssertTrue(wrapped is Mera.AccountDeletion.ServerDataNotDeleted, "Mera wraps it")
            XCTAssertEqual(AccountDeletion.failureMessage(wrapped), stop.localizedDescription, "its own words")
            XCTAssertEqual(AccountDeletion.failureMessage(stop), stop.localizedDescription, "every other account")
        }
        for cancel in [LiteSession.Failure.cancelled, PasskeyCeremony.Failure.cancelled, CancellationError()] as [Error] {
            let wrapped = try await XCTUnwrapAsync(await stopped(by: cancel))
            XCTAssertNil(AccountDeletion.failureMessage(wrapped), "\(cancel): the form stays as it was")
            XCTAssertNil(AccountDeletion.failureMessage(cancel), "\(cancel): every other account")
        }
        XCTAssertEqual(signal.reports, 0, "nothing reported to the passkey provider")
        let other = try await XCTUnwrapAsync(await stopped(by: URLError(.badServerResponse)))
        XCTAssertEqual(AccountDeletion.failureMessage(other), "Couldn't delete your data. Nothing on this phone was changed. Try again.")
        XCTAssertEqual(AccountDeletion.failureMessage(LiteSession.Failure.offline), "No connection. Check your network and try again.")

        let deletion = try Self.source("DyorHQ/Profile/AccountDeletion.swift")
        let form = try XCTUnwrap(deletion.components(separatedBy: "private func deleteAccount() async {").last?.components(separatedBy: "\n    }\n").first)
        XCTAssertTrue(form.contains("self.error = AccountDeletion.failureMessage(error)"))
        XCTAssertFalse(form.contains("isUserCancellation"), "every failure goes through failureMessage")
    }

    /// Delete Account lists the public Stellar profile under What is deleted only where the deletion deletes it: an
    /// account set up on this iPhone whose Stellar session can sign. Where this iPhone can't reach it, the list says so
    /// instead, and that DyorHQ support can remove it; a watched address or an account that never used Stellar here
    /// says nothing of it.
    func testDeleteAccountSaysWhetherTheStellarProfileIsDeleted() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        let (session, address) = try await signedIn(on: server)
        let keyless = LiteSession(env: server.env, stellarAddress: address, keys: nil)
        typealias Line = AccountDeletion.StellarProfileLine
        XCTAssertEqual(AccountDeletion.stellarProfileLine(account: try account(address), lite: session, setUpHere: true), Line.deleted)
        XCTAssertEqual(AccountDeletion.stellarProfileLine(account: try account(address), lite: nil, setUpHere: true), Line.unreachable, "no session")
        XCTAssertEqual(AccountDeletion.stellarProfileLine(account: try account(address), lite: keyless, setUpHere: true), Line.unreachable, "a key that can't sign")
        XCTAssertEqual(AccountDeletion.stellarProfileLine(account: try account(address), lite: session, setUpHere: false), Line.unreachable, "not set up here")
        XCTAssertNil(AccountDeletion.stellarProfileLine(account: try account(address, method: .watchOnly), lite: session, setUpHere: true))
        XCTAssertNil(AccountDeletion.stellarProfileLine(account: try account(nil), lite: session, setUpHere: true))
        XCTAssertNil(AccountDeletion.stellarProfileLine(account: nil, lite: session, setUpHere: true))
        XCTAssertEqual(liteTr(AccountDeletion.stellarProfileUnreachable),
                       "This iPhone can't reach your public Stellar profile (its handle and photo), so it isn't deleted with your account. DyorHQ support can remove it: contact \(SupportLinks.supportEmail).")

        // The list's line only where it is deleted, the paragraph under the list only where it can't be reached
        // (`AccountDeletion.deleteAccountLines`), for an account with a social identity and one made from a Stellar key alike.
        let stellarKey = Session.Account(address: StellarOnlyStore.internalID(for: address), method: .imported, label: nil, stellar: address)
        for deleting in [try account(address), stellarKey] {
            let deleted = AccountDeletion.deleteAccountLines(account: deleting, stellarProfile: .deleted)
            XCTAssertTrue(deleted.items.contains(.stellarProfile), "\(deleting.method)")
            XCTAssertFalse(deleted.notes.contains(.stellarProfileUnreachable), "\(deleting.method)")
            let unreachable = AccountDeletion.deleteAccountLines(account: deleting, stellarProfile: .unreachable)
            XCTAssertFalse(unreachable.items.contains(.stellarProfile), "\(deleting.method)")
            XCTAssertEqual(unreachable.notes.first, .stellarProfileUnreachable, "\(deleting.method): first under the list, as before")
            let none = AccountDeletion.deleteAccountLines(account: deleting, stellarProfile: nil)
            XCTAssertFalse(none.items.contains(.stellarProfile) || none.notes.contains(.stellarProfileUnreachable), "\(deleting.method)")
        }
        let deletion = Self.stellarCode(try Self.source("DyorHQ/Profile/AccountDeletion.swift"))
        let view = try XCTUnwrap(deletion.components(separatedBy: "struct DeleteAccountView: View {").last)
        XCTAssertTrue(view.contains("return AccountDeletion.deleteAccountLines(account: session.account, stellarProfile: stellarProfileLine)"),
                      "the list goes by the line")
        XCTAssertTrue(view.contains("case .stellarProfile:\n                            Label {\n                                Text(\"Your public Stellar profile: its handle and photo, and the reports and blocks you made\", tableName: \"StellarProfile\""))
        XCTAssertTrue(view.contains("case .stellarProfileUnreachable: Paragraph(AccountDeletion.stellarProfileUnreachable)"))
        XCTAssertTrue(view.contains("AccountDeletion.stellarProfileLine(account: account, lite: StellarLiveSession.session(owner: account.address),"),
                      "the session the deletion uses")
        XCTAssertFalse(view.contains("if session.canSign, session.account?.stellar != nil {"), "never listed on the account alone")
        let delete = try XCTUnwrap(deletion.components(separatedBy: "static func deleteStellarProfile(").last?.components(separatedBy: "\n    }\n").first)
        XCTAssertTrue(delete.contains("stellarProfileLine(account: account, lite: lite, setUpHere: setUpHere) == .deleted"), "the same conditions")
    }

    /// The Stellar profile is the first thing deleted, before the server rows, the Privy account and this device, for
    /// every account and for a passkey account alike, so a failure leaves everything as it was.
    func testDeletionDeletesTheStellarProfileFirst() throws {
        let deletion = try Self.source("DyorHQ/Profile/AccountDeletion.swift")
        let run = try XCTUnwrap(deletion.components(separatedBy: "static func run(session: Session, social: SocialSession, env: AppEnvironment) async throws {").last)
        let stellar = try XCTUnwrap(run.range(of: "try await deleteStellarProfile(StellarLiveSession.session(owner: account.address)"))
        for later in ["notice = try await deleteEmailSignIn(social: social)", "try await deleteServerRows(wallet: wallet, social: social)",
                      "invoke(function: \"delete-account\", bearer: privyToken)", "await session.eraseLocalData()"] {
            let at = try XCTUnwrap(run.range(of: later), later)
            XCTAssertLessThan(stellar.lowerBound, at.lowerBound, later)
        }
        let passkey = try XCTUnwrap(deletion.components(separatedBy: "private static func deletePasskeyServerRows(").last)
        let first = try XCTUnwrap(passkey.range(of: "try await deleteStellarProfile(StellarLiveSession.session(owner: address)"))
        XCTAssertLessThan(first.lowerBound, try XCTUnwrap(passkey.range(of: "try await deleteServerRows(wallet: wallet, social: social)")).lowerBound)
    }

    /// A deletion that went on although DyorHQ's Stellar service refused for good to delete the public profile says so on
    /// the screen it ends on, with who can remove it: after what the Privy steps left to do, each a paragraph of its own,
    /// and on a passkey account's "Account deleted." screen, which clears it when closed. A profile deleted, one there
    /// was none of (404), or one this iPhone can't reach (which Delete Account says beforehand) adds nothing.
    func testADeletionThatLeavesTheStellarProfileSaysSo() throws {
        XCTAssertEqual(AccountDeletion.stellarProfileNotice(.notRemoved), Self.profileNotRemoved)
        for outcome in [AccountDeletion.StellarProfileDeletion.removed, .notThere, .skipped] {
            XCTAssertNil(AccountDeletion.stellarProfileNotice(outcome), "\(outcome)")
        }
        let privy = "Your DyorHQ data was deleted and this iPhone is signed out."
        XCTAssertEqual(AccountDeletion.deletionNotice(privy, Self.profileNotRemoved), "\(privy)\n\n\(Self.profileNotRemoved)")
        XCTAssertEqual(AccountDeletion.deletionNotice(nil, Self.profileNotRemoved), Self.profileNotRemoved)
        XCTAssertEqual(AccountDeletion.deletionNotice(privy, nil), privy)
        XCTAssertNil(AccountDeletion.deletionNotice(nil, nil), "nothing left: onboarding")

        let deletion = Self.stellarCode(try Self.source("DyorHQ/Profile/AccountDeletion.swift"))
        func body(_ declaration: String) throws -> String {
            try XCTUnwrap(deletion.components(separatedBy: declaration).last?.components(separatedBy: "\n    }\n").first, declaration)
        }
        let run = try body("static func run(session: Session, social: SocialSession, env: AppEnvironment) async throws {")
        XCTAssertTrue(run.contains("stellarNote = stellarProfileNotice(stellarProfile)"))
        XCTAssertTrue(run.contains("session.deletionNotice = deletionNotice(notice, stellarNote)"))
        let rows = try body("private static func deletePasskeyServerRows(")
        XCTAssertTrue(rows.contains("stellarNote = stellarProfileNotice(stellarProfile)"))
        XCTAssertTrue(rows.contains("return stellarNote"))
        let passkey = try body("static func deletePasskeyAccount(")
        XCTAssertTrue(passkey.contains("stellarNote = try await deletePasskeyServerRows(address: address, session: session, social: social)"))
        XCTAssertTrue(passkey.contains("session.deletionNotice = stellarNote"))
        let deleted = try XCTUnwrap(deletion.components(separatedBy: "struct AccountDeletedView: View {").last)
        XCTAssertTrue(deleted.contains("Paragraph(verbatim: notice)"), "a passkey account's last screen shows it")
        for root in ["DyorHQ/Lite/Shell/StellarAppRoot.swift", "DyorHQ/App/RootView.swift"] {
            let text = try Self.source(root)
            let start = try XCTUnwrap(text.range(of: "AccountDeletedView(done: done, notice: session.deletionNotice) {"), root)
            let close = try XCTUnwrap(text[start.upperBound...].firstIndex(of: "}"), root)
            let onClose = String(text[start.upperBound..<close])
            XCTAssertTrue(onClose.contains("session.passkeyDeletion = nil"), root)
            XCTAssertTrue(onClose.contains("session.deletionNotice = nil"), "\(root): closed with the screen, never shown again after it")
        }
    }

    // MARK: - Account deletion, sign-in method by sign-in method

    /// An account imported from a Stellar secret key (S…) has no social identity (`AccountDeletion.hasSocialIdentity`):
    /// its id is made from its Stellar address, and it has no wallet that could sign DyorHQ's social sign-in. Its deletion
    /// asks that backend nothing, deletes the public Stellar profile first, then everything this iPhone kept for it, and
    /// ends signed out on the start screen.
    func testDeletingASecretKeyAccountSkipsTheSocialStep() async throws {
        let secret = try StellarSigner(seed: (0..<32).map { _ in UInt8.random(in: 0...255) }).secret
        try await assertStellarKeyAccountDeletion(StellarImportValidator.signer(kind: .secretKey, text: secret))
    }

    /// An account imported from a Stellar recovery phrase (its SEP-5 key, as Import a wallet reads it) is made from a
    /// Stellar key too: no social identity, and the same deletion as a secret key's.
    func testDeletingAStellarRecoveryPhraseAccountSkipsTheSocialStep() async throws {
        let phrase = try XCTUnwrap(Mnemonic.phrase(entropy: (0..<32).map { _ in UInt8.random(in: 0...255) }))
        try await assertStellarKeyAccountDeletion(StellarImportValidator.signer(kind: .phrase, text: phrase))
    }

    /// An account made from a Stellar key whose public Stellar profile DyorHQ's Stellar service refuses for good to delete
    /// (403 `access_revoked`, a tester whose access was turned off): the deletion goes on all the same, asking DyorHQ's
    /// social backend nothing, erases this iPhone and signs out, and the screen it ends on says DyorHQ couldn't remove the
    /// profile and who can.
    func testARefusedStellarProfileLetsAStellarKeyAccountsDeletionFinish() async throws {
        try requireKeychain()
        let (lite, social, _) = deletionServers()
        let env = deletionEnvironment(social: social)
        let secret = try StellarSigner(seed: (0..<32).map { _ in UInt8.random(in: 0...255) }).secret
        let imported = await env.session.importStellar(try StellarImportValidator.signer(kind: .secretKey, text: secret))
        XCTAssertTrue(imported, "kept in the Keychain")
        let account = try XCTUnwrap(env.session.account)
        forgetAfterwards(account)
        XCTAssertTrue(StellarOnlyStore.isStellarOnly(account))
        XCTAssertFalse(AccountDeletion.hasSocialIdentity(account))
        try await keepStellarSession(for: account, on: lite)
        lite.configure { $0.deleteRefusal = (403, "access_revoked") }

        try await AccountDeletion.run(session: env.session, social: env.social, env: env)

        XCTAssertTrue(lite.requests.contains("DELETE /v1/profile"), "asked, and refused")
        XCTAssertEqual(social.requests, [], "the social step: no sign-in, and nothing deleted there")
        XCTAssertNil(env.social.error)
        assertErased(env, account: account,
                     notice: "DyorHQ couldn't remove your public Stellar profile. Contact support at \(SupportLinks.supportEmail) to have it removed.")
    }

    /// A wallet imported on Monad from its recovery phrase (`ImportWalletView`: the phrase's Monad key, and its Stellar
    /// key from the same phrase) signs DyorHQ's social sign-in with its Monad key, so it has a social identity. Its
    /// deletion signs in before anything is deleted, deletes the public Stellar profile, then the profile picture and the
    /// rows on that backend, and ends signed out on the start screen.
    func testDeletingAWalletImportedOnMonadRunsTheSocialStep() async throws {
        try requireKeychain()
        let (lite, social, journal) = deletionServers()
        let env = deletionEnvironment(social: social)
        let phrase = try XCTUnwrap(Mnemonic.phrase(entropy: (0..<32).map { _ in UInt8.random(in: 0...255) }))
        let derived = try XCTUnwrap(WalletImport.account(fromMnemonic: phrase))
        let imported = await env.session.importWallet(derived)
        XCTAssertTrue(imported, "kept in the Keychain")
        LiteKeyBootstrap.didImport(phrase: phrase, evm: derived.address)
        env.session.refreshStellarAddress()
        let account = try XCTUnwrap(env.session.account)
        forgetAfterwards(account)
        XCTAssertEqual(account.method, .imported)
        XCTAssertEqual(account.address, derived.address, "its id is its Monad wallet")
        XCTAssertEqual(account.stellar, try StellarDerivation.sep5(mnemonic: phrase).address)
        XCTAssertNotNil(env.session.wallet, "a wallet that signs the social sign-in")
        XCTAssertTrue(AccountDeletion.hasSocialIdentity(account))
        try await keepStellarSession(for: account, on: lite)

        try await AccountDeletion.run(session: env.session, social: env.social, env: env)

        try assertSocialStep(social, journal: journal, emailSignIn: false)
        assertErased(env, account: account)
    }

    /// An Email & Password account signs DyorHQ's social sign-in with the wallet its email and password derive, kept on this
    /// iPhone, so it has a social identity. Its deletion signs in, deletes the public Stellar profile, then the email
    /// sign-in at Privy (delete-account, for the email-password method) and the rows on that backend, and ends signed out
    /// on the start screen.
    func testDeletingAnEmailAndPasswordAccountRunsTheSocialStep() async throws {
        try requireKeychain()
        let (lite, social, journal) = deletionServers()
        let env = deletionEnvironment(social: social)
        // What a log-in keeps (`Session.commitPasswordWallet`, `LiteKeyBootstrap.didDeriveEmailWallet`), found at launch.
        let key = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 1...255)) }.joined()
        let derived = try XCTUnwrap(WalletImport.account(fromPrivateKey: key))
        let seed = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let pepper = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        XCTAssertTrue(ImportedWalletStore.save(privateKey: derived.privateKey), "kept in the Keychain")
        LocalWalletMeta.setEmailPassword(email: "deletion@example.com")
        LiteKeyBootstrap.didDeriveEmailWallet(seed: seed, pepper: pepper, evm: derived.address)
        env.session.start()
        let account = try XCTUnwrap(env.session.account)
        forgetAfterwards(account)
        XCTAssertEqual(account.method, .emailPassword)
        XCTAssertEqual(account.address, derived.address, "its id is the wallet its email and password derive")
        XCTAssertEqual(account.stellar, try StellarDerivation.emailV2(seed: [UInt8](seed), pepper: [UInt8](pepper)).address)
        XCTAssertNotNil(env.session.wallet, "a wallet that signs the social sign-in")
        XCTAssertTrue(AccountDeletion.hasSocialIdentity(account))
        try await keepStellarSession(for: account, on: lite)

        try await AccountDeletion.run(session: env.session, social: env.social, env: env)

        try assertSocialStep(social, journal: journal, emailSignIn: true)
        XCTAssertEqual(social.deleteAccountMethods, ["email-password"], "the email sign-in at Privy")
        assertErased(env, account: account)
        XCTAssertNil(LocalWalletMeta.load())
    }

    /// A watched address signs nothing and has no social identity: Delete Account only forgets it on this iPhone. Nothing
    /// is asked of DyorHQ's social backend, nor of its Stellar service (the profile there is its owner's, never this
    /// account's), and the deletion ends signed out on the start screen.
    func testDeletingAWatchedAddressOnlyForgetsIt() async throws {
        let (lite, social, _) = deletionServers()
        let env = deletionEnvironment(social: social)
        let watched = try XCTUnwrap(StellarAccountID(try newAddress()))
        env.session.watch(stellar: watched)
        let account = try XCTUnwrap(env.session.account)
        forgetAfterwards(account)
        XCTAssertEqual(account.method, .watchOnly)
        XCTAssertFalse(account.canSign)
        XCTAssertFalse(AccountDeletion.hasSocialIdentity(account))
        // The Stellar session the app keeps for it, which signs nothing.
        StellarLiveSession.hold(LiteSession(env: lite.env, stellarAddress: watched.checksummed, keys: nil), owner: account.address)

        try await AccountDeletion.run(session: env.session, social: env.social, env: env)

        XCTAssertEqual(social.requests, [], "nothing asked of the social backend")
        XCTAssertFalse(lite.requests.contains("DELETE /v1/profile"), "its owner's profile, never asked")
        assertErased(env, account: account)
    }

    /// An Apple account signs DyorHQ's social sign-in with Privy's embedded wallet, which is its id: it has a social
    /// identity, and its deletion signs in before anything is deleted. A Privy sign-in can't be made here (it needs Privy
    /// itself), so this checks the predicate for such an account, the wallet a Privy sign-in signs with, and that the
    /// deletion goes by the predicate.
    func testDeletingAnAppleAccountRunsTheSocialStep() throws {
        try assertPrivyAccountHasTheSocialStep(.apple)
    }

    /// A Google account: Privy's embedded wallet, as an Apple account's (`testDeletingAnAppleAccountRunsTheSocialStep`).
    func testDeletingAGoogleAccountRunsTheSocialStep() throws {
        try assertPrivyAccountHasTheSocialStep(.google)
    }

    /// An account signed in with an email code: Privy's embedded wallet, as an Apple account's.
    func testDeletingAnEmailCodeAccountRunsTheSocialStep() throws {
        try assertPrivyAccountHasTheSocialStep(.email)
    }

    /// A Privy passkey account: Privy's embedded wallet, as an Apple account's.
    func testDeletingAPrivyPasskeyAccountRunsTheSocialStep() throws {
        try assertPrivyAccountHasTheSocialStep(.passkey)
    }

    /// A DyorHQ passkey account signs DyorHQ's social sign-in with the wallet its passkey derives, so it has a social
    /// identity. Its deletion goes through `deletePasskeyAccount`, whose server step signs in with the session the
    /// deletion's passkey prompt opens, then deletes the public Stellar profile and the rows. It can't be run here: it
    /// starts with a passkey prompt, and the Simulator's stand-in passkey never signs in to the social backend. So this
    /// checks the predicate, the wallet a passkey account signs with, and the deletion's path for it.
    func testDeletingADyorHQPasskeyAccountRunsTheSocialStep() throws {
        let wallet = try XCTUnwrap(Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) })))
        for stellar in [nil, try newAddress()] {
            XCTAssertTrue(AccountDeletion.hasSocialIdentity(Session.Account(address: wallet, method: .meraPasskey, label: "Passkey", stellar: stellar)))
        }
        let session = Self.stellarCode(try Self.source("DyorHQ/Wallet/Session.swift"))
        let signIn = try Self.body(of: "func signInWithMera(create: Bool, onDeviceOnly: Bool = false) async throws {", in: session)
        XCTAssertTrue(signIn.contains("wallet = MeraWallet(address: address, session: mera)"), "the passkey's wallet signs")
        XCTAssertTrue(signIn.contains("state = signedIn(address, .meraPasskey, tr(\"Passkey\"))"), "its id is that wallet")

        let deletion = Self.stellarCode(try Self.source("DyorHQ/Profile/AccountDeletion.swift"))
        let run = try Self.body(of: "static func run(session: Session, social: SocialSession, env: AppEnvironment) async throws {", in: deletion)
        let routed = try XCTUnwrap(run.range(of: "if account.method == .meraPasskey {\n            try await deletePasskeyAccount(shown: account.address, session: session, social: social, env: env)\n            return\n        }"))
        XCTAssertLessThan(routed.lowerBound, try XCTUnwrap(run.range(of: "let socialStep = hasSocialIdentity(account)")).lowerBound)
        let rows = try Self.body(of: "private static func deletePasskeyServerRows(", in: deletion)
        let signedIn = try XCTUnwrap(rows.range(of: "if !social.isSignedIn, let signer = session.backgroundWallet {\n            await social.signIn(address: address, wallet: signer)\n        }"))
        let checked = try XCTUnwrap(rows.range(of: "guard social.isSignedIn, await social.client.signedInWallet?.lowercased() == wallet else {"))
        let profile = try XCTUnwrap(rows.range(of: "try await deleteStellarProfile(StellarLiveSession.session(owner: address)"))
        let deleted = try XCTUnwrap(rows.range(of: "try await deleteServerRows(wallet: wallet, social: social)"))
        XCTAssertLessThan(signedIn.lowerBound, checked.lowerBound)
        XCTAssertLessThan(checked.lowerBound, profile.lowerBound, "signed in before anything is deleted")
        XCTAssertLessThan(profile.lowerBound, deleted.lowerBound, "the Stellar profile first")
    }

    // MARK: - Delete Account's text, account by account

    /// An account with a social identity (a Privy login, a wallet imported on Monad, Email & Password, a DyorHQ passkey)
    /// keeps Delete Account's list as it was: its data on DyorHQ's social backend, its sign-in account, the public
    /// Stellar profile where it is deleted (else the paragraph that says it stays), everything on this device, and the
    /// wallet's one signature under the button; what it made stays on the Stellar network, never the Monad blockchain. A
    /// watched address keeps its own words. None of it is what an account made from a Stellar key is told.
    func testDeleteAccountListsTheSocialDataOfAnAccountWithASocialIdentity() throws {
        typealias Lines = AccountDeletion.DeleteAccountLines
        let social: [Lines.Item] = [.socialProfile, .alerts, .notifications]
        let wallet = try XCTUnwrap(Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) })))
        let stellar = try newAddress()
        let methods: [(Session.Method, [Lines.Item])] = [(.apple, [.privyAccount]), (.google, [.privyAccount]), (.email, [.privyAccount]),
                                                          (.passkey, [.privyAccount]), (.imported, []), (.emailPassword, [.privyEmailAccount]),
                                                          (.meraPasskey, [.passkeyRemoved])]
        for (method, signIn) in methods {
            let account = Session.Account(address: wallet, method: method, label: nil, stellar: stellar)
            XCTAssertTrue(AccountDeletion.hasSocialIdentity(account), "\(method)")
            let footer: Lines.Footer = method == .meraPasskey ? .passkeyPrompt : .walletSignature
            XCTAssertEqual(AccountDeletion.deleteAccountLines(account: account, stellarProfile: .deleted),
                           Lines(items: social + signIn + [.stellarProfile, .thisDevice], notes: [.stellarStays], footer: footer), "\(method)")
            XCTAssertEqual(AccountDeletion.deleteAccountLines(account: account, stellarProfile: .unreachable),
                           Lines(items: social + signIn + [.thisDevice], notes: [.stellarProfileUnreachable, .stellarStays], footer: footer), "\(method)")
            let noStellar = Session.Account(address: wallet, method: method, label: nil, stellar: nil)
            XCTAssertEqual(AccountDeletion.deleteAccountLines(account: noStellar, stellarProfile: nil),
                           Lines(items: social + signIn + [.thisDevice], notes: [.stellarStays], footer: footer), "\(method), no Stellar address")
            for (deleting, stellarProfile) in [(account, AccountDeletion.StellarProfileLine.deleted), (account, .unreachable), (noStellar, nil)] {
                XCTAssertFalse(AccountDeletion.deleteAccountLines(account: deleting, stellarProfile: stellarProfile).notes.contains(.monadVersionUnaffected),
                               "\(method): its Monad data is this account's, and its deletion deletes it")
            }
        }
        let watched = Session.Account(address: StellarOnlyStore.internalID(for: stellar), method: .watchOnly, label: nil, stellar: stellar)
        for account in [watched, nil] {
            XCTAssertEqual(AccountDeletion.deleteAccountLines(account: account, stellarProfile: nil),
                           Lines(items: social + [.thisDevice], notes: [.stellarStays], footer: .watchedAddress), "a watched address, as before")
            XCTAssertFalse(AccountDeletion.deleteAccountLines(account: account, stellarProfile: nil).notes.contains(.monadVersionUnaffected))
        }
        let stellarKey = Session.Account(address: StellarOnlyStore.internalID(for: stellar), method: .imported, label: nil, stellar: stellar)
        let imported = Session.Account(address: wallet, method: .imported, label: nil, stellar: stellar)
        XCTAssertNotEqual(AccountDeletion.deleteAccountLines(account: stellarKey, stellarProfile: .deleted),
                          AccountDeletion.deleteAccountLines(account: imported, stellarProfile: .deleted), "a Stellar key's account is told otherwise")
        try assertDeleteAccountShowsItsLines()
    }

    /// An account made from a Stellar secret key (S…) has no social identity and signs nothing for its deletion: Delete
    /// Account lists only its public Stellar profile, the keys on this iPhone, its saved session and what this iPhone
    /// kept, and its sign-in here; says its transactions and coins stay on the Stellar network and the images published for
    /// those coins stay online, and that anything from the Monad version of DyorHQ isn't part of this account; and under
    /// the button, that the profile goes first, then everything on this iPhone. Nothing of DyorHQ's social backend, the
    /// Monad blockchain or a signature.
    func testDeleteAccountListsOnlyWhatASecretKeyAccountsDeletionDeletes() throws {
        let secret = try StellarSigner(seed: (0..<32).map { _ in UInt8.random(in: 0...255) }).secret
        try assertStellarKeyAccountLines(StellarImportValidator.signer(kind: .secretKey, text: secret))
    }

    /// An account made from a Stellar recovery phrase (its SEP-5 key) is told the same as a secret key's.
    func testDeleteAccountListsOnlyWhatAStellarRecoveryPhraseAccountsDeletionDeletes() throws {
        let phrase = try XCTUnwrap(Mnemonic.phrase(entropy: (0..<32).map { _ in UInt8.random(in: 0...255) }))
        try assertStellarKeyAccountLines(StellarImportValidator.signer(kind: .phrase, text: phrase))
    }

    /// Where this iPhone can't reach an account made from a Stellar key's public Stellar profile (its Stellar session
    /// signs nothing here, or it isn't set up here), the list leaves the profile out and says under it, as before, that it
    /// stays and who can remove it; the words under the button say only this iPhone is deleted.
    func testDeleteAccountSaysWhenAStellarKeyAccountsProfileIsOutOfReach() async throws {
        let server = IdentityServer()
        defer { server.stop() }
        let (session, address) = try await signedIn(on: server)
        let account = Session.Account(address: StellarOnlyStore.internalID(for: address), method: .imported, label: nil, stellar: address)
        XCTAssertFalse(AccountDeletion.hasSocialIdentity(account))
        typealias Lines = AccountDeletion.DeleteAccountLines
        let keyless = LiteSession(env: server.env, stellarAddress: address, keys: nil)
        for (lite, setUpHere, why) in [(nil, true, "no session"), (keyless, true, "a key that can't sign"), (session, false, "not set up here")] as [(LiteSession?, Bool, String)] {
            let line = AccountDeletion.stellarProfileLine(account: account, lite: lite, setUpHere: setUpHere)
            XCTAssertEqual(line, .unreachable, why)
            XCTAssertEqual(AccountDeletion.deleteAccountLines(account: account, stellarProfile: line),
                           Lines(items: [.keysOnThisIPhone, .savedSession, .signIn], notes: [.stellarProfileUnreachable, .stellarStays, .monadVersionUnaffected],
                                 footer: .thisIPhone), why)
        }
        let reached = AccountDeletion.stellarProfileLine(account: account, lite: session, setUpHere: true)
        XCTAssertEqual(reached, .deleted)
        XCTAssertEqual(AccountDeletion.deleteAccountLines(account: account, stellarProfile: reached),
                       Lines(items: [.stellarProfile, .keysOnThisIPhone, .savedSession, .signIn], notes: [.stellarStays, .monadVersionUnaffected],
                             footer: .stellarProfileThenThisIPhone))
        XCTAssertEqual(liteTr(AccountDeletion.stellarKeyDeletionThisIPhone), "Everything on this iPhone is deleted, and you're signed out. This cannot be undone.")
        XCTAssertEqual(liteTr(AccountDeletion.stellarProfileUnreachable),
                       "This iPhone can't reach your public Stellar profile (its handle and photo), so it isn't deleted with your account. DyorHQ support can remove it: contact \(SupportLinks.supportEmail).")
        try assertDeleteAccountShowsItsLines()
    }

    // MARK: - Delete Account names Stellar, never Monad or Moments

    /// Every account's Delete Account, in English: each line, paragraph and footer its lines hold, as its case in
    /// `DeleteAccountView` shows it in this build, names the Stellar network and never Monad, but for the one line that
    /// says an account made from a Stellar key leaves the Monad version of DyorHQ alone; and never Moments, which Stellar
    /// doesn't have. Each sign-in method with a social identity (its public Stellar profile reached, out of reach, or no
    /// Stellar address), an account made from a Stellar secret key and one from a Stellar recovery phrase (profile reached
    /// or out of reach), and a watched address.
    func testEveryAccountsDeleteAccountNamesStellarNeverMonadOrMoments() throws {
        let unaffected = "Anything from the Monad version of DyorHQ isn't part of this account and isn't affected."
        for (kind, lines) in try everyAccountsLines() {
            let shown = try shownLines(lines, kind)
            XCTAssertEqual(shown.count, lines.items.count + lines.notes.count + 1, "\(kind): every line, paragraph and footer is read")
            XCTAssertFalse(lines.notes.contains(.monadStays), "\(kind): nothing stays on Monad")
            XCTAssertTrue(lines.notes.contains(.stellarStays), "\(kind): what it made stays on the Stellar network")
            XCTAssertTrue(shown.contains { $0.english.contains("stay on the Stellar network") }, "\(kind)")
            for line in shown {
                if line.key != unaffected {
                    XCTAssertFalse(line.english.contains("Monad"), "\(kind): \(line.english)")
                }
                for word in Self.momentsWords {
                    XCTAssertFalse(line.english.contains(word), "\(kind): \(line.english)")
                }
            }
            let mentions = shown.filter { $0.english.contains("Monad") }.map(\.key)
            XCTAssertEqual(mentions, lines.notes.contains(.monadVersionUnaffected) ? [unaffected] : [], "\(kind): Monad, only in that line")
        }
    }

    /// The same lines in every language the app ships: no translation of any key Delete Account's lines use names Monad
    /// (but for the line that the Monad version of DyorHQ isn't affected) or Moments, and each is translated.
    func testDeleteAccountsLinesNameNoMonadOrMomentsInAnyLanguage() throws {
        let unaffected = "Anything from the Monad version of DyorHQ isn't part of this account and isn't affected."
        var keys: Set<ShownLine> = []
        for (kind, lines) in try everyAccountsLines() {
            keys.formUnion(try shownLines(lines, kind))
        }
        XCTAssertGreaterThanOrEqual(keys.count, 15, "every line of every account")
        for line in keys {
            let values = try Self.translations(of: line.key, in: line.table)
            for language in Self.languages {
                let value = try XCTUnwrap(values[language], "\(line.key) [\(language)]")
                XCTAssertFalse(value.isEmpty, "\(line.key) [\(language)]")
                if line.key != unaffected {
                    XCTAssertFalse(value.contains("Monad"), "\(line.key) [\(language)]: \(value)")
                }
                for word in Self.momentsWords {
                    XCTAssertFalse(value.contains(word), "\(line.key) [\(language)]: \(value)")
                }
            }
        }
        XCTAssertTrue(keys.contains { $0.key == unaffected }, "the one line that names Monad, for an account made from a Stellar key")
    }

    /// A DyorHQ passkey account's What could be lost, in this build: what the passkey holds on Stellar and elsewhere,
    /// with no MON, Perpl, NFTs, Moments or EVM bridge, which are the Monad version's, and no Monad, in any language.
    func testAPasskeyAccountsWhatCouldBeLostNamesNoMonadOrMoments() throws {
        let deletion = Self.stellarCode(try Self.source("DyorHQ/Profile/AccountDeletion.swift"))
        let sections = try Self.body(of: "@ViewBuilder private func passkeySections(_ address: Address) -> some View {", in: deletion)
        let lost = try XCTUnwrap(sections.components(separatedBy: "Text(\"What could be lost\")").first?
            .components(separatedBy: "Section {").last, "the What could be lost section")
        let footer = try XCTUnwrap(sections.components(separatedBy: "Text(\"What could be lost\")").last)
        let shown = try Self.writtenLines(in: lost + footer, deletion: deletion)
        XCTAssertGreaterThanOrEqual(shown.count, 5, "the list, its toggle and the words under it: \(shown.map(\.key))")
        let monadOnly = try NSRegularExpression(pattern: "(?<![A-Za-z])MON(?![A-Za-z])|Monad|Perpl|EVM")
        for line in shown {
            let values = try Self.translations(of: line.key, in: line.table)
            for language in ["en"] + Self.languages {
                let value = try XCTUnwrap(values[language], "\(line.key) [\(language)]")
                XCTAssertNil(monadOnly.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)), "\(line.key) [\(language)]: \(value)")
                for word in Self.momentsWords + ["NFT"] {
                    XCTAssertFalse(value.contains(word), "\(line.key) [\(language)]: \(value)")
                }
            }
        }
        XCTAssertTrue(shown.contains { $0.english.contains("Stellar wallet") }, "the Stellar wallet's funds: \(shown.map(\.english))")
    }

    /// A DyorHQ passkey account's Delete Account on Stellar leads with the account's Stellar wallet (G…), the address
    /// Profile shows (the account's own, else the one its Stellar session or this iPhone has for it), never the 0x… wallet
    /// its passkey derives too; and Move Funds Out opens Stellar's Send sheet (`StellarSendSheet`, with its review and
    /// confirm), as Profile › Send does, never Monad's `SendSheet`. Before this iPhone has the account's Stellar address,
    /// it says so, offers no send and falls back on nothing of Monad's. Its text names no Monad, EVM or wallet app in any
    /// language.
    func testAPasskeyAccountsDeleteAccountShowsItsStellarAddressAndSendsOnStellar() throws {
        typealias Wallet = AccountDeletion.PasskeyWallet
        let evm = try XCTUnwrap(Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) })))
        addTeardownBlock { DyorHQLiteKeys.forget(evm: evm) }
        let stellar = try newAddress()
        let account = Session.Account(address: evm, method: .meraPasskey, label: "Passkey", stellar: stellar)
        let shown = AccountDeletion.passkeyWallet(account: account, stellarSession: nil)
        XCTAssertEqual(shown, Wallet(address: stellar, moveFundsOut: .stellarSend))
        let address = try XCTUnwrap(shown.address)
        XCTAssertTrue(address.hasPrefix("G") && address.count == 56, address)
        XCTAssertFalse(address.lowercased().contains(evm.checksummed.lowercased().dropFirst(2)), "never the 0x… wallet")
        XCTAssertFalse(address.contains("0x"))

        // No Stellar address on this iPhone yet: none shown and no send, never Monad's.
        let unknown = Session.Account(address: evm, method: .meraPasskey, label: "Passkey", stellar: nil)
        XCTAssertEqual(AccountDeletion.passkeyWallet(account: unknown, stellarSession: nil), Wallet(address: nil, moveFundsOut: .unavailable))
        // Profile's fallback: the Stellar address this iPhone stored for the account. The account's own comes first.
        let stored = try newAddress()
        DyorHQLiteKeys.store(stored, for: evm)
        XCTAssertEqual(AccountDeletion.passkeyWallet(account: unknown, stellarSession: nil), Wallet(address: stored, moveFundsOut: .stellarSend))
        XCTAssertEqual(AccountDeletion.passkeyWallet(account: account, stellarSession: nil), Wallet(address: stellar, moveFundsOut: .stellarSend))

        // The view shows that address and routes Move Funds Out by that decision, to Stellar's Send sheet.
        let deletion = Self.stellarCode(try Self.source("DyorHQ/Profile/AccountDeletion.swift"))
        let view = try XCTUnwrap(deletion.components(separatedBy: "struct DeleteAccountView: View {").last?
            .components(separatedBy: "\nstruct DeletionNoticeView: View {").first)
        XCTAssertTrue(view.contains("return AccountDeletion.passkeyWallet(account: account, stellarSession: stellarSession)"))
        let sections = try Self.body(of: "@ViewBuilder private func passkeySections(_ address: Address) -> some View {", in: deletion)
        for written in ["let wallet = passkeyWallet", "if let shown = wallet.address {\n                Text(verbatim: shown)",
                        "} else {\n                Paragraph(AccountDeletion.passkeyNoStellarAddress)",
                        "if wallet.moveFundsOut != .unavailable {\n                Button { moveFundsOut(wallet.moveFundsOut) } label: {\n                    Label(\"Move Funds Out\"",
                        "RecoveryPhraseView(onConfirmed: { exported = true }, stellarWallet: wallet.address.flatMap { StellarAccountID($0) })",
                        "Paragraph(wallet.moveFundsOut == .stellarSend ? AccountDeletion.passkeyKeepFunds : AccountDeletion.passkeyPhraseRestores)"] {
            XCTAssertTrue(sections.contains(written), written)
        }
        for monad in ["address.checksummed", "address.short", "showSend", "monadKeepFunds"] {
            XCTAssertFalse(sections.contains(monad), "never on Stellar: \(monad)")
        }
        let route = try Self.body(of: "private func moveFundsOut(_ destination: AccountDeletion.MoveFundsOut) {", in: deletion)
        XCTAssertTrue(route.contains("case .stellarSend: stellarWalletSheet = .withdraw"), route)
        XCTAssertTrue(route.contains("case .monadSend, .unavailable: break"), route)
        XCTAssertTrue(view.contains(".stellarWalletSheet($stellarWalletSheet)"))
        for monad in ["SendSheet()", "showSend"] {
            XCTAssertFalse(view.contains(monad), "never Monad's Send: \(monad)")
        }
        // The sheet Profile › Send opens, Stellar's Send.
        let profile = Self.stellarCode(try Self.source("DyorHQ/Profile/ProfileView.swift"))
        XCTAssertTrue(profile.contains(#"Button { stellarWalletSheet = .withdraw } label: { SettingsRow("Send", symbol: "paperplane", tint: .accent) }"#))
        XCTAssertTrue(try Self.source("DyorHQ/Lite/StellarProfile.swift").contains("case .withdraw: StellarSendSheet()"))

        // Its words, in every language: no Monad, no EVM, no wallet app.
        let upper = try XCTUnwrap(sections.components(separatedBy: "Text(\"What could be lost\")").first)
        var lines = try Self.writtenLines(in: upper, deletion: deletion)
        for name in ["passkeyKeepFunds", "passkeyPhraseRestores"] {
            lines += try Self.writtenLines(in: "Paragraph(AccountDeletion.\(name))", deletion: deletion)
        }
        let named = try NSRegularExpression(pattern: "(?<![A-Za-z])MON(?![A-Za-z])|Monad|EVM|0x|MetaMask|Rabby|OKX|any other wallet app")
        for line in lines {
            let values = try Self.translations(of: line.key, in: line.table)
            for language in ["en"] + Self.languages {
                let value = try XCTUnwrap(values[language], "\(line.key) [\(language)]")
                XCTAssertNil(named.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)), "\(line.key) [\(language)]: \(value)")
            }
        }
        XCTAssertTrue(lines.contains { $0.key == "This iPhone doesn't have this account's Stellar address yet, so nothing can be sent from here." }, "\(lines.map(\.key))")
        // The phrase opens the account's Stellar wallet again through Import a wallet (a new imported account with that
        // wallet), never the passkey account itself: no line says it restores the DyorHQ account.
        XCTAssertEqual(liteTr(AccountDeletion.passkeyKeepFunds), "The recovery phrase opens this account's Stellar wallet again in DyorHQ through Import a wallet. Or send what it holds to a wallet you keep.")
        XCTAssertEqual(liteTr(AccountDeletion.passkeyPhraseRestores), "The recovery phrase opens this account's Stellar wallet again in DyorHQ through Import a wallet.")
        for line in lines {
            XCTAssertFalse(line.key.contains("DyorHQ account") || line.key.contains("restores this"), line.key)
        }
    }

    /// Delete Account speaks Korean in the app's friendly tone (해요체), like the rest of the app: its field asks "…입력하세요",
    /// with DELETE in English capitals, never "…입력하십시오"; and no Korean of any key AccountDeletion.swift writes ends a
    /// sentence in the formal -ㅂ니다 or -십시오.
    func testDeleteAccountsKoreanIsInTheAppsFriendlyTone() throws {
        let placeholder = try XCTUnwrap(try Self.translations(of: "Type DELETE to confirm", in: "Localizable")["ko"])
        XCTAssertFalse(placeholder.hasSuffix("하십시오"), placeholder)
        XCTAssertTrue(placeholder.hasSuffix("하세요"), placeholder)
        XCTAssertTrue(placeholder.contains("DELETE"), "DELETE stays in English capitals: \(placeholder)")

        let deletion = Self.stellarCode(try Self.source("DyorHQ/Profile/AccountDeletion.swift"))
        let literal = try NSRegularExpression(pattern: #""((?:[^"\\]|\\.)*)""#)
        let formal = try NSRegularExpression(pattern: #"십시오|니다(?=$|[\s.!?:(])"#)
        var checked = 0
        for match in literal.matches(in: deletion, range: NSRange(deletion.startIndex..., in: deletion)) {
            guard let range = Range(match.range(at: 1), in: deletion) else { continue }
            let key = Self.catalogKey(String(deletion[range]))
            for table in ["Localizable", "StellarProfile"] {
                guard let ko = try Self.translations(of: key, in: table, required: false)["ko"] else { continue }
                checked += 1
                XCTAssertNil(formal.firstMatch(in: ko, range: NSRange(ko.startIndex..., in: ko)), "\(key) [ko]: \(ko)")
            }
        }
        XCTAssertGreaterThan(checked, 40, "the scan reads Delete Account's text")
    }

    // MARK: - Delete Account's text, read from its code

    /// One piece of text Delete Account shows: the table and key its code writes, and the key's English.
    private struct ShownLine: Hashable {
        let table: String
        let key: String
        let english: String
    }

    /// The languages the app ships besides English.
    private static let languages = ["es", "fr", "ko", "zh-Hans"]

    /// The catalogs' strings read so far, by path under app/ios (`translations`).
    private static var catalogs: [String: [String: Any]] = [:]

    /// Moments, as the catalogs write it in the five languages (the name stays "Moment(s)"), and as it would be in Korean
    /// or Chinese.
    private static let momentsWords = ["Moment", "모먼트", "时刻"]

    /// Every account's Delete Account lines in this build: each sign-in method with a social identity (its public Stellar
    /// profile reached, out of reach, or no Stellar address), an account made from a Stellar secret key and one from a
    /// Stellar recovery phrase (profile reached or out of reach), a watched address, and no account.
    private func everyAccountsLines() throws -> [(String, AccountDeletion.DeleteAccountLines)] {
        typealias Line = AccountDeletion.StellarProfileLine
        let wallet = try XCTUnwrap(Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) })))
        let stellar = try newAddress()
        var out: [(String, AccountDeletion.DeleteAccountLines)] = []
        for method in [Session.Method.apple, .google, .email, .passkey, .imported, .emailPassword, .meraPasskey] {
            let account = Session.Account(address: wallet, method: method, label: nil, stellar: stellar)
            XCTAssertTrue(AccountDeletion.hasSocialIdentity(account), "\(method)")
            for line in [Line.deleted, .unreachable] {
                out.append(("\(method), profile \(line)", AccountDeletion.deleteAccountLines(account: account, stellarProfile: line)))
            }
            let noStellar = Session.Account(address: wallet, method: method, label: nil, stellar: nil)
            out.append(("\(method), no Stellar address", AccountDeletion.deleteAccountLines(account: noStellar, stellarProfile: nil)))
        }
        let secret = try StellarSigner(seed: (0..<32).map { _ in UInt8.random(in: 0...255) }).secret
        let phrase = try XCTUnwrap(Mnemonic.phrase(entropy: (0..<32).map { _ in UInt8.random(in: 0...255) }))
        let fromSecret = try StellarImportValidator.signer(kind: .secretKey, text: secret)
        let fromPhrase = try StellarImportValidator.signer(kind: .phrase, text: phrase)
        for (kind, signer) in [("a Stellar secret key", fromSecret), ("a Stellar recovery phrase", fromPhrase)] {
            let account = Session.Account(address: StellarOnlyStore.internalID(for: signer.address), method: .imported, label: nil, stellar: signer.address)
            XCTAssertFalse(AccountDeletion.hasSocialIdentity(account), kind)
            for line in [Line.deleted, .unreachable] {
                out.append(("\(kind), profile \(line)", AccountDeletion.deleteAccountLines(account: account, stellarProfile: line)))
            }
        }
        let watched = Session.Account(address: StellarOnlyStore.internalID(for: stellar), method: .watchOnly, label: nil, stellar: stellar)
        out.append(("a watched address", AccountDeletion.deleteAccountLines(account: watched, stellarProfile: nil)))
        out.append(("no account", AccountDeletion.deleteAccountLines(account: nil, stellarProfile: nil)))
        return out
    }

    /// What `lines` shows, in order: each item, note and footer as its case in `DeleteAccountView` writes it in this build
    /// (the `#else` of each `#if STELLAR_LITE` left out).
    private func shownLines(_ lines: AccountDeletion.DeleteAccountLines, _ kind: String) throws -> [ShownLine] {
        let deletion = Self.stellarCode(try Self.source("DyorHQ/Profile/AccountDeletion.swift"))
        let view = try XCTUnwrap(deletion.components(separatedBy: "struct DeleteAccountView: View {").last?
            .components(separatedBy: "\nstruct DeletionNoticeView: View {").first)
        let names = lines.items.map { "\($0)" } + lines.notes.map { "\($0)" } + ["\(lines.footer)"]
        return try names.map { (name: String) throws -> ShownLine in
            let parts = view.components(separatedBy: "case .\(name):")
            XCTAssertEqual(parts.count, 2, "\(kind): case .\(name) is written once")
            // The case's code: up to the next case, directive or closing brace.
            var body: [Substring] = []
            for (index, line) in try XCTUnwrap(parts.dropFirst().first, name).split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if index > 0, trimmed.hasPrefix("case ") || trimmed.hasPrefix("#") || trimmed == "}" { break }
                body.append(line)
            }
            let written = try Self.writtenLines(in: body.joined(separator: "\n"), deletion: deletion)
            return try XCTUnwrap(written.first, "\(kind): case .\(name) shows no text")
        }
    }

    /// The text written in `code`, in order: a literal in `Label`, `Text`, `Paragraph` or `Toggle` (its table, else
    /// Localizable), or an `AccountDeletion` resource it shows (read from its declaration in `deletion`).
    private static func writtenLines(in code: String, deletion: String) throws -> [ShownLine] {
        let pattern = #"(?:Label|Text|Paragraph|Toggle)\((?:"((?:[^"\\]|\\.)*)"(?:, tableName: "(\w+)")?|AccountDeletion\.(\w+)\))"#
        let written = try NSRegularExpression(pattern: pattern)
        var out: [ShownLine] = []
        for match in written.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
            let group = { (index: Int) -> String? in Range(match.range(at: index), in: code).map { String(code[$0]) } }
            var key: String
            var table = group(2) ?? "Localizable"
            if let name = group(3) {
                let declaration = try NSRegularExpression(pattern: #"static var "# + name + #": LocalizedStringResource \{\s*LocalizedStringResource\("((?:[^"\\]|\\.)*)", table: "(\w+)""#)
                let found = try XCTUnwrap(declaration.firstMatch(in: deletion, range: NSRange(deletion.startIndex..., in: deletion)), "AccountDeletion.\(name)")
                key = String(deletion[try XCTUnwrap(Range(found.range(at: 1), in: deletion))])
                table = String(deletion[try XCTUnwrap(Range(found.range(at: 2), in: deletion))])
            } else {
                key = try XCTUnwrap(group(1))
            }
            key = catalogKey(key)
            let english = try translations(of: key, in: table)["en"] ?? key
            out.append(ShownLine(table: table, key: key, english: english))
        }
        return out
    }

    /// The catalog key a Swift literal names: each interpolation a %@, escaped quotes as quotes.
    private static func catalogKey(_ literal: String) -> String {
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
            key += "%@"
            rest = rest[index...]
        }
        return (key + rest).replacingOccurrences(of: #"\""#, with: "\"")
    }

    /// `key`'s text in `table` (Localizable, or a Stellar table), by language: English (its own value, else the key) and
    /// each translation. Fails when the key isn't in the table, unless not `required` (then empty).
    private static func translations(of key: String, in table: String, required: Bool = true) throws -> [String: String] {
        let path = table == "Localizable" ? "DyorHQ/Resources/Localizable.xcstrings" : "Internal/Resources/\(table).xcstrings"
        let strings: [String: Any]
        if let read = catalogs[path] {
            strings = read
        } else {
            let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: ios.appendingPathComponent(path))) as? [String: Any])
            strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
            catalogs[path] = strings
        }
        guard let entry = strings[key] as? [String: Any] else {
            if required { XCTFail("\(key): not in \(table)") }
            return [:]
        }
        var out = ["en": key]
        for (language, localization) in entry["localizations"] as? [String: Any] ?? [:] {
            if let value = ((localization as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String { out[language] = value }
        }
        return out
    }

    // MARK: - Account deletion's helpers

    /// An account made from `signer`'s Stellar key, as Import a wallet makes it (`StellarOnlyStore.keep`): Delete Account
    /// lists only the four things its deletion does, never DyorHQ's social backend, the Monad blockchain or a signature,
    /// and says that what the Monad version of DyorHQ holds isn't part of the account and isn't affected.
    private func assertStellarKeyAccountLines(_ signer: StellarSigner, file: StaticString = #filePath, line: UInt = #line) throws {
        typealias Lines = AccountDeletion.DeleteAccountLines
        let account = Session.Account(address: StellarOnlyStore.internalID(for: signer.address), method: .imported, label: nil, stellar: signer.address)
        XCTAssertTrue(account.canSign, file: file, line: line)
        XCTAssertTrue(StellarOnlyStore.isStellarOnly(account), file: file, line: line)
        XCTAssertFalse(AccountDeletion.hasSocialIdentity(account), file: file, line: line)

        let lines = AccountDeletion.deleteAccountLines(account: account, stellarProfile: .deleted)
        XCTAssertEqual(lines, Lines(items: [.stellarProfile, .keysOnThisIPhone, .savedSession, .signIn], notes: [.stellarStays, .monadVersionUnaffected],
                                    footer: .stellarProfileThenThisIPhone), file: file, line: line)
        let social: Set<Lines.Item> = [.socialProfile, .alerts, .notifications, .privyAccount, .privyEmailAccount, .passkeyRemoved, .thisDevice]
        for stellarProfile in [AccountDeletion.StellarProfileLine.deleted, .unreachable] {
            let said = AccountDeletion.deleteAccountLines(account: account, stellarProfile: stellarProfile)
            XCTAssertTrue(social.isDisjoint(with: said.items), "\(stellarProfile): nothing of the social backend", file: file, line: line)
            XCTAssertFalse(said.notes.contains(.monadStays), "\(stellarProfile): nothing on Monad", file: file, line: line)
            XCTAssertTrue(said.notes.contains(.stellarStays), "\(stellarProfile)", file: file, line: line)
            XCTAssertTrue(said.notes.contains(.monadVersionUnaffected), "\(stellarProfile): the Monad version's posts aren't this account's",
                          file: file, line: line)
            XCTAssertFalse([.walletSignature, .passkeyPrompt, .watchedAddress].contains(said.footer), "\(stellarProfile): no signature", file: file, line: line)
        }
        XCTAssertEqual(liteTr(AccountDeletion.stellarNetworkStays),
                       "Transactions you made and coins you launched stay on the Stellar network — nothing can remove them — and images you published for those coins stay online because the coins point to them.",
                       file: file, line: line)
        XCTAssertEqual(liteTr(AccountDeletion.monadVersionUnaffected), "Anything from the Monad version of DyorHQ isn't part of this account and isn't affected.",
                       file: file, line: line)
        XCTAssertEqual(liteTr(AccountDeletion.stellarKeyDeletionProfileFirst),
                       "Your public Stellar profile is deleted first, then everything on this iPhone, and you're signed out. This cannot be undone.",
                       file: file, line: line)
        try assertDeleteAccountShowsItsLines(file: file, line: line)
    }

    /// Delete Account shows what `AccountDeletion.deleteAccountLines` decides for the account and nothing else: every line,
    /// paragraph and footer under a case of its own, each written once, so no account is told the social backend's list or
    /// the wallet's signature unless its lines hold them.
    private func assertDeleteAccountShowsItsLines(file: StaticString = #filePath, line: UInt = #line) throws {
        let deletion = Self.stellarCode(try Self.source("DyorHQ/Profile/AccountDeletion.swift"))
        let view = try XCTUnwrap(deletion.components(separatedBy: "struct DeleteAccountView: View {").last?
            .components(separatedBy: "\nstruct DeletionNoticeView: View {").first, file: file, line: line)
        XCTAssertTrue(view.contains("return AccountDeletion.deleteAccountLines(account: session.account, stellarProfile: stellarProfileLine)"), file: file, line: line)
        for shown in ["let lines = self.lines", "ForEach(lines.items, id: \\.self) { item in\n                        switch item {",
                      "ForEach(lines.notes, id: \\.self) { note in\n                            switch note {", "switch lines.footer {"] {
            XCTAssertTrue(view.contains(shown), shown, file: file, line: line)
        }
        let cases = ["case .socialProfile: Label(\"Your DyorHQ profile, posts, comments, follows and reactions\", systemImage: \"person.2\")",
                     "case .alerts: Label(\"Alerts, watchlists and referral codes\", systemImage: \"bell.badge\")",
                     "case .notifications: Label(\"Notification history and this device's push registration\", systemImage: \"iphone\")",
                     "case .privyAccount: Label(\"Your \\(method.title) sign-in account at Privy, including its embedded wallet\", systemImage: \"key\")",
                     "case .privyEmailAccount: Label(\"The Privy account that verified your email, unless it's also another way into DyorHQ\", systemImage: \"key\")",
                     "case .passkeyRemoved: Label(\"Your passkey: DyorHQ asks your passkey app to remove it\", systemImage: \"person.badge.key\")",
                     "case .thisDevice: Label(\"Every key, session and cache stored on this device\", systemImage: \"trash\")",
                     "case .monadStays: Paragraph(\"Transactions, tokens and Moments you created stay on the Monad blockchain",
                     "case .walletSignature: Paragraph(\"The server asks your wallet for one signature to prove it is you, then deletes everything. This cannot be undone.\")",
                     "case .watchedAddress: Paragraph(\"Removes everything about this watched address from this device.\")",
                     "case .passkeyPrompt: Paragraph(\"\\(BiometricGate.promptName) confirms it's your passkey",
                     "case .stellarProfileUnreachable: Paragraph(AccountDeletion.stellarProfileUnreachable)",
                     "case .stellarStays: Paragraph(AccountDeletion.stellarNetworkStays)",
                     "case .monadVersionUnaffected: Paragraph(AccountDeletion.monadVersionUnaffected)",
                     "case .stellarProfileThenThisIPhone: Paragraph(AccountDeletion.stellarKeyDeletionProfileFirst)",
                     "case .thisIPhone: Paragraph(AccountDeletion.stellarKeyDeletionThisIPhone)"]
        for shown in cases {
            XCTAssertTrue(view.contains(shown), shown, file: file, line: line)
        }
        for written in ["Your DyorHQ profile, posts, comments, follows and reactions", "Alerts, watchlists and referral codes",
                        "Notification history and this device's push registration", "Every key, session and cache stored on this device",
                        "stay on the Monad blockchain", "The server asks your wallet for one signature", "Removes everything about this watched address",
                        "Your public Stellar profile: its handle and photo"] {
            XCTAssertEqual(view.components(separatedBy: written).count - 1, 1, "\(written): only under its case", file: file, line: line)
        }
        for (item, key) in [("stellarProfile", "Your public Stellar profile: its handle and photo, and the reports and blocks you made"),
                            ("keysOnThisIPhone", "Every key stored on this iPhone, your Stellar key included"),
                            ("savedSession", "Your saved session, and the balances, settings and caches kept on this iPhone"),
                            ("signIn", "Your sign-in on this iPhone: you're signed out")] {
            let shown = try XCTUnwrap(view.components(separatedBy: "case .\(item):\n").dropFirst().first, item, file: file, line: line)
            XCTAssertTrue(shown.hasPrefix("                            Label {\n                                Text(\"\(key)\", tableName: \"StellarProfile\", comment: \""),
                          item, file: file, line: line)
        }
    }

    /// An account made from `signer`'s Stellar key as Import a wallet makes it (`Session.importStellar`), set up on this
    /// iPhone with its public profile on DyorHQ's Stellar service, then deleted: no social step, the Stellar profile
    /// deleted, and this iPhone signed out with nothing kept for it.
    private func assertStellarKeyAccountDeletion(_ signer: StellarSigner, file: StaticString = #filePath, line: UInt = #line) async throws {
        try requireKeychain()
        let (lite, social, _) = deletionServers()
        let env = deletionEnvironment(social: social)
        let imported = await env.session.importStellar(signer)
        XCTAssertTrue(imported, "kept in the Keychain", file: file, line: line)
        let account = try XCTUnwrap(env.session.account, file: file, line: line)
        forgetAfterwards(account)
        XCTAssertEqual(account.method, .imported, file: file, line: line)
        XCTAssertEqual(account.stellar, signer.address, file: file, line: line)
        XCTAssertTrue(StellarOnlyStore.isStellarOnly(account), "its id is made from its Stellar address", file: file, line: line)
        XCTAssertNil(env.session.wallet, "no wallet that could sign the social sign-in", file: file, line: line)
        XCTAssertFalse(AccountDeletion.hasSocialIdentity(account), file: file, line: line)
        try await keepStellarSession(for: account, on: lite)

        try await AccountDeletion.run(session: env.session, social: env.social, env: env)

        XCTAssertEqual(social.requests, [], "the social step: no sign-in, and nothing deleted there", file: file, line: line)
        XCTAssertNil(env.social.error, file: file, line: line)
        XCTAssertTrue(lite.requests.contains("DELETE /v1/profile"), "the public Stellar profile, deleted", file: file, line: line)
        assertErased(env, account: account, file: file, line: line)
    }

    /// A Privy account (`method`): its id is Privy's embedded wallet, the session's signer, so it has a social identity
    /// with or without a Stellar address; and the deletion goes by that (`assertTheDeletionGoesByTheSocialIdentity`).
    private func assertPrivyAccountHasTheSocialStep(_ method: Session.Method, file: StaticString = #filePath, line: UInt = #line) throws {
        let wallet = try XCTUnwrap(Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) })), file: file, line: line)
        for stellar in [nil, try newAddress()] {
            let account = Session.Account(address: wallet, method: method, label: nil, stellar: stellar)
            XCTAssertTrue(AccountDeletion.hasSocialIdentity(account), "\(method), Stellar address: \(stellar ?? "none")", file: file, line: line)
            XCTAssertFalse(StellarOnlyStore.isStellarOnly(account), file: file, line: line)
        }
        let session = Self.stellarCode(try Self.source("DyorHQ/Wallet/Session.swift"))
        let adopt = try Self.body(of: "private func adopt(_ user: any PrivyUser) async throws {", in: session)
        XCTAssertTrue(adopt.contains("wallet = PrivyWallet(address: address, provider: embedded.provider)"), "the embedded wallet signs", file: file, line: line)
        XCTAssertTrue(adopt.contains("state = signedIn(address, method, label)"), "its id is that wallet", file: file, line: line)
        let identity = try Self.body(of: "private func signInIdentity(of user: any PrivyUser) -> (Method, String?) {", in: session)
        XCTAssertTrue(identity.contains("candidates.append((.\(method.rawValue),"), "a Privy sign-in with \(method)", file: file, line: line)
        try assertTheDeletionGoesByTheSocialIdentity(file: file, line: line)
    }

    /// `AccountDeletion.run` signs in to DyorHQ's social backend, and deletes there, only for an account with a social
    /// identity: the sign-in under the first `if socialStep`, the deletes under the second.
    private func assertTheDeletionGoesByTheSocialIdentity(file: StaticString = #filePath, line: UInt = #line) throws {
        let deletion = Self.stellarCode(try Self.source("DyorHQ/Profile/AccountDeletion.swift"))
        let run = try Self.body(of: "static func run(session: Session, social: SocialSession, env: AppEnvironment) async throws {", in: deletion)
        XCTAssertTrue(run.contains("let socialStep = hasSocialIdentity(account)"), file: file, line: line)
        let parts = run.components(separatedBy: "if socialStep {")
        XCTAssertEqual(parts.count, 3, "the sign-in, then the deletes there", file: file, line: line)
        guard parts.count == 3 else { return }
        XCTAssertFalse(parts[0].contains("social.signIn"), file: file, line: line)
        XCTAssertTrue(parts[1].contains("if !social.isSignedIn { await social.signIn(session: session) }"), file: file, line: line)
        XCTAssertTrue(parts[1].contains("privyToken = try await session.privyAccessToken(fresh: true)"), file: file, line: line)
        for delete in ["notice = try await deleteEmailSignIn(social: social)", "try await deleteServerRows(wallet: wallet, social: social)",
                       "invoke(function: \"delete-account\", bearer: privyToken)", "social.signOut()"] {
            XCTAssertTrue(parts[2].contains(delete), delete, file: file, line: line)
            XCTAssertFalse(parts[0].contains(delete) || parts[1].contains(delete), delete, file: file, line: line)
        }
    }

    /// The social step as a deletion ran it: signed in with the account's wallet before anything was deleted, then, after
    /// the public Stellar profile, the email sign-in at Privy (an Email & Password account's), the profile picture and the
    /// rows deleted on that backend.
    private func assertSocialStep(_ social: SocialServer, journal: RequestJournal, emailSignIn: Bool,
                                  file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(social.requests.filter { $0 == "POST /functions/v1/wallet-auth" }.count, 2, "the sign-in: a nonce, then the signed message",
                       file: file, line: line)
        let deletes = (emailSignIn ? ["POST /functions/v1/delete-account"] : [])
            + ["DELETE /storage/v1/object/avatars", "DELETE /rest/v1/email_accounts", "DELETE /rest/v1/profiles"]
        if !emailSignIn {
            XCTAssertFalse(social.requests.contains("POST /functions/v1/delete-account"), "no Privy account to delete", file: file, line: line)
        }
        let lines = journal.entries
        let profile = try XCTUnwrap(lines.firstIndex(of: "lite DELETE /v1/profile"), "the public Stellar profile, deleted: \(lines)", file: file, line: line)
        let signedIn = try XCTUnwrap(lines.lastIndex(of: "social POST /functions/v1/wallet-auth"), file: file, line: line)
        XCTAssertLessThan(signedIn, profile, "signed in before anything is deleted", file: file, line: line)
        for delete in deletes {
            let at = try XCTUnwrap(lines.firstIndex(of: "social \(delete)"), "\(delete): \(lines)", file: file, line: line)
            XCTAssertLessThan(profile, at, "\(delete): after the Stellar profile", file: file, line: line)
        }
    }

    /// What every finished deletion leaves: this iPhone signed out, with nothing kept for the account (its saved session,
    /// its keys, its Stellar session and notes), and what is left to do (`notice`, `Session.deletionNotice`) on the screen
    /// it ends on; with nothing left to say, the start screen shows (onboarding's Landing).
    private func assertErased(_ env: AppEnvironment, account: Session.Account, notice: String? = nil,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(env.session.state, .signedOut, file: file, line: line)
        XCTAssertEqual(env.session.deletionNotice, notice, notice == nil ? "nothing left to say: the start screen" : "what is left to do",
                       file: file, line: line)
        XCTAssertNil(env.session.passkeyDeletion, file: file, line: line)
        XCTAssertNil(env.session.wallet, file: file, line: line)
        XCTAssertNil(StellarOnlyStore.load(), "the saved session", file: file, line: line)
        XCTAssertNil(WatchOnlyStore.load(), file: file, line: line)
        XCTAssertNil(ImportedWalletStore.loadAccount(), "the Monad key", file: file, line: line)
        XCTAssertNil(StellarLiveSession.session(owner: account.address), "the Stellar session, signed out", file: file, line: line)
        XCTAssertNil(DyorHQLiteKeys.stellarAddress(for: account.address), "the notes", file: file, line: line)
        if let stellar = account.stellar {
            XCTAssertFalse(StellarKeychain.hasSeed(account: stellar, network: DyorHQLiteKeys.network), "the Stellar key", file: file, line: line)
            XCTAssertFalse(UserDefaults.standard.bool(forKey: LiteSession.activatedKey(stellar)), file: file, line: line)
        }
    }

    /// DyorHQ's Stellar service and its social backend for one deletion, each on a host of its own, with the journal of
    /// every request to either in the order it came; stopped when the test ends.
    private func deletionServers() -> (lite: IdentityServer, social: SocialServer, journal: RequestJournal) {
        let journal = RequestJournal()
        let lite = IdentityServer(journal: journal)
        let social = SocialServer(journal: journal)
        addTeardownBlock {
            lite.stop()
            social.stop()
        }
        return (lite, social, journal)
    }

    /// The app's objects as a launch makes them (`AppEnvironment`), with DyorHQ's social backend at `social` and neither
    /// Privy nor passkeys in this build. Its chain is a local fork nothing answers, so what it keeps stays in memory. The
    /// erase a deletion ends with wipes the app's preferences: those the app had when the test began come back when it
    /// ends, so the tests after it find the app as it launched.
    private func deletionEnvironment(social: SocialServer) -> AppEnvironment {
        if let domain = Bundle.main.bundleIdentifier,
           let kept = try? PropertyListSerialization.data(fromPropertyList: UserDefaults.standard.persistentDomain(forName: domain) ?? [:],
                                                          format: .binary, options: 0) {
            addTeardownBlock {
                guard let preferences = try? PropertyListSerialization.propertyList(from: kept, format: nil) as? [String: Any] else { return }
                UserDefaults.standard.setPersistentDomain(preferences, forName: domain)
            }
        }
        let current = AppConfig.current
        return AppEnvironment(config: AppConfig(privyAppID: "", privyClientID: "", rpcURLs: [URL(string: "http://127.0.0.1:9")!],
                                                enableSocialLogins: false, enablePasskeys: false, perplBuilderID: current.perplBuilderID,
                                                launchpad: current.launchpad, moments: current.moments, supabaseURL: social.url,
                                                supabaseKey: "", walletExportURL: nil, auroraFeeRecipient: nil))
    }

    /// The account's Stellar session, kept as the app keeps it (`StellarLiveSession`): set up on this iPhone, its key the
    /// one its sign-in kept in the Keychain, and signed in at launch on `lite`.
    private func keepStellarSession(for account: Session.Account, on lite: IdentityServer) async throws {
        let stellar = try XCTUnwrap(account.stellar)
        UserDefaults.standard.set(true, forKey: LiteSession.activatedKey(stellar))
        XCTAssertTrue(StellarKeychain.hasSeed(account: stellar, network: DyorHQLiteKeys.network), "the sign-in kept its Stellar key")
        let keys = GatedSeedKeyProvider(address: stellar, methodLabel: account.method.title, network: DyorHQLiteKeys.network,
                                        ownerCheck: StellarOwnerCheck(canAuthenticate: { true }, authenticate: { _ in true }))
        let session = LiteSession(env: lite.env, stellarAddress: stellar, keys: keys)
        await session.resumeAtLaunch()
        XCTAssertNotNil(session.profiles, "set up on this iPhone: its profile is reached")
        XCTAssertTrue(StellarSessions.isSetUp(account))
        StellarLiveSession.hold(session, owner: account.address)
    }

    /// Whatever the account's sign-in kept on this iPhone, gone when the test ends, however it ends.
    private func forgetAfterwards(_ account: Session.Account) {
        let (address, stellar) = (account.address, account.stellar)
        addTeardownBlock { @MainActor in
            StellarLiveSession.hold(nil, owner: nil)
            StellarOnlyStore.clear()
            WatchOnlyStore.clear()
            ImportedWalletStore.clear()
            LocalWalletMeta.clear()
            LiteKeyBootstrap.forget(evm: address)
            guard let stellar else { return }
            StellarKeychain.erase(account: stellar)
            for key in [LiteSession.activatedKey(stellar), LiteSession.signedOutKey(stellar), ProfileStore.savedKey(stellar)] {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    /// Skips a test that keeps keys when this test host has no Keychain (built without signing).
    private func requireKeychain() throws {
        let probe = "StellarPublicProfileTests.\(UUID().uuidString)"
        do {
            try StellarKeychain.saveAccount(probe, owner: probe)
            StellarKeychain.eraseAccount(owner: probe)
        } catch let error as NSError where error.domain == NSOSStatusErrorDomain && error.code == Int(errSecMissingEntitlement) {
            throw XCTSkip("This test host has no Keychain (built without signing): run it with a signed host.")
        }
    }

    // MARK: - The text

    /// Every new key of the StellarProfile table: its comment, and es, fr, ko and zh-Hans translations with the English's
    /// placeholders.
    func testTheProfileTextIsInAllFiveLanguages() throws {
        let keys = ["Edit", "Edit Profile", "Handle", "Remove Photo", "Photo removed.", "Profile saved.", "Checking availability…",
                    "This handle is available.", "Your handle and photo are public: people see them beside your launches and trades on DyorHQ.",
                    "Profiles aren't available on DyorHQ yet, so your handle and photo can't be saved for now. Your short Stellar address shows in their place.",
                    "DyorHQ has hidden your profile from other people. You still see it here.", "You can change your handle again after %@.",
                    "Report", "Block", "Unblock", "Report or block this account", "Report Profile", "Why are you reporting this profile?",
                    "Spam or scam", "Pretending to be someone else", "Offensive or abusive", "Something else", "Add a note (optional)",
                    "Send Report", "Thanks. DyorHQ will review this profile.", "Blocked. You won't see this account's handle or photo.",
                    "Unblocked.", "Your public Stellar profile: its handle and photo, and the reports and blocks you made",
                    "Nothing was deleted: your Stellar profile couldn't be deleted because there's no connection. Check your network, then try again.",
                    "Nothing was deleted: DyorHQ couldn't delete your Stellar profile just now. Wait a few minutes, then try again.",
                    "You can change your handle once a day.", "Clear your handle?", "Clear Handle",
                    "Your short Stellar address will show in its place, and you can't set a handle again for a day.",
                    "Blocked Accounts", "No Blocked Accounts",
                    "When you block an account from its menu, its handle and photo stay hidden from you, and it shows here so you can unblock it.",
                    "You don't see these accounts' handles or photos anywhere in DyorHQ. Unblock an account to see them again.",
                    "Profiles aren't available on DyorHQ right now, so these blocks can't change. Try again later.", "Profile, %@",
                    "This iPhone can't reach your public Stellar profile (its handle and photo), so it isn't deleted with your account. DyorHQ support can remove it: contact %@.",
                    "DyorHQ couldn't remove your public Stellar profile. Contact support at %@ to have it removed.",
                    "Your handle and photo can be changed once Stellar is set up for your account on this iPhone. If you signed out of Stellar here, sign in again first.",
                    // Delete Account, for an account made from a Stellar key.
                    "Every key stored on this iPhone, your Stellar key included",
                    "Your saved session, and the balances, settings and caches kept on this iPhone",
                    "Your sign-in on this iPhone: you're signed out",
                    "Transactions you made and coins you launched stay on the Stellar network — nothing can remove them — and images you published for those coins stay online because the coins point to them.",
                    "Anything from the Monad version of DyorHQ isn't part of this account and isn't affected.",
                    "Your public Stellar profile is deleted first, then everything on this iPhone, and you're signed out. This cannot be undone.",
                    "Everything on this iPhone is deleted, and you're signed out. This cannot be undone.",
                    // Delete Account, What could be lost, for a DyorHQ passkey account.
                    "XLM and tokens in your Stellar wallet", "Your Earn positions", "Funds the same passkey holds on other networks",
                    "All of it stays where it is, but without the passkey or the recovery phrase nothing can move it.",
                    // Delete Account, its address and the words under its two buttons, for a DyorHQ passkey account.
                    "This iPhone doesn't have this account's Stellar address yet, so nothing can be sent from here.",
                    "The recovery phrase opens this account's Stellar wallet again in DyorHQ through Import a wallet. Or send what it holds to a wallet you keep.",
                    "The recovery phrase opens this account's Stellar wallet again in DyorHQ through Import a wallet."]
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: Self.ios.appendingPathComponent("Internal/Resources/StellarProfile.xcstrings"))) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        for key in keys {
            let entry = try XCTUnwrap(strings[key] as? [String: Any], key)
            XCTAssertFalse((entry["comment"] as? String ?? "").isEmpty, "\(key): a translator's comment")
            let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any], key)
            for language in ["es", "fr", "ko", "zh-Hans"] {
                let unit = (localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any]
                let value = unit?["value"] as? String ?? ""
                XCTAssertEqual(unit?["state"] as? String, "translated", "\(key) [\(language)]")
                XCTAssertFalse(value.isEmpty, "\(key) [\(language)]")
                XCTAssertEqual(value.components(separatedBy: "%@").count, key.components(separatedBy: "%@").count, "\(key) [\(language)]: placeholders")
                for name in ["DyorHQ", "Stellar"] where key.contains(name) {
                    XCTAssertTrue(value.contains(name), "\(key) [\(language)]: \(name) is never translated")
                }
            }
        }
        // The English as the screens show it.
        XCTAssertEqual(liteTr(StellarModeration.block.done), "Blocked. You won't see this account's handle or photo.")
        XCTAssertEqual(AccountDeletion.StellarProfileNotDeleted.busy.localizedDescription,
                       "Nothing was deleted: DyorHQ couldn't delete your Stellar profile just now. Wait a few minutes, then try again.")
        XCTAssertEqual(liteTr(StellarBlockedAccountsView.title), "Blocked Accounts")
        XCTAssertEqual(liteTr(AccountDeletion.stellarProfileNotRemoved), Self.profileNotRemoved)
        XCTAssertEqual(liteTr(AccountDeletion.stellarNetworkStays),
                       "Transactions you made and coins you launched stay on the Stellar network — nothing can remove them — and images you published for those coins stay online because the coins point to them.")
        XCTAssertEqual(liteTr(AccountDeletion.stellarKeyDeletionProfileFirst),
                       "Your public Stellar profile is deleted first, then everything on this iPhone, and you're signed out. This cannot be undone.")
        XCTAssertEqual(liteTr(AccountDeletion.stellarKeyDeletionThisIPhone), "Everything on this iPhone is deleted, and you're signed out. This cannot be undone.")
        XCTAssertEqual(liteTr(AccountDeletion.monadVersionUnaffected), "Anything from the Monad version of DyorHQ isn't part of this account and isn't affected.")
    }

    // MARK: - Sources

    /// app/ios in this checkout.
    private static var ios: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() } // StellarPublicProfileTests.swift → Tests → Internal → ios
        return url
    }

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The body of the declaration that starts with `declaration` in `text`, up to its closing brace at the type's
    /// indentation.
    private static func body(of declaration: String, in text: String) throws -> String {
        try XCTUnwrap(text.components(separatedBy: declaration).dropFirst().last?.components(separatedBy: "\n    }\n").first, declaration)
    }

    /// `text` as the Stellar build compiles it: the `#else` part of each `#if STELLAR_LITE` block left out; any other
    /// condition's blocks kept whole.
    static func stellarCode(_ text: String) -> String {
        var open: [(lite: Bool, inElse: Bool)] = []
        var kept: [String] = []
        for line in text.components(separatedBy: "\n") {
            let directive = line.trimmingCharacters(in: .whitespaces)
            if directive.hasPrefix("#if ") {
                open.append((directive == "#if STELLAR_LITE", false))
            } else if directive == "#else" || directive.hasPrefix("#elseif") {
                if !open.isEmpty { open[open.count - 1].inElse = true }
            } else if directive == "#endif" {
                _ = open.popLast()
            } else if !open.contains(where: { $0.lite && $0.inElse }) {
                kept.append(line)
            }
        }
        return kept.joined(separator: "\n")
    }
}

/// A passkey provider's signal that only counts the reports it is given.
@MainActor
private final class NoSignal: PasskeySignaling {
    private(set) var reports = 0

    func reportUnknown(relyingParty: String, credentialID: Data) async -> PasskeySignalOutcome {
        reports += 1
        return .reported
    }
}

/// `XCTUnwrap` for a value an `await` gave.
private func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    try XCTUnwrap(value, file: file, line: line)
}

/// A Lite server for one public-profile test, on a host of its own under `.stellar-identity.test`: the config, the fees,
/// the sign-in and the account, then the profile routes: the account's own profile (read, saved, deleted), other
/// accounts' public profiles, a handle's availability, blocks and reports. `profilesMissing` answers every profile route
/// 404 `no_route`, as a server deployed before profiles does.
final class IdentityServer: @unchecked Sendable {
    struct State {
        var address: String?
        var issued = 0
        var seen: [String] = []
        var profilesMissing = false
        var handle: String?
        var avatarUrl: String?
        var hidden = false
        var changeableAt: String?
        /// The account's profile deletion refused with this status and code (`connectionLost`: no answer at all).
        var deleteRefusal: (status: Int, code: String)?
        var publicProfiles: [String: [String: Any]] = [:]
        /// A handle's answer: (available, reason); any other handle is available.
        var availability: [String: (Bool, String?)] = [:]
        var availabilityAsked: [String] = []
        var saveRefusal: (status: Int, code: String, detail: [String: String])?
        var savedHandles: [String] = []
        var blocked: [String] = []
        var reports: [String] = []
    }

    /// A status no server sends: `IdentityStub` answers it as a lost connection (`URLError.notConnectedToInternet`).
    static let connectionLost = 0

    let host = "lite-\(UUID().uuidString.lowercased()).stellar-identity.test"
    private let lock = NSLock()
    private var state = State()

    /// Where every request is noted too, as "lite METHOD /path", when the test shares one with its other servers.
    private let journal: RequestJournal?

    init(journal: RequestJournal? = nil) {
        self.journal = journal
        IdentityStub.serve(host: host) { [self] request in answer(request) }
    }

    var env: LiteEnvironment { LiteEnvironment(apiURL: URL(string: "https://\(host)/lite")!, pinned: .testnet, buildNumber: 1000) }

    func configure(_ change: (inout State) -> Void) { lock.withLock { change(&state) } }

    /// "METHOD /path" of every request, in order.
    var requests: [String] { lock.withLock { state.seen } }
    var availabilityAsked: [String] { lock.withLock { state.availabilityAsked } }
    var savedHandles: [String] { lock.withLock { state.savedHandles } }
    var reports: [String] { lock.withLock { state.reports } }

    func stop() { IdentityStub.serve(host: host, nil) }

    private func answer(_ request: IdentityStub.Request) -> (status: Int, body: Data) {
        journal?.add("lite \(request.method) \(request.path)")
        return lock.withLock {
            state.seen.append("\(request.method) \(request.path)")
            return route(request)
        }
    }

    private func route(_ request: IdentityStub.Request) -> (status: Int, body: Data) {
        let parts = request.path.split(separator: "/").map(String.init) // ["v1", "profile"]
        let profileRoute = ["profile", "profiles", "handle", "blocks", "reports"].contains(parts.dropFirst().first ?? "")
        if profileRoute, state.profilesMissing {
            return Self.error(404, "no_route", "No route for \(request.method) /lite\(request.path)")
        }
        switch (request.method, request.path) {
        case ("GET", "/v1/config"): return (200, Self.config)
        case ("GET", "/v1/fees"): return (200, Self.fees)
        case ("POST", "/v1/auth/challenge"):
            let address = request.json["address"] as? String ?? ""
            state.address = address
            let nonce = "identity-nonce-0123456789"
            let message = ["DyorHQ Lite sign-in", "Network: testnet", "Address: \(address)", "Nonce: \(nonce)",
                           "Issued: 2026-11-22T09:41:00.000Z"].joined(separator: "\n")
            return (200, Self.json(["nonce": nonce, "message": message, "expiresAt": Self.time(300)]))
        case ("POST", "/v1/auth/verify"):
            state.issued += 1
            return (200, Self.json(["token": "jwt\(state.issued)", "expiresAt": Self.time(3600), "refreshToken": "lrt_\(state.issued)",
                                    "refreshExpiresAt": Self.time(30 * 86_400), "tester": ["address": "G", "label": NSNull()]]))
        case ("POST", "/v1/auth/signout"): return (200, Data("{}".utf8))
        case ("GET", "/v1/account"): return (200, Self.account(address: state.address ?? "G"))
        case ("GET", "/v1/profile"): return (200, ownProfile())
        case ("POST", "/v1/profile"):
            if let refusal = state.saveRefusal { return Self.error(refusal.status, refusal.code, "Refused.", detail: refusal.detail) }
            let body = request.json
            if body.keys.contains("handle") {
                state.handle = body["handle"] as? String
                if let handle = state.handle { state.savedHandles.append(handle) }
            }
            if body.keys.contains("avatarUrl") { state.avatarUrl = body["avatarUrl"] as? String }
            return (200, ownProfile())
        case ("DELETE", "/v1/profile"):
            if let refusal = state.deleteRefusal { return Self.error(refusal.status, refusal.code, "Refused.") }
            state.handle = nil
            state.avatarUrl = nil
            state.blocked = []
            return (204, Data())
        case ("GET", "/v1/profiles"):
            let asked = (request.query["addresses"] ?? "").split(separator: ",").map(String.init)
            let found = asked.compactMap { state.publicProfiles[$0] }.filter { !state.blocked.contains($0["address"] as? String ?? "") }
            return (200, Self.json(["profiles": found]))
        case ("GET", "/v1/blocks"): return (200, Self.json(["blocked": state.blocked]))
        case ("POST", "/v1/blocks"):
            if let address = request.json["address"] as? String { state.blocked.append(address) }
            return (204, Data())
        case ("POST", "/v1/reports"):
            state.reports.append("\(request.json["address"] as? String ?? "") \(request.json["reason"] as? String ?? "")")
            return (204, Data())
        default:
            if request.method == "GET", parts.count == 4, parts[1] == "handle", parts[3] == "available" {
                let handle = parts[2]
                state.availabilityAsked.append(handle)
                let (available, reason) = state.availability[handle] ?? (true, nil)
                var body: [String: Any] = ["available": available]
                if let reason { body["reason"] = reason }
                return (200, Self.json(body))
            }
            if request.method == "DELETE", parts.count == 3, parts[1] == "blocks" {
                state.blocked.removeAll { $0 == parts[2] }
                return (204, Data())
            }
            return Self.error(404, "not_found", "No such route.")
        }
    }

    private func ownProfile() -> Data {
        Self.json(["address": state.address ?? "G", "handle": state.handle ?? NSNull(), "avatarUrl": state.avatarUrl ?? NSNull(),
                   "hidden": state.hidden, "handleChangeableAt": state.changeableAt ?? NSNull()])
    }

    private static func error(_ status: Int, _ code: String, _ message: String, detail: [String: String]? = nil) -> (status: Int, body: Data) {
        var error: [String: Any] = ["code": code, "message": message]
        if let detail { error["detail"] = detail }
        return (status, json(["error": error]))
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

    private static func account(address: String) -> Data {
        Data("""
        {"address":"\(address)","exists":true,"network":"testnet","activation":"friendbot","sponsor":"G","reserves":null,"view":"owner",
         "balances":[{"asset":"XLM","code":"XLM","name":"Stellar Lumens","contract":"CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC","classic":"native","decimals":7,"balance":"100000000000","enabled":true},
                     {"asset":"USDC","code":"USDC","name":"USD Coin","contract":"CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA","classic":"USDC:G","decimals":7,"balance":"0","enabled":true}],
         "xlm":{"balance":"100000000000","minBalance":"15000000","sellingLiabilities":"0","spendable":"99985000000","baseReserve":"5000000",
                "reserves":{"base":2,"subentries":1,"sponsoring":0,"sponsored":0}}}
        """.utf8)
    }

    private static func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private static func time(_ seconds: TimeInterval) -> String {
        ISO8601DateFormatter().string(from: Date().addingTimeInterval(seconds))
    }
}

/// Every request to a test's servers, in the order they came, when they share it (`IdentityServer`, `SocialServer`):
/// which of two services was asked first.
final class RequestJournal: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) { lock.withLock { lines.append(line) } }

    var entries: [String] { lock.withLock { lines } }
}

/// DyorHQ's social backend for one deletion test, on a host of its own under `.stellar-identity.test`: wallet-auth's
/// sign-in (a nonce, then a session for the wallet that signed), the profile picture's folder (one picture in it), the
/// rows' deletes and delete-account. Anything else (the profile row's upsert and read, the app session's row) is
/// answered with nothing. Every request is kept, in order, and noted as "social METHOD /path" in the journal the test
/// shares with its Stellar server.
final class SocialServer: @unchecked Sendable {
    let host = "social-\(UUID().uuidString.lowercased()).stellar-identity.test"
    private let lock = NSLock()
    private var seen: [String] = []
    private var methods: [String?] = []
    private let journal: RequestJournal?

    init(journal: RequestJournal? = nil) {
        self.journal = journal
        IdentityStub.serve(host: host) { [self] request in answer(request) }
    }

    /// The backend's base URL (`AppConfig.supabaseURL`).
    var url: URL { URL(string: "https://\(host)")! }

    /// "METHOD /path" of every request, in order.
    var requests: [String] { lock.withLock { seen } }

    /// The `method` each delete-account call named, in order: "email-password" for an Email & Password account's email
    /// sign-in, nil for a Privy account.
    var deleteAccountMethods: [String?] { lock.withLock { methods } }

    func stop() { IdentityStub.serve(host: host, nil) }

    private func answer(_ request: IdentityStub.Request) -> (status: Int, body: Data) {
        let line = "\(request.method) \(request.path)"
        journal?.add("social \(line)")
        lock.withLock { seen.append(line) }
        switch (request.method, request.path) {
        case ("POST", "/functions/v1/wallet-auth"):
            let body = request.json
            if body["action"] as? String == "nonce" { return (200, Self.json(["nonce": String(repeating: "5a", count: 32)])) }
            let wallet = (body["address"] as? String ?? "").lowercased()
            return (200, Self.json(["access_token": "social-session", "expires_in": 3600, "wallet": wallet]))
        case ("POST", "/storage/v1/object/list/avatars"):
            return (200, (try? JSONSerialization.data(withJSONObject: [["id": "avatar", "name": "avatar.jpg"]])) ?? Data())
        case ("DELETE", "/storage/v1/object/avatars"):
            return (200, Data("[]".utf8))
        case ("DELETE", "/rest/v1/email_accounts"), ("DELETE", "/rest/v1/profiles"):
            return (204, Data())
        case ("POST", "/functions/v1/delete-account"):
            lock.withLock { methods.append(request.json["method"] as? String) }
            return (200, Data("{}".utf8))
        default:
            return (200, Data("[]".utf8))
        }
    }

    private static func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }
}

/// Answers the requests to `.stellar-identity.test` hosts (`URLSession.shared`, which `LiteAPI` uses, asks the
/// registered protocols), each with its host's handler, with the query the request carried.
final class IdentityStub: URLProtocol {
    struct Request: Sendable {
        let method: String
        /// The path below the API's base: "/v1/profile".
        let path: String
        let query: [String: String]
        let body: Data?

        var json: [String: Any] { body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:] }
    }

    typealias Handler = @Sendable (Request) -> (status: Int, body: Data)

    private static let lock = NSLock()
    private static var handlers: [String: Handler] = [:]

    static func serve(host: String, _ handler: Handler?) { lock.withLock { handlers[host] = handler } }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".stellar-identity.test") ?? false
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        let seen = Request(method: request.httpMethod ?? "GET", path: url.path.replacingOccurrences(of: "/lite", with: ""), query: query,
                           body: Self.body(of: request))
        guard let handler = Self.lock.withLock({ Self.handlers[url.host ?? ""] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (status, body) = handler(seen)
        guard status != IdentityServer.connectionLost else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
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
