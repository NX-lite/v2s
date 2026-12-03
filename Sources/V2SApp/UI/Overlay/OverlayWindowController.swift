import AppKit
import Combine
import QuartzCore
import SwiftUI

@MainActor
final class OverlayWindowController {
    private let model: AppModel
    private let showTranscript: () -> Void
    private let interactionState = OverlayInteractionState()
    private let panel: OverlayPanel
    private let leftControlsPanel: OverlayPanel
    private let scrollbarPanel: OverlayPanel
    private let subtitleHostingView: NSHostingView<OverlayView>
    private let leftControlsHostingView: NSHostingView<OverlayLeftControlsStripView>
    private let scrollbarHostingView: NSHostingView<OverlayHistoryScrollbarView>
    private let genieAnimator = OverlayGenieAnimator()
    private let sourceTracker = OverlaySourceAttachmentTracker()
    private var cancellables = Set<AnyCancellable>()
    /// Top-left corner (minX, maxY) of the panel after a user drag; nil uses auto-position.
    private var userDefinedTopLeft: NSPoint?
    private var userDefinedHeight: Double?
    private var liveResizeWidth: Double?
    private var dragStartTopLeft: NSPoint?
    private var resizeLockedScreen: OverlayScreenDescriptor?
    private var pendingResizeWidthRatio: Double?
    private var resizeDragStartWidth: Double?
    private var resizeDragStartHeight: Double?
    private var resizeDragStartTopLeft: NSPoint?
    private var mouseTrackingTimer: Timer?
    private var mouseTrackingMode: MouseTrackingMode = .idle
    private var attachToSourceRefreshTask: Task<Void, Never>?
    private var lastAttachToSourceUsesHighLevel: Bool?

    var trayIconRectProvider: (() -> NSRect?)?
    private var panelsShown = false

    private enum MouseTrackingMode {
        case idle
        case active

        var interval: TimeInterval {
            switch self {
            case .idle:
                return 1.0 / 8.0
            case .active:
                return 1.0 / 30.0
            }
        }
    }

    init(model: AppModel, showTranscript: @escaping () -> Void) {
        self.model = model
        self.showTranscript = showTranscript
        self.panel = OverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1024, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.leftControlsPanel = OverlayPanel(
            contentRect: NSRect(origin: .zero, size: OverlayControlsLayout.stripSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.scrollbarPanel = OverlayPanel(
            contentRect: NSRect(origin: .zero, size: OverlayHistoryScrollbarLayout.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.subtitleHostingView = NSHostingView(
            rootView: OverlayView(model: model, interactionState: interactionState)
        )
        self.leftControlsHostingView = NSHostingView(
            rootView: OverlayLeftControlsStripView(
                model: model,
                onMoveDragStart: {},
                onMoveDragChanged: { _ in },
                onMoveDragEnded: {},
                onResetSize: {},
                onClose: {},
                onResizeDragStart: {},
                onResizeDragChanged: { _ in },
                onResizeDragEnded: {}
            )
        )
        self.scrollbarHostingView = NSHostingView(
            rootView: OverlayHistoryScrollbarView(model: model, interactionState: interactionState)
        )

        configurePanels()
        leftControlsHostingView.rootView = OverlayLeftControlsStripView(
            model: model,
            onMoveDragStart: { [weak self] in self?.beginControlDrag() },
            onMoveDragChanged: { [weak self] translation in self?.updateControlDrag(with: translation) },
            onMoveDragEnded: { [weak self] in self?.endControlDrag() },
            onResetSize: { [weak self] in self?.resetOverlaySizeToDefault() },
            onClose: { [weak self] in self?.handleCloseButtonPress() },
            onResizeDragStart: { [weak self] in self?.beginResizeDrag() },
            onResizeDragChanged: { [weak self] translation in self?.updateResizeDrag(with: translation) },
            onResizeDragEnded: { [weak self] in self?.endResizeDrag() }
        )
        scrollbarHostingView.rootView = OverlayHistoryScrollbarView(
            model: model,
            interactionState: interactionState,
            showTranscript: showTranscript
        )
        bindModel()
        syncWindow()
    }

    deinit {
        mouseTrackingTimer?.invalidate()
        attachToSourceRefreshTask?.cancel()
    }

    private var childPanels: [OverlayPanel] {
        [leftControlsPanel, scrollbarPanel]
    }

    private var allPanels: [OverlayPanel] {
        [panel] + childPanels
    }

    private func configurePanels() {
        configurePanel(panel, acceptsInput: false, level: .screenSaver)
        panel.contentView = subtitleHostingView

        let controlLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        configurePanel(leftControlsPanel, acceptsInput: true, level: controlLevel)
        leftControlsPanel.contentView = leftControlsHostingView

        configurePanel(scrollbarPanel, acceptsInput: true, level: controlLevel)
        scrollbarPanel.contentView = scrollbarHostingView

        applyRecordingVisibility(model.overlayStyle.invisibleInRecording)
        syncOverlayContentInputMode()
    }

    private func configurePanel(_ panel: OverlayPanel, acceptsInput: Bool, level: NSWindow.Level) {
        panel.isReleasedWhenClosed = false
        // Setting isFloatingPanel resets level to .floating in AppKit, so assign level afterward.
        panel.isFloatingPanel = true
        panel.level = level
        panel.tabbingMode = .disallowed
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = !acceptsInput
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = Self.panelCollectionBehavior
    }

    /// Excludes the overlay from screen capture while leaving it visible locally,
    /// or restores the default capturable behaviour.
    private func applyRecordingVisibility(_ invisibleInRecording: Bool) {
        let sharingType = Self.sharingType(invisibleInRecording: invisibleInRecording)
        for overlayPanel in allPanels {
            overlayPanel.sharingType = sharingType
        }
        genieAnimator.applySharingType(sharingType)
    }

    private static func sharingType(invisibleInRecording: Bool) -> NSWindow.SharingType {
        invisibleInRecording ? .none : .readOnly
    }

#if DEBUG
    var panelSharingTypesForTesting: [NSWindow.SharingType] {
        allPanels.map(\.sharingType)
    }

    var panelLevelsForTesting: [NSWindow.Level] {
        allPanels.map(\.level)
    }

    var overlayContentAcceptsInputForTesting: Bool {
        panel.ignoresMouseEvents == false
    }

    var panelAllowsKeyFocusForTesting: Bool {
        panel.allowsKeyFocus
    }

    var childPanelCountForTesting: Int {
        panel.childWindows?.count ?? 0
    }

    var panelAlphaValuesForTesting: [CGFloat] {
        allPanels.map(\.alphaValue)
    }

    var shouldShowContentForTesting: Bool {
        shouldShowContent
    }

    var panelsShownForTesting: Bool {
        panelsShown
    }

    var hasPendingHideSnapshotForTesting: Bool {
        genieAnimator.hasPendingHideSnapshot
    }

    func beginResizeDragForTesting() {
        beginResizeDrag()
    }

    func updateResizeDragForTesting(translation: CGSize) {
        updateResizeDrag(with: translation)
    }

    func endResizeDragForTesting() {
        endResizeDrag()
    }

    func beginShowingAnimationForTesting(trayRect: NSRect) {
        panelsShown = true
        positionPanels()
        genieAnimator.animateShow(
            panel: panel,
            childPanels: childPanels,
            trayRect: trayRect,
            onPrepareInstant: {},
            onComplete: { [weak self] in
                self?.orderFrontAllPanels(preserveChildAlpha: true)
            }
        )
    }

    func cancelShowingAnimationForTesting() {
        genieAnimator.cancel(panel: panel, childPanels: childPanels)
    }

    var geniePhaseForTesting: OverlayGenieAnimator.Phase {
        genieAnimator.phase
    }

    func refreshAttachToSourcePresentationForTesting() {
        refreshAttachToSourcePresentation(animated: false)
    }

    func resolveScreenForMoveDragForTesting(
        screens: [OverlayScreenDescriptor],
        startFrame: NSRect,
        translation: CGSize
    ) -> OverlayScreenDescriptor? {
        dragStartTopLeft = NSPoint(x: startFrame.minX, y: startFrame.maxY)
        userDefinedTopLeft = NSPoint(
            x: startFrame.minX + translation.width,
            y: startFrame.maxY + translation.height
        )
        panel.setFrame(startFrame, display: false)
        defer {
            dragStartTopLeft = nil
            userDefinedTopLeft = nil
        }
        return OverlayLayoutEngine.resolveScreen(
            screens: screens,
            attachToSource: false,
            sourceWindowFrame: nil,
            targetDisplayID: nil,
            dragAnchor: currentDragScreenAnchor(),
            isPanelVisible: true,
            currentPanelFrame: startFrame,
            mouseLocation: startFrame.origin
        )
    }
#endif

    private var isInteractiveAssistantReplyMode: Bool {
        model.assistant.overlayMode == .assistantReplies && model.assistant.replies.isEmpty == false
    }

    private var shouldShowContent: Bool {
        shouldShowContent(
            isOverlayVisible: model.isOverlayVisible,
            overlayState: model.overlayState,
            overlayMode: model.assistant.overlayMode,
            hasAssistantReplies: model.assistant.replies.isEmpty == false
        )
    }

    private func shouldShowContent(
        isOverlayVisible: Bool,
        overlayState: OverlayPreviewState?,
        overlayMode: OverlayViewMode,
        hasAssistantReplies: Bool
    ) -> Bool {
        isOverlayVisible
            && (overlayState != nil || (overlayMode == .assistantReplies && hasAssistantReplies))
    }

    private func syncOverlayContentInputMode(
        overlayMode: OverlayViewMode? = nil,
        hasReplies: Bool? = nil,
        clickThrough: Bool? = nil
    ) {
        let mode = overlayMode ?? model.assistant.overlayMode
        let hasAssistantReplies = hasReplies ?? (model.assistant.replies.isEmpty == false)
        let interactiveReply = (mode == .assistantReplies && hasAssistantReplies)
        panel.allowsKeyFocus = interactiveReply
        panel.ignoresMouseEvents = interactiveReply ? false : (clickThrough ?? model.overlayStyle.clickThrough)
    }

    private func bindModel() {
        model.$isOverlayVisible
            .sink { [weak self] newVisible in
                guard let self else { return }
                // @Published emits during willSet while SwiftUI still renders the outgoing frame.
                self.captureHideSnapshotIfNeeded(
                    newVisible: newVisible,
                    newState: self.model.overlayState
                )
                self.scheduleWindowSync()
            }
            .store(in: &cancellables)

        model.$overlayState
            .sink { [weak self] newState in
                guard let self else { return }
                self.captureHideSnapshotIfNeeded(
                    newVisible: self.model.isOverlayVisible,
                    newState: newState
                )
                self.scheduleWindowSync()
            }
            .store(in: &cancellables)

        model.$overlayStyle
            .sink { [weak self] _ in self?.scheduleWindowSync() }
            .store(in: &cancellables)

        model.$overlayStyle
            .map(\.clickThrough)
            .removeDuplicates()
            .sink { [weak self] clickThrough in
                self?.syncOverlayContentInputMode(clickThrough: clickThrough)
            }
            .store(in: &cancellables)

        model.assistant.$overlayMode
            .sink { [weak self] mode in
                guard let self else { return }
                self.syncOverlayContentInputMode(overlayMode: mode)
                self.captureHideSnapshotIfNeeded(
                    newVisible: self.model.isOverlayVisible,
                    newState: self.model.overlayState,
                    newOverlayMode: mode
                )
                self.scheduleWindowSync()
            }
            .store(in: &cancellables)

        model.assistant.$replies
            .sink { [weak self] replies in
                guard let self else { return }
                let hasReplies = replies.isEmpty == false
                self.syncOverlayContentInputMode(hasReplies: hasReplies)
                self.captureHideSnapshotIfNeeded(
                    newVisible: self.model.isOverlayVisible,
                    newState: self.model.overlayState,
                    newHasAssistantReplies: hasReplies
                )
                self.scheduleWindowSync()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.scheduleWindowSync() }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .sink { [weak self] _ in self?.scheduleAttachToSourceRefresh() }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                self.cancelActiveInteractions()
                self.scheduleAttachToSourceRefresh()
                if self.panelsShown, self.genieAnimator.phase == .idle {
                    self.attachChildPanels()
                    if self.lastAttachToSourceUsesHighLevel != false {
                        self.panel.orderFrontRegardless()
                    }
                }
            }
            .store(in: &cancellables)

        model.$overlayStyle
            .map(\.attachToSource)
            .removeDuplicates()
            .sink { [weak self] _ in self?.scheduleAttachToSourceRefresh() }
            .store(in: &cancellables)

        model.$overlayStyle
            .map(\.invisibleInRecording)
            .removeDuplicates()
            // @Published emits during willSet, so forward the emitted value rather than reading model.overlayStyle.
            .sink { [weak self] invisibleInRecording in
                self?.applyRecordingVisibility(invisibleInRecording)
            }
            .store(in: &cancellables)
    }

    private func captureHideSnapshotIfNeeded(
        newVisible: Bool,
        newState: OverlayPreviewState?,
        newOverlayMode: OverlayViewMode? = nil,
        newHasAssistantReplies: Bool? = nil
    ) {
        let willShow = shouldShowContent(
            isOverlayVisible: newVisible,
            overlayState: newState,
            overlayMode: newOverlayMode ?? model.assistant.overlayMode,
            hasAssistantReplies: newHasAssistantReplies ?? (model.assistant.replies.isEmpty == false)
        )
        guard !willShow, panelsShown, genieAnimator.hasPendingHideSnapshot == false else { return }
        genieAnimator.captureHideSnapshotIfNeeded(
            from: panel,
            sharingType: Self.sharingType(invisibleInRecording: model.overlayStyle.invisibleInRecording),
            collectionBehavior: Self.panelCollectionBehavior
        )
    }

    private func handleCloseButtonPress() {
        cancelActiveInteractions()
        if genieAnimator.phase == .showing {
            genieAnimator.cancel(panel: panel, childPanels: childPanels)
        }

        if panelsShown {
            captureHideSnapshotIfNeeded(newVisible: false, newState: nil)
            panelsShown = false
            stopMouseTracking()
            sourceTracker.stopTracking()
            interactionState.updatePassThroughBubble(nil)
            genieAnimator.animateHide(
                panel: panel,
                childPanels: childPanels,
                trayRect: trayIconRectProvider?(),
                onHidePanels: { [weak self] in
                    self?.orderOutAllPanels()
                }
            )
        }

        model.stopSession()
    }

    private func scheduleWindowSync() {
        DispatchQueue.main.async { [weak self] in
            self?.syncWindow()
        }
    }

    private func syncWindow() {
        let shouldShow = shouldShowContent

        // Discard snapshots scheduled before a same-turn state update restores visible content.
        if shouldShow, panelsShown, genieAnimator.phase == .idle {
            genieAnimator.discardPendingHideSnapshot()
        }

        if shouldShow && !panelsShown {
            panelsShown = true
            if genieAnimator.phase == .hiding {
                genieAnimator.cancel(panel: panel, childPanels: childPanels)
            }
            updateAttachToSourceLevels()
            positionPanels()
            genieAnimator.animateShow(
                panel: panel,
                childPanels: childPanels,
                trayRect: trayIconRectProvider?(),
                onPrepareInstant: {},
                onComplete: { [weak self] in
                    guard let self else { return }
                    self.updateAttachToSourceLevels()
                    self.positionPanels()
                    self.orderFrontAllPanels(preserveChildAlpha: true)
                    self.startMouseTrackingIfNeeded()
                    self.updatePassThroughBubble()
                }
            )
        } else if !shouldShow && panelsShown {
            cancelActiveInteractions()
            panelsShown = false
            if genieAnimator.phase == .showing {
                genieAnimator.cancel(panel: panel, childPanels: childPanels)
            }
            stopMouseTracking()
            sourceTracker.stopTracking()
            interactionState.updatePassThroughBubble(nil)
            genieAnimator.animateHide(
                panel: panel,
                childPanels: childPanels,
                trayRect: trayIconRectProvider?(),
                onHidePanels: { [weak self] in
                    self?.orderOutAllPanels()
                }
            )
        } else if shouldShow && genieAnimator.phase == .idle {
            // Skip animated repositioning during an active gesture so layout updates do not jump under the pointer.
            let isDragging = dragStartTopLeft != nil || resizeDragStartTopLeft != nil
            if !isDragging {
                positionPanels(animated: true)
            }
            startMouseTrackingIfNeeded()
            updatePassThroughBubble()
        }
    }

    // MARK: - Panel Attachment & Ordering

    private func attachChildPanels() {
        for child in childPanels where child.parent !== panel {
            panel.addChildWindow(child, ordered: .above)
        }
    }

    private func detachChildPanels() {
        for child in childPanels where child.parent === panel {
            panel.removeChildWindow(child)
        }
    }

    private func orderFrontAllPanels(preserveChildAlpha: Bool = false) {
        attachChildPanels()
        panel.alphaValue = 1.0
        if !preserveChildAlpha {
            childPanels.forEach { $0.alphaValue = 1.0 }
        }
        panel.orderFront(nil)
        if lastAttachToSourceUsesHighLevel == false {
            orderPanelsBelowFrontmostApplication()
        } else {
            panel.orderFrontRegardless()
            for child in childPanels {
                child.order(.above, relativeTo: panel.windowNumber)
            }
        }
    }

    private func orderOutAllPanels() {
        detachChildPanels()
        allPanels.forEach { $0.orderOut(nil) }
    }

    // MARK: - Layout

    private func screenDescriptors() -> [OverlayScreenDescriptor] {
        NSScreen.screens.map {
            OverlayScreenDescriptor(
                id: $0.displayIDString,
                frame: $0.frame,
                visibleFrame: $0.visibleFrame
            )
        }
    }

    private func currentDragScreenAnchor() -> OverlayDragScreenAnchor {
        if resizeDragStartTopLeft != nil {
            return .resizing(
                lockedScreenID: resizeLockedScreen?.id,
                lockedScreenFrame: resizeLockedScreen?.frame ?? panel.frame
            )
        }
        if dragStartTopLeft != nil {
            let size = panel.frame.size
            let candidateFrame: NSRect
            if let topLeft = userDefinedTopLeft {
                candidateFrame = NSRect(
                    x: topLeft.x,
                    y: topLeft.y - size.height,
                    width: size.width,
                    height: size.height
                )
            } else {
                candidateFrame = panel.frame
            }
            return .moving(overlayFrame: candidateFrame)
        }
        return .none
    }

    private func currentScreenDescriptor() -> OverlayScreenDescriptor? {
        if model.overlayStyle.attachToSource, sourceTracker.lastSourceWindowFrame == nil {
            _ = sourceTracker.querySourceAppWindowFrame(model: model)
        }
        return OverlayLayoutEngine.resolveScreen(
            screens: screenDescriptors(),
            attachToSource: model.overlayStyle.attachToSource,
            sourceWindowFrame: sourceTracker.lastSourceWindowFrame,
            targetDisplayID: model.overlayStyle.targetDisplayID,
            dragAnchor: currentDragScreenAnchor(),
            isPanelVisible: panel.isVisible,
            currentPanelFrame: panel.frame,
            mouseLocation: NSEvent.mouseLocation
        )
    }

    private func positionPanels(animated: Bool = false) {
        guard let screen = currentScreenDescriptor() else { return }

        let result = OverlayLayoutEngine.computeLayout(
            OverlayLayoutInput(
                style: model.overlayStyle,
                userDefinedTopLeft: userDefinedTopLeft,
                userDefinedHeight: userDefinedHeight,
                liveResizeWidth: liveResizeWidth,
                sourceWindowFrame: sourceTracker.lastSourceWindowFrame,
                lastAttachedFrame: sourceTracker.lastKnownAttachedFrame,
                screenVisibleFrame: screen.visibleFrame,
                defaultHeight: defaultPanelHeight(),
                minimumHeight: Self.minimumOverlayHeight
            )
        )

        userDefinedTopLeft = result.resolvedUserDefinedTopLeft

        let framesMatch = OverlayLayoutEngine.framesApproximatelyEqual(panel.frame, result.overlayFrame)
            && OverlayLayoutEngine.framesApproximatelyEqual(leftControlsPanel.frame, result.leftControlsFrame)
            && OverlayLayoutEngine.framesApproximatelyEqual(scrollbarPanel.frame, result.scrollbarFrame)

        if !framesMatch {
            if animated {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.2
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    panel.animator().setFrame(result.overlayFrame, display: true)
                    leftControlsPanel.animator().setFrame(result.leftControlsFrame, display: true)
                    scrollbarPanel.animator().setFrame(result.scrollbarFrame, display: true)
                }
            } else {
                panel.setFrame(result.overlayFrame, display: true)
                leftControlsPanel.setFrame(result.leftControlsFrame, display: true)
                scrollbarPanel.setFrame(result.scrollbarFrame, display: true)
            }
        }

        if panelsShown {
            updateMouseTrackingMode(for: NSEvent.mouseLocation)
        }
    }

    private func defaultPanelHeight() -> Double {
        let style = model.overlayStyle

        // Base: committed layer (translated + source + internal spacing)
        let base = style.scaledTranslatedFontSize + style.scaledSourceFontSize + 48.0

        // Default height reserves room for the scrollback history and draft rows.
        let historyExtra = style.scaledTranslatedFontSize
            + style.scaledSourceFontSize
            + 20.0

        let draftExtra = style.scaledTranslatedFontSize + style.scaledSourceFontSize + 18.0

        return min(max(base + historyExtra + draftExtra, 88.0), 280.0)
    }

    // MARK: - Move & Resize Interactions

    private func beginControlDrag() {
        dragStartTopLeft = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
    }

    private func updateControlDrag(with translation: CGSize) {
        guard let dragStartTopLeft else { return }

        if model.overlayStyle.attachToSource {
            userDefinedTopLeft = NSPoint(
                x: dragStartTopLeft.x,
                y: dragStartTopLeft.y + translation.height
            )
        } else {
            userDefinedTopLeft = NSPoint(
                x: dragStartTopLeft.x + translation.width,
                y: dragStartTopLeft.y + translation.height
            )
        }
        positionPanels()
    }

    private func endControlDrag() {
        dragStartTopLeft = nil
    }

    private func beginResizeDrag() {
        resizeLockedScreen = currentScreenDescriptor()
        resizeDragStartWidth = panel.frame.width
        resizeDragStartHeight = panel.frame.height
        resizeDragStartTopLeft = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
    }

    private func updateResizeDrag(with translation: CGSize) {
        guard let resizeDragStartWidth,
              let resizeDragStartHeight,
              let resizeDragStartTopLeft,
              let screen = resizeLockedScreen ?? currentScreenDescriptor() else {
            return
        }

        let visibleFrame = screen.visibleFrame
        guard visibleFrame.width > 0 else { return }

        let style = model.overlayStyle
        if style.attachToSource {
            let minimumHeight = Self.minimumOverlayHeight
            let maximumHeight = max(
                minimumHeight,
                Double(resizeDragStartTopLeft.y - visibleFrame.minY)
            )
            let newHeight = min(
                max(resizeDragStartHeight - Double(translation.height), minimumHeight),
                maximumHeight
            )
            userDefinedTopLeft = NSPoint(x: resizeDragStartTopLeft.x, y: resizeDragStartTopLeft.y)
            userDefinedHeight = newHeight
        } else {
            let resize = OverlayLayoutEngine.computeResize(
                startWidth: resizeDragStartWidth,
                startHeight: resizeDragStartHeight,
                startTopLeft: resizeDragStartTopLeft,
                translation: translation,
                visibleFrame: visibleFrame,
                style: style,
                minimumHeight: Self.minimumOverlayHeight
            )
            liveResizeWidth = resize.width
            pendingResizeWidthRatio = resize.widthRatio
            userDefinedTopLeft = resize.topLeft
            userDefinedHeight = resize.height
        }
        positionPanels()
    }

    private func endResizeDrag() {
        // Persist widthRatio once at drag end to avoid synchronous disk writes on every pointer event.
        if let ratio = pendingResizeWidthRatio, model.overlayStyle.attachToSource == false {
            model.updateOverlayStyle { $0.widthRatio = ratio }
        }
        pendingResizeWidthRatio = nil
        liveResizeWidth = nil
        resizeLockedScreen = nil
        resizeDragStartWidth = nil
        resizeDragStartHeight = nil
        resizeDragStartTopLeft = nil
    }

    private func cancelActiveInteractions() {
        dragStartTopLeft = nil
        liveResizeWidth = nil
        pendingResizeWidthRatio = nil
        resizeLockedScreen = nil
        resizeDragStartWidth = nil
        resizeDragStartHeight = nil
        resizeDragStartTopLeft = nil
    }

    private func resetOverlaySizeToDefault() {
        cancelActiveInteractions()
        userDefinedTopLeft = nil
        userDefinedHeight = nil

        if model.overlayStyle.attachToSource == false {
            model.updateOverlayStyle { style in
                style.widthRatio = OverlayStyle.default.widthRatio
            }
        }

        positionPanels(animated: true)
    }

    // MARK: - Mouse Tracking & Pass-Through Bubble

    private func startMouseTrackingIfNeeded() {
        guard panelsShown else { return }
        let desiredMode = desiredMouseTrackingMode(for: NSEvent.mouseLocation)
        guard mouseTrackingTimer == nil || mouseTrackingMode != desiredMode else { return }
        restartMouseTracking(mode: desiredMode)
    }

    private func restartMouseTracking(mode: MouseTrackingMode) {
        mouseTrackingTimer?.invalidate()
        mouseTrackingMode = mode

        let timer = Timer(timeInterval: mode.interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updatePassThroughBubble()
            }
        }
        mouseTrackingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopMouseTracking() {
        mouseTrackingTimer?.invalidate()
        mouseTrackingTimer = nil
        mouseTrackingMode = .idle
    }

    private func updatePassThroughBubble() {
        guard shouldShowContent else {
            interactionState.updateScrollbarRevealProgress(0.0)
            interactionState.updatePassThroughBubble(nil)
            return
        }

        let mouseLocation = NSEvent.mouseLocation
        updateMouseTrackingMode(for: mouseLocation)
        interactionState.updateScrollbarRevealProgress(
            scrollbarRevealProgress(for: mouseLocation, scrollbarFrame: scrollbarPanel.frame)
        )

        guard model.overlayStyle.clickThrough,
              isInteractiveAssistantReplyMode == false else {
            interactionState.updatePassThroughBubble(nil)
            return
        }

        let overlayFrame = panel.frame
        guard overlayFrame.contains(mouseLocation) else {
            interactionState.updatePassThroughBubble(nil)
            return
        }

        let interactiveFrames = [scrollbarPanel.frame, leftControlsPanel.frame]
        guard interactiveFrames.contains(where: { $0.contains(mouseLocation) }) == false else {
            interactionState.updatePassThroughBubble(nil)
            return
        }

        interactionState.updatePassThroughBubble(
            OverlayPassThroughBubble(
                center: CGPoint(
                    x: mouseLocation.x - overlayFrame.minX,
                    y: overlayFrame.maxY - mouseLocation.y
                ),
                diameter: Self.passThroughBubbleDiameter
            )
        )
    }

    private func updateMouseTrackingMode(for mouseLocation: NSPoint) {
        let desiredMode = desiredMouseTrackingMode(for: mouseLocation)
        guard mouseTrackingTimer == nil || desiredMode != mouseTrackingMode else {
            return
        }

        restartMouseTracking(mode: desiredMode)
    }

    private func desiredMouseTrackingMode(for mouseLocation: NSPoint) -> MouseTrackingMode {
        guard shouldShowContent,
              panelsShown else {
            return .idle
        }

        let trackingBounds = overlayTrackingBounds().insetBy(
            dx: -Self.mouseTrackingActivationPadding,
            dy: -Self.mouseTrackingActivationPadding
        )
        return trackingBounds.contains(mouseLocation) ? .active : .idle
    }

    private func overlayTrackingBounds() -> NSRect {
        let trackedFrames = allPanels.map(\.frame)

        guard var trackingBounds = trackedFrames.first else {
            return .zero
        }

        for frame in trackedFrames.dropFirst() {
            trackingBounds = trackingBounds.union(frame)
        }

        return trackingBounds
    }

    private func scrollbarRevealProgress(for mouseLocation: NSPoint, scrollbarFrame: NSRect) -> CGFloat {
        let distance = distance(from: mouseLocation, to: scrollbarFrame)
        guard distance < Self.scrollbarRevealDistance else { return 0.0 }
        return 1.0 - (distance / Self.scrollbarRevealDistance)
    }

    private func distance(from point: NSPoint, to rect: NSRect) -> CGFloat {
        let dx: CGFloat
        if point.x < rect.minX {
            dx = rect.minX - point.x
        } else if point.x > rect.maxX {
            dx = point.x - rect.maxX
        } else {
            dx = 0.0
        }

        let dy: CGFloat
        if point.y < rect.minY {
            dy = rect.minY - point.y
        } else if point.y > rect.maxY {
            dy = point.y - rect.maxY
        } else {
            dy = 0.0
        }

        return sqrt((dx * dx) + (dy * dy))
    }

    // MARK: - Attach to Source

    private func scheduleAttachToSourceRefresh() {
        attachToSourceRefreshTask?.cancel()
        attachToSourceRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }

            refreshAttachToSourcePresentation(animated: genieAnimator.phase == .idle)

            do {
                try await Task.sleep(nanoseconds: Self.attachToSourceRefreshDelayNanoseconds)
            } catch {
                return
            }

            guard !Task.isCancelled else { return }
            refreshAttachToSourcePresentation(animated: genieAnimator.phase == .idle)
        }
    }

    private func refreshAttachToSourcePresentation(animated: Bool) {
        let presentationChanged = updateAttachToSourceLevels()
        guard panelsShown, genieAnimator.phase == .idle else {
            return
        }

        positionPanels(animated: animated && !presentationChanged)
    }

    @discardableResult
    private func updateAttachToSourceLevels() -> Bool {
        if model.overlayStyle.attachToSource {
            _ = sourceTracker.querySourceAppWindowFrame(model: model)
        }
        let useHighLevel = !model.overlayStyle.attachToSource || sourceTracker.isSourceAppFrontmost(model: model)
        let presentationChanged = lastAttachToSourceUsesHighLevel != useHighLevel
        let contentLevel: NSWindow.Level = useHighLevel ? .screenSaver : .normal
        let controlLevel: NSWindow.Level = useHighLevel
            ? NSWindow.Level(rawValue: contentLevel.rawValue + 1)
            : .normal

        // Setting isFloatingPanel resets level to .floating in AppKit, so assign levels afterward.
        panel.isFloatingPanel = useHighLevel
        panel.level = contentLevel
        for child in childPanels {
            child.isFloatingPanel = useHighLevel
            child.level = controlLevel
        }

        if panelsShown, genieAnimator.phase == .idle, presentationChanged {
            if useHighLevel == false {
                orderPanelsBelowFrontmostApplication()
            } else {
                attachChildPanels()
                panel.orderFrontRegardless()
                for child in childPanels {
                    child.order(.above, relativeTo: panel.windowNumber)
                }
            }
        }

        lastAttachToSourceUsesHighLevel = useHighLevel

        if model.overlayStyle.attachToSource && panelsShown {
            if genieAnimator.phase == .idle {
                sourceTracker.startTracking(model: model) { [weak self] in
                    guard let self, self.genieAnimator.phase == .idle else { return }
                    self.positionPanels(animated: true)
                }
            }
        } else {
            sourceTracker.stopTracking(clearLastKnown: model.overlayStyle.attachToSource == false)
        }

        return presentationChanged
    }

    private func orderPanelsBelowFrontmostApplication() {
        guard let frontmostWindowNumber = sourceTracker.frontmostApplicationWindowNumber() else {
            return
        }

        attachChildPanels()
        panel.order(.below, relativeTo: frontmostWindowNumber)
        for child in childPanels {
            child.order(.above, relativeTo: panel.windowNumber)
        }
    }
}

// MARK: - Panel

private final class OverlayPanel: NSPanel {
    var allowsKeyFocus = false
    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }
}

private extension OverlayWindowController {
    static let minimumOverlayHeight: Double = Double(OverlayControlsLayout.minimumOverlayHeight)
    static let attachToSourceRefreshDelayNanoseconds: UInt64 = 120_000_000
    static let mouseTrackingActivationPadding: CGFloat = 96
    static let passThroughBubbleDiameter: CGFloat = 118
    static let scrollbarRevealDistance: CGFloat = 42
    static let panelCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,
        .canJoinAllApplications,
        .fullScreenAuxiliary,
        .ignoresCycle,
        .stationary
    ]
}

private extension NSScreen {
    var displayIDString: String? {
        guard let screenNumber = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }

        return screenNumber.stringValue
    }
}
