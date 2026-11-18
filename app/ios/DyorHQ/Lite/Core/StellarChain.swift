// The network the app runs on (docs/DESIGN-stellar-native.md §2.6): Stellar, the only one. Internal builds only
// (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import Foundation

/// Stellar, as the screens name it: its name, its mark and whether this build is on its test network.
enum StellarChain {
    /// Never translated: drawn with `Text(verbatim:)`, and a `%@` that names it isn't translated either.
    static let name = "Stellar" // not localized: a network's name
    /// Stellar's official mark on a black disc (`logo-XLM.png`, Internal/Resources).
    static let markImage = "logo-XLM"
    /// A test network, whose balances have no value: this build pins Stellar's testnet (`LiteGate.isTestnet`). It
    /// decides the Testnet badge and every testnet line, so a mainnet build needs no change to them.
    static var isTestnet: Bool { LiteGate.isTestnet }

    /// The chain as Profile names it: "Stellar testnet", or "Stellar".
    static var chainLabel: String {
        isTestnet ? liteTr(LocalizedStringResource("Stellar testnet", table: "Lite", comment: "Profile › Network, the Chain row, when Stellar is the network: Stellar's test network. Stellar is a network's name, never translated")) : name
    }
}

/// Stellar's tabs, in the tab bar's order: Home, Launch, Earn and Disperse (docs/DESIGN-stellar-native.md §3.5). The
/// router keeps the selection (`Router.stellarTab`), and the side menu's rows open them.
enum StellarTab: String, CaseIterable, Identifiable, Hashable {
    case home, launch, earn, disperse
    var id: String { rawValue }
}

extension String {
    /// A Stellar address as Profile shows it: its first and last four characters, `GBQ4…7ZKD`.
    var stellarShort: String { count > 12 ? "\(prefix(4))…\(suffix(4))" : self }
}
#endif
