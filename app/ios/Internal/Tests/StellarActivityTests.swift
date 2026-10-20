// Recent Activity on Stellar, every action verifiable on chain (docs/DESIGN-stellar-parity.md §8.12.3; WP-43): the
// notification center's filter chips (Monad's) for Stellar's sections and Home's Deposit, Withdraw and Transfer, with no
// Bridge filter; every kind of activity lists under All and under its own filter; pages append in order, each row once,
// until the last, a page with no rows is followed at once by the next, and a read for a filter no longer shown never
// lands nor holds up the next page of the one shown; a page that failed keeps the rows and says so; a
// deposit from another wallet reads as Monad's "Received" and links its transaction on StellarExpert (testnet); each
// action the app settles posts its notification once; and the screen keeps Monad's look, never the words Lite or Pro.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import XCTest

@MainActor
final class StellarActivityTests: XCTestCase {
    /// A store stand-in: the account's whole history, newest first, served a page at a time under each filter as
    /// `/v1/activity` serves it (a section, or any of some kinds; the cursor is where the page starts).
    final class History: StellarActivitySource {
        var lastError: String?
        var rows: [StellarActivityItem]
        /// The reads asked for: the filter and the cursor.
        private(set) var asked: [(section: String?, kinds: [String]?, cursor: String?)] = []
        /// The next read fails.
        var failNext = false
        /// The next read waits for `release()`.
        var holdNext = false
        private var held: CheckedContinuation<Void, Never>?

        init(_ rows: [StellarActivityItem]) { self.rows = rows }

        func release() {
            held?.resume()
            held = nil
        }

        func readActivityPage(section: String?, kinds: [String]?, cursor: String?, limit: Int) async -> (page: StellarActivityPage?, status: LiteReadStatus) {
            asked.append((section, kinds, cursor))
            if holdNext {
                holdNext = false
                await withCheckedContinuation { held = $0 }
            }
            if failNext {
                failNext = false
                lastError = "No connection."
                return (nil, .failed)
            }
            let listed = rows.filter { StellarActivityTests.admits(section: section, kinds: kinds, $0) }
            let start = cursor.flatMap(Int.init) ?? 0
            let end = min(start + limit, listed.count)
            return (StellarActivityPage(items: Array(listed[start..<end]), next: end < listed.count ? String(end) : nil, onchain: "read"), .read)
        }
    }

    /// A stand-in serving pages as the server can answer them, by cursor ("" for the first): a page can hold no rows and
    /// still have a next one (the ledger's records it read were DyorHQ's own or none of the filter's).
    final class Pages: StellarActivitySource {
        var lastError: String?
        let pages: [String: StellarActivityPage]
        /// The cursors read, in order.
        private(set) var asked: [String?] = []

        init(_ pages: [String: StellarActivityPage]) { self.pages = pages }

        func readActivityPage(section: String?, kinds: [String]?, cursor: String?, limit: Int) async -> (page: StellarActivityPage?, status: LiteReadStatus) {
            asked.append(cursor)
            guard let page = pages[cursor ?? ""] else {
                lastError = "No connection."
                return (nil, .failed)
            }
            return (page, .read)
        }
    }

    /// The server's filters (backend _shared/activity.ts): the section an item counts in, and any of the kinds asked for.
    nonisolated static func admits(section: String?, kinds: [String]?, _ item: StellarActivityItem) -> Bool {
        (section == nil || item.section == section) && (kinds == nil || kinds!.contains(item.kind))
    }

    private func row(_ n: Int, kind: String, section: String, type: String = "tx", display: String = "{}") throws -> StellarActivityItem {
        let hash = String(format: "%064x", n)
        let at = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: 1_790_000_000 - Double(n) * 60))
        return try JSONDecoder().decode(StellarActivityItem.self, from: Data("""
        {"type":"\(type)","id":"\(type == "chain" ? String(n) : hash)","kind":"\(kind)","summary":"\(kind)","status":"success","at":"\(at)",
         "section":"\(section)","hash":"\(hash)","feeCharged":"41210","feePayer":"user","display":\(display)}
        """.utf8))
    }

    /// One of each kind the account's history holds, newest first: each action DyorHQ settles in the app (its server
    /// section), and a deposit from another wallet, a send and a swap made outside DyorHQ (the ledger's, `chain`).
    private static let everyKind: [(kind: String, section: String, type: String)] = [
        ("swap", "spot", "tx"), ("swap", "launch", "tx"), ("earn_deposit", "earn", "tx"), ("earn_withdraw", "earn", "tx"),
        ("launch_create", "launch", "tx"), ("launch_buy", "launch", "tx"), ("launch_sell", "launch", "tx"), ("launch_claim", "launch", "tx"),
        ("moment_publish", "moments", "tx"), ("moment_collect", "moments", "tx"), ("moment_claim", "moments", "tx"),
        ("moment_withdraw", "moments", "tx"), ("payment", "spot", "tx"), ("trust", "account", "tx"), ("faucet", "account", "tx"),
        ("deposit", "account", "chain"), ("payment", "spot", "chain"), ("swap", "spot", "chain"),
    ]

    // MARK: - Filters

    func testTheFiltersAreMonadsChipsForStellarsSectionsAndHomesActionsWithNoBridge() {
        XCTAssertEqual(StellarActivityFilter.allCases, [.all, .swaps, .earn, .launch, .moments, .transfers, .withdrawals, .deposits])
        let titles = StellarActivityFilter.allCases.map(\.title)
        XCTAssertEqual(titles, ["All", "Swaps", "Earn", "Launch", "Moments", "Transfers", "Withdrawals", "Deposits"])
        for title in titles {
            XCTAssertFalse(title.localizedCaseInsensitiveContains("bridge"), title)
            XCTAssertNil(title.range(of: #"\b(Lite|Pro)\b"#, options: .regularExpression), title)
        }
        XCTAssertFalse(StellarActivityFilter.allCases.contains { $0.query.section == "bridge" || $0.query.kinds?.contains("bridge_out") == true })
        XCTAssertTrue(StellarActivityFilter.allCases.allSatisfy { $0.query.section == nil || $0.query.kinds == nil }, "a section or kinds, as the server takes them")
    }

    func testEveryKindOfActivityListsUnderAllAndUnderItsOwnFilter() throws {
        let rows = try Self.everyKind.enumerated().map { try row($0.offset, kind: $0.element.kind, section: $0.element.section, type: $0.element.type) }
        func listed(_ filter: StellarActivityFilter) -> [String] {
            rows.filter { Self.admits(section: filter.query.section, kinds: filter.query.kinds, $0) }.map { "\($0.type):\($0.kind)" }
        }
        XCTAssertEqual(listed(.all).count, rows.count, "All lists everything")
        XCTAssertEqual(listed(.swaps), ["tx:swap", "tx:swap", "chain:swap"], "a launch coin's swap and one made outside DyorHQ too")
        XCTAssertEqual(listed(.earn), ["tx:earn_deposit", "tx:earn_withdraw"])
        XCTAssertEqual(listed(.launch), ["tx:swap", "tx:launch_create", "tx:launch_buy", "tx:launch_sell", "tx:launch_claim"])
        XCTAssertEqual(listed(.moments), ["tx:moment_publish", "tx:moment_collect", "tx:moment_claim", "tx:moment_withdraw"])
        XCTAssertEqual(listed(.transfers), ["tx:earn_deposit", "tx:earn_withdraw"], "Home's Transfer, between Spot and Earn")
        XCTAssertEqual(listed(.withdrawals), ["tx:payment", "chain:payment"], "Home's Withdraw, and a send from another wallet app")
        XCTAssertEqual(listed(.deposits), ["tx:faucet", "chain:deposit"], "Friendbot's test XLM and a payment from another wallet")
        // Every kind but enabling an asset has a filter of its own besides All.
        let filtered = Set(StellarActivityFilter.allCases.filter { $0 != .all }.flatMap(listed))
        XCTAssertEqual(Set(rows.map { "\($0.type):\($0.kind)" }).subtracting(filtered), ["tx:trust"])
    }

    // MARK: - Pages

    func testPagesAppendInOrderEachRowOnceUntilTheLast() async throws {
        let history = History(try (0..<95).map { try row($0, kind: $0 % 2 == 0 ? "swap" : "deposit", section: $0 % 2 == 0 ? "spot" : "account",
                                                           type: $0 % 2 == 0 ? "tx" : "chain") })
        let model = StellarRecentActivityModel()
        XCTAssertEqual(StellarRecentActivityView.listing(status: model.status, hasItems: false, reading: model.reading, failure: nil), .loading)
        await model.load(history)
        XCTAssertEqual(model.items.count, StellarRecentActivityModel.pageSize)
        XCTAssertTrue(model.hasMore)
        await model.loadMore(history)
        await model.loadMore(history)
        XCTAssertFalse(model.hasMore)
        await model.loadMore(history)
        XCTAssertEqual(model.items.map(\.id), history.rows.map(\.id), "every row once, newest first")
        XCTAssertEqual(history.asked.map(\.cursor), [nil, "40", "80"], "each page from where the one before stopped; none after the last")
        XCTAssertEqual(StellarRecentActivityView.listing(status: model.status, hasItems: true, reading: false, failure: nil), .list(warning: nil))
        // A pull to refresh reads the first page again, in place of the pages listed.
        await model.load(history)
        XCTAssertEqual(model.items.count, StellarRecentActivityModel.pageSize)
        XCTAssertEqual(StellarRecentActivityModel.unique(model.items + model.items).count, model.items.count)
    }

    func testAPageWithNoRowsIsFollowedAtOnceByTheNext() async throws {
        let rows = try (0..<5).map { try row($0, kind: "swap", section: "spot") }
        let source = Pages([
            "": StellarActivityPage(items: [], next: "1", onchain: "read"),
            "1": StellarActivityPage(items: [], next: "2", onchain: "failed"),
            "2": StellarActivityPage(items: Array(rows[0..<3]), next: "3", onchain: "read"),
            "3": StellarActivityPage(items: [], next: "4", onchain: "read"),
            "4": StellarActivityPage(items: Array(rows[3...]), next: nil, onchain: "read"),
        ])
        let model = StellarRecentActivityModel()
        await model.select(.swaps, source: source)
        XCTAssertEqual(model.items.map(\.id), rows[0..<3].map(\.id), "the first rows, past two pages with none")
        XCTAssertEqual(source.asked, [nil, "1", "2"])
        XCTAssertTrue(model.hasMore)
        XCTAssertTrue(model.ledgerUnread, "a page read on the way said the ledger's payments couldn't be read")
        XCTAssertEqual(StellarRecentActivityView.listing(status: model.status, hasItems: !model.items.isEmpty, reading: model.reading, failure: model.failure), .list(warning: nil))
        // The list's end reads on past a page with no rows to the rows after it.
        await model.loadMore(source)
        XCTAssertEqual(model.items.map(\.id), rows.map(\.id))
        XCTAssertEqual(source.asked, [nil, "1", "2", "3", "4"])
        XCTAssertFalse(model.hasMore)
        XCTAssertFalse(model.loadingMore)
    }

    func testAListWithNoneOfTheFiltersRowsIsEmptyOnlyAtItsEndAndACursorThatDoesntMoveEndsIt() async {
        let none = Pages(["": StellarActivityPage(items: [], next: "1"), "1": StellarActivityPage(items: [], next: nil)])
        let model = StellarRecentActivityModel()
        await model.load(none)
        XCTAssertEqual(none.asked, [nil, "1"])
        XCTAssertFalse(model.hasMore)
        XCTAssertEqual(StellarRecentActivityView.listing(status: model.status, hasItems: !model.items.isEmpty, reading: model.reading, failure: model.failure), .empty)
        // A server that answered the same cursor again would be read forever: the list ends there.
        let stuck = Pages(["": StellarActivityPage(items: [], next: "1"), "1": StellarActivityPage(items: [], next: "1")])
        await model.load(stuck)
        XCTAssertEqual(stuck.asked, [nil, "1"])
        XCTAssertFalse(model.hasMore)
        XCTAssertEqual(StellarRecentActivityView.listing(status: model.status, hasItems: !model.items.isEmpty, reading: model.reading, failure: model.failure), .empty)
    }

    /// A pull to refresh that puts the same first page back, with the same next cursor, while the end of the list stays on
    /// screen: the end asks again (its identity is new), and the next page is read.
    func testAShortPageStillOnScreenAfterAPullToRefreshReadsOn() async throws {
        let history = History(try (0..<50).map { try row($0, kind: "swap", section: "spot") })
        let model = StellarRecentActivityModel()
        await model.load(history)
        let firstEnd = model.moreKey
        await model.readMore(history)?.value
        XCTAssertEqual([model.items.count, model.hasMore ? 1 : 0], [50, 0])
        await model.load(history)
        XCTAssertEqual([model.items.count, model.hasMore ? 1 : 0], [40, 1], "the first page again, with its next")
        XCTAssertNotEqual(model.moreKey, firstEnd, "the end of the list asks again though its next is the one it had")
        await model.readMore(history)?.value
        XCTAssertEqual(model.items.count, 50, "and its next page is read")
        XCTAssertNil(model.readMore(history), "nothing more to read")
    }

    /// Closing the screen ends the next page's read: what a request already sent reads is dropped, and nothing after it is
    /// asked for.
    func testClosingTheScreenEndsTheNextPagesRead() async throws {
        let history = History(try (0..<95).map { try row($0, kind: "swap", section: "spot") })
        let model = StellarRecentActivityModel()
        await model.load(history)
        history.holdNext = true
        let read = try XCTUnwrap(model.readMore(history))
        while history.asked.count < 2 { await Task.yield() }
        XCTAssertNil(model.readMore(history), "one read at a time")
        model.stop()
        history.release()
        await read.value
        XCTAssertEqual([model.items.count, history.asked.count], [40, 2], "its page never lands, and no page after it is asked for")
        XCTAssertFalse(model.loadingMore)
        await model.readMore(history)?.value
        XCTAssertEqual(model.items.count, 80, "the screen opened again reads on")
    }

    /// A pull to refresh while the next page is coming ends that read, and the refreshed list's own end reads at once.
    func testAPullToRefreshEndsTheNextPagesReadUnderWay() async throws {
        let history = History(try (0..<95).map { try row($0, kind: "swap", section: "spot") })
        let model = StellarRecentActivityModel()
        await model.load(history)
        history.holdNext = true
        let stale = try XCTUnwrap(model.readMore(history))
        while history.asked.count < 2 { await Task.yield() }
        await model.load(history)
        let fresh = try XCTUnwrap(model.readMore(history), "the refreshed list's end isn't held up by the read it replaced")
        history.release()
        await stale.value
        await fresh.value
        XCTAssertEqual(model.items.map(\.id), StellarRecentActivityModel.unique(model.items).map(\.id), "each row once")
        XCTAssertEqual(model.items.count, 80)
    }

    func testANewListReadsItsNextPageWhileTheOldListsNextPageIsStillComing() async throws {
        let history = History(try (0..<95).map { try row($0, kind: $0 % 2 == 0 ? "swap" : "deposit", section: $0 % 2 == 0 ? "spot" : "account",
                                                           type: $0 % 2 == 0 ? "tx" : "chain") })
        let model = StellarRecentActivityModel()
        await model.load(history)
        // The end of All's list reads its next page, slowly.
        history.holdNext = true
        let slow = Task { await model.loadMore(history) }
        while history.asked.count < 2 { await Task.yield() }
        XCTAssertTrue(model.loadingMore)
        // Swaps is picked meanwhile: its first page answers at once, and the end of its list reads its next page.
        await model.select(.swaps, source: history)
        XCTAssertEqual([model.items.count, model.hasMore ? 1 : 0, model.loadingMore ? 1 : 0], [40, 1, 0], "All's read holds nothing up")
        await model.loadMore(history)
        XCTAssertEqual(history.asked.last?.kinds, ["swap"])
        XCTAssertEqual(history.asked.last?.cursor, "40")
        XCTAssertEqual(model.items.count, 48)
        XCTAssertFalse(model.hasMore)
        history.release()
        await slow.value
        XCTAssertEqual(model.items.count, 48, "All's late page never lands under Swaps")
        XCTAssertTrue(model.items.allSatisfy { $0.kind == "swap" })
        XCTAssertFalse(model.loadingMore)
    }

    func testAFilterReadsItsOwnPagesAndAReadForAnotherNeverLands() async throws {
        let history = History(try Self.everyKind.enumerated().map { try row($0.offset, kind: $0.element.kind, section: $0.element.section, type: $0.element.type) })
        let model = StellarRecentActivityModel()
        // All's read is slow; Deposits is picked meanwhile.
        history.holdNext = true
        let slow = Task { await model.load(history) }
        while history.asked.isEmpty { await Task.yield() }
        await model.select(.deposits, source: history)
        XCTAssertEqual(model.items.map(\.kind), ["faucet", "deposit"])
        history.release()
        await slow.value
        XCTAssertEqual(model.filter, .deposits)
        XCTAssertEqual(model.items.map(\.kind), ["faucet", "deposit"], "All's late answer never lands under Deposits")
        XCTAssertEqual(history.asked.last?.kinds, ["deposit", "faucet"])
        XCTAssertNil(history.asked.last?.section)
        await model.select(.moments, source: history)
        XCTAssertEqual(history.asked.last?.section, "moments")
        XCTAssertEqual(model.items.map(\.kind), ["moment_publish", "moment_collect", "moment_claim", "moment_withdraw"])
        // A filter with none of its kind is empty, never loading.
        history.rows = []
        await model.select(.earn, source: history)
        XCTAssertEqual(StellarRecentActivityView.listing(status: model.status, hasItems: !model.items.isEmpty, reading: model.reading, failure: model.failure), .empty)
    }

    func testAPageThatFailedKeepsTheRowsAndSaysSo() async throws {
        let history = History(try (0..<50).map { try row($0, kind: "swap", section: "spot") })
        let model = StellarRecentActivityModel()
        history.failNext = true
        await model.load(history)
        XCTAssertEqual(StellarRecentActivityView.listing(status: model.status, hasItems: false, reading: false, failure: model.failure), .failed("No connection."))
        await model.load(history)
        XCTAssertEqual(model.items.count, 40)
        history.failNext = true
        await model.loadMore(history)
        XCTAssertEqual([model.items.count, model.moreFailure == "No connection." ? 1 : 0], [40, 1], "the rows stay, under what went wrong")
        await model.loadMore(history)
        XCTAssertEqual([model.items.count, model.moreFailure == nil ? 1 : 0], [50, 1], "Retry reads the page again")
        history.failNext = true
        await model.load(history)
        XCTAssertEqual(StellarRecentActivityView.listing(status: model.status, hasItems: true, reading: false, failure: model.failure), .list(warning: "No connection."))
        XCTAssertEqual(model.items.count, 50)
    }

    func testTheLedgersPaymentsUnreadAreSaid() async throws {
        final class Unread: StellarActivitySource {
            var lastError: String?
            func readActivityPage(section: String?, kinds: [String]?, cursor: String?, limit: Int) async -> (page: StellarActivityPage?, status: LiteReadStatus) {
                (StellarActivityPage(items: [], next: nil, onchain: "failed"), .read)
            }
        }
        let model = StellarRecentActivityModel()
        await model.load(Unread())
        XCTAssertTrue(model.ledgerUnread, "Part of your history couldn't be read just now…")
    }

    // MARK: - Rows

    func testADepositFromAnotherWalletReadsAsReceivedAndLinksItsTransactionOnStellarExpert() throws {
        let friend = "GAMX62ZD4FWIKMWGVPEDR6WNL2TYTPQMO2ZJEAZUAON7VCZ5G2GWDF7W"
        let deposit = try row(7, kind: "deposit", section: "account", type: "chain", display: #"{"asset":"XLM","amount":"25","from":"\#(friend)"}"#)
        let shown = StellarActivityPresenter.present(deposit)
        XCTAssertEqual(shown.symbol, "arrow.down")
        XCTAssertEqual(shown.title, .received(code: "XLM"))
        XCTAssertEqual(shown.subtitle, .from(address: friend, amount: StellarActivityAmount(units: 250_000_000, code: "XLM")))
        XCTAssertEqual(StellarAccountID(friend)?.short, "GAMX…DF7W")
        let page = try XCTUnwrap(deposit.hash.flatMap { StellarExplorer.transaction($0, network: .testnet) })
        XCTAssertEqual(page.absoluteString, "https://stellar.expert/explorer/testnet/tx/\(String(format: "%064x", 7))")
        XCTAssertNil(StellarActivityRow.statusText(deposit.status), "settled: no pending or failed words")
    }

    // MARK: - Notifications

    func testEachActionTheAppSettlesPostsOnce() {
        let suite = "StellarActivityTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        var posts: [StellarActivityRecorder.Post] = []
        let owner = Address(data: Data(repeating: 4, count: 20))!
        let recorder = StellarActivityRecorder(owner: owner, isTestnet: true, defaults: defaults) { posts.append($0) }
        let account = StrKey.accountID([UInt8](repeating: 9, count: 32))
        let actions: [(String, LiteSection, AppNotification.Kind)] = [
            ("swap", .spot, .swap), ("earn_deposit", .earn, .transaction), ("earn_withdraw", .earn, .transaction),
            ("launch_create", .launch, .transaction), ("launch_buy", .launch, .transaction), ("launch_sell", .launch, .transaction),
            ("launch_claim", .launch, .transaction), ("moment_publish", .moments, .moments), ("moment_collect", .moments, .moments),
            ("moment_claim", .moments, .moments), ("payment", .spot, .transaction),
        ]
        for (n, (kind, section, _)) in actions.enumerated() {
            let action = LiteSettledAction(planId: "plan-\(n)", kind: kind, title: kind, body: "", section: section, reference: nil, hashes: ["h\(n)"], at: Date())
            recorder.record(action, account: account)
            recorder.record(action, account: account)
        }
        XCTAssertEqual(posts.map(\.title), actions.map(\.0), "each once")
        XCTAssertEqual(posts.map(\.kind), actions.map(\.2))
        // Enabling an asset and Friendbot's test XLM post nothing: Recent Activity lists them.
        recorder.record(LiteSettledAction(planId: "trust", kind: "trust", title: "", body: "", section: .account, reference: nil, hashes: [], at: Date()), account: account)
        XCTAssertEqual(posts.count, actions.count)
    }

    // MARK: - Source rules

    /// Recent Activity's sources, read from this checkout.
    private func source(_ path: String) throws -> String {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarActivityTests.swift → Tests → Internal → ios
        return try String(contentsOf: ios.appendingPathComponent("DyorHQ/Lite/\(path)"), encoding: .utf8)
    }

    func testRecentActivityKeepsMonadsLook() throws {
        let view = try source("Profile/StellarRecentActivityView.swift")
        let row = try source("Design/StellarActivityRow.swift")
        // The notification center's chips (NotificationCenterView.chip), filled with the brand colour when picked.
        XCTAssertTrue(view.contains(".background(selected ? Color.brand : Color(.secondarySystemGroupedBackground), in: Capsule())"))
        // Monad's empty, loading and history-unread words.
        for words in ["\"No Activity Yet\"", "\"Loading activity…\"", "\"Start Trading\"", "\"Nothing here yet\"",
                      "Part of your history couldn't be read just now, so some activity may be missing. Pull to refresh."] {
            XCTAssertTrue(view.contains(words), words)
        }
        XCTAssertTrue(row.contains("StellarExplorer.transaction($0, network: LiteGate.pinned.network)"), "each row's transaction, on the pinned network")
        XCTAssertTrue(row.contains(#"Text("View on StellarExpert", tableName: "StellarCommon""#))
        for (name, text) in [("view", view), ("row", row)] {
            XCTAssertNil(text.range(of: #"Text\("[^"]*\b(Lite|Pro)\b"#, options: .regularExpression), name)
        }
        // A filter's reads are the screen's: a newer pick, a pull to refresh or closing the screen ends them. The end of
        // the list reads the next page through the model, with an identity new for each page that lands; a row's
        // `.task` in this List ended before the page landed.
        XCTAssertTrue(view.contains(".id(model.moreKey)\n                        .onAppear { model.readMore(store) }"))
        XCTAssertTrue(view.contains(".onDisappear { model.stop() }"))
        XCTAssertFalse(view.contains("model.items.last?.id"))
        XCTAssertFalse(view.contains(".task { if item.id"))
        XCTAssertTrue(view.contains("chip(filter, selected: picked == filter) { picked = filter }"))
        XCTAssertFalse(view.contains("Task { await model.select("))
        // No Bridge filter (WP-48); a bridge transfer from before still has its row's words ("Bridged USDC").
        XCTAssertFalse(view.contains("Bridge"))
        XCTAssertFalse(try source("Profile/StellarRecentActivityModel.swift").contains("case bridge"))
    }
}
