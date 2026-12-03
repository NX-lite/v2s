import AppKit
import Foundation

/// Tracks the on-screen frame and frontmost status of selected application audio sources
/// so the overlay can stay anchored to and ordered relative to the source window.
@MainActor
final class OverlaySourceAttachmentTracker {
    private(set) var lastSourceWindowFrame: NSRect?
    private(set) var lastKnownAttachedFrame: NSRect?
    private var trackingTimer: Timer?

    deinit {
        trackingTimer?.invalidate()
    }

    func targetBundleIDs(for model: AppModel) -> [String] {
        var seen = Set<String>()
        var bundleIDs: [String] = []

        for source in model.selectedSources where source.category == .application {
            let bundleID = source.detail
            if !bundleID.isEmpty, seen.insert(bundleID).inserted {
                bundleIDs.append(bundleID)
            }
        }

        if let selected = model.selectedSource,
           selected.category == .application,
           !selected.detail.isEmpty,
           seen.insert(selected.detail).inserted {
            bundleIDs.append(selected.detail)
        }

        return bundleIDs
    }

    func isSourceAppFrontmost(model: AppModel) -> Bool {
        guard let frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else {
            return false
        }
        return targetBundleIDs(for: model).contains(frontmostBundleID)
    }

    /// Returns the frame of the active source application's main on-screen window
    /// in Cocoa screen coordinates (origin at bottom-left).
    /// Picks the largest window by area to avoid matching tooltips, popovers,
    /// and other transient accessory windows.
    func querySourceAppWindowFrame(model: AppModel) -> NSRect? {
        let bundleIDs = targetBundleIDs(for: model)
        guard !bundleIDs.isEmpty else {
            lastSourceWindowFrame = nil
            return nil
        }

        let targetSet = Set(bundleIDs)
        let runningApps = NSWorkspace.shared.runningApplications.filter { app in
            guard let bundleID = app.bundleIdentifier else { return false }
            return targetSet.contains(bundleID)
        }
        let matchingPIDs = Set(runningApps.map(\.processIdentifier))
        guard !matchingPIDs.isEmpty else {
            lastSourceWindowFrame = nil
            return nil
        }

        guard let windowInfoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else {
            lastSourceWindowFrame = nil
            return nil
        }

        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 0

        var bestFrame: NSRect?
        if let frontmostApp = NSWorkspace.shared.frontmostApplication,
           let frontmostBundleID = frontmostApp.bundleIdentifier,
           targetSet.contains(frontmostBundleID) {
            bestFrame = largestWindowFrame(
                for: Set([frontmostApp.processIdentifier]),
                in: windowInfoList,
                primaryScreenHeight: primaryScreenHeight
            )
        }

        if bestFrame == nil {
            bestFrame = largestWindowFrame(
                for: matchingPIDs,
                in: windowInfoList,
                primaryScreenHeight: primaryScreenHeight
            )
        }

        lastSourceWindowFrame = bestFrame
        if let bestFrame {
            lastKnownAttachedFrame = bestFrame
        }
        return bestFrame
    }

    func frontmostApplicationWindowNumber() -> Int? {
        guard let frontmostApplication = NSWorkspace.shared.frontmostApplication else {
            return nil
        }

        let frontmostPID = frontmostApplication.processIdentifier
        guard let windowInfoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }

        for info in windowInfoList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == frontmostPID,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let alpha = info[kCGWindowAlpha as String] as? Double,
                  alpha > 0,
                  let windowNumber = info[kCGWindowNumber as String] as? Int else {
                continue
            }

            return windowNumber
        }

        return nil
    }

    func startTracking(model: AppModel, onFrameChange: @escaping @MainActor () -> Void) {
        _ = querySourceAppWindowFrame(model: model)
        guard trackingTimer == nil else { return }

        let timer = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self, weak model] _ in
            Task { @MainActor [weak self, weak model] in
                guard let self, let model, self.trackingTimer != nil else { return }
                let previousFrame = self.lastSourceWindowFrame
                let newFrame = self.querySourceAppWindowFrame(model: model)
                if !Self.framesApproximatelyEqual(previousFrame, newFrame) {
                    onFrameChange()
                }
            }
        }
        trackingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stopTracking(clearLastKnown: Bool = false) {
        trackingTimer?.invalidate()
        trackingTimer = nil
        lastSourceWindowFrame = nil
        if clearLastKnown {
            lastKnownAttachedFrame = nil
        }
    }

    private func largestWindowFrame(
        for pids: Set<pid_t>,
        in windowInfoList: [[String: Any]],
        primaryScreenHeight: CGFloat
    ) -> NSRect? {
        var bestFrame: NSRect?
        var bestArea: CGFloat = 0

        for info in windowInfoList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  pids.contains(ownerPID),
                  let boundsDict = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer == 0 else {
                continue
            }

            let cgW = boundsDict["Width"] ?? 0
            let cgH = boundsDict["Height"] ?? 0

            // Skip tiny windows (tooltips, status items, etc.)
            guard cgW > 1, cgH > 1 else { continue }

            let area = cgW * cgH
            guard area > bestArea else { continue }

            let cgX = boundsDict["X"] ?? 0
            let cgY = boundsDict["Y"] ?? 0

            // Convert from CG coordinates (top-left origin) to Cocoa coordinates (bottom-left origin)
            let cocoaY = primaryScreenHeight - cgY - cgH
            bestFrame = NSRect(x: cgX, y: cocoaY, width: cgW, height: cgH)
            bestArea = area
        }

        return bestFrame
    }

    private static func framesApproximatelyEqual(_ lhs: NSRect?, _ rhs: NSRect?) -> Bool {
        switch (lhs, rhs) {
        case (.none, .none):
            return true
        case let (.some(a), .some(b)):
            return abs(a.minX - b.minX) <= 0.5
                && abs(a.minY - b.minY) <= 0.5
                && abs(a.width - b.width) <= 0.5
                && abs(a.height - b.height) <= 0.5
        default:
            return false
        }
    }
}
