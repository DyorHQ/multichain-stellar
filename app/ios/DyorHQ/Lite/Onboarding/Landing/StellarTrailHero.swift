// Landing's trail hero (the approved "Trailhead" spec, "One line, four stops", and its tour): an
// ink line through the four things DyorHQ does (Swap, Earn, Launch, Disperse) and the purple "you" traveller. Once
// Landing is in place the traveller tours the line on its own: from the start dot it travels to each stop in turn, the
// stop's ring lights up and the caption under the line says what that feature does, then it goes on; after Disperse it
// starts again from the dot, for as long as Landing shows it. Where the caption has no room under the line
// (a small iPhone, larger text), the stop's name shows in a chip by its node instead. A finger can take the traveller
// and drag it along the line one to one; let go, it springs to the nearest stop the drag was heading for and that
// stop's caption shows, and the tour leaves it to the finger from then on. The tour rests while Landing is covered
// (More options, the testnet note, the passkey choice, a pushed form, a sign-in), while a finger is on it, still or
// moving, while the app isn't active, while VoiceOver runs, and when iOS is set not to play animations on its own.
// With Reduce Motion the traveller doesn't travel: it fades from one stop to the next. VoiceOver reads the four stops
// and their captions in order, as four lines, and the hero announces nothing. At the accessibility text sizes Landing
// has no hero and lists the stops instead (`StellarTrailStopList`).
// When a sign-in from Landing goes through, the traveller is what flies onto the progress track (`OnboardingFlight`).
// Internal builds only (STELLAR_LITE).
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
    /// A node becomes active (its ring turns BrandAct, its caption shows) once the traveller is this close to it, in x.
    static let activeReach: CGFloat = 18
    /// An active node stays active until the traveller is further than this from it, so its caption doesn't flicker
    /// at the edge.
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

/// The tour the hero plays on its own: its order, its timing, when it rests, and how the hero shares its height between
/// the line and the caption. Pure, so it can be tested without a screen.
enum StellarTrailTour {
    /// What the traveller does next from where it rests.
    enum Step: Equatable {
        /// Travels along the line to this stop's node.
        case travel(to: OnboardingFeature)
        /// Past the last stop: fades out and comes back on the start dot.
        case restart
    }

    /// From Landing coming on to the first move: the entrance has played (the line draws in 0.6 s, the traveller comes
    /// on after it) and the screen can be read.
    static let firstWait: Duration = .milliseconds(1600)
    /// How long the traveller rests at a stop, its caption showing, before it moves on: about 2.5 s, so the hero reads
    /// as moving. The tour goes round for as long as Landing shows it, so a caption missed comes round again.
    static let dwell: Duration = .milliseconds(2500)
    /// After Landing comes back into view (More options or the testnet note closed, a form popped, a sign-in that
    /// didn't go through, the app active again), the tour waits this long before it goes on from where the traveller is.
    static let resumeWait: Duration = .seconds(4)
    /// Back on the start dot, before setting off again.
    static let restartWait: Duration = .milliseconds(900)
    /// The traveller's fade out and back in: at the restart, and between stops with Reduce Motion.
    static let fade = 0.25
    /// Travel takes this long for every 100 artboard points of line, held to `travelRange`, so a long leg isn't slow and
    /// a short one isn't abrupt.
    static let secondsPerHundred = 0.85
    static let travelRange: ClosedRange<Double> = 0.6...1.3

    /// Whether the tour plays. It needs all of these: Landing shows the hero with nothing over it or under way
    /// (`tours`); the hero has assembled and its line is drawn; the app is active; no finger is on the hero; VoiceOver
    /// isn't running; iOS plays animations on its own (Settings › Accessibility › Motion › Auto-Play Animated Images);
    /// and a drag hasn't taken the traveller (that stops the tour for the visit). It has no end of its own: it goes
    /// round for as long as Landing shows it.
    static func runs(tours: Bool, assembled: Bool, drawn: Bool, appActive: Bool, touched: Bool, voiceOver: Bool,
                     autoPlays: Bool, stopped: Bool) -> Bool {
        tours && assembled && drawn && appActive && !touched && !voiceOver && autoPlays && !stopped
    }

    /// What VoiceOver reads for the hero, one line per stop in the tour's order: the stop's name, then its caption, in
    /// the app's language.
    static var spokenStops: [String] {
        OnboardingFeature.allCases.map { "\($0.spokenName). \(tr($0.tourLine))" }
    }

    /// The step after resting at `x`: travel to the first node clearly to its right, or, past the last, start again.
    static func step(after x: CGFloat) -> Step {
        if let next = StellarTrailPath.nodes.first(where: { $0.point.x > x + StellarTrailPath.activeReach }) {
            return .travel(to: next.feature)
        }
        return .restart
    }

    /// Where a stop's node is, in x.
    static func x(of feature: OnboardingFeature) -> CGFloat {
        StellarTrailPath.nodes.first { $0.feature == feature }?.point.x ?? StellarTrailPath.start.x
    }

    /// How long the traveller takes from `from` to `to`, in seconds, by the length of line between them.
    static func travelSeconds(from: CGFloat, to: CGFloat, path: StellarTrailPath = .shared) -> Double {
        let distance = Double(abs(path.progress(atX: to) - path.progress(atX: from)) * path.length)
        return min(max(distance / 100 * secondsPerHundred, travelRange.lowerBound), travelRange.upperBound)
    }

    /// The travel's curve: eased in and out, so the traveller sets off and arrives gently.
    static func travel(seconds: Double) -> Animation {
        .timingCurve(0.42, 0, 0.58, 1, duration: seconds)
    }

    // MARK: - Line and caption

    /// How the hero shares its height: the line's slot (0 when there is no room to draw it) and whether the caption
    /// shows under it. Without the caption, the active stop's name shows in a chip by its node instead.
    struct Fit: Equatable {
        let line: CGFloat
        let showsCaption: Bool
    }

    /// Between the line and the caption, in points on screen.
    static let captionGap: CGFloat = Space.close

    /// The caption shows only while the line above it keeps two thirds of its full height (and at least the hero's
    /// minimum): a caption never halves the picture. Where it can't, the line takes the whole height and the stop's
    /// name shows in its chip. `height` and `width` are the hero's; `caption` is the tallest caption's height (0 until
    /// measured).
    static func fit(height: CGFloat, width: CGFloat, caption: CGFloat) -> Fit {
        let board = OnboardingLayout.heroArtboard
        let full = board.height * min(1, max(width, 0) / board.width)
        let lineRoom = height - caption - captionGap
        if caption > 0, lineRoom >= max(OnboardingLayout.heroMinHeight, full * 2 / 3) {
            return Fit(line: min(full, lineRoom), showsCaption: true)
        }
        return Fit(line: height >= OnboardingLayout.heroMinHeight ? height : 0, showsCaption: false)
    }

    /// While the slot above the doors squeezes the hero (an error card, the waiting line), the line never grows: it
    /// keeps at most the height it had at rest, even where the caption gives way to the chip.
    static func squeezed(_ fit: Fit, lineAtRest: CGFloat) -> Fit {
        guard fit.line > lineAtRest else { return fit }
        let line = lineAtRest >= OnboardingLayout.heroMinHeight ? lineAtRest : 0
        return Fit(line: line, showsCaption: fit.showsCaption)
    }
}

extension OnboardingFeature {
    /// What the feature does, in a line: the hero's caption under its name while the traveller rests on it, and the
    /// line under its name in Landing's list of stops at the largest text sizes.
    var tourLine: LocalizedStringResource {
        switch self {
        case .swap:
            LocalizedStringResource("Swap assets easily, with prices compared across Stellar venues.", table: "StellarOnboarding", comment: "Onboarding's first screen, under the picture while its moving dot rests on Swap (shown under the word Swap): what Swap does. DyorHQ compares the quotes of Stellar's trading venues (the Stellar DEX and Soroswap) for the swap; call them by the word used in 'Compares Stellar venues for your swap.' (es plataformas, fr plateformes, ko 거래소, zh-Hans 交易场所). The prices are those venues' quotes for the swap, not the price of Stellar or XLM; never promise the best price. Stellar is a network's name, never translated. Up to 2 lines")
        case .earn:
            LocalizedStringResource("Earn yield on the assets you deposit. Rates change.", table: "StellarOnboarding", comment: "Onboarding's first screen, under the picture while its moving dot rests on Earn (shown under the word Earn): what Earn does. Deposited assets are lent on Blend and earn interest (the yield), at rates that change: no promise of a return. 'Rates change' as in 'Lend on Blend to earn interest. Rates change.' Up to 2 lines")
        case .launch:
            LocalizedStringResource("Launch your own coin on Stellar.", table: "StellarOnboarding", comment: "Onboarding's first screen, under the picture while its moving dot rests on Launch (shown under the word Launch): what Launch does, create a new coin. Coin and launch as in 'Launch a coin on Stellar.' Stellar is a network's name, never translated. Up to 2 lines")
        case .disperse:
            LocalizedStringResource("Send to many addresses in one go.", table: "StellarOnboarding", comment: "Onboarding's first screen, under the picture while its moving dot rests on Disperse (shown under the word Disperse): what Disperse does, pay many addresses at once. 'In one go' means one confirmation: a long list goes out as several transactions, so never say one transaction. Up to 2 lines")
        }
    }
}

/// A stop's name over its line, centred: the hero's caption, and one entry of Landing's list of stops at the largest
/// text sizes.
struct StellarTrailStopText: View {
    let feature: OnboardingFeature

    var body: some View {
        VStack(spacing: Space.hair) {
            feature.name
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(OnboardingColor.textPrimary)
            Paragraph(feature.tourLine)
                .font(.footnote)
                .foregroundStyle(OnboardingColor.textSecondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }
}

/// Landing's list of the four stops at the largest text sizes, where there is no hero: each stop's name and line, in the
/// tour's order, still and never cut. VoiceOver reads each stop as one element.
struct StellarTrailStopList: View {
    var body: some View {
        VStack(spacing: Space.close) {
            ForEach(OnboardingFeature.allCases, id: \.self) { feature in
                StellarTrailStopText(feature: feature)
                    .accessibilityElement(children: .combine)
            }
        }
    }
}

/// The hero. `playsEntrance`: it assembles as Landing comes on from launch (the line draws, the nodes come up as the
/// line reaches them, then the traveller); otherwise it shows as it is. `isEnabled`: it takes drags (not while a
/// sign-in is under way). `reportsFlight`: its traveller reports its frame, so a sign-in can fly it onto the track
/// (only on Landing's root with the sheet closed). `tours`: the traveller may tour the line on its own (Landing is in
/// view with nothing over it or under way). `squeezed`: the slot above the doors is taking room from the hero (an error
/// card, the waiting line), so the line doesn't grow.
struct StellarTrailHero: View {
    private let playsEntrance: Bool
    private let isEnabled: Bool
    private let reportsFlight: Bool
    private let tours: Bool
    private let squeezed: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityPlayAnimatedImages) private var autoPlays
    @Environment(\.scenePhase) private var scenePhase
    @Environment(OnboardingFlight.self) private var flight: OnboardingFlight?
    /// Whether the pieces are in place; false until the entrance plays.
    @State private var assembled: Bool
    /// The traveller's x in the artboard.
    @State private var x: CGFloat = StellarTrailPath.start.x
    /// The node the traveller is at, whose ring and caption (or chip) show.
    @State private var active: OnboardingFeature?
    /// What this drag is: decided at its first movement. Nil while no drag is under way.
    @State private var axis: DragAxis?
    /// The traveller's x when the drag took hold of it.
    @State private var dragStart: CGFloat = StellarTrailPath.start.x
    /// The drag took hold mid-settle: it follows the finger through `Motion.grab`, so the traveller is caught, not
    /// snapped to the finger.
    @State private var catching = false
    /// A settle (after a drag) or a tour's travel is under way.
    @State private var settling = false
    /// Which settle or travel is the latest: an earlier one's completion, arriving late, finishes nothing.
    @State private var settleID = 0
    /// Where the traveller is drawn, animation frames included: a drag that catches it mid-settle starts there.
    @State private var trace = TravellerTrace()
    /// The traveller has faded out for the tour (its restart, or a step with Reduce Motion).
    @State private var faded = false
    /// The tour has played since the hero came on: when it starts again it waits `resumeWait`, not `firstWait`.
    @State private var toured = false
    /// A drag took the traveller: the tour doesn't go on by itself for the rest of this visit.
    @State private var stopped = false
    /// The hero's size, as laid out.
    @State private var size: CGSize = .zero
    /// The caption's height at the hero's width, measured from a hidden copy of the tallest caption.
    @State private var captionHeight: CGFloat = 0
    /// The line's slot while nothing squeezes the hero: a squeeze never makes the line taller than this.
    @State private var lineAtRest: CGFloat = .greatestFiniteMagnitude
    /// A drag is under way on the hero; it goes false however the drag ends, cancelled ones included.
    @GestureState private var touching = false
    /// A finger is on the hero, still or moving (`onboardingTouches`): the tour rests under it. A drag only starts
    /// after 10 pt, so `touching` alone misses a finger held still.
    @State private var fingerDown = false

    private enum DragAxis {
        /// Along the line: the drag moves the traveller.
        case horizontal
        /// Mostly up or down: the drag is the scroll view's, and the hero ignores it to its end.
        case other
    }

    /// What restarts the tour's task: whether it runs, and Reduce Motion (a change mid-tour switches travel and fades).
    private struct TourKey: Hashable {
        let runs: Bool
        let reduceMotion: Bool
    }

    init(playsEntrance: Bool, isEnabled: Bool, reportsFlight: Bool, tours: Bool, squeezed: Bool) {
        self.playsEntrance = playsEntrance
        self.isEnabled = isEnabled
        self.reportsFlight = reportsFlight
        self.tours = tours
        self.squeezed = squeezed
        _assembled = State(initialValue: !playsEntrance)
    }

    /// The line's slot and the caption for a hero of `size`, squeezed or not.
    private func fit(_ size: CGSize) -> StellarTrailTour.Fit {
        let fit = StellarTrailTour.fit(height: size.height, width: size.width, caption: captionHeight)
        return squeezed ? StellarTrailTour.squeezed(fit, lineAtRest: lineAtRest) : fit
    }

    /// Whether the tour plays now (`StellarTrailTour.runs`).
    private var tourRuns: Bool {
        StellarTrailTour.runs(tours: tours, assembled: assembled, drawn: fit(size).line > 0, appActive: scenePhase == .active,
                              touched: touching || fingerDown || axis != nil, voiceOver: voiceOver, autoPlays: autoPlays, stopped: stopped)
    }

    var body: some View {
        GeometryReader { geo in
            let board = OnboardingLayout.heroArtboard
            let fit = fit(geo.size)
            // Aspect-fit, never larger than drawn.
            let scale = min(1, geo.size.width / board.width, fit.line / board.height)
            VStack(spacing: StellarTrailTour.captionGap) {
                if fit.line > 0, scale > 0 {
                    artboard(chip: !fit.showsCaption)
                        .frame(width: board.width, height: board.height)
                        .scaleEffect(scale)
                        .frame(width: geo.size.width, height: fit.line)
                        .contentShape(Rectangle())
                        .simultaneousGesture(drag(scale: scale))
                }
                if fit.showsCaption {
                    caption
                        .frame(width: geo.size.width, height: captionHeight)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .onboardingTouches($fingerDown)
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        // The caption's height at this width, from a hidden copy: every feature's caption is in it, so the height is
        // the tallest one's and doesn't change as the tour goes on.
        .background(alignment: .top) {
            caption
                .fixedSize(horizontal: false, vertical: true)
                .hidden()
                .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { captionHeight = $0 }
        }
        // With Reduce Motion the whole hero fades in once, already drawn.
        .opacity(reduceMotion && !assembled ? 0 : 1)
        .allowsHitTesting(isEnabled)
        // VoiceOver reads the stops and their captions as lines of text, in order, never the moving picture.
        .accessibilityRepresentation {
            VStack {
                ForEach(StellarTrailTour.spokenStops, id: \.self) { Text(verbatim: $0) }
            }
        }
        .onAppear(perform: assemble)
        .onChange(of: touching) { _, down in
            if !down { dragGone() }
        }
        // Disabled mid-touch (a sign-in began): the touch's end may never reach the hero.
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { fingerDown = false }
        }
        .onChange(of: RestKey(size: size, caption: captionHeight, squeezed: squeezed), initial: true) { _, key in
            if !key.squeezed {
                lineAtRest = StellarTrailTour.fit(height: key.size.height, width: key.size.width, caption: key.caption).line
            }
        }
        .task(id: TourKey(runs: tourRuns, reduceMotion: reduceMotion)) {
            guard tourRuns else { return }
            await tour()
        }
    }

    /// What the line's height at rest depends on.
    private struct RestKey: Equatable {
        let size: CGSize
        let caption: CGFloat
        let squeezed: Bool
    }

    /// Everything is placed in the artboard's own points, left to right whatever the language's direction. `chip`: the
    /// caption has no room under the line, so the active stop's name shows in a chip by its node.
    private func artboard(chip showsChip: Bool) -> some View {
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
                if showsChip, let active, let node = StellarTrailPath.nodes.first(where: { $0.feature == active }) {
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
            .opacity(faded ? 0 : 1)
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
    /// artboard: where there is no room for the caption under the line.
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

    /// Under the line: the active stop's name and what it does, centred. Every feature's caption is laid out in the
    /// same place and only the active one shows, so the caption keeps one height and nothing under it moves; before the
    /// first stop, and between stops, it is empty. VoiceOver reads the hero's own lines instead (`spokenStops`).
    private var caption: some View {
        ZStack(alignment: .top) {
            ForEach(OnboardingFeature.allCases, id: \.self) { feature in
                StellarTrailStopText(feature: feature)
                    .opacity(feature == active ? 1 : 0)
            }
        }
        .animation(OnboardingMotion.crossfade, value: active)
        // Under a fixed artboard: it stops growing where the hero still holds it. At the accessibility sizes Landing
        // has no hero and lists the stops instead (`StellarTrailStopList`).
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    // MARK: - Entrance

    /// Plays the entrance once: the line draws on `Motion.settle`, each node and the traveller on their own delay. With
    /// Reduce Motion, one short fade. A hero that returns (a pop, a sheet closing) is already assembled.
    private func assemble() {
        guard !assembled else { return }
        withAnimation(OnboardingMotion.settle(reduceMotion)) { assembled = true }
    }

    // MARK: - Tour

    /// Runs the tour until its task is cancelled (Landing covered, a sign-in, a finger on the hero, the app in the
    /// background, VoiceOver, Reduce Motion changing): wait, then the next step, round and round. It goes on from
    /// wherever the traveller rests. A fade cut short brings the traveller back, with
    /// its stop's ring and caption.
    private func tour() async {
        var wait = toured ? StellarTrailTour.resumeWait : StellarTrailTour.firstWait
        toured = true
        defer {
            if faded {
                reappear()
                // A drag sets `active` itself, and a settle on arrival.
                if axis != .horizontal, !settling { active = StellarTrailPath.shared.activeNode(atX: x, current: nil) }
            }
        }
        while await OnboardingTiming.pause(wait), stillTouring {
            switch StellarTrailTour.step(after: settling ? trace.x : x) {
            case .travel(let feature):
                guard await travel(to: feature) else { return }
                wait = StellarTrailTour.dwell
            case .restart:
                guard await restart() else { return }
                wait = StellarTrailTour.restartWait
            }
        }
    }

    /// Whether the tour may take its next step: the task is still current and no finger has taken the traveller since
    /// the wait began (SwiftUI cancels the task only at its next update).
    private var stillTouring: Bool {
        !Task.isCancelled && axis == nil && !touching && !fingerDown
    }

    /// The traveller goes to `feature`'s node: along the line, its caption going as it sets off and the node's coming
    /// as it arrives; with Reduce Motion, faded out here and in there. False when the tour was cancelled on the way (a
    /// travel under way still arrives, and its caption shows).
    private func travel(to feature: OnboardingFeature) async -> Bool {
        let target = StellarTrailTour.x(of: feature)
        if reduceMotion {
            withAnimation(.easeOut(duration: StellarTrailTour.fade)) {
                faded = true
                active = nil
            }
            guard await OnboardingTiming.pause(.seconds(StellarTrailTour.fade)), stillTouring else { return false }
            x = target
            withAnimation(.easeOut(duration: StellarTrailTour.fade)) {
                faded = false
                active = feature
            }
            return true
        }
        let seconds = StellarTrailTour.travelSeconds(from: x, to: target)
        active = nil
        settling = true
        settleID &+= 1
        let id = settleID
        withAnimation(StellarTrailTour.travel(seconds: seconds)) {
            x = target
        } completion: {
            guard settleID == id else { return }
            settling = false
            active = StellarTrailPath.shared.activeNode(atX: target, current: nil)
        }
        return await OnboardingTiming.pause(.seconds(seconds))
    }

    /// After the last stop: the caption goes and the traveller fades out, comes back on the start dot, and fades in.
    /// False when the tour was cancelled on the way.
    private func restart() async -> Bool {
        withAnimation(.easeOut(duration: StellarTrailTour.fade)) {
            faded = true
            active = nil
        }
        guard await OnboardingTiming.pause(.seconds(StellarTrailTour.fade)), stillTouring else { return false }
        settleID &+= 1
        settling = false
        x = StellarTrailPath.start.x
        reappear()
        return true
    }

    /// The traveller fades back in where it is.
    private func reappear() {
        withAnimation(.easeOut(duration: StellarTrailTour.fade)) { faded = false }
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
            // The person has taken the traveller: the tour leaves it to them for the rest of this visit.
            stopped = true
            // Taken hold of mid-settle or mid-travel: the drag starts where the traveller is drawn, not where it was
            // going; the settle is over, and its completion no longer acts.
            dragStart = settling ? trace.x : x
            catching = settling
            settling = false
            settleID &+= 1
            if faded { faded = false }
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
    /// gesture earns (an ease-out with Reduce Motion). A caption it leaves goes at once; the stop's own shows, with a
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

/// Puts the traveller on the line at `x`. While `x` animates this runs for every frame, so a settle or a tour's travel
/// goes along the line rather than straight across it between two of its points, and each drawn x is noted in `trace`.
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
