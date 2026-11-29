// How a Stellar account is named on screen: its public profile's @handle and photo (docs/API-lite.md: profile,
// profiles), else its short address. The signed-in account's own and everyone else's alike. Internal builds only
// (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// A Stellar account as the screens name it: its @handle, else its short address ("GABC…WXYZ"); its photo; and the
/// letters an avatar shows without a photo, from the handle, else from the address.
///
/// The signed-in account's own (Profile's header, Home's avatar, the side menu, My Launchpad: `signedIn(_:session:)`)
/// and anyone else's (a coin's creator, a trader, the sender or recipient of an activity row) come from the same place,
/// the session's profiles (`ProfileStore`). Never the sign-in's email or name: an email is private, and the handle is
/// the one name the account chose to show. A blocked or hidden account, one with no profile, and every account while
/// DyorHQ's server has no profiles yet (or the session no store) show the short address and no photo.
struct StellarIdentity: Equatable {
    /// "@handle", else the short address; empty with no address.
    let name: String
    /// The handle without its @; nil without one.
    let handle: String?
    /// The photo as the profile names it: one of the account's own uploads, checked by the server, and loaded only from
    /// DyorHQ's own media (`StellarAvatar`, `StellarImages`). Nil without one.
    let avatar: String?
    /// The letters an avatar shows in place of a photo (`initials(handle:address:)`).
    let initials: String

    init(address: String?, handle: String?, avatar: String?) {
        let handle = handle.flatMap { $0.isEmpty ? nil : $0 }
        self.handle = handle
        self.avatar = avatar.flatMap { $0.isEmpty ? nil : $0 }
        name = handle.map { "@" + $0 } ?? address.map(Self.short) ?? ""
        initials = Self.initials(handle: handle, address: address)
    }

    /// `address` as its profile shows it (`ProfileStore.profile(for:)`): the account's own profile for its own address,
    /// anyone else's public one, read together with the others on screen.
    @MainActor
    init(address: String?, profiles: ProfileStore?) {
        let profile = address.flatMap { profiles?.profile(for: $0) }
        self.init(address: address, handle: profile?.handle, avatar: profile?.avatarUrl)
    }

    /// The signed-in account's own: its Stellar wallet as Profile shows it (`Session.Account.stellar`, else the session's
    /// or the one this iPhone stored for the account), with its session's profiles. Nothing before it has a Stellar
    /// wallet.
    @MainActor
    static func signedIn(_ account: Session.Account?, session: LiteSession?) -> StellarIdentity {
        let wallet = account.flatMap { account in
            account.stellar.flatMap(StellarAccountID.init) ?? StellarAccountID.wallet(of: account.address, session: session)
        }
        return StellarIdentity(address: wallet?.checksummed, profiles: session?.profiles)
    }

    /// VoiceOver's label for a button that opens Profile (Home's avatar, the side menu's first row), which shows only a
    /// photo or the account's name: "Profile, @handle", else "Profile, GABC…WXYZ"; "Profile" alone before the account has
    /// a Stellar wallet. Never the sign-in's email or name.
    var profileButtonLabel: String {
        guard !name.isEmpty else { return tr("Profile") }
        return liteTr(LocalizedStringResource("Profile, \(name)", table: "StellarProfile", comment: "VoiceOver: the button that opens Profile (Home's photo at the top right, the side menu's first row), read with the account's public name. The value is its @handle (@walker_one), else its shortened Stellar address (GABC…WXYZ), never translated"))
    }

    /// "GABC…WXYZ", as Profile shows a Stellar address.
    static func short(_ address: String) -> String {
        StellarAccountID(address)?.short ?? address.stellarShort
    }

    /// The letters in place of a photo: the first letter of each of the handle's first two parts, split at its
    /// underscores ("sky_lark" gives "SL", "skylark42" gives "S"); without a handle, the two characters after the
    /// address's leading G ("GDRX…JUJ6" gives "DR"), since every account's address starts with G; nothing without either.
    static func initials(handle: String?, address: String?) -> String {
        if let handle, !handle.isEmpty {
            let parts = handle.split(separator: "_").prefix(2).compactMap(\.first)
            return String(parts).uppercased()
        }
        guard let address = address?.trimmingCharacters(in: .whitespaces).uppercased(), address.count > 2 else { return "" }
        return String(address.dropFirst().prefix(2))
    }
}

/// `Avatar` for a Stellar account: its photo through the app's image pipeline, from DyorHQ's own uploads only
/// (`StellarImages`, so a link anywhere else is never loaded), else its letters, else the person symbol.
struct StellarAvatar: View {
    let uri: String?
    var initials: String = ""
    var size: CGFloat = 44

    /// Whether `uri` is a photo this build loads: one of DyorHQ's own uploads.
    static func shows(_ uri: String?, size: CGFloat = 44) -> Bool {
        !StellarImages.sources(uri, pointSize: size).isEmpty
    }

    var body: some View {
        let sources = StellarImages.sources(uri, pointSize: size)
        Group {
            if sources.isEmpty {
                placeholder
            } else {
                RemoteImage(sources: sources, pointSize: size) { loading in
                    if loading, size >= 24 { ZStack { Color(.tertiarySystemFill); ImageLoadingSpinner() } } else { placeholder }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityIgnoresInvertColors() // the photo; its ring inverts with the card, like Avatar's
        .overlay(Circle().strokeBorder(Color(.separator).opacity(0.6), lineWidth: 0.5))
        .accessibilityHidden(true)
    }

    private var placeholder: some View {
        ZStack {
            Color(.tertiarySystemFill)
            if initials.isEmpty {
                Image(systemName: "person.fill").font(.system(size: size * 0.46)).foregroundStyle(.secondary)
            } else {
                Text(verbatim: initials).font(.system(size: size * 0.4, weight: .semibold, design: .rounded)).foregroundStyle(.secondary)
            }
        }
    }
}

/// Another account's name inside a row (a trade's trader, an activity row's sender or recipient): its photo, small, and
/// its @handle when its public profile has one, else its short address as the row showed before, in the row's own font.
/// The photo is no taller than the row's line, so no row grows.
struct StellarProfileName: View {
    let address: String
    /// The photo's size, in points.
    var avatarSize: CGFloat = 14
    @Environment(\.stellarSession) private var session

    var body: some View {
        let identity = StellarIdentity(address: address, profiles: session?.profiles)
        HStack(spacing: 4) {
            if StellarAvatar.shows(identity.avatar, size: avatarSize) {
                StellarAvatar(uri: identity.avatar, size: avatarSize)
            }
            Text(verbatim: identity.name).monospacedDigit().lineLimit(1)
        }
    }
}
#endif
