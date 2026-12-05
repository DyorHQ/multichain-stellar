// The network the app is on, Mainnet or Testnet (docs/DESIGN-stellar-native.md §2.6): the pick and what this build can
// run on, one account set up once for both networks, each network's saved figures, and this build's view of Mainnet
// before its pins exist.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import XCTest

@MainActor
final class StellarNetworkChoiceTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "StellarNetworkChoiceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private static let address = "GCLJHV6QFZD33A3CI3K2VYK2H4MWXZCNPL45WIEVSQXOJXJVB6PRI2NT"

    // MARK: - The pick

    func testTheAppOpensOnMainnetWhenItCanAndNeverOnANetworkItCantRunOn() {
        let both: [StellarNetwork] = [.mainnet, .testnet]
        XCTAssertEqual(LiteNetworkChoice.resolve(stored: nil, available: both), .mainnet, "nothing picked: Mainnet first")
        XCTAssertEqual(LiteNetworkChoice.resolve(stored: "testnet", available: both), .testnet)
        XCTAssertEqual(LiteNetworkChoice.resolve(stored: "mainnet", available: both), .mainnet)
        XCTAssertEqual(LiteNetworkChoice.resolve(stored: "futurenet", available: both), .mainnet, "a pick no build knows")
        XCTAssertEqual(LiteNetworkChoice.resolve(stored: "mainnet", available: [.testnet]), .testnet, "Mainnet not in this build")
        XCTAssertEqual(LiteNetworkChoice.resolve(stored: nil, available: [.testnet]), .testnet)
        XCTAssertEqual(LiteNetworkChoice.resolve(stored: nil, available: []), .testnet)
    }

    func testASwitchIsKeptAndOnlyToANetworkTheBuildCanRunOn() {
        let defaults = defaults()
        var available: [StellarNetwork] = [.testnet]
        let choice = LiteNetworkChoice(defaults: defaults, available: { available })
        XCTAssertEqual(choice.selected, .testnet)
        XCTAssertFalse(choice.canSelect(.mainnet))
        XCTAssertFalse(choice.select(.mainnet), "no Mainnet pins or API in this build")
        XCTAssertEqual(choice.selected, .testnet)
        XCTAssertNil(defaults.string(forKey: LiteNetworkChoice.key), "a refused switch keeps nothing")

        available = [.mainnet, .testnet]
        XCTAssertTrue(choice.select(.mainnet))
        XCTAssertEqual(choice.selected, .mainnet)
        XCTAssertEqual(defaults.string(forKey: LiteNetworkChoice.key), "mainnet")
        // The next launch opens where the last one was.
        XCTAssertEqual(LiteNetworkChoice(defaults: defaults, available: { available }).selected, .mainnet)
        XCTAssertTrue(choice.select(.testnet))
        XCTAssertEqual(LiteNetworkChoice(defaults: defaults, available: { available }).selected, .testnet)
    }

    func testTheFirstSwitchToTestnetSaysFirstThatTestAssetsHaveNoValueOnce() {
        let choice = LiteNetworkChoice(defaults: defaults(), available: { [.mainnet, .testnet] })
        XCTAssertFalse(choice.needsTestnetNote(for: .mainnet))
        XCTAssertTrue(choice.needsTestnetNote(for: .testnet))
        choice.noteTestnetSeen()
        XCTAssertFalse(choice.needsTestnetNote(for: .testnet), "once per iPhone")
    }

    // MARK: - This build

    func testThisBuildRunsOnTestnetOnlyUntilMainnetsPinsAndAPIAreIn() throws {
        #if STELLAR_MAINNET_PINS
        throw XCTSkip("this build has Mainnet's pins")
        #else
        XCTAssertNil(LiteGate.pins(for: .mainnet), "no Mainnet pins are generated yet")
        XCTAssertFalse(LiteGate.isAvailable(.mainnet))
        XCTAssertNil(LiteGate.environment(for: .mainnet))
        XCTAssertEqual(LiteGate.available, [.testnet])
        XCTAssertEqual(LiteGate.network, .testnet)
        XCTAssertEqual(LiteGate.pinned, LiteGate.testnetPins)
        XCTAssertTrue(LiteGate.isTestnet)
        XCTAssertEqual(LiteGate.pins(for: .testnet), LiteGate.testnetPins)
        XCTAssertNil(LiteGate.apiURL(for: .mainnet), "LITE_API_URL_MAINNET is empty until the mainnet service is deployed")
        XCTAssertEqual(LiteGate.apiURL(for: .testnet), LiteGate.apiURL)
        #endif
    }

    func testTheNetworkSwitchListsMainnetThenTestnet() {
        XCTAssertEqual(LiteGate.networks, [.mainnet, .testnet])
    }

    // MARK: - One account, two modes

    func testAnAccountSetUpOnceIsSetUpOnBothNetworksSoASwitchShowsNoSetup() {
        XCTAssertEqual(LiteSession.activatedKey(Self.address), "lite.activated.\(Self.address)", "the key earlier builds wrote")

        let defaults = defaults()
        let account = Session.Account(address: StellarOnlyStore.internalID(for: Self.address), method: .imported, label: nil,
                                      stellar: Self.address)
        XCTAssertFalse(StellarSessions.isSetUp(account, defaults: defaults), "not set up yet: onboarding shows")
        defaults.set(true, forKey: LiteSession.activatedKey(Self.address))
        XCTAssertTrue(StellarSessions.isSetUp(account, defaults: defaults), "set up once, whichever network it was on")
    }

    func testOnlyTestnetSendsAnAccountTheLedgerLostBackToItsSetup() {
        XCTAssertTrue(LiteSession.forgetsSetUpWhenGone(on: .testnet), "a testnet reset removes every account")
        XCTAssertFalse(LiteSession.forgetsSetUpWhenGone(on: .mainnet), "not funded yet: Home's Add funds, not the setup")
    }

    func testAWatchedAddressHasNothingToSetUp() {
        let defaults = defaults()
        let account = StellarOnlyStore.watch(Self.address, defaults: defaults)
        XCTAssertTrue(StellarSessions.isSetUp(account, defaults: defaults))
    }

    // MARK: - Per network

    func testEachNetworkSavesItsOwnFigures() {
        XCTAssertTrue(StellarSaved.shared === StellarSaved.shared(for: LiteGate.network), "the network the app is on")
        XCTAssertTrue(StellarSaved.shared(for: .testnet) === StellarSaved.shared(for: .testnet), "made once")
        XCTAssertFalse(StellarSaved.shared(for: .mainnet) === StellarSaved.shared(for: .testnet), "never the other network's")
    }
}
