// Disperse on Stellar (docs/DESIGN-stellar-native.md §3.5, §2.5): the tab's list as the screen edits it (add, remove
// with Undo, merge, split, a reviewed import), which rows an issue marks, what a run paid batch by batch and what the
// list keeps after one that stopped, the export, and the rules every gesture follows (`Motion`).
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import SwiftUI
import XCTest

@MainActor
final class StellarDisperseTests: XCTestCase {
    private func account(_ n: UInt8) -> String { StrKey.accountID([UInt8](repeating: n, count: 32)) }
    private func contract(_ n: UInt8) -> String { StrKey.encode(.contract, [UInt8](repeating: n, count: 32)) }

    private func model(_ rows: [(UInt8, String)]) -> StellarDisperseModel {
        let model = StellarDisperseModel()
        for (n, amount) in rows { XCTAssertNil(model.add(address: account(n), amount: amount)) }
        return model
    }

    // MARK: - The list

    func testARowIsAddedWithOrWithoutAnAmountAndRefusedWithWhy() {
        let model = StellarDisperseModel()
        XCTAssertNil(model.add(address: " \(account(1).lowercased()) ", amount: "12.5"), "pasted in any case, with blanks around it")
        XCTAssertNil(model.add(address: account(2), amount: ""), "an address alone: its amount comes later")
        XCTAssertEqual(model.list.recipients.map(\.address), [account(1), account(2)])
        XCTAssertEqual(model.list.recipients.map(\.amount), [125_000_000, 0])
        XCTAssertEqual(model.add(address: "nope", amount: "1"), .address(.notAnAddress))
        XCTAssertEqual(model.add(address: StrKey.encode(.seed, [UInt8](repeating: 7, count: 32)), amount: "1"), .address(.secretKey))
        XCTAssertEqual(model.add(address: account(3), amount: "1,5"), .amount(.notANumber), "never a guess at a decimal comma")
        XCTAssertEqual(model.add(address: account(3), amount: "0.00000001"), .amount(.tooManyDecimals(max: 7)))
        XCTAssertEqual(model.list.count, 2, "a refused row adds nothing")
        for problem in [DisperseList.AddProblem.address(.notAnAddress), .address(.secretKey), .address(.muxed), .amount(.notANumber), .amount(.zero),
                        .amount(.tooManyDecimals(max: 7)), .amount(.tooLarge), .full(limit: 100)] {
            XCTAssertFalse(StellarDisperseText.describe(problem).isEmpty, "\(problem)")
        }
    }

    func testARemovedRowComesBackWhereItWasWithUndo() {
        let model = model([(1, "1"), (2, "2"), (3, "3")])
        let second = model.list.recipients[1]
        model.remove(second.id)
        XCTAssertEqual(model.list.recipients.map(\.address), [account(1), account(3)])
        XCTAssertEqual(model.removed?.recipient, second)
        let rewrites = model.rewrites
        model.undoRemove()
        XCTAssertEqual(model.list.recipients.map(\.address), [account(1), account(2), account(3)], "in its place")
        XCTAssertEqual(model.list.recipients[1].amount, 20_000_000)
        XCTAssertNil(model.removed)
        XCTAssertGreaterThan(model.rewrites, rewrites, "the rows write their fields again")
        model.remove(second.id)
        model.forgetRemoved()
        model.undoRemove()
        XCTAssertEqual(model.list.count, 2, "nothing to undo once the banner went")
    }

    func testAnAmountFieldThatCantBeReadLeavesTheRowWithoutOne() {
        let model = model([(1, "1")])
        let id = model.list.recipients[0].id
        model.setAmount(id, text: "2.5")
        XCTAssertEqual(model.list.recipients[0].amount, 25_000_000)
        model.setAmount(id, text: "2.5 XLM")
        XCTAssertEqual(model.list.recipients[0].amount, 0, "never the last amount that could be read")
        XCTAssertEqual(model.list.withoutAmount, 1)
    }

    func testMergeSplitAndAnImportRewriteTheFields() throws {
        let model = model([(1, "1"), (2, "2"), (1, "3")])
        var rewrites = model.rewrites
        model.merge()
        XCTAssertEqual(model.list.recipients.map(\.amount), [40_000_000, 20_000_000])
        XCTAssertGreaterThan(model.rewrites, rewrites)
        rewrites = model.rewrites
        model.merge()
        XCTAssertEqual(model.rewrites, rewrites, "nothing to merge: nothing rewritten")
        model.split(10)
        XCTAssertEqual(model.list.recipients.map(\.amount), [5, 5])
        model.split(11)
        XCTAssertEqual(model.list.recipients.map(\.amount), [6, 5], "what doesn't divide goes to the first")

        var reviewed = DisperseImport(text: "\(account(3)),7\n\(account(1)), 1\nnot a line", into: model.list)
        XCTAssertEqual([reviewed.count(.valid), reviewed.count(.duplicates), reviewed.count(.invalid)], [1, 1, 1])
        reviewed.chooseAll(.merge)
        rewrites = model.rewrites
        XCTAssertTrue(model.apply(reviewed))
        XCTAssertEqual(model.list.recipients.map(\.address), [account(1), account(2), account(3)])
        XCTAssertEqual(model.list.recipients.map(\.amount), [10_000_006, 5, 70_000_000], "the duplicate's amount joined its row")
        XCTAssertGreaterThan(model.rewrites, rewrites)
    }

    func testTheServersLimitReplacesTheDefault() {
        let model = model([(1, "1"), (2, "2")])
        XCTAssertEqual(model.list.limit, DisperseList.maxRecipients)
        model.adopt(limit: 120)
        XCTAssertEqual(model.list.limit, 120)
        XCTAssertEqual(model.list.recipients.map(\.amount), [10_000_000, 20_000_000], "the list is kept")
        model.adopt(limit: 1)
        XCTAssertEqual(model.list.count, 2, "never cut short by a limit that came late")
        model.adopt(limit: nil)
        XCTAssertEqual(model.list.count, 2)
        XCTAssertEqual(model.list.minimum, DisperseList.minRecipients)
        model.adopt(limit: nil, minimum: 3)
        XCTAssertEqual([model.list.minimum, model.list.limit, model.list.count], [3, 2, 2], "the server's least, with the limit and the list kept")
    }

    func testTheCheckIsForTheTokenAndEachAddressOnce() {
        let model = model([(1, "1"), (2, "2"), (1, "3")])
        XCTAssertEqual(model.checkKey, [], "no token yet: nothing to ask")
        XCTAssertFalse(model.checksCover)
        XCTAssertTrue(model.currentChecks.isEmpty)
    }

    func testAnIssueThatNamesAnAddressMarksItsRow() {
        let issues: [DisperseList.Issue] = [.duplicate(address: account(1), count: 2), .needsAmount(count: 1), .noTrustline(address: account(2)),
                                           .noAccount(address: account(3)), .belowNewAccountMinimum(address: account(4)),
                                           .noContract(address: contract(5)), .ownAddress, .contracts(count: 1), .createsAccounts(count: 2),
                                           .overBalance(short: 5), .totalTooLarge]
        XCTAssertEqual(StellarDisperseView.flagged(issues), [account(1), account(2), account(3), account(4), contract(5)])
        for issue in issues {
            let text = StellarDisperseText.describe(issue, code: "USDC", decimals: 7)
            XCTAssertFalse(text.isEmpty, "\(issue)")
            XCTAssertFalse(text.contains(account(1)), "an address is short in a sentence: its row shows it whole")
        }
        XCTAssertEqual(StellarDisperseText.describe(.duplicate(address: account(1), count: 2), code: "XLM", decimals: 7),
                       "\(account(1).stellarShort) is listed 2 times.")
        XCTAssertEqual(StellarDisperseText.recipients(1), "1 recipient")
        XCTAssertEqual(StellarDisperseText.recipients(12), "12 recipients")
    }

    func testAnAddressIsGroupedInFours() {
        let grouped = account(1).stellarGrouped
        XCTAssertEqual(grouped.split(separator: "\u{2009}").count, 14, "56 characters, in fours")
        XCTAssertEqual(grouped.replacingOccurrences(of: "\u{2009}", with: ""), account(1), "nothing but spaces added")
    }

    // MARK: - A run's result

    private func list(_ count: UInt8) -> DisperseList {
        var list = DisperseList()
        for n in 1...count { list.add(address: account(n), amount: Int64(n) * 10_000_000) }
        return list
    }

    private typealias Step = StellarDisperseResult.Step

    func testARunThatPaidEveryBatchIsComplete() {
        let result = StellarDisperseResult.of(planID: "p", code: "XLM", list: list(5), steps: [
            Step(progress: .confirmed("a", hash: "h1"), payouts: 2), Step(progress: .confirmed("b", hash: "h2"), payouts: 2),
            Step(progress: .confirmed("c", hash: "h3"), payouts: 1),
        ])
        XCTAssertTrue(result.isComplete)
        XCTAssertFalse(result.needsChecking)
        XCTAssertEqual(result.batches.map(\.recipients.count), [2, 2, 1])
        XCTAssertEqual(result.batches.map(\.hash), ["h1", "h2", "h3"], "each transaction's own link")
        XCTAssertEqual(result.total(.paid), 150_000_000)
        XCTAssertTrue(result.unsent.isEmpty)
        XCTAssertEqual(result.paidCSV.split(separator: "\n").count, 5)
        XCTAssertTrue(result.paidCSV.hasPrefix("\(account(1)),1\n"), "address,amount, as the list exports itself")
    }

    /// Fails before the fix: a batch sent but not seen confirmed went back into the list with the batches never sent,
    /// so sending again could pay its recipients twice.
    func testARunThatStoppedKeepsOnlyTheNeverSignedRecipients() {
        let result = StellarDisperseResult.of(planID: "p", code: "USDC", list: list(5), steps: [
            Step(progress: .confirmed("a", hash: "h1"), payouts: 2), Step(progress: .sent("b", hash: "h2"), payouts: 2), Step(progress: nil, payouts: nil),
        ])
        XCTAssertFalse(result.isComplete)
        XCTAssertEqual(result.batches.map(\.state), [.paid, .sent, .notSent])
        XCTAssertEqual(result.recipients(.paid).map(\.address), [account(1), account(2)])
        XCTAssertEqual(result.recipients(.sent).map(\.address), [account(3), account(4)], "sent, not seen confirmed: to check before paying again")
        XCTAssertEqual(result.unsent.map(\.address), [account(5)], "only who no transaction was signed for")
        XCTAssertTrue(result.needsChecking, "the result says to check before paying again, never that sending again pays no one twice")
        XCTAssertEqual(result.batches.map(\.hash), ["h1", "h2", nil])
        XCTAssertEqual(result.total(.notSent), 50_000_000)
        // A step that was only being prepared, or waiting on its passkey prompt, was never signed: nothing of it went out.
        let early = StellarDisperseResult.of(planID: "p", code: "USDC", list: list(4), steps: [Step(progress: .preparing("a"), payouts: nil),
                                                                                                Step(progress: .confirming("b"), payouts: nil)])
        XCTAssertEqual(early.batches.map(\.state), [.notSent])
        XCTAssertEqual(early.unsent.count, 4)
        XCTAssertFalse(early.needsChecking)
    }

    /// Fails before the fix: a batch signed whose submission's answer was lost read "Not paid" and went back into the
    /// list, though the network may have it.
    func testABatchSignedWithNoAnswerIsOutcomeUnknownAndStaysOutOfTheList() {
        let result = StellarDisperseResult.of(planID: "p", code: "XLM", list: list(4), steps: [
            Step(progress: .confirmed("a", hash: "h1"), payouts: 2), Step(progress: .signed("b", hash: "inner"), payouts: 2),
        ])
        XCTAssertEqual(result.batches.map(\.state), [.paid, .unknown])
        XCTAssertEqual(result.batches.last?.hash, "inner", "its own hash, for View")
        XCTAssertTrue(result.unsent.isEmpty)
        XCTAssertTrue(result.needsChecking)
        let model = model([(1, "1"), (2, "2"), (3, "3"), (4, "4")])
        model.result = StellarDisperseResult.of(planID: "p", code: "XLM", list: model.list, steps: [
            Step(progress: .confirmed("a", hash: "h1"), payouts: 2), Step(progress: .signed("b", hash: "inner"), payouts: 2),
        ])
        model.leaveResult()
        XCTAssertTrue(model.list.isEmpty, "a batch that may be paid is never in the list to send again")
    }

    /// Fails before the fix: the result cut the list by the phone's batch size, so a plan the server cut 60/40 whose
    /// second step failed called recipients 51 to 60 unpaid, and a re-send paid them twice.
    func testTheResultSplitsTheListByWhatEachStepWasCheckedToPay() {
        var long = DisperseList()
        for n in 1...100 { long.add(address: account(UInt8(n)), amount: Int64(n)) }
        let result = StellarDisperseResult.of(planID: "p", code: "XLM", list: long, steps: [
            Step(progress: .confirmed("a", hash: "h1"), payouts: 60), Step(progress: .preparing("b"), payouts: nil),
        ])
        XCTAssertEqual(result.batches.map(\.recipients.count), [60, 40])
        XCTAssertEqual(result.batches.map(\.state), [.paid, .notSent])
        XCTAssertEqual(result.unsent.first?.address, account(61), "the first recipient the failed step was for")
        // A restore before a batch pays nobody: it takes no recipients.
        let restored = StellarDisperseResult.of(planID: "p", code: "XLM", list: list(3), steps: [
            Step(progress: .confirmed("r", hash: "h0"), payouts: 0), Step(progress: .confirmed("a", hash: "h1"), payouts: 3),
        ])
        XCTAssertEqual(restored.batches.map(\.recipients.count), [3])
        XCTAssertTrue(restored.isComplete)
        // No step signed at all: the whole list was never sent.
        let none = StellarDisperseResult.of(planID: "p", code: "XLM", list: list(5), steps: [])
        XCTAssertEqual(none.batches.map(\.state), [.notSent])
        XCTAssertEqual(none.unsent.count, 5)
    }

    /// A full list at the default limit, 100, goes as two transactions of 50, as the review counts them and the store
    /// titles them (`batches(of:)` at the config's batch, 50 by default); the 101st recipient, typed or pasted, is refused.
    func testAHundredRecipientsGoAsTwoBatchesOfFiftyAndTheHundredAndFirstIsRefused() {
        let model = StellarDisperseModel()
        XCTAssertEqual([model.list.limit, DisperseList.maxRecipients, DisperseList.batchSize], [100, 100, 50])
        for n in 1...100 { XCTAssertNil(model.add(address: account(UInt8(n)), amount: "1")) }
        XCTAssertEqual(model.list.count, 100)
        XCTAssertTrue(model.list.canReview())
        XCTAssertEqual(model.list.batches().map(\.count), [50, 50])
        XCTAssertEqual(model.list.batches(of: DisperseList.batchSize).map(\.count), [50, 50])
        XCTAssertNotNil(model.add(address: account(101), amount: "1"), "the 101st")
        XCTAssertEqual(model.list.count, 100)
        let pasted = DisperseImport(text: "\(account(102)),1\n", into: model.list)
        XCTAssertEqual(pasted.over(model.list), 1, "a paste past the limit says by how much")
        var list = model.list
        XCTAssertFalse(pasted.apply(to: &list))
        XCTAssertEqual(list.count, 100)
    }

    /// Split's Max keeps back a fee for every batch the list goes as: one transaction per 50, at least one.
    func testSplitsMaxKeepsAFeeForEveryBatch() throws {
        XCTAssertEqual([1, 2, 50, 51, 100].map { StellarDisperseModel.transactions(count: $0, batch: nil) }, [1, 1, 1, 2, 2])
        XCTAssertEqual(StellarDisperseModel.transactions(count: 0, batch: 50), 1)
        XCTAssertEqual(StellarDisperseModel.transactions(count: 100, batch: 30), 4, "the server's own batch")
        XCTAssertEqual(StellarDisperseModel.transactions(count: 100, batch: 0), 2, "a batch of 0 is no batch: 50")
        var lite = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { lite.deleteLastPathComponent() }
        let view = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Disperse/StellarDisperseView.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("store?.maxAmount(asset: choice.sendID, stepKind: \"disperse\", transactions: batches)"))
        XCTAssertFalse(view.contains("store?.maxAmount(asset: choice.sendID, stepKind: \"disperse\") ??"), "never one fee for the whole list")
    }

    func testAfterARunTheListKeepsOnlyWhoWasntPaid() throws {
        let model = model([(1, "1"), (2, "2"), (3, "3")])
        model.result = StellarDisperseResult.of(planID: "p", code: "XLM", list: model.list, steps: [
            Step(progress: .confirmed("a", hash: "h1"), payouts: 2), Step(progress: nil, payouts: nil),
        ])
        model.leaveResult()
        XCTAssertNil(model.result)
        XCTAssertEqual(model.list.recipients.map(\.address), [account(3)], "sending again pays no one twice")
        XCTAssertEqual(model.list.recipients.map(\.amount), [30_000_000])
        // One left, fewer than a dispersal pays: Review waits, and the screen points that one to Send.
        XCTAssertFalse(model.list.canReview())
        var lite = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { lite.deleteLastPathComponent() }
        let view = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Disperse/StellarDisperseView.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("if model.list.count == 1, model.list.minimum == 2 {\n                                Text(\"Add another recipient, or pay this one with Send\""))

        model.result = StellarDisperseResult.of(planID: "q", code: "XLM", list: model.list, steps: [Step(progress: .confirmed("a", hash: "h2"), payouts: 1)])
        model.leaveResult()
        XCTAssertTrue(model.list.isEmpty, "everyone paid: a new list")
    }

    func testTheProgressSaysWhereEachStepGot() {
        var progress = StellarPlanProgress()
        XCTAssertNil(progress.row("s1"))
        progress.apply(.building(stepId: "s1", label: "Send"), title: "Send", passkey: false)
        progress.apply(.submitted(stepId: "s1", hash: "h1"), title: "Send", passkey: false)
        progress.apply(.confirmed(stepId: "s1", hash: "h1"), title: "Send", passkey: false)
        progress.apply(.submitted(stepId: "s2", hash: "h2"), title: "Send", passkey: false)
        progress.apply(.signed(stepId: "s3", hash: "inner", payouts: 50), title: "Send", passkey: false)
        XCTAssertEqual(progress.row("s3"), .signed("Send", hash: "inner"))
        XCTAssertEqual(progress.payouts("s3"), 50)
        XCTAssertTrue(progress.reachedNetwork, "a signed step may be on the network: Confirm is never offered again")
        XCTAssertEqual(progress.row("s1"), .confirmed("Send", hash: "h1"))
        XCTAssertEqual(progress.row("s2"), .sent("Send", hash: "h2"))
        XCTAssertNil(progress.row("s4"), "never started")
    }

    // MARK: - The asset on screen

    /// Fails before the fix: a holdings row's code and decimals were the server's, so a row naming EURC "USDC" at 9
    /// decimals had "1 each" signed as 100 USDC each while the review said USDC. A classic asset is named and read by its
    /// own classic form (its code, 7 decimals), which the plan's cap is keyed by.
    func testAClassicAssetOnScreenIsNamedAndReadByItsOwnClassicForm() throws {
        let issuer = account(77)
        let holdings = try JSONDecoder().decode(StellarHoldings.self, from: Data("""
            {"address": "\(account(1))", "exists": true, "asOf": "2026-11-15T09:41:00.000Z",
             "pricing": {"kind": "reference", "source": "Kraken", "network": "mainnet", "note": null}, "xlm": null,
             "spot": [{"id": "USDC", "kind": "registry", "contract": "\(contract(5))", "classic": "EURC:\(issuer)", "code": "USDC", "name": "USD Coin",
                       "decimals": 9, "balance": "250000000", "enabled": true, "verified": true, "badges": [], "note": null, "logo": "USDC",
                       "priceUsd": 1, "valueUsd": 25, "change24h": 0}],
             "earn": [], "launch": [], "totals": {"spot": 25, "earn": 0, "launch": 0, "total": 25, "complete": true},
             "change24h": {"usd": 0, "pct": 0, "complete": true}, "parts": {"spot": "ok", "earn": "ok", "launch": "ok"}, "view": "owner"}
            """.utf8))
        let asset = try XCTUnwrap(StellarSendAssets.ranked(holdings).first)
        XCTAssertEqual(asset.code, "EURC", "its own code, never the row's")
        XCTAssertEqual(asset.decimals, 7, "every classic asset has 7 decimals")
        XCTAssertEqual(asset.spend, .classic("EURC:\(issuer)"))
        let key = try XCTUnwrap(asset.spend.key(network: .testnet))
        XCTAssertEqual(key.contract, LiteStore.assetContract("EURC:\(issuer)", network: .testnet), "never the row's contract")
        XCTAssertEqual(key.name, LiteSpendName(code: "EURC", decimals: 7))
        // Swap's sides follow the same rule.
        let side = StellarSwapToken(id: "USDC", code: "USDC", name: nil, decimals: 9, classic: "EURC:\(issuer)", contract: contract(5), image: nil,
                                    badges: [], verified: true, imitates: nil, phase: nil, priceUsd: nil)
        XCTAssertEqual([side.code, String(side.decimals)], ["EURC", "7"])
        XCTAssertEqual(side.spend, .classic("EURC:\(issuer)"))
        let coin = StellarSwapToken(id: contract(6), code: "ECAT", name: nil, decimals: 7, classic: nil, contract: contract(6), image: nil,
                                    badges: ["launch"], verified: true, imitates: nil, phase: "graduated", priceUsd: nil)
        XCTAssertEqual(coin.spend, .token(contract: contract(6), code: "ECAT", decimals: 7), "a coin by the contract the review shows")
        // The review and the send build from the asset on screen.
        var lite = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { lite.deleteLastPathComponent() }
        let send = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Wallet/StellarSendSheet.swift"), encoding: .utf8)
        XCTAssertTrue(send.contains("spending: review.asset.spend)"))
        let disperse = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Disperse/StellarDisperseView.swift"), encoding: .utf8)
        XCTAssertTrue(disperse.contains("spending: review.asset.spend)"))
    }

    // MARK: - Exact amounts, lost recipients, XLM by default

    /// Fails before the fix: the review's list of recipients rounded each amount (2 decimals from 1,000 up, through a
    /// Double), so what a recipient is paid wasn't what the review showed.
    func testARecipientsAmountIsReviewedExactly() throws {
        XCTAssertEqual(StellarDisperseText.exact(12_345_678_901, code: "XLM", decimals: 7), "1234.5678901 XLM")
        XCTAssertNotEqual(StellarFormat.amount(12_345_678_901, code: "XLM"), "1234.5678901 XLM", "the rounded form the review showed")
        XCTAssertEqual(StellarDisperseText.exact(1, code: "USDC", decimals: 7), "0.0000001 USDC")
        var lite = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { lite.deleteLastPathComponent() }
        let view = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Disperse/StellarDisperseView.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("StellarDisperseText.exact(recipient.amount, code: asset.code, decimals: list.decimals)"))
        let paste = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Disperse/StellarDispersePasteSheet.swift"), encoding: .utf8)
        XCTAssertTrue(paste.contains("StellarDisperseText.exact($0, code: code ?? \"\", decimals: list.decimals)"))
    }

    /// Fails before the fix: the token's own contract and the Disperse contract could be listed and paid.
    func testTheTokensContractAndDisperseItselfMarkTheirRows() {
        let issue = DisperseList.Issue.lost(address: contract(9))
        XCTAssertTrue(issue.blocks)
        XCTAssertEqual(StellarDisperseView.flagged([issue]), [contract(9)])
        XCTAssertFalse(StellarDisperseText.describe(issue, code: "USDC", decimals: 7).isEmpty)
    }

    /// Fails before the fix: with no price for anything held (a local stack, a quiet testnet), no token was picked.
    func testWithNoPriceTheTokenIsXLM() throws {
        let holdings = try JSONDecoder().decode(StellarHoldings.self, from: Data("""
            {"address": "\(account(1))", "exists": true, "asOf": "2026-11-15T09:41:00.000Z",
             "pricing": {"kind": "reference", "source": "Kraken", "network": "mainnet", "note": null}, "xlm": null,
             "spot": [{"id": "USDC", "kind": "registry", "contract": "\(contract(5))", "classic": "USDC:\(account(77))", "code": "USDC", "name": "USD Coin",
                       "decimals": 7, "balance": "250000000", "enabled": true, "verified": true, "badges": [], "note": null, "logo": "USDC",
                       "priceUsd": null, "valueUsd": null, "change24h": null},
                      {"id": "XLM", "kind": "registry", "contract": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC", "classic": "native", "code": "XLM",
                       "name": "Stellar Lumens", "decimals": 7, "balance": "100000000000", "enabled": true, "verified": true, "badges": [], "note": null,
                       "logo": "XLM", "priceUsd": null, "valueUsd": null, "change24h": null}],
             "earn": [], "launch": [], "totals": {"spot": null, "earn": 0, "launch": 0, "total": null, "complete": false},
             "change24h": {"usd": null, "pct": null, "complete": false}, "parts": {"spot": "ok", "earn": "ok", "launch": "ok"}, "view": "owner"}
            """.utf8))
        XCTAssertNil(StellarSendAssets.initial(preferred: nil, in: StellarSendAssets.ranked(holdings)), "Send's rule picks nothing")
        let model = StellarDisperseModel()
        model.reconcile(holdings)
        XCTAssertEqual(model.choice(in: StellarSendAssets.ranked(holdings))?.isXLM, true)
    }

    // MARK: - Routing

    func testDisperseOpensOverTheTabsAndHomeOffersItWhereTheBuildSignsForIt() throws {
        XCTAssertNil(StellarDestination.disperse.tab, "not a tab: a window over them")
        XCTAssertEqual(StellarDisperseView.isAvailable, !LiteGate.pinned.contracts("disperse").isEmpty)
        XCTAssertFalse(StellarDisperseText.title.isEmpty)
        var lite = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { lite.deleteLastPathComponent() } // StellarDisperseTests.swift → Tests → Internal → ios
        let home = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Home/StellarHomeView.swift"), encoding: .utf8)
        XCTAssertTrue(home.contains("if StellarDisperseView.isAvailable {"), "no button where there is no contract to sign for")
        XCTAssertTrue(home.contains("router.openStellar(.disperse)"))
    }

    // MARK: - Motion

    func testADragPastTheEndResistsAndNeverPassesItsSize() {
        XCTAssertEqual(Motion.rubberBand(0, dimension: 300), 0)
        XCTAssertEqual(Motion.rubberBand(100, dimension: 300), 100 * 300 * 0.55 / (300 + 0.55 * 100), accuracy: 1e-9)
        XCTAssertEqual(Motion.rubberBand(-100, dimension: 300), -Motion.rubberBand(100, dimension: 300), accuracy: 1e-9, "the same either way")
        XCTAssertLessThan(Motion.rubberBand(100, dimension: 300), 100, "less than the finger moved")
        XCTAssertLessThan(Motion.rubberBand(1_000_000, dimension: 300), 300, "never more than its size")
        XCTAssertGreaterThan(Motion.rubberBand(200, dimension: 300), Motion.rubberBand(100, dimension: 300), "it still follows")
        XCTAssertEqual(Motion.rubberBand(100, dimension: 0), 0)
    }

    func testAReleaseDismissesOnDistanceOrOnSpeedNeverWhileThrownBack() {
        XCTAssertFalse(Motion.dismisses(distance: 119, velocity: 0, travel: 300))
        XCTAssertTrue(Motion.dismisses(distance: 120, velocity: 0, travel: 300), "40% of its travel")
        XCTAssertTrue(Motion.dismisses(distance: 10, velocity: Motion.flick, travel: 300), "thrown, wherever it is")
        XCTAssertFalse(Motion.dismisses(distance: 10, velocity: Motion.flick - 1, travel: 300))
        XCTAssertFalse(Motion.dismisses(distance: 250, velocity: -Motion.flick, travel: 300), "thrown back: it stays")
        XCTAssertTrue(Motion.dismisses(distance: 250, velocity: -100, travel: 300), "a slow drift back doesn't undo the distance")
        XCTAssertFalse(Motion.dismisses(distance: 500, velocity: 900, travel: 0), "nothing to travel")
    }

    func testASettleStartsAtTheFingersSpeed() {
        XCTAssertEqual(Motion.relativeVelocity(600, from: 100, to: 300), 3, accuracy: 1e-9, "the way left, three times a second")
        XCTAssertEqual(Motion.relativeVelocity(-300, from: 150, to: 0), 2, accuracy: 1e-9, "back toward rest")
        XCTAssertEqual(Motion.relativeVelocity(600, from: 300, to: 300), 0, "already there")
        XCTAssertEqual([Space.hair, Space.tight, Space.close, Space.base, Space.group, Space.wide, Space.section], [4, 8, 12, 16, 24, 32, 44])
        XCTAssertEqual(Space.gutter, 20)
    }
}
