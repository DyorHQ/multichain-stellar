@testable import DyorLite
import Foundation
import StellarKit
import XCTest

/// `ProfileStore` (public profiles on Stellar) against the fake Lite server with the profile routes added: public
/// profiles asked within one short window go out as one read of at most 50 addresses, are kept 5 minutes, and stay as
/// they were when a read fails; the own address is answered from the own profile (hidden or not, to its owner), which
/// is read with the account with the blocks, both saved on this iPhone for the next launch and forgotten at Sign out of
/// Stellar, for good even when an answer lands afterwards; a server without profiles yet (404) makes every address show
/// as its short form; a block hides at once, also when a read comes back with the account, and a read that raced a
/// block, an unblock or a save never undoes it; a photo the server still checks is saved again once; the handle's format
/// and a report's note are checked on the phone as the server checks them; every refusal has its own words.
@MainActor
final class ProfileStoreTests: XCTestCase {
    private var server: FakeLite!
    private var routes: ProfileRoutes!
    private var backend: TestBackend!
    private var vault: MemoryVault!
    private var defaults: UserDefaults!
    private var suite = ""
    private var tally: Tally!
    private var sessions: [LiteSession] = []

    private let owner = TestAccount.seedSigner.address

    override func setUp() async throws {
        server = FakeLite()
        routes = ProfileRoutes(owner: owner)
        routes.serve(over: server)
        backend = TestBackend(api: server.api())
        vault = MemoryVault()
        suite = "lite.profile.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        tally = Tally()
    }

    override func tearDown() async throws {
        server.stop()
        defaults.removePersistentDomain(forName: suite)
        sessions = []
    }

    private var env: LiteEnvironment { LiteEnvironment(apiURL: server.base, pinned: .testnet, buildNumber: 23) }

    /// A ready session for the seed account, set up on this iPhone with a live session saved, as the app has it at
    /// launch (nothing read yet).
    private func ready(saved: Bool = true, keys given: LiteKeyProvider? = nil) async throws -> (LiteSession, LiteStore) {
        let keys = given ?? TestAccount.seedKeys(tally: tally)
        defaults.set(true, forKey: LiteSession.activatedKey(keys.address))
        if saved { vault.save(server.issueSession(), account: keys.address, network: "testnet") }
        let session = LiteSession(env: env, stellarAddress: keys.address, keys: keys, setupKey: nil, backend: backend, vault: vault, defaults: defaults)
        sessions.append(session)
        await session.resumeAtLaunch()
        return (session, try XCTUnwrap(session.store))
    }

    /// `count` other accounts' addresses, the same in every test.
    private static func others(_ count: Int, from first: UInt8 = 100) -> [String] {
        (0..<count).map { try! StellarSigner(seed: [UInt8](repeating: first &+ UInt8($0), count: 31) + [0x42]).address }
    }

    private var publicReads: [StubServer.Request] { server.seen.filter { $0.method == "GET" && $0.path == "/v1/profiles" } }

    /// The addresses a public read asked for, in order.
    private func asked(_ request: StubServer.Request) -> [String] {
        let query = request.route.split(separator: "?", maxSplits: 1).last.map(String.init) ?? ""
        let value = query.split(separator: "&").first { $0.hasPrefix("addresses=") }?.dropFirst("addresses=".count) ?? ""
        return value.split(separator: ",").map(String.init)
    }

    /// Lets a scheduled read go out (or not) and land.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(200))
    }

    // MARK: - Batching

    func testProfilesAskedWithinOneWindowGoOutAsOneRead() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        let others = Self.others(10)
        routes.update { state in for (index, address) in others.enumerated() { state.profiles[address] = .init(handle: "user\(index)") } }

        for address in others { XCTAssertNil(profiles.profile(for: address), "nothing known yet: nil, and a read scheduled") }
        for address in others { _ = profiles.profile(for: address) }
        XCTAssertEqual(publicReads.count, 0, "nothing goes out before the window ends")
        await waitUntil { profiles.handle(for: others[9]) != nil }

        XCTAssertEqual(publicReads.count, 1, "ten rows, asked twice each: one read")
        XCTAssertEqual(asked(try XCTUnwrap(publicReads.first)), others, "every address once, in the order asked")
        XCTAssertNotNil(publicReads.first?.token, "the session's token goes along, so the server leaves out the users it blocked")
        XCTAssertEqual(profiles.displayName(for: others[3]), "@user3")

        for address in others { _ = profiles.profile(for: address) }
        await settle()
        XCTAssertEqual(publicReads.count, 1, "known for less than 5 minutes: nothing asked again")
    }

    func testMoreThanFiftyAddressesGoOutInReadsOfFifty() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        let others = Self.others(120)
        routes.update { state in for address in others { state.profiles[address] = .init(handle: "h\(address.suffix(6).lowercased())") } }

        profiles.prefetch(others)
        await waitUntil { self.publicReads.count == 3 && profiles.handle(for: others[119]) != nil }

        let batches = publicReads.map(asked)
        XCTAssertEqual(batches.map(\.count), [50, 50, 20])
        XCTAssertEqual(batches.flatMap { $0 }, others, "each address once, in order, across the reads")
        XCTAssertTrue(others.allSatisfy { profiles.handle(for: $0) != nil })
    }

    func testAnAddressWithNoProfileIsKnownAndNotAskedAgain() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        let other = Self.others(1)[0]
        _ = profiles.profile(for: other)
        _ = profiles.profile(for: "not an address")
        await waitUntil { profiles.cache[other] != nil }
        XCTAssertEqual(publicReads.map(asked), [[other]], "something that isn't a G… is never asked")
        XCTAssertNil(profiles.handle(for: other))
        XCTAssertEqual(profiles.displayName(for: other), LiteFormat.short(other), "no handle: the short address")
        await settle()
        XCTAssertEqual(publicReads.count, 1)
    }

    // MARK: - Lifetime and failures

    func testAProfileIsKeptFiveMinutesThenReadAgainWhileTheOldOneShows() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        let clock = TestClock()
        profiles.now = { clock.now }
        let other = Self.others(1)[0]
        routes.update { $0.profiles[other] = .init(handle: "old") }

        _ = profiles.profile(for: other)
        await waitUntil { profiles.handle(for: other) == "old" }
        routes.update { $0.profiles[other] = .init(handle: "new") }

        clock.advance(4 * 60 + 59)
        XCTAssertEqual(profiles.handle(for: other), "old")
        await settle()
        XCTAssertEqual(publicReads.count, 1, "under 5 minutes: not asked again")

        clock.advance(2)
        XCTAssertEqual(profiles.handle(for: other), "old", "the old answer shows while the new read is under way")
        await waitUntil { profiles.handle(for: other) == "new" }
        XCTAssertEqual(publicReads.count, 2)
    }

    func testAFailedReadLeavesWhatIsKnownAsItWas() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        let clock = TestClock()
        profiles.now = { clock.now }
        let (other, unknown) = (Self.others(2)[0], Self.others(2)[1])
        routes.update { $0.profiles[other] = .init(handle: "ada") }
        _ = profiles.profile(for: other)
        await waitUntil { profiles.handle(for: other) == "ada" }

        routes.update { $0.offline = true }
        clock.advance(6 * 60)
        _ = profiles.profile(for: other)
        _ = profiles.profile(for: unknown)
        await waitUntil { self.publicReads.count == 2 }
        await settle()
        XCTAssertEqual(profiles.handle(for: other), "ada", "the read failed: what was known stays")
        XCTAssertNil(profiles.cache[unknown], "an address the failed read asked for stays unknown")
        XCTAssertTrue(profiles.isAvailable, "a failure that isn't a 404 says nothing about profiles")

        _ = profiles.profile(for: other)
        await settle()
        XCTAssertEqual(publicReads.count, 2, "not asked again at once after a failure")
        routes.update { $0.offline = false }
        clock.advance(31)
        _ = profiles.profile(for: unknown)
        await waitUntil { profiles.cache[unknown] != nil }
        XCTAssertEqual(publicReads.count, 3, "asked again once the wait after the failure is over")
    }

    // MARK: - The own profile

    /// The own profile is read with the account; the own address is answered from it and never asked of the public read.
    func testTheOwnAddressIsAnsweredFromTheOwnProfileReadWithTheAccount() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        let other = Self.others(1)[0]
        routes.update {
            $0.profiles[self.owner] = .init(handle: "mine", avatarUrl: "https://cdn.test/uploads/\(self.owner)/a.jpg")
            $0.blocked = [other]
        }
        XCTAssertNil(profiles.own)
        await store.refreshAll()

        XCTAssertEqual(profiles.own?.handle, "mine")
        XCTAssertEqual(profiles.status, .read)
        XCTAssertEqual(profiles.blocked, [other], "the blocks are read with the account")
        let own = try XCTUnwrap(server.seen.first { $0.path == "/v1/profile" })
        XCTAssertEqual(own.method, "GET")
        XCTAssertNotNil(own.token)
        XCTAssertEqual(profiles.displayName(for: owner), "@mine")
        XCTAssertEqual(profiles.avatarURL(for: owner), URL(string: "https://cdn.test/uploads/\(owner)/a.jpg"))
        await settle()
        XCTAssertEqual(publicReads.count, 0, "the own address isn't asked of the public read")
        XCTAssertNil(store.lastError)
    }

    /// DyorHQ hides a profile from everyone else: its owner still sees it, and the editor can say it is hidden.
    func testAHiddenOwnProfileStillShowsToItsOwner() async throws {
        let (_, store) = try await ready()
        routes.update { $0.profiles[self.owner] = .init(handle: "mine", hidden: true) }
        await store.profiles.refresh()
        XCTAssertEqual(store.profiles.own?.hidden, true)
        XCTAssertEqual(store.profiles.handle(for: owner), "mine")
        XCTAssertEqual(store.profiles.displayName(for: owner), "@mine")
    }

    /// A passkey account reading in the public view: nothing asks for its passkey; its own profile comes from the
    /// public read, which also asks a server that had no profiles again.
    func testWithoutASessionTheOwnProfileIsReadAsEveryoneSeesIt() async throws {
        let mine = TestAccount.passkeyAddress
        routes.update { $0.deployed = false; $0.profiles[mine] = .init(handle: "mine") }
        let (session, store) = try await ready(saved: false, keys: TestAccount.passkeyKeys(tally: tally))
        XCTAssertEqual(session.access, .publicView)
        let profiles = store.profiles
        await profiles.refresh()
        XCTAssertFalse(profiles.isAvailable)
        XCTAssertEqual(profiles.status, .needsSignIn)

        routes.update { $0.deployed = true }
        await profiles.refresh()
        XCTAssertTrue(profiles.isAvailable, "asked again without a session")
        XCTAssertEqual(profiles.status, .needsSignIn)
        XCTAssertNil(profiles.own)
        XCTAssertEqual(profiles.displayName(for: mine), "@mine")
        XCTAssertEqual(publicReads.last.map(asked), [mine])
        XCTAssertNil(publicReads.last?.authorization)
        XCTAssertFalse(server.seen.contains { $0.path == "/v1/profile" }, "the own read needs a session, so it isn't sent")
        XCTAssertEqual(tally.prompts, 0, "nothing asked for the passkey")
    }

    func testTheOwnProfileIsSavedForTheNextLaunch() async throws {
        let (_, store) = try await ready()
        routes.update { $0.profiles[self.owner] = .init(handle: "mine") }
        await store.profiles.refresh()
        XCTAssertNotNil(defaults.data(forKey: ProfileStore.savedKey(owner)))

        // The next launch, with the server out of reach: the Home avatar's name shows before anything is read.
        routes.update { $0.offline = true }
        server.forget()
        let (_, relaunched) = try await ready(saved: false)
        XCTAssertEqual(relaunched.profiles.own?.handle, "mine")
        XCTAssertEqual(relaunched.profiles.displayName(for: owner), "@mine")
        XCTAssertFalse(server.seen.contains { $0.path.hasPrefix("/v1/profile") }, "shown from what this iPhone saved")
    }

    func testSignOutOfStellarForgetsTheProfile() async throws {
        let (session, store) = try await ready()
        let other = Self.others(1)[0]
        routes.update {
            $0.profiles[self.owner] = .init(handle: "mine")
            $0.profiles[other] = .init(handle: "ada")
            $0.blocked = [Self.others(2)[1]]
        }
        let profiles = store.profiles
        await profiles.refresh()
        _ = profiles.profile(for: other)
        await waitUntil { profiles.handle(for: other) == "ada" }
        XCTAssertTrue(session.profiles === profiles)

        await session.signOut()
        XCTAssertNil(defaults.data(forKey: ProfileStore.savedKey(owner)), "nothing of the profile stays on this iPhone")
        XCTAssertNil(session.store)
        XCTAssertNil(session.profiles)
        XCTAssertNil(profiles.own)
        XCTAssertEqual(profiles.blocked, [])
        XCTAssertEqual(profiles.cache.count, 0)
    }

    /// Sign out of Stellar while the own profile, a public profile and a scheduled read are under way: what lands
    /// afterwards changes nothing, here or on this iPhone.
    func testSignOutWhileReadsAreUnderWayLeavesNothingBehind() async throws {
        let (session, store) = try await ready()
        let profiles = store.profiles
        let (other, later) = (Self.others(2)[0], Self.others(2)[1])
        routes.update {
            $0.profiles[self.owner] = .init(handle: "mine")
            $0.profiles[other] = .init(handle: "ada")
            $0.profiles[later] = .init(handle: "bea")
            $0.blocked = [Self.others(3)[2]]
            $0.pause = ["GET /v1/profile": 0.6, "GET /v1/profiles": 0.6]
        }
        let reading = Task { await profiles.refresh() }
        _ = profiles.profile(for: other)
        await waitUntil { self.server.seen.contains { $0.path == "/v1/profile" } && !self.publicReads.isEmpty }
        _ = profiles.profile(for: later)

        await session.signOut()
        XCTAssertNil(defaults.data(forKey: ProfileStore.savedKey(owner)))
        await reading.value
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertNil(defaults.data(forKey: ProfileStore.savedKey(owner)), "the answer that landed after sign-out saved nothing")
        XCTAssertNil(profiles.own)
        XCTAssertEqual(profiles.blocked, [])
        XCTAssertEqual(profiles.cache.count, 0, "nor the public read that landed after it")
        XCTAssertFalse(publicReads.flatMap(asked).contains(later), "a read scheduled just before sign-out never goes out")
        XCTAssertNil(profiles.profile(for: other))
    }

    // MARK: - A server without profiles yet

    func testA404MakesProfilesUnavailableAndEveryAddressShowsShort() async throws {
        // A profile this iPhone saved before, and a server that answers every profile route 404.
        let saved = try JSONEncoder().encode(ProfileStore.Saved(profile: StellarProfile(address: owner, handle: "mine")))
        defaults.set(saved, forKey: ProfileStore.savedKey(owner))
        routes.update { $0.deployed = false }
        let (_, store) = try await ready()
        let profiles = store.profiles
        let other = Self.others(1)[0]
        XCTAssertEqual(profiles.displayName(for: owner), "@mine", "at launch, what was saved")

        await store.refreshAll()
        XCTAssertFalse(profiles.isAvailable)
        XCTAssertNil(store.lastError, "a server without profiles never warns in the header")
        XCTAssertEqual(profiles.displayName(for: owner), LiteFormat.short(owner))
        XCTAssertEqual(profiles.displayName(for: other), LiteFormat.short(other))
        XCTAssertNil(profiles.profile(for: other))
        XCTAssertNil(profiles.avatarURL(for: owner))
        await settle()
        XCTAssertEqual(publicReads.count, 0, "nothing is asked of a server without profiles")
        do {
            try await profiles.setAvatar(jpeg: Data([0xFF, 0xD8, 0xFF]))
            XCTFail("a photo was set without profiles")
        } catch let error as LiteAPIError {
            XCTAssertEqual(error.code, "no_route")
            XCTAssertEqual(error.localizedDescription, "This isn't available yet. Try again later.")
        }
        XCTAssertFalse(server.seen.contains { $0.path == "/v1/media/upload-url" }, "nothing uploaded for a profile that can't take it")

        // The next account refresh asks again.
        routes.update { $0.deployed = true; $0.profiles[self.owner] = .init(handle: "mine") }
        await store.refreshAll()
        XCTAssertTrue(profiles.isAvailable)
        XCTAssertEqual(profiles.displayName(for: owner), "@mine")
    }

    func testAPublicRead404AlsoMakesProfilesUnavailable() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        routes.update { $0.deployed = false }
        _ = profiles.profile(for: Self.others(1)[0])
        await waitUntil { !profiles.isAvailable }
        XCTAssertFalse(profiles.isAvailable)
    }

    /// A route that answers 404 `not_found` exists: only a server without the route makes profiles unavailable.
    func testARouteThatAnswersNotFoundStillCountsAsThere() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        let other = Self.others(1)[0]
        routes.update { $0.profiles[other] = .init(handle: "ada"); $0.reportRefusal = (404, "not_found") }
        do {
            try await profiles.report(other, reason: .spam)
            XCTFail("a refused report went through")
        } catch let error as LiteAPIError {
            XCTAssertEqual(error.code, "not_found")
            XCTAssertEqual(LiteErrorText.describe(error, moderating: .report), "This profile can't be reported.")
        }
        XCTAssertTrue(profiles.isAvailable)
        _ = profiles.profile(for: other)
        await waitUntil { profiles.handle(for: other) == "ada" }
        XCTAssertEqual(profiles.displayName(for: other), "@ada")
    }

    // MARK: - Blocks

    func testABlockHidesAtOnceAndAnUnblockShowsAgain() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        let other = Self.others(1)[0]
        routes.update { $0.profiles[other] = .init(handle: "ada") }
        _ = profiles.profile(for: other)
        await waitUntil { profiles.handle(for: other) == "ada" }

        routes.update { $0.pause["POST /v1/blocks"] = 0.5 }
        let blocking = Task { try await profiles.block(other) }
        await waitUntil { profiles.blocked.contains(other) }
        XCTAssertEqual(routes.current.blocksAnswered, 0, "before the server answered")
        XCTAssertNil(profiles.profile(for: other))
        XCTAssertEqual(profiles.displayName(for: other), LiteFormat.short(other), "hidden at once")
        try await blocking.value
        XCTAssertEqual(routes.current.blocked, [other])
        XCTAssertEqual(server.seen.last { $0.path == "/v1/blocks" }?.json, ["address": other])

        try await profiles.unblock(other)
        XCTAssertFalse(profiles.blocked.contains(other))
        XCTAssertTrue(server.seen.contains { $0.method == "DELETE" && $0.path == "/v1/blocks/\(other)" })
        _ = profiles.profile(for: other)
        await waitUntil { profiles.handle(for: other) == "ada" }
        XCTAssertEqual(profiles.displayName(for: other), "@ada", "read afresh: shown again")

        // An address the server doesn't hold as blocked (404 `not_found`): unblocked already, nothing to say.
        let never = Self.others(3)[2]
        try await profiles.unblock(never)
        XCTAssertTrue(server.seen.contains { $0.method == "DELETE" && $0.path == "/v1/blocks/\(never)" })
        XCTAssertFalse(profiles.blocked.contains(never))
    }

    func testARefusedBlockShowsTheProfileAgain() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        let other = Self.others(1)[0]
        routes.update {
            $0.profiles[other] = .init(handle: "ada")
            $0.refuseBlocks = true
        }
        do {
            try await profiles.block(other)
            XCTFail("a refused block went through")
        } catch let error as LiteAPIError {
            XCTAssertEqual(error.code, "rate_limited")
            XCTAssertEqual(LiteErrorText.describe(error, moderating: .block), "Too many changes at once. Wait a moment and try again.")
        }
        XCTAssertFalse(profiles.blocked.contains(other))
        _ = profiles.profile(for: other)
        await waitUntil { profiles.handle(for: other) == "ada" }
    }

    /// The blocks are saved with the account: at the next launch they hide a blocked account before anything is read,
    /// and still do when a read comes back with it (one sent without the token, or answered from a cache). They are read
    /// even when the own profile can't be.
    func testTheBlocksAreSavedAndHideAnAccountEvenWhenTheServerDoesntLeaveItOut() async throws {
        let (_, store) = try await ready()
        let (other, another) = (Self.others(2)[0], Self.others(2)[1])
        routes.update {
            $0.profiles[other] = .init(handle: "ada")
            $0.profiles[another] = .init(handle: "bea")
            $0.blocked = [other]
        }
        await store.profiles.refresh()
        XCTAssertEqual(store.profiles.blocked, [other])

        routes.update { $0.ignoresBlocks = true }
        server.forget()
        let (_, relaunched) = try await ready(saved: false)
        let profiles = relaunched.profiles
        XCTAssertEqual(profiles.blocked, [other], "from what this iPhone saved")
        XCTAssertNil(profiles.profile(for: other))
        _ = profiles.profile(for: another)
        await waitUntil { profiles.handle(for: another) == "bea" }
        XCTAssertEqual(profiles.displayName(for: other), LiteFormat.short(other))
        XCTAssertFalse(publicReads.flatMap(asked).contains(other), "a blocked account isn't even asked for")

        // Blocked from another iPhone meanwhile, and the own profile's read failing: the blocks are read all the same.
        routes.update { $0.failOwnRead = true; $0.blocked = [other, another] }
        await profiles.refresh()
        XCTAssertEqual(profiles.status, .failed)
        XCTAssertEqual(profiles.blocked, [other, another])
        XCTAssertNil(profiles.profile(for: another))
        let saved = try JSONDecoder().decode(ProfileStore.Saved.self, from: XCTUnwrap(defaults.data(forKey: ProfileStore.savedKey(owner))))
        XCTAssertEqual(saved.blocked, [other, another].sorted())
    }

    func testARefusedUnblockHidesTheAccountAgain() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        let other = Self.others(1)[0]
        routes.update { $0.profiles[other] = .init(handle: "ada"); $0.blocked = [other] }
        await profiles.refresh()
        routes.update { $0.refuseUnblocks = true }
        do {
            try await profiles.unblock(other)
            XCTFail("a refused unblock went through")
        } catch {
            XCTAssertEqual((error as? LiteAPIError)?.code, "rate_limited")
            XCTAssertEqual(LiteErrorText.describe(error, moderating: .unblock), "Too many changes at once. Wait a moment and try again.")
        }
        XCTAssertEqual(profiles.blocked, [other], "still blocked on the server: hidden again")
        XCTAssertNil(profiles.profile(for: other))
        let saved = try JSONDecoder().decode(ProfileStore.Saved.self, from: XCTUnwrap(defaults.data(forKey: ProfileStore.savedKey(owner))))
        XCTAssertEqual(saved.blocked, [other])
    }

    /// An unblock the server takes a while over: a read of the profile answered before the server had it (without the
    /// profile) doesn't keep it hidden, whether it landed before the unblock ended or after.
    func testAnUnblockShowsTheProfileAgainWhenAReadRacesIt() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        let (first, second) = (Self.others(2)[0], Self.others(2)[1])
        routes.update {
            $0.profiles[first] = .init(handle: "ada")
            $0.profiles[second] = .init(handle: "bea")
            $0.blocked = [first, second]
        }
        await profiles.refresh()

        // The row redraws at once and asks; the server answers before the unblock is done.
        routes.update { $0.pause = ["DELETE /v1/blocks/:address": 0.5] }
        let unblocking = Task { try await profiles.unblock(first) }
        await waitUntil { !profiles.blocked.contains(first) }
        XCTAssertNil(profiles.profile(for: first))
        await waitUntil { profiles.cache[first] != nil }
        XCTAssertNil(profiles.handle(for: first), "answered before the unblock: left out")
        try await unblocking.value
        await waitUntil { profiles.handle(for: first) == "ada" }
        XCTAssertEqual(profiles.displayName(for: first), "@ada", "asked again once the server had the unblock")

        // The read is still under way when the unblock ends, and lands after it with its answer from before.
        routes.update { $0.pause = ["DELETE /v1/blocks/:address": 0.3, "GET /v1/profiles": 0.6] }
        let reads = publicReads.count
        let again = Task { try await profiles.unblock(second) }
        await waitUntil { !profiles.blocked.contains(second) }
        _ = profiles.profile(for: second)
        try await again.value
        routes.update { $0.pause = [:] }
        await waitUntil { profiles.handle(for: second) == "bea" }
        XCTAssertEqual(profiles.displayName(for: second), "@bea")
        XCTAssertEqual(publicReads.count - reads, 2, "the answer from before the unblock wasn't kept: asked again")
    }

    // MARK: - Reads that race a change

    /// A read that started before a save, a block or an unblock and lands after it never undoes it.
    func testAReadThatStartedBeforeASaveOrABlockDoesntUndoIt() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        let (other, formerly) = (Self.others(2)[0], Self.others(2)[1])

        routes.update { $0.profiles[self.owner] = .init(handle: "before"); $0.pause = ["GET /v1/profile": 0.5] }
        let reading = Task { await profiles.refresh() }
        await waitUntil { self.server.seen.contains { $0.method == "GET" && $0.path == "/v1/profile" } }
        try await profiles.save(handle: "after")
        await reading.value
        XCTAssertEqual(profiles.own?.handle, "after", "the read answered from before the save: the save's stays")
        let saved = try JSONDecoder().decode(ProfileStore.Saved.self, from: XCTUnwrap(defaults.data(forKey: ProfileStore.savedKey(owner))))
        XCTAssertEqual(saved.profile?.handle, "after")

        routes.update { $0.pause = [:]; $0.blocked = [formerly] }
        await profiles.refresh()
        XCTAssertEqual(profiles.blocked, [formerly])
        routes.update { $0.pause = ["GET /v1/blocks": 0.5, "DELETE /v1/blocks/:address": 1] }
        server.forget()
        let refreshing = Task { await profiles.refresh() }
        await waitUntil { self.server.seen.contains { $0.method == "GET" && $0.path == "/v1/blocks" } }
        try await profiles.block(other)
        let unblocking = Task { try await profiles.unblock(formerly) }
        await waitUntil { !profiles.blocked.contains(formerly) }
        await refreshing.value
        XCTAssertEqual(profiles.blocked, [other], "blocked meanwhile stays blocked; still being unblocked stays unblocked")
        try await unblocking.value
        XCTAssertEqual(profiles.blocked, [other])
    }

    func testTheOwnAddressAndAnythingButAGCantBeBlockedOrReported() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        for address in [owner, "GNOTANADDRESS", "C\(owner.dropFirst())"] {
            for (action, call) in [(ProfileStore.Moderation.block, { try await profiles.block(address) }),
                                   (.report, { try await profiles.report(address, reason: .spam) })] as [(ProfileStore.Moderation, () async throws -> Void)] {
                do {
                    try await call()
                    XCTFail("\(address) was accepted")
                } catch let error as LiteAPIError {
                    XCTAssertEqual(error.code, "bad_arg")
                    let words = action == .block ? "This account can't be blocked." : "This profile can't be reported."
                    XCTAssertEqual(LiteErrorText.describe(error, moderating: action), words)
                    XCTAssertEqual(LiteErrorText.describe(error), words, "the generic words are the same, never empty")
                    XCTAssertEqual(error.localizedDescription, words)
                }
            }
        }
        XCTAssertFalse(server.seen.contains { $0.path == "/v1/blocks" || $0.path == "/v1/reports" }, "refused before anything was sent")
        XCTAssertEqual(profiles.blocked, [])
    }

    func testAReportSendsItsReasonAndATrimmedNote() async throws {
        let (_, store) = try await ready()
        let other = Self.others(1)[0]
        try await store.profiles.report(other, reason: .impersonation, note: "  Uses my name \n")
        try await store.profiles.report(other, reason: .spam, note: "   ")
        let sent = server.seen.filter { $0.path == "/v1/reports" }
        XCTAssertEqual(sent.map(\.method), ["POST", "POST"])
        XCTAssertEqual(sent.map(\.json), [["address": other, "reason": "impersonation", "note": "Uses my name"], ["address": other, "reason": "spam"]])
        XCTAssertTrue(sent.allSatisfy { $0.token != nil })
    }

    /// A note the server would refuse (longer than 200 characters once composed, or holding a control or invisible
    /// character other than a line break) is refused on the phone with words of its own; one at the limit is sent.
    func testAReportNoteTheServerWouldRefuseIsRefusedOnThePhone() async throws {
        let (_, store) = try await ready()
        let other = Self.others(1)[0]
        XCTAssertEqual(ProfileStore.reportNoteMax, 200)
        let words = "Keep the note to 200 characters or fewer, with no invisible characters."
        for note in [String(repeating: "a", count: 201), "Uses my\u{200B}name", "tab\there", "bell\u{7}", "a\u{202E}b", "line\u{2028}break", "fill\u{3164}er"] {
            do {
                try await store.profiles.report(other, reason: .other, note: note)
                XCTFail("\(note.debugDescription) was sent")
            } catch let error as LiteAPIError {
                XCTAssertEqual(error.code, "bad_arg")
                XCTAssertEqual(error.detail, ["reason": "note"])
                XCTAssertEqual(LiteErrorText.describe(error, moderating: .report), words)
                XCTAssertEqual(LiteErrorText.describe(error), words)
            }
        }
        XCTAssertFalse(server.seen.contains { $0.path == "/v1/reports" }, "refused before anything was sent")

        let composed = String(repeating: "e\u{301}", count: 200)
        for note in [" " + String(repeating: "a", count: 200) + "\n", "Uses my name\nand my photo", composed, "👩‍💻 copies me ❤️"] {
            try await store.profiles.report(other, reason: .other, note: note)
        }
        let sent = server.seen.filter { $0.path == "/v1/reports" }.compactMap { $0.json["note"] }
        XCTAssertEqual(sent, [String(repeating: "a", count: 200), "Uses my name\nand my photo", String(repeating: "\u{E9}", count: 200), "👩‍💻 copies me ❤️"],
                       "trimmed as the server reads it")
        XCTAssertEqual(sent.map(\.unicodeScalars.count), [200, 25, 200, 16], "composed: 400 scalars typed, 200 sent")
    }

    // MARK: - The photo

    func testSetAvatarUploadsAJPEGAndSavesItAgainOnceWhileTheServerStillChecksIt() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        profiles.pendingRetryDelay = .milliseconds(20)
        routes.update { $0.pendingSaves = 1 }
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0] + Array(repeating: 7, count: 60))

        try await profiles.setAvatar(jpeg: jpeg)

        let ticket = try XCTUnwrap(server.seen.first { $0.path == "/v1/media/upload-url" })
        let asked = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(ticket.body)) as? [String: Any])
        XCTAssertEqual(asked["contentType"] as? String, "image/jpeg")
        XCTAssertEqual(asked["bytes"] as? Int, jpeg.count)
        let put = try XCTUnwrap(server.seen.first { $0.method == "PUT" })
        XCTAssertEqual(put.body, jpeg, "the bytes as given")
        let saves = server.seen.filter { $0.method == "POST" && $0.path == "/v1/profile" }
        XCTAssertEqual(saves.count, 2, "the first save answered pending; the second went through")
        let url = routes.current.lastTicketURL
        XCTAssertEqual(saves.map(\.json), [["avatarUrl": url], ["avatarUrl": url]], "only the photo changes")
        XCTAssertEqual(profiles.own?.avatarUrl, url)
        XCTAssertEqual(profiles.avatarURL(for: owner), URL(string: url))
    }

    func testSetAvatarTriesAPendingPhotoOnlyOnceMore() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        profiles.pendingRetryDelay = .milliseconds(20)
        routes.update { $0.pendingSaves = 2 }
        do {
            try await profiles.setAvatar(jpeg: Data([0xFF, 0xD8, 0xFF]))
            XCTFail("a photo still pending was saved")
        } catch {
            XCTAssertEqual((error as? LiteAPIError)?.detail?["state"], "pending")
            XCTAssertEqual(LiteErrorText.describe(error), "Your photo is still being checked. Try again in a moment.")
        }
        XCTAssertEqual(server.seen.filter { $0.method == "POST" && $0.path == "/v1/profile" }.count, 2)
        XCTAssertNil(profiles.own?.avatarUrl)
    }

    func testRemovingThePhotoSendsNull() async throws {
        let (_, store) = try await ready()
        routes.update { $0.profiles[self.owner] = .init(handle: "mine", avatarUrl: "https://cdn.test/uploads/\(self.owner)/a.jpg") }
        await store.profiles.refresh()
        try await store.profiles.removeAvatar()
        let save = try XCTUnwrap(server.seen.last { $0.method == "POST" && $0.path == "/v1/profile" })
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(save.body)) as? [String: Any])
        XCTAssertTrue(body["avatarUrl"] is NSNull)
        XCTAssertEqual(body.count, 1)
        XCTAssertNil(store.profiles.own?.avatarUrl)
        XCTAssertEqual(store.profiles.own?.handle, "mine")

        server.forget()
        try await store.profiles.removeAvatar()
        XCTAssertEqual(server.seen.count, 0, "no photo: nothing sent")
    }

    // MARK: - The handle

    func testSavingAHandleSendsItLowerCasedAndRefusesABadOneOnThePhone() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        try await profiles.save(handle: " @Maker_1 ")
        XCTAssertEqual(server.seen.last { $0.path == "/v1/profile" }?.json, ["handle": "maker_1"])
        XCTAssertEqual(profiles.own?.handle, "maker_1")
        XCTAssertEqual(profiles.displayName(for: owner), "@maker_1")

        server.forget()
        try await profiles.save(handle: "maker_1")
        XCTAssertEqual(server.seen.count, 0, "the handle it has: nothing sent")
        do {
            try await profiles.save(handle: "jé")
            XCTFail("a handle of the wrong form was sent")
        } catch let error as LiteAPIError {
            XCTAssertEqual(error.code, "bad_handle")
            XCTAssertEqual(error.detail, ["reason": "format"])
            XCTAssertEqual(LiteErrorText.describe(error), "Use 3 to 20 lowercase letters, numbers or underscores, with at least one letter or number.")
            XCTAssertEqual(error.localizedDescription, LiteErrorText.describe(error))
        }
        XCTAssertEqual(server.seen.count, 0, "refused before anything was sent")

        try await profiles.save(handle: nil)
        let clear = try XCTUnwrap(server.seen.last { $0.path == "/v1/profile" })
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(clear.body)) as? [String: Any])
        XCTAssertTrue(body["handle"] is NSNull, "nil clears it")
        XCTAssertNil(profiles.own?.handle)
    }

    func testTheServersHandleRefusalsKeepTheirReasons() async throws {
        let (_, store) = try await ready()
        for (status, code, reason) in [(400, "bad_handle", "reserved"), (409, "handle_taken", "held")] {
            routes.update { $0.saveRefusal = (status, code, ["reason": reason]) }
            do {
                try await store.profiles.save(handle: "dyor_team")
                XCTFail("\(code) was accepted")
            } catch {
                XCTAssertEqual(LiteErrorText.describe(error), LiteErrorText.handle(ProfileStore.HandleReason(rawValue: reason)))
            }
        }
    }

    func testTheAvailabilityCheckAsksTheServerOnlyForAHandleOfTheRightForm() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        routes.update { $0.profiles[self.owner] = .init(handle: "mine"); $0.taken = ["ada": "taken", "old_name": "held", "odd": "squatted"] }
        await profiles.refresh()
        server.forget()

        let tooShort = try await profiles.handleAvailability("ab")
        XCTAssertEqual(tooShort, .unavailable(.format))
        let mine = try await profiles.handleAvailability("@Mine")
        XCTAssertEqual(mine, .available, "the profile's own handle")
        XCTAssertEqual(server.seen.count, 0, "neither asked the server")

        let taken = try await profiles.handleAvailability("Ada")
        XCTAssertEqual(taken, .unavailable(.taken))
        let held = try await profiles.handleAvailability("old_name")
        XCTAssertEqual(held, .unavailable(.held))
        let odd = try await profiles.handleAvailability("odd")
        XCTAssertEqual(odd, .unavailable(nil), "a reason this build doesn't know")
        let free = try await profiles.handleAvailability("free_one")
        XCTAssertEqual(free, .available)
        XCTAssertEqual(server.seen.map(\.route), ["/v1/handle/ada/available", "/v1/handle/old_name/available", "/v1/handle/odd/available",
                                                  "/v1/handle/free_one/available"])
        XCTAssertTrue(server.seen.allSatisfy { $0.token != nil }, "the session's token goes along, so the server answers for the account")
    }

    /// The phone's format check is the server's format rule: 3 to 20 of a–z, 0–9 and `_` with at least one letter or
    /// digit, typed in either case, with spaces around it and one leading @ dropped.
    func testTheFormatCheckMirrorsTheServersRule() {
        let accepted: [(String, String)] = [("abc", "abc"), ("a_b", "a_b"), ("user_2026", "user_2026"), ("_1_", "_1_"), ("a__", "a__"),
                                            (String(repeating: "z", count: 20), String(repeating: "z", count: 20)),
                                            ("Maker", "maker"), (" @maker\n", "maker"), ("@ABC", "abc")]
        for (typed, handle) in accepted {
            XCTAssertEqual(ProfileStore.handle(typed), handle, typed)
            XCTAssertNil(ProfileStore.formatProblem(typed), typed)
        }
        let refused = ["", "ab", "@ab", String(repeating: "z", count: 21), "mäkér", "maker!", "ma ker", "ma-ker", "ma.ker", "@@maker",
                       "\u{212A}elvin", "ｍａｋｅｒ", "maker\u{200B}", "ma\u{202E}ker", "ali\u{0301}ce", "😀😀😀", "١٢٣",
                       "___", "@___", String(repeating: "_", count: 20)]
        for typed in refused {
            XCTAssertNil(ProfileStore.handle(typed), typed)
            XCTAssertEqual(ProfileStore.formatProblem(typed), .format, typed)
        }
    }

    // MARK: - Deleting the profile

    func testDeletingTheProfileForgetsItAndA404CountsAsDone() async throws {
        let (_, store) = try await ready()
        let profiles = store.profiles
        routes.update { $0.profiles[self.owner] = .init(handle: "mine"); $0.blocked = [Self.others(1)[0]] }
        await profiles.refresh()
        try await profiles.deleteProfile()
        XCTAssertTrue(server.seen.contains { $0.method == "DELETE" && $0.path == "/v1/profile" && $0.token != nil })
        XCTAssertNil(profiles.own)
        XCTAssertEqual(profiles.blocked, [])
        XCTAssertNil(defaults.data(forKey: ProfileStore.savedKey(owner)))
        XCTAssertNil(routes.current.profiles[owner])

        routes.update { $0.deployed = false }
        try await profiles.deleteProfile()
        XCTAssertFalse(profiles.isAvailable)
    }

    // MARK: - Words

    func testEveryProfileRefusalHasItsOwnWords() throws {
        func text(_ code: String, _ detail: [String: String] = [:], status: Int = 400) -> String {
            LiteErrorText.describe(LiteAPIError.server(status: status, code: code, message: "server words", detail: detail.isEmpty ? nil : detail))
        }
        var handleTexts: [String] = []
        for reason in ProfileStore.HandleReason.allCases {
            let code = reason == .taken || reason == .held ? "handle_taken" : "bad_handle"
            XCTAssertEqual(text(code, ["reason": reason.rawValue]), LiteErrorText.handle(reason), reason.rawValue)
            handleTexts.append(LiteErrorText.handle(reason))
        }
        handleTexts.append(LiteErrorText.handle(nil))
        XCTAssertEqual(Set(handleTexts).count, 6, "each reason its own words")
        XCTAssertEqual(text("handle_taken", status: 409), LiteErrorText.handle(.taken), "taken, when the server names no reason")
        XCTAssertEqual(text("bad_handle", ["reason": "something_new"]), LiteErrorText.handle(nil))
        XCTAssertFalse(handleTexts.contains("server words"))

        let saved = LiteL10n.locale
        defer { LiteL10n.locale = saved }
        LiteL10n.locale = Locale(identifier: "en_US")
        let retry = "2026-11-23T10:00:00.000Z"
        let when = try XCTUnwrap(retry.liteDate).formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: LiteL10n.locale))
        XCTAssertEqual(text("handle_cooldown", ["retryAt": retry], status: 429), "You can change your handle once a day. Try again after \(when).")
        XCTAssertEqual(text("handle_cooldown", status: 429), "You can change your handle once a day. Try again later.")

        let images = ["pending", "missing", "rejected", "legacy", "format"].map { text("bad_image", ["state": $0]) }
        XCTAssertEqual(Set(images).count, 5, "each photo state its own words")
        XCTAssertEqual(text("bad_image"), text("bad_image", ["state": "rejected"]))
        XCTAssertFalse(images.contains("server words"))

        let refusal = { (code: String) in LiteAPIError.server(status: code == "rate_limited" ? 429 : 400, code: code, message: "server words") }
        XCTAssertEqual(LiteErrorText.describe(refusal("rate_limited"), moderating: .report), "You've sent a lot of reports. Try again later.")
        XCTAssertEqual(LiteErrorText.describe(refusal("not_found"), moderating: .report), "This profile can't be reported.")
        XCTAssertEqual(LiteErrorText.describe(refusal("rate_limited"), moderating: .unblock), "Too many changes at once. Wait a moment and try again.")
        XCTAssertEqual(LiteErrorText.describe(refusal("bad_arg"), moderating: .unblock), "This account can't be unblocked.")
        XCTAssertEqual(LiteErrorText.describe(refusal("bad_arg"), moderating: .block), "This account can't be blocked.")
        let limit = LiteAPIError.server(status: 400, code: "bad_arg", message: "server words", detail: ["reason": "limit", "max": "1000"])
        XCTAssertEqual(LiteErrorText.describe(limit, moderating: .block), "You've blocked as many accounts as you can. Unblock one to block another.")
        let note = LiteAPIError.server(status: 400, code: "bad_arg", message: "server words", detail: ["reason": "note"])
        XCTAssertEqual(LiteErrorText.describe(note, moderating: .report), "Keep the note to 200 characters or fewer, with no invisible characters.")
        XCTAssertEqual(LiteErrorText.describe(LiteAPIError.transport("offline"), moderating: .block), "No connection. Check your network and try again.")
        // `no_route` has no words of its own: Swap's quote sends it with a message worth showing. A profile route a server
        // doesn't have yet is worded by the store (`testAProfileRouteTheServerLacksIsWordedByTheStore`).
        XCTAssertEqual(text("no_route", status: 404), "server words")
    }

    /// A server without profiles yet answers a profile action 404 `no_route` with its technical message: the store
    /// throws its own words in its place ("This isn't available yet."), for the moderation words too, and profiles turn
    /// unavailable, whichever action met it: a save of the handle or the photo, a photo removed, the availability check,
    /// a block, an unblock or a report. The same code from Swap's quote keeps the server's message ("No route from XLM
    /// to USDC right now."), everywhere `LiteErrorText` words it.
    func testAProfileRouteTheServerLacksIsWordedByTheStore() async throws {
        let swap = LiteAPIError.server(status: 404, code: "no_route", message: "No route from XLM to USDC right now.")
        XCTAssertEqual(LiteErrorText.describe(swap), "No route from XLM to USDC right now.", "Swap's message, as the server sent it")
        XCTAssertEqual(swap.localizedDescription, "No route from XLM to USDC right now.")

        // A photo to remove: one the profile doesn't have sends nothing.
        routes.update { $0.profiles[self.owner] = .init(avatarUrl: "https://cdn.test/uploads/\(self.owner)/a.jpg") }
        let (_, store) = try await ready()
        let profiles = store.profiles
        XCTAssertTrue(profiles.isAvailable)
        let other = Self.others(1)[0]
        let blocked = Self.others(1, from: 150)[0]
        let actions: [(String, () async throws -> Void)] = [
            ("save", { try await profiles.save(handle: "joy") }),
            ("photo", { try await profiles.setAvatar(jpeg: Data([0xFF, 0xD8, 0xFF])) }),
            ("remove photo", { try await profiles.removeAvatar() }),
            ("availability", { _ = try await profiles.handleAvailability("joy_b") }),
            ("block", { try await profiles.block(other) }),
            ("unblock", { try await profiles.unblock(blocked) }),
            ("report", { try await profiles.report(other, reason: .spam) }),
        ]
        for (name, action) in actions {
            // Each action meets the 404 with profiles available, so each one turns them unavailable itself.
            routes.update { $0.deployed = true }
            await profiles.refresh()
            XCTAssertTrue(profiles.isAvailable, name)
            if name == "unblock" {
                try await profiles.block(blocked)
                XCTAssertTrue(profiles.blocked.contains(blocked))
            }
            routes.update { $0.deployed = false }
            do {
                try await action()
                XCTFail("\(name): went through on a server without profiles")
            } catch let error as LiteAPIError {
                XCTAssertEqual(error.code, "no_route", name)
                XCTAssertEqual(LiteErrorText.describe(error), "This isn't available yet. Try again later.", name)
                XCTAssertEqual(error.localizedDescription, "This isn't available yet. Try again later.", name)
                XCTAssertEqual(LiteErrorText.describe(error, moderating: .block), "This isn't available yet. Try again later.", name)
                XCTAssertFalse(LiteErrorText.describe(error).contains("Refused"), "\(name): never the route's technical message")
            }
            XCTAssertFalse(profiles.isAvailable, name)
        }
        XCTAssertFalse(profiles.blocked.contains(other), "the block refused: shown again")
        XCTAssertTrue(profiles.blocked.contains(blocked), "the unblock refused: hidden again")
        XCTAssertEqual(ProfileStore.notYetAvailable, .server(status: 404, code: "no_route", message: "This isn't available yet. Try again later."))
    }
}

/// A clock the test moves.
final class TestClock {
    private(set) var now = Date()
    func advance(_ seconds: TimeInterval) { now += seconds }
}

/// The profile routes (docs/API-lite.md: profile, profiles, handle, reports, blocks) over a `FakeLite`: everything else
/// is the fake's. Session routes need a token; the public profiles leave out hidden profiles and, with a token, the
/// blocked ones. A paused read answers from the state as it arrived, so one that starts before a change and lands after
/// it answers from before it; a paused write takes effect as its pause ends. Other requests go on meanwhile.
final class ProfileRoutes: @unchecked Sendable {
    struct Profile {
        var handle: String?
        var avatarUrl: String?
        var hidden = false
    }

    struct State {
        /// False: every profile route answers 404 `no_route`, as a server deployed before profiles does.
        var deployed = true
        var profiles: [String: Profile] = [:]
        var blocked: [String] = []
        /// The public profiles answered as if offline.
        var offline = false
        /// How many photo saves are answered 400 `bad_image` "pending" before one goes through.
        var pendingSaves = 0
        /// A refusal for the next profile saves (status, code, detail).
        var saveRefusal: (Int, String, [String: String])?
        /// Handles the availability check refuses, with their reason.
        var taken: [String: String] = [:]
        var refuseBlocks = false
        /// How many blocks were answered.
        var blocksAnswered = 0
        /// Unblocks answered 429 `rate_limited`.
        var refuseUnblocks = false
        /// A refusal for reports (status, code).
        var reportRefusal: (Int, String)?
        /// The own profile's read answered 500.
        var failOwnRead = false
        /// The public profiles answered with the blocked accounts too, token or not (an answer from a cache, or one
        /// asked again without a refused token).
        var ignoresBlocks = false
        /// Pauses before routes are answered, by "METHOD /path" ("DELETE /v1/blocks/:address" for every unblock).
        var pause: [String: TimeInterval] = [:]
        /// The public URL of the last upload ticket.
        var lastTicketURL = ""
    }

    let owner: String
    private let lock = NSLock()
    private var state = State()

    init(owner: String) {
        self.owner = owner
    }

    func update(_ change: (inout State) -> Void) { lock.withLock { change(&state) } }
    var current: State { lock.withLock { state } }

    func serve(over server: FakeLite) {
        StubServer.handle(host: server.host) { [self] request in answer(request, host: server.host) ?? server.answer(request) }
        // A paused read answers from the state as the request arrived; a paused write takes effect as its pause ends.
        StubServer.pause(host: server.host) { [self] request in
            let key = request.path.hasPrefix("/v1/blocks/") ? "\(request.method) /v1/blocks/:address" : "\(request.method) \(request.path)"
            return current.pause[key].map { StubServer.Pause(seconds: $0, answeredAtEnd: request.method != "GET") }
        }
    }

    private static func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    /// A text field as JSON: the text, or null.
    private static func value(_ text: String?) -> Any { text.map { $0 as Any } ?? NSNull() }

    private static func error(_ code: String, _ detail: [String: String]? = nil) -> Data {
        var inner: [String: Any] = ["code": code, "message": "Refused: \(code)."]
        if let detail { inner["detail"] = detail }
        return json(["error": inner])
    }

    private func own(_ address: String, _ profile: Profile?) -> Data {
        Self.json(["address": address, "handle": Self.value(profile?.handle), "avatarUrl": Self.value(profile?.avatarUrl),
                   "hidden": profile?.hidden ?? false, "handleChangeableAt": NSNull(), "addedLater": 1])
    }

    /// The profile routes' answers; nil for any other route.
    func answer(_ r: StubServer.Request, host: String) -> (status: Int, body: Data)? {
        let isProfileRoute = r.path == "/v1/profile" || r.path == "/v1/profiles" || r.path.hasPrefix("/v1/handle/") || r.path == "/v1/reports"
            || r.path == "/v1/blocks" || r.path.hasPrefix("/v1/blocks/")
        let isUpload = r.path == "/v1/media/upload-url" || r.path.hasPrefix("/upload/")
        guard isProfileRoute || isUpload else { return nil }
        let s = current
        if isProfileRoute, !s.deployed { return (404, Self.error("no_route")) }
        if r.path == "/v1/profiles", s.offline { return (0, Data()) }
        if s.offline, r.path == "/v1/profile" { return (0, Data()) }

        switch (r.method, r.path) {
        case ("GET", "/v1/profiles"):
            let query = r.route.split(separator: "?", maxSplits: 1).last.map(String.init) ?? ""
            let asked = (query.split(separator: "&").first { $0.hasPrefix("addresses=") }?.dropFirst("addresses=".count) ?? "").split(separator: ",").map(String.init)
            let found: [[String: Any]] = asked.compactMap { address in
                guard let p = s.profiles[address], !p.hidden, r.token == nil || s.ignoresBlocks || !s.blocked.contains(address) else { return nil }
                return ["address": address, "handle": Self.value(p.handle), "avatarUrl": Self.value(p.avatarUrl), "addedLater": true]
            }
            return (200, Self.json(["profiles": found]))
        case ("GET", let path) where path.hasPrefix("/v1/handle/"):
            let handle = path.dropFirst("/v1/handle/".count).split(separator: "/").first.map(String.init) ?? ""
            if let reason = s.taken[handle] { return (200, Self.json(["available": false, "reason": reason])) }
            return (200, Self.json(["available": true]))
        case ("PUT", let path) where path.hasPrefix("/upload/"):
            return (200, Data())
        default:
            break
        }
        // Session routes.
        guard r.token != nil else { return (401, Self.error("unauthorized")) }
        switch (r.method, r.path) {
        case ("GET", "/v1/profile"):
            if s.failOwnRead { return (500, Self.error("internal")) }
            return (200, own(owner, s.profiles[owner]))
        case ("POST", "/v1/profile"):
            if let (status, code, detail) = s.saveRefusal { return (status, Self.error(code, detail)) }
            let body = (r.body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
            var profile = s.profiles[owner] ?? Profile()
            if body.keys.contains("avatarUrl") {
                if s.pendingSaves > 0 {
                    update { $0.pendingSaves -= 1 }
                    return (400, Self.error("bad_image", ["state": "pending"]))
                }
                profile.avatarUrl = body["avatarUrl"] as? String
            }
            if body.keys.contains("handle") { profile.handle = body["handle"] as? String }
            update { $0.profiles[self.owner] = profile }
            return (200, own(owner, profile))
        case ("DELETE", "/v1/profile"):
            update { $0.profiles[self.owner] = nil; $0.blocked = [] }
            return (204, Data())
        case ("GET", "/v1/blocks"):
            return (200, Self.json(["blocked": s.blocked]))
        case ("POST", "/v1/blocks"):
            if s.refuseBlocks { return (429, Self.error("rate_limited")) }
            update {
                if let address = r.json["address"], !$0.blocked.contains(address) { $0.blocked.append(address) }
                $0.blocksAnswered += 1
            }
            return (204, Data())
        case ("DELETE", let path) where path.hasPrefix("/v1/blocks/"):
            let address = String(path.dropFirst("/v1/blocks/".count))
            if s.refuseUnblocks { return (429, Self.error("rate_limited")) }
            guard s.blocked.contains(address) else { return (404, Self.error("not_found")) }
            update { $0.blocked.removeAll { $0 == address } }
            return (204, Data())
        case ("POST", "/v1/reports"):
            if let (status, code) = s.reportRefusal { return (status, Self.error(code)) }
            return (204, Data())
        case ("POST", "/v1/media/upload-url"):
            let id = UUID().uuidString.lowercased()
            let url = "https://cdn.test/uploads/\(owner)/\(id).jpg"
            update { $0.lastTicketURL = url }
            return (200, Self.json(["uploadUrl": "http://\(host)/upload/\(id)", "publicUrl": url, "path": "uploads/\(owner)/\(id).jpg"]))
        default:
            return (404, Self.error("not_found"))
        }
    }
}
