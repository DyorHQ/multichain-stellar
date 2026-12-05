// The network the app is on, Mainnet or Testnet, as picked in Home's pill (docs/DESIGN-stellar-native.md §2.6). Internal
// builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorLite
import Foundation
import Observation
import StellarKit

/// The network picked in Home's Mainnet | Testnet pill, kept on this iPhone (`stellar.network` in UserDefaults) for
/// every account alike.
///
/// - The app opens on Mainnet when this build can run on it, and on Testnet otherwise (`LiteGate.available`).
/// - A pick this build can't run on (Mainnet before its pins and API are in, or a setting another build left) is never
///   used: the app is on the first network it can run on.
/// - Switching keeps the account and its key: the root makes the account's session for the new network
///   (`StellarSessions`), which signs in with the same key, without the user signing in again.
/// - The first switch to Testnet says first that test XLM has no value (`needsTestnetNote`).
@MainActor
@Observable
final class LiteNetworkChoice {
    static let shared = LiteNetworkChoice()

    /// Where the pick is kept.
    nonisolated static let key = "stellar.network"
    /// Set once the note about Testnet was shown, so it shows once per iPhone.
    nonisolated static let testnetNoteKey = "stellar.network.testnetNoteSeen"

    /// The network the app is on; observed, so the root and the pill draw again when it changes.
    private(set) var selected: StellarNetwork

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let available: () -> [StellarNetwork]

    init(defaults: UserDefaults = .standard, available: @escaping () -> [StellarNetwork] = { LiteGate.available }) {
        self.defaults = defaults
        self.available = available
        selected = Self.resolve(stored: defaults.string(forKey: Self.key), available: available())
    }

    /// The network the app is on, read where no instance is at hand (`LiteGate.network`): the same answer as
    /// `shared.selected`, from the same setting.
    nonisolated static var current: StellarNetwork {
        resolve(stored: UserDefaults.standard.string(forKey: key), available: LiteGate.available)
    }

    /// The network for a kept pick: the pick when this build can run on it, else the first one it can (Mainnet before
    /// Testnet), else Testnet.
    nonisolated static func resolve(stored: String?, available: [StellarNetwork]) -> StellarNetwork {
        if let stored, let picked = available.first(where: { $0.name == stored }) { return picked }
        return available.first ?? .testnet
    }

    /// Whether the pill can switch to `network` in this build.
    func canSelect(_ network: StellarNetwork) -> Bool { available().contains(network) }

    /// Switches the app to `network` and keeps the pick. False, and nothing changes, when this build can't run on it.
    @discardableResult
    func select(_ network: StellarNetwork) -> Bool {
        guard canSelect(network) else { return false }
        defaults.set(network.name, forKey: Self.key)
        if selected != network { selected = network }
        return true
    }

    /// Whether switching to `network` first says that test XLM has no value: Testnet, until the note was seen once.
    func needsTestnetNote(for network: StellarNetwork) -> Bool {
        network != .mainnet && !defaults.bool(forKey: Self.testnetNoteKey)
    }

    /// The note about Testnet was seen: it doesn't show again.
    func noteTestnetSeen() { defaults.set(true, forKey: Self.testnetNoteKey) }
}
#endif
