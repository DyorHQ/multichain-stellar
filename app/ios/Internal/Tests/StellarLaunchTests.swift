// The Stellar launch page and Create (docs/DESIGN-stellar-parity.md §8.10.2, §8.10.3; docs/DESIGN-stellar-contracts-v2.md
// §21): the phase each v2 status reads as, the holders' minimum and its footnote, the price chart's points (no stray
// one, another account's trade moving it within one read) and its distinct time labels, the page reading its coin again
// every 20 s, a new coin's page waiting for its row, its ticket needing only launchpad v2's state (the ticker, the coins
// held) beside a page read that may hang, a decimal comma, Swap offered for a short USDC buy, Home opening a coin on its
// launch page, the create screen's name, description, links,
// ticker, XLM shortage, preview (read again for another account or once XLM is added), Advanced's footer and durations,
// Done opening the new coin's page, actions waiting for the coin's row, no phase shown before anything is read, a retired
// launch known from its row, and the source rules the Lite launch screens keep.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import XCTest

@MainActor
final class StellarLaunchTests: XCTestCase {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private static let soroswap = #"{"id": 0, "kind": "Soroswap", "name": "Soroswap", "executor": "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526", "enabled": true, "feeFraction": 0}"#

    /// launchpad-v2's `status` for a launch in `phase`, delayed or not, its graduation open or not.
    private func status(_ phase: String, stuck: Bool = false, graduate: Bool = false) throws -> StellarLaunchStatusV2 {
        try decode(StellarLaunchStatusV2.self, Self.statusJSON(phase, stuck: stuck, graduate: graduate))
    }

    private static func statusJSON(_ phase: String, stuck: Bool = false, graduate: Bool = false) -> String {
        """
        {"token": "CAKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBJRD5", "phase": "\(phase)", "completedAt": null, "stuck": \(stuck),
         "stuckSince": null, "markStuckAt": null, "fallbackAt": null, "rescueAdminAt": null, "rescuePublicAt": null,
         "venue": \(soroswap), "fallback": \(soroswap), "venueLocked": false, "fallbackAllowed": false, "pool": null,
         "graduatedVenue": null, "refund": null, "failure": null,
         "actions": {"buy": false, "sell": false, "graduate": \(graduate), "graduateFallback": false, "markStuck": false, "rescue": false, "refund": false}}
        """
    }

    /// launchpad-v2's terms for an XLM launch on Soroswap, venue-locked or not.
    private static func terms(venueLocked: Bool = false, fallbackDelay: Int = 3600, lockedFallback: Int = 86400) -> String {
        """
        {"supply": "10000000000000000", "feeBps": 100, "protocolShareBps": 5000, "maxCreatorFeeBps": 1000, "snipeSchedule": [9800],
         "snipeStepSecs": 5, "launchFee": "100000000", "feeAsset": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC",
         "quote": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC", "phantom": "20000000000", "threshold": "43245553200",
         "venue": \(soroswap), "fallback": \(soroswap), "venueLocked": \(venueLocked),
         "locker": "CABAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAFNSZ", "tokenWasmHash": "02",
         "durations": {"grace": 3600, "fallbackDelay": \(fallbackDelay), "rescueAdmin": 604800, "rescuePublic": 2592000, "lockedFallback": \(lockedFallback),
                       "takeoverDelay": 259200, "takeoverWindow": 259200, "timelock": 172800, "timelockWindow": 604800, "harvestInterval": 3600}}
        """
    }

    // MARK: - The launch page

    /// A curve buy's Max and its shortfall are one figure (`buyLimit`), from the kind the buy is built as (launchpad v2's
    /// buy): the two never disagree on what the account can spend.
    func testABuysMaxAndShortfallKeepTheSameKindsFee() {
        XCTAssertEqual(StellarLaunchDetailView.buyStepKind, "launch_v2_buy")
        XCTAssertNotNil(StellarFeeDefaults.estimate(StellarLaunchDetailView.buyStepKind))
        var asked: [String] = []
        let xlm = StellarLaunchDetailView.buyLimit(quoteIsXLM: true, quoteID: "CQUOTE") { asset, kind in
            asked.append("\(asset) \(kind)")
            return 42
        }
        let other = StellarLaunchDetailView.buyLimit(quoteIsXLM: false, quoteID: "CQUOTE") { asset, kind in
            asked.append("\(asset) \(kind)")
            return 7
        }
        XCTAssertEqual([xlm, other], [42, 7])
        XCTAssertEqual(asked, ["XLM launch_v2_buy", "CQUOTE launch_v2_buy"])
    }

    func testEachV2PhaseReadsAsMonadsSections() throws {
        XCTAssertEqual(StellarLaunchDetailView.phase(try status("curve"), coin: nil), .bonding)
        XCTAssertEqual(StellarLaunchDetailView.phase(try status("completed"), coin: nil), .graduating)
        XCTAssertEqual(StellarLaunchDetailView.phase(try status("completed", stuck: true), coin: nil), .delayed)
        XCTAssertEqual(StellarLaunchDetailView.phase(try status("graduated"), coin: nil), .graduated)
        XCTAssertEqual(StellarLaunchDetailView.phase(try status("rescued"), coin: nil), .refund, "a rescued launch is in refund mode")
        XCTAssertNil(StellarLaunchDetailView.phase(nil, coin: nil), "neither read yet: no phase, ticket or graduation shown as fact")
    }

    /// A launch's board row: on its curve, full, or graduated, on launchpad `generation`.
    private func row(completed: Bool = false, graduated: Bool = false, generation: Int? = 2) throws -> StellarLaunch {
        try decode(StellarLaunch.self, """
            {"token": "CAKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBJRD5", "creator": "GCFIRY65OQE7DFP5KLNS2PF2LVZMUZYJX4OZIEQ36N2IQANUB5XVYOJR",
             "quote": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC", "name": "E2E Cat", "symbol": "ECAT", "uri": "",
             "supply": "10000000000000000", "quoteReserve": "0", "tokenReserve": "0", "realQuote": "0", "threshold": "43245553200",
             "progress": 0, "completed": \(completed), "graduated": \(graduated), "volume": "0", "trades": 0, "createdAt": "2026-10-15T10:00:00Z",
             "generation": \(generation.map(String.init) ?? "null")}
            """)
    }

    func testARowReadBeforeTheStateGivesItsPhase() throws {
        XCTAssertEqual(StellarLaunchDetailView.phase(nil, coin: try row()), .bonding)
        XCTAssertEqual(StellarLaunchDetailView.phase(nil, coin: try row(completed: true)), .graduating)
        XCTAssertEqual(StellarLaunchDetailView.phase(nil, coin: try row(completed: true, graduated: true)), .graduated)
        XCTAssertEqual(StellarLaunchDetailView.phase(try status("rescued"), coin: try row(completed: true)), .refund, "the state, once read, says")
    }

    func testARetiredLaunchIsKnownFromItsRowOrOnceTheStateIsRead() throws {
        typealias Page = StellarLaunchDetailView
        XCTAssertTrue(Page.isRetired(generation: 1, stateRead: false, state: nil), "the row's generation says before the state is read")
        XCTAssertFalse(Page.isRetired(generation: 2, stateRead: true, state: nil))
        XCTAssertFalse(Page.isRetired(generation: nil, stateRead: false, state: nil), "unread, or its read failed: not known, so not v1's")
        XCTAssertTrue(Page.isRetired(generation: nil, stateRead: true, state: nil), "launchpad v2 doesn't know it")
    }

    func testGraduateWaitsForLaunchpadV2sState() throws {
        typealias Page = StellarLaunchDetailView
        XCTAssertFalse(Page.offersGraduate(retired: false, status: nil), "the state unread or its read failed: v1 or v2 isn't known")
        XCTAssertFalse(Page.offersGraduate(retired: false, status: try status("completed")), "v2 says its graduation isn't open")
        XCTAssertTrue(Page.offersGraduate(retired: false, status: try status("completed", graduate: true)))
        XCTAssertTrue(Page.offersGraduate(retired: true, status: nil), "a retired launch graduates on v1")
    }

    func testHoldersShowAMinimumWithItsFootnoteWhenIncomplete() {
        let incomplete = StellarLaunchDetailView.holders(5, complete: false)
        XCTAssertEqual(incomplete.text, "5+")
        XCTAssertTrue(incomplete.incomplete, "the footnote says there may be more holders")
        let complete = StellarLaunchDetailView.holders(5, complete: true)
        XCTAssertEqual(complete.text, "5")
        XCTAssertFalse(complete.incomplete)
        let unread = StellarLaunchDetailView.holders(nil, complete: false)
        XCTAssertEqual(unread.text, "—", "unread, never 0")
        XCTAssertFalse(unread.incomplete)
    }

    func testNoActionOpensBeforeTheCoinsRowIsRead() {
        XCTAssertFalse(StellarLaunchDetailView.canAct(canSign: true, symbol: ""), "no ticker for the review, the activity or the notification")
        XCTAssertFalse(StellarLaunchDetailView.canAct(canSign: false, symbol: "ECAT"))
        XCTAssertTrue(StellarLaunchDetailView.canAct(canSign: true, symbol: "ECAT"))
    }

    /// The owner's coins couldn't be bought or sold: the page's read hung, and the ticket waited for it. Its trade is
    /// named from launchpad v2's state while the coin's row is unread, so the ticket needs no other read.
    func testTheTicketNamesItsTradeFromTheStateWhileTheRowIsUnread() {
        XCTAssertEqual(StellarLaunchDetailView.ticker(row: nil, state: "VHV"), "VHV")
        XCTAssertEqual(StellarLaunchDetailView.ticker(row: "VHV", state: nil), "VHV")
        XCTAssertEqual(StellarLaunchDetailView.ticker(row: nil, state: nil), "")
        XCTAssertTrue(StellarLaunchDetailView.canAct(canSign: true, symbol: StellarLaunchDetailView.ticker(row: nil, state: "VHV")))
    }

    /// The page's parts land side by side: a read of the coin's page that hangs holds neither launchpad v2's state (and
    /// with it the ticket) nor the account; past `pageDeadline` the page says so with Retry while its read goes on.
    func testAHungPageReadHoldsNeitherTheStateNorTheAccount() async throws {
        let landed = Reads()
        let page = Gate()
        let reading = Task { @MainActor in
            await StellarLaunchDetailView.readSideBySide([
                { await page.wait() },
                { landed.count += 1 },
                { landed.count += 1 },
            ])
        }
        for _ in 0..<100 where landed.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(landed.count, 2, "the state and the account landed while the page's read hangs")
        XCTAssertEqual(StellarLaunchDetailView.pageDeadline, .seconds(10))
        page.open()
        await reading.value
    }

    /// Reviewer: while the coin's page read hung, the page stopped reading launchpad v2's state, since its 20-second
    /// follow read every part together and waited for them all. Each part now follows on its own: a read that hangs holds
    /// no other part's next read.
    func testAHungPageReadHoldsNoOtherPartsNextRead() async throws {
        let state = Reads()
        let page = Gate()
        let following = Task { @MainActor in
            await StellarLaunchDetailView.followSideBySide(every: .milliseconds(40), [{ await page.wait() }, { state.count += 1 }])
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThanOrEqual(state.count, 3, "the state read at once, then again every interval, while the page's read hangs")
        following.cancel()
        page.open()
        await following.value
        let read = state.count
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(state.count, read, "nothing read once the task ends")
    }

    /// Reviewer: Retry or a settled action cancels the page's read, but its request runs on (LiteAPI lets a request it
    /// sent answer), and the read's 10-second deadline, a task of its own, then said "This coin's trades couldn't be read
    /// just now" over the figures the next read brought. The deadline ends with its read.
    func testAPageReadCutShortNeverSaysItIsLate() async throws {
        let late = Reads()
        let request = Gate() // ignores the cancel, as LiteAPI's request does
        let reading = Task { @MainActor in
            await StellarLaunchDetailView.read(within: .milliseconds(100), late: { late.count += 1 }) { await request.wait() }
        }
        try await Task.sleep(for: .milliseconds(20))
        reading.cancel()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(late.count, 0, "past the deadline of a read cut short: nothing said")
        request.open()
        await reading.value
        XCTAssertEqual(late.count, 0)

        // A read still running at its deadline says so once, and goes on to land.
        let slow = Gate()
        let landed = Reads()
        let running = Task { @MainActor in
            await StellarLaunchDetailView.read(within: .milliseconds(50), late: { late.count += 1 }) {
                await slow.wait()
                landed.count += 1
            }
        }
        for _ in 0..<100 where late.count == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(late.count, 1)
        slow.open()
        await running.value
        XCTAssertEqual(landed.count, 1)

        // One that answers in time says nothing.
        await StellarLaunchDetailView.read(within: .milliseconds(100), late: { late.count += 1 }) {}
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(late.count, 1)
    }

    /// Reviewer: with no board row and the page's read slow, the stats said the coin couldn't be read while the header named
    /// it from launchpad v2's state. With the state read, what is missing is the page's price, chart and trades.
    func testAnUnreadPageSaysWhatIsMissing() throws {
        let state = try decode(StellarLaunchStateV2.self, """
            {"name": "Gig", "symbol": "VHV", "status": \(Self.statusJSON("curve")), "quote": {"id": "XLM", "code": "XLM", "contract": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"},
             "recipient": "GBMH746BTRG2GBEC6KAKDE4NZLXTGLF5553ECYPRYELGTSUSUKBB6MZW", "pendingTakeover": null, "creatorFees": "0",
             "rewards": {"sharing": false, "eligible": null, "queuedQuote": "0", "queuedToken": "0", "releasableFromLedger": null, "pendingQuote": "0", "pendingToken": "0"},
             "you": null}
            """)
        XCTAssertEqual(StellarLaunchDetailView.pageGap(row: nil, state: nil), .coin, "nothing names the coin")
        XCTAssertEqual(StellarLaunchDetailView.pageGap(row: nil, state: state), .figures, "the header names it from the state")
        XCTAssertEqual(StellarLaunchDetailView.pageGap(row: try row(), state: nil), .trades)
        XCTAssertEqual(StellarLaunchDetailView.pageGap(row: try row(), state: state), .trades)
    }

    /// What a sale may take is launchpad v2's live balance, so a buy that just settled sells at once and the ticket needs
    /// no page read; the page's (the indexer's, in the public view) only while the state doesn't say.
    func testTheCoinsHeldAreTheStatesLiveBalance() throws {
        XCTAssertEqual(StellarLaunchDetailView.heldCoins(state: "41000000000000", page: "0"), 41_000_000_000_000)
        XCTAssertEqual(StellarLaunchDetailView.heldCoins(state: nil, page: "5"), 5)
        XCTAssertNil(StellarLaunchDetailView.heldCoins(state: nil, page: nil))
        let state = try decode(StellarLaunchStateV2.self, """
            {"name": "Gig", "symbol": "VHV", "status": \(Self.statusJSON("curve")), "quote": {"id": "USDC", "code": "USDC", "contract": "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA"},
             "recipient": "GBMH746BTRG2GBEC6KAKDE4NZLXTGLF5553ECYPRYELGTSUSUKBB6MZW", "pendingTakeover": null, "creatorFees": "0",
             "rewards": {"sharing": false, "eligible": null, "queuedQuote": "0", "queuedToken": "0", "releasableFromLedger": null, "pendingQuote": "0", "pendingToken": "0"},
             "you": {"isRecipient": false, "creatorOwed": "0", "balance": "41000000000000"}}
            """)
        XCTAssertEqual([state.name, state.symbol], ["Gig", "VHV"])
        XCTAssertEqual(StellarLaunchDetailView.heldCoins(state: state.you?.balance, page: nil), 41_000_000_000_000)
    }

    /// The decimal pad types the region's separator: "0,5" in French or Spanish is a half, as Monad's fields read it,
    /// never 5. Max writes the whole balance, and it reads back exactly.
    func testTheAmountReadsADecimalCommaAsMonadsFieldsDo() {
        XCTAssertEqual(StellarLaunchDetailView.units("0,5"), 5_000_000)
        XCTAssertEqual(StellarLaunchDetailView.units("0.5"), 5_000_000)
        XCTAssertEqual(StellarLaunchDetailView.units("12"), 120_000_000)
        XCTAssertEqual(StellarLaunchDetailView.units("0.00000019"), 1, "past 7 decimals is cut")
        XCTAssertEqual(StellarLaunchDetailView.units(""), 0)
        XCTAssertEqual(StellarLaunchDetailView.units("1e3"), 0)
        let whole: Int64 = 41_000_000_123_457
        XCTAssertEqual(StellarLaunchDetailView.units(StellarFormat.plain(units: whole)), whole, "Max sells every coin")
    }

    /// A buy with USDC of more than the account holds offers Monad's way to it: Swap, set to buy USDC (enabling it
    /// first when needed). Never for XLM, nor for a sale.
    func testAShortUSDCBuyOffersSwapToGetIt() {
        XCTAssertTrue(StellarLaunchDetailView.offersQuoteSwap(buying: true, quoteIsXLM: false, amount: 20_000_000, balance: 0))
        XCTAssertFalse(StellarLaunchDetailView.offersQuoteSwap(buying: true, quoteIsXLM: false, amount: 20_000_000, balance: 20_000_000))
        XCTAssertFalse(StellarLaunchDetailView.offersQuoteSwap(buying: true, quoteIsXLM: true, amount: 20_000_000, balance: 0))
        XCTAssertFalse(StellarLaunchDetailView.offersQuoteSwap(buying: false, quoteIsXLM: false, amount: 20_000_000, balance: 0))
    }

    func testThePriceChartIsInDollarsAndEndsOnTheLivePrice() throws {
        let points = try decode([StellarLaunchDetail.Point].self, #"[{"t": "2026-10-15T10:00:00.000Z", "price": "0.000002"}, {"t": "2026-10-15T11:00:00Z", "price": "0.000004"}]"#)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let series = StellarLaunchDetailView.priceSeries(points, current: 0.000005, launchedAt: nil, quoteUSD: 0.25, now: now)
        XCTAssertEqual(series.map(\.usd), [0.0000005, 0.000001, 0.00000125], "each point × the quote's dollar price")
        XCTAssertEqual(series.last?.time, now)
        XCTAssertEqual(Set(series.map(\.block)).count, 3)
        // No trades: a flat line from the launch to now.
        let launched = Date(timeIntervalSince1970: 1_700_000_000)
        let flat = StellarLaunchDetailView.priceSeries([], current: 0.000005, launchedAt: launched, quoteUSD: 0.25, now: now)
        XCTAssertEqual(flat.map(\.time), [launched, now])
        XCTAssertEqual(flat.map(\.usd), [0.00000125, 0.00000125])
        XCTAssertEqual(StellarLaunchDetailView.priceSeries([], current: nil, launchedAt: launched, quoteUSD: 0.25), [], "no price, no line")
    }

    /// The line has no stray point: the launch's opening price and the developer buy recorded in the same ledger are one
    /// point (the buy's), a zero or unreadable price is left out, points are drawn oldest first, and the live price is
    /// never placed before a point read. So the line never runs up the edge and its fill is never cut.
    func testThePriceLineHasNoStrayPoints() throws {
        let points = try decode([StellarLaunchDetail.Point].self, """
            [{"t": "2026-10-16T06:05:00Z", "price": "0.000002"}, {"t": "2026-10-16T06:05:00Z", "price": "0.0000021"},
             {"t": "2026-10-16T06:40:00Z", "price": "0"}, {"t": "2026-10-16T07:20:00Z", "price": "0.0000022"},
             {"t": "2026-10-16T06:50:00Z", "price": "0.00000215"}, {"t": "2026-10-16T07:30:00Z", "price": "n/a"}]
            """)
        let now = try XCTUnwrap(StellarFormat.date("2026-10-16T07:50:00Z"))
        let series = StellarLaunchDetailView.priceSeries(points, current: 0.0000022, launchedAt: nil, quoteUSD: 0.18, now: now)
        XCTAssertEqual(series.map(\.time), ["2026-10-16T06:05:00Z", "2026-10-16T06:50:00Z", "2026-10-16T07:20:00Z", "2026-10-16T07:50:00Z"].compactMap(StellarFormat.date))
        XCTAssertEqual(series.first?.usd ?? 0, 0.0000021 * 0.18, accuracy: 1e-15, "the developer buy's price, not the opening's below it")
        XCTAssertTrue(series.allSatisfy { $0.usd > 0 })
        XCTAssertEqual(series.map(\.block), [0, 1, 2, 3])
        XCTAssertTrue(zip(series, series.dropFirst()).allSatisfy { $0.time < $1.time }, "strictly oldest first")
        // A phone clock behind the server's: the live price comes after the newest point, as one point with it.
        let behind = StellarLaunchDetailView.priceSeries(points, current: 0.0000023, launchedAt: nil, quoteUSD: 0.18,
                                                         now: try XCTUnwrap(StellarFormat.date("2026-10-16T07:00:00Z")))
        XCTAssertEqual(behind.last?.time, StellarFormat.date("2026-10-16T07:20:00Z"))
        XCTAssertEqual(behind.last?.usd ?? 0, 0.0000023 * 0.18, accuracy: 1e-15)
        XCTAssertEqual(StellarLaunchDetailView.priceSeries(points, current: 0.0000022, launchedAt: nil, quoteUSD: 0), [], "no dollar price, no line")
        // The fill starts at the plotted range's floor, never at zero.
        let domain = StellarPriceChart.domain(series)
        XCTAssertGreaterThan(domain.lowerBound, 0)
        XCTAssertLessThan(domain.lowerBound, series.map(\.usd).min() ?? 0)
        XCTAssertGreaterThan(domain.upperBound, series.map(\.usd).max() ?? 0)
    }

    /// The time axis's marks fall inside the line's span, at most about four of them, each label read once: a launch two
    /// hours old reads "6:30 AM, 7:00 AM, 7:30 AM", never "6 AM, 6 AM, 7 AM, 7 AM".
    func testTheTimeAxisLabelsAreDistinct() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let locale = Locale(identifier: "en_US")
        let start = try XCTUnwrap(StellarFormat.date("2026-10-16T06:05:00Z"))
        // 90 s, 20 min, 1 h 45, 5 h, 11 h, 23 h, 30 h, 3 days, 12 days, 70 days, 800 days.
        let spans: [TimeInterval] = [90, 1_200, 6_300, 18_000, 39_600, 82_800, 108_000, 259_200, 1_036_800, 6_048_000, 69_120_000]
        for span in spans {
            let end = start.addingTimeInterval(span)
            let axis = StellarPriceChart.timeAxis(from: start, to: end, locale: locale, calendar: calendar)
            let labels: [String] = axis.marks.map { $0.formatted(axis.format) }
            XCTAssertEqual(Set(labels).count, labels.count, "\(span): \(labels)")
            XCTAssertLessThanOrEqual(axis.marks.count, 5, "\(span)")
            XCTAssertTrue(axis.marks.allSatisfy { $0 >= start && $0 <= end }, "\(span)")
        }
        let twoHours = StellarPriceChart.timeAxis(from: start, to: start.addingTimeInterval(105 * 60), locale: locale, calendar: calendar)
        XCTAssertEqual(twoHours.marks, ["2026-10-16T06:30:00Z", "2026-10-16T07:00:00Z", "2026-10-16T07:30:00Z"].compactMap(StellarFormat.date))
    }

    /// A coin Create launched seconds ago has no row yet: its page reads it again, up to its limit, and only then says it
    /// couldn't be read. A page opened with its row never waits, nor one a link or a notification opened for a coin the
    /// server doesn't know.
    func testANewCoinsPageWaitsForItsRow() {
        XCTAssertTrue(StellarLaunchDetailView.waitsForRow(justLaunched: true, hasRow: false, waits: 0))
        XCTAssertTrue(StellarLaunchDetailView.waitsForRow(justLaunched: true, hasRow: false, waits: StellarLaunchDetailView.rowWaitLimit - 1))
        XCTAssertFalse(StellarLaunchDetailView.waitsForRow(justLaunched: true, hasRow: false, waits: StellarLaunchDetailView.rowWaitLimit))
        XCTAssertFalse(StellarLaunchDetailView.waitsForRow(justLaunched: true, hasRow: true, waits: 0))
        XCTAssertFalse(StellarLaunchDetailView.waitsForRow(justLaunched: false, hasRow: false, waits: 0), "a link to a coin the server doesn't know")
    }

    /// The page follows its coin: it reads it at once, then every 20 seconds (Monad's launch board's cadence), until its
    /// task ends (the page closing, the app leaving the foreground, or another read asked for).
    func testThePageReadsItsCoinAgainEveryTwentySeconds() async throws {
        XCTAssertEqual(StellarLaunchDetailView.refresh, .seconds(20))
        let reads = Reads()
        let following = Task { @MainActor in await StellarLaunchDetailView.follow(every: .milliseconds(40)) { reads.count += 1 } }
        try await Task.sleep(for: .milliseconds(150))
        following.cancel()
        await following.value
        let read = reads.count
        XCTAssertGreaterThanOrEqual(read, 3, "at once, then every interval")
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(reads.count, read, "nothing read once the task ends")
    }

    /// Someone else's buy moves the chart within one read, before the indexer has recorded it: the line ends on the live
    /// price the page reads; once recorded, the trade is a point of its own. Testnet's figures of 2026-10-17 (WP-46).
    func testAnotherAccountsTradeMovesTheChartWithinOneRead() throws {
        let indexed = try decode([StellarLaunchDetail.Point].self, #"[{"t": "2026-10-17T06:10:00Z", "price": "0.000002"}, {"t": "2026-10-17T06:10:00Z", "price": "0.0000020470"}]"#)
        let now = try XCTUnwrap(StellarFormat.date("2026-10-17T06:12:00Z"))
        let before = StellarLaunchDetailView.priceSeries(indexed, current: 0.000002047, launchedAt: nil, quoteUSD: 0.18, now: now)
        XCTAssertEqual(before.first?.usd, before.last?.usd, "nothing traded since the developer buy: flat")
        // The page read 20 s later: the curve already holds the buy.
        let moved = StellarLaunchDetailView.priceSeries(indexed, current: 0.0000021, launchedAt: nil, quoteUSD: 0.18, now: now.addingTimeInterval(20))
        XCTAssertEqual(moved.last?.usd ?? 0, 0.0000021 * 0.18, accuracy: 1e-15)
        XCTAssertGreaterThan(moved.last?.usd ?? 0, moved.first?.usd ?? 0, "up after a buy")
        // The indexer recorded it: its own point, and the live price after it.
        let recorded = try decode([StellarLaunchDetail.Point].self, #"[{"t": "2026-10-17T06:10:00Z", "price": "0.000002047"}, {"t": "2026-10-17T06:12:10Z", "price": "0.0000021"}]"#)
        let later = StellarLaunchDetailView.priceSeries(recorded, current: 0.0000021, launchedAt: nil, quoteUSD: 0.18, now: now.addingTimeInterval(40))
        XCTAssertEqual(later.map(\.time), ["2026-10-17T06:10:00Z", "2026-10-17T06:12:10Z"].compactMap(StellarFormat.date) + [now.addingTimeInterval(40)])
    }

    // MARK: - Create

    func testANameIsCutToThirtyTwoBytesOnWholeCharacters() {
        XCTAssertEqual(StellarCreateLaunchView.fitted(String(repeating: "a", count: 40), bytes: 32).utf8.count, 32)
        let korean = StellarCreateLaunchView.fitted(String(repeating: "가", count: 20), bytes: 32)
        XCTAssertEqual(korean, String(repeating: "가", count: 10), "three bytes each: ten fit, never half of one")
        XCTAssertEqual(StellarCreateLaunchView.fitted("E2E Cat", bytes: 32), "E2E Cat")
    }

    func testADescriptionIsCutToFiveHundredScalarsAsTheServerCounts() {
        let thumbs = "👍🏽" // one character, two scalars
        XCTAssertEqual(StellarCreateLaunchView.fitted(String(repeating: thumbs, count: 251), scalars: 500), String(repeating: thumbs, count: 250))
        let accented = "e\u{301}" // é as a letter and its accent: two scalars
        XCTAssertEqual(StellarCreateLaunchView.fitted(String(repeating: accented, count: 3), scalars: 5), String(repeating: accented, count: 2),
                       "never half of a character")
        XCTAssertEqual(StellarCreateLaunchView.fitted(String(repeating: "a", count: 500), scalars: 500).count, 500)
    }

    func testLinksAreRefusedOnTheFormAsTheServerRefusesThem() {
        typealias Create = StellarCreateLaunchView
        XCTAssertTrue(Create.linkAccepted("", .x), "a link is optional")
        XCTAssertTrue(Create.linkAccepted(" https://dyorhq.fun ", .website))
        XCTAssertFalse(Create.linkAccepted("http://dyorhq.fun", .website), "https only")
        XCTAssertFalse(Create.linkAccepted("ftp://dyorhq.fun", .website))
        XCTAssertFalse(Create.linkAccepted("https://user:secret@dyorhq.fun", .website))
        XCTAssertFalse(Create.linkAccepted("https://dyorhq.fun/" + String(repeating: "a", count: 200), .website), "at most 200 characters")
        XCTAssertTrue(Create.linkAccepted("https://x.com/dyorhq", .x))
        XCTAssertTrue(Create.linkAccepted("HTTPS://Twitter.com/dyorhq", .x))
        XCTAssertFalse(Create.linkAccepted("@dyorhq", .x))
        XCTAssertFalse(Create.linkAccepted("https://x.com/", .x), "a profile, not the site")
        XCTAssertFalse(Create.linkAccepted("https://example.com/x.com", .x))
        XCTAssertTrue(Create.linkAccepted("https://t.me/dyorhq", .telegram))
        XCTAssertFalse(Create.linkAccepted("https://telegram.me/dyorhq", .telegram))
    }

    /// Monad's Create takes a site typed without its scheme; Stellar's took it for an error ("Website: an https link") and
    /// kept Review off. A site typed bare is sent as https, and checked as it is sent.
    func testALinkTypedWithoutItsSchemeIsSentAsHttps() {
        typealias Create = StellarCreateLaunchView
        XCTAssertEqual(Create.link(" dyorhq.fun "), "https://dyorhq.fun")
        XCTAssertEqual(Create.link("x.com/dyorhq"), "https://x.com/dyorhq")
        XCTAssertEqual(Create.link("https://t.me/dyorhq"), "https://t.me/dyorhq", "one with its scheme is sent as typed")
        XCTAssertEqual(Create.link("http://dyorhq.fun"), "http://dyorhq.fun", "never made https behind the user's back: refused instead")
        XCTAssertNil(Create.link("  "), "no link")
        XCTAssertTrue(Create.linkAccepted("dyorhq.fun", .website))
        XCTAssertTrue(Create.linkAccepted("x.com/dyorhq", .x))
        XCTAssertTrue(Create.linkAccepted("t.me/dyorhq", .telegram))
        XCTAssertFalse(Create.linkAccepted("x.com", .x), "a profile, not the site")
        XCTAssertFalse(Create.linkAccepted("@dyorhq", .x), "a handle isn't a link")
        XCTAssertFalse(Create.linkAccepted("dyorhq.fun/" + String(repeating: "a", count: 182), .website), "200 characters with its https")
        XCTAssertTrue(Create.linkAccepted("dyorhq.fun/" + String(repeating: "a", count: 181), .website))
    }

    /// Only a site's name gets https in front of it. A mistyped scheme became "https://https:/dyorhq.fun" and a bare word
    /// "https://dyorhq", links to hosts named "https" and "dyorhq" that the form and the server took, and the coin's page
    /// then showed as links to nowhere (Monad's page shows neither: they aren't links).
    func testOnlyASiteTypedWithoutItsSchemeGetsHttps() {
        typealias Create = StellarCreateLaunchView
        for typed in ["https:/dyorhq.fun", "https:dyorhq.fun", "http:/dyorhq.fun", "dyorhq", "dyorhq.", ".fun", "dyorhq .fun", "mailto:team@dyorhq.fun",
                      "@dyorhq", "localhost:8080"] {
            XCTAssertEqual(Create.link(typed), typed, "\(typed): sent as typed")
            XCTAssertFalse(Create.linkAccepted(typed, .website), "\(typed): refused under the field")
        }
        XCTAssertFalse(Create.linkAccepted("https:/x.com/dyorhq", .x))
        XCTAssertFalse(Create.linkAccepted("t.me", .telegram), "a group, not the site")
        XCTAssertEqual(Create.link("dyorhq.fun:8443/coin?ref=1#top"), "https://dyorhq.fun:8443/coin?ref=1#top")
        XCTAssertEqual(Create.link("www.dyorhq.fun"), "https://www.dyorhq.fun")
        XCTAssertEqual(Create.link("Twitter.com/dyorhq"), "https://Twitter.com/dyorhq")
        XCTAssertTrue(Create.linkAccepted("Twitter.com/dyorhq", .x))
    }

    func testTickersAreTwoToTenASCIILettersOrDigits() {
        XCTAssertEqual(StellarTickerV2.normalized("ecat"), "ECAT")
        XCTAssertNil(StellarTickerV2.normalized("É"))
        XCTAssertNil(StellarTickerV2.normalized("ÉCAT"), "refused on the phone before any review")
        XCTAssertNil(StellarTickerV2.normalized("A"))
        XCTAssertNil(StellarTickerV2.normalized("ABCDEFGHIJK"))
    }

    /// A ticker that reads as a widely traded token's is refused under the field, before any review, as the API refuses it
    /// (the coin's metadata answers 400 look_alike_symbol once Review builds the launch): Monad's own guard
    /// (`SymbolSafety`) doesn't know Stellar's tokens, so it let AQUA, YXLM, BLND and X1M through to the review.
    func testATickerThatReadsAsAWidelyTradedTokensIsRefusedOnTheForm() {
        typealias Create = StellarCreateLaunchView
        let registry = ["XLM", "USDC", "USDC"]
        for ticker in ["XLM", "AQUA", "YXLM", "BLND", "EURC"] {
            XCTAssertNil(SymbolSafety.createRefusal(name: "My Coin", symbol: ticker, maxName: Create.maxNameBytes), "\(ticker): Monad's guard lets it through")
        }
        for ticker in ["XLM", "USDC", "AQUA", "YXLM", "BLND", "EURC", "PYUSD", "BTC", "DYOR", "DYORHQ"] {
            XCTAssertEqual(Create.reservedLookAlike(ticker, registry: registry), ticker)
        }
        // Read as the API reads them: 0→O, 1→I, L→I, 5→S, 8→B.
        XCTAssertEqual(Create.reservedLookAlike("X1M", registry: registry), "XLM")
        XCTAssertEqual(Create.reservedLookAlike("XIM", registry: registry), "XLM")
        XCTAssertEqual(Create.reservedLookAlike("U5DC", registry: registry), "USDC")
        XCTAssertEqual(Create.reservedLookAlike("8LND", registry: registry), "BLND")
        XCTAssertEqual(Create.reservedLookAlike("DY0RHQ", registry: registry), "DYORHQ")
        // The registry's codes count too, whatever the list holds.
        XCTAssertEqual(Create.reservedLookAlike("QA", registry: ["QA"]), "QA")
        XCTAssertNil(Create.reservedLookAlike("QA", registry: registry))
        // Only the whole ticker: a coin may carry a token's name inside its own.
        for ticker in ["XLMDOG", "AQUAMAN", "WPLTN", "ECAT", "HARBOR", "QALNCH"] {
            XCTAssertNil(Create.reservedLookAlike(ticker, registry: registry), ticker)
        }
        XCTAssertEqual(Create.reservedTickerMessage("AQUA").key, "This ticker looks like %@, a widely traded token this coin isn't. Choose another ticker.")
    }

    /// A developer buy that fills the curve says what comes back, as the launch page says it of a buy: the launch takes only
    /// what reaches the threshold. On testnet a 4,500 XLM developer buy (creator tax 1%) took 4,412.8115511 XLM and brought
    /// 6,837,722,339,663,241 base units of WPSMT; Max offers all the XLM the launch leaves, often more than the curve holds.
    func testADeveloperBuyThatFillsTheCurveSaysWhatIsRefunded() throws {
        let terms = try decode(StellarLaunchTermsV2.self, Self.terms())
        let full = try XCTUnwrap(LaunchV2Store.firstBuy(45_000_000_000, terms: terms, creatorFeeBps: 100))
        XCTAssertEqual(full.used, 44_128_115_511)
        XCTAssertEqual(full.tokensOut, 6_837_722_339_663_241)
        XCTAssertEqual(StellarCreateLaunchView.curveRefund(initialBuy: 45_000_000_000, firstBuy: full), 871_884_489)
        let part = try XCTUnwrap(LaunchV2Store.firstBuy(250_000_000, terms: terms, creatorFeeBps: 100))
        XCTAssertNil(StellarCreateLaunchView.curveRefund(initialBuy: 250_000_000, firstBuy: part), "the curve takes all of it")
    }

    /// The launch preview of an XLM launch on Soroswap (venue 0) for an account that can spend `spendable` on its first buy.
    private func preview(spendable: String, shortfall: String?, quoteBalance: String = "0") throws -> StellarLaunchPreviewV2 {
        try decode(StellarLaunchPreviewV2.self, """
            {"quote": {"id": "XLM", "code": "XLM", "contract": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"}, "venue": \(Self.soroswap),
             "terms": \(Self.terms()), "launchFee": {"asset": "XLM", "amount": "100000000", "booked": true, "to": "CACAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAINCW"},
             "xlm": {"balance": "50000000", "minBalance": "10000000", "sellingLiabilities": "0", "launchFee": "100000000", "fees": "4650100",
                     "buffer": "5000000", "spendable": "\(spendable)"},
             "quoteBalance": "\(quoteBalance)", "maxInitialBuy": "\(max(0, Int64(spendable) ?? 0))", "shortfall": \(shortfall.map { "\"\($0)\"" } ?? "null")}
            """)
    }

    func testTheXLMALaunchIsShortOfIsSaidBeforeTheReview() throws {
        // 5 XLM: short of the fee before any buy; an XLM developer buy adds to what is missing.
        let short = try preview(spendable: "-69650100", shortfall: "69650100")
        XCTAssertEqual(StellarCreateLaunchView.shortage(short, initialBuy: 0, quoteIsXLM: true), .xlm(69_650_100))
        XCTAssertEqual(StellarCreateLaunchView.shortage(short, initialBuy: 10_000_000, quoteIsXLM: true), .xlm(79_650_100))
        // Enough for the launch, not for the whole buy: only the part above Max is missing.
        let fits = try preview(spendable: "610349900", shortfall: nil)
        XCTAssertNil(StellarCreateLaunchView.shortage(fits, initialBuy: 610_349_900, quoteIsXLM: true))
        XCTAssertEqual(StellarCreateLaunchView.shortage(fits, initialBuy: 700_000_000, quoteIsXLM: true), .xlm(89_650_100))
        // A USDC buy is held to the USDC balance.
        let usdc = try preview(spendable: "610349900", shortfall: nil, quoteBalance: "20000000")
        XCTAssertEqual(StellarCreateLaunchView.shortage(usdc, initialBuy: 30_000_000, quoteIsXLM: false), .quote(balance: 20_000_000))
        XCTAssertNil(StellarCreateLaunchView.shortage(usdc, initialBuy: 20_000_000, quoteIsXLM: false))
    }

    func testAPreviewReadForAnotherQuoteOrVenueIsNeverUsed() throws {
        let xlm = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"
        let read = try preview(spendable: "610349900", shortfall: nil)
        XCTAssertEqual(StellarCreateLaunchView.preview(read, quote: xlm, venue: 0), read)
        XCTAssertNil(StellarCreateLaunchView.preview(read, quote: "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA", venue: 0),
                     "Paired with just changed: the XLM preview's Max and shortfall aren't USDC's")
        XCTAssertNil(StellarCreateLaunchView.preview(read, quote: xlm, venue: 1), "nor another venue's")
        XCTAssertNil(StellarCreateLaunchView.preview(nil, quote: xlm, venue: 0))
    }

    func testXLMAddedOrAnotherAccountReadsThePreviewAgain() throws {
        func account(xlm: String, exists: Bool = true, address: String = "GCFIRY65OQE7DFP5KLNS2PF2LVZMUZYJX4OZIEQ36N2IQANUB5XVYOJR",
                     usdcFirst: Bool = false) throws -> AccountView {
            let xlmRow = #"{"asset": "XLM", "code": "XLM", "name": "Stellar Lumens", "contract": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC", "decimals": 7, "balance": "\#(xlm)", "enabled": true}"#
            let usdcRow = #"{"asset": "USDC", "code": "USDC", "name": "USD Coin", "contract": "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA", "decimals": 7, "balance": "20000000", "enabled": true}"#
            return try decode(AccountView.self, """
                {"address": "\(address)", "exists": \(exists), "network": "testnet", "activation": "friendbot",
                 "balances": [\(usdcFirst ? "\(usdcRow), \(xlmRow)" : "\(xlmRow), \(usdcRow)")], "sponsor": ""}
                """)
        }
        typealias Create = StellarCreateLaunchView
        let short = Create.accountKey(try account(xlm: "50000000"))
        XCTAssertNotEqual(short, Create.accountKey(try account(xlm: "100000000000")), "Fund with Friendbot changes the key")
        XCTAssertEqual(short, Create.accountKey(try account(xlm: "50000000")), "the same balances read again change nothing")
        XCTAssertEqual(short, Create.accountKey(try account(xlm: "50000000", usdcFirst: true)), "nor the same balances in another order")
        XCTAssertNotEqual(short, Create.accountKey(try account(xlm: "50000000", address: "GDQNY3PBOJOKYZSRMK2S7LHHGWZIUISD4QORETLMXEWXBI7KFZZMKTL3")),
                          "another account with the same balances")
        XCTAssertNotEqual(Create.accountKey(try account(xlm: "0", exists: false)), Create.accountKey(try account(xlm: "0")), "the account activated")
        XCTAssertEqual(Create.accountKey(nil), "")
    }

    func testTheReviewsFallbackWaitsForAVenueLockedLaunchsLockedFallback() throws {
        let open = try decode(StellarLaunchTermsV2.self, Self.terms())
        XCTAssertEqual(StellarCreateLaunchView.fallbackDelay(open), 3600)
        let locked = try decode(StellarLaunchTermsV2.self, Self.terms(venueLocked: true))
        XCTAssertEqual(StellarCreateLaunchView.fallbackDelay(locked), 86400, "no sooner than lockedFallback")
        let lockedLater = try decode(StellarLaunchTermsV2.self, Self.terms(venueLocked: true, fallbackDelay: 172_800))
        XCTAssertEqual(StellarCreateLaunchView.fallbackDelay(lockedLater), 172_800, "and never before fallbackDelay")
    }

    func testTheReviewWritesDurationsInWords() {
        let saved = L10n.locale
        L10n.locale = Locale(identifier: "en")
        defer { L10n.locale = saved }
        XCTAssertEqual(StellarCreateLaunchView.duration(3600), "1 hour")
        XCTAssertEqual(StellarCreateLaunchView.duration(2_592_000), "30 days")
        XCTAssertEqual(StellarCreateLaunchView.duration(129_600), "1 day, 12 hours")
    }

    /// Done after a launch opens the new coin's own page: Create routes it through the router once its sheets have
    /// closed, to the Launch tab, whose board pushes it (`pendingStellar`), and its page waits for the coin's row as a
    /// just-launched coin's. Nothing opens for a launch that returned no coin.
    func testDoneOpensTheNewCoinsPage() async throws {
        let token = "CAKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBJRD5"
        StellarLaunchDetailView.justLaunched = []
        defer { StellarLaunchDetailView.justLaunched = [] }
        XCTAssertEqual(StellarCreateLaunchView.destination(afterLaunching: token), .launch(token: token))
        XCTAssertNil(StellarCreateLaunchView.destination(afterLaunching: nil))
        XCTAssertNil(StellarCreateLaunchView.destination(afterLaunching: "GCFIRY65OQE7DFP5KLNS2PF2LVZMUZYJX4OZIEQ36N2IQANUB5XVYOJR"), "only a contract")
        let results = try decode([TxStatus].self, #"[{"hash": "ab", "status": "success", "returnValue": "\#(token)"}]"#)
        XCTAssertEqual(StellarCreateLaunchView.launchedToken(results), token)

        let router = Router()
        router.stellarTab = .home
        StellarCreateLaunchView.openLaunched(token, router: router)
        XCTAssertEqual(StellarLaunchDetailView.justLaunched, [token], "its page waits for its row")
        XCTAssertNil(router.pendingStellar, "not while Create's sheets are still closing")
        for _ in 0..<40 where router.pendingStellar == nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(router.pendingStellar, .launch(token: token))
        XCTAssertEqual(router.stellarTab, .launch)

        let untouched = Router()
        StellarCreateLaunchView.openLaunched(nil, router: untouched)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(untouched.pendingStellar)
        XCTAssertEqual(StellarLaunchDetailView.justLaunched, [token])
    }

    /// Advanced's one footer says what launchpad v2 does: the creator tax on curve trades only, and after graduation the
    /// launch's own split of what its locked pool earns, holders taking it all with sharing on.
    func testAdvancedSaysWhatLaunchpadV2Does() throws {
        let terms = try decode(StellarLaunchTermsV2.self, Self.terms())
        let footer = liteTr(StellarCreateLaunchView.feeFooter(terms))
        XCTAssertTrue(footer.contains("curve trades only"), footer)
        XCTAssertTrue(footer.contains("Soroswap"), footer)
        XCTAssertTrue(footer.contains(NumberStyle.basisPoints(5_000)), footer)
        XCTAssertTrue(footer.contains("holders"), footer)
    }

    // MARK: - Source rules

    /// The Launch screens' sources (ios/DyorHQ/Lite/Launch), read from this checkout.
    private func launchSources() throws -> [(name: String, text: String)] {
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { folder.deleteLastPathComponent() } // StellarLaunchTests.swift → Tests → Internal → ios
        folder.appendPathComponent("DyorHQ/Lite/Launch")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }.sorted()
        XCTAssertTrue(names.contains("StellarLaunchDetailView.swift") && names.contains("StellarCreateLaunchView.swift"))
        return try names.map { ($0, try String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8)) }
    }

    /// DyorKit's AppCoinValueTests rule: a coin's value is never read from `launch.price` or `launch.marketCap`.
    func testNoCoinIsValuedThroughLaunchPriceOrMarketCap() throws {
        let rule = try NSRegularExpression(pattern: #"priceNumber|LaunchpadMath\.marketCap\(|\b(launch|\$0|\$1)\.(price|marketCap)\b"#)
        for (name, text) in try launchSources() {
            XCTAssertNil(rule.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), name)
        }
    }

    /// Home's search, Top Tokens and holdings open a DyorHQ coin on its token page, as Monad's do, and that page's way to
    /// trade a coin on its curve is its launch page, the one the Launch tab, Portfolio and Activity open: never the
    /// retired launch screen, whose trades are launchpad v1's.
    func testHomeOpensACoinOnItsLaunchPage() throws {
        var file = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { file.deleteLastPathComponent() }
        file.appendPathComponent("DyorHQ/Lite/Home/StellarTokenDetailView.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("router.openStellar(.launch(token:"))
        XCTAssertFalse(text.contains("LiteLegacyScreens.launch"))
    }

    func testThePageAndCreateAreNoLongerSeams() throws {
        for (name, text) in try launchSources() where ["StellarLaunchDetailView.swift", "StellarCreateLaunchView.swift"].contains(name) {
            XCTAssertFalse(text.contains("SEAM("), name)
            XCTAssertFalse(text.contains("LiteLegacyScreens"), name)
        }
    }

    // MARK: - Against a Lite server on testnet

    /// Owner bug A end to end, against testnet-qa's Lite server (StellarLiveQA: TEST_RUNNER_LITE_API, a local stack started
    /// with --deployment testnet-qa whose indexer runs, from a build that pins testnet-qa; skipped anywhere else, so no test
    /// coin reaches the live board): a first account launches four coins, quoted in XLM and in USDC, each with holder fee sharing on
    /// (Create's default) and off (as the owner's two were), and a second account, set up as the app sets one up (USDC got
    /// on Swap's route), buys each and sells it back as the page's ticket and review do: launchpad v2's state read first
    /// (it names the coin), the quote for the amount, its plan with the quote's minimum bound, verified, signed, sent and
    /// settled. Half the coins bought are sold at once (on a new sharing coin, the ledger after its first rewards were
    /// queued), the rest later as the whole balance the state reads (Max), which leaves none. The coin's page price rises
    /// with the buy and falls with the last sale, the account's holdings list the coins held and drop them with that sale,
    /// and every trade lands in the account's Activity. It spends Friendbot's test XLM on accounts it makes itself, and
    /// prints each transaction's hash.
    func testASecondAccountBuysAndSellsLaunchCoinsOnTestnet() async throws {
        let (base, pinned) = try await StellarLiveQA.server()
        // The sessions are kept for the whole test: each store reaches its session weakly, as on the phone.
        let (creatorSession, creatorStore, creatorAddress) = try await liveAccount(base: base, pinned: pinned)
        let (buyerSession, buyerStore, buyer) = try await liveAccount(base: base, pinned: pinned)
        defer { withExtendedLifetime((creatorSession, buyerSession)) {} }
        let creator = LaunchV2Store(store: creatorStore)
        let launches = LaunchV2Store(store: buyerStore)
        XCTAssertTrue(launches.isPinned, "this build signs on launchpad v2")
        print("WP-50 creator \(creatorAddress), buyer \(buyer)")

        // The first account's launches, as Create makes them (no developer buy).
        var coins: [LiveCoin] = []
        let launched: [(quote: String, spend: Int64, sharing: Bool)] = [("XLM", 50_000_000, true), ("XLM", 50_000_000, false), ("USDC", 5_000_000, true),
                                                                         ("USDC", 5_000_000, false)]
        for (quote, spend, sharing) in launched {
            let symbol = "W\(quote.prefix(1))\(Int.random(in: 10_000...99_999))"
            let form = LaunchV2Form(name: "WP50 \(quote) coin", symbol: symbol, quote: quote, creatorFeeBps: 100, holderSharing: sharing)
            let preview = try await creator.preview(form)
            let created = try await creatorStore.run(try await creator.createPlan(form, terms: preview.terms, image: nil), reason: "Launch")
            let token = try XCTUnwrap(StellarCreateLaunchView.launchedToken(created), "the new coin's contract")
            print("WP-50 launched \(symbol) (\(quote), sharing \(sharing)) \(token) in \(created.map(\.hash))")
            coins.append(LiveCoin(token: token, symbol: symbol, quote: quote, spend: spend, sharing: sharing))
        }

        // USDC for the USDC coins: 30 XLM's worth on Swap's best route, as Swap buys it.
        let usdcQuote = try await buyerStore.swapQuote(sell: "XLM", buy: "USDC", amount: 300_000_000, slippageBps: 300)
        let route = try XCTUnwrap(StellarSwapModel.routes(usdcQuote, listed: pinned.allContracts).first)
        let usdcRun = try await buyerStore.run(try await buyerStore.swapPlan(usdcQuote, venue: route.venue), reason: "Confirm Swap")
        XCTAssertEqual(usdcRun.last?.status, "success")
        await buyerStore.refreshAccount()
        let usdc = try XCTUnwrap(buyerStore.account?.balance("USDC"))
        XCTAssertGreaterThanOrEqual(usdc, coins.filter { $0.quote == "USDC" }.map(\.spend).reduce(0, +), "enough USDC to buy with")

        // Each coin's page once the indexer has recorded it: its price before any trade.
        var opening: [String: Double] = [:]
        for coin in coins { opening[coin.token] = try await pagePrice(buyerStore, coin.token) { _ in true } }

        var hashes: [String] = []
        var held: [String: Int64] = [:]
        for coin in coins {
            // The second account's page: launchpad v2's state names the coin and opens its ticket, with no page read.
            let read = try await launches.state(coin.token)
            let state = try XCTUnwrap(read, "a v2 launch")
            XCTAssertEqual(state.symbol, coin.symbol)
            XCTAssertEqual(state.quote.id, coin.quote)
            XCTAssertEqual(state.rewards.sharing, coin.sharing)
            XCTAssertEqual([state.status.actions.buy, state.status.actions.sell], [true, true])
            XCTAssertEqual(state.you?.balance, "0")
            XCTAssertTrue(StellarLaunchDetailView.canAct(canSign: true, symbol: StellarLaunchDetailView.ticker(row: nil, state: state.symbol)))

            // Buy, as the ticket and its review do.
            let buyQuote = try await launches.quote(token: coin.token, side: .buy, amount: coin.spend)
            XCTAssertGreaterThan(buyQuote.out, 0)
            let buy = try await launches.tradePlan(buyQuote, token: coin.token, symbol: coin.symbol, asset: state.quote)
            XCTAssertEqual(buy.bindings.minimums[coin.token], buyQuote.minOut, "the minimum shown is the one bound")
            XCTAssertEqual(buy.limits[state.quote.contract], coin.spend, "the amount typed is the one spent")
            hashes.append(try await settled(buy, store: buyerStore, reason: "Buy"))
            print("WP-50 bought \(coin.symbol) with \(coin.spend) \(coin.quote): \(hashes.last ?? "")")
            let bought = try await liveBalance(coin, launches: launches)
            XCTAssertGreaterThanOrEqual(bought, buyQuote.minOut, "at least the minimum bought, read live")

            // Half of it sold at once.
            held[coin.token] = try await sell(bought / 2, of: coin, held: bought, launches: launches, store: buyerStore, hashes: &hashes)
        }

        // The account's holdings list each coin held, and its page is priced above its opening price.
        var holding: [String: Double] = [:]
        for coin in coins {
            let row = try await holdingsRow(coin, store: buyerStore) { row in row.flatMap { Int64($0.balance) } == held[coin.token] }
            XCTAssertEqual(row?.symbol, coin.symbol, "\(coin.symbol) in the holdings")
            let price = try await pagePrice(buyerStore, coin.token) { $0 > opening[coin.token] ?? .infinity }
            print("WP-50 \(coin.symbol) page price \(opening[coin.token] ?? 0) → \(price) \(coin.quote)")
            holding[coin.token] = price
        }

        // Max: the rest, every coin the state reads.
        for coin in coins {
            let left = try XCTUnwrap(held[coin.token])
            // Max writes the whole balance back exactly: the field reads it as every coin.
            XCTAssertEqual(StellarLaunchDetailView.units(StellarFormat.plain(units: left)), left)
            let none = try await sell(left, of: coin, held: left, launches: launches, store: buyerStore, hashes: &hashes)
            XCTAssertEqual(none, 0, "the whole balance sold")
        }

        // The holdings drop each coin sold out, and its page price falls back.
        for coin in coins {
            let row = try await holdingsRow(coin, store: buyerStore) { $0 == nil }
            XCTAssertNil(row, "\(coin.symbol) sold out")
            let price = try await pagePrice(buyerStore, coin.token) { $0 < holding[coin.token] ?? 0 }
            print("WP-50 \(coin.symbol) page price after the last sale \(price) \(coin.quote)")
        }

        // Each trade in the account's Activity.
        var listed: Set<String> = []
        for _ in 0..<10 {
            let read = await buyerStore.readActivity(section: "launch")
            listed = Set(read.items.compactMap(\.hash))
            if Set(hashes).isSubset(of: listed) { break }
            try await Task.sleep(for: .seconds(3))
        }
        XCTAssertTrue(Set(hashes).isSubset(of: listed), "Activity lists \(listed.intersection(hashes).count) of \(hashes.count) trades")
    }

    /// Create end to end for a fresh account, against testnet-qa's Lite server whose index is kept (StellarLiveQA; skipped
    /// anywhere else, so no test coin reaches the live board):
    /// a new account (Friendbot's test XLM) launches a coin as Create launches it, from the launch preview's terms: its
    /// picture cut to Create's square and uploaded, a description, links typed as Monad's Create takes them, a 2% creator
    /// tax with fee sharing off, and a 20 XLM developer buy at its minimum, paying the 10 XLM launch fee. The new coin is
    /// listed on the board, with its picture and links, for another fresh account, which buys it; the creator's My
    /// Launchpad lists it among its launches with the creator fees both buys earned to claim, its claim pays them to the
    /// creator, and the Fees tiles count them as received. It prints each transaction's hash.
    func testAFreshAccountLaunchesFromCreateAndClaimsItsCreatorFeesOnTestnet() async throws {
        let (base, pinned) = try await StellarLiveQA.server()
        let (creatorSession, creatorStore, creator) = try await liveAccount(base: base, pinned: pinned)
        let (buyerSession, buyerStore, buyer) = try await liveAccount(base: base, pinned: pinned)
        defer { withExtendedLifetime((creatorSession, buyerSession)) {} }
        print("WP-54 creator \(creator), buyer \(buyer)")
        let launches = LaunchV2Store(store: creatorStore)
        await launches.refreshEconomics()
        let economics = try XCTUnwrap(launches.economics, "the launchpad's terms")
        XCTAssertEqual(economics.launchFee.amount, "100000000", "the 10 XLM launch fee")
        XCTAssertTrue(launches.isPinned)

        // The form, as Create fills it in.
        typealias Create = StellarCreateLaunchView
        let symbol = "WC\(Int.random(in: 10_000...99_999))"
        XCTAssertNil(Create.reservedLookAlike(symbol, registry: creatorStore.config?.assets.map(\.code) ?? []))
        var form = LaunchV2Form(name: "WP54 Create \(symbol)", symbol: symbol, description: "Launched by WP-54's test through Create's path.",
                                website: Create.link("dyorhq.fun"), x: Create.link("x.com/dyorhq"), quote: "XLM", creatorFeeBps: 200, holderSharing: false)
        XCTAssertEqual([form.website, form.x], ["https://dyorhq.fun", "https://x.com/dyorhq"])
        let preview = try await launches.preview(form)
        XCTAssertNil(Create.shortage(preview, initialBuy: 200_000_000, quoteIsXLM: true), "a fresh account can launch with a 20 XLM buy")
        let firstBuy = try XCTUnwrap(LaunchV2Store.firstBuy(200_000_000, terms: preview.terms, creatorFeeBps: 200))
        XCTAssertNil(Create.curveRefund(initialBuy: 200_000_000, firstBuy: firstBuy), "20 XLM doesn't fill the curve")
        (form.developerBuy, form.minOut) = (200_000_000, firstBuy.minOut)
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 500)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 900, height: 500))
        }
        let jpeg = try XCTUnwrap(picture.launchJPEG(), "Create's square")
        let plan = try await launches.createPlan(form, terms: preview.terms, image: jpeg)
        XCTAssertEqual(plan.bindings.minimums[PlanBindings.anyAsset], firstBuy.minOut, "the developer buy's minimum shown is the one bound")
        let created = try await creatorStore.run(plan, reason: "Launch")
        XCTAssertEqual(created.last?.status, "success")
        let token = try XCTUnwrap(Create.launchedToken(created), "the new coin's contract")
        print("WP-54 launched \(symbol) \(token) in \(created.map(\.hash))")
        XCTAssertEqual(Create.destination(afterLaunching: token), .launch(token: token), "Done opens its page")

        // Another account's board lists it, with its picture and links, once the index records it.
        var row: StellarLaunch?
        for _ in 0..<36 where row == nil {
            let board = try await buyerStore.launchBoard(section: "explore", sort: "newest", query: symbol)
            row = StellarLaunchBoardModel.row(token, in: [StellarLaunchBoardModel.Lists(explore: board.launches)])
            if row == nil { try await Task.sleep(for: .seconds(5)) }
        }
        let listed = try XCTUnwrap(row, "\(symbol) on the board")
        XCTAssertEqual([listed.name, listed.symbol, listed.creator], [form.name, symbol, creator])
        XCTAssertNotNil(listed.image, "its picture")
        XCTAssertEqual(listed.description, form.description)
        XCTAssertEqual(listed.links?.website, "https://dyorhq.fun/", "the site typed bare, sent as https (the metadata writes it as a URL)")

        // The other account buys it on the curve.
        let buyerLaunches = LaunchV2Store(store: buyerStore)
        let read = try await buyerLaunches.state(token)
        let state = try XCTUnwrap(read, "a v2 launch")
        let buyQuote = try await buyerLaunches.quote(token: token, side: .buy, amount: 500_000_000)
        let buy = try await buyerLaunches.tradePlan(buyQuote, token: token, symbol: symbol, asset: state.quote)
        let bought = try await buyerStore.run(buy, reason: "Buy")
        XCTAssertEqual(bought.last?.status, "success")
        print("WP-54 bought \(symbol) with 50 XLM: \(bought.map(\.hash))")

        // The creator's My Launchpad: the coin among its launches, its creator fees to claim.
        let model = StellarLaunchpadProfileModel()
        var claim: StellarLaunchClaim?
        for _ in 0..<36 where claim == nil {
            await model.load(store: creatorStore, owner: nil)
            if let mine = model.mine, mine.created.contains(where: { $0.launch.token == token }) {
                claim = StellarLaunchClaim.claims(mine, states: model.states, fresh: model.fresh, mineCurrent: model.mineCurrent, code: { $0 })
                    .first { $0.id == "creator-\(token)" && ($0.fee?.units ?? 0) > 0 }
            }
            if claim == nil { try await Task.sleep(for: .seconds(5)) }
        }
        let fees = try XCTUnwrap(claim, "\(symbol)'s creator fees in My Launchpad")
        XCTAssertTrue(StellarLaunchFeeLines.hasClaimable([fees]), "the Claimable tile counts them")
        let feeUnits = try XCTUnwrap(fees.fee?.units)
        print("WP-54 \(symbol) creator fees to claim: \(feeUnits)")

        // Its claim pays them to the creator, and Received counts them.
        let profileLaunches = try XCTUnwrap(model.launches)
        let claimPlan = try await fees.plan(store: creatorStore, launches: profileLaunches)
        let paid = fees.paid(in: claimPlan.plan.steps.compactMap(\.intent).last?.display)
        XCTAssertEqual(fees.payee(in: claimPlan.plan.steps.compactMap(\.intent).last?.display, account: creator), creator)
        let claimed = try await creatorStore.run(claimPlan, reason: "Claim")
        XCTAssertEqual(claimed.last?.status, "success")
        print("WP-54 claimed \(symbol)'s creator fees: \(claimed.map(\.hash))")
        model.claimed(paid, by: creator)
        await model.load(store: creatorStore, owner: nil)
        let mine = try XCTUnwrap(model.mine)
        let lines = StellarLaunchFeeLines(fees: mine.fees, claims: StellarLaunchClaim.claims(mine, states: model.states, fresh: model.fresh,
                                                                                               mineCurrent: model.mineCurrent, code: { $0 }),
                                          code: { $0 }, unindexed: model.unindexed, rates: model.unindexedRates)
        let received = try XCTUnwrap(lines.received.first { $0.id == "XLM" })
        XCTAssertEqual(received.amount, StellarFormat.amount(paid?.units ?? feeUnits, code: "XLM"), "what the claim paid, received")
    }

    /// A coin the test launched: its contract and ticker, its quote asset, how much of it a buy spends, and whether it
    /// shares its fees with holders.
    private struct LiveCoin {
        let token: String
        let symbol: String
        let quote: String
        let spend: Int64
        let sharing: Bool
    }

    /// Runs `action` as its review does and returns its last transaction's hash, which settled.
    private func settled(_ action: PreparedAction, store: LiteStore, reason: String) async throws -> String {
        let run = try await store.run(action, reason: reason)
        let last = try XCTUnwrap(run.last)
        XCTAssertEqual(last.status, "success", reason)
        return last.hash
    }

    /// The coins of `coin` the account holds now, as launchpad v2's state reads them live.
    private func liveBalance(_ coin: LiveCoin, launches: LaunchV2Store) async throws -> Int64 {
        let state = try await launches.state(coin.token)
        return try XCTUnwrap(state?.you?.balance.flatMap { Int64($0) })
    }

    /// Sells `amount` of the `held` coins of `coin` as the ticket and its review do, with the quote's minimum bound, and
    /// returns the coins left, read live.
    private func sell(_ amount: Int64, of coin: LiveCoin, held: Int64, launches: LaunchV2Store, store: LiteStore,
                      hashes: inout [String]) async throws -> Int64 {
        let read = try await launches.state(coin.token)
        let state = try XCTUnwrap(read)
        let quote = try await launches.quote(token: coin.token, side: .sell, amount: amount)
        let plan = try await launches.tradePlan(quote, token: coin.token, symbol: coin.symbol, asset: state.quote)
        XCTAssertEqual(plan.bindings.minimums[state.quote.contract], quote.minOut)
        XCTAssertEqual(plan.limits[coin.token], amount)
        hashes.append(try await settled(plan, store: store, reason: "Sell"))
        print("WP-50 sold \(amount) \(coin.symbol) for at least \(quote.minOut) \(coin.quote): \(hashes.last ?? "")")
        let left = try await liveBalance(coin, launches: launches)
        XCTAssertEqual(left, held - amount, "the coins held, read live after the sale")
        return left
    }

    /// The coin's page price in its quote asset once `matches` holds, read again every 5 s for up to 3 minutes: the page
    /// answers once the indexer has recorded the coin, and keeps a live read 5 s.
    private func pagePrice(_ store: LiteStore, _ token: String, until matches: (Double) -> Bool) async throws -> Double {
        var last: Double?
        for _ in 0..<36 {
            if let price = (try? await store.launchDetail(token, candles: nil))?.launch.priceQuote.flatMap(Double.init) {
                last = price
                if matches(price) { return price }
            }
            try await Task.sleep(for: .seconds(5))
        }
        XCTFail("\(token)'s page price \(last.map { "\($0)" } ?? "unread")")
        return last ?? 0
    }

    /// The account's holdings row of `coin` once `matches` holds, read again every 5 s for up to 3 minutes: a coin is
    /// listed once the indexer has seen it held or traded, at its live balance.
    private func holdingsRow(_ coin: LiveCoin, store: LiteStore,
                             until matches: (StellarHoldings.LaunchHolding?) -> Bool) async throws -> StellarHoldings.LaunchHolding? {
        var row: StellarHoldings.LaunchHolding?
        for _ in 0..<36 {
            await store.refreshHoldings()
            row = store.holdings?.launch.first { $0.token == coin.token }
            if store.parts[.launch] == .read, matches(row) { return row }
            try await Task.sleep(for: .seconds(5))
        }
        XCTFail("\(coin.symbol)'s holdings row: \(row.map { "\($0.balance)" } ?? "none")")
        return row
    }

    /// A fresh account on the Lite server at `base`, which serves the deployment `pinned` names, set up as the app sets one
    /// up: a silent sign-in, the account (Friendbot on testnet) and Enable USDC, then its figures read. Removed from this
    /// iPhone when the test ends.
    private func liveAccount(base: URL, pinned: PinnedContracts) async throws -> (LiteSession, LiteStore, String) {
        let seed = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let address = try StellarSigner(seed: seed).address
        let activated = LiteSession.activatedKey(address)
        let signedOut = LiteSession.signedOutKey(address)
        addTeardownBlock {
            StellarKeychain.erase(account: address)
            UserDefaults.standard.removeObject(forKey: activated)
            UserDefaults.standard.removeObject(forKey: signedOut)
        }
        let keys = GatedSeedKeyProvider(address: address, methodLabel: "Email & Password", network: "testnet", seed: { seed }, ownerCheck: StellarOwnerCheck(canAuthenticate: { true }, authenticate: { _ in true }))
        let session = LiteSession(env: LiteEnvironment(apiURL: base, pinned: pinned, buildNumber: 1_000_000), stellarAddress: address,
                                  keys: keys)
        await session.run()
        XCTAssertEqual(session.state, .waiting(.setUp))
        await session.setUp(invite: nil)
        XCTAssertEqual(session.state, .ready, "steps: \(session.steps)")
        let store = try XCTUnwrap(session.store)
        async let account: Void = store.refreshAccount()
        async let fees: Void = store.refreshFees()
        _ = await (account, fees)
        return (session, store, address)
    }
}

/// What `StellarLaunchDetailView.follow` read, counted on the main actor.
@MainActor
private final class Reads {
    var count = 0
}

/// A read that hangs until opened.
@MainActor
private final class Gate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}
