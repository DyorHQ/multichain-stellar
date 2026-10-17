// A DyorHQ coin's picture on Stellar (docs/DESIGN-stellar-parity.md §3.5, §3.8): what a logo and a coin's artwork show
// for a launch's image on the hosted media base, for media a local stack served (QALNCH's), and for the assets whose
// logos ship in the app; that a hosted image decodes through the app's image pipeline, Storage's render first; and that
// a coin with no picture wears the same monogram, in the same colour, as a round logo and as artwork.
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
