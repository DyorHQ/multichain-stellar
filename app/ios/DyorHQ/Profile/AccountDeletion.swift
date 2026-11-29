import DyorKit
#if STELLAR_LITE
import DyorLite
import PrivySDK
import StellarKit
#endif
import SwiftUI

/// Account deletion, as App Store guideline 5.1.1(v) requires of an app that creates accounts. Everything DyorHQ
/// keeps for the account goes: the profile and every server row keyed to the wallet (posts, comments, follows,
/// alerts, watchlists, referral codes, device tokens — they cascade from the profile row), the
/// profile picture, the Privy sign-in account when there is one, a passkey account's passkey (reported to the passkey
/// provider, MERA-PLAN §8), and every key, token, cache and setting on this device. Funds and on-chain history stay on
/// the blockchain, reachable only through the user's own backup.
enum AccountDeletion {
    enum Failure: LocalizedError {
        case backendSignInNeeded(String)
        case privyNotConfigured
        /// An Email & Password account's email sign-in at Privy couldn't be deleted; nothing was deleted yet (SB-7).
        case emailSignInNotDeleted(String)

        /// The failure in the app's language; `why` is already in it (the app's text, or a server's known message).
        var errorDescription: String? {
            switch self {
            case .backendSignInNeeded(let why):
                return tr("The server verifies it is your wallet before deleting anything, and that sign-in didn't complete: \(why)")
            case .privyNotConfigured:
                return tr("Your DyorHQ data was deleted and this iPhone is signed out, but the sign-in account (Privy) could not be: deletion isn't enabled on the server yet. Contact support to finish.")
            case .emailSignInNotDeleted(let why):
                return tr("Nothing was deleted: removing the email sign-in DyorHQ created at Privy didn't work (\(why)). Try again in a few minutes, or contact \(SupportLinks.supportEmail).")
            }
        }
    }

    /// Runs the whole deletion. Server data first (authorized by the wallet's own signature), then the Privy
    /// account, then this device. A failure before the server data is deleted throws with nothing changed, so a retry
    /// is safe. Once it is deleted, this device signs out whatever happens next, so no later launch can recreate the
    /// profile (security audit 2026-09-26, RI-8); a Privy account that couldn't be deleted is reported afterwards
    /// (`Session.deletionNotice`). A passkey account goes through `deletePasskeyAccount`, which also removes the passkey.
    /// On Stellar the first thing deleted, for either, is the account's public Stellar profile (`deleteStellarProfile`);
    /// one DyorHQ's Stellar service refused for good to delete is reported afterwards too (`stellarProfileNotice`).
    /// The server data, and the sign-in that authorizes its deletion, are only for an account with a social identity
    /// (`hasSocialIdentity`). An account made from a Stellar key has none and is asked for no signature: its public
    /// Stellar profile goes first all the same, then this device.
    @MainActor
    static func run(session: Session, social: SocialSession, env: AppEnvironment) async throws {
        guard let account = session.account else { return }
        if account.method == .meraPasskey {
            try await deletePasskeyAccount(shown: account.address, session: session, social: social, env: env)
            return
        }
        let wallet = account.address.checksummed.lowercased()
        var notice: String?
        // Reported after `notice`: on Stellar, the account's public Stellar profile when it couldn't be deleted.
        var stellarNote: String?

        if account.canSign {
            // The social step: the sign-in to DyorHQ's social backend before anything is deleted, then the account's rows
            // there, its profile picture and its Privy account. Only for an account with a social identity
            // (`hasSocialIdentity`). An account made from a Stellar key (a Stellar recovery phrase or an S… secret key)
            // has no wallet that could sign that sign-in, and nothing of theirs is there: no sign-in is asked for and
            // nothing is deleted there. Its public Stellar profile, this iPhone's keys, its saved session and its notes
            // go all the same.
            let socialStep = hasSocialIdentity(account)
            var privyToken: String?
            if socialStep {
                // Profile work still running — a stored token's restore, a sign-in's follow-up — is waited out before and
                // after the sign-in, so a late upsert can't recreate a row deleted below (RS-8).
                await social.settle()
                if !social.isSignedIn { await social.signIn(session: session) }
                guard social.isSignedIn else { throw Failure.backendSignInNeeded(social.error ?? tr("the signature was cancelled")) }
                await social.settle()
                // A Privy login's token, fetched fresh before anything is deleted: delete-account takes only one issued in
                // the last 15 minutes, and a failure here leaves everything as it was.
                privyToken = try await session.privyAccessToken(fresh: true)
            }
            #if STELLAR_LITE
            // The account's public Stellar profile first: a transient failure stops here with nothing deleted. A refusal
            // for good lets the deletion go on, and the screen it ends on says the profile stays.
            let stellarProfile = try await deleteStellarProfile(StellarLiveSession.session(owner: account.address), account: account,
                                                                setUpHere: StellarSessions.isSetUp(account))
            stellarNote = stellarProfileNotice(stellarProfile)
            #endif
            if socialStep {
                if account.method == .emailPassword { notice = try await deleteEmailSignIn(social: social) }
                try await deleteServerRows(wallet: wallet, social: social)
                if let privyToken {
                    do {
                        _ = try await social.client.invoke(function: "delete-account", bearer: privyToken)
                    } catch SupabaseError.http(let code, let body) where code == 500 && body.contains("PRIVY_APP_SECRET") { // not localized: the server's words
                        notice = Failure.privyNotConfigured.localizedDescription
                    } catch {
                        let method = account.method.title
                        notice = tr("Your DyorHQ data was deleted and this iPhone is signed out, but your \(method) sign-in account at Privy wasn't deleted (\(describe(error))). To finish, sign in with \(method) again and delete the account once more, or contact \(SupportLinks.supportEmail).")
                    }
                }
                social.signOut()
            }
        }

        env.perplTrading.forget(address: account.address)
        NotificationHub.shared.clear()
        // Before the erase: a venue list save after it would turn App Lock's default off for the next launch (R4).
        env.venueList.stop()
        // The wallet's history on disk, what was built from it, and whatever a round under way reads after this — what the
        // server's history added with it, and the day of its spot check and its distrust (`ServerHistorySync.forget`). The
        // history's rounds stop first: none starts after the erase, nor keeps the reference beside the scans, while the
        // sign-out below waits on Privy.
        env.history.start(env: env, wallet: nil)
        await env.walletHistory.forget(wallet: account.address)
        await env.serverHistory?.forget(wallet: account.address)
        await session.eraseLocalData()
        session.deletionNotice = deletionNotice(notice, stellarNote)
    }

    /// What the screen a deletion ends on says (`Session.deletionNotice`, `DeletionNoticeView`): each thing left to do,
    /// in order, as a paragraph of its own; nil when nothing is.
    static func deletionNotice(_ parts: String?...) -> String? {
        let left = parts.compactMap { $0 }
        return left.isEmpty ? nil : left.joined(separator: "\n\n")
    }

    /// Whether `account` has a social identity: data on DyorHQ's social backend (the profile row and everything filed
    /// under it, its posts, follows, alerts and device tokens, and its profile picture), which the deletion signs in to
    /// delete (`run`'s social step). That backend files everything under an EVM wallet, and only once that wallet has
    /// signed its sign-in (`SocialSession`), so an account has data there only when its id is an EVM wallet it signs for
    /// (`Session.wallet`):
    /// - Apple, Google, email code and Privy passkey: Privy's embedded wallet (`Session.adopt`);
    /// - Email & Password: the wallet derived from the email and password, its key kept on this iPhone;
    /// - a wallet imported on Monad from its recovery phrase or private key (`ImportWalletView`): its key, kept on this
    ///   iPhone;
    /// - a DyorHQ passkey: the wallet the passkey derives (its deletion is `deletePasskeyAccount`, where the session the
    ///   deletion's passkey prompt opens signs that sign-in).
    ///
    /// None for a watched address, which signs nothing (its deletion only forgets it on this iPhone), nor for an account
    /// made from a Stellar key, a Stellar recovery phrase or an S… secret key (`StellarOnlyStore.isStellarOnly`): its id
    /// is made from its Stellar address and is no wallet anyone holds a key for, so no sign-in to that backend was ever
    /// signed for it, and nothing of theirs is there.
    static func hasSocialIdentity(_ account: Session.Account) -> Bool {
        guard account.canSign else { return false }
        #if STELLAR_LITE
        if StellarOnlyStore.isStellarOnly(account) { return false }
        #endif
        return true
    }

    /// An Email & Password account's email sign-in at Privy (SB-7): its sign-up verified the email with a Privy one-time
    /// code, which created a Privy user, and the app keeps no Privy session to delete it with. delete-account deletes it
    /// by the email this wallet is bound to, authorised by the wallet's own backend session, so this runs before the
    /// binding is deleted. The server keeps the Privy user when it is also another way into DyorHQ. A failure of the
    /// request (the session, a limit, an outage) stops the deletion with nothing deleted. Two answers go on with it:
    /// no binding for this wallet (409) — the email was moved to another wallet (a reset, a sign-up elsewhere, Replace
    /// Wallet), whose Privy user this wallet must not delete, or a retry after the binding went — and a server without
    /// Privy deletion set up, which is reported afterwards like the Privy-login path (the returned notice). A
    /// delete-account from before this path (it reads every bearer as a Privy token and refuses it) can't do it at all,
    /// so it is skipped there, as before.
    @MainActor
    private static func deleteEmailSignIn(social: SocialSession) async throws -> String? {
        guard let token = await social.client.currentSession?.accessToken else { throw SupabaseError.notSignedIn }
        do {
            _ = try await social.client.invoke(function: "delete-account", bearer: token, body: Data(#"{"method":"email-password"}"#.utf8))
        } catch SupabaseError.http(401, let body) where body.contains("invalid Privy access token") { // not localized: the server's words
            return nil // the delete-account from before this path
        } catch SupabaseError.http(409, let body) where serverError(body) == "no email binding" { // not localized: the server's words
            return nil
        } catch SupabaseError.http(500, let body) where body.contains("PRIVY_APP_SECRET") { // not localized: the server's words
            return Failure.privyNotConfigured.localizedDescription
        } catch SupabaseError.http(let code, let body) {
            // A reason the app knows reads in the app's language; any other as the server wrote it.
            throw Failure.emailSignInNotDeleted(serverError(body).map(EdgeFunctionError.deleteAccount) ?? tr("error \(String(code))"))
        }
        return nil
    }

    /// The `error` field of an Edge Function's JSON answer.
    private static func serverError(_ body: String) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])?["error"] as? String
    }

    /// What Delete Account says when the deletion stopped with `error`: nil when a prompt was only closed (nothing was
    /// deleted, and the form stays as it was), else the words to show under the button.
    ///
    /// A passkey account's server step runs inside `Mera.AccountDeletion.run`, which wraps whatever stopped it in
    /// `ServerDataNotDeleted` with words of its own. The error under it is looked at first: a prompt closed there (the
    /// Stellar sign-in's passkey, when the account's public Stellar profile is deleted first) is a cancellation as it is
    /// for every other account, and the Stellar profile's own words (`StellarProfileNotDeleted`: no connection, or try
    /// again in a few minutes) show as they do for every other account. Any other server failure keeps Mera's words.
    static func failureMessage(_ error: Error) -> String? {
        let cause = (error as? Mera.AccountDeletion.ServerDataNotDeleted)?.underlying ?? error
        if isCancellation(cause) { return nil }
        #if STELLAR_LITE
        if cause is StellarProfileNotDeleted { return describe(cause) }
        #endif
        return describe(error)
    }

    /// Whether `error` only means a prompt was closed, or the sign-in it was for ended: `isUserCancellation` (a task
    /// cancelled, the passkey sheet closed), and on Stellar the Stellar session's own `.cancelled` (its passkey prompt
    /// closed, or a sign-in that Sign out of Stellar ended).
    static func isCancellation(_ error: Error) -> Bool {
        if isUserCancellation(error) { return true }
        #if STELLAR_LITE
        if (error as? LiteSession.Failure) == .cancelled { return true }
        #endif
        return false
    }

    /// A passkey (Mera) account's deletion, which removes the passkey too (MERA-PLAN §8), in the order
    /// `Mera.AccountDeletion.run` fixes:
    ///
    /// 1. A forced pinned ceremony, even while a session is live (`MeraSession.stepUp`), that must derive `address` —
    ///    the one on screen. Its credential ID is kept in memory: the erase below clears `MeraCredentialStore`. The
    ///    session it opens signs the backend sign-in.
    /// 2. The server rows. A failure stops here with "Nothing on this phone was changed": no signal, no erase.
    /// 3. The signal to the passkey provider, for `Mera.relyingParty` and that credential ID.
    /// 4. This device, erased.
    ///
    /// Then the "Account deleted." screen, which RootView shows once the account is signed out
    /// (`Session.passkeyDeletion`), with what the server step left to do (`Session.deletionNotice`): on Stellar, a public
    /// Stellar profile DyorHQ's Stellar service refused for good to delete (`stellarProfileNotice`).
    @MainActor
    static func deletePasskeyAccount(shown address: Address, session: Session, social: SocialSession, env: AppEnvironment) async throws {
        var stellarNote: String?
        let outcome = try await Mera.AccountDeletion.run(
            account: address,
            confirm: {
                let approval = try await session.mera.stepUp(expecting: address)
                return Mera.AccountDeletion.Confirmation(credentialID: approval.credentialID, address: approval.address)
            },
            deleteServerData: {
                stellarNote = try await deletePasskeyServerRows(address: address, session: session, social: social)
            },
            signal: session.mera.signal,
            eraseLocalData: { await eraseThisDevice(address: address, session: session, social: social, env: env) })
        session.deletionNotice = stellarNote
        session.passkeyDeletion = Mera.AccountDeletion.Done(outcome: outcome)
    }

    /// This device's copy of an account, gone: the backend session closed, Perpl's token and socket dropped, the
    /// notification center cleared, the venue list's reading and the history's rounds stopped (nothing they save may
    /// follow the erase, R4), then `Session.eraseLocalData`. Nothing on the server is deleted and nothing is reported to
    /// the passkey provider. A passkey account's deletion does both first; "Forget This Device" (`ProfileView`) is only
    /// this, so the passkey keeps the account and "I already have a passkey" brings it back.
    @MainActor
    static func eraseThisDevice(address: Address, session: Session, social: SocialSession, env: AppEnvironment) async {
        social.signOut()
        env.perplTrading.forget(address: address)
        NotificationHub.shared.clear()
        env.venueList.stop()
        // The history's rounds stop before its store is erased: none starts after it, nor writes beside the scans. The
        // server's history's spot check and distrust for the wallet go with it.
        env.history.start(env: env, wallet: nil)
        await env.walletHistory.forget(wallet: address)
        await env.serverHistory?.forget(wallet: address)
        await session.eraseLocalData()
    }

    /// The server half for a passkey account. The backend sign-in, when one is needed, is signed prompt-free by the
    /// session the deletion's ceremony just opened (`Session.backgroundWallet`): never a second prompt. Profile work
    /// still running (a new account's background follow-up, a restore) is waited out first, so it can't recreate the
    /// profile row after it is deleted. Returns what the deletion's last screen says besides: on Stellar, that the
    /// account's public Stellar profile stays (`stellarProfileNotice`); nil when nothing is left.
    @MainActor
    private static func deletePasskeyServerRows(address: Address, session: Session, social: SocialSession) async throws -> String? {
        let wallet = address.checksummed.lowercased()
        await social.settle()
        #if DEBUG && targetEnvironment(simulator)
        // Simulator test mode: a stub account never signs in to the backend (`SocialSession.startSignIn`), so it has no
        // rows there to delete. Skipped quietly, and the deletion goes on to the signal and the erase.
        if session.mera.isStub, !social.isSignedIn { return nil }
        #endif
        if !social.isSignedIn, let signer = session.backgroundWallet {
            await social.signIn(address: address, wallet: signer)
        }
        guard social.isSignedIn, await social.client.signedInWallet?.lowercased() == wallet else {
            throw Failure.backendSignInNeeded(social.error ?? tr("the passkey session ended before it could sign"))
        }
        await social.settle()
        var stellarNote: String?
        #if STELLAR_LITE
        // The account's public Stellar profile first: a transient failure stops here with nothing deleted. A refusal for
        // good lets the deletion go on, and the screen it ends on says the profile stays.
        let stellarProfile = try await deleteStellarProfile(StellarLiveSession.session(owner: address), account: session.account,
                                                            setUpHere: session.account.map { StellarSessions.isSetUp($0) } ?? false)
        stellarNote = stellarProfileNotice(stellarProfile)
        #endif
        try await deleteServerRows(wallet: wallet, social: social)
        return stellarNote
    }

    /// The wallet's server data, in this order, for every account type. The profile row goes last, so once it is gone
    /// every row is (RI-8): a failure before it leaves the profile, and a retry deletes the rest again (each delete of a
    /// row already gone is a no-op, and the email sign-in step reads the missing binding as nothing to delete).
    @MainActor
    private static func deleteServerRows(wallet: String, social: SocialSession) async throws {
        try await social.client.deleteObjects(bucket: "avatars", prefix: wallet)
        // The email → wallet binding has NO FK to profiles, so it doesn't cascade. Delete it explicitly: an
        // email+password wallet is deterministic, so leaving the binding would let the same credentials log back
        // in through the gate (email_account_matches) after "deletion". Owner-scoped DELETE (migration 17) only
        // touches this wallet's own row; other account types simply have no row here.
        try await social.client.delete("email_accounts", query: [URLQueryItem(name: "wallet", value: "eq.\(wallet)")])
        // The profile row is the root: every other table references it with ON DELETE CASCADE.
        try await social.client.delete("profiles", query: [URLQueryItem(name: "wallet", value: "eq.\(wallet)")])
    }
}

extension AccountDeletion {
    /// What Delete Account says of the account's public Stellar profile (`stellarProfileLine`).
    enum StellarProfileLine: Equatable {
        /// Listed under What is deleted: this iPhone reaches the profile, and the deletion asks DyorHQ's Stellar service
        /// to delete it first (`deleteStellarProfile`).
        case deleted
        /// Said under the list instead: this iPhone can't reach the profile, so the deletion goes on without it, and
        /// DyorHQ support can remove it on request (`stellarProfileUnreachable`).
        case unreachable
    }

    /// What Delete Account says (`deleteAccountLines`): the lines under What is deleted, the paragraphs under them and
    /// the words under the button, so the screen promises only what the deletion (`run`) does for the account.
    struct DeleteAccountLines: Equatable {
        /// A line under What is deleted.
        enum Item: Hashable {
            /// The account's profile on DyorHQ's social backend, with its posts, comments, follows and reactions.
            case socialProfile
            /// Its alerts, watchlists and referral codes there.
            case alerts
            /// Its notification history there, and this device's push registration.
            case notifications
            /// A Privy login's sign-in account at Privy (Apple, Google, email code, Privy passkey), with its embedded wallet.
            case privyAccount
            /// The Privy account that verified an Email & Password account's email.
            case privyEmailAccount
            /// A DyorHQ passkey account's passkey, which its passkey app is asked to remove.
            case passkeyRemoved
            /// Every key, session and cache stored on this device.
            case thisDevice
            /// The account's public Stellar profile, where this iPhone reaches it (`StellarProfileLine.deleted`).
            case stellarProfile
            /// An account made from a Stellar key: every key on this iPhone, its Stellar key among them.
            case keysOnThisIPhone
            /// An account made from a Stellar key: its saved session, and the balances, settings and caches kept here.
            case savedSession
            /// An account made from a Stellar key: its sign-in on this iPhone, which ends.
            case signIn
        }

        /// A paragraph under the list.
        enum Note: Hashable {
            /// The public Stellar profile this iPhone can't reach stays, and who can remove it (`StellarProfileLine.unreachable`).
            case stellarProfileUnreachable
            /// What the account made stays on the Monad blockchain: only in a build without Stellar (`deleteAccountLines`).
            case monadStays
            /// What the account made stays on the Stellar network, and the images published for the coins it launched stay
            /// online: every account on Stellar, whatever it signs in with.
            case stellarStays
            /// An account made from a Stellar key: what the Monad version of DyorHQ holds isn't part of it, and the deletion
            /// doesn't touch it (a recovery phrase once used on Monad too leaves those posts as they are).
            case monadVersionUnaffected
        }

        /// The words under the delete button.
        enum Footer: Equatable {
            /// The server asks the wallet for one signature, then deletes everything.
            case walletSignature
            /// A DyorHQ passkey account's: its passkey prompt, its data on the server, then the passkey and this phone.
            case passkeyPrompt
            /// A watched address's: only this device forgets it.
            case watchedAddress
            /// An account made from a Stellar key whose public Stellar profile this iPhone reaches: the profile first,
            /// then everything on this iPhone, and the sign-out.
            case stellarProfileThenThisIPhone
            /// An account made from a Stellar key whose public Stellar profile this iPhone can't reach: everything on this
            /// iPhone, and the sign-out.
            case thisIPhone
        }

        let items: [Item]
        let notes: [Note]
        let footer: Footer
    }

    /// What Delete Account says for `account`, whose public Stellar profile's line is `stellarProfile`
    /// (`stellarProfileLine`; nil where it says nothing of it), on the conditions `run` goes by:
    /// - an account with a social identity (`hasSocialIdentity`; a DyorHQ passkey account always, as `run` routes it), and
    ///   a watched address, as Delete Account has always said for them: their data on DyorHQ's social backend, the
    ///   sign-in account (at Privy, or the passkey), the public Stellar profile where it is deleted and everything on this
    ///   device; what stays on the Stellar network (on the Monad blockchain only in a build without Stellar); and under the
    ///   button, the wallet's one signature (the passkey's prompt, or only this device for a watched address);
    /// - an account made from a Stellar key (it signs, but has no social identity), whose deletion asks for no signature
    ///   and asks that backend nothing: only its public Stellar profile where it is deleted, the keys on this iPhone, its
    ///   saved session and what this iPhone kept, and its sign-in here; what stays on the Stellar network, and that what
    ///   the Monad version of DyorHQ holds isn't part of the account and isn't affected; and under the button, the profile
    ///   first where it is deleted, then everything on this iPhone.
    /// Where this iPhone can't reach the profile, either says so under the list (`stellarProfileUnreachable`).
    static func deleteAccountLines(account: Session.Account?, stellarProfile: StellarProfileLine?) -> DeleteAccountLines {
        let profile: [DeleteAccountLines.Item] = stellarProfile == .deleted ? [.stellarProfile] : []
        let unreachable: [DeleteAccountLines.Note] = stellarProfile == .unreachable ? [.stellarProfileUnreachable] : []
        let method = account?.method ?? .watchOnly
        if let account, method != .meraPasskey, account.canSign, !hasSocialIdentity(account) {
            return DeleteAccountLines(items: profile + [.keysOnThisIPhone, .savedSession, .signIn],
                                      notes: unreachable + [.stellarStays, .monadVersionUnaffected],
                                      footer: stellarProfile == .deleted ? .stellarProfileThenThisIPhone : .thisIPhone)
        }
        var items: [DeleteAccountLines.Item] = [.socialProfile, .alerts, .notifications]
        if [.apple, .google, .email, .passkey].contains(method) { items.append(.privyAccount) }
        if method == .emailPassword { items.append(.privyEmailAccount) }
        if method == .meraPasskey { items.append(.passkeyRemoved) }
        let footer: DeleteAccountLines.Footer = method == .meraPasskey ? .passkeyPrompt : account?.canSign == true ? .walletSignature : .watchedAddress
        #if STELLAR_LITE
        // On Stellar what any account made stays on the Stellar network: nothing on Monad, and no Moments.
        let stays = DeleteAccountLines.Note.stellarStays
        #else
        let stays = DeleteAccountLines.Note.monadStays
        #endif
        return DeleteAccountLines(items: items + profile + [.thisDevice], notes: unreachable + [stays], footer: footer)
    }
}

extension AccountDeletion {
    /// Where a DyorHQ passkey account's Move Funds Out goes (`PasskeyWallet`).
    enum MoveFundsOut: Equatable {
        /// Stellar's Send sheet (`StellarSendSheet`, with its review and confirm), as Profile › Send opens it.
        case stellarSend
        /// Monad's Send sheet (`SendSheet`): only in a build without Stellar.
        case monadSend
        /// Nowhere: on Stellar, an account whose Stellar address this iPhone doesn't have yet. Delete Account says so and
        /// offers no send; it never falls back to Monad's.
        case unavailable
    }

    /// What a DyorHQ passkey account's Delete Account leads with (`DeleteAccountView`): the address it shows, whole, and
    /// where Move Funds Out goes (`passkeyWallet`).
    struct PasskeyWallet: Equatable {
        /// On Stellar, the account's Stellar wallet (G…), the address Profile shows, and nil before this iPhone has it. In a
        /// build without Stellar, the wallet's 0x… address.
        let address: String?
        let moveFundsOut: MoveFundsOut
    }

    #if STELLAR_LITE
    /// A DyorHQ passkey account's wallet in Delete Account on Stellar: the account's Stellar wallet (G…), found as Profile
    /// finds it (`Session.Account.stellar`, else `StellarAccountID.wallet(of:session:)`: its Stellar session's, else the
    /// one this iPhone stored for it), never the 0x… wallet its passkey derives too; Move Funds Out opens Stellar's Send.
    /// Before this iPhone has the address, no address and no send: never Monad's.
    @MainActor
    static func passkeyWallet(account: Session.Account, stellarSession: LiteSession?) -> PasskeyWallet {
        let own = account.stellar.flatMap { StellarAccountID($0) }
        guard let wallet = own ?? StellarAccountID.wallet(of: account.address, session: stellarSession) else {
            return PasskeyWallet(address: nil, moveFundsOut: .unavailable)
        }
        return PasskeyWallet(address: wallet.checksummed, moveFundsOut: .stellarSend)
    }
    #else
    /// A DyorHQ passkey account's wallet in Delete Account in a build without Stellar: its 0x… address, and Monad's Send.
    static func passkeyWallet(account: Session.Account) -> PasskeyWallet {
        PasskeyWallet(address: account.address.checksummed, moveFundsOut: .monadSend)
    }
    #endif
}

#if STELLAR_LITE

extension AccountDeletion {
    /// The deletion stopped before anything was deleted: the account's public Stellar profile couldn't be deleted just
    /// now, for a reason a moment's wait can fix. Every other failure lets the deletion go on (`stellarProfileStop`).
    struct StellarProfileNotDeleted: LocalizedError, Equatable {
        enum Reason: Equatable {
            /// This iPhone couldn't reach DyorHQ's Stellar service: no connection, or a request that timed out.
            case connection
            /// DyorHQ's Stellar service couldn't answer just now: a server error (5xx) or too many requests (429).
            case busy
        }

        let reason: Reason

        static let connection = StellarProfileNotDeleted(reason: .connection)
        static let busy = StellarProfileNotDeleted(reason: .busy)

        var errorDescription: String? {
            switch reason {
            case .connection:
                return liteTr(LocalizedStringResource("Nothing was deleted: your Stellar profile couldn't be deleted because there's no connection. Check your network, then try again.", table: "StellarProfile", comment: "Delete Account on Stellar: the deletion stopped before anything was deleted, because this iPhone couldn't reach DyorHQ's Stellar service (offline, or the request timed out) to delete the account's public Stellar profile (its handle and photo) first. Stellar is never translated"))
            case .busy:
                return liteTr(LocalizedStringResource("Nothing was deleted: DyorHQ couldn't delete your Stellar profile just now. Wait a few minutes, then try again.", table: "StellarProfile", comment: "Delete Account on Stellar: the deletion stopped before anything was deleted, because DyorHQ's Stellar service couldn't delete the account's public Stellar profile (its handle and photo) just now: it is busy or briefly down. DyorHQ and Stellar are never translated"))
            }
        }
    }

    /// The public Stellar profile of `account` on DyorHQ's Stellar service (its handle, its photo, the reports it made
    /// and the accounts it blocked), deleted before anything else of the account goes (`ProfileStore.deleteProfile`,
    /// through the account's Stellar session `lite`). Deleting the account is never blocked by it: only a failure a
    /// moment's wait can fix stops the deletion, and everything else lets it go on.
    ///
    /// - Skipped, asking nothing: a watched address, whose profile is its owner's and never this account's, and an
    ///   account with no Stellar address on this iPhone, which never used Stellar here.
    /// - Skipped too, and the deletion goes on, when this iPhone can't reach the profile, which Delete Account says
    ///   beforehand (`StellarProfileLine.unreachable`): no Stellar session kept for the account, a key that can't sign
    ///   here, or an account not set up on this iPhone (`setUpHere`; the store through which the profile is reached is
    ///   made only there). A session with no store (signed out of Stellar on this iPhone) signs in again first, which
    ///   makes it; no store even after that leaves the profile as it is (`.notRemoved`).
    /// - A definitive answer lets the deletion go on, since asking again would get the same one, and there is nothing
    ///   more to do from this iPhone: a server without profiles (`.removed`, as `ProfileStore.deleteProfile` counts it
    ///   done) or a profile already gone (any other 404, `.notThere`); and, leaving the profile as it is (`.notRemoved`,
    ///   which the screen the deletion ends on says: `stellarProfileNotice`), the session refused (401, `notSignedIn`),
    ///   access to Stellar turned off for the account (403 `access_revoked`, or any other 403), or any other refusal
    ///   (4xx).
    /// - Only a transient failure stops the deletion, with nothing deleted and words that end in trying again
    ///   (`StellarProfileNotDeleted`): no connection or a request that timed out, a server error (5xx), or too many
    ///   requests (429), from DyorHQ's Stellar service or from Privy, which a Privy account's silent sign-in goes
    ///   through (`transientStop`).
    /// - A passkey prompt closed (or the sign-in it was for ended) stops the deletion as itself, and the form stays as
    ///   it was.
    @discardableResult
    @MainActor
    static func deleteStellarProfile(_ lite: LiteSession?, account: Session.Account?, setUpHere: Bool) async throws -> StellarProfileDeletion {
        guard let lite, stellarProfileLine(account: account, lite: lite, setUpHere: setUpHere) == .deleted else { return .skipped }
        do {
            if lite.profiles == nil { try await lite.signIn() }
            guard let profiles = lite.profiles else { return .notRemoved }
            try await profiles.deleteProfile()
            return .removed
        } catch {
            if let stop = stellarProfileStop(error) { throw stop }
            if case LiteAPIError.server(404, _, _, _) = error { return .notThere }
            return .notRemoved
        }
    }

    /// What became of the account's public Stellar profile when the account was deleted (`deleteStellarProfile`).
    enum StellarProfileDeletion: Equatable {
        /// Not asked for: a watched address or an account that never used Stellar here (no profile of its own here),
        /// or a profile this iPhone can't reach, which Delete Account says beforehand (`StellarProfileLine.unreachable`).
        case skipped
        /// Deleted (or a server without profiles, which has nothing to delete).
        case removed
        /// DyorHQ's Stellar service had no profile to delete (404).
        case notThere
        /// Left as it is, and the deletion went on: DyorHQ's Stellar service refused for good (401, any 403, any other
        /// 4xx), or something a wait can't fix stood in the way (no store even after signing in, a key that can't sign
        /// here). Only DyorHQ support can remove it now.
        case notRemoved
    }

    /// What the screen a deletion ends on says of the account's public Stellar profile, from `deleteStellarProfile`'s
    /// answer: that it stays, and who can remove it, when it couldn't be deleted (`.notRemoved`); nil when it was
    /// deleted, there was none to delete, or it wasn't asked for.
    static func stellarProfileNotice(_ deletion: StellarProfileDeletion) -> String? {
        deletion == .notRemoved ? liteTr(stellarProfileNotRemoved) : nil
    }

    /// The words for a public Stellar profile the deletion couldn't delete (`stellarProfileNotice`).
    static var stellarProfileNotRemoved: LocalizedStringResource {
        LocalizedStringResource("DyorHQ couldn't remove your public Stellar profile. Contact support at \(SupportLinks.supportEmail) to have it removed.", table: "StellarProfile", comment: "Shown once the account is deleted, on the screen the deletion ends on, when DyorHQ's Stellar service refused to delete the account's public profile (its @handle and photo): the rest of the account was deleted, but the profile stays until DyorHQ's support team removes it. %@ is the support email address, shown as it is. DyorHQ and Stellar are never translated")
    }

    /// Which line Delete Account shows for the public Stellar profile of `account`, on the conditions
    /// `deleteStellarProfile` deletes it on, so the list never promises what the deletion won't do:
    /// - none for a watched address, whose profile is its owner's, or an account with no Stellar address on this
    ///   iPhone, which never used Stellar here;
    /// - `.deleted` where the account's Stellar session (`lite`) can sign and the account is set up on this iPhone
    ///   (`setUpHere`; a session signed out of Stellar here signs in again first);
    /// - `.unreachable` otherwise: no Stellar session kept for the account, a key that can't sign here, or an account
    ///   not set up on this iPhone.
    @MainActor
    static func stellarProfileLine(account: Session.Account?, lite: LiteSession?, setUpHere: Bool) -> StellarProfileLine? {
        guard let account, account.canSign, account.stellar != nil else { return nil }
        guard let lite, lite.canSign, setUpHere else { return .unreachable }
        return .deleted
    }

    /// Delete Account's words, under What is deleted, for a public Stellar profile this iPhone can't reach
    /// (`StellarProfileLine.unreachable`): it isn't deleted from here, and DyorHQ support can remove it.
    static var stellarProfileUnreachable: LocalizedStringResource {
        LocalizedStringResource("This iPhone can't reach your public Stellar profile (its handle and photo), so it isn't deleted with your account. DyorHQ support can remove it: contact \(SupportLinks.supportEmail).", table: "StellarProfile", comment: "Delete Account on Stellar, under What is deleted, when this iPhone can't reach the account's public profile on DyorHQ's Stellar service (Stellar isn't set up or signed in for the account on this iPhone): the profile (its @handle and photo) stays after the deletion, and DyorHQ's support team can remove it on request. %@ is the support email address, shown as it is. DyorHQ and Stellar are never translated")
    }

    /// Delete Account's words under What is deleted for every account on Stellar, whatever it signs in with
    /// (`DeleteAccountLines.Note.stellarStays`): what it did on Stellar stays there, and the images published for the
    /// coins it launched (public, write-once uploads the deletion doesn't remove) stay online.
    static var stellarNetworkStays: LocalizedStringResource {
        LocalizedStringResource("Transactions you made and coins you launched stay on the Stellar network — nothing can remove them — and images you published for those coins stay online because the coins point to them.", table: "StellarProfile", comment: "Delete Account, under What is deleted, for every account (whatever it signs in with, and a watched address): the transactions it made and the coins it launched are on the Stellar network, which nothing can change, so they stay after the account is deleted; and the image chosen for each coin it launched stays online, because the coin links to it. Stellar is never translated")
    }

    /// Delete Account's words under What is deleted for an account made from a Stellar key
    /// (`DeleteAccountLines.Note.monadVersionUnaffected`): what the Monad version of DyorHQ holds (a recovery phrase once
    /// used there too, and the posts made with it) isn't part of this account, and its deletion doesn't touch it.
    static var monadVersionUnaffected: LocalizedStringResource {
        LocalizedStringResource("Anything from the Monad version of DyorHQ isn't part of this account and isn't affected.", table: "StellarProfile", comment: "Delete Account, under What is deleted, for an account made from a Stellar key (a Stellar secret key or recovery phrase): what the user has in the earlier, Monad version of DyorHQ (its profile and posts, even when the same recovery phrase was used there) is separate from this account, and deleting this account leaves it as it is. DyorHQ and Monad are never translated")
    }

    /// Delete Account's words under the button for an account made from a Stellar key whose public Stellar profile this
    /// iPhone reaches (`DeleteAccountLines.Footer.stellarProfileThenThisIPhone`): no signature, the profile first, then
    /// this iPhone.
    static var stellarKeyDeletionProfileFirst: LocalizedStringResource {
        LocalizedStringResource("Your public Stellar profile is deleted first, then everything on this iPhone, and you're signed out. This cannot be undone.", table: "StellarProfile", comment: "Delete Account, under the delete button, for an account made from a Stellar key (a Stellar secret key or recovery phrase): the deletion first deletes the account's public profile on DyorHQ's Stellar service (its @handle and photo), then everything kept on this iPhone for the account, then signs out. Stellar is never translated")
    }

    /// Delete Account's words under the button for an account made from a Stellar key whose public Stellar profile this
    /// iPhone can't reach (`DeleteAccountLines.Footer.thisIPhone`): no signature, only this iPhone.
    static var stellarKeyDeletionThisIPhone: LocalizedStringResource {
        LocalizedStringResource("Everything on this iPhone is deleted, and you're signed out. This cannot be undone.", table: "StellarProfile", comment: "Delete Account, under the delete button, for an account made from a Stellar key (a Stellar secret key or recovery phrase) whose public Stellar profile this iPhone can't reach: the deletion deletes everything kept on this iPhone for the account, then signs out")
    }

    /// A DyorHQ passkey account's Delete Account on Stellar, under What could be lost (`DeleteAccountView`): what the
    /// passkey, the wallet's only key, holds. The Monad version's list (MON, Perpl, NFTs and Moments, the bridge) is
    /// only for a build without Stellar.
    static var passkeyStellarWallet: LocalizedStringResource {
        LocalizedStringResource("XLM and tokens in your Stellar wallet", table: "StellarProfile", comment: "Delete Account on Stellar, for an account that signs in with a DyorHQ passkey, under What could be lost: the XLM and tokens in the account's Stellar wallet, whose only key is the passkey the deletion removes (unless its recovery phrase was exported first). Stellar and XLM are never translated")
    }

    /// What could be lost: what the account supplied on Earn (`passkeyStellarWallet`).
    static var passkeyEarnPositions: LocalizedStringResource {
        LocalizedStringResource("Your Earn positions", table: "StellarProfile", comment: "Delete Account on Stellar, for an account that signs in with a DyorHQ passkey, under What could be lost: what the account supplied on the Earn tab (lending on Blend), which only the passkey or its recovery phrase can withdraw")
    }

    /// What could be lost: the wallets the same passkey (its recovery phrase) opens on other networks
    /// (`passkeyStellarWallet`).
    static var passkeyOtherNetworks: LocalizedStringResource {
        LocalizedStringResource("Funds the same passkey holds on other networks", table: "StellarProfile", comment: "Delete Account on Stellar, for an account that signs in with a DyorHQ passkey, under What could be lost: funds in the wallets the same passkey (its recovery phrase) opens on other blockchains, which are lost with it too")
    }

    /// The words under What could be lost on Stellar (`passkeyStellarWallet`): the funds stay where they are, but nothing
    /// can move them without the passkey or its recovery phrase.
    static var passkeyFundsStay: LocalizedStringResource {
        LocalizedStringResource("All of it stays where it is, but without the passkey or the recovery phrase nothing can move it.", table: "StellarProfile", comment: "Delete Account on Stellar, for an account that signs in with a DyorHQ passkey, under the What could be lost list: the funds listed stay on their blockchains after the deletion, but nothing can move them without the passkey or its recovery phrase")
    }

    /// A DyorHQ passkey account's Delete Account on Stellar, in place of its address before this iPhone has the account's
    /// Stellar address (`PasskeyWallet.address` nil): there is no Stellar wallet here to send from, so Move Funds Out isn't
    /// offered.
    static var passkeyNoStellarAddress: LocalizedStringResource {
        LocalizedStringResource("This iPhone doesn't have this account's Stellar address yet, so nothing can be sent from here.", table: "StellarProfile", comment: "Delete Account on Stellar, for an account that signs in with a DyorHQ passkey, where its address would show, when this iPhone doesn't know the account's Stellar address yet: no transfer can be made from this screen, so the button that sends funds out isn't shown. Stellar is never translated")
    }

    /// The words under Export Recovery Phrase and Move Funds Out on Stellar (`passkeyNoStellarAddress`): the recovery
    /// phrase opens the account's Stellar wallet again in DyorHQ through Import a wallet (`Session.importStellar`, a new
    /// imported account with that wallet, not the passkey account itself), or what that wallet holds can be sent out first.
    static var passkeyKeepFunds: LocalizedStringResource {
        LocalizedStringResource("The recovery phrase opens this account's Stellar wallet again in DyorHQ through Import a wallet. Or send what it holds to a wallet you keep.", table: "StellarProfile", comment: "Delete Account on Stellar, for an account that signs in with a DyorHQ passkey, under its two buttons (export the recovery phrase, send funds out): the 24-word recovery phrase opens this account's Stellar wallet again in the DyorHQ app, on its Import a wallet screen (named as that screen's title is translated); it brings back the Stellar wallet, not the passkey account itself. Or the user can send what that Stellar wallet holds to another wallet they control. DyorHQ and Stellar are never translated")
    }

    /// The words under Export Recovery Phrase when Move Funds Out isn't offered (`passkeyNoStellarAddress`): the recovery
    /// phrase opens the account's Stellar wallet again in DyorHQ through Import a wallet (`passkeyKeepFunds`).
    static var passkeyPhraseRestores: LocalizedStringResource {
        LocalizedStringResource("The recovery phrase opens this account's Stellar wallet again in DyorHQ through Import a wallet.", table: "StellarProfile", comment: "Delete Account on Stellar, for an account that signs in with a DyorHQ passkey whose Stellar address this iPhone doesn't know yet, under the button that exports the recovery phrase: the 24-word recovery phrase opens this account's Stellar wallet again in the DyorHQ app, on its Import a wallet screen (named as that screen's title is translated); it brings back the Stellar wallet, not the passkey account itself. DyorHQ and Stellar are never translated")
    }

    /// What stops the deletion when deleting the Stellar profile failed with `error`: the cancellation itself for a
    /// passkey prompt closed (`isCancellation`: `isUserCancellation`, or the Stellar sign-in's own `.cancelled`);
    /// `StellarProfileNotDeleted` for a failure a moment's wait can fix (`transientStop`: no connection, a timeout, 5xx,
    /// 429, from DyorHQ's Stellar service or from Privy on the way); nil, and the deletion goes on, for every definitive
    /// answer (401, any 403, any 404, any other 4xx, a key that can't sign here, an answer this build can't read).
    static func stellarProfileStop(_ error: Error) -> Error? {
        if isCancellation(error) { return error }
        return transientStop(error)
    }

    /// `StellarProfileNotDeleted` when `error` is a failure a moment's wait can fix, else nil:
    /// - from DyorHQ's Stellar service: no connection (`LiteAPIError.transport`, the session's `.offline`), a server
    ///   error or too many requests (5xx or 429, the session's `.rateLimited`);
    /// - from Privy, which a Privy account's silent Stellar sign-in (Apple, Google, email, Privy passkey) signs through:
    ///   Privy's wallet API unreachable (`PrivyAPIError.transport`) or answering 429 or 5xx (`.unavailable`); the Privy
    ///   SDK behind it (the access token's refresh, the authorization signature) answering 429 or 5xx (`ApiError`), or
    ///   its wallet call timing out;
    /// - URL loading's own errors (a timeout, a lost connection).
    /// An error wrapped in another (the Privy SDK's authentication failure, or `NSUnderlyingErrorKey`) is looked
    /// through, a few levels deep.
    private static func transientStop(_ error: Error, depth: Int = 0) -> StellarProfileNotDeleted? {
        switch error {
        case LiteAPIError.transport, LiteSession.Failure.offline, PrivyAPIError.transport:
            return .connection
        case let LiteAPIError.server(status, _, _, _) where isBusy(status):
            return .busy
        case LiteSession.Failure.rateLimited, PrivyAPIError.unavailable:
            return .busy
        case let PrivySDK.ApiError.apiError(status, _, _) where isBusy(status):
            return .busy
        case let PrivySDK.ApiError.networkError(status, _) where isBusy(status):
            return .busy
        default:
            break
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return .connection }
        guard depth < 8 else { return nil }
        if let privy = error as? PrivyError {
            switch privy.errorCode {
            case .embeddedWalletFailure(reason: .timeout):
                return .connection
            case .authenticationFailure(reason: .failureDuringAuthentication(let underlying)):
                return transientStop(underlying, depth: depth + 1)
            default:
                return nil
            }
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error { return transientStop(underlying, depth: depth + 1) }
        return nil
    }

    /// An HTTP status that says to wait: too many requests, or a server error.
    private static func isBusy(_ status: Int) -> Bool {
        status == 429 || (500...599).contains(status)
    }
}
#endif

/// The confirmation sheet: what goes, what stays, the wallet-specific warning, and two deliberate steps
/// (an acknowledgement and typing DELETE) before the destructive button.
///
/// A passkey (Mera) account's version (MERA-PLAN §8) leads with its address and what could be lost, because deleting
/// removes the passkey — the wallet's only key. Its first actions are Export Recovery Phrase and Move Funds Out.
/// Deleting without having exported the phrase here always needs "I understand I may permanently lose these funds"
/// ticked, whatever the balances read. The button is "Delete with Face ID": a forced passkey prompt.
struct DeleteAccountView: View {
    @Environment(Session.self) private var session
    @Environment(SocialSession.self) private var social
    @Environment(AppEnvironment.self) private var env
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @Environment(\.dismiss) private var dismiss
    @State private var acknowledged = false
    @State private var confirmation = ""
    @State private var deleting = false
    @State private var error: String?
    /// A passkey account's recovery phrase was shown and confirmed from this screen (`RecoveryPhraseView`).
    @State private var exported = false
    #if STELLAR_LITE
    /// Move Funds Out on Stellar: Stellar's Send sheet, the one Profile › Send opens (`stellarWalletSheet`).
    @State private var stellarWalletSheet: StellarWalletSheet?
    /// The account's Stellar session, whose wallet Profile shows (`AccountDeletion.passkeyWallet`).
    @Environment(\.stellarSession) private var stellarSession
    #else
    @State private var showSend = false
    #endif

    private var method: Session.Method { session.account?.method ?? .watchOnly }
    private var isPasskey: Bool { method == .meraPasskey }
    private var typedDelete: Bool { confirmation.trimmingCharacters(in: .whitespaces).uppercased() == "DELETE" } // not localized: the word typed
    private var ready: Bool {
        guard typedDelete, !deleting else { return false }
        if isPasskey { return exported || acknowledged }
        return acknowledged || !session.canSign
    }
    #if STELLAR_LITE
    /// What the lists say of the account's public Stellar profile: deleted, or out of this iPhone's reach, on the
    /// conditions the deletion itself goes by (`AccountDeletion.stellarProfileLine`); nil where it says nothing.
    private var stellarProfileLine: AccountDeletion.StellarProfileLine? {
        guard let account = session.account else { return nil }
        return AccountDeletion.stellarProfileLine(account: account, lite: StellarLiveSession.session(owner: account.address),
                                                  setUpHere: StellarSessions.isSetUp(account))
    }
    #endif

    /// What the lists and the words under the button say: only what the deletion does for this account
    /// (`AccountDeletion.deleteAccountLines`). An account made from a Stellar key has nothing on DyorHQ's social backend
    /// and is asked for no signature.
    private var lines: AccountDeletion.DeleteAccountLines {
        #if STELLAR_LITE
        return AccountDeletion.deleteAccountLines(account: session.account, stellarProfile: stellarProfileLine)
        #else
        return AccountDeletion.deleteAccountLines(account: session.account, stellarProfile: nil)
        #endif
    }

    /// What a passkey account's sections lead with (`AccountDeletion.passkeyWallet`): on Stellar the account's Stellar
    /// wallet and Stellar's Send, or neither before this iPhone has its Stellar address.
    private var passkeyWallet: AccountDeletion.PasskeyWallet {
        guard let account = session.account else { return AccountDeletion.PasskeyWallet(address: nil, moveFundsOut: .unavailable) }
        #if STELLAR_LITE
        return AccountDeletion.passkeyWallet(account: account, stellarSession: stellarSession)
        #else
        return AccountDeletion.passkeyWallet(account: account)
        #endif
    }

    /// Opens what Move Funds Out goes to (`AccountDeletion.MoveFundsOut`): Stellar's Send on Stellar, as Profile › Send
    /// opens it; Monad's only in a build without Stellar.
    private func moveFundsOut(_ destination: AccountDeletion.MoveFundsOut) {
        switch destination {
        #if STELLAR_LITE
        case .stellarSend: stellarWalletSheet = .withdraw
        case .monadSend, .unavailable: break
        #else
        case .monadSend: showSend = true
        case .stellarSend, .unavailable: break
        #endif
        }
    }

    var body: some View {
        let lines = self.lines
        NavigationStack {
            List {
                if isPasskey, let address = session.address { passkeySections(address) }

                Section {
                    ForEach(lines.items, id: \.self) { item in
                        switch item {
                        case .socialProfile: Label("Your DyorHQ profile, posts, comments, follows and reactions", systemImage: "person.2")
                        case .alerts: Label("Alerts, watchlists and referral codes", systemImage: "bell.badge")
                        case .notifications: Label("Notification history and this device's push registration", systemImage: "iphone")
                        case .privyAccount: Label("Your \(method.title) sign-in account at Privy, including its embedded wallet", systemImage: "key")
                        case .privyEmailAccount: Label("The Privy account that verified your email, unless it's also another way into DyorHQ", systemImage: "key")
                        case .passkeyRemoved: Label("Your passkey: DyorHQ asks your passkey app to remove it", systemImage: "person.badge.key")
                        case .thisDevice: Label("Every key, session and cache stored on this device", systemImage: "trash")
                        #if STELLAR_LITE
                        // Listed only where the deletion deletes it: this iPhone reaches it (`AccountDeletion.stellarProfileLine`).
                        case .stellarProfile:
                            Label {
                                Text("Your public Stellar profile: its handle and photo, and the reports and blocks you made", tableName: "StellarProfile", comment: "Delete Account on Stellar, under What is deleted: the account's public profile on DyorHQ's Stellar service (its @handle and photo), with the reports it sent and the accounts it blocked. Stellar is never translated")
                            } icon: {
                                Image(systemName: "person.crop.circle")
                            }
                        case .keysOnThisIPhone:
                            Label {
                                Text("Every key stored on this iPhone, your Stellar key included", tableName: "StellarProfile", comment: "Delete Account, under What is deleted, for an account made from a Stellar key (a Stellar secret key or recovery phrase): every key the app stored on this iPhone goes, the account's Stellar key with them. Stellar is never translated")
                            } icon: {
                                Image(systemName: "key")
                            }
                        case .savedSession:
                            Label {
                                Text("Your saved session, and the balances, settings and caches kept on this iPhone", tableName: "StellarProfile", comment: "Delete Account, under What is deleted, for an account made from a Stellar key (a Stellar secret key or recovery phrase): the sign-in this iPhone saved for the account, and what it kept for it (saved balances, settings, caches)")
                            } icon: {
                                Image(systemName: "internaldrive")
                            }
                        case .signIn:
                            Label {
                                Text("Your sign-in on this iPhone: you're signed out", tableName: "StellarProfile", comment: "Delete Account, under What is deleted, for an account made from a Stellar key (a Stellar secret key or recovery phrase): the deletion ends by signing the account out on this iPhone")
                            } icon: {
                                Image(systemName: "rectangle.portrait.and.arrow.right")
                            }
                        #else
                        case .stellarProfile, .keysOnThisIPhone, .savedSession, .signIn: EmptyView()
                        #endif
                        }
                    }
                } header: {
                    Text("What is deleted")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(lines.notes, id: \.self) { note in
                            switch note {
                            #if STELLAR_LITE
                            // In place of the profile's line, where this iPhone can't reach the profile: it stays, and says who can remove it.
                            case .stellarProfileUnreachable: Paragraph(AccountDeletion.stellarProfileUnreachable)
                            case .stellarStays: Paragraph(AccountDeletion.stellarNetworkStays)
                            case .monadVersionUnaffected: Paragraph(AccountDeletion.monadVersionUnaffected)
                            #else
                            case .stellarProfileUnreachable, .stellarStays, .monadVersionUnaffected: EmptyView()
                            #endif
                            case .monadStays: Paragraph("Transactions, tokens and Moments you created stay on the Monad blockchain — nothing can remove them — and images you published for coins or Moments stay online because those tokens point to them.")
                            }
                        }
                        LearnMoreLink(.exportSignOutDelete)
                    }
                }

                if method == .apple {
                    Section {
                        // Apple's fallback when the app can't revoke the Sign in with Apple token itself (TN3194); the
                        // steps are Apple's own (support.apple.com/102571).
                        Paragraph("Also stop using Sign in with Apple for DyorHQ: open Settings, tap your name, tap Sign in with Apple, select DyorHQ, then tap Delete.")
                    } header: {
                        Text("Sign in with Apple")
                    }
                }

                if session.canSign, !isPasskey {
                    Section {
                        switch method {
                        case .apple, .google, .email, .passkey:
                            Paragraph("Your embedded wallet is deleted together with the Privy account. Send your funds elsewhere or export the wallet's key first; afterwards nobody can recover it.")
                            NavigationLink { WalletExportView() } label: { Label("Export Wallet First", systemImage: "key.horizontal") }
                        case .imported:
                            Paragraph("This wallet's private key is removed from this device. Keep its recovery phrase or key somewhere safe; it is the only way back to the funds.")
                        case .emailPassword:
                            Paragraph("This wallet is recreated from your email and password. Removing it deletes the device copy; keep your email and password, the only way back to the funds. A password reset can't bring them back: it creates a new, empty wallet.")
                        case .meraPasskey, .watchOnly:
                            EmptyView()
                        }
                        Toggle("I understand only my own backup can recover my funds", isOn: $acknowledged)
                    } header: {
                        Text("Your wallet")
                    }
                }

                Section {
                    // The word typed is always DELETE, in every language (`typedDelete`).
                    TextField("Type DELETE to confirm", text: $confirmation,
                              prompt: Text("Type DELETE to confirm", comment: "Keep DELETE in English and in capitals: it is the word the user must type"))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Button(role: .destructive) { Task { await deleteAccount() } } label: {
                        HStack {
                            Label(isPasskey ? "Delete with \(BiometricGate.promptName)" : "Delete Account", systemImage: isPasskey ? BiometricGate.promptSymbol : "person.crop.circle.badge.xmark")
                            Spacer()
                            if deleting { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(!ready)
                } footer: {
                    if let error { Paragraph(error).foregroundStyle(Color.attention) }
                    else {
                        switch lines.footer {
                        case .passkeyPrompt: Paragraph("\(BiometricGate.promptName) confirms it's your passkey, even if your session is open. Your data on the server is deleted first; only then is the passkey removed and this phone cleared. This cannot be undone.")
                        case .walletSignature: Paragraph("The server asks your wallet for one signature to prove it is you, then deletes everything. This cannot be undone.")
                        case .watchedAddress: Paragraph("Removes everything about this watched address from this device.")
                        #if STELLAR_LITE
                        // An account made from a Stellar key signs nothing: its public Stellar profile first, where this
                        // iPhone reaches it, then this iPhone.
                        case .stellarProfileThenThisIPhone: Paragraph(AccountDeletion.stellarKeyDeletionProfileFirst)
                        case .thisIPhone: Paragraph(AccountDeletion.stellarKeyDeletionThisIPhone)
                        #else
                        case .stellarProfileThenThisIPhone, .thisIPhone: EmptyView()
                        #endif
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(tr("Delete Account"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(deleting) } }
            .interactiveDismissDisabled(deleting)
            #if STELLAR_LITE
            .stellarWalletSheet($stellarWalletSheet)
            #else
            .sheet(isPresented: $showSend) { SendSheet() }
            #endif
        }
    }

    /// A passkey account: the address, the warning, the two ways to keep the funds, and what could be lost. On Stellar the
    /// address is the account's Stellar wallet (G…), the one Profile shows, and Move Funds Out opens Stellar's Send, as
    /// Profile › Send does (`passkeyWallet`); before this iPhone has that address, a line says so and nothing is offered to
    /// send with. Monad's address and Send only in a build without Stellar.
    @ViewBuilder private func passkeySections(_ address: Address) -> some View {
        let wallet = passkeyWallet
        Section {
            #if STELLAR_LITE
            if let shown = wallet.address {
                Text(verbatim: shown)
                    .speechSpellsOutCharacters()
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
                    .padding(.vertical, 2)
            } else {
                Paragraph(AccountDeletion.passkeyNoStellarAddress)
                    .font(.subheadline)
            }
            #else
            Text(address.checksummed)
                .speechSpellsOutCharacters()
                .font(.footnote.monospaced())
                .textSelection(.enabled)
                .padding(.vertical, 2)
            #endif
            Paragraph("Deleting removes your passkey, which is this wallet's only key. Assume this is permanent unless you export the recovery phrase first.")
                .font(.subheadline)
        } header: {
            Text("Your wallet")
        }

        Section {
            NavigationLink {
                #if STELLAR_LITE
                // The phrase's page speaks of the Stellar wallet on screen, and shows the words only when they restore it.
                RecoveryPhraseView(onConfirmed: { exported = true }, stellarWallet: wallet.address.flatMap { StellarAccountID($0) })
                #else
                RecoveryPhraseView(onConfirmed: { exported = true })
                #endif
            } label: {
                Label(exported ? "Recovery Phrase Exported" : "Export Recovery Phrase", systemImage: exported ? "checkmark.seal.fill" : "key.horizontal")
                    .fontWeight(.semibold)
                    .foregroundStyle(exported ? Color.positive : Color.brand)
            }
            if wallet.moveFundsOut != .unavailable {
                Button { moveFundsOut(wallet.moveFundsOut) } label: {
                    Label("Move Funds Out", systemImage: "arrow.up.right")
                        .fontWeight(.semibold)
                        .foregroundStyle(Color.brand)
                }
            }
        } footer: {
            #if STELLAR_LITE
            Paragraph(wallet.moveFundsOut == .stellarSend ? AccountDeletion.passkeyKeepFunds : AccountDeletion.passkeyPhraseRestores)
            #else
            monadKeepFunds
            #endif
        }
        .disabled(deleting)

        Section {
            #if STELLAR_LITE
            // On Stellar: what the passkey holds there, and on other networks. Nothing of Monad or of Moments.
            Label { Text(AccountDeletion.passkeyStellarWallet) } icon: { Image(systemName: "dollarsign.circle") }
            Label { Text(AccountDeletion.passkeyEarnPositions) } icon: { Image(systemName: "chart.line.uptrend.xyaxis") }
            Label("Launchpad creator fees and holder rewards", systemImage: "flame")
            Label { Text(AccountDeletion.passkeyOtherNetworks) } icon: { Image(systemName: "point.3.connected.trianglepath.dotted") }
            #else
            monadLosses
            #endif
            if exported {
                Label("You exported and confirmed the recovery phrase.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Color.positive)
            } else {
                Toggle("I understand I may permanently lose these funds", isOn: $acknowledged)
            }
        } header: {
            Text("What could be lost")
        } footer: {
            #if STELLAR_LITE
            Paragraph(AccountDeletion.passkeyFundsStay)
            #else
            monadFundsStay(address)
            #endif
        }
    }

    /// What could be lost, in a build without Stellar: the Monad wallet's. Written outside `#if STELLAR_LITE`, so its
    /// catalog keys stay in use; the Stellar build shows its own list.
    @ViewBuilder private var monadLosses: some View {
        Label("MON and tokens in this wallet", systemImage: "dollarsign.circle")
        Label("Perpl collateral and open positions", systemImage: "chart.line.uptrend.xyaxis")
        Label("NFTs and Moments", systemImage: "photo.on.rectangle")
        Label("Launchpad creator fees and holder rewards", systemImage: "flame")
        Label("Moments vesting and creator proceeds", systemImage: "hourglass")
        Label("Funds at this same address on other EVM chains (Bridge)", systemImage: "point.3.connected.trianglepath.dotted")
    }

    /// The words under Export Recovery Phrase and Move Funds Out, in a build without Stellar. Written outside
    /// `#if STELLAR_LITE`, so its catalog key stays in use; the Stellar build says its own.
    private var monadKeepFunds: some View {
        Paragraph("The recovery phrase restores this wallet in any other wallet app. Or send what it holds to a wallet you keep.")
    }

    /// The words under What could be lost, in a build without Stellar (`monadLosses`).
    private func monadFundsStay(_ address: Address) -> some View {
        Paragraph("All of it stays at \(address.short) on the blockchain, but without the passkey or the recovery phrase nothing can move it.")
    }

    private func deleteAccount() async {
        // Deleting destroys a Privy embedded wallet or the only copy of an imported key, so with App Lock on it asks
        // for the device owner first, like key export (audit F5). A passkey account's own ceremony already asks.
        if !isPasskey, session.canSign, settings.appLockApplies(to: session.account),
           !(await BiometricGate.authenticate(reason: "Delete your DyorHQ account")) { return }
        deleting = true
        error = nil
        // A Moment link waits until the deletion ends: delivering one closes Profile, and this screen with it.
        await router.holdingLinks {
            do {
                if isPasskey, let address = session.address {
                    try await AccountDeletion.deletePasskeyAccount(shown: address, session: session, social: social, env: env)
                } else {
                    try await AccountDeletion.run(session: session, social: social, env: env)
                }
                dismiss()
            } catch {
                // A prompt closed (the passkey's, or the Stellar sign-in's) says nothing: nothing was deleted, and the
                // form stays as it was. A passkey account's server step is looked through to what stopped it.
                self.error = AccountDeletion.failureMessage(error)
            }
        }
        deleting = false
    }
}

/// Shown in place of onboarding (RootView) after a deletion that finished on this device but left something to do
/// (`Session.deletionNotice`, RI-8): the Privy account that couldn't be deleted, and how to finish; on Stellar, the
/// public Stellar profile that couldn't be, and who can remove it (`AccountDeletion.stellarProfileNotice`).
struct DeletionNoticeView: View {
    let message: String
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 48, weight: .semibold))
                            .foregroundStyle(Color.attention)
                            .accessibilityHidden(true)
                        Text("Account deleted, one step left")
                            .font(.title2.weight(.bold))
                            .multilineTextAlignment(.center)
                        Paragraph(message)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }

                Section {
                    PrimaryButton(title: "Done", systemImage: "checkmark") { onClose() }
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            .listStyle(.insetGrouped)
            .navigationTitle(tr("Delete Account"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// The screen a passkey account's deletion ends on (MERA-PLAN §8), in place of onboarding (RootView) until closed:
/// the account is gone, and what may be left of the passkey. Apple doesn't confirm what the provider did with the
/// signal, so the manual steps are always there; on iOS 18, which has no signal, they are the one step left. What the
/// server step left to do besides (`Session.deletionNotice`: on Stellar, a public Stellar profile that couldn't be
/// deleted) shows under the title, and closing the screen clears it with the rest.
struct AccountDeletedView: View {
    let done: Mera.AccountDeletion.Done
    /// What else is left to do, in the app's language (`Session.deletionNotice`); nil when nothing is.
    var notice: String? = nil
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 48, weight: .semibold))
                            .foregroundStyle(Color.positive)
                        Text(done.title)
                            .font(.title2.weight(.bold))
                        if let note = done.recentlyDeleted {
                            Paragraph(note)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }

                if let notice {
                    Section {
                        Label {
                            Paragraph(verbatim: notice)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.attention)
                        }
                        .font(.subheadline)
                        .modifier(ParagraphLabel())
                    }
                }

                Section {
                    if done.passkeyRemains {
                        Label(done.stepsHeading, systemImage: "exclamationmark.triangle.fill")
                            .font(.headline)
                            .foregroundStyle(Color.attention)
                    }
                    ForEach(Array(done.steps.enumerated()), id: \.offset) { index, step in
                        Label { Text(step) } icon: { Image(systemName: "\(index + 1).circle") }
                    }
                } header: {
                    if !done.passkeyRemains { Text(done.stepsHeading) }
                }

                Section {
                    PrimaryButton(title: "Done", systemImage: "checkmark") { onClose() }
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            .listStyle(.insetGrouped)
            .navigationTitle(tr("Delete Account"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
