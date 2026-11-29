// The trail hero's path, drag and stops, and More options' groups and scrim: the line passes through the start dot
// and every node, its samples only move right, the drag is one to one between the ends and resists past them, a
// release settles on the nearest stop (or the one a fling carries it to), and a node turns active within 18 pt and
// stays so until the traveller is more than 30 pt away.
// The tour: from the start dot through Swap, Earn, Launch and Disperse and round again, twice, on from where it rests,
// each leg as long as its stretch of line, a caption for every stop in every language, where the caption fits, and
// every condition that rests it (VoiceOver and Reduce Motion included).
@testable import DyorHQ
import CoreGraphics
import XCTest

@MainActor
final class StellarTrailHeroTests: XCTestCase {
    private let trail = StellarTrailPath.shared

    // MARK: - The line

    func testTheLinePassesThroughTheStartDotAndEveryNode() {
        let points: [CGPoint] = [CGPoint(x: 12, y: 150), CGPoint(x: 82, y: 112), CGPoint(x: 156, y: 148), CGPoint(x: 230, y: 64),
                                 CGPoint(x: 302, y: 108)]
        for point in points {
            XCTAssertEqual(trail.y(atX: point.x), point.y, accuracy: 0.5, "y at x \(point.x)")
        }
        XCTAssertEqual(StellarTrailPath.start, CGPoint(x: 12, y: 150))
        XCTAssertEqual(StellarTrailPath.nodes.map { $0.feature }, [.swap, .earn, .launch, .disperse])
        XCTAssertEqual(StellarTrailPath.nodes.map { $0.point }, Array(points.dropFirst()))
        XCTAssertEqual(StellarTrailPath.stops, [12, 82, 156, 230, 302])
        // Every node sits on the line, as the traveller draws it.
        for node in StellarTrailPath.nodes {
            XCTAssertEqual(trail.point(atX: node.point.x).y, node.point.y, accuracy: 0.5, "\(node.feature)")
        }
    }

    func testTheSamplesOnlyMoveRight() {
        let samples = trail.samples
        // Five segments of 61 points, each joint taken once.
        XCTAssertEqual(samples.count, 5 * StellarTrailPath.samplesPerSegment - 4)
        XCTAssertEqual(samples.first, StellarTrailPath.start)
        XCTAssertEqual(samples.last, StellarTrailPath.end)
        XCTAssertEqual(StellarTrailPath.end, CGPoint(x: 341, y: 80))
        for index in samples.indices.dropFirst() {
            XCTAssertGreaterThan(samples[index].x, samples[index - 1].x, "sample \(index)")
        }
        XCTAssertEqual(trail.lengths.count, samples.count)
        XCTAssertEqual(trail.lengths.first, 0)
    }

    func testTheHeightIsHeldAtTheLinesEnds() {
        XCTAssertEqual(trail.y(atX: 0), 150, accuracy: 0.001)
        XCTAssertEqual(trail.y(atX: -500), 150, accuracy: 0.001)
        XCTAssertEqual(trail.y(atX: 341), 80, accuracy: 0.001)
        XCTAssertEqual(trail.y(atX: 400), 80, accuracy: 0.001)
    }

    func testProgressIncreasesAlongTheLine() {
        XCTAssertEqual(trail.progress(atX: 12), 0, accuracy: 0.0001)
        XCTAssertEqual(trail.progress(atX: 341), 1, accuracy: 0.0001)
        XCTAssertEqual(trail.progress(atX: -100), 0, accuracy: 0.0001)
        XCTAssertEqual(trail.progress(atX: 1000), 1, accuracy: 0.0001)
        var previous = trail.progress(atX: 12)
        for x in stride(from: CGFloat(12.25), through: 341, by: 0.25) {
            let progress = trail.progress(atX: x)
            XCTAssertGreaterThan(progress, previous, "x \(x)")
            previous = progress
        }
        // The nodes come up in order as the line draws to them.
        let reached = StellarTrailPath.nodes.map { trail.progress(atX: $0.point.x) }
        XCTAssertEqual(reached, reached.sorted())
        XCTAssertTrue(reached.allSatisfy { $0 > 0 && $0 < 1 })
    }

    func testTheTravellerLeavesTheEndsAlongTheLine() {
        // Between the ends it is on the line, frame by frame as a settle moves it.
        for x in stride(from: CGFloat(12), through: 341, by: 0.5) {
            XCTAssertEqual(trail.point(atX: x), CGPoint(x: x, y: trail.y(atX: x)), "x \(x)")
        }
        // Before the start the line runs level, so the traveller stays on its height.
        XCTAssertEqual(trail.point(atX: 0), CGPoint(x: 0, y: 150))
        // Past the end it goes on the way the line was heading: up and to the right.
        let past = trail.point(atX: 350)
        XCTAssertEqual(past.x, 350)
        XCTAssertLessThan(past.y, 80)
        XCTAssertEqual(past.y, 80 + (80 - 92) / (341 - 334) * (350 - 341), accuracy: 0.001)
    }

    // MARK: - Dragging

    func testADragIsOneToOneBetweenTheFirstAndLastStops() {
        for x in stride(from: CGFloat(12), through: 302, by: 0.5) {
            XCTAssertEqual(StellarTrailPath.dragged(x), x, "x \(x)")
        }
    }

    func testADragResistsPastEitherEnd() {
        var below = StellarTrailPath.dragged(12)
        var above = StellarTrailPath.dragged(302)
        for overshoot in [CGFloat(1), 5, 10, 48, 100, 1000, 100_000] {
            let low = StellarTrailPath.dragged(12 - overshoot)
            let high = StellarTrailPath.dragged(302 + overshoot)
            XCTAssertLessThan(low, below, "below by \(overshoot): further out, further down")
            XCTAssertGreaterThan(high, above, "above by \(overshoot): further out, further up")
            XCTAssertGreaterThan(low, 12 - overshoot, "below by \(overshoot): resisted")
            XCTAssertLessThan(high, 302 + overshoot, "above by \(overshoot): resisted")
            XCTAssertGreaterThan(low, 12 - StellarTrailPath.overshootDimension, "below by \(overshoot): within 48 pt")
            XCTAssertLessThan(high, 302 + StellarTrailPath.overshootDimension, "above by \(overshoot): within 48 pt")
            below = low
            above = high
        }
        XCTAssertEqual(StellarTrailPath.overshootDimension, 48)
        XCTAssertEqual(StellarTrailPath.dragged(12 - 10), 12 + Motion.rubberBand(-10, dimension: 48), accuracy: 0.0001)
    }

    func testAReleaseAtRestSettlesOnTheNearestStop() {
        let cases: [(CGFloat, CGFloat)] = [(12, 12), (-30, 12), (40, 12), (50, 82), (82, 82), (110, 82), (125, 156), (190, 156),
                                           (200, 230), (260, 230), (270, 302), (302, 302), (340, 302)]
        for (x, stop) in cases {
            XCTAssertEqual(StellarTrailPath.target(from: x, velocity: 0), stop, "from \(x) at rest")
        }
    }

    func testAFlingSettlesWhereItsMomentumCarriesIt() {
        // A fling's rest is v · 0.998 / 2 points on (`Motion.projection`): 300 pt/s from Swap carries it to about 232.
        XCTAssertEqual(StellarTrailPath.target(from: 82, velocity: 300), 230)
        XCTAssertEqual(StellarTrailPath.target(from: 82, velocity: 1000), 302)
        XCTAssertEqual(StellarTrailPath.target(from: 156, velocity: 100), 230)
        XCTAssertEqual(StellarTrailPath.target(from: 302, velocity: -1000), 12)
        XCTAssertEqual(StellarTrailPath.target(from: 230, velocity: -150), 156)
        // A small flick doesn't carry it past the nearest stop.
        XCTAssertEqual(StellarTrailPath.target(from: 90, velocity: 50), 82)
        // The same place at rest, for comparison.
        XCTAssertEqual(StellarTrailPath.target(from: 82, velocity: 0), 82)
        XCTAssertEqual(StellarTrailPath.target(from: 156, velocity: 0), 156)
    }

    // MARK: - The active node

    func testANodeTurnsActiveWithin18Points() {
        XCTAssertEqual(StellarTrailPath.activeReach, 18)
        for node in StellarTrailPath.nodes {
            for offset in [CGFloat(0), 10, 18, -10, -18] {
                XCTAssertEqual(trail.activeNode(atX: node.point.x + offset, current: nil), node.feature, "\(node.feature) at \(offset)")
            }
            for offset in [CGFloat(18.5), 25, 30, -18.5, -25, -30] {
                XCTAssertNil(trail.activeNode(atX: node.point.x + offset, current: nil), "\(node.feature) at \(offset), none active")
            }
        }
        XCTAssertNil(trail.activeNode(atX: 12, current: nil), "the start dot is no node")
    }

    func testAnActiveNodeStaysUntilMoreThan30PointsAway() {
        XCTAssertEqual(StellarTrailPath.keepReach, 30)
        for node in StellarTrailPath.nodes {
            for offset in [CGFloat(18.5), 25, 30, -18.5, -25, -30] {
                XCTAssertEqual(trail.activeNode(atX: node.point.x + offset, current: node.feature), node.feature, "\(node.feature) kept at \(offset)")
            }
            for offset in [CGFloat(30.5), 40, -30.5, -40] {
                XCTAssertNil(trail.activeNode(atX: node.point.x + offset, current: node.feature), "\(node.feature) let go at \(offset)")
            }
        }
    }

    func testTheNodeTheTravellerReachesTakesOver() {
        // Swap was active; at Earn, Earn is.
        XCTAssertEqual(trail.activeNode(atX: 156, current: .swap), .earn)
        // Kept only while near the active node itself: 34 pt past Swap (and 40 short of Earn), none is active.
        XCTAssertNil(trail.activeNode(atX: 116, current: .swap))
        // A drag past the last stop keeps Disperse while it resists.
        XCTAssertEqual(trail.activeNode(atX: StellarTrailPath.dragged(302 + 100), current: .disperse), .disperse)
    }

    // MARK: - More options

    func testMoreOptionsShowsItsGroupsInOrderAndHidesAnEmptyOne() {
        typealias Entry = StellarMoreOptionsSection.Entry
        XCTAssertEqual(StellarMoreOptionsSection.entries(for: StellarMoreOption.allCases),
                       [Entry(section: .have, rows: [.importWallet, .existingPasskey, .email]), Entry(section: .watch, rows: [.watch])])
        // The rows keep the sheet's order whatever order they are offered in.
        XCTAssertEqual(StellarMoreOptionsSection.entries(for: [.watch, .email, .importWallet]),
                       [Entry(section: .have, rows: [.importWallet, .email]), Entry(section: .watch, rows: [.watch])])
        XCTAssertEqual(StellarMoreOptionsSection.entries(for: [.importWallet, .watch]),
                       [Entry(section: .have, rows: [.importWallet]), Entry(section: .watch, rows: [.watch])])
        // A group with no row isn't shown, label included.
        XCTAssertEqual(StellarMoreOptionsSection.entries(for: [.watch]), [Entry(section: .watch, rows: [.watch])])
        XCTAssertEqual(StellarMoreOptionsSection.entries(for: [.existingPasskey]), [Entry(section: .have, rows: [.existingPasskey])])
        XCTAssertEqual(StellarMoreOptionsSection.entries(for: []), [])
    }

    func testTheScrimFadesAsTheSheetGoesDown() {
        XCTAssertEqual(StellarMoreOptionsScrim.level(pull: 0, height: 440), 1)
        XCTAssertEqual(StellarMoreOptionsScrim.level(pull: -60, height: 440), 1, "pulled up: no stronger than at rest")
        XCTAssertEqual(StellarMoreOptionsScrim.level(pull: 220, height: 440), 0.5, accuracy: 0.0001)
        XCTAssertEqual(StellarMoreOptionsScrim.level(pull: 440, height: 440), 0)
        XCTAssertEqual(StellarMoreOptionsScrim.level(pull: 484, height: 440), 0, "closed past its height: gone")
        XCTAssertEqual(StellarMoreOptionsScrim.level(pull: 100, height: 0), 1, "not laid out yet: full")
    }

    func testTheSheetDismissesAt40PercentOrAFlick() {
        // The sheet's release follows Motion's rules with its own height as the travel.
        XCTAssertFalse(Motion.dismisses(distance: 175, velocity: 0, travel: 440))
        XCTAssertTrue(Motion.dismisses(distance: 176, velocity: 0, travel: 440))
        XCTAssertTrue(Motion.dismisses(distance: 20, velocity: 600, travel: 440))
        XCTAssertFalse(Motion.dismisses(distance: 300, velocity: -600, travel: 440), "never while thrown back up")
    }

    // MARK: - The tour

    /// From the start dot the tour stops at Swap, Earn, Launch and Disperse in that order, each stop's caption showing
    /// as the traveller arrives, then starts again.
    func testTheTourGoesFromTheStartThroughEveryStopThenStartsAgain() {
        var x = StellarTrailPath.start.x
        var visited: [OnboardingFeature] = []
        for _ in OnboardingFeature.allCases {
            guard case .travel(let feature) = StellarTrailTour.step(after: x) else {
                return XCTFail("the tour started again after \(visited)")
            }
            visited.append(feature)
            x = StellarTrailTour.x(of: feature)
            XCTAssertEqual(trail.activeNode(atX: x, current: nil), feature, "\(feature)'s ring and caption show on arrival")
        }
        XCTAssertEqual(visited, [.swap, .earn, .launch, .disperse])
        XCTAssertEqual(StellarTrailTour.step(after: x), .restart)
    }

    /// Where the tour goes on from after a pause: the next stop on the traveller's right, never back.
    func testTheTourGoesOnFromWhereTheTravellerRests() {
        XCTAssertEqual(StellarTrailTour.step(after: StellarTrailTour.x(of: .earn)), .travel(to: .launch))
        XCTAssertEqual(StellarTrailTour.step(after: StellarTrailTour.x(of: .launch)), .travel(to: .disperse))
        XCTAssertEqual(StellarTrailTour.step(after: 120), .travel(to: .earn), "between Swap and Earn")
        XCTAssertEqual(StellarTrailTour.step(after: StellarTrailPath.start.x - 20), .travel(to: .swap), "before the dot")
        XCTAssertEqual(StellarTrailTour.step(after: StellarTrailTour.x(of: .disperse) + 20), .restart, "past Disperse")
    }

    /// A leg takes longer the more line it covers, the same either way, within the tour's bounds; the climb to Launch is
    /// the longest leg. A stop holds its caption for 4 s, and the tour goes round twice.
    func testATravelTakesLongerOnALongerStretchOfLine() {
        let legs = zip(StellarTrailPath.stops, StellarTrailPath.stops.dropFirst()).map {
            StellarTrailTour.travelSeconds(from: $0, to: $1)
        }
        XCTAssertEqual(legs.count, 4)
        for seconds in legs {
            XCTAssertTrue(StellarTrailTour.travelRange.contains(seconds), "\(seconds) s")
        }
        XCTAssertEqual(legs.max(), legs[2], "Earn to Launch climbs the most line")
        XCTAssertGreaterThan(legs[2], legs[0] + 0.2)
        XCTAssertEqual(StellarTrailTour.travelSeconds(from: 156, to: 82), legs[1], accuracy: 1e-9, "back as long as forth")
        let wholeLine = StellarTrailTour.travelSeconds(from: StellarTrailPath.start.x, to: StellarTrailTour.x(of: .disperse))
        XCTAssertEqual(wholeLine, StellarTrailTour.travelRange.upperBound, "held to the longest")
        XCTAssertEqual(StellarTrailTour.dwell, .milliseconds(2500), "about 2.5 s at each stop")
    }

    /// The tour goes round for as long as Landing shows it: no count of passes, nothing that ends it but the conditions
    /// it rests on, and from the last stop it always starts again from the dot.
    func testTheTourLoopsForAsLongAsLandingShowsIt() throws {
        let hero = try Self.squeezed(Self.source("DyorHQ/Lite/Onboarding/Landing/StellarTrailHero.swift"))
        for cap in ["static let passes", "var passes", "passes >=", "passes <"] {
            XCTAssertFalse(hero.contains(cap), "no cap on the rounds: \(cap)")
        }
        XCTAssertFalse(hero.contains("finished:"), "nothing finishes it")
        XCTAssertTrue(hero.contains("case .restart: guard await restart() else { return } wait = StellarTrailTour.restartWait }"))
        XCTAssertEqual(StellarTrailTour.step(after: StellarTrailTour.x(of: .disperse)), .restart, "past the last stop: round again")
        XCTAssertEqual(StellarTrailTour.step(after: StellarTrailPath.start.x), .travel(to: .swap))
    }

    /// Each stop's caption says what the feature does, in every language the app ships, as the app's bundle has it.
    func testEveryStopHasACaptionInEveryLanguage() throws {
        let keys = OnboardingFeature.allCases.map { $0.tourLine.key }
        XCTAssertEqual(keys, ["Swap assets easily, with prices compared across Stellar venues.",
                              "Earn yield on the assets you deposit. Rates change.",
                              "Launch your own coin on Stellar.",
                              "Send to many addresses in one go."])
        let data = try XCTUnwrap(try Self.source("Internal/Resources/StellarOnboarding.xcstrings").data(using: .utf8))
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        for key in keys {
            let entry = try XCTUnwrap(strings[key] as? [String: Any], "\(key) is in the catalog")
            XCTAssertFalse((entry["comment"] as? String ?? "").isEmpty, "\(key) has a comment for translators")
            XCTAssertFalse(key.contains("%"), "\(key): no placeholder")
            let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any], key)
            for language in ["es", "fr", "ko", "zh-Hans"] {
                let unit = try XCTUnwrap((localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any], "\(key), \(language)")
                let value = try XCTUnwrap(unit["value"] as? String, "\(key), \(language)")
                XCTAssertEqual(unit["state"] as? String, "translated", "\(key), \(language)")
                XCTAssertNotEqual(value, key, "\(key), \(language): translated, not copied")
                XCTAssertFalse(value.contains("%"), "\(key), \(language): no placeholder")
                let lproj = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"), "\(language).lproj in the app")
                let bundle = try XCTUnwrap(Bundle(path: lproj))
                XCTAssertEqual(bundle.localizedString(forKey: key, value: "missing", table: "StellarOnboarding"), value,
                               "\(key), \(language), as the app shows it")
            }
        }
    }

    /// The tour plays only when everything allows it: Landing shows the hero with nothing over it or under way, the hero
    /// has assembled and its line is drawn, the app is active, no finger is on it, VoiceOver isn't running, iOS plays
    /// animations on its own, and no drag has taken the traveller.
    func testTheTourRestsWhenAnythingElseIsGoingOn() throws {
        for mask in 0..<256 {
            let bit = { (index: Int) in mask & (1 << index) != 0 }
            let expected = bit(0) && bit(1) && bit(2) && bit(3) && !bit(4) && !bit(5) && bit(6) && !bit(7)
            XCTAssertEqual(StellarTrailTour.runs(tours: bit(0), assembled: bit(1), drawn: bit(2), appActive: bit(3), touched: bit(4),
                                                 voiceOver: bit(5), autoPlays: bit(6), stopped: bit(7)),
                           expected, "conditions \(String(mask, radix: 2))")
        }
        let landing = try Self.squeezed(Self.source("DyorHQ/Lite/Onboarding/Landing/StellarLandingView.swift"))
        XCTAssertTrue(landing.contains("tours: path.isEmpty && !sheetOpen && !popover && !passkeyChoice && busy == nil, squeezed: issue != nil || (slow && busy != nil))"),
                      "Landing's hero call: a pushed form, More options, the testnet note, the passkey choice, a sign-in")
        let hero = try Self.squeezed(Self.source("DyorHQ/Lite/Onboarding/Landing/StellarTrailHero.swift"))
        for wiring in ["drawn: fit(size).line > 0, appActive: scenePhase == .active,",
                       "touched: touching || fingerDown || axis != nil, voiceOver: voiceOver, autoPlays: autoPlays, stopped: stopped)",
                       "@Environment(\\.accessibilityPlayAnimatedImages) private var autoPlays",
                       ".task(id: TourKey(runs: tourRuns, reduceMotion: reduceMotion))",
                       "axis = .horizontal // The person has taken the traveller: the tour leaves it to them for the rest of this visit. stopped = true",
                       "while await OnboardingTiming.pause(wait), stillTouring {",
                       "!Task.isCancelled && axis == nil && !touching && !fingerDown }"] {
            XCTAssertTrue(hero.contains(wiring), wiring)
        }
    }

    /// A finger held still on the hero stops the tour, not only a drag: the drag starts only after 10 pt, so the hero
    /// also watches every finger on it (`onboardingTouches`, which takes no touch from the drag or the scroll) and feeds
    /// it to the tour's conditions and to the step guard, and lets it go if a sign-in disables the hero mid-touch.
    func testTheTourRestsUnderAStillFinger() throws {
        XCTAssertFalse(StellarTrailTour.runs(tours: true, assembled: true, drawn: true, appActive: true, touched: true,
                                             voiceOver: false, autoPlays: true, stopped: false))
        XCTAssertTrue(StellarTrailTour.runs(tours: true, assembled: true, drawn: true, appActive: true, touched: false,
                                            voiceOver: false, autoPlays: true, stopped: false))
        let hero = try Self.squeezed(Self.source("DyorHQ/Lite/Onboarding/Landing/StellarTrailHero.swift"))
        XCTAssertTrue(hero.contains("@State private var fingerDown = false"))
        XCTAssertTrue(hero.contains(".frame(width: geo.size.width, height: geo.size.height) .contentShape(Rectangle()) .onboardingTouches($fingerDown) }"),
                      "every finger on the whole hero, line and caption")
        XCTAssertTrue(hero.contains("touched: touching || fingerDown || axis != nil"))
        XCTAssertTrue(hero.contains("!Task.isCancelled && axis == nil && !touching && !fingerDown }"), "the step guard too, so a step under way stops")
        XCTAssertTrue(hero.contains(".onChange(of: isEnabled) { _, enabled in if !enabled { fingerDown = false } }"))
        XCTAssertTrue(hero.contains("DragGesture(minimumDistance: Metrics.dragThreshold)"), "the drag still starts after its threshold")
        let motion = try Self.squeezed(Self.source("DyorHQ/Lite/Onboarding/Design/OnboardingMotion.swift"))
        for observer in ["recognizer.minimumPressDuration = 0", "recognizer.allowableMovement = .greatestFiniteMagnitude",
                         "recognizer.cancelsTouchesInView = false"] {
            XCTAssertTrue(motion.contains(observer), "the observer sees a finger at once, still or moving, and takes nothing: \(observer)")
        }
    }

    /// With VoiceOver running the tour never moves, VoiceOver reads the four stops and their captions in order as four
    /// lines, and the hero announces nothing, on any loop.
    func testWithVoiceOverTheStopsAreReadInOrderAndNothingMoves() throws {
        for mask in 0..<128 {
            let bit = { (index: Int) in mask & (1 << index) != 0 }
            XCTAssertFalse(StellarTrailTour.runs(tours: bit(0), assembled: bit(1), drawn: bit(2), appActive: bit(3), touched: bit(4),
                                                 voiceOver: true, autoPlays: bit(5), stopped: bit(6)))
        }
        XCTAssertEqual(StellarTrailTour.spokenStops, [
            "Swap. Swap assets easily, with prices compared across Stellar venues.",
            "Earn. Earn yield on the assets you deposit. Rates change.",
            "Launch. Launch your own coin on Stellar.",
            "Disperse. Send to many addresses in one go.",
        ])
        let hero = try Self.source("DyorHQ/Lite/Onboarding/Landing/StellarTrailHero.swift")
        XCTAssertTrue(hero.contains("ForEach(StellarTrailTour.spokenStops, id: \\.self) { Text(verbatim: $0) }"), "four lines, in order")
        XCTAssertFalse(hero.contains(".accessibilityHidden(true)"), "the hero isn't hidden from VoiceOver")
        for announcing in ["AccessibilityNotification", "UIAccessibility.post", "accessibilityAnnouncement", ".announce("] {
            XCTAssertFalse(hero.contains(announcing), "the hero never announces: \(announcing)")
        }
        // At the accessibility text sizes there is no hero: Landing lists the four stops, each one element.
        let landing = try Self.source("DyorHQ/Lite/Onboarding/Landing/StellarLandingView.swift")
        let column = try XCTUnwrap(landing.range(of: "private var accessibleColumn: some View {"))
        XCTAssertTrue(String(landing[column.upperBound...].prefix(900)).contains("StellarTrailStopList()"), "the list at AX sizes")
        XCTAssertTrue(Self.squeezed(hero).contains("StellarTrailStopText(feature: feature) .accessibilityElement(children: .combine)"))
    }

    /// With Reduce Motion the traveller doesn't travel: it fades out at one stop and in at the next, the caption with it.
    func testWithReduceMotionTheTravellerFadesInsteadOfTravelling() throws {
        let hero = try Self.source("DyorHQ/Lite/Onboarding/Landing/StellarTrailHero.swift")
        let travel = try XCTUnwrap(hero.range(of: "private func travel(to feature: OnboardingFeature) async -> Bool {"))
        let body = String(hero[travel.upperBound...].prefix(900))
        let reduced = try XCTUnwrap(body.range(of: "if reduceMotion {"), "a Reduce Motion branch")
        let branch = String(body[reduced.upperBound...].prefix(500))
        XCTAssertTrue(branch.contains("faded = true"), branch)
        XCTAssertTrue(branch.contains("x = target"), branch)
        XCTAssertTrue(branch.contains("faded = false"), branch)
        XCTAssertFalse(branch.contains("StellarTrailTour.travel(seconds:"), "no travel along the line")
        XCTAssertLessThan(try XCTUnwrap(branch.range(of: "faded = true")).lowerBound, try XCTUnwrap(branch.range(of: "x = target")).lowerBound,
                          "out of sight before it moves")
    }

    /// The caption goes under the line only while the line keeps two thirds of its full height; otherwise the line
    /// takes the whole hero and the stop's name shows in its chip. While an error card or the waiting line squeezes the
    /// hero, the line never grows.
    func testTheCaptionShowsOnlyWhereTheLineKeepsItsSize() {
        let caption: CGFloat = 42
        // An iPhone 17 Pro with no door: room to spare.
        XCTAssertEqual(StellarTrailTour.fit(height: 380, width: 353, caption: caption), .init(line: 180, showsCaption: true))
        // 241 pt: the line at full size and the caption.
        XCTAssertEqual(StellarTrailTour.fit(height: 241, width: 353, caption: caption), .init(line: 180, showsCaption: true))
        // An iPhone SE (335 pt wide inside the gutters) with three doors: 129 pt. The chip names the stop instead.
        XCTAssertEqual(StellarTrailTour.fit(height: 129, width: 335, caption: caption), .init(line: 129, showsCaption: false))
        // Just under two thirds of the full line with the caption: the caption gives way.
        XCTAssertEqual(StellarTrailTour.fit(height: 120 + 12 + caption - 1, width: 353, caption: caption).showsCaption, false)
        XCTAssertEqual(StellarTrailTour.fit(height: 120 + 12 + caption, width: 353, caption: caption).showsCaption, true)
        // Not measured yet, or less than the hero's minimum: no caption; no line under 96 pt.
        XCTAssertEqual(StellarTrailTour.fit(height: 300, width: 353, caption: 0), .init(line: 300, showsCaption: false))
        XCTAssertEqual(StellarTrailTour.fit(height: 95, width: 353, caption: caption), .init(line: 0, showsCaption: false))
        // Squeezed from 241 to 149: the caption gives way, but the line stays no taller than it was (180).
        let atRest = StellarTrailTour.fit(height: 241, width: 353, caption: caption).line
        let squeezed = StellarTrailTour.squeezed(StellarTrailTour.fit(height: 149, width: 353, caption: caption), lineAtRest: atRest)
        XCTAssertEqual(squeezed, .init(line: 149, showsCaption: false))
        // Squeezed from 200 (line 146 with the caption) to 160: the line would take all 160 without the caption; it keeps 146.
        let rest200 = StellarTrailTour.fit(height: 200, width: 353, caption: caption).line
        XCTAssertEqual(rest200, 146)
        XCTAssertEqual(StellarTrailTour.squeezed(StellarTrailTour.fit(height: 160, width: 353, caption: caption), lineAtRest: rest200),
                       .init(line: 146, showsCaption: false))
        for height in stride(from: CGFloat(96), through: 400, by: 1) {
            let rest = StellarTrailTour.fit(height: height, width: 353, caption: caption).line
            for less in stride(from: CGFloat(0), through: height, by: 7) {
                XCTAssertLessThanOrEqual(StellarTrailTour.squeezed(StellarTrailTour.fit(height: height - less, width: 353, caption: caption),
                                                                   lineAtRest: rest).line, rest, "\(height) squeezed by \(less)")
            }
        }
    }

    // MARK: - Support

    /// A source file of this checkout, by its path under ios.
    private static func source(_ path: String) throws -> String {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarTrailHeroTests.swift → Tests → Internal → ios
        return try String(contentsOf: ios.appending(path: path), encoding: .utf8)
    }

    /// `text` with every run of spaces and line breaks as one space.
    private static func squeezed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: - This file

    /// The header says what the file covers in words, never by the name of the internal work that built it: no capital
    /// letter followed by a number, the shape those names take.
    func testTheHeaderSaysWhatItCoversInWords() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath), encoding: .utf8)
        let header = source.split(separator: "\n", omittingEmptySubsequences: false)
            .prefix { $0.hasPrefix("//") }
            .joined(separator: "\n")
        XCTAssertTrue(header.contains("The trail hero's path, drag and stops"))
        XCTAssertNil(header.range(of: #"\b[A-Z][0-9]+\b"#, options: .regularExpression), header)
    }
}
