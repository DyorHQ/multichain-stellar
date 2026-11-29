import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LiteClient
import StellarCore
import XCTest

/// Public profiles through `LiteAPI`: each call's method, path, query and body, whether it carries the session's token,
/// and how its answer decodes. The account's own profile, its saves, its deletion, its blocks and its reports are
/// session calls; the public profiles and the handle check carry the token only while one is held. A save
/// leaves a field it doesn't change out of the body and sends a cleared one as null. Answers with nulls and fields this
/// build doesn't know still decode. The public profiles are never answered from the URL cache.
final class ProfileAPITests: XCTestCase {
    private let base = URL(string: "https://lite.test/functions/v1/lite")!
    private let me = try! StellarSigner(seed: [UInt8](repeating: 7, count: 32)).address
    private let other = try! StellarSigner(seed: [UInt8](repeating: 9, count: 32)).address
    private let third = try! StellarSigner(seed: [UInt8](repeating: 11, count: 32)).address

    override func setUp() {
        SessionServer.reset()
    }

    private func api(signedIn: Bool = true) async -> LiteAPI {
        let api = LiteAPI(baseURL: base, network: "testnet", session: SessionServer.session)
        if signedIn { await api.restore(token: "live", expiresAt: Date().addingTimeInterval(3_600)) }
        return api
    }

    private func body(_ seen: SessionServer.Seen?) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(seen?.body)) as? [String: Any])
    }

    private func answer(_ json: String, status: Int = 200) {
        SessionServer.handle { _ in (status, Data(json.utf8)) }
    }

    // MARK: - The own profile

    func testTheOwnProfileIsASessionReadThatDecodesNullsAndNewFields() async throws {
        let signedOut = await api(signedIn: false)
        do {
            _ = try await signedOut.profile()
            XCTFail("the own profile was read without a session")
        } catch let error as LiteAPIError {
            XCTAssertEqual(error, .notSignedIn)
        }
        XCTAssertEqual(SessionServer.seen.count, 0, "nothing is asked without a session")

        answer(#"{"address":"\#(me)","handle":null,"avatarUrl":null,"hidden":false,"handleChangeableAt":null,"bio":"a later field"}"#)
        let api = await api()
        let empty = try await api.profile()
        XCTAssertEqual(empty, StellarProfile(address: me))
        let seen = try XCTUnwrap(SessionServer.seen.last)
        XCTAssertEqual(seen.method, "GET")
        XCTAssertEqual(seen.route, "/v1/profile")
        XCTAssertEqual(seen.authorization, "Bearer live")
        XCTAssertNil(seen.body)

        answer(#"{"address":"\#(me)","handle":"maker","avatarUrl":"https://cdn.test/uploads/\#(me)/a.jpg","hidden":true,"handleChangeableAt":"2026-11-23T10:00:00.000Z"}"#)
        let full = try await api.profile()
        XCTAssertEqual(full.handle, "maker")
        XCTAssertEqual(full.avatarUrl, "https://cdn.test/uploads/\(me)/a.jpg")
        XCTAssertTrue(full.hidden)
        XCTAssertEqual(full.handleChangeableAt, "2026-11-23T10:00:00.000Z")

        // A server that leaves out what is unset, `hidden` included, answers an unhidden empty profile.
        answer(#"{"address":"\#(me)"}"#)
        let bare = try await api.profile()
        XCTAssertEqual(bare, StellarProfile(address: me))
    }

    /// A field left as it is never reaches the body; a cleared one is there as null; a set one carries its value.
    func testASaveSendsOnlyTheFieldsItChangesAndAClearedOneAsNull() async throws {
        answer(#"{"address":"\#(me)","handle":"maker","avatarUrl":null,"hidden":false,"handleChangeableAt":"2026-11-23T10:00:00.000Z"}"#)
        let api = await api()
        let saved = try await api.saveProfile(handle: .set("maker"))
        XCTAssertEqual(saved.handle, "maker")
        _ = try await api.saveProfile(avatarUrl: .cleared)
        _ = try await api.saveProfile(handle: .cleared, avatarUrl: .set("https://cdn.test/uploads/\(me)/b.jpg"))
        _ = try await api.saveProfile()

        let seen = SessionServer.seen
        XCTAssertEqual(seen.map(\.method), ["POST", "POST", "POST", "POST"])
        XCTAssertEqual(seen.map(\.route), Array(repeating: "/v1/profile", count: 4))
        XCTAssertEqual(seen.map(\.authorization), Array(repeating: "Bearer live", count: 4))

        let setHandle = try body(seen[0])
        XCTAssertEqual(setHandle["handle"] as? String, "maker")
        XCTAssertFalse(setHandle.keys.contains("avatarUrl"), "a field left as it is is left out")
        XCTAssertEqual(setHandle.count, 1)

        let clearPhoto = try body(seen[1])
        XCTAssertTrue(clearPhoto["avatarUrl"] is NSNull, "a cleared field is sent as null")
        XCTAssertFalse(clearPhoto.keys.contains("handle"))
        XCTAssertEqual(clearPhoto.count, 1)

        let both = try body(seen[2])
        XCTAssertTrue(both["handle"] is NSNull)
        XCTAssertEqual(both["avatarUrl"] as? String, "https://cdn.test/uploads/\(me)/b.jpg")

        XCTAssertEqual(try body(seen[3]).count, 0, "nothing changed: an empty object")
    }

    func testASaveWithoutASessionSendsNothing() async throws {
        let api = await api(signedIn: false)
        do {
            _ = try await api.saveProfile(handle: .set("maker"))
            XCTFail("a save went out without a session")
        } catch LiteAPIError.notSignedIn {}
        XCTAssertEqual(SessionServer.seen.count, 0)
    }

    func testDeletingTheProfileIsASessionCallWithNoBodyEitherWay() async throws {
        SessionServer.handle { _ in (204, Data()) }
        let api = await api()
        try await api.deleteProfile()
        let seen = try XCTUnwrap(SessionServer.seen.first)
        XCTAssertEqual(seen.method, "DELETE")
        XCTAssertEqual(seen.route, "/v1/profile")
        XCTAssertEqual(seen.authorization, "Bearer live")
        XCTAssertNil(seen.body)
    }

    // MARK: - Public profiles

    func testPublicProfilesAreOneReadThatCarriesTheTokenOnlyWhileOneIsHeld() async throws {
        let page = #"{"profiles":[{"address":"\#(other)","handle":"ada","avatarUrl":null,"followers":3},{"address":"\#(third)","handle":null,"avatarUrl":"https://cdn.test/uploads/\#(third)/c.png"}],"next":null}"#
        answer(page)
        let signedOut = await api(signedIn: false)
        let found = try await signedOut.profiles(addresses: [other, third])
        XCTAssertEqual(found, [PublicProfile(address: other, handle: "ada"), PublicProfile(address: third, avatarUrl: "https://cdn.test/uploads/\(third)/c.png")])
        var seen = try XCTUnwrap(SessionServer.seen.last)
        XCTAssertEqual(seen.method, "GET")
        XCTAssertEqual(seen.route, "/v1/profiles?addresses=\(other),\(third)", "the addresses comma-separated, in order")
        XCTAssertNil(seen.authorization, "no session: no token, and the public answer")
        XCTAssertTrue(seen.skipsCache, "never the URL cache's copy: the answer without the token is cached at the same URL")

        let signedIn = await api()
        _ = try await signedIn.profiles(addresses: [other])
        seen = try XCTUnwrap(SessionServer.seen.last)
        XCTAssertEqual(seen.route, "/v1/profiles?addresses=\(other)")
        XCTAssertEqual(seen.authorization, "Bearer live", "a session's token goes along, so the server leaves out the users it blocked")
        XCTAssertTrue(seen.skipsCache)

        SessionServer.reset(keepingHandler: true)
        let none = try await signedIn.profiles(addresses: [])
        XCTAssertEqual(none, [])
        XCTAssertEqual(SessionServer.seen.count, 0, "no addresses: nothing asked")
    }

    /// A token the server refuses that can't be renewed is dropped, and the public profiles are asked again without it.
    func testARefusedTokenFallsBackToThePublicProfiles() async throws {
        let page = Data(#"{"profiles":[]}"#.utf8)
        SessionServer.handle { request in request.authorization == nil ? (200, page) : (401, SessionServer.unauthorized) }
        let api = await api()
        let found = try await api.profiles(addresses: [other])
        XCTAssertEqual(found, [])
        XCTAssertEqual(SessionServer.seen.map(\.authorization), ["Bearer live", nil])
    }

    // MARK: - The handle check

    /// The handle check is public, and carries the session's token while one is held: the server then answers for the
    /// account, so its own handle and the handles held for it after a change are available to it.
    func testTheHandleCheckCarriesTheTokenOnlyWhileOneIsHeldAndItsHandleIsOnePathSegment() async throws {
        answer(#"{"available":false,"reason":"taken","suggestions":[]}"#)
        let signedOut = await api(signedIn: false)
        let taken = try await signedOut.handleAvailable("maker_1")
        XCTAssertEqual(taken, StellarHandleAvailability(available: false, reason: "taken"))
        var seen = try XCTUnwrap(SessionServer.seen.last)
        XCTAssertEqual(seen.method, "GET")
        XCTAssertEqual(seen.route, "/v1/handle/maker_1/available")
        XCTAssertNil(seen.authorization, "no session: asked without a token")
        XCTAssertFalse(seen.skipsCache)

        answer(#"{"available":true}"#)
        let api = await api()
        let mine = try await api.handleAvailable("maker_1")
        XCTAssertEqual(mine, StellarHandleAvailability(available: true))
        seen = try XCTUnwrap(SessionServer.seen.last)
        XCTAssertEqual(seen.route, "/v1/handle/maker_1/available")
        XCTAssertEqual(seen.authorization, "Bearer live", "a session's token goes along, so the server answers for the account")

        let free = try await api.handleAvailable("a/b?c#d")
        XCTAssertEqual(free, StellarHandleAvailability(available: true))
        seen = try XCTUnwrap(SessionServer.seen.last)
        XCTAssertEqual(seen.route, "/v1/handle/a%2Fb%3Fc%23d/available", "what was typed can't add a segment, a query or a fragment")

        SessionServer.reset(keepingHandler: true)
        do {
            _ = try await api.handleAvailable("..")
            XCTFail("dots alone named the route above")
        } catch LiteAPIError.decoding {}
        XCTAssertEqual(SessionServer.seen.count, 0)
    }

    /// A token the server refuses that can't be renewed is dropped, and the handle is checked again without it.
    func testARefusedTokenFallsBackToThePublicHandleCheck() async throws {
        SessionServer.handle { request in request.authorization == nil ? (200, Data(#"{"available":false,"reason":"held"}"#.utf8)) : (401, SessionServer.unauthorized) }
        let api = await api()
        let held = try await api.handleAvailable("maker")
        XCTAssertEqual(held, StellarHandleAvailability(available: false, reason: "held"))
        XCTAssertEqual(SessionServer.seen.map(\.authorization), ["Bearer live", nil])
    }

    // MARK: - Reports and blocks

    func testAReportSendsItsReasonAndANoteOnlyWhenThereIsOne() async throws {
        SessionServer.handle { _ in (204, Data()) }
        let api = await api()
        try await api.report(address: other, reason: .impersonation)
        try await api.report(address: other, reason: .other, note: "Uses my name")
        let seen = SessionServer.seen
        XCTAssertEqual(seen.map(\.method), ["POST", "POST"])
        XCTAssertEqual(seen.map(\.route), ["/v1/reports", "/v1/reports"])
        XCTAssertEqual(seen.map(\.authorization), ["Bearer live", "Bearer live"])
        let plain = try body(seen[0])
        XCTAssertEqual(plain as NSDictionary, ["address": other, "reason": "impersonation"])
        XCTAssertFalse(plain.keys.contains("note"), "no note: left out")
        XCTAssertEqual(try body(seen[1]) as NSDictionary, ["address": other, "reason": "other", "note": "Uses my name"])
        XCTAssertEqual(StellarReportReason.allCases.map(\.rawValue), ["spam", "impersonation", "offensive", "other"])
    }

    func testBlocksAreSessionCallsWithTheAddressEscapedInThePath() async throws {
        SessionServer.handle { request in
            request.method == "GET" ? (200, Data(#"{"blocked":["\#(self.other)","\#(self.third)"],"total":2}"#.utf8)) : (204, Data())
        }
        let api = await api()
        try await api.block(other)
        try await api.unblock(other)
        try await api.unblock("G/../x")
        let blocked = try await api.blocks()
        XCTAssertEqual(blocked, [other, third])
        let seen = SessionServer.seen
        XCTAssertEqual(seen.map { "\($0.method) \($0.route)" },
                       ["POST /v1/blocks", "DELETE /v1/blocks/\(other)", "DELETE /v1/blocks/G%2F..%2Fx", "GET /v1/blocks"])
        XCTAssertEqual(seen.map(\.authorization), Array(repeating: "Bearer live", count: 4))
        XCTAssertEqual(seen[0].json, ["address": other])
        XCTAssertNil(seen[1].body)

        SessionServer.reset(keepingHandler: true)
        let signedOut = await self.api(signedIn: false)
        for call in [{ try await signedOut.block(self.other) }, { try await signedOut.unblock(self.other) }, { _ = try await signedOut.blocks() },
                     { try await signedOut.report(address: self.other, reason: .spam) }, { try await signedOut.deleteProfile() }] as [() async throws -> Void] {
            do {
                try await call()
                XCTFail("a moderation call went out without a session")
            } catch LiteAPIError.notSignedIn {}
        }
        XCTAssertEqual(SessionServer.seen.count, 0)
    }

    // MARK: - Refusals

    /// The profile routes' refusals keep their code and the fact the phone words them by (`detail.reason`,
    /// `detail.retryAt`, `detail.state`).
    func testTheProfileRefusalsKeepTheirReasons() async throws {
        let api = await api()
        let cases: [(Int, String, String, String)] = [
            (400, #"{"error":{"code":"bad_handle","message":"Reserved.","detail":{"reason":"reserved"}}}"#, "bad_handle", "reason=reserved"),
            (409, #"{"error":{"code":"handle_taken","message":"Taken.","detail":{"reason":"held"}}}"#, "handle_taken", "reason=held"),
            (429, #"{"error":{"code":"handle_cooldown","message":"Later.","detail":{"retryAt":"2026-11-23T10:00:00.000Z"}}}"#, "handle_cooldown", "retryAt=2026-11-23T10:00:00.000Z"),
            (400, #"{"error":{"code":"bad_image","message":"Not yet.","detail":{"state":"pending"}}}"#, "bad_image", "state=pending"),
        ]
        for (status, json, code, fact) in cases {
            answer(json, status: status)
            do {
                _ = try await api.saveProfile(handle: .set("maker"))
                XCTFail("\(code) was accepted")
            } catch let error as LiteAPIError {
                XCTAssertEqual(error.code, code)
                let (name, value) = (String(fact.split(separator: "=")[0]), String(fact.split(separator: "=", maxSplits: 1)[1]))
                XCTAssertEqual(error.detail?[name], value, code)
                guard case .server(let answered, _, _, _) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(answered, status)
            }
        }
        // A server without profiles yet: its 404 stays a 404 the store can tell apart.
        answer(#"{"error":{"code":"no_route","message":"No route for GET /lite/v1/profile"}}"#, status: 404)
        do {
            _ = try await api.profile()
            XCTFail("a missing route answered")
        } catch let error as LiteAPIError {
            XCTAssertEqual(error, .server(status: 404, code: "no_route", message: "No route for GET /lite/v1/profile"))
        }
    }
}
