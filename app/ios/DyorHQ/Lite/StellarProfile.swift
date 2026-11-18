// Profile's Stellar pieces (docs/DESIGN-stellar-parity.md §8.12.2). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import SwiftUI

/// Profile › Network › Stellar account: the account's short Stellar address, pushing the Stellar account page inside
/// Profile's stack (`StellarAccountView`: the address to copy, Secured by, Network, the minimum balance, the secret key,
/// Sign out of Stellar). Nothing while the account's Stellar address isn't known on this iPhone
/// (`StellarAccountID.wallet(of:session:)`).
struct StellarAccountRow: View {
    /// The account's Monad address, which its Stellar one is filed under.
    let owner: Address
    @Environment(\.stellarSession) private var stellar

    /// "Stellar account": this row's title, and the title of the page it opens.
    static var title: String {
        liteTr(LocalizedStringResource("Stellar account", table: "Lite", comment: "Profile › Network, when Stellar is the network: the row of the account's Stellar address, which opens its Stellar account details"))
    }

    /// The host of the RPC this iPhone sends Stellar transactions to: the build's pinned one (§5.5), never one the server
    /// names. Profile › Network's RPC row while Stellar is the network.
    static var rpcHost: String { StellarManageWalletsView.Network.pinned.rpcHost }

    var body: some View {
        if let wallet = StellarAccountID.wallet(of: owner, session: stellar) {
            if stellar != nil {
                NavigationLink {
                    StellarAccountView()
                } label: {
                    row(wallet)
                }
            } else {
                row(wallet)
            }
        }
    }

    private func row(_ wallet: StellarAccountID) -> some View {
        LabeledContent {
            Text(verbatim: wallet.short)
                .font(.body.monospaced())
                .foregroundStyle(.secondary)
                .speechSpellsOutCharacters()
        } label: {
            SettingsRow(Self.title, symbol: "person.text.rectangle", tint: .accent)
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
