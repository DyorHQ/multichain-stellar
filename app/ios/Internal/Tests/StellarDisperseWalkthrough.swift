// Disperse on a simulator, by hand (docs/DESIGN-stellar-native.md §3.5): the tab's own screens for a fresh account on a
// testnet-qa local stack, shown until told to stop, so they can be driven and looked at without signing an account in
// to the app. It pays test XLM to addresses it makes up, so it runs only where StellarLiveQA allows a live write.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import SwiftUI
import UIKit
import XCTest

@MainActor
final class StellarDisperseWalkthrough: XCTestCase {
    /// Shows the Disperse tab, with Recent Activity beside it, for an account the test makes and funds from Friendbot,
    /// against a Lite server on testnet-qa (TEST_RUNNER_LITE_API) from a build that pins testnet-qa. It stays up until
    /// the file TEST_RUNNER_LITE_WALKTHROUGH_STOP names exists, or 40 minutes. The simulator's pasteboard gets six
    /// lines to paste: four new accounts, one of them twice, and a line that can't be read. Skipped unless
    /// TEST_RUNNER_LITE_WALKTHROUGH is "disperse".
    func testShowDisperseUntilToldToStop() async throws {
        let variables = ProcessInfo.processInfo.environment
        guard variables["LITE_WALKTHROUGH"] == "disperse" else { throw XCTSkip("LITE_WALKTHROUGH isn't disperse") }
        let (base, pinned) = try await StellarLiveQA.server(variables)
        guard StellarDisperseView.isAvailable else { throw XCTSkip("this build pins no Disperse contract") }
        let stop = variables["LITE_WALKTHROUGH_STOP"].map { URL(fileURLWithPath: $0) }

        let (session, store, address) = try await liveAccount(base: base, pinned: pinned)
        try? await store.faucet()
        async let account: Void = store.refreshAccount()
        async let holdings: Void = store.refreshHoldings()
        _ = await (account, holdings)
        print("DISPERSE-WALKTHROUGH account \(address) XLM \(store.account?.xlm?.spendable ?? "?")")

        // TEST_RUNNER_LITE_WALKTHROUGH_COUNT: that many new accounts at 1 XLM each instead (a list of several batches).
        let count = variables["LITE_WALKTHROUGH_COUNT"].flatMap(Int.init)
        let recipients = (0..<(count ?? 4)).map { _ in StrKey.accountID((0..<32).map { _ in UInt8.random(in: 0...255) }) }
        let lines = count != nil ? recipients.map { "\($0), 1" }
            : ["\(recipients[0]), 1.5", "\(recipients[1]), 2", "\(recipients[2]) 1", "\(recipients[0]), 0.5", "\(recipients[3]); 1.25", "not-an-address, 3"]
        UIPasteboard.general.string = lines.joined(separator: "\n")
        print("DISPERSE-WALKTHROUGH recipients \(recipients.count): \(recipients.prefix(6).joined(separator: " "))")

        // The screens need the app's objects in their environment; nobody is signed in to these.
        let blank = AppConfig.current
        let config = AppConfig(privyAppID: "", privyClientID: "", rpcURLs: blank.rpcURLs, enableSocialLogins: false, enablePasskeys: false,
                               perplBuilderID: blank.perplBuilderID, launchpad: blank.launchpad, moments: blank.moments,
                               supabaseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:9")), supabaseKey: "", walletExportURL: nil,
                               auroraFeeRecipient: nil)
        let app = Session(config: config, backend: SocialSession(config: config))
        let root = TabView {
            Tab("Disperse", systemImage: "arrow.triangle.branch") { StellarDisperseView() }
            Tab("Activity", systemImage: "clock") { NavigationStack { StellarRecentActivityView() } }
        }
        .environment(\.stellarSession, session)
        .environment(app)
        .environment(Router())
        .tint(.brand)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first, "no window scene")
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: root)
        window.windowLevel = .normal + 1
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let end = Date().addingTimeInterval(40 * 60)
        while Date() < end {
            if let stop, FileManager.default.fileExists(atPath: stop.path) { break }
            try await Task.sleep(for: .milliseconds(500))
        }
        withExtendedLifetime(session) {}
    }

    /// A fresh account on the Lite server at `base`, set up as the app sets one up: a silent sign-in, the account and
    /// Enable USDC, its calls signed only to `pinned`'s contracts. Removed from this iPhone when the test ends.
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
