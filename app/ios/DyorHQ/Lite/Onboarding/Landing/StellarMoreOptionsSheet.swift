// More options (the approved "Trailhead" spec): one calm, opaque list of the other ways in, grouped by what they do
// (use something you already have, or watch an address without signing in), in a bottom sheet over a scrim that
// follows the finger. It opens with no bounce; a row closes it completely first and only then acts, so a push or the
// system's passkey sheet never moves at the same time as it. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import SwiftUI

extension View {
    /// More options over this view while `isPresented`: `title`, then a row per option, grouped. Choosing a row closes
    /// the sheet and, once it has fully gone, calls `onChoose` with it (once, however many taps). Close, a tap on the
    /// scrim, Escape and a pull down close it without choosing.
    func stellarMoreOptionsSheet(isPresented: Binding<Bool>, title: Text, options: [StellarMoreOption],
                                 onChoose: @escaping (StellarMoreOption) -> Void) -> some View {
        modifier(StellarMoreOptionsSheet(isPresented: isPresented, title: title, options: options, onChoose: onChoose))
    }
}

/// More options' two groups, in their order. A group shows only the rows the build offers, and a group with no row
/// isn't shown at all, label included.
enum StellarMoreOptionsSection: CaseIterable, Hashable {
    /// Signing in with something the user already has: a wallet's recovery phrase or secret key, a passkey made
    /// before, an email account from before.
    case have
    /// Following an address read-only, without signing in.
    case watch

    /// One group as shown: its section and its rows, in order.
    struct Entry: Hashable {
        let section: StellarMoreOptionsSection
        let rows: [StellarMoreOption]
    }

    /// The rows the group can hold, in the order it shows them.
    var members: [StellarMoreOption] {
        switch self {
        case .have: [.importWallet, .existingPasskey, .email]
        case .watch: [.watch]
        }
    }

    /// The groups to show for `options`, each with its rows in the group's order; a group with none is left out.
    static func entries(for options: [StellarMoreOption]) -> [Entry] {
        allCases.compactMap { section in
            let rows = section.members.filter(options.contains)
            return rows.isEmpty ? nil : Entry(section: section, rows: rows)
        }
    }

    /// The group's label, over its rows.
    var label: Text {
        switch self {
        case .have:
            Text("Use what you already have", tableName: "StellarOnboarding", comment: "Onboarding, More options: the label over the rows that sign in with something the user already has (a wallet's recovery phrase or secret key, a passkey, an email account). It doesn't call an imported wallet an account")
        case .watch:
            Text("Without signing in", tableName: "StellarOnboarding", comment: "Onboarding, More options: the label over the Watch an address row, which follows a Stellar account's balances read-only. Stellar is a network's name, never translated")
        }
    }
}

/// The scrim's strength as the sheet moves: full while the sheet rests (or is pulled up), fading out in step as it is
/// pulled or slides down, gone once it is a whole height down.
enum StellarMoreOptionsScrim {
    static func level(pull: CGFloat, height: CGFloat) -> Double {
        guard height > 0 else { return 1 }
        return Double(min(max(1 - pull / height, 0), 1))
    }
}

/// The sheet's measures (the spec's More options).
private enum SheetMetrics {
    static let grabber = CGSize(width: 36, height: 5)
    /// The close button's circle and its glyph, inside a 44 × 44 target.
    static let closeCircle: CGFloat = 30
    static let closeGlyph: CGFloat = 13
    /// A row's glyph and the column it sits in.
    static let rowGlyph: CGFloat = 22
    static let rowGlyphColumn: CGFloat = 28
    /// The light sheet's shadow: 4 pt up, blurred over 24 pt (a shadow radius is half the blur).
    static let shadowY: CGFloat = -4
    static let shadowRadius: CGFloat = 12
    /// A drag moves this far before it counts.
    static let dragThreshold: CGFloat = 4
}

/// More options as a sheet that follows the finger (Motion's rules). Pulled down it tracks one to one; pulled up it
/// resists (`Motion.rubberBand`). Let go, it closes once pulled 40% of its height or flicked down (`Motion.dismisses`),
/// continuing at the finger's speed; anything else springs it back from that speed (`Motion.sheet`). A touch mid-settle
/// catches it (`Motion.grab`). With Reduce Motion it fades in and out where it is and never bounces. VoiceOver closes
/// it with Escape (two-finger Z) or Close; a hardware keyboard with Escape.
private struct StellarMoreOptionsSheet: ViewModifier {
    @Binding var isPresented: Bool
    let title: Text
    let options: [StellarMoreOption]
    let onChoose: (StellarMoreOption) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    /// How far the sheet is pulled down from where it rests, in points; under 0 while pulled up.
    @State private var pull: CGFloat = 0
    /// The sheet's and the scrim's opacity: below 1 only while they fade out with Reduce Motion.
    @State private var fade: Double = 1
    /// The sheet's height as laid out, down to the screen's bottom edge: the travel of a pull.
    @State private var height: CGFloat = 0
    /// A close is under way: nothing closes it again, chooses a row or drags it.
    @State private var closing = false
    /// Counts the presentations: a close still finishing from an earlier one does nothing to the next.
    @State private var presentation = 0
    /// What this drag is, decided at its first movement; nil while no drag is under way.
    @State private var drag: DragKind?
    /// The drag took hold mid-settle: the sheet follows it through `Motion.grab`, so it is caught, not snapped.
    @State private var catching = false
    /// A spring back after a drag is under way.
    @State private var settling = false
    /// Which spring back is the latest: an earlier one's completion, arriving late, finishes nothing.
    @State private var settleID = 0
    /// Where this drag took hold of the sheet: at rest, or, caught mid-settle, where it was drawn then.
    @State private var dragOrigin: CGFloat = 0
    /// Where the sheet is drawn, animation frames included.
    @State private var trace = SheetTrace()
    /// The sheet was dragged since a row was last touched: lifting the finger from that row doesn't choose it.
    @State private var dragged = false
    /// The rows are in a scroll view (the largest text sizes), and whether it is at its top.
    @State private var listScrolls = false
    @State private var atScrollTop = true
    /// Where the rows start, in the window: a drag that starts below this is in the scroll view.
    @State private var listTop: CGFloat = .greatestFiniteMagnitude
    /// A finger is on the sheet; it goes false however the drag ends, cancelled ones included.
    @GestureState private var touching = false
    @AccessibilityFocusState private var titleFocused: Bool

    private enum DragKind {
        /// The drag moves the sheet.
        case sheet
        /// The drag scrolls the rows, and the sheet ignores it to its end.
        case ignored
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                GeometryReader { proxy in
                    ZStack(alignment: .bottom) {
                        if isPresented {
                            scrim
                                .transition(.opacity)
                            panel(insets: proxy.safeAreaInsets, room: proxy.size.height)
                                .transition(reduceMotion ? .opacity : .move(edge: .bottom))
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottom)
                    // A tap opened it: it rises without a bounce (a fade with Reduce Motion).
                    .animation(OnboardingMotion.settle(reduceMotion), value: isPresented)
                }
                .ignoresSafeArea()
            }
            .onChange(of: isPresented) { _, _ in startOver() }
            .onChange(of: touching) { _, down in
                if !down { dragGone() }
            }
    }

    // MARK: - Views

    /// Black at 32% (light) or 48% (dark) over the whole screen, fading as the sheet goes down. A tap closes the sheet.
    private var scrim: some View {
        OnboardingColor.scrim
            .opacity(fade * StellarMoreOptionsScrim.level(pull: pull, height: height))
            .contentShape(Rectangle())
            .onTapGesture { dismiss() }
            .accessibilityHidden(true)
    }

    /// The sheet: grabber, header, then the groups of rows, hugging its content up to the screen's height less the
    /// top margin, past which its rows scroll. It runs down under the home indicator.
    private func panel(insets: EdgeInsets, room: CGFloat) -> some View {
        SheetHeightLimit(limit: room - max(Space.section, insets.top)) {
            VStack(spacing: 0) {
                grabber
                header
                list
            }
            .padding(.leading, insets.leading)
            .padding(.trailing, insets.trailing)
            .padding(.bottom, Space.base + insets.bottom)
        }
        .background(alignment: .top) { sheetBackground }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { dismiss() }
        .modifier(SheetOffset(pull: pull, trace: trace))
        .opacity(fade)
        .allowsHitTesting(!closing)
        .simultaneousGesture(sheetDrag)
        .task {
            // VoiceOver lands on the title once the sheet is up.
            guard await OnboardingTiming.pause(OnboardingTiming.screenSettled) else { return }
            titleFocused = true
        }
    }

    /// Opaque Surface with continuous 24 pt top corners. In light, a soft shadow above it; in dark, a 1 px hairline
    /// along its top edge, so it always reads lighter than what is behind it. It reaches past the screen's bottom by a
    /// whole height, so a pull upward never shows a gap under it.
    private var sheetBackground: some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: OnboardingLayout.sheetRadius, topTrailingRadius: OnboardingLayout.sheetRadius,
                                           style: .continuous)
        let edge = colorScheme == .dark ? 1 / displayScale : 0
        return ZStack(alignment: .top) {
            if edge > 0 {
                shape.fill(OnboardingColor.hairline)
            }
            shape.fill(OnboardingColor.surface)
                .offset(y: edge)
        }
        .clipShape(shape)
        .shadow(color: OnboardingColor.sheetShadow, radius: SheetMetrics.shadowRadius, y: SheetMetrics.shadowY)
        .padding(.bottom, -height)
        .accessibilityHidden(true)
    }

    /// A ControlBorder capsule, 8 pt below the top edge. Close and Escape are what VoiceOver has instead.
    private var grabber: some View {
        Capsule()
            .fill(OnboardingColor.controlBorder)
            .frame(width: SheetMetrics.grabber.width, height: SheetMetrics.grabber.height)
            .padding(.top, Space.tight)
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
    }

    /// The title (a header, where VoiceOver lands) and Close, whose 44 pt target sits wholly inside the sheet.
    private var header: some View {
        HStack(alignment: .center, spacing: Space.tight) {
            title
                .font(.title2.weight(.bold))
                .foregroundStyle(OnboardingColor.textPrimary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($titleFocused)
            Button {
                // A finger lifted from Close after it dragged the sheet ended a drag, not a tap.
                guard drag != .sheet, !dragged else { return }
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: SheetMetrics.closeGlyph, weight: .semibold))
                    .foregroundStyle(OnboardingColor.textSecondary)
                    .frame(width: SheetMetrics.closeCircle, height: SheetMetrics.closeCircle)
                    .background(OnboardingColor.surface2, in: Circle())
                    .frame(width: OnboardingLayout.touchTarget, height: OnboardingLayout.touchTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OnboardingCopy.close)
            .keyboardShortcut(.cancelAction)
            // The circle lines up with the gutter; its target reaches into it.
            .padding(.trailing, -(OnboardingLayout.touchTarget - SheetMetrics.closeCircle) / 2)
        }
        .frame(minHeight: OnboardingLayout.touchTarget)
        .padding(.top, Space.base)
        .padding(.horizontal, Space.gutter)
    }

    /// The groups as they are when they fit; in a scroll view when they don't (the largest text sizes). There a pull
    /// down moves the sheet only from the scroll view's top.
    private var list: some View {
        ViewThatFits(in: .vertical) {
            groups
            ScrollView {
                groups
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDisabled(drag == .sheet)
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y <= 0 } action: { _, top in
                atScrollTop = top
            }
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { listTop = $0 }
            .onAppear { listScrolls = true }
            .onDisappear {
                listScrolls = false
                atScrollTop = true
                listTop = .greatestFiniteMagnitude
            }
        }
    }

    private var groups: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(StellarMoreOptionsSection.entries(for: options), id: \.section) { entry in
                entry.section.label
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(OnboardingColor.textSecondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, Space.group)
                    .padding(.bottom, Space.tight)
                    .padding(.horizontal, Space.gutter)
                    .accessibilityAddTraits(.isHeader)
                ForEach(entry.rows.indices, id: \.self) { index in
                    if index > 0 {
                        // Between rows, from the titles' leading edge to the gutter.
                        Rectangle()
                            .fill(OnboardingColor.hairline)
                            .frame(height: OnboardingLayout.hairlineWidth)
                            .padding(.leading, Space.gutter + SheetMetrics.rowGlyphColumn + Space.base)
                            .padding(.trailing, Space.gutter)
                            .accessibilityHidden(true)
                    }
                    StellarMoreOptionRow(option: entry.rows[index], highlights: drag != .sheet,
                                         onPress: { dragged = false }, action: { choose(entry.rows[index]) })
                }
            }
        }
    }

    // MARK: - Closing

    /// Close, the scrim, Escape: closes without choosing.
    private func dismiss() {
        close(velocity: nil)
    }

    /// A row: a selection tick, then the sheet closes completely, and only then does the choice act. A second tap, or
    /// another row, while it closes does nothing; so does a finger lifted from a row after it dragged the sheet.
    private func choose(_ option: StellarMoreOption) {
        guard !closing, drag != .sheet, !dragged else { return }
        Haptics.selection()
        close(velocity: nil) { onChoose(option) }
    }

    /// Takes the sheet down and away, the way it came: on `Motion.settle` from a tap, at the finger's speed from a drag
    /// (`velocity`); a fade where it is with Reduce Motion. Then, with no animation, it is gone and back at rest, and
    /// `then` runs. Once only: a close under way ignores the next.
    private func close(velocity: CGFloat?, then: (() -> Void)? = nil) {
        guard isPresented, !closing else { return }
        closing = true
        settling = false
        settleID &+= 1
        let current = presentation
        let finish = {
            // A newer presentation began meanwhile: this close is over and must not touch it.
            guard presentation == current else { return }
            var quiet = Transaction()
            quiet.disablesAnimations = true
            withTransaction(quiet) {
                isPresented = false
                pull = 0
                fade = 1
                closing = false
            }
            then?()
        }
        if reduceMotion {
            withAnimation(OnboardingMotion.settle(true)) { fade = 0 } completion: { finish() }
        } else {
            let gone = height + Space.section
            let animation = velocity.map { Motion.spring(velocity: Motion.relativeVelocity($0, from: pull, to: gone), reduceMotion: false) }
                ?? OnboardingMotion.settle(false)
            withAnimation(animation) { pull = gone } completion: { finish() }
        }
    }

    /// A new presentation (or the sheet taken away from outside) starts from rest: no pull, no fade, no close or drag
    /// left over from before.
    private func startOver() {
        presentation &+= 1
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) {
            pull = 0
            fade = 1
        }
        closing = false
        settling = false
        settleID &+= 1
        drag = nil
        catching = false
        dragged = false
        // Cleared, so the next opening's move to the title is a change VoiceOver follows.
        titleFocused = false
    }

    // MARK: - Dragging

    private var sheetDrag: some Gesture {
        DragGesture(minimumDistance: SheetMetrics.dragThreshold, coordinateSpace: .global)
            .updating($touching) { _, down, _ in down = true }
            .onChanged { value in track(value) }
            .onEnded { value in release(velocity: value.velocity.height) }
    }

    private func track(_ value: DragGesture.Value) {
        guard !closing else { return }
        if drag == nil {
            // In rows that scroll, only a pull down from their top moves the sheet; any other drag there scrolls them.
            let inScroll = listScrolls && value.startLocation.y >= listTop
            let pullsDown = value.translation.height > 0 && abs(value.translation.height) > abs(value.translation.width)
            guard !inScroll || (atScrollTop && pullsDown) else {
                drag = .ignored
                return
            }
            drag = .sheet
            dragged = true
            // Taken hold of mid-settle: the drag starts where the sheet is drawn, not at rest (above rest it starts at
            // rest, since that part was resisted); the settle is over, and its completion no longer acts.
            dragOrigin = settling ? max(trace.pull, 0) : 0
            catching = settling
            settling = false
            settleID &+= 1
        }
        guard drag == .sheet else { return }
        let moved = dragOrigin + value.translation.height
        let next = moved >= 0 ? moved : Motion.rubberBand(moved, dimension: height)
        if catching {
            withAnimation(Motion.grab) { pull = next }
        } else {
            pull = next
        }
    }

    private func release(velocity: CGFloat) {
        let kind = drag
        endDrag()
        guard kind == .sheet, !closing else { return }
        if Motion.dismisses(distance: pull, velocity: velocity, travel: height) {
            close(velocity: velocity)
        } else {
            springBack(velocity: velocity)
        }
    }

    /// The drag went without an end (the system cancelled it): the sheet closes if it was pulled far enough, and
    /// springs back otherwise. After a normal end `release` has already run, and this does nothing.
    private func dragGone() {
        guard let kind = drag else { return }
        endDrag()
        guard kind == .sheet, !closing else { return }
        if Motion.dismisses(distance: pull, velocity: 0, travel: height) {
            close(velocity: 0)
        } else {
            springBack(velocity: 0)
        }
    }

    /// The drag is over. Its "dragged" mark lasts to the end of this event, so the row under the finger, whose release
    /// arrives with it, doesn't take the lift as a tap; the next touch is a tap again.
    private func endDrag() {
        drag = nil
        catching = false
        Task { @MainActor in dragged = false }
    }

    /// Back to rest from the finger's speed, with the sheet's little bounce (an ease-out with Reduce Motion).
    private func springBack(velocity: CGFloat) {
        settling = true
        settleID &+= 1
        let id = settleID
        withAnimation(Motion.sheet(velocity: Motion.relativeVelocity(velocity, from: pull, to: 0), reduceMotion: reduceMotion)) {
            pull = 0
        } completion: {
            if settleID == id { settling = false }
        }
    }
}

/// One way in: its glyph on the title's first baseline, the title over its detail (which wraps freely), and a
/// chevron. VoiceOver reads it as one button: the title, with the detail as its hint.
private struct StellarMoreOptionRow: View {
    let option: StellarMoreOption
    /// Whether a press shows: not while the finger is dragging the sheet.
    let highlights: Bool
    /// A finger came down on the row.
    let onPress: () -> Void
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: Space.base) {
                HStack(alignment: .firstTextBaseline, spacing: Space.base) {
                    Image(systemName: option.symbol)
                        .font(.system(size: SheetMetrics.rowGlyph))
                        .foregroundStyle(OnboardingColor.textPrimary)
                        .frame(width: SheetMetrics.rowGlyphColumn)
                    VStack(alignment: .leading, spacing: Space.hair) {
                        option.rowTitle
                            .font(.body.weight(.semibold))
                            .foregroundStyle(OnboardingColor.textPrimary)
                        Paragraph(option.rowDetail)
                            .font(.subheadline)
                            .foregroundStyle(OnboardingColor.textSecondary)
                    }
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(OnboardingColor.controlBorder)
            }
            .padding(.vertical, Space.close)
            .padding(.horizontal, Space.gutter)
            .frame(maxWidth: .infinity, minHeight: OnboardingLayout.rowMinHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(StellarMoreOptionRowStyle(highlights: highlights, onPress: onPress))
        .accessibilityLabel(option.rowTitle)
        .accessibilityHint(OnboardingCopy.text(option.rowDetail))
    }
}

/// A row's press: Surface2 behind it while the finger is down (not while it drags the sheet), and word that a touch
/// began, which makes the row tappable again after a drag.
private struct StellarMoreOptionRowStyle: ButtonStyle {
    let highlights: Bool
    let onPress: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                if configuration.isPressed && highlights {
                    OnboardingColor.surface2
                }
            }
            .onChange(of: configuration.isPressed) { _, down in
                if down { onPress() }
            }
    }
}

/// How far down the sheet was last drawn. A drag reads it when it takes hold mid-settle; nothing observes it, so noting
/// a frame redraws nothing.
@MainActor
private final class SheetTrace {
    var pull: CGFloat = 0
}

/// Moves the sheet `pull` down. While `pull` animates this runs for every frame, and each drawn value is noted in
/// `trace`.
private struct SheetOffset: ViewModifier, Animatable {
    var pull: CGFloat
    let trace: SheetTrace

    var animatableData: CGFloat {
        get { pull }
        set { pull = newValue }
    }

    func body(content: Content) -> some View {
        trace.pull = pull
        return content.offset(y: pull)
    }
}

/// Proposes at most `limit` in height to its one subview and takes that subview's own size: the sheet hugs its rows
/// and grows only up to the limit, where they scroll.
private struct SheetHeightLimit: Layout {
    let limit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let height = max(min(proposal.height ?? limit, limit), 0)
        return subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

private extension StellarMoreOption {
    /// The row's glyph: one monochrome SF Symbol.
    var symbol: String {
        switch self {
        case .importWallet: "text.word.spacing"
        case .existingPasskey: "person.badge.key"
        case .email: "envelope"
        case .watch: "eye"
        }
    }

    var rowTitle: Text {
        switch self {
        case .importWallet:
            Text("Recovery phrase or secret key", tableName: "StellarOnboarding", comment: "Onboarding, More options: a row of the sheet that opens Import a wallet, to bring a Stellar wallet the user already has from its recovery phrase (12 or 24 words) or its secret key (S…). Stellar and S… are never translated")
        case .existingPasskey:
            Text("I already have a passkey", tableName: "StellarOnboarding", comment: "Onboarding, More options: a row of the sheet that signs in with a DyorHQ passkey the user made before. Use the system's word for passkey, naming no provider")
        case .email:
            Text("Email and password", tableName: "StellarOnboarding", comment: "Onboarding, More options: a row of the sheet that signs in to an account made with an email and a password in an earlier version of DyorHQ")
        case .watch:
            OnboardingCopy.text(OnboardingCopy.watchAnAddress)
        }
    }

    /// The line under the title, also VoiceOver's hint.
    var rowDetail: LocalizedStringResource {
        switch self {
        case .importWallet:
            OnboardingCopy.bringWallet
        case .existingPasskey:
            LocalizedStringResource("Sign in with the passkey you made before.", table: "StellarOnboarding", comment: "Onboarding, More options: under I already have a passkey, a row of the sheet. It names no provider, since the passkey may be saved anywhere")
        case .email:
            LocalizedStringResource("Only for accounts made with an email before.", table: "StellarOnboarding", comment: "Onboarding, More options: under Email and password, a row of the sheet. It is only for accounts made with an email and a password in an earlier version of DyorHQ; new accounts by email use Continue with email, a door of the first screen, with a code")
        case .watch:
            OnboardingCopy.followAccount
        }
    }
}
#endif
