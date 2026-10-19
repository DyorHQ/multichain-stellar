// Stellar copy of ios/DyorHQ/Profile/RecentActivityView.swift RecentActivityView (42cd8c7 sha256:9510ad0290c3)
// The account's Stellar activity in Profile (docs/DESIGN-stellar-parity.md §8.12.3; decision 6). Internal builds only
// (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// Recent Activity on Stellar, pushed in Profile as Monad's is: everything the account did on Stellar through DyorHQ
/// (`/v1/activity`: swaps, launches, Moments, Earn, bridges, sends, the account's setup), newest first, each row with its
/// network fee and who paid it (`StellarActivityRow`), linking to its transaction on StellarExpert. A transaction not
/// seen confirmed yet, or one that failed, says so as Monad's pending rows do. The activity is DyorHQ's history, a session
/// read: a passkey account whose session is gone gets "Sign in with your passkey" in its place (decision 6), never a
/// locked state, and nothing prompts until it is tapped.
struct StellarRecentActivityView: View {
    @Environment(\.stellarSession) private var session
    @Environment(Router.self) private var router
    /// A read of the activity is under way (the first one, a pull to refresh or Retry).
    @State private var reading = false

    private var store: LiteStore? { session?.store }

    private var listing: Listing {
        guard let session else { return .loading }
        guard let store else {
            // No store while the session opens; a paused service says why.
            if case .paused(let failure) = session.home {
                return .failed(failure.errorDescription ?? LiteErrorText.describe(failure))
            }
            return .loading
        }
        return Self.listing(status: store.status(.activity), hasItems: !store.activity.isEmpty, reading: reading,
                            failure: store.lastError)
    }

    var body: some View {
        List {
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
                ContentUnavailableView {
                    Label("No Activity Yet", systemImage: "clock.arrow.circlepath")
                } description: {
                    Paragraph(LocalizedStringResource("Your swaps, launches, Moments and Earn deposits on Stellar show up here.", table: "StellarProfile", comment: "Recent Activity on Stellar, in Profile, before the account has done anything on Stellar. Stellar is never translated"))
                } actions: {
                    Button("Start Trading") { Haptics.tap(); router.openStellarSwap() }
                }
            case .list(let warning):
                // The rows last read stay when a new read fails, under what went wrong.
                if let warning { InlineError(message: warning) }
                Section {
                    ForEach(store?.activity ?? []) { StellarActivityRow(item: $0) }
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
        .navigationTitle(tr("Recent Activity"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        // Read on opening, once the session's store is there, and again once a passkey account signs in from the sign-in
        // row (the activity needs a session).
        .task(id: ReadKey(store: store.map(ObjectIdentifier.init), signedIn: session?.access == .session)) { await load() }
    }

    /// What one read waits for.
    private struct ReadKey: Hashable {
        let store: ObjectIdentifier?
        let signedIn: Bool
    }

    private func load() async {
        guard let store else { return }
        reading = true
        defer { reading = false }
        await store.refreshActivity()
    }

    /// Retry: the session looked at again when it is paused, else the activity read again.
    private func retry() async {
        Haptics.tap()
        if store == nil {
            await session?.refreshHome()
        } else {
            await load()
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
        /// Read, and the account has done nothing on Stellar yet.
        case empty
        /// The rows, with what went wrong when the last read failed over rows read before.
        case list(warning: String?)
    }

    /// The list's content, from how the activity's last read went (`LiteStore.status(.activity)`), whether it holds rows,
    /// whether a read is under way, and the last read's failure. Never "No Activity Yet" ahead of a first read or after a
    /// failed one.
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
