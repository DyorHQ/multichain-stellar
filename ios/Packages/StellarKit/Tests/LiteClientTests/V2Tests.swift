import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LiteClient
import StellarCore
import XCTest

// Contracts v2 on the phone (docs/DESIGN-stellar-contracts-v2.md §20.1–20.3, §18.4): the models of the v2 API decode
// what the API's launchpad_v2.ts answers (V2Fixtures, captured from it), including every state only testnet-qa
// reaches; the LiteAPI methods ask for their routes; and PlanRunner signs calls to the contracts v2
// creates at runtime only when they run a pinned WASM.

/// Every v2 fixture decodes, keeps every field it carries, and reads as its state.
final class V2ModelTests: XCTestCase {
    /// Each fixture read as the client reads it.
    private static let codable: [(String, String, (Data) throws -> Data)] = [
        ("economics", V2Fixtures.economics, roundTrip(StellarEconomicsV2.self)),
        ("launchPreview", V2Fixtures.launchPreview, roundTrip(StellarLaunchPreviewV2.self)),
        ("launchPreviewShort", V2Fixtures.launchPreviewShort, roundTrip(StellarLaunchPreviewV2.self)),
        ("launchStateStuck", V2Fixtures.launchStateStuck, roundTrip(StellarLaunchStateV2.self)),
        ("launchStateVenueLocked", V2Fixtures.launchStateVenueLocked, roundTrip(StellarLaunchStateV2.self)),
        ("launchStateRescued", V2Fixtures.launchStateRescued, roundTrip(StellarLaunchStateV2.self)),
        ("launchStateGraduated", V2Fixtures.launchStateGraduated, roundTrip(StellarLaunchStateV2.self)),
        ("launchQuoteRefund", V2Fixtures.launchQuoteRefund, roundTrip(StellarTradeQuoteV2.self)),
        ("launchQuoteBuy", V2Fixtures.launchQuoteBuy, roundTrip(StellarTradeQuoteV2.self)),
    ]

    private static func roundTrip<T: Codable>(_ type: T.Type) -> (Data) throws -> Data {
        { data in try JSONEncoder().encode(JSONDecoder().decode(T.self, from: data)) }
    }

    /// An optional whose name is misspelt would decode as nil without a word, so each model is encoded back and its
    /// fields compared with the fixture's.
    func testEveryFixtureDecodesAndKeepsEveryField() throws {
        for (name, json, read) in Self.codable {
            let data = Data(json.utf8)
            let encoded: Data
            do {
                encoded = try read(data)
            } catch {
                XCTFail("\(name) doesn't decode: \(error)")
                continue
            }
            XCTAssertEqual(try V2JSON.dropped(data, encoded), [], "\(name): fields the model drops")
        }
    }

    /// A launch plan is a PlanView, whose intents keep the fields every verifier reads; StellarLaunchPlanV2 keeps what
    /// v2 adds: the terms a create binds, and a recipient change's backlog.
    func testLaunchPlansKeepTheirTermsAndBacklog() throws {
        for json in [V2Fixtures.launchPlanCreate, V2Fixtures.launchPlanRecipient, V2Fixtures.launchPlanRefund] {
            let data = Data(json.utf8)
            let plan = try JSONDecoder().decode(StellarLaunchPlanV2.self, from: data)
            let dropped = try V2JSON.dropped(data, JSONEncoder().encode(plan.plan))
            let v2Only = ["steps[].builtAt", "harvestBacklog", "steps[].intent.terms", "steps[].intent.harvestBacklog"]
            XCTAssertEqual(dropped.filter { path in !v2Only.contains { path == $0 || path.hasPrefix($0 + ".") || path.hasPrefix($0 + "[]") } }, [])
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(try V2JSON.object(plan.harvestBacklog), wire["harvestBacklog"].flatMap { $0 is NSNull ? nil : $0 as? NSDictionary })
            for step in try XCTUnwrap(wire["steps"] as? [[String: Any]]) {
                let intent = step["intent"] as? [String: Any]
                let id = try XCTUnwrap(step["id"] as? String)
                XCTAssertEqual(try V2JSON.object(plan.intents[id]?.terms), intent?["terms"] as? NSDictionary, id)
                XCTAssertEqual(try V2JSON.object(plan.intents[id]?.harvestBacklog), intent?["harvestBacklog"] as? NSDictionary, id)
            }
        }
    }

    /// The states only testnet-qa reaches (F4): the screens' data is tested here though no tester can get to it.
    func testStatesOnlyTestnetQAReaches() throws {
        let lockedFallback = try XCTUnwrap(economics().launchpad?.durations.lockedFallback)
        let fallbackDelay = try XCTUnwrap(economics().launchpad?.durations.fallbackDelay)

        // Stuck, with fallback_at and a named failure (V10): the fallback opens fallbackDelay after stuck_since.
        let stuck = try decode(StellarLaunchStateV2.self, V2Fixtures.launchStateStuck).status
        XCTAssertEqual([stuck.phase, stuck.venue.name], ["completed", "Soroswap"])
        XCTAssertTrue(stuck.stuck)
        XCTAssertEqual(try seconds(stuck.stuckSince, stuck.fallbackAt), fallbackDelay)
        XCTAssertNotNil(stuck.rescueAdminAt)
        XCTAssertNotNil(stuck.rescuePublicAt)
        XCTAssertEqual(stuck.failure, StellarGraduationFailureV2(origin: 3, code: 10_304, name: "LiquidityTooLow", contract: "exec-soroswap", source: "recorded"))
        XCTAssertEqual(stuck.failure?.recorded, true)
        XCTAssertEqual([stuck.actions.graduate, stuck.actions.graduateFallback, stuck.actions.buy, stuck.actions.refund], [true, true, false, false])

        // Venue-locked: the fallback waits lockedFallback, not fallbackDelay; the failure is what graduate fails with now.
        let locked = try decode(StellarLaunchStateV2.self, V2Fixtures.launchStateVenueLocked)
        XCTAssertTrue(locked.status.venueLocked)
        XCTAssertFalse(locked.status.fallbackAllowed)
        XCTAssertEqual([locked.status.venue.kind, locked.status.fallback.kind, locked.quote.id], ["QaFail", "Soroswap", "USDC"])
        XCTAssertEqual(try seconds(locked.status.stuckSince, locked.status.fallbackAt), lockedFallback)
        XCTAssertFalse(locked.status.actions.graduateFallback)
        XCTAssertEqual(locked.status.failure?.name, "ForcedFailure")
        XCTAssertEqual([locked.status.failure?.origin, locked.status.failure?.code], [5, 10_502])
        XCTAssertEqual(locked.status.failure?.recorded, false)
        XCTAssertNil(locked.you, "no viewer")
        XCTAssertNil(locked.rewards.pendingQuote)

        // Rescued: refunds at one fixed rate, no fees, in any order (O2); the quote says the same rate.
        let rescued = try decode(StellarLaunchStateV2.self, V2Fixtures.launchStateRescued).status
        XCTAssertEqual(rescued.phase, "rescued")
        XCTAssertEqual(rescued.refund?.rate, "0.000000048050614666")
        XCTAssertEqual([rescued.actions.refund, rescued.actions.buy, rescued.actions.sell], [true, false, false])
        XCTAssertNil(rescued.failure)
        let refund = try decode(StellarTradeQuoteV2.self, V2Fixtures.launchQuoteRefund)
        XCTAssertEqual([refund.side.rawValue, refund.rate, refund.fees], ["refund", rescued.refund?.rate, "0"])
        XCTAssertNotNil(refund.quoteOut)
        let burn = try decode(PlanView.self, V2Fixtures.launchPlanRefund).steps[0].intent
        XCTAssertEqual(burn?.kind, "launch_refund")
        XCTAssertEqual(burn?.display?["rate"]?.text, rescued.refund?.rate)
        XCTAssertEqual(burn?.spend, [rescued.token: "1000000000000"], "the burned tokens are the outflow")
    }

    func testLaunchEconomicsPreviewAndPlans() throws {
        let launchpad = try XCTUnwrap(economics().launchpad)
        XCTAssertEqual(launchpad.generation, 2)
        XCTAssertEqual([launchpad.launchFee.asset, launchpad.launchFee.amount], ["XLM", "100000000"])
        XCTAssertTrue(launchpad.launchFee.booked)
        // Soroswap only (O7): no Aquarius venue, no float.
        XCTAssertFalse(launchpad.venues.contains { $0.kind == "Aquarius" })
        XCTAssertNil(launchpad.aquariusFloat)
        XCTAssertEqual([launchpad.durations.fallbackDelay, launchpad.durations.harvestInterval], [3_600, 3_600])
        XCTAssertEqual(launchpad.harvest.sides, ["quote", "token"])
        XCTAssertEqual(launchpad.harvest.holdersPaidIn, ["quote", "token"])
        XCTAssertEqual([launchpad.harvest.split.protocolBps, launchpad.harvest.split.creatorOrHoldersBps], [5_000, 5_000])
        XCTAssertEqual(launchpad.harvest.intervalSecs, launchpad.durations.harvestInterval)
        XCTAssertEqual(launchpad.exclusionFloor.minPendingQuote, "1000000")
        let xlm = try XCTUnwrap(launchpad.quotes.first { $0.asset == "XLM" })
        XCTAssertEqual([xlm.venueLocked, xlm.defaultVenue == 0], [false, true])
        XCTAssertEqual(xlm.terms?.launchFee, launchpad.launchFee.amount)
        XCTAssertEqual(xlm.terms?.durations, launchpad.durations)
        let usdc = try XCTUnwrap(launchpad.quotes.first { $0.asset == "USDC" })
        XCTAssertTrue(usdc.venueLocked)
        XCTAssertEqual(usdc.venuesAllowed, [2])
        XCTAssertEqual(usdc.terms?.venue.kind, "QaFail")
        XCTAssertEqual(usdc.terms?.fallback.name, "Soroswap")

        let pins = Self.durations(launchpad.durations)
        XCTAssertTrue(launchpad.durations.matches(pins))
        let other = PinnedDurations.Launch(
            grace: pins.grace, fallbackDelay: pins.fallbackDelay, rescueAdmin: pins.rescueAdmin, rescuePublic: pins.rescuePublic, lockedFallback: pins.lockedFallback,
            takeoverDelay: pins.takeoverDelay, takeoverWindow: pins.takeoverWindow, timelock: pins.timelock, timelockWindow: pins.timelockWindow, harvestInterval: 60
        )
        XCTAssertFalse(launchpad.durations.matches(other))

        // Max keeps back the minimum balance, the offers' XLM, the 10 XLM fee, the network fee and the buffer (F18, V12).
        let preview = try decode(StellarLaunchPreviewV2.self, V2Fixtures.launchPreview)
        let x = preview.xlm
        let kept = [x.minBalance, x.sellingLiabilities, x.launchFee, x.fees, x.buffer].compactMap { Int64($0) }.reduce(0, +)
        XCTAssertEqual(Int64(x.balance)! - kept, Int64(x.spendable)!)
        XCTAssertEqual(preview.maxInitialBuy, x.spendable)
        XCTAssertEqual([x.launchFee, preview.launchFee.amount, preview.terms.launchFee], ["100000000", "100000000", "100000000"])
        XCTAssertEqual(preview.launchFee.to, launchpad.contract)
        XCTAssertNil(preview.shortfall)
        XCTAssertNotEqual(x.sellingLiabilities, "0")
        let short = try decode(StellarLaunchPreviewV2.self, V2Fixtures.launchPreviewShort)
        XCTAssertEqual(short.maxInitialBuy, "0")
        XCTAssertEqual(short.shortfall.flatMap { Int64($0) }, Int64(short.xlm.spendable).map { -$0 })

        // Create binds the terms by value, with the durations, and pays the fee plus the XLM buy to the launchpad.
        let create = try decode(StellarLaunchPlanV2.self, V2Fixtures.launchPlanCreate)
        let bound = try XCTUnwrap(create.terms)
        XCTAssertEqual(bound, xlm.terms)
        XCTAssertEqual(bound.durations.fallbackDelay, 3_600)
        let intent = try XCTUnwrap(create.plan.steps.first?.intent)
        let display = try XCTUnwrap(intent.display)
        XCTAssertEqual(display["launchFeeTo"]?.text, launchpad.contract)
        XCTAssertEqual(display["harvestInterval"]?.text, "3600")
        let spent = try XCTUnwrap((display["initialBuy"]?.text).flatMap { Int64($0) }) + Int64(bound.launchFee)!
        XCTAssertEqual(intent.spend, [bound.feeAsset: String(spent)])
        XCTAssertNil(create.harvestBacklog)

        // A recipient change on a graduated launch without sharing: the harvest step first, then the backlog (V7).
        let change = try decode(StellarLaunchPlanV2.self, V2Fixtures.launchPlanRecipient)
        XCTAssertEqual(change.plan.steps.map(\.status), ["built", "pending"])
        XCTAssertEqual(change.plan.steps.first?.intent?.kind, "launch_harvest")
        XCTAssertEqual(change.plan.steps.first?.intent?.calls?.first?.contract, launchpad.locker)
        let backlog = try XCTUnwrap(change.harvestBacklog)
        XCTAssertEqual(backlog.roundsToDrain, 10)
        XCTAssertLessThan(Int64(backlog.residualQuote)!, Int64(backlog.growthQuote)!)
        XCTAssertEqual(try seconds(backlog.nextHarvestAt, backlog.drainedBy), (backlog.roundsToDrain - 1) * launchpad.harvest.intervalSecs)
        XCTAssertNil(change.terms)

        let graduated = try decode(StellarLaunchStateV2.self, V2Fixtures.launchStateGraduated)
        XCTAssertEqual(graduated.status.graduatedVenue?.name, "Soroswap")
        XCTAssertEqual([graduated.rewards.pendingQuote, graduated.rewards.pendingToken], ["250000", "7000000000"])
        XCTAssertEqual(graduated.pendingTakeover?.state, "open")
        XCTAssertEqual(graduated.you?.creatorOwed, "1200000")
        XCTAssertEqual(graduated.you?.isRecipient, false)
        // The coin's name and ticker and the viewer's coins: the ticket needs no other read.
        XCTAssertEqual([graduated.name, graduated.symbol, graduated.you?.balance], ["E2E Cat", "ECAT", "41000000000000"])
        // A server that doesn't say them yet.
        let older = try decode(StellarLaunchStateV2.self, V2Fixtures.launchStateStuck)
        XCTAssertEqual([older.name, older.symbol], [nil, nil])
        let buy = try decode(StellarTradeQuoteV2.self, V2Fixtures.launchQuoteBuy)
        XCTAssertEqual(Int64(buy.fees), [buy.baseFee, buy.creatorFee, buy.snipeFee].compactMap { $0.flatMap { Int64($0) } }.reduce(0, +))
    }

    /// A v1 server's economics read as "not deployed"; a v2 block that doesn't decode is an error, not nil.
    func testEconomicsV2ReadsV2BlocksOnly() throws {
        let v1 = try JSONDecoder().decode(StellarEconomicsV2.self, from: ApiFixtures.data("economics"))
        XCTAssertNil(v1.launchpad)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(V2Fixtures.economics.utf8)) as? [String: Any])
        // An answer with blocks this app doesn't read (an older server's) reads as its launchpad's alone.
        let mixed = try JSONSerialization.data(withJSONObject: ["launchpad": wire["launchpad"]!, "other": ["generation": 2, "contract": "C"]])
        let read = try JSONDecoder().decode(StellarEconomicsV2.self, from: mixed)
        XCTAssertNotNil(read.launchpad)
        var broken = try XCTUnwrap(wire["launchpad"] as? [String: Any])
        broken["launchFee"] = nil
        XCTAssertThrowsError(try JSONDecoder().decode(StellarEconomicsV2.self, from: JSONSerialization.data(withJSONObject: ["launchpad": broken])))
    }

    /// A takeover keeps its window's state on screen as time passes: past the window's end it reads as lapsed, whatever
    /// the API said when it answered.
    func testWindowsReadAtTheTimeTheyAreShown() throws {
        let takeover = try XCTUnwrap(decode(StellarLaunchStateV2.self, V2Fixtures.launchStateGraduated).pendingTakeover)
        let opens = try XCTUnwrap(ISO8601DateFormatter.lite.date(from: takeover.effectiveAt))
        let closes = try XCTUnwrap(ISO8601DateFormatter.lite.date(from: takeover.expiresAt))
        XCTAssertEqual(takeover.state, "open")
        XCTAssertEqual(
            [opens - 1, opens, closes, closes + 0.999, closes + 1].map(takeover.state(at:)),
            ["waiting", "open", "open", "open", "lapsed"]
        )
    }

    func testTickersAreTwoToTenASCIILettersOrDigits() {
        XCTAssertEqual(StellarTickerV2.normalized("ecat"), "ECAT")
        XCTAssertEqual(StellarTickerV2.normalized(" Ecat9 "), "ECAT9")
        XCTAssertEqual(StellarTickerV2.normalized("AB"), "AB")
        XCTAssertEqual(StellarTickerV2.normalized("ABCDEFGHIJ"), "ABCDEFGHIJ")
        for refused in ["", "E", "ABCDEFGHIJK", "ÉCAT", "e\u{301}cat", "E CAT", "E-CAT", "E_CAT", "ＥＣＡＴ", "CAT🐈", "$CAT"] {
            XCTAssertNil(StellarTickerV2.normalized(refused), refused)
        }
        XCTAssertEqual(StellarTickerV2.refusal.code, "bad_symbol")
    }

    // ------------------------------------------------------------------------------------------------------ helpers

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private func economics() throws -> StellarEconomicsV2 { try decode(StellarEconomicsV2.self, V2Fixtures.economics) }

    /// Seconds from one ISO time to another.
    private func seconds(_ from: String?, _ to: String?) throws -> Int {
        let a = try XCTUnwrap(from.flatMap(ISO8601DateFormatter.lite.date(from:)), "\(from ?? "nil")")
        let b = try XCTUnwrap(to.flatMap(ISO8601DateFormatter.lite.date(from:)), "\(to ?? "nil")")
        return Int(b.timeIntervalSince(a))
    }

    static func durations(_ d: StellarLaunchDurationsV2) -> PinnedDurations.Launch {
        PinnedDurations.Launch(
            grace: UInt64(d.grace), fallbackDelay: UInt64(d.fallbackDelay), rescueAdmin: UInt64(d.rescueAdmin), rescuePublic: UInt64(d.rescuePublic),
            lockedFallback: UInt64(d.lockedFallback), takeoverDelay: UInt64(d.takeoverDelay), takeoverWindow: UInt64(d.takeoverWindow), timelock: UInt64(d.timelock),
            timelockWindow: UInt64(d.timelockWindow), harvestInterval: UInt64(d.harvestInterval)
        )
    }
}

/// Launch rows as the API's indexer recorded them: each with its generation.
final class V2IndexedReadTests: XCTestCase {
    func testLaunchRowsCarryTheirGeneration() throws {
        let board = try ApiFixtures.decode("launches", as: StellarLaunchBoard.self)
        XCTAssertEqual(board.launches.map(\.generation), [1, 1])
        XCTAssertEqual(try ApiFixtures.decode("launch", as: StellarLaunchDetail.self).launch.generation, 1)
        XCTAssertEqual(try ApiFixtures.decode("launchpad-me", as: StellarMyLaunchpad.self).created.map(\.launch.generation), [1])
        // Older servers leave it out.
        XCTAssertNil(try ApiFixtures.decode("launches.legacy", as: StellarLaunchBoard.self).launches[0].generation)
    }
}

/// The v2 LiteAPI methods ask for their routes, send the session token only where the route takes it, send their
/// bodies typed as the API reads them, and refuse a ticker the contracts would refuse before sending anything.
final class V2RouteTests: XCTestCase {
    private let base = "https://lite.test/functions/v1/lite"
    private let viewer = "GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH"
    private var api: LiteAPI!

    override func setUp() async throws {
        api = LiteAPI(baseURL: URL(string: base)!, session: V2Stub.session)
        await api.restore(token: "fixture-session-token", expiresAt: Date().addingTimeInterval(3600))
    }

    func testLaunchRoutes() async throws {
        try await expect("GET", "/v1/economics", token: true, answer: V2Fixtures.economics) {
            let e = try await $0.economicsV2()
            XCTAssertEqual(e.launchpad?.launchFee.amount, "100000000")
        }
        let preview = try await expect("POST", "/v1/launches/preview", token: true, answer: V2Fixtures.launchPreview) {
            let r = LiteAPI.LaunchRequestV2(action: .create, quote: "XLM", venue: 0, name: "E2E Cat", symbol: "ecat", holderSharing: false, exempt: ["GB"])
            _ = try await $0.launchPreviewV2(r)
        }
        XCTAssertEqual(preview?["venue"] as? Int, 0)
        XCTAssertEqual(preview?["holderSharing"] as? Bool, false, "a bool, which the API reads as such")
        XCTAssertEqual(preview?["exempt"] as? [String], ["GB"])
        XCTAssertNil(preview?["token"], "nil fields are left out")
        XCTAssertEqual(preview?["symbol"] as? String, "ECAT")
        // A ticker the contracts wouldn't take yet is left out of the preview: the API prices the longest one.
        let unfinished = try await expect("POST", "/v1/launches/preview", token: true, answer: V2Fixtures.launchPreview) {
            _ = try await $0.launchPreviewV2(.init(action: .create, quote: "XLM", symbol: "É"))
        }
        XCTAssertNil(unfinished?["symbol"])
        try await expect("GET", "/v1/launches/CTOKEN/state", token: true, answer: V2Fixtures.launchStateGraduated) {
            _ = try await $0.launchStateV2("CTOKEN")
        }
        let quote = try await expect("POST", "/v1/launches/CTOKEN/quote", token: true, answer: V2Fixtures.launchQuoteRefund) {
            let q = try await $0.quoteTradeV2(token: "CTOKEN", side: .refund, amount: 1_000_000_000_000)
            XCTAssertEqual(q.side, .refund)
        }
        XCTAssertEqual(quote as? [String: String], ["side": "refund", "amount": "1000000000000"])
        let create = try await expect("POST", "/v1/launches/build", token: true, answer: V2Fixtures.launchPlanCreate) {
            let plan = try await $0.buildLaunchV2(.init(action: .create, quote: "XLM", name: "E2E Cat", symbol: " ecat ", creatorFeeBps: 100, amount: "500000000"))
            XCTAssertNotNil(plan.terms)
        }
        XCTAssertEqual([create?["action"] as? String, create?["symbol"] as? String], ["create", "ECAT"])
        XCTAssertEqual(create?["creatorFeeBps"] as? Int, 100)
        let change = try await expect("POST", "/v1/launches/build", token: true, answer: V2Fixtures.launchPlanRecipient) {
            let plan = try await $0.buildLaunchV2(.init(action: .recipientTransfer, token: "CTOKEN", to: "GNEXT"))
            XCTAssertEqual(plan.harvestBacklog?.roundsToDrain, 10)
        }
        XCTAssertEqual(change as? [String: String], ["action": "recipient_transfer", "token": "CTOKEN", "to": "GNEXT"])
        let owed = try await expect("POST", "/v1/launches/build", token: true, answer: V2Fixtures.launchPlanRefund) {
            _ = try await $0.buildLaunchV2(.init(action: .claimOwed, asset: "USDC"))
        }
        XCTAssertEqual(owed as? [String: String], ["action": "claim_owed", "asset": "USDC"])
    }

    /// Without a session: the launch page asks for the viewer's public view, and the session routes ask nothing.
    func testWithoutASession() async throws {
        api = LiteAPI(baseURL: URL(string: base)!, session: V2Stub.session)
        try await expect("GET", "/v1/launches/CTOKEN/state", token: false, answer: V2Fixtures.launchStateVenueLocked) { _ = try await $0.launchStateV2("CTOKEN") }
        try await expect("GET", "/v1/economics", token: false, answer: V2Fixtures.economics) { _ = try await $0.economicsV2() }
        try await refusedUnsent(.notSignedIn) { _ = try await $0.buildLaunchV2(.init(action: .buy, token: "CTOKEN", amount: "1", minOut: "1")) }
        try await refusedUnsent(.notSignedIn) { _ = try await $0.launchPreviewV2(.init(action: .create, quote: "XLM")) }
        await api.setViewer(address: viewer)
        try await expect("GET", "/v1/launches/CTOKEN/state?address=\(viewer)", token: false, answer: V2Fixtures.launchStateGraduated) {
            _ = try await $0.launchStateV2("CTOKEN")
        }
    }

    /// A ticker the contracts would refuse is refused before anything is sent, with the API's own code and words.
    func testTickersAreRefusedBeforeAnythingIsSent() async throws {
        for symbol in [nil, "", "E", "ABCDEFGHIJK", "ÉCAT", "E CAT", "E-CAT"] as [String?] {
            try await refusedUnsent(StellarTickerV2.refusal) { _ = try await $0.buildLaunchV2(.init(action: .create, quote: "XLM", name: "Cat", symbol: symbol)) }
        }
        // Only create names a ticker.
        try await expect("POST", "/v1/launches/build", token: true, answer: V2Fixtures.launchPlanRefund) {
            _ = try await $0.buildLaunchV2(.init(action: .refund, token: "CTOKEN", amount: "1"))
        }
    }

    func testPathValuesAreEscaped() async throws {
        try await expect("GET", "/v1/launches/C%3Faddress%3DG/state", token: true, answer: V2Fixtures.launchStateGraduated) {
            _ = try await $0.launchStateV2("C?address=G")
        }
        try await expect("GET", "/v1/launches/C%2F..%2Fmine/state", token: true, answer: V2Fixtures.launchStateGraduated) {
            _ = try await $0.launchStateV2("C/../mine")
        }
        for token in ["", ".", ".."] {
            V2Stub.answer(V2Fixtures.launchStateGraduated)
            do {
                _ = try await api.launchStateV2(token)
                XCTFail("\"\(token)\" didn't throw")
            } catch LiteAPIError.decoding {}
            XCTAssertEqual(V2Stub.requests().count, 0, "\"\(token)\" was sent")
        }
    }

    /// Answers `answer`, runs `call`, and checks the one request it made; returns the request's JSON body.
    @discardableResult
    private func expect(_ method: String, _ route: String, token: Bool, answer: String, file: StaticString = #filePath, line: UInt = #line,
                        _ call: (LiteAPI) async throws -> Void) async throws -> [String: Any]? {
        V2Stub.answer(answer)
        try await call(api)
        let taken = V2Stub.requests()
        XCTAssertEqual(taken.count, 1, "\(route): requests", file: file, line: line)
        let (request, body) = try XCTUnwrap(taken.first, "no request", file: file, line: line)
        XCTAssertEqual(request.httpMethod, method, file: file, line: line)
        XCTAssertEqual(request.url?.absoluteString, base + route, file: file, line: line)
        XCTAssertEqual(request.value(forHTTPHeaderField: "authorization") != nil, token, "\(route): token sent", file: file, line: line)
        return body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    private func refusedUnsent(_ expected: LiteAPIError, file: StaticString = #filePath, line: UInt = #line, _ call: (LiteAPI) async throws -> Void) async throws {
        V2Stub.answer(V2Fixtures.launchPlanRefund)
        do {
            try await call(api)
            XCTFail("not refused", file: file, line: line)
        } catch let error as LiteAPIError {
            XCTAssertEqual(error, expected, file: file, line: line)
        }
        XCTAssertEqual(V2Stub.requests().count, 0, "sent", file: file, line: line)
    }
}

/// PlanRunner's runtime-contract check (§20.1): a contract outside the pins counts only by the WASM it runs: a v2
/// launch token by its pinned hash. Any other WASM, or none, and the step isn't signed.
final class V2RuntimeContractTests: XCTestCase {
    func testAcceptsLaunchTokenV2InstancesByHash() async throws {
        let claim = try V2Vector.named("v2 claim rewards ok")
        let token = try XCTUnwrap(claim.intent.calls?.first?.contract)
        let pinned = try claim.pinned()
        XCTAssertEqual(Set(pinned.runtimeWasmHashes.keys), ["launchTokenV2"])
        let hash = try XCTUnwrap(pinned.runtimeWasmHashes["launchTokenV2"])
        let chain = ChainCode([token: hash])
        let results = try await run(claim, chain)
        XCTAssertEqual(results.map(\.status), ["success"])
        let read = await chain.read
        XCTAssertEqual(read, [token], "read once, by the pinned RPC")
        let upper = try await run(claim, ChainCode([token: hash.uppercased()]))
        XCTAssertEqual(upper.count, 1, "hashes compare as hex, whatever the case")
        // A restore of a launch token's data with the code it runs, before the step it serves.
        let restore = try V2Vector.named("v2 restore of a launch token's data and code ok")
        let served = try V2Vector.named("v2 claim rewards that uses the restored data ok")
        let restored = try XCTUnwrap(restore.runtime?.keys.first)
        let restoredToken = try await run(restore, ChainCode([restored: hash]), served: served)
        XCTAssertEqual(restoredToken.count, 2)
    }

    func testRejectsAnyOtherWasm() async throws {
        let claim = try V2Vector.named("v2 claim rewards ok")
        let token = try XCTUnwrap(claim.intent.calls?.first?.contract)
        let notOnTheAllowlist = PlanRunner.Failure.refused(step: claim.name, reason: "Contract \(token) is not on the allowlist.")
        for code in [[token: String(repeating: "ee", count: 32)], [:]] {
            let backend = try await refused(claim, ChainCode(code), notOnTheAllowlist)
            let submitted = await backend.submitted
            XCTAssertEqual(submitted, [], "\(code): nothing was sent")
        }
        let restore = try V2Vector.named("v2 restore of a launch token's data and code ok")
        let restored = try XCTUnwrap(restore.runtime?.keys.first)
        try await refused(restore, ChainCode([restored: String(repeating: "ee", count: 32)]), .refused(step: restore.name, reason: "The restore touches data outside the allowlist."),
                          served: try V2Vector.named("v2 claim rewards that uses the restored data ok"))
    }

    /// v1's launch tokens still count by v1's hash, and inspectors that only know v1 keep working.
    func testV1LaunchTokensStillCount() async throws {
        let restore = try SharedVectors.named("restore ok")
        let v1 = FakeInspector(launchTokens: Set(restore.launchTokens))
        let hashes = try await v1.wasmHashes(among: restore.launchTokens + ["CUNKNOWN"], pinned: restore.pinned)
        XCTAssertEqual(hashes, Dictionary(uniqueKeysWithValues: restore.launchTokens.map { ($0, restore.launchTokenWasmHash) }))
        let split = PlanRunner.runtimeContracts(hashes, pinned: restore.pinned)
        XCTAssertEqual(split.launchTokens, Set(restore.launchTokens))
        XCTAssertEqual(split.v2, [:], "no v2 pins")
    }

    func testTheCheckSplitsV1AndV2AndDropsTheRest() throws {
        let pinned = PinnedContracts(
            network: .testnet, sponsor: Self.account(9), launchTokenWasmHash: Self.hash(0xc7), roles: [:], setupAsset: "", feePolicy: .standard,
            runtimeWasmHashes: ["launchTokenV2": Self.hash(0xa1)]
        )
        let read = ["CV1": Self.hash(0xc7), "CTOKEN": Self.hash(0xa1), "CUPPER": Self.hash(0xa1).uppercased(), "COTHER": Self.hash(0xee)]
        let split = PlanRunner.runtimeContracts(read, pinned: pinned)
        XCTAssertEqual(split.launchTokens, ["CV1"])
        XCTAssertEqual(split.v2, ["CTOKEN": Self.hash(0xa1), "CUPPER": Self.hash(0xa1)])
        let v1Only = PinnedContracts(network: .testnet, sponsor: Self.account(9), launchTokenWasmHash: Self.hash(0xc7), roles: [:], setupAsset: "",
                                     feePolicy: .standard)
        XCTAssertEqual(PlanRunner.runtimeContracts(read, pinned: v1Only).v2, [:])
    }

    /// ContractInspector reads each instance's code from the pinned RPC: a WASM's hash, nothing for a Stellar Asset
    /// Contract or a missing one, no read of a pinned contract, and no read at all while no runtime WASM is pinned. An
    /// instance of a pinned v2 WASM counts only when the pinned singleton created it (its stored Launchpad), and an
    /// entry counts only for the contract it belongs to (RuntimeProvenance).
    func testContractInspectorReadsEachInstancesCode() async throws {
        let (pad, v1, other, sac, missing) = (Self.contract(1), Self.contract(2), Self.contract(5), Self.contract(6), Self.contract(7))
        let (token, forged, elsewhere) = (Self.contract(10), Self.contract(11), Self.contract(12))
        let pinned = PinnedContracts(
            network: .testnet, sponsor: Self.account(9), launchTokenWasmHash: Self.hash(0xc7), roles: ["launchpadV2": [pad]], setupAsset: "", feePolicy: .standard,
            runtimeWasmHashes: ["launchTokenV2": Self.hash(0xa1)]
        )
        let code: [String: [UInt8]?] = [v1: Self.bytes(0xc7), other: Self.bytes(0xee), sac: nil, pad: Self.bytes(0x01)]
        var entries: [String: String] = [:]
        for (contract, wasm) in code { entries[try ContractInspector.instanceKey(contract)] = try Self.instanceEntry(contract, wasm: wasm) }
        // A launch token the pinned launchpad created; one an attacker deployed from the same WASM; and an answer
        // for one contract that is another contract's entry.
        entries[try ContractInspector.instanceKey(token)] = try Self.instanceEntry(token, wasm: Self.bytes(0xa1), storage: [("Launchpad", pad)])
        entries[try ContractInspector.instanceKey(forged)] = try Self.instanceEntry(forged, wasm: Self.bytes(0xa1), storage: [("Launchpad", other)])
        entries[try ContractInspector.instanceKey(elsewhere)] = try Self.instanceEntry(token, wasm: Self.bytes(0xa1), storage: [("Launchpad", pad)])
        V2Stub.rpc(entries)
        let inspector = ContractInspector(rpcURL: URL(string: "https://rpc.test")!, session: V2Stub.session)
        let hashes = try await inspector.wasmHashes(among: [pad, v1, other, sac, missing, v1, token, forged, elsewhere], pinned: pinned)
        XCTAssertEqual(hashes, [v1: Self.hash(0xc7), other: Self.hash(0xee), token: Self.hash(0xa1)])
        let asked = V2Stub.requests().compactMap { $0.body.flatMap(Self.ledgerKey) }
        XCTAssertEqual(Set(asked), Set(try [v1, other, sac, missing, token, forged, elsewhere].map(ContractInspector.instanceKey)), "the pinned launchpad isn't read")
        XCTAssertEqual(asked.count, 7, "each contract read once")
        XCTAssertEqual(V2Stub.requests().first?.request.url?.absoluteString, "https://rpc.test")
        let launchTokens = try await inspector.launchTokens(among: [v1, token, other], pinned: pinned)
        XCTAssertEqual(launchTokens, [v1])

        V2Stub.rpc(entries)
        let nothingPinned = PinnedContracts(network: .testnet, sponsor: Self.account(9), launchTokenWasmHash: "", roles: [:], setupAsset: "",
                                            feePolicy: .standard)
        let unpinned = try await inspector.wasmHashes(among: [v1, token], pinned: nothingPinned)
        XCTAssertEqual(unpinned, [:])
        XCTAssertEqual(V2Stub.requests().count, 0)
    }

    // ------------------------------------------------------------------------------------------------------ helpers

    /// Runs `vector` as a one-step plan, built for the review, on the vector's clock and pins, with the chain's code.
    @discardableResult
    /// `vector` as a plan of its own, or, with `served`, before the step it serves (a restore serves the step right after
    /// it, which must use what it brings back).
    private func plan(_ vector: V2Vector, served: V2Vector?) -> PlanView {
        TestPlan.view([TestPlan.step("s1", vector.name, xdr: vector.envelope, intent: vector.intent)]
            + (served.map { [TestPlan.step("s2", $0.name, xdr: $0.envelope, intent: $0.intent)] } ?? []))
    }

    private func run(_ vector: V2Vector, _ chain: ChainCode, served: V2Vector? = nil, backend: FakePlanBackend? = nil) async throws -> [TxStatus] {
        let plan = plan(vector, served: served)
        let pinned = try vector.pinned()
        var runner = PlanRunner(api: backend ?? FakePlanBackend(plan: plan), user: vector.user, pinned: pinned, inspector: chain)
        let now = vector.now
        runner.now = { Date(timeIntervalSince1970: now) }
        let key = try SharedVectors.user()
        let last = served ?? vector
        let limits = ([vector] + (served.map { [$0] } ?? [])).reduce(into: [String: Int64]()) { sum, v in
            for (asset, amount) in v.intent.spend.compactMapValues(TxVerifier.units) { sum[asset, default: 0] += amount }
        }
        return try await runner.run(plan, limits: limits, bindings: PlanBindings.typed(last.intent, user: vector.user).everyClass(),
                                    fees: try PlanFees(plan: plan, pinned: pinned), signer: { key })
    }

    @discardableResult
    private func refused(_ vector: V2Vector, _ chain: ChainCode, _ expected: PlanRunner.Failure, served: V2Vector? = nil, file: StaticString = #filePath,
                         line: UInt = #line) async throws -> FakePlanBackend {
        let backend = FakePlanBackend(plan: plan(vector, served: served))
        do {
            try await run(vector, chain, served: served, backend: backend)
            XCTFail("\(vector.name): signed", file: file, line: line)
        } catch let failure as PlanRunner.Failure {
            XCTAssertEqual(failure, expected, file: file, line: line)
        }
        return backend
    }

    private static func bytes(_ b: UInt8) -> [UInt8] { [UInt8](repeating: b, count: 32) }
    private static func hash(_ b: UInt8) -> String { String(repeating: String(format: "%02x", b), count: 32) }
    private static func contract(_ b: UInt8) -> String { StrKey.contractID(bytes(b)) }
    private static func account(_ b: UInt8) -> String { StrKey.accountID(bytes(b)) }

    /// LedgerEntryData::ContractData { contract, the instance key, persistent, ContractInstance { executable, storage } },
    /// base64: the WASM `wasm`, or the Stellar Asset Contract's executable when nil; `storage` maps a unit variant of the
    /// contract's DataKey (a one-symbol vector) to a contract address.
    private static func instanceEntry(_ contract: String, wasm: [UInt8]?, storage: [(String, String)] = []) throws -> String {
        var w = XDRWriter()
        w.uint32(6) // CONTRACT_DATA
        w.uint32(0) // ext
        w.uint32(1) // SC_ADDRESS_TYPE_CONTRACT
        w.raw(try StrKey.decode(.contract, contract))
        w.uint32(20) // SCV_LEDGER_KEY_CONTRACT_INSTANCE
        w.uint32(1) // PERSISTENT
        w.uint32(19) // SCV_CONTRACT_INSTANCE
        if let wasm {
            w.uint32(0) // CONTRACT_EXECUTABLE_WASM
            w.raw(wasm)
        } else {
            w.uint32(1) // CONTRACT_EXECUTABLE_STELLAR_ASSET
        }
        if storage.isEmpty {
            w.uint32(0) // no storage
        } else {
            w.uint32(1) // storage present
            w.uint32(UInt32(storage.count))
            for (name, address) in storage {
                w.uint32(16) // SCV_VEC
                w.uint32(1) // present
                w.uint32(1) // one element
                w.uint32(15) // SCV_SYMBOL
                w.variable(Array(name.utf8))
                w.uint32(18) // SCV_ADDRESS
                w.uint32(1) // SC_ADDRESS_TYPE_CONTRACT
                w.raw(try StrKey.decode(.contract, address))
            }
        }
        return Data(w.bytes).base64EncodedString()
    }

    /// The one ledger key a getLedgerEntries request asks for.
    private static func ledgerKey(_ body: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any], json["method"] as? String == "getLedgerEntries",
              let keys = (json["params"] as? [String: Any])?["keys"] as? [String], keys.count == 1 else { return nil }
        return keys[0]
    }
}

/// The settings a user chose, held on a step the server builds only during the run (PlanBindings.shown): a v2 launch
/// create behind a restore step, which the review couldn't compare with the form.
final class V2MidRunSettingsTests: XCTestCase {
    /// The plan [restore (built for the review), main (built by the server during the run)], run with `bindings`.
    private func runBehindRestore(_ main: V2Vector, intent: Intent? = nil, bindings: PlanBindings, pins: PinnedContracts? = nil) async throws -> (backend: FakePlanBackend, error: Error?) {
        let restore = try V2Vector.named("v2 restore of a launch token's data and code ok")
        let restored = try XCTUnwrap(restore.runtime?.keys.first)
        let pinned = try pins ?? main.pinned()
        let tokenHash = try XCTUnwrap(pinned.runtimeWasmHashes["launchTokenV2"])
        let built = intent ?? main.intent
        let plan = TestPlan.view([
            TestPlan.step("s1", "Restore", xdr: restore.envelope, intent: restore.intent),
            TestPlan.step("s2", "Main", stepKind: built.kind, maxFee: main.feePolicy.maxFee),
        ])
        let backend = FakePlanBackend(plan: plan, builds: ["s2": TestPlan.step("s2", "Main", xdr: main.envelope, intent: built)])
        var runner = PlanRunner(api: backend, user: main.user, pinned: pinned, inspector: ChainCode([restored: tokenHash]))
        let now = main.now
        runner.now = { Date(timeIntervalSince1970: now) }
        let key = try SharedVectors.user()
        do {
            try await runner.run(plan, limits: built.spend.compactMapValues(TxVerifier.units), bindings: bindings.everyClass(),
                                 fees: try PlanFees(plan: plan, pinned: pinned), signer: { key })
            return (backend, nil)
        } catch {
            return (backend, error)
        }
    }

    /// A v1 launch built during the run in place of the v2 one, showing the form's settings: refused before it is
    /// signed (v1's rule binds none of them), and the bindings name launchpad-v2 besides.
    func testAV1LaunchBuiltDuringTheRunIsRefused() async throws {
        let pins = try V2Vector.named("v2 launch create ok").pinned()
        let cases: [(String, String, [String: StellarJSON])] = [
            ("launch create ok without v2 pins", "launch_create", ["creatorFeeBps": .number(100)]),
        ]
        for (name, kind, fields) in cases {
            let v1 = try V2Vector.named(name, v2: false)
            let i = v1.intent
            let shown = Intent(kind: kind, summary: i.summary, spend: i.spend, receive: i.receive, calls: i.calls, display: fields)
            let fn = try XCTUnwrap(i.calls?.first?.fn)
            let run = try await runBehindRestore(v1, intent: shown, bindings: PlanBindings(shown: [kind: fields, fn: fields]), pins: pins)
            XCTAssertEqual(run.error as? PlanRunner.Failure, .refused(step: "Main", reason: "This generation no longer takes new launches."), name)
            let sent = await run.backend.submitted
            XCTAssertEqual(sent, ["s1"], name)
            // The bindings alone refuse it too: the call isn't to the pinned v2 contract.
            var check = PlanBindings.Check(PlanBindings(shown: [kind: fields, fn: fields]), user: v1.user, pinned: pins)
            XCTAssertThrowsError(try check.step(shown, spends: false, last: true)) {
                XCTAssertEqual($0 as? PlanBindings.Refusal, .settings(reason: "the transaction calls another contract than the one you reviewed"), name)
            }
        }
    }

    func testALaunchCreateBuiltDuringTheRunGoesOutOnlyWithTheFormsSettings() async throws {
        let create = try V2Vector.named("v2 launch create that uses the restored data ok")
        let fields: [String: StellarJSON] = ["recipient": .string(create.user), "snipeExempt": .string(""), "creatorFeeBps": .number(100),
                                             "holderSharing": .bool(true)]
        let ok = try await runBehindRestore(create, bindings: PlanBindings(shown: ["launch_create": fields, "launch": fields]))
        XCTAssertNil(ok.error)
        let changes: [(String, StellarJSON)] = [
            ("creatorFeeBps", .number(200)),
            ("holderSharing", .bool(false)),
            ("snipeExempt", .string("GBQ4BKDJ6A3ZDVHBMVQ2DLVBHNQSMJBAGG2RW4ZOGQN5QHTLRIXCEJXC")),
            ("recipient", .string("GBQ4BKDJ6A3ZDVHBMVQ2DLVBHNQSMJBAGG2RW4ZOGQN5QHTLRIXCEJXC")),
        ]
        for (key, value) in changes {
            var chosen = fields
            chosen[key] = value
            let refused = try await runBehindRestore(create, bindings: PlanBindings(shown: ["launch_create": chosen, "launch": chosen]))
            XCTAssertEqual(refused.error as? PlanRunner.Failure, .settingsNotConfirmed(step: "Main"), key)
            let sent = await refused.backend.submitted
            XCTAssertEqual(sent, ["s1"], key)
        }
    }
}

// ------------------------------------------------------------------------------------------------------ fakes

/// The code the chain runs, by contract, as the pinned RPC would answer it. Each contract outside the pins the runner
/// asks about is kept in `read`.
actor ChainCode: LaunchTokenInspecting {
    private let code: [String: String]
    private(set) var read: Set<String> = []

    init(_ code: [String: String]) { self.code = code }

    func launchTokens(among contracts: [String], pinned: PinnedContracts) async throws -> Set<String> {
        Set(try await wasmHashes(among: contracts, pinned: pinned).filter { $0.value == pinned.launchTokenWasmHash }.keys)
    }

    func wasmHashes(among contracts: [String], pinned: PinnedContracts) async throws -> [String: String] {
        let asked = Set(contracts).subtracting(pinned.allContracts)
        read.formUnion(asked)
        return code.filter { asked.contains($0.key) }
    }
}

/// One answer for every request, or a fake RPC's ledger entries, and every request taken with its body.
final class V2Stub: URLProtocol {
    private static let lock = NSLock()
    private static var respond: (Data?) -> Data = { _ in Data() }
    private static var taken: [(request: URLRequest, body: Data?)] = []

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [V2Stub.self]
        return URLSession(configuration: config)
    }()

    /// Answers `json` to every request.
    static func answer(_ json: String) {
        set { _ in Data(json.utf8) }
    }

    /// Answers getLedgerEntries with the entry each key has in `entries`, and none for another.
    static func rpc(_ entries: [String: String]) {
        set { body in
            let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let keys = ((json?["params"] as? [String: Any])?["keys"] as? [String]) ?? []
            let found = keys.compactMap { key in entries[key].map { ["key": key, "xdr": $0, "lastModifiedLedgerSeq": 1] as [String: Any] } }
            let answer: [String: Any] = ["jsonrpc": "2.0", "id": json?["id"] ?? 1, "result": ["entries": found, "latestLedger": 1]]
            return (try? JSONSerialization.data(withJSONObject: answer)) ?? Data()
        }
    }

    static func requests() -> [(request: URLRequest, body: Data?)] {
        lock.lock(); defer { lock.unlock() }
        return taken
    }

    private static func set(_ answer: @escaping (Data?) -> Data) {
        lock.lock(); defer { lock.unlock() }
        respond = answer
        taken = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = Self.read(request)
        Self.lock.lock()
        Self.taken.append((request, body))
        let answer = Self.respond(body)
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["content-type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// The body as sent: URLSession hands it to a protocol as a stream.
    private static func read(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

/// A v2 case of the shared verifier vectors (Tests/StellarCoreTests/Vectors/verifier.json, gen-vectors.ts), with the
/// pins it was judged with: its contracts, and v2's roles, runtime WASM hashes, durations and launch-fee bound as
/// gen-pinned.ts writes them into PinnedContracts.
struct V2Vector: Decodable {
    struct Fees: Decodable { let maxFee: String; let maxInclusionPerOp: String }
    struct V2: Decodable {
        struct Contracts: Decodable {
            let launchpadV2: String
            let lpLocker: String
            let execSoroswap: String
            let execAquarius: String?
        }
        struct Durations: Decodable { let launch: [String: UInt64] }
        let contracts: Contracts
        let runtimeWasmHashes: [String: String]
        let durations: Durations
        let maxLaunchFeeStroops: String
    }

    let name: String
    let envelope: String
    let intent: Intent
    let user: String
    let sponsor: String
    let allowed: [String]
    /// The pinned contracts by role, which decide what each may be called with.
    let roles: [String: [String]]
    let launchTokenWasmHash: String
    let feePolicy: Fees
    let v2: V2?
    let runtime: [String: String]?
    let now: Double

    /// The shared vector `name`; with `v2` (the default) one judged with v2's pins.
    static func named(_ name: String, v2: Bool = true) throws -> V2Vector {
        let all = try JSONDecoder().decode([V2Vector].self, from: Data(contentsOf: SharedVectors.directory.appendingPathComponent("verifier.json")))
        let vector = try XCTUnwrap(all.first { $0.name == name }, name)
        if v2 { XCTAssertNotNil(vector.v2, "\(name) has v2's pins") }
        return vector
    }

    func pinned() throws -> PinnedContracts {
        let fees = FeePolicy(maxFee: Int64(feePolicy.maxFee)!, maxInclusionFeePerOp: Int64(feePolicy.maxInclusionPerOp)!)
        let v2 = try XCTUnwrap(self.v2, name)
        let c = v2.contracts
        // The vector's roles, which decide what each contract may be called with, its contracts all listed.
        let pinnedHere = Set(allowed)
        var roles = self.roles.mapValues { $0.filter(pinnedHere.contains) }
        roles["all"] = allowed
        roles["launchpadV2"] = [c.launchpadV2]
        roles["lpLocker"] = [c.lpLocker]
        roles["execSoroswap"] = [c.execSoroswap]
        if let aquarius = c.execAquarius { roles["execAquarius"] = [aquarius] }
        func secs(_ set: [String: UInt64], _ key: String) throws -> UInt64 { try XCTUnwrap(set[key], "\(name): durations.\(key)") }
        let l = v2.durations.launch
        let durations = PinnedDurations(
            launch: .init(
                grace: try secs(l, "grace"), fallbackDelay: try secs(l, "fallback_delay"), rescueAdmin: try secs(l, "rescue_admin"),
                rescuePublic: try secs(l, "rescue_public"), lockedFallback: try secs(l, "locked_fallback"), takeoverDelay: try secs(l, "takeover_delay"),
                takeoverWindow: try secs(l, "takeover_window"), timelock: try secs(l, "timelock"), timelockWindow: try secs(l, "timelock_window"),
                harvestInterval: try secs(l, "harvest_interval")
            )
        )
        return PinnedContracts(
            network: .testnet, sponsor: sponsor, launchTokenWasmHash: launchTokenWasmHash, roles: roles, setupAsset: "", feePolicy: fees,
            runtimeWasmHashes: v2.runtimeWasmHashes, durations: durations, maxLaunchFeeStroops: try XCTUnwrap(Int64(v2.maxLaunchFeeStroops))
        )
    }
}

/// JSON as the fixtures compare it.
enum V2JSON {
    /// The key paths `original` holds a value at and `encoded` doesn't ("steps[].builtAt"); nulls hold none.
    static func dropped(_ original: Data, _ encoded: Data) throws -> [String] {
        try paths(JSONSerialization.jsonObject(with: original)).subtracting(paths(JSONSerialization.jsonObject(with: encoded))).sorted()
    }

    /// `value` encoded and read back as a JSON object; nil for nil.
    static func object<T: Encodable>(_ value: T?) throws -> NSDictionary? {
        guard let value else { return nil }
        return try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? NSDictionary
    }

    private static func paths(_ json: Any, _ prefix: String = "") -> Set<String> {
        var out = Set<String>()
        if let object = json as? [String: Any] {
            for (key, value) in object where !(value is NSNull) {
                let path = prefix.isEmpty ? key : prefix + "." + key
                out.insert(path)
                out.formUnion(paths(value, path))
            }
        } else if let array = json as? [Any] {
            for element in array { out.formUnion(paths(element, prefix + "[]")) }
        }
        return out
    }
}

/// The v2 API's answers, captured from backend/supabase/functions/_shared/launchpad_v2.ts against its unit
/// tests' fake chain (backend/tests/unit/launchpad_v2.test.ts): each function's return value as the API's json()
/// writes it. Addresses and WASM hashes are the fake's own.
enum V2Fixtures {
    /// The v2 block of /v1/economics: a QA venue that USDC is locked to.
    static let economics = #"""
        {
          "launchpad": {
            "contract": "CACAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAINCW",
            "generation": 2,
            "launchesEnabled": true,
            "whitelistEnabled": false,
            "supply": "10000000000000000",
            "feeBps": 100,
            "protocolShareBps": 5000,
            "maxCreatorFeeBps": 1000,
            "snipeSchedule": [9800, 2500, 300, 30],
            "snipeStepSecs": 5,
            "launchFee": {
              "asset": "XLM",
              "contract": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC",
              "amount": "100000000",
              "booked": true
            },
            "treasury": "GACQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKG7N",
            "locker": "CABAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAFNSZ",
            "venues": [
              {
                "id": 0,
                "kind": "Soroswap",
                "name": "Soroswap",
                "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
                "enabled": true,
                "feeFraction": 0
              },
              {
                "id": 2,
                "kind": "QaFail",
                "name": "the QA test venue",
                "executor": "CADAMBQGAYDAMBQGAYDAMBQGAYDAMBQGAYDAMBQGAYDAMBQGAYDAMSST",
                "enabled": true,
                "feeFraction": 0
              }
            ],
            "quotes": [
              {
                "asset": "XLM",
                "code": "XLM",
                "contract": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC",
                "phantom": "20000000000",
                "threshold": "43245553200",
                "enabled": true,
                "venuesAllowed": [],
                "fallbackVenue": 0,
                "venueLocked": false,
                "defaultVenue": 0,
                "terms": {
                  "supply": "10000000000000000",
                  "feeBps": 100,
                  "protocolShareBps": 5000,
                  "maxCreatorFeeBps": 1000,
                  "snipeSchedule": [9800, 2500, 300, 30],
                  "snipeStepSecs": 5,
                  "launchFee": "100000000",
                  "feeAsset": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC",
                  "quote": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC",
                  "phantom": "20000000000",
                  "threshold": "43245553200",
                  "venue": {
                    "id": 0,
                    "kind": "Soroswap",
                    "name": "Soroswap",
                    "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
                    "enabled": true,
                    "feeFraction": 0
                  },
                  "fallback": {
                    "id": 0,
                    "kind": "Soroswap",
                    "name": "Soroswap",
                    "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
                    "enabled": true,
                    "feeFraction": 0
                  },
                  "venueLocked": false,
                  "locker": "CABAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAFNSZ",
                  "tokenWasmHash": "0202020202020202020202020202020202020202020202020202020202020202",
                  "durations": {
                    "grace": 3600,
                    "fallbackDelay": 3600,
                    "rescueAdmin": 604800,
                    "rescuePublic": 2592000,
                    "lockedFallback": 86400,
                    "takeoverDelay": 259200,
                    "takeoverWindow": 259200,
                    "timelock": 172800,
                    "timelockWindow": 604800,
                    "harvestInterval": 3600
                  }
                }
              },
              {
                "asset": "USDC",
                "code": "USDC",
                "contract": "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA",
                "phantom": "200000000",
                "threshold": "432455532",
                "enabled": true,
                "venuesAllowed": [2],
                "fallbackVenue": 0,
                "venueLocked": true,
                "defaultVenue": 2,
                "terms": {
                  "supply": "10000000000000000",
                  "feeBps": 100,
                  "protocolShareBps": 5000,
                  "maxCreatorFeeBps": 1000,
                  "snipeSchedule": [9800, 2500, 300, 30],
                  "snipeStepSecs": 5,
                  "launchFee": "100000000",
                  "feeAsset": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC",
                  "quote": "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA",
                  "phantom": "200000000",
                  "threshold": "432455532",
                  "venue": {
                    "id": 2,
                    "kind": "QaFail",
                    "name": "the QA test venue",
                    "executor": "CADAMBQGAYDAMBQGAYDAMBQGAYDAMBQGAYDAMBQGAYDAMBQGAYDAMSST",
                    "enabled": true,
                    "feeFraction": 0
                  },
                  "fallback": {
                    "id": 0,
                    "kind": "Soroswap",
                    "name": "Soroswap",
                    "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
                    "enabled": true,
                    "feeFraction": 0
                  },
                  "venueLocked": true,
                  "locker": "CABAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAFNSZ",
                  "tokenWasmHash": "0202020202020202020202020202020202020202020202020202020202020202",
                  "durations": {
                    "grace": 3600,
                    "fallbackDelay": 3600,
                    "rescueAdmin": 604800,
                    "rescuePublic": 2592000,
                    "lockedFallback": 86400,
                    "takeoverDelay": 259200,
                    "takeoverWindow": 259200,
                    "timelock": 172800,
                    "timelockWindow": 604800,
                    "harvestInterval": 3600
                  }
                }
              }
            ],
            "durations": {
              "grace": 3600,
              "fallbackDelay": 3600,
              "rescueAdmin": 604800,
              "rescuePublic": 2592000,
              "lockedFallback": 86400,
              "takeoverDelay": 259200,
              "takeoverWindow": 259200,
              "timelock": 172800,
              "timelockWindow": 604800,
              "harvestInterval": 3600
            },
            "harvest": {
              "intervalSecs": 3600,
              "roundCapBps": 50,
              "harvestBps": 10000,
              "split": {"protocolBps": 5000, "creatorOrHoldersBps": 5000},
              "splitPinnedPerLaunch": true,
              "sides": ["quote", "token"],
              "holdersPaidIn": ["quote", "token"],
              "treasuryLaunchTokens": "held"
            },
            "exclusionFloor": {"minPoolTokens": "10000000000", "minPendingQuote": "1000000", "minPendingTokens": "10000000000"},
            "aquariusFloat": null
          }
        }
        """#

    /// The preview of an XLM launch from an account with subentries and an open offer selling XLM (V12).
    static let launchPreview = #"""
        {
          "quote": {"id": "XLM", "code": "XLM", "contract": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"},
          "venue": {
            "id": 0,
            "kind": "Soroswap",
            "name": "Soroswap",
            "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
            "enabled": true,
            "feeFraction": 0
          },
          "terms": {
            "supply": "10000000000000000",
            "feeBps": 100,
            "protocolShareBps": 5000,
            "maxCreatorFeeBps": 1000,
            "snipeSchedule": [9800, 2500, 300, 30],
            "snipeStepSecs": 5,
            "launchFee": "100000000",
            "feeAsset": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC",
            "quote": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC",
            "phantom": "20000000000",
            "threshold": "43245553200",
            "venue": {
              "id": 0,
              "kind": "Soroswap",
              "name": "Soroswap",
              "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
              "enabled": true,
              "feeFraction": 0
            },
            "fallback": {
              "id": 0,
              "kind": "Soroswap",
              "name": "Soroswap",
              "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
              "enabled": true,
              "feeFraction": 0
            },
            "venueLocked": false,
            "locker": "CABAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAFNSZ",
            "tokenWasmHash": "0202020202020202020202020202020202020202020202020202020202020202",
            "durations": {
              "grace": 3600,
              "fallbackDelay": 3600,
              "rescueAdmin": 604800,
              "rescuePublic": 2592000,
              "lockedFallback": 86400,
              "takeoverDelay": 259200,
              "takeoverWindow": 259200,
              "timelock": 172800,
              "timelockWindow": 604800,
              "harvestInterval": 3600
            }
          },
          "launchFee": {
            "asset": "XLM",
            "amount": "100000000",
            "booked": true,
            "to": "CACAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAINCW"
          },
          "xlm": {
            "balance": "1000000000",
            "minBalance": "30000000",
            "sellingLiabilities": "250000000",
            "launchFee": "100000000",
            "fees": "4650100",
            "buffer": "5000000",
            "spendable": "610349900"
          },
          "quoteBalance": "1000000000",
          "maxInitialBuy": "610349900",
          "shortfall": null
        }
        """#

    /// The preview from 5 XLM: short before any buy.
    static let launchPreviewShort = #"""
        {
          "quote": {"id": "XLM", "code": "XLM", "contract": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"},
          "venue": {
            "id": 0,
            "kind": "Soroswap",
            "name": "Soroswap",
            "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
            "enabled": true,
            "feeFraction": 0
          },
          "terms": {
            "supply": "10000000000000000",
            "feeBps": 100,
            "protocolShareBps": 5000,
            "maxCreatorFeeBps": 1000,
            "snipeSchedule": [9800, 2500, 300, 30],
            "snipeStepSecs": 5,
            "launchFee": "100000000",
            "feeAsset": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC",
            "quote": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC",
            "phantom": "20000000000",
            "threshold": "43245553200",
            "venue": {
              "id": 0,
              "kind": "Soroswap",
              "name": "Soroswap",
              "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
              "enabled": true,
              "feeFraction": 0
            },
            "fallback": {
              "id": 0,
              "kind": "Soroswap",
              "name": "Soroswap",
              "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
              "enabled": true,
              "feeFraction": 0
            },
            "venueLocked": false,
            "locker": "CABAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAFNSZ",
            "tokenWasmHash": "0202020202020202020202020202020202020202020202020202020202020202",
            "durations": {
              "grace": 3600,
              "fallbackDelay": 3600,
              "rescueAdmin": 604800,
              "rescuePublic": 2592000,
              "lockedFallback": 86400,
              "takeoverDelay": 259200,
              "takeoverWindow": 259200,
              "timelock": 172800,
              "timelockWindow": 604800,
              "harvestInterval": 3600
            }
          },
          "launchFee": {
            "asset": "XLM",
            "amount": "100000000",
            "booked": true,
            "to": "CACAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAINCW"
          },
          "xlm": {
            "balance": "50000000",
            "minBalance": "10000000",
            "sellingLiabilities": "0",
            "launchFee": "100000000",
            "fees": "4650100",
            "buffer": "5000000",
            "spendable": "-69650100"
          },
          "quoteBalance": "50000000",
          "maxInitialBuy": "0",
          "shortfall": "69650100"
        }
        """#

    /// Stuck two hours after a recorded LiquidityTooLow: the fallback open from fallbackAt (testnet-qa).
    static let launchStateStuck = #"""
        {
          "status": {
            "token": "CAKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBJRD5",
            "phase": "completed",
            "completedAt": "2026-10-15T11:32:36.000Z",
            "stuck": true,
            "stuckSince": "2026-10-15T12:32:36.000Z",
            "markStuckAt": "2026-10-15T12:32:36.000Z",
            "fallbackAt": "2026-10-15T13:32:36.000Z",
            "rescueAdminAt": "2026-10-22T12:32:36.000Z",
            "rescuePublicAt": "2026-11-14T12:32:36.000Z",
            "venue": {
              "id": 0,
              "kind": "Soroswap",
              "name": "Soroswap",
              "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
              "enabled": true,
              "feeFraction": 0
            },
            "fallback": {
              "id": 0,
              "kind": "Soroswap",
              "name": "Soroswap",
              "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
              "enabled": true,
              "feeFraction": 0
            },
            "venueLocked": false,
            "fallbackAllowed": false,
            "pool": null,
            "graduatedVenue": null,
            "refund": null,
            "failure": {"origin": 3, "code": 10304, "name": "LiquidityTooLow", "contract": "exec-soroswap", "source": "recorded"},
            "actions": {
              "buy": false,
              "sell": false,
              "graduate": true,
              "graduateFallback": true,
              "markStuck": false,
              "rescue": false,
              "refund": false
            }
          },
          "quote": {"id": "XLM", "code": "XLM", "contract": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"},
          "recipient": "GCFIRY65OQE7DFP5KLNS2PF2LVZMUZYJX4OZIEQ36N2IQANUB5XVYOJR",
          "pendingTakeover": null,
          "creatorFees": "3900000",
          "rewards": {
            "sharing": true,
            "eligible": "5000000000000000",
            "queuedQuote": "10000",
            "queuedToken": "0",
            "releasableFromLedger": 5300200,
            "pendingQuote": "0",
            "pendingToken": "0"
          },
          "you": {"isRecipient": true, "creatorOwed": "0"}
        }
        """#

    /// A venue-locked launch stuck on the QA venue: the fallback waits for lockedFallback (testnet-qa).
    static let launchStateVenueLocked = #"""
        {
          "status": {
            "token": "CAKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBJRD5",
            "phase": "completed",
            "completedAt": "2026-10-15T11:32:36.000Z",
            "stuck": true,
            "stuckSince": "2026-10-15T12:32:36.000Z",
            "markStuckAt": "2026-10-15T12:32:36.000Z",
            "fallbackAt": "2026-10-16T12:32:36.000Z",
            "rescueAdminAt": "2026-10-22T12:32:36.000Z",
            "rescuePublicAt": "2026-11-14T12:32:36.000Z",
            "venue": {
              "id": 2,
              "kind": "QaFail",
              "name": "the QA test venue",
              "executor": "CADAMBQGAYDAMBQGAYDAMBQGAYDAMBQGAYDAMBQGAYDAMBQGAYDAMSST",
              "enabled": true,
              "feeFraction": 0
            },
            "fallback": {
              "id": 0,
              "kind": "Soroswap",
              "name": "Soroswap",
              "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
              "enabled": true,
              "feeFraction": 0
            },
            "venueLocked": true,
            "fallbackAllowed": false,
            "pool": null,
            "graduatedVenue": null,
            "refund": null,
            "failure": {"origin": 5, "code": 10502, "name": "ForcedFailure", "contract": "qa-exec-fail", "source": "simulated"},
            "actions": {
              "buy": false,
              "sell": false,
              "graduate": true,
              "graduateFallback": false,
              "markStuck": false,
              "rescue": false,
              "refund": false
            }
          },
          "quote": {"id": "USDC", "code": "USDC", "contract": "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA"},
          "recipient": "GCFIRY65OQE7DFP5KLNS2PF2LVZMUZYJX4OZIEQ36N2IQANUB5XVYOJR",
          "pendingTakeover": null,
          "creatorFees": "0",
          "rewards": {
            "sharing": true,
            "eligible": "5000000000000000",
            "queuedQuote": "0",
            "queuedToken": "0",
            "releasableFromLedger": null,
            "pendingQuote": null,
            "pendingToken": null
          },
          "you": null
        }
        """#

    /// Rescued: refunds at one fixed rate (testnet-qa).
    static let launchStateRescued = #"""
        {
          "status": {
            "token": "CAKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBJRD5",
            "phase": "rescued",
            "completedAt": "2026-09-13T14:32:36.000Z",
            "stuck": false,
            "stuckSince": "2026-09-14T14:32:36.000Z",
            "markStuckAt": null,
            "fallbackAt": null,
            "rescueAdminAt": null,
            "rescuePublicAt": null,
            "venue": {
              "id": 0,
              "kind": "Soroswap",
              "name": "Soroswap",
              "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
              "enabled": true,
              "feeFraction": 0
            },
            "fallback": {
              "id": 0,
              "kind": "Soroswap",
              "name": "Soroswap",
              "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
              "enabled": true,
              "feeFraction": 0
            },
            "venueLocked": false,
            "fallbackAllowed": false,
            "pool": null,
            "graduatedVenue": null,
            "refund": {"quote": "432455532", "supply": "9000000000000000", "refunded": "1000", "rate": "0.000000048050614666"},
            "failure": null,
            "actions": {
              "buy": false,
              "sell": false,
              "graduate": false,
              "graduateFallback": false,
              "markStuck": false,
              "rescue": false,
              "refund": true
            }
          },
          "quote": {"id": "XLM", "code": "XLM", "contract": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"},
          "recipient": "GCFIRY65OQE7DFP5KLNS2PF2LVZMUZYJX4OZIEQ36N2IQANUB5XVYOJR",
          "pendingTakeover": null,
          "creatorFees": "0",
          "rewards": {
            "sharing": true,
            "eligible": "5000000000000000",
            "queuedQuote": "0",
            "queuedToken": "0",
            "releasableFromLedger": null,
            "pendingQuote": "0",
            "pendingToken": "0"
          },
          "you": {"isRecipient": true, "creatorOwed": "0"}
        }
        """#

    /// Graduated, with rewards in both assets, an open takeover and owed fees.
    static let launchStateGraduated = #"""
        {
          "name": "E2E Cat",
          "symbol": "ECAT",
          "status": {
            "token": "CAKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBJRD5",
            "phase": "graduated",
            "completedAt": "2026-10-15T12:32:36.000Z",
            "stuck": false,
            "stuckSince": null,
            "markStuckAt": null,
            "fallbackAt": null,
            "rescueAdminAt": null,
            "rescuePublicAt": null,
            "venue": {
              "id": 0,
              "kind": "Soroswap",
              "name": "Soroswap",
              "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
              "enabled": true,
              "feeFraction": 0
            },
            "fallback": {
              "id": 0,
              "kind": "Soroswap",
              "name": "Soroswap",
              "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
              "enabled": true,
              "feeFraction": 0
            },
            "venueLocked": false,
            "fallbackAllowed": false,
            "pool": "CAKRKFIVCUKRKFIVCUKRKFIVCUKRKFIVCUKRKFIVCUKRKFIVCUKRK637",
            "graduatedVenue": {
              "id": 0,
              "kind": "Soroswap",
              "name": "Soroswap",
              "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
              "enabled": true,
              "feeFraction": 0
            },
            "refund": null,
            "failure": null,
            "actions": {
              "buy": false,
              "sell": false,
              "graduate": false,
              "graduateFallback": false,
              "markStuck": false,
              "rescue": false,
              "refund": false
            }
          },
          "quote": {"id": "XLM", "code": "XLM", "contract": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"},
          "recipient": "GDWUSKGGFDI4FRXK5EBTRECZSVQSSWJHHJOGH6JWG3AUMFFMQ435DIAG",
          "pendingTakeover": {
            "new": "GAFQWCYLBMFQWCYLBMFQWCYLBMFQWCYLBMFQWCYLBMFQWCYLBMFQWYPX",
            "effectiveAt": "2026-10-15T14:31:36.000Z",
            "expiresAt": "2026-10-15T15:32:36.000Z",
            "state": "open"
          },
          "creatorFees": "3900000",
          "rewards": {
            "sharing": true,
            "eligible": "5000000000000000",
            "queuedQuote": "10000",
            "queuedToken": "0",
            "releasableFromLedger": 5300200,
            "pendingQuote": "250000",
            "pendingToken": "7000000000"
          },
          "you": {"isRecipient": false, "creatorOwed": "1200000", "balance": "41000000000000"}
        }
        """#

    /// A rescued launch's refund quote.
    static let launchQuoteRefund = #"""
        {"side": "refund", "quoteOut": "48050", "fees": "0", "rate": "0.000000048050614666"}
        """#

    /// A curve buy's quote.
    static let launchQuoteBuy = #"""
        {
          "side": "buy",
          "used": "500000000",
          "tokensOut": "11952000000000",
          "fees": "2000000",
          "baseFee": "1000000",
          "creatorFee": "1000000",
          "snipeFee": "0",
          "refund": "0"
        }
        """#

    /// Create: the 10 XLM fee and the first buy, the terms by value in the intent.
    static let launchPlanCreate = #"""
        {
          "planId": "5b0d7f8e-1c2a-4e3b-9f6d-000000000013",
          "kind": "launch_create",
          "expiresAt": "2026-10-15T14:47:36.511Z",
          "steps": [
            {
              "id": "s1",
              "label": "Launch ECAT on Soroswap",
              "status": "built",
              "intent": {
                "kind": "launch_create",
                "summary": "Launch ECAT on Soroswap for a 10 XLM fee and buy with 50 XLM",
                "spend": {"CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC": "600000000"},
                "receive": {"CALBMFQWCYLBMFQWCYLBMFQWCYLBMFQWCYLBMFQWCYLBMFQWCYLBNOTY": "11880000000000"},
                "calls": [{"contract": "CACAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAINCW", "fn": "launch"}],
                "display": {
                  "generation": 2,
                  "token": "CALBMFQWCYLBMFQWCYLBMFQWCYLBMFQWCYLBMFQWCYLBMFQWCYLBNOTY",
                  "name": "E2E Cat",
                  "symbol": "ECAT",
                  "quote": "XLM",
                  "quoteContract": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC",
                  "initialBuy": "500000000",
                  "minOut": "11880000000000",
                  "launchFee": "100000000",
                  "launchFeeAsset": "XLM",
                  "launchFeeTo": "CACAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAINCW",
                  "launchFeeBooked": true,
                  "venue": "Soroswap",
                  "venueId": 0,
                  "venueKind": "Soroswap",
                  "fallbackVenue": "Soroswap",
                  "fallbackVenueId": 0,
                  "venueLocked": false,
                  "holderSharing": true,
                  "recipient": "GCFIRY65OQE7DFP5KLNS2PF2LVZMUZYJX4OZIEQ36N2IQANUB5XVYOJR",
                  "exemptCount": 1,
                  "creatorFeeBps": 100,
                  "feeBps": 100,
                  "protocolShareBps": 5000,
                  "maxCreatorFeeBps": 1000,
                  "supply": "10000000000000000",
                  "phantom": "20000000000",
                  "threshold": "43245553200",
                  "snipeSchedule": "9800,2500,300,30",
                  "snipeStepSecs": 5,
                  "locker": "CABAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAFNSZ",
                  "tokenWasmHash": "0202020202020202020202020202020202020202020202020202020202020202",
                  "grace": 3600,
                  "fallbackDelay": 3600,
                  "rescueAdmin": 604800,
                  "rescuePublic": 2592000,
                  "lockedFallback": 86400,
                  "takeoverDelay": 259200,
                  "takeoverWindow": 259200,
                  "timelock": 172800,
                  "timelockWindow": 604800,
                  "harvestInterval": 3600
                },
                "terms": {
                  "supply": "10000000000000000",
                  "feeBps": 100,
                  "protocolShareBps": 5000,
                  "maxCreatorFeeBps": 1000,
                  "snipeSchedule": [9800, 2500, 300, 30],
                  "snipeStepSecs": 5,
                  "launchFee": "100000000",
                  "feeAsset": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC",
                  "quote": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC",
                  "phantom": "20000000000",
                  "threshold": "43245553200",
                  "venue": {
                    "id": 0,
                    "kind": "Soroswap",
                    "name": "Soroswap",
                    "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
                    "enabled": true,
                    "feeFraction": 0
                  },
                  "fallback": {
                    "id": 0,
                    "kind": "Soroswap",
                    "name": "Soroswap",
                    "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526",
                    "enabled": true,
                    "feeFraction": 0
                  },
                  "venueLocked": false,
                  "locker": "CABAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAFNSZ",
                  "tokenWasmHash": "0202020202020202020202020202020202020202020202020202020202020202",
                  "durations": {
                    "grace": 3600,
                    "fallbackDelay": 3600,
                    "rescueAdmin": 604800,
                    "rescuePublic": 2592000,
                    "lockedFallback": 86400,
                    "takeoverDelay": 259200,
                    "takeoverWindow": 259200,
                    "timelock": 172800,
                    "timelockWindow": 604800,
                    "harvestInterval": 3600
                  }
                }
              },
              "xdr": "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",
              "hash": "10167abbe06722d58c5bc018c7971b4760a4e1767e5f0a0b13d087d786167783",
              "builtAt": "2026-10-15T14:32:36.511Z",
              "stepKind": "launch_create",
              "maxFee": "4650100",
              "feePayer": "user",
              "sponsorReason": null,
              "reserveDelta": 0
            }
          ],
          "fees": {"userMax": "4650100", "sponsored": false, "newReserves": 0}
        }
        """#

    /// A recipient change on a graduated launch without sharing: the harvest first, and the backlog (V7).
    static let launchPlanRecipient = #"""
        {
          "planId": "5b0d7f8e-1c2a-4e3b-9f6d-000000000013",
          "kind": "launch_recipient_transfer",
          "expiresAt": "2026-10-15T14:47:36.537Z",
          "steps": [
            {
              "id": "s1",
              "label": "Collect ECAT's pool fees first",
              "status": "built",
              "intent": {
                "kind": "launch_harvest",
                "summary": "Collect ECAT's pool fees before its fee recipient changes",
                "spend": {},
                "calls": [{"contract": "CABAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAFNSZ", "fn": "harvest"}],
                "display": {
                  "generation": 2,
                  "token": "CAKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBJRD5",
                  "symbol": "ECAT",
                  "quote": "XLM",
                  "pool": "CAKRKFIVCUKRKFIVCUKRKFIVCUKRKFIVCUKRKFIVCUKRKFIVCUKRK637",
                  "estQuote": "4997",
                  "estToken": "19988",
                  "protocolShareBps": 5000,
                  "holderSharing": false
                }
              },
              "xdr": "AAAAAgAAAACKiOPddAnxlf1S2y08ul1yymcJvx2UEhvzdIgBtA9vXABG9HQAToEGAAAAAwAAAAEAAAAAAAAAAAAAAABq0OZcAAAAAAAAAAEAAAAAAAAAGAAAAAAAAAABAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIAAAAHaGFydmVzdAAAAAABAAAAEgAAAAEVFRUVFRUVFRUVFRUVFRUVFRUVFRUVFRUVFRUVFRUVFQAAAAAAAAABAAAAAAAAAAAAAAAAABSZcAAACJgAAAiYAAAAAABG9BAAAAAA",
              "hash": "0479f629166f65e4eb0ebb6f473180f3772273cb0579b42e7134c50cadd32890",
              "builtAt": "2026-10-15T14:32:36.537Z",
              "maxFee": "4650100",
              "feePayer": "user",
              "sponsorReason": null,
              "reserveDelta": 0
            },
            {
              "id": "s2",
              "label": "Hand ECAT's creator fees to GDWU…DIAG",
              "status": "pending",
              "maxFee": "30000000",
              "feePayer": "user",
              "sponsorReason": null,
              "reserveDelta": 0
            }
          ],
          "fees": {"userMax": "34650100", "sponsored": false, "newReserves": 0},
          "harvestBacklog": {
            "residualQuote": "22251",
            "residualToken": "89005",
            "growthQuote": "44502",
            "growthToken": "178010",
            "roundsToDrain": 10,
            "nextHarvestAt": "2026-10-15T15:32:36.000Z",
            "drainedBy": "2026-10-16T00:32:36.000Z"
          }
        }
        """#

    /// A refund: the tokens burned at the fixed rate.
    static let launchPlanRefund = #"""
        {
          "planId": "5b0d7f8e-1c2a-4e3b-9f6d-000000000013",
          "kind": "launch_refund",
          "expiresAt": "2026-10-15T14:47:36.468Z",
          "steps": [
            {
              "id": "s1",
              "label": "Refund ECAT",
              "status": "built",
              "intent": {
                "kind": "launch_refund",
                "summary": "Refund: 0.004805 XLM for 100000 ECAT, no fees",
                "spend": {"CAKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBJRD5": "1000000000000"},
                "calls": [{"contract": "CACAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAINCW", "fn": "refund"}],
                "display": {
                  "generation": 2,
                  "token": "CAKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBJRD5",
                  "symbol": "ECAT",
                  "quote": "XLM",
                  "amount": "1000000000000",
                  "quoteOut": "48050",
                  "rate": "0.000000048050614666",
                  "burned": true,
                  "fees": "0"
                }
              },
              "xdr": "AAAAAgAAAACKiOPddAnxlf1S2y08ul1yymcJvx2UEhvzdIgBtA9vXABG9HQAToEGAAAAAwAAAAEAAAAAAAAAAAAAAABq0OZcAAAAAAAAAAEAAAAAAAAAGAAAAAAAAAABBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQAAAAGcmVmdW5kAAAAAAADAAAAEgAAAAAAAAAAiojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1wAAAASAAAAARQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUAAAACgAAAAAAAAAAAAAA6NSlEAAAAAABAAAAAAAAAAAAAAABBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQAAAAGcmVmdW5kAAAAAAADAAAAEgAAAAAAAAAAiojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1wAAAASAAAAARQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUAAAACgAAAAAAAAAAAAAA6NSlEAAAAAABAAAAAAAAAAEUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFAAAAARidXJuAAAAAgAAABIAAAAAAAAAAIqI4910CfGV/VLbLTy6XXLKZwm/HZQSG/N0iAG0D29cAAAACgAAAAAAAAAAAAAA6NSlEAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAUmXAAAAiYAAAImAAAAAAARvQQAAAAAA==",
              "hash": "34f9c3c75769f810ba0e4600e24934c7efb2ff3a98b1a1f4a57c0a318fca470f",
              "builtAt": "2026-10-15T14:32:36.467Z",
              "maxFee": "4650100",
              "feePayer": "user",
              "sponsorReason": null,
              "reserveDelta": 0
            }
          ],
          "fees": {"userMax": "4650100", "sponsored": false, "newReserves": 0}
        }
        """#
}

/// A fee recipient change is bound by function and by token (`PlanBindings.calls`), each call at most once: the change
/// of the launch the user is on, and at most one collection of that launch's pool fees. Any other call (another
/// launch's change, a claim, a graduation, a second harvest) is refused before it is signed, under `.unchecked` too.
final class V2RecipientBindingTests: XCTestCase {
    /// The vector's transaction and the addresses its one call names, by position.
    private func call(_ name: String) throws -> (tx: Transaction, args: [String?], pinned: PinnedContracts) {
        let vector = try V2Vector.named(name)
        let tx = try TransactionEnvelope(base64: vector.envelope).transaction
        guard case let .invokeHostFunction(fn, _)? = tx.operations.first?.body, case let .invokeContract(call) = fn else {
            throw XCTSkip("\(name) makes no call")
        }
        return (tx, call.args.map(\.addressString), try vector.pinned())
    }

    func testARecipientChangeSignsOnlyItsOwnLaunchsCallsOnce() throws {
        let transfer = try call("v2 recipient transfer ok")
        let execute = try call("v2 execute recipient change ok")
        let cancel = try call("v2 recipient cancel ok")
        let harvest = try call("v2 harvest ok")
        let claim = try call("v2 claim creator fees ok")
        let token = try XCTUnwrap(transfer.args[0])
        let to = try XCTUnwrap(transfer.args[1])
        let pool = try XCTUnwrap(harvest.args[0])
        let pinned = transfer.pinned
        let collect = PlanBindings.Call(role: "lpLocker", fn: "harvest", args: [0: pool])
        func check(_ calls: [PlanBindings.Call], _ steps: [(tx: Transaction, args: [String?], pinned: PinnedContracts)], destination: PlanBindings.Destination = .own) throws {
            var check = PlanBindings.Check(PlanBindings(destination: destination, classes: Set(FeeClass.allCases), calls: calls), user: "", pinned: pinned)
            for step in steps { try check.transaction(step.tx, feeClass: TxVerifier(user: "", pinned: pinned).feeClass(step.tx)) }
        }
        let transferring = [PlanBindings.Call(role: "launchpadV2", fn: "transfer_creator_fee_recipient", args: [0: token, 1: to]), collect]
        XCTAssertNoThrow(try check(transferring, [harvest, transfer]))
        XCTAssertThrowsError(try check(transferring, [harvest, harvest, transfer]), "a second harvest")
        XCTAssertThrowsError(try check(transferring, [claim]), "a claim")
        XCTAssertThrowsError(try check(transferring, [execute]), "another change than the one confirmed")
        let elsewhere = [PlanBindings.Call(role: "launchpadV2", fn: "transfer_creator_fee_recipient", args: [0: token, 1: pool]), collect]
        XCTAssertThrowsError(try check(elsewhere, [transfer]), "to another address than the typed one")
        let otherLaunch = [PlanBindings.Call(role: "launchpadV2", fn: "transfer_creator_fee_recipient", args: [0: pool, 1: to])]
        XCTAssertThrowsError(try check(otherLaunch, [transfer]), "another launch's role")
        let otherPool = [PlanBindings.Call(role: "lpLocker", fn: "harvest", args: [0: token])]
        XCTAssertThrowsError(try check(otherPool, [harvest]), "another pool's fees")

        // An apply, by anyone, of the launch's pending change: under `.unchecked`, only that call and the harvest.
        let executeToken = try XCTUnwrap(execute.args[0])
        let applying = [PlanBindings.Call(role: "launchpadV2", fn: "execute_recipient_change", args: [0: executeToken]), collect]
        XCTAssertNoThrow(try check(applying, [harvest, execute], destination: .unchecked))
        XCTAssertThrowsError(try check(applying, [transfer], destination: .unchecked), "a transfer handing the role away")
        XCTAssertThrowsError(try check(applying, [claim], destination: .unchecked))
        // A veto: the launch's cancel as the user, and nothing else.
        let cancelToken = try XCTUnwrap(cancel.args[0])
        let caller = try XCTUnwrap(cancel.args[1])
        let vetoing = [PlanBindings.Call(role: "launchpadV2", fn: "cancel_recipient_change", args: [0: cancelToken, 1: caller])]
        XCTAssertNoThrow(try check(vetoing, [cancel]))
        XCTAssertThrowsError(try check(vetoing, [harvest]))
        XCTAssertThrowsError(try check(vetoing, [cancel, cancel]), "once")
    }

    /// A pool fee collection is its own fee class, not a graduation's: a recipient change can't carry graduations at
    /// their ceiling.
    func testAHarvestIsItsOwnClass() throws {
        let harvest = try call("v2 harvest ok")
        XCTAssertEqual(TxVerifier(user: "", pinned: harvest.pinned).feeClass(harvest.tx), .launchHarvest)
        XCTAssertEqual(FeeClass.of(stepKind: "launch_v2_harvest"), .launchHarvest)
        XCTAssertLessThan(FeePolicy.mainnetCeilings.cap(.launchHarvest).maxFee, FeePolicy.mainnetCeilings.cap(.launchGraduate).maxFee)
    }
}
