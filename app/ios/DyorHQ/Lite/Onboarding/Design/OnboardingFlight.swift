// The traveller's flight (the approved "Trailhead" spec): when a sign-in from Landing goes through, the hero's purple
// "you" dot flies onto the progress track and becomes its "you are here" capsule. One shape, drawn in an overlay of the
// onboarding container, moves in window coordinates from the frame the hero's traveller reported to the frame the
// track's capsule reports. Window coordinates are the same inside and outside Landing's NavigationStack, which
// `matchedGeometryEffect` can't animate across. A kill switch turns it off; Reduce Motion never flies. Internal builds
// only (STELLAR_LITE).
#if STELLAR_LITE
import Observation
import SwiftUI

/// Where the traveller is: the frames its two ends report, and whether it is flying.
@MainActor
@Observable
final class OnboardingFlight {
    /// The kill switch: false, and the track's capsule simply appears with the track.
    static let isEnabled = true

    enum Phase: Equatable {
        /// Nothing is flying.
        case idle
        /// The traveller is on its way: the track hides its own capsule.
        case flying
        /// It arrived: the track's capsule shows.
        case landed
    }

    private(set) var phase: Phase = .idle
    /// The hero's traveller, in the window's coordinates (`.global`); nil while it isn't on screen to fly from.
    var source: CGRect?
    /// The track's capsule, in the window's coordinates; nil while no track is on screen.
    var destination: CGRect?

    /// Whether the track hides its capsule, which the traveller is about to become.
    var hidesTrackCapsule: Bool { phase == .flying }

    /// Whether the hero hides its own traveller: the overlay's copy is the one flying, so only one dot ever shows.
    var hidesSource: Bool { phase == .flying }

    /// Starts the flight, when it is switched on and the traveller's frame is known. True when it started.
    @discardableResult
    func begin() -> Bool {
        guard Self.isEnabled, source != nil else { return false }
        phase = .flying
        return true
    }

    /// The traveller arrived (or couldn't fly): the track's capsule shows. The frame it flew from is forgotten, so a
    /// later sign-in flies only from a hero that has reported again (none is drawn at the largest text sizes).
    func land() {
        guard phase == .flying else { return }
        phase = .landed
        source = nil
    }

    /// Back to Landing: nothing flies until the next sign-in. The frames stay as their views report them (Landing may
    /// already have reported its traveller when this is called).
    func reset() {
        phase = .idle
    }

    /// The traveller's frame `progress` of the way (0 to 1) from `from` to `to`: origin and size each moved in a line.
    nonisolated static func frame(from: CGRect, to: CGRect, progress: CGFloat) -> CGRect {
        CGRect(x: from.minX + (to.minX - from.minX) * progress,
               y: from.minY + (to.minY - from.minY) * progress,
               width: from.width + (to.width - from.width) * progress,
               height: from.height + (to.height - from.height) * progress)
    }

    /// The traveller's corner radius `progress` of the way: the dot's (7) to the capsule's (4).
    nonisolated static func cornerRadius(progress: CGFloat) -> CGFloat {
        travellerRadius + (capsuleRadius - travellerRadius) * progress
    }

    /// Half the traveller's 14 pt: a circle.
    nonisolated static let travellerRadius: CGFloat = 7
    /// Half the capsule's 8 pt height.
    nonisolated static let capsuleRadius: CGFloat = 4
}

/// The flying traveller, over everything in the onboarding container. It reads only the flight's phase until it is
/// flying, so the frames' updates don't redraw it while idle.
struct OnboardingFlightOverlay: View {
    private let flight: OnboardingFlight

    init(flight: OnboardingFlight) {
        self.flight = flight
    }

    var body: some View {
        if flight.phase == .flying {
            // A view of its own for each flight, so every flight starts at the traveller. It appears and goes at once,
            // never fading with the commit's animation: the hero hides its own dot in that same frame.
            OnboardingTraveller(flight: flight)
                .transition(.identity)
        }
    }
}

/// One flight: the brand dot at the traveller's frame, moved with `Motion.settle` into the capsule's once the track has
/// reported it (at most `OnboardingTiming.flightTimeout` later; otherwise it lands at once and the capsule shows).
private struct OnboardingTraveller: View {
    let flight: OnboardingFlight
    /// Where the hero's traveller was when the flight began, kept for the whole flight: Landing leaving (or the hero
    /// reporting a new frame on its way out) never moves or drops the dot in mid-air.
    @State private var start: CGRect?
    @State private var landed = false

    init(flight: OnboardingFlight) {
        self.flight = flight
        _start = State(initialValue: flight.source)
    }

    var body: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            if let rect = landed ? flight.destination : start {
                RoundedRectangle(cornerRadius: OnboardingFlight.cornerRadius(progress: landed ? 1 : 0), style: .continuous)
                    .fill(OnboardingColor.brandAct)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX - origin.x, y: rect.midY - origin.y)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task {
            guard start != nil else {
                flight.land()
                return
            }
            let polls = Int(OnboardingTiming.flightTimeout / OnboardingTiming.systemUIPoll)
            var waited = 0
            while flight.destination == nil && waited < polls {
                guard await OnboardingTiming.pause(OnboardingTiming.systemUIPoll) else { return }
                waited += 1
            }
            guard flight.destination != nil else {
                flight.land()
                return
            }
            // `.removed`: the capsule takes over only once the spring has fully settled, not in its long tail (the
            // default, `.logicallyComplete`), when the dot is still a few points short and would snap.
            withAnimation(OnboardingMotion.settle(false), completionCriteria: .removed) {
                landed = true
            } completion: {
                flight.land()
            }
        }
    }
}

extension View {
    /// The hero's traveller: reports its frame while `active` (Landing's root, no sheet, the hero drawn), so a sign-in
    /// can fly it onto the track, and hides while its copy is flying.
    func onboardingFlightSource(_ active: Bool) -> some View {
        modifier(OnboardingFlightSource(active: active))
    }

    /// The track's capsule: reports its frame, where the traveller lands.
    func onboardingFlightDestination() -> some View {
        modifier(OnboardingFlightDestination())
    }
}

private struct OnboardingFlightSource: ViewModifier {
    let active: Bool
    @Environment(OnboardingFlight.self) private var flight: OnboardingFlight?
    /// The last frame seen, so becoming active again (back on Landing's root) reports it without waiting for a move.
    @State private var frame: CGRect?

    func body(content: Content) -> some View {
        content
            // Gone in the very frame the overlay's copy appears, with no fade from the commit's animation (scoped to
            // this opacity only), so the hand-off never shows two dots.
            .animation(nil) { $0.opacity(flight?.hidesSource == true ? 0 : 1) }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
                frame = rect
                if active { flight?.source = rect }
            }
            .onChange(of: active) { _, isActive in
                flight?.source = isActive ? frame : nil
            }
            .onDisappear {
                if flight?.phase != .flying { flight?.source = nil }
            }
    }
}

private struct OnboardingFlightDestination: ViewModifier {
    @Environment(OnboardingFlight.self) private var flight: OnboardingFlight?

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
                flight?.destination = rect
            }
            .onDisappear {
                if flight?.phase != .flying { flight?.destination = nil }
            }
    }
}
#endif
