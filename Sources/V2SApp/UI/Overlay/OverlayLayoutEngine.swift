import AppKit
import Foundation

struct OverlayScreenDescriptor: Equatable {
    let id: String?
    let frame: NSRect
    let visibleFrame: NSRect
}

enum OverlayDragScreenAnchor: Equatable {
    case none
    case moving(overlayFrame: NSRect)
    case resizing(lockedScreenID: String?, lockedScreenFrame: NSRect)
}

struct OverlayLayoutInput {
    let style: OverlayStyle
    let userDefinedTopLeft: NSPoint?
    let userDefinedHeight: Double?
    let liveResizeWidth: Double?
    let sourceWindowFrame: NSRect?
    let lastAttachedFrame: NSRect?
    let screenVisibleFrame: NSRect
    let defaultHeight: Double
    let minimumHeight: Double
}

struct OverlayLayoutResult: Equatable {
    let overlayFrame: NSRect
    let leftControlsFrame: NSRect
    let scrollbarFrame: NSRect
    let resolvedUserDefinedTopLeft: NSPoint?
}

enum OverlayLayoutEngine {
    static func resolveScreen(
        screens: [OverlayScreenDescriptor],
        attachToSource: Bool,
        sourceWindowFrame: NSRect?,
        targetDisplayID: String?,
        dragAnchor: OverlayDragScreenAnchor,
        isPanelVisible: Bool,
        currentPanelFrame: NSRect,
        mouseLocation: NSPoint
    ) -> OverlayScreenDescriptor? {
        guard !screens.isEmpty else {
            return nil
        }

        if attachToSource,
           let sourceFrame = sourceWindowFrame,
           let sourceScreen = screenWithLargestIntersection(in: screens, for: sourceFrame) {
            return sourceScreen
        }

        if let targetDisplayID,
           let targetScreen = screens.first(where: { $0.id == targetDisplayID }) {
            return targetScreen
        }

        // Lock to the starting display during resize so dragging past a screen edge
        // cannot jump the panel onto a neighboring display mid-gesture.
        if case .resizing(let lockedID, let lockedFrame) = dragAnchor {
            if let lockedID,
               let lockedScreen = screens.first(where: { $0.id == lockedID }) {
                return lockedScreen
            }
            if let intersectedScreen = screenWithLargestIntersection(in: screens, for: lockedFrame) {
                return intersectedScreen
            }
            return screens.first
        }

        // Anchor to the panel's own overlap during moves to avoid 1px cursor-crossing jumps.
        if case .moving(let overlayFrame) = dragAnchor,
           let movingScreen = screenWithLargestIntersection(in: screens, for: overlayFrame) {
            return movingScreen
        }

        if isPanelVisible,
           let visiblePanelScreen = screenWithLargestIntersection(in: screens, for: currentPanelFrame) {
            return visiblePanelScreen
        }

        return screens.first(where: { $0.frame.contains(mouseLocation) }) ?? screens.first
    }

    static func computeLayout(_ input: OverlayLayoutInput) -> OverlayLayoutResult {
        let visibleFrame = input.screenVisibleFrame
        let minimumHeight = input.minimumHeight
        let maximumHeight = max(minimumHeight, Double(visibleFrame.height))
        let height = min(max(input.userDefinedHeight ?? input.defaultHeight, minimumHeight), maximumHeight)

        let minimumAttachedWidth = Double(
            OverlayControlsLayout.stripSize.width + OverlayHistoryScrollbarLayout.panelWidth + 40
        )

        var width: Double
        var originX: Double
        var originY = input.userDefinedTopLeft.map { Double($0.y) - height }
            ?? (Double(visibleFrame.maxY) - input.style.topInset - height)

        if input.style.attachToSource {
            if let sourceFrame = input.sourceWindowFrame {
                width = max(Double(sourceFrame.width), minimumAttachedWidth)
                originX = Double(sourceFrame.minX)
            } else if let lastAttached = input.lastAttachedFrame {
                width = max(Double(lastAttached.width), minimumAttachedWidth)
                originX = Double(lastAttached.minX)
            } else {
                width = resolvedPanelWidth(
                    in: visibleFrame,
                    style: input.style,
                    liveResizeWidth: input.liveResizeWidth
                )
                originX = Double(visibleFrame.midX) - (width / 2)
            }

            if width <= Double(visibleFrame.width) {
                originX = clamp(
                    originX,
                    minValue: Double(visibleFrame.minX),
                    maxValue: Double(visibleFrame.maxX) - width
                )
            } else {
                // Keep both edges as close to the visible bounds as possible when a source
                // window is wider than the display, preserving access to side chrome.
                originX = clamp(
                    originX,
                    minValue: Double(visibleFrame.maxX) - width,
                    maxValue: Double(visibleFrame.minX)
                )
            }
        } else {
            width = resolvedPanelWidth(
                in: visibleFrame,
                style: input.style,
                liveResizeWidth: input.liveResizeWidth
            )
            originX = input.userDefinedTopLeft.map { Double($0.x) }
                ?? (Double(visibleFrame.midX) - (width / 2))

            let minimumX = Double(visibleFrame.minX)
            let maximumX = max(minimumX, Double(visibleFrame.maxX) - width)
            originX = clamp(originX, minValue: minimumX, maxValue: maximumX)
        }

        let minimumY = Double(visibleFrame.minY)
        let maximumY = max(minimumY, Double(visibleFrame.maxY) - height)
        originY = clamp(originY, minValue: minimumY, maxValue: maximumY)

        let overlayFrame = NSRect(x: originX, y: originY, width: width, height: height)
        let resolvedUserDefinedTopLeft: NSPoint? = input.userDefinedTopLeft != nil
            ? NSPoint(x: overlayFrame.minX, y: overlayFrame.maxY)
            : nil

        let leftControlsFrame = NSRect(
            x: overlayFrame.minX + OverlayControlsLayout.outerPadding,
            y: overlayFrame.minY + OverlayControlsLayout.outerPadding,
            width: OverlayControlsLayout.stripSize.width,
            height: OverlayControlsLayout.stripSize.height
        )

        let scrollbarFrame = NSRect(
            x: overlayFrame.maxX - OverlayControlsLayout.outerPadding - OverlayHistoryScrollbarLayout.panelWidth,
            y: overlayFrame.minY + OverlayControlsLayout.outerPadding,
            width: OverlayHistoryScrollbarLayout.panelWidth,
            height: max(overlayFrame.height - (OverlayControlsLayout.outerPadding * 2), 1)
        )

        return OverlayLayoutResult(
            overlayFrame: overlayFrame,
            leftControlsFrame: leftControlsFrame,
            scrollbarFrame: scrollbarFrame,
            resolvedUserDefinedTopLeft: resolvedUserDefinedTopLeft
        )
    }

    static func computeResize(
        startWidth: Double,
        startHeight: Double,
        startTopLeft: NSPoint,
        translation: CGSize,
        visibleFrame: NSRect,
        style: OverlayStyle,
        minimumHeight: Double
    ) -> (width: Double, height: Double, topLeft: NSPoint, widthRatio: Double) {
        let maximumHeight = max(minimumHeight, Double(startTopLeft.y - visibleFrame.minY))
        let newHeight = min(max(startHeight - Double(translation.height), minimumHeight), maximumHeight)

        let rightEdgeX = Double(startTopLeft.x) + startWidth
        let maximumWidth = min(
            min(style.maxWidth, Double(visibleFrame.width)),
            rightEdgeX - Double(visibleFrame.minX)
        )
        let effectiveMinWidth = min(style.minWidth, maximumWidth)
        let newWidth = min(max(startWidth - Double(translation.width), effectiveMinWidth), maximumWidth)
        let newWidthRatio = visibleFrame.width > 0 ? (newWidth / Double(visibleFrame.width)) : style.widthRatio
        let newLeftX = rightEdgeX - newWidth

        return (
            width: newWidth,
            height: newHeight,
            topLeft: NSPoint(x: newLeftX, y: startTopLeft.y),
            widthRatio: newWidthRatio
        )
    }

    static func framesApproximatelyEqual(
        _ lhs: NSRect,
        _ rhs: NSRect,
        tolerance: CGFloat = 0.5
    ) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= tolerance
            && abs(lhs.origin.y - rhs.origin.y) <= tolerance
            && abs(lhs.size.width - rhs.size.width) <= tolerance
            && abs(lhs.size.height - rhs.size.height) <= tolerance
    }

    private static func resolvedPanelWidth(
        in visibleFrame: NSRect,
        style: OverlayStyle,
        liveResizeWidth: Double?
    ) -> Double {
        let maximumWidth = min(style.maxWidth, Double(visibleFrame.width))
        let targetWidth = liveResizeWidth ?? (Double(visibleFrame.width) * style.widthRatio)
        return min(max(targetWidth, style.minWidth), maximumWidth)
    }

    private static func screenWithLargestIntersection(
        in screens: [OverlayScreenDescriptor],
        for rect: NSRect
    ) -> OverlayScreenDescriptor? {
        var bestScreen: OverlayScreenDescriptor?
        var bestArea: CGFloat = 0

        for screen in screens {
            let intersection = screen.frame.intersection(rect)
            let area: CGFloat = (intersection.isNull || intersection.isEmpty)
                ? 0
                : intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                bestScreen = screen
            }
        }

        return bestScreen
    }

    private static func clamp(_ value: Double, minValue: Double, maxValue: Double) -> Double {
        min(max(value, minValue), maxValue)
    }
}
