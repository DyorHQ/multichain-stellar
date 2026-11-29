// Every action reviews before it signs (docs/DESIGN-stellar-native.md §2.4): each screen that starts one opens the review
// sheet (`StellarConfirmationSheet`, or Claim All's own), which builds the plan and reads the account, and signs and
// sends nothing until its Confirm. Face ID, the passcode or the passkey is asked then, once per action (Claim All: once
// per claim).
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import SwiftUI
import UIKit
import XCTest

@MainActor
final class StellarReviewConfirmTests: XCTestCase {
    // MARK: - Every entry point

    /// The Lite screens' sources, read from this checkout.
    private func lite(_ path: String) throws -> String {
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { folder.deleteLastPathComponent() } // StellarReviewConfirmTests.swift → Tests → Internal → ios
        return try String(contentsOf: folder.appendingPathComponent("DyorHQ/Lite/\(path)"), encoding: .utf8)
    }

    /// Every Lite source, by its path below DyorHQ/Lite.
    private func liteSources() throws -> [(path: String, text: String)] {
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { folder.deleteLastPathComponent() }
        let root = folder.appendingPathComponent("DyorHQ/Lite")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return try files.filter { $0.pathExtension == "swift" }.map { url in
            (String(url.path.dropFirst(root.path.count + 1)), try String(contentsOf: url, encoding: .utf8))
        }
    }

    /// Each action's screen opens the review sheet: Send, Transfer, Enable a token, Swap (the starter swap opens Swap
    /// itself), Earn's deposit and withdrawal, Disperse, a launch's creation, every launch action (buy, sell, refund,
    /// graduate, a delay, refunds opened, claims, the fee recipient's change, its veto and its apply), a single claim on
    /// My Launchpad, and Claim All with its own review.
    func testEveryActionOpensTheReviewSheet() throws {
        let screens: [(path: String, sheets: Int, actions: String)] = [
            ("Wallet/StellarSendSheet.swift", 1, "Send"),
            ("Wallet/StellarTransferSheet.swift", 1, "Transfer"),
            ("Wallet/StellarReceiveSheet.swift", 1, "Enable a token"),
            ("Trade/StellarSwapView.swift", 1, "Swap, the starter swap too"),
            ("Trade/StellarEarnView.swift", 1, "Earn deposit and withdrawal"),
            ("Disperse/StellarDisperseView.swift", 1, "Disperse"),
            ("Launch/StellarCreateLaunchView.swift", 1, "Launch create"),
            ("Launch/StellarLaunchDetailView.swift", 11, "a launch's buy, sell, refund, graduate, delay, refunds, claims and recipient changes"),
            ("Launch/StellarLaunchpadProfileView.swift", 1, "a single claim"),
        ]
        for screen in screens {
            let text = try lite(screen.path)
            XCTAssertEqual(text.components(separatedBy: "StellarConfirmationSheet(").count - 1, screen.sheets, screen.actions)
        }
        XCTAssertTrue(try lite("Launch/StellarLaunchpadProfileView.swift").contains("struct StellarClaimAllSheet: View {"), "Claim All's own review")
    }

    /// Nothing but the review runs a plan: only the review sheet's run and Claim All's (each claim's own) start one, and
    /// only the sheet's run hands it to the store. A screen that ran a plan itself would sign without a review.
    func testOnlyTheReviewRunsAPlan() throws {
        for (path, text) in try liteSources() {
            let runs = text.components(separatedBy: "StellarReviewRun()").count - 1
            switch path {
            case "Wallet/StellarConfirmationSheet.swift", "Launch/StellarLaunchpadProfileView.swift": XCTAssertEqual(runs, 1, path)
            default: XCTAssertEqual(runs, 0, path)
            }
            let storeRuns = ["store.run(", "store?.run(", "PlanRunner(", ".execute("].map { text.components(separatedBy: $0).count - 1 }.reduce(0, +)
            XCTAssertEqual(storeRuns, path == "Wallet/StellarConfirmationSheet.swift" ? 1 : 0, path)
        }
        // The sheet runs the plan from Confirm alone: its tasks build the plan and read the account.
        let sheet = try lite("Wallet/StellarConfirmationSheet.swift")
        XCTAssertEqual(sheet.components(separatedBy: "await confirm()").count - 1, 1, "Confirm's button")
        XCTAssertTrue(sheet.contains("do { action = try await build() } catch { buildError = LiteErrorText.describe(error) }"))
        XCTAssertTrue(sheet.contains(".task { await readAccount() }"))
    }

    // MARK: - The sheets wait for Confirm

    /// A signed-in account on `server`, whose key counts each time it is asked for, and the app's objects the sheets
    /// read from their environment (nobody is signed in to these).
    private func signedIn(_ server: ReviewServer) async throws -> (session: LiteSession, store: LiteStore, signs: Counter, app: Session) {
        let seed = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let address = try StellarSigner(seed: seed).address
        server.account = address
        let signs = Counter()
        UserDefaults.standard.set(true, forKey: LiteSession.activatedKey(address))
        addTeardownBlock {
            server.stop()
            StellarKeychain.erase(account: address)
            UserDefaults.standard.removeObject(forKey: LiteSession.activatedKey(address))
        }
        let keys = GatedSeedKeyProvider(address: address, methodLabel: "Email & Password", network: "testnet", seed: {
            signs.add()
            return seed
        }, ownerCheck: StellarOwnerCheck(canAuthenticate: { true }, authenticate: { _ in true }))
        let session = LiteSession(env: server.environment, stellarAddress: address, keys: keys)
        addTeardownBlock { withExtendedLifetime(session) {} }
        await session.resumeAtLaunch()
        let store = try XCTUnwrap(session.store)
        let blank = AppConfig.current
        let config = AppConfig(privyAppID: "", privyClientID: "", rpcURLs: blank.rpcURLs, enableSocialLogins: false, enablePasskeys: false,
                               perplBuilderID: blank.perplBuilderID, launchpad: blank.launchpad, moments: blank.moments,
                               supabaseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:9")), supabaseKey: "", walletExportURL: nil,
                               auroraFeeRecipient: nil)
        return (session, store, signs, Session(config: config, backend: SocialSession(config: config)))
    }

    /// `view` in a window of its own above the app's, until the test ends.
    private func host(_ view: some View) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first, "no window scene")
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.windowLevel = .normal + 1
        window.makeKeyAndVisible()
        addTeardownBlock { window.isHidden = true }
        return window
    }

    /// Waits up to `seconds` for `done`.
    private func wait(_ seconds: TimeInterval, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !done() { try await Task.sleep(for: .milliseconds(100)) }
    }

    /// The button labelled `label` on `window`'s screen, as VoiceOver reads it: nil when there is none, or none on.
    private func button(_ label: String, on window: UIWindow) -> NSObject? {
        func search(_ element: NSObject, depth: Int) -> NSObject? {
            guard depth < 60 else { return nil }
            if element.accessibilityLabel == label, element.accessibilityTraits.contains(.button),
               !element.accessibilityTraits.contains(.notEnabled) { return element }
            var children: [NSObject] = (element.accessibilityElements as? [NSObject]) ?? []
            let count = element.accessibilityElementCount()
            if children.isEmpty, count != NSNotFound, count > 0 {
                children = (0..<count).compactMap { element.accessibilityElement(at: $0) as? NSObject }
            }
            if let view = element as? UIView { children += view.subviews }
            for child in children { if let found = search(child, depth: depth + 1) { return found } }
            return nil
        }
        return search(window, depth: 0)
    }

    /// Taps the button labelled `label` once it is on: false when it never was within `seconds`.
    private func tap(_ label: String, on window: UIWindow, within seconds: TimeInterval = 20) async throws -> Bool {
        var found: NSObject?
        try await wait(seconds) { found = button(label, on: window); return found != nil }
        return found?.accessibilityActivate() ?? false
    }

    /// The review sheet, hosted against a Lite server: it builds the plan and reads the account, and then waits. Nothing
    /// asks the server to build the step, nothing is signed and nothing is submitted while Confirm hasn't been tapped.
    /// Then Confirm is tapped, and the run asks for the step's build: a sheet that ran on its own would have asked before.
    func testTheReviewSignsAndSendsNothingBeforeConfirm() async throws {
        let server = ReviewServer()
        let (session, store, signs, app) = try await signedIn(server)
        let signedBefore = signs.value
        let seenBefore = server.requests.count
        let to = StrKey.accountID([UInt8](repeating: 9, count: 32))
        let sheet = StellarConfirmationSheet(title: "Review Send", confirmTitle: "Send", build: {
            try await store.sendPlan(asset: "XLM", to: to, amount: 10_000_000, memo: nil)
        }, onDone: {}) { EmptyView() }
            .environment(\.stellarSession, session)
            .environment(app)
            .environment(Router())
        let window = try host(sheet)

        // The review: its plan built and the account read.
        func asked(_ method: String, _ path: String) -> Bool { server.requests.dropFirst(seenBefore).contains { $0.method == method && $0.path == path } }
        try await wait(20) { asked("POST", "/v1/send") && asked("GET", "/v1/account") }
        XCTAssertTrue(asked("POST", "/v1/send"), "the review built its plan")
        XCTAssertTrue(asked("GET", "/v1/account"), "and read the account")
        // Then it waits for Confirm, however long.
        try await Task.sleep(for: .seconds(3))
        let after = server.requests.dropFirst(seenBefore).map { "\($0.method) \($0.path)" }
        XCTAssertFalse(after.contains { $0.contains("/steps/") || $0.contains("/tx/submit") }, "nothing built for signing or sent: \(after)")
        XCTAssertEqual(signs.value, signedBefore, "the key was never asked for")

        // Confirm is on, and once tapped the run asks for the step: what the wait above would have seen of a sheet that
        // ran on its own.
        let tapped = try await tap("Send", on: window)
        XCTAssertTrue(tapped, "Confirm came on once the plan was built and the account read")
        try await wait(10) { server.requests.dropFirst(seenBefore).contains { $0.path.contains("/steps/") } }
        XCTAssertTrue(server.requests.dropFirst(seenBefore).contains { $0.method == "POST" && $0.path == "/v1/plans/review-plan/steps/s1/build" },
                      "Confirm ran the plan: \(server.requests.dropFirst(seenBefore).map(\.path))")
    }

    /// Claim All's own sheet, hosted against a Lite server as the app opens it: it builds each claim's plan and reads the
    /// account, and then waits, asking for no step and the key never. Then Claim All is tapped, and the first claim's run
    /// asks for its step's build.
    func testClaimAllSendsNothingBeforeItsConfirm() async throws {
        let server = ReviewServer()
        let (session, store, signs, app) = try await signedIn(server)
        let signedBefore = signs.value
        let seenBefore = server.requests.count
        let tokens = ["CA1", "CA2"]
        let claims = zip(tokens, ["AAA", "BBB"]).map { token, symbol in
            StellarLaunchClaim(kind: .creator(token: token, symbol: symbol, retired: true), amount: "1 XLM", usd: nil, current: true)
        }
        let suite = "review-confirm-\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let sheet = StellarClaimAllSheet(claims: claims, account: store.address, build: { claim in
            guard case .creator(let token, _, _) = claim.kind, let action = try await store.claimPlan(tokens: [token]).first else {
                throw LiteAPIError.decoding("the claim")
            }
            return action
        }, estimate: { _ in nil }, keepBack: { _ in nil }, holdsFees: store.feeCeilings, onClaimed: { _ in }, onDone: {})
            .environment(\.stellarSession, session)
            .environment(app)
            .environment(settings)
            .environment(Router())
        let window = try host(sheet)

        // The review: both plans built and the account read.
        func builds() -> Int { server.requests.dropFirst(seenBefore).filter { $0.method == "POST" && $0.path == "/v1/launches/build" }.count }
        func asked(_ method: String, _ path: String) -> Bool { server.requests.dropFirst(seenBefore).contains { $0.method == method && $0.path == path } }
        try await wait(20) { builds() == 2 && asked("GET", "/v1/account") }
        XCTAssertEqual(builds(), 2, "each claim's plan, built for the review")
        XCTAssertTrue(asked("GET", "/v1/account"), "and the account read")
        // Then it waits for Claim All, however long.
        try await Task.sleep(for: .seconds(3))
        let after = server.requests.dropFirst(seenBefore).map { "\($0.method) \($0.path)" }
        XCTAssertFalse(after.contains { $0.contains("/steps/") || $0.contains("/tx/submit") }, "no claim built for signing or sent: \(after)")
        XCTAssertEqual(signs.value, signedBefore, "the key was never asked for")

        // Claim All is on, and once tapped the first claim's run asks for its step.
        let tapped = try await tap("Claim All", on: window)
        XCTAssertTrue(tapped, "Claim All came on once the plans were built and the account read")
        try await wait(10) { server.requests.dropFirst(seenBefore).contains { $0.path.contains("/steps/") } }
        XCTAssertTrue(server.requests.dropFirst(seenBefore).contains { $0.method == "POST" && $0.path.hasPrefix("/v1/plans/claim-plan-") && $0.path.hasSuffix("/steps/s1/build") },
                      "Claim All ran the first claim: \(server.requests.dropFirst(seenBefore).map(\.path))")
    }
}

/// Counts calls, from any thread.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

/// A Lite server for the review's tests, on a host of its own under `.stellar-earn.test` (`EarnStub` answers those): the
/// config, the fees, a seed account's sign-in, the account (`account`'s, from StellarKit's fixture), a send's plan and a
/// claim's plan, each of one step not built yet. It keeps every request; anything else, a step's build included, is a
/// 404.
private final class ReviewServer: @unchecked Sendable {
    let host = "lite-\(UUID().uuidString.lowercased()).stellar-earn.test"
    private let lock = NSLock()
    private var seen: [EarnServer.Request] = []
    private var address = ""

    init() {
        URLProtocol.registerClass(EarnStub.self)
        EarnStub.serve(host: host) { [self] in answer($0) }
    }

    var environment: LiteEnvironment { LiteEnvironment(apiURL: URL(string: "https://\(host)/lite")!, pinned: .testnet, buildNumber: 1000) }
    var requests: [EarnServer.Request] { lock.withLock { seen } }
    var account: String {
        get { lock.withLock { address } }
        set { lock.withLock { address = newValue } }
    }

    func stop() { EarnStub.serve(host: host, nil) }

    private func answer(_ request: EarnServer.Request) -> (status: Int, body: Data) {
        let address = lock.withLock {
            seen.append(request)
            return self.address
        }
        switch (request.method, request.path) {
        case ("GET", "/v1/config"): return (200, Data(Self.config.utf8))
        case ("GET", "/v1/fees"): return (200, Self.fixture("fees"))
        case ("POST", "/v1/auth/challenge"):
            let nonce = "review-nonce-0123456789"
            let message = ["DyorHQ Lite sign-in", "Network: testnet", "Address: \(address)", "Nonce: \(nonce)", "Issued: \(Self.time(0))"].joined(separator: "\n")
            return (200, try! JSONSerialization.data(withJSONObject: ["nonce": nonce, "message": message, "expiresAt": Self.time(300)]))
        case ("POST", "/v1/auth/verify"):
            let body: [String: Any] = ["token": "jwt-review", "expiresAt": Self.time(3600), "refreshToken": "lrt_review", "refreshExpiresAt": Self.time(30 * 86_400),
                                       "tester": ["address": "G", "label": NSNull()]]
            return (200, try! JSONSerialization.data(withJSONObject: body))
        case ("GET", "/v1/account"):
            guard var json = (try? JSONSerialization.jsonObject(with: Self.fixture("account"))) as? [String: Any] else { return (500, Data()) }
            json["address"] = address
            return (200, (try? JSONSerialization.data(withJSONObject: json)) ?? Data())
        case ("POST", "/v1/send"):
            let step: [String: Any] = ["id": "s1", "label": "Send XLM", "status": "pending", "stepKind": "payment", "maxFee": "100", "feePayer": "user",
                                       "reserveDelta": 0]
            let plan: [String: Any] = ["planId": "review-plan", "kind": "send", "expiresAt": Self.time(600), "steps": [step],
                                       "fees": ["userMax": "100", "sponsored": false, "newReserves": 0]]
            return (200, try! JSONSerialization.data(withJSONObject: plan))
        case ("POST", "/v1/launches/build"):
            // A creator fee claim on the retired launchpad: one step, not built yet, a plan id of its own each time.
            let step: [String: Any] = ["id": "s1", "label": "Claim", "status": "pending", "stepKind": "launch_claim", "maxFee": "100", "feePayer": "user",
                                       "reserveDelta": 0]
            let plan: [String: Any] = ["planId": "claim-plan-\(UUID().uuidString.lowercased())", "kind": "launch", "expiresAt": Self.time(600),
                                       "steps": [step], "fees": ["userMax": "100", "sponsored": false, "newReserves": 0]]
            return (200, try! JSONSerialization.data(withJSONObject: plan))
        default:
            return (404, try! JSONSerialization.data(withJSONObject: ["error": ["code": "not_found", "message": "No such route."]]))
        }
    }

    /// StellarKit's API fixture `name`.
    private static func fixture(_ name: String) -> Data {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() } // the file → Tests → Internal → ios → app → the checkout
        return (try? Data(contentsOf: root.appending(path: "ios/Packages/StellarKit/Tests/LiteClientTests/Fixtures/\(name).json"))) ?? Data()
    }

    private static let config = """
        {"network":"testnet","passphrase":"Test SDF Network ; September 2015","rpcUrl":"http://127.0.0.1:9/rpc",
         "horizonUrl":"http://127.0.0.1:9/horizon","activation":"friendbot","sponsor":"\(PinnedContracts.testnet.sponsor)",
         "assets":[{"id":"XLM","code":"XLM","name":"Stellar Lumens","decimals":7,"contract":"CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC","classic":"native","note":null}],
         "contracts":{"launchpad":null,"soroswapRouter":"C","blendPools":[]},"allowlist":{},
         "bridge":{"routes":[],"monad":null},"flags":{"enabled":true},"minBuild":1,"inviteRequired":false,"faucet":{"amount":"10000"}}
        """

    /// `seconds` from now, as the API writes times.
    private static func time(_ seconds: TimeInterval) -> String { ISO8601DateFormatter().string(from: Date().addingTimeInterval(seconds)) }
}
