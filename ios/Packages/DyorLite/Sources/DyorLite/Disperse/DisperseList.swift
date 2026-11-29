import Foundation
import StellarKit

/// A dispersal's list, as the user builds it (docs/DESIGN-stellar-native.md §3.5): who is paid and how much, in the
/// order they will be paid. Everything here is plain data and arithmetic on whole base units (an asset's smallest
/// unit: 7 decimals for a Stellar asset), never floating point, so the screen can show a total, a balance left and
/// the list's problems without asking anyone, and the list the user confirms is exactly the one the plan is held to
/// (`PlanBindings.Destination.confirmedList`).
public struct DisperseList: Equatable, Sendable {
    /// The fewest and the most recipients one dispersal takes, and how many are paid in one transaction: the server's
    /// limits (`LiteConfig.Limits`) when it states them.
    public static let minRecipients = 2
    public static let maxRecipients = 100
    public static let batchSize = 50
    /// What a Stellar account needs to exist: 1 XLM, in stroops. XLM sent to an account that doesn't exist yet creates
    /// it, and must be at least this.
    public static let newAccountMinimum: Int64 = 10_000_000

    /// One recipient: a checked address (G… or C…, as its canonical StrKey) and what it receives, in base units. An
    /// amount of 0 is one still to enter.
    public struct Recipient: Equatable, Sendable, Identifiable {
        /// Stable while the list lives: a row keeps its place in the screen through edits, merges and removals.
        public let id: Int
        public let address: String
        public var amount: Int64

        public var isContract: Bool { address.hasPrefix("C") }
    }

    public private(set) var recipients: [Recipient] = []
    /// The asset's decimals: what one whole unit is in base units.
    public private(set) var decimals: Int
    /// The most recipients this list takes.
    public let limit: Int
    /// The fewest it can be sent to.
    public let minimum: Int
    private var nextID = 1

    public init(decimals: Int = 7, limit: Int = DisperseList.maxRecipients, minimum: Int = DisperseList.minRecipients) {
        self.decimals = decimals
        self.limit = limit
        self.minimum = minimum
    }

    public var isEmpty: Bool { recipients.isEmpty }
    public var count: Int { recipients.count }
    /// How many more recipients the list takes.
    public var room: Int { max(0, limit - recipients.count) }

    // MARK: Addresses and amounts

    /// A typed or pasted address, read: a G… account or C… contract whose checksum holds, as its canonical StrKey
    /// (upper case); otherwise why not.
    public enum AddressProblem: Error, Equatable, Sendable {
        case empty
        /// A muxed M… address, which DyorHQ doesn't send to.
        case muxed
        /// An S… secret key: never an address, and never to be pasted anywhere.
        case secretKey
        case notAnAddress
    }

    public static func address(_ text: String) -> Result<String, AddressProblem> {
        let t = clean(text).uppercased()
        guard !t.isEmpty else { return .failure(.empty) }
        if let key = try? StrKey.decode(.accountID, t) { return .success(StrKey.encode(.accountID, key)) }
        if let hash = try? StrKey.decode(.contract, t) { return .success(StrKey.encode(.contract, hash)) }
        if t.hasPrefix("M"), t.count == 69 { return .failure(.muxed) }
        if t.hasPrefix("S"), t.count == 56 { return .failure(.secretKey) }
        return .failure(.notAnAddress)
    }

    /// Why a written amount can't be read.
    public enum AmountProblem: Error, Equatable, Sendable {
        /// Not digits with at most one decimal point ("12.5"): a thousands separator, a decimal comma, a sign, a unit.
        case notANumber
        case zero
        /// More decimals than the asset has.
        case tooManyDecimals(max: Int)
        case tooLarge
    }

    /// An amount written as plain digits with a point for decimals ("12.5", ".5", "1000"), in base units. Never rounded:
    /// more decimals than the asset has is a problem (zeros past them aren't), as is anything that isn't such a number.
    public static func amount(_ text: String, decimals: Int) -> Result<Int64, AmountProblem> {
        let t = Array(clean(text).utf8)
        let point = UInt8(ascii: ".")
        let digits = UInt8(ascii: "0")...UInt8(ascii: "9")
        guard !t.isEmpty, t.allSatisfy({ digits.contains($0) || $0 == point }), t.filter({ $0 == point }).count <= 1, t.contains(where: digits.contains) else {
            return .failure(.notANumber)
        }
        let parts = t.split(separator: point, maxSplits: 1, omittingEmptySubsequences: false)
        let whole = Array(parts[0])
        var fraction = parts.count > 1 ? Array(parts[1]) : []
        while fraction.count > decimals, fraction.last == digits.lowerBound { fraction.removeLast() }
        guard fraction.count <= decimals else { return .failure(.tooManyDecimals(max: decimals)) }
        fraction += [UInt8](repeating: digits.lowerBound, count: decimals - fraction.count)
        var units: Int64 = 0
        for digit in whole + fraction {
            let (times, o1) = units.multipliedReportingOverflow(by: 10)
            let (sum, o2) = times.addingReportingOverflow(Int64(digit - digits.lowerBound))
            guard !o1, !o2 else { return .failure(.tooLarge) }
            units = sum
        }
        return units > 0 ? .success(units) : .failure(.zero)
    }

    /// Base units as plain digits with a point for decimals and no grouping ("12.5"): what an amount field holds, what a
    /// CSV carries, and what `amount(_:decimals:)` reads back to the same number.
    public static func plain(_ units: Int64, decimals: Int) -> String {
        let digits = String(units.magnitude)
        let padded = String(repeating: "0", count: max(0, decimals + 1 - digits.count)) + digits
        let whole = padded.dropLast(decimals)
        var fraction = String(padded.suffix(decimals))
        while fraction.hasSuffix("0") { fraction.removeLast() }
        return (units < 0 ? "-" : "") + whole + (fraction.isEmpty ? "" : "." + fraction)
    }

    /// `text` without the characters a paste can carry unseen (zero-width and direction marks, a byte-order mark), with
    /// every kind of blank as a space, and without blanks around it.
    static func visible(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2069, 0xFEFF, 0x00AD: continue
            case 0x00A0, 0x2000...0x200A, 0x202F, 0x205F, 0x3000: out.append(" ")
            default: out.append(scalar)
            }
        }
        return String(out).trimmingCharacters(in: .whitespaces)
    }

    /// One value as typed or pasted (an address, an amount, a table's field): `visible`, and without the quotes a
    /// spreadsheet's export puts around it.
    static func clean(_ text: String) -> String {
        let t = visible(text)
        guard t.count >= 2, t.hasPrefix("\""), t.hasSuffix("\"") else { return t }
        return String(t.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
    }

    // MARK: Editing

    /// Why a recipient can't be added.
    public enum AddProblem: Error, Equatable, Sendable {
        case address(AddressProblem)
        case amount(AmountProblem)
        /// The list holds as many as a dispersal takes.
        case full(limit: Int)
    }

    /// Adds a recipient at the end. `amount` nil or 0 leaves it to enter. The same address may be added again: the
    /// list then says so (`duplicates`), and Merge adds the amounts up.
    @discardableResult
    public mutating func add(address text: String, amount: Int64?) -> Result<Recipient, AddProblem> {
        guard room > 0 else { return .failure(.full(limit: limit)) }
        switch Self.address(text) {
        case .failure(let problem): return .failure(.address(problem))
        case .success(let address):
            let recipient = Recipient(id: nextID, address: address, amount: max(0, amount ?? 0))
            nextID += 1
            recipients.append(recipient)
            return .success(recipient)
        }
    }

    public mutating func remove(_ id: Int) {
        recipients.removeAll { $0.id == id }
    }

    public mutating func removeAll() {
        recipients.removeAll()
    }

    /// Sets what a recipient receives, in base units (0: still to enter).
    public mutating func setAmount(_ id: Int, _ amount: Int64) {
        guard let i = recipients.firstIndex(where: { $0.id == id }) else { return }
        recipients[i].amount = max(0, amount)
    }

    /// Puts a removed recipient back where it was (an undo), keeping its id.
    public mutating func restore(_ recipient: Recipient, at index: Int) {
        guard !recipients.contains(where: { $0.id == recipient.id }), room > 0 else { return }
        recipients.insert(recipient, at: min(max(0, index), recipients.count))
    }

    /// Another asset: amounts stay what they read as ("12.5" stays 12.5), in the new asset's base units. An amount the
    /// new asset can't hold exactly (more decimals than it has), or that no longer fits, is cleared for the user to
    /// enter again.
    public mutating func setDecimals(_ decimals: Int) {
        guard decimals != self.decimals else { return }
        for i in recipients.indices {
            let text = Self.plain(recipients[i].amount, decimals: self.decimals)
            recipients[i].amount = (try? Self.amount(text, decimals: decimals).get()) ?? 0
        }
        self.decimals = decimals
    }

    // MARK: Duplicates

    /// The addresses listed more than once, in the order they first appear, each with how many times.
    public var duplicates: [(address: String, count: Int)] {
        var counts: [String: Int] = [:]
        for r in recipients { counts[r.address, default: 0] += 1 }
        var seen = Set<String>()
        return recipients.compactMap { r in
            guard let n = counts[r.address], n > 1, seen.insert(r.address).inserted else { return nil }
            return (r.address, n)
        }
    }

    /// One row per address: each address listed more than once keeps its first row, with every amount it was listed
    /// with added up. An address whose amounts don't add up within what an amount can be is left as it is. Returns how
    /// many rows went.
    @discardableResult
    public mutating func mergeDuplicates(only address: String? = nil) -> Int {
        var first: [String: Int] = [:]
        var merged: [Recipient] = []
        var unmergeable = Set<String>()
        // What each address adds up to, before any row moves.
        var totals: [String: Int64] = [:]
        for r in recipients where address == nil || r.address == address {
            let (sum, overflow) = (totals[r.address] ?? 0).addingReportingOverflow(r.amount)
            if overflow { unmergeable.insert(r.address) } else { totals[r.address] = sum }
        }
        for r in recipients {
            let mergeable = (address == nil || r.address == address) && !unmergeable.contains(r.address)
            if mergeable, let at = first[r.address] {
                merged[at].amount = totals[r.address] ?? merged[at].amount
            } else {
                if mergeable { first[r.address] = merged.count }
                merged.append(r)
            }
        }
        let removed = recipients.count - merged.count
        recipients = merged
        return removed
    }

    // MARK: Totals

    /// What the list sends in all, in base units; nil when it is more than an amount can be.
    public var total: Int64? {
        var sum: Int64 = 0
        for r in recipients {
            let (next, overflow) = sum.addingReportingOverflow(r.amount)
            if overflow { return nil }
            sum = next
        }
        return sum
    }

    /// What `balance` (base units) is left at once the list is sent: negative when the list sends more than it holds,
    /// nil when the total is more than an amount can be.
    public func balanceAfter(_ balance: Int64) -> Int64? {
        guard let total else { return nil }
        let (left, overflow) = balance.subtractingReportingOverflow(total)
        return overflow ? nil : left
    }

    /// How many recipients have no amount yet.
    public var withoutAmount: Int { recipients.filter { $0.amount <= 0 }.count }

    // MARK: Split equally

    /// `total` (base units) across `count` recipients: each gets the same whole number of base units, and what is left
    /// over goes one base unit at a time to the first ones, so the amounts add up to `total` exactly.
    public static func split(_ total: Int64, across count: Int) -> [Int64] {
        guard count > 0, total > 0 else { return Array(repeating: 0, count: max(0, count)) }
        let each = total / Int64(count)
        let extra = Int(total % Int64(count))
        return (0..<count).map { each + ($0 < extra ? 1 : 0) }
    }

    /// What "x each" says for a split of `total` across the list: the amount every recipient gets at least, and how
    /// many of the first get one base unit more.
    public func share(of total: Int64) -> (each: Int64, extra: Int) {
        guard count > 0, total > 0 else { return (0, 0) }
        return (total / Int64(count), Int(total % Int64(count)))
    }

    /// Splits `total` across every recipient, in the list's order (`split(_:across:)`).
    public mutating func splitEqually(_ total: Int64) {
        let shares = Self.split(total, across: recipients.count)
        for i in recipients.indices { recipients[i].amount = shares[i] }
    }

    // MARK: Sending

    /// The list as the plan pays it and as the user confirms it: each address and its amount in base units, in order.
    public var payouts: [Intent.Payout] {
        recipients.map { Intent.Payout(to: $0.address, amount: String($0.amount)) }
    }

    /// The list in the batches it is sent in, `size` recipients to a transaction, in order.
    public func batches(of size: Int = DisperseList.batchSize) -> [[Recipient]] {
        guard size > 0 else { return recipients.isEmpty ? [] : [recipients] }
        return stride(from: 0, to: recipients.count, by: size).map { Array(recipients[$0..<min($0 + size, recipients.count)]) }
    }

    // MARK: Export

    /// The list as CSV, one recipient per line: `address,amount`, the amount as plain digits with a point for decimals.
    /// What a paste or an import reads back to the same list.
    public var csv: String {
        recipients.map { "\($0.address),\(Self.plain($0.amount, decimals: decimals))" }.joined(separator: "\n") + (recipients.isEmpty ? "" : "\n")
    }

    /// "dyorhq-disperse-2026-11-15.csv": the export's name, dated in `calendar`'s time zone.
    public static func exportName(on date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "dyorhq-disperse-%04d-%02d-%02d.csv", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    // MARK: Problems

    /// What stands between the list and its review, or is worth saying before it: each as the screen's issues card
    /// lists it.
    public enum Issue: Equatable, Sendable {
        /// An address listed `count` times. Merge adds its amounts up.
        case duplicate(address: String, count: Int)
        /// `count` recipients have no amount yet.
        case needsAmount(count: Int)
        /// The total is more than an amount can be.
        case totalTooLarge
        /// The list sends `short` base units more than the account can send of the asset.
        case overBalance(short: Int64)
        /// A recipient that can't receive the asset: an account that hasn't enabled it.
        case noTrustline(address: String)
        /// An account that doesn't exist yet can't receive anything but XLM.
        case noAccount(address: String)
        /// XLM to an account that doesn't exist yet creates it: its first amount must be at least 1 XLM.
        case belowNewAccountMinimum(address: String)
        /// No contract exists at a C… address: nothing sent there could come back.
        case noContract(address: String)
        /// The token's own contract or Disperse itself: neither ever sends anything back.
        case lost(address: String)
        /// The user's own address is on the list. Allowed.
        case ownAddress
        /// `count` recipients are contracts, not wallets. Allowed.
        case contracts(count: Int)
        /// `count` recipients are accounts XLM will create. Allowed.
        case createsAccounts(count: Int)

        /// Whether the list can be reviewed while this stands.
        public var blocks: Bool {
            switch self {
            case .ownAddress, .contracts, .createsAccounts: false
            default: true
            }
        }
    }

    /// The list's issues, the blocking ones first: duplicates, amounts still to enter, a total above `available` (what
    /// the account can send of the asset, when known), then what each recipient needs to receive the asset (`checks`:
    /// the server's answer per address, for the ones it has answered; `xlm`: whether the asset is XLM), then what is
    /// allowed but worth a line. `own`: the user's address. `lost`: the addresses whatever is paid to is lost for good
    /// (the token's own contract, the Disperse contract), each one an issue that blocks.
    public func issues(available: Int64? = nil, checks: [String: StellarDisperseCheck.Recipient] = [:], xlm: Bool = false, own: String? = nil,
                       lost: Set<String> = []) -> [Issue] {
        var blocking: [Issue] = duplicates.map { .duplicate(address: $0.address, count: $0.count) }
        var flagged = Set<String>()
        for r in recipients where lost.contains(r.address) && flagged.insert(r.address).inserted { blocking.append(.lost(address: r.address)) }
        if withoutAmount > 0 { blocking.append(.needsAmount(count: withoutAmount)) }
        if let total {
            if let available, total > available { blocking.append(.overBalance(short: total - available)) }
        } else {
            blocking.append(.totalTooLarge)
        }
        var notes: [Issue] = []
        var seen = Set<String>()
        var created = 0
        for r in recipients where seen.insert(r.address).inserted {
            guard let check = checks[r.address] else { continue }
            guard check.kind == "account" else {
                if !check.exists { blocking.append(.noContract(address: r.address)) }
                continue
            }
            if !check.exists {
                if !xlm {
                    blocking.append(.noAccount(address: r.address))
                } else if r.amount > 0, r.amount < Self.newAccountMinimum {
                    // The first amount listed for it is the one that creates it.
                    blocking.append(.belowNewAccountMinimum(address: r.address))
                } else {
                    created += 1
                }
            } else if check.trusts == false {
                blocking.append(.noTrustline(address: r.address))
            }
        }
        if let own, recipients.contains(where: { $0.address == own }) { notes.append(.ownAddress) }
        let contracts = Set(recipients.filter(\.isContract).map(\.address)).count
        if contracts > 0 { notes.append(.contracts(count: contracts)) }
        if created > 0 { notes.append(.createsAccounts(count: created)) }
        return blocking + notes
    }

    /// Whether the list can go to review: at least `minimum` to pay, every amount entered, and no issue that blocks.
    public func canReview(available: Int64? = nil, checks: [String: StellarDisperseCheck.Recipient] = [:], xlm: Bool = false, own: String? = nil,
                          lost: Set<String> = []) -> Bool {
        recipients.count >= max(1, minimum) && !issues(available: available, checks: checks, xlm: xlm, own: own, lost: lost).contains(where: \.blocks)
    }
}

// MARK: - Pasted and imported text

/// One line of pasted or imported text, read: a recipient to import, one whose address the text or the list already
/// has, or a line that can't be read, with why.
public struct DisperseLine: Equatable, Sendable, Identifiable {
    public enum Problem: Equatable, Sendable {
        case address(DisperseList.AddressProblem)
        case amount(DisperseList.AmountProblem)
        /// More than an address and an amount on the line.
        case extraText
    }

    /// Where a duplicate's address was first seen.
    public enum First: Equatable, Sendable {
        /// On an earlier line of the same text, by its number.
        case line(Int)
        /// Already in the list.
        case list
    }

    public enum Status: Equatable, Sendable {
        /// `amount` nil: the line has an address alone, and its amount is entered (or split) afterwards.
        case valid(address: String, amount: Int64?)
        case duplicate(address: String, amount: Int64?, of: First)
        case invalid(Problem)
    }

    /// The line's number in the text as pasted, from 1 (blank lines count: it is where the user finds the line).
    public let number: Int
    /// The line as pasted, without unseen characters.
    public let text: String
    public let status: Status

    public var id: Int { number }

    public var isValid: Bool { if case .valid = status { true } else { false } }
    public var isDuplicate: Bool { if case .duplicate = status { true } else { false } }
    public var isInvalid: Bool { if case .invalid = status { true } else { false } }
}

/// Pasted or imported text, read line by line, and what the user decides for the lines whose address is already
/// there: the review a paste goes through before it joins the list.
public struct DisperseImport: Equatable, Sendable {
    /// What happens to a line whose address the text or the list already has.
    public enum Choice: Equatable, Sendable {
        /// Imported as a row of its own; the list then says the address is there twice.
        case keep
        /// Its amount is added to the row that address already has.
        case merge
        /// Left out.
        case skip
    }

    public enum Filter: Equatable, Sendable, CaseIterable {
        case all, valid, duplicates, invalid
    }

    public let lines: [DisperseLine]
    /// The choice for each duplicate line, by its number; `keep` until the user chooses.
    public private(set) var choices: [Int: Choice] = [:]

    /// Reads `text`: one recipient per line, an address, then a comma, a semicolon, a tab or spaces, then its amount
    /// (plain digits with a point for decimals). An address alone is a recipient whose amount is entered afterwards.
    /// Blank lines are passed over, as is a first line that is a table's heading ("address,amount"). A line whose
    /// address an earlier line has, or `list` already holds, is a duplicate.
    public init(text: String, into list: DisperseList) {
        var lines: [DisperseLine] = []
        var firstSeen: [String: Int] = [:]
        let held = Set(list.recipients.map(\.address))
        var heading = true
        let raw = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for (index, rawLine) in raw.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = DisperseList.visible(String(rawLine))
            guard !line.isEmpty else { continue }
            let fields = Self.fields(line)
            if heading {
                heading = false
                if let first = fields.first?.lowercased(), ["address", "recipient", "wallet", "to"].contains(first) { continue }
            }
            let number = index + 1
            lines.append(DisperseLine(number: number, text: line, status: Self.read(fields, decimals: list.decimals, held: held, firstSeen: &firstSeen, number: number)))
        }
        self.lines = lines
    }

    /// A line's fields: split at commas, semicolons and tabs when it has any, else at blanks. Fields are trimmed and
    /// unquoted; empty ones at the end are dropped ("G…," is an address alone).
    static func fields(_ line: String) -> [String] {
        let strong: Set<Character> = [",", ";", "\t"]
        var parts = line.contains(where: strong.contains)
            ? line.split(omittingEmptySubsequences: false, whereSeparator: strong.contains).map(String.init)
            : line.split(whereSeparator: \.isWhitespace).map(String.init)
        parts = parts.map(DisperseList.clean)
        while parts.count > 1, parts.last?.isEmpty == true { parts.removeLast() }
        return parts
    }

    private static func read(_ fields: [String], decimals: Int, held: Set<String>, firstSeen: inout [String: Int], number: Int) -> DisperseLine.Status {
        guard fields.count <= 2 else { return .invalid(.extraText) }
        let address: String
        switch DisperseList.address(fields.first ?? "") {
        case .failure(let problem): return .invalid(.address(problem))
        case .success(let read): address = read
        }
        var amount: Int64?
        if fields.count == 2 {
            switch DisperseList.amount(fields[1], decimals: decimals) {
            case .failure(let problem): return .invalid(.amount(problem))
            case .success(let units): amount = units
            }
        }
        if let first = firstSeen[address] { return .duplicate(address: address, amount: amount, of: .line(first)) }
        firstSeen[address] = number
        return held.contains(address) ? .duplicate(address: address, amount: amount, of: .list) : .valid(address: address, amount: amount)
    }

    // MARK: The review

    public func count(_ filter: Filter) -> Int { lines(filter).count }

    public func lines(_ filter: Filter) -> [DisperseLine] {
        switch filter {
        case .all: lines
        case .valid: lines.filter(\.isValid)
        case .duplicates: lines.filter(\.isDuplicate)
        case .invalid: lines.filter(\.isInvalid)
        }
    }

    public func choice(for line: DisperseLine) -> Choice { choices[line.number] ?? .keep }

    public mutating func choose(_ choice: Choice, for line: DisperseLine) {
        guard line.isDuplicate else { return }
        choices[line.number] = choice
    }

    /// The same choice for every duplicate line.
    public mutating func chooseAll(_ choice: Choice) {
        for line in lines where line.isDuplicate { choices[line.number] = choice }
    }

    /// How many rows the import adds to the list: its valid lines, and the duplicates kept as rows of their own.
    public var recipientsToImport: Int {
        lines.filter { $0.isValid || ($0.isDuplicate && choice(for: $0) == .keep) }.count
    }

    /// The lines that can't be read, as pasted, one per line: what the user copies out to fix.
    public var invalidText: String {
        lines.filter(\.isInvalid).map(\.text).joined(separator: "\n")
    }

    /// How many more rows the import adds than `list` has room for; 0 when it fits.
    public func over(_ list: DisperseList) -> Int { max(0, recipientsToImport - list.room) }

    /// Adds the import to `list`, line by line in the text's order: a valid line as a new row, a duplicate as the user
    /// chose. Nothing is added when it doesn't fit (`over`); returns whether it was.
    @discardableResult
    public func apply(to list: inout DisperseList) -> Bool {
        guard over(list) == 0 else { return false }
        for line in lines {
            switch line.status {
            case let .valid(address, amount):
                list.add(address: address, amount: amount)
            case let .duplicate(address, amount, _):
                switch choice(for: line) {
                case .keep: list.add(address: address, amount: amount)
                case .merge: list.addAmount(amount ?? 0, to: address)
                case .skip: break
                }
            case .invalid:
                break
            }
        }
        return true
    }
}

extension DisperseList {
    /// Adds `amount` to the first row `address` has. An amount that would no longer fit is left out.
    mutating func addAmount(_ amount: Int64, to address: String) {
        guard let i = recipients.firstIndex(where: { $0.address == address }) else { return }
        let (sum, overflow) = recipients[i].amount.addingReportingOverflow(max(0, amount))
        if !overflow { recipients[i].amount = sum }
    }
}
