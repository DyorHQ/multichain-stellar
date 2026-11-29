import Foundation
import StellarKit

/// Every error as a person reads it, in the current language (docs/DESIGN-stellar-parity.md §6.13, §4.6): the API's
/// codes and the contracts' refusals, with the facts they carry (`LiteAPIError.detail`); the phone's own checks before
/// it signs and Stellar's result for a step it sent (`PlanRunner.Failure`); the connection; the session's failures. The
/// server's own message is shown only for a transaction Stellar rejected for a reason the app has no words for, and for
/// codes this build doesn't know.
public enum LiteErrorText {
    public static func describe(_ error: Error) -> String {
        switch error {
        case let api as LiteAPIError: return describe(api)
        case let runner as PlanRunner.Failure: return describe(runner)
        // A Privy account's wallet: a signature that doesn't verify for the account (never attached), Privy's own
        // refusals and outages, a wallet only the user doesn't control.
        case is StellarSigningError: return privySigningFailed
        case let privy as PrivyAPIError: return describe(privy)
        case PrivyWalletCheck.Failure.listNotFresh, PrivyWalletCheck.Failure.noIdentityToken:
            return tr("Stellar isn't available for this sign-in right now. Try again later.")
        case is PrivyWalletCheck.Failure:
            return tr("Privy didn't confirm this Stellar wallet as yours, so DyorHQ won't use it. Nothing was signed.")
        default: return LiteSession.failure(for: error).errorDescription ?? error.localizedDescription
        }
    }

    /// `describe(_:)` for what `action`'s run threw, with what the review knew about it: a step the network failed for
    /// want of funds (`op_underfunded`) names the asset the action spends ("Not enough XLM.").
    public static func describe(_ error: Error, for action: PreparedAction) -> String {
        if case let .failedOnChain(_, _, code?)? = error as? PlanRunner.Failure, code == "op_underfunded",
           action.spends.count == 1, let spent = action.spends.first {
            return spent == "XLM" ? tr("Not enough XLM.") : tr("Not enough \(spent).")
        }
        // A swap short of XLM for its own fee, however the refusal came (Stellar refusing it at the send, or failing it):
        // the copy can't send the user to a swap for it.
        if case .swap = action.summary, let code = feeShortage(error), resultCode(code) == notEnoughForFee { return swapFeeShortage }
        return describe(error)
    }

    /// Stellar's result code for a send the network refused or failed, when the error carries one.
    private static func feeShortage(_ error: Error) -> String? {
        if case let .failedOnChain(_, _, code?)? = error as? PlanRunner.Failure { return code }
        if case let .server(_, "tx_rejected", _, detail)? = error as? LiteAPIError { return detail?["code"] }
        return nil
    }

    /// A swap short of XLM for its own network fee: never "swap for XLM".
    private static var swapFeeShortage: String { tr("Not enough XLM for this swap's network fee. Add XLM to your account first.") }

    private static func describe(_ error: LiteAPIError) -> String {
        switch error {
        case .transport: return tr("No connection. Check your network and try again.")
        case .notSignedIn: return tr("Sign in on Stellar to continue.")
        case .decoding(let what) where what.hasPrefix("the sign-in"):
            return tr("The sign-in didn't pass this iPhone's checks. Nothing was signed.")
        case .decoding: return tr("DyorHQ on Stellar sent an answer this version can't read. Try again, or update DyorHQ.")
        case let .server(_, code, message, detail): return describe(code: code, message: message, detail: detail ?? [:])
        }
    }

    /// The API's codes (§6.13), the contracts' stable codes included.
    static func describe(code: String, message: String, detail: [String: String]) -> String {
        switch code {
        // A swap short of XLM for its own fee: the copy can't send the user to a swap for it.
        case "not_enough_xlm_for_fee": return detail["action"] == "swap" ? swapFeeShortage : notEnoughForFee
        case "not_enough_xlm_for_reserve": return notEnoughForReserve
        case "not_enough_xlm": return notEnoughXLM(detail)
        case "fee_too_high": return feeTooHigh(detail["fee"])
        case "price_impact_too_high": return impactTooHigh(detail["impactBps"], max: detail["maxBps"])
        // The transaction's own size, above its kind's ceiling, not the network's rate: trying again won't help.
        case "fee_above_ceiling": return tr("Not signed: this transaction needs a larger network fee than the app allows for it. Nothing was sent.")
        // A later step's own cost above the ceiling its plan showed, within its kind's: it can pass later.
        case "fee_above_advertised": return tr("Not signed: this step's network fee is higher than the one you confirmed. Nothing was sent. Try again shortly.")
        case "tx_rejected":
            // Stellar's own result code: the fee and reserve ones have words of their own; any other is the server's.
            return detail["code"].flatMap(resultCode) ?? message
        case "sponsor_limit": return tr("DyorHQ's free setup is busy today. Try again tomorrow.")
        case "already_set_up": return tr("Your account is already set up.")
        // The starter swap's own (docs/DESIGN-stellar-native.md §2.4): trying again builds it at the user's own fee.
        // An account that can't pay the swap's fee itself (`canPay` false) is told to add XLM, never to pay it.
        case "starter_used":
            if detail["canPay"] == "false" { return tr("DyorHQ already paid for your first swap into XLM. Nothing was sent. Add XLM to your account to swap.") }
            return tr("DyorHQ already paid for your first swap into XLM. Nothing was sent. Try again to pay its network fee yourself.")
        case "starter_unavailable":
            if detail["canPay"] == "false" { return tr("DyorHQ's free first swap into XLM isn't available right now. Nothing was sent. Add XLM to your account to swap.") }
            return tr("DyorHQ's free first swap into XLM isn't available right now. Nothing was sent. Try again to pay its network fee yourself.")
        case "unsupported_asset": return tr("DyorHQ doesn't support that token on Stellar.")
        case "bad_symbol": return tr("Use 2 to 10 letters or digits for the symbol.")
        case "look_alike_symbol": return tr("That ticker looks like another token's. Choose another.")
        case "faucet_used": return tr("You already claimed your test XLM.")
        case "muxed_unsupported": return tr("Muxed (M…) addresses aren't supported. Use the G… address and the memo you were given.")
        case "recipient_missing":
            guard let code = assetCode(detail) else { return tr("This account doesn't exist yet, so it can't receive this token.") }
            return tr("This account doesn't exist yet, so it can't receive \(code).")
        case "recipient_no_trust":
            guard let code = assetCode(detail) else { return tr("This account hasn't enabled this token, so it can't receive it.") }
            return tr("This account hasn't enabled \(code), so it can't receive it.")
        case "launch.slippage": return tr("The price moved past your 1% limit. Nothing was sent. Review again for a new price.")
        case "launch.closed": return tr("This curve isn't taking trades now.")
        case "launch.disabled": return tr("New launches are paused.")
        case "launch.nothing_to_claim": return tr("Nothing to claim yet.")
        case "trust.missing":
            guard let code = assetCode(detail) else { return tr("Enable this token first.") }
            return tr("Enable \(code) first.")
        // Which limit the upload reached (`detail.reason`). `open`: the account's earlier uploads haven't settled yet; each
        // frees its place once the server checks it (minutes for a stored file) or once its link expires (about 2 hours
        // for one that never arrived), so "later", never minutes. `bucket`: every user's uploads are full for the day,
        // never the user's doing. The account's own daily budget (`address`), a reason this build doesn't know, or none
        // (an older server sends none) keep the daily words.
        case "upload_budget":
            if detail["reason"] == "open" { return tr("Your earlier uploads haven't finished yet. Try again later.") }
            if detail["reason"] == "bucket" { return tr("DyorHQ's uploads are full for everyone today. Try again later or tomorrow.") }
            return tr("You've uploaded a lot today. Try again tomorrow.")
        // Public profiles: a handle refused (`bad_handle`, `detail.reason` format, reserved or blocked) or another
        // account's (`handle_taken`, taken or held), the one change a day (`handle_cooldown`, with when it may change
        // again), and a photo the server couldn't take (`bad_image`, by `detail.state`).
        case "bad_handle": return handle(detail["reason"].flatMap(ProfileStore.HandleReason.init(rawValue:)))
        case "handle_taken": return handle(detail["reason"].flatMap(ProfileStore.HandleReason.init(rawValue:)) ?? .taken)
        case "handle_cooldown": return handleCooldown(detail["retryAt"])
        case "bad_image": return badImage(detail["state"])
        // `no_route` has no words of its own here: Swap's quote sends it with a message worth showing ("No route from XLM
        // to USDC right now."), so it falls to the server's message below. A profile route a server deployed before
        // profiles doesn't have is worded by `ProfileStore` itself (`ProfileStore.notYetAvailable`).
        case "access_revoked": return LiteSession.Failure.accessRevoked.errorDescription ?? message
        case "rate_limited": return LiteSession.Failure.rateLimited.errorDescription ?? message
        case "bad_invite": return LiteSession.Failure.inviteRejected.errorDescription ?? message
        case "not_invited": return tr("Enter your invite code to continue.")
        case "unauthorized", "refresh_invalid", "refresh_reused": return tr("Sign in on Stellar to continue.")
        default: return message
        }
    }

    /// Why a handle can't be had, as the availability check, the phone's format check and a refused save say it
    /// (`ProfileStore.HandleReason`); nil, a reason this build doesn't know, says only that it isn't available.
    public static func handle(_ reason: ProfileStore.HandleReason?) -> String {
        switch reason {
        case .format: return tr("Use 3 to 20 lowercase letters, numbers or underscores, with at least one letter or number.")
        case .reserved: return tr("That handle is reserved. Choose another.")
        case .blocked: return tr("That handle isn't allowed. Choose another.")
        case .taken: return tr("That handle is taken. Choose another.")
        case .held: return tr("That handle was used recently and isn't free yet. Choose another.")
        case nil: return tr("That handle isn't available. Choose another.")
        }
    }

    /// The one handle change a day: when it may change again (`detail.retryAt`), in the current language, when the
    /// server says.
    private static func handleCooldown(_ retryAt: String?) -> String {
        guard let date = retryAt?.liteDate else { return tr("You can change your handle once a day. Try again later.") }
        let when = date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: LiteL10n.locale))
        return tr("You can change your handle once a day. Try again after \(when).")
    }

    /// A photo the server couldn't take, by its upload's state: still being checked (the phone has tried again once
    /// already), never arrived, refused by the checks, an upload too old to use, or a type it doesn't take.
    private static func badImage(_ state: String?) -> String {
        switch state {
        case "pending": return tr("Your photo is still being checked. Try again in a moment.")
        case "missing": return tr("Your photo didn't finish uploading. Choose it again.")
        case "legacy": return tr("That upload has expired. Choose the photo again.")
        case "format": return tr("Use a JPEG, PNG or WebP photo.")
        default: return tr("That photo couldn't be used. Choose another.")
        }
    }

    /// `describe(_:)` for a refusal of a report, a block or an unblock (`ProfileStore.Moderation`): too many at once, a
    /// report's note the server wouldn't take (`detail.reason` "note", which the phone checks before sending), the most
    /// blocks an account may have (`detail.reason` "limit"), or an account that can't be reported or blocked (the
    /// server's `bad_arg` and `not_found`, and the phone's own refusal of the account's own address). Anything else as
    /// `describe(_:)` words it.
    public static func describe(_ error: Error, moderating action: ProfileStore.Moderation) -> String {
        guard case let .server(_, code, _, detail)? = error as? LiteAPIError else { return describe(error) }
        switch (action, code) {
        case (.report, "rate_limited"): return tr("You've sent a lot of reports. Try again later.")
        case (.report, "bad_arg") where detail?["reason"] == "note":
            return tr("Keep the note to 200 characters or fewer, with no invisible characters.")
        case (.report, "bad_arg"), (.report, "not_found"): return tr("This profile can't be reported.")
        case (.block, "rate_limited"), (.unblock, "rate_limited"): return tr("Too many changes at once. Wait a moment and try again.")
        case (.block, "bad_arg") where detail?["reason"] == "limit":
            return tr("You've blocked as many accounts as you can. Unblock one to block another.")
        case (.block, "bad_arg"), (.block, "not_found"): return tr("This account can't be blocked.")
        case (.unblock, "bad_arg"): return tr("This account can't be unblocked.")
        default: return describe(error)
        }
    }

    private static func describe(_ failure: PlanRunner.Failure) -> String {
        switch failure {
        case let .refused(_, reason) where capRefusals.contains(reason): return feeTooHigh(nil)
        case let .refused(step, reason): return tr("Not signed: \(step) didn't pass the checks (\(reason)). Nothing was sent.")
        case .overLimit: return tr("Not signed: this would spend more than you confirmed. Nothing was sent.")
        case let .feeAboveConfirmed(step): return tr("Not signed: the network fee for \(step) went up since you confirmed. Nothing was sent.")
        // A change of payer, on any network (a step confirmed as DyorHQ's, built as the user's own): its own words, since
        // on testnet the run never holds a step's fee to the review's, and "went up" isn't what happened.
        case let .payerNotConfirmed(step): return tr("Not signed: who pays the network fee for \(step) isn't who you confirmed. Nothing was sent.")
        // Stellar's result code once it applied the transaction (Horizon's names, WP-10's `TxStatus.error`): an operation's
        // code exists only then.
        case let .failedOnChain(step, _, code?): return resultCode(code) ?? tr("\(step) failed on the network (\(code)).")
        case let .failedOnChain(step, _, nil): return tr("\(step) failed on the network.")
        case let .timedOut(step, _): return tr("\(step) was sent; confirmation not seen yet.")
        case let .minimumNotConfirmed(step): return tr("Not signed: \(step) doesn't guarantee the minimum you confirmed. Nothing was sent.")
        case let .destinationNotConfirmed(step): return tr("Not signed: \(step) doesn't pay the address and memo you confirmed. Nothing was sent.")
        case let .settingsNotConfirmed(step): return tr("Not signed: \(step) doesn't have the settings you chose. Nothing was sent.")
        }
    }

    /// Stellar's result codes that have words of their own (§4.6, §6.13), whether the network refused the transaction as
    /// it was sent (`tx_rejected`'s `detail.code`) or failed it as it applied it: not enough XLM for the fee or for the
    /// minimum balance, or not enough of what was sent (which asset, only the run knows: `describe(_:for:)`). Nil for any
    /// other.
    private static func resultCode(_ code: String) -> String? {
        switch code {
        case "tx_insufficient_balance", "tx_insufficient_fee": return notEnoughForFee
        case "op_low_reserve", "CHANGE_TRUST_LOW_RESERVE": return notEnoughForReserve
        case "op_underfunded": return tr("Not enough funds for this.")
        default: return nil
        }
    }

    /// The reasons StellarKit refuses a fee above the pinned caps with (`TxVerifier`, `PlanFees`, §4.4): §4.6 words a cap
    /// refusal as a fee that is unusually high right now. StellarKit says them only in its own English and with no fee,
    /// so they are matched here until it has a failure of their own (a test runs PlanFees over the cap to keep them in step).
    static let capRefusals: Set<String> = ["The network fee is above the limit.", "The inclusion fee is above the limit."]

    /// "Not signed: the network fee is unusually high right now (3.1 XLM)…", with the fee when it is known.
    private static func feeTooHigh(_ stroops: String?) -> String {
        guard let fee = xlm(stroops) else { return tr("Not signed: the network fee is unusually high right now. Nothing was sent. Try again in a minute.") }
        return tr("Not signed: the network fee is unusually high right now (\(fee) XLM). Nothing was sent. Try again in a minute.")
    }

    /// "This buy would move the price 18.63%, more than 15%…", with the two figures when the refusal carries them
    /// (`detail.impactBps`, `detail.maxBps`, basis points).
    private static func impactTooHigh(_ impact: String?, max: String?) -> String {
        guard let impact = percent(impact), let max = percent(max) else {
            return tr("This buy would move the price too much. Nothing was sent. Swap a smaller amount.")
        }
        return tr("This buy would move the price \(impact), more than \(max). Nothing was sent. Swap a smaller amount.")
    }

    /// Basis points as a percentage in the current language ("18.63%"); nil for anything else.
    static func percent(_ bps: String?) -> String? {
        guard let bps, let value = Int(bps), (0...10_000).contains(value) else { return nil }
        return (Decimal(value) / 10_000).formatted(.percent.precision(.fractionLength(0...2)).locale(LiteL10n.locale))
    }

    /// Points at a swap into XLM: on mainnet an account's first is free (the add-funds card offers it).
    private static var notEnoughForFee: String { tr("Not enough XLM for the network fee. Swap some of what you hold for XLM first.") }
    private static var privySigningFailed: String { tr("Couldn't sign with your Privy wallet. Nothing was sent.") }

    /// Privy's client API, as a Privy account meets it: an expired Privy session needs a sign-in to DyorHQ again; a wallet
    /// Privy won't show this user, or an outage, isn't available now; another refusal or an answer this build can't read
    /// means no signature.
    private static func describe(_ privy: PrivyAPIError) -> String {
        switch privy {
        case .transport: return tr("No connection. Check your network and try again.")
        case .refused(401, _): return tr("Sign in to DyorHQ again to use Stellar.")
        case .unavailable, .refused(403, _), .refused(404, _): return tr("Stellar isn't available for this sign-in right now. Try again later.")
        case .refused, .decoding: return privySigningFailed
        }
    }
    private static var notEnoughForReserve: String { tr("Not enough XLM for Stellar's minimum balance.") }

    /// "Not enough XLM. 1.5 XLM stays in your account." when the refusal says what stays.
    private static func notEnoughXLM(_ detail: [String: String]) -> String {
        guard let stays = xlm(detail["minBalance"]) else { return tr("Not enough XLM.") }
        return tr("Not enough XLM. \(stays) XLM stays in your account.")
    }

    /// The asset a refusal names, by its code (never translated), else by its id (a contract shortened); nil when the
    /// server named none, and the copy then says "this token".
    private static func assetCode(_ detail: [String: String]) -> String? {
        if let code = LiteFormat.name(detail["assetCode"]) { return code }
        return LiteFormat.name(detail["asset"]).map { StrKey.isValid(.contract, $0) ? LiteFormat.short($0) : $0 }
    }

    /// Stroops as XLM, in the current language's digits ("1.5", "0.0154").
    static func xlm(_ stroops: String?) -> String? { units(stroops) }

    /// Base units of a 7-decimal Stellar asset, written out in the current language's digits, all 7 decimals kept.
    static func units(_ text: String?) -> String? {
        guard let text, let value = Int64(text), value >= 0 else { return nil }
        return LiteFormat.units(value)
    }
}

/// Amounts as the package words them in its own text: base units of a 7-decimal Stellar asset, in the current
/// language's digits (`LiteL10n.locale`), no decimal lost.
enum LiteFormat {
    /// What servers before the parity API answered for a coin they couldn't name (§9): never a name the phone shows.
    static let standIns: Set<String> = ["TOKEN", "Token"]

    /// A name worth showing: not empty, and not a stand-in.
    static func name(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty, !standIns.contains(text) else { return nil }
        return text
    }

    /// A server's sentence worth showing as it is: not empty, and no word of it a stand-in ("Buy TOKEN with 2 XLM" isn't).
    static func sentence(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        let marks = CharacterSet.punctuationCharacters.union(.symbols)
        let words = text.split(whereSeparator: \.isWhitespace).map { $0.trimmingCharacters(in: marks) }
        return words.contains(where: standIns.contains) ? nil : text
    }

    static func units(_ value: Int64, decimals: Int = 7) -> String {
        let amount = Decimal(value) / pow(Decimal(10), decimals)
        return amount.formatted(.number.precision(.fractionLength(0...decimals)).locale(LiteL10n.locale))
    }

    /// "GABC…WXYZ": an address or contract's first and last four characters.
    static func short(_ address: String) -> String {
        address.count > 12 ? "\(address.prefix(4))…\(address.suffix(4))" : address
    }
}
