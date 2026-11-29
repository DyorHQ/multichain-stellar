// Import a wallet's and Watch an address's checks (the approved "Trailhead" spec): a recovery phrase against the BIP-39
// list and checksum, a secret key's format, what the footer shows while the user is still typing, the wallet an input
// opens, and what Watch makes of an address, a contract or a secret key. Every vector is made at run time: no phrase
// or key is written in this file.
@testable import DyorHQ
import StellarKit
import SwiftUI
import UIKit
import XCTest

@MainActor
final class StellarOnboardingImportTests: XCTestCase {
    typealias Validator = StellarImportValidator

    // MARK: - Vectors, made at run time

    /// The phrase of all-zero entropy (12 words): valid, with a known checksum word.
    private func zeroPhrase() throws -> String {
        try XCTUnwrap(Mnemonic.phrase(entropy: [UInt8](repeating: 0, count: 16)))
    }

    private func randomBytes(_ count: Int) -> [UInt8] {
        (0..<count).map { _ in UInt8.random(in: 0...255) }
    }

    private func randomSecretKey() -> String {
        StrKey.encode(.seed, randomBytes(32))
    }

    private func randomAccount() -> String {
        StrKey.encode(.accountID, randomBytes(32))
    }

    /// A valid address of `version` (an account, a contract or a muxed address) whose third and fourth characters are
    /// S: the earliest a run of key characters can start inside one, since the second is always A to D. The fifth is 6
    /// or 7, so neither S starts a key's version byte.
    private func addressWithAnEarlyS(_ version: StrKey.Version) -> String {
        var payload = randomBytes(version == .muxed ? 40 : 32)
        payload[0] = 0x25
        payload[1] = 0x2F
        return StrKey.encode(version, payload)
    }

    /// `text` with its last character swapped for another base32 character: same length, broken checksum.
    private func mangled(_ text: String) -> String {
        let last = text.last ?? "A"
        return String(text.dropLast()) + (last == "A" ? "B" : "A")
    }

    /// A token that is no recovery phrase word: the list's first word with a letter added, checked against the list.
    private func unknownWord() throws -> String {
        let candidate = try XCTUnwrap(Mnemonic.words.first) + "q"
        XCTAssertFalse(Mnemonic.words.contains(candidate))
        return candidate
    }

    /// A token whose first four letters are no recovery phrase word's: Watch never counts it as a phrase word.
    private func notAPhraseWord() throws -> String {
        let candidate = "zq" + (try XCTUnwrap(Mnemonic.words.first))
        XCTAssertFalse(StellarWatchCheck.wordPrefixes.contains(String(candidate.prefix(4))))
        XCTAssertFalse(Mnemonic.words.contains(candidate))
        return candidate
    }

    /// `count` recovery phrase words of four letters or fewer: together too few letters to be taken for a key.
    private func shortWords(_ count: Int) -> [String] {
        Array(Mnemonic.words.filter { $0.count <= 4 }.prefix(count))
    }

    /// `text` in groups of `size` characters with `separator` between them.
    private func groups(_ text: String, of size: Int = 4, separator: String) -> String {
        let characters = Array(text)
        return stride(from: 0, to: characters.count, by: size)
            .map { String(characters[$0..<min($0 + size, characters.count)]) }
            .joined(separator: separator)
    }

    /// Watch wipes `text` with the warning, however it arrives: pasted into the field (no longer typed by hand), through
    /// the Paste button, and typed by hand. `what` names the case: the text itself, which may hold a key, is never put in
    /// a message.
    private func assertWatchWipes(_ text: String, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(StellarWatchCheck.holdsSecretKey(text), what, file: file, line: line)
        XCTAssertEqual(StellarWatchCheck.check(text, final: true), .secretKey, what, file: file, line: line)
        for (pasted, typedByHand) in [(true, false), (false, false), (false, true)] {
            let outcome = StellarWatchInput.apply(text, pasted: pasted, typedByHand: typedByHand)
            XCTAssertTrue(outcome.warn, "\(what), pasted: \(pasted), typed by hand: \(typedByHand)", file: file, line: line)
            XCTAssertTrue(outcome.kept.isEmpty, "\(what), pasted: \(pasted), typed by hand: \(typedByHand)", file: file, line: line)
        }
    }

    // MARK: - Words

    func testWordsAreLowercasedAndSplitOnAnyWhitespace() {
        XCTAssertEqual(Validator.words("  Qx\tRZW\n\nvq  KJ \u{00A0}"), ["qx", "rzw", "vq", "kj"])
        XCTAssertEqual(Validator.words(""), [])
        XCTAssertEqual(Validator.words(" \n\t "), [])
    }

    // MARK: - Recovery phrase

    func testTheAllZeroPhraseIsValidAndOpensItsSEP5Wallet() throws {
        let phrase = try zeroPhrase()
        XCTAssertEqual(Validator.words(phrase).count, 12)
        XCTAssertEqual(Validator.checkPhrase(phrase), .valid)
        let signer = try Validator.signer(kind: .phrase, text: phrase)
        XCTAssertEqual(signer.address, try StellarDerivation.sep5(mnemonic: phrase).address)
        XCTAssertTrue(signer.address.hasPrefix("G"))
    }

    func testEveryPhraseLengthIsValid() throws {
        for bytes in [16, 20, 24, 28, 32] {
            let phrase = try XCTUnwrap(Mnemonic.phrase(entropy: randomBytes(bytes)))
            XCTAssertEqual(Validator.checkPhrase(phrase), .valid, "\(bytes * 3 / 4) words")
            XCTAssertTrue(Validator.phraseLengths.contains(Validator.words(phrase).count))
        }
    }

    func testUppercaseAndExtraWhitespaceAreNormalised() throws {
        let phrase = try zeroPhrase()
        let messy = "\n  " + Validator.words(phrase).map { $0.uppercased() }.joined(separator: " \t\n  ") + "   \n"
        XCTAssertEqual(Validator.checkPhrase(messy), .valid)
        XCTAssertEqual(try Validator.signer(kind: .phrase, text: messy).address,
                       try Validator.signer(kind: .phrase, text: phrase).address)
    }

    func testAnUnknownWordIsNamedByItsPositionOnly() throws {
        var words = Validator.words(try zeroPhrase())
        let unknown = try unknownWord()
        words[4] = unknown
        XCTAssertEqual(Validator.checkPhrase(words.joined(separator: " ")), .unknownWord(position: 5))
        // The first unknown word is the one named, and it is named before the count is judged.
        words[1] = unknown
        XCTAssertEqual(Validator.checkPhrase(words.joined(separator: " ")), .unknownWord(position: 2))
        XCTAssertEqual(Validator.checkPhrase(words.prefix(7).joined(separator: " ")), .unknownWord(position: 2))
    }

    func testThirteenWordsIsABadLength() throws {
        let words = Validator.words(try zeroPhrase())
        let thirteen = words + [words[0]]
        XCTAssertEqual(thirteen.count, 13)
        XCTAssertEqual(Validator.checkPhrase(thirteen.joined(separator: " ")), .badLength)
        XCTAssertEqual(Validator.checkPhrase(words.prefix(5).joined(separator: " ")), .badLength)
        XCTAssertThrowsError(try Validator.signer(kind: .phrase, text: thirteen.joined(separator: " ")))
    }

    func testABrokenChecksumIsABadPhrase() throws {
        // Deterministic: the all-zero phrase with its last word replaced by the first list word that breaks the checksum.
        var words = Validator.words(try zeroPhrase())
        var broken: String?
        for candidate in Mnemonic.words {
            words[words.count - 1] = candidate
            let phrase = words.joined(separator: " ")
            if !Mnemonic.isValid(phrase) {
                broken = phrase
                break
            }
        }
        let phrase = try XCTUnwrap(broken, "some list word breaks the checksum")
        XCTAssertEqual(Validator.checkPhrase(phrase), .badPhrase)
        // SEP-5 alone would open a wallet for these words: the signer refuses them, so no card can come from a typo.
        XCTAssertThrowsError(try Validator.signer(kind: .phrase, text: phrase))
    }

    func testBlanksAreEmpty() {
        XCTAssertEqual(Validator.checkPhrase(""), .empty)
        XCTAssertEqual(Validator.checkPhrase("  \n\t"), .empty)
        XCTAssertEqual(Validator.checkSecretKey(""), .empty)
        XCTAssertEqual(Validator.checkSecretKey(" \n "), .empty)
    }

    // MARK: - What the footer shows while typing

    func testErrorsWaitUntilTheInputSettlesAndTheCountShowsMeanwhile() {
        // A word half typed is never called wrong: the count shows until typing rests (or a paste).
        XCTAssertEqual(Validator.shown(.unknownWord(position: 3), kind: .phrase, wordCount: 3, settled: false), .counting(3))
        XCTAssertEqual(Validator.shown(.unknownWord(position: 3), kind: .phrase, wordCount: 3, settled: true), .unknownWord(position: 3))
        XCTAssertEqual(Validator.shown(.badPhrase, kind: .phrase, wordCount: 12, settled: false), .counting(12))
        XCTAssertEqual(Validator.shown(.badPhrase, kind: .phrase, wordCount: 12, settled: true), .badPhrase)
        // Valid and empty pass at once.
        XCTAssertEqual(Validator.shown(.valid, kind: .phrase, wordCount: 12, settled: false), .valid)
        XCTAssertEqual(Validator.shown(.valid, kind: .secretKey, wordCount: 0, settled: false), .valid)
        XCTAssertEqual(Validator.shown(.empty, kind: .phrase, wordCount: 0, settled: false), .empty)
        XCTAssertEqual(Validator.shown(.empty, kind: .secretKey, wordCount: 0, settled: true), .empty)
        // No count at no words.
        XCTAssertEqual(Validator.shown(.badLength, kind: .phrase, wordCount: 0, settled: false), .empty)
    }

    func testACountNoPhraseHasIsJudgedOnlyAfterAPasteOrPastTwentyFour() {
        // Typing: 13 words may still become 15, so the count stays even once typing rests.
        XCTAssertEqual(Validator.shown(.badLength, kind: .phrase, wordCount: 13, settled: false), .counting(13))
        XCTAssertEqual(Validator.shown(.badLength, kind: .phrase, wordCount: 13, settled: true), .counting(13))
        // Pasted: the text is what it is.
        XCTAssertEqual(Validator.shown(.badLength, kind: .phrase, wordCount: 13, settled: true, pasted: true), .badLength)
        // More words than any phrase has: no more typing can fix it.
        XCTAssertEqual(Validator.shown(.badLength, kind: .phrase, wordCount: 25, settled: false), .counting(25))
        XCTAssertEqual(Validator.shown(.badLength, kind: .phrase, wordCount: 25, settled: true), .badLength)
    }

    func testAnErrorOnScreenStaysWhileItStillHolds() {
        // Words typed after an unknown one leave it unknown: the error stays rather than blinking to the count.
        XCTAssertEqual(Validator.shown(.unknownWord(position: 3), kind: .phrase, wordCount: 5, settled: false,
                                       showing: .unknownWord(position: 3)), .unknownWord(position: 3))
        XCTAssertEqual(Validator.shown(.badSecretKey, kind: .secretKey, wordCount: 0, settled: false, showing: .badSecretKey),
                       .badSecretKey)
        // Another error is new: it waits for typing to rest like any other.
        XCTAssertEqual(Validator.shown(.unknownWord(position: 5), kind: .phrase, wordCount: 5, settled: false,
                                       showing: .unknownWord(position: 3)), .counting(5))
        XCTAssertEqual(Validator.shown(.badLength, kind: .phrase, wordCount: 13, settled: false, showing: .badPhrase), .counting(13))
        // Valid, empty and the count are never held.
        XCTAssertEqual(Validator.shown(.valid, kind: .phrase, wordCount: 12, settled: false, showing: .badPhrase), .valid)
        XCTAssertEqual(Validator.shown(.empty, kind: .phrase, wordCount: 0, settled: false, showing: .unknownWord(position: 1)), .empty)
    }

    func testTheFooterErrorsAreTheErrors() {
        for check: StellarImportCheck in [.unknownWord(position: 1), .badLength, .badPhrase, .badSecretKey] {
            XCTAssertTrue(check.isError, "\(check)")
        }
        for check: StellarImportCheck in [.empty, .counting(4), .valid] {
            XCTAssertFalse(check.isError, "\(check)")
        }
    }

    // MARK: - Secret key

    func testASecretKeyIsCheckedAndOpensItsOwnWallet() throws {
        let seed = randomBytes(32)
        let key = StrKey.encode(.seed, seed)
        XCTAssertEqual(Validator.checkSecretKey(key), .valid)
        XCTAssertEqual(Validator.checkSecretKey("  " + key.lowercased() + "\n"), .valid, "trimmed and upper-cased")
        let signer = try Validator.signer(kind: .secretKey, text: " " + key.lowercased())
        XCTAssertEqual(signer.address, try StellarSigner(seed: seed).address)
    }

    func testAMangledSecretKeyIsRefused() throws {
        let key = randomSecretKey()
        XCTAssertEqual(Validator.checkSecretKey(mangled(key)), .badSecretKey, "checksum")
        XCTAssertEqual(Validator.checkSecretKey(String(key.dropLast(3))), .badSecretKey, "too short")
        XCTAssertEqual(Validator.checkSecretKey(randomAccount()), .badSecretKey, "an address is no key")
        XCTAssertThrowsError(try Validator.signer(kind: .secretKey, text: mangled(key)))
        // While typing, the error waits like any other.
        XCTAssertEqual(Validator.shown(.badSecretKey, kind: .secretKey, wordCount: 0, settled: false), .empty)
        XCTAssertEqual(Validator.shown(.badSecretKey, kind: .secretKey, wordCount: 0, settled: true), .badSecretKey)
    }

    // MARK: - Watch an address

    func testWatchFollowsAnAccountAddress() throws {
        let address = randomAccount()
        let id = try XCTUnwrap(StellarAccountID(address))
        XCTAssertEqual(StellarWatchCheck.check(address, final: false), .valid(id))
        XCTAssertEqual(StellarWatchCheck.check(" " + address.lowercased() + "\n", final: true), .valid(id))
    }

    func testWatchCatchesASecretKey() {
        let key = randomSecretKey()
        XCTAssertEqual(StellarWatchCheck.check(key, final: false), .secretKey)
        XCTAssertEqual(StellarWatchCheck.check(key, final: true), .secretKey)
        XCTAssertEqual(StellarWatchCheck.check(key.lowercased(), final: false, typedByHand: true), .secretKey)
    }

    func testWatchCallsAContractOrAShortPasteInvalidAndWaitsOnFewer() {
        // A contract or a muxed address isn't an account to watch. Valid, its characters never count as a key.
        XCTAssertEqual(StellarWatchCheck.check(StrKey.encode(.contract, randomBytes(32)), final: false), .invalid)
        XCTAssertEqual(StellarWatchCheck.check(StrKey.encode(.muxed, randomBytes(40)), final: true), .invalid)
        // Short of an address: no error while typing, one after a paste.
        let partial = String(randomAccount().prefix(12))
        XCTAssertEqual(StellarWatchCheck.check(partial, final: false, typedByHand: true), .typing)
        XCTAssertEqual(StellarWatchCheck.check(partial, final: false), .typing)
        XCTAssertEqual(StellarWatchCheck.check(partial, final: true), .invalid)
        // 56 characters or more with no long run of key characters (commas and exclamation marks end runs): an error.
        let note = String(repeating: "Not, an address! ", count: 4)
        XCTAssertGreaterThanOrEqual(note.count, StellarWatchCheck.addressLength)
        XCTAssertEqual(StellarWatchCheck.check(note, final: false, typedByHand: true), .invalid)
        XCTAssertEqual(StellarWatchCheck.check("", final: true), .empty)
        XCTAssertEqual(StellarWatchCheck.check("  \n", final: false), .empty)
    }

    /// The other side of reading any long run as a key: an address cut short to 53 to 55 characters and pasted, an
    /// address mistyped at its full length, and an address typed after a label with no stop between them are wiped with
    /// the key warning rather than called invalid. Each could be a key: one cut short, one whose S was mistyped, one
    /// glued to a word. A colon after a label ("Address: G…") ends the run, and a complete address never counts.
    func testWatchWipesWhateverCouldBeAKey() throws {
        let address = randomAccount()
        for length in 53...55 {
            let cut = String(address.prefix(length))
            XCTAssertEqual(StellarWatchCheck.check(cut, final: true), .secretKey, "pasted, \(length) characters")
            XCTAssertEqual(StellarWatchCheck.check(cut, final: false), .secretKey, "pasted into the field, \(length) characters")
            XCTAssertEqual(StellarWatchCheck.check(cut, final: false, typedByHand: true), .typing, "typed, \(length) characters")
        }
        XCTAssertEqual(StellarWatchCheck.check(mangled(address), final: false, typedByHand: true), .secretKey, "mistyped")
        let labelled = "My " + address
        let wipedAt = (1...labelled.count).first {
            StellarWatchInput.apply(String(labelled.prefix($0)), pasted: false, typedByHand: true).warn
        }
        XCTAssertEqual(wipedAt, "My ".count + StellarWatchCheck.secretKeyCore - "MY".count, "the label's letters join the run")
        for typedByHand in [true, false] {
            XCTAssertFalse(StellarWatchCheck.holdsSecretKey(labelled, typedByHand: typedByHand), "complete")
            XCTAssertFalse(StellarWatchCheck.holdsSecretKey("Address: " + address, typedByHand: typedByHand))
        }
    }

    func testWatchCatchesASecretKeyInsideOtherText() {
        let key = randomSecretKey()
        // A note pasted whole, a key split across lines or into groups, in either case: never kept in the field.
        XCTAssertEqual(StellarWatchCheck.check("Secret key: " + key, final: true), .secretKey)
        XCTAssertEqual(StellarWatchCheck.check(key + " (keep this safe)", final: false), .secretKey)
        let half = key.index(key.startIndex, offsetBy: StellarWatchCheck.addressLength / 2)
        XCTAssertEqual(StellarWatchCheck.check(String(key[..<half]) + "\n" + String(key[half...]).lowercased(), final: true), .secretKey)
        XCTAssertEqual(StellarWatchCheck.check(StellarFormLayout.grouped(key), final: true), .secretKey)
        // An address, alone or next to other text, is no key.
        let address = randomAccount()
        XCTAssertFalse(StellarWatchCheck.holdsSecretKey(address))
        XCTAssertFalse(StellarWatchCheck.holdsSecretKey("Send to " + address + " today"))
        // A key whose checksum fails, or cut short, still holds the whole seed: it is caught all the same.
        XCTAssertTrue(StellarWatchCheck.holdsSecretKey("Key: " + mangled(key)))
        XCTAssertTrue(StellarWatchCheck.holdsSecretKey(String(key.dropLast())))
        XCTAssertEqual(StellarWatchCheck.check("Key: " + mangled(key), final: true), .secretKey)
    }

    func testWatchCatchesAKeyCutShortOrBrokenWithoutItsChecksum() {
        let key = randomSecretKey()
        let core = StellarWatchCheck.secretKeyCore
        XCTAssertEqual(core, 53, "the version byte and the 32-byte seed end inside the 53rd character")
        let cutShort = [String(key.dropLast()), String(key.prefix(54)), String(key.prefix(core))]
        XCTAssertEqual(cutShort.map(\.count), [55, 54, 53])
        for text in cutShort + [mangled(key)] {
            XCTAssertEqual(StellarWatchCheck.check(text, final: false), .secretKey, "\(text.count) characters")
            XCTAssertEqual(StellarWatchCheck.check(text.lowercased(), final: true), .secretKey, "\(text.count), lower case")
            // Split by blanks or across lines, in groups of four, or under a label: caught the same.
            let half = text.index(text.startIndex, offsetBy: text.count / 2)
            for split in [String(text[..<half]) + "\n" + String(text[half...]),
                          String(text[..<half]) + " \n\t " + String(text[half...]).lowercased(),
                          StellarFormLayout.grouped(text),
                          "Secret key:\n" + StellarFormLayout.grouped(text) + "\nKeep this safe."] {
                XCTAssertTrue(StellarWatchCheck.holdsSecretKey(split), split)
                XCTAssertEqual(StellarWatchCheck.check(split, final: true), .secretKey, split)
            }
        }
        // Any of the last three characters wrong: only the checksum is broken.
        for offset in 1...3 {
            var characters = Array(key)
            let index = characters.count - offset
            characters[index] = characters[index] == "A" ? "B" : "A"
            XCTAssertEqual(StellarWatchCheck.check(String(characters), final: false), .secretKey, "character \(index + 1)")
        }
        // Glued with no blank to a half-typed or mistyped address, or to a label: longer than any address, so caught.
        for text in ["GABC" + String(key.dropLast()), mangled(randomAccount()) + mangled(key), "key" + String(key.prefix(core))] {
            XCTAssertTrue(StellarWatchCheck.holdsSecretKey(text), text)
            XCTAssertEqual(StellarWatchCheck.check(text, final: false), .secretKey, text)
        }
        let glued = StellarWatchInput.apply("GABC" + mangled(key), pasted: false)
        XCTAssertTrue(glued.warn)
        XCTAssertEqual(glued.kept, "")
    }

    /// A key copied without its first character, or with its S written as 5: a run of key characters that starts with
    /// no address's first two, so it counts wherever it starts, typed, pasted or through the Paste button.
    func testWatchCatchesAKeyWithoutItsSOrWithItWrittenAsFive() {
        for _ in 0..<16 {
            let key = randomSecretKey()
            let withoutS = String(key.dropFirst())
            XCTAssertEqual(withoutS.count, 55)
            assertWatchWipes(withoutS, "without its S")
            assertWatchWipes(withoutS.lowercased(), "without its S, lower case")
            assertWatchWipes(StellarFormLayout.grouped(withoutS), "without its S, in groups of four")
            assertWatchWipes("Secret key: " + withoutS + " (keep this safe)", "without its S, in a note")
            assertWatchWipes(String(withoutS.prefix(StellarWatchCheck.secretKeyCore)), "without its S, 53 characters")
            assertWatchWipes("5" + withoutS, "its S written as 5")
            assertWatchWipes("5" + String(withoutS.dropLast(3)), "its S written as 5, without the checksum")
        }
    }

    /// A key with one character mistyped as 0, 1, 8 or 9 (O, I, B and g misread), which no key or address holds: still
    /// one run of key characters.
    func testWatchCatchesAKeyWithADigitTypo() {
        let key = randomSecretKey()
        for digit in ["0", "1", "8", "9"] {
            for index in [1, 2, 9, 27, 52, 55] {
                var characters = Array(key)
                characters[index] = Character(digit)
                let typo = String(characters)
                assertWatchWipes(typo, "\(digit) for character \(index + 1)")
                assertWatchWipes(StellarFormLayout.grouped(typo), "\(digit) for character \(index + 1), in groups of four")
                assertWatchWipes(String(typo.dropLast(2)), "\(digit) for character \(index + 1), cut short")
            }
        }
    }

    /// A key with invisible format characters in it, as web pages and PDFs put them in: they are left out, so the key
    /// is one run. Read by Unicode scalar, so even a joiner, which joins the character before it, is caught.
    func testWatchCatchesAKeyBrokenByInvisibleCharacters() {
        let key = randomSecretKey()
        let half = key.index(key.startIndex, offsetBy: key.count / 2)
        let marks = [("\u{00AD}", "soft hyphen"), ("\u{200B}", "zero-width space"), ("\u{2060}", "word joiner"),
                     ("\u{200C}", "zero-width non-joiner"), ("\u{200D}", "zero-width joiner"), ("\u{FEFF}", "byte order mark"),
                     ("\u{200E}", "left-to-right mark")]
        for (mark, name) in marks {
            XCTAssertEqual(mark.unicodeScalars.first?.properties.generalCategory, .format, name)
            assertWatchWipes(key.map(String.init).joined(separator: mark), "a \(name) after every character")
            assertWatchWipes(String(key[..<half]) + mark + String(key[half...]), "a \(name) in the middle")
            assertWatchWipes(groups(key, of: 8, separator: mark), "a \(name) every 8 characters")
            assertWatchWipes(groups(String(key.dropLast(3)), separator: mark + " "), "a \(name) and a space, cut short")
        }
    }

    /// A key in groups joined by hyphens, stops or underscores, which no address holds: they neither count nor end the
    /// run, like blanks. So do the typographic hyphens and dashes word processors and PDFs write, the minus sign and the
    /// middle dot.
    func testWatchCatchesAHyphenatedKey() {
        let key = randomSecretKey()
        for separator in ["-", ".", "_", " - ", "-\n", ". ", "\u{2010}", "\u{2011}", "\u{2013}", " \u{2013} ", "\u{2014}",
                          "\u{2212}", "\u{00B7}", "\u{2010}\n", "\u{FF0D}"] {
            let name = separator.debugDescription
            assertWatchWipes(groups(key, separator: separator), "in groups joined by \(name)")
            assertWatchWipes(groups(key, separator: separator).lowercased(), "in groups joined by \(name), lower case")
            assertWatchWipes(groups(String(key.dropFirst()), of: 5, separator: separator), "without its S, joined by \(name)")
            assertWatchWipes(groups(String(key.dropLast(3)), separator: separator), "without the checksum, joined by \(name)")
        }
    }

    /// A key in groups joined by the hyphenation point (U+2027), which no address holds: it neither counts nor ends the
    /// run, so the key is wiped as if the groups were joined by nothing.
    func testWatchCatchesAKeyGroupedByHyphenationPoints() {
        let key = randomSecretKey()
        for separator in ["\u{2027}", " \u{2027} ", "\u{2027}\n"] {
            let name = separator.debugDescription
            assertWatchWipes(groups(key, separator: separator), "in groups joined by \(name)")
            assertWatchWipes(groups(String(key.dropFirst()), of: 5, separator: separator), "without its S, joined by \(name)")
            assertWatchWipes(groups(String(key.dropLast(3)), separator: separator), "without the checksum, joined by \(name)")
        }
    }

    /// The new rule leaves every valid address alone when it arrives whole: pasted alone, in groups (blanks, hyphens,
    /// stops), with an invisible character in it, in a note, after a label. An account address typed one character at a
    /// time, alone or after a label with a colon, is never wiped either. A contract or muxed address typed by hand is
    /// wiped at 53 characters (Watch follows neither, and it can't be told from a key without its S).
    func testWatchNeverWipesAValidAddressHoweverItArrives() {
        for version in [StrKey.Version.accountID, .contract, .muxed] {
            var addresses = (0..<12).map { _ in StrKey.encode(version, randomBytes(version == .muxed ? 40 : 32)) }
            addresses.append(addressWithAnEarlyS(version))
            for address in addresses {
                let half = address.index(address.startIndex, offsetBy: address.count / 2)
                for text in [address, StellarFormLayout.grouped(address), groups(address, separator: "-"),
                             groups(address, separator: "."), String(address[..<half]) + "\u{200B}" + String(address[half...]),
                             "Send to " + address + " today", "Address: " + address, "My " + address] {
                    for typedByHand in [true, false] {
                        XCTAssertFalse(StellarWatchCheck.holdsSecretKey(text, typedByHand: typedByHand), "\(text), \(typedByHand)")
                    }
                    XCTAssertFalse(StellarWatchInput.apply(text, pasted: true).warn, text)
                    XCTAssertFalse(StellarWatchInput.apply(text, pasted: false).warn, text)
                }
                for label in ["", "Address: ", "Watch:"] {
                    let text = label + address
                    let wipedAt = (1...text.count).first {
                        StellarWatchInput.apply(String(text.prefix($0)), pasted: false, typedByHand: true).warn
                    }
                    if version == .accountID {
                        XCTAssertNil(wipedAt, "\(text) typed one character at a time")
                    } else {
                        XCTAssertEqual(wipedAt, label.count + StellarWatchCheck.secretKeyCore, "\(text) typed")
                    }
                }
            }
        }
    }

    /// What an edit put in, from the start and end the text before and after share: one character is typing. A paste
    /// over a selection puts in what it adds beyond them, though the text's length hardly changes.
    func testAnEditIsTypingOnlyWhenItPutsInOneCharacter() {
        let address = randomAccount()
        let key = randomSecretKey()
        XCTAssertEqual(StellarWatchInput.inserted(from: "", to: "G"), 1)
        XCTAssertEqual(StellarWatchInput.inserted(from: "GA", to: "GAB"), 1, "typed at the end")
        XCTAssertEqual(StellarWatchInput.inserted(from: "GAB", to: "GXAB"), 1, "typed inside")
        XCTAssertEqual(StellarWatchInput.inserted(from: "GABC", to: "GAC"), 0, "deleted")
        XCTAssertEqual(StellarWatchInput.inserted(from: "GABC", to: ""), 0, "emptied")
        XCTAssertEqual(StellarWatchInput.inserted(from: "GABC", to: "GAXC"), 1, "a selected character typed over")
        XCTAssertEqual(StellarWatchInput.inserted(from: "GAAB", to: "GAAAB"), 1, "a repeated letter typed")
        XCTAssertEqual(StellarWatchInput.inserted(from: "", to: address), 56, "pasted into an empty field")
        // All of an address selected, then "G" and 54 of a key's characters pasted over it: one character shorter.
        let overAddress = "G" + String(key.prefix(54))
        XCTAssertEqual(overAddress.count, address.count - 1)
        XCTAssertGreaterThan(StellarWatchInput.inserted(from: address, to: overAddress), 1)
        // 69 characters selected, then "MYKEY" and 55 of a key's characters pasted over them: nine shorter.
        let muxed = StrKey.encode(.muxed, randomBytes(40))
        XCTAssertEqual(muxed.count, 69)
        XCTAssertGreaterThan(StellarWatchInput.inserted(from: muxed, to: "MYKEY" + String(key.prefix(55))), 1)
        // Pasted over itself with one character changed, an edit is no more than typing that character.
        XCTAssertEqual(StellarWatchInput.inserted(from: address, to: mangled(address)), 1)
    }

    /// Typing by hand starts again from what a hand could have typed from an empty field: nothing, one character, or
    /// exactly one valid account address. Anything else that arrived in a paste stays pasted.
    func testTypingByHandStartsAgainFromWhatAHandCouldType() {
        let address = randomAccount()
        let muxed = StrKey.encode(.muxed, randomBytes(40))
        for text in ["", " \n", "G", " g ", "\u{200B}G\u{00AD}", address, address.lowercased(), StellarFormLayout.grouped(address),
                     " " + address + "\n", String(address.prefix(28)) + "\u{200B}" + String(address.dropFirst(28))] {
            XCTAssertTrue(StellarWatchInput.typesFromScratch(text), text)
        }
        for text in ["GA", String(address.dropLast()), mangled(address), "Send to " + address, address + "X", muxed,
                     StrKey.encode(.contract, randomBytes(32)), address + ":"] {
            XCTAssertFalse(StellarWatchInput.typesFromScratch(text), text)
        }
    }

    /// An address pasted with a hidden character, a hyphen or a line break in it is read as the address: it follows, the
    /// Paste button keeps it without them, and it can be corrected by hand. Typed across two lines, it shows no error
    /// before its 56th character.
    func testWatchReadsAnAddressWithoutTheCharactersNoAddressHolds() throws {
        let address = randomAccount()
        let id = try XCTUnwrap(StellarAccountID(address))
        let half = address.index(address.startIndex, offsetBy: 28)
        for mark in ["\u{00AD}", "\u{200B}", "-", "\u{2011}", ".", " ", "\n"] {
            let text = String(address[..<half]) + mark + String(address[half...])
            XCTAssertEqual(StellarWatchCheck.check(text, final: true), .valid(id), mark.debugDescription)
            XCTAssertEqual(StellarWatchInput.apply(text, pasted: true).kept, address, mark.debugDescription)
            XCTAssertTrue(StellarWatchInput.typesFromScratch(text), mark.debugDescription)
            XCTAssertFalse(throughTheField([.paste(text), .backspace]).wiped, "\(mark.debugDescription), one backspace")
        }
        let twoLines = typing(address[..<half]) + [.type("\n")] + typing(address[half...].dropLast())
        XCTAssertEqual(StellarWatchCheck.check(throughTheField(twoLines).text, final: false, typedByHand: true), .typing,
                       "55 characters on two lines")
        let whole = throughTheField(twoLines + typing(address.suffix(1))).text
        XCTAssertEqual(whole, String(address[..<half]) + " " + String(address[half...]))
        XCTAssertEqual(StellarWatchCheck.check(whole, final: false, typedByHand: true), .valid(id))
    }

    /// One edit of Watch's field, as UIKit makes it, applied to what the field holds at that moment.
    private enum FieldEdit {
        /// A key pressed: the character added at the end (Return adds "\n").
        case type(Character)
        /// Text pasted, dictated or dropped at the end.
        case paste(String)
        /// All of the field selected, then this pasted or typed over it.
        case replaceAll(String)
        /// The delete key.
        case backspace
        /// The character at this position deleted.
        case removeAt(Int)
    }

    /// `text` typed one character at a time.
    private func typing<S: StringProtocol>(_ text: S) -> [FieldEdit] { text.map { .type($0) } }

    /// The delete key pressed `count` times.
    private func backspaces(_ count: Int) -> [FieldEdit] { Array(repeating: .backspace, count: count) }

    /// `edits` sent through Watch's field as the view sends them, each applied to what the field kept after the one
    /// before: the binding (what the edit put in, typed by hand or not), the check, and the update after it (a wipe, or a
    /// line break made a space). Returns the text left and whether a wipe happened, stopping at the first.
    private func throughTheField(_ edits: [FieldEdit]) -> (text: String, wiped: Bool) {
        var text = ""
        var typedByHand = true
        for edit in edits {
            var new = text
            switch edit {
            case .type(let character): new.append(character)
            case .paste(let pasted): new += pasted
            case .replaceAll(let replacement): new = replacement
            case .backspace: if !new.isEmpty { new.removeLast() }
            case .removeAt(let offset): new.remove(at: new.index(new.startIndex, offsetBy: offset))
            }
            guard new != text else { continue }
            if StellarWatchInput.inserted(from: text, to: new) > 1 { typedByHand = false }
            text = new
            if StellarWatchInput.typesFromScratch(text) { typedByHand = true }
            let outcome = StellarWatchInput.apply(text, pasted: false, typedByHand: typedByHand)
            if outcome.warn { return ("", true) }
            if outcome.kept != text {
                text = outcome.kept
                if StellarWatchInput.typesFromScratch(text) { typedByHand = true }
            }
        }
        return (text, false)
    }

    /// A pasted address can be corrected by hand from its third character on: one backspace, holding delete, a few
    /// characters deleted and typed again, or one deleted in the middle never wipe it. Pasted text selected and typed over
    /// starts fresh. Pasted text that is no address stays pasted: "GA" pasted, then a key typed after it, is wiped once
    /// the run holds 53 characters. What is left of a pasted address after deleting back to "G" and A to D is typed by
    /// hand again, like a typed "GA": a key typed after it is spared until 56, the accepted miss.
    func testAPastedAddressCanBeCorrectedByHand() {
        let address = addressWithAnEarlyS(.accountID)
        for pasted in [address, randomAccount(), randomAccount()] {
            XCTAssertFalse(throughTheField([.paste(pasted)] + backspaces(pasted.count)).wiped, "deleted one at a time")
            XCTAssertEqual(throughTheField([.paste(pasted)] + backspaces(3) + typing(pasted.suffix(3))).text, pasted,
                           "three deleted and typed again")
            XCTAssertFalse(throughTheField([.paste(pasted), .removeAt(20)]).wiped, "a character deleted in the middle")
            XCTAssertEqual(throughTheField([.paste(pasted), .removeAt(20), .backspace]).text.count, 54, "and then the last")
        }
        XCTAssertEqual(throughTheField([.paste("not an address"), .replaceAll("G")] + typing(address.dropFirst())).text, address,
                       "pasted text selected and typed over")
        let key = randomSecretKey()
        let core = StellarWatchCheck.secretKeyCore
        XCTAssertTrue(throughTheField([.paste("GA")] + typing(key.prefix(core - 2))).wiped, "53 characters after a paste")
        XCTAssertEqual(throughTheField([.paste("GA")] + typing(key.prefix(core - 3))).text.count, core - 1, "52: kept")
        let remnant = [FieldEdit.paste(address)] + backspaces(address.count - 2)
        XCTAssertEqual(throughTheField(remnant).text, "GA")
        XCTAssertEqual(throughTheField(remnant + typing(key.prefix(53))).text.count, 55, "the accepted miss: kept")
        XCTAssertTrue(throughTheField(remnant + typing(key.prefix(54))).wiped, "56 characters: wiped")
    }

    /// Words typed one to a line (Return in the wrapping field at the largest text sizes) stay apart: the line break
    /// becomes a space, so twelve phrase words, or their first four letters, are wiped at the twelfth.
    func testWordsTypedOneToALineAreReadAsWords() throws {
        let words = Validator.words(try XCTUnwrap(Mnemonic.phrase(entropy: randomBytes(16))))
        for (forms, what) in [(words.map { String($0.prefix(4)).uppercased() }, "first four letters"),
                              (shortWords(12).map { $0.uppercased() }, "short words")] {
            XCTAssertLessThan(forms.joined().count, StellarWatchCheck.secretKeyCore, what)
            XCTAssertEqual(throughTheField(typing(forms[0]) + [.type("\n")]).text, forms[0] + " ", "\(what): Return is a space")
            let lines = forms.map { typing($0) + [.type("\n")] }
            XCTAssertTrue(throughTheField(lines.flatMap { $0 }).wiped, what)
            XCTAssertFalse(throughTheField(lines.prefix(11).flatMap { $0 }).wiped, "\(what): eleven")
        }
    }

    func testWatchNeverTakesAValidAddressForAKey() throws {
        // An address that holds "S" near its start: typed by hand, one character at a time, it is never wiped.
        var payload = randomBytes(32)
        payload[0] = 0x24
        let address = StrKey.encode(.accountID, payload)
        XCTAssertTrue(address.hasPrefix("GAS"), address)
        var others = (0..<64).map { _ in randomAccount() }
        others.append(address)
        for account in others {
            let id = try XCTUnwrap(StellarAccountID(account))
            XCTAssertFalse(StellarWatchCheck.holdsSecretKey(account), account)
            XCTAssertFalse(StellarWatchCheck.holdsRecoveryPhrase(account), account)
            XCTAssertEqual(StellarWatchCheck.check(account, final: true), .valid(id))
            XCTAssertEqual(StellarWatchCheck.check(StellarFormLayout.grouped(account), final: true), .valid(id))
            for length in 1...account.count {
                XCTAssertNotEqual(StellarWatchCheck.check(String(account.prefix(length)), final: false, typedByHand: true),
                                  .secretKey, "\(account) typed to \(length)")
            }
        }
        // Next to words that start with S, in a note pasted whole.
        XCTAssertFalse(StellarWatchCheck.holdsSecretKey("Send to " + address + " soon"))
        XCTAssertFalse(StellarWatchCheck.holdsSecretKey("Save " + StellarFormLayout.grouped(address)))
    }

    func testWatchCatchesAKeyAfterAnAddressStart() {
        let key = randomSecretKey()
        // "G", "C" or "M" typed, then a key: GS… starts no account address (its second character is A to D), and C… and
        // M… are never spared, so the run counts, typed or pasted, as soon as it holds 53 characters.
        for first in ["G", "C", "M"] {
            for text in [first + String(key.dropLast()), first + mangled(key), first + String(key.prefix(53)),
                         first + String(key.dropLast(2))] {
                for typedByHand in [true, false] {
                    XCTAssertEqual(StellarWatchCheck.check(text, final: false, typedByHand: typedByHand), .secretKey,
                                   "\(first)…, \(text.count) characters, typed by hand: \(typedByHand)")
                }
                XCTAssertTrue(StellarWatchInput.apply(text, pasted: true).warn, "\(first)…, \(text.count) characters, pasted")
            }
            let glued = first + key
            let wipedAt = (1...glued.count).first {
                StellarWatchInput.apply(String(glued.prefix($0)), pasted: false, typedByHand: true).warn
            }
            XCTAssertEqual(wipedAt, StellarWatchCheck.secretKeyCore, "\(first)…, typed one character at a time")
        }
        // "GA", then a key: the run starts like an account address. Typed by hand, it is kept while it is shorter than one
        // (it may be an address with an S inside) and wiped at 56; pasted, it counts at once. This is the one key that
        // stays: typed by hand after a typed "G", and stopped short of 56 characters.
        let text = "GA" + String(key.prefix(53))
        XCTAssertEqual(text.count, 55)
        XCTAssertEqual(StellarWatchCheck.check(text, final: false, typedByHand: true), .typing, "typed")
        XCTAssertEqual(StellarWatchCheck.check(text, final: false), .secretKey, "pasted into the field")
        XCTAssertEqual(StellarWatchCheck.check(text, final: true, typedByHand: true), .secretKey, "a paste is never typing")
        XCTAssertTrue(StellarWatchInput.apply(text, pasted: true, typedByHand: true).warn, "the Paste button")
        var typed = "GA" + mangled(key)
        if StrKey.isValid(.accountID, String(typed.prefix(56))) { typed = mangled(String(typed.prefix(56))) }
        let wipedAt = (1...typed.count).first {
            StellarWatchInput.apply(String(typed.prefix($0)), pasted: false, typedByHand: true).warn
        }
        XCTAssertEqual(wipedAt, StellarWatchCheck.addressLength, "typed one character at a time")
        // "CB" or "MC", then a key: no contract or muxed address is spared, so typed by hand it goes at 53.
        for start in ["CB", "MC"] {
            let wipedAt = (1...(start + key).count).first {
                StellarWatchInput.apply(String((start + key).prefix($0)), pasted: false, typedByHand: true).warn
            }
            XCTAssertEqual(wipedAt, StellarWatchCheck.secretKeyCore, "\(start)…, typed one character at a time")
        }
    }

    /// The cases of the account-only exception: a key typed by hand without its S whose second
    /// character is C (it starts like a contract), "M" and a key, and "Main " and a key are wiped; an account address
    /// typed by hand is kept until it is complete, and then follows.
    func testWatchSparesOnlyAnAccountAddressBeingTyped() throws {
        for _ in 0..<8 {
            // A key whose second character is C and third A to D: without its S, it starts the way a contract does.
            var seed = randomBytes(32)
            seed[0] = 0x80 | (seed[0] & 0x07)
            let key = StrKey.encode(.seed, seed)
            let withoutS = String(key.dropFirst())
            XCTAssertTrue(withoutS.hasPrefix("C"), "second character C")
            XCTAssertTrue("ABCD".contains(withoutS.dropFirst().first ?? "S"), "third character A to D")
            for (text, what) in [(withoutS, "without its S"), ("M" + key, "M and a key"), ("M" + withoutS, "its S written as M"),
                                 ("Main " + key, "Main and a key"), ("Main " + String(key.prefix(55)), "Main and a key cut short")] {
                let wipedAt = (1...text.count).first {
                    StellarWatchInput.apply(String(text.prefix($0)), pasted: false, typedByHand: true).warn
                }
                XCTAssertNotNil(wipedAt, "\(what), typed one character at a time")
                XCTAssertTrue(throughTheField(typing(text)).wiped, "\(what), typed through the field")
                XCTAssertTrue(StellarWatchInput.apply(text, pasted: true).warn, "\(what), the Paste button")
            }
        }
        for address in [addressWithAnEarlyS(.accountID), randomAccount()] {
            for length in 1..<address.count {
                XCTAssertEqual(StellarWatchCheck.check(String(address.prefix(length)), final: false, typedByHand: true), .typing,
                               "typed to \(length)")
            }
            XCTAssertEqual(throughTheField(typing(address)).text, address, "typed through the field: kept")
            XCTAssertEqual(StellarWatchCheck.check(address, final: false, typedByHand: true), .valid(try XCTUnwrap(StellarAccountID(address))))
        }
    }

    /// The typed-by-hand exception spares a run only when its second character is A to D, as an account address's always
    /// is. "G" followed by any other ASCII letter or digit (A to D in either case aside) and a key without its S is wiped at
    /// 53 characters, typed one at a time: "G5" (the key's S written as 5), and "GE", "G2" and "GZ" (a letter or digit no
    /// address has there).
    func testWatchSparesARunTypedByHandOnlyWhenItsSecondCharacterIsAToD() {
        for _ in 0..<8 {
            let withoutS = String(randomSecretKey().dropFirst())
            XCTAssertTrue("ABCD".contains(withoutS.first ?? "S"), "a key's second character is A to D")
            for start in ["G5", "GE", "G2", "GZ"] {
                let text = start + withoutS
                let wipedAt = (1...text.count).first {
                    StellarWatchInput.apply(String(text.prefix($0)), pasted: false, typedByHand: true).warn
                }
                XCTAssertEqual(wipedAt, StellarWatchCheck.secretKeyCore, "\(start) and a key without its S, typed by hand")
                XCTAssertTrue(throughTheField(typing(text.prefix(StellarWatchCheck.secretKeyCore))).wiped,
                              "\(start) and a key without its S, typed through the field to 53")
            }
        }
    }

    func testWatchNeverWipesAnAddressWithAnSNearItsStart() throws {
        // An account, a contract and a muxed address whose third and fourth characters are S, pasted whole, alone, in
        // groups of four or in a note: none is ever taken for a key. The account typed by hand one character at a time
        // is kept at every length; a contract or muxed address typed by hand goes at 53 (Watch follows neither).
        for version in [StrKey.Version.accountID, .contract, .muxed] {
            let address = addressWithAnEarlyS(version)
            XCTAssertTrue(address.dropFirst().hasPrefix("ASS"), address)
            let fullLength = version == .muxed ? StellarWatchCheck.muxedLength : StellarWatchCheck.addressLength
            XCTAssertEqual(address.count, fullLength)
            for length in 1...address.count {
                let typed = String(address.prefix(length))
                let wiped = version != .accountID && length >= StellarWatchCheck.secretKeyCore && length < fullLength
                XCTAssertEqual(StellarWatchCheck.holdsSecretKey(typed, typedByHand: true), wiped, "\(address) typed to \(length)")
                let outcome = StellarWatchInput.apply(typed, pasted: false, typedByHand: true)
                XCTAssertEqual(outcome.warn, wiped, "\(address) typed to \(length)")
                XCTAssertEqual(outcome.kept, wiped ? "" : typed, "\(address) typed to \(length)")
            }
            for text in [address, StellarFormLayout.grouped(address), "Send to " + address + " soon"] {
                XCTAssertFalse(StellarWatchCheck.holdsSecretKey(text), text)
                XCTAssertNotEqual(StellarWatchCheck.check(text, final: true), .secretKey, text)
                XCTAssertFalse(StellarWatchInput.apply(text, pasted: true).warn, text)
            }
        }
        // The account still follows.
        let account = addressWithAnEarlyS(.accountID)
        let id = try XCTUnwrap(StellarAccountID(account))
        XCTAssertEqual(StellarWatchCheck.check(account, final: true), .valid(id))
    }

    func testWatchCatchesARecoveryPhrase() throws {
        let zero = try zeroPhrase()
        let random = try XCTUnwrap(Mnemonic.phrase(entropy: randomBytes(32)))
        for phrase in [zero, random] {
            let words = Validator.words(phrase)
            XCTAssertTrue(StellarWatchCheck.holdsRecoveryPhrase(phrase))
            XCTAssertEqual(StellarWatchCheck.check(phrase, final: false), .secretKey)
            // Watch's field capitalises what is typed, and a note may number the words, one to a line.
            XCTAssertEqual(StellarWatchCheck.check(phrase.uppercased(), final: false), .secretKey)
            let numbered = words.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
            XCTAssertEqual(StellarWatchCheck.check(numbered, final: true), .secretKey)
            // Eleven words in a row are no phrase yet, nor are two runs of six with another word between them.
            XCTAssertFalse(StellarWatchCheck.holdsRecoveryPhrase(words.prefix(11).joined(separator: " ")))
            let broken = words.prefix(6).joined(separator: " ") + " " + (try notAPhraseWord()) + " "
                + words.dropFirst(6).prefix(6).joined(separator: " ")
            XCTAssertFalse(StellarWatchCheck.holdsRecoveryPhrase(broken))
        }
        // Eleven short words: no phrase, and too few letters to be a key. The field keeps them.
        let eleven = shortWords(11).joined(separator: " ")
        XCTAssertLessThan(eleven.filter(\.isLetter).count, StellarWatchCheck.secretKeyCore)
        XCTAssertEqual(StellarWatchCheck.check(eleven, final: true), .invalid)
    }

    /// A recovery phrase kept as each word's first four letters, as on a metal backup, counts as the phrase: every
    /// English word's first four letters are its own. A word misspelt after its fourth letter counts by them too, and a
    /// soft hyphen inside a word (a PDF's line break) is left out first.
    func testWatchCatchesARecoveryPhraseKeptAsFourLetters() throws {
        XCTAssertEqual(StellarWatchCheck.wordPrefixes.count, Mnemonic.words.filter { $0.count >= 4 }.count,
                       "no two words share their first four letters")
        let words = Validator.words(try XCTUnwrap(Mnemonic.phrase(entropy: randomBytes(16))))
        let four = words.map { String($0.prefix(4)) }
        XCTAssertLessThan(four.joined().count, StellarWatchCheck.secretKeyCore, "too few letters for the key rule")
        for text in [four.joined(separator: " "), four.joined(separator: " ").uppercased(),
                     four.enumerated().map { "\($0.offset + 1) \($0.element.uppercased())" }.joined(separator: "\n"),
                     words.map { $0.count > 4 ? $0 + "x" : $0 }.joined(separator: " "),
                     words.map { $0.count > 3 ? String($0.prefix(2)) + "\u{00AD}" + String($0.dropFirst(2)) : $0 }.joined(separator: " ")] {
            XCTAssertTrue(StellarWatchCheck.holdsRecoveryPhrase(text))
            XCTAssertEqual(StellarWatchCheck.check(text, final: true), .secretKey)
            XCTAssertTrue(StellarWatchInput.apply(text, pasted: false, typedByHand: true).warn)
        }
        XCTAssertFalse(StellarWatchCheck.holdsRecoveryPhrase(four.prefix(11).joined(separator: " ")), "eleven")
    }

    // MARK: - Watch's field

    func testWatchsFieldWipesAKeyTypedPastedSplitOrGrouped() {
        let key = randomSecretKey()
        // Typed one character at a time: kept until it holds the seed, then wiped with the warning.
        let wipedAt = (1...key.count).first {
            StellarWatchInput.apply(String(key.prefix($0)), pasted: false, typedByHand: true).warn
        }
        XCTAssertEqual(wipedAt, StellarWatchCheck.secretKeyCore)
        let typed = String(key.prefix(StellarWatchCheck.secretKeyCore - 1))
        XCTAssertEqual(StellarWatchInput.apply(typed, pasted: false, typedByHand: true).kept, typed)
        // Pasted with the Paste button or into the field, whole, cut short or broken, split, grouped or labelled.
        let half = key.index(key.startIndex, offsetBy: key.count / 2)
        for text in [key, String(key.dropLast()), mangled(key), key.lowercased(),
                     String(key[..<half]) + "\n" + String(key[half...]), StellarFormLayout.grouped(mangled(key)),
                     "Secret key: " + key + " (keep this safe)"] {
            for pasted in [true, false] {
                let outcome = StellarWatchInput.apply(text, pasted: pasted)
                XCTAssertTrue(outcome.warn, "\(text), pasted: \(pasted)")
                XCTAssertEqual(outcome.kept, "", "\(text), pasted: \(pasted)")
            }
        }
    }

    func testWatchsFieldWipesAPhraseTypedPastedOrSplit() throws {
        // Twelve short words, upper-cased as Watch's field types them: too few letters for the key rule, so the phrase
        // rule wipes them, at the twelfth.
        let words = shortWords(12).map { $0.uppercased() }
        XCTAssertEqual(words.count, 12)
        XCTAssertLessThan(words.joined().count, StellarWatchCheck.secretKeyCore)
        for count in 1...words.count {
            let text = words.prefix(count).joined(separator: " ") + (count < words.count ? " " : "")
            let outcome = StellarWatchInput.apply(text, pasted: false, typedByHand: true)
            XCTAssertEqual(outcome.warn, count == words.count, "\(count) words")
            XCTAssertEqual(outcome.kept, count == words.count ? "" : text, "\(count) words")
        }
        // The Paste button's text is judged before its blanks go, so the words never run together first.
        let phrase = words.joined(separator: " ")
        XCTAssertEqual(StellarWatchInput.apply(phrase, pasted: true).warn, true)
        XCTAssertEqual(StellarWatchInput.apply(phrase, pasted: true).kept, "")
        // Split across lines, or one numbered word to a line.
        let split = words.prefix(6).joined(separator: " ") + "\n" + words.dropFirst(6).joined(separator: " ")
        let numbered = words.enumerated().map { "\($0.offset + 1) \($0.element)" }.joined(separator: "\n")
        for text in [split, numbered] {
            for pasted in [true, false] {
                XCTAssertEqual(StellarWatchInput.apply(text, pasted: pasted).warn, true, "\(text), pasted: \(pasted)")
                XCTAssertEqual(StellarWatchInput.apply(text, pasted: pasted).kept, "", "\(text), pasted: \(pasted)")
            }
        }
        // A phrase of longer words goes sooner: once its letters, blanks aside, make a run of 53 key characters.
        let zero = Validator.words(try zeroPhrase()).map { $0.uppercased() }
        let letters = zero.map(\.count).reduce(into: [Int]()) { $0.append(($0.last ?? 0) + $1) }
        let expected = try XCTUnwrap(letters.firstIndex { $0 >= StellarWatchCheck.secretKeyCore }) + 1
        XCTAssertLessThan(expected, zero.count)
        let wipedAt = (1...zero.count).first {
            StellarWatchInput.apply(zero.prefix($0).joined(separator: " ") + " ", pasted: false, typedByHand: true).warn
        }
        XCTAssertEqual(wipedAt, expected)
        // Eleven short words pasted are no phrase: the field keeps them, less their blanks.
        let eleven = words.prefix(11).joined(separator: " ")
        XCTAssertEqual(StellarWatchInput.apply(eleven, pasted: true).warn, false)
        XCTAssertEqual(StellarWatchInput.apply(eleven, pasted: true).kept, words.prefix(11).joined())
    }

    func testWatchsFieldKeepsAnAddress() {
        let address = randomAccount()
        // Typed: kept as it is, at every length.
        for length in 1...address.count {
            let typed = String(address.prefix(length))
            XCTAssertEqual(StellarWatchInput.apply(typed, pasted: false, typedByHand: true).kept, typed)
            XCTAssertFalse(StellarWatchInput.apply(typed, pasted: false, typedByHand: true).warn)
        }
        // Pasted with the Paste button: every blank goes. Into the field: a line break becomes a space (Return), a space
        // stays; the address still follows.
        let half = address.index(address.startIndex, offsetBy: address.count / 2)
        XCTAssertEqual(StellarWatchInput.apply(StellarFormLayout.grouped(address), pasted: true).kept, address)
        XCTAssertEqual(StellarWatchInput.apply(" " + String(address[..<half]) + "\n" + String(address[half...]) + "\n",
                                               pasted: true).kept, address)
        XCTAssertEqual(StellarWatchInput.apply(String(address[..<half]) + "\n" + String(address[half...]), pasted: false).kept,
                       String(address[..<half]) + " " + String(address[half...]))
        XCTAssertEqual(StellarWatchInput.apply(StellarFormLayout.grouped(address), pasted: false).kept,
                       StellarFormLayout.grouped(address))
        XCTAssertFalse(StellarWatchInput.apply(StellarFormLayout.grouped(address), pasted: true).warn)
        XCTAssertEqual(StellarWatchInput.apply("", pasted: false).kept, "")
        XCTAssertFalse(StellarWatchInput.apply("", pasted: false).warn)
    }

    /// The view sends every change of the field, and the Paste button's text before any blank goes, through the reducer,
    /// and wipes with the warning when it says so. What an edit put in, never how much longer the text got, decides
    /// whether it was typing; a paste leaves the field no longer typed by hand until it holds what a hand could have
    /// typed from empty (nothing, one character, or exactly a valid account address).
    func testWatchsFieldRunsThroughTheReducer() throws {
        let view = try Self.source("DyorHQ/Lite/Onboarding/Forms/StellarWatchView.swift")
        let change = try Self.slice(of: view, from: ".onChange(of: typed) {", to: ".onChange(of: status)")
        XCTAssertTrue(change.contains("let outcome = StellarWatchInput.apply(text, pasted: false, typedByHand: typedByHand)"))
        XCTAssertTrue(change.contains("if outcome.warn || status == .secretKey {\n                wipeSecret()"))
        XCTAssertTrue(change.contains("edit(outcome.kept, final: !typedByHand)"))
        let binding = try Self.slice(of: view, from: "private var fieldBinding: Binding<String> {", to: "private func clear()")
        XCTAssertTrue(binding.contains("let pasted = StellarWatchInput.inserted(from: typed, to: new) > 1"))
        XCTAssertTrue(binding.contains("if pasted { typedByHand = false }\n            edit(new, final: pasted)"))
        XCTAssertFalse(binding.contains(".count -"), "never the change in length")
        XCTAssertTrue(binding.contains("if StellarWatchInput.typesFromScratch(text) { typedByHand = true }"))
        XCTAssertTrue(binding.contains("let next = StellarWatchCheck.check(text, final: final, typedByHand: typedByHand)"))
        let paste = try Self.slice(of: view, from: "private func paste(_ pasted: String) {", to: "private func wipeSecret()")
        XCTAssertTrue(paste.contains("let outcome = StellarWatchInput.apply(pasted, pasted: true)"))
        XCTAssertTrue(paste.contains("if outcome.warn {\n            wipeSecret()"))
        XCTAssertTrue(paste.contains("typedByHand = false\n            edit(outcome.kept, final: true)"))
        XCTAssertFalse(paste.contains("isWhitespace"), "the blanks go in the reducer, after the check")
        let wipe = try Self.slice(of: view, from: "private func wipeSecret() {", to: "private func watch()")
        XCTAssertTrue(wipe.contains("typed = \"\"\n        typedByHand = true"))
        XCTAssertTrue(view.contains("@State private var typedByHand = true"))
        XCTAssertEqual(view.components(separatedBy: "typedByHand = ").count - 1, 5,
                       "declared true, then set in the binding, edit, paste and the wipe only")
    }

    func testWatchFollowsAnAddressPastedWithBlanksInside() throws {
        // The field's own Paste menu and dictation keep the blanks the Paste button drops: an address in groups of
        // four, or split across two lines, still follows.
        let address = randomAccount()
        let id = try XCTUnwrap(StellarAccountID(address))
        XCTAssertEqual(StellarWatchCheck.check(StellarFormLayout.grouped(address), final: true), .valid(id))
        let half = address.index(address.startIndex, offsetBy: StellarWatchCheck.addressLength / 2)
        XCTAssertEqual(StellarWatchCheck.check(String(address[..<half]) + "\n" + String(address[half...]), final: true),
                       .valid(id))
    }

    // MARK: - Watch's field, hosted

    /// Watch's own field, hosted and edited as UIKit edits it, each edit through the field's binding. A paste over a
    /// selection is judged as a paste however little it changes the text's length: each case below is a run that starts
    /// like an address and is shorter than one, kept only while the field is typed by hand. The field stays pasted until
    /// it holds what a hand could have typed; a pasted address can be corrected by hand; an address typed by hand with an
    /// S as its third character is kept.
    func testWatchsFieldJudgesAPasteOverASelectionAsAPaste() async throws {
        let (window, field) = try await hostedWatchField(size: .large)
        defer {
            _ = field.resignFirstResponder()
            window.isHidden = true
        }
        let key = randomSecretKey()
        let address = addressWithAnEarlyS(.accountID)
        // An address typed by hand, then all of it selected and "GA" and a key's first 53 characters pasted over it.
        try await typeByHand(address, into: field)
        XCTAssertEqual(field.shown, address, "typed by hand, with an S as its third character: kept")
        await put("GA" + String(key.prefix(53)), into: field, overAll: true)
        XCTAssertEqual(field.shown, "", "GA and a key, pasted over a typed address: one character shorter")
        // A pasted address, then "GA" and 53 of a key's characters pasted over it.
        await put(randomAccount(), into: field)
        XCTAssertEqual(field.shown.count, 56, "an address pasted")
        await put("GA" + String(key.prefix(53)), into: field, overAll: true)
        XCTAssertEqual(field.shown, "", "GA and a key, pasted over a pasted address")
        // The brief's two cases: "G" and 54 of a key's characters over an address; "MYKEY" and 55 over 69 characters.
        try await typeByHand(address, into: field)
        await put("G" + String(key.prefix(54)), into: field, overAll: true)
        XCTAssertEqual(field.shown, "", "G and a key cut short, pasted over an address")
        await put(StrKey.encode(.muxed, randomBytes(40)), into: field)
        XCTAssertEqual(field.shown.count, 69, "a muxed address pasted")
        await put("MYKEY" + String(key.prefix(55)), into: field, overAll: true)
        XCTAssertEqual(field.shown, "", "a label and a key, pasted over 69 characters")
        // "GA" pasted, then a key typed after it: still pasted, so wiped once the run holds 53 characters.
        await put("GA", into: field)
        try await typeByHand(String(key.prefix(StellarWatchCheck.secretKeyCore - 3)), into: field)
        XCTAssertEqual(field.shown.count, StellarWatchCheck.secretKeyCore - 1, "52 characters: kept")
        try await typeByHand(String(key.dropFirst(StellarWatchCheck.secretKeyCore - 3).prefix(1)), into: field)
        XCTAssertEqual(field.shown, "", "53 characters after a paste: wiped")
        // A pasted address corrected by hand: three characters deleted and typed again, never wiped.
        await put(address, into: field)
        for _ in 0..<3 { field.deleteBackward() }
        await settle()
        XCTAssertEqual(field.shown.count, 53, "three deleted from a pasted address: kept")
        try await typeByHand(String(address.suffix(3)), into: field)
        XCTAssertEqual(field.shown, address, "typed again: kept")
        // Pasted text selected and typed over: the address typed by hand is kept.
        await deleteAll(field)
        await put("not an address", into: field)
        field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument)
        try await typeByHand(address, into: field)
        XCTAssertEqual(field.shown, address, "typed over pasted text: kept")
    }

    /// At the largest text sizes Watch's field wraps, and Return puts a line break in it: twelve phrase words typed one
    /// to a line stay apart and are wiped at the twelfth.
    func testWatchsWrappingFieldWipesAPhraseTypedOneWordToALine() async throws {
        let (window, field) = try await hostedWatchField(size: .accessibility3)
        defer {
            _ = field.resignFirstResponder()
            window.isHidden = true
        }
        XCTAssertTrue(field is UITextView, "the wrapping field: \(type(of: field))")
        let words = shortWords(12).map { $0.uppercased() }
        for (index, word) in words.enumerated() {
            try await typeByHand(word, into: field)
            if index < words.count - 1 {
                XCTAssertFalse(field.shown.isEmpty, "\(index + 1) words: kept")
                try await typeByHand("\n", into: field)
            }
        }
        XCTAssertEqual(field.shown, "", "twelve words, one to a line: wiped")
    }

    // MARK: - VoiceOver

    func testVoiceOverNeverReadsTheSecretKey() throws {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarOnboardingImportTests.swift → Tests → Internal → ios
        let view = try String(contentsOf: ios.appending(path: "DyorHQ/Lite/Onboarding/Forms/StellarImportView.swift"),
                              encoding: .utf8)
        let fieldStart = try XCTUnwrap(view.range(of: "private var field: some View"))
        let fieldEnd = try XCTUnwrap(view.range(of: "private var phraseValue", range: fieldStart.upperBound..<view.endIndex))
        let field = String(view[fieldStart.upperBound..<fieldEnd.lowerBound])
        let keyStart = try XCTUnwrap(field.range(of: "case .secretKey:"))
        let keyEnd = try XCTUnwrap(field.range(of: ".font(.body.monospaced())", range: keyStart.upperBound..<field.endIndex))
        let keyField = String(field[keyStart.upperBound..<keyEnd.lowerBound])
        XCTAssertTrue(keyField.contains(".accessibilityValue(Text(verbatim: \"\"))"), "the key field reads as no value")
        // No value the field sets reads what is typed.
        let values = field.split(separator: "\n").filter { $0.contains(".accessibilityValue(") }
        XCTAssertFalse(values.isEmpty)
        for line in values {
            for typed in ["currentText", "secretKeyBuffer", "textBinding"] {
                XCTAssertFalse(line.contains(typed), "\(line) reads \(typed)")
            }
        }
    }

    // MARK: - The full address

    func testTheFullAddressShowsInFourteenGroupsOfFour() {
        let address = randomAccount()
        let groups = StellarFormLayout.grouped(address).split(separator: " ")
        XCTAssertEqual(groups.count, 14)
        XCTAssertTrue(groups.allSatisfy { $0.count == 4 })
        XCTAssertEqual(groups.joined(), address)
    }

    func testTheFieldInsetsComeFromTheTokens() {
        XCTAssertEqual(StellarFormLayout.clearInset + OnboardingLayout.fieldPadding.width, 52, "text 52 pt from the trailing edge")
        XCTAssertEqual(StellarFormLayout.inner(StellarFormLayout.phraseFieldHeight) + 2 * OnboardingLayout.fieldPadding.height, 120)
    }

    // MARK: - Typing exactly the keys pressed

    /// Spell checking, smart quotes, smart dashes, smart insert and delete, and inline predictions have no SwiftUI
    /// modifier: they are turned off on the UIKit view behind Import's field, a text field or a text view.
    func testImportsFieldTypesExactlyTheKeysPressed() throws {
        let field = UITextField()
        StellarImportTyping.typeExactly(field)
        XCTAssertEqual(field.spellCheckingType, .no)
        XCTAssertEqual(field.smartQuotesType, .no)
        XCTAssertEqual(field.smartDashesType, .no)
        XCTAssertEqual(field.smartInsertDeleteType, .no)
        XCTAssertEqual(field.inlinePredictionType, .no)
        let view = UITextView()
        StellarImportTyping.typeExactly(view)
        XCTAssertEqual(view.spellCheckingType, .no)
        XCTAssertEqual(view.smartQuotesType, .no)
        XCTAssertEqual(view.smartDashesType, .no)
        XCTAssertEqual(view.smartInsertDeleteType, .no)
        XCTAssertEqual(view.inlinePredictionType, .no)
        // Anything else is left alone.
        StellarImportTyping.typeExactly(nil)
        StellarImportTyping.typeExactly(UILabel())
        // Both fields, the phrase's and the key's: everything sits on their group, after the switch between them.
        let screen = try Self.source("DyorHQ/Lite/Onboarding/Forms/StellarImportView.swift")
        let group = try Self.slice(of: screen, from: "private var field: some View", to: "private var phraseValue")
        let shared = try Self.slice(of: group, from: ".font(.body.monospaced())", to: ".focused($fieldFocused)")
        for modifier in [".textInputAutocapitalization(.never)", ".autocorrectionDisabled()",
                         ".onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification))",
                         ".onReceive(NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification))"] {
            XCTAssertTrue(shared.contains(modifier), modifier)
        }
        XCTAssertEqual(shared.components(separatedBy: "StellarImportTyping.typeExactly(note.object)").count - 1, 2)
    }

    // MARK: - Paste

    /// The Paste control is the touch target's height, so a tap just above or below its capsule still lands on it, and
    /// it hands what is pasted on as text.
    func testPasteTakesTapsAcrossTheTouchTarget() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 300)
        let delivered = expectation(description: "the pasted text")
        var pasted: [String] = []
        window.rootViewController = UIHostingController(rootView: StellarFieldPasteButton { text in
            pasted.append(text)
            delivered.fulfill()
        })
        window.isHidden = false
        defer { window.isHidden = true }
        // The system draws the control's content in its own process: its width arrives a moment after it is shown,
        // sooner on a warm host than on a cold one, so wait for it rather than for a fixed time.
        var found = Self.pasteControl(in: window)
        for _ in 0..<50 where (found?.bounds.width ?? 0) == 0 {
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()
            found = Self.pasteControl(in: window)
        }
        let control = try XCTUnwrap(found, "no paste control")
        XCTAssertGreaterThan(control.bounds.width, 0, "the paste control never got its width")
        XCTAssertGreaterThanOrEqual(control.bounds.height, OnboardingLayout.touchTarget)
        let frame = control.convert(control.bounds, to: window)
        for y in [frame.minY + 1, frame.maxY - 1] {
            let hit = try XCTUnwrap(window.hitTest(CGPoint(x: frame.midX, y: y), with: nil), "nothing at \(y)")
            XCTAssertTrue(hit.isDescendant(of: control), "a tap at \(y) in \(frame) lands on \(type(of: hit))")
        }
        let target = try XCTUnwrap(control.target as? StellarPasteTarget)
        XCTAssertFalse(target.pasteConfiguration?.acceptableTypeIdentifiers.isEmpty ?? true)
        // The control asks its target before it offers a paste: without the answer it stays dimmed and pastes nothing.
        XCTAssertTrue(target.canPaste([NSItemProvider(object: "GPASTED" as NSString)]))
        XCTAssertFalse(target.canPaste([NSItemProvider(object: UIImage())]))
        XCTAssertFalse(target.canPaste([]))
        target.paste(itemProviders: [NSItemProvider(object: "GPASTED" as NSString)])
        await fulfillment(of: [delivered], timeout: 5)
        XCTAssertEqual(pasted, ["GPASTED"])
    }

    // MARK: - Helpers

    /// Watch's view in a window of its own at the text size `size`, with the app's objects it reads (nobody signed in),
    /// and its field focused: a text field, or at the accessibility sizes a wrapping text view.
    private func hostedWatchField(size: DynamicTypeSize) async throws -> (UIWindow, WatchFieldInput) {
        let blank = AppConfig.current
        let config = AppConfig(privyAppID: "", privyClientID: "", rpcURLs: blank.rpcURLs, enableSocialLogins: false, enablePasskeys: false,
                               perplBuilderID: blank.perplBuilderID, launchpad: blank.launchpad, moments: blank.moments,
                               supabaseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:9")), supabaseKey: "", walletExportURL: nil,
                               auroraFeeRecipient: nil)
        let session = Session(config: config, backend: SocialSession(config: config))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: NavigationStack { StellarWatchView() }
            .environment(session)
            .environment(\.dynamicTypeSize, size))
        window.windowLevel = .normal + 1
        window.makeKeyAndVisible()
        var field = Self.textInput(in: window)
        for _ in 0..<50 where field == nil {
            try await Task.sleep(for: .milliseconds(100))
            field = Self.textInput(in: window)
        }
        let found = try XCTUnwrap(field, "no text field")
        XCTAssertTrue(found.becomeFirstResponder())
        await settle()
        return (window, found)
    }

    /// `text` put into `field` at once, as a paste, dictation or a drop puts it in: over all of the field's text when
    /// `overAll`, else at the cursor.
    private func put(_ text: String, into field: WatchFieldInput, overAll: Bool = false) async {
        if overAll { field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument) }
        field.insertText(text)
        await settle()
    }

    /// `text` typed into `field` one character at a time, as the keyboard types it.
    private func typeByHand(_ text: String, into field: WatchFieldInput) async throws {
        for character in text {
            field.insertText(String(character))
            try await Task.sleep(for: .milliseconds(15))
        }
        await settle()
    }

    /// Every character deleted from `field`, one at a time, as the delete key does it.
    private func deleteAll(_ field: WatchFieldInput) async {
        while field.hasText { field.deleteBackward() }
        await settle()
    }

    /// A moment for SwiftUI to run the field's updates (a wipe runs in the update after the edit).
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(250))
    }

    /// The first text field or text view in `view`'s tree.
    private static func textInput(in view: UIView) -> WatchFieldInput? {
        if let field = view as? UITextField { return field }
        if let field = view as? UITextView { return field }
        for subview in view.subviews {
            if let field = textInput(in: subview) { return field }
        }
        return nil
    }

    /// The first paste control in `view`'s tree.
    private static func pasteControl(in view: UIView) -> UIPasteControl? {
        if let control = view as? UIPasteControl { return control }
        for subview in view.subviews {
            if let control = pasteControl(in: subview) { return control }
        }
        return nil
    }

    /// The source file at `path` under the app's ios directory.
    private static func source(_ path: String) throws -> String {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarOnboardingImportTests.swift → Tests → Internal → ios
        return try String(contentsOf: ios.appending(path: path), encoding: .utf8)
    }

    /// `text` from the first `start` up to the first `end` after it.
    private static func slice(of text: String, from start: String, to end: String) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), start)
        let to = try XCTUnwrap(text.range(of: end, range: from.upperBound..<text.endIndex), end)
        return String(text[from.lowerBound..<to.lowerBound])
    }
}

/// Watch's field as the hosted tests drive it: a text field, or a text view when it wraps.
@MainActor
private protocol WatchFieldInput: UIView, UITextInput {
    /// What the field shows.
    var shown: String { get }
}

extension UITextField: WatchFieldInput {
    fileprivate var shown: String { text ?? "" }
}

extension UITextView: WatchFieldInput {
    fileprivate var shown: String { text ?? "" }
}
