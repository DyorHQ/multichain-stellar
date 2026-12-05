@testable import DyorLite
import StellarKit
import XCTest

/// `LiteSession` without access gating (docs/DESIGN-stellar-parity.md §1.1 decision 6, §7.2, §8.14), against a fake
/// server with the real `LiteAPI`, and key providers that count every prompt and every Keychain read: nothing prompts
/// to resume, renew, recover from a 401 or read; renewal goes refresh token → silent sign-in → public view; no locked
/// state exists; the device owner is asked once per run, whatever App Lock says; a passkey setup is one ceremony; no signer
/// outlives a run or the background; Sign out makes the next switch a sign-in.
@MainActor
final class LiteSessionTests: XCTestCase {
    private var server: FakeLite!
    private var backend: TestBackend!
    private var vault: MemoryVault!
    private var defaults: UserDefaults!
    /// The test's own defaults, removed after it.
    private var suite = ""
    private var tally: Tally!

    override func setUp() async throws {
        server = FakeLite()
        server.serve()
        backend = TestBackend(api: server.api())
        backend.afterRun = { [server] plan in if plan.planId == "setup" { server?.update { $0.usdc = true } } }
        vault = MemoryVault()
        suite = "lite.session.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        tally = Tally()
    }

    override func tearDown() async throws {
        server.stop()
        defaults.removePersistentDomain(forName: suite)
    }

    private var seedAddress: String { TestAccount.seedSigner.address }

    /// A seed account's session (its seed is on this iPhone): `passcode` says whether this iPhone can check its owner.
    private func seedSession(passcode: Bool = true) -> LiteSession {
        LiteSession(env: env, stellarAddress: seedAddress, keys: TestAccount.seedKeys(passcode: passcode, tally: tally), setupKey: nil,
                    backend: backend, vault: vault, defaults: defaults)
    }

    /// A passkey account's session: its address known once set up on this iPhone, nil before its first ceremony.
    private func passkeySession(known: Bool = false, ceremonyFails: Error? = nil) -> LiteSession {
        LiteSession(env: env, stellarAddress: known ? TestAccount.passkeyAddress : nil,
                    keys: known ? TestAccount.passkeyKeys(tally: tally) : nil, setupKey: TestAccount.setupKey(tally: tally, failing: ceremonyFails),
                    backend: backend, vault: vault, defaults: defaults)
    }

    private var env: LiteEnvironment { LiteEnvironment(apiURL: server.base, pinned: .testnet, buildNumber: 23) }

    private func activate(_ address: String) { defaults.set(true, forKey: LiteSession.activatedKey(address)) }
    private var refreshes: Int { server.paths.filter { $0 == "POST /v1/auth/refresh" }.count }
    private var authCalls: [String] { server.paths.filter { $0.contains("/v1/auth/") } }
    private func steps(_ s: LiteSession) -> [LiteSession.Step] { s.steps.map(\.step) }
    private func status(_ s: LiteSession, _ step: LiteSession.Step) -> LiteSession.StepStatus? { s.steps.first { $0.step == step }?.status }

    // MARK: - plan()

    func testPlanIsLocalNeverPromptsAndIsInstantOnceSetUp() async throws {
        let passkey = passkeySession()
        XCTAssertEqual(passkey.plan(), .setup([.signIn, .setUp]), "a passkey account before its first ceremony")
        let s = seedSession()
        XCTAssertEqual(s.plan(), .setup([.signIn, .setUp]), "not set up on this iPhone")
        activate(seedAddress)
        XCTAssertEqual(s.plan(), .instant, "set up here: instant, with no session at all")
        vault.save(server.issueSession(lifetime: -60), account: seedAddress, network: "testnet")
        XCTAssertEqual(s.plan(), .instant, "an ended session changes nothing (no 12-hour lock)")
        defaults.set(true, forKey: LiteSession.signedOutKey(seedAddress))
        XCTAssertEqual(s.plan(), .setup([.signIn]), "after Sign out of Stellar: the sign-in only")
        XCTAssertEqual(server.seen.count, 0, "plan() never reaches the network")
        XCTAssertEqual(tally.prompts, 0)
        XCTAssertEqual(tally("seedRead"), 0)
    }

    // MARK: - A setup's signing in the background

    /// A passkey account with a saved session sets up through its own signing run (seedSetUp): gone to the background
    /// past the grace before its signer is asked, the setup ends as cancelled, with no key held and nothing signed.
    func testASetupsRunEndsWhenTheAppStaysAwayBeforeItsSignature() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        activate(TestAccount.passkeyAddress)
        defaults.removeObject(forKey: LiteSession.activatedKey(TestAccount.passkeyAddress))
        vault.save(server.issueSession(), account: TestAccount.passkeyAddress, network: "testnet")
        let s = passkeySession(known: true)
        await s.run()
        XCTAssertEqual(s.state, .waiting(.setUp), "\(s.steps)")
        s.backgroundGrace = .milliseconds(100)
        backend.stepPause = 0.6
        let setUp = Task { await s.setUp() }
        await waitUntil { self.backend.plans.count == 1 }
        s.appDidEnterBackground()
        await setUp.value
        XCTAssertEqual(s.state, .failed(.setUp, .cancelled), "\(s.steps)")
        XCTAssertEqual(backend.signatures, 0, "nothing was signed")
        XCTAssertFalse(s.holdsSigner, "no key is held")
    }

    /// The setup's signing runs off the main actor, like an action's: a setup whose run reaches its signature before the
    /// main actor hears the app came back reads the background clock itself, so past the grace nothing is signed, though
    /// neither the grace's timer nor the return ran. A seed account, and a passkey account with a saved session.
    func testASeedSetupThatResumesBeforeTheReturnIsHeardSignsNothingPastTheGrace() async throws {
        try await setupResumesPastTheGrace(passkey: false)
    }

    func testAPasskeySetupThatResumesBeforeTheReturnIsHeardSignsNothingPastTheGrace() async throws {
        try await setupResumesPastTheGrace(passkey: true)
    }

    private func setupResumesPastTheGrace(passkey: Bool) async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        let s: LiteSession
        if passkey {
            activate(TestAccount.passkeyAddress)
            defaults.removeObject(forKey: LiteSession.activatedKey(TestAccount.passkeyAddress))
            vault.save(server.issueSession(), account: TestAccount.passkeyAddress, network: "testnet")
            s = passkeySession(known: true)
        } else {
            s = seedSession()
        }
        await s.run()
        XCTAssertEqual(s.state, .waiting(.setUp), "\(s.steps)")
        s.backgroundGrace = .seconds(30)
        let start = Date()
        s.now = { start }
        backend.stepPause = 0.6
        let setUp = Task { await s.setUp() }
        await waitUntil { self.backend.plans.count == 1 }
        s.appDidEnterBackground()
        // Ten minutes away, by the clock; neither the 30 s timer nor appDidBecomeActive has run.
        s.now = { start.addingTimeInterval(600) }
        await setUp.value
        XCTAssertEqual(s.state, .failed(.setUp, .cancelled), "\(s.steps)")
        XCTAssertEqual(backend.signatures, 0, "nothing was signed after ten minutes away")
        XCTAssertFalse(s.holdsSigner)
    }

    /// The setup's run, and a passkey account's key with it, ends right after its last signature: no signer is handed
    /// out after it, while the run is still reading the transaction's outcome and before the account read.
    func testASetupsRunEndsRightAfterItsLastSignature() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        activate(TestAccount.passkeyAddress)
        defaults.removeObject(forKey: LiteSession.activatedKey(TestAccount.passkeyAddress))
        vault.save(server.issueSession(), account: TestAccount.passkeyAddress, network: "testnet")
        let log = EventLog()
        let s = LiteSession(env: env, stellarAddress: TestAccount.passkeyAddress,
                            keys: EndLoggingKeys(inner: TestAccount.passkeyKeys(tally: tally), log: log), setupKey: TestAccount.setupKey(tally: tally),
                            backend: backend, vault: vault, defaults: defaults)
        await s.run()
        XCTAssertEqual(s.state, .waiting(.setUp), "\(s.steps)")
        backend.log = log
        backend.sendPause = 0.1
        await s.setUp()
        XCTAssertEqual(s.state, .ready, "\(s.steps)")
        XCTAssertEqual(backend.signatures, 1)
        let end = try XCTUnwrap(log.index("end"), "\(log.entries)")
        XCTAssertLessThan(end, try XCTUnwrap(log.index("confirmed:\(backend.confirmed.last ?? "")")),
                          "the run ended at its last signature, not when it settled: \(log.entries)")
    }

    // MARK: - Seed accounts' setup

    func testASeedSetupSignsInSilentlyAndAsksTheOwnerOnceAtSetUp() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        let s = seedSession(passcode: true)
        await s.run()
        XCTAssertEqual(s.state, .waiting(.setUp))
        XCTAssertEqual(steps(s), [.signIn, .setUp])
        XCTAssertEqual(status(s, .signIn), .done)
        XCTAssertEqual(tally.prompts, 0, "the sign-in is silent")
        XCTAssertEqual(tally("seedRead"), 1, "one read of the seed, for the sign-in's one signature")
        XCTAssertFalse(s.holdsSigner, "nothing is held while the run waits for the tap")
        XCTAssertEqual(s.access, .session)
        // The setup's price before the tap: nothing of the account's own, no fee and no reserve held back.
        XCTAssertEqual(s.setupFee?.userMax, 0)
        XCTAssertEqual(s.setupFee?.newReserves, 0)
        XCTAssertEqual(s.setupFee?.paidByDyorHQ, true)
        XCTAssertEqual(s.baseReserve, 5_000_000)

        await s.setUp()
        XCTAssertEqual(s.state, .ready, "\(s.steps)")
        XCTAssertEqual(s.steps.map(\.status), [.done, .done])
        XCTAssertEqual(tally("owner"), 1, "Face ID or the passcode once, at the Set Up tap, whatever App Lock says")
        XCTAssertEqual(backend.lastBindings?.enables, [PinnedContracts.testnet.setupAsset],
                       "the setup may enable the one asset the build pins for it, never one the server picks")
        XCTAssertEqual(PinnedContracts.testnet.setupAsset, LiteStore.assetContract(FakeLite.circleUSDC, network: .testnet), "testnet's USDC")
        XCTAssertEqual(tally("seedRead"), 2, "the Enable USDC signature read the seed for itself")
        XCTAssertEqual(backend.plans, ["setup"])
        XCTAssertEqual(backend.signatures, 1)
        XCTAssertFalse(s.holdsSigner)
        XCTAssertEqual(s.home, .ready)
        XCTAssertNotNil(s.store)
        XCTAssertEqual(s.plan(), .instant)
        XCTAssertTrue(defaults.bool(forKey: LiteSession.activatedKey(seedAddress)))
        XCTAssertNotNil(vault.load(account: seedAddress, network: "testnet")?.refreshToken, "the refresh token is kept")
    }

    func testOnAPhoneWithNoPasscodeASeedSetupSignsOnItsTapAndSaysSo() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        let s = seedSession(passcode: false)
        await s.run()
        XCTAssertFalse(s.approvalAuthenticates, "nothing can check the owner: the tap is the approval")
        await s.setUp()
        XCTAssertEqual(s.state, .ready)
        XCTAssertEqual(tally.prompts, 0)
        XCTAssertTrue(seedSession().approvalAuthenticates, "with a passcode, every action asks")
    }

    /// A check whose read of `/v1/fees` failed (testnet's RPC behind it slow or down a moment) reads the fees again before
    /// the run waits for the Set Up tap: the account step always shows the price its tap confirms, for a seed account
    /// (after its silent sign-in) as for a passkey account (before its one ceremony).
    func testTheSetUpTapNeverWaitsWithoutItsPriceWhenTheFirstFeesReadFailed() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
            $0.offlineOnce = ["/v1/fees"]
        }
        let seed = seedSession(passcode: false)
        await seed.run()
        XCTAssertEqual(seed.state, .waiting(.setUp))
        XCTAssertEqual(seed.setupFee?.paidByDyorHQ, true, "the price shown before the tap")
        XCTAssertEqual(seed.baseReserve, 5_000_000)
        XCTAssertEqual(server.paths.filter { $0 == "GET /v1/fees" }.count, 2, "\(server.paths)")

        server.update { $0.offlineOnce = ["/v1/fees"] }
        let passkey = passkeySession()
        await passkey.run()
        XCTAssertEqual(passkey.state, .waiting(.setUp))
        XCTAssertEqual(passkey.setupFee?.paidByDyorHQ, true)
        XCTAssertEqual(passkey.baseReserve, 5_000_000)
        XCTAssertEqual(tally("passkey"), 0, "nothing prompts before the tap")
    }

    /// `/v1/fees` unreadable however often it is asked: the run fails as a check that couldn't reach the server does,
    /// before the Set Up tap, which then does nothing (no prompt, no activation, nothing built); Try again reads the
    /// price first and only then waits for the tap. For a seed account (after its silent sign-in) as for a passkey
    /// account (before its one ceremony).
    func testWithoutItsPriceTheSetUpNeverWaitsAndTryAgainReadsItFirst() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
            $0.offline = ["/v1/fees"]
        }
        let seed = seedSession(passcode: true)
        await seed.run()
        XCTAssertEqual(seed.state, .failed(nil, .offline))
        XCTAssertNil(seed.setupFee)
        await seed.setUp()
        XCTAssertEqual(seed.state, .failed(nil, .offline), "no tap without a price")
        XCTAssertEqual(tally.prompts, 0)
        XCTAssertFalse(server.paths.contains("POST /v1/account/activate"), "\(server.paths)")
        XCTAssertEqual(backend.plans, [])

        server.update { $0.offline = [] }
        await seed.retry()
        XCTAssertEqual(seed.state, .waiting(.setUp))
        XCTAssertEqual(seed.setupFee?.paidByDyorHQ, true, "the price shown before the tap")
        XCTAssertEqual(seed.baseReserve, 5_000_000)
        await seed.setUp()
        XCTAssertEqual(seed.state, .ready, "\(seed.steps)")

        server.update {
            $0.exists = false
            $0.usdc = false
            $0.offline = ["/v1/fees"]
        }
        let passkey = passkeySession()
        await passkey.run()
        XCTAssertEqual(passkey.state, .failed(nil, .offline))
        await passkey.setUp(invite: nil)
        XCTAssertEqual(passkey.state, .failed(nil, .offline))
        XCTAssertEqual(tally("ceremony"), 0, "nothing prompts without a price")
        server.update { $0.offline = [] }
        await passkey.retry()
        XCTAssertEqual(passkey.state, .waiting(.setUp))
        XCTAssertEqual(passkey.setupFee?.paidByDyorHQ, true)
    }

    /// Testnet's one claim of Friendbot's test XLM is never part of the setup (docs/DESIGN-stellar-native.md §2.3): USDC's
    /// trustline is sponsored, so an account needs none of it to be set up, and the claim stays open for the user's own
    /// first task, whatever the account's state.
    func testTheSetupNeverClaimsTheTestXLM() async throws {
        for (exists, claimed) in [(true, false), (false, false), (true, true), (true, nil)] as [(Bool, Bool?)] {
            server.forget()
            server.update {
                $0.exists = exists
                $0.usdc = false
                $0.claimed = claimed
            }
            let s = seedSession(passcode: false)
            await s.run()
            XCTAssertEqual(s.state, .waiting(.setUp))
            await s.setUp()
            XCTAssertEqual(s.state, .ready, "exists \(exists), claimed \(String(describing: claimed)): \(s.steps)")
            XCTAssertEqual(server.paths.filter { $0.hasPrefix("POST /v1/account/") }, ["POST /v1/account/activate"],
                           "exists \(exists), claimed \(String(describing: claimed))")
            XCTAssertEqual(server.current.claimed, claimed, "the claim is as it was")
            defaults.removeObject(forKey: LiteSession.activatedKey(seedAddress))
        }
        // The setup's own request keeps the API's long wait.
        XCTAssertEqual(server.seen.first { $0.method == "POST" && $0.path == "/v1/account/activate" }?.timeout, 60)
    }

    func testAnInviteIsAskedOnlyWhenTheServerWantsOneAndNothingIsHeldMeanwhile() async throws {
        server.update { $0.invited = false }
        let s = seedSession()
        await s.run()
        XCTAssertEqual(s.state, .waiting(.invite))
        XCTAssertEqual(steps(s), [.invite, .setUp], "the invite takes the sign-in's place")
        XCTAssertFalse(s.holdsSigner)

        await s.join(invite: " dyor-wrong ")
        XCTAssertEqual(s.state, .failed(.invite, .inviteRejected))
        await s.join(invite: "dyor-good")
        XCTAssertEqual(s.state, .ready, "already set up: the run ends")
        XCTAssertEqual(server.seen.filter { $0.path == "/v1/auth/verify" }.map { $0.json["inviteCode"] }, [nil, "DYOR-WRONG", "DYOR-GOOD"],
                       "each sign-in is a fresh signature; codes are trimmed and capitalized")
        XCTAssertEqual(tally.prompts, 0)
    }

    // MARK: - Passkey accounts' setup

    // MARK: - How the run first found the account

    /// The run's first read says how the account stood before anything was written (the host sends a returning
    /// account straight to its app): set up already, on the ledger without USDC, or not on it. Nothing is written by
    /// the read, and no later read changes it.
    func testTheFirstReadSaysHowTheAccountStoodBeforeAnyWrite() async throws {
        XCTAssertEqual(seedSession().ledgerStart, .unknown)
        // Set up already (a sign-in after Sign out, a reinstall, a second iPhone): ready, nothing written.
        server.update {
            $0.exists = true
            $0.usdc = true
        }
        let returning = seedSession()
        await returning.run()
        XCTAssertEqual(returning.state, .ready)
        XCTAssertEqual(returning.ledgerStart, .setUp)
        XCTAssertEqual(backend.plans, [], "nothing written for a set-up account")

        // On the ledger without USDC: the run waits for its setup (the trustline alone), nothing written yet.
        server.update { $0.usdc = false }
        let noUSDC = seedSession()
        await noUSDC.run()
        XCTAssertEqual(noUSDC.state, .waiting(.setUp))
        XCTAssertEqual(noUSDC.ledgerStart, .existsWithoutUSDC)
        XCTAssertEqual(backend.plans, [])

        // Not on the ledger: the run waits for the setup; the setup doesn't change what the first read found.
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        let fresh = seedSession(passcode: false)
        await fresh.run()
        XCTAssertEqual(fresh.state, .waiting(.setUp))
        XCTAssertEqual(fresh.ledgerStart, .missing)
        XCTAssertEqual(backend.plans, [], "the read writes nothing")
        await fresh.setUp()
        XCTAssertEqual(fresh.state, .ready)
        XCTAssertEqual(fresh.ledgerStart, .missing, "kept from the first read")
        // A later run in the same sign-in (Continue after a cancel runs again) reads the account it just set up, and
        // still knows it was new.
        await fresh.run()
        XCTAssertEqual(fresh.state, .ready)
        XCTAssertEqual(fresh.ledgerStart, .missing, "kept across runs until a sign-out")

        // Sign out clears it; the next run reads again.
        await fresh.signOut()
        XCTAssertEqual(fresh.ledgerStart, .unknown)
        await fresh.run()
        XCTAssertEqual(fresh.ledgerStart, .setUp, "read again: set up now")
    }

    /// A passkey account's first setup waits before it can sign in, so the first read happens inside the setup, after its
    /// sign-in and before its activation: a returning account is found set up and nothing is written; a new one is
    /// found missing (were it read after the activation, it would read set up).
    func testAPasskeyRunReadsTheAccountBeforeItsActivation() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        let fresh = passkeySession()
        await fresh.run()
        XCTAssertEqual(fresh.state, .waiting(.setUp))
        XCTAssertEqual(fresh.ledgerStart, .unknown, "not read before the ceremony")
        await fresh.setUp(invite: nil)
        XCTAssertEqual(fresh.state, .ready)
        XCTAssertEqual(fresh.ledgerStart, .missing, "read before the activation wrote")
        XCTAssertEqual(backend.plans, ["setup"])

        server.update {
            $0.exists = true
            $0.usdc = true
        }
        let returning = passkeySession()
        await returning.run()
        await returning.setUp(invite: nil)
        XCTAssertEqual(returning.state, .ready)
        XCTAssertEqual(returning.ledgerStart, .setUp)
        XCTAssertEqual(backend.plans, ["setup"], "nothing more written for the returning account")
        XCTAssertEqual(tally("ceremony"), 2, "one ceremony each")
    }

    func testAPasskeySetupIsOneCeremonyFromSignInToEnable() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        let s = passkeySession()
        await s.run()
        XCTAssertEqual(s.state, .waiting(.setUp), "the Set Up tap comes first")
        XCTAssertEqual(steps(s), [.signIn, .setUp])
        XCTAssertEqual(status(s, .signIn), .pending)
        XCTAssertEqual(tally.prompts, 0, "nothing asked before the tap")
        XCTAssertNotNil(s.setupFee, "priced before the tap")

        await s.setUp(invite: nil)
        XCTAssertEqual(s.state, .ready, "\(s.steps)")
        XCTAssertEqual(tally("ceremony"), 1)
        XCTAssertEqual(tally.prompts, 1, "exactly one passkey prompt for the sign-in and Enable USDC")
        XCTAssertEqual(backend.signatures, 1, "its signer signed the Enable USDC step too")
        XCTAssertEqual(s.address, TestAccount.passkeyAddress, "the ceremony gave the address")
        XCTAssertEqual(s.methodLabel, "Passkey")
        XCTAssertFalse(s.holdsSigner, "dropped once the run ended")
        XCTAssertEqual(tally("owner"), 0, "a passkey account's prompt is its passkey")
        XCTAssertEqual(tally("reason:\(tr("Set up your Stellar account"))"), 1)
    }

    /// A passkey account's setup signs through one approval of its plan, as an action does: the ceremony's key goes at
    /// the setup's last signature, before the account read that follows, and no signer is handed out after it.
    func testAPasskeySetupLetsItsKeyGoAtItsSignatureBeforeTheAccountRead() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        let s = passkeySession()
        await s.run()
        XCTAssertEqual(s.state, .waiting(.setUp))
        backend.probeAfterLastStep = true
        backend.probeAfterRun = { await MainActor.run { s.holdsSigner } }
        await s.setUp(invite: nil)
        XCTAssertEqual(s.state, .ready, "\(s.steps)")
        XCTAssertEqual(backend.signatures, 1)
        XCTAssertEqual(backend.afterRunProbe, false, "the key went at the signature, not after the account read")
        XCTAssertEqual(backend.signerAfterLastStep, false, "nothing handed out after the setup's last signature")
        XCTAssertEqual(tally.prompts, 1)
    }

    /// The session's own account reads (the sign-in's, the setup's) are timed when they were asked, as `refreshAccount`'s
    /// are: the store's `accountReadAt` is the time the setup's read went out, not the time it landed.
    func testTheSetupsAccountReadCountsAtTheTimeItWasAsked() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        let s = seedSession(passcode: false)
        await s.run()
        XCTAssertEqual(s.state, .waiting(.setUp))
        server.update { $0.slow["/v1/account"] = 0.4 }
        let before = Date()
        await s.setUp()
        let after = Date()
        XCTAssertEqual(s.state, .ready, "\(s.steps)")
        let read = try XCTUnwrap(s.store?.accountReadAt, "the setup's read is timed")
        XCTAssertGreaterThanOrEqual(read, before)
        XCTAssertLessThanOrEqual(read, after.addingTimeInterval(-0.35), "asked at least the read's 0.4 s before it landed")
    }

    func testAPasskeyAccountAskedForAnInviteRunsANewCeremonyWithTheCode() async throws {
        server.update { $0.invited = false }
        let s = passkeySession()
        await s.run()
        await s.setUp(invite: nil)
        XCTAssertEqual(s.state, .waiting(.invite))
        XCTAssertFalse(s.holdsSigner, "the run kept nothing while it waits for the code")
        await s.join(invite: "DYOR-GOOD")
        XCTAssertEqual(s.state, .ready)
        XCTAssertEqual(tally("ceremony"), 2, "the next tap asks for the passkey again")
    }

    func testGoingToTheBackgroundEndsAPasskeyRunAndItsSigner() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        backend.stepPause = 2
        let s = passkeySession()
        await s.run()
        let run = Task { await s.setUp(invite: nil) }
        await waitUntil { s.holdsSigner && self.backend.plans == ["setup"] }
        XCTAssertTrue(s.holdsSigner, "the run holds its signer only while it runs")
        s.appDidEnterBackground()
        XCTAssertFalse(s.holdsSigner, "no signer survives the background")
        XCTAssertEqual(s.state, .failed(.setUp, .cancelled))
        XCTAssertEqual(LiteSession.Failure.cancelled.errorDescription, tr("Not finished. Try again."))
        await run.value
        XCTAssertEqual(backend.signatures, 0, "the step couldn't sign once the signer was gone")
        XCTAssertNotEqual(s.home, .ready)
    }

    func testASetupSentBeforeTheBackgroundGoesOnAndItsOutcomeIsRead() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        backend.sendPause = 1
        let s = passkeySession()
        await s.run()
        let run = Task { await s.setUp(invite: nil) }
        await waitUntil { self.backend.signatures == 1 }
        s.appDidEnterBackground()
        XCTAssertFalse(s.holdsSigner, "no signer survives the background")
        XCTAssertEqual(s.state, .running, "a signed setup may be on the network: it isn't called cancelled")
        await run.value
        XCTAssertEqual(s.state, .ready, "the run read what became of it")
        XCTAssertEqual(backend.signatures, 1)
        XCTAssertEqual(s.home, .ready)
    }

    func testACeremonyForAnotherAccountIsRefused() async throws {
        let other = try StellarSigner(seed: Array(repeating: 9, count: 32))
        let s = LiteSession(env: env, stellarAddress: TestAccount.passkeyAddress, keys: nil,
                            setupKey: { _ in .init(keys: WatchOnlyKeyProvider(address: other.address), signer: other) },
                            backend: backend, vault: vault, defaults: defaults)
        await s.run()
        await s.setUp()
        XCTAssertEqual(s.state, .failed(.signIn, .otherAccountsKey))
        XCTAssertFalse(s.holdsSigner)
    }

    // MARK: - Launch, renewal, 401s and reads: never a prompt

    func testResumeAtLaunchIsReadyAtOnceAndNeverPrompts() async throws {
        activate(seedAddress)
        vault.save(server.issueSession(), account: seedAddress, network: "testnet")
        let s = seedSession()
        await s.resumeAtLaunch()
        XCTAssertEqual(s.state, .ready)
        XCTAssertEqual(s.home, .ready)
        XCTAssertEqual(s.access, .session)
        XCTAssertNotNil(s.store)
        XCTAssertFalse(server.paths.contains { $0.contains("/v1/auth/") }, "a live session needs no auth call")
        XCTAssertEqual(tally.prompts, 0)
        XCTAssertEqual(tally("seedRead"), 0)
    }

    /// After a testnet reset an account set up on this iPhone can be gone. Once per launch, the session ready from this
    /// iPhone's note reads the account: a definite "doesn't exist" forgets the note and goes back to `.idle` (the host
    /// runs the setup again); an account still there, an error or a timeout changes nothing.
    func testALaunchForgetsASetupTheLedgerNoLongerHas() async throws {
        // Still there: nothing changes.
        activate(seedAddress)
        vault.save(server.issueSession(), account: seedAddress, network: "testnet")
        let kept = seedSession()
        await kept.resumeAtLaunch()
        let stillThere = await kept.forgetSetUpIfGone()
        XCTAssertFalse(stillThere)
        XCTAssertEqual(kept.state, .ready)
        XCTAssertTrue(defaults.bool(forKey: LiteSession.activatedKey(seedAddress)))

        // An error reading it: nothing changes, and it isn't read again this launch.
        server.update { $0.offline = ["/v1/account"] }
        let offline = seedSession()
        await offline.resumeAtLaunch()
        let unreadable = await offline.forgetSetUpIfGone()
        XCTAssertFalse(unreadable)
        XCTAssertEqual(offline.state, .ready)
        XCTAssertTrue(defaults.bool(forKey: LiteSession.activatedKey(seedAddress)), "an error never forgets the setup")
        server.update {
            $0.offline = []
            $0.exists = false
            $0.usdc = false
        }
        let notAgain = await offline.forgetSetUpIfGone()
        XCTAssertFalse(notAgain, "once per launch")

        // Gone (a testnet reset): the note goes, the session goes back to idle, and the next run finds it missing.
        let reset = seedSession()
        await reset.resumeAtLaunch()
        XCTAssertEqual(reset.state, .ready, "ready from this iPhone's note")
        let gone = await reset.forgetSetUpIfGone()
        XCTAssertTrue(gone)
        XCTAssertEqual(reset.state, .idle)
        XCTAssertEqual(reset.home, .loading)
        XCTAssertFalse(defaults.bool(forKey: LiteSession.activatedKey(seedAddress)))
        await reset.run()
        XCTAssertEqual(reset.state, .waiting(.setUp))
        XCTAssertEqual(reset.ledgerStart, .missing, "the setup runs again")
        XCTAssertEqual(backend.plans, [], "nothing written by the check or the read")
    }

    /// One account feeds Mainnet and Testnet: an account set up on this iPhone on either network switches to the other
    /// with no setup (its session there signs in as any session does), and only Testnet, whose resets remove every
    /// account, sends one the ledger doesn't have back to its setup.
    func testAnAccountSetUpOnOneNetworkNeedsNoSetupOnTheOther() {
        let t = PinnedContracts.testnet
        let mainnet = PinnedContracts(network: .mainnet, sponsor: t.sponsor, launchTokenWasmHash: t.launchTokenWasmHash, roles: t.roles,
                                      setupAsset: t.setupAsset, feePolicy: t.feePolicy, rpcURL: t.rpcURL,
                                      runtimeWasmHashes: t.runtimeWasmHashes, durations: t.durations,
                                      maxLaunchFeeStroops: t.maxLaunchFeeStroops)
        let onMainnet = LiteSession(env: LiteEnvironment(apiURL: server.base, pinned: mainnet, buildNumber: 23), stellarAddress: seedAddress,
                                    keys: TestAccount.seedKeys(passcode: true, tally: tally), setupKey: nil, backend: backend, vault: vault,
                                    defaults: defaults)
        XCTAssertEqual(onMainnet.plan(), .setup([.signIn, .setUp]), "never set up: onboarding's setup")
        activate(seedAddress)
        XCTAssertEqual(onMainnet.plan(), .instant, "set up once: the switch only changes the mode")
        XCTAssertEqual(seedSession().plan(), .instant)
        XCTAssertTrue(LiteSession.forgetsSetUpWhenGone(on: .testnet))
        XCTAssertFalse(LiteSession.forgetsSetUpWhenGone(on: .mainnet), "on Mainnet, not funded yet")
        XCTAssertEqual(tally.prompts, 0, "planning asks nothing")
    }

    /// A watched address is never set up, whatever the ledger says: a session with no key that signs, no passkey and no
    /// Privy wallet never runs the check. Watching an address that isn't on the ledger (one not funded yet, or any after
    /// a reset) keeps its note and stays ready.
    func testAWatchedAddressNeverGoesBackToSetup() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        activate(seedAddress)
        let watched = LiteSession(env: env, stellarAddress: seedAddress, keys: WatchOnlyKeyProvider(address: seedAddress),
                                  setupKey: nil, backend: backend, vault: vault, defaults: defaults)
        await watched.resumeAtLaunch()
        XCTAssertEqual(watched.state, .ready, "ready from its note")
        let readsBefore = server.paths.filter { $0.hasSuffix("/v1/account") }.count
        let forgot = await watched.forgetSetUpIfGone()
        XCTAssertFalse(forgot)
        XCTAssertEqual(watched.state, .ready)
        XCTAssertTrue(defaults.bool(forKey: LiteSession.activatedKey(seedAddress)), "the note is kept")
        XCTAssertEqual(server.paths.filter { $0.hasSuffix("/v1/account") }.count, readsBefore, "not even read")
    }

    func testAnEndedSessionRenewsWithItsRefreshTokenFirst() async throws {
        activate(seedAddress)
        let saved = server.issueSession(lifetime: -3600)
        vault.save(saved, account: seedAddress, network: "testnet")
        let s = seedSession()
        await s.resumeAtLaunch()
        XCTAssertEqual(s.home, .ready, "ready from the first frame, whatever the session")
        XCTAssertEqual(s.access, .session)
        XCTAssertTrue(server.paths.contains("POST /v1/auth/refresh"))
        XCTAssertFalse(server.paths.contains("POST /v1/auth/challenge"), "the refresh token was enough")
        XCTAssertEqual(server.seen.first { $0.path == "/v1/auth/refresh" }?.json["refreshToken"], saved.refreshToken)
        XCTAssertNotEqual(vault.load(account: seedAddress, network: "testnet")?.refreshToken, saved.refreshToken, "the rotated token is kept")
        XCTAssertEqual(tally.prompts, 0)
        XCTAssertEqual(tally("seedRead"), 0)
    }

    func testRenewalGoesRefreshThenSilentSignInForASeedAccount() async throws {
        activate(seedAddress)
        var saved = server.issueSession(lifetime: -3600)
        // A refresh token the server no longer knows (revoked, or 30 days unused).
        saved = LiteSavedSession(token: saved.token, expiresAt: saved.expiresAt, refreshToken: "lrt_gone", refreshExpiresAt: saved.refreshExpiresAt)
        vault.save(saved, account: seedAddress, network: "testnet")
        let s = seedSession()
        await s.resumeAtLaunch()
        let auth = server.paths.filter { $0.contains("/v1/auth/") }
        XCTAssertEqual(auth, ["POST /v1/auth/refresh", "POST /v1/auth/challenge", "POST /v1/auth/verify"], "refresh first, then the silent sign-in")
        XCTAssertEqual(s.access, .session)
        XCTAssertEqual(tally.prompts, 0)
        XCTAssertEqual(tally("seedRead"), 1, "the sign-in's one signature")
    }

    func testRenewalEndsInThePublicViewForAPasskeyAccount() async throws {
        activate(TestAccount.passkeyAddress)
        let saved = server.issueSession(lifetime: -3600)
        vault.save(LiteSavedSession(token: saved.token, expiresAt: saved.expiresAt, refreshToken: "lrt_gone"), account: TestAccount.passkeyAddress, network: "testnet")
        let s = passkeySession(known: true)
        await s.resumeAtLaunch()
        XCTAssertEqual(server.paths.filter { $0.contains("/v1/auth/") }, ["POST /v1/auth/refresh"], "no sign-in: that would need the passkey")
        XCTAssertEqual(s.access, .publicView)
        XCTAssertTrue(s.needsSignIn)
        XCTAssertEqual(s.home, .ready, "the public view is no lock")
        XCTAssertNil(vault.load(account: TestAccount.passkeyAddress, network: "testnet"), "the dead session goes")
        XCTAssertEqual(tally.prompts, 0)

        // Its reads still fill, in the public view; DyorHQ's history says it needs a sign-in, and asks nothing.
        let store = try XCTUnwrap(s.store)
        await store.refreshAll()
        XCTAssertNotNil(store.holdings)
        XCTAssertEqual(store.holdings?.view, "public")
        XCTAssertEqual(store.account?.view, "public")
        XCTAssertEqual(store.status(.spot), .read)
        XCTAssertEqual(store.status(.activity), .needsSignIn)
        XCTAssertFalse(server.paths.contains("GET /v1/activity"), "a history read isn't even asked")
        XCTAssertTrue(server.seen.contains { $0.path == "/v1/holdings" && $0.route.contains("address=\(TestAccount.passkeyAddress)") })
        XCTAssertEqual(tally.prompts, 0)

        // Tapping "Sign in with your passkey": one prompt, then the history reads.
        try await s.signIn()
        XCTAssertEqual(s.access, .session)
        XCTAssertEqual(tally.prompts, 1)
        await store.refreshActivity()
        XCTAssertEqual(store.status(.activity), .read)
    }

    func testA401RenewsSilentlyAndTheReadGoesThrough() async throws {
        activate(seedAddress)
        let saved = server.issueSession()
        vault.save(saved, account: seedAddress, network: "testnet")
        let s = seedSession()
        await s.resumeAtLaunch()
        // The server ends the session early (a restart, a rotated secret): the next read gets a 401.
        server.update { $0.tokens[saved.token] = nil }
        server.forget()
        let store = try XCTUnwrap(s.store)
        await store.refreshHoldings()
        XCTAssertEqual(store.holdings?.view, "owner", "renewed, then read with the new session")
        XCTAssertEqual(server.paths, ["GET /v1/holdings", "POST /v1/auth/refresh", "GET /v1/holdings"])
        XCTAssertEqual(tally.prompts, 0)
        XCTAssertEqual(tally("seedRead"), 0)
    }

    func testRenewalsAtOnceShareOneRefresh() async throws {
        activate(seedAddress)
        vault.save(server.issueSession(lifetime: 5 * 60), account: seedAddress, network: "testnet")
        let s = seedSession()
        server.update { $0.slow["/v1/auth/refresh"] = 0.3 }
        await s.resumeAtLaunch()
        server.forget()
        async let a: Void = s.renew()
        async let b: Void = s.renew()
        _ = try await (a, b)
        XCTAssertEqual(server.paths.filter { $0 == "POST /v1/auth/refresh" }.count, 1)
    }

    func testTheTimerRenewsBeforeTheSessionEndsOnlyWhileTheAppIsInFront() async throws {
        activate(seedAddress)
        // Ends 10 minutes and a moment from now: not due at launch, due a moment later.
        vault.save(server.issueSession(lifetime: LiteSession.renewalLead + 1.5), account: seedAddress, network: "testnet")
        let s = seedSession()
        await s.resumeAtLaunch()
        XCTAssertFalse(server.paths.contains("POST /v1/auth/refresh"))
        await waitUntil(10) { self.server.paths.contains("POST /v1/auth/refresh") }
        XCTAssertTrue(server.paths.contains("POST /v1/auth/refresh"), "renewed 10 minutes before the end")

        vault.save(server.issueSession(lifetime: LiteSession.renewalLead + 3), account: seedAddress, network: "testnet")
        let other = seedSession()
        await other.resumeAtLaunch()
        other.appDidEnterBackground()
        server.forget()
        try await Task.sleep(for: .seconds(4))
        XCTAssertFalse(server.paths.contains("POST /v1/auth/refresh"), "no renewal in the background")
        XCTAssertEqual(tally.prompts, 0)
    }

    /// QA's short sessions (`local-stack.sh --short-sessions`: 120-second tokens, §6.14): a token renews half-way
    /// through, never at once after a renewal, and an action or becoming active doesn't renew one that isn't due.
    func testShortLivedTokensRenewHalfWayAndNeverBackToBack() async throws {
        server.update { $0.tokenLifetime = 120 }
        activate(seedAddress)
        vault.save(server.issueSession(lifetime: 120), account: seedAddress, network: "testnet")
        let s = seedSession()
        await s.resumeAtLaunch()
        // A saved token's lifetime isn't known: within 10 minutes of its end, it renews once at launch.
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(s.lead, 60, accuracy: 1, "half of the new token's 120 seconds")
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(refreshes, 1, "one renewal never starts the next")
        try await s.ensureSession()
        s.appDidBecomeActive()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(refreshes, 1, "an action and becoming active leave a token that isn't due")
        XCTAssertEqual(authCalls, ["POST /v1/auth/refresh"])
        XCTAssertEqual(tally.prompts, 0)
    }

    /// Even a token shorter than the floor: the timer renews again no sooner than `renewalFloor`.
    func testATokenShorterThanTheFloorIsNotRenewedBackToBack() async throws {
        server.update { $0.tokenLifetime = 4 }
        activate(seedAddress)
        vault.save(server.issueSession(lifetime: 4), account: seedAddress, network: "testnet")
        let s = seedSession()
        await s.resumeAtLaunch()
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(refreshes, 1)
        XCTAssertGreaterThanOrEqual(LiteSession.renewalFloor, 30)
    }

    func testBecomingActiveRenewsOnlyWhenUnderTenMinutesAreLeft() async throws {
        activate(seedAddress)
        vault.save(server.issueSession(lifetime: 3600), account: seedAddress, network: "testnet")
        let s = seedSession()
        await s.resumeAtLaunch()
        s.appDidEnterBackground()
        s.appDidBecomeActive()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(refreshes, 0, "most of the hour is left: nothing to do")

        // Back from the background 51 minutes later: under 10 minutes are left.
        s.appDidEnterBackground()
        s.now = { Date().addingTimeInterval(51 * 60) }
        s.appDidBecomeActive()
        await waitUntil { self.refreshes == 1 }
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(authCalls, ["POST /v1/auth/refresh"], "the refresh token is enough")
        XCTAssertEqual(s.access, .session)
        XCTAssertEqual(tally.prompts, 0)
        XCTAssertEqual(tally("seedRead"), 0)
    }

    /// A 401 while the timer's renewal is under way waits for that renewal: one refresh between them.
    func testA401SharesTheTimersRenewalUnderWay() async throws {
        activate(seedAddress)
        // Due half a second after launch (10 minutes and half a second before its end).
        let saved = server.issueSession(lifetime: LiteSession.renewalLead + 0.5)
        vault.save(saved, account: seedAddress, network: "testnet")
        server.update { $0.slow["/v1/auth/refresh"] = 1.5 }
        let s = seedSession()
        await s.resumeAtLaunch()
        let store = try XCTUnwrap(s.store)
        await waitUntil { self.refreshes == 1 }
        // The timer's refresh is under way; the server refuses the old token meanwhile.
        server.update { $0.tokens[saved.token] = nil }
        await store.refreshHoldings()
        XCTAssertEqual(refreshes, 1, "the timer's renewal served the 401 too")
        XCTAssertEqual(store.holdings?.view, "owner", "the read went through with the renewed session")
        XCTAssertEqual(s.access, .session)
        XCTAssertEqual(tally.prompts, 0)
    }

    func testNoLockedStateIsReachable() async throws {
        activate(seedAddress)
        let s = seedSession()
        // No session at all, the server down, the app in the background and back: always ready, never locked.
        server.update { $0.offline = ["/v1/auth/challenge", "/v1/auth/verify"] }
        await s.resumeAtLaunch()
        XCTAssertEqual(s.home, .ready)
        XCTAssertEqual(s.state, .ready)
        s.appDidEnterBackground()
        s.appDidBecomeActive()
        await s.refreshHome()
        XCTAssertEqual(s.home, .ready)
        XCTAssertEqual(s.state, .ready)
        for state in [s.state] {
            switch state {
            case .idle, .running, .waiting, .ready, .unavailable, .failed: break
            }
        }
        for phase in [s.home] {
            switch phase {
            case .loading, .ready, .paused: break
            }
        }
        XCTAssertEqual(tally.prompts, 0)
    }

    // MARK: - The silent check

    func testAPausedServiceOrATooOldBuildFailsBeforeAnyPrompt() async throws {
        server.update { $0.enabled = false }
        var s = seedSession()
        await s.run()
        XCTAssertEqual(s.state, .unavailable(.paused))
        XCTAssertEqual(s.home, .paused(.paused))
        XCTAssertFalse(LiteSession.Failure.paused.canRetry)

        server.update {
            $0.enabled = true
            $0.minBuild = 24
        }
        s = seedSession()
        await s.run()
        XCTAssertEqual(s.state, .unavailable(.updateRequired))

        server.update {
            $0.minBuild = 1
            $0.sponsor = "GDIFFERENTSPONSOR"
        }
        s = seedSession()
        await s.run()
        XCTAssertEqual(s.state, .unavailable(.updateRequired))
        XCTAssertEqual(tally.prompts, 0)
        XCTAssertEqual(tally("seedRead"), 0)
    }

    func testOfflineAtTheCheckIsRetriedFromTheStart() async throws {
        server.update { $0.offline = ["/v1/config"] }
        let s = seedSession()
        await s.run()
        XCTAssertEqual(s.state, .failed(nil, .offline))
        server.update { $0.offline = [] }
        await s.retry()
        XCTAssertEqual(s.state, .ready)
    }

    func testAFailedSetupSaysNothingWasSpentAndRetries() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        backend.failure = PlanRunner.Failure.refused(step: "Enable USDC", reason: "test")
        let s = seedSession()
        await s.run()
        await s.join(invite: "x") // not waiting for an invite: ignored
        XCTAssertEqual(s.state, .waiting(.setUp))
        await s.setUp()
        XCTAssertEqual(s.state, .failed(.setUp, .setUpFailed))
        XCTAssertEqual(LiteSession.Failure.setUpFailed.errorDescription, tr("Couldn't set up your Stellar account. Nothing was spent."))
        backend.failure = nil
        await s.retry()
        XCTAssertEqual(s.state, .ready)
        XCTAssertEqual(tally("owner"), 2, "each Set Up is its own confirmed action")
    }

    /// Enable USDC is user-paid (§4.1): once its transaction reached the network the setup never says nothing was spent.
    func testASetupStepThatReachedTheNetworkNeverSaysNothingWasSpent() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
        }
        backend.failureAfterSending = PlanRunner.Failure.failedOnChain(step: "Enable USDC", hash: "h", error: "op_low_reserve")
        let s = seedSession(passcode: false)
        await s.run()
        await s.setUp()
        XCTAssertEqual(s.state, .failed(.setUp, .server(tr("Not enough XLM for Stellar's minimum balance."))))

        let timedOut = PlanRunner.Failure.timedOut(step: "Enable USDC", hash: "h")
        backend.failureAfterSending = timedOut
        await s.retry()
        XCTAssertEqual(s.state, .failed(.setUp, .server(LiteErrorText.describe(timedOut))), "sent and not seen yet: it may still land")

        // Sent and confirmed, but the account doesn't read as set up yet.
        backend.failureAfterSending = nil
        backend.afterRun = nil
        await s.retry()
        XCTAssertEqual(s.state, .failed(.setUp, .server(tr("Your Stellar account isn't ready yet. Try again in a moment."))))
        XCTAssertEqual(backend.plans, ["setup", "setup", "setup"])
    }

    func testASetupShownAsDyorHQsNeverRunsAtACostToTheUser() async throws {
        server.update {
            $0.exists = false
            $0.usdc = false
            // The server answers the setup with a step the user would pay, whatever it shows before the tap.
            $0.plan = FakeLite.plan(id: "setup", steps: [("s1", "trust", "Enable USDC", 100_000)], payer: "user")
        }
        let s = seedSession()
        await s.run()
        XCTAssertEqual(s.setupFee?.paidByDyorHQ, true, "what is shown before the tap")
        XCTAssertEqual(s.setupFee?.userMax, 0)
        await s.setUp()
        // Refused before anything is signed or sent: "Couldn't set up… Nothing was spent."
        XCTAssertEqual(s.state, .failed(.setUp, .setUpFailed))
        XCTAssertEqual(backend.plans, [], "the plan never ran")
        XCTAssertEqual(tally("seedRead"), 1, "the sign-in's one read; nothing signed for the setup")

        // Answered as DyorHQ's, it runs, held to the fee of 0 it was shown at.
        server.update { $0.plan = FakeLite.plan(id: "setup", steps: [("s1", "trust", "Enable USDC", 100_000)], payer: "sponsor") }
        await s.retry()
        XCTAssertEqual(s.state, .ready, "\(s.steps)")
        XCTAssertEqual(backend.lastFees?.maxFee("s1"), 0, "the step must be built with no fee of the user's")
        XCTAssertEqual(backend.lastFees?.paidByDyorHQ, true)
        XCTAssertEqual(s.setupFee?.userMax, 0)
    }

    // MARK: - Sign out

    func testSignOutRevokesErasesAndMakesTheNextSwitchASignIn() async throws {
        activate(seedAddress)
        let saved = server.issueSession()
        vault.save(saved, account: seedAddress, network: "testnet")
        let s = seedSession()
        var signedOut: String?
        s.onSignOut = { signedOut = $0 }
        await s.resumeAtLaunch()
        await s.signOut()
        XCTAssertEqual(server.seen.last { $0.path == "/v1/auth/signout" }?.json["refreshToken"], saved.refreshToken, "the family is revoked")
        XCTAssertNil(vault.load(account: seedAddress, network: "testnet"))
        XCTAssertNil(s.store, "the figures go")
        XCTAssertEqual(signedOut, seedAddress)
        XCTAssertEqual(s.plan(), .setup([.signIn]))
        XCTAssertEqual(s.access, .publicView)
        XCTAssertNotEqual(s.home, .ready)

        // The next switch: the sign-in only, silent for a seed account; then instant again.
        await s.run()
        XCTAssertEqual(s.state, .ready)
        XCTAssertEqual(s.plan(), .instant)
        XCTAssertEqual(tally.prompts, 0)
    }

    /// Sign out of Stellar while a renewal is under way: the renewal keeps nothing it brings back, and the token it rotated
    /// in is revoked with the rest; nothing renews the account afterwards.
    func testSigningOutDuringARenewalStaysSignedOut() async throws {
        activate(seedAddress)
        vault.save(server.issueSession(), account: seedAddress, network: "testnet")
        let s = seedSession()
        await s.resumeAtLaunch()
        server.forget()
        server.update { $0.slow["/v1/auth/refresh"] = 0.6 }
        let renewing = Task { try? await s.renew() }
        await waitUntil { self.refreshes == 1 }
        await s.signOut()
        await renewing.value
        XCTAssertEqual(authCalls, ["POST /v1/auth/refresh", "POST /v1/auth/signout"], "no sign-in in the refresh's place")
        XCTAssertTrue(defaults.bool(forKey: LiteSession.signedOutKey(seedAddress)))
        XCTAssertNil(vault.load(account: seedAddress, network: "testnet"))
        XCTAssertEqual(s.plan(), .setup([.signIn]))
        XCTAssertEqual(s.access, .publicView)
        XCTAssertNil(s.store)
        XCTAssertTrue(server.current.refreshTokens.isEmpty, "the refresh token the renewal rotated in is revoked")
        let held = await s.api.token
        XCTAssertNil(held, "the API keeps no session")

        try? await s.renew()
        XCTAssertEqual(authCalls.count, 2, "a signed-out account doesn't renew")
        XCTAssertEqual(tally.prompts, 0)
    }

    /// The same while the server refuses the refresh: a seed account would then sign in silently, but not once it signed
    /// out.
    func testARefusedRefreshDuringSignOutStartsNoSignIn() async throws {
        activate(seedAddress)
        let saved = server.issueSession(lifetime: -60)
        vault.save(LiteSavedSession(token: saved.token, expiresAt: saved.expiresAt, refreshToken: "lrt_gone"), account: seedAddress, network: "testnet")
        server.update { $0.slow["/v1/auth/refresh"] = 0.6 }
        let s = seedSession()
        let launching = Task { await s.resumeAtLaunch() }
        await waitUntil { self.refreshes == 1 }
        await s.signOut()
        await launching.value
        XCTAssertEqual(authCalls, ["POST /v1/auth/refresh", "POST /v1/auth/signout"])
        XCTAssertTrue(defaults.bool(forKey: LiteSession.signedOutKey(seedAddress)))
        XCTAssertNil(vault.load(account: seedAddress, network: "testnet"))
        XCTAssertEqual(s.plan(), .setup([.signIn]))
        XCTAssertEqual(s.access, .publicView)
        XCTAssertEqual(tally("seedRead"), 0, "nothing was signed")
    }

    func testAPasskeyAccountSignedOutSignsInWithOnePromptAndSpendsNothing() async throws {
        activate(TestAccount.passkeyAddress)
        defaults.set(true, forKey: LiteSession.signedOutKey(TestAccount.passkeyAddress))
        let s = passkeySession(known: true)
        XCTAssertEqual(s.plan(), .setup([.signIn]))
        await s.run()
        XCTAssertEqual(s.state, .ready)
        XCTAssertEqual(tally.prompts, 1)
        XCTAssertEqual(backend.plans, [], "already set up: nothing is sent")
        XCTAssertFalse(s.holdsSigner)
        XCTAssertEqual(tally("reason:\(tr("Sign in to DyorHQ on Stellar"))"), 1, "the prompt says it only signs in")
        XCTAssertEqual(tally("reason:\(tr("Set up your Stellar account"))"), 0)
    }

    /// A passkey account set up on this iPhone and signed out of Stellar whose account isn't set up on the server any
    /// more (a testnet reset, USDC's trust line removed elsewhere): its sign-in only signs in, then the run waits for the
    /// Set Up tap with its price, as a seed account's does (§8.14). Nothing is claimed, activated or signed before it.
    func testAPasskeyAccountSignedOutWhoseAccountIsGoneWaitsForTheSetUpTap() async throws {
        activate(TestAccount.passkeyAddress)
        defaults.set(true, forKey: LiteSession.signedOutKey(TestAccount.passkeyAddress))
        server.update {
            $0.exists = true
            $0.usdc = false
            $0.claimed = false
        }
        let s = passkeySession(known: true)
        await s.run()
        XCTAssertEqual(s.state, .waiting(.setUp), "\(s.steps)")
        XCTAssertEqual(steps(s), [.signIn, .setUp])
        XCTAssertEqual(status(s, .signIn), .done)
        XCTAssertNotNil(s.setupFee, "priced before the tap")
        XCTAssertFalse(server.paths.contains { $0.hasPrefix("POST /v1/account/") }, "nothing claimed or activated before the tap")
        XCTAssertEqual(backend.plans, [])
        XCTAssertEqual(tally.prompts, 1)
        XCTAssertEqual(tally("reason:\(tr("Sign in to DyorHQ on Stellar"))"), 1, "the prompt said it only signs in")
        XCTAssertFalse(s.holdsSigner, "nothing is held while it waits")

        // The tap: the sign-in's session serves it, and Enable USDC asks for the passkey itself.
        await s.setUp()
        XCTAssertEqual(s.state, .ready, "\(s.steps)")
        XCTAssertEqual(server.paths.filter { $0.hasPrefix("POST /v1/account/") }, ["POST /v1/account/activate"])
        XCTAssertEqual(backend.plans, ["setup"])
        XCTAssertEqual(backend.signatures, 1)
        XCTAssertEqual(tally("ceremony"), 1, "no second sign-in")
        XCTAssertEqual(tally.prompts, 2, "the sign-in's, then the tap's for Enable USDC")
        XCTAssertFalse(s.holdsSigner)
    }

    /// The same account's tap after the session the sign-in got has ended: one ceremony for the setup, which says so,
    /// signs in again and then enables USDC with no wait in between.
    func testThatSetUpTapAfterItsSessionEndedSignsInAgainAndSetsUpInOneCeremony() async throws {
        activate(TestAccount.passkeyAddress)
        defaults.set(true, forKey: LiteSession.signedOutKey(TestAccount.passkeyAddress))
        server.update {
            $0.exists = true
            $0.usdc = false
        }
        let s = passkeySession(known: true)
        await s.run()
        XCTAssertEqual(s.state, .waiting(.setUp))
        s.now = { Date().addingTimeInterval(2 * 3600) }

        await s.setUp()
        XCTAssertEqual(s.state, .ready, "\(s.steps)")
        XCTAssertEqual(tally("ceremony"), 2)
        XCTAssertEqual(tally.prompts, 2, "the run's sign-in, then the tap's one ceremony")
        XCTAssertEqual(tally("reason:\(tr("Set up your Stellar account"))"), 1, "the tap's prompt says it sets up")
        XCTAssertEqual(server.paths.filter { $0 == "POST /v1/auth/verify" }.count, 2)
        XCTAssertEqual(backend.plans, ["setup"])
        XCTAssertEqual(backend.signatures, 1, "the ceremony's signer signed Enable USDC")
        XCTAssertFalse(s.holdsSigner)
    }

    // MARK: - Errors

    func testFailureCopyAndRetryability() {
        XCTAssertEqual(LiteSession.failure(for: LiteAPIError.transport("x")), .offline)
        XCTAssertEqual(LiteSession.failure(for: URLError(.timedOut)), .offline)
        XCTAssertEqual(LiteSession.failure(for: KeyError.badMnemonic), .otherAccountsKey)
        XCTAssertEqual(LiteSession.failure(for: LiteAPIError.server(status: 403, code: "bad_invite", message: "refused")), .inviteRejected)
        XCTAssertEqual(LiteSession.failure(for: LiteAPIError.server(status: 400, code: "friendbot_slow", message: "Testnet is slow to create the account. Try again in a minute.")),
                       .server("Testnet is slow to create the account. Try again in a minute."))
        XCTAssertEqual(LiteSession.failure(for: NSError(domain: "com.apple.LocalAuthentication", code: -2)), .cancelled)
        XCTAssertEqual(LiteSession.setUpFailure(for: PlanRunner.Failure.refused(step: "Enable USDC", reason: "test")), .setUpFailed, "refused before it was sent")
        XCTAssertEqual(LiteSession.setUpFailure(for: LiteAPIError.decoding("an answer")), .setUpFailed)
        let timedOut = PlanRunner.Failure.timedOut(step: "Enable USDC", hash: "h")
        XCTAssertEqual(LiteSession.setUpFailure(for: timedOut), .server(LiteErrorText.describe(timedOut)), "sent: it may still land, its fee is spent")
        XCTAssertEqual(LiteSession.setUpFailure(for: PlanRunner.Failure.failedOnChain(step: "Enable USDC", hash: "h", error: "tx_insufficient_balance")),
                       .server(tr("Not enough XLM for the network fee. Swap some of what you hold for XLM first.")))
        XCTAssertEqual(LiteSession.setUpFailure(for: PlanRunner.Failure.overLimit(asset: "C"), sent: true),
                       .server(LiteErrorText.describe(PlanRunner.Failure.overLimit(asset: "C"))), "an earlier step was sent")
        XCTAssertEqual(LiteSession.setUpFailure(for: LiteSession.Failure.setUpFailed, sent: true), .server(tr("Your Stellar account isn't ready yet. Try again in a moment.")))
        XCTAssertEqual(LiteSession.setUpFailure(for: LiteAPIError.transport("x")), .offline)
        for failure in [LiteSession.Failure.paused, .updateRequired, .accessRevoked, .keyNotOnDevice] { XCTAssertFalse(failure.canRetry) }
        for failure in [LiteSession.Failure.offline, .cancelled, .otherAccountsKey, .inviteRejected, .rateLimited, .setUpFailed, .server("x")] {
            XCTAssertTrue(failure.canRetry)
        }
        XCTAssertEqual(LiteSession.Failure.needsPasskey, .server(tr("Sign in with your passkey to continue.")))
    }
}
