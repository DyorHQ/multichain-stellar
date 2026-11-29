// The Stellar section's shell (docs/DESIGN-stellar-parity.md §3.5, §3.6, §3.7, §8.13, §8.15): its tabs, the side menu's
// rows on Stellar, where each row and each Stellar reference leads, and the notifications its settled actions post.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import SwiftUI
import XCTest

@MainActor
final class StellarRoutingTests: XCTestCase {
    /// A coin's contract (C…), as a launch's reference names it.
    private let token = StrKey.contractID([UInt8](repeating: 7, count: 32))
    private let owner = Address(data: Data(repeating: 1, count: 20))!

    /// A router whose account shows its Stellar screens, unless `available` is false (nobody signed in, or the
    /// account's onboarding still on screen).
    private func makeRouter(available: Bool = true) -> Router {
        let router = Router()
        router.stellarAvailable = available
        return router
    }

    /// Waits up to `seconds` for `condition`, looking every 50 ms.
    private func waitUntil(_ what: String, seconds: Double = 5, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < end else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    // MARK: - Tabs and menu

    /// Exactly Home, Swap, Earn and Launch, each named by a key every language has; Swap and Earn are tabs of their own,
    /// with no switch between them, and Disperse isn't a tab.
    func testTheTabsAreHomeSwapEarnLaunch() throws {
        XCTAssertEqual(StellarTab.allCases, [.home, .swap, .earn, .launch])
        XCTAssertEqual(StellarTab.allCases.map(\.title), [tr("Home"), TradeMode.swap.label, MenuItem.earnTitle, tr("Launch")])
        XCTAssertEqual(StellarTab.allCases.map(\.symbol), ["house", "arrow.left.arrow.right", "leaf", "flame"])
        XCTAssertEqual(Router().stellarTab, .home)
        var lite = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { lite.deleteLastPathComponent() }
        let root = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Core/StellarRootView.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("ForEach(StellarTab.allCases) { tab in"))
        XCTAssertTrue(root.contains("case .swap: resting { StellarSwapView() }"))
        XCTAssertTrue(root.contains("case .earn: resting { StellarEarnView() }"))
        XCTAssertFalse(root.contains("StellarDisperseView"), "Disperse isn't a tab")
        for file in ["Trade/StellarSwapView.swift", "Trade/StellarEarnView.swift"] {
            let text = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/\(file)"), encoding: .utf8)
            XCTAssertFalse(text.contains("TradeModeSwitcher"), "\(file): no Swap | Earn switch")
        }
        let swap = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Trade/StellarSwapView.swift"), encoding: .utf8)
        XCTAssertTrue(swap.contains(".navigationTitle(TradeMode.swap.label)"), "Swap is titled Swap")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lite.appending(path: "DyorHQ/Lite/Trade/StellarTradeView.swift").path))
    }

    func testTheMenuIsStellarsSections() {
        XCTAssertEqual(MenuItem.stellarItems, [.home, .spot, .earn, .launch, .disperse, .portfolio, .help],
                       "no Moments, Perps or News: the app is Stellar's only")
    }

    func testEachRowsStellarTab() {
        let tabs: [MenuItem: StellarTab?] = [.home: .home, .spot: .swap, .earn: .earn, .launch: .launch, .disperse: nil,
                                             .moments: nil, .perps: nil, .news: nil, .portfolio: nil, .help: nil]
        for item in MenuItem.allCases { XCTAssertEqual(item.stellarTab, tabs[item] ?? nil, "\(item)") }
    }

    func testTheRowsLines() {
        XCTAssertEqual(MenuItem.home.stellarSubtitle, "Balances and markets")
        XCTAssertEqual(MenuItem.spot.stellarSubtitle, "Swap across Stellar's venues")
        XCTAssertEqual(MenuItem.earn.stellarSubtitle, "Lend XLM and USDC on Blend")
        XCTAssertEqual(MenuItem.launch.stellarSubtitle, "Launch and trade coins on Stellar")
        XCTAssertEqual(MenuItem.disperse.stellarSubtitle, "Pay many addresses at once")
        XCTAssertEqual(MenuItem.portfolio.stellarSubtitle, "Volume, fees and P&L on Stellar")
        XCTAssertEqual(MenuItem.help.stellarSubtitle, MenuItem.help.subtitle, "Get Help is the app's")
        XCTAssertEqual(MenuItem.disperse.title, StellarDisperseText.title)
    }

    // MARK: - References

    func testEveryDestinationReadsBackFromItsReference() {
        let destinations: [StellarDestination] = [
            .home, .portfolio,
            .swap(StellarSwapRequest()), .swap(StellarSwapRequest(sell: "XLM", buy: "USDC")),
            .swap(StellarSwapRequest(sell: nil, buy: token)), .swap(StellarSwapRequest(sell: "USDC", buy: nil)),
            .earn(market: nil), .earn(market: "\(token)XLM"),
            .launch(token: nil), .launch(token: token),
            .disperse,
        ]
        for destination in destinations {
            XCTAssertTrue(destination.reference.hasPrefix("stellar:"), destination.reference)
            XCTAssertEqual(StellarDestination(reference: destination.reference), destination, destination.reference)
        }
        XCTAssertEqual(StellarDestination.home.reference, "stellar:home")
        XCTAssertEqual(StellarDestination.swap(StellarSwapRequest(sell: "XLM", buy: "USDC")).reference, "stellar:swap/XLM,USDC")
        XCTAssertEqual(StellarDestination.launch(token: token).reference, "stellar:launch/\(token)")
        XCTAssertEqual(StellarDestination.disperse.reference, "stellar:disperse")
        XCTAssertEqual(StellarDestination(reference: "stellar:swap/USDC,XLM"), .swap(StellarSwapRequest(sell: "USDC", buy: "XLM")))
    }

    /// The references the store gives settled plans (`LiteStore`) are destinations.
    func testTheStoresReferencesAreDestinations() {
        XCTAssertEqual(StellarDestination(reference: "stellar:swap"), .swap(StellarSwapRequest()))
        XCTAssertEqual(StellarDestination(reference: "stellar:earn/\(token)XLM"), .earn(market: "\(token)XLM"))
        XCTAssertEqual(StellarDestination(reference: "stellar:launch"), .launch(token: nil))
        XCTAssertEqual(StellarDestination(reference: "stellar:disperse"), .disperse)
    }

    func testMonadReferencesAreRefused() {
        let monad = ["perp:16", "16", "42", "0x\(String(repeating: "ab", count: 20))/7", "https://dyorhq.fun/moments/sunset", "dyorhq://moments/7",
                     "", "stellar", "Stellar:home", "STELLAR:home", " stellar:home"]
        for reference in monad {
            XCTAssertNil(StellarDestination(reference: reference), reference)
            let router = makeRouter()
            router.stellarTab = .launch
            XCTAssertFalse(router.openStellar(reference: reference), reference)
            XCTAssertEqual(router.stellarTab, .launch, reference)
        }
        XCTAssertFalse(makeRouter().openStellar(reference: nil))
    }

    func testMalformedStellarReferencesAreNotDestinations() {
        let malformed = ["stellar:", "stellar:home/1", "stellar:portfolio/2", "stellar:swap/", "stellar:swap/,", "stellar:swap/XLM",
                         "stellar:swap/XLM,USDC,EURC", "stellar:launch/0xabc", "stellar:launch/G\(String(repeating: "A", count: 55))",
                         "stellar:disperse/1", "stellar:bridge/a/b", "stellar:bridge/a b",
                         "stellar:earn/\(String(repeating: "x", count: 129))", "stellar:trade",
                         // Moments left Stellar: what named one names nothing now.
                         "stellar:moment", "stellar:moment/42", "stellar:moments/7", "stellar:coin", "stellar:coin/\(token)"]
        for reference in malformed { XCTAssertNil(StellarDestination(reference: reference), reference) }
    }

    // MARK: - Opening a destination

    func testAStellarNotificationOpensItsScreen() {
        let router = makeRouter()
        router.stellarTab = .launch
        router.presented = .notifications
        router.open(route: .home, reference: "stellar:swap/XLM,USDC")
        XCTAssertNil(router.presented)
        XCTAssertEqual(router.stellarTab, .swap)
        XCTAssertEqual(router.pendingStellar, .swap(StellarSwapRequest(sell: "XLM", buy: "USDC")))
    }

    /// A notification an earlier build filed for a Monad screen opens its Stellar counterpart: no Monad screen is
    /// reachable (docs/DESIGN-stellar-native.md §2.6).
    func testAMonadNotificationOpensItsStellarCounterpart() {
        let cases: [(NotificationRoute, String?, StellarTab, StellarDestination?, PresentedScreen?)] = [
            (.home, nil, .home, nil, nil),
            (.trade, nil, .swap, .swap(StellarSwapRequest()), nil),
            (.perps, "perp:16", .home, nil, nil),
            (.launch, "0x\(String(repeating: "ab", count: 20))", .launch, nil, nil),
            (.moments, "42", .home, nil, nil),
            (.portfolio, nil, .earn, nil, .portfolio),
        ]
        for (route, reference, tab, pending, presented) in cases {
            let router = makeRouter()
            router.stellarTab = .earn
            router.presented = .notifications
            router.open(route: route, reference: reference)
            XCTAssertEqual(router.stellarTab, tab, "\(route)")
            XCTAssertEqual(router.pendingStellar, pending, "\(route)")
            XCTAssertEqual(router.presented, presented, "\(route)")
            XCTAssertNil(router.pendingPerpMarket, "\(route)")
        }
        let router = makeRouter()
        router.stellarTab = .launch
        router.open(route: .none, reference: "stellar:home")
        XCTAssertEqual(router.stellarTab, .launch, "a notification that names no screen opens nothing")
    }

    /// Disperse, from Home's button, the side menu, a settled dispersal's notification or onboarding: a full-screen
    /// window over the tab on screen, in place of whatever was presented, with nothing pending (the shell keeps its list).
    func testDisperseOpensFullScreenOverTheTabs() throws {
        let router = makeRouter()
        router.stellarTab = .launch
        router.presented = .portfolio
        router.pendingStellar = .launch(token: token)
        router.openStellar(.disperse)
        XCTAssertEqual(router.presented, .disperse)
        XCTAssertEqual(router.stellarTab, .launch, "over the tab on screen")
        XCTAssertNil(router.pendingStellar)
        router.presented = nil
        XCTAssertTrue(router.openStellar(reference: "stellar:disperse"))
        XCTAssertEqual(router.presented, .disperse)
        router.presented = nil
        router.open(MenuItem.disperse)
        XCTAssertEqual(router.presented, .disperse, "the side menu's row")
        XCTAssertTrue(SideMenuView.presentsScreen(.disperse), "after the menu's cover has closed")
        // The shell presents it, with its Close; Home's button opens it.
        var lite = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { lite.deleteLastPathComponent() }
        let shell = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Shell/StellarAppRoot.swift"), encoding: .utf8)
        XCTAssertTrue(shell.contains("case .disperse: StellarDisperseCover(session: lite, model: disperseLists.model(for: lite.address ?? \"\"))"))
        let home = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Home/StellarHomeView.swift"), encoding: .utf8)
        XCTAssertTrue(home.contains("router.openStellar(.disperse)"))
    }

    /// Disperse rests as Swap, Earn and Launch do until the account's figures are in: opened while the session is paused
    /// or still opening, it says why, with Try again, or a spinner, never "Reading your wallet…" for ever; with a Close.
    func testDisperseRestsUntilTheSessionIsReady() throws {
        let address = try StellarSigner(seed: (0..<32).map { _ in UInt8.random(in: 0...255) }).address
        let opening = LiteSession(env: LiteEnvironment(apiURL: try XCTUnwrap(URL(string: "http://127.0.0.1:9")), pinned: .testnet, buildNumber: 1_000_000),
                                  stellarAddress: address, keys: nil)
        XCTAssertNotEqual(opening.home, .ready)
        XCTAssertFalse(opening.figuresReady, "not run yet: no figures")
        var lite = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { lite.deleteLastPathComponent() }
        let shell = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Shell/StellarAppRoot.swift"), encoding: .utf8)
        let cover = try XCTUnwrap(shell.components(separatedBy: "struct StellarDisperseCover: View {").dropFirst().first?
            .components(separatedBy: "\n}\n").first)
        XCTAssertTrue(cover.contains("if session.figuresReady {\n            StellarDisperseView(model: model, closes: true)\n        } else {"))
        XCTAssertTrue(cover.contains("StellarRestingTab(session: session)"))
        XCTAssertTrue(cover.contains("dismiss()"), "a Close while it rests")
        let root = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Core/StellarRootView.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("var figuresReady: Bool { home == .ready && store != nil }"), "the tabs' own gate")
        XCTAssertTrue(root.contains("if session.figuresReady {\n            content()"))
    }

    /// Disperse's list stays while its window closes and opens again, and is never another account's: an account switch
    /// gets a list of its own, and a sign-out takes the shell, and the lists, away.
    func testDispersesListOutlivesItsWindowButNotItsAccount() {
        let lists = StellarDisperseLists()
        let first = lists.model(for: "GA")
        XCTAssertNil(first.add(address: StrKey.accountID([UInt8](repeating: 1, count: 32)), amount: "1"))
        XCTAssertTrue(lists.model(for: "GA") === first, "the window opened again: the same list")
        XCTAssertEqual(lists.model(for: "GA").list.count, 1)
        let other = lists.model(for: "GB")
        XCTAssertFalse(other === first)
        XCTAssertEqual(other.list.count, 0, "another account never sees the list")
        XCTAssertEqual(lists.model(for: "GA").list.count, 0, "back to the first account: a new list, not the old one")
    }

    /// A notification an earlier build posted for a Stellar Moment or its coin names no destination now: it opens
    /// Stellar Home, with nothing pending.
    func testAMomentsNotificationFromAnEarlierBuildOpensStellarHome() {
        for reference in ["stellar:moment/3", "stellar:coin/\(token)"] {
            let router = makeRouter()
            router.stellarTab = .launch
            XCTAssertTrue(router.openStellar(reference: reference), reference)
            XCTAssertEqual(router.stellarTab, .home, reference)
            XCTAssertNil(router.pendingStellar, reference)
        }
    }

    /// Nobody signed in, or the account's onboarding still on screen: the app stays where it is and says why.
    func testAStellarReferenceWithoutStellarStaysAndSaysWhy() {
        for route in [NotificationRoute.home, .trade] {
            let router = makeRouter(available: false)
            router.stellarTab = .launch
            router.open(route: route, reference: route == .home ? "stellar:launch/\(token)" : nil)
            XCTAssertEqual(router.stellarTab, .launch, "\(route)")
            XCTAssertNil(router.pendingStellar, "\(route)")
            XCTAssertEqual(router.linkNotice, "Stellar isn't available for this account.", "\(route)")
        }
    }

    /// The root's wiring: a Stellar destination opens once the account's Stellar screens are on, and not after.
    func testTheRouterFollowsTheSessionTheRootKeeps() {
        let address = StrKey.accountID([UInt8](repeating: 9, count: 32))
        let router = Router()
        XCTAssertFalse(router.stellarAvailable)
        router.keepStellar(LiteSession(env: LiteGate.environment, stellarAddress: address, keys: nil))
        XCTAssertTrue(router.stellarAvailable)
        router.keepStellar(nil)
        XCTAssertFalse(router.stellarAvailable)
    }

    func testAReferenceThisBuildCantReadOpensStellarHome() {
        let router = makeRouter()
        router.stellarTab = .launch
        XCTAssertTrue(router.openStellar(reference: "stellar:vaults/9"))
        XCTAssertEqual(router.stellarTab, .home)
    }

    /// Stellar has no Bridge for now: no destination is the bridge, and a bridge's notification posted before (its
    /// reference "stellar:bridge[/<id>]", `LiteStore`) opens Stellar Home, with nothing pending over it.
    func testThereIsNoBridgeAndABridgesNotificationOpensStellarHome() throws {
        let references = ["stellar:bridge", "stellar:bridge/6f1c2a4e-0b7d-4c55-9a51-2d1e0f3b8c90", "stellar:bridge/abc-123"]
        for reference in references {
            XCTAssertNil(StellarDestination(reference: reference), reference)
            let router = makeRouter()
            router.stellarTab = .launch
            router.pendingStellar = .launch(token: token)
            router.presented = .notifications
            router.open(route: .home, reference: reference)
            XCTAssertEqual(router.stellarTab, .home, reference)
            XCTAssertNil(router.pendingStellar, reference)
            XCTAssertNil(router.presented, reference)
        }
        var routing = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { routing.deleteLastPathComponent() } // StellarRoutingTests.swift → Tests → Internal → ios
        let text = try String(contentsOf: routing.appending(path: "DyorHQ/Lite/Core/StellarRouting.swift"), encoding: .utf8)
        XCTAssertFalse(text.contains("case bridge"), "no Stellar destination is the bridge")
        XCTAssertFalse(text.contains("case \"bridge\""), "no Stellar reference reads as the bridge")
    }

    /// Nothing on Stellar opens a bridge or signs on Monad: no Stellar source presents one or hands the session a Monad
    /// wallet, and the Stellar bridge screen is gone.
    func testNoStellarSourceOpensABridgeOrSignsOnMonad() throws {
        var lite = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { lite.deleteLastPathComponent() } // StellarRoutingTests.swift → Tests → Internal → ios
        lite.append(path: "DyorHQ/Lite")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: lite, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 20)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for gone in ["StellarBridgeView", "LiteLegacyScreens.bridge", "MonadBridgeAdapter", "LiteMonadBridge", "bridgeIn(", "bridgeOutPlan(", "claimOnMonad("] {
                XCTAssertFalse(text.contains(gone), "\(file.lastPathComponent): \(gone)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: lite.appending(path: "Bridge").path), "the Stellar bridge screen is gone")
        let sessions = try String(contentsOf: lite.appending(path: "Account/StellarAccounts.swift"), encoding: .utf8)
        XCTAssertFalse(sessions.contains("monad:"), "the Stellar session has no Monad wallet: the Stellar USDC bridge is removed")
    }

    func testEachDestinationsTabAndPending() {
        let cases: [(StellarDestination, StellarTab, StellarDestination?)] = [
            (.home, .home, nil),
            (.swap(StellarSwapRequest()), .swap, .swap(StellarSwapRequest())),
            (.earn(market: nil), .earn, nil),
            (.earn(market: "m1"), .earn, .earn(market: "m1")),
            (.launch(token: nil), .launch, nil),
            (.launch(token: token), .launch, .launch(token: token)),
        ]
        for (destination, tab, pending) in cases {
            let router = makeRouter()
            router.pendingStellar = .launch(token: "C99")
            router.menuOpen = true
            router.presented = .profile
            router.openStellar(destination)
            XCTAssertEqual(router.stellarTab, tab, "\(destination)")
            XCTAssertEqual(router.pendingStellar, pending, "\(destination)")
            XCTAssertFalse(router.menuOpen, "\(destination)")
            XCTAssertNil(router.presented, "\(destination)")
        }
        let router = makeRouter()
        router.stellarTab = .launch
        router.openStellar(.portfolio)
        XCTAssertEqual(router.presented, .portfolio)
        XCTAssertEqual(router.stellarTab, .launch, "Portfolio opens over the tab")
    }

    /// Another account, or nobody: the last account's cover, menu, tab and waiting screen go (Profile, from which it signed
    /// out, never opens over the next account).
    func testAnAccountChangeLeavesNothingOpen() {
        let router = makeRouter()
        router.presented = .profile
        router.menuOpen = true
        router.stellarTab = .swap
        router.pendingStellar = .launch(token: token)
        router.resetStellar()
        XCTAssertNil(router.presented)
        XCTAssertFalse(router.menuOpen)
        XCTAssertEqual(router.stellarTab, .home)
        XCTAssertNil(router.pendingStellar)
    }

    /// Every way into a swap goes through `openStellarSwap`, which opens the Swap tab with the pair. The screens that
    /// offer a swap all call it: Home's add-funds card, a token page, a graduated coin's Buy and Sell, a Portfolio row,
    /// Recent Activity's Start Trading, the shell's `StellarActions`, and onboarding's first task.
    func testEverySwapEntryOpensTheSwapTab() throws {
        let router = makeRouter()
        router.presented = .disperse
        router.openStellarSwap(sell: "USDC", buy: "XLM")
        XCTAssertEqual(router.stellarTab, .swap)
        XCTAssertNil(router.presented)
        XCTAssertEqual(router.pendingStellar, .swap(StellarSwapRequest(sell: "USDC", buy: "XLM")))
        var lite = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { lite.deleteLastPathComponent() }
        let entries = ["Home/StellarHomeView.swift", "Home/StellarTokenDetailView.swift", "Launch/StellarLaunchDetailView.swift",
                       "Portfolio/StellarPortfolioView.swift", "Profile/StellarRecentActivityView.swift", "Shell/StellarAppRoot.swift"]
        for entry in entries {
            let text = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/\(entry)"), encoding: .utf8)
            XCTAssertTrue(text.contains("openStellarSwap("), "\(entry) opens Swap through openStellarSwap")
        }
    }

    // MARK: - The side menu on Stellar

    func testEveryMenuRow() {
        for item in MenuItem.stellarItems + [.news] {
            let router = makeRouter()
            router.menuOpen = true
            router.open(item)
            XCTAssertFalse(router.menuOpen, "\(item)")
            switch item {
            case .home:
                XCTAssertEqual(router.stellarTab, .home)
            case .spot:
                XCTAssertEqual(router.stellarTab, .swap, "Spot opens the Swap tab")
                XCTAssertEqual(router.pendingStellar, .swap(StellarSwapRequest()))
            case .earn:
                XCTAssertEqual(router.stellarTab, .earn)
            case .launch:
                XCTAssertEqual(router.stellarTab, .launch)
            case .disperse:
                XCTAssertEqual(router.presented, .disperse, "Disperse opens over the tabs")
            case .portfolio:
                XCTAssertEqual(router.presented, .portfolio, "Stellar's Portfolio")
            case .news:
                XCTAssertEqual(router.presented, .news)
            case .help:
                XCTAssertEqual(router.presented, .help)
            case .perps, .moments:
                XCTFail("\(item) isn't listed")
            }
        }
    }

    /// Rows the menu doesn't list (Monad's) open Stellar Home, never a Monad tab.
    func testAnUnlistedRowOpensStellarHome() {
        for item in [MenuItem.perps, .moments] {
            let router = makeRouter()
            router.stellarTab = .launch
            router.open(item)
            XCTAssertEqual(router.stellarTab, .home, "\(item)")
        }
    }

    func testOpenOnStellarHandlesStellarsRowsOnly() {
        for item in MenuItem.allCases {
            let handled = makeRouter().openOnStellar(item)
            XCTAssertEqual(handled, ![.news, .help].contains(item), "\(item)")
        }
    }

    func testTheNowBadgeFollowsTheTabAndDispersesWindow() {
        let router = makeRouter()
        router.stellarTab = .swap
        XCTAssertEqual(MenuItem.stellarItems.filter(router.isCurrentOnStellar), [.spot])
        router.stellarTab = .earn
        XCTAssertEqual(MenuItem.stellarItems.filter(router.isCurrentOnStellar), [.earn])
        router.presented = .disperse
        XCTAssertEqual(MenuItem.stellarItems.filter(router.isCurrentOnStellar), [.disperse], "Disperse while its window is up")
        router.presented = nil
        router.stellarTab = .launch
        XCTAssertEqual(MenuItem.stellarItems.filter(router.isCurrentOnStellar), [.launch])
        router.stellarTab = .home
        XCTAssertEqual(MenuItem.stellarItems.filter(router.isCurrentOnStellar), [.home])
    }

    // MARK: - Notifications

    private func settled(_ planId: String = "p1", kind: String, section: LiteSection, title: String = "Swap complete",
                         body: String = "Swapped 10 XLM → 1.2 USDC", reference: String? = "stellar:swap") -> LiteSettledAction {
        LiteSettledAction(planId: planId, kind: kind, title: title, body: body, section: section, reference: reference, hashes: ["h"],
                          at: Date())
    }

    private func recorder(testnet: Bool = true) -> (StellarActivityRecorder, () -> [StellarActivityRecorder.Post], UserDefaults) {
        let suite = "StellarRoutingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        var posts: [StellarActivityRecorder.Post] = []
        let recorder = StellarActivityRecorder(owner: owner, isTestnet: testnet, defaults: defaults) { posts.append($0) }
        return (recorder, { posts }, defaults)
    }

    func testASettledSwapPostsOnceToTheAccountsCenter() {
        let (recorder, posts, defaults) = recorder()
        let account = StrKey.accountID([UInt8](repeating: 4, count: 32))
        recorder.record(settled(kind: "swap", section: .spot), account: account)
        recorder.record(settled(kind: "swap", section: .spot), account: account)
        XCTAssertEqual(posts(), [StellarActivityRecorder.Post(kind: .swap, title: "Swap complete", body: "Swapped 10 XLM → 1.2 USDC · Stellar testnet",
                                                              route: .home, reference: "stellar:swap", owner: owner)])
        XCTAssertEqual(defaults.stringArray(forKey: "lite.notified.\(account)"), ["plan.p1"], "erased with the account (forget)")
        // A recorder made at the next launch remembers it.
        var again: [StellarActivityRecorder.Post] = []
        StellarActivityRecorder(owner: owner, isTestnet: true, defaults: defaults) { again.append($0) }
            .record(settled(kind: "swap", section: .spot), account: account)
        XCTAssertEqual(again, [])
    }

    func testEachActionsKind() {
        XCTAssertEqual(StellarActivityRecorder.kind(of: settled(kind: "swap", section: .spot)), .swap)
        XCTAssertEqual(StellarActivityRecorder.kind(of: settled(kind: "swap", section: .launch)), .swap, "a swap of a coin is a swap")
        XCTAssertEqual(StellarActivityRecorder.kind(of: settled(kind: "bridge_out", section: .bridge)), .swap)
        for (kind, section) in [("payment", LiteSection.spot), ("disperse", .spot), ("earn_deposit", .earn), ("earn_withdraw", .earn), ("launch_buy", .launch),
                                ("launch_sell", .launch), ("launch_create", .launch), ("launch_graduate", .launch), ("launch_claim", .launch)] {
            XCTAssertEqual(StellarActivityRecorder.kind(of: settled(kind: kind, section: section)), .transaction, kind)
        }
        for kind in ["trust", "restore", "faucet", "activate"] {
            XCTAssertNil(StellarActivityRecorder.kind(of: settled(kind: kind, section: .account)), "\(kind): Activity only")
        }
    }

    func testEnablingAnAssetPostsNothing() {
        let (recorder, posts, _) = recorder()
        recorder.record(settled(kind: "trust", section: .account, title: "Enabled USDC", body: ""), account: "G1")
        XCTAssertEqual(posts(), [])
    }

    func testTheBodyNamesTheNetwork() {
        let (testnet, _, _) = recorder(testnet: true)
        XCTAssertEqual(testnet.withNetwork("Swapped 10 XLM → 1.2 USDC"), "Swapped 10 XLM → 1.2 USDC · Stellar testnet")
        XCTAssertEqual(testnet.withNetwork(""), "Stellar testnet")
        let (mainnet, _, _) = recorder(testnet: false)
        XCTAssertEqual(mainnet.withNetwork("Sent"), "Sent · Stellar")
    }

    func testAPostWithoutAReferenceOpensStellarHome() {
        let (recorder, posts, _) = recorder()
        XCTAssertTrue(recorder.notify(id: "bridge.t1", kind: .swap, title: "Bridge complete", body: "", reference: nil, account: "G1"))
        XCTAssertFalse(recorder.notify(id: "bridge.t1", kind: .swap, title: "Bridge complete", body: "", reference: nil, account: "G1"))
        XCTAssertEqual(posts().map(\.reference), ["stellar:home"])
        XCTAssertEqual(posts().map(\.route), [.home])
    }

    func testAnAccountWithNoStellarAddressYetStillPostsOnce() {
        let (recorder, posts, _) = recorder()
        recorder.record(settled(kind: "launch_buy", section: .launch, reference: "stellar:launch/\(token)"), account: nil)
        recorder.record(settled(kind: "launch_buy", section: .launch, reference: "stellar:launch/\(token)"), account: nil)
        XCTAssertEqual(posts().count, 1)
        XCTAssertEqual(posts().first?.reference, "stellar:launch/\(token)")
    }

    func testTheRecorderRemembersALimitedNumberOfIds() {
        let (recorder, posts, defaults) = recorder()
        for i in 0..<(StellarActivityRecorder.remembered + 5) {
            recorder.notify(id: "plan.\(i)", kind: .transaction, title: "Sent", body: "1 XLM", reference: nil, account: "G1")
        }
        XCTAssertEqual(posts().count, StellarActivityRecorder.remembered + 5)
        let kept = defaults.stringArray(forKey: StellarActivityRecorder.key("G1")) ?? []
        XCTAssertEqual(kept.count, StellarActivityRecorder.remembered)
        XCTAssertEqual(kept.last, "plan.\(StellarActivityRecorder.remembered + 4)", "the newest are kept")
    }

    /// Through the app's own center: a settled swap is filed once in the account's bell, and its row, tapped,
    /// opens Stellar's Swap. (The account isn't the one the center shows, so nothing is mirrored anywhere.)
    func testASettledSwapAppearsOnceInTheAccountsBell() throws {
        let account = Address(data: Data(repeating: 0x5e, count: 20))!
        XCTAssertNotEqual(NotificationHub.shared.owner, account)
        let bellKey = "notifications.v1." + account.hex.lowercased()
        defer { UserDefaults.standard.removeObject(forKey: bellKey) }
        let (_, _, notified) = recorder()
        let recorder = StellarActivityRecorder(owner: account, isTestnet: true, defaults: notified)
        let stellar = StrKey.accountID([UInt8](repeating: 4, count: 32))
        recorder.record(settled("swap-1", kind: "swap", section: .spot), account: stellar)
        recorder.record(settled("swap-1", kind: "swap", section: .spot), account: stellar)
        let bell = NotificationStore.all(owner: account)
        XCTAssertEqual(bell.count, 1)
        let row = try XCTUnwrap(bell.first)
        XCTAssertEqual(row.kind, .swap)
        XCTAssertEqual(row.title, "Swap complete")
        XCTAssertEqual(row.body, "Swapped 10 XLM → 1.2 USDC · Stellar testnet")
        XCTAssertEqual(row.route, .home)
        let router = makeRouter()
        router.open(row)
        XCTAssertEqual(router.stellarTab, .swap)
    }

    /// The posted reference opens the action's screen: a Stellar notification tapped.
    func testAPostedNotificationOpensItsStellarScreen() throws {
        let (recorder, posts, _) = recorder()
        recorder.record(settled(kind: "launch_buy", section: .launch, title: "Bought ABC", body: "10 XLM", reference: "stellar:launch/\(token)"),
                        account: "G1")
        let post = try XCTUnwrap(posts().first)
        let router = makeRouter()
        router.open(route: post.route, reference: post.reference)
        XCTAssertEqual(router.stellarTab, .launch)
        XCTAssertEqual(router.pendingStellar, .launch(token: token))
    }
    // MARK: - The app's sign-out

    private final class FakeStellarSession {
        var signedOut = false
    }

    /// Session.swift's sign-out and erase wait for the Stellar sign-out before `LiteKeyBootstrap.forget`.
    func testTheAppsSignOutWaitsForTheStellarSignOut() async {
        defer { StellarLiveSession.hold(nil, owner: nil) }
        let fake = FakeStellarSession()
        StellarLiveSession.hold(fake, owner: owner) {
            try? await Task.sleep(for: .milliseconds(100))
            fake.signedOut = true
        }
        XCTAssertTrue(StellarLiveSession.holds(fake))
        await StellarLiveSession.signOut(owner: owner)
        XCTAssertTrue(fake.signedOut, "done before the caller goes on")
        XCTAssertFalse(StellarLiveSession.holds(fake), "let go: its own sign-out hook leaves the network alone")
    }

    func testTheAppsSignOutWaitsAtMostItsLimit() async {
        defer { StellarLiveSession.hold(nil, owner: nil) }
        let fake = FakeStellarSession()
        StellarLiveSession.hold(fake, owner: owner) {
            try? await Task.sleep(for: .seconds(30))
            fake.signedOut = true
        }
        let start = ContinuousClock.now
        await StellarLiveSession.signOut(owner: owner, limit: .milliseconds(200))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        XCTAssertFalse(fake.signedOut, "still going on behind")
        XCTAssertFalse(StellarLiveSession.holds(fake))
    }

    func testTheDefaultLimitIsThreeSeconds() async {
        defer { StellarLiveSession.hold(nil, owner: nil) }
        StellarLiveSession.hold(FakeStellarSession(), owner: owner) { try? await Task.sleep(for: .seconds(30)) }
        let start = ContinuousClock.now
        await StellarLiveSession.signOut(owner: owner)
        let waited = ContinuousClock.now - start
        XCTAssertGreaterThanOrEqual(waited, .milliseconds(2900))
        XCTAssertLessThan(waited, .seconds(6))
    }

    func testAnotherAccountsSignOutLeavesTheSessionAlone() async {
        defer { StellarLiveSession.hold(nil, owner: nil) }
        let fake = FakeStellarSession()
        StellarLiveSession.hold(fake, owner: owner) { fake.signedOut = true }
        await StellarLiveSession.signOut(owner: Address(data: Data(repeating: 2, count: 20))!)
        XCTAssertFalse(fake.signedOut)
        XCTAssertTrue(StellarLiveSession.holds(fake))
        // Dropped with the account (`StellarSessions.drop()`): nothing left to sign out.
        StellarLiveSession.hold(nil, owner: nil)
        XCTAssertFalse(StellarLiveSession.holds(fake))
        await StellarLiveSession.signOut(owner: owner)
        XCTAssertFalse(fake.signedOut)
    }

    // MARK: - Receive over a review

    /// Closes itself with SwiftUI's `dismiss`, as Receive's Close does, a moment after it appears.
    private struct DismissProbe: View {
        @Environment(\.dismiss) private var dismiss
        var body: some View {
            Text(verbatim: "Receive").task {
                try? await Task.sleep(for: .milliseconds(400))
                dismiss()
            }
        }
    }

    /// `StellarActions.addFunds` from a review sheet: Receive opens over the sheet (SwiftUI would drop a sheet of the
    /// root's), and its own Close takes it away, back to the sheet.
    func testReceiveOpensOverWhatIsPresentedAndClosesWithItsDismiss() async throws {
        let base = try XCTUnwrap(StellarPresenter.top, "the app's window")
        let review = UIViewController()
        base.present(review, animated: false)
        try await waitUntil("the review") { base.presentedViewController === review }
        XCTAssertTrue(StellarPresenter.top === review)
        let receive = UIHostingController(rootView: DismissProbe())
        StellarPresenter.present(receive)
        try await waitUntil("Receive over the review") { review.presentedViewController === receive }
        XCTAssertTrue(StellarPresenter.top === receive)
        try await waitUntil("Receive closed by its dismiss") { review.presentedViewController == nil }
        XCTAssertTrue(StellarPresenter.top === review, "the review is still there")
        review.dismiss(animated: false)
        try await waitUntil("the review closed") { base.presentedViewController == nil }
    }
}
