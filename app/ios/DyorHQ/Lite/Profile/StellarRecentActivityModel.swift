// What Recent Activity on Stellar lists, a page at a time, under each of its filters (docs/DESIGN-stellar-parity.md
// §8.12.3; WP-43). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import Foundation
import StellarKit

/// What Recent Activity reads from the account's store: a page of its whole history (`LiteStore.readActivityPage`, with
/// the account's payments on the ledger), never the shared `LiteStore.activity`. `LiteStore` in the app; a stand-in in
/// tests.
@MainActor
protocol StellarActivitySource: AnyObject {
    /// The last read's failure, in the current language.
    var lastError: String? { get }
    func readActivityPage(section: String?, kinds: [String]?, cursor: String?, limit: Int) async -> (page: StellarActivityPage?, status: LiteReadStatus)
}

extension LiteStore: StellarActivitySource {}

/// Recent Activity's filters: the notification center's chips (Monad), for Stellar's sections and Home's Deposit,
/// Withdraw and Transfer. Each is a read of its own, so every page of it holds only its kind of activity. There is no
/// Bridge filter (the Bridge is removed from Stellar for now, WP-48); a bridge transfer from before lists under All.
enum StellarActivityFilter: String, CaseIterable, Identifiable {
    case all, swaps, earn, launch, transfers, withdrawals, deposits

    var id: String { rawValue }

    /// The chip's name, in the app's language: Monad's own where Monad has the word.
    var title: String {
        switch self {
        case .all: tr(LocalizedStringResource("notificationFilter.all", defaultValue: "All", comment: "Notification center filter: every kind of notification [tight]"))
        case .swaps: tr(LocalizedStringResource("Swaps", comment: "A notification center filter [tight]"))
        case .earn: MenuItem.earnTitle
        case .launch: tr(LocalizedStringResource("Launch", comment: "A noun: the Launch tab, the launchpad's coins [tight]"))
        case .transfers:
            liteTr(LocalizedStringResource("Transfers", table: "StellarProfile", comment: "[tight] A filter of Recent Activity on Stellar, in Profile: moves between the wallet (Spot) and Earn, as Home's Transfer makes them"))
        case .withdrawals:
            liteTr(LocalizedStringResource("Withdrawals", table: "StellarProfile", comment: "[tight] A filter of Recent Activity on Stellar, in Profile: assets sent from the wallet to another account, as Home's Withdraw sends them"))
        case .deposits:
            liteTr(LocalizedStringResource("Deposits", table: "StellarProfile", comment: "[tight] A filter of Recent Activity on Stellar, in Profile: assets that came into the wallet from another account, and the test XLM Friendbot gave"))
        }
    }

    /// What the filter asks `/v1/activity` for: a section, or any of some kinds.
    /// - Swaps: every swap, a launch coin's too, and one made outside DyorHQ;
    /// - Earn, Launch: the section's whole history (a launch coin's swaps count in Launch);
    /// - Transfers: supplies to Earn and withdrawals back to the wallet, Home's Transfer between Spot and Earn;
    /// - Withdrawals: sends to another account, to one or to many (a dispersal), from DyorHQ or from another wallet app;
    /// - Deposits: payments from another account, and Friendbot's test XLM.
    var query: (section: String?, kinds: [String]?) {
        switch self {
        case .all: (nil, nil)
        case .swaps: (nil, ["swap"])
        case .earn: ("earn", nil)
        case .launch: ("launch", nil)
        case .transfers: (nil, ["earn_deposit", "earn_withdraw"])
        case .withdrawals: (nil, ["payment", "disperse"])
        case .deposits: (nil, ["deposit", "faucet"])
        }
    }
}

/// Recent Activity's list under its filter: the first page on opening, a pull to refresh or a new filter, and the next
/// one as the list reaches its end. Pages are newest first, each starting where the one before stopped (the server's
/// cursor), so a row shows once; a page with no rows is followed at once by the next. A read for a filter no longer
/// shown, or overtaken by a newer one, never lands, and never holds up the reads of the list that replaced it. The next
/// page's read is the list's own (`readMore`): a new first page, another filter or the screen closing (`stop`) ends it.
@MainActor
@Observable
final class StellarRecentActivityModel {
    /// Rows asked for per page.
    static let pageSize = 40

    private(set) var filter: StellarActivityFilter = .all
    private(set) var items: [StellarActivityItem] = []
    /// How the first page's last read went: `.unread` until it answers for this filter.
    private(set) var status: LiteReadStatus = .unread
    /// Why the last read of the first page failed, in the current language.
    private(set) var failure: String?
    /// A first page is being read (the first one, a pull to refresh, Retry or a new filter).
    private(set) var reading = false
    /// The next page of the list shown is being read.
    var loadingMore: Bool { moreFor == loads }
    /// Why the next page couldn't be read; Retry reads it again.
    private(set) var moreFailure: String?
    /// The account's payments on the ledger couldn't be read for this list: DyorHQ's own rows show, and some may be
    /// missing.
    private(set) var ledgerUnread = false
    /// The next page's cursor; nil after the last page.
    private(set) var next: String?

    /// Counts first-page reads: only the newest one, and the pages that follow it, publish what they read.
    private var loads = 0
    /// The first-page read whose list's next page is being read.
    private var moreFor: Int?
    /// Counts the pages that landed, first pages and next pages.
    private var landed = 0
    /// The next page's read that `readMore` started, until it ends or `stop` ends it.
    private var moreTask: (id: Int, task: Task<Void, Never>)?
    private var moreTasks = 0

    /// Whether more rows follow the ones listed.
    var hasMore: Bool { next != nil }

    /// What the end of the list asks the next page by: new for each page that lands, so an end still on screen (a short
    /// page, or a pull to refresh that put the same first page back) asks again.
    var moreKey: Int { landed }

    /// Shows `filter`, read from its first page; its rows replace the last filter's at once.
    func select(_ filter: StellarActivityFilter, source: StellarActivitySource?) async {
        guard filter != self.filter else { return }
        self.filter = filter
        items = []
        next = nil
        status = .unread
        failure = nil
        moreFailure = nil
        ledgerUnread = false
        await load(source)
    }

    /// The first page of the filter's rows: on opening, a pull to refresh and Retry. The rows shown stay until it answers.
    func load(_ source: StellarActivitySource?) async {
        guard let source else { return }
        stop()
        loads += 1
        let load = loads
        let filter = self.filter
        reading = true
        defer { if load == loads { reading = false } }
        let read = await readPages(source, filter, from: nil, load: load)
        guard load == loads, filter == self.filter, !Task.isCancelled else { return }
        status = read.status
        switch read.status {
        case .read:
            let page = read.page ?? StellarActivityPage(items: [])
            items = Self.unique(page.items)
            next = page.next
            ledgerUnread = read.ledgerUnread
            failure = nil
            moreFailure = nil
            landed += 1
        case .needsSignIn:
            items = []
            next = nil
        default:
            // The rows read before stay, under what went wrong.
            failure = source.lastError
        }
    }

    /// The page after the rows listed, when there is one and none is being read for this list.
    func loadMore(_ source: StellarActivitySource?) async {
        guard let source, let cursor = next, !loadingMore, !reading else { return }
        let load = loads
        let filter = self.filter
        moreFor = load
        moreFailure = nil
        defer { if moreFor == load { moreFor = nil } }
        let read = await readPages(source, filter, from: cursor, load: load)
        guard load == loads, filter == self.filter, cursor == next, !Task.isCancelled else { return }
        guard read.status == .read, let page = read.page else {
            moreFailure = source.lastError ?? liteTr(LocalizedStringResource("Your Stellar activity couldn't be read just now. Pull to refresh.", table: "StellarProfile", comment: "Recent Activity on Stellar, in Profile: the account's activity couldn't be read (the service didn't answer). Stellar is never translated"))
            return
        }
        items = Self.unique(items + page.items)
        next = page.next
        if read.ledgerUnread { ledgerUnread = true }
        landed += 1
    }

    /// Reads the next page for the end of the list or Retry, once at a time: the list's own read, which `stop` ends.
    @discardableResult
    func readMore(_ source: StellarActivitySource?) -> Task<Void, Never>? {
        guard moreTask == nil, hasMore else { return nil }
        moreTasks += 1
        let id = moreTasks
        let task = Task { [weak self] in
            await self?.loadMore(source)
            if self?.moreTask?.id == id { self?.moreTask = nil }
        }
        moreTask = (id, task)
        return task
    }

    /// Ends the next page's read: the screen closed, or a first page replaces the list. A request already sent
    /// finishes, and what it read is dropped; no page after it is asked for.
    func stop() {
        moreTask?.task.cancel()
        moreTask = nil
    }

    /// `filter`'s page from `cursor`, and the pages after it while one has no rows: the server ends a page early, even
    /// with none, when the ledger's records it read were DyorHQ's own or none of the filter's, and the next page carries
    /// on. Stops at a page with rows, the last page, a failed read, or a read overtaken by a newer one; a cursor that
    /// doesn't move ends the list. `ledgerUnread`: a page read said the ledger's payments couldn't be read.
    private func readPages(_ source: StellarActivitySource, _ filter: StellarActivityFilter, from cursor: String?, load: Int) async
        -> (page: StellarActivityPage?, status: LiteReadStatus, ledgerUnread: Bool) {
        var cursor = cursor
        var ledgerUnread = false
        while true {
            let read = await source.readActivityPage(section: filter.query.section, kinds: filter.query.kinds, cursor: cursor, limit: Self.pageSize)
            guard read.status == .read, let page = read.page else { return (read.page, read.status, ledgerUnread) }
            ledgerUnread = ledgerUnread || page.onchain == "failed"
            guard page.items.isEmpty, let next = page.next, load == loads, filter == self.filter, !Task.isCancelled else {
                return (page, .read, ledgerUnread)
            }
            guard next != cursor else { return (StellarActivityPage(items: [], next: nil, onchain: page.onchain), .read, ledgerUnread) }
            cursor = next
        }
    }

    /// The other accounts the rows name (a send's recipient, a deposit's sender), each once, in the rows' order: their
    /// public profiles are read together, as the list lands, so each row shows its handle and photo.
    var counterparties: [String] { Self.counterparties(items) }

    static func counterparties(_ items: [StellarActivityItem]) -> [String] {
        var seen = Set<String>()
        return items.compactMap { item in StellarActivityPresenter.present(item).subtitle.flatMap(StellarActivityRow.counterparty) }
            .filter { seen.insert($0).inserted }
    }

    /// `items` with each row once, the first kept: pages never overlap, and a row the server listed twice still shows once.
    static func unique(_ items: [StellarActivityItem]) -> [StellarActivityItem] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }
}
#endif
