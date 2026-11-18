// Landing's trail hero (the approved "Trailhead" spec, "One line, four stops"): an ink line through the four things
// DyorHQ does (Swap, Earn, Launch, Disperse) with the purple "you" traveller resting on its start dot. A finger drags the
// traveller along the line one to one; let go, it springs to the nearest stop the drag was heading for, and a stop it
// rests on shows its name. When a sign-in from Landing goes through, the traveller is what flies onto the progress
// track (`OnboardingFlight`). It never moves on its own: an idle hero costs no frames. Decorative: VoiceOver skips it,
// and Landing's descriptor says what it shows. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import SwiftUI

/// The hero's line in its 353 × 180 artboard, and the rules its traveller follows. Pure geometry: the line is x-monotonic,
/// so a lookup from x gives the point on it; the drag's resistance and the release's stop are `Motion`'s rules.
struct StellarTrailPath {
    /// The one sampled line, built once.
    static let shared = StellarTrailPath()

    /// The line's start: the start dot, where the traveller first rests.
    static let start = CGPoint(x: 12, y: 150)

    /// The line's five cubic segments, each from the previous one's end (the first from `start`): its two control
    /// points and its end. The last one runs on past Disperse and fades out, so the line reads as going on.
    private static let segments: [(control1: CGPoint, control2: CGPoint, end: CGPoint)] = [
        (CGPoint(x: 36, y: 150), CGPoint(x: 52, y: 112), CGPoint(x: 82, y: 112)),
        (CGPoint(x: 112, y: 112), CGPoint(x: 124, y: 148), CGPoint(x: 156, y: 148)),
        (CGPoint(x: 192, y: 148), CGPoint(x: 196, y: 64), CGPoint(x: 230, y: 64)),
        (CGPoint(x: 262, y: 64), CGPoint(x: 272, y: 108), CGPoint(x: 302, y: 108)),
        (CGPoint(x: 322, y: 108), CGPoint(x: 334, y: 92), CGPoint(x: 341, y: 80)),
    ]

    /// Where the line ends, past Disperse: it has faded out by here.
    static var end: CGPoint { segments[segments.count - 1].end }

    /// The four stops after the start, on the line, in the order the descriptor names them.
    static let nodes: [(feature: OnboardingFeature, point: CGPoint)] = [
        (.swap, CGPoint(x: 82, y: 112)),
        (.earn, CGPoint(x: 156, y: 148)),
        (.launch, CGPoint(x: 230, y: 64)),
        (.disperse, CGPoint(x: 302, y: 108)),
    ]

    /// Where the traveller can come to rest: the start dot and the four nodes, left to right.
    static let stops: [CGFloat] = [start.x] + nodes.map { $0.point.x }

    /// Points sampled along each segment, its two ends included (a segment's first point is the previous one's last).
    static let samplesPerSegment = 61
    /// A node becomes active (its ring turns BrandAct, its name shows) once the traveller is this close to it, in x.
    static let activeReach: CGFloat = 18
    /// An active node stays active until the traveller is further than this from it, so its name doesn't flicker at
    /// the edge.
    static let keepReach: CGFloat = 30
    /// Past the first or last stop a drag resists as if what is dragged were this long (`Motion.rubberBand`).
    static let overshootDimension: CGFloat = 48

    /// The line to draw, in artboard points.
    static var path: Path { drawn }

    private static let drawn: Path = {
        var path = Path()
        path.move(to: start)
        for segment in segments {
            path.addCurve(to: segment.end, control1: segment.control1, control2: segment.control2)
        }
        return path
    }()

    /// The line as a polyline, left to right, with no point repeated: x only increases.
    let samples: [CGPoint]
    /// The length of the line from its start to each sample.
    let lengths: [CGFloat]

    init() {
        var points: [CGPoint] = []
        var from = Self.start
        for segment in Self.segments {
            let last = Self.samplesPerSegment - 1
            // A segment's first point is the previous segment's last: it is taken once.
            for step in (points.isEmpty ? 0 : 1)...last {
                points.append(Self.cubic(from, segment.control1, segment.control2, segment.end, t: CGFloat(step) / CGFloat(last)))
            }
            from = segment.end
        }
        var lengths: [CGFloat] = [0]
        for index in points.indices.dropFirst() {
            let (a, b) = (points[index - 1], points[index])
            lengths.append(lengths[index - 1] + hypot(b.x - a.x, b.y - a.y))
        }
        samples = points
        self.lengths = lengths
    }

    /// The whole line's length.
    var length: CGFloat { lengths.last ?? 0 }

    /// The line's height at `x`, from the samples on either side; held at the line's ends outside them.
    func y(atX x: CGFloat) -> CGFloat {
        let (index, fraction) = locate(x)
        return samples[index - 1].y + (samples[index].y - samples[index - 1].y) * fraction
    }

    /// How far along the line `x` is, by length: 0 at the start dot, 1 where the line ends.
    func progress(atX x: CGFloat) -> CGFloat {
        guard length > 0 else { return 0 }
        let (index, fraction) = locate(x)
        return (lengths[index - 1] + (lengths[index] - lengths[index - 1]) * fraction) / length
    }

    /// Where the traveller is drawn at `x`: on the line, or, past either end (while a drag resists), on from that end
    /// along the line's direction there.
    func point(atX x: CGFloat) -> CGPoint {
        guard let first = samples.first, let last = samples.last else { return Self.start }
        if x < first.x { return CGPoint(x: x, y: first.y + Self.slope(from: first, to: Self.segments[0].control1) * (x - first.x)) }
        if x > last.x {
            let final = Self.segments[Self.segments.count - 1]
            return CGPoint(x: x, y: last.y + Self.slope(from: final.control2, to: final.end) * (x - last.x))
        }
        return CGPoint(x: x, y: y(atX: x))
    }

    /// The node the traveller at `x` makes active, given the one active now (`current`): a node within `activeReach`
    /// becomes active; the current one stays until the traveller is further than `keepReach` from it; else none.
    func activeNode(atX x: CGFloat, current: OnboardingFeature?) -> OnboardingFeature? {
        if let near = Self.nodes.first(where: { abs($0.point.x - x) <= Self.activeReach }) { return near.feature }
        if let current, let node = Self.nodes.first(where: { $0.feature == current }), abs(node.point.x - x) <= Self.keepReach {
            return current
        }
        return nil
    }

    /// The traveller's x for a drag that would put it at `raw`: one to one between the first and last stops, resisting
    /// past them (`Motion.rubberBand`, never more than `overshootDimension` beyond).
    static func dragged(_ raw: CGFloat) -> CGFloat {
        guard let low = stops.first, let high = stops.last else { return raw }
        if raw < low { return low + Motion.rubberBand(raw - low, dimension: overshootDimension) }
        if raw > high { return high + Motion.rubberBand(raw - high, dimension: overshootDimension) }
        return raw
    }

    /// The stop a release at `x` with `velocity` (artboard points per second) settles on: the one nearest where its
    /// momentum would carry it (`Motion.nearest`).
    static func target(from x: CGFloat, velocity: CGFloat) -> CGFloat {
        Motion.nearest(stops, from: x, velocity: velocity) ?? start.x
    }

    // MARK: - Lookup

    /// The sample at or just right of `x` (index ≥ 1) and how far `x` is from the one before it to that one (0 to 1).
    /// `x` is held to the line's ends.
    private func locate(_ x: CGFloat) -> (index: Int, fraction: CGFloat) {
        guard samples.count > 1, let first = samples.first, let last = samples.last else { return (1, 0) }
        let held = min(max(x, first.x), last.x)
        var low = 1
        var high = samples.count - 1
        while low < high {
            let middle = (low + high) / 2
            if samples[middle].x < held { low = middle + 1 } else { high = middle }
        }
        let (a, b) = (samples[low - 1], samples[low])
        let span = b.x - a.x
        return (low, span > 0 ? min(max((held - a.x) / span, 0), 1) : 1)
    }

    private static func cubic(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, t: CGFloat) -> CGPoint {
        let u = 1 - t
        let (a, b, c, d) = (u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t)
        return CGPoint(x: a * p0.x + b * p1.x + c * p2.x + d * p3.x, y: a * p0.y + b * p1.y + c * p2.y + d * p3.y)
    }

    private static func slope(from a: CGPoint, to b: CGPoint) -> CGFloat {
        let run = b.x - a.x
        return run == 0 ? 0 : (b.y - a.y) / run
    }
}

/// The hero. `playsEntrance`: it assembles as Landing comes on from launch (the line draws, the nodes come up as the
/// line reaches them, then the traveller); otherwise it shows as it is. `isEnabled`: it takes drags (not while a
/// sign-in is under way). `reportsFlight`: its traveller reports its frame, so a sign-in can fly it onto the track
/// (only on Landing's root with the sheet closed).
struct StellarTrailHero: View {
    private let playsEntrance: Bool
    private let isEnabled: Bool
    private let reportsFlight: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(OnboardingFlight.self) private var flight: OnboardingFlight?
    /// Whether the pieces are in place; false until the entrance plays.
    @State private var assembled: Bool
    /// The traveller's x in the artboard.
    @State private var x: CGFloat = StellarTrailPath.start.x
    /// The node the traveller is at, whose ring and name show.
    @State private var active: OnboardingFeature?
    /// What this drag is: decided at its first movement. Nil while no drag is under way.
    @State private var axis: DragAxis?
    /// The traveller's x when the drag took hold of it.
    @State private var dragStart: CGFloat = StellarTrailPath.start.x
    /// The drag took hold mid-settle: it follows the finger through `Motion.grab`, so the traveller is caught, not
    /// snapped to the finger.
    @State private var catching = false
    /// A release's settle is under way.
    @State private var settling = false
    /// Which settle is the latest: an earlier one's completion, arriving late, finishes nothing.
    @State private var settleID = 0
    /// Where the traveller is drawn, animation frames included: a drag that catches it mid-settle starts there.
    @State private var trace = TravellerTrace()
    /// A finger is on the hero; it goes false however the drag ends, cancelled ones included.
    @GestureState private var touching = false

    private enum DragAxis {
        /// Along the line: the drag moves the traveller.
        case horizontal
        /// Mostly up or down: the drag is the scroll view's, and the hero ignores it to its end.
        case other
    }

    init(playsEntrance: Bool, isEnabled: Bool, reportsFlight: Bool) {
        self.playsEntrance = playsEntrance
        self.isEnabled = isEnabled
        self.reportsFlight = reportsFlight
        _assembled = State(initialValue: !playsEntrance)
    }

    var body: some View {
        GeometryReader { geo in
            let board = OnboardingLayout.heroArtboard
            // Aspect-fit, never larger than drawn: a taller frame centres the artboard.
            let scale = min(1, geo.size.width / board.width, geo.size.height / board.height)
            if geo.size.height >= OnboardingLayout.heroMinHeight, scale > 0 {
                artboard
                    .frame(width: board.width, height: board.height)
                    .scaleEffect(scale)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .contentShape(Rectangle())
                    .simultaneousGesture(drag(scale: scale))
            }
        }
        // With Reduce Motion the whole hero fades in once, already drawn.
        .opacity(reduceMotion && !assembled ? 0 : 1)
        .allowsHitTesting(isEnabled)
        .accessibilityHidden(true)
        .onAppear(perform: assemble)
        .onChange(of: touching) { _, down in
            if !down { dragGone() }
        }
    }

    /// Everything is placed in the artboard's own points, left to right whatever the language's direction.
    private var artboard: some View {
        let shown = assembled || reduceMotion
        return ZStack {
            line(drawn: shown)
            Circle()
                .fill(OnboardingColor.textPrimary)
                .frame(width: Metrics.startDot, height: Metrics.startDot)
                .opacity(shown ? 1 : 0)
                .position(StellarTrailPath.start)
            traveller(shown: shown)
                .modifier(TravellerOnTheLine(x: x, trace: trace))
            ForEach(StellarTrailPath.nodes.indices, id: \.self) { index in
                node(StellarTrailPath.nodes[index], shown: shown)
            }
            ZStack {
                if let active, let node = StellarTrailPath.nodes.first(where: { $0.feature == active }) {
                    chip(node)
                        .id(active)
                        .transition(.opacity)
                }
            }
            .animation(OnboardingMotion.crossfade, value: active)
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    /// The line, drawn from its start as the entrance plays, fading out over its last stretch.
    private func line(drawn: Bool) -> some View {
        let board = OnboardingLayout.heroArtboard
        return StellarTrailPath.path
            .trim(from: 0, to: drawn ? 1 : 0)
            .stroke(OnboardingColor.controlBorder, style: StrokeStyle(lineWidth: Metrics.lineWidth, lineCap: .round, lineJoin: .round))
            .frame(width: board.width, height: board.height)
            .mask {
                LinearGradient(stops: [.init(color: .black, location: Metrics.fadeFrom / board.width),
                                       .init(color: .clear, location: StellarTrailPath.end.x / board.width)],
                               startPoint: UnitPoint(x: 0, y: 0.5), endPoint: UnitPoint(x: 1, y: 0.5))
            }
    }

    /// "You": a BrandAct disc ringed in Canvas so it stands off the line. The disc itself is what the flight starts
    /// from; while its copy flies, the ring goes too, so nothing is left behind on the line.
    private func traveller(shown: Bool) -> some View {
        let flying = flight?.hidesSource == true
        return Circle()
            .fill(OnboardingColor.brandAct)
            .frame(width: OnboardingLayout.traveller, height: OnboardingLayout.traveller)
            .onboardingFlightSource(reportsFlight)
            .padding(Metrics.travellerRing)
            .background {
                Circle()
                    .fill(OnboardingColor.canvas)
                    .animation(nil) { $0.opacity(flying ? 0 : 1) }
            }
            .scaleEffect(shown ? 1 : Metrics.travellerEntranceScale)
            .opacity(shown ? 1 : 0)
            .animation(reduceMotion ? nil : OnboardingMotion.settle(false).delay(Metrics.travellerDelay), value: assembled)
    }

    /// A stop's glyph in its circle, drawn over the traveller; BrandAct-ringed while active. It comes up as the line
    /// reaches it.
    private func node(_ node: (feature: OnboardingFeature, point: CGPoint), shown: Bool) -> some View {
        let isActive = node.feature == active
        let reached = Double(StellarTrailPath.shared.progress(atX: node.point.x)) * Metrics.drawDuration
        return OnboardingNode(systemImage: node.feature.symbol, diameter: OnboardingLayout.heroNode, glyph: Metrics.nodeGlyph,
                              fill: OnboardingColor.surface,
                              stroke: isActive ? OnboardingColor.brandAct : OnboardingColor.controlBorder,
                              strokeWidth: isActive ? Metrics.activeStroke : OnboardingLayout.hairlineWidth)
            .animation(OnboardingMotion.crossfade, value: isActive)
            .scaleEffect(shown ? 1 : Metrics.nodeEntranceScale)
            .opacity(shown ? 1 : 0)
            .animation(reduceMotion ? nil : OnboardingMotion.settle(false).delay(reached), value: assembled)
            .position(node.point)
    }

    /// The active stop's name in a capsule, above the node (below it for Launch, which sits high), kept inside the
    /// artboard.
    private func chip(_ node: (feature: OnboardingFeature, point: CGPoint)) -> some View {
        HeroChipPlacement(anchor: node.point, above: node.point.y > Metrics.chipBelowAbove) {
            node.feature.name
                .font(.footnote.weight(.semibold))
                .foregroundStyle(OnboardingColor.textPrimary)
                .fixedSize()
                .padding(.horizontal, Space.close)
                .frame(minHeight: Metrics.chipHeight)
                .background(OnboardingColor.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(OnboardingColor.controlBorder, lineWidth: OnboardingLayout.hairlineWidth))
                // Decorative and inside a fixed artboard: it stops growing where the artboard still holds it.
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
    }

    // MARK: - Entrance

    /// Plays the entrance once: the line draws on `Motion.settle`, each node and the traveller on their own delay. With
    /// Reduce Motion, one short fade. A hero that returns (a pop, a sheet closing) is already assembled.
    private func assemble() {
        guard !assembled else { return }
        withAnimation(OnboardingMotion.settle(reduceMotion)) { assembled = true }
    }

    // MARK: - Drag

    /// One to one along the line, in artboard points (the artboard is drawn at `scale`). The axis is decided at the
    /// first movement, so an up-or-down drag stays the scroll view's.
    private func drag(scale: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: Metrics.dragThreshold)
            .updating($touching) { _, down, _ in down = true }
            .onChanged { value in track(dx: value.translation.width / scale, dy: value.translation.height / scale) }
            .onEnded { value in release(velocity: value.velocity.width / scale) }
    }

    private func track(dx: CGFloat, dy: CGFloat) {
        if axis == nil {
            guard abs(dx) > Metrics.axisRatio * abs(dy) else {
                axis = .other
                return
            }
            axis = .horizontal
            // Taken hold of mid-settle: the drag starts where the traveller is drawn, not where it was going; the
            // settle is over, and its completion no longer acts.
            dragStart = settling ? trace.x : x
            catching = settling
            settling = false
            settleID &+= 1
        }
        guard axis == .horizontal else { return }
        let next = StellarTrailPath.dragged(dragStart + dx)
        if catching {
            withAnimation(Motion.grab) { x = next }
        } else {
            x = next
        }
        let near = StellarTrailPath.shared.activeNode(atX: next, current: active)
        if near != active {
            active = near
            if near != nil { Haptics.selection() }
        }
    }

    private func release(velocity: CGFloat) {
        defer {
            axis = nil
            catching = false
        }
        guard axis == .horizontal else { return }
        settle(velocity: velocity)
    }

    /// The drag went without an end (the system cancelled it, the hero stopped taking touches): the traveller settles
    /// where it is nearest. After a normal end `release` has already run, and this does nothing.
    private func dragGone() {
        guard axis != nil else { return }
        let wasTracking = axis == .horizontal
        axis = nil
        catching = false
        if wasTracking { settle(velocity: 0) }
    }

    /// Springs the traveller to the stop the release was heading for, from the finger's speed, with the little bounce a
    /// gesture earns (an ease-out with Reduce Motion). A name it leaves goes at once; the stop's own name shows, with a
    /// selection tick, as it arrives.
    private func settle(velocity: CGFloat) {
        let target = StellarTrailPath.target(from: x, velocity: velocity)
        let arriving = StellarTrailPath.shared.activeNode(atX: target, current: nil)
        if arriving != active { active = nil }
        settling = true
        settleID &+= 1
        let id = settleID
        let spring = Motion.spring(velocity: Motion.relativeVelocity(velocity, from: x, to: target), bounce: Metrics.settleBounce,
                                   reduceMotion: reduceMotion)
        withAnimation(spring) {
            x = target
        } completion: {
            guard settleID == id else { return }
            settling = false
            if let arriving, arriving != active {
                active = arriving
                Haptics.selection()
            }
        }
    }

    // MARK: - Metrics

    /// The hero's own measures, in artboard points (the spec's "One line, four stops").
    private enum Metrics {
        static let lineWidth: CGFloat = 1.5
        /// The line is opaque up to here and fades out to its end.
        static let fadeFrom: CGFloat = 312
        static let startDot: CGFloat = 8
        /// The Canvas ring around the traveller.
        static let travellerRing: CGFloat = 2
        static let nodeGlyph: CGFloat = 20
        /// An active node's BrandAct ring.
        static let activeStroke: CGFloat = 2
        static let chipHeight: CGFloat = 28
        /// A node lower than this (a larger y) shows its name above it; a higher one below.
        static let chipBelowAbove: CGFloat = 90
        /// How long the line takes to reach its end as it draws, in seconds: a node comes up as the line reaches it.
        static let drawDuration = 0.6
        static let nodeEntranceScale: CGFloat = 0.92
        static let travellerEntranceScale: CGFloat = 0.6
        /// The traveller comes on once the line is mostly drawn, in seconds.
        static let travellerDelay = 0.45
        /// A drag moves this far before it counts, in points on screen.
        static let dragThreshold: CGFloat = 10
        /// Along the line means more sideways than up or down by this much.
        static let axisRatio: CGFloat = 1.2
        /// The settle after a drag: the little bounce a gesture earns.
        static let settleBounce = 0.12
    }
}

/// Where the hero's traveller was last drawn. A drag reads it when it takes hold mid-settle; nothing observes it, so
/// noting a frame redraws nothing.
@MainActor
private final class TravellerTrace {
    var x: CGFloat = StellarTrailPath.start.x
}

/// Puts the traveller on the line at `x`. While `x` animates this runs for every frame, so a settle travels along the
/// line rather than straight across it between two of its points, and each drawn x is noted in `trace`.
private struct TravellerOnTheLine: ViewModifier, Animatable {
    var x: CGFloat
    let trace: TravellerTrace

    var animatableData: CGFloat {
        get { x }
        set { x = newValue }
    }

    func body(content: Content) -> some View {
        trace.x = x
        return content.position(StellarTrailPath.shared.point(atX: x))
    }
}

/// Places the chip's capsule `Space.tight` beyond the node's edge (above or below), centred on it, then moved only as
/// far as needed to stay inside the artboard. A layout, so the clamp uses the capsule's real size in the same pass.
private struct HeroChipPlacement: Layout {
    let anchor: CGPoint
    let above: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let board = OnboardingLayout.heroArtboard
        return CGSize(width: proposal.width ?? board.width, height: proposal.height ?? board.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let gap = OnboardingLayout.heroNode / 2 + Space.tight
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let x = min(max(anchor.x - size.width / 2, 0), max(bounds.width - size.width, 0))
            let y = min(max(above ? anchor.y - gap - size.height : anchor.y + gap, 0), max(bounds.height - size.height, 0))
            subview.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), proposal: ProposedViewSize(size))
        }
    }
}
#endif
