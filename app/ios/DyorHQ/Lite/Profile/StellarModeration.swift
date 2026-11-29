// Reporting and blocking another account's public profile (App Store guideline 1.2: public user content needs a way to
// report it and to block who posts it): the menu on another account's row, the report sheet and the short confirmation
// after each. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// What another account's row offers about its public profile: Report, and Block or Unblock.
///
/// Only on someone else's G… address, while DyorHQ's server has profiles (`ProfileStore.isAvailable`) and the account
/// can sign in to act on it (not a watched address); never on the account's own, whose row offers nothing.
enum StellarModeration: Hashable {
    case report, block, unblock

    /// What a row naming `address` offers: Report, then Block or Unblock (as `blocked` says), or nothing.
    static func offered(for address: String, owner: String?, blocked: Bool, available: Bool, canSign: Bool) -> [StellarModeration] {
        guard available, canSign, let owner, let account = StellarAccountID(address), account.kind == .account,
              account.checksummed != StellarAccountID(owner)?.checksummed else { return [] }
        return [.report, blocked ? .unblock : .block]
    }

    /// What a row naming `address` offers, from the account's Stellar session and its profiles.
    @MainActor
    static func offered(for address: String, session: LiteSession?) -> [StellarModeration] {
        guard let session, let profiles = session.profiles else { return [] }
        let blocked = StellarAccountID(address).map { profiles.blocked.contains($0.checksummed) } ?? false
        return offered(for: address, owner: profiles.owner, blocked: blocked, available: profiles.isAvailable, canSign: session.canSign)
    }

    /// The menu item's title.
    var title: LocalizedStringResource {
        switch self {
        case .report:
            LocalizedStringResource("Report", table: "StellarProfile", comment: "[tight] A menu item on another account's row (a coin's creator, a trader): report its public profile (its handle and photo) to DyorHQ")
        case .block:
            LocalizedStringResource("Block", table: "StellarProfile", comment: "[tight] A menu item on another account's row (a coin's creator, a trader): hide its public handle and photo from the user everywhere in the app")
        case .unblock:
            LocalizedStringResource("Unblock", table: "StellarProfile", comment: "[tight] A menu item on the row of an account the user blocked: show its public handle and photo again")
        }
    }

    var symbol: String {
        switch self {
        case .report: "exclamationmark.bubble"
        case .block: "hand.raised"
        case .unblock: "hand.raised.slash"
        }
    }

    /// The short confirmation once it is done.
    var done: LocalizedStringResource {
        switch self {
        case .report:
            LocalizedStringResource("Thanks. DyorHQ will review this profile.", table: "StellarProfile", comment: "A short confirmation after the user reported another account's public profile. DyorHQ is never translated")
        case .block:
            LocalizedStringResource("Blocked. You won't see this account's handle or photo.", table: "StellarProfile", comment: "A short confirmation after the user blocked another account: its public handle and photo are hidden from the user everywhere in the app")
        case .unblock:
            LocalizedStringResource("Unblocked.", table: "StellarProfile", comment: "A short confirmation after the user unblocked an account: its public handle and photo show again")
        }
    }
}

extension EnvironmentValues {
    /// What a row asks the screen around it for another account (`stellarModeration()` sets it): the report sheet, a
    /// block or an unblock. Nil where no screen offers moderation; the rows then offer none.
    @Entry var stellarModerate: ((StellarModeration, String) -> Void)? = nil
}

extension View {
    /// Lets the rows inside moderate other accounts' profiles (`StellarModerationItems`): Report opens the report sheet,
    /// Block and Unblock act at once (the account's handle and photo go or come back everywhere before the server
    /// answers), and each ends with a short confirmation at the bottom of the screen, or what went wrong.
    func stellarModeration() -> some View {
        modifier(StellarModerationHost())
    }

    /// Report, and Block or Unblock, for `address` in the row's context menu, when the row offers them
    /// (`StellarModeration`): nothing on the account's own row.
    func stellarModerationMenu(for address: String) -> some View {
        modifier(StellarModerationMenu(address: address))
    }
}

/// The screen's side of moderation: the report sheet, block and unblock, and the confirmation.
private struct StellarModerationHost: ViewModifier {
    @Environment(\.stellarSession) private var session
    @State private var reporting: Reported?
    @State private var notice: String?

    private struct Reported: Identifiable {
        let address: String
        var id: String { address }
    }

    func body(content: Content) -> some View {
        content
            .environment(\.stellarModerate) { action, address in perform(action, on: address) }
            .sheet(item: $reporting) { reported in
                StellarReportSheet(address: reported.address) { notice = liteTr(StellarModeration.report.done) }
            }
            .overlay(alignment: .bottom) {
                if let notice {
                    Paragraph(verbatim: notice)
                        .font(.footnote.weight(.medium))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.horizontal, Space.group)
                        .padding(.bottom, Space.group)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .task(id: notice) {
                            try? await Task.sleep(for: .seconds(2.5))
                            self.notice = nil
                        }
                }
            }
            .animation(.default, value: notice)
    }

    private func perform(_ action: StellarModeration, on address: String) {
        guard let profiles = session?.profiles, let account = StellarAccountID(address) else { return }
        Haptics.tap()
        switch action {
        case .report:
            reporting = Reported(address: account.checksummed)
        case .block, .unblock:
            Task {
                do {
                    if action == .block { try await profiles.block(account.checksummed) } else { try await profiles.unblock(account.checksummed) }
                    notice = liteTr(action.done)
                } catch where AccountDeletion.isCancellation(error) {
                    // A sign-in prompt was closed (the passkey sheet, or the Stellar sign-in's own): nothing changed.
                } catch {
                    notice = LiteErrorText.describe(error, moderating: action == .block ? .block : .unblock)
                }
            }
        }
    }
}

/// The context menu on another account's row (`stellarModerationMenu(for:)`).
private struct StellarModerationMenu: ViewModifier {
    let address: String
    @Environment(\.stellarSession) private var session
    @Environment(\.stellarModerate) private var moderate

    func body(content: Content) -> some View {
        if moderate == nil || StellarModeration.offered(for: address, session: session).isEmpty {
            content
        } else {
            content.contextMenu { StellarModerationItems(address: address) }
        }
    }
}

/// Report, and Block or Unblock, as menu items for `address`: nothing for the account's own address, a watched address,
/// while profiles aren't available, or outside a screen that offers moderation.
struct StellarModerationItems: View {
    let address: String
    @Environment(\.stellarSession) private var session
    @Environment(\.stellarModerate) private var moderate

    var body: some View {
        if let moderate {
            ForEach(StellarModeration.offered(for: address, session: session), id: \.self) { action in
                Button(role: action == .block ? .destructive : nil) { moderate(action, address) } label: {
                    Label { Text(action.title) } icon: { Image(systemName: action.symbol) }
                }
            }
        }
    }
}

/// A row naming another account, as a coin's creator on its page: its photo and @handle when it has a public profile,
/// else its short address as `StellarAddressRow` shows it; Copy Address and View on StellarExpert in its context menu,
/// and on someone else's row Report, and Block or Unblock, there and in the ••• button beside the name.
struct StellarProfileRow: View {
    private let title: Text
    let address: StellarAccountID
    @Environment(\.stellarSession) private var session
    @Environment(\.stellarModerate) private var moderate

    init(title: LocalizedStringKey, address: StellarAccountID) {
        self.title = Text(title)
        self.address = address
    }

    var body: some View {
        let identity = StellarIdentity(address: address.checksummed, profiles: session?.profiles)
        let offered = moderate == nil ? [] : StellarModeration.offered(for: address.checksummed, session: session)
        LabeledContent {
            HStack(spacing: 6) {
                if StellarAvatar.shows(identity.avatar, size: 22) {
                    StellarAvatar(uri: identity.avatar, initials: identity.initials, size: 22)
                }
                if identity.handle == nil {
                    StellarAddressText(address)
                } else {
                    Text(verbatim: identity.name).lineLimit(1).accessibilityLabel(Text(verbatim: "\(identity.name), \(address.checksummed)"))
                }
                if !offered.isEmpty {
                    Menu {
                        StellarModerationItems(address: address.checksummed)
                    } label: {
                        Image(systemName: "ellipsis.circle").imageScale(.medium)
                    }
                    .accessibilityLabel(Text("Report or block this account", tableName: "StellarProfile", comment: "VoiceOver: the ••• button beside another account's name (a coin's creator), which offers Report and Block"))
                }
            }
            .foregroundStyle(.secondary)
        } label: {
            title
        }
        .contextMenu {
            Button("Copy Address", systemImage: "doc.on.doc") { address.copy() }
            if let page = address.explorerURL() {
                Link(destination: page) {
                    Label {
                        Text("View on StellarExpert", tableName: "StellarCommon", comment: "A menu item and a link: opens this address, contract or transaction on StellarExpert, a Stellar block explorer. StellarExpert is never translated")
                    } icon: {
                        Image(systemName: "safari")
                    }
                }
            }
            StellarModerationItems(address: address.checksummed)
        }
    }
}

/// Report Profile: why (one of four reasons) and an optional note of up to 200 characters, then Send Report
/// (`ProfileStore.report`). `onSent` runs once the report is sent, as the sheet closes.
struct StellarReportSheet: View {
    let address: String
    let onSent: () -> Void
    @Environment(\.stellarSession) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var reason: StellarReportReason?
    @State private var note = ""
    @State private var sending = false
    @State private var error: String?

    /// The note's length as the server counts it (Unicode scalars once composed, spaces around it dropped).
    static func noteLength(_ note: String) -> Int {
        note.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.unicodeScalars.count
    }

    /// Each reason, as the sheet words it.
    static func title(_ reason: StellarReportReason) -> LocalizedStringResource {
        switch reason {
        case .spam:
            LocalizedStringResource("Spam or scam", table: "StellarProfile", comment: "Report Profile: one of the reasons to report another account's public profile (its handle and photo)")
        case .impersonation:
            LocalizedStringResource("Pretending to be someone else", table: "StellarProfile", comment: "Report Profile: one of the reasons to report another account's public profile: it impersonates a person, a project or DyorHQ")
        case .offensive:
            LocalizedStringResource("Offensive or abusive", table: "StellarProfile", comment: "Report Profile: one of the reasons to report another account's public profile: its handle or photo is offensive or abusive")
        case .other:
            LocalizedStringResource("Something else", table: "StellarProfile", comment: "Report Profile: the reason for any other problem with another account's public profile; the note can say more")
        }
    }

    private var length: Int { Self.noteLength(note) }
    private var canSend: Bool { reason != nil && !sending && length <= ProfileStore.reportNoteMax }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        let identity = StellarIdentity(address: address, profiles: session?.profiles)
                        StellarAvatar(uri: identity.avatar, initials: identity.initials, size: 32)
                        Text(verbatim: identity.name).font(.body.weight(.semibold)).monospacedDigit()
                    }
                }
                Section {
                    ForEach(StellarReportReason.allCases, id: \.self) { option in
                        Button { Haptics.selection(); reason = option } label: {
                            HStack {
                                Text(Self.title(option)).foregroundStyle(.primary)
                                Spacer()
                                if reason == option { Image(systemName: "checkmark").foregroundStyle(Color.brand).fontWeight(.semibold) }
                            }
                        }
                        .accessibilityAddTraits(reason == option ? .isSelected : [])
                    }
                } header: {
                    Text("Why are you reporting this profile?", tableName: "StellarProfile", comment: "Report Profile: the header over the four reasons to choose from")
                }
                Section {
                    TextField(text: $note, prompt: Text("Add a note (optional)", tableName: "StellarProfile", comment: "Report Profile: the placeholder of the field where the user may say more about the report, up to 200 characters"), axis: .vertical) {
                        Text("Add a note (optional)", tableName: "StellarProfile", comment: "Report Profile: the placeholder of the field where the user may say more about the report, up to 200 characters")
                    }
                    .lineLimit(2...5)
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "\(length)/\(ProfileStore.reportNoteMax)")
                            .monospacedDigit()
                            .foregroundStyle(length > ProfileStore.reportNoteMax ? Color.attention : Color.secondary)
                        if let error { InlineError(message: error) }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(tr(LocalizedStringResource("Report Profile", table: "StellarProfile", comment: "The title of the sheet that reports another account's public profile (its handle and photo) to DyorHQ")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(sending) }
                ToolbarItem(placement: .confirmationAction) {
                    if sending {
                        ProgressView().controlSize(.small)
                    } else {
                        Button { Task { await send() } } label: {
                            Text("Send Report", tableName: "StellarProfile", comment: "The report sheet's button: sends the report of another account's public profile to DyorHQ")
                        }
                        .fontWeight(.semibold)
                        .disabled(!canSend)
                    }
                }
            }
            .interactiveDismissDisabled(sending)
        }
        .presentationDetents([.large])
    }

    private func send() async {
        guard let reason, let profiles = session?.profiles else { return }
        sending = true
        error = nil
        defer { sending = false }
        do {
            try await profiles.report(address, reason: reason, note: note)
            Haptics.success()
            onSent()
            dismiss()
        } catch where isUserCancellation(error) {
            // The passkey prompt was closed: nothing was sent.
        } catch {
            self.error = LiteErrorText.describe(error, moderating: .report)
        }
    }
}
#endif
