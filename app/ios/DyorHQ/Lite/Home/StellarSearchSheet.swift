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
    /// A launch's art.
    let image: String?
    let verified: Bool
    /// The server's words about it ("launch", "lookAlike", "unverified", "testAsset").
    let badges: [String]
    /// What the account holds, in base units (0 when nothing, or not known).
    let units: Int64
    let decimals: Int
    /// A launch not yet in its pool (on its curve, graduating or refunding): it trades on its Launch page, never in Swap.
    /// False when its phase isn't known; Swap says so then.
    let onCurve: Bool

    var held: Bool { units > 0 }

    /// The label its row shows: a look-alike's warning, Unverified, DyorHQ Launch or Blend test (`StellarTokenBadge`).
    var badge: StellarTokenBadge.Kind? { StellarTokenBadge.kind(badges: badges, verified: verified, code: code) }

    /// The second line of its row: its name, else the account that issues it, else its contract.
    var detail: String {
        if let name, !name.isEmpty { return name }
        if let issuer = classic?.split(separator: ":").last.flatMap({ StellarAccountID(String($0)) }) { return issuer.short }
        return contract.flatMap(StellarAccountID.init)?.short ?? id
    }
}

/// The search's lists, worked out on the phone from what it has read, as Monad's `TokenPickerList` works out the token
/// picker's: the main list of the registry's assets and the launches the account holds (the held ones first, each group in
/// its own order), the server's DyorHQ launches and a pasted address while searching, and the account's unverified assets
/// only when a search matches them.
enum StellarSearchList {
    /// Whether `entry` is what `query` asks for: its code or name holds it, ignoring case, or its id, contract or classic
    /// asset is it (a pasted address); every entry matches an empty query.
    static func matches(_ entry: StellarSearchEntry, query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        if entry.code.localizedCaseInsensitiveContains(query) || (entry.name?.localizedCaseInsensitiveContains(query) ?? false) { return true }
        return [entry.id, entry.contract, entry.classic].contains { $0?.caseInsensitiveCompare(query) == .orderedSame }
    }

    /// Whether `query` is an address to look up: a token's contract (C…) or a classic asset ("CODE:G…").
    static func isAddress(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return StrKey.isValid(.contract, query.uppercased()) || StellarTokenDetailView.isClassicID(query)
    }

    /// The main list: `registry` then `launches`, those matching `query`, the held ones first, each group in its given
    /// order. Never an unverified asset or a look-alike (`unverified(_:query:excluding:)` lists those).
    static func main(registry: [StellarSearchEntry], launches: [StellarSearchEntry], query: String) -> [StellarSearchEntry] {
        let listed = (registry + launches).filter { !isWarned($0) && matches($0, query: query) }
        return listed.enumerated().sorted { a, b in
            a.element.held != b.element.held ? a.element.held : a.offset < b.offset
        }.map(\.element)
    }

    /// The account's assets DyorHQ doesn't list (and look-alikes) that a search matches (none without a search), but
    /// `excluding`, the one a pasted address already shows.
    static func unverified(_ held: [StellarSearchEntry], query: String, excluding: String?) -> [StellarSearchEntry] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return held.filter { isWarned($0) && $0.id != excluding && matches($0, query: query) }
    }

    /// Whether `entry`'s row warns about it: Unverified, or a look-alike's "Not the real …".
    static func isWarned(_ entry: StellarSearchEntry) -> Bool {
        switch entry.badge {
        case .unverified?, .imitation?: return true
        case .launch?, .testAsset?, .new?, nil: return false
        }
    }

    /// A pasted address's asset, from the server's answer: the result that is it, unless a list shows it already.
    static func byAddress(_ query: String, results: [StellarAssetResult], shown: Set<String>) -> StellarSearchEntry? {
        guard isAddress(query) else { return nil }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func same(_ text: String?) -> Bool { text?.caseInsensitiveCompare(query) == .orderedSame }
        guard let result = results.first(where: { same($0.id) || same($0.contract) || same($0.classic) }), !shown.contains(result.id) else { return nil }
        return entry(result)
    }

    /// The server's DyorHQ launches that match `query`, but those a list shows already.
    static func launches(_ results: [StellarAssetResult], query: String, shown: Set<String>) -> [StellarSearchEntry] {
        results.filter { $0.kind == "launch" && !shown.contains($0.id) }.map { entry($0) }.filter { matches($0, query: query) }
    }

    /// The server's words about a search result, as a market row's badges say them: a launch, a look-alike launch (the
    /// search marks it unverified), or an asset DyorHQ doesn't list.
    static func badges(of result: StellarAssetResult) -> [String] {
        switch result.kind {
        case "registry": return []
        case "launch": return result.verified ? ["launch"] : ["launch", "lookAlike"]
        default: return ["unverified"]
        }
    }

    /// A search result's row. Its phase isn't in the answer: a launch's row is never marked as on its curve here.
    static func entry(_ result: StellarAssetResult) -> StellarSearchEntry {
        let kind: StellarSearchEntry.Kind
        switch result.kind {
        case "registry": kind = .registry
        case "launch": kind = .launch
        case "classic": kind = .classic
        default: kind = .contract
        }
        return StellarSearchEntry(id: result.id, kind: kind, code: result.code, name: result.name, contract: result.contract,
                                  classic: result.classic, image: nil, verified: result.verified, badges: badges(of: result),
                                  units: 0, decimals: StellarFormat.decimals, onCurve: false)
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
                                      units: units, decimals: asset.decimals, onCurve: false)
        }
    }

    /// The registry's assets as Top Tokens lists them, for a search opened before the account's configuration is read.
    static func registry(_ rows: [StellarMarketRow], holdings: StellarHoldings?, account: AccountView?) -> [StellarSearchEntry] {
        rows.filter { $0.kind == "registry" }.map { row in
            StellarSearchEntry(id: row.id, kind: .registry, code: row.code, name: row.name, contract: row.contract, classic: row.classic,
                               image: nil, verified: row.verified, badges: row.badges,
                               units: units(row.id, contract: row.contract, holdings: holdings, account: account), decimals: row.decimals,
                               onCurve: false)
        }
    }

    /// The launch coins the account holds, as its holdings list them.
    static func heldLaunches(_ holdings: StellarHoldings?) -> [StellarSearchEntry] {
        (holdings?.launch ?? []).map { coin in
            StellarSearchEntry(id: coin.token, kind: .launch, code: coin.symbol, name: coin.name, contract: coin.token, classic: nil,
                               image: coin.image, verified: true, badges: ["launch"], units: Int64(coin.balance) ?? 0,
                               decimals: StellarFormat.decimals, onCurve: coin.phase != "graduated")
        }
    }

    /// The account's assets outside the registry: its other trustlines and tokens, each with what it holds.
    static func heldOthers(_ holdings: StellarHoldings?, registry: Set<String>) -> [StellarSearchEntry] {
        (holdings?.spot ?? []).filter { !registry.contains($0.id) && $0.kind != "registry" }.map { row in
            StellarSearchEntry(id: row.id, kind: row.classic == nil ? .contract : .classic, code: row.code, name: row.name,
                               contract: row.contract, classic: row.classic, image: nil, verified: row.verified, badges: row.badges,
                               units: row.units, decimals: row.decimals, onCurve: false)
        }
    }

    /// What the account holds of an asset, in base units: its holdings' row, else its balances'.
    static func units(_ id: String, contract: String, holdings: StellarHoldings?, account: AccountView?) -> Int64 {
        if let row = holdings?.spot.first(where: { $0.id == id || $0.contract == contract }) { return row.units }
        return account?.balances.first { $0.asset == id || $0.contract == contract }?.units ?? 0
    }
}

/// The search over Stellar's assets and launches, as a sheet with its Cancel, laid out as Monad's token picker: a pasted
/// address's asset, the registry's assets and the launches the account holds (the held ones first), the server's DyorHQ
/// launches while searching, and the account's unverified assets when a search matches them. `onPick` gets the asset id
/// or the coin's contract. To pay with or receive in Swap, a launch still on its curve is listed but not offered: it
/// trades on its Launch page.
struct StellarSearchSheet: View {
    let purpose: StellarSearchPurpose
    /// The side's asset now, checked in its row.
    let selected: String?
    let onPick: (String) -> Void
    @Environment(\.stellarSession) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    /// The server's answer for `searched` (`/v1/assets?q=`), at least 250 ms after the last keystroke.
    @State private var results: [StellarAssetResult] = []
    @State private var searched = ""
    @State private var lookingUp = false

    init(purpose: StellarSearchPurpose, selected: String? = nil, onPick: @escaping (String) -> Void) {
        self.purpose = purpose
        self.selected = selected
        self.onPick = onPick
    }

    private var store: LiteStore? { session?.store }
    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The registry's assets: the account's configuration's, else Top Tokens' registry rows.
    private var registry: [StellarSearchEntry] {
        if let assets = store?.config?.assets, !assets.isEmpty {
            return StellarSearchList.registry(assets, holdings: store?.holdings, account: store?.account)
        }
        return StellarSearchList.registry(session?.publicReads.markets ?? [], holdings: store?.holdings, account: store?.account)
    }

    /// The server's answer, only while it is for what is typed now.
    private var current: [StellarAssetResult] { searched == trimmed ? results : [] }

    var body: some View {
        let registry = self.registry
        let others = StellarSearchList.heldOthers(store?.holdings, registry: Set(registry.map(\.id)))
        let main = StellarSearchList.main(registry: registry + others, launches: StellarSearchList.heldLaunches(store?.holdings), query: query)
        let shown = Set(main.map(\.id))
        let custom = StellarSearchList.byAddress(query, results: current, shown: shown.union(others.filter { StellarSearchList.matches($0, query: query) }.map(\.id)))
        let unverified = StellarSearchList.unverified(others, query: query, excluding: custom?.id)
        let launches = StellarSearchList.launches(current, query: query, shown: shown.union([custom?.id].compactMap { $0 }))
        let noMatch = main.isEmpty && custom == nil && unverified.isEmpty && launches.isEmpty
        NavigationStack {
            List {
                if let custom {
                    Section("By address") { row(custom) }
                }
                Section {
                    ForEach(main) { row($0) }
                } footer: {
                    if noMatch {
                        if lookingUp {
                            Text("Looking up this token…")
                        } else {
                            Paragraph(LocalizedStringResource("No token matches. Paste a contract address to add any Stellar token.", table: "StellarToken", comment: "The Stellar token search, when nothing matches what was typed: any Stellar token can be found by pasting its contract address. Stellar is never translated"))
                        }
                    }
                }
                if !launches.isEmpty {
                    Section {
                        ForEach(launches) { row($0) }
                    } header: {
                        Text("DyorHQ launches", tableName: "StellarToken", comment: "The Stellar token search, a section header: coins launched on the DyorHQ launchpad that match the search. DyorHQ is never translated")
                    } footer: {
                        Paragraph("Anyone can launch a coin or publish a Moment on DyorHQ: this says where the coin was made, not that DyorHQ vouches for it.")
                    }
                }
                if !unverified.isEmpty {
                    Section {
                        ForEach(unverified) { row($0) }
                    } header: {
                        Text("Unverified: in your wallet", tableName: "StellarToken", comment: "The Stellar token search, a section header: assets the account holds that DyorHQ doesn't list, shown only when the search matches them")
                    } footer: {
                        Paragraph(LocalizedStringResource("DyorHQ doesn't list these. Anyone can issue a Stellar asset with any code, including a real one's. Check the issuer before you trade.", table: "StellarToken", comment: "The Stellar token search, under the account's unverified assets. DyorHQ and Stellar are never translated"))
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, prompt: Text("Symbol, name or address"))
            .navigationTitle(tr("Choose a Token"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task(id: trimmed) {
                // The server's search: DyorHQ's launches by name and any asset by its address, debounced. A short or
                // empty search clears it.
                let text = trimmed
                guard text.count >= 2, let store else {
                    results = []
                    searched = text
                    lookingUp = false
                    return
                }
                lookingUp = StellarSearchList.isAddress(text)
                try? await Task.sleep(for: .milliseconds(250))
                if Task.isCancelled { return }
                let answer = (try? await store.searchAssets(text)) ?? []
                if Task.isCancelled { return }
                results = answer
                searched = text
                lookingUp = false
            }
        }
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
                    Text(verbatim: entry.code).font(.headline)
                    if let badge = entry.badge { StellarTokenBadge(badge) }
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
