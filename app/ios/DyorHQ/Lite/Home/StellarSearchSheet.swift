// Stellar copy of ios/DyorHQ/Swap/SwapView.swift TokenPickerSheet (42cd8c7 sha256:0e973d807f7f)
// The Stellar search (docs/DESIGN-stellar-parity.md §8.4). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// What a search is for: browsing from Home's header, or picking the asset to pay with or to receive in Swap.
enum StellarSearchPurpose {
    case browse, pay, receive
}

/// One asset or coin as the search lists it.
struct StellarSearchEntry: Identifiable, Hashable {
    enum Kind: Hashable {
        /// One of the registry's assets (XLM, USDC, Blend's test USDC).
        case registry
        /// A DyorHQ launch's coin.
        case launch
        /// A graduated DyorHQ Moment's coin.
        case moment
        /// A classic asset outside the registry ("CODE:G…").
        case classic
        /// Any other token, by its contract.
        case contract
    }

    /// What `onPick` gets: the registry id, the classic asset's "CODE:G…" or the token's contract.
    let id: String
    let kind: Kind
    let code: String
    let name: String?
    let contract: String?
    /// The classic asset, for its logo by issuer: "native", "USDC:G…".
    let classic: String?
    /// A launch's art, or a Moment's coin's picture (its Moment's).
    let image: String?
    let verified: Bool
    /// The server's words about it ("launch", "moment", "lookAlike", "unverified", "testAsset").
    let badges: [String]
    /// A look-alike's: the code it reads as, as the server names it ("U5DC" reads as USDC); nil for anything else, and
    /// from a server that doesn't name it (its warning then names its own code).
    let imitates: String?
    /// What the account holds, in base units (0 when nothing, or not known).
    let units: Int64
    let decimals: Int
    /// A launch not yet in its pool (on its curve, graduating or refunding): it trades on its Launch page, never in Swap.
    /// False when its phase isn't known; Swap says so then.
    let onCurve: Bool

    var held: Bool { units > 0 }

    /// The label its row shows: a look-alike's warning, Unverified, DyorHQ Launch or Moment, or Blend test
    /// (`StellarTokenBadge`).
    var badge: StellarTokenBadge.Kind? { StellarTokenBadge.kind(badges: badges, verified: verified, code: code, imitates: imitates) }

    /// The second line of its row: its name, else the account that issues it, else its contract.
    var detail: String {
        if let name, !name.isEmpty { return name }
        if let issuer = classic?.split(separator: ":").last.flatMap({ StellarAccountID(String($0)) }) { return issuer.short }
        return contract.flatMap(StellarAccountID.init)?.short ?? id
    }
}

/// The search's lists, worked out on the phone from what it has read, as Monad's `TokenPickerList` works out the token
/// picker's: the main list of the registry's assets and the DyorHQ coins the account holds (the held ones first, each
/// group in its own order), a pasted address's assets and the server's DyorHQ launches and Moment coins while searching,
/// and the account's unverified assets and look-alikes only when a search matches them.
enum StellarSearchList {
    /// What is searched for: the query trimmed, and an address in capitals, as Stellar writes one (a token's contract, an
    /// account, or a classic asset's issuer), so a pasted address is found in any case. A code keeps the case it was
    /// typed in: Stellar tells "usdc" and "USDC" apart. The server reads its `q` the same way.
    static func searchText(_ query: String) -> String {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = query.uppercased()
        if StrKey.isValid(.contract, upper) || StrKey.isValid(.accountID, upper) { return upper }
        let parts = query.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 {
            let classic = "\(parts[0]):\(parts[1].uppercased())"
            if StellarTokenDetailView.isClassicID(classic) { return classic }
        }
        return query
    }

    /// The longest search the server reads: a CODE:G… (12 + 1 + 56 characters).
    static let longestSearch = 69

    /// Whether `text` (`searchText`) is asked of the server: from two characters to the longest it reads, and never a
    /// secret pasted by mistake, which no search needs: a Stellar secret key (S…), a 64-digit hex key (a Monad one), or a
    /// recovery phrase's twelve words or more.
    static func asksServer(_ text: String) -> Bool {
        guard (2...longestSearch).contains(text.count), !StrKey.isValid(.seed, text.uppercased()) else { return false }
        let hex = text.hasPrefix("0x") || text.hasPrefix("0X") ? text.dropFirst(2) : Substring(text)
        if hex.count == 64, hex.allSatisfy(\.isHexDigit) { return false }
        return text.split(whereSeparator: \.isWhitespace).count < 12
    }

    /// The server's answer for `text` (`/v1/assets?q=`): the public search, with or without an account. A read that
    /// fails throws, so that it never reads as a search that matched nothing. What the account holds comes from its
    /// holdings (`registry`, `heldLaunches`, `heldOthers`), never from the search's `held`, so the search names no account:
    /// the server reads no account for it, and an expired session's renewal never holds a search up.
    @MainActor
    static func ask(_ text: String, session: LiteSession) async throws -> [StellarAssetResult] {
        try await session.publicReads.searchAssets(text)
    }

    /// What the main list's footer says: nothing while something is listed, the look-up of a pasted address or the
    /// server's search under way, that nothing matches, or that the server's search failed (with Retry), whatever else is
    /// listed, since what it would have found is missing.
    enum Footer: Equatable {
        case none
        case lookingUp
        case searching
        case noMatch
        case failed(String)
    }

    /// `lookingUp`: the server's answer for what is typed is still to come (`isPending`, or Retry asking again), so
    /// nothing reads as no match before it came; `address`: what is typed is an address, looked up as one.
    static func footer(noMatch: Bool, lookingUp: Bool, failure: String?, address: Bool = true) -> Footer {
        if let failure { return .failed(failure) }
        guard noMatch else { return .none }
        guard lookingUp else { return .noMatch }
        return address ? .lookingUp : .searching
    }

    /// Whether the server is to answer for `text` (`searchText`) and hasn't yet: its last answer, if any, is for
    /// `searched`, an earlier text. The server alone finds DyorHQ's launches and Moment coins by name, so until it
    /// answered the search hasn't found nothing.
    static func isPending(_ text: String, searched: String) -> Bool {
        asksServer(text) && searched != text
    }

    /// The account that issues a classic asset ("CODE:G…"); nil for XLM and anything else.
    static func issuer(of classic: String?) -> String? {
        guard let classic, StellarTokenDetailView.isClassicID(classic) else { return nil }
        return classic.split(separator: ":").last.map(String.init)
    }

    /// Whether `entry` is what `query` asks for: its code or name holds it, ignoring case, or its id, contract or classic
    /// asset is it, or it is a classic asset of that issuer (a pasted address, in any case); every entry matches an
    /// empty query.
    static func matches(_ entry: StellarSearchEntry, query: String) -> Bool {
        let query = searchText(query)
        guard !query.isEmpty else { return true }
        if entry.code.localizedCaseInsensitiveContains(query) || (entry.name?.localizedCaseInsensitiveContains(query) ?? false) { return true }
        return [entry.id, entry.contract, entry.classic, issuer(of: entry.classic)].contains { $0 == query }
    }

    /// Whether `query` is an address to look up: a token's contract (C…), an issuer (G…) or a classic asset ("CODE:G…"),
    /// in any case.
    static func isAddress(_ query: String) -> Bool {
        let query = searchText(query)
        return StrKey.isValid(.contract, query) || StrKey.isValid(.accountID, query) || StellarTokenDetailView.isClassicID(query)
    }

    /// The main list: `registry` then `launches` (the DyorHQ coins the account holds: its launches', then its Moments'),
    /// those matching `query`, the held ones first, each group in its given order. Never an unverified asset or a
    /// look-alike (`unverified(_:query:excluding:)` lists those).
    static func main(registry: [StellarSearchEntry], launches: [StellarSearchEntry], query: String) -> [StellarSearchEntry] {
        let listed = (registry + launches).filter { !isWarned($0) && matches($0, query: query) }
        return listed.enumerated().sorted { a, b in
            a.element.held != b.element.held ? a.element.held : a.offset < b.offset
        }.map(\.element)
    }

    /// The account's assets DyorHQ doesn't list and its look-alikes (a launch or Moment coin someone sent it included)
    /// that a search matches (none without a search), but `excluding`, those a pasted address already shows.
    static func unverified(_ held: [StellarSearchEntry], query: String, excluding: Set<String>) -> [StellarSearchEntry] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return held.filter { isWarned($0) && !excluding.contains($0.id) && matches($0, query: query) }
    }

    /// Whether `entry`'s row warns about it: Unverified, or a look-alike's "Not the real …".
    static func isWarned(_ entry: StellarSearchEntry) -> Bool {
        switch entry.badge {
        case .unverified?, .imitation?: return true
        case .launch?, .moment?, .testAsset?, .new?, nil: return false
        }
    }

    /// What the unverified section's footer says to check before a trade, as the token page's Unverified card does: a
    /// classic asset's issuer, a token's contract (a launch coin someone sent the account is a contract, with no issuer),
    /// or both while the section lists both.
    enum Check: Equatable {
        case issuer, contract, both
    }

    /// What to check of the `unverified` the section lists: the issuer when each is a classic asset, the contract when
    /// none is.
    static func check(_ unverified: [StellarSearchEntry]) -> Check {
        let classic = unverified.filter { $0.kind == .classic }.count
        if classic == unverified.count { return .issuer }
        return classic == 0 ? .contract : .both
    }

    /// A pasted address's assets, from the server's answer: the one that is it (a contract, a classic asset), or those
    /// its issuer issues (a G…), in the server's order, but those a list shows already.
    static func byAddress(_ query: String, results: [StellarAssetResult], shown: Set<String>, phases: [String: String] = [:]) -> [StellarSearchEntry] {
        guard isAddress(query) else { return [] }
        let query = searchText(query)
        return results.filter { result in
            !shown.contains(result.id) && [result.id, result.contract, result.classic, issuer(of: result.classic)].contains { $0 == query }
        }.map { entry($0, phases: phases) }
    }

    /// The server's DyorHQ launches that match `query`, but those a list shows already.
    static func launches(_ results: [StellarAssetResult], query: String, shown: Set<String>, phases: [String: String] = [:]) -> [StellarSearchEntry] {
        results.filter { $0.kind == "launch" && !shown.contains($0.id) }.map { entry($0, phases: phases) }.filter { matches($0, query: query) }
    }

    /// The server's graduated Moment coins, but those a list shows already: found by their ticker, their Moment's name or
    /// title, or their address, so kept as the server matched them. One the account holds is its `held` row, with what it
    /// holds.
    static func moments(_ results: [StellarAssetResult], shown: Set<String>, held: [StellarSearchEntry] = []) -> [StellarSearchEntry] {
        results.filter { $0.kind == "moment" && !shown.contains($0.id) }.map { result in held.first { $0.id == result.id } ?? entry(result) }
    }

    /// The server's words about a search result, as a market row's badges say them: a registry asset's own (Blend's test
    /// USDC's "testAsset"), a launch or a Moment's coin, a look-alike of either (the search marks it unverified), or an
    /// asset DyorHQ doesn't list.
    static func badges(of result: StellarAssetResult) -> [String] {
        switch result.kind {
        case "registry": return result.badges ?? []
        case "launch": return result.verified ? ["launch"] : ["launch", "lookAlike"]
        case "moment": return result.verified ? ["moment"] : ["moment", "lookAlike"]
        default: return ["unverified"]
        }
    }

    /// A search result's row, with the picture the server gave it (a Moment's coin wears its Moment's). A launch is on its
    /// curve by its phase: the server's, else `phases` (what Top Tokens and the board read), else not known, and then
    /// never marked so (Swap says it has no route).
    static func entry(_ result: StellarAssetResult, phases: [String: String] = [:]) -> StellarSearchEntry {
        let kind: StellarSearchEntry.Kind
        switch result.kind {
        case "registry": kind = .registry
        case "launch": kind = .launch
        case "moment": kind = .moment
        case "classic": kind = .classic
        default: kind = .contract
        }
        let phase = kind == .launch ? result.phase ?? phases[result.id] : nil
        return StellarSearchEntry(id: result.id, kind: kind, code: result.code, name: result.name, contract: result.contract,
                                  classic: result.classic, image: result.image, verified: result.verified, badges: badges(of: result),
                                  imitates: result.imitates, units: 0, decimals: StellarFormat.decimals,
                                  onCurve: phase.map { $0 != "graduated" } ?? false)
    }

    /// The launches' phases the phone has read, by token: Top Tokens' rows and the launch board's.
    static func phases(markets: [StellarMarketRow], launches: [StellarLaunch]) -> [String: String] {
        var phases: [String: String] = [:]
        for launch in launches { phases[launch.token] = launch.phase ?? (launch.graduated ? "graduated" : launch.completed ? "completed" : "curve") }
        for row in markets where row.kind == "launch" { if let phase = row.launch?.phase { phases[row.id] = phase } }
        return phases
    }

    /// The registry's assets, in its order, with what the account holds of each: every listed one, and an unlisted one
    /// (Blend's test USDC) only while the account holds some.
    static func registry(_ assets: [AssetInfo], holdings: StellarHoldings?, account: AccountView?) -> [StellarSearchEntry] {
        assets.compactMap { asset in
            let units = Self.units(asset.id, contract: asset.contract, holdings: holdings, account: account)
            let listed = asset.listed != false
            guard listed || units > 0 else { return nil }
            return StellarSearchEntry(id: asset.id, kind: .registry, code: asset.code, name: asset.name, contract: asset.contract,
                                      classic: asset.classic, image: nil, verified: true, badges: listed ? [] : ["testAsset"],
                                      imitates: nil, units: units, decimals: asset.decimals, onCurve: false)
        }
    }

    /// The registry's assets as Top Tokens lists them, for a search opened before the account's configuration is read.
    static func registry(_ rows: [StellarMarketRow], holdings: StellarHoldings?, account: AccountView?) -> [StellarSearchEntry] {
        rows.filter { $0.kind == "registry" }.map { row in
            StellarSearchEntry(id: row.id, kind: .registry, code: row.code, name: row.name, contract: row.contract, classic: row.classic,
                               image: nil, verified: row.verified, badges: row.badges, imitates: row.imitates,
                               units: units(row.id, contract: row.contract, holdings: holdings, account: account), decimals: row.decimals,
                               onCurve: false)
        }
    }

    /// The launch coins the account holds, as its holdings list them, each a look-alike when the server says so anywhere
    /// the phone read it (`isLookAlike`): it then keeps the server's warning, naming the code it reads as when the server
    /// does, and lists with the unverified assets, never in the main list.
    static func heldLaunches(_ holdings: StellarHoldings?, results: [StellarAssetResult] = [], launches: [StellarLaunch] = []) -> [StellarSearchEntry] {
        (holdings?.launch ?? []).map { coin in
            let found = results.first { $0.kind == "launch" && $0.id == coin.token }
            let lookAlike = isLookAlike(coin, found: found, read: launches.first { $0.token == coin.token })
            return StellarSearchEntry(id: coin.token, kind: .launch, code: coin.symbol, name: coin.name, contract: coin.token, classic: nil,
                                      image: coin.image, verified: !lookAlike, badges: lookAlike ? ["launch", "lookAlike"] : ["launch"],
                                      imitates: lookAlike ? coin.imitates ?? found?.imitates : nil, units: Int64(coin.balance) ?? 0,
                                      decimals: StellarFormat.decimals, onCurve: coin.phase != "graduated")
        }
    }

    /// The Moment coins the account holds, as its holdings list them (a Moment's coin in the account, once it graduated),
    /// named by its Moment's title, each a look-alike when the server says so anywhere the phone read it: its holding
    /// (`lookAlike`), the account's balances (its row unverified) or the server's search (its answer unverified). A
    /// look-alike keeps the server's warning, naming the code it reads as when the server does, and lists with the
    /// unverified assets, never in the main list: the Moments contract takes any ticker.
    static func heldMoments(_ holdings: StellarHoldings?, results: [StellarAssetResult] = [], account: AccountView? = nil) -> [StellarSearchEntry] {
        (holdings?.moments.holdings ?? []).compactMap { moment in
            guard let coin = moment.coin, let units = Int64(moment.balance), units > 0 else { return nil }
            let found = results.first { $0.kind == "moment" && $0.id == coin }
            let row = account?.balances.first { $0.asset == coin || $0.contract == coin }
            let lookAlike = moment.lookAlike == true || row?.verified == false || found?.verified == false
            return StellarSearchEntry(id: coin, kind: .moment, code: moment.symbol, name: moment.title, contract: coin, classic: nil,
                                      image: moment.image, verified: !lookAlike, badges: lookAlike ? ["moment", "lookAlike"] : ["moment"],
                                      imitates: lookAlike ? moment.imitates ?? row?.imitates ?? found?.imitates : nil, units: units,
                                      decimals: StellarFormat.decimals, onCurve: false)
        }
    }

    /// Whether a held launch coin is a look-alike: as its holding says (`lookAlike`), or as the server's search answered
    /// for it (`found`, unverified) or the launch board read it (`read`). A launch token moves without a trustline, so
    /// anyone can send one called USDC to any account: one word from the server is enough, and a server whose holdings
    /// don't say still warns through the others.
    static func isLookAlike(_ coin: StellarHoldings.LaunchHolding, found: StellarAssetResult?, read: StellarLaunch?) -> Bool {
        coin.lookAlike == true || found?.verified == false || read?.lookAlike == true
    }

    /// The account's assets outside the registry: its other trustlines and tokens, each with what it holds.
    static func heldOthers(_ holdings: StellarHoldings?, registry: Set<String>) -> [StellarSearchEntry] {
        (holdings?.spot ?? []).filter { !registry.contains($0.id) && $0.kind != "registry" }.map { row in
            StellarSearchEntry(id: row.id, kind: row.classic == nil ? .contract : .classic, code: row.code, name: row.name,
                               contract: row.contract, classic: row.classic, image: nil, verified: row.verified, badges: row.badges,
                               imitates: nil, units: row.units, decimals: row.decimals, onCurve: false)
        }
    }

    /// What the account holds of an asset, in base units: its holdings' row, else its balances'.
    static func units(_ id: String, contract: String, holdings: StellarHoldings?, account: AccountView?) -> Int64 {
        if let row = holdings?.spot.first(where: { $0.id == id || $0.contract == contract }) { return row.units }
        return account?.balances.first { $0.asset == id || $0.contract == contract }?.units ?? 0
    }
}

/// The search over Stellar's assets and launches, as a sheet with its Cancel, laid out as Monad's token picker: a
/// pasted address's assets, the registry's assets and the DyorHQ coins the account holds (the held ones first), the
/// server's DyorHQ launches and Moment coins while searching, and the account's unverified assets and look-alikes when
/// a search matches them (a look-alike launch or Moment coin someone sent the account included, which keeps its
/// warning). A name or code, a contract (C…), an issuer (G…) or a classic asset (CODE:G…) finds what the server knows,
/// with or without the account. `onPick` gets the asset id or the coin's contract. To pay with or receive in Swap, a
/// launch still on its curve is listed but not offered: it trades on its Launch page.
struct StellarSearchSheet: View {
    let purpose: StellarSearchPurpose
    /// The side's asset now, checked in its row.
    let selected: String?
    let onPick: (String) -> Void
    @Environment(\.stellarSession) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    /// The server's answer for `searched` (`/v1/assets?q=`), at least 250 ms after the last keystroke (a pasted address
    /// at once).
    @State private var results: [StellarAssetResult] = []
    @State private var searched = ""
    @State private var lookingUp = false
    /// Why the server's search for `searched` failed, in the current language; nil once one goes through.
    @State private var failure: String?
    /// Retry asks the server again for what is typed.
    @State private var retries = 0

    /// What asks the server again: what is typed, Retry, and the session (a sheet opened before the session had one).
    private struct Asking: Equatable {
        let text: String
        let retries: Int
        let session: ObjectIdentifier?
    }

    init(purpose: StellarSearchPurpose, selected: String? = nil, onPick: @escaping (String) -> Void) {
        self.purpose = purpose
        self.selected = selected
        self.onPick = onPick
    }

    private var store: LiteStore? { session?.store }
    /// What the server is asked for (`StellarSearchList.searchText`).
    private var text: String { StellarSearchList.searchText(query) }

    /// The registry's assets: the account's configuration's, else Top Tokens' registry rows.
    private var registry: [StellarSearchEntry] {
        if let assets = store?.config?.assets, !assets.isEmpty {
            return StellarSearchList.registry(assets, holdings: store?.holdings, account: store?.account)
        }
        return StellarSearchList.registry(session?.publicReads.markets ?? [], holdings: store?.holdings, account: store?.account)
    }

    /// The server's answer, only while it is for what is typed now.
    private var current: [StellarAssetResult] { searched == text ? results : [] }
    /// Why the server's search for what is typed now failed.
    private var currentFailure: String? { searched == text ? failure : nil }

    var body: some View {
        let registry = self.registry
        let others = StellarSearchList.heldOthers(store?.holdings, registry: Set(registry.map(\.id)))
        let heldLaunches = StellarSearchList.heldLaunches(store?.holdings, results: current, launches: store?.launches ?? [])
        let heldMoments = StellarSearchList.heldMoments(store?.holdings, results: current, account: store?.account)
        let main = StellarSearchList.main(registry: registry + others, launches: heldLaunches + heldMoments, query: query)
        let shown = Set(main.map(\.id))
        let phases = StellarSearchList.phases(markets: session?.publicReads.markets ?? [], launches: store?.launches ?? [])
        // What the account holds that the main list leaves out (unverified assets, look-alikes) lists with the unverified.
        let held = others + heldLaunches + heldMoments
        let custom = StellarSearchList.byAddress(query, results: current, shown: shown.union(held.filter { StellarSearchList.matches($0, query: query) }.map(\.id)),
                                                 phases: phases)
        let unverified = StellarSearchList.unverified(held, query: query, excluding: Set(custom.map(\.id)))
        let listed = shown.union(custom.map(\.id)).union(unverified.map(\.id))
        let launches = StellarSearchList.launches(current, query: query, shown: listed, phases: phases)
        let moments = StellarSearchList.moments(current, shown: listed, held: heldMoments)
        let noMatch = main.isEmpty && custom.isEmpty && unverified.isEmpty && launches.isEmpty && moments.isEmpty
        NavigationStack {
            List {
                if !custom.isEmpty {
                    Section("By address") { ForEach(custom) { row($0) } }
                }
                Section {
                    ForEach(main) { row($0) }
                } footer: {
                    switch StellarSearchList.footer(noMatch: noMatch, lookingUp: lookingUp || StellarSearchList.isPending(text, searched: searched),
                                                    failure: currentFailure, address: StellarSearchList.isAddress(text)) {
                    case .none:
                        EmptyView()
                    case .lookingUp:
                        Text("Looking up this token…")
                    case .searching:
                        Text("Searching…", tableName: "StellarToken", comment: "The Stellar token search, under an empty list while the server looks for what was typed (DyorHQ's launches and Moment coins by name or ticker): nothing is found yet, which isn't the same as no match")
                    case .noMatch:
                        Paragraph(LocalizedStringResource("No token matches. Paste a contract address to add any Stellar token.", table: "StellarToken", comment: "The Stellar token search, when nothing matches what was typed: any Stellar token can be found by pasting its contract address. Stellar is never translated"))
                    case .failed(let message):
                        HStack(alignment: .firstTextBaseline) {
                            InlineError(message: message)
                            Spacer(minLength: 8)
                            Button("Retry") { retries += 1 }.font(.footnote.weight(.semibold))
                        }
                    }
                }
                if !launches.isEmpty {
                    Section {
                        ForEach(launches) { row($0) }
                    } header: {
                        Text("DyorHQ launches", tableName: "StellarToken", comment: "The Stellar token search, a section header: coins launched on the DyorHQ launchpad that match the search. DyorHQ is never translated")
                    } footer: {
                        if moments.isEmpty { madeOnDyorHQ }
                    }
                }
                if !moments.isEmpty {
                    Section {
                        ForEach(moments) { row($0) }
                    } header: {
                        Text("DyorHQ Moments")
                    } footer: {
                        madeOnDyorHQ
                    }
                }
                if !unverified.isEmpty {
                    Section {
                        ForEach(unverified) { row($0) }
                    } header: {
                        Text("Unverified: in your wallet", tableName: "StellarToken", comment: "The Stellar token search, a section header: assets the account holds that DyorHQ doesn't list, shown only when the search matches them")
                    } footer: {
                        Paragraph(Self.unverifiedFooter(StellarSearchList.check(unverified)))
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, prompt: Text("Symbol, name or address"))
            .navigationTitle(tr("Choose a Token"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task(id: Asking(text: text, retries: retries, session: session.map(ObjectIdentifier.init))) {
                // The server's public search (`StellarSearchList.ask`): DyorHQ's launches and Moment coins by name and
                // any asset by its address. Typing is waited out; a pasted address is looked up at once. A search the
                // server isn't asked (`asksServer`) clears it. A read that fails says so, with Retry, and is asked
                // again once the text, Retry or the session changes.
                let text = self.text
                guard StellarSearchList.asksServer(text), let session else {
                    results = []
                    failure = nil
                    searched = text
                    lookingUp = false
                    return
                }
                // Retry says it is looking again, in place of the failure.
                let retrying = failure != nil && searched == text
                failure = nil
                let address = StellarSearchList.isAddress(text)
                lookingUp = address || retrying
                if !address {
                    try? await Task.sleep(for: .milliseconds(250))
                    if Task.isCancelled { return }
                }
                do {
                    let answer = try await StellarSearchList.ask(text, session: session)
                    if Task.isCancelled { return }
                    StellarTokenDetailView.remember(answer)
                    results = answer
                    failure = nil
                } catch {
                    if Task.isCancelled { return }
                    results = []
                    failure = LiteErrorText.describe(error)
                }
                searched = text
                lookingUp = false
            }
        }
    }

    /// Under the account's unverified assets and look-alikes: what to check before a trade (`StellarSearchList.Check`), a
    /// token's contract as Monad's section says it ("Check the contract before you trade.").
    static func unverifiedFooter(_ check: StellarSearchList.Check) -> LocalizedStringResource {
        switch check {
        case .issuer:
            LocalizedStringResource("DyorHQ doesn't list these. Anyone can issue a Stellar asset with any code, including a real one's. Check the issuer before you trade.", table: "StellarToken", comment: "The Stellar token search, under the account's unverified assets. DyorHQ and Stellar are never translated")
        case .contract:
            LocalizedStringResource("DyorHQ doesn't list these. Anyone can make a Stellar token with any name, including a real one's. Check the contract before you trade.", table: "StellarToken", comment: "The Stellar token search, under the account's unverified tokens and look-alikes (a token named like a real one, such as a launch coin someone sent the account): each is a token contract, checked by its contract. DyorHQ and Stellar are never translated")
        case .both:
            LocalizedStringResource("DyorHQ doesn't list these. Anyone can issue a Stellar asset or make a token with any name, including a real one's. Check the issuer or the contract before you trade.", table: "StellarToken", comment: "The Stellar token search, under the account's unverified assets and tokens, when it lists both: a classic asset is checked by its issuer, a token by its contract. DyorHQ and Stellar are never translated")
        }
    }

    /// Under the DyorHQ coins the server found: where they were made says nothing about them.
    private var madeOnDyorHQ: some View {
        Paragraph("Anyone can launch a coin or publish a Moment on DyorHQ: this says where the coin was made, not that DyorHQ vouches for it.")
    }

    /// Whether `entry` can be picked for this search: anything to browse; to pay or receive, anything but a coin still on
    /// its curve.
    private func offers(_ entry: StellarSearchEntry) -> Bool {
        purpose == .browse || !entry.onCurve
    }

    @ViewBuilder
    private func row(_ entry: StellarSearchEntry) -> some View {
        if offers(entry) {
            Button {
                Haptics.selection()
                onPick(entry.id)
                dismiss()
            } label: {
                label(entry)
            }
            .foregroundStyle(.primary)
        } else {
            // Named so a coin on its curve is no dead end, never picked for Swap.
            label(entry)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
        }
    }

    private func label(_ entry: StellarSearchEntry) -> some View {
        HStack(spacing: 12) {
            StellarTokenLogo.init(symbol: entry.code, classic: entry.classic, image: entry.image, size: 32)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(verbatim: entry.code).font(.headline).lineLimit(1)
                    // The label is read whole, Unverified above all: a long code gives way to it ("USDC-XTAR-SOROSWAP-LP"
                    // left "No…" of Spanish's "No verificado").
                    if let badge = entry.badge { StellarTokenBadge(badge).fixedSize() }
                }
                (offers(entry)
                    ? Text(verbatim: entry.detail)
                    : Text("Trades on its Launch page", tableName: "StellarToken", comment: "The Stellar token search in Swap, under a coin still on its bonding curve: it can't be swapped, it is bought and sold on its Launch page"))
                    .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if entry.units > 0 {
                Text(verbatim: StellarFormat.units(entry.units, decimals: entry.decimals, compact: true)).monospacedDigit().foregroundStyle(.secondary)
            }
            if entry.id == selected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
        }
        .contentShape(Rectangle())
    }
}
#endif
