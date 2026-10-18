// A DyorHQ coin's picture on Stellar (docs/DESIGN-stellar-parity.md §3.5, §3.8): what a logo and a coin's artwork show
// for a launch's image on the hosted media base, for media a local stack served (QALNCH's), and for the assets whose
// logos ship in the app; that every route a launch's row comes from gives the row its image, and that a Moment's coin
// wears its Moment's picture; that a hosted image decodes through the app's image pipeline, Storage's render first; and
// that a coin with no picture wears the same monogram, in the same colour, as a round logo and as artwork.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import SwiftUI
import XCTest

@MainActor
final class StellarLogoTests: XCTestCase {
    /// The hosted backend's media base and its renderer, as the Release build pins them (Internal/generate.py), and the
    /// local stack's stand-in, as Debug pins it.
    private let hosted = LiteEnvironment.releaseMediaBase
    private let hostedRender = URL(string: "https://fmnjqrguvopusfufmirs.supabase.co/storage/v1/render/image/public/lite-media/")!
    private let local = URL(string: "http://127.0.0.1:8000/lite/v1/local-media/lite-media/")!
    private let creator = "GC2ZOX4T3SGJUD76QSROA6NQZMXLR53UGTDFUO7ZJPXRHVGDIEER3SZV"
    private let file = "07bd2cc3-4fe5-49e9-bed3-b7cf24336ac2.jpg"

    /// An upload under `base`, as the API's upload ticket names it (`uploads/<address>/<uuid>.<ext>`).
    private func upload(_ base: URL) -> String { "\(base.absoluteString)uploads/\(creator)/\(file)" }

    // MARK: - What a logo shows

    func testALaunchImageOnTheHostedBaseLoadsTheRenderAtTheRowsSizeThenTheOriginal() {
        let image = upload(hosted)
        let render = "\(hostedRender.absoluteString)uploads/\(creator)/\(file)?width=96&resize=contain&quality=70"
        let sources = [render, image].map { RemoteImageSource(url: URL(string: $0)!) }
        // Top Tokens, Portfolio and search rows (34 pt) and a launch with no issuer: the picture, never letters.
        XCTAssertEqual(StellarTokenLogo.picture(classic: nil, image: image, pointSize: 34, mediaBase: hosted, renderBase: hostedRender), .remote(sources))
        // The board's card asks the same picture at its own size; a page header above the renderer's 768 px, the original.
        XCTAssertEqual(StellarImages.sources(image, pointSize: StellarArtwork.cardPointSize, mediaBase: hosted, renderBase: hostedRender).last?.url.absoluteString, image)
        XCTAssertEqual(StellarImages.sources(image, pointSize: 400, mediaBase: hosted, renderBase: hostedRender).map(\.url.absoluteString), [image])
    }

    func testMediaALocalStackServedShowsLettersOnAHostedBuild() {
        // QALNCH's metadata URI, written by a local stack: no picture on any build that loads the hosted base.
        let qalnch = "http://127.0.0.1:8000/lite/v1/local-media/lite-media/launches/\(creator)/4dcf2829-9e4e-48d1-afab-c225c65aabad.json"
        for image in [nil, "", qalnch, upload(local), upload(URL(string: "http://127.0.0.1:7450/lite/v1/local-media/lite-media/")!),
                      "https://elsewhere.example/storage/v1/object/public/lite-media/uploads/\(creator)/\(file)"] {
            XCTAssertEqual(StellarTokenLogo.picture(classic: nil, image: image, pointSize: 34, mediaBase: hosted, renderBase: hostedRender), .letters, image ?? "nil")
        }
        // A Debug build, pinned to the local stand-in, shows the local original (which its loader then refuses: http).
        XCTAssertEqual(StellarTokenLogo.picture(classic: nil, image: upload(local), pointSize: 34, mediaBase: local, renderBase: nil),
                       .remote([RemoteImageSource(url: URL(string: upload(local))!)]))
    }

    func testXLMAndCirclesUSDCWearTheirLogosByIssuerWhateverImageIsGiven() {
        let image = upload(hosted)
        XCTAssertEqual(StellarTokenLogo.picture(classic: "native", image: image, pointSize: 34, network: .testnet, mediaBase: hosted, renderBase: nil), .bundled("logo-XLM"))
        XCTAssertEqual(StellarTokenLogo.picture(classic: StellarTokenLogo.circleUSDC[StellarNetwork.testnet.name], image: nil, pointSize: 34, network: .testnet,
                                                mediaBase: hosted, renderBase: nil), .bundled("logo-USDC"))
        // A coin named USDC from anyone else: its own picture, or its letters.
        XCTAssertEqual(StellarTokenLogo.picture(classic: "USDC:\(creator)", image: nil, pointSize: 34, network: .testnet, mediaBase: hosted, renderBase: nil), .letters)
        XCTAssertEqual(StellarTokenLogo.picture(classic: nil, image: image, pointSize: 34, network: .testnet, mediaBase: hosted, renderBase: nil),
                       .remote([RemoteImageSource(url: URL(string: image)!)]))
    }

    // MARK: - What the routes give the rows

    /// Each route's answer for a launch with an image, as the API's fixtures hold it (backend/tests/fixtures/api: the
    /// routes' own code produces them in the backend's fixture tests), read as the phone reads it: Top Tokens
    /// (/v1/markets), My Holdings and the Portfolio (/v1/holdings, both views), the Launch board (/v1/launches), My
    /// Launchpad (/v1/launchpad/me), the launch's page (/v1/launches/:token) and the search (/v1/assets). Each gives its
    /// row ECAT's upload, and the logo drawn from it is the picture under the fixtures' media base (https), never letters.
    func testEveryRouteGivesALaunchsRowsItsImageAndTheLogoShowsIt() throws {
        let base = URL(string: "https://example.supabase.co/storage/v1/object/public/lite-media/")!
        let ecat = "\(base.absoluteString)uploads/GDTCJIP2SGHCVPX6ZMO66KR4E4QIJT7DIGDW7IMCYBY2W3B53B5K3NPN/b4e32bb4-0296-4ba8-a4c8-9ebd74f07d5e.png"
        let markets = try fixture("markets", as: StellarMarkets.self).rows
        let images: [String: String?] = [
            "markets": markets.first { $0.code == "ECAT" }?.image,
            "holdings": try fixture("holdings", as: StellarHoldings.self).launch.first { $0.symbol == "ECAT" }?.image,
            "holdings.public": try fixture("holdings.public", as: StellarHoldings.self).launch.first { $0.symbol == "ECAT" }?.image,
            "launches": try fixture("launches", as: StellarLaunchBoard.self).launches.first { $0.symbol == "ECAT" }?.image,
            "launchpad-me": try fixture("launchpad-me", as: StellarMyLaunchpad.self).held.first { $0.launch.symbol == "ECAT" }?.launch.image,
            "launch.public": try fixture("launch.public", as: StellarLaunchDetail.self).launch.image,
            "assets": try fixture("assets", as: AssetSearch.self).results.first { $0.kind == "launch" }?.image,
        ]
        for (route, image) in images {
            XCTAssertEqual(image, ecat, route)
            XCTAssertEqual(StellarTokenLogo.picture(classic: nil, image: image, pointSize: 34, mediaBase: base, renderBase: nil),
                           .remote([RemoteImageSource(url: URL(string: ecat)!)]), route)
        }
        // Swap's pickers name a side from Top Tokens' row, so a coin's side wears its image too.
        let swap = StellarSwapModel(defaults: try temporaryDefaults(), pinned: .testnet)
        swap.markets = markets
        XCTAssertEqual(swap.token("CBGQQP6JNUGWZAJVCWUAEEKIY7IR3PUBSKCYIZLE3DHVLLKRPYI33X2V").image, ecat)
        // The registry's assets carry none: their logos ship in the app.
        XCTAssertEqual(markets.filter { $0.kind == "registry" }.map(\.image), [nil, nil])
    }

    /// A Moment's coin wears its Moment's picture, as the Moments feed (/v1/moments/v2, its fixture) gives it: the photo,
    /// or a video's cover frame, never the video itself, which a logo can't draw.
    func testAMomentsCoinWearsItsMomentsPicture() throws {
        let base = URL(string: "https://example.supabase.co/storage/v1/object/public/lite-media/")!
        let feed = try fixture("moments-v2", as: StellarMomentFeedV2.self).moments
        let graduated = try XCTUnwrap(feed.first { $0.coin != nil })
        let photo = try XCTUnwrap(graduated.image)
        XCTAssertEqual(StellarTokenLogo.picture(classic: nil, image: photo, pointSize: 34, mediaBase: base, renderBase: nil),
                       .remote([RemoteImageSource(url: URL(string: photo)!)]))
        let video = try XCTUnwrap(feed.first(where: \.isVideo))
        let poster = try XCTUnwrap(video.image)
        XCTAssertTrue(poster.hasSuffix(".jpg"), poster)
        XCTAssertEqual(StellarTokenLogo.picture(classic: nil, image: poster, pointSize: 34, mediaBase: base, renderBase: nil),
                       .remote([RemoteImageSource(url: URL(string: poster)!)]))
        XCTAssertEqual(StellarTokenLogo.picture(classic: nil, image: video.mediaUrl, pointSize: 34, mediaBase: base, renderBase: nil), .letters)
    }

    // MARK: - It renders

    func testAHostedLaunchImageDecodesThroughTheAppsImagePipelineRenderFirst() async throws {
        let image = upload(hosted)
        guard case .remote(let sources) = StellarTokenLogo.picture(classic: nil, image: image, pointSize: 34, mediaBase: hosted, renderBase: hostedRender) else {
            return XCTFail("a hosted launch image shows letters")
        }
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 96, height: 96), format: Self.oneScale).image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 96, height: 96))
        }.pngData())
        let asked = Asked()
        // The pipeline every logo loads through (`RemoteImageLoader`), with the network's answer stood in: the render's.
        let pipeline = ImagePipeline(policy: .app, directory: nil, fetcher: ImageFetcher { url, _, _, sent, responded in
            await asked.add(url)
            sent()
            responded()
            return png
        })
        let bucket = ImageSizeBucket.bucket(points: 34)
        guard case .image(let decoded) = await pipeline.fetch(sources, bucket: bucket, caps: RemoteMedia.caps(forThumbnail: bucket)) else {
            return XCTFail("the hosted image didn't decode")
        }
        XCTAssertEqual([decoded.width, decoded.height], [96, 96])
        let first = await asked.urls.first?.absoluteString
        XCTAssertEqual(first, sources.first?.url.absoluteString, "Storage's render at the row's size first")
    }

    // MARK: - One monogram

    func testACoinWithNoPictureWearsTheSameMonogramAsALogoAndAsArtwork() throws {
        for symbol in ["QALNCH", "ECAT"] {
            let logo = try pixel(of: StellarTokenLogo.init(symbol: symbol, size: 34), at: CGPoint(x: 9, y: 6))
            let artwork = try pixel(of: StellarArtwork(symbol: symbol, image: nil, pointSize: 34).frame(width: 34, height: 34), at: CGPoint(x: 9, y: 6))
            for channel in 0..<3 { XCTAssertEqual(logo[channel], artwork[channel], accuracy: 0.05, "\(symbol): the logo's \(logo) and the artwork's \(artwork)") }
            // A coin with a picture that can't be shown on this build (Debug pins the local stand-in) falls back the same.
            let unshown = try pixel(of: StellarArtwork(symbol: symbol, image: upload(hosted), pointSize: 34).frame(width: 34, height: 34), at: CGPoint(x: 9, y: 6))
            for channel in 0..<3 { XCTAssertEqual(unshown[channel], artwork[channel], accuracy: 0.05, symbol) }
        }
        // Each coin keeps a colour of its own: QALNCH's isn't ECAT's.
        let qalnch = try pixel(of: StellarTokenLogo.init(symbol: "QALNCH", size: 34), at: CGPoint(x: 9, y: 6))
        let ecat = try pixel(of: StellarTokenLogo.init(symbol: "ECAT", size: 34), at: CGPoint(x: 9, y: 6))
        XCTAssertGreaterThan(zip(qalnch, ecat).map { abs($0 - $1) }.max() ?? 0, 0.1)
    }

    // MARK: - Helpers

    /// /v1/assets as the phone reads it.
    private struct AssetSearch: Decodable {
        let results: [StellarAssetResult]
    }

    /// The API's fixture `name` (backend/tests/fixtures/api, read from this checkout) as `type`.
    private func fixture<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { folder.deleteLastPathComponent() } // StellarLogoTests.swift → Tests → Internal → ios → app → repository
        let url = folder.appendingPathComponent("backend/tests/fixtures/api/\(name).json")
        return try JSONDecoder().decode(T.self, from: try Data(contentsOf: url))
    }

    private func temporaryDefaults() throws -> UserDefaults {
        let suite = "stellar-logo-tests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private static let oneScale: UIGraphicsImageRendererFormat = {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return format
    }()

    /// The red, green, blue and alpha (0 to 1) of `view` drawn at 1× in light mode, at `point`.
    private func pixel(of view: some View, at point: CGPoint) throws -> [Double] {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, .light))
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage)
        var bytes = [UInt8](repeating: 0, count: 4)
        let space = CGColorSpaceCreateDeviceRGB()
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: -point.x, y: point.y + 1 - CGFloat(image.height), width: CGFloat(image.width), height: CGFloat(image.height)))
        }
        return bytes.map { Double($0) / 255 }
    }
}

/// The URLs a stand-in network was asked for, in order.
private actor Asked {
    private(set) var urls: [URL] = []
    func add(_ url: URL) { urls.append(url) }
}
