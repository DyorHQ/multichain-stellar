// Onboarding's controls (the approved "Trailhead" spec): one button language for the doors and every primary, the
// link, the wordmark, the glyph node, the Testnet badge, the note, a field's clear button, and the card, field and
// canvas surfaces. Colours from `OnboardingColor`, sizes from `OnboardingLayout`. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import SwiftUI

/// Every door and primary button: a full-width rounded rectangle at least 52 pt tall whose label wraps (never cut,
/// never shrunk). A press settles in to 0.98 with a light knock, under an overlay that also covers the Google "G".
struct OnboardingButtonStyle: ButtonStyle {
    enum Fill {
        /// The one filled action: BrandAct with OnBrandAct.
        case brand
        /// Sign in with Apple: black on white in light, white on black in dark.
        case apple
        /// Google's own: its fill, a 1 pt stroke and its label colour.
        case google
        /// A sign-in of DyorHQ's own beside the brand ones (email): Surface with a ControlBorder hairline and TextPrimary.
        case neutral
        /// Busy or not yet possible: DisabledFill with DisabledLabel.
        case disabled
    }

    private let fill: Fill

    init(_ fill: Fill) {
        self.fill = fill
    }

    func makeBody(configuration: Configuration) -> some View {
        OnboardingButtonBody(configuration: configuration, fill: fill)
    }
}

private struct OnboardingButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let fill: OnboardingButtonStyle.Fill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: OnboardingLayout.buttonRadius, style: .continuous)
        let pressed = configuration.isPressed
        configuration.label
            .font(.body.weight(.semibold))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(labelColor)
            .padding(.horizontal, OnboardingLayout.buttonPadding.width)
            .padding(.vertical, OnboardingLayout.buttonPadding.height)
            .frame(maxWidth: .infinity, minHeight: OnboardingLayout.buttonHeight)
            .background(fillColor, in: shape)
            .overlay {
                if fill == .google {
                    shape.strokeBorder(OnboardingColor.googleStroke, lineWidth: OnboardingLayout.hairlineWidth)
                } else if fill == .neutral {
                    shape.strokeBorder(OnboardingColor.controlBorder, lineWidth: OnboardingLayout.hairlineWidth)
                }
            }
            .overlay {
                if pressed {
                    shape.fill(fill == .apple ? OnboardingColor.applePressedOverlay : OnboardingColor.pressedOverlay)
                }
            }
            .contentShape(shape)
            .scaleEffect(pressed && !reduceMotion ? OnboardingLayout.pressedScale : 1)
            .animation(Motion.grab, value: pressed)
            .onChange(of: pressed) { _, down in
                if down { Haptics.impact(.light) }
            }
    }

    private var fillColor: Color {
        switch fill {
        case .brand: OnboardingColor.brandAct
        case .apple: OnboardingColor.appleFill
        case .google: OnboardingColor.googleFill
        case .neutral: OnboardingColor.surface
        case .disabled: OnboardingColor.disabledFill
        }
    }

    private var labelColor: Color {
        switch fill {
        case .brand: OnboardingColor.onBrandAct
        case .apple: OnboardingColor.appleLabel
        case .google: OnboardingColor.googleLabel
        case .neutral: OnboardingColor.textPrimary
        case .disabled: OnboardingColor.disabledLabel
        }
    }
}

/// A step's one primary button. Busy shows a spinner beside the title and turns it disabled, as does `isEnabled` false;
/// a new `titleID` crossfades the title. It plays no haptic of its own unless asked (`haptic`), unlike `PrimaryButton`.
struct OnboardingPrimaryButton: View {
    enum Haptic {
        case none, commit, success
    }

    private let title: Text
    private let titleID: AnyHashable?
    private let isBusy: Bool
    private let isEnabled: Bool
    private let haptic: Haptic
    private let action: () -> Void

    init(_ title: Text, titleID: AnyHashable? = nil, isBusy: Bool = false, isEnabled: Bool = true, haptic: Haptic = .none,
         action: @escaping () -> Void) {
        self.title = title
        self.titleID = titleID
        self.isBusy = isBusy
        self.isEnabled = isEnabled
        self.haptic = haptic
        self.action = action
    }

    var body: some View {
        Button {
            switch haptic {
            case .none: break
            case .commit: Haptics.commit()
            case .success: Haptics.success()
            }
            action()
        } label: {
            HStack(spacing: Space.tight) {
                if isBusy {
                    // Hidden from VoiceOver, which would read it as the button's value ("1") after the busy title.
                    ProgressView().tint(OnboardingColor.disabledLabel).accessibilityHidden(true)
                }
                title.id(titleID).transition(.opacity)
            }
        }
        .buttonStyle(OnboardingButtonStyle(isBusy || !isEnabled ? .disabled : .brand))
        .disabled(isBusy || !isEnabled)
        .animation(OnboardingMotion.crossfade, value: titleID)
    }
}

/// A text link in BrandAct: a full-width 44 pt target, dimmed while pressed, and dimmed further (as the disabled doors
/// are) while `.disabled`.
struct OnboardingLinkButton: View {
    private let title: Text
    private let alignment: Alignment
    private let action: () -> Void

    init(_ title: Text, alignment: Alignment = .center, action: @escaping () -> Void) {
        self.title = title
        self.alignment = alignment
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            title
                .font(.body.weight(.semibold))
                .foregroundStyle(OnboardingColor.brandAct)
                .frame(maxWidth: .infinity, minHeight: OnboardingLayout.touchTarget, alignment: alignment)
                .contentShape(Rectangle())
        }
        .buttonStyle(OnboardingLinkStyle())
    }
}

private struct OnboardingLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        OnboardingLinkBody(configuration: configuration)
    }
}

/// The link's look: its label's own colour at rest, dimmed while pressed, and at the disabled doors' opacity while it
/// can't be used, so a link that does nothing never looks live.
private struct OnboardingLinkBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label.opacity(opacity)
    }

    private var opacity: Double {
        guard isEnabled else { return OnboardingLayout.disabledOpacity }
        return configuration.isPressed ? OnboardingLayout.pressedLinkOpacity : 1
    }
}

/// DyorHQ's wordmark, 120 × 40 in TextPrimary: the launch screen's and Landing's, in the same frame. VoiceOver reads
/// the app's name as a header.
struct OnboardingWordmark: View {
    init() {}

    var body: some View {
        Image(.wordmark)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: OnboardingLayout.wordmark.width, height: OnboardingLayout.wordmark.height)
            .foregroundStyle(OnboardingColor.textPrimary)
            .accessibilityLabel(Text(verbatim: SupportLinks.name))
            .accessibilityAddTraits(.isHeader)
    }
}

/// A glyph in a circle (the hero's stops, Ready's choices, Blocked's key). Decorative: VoiceOver skips it.
struct OnboardingNode: View {
    private let systemImage: String
    private let diameter: CGFloat
    private let glyph: CGFloat
    private let fill: Color
    private let stroke: Color
    private let strokeWidth: CGFloat
    private let glyphColor: Color

    init(systemImage: String, diameter: CGFloat, glyph: CGFloat, fill: Color = OnboardingColor.canvas,
         stroke: Color = OnboardingColor.controlBorder, strokeWidth: CGFloat = 1, glyphColor: Color = OnboardingColor.textPrimary) {
        self.systemImage = systemImage
        self.diameter = diameter
        self.glyph = glyph
        self.fill = fill
        self.stroke = stroke
        self.strokeWidth = strokeWidth
        self.glyphColor = glyphColor
    }

    var body: some View {
        Circle()
            .fill(fill)
            .overlay(Circle().strokeBorder(stroke, lineWidth: strokeWidth))
            .overlay {
                Image(systemName: systemImage)
                    .font(.system(size: glyph, weight: .medium))
                    .foregroundStyle(glyphColor)
            }
            .frame(width: diameter, height: diameter)
            .accessibilityHidden(true)
    }
}

/// "Testnet" in onboarding's own look: .caption semibold on the badge colours, radius 6. The shared `TestnetBadge`
/// elsewhere keeps its look; this one reads the same text (`TestnetBadge.name`) and is spoken the same way.
struct OnboardingTestnetBadge: View {
    init() {}

    var body: some View {
        TestnetBadge.name
            .font(.caption.weight(.semibold))
            .foregroundStyle(OnboardingColor.testnetBadgeText)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, OnboardingLayout.badgePadding.width)
            .padding(.vertical, OnboardingLayout.badgePadding.height)
            .frame(minHeight: OnboardingLayout.badgeMinHeight)
            .background(OnboardingColor.testnetBadgeFill,
                        in: RoundedRectangle(cornerRadius: OnboardingLayout.badgeRadius, style: .continuous))
            .accessibilityLabel(Text(verbatim: TestnetBadge.spoken))
    }
}

/// A quiet line of explanation in TextSecondary, wrapped by word in Korean (`Paragraph`).
struct OnboardingNote: View {
    private let message: LocalizedStringResource

    init(_ message: LocalizedStringResource) {
        self.message = message
    }

    var body: some View {
        Paragraph(message)
            .font(.subheadline)
            .foregroundStyle(OnboardingColor.textSecondary)
    }
}

/// The clear button inside a field: an x in a circle, 17 pt in TextSecondary, in a 44 × 44 target.
struct OnboardingClearButton: View {
    private let action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
    }

    var body: some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: OnboardingLayout.clearGlyph))
                .foregroundStyle(OnboardingColor.textSecondary)
                .frame(width: OnboardingLayout.touchTarget, height: OnboardingLayout.touchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OnboardingCopy.text(OnboardingCopy.clear))
    }
}

extension View {
    /// A card: Surface on radius 16 with a 1 pt hairline edge, and no shadow.
    func onboardingCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: OnboardingLayout.cardRadius, style: .continuous)
        return background(OnboardingColor.surface, in: shape)
            .overlay(shape.strokeBorder(OnboardingColor.hairline, lineWidth: OnboardingLayout.hairlineWidth))
    }

    /// A text field: Surface on radius 12 with a 1 pt ControlBorder edge, 2 pt in TextPrimary while `focused`.
    func onboardingField(focused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: OnboardingLayout.fieldRadius, style: .continuous)
        return padding(.horizontal, OnboardingLayout.fieldPadding.width)
            .padding(.vertical, OnboardingLayout.fieldPadding.height)
            .background(OnboardingColor.surface, in: shape)
            .overlay(shape.strokeBorder(focused ? OnboardingColor.textPrimary : OnboardingColor.controlBorder,
                                        lineWidth: focused ? OnboardingLayout.fieldFocusBorder : OnboardingLayout.fieldBorder))
            .foregroundStyle(OnboardingColor.textPrimary)
    }

    /// Onboarding's canvas behind the view, out to the screen's edges.
    func onboardingCanvas() -> some View {
        background(OnboardingColor.canvas.ignoresSafeArea())
    }
}
#endif
