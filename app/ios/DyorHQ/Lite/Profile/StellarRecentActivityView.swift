// Stellar copy of ios/DyorHQ/Profile/RecentActivityView.swift RecentActivityView (42cd8c7 sha256:9510ad0290c3)
// The account's Stellar activity in Profile (docs/DESIGN-stellar-parity.md §8.12.3; decision 6; WP-43). Internal builds
// only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// Recent Activity on Stellar, pushed in Profile as Monad's is: everything the account did on Stellar (`/v1/activity`:
/// swaps, launches, Earn, sends, the account's setup) and the payments on the ledger it didn't make through
/// DyorHQ (a deposit from another wallet), newest first, a page at a time, under the notification center's filter chips
/// (Monad's) for Stellar's sections (`StellarActivityFilter`). Each row has its network fee and who paid it
/// (`StellarActivityRow`) and opens its transaction on StellarExpert, so the user can verify it on chain. A transaction
/// not seen confirmed yet, or one that failed, says so as Monad's pending rows do. The activity is DyorHQ's history, a
/// session read: a passkey account whose session is gone gets "Sign in with your passkey" in its place (decision 6),
/// never a locked state, and nothing prompts until it is tapped. A row naming another account (a send's recipient, a
/// deposit's sender) names it by its public @handle and photo when it has a profile, else by its short address.
struct StellarRecentActivityView: View {
    @Environment(\.stellarSession) private var session
    @Environment(Router.self) private var router
    @State private var model = StellarRecentActivityModel()
    /// The filter picked by its chip: the screen reads it (`.task(id:)`), so a newer pick or leaving the screen ends the read.
    @State private var picked: StellarActivityFilter = .all

    private var store: LiteStore? { session?.store }

    private var listing: Listing {
        guard let session else { return .loading }
        guard store != nil else {
            // No store while the session opens; a paused service says why.
            if case .paused(let failure) = session.home {
                return .failed(failure.errorDescription ?? LiteErrorText.describe(failure))
            }
            return .loading
        }
        return Self.listing(status: model.status, hasItems: !model.items.isEmpty, reading: model.reading, failure: model.failure)
    }

    var body: some View {
        List {
            if listing != .signIn, store != nil {
                Section {
                    chips.listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                }
            }
            switch listing {
            case .signIn:
                Section { StellarSignInRow() }
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading activity…").foregroundStyle(.secondary)
                }
            case .failed(let failure):
                // Nothing to show because the activity couldn't be read: the error, with Retry, never "No Activity Yet".
                HStack(alignment: .firstTextBaseline) {
                    InlineError(message: failure)
                    Spacer(minLength: 8)
                    Button("Retry") { Task { await retry() } }.font(.footnote.weight(.semibold))
                }
            case .empty:
                if model.filter == .all {
                    ContentUnavailableView {
                        Label("No Activity Yet", systemImage: "clock.arrow.circlepath")
                    } description: {
                        Paragraph(LocalizedStringResource("Your swaps, launches, sends and Earn deposits on Stellar show up here.", table: "StellarProfile", comment: "Recent Activity on Stellar, in Profile, before the account has done anything on Stellar. Stellar is never translated"))
                    } actions: {
                        Button("Start Trading") { Haptics.tap(); router.openStellarSwap() }
                    }
                } else {
                    // A filter with none of its kind: the chips stay to pick another.
                    Text("Nothing here yet").foregroundStyle(.secondary)
                }
            case .list(let warning):
                // The rows last read stay when a new read fails, under what went wrong.
                if let warning { InlineError(message: warning) }
                if model.ledgerUnread {
                    InlineError(message: tr("Part of your history couldn't be read just now, so some activity may be missing. Pull to refresh."))
                }
                Section {
                    ForEach(model.items) { item in StellarActivityRow(item: item) }
                    if let failure = model.moreFailure {
                        HStack(alignment: .firstTextBaseline) {
                            InlineError(message: failure)
                            Spacer(minLength: 8)
                            Button("Retry") { model.readMore(store) }.font(.footnote.weight(.semibold))
                        }
                    } else if model.hasMore {
                        // The end of the list reads the next page when it comes on screen, and again for each page that
                        // lands while it is still there (its id is new each time): a short page, or the same first page
                        // put back by a pull to refresh, still reads on. Not with `.task`: in this List a row's task
                        // ended before the page landed (simulator, WP-43). The read is the model's, which the screen
                        // closing ends.
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Loading…").foregroundStyle(.secondary)
                        }
                        .id(model.moreKey)
                        .onAppear { model.readMore(store) }
                    }
                } footer: {
                    if let page = session?.address.flatMap(StellarAccountID.init)?.explorerURL() {
                        Link(destination: page) {
                            Label {
                                Text("Open full history on StellarExpert", tableName: "StellarProfile", comment: "Recent Activity on Stellar, in Profile, under the list: opens the account's page on StellarExpert, a Stellar block explorer, with every transaction. StellarExpert is never translated")
                            } icon: {
                                Image(systemName: "safari")
                            }
                        }
                        .font(.footnote)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        // The accounts the rows name (a send's recipient, a deposit's sender): Report, and Block or Unblock, on someone
        // else's.
        .stellarModeration()
        .navigationTitle(tr("Recent Activity"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await model.load(store) }
        .onDisappear { model.stop() }
        // The handles and photos of the accounts the rows name, read together as each page lands.
        .onChange(of: model.counterparties, initial: true) { _, addresses in session?.profiles?.prefetch(addresses) }
        // Read on opening, once the session's store is there, again once a passkey account signs in from the sign-in row
        // (the activity needs a session), and for each filter picked.
        .task(id: ReadKey(store: store.map(ObjectIdentifier.init), signedIn: session?.access == .session, filter: picked)) {
            if picked == model.filter { await model.load(store) } else { await model.select(picked, source: store) }
        }
    }

    /// The filter chips: the notification center's (Monad's), one per filter, the one shown filled.
    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(StellarActivityFilter.allCases) { filter in
                    chip(filter, selected: picked == filter) { picked = filter }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
        }
    }

    /// A filter's chip, titled in the app's language (`StellarActivityFilter.title`).
    private func chip(_ filter: StellarActivityFilter, selected: Bool, action: @escaping () -> Void) -> some View {
        Button { Haptics.selection(); action() } label: {
            Text(verbatim: filter.title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(selected ? Color.brand : Color(.secondarySystemGroupedBackground), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// What one read waits for.
    private struct ReadKey: Hashable {
        let store: ObjectIdentifier?
        let signedIn: Bool
        let filter: StellarActivityFilter
    }

    /// Retry: the session looked at again when it is paused, else the activity read again.
    private func retry() async {
        Haptics.tap()
        if store == nil {
            await session?.refreshHome()
        } else {
            await model.load(store)
        }
    }
}

extension StellarRecentActivityView {
    /// What the list shows.
    enum Listing: Equatable {
        /// A passkey account with no session: "Sign in with your passkey" in place of the list (decision 6).
        case signIn
        /// The first read, under way.
        case loading
        /// Nothing read, and the read failed: why, with Retry.
        case failed(String)
        /// Read, and the account has done nothing on Stellar yet (or nothing of the filter's kind).
        case empty
        /// The rows, with what went wrong when the last read failed over rows read before.
        case list(warning: String?)
    }

    /// The list's content, from how the first page's last read went, whether it holds rows, whether a read is under way,
    /// and the last read's failure. Never "No Activity Yet" ahead of a first read or after a failed one.
    static func listing(status: LiteReadStatus, hasItems: Bool, reading: Bool, failure: String?) -> Listing {
        if status == .needsSignIn { return .signIn }
        if hasItems { return .list(warning: status == .failed ? failure ?? unread : nil) }
        if reading || status == .unread { return .loading }
        if status == .failed { return .failed(failure ?? unread) }
        return .empty
    }

    /// A failed read with nothing more said.
    private static var unread: String {
        liteTr(LocalizedStringResource("Your Stellar activity couldn't be read just now. Pull to refresh.", table: "StellarProfile", comment: "Recent Activity on Stellar, in Profile: the account's activity couldn't be read (the service didn't answer). Stellar is never translated"))
    }
}
#endif
