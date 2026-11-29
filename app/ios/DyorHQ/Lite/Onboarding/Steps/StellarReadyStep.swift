// You're all set (the approved "Trailhead" spec): the account's address with Copy, what is true now (testnet and no
// value, how to get back in, a skipped first task), one optional question, "What do you want to try first?", and the
// button that enters the app on Home or on the feature chosen. Nothing on it is about network fees. Internal builds only
// (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import Observation
import SwiftUI
import UIKit

/// Ready's own sizes, in points, at the default text size; spacing comes from `Space`.
private enum ReadyMetrics {
    /// The address chip's least height (it grows with its text).
    static let chipMinHeight: CGFloat = 28
    /// How far Copy's touch target reaches above and below its line, so the line keeps the chip's height (the row sits
    /// 8 pt under the title) while the target is 44 pt tall.
    static let copyReach: CGFloat = (OnboardingLayout.touchTarget - chipMinHeight) / 2
    /// An info line's leading glyph, which grows with the footnote beside it.
    static let infoGlyph: CGFloat = 16
    /// A choice's glyph inside its 40 pt node.
    static let choiceGlyph: CGFloat = 18
    /// A choice's trailing mark: an empty ring, or a filled check once chosen.
    static let mark: CGFloat = 24
    static let markRing: CGFloat = 1.5
    /// A chosen row's border, in TextPrimary.
    static let chosenBorder: CGFloat = 2
    /// The check comes in from this scale (not under Reduce Motion).
    static let checkEntryScale: CGFloat = 0.85
}

/// Ready's text shown in more than one way (on screen and to VoiceOver), each with its one literal.
private enum ReadyText {
    static var testAssets: LocalizedStringResource {
        LocalizedStringResource("Test assets have no value.", table: "StellarOnboarding", comment: "Onboarding's last step, an info line beside the Testnet badge: what the account holds on Stellar's test network is worth nothing")
    }

    static var skipped: LocalizedStringResource {
        LocalizedStringResource("You skipped test XLM. Home still offers it.", table: "StellarOnboarding", comment: "Onboarding's last step, an info line shown only after Later on the first task: the free test XLM wasn't claimed, and Home still offers it. XLM is never translated")
    }

    static var addressCopied: LocalizedStringResource {
        LocalizedStringResource("Address copied", table: "StellarOnboarding", comment: "VoiceOver announcement on onboarding's last step: the account's Stellar address was copied")
    }
}

/// Where Ready leads, and what it says: the destination each choice opens, how the account gets back in on a new
/// iPhone, and which of its lines are true.
enum StellarReadyRouting {
    /// How the account gets back in on a new iPhone, by how it signed in.
    enum BackIn: Equatable {
        case apple, google, passkey, phrase, secretKey
        /// Continue with email (a code emailed to the address).
        case emailCode
        /// Email and password (an account made in an earlier version).
        case emailPassword

        /// Ready's info line for it.
        var line: LocalizedStringResource {
            switch self {
            case .apple:
                LocalizedStringResource("On a new iPhone, continue with the same Apple account.", table: "StellarOnboarding", comment: "Onboarding's last step, an info line for an account that signed in with Apple: how to get back in on another iPhone. Apple is never translated")
            case .google:
                LocalizedStringResource("On a new iPhone, continue with the same Google account.", table: "StellarOnboarding", comment: "Onboarding's last step, an info line for an account that signed in with Google: how to get back in on another iPhone. Google is never translated")
            case .passkey:
                LocalizedStringResource("On a new iPhone, use the same passkey. Your 24-word backup is in Profile.", table: "StellarOnboarding", comment: "Onboarding's last step, an info line for a passkey account: how to get back in on another iPhone, and that Profile shows its 24-word backup. Profile is the app's screen, named as the app names it")
            case .phrase:
                LocalizedStringResource("On a new iPhone, import your recovery phrase again.", table: "StellarOnboarding", comment: "Onboarding's last step, an info line for a wallet imported from its recovery phrase: how to get back in on another iPhone")
            case .secretKey:
                LocalizedStringResource("On a new iPhone, import your secret key again.", table: "StellarOnboarding", comment: "Onboarding's last step, an info line for a wallet imported from its Stellar secret key: how to get back in on another iPhone")
            case .emailCode:
                LocalizedStringResource("On a new iPhone, continue with the same email.", table: "StellarOnboarding", comment: "Onboarding's last step, an info line for an account that signed in with a 6-digit code emailed to it (Continue with email): how to get back in on another iPhone, with the same email address")
            case .emailPassword:
                LocalizedStringResource("On a new iPhone, sign in with your email and password.", table: "StellarOnboarding", comment: "Onboarding's last step, an info line for an account that signs in with email and password: how to get back in on another iPhone")
            }
        }
    }

    /// What choosing `feature` opens. Swap opens the Swap tab, set to XLM to USDC only when the account
    /// holds XLM (`xlmBalance`, stroops), with no amount; the others open their tab.
    static func destination(for feature: OnboardingFeature, xlmBalance: Int64) -> StellarDestination {
        switch feature {
        case .swap:
            let holdsXLM = xlmBalance > 0
            return .swap(StellarSwapRequest(sell: holdsXLM ? "XLM" : nil, buy: holdsXLM ? "USDC" : nil))
        case .earn:
            return .earn(market: nil)
        case .launch:
            return .launch(token: nil)
        case .disperse:
            return .disperse
        }
    }

    /// The back-in line for an account signed in with `method`; for an import, `importKind` says which line (the kind
    /// is known only for the sign-in that just happened, so nil leaves the line out rather than guess). Nil for a method
    /// with no line.
    static func backIn(method: Session.Method?, importKind: StellarOnboardingModel.ImportKind?) -> BackIn? {
        switch method {
        case .apple: return .apple
        case .google: return .google
        case .meraPasskey: return .passkey
        case .imported:
            switch importKind {
            case .phrase: return .phrase
            case .secretKey: return .secretKey
            case nil: return nil
            }
        case .email: return .emailCode
        case .emailPassword: return .emailPassword
        case .passkey, .watchOnly, nil: return nil
        }
    }

    /// One of Ready's lines of what is true now.
    enum InfoLine: Hashable {
        /// The Testnet badge: test assets have no value.
        case testnet
        /// How to get back in on a new iPhone.
        case backIn(BackIn)
        /// The first task was put off (Later); Home still offers it.
        case skipped
    }

    /// The lines Ready shows, in order: the testnet line on testnet, the back-in line when the sign-in has one, and the
    /// skipped line after Later. Network fees aren't mentioned: the user pays them.
    static func infoLines(testnet: Bool, backIn: BackIn?, skipped: Bool) -> [InfoLine] {
        var lines: [InfoLine] = []
        if testnet { lines.append(.testnet) }
        if let backIn { lines.append(.backIn(backIn)) }
        if skipped { lines.append(.skipped) }
        return lines
    }

    /// Enter DyorHQ, or Start with the feature chosen: the tab (and Earn's side) is set first, so the app's first frame
    /// shows it, then onboarding lets the account go (`finish`), keeping Ready on screen while it fades.
    @MainActor
    static func enter(_ choice: OnboardingFeature?, xlmBalance: Int64, router: Router, model: StellarOnboardingModel) {
        if let choice { router.openStellar(destination(for: choice, xlmBalance: xlmBalance)) }
        model.finish()
    }
}

/// Ready's own state, kept by the steps' host: the feature chosen, Copy's "Copied", and the entry under way. It starts
/// over for another account's session (`adopt`).
@MainActor
@Observable
final class StellarReadyState {
    /// The feature to start with; nil enters on Home.
    var choice: OnboardingFeature?
    /// Copy reads "Copied" for a moment.
    var copied = false
    /// Enter was tapped: it never runs twice.
    var entering = false
    /// The session this state is for.
    @ObservationIgnored private var owner: ObjectIdentifier?

    init() {}

    /// Ready is on screen for `session`. For another account's session (a host kept across accounts), everything starts
    /// over, so a choice or an entry of the last account never carries to the next.
    func adopt(_ session: AnyObject) {
        let id = ObjectIdentifier(session)
        guard owner != id else { return }
        owner = id
        choice = nil
        copied = false
        entering = false
    }
}

/// The features as Ready offers them: what each does, its VoiceOver hint, and the button that starts with it.
private extension OnboardingFeature {
    var readyDetail: LocalizedStringResource {
        switch self {
        case .swap:
            LocalizedStringResource("Compares Stellar venues for your swap.", table: "StellarOnboarding", comment: "Onboarding's last step, under Swap in the list of what to try first: DyorHQ compares the places on Stellar that can make the swap. Stellar is a network's name, never translated")
        case .earn:
            LocalizedStringResource("Lend on Blend to earn interest. Rates change.", table: "StellarOnboarding", comment: "Onboarding's last step, under Earn in the list of what to try first: lending on Blend earns interest at rates that change (no promise of a return). Blend is a lending protocol's name, never translated")
        case .launch:
            LocalizedStringResource("Launch a coin on Stellar.", table: "StellarOnboarding", comment: "Onboarding's last step, under Launch in the list of what to try first: create a new coin. Stellar is a network's name, never translated")
        case .disperse:
            LocalizedStringResource("Pay many addresses at once.", table: "StellarOnboarding", comment: "Onboarding's last step, under Disperse in the list of what to try first: send to many addresses in one go")
        }
    }

    var readyHint: Text {
        switch self {
        case .swap:
            Text("Opens Swap when you continue.", tableName: "StellarOnboarding", comment: "VoiceOver hint on Swap in onboarding's list of what to try first: the app opens on Swap after the button below. Swap is the feature's name as the app's tab names it")
        case .earn:
            Text("Opens Earn when you continue.", tableName: "StellarOnboarding", comment: "VoiceOver hint on Earn in onboarding's list of what to try first: the app opens on Earn after the button below. Earn is the feature's name as the app's tab names it")
        case .launch:
            Text("Opens Launch when you continue.", tableName: "StellarOnboarding", comment: "VoiceOver hint on Launch in onboarding's list of what to try first: the app opens on Launch after the button below. Launch is the feature's name as the app's tab names it")
        case .disperse:
            Text("Opens Disperse when you continue.", tableName: "StellarOnboarding", comment: "VoiceOver hint on Disperse in onboarding's list of what to try first: the app opens on Disperse after the button below. Disperse is the feature's name as the app's tab names it")
        }
    }

    var startTitle: Text {
        switch self {
        case .swap:
            Text("Start with Swap", tableName: "StellarOnboarding", comment: "Onboarding's last button when Swap is chosen: enters the app on Swap. Swap is the feature's name as the app's tab names it")
        case .earn:
            Text("Start with Earn", tableName: "StellarOnboarding", comment: "Onboarding's last button when Earn is chosen: enters the app on Earn. Earn is the feature's name as the app's tab names it")
        case .launch:
            Text("Start with Launch", tableName: "StellarOnboarding", comment: "Onboarding's last button when Launch is chosen: enters the app on Launch. Launch is the feature's name as the app's tab names it")
        case .disperse:
            Text("Start with Disperse", tableName: "StellarOnboarding", comment: "Onboarding's last button when Disperse is chosen: enters the app on Disperse. Disperse is the feature's name as the app's tab names it")
        }
    }
}

/// Ready's content: the title, the address with Copy, the info lines, the question and the four choices.
struct StellarReadyContent: View {
    let lite: LiteSession
    let model: StellarOnboardingModel
    let state: StellarReadyState
    @Environment(Session.self) private var session
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .footnote) private var infoGlyph: CGFloat = ReadyMetrics.infoGlyph
    @State private var appeared = false

    init(lite: LiteSession, model: StellarOnboardingModel, state: StellarReadyState) {
        self.lite = lite
        self.model = model
        self.state = state
    }

    /// "Copy address": the Copy button's VoiceOver label, and the address chip's action.
    private static let copyAddress = Text("Copy address")
    /// Copy's two words, each with its one literal: both are laid out, so the row keeps the wider one's width.
    private static let copyWord = Text("Copy")
    private static let copiedWord = Text("Copied")

    private typealias InfoLine = StellarReadyRouting.InfoLine

    var body: some View {
        let shift = OnboardingLayout.stepShift
        let stagger = OnboardingTiming.stagger
        let lines = infoLines
        VStack(alignment: .leading, spacing: 0) {
            Text("You're all set", tableName: "StellarOnboarding", comment: "Onboarding's last step: the title once the account is ready")
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(OnboardingColor.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .onboardingEntrance(appeared, dx: shift)
            if let address = lite.address {
                addressRow(address)
                    .padding(.top, Space.tight)
                    .onboardingEntrance(appeared, dx: shift, delay: stagger)
            }
            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: Space.tight) {
                    ForEach(lines, id: \.self) { line in info(line) }
                }
                .padding(.top, Space.group)
                .onboardingEntrance(appeared, dx: shift, delay: 2 * stagger)
            }
            Text("What do you want to try first?", tableName: "StellarOnboarding", comment: "Onboarding's last step: the one optional question above the list of features to start with")
                .font(.title3.weight(.semibold))
                .foregroundStyle(OnboardingColor.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .accessibilityHint(Text("Optional. Enter DyorHQ goes to Home.", tableName: "StellarOnboarding", comment: "VoiceOver hint on onboarding's question of what to try first: answering is optional, and the Enter DyorHQ button opens Home. DyorHQ is never translated"))
                .padding(.top, Space.wide)
                .onboardingEntrance(appeared, dx: shift, delay: 3 * stagger)
            VStack(spacing: Space.tight) {
                ForEach(OnboardingFeature.allCases, id: \.self) { feature in choiceRow(feature) }
            }
            .padding(.top, Space.close)
            .onboardingEntrance(appeared, dx: shift, delay: 4 * stagger)
        }
        .onAppear {
            state.adopt(lite)
            appeared = true
        }
        .onChange(of: ObjectIdentifier(lite)) { _, _ in state.adopt(lite) }
        // "Copied" goes back to "Copy" after a moment. A screen that leaves first takes the wait with it, and "Copied"
        // with it, so it never outlasts the screen (or blocks the next Copy).
        .task(id: state.copied) {
            guard state.copied else { return }
            guard await OnboardingTiming.pause(OnboardingTiming.copied) else {
                state.copied = false
                return
            }
            withAnimation(OnboardingMotion.crossfade) { state.copied = false }
        }
    }

    // MARK: - The address

    /// The short address in its chip, with Copy beside it, or below it where both don't fit on one line.
    @ViewBuilder
    private func addressRow(_ address: String) -> some View {
        let account = StellarAccountID(address)
        let shown = account?.short ?? address.stellarShort
        if let account {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.tight) {
                    addressChip(shown, spelled: account.checksummed, account: account)
                    copyButton(account)
                }
                VStack(alignment: .leading, spacing: Space.hair) {
                    addressChip(shown, spelled: account.checksummed, account: account)
                    copyButton(account)
                }
            }
        } else {
            addressChip(shown, spelled: address, account: nil)
        }
    }

    /// The short address in a capsule. VoiceOver spells the whole address out, and offers Copy address as an action.
    private func addressChip(_ short: String, spelled full: String, account: StellarAccountID?) -> some View {
        Text(verbatim: short)
            .font(.footnote.monospaced())
            .foregroundStyle(OnboardingColor.textPrimary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, Space.close)
            .padding(.vertical, Space.hair)
            .frame(minHeight: ReadyMetrics.chipMinHeight)
            .background(OnboardingColor.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(OnboardingColor.controlBorder, lineWidth: OnboardingLayout.hairlineWidth))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Your Stellar address, \(Text(verbatim: full).speechSpellsOutCharacters())", tableName: "StellarOnboarding", comment: "VoiceOver, onboarding's last step: the account's address chip. %@ is the whole Stellar address, spelled out character by character. Stellar is a network's name, never translated"))
            .modifier(CopyAction(account: account, name: Self.copyAddress) { copy($0) })
    }

    /// Copy, then "Copied" for a moment, in place: the row keeps the wider word's width, so the label never moves the
    /// chip or sends the row onto two lines. Its line is as tall as the chip beside it, and its target 44 × 44: the
    /// target reaches past the line above and below without moving anything.
    private func copyButton(_ account: StellarAccountID) -> some View {
        Button {
            copy(account)
        } label: {
            ZStack(alignment: .leading) {
                Self.copyWord.hidden()
                Self.copiedWord.hidden()
                (state.copied ? Self.copiedWord : Self.copyWord)
                    .contentTransition(.opacity)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(OnboardingColor.brandAct)
            .lineLimit(1)
            .fixedSize()
            .frame(minWidth: OnboardingLayout.touchTarget, minHeight: ReadyMetrics.chipMinHeight, alignment: .leading)
            .padding(.vertical, ReadyMetrics.copyReach)
            .contentShape(Rectangle())
            .padding(.vertical, -ReadyMetrics.copyReach)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.copyAddress)
    }

    /// Puts the checksummed address on the pasteboard (`StellarAccountID.copy`, the one pasteboard write), once until
    /// "Copied" has gone again.
    private func copy(_ account: StellarAccountID) {
        guard !state.copied else { return }
        account.copy()
        withAnimation(OnboardingMotion.crossfade) { state.copied = true }
        OnboardingAnnounce.polite(liteTr(ReadyText.addressCopied))
    }

    // MARK: - What is true now

    private var infoLines: [InfoLine] {
        StellarReadyRouting.infoLines(
            testnet: StellarChain.isTestnet,
            backIn: StellarReadyRouting.backIn(method: session.account?.method, importKind: model.importKind(for: session.address)),
            skipped: model.testXLMSkipped)
    }

    @ViewBuilder
    private func info(_ line: InfoLine) -> some View {
        switch line {
        case .testnet:
            // One element, read "Testnet, Test assets have no value.": the badge's own word (not its longer spoken
            // form) as the label, then the line as its value. The pause between them is VoiceOver's own, never
            // punctuation of ours, and neither depends on how the badge labels itself.
            HStack(alignment: .firstTextBaseline, spacing: Space.tight) {
                OnboardingTestnetBadge()
                    .frame(minWidth: infoGlyph)
                infoText(ReadyText.testAssets)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(TestnetBadge.name)
            .accessibilityValue(Text(verbatim: liteTr(ReadyText.testAssets)))
        case .backIn(let backIn):
            infoRow("iphone", backIn.line)
        case .skipped:
            infoRow("arrow.uturn.backward", ReadyText.skipped)
        }
    }

    private func infoRow(_ systemImage: String, _ line: LocalizedStringResource) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.tight) {
            Image(systemName: systemImage)
                .font(.system(size: infoGlyph))
                .foregroundStyle(OnboardingColor.textSecondary)
                .frame(minWidth: infoGlyph)
                .accessibilityHidden(true)
            infoText(line)
        }
        .accessibilityElement(children: .combine)
    }

    private func infoText(_ line: LocalizedStringResource) -> some View {
        Paragraph(line)
            .font(.footnote)
            .foregroundStyle(OnboardingColor.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - The choices

    /// Half the cap height of a choice's name at the current text size: at the accessibility sizes, the node's and the
    /// mark's centres sit on the name's first line.
    private var nameCapHalf: CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        return UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).capHeight / 2
    }

    /// One choice: a button that selects it, or clears it when it is already chosen (none is allowed). No purple: the
    /// chosen row is drawn in ink.
    private func choiceRow(_ feature: OnboardingFeature) -> some View {
        let chosen = state.choice == feature
        let shape = RoundedRectangle(cornerRadius: OnboardingLayout.cardRadius, style: .continuous)
        let capHalf = nameCapHalf
        return Button {
            choose(feature)
        } label: {
            HStack(alignment: typeSize.isAccessibilitySize ? .firstTextBaseline : .center, spacing: Space.close) {
                OnboardingNode(systemImage: feature.symbol, diameter: OnboardingLayout.choiceNode, glyph: ReadyMetrics.choiceGlyph,
                               fill: chosen ? OnboardingColor.textPrimary : OnboardingColor.canvas,
                               stroke: chosen ? OnboardingColor.textPrimary : OnboardingColor.controlBorder,
                               glyphColor: chosen ? OnboardingColor.canvas : OnboardingColor.textPrimary)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + capHalf }
                VStack(alignment: .leading, spacing: Space.hair) {
                    feature.name
                        .font(.body.weight(.semibold))
                        .foregroundStyle(OnboardingColor.textPrimary)
                    Paragraph(feature.readyDetail)
                        .font(.footnote)
                        .foregroundStyle(OnboardingColor.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ChoiceMark(chosen: chosen)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + capHalf }
            }
            .padding(.vertical, Space.close)
            .padding(.horizontal, Space.base)
            .frame(maxWidth: .infinity, minHeight: OnboardingLayout.rowMinHeight, alignment: .leading)
            .background(OnboardingColor.surface, in: shape)
            .overlay(shape.strokeBorder(chosen ? OnboardingColor.textPrimary : OnboardingColor.controlBorder,
                                        lineWidth: chosen ? ReadyMetrics.chosenBorder : OnboardingLayout.hairlineWidth))
            .contentShape(shape)
        }
        .buttonStyle(ChoiceRowStyle())
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityHint(feature.readyHint)
    }

    /// Selects `feature`, or clears it when it is already chosen; nothing once Enter was tapped.
    private func choose(_ feature: OnboardingFeature) {
        guard !state.entering else { return }
        Haptics.selection()
        withAnimation(OnboardingMotion.crossfade) {
            state.choice = state.choice == feature ? nil : feature
        }
    }
}

/// The address chip's "Copy address" action for VoiceOver, where the address can be copied.
private struct CopyAction: ViewModifier {
    let account: StellarAccountID?
    let name: Text
    let action: (StellarAccountID) -> Void

    func body(content: Content) -> some View {
        if let account {
            content.accessibilityAction(named: name) { action(account) }
        } else {
            content
        }
    }
}

/// A choice's trailing mark: a ring, or a filled check in ink once chosen, which comes in from 0.85 on `Motion.settle`
/// (a fade with Reduce Motion). Decorative: the row says it is selected.
private struct ChoiceMark: View {
    let chosen: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(OnboardingColor.controlBorder, lineWidth: ReadyMetrics.markRing)
                .opacity(chosen ? 0 : 1)
            if chosen {
                Image(systemName: "checkmark.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(OnboardingColor.canvas, OnboardingColor.textPrimary)
                    .transition(entry)
            }
        }
        .frame(width: ReadyMetrics.mark, height: ReadyMetrics.mark)
        .accessibilityHidden(true)
    }

    private var entry: AnyTransition {
        reduceMotion ? .opacity
            : AnyTransition.scale(scale: ReadyMetrics.checkEntryScale).combined(with: .opacity).animation(OnboardingMotion.settle(false))
    }
}

/// A choice row's press: the row as drawn, under the pressed overlay.
private struct ChoiceRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                if configuration.isPressed {
                    RoundedRectangle(cornerRadius: OnboardingLayout.cardRadius, style: .continuous)
                        .fill(OnboardingColor.pressedOverlay)
                        .allowsHitTesting(false)
                }
            }
    }
}

/// Ready's dock: Enter DyorHQ, or Start with the feature chosen, once. The secondary slot stays empty, and collapses at
/// the accessibility sizes.
struct StellarReadyDock: View {
    let lite: LiteSession
    let model: StellarOnboardingModel
    let state: StellarReadyState
    @Environment(Router.self) private var router

    init(lite: LiteSession, model: StellarOnboardingModel, state: StellarReadyState) {
        self.lite = lite
        self.model = model
        self.state = state
    }

    var body: some View {
        OnboardingDock(slot: .collapsesAtAX3) {
            OnboardingPrimaryButton(primaryTitle, titleID: AnyHashable(state.choice)) {
                enter()
            }
        }
        .onAppear { state.adopt(lite) }
        .onChange(of: ObjectIdentifier(lite)) { _, _ in state.adopt(lite) }
    }

    private var primaryTitle: Text {
        state.choice?.startTitle
            ?? Text("Enter DyorHQ", tableName: "StellarOnboarding", comment: "Onboarding's last button when nothing is chosen: enters the app on Home. DyorHQ is never translated")
    }

    /// Enters once: a second tap during the fade does nothing.
    private func enter() {
        guard !state.entering else { return }
        state.entering = true
        Haptics.success()
        StellarReadyRouting.enter(state.choice, xlmBalance: lite.xlmBalance ?? 0, router: router, model: model)
    }
}
#endif
