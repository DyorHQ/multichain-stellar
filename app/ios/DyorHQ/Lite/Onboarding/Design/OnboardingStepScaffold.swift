// The step template (the approved "Trailhead" spec) every screen after sign-in uses: the progress track at the top on
// the canvas up to the status bar, the step's content scrolling between it and the dock, a 24 pt canvas fade above the
// dock, an accessory slot for the signed-in card 12 pt above the primary, and the dock itself: an optional centred
// 'Next:' line, the one primary button, and a secondary slot that collapses while the keyboard is up (8 pt gap) or at
// AX3 and larger where allowed. On a 393 × 852 iPhone at Large: track 67-87, title at 111, primary 718-770, slot
// 774-818. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import SwiftUI

/// The progress track, 112 × 20: a line through two or three waypoints, ink up to the current one, the current one
/// marked by the purple capsule (where the hero's traveller lands), finished ones filled, a skipped one ringed in ink.
/// VoiceOver reads it as one element: "Progress, Test XLM, 2 of 3".
struct OnboardingTrack: View {
    /// The track's state, 1-based: `total` waypoints (3 on testnet, else 2), `current` is the step on screen.
    struct Model: Equatable {
        var total: Int
        var current: Int
        var filled: Set<Int>
        var skipped: Set<Int>
    }

    private let model: Model
    private let entrance: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(OnboardingFlight.self) private var flight: OnboardingFlight?
    @State private var appeared = false

    /// `entrance`: the line and discs fade in after the step (`OnboardingTiming.trackDelay`); the capsule never does.
    init(_ model: Model, entrance: Bool = false) {
        self.model = model
        self.entrance = entrance
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                segment(to: OnboardingLayout.trackSize.width - OnboardingLayout.trackInset, color: OnboardingColor.controlBorder)
                // The ink: it grows to the next waypoint, or crossfades to its new length with Reduce Motion.
                segment(to: x(model.current), color: OnboardingColor.textPrimary)
                    .id(reduceMotion ? model.current : 0)
                    .transition(.opacity)
                ForEach(1...max(1, model.total), id: \.self) { waypoint in
                    if !isCapsule(waypoint) { disc(waypoint) }
                }
            }
            .onboardingEntrance(!entrance || appeared, plays: entrance, delay: OnboardingTiming.trackDelay)
            capsule
        }
        .frame(width: OnboardingLayout.trackSize.width, height: OnboardingLayout.trackSize.height, alignment: .topLeading)
        .animation(OnboardingMotion.settle(reduceMotion), value: model)
        .onAppear { appeared = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.progress)
        .accessibilityValue(Text("\(stepName), \(model.current) of \(model.total)", tableName: "StellarOnboarding", comment: "Onboarding, VoiceOver: the progress track's value. %1$@ is the step's name (Account, Test XLM, Ready), %2$lld its number and %3$lld the number of steps"))
        .modifier(SkippedContent(skipped: model.skipped.contains(2)))
    }

    /// The centre line's y.
    private var midY: CGFloat { OnboardingLayout.trackSize.height / 2 }

    /// Waypoint `index`'s centre x: 4 and 108 for the ends, evenly between them.
    private func x(_ index: Int) -> CGFloat {
        let first = OnboardingLayout.trackInset
        let last = OnboardingLayout.trackSize.width - OnboardingLayout.trackInset
        guard model.total > 1 else { return first }
        let clamped = min(max(index, 1), model.total)
        return first + (last - first) * CGFloat(clamped - 1) / CGFloat(model.total - 1)
    }

    /// Whether waypoint `index` shows the capsule: the current one, while it isn't filled.
    private func isCapsule(_ index: Int) -> Bool {
        index == model.current && !model.filled.contains(index)
    }

    private func segment(to end: CGFloat, color: Color) -> some View {
        Rectangle()
            .fill(color)
            .frame(width: max(0, end - OnboardingLayout.trackInset), height: OnboardingLayout.trackLine)
            .offset(x: OnboardingLayout.trackInset, y: midY - OnboardingLayout.trackLine / 2)
    }

    @ViewBuilder
    private func disc(_ index: Int) -> some View {
        let size = OnboardingLayout.trackWaypoint
        Group {
            if model.filled.contains(index) {
                Circle().fill(OnboardingColor.textPrimary)
            } else if model.skipped.contains(index) {
                Circle().fill(OnboardingColor.canvas)
                    .overlay(Circle().strokeBorder(OnboardingColor.textPrimary, lineWidth: OnboardingLayout.trackLine))
            } else {
                Circle().fill(OnboardingColor.canvas)
                    .overlay(Circle().strokeBorder(OnboardingColor.controlBorder, lineWidth: OnboardingLayout.trackLine))
            }
        }
        .frame(width: size, height: size)
        .offset(x: x(index) - size / 2, y: midY - size / 2)
    }

    /// "You are here". It slides between waypoints, or fades from one to the next with Reduce Motion; it hides over a
    /// filled waypoint and while the traveller is flying onto it. One view for the track's life, so after hiding over
    /// a filled waypoint it still slides on to the next one rather than fading in there.
    private var capsule: some View {
        let size = OnboardingLayout.trackCapsule
        return Capsule()
            .fill(OnboardingColor.brandAct)
            .frame(width: size.width, height: size.height)
            .onboardingFlightDestination()
            .opacity(isCapsule(model.current) && flight?.hidesTrackCapsule != true ? 1 : 0)
            .offset(x: x(model.current) - size.width / 2, y: midY - size.height / 2)
            .id(reduceMotion ? model.current : 0)
            .transition(.opacity)
    }

    /// The current step's name, for VoiceOver.
    private var stepName: Text {
        if model.current == 1 { return Self.account }
        if model.current == model.total { return Self.ready }
        return Self.testXLM
    }

    private static let progress = Text("Progress")
    private static let account = Text("Account")
    private static let testXLM = Text("Test XLM", tableName: "StellarOnboarding", comment: "Onboarding, VoiceOver only: the second step's name on the progress track, getting test XLM. XLM is never translated")
    private static let ready = Text("Ready", tableName: "StellarOnboarding", comment: "Onboarding, VoiceOver only: the last step's name on the progress track, the account is ready")
    private static let skipped = Text("Skipped", tableName: "StellarOnboarding", comment: "Onboarding, VoiceOver only: the test XLM step was skipped or wasn't offered")

    /// "Test XLM: Skipped", as VoiceOver's more content, while the second step was skipped.
    private struct SkippedContent: ViewModifier {
        let skipped: Bool

        func body(content: Content) -> some View {
            if skipped {
                content.accessibilityCustomContent(OnboardingTrack.testXLM, OnboardingTrack.skipped)
            } else {
                content
            }
        }
    }
}

/// The bottom of a step: the 'Next:' line (hidden at AX3 and larger, where the screen moves it into its content), the
/// one primary button, and the secondary slot below it. The slot keeps its 44 pt even when empty (`.reserved`), so
/// the primary never moves; it collapses while the keyboard is up, and at AX3 and larger where the screen allows it
/// (`.collapsesAtAX3`).
struct OnboardingDock<Primary: View, Secondary: View>: View {
    enum Slot: Equatable {
        /// Always 44 pt under the primary, empty or not (unless the keyboard is up).
        case reserved
        /// Also gone at AX3 and larger.
        case collapsesAtAX3
    }

    private let next: LocalizedStringResource?
    private let slot: Slot
    private let keyboardUp: Bool
    private let primary: Primary
    private let secondary: Secondary
    @Environment(\.dynamicTypeSize) private var size

    init(next: LocalizedStringResource? = nil, slot: Slot = .reserved, keyboardUp: Bool = false, @ViewBuilder primary: () -> Primary,
         @ViewBuilder secondary: () -> Secondary) {
        self.next = next
        self.slot = slot
        self.keyboardUp = keyboardUp
        self.primary = primary()
        self.secondary = secondary()
    }

    /// Whether the 'Next:' line shows in the dock: not at AX3 and larger.
    static func showsNextLine(_ size: DynamicTypeSize) -> Bool {
        size < .accessibility3
    }

    /// Whether the secondary slot shows: never while the keyboard is up, and not at AX3 and larger for
    /// `.collapsesAtAX3`.
    static func showsSlot(_ slot: Slot, keyboardUp: Bool, size: DynamicTypeSize) -> Bool {
        !keyboardUp && !(slot == .collapsesAtAX3 && size >= .accessibility3)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let next, Self.showsNextLine(size) {
                Paragraph(next)
                    .font(.footnote)
                    .foregroundStyle(OnboardingColor.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, OnboardingLayout.nextLineGap)
            }
            primary
            if Self.showsSlot(slot, keyboardUp: keyboardUp, size: size) {
                Color.clear.frame(height: OnboardingLayout.dockGap)
                // In a container, which always exists: a frame on an empty secondary (an EmptyView, or an `if` that is
                // false) applies to no view and takes no space, and the primary would drop 44 pt.
                ZStack { secondary }
                    .frame(maxWidth: .infinity, minHeight: OnboardingLayout.secondarySlot)
            } else if keyboardUp {
                Color.clear.frame(height: OnboardingLayout.keyboardGap)
            }
        }
        .padding(.horizontal, Space.gutter)
        .background(OnboardingColor.canvas.ignoresSafeArea(edges: .bottom))
    }
}

extension OnboardingDock where Secondary == EmptyView {
    /// A dock whose secondary slot stays empty (still 44 pt for `.reserved`).
    init(next: LocalizedStringResource? = nil, slot: Slot = .reserved, keyboardUp: Bool = false, @ViewBuilder primary: () -> Primary) {
        self.init(next: next, slot: slot, keyboardUp: keyboardUp, primary: primary, secondary: { EmptyView() })
    }
}

/// A step's screen: the track (nil: none, as on Blocked) on the canvas up to the status bar, the content scrolling
/// between it and the dock, the canvas fade, the accessory (the signed-in card, 12 pt above the primary: give it that
/// bottom padding) and the dock, on the canvas under the home indicator. The scroll content's bottom inset grows with
/// the accessory. VoiceOver reads the track, then the content, then the accessory and the dock.
struct OnboardingStepScaffold<Content: View, Accessory: View, Dock: View>: View {
    private let track: OnboardingTrack.Model?
    private let trackEntrance: Bool
    private let topPadding: CGFloat?
    private let content: Content
    private let accessory: Accessory
    private let dock: Dock

    /// `topPadding`: the content's top inset (0 under a track, 24 without one, unless given).
    init(track: OnboardingTrack.Model?, trackEntrance: Bool = false, topPadding: CGFloat? = nil, @ViewBuilder content: () -> Content,
         @ViewBuilder accessory: () -> Accessory, @ViewBuilder dock: () -> Dock) {
        self.track = track
        self.trackEntrance = trackEntrance
        self.topPadding = topPadding
        self.content = content()
        self.accessory = accessory()
        self.dock = dock()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, topPadding ?? (track == nil ? OnboardingLayout.noTrackTop : 0))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .accessibilitySortPriority(2)
        .safeAreaInset(edge: .top, spacing: 0) {
            // VoiceOver finds only the track here, first; nothing at all without one. The priority sits on the track
            // itself and the canvas is hidden: on the container it would turn the canvas into an empty element.
            VStack(spacing: 0) {
                if let track {
                    OnboardingTrack(track, entrance: trackEntrance)
                        .accessibilitySortPriority(3)
                        .frame(maxWidth: .infinity)
                        .padding(.top, OnboardingLayout.trackTop)
                        .padding(.bottom, OnboardingLayout.trackToTitle)
                }
            }
            .frame(maxWidth: .infinity)
            .background(OnboardingColor.canvas.ignoresSafeArea(edges: .top).accessibilityHidden(true))
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                LinearGradient(colors: [OnboardingColor.canvas.opacity(0), OnboardingColor.canvas], startPoint: .top, endPoint: .bottom)
                    .frame(height: OnboardingLayout.dockFade)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                accessory
                    .padding(.horizontal, Space.gutter)
                    .accessibilitySortPriority(1)
                dock
            }
        }
        .background(OnboardingColor.canvas.ignoresSafeArea())
        .accessibilityElement(children: .contain)
    }
}

extension OnboardingStepScaffold where Accessory == EmptyView {
    /// A step with no accessory.
    init(track: OnboardingTrack.Model?, trackEntrance: Bool = false, topPadding: CGFloat? = nil, @ViewBuilder content: () -> Content,
         @ViewBuilder dock: () -> Dock) {
        self.init(track: track, trackEntrance: trackEntrance, topPadding: topPadding, content: content, accessory: { EmptyView() }, dock: dock)
    }
}
#endif
