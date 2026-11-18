// Onboarding's design tokens (the approved "Trailhead" spec): its colours, light and dark, as code; the WCAG contrast
// the spec cites, computed from those same values; and its fixed sizes. Onboarding never holds a hex or a size of its
// own: it reads `OnboardingColor` and `OnboardingLayout`. Canvas equals the asset catalog's LaunchBackground, so the
// first frame matches the system launch screen. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import SwiftUI

/// One colour of the spec, with its light and dark values (0xRRGGBB, sRGB). `OnboardingColor` holds the colours to draw
/// with; a test pins every value and every contrast pair the spec cites.
enum OnboardingToken: String, CaseIterable, Sendable {
    case canvas, surface, surface2, hairline, controlBorder, textPrimary, textSecondary, brandAct, onBrandAct, disabledFill,
         disabledLabel, testnetBadgeFill, testnetBadgeText, positive, negative, attention, appleFill, appleLabel, googleFill,
         googleStroke, googleLabel

    /// The value in the light appearance, 0xRRGGBB.
    var light: UInt32 { values.light }
    /// The value in the dark appearance, 0xRRGGBB.
    var dark: UInt32 { values.dark }

    /// The colour, resolved per the active appearance (`Color(light:dark:)`, so it follows the in-app appearance too).
    var color: Color { Color(light: Self.rgb(light), dark: Self.rgb(dark)) }

    private var values: (light: UInt32, dark: UInt32) {
        switch self {
        case .canvas: (0xF7F7F5, 0x18191B)
        case .surface: (0xFFFFFF, 0x222326)
        case .surface2: (0xEFEFEC, 0x2C2D30)
        case .hairline: (0xDADAD6, 0x303135)
        case .controlBorder: (0x8A8B90, 0x7A7B80)
        case .textPrimary: (0x18191B, 0xF7F7F5)
        case .textSecondary: (0x5D5E63, 0xA3A4A8)
        case .brandAct: (0x5E48E0, 0x8B78FA)
        case .onBrandAct: (0xFFFFFF, 0x18191B)
        case .disabledFill: (0xE6E6E3, 0x2C2D30)
        case .disabledLabel: (0x5D5E63, 0xA3A4A8)
        case .testnetBadgeFill: (0xF2EBDA, 0x2E2919)
        case .testnetBadgeText: (0x775812, 0xE4C67D)
        case .positive: (0x126A4B, 0x77D8AC)
        case .negative: (0xAD3047, 0xF496AA)
        case .attention: (0x775812, 0xE4C67D)
        case .appleFill: (0x000000, 0xFFFFFF)
        case .appleLabel: (0xFFFFFF, 0x000000)
        case .googleFill: (0xFFFFFF, 0x131314)
        case .googleStroke: (0x747775, 0x8E918F)
        case .googleLabel: (0x1F1F1F, 0xE3E3E3)
        }
    }

    /// An sRGB colour from 0xRRGGBB, opaque unless `opacity` says otherwise.
    fileprivate static func rgb(_ value: UInt32, opacity: Double = 1) -> Color {
        Color(.sRGB, red: channel(value, shift: 16), green: channel(value, shift: 8), blue: channel(value, shift: 0), opacity: opacity)
    }

    private static func channel(_ value: UInt32, shift: UInt32) -> Double {
        Double((value >> shift) & 0xFF) / 255
    }
}

/// The colours onboarding draws with: one per token, plus the translucent ones (the scrim, the pressed overlays and the
/// sheet's shadow). Onboarding never uses the system's secondary colours, materials or the app's brand purple
/// (#836EF9).
enum OnboardingColor {
    static let canvas = OnboardingToken.canvas.color
    static let surface = OnboardingToken.surface.color
    static let surface2 = OnboardingToken.surface2.color
    static let hairline = OnboardingToken.hairline.color
    static let controlBorder = OnboardingToken.controlBorder.color
    static let textPrimary = OnboardingToken.textPrimary.color
    static let textSecondary = OnboardingToken.textSecondary.color
    static let brandAct = OnboardingToken.brandAct.color
    static let onBrandAct = OnboardingToken.onBrandAct.color
    static let disabledFill = OnboardingToken.disabledFill.color
    static let disabledLabel = OnboardingToken.disabledLabel.color
    static let testnetBadgeFill = OnboardingToken.testnetBadgeFill.color
    static let testnetBadgeText = OnboardingToken.testnetBadgeText.color
    static let positive = OnboardingToken.positive.color
    static let negative = OnboardingToken.negative.color
    static let attention = OnboardingToken.attention.color
    static let appleFill = OnboardingToken.appleFill.color
    static let appleLabel = OnboardingToken.appleLabel.color
    static let googleFill = OnboardingToken.googleFill.color
    static let googleStroke = OnboardingToken.googleStroke.color
    static let googleLabel = OnboardingToken.googleLabel.color

    /// Behind a sheet or popover: black at 32% (light) and 48% (dark).
    static let scrim = Color(light: OnboardingToken.rgb(0x000000, opacity: 0.32), dark: OnboardingToken.rgb(0x000000, opacity: 0.48))
    /// Over a pressed button or row: ink at 8% (light), paper at 10% (dark).
    static let pressedOverlay = Color(light: OnboardingToken.rgb(OnboardingToken.textPrimary.light, opacity: 0.08),
                                      dark: OnboardingToken.rgb(OnboardingToken.textPrimary.dark, opacity: 0.10))
    /// Over the pressed Apple door, whose fill is black (light) or white (dark): white at 12%, black at 10%.
    static let applePressedOverlay = Color(light: OnboardingToken.rgb(0xFFFFFF, opacity: 0.12), dark: OnboardingToken.rgb(0x000000, opacity: 0.10))
    /// The sheet's shadow: ink at 8% in light; none in dark, where a hairline edges the sheet instead.
    static let sheetShadow = Color(light: OnboardingToken.rgb(OnboardingToken.textPrimary.light, opacity: 0.08), dark: .clear)
}

/// WCAG 2.x contrast, from the tokens' own values: what the spec's ratios are checked against.
enum OnboardingContrast {
    /// The relative luminance of 0xRRGGBB: each channel linearised
    /// (c/255; ≤ 0.03928 ? c/12.92 : ((c + 0.055)/1.055)^2.4), then 0.2126 R + 0.7152 G + 0.0722 B.
    static func luminance(_ rgb: UInt32) -> Double {
        func linear(_ shift: UInt32) -> Double {
            let c = Double((rgb >> shift) & 0xFF) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
    }

    /// The contrast ratio of two colours, the lighter's luminance over the darker's (each + 0.05): 1 to 21.
    static func ratio(_ a: UInt32, _ b: UInt32) -> Double {
        let (la, lb) = (luminance(a), luminance(b))
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}

/// The spec's fixed sizes, in points (on a 393 × 852 iPhone: safe top 59, safe bottom 818). Spacing between groups
/// comes from `Space`.
enum OnboardingLayout {
    // Controls
    /// Doors and every primary button: at least this tall, full gutter width.
    static let buttonHeight: CGFloat = 52
    static let buttonRadius: CGFloat = 12
    /// A button's label insets: 16 at the sides, 14 above and below.
    static let buttonPadding = CGSize(width: 16, height: 14)
    /// A pressed button settles in to this scale (not under Reduce Motion).
    static let pressedScale: CGFloat = 0.98
    /// A pressed link dims to this opacity.
    static let pressedLinkOpacity: Double = 0.6
    /// A door or link that can't be used (another sign-in is busy, a claim is under way) dims to this opacity.
    static let disabledOpacity: Double = 0.4
    static let fieldRadius: CGFloat = 12
    /// A field's text insets: 16 at the sides, 12 above and below.
    static let fieldPadding = CGSize(width: 16, height: 12)
    /// A field's border, and its border while focused.
    static let fieldBorder: CGFloat = 1
    static let fieldFocusBorder: CGFloat = 2
    static let cardRadius: CGFloat = 16
    /// The hairline around a card, and the Google door's stroke.
    static let hairlineWidth: CGFloat = 1
    static let sheetRadius: CGFloat = 24
    static let badgeRadius: CGFloat = 6
    /// The Testnet badge's insets (8 at the sides, 2 above and below) and its least height.
    static let badgePadding = CGSize(width: 8, height: 2)
    static let badgeMinHeight: CGFloat = 20
    /// The clear button's glyph inside a field.
    static let clearGlyph: CGFloat = 17

    // The dock and its slots
    /// The secondary slot under the primary (More options, Later, Sign out): one 44 pt target.
    static let secondarySlot: CGFloat = 44
    /// Between the primary and the secondary slot.
    static let dockGap: CGFloat = 4
    /// The canvas fade above the dock.
    static let dockFade: CGFloat = 24
    static let touchTarget: CGFloat = 44
    /// Between the accessory (the signed-in card) and the primary.
    static let cardToPrimary: CGFloat = 12
    /// Between the primary and the keyboard while it is up.
    static let keyboardGap: CGFloat = 8
    /// Under the dock's 'Next:' line.
    static let nextLineGap: CGFloat = 8

    // The top of the screen
    static let wordmark = CGSize(width: 120, height: 40)
    /// The wordmark below the safe area's top (launch and Landing alike, so it never moves).
    static let wordmarkTop: CGFloat = 16
    static let trackSize = CGSize(width: 112, height: 20)
    /// The track below the safe area's top, and the step's title below the track.
    static let trackTop: CGFloat = 8
    static let trackToTitle: CGFloat = 24
    /// A pushed form's title below its navigation bar.
    static let formTitleTop: CGFloat = 8
    /// The content's top inset on a screen with no track (Blocked).
    static let noTrackTop: CGFloat = 24

    // The progress track (112 × 20)
    /// The first and last waypoints' centres, from the track's leading edge (4 and 108).
    static let trackInset: CGFloat = 4
    /// The line along the track, and a ring's stroke.
    static let trackLine: CGFloat = 1.5
    /// A waypoint's disc or ring.
    static let trackWaypoint: CGFloat = 8
    /// "You are here": the brand capsule on the current waypoint.
    static let trackCapsule = CGSize(width: 20, height: 8)

    // The hero, nodes and the traveller
    static let heroArtboard = CGSize(width: 353, height: 180)
    static let heroMinHeight: CGFloat = 96
    static let heroNode: CGFloat = 48
    /// Ready's choice glyph circles.
    static let choiceNode: CGFloat = 40
    /// Blocked's key glyph circle.
    static let blockedNode: CGFloat = 56
    /// The hero's "you" dot, which flies onto the track's capsule.
    static let traveller: CGFloat = 14
    /// A row's least height (checklist rows, the sheet's options).
    static let rowMinHeight: CGFloat = 64

    // Movement
    /// How far a step's content enters and leaves sideways.
    static let stepShift: CGFloat = 24
}
#endif
