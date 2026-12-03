import AppKit
import Testing
@testable import v2s

@Suite @MainActor struct OverlayLayoutEngineTests {
    @Test func resizingStaysLockedToStartingDisplayWhenCursorCrossesToAdjacentMonitor() {
        let left = OverlayScreenDescriptor(
            id: "left",
            frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900)
        )
        let right = OverlayScreenDescriptor(
            id: "right",
            frame: NSRect(x: 1440, y: 0, width: 1440, height: 900),
            visibleFrame: NSRect(x: 1440, y: 0, width: 1440, height: 900)
        )

        let resolved = OverlayLayoutEngine.resolveScreen(
            screens: [left, right],
            attachToSource: false,
            sourceWindowFrame: nil,
            targetDisplayID: nil,
            dragAnchor: .resizing(lockedScreenID: "left", lockedScreenFrame: left.frame),
            isPanelVisible: true,
            currentPanelFrame: NSRect(x: 1300, y: 400, width: 400, height: 200),
            mouseLocation: NSPoint(x: 1600, y: 500)
        )

        #expect(resolved?.id == "left")
    }

    @Test func movingSwitchesDisplayOnlyWhenOverlayMajorityCrosses() {
        let left = OverlayScreenDescriptor(
            id: "left",
            frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900)
        )
        let right = OverlayScreenDescriptor(
            id: "right",
            frame: NSRect(x: 1440, y: 0, width: 1440, height: 900),
            visibleFrame: NSRect(x: 1440, y: 0, width: 1440, height: 900)
        )

        let mostlyLeftFrame = NSRect(x: 900, y: 400, width: 800, height: 200)
        let resolvedLeft = OverlayLayoutEngine.resolveScreen(
            screens: [left, right],
            attachToSource: false,
            sourceWindowFrame: nil,
            targetDisplayID: nil,
            dragAnchor: .moving(overlayFrame: mostlyLeftFrame),
            isPanelVisible: true,
            currentPanelFrame: mostlyLeftFrame,
            mouseLocation: NSPoint(x: 1500, y: 500)
        )
        #expect(resolvedLeft?.id == "left")

        let mostlyRightFrame = NSRect(x: 1200, y: 400, width: 800, height: 200)
        let resolvedRight = OverlayLayoutEngine.resolveScreen(
            screens: [left, right],
            attachToSource: false,
            sourceWindowFrame: nil,
            targetDisplayID: nil,
            dragAnchor: .moving(overlayFrame: mostlyRightFrame),
            isPanelVisible: true,
            currentPanelFrame: mostlyRightFrame,
            mouseLocation: NSPoint(x: 1500, y: 500)
        )
        #expect(resolvedRight?.id == "right")
    }

    @Test func attachToSourcePreservesLastAttachedFrameWhenSourceFrameIsNil() {
        var style = OverlayStyle.default
        style.attachToSource = true

        let result = OverlayLayoutEngine.computeLayout(
            OverlayLayoutInput(
                style: style,
                userDefinedTopLeft: nil,
                userDefinedHeight: nil,
                liveResizeWidth: nil,
                sourceWindowFrame: nil,
                lastAttachedFrame: NSRect(x: 120, y: 200, width: 920, height: 600),
                screenVisibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                defaultHeight: 200,
                minimumHeight: Double(OverlayControlsLayout.minimumOverlayHeight)
            )
        )

        #expect(result.overlayFrame.minX == 120)
        #expect(result.overlayFrame.width == 920)
    }

    @Test func attachToSourceClampsHorizontallyToKeepControlsReachable() {
        var style = OverlayStyle.default
        style.attachToSource = true

        let result = OverlayLayoutEngine.computeLayout(
            OverlayLayoutInput(
                style: style,
                userDefinedTopLeft: nil,
                userDefinedHeight: nil,
                liveResizeWidth: nil,
                sourceWindowFrame: NSRect(x: -500, y: 100, width: 900, height: 600),
                lastAttachedFrame: nil,
                screenVisibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                defaultHeight: 200,
                minimumHeight: Double(OverlayControlsLayout.minimumOverlayHeight)
            )
        )

        #expect(result.overlayFrame.minX >= 0)
        #expect(result.leftControlsFrame.minX >= 0)
        #expect(result.scrollbarFrame.maxX <= 1440)
    }

    @Test func bottomLeftResizeAnchorsRightAndTopEdgesWithinBounds() {
        let visibleFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let minimumHeight = Double(OverlayControlsLayout.minimumOverlayHeight)

        let resized = OverlayLayoutEngine.computeResize(
            startWidth: 800,
            startHeight: 160,
            startTopLeft: NSPoint(x: 300, y: 800),
            translation: CGSize(width: -100, height: -40),
            visibleFrame: visibleFrame,
            style: .default,
            minimumHeight: minimumHeight
        )

        #expect(Double(resized.topLeft.x) + resized.width == 1100)
        #expect(resized.topLeft.y == 800)
        #expect(resized.width == 900)
        #expect(resized.height == 200)
        #expect(resized.widthRatio == 900.0 / 1440.0)

        let shrunk = OverlayLayoutEngine.computeResize(
            startWidth: 800,
            startHeight: 240,
            startTopLeft: NSPoint(x: 300, y: 800),
            translation: CGSize(width: 400, height: 200),
            visibleFrame: visibleFrame,
            style: .default,
            minimumHeight: minimumHeight
        )

        #expect(shrunk.width == OverlayStyle.default.minWidth)
        #expect(shrunk.height == minimumHeight)
        #expect(Double(shrunk.topLeft.x) + shrunk.width == 1100)
        #expect(shrunk.topLeft.y == 800)

        var cappedStyle = OverlayStyle.default
        cappedStyle.maxWidth = 1000
        let expanded = OverlayLayoutEngine.computeResize(
            startWidth: 800,
            startHeight: 240,
            startTopLeft: NSPoint(x: 500, y: 800),
            translation: CGSize(width: -500, height: -1000),
            visibleFrame: visibleFrame,
            style: cappedStyle,
            minimumHeight: minimumHeight
        )

        #expect(expanded.width == cappedStyle.maxWidth)
        #expect(Double(expanded.topLeft.x) + expanded.width == 1300)
        #expect(expanded.height == 800)
        #expect(expanded.topLeft.y == 800)
    }

    @Test func framesApproximatelyEqualRespectsTolerance() {
        let base = NSRect(x: 100, y: 200, width: 800, height: 180)
        let withinTolerance = NSRect(x: 100.5, y: 199.5, width: 800.25, height: 179.75)
        let outsideOriginTolerance = NSRect(x: 100.51, y: 200, width: 800, height: 180)
        let outsideSizeTolerance = NSRect(x: 100, y: 200, width: 800, height: 180.6)

        #expect(OverlayLayoutEngine.framesApproximatelyEqual(base, withinTolerance))
        #expect(OverlayLayoutEngine.framesApproximatelyEqual(base, outsideOriginTolerance) == false)
        #expect(OverlayLayoutEngine.framesApproximatelyEqual(base, outsideSizeTolerance) == false)
    }
}
