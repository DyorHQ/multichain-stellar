// The Stellar wallet sheets (docs/DESIGN-stellar-parity.md §8.8; decisions 6 and 7): Deposit offers Friendbot's one claim
// on testnet only, to an account that exists (as Home's add-funds card does), and Enable USDC, never cash or a bridge; Send
// takes a G… or C… address (never an M… or a secret key, pasted without hidden characters), checks the recipient (a
// missing account takes XLM only, 1 XLM at least; an account without the trustline is blocked; a contract needs its
// acknowledgement and must exist), the memo and the amount (VoiceOver hears Available first), ranks the assets as Monad's
// list does, and titles its review as Monad's; Transfer's frozen, over-supplied and not-free problems, its shortfall,
// Blend's test USDC (one name, from the amount to the review's rows and its steps' titles; its swap once a quote answers),
// a whole position withdrawn in full as Max decided it, whatever a later read says, and Blend's pool named as Earn names
// it; each send, transfer and claim goes through the route that logs it once; Profile opens these sheets; and the sources
// hold no seam, no legacy screen, no lock, no cash and no bridge.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import SwiftUI
import UIKit
import XCTest

@MainActor
final class StellarWalletTests: XCTestCase {
    private let stellar = "GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH"
    private let issuer = "GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5"
    private let pool = "CAKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBJRD5"
    private let xlmContract = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"
    private let usdcContract = "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA"
    private let coin = "CBGQQP6JNUGWZAJVCWUAEEKIY7IR3PUBSKCYIZLE3DHVLLKRPYI33X2V"
    /// Another issuer, a look-alike's contract and an unpriced coin, made with their checksums.
    private let other = StrKey.encode(.accountID, Array(repeating: 5, count: 32))
    private let lookAlike = StrKey.encode(.contract, Array(repeating: 6, count: 32))
    private let unpriced = StrKey.encode(.contract, Array(repeating: 8, count: 32))
    /// Blend's test USDC (BUSDC), which its testnet pool lends.
    private let blendUSDC = StrKey.encode(.contract, Array(repeating: 4, count: 32))

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    // MARK: - Fixtures

    private func account(exists: Bool = true, usdcEnabled: Bool = true, faucet: String? = #"{"amount": "10000", "claimed": false}"#,
                         view: String = "owner") throws -> AccountView {
        try decode(AccountView.self, """
            {"address": "\(stellar)", "exists": \(exists), "network": "testnet", "activation": "friendbot", "sponsor": "\(stellar)",
             "balances": [
               {"asset": "XLM", "code": "XLM", "name": "Stellar Lumens", "contract": "\(xlmContract)", "classic": "native", "decimals": 7,
                "balance": "647000000", "enabled": \(exists), "note": null, "kind": "native", "verified": true, "logo": "XLM"},
               {"asset": "USDC", "code": "USDC", "name": "USD Coin", "contract": "\(usdcContract)", "classic": "USDC:\(issuer)",
                "decimals": 7, "balance": "0", "enabled": \(usdcEnabled), "note": null, "kind": "classic", "verified": true, "logo": "USDC"}],
             "firstFunding": {"needsXlm": false, "suggestXlm": "10000000", "faucet": \(faucet ?? "null")},
             "view": "\(view)"}
            """)
    }

    private func config() throws -> LiteConfig {
        try decode(LiteConfig.self, """
            {"network": "testnet", "passphrase": "Test SDF Network ; September 2015", "rpcUrl": "http://127.0.0.1:9/rpc",
             "horizonUrl": "http://127.0.0.1:9/horizon", "activation": "friendbot", "sponsor": "\(stellar)",
             "assets": [{"id": "XLM", "code": "XLM", "name": "Stellar Lumens", "decimals": 7, "contract": "\(xlmContract)", "classic": "native", "note": null},
                        {"id": "USDC", "code": "USDC", "name": "USD Coin", "decimals": 7, "contract": "\(usdcContract)", "classic": "USDC:\(issuer)", "note": null}],
             "contracts": {"launchpad": null, "soroswapRouter": "C", "blendPools": []}, "allowlist": {},
             "bridge": {"routes": [], "monad": null}, "flags": {"enabled": true}, "minBuild": 1, "faucet": {"amount": "10000"}}
            """)
    }

    private func recipient(_ kind: String = "account", exists: Bool = true, trusts: Bool? = nil) throws -> StellarRecipient {
        try decode(StellarRecipient.self, #"{"kind": "\#(kind)", "exists": \#(exists), "trusts": \#(trusts.map { "\($0)" } ?? "null")}"#)
    }

    /// XLM ($12.30), an unverified classic asset ($50), a look-alike USDC ($100), USDC with nothing in it, a launch's coin
    /// ($0.37) and an unpriced coin.
    private func holdings(moreCoins: [String] = []) throws -> StellarHoldings {
        func spot(_ id: String, code: String, classic: String, contract: String, balance: String, value: Double?, badges: [String] = [],
                  verified: Bool = true, kind: String = "registry") -> String {
            """
            {"id": "\(id)", "kind": "\(kind)", "contract": "\(contract)", "classic": "\(classic)", "code": "\(code)", "name": "\(code) name",
             "decimals": 7, "balance": "\(balance)", "enabled": true, "verified": \(verified), "badges": \(badges), "note": null, "logo": null,
             "priceUsd": null, "valueUsd": \(value.map { "\($0)" } ?? "null"), "change24h": null}
            """
        }
        let rows = [
            spot("XLM", code: "XLM", classic: "native", contract: xlmContract, balance: "647000000", value: 12.3),
            spot("USDC", code: "USDC", classic: "USDC:\(issuer)", contract: usdcContract, balance: "0", value: 0),
            spot("SHIB:\(other)", code: "SHIB", classic: "SHIB:\(other)", contract: pool, balance: "5000000000", value: 50,
                 badges: ["unverified"], verified: false, kind: "classic"),
            spot("USDC:\(other)", code: "USDC", classic: "USDC:\(other)", contract: lookAlike,
                 balance: "1000000000", value: 100, badges: ["lookAlike"], verified: false, kind: "classic"),
        ]
        func launch(_ token: String, symbol: String, value: Double?) -> String {
            """
            {"token": "\(token)", "symbol": "\(symbol)", "name": "\(symbol) coin", "image": null, "balance": "12000000000000", "priceUsd": null,
             "valueUsd": \(value.map { "\($0)" } ?? "null"), "change24h": null, "phase": "curve", "progress": 0.42, "costBasisUsd": null,
             "pnlUsd": null, "stale": false}
            """
        }
        let coins = [launch(coin, symbol: "ECAT", value: 0.37), launch(unpriced, symbol: "NOPX", value: nil)] + moreCoins
        return try decode(StellarHoldings.self, """
            {"address": "\(stellar)", "exists": true, "asOf": "2026-10-16T09:41:00.000Z",
             "pricing": {"kind": "reference", "source": "Kraken", "network": "mainnet", "note": null}, "xlm": null,
             "spot": [\(rows.joined(separator: ","))], "earn": [], "launch": [\(coins.joined(separator: ","))],
             "totals": {"spot": 162.3, "earn": 0, "launch": 0.37, "total": 162.67, "complete": true},
             "change24h": {"usd": null, "pct": null, "complete": false},
             "parts": {"spot": "ok", "earn": "ok", "launch": "ok"}, "view": "owner"}
            """)
    }

    private func market(status: String = "active", supplied: Double = 1_000, utilization: Double = 0.6, asset: String? = nil,
                        code: String = "USDC") throws -> EarnMarket {
        try decode(EarnMarket.self, """
            {"pool": "\(pool)", "poolName": "TestnetV2", "asset": "\(asset ?? usdcContract)", "code": "\(code)", "decimals": 7, "supplyApy": 0.031,
             "borrowApy": 0.05, "utilization": \(utilization), "totalSupplied": \(supplied), "note": null, "poolStatus": "\(status)"}
            """)
    }

    /// Testnet's registry: XLM, Circle's USDC and Blend's test USDC, which DyorHQ doesn't list; `saysListed` false: a
    /// registry that doesn't say which it lists.
    private func registry(saysListed: Bool = true) throws -> [AssetInfo] {
        func listed(_ value: Bool) -> String { saysListed ? #", "listed": \#(value)"# : "" }
        return try decode([AssetInfo].self, """
            [{"id": "XLM", "code": "XLM", "name": "Stellar Lumens", "decimals": 7, "contract": "\(xlmContract)", "classic": "native", "note": null\(listed(true))},
             {"id": "USDC", "code": "USDC", "name": "USD Coin", "decimals": 7, "contract": "\(usdcContract)", "classic": "USDC:\(issuer)", "note": null\(listed(true))},
             {"id": "BUSDC", "code": "USDC", "name": "Blend test USDC", "decimals": 7, "contract": "\(blendUSDC)", "classic": "USDC:\(other)",
              "note": null\(listed(false))}]
            """)
    }

    private func asset(_ ranked: [StellarSendAsset], _ code: String, verified: Bool = true) throws -> StellarSendAsset {
        try XCTUnwrap(ranked.first { $0.code == code && $0.unverified == !verified && !$0.looksAlike })
    }

    private func xlmAsset() throws -> StellarSendAsset { try asset(StellarSendAssets.ranked(holdings()), "XLM") }

    // MARK: - Deposit

    func testFriendbotIsOfferedOnTestnetOnlyWhileTheAddressMayClaimIt() throws {
        let config = try config()
        XCTAssertEqual(StellarDeposit.friendbot(isTestnet: true, account: try account(), config: config), "10000")
        XCTAssertNil(StellarDeposit.friendbot(isTestnet: true, account: try account(faucet: #"{"amount": "10000", "claimed": true}"#), config: config),
                     "one claim per address, ever")
        XCTAssertNil(StellarDeposit.friendbot(isTestnet: false, account: try account(), config: config), "testnet only")
        XCTAssertNil(StellarDeposit.friendbot(isTestnet: true, account: try account(faucet: nil), config: config), "a network with no faucet")
        XCTAssertNil(StellarDeposit.friendbot(isTestnet: true, account: nil, config: config), "nothing before the account is read")
        XCTAssertNil(StellarDeposit.friendbot(isTestnet: true, account: try account(exists: false), config: config),
                     "an account that isn't open yet: the setup's account step is its claim, and the faucet refuses it")
        // Only while the server says the claim is open, as Home's add-funds card: the public view can't say.
        let unknown = #"{"amount": "10000", "claimed": null}"#
        XCTAssertNil(StellarDeposit.friendbot(isTestnet: true, account: try account(faucet: unknown, view: "public"), config: config))
        XCTAssertNil(StellarDeposit.friendbot(isTestnet: true, account: try account(faucet: unknown, view: "owner"), config: config))
        XCTAssertEqual(StellarDeposit.friendbot(isTestnet: true, account: try account(faucet: #"{"amount": "", "claimed": false}"#), config: config),
                       "10000", "the config's amount when the account's is missing")
    }

    /// An address whose account isn't open yet reads `faucet.claimed` false (nothing claimed), but its claim is the setup's
    /// account step (decision 7) and POST /v1/account/faucet refuses it (409 account_inactive): neither Deposit nor Home's
    /// add-funds card offers Friendbot to it.
    func testAnAccountNotOpenYetIsOfferedFriendbotNeitherInDepositNorOnHome() throws {
        let missing = try account(exists: false)
        XCTAssertEqual(missing.firstFunding?.faucet?.claimed, false, "what the server answers an address with no account")
        XCTAssertNil(StellarDeposit.friendbot(isTestnet: true, account: missing, config: try config()))
        func card(_ account: AccountView) throws -> String? {
            try XCTUnwrap(StellarFunding.reading(account, prices: [:], isTestnet: true, traded: nil)).friendbot
        }
        XCTAssertNil(try card(missing), "Home's add-funds card")
        XCTAssertEqual(try card(try account()), "10000", "an account that exists and never claimed")
        XCTAssertNil(StellarFunding.offer(try XCTUnwrap(StellarFunding.reading(missing, prices: [:], isTestnet: true, traded: nil))).friendbot)
    }

    func testEnableUSDCShowsUntilTheAccountEnablesIt() throws {
        XCTAssertEqual(StellarDeposit.toEnable(try account(usdcEnabled: false))?.asset, "USDC")
        XCTAssertNil(StellarDeposit.toEnable(try account(usdcEnabled: true)))
        XCTAssertNil(StellarDeposit.toEnable(try account(exists: false, usdcEnabled: false)), "an account that isn't open yet")
        XCTAssertNil(StellarDeposit.toEnable(nil), "nothing before the account is read")
        XCTAssertEqual(StellarDeposit.issuer("USDC:\(issuer)")?.checksummed, issuer)
        XCTAssertNil(StellarDeposit.issuer("native"))
    }

    /// Deposit's address in full: its 56 characters at Monad's footnote are wider than the sheet, and a break the system
    /// chose inside them added a hyphen that read as part of the address. It shows as fixed parts instead (two halves, or
    /// four quarters at the largest text sizes), each on its own line, which fits; VoiceOver and Copy have it whole.
    func testDepositShowsTheWholeAddressAsFixedPartsNeverOneLineTheSystemBreaks() throws {
        let address = try XCTUnwrap(StellarAccountID(stellar))
        let halves = StellarDeposit.addressLines(address)
        let quarters = StellarDeposit.addressLines(address, count: 4)
        XCTAssertEqual(halves.map(\.count), [28, 28])
        XCTAssertEqual(quarters.map(\.count), [14, 14, 14, 14])
        XCTAssertEqual(halves.joined(), address.checksummed)
        XCTAssertEqual(quarters.joined(), address.checksummed)
        // An iPhone 17 Pro's sheet (402 points) less its 16-point margins, at the default text size.
        let room: CGFloat = 402 - 2 * 16
        XCTAssertGreaterThan(Self.width(address.checksummed, .large), room, "the whole address on one line would wrap")
        XCTAssertLessThan(halves.map { Self.width($0, .large) }.max() ?? .infinity, room, "each half fits")
        // The sheet shows the parts, never the address as one text the system breaks.
        let deposit = try XCTUnwrap(try walletSources().first { $0.name == "StellarReceiveSheet.swift" }).text
        XCTAssertTrue(deposit.contains("StellarDepositAddress(address: address)"))
        XCTAssertFalse(deposit.contains("Text(verbatim: address.checksummed)\n"), "no single wrapping text of the address")
        XCTAssertTrue(deposit.contains(".accessibilityLabel(Text(verbatim: address.checksummed).speechSpellsOutCharacters())"))
    }

    /// At every text size, on every iPhone's sheet (375, 402 and 440 points wide, less 16-point margins), each line of the
    /// address fits once it shrinks to half its size at most (its minimum scale factor), so no character is ever cut: the
    /// halves while one fits whole, as ViewThatFits picks them, else the quarters. At the largest size (footnote at 44
    /// points) a half is 762 points wide, past the 370 of an iPhone 17 Pro's sheet even at half size.
    func testDepositsAddressIsWholeAtEveryTextSizeOnEveryIPhone() throws {
        let address = try XCTUnwrap(StellarAccountID(stellar))
        let halves = StellarDeposit.addressLines(address)
        let quarters = StellarDeposit.addressLines(address, count: 4)
        let sizes: [UIContentSizeCategory] = [
            .extraSmall, .small, .medium, .large, .extraLarge, .extraExtraLarge, .extraExtraExtraLarge, .accessibilityMedium,
            .accessibilityLarge, .accessibilityExtraLarge, .accessibilityExtraExtraLarge, .accessibilityExtraExtraExtraLarge,
        ]
        for phone: CGFloat in [375, 402, 440] {
            let room = phone - 2 * 16
            for size in sizes {
                let shown = halves.allSatisfy { Self.width($0, size) <= room } ? halves : quarters
                XCTAssertTrue(shown.allSatisfy { Self.width($0, size) * 0.5 <= room }, "\(phone) points at \(size.rawValue)")
            }
        }
        let largest = UIContentSizeCategory.accessibilityExtraExtraExtraLarge
        let sheet: CGFloat = 402 - 2 * 16
        XCTAssertGreaterThan(halves.map { Self.width($0, largest) }.min()! * 0.5, sheet, "two halves are cut at the largest size")

        // The view itself: two lines at the default size, four at the largest, on an iPhone 17 Pro's sheet.
        func height(_ size: DynamicTypeSize) -> CGFloat {
            let view = StellarDepositAddress(address: address) {}.environment(\.dynamicTypeSize, size)
            return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: sheet, height: .greatestFiniteMagnitude)).height
        }
        func line(_ size: UIContentSizeCategory) -> CGFloat { Self.font(size).lineHeight }
        XCTAssertEqual(height(.large), 2 * line(.large) + 2, accuracy: line(.large) / 2)
        XCTAssertEqual(height(.accessibility5), 4 * line(largest) + 3 * 2, accuracy: line(largest) / 2)
    }

    /// Deposit's address font (monospaced footnote) at `size`.
    private static func font(_ size: UIContentSizeCategory) -> UIFont {
        let points = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: UITraitCollection(preferredContentSizeCategory: size)).pointSize
        return UIFont.monospacedSystemFont(ofSize: points, weight: .regular)
    }

    private static func width(_ text: String, _ size: UIContentSizeCategory) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font(size)]).width
    }

    // MARK: - Send: the address

    func testTheAddressIsAGOrCAccountAndNeverMuxedOrASecretKey() {
        XCTAssertEqual(StellarRecipientInput(stellar).address?.kind, .account)
        XCTAssertEqual(StellarRecipientInput(coin).address?.kind, .contract)
        XCTAssertEqual(StellarRecipientInput(stellar.lowercased()).address?.checksummed, stellar)
        XCTAssertEqual(StellarRecipientInput(""), .empty)
        let muxed = StrKey.encode(.muxed, Array(repeating: 7, count: 40))
        XCTAssertEqual(StellarRecipientInput(muxed), .muxed)
        XCTAssertEqual(StellarRecipientInput(StrKey.encode(.seed, Array(repeating: 9, count: 32))), .secretKey)
        var typo = Array(stellar)
        typo[10] = typo[10] == "A" ? "B" : "A"
        XCTAssertEqual(StellarRecipientInput(String(typo)), .invalid, "a checksum that doesn't hold")

        let muxedForm = StellarSendForm(to: .muxed, asset: nil, amount: nil, memo: nil, recipient: nil, available: nil)
        XCTAssertEqual(muxedForm.addressProblem, .muxed)
        XCTAssertEqual(StellarSendProblem.muxed.text,
                       LiteErrorText.describe(LiteAPIError.server(status: 400, code: "muxed_unsupported", message: "", detail: nil)),
                       "the server's muxed_unsupported copy")
        XCTAssertEqual(StellarSendForm(to: .secretKey, asset: nil, amount: nil, memo: nil, recipient: nil, available: nil).addressProblem, .secretKey)
        XCTAssertEqual(StellarSendForm(to: .invalid, asset: nil, amount: nil, memo: nil, recipient: nil, available: nil).addressProblem, .notAnAddress)
        XCTAssertNil(StellarSendForm(to: .empty, asset: nil, amount: nil, memo: nil, recipient: nil, available: nil).addressProblem,
                     "nothing is said about a field still empty")
    }

    func testPasteStripsHiddenCharacters() {
        let pasted = Address.cleanedInput("\u{200B}\(stellar)\u{FEFF}\u{202E}\n")
        XCTAssertTrue(pasted.removedInvisible)
        XCTAssertEqual(pasted.text, stellar)
        XCTAssertEqual(StellarRecipientInput(pasted.text).address?.checksummed, stellar)
    }

    // MARK: - Send: the recipient

    func testAMissingAccountTakesXLMOnlyAndAtLeastOneXLM() throws {
        let to = StellarRecipientInput(stellar)
        let missing = try recipient(exists: false)
        let xlm = try xlmAsset()
        var form = StellarSendForm(to: to, asset: xlm, amount: 9_999_999, memo: nil, recipient: missing, available: 600_000_000)
        XCTAssertNil(form.addressProblem)
        XCTAssertTrue(form.createsAccount)
        XCTAssertEqual(form.amountProblem, .belowNewAccountMinimum)
        form.amount = StellarSendForm.newAccountMinimum
        XCTAssertNil(form.amountProblem, "1 XLM creates it")

        let shib = try asset(StellarSendAssets.ranked(holdings()), "SHIB", verified: false)
        let blocked = StellarSendForm(to: to, asset: shib, amount: 10_000_000, memo: nil, recipient: missing, available: shib.units)
        XCTAssertEqual(blocked.addressProblem, .missingAccount(code: "SHIB"))
        XCTAssertFalse(blocked.createsAccount)
        XCTAssertEqual(StellarSendProblem.missingAccount(code: "USDC").text,
                       LiteErrorText.describe(LiteAPIError.server(status: 409, code: "recipient_missing", message: "", detail: ["assetCode": "USDC"])))
    }

    func testAnAccountWithoutTheTrustlineIsBlocked() throws {
        let shib = try asset(StellarSendAssets.ranked(holdings()), "SHIB", verified: false)
        let form = StellarSendForm(to: StellarRecipientInput(stellar), asset: shib, amount: 1, memo: nil,
                                   recipient: try recipient(trusts: false), available: shib.units)
        XCTAssertEqual(form.addressProblem, .noTrustline(code: "SHIB"))
        let trusted = StellarSendForm(to: StellarRecipientInput(stellar), asset: shib, amount: 1, memo: nil,
                                      recipient: try recipient(trusts: true), available: shib.units)
        XCTAssertNil(trusted.addressProblem)
    }

    func testAContractNeedsItsAcknowledgementAndMustExist() throws {
        let xlm = try xlmAsset()
        let to = StellarRecipientInput(coin)
        let contract = StellarSendForm(to: to, asset: xlm, amount: 1, memo: nil, recipient: try recipient("contract"), available: 10)
        XCTAssertTrue(contract.isContract)
        XCTAssertNil(contract.addressProblem)
        XCTAssertEqual(contract.stepKind, "payment_token", "XLM to a contract goes through its token's transfer")
        let none = StellarSendForm(to: to, asset: xlm, amount: 1, memo: nil, recipient: try recipient("contract", exists: false), available: 10)
        XCTAssertEqual(none.addressProblem, .noContract)
        XCTAssertFalse(none.isContract)
    }

    func testMoreThanTheAccountCanSendIsSaid() throws {
        let xlm = try xlmAsset()
        let form = StellarSendForm(to: StellarRecipientInput(stellar), asset: xlm, amount: 600_000_001, memo: nil,
                                   recipient: try recipient(), available: 600_000_000)
        XCTAssertEqual(form.amountProblem, .moreThanAvailable(units: 600_000_000, code: "XLM", decimals: 7))
        XCTAssertEqual(form.stepKind, "payment")
    }

    /// The XLM footer shows "Available: %@ XLM · %@ locked", and the amount check holds the amount to Available: VoiceOver
    /// hears that figure first too, in every language, then the part the minimum balance locks.
    func testVoiceOverHearsTheAvailableXLMFirstThenWhatIsLocked() throws {
        let send = try XCTUnwrap(try walletSources().first { $0.name == "StellarSendSheet.swift" }).text
        XCTAssertTrue(send.contains(#".accessibilityLabel(Text("Available: \(spendable) XLM. \(locked) XLM is locked as Stellar's minimum balance.""#))
        let strings = try walletTable()
        XCTAssertNil(strings["Balance %@ XLM, of which %@ XLM is locked as Stellar's minimum balance"], "the label that left Available out")
        let shown = try XCTUnwrap(strings["Available: %@ XLM · %@ locked"] as? [String: Any])
        let spoken = try XCTUnwrap(strings["Available: %@ XLM. %@ XLM is locked as Stellar's minimum balance."] as? [String: Any])
        func values(_ entry: [String: Any]) throws -> [String: String] {
            let localizations = try XCTUnwrap(entry["localizations"] as? [String: [String: [String: String]]])
            return localizations.compactMapValues { $0["stringUnit"]?["value"] }
        }
        let visible = try values(shown)
        let heard = try values(spoken)
        XCTAssertEqual(Set(heard.keys), ["en", "es", "fr", "ko", "zh-Hans"])
        for (language, label) in heard {
            let footer = try XCTUnwrap(visible[language], language)
            let available = try XCTUnwrap(footer.range(of: "%1$@ XLM"), language)
            XCTAssertTrue(label.hasPrefix(footer[..<available.upperBound]), "\(language): \(label) starts as \(footer) does")
            XCTAssertTrue(label.contains("%2$@ XLM"), "\(language): then what is locked")
        }
    }

    // MARK: - Send: the memo

    func testAMemoIsTypedAsItIsBound() throws {
        XCTAssertNil(StellarMemoInput(" \u{200B} "))
        XCTAssertEqual(StellarMemoInput("1234567890")?.kind, .id)
        XCTAssertEqual(StellarMemoInput("18446744073709551616")?.kind, .text, "past 64 bits: text")
        XCTAssertEqual(StellarMemoInput(String(repeating: "ab", count: 32))?.kind, .hash)
        XCTAssertEqual(StellarMemoInput(Data(repeating: 1, count: 32).base64EncodedString())?.kind, .hash)
        XCTAssertEqual(StellarMemoInput("Invoice 42")?.kind, .text)
        XCTAssertTrue(try XCTUnwrap(StellarMemoInput(String(repeating: "x", count: 29))).tooLong)
        XCTAssertFalse(try XCTUnwrap(StellarMemoInput(String(repeating: "x", count: 28))).tooLong)

        let xlm = try xlmAsset()
        let toAccount = StellarSendForm(to: StellarRecipientInput(stellar), asset: xlm, amount: 1, memo: StellarMemoInput("42"),
                                        recipient: nil, available: 10)
        XCTAssertNil(toAccount.memoProblem)
        let toContract = StellarSendForm(to: StellarRecipientInput(coin), asset: xlm, amount: 1, memo: StellarMemoInput("42"),
                                         recipient: nil, available: 10)
        XCTAssertEqual(toContract.memoProblem, .memoNotSent, "a memo goes only with a classic payment to a G… address")
        let ecat = try asset(StellarSendAssets.ranked(holdings()), "ECAT")
        let coinSend = StellarSendForm(to: StellarRecipientInput(stellar), asset: ecat, amount: 1, memo: StellarMemoInput("42"),
                                       recipient: nil, available: 10)
        XCTAssertEqual(coinSend.memoProblem, .memoNotSent)
        XCTAssertEqual(coinSend.stepKind, "payment_token")
    }

    // MARK: - Send: the list

    /// A launch coin whose ticker reads as a listed asset's keeps the server's warning in Send's list, as Search and Swap
    /// show it: anyone can send one to any account, so it is never taken for a DyorHQ coin, never preselected, and its
    /// warning names the asset it reads as.
    func testAHeldLookAlikeLaunchCoinIsWarnedAboutAndNeverPreselected() throws {
        let row = """
            {"token": "\(StrKey.encode(.contract, Array(repeating: 9, count: 32)))", "symbol": "U5DC", "name": "U5DC coin", "image": null, "balance": "10000000000", "priceUsd": 0.05,
             "valueUsd": 500, "change24h": null, "phase": "curve", "progress": 0.1, "lookAlike": true, "imitates": "USDC",
             "costBasisUsd": null, "pnlUsd": null, "stale": false}
            """
        let ranked = StellarSendAssets.ranked(try holdings(moreCoins: [row]))
        let u5dc = try XCTUnwrap(ranked.first { $0.code == "U5DC" })
        XCTAssertEqual(u5dc.badge, .imitation("USDC"))
        XCTAssertTrue(u5dc.looksAlike)
        XCTAssertEqual(u5dc.imitated, "USDC", "the warning names what it reads as")
        XCTAssertTrue(u5dc.showsOrigin)
        XCTAssertEqual(ranked.first?.code, "U5DC", "the most valuable, ranked first")
        XCTAssertEqual(StellarSendAssets.initial(preferred: nil, in: ranked)?.id, "XLM", "never a look-alike unasked")
    }

    func testTheListRanksAsMonadsAndNeverStartsOnAnUnverifiedOrLookAlikeAsset() throws {
        let ranked = StellarSendAssets.ranked(try holdings())
        XCTAssertEqual(ranked.map(\.code), ["USDC", "SHIB", "XLM", "ECAT", "NOPX"],
                       "dollar value first, the unpriced last; nothing with no balance")
        XCTAssertTrue(ranked[0].looksAlike)
        XCTAssertTrue(ranked[1].unverified)
        XCTAssertEqual(StellarSendAssets.initial(preferred: nil, in: ranked)?.id, "XLM", "never a look-alike or Unverified asset unasked")
        XCTAssertEqual(StellarSendAssets.initial(preferred: coin, in: ranked)?.id, coin, "the asset the sheet was opened for")
        XCTAssertEqual(StellarSendAssets.initial(preferred: "USDC", in: ranked)?.id, "XLM", "an asset with nothing in it isn't offered")
        XCTAssertNil(StellarSendAssets.initial(preferred: nil, in: ranked.filter { $0.unverified || $0.looksAlike }))

        XCTAssertEqual(ranked.first { $0.id == "XLM" }?.sendID, "XLM", "a registry asset by its id")
        XCTAssertEqual(ranked.first { $0.code == "SHIB" }?.sendID, pool, "any other by its contract")
        XCTAssertEqual(StellarSendAssets.matching(ranked, query: "ecat").map(\.id), [coin])
        XCTAssertEqual(StellarSendAssets.matching(ranked, query: coin).map(\.id), [coin])
        XCTAssertEqual(StellarSendAssets.matching(ranked, query: other).map(\.code), ["USDC", "SHIB"],
                       "an issuer's address finds its assets")
        XCTAssertTrue(ranked[0].showsOrigin, "a look-alike's row shows who issued it")
        XCTAssertFalse(try xlmAsset().showsOrigin)
    }

    // MARK: - Transfer

    func testAFrozenPoolTakesNoDepositButStillPaysOut() throws {
        let frozen = try market(status: "frozen")
        XCTAssertEqual(StellarTransferCheck.problem(.toEarn, amount: 0, market: frozen, wallet: 100, supplied: 0), .frozen,
                       "said before any amount is typed")
        XCTAssertEqual(StellarTransferCheck.problem(.toEarn, amount: 10, market: frozen, wallet: 100, supplied: 0), .frozen)
        XCTAssertNil(StellarTransferCheck.problem(.toSpot, amount: 10, market: frozen, wallet: 0, supplied: 100))
        XCTAssertNil(StellarTransferCheck.problem(.toEarn, amount: 10, market: try market(status: "on_ice"), wallet: 100, supplied: 0),
                     "a pool on ice still takes deposits")
    }

    func testAWithdrawalIsHeldToWhatWasSuppliedAndWhatThePoolHasFree() throws {
        let market = try market(supplied: 1_000, utilization: 0.6) // 400 USDC free
        XCTAssertEqual(StellarTransferCheck.free(market), 4_000_000_000)
        XCTAssertEqual(StellarTransferCheck.problem(.toSpot, amount: 200_000_001, market: market, wallet: 0, supplied: 200_000_000), .moreThanSupplied)
        XCTAssertEqual(StellarTransferCheck.problem(.toSpot, amount: 4_000_000_001, market: market, wallet: 0, supplied: 9_000_000_000), .notEnoughFree)
        XCTAssertNil(StellarTransferCheck.problem(.toSpot, amount: 200_000_000, market: market, wallet: 0, supplied: 200_000_000))
        XCTAssertEqual(StellarTransferCheck.maximum(.toSpot, market: market, wallet: 0, supplied: 9_000_000_000), 4_000_000_000)
        XCTAssertEqual(StellarTransferCheck.maximum(.toSpot, market: market, wallet: 0, supplied: 200_000_000), 200_000_000)
        XCTAssertEqual(StellarTransferCheck.free(try self.market(supplied: 10, utilization: 1.4)), 0, "never below nothing")
    }

    func testADepositShortOfTheAssetOffersTheSwapForIt() throws {
        let market = try market()
        XCTAssertEqual(StellarTransferCheck.problem(.toEarn, amount: 150_000_000, market: market, wallet: 100_000_000, supplied: 0),
                       .moreThanWallet(units: 100_000_000, code: "USDC", decimals: 7))
        XCTAssertEqual(StellarTransferCheck.shortfall(.toEarn, amount: 150_000_000, wallet: 100_000_000), 50_000_000)
        XCTAssertEqual(StellarTransferCheck.shortfall(.toEarn, amount: 50_000_000, wallet: 100_000_000), 0)
        XCTAssertEqual(StellarTransferCheck.shortfall(.toSpot, amount: 150_000_000, wallet: 0), 0, "a withdrawal swaps nothing")
        XCTAssertNil(StellarTransferCheck.problem(.toEarn, amount: 100_000_000, market: market, wallet: 100_000_000, supplied: 0))
    }

    func testBlendsTestUSDCIsNamedAndSwappedForOnlyWhereARouteWasFound() throws {
        let assets = try registry()
        let test = try market(asset: blendUSDC)
        XCTAssertEqual(StellarTransferCheck.twin(of: test, in: assets)?.id, "USDC", "the USDC in the wallet, which it isn't")
        XCTAssertNil(StellarTransferCheck.twin(of: try market(), in: assets), "Circle's USDC is listed")
        XCTAssertNil(StellarTransferCheck.twin(of: try market(asset: xlmContract, code: "XLM"), in: assets))
        XCTAssertNil(StellarTransferCheck.twin(of: test, in: try registry(saysListed: false)), "a registry that doesn't say")
        XCTAssertNil(StellarTransferCheck.twin(of: try market(asset: unpriced), in: assets), "an asset the registry doesn't name")
        XCTAssertEqual(StellarTransferCheck.problem(.toEarn, amount: 150_000_000, market: test, wallet: 100_000_000, supplied: 0,
                                                    name: "Blend test USDC"),
                       .moreThanWallet(units: 100_000_000, code: "Blend test USDC", decimals: 7), "said by its name, not as the wallet's USDC")

        let transfer = try XCTUnwrap(try walletSources().first { $0.name == "StellarTransferSheet.swift" }).text
        XCTAssertTrue(transfer.contains("store.swapQuote(sell: usdc.id, buy: swapID(of: market),"), "the route is asked from the wallet's USDC")
        XCTAssertTrue(transfer.contains("usdc == nil || routes[market.id] == true"), "the swap for a test asset waits for a route")
        XCTAssertTrue(transfer.contains("actions.openSwap(sell: usdc?.id, buy: buy)"))
        XCTAssertTrue(transfer.contains("StellarTokenBadge(.testAsset)"))
    }

    /// Where the amount is typed and in every row of the review, Blend's test USDC has the one name the sheet gives it: the
    /// plan's You pay and Minimum take the name the sheet passes, for an asset the registry holds but doesn't list. A
    /// screen never renames an asset the registry lists, and a review that passes no name reads the registry's code.
    func testTheReviewNamesBlendsTestUSDCAsTheSheetDoes() throws {
        let assets = try registry()
        let test = try XCTUnwrap(assets.first { $0.id == "BUSDC" })
        let circle = try XCTUnwrap(assets.first { $0.id == "USDC" })
        let shown = StellarBoundRows.Name(code: "Blend test USDC")
        XCTAssertEqual(StellarBoundRows.name(blendUSDC, registry: test, named: [blendUSDC: shown], intents: []), shown,
                       "You pay and Minimum say what the sheet says, not the wallet's USDC")
        XCTAssertEqual(StellarBoundRows.name(blendUSDC, registry: test, named: [:], intents: []).code, "USDC", "a review that names nothing")
        XCTAssertEqual(StellarBoundRows.name(usdcContract, registry: circle, named: [usdcContract: shown], intents: []).code, "USDC",
                       "a listed asset is always the registry's code")
        let unsaid = try XCTUnwrap(try registry(saysListed: false).first { $0.id == "BUSDC" })
        XCTAssertEqual(StellarBoundRows.name(blendUSDC, registry: unsaid, named: [blendUSDC: shown], intents: []).code, "USDC",
                       "a registry that doesn't say which it lists keeps its code")

        let transfer = try XCTUnwrap(try walletSources().first { $0.name == "StellarTransferSheet.swift" }).text
        XCTAssertTrue(transfer.contains("code: market.map { name(of: $0) }"), "the amount field names it as the sheet does")
        XCTAssertTrue(transfer.contains("let shown = StellarBoundRows.Name(code: name(of: market), decimals: store?.pinnedName(market.asset)?.decimals ?? market.decimals)"),
                      "its decimals as the build pins the asset, which the plan's cap is keyed by")
        XCTAssertTrue(transfer.contains("named: [market.asset: shown]"), "the plan's rows, by the contract its limits and minimums are bound to")
        XCTAssertTrue(transfer.contains("StellarFormat.amount(review.amount, code: shown.code, decimals: shown.decimals)"), "the review's Amount")
        XCTAssertTrue(transfer.contains("all: review.all, name: shown.code)"), "its steps' titles, the passkey prompt and the notification")

        let review = try String(contentsOf: walletFolder().appendingPathComponent("StellarConfirmationSheet.swift"), encoding: .utf8)
        XCTAssertEqual(review.components(separatedBy: "Self.code(of: step, in: action)").count - 1, 2, "the Enable row and its footer")
    }

    /// The route check believes only an answer: a quote whose best route brings something is a route, `no_route` or a
    /// route that brings nothing is none, and a quote that couldn't be had (offline, a timeout, a session not renewed, a
    /// server error) is asked again while the sheet is open, as Earn's ticket asks.
    func testTheRouteCheckAsksAgainUntilAQuoteAnswers() throws {
        func quote(_ out: String) throws -> SwapQuote {
            try decode(SwapQuote.self, """
                {"quoteId": "q1", "sell": "USDC", "buy": "BUSDC", "amountIn": "10000000", "slippageBps": 100,
                 "best": {"venue": "soroswap", "amountOut": "\(out)", "path": ["\(usdcContract)", "\(blendUSDC)"], "minOut": null},
                 "alternatives": [], "expiresAt": "2026-10-17T09:41:00.000Z"}
                """)
        }
        XCTAssertEqual(StellarTransferCheck.route(.success(try quote("9900000"))), true)
        XCTAssertEqual(StellarTransferCheck.route(.success(try quote("0"))), false, "a best route that brings nothing")
        XCTAssertEqual(StellarTransferCheck.route(.failure(LiteAPIError.server(status: 404, code: "no_route", message: "No route from USDC to USDC right now."))),
                       false)
        XCTAssertNil(StellarTransferCheck.route(.failure(LiteAPIError.transport("offline"))), "offline: asked again")
        XCTAssertNil(StellarTransferCheck.route(.failure(URLError(.timedOut))), "a timeout")
        XCTAssertNil(StellarTransferCheck.route(.failure(LiteAPIError.notSignedIn)), "a session that couldn't be renewed")
        XCTAssertNil(StellarTransferCheck.route(.failure(LiteAPIError.server(status: 502, code: "upstream_error", message: "Try again."))), "a 5xx")
        XCTAssertEqual(StellarTransferCheck.routeRetry, StellarEarnModel.pollInterval)

        let transfer = try XCTUnwrap(try walletSources().first { $0.name == "StellarTransferSheet.swift" }).text
        XCTAssertTrue(transfer.contains("while !Task.isCancelled, routes[id] == nil {"), "asked until a quote answers")
        XCTAssertTrue(transfer.contains("if let found = StellarTransferCheck.route(answer) {"))
        XCTAssertFalse(transfer.contains("routes[id] = false"), "no failure is taken for no route")
        XCTAssertFalse(transfer.contains("routes[id] = true"), "no answer is taken for a route unread")
    }

    /// Max of a withdrawal, where the pool has the whole position free, takes everything, as Earn's Withdraw does: with
    /// the interest earned until it goes through, so no dust stays in Earn and Portfolio. A part, or a Max held to what the
    /// pool has free, asks for that amount; a deposit never asks for everything.
    func testAWithdrawalOfTheWholePositionTakesItAllAsEarnDoes() throws {
        let market = try market(supplied: 1_000, utilization: 0.6) // 400 USDC free
        let whole: Int64 = 200_000_010
        let max = StellarTransferCheck.maximum(.toSpot, market: market, wallet: 0, supplied: whole)
        XCTAssertEqual(max, whole)
        XCTAssertTrue(StellarTransferCheck.takesEverything(.toSpot, amount: max, supplied: whole), "Max: the whole position")
        XCTAssertFalse(StellarTransferCheck.takesEverything(.toSpot, amount: whole - 1, supplied: whole), "a part")
        let held = StellarTransferCheck.maximum(.toSpot, market: market, wallet: 0, supplied: 9_000_000_000)
        XCTAssertFalse(StellarTransferCheck.takesEverything(.toSpot, amount: held, supplied: 9_000_000_000), "Max held to what is free")
        XCTAssertFalse(StellarTransferCheck.takesEverything(.toEarn, amount: whole, supplied: whole), "never a deposit")
        XCTAssertFalse(StellarTransferCheck.takesEverything(.toSpot, amount: 0, supplied: 0), "no position")

        let transfer = try XCTUnwrap(try walletSources().first { $0.name == "StellarTransferSheet.swift" }).text
        XCTAssertTrue(transfer.contains("store.earnPlan(deposit: deposit, market: market, amount: review.amount, all: review.all, name: shown.code)"))
        XCTAssertTrue(transfer.contains(#"Text("Your whole position, with what it earns until the withdrawal goes through.", tableName: "StellarEarn""#),
                      "the review says so, in Earn's words")
    }

    /// Max of a withdrawal decides when it is tapped: the whole position as read then takes everything, even once a later
    /// read has raised it (Earn and Home read it every 30 s, with the interest earned to that moment), and Review fixes
    /// that decision with the amount, as Earn's Review does, so neither a read before Review nor one while it is open (or
    /// after it settles) changes what it shows and the plan does. An edit of the amount, another market, a Max held to
    /// what is free and a deposit never take everything; an amount typed up to the position as last read still does.
    func testMaxOfTheWholePositionStillTakesItAllAfterAReadRaisesIt() throws {
        let market = try market(supplied: 1_000, utilization: 0.6) // 400 USDC free
        let atMax: Int64 = 200_000_000
        let units = StellarTransferCheck.maximum(.toSpot, market: market, wallet: 0, supplied: atMax)
        let text = StellarFormat.plain(units: units, decimals: market.decimals)
        let max = try XCTUnwrap(StellarTransferCheck.wholePosition(.toSpot, market: market, units: units, text: text, supplied: atMax),
                                "Max: the whole position")
        let later = atMax + 450 // a poll 30 s later, at the interest testnet's XLM market earned (about 4.8e-6 a minute)
        XCTAssertFalse(StellarTransferCheck.takesEverything(.toSpot, amount: units, supplied: later), "the rule asked again of the later read: a part")
        let review = StellarTransferCheck.review(.toSpot, market: market, amount: units, text: text, supplied: later, max: max)
        XCTAssertTrue(review.all, "Max decided it")
        XCTAssertEqual(review.amount, units, "the least it receives: Max, as shown")
        XCTAssertEqual(review.direction, .toSpot)
        XCTAssertEqual(review.market, market)

        let edited = StellarFormat.plain(units: units - 1, decimals: market.decimals)
        XCTAssertFalse(StellarTransferCheck.review(.toSpot, market: market, amount: units - 1, text: edited, supplied: later, max: max).all, "an edit")
        let other = try self.market(asset: xlmContract, code: "XLM")
        XCTAssertFalse(StellarTransferCheck.review(.toSpot, market: other, amount: units, text: text, supplied: later, max: max).all, "another market")
        XCTAssertFalse(StellarTransferCheck.review(.toEarn, market: market, amount: units, text: text, supplied: later, max: max).all, "a deposit")
        XCTAssertNil(StellarTransferCheck.wholePosition(.toSpot, market: market, units: 4_000_000_000, text: "400", supplied: 9_000_000_000),
                     "Max held to what is free")
        XCTAssertNil(StellarTransferCheck.wholePosition(.toEarn, market: market, units: atMax, text: text, supplied: atMax), "a deposit")
        XCTAssertTrue(StellarTransferCheck.review(.toSpot, market: market, amount: later, text: StellarFormat.plain(units: later, decimals: market.decimals),
                                                  supplied: later, max: nil).all, "typed up to the position as last read")

        let transfer = try XCTUnwrap(try walletSources().first { $0.name == "StellarTransferSheet.swift" }).text
        XCTAssertTrue(transfer.contains("wholePosition = StellarTransferCheck.wholePosition(direction, market: market, units: units, text: amountText, supplied: supplied)"),
                      "decided when Max is tapped")
        XCTAssertTrue(transfer.contains("if wholePosition?.amount != text { wholePosition = nil }"), "an edit clears it")
        XCTAssertTrue(transfer.contains(".onChange(of: direction) { _, _ in wholePosition = nil }"))
        XCTAssertTrue(transfer.contains(".onChange(of: marketID) { _, _ in wholePosition = nil }"))
        XCTAssertTrue(transfer.contains("review = StellarTransferCheck.review(direction, market: market, amount: raw, text: amountText, supplied: supplied, max: wholePosition)"),
                      "fixed when Review is tapped")
        XCTAssertTrue(transfer.contains(".sheet(item: $review) { review in reviewSheet(review) }"))
        XCTAssertTrue(transfer.contains("if review.all {"), "the review's line, from the decision fixed at the tap")
        let sheet = try XCTUnwrap(transfer.range(of: "private func reviewSheet(_ review: Review)").map { transfer[$0.lowerBound...] })
        let reviewBody = try XCTUnwrap(sheet.range(of: "// MARK: Reading").map { sheet[..<$0.lowerBound] })
        for live in ["takesEverything", "supplied:", "amount: raw", "amountText", "market(", " direction =="] {
            XCTAssertFalse(reviewBody.contains(live), "never asked again of what is read or typed as the review renders: \(live)")
        }
    }

    /// Transfer names Blend's pool as Earn does ("Blend · TestnetV2"), in the market row and in the review: never the
    /// pool's own "Blend TestnetV2" after "Blend · ".
    func testTransferNamesThePoolAsEarnDoes() throws {
        XCTAssertEqual(StellarEarnModel.poolLabel("Blend TestnetV2"), "Blend · TestnetV2")
        let transfer = try XCTUnwrap(try walletSources().first { $0.name == "StellarTransferSheet.swift" }).text
        XCTAssertEqual(transfer.components(separatedBy: "StellarEarnModel.poolLabel(market.poolName)").count - 1, 2, "the market row and the review")
        XCTAssertFalse(transfer.contains(#""Blend · \("#))
    }

    // MARK: - Against a Lite server on testnet

    /// The wallet's actions end to end, against a Lite server on testnet (TEST_RUNNER_LITE_API, a package's local stack),
    /// on an account it makes itself, as an imported wallet's (Friendbot made it outside DyorHQ): Deposit offers the one
    /// Friendbot claim and then never again; Send binds the address and memo typed, its review's To is the whole typed
    /// address, and it creates the fresh account it pays; Transfer supplies 20 XLM to Earn, then Max of Earn → Spot takes
    /// the whole position (its minimum, Max, bound) though a read of the position, with its interest, lands before Review,
    /// and nothing stays in Earn. Every one of them is one activity item with its transaction's hash.
    func testTheWalletsActionsSettleOnTestnetWithOneActivityItemEach() async throws {
        guard let base = ProcessInfo.processInfo.environment["LITE_API"].flatMap(URL.init(string:)) else { throw XCTSkip("LITE_API not set") }
        let (session, store, _) = try await liveAccount(base: base, friendbot: true)
        XCTAssertTrue(session.isTestnet)
        await store.refreshAccount()

        // Deposit: Fund with Friendbot, once.
        XCTAssertEqual(StellarDeposit.friendbot(isTestnet: true, account: store.account, config: store.config), "10000")
        try await store.faucet()
        XCTAssertNil(StellarDeposit.friendbot(isTestnet: true, account: store.account, config: store.config), "claimed: never offered again")

        // Send: 2 XLM with a text memo to an address that doesn't exist yet.
        let fresh = try XCTUnwrap(StellarAccountID(try StellarSigner(seed: (0..<32).map { _ in UInt8.random(in: 0...255) }).address))
        let send = try await store.sendPlan(asset: "XLM", to: fresh.checksummed, amount: 20_000_000, memo: "wp32", memoType: "text")
        XCTAssertEqual(send.bindings.destination, .confirmed(to: fresh.checksummed, memo: Intent.Memo(type: "text", value: "wp32")))
        XCTAssertEqual(StellarBoundRows.recipient(send.bindings, intents: send.plan.steps.compactMap(\.intent)), fresh.checksummed,
                       "the review's To: the whole address typed")
        let sends = try await store.run(send, reason: "Confirm Send")
        let sent = try XCTUnwrap(sends.last)
        XCTAssertEqual(sent.status, "success")
        let created = try await store.recipient(fresh.checksummed, asset: "XLM")
        XCTAssertTrue(created.exists, "at least 1 XLM created it")

        // Transfer: Spot → Earn 20 XLM, then Earn → Spot's Max.
        await store.refreshEarn()
        let xlm = try XCTUnwrap(store.asset("XLM")?.contract)
        let market = try XCTUnwrap(store.earnMarkets.first { $0.asset == xlm })
        let supply = try await store.earnPlan(deposit: true, market: market, amount: 200_000_000)
        XCTAssertEqual(supply.limits, [xlm: 200_000_000])
        let supplies = try await store.run(supply, reason: "Confirm Deposit")
        let supplied = try XCTUnwrap(supplies.last)
        XCTAssertEqual(supplied.status, "success")
        func position() -> EarnPosition? { store.holdings?.earn.first { $0.pool == market.pool && $0.asset == xlm && (Int64($0.supplied) ?? 0) > 0 } }
        await store.refreshHoldings()
        await store.refreshEarn()
        let whole = try XCTUnwrap(position().flatMap { Int64($0.supplied) })
        let now = try XCTUnwrap(store.earnMarkets.first { $0.id == market.id })
        let max = StellarTransferCheck.maximum(.toSpot, market: now, wallet: 0, supplied: whole)
        XCTAssertEqual(max, whole, "the pool has it free")
        // Max, as the sheet taps it; then a read of the position lands before Review, as Earn's and Home's polls do.
        let text = StellarFormat.plain(units: max, decimals: now.decimals)
        let tapped = StellarTransferCheck.wholePosition(.toSpot, market: now, units: max, text: text, supplied: whole)
        XCTAssertNotNil(tapped, "Max: the whole position")
        try await Task.sleep(for: .seconds(15))
        await store.refreshHoldings()
        let later = try XCTUnwrap(position().flatMap { Int64($0.supplied) })
        print("WP-32 live: supplied at Max \(whole), at Review \(later)") // the interest one read accrued, for the run's log
        XCTAssertGreaterThanOrEqual(later, whole)
        // Review, as the sheet fixes it.
        let review = StellarTransferCheck.review(.toSpot, market: now, amount: max, text: text, supplied: later, max: tapped)
        XCTAssertTrue(review.all, "Max's decision holds")
        let withdraw = try await store.earnPlan(deposit: false, market: review.market, amount: review.amount, all: review.all)
        XCTAssertEqual(withdraw.bindings.minimums, [xlm: max], "the least it brings: Max")
        let withdrawals = try await store.run(withdraw, reason: "Confirm Withdraw")
        let withdrawn = try XCTUnwrap(withdrawals.last)
        XCTAssertEqual(withdrawn.status, "success")
        await store.refreshHoldings()
        XCTAssertEqual(store.status(.earn), .read)
        XCTAssertNil(position(), "nothing stays in Earn: \(position()?.supplied ?? "") left supplied")

        // One activity item each, with its hash.
        await store.refreshActivity()
        let items = store.activity
        XCTAssertEqual(items.filter { $0.kind == "faucet" }.count, 1, "\(items.map(\.kind))")
        XCTAssertNotNil(items.first { $0.kind == "faucet" }?.hash)
        for (what, hash) in [("send", sent.hash), ("deposit", supplied.hash), ("withdrawal", withdrawn.hash)] {
            XCTAssertEqual(items.filter { $0.hash == hash }.count, 1, "\(what) \(hash)")
        }
    }

    /// A fresh account on the Lite server at `base`, set up as the app sets one up: a silent sign-in, the account (Friendbot
    /// on testnet) and Enable USDC; then its figures read. With `friendbot`, Friendbot makes the account first, as an
    /// imported wallet's is already there. Removed from this iPhone when the test ends.
    private func liveAccount(base: URL, friendbot: Bool = false) async throws -> (LiteSession, LiteStore, String) {
        let seed = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let address = try StellarSigner(seed: seed).address
        let activated = LiteSession.activatedKey(address)
        let signedOut = LiteSession.signedOutKey(address)
        addTeardownBlock {
            StellarKeychain.erase(account: address)
            UserDefaults.standard.removeObject(forKey: activated)
            UserDefaults.standard.removeObject(forKey: signedOut)
        }
        if friendbot {
            let (_, response) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: "https://friendbot.stellar.org/?addr=\(address)")))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "Friendbot")
        }
        let keys = GatedSeedKeyProvider(address: address, methodLabel: "Email & Password", network: "testnet", appLockApplies: { false },
                                        seed: { seed }, ownerCheck: StellarOwnerCheck(canAuthenticate: { true }, authenticate: { _ in true }))
        let session = LiteSession(env: LiteEnvironment(apiURL: base, pinned: .testnet, buildNumber: 1_000_000), stellarAddress: address, monad: nil,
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

    // MARK: - Sources

    /// The wallet sheets' sources (ios/DyorHQ/Lite/Wallet), read from this checkout.
    private func walletFolder() -> URL {
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { folder.deleteLastPathComponent() } // StellarWalletTests.swift → Tests → Internal → ios
        return folder.appendingPathComponent("DyorHQ/Lite/Wallet")
    }

    private func walletSources() throws -> [(name: String, text: String)] {
        let names = ["StellarReceiveSheet.swift", "StellarSendSheet.swift", "StellarTransferSheet.swift"]
        return try names.map { ($0, try String(contentsOf: walletFolder().appendingPathComponent($0), encoding: .utf8)) }
    }

    func testTheSheetsAreNoLongerSeamsAndHaveNoLockNoCashAndNoLegacyLook() throws {
        for (name, text) in try walletSources() {
            for gone in ["SEAM(", "LiteLegacyScreens", "LiteChrome", "liteStyle", "LiteStyle", "StellarLockedSheet", "StellarCashSheet",
                         "StellarCashTracker", "startCash", "SafariView", "Add cash", "Cash out", "unlock", "Unlock", "env.history"] {
                XCTAssertFalse(text.contains(gone), "\(name): \(gone)")
            }
            for line in text.components(separatedBy: "\n") where line.contains("UIPasteboard.general.string =") {
                XCTAssertTrue(line.contains("UIPasteboard.general.string = address.checksummed"), "\(name): \(line)")
            }
        }
        for gone in ["StellarCashSheet.swift", "StellarCashTracker.swift", "StellarLockedSheet.swift"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: walletFolder().appendingPathComponent(gone).path), gone)
        }
    }

    /// Stellar has no Bridge for now (owner, 2026-10-16; WP-48): no wallet sheet opens one or names it, Deposit included,
    /// and the wallet table keeps no bridge words.
    func testNoWalletSheetOpensABridge() throws {
        for (name, text) in try walletSources() {
            for gone in ["StellarBridgeView", "showBridge", "Bridge from Monad", "point.3.connected.trianglepath.dotted", "bridgeTo", ".bridge"] {
                XCTAssertFalse(text.contains(gone), "\(name): \(gone)")
            }
        }
        for key in try walletTable().keys {
            XCTAssertNil(key.range(of: "bridge", options: .caseInsensitive), key)
            XCTAssertNil(key.range(of: "from your Monad account"), key)
        }
    }

    /// What the server logs as the account's activity, one row with its transaction's hash each (`lite.tx_log`, served by
    /// /v1/activity): a send and a transfer are plans the review sheet runs once (`LiteStore.run`, one submitted step each),
    /// and Friendbot's claim is the one POST /v1/account/faucet, made only from its row, which waits while it runs.
    func testSendsTransfersAndTheFriendbotClaimGoThroughTheRoutesThatLogThem() throws {
        let sources = Dictionary(uniqueKeysWithValues: try walletSources().map { ($0.name, $0.text) })
        let send = try XCTUnwrap(sources["StellarSendSheet.swift"])
        let transfer = try XCTUnwrap(sources["StellarTransferSheet.swift"])
        let deposit = try XCTUnwrap(sources["StellarReceiveSheet.swift"])
        func count(_ text: String, _ needle: String) -> Int { text.components(separatedBy: needle).count - 1 }
        XCTAssertEqual(count(send, "store.sendPlan("), 1)
        XCTAssertEqual(count(send, "StellarConfirmationSheet("), 1)
        XCTAssertEqual(count(transfer, "store.earnPlan("), 1)
        XCTAssertEqual(count(transfer, "store.earnPlan(deposit: deposit, market: market, amount: review.amount, all: review.all, name: shown.code)"), 1)
        XCTAssertEqual(count(transfer, "StellarConfirmationSheet("), 1)
        for text in [send, transfer, deposit] { XCTAssertFalse(text.contains("store.run("), "the review sheet runs the plan, once") }
        XCTAssertEqual(count(deposit, "store.faucet()"), 1)
        XCTAssertTrue(deposit.contains(".disabled(claiming)"), "one claim at a time")
    }

    func testTheSendReviewBindsTheAddressAndMemoTyped() throws {
        let send = try XCTUnwrap(try walletSources().first { $0.name == "StellarSendSheet.swift" }).text
        XCTAssertTrue(send.contains("store.sendPlan(asset: review.asset.sendID, to: review.to.checksummed, amount: review.amount,"))
        XCTAssertTrue(send.contains("memo: review.memo?.value, memoType: review.memo?.kind.rawValue, spending: review.asset.spend)"),
                      "the cap is keyed by the asset the review shows")
        XCTAssertTrue(send.contains("StellarConfirmationSheet("), "the review is Stellar's review sheet, which shows the whole address bound")
    }

    /// Send's review is titled as Monad's SendSheet titles it, "Send %@" with the asset's code ("Send USDC"), by Monad's
    /// own key, translated in every language the app ships; the wallet table keeps no "Review Send".
    func testSendsReviewIsTitledAsMonads() throws {
        let send = try XCTUnwrap(try walletSources().first { $0.name == "StellarSendSheet.swift" }).text
        XCTAssertTrue(send.contains(#"title: "Send \(review.asset.code)","#))
        XCTAssertFalse(send.contains("Review Send"))
        XCTAssertNil(try walletTable()["Review Send"])

        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() } // StellarWalletTests.swift → Tests → Internal → ios
        let monad = try String(contentsOf: url.appendingPathComponent("DyorHQ/Profile/ProfileView.swift"), encoding: .utf8)
        XCTAssertTrue(monad.contains(#"ConfirmationSheet(title: "Send \(review.token.symbol)""#), "Monad's SendSheet")
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url.appendingPathComponent("DyorHQ/Resources/Localizable.xcstrings"))) as? [String: Any])
        let entry = try XCTUnwrap((catalog["strings"] as? [String: Any])?["Send %@"] as? [String: Any])
        let languages = try XCTUnwrap(entry["localizations"] as? [String: Any])
        XCTAssertEqual(Set(languages.keys), ["es", "fr", "ko", "zh-Hans"])
    }

    /// Profile › Wallet › Receive and Send open the wallet sheets Home opens (Monad's look, "Receive", Friendbot only for
    /// an account that exists), never DyorLite's deposit and withdraw sheets or its style.
    func testProfilesReceiveAndSendAreTheWalletSheets() throws {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() } // StellarWalletTests.swift → Tests → Internal → ios
        let profile = try String(contentsOf: url.appendingPathComponent("DyorHQ/Lite/StellarProfile.swift"), encoding: .utf8)
        let presenter = try XCTUnwrap(profile.components(separatedBy: "private struct StellarWalletSheetPresenter").last)
        XCTAssertTrue(presenter.contains("case .deposit: StellarReceiveSheet()"))
        XCTAssertTrue(presenter.contains("case .withdraw: StellarSendSheet()"))
        for gone in ["LiteDepositSheet", "LiteWithdrawSheet", "liteStyle"] {
            XCTAssertFalse(presenter.contains(gone), gone)
        }
        XCTAssertFalse(profile.contains("LiteDepositSheet") || profile.contains("LiteWithdrawSheet"))
    }

    /// The wallet sheets' string table (ios/Internal/Resources/StellarWallet.xcstrings), by key.
    private func walletTable() throws -> [String: Any] {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        url.appendPathComponent("Resources/StellarWallet.xcstrings")
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try XCTUnwrap(catalog["strings"] as? [String: Any])
    }

    func testTheWalletTableNeverSaysLiteOrPro() throws {
        let strings = try walletTable()
        XCTAssertFalse(strings.isEmpty)
        let words = try NSRegularExpression(pattern: #"\b(Lite|Pro)\b"#)
        for key in strings.keys {
            XCTAssertNil(words.firstMatch(in: key, range: NSRange(key.startIndex..., in: key)), key)
        }
    }
}
