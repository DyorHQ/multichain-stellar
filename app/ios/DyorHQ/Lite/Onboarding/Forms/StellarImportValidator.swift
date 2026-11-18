// Import's and Watch's checks (the approved "Trailhead" spec): a recovery phrase's words against the BIP-39 list and its
// checksum, a secret key's format, which verdict the footer shows while the user is still typing, the wallet the input
// opens, and what an address typed or pasted into Watch is. Pure: no view, no state, nothing kept. Internal builds only
// (STELLAR_LITE).
#if STELLAR_LITE
import Foundation
import StellarKit

/// What Import's footer says about the field: nothing, a neutral word count while a phrase is typed, one error, or valid.
enum StellarImportCheck: Equatable {
    /// Nothing typed (blanks count as nothing).
    case empty
    /// A phrase being typed: its words so far, without judgement.
    case counting(Int)
    /// The first word that isn't a recovery phrase word, by position (1-based). The word itself is never named.
    case unknownWord(position: Int)
    /// A word count no recovery phrase has (12, 15, 18, 21 and 24 are the ones that exist).
    case badLength
    /// Every word is a recovery phrase word and the count is right, but the checksum fails.
    case badPhrase
    /// Not a Stellar secret key (S…, 56 characters, its checksum holding).
    case badSecretKey
    /// A phrase or key that opens a wallet.
    case valid

    /// Whether this is one of the errors the footer shows in Attention.
    var isError: Bool {
        switch self {
        case .unknownWord, .badLength, .badPhrase, .badSecretKey: true
        case .empty, .counting, .valid: false
        }
    }
}

/// Import's checks, on this iPhone. Every function is pure; the one that derives the wallet (`signer`) is slow for a
/// phrase (PBKDF2, 2048 rounds) and runs off the main actor.
enum StellarImportValidator {
    /// The word counts a recovery phrase can have.
    static let phraseLengths = [12, 15, 18, 21, 24]

    /// The BIP-39 English list, for a quick membership check (`Mnemonic.isValid` searches the list itself). Watch reads
    /// it too, to catch a recovery phrase typed or pasted there.
    static let wordSet = Set(Mnemonic.words)

    /// The words of `text` as wallets read them: lowercased, split on any whitespace (spaces, tabs, new lines).
    static func words(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// The verdict on a recovery phrase: empty, the first unknown word, a count no phrase has, a failed checksum, or
    /// valid. Never `.counting`: what shows while typing is `shown`'s choice.
    static func checkPhrase(_ text: String) -> StellarImportCheck {
        let list = words(text)
        guard !list.isEmpty else { return .empty }
        if let index = list.firstIndex(where: { !wordSet.contains($0) }) { return .unknownWord(position: index + 1) }
        guard phraseLengths.contains(list.count) else { return .badLength }
        return Mnemonic.isValid(list.joined(separator: " ")) ? .valid : .badPhrase
    }

    /// The verdict on a secret key, trimmed and upper-cased: empty, valid (an S… StrKey whose checksum holds), or not one.
    static func checkSecretKey(_ text: String) -> StellarImportCheck {
        let key = secretKey(text)
        guard !key.isEmpty else { return .empty }
        return (try? StrKey.decode(.seed, key)) != nil ? .valid : .badSecretKey
    }

    /// What the footer shows for `verdict` while the user may still be typing. Valid and empty show at once. An error
    /// shows only once the input has `settled` (typing rested 600 ms, or a paste): until then a phrase shows its word
    /// count (blank at none), a key nothing, so a word half typed is never called wrong. A count no phrase has is no
    /// judgement while words can still be added: it shows after a paste, or once there are more words than any phrase
    /// has, and otherwise the count stays (the spec: "no judgement before a valid length"). An error already `showing`
    /// that still holds stays as it is: it was judged once typing rested, and it neither blinks off and back on nor is
    /// announced again with every keystroke that leaves it true (words typed after an unknown one, a trailing blank).
    static func shown(_ verdict: StellarImportCheck, kind: StellarOnboardingModel.ImportKind, wordCount: Int, settled: Bool,
                      pasted: Bool = false, showing: StellarImportCheck = .empty) -> StellarImportCheck {
        if verdict.isError && verdict == showing { return verdict }
        switch verdict {
        case .valid, .empty, .counting:
            return verdict
        case .badLength:
            if settled && (pasted || wordCount > (phraseLengths.last ?? 0)) { return verdict }
        case .unknownWord, .badPhrase, .badSecretKey:
            if settled { return verdict }
        }
        switch kind {
        case .phrase: return wordCount == 0 ? .empty : .counting(wordCount)
        case .secretKey: return .empty
        }
    }

    /// The wallet `text` opens: a phrase's SEP-5 account (m/44'/148'/0'), or the key itself. Slow for a phrase: call it
    /// off the main actor, once per input. Throws for anything `checkPhrase` or `checkSecretKey` doesn't call valid (SEP-5
    /// itself would open a wallet for any 12 words, checksum or not).
    static func signer(kind: StellarOnboardingModel.ImportKind, text: String) throws -> StellarSigner {
        switch kind {
        case .phrase:
            guard checkPhrase(text) == .valid else { throw KeyError.badMnemonic }
            return try StellarDerivation.sep5(mnemonic: words(text).joined(separator: " "))
        case .secretKey:
            return try StellarSigner(seed: try StrKey.decode(.seed, secretKey(text)))
        }
    }

    /// A key as typed, trimmed of blanks and upper-cased (StrKey is upper-case base32).
    private static func secretKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }
}

/// What Watch's field holds: nothing, an address still being typed, something that isn't an account address, a secret
/// (a secret key or a recovery phrase, which Watch removes at once), or a Stellar account to follow.
enum StellarWatchCheck: Equatable {
    case empty
    /// Short of an address's 56 characters (blanks and the characters `compact` leaves out aside), and not yet one: no
    /// error while the user types.
    case typing
    /// Pasted, or 56 characters or more, and neither a G… account address nor a secret (a C… contract, an M… muxed
    /// address, a short paste).
    case invalid
    /// A secret key or a recovery phrase, whole or not: never kept in the field (`holdsSecretKey`, `holdsRecoveryPhrase`).
    case secretKey
    /// A G… account address whose checksum holds.
    case valid(StellarAccountID)

    /// The verdict on `text`. `final` is a paste (an edit that put more than one character in at once, or the Paste
    /// button): an error shows at once instead of waiting for 56 characters. `typedByHand` says every edit since typing
    /// by hand last started from scratch (`StellarWatchInput.typesFromScratch`) put in one character at most, so the text
    /// may be an address still being typed by hand (`holdsSecretKey`); a paste never is. An address holds none of the
    /// characters `compact` leaves out, so one pasted in groups, across two lines or with a hidden character is read
    /// without them.
    static func check(_ text: String, final: Bool, typedByHand: Bool = false) -> StellarWatchCheck {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        if holdsSecretKey(trimmed, typedByHand: typedByHand && !final) || holdsRecoveryPhrase(trimmed) { return .secretKey }
        let bare = compact(trimmed)
        if let id = StellarAccountID(bare), id.kind == .account { return .valid(id) }
        return final || bare.count >= addressLength ? .invalid : .typing
    }

    /// `text` without the characters no address holds and `holdsSecretKey` leaves out: blanks, ".", "_", hyphens and
    /// dashes, the minus sign, the middle dots and format characters.
    static func compact(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: text.unicodeScalars.filter { !isLeftOut($0) })
        return String(kept)
    }

    /// The length of a G… account address, a C… contract and an S… key.
    static let addressLength = 56
    /// The length of an M… muxed address.
    static let muxedLength = 69
    /// The shortest run of key characters taken for a key. A key is 56 base32 characters, 280 bits: from its S, its version
    /// byte and 32-byte seed end inside the 53rd character, and the last three carry only the checksum. Without its S, 52
    /// characters (the 2nd to the 53rd) hold the whole seed, so a key missing both its S and its checksum is not caught.
    static let secretKeyCore = 53

    /// Whether `text` holds a Stellar secret key, whole or not: on its own, inside other text pasted whole (a note that
    /// says "Secret key: S…"), cut short, without its S or with it written as 5, with a character mistyped, or broken up.
    ///
    /// The text is read as runs of key characters: the letters A to Z in either case and the digits 0 to 9 (a key is A to
    /// Z and 2 to 7; 0, 1, 8 and 9 are typos of O, I, B and g, and no address holds them). Blanks of any kind, "-", "."
    /// and "_", the other hyphens and dashes (Unicode's Pd, as word processors and PDFs write them), the minus sign and
    /// the middle dots, and the invisible format characters web pages and PDFs put in (soft hyphens, zero-width spaces,
    /// word joiners) neither count nor end a run: a key split by blanks or line breaks, in groups, hyphenated or with a
    /// hidden character inside is one run. Any other character ends a run (":" and "," do; "." doesn't, so prose whose
    /// sentences add up to 53 letters and digits is one run). The characters of a valid account address, contract or
    /// muxed address never count, so an address on its own or in a short note ("Send to G… today") holds no key.
    ///
    /// Any run of 53 characters or more is a key, wherever it starts, with one exception: while `typedByHand` (every edit
    /// since typing by hand last started from scratch put in one character at most; false, the default, is a paste), a
    /// run that starts like an account address (G followed by A to D, as every account address's second character is)
    /// and is shorter than one (56) may be an account address still being typed, which may hold an S: whatever follows
    /// "G" and A to D is spared until 56, a key typed there by hand included. GS… never starts one, and an address typed to
    /// its full length is either valid (it never counts) or not an address. Only account addresses: Watch follows
    /// nothing else, a key typed without its S can start like a contract (C and A to D, since a key's second character is
    /// A to D), and "M" and a key like a muxed address; those are wiped at 53 characters when typed. And anywhere, 56
    /// characters starting with S that decode as a key whose checksum holds count, as they always have.
    static func holdsSecretKey(_ text: String, typedByHand: Bool = false) -> Bool {
        let characters = keyCharacters(text)
        if characters.count >= addressLength {
            for start in 0...(characters.count - addressLength) where characters[start] == ascii("S") {
                if StrKey.isValid(.seed, string(characters[start..<(start + addressLength)])) { return true }
            }
        }
        // The characters that count, less those of a valid account address, contract or muxed address.
        var counts = characters.map { $0 != breaker }
        let others: [(StrKey.Version, UInt8, Int)] = [(.accountID, ascii("G"), addressLength),
                                                      (.contract, ascii("C"), addressLength), (.muxed, ascii("M"), muxedLength)]
        for (version, first, length) in others where characters.count >= length {
            for start in 0...(characters.count - length)
            where characters[start] == first && StrKey.isValid(version, string(characters[start..<(start + length)])) {
                for index in start..<(start + length) { counts[index] = false }
            }
        }
        // Each run of characters that count, from its first to the one after its last.
        var start = 0
        while start < characters.count {
            guard counts[start] else { start += 1; continue }
            var end = start + 1
            while end < characters.count, counts[end] { end += 1 }
            let run = characters[start..<end]
            if run.count >= secretKeyCore, !(typedByHand && mayBeAnAddressBeingTyped(run)) { return true }
            start = end
        }
        return false
    }

    /// Whether `run` starts like an account address and is shorter than one: G followed by A to D, under 56 characters.
    private static func mayBeAnAddressBeingTyped(_ run: ArraySlice<UInt8>) -> Bool {
        run.count >= 2 && run.count < addressLength && run[run.startIndex] == ascii("G")
            && (ascii("A")...ascii("D")).contains(run[run.startIndex + 1])
    }

    /// `text` as `holdsSecretKey` reads it, one entry per character kept: a key character upper-cased (ASCII A to Z, 0 to
    /// 9), or `breaker` for any other character, which ends a run. Left out: blanks, "." and "_", hyphens and dashes of
    /// every kind (Unicode's Pd, "-" among them), the minus sign (U+2212), the middle dot and the hyphenation point
    /// (U+00B7, U+2027), and format characters (Unicode's Cf: the soft hyphen, the zero-width space and joiners, the word
    /// joiner, the byte order mark, direction marks). Read by Unicode scalar, so a format character can't hide inside the
    /// character before it.
    private static func keyCharacters(_ text: String) -> [UInt8] {
        var characters: [UInt8] = []
        for scalar in text.unicodeScalars {
            if isLeftOut(scalar) { continue }
            guard scalar.isASCII, let byte = UInt8(exactly: scalar.value) else { characters.append(breaker); continue }
            switch byte {
            case ascii("A")...ascii("Z"), ascii("0")...ascii("9"): characters.append(byte)
            case ascii("a")...ascii("z"): characters.append(byte - ascii("a") + ascii("A"))
            default: characters.append(breaker)
            }
        }
        return characters
    }

    /// Whether `keyCharacters` leaves `scalar` out: it neither counts nor ends a run. No address holds any of these.
    private static func isLeftOut(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .format, .dashPunctuation: return true
        default: return scalar.properties.isWhitespace || scalar == "." || scalar == "_" || scalar == "\u{2212}"
            || scalar == "\u{00B7}" || scalar == "\u{2027}"
        }
    }

    /// What `keyCharacters` keeps for a character that ends a run.
    private static let breaker: UInt8 = 0

    private static func ascii(_ character: Unicode.Scalar) -> UInt8 { UInt8(character.value) }

    private static func string(_ characters: ArraySlice<UInt8>) -> String { String(decoding: characters, as: UTF8.self) }

    /// Whether `text` holds a recovery phrase: 12 recovery phrase words or more in a row, in any case, whatever lies
    /// between them (blanks, line breaks, a numbered list's numbers and stops). A word counts whole, or as its first four
    /// letters, as metal backups keep it (every English word's first four are its own): a token of four letters or more
    /// whose first four are a word's. Format characters inside a word (a soft hyphen) are left out first. Eleven are no
    /// phrase yet.
    static func holdsRecoveryPhrase(_ text: String) -> Bool {
        let fewest = StellarImportValidator.phraseLengths.min() ?? 12
        var visible = String.UnicodeScalarView()
        visible.append(contentsOf: text.unicodeScalars.filter { $0.properties.generalCategory != .format })
        var run = 0
        for token in String(visible).lowercased().split(whereSeparator: { !$0.isLetter }) {
            let word = String(token)
            let counts = StellarImportValidator.wordSet.contains(word)
                || (word.count >= 4 && wordPrefixes.contains(String(word.prefix(4))))
            run = counts ? run + 1 : 0
            if run >= fewest { return true }
        }
        return false
    }

    /// The first four letters of each English recovery phrase word of four letters or more: no two words share them.
    static let wordPrefixes = Set(Mnemonic.words.filter { $0.count >= 4 }.map { String($0.prefix(4)) })
}

/// Watch's field as a reducer: what it keeps of the text that arrived, and whether a secret was removed (the warning
/// shows). The view calls it for every change of the field and for the Paste button; `inserted` tells it whether a
/// change of the field was typing, and `typesFromScratch` when typing by hand starts again.
enum StellarWatchInput {
    /// `text` is what arrived: the field's whole text after an edit, or, when `pasted`, the Paste button's text.
    /// `typedByHand` is the field's (`StellarWatchCheck.check`; never for the Paste button). A secret key or a recovery
    /// phrase in it, whole or cut short, broken, split across lines or into groups, empties the field and warns; it is
    /// judged before any blank goes, so a phrase's words never run together first. Otherwise the field keeps the text with
    /// each line break (Return in the wrapping field) turned into a space, so words typed one to a line stay apart. Pasted,
    /// it keeps the text less every character no address holds (`StellarWatchCheck.compact`): blanks, hyphens, hidden
    /// characters.
    static func apply(_ text: String, pasted: Bool, typedByHand: Bool = false) -> (kept: String, warn: Bool) {
        if StellarWatchCheck.check(text, final: pasted, typedByHand: typedByHand && !pasted) == .secretKey { return ("", true) }
        if pasted { return (StellarWatchCheck.compact(text), false) }
        return (String(text.map { $0.isNewline ? " " : $0 }), false)
    }

    /// How many characters an edit from `old` to `new` put in: what lies between the start and the end they share, not
    /// how much longer the text got. Typing puts in one, deleting none. A paste puts in what it added beyond the start and
    /// end it shares with the text it replaced: the same text with one character changed is no more than typing it.
    static func inserted(from old: String, to new: String) -> Int {
        let old = Array(old), new = Array(new)
        var head = 0
        while head < old.count, head < new.count, old[head] == new[head] { head += 1 }
        var tail = 0
        while tail < old.count - head, tail < new.count - head, old[old.count - 1 - tail] == new[new.count - 1 - tail] {
            tail += 1
        }
        return new.count - head - tail
    }

    /// Whether typing by hand starts again from `text`: it could have been typed by hand from an empty field whatever came
    /// before, holding (the characters `StellarWatchCheck.compact` leaves out aside) nothing, one character, or exactly one
    /// valid account address, which can be typed. So a pasted address can be corrected by hand, and a field selected and
    /// typed over starts fresh; pasted text stays pasted until the field holds one of those three.
    static func typesFromScratch(_ text: String) -> Bool {
        let characters = StellarWatchCheck.compact(text)
        return characters.count <= 1 || StrKey.isValid(.accountID, characters.uppercased())
    }
}
#endif
