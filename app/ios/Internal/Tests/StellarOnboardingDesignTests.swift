// Onboarding's design system (the approved "Trailhead" spec): every colour token's value, the contrast the spec cites
// in both appearances, the canvas matching the launch screen, the dock's slots, the traveller's flight and the
// cancellation-safe pause.
@testable import DyorHQ
import SwiftUI
import UIKit
import XCTest

@MainActor
final class StellarOnboardingDesignTests: XCTestCase {
    // MARK: - Tokens

    /// The spec's values, light and dark (page-spec tokens).
    private static let spec: [OnboardingToken: (light: UInt32, dark: UInt32)] = [
        .canvas: (0xF7F7F5, 0x18191B), .surface: (0xFFFFFF, 0x222326), .surface2: (0xEFEFEC, 0x2C2D30),
        .hairline: (0xDADAD6, 0x303135), .controlBorder: (0x8A8B90, 0x7A7B80), .textPrimary: (0x18191B, 0xF7F7F5),
        .textSecondary: (0x5D5E63, 0xA3A4A8), .brandAct: (0x5E48E0, 0x8B78FA), .onBrandAct: (0xFFFFFF, 0x18191B),
        .disabledFill: (0xE6E6E3, 0x2C2D30), .disabledLabel: (0x5D5E63, 0xA3A4A8), .testnetBadgeFill: (0xF2EBDA, 0x2E2919),
        .testnetBadgeText: (0x775812, 0xE4C67D), .positive: (0x126A4B, 0x77D8AC), .negative: (0xAD3047, 0xF496AA),
        .attention: (0x775812, 0xE4C67D), .appleFill: (0x000000, 0xFFFFFF), .appleLabel: (0xFFFFFF, 0x000000),
        .googleFill: (0xFFFFFF, 0x131314), .googleStroke: (0x747775, 0x8E918F), .googleLabel: (0x1F1F1F, 0xE3E3E3),
    ]

    func testEveryTokenHasTheSpecsValues() throws {
        XCTAssertEqual(Set(OnboardingToken.allCases), Set(Self.spec.keys), "one token per spec colour")
        for token in OnboardingToken.allCases {
            let expected = try XCTUnwrap(Self.spec[token], token.rawValue)
            XCTAssertEqual(token.light, expected.light, "\(token.rawValue) light")
            XCTAssertEqual(token.dark, expected.dark, "\(token.rawValue) dark")
            // The colour drawn is the value, in each appearance.
            XCTAssertEqual(Self.rgb(token.color, .light), expected.light, "\(token.rawValue) drawn light")
            XCTAssertEqual(Self.rgb(token.color, .dark), expected.dark, "\(token.rawValue) drawn dark")
        }
    }

    func testTheContrastTheSpecCitesHoldsInBothAppearances() {
        let pairs: [(OnboardingToken, OnboardingToken, Double)] = [
            (.textPrimary, .canvas, 16),
            (.textSecondary, .canvas, 4.5), (.textSecondary, .surface, 4.5),
            (.brandAct, .canvas, 4.5), (.brandAct, .surface, 4.5),
            (.onBrandAct, .brandAct, 4.5), (.disabledLabel, .disabledFill, 4.5), (.testnetBadgeText, .testnetBadgeFill, 4.5),
            (.positive, .surface, 4.5), (.negative, .surface, 4.5), (.attention, .surface, 4.5),
            (.controlBorder, .canvas, 3), (.controlBorder, .surface, 3), (.googleStroke, .canvas, 3),
        ]
        for (foreground, background, least) in pairs {
            let light = OnboardingContrast.ratio(foreground.light, background.light)
            let dark = OnboardingContrast.ratio(foreground.dark, background.dark)
            XCTAssertGreaterThanOrEqual(light, least, "\(foreground.rawValue) on \(background.rawValue), light")
            XCTAssertGreaterThanOrEqual(dark, least, "\(foreground.rawValue) on \(background.rawValue), dark")
        }
        // The formula: black on white is 21, a colour on itself 1, either way round.
        XCTAssertEqual(OnboardingContrast.ratio(0x000000, 0xFFFFFF), 21, accuracy: 0.001)
        XCTAssertEqual(OnboardingContrast.ratio(0xFFFFFF, 0x000000), 21, accuracy: 0.001)
        XCTAssertEqual(OnboardingContrast.ratio(0x5E48E0, 0x5E48E0), 1, accuracy: 0.001)
        // The spec's own figure for the primary button's pair.
        XCTAssertEqual(OnboardingContrast.ratio(OnboardingToken.onBrandAct.light, OnboardingToken.brandAct.light), 6.04, accuracy: 0.01)
    }

    /// The canvas is the launch screen's colour, so the first frame never flips.
    func testTheCanvasIsTheLaunchScreensColour() throws {
        let launch = try XCTUnwrap(UIColor(named: "LaunchBackground"))
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            XCTAssertEqual(Self.rgb(launch.resolvedColor(with: traits)), Self.rgb(OnboardingColor.canvas, style), "\(style.rawValue)")
        }
        XCTAssertEqual(Self.rgb(OnboardingColor.canvas, .light), OnboardingToken.canvas.light)
        XCTAssertEqual(Self.rgb(OnboardingColor.canvas, .dark), OnboardingToken.canvas.dark)
    }

    // MARK: - The dock

    func testTheDocksSlotAndNextLine() {
        typealias Dock = OnboardingDock<EmptyView, EmptyView>
        for size in DynamicTypeSize.allCases {
            XCTAssertFalse(Dock.showsSlot(.reserved, keyboardUp: true, size: size), "keyboard up at \(size)")
            XCTAssertFalse(Dock.showsSlot(.collapsesAtAX3, keyboardUp: true, size: size), "keyboard up at \(size)")
            XCTAssertTrue(Dock.showsSlot(.reserved, keyboardUp: false, size: size), "reserved at \(size)")
            XCTAssertEqual(Dock.showsSlot(.collapsesAtAX3, keyboardUp: false, size: size), size < .accessibility3, "\(size)")
            XCTAssertEqual(Dock.showsNextLine(size), size < .accessibility3, "\(size)")
        }
        XCTAssertTrue(Dock.showsSlot(.collapsesAtAX3, keyboardUp: false, size: .accessibility2))
        XCTAssertFalse(Dock.showsSlot(.collapsesAtAX3, keyboardUp: false, size: .accessibility3))
        XCTAssertTrue(Dock.showsNextLine(.xxxLarge))
        XCTAssertFalse(Dock.showsNextLine(.accessibility3))
    }

    /// The dock as laid out: the reserved slot keeps its 44 pt under an empty secondary (an EmptyView, or an `if` that
    /// is false), so the primary never moves when a secondary comes or goes; it goes at AX3 for `.collapsesAtAX3`, and
    /// gives way to the 8 pt gap while the keyboard is up.
    func testTheDocksSlotKeepsItsHeightWhenEmpty() {
        let primary = OnboardingLayout.buttonHeight
        let withSlot = primary + OnboardingLayout.dockGap + OnboardingLayout.secondarySlot
        let shows = false
        XCTAssertEqual(Self.height(OnboardingDock { Self.primary }), withSlot, accuracy: 0.5, "reserved, no secondary")
        XCTAssertEqual(Self.height(OnboardingDock { Self.primary } secondary: { if shows { Self.secondary } }), withSlot,
                       accuracy: 0.5, "reserved, an if that is false")
        XCTAssertEqual(Self.height(OnboardingDock { Self.primary } secondary: { Self.secondary }), withSlot,
                       accuracy: 0.5, "reserved, with a secondary")
        XCTAssertEqual(Self.height(OnboardingDock { Self.primary }.environment(\.dynamicTypeSize, .accessibility3)), withSlot,
                       accuracy: 0.5, "reserved stays at AX3")
        // Below AX3 at Large, whatever text size the simulator was left at (shown here by an AX3 setting outside it).
        for outside in [DynamicTypeSize.large, .accessibility3] {
            let dock = OnboardingDock(slot: .collapsesAtAX3) { Self.primary }.dynamicTypeSize(.large)
            XCTAssertEqual(Self.height(dock.environment(\.dynamicTypeSize, outside)), withSlot, accuracy: 0.5,
                           "collapsesAtAX3 below AX3, under \(outside)")
        }
        XCTAssertEqual(Self.height(OnboardingDock(slot: .collapsesAtAX3) { Self.primary }.environment(\.dynamicTypeSize, .accessibility3)),
                       primary, accuracy: 0.5, "collapsesAtAX3 at AX3")
        XCTAssertEqual(Self.height(OnboardingDock(keyboardUp: true) { Self.primary }), primary + OnboardingLayout.keyboardGap,
                       accuracy: 0.5, "keyboard up")
    }

    // MARK: - The traveller's flight

    func testTheFlightMovesInALineAndNeedsASource() {
        let dot = CGRect(x: 10, y: 20, width: 14, height: 14)
        let capsule = CGRect(x: 100, y: 60, width: 20, height: 8)
        XCTAssertEqual(OnboardingFlight.frame(from: dot, to: capsule, progress: 0), dot)
        XCTAssertEqual(OnboardingFlight.frame(from: dot, to: capsule, progress: 1), capsule)
        XCTAssertEqual(OnboardingFlight.frame(from: dot, to: capsule, progress: 0.5), CGRect(x: 55, y: 40, width: 17, height: 11))
        XCTAssertEqual(OnboardingFlight.cornerRadius(progress: 0), 7)
        XCTAssertEqual(OnboardingFlight.cornerRadius(progress: 1), 4)

        let flight = OnboardingFlight()
        XCTAssertFalse(flight.begin(), "nothing to fly from")
        XCTAssertEqual(flight.phase, .idle)
        XCTAssertFalse(flight.hidesTrackCapsule)
        XCTAssertFalse(flight.hidesSource)
        flight.land()
        XCTAssertEqual(flight.phase, .idle, "nothing was flying")
        flight.source = dot
        XCTAssertEqual(flight.begin(), OnboardingFlight.isEnabled)
        if OnboardingFlight.isEnabled {
            XCTAssertEqual(flight.phase, .flying)
            XCTAssertTrue(flight.hidesTrackCapsule)
            XCTAssertTrue(flight.hidesSource, "only the flying copy shows")
            flight.land()
            XCTAssertEqual(flight.phase, .landed)
            XCTAssertFalse(flight.hidesTrackCapsule)
            XCTAssertFalse(flight.hidesSource)
            XCTAssertNil(flight.source, "flown from once: a later sign-in needs the hero to report again")
            XCTAssertFalse(flight.begin(), "no hero reported since (none is drawn at AX5)")
            XCTAssertEqual(flight.phase, .landed)
        }
        flight.reset()
        XCTAssertEqual(flight.phase, .idle)
        // Landing reports its traveller before the container goes back to it: reset keeps that frame.
        flight.source = dot
        flight.reset()
        XCTAssertEqual(flight.source, dot, "reset keeps a freshly reported frame")
    }

    // MARK: - VoiceOver

    /// The busy primary's spinner is hidden from VoiceOver, so the button reads as its busy title alone, never with a
    /// value of "1" after it; and it is the controls' only spinner.
    func testTheBusySpinnerIsHiddenFromVoiceOver() throws {
        let controls = try Self.source("DyorHQ/Lite/Onboarding/Design/OnboardingControls.swift")
        let busy = try XCTUnwrap(controls.range(of: "if isBusy {"), "the busy state")
        let title = try XCTUnwrap(controls.range(of: "title.id(titleID)", range: busy.upperBound..<controls.endIndex))
        let label = controls[busy.upperBound..<title.lowerBound]
        XCTAssertTrue(label.contains("ProgressView().tint(OnboardingColor.disabledLabel).accessibilityHidden(true)"))
        XCTAssertEqual(controls.components(separatedBy: "ProgressView(").count, 2, "one spinner in the controls")
    }

    /// A polite announcement waits for what VoiceOver is saying: only the low priority is queued, and the default one
    /// interrupts. An urgent one cuts in at the high priority. Each posts its own.
    func testPoliteAnnouncementsQueueAndUrgentOnesCutIn() throws {
        let polite = OnboardingAnnounce.politeAnnouncement("Your account is ready.")
        XCTAssertEqual(polite.accessibilitySpeechAnnouncementPriority, .low)
        XCTAssertEqual(String(polite.characters), "Your account is ready.")
        let urgent = OnboardingAnnounce.urgentAnnouncement("Cleared.")
        XCTAssertEqual(urgent.accessibilitySpeechAnnouncementPriority, .high)
        XCTAssertEqual(String(urgent.characters), "Cleared.")

        let motion = try Self.source("DyorHQ/Lite/Onboarding/Design/OnboardingMotion.swift")
        let postsPolite = try Self.slice(motion, from: "static func polite(", to: "static func urgent(")
        XCTAssertTrue(postsPolite.contains("AccessibilityNotification.Announcement(politeAnnouncement(text)).post()"))
        let postsUrgent = try Self.slice(motion, from: "static func urgent(", to: "static func politeAnnouncement(")
        XCTAssertTrue(postsUrgent.contains("AccessibilityNotification.Announcement(urgentAnnouncement(text)).post()"))
    }

    /// VoiceOver reads the track first, and finds no empty element above a screen without one: the sort priority sits
    /// on the track inside `if let track` (on its container it would turn the canvas into an element of its own), and
    /// the canvas behind it is hidden.
    func testTheTrackLeadsVoiceOverAndTheCanvasAboveItIsNoElement() throws {
        let scaffold = try Self.source("DyorHQ/Lite/Onboarding/Design/OnboardingStepScaffold.swift")
        let screen = try Self.slice(scaffold, from: "struct OnboardingStepScaffold", to: "extension OnboardingStepScaffold")
        let top = try Self.slice(screen, from: ".safeAreaInset(edge: .top", to: ".safeAreaInset(edge: .bottom")
        let track = Self.squeezed(try Self.slice(top, from: "if let track {", to: "}"))
        XCTAssertTrue(track.contains("OnboardingTrack(track, entrance: trackEntrance) .accessibilitySortPriority(3)"), track)
        XCTAssertEqual(top.components(separatedBy: "accessibilitySortPriority(").count, 2, "on the track alone, never its container")
        XCTAssertTrue(top.contains(".background(OnboardingColor.canvas.ignoresSafeArea(edges: .top).accessibilityHidden(true))"))
    }

    /// With Reduce Motion the track's ink and capsule crossfade to the new step rather than slide: each takes the step
    /// as its identity then, with an opacity transition. The capsule is one view for the track's life, drawn always and
    /// hidden by its opacity, so it slides on from a filled waypoint rather than fading in at the next one.
    func testTheTracksInkAndCapsuleCrossfadeWithReduceMotion() throws {
        let scaffold = try Self.source("DyorHQ/Lite/Onboarding/Design/OnboardingStepScaffold.swift")
        let track = try Self.slice(scaffold, from: "struct OnboardingTrack: View", to: "struct OnboardingDock")
        let body = Self.squeezed(try Self.slice(track, from: "var body: some View {", to: "/// The centre line's y."))
        let crossfade = ".id(reduceMotion ? model.current : 0) .transition(.opacity)"
        XCTAssertTrue(body.contains("segment(to: x(model.current), color: OnboardingColor.textPrimary) \(crossfade)"), "the ink")
        XCTAssertTrue(body.contains("if !isCapsule(waypoint) { disc(waypoint) }"), "a disc wherever the capsule isn't")
        XCTAssertTrue(body.contains("delay: OnboardingTiming.trackDelay) capsule }"), "the capsule, always drawn, after the line and discs")
        XCTAssertEqual(body.components(separatedBy: "capsule").count, 2, "one capsule")

        let capsule = Self.squeezed(try Self.slice(track, from: "private var capsule: some View {", to: "/// The current step's name"))
        XCTAssertTrue(capsule.contains(".opacity(isCapsule(model.current) && flight?.hidesTrackCapsule != true ? 1 : 0)"), capsule)
        XCTAssertTrue(capsule.contains(crossfade), capsule)
        XCTAssertFalse(capsule.contains("if "), "hidden by its opacity, never removed")
    }

    // MARK: - Timing

    func testThePauseSaysWhenItWasCancelled() async {
        let cancelled = Task { await OnboardingTiming.pause(.seconds(30)) }
        cancelled.cancel()
        let finishedCancelled = await cancelled.value
        XCTAssertFalse(finishedCancelled, "a cancelled wait stops what follows it")
        let finished = await OnboardingTiming.pause(.milliseconds(1))
        XCTAssertTrue(finished)
    }

    /// With Reduce Motion an entrance is a 0.2 s ease-out fade, and its item takes touches once that fade is at half
    /// opacity: not before, and not much after.
    func testAReducedEntranceTakesTouchesFromHalfOpacity() {
        let fade = 0.2
        XCTAssertEqual(OnboardingMotion.settle(true), .easeOut(duration: fade), "the fade the wait is worked out for")
        let live = OnboardingTiming.entranceLiveReduced
        XCTAssertGreaterThanOrEqual(UnitCurve.easeOut.value(at: live / fade), 0.5, "at least half opaque")
        XCTAssertLessThan(UnitCurve.easeOut.value(at: (live - 0.01) / fade), 0.5, "the time it gets there, rounded up")
    }

    // MARK: - Support

    /// A stand-in primary button: exactly the buttons' least height.
    private static var primary: some View { Color.clear.frame(height: OnboardingLayout.buttonHeight) }

    /// A stand-in secondary, shorter than its slot.
    private static var secondary: some View { Color.clear.frame(height: OnboardingLayout.secondarySlot / 2) }

    /// A source file of this checkout, by its path under ios.
    private static func source(_ path: String) throws -> String {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarOnboardingDesignTests.swift → Tests → Internal → ios
        return try String(contentsOf: ios.appending(path: path), encoding: .utf8)
    }

    /// `text` from the first `start` up to the next `end` after it.
    private static func slice(_ text: String, from start: String, to end: String) throws -> String {
        let lower = try XCTUnwrap(text.range(of: start), start)
        let upper = try XCTUnwrap(text.range(of: end, range: lower.upperBound..<text.endIndex), end)
        return String(text[lower.lowerBound..<upper.lowerBound])
    }

    /// `text` with every run of spaces and line breaks as one space.
    private static func squeezed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// `view`'s height as laid out at an iPhone's width.
    private static func height(_ view: some View) -> CGFloat {
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 393, height: 2000)).height
    }

    /// `color` resolved in `style`, as 0xRRGGBB.
    private static func rgb(_ color: Color, _ style: UIUserInterfaceStyle) -> UInt32 {
        rgb(UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: style)))
    }

    /// `color` as 0xRRGGBB, each channel rounded to 8 bits.
    private static func rgb(_ color: UIColor) -> UInt32 {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        func byte(_ value: CGFloat) -> UInt32 { UInt32(max(0, min(255, (value * 255).rounded()))) }
        return byte(red) << 16 | byte(green) << 8 | byte(blue)
    }
}
