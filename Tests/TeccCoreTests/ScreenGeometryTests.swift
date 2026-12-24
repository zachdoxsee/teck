import CoreGraphics
import Testing
@testable import TeccCore

struct ScreenGeometryTests {
    private let main = Display(id: 1, frame: CGRect(x: 0, y: 0, width: 1500, height: 1000))
    private let left = Display(id: 2, frame: CGRect(x: -2000, y: -200, width: 2000, height: 1200))
    private var displays: [Display] { [main, left] }

    @Test func theDisplayWithMostOfTheWindowIsShown() {
        func shown(_ x: Double) -> UInt32? {
            ScreenGeometry.display(showing: CGRect(x: x, y: 100, width: 400, height: 300), in: displays)?.id
        }
        #expect(shown(100) == 1)
        #expect(shown(-100) == 1)
        #expect(shown(-300) == 2)
    }

    @Test func withoutAWindowOnADisplayTheMainOneIsShown() {
        #expect(ScreenGeometry.display(showing: nil, in: displays) == main)
        #expect(ScreenGeometry.display(showing: CGRect(x: 9000, y: 0, width: 10, height: 10), in: displays) == main)
        #expect(ScreenGeometry.display(showing: .null, in: displays) == main)
        #expect(ScreenGeometry.display(showing: nil, in: []) == nil)
    }

    @Test func pointsAreMappedToTheDisplay() {
        #expect(ScreenGeometry.point(x: 0, y: 0, on: main) == CGPoint(x: 0, y: 0))
        #expect(ScreenGeometry.point(x: 500, y: 250, on: main) == CGPoint(x: 750, y: 250))
        #expect(ScreenGeometry.point(x: 500, y: 500, on: left) == CGPoint(x: -1000, y: 400))
        #expect(ScreenGeometry.point(x: 0, y: 0, on: left) == CGPoint(x: -2000, y: -200))
    }

    @Test func aPointIsNeverOutsideTheDisplay() {
        #expect(ScreenGeometry.point(x: 1000, y: 1000, on: main) == CGPoint(x: 1499, y: 999))
        #expect(ScreenGeometry.point(x: 1000, y: 1000, on: left) == CGPoint(x: -1, y: 999))
        #expect(ScreenGeometry.point(x: 5000, y: -5, on: main) == CGPoint(x: 1499, y: 0))
        for value in 0...1000 {
            #expect(left.frame.contains(ScreenGeometry.point(x: value, y: value, on: left)))
        }
    }

    @Test func imagesAreMadeSmallerButNeverLarger() {
        func size(_ width: Double, _ height: Double) -> CGSize {
            ScreenGeometry.imageSize(for: CGSize(width: width, height: height), longestEdge: 1280)
        }
        #expect(size(3024, 1964) == CGSize(width: 1280, height: 831))
        #expect(size(1080, 1920) == CGSize(width: 720, height: 1280))
        #expect(size(1024, 768) == CGSize(width: 1024, height: 768))
        #expect(size(100_000, 10) == CGSize(width: 1280, height: 1))
    }

    /// The controller refuses a click on a point that a window covers.
    @Test func piecesLeaveOnlyTheGapFree() {
        let frame = CGRect(x: -70, y: -50, width: 140, height: 120)
        let gap = CGRect(x: -3, y: -3, width: 6, height: 6)
        let pieces = ScreenGeometry.pieces(of: frame, around: gap)
        #expect(pieces.count == 4)
        for x in stride(from: frame.minX, to: frame.maxX, by: 1) {
            for y in stride(from: frame.minY, to: frame.maxY, by: 1) {
                let point = CGPoint(x: x, y: y)
                #expect(pieces.count { $0.contains(point) } == (gap.contains(point) ? 0 : 1))
            }
        }
    }

    @Test func onlyThePartOnADisplayIsOutlined() {
        #expect(ScreenGeometry.visiblePart(of: CGRect(x: 10, y: 10, width: 50, height: 20), in: displays)
            == CGRect(x: 10, y: 10, width: 50, height: 20))
        #expect(ScreenGeometry.visiblePart(of: CGRect(x: 1400, y: 900, width: 500, height: 5000), in: displays)
            == CGRect(x: 1400, y: 900, width: 100, height: 100))
        #expect(ScreenGeometry.visiblePart(of: CGRect(x: 9000, y: 0, width: 10, height: 10), in: displays) == nil)
        #expect(ScreenGeometry.visiblePart(of: CGRect(x: 10, y: 10, width: 0, height: 10), in: displays) == nil)
        #expect(ScreenGeometry.visiblePart(of: CGRect(x: Double.nan, y: 0, width: 10, height: 10), in: displays) == nil)
        #expect(ScreenGeometry.visiblePart(of: .infinite, in: displays) == nil)
    }

    @Test func coordinatesAreFlippedBothWays() {
        let rect = CGRect(x: -50, y: 100, width: 30, height: 40)
        let flipped = ScreenGeometry.flipped(rect, mainHeight: 1000)
        #expect(flipped == CGRect(x: -50, y: 860, width: 30, height: 40))
        #expect(ScreenGeometry.flipped(flipped, mainHeight: 1000) == rect)
    }
}

struct BarPlacementTests {
    private let area = CGRect(x: 100, y: 50, width: 1400, height: 900)
    private let size = CGSize(width: 400, height: 100)

    private func covers(_ origin: CGPoint, _ target: CGRect) -> Bool {
        CGRect(origin: origin, size: size).intersects(target)
    }

    @Test func itBeginsAtTheBottomInTheMiddle() {
        #expect(BarPlacement.origin(for: size, in: area) == CGPoint(x: 600, y: 74))
    }

    @Test func itStaysWhereItIsWhenItCoversNothing() {
        let current = CGPoint(x: 333, y: 444)
        #expect(BarPlacement.origin(for: size, in: area, current: current) == current)
        let target = CGRect(x: 1000, y: 700, width: 50, height: 20)
        #expect(BarPlacement.origin(for: size, in: area, current: current, avoiding: target) == current)
    }

    @Test func itMovesAwayFromTheTarget() {
        let current = BarPlacement.origin(for: size, in: area)
        for target in [
            CGRect(x: 700, y: 100, width: 50, height: 20), CGRect(x: 700, y: 100, width: 0, height: 0),
            CGRect(x: 100, y: 50, width: 1400, height: 200), CGRect(x: 550, y: 50, width: 500, height: 900),
        ] {
            let origin = BarPlacement.origin(for: size, in: area, current: current, avoiding: target)
            #expect(origin != current)
            #expect(!covers(origin, target))
            #expect(area.contains(CGRect(origin: origin, size: size)))
        }
    }

    @Test func aTargetRightNextToItCountsAsCovered() {
        let current = CGPoint(x: 600, y: 74)
        let target = CGRect(x: 700, y: 176, width: 10, height: 10)
        #expect(BarPlacement.origin(for: size, in: area, current: current, avoiding: target) != current)
    }

    @Test func itStaysWhenEveryPlaceIsCovered() {
        let current = CGPoint(x: 600, y: 74)
        #expect(BarPlacement.origin(for: size, in: area, current: current, avoiding: area) == current)
    }

    @Test func aTargetWithoutARealPositionIsIgnored() {
        let current = CGPoint(x: 600, y: 74)
        let target = CGRect(x: Double.nan, y: 0, width: 10, height: 10)
        #expect(BarPlacement.origin(for: size, in: area, current: current, avoiding: target) == current)
    }
}
