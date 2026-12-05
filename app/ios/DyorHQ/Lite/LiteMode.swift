// Drop-in for the DyorHQ app target (after the Oct 13 submission; see docs/INTEGRATION-ios.md).
// Compiled only into builds with the STELLAR_LITE flag (internal TestFlight group).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// What this build talks to and pins (docs/DESIGN-stellar-native.md §2.6): the Lite API, the media bucket and the
/// contracts it signs calls to, on the network the app is on (`network`, picked in Home's Mainnet | Testnet pill and
/// kept by `LiteNetworkChoice`). Nothing gates the app: every account uses it.
///
/// A network is available only when this build has both its pins and its API: Testnet always; Mainnet once its pins are
/// generated (PinnedContracts+Mainnet.swift, compiled with STELLAR_MAINNET_PINS) and LITE_API_URL_MAINNET is set. Until
/// then the pill shows Mainnet as not available yet, and the app stays on Testnet.
enum LiteGate {
    /// The network the app is on now: the one picked, when this build can run on it (`LiteNetworkChoice.current`).
    static var network: StellarNetwork { LiteNetworkChoice.current }

    /// The networks the pill offers, in its order.
    static let networks: [StellarNetwork] = [.mainnet, .testnet]

    /// The Lite API of the network the app is on; nil in a build that doesn't set it, where the app says it isn't set up.
    static var apiURL: URL? { apiURL(for: network) }

    /// `network`'s Lite API: LITE_API_URL for Testnet, LITE_API_URL_MAINNET for Mainnet, from Info.plist (project.yml);
    /// nil when the build doesn't set it.
    static func apiURL(for network: StellarNetwork) -> URL? {
        info(network == .mainnet ? "LITE_API_URL_MAINNET" : "LITE_API_URL").flatMap(URL.init(string:))
    }

    /// Where Stellar media loads from (`LITE_MEDIA_BASE`, docs/DESIGN-stellar-parity.md §3.8): pinned per build
    /// configuration in project.yml, never taken from the server. The project's `lite-media` bucket in Release,
    /// the local stack's stand-in in Debug; the bucket when a build doesn't set it. One bucket for both networks.
    static var mediaBase: URL { info("LITE_MEDIA_BASE").flatMap(URL.init(string:)) ?? LiteEnvironment.releaseMediaBase }

    /// The storage's image renderer for that bucket (`LITE_RENDER_BASE`): Release only. Nil loads the originals.
    static var renderBase: URL? { info("LITE_RENDER_BASE").flatMap(URL.init(string:)) }

    /// The contracts the app signs calls to now: the pins of the network it is on. The server's sponsor must match, or
    /// Setup stops at its first check ("Update DyorHQ to use Stellar"), so each network's server is that network's.
    static var pinned: PinnedContracts { pins(for: network) ?? testnetPins }

    /// `network`'s pins in this build; nil for a network it has none for (Mainnet until they are generated).
    static func pins(for network: StellarNetwork) -> PinnedContracts? {
        if network == .mainnet {
            #if STELLAR_MAINNET_PINS
            return PinnedContracts.mainnet
            #else
            return nil
            #endif
        }
        return testnetPins
    }

    /// Testnet's pins: Stellar's testnet deployment. A Debug build may pin testnet-qa instead (`LitePinned`, from
    /// LITE_PINNED), when its pins were there at generation; Release always pins testnet.
    static let testnetPins: PinnedContracts = {
        #if DEBUG
        return pins(for: info("LitePinned"), debug: true)
        #else
        return pins(for: info("LitePinned"), debug: false)
        #endif
    }()

    /// The pins for a `LitePinned` setting: testnet unless a Debug build asks for testnet-qa and has its pins.
    static func pins(for setting: String?, debug: Bool) -> PinnedContracts {
        guard debug else { return .testnet }
        switch setting {
        case "testnet-qa":
            #if STELLAR_QA_PINS
            return .testnetQA
            #else
            return .testnet
            #endif
        default:
            return .testnet
        }
    }

    /// Whether this build can run on `network`: it has the network's pins and its API.
    static func isAvailable(_ network: StellarNetwork) -> Bool { pins(for: network) != nil && apiURL(for: network) != nil }

    /// The networks this build can run on, in the pill's order.
    static var available: [StellarNetwork] { networks.filter(isAvailable) }

    /// Whether the network the app is on is a test network, whose balances have no value (`StellarChain.isTestnet`).
    static var isTestnet: Bool { pinned.network != .mainnet }

    /// The environment of the network the app is on. Only read once `apiURL` is known to be set.
    static var environment: LiteEnvironment { environment(for: network)! }

    /// `network`'s environment; nil when this build can't run on it.
    static func environment(for network: StellarNetwork) -> LiteEnvironment? {
        guard let api = apiURL(for: network), let pins = pins(for: network) else { return nil }
        let build = Int(info("CFBundleVersion") ?? "0") ?? 0
        return LiteEnvironment(apiURL: api, pinned: pins, buildNumber: build, mediaBase: mediaBase, renderBase: renderBase)
    }

    /// An Info.plist string; nil when it is missing or empty.
    private static func info(_ key: String) -> String? {
        guard let text = Bundle.main.object(forInfoDictionaryKey: key) as? String, !text.isEmpty else { return nil }
        return text
    }
}
#endif
