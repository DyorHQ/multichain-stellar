// Another account's view (docs/DESIGN-stellar-parity.md §8.10, §8.11; owner reports 2026-10-17): a coin and a Moment
// one account makes, with their pictures, are on every other account's Launch board and Moments feed, open on their
// pages there, and can be bought and collected from there. It creates and publishes, so it runs only on the testnet-qa
// deployment (§12.6, Q3, RK7): what it makes never reaches the live deployment's board and feed.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import UIKit
import XCTest

@MainActor
final class StellarSecondAccountTests: XCTestCase {
    /// Against a Lite server on testnet-qa (TEST_RUNNER_LITE_API, a package's local stack started with `--deployment
    /// testnet-qa`, with its indexer's read jobs run meanwhile), in a build that has testnet-qa's pins (STELLAR_QA_PINS),
    /// every call signed only to those contracts; skipped anywhere else, before anything is written. A first account, set
    /// up as the app sets one up, launches a coin with a picture and publishes a Moment with a photo, as Create and
    /// Publish do. A second account then finds the coin on its Launch board and the Moment in its Moments feed, each with
    /// its picture, which the app's image policy loads from the build's media base and which the server serves as an
    /// image; it opens the coin's page and the Moment's page, buys the coin as the ticket does and collects one edition as
    /// Collect does (its USDC bought on Swap's route), and each shows in its holdings and on the Moment's page. It spends
    /// Friendbot's test XLM on accounts it makes itself, and prints each transaction's hash.
    func testASecondAccountSeesAndActsOnTheFirstAccountsCoinAndMomentWithTheirPictures() async throws {
        guard let base = ProcessInfo.processInfo.environment["LITE_API"].flatMap(URL.init(string:)) else { throw XCTSkip("LITE_API not set") }
        let pinned = LiteGate.pins(for: "testnet-qa", debug: true)
        guard pinned != .testnet else { throw XCTSkip("needs testnet-qa's pins: it creates and publishes, never on the live deployment") }
        let deployment = try await LiteAPI(baseURL: base).config(timeout: 20).deployment?.id
        guard deployment == "testnet-qa" else {
            throw XCTSkip("\(base) serves \(deployment ?? "no deployment"): it creates and publishes on testnet-qa only")
        }
        // The local stack's stand-in for the media bucket: what a Debug build pins as LITE_MEDIA_BASE for this server.
        let mediaBase = try XCTUnwrap(URL(string: base.absoluteString + "/v1/local-media/lite-media/"))
        let (creatorSession, creatorStore, creator) = try await liveAccount(base: base, pinned: pinned)
        let (collectorSession, collectorStore, collector) = try await liveAccount(base: base, pinned: pinned)
        defer { withExtendedLifetime((creatorSession, collectorSession)) {} }
        print("WP-56 creator \(creator), second account \(collector)")
        let picture = try XCTUnwrap(Self.jpeg(), "a test picture")

        // The first account's coin, as Create makes it: its picture uploaded, its metadata written, launched on XLM.
        let launches = LaunchV2Store(store: creatorStore)
        let symbol = "WQA\(Int.random(in: 1_000...9_999))"
        let form = LaunchV2Form(name: "WP56 QA second account", symbol: symbol, quote: "XLM", creatorFeeBps: 100, holderSharing: false)
        let preview = try await launches.preview(form)
        let created = try await creatorStore.run(try await launches.createPlan(form, terms: preview.terms, image: picture), reason: "Launch")
        let token = try XCTUnwrap(StellarCreateLaunchView.launchedToken(created), "the new coin's contract")
        print("WP-56 launched \(symbol) \(token) in \(created.map(\.hash))")

        // The first account's Moment, as Publish makes it: its photo uploaded, 1 USDC an edition, open an hour.
        let creatorMoments = MomentsV2Store(store: creatorStore)
        let media = try await creatorMoments.upload(.photo(picture))
        let title = "WP56 QA second account"
        let momentForm = StellarMomentFormV2(name: title, symbol: "WQM\(Int.random(in: 1_000...9_999))", place: "Accra",
                                             takenOn: StellarMomentFormV2.takenAt(Date()), price: 10_000_000, allocationBps: 1_000, windowSecs: 3_600)
        let published = try await creatorStore.run(try await creatorMoments.publishPlan(momentForm, media: media, title: title), reason: "Publish")
        let nft = try XCTUnwrap(MomentsV2Store.publishedNFT(published), "the new Moment's NFT")
        print("WP-56 published \(nft) in \(published.map(\.hash))")

        // The second account's Launch board: the coin, newest first, with its picture.
        let coin = try await eventually("\(symbol) on the second account's board") { () -> StellarLaunch? in
            let board = try await collectorStore.launchBoard(section: "explore", sort: StellarLaunchMath.Sort.newest.rawValue)
            return board.launches.first { $0.token == token }
        }
        XCTAssertEqual(coin.creator, creator)
        XCTAssertEqual(coin.symbol, symbol)
        try await assertPicture(coin.image, mediaBase: mediaBase, "the coin's picture on the board")

        // The second account's Moments feed: the Moment, with its photo.
        let collectorMoments = MomentsV2Store(store: collectorStore)
        let row = try await eventually("the Moment in the second account's feed") { () -> StellarMomentRowV2? in
            StellarMomentBoard.visible(try await collectorMoments.feed(filter: "all").moments).first { $0.nft == nft }
        }
        XCTAssertEqual(row.creator, creator)
        XCTAssertEqual(row.title, title)
        try await assertPicture(row.posterUrl ?? row.mediaUrl, mediaBase: mediaBase, "the Moment's photo in the feed")

        // The coin's page, and a buy from it, as the ticket and its review do.
        let page = try await collectorStore.launchDetail(token, candles: nil)
        XCTAssertEqual(page.launch.creator, creator)
        try await assertPicture(page.launch.image, mediaBase: mediaBase, "the coin's picture on its page")
        let trades = LaunchV2Store(store: collectorStore)
        let read = try await trades.state(token)
        let state = try XCTUnwrap(read, "a v2 launch")
        XCTAssertEqual([state.status.actions.buy, state.status.actions.sell], [true, true])
        let quote = try await trades.quote(token: token, side: .buy, amount: 20_000_000)
        let buy = try await collectorStore.run(try await trades.tradePlan(quote, token: token, symbol: symbol, asset: state.quote), reason: "Buy")
        XCTAssertEqual(buy.last?.status, "success")
        print("WP-56 second account bought \(symbol): \(buy.map(\.hash))")
        let after = try await trades.state(token)
        let bought = try XCTUnwrap(after?.you?.balance.flatMap { Int64($0) })
        XCTAssertGreaterThanOrEqual(bought, quote.minOut, "at least the minimum bought, read live")

        // The Moment's page, and a collect from it: USDC first, on Swap's best route, as Swap buys it.
        let detail = try await collectorMoments.detail(nft)
        XCTAssertEqual(detail.moment.creator, creator)
        XCTAssertEqual(detail.you?.editions ?? [], [])
        let usdcQuote = try await collectorStore.swapQuote(sell: "XLM", buy: "USDC", amount: 150_000_000, slippageBps: 300)
        let route = try XCTUnwrap(StellarSwapModel.routes(usdcQuote, listed: pinned.allContracts).first)
        let swapped = try await collectorStore.run(try await collectorStore.swapPlan(usdcQuote, venue: route.venue), reason: "Confirm Swap")
        XCTAssertEqual(swapped.last?.status, "success")
        let price = try XCTUnwrap(Int64(row.price))
        let collect = try await collectorMoments.collectPlan(nft: nft, quantity: 1, price: price, name: title, title: "Collect")
        let collected = try await collectorStore.run(collect, reason: "Collect")
        XCTAssertEqual(collected.last?.status, "success")
        XCTAssertEqual(MomentsV2Store.collectedEditions(collected)?.count, 1)
        print("WP-56 second account collected \(nft): \(collected.map(\.hash))")

        // What the second account holds now: the coin, and the Moment's edition on its page.
        let held = try await eventually("the coin in the second account's holdings") { () -> StellarHoldings.LaunchHolding? in
            await collectorStore.refreshHoldings()
            return collectorStore.holdings?.launch.first { $0.token == token }
        }
        XCTAssertEqual(held.symbol, symbol)
        let mine = try await eventually("the edition on the Moment's page") { () -> [Int]? in
            let editions = try await collectorMoments.detail(nft).you?.editions ?? []
            return editions.isEmpty ? nil : editions
        }
        XCTAssertEqual(mine.count, 1)
    }

    // MARK: - Helpers

    /// `read`'s first answer that isn't nil, asked every 5 s for up to 4 minutes: what the indexer must see first.
    private func eventually<T>(_ what: String, _ read: () async throws -> T?) async throws -> T {
        var lastError: Error?
        for _ in 0..<48 {
            do {
                if let value = try await read() { return value }
            } catch {
                lastError = error
            }
            try await Task.sleep(for: .seconds(5))
        }
        throw NotFound(description: "never found: \(what)\(lastError.map { " (\($0))" } ?? "")")
    }

    private struct NotFound: Error, CustomStringConvertible {
        let description: String
    }

    /// A picture the app shows: an upload under this server's media base, which the app's image policy gives a source
    /// for, and which the server serves as an image.
    private func assertPicture(_ uri: String?, mediaBase: URL, _ what: String) async throws {
        let uri = try XCTUnwrap(uri, "\(what): none")
        let sources = StellarImages.sources(uri, pointSize: 160, mediaBase: mediaBase, renderBase: nil)
        XCTAssertEqual(sources.map(\.url.absoluteString), [uri], what)
        let (data, response) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: uri)))
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200, what)
        XCTAssertEqual(http.value(forHTTPHeaderField: "content-type"), "image/jpeg", what)
        XCTAssertNotNil(UIImage(data: data), "\(what): an image")
    }

    /// A 64-point square JPEG.
    private static func jpeg() -> Data? {
        UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.systemPurple.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
    }

    /// A fresh account on the Lite server at `base`, set up as the app sets one up: a silent sign-in, the account (Friendbot
    /// on testnet) and Enable USDC, then its figures read, its calls signed only to `pinned`'s contracts. Removed from
    /// this iPhone when the test ends.
    private func liveAccount(base: URL, pinned: PinnedContracts) async throws -> (LiteSession, LiteStore, String) {
        let seed = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let address = try StellarSigner(seed: seed).address
        let notes = [LiteSession.activatedKey(address), LiteSession.signedOutKey(address)]
        addTeardownBlock {
            StellarKeychain.erase(account: address)
            for note in notes { UserDefaults.standard.removeObject(forKey: note) }
        }
        let keys = GatedSeedKeyProvider(address: address, methodLabel: "Imported wallet", network: pinned.network.name, appLockApplies: { false },
                                        seed: { seed }, ownerCheck: StellarOwnerCheck(canAuthenticate: { true }, authenticate: { _ in true }))
        let session = LiteSession(env: LiteEnvironment(apiURL: base, pinned: pinned, buildNumber: 1_000_000), stellarAddress: address, monad: nil,
                                  keys: keys)
        await session.run()
        XCTAssertEqual(session.state, .waiting(.setUp))
        await session.setUp(invite: nil)
        XCTAssertEqual(session.state, .ready, "steps: \(session.steps)")
        let store = try XCTUnwrap(session.store)
        async let account: Void = store.refreshAccount()
        async let fees: Void = store.refreshFees()
        _ = await (account, fees)
        return (session, store, address)
    }
}
