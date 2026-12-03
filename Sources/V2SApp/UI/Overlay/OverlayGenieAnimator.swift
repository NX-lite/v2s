import AppKit
import QuartzCore

/// Non-activating borderless snapshot panel used to animate overlay dismissal
/// after the live SwiftUI content has been cleared.
private final class OverlaySnapshotPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
    }
}

/// Coordinates Genie-style show and hide animations for the overlay panel and its
/// auxiliary child panels, isolating snapshot lifecycle and cancellation state.
@MainActor
final class OverlayGenieAnimator {
    enum Phase {
        case idle
        case showing
        case hiding
    }

    private enum Constants {
        static let showDuration: TimeInterval = 0.48
        static let hideDuration: TimeInterval = 0.42
        static let childFadeInDuration: TimeInterval = 0.25
        static let perspectiveAngle: CGFloat = 0.3
        static let perspectiveDepth: CGFloat = -1.0 / 300.0
        static let perspectiveAnimationKey = "geniePerspective"
        static let trayStripWidth: CGFloat = 30
        static let trayStripHeight: CGFloat = 8
        static let trayStripYOffset: CGFloat = -4
    }

    private(set) var phase: Phase = .idle
    private var animationToken = UUID()
    private var hideWindow: OverlaySnapshotPanel?
    private var pendingHideSnapshot: OverlaySnapshotPanel?

    var hasPendingHideSnapshot: Bool { pendingHideSnapshot != nil }

    /// Propagates screen-recording sharing policy to active and pending snapshot panels.
    func applySharingType(_ sharingType: NSWindow.SharingType) {
        hideWindow?.sharingType = sharingType
        pendingHideSnapshot?.sharingType = sharingType
    }

    /// Captures a raster snapshot of `panel` before SwiftUI clears its content, if none is queued.
    func captureHideSnapshotIfNeeded(
        from panel: NSPanel,
        sharingType: NSWindow.SharingType,
        collectionBehavior: NSWindow.CollectionBehavior
    ) {
        guard pendingHideSnapshot == nil else { return }
        let frame = panel.frame
        guard frame.width > 0, frame.height > 0,
              let contentView = panel.contentView,
              contentView.bounds.width > 0,
              contentView.bounds.height > 0,
              let bitmapRep = contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds) else {
            return
        }

        contentView.cacheDisplay(in: contentView.bounds, to: bitmapRep)

        let image = NSImage(size: contentView.bounds.size)
        image.addRepresentation(bitmapRep)

        let imageView = NSImageView(frame: NSRect(origin: .zero, size: frame.size))
        imageView.image = image
        imageView.imageScaling = .scaleAxesIndependently
        imageView.wantsLayer = true

        let snapshotPanel = OverlaySnapshotPanel(contentRect: frame)
        snapshotPanel.level = panel.level
        snapshotPanel.collectionBehavior = collectionBehavior
        snapshotPanel.sharingType = sharingType
        snapshotPanel.contentView = imageView

        pendingHideSnapshot = snapshotPanel
    }

    /// Orders out and releases any queued hide snapshot that is no longer needed.
    func discardPendingHideSnapshot() {
        pendingHideSnapshot?.orderOut(nil)
        pendingHideSnapshot = nil
    }

    /// Cancels any in-flight show or hide animation and restores normal panel opacity and transform.
    func cancel(panel: NSPanel, childPanels: [NSPanel]) {
        animationToken = UUID()

        panel.contentView?.layer?.removeAllAnimations()
        panel.contentView?.layer?.transform = CATransform3DIdentity
        hideWindow?.contentView?.layer?.removeAllAnimations()

        // Restore full opacity so an interrupted show cannot leave panels invisible.
        panel.alphaValue = 1.0
        childPanels.forEach { $0.alphaValue = 1.0 }

        hideWindow?.orderOut(nil)
        hideWindow = nil
        discardPendingHideSnapshot()
        phase = .idle
    }

    /// Returns `rect` only when non-empty and intersecting an active screen (e.g. hidden menu bars in fullscreen).
    func validTrayRect(from rect: NSRect?) -> NSRect? {
        guard let rect,
              rect.width > 0,
              rect.height > 0,
              NSScreen.screens.contains(where: { $0.frame.intersects(rect) }) else {
            return nil
        }
        return rect
    }

    /// Animates `panel` expanding from `trayRect` into its current frame, then fades in `childPanels`.
    ///
    /// Contract: `onComplete` is expected to position, attach, and order `panel` and `childPanels`
    /// while `childPanels` are at `alphaValue == 0`; immediately after `onComplete` returns, this
    /// method fades `childPanels` to `1.0`.
    func animateShow(
        panel: NSPanel,
        childPanels: [NSPanel],
        trayRect: NSRect?,
        onPrepareInstant: @escaping @MainActor () -> Void,
        onComplete: @escaping @MainActor () -> Void
    ) {
        discardPendingHideSnapshot()
        let token = UUID()
        animationToken = token

        guard let trayRect = validTrayRect(from: trayRect) else {
            phase = .idle
            panel.alphaValue = 1.0
            childPanels.forEach { $0.alphaValue = 1.0 }
            onPrepareInstant()
            onComplete()
            return
        }

        phase = .showing
        let finalFrame = panel.frame
        let startFrame = trayStripRect(for: trayRect)

        // Detach child windows before ordering them out so macOS does not move or reveal them with the parent.
        for child in childPanels {
            panel.removeChildWindow(child)
            child.alphaValue = 0
            child.orderOut(nil)
        }

        panel.setFrame(startFrame, display: false)
        panel.alphaValue = 0
        panel.orderFront(nil)
        panel.orderFrontRegardless()

        let showTiming = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
        applyPerspectiveTransform(to: panel, angle: Constants.perspectiveAngle)
        animateLayerPerspective(
            on: panel,
            fromAngle: Constants.perspectiveAngle,
            toAngle: 0,
            duration: Constants.showDuration,
            timing: showTiming
        )

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Constants.showDuration
            context.timingFunction = showTiming
            panel.animator().setFrame(finalFrame, display: true)
            panel.animator().alphaValue = 1.0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.animationToken == token, self.phase == .showing else { return }
                panel.contentView?.layer?.transform = CATransform3DIdentity
                self.phase = .idle
                childPanels.forEach { $0.alphaValue = 0 }
                onComplete()

                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Constants.childFadeInDuration
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    childPanels.forEach { $0.animator().alphaValue = 1.0 }
                }
            }
        })
    }

    /// Hides live panels via `onHidePanels` and animates any captured snapshot into `trayRect`.
    func animateHide(
        panel: NSPanel,
        childPanels: [NSPanel],
        trayRect: NSRect?,
        onHidePanels: @escaping @MainActor () -> Void
    ) {
        let animWindow = pendingHideSnapshot
        pendingHideSnapshot = nil
        let token = UUID()
        animationToken = token

        onHidePanels()

        guard let trayRect = validTrayRect(from: trayRect), let animWindow else {
            animWindow?.orderOut(nil)
            phase = .idle
            return
        }

        phase = .hiding
        hideWindow = animWindow
        animWindow.orderFront(nil)
        animWindow.orderFrontRegardless()

        let targetFrame = trayStripRect(for: trayRect)
        let hideTiming = CAMediaTimingFunction(controlPoints: 0.5, 0.0, 1.0, 0.35)

        animateLayerPerspective(
            on: animWindow,
            fromAngle: 0,
            toAngle: Constants.perspectiveAngle,
            duration: Constants.hideDuration,
            timing: hideTiming
        )

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Constants.hideDuration
            context.timingFunction = hideTiming
            animWindow.animator().setFrame(targetFrame, display: true)
            animWindow.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                animWindow.orderOut(nil)
                guard let self else { return }
                if self.hideWindow === animWindow {
                    self.hideWindow = nil
                }
                if self.animationToken == token && self.phase == .hiding {
                    self.phase = .idle
                }
            }
        })
    }

    // MARK: - Perspective Helpers

    private func trayStripRect(for trayRect: NSRect) -> NSRect {
        NSRect(
            x: trayRect.midX - Constants.trayStripWidth / 2,
            y: trayRect.minY + Constants.trayStripYOffset,
            width: Constants.trayStripWidth,
            height: Constants.trayStripHeight
        )
    }

    private func perspectiveTransform(angle: CGFloat) -> CATransform3D {
        var transform = CATransform3DIdentity
        guard angle != 0 else { return transform }
        transform.m34 = Constants.perspectiveDepth
        return CATransform3DRotate(transform, angle, 1, 0, 0)
    }

    private func applyPerspectiveTransform(to window: NSWindow, angle: CGFloat) {
        guard let contentView = window.contentView else { return }
        contentView.wantsLayer = true
        guard let layer = contentView.layer else { return }
        layer.transform = perspectiveTransform(angle: angle)
    }

    private func animateLayerPerspective(
        on window: NSWindow,
        fromAngle: CGFloat,
        toAngle: CGFloat,
        duration: TimeInterval,
        timing: CAMediaTimingFunction
    ) {
        guard let contentView = window.contentView else { return }
        contentView.wantsLayer = true
        guard let layer = contentView.layer else { return }

        let fromTransform = perspectiveTransform(angle: fromAngle)
        let toTransform = perspectiveTransform(angle: toAngle)

        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = fromTransform
        anim.toValue = toTransform
        anim.duration = duration
        anim.timingFunction = timing
        anim.isRemovedOnCompletion = true
        layer.transform = toTransform
        layer.add(anim, forKey: Constants.perspectiveAnimationKey)
    }
}
