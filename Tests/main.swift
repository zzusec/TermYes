import Foundation
import CoreGraphics

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func overlaps(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
    let intersection = lhs.intersection(rhs)
    return !intersection.isNull && intersection.width > 0.5 && intersection.height > 0.5
}

let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)

for count in [-1, 0, 1, 2, 3, 4, 5] {
    for emptyBounds in [CGRect.zero, CGRect(x: 0, y: 0, width: 1200, height: 0), CGRect(x: 0, y: 0, width: 0, height: 800)] {
        expect(GridLayout.clockwiseFrames(count: count, within: emptyBounds).isEmpty, "Invalid screen bounds must not crash clockwise layout for \(count) windows")
    }
}

let one = GridLayout.frames(count: 1, within: bounds, gap: 10)
expect(one.count == 1, "one window should produce one frame")
expect(one[0].width > 1100 && one[0].height > 700, "one window should fill the usable screen")

let three = GridLayout.frames(count: 3, within: bounds, gap: 10)
expect(three.count == 3, "three windows should produce three frames")
expect(three[0].minX == three[1].minX, "three-window layout should stack two windows on the left")
expect(three[2].minX > three[1].maxX, "three-window layout should place one window on the right")
expect(three[2].height > three[0].height, "the right window should span the full column height")

let four = GridLayout.frames(count: 4, within: bounds, gap: 10)
expect(four.count == 4, "four windows should produce four frames")
expect(Set(four.map { Int($0.width) }).count == 1, "four-window layout should use equal widths")
expect(Set(four.map { Int($0.height) }).count == 1, "four-window layout should use equal heights")

for index in four.indices {
    expect(bounds.contains(four[index]), "frame \(index) must remain inside bounds")
    for other in four.indices where other > index {
        expect(!overlaps(four[index], four[other]), "frames \(index) and \(other) must not overlap")
    }
}

let five = GridLayout.frames(count: 5, within: bounds, gap: 10)
expect(five.count == 5, "five windows should produce five frames")
expect(five[0].minX == five[1].minX && five[1].minX == five[2].minX, "five-window layout should stack three windows on the left")
expect(five[3].minX == five[4].minX && five[3].minX > five[2].maxX, "five-window layout should stack two windows on the right")
expect(five[3].height > five[0].height, "right-column windows should divide the full height into fewer rows")

for layout in [three, five] {
    for index in layout.indices {
        expect(bounds.contains(layout[index]), "odd layout frame \(index) must remain inside bounds")
        for other in layout.indices where other > index {
            expect(!overlaps(layout[index], layout[other]), "odd layout frames \(index) and \(other) must not overlap")
        }
    }
}

let six = GridLayout.frames(count: 6, within: bounds, gap: 10)
expect(six.count == 6, "six windows should produce six frames")
let sixWidths = six.map { Int($0.width) }
let sixHeights = six.map { Int($0.height) }
expect((sixWidths.max() ?? 0) - (sixWidths.min() ?? 0) <= 1, "six-window column widths should differ by at most one pixel")
expect((sixHeights.max() ?? 0) - (sixHeights.min() ?? 0) <= 1, "six-window row heights should differ by at most one pixel")

let macBookVisibleFrame = CGRect(x: 0, y: 80, width: 1470, height: 843)
let sixZeroGap = GridLayout.frames(count: 6, within: macBookVisibleFrame, gap: 0)
expect(sixZeroGap.count == 6, "zero-gap six-window layout should produce six frames")
for index in sixZeroGap.indices {
    expect(macBookVisibleFrame.contains(sixZeroGap[index]), "zero-gap frame \(index) must remain inside the visible screen")
    for other in sixZeroGap.indices where other > index {
        expect(!overlaps(sixZeroGap[index], sixZeroGap[other]), "zero-gap frames \(index) and \(other) must not overlap")
    }
}
expect(sixZeroGap[0].maxX == sixZeroGap[1].minX, "top-row windows should touch exactly")
expect(sixZeroGap[0].minY == sixZeroGap[3].maxY, "top and bottom rows should touch exactly")

let fourClockwise = GridLayout.clockwiseFrames(count: 4, within: bounds, gap: 0)
expect(fourClockwise[0].minX < fourClockwise[1].minX && fourClockwise[0].minY == fourClockwise[1].minY, "clockwise order should begin across the top row")
expect(fourClockwise[2].minX > fourClockwise[3].minX && fourClockwise[2].minY == fourClockwise[3].minY, "clockwise order should return across the bottom row")
expect(fourClockwise[0].minY > fourClockwise[2].minY, "top row should precede bottom row")

let originalWindowOrder = [11, 12, 13, 14]
let advancedWindowOrder = GridLayout.advancedClockwise(originalWindowOrder)
expect(advancedWindowOrder == [14, 11, 12, 13], "advancing should move every window one clockwise position")
expect(GridLayout.advancedClockwise(advancedWindowOrder) == [13, 14, 11, 12], "repeated advances should continue clockwise")
expect(GridLayout.advancedClockwise([11]) == [11] && GridLayout.advancedClockwise([Int]()).isEmpty, "zero or one window should not change order")

let fiveZeroGap = GridLayout.frames(count: 5, within: bounds, gap: 0)
let fiveClockwise = GridLayout.clockwiseFrames(count: 5, within: bounds, gap: 0)
expect(fiveZeroGap[0].minY == fiveZeroGap[1].maxY, "left-column windows should touch exactly with no gap")
expect(fiveZeroGap[3].minY == fiveZeroGap[4].maxY, "right-column windows should touch exactly with no gap")
expect(fiveZeroGap[0].maxX == fiveZeroGap[3].minX, "left and right columns should touch exactly with no gap")
expect(fiveClockwise[0] == fiveZeroGap[0], "clockwise order should begin at the top-left window")
expect(fiveClockwise[1] == fiveZeroGap[3], "clockwise order should continue to the top-right window")
expect(fiveClockwise[2] == fiveZeroGap[4], "clockwise order should move down the right column")
expect(fiveClockwise[3] == fiveZeroGap[2], "clockwise order should return across the bottom")
expect(fiveClockwise[4] == fiveZeroGap[1], "clockwise order should finish up the left column")

let sixClockwise = GridLayout.clockwiseFrames(count: 6, within: macBookVisibleFrame, gap: 0)
expect(sixClockwise[0].minX < sixClockwise[1].minX && sixClockwise[1].minX < sixClockwise[2].minX, "six-window order should move left to right across the top")
expect(sixClockwise[3].minX > sixClockwise[4].minX && sixClockwise[4].minX > sixClockwise[5].minX, "six-window order should move right to left across the bottom")

let afterClose = GridLayout.frames(count: 3, within: bounds, gap: 10)
expect(afterClose.count == 3, "closing a window should yield a complete three-window layout")
expect(afterClose[2].height > afterClose[0].height, "remaining right window should span the full height after close")

// Character-cell snap packing eliminates inter-column and inter-row remainder seams.
let topLeftScreen = CGRect(x: 0, y: 33, width: 1470, height: 837)
let threeSlots = [
    CGRect(x: 0, y: 33, width: 735, height: 418),
    CGRect(x: 735, y: 33, width: 735, height: 837),
    CGRect(x: 0, y: 451, width: 735, height: 419)
]
let threeSnapped = [
    CGRect(x: 0, y: 33, width: 731, height: 407),
    CGRect(x: 735, y: 33, width: 731, height: 823),
    CGRect(x: 0, y: 451, width: 731, height: 407)
]
let threePacked = GridLayout.packTopLeftSnappedFrames(snapped: threeSnapped, slots: threeSlots, within: topLeftScreen)
expect(threePacked[0].maxX == threePacked[1].minX, "Packed 3-window columns must touch with zero horizontal gap")
expect(threePacked[2].maxX == threePacked[1].minX, "Bottom-left window must share the exact vertical seam")
expect(threePacked[0].maxY == threePacked[2].minY, "Packed left-column windows must touch with zero vertical gap")
expect(threePacked.indices.allSatisfy { threePacked[$0].size == threeSnapped[$0].size }, "Packing must preserve Terminal character-snapped sizes")

let fourSlots = [
    CGRect(x: 0, y: 30, width: 720, height: 395),
    CGRect(x: 720, y: 30, width: 720, height: 395),
    CGRect(x: 720, y: 425, width: 720, height: 394),
    CGRect(x: 0, y: 425, width: 720, height: 394)
]
let fourSnapped = [
    CGRect(x: 0, y: 30, width: 716, height: 379),
    CGRect(x: 720, y: 30, width: 716, height: 379),
    CGRect(x: 720, y: 425, width: 716, height: 379),
    CGRect(x: 0, y: 425, width: 716, height: 379)
]
let fourPacked = GridLayout.packTopLeftSnappedFrames(snapped: fourSnapped, slots: fourSlots, within: CGRect(x: 0, y: 30, width: 1440, height: 789))
expect(fourPacked[0].maxX == fourPacked[1].minX && fourPacked[3].maxX == fourPacked[2].minX, "Packed 2x2 columns must touch seamlessly")
expect(fourPacked[0].maxY == fourPacked[3].minY && fourPacked[1].maxY == fourPacked[2].minY, "Packed 2x2 rows must touch seamlessly")

// Upward-snapped or oversized Terminal windows must stay inside screenBounds so bottom rows never protrude behind the Dock.
let dockBoundedScreen = CGRect(x: 0, y: 33, width: 1470, height: 841)
let overflowFourSlots = [
    CGRect(x: 0, y: 33, width: 735, height: 420),
    CGRect(x: 735, y: 33, width: 735, height: 420),
    CGRect(x: 735, y: 453, width: 735, height: 421),
    CGRect(x: 0, y: 453, width: 735, height: 421)
]
let overflowFourSnapped = [
    CGRect(x: 0, y: 33, width: 735, height: 422),
    CGRect(x: 735, y: 33, width: 735, height: 422),
    CGRect(x: 735, y: 451, width: 735, height: 423),
    CGRect(x: 0, y: 451, width: 735, height: 423)
]
let overflowFourPacked = GridLayout.packTopLeftSnappedFrames(
    snapped: overflowFourSnapped,
    slots: overflowFourSlots,
    within: dockBoundedScreen
)
expect(overflowFourPacked.allSatisfy { $0.minY >= dockBoundedScreen.minY && $0.maxY <= dockBoundedScreen.maxY },
       "Packed 2x2 frames must never protrude past screenBounds.maxY into the Dock")
expect(overflowFourPacked[2].minY == 451 && overflowFourPacked[3].minY == 451,
       "Overflowing bottom-row windows must clamp flush with Dock top (maxY=874, y=451) instead of pushing to 455..878")

let overflowThreeSlots = [
    CGRect(x: 0, y: 33, width: 735, height: 420),
    CGRect(x: 735, y: 33, width: 735, height: 841),
    CGRect(x: 0, y: 453, width: 735, height: 421)
]
let overflowThreeSnapped = [
    CGRect(x: 0, y: 33, width: 738, height: 422),
    CGRect(x: 732, y: 33, width: 738, height: 841),
    CGRect(x: 0, y: 451, width: 738, height: 423)
]
let overflowThreePacked = GridLayout.packTopLeftSnappedFrames(
    snapped: overflowThreeSnapped,
    slots: overflowThreeSlots,
    within: dockBoundedScreen
)
expect(overflowThreePacked.allSatisfy {
    $0.minX >= dockBoundedScreen.minX && $0.maxX <= dockBoundedScreen.maxX
        && $0.minY >= dockBoundedScreen.minY && $0.maxY <= dockBoundedScreen.maxY
}, "Odd 2-column packed frames must clamp both horizontally and vertically inside screenBounds")

print("GridLayout tests passed (1, 3, 4, 5, and 6 window cases plus clockwise advancement, character-cell snap packing, and Dock-bound clamping).")
