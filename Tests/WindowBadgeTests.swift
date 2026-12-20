import AppKit
import CoreGraphics
import Foundation

@main
struct WindowBadgeTests {
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    static func main() {
        var tracker = WindowBadgeTracker()

        // 1. Initial numbering follows stable window order: ①, ②, ③.
        tracker.synchronize(liveWindowIDs: [101, 102, 103])
        expect(tracker.number(for: 101) == 1, "First window must receive badge 1")
        expect(tracker.number(for: 102) == 2, "Second window must receive badge 2")
        expect(tracker.number(for: 103) == 3, "Third window must receive badge 3")
        expect(WindowBadgeTracker.circledLabel(for: 1) == "①", "1 must format as ①")
        expect(WindowBadgeTracker.circledLabel(for: 2) == "②", "2 must format as ②")
        expect(WindowBadgeTracker.circledLabel(for: 20) == "⑳", "20 must format as ⑳")
        expect(WindowBadgeTracker.circledLabel(for: 21) == "㉑", "21 must format as ㉑")

        // 2. Rotating window positions clockwise must keep each window's badge unchanged.
        tracker.synchronize(liveWindowIDs: [103, 101, 102])
        expect(tracker.number(for: 101) == 1, "Rotated window 101 must keep badge ①")
        expect(tracker.number(for: 102) == 2, "Rotated window 102 must keep badge ②")
        expect(tracker.number(for: 103) == 3, "Rotated window 103 must keep badge ③")

        // 3. Closing middle window 102 leaves 101 as ① and 103 as ③; opening 104 reuses lowest free ②.
        tracker.synchronize(liveWindowIDs: [103, 101])
        expect(tracker.number(for: 101) == 1 && tracker.number(for: 103) == 3 && tracker.number(for: 102) == nil,
               "Closing a window must not renumber surviving windows")
        tracker.synchronize(liveWindowIDs: [103, 101, 104])
        expect(tracker.number(for: 104) == 2 && tracker.number(for: 101) == 1 && tracker.number(for: 103) == 3,
               "A newly opened window must claim the smallest available badge without changing existing badges")

        // 4. Dedicated temporary continue windows are excluded from user window badges.
        tracker.synchronize(liveWindowIDs: [103, 101, 104, 999], excludedWindowIDs: [999])
        expect(tracker.number(for: 999) == nil, "Temporary continue windows must not receive user badges")

        // 5. Placement follows window bounds as slots swap, highlights the active window in green,
        // and hides when an upper window obscures the badge corner.
        let leftTopSlot = CGRect(x: 0, y: 30, width: 720, height: 390)
        let rightFullSlot = CGRect(x: 720, y: 30, width: 720, height: 780)
        let leftBottomSlot = CGRect(x: 0, y: 420, width: 720, height: 390)

        let beforeRotate = tracker.visiblePlacements(
            targetWindowIDs: [101, 104, 103],
            boundsByID: [101: leftTopSlot, 104: rightFullSlot, 103: leftBottomSlot],
            activeWindowID: 101
        )
        expect(beforeRotate.map(\.label) == ["①", "②", "③"], "All three unobscured windows must show ①, ②, ③")
        expect(beforeRotate.map(\.isActive) == [true, false, false],
               "Only the active focused window (101 / ①) must highlight green")
        expect(beforeRotate[0].topLeftFrame == CGRect(x: 692, y: 34, width: 20, height: 20),
               "Top-left window badge must anchor inside top-right of its titlebar")

        let afterRotate = tracker.visiblePlacements(
            targetWindowIDs: [103, 101, 104],
            boundsByID: [103: leftTopSlot, 101: rightFullSlot, 104: leftBottomSlot],
            activeWindowID: 101
        )
        expect(afterRotate.map(\.windowID) == [103, 101, 104] && afterRotate.map(\.label) == ["③", "①", "②"],
               "After clockwise rotation, ③ moves to top-left, ① moves to right, and ② moves to bottom-left")
        expect(afterRotate.map(\.isActive) == [false, true, false],
               "Active highlight must stay with active window ① after clockwise rotation")
        expect(afterRotate[0].topLeftFrame == CGRect(x: 692, y: 34, width: 20, height: 20),
               "③ must now appear at the top-left slot's titlebar corner")
        expect(afterRotate[1].topLeftFrame == CGRect(x: 1412, y: 34, width: 20, height: 20),
               "① must now appear at the right slot's titlebar corner")

        // Switching focus to window 103 moves the green active state to ③; deactivating Terminal clears all green states.
        let switchedFocus = tracker.visiblePlacements(
            targetWindowIDs: [103, 101, 104],
            boundsByID: [103: leftTopSlot, 101: rightFullSlot, 104: leftBottomSlot],
            activeWindowID: 103
        )
        expect(switchedFocus.map(\.isActive) == [true, false, false], "Focusing window 103 must turn ③ green and ① inactive")

        let inactiveApp = tracker.visiblePlacements(
            targetWindowIDs: [103, 101, 104],
            boundsByID: [103: leftTopSlot, 101: rightFullSlot, 104: leftBottomSlot],
            activeWindowID: nil,
            monitoredWindowIDs: [101, 104]
        )
        expect(inactiveApp.allSatisfy { !$0.isActive }, "When Terminal is not the active app, no badge should highlight green")
        expect(inactiveApp.map(\.isMonitored) == [false, true, true],
               "Monitored window IDs must retain their monitored state on window badges")

        // Finder window covering the right window's top-right corner hides only ① while keeping ③ and ② visible.
        let finderOverRight = CGRect(x: 1000, y: 20, width: 440, height: 500)
        let partiallyObscured = tracker.visiblePlacements(
            targetWindowIDs: [103, 101, 104],
            boundsByID: [103: leftTopSlot, 101: rightFullSlot, 104: leftBottomSlot],
            obscuringBoundsByID: [101: [finderOverRight]],
            activeWindowID: 103
        )
        expect(partiallyObscured.map(\.label) == ["③", "②"] && partiallyObscured.map(\.isActive) == [true, false],
               "An upper window covering a terminal's badge corner must hide only that obscured badge")

        // Coordinate conversion round-trip with Top-Left screen space.
        let cocoa = WindowBadgeTracker.cocoaFrame(fromTopLeft: CGRect(x: 692, y: 34, width: 20, height: 20), primaryScreenMaxY: 900)
        expect(cocoa == CGRect(x: 692, y: 846, width: 20, height: 20), "Top-left to AppKit frame conversion must place badge inside titlebar")

        // 6. Obscured panels that are already ordered out must not trigger redundant WindowServer orderOut calls on every poll.
        let initialOrderOut = WindowBadgeTracker.panelsToOrderOut(
            panelVisibilityByID: [103: true, 101: true, 104: true],
            visibleWindowIDs: [103, 104]
        )
        expect(initialOrderOut == [101], "Newly obscured visible badge panel must be ordered out once")
        let repeatedOrderOut = WindowBadgeTracker.panelsToOrderOut(
            panelVisibilityByID: [103: true, 101: false, 104: true],
            visibleWindowIDs: [103, 104]
        )
        expect(repeatedOrderOut.isEmpty, "Already-hidden obscured badge panels must not emit repeated orderOut RPCs")
        expect(
            WindowBadgeTracker.framesNearlyEqual(
                CGRect(x: 692, y: 846, width: 20, height: 20),
                CGRect(x: 692.2, y: 846.1, width: 20, height: 20)
            ) && !WindowBadgeTracker.framesNearlyEqual(
                CGRect(x: 692, y: 846, width: 20, height: 20),
                CGRect(x: 694, y: 846, width: 20, height: 20)
            ),
            "Sub-pixel identical badge frames must skip setFrame while real moves update immediately"
        )

        // 7. Badge panels must disable AppKit window transform animations so repeated show/hide
        // transitions never leak _NSWindowTransformAnimation threads and starve GCD / AppleEvents.
        let controller = WindowBadgeController(rendersPanels: false)
        let panel = controller.makeBadgePanelForTesting(
            frame: CGRect(x: 692, y: 846, width: 20, height: 20),
            number: 1,
            isActive: true,
            isMonitored: true
        )
        expect(
            panel.animationBehavior == .none,
            "WindowBadgePanel must set animationBehavior = .none to avoid _NSWindowTransformAnimation leaks"
        )

        print("Window badge tests passed (stable ①②③ assignment, green active focus state, rotation invariance, gap reuse, continue exclusion, Z-order occlusion, idempotent orderOut, no-animation panel, coordinate mapping).")
    }
}
