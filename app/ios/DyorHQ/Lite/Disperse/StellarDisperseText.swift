// What the Disperse screens say about a list's problems (docs/DESIGN-stellar-native.md §3.5). Internal builds only
// (STELLAR_LITE). Every string is in the table StellarDisperse.
#if STELLAR_LITE
import DyorLite
import Foundation
import SwiftUI

enum StellarDisperseText {
    /// The feature's name: the tab, its title, Home's action.
    static var title: String {
        liteTr(LocalizedStringResource("Disperse", table: "StellarDisperse", comment: "[tight] The name of the Stellar feature that pays many addresses in one confirmation: its tab, its screen's title and Home's button. A verb used as a name"))
    }

    /// Why an address can't join the list, in Send's words.
    static func describe(_ problem: DisperseList.AddressProblem) -> String {
        switch problem {
        case .empty, .notAnAddress: StellarSendProblem.notAnAddress.text
        case .muxed: StellarSendProblem.muxed.text
        case .secretKey: StellarSendProblem.secretKey.text
        }
    }

    static func describe(_ problem: DisperseList.AmountProblem) -> String {
        switch problem {
        case .notANumber:
            liteTr(LocalizedStringResource("Write the amount as digits with a point for decimals, like 12.5.", table: "StellarDisperse", comment: "Disperse on Stellar: an amount typed or pasted can't be read (it has a comma, a sign, a unit or letters)"))
        case .zero:
            liteTr(LocalizedStringResource("The amount is 0.", table: "StellarDisperse", comment: "Disperse on Stellar: an amount typed or pasted is zero"))
        case .tooManyDecimals(let max):
            liteTr(LocalizedStringResource("This token has \(max) decimals at most.", table: "StellarDisperse", comment: "Disperse on Stellar: an amount typed or pasted has more decimals than the token has. The value is a count of decimals (7)"))
        case .tooLarge:
            liteTr(LocalizedStringResource("The amount is too large.", table: "StellarDisperse", comment: "Disperse on Stellar: an amount typed or pasted is larger than any amount can be"))
        }
    }

    static func describe(_ problem: DisperseList.AddProblem) -> String {
        switch problem {
        case .address(let problem): describe(problem)
        case .amount(let problem): describe(problem)
        case .full(let limit): full(limit)
        }
    }

    static func describe(_ problem: DisperseLine.Problem) -> String {
        switch problem {
        case .address(let problem): describe(problem)
        case .amount(let problem): describe(problem)
        case .extraText:
            liteTr(LocalizedStringResource("More than an address and an amount on the line.", table: "StellarDisperse", comment: "Disperse on Stellar, the review of a pasted list: a line holds something after the address and the amount"))
        }
    }

    static func full(_ limit: Int) -> String {
        liteTr(LocalizedStringResource("A dispersal takes up to \(limit) recipients.", table: "StellarDisperse", comment: "Disperse on Stellar: the list is full. The value is the most recipients one dispersal takes (100)"))
    }

    /// One of the list's issues, as its card says it. `code`: the token's.
    static func describe(_ issue: DisperseList.Issue, code: String, decimals: Int) -> String {
        switch issue {
        case let .duplicate(address, count):
            liteTr(LocalizedStringResource("\(address.stellarShort) is listed \(count) times.", table: "StellarDisperse", comment: "Disperse on Stellar, an issue to fix: the same address is on the list more than once. The first value is a short Stellar address (GBQ4…7ZKD), the second how many times (2 or more)"))
        case .needsAmount(let count):
            liteTr(LocalizedStringResource("\(count) recipients need an amount.", table: "StellarDisperse", comment: "Disperse on Stellar, an issue to fix: this many recipients on the list have no amount yet"))
        case .totalTooLarge:
            liteTr(LocalizedStringResource("The total is too large to send.", table: "StellarDisperse", comment: "Disperse on Stellar, an issue to fix: the list's amounts add up to more than any amount can be"))
        case .overBalance(let short):
            liteTr(LocalizedStringResource("The total is \(StellarFormat.units(short, decimals: decimals)) \(code) more than you can send.", table: "StellarDisperse", comment: "Disperse on Stellar, an issue to fix: the list adds up to more than the account can send. The first value is an amount, the second the token's code (USDC)"))
        case .noTrustline(let address):
            liteTr(LocalizedStringResource("\(address.stellarShort) hasn't enabled \(code), so it can't receive it.", table: "StellarDisperse", comment: "Disperse on Stellar, an issue to fix: a recipient's account has no trustline for the token. The first value is a short Stellar address (GBQ4…7ZKD), the second the token's code (USDC)"))
        case .noAccount(let address):
            liteTr(LocalizedStringResource("\(address.stellarShort) doesn't exist yet. Only XLM can create an account.", table: "StellarDisperse", comment: "Disperse on Stellar, an issue to fix: a recipient's account isn't on the network, and the token isn't XLM. The value is a short Stellar address (GBQ4…7ZKD). XLM is never translated"))
        case .belowNewAccountMinimum(let address):
            liteTr(LocalizedStringResource("\(address.stellarShort) doesn't exist yet. Send it at least 1 XLM to create it.", table: "StellarDisperse", comment: "Disperse on Stellar, an issue to fix: a recipient's account isn't on the network and its XLM amount is under the 1 XLM that creates it. The value is a short Stellar address (GBQ4…7ZKD). XLM is never translated"))
        case .lost(let address):
            liteTr(LocalizedStringResource("\(address.stellarShort) is the token's own contract or Disperse itself: whatever is sent there is lost for good.", table: "StellarDisperse", comment: "Disperse on Stellar, an issue to fix: a recipient is the contract of the token being sent, or the Disperse contract, neither of which can ever send anything back. The value is a short Stellar address (CBQ4…7ZKD). Disperse is the feature's name, translated as in the app"))
        case .noContract(let address):
            liteTr(LocalizedStringResource("No contract exists at \(address.stellarShort), so nothing sent there could come back.", table: "StellarDisperse", comment: "Disperse on Stellar, an issue to fix: a C… address on the list has no contract deployed. The value is a short Stellar address (CBQ4…7ZKD)"))
        case .ownAddress:
            liteTr(LocalizedStringResource("Your own address is on the list.", table: "StellarDisperse", comment: "Disperse on Stellar, a note under the list: the user's own address is one of the recipients, which is allowed"))
        case .contracts(let count):
            liteTr(LocalizedStringResource("\(count) recipients are contracts, not wallets. Most contracts can't send tokens back.", table: "StellarDisperse", comment: "Disperse on Stellar, a note under the list: this many recipients are contract addresses (C…), which is allowed"))
        case .createsAccounts(let count):
            liteTr(LocalizedStringResource("\(count) accounts don't exist yet. The XLM you send creates them.", table: "StellarDisperse", comment: "Disperse on Stellar, a note under the list: this many recipients' accounts aren't on the network yet, and sending them XLM creates them. XLM is never translated"))
        }
    }

    /// "12 recipients": a count of recipients, as the footer, the review and the result say it.
    /// An amount as a review shows a recipient's: exact, with every decimal the asset has, never rounded ("1250.0000001 XLM").
    static func exact(_ units: Int64, code: String, decimals: Int) -> String {
        "\(DisperseList.plain(units, decimals: decimals)) \(code)"
    }

    static func recipients(_ count: Int) -> String {
        liteTr(LocalizedStringResource("\(count) recipients", table: "StellarDisperse", comment: "[tight] Disperse on Stellar: a count of the recipients a dispersal pays"))
    }
}

extension String {
    /// A Stellar address in groups of four, as a row shows it whole: easier to check against its source than 56
    /// characters in a row. Thin spaces, so two lines hold it.
    var stellarGrouped: String {
        var out = ""
        for (index, character) in enumerated() {
            if index > 0, index % 4 == 0 { out.append("\u{2009}") }
            out.append(character)
        }
        return out
    }
}
#endif
