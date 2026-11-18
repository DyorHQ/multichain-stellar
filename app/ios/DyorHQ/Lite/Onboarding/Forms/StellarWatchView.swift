// Watch an address (the approved "Trailhead" spec): a Stellar account's balances and activity, read in the public view,
// with nothing to sign, no sign-in and no setup. It says plainly that nothing can be sent, and a secret key or a
// recovery phrase typed or pasted here by mistake is removed from the field as soon as `StellarWatchCheck` sees it.
// Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import SwiftUI

/// Watch an address, pushed on Landing's navigation stack from More options.
struct StellarWatchView: View {
    @Environment(Session.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var focused: Bool
    /// What the field holds. A public address: nothing here is secret, and a secret key or a phrase never stays.
    @State private var typed = ""
    @State private var status: StellarWatchCheck = .empty
    /// A secret key was removed from the field: the warning stays until the user's next edit.
    @State private var pastedSecret = false
    /// Every edit since typing by hand last started from scratch put in one character at most: the field may hold an
    /// address being typed by hand. A paste, dictation or a drop into the field (more than one character at once) or the
    /// Paste button ends that until the field holds what a hand could have typed from empty: nothing, one character, or
    /// exactly a valid account address (`StellarWatchInput.typesFromScratch`).
    @State private var typedByHand = true
    /// From the Watch tap until Home comes on: Back is hidden and the button busy.
    @State private var opening = false

    init() {}

    var body: some View {
        OnboardingStepScaffold(track: nil, topPadding: OnboardingLayout.formTitleTop) {
            content
        } dock: {
            dock
        }
        .navigationBarBackButtonHidden(opening)
        // A secret key or a recovery phrase is wiped in the update after it arrived rather than inside the field's
        // setter: the field then always sees its text change twice and shows the empty field, whatever it held before.
        // A line break (Return in the wrapping field) becomes a space the same way, and the text is checked again, with
        // its error shown at once while the field is pasted. The reducer judges the text as `edit` did, with the field's
        // `typedByHand`; the verdict `edit` already gave wipes too.
        .onChange(of: typed) { _, text in
            let outcome = StellarWatchInput.apply(text, pasted: false, typedByHand: typedByHand)
            if outcome.warn || status == .secretKey {
                wipeSecret()
            } else if outcome.kept != text {
                edit(outcome.kept, final: !typedByHand)
            }
        }
        .onChange(of: status) { old, new in
            if new == .invalid, old != .invalid { OnboardingAnnounce.polite(liteTr(Self.invalidMessage)) }
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        OnboardingCopy.text(OnboardingCopy.watchAnAddress)
            .font(.largeTitle.weight(.bold))
            .foregroundStyle(OnboardingColor.textPrimary)
            .accessibilityAddTraits(.isHeader)
        Paragraph(OnboardingCopy.followAccount)
            .font(.body)
            .foregroundStyle(OnboardingColor.textSecondary)
            .padding(.top, Space.tight)
        field
            .padding(.top, Space.group)
        StellarFieldFooter {
            footerStatus
        } paste: {
            StellarFieldPasteButton { paste($0) }
                .disabled(opening)
        }
        .padding(.top, Space.tight)
        if let watched {
            previewCard(watched)
                .padding(.top, Space.base)
                .transition(.onboardingRise(StellarFormLayout.cardRise, reduceMotion: reduceMotion))
        }
        Paragraph(LocalizedStringResource("You'll see its balances and activity. Nothing can be sent from it here.", table: "StellarOnboarding", comment: "Watch an address: always under the field, what watching an account shows, and that it can't send"))
            .font(.body)
            .foregroundStyle(OnboardingColor.textSecondary)
            .padding(.top, Space.base)
        if !showsNextLine {
            // At AX3 and larger the dock drops its 'Next:' line: it is read here, and as Watch's hint.
            Paragraph(Self.next)
                .font(.footnote)
                .foregroundStyle(OnboardingColor.textSecondary)
                .padding(.top, Space.group)
        }
    }

    /// One line for a G… address, never corrected; at the accessibility sizes it wraps to a second line rather than
    /// scrolling sideways (a line break typed there becomes a space, `.onChange(of: typed)`). VoiceOver spells what was
    /// typed.
    private var field: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                TextField(text: fieldBinding, prompt: Self.prompt, axis: .vertical) { Self.fieldLabel }
                    .lineLimit(StellarFormLayout.addressLines)
            } else {
                TextField(text: fieldBinding, prompt: Self.prompt) { Self.fieldLabel }
                    .lineLimit(1)
            }
        }
        .frame(minHeight: StellarFormLayout.inner(StellarFormLayout.lineFieldHeight))
        .font(.body.monospaced())
        .textInputAutocapitalization(.characters)
        .autocorrectionDisabled()
        .keyboardType(.asciiCapable)
        .privacySensitive()
        .focused($focused)
        .disabled(opening)
        .accessibilityLabel(Self.fieldLabel)
        .accessibilityValue(typed.isEmpty ? Text(verbatim: "") : Text(verbatim: typed).speechSpellsOutCharacters())
        .accessibilityAction(named: OnboardingCopy.text(OnboardingCopy.clear)) { clear() }
        .padding(.trailing, StellarFormLayout.clearInset)
        .onboardingField(focused: focused)
        .overlay(alignment: .trailing) {
            if !typed.isEmpty {
                OnboardingClearButton { clear() }
                    .disabled(opening)
            }
        }
    }

    /// The footer's status: the pasted-secret warning, the invalid address, or nothing.
    private var footerStatus: some View {
        Group {
            if pastedSecret {
                StellarFieldError(Self.pastedSecretWarning)
            } else if status == .invalid {
                StellarFieldError(Self.invalidMessage)
            }
        }
        .animation(OnboardingMotion.crossfade, value: pastedSecret)
        .animation(OnboardingMotion.crossfade, value: status == .invalid)
    }

    /// The account the field names: its node, its short address and the View only chip, which goes under the address
    /// when they don't fit on one line (the largest text sizes). VoiceOver reads it as one element.
    private func previewCard(_ id: StellarAccountID) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.close) {
                accountSummary(id)
                Spacer(minLength: Space.tight)
                viewOnlyChip
            }
            VStack(alignment: .leading, spacing: Space.close) {
                accountSummary(id)
                viewOnlyChip
            }
        }
        .padding(Space.base)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onboardingCard()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("View-only account \(Text(verbatim: id.short).speechSpellsOutCharacters())", tableName: "StellarOnboarding", comment: "Watch an address, VoiceOver: the preview card read as one. %@ is the account's short Stellar address (G…), spelled out character by character"))
    }

    private func accountSummary(_ id: StellarAccountID) -> some View {
        HStack(spacing: Space.close) {
            OnboardingNode(systemImage: "eye", diameter: OnboardingLayout.choiceNode, glyph: StellarFormLayout.eyeGlyph)
            VStack(alignment: .leading, spacing: Space.hair / 2) {
                Text("Stellar account", tableName: "StellarOnboarding", comment: "Watch an address: the title of the preview card of the account the address names. Stellar is a network's name, never translated")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(OnboardingColor.textPrimary)
                Text(verbatim: id.short)
                    .font(.body.monospaced())
                    .foregroundStyle(OnboardingColor.textPrimary)
            }
        }
    }

    private var viewOnlyChip: some View {
        Text("View only", tableName: "StellarOnboarding", comment: "Watch an address: the chip on the preview card marking the account read-only: it can be followed, never sent from [tight]")
            .font(.caption.weight(.semibold))
            .foregroundStyle(OnboardingColor.textPrimary)
            .padding(.horizontal, Space.tight)
            .padding(.vertical, Space.hair / 2)
            .frame(minHeight: StellarFormLayout.chipHeight)
            .overlay(Capsule().strokeBorder(OnboardingColor.controlBorder, lineWidth: OnboardingLayout.hairlineWidth))
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Dock

    private var dock: some View {
        OnboardingDock(next: Self.next, keyboardUp: focused) {
            OnboardingPrimaryButton(opening ? Self.openingTitle : Self.watchTitle, titleID: opening, isBusy: opening,
                                    isEnabled: watched != nil) {
                watch()
            }
            .accessibilityHint(primaryHint)
        }
    }

    /// Why Watch can't be used yet; at AX3 and larger, where the dock has no 'Next:' line, what Watch leads to.
    private var primaryHint: Text {
        if opening { return Text(verbatim: "") }
        if watched == nil {
            return Text("Enter a Stellar address first.", tableName: "StellarOnboarding", comment: "Watch an address, VoiceOver: the hint of the Watch button while it can't be used yet. Stellar is never translated")
        }
        return showsNextLine ? Text(verbatim: "") : Text(verbatim: liteTr(Self.next))
    }

    private var showsNextLine: Bool {
        OnboardingDock<EmptyView, EmptyView>.showsNextLine(dynamicTypeSize)
    }

    // MARK: - The input

    /// The account to follow, once the field holds one.
    private var watched: StellarAccountID? {
        if case .valid(let id) = status { return id }
        return nil
    }

    /// The field's binding: the one way the user's edits come in. Each edit drops the pasted-secret warning and checks
    /// the text again. What the edit put in decides how (`StellarWatchInput.inserted`, never how much longer the text
    /// got): one character or none is typing, which shows an error only once 56 characters are there; more than one at
    /// once (a paste from the field's own menu or a hardware keyboard, over a selection or not, a drop, dictation) is a
    /// paste, which shows its error at once and leaves the field no longer typed by hand until it holds what a hand
    /// could have typed from empty (`StellarWatchInput.typesFromScratch`).
    private var fieldBinding: Binding<String> {
        Binding {
            typed
        } set: { new in
            guard new != typed, !opening else { return }
            let pasted = StellarWatchInput.inserted(from: typed, to: new) > 1
            if pasted { typedByHand = false }
            edit(new, final: pasted)
        }
    }

    private func edit(_ text: String, final: Bool) {
        typed = text
        if StellarWatchInput.typesFromScratch(text) { typedByHand = true }
        pastedSecret = false
        let next = StellarWatchCheck.check(text, final: final, typedByHand: typedByHand)
        guard next != status else { return }
        withAnimation(OnboardingMotion.settle(reduceMotion)) { status = next }
    }

    private func clear() {
        guard !opening else { return }
        edit("", final: false)
    }

    /// A paste replaces the field and is judged at once. An address has no blanks, so any pasted with it go (an address
    /// copied across two lines, or in groups of four). A secret key or a recovery phrase is caught before they go, and
    /// never reaches the field.
    private func paste(_ pasted: String) {
        guard !opening else { return }
        let outcome = StellarWatchInput.apply(pasted, pasted: true)
        if outcome.warn {
            wipeSecret()
        } else if !outcome.kept.isEmpty {
            typedByHand = false
            edit(outcome.kept, final: true)
        }
    }

    /// A secret key or a recovery phrase arrived: it leaves the field at once, and the warning (said ahead of anything
    /// else) stays until the next edit. The text is written here directly, not through the field's binding, which would
    /// drop the warning.
    private func wipeSecret() {
        typed = ""
        typedByHand = true
        withAnimation(OnboardingMotion.settle(reduceMotion)) { status = .empty }
        pastedSecret = true
        Haptics.warning()
        OnboardingAnnounce.urgent(liteTr(Self.pastedSecretWarning))
    }

    /// Follows the account: the session switches to it at once and, with nothing to set up, the root opens Home.
    private func watch() {
        guard !opening, case .valid(let id) = StellarWatchCheck.check(typed, final: true) else { return }
        opening = true
        Haptics.success()
        session.watch(stellar: id)
    }

    // MARK: - Text

    private static var fieldLabel: Text {
        Text("Stellar address", tableName: "StellarOnboarding", comment: "Watch an address, VoiceOver: the label of the field for the account address to follow. Stellar is a network's name, never translated")
    }

    private static var prompt: Text {
        Text("Stellar address (G…)", tableName: "StellarOnboarding", comment: "Watch an address: the placeholder of the field for a Stellar account address. G… is how every account address starts: keep it as it is. Stellar is a network's name, never translated")
            .foregroundStyle(OnboardingColor.textSecondary)
    }

    private static var invalidMessage: LocalizedStringResource {
        LocalizedStringResource("That isn't a Stellar account address. Account addresses start with G.", table: "StellarOnboarding", comment: "Watch an address: under the field, and announced, when what was pasted or typed (56 characters or more) isn't a Stellar account address. G is the letter every account address starts with: keep it as it is. Stellar is never translated")
    }

    private static var pastedSecretWarning: LocalizedStringResource {
        LocalizedStringResource("That's a secret key, not an address. It was removed from this field. It may still be on your clipboard.", table: "StellarOnboarding", comment: "Watch an address: under the field, and announced at once, after a secret key was typed or pasted into it by mistake. The field was emptied; the clipboard wasn't touched")
    }

    private static var next: LocalizedStringResource {
        LocalizedStringResource("Next: Home, view only. Nothing to set up.", table: "StellarOnboarding", comment: "Watch an address: the line above the Watch button saying what comes after it (the app's Home screen, following the account without being able to send), and at the largest text sizes the button's VoiceOver hint")
    }

    private static var watchTitle: Text {
        Text("Watch", tableName: "StellarOnboarding", comment: "Watch an address: the button that starts following the address (a verb)")
    }

    private static var openingTitle: Text {
        Text("Opening…", tableName: "StellarOnboarding", comment: "Watch an address: the Watch button's label, beside a spinner, while the app opens Home on the account")
    }
}
#endif
