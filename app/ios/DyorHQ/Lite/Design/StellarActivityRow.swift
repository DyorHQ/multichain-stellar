// Stellar copy of ios/DyorHQ/Profile/RecentActivityView.swift RecentActivityRow (42cd8c7 sha256:aaf303437a65)
// One row of Stellar activity (docs/DESIGN-stellar-parity.md §8.12.3). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// One row of the account's Stellar activity (`/v1/activity`): an icon disc, the title and subtitle Monad's Recent Activity
/// words its rows with (`StellarActivityPresenter`, past tense, never the server's English for a kind it knows), the
/// network fee the account paid, and how long ago; it opens the transaction on StellarExpert, as its context menu's
/// "View on StellarExpert" does, so the user can verify it on chain. A transaction not seen confirmed yet, or one that
/// failed, says so as Monad's pending rows do. A payment on the ledger that DyorHQ didn't make (a deposit from another
/// wallet) reads as DyorHQ's own of its kind. The account a send went to, or a deposit came from, is named by its public
/// @handle, with its photo, when it has a profile, else by its short address (`StellarIdentity`); when it is someone
/// else's, the row's context menu offers Report, and Block or Unblock, for it (`StellarModerationItems`, inside a screen
/// that offers moderation: `stellarModeration()`), since anyone can send a payment to any address and so put their
/// handle and photo in its activity.
struct StellarActivityRow: View {
    let item: StellarActivityItem
    @Environment(\.openURL) private var openURL
    @Environment(\.stellarSession) private var session

    private var presentation: StellarActivityPresentation { StellarActivityPresenter.present(item) }

    private var page: URL? {
        item.hash.flatMap { StellarExplorer.transaction($0, network: LiteGate.pinned.network) }
    }

    var body: some View {
        Group {
            if let page {
                Link(destination: page) { content }
                    .foregroundStyle(.primary)
                    .contextMenu {
                        Button { openURL(page) } label: {
                            Label {
                                Text("View on StellarExpert", tableName: "StellarCommon", comment: "A menu item and a link: opens this address, contract or transaction on StellarExpert, a Stellar block explorer. StellarExpert is never translated")
                            } icon: {
                                Image(systemName: "safari")
                            }
                        }
                        // Report, and Block or Unblock, for the other account the row names, when it is someone else's.
                        if let named { StellarModerationItems(address: named) }
                    }
                    .accessibilityHint(Text("View on StellarExpert", tableName: "StellarCommon", comment: "A menu item and a link: opens this address, contract or transaction on StellarExpert, a Stellar block explorer. StellarExpert is never translated"))
            } else if let named {
                content.stellarModerationMenu(for: named)
            } else {
                content
            }
        }
    }

    /// The other account the row names by its handle and photo (`named(status:subtitle:)`).
    private var named: String? { Self.named(status: item.status, subtitle: presentation.subtitle) }

    /// The other account a row shows by its handle and photo, which its context menu offers to report or block: a send's
    /// recipient, a deposit's sender; nil when the row names no account, or its status line (pending, failed) stands in
    /// place of the subtitle that would.
    static func named(status: String, subtitle: StellarActivityPresentation.Subtitle?) -> String? {
        guard statusText(status) == nil, let subtitle else { return nil }
        return counterparty(subtitle)
    }

    private var content: some View {
        let presentation = self.presentation
        return HStack(spacing: 12) {
            Image(systemName: Self.symbol(status: item.status) ?? presentation.symbol)
                .font(.footnote.weight(.bold))
                .frame(width: 34, height: 34)
                .background(Color.brand.opacity(0.14), in: Circle())
                .foregroundStyle(Color.brand)
            VStack(alignment: .leading, spacing: 2) {
                Self.title(presentation.title).font(.subheadline.weight(.medium))
                if let status = Self.statusText(item.status) {
                    status.font(.caption).foregroundStyle(.secondary)
                } else if let subtitle = presentation.subtitle {
                    subtitleLine(subtitle)
                }
                if let fee = Self.fee(presentation) {
                    fee.font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                if let at = StellarFormat.date(item.at) {
                    Text("\(RelativeTime.short(Int(at.timeIntervalSince1970))) ago").font(.caption2).foregroundStyle(.tertiary)
                }
                if page != nil { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
            }
        }
        .contentShape(Rectangle())
    }

    /// The subtitle; the account it names (a send's recipient, a deposit's sender) by its public profile, its photo no
    /// taller than the line.
    @ViewBuilder private func subtitleLine(_ subtitle: StellarActivityPresentation.Subtitle) -> some View {
        let identity = Self.counterparty(subtitle).map { StellarIdentity(address: $0, profiles: session?.profiles) }
        HStack(spacing: 4) {
            if let identity, StellarAvatar.shows(identity.avatar, size: 12) {
                StellarAvatar(uri: identity.avatar, size: 12)
            }
            Self.subtitle(subtitle, name: { identity?.name ?? StellarIdentity.short($0) })
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    /// The other account a subtitle names: a send's recipient, a deposit's sender; nil for any other.
    static func counterparty(_ subtitle: StellarActivityPresentation.Subtitle) -> String? {
        switch subtitle {
        case .to(let address, _), .from(let address, _): address
        default: nil
        }
    }

    /// Monad's pending rows' symbols: sent and not seen confirmed yet, or failed.
    static func symbol(status: String) -> String? {
        switch status {
        case "pending", "submitted": "clock"
        case "failed": "xmark.circle"
        default: nil
        }
    }

    /// Monad's pending rows' words, in place of the subtitle.
    static func statusText(_ status: String) -> Text? {
        switch status {
        case "pending", "submitted": Text("Sent — confirmation not seen yet")
        case "failed": Text("Reverted — only the network fee was spent")
        default: nil
        }
    }

    static func title(_ title: StellarActivityPresentation.Title) -> Text {
        switch title {
        case .launched(let symbol): Text("Launched $\(symbol)")
        case .bought(let symbol): Text("Bought \(symbol)")
        case .sold(let symbol): Text("Sold \(symbol)")
        case .collectedCreatorFees(let symbol): Text("Collected \(symbol) creator fees")
        case .graduated(let symbol): Text("\(symbol) graduated")
        case .swapped: Text("Swapped")
        case .sent(let code):
            Text("Sent \(code)", tableName: "StellarCommon", comment: "A row of Stellar activity: the account sent this asset to another account. The value is its code (XLM, USDC), never translated")
        case .supplied(let code):
            Text("Supplied \(code)", tableName: "StellarCommon", comment: "A row of Stellar activity: the account lent this asset on Earn (Blend). The value is its code (XLM, USDC)")
        case .withdrew(let code):
            Text("Withdrew \(code)", tableName: "StellarCommon", comment: "A row of Stellar activity: the account took this asset back from Earn (Blend). The value is its code (XLM, USDC)")
        case .bridged(let code):
            Text("Bridged \(code)", tableName: "StellarCommon", comment: "A row of Stellar activity: the account moved this asset between Monad and Stellar. The value is its code (USDC)")
        case .enabled(let code):
            Text("Enabled \(code)", tableName: "StellarCommon", comment: "A row of Stellar activity: the account enabled this asset (a Stellar trustline), so it can hold it. The value is its code (USDC)")
        case .setUpAccount:
            Text("Set up your account", tableName: "StellarCommon", comment: "A row of Stellar activity: the account was created on the Stellar network")
        case .restoredData:
            Text("Restored data", tableName: "StellarCommon", comment: "A row of Stellar activity: the account paid to bring back data the Stellar network had archived")
        case .fundedWithFriendbot:
            Text("Funded with Friendbot", tableName: "StellarCommon", comment: "A row of Stellar activity: the account got its one grant of free test XLM from Friendbot, the Stellar test network's faucet. Friendbot is a name, never translated")
        case .collectedPoolFees(let symbol): Text("Collected $\(symbol) pool fees")
        case .received(let code): Text("Received \(code)")
        case .launchV2(let words), .other(let words): Text(verbatim: words)
        }
    }

    /// The subtitle's words; `name` names an account it mentions (its short address unless the row knows its handle).
    static func subtitle(_ subtitle: StellarActivityPresentation.Subtitle, name: (String) -> String = { StellarAccountID($0)?.short ?? $0 }) -> Text {
        switch subtitle {
        case .name(let name), .venue(let name): Text(verbatim: name)
        case .trade(let got, let paid):
            Text("\(amount(got)) \(got.code) for \(amount(paid)) \(paid.code)")
        case .amount(let value): Text(verbatim: written(value))
        case .amounts(let values): Text(verbatim: values.map(written).joined(separator: " + "))
        case .swap(let paid, let got): Text(verbatim: "\(written(paid)) → \(written(got))")
        case .to(let address, let value?):
            Text("\(written(value)) to \(name(address))", tableName: "StellarCommon", comment: "A row of Stellar activity, under a send: the amount with its code (12.5 XLM), then the account it went to: its short address (GBQ4…7ZKD), or its public @handle when it has one")
        case .to(let address, nil): Text(verbatim: name(address))
        // As Earn's chip names it: the pool's own name ("Blend TestnetV2") says Blend once. Not localized: proper names.
        case .pool(let pool): Text(verbatim: StellarEarnModel.poolLabel(pool))
        case .route(let from, let to): Text(verbatim: "\(from) → \(to)") // not localized: two networks' names
        case .from(let address, let value?):
            Text("\(written(value)) from \(name(address))", tableName: "StellarCommon", comment: "A row of Stellar activity, under a deposit from another wallet: the amount with its code (25 XLM), then the account it came from: its short address (GBQ4…7ZKD), or its public @handle when it has one")
        case .from(let address, nil): Text(verbatim: name(address))
        case .words(let words): Text(verbatim: words)
        }
    }

    /// "Fee 0.0154 XLM", or "Fee paid by DyorHQ"; nil when the fee isn't known.
    static func fee(_ presentation: StellarActivityPresentation) -> Text? {
        if presentation.paidByDyorHQ {
            return Text("Fee paid by DyorHQ", tableName: "StellarCommon", comment: "A row of Stellar activity: DyorHQ paid this transaction's network fee (a new account's setup, or a first swap into XLM). DyorHQ is never translated")
        }
        guard let stroops = presentation.feeStroops else { return nil }
        return Text("Fee \(StellarFormat.xlm(stroops: stroops))", tableName: "StellarCommon", comment: "A row of Stellar activity: the network fee the account paid for this transaction. The value is an amount in XLM (0.0154 XLM)")
    }

    private static func amount(_ value: StellarActivityAmount) -> String {
        StellarFormat.units(value.units, decimals: value.decimals, compact: true)
    }

    private static func written(_ value: StellarActivityAmount) -> String {
        StellarFormat.amount(value.units, code: value.code, decimals: value.decimals, compact: true)
    }
}
#endif
