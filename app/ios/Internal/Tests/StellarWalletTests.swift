// The Stellar wallet sheets (docs/DESIGN-stellar-parity.md §8.8; decisions 6 and 7): Deposit offers Friendbot's one claim
// on testnet only, to an account that exists (as Home's add-funds card does), and Enable USDC, never cash or a bridge; Send
// takes a G… or C… address (never an M… or a secret key, pasted without hidden characters), checks the recipient (a
// missing account takes XLM only, 1 XLM at least; an account without the trustline is blocked; a contract needs its
// acknowledgement and must exist), the memo and the amount (VoiceOver hears Available first), and ranks the assets as
// Monad's list does; Transfer's frozen, over-supplied and not-free problems, its shortfall and Blend's test USDC; each
// send, transfer and claim goes through the route that logs it once; and the sources hold no seam, no legacy screen, no
// lock, no cash and no bridge.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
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
             "firstFunding": {"needsXlm": false, "suggestXlm": "10000000", "starterSwap": null, "faucet": \(faucet ?? "null")},
             "view": "\(view)"}
            """)
    }

    private func config() throws -> LiteConfig {
        try decode(LiteConfig.self, """
            {"network": "testnet", "passphrase": "Test SDF Network ; September 2015", "rpcUrl": "http://127.0.0.1:9/rpc",
             "horizonUrl": "http://127.0.0.1:9/horizon", "activation": "friendbot", "sponsor": "\(stellar)",
             "assets": [{"id": "XLM", "code": "XLM", "name": "Stellar Lumens", "decimals": 7, "contract": "\(xlmContract)", "classic": "native", "note": null},
                        {"id": "USDC", "code": "USDC", "name": "USD Coin", "decimals": 7, "contract": "\(usdcContract)", "classic": "USDC:\(issuer)", "note": null}],
             "contracts": {"launchpad": null, "moments": null, "soroswapRouter": "C", "blendPools": []}, "allowlist": {},
             "bridge": {"routes": [], "monad": null}, "flags": {"enabled": true}, "minBuild": 1, "faucet": {"amount": "10000"}}
            """)
    }

    private func recipient(_ kind: String = "account", exists: Bool = true, trusts: Bool? = nil) throws -> StellarRecipient {
        try decode(StellarRecipient.self, #"{"kind": "\#(kind)", "exists": \#(exists), "trusts": \#(trusts.map { "\($0)" } ?? "null")}"#)
    }

    /// XLM ($12.30), an unverified classic asset ($50), a look-alike USDC ($100), USDC with nothing in it, a launch's coin
    /// ($0.37) and an unpriced coin.
    private func holdings() throws -> StellarHoldings {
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
        let coins = [launch(coin, symbol: "ECAT", value: 0.37), launch(unpriced, symbol: "NOPX", value: nil)]
        return try decode(StellarHoldings.self, """
            {"address": "\(stellar)", "exists": true, "asOf": "2026-10-16T09:41:00.000Z",
             "pricing": {"kind": "reference", "source": "Kraken", "network": "mainnet", "note": null}, "xlm": null,
             "spot": [\(rows.joined(separator: ","))], "earn": [], "launch": [\(coins.joined(separator: ","))],
             "moments": {"count": 0, "editions": []},
             "totals": {"spot": 162.3, "earn": 0, "launch": 0.37, "moments": 0, "total": 162.67, "complete": true},
             "change24h": {"usd": null, "pct": null, "complete": false},
             "parts": {"spot": "ok", "earn": "ok", "launch": "ok", "moments": "ok"}, "view": "owner"}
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
        XCTAssertEqual(count(transfer, "store.earnPlan(deposit: deposit, market: market, amount: amount)"), 1)
        XCTAssertEqual(count(transfer, "StellarConfirmationSheet("), 1)
        for text in [send, transfer, deposit] { XCTAssertFalse(text.contains("store.run("), "the review sheet runs the plan, once") }
        XCTAssertEqual(count(deposit, "store.faucet()"), 1)
        XCTAssertTrue(deposit.contains(".disabled(claiming)"), "one claim at a time")
    }

    func testTheSendReviewBindsTheAddressAndMemoTyped() throws {
        let send = try XCTUnwrap(try walletSources().first { $0.name == "StellarSendSheet.swift" }).text
        XCTAssertTrue(send.contains("store.sendPlan(asset: review.asset.sendID, to: review.to.checksummed, amount: review.amount,"))
        XCTAssertTrue(send.contains("memo: review.memo?.value, memoType: review.memo?.kind.rawValue)"))
        XCTAssertTrue(send.contains("StellarConfirmationSheet("), "the review is Stellar's review sheet, which shows the whole address bound")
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
