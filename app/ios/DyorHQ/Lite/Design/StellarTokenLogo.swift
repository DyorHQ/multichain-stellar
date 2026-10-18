// Stellar copy of ios/DyorHQ/Design/Components.swift TokenLogo (42cd8c7 sha256:ddb682e47093)
// Stellar copy of ios/DyorHQ/Design/Components.swift LogoDisc (42cd8c7 sha256:8e179eabdd6d)
// Stellar copy of ios/DyorHQ/Design/Components.swift LogoMonogram (42cd8c7 sha256:80b5af3213d5)
// A Stellar asset's logo (docs/DESIGN-stellar-parity.md §3.5). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import StellarKit
import SwiftUI

/// A Stellar asset's logo, decided by what the asset is, never by what it is called (`picture`): XLM's mark for native
/// XLM, Circle's logo for Circle's own USDC (by its issuer), a DyorHQ coin's uploaded art (a launch's image, a Moment
/// coin's Moment's picture; only from DyorHQ's media, `StellarImages`), filled, and letters for everything else, or while
/// nothing can be loaded. A coin named "USDC" never wears Circle's logo. Always circular, on the plate and with the faint
/// ring that suits the appearance (`StellarLogoDisc`), as `TokenLogo` draws Monad's.
struct StellarTokenLogo: View {
    /// The asset's code or the coin's symbol: its letters.
    private let symbol: String
    /// What it draws.
    private let picture: Picture
    var size: CGFloat = 36

    /// What a Stellar logo draws: a bundled logo, by its image name; DyorHQ's own upload, best source first; or the
    /// asset's letters (`StellarLogoMonogram`).
    enum Picture: Equatable {
        case bundled(String)
        case remote([RemoteImageSource])
        case letters
    }

    /// `symbol`'s logo: the bundled one when `classic` ("native", "USDC:G…") is an asset this build knows by its issuer
    /// on `network`, else `image` (a DyorHQ coin's art, from DyorHQ's media only), else its letters.
    init(symbol: String, classic: String? = nil, image: String? = nil, size: CGFloat = 36,
         network: StellarNetwork = LiteGate.pinned.network) {
        self.symbol = symbol
        picture = Self.picture(classic: classic, image: image, pointSize: size, network: network)
        self.size = size
    }

    /// What the logo of an asset with `classic` and `image`, drawn `pointSize` points across, shows: the bundled logo of a
    /// classic asset this build knows by its issuer on `network` (one it doesn't ship draws its letters); else `image`
    /// when it is an upload under the build's media base (`StellarImages`, `LiteMediaPolicy`), Storage's render at the
    /// view's size first; else the letters. A launch's own media from a local stack (plain http, another base) is
    /// letters on every other build.
    static func picture(classic: String?, image: String?, pointSize: CGFloat, network: StellarNetwork = LiteGate.pinned.network,
                        mediaBase: URL = LiteGate.mediaBase, renderBase: URL? = LiteGate.renderBase) -> Picture {
        if let bundled = classic.flatMap({ bundledLogo(classic: $0, network: network) }) {
            return UIImage(named: bundled) == nil ? .letters : .bundled(bundled)
        }
        let sources = StellarImages.sources(image, pointSize: pointSize, mediaBase: mediaBase, renderBase: renderBase)
        return sources.isEmpty ? .letters : .remote(sources)
    }

    /// The bundled logo of a classic asset ("native", or "CODE:ISSUER"), by its issuer and never by its code alone: XLM's
    /// mark (the network's own, `logo-XLM`, Internal/Resources) and Circle's USDC. Nil for every other asset.
    static func bundledLogo(classic: String, network: StellarNetwork) -> String? {
        if classic == "native" { return "logo-XLM" }
        return circleUSDC[network.name] == classic ? "logo-USDC" : nil
    }

    /// Circle's USDC on each network, as "USDC:<Circle's issuing account>".
    static let circleUSDC = [
        StellarNetwork.testnet.name: "USDC:GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5",
        StellarNetwork.mainnet.name: "USDC:GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN",
    ]

    var body: some View {
        StellarLogoDisc(size: size) {
            switch picture {
            case .bundled(let name):
                if let shipped = UIImage(named: name) { Image(uiImage: shipped).resizable().scaledToFit() } else { monogram }
            case .remote(let sources):
                // Capped and downsampled (RemoteImage): a neutral disc for a moment while it loads, then the monogram until
                // it comes; the monogram at once when it failed lately (RemoteImageWait).
                RemoteImage(sources: sources, pointSize: size, contentMode: .fill, grace: RemoteImageWait.grace) { loading in
                    if loading { Color.clear } else { monogram }
                }
            case .letters:
                monogram
            }
        }
    }

    private var monogram: some View { StellarLogoMonogram(symbol: symbol, size: size) }
}

/// The circle every Stellar logo sits in: a neutral plate under the picture, clipped round, with a faint ring that suits
/// the appearance (`Color.logoRing`). Smart Invert leaves the logo as it is but inverts the ring with the card, so the ring
/// still edges the logo on the inverted card.
struct StellarLogoDisc<Content: View>: View {
    let size: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(width: size, height: size)
            .background(Color(.tertiarySystemFill))
            .clipShape(Circle())
            .accessibilityIgnoresInvertColors()
            .overlay(Circle().strokeBorder(Color.logoRing, lineWidth: 0.5))
            .accessibilityHidden(true)
    }
}

/// An asset with no image gets a filled monogram in a colour derived from its symbol, so it reads as a real avatar (and
/// each asset keeps a consistent, distinct colour) rather than a grey placeholder. A DyorHQ coin with no picture it can
/// show wears the same colour as its artwork's placeholder (`StellarArtwork`): one monogram wherever it is drawn.
struct StellarLogoMonogram: View {
    let symbol: String
    let size: CGFloat

    /// `symbol`'s colour, from its characters.
    static func tint(_ symbol: String) -> Color {
        let seed = symbol.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return Color(hue: Double(seed % 360) / 360, saturation: 0.5, brightness: 0.62)
    }

    /// What `symbol`'s letters stand on: its colour, fading to the bottom trailing corner.
    static func ground(_ symbol: String) -> LinearGradient {
        let tint = tint(symbol)
        return LinearGradient(colors: [tint, tint.opacity(0.7)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    var body: some View {
        let letters = ChainText.leading(symbol, 2)
        ZStack {
            Self.ground(symbol)
            // One line, shrunk rather than wrapped, inset from the sides so wide letters fit the circle. "?" for an asset
            // with no symbol that draws.
            Text(verbatim: letters.isEmpty ? "?" : letters.uppercased())
                .font(.system(size: size * 0.4, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(.horizontal, size * 0.12)
                .foregroundStyle(.white)
        }
    }
}
#endif
