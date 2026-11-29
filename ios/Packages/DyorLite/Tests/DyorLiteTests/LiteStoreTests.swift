@testable import DyorLite
import StellarKit
import XCTest

/// `LiteStore`'s actions and reads (docs/DESIGN-stellar-parity.md §7.2): one approval per confirmed action (the device
/// owner once whatever App Lock says, or the passkey once for the plan), a plan that settles once from the store's own task whether or not
/// a view still watches it (LiteSettled), plans priced on the phone, Max from the account's own XLM figures, the
/// history parts of a passkey account in the public view, Friendbot's one claim, and a new coin's ticker.
@MainActor
final class LiteStoreTests: XCTestCase {
    private var server: FakeLite!
    private var backend: TestBackend!
    private var vault: MemoryVault!
    private var defaults: UserDefaults!
    /// The test's own defaults, removed after it.
    private var suite = ""
    private var tally: Tally!
    /// The sessions the tests made, kept alive as the app keeps its own (a store only holds its session weakly).
    private var sessions: [LiteSession] = []

    override func setUp() async throws {
        server = FakeLite()
        server.serve()
        backend = TestBackend(api: server.api())
        vault = MemoryVault()
        suite = "lite.store.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        tally = Tally()
    }

    override func tearDown() async throws {
        server.stop()
        defaults.removePersistentDomain(forName: suite)
        sessions = []
    }

    /// The build's pins: testnet's, unless a test pins its own before it makes its session.
    private var pinned: PinnedContracts = .testnet
    private var env: LiteEnvironment { LiteEnvironment(apiURL: server.base, pinned: pinned, buildNumber: 23) }

    /// A ready session for an account set up on this iPhone, with a live session saved.
    private func readySession(keys: LiteKeyProvider, setupKey: (@Sendable (String) async throws -> LiteSession.UnlockResult)? = nil,
                              saved: Bool = true) async throws -> (LiteSession, LiteStore) {
        defaults.set(true, forKey: LiteSession.activatedKey(keys.address))
        if saved { vault.save(server.issueSession(), account: keys.address, network: "testnet") }
        let session = LiteSession(env: env, stellarAddress: keys.address, keys: keys, setupKey: setupKey, backend: backend, vault: vault,
                                  defaults: defaults)
        sessions.append(session)
        await session.resumeAtLaunch()
        return (session, try XCTUnwrap(session.store))
    }

    /// A two-step swap (Enable USDC, then the swap), built by the fake server.
    private func swapAction(_ store: LiteStore) async throws -> PreparedAction {
        let quote = try await store.swapQuote(sell: "XLM", buy: "USDC", amount: 100_000_000, slippageBps: 100)
        return try await store.swapPlan(quote)
    }

    /// The override for a buy past the price-impact block goes to the build only while the setting is on, whatever the
    /// review asked: a review frozen before the user turned it off never sends it.
    func testTheOverrideIsSentOnlyWhileTheSettingIsOn() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: true, tally: tally))
        let quote = try await store.swapQuote(sell: "XLM", buy: "USDC", amount: 100_000_000, slippageBps: 100)
        func sent() -> String? {
            let build = server.seen.last { $0.path.hasSuffix("/v1/swap/build") }
            guard let body = build?.body, let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return "no build" }
            return (json["acceptHighImpact"] as? Bool).map { $0 ? "true" : "false" }
        }
        _ = try await store.swapPlan(quote, acceptHighImpact: true)
        XCTAssertNil(sent(), "the setting is off")
        defaults.set(true, forKey: LiteStore.highImpactOverrideKey)
        _ = try await store.swapPlan(quote, acceptHighImpact: true)
        XCTAssertEqual(sent(), "true", "on, and the review asked")
        _ = try await store.swapPlan(quote, acceptHighImpact: false)
        XCTAssertNil(sent(), "on, but the review didn't ask")
    }

    // MARK: - Signing runs

    func testASeedActionAsksTheOwnerOnceAndReadsTheSeedPerStep() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: true, tally: tally))
        let action = try await swapAction(store)
        XCTAssertEqual(action.plan.steps.count, 2)
        XCTAssertEqual(tally.prompts, 0, "building and pricing ask nothing")
        _ = try await store.run(action, reason: "Confirm Swap")
        XCTAssertEqual(tally("owner"), 1, "Face ID or the passcode once for the whole action")
        XCTAssertEqual(tally("seedRead"), 2, "each step's signature read the seed for itself")
        XCTAssertEqual(backend.signatures, 2)
    }

    func testOnAPhoneWithNoPasscodeAnActionSignsOnItsConfirmAndTheStoreSaysSo() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        XCTAssertFalse(store.approvalAuthenticates, "the screens show the review and wait for Confirm")
        _ = try await store.run(try await swapAction(store), reason: "Confirm Swap")
        XCTAssertEqual(tally.prompts, 0)
        XCTAssertEqual(backend.signatures, 2)
    }

    func testTheStoreSaysWhetherAnActionsApprovalAuthenticates() async throws {
        let (_, seed) = try await readySession(keys: TestAccount.seedKeys(tally: tally))
        XCTAssertTrue(seed.approvalAuthenticates, "a seed account with a passcode: Face ID or the passcode")
        let (_, passkey) = try await readySession(keys: TestAccount.passkeyKeys(tally: tally))
        XCTAssertTrue(passkey.approvalAuthenticates, "a passkey account: its passkey")
        let (_, watched) = try await readySession(keys: WatchOnlyKeyProvider(address: TestAccount.seedSigner.address))
        XCTAssertFalse(watched.approvalAuthenticates, "a watched account signs nothing")
    }

    func testAPasskeyActionAsksThePasskeyOnceForItsWholePlanAndNotTheOwner() async throws {
        let (_, store) = try await readySession(keys: TestAccount.passkeyKeys(tally: tally))
        _ = try await store.run(try await swapAction(store), reason: "Confirm Swap")
        XCTAssertEqual(tally("passkey"), 1, "one passkey prompt for the action, however many steps it signs")
        XCTAssertEqual(tally("owner"), 0)
    }

    func testEachActionIsItsOwnApprovalWithNoKeyKeptBetween() async throws {
        let (_, store) = try await readySession(keys: TestAccount.passkeyKeys(tally: tally))
        _ = try await store.run(try await swapAction(store), reason: "Confirm Swap")
        _ = try await store.run(try await swapAction(store), reason: "Confirm Swap")
        XCTAssertEqual(tally("passkey"), 2, "the second action asks again: nothing was kept from the first")
        XCTAssertEqual(backend.signatures, 4)
    }

    func testAnApprovalCoversThePlansStepsOnceAndEndsAtTheLast() async throws {
        let keys = RecordingKeys(address: TestAccount.seedSigner.address)
        let (session, store) = try await readySession(keys: keys)
        let action = try await swapAction(store)
        let approval = try await session.approve(action.plan, reason: "Confirm Swap")
        XCTAssertEqual(approval.signatures, 2)
        _ = try await approval.signer(reason: "Enable USDC").signHash([UInt8](repeating: 1, count: 32))
        XCTAssertFalse(keys.runEnded)
        let last = try await approval.signer(reason: "Swap")
        XCTAssertFalse(keys.runEnded, "handed out, not yet signed")
        _ = try await last.signHash([UInt8](repeating: 2, count: 32))
        XCTAssertTrue(keys.runEnded, "the provider's run ends at the plan's last signature")
        do {
            _ = try await approval.signer(reason: "One more")
            XCTFail("a signature beyond the plan")
        } catch {
            XCTAssertEqual(LiteSession.failure(for: error), .cancelled)
        }
        _ = try await store.run(action, reason: "Confirm Swap")
        XCTAssertTrue(keys.runEnded, "the store's run ended its own approval too")
    }

    // MARK: - When an approval lets its key go

    /// A Privy account's run (`RemoteKeyProvider`): its signers refuse once the run ended, so the approval must end the run
    /// after the plan's last signature, never when that signer is handed out. A one-step and a two-step plan both make
    /// every signature, and the run ends right after the last.
    func testAPrivyActionMakesEverySignatureAndEndsItsRunRightAfterTheLast() async throws {
        let inner = RemoteKeyProvider(signer: TestAccount.seedSigner, methodLabel: "Google",
                                      owner: LiteOwnerCheck(canAuthenticate: { true }, authenticate: { [tally] _ in tally!.add("owner") }))
        let keys = EventKeys(inner)
        let (_, store) = try await readySession(keys: keys)
        _ = try await store.run(try await store.enablePlan(asset: FakeLite.circleUSDC), reason: "Enable USDC")
        XCTAssertEqual(keys.events, ["sign", "end"], "one step: signed, then the run ends")
        keys.reset()
        _ = try await store.run(try await swapAction(store), reason: "Confirm Swap")
        XCTAssertEqual(keys.events, ["sign", "sign", "end"], "two steps: both signed, then the run ends")
        XCTAssertEqual(backend.signatures, 3)
        XCTAssertEqual(tally("owner"), 2, "Face ID once per action")
    }

    /// The same timing for a seed account's run and a passkey account's: the key goes right after the last signature.
    func testSeedAndPasskeyRunsEndRightAfterTheLastSignature() async throws {
        for inner in [TestAccount.seedKeys(tally: tally) as LiteKeyProvider, TestAccount.passkeyKeys(tally: tally)] {
            let keys = EventKeys(inner)
            let (_, store) = try await readySession(keys: keys)
            _ = try await store.run(try await swapAction(store), reason: "Confirm Swap")
            XCTAssertEqual(keys.events, ["sign", "sign", "end"], inner.methodLabel)
        }
    }

    /// Backgrounded mid-plan past the grace: the step already signed went on, and the next is refused rather than signed
    /// with no prompt when the app comes back (a passkey account's key went with the approval).
    func testGoingToTheBackgroundEndsAnActionsApprovalAfterItsGrace() async throws {
        let (session, store) = try await readySession(keys: TestAccount.passkeyKeys(tally: tally))
        session.backgroundGrace = .milliseconds(100)
        backend.stepPause = 0.6
        // The first step is on the network, not confirmed yet, when the app leaves: it goes on and reads its outcome.
        backend.sendPause = 0.3
        let action = try await swapAction(store)
        let run = Task { try await store.run(action, reason: "Confirm Swap") }
        await waitUntil { self.backend.signatures == 1 }
        session.appDidEnterBackground()
        do {
            _ = try await run.value
            XCTFail("the second step was signed after the background")
        } catch {
            XCTAssertEqual(LiteSession.failure(for: error), .cancelled)
        }
        XCTAssertEqual(backend.signatures, 1, "the first step, signed before, went on; the second wasn't signed")
        XCTAssertEqual(backend.confirmed, [action.plan.steps[0].id], "the step in flight still reached its outcome")
        XCTAssertEqual(tally("passkey"), 1)
    }

    /// iOS runs no timer while the app is suspended: back past the grace, the action's approval ends on return, before
    /// its next step is signed, though its timer never ran.
    func testComingBackPastTheGraceEndsTheApprovalThoughItsTimerNeverRan() async throws {
        let (session, store) = try await readySession(keys: TestAccount.passkeyKeys(tally: tally))
        session.backgroundGrace = .seconds(30)
        let start = Date()
        session.now = { start }
        backend.stepPause = 0.4
        let action = try await swapAction(store)
        let run = Task { try await store.run(action, reason: "Confirm Swap") }
        await waitUntil { self.backend.signatures == 1 }
        session.appDidEnterBackground()
        // Ten minutes away, by the clock; the 30 s timer has had no time to run.
        session.now = { start.addingTimeInterval(600) }
        session.appDidBecomeActive()
        do {
            _ = try await run.value
            XCTFail("the second step was signed with no prompt after ten minutes away")
        } catch {
            XCTAssertEqual(LiteSession.failure(for: error), .cancelled)
        }
        XCTAssertEqual(backend.signatures, 1)
        XCTAssertEqual(tally("passkey"), 1)
    }

    /// The signing runs off the main actor: a run that resumes before the main actor hears the app came back reaches its
    /// next signature first. Every signature reads the background clock itself, so past the grace that step is refused
    /// with no prompt, though neither the grace's timer nor the return ran.
    func testARunThatResumesBeforeTheReturnIsHeardSignsNothingPastTheGrace() async throws {
        let (session, store) = try await readySession(keys: TestAccount.passkeyKeys(tally: tally))
        session.backgroundGrace = .seconds(30)
        let start = Date()
        session.now = { start }
        backend.stepPause = 0.4
        let action = try await swapAction(store)
        let run = Task { try await store.run(action, reason: "Confirm Swap") }
        await waitUntil { self.backend.signatures == 1 }
        session.appDidEnterBackground()
        // Ten minutes away, by the clock; neither the 30 s timer nor appDidBecomeActive has run.
        session.now = { start.addingTimeInterval(600) }
        do {
            _ = try await run.value
            XCTFail("the second step was signed after ten minutes away")
        } catch {
            XCTAssertEqual(LiteSession.failure(for: error), .cancelled)
        }
        XCTAssertEqual(backend.signatures, 1)
        XCTAssertEqual(tally("passkey"), 1)
    }

    /// An action's approval ends right after its last signature: the provider's run (and a passkey account's key with
    /// it) lets go while the second step is still on its way to confirming, not when the run settles, and not before the
    /// first step's.
    func testAnActionsApprovalEndsRightAfterItsLastSignature() async throws {
        let log = EventLog()
        let (_, store) = try await readySession(keys: EndLoggingKeys(inner: TestAccount.passkeyKeys(tally: tally), log: log))
        backend.log = log
        backend.sendPause = 0.1
        let action = try await swapAction(store)
        _ = try await store.run(action, reason: "Confirm Swap")
        XCTAssertEqual(backend.signatures, 2)
        let (first, last) = (action.plan.steps[0].id, action.plan.steps[1].id)
        XCTAssertEqual(backend.confirmed, [first, last])
        let end = try XCTUnwrap(log.index("end"), "\(log.entries)")
        XCTAssertGreaterThan(end, try XCTUnwrap(log.index("confirmed:\(first)")), "not at the first step: \(log.entries)")
        XCTAssertLessThan(end, try XCTUnwrap(log.index("confirmed:\(last)")), "at the last signature, before it confirmed: \(log.entries)")
        XCTAssertEqual(log.entries.filter { $0 == "end" }.count, 1)
        XCTAssertEqual(tally("passkey"), 1)
    }

    /// Signing out ends an action's approval under way: its next step signs nothing.
    func testSigningOutEndsAnActionsApproval() async throws {
        let (session, store) = try await readySession(keys: TestAccount.passkeyKeys(tally: tally))
        backend.stepPause = 0.4
        let action = try await swapAction(store)
        let run = Task { try await store.run(action, reason: "Confirm Swap") }
        await waitUntil { self.backend.signatures == 1 }
        await session.signOut()
        do {
            _ = try await run.value
            XCTFail("the second step was signed after the sign-out")
        } catch {
            XCTAssertEqual(LiteSession.failure(for: error), .cancelled)
        }
        XCTAssertEqual(backend.signatures, 1)
    }

    /// Back within the grace: the action goes on under its approval, with no new prompt, though it runs on past the
    /// grace's timer.
    func testComingBackWithinTheGraceKeepsTheApproval() async throws {
        let (session, store) = try await readySession(keys: TestAccount.passkeyKeys(tally: tally))
        session.backgroundGrace = .milliseconds(100)
        backend.stepPause = 0.6
        let action = try await swapAction(store)
        let run = Task { try await store.run(action, reason: "Confirm Swap") }
        await waitUntil { self.backend.signatures == 1 }
        session.appDidEnterBackground()
        session.appDidBecomeActive()
        _ = try await run.value
        XCTAssertEqual(backend.signatures, 2)
        XCTAssertEqual(tally("passkey"), 1)
    }

    func testACancelledPromptSendsNothingAndTheRunEnds() async throws {
        let keys = StoredSeedKeyProvider(address: TestAccount.seedSigner.address, methodLabel: "Test", network: "testnet", seed: { TestAccount.seed },
                                         owner: LiteOwnerCheck(canAuthenticate: { true }, authenticate: { _ in throw LiteSession.Failure.cancelled }))
        let (_, store) = try await readySession(keys: keys)
        do {
            _ = try await store.run(try await swapAction(store), reason: "Confirm Swap")
            XCTFail("signed past a cancelled prompt")
        } catch {
            XCTAssertEqual(error as? LiteSession.Failure, .cancelled)
        }
        XCTAssertEqual(backend.plans, [], "nothing was sent")
    }

    func testARunEndsItsSigningRun() async throws {
        let run = SeedSigningRun(address: TestAccount.seedSigner.address, seed: { TestAccount.seed })
        _ = try await run.signer(reason: "step")
        run.end()
        do {
            _ = try await run.signer(reason: "step")
            XCTFail("a signer after the run ended")
        } catch {}
    }

    // MARK: - Settled once (LiteSettled)

    func testAPlanSettlesOnceWithItsSectionAndReference() async throws {
        let (session, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        var settled: [LiteSettledAction] = []
        session.onSettled = { settled.append($0) }
        let action = try await swapAction(store)
        let results = try await store.run(action, reason: "Confirm Swap")
        _ = try await store.run(action, reason: "Confirm Swap")
        XCTAssertEqual(settled.count, 1, "once per plan, however often it is run")
        let first = try XCTUnwrap(settled.first)
        XCTAssertEqual(first.planId, action.id)
        XCTAssertEqual(first.kind, "swap")
        XCTAssertEqual(first.section, .spot)
        XCTAssertEqual(first.reference, "stellar:swap")
        XCTAssertEqual(first.hashes, results.map(\.hash))
        XCTAssertEqual(first.title, tr("Swap complete"))
        XCTAssertTrue(first.body.contains("XLM") && first.body.contains("USDC"), first.body)
    }

    func testAPlanSettlesWithNoViewWatching() async throws {
        let (session, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        var settled = 0
        session.onSettled = { _ in settled += 1 }
        backend.stepPause = 0.2
        let action = try await swapAction(store)
        // The sheet that confirmed it goes away at once: its task is cancelled.
        let sheet = Task { try await store.run(action, reason: "Confirm Swap") }
        sheet.cancel()
        await waitUntil { settled == 1 }
        XCTAssertEqual(settled, 1, "the store's own task saw the plan through")
    }

    // MARK: - Prepared actions

    func testAnActionIsPricedOnThePhone() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        let action = try await swapAction(store)
        // Enable USDC, then the swap: the user's, each at its ceiling, with the new trustline's reserve
        // (DESIGN-stellar-native §2.4).
        XCTAssertEqual(action.fees.userMax, 410_000)
        XCTAssertEqual(action.fees.newReserves, 1)
        XCTAssertFalse(action.fees.paidByDyorHQ, "nothing here says DyorHQ pays")
        XCTAssertFalse(action.fees.sponsorVerified)
        XCTAssertEqual(StellarFeeSummary(action.fees).value, .pricedAsSigned)
        XCTAssertEqual(action.section, .spot)
        XCTAssertEqual(action.title(of: action.plan.steps[1]), action.titles["s2"])
        XCTAssertEqual(action.spends, ["XLM"], "what a shortfall on the network names")
    }

    /// What a plan may enable is the phone's, not the server's (TxVerifier.enables): a swap the token it buys, Add token
    /// the token tapped, a send nothing at all.
    func testEachActionBindsWhatItMayEnable() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(tally: tally))
        let swap = try await swapAction(store)
        XCTAssertEqual(swap.bindings.minimums.count, 1)
        XCTAssertEqual(swap.bindings.enables, Set(swap.bindings.minimums.keys), "only the token bought")
        let usdc = try XCTUnwrap(LiteStore.assetContract(FakeLite.circleUSDC, network: .testnet))
        let enable = try await store.enablePlan(asset: FakeLite.circleUSDC)
        XCTAssertEqual(enable.bindings.enables, [usdc], "only the token the user chose")
        XCTAssertEqual(PlanBindings(destination: .confirmed(to: TestAccount.passkeyAddress, memo: nil)).enables, [], "a send enables nothing")
        XCTAssertEqual(PlanBindings.none.enables, [], "nor does anything that doesn't say")
        XCTAssertEqual(PlanBindings(enabling: [PlanBindings.anyAsset]).enables, [], "no plan is unbound")
    }

    /// A screen that needs its own account read to have gone through reads `accountReadAt`: a failed account read leaves
    /// it as it was, though a holdings read landing alongside moves `updatedAt`.
    func testOnlyASuccessfulAccountReadMovesTheAccountsReadTime() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        await store.refreshAccount()
        let read = try XCTUnwrap(store.accountReadAt)
        try await Task.sleep(for: .milliseconds(10))

        server.update { $0.offline.insert("/v1/account") }
        async let account: Void = store.refreshAccount()
        async let holdings: Void = store.refreshHoldings()
        _ = await (account, holdings)
        XCTAssertEqual(store.accountReadAt, read, "the failed account read left it as it was")
        XCTAssertGreaterThan(try XCTUnwrap(store.updatedAt), read, "while the holdings read moved updatedAt")
        XCTAssertEqual(store.status(.spot), .read)

        server.update { $0.offline.remove("/v1/account") }
        await store.refreshAccount()
        XCTAssertGreaterThan(try XCTUnwrap(store.accountReadAt), read, "the next account read that goes through moves it")
    }

    /// An account read asked before a screen's own, landing after it, counts at the time it was asked: with the
    /// screen's read failed, the screen sees that its read hasn't gone through.
    func testAnEarlierAccountReadLandingLaterCountsAtTheTimeItWasAsked() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))

        // Another caller's read, asked first, answered slowly; the screen's own read fails.
        server.update { $0.slow["/v1/account"] = 0.4 }
        let earlier = Task { await store.refreshAccount() }
        try await Task.sleep(for: .milliseconds(100))
        server.update {
            $0.slow = [:]
            $0.offline.insert("/v1/account")
        }
        let started = Date()
        await store.refreshAccount()
        await earlier.value
        XCTAssertLessThan(try XCTUnwrap(store.accountReadAt), started, "the earlier read isn't the screen's own")
    }

    /// A read asked earlier that lands after a later one's: its older account isn't adopted over the later one, and the
    /// read time stays the later read's.
    func testAnEarlierAccountReadLandingAfterALaterOneIsntAdopted() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        let usdc = { store.account?.balances.contains { $0.code == "USDC" && $0.enabled } ?? false }
        server.update { $0.usdc = false }
        await store.refreshAccount()
        let older = try XCTUnwrap(store.account)
        server.update { $0.usdc = true }
        await store.refreshAccount()
        let newer = try XCTUnwrap(store.account)
        XCTAssertTrue(usdc())

        let earlier = Date()
        let later = earlier.addingTimeInterval(1)
        store.adopt(account: newer, askedAt: later)
        store.adopt(account: older, askedAt: earlier)
        XCTAssertTrue(usdc(), "the earlier read's older account wasn't adopted")
        XCTAssertEqual(store.accountReadAt, later)
        store.adopt(account: older, askedAt: later.addingTimeInterval(1))
        XCTAssertFalse(usdc(), "a read asked later is adopted")
    }

    /// The Enable review names the issuer from the account's balances (`/v1/account`); the plan binds the asset by the
    /// registry's id (`/v1/config`). Testnet pins two USDC-coded assets: when the review's isn't the id's, nothing is
    /// built or signed.
    func testAnEnableOfAnotherAssetThanTheReviewShowsIsRefused() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        let usdc = try XCTUnwrap(LiteStore.assetContract(FakeLite.circleUSDC, network: .testnet))
        let shown = try await store.enablePlan(asset: "USDC", shown: FakeLite.circleUSDC)
        XCTAssertEqual(shown.bindings.enables, [usdc])
        let plans = server.paths.filter { $0.contains("/v1/account/trust") }.count
        do {
            _ = try await store.enablePlan(asset: "USDC", shown: FakeLite.blendClassic)
            XCTFail("enabled Circle's USDC under a review that names Blend's")
        } catch {
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Enable USDC", reason: "the asset shown isn't the one this enables"))
        }
        XCTAssertEqual(server.paths.filter { $0.contains("/v1/account/trust") }.count, plans, "nothing was asked of the server")
    }

    /// The phone used to file a swap of any contract outside the registry under Launch while the server files it as
    /// a swap. A swap is a launch's only when one side is a coin the store
    /// read as a launch's, as the server's launches list decides.
    func testASwapIsALaunchsOnlyWhenASideIsACoinTheStoreReadAsALaunchs() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        let otherToken = "CCFEDXIDE4Q4FDPWQKVXQE4JEEDK2NPYNNVEYZEJGUKIKBRJHUSX2PGG"
        let ecat = "CBGQQP6JNUGWZAJVCWUAEEKIY7IR3PUBSKCYIZLE3DHVLLKRPYI33X2V"
        XCTAssertFalse(store.isLaunchToken(otherToken), "another token's contract")
        XCTAssertFalse(store.isLaunchToken("XLM"))
        XCTAssertFalse(store.isLaunchToken(try XCTUnwrap(store.asset("USDC")?.contract)))
        await store.refreshLaunches(sort: "new")
        XCTAssertTrue(store.isLaunchToken(ecat), "a launch's coin the store read")
        XCTAssertFalse(store.isLaunchToken(otherToken))
    }

    /// Reviewer: a curve trade of a coin the store hadn't read asked for its page with its candles, the page's slowest
    /// read on the hosted API, only to learn the coin's quote asset. It asks for the page alone.
    func testATradeReadsItsCoinsQuoteAssetFromThePageWithoutItsCandles() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        let token = "CBGQQP6JNUGWZAJVCWUAEEKIY7IR3PUBSKCYIZLE3DHVLLKRPYI33X2V"
        let fake: FakeLite = server
        StubServer.handle(host: fake.host) { request in
            switch (request.method, request.path) {
            case ("GET", "/v1/launches/\(token)"): return (200, FakeLite.fixture("launch"))
            case ("POST", "/v1/launches/build"): return (200, Data(FakeLite.plan(id: "sell", steps: [("s1", "launch_sell", "Sell", 400_000)]).utf8))
            default: return fake.answer(request)
            }
        }
        let action = try await store.launchTradePlan(token: token, buy: false, amount: 1_000_000_000, minOut: 1)
        XCTAssertEqual(fake.seen.filter { $0.path == "/v1/launches/\(token)" }.map(\.route), ["/v1/launches/\(token)"], "the page alone, once")
        XCTAssertEqual(action.bindings, PlanBindings(minimums: ["CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC": 1], classes: [.classic, .launchTrade, .restore],
                                                     ops: [.changeTrust]),
                       "its quote asset, XLM, from the page")
    }

    // MARK: - What a plan may spend

    /// A config whose EURC entry names the contract of another asset the account holds (USDC's), the server's own plans
    /// moving that asset: the cap is keyed by the contract the phone derives from the asset on screen, so neither a
    /// dispersal nor a send of "EURC" is ever prepared, by id or by the screen's classic.
    private func eurcMappedToUSDC() async throws -> LiteStore {
        let contract = StrKey.contractID([UInt8](repeating: 9, count: 32))
        pinned = PinnedContracts(network: .testnet, sponsor: PinnedContracts.testnet.sponsor, launchTokenWasmHash: "",
                                 roles: PinnedContracts.testnet.roles.merging(["disperse": [contract]]) { $1 }, setupAsset: "", feePolicy: .standard)
        let fake: FakeLite = server
        let usdcContract = "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA"
        StubServer.handle(host: fake.host) { request in
            switch (request.method, request.path) {
            case ("GET", "/v1/config"):
                // The compromised config: EURC (its issuer's own classic) mapped to USDC's contract.
                var config = try! JSONSerialization.jsonObject(with: FakeLite.config()) as! [String: Any]
                var assets = config["assets"] as! [[String: Any]]
                assets.append(["id": "EURC", "code": "EURC", "name": "Euro Coin", "decimals": 7, "contract": usdcContract,
                               "classic": Self.eurc, "note": NSNull()])
                config["assets"] = assets
                return (200, try! JSONSerialization.data(withJSONObject: config))
            case ("POST", "/v1/disperse"): return (200, FakeLite.fixture("plan-disperse"))
            case ("POST", "/v1/send"): return (200, FakeLite.fixture("plan-send"))
            default: return fake.answer(request)
            }
        }
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        XCTAssertEqual(store.asset("EURC")?.contract, usdcContract, "the config the store holds maps EURC to USDC's contract")
        return store
    }

    private static let eurc = "EURC:\(StrKey.accountID([UInt8](repeating: 31, count: 32)))"

    private func threeRecipients() -> DisperseList {
        var list = DisperseList()
        list.add(address: StrKey.accountID([UInt8](repeating: 21, count: 32)), amount: 125_000_000)
        list.add(address: StrKey.contractID([UInt8](repeating: 24, count: 32)), amount: 30_000_000)
        list.add(address: StrKey.accountID([UInt8](repeating: 21, count: 32)), amount: 5_000_000)
        return list
    }

    /// Fails before the fix: the cap was the config's contract for "EURC" (USDC's), so a plan moving USDC was prepared,
    /// for a dispersal and for a send. The send carries the fixture's memo, so nothing but the asset can refuse it.
    func testAConfigThatMapsAnAssetToAnothersContractGetsNoPlanByID() async throws {
        let store = try await eurcMappedToUSDC()
        do {
            _ = try await store.dispersePlan(asset: "EURC", list: threeRecipients())
            XCTFail("a dispersal moving USDC was prepared for EURC")
        } catch let failure as PlanRunner.Failure {
            guard case .refused(_, let reason) = failure else { return XCTFail("\(failure)") }
            XCTAssertEqual(reason, "the asset you spend can't be checked")
        }
        do {
            _ = try await store.sendPlan(asset: "EURC", to: "GCRUXQPSZ5FJCMOQXCLEAWYD5AQ265VPQPG66IMLPCGC7RJ4XTOTIFDY", amount: 125_000_000,
                                         memo: "invoice 42", memoType: "text")
            XCTFail("a send moving USDC was prepared for EURC")
        } catch let failure as PlanRunner.Failure {
            guard case .refused(_, let reason) = failure else { return XCTFail("\(failure)") }
            XCTAssertEqual(reason, "the asset you spend can't be checked")
        }
    }

    func testAConfigThatMapsAnAssetToAnothersContractGetsNoPlanForTheAssetOnScreen() async throws {
        let store = try await eurcMappedToUSDC()
        let usdcContract = "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA"
        do {
            _ = try await store.dispersePlan(asset: "EURC", list: threeRecipients(), spending: .classic(Self.eurc))
            XCTFail("a dispersal moving USDC was prepared for EURC")
        } catch let failure as PlanRunner.Failure {
            XCTAssertEqual(failure, .overLimit(asset: usdcContract), "refused before the review: the plan moves another asset")
        }
        do {
            _ = try await store.sendPlan(asset: "EURC", to: "GCRUXQPSZ5FJCMOQXCLEAWYD5AQ265VPQPG66IMLPCGC7RJ4XTOTIFDY", amount: 125_000_000, memo: nil,
                                         spending: .classic(Self.eurc))
            XCTFail("a send moving USDC was prepared for EURC")
        } catch let failure as PlanRunner.Failure {
            XCTAssertEqual(failure, .overLimit(asset: usdcContract))
        }
        // USDC on screen, by Circle's classic: its own contract is the cap's key, and the review names it from that value.
        let action = try await store.dispersePlan(asset: "USDC", list: threeRecipients(), spending: .classic(FakeLite.circleUSDC))
        XCTAssertEqual(action.limits, [usdcContract: 160_000_000])
        XCTAssertEqual(action.spendNames, [usdcContract: LiteSpendName(code: "USDC", decimals: 7)])
        let send = try await store.sendPlan(asset: "USDC", to: "GCRUXQPSZ5FJCMOQXCLEAWYD5AQ265VPQPG66IMLPCGC7RJ4XTOTIFDY", amount: 125_000_000,
                                            memo: "invoice 42", memoType: "text", spending: .classic(FakeLite.circleUSDC))
        XCTAssertEqual(send.limits, [usdcContract: 125_000_000])
        // A token on screen by its contract is keyed by that contract alone.
        let coin = StrKey.contractID([UInt8](repeating: 41, count: 32))
        XCTAssertEqual(LiteSpendAsset.token(contract: coin, code: "ECAT", decimals: 7).key(network: .testnet)?.contract, coin)
        XCTAssertNil(LiteSpendAsset.classic("USDC:G").key(network: .testnet), "a classic form that names no asset")
        XCTAssertNil(LiteSpendAsset.token(contract: "USDC", code: "USDC", decimals: 7).key(network: .testnet))
    }

    /// Fails before the fix: a server answering a dispersal with a plan of no steps had it reviewed, and run, and
    /// settled as "Sent … to 3 recipients".
    func testADispersalPlanWithNoStepsIsNeverPrepared() async throws {
        let store = try await eurcMappedToUSDC()
        let fake: FakeLite = server
        StubServer.handle(host: fake.host) { request in
            if request.path == "/v1/disperse" {
                return (200, Data(#"{"planId":"empty","kind":"disperse","expiresAt":"2099-01-01T00:00:00.000Z","steps":[]}"#.utf8))
            }
            return fake.answer(request)
        }
        do {
            _ = try await store.dispersePlan(asset: "USDC", list: threeRecipients(), spending: .classic(FakeLite.circleUSDC))
            XCTFail("an empty plan was prepared")
        } catch let failure as PlanRunner.Failure {
            guard case .refused = failure else { return XCTFail("\(failure)") }
        }
    }

    /// The registry's ids name a classic asset only when its contract is pinned and its code is the registry's.
    func testAnIDNamesTheAssetThePinsKnow() async throws {
        let store = try await eurcMappedToUSDC()
        XCTAssertEqual(store.spendAsset(id: "XLM"), .classic("native"))
        XCTAssertEqual(store.spendAsset(id: "USDC"), .classic(FakeLite.circleUSDC))
        XCTAssertNil(store.spendAsset(id: "EURC"), "its classic's contract isn't pinned")
        XCTAssertEqual(store.spendAsset(id: "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA"), .classic(FakeLite.circleUSDC))
        XCTAssertEqual(store.spendAsset(id: Self.eurc), .classic(Self.eurc), "a pasted CODE:ISSUER is what it says")
        XCTAssertEqual(store.contract("EURC"), PlanBindings.anyAsset, "a swap never binds a minimum to a config's word")
    }

    /// The amounts a review shows and signs are read at the asset's own decimals: 7 for a classic asset, whatever the
    /// list was read at.
    func testADispersalAtOtherDecimalsThanTheAssetsIsRefused() async throws {
        let store = try await eurcMappedToUSDC()
        var list = DisperseList(decimals: 9)
        list.add(address: StrKey.accountID([UInt8](repeating: 21, count: 32)), amount: 1_000_000_000)
        do {
            _ = try await store.dispersePlan(asset: "USDC", list: list, spending: .classic(FakeLite.circleUSDC))
            XCTFail("a list read at 9 decimals was planned for USDC")
        } catch is PlanRunner.Failure {}
    }

    /// A coin the account could hold, which the build doesn't pin: what a server could map an Earn market's or a launch's
    /// quote asset to.
    private static let unpinnedCoin = StrKey.contractID([UInt8](repeating: 77, count: 32))
    private static let xlmContract = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"
    private static let usdcContract = "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA"

    /// Fails before the change: a deposit's cap and a withdrawal's minimum were keyed by the market's contract as the
    /// server sent it, so a "USDC" market mapped to XLM's contract, or to a token the build doesn't pin, got a plan
    /// moving that token. The market's asset must be one the build pins, by the code and decimals the screen shows.
    func testAnEarnMarketMappedToAnotherContractGetsNoPlan() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        server.forget()
        for asset in [Self.xlmContract, Self.unpinnedCoin] {
            for deposit in [true, false] {
                do {
                    _ = try await store.earnPlan(deposit: deposit, market: try earnMarket(asset: asset, code: "USDC"), amount: 50_000_000)
                    XCTFail("a \(deposit ? "deposit" : "withdrawal") of \(asset) was prepared for a USDC market")
                } catch let failure as PlanRunner.Failure {
                    guard case .refused = failure else { return XCTFail("\(failure)") }
                }
            }
        }
        XCTAssertFalse(server.paths.contains("POST /v1/earn/build"), "refused before the server builds anything")
        // Circle's USDC, as the build pins it: the cap and the review's name come from that value.
        let deposit = try await store.earnPlan(deposit: true, market: try earnMarket(asset: Self.usdcContract, code: "USDC"), amount: 50_000_000)
        XCTAssertEqual(deposit.limits, [Self.usdcContract: 50_000_000])
        XCTAssertEqual(deposit.spendNames, [Self.usdcContract: LiteSpendName(code: "USDC", decimals: 7)])
        let withdraw = try await store.earnPlan(deposit: false, market: try earnMarket(asset: Self.usdcContract, code: "USDC"), amount: 50_000_000)
        XCTAssertEqual(withdraw.bindings, PlanBindings(minimums: [Self.usdcContract: 50_000_000], classes: [.classic, .earnWithdraw, .restore], ops: [.changeTrust]))
        // What the reviews name the asset by (`pinnedName`): the pins' value, and nothing for a contract they don't hold.
        XCTAssertEqual(store.pinnedName(Self.usdcContract), LiteSpendName(code: "USDC", decimals: 7))
        XCTAssertEqual(store.pinnedName(Self.xlmContract), LiteSpendName(code: "XLM", decimals: 7))
        XCTAssertNil(store.pinnedName(Self.unpinnedCoin))
    }

    /// Fails before the change: a curve buy's cap and a sale's minimum were keyed by the quote the launch read named, so
    /// a launch whose quote the server mapped to another token got a plan spending it. The quote must be one the build
    /// pins; the review names it from that value.
    func testALaunchTradeWhoseQuoteIsMappedToAnotherContractGetsNoPlan() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        let token = "CBGQQP6JNUGWZAJVCWUAEEKIY7IR3PUBSKCYIZLE3DHVLLKRPYI33X2V"
        var page = try XCTUnwrap(JSONSerialization.jsonObject(with: FakeLite.fixture("launch")) as? [String: Any])
        var launch = try XCTUnwrap(page["launch"] as? [String: Any])
        launch["quote"] = Self.unpinnedCoin
        page["launch"] = launch
        let mapped = try JSONSerialization.data(withJSONObject: page)
        let fake: FakeLite = server
        StubServer.handle(host: fake.host) { request in
            switch (request.method, request.path) {
            case ("GET", "/v1/launches/\(token)"): return (200, mapped)
            case ("POST", "/v1/launches/build"): return (200, Data(FakeLite.plan(id: "buy", steps: [("s1", "launch_buy", "Buy", 400_000)]).utf8))
            default: return fake.answer(request)
            }
        }
        for buy in [true, false] {
            do {
                _ = try await store.launchTradePlan(token: token, buy: buy, amount: 1_000_000_000, minOut: 1)
                XCTFail("a \(buy ? "buy" : "sale") was prepared with a quote the build doesn't pin")
            } catch let failure as PlanRunner.Failure {
                guard case .refused = failure else { return XCTFail("\(failure)") }
            }
        }
        XCTAssertFalse(fake.paths.contains("POST /v1/launches/build"), "refused before the server builds anything")
    }

    /// Fails before the change: a create's developer buy was capped by `form.quote` as the config mapped it, or by the
    /// contract itself, so a quote the build doesn't pin got a plan spending it.
    func testALaunchCreateWithAQuoteTheBuildDoesntPinGetsNoPlan() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        server.forget()
        let form = StellarLaunchForm(name: "E Cat", symbol: "ECAT", quote: Self.unpinnedCoin, creatorFeeBps: 0, developerBuy: 10_000_000, minOut: 1)
        do {
            _ = try await store.launchCreatePlan(form, image: nil)
            XCTFail("a create spending a token the build doesn't pin was prepared")
        } catch let failure as PlanRunner.Failure {
            guard case .refused = failure else { return XCTFail("\(failure)") }
        }
        XCTAssertEqual(server.paths, [], "nothing uploaded, written or built")
    }

    // MARK: - Disperse

    /// A dispersal is prepared for the list the user built and bound to it: the review confirms every recipient and
    /// amount once, the limit is the list's total, and a plan that pays another list is refused before it is shown.
    func testADispersalIsPreparedForItsListAndBoundToIt() async throws {
        // plan-disperse.json calls the Disperse contract its test deployment has: this build pins that one.
        let contract = StrKey.contractID([UInt8](repeating: 9, count: 32))
        pinned = PinnedContracts(network: .testnet, sponsor: PinnedContracts.testnet.sponsor, launchTokenWasmHash: "",
                                 roles: PinnedContracts.testnet.roles.merging(["disperse": [contract]]) { $1 }, setupAsset: "", feePolicy: .standard)
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        let fake: FakeLite = server
        StubServer.handle(host: fake.host) { request in
            switch (request.method, request.path) {
            case ("POST", "/v1/disperse"): return (200, FakeLite.fixture("plan-disperse"))
            case ("POST", "/v1/disperse/check"): return (200, FakeLite.fixture("disperse-check"))
            default: return fake.answer(request)
            }
        }
        let friend = StrKey.accountID([UInt8](repeating: 21, count: 32)), vault = StrKey.contractID([UInt8](repeating: 24, count: 32))
        var list = DisperseList()
        list.add(address: friend, amount: 125_000_000)
        list.add(address: vault, amount: 30_000_000)
        list.add(address: friend, amount: 5_000_000)
        let action = try await store.dispersePlan(asset: "USDC", list: list)
        XCTAssertEqual(action.bindings, PlanBindings(destination: .confirmedList(list.payouts), classes: [.disperse, .restore]), "Disperse's batches only")
        let spent = try XCTUnwrap(action.plan.steps.first?.intent?.spend.keys.first)
        XCTAssertEqual(action.limits, [spent: 160_000_000], "the list's total, of the asset the plan spends")
        XCTAssertEqual([action.section, LiteSection.spot], [.spot, .spot])
        XCTAssertEqual(action.reference, "stellar:disperse")
        XCTAssertEqual(action.summary, .disperse(total: 160_000_000, code: "USDC", count: 3, decimals: 7))
        XCTAssertEqual(action.title(of: try XCTUnwrap(action.plan.steps.first)), "Send 16 USDC to 3 recipients")
        // What the server was asked: the asset, and each recipient with its amount in base units, in the list's order.
        struct Asked: Decodable { let asset: String; let payouts: [Intent.Payout] }
        let asked = try JSONDecoder().decode(Asked.self, from: try XCTUnwrap(fake.seen.last { $0.path == "/v1/disperse" }?.body))
        XCTAssertEqual(asked.asset, "USDC")
        XCTAssertEqual(asked.payouts, list.payouts)
        // A plan that pays other amounts than the list's is never shown for review.
        var other = list
        other.setAmount(other.recipients[0].id, 1)
        do {
            _ = try await store.dispersePlan(asset: "USDC", list: other)
            XCTFail("a plan for another list was prepared")
        } catch let failure as PlanRunner.Failure {
            XCTAssertEqual(failure, .destinationNotConfirmed(step: "Send to 3 recipients"))
        }
        // A list with an amount still to enter isn't sent to the server at all.
        let before = fake.seen.filter { $0.path == "/v1/disperse" }.count
        var unfinished = list
        unfinished.add(address: StrKey.accountID([UInt8](repeating: 22, count: 32)), amount: nil)
        do {
            _ = try await store.dispersePlan(asset: "USDC", list: unfinished)
            XCTFail("a list without every amount was planned")
        } catch is PlanRunner.Failure {}
        XCTAssertEqual(fake.seen.filter { $0.path == "/v1/disperse" }.count, before)
        // The recipients' check, by address, each address asked once.
        let checks = try await store.disperseCheck(asset: "USDC", recipients: [friend, vault, friend])
        struct Checked: Decodable { let asset: String; let recipients: [String] }
        let checked = try JSONDecoder().decode(Checked.self, from: try XCTUnwrap(fake.seen.last { $0.path == "/v1/disperse/check" }?.body))
        XCTAssertEqual(checked.recipients, [friend, vault])
        XCTAssertEqual(checks[friend]?.trusts, true)
        XCTAssertEqual(checks[vault]?.kind, "contract")
        let none = try await store.disperseCheck(asset: "USDC", recipients: [])
        XCTAssertTrue(none.isEmpty)
    }

    // MARK: - An asset as the screen named it

    /// Blend's testnet pool's market for `asset`.
    private func earnMarket(asset: String, code: String) throws -> EarnMarket {
        try JSONDecoder().decode(EarnMarket.self, from: Data("""
            {"pool":"CAKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBJRD5","poolName":"Blend TestnetV2","asset":"\(asset)","code":"\(code)",
             "decimals":7,"supplyApy":0.031,"borrowApy":0.05,"utilization":0.6,"totalSupplied":1000,"note":null,"poolStatus":"active"}
            """.utf8))
    }

    /// Blend's test USDC, which the registry holds unlisted under Circle's code, has the name the screen gave it in every
    /// word its Earn plan says: each step's title, and so each passkey prompt, the notification, and what a shortfall on
    /// the network names. Words only: the limits and the minimum are the plan's own, by contract.
    func testAnEarnPlanNamesBlendsTestUSDCAsTheScreenDid() async throws {
        server.update { $0.blendTestUSDC = true }
        let prompts: Tally = tally
        let keys = PhraseKeyProvider(address: TestAccount.passkeyAddress, methodLabel: "Passkey") { reason in
            prompts.add("reason:\(reason)")
            return TestAccount.phrase
        }
        let (session, store) = try await readySession(keys: keys)
        var settled: [LiteSettledAction] = []
        session.onSettled = { settled.append($0) }
        let busdc = FakeLite.blendUSDC
        let market = try earnMarket(asset: busdc, code: "USDC")

        let withdraw = try await store.earnPlan(deposit: false, market: market, amount: 50_000_000, all: true, name: "Blend test USDC")
        XCTAssertEqual(withdraw.plan.steps.map(withdraw.title(of:)), ["Enable Blend test USDC", "Withdraw 5 Blend test USDC from Earn"])
        XCTAssertEqual(withdraw.bindings, PlanBindings(minimums: [busdc: 50_000_000], classes: [.classic, .earnWithdraw, .restore], ops: [.changeTrust]),
                       "the minimum, by contract, as without a name")
        _ = try await store.run(withdraw, reason: "Confirm Withdraw")
        XCTAssertEqual(prompts("reason:Enable Blend test USDC"), 1, "the action's one passkey prompt, named for its first step")
        XCTAssertEqual(prompts("reason:Withdraw 5 Blend test USDC from Earn"), 0, "the second step signs with the same key")
        XCTAssertEqual(settled.map(\.body), ["5 Blend test USDC · Blend"], "the notification")

        let deposit = try await store.earnPlan(deposit: true, market: market, amount: 50_000_000, name: "Blend test USDC")
        XCTAssertEqual(deposit.plan.steps.map(deposit.title(of:)), ["Deposit 5 Blend test USDC to earn"])
        XCTAssertEqual(deposit.limits, [busdc: 50_000_000])
        XCTAssertEqual(deposit.spends, ["Blend test USDC"], "what a shortfall on the network names")
    }

    /// A screen never renames an asset the registry lists or doesn't say it doesn't list, and an Earn plan given no name
    /// says the market's code (Earn's own review names Blend's test USDC by it).
    func testAnEarnPlanKeepsTheCodeOfAListedAssetAndOfOneNotNamed() async throws {
        server.update { $0.blendTestUSDC = true }
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        let usdc = try XCTUnwrap(store.asset("USDC")?.contract)
        let circle = try await store.earnPlan(deposit: true, market: try earnMarket(asset: usdc, code: "USDC"), amount: 50_000_000, name: "Blend test USDC")
        XCTAssertEqual(circle.plan.steps.map(circle.title(of:)), ["Deposit 5 USDC to earn"], "Circle's USDC")
        XCTAssertEqual(circle.names, [:])
        XCTAssertEqual(circle.spends, ["USDC"])
        let unnamed = try await store.earnPlan(deposit: true, market: try earnMarket(asset: FakeLite.blendUSDC, code: "USDC"), amount: 50_000_000)
        XCTAssertEqual(unnamed.plan.steps.map(unnamed.title(of:)), ["Deposit 5 USDC to earn"])
        XCTAssertEqual(unnamed.names, [:])
    }

    /// A step the server built gives its asset by code alone (earn.ts: "asset": "USDC" for Blend's test USDC): its title
    /// takes the name the screen gave it, and with none, the code.
    func testABuiltStepsTitleNamesItsAssetAsTheScreenDid() throws {
        let built = try JSONDecoder().decode(PlanView.self, from: Data("""
            {"planId":"p","kind":"earn_deposit","expiresAt":"2030-01-01T00:00:00.000Z","steps":[
             {"id":"s1","label":"Deposit to Earn","status":"pending","intent":{"kind":"earn_deposit","summary":"Deposit 5 USDC to earn","spend":{},
              "display":{"asset":"USDC","amount":"50000000","pool":"Blend TestnetV2"}}}]}
            """.utf8))
        let unbuilt = try JSONDecoder().decode(PlanView.self, from: Data(FakeLite.plan(id: "p", steps: [("s1", "blend_submit_deposit", "Deposit to Earn", 500_000)]).utf8))
        let fees = try PlanFees(plan: unbuilt, pinned: .testnet)
        func action(_ names: [String: String]) -> PreparedAction {
            PreparedAction(plan: built, limits: [:], title: "Deposit", titles: [:], section: .earn, reference: nil, fees: fees,
                           summary: .earn(deposit: true, amount: 50_000_000, code: "USDC"), names: names)
        }
        XCTAssertEqual(action(["USDC": "Blend test USDC"]).title(of: built.steps[0]), "Deposit 5 Blend test USDC to earn")
        XCTAssertEqual(action(["XLM": "Stellar Lumens"]).title(of: built.steps[0]), "Deposit 5 USDC to earn", "another asset's name")
        XCTAssertEqual(action([:]).title(of: built.steps[0]), "Deposit 5 USDC to earn")
    }

    // MARK: - What the user confirmed besides the spends (PlanBindings)

    /// A starter swap DyorHQ pays for may go out through the quote's SDEX route when its picked route's fee-bump doesn't
    /// fit (plans.ts): that step alone is bound to the lesser of the two minimums the quote showed, and only where the
    /// phone's own facts make the swap a starter. The quote's `eligible` decides nothing: on testnet, or for any other
    /// swap, every step keeps the picked route's minimum.
    func testAStarterSwapIsBoundToTheLesserOfItsRoutesMinimums() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        let usdc = try XCTUnwrap(store.asset("USDC")?.contract)
        func quote(starter: Bool) throws -> SwapQuote {
            let json = #"""
            {"quoteId":"q1","sell":"USDC","buy":"XLM","amountIn":"30000000","slippageBps":100,
             "best":{"venue":"soroswap","amountOut":"200000000","path":[],"minOut":"198000000"},"alternatives":[],"expiresAt":"2030-01-01T00:00:00.000Z",
             "routes":[{"venue":"soroswap","amountOut":"200000000","minOut":"198000000","priceImpactBps":10,"path":[],"best":true},
                       {"venue":"sdex","amountOut":"150000000","minOut":"148500000","priceImpactBps":10,"path":[],"best":false}],
             "needsEnable":[],"starterSwap":{"eligible":\#(starter),"reason":null}}
            """#
            return try JSONDecoder().decode(SwapQuote.self, from: Data(json.utf8))
        }
        let xlm = try XCTUnwrap(LiteStore.assetContract("native", network: .testnet))
        let flagged = try await store.swapPlan(try quote(starter: true), selling: .classic(FakeLite.circleUSDC), buying: .classic("native"))
        XCTAssertEqual(flagged.bindings.minimums, [xlm: 198_000_000], "testnet: the picked route's minimum, whatever the quote says")
        XCTAssertNil(flagged.bindings.starterMinimums, "the quote's word lowers nothing")
        let own = try await store.swapPlan(try quote(starter: false), selling: .classic(FakeLite.circleUSDC), buying: .classic("native"))
        XCTAssertEqual(own.bindings.minimums, [xlm: 198_000_000], "a swap of the user's own keeps its route's")
        XCTAssertNil(own.bindings.starterMinimums)
        _ = usdc

        // The phone's own facts: mainnet, the pinned USDC sold for XLM, the account's spendable XLM below the pinned
        // threshold. Any one missing, and no step is a starter.
        let mainnetUSDC = AssetContract.id(.credit(code: "USDC", issuer: "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN"), network: .mainnet)
        let mainnetXLM = AssetContract.id(.native, network: .mainnet)
        let t = PinnedContracts.testnet
        func pins(network: StellarNetwork, setupAsset: String) -> PinnedContracts {
            PinnedContracts(network: network, sponsor: t.sponsor, launchTokenWasmHash: t.launchTokenWasmHash, roles: t.roles, setupAsset: setupAsset,
                            feePolicy: t.feePolicy)
        }
        let mainnet = pins(network: .mainnet, setupAsset: mainnetUSDC)
        XCTAssertEqual(mainnet.feePolicy.starterThreshold, 500_000, "pinned from networks.ts")
        XCTAssertTrue(LiteStore.isStarterSwap(sold: mainnetUSDC, bought: mainnetXLM, spendable: 499_999, pinned: mainnet))
        XCTAssertFalse(LiteStore.isStarterSwap(sold: mainnetUSDC, bought: mainnetXLM, spendable: 500_000, pinned: mainnet), "has XLM")
        XCTAssertFalse(LiteStore.isStarterSwap(sold: mainnetUSDC, bought: mainnetXLM, spendable: nil, pinned: mainnet), "unread")
        XCTAssertFalse(LiteStore.isStarterSwap(sold: mainnetXLM, bought: mainnetUSDC, spendable: 0, pinned: mainnet), "buys USDC")
        XCTAssertFalse(LiteStore.isStarterSwap(sold: AssetContract.id(.credit(code: "EURC", issuer: "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN"), network: .mainnet),
                                               bought: mainnetXLM, spendable: 0, pinned: mainnet), "sells another asset")
        let testnetUSDC = AssetContract.id(.credit(code: "USDC", issuer: "GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5"), network: .testnet)
        XCTAssertFalse(LiteStore.isStarterSwap(sold: testnetUSDC, bought: xlm, spendable: 0, pinned: pins(network: .testnet, setupAsset: testnetUSDC)), "testnet")
    }

    /// Whether a mainnet swap is a starter is read from the account's own ledger entry through the pinned RPC
    /// (`LiteBackend.reserve(of:)`), never from the server's account view: a server that says the account is short of
    /// XLM makes no swap a starter, and the RPC is asked only when the pinned facts already hold.
    func testTheStarterReadsTheAccountsOwnEntryNeverTheServersView() async throws {
        let mainnetUSDC = AssetContract.id(.credit(code: "USDC", issuer: "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN"), network: .mainnet)
        let mainnetXLM = AssetContract.id(.native, network: .mainnet)
        let t = PinnedContracts.testnet
        let mainnet = PinnedContracts(network: .mainnet, sponsor: t.sponsor, launchTokenWasmHash: t.launchTokenWasmHash, roles: t.roles,
                                      setupAsset: mainnetUSDC, feePolicy: t.feePolicy)
        XCTAssertEqual(mainnet.feePolicy.baseReserve, 5_000_000, "pinned from networks.ts")
        let env = LiteEnvironment(apiURL: URL(string: "https://lite.invalid/")!, pinned: mainnet, buildNumber: 1)
        let backend = TestBackend(api: LiteAPI(baseURL: env.apiURL))
        let address = "GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH"
        let store = LiteStore(env: env, backend: backend, address: address, config: nil)
        // The server's account view: 1.1 XLM, nothing spendable.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: FakeLite.fixture("account")) as? [String: Any])
        json["xlm"] = ["balance": "11000000", "minBalance": "15000000", "sellingLiabilities": "0", "spendable": "0", "baseReserve": "5000000",
                       "reserves": ["base": 2, "subentries": 1, "sponsoring": 0, "sponsored": 0]]
        store.adopt(account: try JSONDecoder().decode(AccountView.self, from: JSONSerialization.data(withJSONObject: json)))
        // The account's own entry, as the pinned RPC reads it: 300 XLM.
        backend.reserves[address] = XLMReserve(balance: 3_000_000_000, baseReserve: 5_000_000, subentries: 1)
        let lied = await store.isStarterSwap(sold: mainnetUSDC, bought: mainnetXLM)
        XCTAssertFalse(lied, "the server's understated balance makes no starter")
        // The entry itself short of XLM: a starter.
        backend.reserves[address] = XLMReserve(balance: 15_400_000, baseReserve: 5_000_000, subentries: 1)
        let short = await store.isStarterSwap(sold: mainnetUSDC, bought: mainnetXLM)
        XCTAssertTrue(short)
        // No entry read (the RPC knows no such account): no starter.
        backend.reserves[address] = nil
        let missing = await store.isStarterSwap(sold: mainnetUSDC, bought: mainnetXLM)
        XCTAssertFalse(missing)
        // A read that fails (the RPC down, or an entry the parser refuses), with the entry short of XLM: no starter.
        backend.reserves[address] = XLMReserve(balance: 15_400_000, baseReserve: 5_000_000, subentries: 1)
        backend.reserveFails = true
        let failed = await store.isStarterSwap(sold: mainnetUSDC, bought: mainnetXLM)
        XCTAssertFalse(failed, "a failed read means no starter")
        backend.reserveFails = false
        XCTAssertEqual(backend.accountReads, 4)
        // Another swap asks the RPC nothing.
        let other = await store.isStarterSwap(sold: mainnetXLM, bought: mainnetUSDC)
        XCTAssertFalse(other)
        XCTAssertEqual(backend.accountReads, 4, "the pinned facts decide first")
    }

    func testASwapBindsTheMinimumItsQuoteShowedAndTheRunIsHeldToIt() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        let action = try await swapAction(store)
        let usdc = try XCTUnwrap(store.asset("USDC")?.contract)
        XCTAssertEqual(action.bindings, PlanBindings(minimums: [usdc: 18_843_341], classes: [.classic, .swap, .restore], ops: [.changeTrust]),
                       "the quote's 18.938032 USDC less its 0.5%, and the steps of a Soroswap swap only: no SDEX path payment")
        _ = try await store.run(action, reason: "Confirm Swap")
        XCTAssertEqual(backend.lastBindings, action.bindings)
        // By venue: an SDEX swap calls no contract (no restore) and holds the path payment; a router's swap neither.
        XCTAssertEqual(LiteStore.swapClasses(venue: "sdex"), [.classic])
        XCTAssertEqual(LiteStore.swapOps(venue: "sdex"), [.changeTrust, .pathPaymentStrictSend])
        XCTAssertEqual(LiteStore.swapClasses(venue: "aquarius"), [.classic, .aquarius, .restore])
        XCTAssertEqual(LiteStore.swapOps(venue: "aquarius"), [.changeTrust])
    }

    func testTheAssetASwapBuysIsWorkedOutOnThePhone() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        let pinned = PinnedContracts.testnet.contracts("token")
        XCTAssertEqual(store.contract("USDC"), "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA")
        XCTAssertTrue(pinned.contains(store.contract("USDC")) && pinned.contains(store.contract("XLM")), "the build's pinned token contracts")
        let issuer = "GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5"
        XCTAssertEqual(store.contract("EURC:\(issuer)"), AssetContract.id(.credit(code: "EURC", issuer: issuer), network: .testnet))
        XCTAssertEqual(LiteStore.assetContract("native", network: .testnet), AssetContract.id(.native, network: .testnet))
        XCTAssertEqual(store.contract("not an asset"), PlanBindings.anyAsset)
        // A quote whose bought asset can't be worked out is never built into a swap.
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: FakeLite.fixture("swap-quote")) as? [String: Any])
        json["buy"] = "not an asset"
        let quote = try JSONDecoder().decode(SwapQuote.self, from: JSONSerialization.data(withJSONObject: json))
        do {
            _ = try await store.swapPlan(quote)
            XCTFail("a swap into an asset the phone can't check")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .refused(step: "Swap", reason: "the asset you buy can't be checked"))
        }
    }

    func testAClassicAssetsContractNeedsAStellarAssetCode() async throws {
        let issuer = "GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5"
        // Stellar's asset codes: 1 to 12 ASCII letters or digits.
        for code in ["E", "EURC", "eurc", "AQUA2", "ABCDEFGHIJ12"] {
            XCTAssertEqual(LiteStore.assetContract("\(code):\(issuer)", network: .testnet),
                           AssetContract.id(.credit(code: code, issuer: issuer), network: .testnet), code)
        }
        // Anything else names no asset, and never reaches AssetContract.id, which can't write a code over 12 bytes: seven
        // two-byte letters are 14.
        for code in ["ÉÉÉÉÉÉÉ", "ÉURC", "€URC", "１２３", "EU-C", "EU RC", "", "ABCDEFGHIJKLM", "EURC:"] {
            XCTAssertNil(LiteStore.assetContract("\(code):\(issuer)", network: .testnet), code)
        }
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        XCTAssertEqual(store.contract("ÉÉÉÉÉÉÉ:\(issuer)"), PlanBindings.anyAsset)
    }

    func testASwapsMinimumIsTheQuotesNeverLessAndNeverNothing() throws {
        XCTAssertEqual(try LiteStore.swapMinimum(quoted: "18938032", minOut: "18843341", slippageBps: 50), 18_843_341)
        XCTAssertEqual(try LiteStore.swapMinimum(quoted: "18938032", minOut: "1", slippageBps: 50), 18_843_341,
                       "a route minimum below the quote less its slippage")
        XCTAssertEqual(try LiteStore.swapMinimum(quoted: "18938032", minOut: nil, slippageBps: 50), 18_843_341)
        XCTAssertEqual(try LiteStore.swapMinimum(quoted: String(Int64.max), minOut: nil, slippageBps: 100), Int64.max / 100 * 99 + Int64.max % 100 * 99 / 100)
        XCTAssertThrowsError(try LiteStore.swapMinimum(quoted: "0", minOut: "0", slippageBps: 50))
    }

    func testASendsMemoIsBoundAsTheServerBindsIt() {
        XCTAssertNil(LiteStore.boundMemo(nil, type: nil))
        XCTAssertNil(LiteStore.boundMemo("", type: "text"))
        XCTAssertEqual(LiteStore.boundMemo("hello", type: nil), Intent.Memo(type: "text", value: "hello"))
        XCTAssertEqual(LiteStore.boundMemo("00042", type: "id"), Intent.Memo(type: "id", value: "42"))
        let hex = String(repeating: "ab", count: 32)
        XCTAssertEqual(LiteStore.boundMemo(hex.uppercased(), type: "hash"), Intent.Memo(type: "hash", value: hex))
        XCTAssertEqual(LiteStore.boundMemo(Data(repeating: 0xab, count: 32).base64EncodedString(), type: "hash"), Intent.Memo(type: "hash", value: hex))
    }

    func testABuiltSendToAnotherAddressOrMemoIsRefusedBeforeTheReview() throws {
        let me = TestAccount.seedSigner.address
        let friend = "GCFIRY65OQE7DFP5KLNS2PF2LVZMUZYJX4OZIEQ36N2IQANUB5XVYOJR"
        let lookalike = "GDWUSKGGFDI4FRXK5EBTRECZSVQSSWJHHJOGH6JWG3AUMFFMQ435DIAG"
        // The send built: its payment, and its intent naming what it pays.
        func plan(to: String, memo: String?) throws -> PlanView {
            let memoJSON = memo.map { #","memo":{"type":"id","value":"\#($0)"}"# } ?? ""
            let xdr = TestEnvelope.payment(from: me, to: to, stroops: 10_000_000, memoID: memo.flatMap { UInt64($0) })
            let json = #"{"planId":"p","kind":"payment","expiresAt":"2026-10-15T14:47:36.511Z","steps":[{"id":"s1","label":"Send","status":"built","xdr":"\#(xdr)","#
                + #""intent":{"kind":"payment","summary":"Send 1 XLM","spend":{"XLM":"10000000"},"to":"\#(to)"\#(memoJSON)},"#
                + #""stepKind":"payment","maxFee":"100","feePayer":"user","reserveDelta":0}]}"#
            return try JSONDecoder().decode(PlanView.self, from: Data(json.utf8))
        }
        let typed = PlanBindings(destination: .confirmed(to: friend, memo: Intent.Memo(type: "id", value: "42")), classes: [.classic], ops: [.payment, .createAccount])
        XCTAssertNoThrow(try LiteStore.checkBuilt(plan(to: friend, memo: "42"), bindings: typed, user: me, pinned: .testnet))
        for (other, memo) in [(lookalike, "42"), (friend, "43"), (friend, nil)] as [(String, String?)] {
            XCTAssertThrowsError(try LiteStore.checkBuilt(plan(to: other, memo: memo), bindings: typed, user: me, pinned: .testnet)) { error in
                XCTAssertEqual(error as? PlanRunner.Failure, .destinationNotConfirmed(step: "Send"))
            }
        }
        // Nothing typed: a step may pay only the user.
        XCTAssertThrowsError(try LiteStore.checkBuilt(plan(to: friend, memo: nil), bindings: PlanBindings(classes: [.classic], ops: [.payment]), user: me, pinned: .testnet))
    }

    /// A plan built in full is held at the review to the calls the action must make (`PlanBindings.Check.finish`), as the
    /// run's end would hold it: one whose steps never make a required call is refused before the review.
    func testABuiltPlanThatNeverMakesARequiredCallIsRefusedBeforeTheReview() throws {
        let me = TestAccount.seedSigner.address
        let friend = "GCFIRY65OQE7DFP5KLNS2PF2LVZMUZYJX4OZIEQ36N2IQANUB5XVYOJR"
        let xdr = TestEnvelope.payment(from: me, to: friend, stroops: 10_000_000)
        let json = #"{"planId":"p","kind":"payment","expiresAt":"2026-10-15T14:47:36.511Z","steps":[{"id":"s1","label":"Send","status":"built","xdr":"\#(xdr)","#
            + #""intent":{"kind":"payment","summary":"Send 1 XLM","spend":{"XLM":"10000000"},"to":"\#(friend)"},"stepKind":"payment","maxFee":"100","feePayer":"user","reserveDelta":0}]}"#
        let plan = try JSONDecoder().decode(PlanView.self, from: Data(json.utf8))
        func bindings(required: Bool) -> PlanBindings {
            PlanBindings(destination: .confirmed(to: friend, memo: nil), classes: [.classic, .token], ops: [.payment],
                         calls: [PlanBindings.Call(role: "token", fn: "transfer", args: [0: me, 1: friend], required: required)])
        }
        XCTAssertThrowsError(try LiteStore.checkBuilt(plan, bindings: bindings(required: true), user: me, pinned: .testnet)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Send", reason: PlanBindings.callMissing))
        }
        XCTAssertNoThrow(try LiteStore.checkBuilt(plan, bindings: bindings(required: false), user: me, pinned: .testnet), "a call not required")
    }

    /// Testnet has no user fee ceilings: a step far above mainnet's swap ceiling is priced for the review, never refused
    /// for its fee. With ceilings (a mainnet policy), the same step is refused before the review.
    func testAStepAboveMainnetsCapIsPricedOnTestnetAndRefusedWithCeilings() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        let plan = try JSONDecoder().decode(PlanView.self, from: Data(FakeLite.plan(id: "p", steps: [("s1", "swap_soroswap", "Swap", 40_000_000)], payer: "user").utf8))
        XCTAssertFalse(store.feeCeilings)
        let action = try store.prepare(plan, limits: [:], classes: [.classic, .swap, .restore], ops: [.changeTrust], title: "Swap", section: .spot, reference: nil,
                                       summary: .swap(amountIn: 1, sell: "XLM", buy: "USDC", quotedOut: 1))
        XCTAssertEqual(action.fees.maxFee("s1"), 40_000_000)
        XCTAssertThrowsError(try PlanFees(plan: plan, pinned: Self.mainnetPins))
    }

    /// Testnet's pins with mainnet's swap and classic ceilings (networks.ts MAINNET_USER_CAPS).
    nonisolated static var mainnetPins: PinnedContracts {
        let t = PinnedContracts.testnet
        return PinnedContracts(network: t.network, sponsor: t.sponsor, launchTokenWasmHash: t.launchTokenWasmHash, roles: t.roles, setupAsset: t.setupAsset,
                               feePolicy: mainnetPolicy)
    }

    nonisolated static var mainnetPolicy: FeePolicy {
        FeePolicy(maxFee: 6_000_000, maxInclusionFeePerOp: 10_000, caps: [
            .classic: FeeCap(maxFee: 20_000, maxResourceFee: 0), .swap: FeeCap(maxFee: 1_240_000, maxResourceFee: 1_230_000),
            .launchTrade: FeeCap(maxFee: 4_790_000, maxResourceFee: 4_780_000), .disperse: FeeCap(maxFee: 590_000, maxResourceFee: 580_000),
        ], planMaxFee: 12_000_000, activationMaxFee: 100_000)
    }

    func testANewCoinIsReferencedByWhatItsTransactionReturned() throws {
        func status(_ value: String) throws -> TxStatus {
            try JSONDecoder().decode(TxStatus.self, from: Data(#"{"hash":"h","status":"success","returnValue":\#(value)}"#.utf8))
        }
        let token = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"
        XCTAssertEqual(LiteStore.reference(.launchCreate(symbol: "ECAT", name: "E Cat"), results: [try status("\"\(token)\"")]), "stellar:launch/\(token)")
        XCTAssertEqual(LiteStore.reference(.launchCreate(symbol: "ECAT", name: "E Cat"), results: [try status("\"not a contract\"")]), "stellar:launch")
        XCTAssertNil(LiteStore.reference(.swap(amountIn: 1, sell: "XLM", buy: "USDC", quotedOut: 1), results: []))
    }

    // MARK: - Max

    /// Max keeps back what the action's network fees keep back (`LiteStore.feeKeepBack`), the same figure the review's
    /// not-enough-XLM check counts and what the server counts before anyone signs: on testnet, which has no user fee
    /// ceilings, twice each transaction's current estimate (GET /v1/fees), an Enable step's for each new reserve, and the
    /// reserves. With ceilings (mainnet), each transaction's class ceiling.
    func testMaxOfXLMKeepsTheMinimumBalanceAndTwiceEachTransactionsEstimate() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        await store.refreshAccount()
        await store.refreshFees()
        // §4.5: 10,000 XLM, one subentry: 9,998.5 spendable. A Soroswap swap: twice its estimate (0.05 XLM).
        let spendable: Int64 = 99_985_000_000
        XCTAssertEqual(store.maxAmount(asset: "XLM", stepKind: "swap_soroswap"), spendable - 2 * 500_000)
        XCTAssertEqual(store.maxAmount(asset: "XLM", stepKind: "swap_soroswap", newReserves: 1), spendable - 2 * 500_000 - 2 * 10_000 - 5_000_000,
                       "behind an Enable step: its fee and its reserve too")
        XCTAssertEqual(store.maxAmount(asset: "USDC", stepKind: "swap_soroswap"), 52_300_000, "any other asset: its whole balance")
        XCTAssertEqual(store.maxAmount(asset: "XLM", stepKind: "launch_buy"), spendable - 2 * 500_000)
        // A dispersal of three batches keeps three batches' fees.
        XCTAssertEqual(store.maxAmount(asset: "XLM", stepKind: "disperse", transactions: 3), spendable - 3 * 2 * 500_000)
        // The one figure Max and the review share.
        XCTAssertEqual(store.feeKeepBack(stepKinds: ["swap_soroswap", "trust"]), 2 * 500_000 + 2 * 10_000)
        // Estimates that rose since the read move it: what the server counts moves with them.
        var raised = try XCTUnwrap(try JSONSerialization.jsonObject(with: FakeLite.fixture("fees")) as? [String: Any])
        raised["estimates"] = Dictionary(uniqueKeysWithValues: FeeClass.stepKinds.keys.map { ($0, "700000") })
        store.adopt(fees: try JSONDecoder().decode(StellarFees.self, from: JSONSerialization.data(withJSONObject: raised)))
        XCTAssertEqual(store.maxAmount(asset: "XLM", stepKind: "payment", newReserves: 1), spendable - 2 * 700_000 * 2 - 5_000_000)
        XCTAssertEqual(store.maxAmount(asset: "USDC", stepKind: "disperse", transactions: 3), 52_300_000, "any other asset: its whole balance")
        XCTAssertNotNil(StellarFeeDefaults.estimate("launch_v2_buy"), "the v2 kinds have defaults too")
        // With ceilings (mainnet): each transaction's class ceiling, whatever the estimate.
        let mainnet = Self.mainnetPolicy
        XCTAssertEqual(LiteStore.feeKeepBack(stepKinds: ["swap_soroswap", "trust"], policy: mainnet, estimates: nil), 1_240_000 + 20_000)
        XCTAssertEqual(LiteStore.feeKeepBack(stepKinds: ["disperse", "disperse"], policy: mainnet, estimates: nil), 2 * 590_000)
    }

    // MARK: - History parts

    func testHistoryNeedsASignInOnlyForAPasskeyAccountWithNoSession() async throws {
        let (passkey, store) = try await readySession(keys: TestAccount.passkeyKeys(tally: tally), saved: false)
        XCTAssertEqual(passkey.access, .publicView)
        await store.refreshActivity()
        await store.refreshPortfolio(.week)
        XCTAssertEqual(store.status(.activity), .needsSignIn)
        XCTAssertEqual(store.status(.portfolio), .needsSignIn)
        do {
            _ = try await store.myLaunchpad()
            XCTFail("a history read without a session")
        } catch {}
        XCTAssertEqual(store.status(.myLaunchpad), .needsSignIn)
        XCTAssertEqual(tally.prompts, 0, "reads never prompt")

        // A seed account in the public view signs in silently and reads.
        server.forget()
        let (seed, seedStore) = try await readySession(keys: TestAccount.seedKeys(passcode: true, tally: tally), saved: false)
        XCTAssertEqual(seed.access, .session, "renewed at launch, silently")
        await seedStore.refreshActivity()
        XCTAssertEqual(seedStore.status(.activity), .read)
        XCTAssertFalse(seedStore.activity.isEmpty)
        XCTAssertEqual(tally.prompts, 0)
    }

    /// A screen's own activity list (Swap History) never stands in for the shared one: Portfolio and the add-funds card
    /// read `activity` again only while its status isn't `.read`, so a filtered read kept there would leave them showing
    /// one screen's filters.
    func testAScreensOwnActivityReadLeavesTheSharedListAlone() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        let swaps = await store.readActivity(kind: "swap", period: .day)
        XCTAssertEqual(swaps.status, .read)
        XCTAssertFalse(swaps.items.isEmpty)
        XCTAssertTrue(store.activity.isEmpty, "the shared list wasn't read")
        XCTAssertEqual(store.status(.activity), .unread, "and doesn't say it was")
        await store.refreshActivity()
        let shared = store.activity
        _ = await store.readActivity(kind: "swap", period: .week)
        XCTAssertEqual(store.activity, shared)
        XCTAssertEqual(store.status(.activity), .read)

        // A passkey account with no session: the sign-in row, with no prompt and no part marked.
        server.forget()
        let (passkey, publicStore) = try await readySession(keys: TestAccount.passkeyKeys(tally: tally), saved: false)
        XCTAssertEqual(passkey.access, .publicView)
        let none = await publicStore.readActivity(kind: "swap")
        XCTAssertEqual(none.status, .needsSignIn)
        XCTAssertTrue(none.items.isEmpty)
        XCTAssertEqual(publicStore.status(.activity), .unread)
        XCTAssertEqual(tally.prompts, 0, "reads never prompt")
    }

    /// Recent Activity's pages (WP-43): read with the account's payments on the ledger, the filter's section or kinds and
    /// the page before's cursor, each page a read of its own that leaves the shared list alone; a passkey account with no
    /// session gets the sign-in row and is asked nothing.
    func testRecentActivityPagesAreReadsOfTheirOwnWithTheLedgersPayments() async throws {
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        let first = await store.readActivityPage(section: nil, kinds: ["deposit", "faucet"], cursor: nil, limit: 40)
        XCTAssertEqual(first.status, .read)
        XCTAssertEqual(first.page?.items.isEmpty, false)
        XCTAssertNil(first.page?.next, "the fixture's one page")
        let more = await store.readActivityPage(section: "earn", kinds: nil, cursor: "eyJ2IjoxfQ", limit: 40)
        XCTAssertEqual(more.status, .read)
        let routes = server.seen.filter { $0.path == "/v1/activity" }.map(\.route)
        XCTAssertEqual(routes, ["/v1/activity?kind=deposit,faucet&onchain=1&limit=40", "/v1/activity?section=earn&onchain=1&cursor=eyJ2IjoxfQ&limit=40"])
        XCTAssertTrue(store.activity.isEmpty, "the shared list wasn't read")
        XCTAssertEqual(store.status(.activity), .unread, "and doesn't say it was")

        server.forget()
        let (passkey, publicStore) = try await readySession(keys: TestAccount.passkeyKeys(tally: tally), saved: false)
        XCTAssertEqual(passkey.access, .publicView)
        let none = await publicStore.readActivityPage(section: nil, kinds: nil, cursor: nil, limit: 40)
        XCTAssertEqual(none.status, .needsSignIn)
        XCTAssertNil(none.page)
        XCTAssertEqual(tally.prompts, 0, "reads never prompt")
    }

    /// Today's screens, hosted by the app's seams, in the public view: Home's Activity card offers the sign-in instead of
    /// reading forever, asks nothing until it is tapped, and lists the history once signed in.
    func testTheActivityCardOffersTheSignInInThePublicView() async throws {
        let (session, store) = try await readySession(keys: TestAccount.passkeyKeys(tally: tally), setupKey: TestAccount.setupKey(tally: tally),
                                                      saved: false)
        XCTAssertEqual(LiteHomeView.activityCard(store), .reading, "before the first read")
        XCTAssertEqual(session.home, .ready)
        XCTAssertEqual(session.access, .publicView)
        await store.refreshActivity()
        XCTAssertEqual(store.status(.activity), .needsSignIn)
        XCTAssertEqual(LiteHomeView.activityCard(store), .signIn, "never “Reading your activity…” for good")
        XCTAssertEqual(tally.prompts, 0)

        try await session.signIn()
        await store.refreshActivity()
        XCTAssertEqual(LiteHomeView.activityCard(store), .list)
        XCTAssertEqual(tally.prompts, 1, "the one passkey sign-in")
        XCTAssertEqual(tally("reason:\(tr("Sign in to DyorHQ on Stellar"))"), 1)
    }

    // MARK: - Friendbot's one claim (decision 7)

    /// Deposit offers "Fund with Friendbot" only while the server says the claim is open: not before the account is
    /// read, not in the public view, and never again once claimed.
    func testFriendbotIsOfferedOnlyWhileTheClaimIsOpen() async throws {
        server.update { $0.claimed = false }
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        XCTAssertFalse(store.canClaimFriendbot, "unknown before the account is read")
        await store.refreshAccount()
        XCTAssertTrue(store.canClaimFriendbot)
        XCTAssertEqual(ReceiveSheet.faucetAmount(store.config), "10,000")

        try await store.faucet()
        XCTAssertEqual(store.account?.firstFunding?.faucet?.claimed, true, "the account is read again after the claim")
        XCTAssertFalse(store.canClaimFriendbot)
        do {
            try await store.faucet()
            XCTFail("a second claim went through")
        } catch {
            XCTAssertEqual(LiteErrorText.describe(error), "You already claimed your test XLM.")
        }
        XCTAssertEqual(server.paths.filter { $0 == "POST /v1/account/faucet" }.count, 2)
        XCTAssertEqual(tally.prompts, 0, "claiming signs nothing")
    }

    /// A refused claim reads the account again too: an account the phone last read as unclaimed, whose claim the server
    /// already holds, loses "Fund with Friendbot" at the first refusal instead of offering it again.
    func testARefusedClaimHidesFriendbot() async throws {
        server.update { $0.claimed = false }
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        await store.refreshAccount()
        XCTAssertTrue(store.canClaimFriendbot)
        server.update { $0.claimed = true }
        do {
            try await store.faucet()
            XCTFail("a second claim went through")
        } catch {
            XCTAssertEqual(LiteErrorText.describe(error), "You already claimed your test XLM.")
        }
        XCTAssertEqual(store.account?.firstFunding?.faucet?.claimed, true, "the account is read again after the refusal")
        XCTAssertFalse(store.canClaimFriendbot)
    }

    /// Home's actions are Monad's: adding cash and the bridge are removed from the Stellar app, and so are their tiles.
    func testHomeHasNoAddCashOrBridge() {
        XCTAssertEqual(LiteHomeAction.all.map(\.id), [.deposit, .withdraw, .swap])
    }

    func testAnAccountThatClaimedIsNeverOfferedFriendbot() async throws {
        server.update { $0.claimed = true }
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: false, tally: tally))
        await store.refreshAccount()
        XCTAssertEqual(store.account?.firstFunding?.faucet?.claimed, true)
        XCTAssertFalse(store.canClaimFriendbot)
    }

    func testAnAccountReadInThePublicViewIsNeverOfferedFriendbot() async throws {
        server.update { $0.claimed = false }
        let (passkey, store) = try await readySession(keys: TestAccount.passkeyKeys(tally: tally), saved: false)
        XCTAssertEqual(passkey.access, .publicView)
        await store.refreshAccount()
        XCTAssertEqual(store.account?.view, "public")
        XCTAssertNil(store.account?.firstFunding?.faucet?.claimed, "DyorHQ's own record: null in the public view")
        XCTAssertFalse(store.canClaimFriendbot)
        XCTAssertEqual(tally.prompts, 0)
    }

    // MARK: - A new coin's ticker

    /// Soroswap reads a token's symbol as UTF-8, so Create refuses a ticker that isn't 2 to 10 ASCII letters or digits
    /// before it uploads, writes or builds anything, with the server's own words.
    func testANewCoinsTickerIsCheckedBeforeAnythingIsSent() async throws {
        for symbol in ["ECAT", "ecat", "AB", "ABCDEFGHIJ", "ECAT2", " ECAT "] {
            XCTAssertTrue(LiteStore.isLaunchSymbol(symbol), symbol)
        }
        for symbol in ["E", "ABCDEFGHIJK", "EC-AT", "EC AT", "ÉCAT", "ßCAT", "ıCAT", "ＥＣＡＴ", "🐱CAT", "", "ßcat", "ﬁre", "ıcat"] {
            XCTAssertFalse(LiteStore.isLaunchSymbol(symbol), symbol)
            XCTAssertNil(LiteStore.launchSymbol(symbol), symbol)
        }
        // Sent upper-cased, once checked as typed: upper-casing first would turn "ßcat" into "SSCAT", "ﬁre" into "FIRE"
        // and "ıcat" into "ICAT", tickers the user never typed.
        XCTAssertEqual(["ecat", " ecat2 ", "AB", "aBcDeFgHiJ"].map(LiteStore.launchSymbol), ["ECAT", "ECAT2", "AB", "ABCDEFGHIJ"])
        let (_, store) = try await readySession(keys: TestAccount.seedKeys(passcode: true, tally: tally))
        server.forget()
        for symbol in ["ÉCAT", "ßcat"] {
            let form = StellarLaunchForm(name: "E Cat", symbol: symbol, quote: "XLM", creatorFeeBps: 0)
            do {
                _ = try await store.launchCreatePlan(form, image: Data([0xFF, 0xD8]))
                XCTFail("a ticker outside ASCII went out: \(symbol)")
            } catch let LiteAPIError.server(status, code, _, _) {
                XCTAssertEqual([String(status), code], ["422", "bad_symbol"], symbol)
            }
        }
        XCTAssertEqual(server.paths, [], "nothing uploaded, written or built")
        XCTAssertEqual(tally.prompts, 0)
    }

    func testAPasskeyAccountWithNoSessionSignsInOnceWhenItStartsAnAction() async throws {
        let (session, store) = try await readySession(keys: TestAccount.passkeyKeys(tally: tally), setupKey: TestAccount.setupKey(tally: tally),
                                                      saved: false)
        XCTAssertEqual(session.access, .publicView)
        _ = try await swapAction(store)
        XCTAssertEqual(tally("ceremony"), 1, "one passkey sign-in, then the action is built")
        XCTAssertEqual(session.access, .session)
        _ = try await swapAction(store)
        XCTAssertEqual(tally("ceremony"), 1, "a session is held now")
    }
}

/// A seed key provider whose latest run says whether it ended.
private final class RecordingKeys: LiteKeyProvider, @unchecked Sendable {
    let address: String
    let canSign = true
    let methodLabel = "Test"
    let canExportSecret = false
    private let lock = NSLock()
    private var latest: SeedSigningRun?

    init(address: String) { self.address = address }

    var runEnded: Bool { lock.withLock { latest?.hasEnded ?? false } }

    func beginSigning(reason: String) async throws -> LiteSigningRun {
        let run = SeedSigningRun(address: address, seed: { TestAccount.seed })
        lock.withLock { latest = run }
        return run
    }
}

/// A provider whose runs log what happens, in order: "sign" for each signature made, "end" for the run's end.
private final class EventKeys: LiteKeyProvider, @unchecked Sendable {
    private let inner: LiteKeyProvider
    private let lock = NSLock()
    private var log: [String] = []

    init(_ inner: LiteKeyProvider) { self.inner = inner }

    var address: String { inner.address }
    var canSign: Bool { inner.canSign }
    var methodLabel: String { inner.methodLabel }
    var canExportSecret: Bool { inner.canExportSecret }
    var signsInSilently: Bool { inner.signsInSilently }
    @MainActor var approvalAuthenticates: Bool { inner.approvalAuthenticates }
    var events: [String] { lock.withLock { log } }
    func reset() { lock.withLock { log = [] } }
    fileprivate func record(_ event: String) { lock.withLock { log.append(event) } }

    func signInSignature(for message: String) async throws -> String { try await inner.signInSignature(for: message) }
    func revealSecret(reason: String) async throws -> String { try await inner.revealSecret(reason: reason) }
    func beginSigning(reason: String) async throws -> LiteSigningRun { Run(inner: try await inner.beginSigning(reason: reason), keys: self) }

    private final class Run: LiteSigningRun, @unchecked Sendable {
        let inner: LiteSigningRun
        let keys: EventKeys
        init(inner: LiteSigningRun, keys: EventKeys) {
            self.inner = inner
            self.keys = keys
        }
        func signer(reason: String) async throws -> any StellarHashSigner { Signer(inner: try await inner.signer(reason: reason), keys: keys) }
        func end() {
            inner.end()
            keys.record("end")
        }
    }

    private struct Signer: StellarHashSigner {
        let inner: any StellarHashSigner
        let keys: EventKeys
        var address: String { inner.address }
        func signHash(_ hash: [UInt8]) async throws -> [UInt8] {
            let signature = try await inner.signHash(hash)
            keys.record("sign")
            return signature
        }
    }
}
