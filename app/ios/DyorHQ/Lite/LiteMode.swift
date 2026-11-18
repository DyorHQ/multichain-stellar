// Drop-in for the DyorHQ app target (after the Oct 13 submission; see docs/INTEGRATION-ios.md).
// Compiled only into builds with the STELLAR_LITE flag (internal TestFlight group).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// What this build talks to and pins (docs/DESIGN-stellar-native.md §2.6): the Lite API, the media bucket and the
/// contracts it signs calls to. Nothing gates the app: every account uses it.
enum LiteGate {
    /// LITE_API_URL from Info.plist; nil in a build that doesn't set it, where the app says it isn't set up.
    static var apiURL: URL? { info("LITE_API_URL").flatMap(URL.init(string:)) }

    /// Where Stellar media loads from (`LITE_MEDIA_BASE`, docs/DESIGN-stellar-parity.md §3.8): pinned per build
    /// configuration in project.yml, never taken from the server. The project's `lite-media` bucket in Release,
    /// the local stack's stand-in in Debug; the bucket when a build doesn't set it.
    static var mediaBase: URL { info("LITE_MEDIA_BASE").flatMap(URL.init(string:)) ?? LiteEnvironment.releaseMediaBase }

    /// The storage's image renderer for that bucket (`LITE_RENDER_BASE`): Release only. Nil loads the originals.
    static var renderBase: URL? { info("LITE_RENDER_BASE").flatMap(URL.init(string:)) }

    /// The contracts this build signs calls to: Stellar's testnet deployment. A Debug build may pin testnet-qa instead
    /// (`LitePinned`, from LITE_PINNED), when its pins were there at generation; Release always pins testnet. The server's
    /// sponsor must match, or Setup stops at its first check ("Update DyorHQ to use Stellar"), so the server's network
    /// is this one.
    static let pinned: PinnedContracts = {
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

    /// Whether that network is a test network, whose balances have no value (`StellarChain.isTestnet`).
    static var isTestnet: Bool { pinned.network != .mainnet }

    /// Only read once `apiURL` is known to be set.
    static var environment: LiteEnvironment {
        let build = Int(info("CFBundleVersion") ?? "0") ?? 0
        return LiteEnvironment(apiURL: apiURL!, pinned: pinned, buildNumber: build, mediaBase: mediaBase, renderBase: renderBase)
    }

    /// An Info.plist string; nil when it is missing or empty.
    private static func info(_ key: String) -> String? {
        guard let text = Bundle.main.object(forInfoDictionaryKey: key) as? String, !text.isEmpty else { return nil }
        return text
    }
}
#endif
