@testable import DyorLite
import Foundation
import StellarKit
import XCTest

/// A dispersal's list (docs/DESIGN-stellar-native.md §3.5): addresses and amounts read from what is typed and pasted,
/// duplicates and their merge, a total split equally, totals and the balance left in whole base units, the batches it
/// is sent in, what blocks its review, and its CSV. No screen, no network.
final class DisperseListTests: XCTestCase {
    /// Accounts and contracts, by a byte each.
    private func g(_ n: UInt8) -> String { StrKey.accountID([UInt8](repeating: n, count: 32)) }
    private func c(_ n: UInt8) -> String { StrKey.contractID([UInt8](repeating: n, count: 32)) }
    private let one: Int64 = 10_000_000

    private func list(_ rows: [(String, Int64?)], decimals: Int = 7, limit: Int = DisperseList.maxRecipients) -> DisperseList {
        var list = DisperseList(decimals: decimals, limit: limit)
        for (address, amount) in rows { list.add(address: address, amount: amount) }
        return list
    }

    // MARK: Addresses and amounts

    func testAnAddressIsAGOrACWhoseChecksumHoldsAsItsCanonicalStrKey() throws {
        let account = g(1), contract = c(2)
        XCTAssertEqual(DisperseList.address(account), .success(account))
        XCTAssertEqual(DisperseList.address(contract), .success(contract))
        // Typed in lower case, with blanks, quotes or unseen characters around it: the same address.
        XCTAssertEqual(DisperseList.address("  \(account.lowercased())\u{200B} "), .success(account))
        XCTAssertEqual(DisperseList.address("\"\(account)\""), .success(account))
        XCTAssertEqual(DisperseList.address("\u{FEFF}\(contract)\u{00A0}"), .success(contract))
        XCTAssertEqual(DisperseList.address(""), .failure(.empty))
        XCTAssertEqual(DisperseList.address("   "), .failure(.empty))
        // One character off breaks the checksum.
        let typo = String(account.dropLast()) + (account.hasSuffix("A") ? "B" : "A")
        XCTAssertEqual(DisperseList.address(typo), .failure(.notAnAddress))
        XCTAssertEqual(DisperseList.address("alice*example.com"), .failure(.notAnAddress))
        XCTAssertEqual(DisperseList.address("0x" + String(repeating: "ab", count: 20)), .failure(.notAnAddress))
        // A muxed address and a secret key are told apart from a typo.
        XCTAssertEqual(DisperseList.address(StrKey.encode(.muxed, [UInt8](repeating: 3, count: 40))), .failure(.muxed))
        XCTAssertEqual(DisperseList.address(StrKey.encode(.seed, [UInt8](repeating: 4, count: 32))), .failure(.secretKey))
    }

    func testAnAmountIsPlainDigitsWithAPointAndIsNeverRounded() {
        func read(_ text: String, _ decimals: Int = 7) -> Result<Int64, DisperseList.AmountProblem> { DisperseList.amount(text, decimals: decimals) }
        XCTAssertEqual(read("12.5"), .success(125_000_000))
        XCTAssertEqual(read("1"), .success(10_000_000))
        XCTAssertEqual(read(".5"), .success(5_000_000))
        XCTAssertEqual(read("5."), .success(50_000_000))
        XCTAssertEqual(read("0.0000001"), .success(1))
        XCTAssertEqual(read(" 007.10 "), .success(71_000_000))
        XCTAssertEqual(read("922337203685.4775807"), .success(.max))
        XCTAssertEqual(read("922337203685.4775808"), .failure(.tooLarge))
        XCTAssertEqual(read("99999999999999999999"), .failure(.tooLarge))
        // More decimals than the asset has is refused; zeros past them say nothing more.
        XCTAssertEqual(read("0.00000001"), .failure(.tooManyDecimals(max: 7)))
        XCTAssertEqual(read("1.23456789"), .failure(.tooManyDecimals(max: 7)))
        XCTAssertEqual(read("1.50000000000"), .success(15_000_000))
        XCTAssertEqual(read("1.5", 0), .failure(.tooManyDecimals(max: 0)))
        XCTAssertEqual(read("15", 0), .success(15))
        XCTAssertEqual(read("1.5", 2), .success(150))
        XCTAssertEqual(read("0"), .failure(.zero))
        XCTAssertEqual(read("0.0000000"), .failure(.zero))
        // Nothing is guessed: a grouping or decimal comma, a sign, a unit, an exponent, other digits.
        for text in ["", ".", "1,000", "1,5", "-5", "+5", "5 XLM", "1e3", "1.2.3", "١٢", "１２", "$5", "0x10", "1 000"] {
            XCTAssertEqual(read(text), .failure(.notANumber), text)
        }
    }

    func testPlainWritesAnAmountAsAnAmountReadsIt() {
        XCTAssertEqual(DisperseList.plain(125_000_000, decimals: 7), "12.5")
        XCTAssertEqual(DisperseList.plain(1, decimals: 7), "0.0000001")
        XCTAssertEqual(DisperseList.plain(10_000_000, decimals: 7), "1")
        XCTAssertEqual(DisperseList.plain(0, decimals: 7), "0")
        XCTAssertEqual(DisperseList.plain(.max, decimals: 7), "922337203685.4775807")
        XCTAssertEqual(DisperseList.plain(1_234_567_890, decimals: 7), "123.456789", "no grouping, whatever the language")
        XCTAssertEqual(DisperseList.plain(15, decimals: 0), "15")
        XCTAssertEqual(DisperseList.plain(150, decimals: 2), "1.5")
        for units: Int64 in [1, 9, 10, 99_999, 10_000_000, 123_456_789_012, .max] {
            for decimals in [0, 2, 7, 18] where decimals <= 7 || units < 1_000_000_000 {
                XCTAssertEqual(DisperseList.amount(DisperseList.plain(units, decimals: decimals), decimals: decimals), .success(units), "\(units) at \(decimals)")
            }
        }
    }

    // MARK: Editing

    func testRecipientsKeepTheirOrderAndTheirIdsThroughEdits() throws {
        var list = DisperseList()
        XCTAssertTrue(list.isEmpty)
        let first = try list.add(address: g(1), amount: 5 * one).get()
        let second = try list.add(address: c(2).lowercased(), amount: nil).get()
        let third = try list.add(address: g(3), amount: 7).get()
        XCTAssertEqual(list.recipients.map(\.address), [g(1), c(2), g(3)])
        XCTAssertEqual(list.recipients.map(\.amount), [5 * one, 0, 7])
        XCTAssertEqual([first.id, second.id, third.id], [1, 2, 3])
        XCTAssertEqual([first.isContract, second.isContract], [false, true])
        list.setAmount(second.id, 9)
        list.setAmount(third.id, -4)
        list.setAmount(99, 1)
        XCTAssertEqual(list.recipients.map(\.amount), [5 * one, 9, 0], "an amount is never negative")
        list.remove(first.id)
        XCTAssertEqual(list.recipients.map(\.id), [2, 3])
        // Undo puts it back where it was, as itself; a recipient added afterwards gets a new id.
        list.restore(first, at: 0)
        list.restore(first, at: 0)
        XCTAssertEqual(list.recipients.map(\.id), [1, 2, 3])
        XCTAssertEqual(try list.add(address: g(4), amount: 1).get().id, 4)
        list.removeAll()
        XCTAssertEqual(list.count, 0)
    }

    func testWhatCantBeAddedSaysWhyAndTheListHasALimit() {
        var list = DisperseList(limit: 2)
        XCTAssertEqual(list.add(address: "nope", amount: 1), .failure(.address(.notAnAddress)))
        XCTAssertEqual(list.add(address: "", amount: 1), .failure(.address(.empty)))
        XCTAssertEqual(list.room, 2)
        list.add(address: g(1), amount: 1)
        list.add(address: g(2), amount: 1)
        XCTAssertEqual(list.room, 0)
        XCTAssertEqual(list.add(address: g(3), amount: 1), .failure(.full(limit: 2)))
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(DisperseList().limit, 100)
        XCTAssertEqual(DisperseList().minimum, 2)
    }

    func testADispersalPaysTwoToAHundred() {
        var list = DisperseList()
        list.add(address: g(1), amount: one)
        XCTAssertFalse(list.canReview(), "one recipient is too few")
        list.add(address: g(2), amount: one)
        XCTAssertTrue(list.canReview(), "two")
        for i in 3...100 { list.add(address: g(UInt8(i)), amount: one) }
        XCTAssertEqual(list.count, 100)
        XCTAssertTrue(list.canReview(), "a hundred")
        XCTAssertEqual(list.add(address: c(1), amount: one), .failure(.full(limit: 100)), "the 101st")
        XCTAssertEqual(list.count, 100)
        // The server's own least, when it states one.
        var three = DisperseList(minimum: 3)
        three.add(address: g(1), amount: one)
        three.add(address: g(2), amount: one)
        XCTAssertFalse(three.canReview())
    }

    func testAnotherAssetKeepsWhatEachAmountReadsAs() {
        var list = list([(g(1), 125_000_000), (g(2), 1), (g(3), 10_000_000)])
        list.setDecimals(2)
        XCTAssertEqual(list.decimals, 2)
        // 12.5 stays 12.5; 0.0000001 can't be written with two decimals, so it is cleared to enter again; 1 stays 1.
        XCTAssertEqual(list.recipients.map(\.amount), [1_250, 0, 100])
        list.setDecimals(7)
        XCTAssertEqual(list.recipients.map(\.amount), [125_000_000, 0, 10_000_000])
    }

    // MARK: Duplicates

    func testDuplicatesAreNamedInOrderAndMergeAddsTheirAmountsUpOnTheFirstRow() {
        var list = list([(g(1), 100), (g(2), 5), (g(1), 20), (g(3), 1), (g(2), 6), (g(1), 3)])
        XCTAssertEqual(list.duplicates.map(\.address), [g(1), g(2)])
        XCTAssertEqual(list.duplicates.map(\.count), [3, 2])
        // One address alone.
        var one = list
        XCTAssertEqual(one.mergeDuplicates(only: g(2)), 1)
        XCTAssertEqual(one.recipients.map(\.address), [g(1), g(2), g(1), g(3), g(1)])
        XCTAssertEqual(one.recipients.map(\.amount), [100, 11, 20, 1, 3])
        // All of them: the total is what it was.
        let before = list.total
        XCTAssertEqual(list.mergeDuplicates(), 3)
        XCTAssertEqual(list.recipients.map(\.address), [g(1), g(2), g(3)])
        XCTAssertEqual(list.recipients.map(\.amount), [123, 11, 1])
        XCTAssertEqual(list.recipients.map(\.id), [1, 2, 4], "each address keeps its first row")
        XCTAssertEqual(list.total, before)
        XCTAssertTrue(list.duplicates.isEmpty)
        XCTAssertEqual(list.mergeDuplicates(), 0)
    }

    func testAmountsThatDontAddUpWithinAnAmountAreLeftUnmerged() {
        var list = list([(g(1), .max), (g(2), 1), (g(1), 1), (g(2), 2)])
        XCTAssertEqual(list.mergeDuplicates(), 1)
        XCTAssertEqual(list.recipients.map(\.address), [g(1), g(2), g(1)])
        XCTAssertEqual(list.recipients.map(\.amount), [.max, 3, 1])
        XCTAssertNil(list.total, "more than an amount can be")
        XCTAssertNil(list.balanceAfter(5))
        XCTAssertEqual(list.issues().first { $0 == .totalTooLarge }, .totalTooLarge)
    }

    // MARK: Totals and split

    func testTheTotalAndTheBalanceLeftAreWholeBaseUnits() {
        let list = list([(g(1), 1), (g(2), 2 * one), (c(3), 30_000_001)])
        XCTAssertEqual(list.total, 50_000_002)
        XCTAssertEqual(list.balanceAfter(60_000_000), 9_999_998)
        XCTAssertEqual(list.balanceAfter(50_000_002), 0)
        XCTAssertEqual(list.balanceAfter(50_000_000), -2, "what it is short by")
        XCTAssertEqual(DisperseList().total, 0)
        XCTAssertEqual(list.withoutAmount, 0)
    }

    func testATotalSplitsEquallyWithWhatIsLeftOverSpreadFromTheTop() {
        XCTAssertEqual(DisperseList.split(100, across: 4), [25, 25, 25, 25])
        XCTAssertEqual(DisperseList.split(10, across: 3), [4, 3, 3])
        XCTAssertEqual(DisperseList.split(11, across: 3), [4, 4, 3])
        XCTAssertEqual(DisperseList.split(2, across: 5), [1, 1, 0, 0, 0])
        XCTAssertEqual(DisperseList.split(0, across: 3), [0, 0, 0])
        XCTAssertEqual(DisperseList.split(-5, across: 2), [0, 0])
        XCTAssertEqual(DisperseList.split(5, across: 0), [])
        XCTAssertEqual(DisperseList.split(.max, across: 2), [4_611_686_018_427_387_904, 4_611_686_018_427_387_903])
        // Whatever the total and the count, the shares add up to the total and differ by one base unit at most.
        for total: Int64 in [1, 7, 99, 1_000_000_007, 123_456_789_012_345] {
            for count in [1, 2, 3, 7, 50, 499, 500] {
                let shares = DisperseList.split(total, across: count)
                XCTAssertEqual(shares.reduce(0, +), total, "\(total) across \(count)")
                XCTAssertLessThanOrEqual(shares.max()! - shares.min()!, 1)
                XCTAssertEqual(shares, shares.sorted(by: >), "the extra units go to the first")
            }
        }
        var list = list([(g(1), 9), (g(2), nil), (g(3), 4)])
        XCTAssertEqual(list.share(of: 100 * one).each, 333_333_333)
        XCTAssertEqual(list.share(of: 100 * one).extra, 1)
        list.splitEqually(100 * one)
        XCTAssertEqual(list.recipients.map(\.amount), [333_333_334, 333_333_333, 333_333_333])
        XCTAssertEqual(list.total, 100 * one)
        XCTAssertEqual(DisperseList().share(of: 5).each, 0)
    }

    // MARK: Sending

    func testTheListIsSentInOrderFiftyToABatch() {
        var list = DisperseList(limit: 120)
        for i in 0..<120 { list.add(address: g(UInt8(i + 1)), amount: Int64(i + 1)) }
        let batches = list.batches()
        XCTAssertEqual(batches.map(\.count), [50, 50, 20])
        XCTAssertEqual(batches.flatMap { $0 }.map(\.id), list.recipients.map(\.id))
        XCTAssertEqual(list.batches(of: 500).count, 1)
        XCTAssertEqual(list.batches(of: 1).count, 120)
        XCTAssertEqual(DisperseList().batches().count, 0)
        XCTAssertEqual(list.payouts.count, 120)
        XCTAssertEqual(list.payouts[0], Intent.Payout(to: g(1), amount: "1"))
        XCTAssertEqual(list.payouts[119], Intent.Payout(to: g(120), amount: "120"))
    }

    func testTheCsvIsAddressThenAmountAndReadsBackToTheSameList() {
        let list = list([(g(1), 125_000_000), (c(2), 1), (g(3), 1_000 * one)])
        XCTAssertEqual(list.csv, "\(g(1)),12.5\n\(c(2)),0.0000001\n\(g(3)),1000\n")
        XCTAssertEqual(DisperseList().csv, "")
        var back = DisperseList()
        let read = DisperseImport(text: list.csv, into: back)
        XCTAssertEqual(read.count(.valid), 3)
        XCTAssertTrue(read.apply(to: &back))
        XCTAssertEqual(back.recipients.map(\.address), list.recipients.map(\.address))
        XCTAssertEqual(back.recipients.map(\.amount), list.recipients.map(\.amount))
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(DisperseList.exportName(on: Date(timeIntervalSince1970: 1_794_700_800), calendar: utc), "dyorhq-disperse-2026-11-15.csv")
    }

    // MARK: Issues

    func testIssuesSayWhatBlocksTheReviewAndWhatIsWorthALine() {
        func check(_ address: String, exists: Bool, trusts: Bool?) -> (String, StellarDisperseCheck.Recipient) {
            (address, StellarDisperseCheck.Recipient(address: address, kind: address.hasPrefix("C") ? "contract" : "account", exists: exists, trusts: trusts))
        }
        // A list that is ready: nothing blocks.
        let ready = list([(g(1), 5 * one), (g(2), 2 * one)])
        XCTAssertEqual(ready.issues(available: 7 * one), [])
        XCTAssertTrue(ready.canReview(available: 7 * one))
        XCTAssertFalse(DisperseList().canReview(), "nobody to pay")
        // Duplicates, an amount still to enter, and more than the account can send.
        let rough = list([(g(1), 5 * one), (g(2), nil), (g(1), one)])
        XCTAssertEqual(rough.issues(available: 4 * one), [.duplicate(address: g(1), count: 2), .needsAmount(count: 1), .overBalance(short: 2 * one)])
        XCTAssertFalse(rough.canReview(available: 4 * one))
        XCTAssertEqual(rough.issues(), [.duplicate(address: g(1), count: 2), .needsAmount(count: 1)], "the balance isn't known yet")
        // What each recipient needs for a classic asset: an account that exists, with its trustline; a contract that exists.
        let checks = Dictionary(uniqueKeysWithValues: [
            check(g(1), exists: true, trusts: true), check(g(2), exists: true, trusts: false), check(g(3), exists: false, trusts: false),
            check(c(4), exists: true, trusts: nil), check(c(5), exists: false, trusts: nil),
        ])
        let usdc = list([(g(1), one), (g(2), one), (g(3), one), (c(4), one), (c(5), one), (g(6), one)])
        XCTAssertEqual(usdc.issues(checks: checks, own: g(1)), [
            .noTrustline(address: g(2)), .noAccount(address: g(3)), .noContract(address: c(5)), .ownAddress, .contracts(count: 2),
        ])
        XCTAssertFalse(usdc.canReview(checks: checks))
        // XLM creates an account that doesn't exist, with at least 1 XLM: allowed, and said.
        let xlmChecks = Dictionary(uniqueKeysWithValues: [check(g(1), exists: true, trusts: nil), check(g(3), exists: false, trusts: nil), check(g(7), exists: false, trusts: nil)])
        let xlm = list([(g(1), 1), (g(3), one), (g(7), one - 1)])
        XCTAssertEqual(xlm.issues(checks: xlmChecks, xlm: true), [.belowNewAccountMinimum(address: g(7)), .createsAccounts(count: 1)])
        let creating = list([(g(3), one), (g(7), 5 * one)])
        XCTAssertEqual(creating.issues(checks: xlmChecks, xlm: true), [.createsAccounts(count: 2)])
        XCTAssertTrue(creating.canReview(checks: xlmChecks, xlm: true))
        // What is allowed never blocks.
        XCTAssertEqual([DisperseList.Issue.ownAddress, .contracts(count: 1), .createsAccounts(count: 1)].map(\.blocks), [false, false, false])
        XCTAssertTrue(DisperseList.Issue.noContract(address: c(5)).blocks)
    }
}

/// Pasted and imported text (docs/DESIGN-stellar-native.md §3.5): one recipient per line, each line valid, a duplicate
/// or invalid with why; duplicates merged, skipped or kept; and the import joining the list.
final class DisperseImportTests: XCTestCase {
    private func g(_ n: UInt8) -> String { StrKey.accountID([UInt8](repeating: n, count: 32)) }
    private func c(_ n: UInt8) -> String { StrKey.contractID([UInt8](repeating: n, count: 32)) }
    private let one: Int64 = 10_000_000

    private func read(_ text: String, into list: DisperseList = DisperseList()) -> DisperseImport { DisperseImport(text: text, into: list) }

    func testALineIsAnAddressThenACommaASemicolonATabOrSpacesThenItsAmount() {
        let text = """
        \(g(1)),12.5
        \(g(2)), 3
        \(g(3));0.5
        \(g(4))\t7
        \(g(5))   1.25
        \(c(6)) , 2
        "\(g(7))","4"
        """
        let read = read(text)
        XCTAssertEqual(read.lines.map(\.status), [
            .valid(address: g(1), amount: 125_000_000), .valid(address: g(2), amount: 30_000_000), .valid(address: g(3), amount: 5_000_000),
            .valid(address: g(4), amount: 70_000_000), .valid(address: g(5), amount: 12_500_000), .valid(address: c(6), amount: 20_000_000),
            .valid(address: g(7), amount: 40_000_000),
        ])
        XCTAssertEqual(read.lines.map(\.number), [1, 2, 3, 4, 5, 6, 7])
        XCTAssertEqual([read.count(.all), read.count(.valid), read.count(.duplicates), read.count(.invalid)], [7, 7, 0, 0])
        XCTAssertEqual(read.recipientsToImport, 7)
    }

    func testBlankLinesAHeadingAndEveryKindOfLineEndingArePassedOver() {
        let text = "\u{FEFF}Address,Amount\r\n\r\n\(g(1)),1\r\(g(2)),2\n   \n\(g(3)),3\n"
        let read = read(text)
        XCTAssertEqual(read.lines.map(\.status), [.valid(address: g(1), amount: one), .valid(address: g(2), amount: 2 * one), .valid(address: g(3), amount: 3 * one)])
        // A line's number is where it is in the text as pasted.
        XCTAssertEqual(read.lines.map(\.number), [3, 4, 6])
        // A heading counts as one only on the first line.
        let late = self.read("\(g(1)),1\naddress,amount")
        XCTAssertEqual(late.lines.map(\.isInvalid), [false, true])
        XCTAssertEqual(self.read("").lines, [])
        XCTAssertEqual(self.read("\n\n  \n").lines, [])
    }

    func testAnAddressAloneIsARecipientWhoseAmountIsEnteredAfterwards() {
        let read = read("\(g(1))\n\(g(2)),\n\(g(3)) \n")
        XCTAssertEqual(read.lines.map(\.status), [.valid(address: g(1), amount: nil), .valid(address: g(2), amount: nil), .valid(address: g(3), amount: nil)])
        var list = DisperseList()
        XCTAssertTrue(read.apply(to: &list))
        XCTAssertEqual(list.recipients.map(\.amount), [0, 0, 0])
        XCTAssertEqual(list.issues(), [.needsAmount(count: 3)])
        list.splitEqually(10)
        XCTAssertEqual(list.recipients.map(\.amount), [4, 3, 3])
        XCTAssertTrue(list.canReview())
    }

    func testALineThatCantBeReadSaysWhy() {
        let muxed = StrKey.encode(.muxed, [UInt8](repeating: 3, count: 40))
        let secret = StrKey.encode(.seed, [UInt8](repeating: 4, count: 32))
        let text = """
        not-an-address,5
        \(muxed),5
        \(secret),5
        \(g(1)),five
        \(g(1)),0
        \(g(1)),1.00000001
        \(g(1)),99999999999999999999
        \(g(1)),1,000
        \(g(1)),5,memo
        \(g(1)) 5 USDC
        \(g(1)),-5
        ,5
        """
        XCTAssertEqual(read(text).lines.map(\.status), [
            .invalid(.address(.notAnAddress)), .invalid(.address(.muxed)), .invalid(.address(.secretKey)),
            .invalid(.amount(.notANumber)), .invalid(.amount(.zero)), .invalid(.amount(.tooManyDecimals(max: 7))), .invalid(.amount(.tooLarge)),
            // A grouping comma is never guessed at: 1,000 could be a thousand, or one and another column.
            .invalid(.extraText), .invalid(.extraText), .invalid(.extraText),
            .invalid(.amount(.notANumber)), .invalid(.address(.empty)),
        ])
        let read = read(text)
        XCTAssertEqual([read.count(.all), read.count(.valid), read.count(.invalid), read.recipientsToImport], [12, 0, 12, 0])
        XCTAssertEqual(read.invalidText.split(separator: "\n").count, 12)
        XCTAssertTrue(read.invalidText.hasPrefix("not-an-address,5\n"))
    }

    func testAnAddressTheTextOrTheListAlreadyHasIsADuplicate() {
        var list = DisperseList()
        list.add(address: g(9), amount: 100)
        let text = "\(g(1)),1\n\(g(2)),2\n\(g(1).lowercased()),3\n\(g(9)),4\n\(g(1)),5\nnope\n"
        let read = read(text, into: list)
        XCTAssertEqual(read.lines.map(\.status), [
            .valid(address: g(1), amount: one), .valid(address: g(2), amount: 2 * one),
            .duplicate(address: g(1), amount: 3 * one, of: .line(1)), .duplicate(address: g(9), amount: 4 * one, of: .list),
            .duplicate(address: g(1), amount: 5 * one, of: .line(1)), .invalid(.address(.notAnAddress)),
        ])
        XCTAssertEqual([read.count(.all), read.count(.valid), read.count(.duplicates), read.count(.invalid)], [6, 2, 3, 1])
        XCTAssertEqual(read.lines(.duplicates).map(\.number), [3, 4, 5])
        XCTAssertEqual(read.lines(.invalid).map(\.text), ["nope"])
    }

    func testADuplicateIsKeptMergedOrSkippedAsTheUserChooses() throws {
        var held = DisperseList()
        held.add(address: g(9), amount: 100)
        let text = "\(g(1)),1\n\(g(1)),3\n\(g(9)),4\n\(g(2)),2\n\(g(1)),5\n"
        var read = read(text, into: held)
        let duplicates = read.lines(.duplicates)
        XCTAssertEqual(duplicates.map(\.number), [2, 3, 5])
        // Until the user chooses, a duplicate is imported as a row of its own, and the list then says so.
        XCTAssertEqual(duplicates.map { read.choice(for: $0) }, [.keep, .keep, .keep])
        XCTAssertEqual(read.recipientsToImport, 5)
        var kept = held
        XCTAssertTrue(read.apply(to: &kept))
        XCTAssertEqual(kept.recipients.map(\.address), [g(9), g(1), g(1), g(9), g(2), g(1)])
        XCTAssertEqual(kept.duplicates.map(\.count), [2, 3])
        // Merge adds a line's amount to the row its address already has, in the list or from this text; Skip leaves it out.
        read.choose(.merge, for: duplicates[0])
        read.choose(.merge, for: duplicates[1])
        read.choose(.skip, for: duplicates[2])
        // A valid line has nothing to choose.
        read.choose(.skip, for: try XCTUnwrap(read.lines.first))
        XCTAssertEqual(read.recipientsToImport, 2)
        var merged = held
        XCTAssertTrue(read.apply(to: &merged))
        XCTAssertEqual(merged.recipients.map(\.address), [g(9), g(1), g(2)])
        XCTAssertEqual(merged.recipients.map(\.amount), [100 + 4 * one, 4 * one, 2 * one])
        XCTAssertTrue(merged.duplicates.isEmpty)
        // One choice for all of them.
        read.chooseAll(.merge)
        XCTAssertEqual(duplicates.map { read.choice(for: $0) }, [.merge, .merge, .merge])
        var all = held
        read.apply(to: &all)
        XCTAssertEqual(all.recipients.map(\.amount), [100 + 4 * one, 9 * one, 2 * one])
    }

    func testAnImportThatDoesntFitAddsNothing() {
        var list = DisperseList(limit: 3)
        list.add(address: g(9), amount: 1)
        let read = read("\(g(1)),1\n\(g(2)),2\n\(g(3)),3\n", into: list)
        XCTAssertEqual(read.over(list), 1)
        XCTAssertFalse(read.apply(to: &list))
        XCTAssertEqual(list.count, 1)
        let fits = self.read("\(g(1)),1\n\(g(2)),2\n", into: list)
        XCTAssertEqual(fits.over(list), 0)
        XCTAssertTrue(fits.apply(to: &list))
        XCTAssertEqual(list.count, 3)
    }

    func testSixLinesWithADuplicateAndAnInvalidOneMergeToFourRecipients() {
        // The walkthrough's paste: four recipients, one of them listed twice, and a line that isn't an address.
        let text = "\(g(1)), 1.5\n\(g(2)), 2\n\(c(3)), 0.25\n\(g(1)), 0.5\nGABC, 1\n\(g(4)), 3\n"
        var read = read(text)
        XCTAssertEqual([read.count(.all), read.count(.valid), read.count(.duplicates), read.count(.invalid)], [6, 4, 1, 1])
        read.chooseAll(.merge)
        XCTAssertEqual(read.recipientsToImport, 4)
        var list = DisperseList()
        XCTAssertTrue(read.apply(to: &list))
        XCTAssertEqual(list.recipients.map(\.amount), [20_000_000, 20_000_000, 2_500_000, 30_000_000])
        XCTAssertEqual(list.total, 72_500_000)
        XCTAssertTrue(list.canReview(available: 100 * one))
        XCTAssertEqual(list.payouts.map(\.amount), ["20000000", "20000000", "2500000", "30000000"])
    }

    /// Fails before the fix: the list let the token's own contract and the Disperse contract be paid, and whatever went
    /// there was lost for good.
    func testTheTokensContractAndDisperseItselfAreIssuesThatBlock() {
        let token = StrKey.contractID([UInt8](repeating: 41, count: 32))
        let disperse = StrKey.contractID([UInt8](repeating: 42, count: 32))
        let friend = StrKey.accountID([UInt8](repeating: 21, count: 32))
        var list = DisperseList()
        list.add(address: friend, amount: 1)
        list.add(address: token, amount: 2)
        list.add(address: disperse, amount: 3)
        list.add(address: token, amount: 4)
        let issues = list.issues(lost: [token, disperse])
        XCTAssertEqual(issues.filter { if case .lost = $0 { true } else { false } }, [.lost(address: token), .lost(address: disperse)], "each address once, in order")
        XCTAssertTrue(issues.contains(.lost(address: token)))
        XCTAssertTrue(DisperseList.Issue.lost(address: token).blocks)
        XCTAssertFalse(list.canReview(lost: [token, disperse]))
        list.remove(list.recipients[1].id)
        list.remove(list.recipients[1].id)
        list.remove(list.recipients[1].id)
        XCTAssertFalse(list.canReview(lost: [token, disperse]), "one recipient left: too few")
        list.add(address: g(9), amount: 5)
        XCTAssertTrue(list.canReview(lost: [token, disperse]))
    }
}
