// The trail hero's path, drag and stops, and More options' groups and scrim: the line passes through the start dot
// and every node, its samples only move right, the drag is one to one between the ends and resists past them, a
// release settles on the nearest stop (or the one a fling carries it to), and a node turns active within 18 pt and
// stays so until the traveller is more than 30 pt away.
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
