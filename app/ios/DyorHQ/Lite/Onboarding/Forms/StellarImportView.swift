// Import a wallet (the approved "Trailhead" spec): a Stellar wallet the user already has, from its recovery phrase
// (SEP-5) or its secret key (S…). Everything happens on this iPhone. The footer checks the input as it is typed without
// ever echoing a word, the address the input opens is shown before anything is kept, and the key is written only to the
// Keychain. What is typed lives in the onboarding model's buffers, so Back and a type switch lose nothing; the root wipes
// them on background and after the hand-off. Also the pieces Watch an address shares: the footer row, its error line and
// the Paste button. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI
import UIKit

/// Import a wallet, pushed on Landing's navigation stack from More options.
struct StellarImportView: View {
    @Bindable private var model: StellarOnboardingModel
    @Environment(Session.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var fieldFocused: Bool
    /// The type on screen; each has its own buffer in the model.
    @State private var kind: StellarOnboardingModel.ImportKind = .phrase
    /// What the footer says (`StellarImportValidator.shown`).
    @State private var shownCheck: StellarImportCheck = .empty
    /// The wallet `derivedFor` opens, derived off the main actor.
    @State private var signer: StellarSigner?
    /// The input `signer` was derived from, as wallets read it (`normalized`): a blank or a capital typed after a
    /// valid phrase changes nothing, so the card neither leaves nor comes back.
    @State private var derivedFor: ImportInput?
    /// The input whose wallet is being derived right now, so a second check of the same input never starts a second
    /// derivation alongside it.
    @State private var deriving: ImportInput?
    /// An input checked at once, without waiting for typing to rest: a paste, a type switch, the screen coming back.
    @State private var settled: Settled?
    @State private var showFull = false
    /// From the Import tap until the hand-off: the field, the card and the button stay as they are, and Back is hidden.
    @State private var importing = false
    @State private var saveFailed = false

    /// The field's content as one value: the task that checks it restarts whenever it changes.
    private struct ImportInput: Equatable {
        var kind: StellarOnboardingModel.ImportKind
        var text: String

        /// The input as wallets read it: a phrase's words, lowercased and one space apart; a key trimmed and
        /// upper-cased. Two inputs with the same normalized form open the same wallet.
        var normalized: ImportInput {
            switch kind {
            case .phrase: ImportInput(kind: kind, text: StellarImportValidator.words(text).joined(separator: " "))
            case .secretKey: ImportInput(kind: kind, text: text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
            }
        }
    }

    /// An input that is checked as settled at once; `pasted` lets a word count no phrase has show.
    private struct Settled: Equatable {
        var input: ImportInput
        var pasted: Bool
    }

    init(model: StellarOnboardingModel) {
        self.model = model
    }

    var body: some View {
        OnboardingStepScaffold(track: nil, topPadding: OnboardingLayout.formTitleTop) {
            content
        } dock: {
            dock
        }
        // Also stops the edge swipe: nothing goes back while the key is being kept or handed off.
        .navigationBarBackButtonHidden(importing)
        .onAppear {
            // Text already there (Back and return) isn't being typed: it is checked at once.
            settled = Settled(input: currentInput, pasted: false)
        }
        .task(id: currentInput) { await validate() }
        .onChange(of: currentInput) { _, input in inputChanged(to: input) }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        Text("Import a wallet", tableName: "StellarOnboarding", comment: "Import a wallet: the screen's title. It brings a Stellar wallet the user already has, from its recovery phrase or secret key. Stellar is a network's name, never translated")
            .font(.largeTitle.weight(.bold))
            .foregroundStyle(OnboardingColor.textPrimary)
            .accessibilityAddTraits(.isHeader)
        Paragraph(OnboardingCopy.bringWallet)
            .font(.body)
            .foregroundStyle(OnboardingColor.textSecondary)
            .padding(.top, Space.tight)
        typePicker
            .padding(.top, Space.group)
        field
            .padding(.top, Space.close)
        StellarFieldFooter {
            status
        } paste: {
            StellarFieldPasteButton { paste($0) }
                .disabled(importing)
        }
        .padding(.top, Space.tight)
        // Drawn from the state, which every change of input clears inside an animation, so the card leaves as it came.
        // Import itself only ever takes `readySigner`.
        if let found = signer {
            foundCard(found)
                .padding(.top, Space.group)
                .transition(.onboardingRise(StellarFormLayout.cardRise, reduceMotion: reduceMotion))
        }
        Label {
            Paragraph(LocalizedStringResource("Your key stays on this iPhone, in the Keychain. DyorHQ never sees it.", table: "StellarOnboarding", comment: "Import a wallet: under the field, where the key is kept. Keychain is Apple's name for the iPhone's secure storage: use Apple's own word for it in your language. DyorHQ is never translated"))
        } icon: {
            Image(systemName: "lock.fill")
        }
        .modifier(ParagraphLabel())
        .font(.footnote)
        .foregroundStyle(OnboardingColor.textSecondary)
        .padding(.top, Space.group)
        if saveFailed {
            InlineError(message: Self.saveError)
                .padding(.top, Space.group)
                .transition(.opacity)
        }
        if !showsNextLine {
            // At AX3 and larger the dock drops its 'Next:' line: it is read here, and as Import's hint.
            Paragraph(Self.next)
                .font(.footnote)
                .foregroundStyle(OnboardingColor.textSecondary)
                .padding(.top, Space.group)
        }
    }

    /// The type switch: the segmented control, or at AX1 and larger two radio rows that fit their text.
    @ViewBuilder
    private var typePicker: some View {
        if dynamicTypeSize >= .accessibility1 {
            VStack(spacing: 0) {
                typeRow(.phrase, title: Self.phraseLabel)
                Rectangle()
                    .fill(OnboardingColor.hairline)
                    .frame(height: OnboardingLayout.hairlineWidth)
                    .accessibilityHidden(true)
                typeRow(.secretKey, title: Self.keyLabel)
            }
            .padding(.horizontal, Space.base)
            .onboardingCard()
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Self.typeLabel)
        } else {
            Picker(selection: kindBinding) {
                Self.phraseLabel.tag(StellarOnboardingModel.ImportKind.phrase)
                Self.keyLabel.tag(StellarOnboardingModel.ImportKind.secretKey)
            } label: {
                Self.typeLabel
            }
            .pickerStyle(.segmented)
            .disabled(importing)
        }
    }

    private func typeRow(_ option: StellarOnboardingModel.ImportKind, title: Text) -> some View {
        let selected = kind == option
        return Button {
            kindBinding.wrappedValue = option
        } label: {
            HStack(spacing: Space.close) {
                title
                    .font(.body)
                    .foregroundStyle(OnboardingColor.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(OnboardingColor.textPrimary)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, Space.hair)
            .frame(minHeight: OnboardingLayout.touchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(importing)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// The type switch's binding: a user's switch plays the selection tick and checks the restored buffer at once.
    private var kindBinding: Binding<StellarOnboardingModel.ImportKind> {
        Binding {
            kind
        } set: { option in
            guard option != kind, !importing else { return }
            Haptics.selection()
            kind = option
            // The restored buffer isn't being typed: the footer says what it is at once, never the other type's state
            // for a moment. Its wallet, if it opens one, is derived by the check that the change of input starts.
            settled = Settled(input: currentInput, pasted: false)
            judge(currentInput, settled: true)
        }
    }

    /// The field: the phrase grows from four lines to eight then scrolls inside, the key is one line. Neither is
    /// corrected, capitalised, given smart punctuation or suggestions, or kept in the app switcher's snapshot, and
    /// VoiceOver reads the phrase as a word count.
    private var field: some View {
        Group {
            switch kind {
            case .phrase:
                TextField(text: textBinding, prompt: Self.phrasePrompt, axis: .vertical) { Self.phraseLabel }
                    .lineLimit(StellarFormLayout.phraseLines)
                    .frame(minHeight: StellarFormLayout.inner(StellarFormLayout.phraseFieldHeight), alignment: .topLeading)
                    .accessibilityValue(phraseValue)
            case .secretKey:
                TextField(text: textBinding, prompt: Self.keyPrompt) { Self.keyLabel }
                    .lineLimit(1)
                    .frame(minHeight: StellarFormLayout.inner(StellarFormLayout.lineFieldHeight))
                    // VoiceOver never reads the key: the footer and the Wallet found card say whether it opens a wallet.
                    .accessibilityValue(Text(verbatim: ""))
            }
        }
        .font(.body.monospaced())
        .privacySensitive()
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .keyboardType(.asciiCapable)
        // SwiftUI has no modifier for the rest: they are set on the UIKit view behind the field as it takes the keyboard.
        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { note in
            StellarImportTyping.typeExactly(note.object)
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification)) { note in
            StellarImportTyping.typeExactly(note.object)
        }
        .focused($fieldFocused)
        .disabled(importing)
        .accessibilityLabel(kind == .phrase ? Self.phraseLabel : Self.keyLabel)
        .accessibilityAction(named: OnboardingCopy.text(OnboardingCopy.clear)) { clear() }
        .padding(.trailing, StellarFormLayout.clearInset)
        .onboardingField(focused: fieldFocused)
        .overlay(alignment: kind == .phrase ? .topTrailing : .trailing) {
            if !currentText.isEmpty {
                OnboardingClearButton { clear() }
                    .disabled(importing)
            }
        }
    }

    /// The phrase as VoiceOver reads it: how many words, never the words.
    private var phraseValue: Text {
        let count = StellarImportValidator.words(model.phraseBuffer).count
        return count == 0 ? Text(verbatim: "") : Self.wordCount(count)
    }

    /// The footer's leading status: an error, the 'cleared' note, the live word count, or nothing.
    private var status: some View {
        Group {
            if let message = Self.message(for: shownCheck) {
                StellarFieldError(message)
            } else if model.importCleared {
                Paragraph(LocalizedStringResource("The field was cleared when DyorHQ went to the background.", table: "StellarOnboarding", comment: "Import a wallet: under the field when the user comes back to the app. What was typed (a recovery phrase or a secret key) was erased while the app was in the background. DyorHQ is never translated"))
                    .font(.footnote)
                    .foregroundStyle(OnboardingColor.textSecondary)
            } else if case .counting(let count) = shownCheck {
                Self.wordCount(count)
                    .font(.footnote)
                    .foregroundStyle(OnboardingColor.textSecondary)
                    .contentTransition(reduceMotion ? .opacity : .numericText(value: Double(count)))
            }
        }
        .animation(OnboardingMotion.crossfade, value: shownCheck)
        .animation(OnboardingMotion.crossfade, value: model.importCleared)
    }

    /// The payoff: the address the input opens, before anything is kept. VoiceOver reads the card as one element with
    /// the address spelled out, and shows or hides the whole address as an action.
    private func foundCard(_ found: StellarSigner) -> some View {
        let address = found.address
        let toggle = showFull ? Self.hideFull : Self.showFullText
        return VStack(alignment: .leading, spacing: Space.tight) {
            HStack(spacing: Space.tight) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(OnboardingColor.positive)
                Text(verbatim: liteTr(Self.walletFound))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(OnboardingColor.textPrimary)
            }
            Text(verbatim: address.stellarShort)
                .font(.body.monospaced())
                .foregroundStyle(OnboardingColor.textPrimary)
            Paragraph(LocalizedStringResource("Check this is the address you expect.", table: "StellarOnboarding", comment: "Import a wallet: on the Wallet found card, under the address the recovery phrase or secret key opens, before anything is kept"))
                .font(.footnote)
                .foregroundStyle(OnboardingColor.textSecondary)
            if showFull {
                Text(verbatim: StellarFormLayout.grouped(address))
                    .font(.footnote.monospaced())
                    .foregroundStyle(OnboardingColor.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            }
            OnboardingLinkButton(toggle, alignment: .leading) { toggleFull() }
        }
        .padding(Space.base)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onboardingCard()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Wallet found. Address \(Text(verbatim: showFull ? address : address.stellarShort).speechSpellsOutCharacters())", tableName: "StellarOnboarding", comment: "Import a wallet, VoiceOver: the Wallet found card read as one. %@ is the Stellar address the recovery phrase or secret key opens (G…), spelled out character by character. Stellar is never translated"))
        .accessibilityAction(named: toggle) { toggleFull() }
    }

    // MARK: - Dock

    private var dock: some View {
        OnboardingDock(next: Self.next, keyboardUp: fieldFocused) {
            OnboardingPrimaryButton(importing ? Self.importingTitle : Self.importTitle, titleID: importing, isBusy: importing,
                                    isEnabled: readySigner != nil) {
                runImport()
            }
            .accessibilityHint(primaryHint)
        }
    }

    /// Why Import can't be used yet; at AX3 and larger, where the dock has no 'Next:' line, what Import leads to.
    private var primaryHint: Text {
        if importing { return Text(verbatim: "") }
        if readySigner == nil {
            return Text("Enter a valid recovery phrase or secret key first.", tableName: "StellarOnboarding", comment: "Import a wallet, VoiceOver: the hint of the Import button while it can't be used yet")
        }
        return showsNextLine ? Text(verbatim: "") : Text(verbatim: liteTr(Self.next))
    }

    private var showsNextLine: Bool {
        OnboardingDock<EmptyView, EmptyView>.showsNextLine(dynamicTypeSize)
    }

    // MARK: - The input

    /// The buffer of the type on screen.
    private var currentText: String {
        kind == .phrase ? model.phraseBuffer : model.secretKeyBuffer
    }

    private var currentInput: ImportInput {
        ImportInput(kind: kind, text: currentText)
    }

    /// The field's binding. Only the user's typing writes through it, and only that marks an edit (the 'cleared' note
    /// goes): the root's wipe on background writes the buffers directly, so the note stays until the next keystroke.
    /// More than one character arriving at once is a paste from the field's own menu (or dictation), judged at once
    /// like the Paste button's: typing adds one character at a time, since nothing completes or corrects words here.
    private var textBinding: Binding<String> {
        Binding {
            currentText
        } set: { new in
            guard new != currentText, !importing else { return }
            if new.count - currentText.count > 1 { settled = Settled(input: ImportInput(kind: kind, text: new), pasted: true) }
            setBuffer(new)
            model.editedImport()
        }
    }

    /// The signer the field's input opens: only for the input on screen, or the one being imported.
    private var readySigner: StellarSigner? {
        guard let signer, importing || derivedFor == currentInput.normalized else { return nil }
        return signer
    }

    private func setBuffer(_ text: String) {
        switch kind {
        case .phrase: model.phraseBuffer = text
        case .secretKey: model.secretKeyBuffer = text
        }
    }

    private func clear() {
        guard !importing else { return }
        setBuffer("")
        model.editedImport()
    }

    /// A paste replaces the field and is checked at once, its errors included.
    private func paste(_ pasted: String) {
        guard !importing else { return }
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let input = ImportInput(kind: kind, text: text)
        settled = Settled(input: input, pasted: true)
        model.editedImport()
        if input == currentInput {
            // The same text again: no change restarts the check, so it is applied here.
            Task { await apply(input, settled: true, pasted: true) }
        } else {
            setBuffer(text)
        }
    }

    /// The input changed (typing, a paste, a switch, Clear or a wipe): the wallet of another input goes, and so does
    /// anything that held the old text, unless the key is being imported.
    private func inputChanged(to input: ImportInput) {
        if settled?.input != input { settled = nil }
        // Nothing left to judge: the footer clears at once rather than after the pause (Clear, a wipe, a switch).
        if StellarImportValidator.words(input.text).isEmpty, shownCheck != .empty { shownCheck = .empty }
        guard !importing, derivedFor != input.normalized, signer != nil || derivedFor != nil else { return }
        withAnimation(OnboardingMotion.settle(reduceMotion)) {
            signer = nil
            derivedFor = nil
            showFull = false
        }
    }

    /// Checks the input on screen: at once when it is settled, else after typing rests 150 ms (the word count, without
    /// judgement), then again at 600 ms (errors). Cancelled by the next change.
    private func validate() async {
        let input = currentInput
        if let settled, settled.input == input {
            await apply(input, settled: true, pasted: settled.pasted)
            return
        }
        guard await OnboardingTiming.pause(OnboardingTiming.validationDebounce) else { return }
        await apply(input, settled: false)
        guard await OnboardingTiming.pause(OnboardingTiming.wordErrorPause - OnboardingTiming.validationDebounce) else { return }
        await apply(input, settled: true)
    }

    /// Shows what the footer says about `input`, and derives its wallet when it is valid.
    private func apply(_ input: ImportInput, settled: Bool, pasted: Bool = false) async {
        guard input == currentInput else { return }
        if judge(input, settled: settled, pasted: pasted) == .valid { await derive(input) }
    }

    /// Puts what the footer says about `input` on screen at once, and returns the verdict. Only an error that wasn't
    /// on screen is announced: one that stays while typing goes on is never repeated.
    @discardableResult
    private func judge(_ input: ImportInput, settled: Bool, pasted: Bool = false) -> StellarImportCheck {
        let verdict = input.kind == .phrase ? StellarImportValidator.checkPhrase(input.text)
                                            : StellarImportValidator.checkSecretKey(input.text)
        let count = input.kind == .phrase ? StellarImportValidator.words(input.text).count : 0
        let next = StellarImportValidator.shown(verdict, kind: input.kind, wordCount: count, settled: settled, pasted: pasted,
                                                showing: shownCheck)
        if next != shownCheck {
            shownCheck = next
            if let message = Self.message(for: next) { OnboardingAnnounce.polite(liteTr(message)) }
        }
        return verdict
    }

    /// Derives `input`'s wallet once, off the main actor (a phrase's PBKDF2 is slow), and keeps it only if the input is
    /// still the one on screen. A check of the same input while it is being derived leaves it to the one running.
    private func derive(_ input: ImportInput) async {
        let key = input.normalized
        guard derivedFor != key, deriving != key else { return }
        deriving = key
        let found = try? await Task.detached(priority: .userInitiated) {
            try StellarImportValidator.signer(kind: key.kind, text: key.text)
        }.value
        if deriving == key { deriving = nil }
        guard key == currentInput.normalized, !importing, derivedFor != key else { return }
        withAnimation(OnboardingMotion.settle(reduceMotion)) {
            derivedFor = key
            signer = found
        }
        guard found != nil else { return }
        Haptics.success()
        OnboardingAnnounce.polite(liteTr(Self.walletFound))
    }

    private func toggleFull() {
        withAnimation(OnboardingMotion.settle(reduceMotion)) { showFull.toggle() }
    }

    /// Keeps the key in the Keychain and signs in with it. On success `importing` stays on: the container hands off to
    /// setup and wipes the buffers once this screen has left. The one refusal is the Keychain's
    /// (`Session.importStellar`): the input stays, and the error says what happened.
    private func runImport() {
        guard let signer = readySigner, !importing else { return }
        importing = true
        saveFailed = false
        model.importKind = kind
        Task {
            if await session.importStellar(signer) {
                Haptics.success()
            } else {
                model.importKind = nil
                importing = false
                // A wipe while saving (the app went to the background) left another input: its wallet goes too.
                if derivedFor != currentInput.normalized {
                    self.signer = nil
                    derivedFor = nil
                    showFull = false
                }
                withAnimation(OnboardingMotion.settle(reduceMotion)) { saveFailed = true }
                Haptics.error()
                OnboardingAnnounce.urgent(liteTr(Self.saveError))
            }
        }
    }

    // MARK: - Text

    /// "Recovery phrase": the switch's side and the phrase field's VoiceOver label.
    private static var phraseLabel: Text {
        Text("Recovery phrase", tableName: "StellarOnboarding", comment: "Import a wallet: the switch's side for a 12 or 24 word recovery phrase, and the VoiceOver label of the field it shows [tight]")
    }

    /// "Secret key": the switch's side and the key field's VoiceOver label.
    private static var keyLabel: Text {
        Text("Secret key", tableName: "StellarOnboarding", comment: "Import a wallet: the switch's side for a Stellar secret key, which starts with S, and the VoiceOver label of the field it shows. Stellar is never translated [tight]")
    }

    private static var typeLabel: Text {
        Text("Type", tableName: "StellarOnboarding", comment: "Import a wallet, VoiceOver: the label of the switch between a recovery phrase and a secret key (what kind of secret is entered)")
    }

    private static var phrasePrompt: Text {
        Text("Your 12 or 24 words", tableName: "StellarOnboarding", comment: "Import a wallet: the placeholder of the field for the recovery phrase (15, 18 and 21 words are accepted too)")
            .foregroundStyle(OnboardingColor.textSecondary)
    }

    private static var keyPrompt: Text {
        Text("Your secret key (S…)", tableName: "StellarOnboarding", comment: "Import a wallet: the placeholder of the field for the Stellar secret key. S… is how every key starts: keep it as it is. Stellar is never translated")
            .foregroundStyle(OnboardingColor.textSecondary)
    }

    /// "7 words": the footer's live count and the phrase field's VoiceOver value.
    private static func wordCount(_ count: Int) -> Text {
        Text("\(count) words", tableName: "StellarOnboarding", comment: "Import a wallet: the live count under the recovery phrase field while it is typed, and the field's VoiceOver value (the words themselves are never read). %lld is the number of words")
    }

    private static var walletFound: LocalizedStringResource {
        LocalizedStringResource("Wallet found", table: "StellarOnboarding", comment: "Import a wallet: the title of the card that shows the address the recovery phrase or secret key opens, before importing, and VoiceOver's announcement when it appears")
    }

    private static var showFullText: Text {
        Text("Show full address", tableName: "StellarOnboarding", comment: "Import a wallet: the link on the Wallet found card that shows the whole address in groups of four, and its VoiceOver action")
    }

    private static var hideFull: Text {
        Text("Hide full address", tableName: "StellarOnboarding", comment: "Import a wallet: the link on the Wallet found card that folds the whole address back to its short form, and its VoiceOver action")
    }

    private static var next: LocalizedStringResource {
        LocalizedStringResource("Next: DyorHQ gets this account ready.", table: "StellarOnboarding", comment: "Import a wallet: the line above the Import button saying what comes after it (setting the account up), and at the largest text sizes the button's VoiceOver hint. DyorHQ is never translated")
    }

    private static var importTitle: Text {
        Text("Import", tableName: "StellarOnboarding", comment: "Import a wallet: the button that keeps the key on this iPhone and signs in with it")
    }

    private static var importingTitle: Text {
        Text("Importing…", tableName: "StellarOnboarding", comment: "Import a wallet: the Import button's label, beside a spinner, while the key is being kept on this iPhone")
    }

    private static var saveError: LocalizedStringResource {
        LocalizedStringResource("Couldn't save the key on this iPhone. Nothing was sent. Try again.", table: "StellarOnboarding", comment: "Import a wallet: above the Import button, and announced, when this iPhone's Keychain refused to keep the key. Nothing left the phone")
    }

    /// The footer's error for `check`; nil for anything that isn't one.
    private static func message(for check: StellarImportCheck) -> LocalizedStringResource? {
        switch check {
        case .unknownWord(let position):
            return LocalizedStringResource("Word \(position) isn't a recovery phrase word.", table: "StellarOnboarding", comment: "Import a wallet: under the recovery phrase field when a word isn't one of the recovery phrase words. %lld is the word's position in the phrase (the word itself is never shown)")
        case .badLength:
            return LocalizedStringResource("A recovery phrase has 12, 15, 18, 21 or 24 words.", table: "StellarOnboarding", comment: "Import a wallet: under the recovery phrase field when its number of words is one no recovery phrase has")
        case .badPhrase:
            return LocalizedStringResource("That isn't a valid recovery phrase. Check each word and the order.", table: "StellarOnboarding", comment: "Import a wallet: under the recovery phrase field when every word is a recovery phrase word and the count is right, but the words don't make a valid phrase (a word or the order is wrong)")
        case .badSecretKey:
            return LocalizedStringResource("That isn't a valid secret key. It starts with S and has 56 characters.", table: "StellarOnboarding", comment: "Import a wallet: under the secret key field when the text isn't a Stellar secret key. S is the letter every key starts with: keep it as it is")
        case .empty, .counting, .valid:
            return nil
        }
    }
}

/// What Import's field types is exactly the keys pressed. SwiftUI turns off autocorrection and capitalization; the rest
/// has no SwiftUI modifier, so it is set on the UIKit view behind the field, as the email screen's password field sets
/// it: spell checking, smart quotes, smart dashes, smart insert and delete, and inline predictions off.
@MainActor
enum StellarImportTyping {
    /// Turns them off on `object`, the text field or text view that just took the keyboard (on Import, its own field is
    /// the only one), and has the keyboard read them again if any was on. Anything else is left alone.
    static func typeExactly(_ object: Any?) {
        if let field = object as? UITextField {
            let wasOn = field.spellCheckingType != .no || field.smartQuotesType != .no || field.smartDashesType != .no
                || field.smartInsertDeleteType != .no || field.inlinePredictionType != .no
            field.spellCheckingType = .no
            field.smartQuotesType = .no
            field.smartDashesType = .no
            field.smartInsertDeleteType = .no
            field.inlinePredictionType = .no
            if wasOn { field.reloadInputViews() }
        } else if let view = object as? UITextView {
            let wasOn = view.spellCheckingType != .no || view.smartQuotesType != .no || view.smartDashesType != .no
                || view.smartInsertDeleteType != .no || view.inlinePredictionType != .no
            view.spellCheckingType = .no
            view.smartQuotesType = .no
            view.smartDashesType = .no
            view.smartInsertDeleteType = .no
            view.inlinePredictionType = .no
            if wasOn { view.reloadInputViews() }
        }
    }
}

// MARK: - Shared with Watch an address

/// Import's and Watch's sizes that the shared tokens don't name, in points.
enum StellarFormLayout {
    /// The phrase field: at least four lines (120 pt with its insets), growing to eight (about 200 pt), then
    /// scrolling inside.
    static let phraseFieldHeight: CGFloat = 120
    static let phraseLines = 4...8
    /// A one-line field (the secret key, an address), with its insets.
    static let lineFieldHeight: CGFloat = 52
    /// Watch's address at the accessibility sizes: it wraps to a second line, then scrolls inside.
    static let addressLines = 1...2
    /// The text's inset from a field's trailing edge, clear of the 44 pt clear button and 8 pt beyond it: 52 pt, of
    /// which the field's own inset gives 16.
    static let clearInset: CGFloat = OnboardingLayout.touchTarget + Space.tight - OnboardingLayout.fieldPadding.width
    /// How far a found card rises as it comes in, and sinks as it goes.
    static let cardRise: CGFloat = Space.tight
    /// A full address is shown in groups of this many characters (56 = 14 × 4).
    static let addressGroup = 4
    /// Watch's eye node: its glyph, and the chip's least height.
    static let eyeGlyph: CGFloat = 18
    static let chipHeight: CGFloat = 24

    /// A field's `height` less its insets above and below: the least height of the text inside.
    static func inner(_ height: CGFloat) -> CGFloat {
        height - 2 * OnboardingLayout.fieldPadding.height
    }

    /// `address` in groups of four, a space between: "GAAA AAAA …".
    static func grouped(_ address: String) -> String {
        stride(from: 0, to: address.count, by: addressGroup).map { start in
            let from = address.index(address.startIndex, offsetBy: start)
            let to = address.index(from, offsetBy: addressGroup, limitedBy: address.endIndex) ?? address.endIndex
            return String(address[from..<to])
        }.joined(separator: " ")
    }
}

/// The row under Import's and Watch's field: the status at the leading edge (one line or several) and Paste at the
/// trailing; at accessibility sizes the status above Paste, so neither is squeezed.
struct StellarFieldFooter<Status: View, Paste: View>: View {
    private let status: Status
    private let paste: Paste
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(@ViewBuilder status: () -> Status, @ViewBuilder paste: () -> Paste) {
        self.status = status()
        self.paste = paste()
    }

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: Space.tight) {
                // In a container, which always exists, so an empty status still holds its place in the order.
                ZStack(alignment: .leading) { status }
                    .frame(maxWidth: .infinity, alignment: .leading)
                paste
            }
        } else {
            HStack(alignment: .top, spacing: Space.close) {
                ZStack(alignment: .leading) { status }
                    .frame(maxWidth: .infinity, minHeight: OnboardingLayout.touchTarget, alignment: .leading)
                paste
            }
        }
    }
}

/// A field's error in Attention with its triangle, wrapped by word in Korean.
struct StellarFieldError: View {
    private let message: LocalizedStringResource

    init(_ message: LocalizedStringResource) {
        self.message = message
    }

    var body: some View {
        Label {
            Paragraph(message)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(OnboardingColor.attention)
        }
        .modifier(ParagraphLabel())
        .font(.footnote)
        .foregroundStyle(OnboardingColor.attention)
    }
}

/// The system Paste button (no permission prompt): a capsule with its icon and title, at least 44 pt tall. It hands
/// the first string pasted to `onPaste` on the main actor.
///
/// The system draws its title and icon in white whatever the view asks (`foregroundStyle` is ignored), and fills the
/// capsule with the tint, or with its own mid grey when the tint is too light for white. So the fill is ink in light
/// mode (white on #18191B, 17.59:1) and Surface 2 in dark mode (white on #2C2D30, 13.77:1): ink there is near white,
/// which the system would swap for grey (3.00:1). Measured on the iOS 26.5 simulator.
struct StellarFieldPasteButton: View {
    private let onPaste: @MainActor (String) -> Void
    @Environment(\.colorScheme) private var colorScheme

    init(onPaste: @escaping @MainActor (String) -> Void) {
        self.onPaste = onPaste
    }

    var body: some View {
        StellarPasteControl(tint: colorScheme == .dark ? OnboardingColor.surface2 : OnboardingColor.textPrimary,
                            onPaste: onPaste)
    }
}

/// UIKit's paste control, set up as SwiftUI's PasteButton sets it up (icon and title, a capsule, the tint as its tint
/// colour, enabled as the view is) but sized here. SwiftUI's own holds the control at its drawn height, about 34 pt,
/// whatever frame it is given, so a frame around it only padded the layout and a tap just above or below the capsule
/// pasted nothing. This one is the touch target's height at least, and its whole frame takes the tap.
struct StellarPasteControl: UIViewRepresentable {
    let tint: Color
    let onPaste: @MainActor (String) -> Void

    func makeCoordinator() -> StellarPasteTarget {
        StellarPasteTarget(onPaste: onPaste)
    }

    func makeUIView(context: Context) -> UIPasteControl {
        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconAndLabel
        configuration.cornerStyle = .capsule
        let control = UIPasteControl(configuration: configuration)
        control.target = context.coordinator
        return control
    }

    func updateUIView(_ control: UIPasteControl, context: Context) {
        context.coordinator.onPaste = onPaste
        control.tintColor = UIColor(tint)
        control.isEnabled = context.environment.isEnabled
    }

    /// The control's own width, and its own height raised to the touch target's.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIPasteControl, context: Context) -> CGSize? {
        let size = uiView.intrinsicContentSize
        return CGSize(width: size.width, height: max(size.height, OnboardingLayout.touchTarget))
    }
}

/// What the paste control pastes into: plain text, of which the first string goes to `onPaste` on the main actor.
@MainActor
final class StellarPasteTarget: NSObject, UIPasteConfigurationSupporting {
    var pasteConfiguration: UIPasteConfiguration? = UIPasteConfiguration(forAccepting: NSString.self)
    var onPaste: @MainActor (String) -> Void

    init(onPaste: @escaping @MainActor (String) -> Void) {
        self.onPaste = onPaste
    }

    /// Whether the pasteboard holds text to paste. The control asks its target before it offers a paste, and stays dimmed
    /// without an answer.
    func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
        itemProviders.contains { $0.canLoadObject(ofClass: NSString.self) }
    }

    func paste(itemProviders: [NSItemProvider]) {
        guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
        let onPaste = onPaste
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? NSString else { return }
            let string = String(text)
            // The system may load the payload off the main thread.
            Task { @MainActor in onPaste(string) }
        }
    }
}
#endif
