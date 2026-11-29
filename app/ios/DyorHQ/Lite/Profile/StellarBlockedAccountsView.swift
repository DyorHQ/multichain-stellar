// Profile › Blocked Accounts on Stellar: the accounts the signed-in account blocked, each with Unblock (App Store
// guideline 1.2: a way to block who posts public content, and to take a block back). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// Profile › Blocked Accounts: the accounts the signed-in account blocked (`ProfileStore.blocked`), each by its short
/// Stellar address, since a blocked account's handle and photo stay hidden by design (`ProfileStore.profile(for:)` shows
/// nothing for it), with Unblock as a swipe action and as a button. An unblock takes effect at once: the row goes, and the
/// account's handle and photo show again everywhere before the server answers (`ProfileStore.unblock`); a refusal brings
/// the row back and says why. With nothing blocked, the screen says so and what blocking does.
///
/// Profile lists the screen where blocks can change or are there to see (`listed(account:session:)`): an account that
/// signs, with its Stellar session's profiles, on a server that has them, or with accounts blocked. If the server turns
/// out to have no profiles while the screen is open (`ProfileStore.isAvailable` false: its own refresh, or an unblock,
/// answered 404), the screen stays, says why the list can't change, and Unblock is off: Profile pushes it by value
/// (`ProfileView.StellarDestination`), so it doesn't depend on its row staying listed.
struct StellarBlockedAccountsView: View {
    @Environment(\.stellarSession) private var session
    @State private var model = StellarBlockedAccountsModel()

    private var profiles: ProfileStore? { session?.profiles }
    private var available: Bool { profiles?.isAvailable ?? false }

    var body: some View {
        let blocked = Self.rows(profiles?.blocked ?? [])
        List {
            if !available {
                Section {
                    Label {
                        Paragraph(Self.unavailableNote)
                    } icon: {
                        Image(systemName: "info.circle").foregroundStyle(.secondary)
                    }
                    .font(.subheadline)
                }
            }
            if blocked.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label { Text(Self.emptyTitle) } icon: { Image(systemName: "hand.raised") }
                    } description: {
                        Paragraph(Self.emptyMessage)
                    }
                    .listRowBackground(Color.clear)
                } footer: {
                    outcome
                }
            } else {
                Section {
                    ForEach(blocked, id: \.self) { address in row(address) }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        outcome
                        Paragraph(Self.footer)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(tr(Self.title))
        .navigationBarTitleDisplayMode(.inline)
        // The blocks as the server holds them now (a block made on another iPhone, or one taken back there).
        .task { await profiles?.refresh() }
    }

    /// What the last unblock did, or why it didn't: under the list, or under the empty screen once its row is gone.
    @ViewBuilder private var outcome: some View {
        if let error = model.error {
            InlineError(message: error)
        } else if let notice = model.notice {
            Label(notice, systemImage: "checkmark.circle.fill").foregroundStyle(Color.positive)
        }
    }

    private func row(_ address: String) -> some View {
        let id = StellarAccountID(address)
        return HStack(spacing: 12) {
            StellarAvatar(uri: nil, initials: StellarIdentity.initials(handle: nil, address: address), size: 32)
            if let id {
                StellarAddressText(id)
            } else {
                Text(verbatim: StellarIdentity.short(address)).font(.body.monospaced())
            }
            Spacer(minLength: 8)
            if model.unblocking.contains(address) {
                ProgressView().controlSize(.small)
            } else {
                Button { Task { await model.unblock(address, profiles) } } label: {
                    Text(StellarModeration.unblock.title)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!available)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button { Task { await model.unblock(address, profiles) } } label: {
                Label { Text(StellarModeration.unblock.title) } icon: { Image(systemName: StellarModeration.unblock.symbol) }
            }
            .tint(Color.brand)
            .disabled(!available || model.unblocking.contains(address))
        }
        .contextMenu {
            if let id { Button("Copy Address", systemImage: "doc.on.doc") { id.copy() } }
        }
    }

    // MARK: - What the screen shows

    /// The rows: each blocked address once, in a stable order (a blocked account has no handle to sort by).
    static func rows(_ blocked: Set<String>) -> [String] {
        blocked.sorted()
    }

    /// Whether Profile lists Blocked Accounts: an account that signs (a watched address has no profile of its own and
    /// blocks nothing), with its Stellar session's profiles, on a server that has them, or with accounts blocked (saved
    /// on this iPhone, or kept after an unblock the server couldn't take), which the screen shows with its note on why
    /// they can't change for now. Hidden for a server without profiles when nothing is blocked: there is nothing to see
    /// or change.
    @MainActor
    static func listed(account: Session.Account?, session: LiteSession?) -> Bool {
        guard let account, account.canSign, let session, session.canSign, let profiles = session.profiles else { return false }
        return profiles.isAvailable || !profiles.blocked.isEmpty
    }

    static let title = LocalizedStringResource("Blocked Accounts", table: "StellarProfile", comment: "Profile on Stellar: the row, and the title of the screen it opens, that lists the accounts the user blocked; a blocked account's public handle and photo are hidden from the user everywhere in the app")
    static let emptyTitle = LocalizedStringResource("No Blocked Accounts", table: "StellarProfile", comment: "[tight] Profile › Blocked Accounts on Stellar, when the user hasn't blocked any account: the title of the empty screen")
    static let emptyMessage = LocalizedStringResource("When you block an account from its menu, its handle and photo stay hidden from you, and it shows here so you can unblock it.", table: "StellarProfile", comment: "Profile › Blocked Accounts on Stellar, under No Blocked Accounts: an account is blocked from the ••• or long-press menu on its row (a coin's creator, a trade, an activity row); its public handle and photo are then hidden from the user, and it is listed here, where it can be unblocked")
    static let footer = LocalizedStringResource("You don't see these accounts' handles or photos anywhere in DyorHQ. Unblock an account to see them again.", table: "StellarProfile", comment: "Profile › Blocked Accounts on Stellar, under the list of blocked accounts (each shown by its shortened Stellar address): their public handles and photos are hidden from the user throughout the app; unblocking one shows them again. DyorHQ is never translated")
    static let unavailableNote = LocalizedStringResource("Profiles aren't available on DyorHQ right now, so these blocks can't change. Try again later.", table: "StellarProfile", comment: "Profile › Blocked Accounts on Stellar, when DyorHQ's server doesn't offer profiles (yet, or for now): the accounts the user blocked can't be unblocked until it does. DyorHQ is never translated")
}

/// Blocked Accounts' unblocks: which are under way, and what the last one did or why it didn't, in plain words
/// (`LiteErrorText.describe(_:moderating:)`). The view reads it; tests drive it with a session's profiles.
@MainActor
@Observable
final class StellarBlockedAccountsModel {
    /// The addresses being unblocked now: their rows show a spinner in place of Unblock.
    private(set) var unblocking: Set<String> = []
    /// Why the last unblock didn't go through.
    private(set) var error: String?
    /// What the last unblock did.
    private(set) var notice: String?

    /// Unblocks `address` (`ProfileStore.unblock`): its row goes at once and comes back if the server refuses. A
    /// sign-in prompt closed (the passkey sheet, or the Stellar sign-in's own prompt: `AccountDeletion.isCancellation`)
    /// changes nothing and says nothing.
    func unblock(_ address: String, _ profiles: ProfileStore?) async {
        guard let profiles, profiles.isAvailable, !unblocking.contains(address) else { return }
        unblocking.insert(address)
        error = nil
        notice = nil
        defer { unblocking.remove(address) }
        Haptics.tap()
        do {
            try await profiles.unblock(address)
            notice = liteTr(StellarModeration.unblock.done)
        } catch where AccountDeletion.isCancellation(error) {
            // A sign-in prompt was closed: the account stays blocked, and its row stays.
        } catch {
            self.error = LiteErrorText.describe(error, moderating: .unblock)
        }
    }
}
#endif
