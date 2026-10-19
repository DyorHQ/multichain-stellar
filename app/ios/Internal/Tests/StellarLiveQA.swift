// Where a live test may launch a coin or publish a Moment (docs/DESIGN-stellar-parity.md §6.16): on the testnet-qa
// deployment only. The live deployment's launchpad and Moments are the ones every phone's board and feed read through
// the hosted indexer, so a test coin or Moment made there is shown to everyone. Such a test runs against a local stack
// started with `local-stack.sh start --deployment testnet-qa` (TEST_RUNNER_LITE_API), from a Debug build that pins
// testnet-qa (generated with its pins, built with LITE_PINNED=testnet-qa), and is skipped anywhere else.
@testable import DyorHQ
import DyorLite
import StellarKit
import XCTest

enum StellarLiveQA {
    /// testnet-qa's Lite server (TEST_RUNNER_LITE_API) and the pins this build signs for there. Skips the test unless the
    /// build pins testnet-qa and the server serves it (its `/v1/config` deployment).
    @MainActor
    static func server(_ variables: [String: String] = ProcessInfo.processInfo.environment) async throws -> (base: URL, pinned: PinnedContracts) {
        guard let base = variables["LITE_API"].flatMap(URL.init(string:)) else { throw XCTSkip("LITE_API not set") }
        let pinned = LiteGate.pinned
        let qa = pinsTestnetQA(pinned)
        // The server is asked which deployment it serves only by a build that could sign there.
        let served = qa ? try await LiteAPI(baseURL: base, network: pinned.network.name).config(timeout: 10).deployment?.id : nil
        if let refusal = refusal(served: served, pinsTestnetQA: qa) { throw XCTSkip(refusal) }
        return (base, pinned)
    }

    /// Why a live test may not launch or publish against a server that serves the deployment `served` from a build that
    /// pins testnet-qa or not; nil on testnet-qa.
    static func refusal(served: String?, pinsTestnetQA: Bool) -> String? {
        guard pinsTestnetQA else {
            return "coins and Moments are made on testnet-qa only: this build doesn't pin it (generate with its pins, build with LITE_PINNED=testnet-qa)"
        }
        guard served == "testnet-qa" else {
            return "coins and Moments are made on testnet-qa only: this server serves \(served ?? "no named deployment") (start it with --deployment testnet-qa)"
        }
        return nil
    }

    /// Whether `pinned` are testnet-qa's: only a Debug build generated with them has them (STELLAR_QA_PINS).
    static func pinsTestnetQA(_ pinned: PinnedContracts) -> Bool {
        #if STELLAR_QA_PINS
        return pinned == .testnetQA
        #else
        return false
        #endif
    }
}

@MainActor
final class StellarLiveQATests: XCTestCase {
    func testCoinsAndMomentsAreMadeOnTestnetQAOnly() {
        XCTAssertNil(StellarLiveQA.refusal(served: "testnet-qa", pinsTestnetQA: true))
        XCTAssertEqual(StellarLiveQA.refusal(served: "testnet", pinsTestnetQA: true),
                       "coins and Moments are made on testnet-qa only: this server serves testnet (start it with --deployment testnet-qa)")
        XCTAssertNotNil(StellarLiveQA.refusal(served: nil, pinsTestnetQA: true))
        XCTAssertEqual(StellarLiveQA.refusal(served: "testnet-qa", pinsTestnetQA: false),
                       "coins and Moments are made on testnet-qa only: this build doesn't pin it (generate with its pins, build with LITE_PINNED=testnet-qa)")
        XCTAssertFalse(StellarLiveQA.pinsTestnetQA(.testnet), "the live deployment's pins")
    }

    /// A build without testnet-qa's pins (every build of this repository: they are written only where the owner allows
    /// that deployment) skips a live launch or publish before it asks anything of the server.
    func testABuildWithoutTestnetQAsPinsSkipsBeforeAskingTheServer() async throws {
        guard !StellarLiveQA.pinsTestnetQA(LiteGate.pinned) else { throw XCTSkip("this build pins testnet-qa") }
        do {
            // Port 9 (discard) answers nothing: a request would fail, not skip.
            _ = try await StellarLiveQA.server(["LITE_API": "http://127.0.0.1:9/lite"])
            XCTFail("a build without testnet-qa's pins may not launch or publish")
        } catch is XCTSkip {}
        do {
            _ = try await StellarLiveQA.server([:])
            XCTFail("no server")
        } catch is XCTSkip {}
    }

    /// Every test here that launches a coin or publishes a Moment on a live server gets that server from StellarLiveQA
    /// (or pins testnet-qa itself), so none can reach the live launchpad or Moments.
    func testNoLiveTestLaunchesOrPublishesOutsideTestnetQA() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "StellarLiveQA.swift" }
        XCTAssertGreaterThan(files.count, 10)
        let makes = [".createPlan(", "launchCreatePlan(", ".publishPlan("]
        var gated: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where line.hasPrefix("    func test") {
                let end = lines[(i + 1)...].firstIndex { $0 == "    }" } ?? lines.count
                let body = lines[i..<end].joined(separator: "\n")
                guard makes.contains(where: { body.contains($0) }), body.contains("\"LITE_API\"") || body.contains("StellarLiveQA") else { continue }
                let name = "\(file.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))"
                XCTAssertTrue(body.contains("StellarLiveQA.server(") || body.contains("testnetQA") || body.contains("testnet-qa"), name)
                gated.append(name)
            }
        }
        XCTAssertTrue(gated.contains { $0.contains("testASecondAccountBuysAndSellsLaunchCoinsOnTestnet") }, "\(gated)")
        XCTAssertTrue(gated.contains { $0.contains("testAFreshAccountLaunchesFromCreateAndClaimsItsCreatorFeesOnTestnet") }, "\(gated)")
    }
}
