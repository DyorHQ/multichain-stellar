// Spacing and motion for the Stellar screens (docs/DESIGN-stellar-native.md §2.5). Internal builds only (STELLAR_LITE).
// Self-contained: SwiftUI only, so a screen can take it without anything else of the Stellar section.
#if STELLAR_LITE
import SwiftUI

/// The spacing scale (§2.5): 4 · 8 · 12 · 16 · 24 · 32 · 44. Inside a group 8 to 12; between groups 24 to 32; between
/// sections 44; side gutters 20.
enum Space {
    static let hair: CGFloat = 4
    static let tight: CGFloat = 8
    static let close: CGFloat = 12
    static let base: CGFloat = 16
    static let group: CGFloat = 24
    static let wide: CGFloat = 32
    static let section: CGFloat = 44
    /// What a screen keeps clear at its sides.
    static let gutter: CGFloat = 20
}

/// The rules every gesture-driven movement follows (§2.5): what is dragged tracks the finger one to one; past the end
/// it resists (`rubberBand`); on release it is dismissed when it went far enough or was thrown (`dismisses`), and
/// settles with a spring that starts at the finger's speed (`spring`), so nothing jumps. A movement leaves the way it
/// came in. With Reduce Motion nothing slides or bounces: it fades.
enum Motion {
    /// How far of its travel something is dragged before letting go dismisses it.
    static let dismissFraction: CGFloat = 0.4
    /// The speed, in points per second, that dismisses it wherever it is.
    static let flick: CGFloat = 600

    /// A drag past the end, resisted: `x` points past it show as less, never more than `dimension` (the size of what
    /// is dragged). x·d·0.55 / (d + 0.55·|x|).
    static func rubberBand(_ x: CGFloat, dimension d: CGFloat) -> CGFloat {
        guard d > 0 else { return 0 }
        return (x * d * 0.55) / (d + 0.55 * abs(x))
    }

    /// Whether a release dismisses: dragged `distance` of `travel` (both toward dismissal) at `velocity` (points per
    /// second, positive toward dismissal). Far enough, or thrown, and never while it is thrown back.
    static func dismisses(distance: CGFloat, velocity: CGFloat, travel: CGFloat) -> Bool {
        guard travel > 0, velocity > -flick else { return false }
        return distance >= travel * dismissFraction || velocity >= flick
    }

    /// The finger's speed as a spring takes it: in units of the way left to go, per second.
    static func relativeVelocity(_ velocity: CGFloat, from: CGFloat, to: CGFloat) -> Double {
        let distance = to - from
        guard abs(distance) > 0.5 else { return 0 }
        return Double(velocity / distance)
    }

    /// The settle after a release: a spring that starts at `velocity` (`relativeVelocity`), or a short fade's timing
    /// with Reduce Motion, which never bounces.
    static func spring(velocity: Double = 0, bounce: Double = 0, reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.2) : .interpolatingSpring(duration: 0.4, bounce: bounce, initialVelocity: velocity)
    }

    /// What catches a finger that takes hold again mid-settle: quick enough to read as one to one.
    static let grab = Animation.interactiveSpring(response: 0.15, dampingFraction: 0.9)

    /// How fast a flick's momentum fades (UIScrollView's normal deceleration rate, per millisecond).
    static let decelerationRate: CGFloat = 0.998

    /// Where a flick at `velocity` (points per second) would carry something on its own momentum, from where it was
    /// let go: v / 1000 · r / (1 − r). A release snaps to the target nearest that point.
    static func projection(velocity: CGFloat, decelerationRate r: CGFloat = decelerationRate) -> CGFloat {
        velocity / 1000 * r / (1 - r)
    }

    /// Of `targets`, the one nearest where a release at `position` with `velocity` would come to rest (`projection`).
    static func nearest(_ targets: [CGFloat], from position: CGFloat, velocity: CGFloat) -> CGFloat? {
        let rest = position + projection(velocity: velocity)
        return targets.min { abs($0 - rest) < abs($1 - rest) }
    }

    /// A sheet's settle after a release (§2.5): a little bounce, since the gesture carried momentum (damping 0.8,
    /// response 0.3), seeded with the finger's speed (`relativeVelocity`). A fade's timing with Reduce Motion.
    static func sheet(velocity: Double = 0, reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.2)
            : .interpolatingSpring(Spring(response: 0.3, dampingRatio: 0.8), initialVelocity: velocity)
    }

    /// Anything that moves without a gesture behind it (an entrance, a step changing): critically damped, no bounce
    /// (damping 1, response 0.4). A fade's timing with Reduce Motion.
    static func settle(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.2) : .interpolatingSpring(Spring(response: 0.4, dampingRatio: 1))
    }
}

/// Lets a view be swiped away toward one edge, by `Motion`'s rules: a row to the leading edge, a banner down. It
/// tracks the finger one to one that way and resists the other way; a release far enough (40% of its travel) or fast
/// enough sends it off along the same line and calls `action`, anything else springs it back from the finger's speed.
/// A new touch takes it over mid-settle. With Reduce Motion it fades out where it is. VoiceOver gets the same as a
/// named action.
struct SwipeAway: ViewModifier {
    enum Edge { case leading, bottom }

    let edge: Edge
    /// The action's name for VoiceOver ("Remove").
    let name: Text
    /// What shows behind a row as it is pulled aside; nothing for a banner.
    var revealed: AnyView?
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    /// How far it is pulled toward the edge, in points; under 0 while pulled the other way.
    @State private var pull: CGFloat = 0
    @State private var size: CGSize = .zero
    /// Whether this drag is along the edge's axis: decided at its first movement, so a scroll is left alone.
    @State private var tracking: Bool?
    @State private var settling = false
    @State private var leaving = false
    @State private var past = false

    private var travel: CGFloat { edge == .leading ? size.width : size.height + Space.wide }

    func body(content: Content) -> some View {
        content
            .offset(offset)
            .opacity(leaving && reduceMotion ? 0 : 1)
            .background {
                if let revealed, pull > 0 { revealed.opacity(min(1, Double(pull / 56))) }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .simultaneousGesture(drag)
            .accessibilityAction(named: name) { action() }
            .sensoryFeedback(.selection, trigger: past)
    }

    private var offset: CGSize {
        // With Reduce Motion nothing slides away: it fades where the finger left it.
        switch edge {
        case .leading: CGSize(width: layoutDirection == .rightToLeft ? pull : -pull, height: 0)
        case .bottom: CGSize(width: 0, height: pull)
        }
    }

    /// The drag's movement and speed toward the edge.
    private func toward(_ value: CGSize) -> CGFloat {
        switch edge {
        case .leading: layoutDirection == .rightToLeft ? value.width : -value.width
        case .bottom: value.height
        }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                guard !leaving else { return }
                if tracking == nil {
                    let along = edge == .leading ? abs(value.translation.width) : abs(value.translation.height)
                    let across = edge == .leading ? abs(value.translation.height) : abs(value.translation.width)
                    tracking = along > across
                }
                guard tracking == true else { return }
                let moved = toward(value.translation)
                let next = moved >= 0 ? moved : Motion.rubberBand(moved, dimension: travel)
                if settling {
                    // Taken hold of mid-settle: it comes to the finger instead of jumping to it.
                    settling = false
                    withAnimation(Motion.grab) { pull = next }
                } else {
                    pull = next
                }
                past = Motion.dismisses(distance: pull, velocity: 0, travel: travel)
            }
            .onEnded { value in
                defer { tracking = nil }
                guard tracking == true, !leaving else { return }
                let speed = toward(value.velocity)
                if Motion.dismisses(distance: pull, velocity: speed, travel: travel) {
                    leave(speed: speed)
                } else {
                    settling = true
                    past = false
                    withAnimation(Motion.spring(velocity: Motion.relativeVelocity(speed, from: pull, to: 0), bounce: 0.12, reduceMotion: reduceMotion)) {
                        pull = 0
                    } completion: {
                        settling = false
                    }
                }
            }
    }

    private func leave(speed: CGFloat) {
        if reduceMotion {
            withAnimation(Motion.spring(reduceMotion: true)) { leaving = true } completion: { action() }
        } else {
            leaving = true
            withAnimation(Motion.spring(velocity: Motion.relativeVelocity(speed, from: pull, to: travel), reduceMotion: false)) {
                pull = travel
            } completion: {
                action()
            }
        }
    }
}

extension View {
    /// A row that can be swiped away to the leading edge (`SwipeAway`), `revealed` showing behind it as it goes.
    func swipeToRemove<Revealed: View>(named name: Text, action: @escaping () -> Void, @ViewBuilder revealed: () -> Revealed) -> some View {
        modifier(SwipeAway(edge: .leading, name: name, revealed: AnyView(revealed()), action: action))
    }

    /// A banner that came up from the bottom and can be swiped back down (`SwipeAway`).
    func swipeDownToDismiss(named name: Text, action: @escaping () -> Void) -> some View {
        modifier(SwipeAway(edge: .bottom, name: name, revealed: nil, action: action))
    }

    /// How a banner or a card comes and goes: along one line (`edge`), the way it came; a fade with Reduce Motion.
    func entering(from edge: SwiftUI.Edge, reduceMotion: Bool) -> some View {
        transition(reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity))
    }
}
#endif
