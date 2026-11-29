@testable import DyorLite
import StellarKit
import XCTest

/// The key providers (decision 6, §7.2): a passkey (phrase) account is never silent and asks for its passkey once per
/// signature; a seed account signs the sign-in with no prompt and asks the device owner once per action, whatever App Lock says;
/// showing the secret always asks; watch-only refuses everything; a run gives no signer once it has ended.
final class KeyProviderTests: XCTestCase {
    private let phrase = "illness spike retreat truth genius clock brain pass fit cave bargain toe"
    private let address = "GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6"
    private let challenge = "DyorHQ Lite sign-in\nNetwork: testnet\nAddress: G\nNonce: n0nce-xxxxxxxxxxxxxxxx\nIssued: 2026-10-14T09:41:00.000Z"

    func testAPhraseProviderAsksItsCeremonyOncePerSignature() async throws {
        let phrase = self.phrase
        let tally = Tally()
        let p = PhraseKeyProvider(address: address, methodLabel: "Test") { _ in
            tally.add("passkey")
            return phrase
        }
        XCTAssertFalse(p.signsInSilently)
        do {
            _ = try await p.signInSignature(for: challenge)
            XCTFail("a passkey account signed in without its passkey")
        } catch {
            XCTAssertEqual(error as? LiteSession.Failure, .needsPasskey)
        }
        let run = try await p.beginSigning(reason: "Confirm Swap")
        XCTAssertEqual(tally.prompts, 0, "beginning asks nothing")
        let first = try await run.signer(reason: "Enable USDC")
        let second = try await run.signer(reason: "Swap")
        XCTAssertEqual(first.address, address)
        XCTAssertEqual(second.address, address)
        XCTAssertEqual(tally.prompts, 1, "one ceremony for the whole plan: the second step signs with the same key")
        run.end()
        do {
            _ = try await run.signer(reason: "Swap")
            XCTFail("a signer after the run ended")
        } catch {
            XCTAssertEqual(error as? LiteSession.Failure, .cancelled)
        }
        XCTAssertEqual(tally.prompts, 1, "and no ceremony either")
        // Another action is another run, and asks again: nothing of the key outlives its run.
        let next = try await p.beginSigning(reason: "Confirm Send")
        _ = try await next.signer(reason: "Send")
        XCTAssertEqual(tally.prompts, 2)
        next.end()
    }

    func testAPhraseProviderRefusesAPhraseForAnotherAccount() async throws {
        let phrase = self.phrase
        let p = PhraseKeyProvider(address: "GA6HCMBLTZS5VYYBCATRBRZ3BZJMAFUDKYYF6AH6MVCMGWMRDNSWJPIH", methodLabel: "Test") { _ in phrase }
        let run = try await p.beginSigning(reason: "test")
        do {
            _ = try await run.signer(reason: "test")
            XCTFail("signed with the wrong account's phrase")
        } catch {
            XCTAssertEqual(error as? KeyError, .badMnemonic)
        }
    }

    @MainActor
    func testASeedProviderSignsTheSignInSilentlyAndAsksTheOwnerOncePerAction() async throws {
        let tally = Tally()
        let seed = TestAccount.seed
        let passcode = Setting(true)
        let p = StoredSeedKeyProvider(address: TestAccount.seedSigner.address, methodLabel: "Test", network: "testnet", seed: { tally.add("seedRead"); return seed },
                                      owner: LiteOwnerCheck(canAuthenticate: { passcode.value }, authenticate: { _ in tally.add("owner") }))
        XCTAssertTrue(p.signsInSilently)
        XCTAssertTrue(p.approvalAuthenticates)
        let signature = try await p.signInSignature(for: challenge)
        XCTAssertTrue(StellarSigner.verifyMessage(challenge, signature: signature, address: TestAccount.seedSigner.address), "a SEP-53 signature")
        XCTAssertEqual(tally("owner"), 0, "the sign-in never prompts")
        XCTAssertEqual(tally("seedRead"), 1)

        let run = try await p.beginSigning(reason: "Confirm Swap")
        XCTAssertEqual(tally("owner"), 1, "Face ID or the passcode once, at the start of the action")
        _ = try await run.signer(reason: "Enable USDC")
        _ = try await run.signer(reason: "Swap")
        XCTAssertEqual(tally("owner"), 1, "and never per step")
        XCTAssertEqual(tally("seedRead"), 3, "each step reads the seed for itself")
        run.end()

        // The next action asks again: nothing is kept between actions, and App Lock isn't read at all.
        _ = try await p.beginSigning(reason: "Confirm Send").signer(reason: "Send")
        XCTAssertEqual(tally("owner"), 2)

        // A phone with no passcode can't check its owner: the action signs on its Confirm, and the provider says so.
        passcode.value = false
        XCTAssertFalse(p.approvalAuthenticates)
        _ = try await p.beginSigning(reason: "Confirm Swap").signer(reason: "Swap")
        XCTAssertEqual(tally("owner"), 2, "no prompt to show")

        passcode.value = true
        let secret = try await p.revealSecret(reason: "Show your Stellar secret key")
        XCTAssertEqual(secret, TestAccount.seedSigner.secret)
        XCTAssertEqual(tally("owner"), 3, "showing the secret always asks")
    }

    func testASeedProviderWithoutItsSeedSignsNothing() async throws {
        let p = StoredSeedKeyProvider(address: TestAccount.seedSigner.address, methodLabel: "Test", network: "testnet", seed: { nil },
                                      owner: LiteOwnerCheck(canAuthenticate: { true }, authenticate: { _ in }))
        do {
            _ = try await p.signInSignature(for: challenge)
            XCTFail("signed without a seed")
        } catch {
            XCTAssertEqual(error as? KeyError, .badSeed)
        }
        let other = StoredSeedKeyProvider(address: TestAccount.passkeyAddress, methodLabel: "Test", network: "testnet", seed: { TestAccount.seed },
                                          owner: LiteOwnerCheck(canAuthenticate: { true }, authenticate: { _ in }))
        do {
            _ = try await other.beginSigning(reason: "x").signer(reason: "x")
            XCTFail("signed with another account's seed")
        } catch {
            XCTAssertEqual(error as? KeyError, .badSeed)
        }
    }

    func testWatchOnlyNeverSigns() async {
        let p = WatchOnlyKeyProvider(address: address)
        XCTAssertFalse(p.canSign)
        XCTAssertFalse(p.signsInSilently)
        do {
            _ = try await p.beginSigning(reason: "test")
            XCTFail()
        } catch {}
        do {
            _ = try await p.signInSignature(for: challenge)
            XCTFail()
        } catch {}
    }

    @MainActor
    func testLimitsMapAssetIdsToContracts() throws {
        let env = LiteEnvironment(apiURL: URL(string: "https://example.invalid/lite")!, buildNumber: 1)
        let store = LiteStore(env: env, backend: TestBackend(api: LiteAPI(baseURL: env.apiURL)), address: address, config: nil)
        // A coin's contract is capped by that contract, named as the screen named it.
        let coin = StrKey.contractID([UInt8](repeating: 41, count: 32))
        XCTAssertEqual(try store.limit(.token(contract: coin, code: "ECAT", decimals: 7), "10", step: "Send").limits, [coin: 10])
        // A classic asset is capped by its asset contract, the id the verifier counts by, and named by its own code.
        let classic = "QAT:\(address)"
        let sac = LiteStore.assetContract(classic, network: env.pinned.network)!
        let qat = try store.limit(.classic(classic), "10", step: "Send")
        XCTAssertEqual(qat.limits, [sac: 10])
        XCTAssertEqual(qat.names, [sac: LiteSpendName(code: "QAT", decimals: 7)])
        XCTAssertEqual(try store.limit(.classic("native"), "5", step: "Send").limits, [LiteStore.assetContract("native", network: env.pinned.network)!: 5])
        // Without config, an id names only what needs none: XLM, a pasted CODE:ISSUER, a contract.
        XCTAssertEqual(store.spendAsset(id: "XLM"), .classic("native"))
        XCTAssertEqual(store.spendAsset(id: classic), .classic(classic))
        XCTAssertNil(store.spendAsset(id: "USDC"))
        XCTAssertThrowsError(try store.limit(store.spendAsset(id: "USDC"), "10", step: "Send"))
    }

    func testTheEnvironmentPinsTheMediaBaseUntilTheHostSetsIt() {
        let env = LiteEnvironment(apiURL: URL(string: "http://127.0.0.1:9/lite")!, buildNumber: 1)
        XCTAssertEqual(env.mediaBase.absoluteString, "https://fmnjqrguvopusfufmirs.supabase.co/storage/v1/object/public/lite-media/")
        XCTAssertNil(env.renderBase)
    }

    /// The host's activity recorder takes settled actions; its tests make their own (§12.2).
    func testAHostCanMakeASettledAction() {
        let at = Date(timeIntervalSince1970: 1_791_970_860)
        let settled = LiteSettledAction(planId: "plan-1", kind: "swap", title: "Swap complete", body: "Swapped 10 XLM → 1.89 USDC", section: .spot,
                                        reference: "stellar:swap", hashes: [String(repeating: "a", count: 64)], at: at)
        XCTAssertEqual(settled.planId, "plan-1")
        XCTAssertEqual(settled.kind, "swap")
        XCTAssertEqual(settled.section, .spot)
        XCTAssertEqual(settled.reference, "stellar:swap")
        XCTAssertEqual(settled.at, at)
    }
}
