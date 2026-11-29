import Foundation
@testable import StellarCore
import XCTest

/// An Aquarius swap the server built on testnet passes the phone's verifier as it is (docs/DESIGN-stellar-native.md
/// §3.7): Vectors/aquarius-testnet-step.json is the step lite_e2e's swap phase recorded (LITE_E2E_RECORD_AQUARIUS), 1 USDC
/// → XLM forced through Aquarius's direct pool, which verify.ts passed before it was signed and the network settled. The
/// same transaction, its intent and its user, held to the build's testnet pins: its call (the pinned router's
/// `swap_chained`, a chain on listed tokens), its authorizations, what it pays and to whom, and its fees.
final class AquariusTestnetStepTests: XCTestCase {
    private struct Recorded: Decodable {
        let user: String
        let xdr: String
        let intent: Intent
        let recordedAt: String
    }

    private func recorded() throws -> Recorded {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "aquarius-testnet-step", withExtension: "json", subdirectory: "Vectors"))
        return try JSONDecoder().decode(Recorded.self, from: Data(contentsOf: url))
    }

    func testAnAquariusSwapTheServerBuiltOnTestnetPassesThePhonesVerifier() throws {
        let step = try recorded()
        let at = try XCTUnwrap(ISO8601DateFormatter.withFractions.date(from: step.recordedAt))
        let envelope = try TransactionEnvelope(base64: step.xdr)
        let pinned = PinnedContracts.testnet
        let router = try XCTUnwrap(pinned.contracts("aquariusRouter").first)
        XCTAssertEqual(step.intent.calls?.map(\.contract), [router], "the pinned router")
        XCTAssertEqual(step.intent.calls?.map(\.fn), ["swap_chained"])
        let verifier = TxVerifier(user: step.user, pinned: pinned, now: { at })
        let spends = try verifier.verify(envelope, intent: step.intent)
        XCTAssertEqual(spends, ["CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA": 10_000_000], "1 USDC, all it spends")
        XCTAssertNoThrow(try verifier.checkFees(envelope.transaction, intent: step.intent), "within the pinned fees")
        // The same transaction for another account is refused: it pays the user who built it.
        XCTAssertThrowsError(try TxVerifier(user: StrKey.accountID([UInt8](repeating: 3, count: 32)), pinned: pinned, now: { at }).verify(envelope, intent: step.intent))
    }
}

final class ExecutableTagTests: XCTestCase {
    /// SCV_EXECUTABLE_TAG (type 22) is a string: a footprint that keys storage with it reads, compared as bytes.
    func testTheExecutableTagValueReadsAsItsString() throws {
        func value(_ tag: String) throws -> SCVal {
            let text = Array(tag.utf8)
            let padding = [UInt8](repeating: 0, count: (4 - text.count % 4) % 4)
            var r = XDRReader([0, 0, 0, 22, 0, 0, 0, UInt8(text.count)] + text + padding)
            return try XDRDecode.scVal(&r)
        }
        XCTAssertEqual(try value("Wasm"), .executableTag("Wasm"))
        XCTAssertNotEqual(try value("Wasm"), .string("Wasm"), "a tag is not a string value")
        XCTAssertNotEqual(try value("Wasm"), .executableTag("Asset"))
    }

    /// A tag is only ever read: where a rule takes an address, an amount or a symbol, it is none of them.
    func testATagIsNeverAnAddressAnAmountOrASymbol() {
        let address = StrKey.accountID([UInt8](repeating: 9, count: 32))
        XCTAssertNil(SCVal.executableTag(address).addressString, "a transfer's `to`")
        XCTAssertNil(SCVal.executableTag("10000000").amount, "a swap's amount")
        XCTAssertNotEqual(SCVal.executableTag("transfer"), .symbol("transfer"), "a function or a field name")
        XCTAssertNotEqual(SCVal.executableTag(address), .address(.account(address)))
    }

    /// The recorded Aquarius swap with its least out (`out_min`, a u128, in the call and in its authorization) read as a tag
    /// of the same length: the transaction still reads, and the verifier refuses it, as verify.ts does (both read the
    /// argument as an amount). What it spends (`in_amount`) neither verifier reads from the call: the authorized transfer
    /// beneath it holds that, to the intent's spend.
    func testATagWhereTheSwapsLeastOutIsIsRefused() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "aquarius-testnet-step", withExtension: "json", subdirectory: "Vectors"))
        let step = try JSONDecoder().decode(Step.self, from: Data(contentsOf: url))
        var bytes = [UInt8](try XCTUnwrap(Data(base64Encoded: step.xdr)))
        let lo = UInt64(17_036_389)
        let amount: [UInt8] = [0, 0, 0, 9] + [UInt8](repeating: 0, count: 8) + (0..<8).map { UInt8(truncatingIfNeeded: lo >> (56 - 8 * $0)) }
        let tag: [UInt8] = [0, 0, 0, 22, 0, 0, 0, 12] + Array("100000000000".utf8)
        XCTAssertEqual(amount.count, tag.count)
        let found = (0...(bytes.count - amount.count)).filter { Array(bytes[$0..<$0 + amount.count]) == amount }
        XCTAssertEqual(found.count, 2, "the call's least out and its authorization's")
        for at in found { bytes.replaceSubrange(at..<at + tag.count, with: tag) }
        let envelope = try TransactionEnvelope(base64: Data(bytes).base64EncodedString())
        let at = try XCTUnwrap(ISO8601DateFormatter.withFractions.date(from: step.recordedAt))
        XCTAssertThrowsError(try TxVerifier(user: step.user, pinned: .testnet, now: { at }).verify(envelope, intent: step.intent))
    }

    private struct Step: Decodable {
        let user: String
        let xdr: String
        let intent: Intent
        let recordedAt: String
    }
}

private extension ISO8601DateFormatter {
    static var withFractions: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }
}
