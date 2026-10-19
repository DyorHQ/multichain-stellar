// Profile's Stellar pieces (docs/DESIGN-network-switch.md §3.5). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import SwiftUI

/// Profile › Network › Stellar account: the account's short Stellar address, pushing DyorLite's account screen inside
/// Profile's stack (the address to copy, Secured by, Network, the secret key, Sign out of Stellar). Nothing while the
/// account's Stellar address isn't known on this iPhone.
struct StellarAccountRow: View {
    /// The account's Monad address, which its Stellar one is filed under.
    let owner: Address
    @Environment(\.stellarSession) private var stellar

    var body: some View {
        if let address = DyorHQLiteKeys.stellarAddress(for: owner) {
            if let stellar {
                NavigationLink {
                    StellarAccountPage(session: stellar)
                } label: {
                    row(address)
                }
            } else {
                row(address)
            }
        }
    }

    private func row(_ address: String) -> some View {
        LabeledContent {
            Text(verbatim: address.stellarShort)
                .font(.body.monospaced())
                .foregroundStyle(.secondary)
                .speechSpellsOutCharacters()
        } label: {
            SettingsRow(liteTr(LocalizedStringResource("Stellar account", table: "Lite", comment: "Profile › Network, when Stellar is the network: the row of the account's Stellar address, which opens its Stellar account details")),
                        symbol: "person.text.rectangle", tint: .accent)
        }
    }
}

/// The account screen as Profile pushes it. Sign out of Stellar there switches the app to Monad under Profile (§8.12.2),
/// whose Network section then has no Stellar account, so the screen goes back to Profile with it.
private struct StellarAccountPage: View {
    let session: LiteSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        LiteAccountView(session: session)
            .environment(\.liteStyle, .dyorHQ)
            .onChange(of: session.store == nil) { _, signedOut in
                if signedOut { dismiss() }
            }
    }
}

/// Profile › Wallet's Receive and Send while Stellar is the network: Stellar's Receive and Send sheets, the ones Home
/// opens, each with its own Done or Cancel.
enum StellarWalletSheet: String, Identifiable {
    case deposit, withdraw
    var id: String { rawValue }
}

extension View {
    /// Presents Stellar's Receive or Send sheet while `sheet` is set; each reads the account's Stellar session from the
    /// environment, as on Home.
    func stellarWalletSheet(_ sheet: Binding<StellarWalletSheet?>) -> some View {
        modifier(StellarWalletSheetPresenter(sheet: sheet))
    }
}

private struct StellarWalletSheetPresenter: ViewModifier {
    @Binding var sheet: StellarWalletSheet?

    func body(content: Content) -> some View {
        content.sheet(item: $sheet) { sheet in
            switch sheet {
            case .deposit: StellarReceiveSheet()
            case .withdraw: StellarSendSheet()
            }
        }
    }
}
#endif
