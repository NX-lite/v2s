import Combine
import Foundation
import AppKit
import os.log
import Speech
import SwiftUI
import Translation

private extension Logger {
    static let session = Logger(subsystem: "com.franklioxygen.v2s", category: "session")
}

/// A recognition failure that arrived while its own source was still starting, folded
/// back into that source's startup failure. The message is already localized by the
/// session that produced it.
private struct SessionStartupFailure: Error, AppLocalizableError {
    let message: String

    func localizedDescription(languageID: String) -> String {
        message
    }
}

private enum AppBuildInfo {
    static let marketingVersion = "0.3.43"
    static let buildNumber = "47"
    static let repositoryURLString = "https://github.com/NX-lite/v2s"
    static let repositoryURL = URL(string: repositoryURLString)
}

@MainActor
final class AppModel: ObservableObject {
    private let settingsStore: SettingsStore
    private let sourceCatalogService: any SourceCatalogLoading
    private let nativeRealtimeSessionCoordinator: NativeRealtimeSessionCoordinator
    let assistant: AssistantCoordinator
    let correction: RealtimeCorrectionCoordinator
    private var assistantSettingsCancellable: AnyCancellable?
    private var assistantPresentationCancellable: AnyCancellable?
    private var correctionSettingsCancellable: AnyCancellable?
    private var previousCorrectionSettings: CorrectionSettings
    private let translationCoordinator = TranslationCoordinator()
    private let glossaryService = GlossaryService()
    private let speedMonitor = SpeedMonitor()
    private var liveTranscriptionSession: LiveTranscriptionSession?
    private var liveTranscriptionSessions: [LiveTranscriptionSession] = []
    private var liveTranscriptionSessionsBySourceID: [String: LiveTranscriptionSession] = [:]
    private var correctionSessionIsActive = false
    private var sessionLifecycleGeneration: Int = 0
    private var nativeRealtimeDisclosureAcknowledgedForNextSession = false
    private var nativeRealtimeInputsBySourceID: [String: RealtimePCM16AudioInput] = [:]
    private var nativeRealtimeCaptureContextsBySourceID: [String: NativeRealtimeCaptureContext] = [:]
    private var nativeRealtimeCaptureRegistrationsBySourceID: [String: RealtimeCaptureRegistration] = [:]
    private var nativeRealtimeReadyIdentitiesBySourceID: [String: RealtimeSourceReadyIdentity] = [:]
    private var nativeAcceptedCaptionBindingsByID: [UUID: NativeAcceptedCaptionBinding] = [:]
    private var nativeAcceptedCaptionIDsBySourceID: [String: [UUID]] = [:]
    private var nativePendingCaptionTransferIDsBySourceID: [String: [UUID]] = [:]
    private var nativeCaptionTransferTasksByID: [UUID: Task<Void, Never>] = [:]
    private var nativeRealtimeRevokingSourceIDs = Set<String>()
    private var nativeRealtimeSourceStartupGenerations: [String: Int] = [:]
    private var nativeRealtimeStartupTask: Task<[NativeRealtimeStartedSource], Never>?
    private var nativeRealtimeStartupGeneration: Int = 0
    private var nativeRealtimeSettingsGeneration: Int = 0
    #if DEBUG
    private var nativeRegistrationGateForTesting: NativeRegistrationGateForTesting?
    #endif
    // Sources whose capture actually started. A multi-source session tolerates inputs
    // that fail to open, so this can be a subset of `selectedSources` while running.
    private var activeSources: [InputSource] = []
    private var captionDisplayTask: Task<Void, Never>?
    private var captionTranslationTasks: [UUID: Task<Void, Never>] = [:]
    private var captionRefreshTask: Task<Void, Never>?
    private var pendingCaptions: [QueuedCaption] = []
    private var readyCaptionTranslations: [UUID: String] = [:]
    private var captionTranslationWaiters: [UUID: [UUID: CheckedContinuation<String?, Never>]] = [:]
    private var displayedCaption: QueuedCaption?
    private var isBootstrapping = true
    private var usesSystemInterfaceLanguage = true
    private var draftTranslationTask: Task<Void, Never>?
    private var draftClearTask: Task<Void, Never>?
    private var committedCaptionArchiveTask: Task<Void, Never>?
    private var languageResourcePreparationTask: Task<Void, Never>?
    private var languageCatalogRefreshTask: Task<Void, Never>?
    private var isRefreshingLanguageCatalogs = false
    private var activeDraftSourceLanguageID: String?
    private var activeDraftTargetLanguageID: String?
    private var lastDraftSourceID: String?
    private var lastDraftStablePrefix = ""
    private var lastDraftTranslationSource = ""
    private var lastDraftTranslationPromotionID: UUID?
    private var draftTranslationGeneration: Int = 0
    private var draftClearGeneration: Int = 0
    private var displayedCaptionLastVisualUpdateAt = Date.distantPast
    private var displayedCaptionLastVisualUpdateWasLateTranslation = false
    // Committed translation per caption; late translations may only replace
    // displayed text that still matches what this pipeline committed.
    private var translationRevisions: [UUID: String] = [:]
    private var submittedCorrectionSourceIDsByCaptionID: [UUID: String] = [:]
    private var correctedCaptionIDs: Set<UUID> = []
    private var sourceCorrectionAudioPolicyEpochs: [String: Int] = [:]
    private var providerAudioTransitionGeneration: Int = 0
    private var providerAudioTransitionTokensBySourceID: [String: Int] = [:]
    #if DEBUG
    private var providerAudioTransitionResetPauseBudgetForTesting = 0
    private var pausedProviderAudioTransitionResetsForTesting: [Int: CheckedContinuation<Void, Never>] = [:]
    private var sessionResourcePreparationOperationForTesting: (@MainActor () async -> Void)?
    private var liveTranscriptionSessionFactoryForTesting: (@MainActor () -> LiveTranscriptionSession)?
    private var correctionResultReceiptCountForTestingStorage = 0
    private var acceptedFinalDeliveryCountForTestingStorage = 0
    private var captionTranslationPauseForTesting: (@MainActor () async -> Void)?
    private var captionQueueInitialWritePauseForTesting: (@MainActor () async -> Void)?
    private var translationOperationForTesting: (@MainActor (String, String, String) async throws -> String?)?
    private var nativeSourceReadyPauseForTesting: (@MainActor () async -> Void)?
    private var nativeSourceReadyTasksForTesting: [String: Task<Void, Never>] = [:]
    private var nativeCaptionTransferPauseForTesting: (@MainActor () async -> Void)?
    #endif
    private var recentRecognizedCaptionTexts: [RecentRecognizedCaption] = []
    private var recentArchivedCaptionsBySourceID: [String: RecentArchivedCaption] = [:]
    private var finalizedDraftPromotionIDs: [(id: UUID, time: Date)] = []
    private var transcriptInputLanguageID: String?
    private var transcriptOutputLanguageID: String?
    private var statusDescriptor: StatusDescriptor = .ready
    @Published private(set) var applicationSources: [InputSource] = []
    @Published private(set) var microphoneSources: [InputSource] = []
    @Published private(set) var sessionState: SessionState = .idle
    @Published private(set) var statusMessage = ""
    @Published private(set) var nativeRealtimeSourceStatuses: [String: String] = [:]
    @Published private(set) var overlayState: OverlayPreviewState?
    @Published private(set) var languageResourceStatuses: [LanguageResourceStatus] = []
    @Published private(set) var speechLanguageOptions = LanguageCatalog.speechInput
    /// Speech languages this Mac can recognize without sending audio to Apple.
    @Published private(set) var onDeviceSpeechLanguageIDs: Set<String> = []
    @Published private(set) var translationLanguageOptions = LanguageCatalog.common
    @Published private(set) var translationHostConfiguration: TranslationSession.Configuration?
    @Published private(set) var transcriptEntries: [TranscriptEntry] = []
    @Published private(set) var transcriptGeneration: Int = 0
    @Published var isOverlayVisible = false
    @Published private(set) var overlayHistoryVisibleCount = 0
    @Published private(set) var overlayHistoryScrollOffset = 0

    @Published var selectedSourceID: String? {
        didSet {
            persistSettings()
            syncOverlayPreviewIfNeeded()
        }
    }

    @Published var selectedSourceIDs: Set<String> {
        didSet {
            let primarySourceID = preferredPrimarySourceID(for: selectedSourceIDs)
            if selectedSourceID != primarySourceID {
                selectedSourceID = primarySourceID
            }
            persistSettings()
            syncOverlayPreviewIfNeeded()
        }
    }

    @Published var inputLanguageID: String {
        didSet {
            persistSettings()
            syncOverlayPreviewIfNeeded()
            if isRefreshingLanguageCatalogs == false {
                scheduleSelectedLanguageResourcePreparation(openSystemSettingsIfNeeded: true)
            }
        }
    }

    @Published var sourceLanguageOverrides: [String: String] {
        didSet {
            persistSettings()
            syncOverlayPreviewIfNeeded()
            if sessionState != .running, isRefreshingLanguageCatalogs == false {
                scheduleSelectedLanguageResourcePreparation(openSystemSettingsIfNeeded: true)
            }
        }
    }

    @Published var sourceOutputLanguageOverrides: [String: String] {
        didSet {
            persistSettings()
            syncOverlayPreviewIfNeeded()
            if sessionState != .running, isRefreshingLanguageCatalogs == false {
                scheduleSelectedLanguageResourcePreparation(openSystemSettingsIfNeeded: true)
            }
        }
    }

    @Published var outputLanguageID: String {
        didSet {
            persistSettings()
            syncOverlayPreviewIfNeeded()
            if isRefreshingLanguageCatalogs == false {
                scheduleSelectedLanguageResourcePreparation(
                    refreshTranslations: liveTranscriptionSession != nil,
                    openSystemSettingsIfNeeded: true
                )
            }
        }
    }

    @Published var interfaceLanguageID: String {
        didSet {
            guard oldValue != interfaceLanguageID else { return }
            usesSystemInterfaceLanguage = false
            persistSettings()
            AppLocalization.updateEmbeddedBundleLocalizationLanguageID(resolvedInterfaceLanguageID)
            relocalizeInterface(from: oldValue)
        }
    }

    @Published var overlayStyle: OverlayStyle {
        didSet {
            persistSettings()
        }
    }

    @Published var subtitleMode: SubtitleMode {
        didSet {
            persistSettings()
        }
    }

    @Published var subtitleDisplayMode: SubtitleDisplayMode {
        didSet {
            guard oldValue != subtitleDisplayMode else { return }
            persistSettings()
            handleSubtitleDisplayModeChange()
        }
    }

    @Published var glossary: [String: String] {
        didSet {
            persistSettings()
        }
    }

    @Published var nativeRealtimeSettings: NativeRealtimeSettings {
        didSet {
            guard oldValue != nativeRealtimeSettings else { return }
            persistSettings()
            nativeRealtimeSettingsGeneration &+= 1
            // A disclosure acknowledgement describes the configuration the user
            // just reviewed. Do not carry it across any native configuration edit
            // while the app is idle or a session is still preparing.
            nativeRealtimeDisclosureAcknowledgedForNextSession = false
            nativeRealtimeSettingsDidChange(oldValue)
        }
    }

    init(
        settingsStore: SettingsStore,
        sourceCatalogService: any SourceCatalogLoading,
        assistant: AssistantCoordinator? = nil,
        correction: RealtimeCorrectionCoordinator? = nil,
        nativeRealtimeSessionCoordinator: NativeRealtimeSessionCoordinator? = nil,
        refreshLanguageCatalogs: Bool = true
    ) {
        let settings = settingsStore.load()
        self.settingsStore = settingsStore
        self.sourceCatalogService = sourceCatalogService
        self.assistant = assistant ?? AssistantCoordinator(settings: settings.assistant)
        self.correction = correction ?? RealtimeCorrectionCoordinator(settings: settings.correction)
        self.nativeRealtimeSessionCoordinator = nativeRealtimeSessionCoordinator
            ?? NativeRealtimeSessionCoordinator()
        self.previousCorrectionSettings = self.correction.settings

        self.selectedSourceID = settings.selectedSourceID
        var initialSelectedSourceIDs = Set(settings.selectedSourceIDs)
        if initialSelectedSourceIDs.isEmpty, let selectedSourceID = settings.selectedSourceID {
            initialSelectedSourceIDs = [selectedSourceID]
        }
        self.selectedSourceIDs = initialSelectedSourceIDs
        self.sourceLanguageOverrides = settings.sourceLanguageOverrides
        self.sourceOutputLanguageOverrides = settings.sourceOutputLanguageOverrides
        self.inputLanguageID = settings.inputLanguageID
        self.outputLanguageID = settings.outputLanguageID
        self.usesSystemInterfaceLanguage = settings.interfaceLanguageID == nil
        self.interfaceLanguageID = LanguageCatalog.preferredInterfaceLanguageID(
            storedIdentifier: settings.interfaceLanguageID
        )
        let normalizedOverlayStyle = AppModel.normalizedOverlayStyle(settings.overlayStyle)
        self.overlayStyle = normalizedOverlayStyle
        self.subtitleMode = settings.subtitleMode
        self.subtitleDisplayMode = settings.subtitleDisplayMode
        self.glossary = settings.glossary
        self.nativeRealtimeSettings = settings.nativeRealtime
        self.translationHostConfiguration = nil
        AppLocalization.updateEmbeddedBundleLocalizationLanguageID(self.interfaceLanguageID)

        translationCoordinator.onConfigurationChange = { [weak self] configuration in
            self?.translationHostConfiguration = configuration
        }
        translationCoordinator.localeIdentifierForLanguageID = { [weak self] languageID in
            self?.translationLocaleIdentifier(for: languageID)
                ?? LanguageCatalog.translationLocaleIdentifier(for: languageID)
        }
        self.correction.onResult = { [weak self] result in
            self?.applyCorrectionResult(result)
        }

        isBootstrapping = false
        applyStatusMessage()
        if normalizedOverlayStyle != settings.overlayStyle {
            persistSettings()
        }
        refreshSources()
        if refreshLanguageCatalogs {
            refreshSupportedLanguageOptions()
        }

        assistantSettingsCancellable = self.assistant.$settings
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] assistantSettings in
                self?.persistSettings(assistantSettings: assistantSettings)
            }

        correctionSettingsCancellable = self.correction.$settings
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] correctionSettings in
                self?.correctionSettingsDidChange(correctionSettings)
            }

        assistantPresentationCancellable = Publishers.CombineLatest(
            self.assistant.$overlayMode,
            self.assistant.$replies
        )
            .sink { [weak self] overlayMode, replies in
                self?.synchronizeAssistantOverlayPresentation(
                    overlayMode: overlayMode,
                    replies: replies
                )
            }
    }

    isolated deinit {
        nativeRealtimeStartupTask?.cancel()
        for task in nativeCaptionTransferTasksByID.values { task.cancel() }
        nativeCaptionTransferTasksByID.removeAll()
        for binding in nativeAcceptedCaptionBindingsByID.values { binding.nativeCorrectionTask?.cancel() }
        captionRefreshTask?.cancel()
        for input in nativeRealtimeInputsBySourceID.values {
            input.finish(error: .sourceSuperseded)
        }
        let nativeCoordinator = nativeRealtimeSessionCoordinator
        Task { await nativeCoordinator.stop() }
        correction.onResult = nil
        if correctionSessionIsActive {
            correction.endSession()
        }
        for session in liveTranscriptionSessionsBySourceID.values {
            session.setCorrectionAudioCaptureEnabled(false)
        }
    }

    convenience init() {
        self.init(
            settingsStore: SettingsStore(),
            sourceCatalogService: SourceCatalogService()
        )
    }

    var allSources: [InputSource] {
        applicationSources + microphoneSources
    }

    var selectedSource: InputSource? {
        allSources.first(where: { $0.id == selectedSourceID })
    }

    var selectedSources: [InputSource] {
        let selectedSourceIDs = self.selectedSourceIDs
        guard selectedSourceIDs.isEmpty == false else {
            return selectedSource.map { [$0] } ?? []
        }

        return allSources.filter { selectedSourceIDs.contains($0.id) }
    }

    var selectedSourceDisplayName: String {
        sourceDisplayName(for: selectedSources)
    }

    /// Name for the sources that are actually capturing, falling back to the selection
    /// while no session is running. Status text uses this so a session that started
    /// with only some of the selected inputs does not claim to be using all of them.
    private var activeSourceDisplayName: String {
        activeSources.isEmpty ? selectedSourceDisplayName : sourceDisplayName(for: activeSources)
    }

    private func sourceDisplayName(for sources: [InputSource]) -> String {
        switch sources.count {
        case 0:
            return localized(.selectedSource)
        case 1:
            return sources[0].name
        default:
            if sources.count == allSources.count, allSources.isEmpty == false {
                return localized(.allSources)
            }
            return AppLocalization.multipleSourcesText(
                count: sources.count,
                languageID: resolvedInterfaceLanguageID
            )
        }
    }

    func languageID(for source: InputSource) -> String {
        sourceLanguageOverrides[source.id] ?? inputLanguageID
    }

    func languageOverrideID(for source: InputSource) -> String? {
        sourceLanguageOverrides[source.id]
    }

    func setLanguageID(_ languageID: String, for source: InputSource) {
        var overrides = sourceLanguageOverrides
        let normalizedLanguageID = supportedSpeechInputLanguageID(languageID)
        if normalizedLanguageID == inputLanguageID {
            overrides.removeValue(forKey: source.id)
        } else {
            overrides[source.id] = normalizedLanguageID
        }
        sourceLanguageOverrides = overrides
    }

    func setLanguageOverrideID(_ languageID: String?, for source: InputSource) {
        guard let languageID else {
            var overrides = sourceLanguageOverrides
            overrides.removeValue(forKey: source.id)
            sourceLanguageOverrides = overrides
            return
        }

        setLanguageID(languageID, for: source)
    }

    func outputLanguageIDForSource(_ source: InputSource) -> String {
        sourceOutputLanguageOverrides[source.id] ?? outputLanguageID
    }

    func outputLanguageOverrideID(for source: InputSource) -> String? {
        sourceOutputLanguageOverrides[source.id]
    }

    func setOutputLanguageID(_ languageID: String, for source: InputSource) {
        var overrides = sourceOutputLanguageOverrides
        if languageID == outputLanguageID {
            overrides.removeValue(forKey: source.id)
        } else {
            overrides[source.id] = languageID
        }
        sourceOutputLanguageOverrides = overrides
    }

    func setOutputLanguageOverrideID(_ languageID: String?, for source: InputSource) {
        guard let languageID else {
            var overrides = sourceOutputLanguageOverrides
            overrides.removeValue(forKey: source.id)
            sourceOutputLanguageOverrides = overrides
            return
        }

        setOutputLanguageID(languageID, for: source)
    }

    func isCorrectionEnabled(for source: InputSource) -> Bool {
        correction.settings.isEnabled(for: source.id)
    }

    func setCorrectionEnabled(_ isEnabled: Bool, for source: InputSource) {
        var settings = correction.settings
        var disabledSourceIDs = Set(settings.disabledSourceIDs)
        if isEnabled {
            disabledSourceIDs.remove(source.id)
        } else {
            disabledSourceIDs.insert(source.id)
        }
        settings.disabledSourceIDs = Array(disabledSourceIDs)
        correction.settings = settings
    }

    func isCorrectionContextIsolated(for source: InputSource) -> Bool {
        correction.settings.usesIsolatedContext(for: source.id)
    }

    func setCorrectionContextIsolated(_ isIsolated: Bool, for source: InputSource) {
        var settings = correction.settings
        var isolatedSourceIDs = Set(settings.isolatedContextSourceIDs)
        if isIsolated {
            isolatedSourceIDs.insert(source.id)
        } else {
            isolatedSourceIDs.remove(source.id)
        }
        settings.isolatedContextSourceIDs = Array(isolatedSourceIDs)
        correction.settings = settings
    }

    var sessionButtonTitle: String {
        if sessionState == .running {
            return localized(.stop)
        }

        if isPreparingSelectedLanguageResources {
            return localized(.wait)
        }

        if hasBlockingLanguageResourceStatuses {
            return localized(.pleaseDownloadLanguageResource)
        }

        return localized(.start)
    }

    var sessionButtonSymbolName: String {
        sessionState == .running ? "stop.fill" : "play.fill"
    }

    var showsSessionWaitIndicator: Bool {
        sessionState != .running && isPreparingSelectedLanguageResources
    }

    var isSessionButtonDisabled: Bool {
        if sessionState == .running {
            return false
        }

        return selectedSources.isEmpty
            || isPreparingSelectedLanguageResources
            || hasBlockingLanguageResourceStatuses
    }

    var sessionBadgeText: String {
        sessionState.displayName(in: resolvedInterfaceLanguageID)
    }

    var isLanguagePairLocked: Bool {
        sessionState == .running
    }

    var resolvedInterfaceLanguageID: String {
        LanguageCatalog.preferredInterfaceLanguageID(storedIdentifier: interfaceLanguageID)
    }

    var interfaceLocale: Locale {
        AppLocalization.locale(for: resolvedInterfaceLanguageID)
    }

    var appVersionDisplayText: String {
        "v\(AppBuildInfo.marketingVersion)"
    }

    var appRepositoryURL: URL? {
        AppBuildInfo.repositoryURL
    }

    var showsOriginalSubtitle: Bool {
        subtitleDisplayMode.showsOriginalSubtitle
    }

    var showsTranslatedSubtitle: Bool {
        subtitleDisplayMode.showsTranslatedSubtitle
    }

    func localized(_ key: AppTextKey, _ arguments: CVarArg...) -> String {
        AppLocalization.formattedString(key, languageID: resolvedInterfaceLanguageID, arguments: arguments)
    }

    private var listeningPlaceholderText: String {
        localized(.listening)
    }

    private var captureStoppedText: String {
        localized(.captureStopped)
    }

    private var unableToStartText: String {
        localized(.unableToStart)
    }

    private var previewInputSource: InputSource {
        InputSource(
            id: InputSource.preview.id,
            name: localized(.previewSource),
            detail: InputSource.preview.detail,
            category: InputSource.preview.category
        )
    }

    private func localizedErrorDescription(_ error: Error) -> String {
        AppLocalization.localizedErrorDescription(error, languageID: resolvedInterfaceLanguageID)
    }

    private func setStatus(_ descriptor: StatusDescriptor) {
        guard statusDescriptor != descriptor else {
            return
        }

        statusDescriptor = descriptor
        applyStatusMessage()
    }

    private func applyStatusMessage() {
        let message: String

        switch statusDescriptor {
        case .ready:
            message = localized(.ready)
        case .noInputSourcesDetected:
            message = localized(.noSourcesDetected) + "."
        case .running(let sourceName):
            message = localized(.runningOnFormat, sourceName)
        case .chooseInputSourceBeforeStarting:
            message = localized(.chooseInputSourceBeforeStarting)
        case .checkingLanguageResources:
            message = localized(.checkingLanguageResources)
        case .downloadLanguageResourcesInSystemSettings:
            message = localized(.downloadRequiredLanguageResourcesSystemSettings)
        case .preparing(let sourceName):
            message = localized(.preparingSourceFormat, sourceName)
        case .showingOverlayPreview:
            message = localized(.showingOverlayPreview)
        case .custom(let customMessage):
            message = customMessage
        }

        guard statusMessage != message else {
            return
        }

        statusMessage = message
    }

    private func relocalizeInterface(from oldLanguageID: String) {
        applyStatusMessage()
        relocalizeOverlaySentinelTexts(from: oldLanguageID)

        if liveTranscriptionSession == nil,
           sessionState != .error,
           isOverlayVisible {
            syncOverlayPreviewIfNeeded()
        }

        if languageResourcePreparationTask == nil, languageResourceStatuses.isEmpty == false {
            scheduleSelectedLanguageResourcePreparation(openSystemSettingsIfNeeded: false)
        }
    }

    private func relocalizeOverlaySentinelTexts(from oldLanguageID: String) {
        guard var overlayState else { return }

        let oldListening = AppLocalization.string(.listening, languageID: oldLanguageID)
        let oldCaptureStopped = AppLocalization.string(.captureStopped, languageID: oldLanguageID)
        let oldUnableToStart = AppLocalization.string(.unableToStart, languageID: oldLanguageID)

        if overlayState.translatedText == oldListening {
            overlayState.translatedText = listeningPlaceholderText
        } else if overlayState.translatedText == oldCaptureStopped {
            overlayState.translatedText = captureStoppedText
        } else if overlayState.translatedText == oldUnableToStart {
            overlayState.translatedText = unableToStartText
        }

        self.overlayState = overlayState
    }

    func refreshSources() {
        let snapshot = sourceCatalogService.loadSnapshot()
        if applicationSources != snapshot.applications {
            applicationSources = snapshot.applications
        }
        if microphoneSources != snapshot.microphones {
            microphoneSources = snapshot.microphones
        }

        let availableSources = snapshot.applications + snapshot.microphones
        let availableSourceIDs = Set(availableSources.map(\.id))
        let retainedSelectedSourceIDs = selectedSourceIDs.intersection(availableSourceIDs)

        if retainedSelectedSourceIDs != selectedSourceIDs {
            selectedSourceIDs = retainedSelectedSourceIDs
        }

        if selectedSourceIDs.isEmpty, let firstSourceID = availableSources.first?.id {
            selectedSourceIDs = [firstSourceID]
        }

        let primarySourceID = preferredPrimarySourceID(for: selectedSourceIDs)
        if selectedSourceID != primarySourceID {
            selectedSourceID = primarySourceID
        }

        if sessionState == .running {
            setStatus(.running(sourceName: activeSourceDisplayName))
        } else {
            setStatus(availableSources.isEmpty ? .noInputSourcesDetected : .ready)
        }
    }

    func toggleSession() {
        if sessionState == .running {
            stopSession()
        } else {
            Task {
                await startSession()
            }
        }
    }

    func startSession() async {
        let nativeRealtimeDisclosureAuthorized = nativeRealtimeDisclosureAcknowledgedForNextSession
        let nativeRealtimeDisclosureSettingsGeneration = nativeRealtimeSettingsGeneration
        nativeRealtimeDisclosureAcknowledgedForNextSession = false
        nativeRealtimeSourceStatuses.removeAll()
        nativeRealtimeRevokingSourceIDs.removeAll()
        nativeRealtimeSourceStartupGenerations.removeAll()
        sessionLifecycleGeneration &+= 1
        let lifecycleGeneration = sessionLifecycleGeneration
        assistant.resetForNewSession()
        // Finish releasing any earlier capture resources before opening replacements.
        endCorrectionSessionAndClearLiveAudio()
        await nativeRealtimeSessionCoordinator.stop()
        await stopLiveTranscriptionSessionsAndWait()
        guard sessionLifecycleGeneration == lifecycleGeneration else {
            return
        }
        refreshSources()

        let selectedSources = self.selectedSources
        guard selectedSources.isEmpty == false else {
            invalidateSessionLifecycleGeneration(ifCurrent: lifecycleGeneration)
            sessionState = .error
            setStatus(.chooseInputSourceBeforeStarting)
            isOverlayVisible = false
            overlayState = nil
            overlayHistoryScrollOffset = 0
            return
        }
        let selectedSourceName = selectedSourceDisplayName

        resetLiveTextPipeline()
        setStatus(.checkingLanguageResources)
        await awaitSelectedLanguageResourcePreparationIfNeeded()
        guard sessionLifecycleGeneration == lifecycleGeneration else {
            return
        }
        guard hasBlockingLanguageResourceStatuses == false else {
            invalidateSessionLifecycleGeneration(ifCurrent: lifecycleGeneration)
            setStatus(.downloadLanguageResourcesInSystemSettings)
            return
        }
        beginCorrectionSession()

        let previousTranscriptEntries = transcriptEntries
        let previousTranscriptInputLanguageID = transcriptInputLanguageID
        let previousTranscriptOutputLanguageID = transcriptOutputLanguageID
        let selectedTranscriptLanguages = transcriptLanguageIDs(for: selectedSources)
        resetTranscript(
            sourceLanguageID: selectedTranscriptLanguages.source,
            targetLanguageID: selectedTranscriptLanguages.target
        )

        isOverlayVisible = true
        overlayState = OverlayPreviewState(
            translatedText: listeningPlaceholderText,
            sourceText: localized(.waitingForAudioFromFormat, selectedSourceName),
            sourceName: selectedSourceName
        )
        overlayHistoryScrollOffset = 0
        setStatus(.preparing(sourceName: selectedSourceName))

        let config = ModeConfig.config(for: subtitleMode)
        let recognitionHints = recognitionContextualStrings()
        var startedSessions: [LiveTranscriptionSession] = []
        var startedSources: [InputSource] = []
        var startupFailures: [Error] = []
        // Every source can raise one, and several can land in the window between two
        // startup attempts, so they accumulate rather than overwrite each other.
        var fatalSessionErrors: [(message: String, sessionID: ObjectIdentifier, sourceName: String)] = []
        var isStartingSession = true

        for source in selectedSources {
            let sourceLanguageID = languageID(for: source)
            let targetLanguageID = outputLanguageIDForSource(source)
            let session = makeLiveTranscriptionSession()
            // Identity only. Capturing the session in the handler it is about to own
            // would retain it for the session's own lifetime.
            let sessionID = ObjectIdentifier(session)

            let secondaryLocaleIdentifier = sourceLanguageID != targetLanguageID
                ? speechLocaleIdentifier(for: targetLanguageID)
                : nil
            let secondaryLanguageID = sourceLanguageID != targetLanguageID
                ? targetLanguageID
                : nil

            do {
                try await session.start(
                    source: source,
                    localeIdentifier: speechLocaleIdentifier(for: sourceLanguageID),
                    interfaceLanguageID: resolvedInterfaceLanguageID,
                    modeConfig: config,
                    contextualStrings: recognitionHints,
                    primaryLanguageID: sourceLanguageID,
                    secondaryLocaleIdentifier: secondaryLocaleIdentifier,
                    secondaryLanguageID: secondaryLanguageID,
                    transcriptHandler: { [weak self] sentence in
                        guard self?.sessionLifecycleGeneration == lifecycleGeneration else { return }
                        let effectiveSourceLanguageID = sentence.detectedLanguageID ?? sourceLanguageID
                        self?.enqueueRecognizedSentence(
                            sentence,
                            source: source,
                            sourceLanguageID: effectiveSourceLanguageID,
                            targetLanguageID: targetLanguageID
                        )
                    },
                    partialHandler: { [weak self] draft in
                        guard self?.sessionLifecycleGeneration == lifecycleGeneration else { return }
                        let effectiveSourceLanguageID = draft?.detectedLanguageID ?? sourceLanguageID
                        self?.handlePartialDraft(
                            draft,
                            source: source,
                            sourceLanguageID: effectiveSourceLanguageID,
                            targetLanguageID: targetLanguageID
                        )
                    },
                    errorHandler: { [weak self] message in
                        guard self?.sessionLifecycleGeneration == lifecycleGeneration else { return }
                        self?.sessionState = .error
                        self?.setStatus(.custom(message))
                        self?.overlayState = OverlayPreviewState(
                            translatedText: self?.captureStoppedText ?? "",
                            sourceText: message,
                            sourceName: source.name
                        )
                    },
                    fatalErrorHandler: { [weak self] message in
                        guard let self else { return }
                        guard sessionLifecycleGeneration == lifecycleGeneration else { return }
                        // While startSession() owns the state machine it decides what a
                        // fatal error means: a source that never finished starting is
                        // only that source's failure, not the whole session's. Recording
                        // the origin lets it tell those apart. Afterwards the failure is
                        // live and ends the session immediately.
                        guard isStartingSession else {
                            self.handleFatalSessionError(message, sourceName: source.name)
                            return
                        }
                        fatalSessionErrors.append((message, sessionID, source.name))
                    }
                )

                guard sessionLifecycleGeneration == lifecycleGeneration else {
                    await stopStaleSessionStart(
                        sessions: startedSessions + [session],
                        sources: startedSources + [source]
                    )
                    return
                }

                registerCorrectionAudioControl(session, sourceID: source.id)
                startedSessions.append(session)
                startedSources.append(source)
            } catch {
                // A multi-source session is usable as long as at least one input starts.
                // Release any resources staged by this source and continue trying the
                // remaining selections instead of turning a partial failure into a
                // global "Unable to start" state.
                await session.stopAndWait()
                guard sessionLifecycleGeneration == lifecycleGeneration else {
                    await stopStaleSessionStart(
                        sessions: startedSessions,
                        sources: startedSources
                    )
                    return
                }
                startupFailures.append(error)
            }

            // Recognition tasks can fail fatally while this iteration is suspended, on
            // either the success or the failure path, and more than one can land here.
            let pendingFatalErrors = fatalSessionErrors
            fatalSessionErrors.removeAll()

            // A source that did start has died. Stop the siblings here — the handler
            // cannot, because startSession() has not published them yet — and report the
            // failure rather than overwriting it with .running below. This wins over any
            // tolerable failure in the same batch, whatever order they arrived in.
            if let fatal = pendingFatalErrors.first(where: { fatal in
                startedSessions.contains(where: { ObjectIdentifier($0) == fatal.sessionID })
            }) {
                isStartingSession = false
                for startedSession in startedSessions {
                    startedSession.stop()
                }
                handleFatalSessionError(fatal.message, sourceName: fatal.sourceName)
                return
            }

            // What is left came from sources that never opened their capture, so they are
            // not part of the session: record them and carry on with the selections that
            // have not been tried yet.
            for fatal in pendingFatalErrors {
                startupFailures.append(SessionStartupFailure(message: fatal.message))
            }
        }

        isStartingSession = false
        guard sessionLifecycleGeneration == lifecycleGeneration else {
            await stopStaleSessionStart(sessions: startedSessions, sources: startedSources)
            return
        }

        if startedSessions.isEmpty == false {
            liveTranscriptionSessions = startedSessions
            liveTranscriptionSession = startedSessions.first
            activeSources = startedSources

            // Sources that never opened must not describe the transcript. Retag it from
            // the inputs that actually run, so a lone survivor's language is not left
            // masked by the mixed-selection fallback that summarization reads.
            let activeTranscriptLanguages = transcriptLanguageIDs(for: startedSources)
            updateTranscriptLanguages(
                sourceLanguageID: activeTranscriptLanguages.source,
                targetLanguageID: activeTranscriptLanguages.target
            )

            sessionState = .running
            let activeSourceName = activeSourceDisplayName
            setStatus(.running(sourceName: activeSourceName))
            processCaptionQueueIfNeeded()

            // Inputs that never opened are tolerated, but not hidden: log every failure
            // and show the first one in the overlay so a partially started session is
            // recognizable. Leave the overlay alone once real audio has replaced the
            // placeholder, which can happen while a later source is still starting.
            for failure in startupFailures {
                Logger.session.error("Input source failed to start: \(self.localizedErrorDescription(failure))")
            }
            if let failure = startupFailures.first,
               overlayState?.translatedText == listeningPlaceholderText {
                overlayState = OverlayPreviewState(
                    translatedText: listeningPlaceholderText,
                    sourceText: localizedErrorDescription(failure),
                    sourceName: activeSourceName
                )
                overlayHistoryScrollOffset = 0
            }
            await startNativeRealtimeSources(
                sessions: startedSessions,
                sources: startedSources,
                lifecycleGeneration: lifecycleGeneration,
                disclosureAuthorized: nativeRealtimeDisclosureAuthorized,
                disclosureSettingsGeneration: nativeRealtimeDisclosureSettingsGeneration
            )
            return
        }

        invalidateSessionLifecycleGeneration(ifCurrent: lifecycleGeneration)
        resetLiveTextPipeline()
        endCorrectionSessionAndClearLiveAudio()
        liveTranscriptionSession = nil
        liveTranscriptionSessions.removeAll()
        activeSources.removeAll()
        restoreTranscript(
            entries: previousTranscriptEntries,
            sourceLanguageID: previousTranscriptInputLanguageID,
            targetLanguageID: previousTranscriptOutputLanguageID
        )
        sessionState = .error
        let localizedError = startupFailures.first.map(localizedErrorDescription)
            ?? unableToStartText
        setStatus(.custom(localizedError))
        overlayState = OverlayPreviewState(
            translatedText: unableToStartText,
            sourceText: localizedError,
            sourceName: selectedSourceName
        )
        overlayHistoryScrollOffset = 0
    }

    /// Ends a running session after one of its inputs failed unrecoverably. One input
    /// failing ends the logical session, so its siblings stop before the global
    /// "capture stopped" state is shown.
    private func handleFatalSessionError(_ message: String, sourceName: String) {
        invalidateSessionLifecycleGeneration()
        endCorrectionSessionAndClearLiveAudio()
        stopLiveTranscriptionSessions()
        sessionState = .error
        setStatus(.custom(message))
        overlayState = OverlayPreviewState(
            translatedText: captureStoppedText,
            sourceText: message,
            sourceName: sourceName
        )
    }

    func stopSession() {
        invalidateSessionLifecycleGeneration()
        assistant.cancelRequest()
        endCorrectionSessionAndClearLiveAudio()
        resetLiveTextPipeline()
        stopLiveTranscriptionSessions()
        sessionState = .idle
        setStatus(allSources.isEmpty ? .noInputSourcesDetected : .ready)
        isOverlayVisible = false
        overlayState = nil
    }

    private func stopLiveTranscriptionSessions() {
        let sessions = takeLiveTranscriptionSessions()
        for session in sessions {
            session.stop()
        }
    }

    private func stopLiveTranscriptionSessionsAndWait() async {
        let sessions = takeLiveTranscriptionSessions()
        for session in sessions {
            await session.stopAndWait()
        }
    }

    /// Detaches the current sessions atomically on the main actor. The returned strong
    /// references keep them alive until their callers have scheduled or completed stop.
    private func takeLiveTranscriptionSessions() -> [LiveTranscriptionSession] {
        let sessions: [LiveTranscriptionSession]
        if liveTranscriptionSessions.isEmpty {
            sessions = liveTranscriptionSession.map { [$0] } ?? []
        } else {
            sessions = liveTranscriptionSessions
        }

        liveTranscriptionSessions.removeAll()
        liveTranscriptionSession = nil
        activeSources.removeAll()
        return sessions
    }

    private func invalidateSessionLifecycleGeneration() {
        sessionLifecycleGeneration &+= 1
    }

    private func invalidateSessionLifecycleGeneration(ifCurrent generation: Int) {
        guard sessionLifecycleGeneration == generation else { return }
        invalidateSessionLifecycleGeneration()
    }

    private func stopStaleSessionStart(
        sessions: [LiveTranscriptionSession],
        sources: [InputSource]
    ) async {
        for (session, source) in zip(sessions, sources) {
            if liveTranscriptionSessionsBySourceID[source.id] === session {
                liveTranscriptionSessionsBySourceID.removeValue(forKey: source.id)
                session.setCorrectionAudioCaptureEnabled(false)
            }
            await session.stopAndWait()
        }
    }

    func showOverlayPreview() {
        let source = selectedSource ?? previewInputSource
        overlayState = makePreviewState(for: source)
        overlayHistoryScrollOffset = 0
        isOverlayVisible = true

        if sessionState != .running {
            setStatus(.showingOverlayPreview)
        }
    }

    func toggleOverlayVisibility() {
        if isOverlayVisible {
            isOverlayVisible = false
            if sessionState != .running {
                overlayState = nil
            }
        } else {
            showOverlayPreview()
        }
    }

    func updateOverlayStyle(_ update: (inout OverlayStyle) -> Void) {
        var style = overlayStyle
        update(&style)
        overlayStyle = AppModel.normalizedOverlayStyle(style)
    }

    func updateOverlayHistoryVisibleCount(_ count: Int) {
        let clampedCount = max(0, count)
        guard overlayHistoryVisibleCount != clampedCount else { return }
        overlayHistoryVisibleCount = clampedCount
        clampOverlayHistoryScrollOffset()
    }

    func scrollOverlayHistory(by delta: Int) {
        guard delta != 0 else { return }
        setOverlayHistoryScrollOffset(overlayHistoryScrollOffset + delta)
    }

    func setOverlayHistoryScrollOffset(_ offset: Int) {
        let clampedOffset = min(max(offset, 0), overlayHistoryMaxScrollOffset)
        guard overlayHistoryScrollOffset != clampedOffset else { return }
        overlayHistoryScrollOffset = clampedOffset
    }

    func persistSettings() {
        persistSettings(
            assistantSettings: assistant.settings,
            correctionSettings: correction.settings
        )
    }

    private func persistSettings(
        assistantSettings: AssistantSettings,
        correctionSettings: CorrectionSettings? = nil
    ) {
        guard isBootstrapping == false else {
            return
        }

        let settings = AppSettings(
            selectedSourceID: selectedSourceID,
            selectedSourceIDs: orderedSelectedSourceIDs(),
            sourceLanguageOverrides: sourceLanguageOverrides,
            sourceOutputLanguageOverrides: sourceOutputLanguageOverrides,
            inputLanguageID: inputLanguageID,
            outputLanguageID: outputLanguageID,
            interfaceLanguageID: usesSystemInterfaceLanguage ? nil : interfaceLanguageID,
            overlayStyle: overlayStyle,
            subtitleMode: subtitleMode,
            subtitleDisplayMode: subtitleDisplayMode,
            glossary: glossary,
            assistant: assistantSettings,
            correction: correctionSettings ?? correction.settings,
            nativeRealtime: nativeRealtimeSettings
        )

        settingsStore.save(settings)
    }

    private func correctionSettingsDidChange(_ settings: CorrectionSettings) {
        let previous = previousCorrectionSettings
        previousCorrectionSettings = settings
        persistSettings(
            assistantSettings: assistant.settings,
            correctionSettings: settings
        )

        for (sourceID, session) in liveTranscriptionSessionsBySourceID {
            let previousMode = CaptionEnhancementPolicy.mode(
                for: sourceID,
                correction: previous,
                nativeRealtime: nativeRealtimeSettings
            )
            let currentMode = CaptionEnhancementPolicy.mode(
                for: sourceID,
                correction: settings,
                nativeRealtime: nativeRealtimeSettings
            )
            if previousMode != currentMode {
                if previousMode == .sentenceCorrection && currentMode != .sentenceCorrection {
                    correction.cancel(sourceID: sourceID)
                    invalidatePendingCorrectionAudio(for: sourceID)
                }
                if currentMode == .sentenceCorrection, !correctionSessionIsActive {
                    beginCorrectionSession()
                }
                session.setCorrectionAudioCaptureEnabled(
                    currentMode == .sentenceCorrection
                        && !nativeRealtimeRevokingSourceIDs.contains(sourceID)
                )
            }
        }

        let newlyDisabledSourceIDs = Set(settings.disabledSourceIDs)
            .subtracting(previous.disabledSourceIDs)
        for sourceID in newlyDisabledSourceIDs {
            correction.cancel(sourceID: sourceID)
            invalidatePendingCorrectionAudio(for: sourceID)
        }

        let providerChanged = previous.apiKey != settings.apiKey
            || previous.baseURL != settings.baseURL
            || previous.model != settings.model
        let disabledGlobally = previous.isEnabled && !settings.isEnabled
        let enabledGlobally = !previous.isEnabled && settings.isEnabled

        if disabledGlobally {
            invalidateAllPendingCorrectionAudio()
            if correctionSessionIsActive {
                correction.endSession()
                correctionSessionIsActive = false
            }
        } else if providerChanged {
            beginProviderAudioTransition()
            if correctionSessionIsActive {
                correction.endSession()
                correctionSessionIsActive = false
            }
            if settings.isEnabled && liveTranscriptionSessionsBySourceID.isEmpty == false {
                correction.beginSession()
                correctionSessionIsActive = true
            }
        } else if enabledGlobally,
                  liveTranscriptionSessionsBySourceID.isEmpty == false {
            correction.beginSession()
            correctionSessionIsActive = true
        }
    }

    private func beginCorrectionSession() {
        if correctionSessionIsActive {
            correction.endSession()
        }
        correction.beginSession()
        correctionSessionIsActive = true
    }

    private func endCorrectionSessionAndClearLiveAudio() {
        stopNativeRealtimeSessions()
        correction.endSession()
        correctionSessionIsActive = false
        invalidateProviderAudioTransitions()
        invalidateAllPendingCorrectionAudio()
        for session in liveTranscriptionSessionsBySourceID.values {
            session.setCorrectionAudioCaptureEnabled(false)
        }
        liveTranscriptionSessionsBySourceID.removeAll()
    }

    /// The settings UI must call this only after showing the current session's
    /// recipients, native source count, and cost disclosure. Authorization is consumed
    /// by the next capture start and is never persisted.
    func acknowledgeNativeRealtimeDisclosureForNextSession() {
        nativeRealtimeDisclosureAcknowledgedForNextSession = true
    }

    private func nativeRealtimeSettingsDidChange(_ previous: NativeRealtimeSettings) {
        guard sessionState == .running else { return }
        for source in activeSources {
            guard let session = liveTranscriptionSessionsBySourceID[source.id] else { continue }
            let previousMode = CaptionEnhancementPolicy.mode(
                for: source.id,
                correction: correction.settings,
                nativeRealtime: previous
            )
            let currentMode = CaptionEnhancementPolicy.mode(
                for: source.id,
                correction: correction.settings,
                nativeRealtime: nativeRealtimeSettings
            )
            // Configuration edits to an active native source revoke it too. A new
            // session, with a fresh disclosure acknowledgement, is required to apply
            // the new provider, profile, or credential.
            let nativeConfigurationChanged = (
                previous.profile != nativeRealtimeSettings.profile
                    || previous.region != nativeRealtimeSettings.region
                    || previous.credentialReference != nativeRealtimeSettings.credentialReference
                    || previous.qwenWorkspaceID != nativeRealtimeSettings.qwenWorkspaceID
            ) && (previousMode == .nativeRealtime || currentMode == .nativeRealtime)
            guard previousMode != currentMode || nativeConfigurationChanged else { continue }

            // Revoke PCM synchronously, before the actor can stop its driver. Until
            // that stop completes, a source cannot enter legacy correction either.
            nativeRealtimeSourceStartupGenerations[source.id, default: 0] &+= 1
            let sourceStartupGeneration = nativeRealtimeSourceStartupGenerations[source.id, default: 0]
            nativeRealtimeRevokingSourceIDs.insert(source.id)
            invalidateNativeAcceptedCaptions(sourceID: source.id)
            nativeRealtimeCaptureContextsBySourceID.removeValue(forKey: source.id)
            correction.cancel(sourceID: source.id)
            invalidatePendingCorrectionAudio(for: source.id)
            if let input = nativeRealtimeInputsBySourceID.removeValue(forKey: source.id) {
                input.finish(error: .sourceSuperseded)
            }
            session.setCorrectionAudioCaptureEnabled(false)

            let sourceID = source.id
            let lifecycleGeneration = sessionLifecycleGeneration
            let coordinator = nativeRealtimeSessionCoordinator
            Task { [weak self] in
                await coordinator.removeSource(sourceID: sourceID)
                guard let self,
                      self.sessionLifecycleGeneration == lifecycleGeneration,
                      self.nativeRealtimeSourceStartupGenerations[sourceID, default: 0]
                        == sourceStartupGeneration,
                      self.activeSources.contains(where: { $0.id == sourceID }),
                      self.liveTranscriptionSessionsBySourceID[sourceID] === session else { return }
                self.nativeRealtimeRevokingSourceIDs.remove(sourceID)
                let mode = CaptionEnhancementPolicy.mode(
                    for: sourceID,
                    correction: self.correction.settings,
                    nativeRealtime: self.nativeRealtimeSettings
                )
                if mode == .sentenceCorrection, !self.correctionSessionIsActive {
                    self.beginCorrectionSession()
                }
                session.setCorrectionAudioCaptureEnabled(mode == .sentenceCorrection)
            }
        }
    }

    private func recordNativeRealtimeFailure(
        _ code: RealtimeFailureCode,
        sourceID: String
    ) {
        guard let source = activeSources.first(where: { $0.id == sourceID }) else { return }
        guard CaptionEnhancementPolicy.mode(
            for: sourceID,
            correction: correction.settings,
            nativeRealtime: nativeRealtimeSettings
        ) == .nativeRealtime else { return }
        let message: String
        if code == .invalidConfiguration {
            message = localized(.nativeRealtimeCredentialUnavailableFormat, source.name)
        } else {
            message = localized(.nativeRealtimeUnavailableFormat, source.name)
        }
        nativeRealtimeSourceStatuses[sourceID] = message
        if sessionState == .running {
            setStatus(.custom(message))
        }
    }

    private func stopNativeRealtimeSessions() {
        nativeRealtimeDisclosureAcknowledgedForNextSession = false
        nativeRealtimeStartupGeneration &+= 1
        nativeRealtimeStartupTask?.cancel()
        nativeRealtimeStartupTask = nil
        nativeRealtimeInputsBySourceID.values.forEach {
            $0.finish(error: .sourceSuperseded)
        }
        nativeRealtimeInputsBySourceID.removeAll()
        for sourceID in Array(nativeRealtimeCaptureContextsBySourceID.keys) {
            invalidateNativeAcceptedCaptions(sourceID: sourceID)
        }
        nativeRealtimeCaptureContextsBySourceID.removeAll()
        nativeRealtimeRevokingSourceIDs.removeAll()
        let coordinator = nativeRealtimeSessionCoordinator
        Task { await coordinator.stop() }
    }

    private func startNativeRealtimeSources(
        sessions: [LiveTranscriptionSession],
        sources: [InputSource],
        lifecycleGeneration: Int,
        disclosureAuthorized: Bool,
        disclosureSettingsGeneration: Int
    ) async {
        let settingsSnapshot = nativeRealtimeSettings
        guard disclosureAuthorized,
              settingsSnapshot.isEnabled,
              nativeRealtimeSettingsGeneration == disclosureSettingsGeneration else { return }

        // Bind every source to the generation at the start of this operation.
        // A settings/profile change during an await must invalidate the entire
        // pending batch, not let a later source adopt the newer generation
        // while still using this batch's stale disclosure/settings snapshot.
        var initialSourceStartupGenerations: [String: Int] = [:]
        for source in sources {
            initialSourceStartupGenerations[source.id] =
                nativeRealtimeSourceStartupGenerations[source.id, default: 0]
        }

        nativeRealtimeStartupGeneration &+= 1
        let startupGeneration = nativeRealtimeStartupGeneration

        var captures: [NativeRealtimeCaptureSource] = []
        for (session, source) in zip(sessions, sources) {
            guard sessionLifecycleGeneration == lifecycleGeneration else {
                captures.forEach { $0.input.finish(error: .sourceSuperseded) }
                return
            }
            guard CaptionEnhancementPolicy.mode(
                for: source.id,
                correction: correction.settings,
                nativeRealtime: settingsSnapshot
            ) == .nativeRealtime else {
                continue
            }
            let sourceStartupGeneration = initialSourceStartupGenerations[source.id, default: 0]

            correction.cancel(sourceID: source.id)
            invalidatePendingCorrectionAudio(for: source.id)
            await session.resetCorrectionAudioCapture(enabled: false)
            guard isCurrentNativeRealtimeSourceStart(
                sourceID: source.id,
                sourceStartupGeneration: sourceStartupGeneration,
                lifecycleGeneration: lifecycleGeneration,
                disclosureSettingsGeneration: disclosureSettingsGeneration
            ) else { continue }
            guard let input = await session.makeRealtimePCM16AudioInput() else {
                continue
            }
            guard isCurrentNativeRealtimeSourceStart(
                sourceID: source.id,
                sourceStartupGeneration: sourceStartupGeneration,
                lifecycleGeneration: lifecycleGeneration,
                disclosureSettingsGeneration: disclosureSettingsGeneration
            ) else {
                input.finish(error: .sourceSuperseded)
                continue
            }
            let role: RealtimeAudioSourceRole
            switch source.category {
            case .microphone: role = .microphone
            case .application: role = .applicationAudio
            }
            let capture = NativeRealtimeCaptureSource(
                sourceID: source.id,
                role: role,
                input: input
            )
            captures.append(capture)
            nativeRealtimeInputsBySourceID[source.id] = input
            nativeRealtimeCaptureContextsBySourceID[source.id] = NativeRealtimeCaptureContext(
                sourceID: source.id,
                sourceToken: input.sourceToken,
                captureGeneration: input.generation,
                lifecycleGeneration: lifecycleGeneration,
                startupGeneration: startupGeneration,
                sourceStartupGeneration: sourceStartupGeneration,
                nativeConfiguration: NativeSourceConfiguration(settingsSnapshot, sourceID: source.id)
            )
        }

        guard sessionLifecycleGeneration == lifecycleGeneration else {
            captures.forEach { $0.input.finish(error: .sourceSuperseded) }
            return
        }
        guard captures.isEmpty == false else { return }

        let sourceStartupGenerations = Dictionary(uniqueKeysWithValues: captures.map {
            ($0.sourceID, initialSourceStartupGenerations[$0.sourceID, default: 0])
        })
        await nativeRealtimeSessionCoordinator.setSourceFailureHandler { [weak self] sourceID, code in
            Task { @MainActor [weak self] in
                guard let self,
                      let expectedSourceGeneration = sourceStartupGenerations[sourceID],
                      self.sessionLifecycleGeneration == lifecycleGeneration,
                      self.nativeRealtimeStartupGeneration == startupGeneration,
                      self.nativeRealtimeSourceStartupGenerations[sourceID, default: 0]
                        == expectedSourceGeneration,
                      !self.nativeRealtimeRevokingSourceIDs.contains(sourceID) else { return }
                self.invalidateNativeAcceptedCaptions(sourceID: sourceID)
                self.nativeRealtimeCaptureContextsBySourceID.removeValue(forKey: sourceID)
                self.nativeRealtimeInputsBySourceID.removeValue(forKey: sourceID)
                self.recordNativeRealtimeFailure(code, sourceID: sourceID)
            }
        }
        await nativeRealtimeSessionCoordinator.setCaptureRegistrationHandler { [weak self] registration in
            Task { @MainActor [weak self] in
                self?.nativeCaptureDidRegister(
                    registration,
                    lifecycleGeneration: lifecycleGeneration,
                    startupGeneration: startupGeneration,
                    sourceStartupGenerations: sourceStartupGenerations
                )
            }
        }
        await nativeRealtimeSessionCoordinator.setSourceReadyHandler { [weak self] identity in
            let task = Task { @MainActor [weak self] in
                #if DEBUG
                let pauseForTesting = self?.nativeSourceReadyPauseForTesting
                self?.nativeSourceReadyPauseForTesting = nil
                if let pauseForTesting { await pauseForTesting() }
                guard Task.isCancelled == false else { return }
                #endif
                self?.nativeSourceDidBecomeReady(
                    identity,
                    lifecycleGeneration: lifecycleGeneration,
                    startupGeneration: startupGeneration,
                    sourceStartupGenerations: sourceStartupGenerations
                )
            }
            #if DEBUG
            Task { @MainActor [weak self] in
                self?.nativeSourceReadyTasksForTesting[identity.sourceID] = task
            }
            #endif
        }
        await nativeRealtimeSessionCoordinator.setCaptionDispositionHandler { [weak self] metadata, disposition in
            Task { @MainActor [weak self] in
                self?.nativeCaptionDispositionDidArrive(metadata, disposition: disposition)
            }
        }
        await nativeRealtimeSessionCoordinator.setCaptionEventHandler { [weak self] event in
            Task { @MainActor [weak self] in
                self?.nativeCaptionEventDidArrive(event)
            }
        }
        let eligibleCaptures = captures.filter { capture in
            isCurrentNativeRealtimeSourceStart(
                sourceID: capture.sourceID,
                sourceStartupGeneration: sourceStartupGenerations[capture.sourceID, default: -1],
                lifecycleGeneration: lifecycleGeneration,
                disclosureSettingsGeneration: disclosureSettingsGeneration
            )
                && CaptionEnhancementPolicy.mode(
                    for: capture.sourceID,
                    correction: correction.settings,
                    nativeRealtime: nativeRealtimeSettings
                ) == .nativeRealtime
        }
        let eligibleSourceIDs = Set(eligibleCaptures.map(\.sourceID))
        for capture in captures where !eligibleSourceIDs.contains(capture.sourceID) {
            capture.input.finish(error: .sourceSuperseded)
            if nativeRealtimeInputsBySourceID[capture.sourceID]?.isSameCapture(as: capture.input) == true {
                nativeRealtimeInputsBySourceID.removeValue(forKey: capture.sourceID)
            }
        }
        guard eligibleCaptures.isEmpty == false,
              sessionLifecycleGeneration == lifecycleGeneration,
              nativeRealtimeStartupGeneration == startupGeneration else { return }
        let coordinator = nativeRealtimeSessionCoordinator
        #if DEBUG
        if let gate = nativeRegistrationGateForTesting {
            nativeRegistrationGateForTesting = nil
            await gate.suspendUntilReleased()
        }
        #endif
        let task = Task {
            await coordinator.start(captures: eligibleCaptures, settings: settingsSnapshot)
        }
        nativeRealtimeStartupTask = task
        let started = await task.value
        guard nativeRealtimeStartupGeneration == startupGeneration else { return }
        nativeRealtimeStartupTask = nil

        let startedSourceIDs = Set(started.map(\.sourceID))
        for capture in captures where !startedSourceIDs.contains(capture.sourceID) {
            invalidateNativeAcceptedCaptions(sourceID: capture.sourceID)
            capture.input.finish(error: .sourceSuperseded)
            if nativeRealtimeInputsBySourceID[capture.sourceID]?.isSameCapture(as: capture.input) == true {
                nativeRealtimeInputsBySourceID.removeValue(forKey: capture.sourceID)
            }
        }
    }

    private func isCurrentNativeRealtimeSourceStart(
        sourceID: String,
        sourceStartupGeneration: Int,
        lifecycleGeneration: Int,
        disclosureSettingsGeneration: Int
    ) -> Bool {
        sessionLifecycleGeneration == lifecycleGeneration
            && nativeRealtimeSettingsGeneration == disclosureSettingsGeneration
            && nativeRealtimeSourceStartupGenerations[sourceID, default: 0] == sourceStartupGeneration
            && !nativeRealtimeRevokingSourceIDs.contains(sourceID)
            && CaptionEnhancementPolicy.mode(
                for: sourceID,
                correction: correction.settings,
                nativeRealtime: nativeRealtimeSettings
            ) == .nativeRealtime
    }

    private func registerCorrectionAudioControl(
        _ session: LiveTranscriptionSession,
        sourceID: String
    ) {
        liveTranscriptionSessionsBySourceID[sourceID] = session
        session.setCorrectionAudioCaptureEnabled(
            CaptionEnhancementPolicy.mode(
                for: sourceID,
                correction: correction.settings,
                nativeRealtime: nativeRealtimeSettings
            ) == .sentenceCorrection
        )
    }

    private func beginProviderAudioTransition() {
        providerAudioTransitionGeneration &+= 1
        let transitionToken = providerAudioTransitionGeneration
        let sessions = liveTranscriptionSessionsBySourceID

        for sourceID in sessions.keys {
            providerAudioTransitionTokensBySourceID[sourceID] = transitionToken
        }
        invalidateAllPendingCorrectionAudio()

        Task { @MainActor [weak self] in
            guard let self else { return }

            for (sourceID, session) in sessions {
                guard providerAudioTransitionTokensBySourceID[sourceID] == transitionToken else {
                    continue
                }
                #if DEBUG
                await pauseProviderAudioTransitionResetForTestingIfNeeded(token: transitionToken)
                #endif
                guard providerAudioTransitionTokensBySourceID[sourceID] == transitionToken else {
                    continue
                }
                await session.resetCorrectionAudioCapture(enabled: false)
                guard providerAudioTransitionTokensBySourceID[sourceID] == transitionToken,
                      liveTranscriptionSessionsBySourceID[sourceID] === session else {
                    continue
                }
                let captureLegacyCorrectionAudio = CaptionEnhancementPolicy.mode(
                    for: sourceID,
                    correction: correction.settings,
                    nativeRealtime: nativeRealtimeSettings
                ) == .sentenceCorrection && !nativeRealtimeRevokingSourceIDs.contains(sourceID)
                session.setCorrectionAudioCaptureEnabled(captureLegacyCorrectionAudio)
            }

            for sourceID in sessions.keys
            where providerAudioTransitionTokensBySourceID[sourceID] == transitionToken {
                providerAudioTransitionTokensBySourceID.removeValue(forKey: sourceID)
            }
        }
    }

    private func invalidateProviderAudioTransitions() {
        providerAudioTransitionGeneration &+= 1
        providerAudioTransitionTokensBySourceID.removeAll()
        #if DEBUG
        providerAudioTransitionResetPauseBudgetForTesting = 0
        let pausedResets = pausedProviderAudioTransitionResetsForTesting.values
        pausedProviderAudioTransitionResetsForTesting.removeAll()
        for continuation in pausedResets {
            continuation.resume()
        }
        #endif
    }

    private func invalidatePendingCorrectionAudio(for sourceID: String) {
        sourceCorrectionAudioPolicyEpochs[sourceID, default: 0] &+= 1
        for index in pendingCaptions.indices where pendingCaptions[index].sourceID == sourceID {
            pendingCaptions[index].audioWAVData = nil
        }
    }

    private func invalidateAllPendingCorrectionAudio() {
        let sourceIDs = Set(pendingCaptions.map(\.sourceID))
            .union(liveTranscriptionSessionsBySourceID.keys)
        for sourceID in sourceIDs {
            invalidatePendingCorrectionAudio(for: sourceID)
        }
    }

    func prepareForApplicationTermination() {
        invalidateSessionLifecycleGeneration()
        assistant.cancelRequest()
        endCorrectionSessionAndClearLiveAudio()
    }

    private static func normalizedOverlayStyle(_ style: OverlayStyle) -> OverlayStyle {
        var normalized = style
        normalized.translatedFirst = true
        return normalized
    }

    private func recognitionContextualStrings() -> [String] {
        glossary.keys
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.isEmpty == false }
            .sorted { lhs, rhs in
                if lhs.count == rhs.count {
                    return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
                }
                return lhs.count < rhs.count
            }
    }

    func languageName(for identifier: String) -> String {
        LanguageCatalog.displayName(for: identifier, in: resolvedInterfaceLanguageID)
    }

    func supportedSpeechInputLanguageID(_ identifier: String) -> String {
        speechLanguageOptions.contains(where: { $0.id == identifier }) ? identifier : "en"
    }

    /// Names the selected speech languages that this Mac can only recognize through
    /// Apple's servers, or nil when everything selected stays on device.
    var serverSpeechRecognitionNotice: String? {
        let selectedLanguageIDs = selectedSources.isEmpty
            ? [inputLanguageID]
            : selectedSources.map { languageID(for: $0) }

        let serverLanguageIDs = Set(selectedLanguageIDs).subtracting(onDeviceSpeechLanguageIDs)
        guard serverLanguageIDs.isEmpty == false else {
            return nil
        }

        let names = serverLanguageIDs
            .map { languageName(for: $0) }
            .sorted()
            .joined(separator: ", ")

        return localized(.speechUsesAppleServersFormat, names)
    }

    private func speechLocaleIdentifier(for languageID: String) -> String {
        speechLanguageOptions.first(where: { $0.id == languageID })?.localeIdentifier
            ?? LanguageCatalog.speechLocaleIdentifier(for: languageID)
    }

    private func translationLocaleIdentifier(for languageID: String) -> String {
        translationLanguageOptions.first(where: { $0.id == languageID })?.localeIdentifier
            ?? LanguageCatalog.translationLocaleIdentifier(for: languageID)
    }

    private func refreshSupportedLanguageOptions() {
        languageCatalogRefreshTask?.cancel()
        languageCatalogRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }

            let resolvedSpeechCatalog = await self.loadSupportedSpeechLanguageOptions()
            let resolvedSpeechOptions = resolvedSpeechCatalog.options
            let resolvedTranslationOptions = await self.loadSupportedTranslationLanguageOptions()
            guard Task.isCancelled == false else { return }

            isRefreshingLanguageCatalogs = true
            defer { isRefreshingLanguageCatalogs = false }

            if resolvedSpeechOptions.isEmpty == false {
                speechLanguageOptions = resolvedSpeechOptions
                onDeviceSpeechLanguageIDs = resolvedSpeechCatalog.onDeviceLanguageIDs
                let supportedIDs = Set(resolvedSpeechOptions.map(\.id))
                sourceLanguageOverrides = sourceLanguageOverrides.filter {
                    supportedIDs.contains($0.value)
                }
                if supportedIDs.contains(inputLanguageID) == false {
                    inputLanguageID = resolvedSpeechOptions.first(where: { $0.id == "en" })?.id
                        ?? resolvedSpeechOptions[0].id
                }
            }

            if resolvedTranslationOptions.isEmpty == false {
                translationLanguageOptions = resolvedTranslationOptions
                let supportedIDs = Set(resolvedTranslationOptions.map(\.id))
                sourceOutputLanguageOverrides = sourceOutputLanguageOverrides.filter {
                    supportedIDs.contains($0.value)
                }
                if supportedIDs.contains(outputLanguageID) == false {
                    outputLanguageID = resolvedTranslationOptions.first(where: { $0.id == "en" })?.id
                        ?? resolvedTranslationOptions[0].id
                }
            }
        }
    }

    private func loadSupportedSpeechLanguageOptions() async -> SpeechLanguageCatalog {
        var locales: [Locale] = []
        // Locales that can be recognized without leaving the Mac. A language keeps only
        // one locale, so these have to outrank the rest — otherwise a variant with no
        // local model could win a language and push the whole session onto Apple's
        // speech service.
        var onDeviceLocaleIdentifiers: Set<String> = []

        if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
            let modernLocales = await SpeechTranscriber.supportedLocales
            locales.append(contentsOf: modernLocales)
            onDeviceLocaleIdentifiers.formUnion(modernLocales.map(\.identifier))
        }

        // The modern Speech stack is unavailable on some Macs (notably Intel models),
        // but the legacy recognizer can still support additional locales through
        // Apple's speech service. Keep those locales selectable and let the session
        // prefer on-device recognition whenever the legacy recognizer offers it.
        for locale in SFSpeechRecognizer.supportedLocales() {
            locales.append(locale)
            if SFSpeechRecognizer(locale: locale)?.supportsOnDeviceRecognition == true {
                onDeviceLocaleIdentifiers.insert(locale.identifier)
            }
        }

        let options = LanguageCatalog.options(for: locales, preferring: onDeviceLocaleIdentifiers)
        let onDeviceLanguageIDs = options
            .filter { $0.localeIdentifier.map(onDeviceLocaleIdentifiers.contains) ?? false }
            .map(\.id)

        return SpeechLanguageCatalog(options: options, onDeviceLanguageIDs: Set(onDeviceLanguageIDs))
    }

    private func loadSupportedTranslationLanguageOptions() async -> [LanguageOption] {
        guard #available(macOS 15.0, *) else { return [] }
        return LanguageCatalog.options(for: await LanguageAvailability().supportedLanguages)
    }

    private func preferredPrimarySourceID(for selectedSourceIDs: Set<String>) -> String? {
        if let selectedSourceID, selectedSourceIDs.contains(selectedSourceID) {
            return selectedSourceID
        }

        return allSources.first(where: { selectedSourceIDs.contains($0.id) })?.id
    }

    private func orderedSelectedSourceIDs() -> [String] {
        let orderedSourceIDs = allSources.map(\.id).filter { selectedSourceIDs.contains($0) }
        let remainingSourceIDs = selectedSourceIDs.subtracting(Set(orderedSourceIDs)).sorted()
        return orderedSourceIDs + remainingSourceIDs
    }

    private func selectedResourcePreparationRequirements() -> (
        speechLanguageIDs: [String],
        translationPairs: [LanguagePairRequirement]
    ) {
        let selectedSources = self.selectedSources
        guard selectedSources.isEmpty == false else {
            let translationPairs = inputLanguageID == outputLanguageID
                ? []
                : [LanguagePairRequirement(sourceLanguageID: inputLanguageID, targetLanguageID: outputLanguageID)]
            return ([inputLanguageID], translationPairs)
        }

        let speechLanguageIDs = Set(selectedSources.map { languageID(for: $0) }).sorted()
        let translationPairs = Set(
            selectedSources.compactMap { source -> LanguagePairRequirement? in
                let sourceLanguageID = languageID(for: source)
                let targetLanguageID = outputLanguageIDForSource(source)
                guard sourceLanguageID != targetLanguageID else {
                    return nil
                }
                return LanguagePairRequirement(
                    sourceLanguageID: sourceLanguageID,
                    targetLanguageID: targetLanguageID
                )
            }
        )
        .sorted {
            if $0.sourceLanguageID == $1.sourceLanguageID {
                return $0.targetLanguageID < $1.targetLanguageID
            }
            return $0.sourceLanguageID < $1.sourceLanguageID
        }

        return (speechLanguageIDs, translationPairs)
    }

    @available(macOS 15.0, *)
    func runTranslationHost(using session: TranslationSession) async {
        await translationCoordinator.run(using: session)
    }

    func refreshLanguageResources() {
        scheduleSelectedLanguageResourcePreparation()
    }

    private func scheduleSelectedLanguageResourcePreparation(
        refreshTranslations: Bool = false,
        openSystemSettingsIfNeeded: Bool = false
    ) {
        guard isBootstrapping == false else {
            return
        }

        let requirements = selectedResourcePreparationRequirements()

        languageResourcePreparationTask?.cancel()
        languageResourceStatuses = []

        languageResourcePreparationTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            defer { self.languageResourcePreparationTask = nil }

            await self.prepareSelectedLanguageResources(
                speechLanguageIDs: requirements.speechLanguageIDs,
                translationPairs: requirements.translationPairs,
                openSystemSettingsIfNeeded: openSystemSettingsIfNeeded
            )

            guard Task.isCancelled == false,
                  refreshTranslations,
                  self.hasBlockingLanguageResourceStatuses == false else {
                return
            }

            self.refreshCaptionTranslations()
        }
    }

    private func awaitSelectedLanguageResourcePreparationIfNeeded() async {
        #if DEBUG
        if let sessionResourcePreparationOperationForTesting {
            await sessionResourcePreparationOperationForTesting()
            return
        }
        #endif

        if languageResourcePreparationTask == nil {
            scheduleSelectedLanguageResourcePreparation()
        }

        await languageResourcePreparationTask?.value
    }

    private var isPreparingSelectedLanguageResources: Bool {
        languageResourcePreparationTask != nil
            || languageResourceStatuses.contains(where: { $0.isError == false })
    }

    private var hasBlockingLanguageResourceStatuses: Bool {
        languageResourceStatuses.contains(where: \.isError)
    }

    private func prepareSelectedLanguageResources(
        speechLanguageIDs: [String],
        translationPairs: [LanguagePairRequirement],
        openSystemSettingsIfNeeded: Bool
    ) async {
        var destinationsToOpen = Set<LanguageResourceSystemSettingsDestination>()
        await withTaskGroup(of: LanguageResourceSystemSettingsDestination?.self) { group in
            for speechLanguageID in speechLanguageIDs {
                group.addTask { [weak self] in
                    guard let self else {
                        return nil
                    }

                    return await self.prepareSpeechRecognitionResourceIfNeeded(for: speechLanguageID)
                }
            }

            for translationPair in translationPairs {
                group.addTask { [weak self] in
                    guard let self else {
                        return nil
                    }

                    return await self.prepareTranslationResourceIfNeeded(
                        from: translationPair.sourceLanguageID,
                        to: translationPair.targetLanguageID
                    )
                }
            }

            for await destination in group {
                if let destination {
                    destinationsToOpen.insert(destination)
                }
            }
        }

        guard openSystemSettingsIfNeeded else {
            return
        }

        if destinationsToOpen.contains(.translationLanguages) {
            openSystemSettings(for: .translationLanguages)
        } else if let destination = destinationsToOpen.first {
            openSystemSettings(for: destination)
        }
    }

    private func prepareSpeechRecognitionResourceIfNeeded(
        for languageID: String
    ) async -> LanguageResourceSystemSettingsDestination? {
        guard #available(macOS 26.0, *), SpeechTranscriber.isAvailable else {
            // There are no modern speech assets to prepare when SpeechTranscriber is
            // unavailable. The session will use SFSpeechRecognizer instead.
            removeLanguageResourceStatus(id: "speech:\(languageID)")
            return nil
        }

        let title = localized(.speechTitleFormat, languageName(for: languageID))
        let statusID = "speech:\(languageID)"
        let requestedLocale = Locale(identifier: speechLocaleIdentifier(for: languageID))
        let resolvedLocale = await LiveTranscriptionSession.modernSpeechLocale(equivalentTo: requestedLocale)
        let hasLegacyRecognizer = SFSpeechRecognizer(locale: requestedLocale) != nil

        guard let resolvedLocale else {
            if hasLegacyRecognizer {
                removeLanguageResourceStatus(id: statusID)
                return nil
            }

            upsertLanguageResourceStatus(
                LanguageResourceStatus(
                    id: statusID,
                    kind: .speech,
                    title: title,
                    detail: localized(.speechNotAvailableOnMacOS),
                    progress: nil,
                    isError: true
                )
            )
            return nil
        }

        let transcriber = makeSpeechTranscriber(locale: resolvedLocale)

        do {
            try await ensureSpeechAssetsReady(
                for: [transcriber],
                statusID: statusID,
                title: title
            )
            removeLanguageResourceStatus(id: statusID)
        } catch is CancellationError {
            removeLanguageResourceStatus(id: statusID)
        } catch LanguageResourcePreparationError.unsupportedSpeechLanguage where hasLegacyRecognizer {
            // Apple ships no modern assets for this language on this Mac. The session
            // falls back to SFSpeechRecognizer, so this must not block starting.
            removeLanguageResourceStatus(id: statusID)
        } catch {
            upsertLanguageResourceStatus(
                LanguageResourceStatus(
                    id: statusID,
                    kind: .speech,
                    title: title,
                    detail: localizedErrorDescription(error),
                    progress: nil,
                    isError: true
                )
            )
        }

        return nil
    }

    @available(macOS 26.0, *)
    private func ensureSpeechAssetsReady(
        for modules: [any SpeechModule],
        statusID: String,
        title: String
    ) async throws {
        let detail = localized(.downloadingSpeechResources)
        let maxPollingRetries = 150 // ~30 seconds at 200ms intervals
        var pollingRetryCount = 0

        while true {
            try Task.checkCancellation()

            switch await AssetInventory.status(forModules: modules) {
            case .installed:
                return
            case .unsupported:
                throw LanguageResourcePreparationError.unsupportedSpeechLanguage
            case .supported:
                if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
                    try await installSpeechAssets(
                        request,
                        statusID: statusID,
                        title: title,
                        detail: detail
                    )
                    return
                }

                pollingRetryCount += 1
                if pollingRetryCount > maxPollingRetries {
                    throw LanguageResourcePreparationError.speechDownloadTimedOut
                }

                upsertLanguageResourceStatus(
                    LanguageResourceStatus(
                        id: statusID,
                        kind: .speech,
                        title: title,
                        detail: detail,
                        progress: nil,
                        isError: false
                    )
                )
            case .downloading:
                // Reset polling count — an active download is making progress
                pollingRetryCount = 0

                upsertLanguageResourceStatus(
                    LanguageResourceStatus(
                        id: statusID,
                        kind: .speech,
                        title: title,
                        detail: detail,
                        progress: nil,
                        isError: false
                    )
                )
            @unknown default:
                pollingRetryCount += 1
                if pollingRetryCount > maxPollingRetries {
                    throw LanguageResourcePreparationError.speechDownloadTimedOut
                }

                upsertLanguageResourceStatus(
                    LanguageResourceStatus(
                        id: statusID,
                        kind: .speech,
                        title: title,
                        detail: detail,
                        progress: nil,
                        isError: false
                    )
                )
            }

            try await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    @available(macOS 26.0, *)
    private func installSpeechAssets(
        _ request: AssetInstallationRequest,
        statusID: String,
        title: String,
        detail: String
    ) async throws {
        let progressTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            while Task.isCancelled == false {
                let progress = normalizedProgressValue(request.progress.fractionCompleted)
                self.upsertLanguageResourceStatus(
                    LanguageResourceStatus(
                        id: statusID,
                        kind: .speech,
                        title: title,
                        detail: detail,
                        progress: progress,
                        isError: false
                    )
                )

                do {
                    try await Task.sleep(nanoseconds: 120_000_000)
                } catch {
                    return
                }
            }
        }

        defer { progressTask.cancel() }

        try await request.downloadAndInstall()
    }

    private func prepareTranslationResourceIfNeeded(
        from sourceLanguageID: String,
        to targetLanguageID: String
    ) async -> LanguageResourceSystemSettingsDestination? {
        let title = localized(
            .translationTitleFormat,
            languageName(for: sourceLanguageID),
            languageName(for: targetLanguageID)
        )
        let statusID = "translation:\(sourceLanguageID)->\(targetLanguageID)"
        let downloadingDetail = localized(.downloadingTranslationResources)
        let waitingDetail = localized(.waitingTranslationResourcesInstalling)
        let manualDownloadDetail = localized(.manualTranslationDownloadDetail)
        let maxAttempts = 3
        var attemptCount = 0

        while Task.isCancelled == false {
            let availabilityStatus = await translationAvailabilityStatus(
                from: sourceLanguageID,
                to: targetLanguageID
            )

            switch availabilityStatus {
            case .unsupported:
                upsertLanguageResourceStatus(
                    LanguageResourceStatus(
                    id: statusID,
                    kind: .translation,
                    title: title,
                    detail: localized(.translationNotSupportedPairOnMacOS),
                    progress: nil,
                    isError: true
                )
                )
                return nil
            case .supported, .installed:
                attemptCount += 1
                if attemptCount > maxAttempts {
                    upsertLanguageResourceStatus(
                        LanguageResourceStatus(
                            id: statusID,
                            kind: .translation,
                            title: title,
                            detail: manualDownloadDetail,
                            progress: nil,
                            isError: true
                        )
                    )
                    return .translationLanguages
                }

                upsertLanguageResourceStatus(
                    LanguageResourceStatus(
                        id: statusID,
                        kind: .translation,
                        title: title,
                        detail: availabilityStatus == .supported ? downloadingDetail : waitingDetail,
                        progress: nil,
                        isError: false
                    )
                )

                do {
                    try await prepareTranslationResourceWithTimeout(
                        from: sourceLanguageID,
                        to: targetLanguageID
                    )
                    removeLanguageResourceStatus(id: statusID)
                    return nil
                } catch is CancellationError {
                    removeLanguageResourceStatus(id: statusID)
                    return nil
                } catch {
                    if let error = error as? LanguageResourcePreparationError,
                       error == .translationDownloadTimedOut {
                        upsertLanguageResourceStatus(
                            LanguageResourceStatus(
                                id: statusID,
                                kind: .translation,
                                title: title,
                                detail: manualDownloadDetail,
                                progress: nil,
                                isError: true
                            )
                        )
                        return .translationLanguages
                    }

                    if let serviceError = error as? TranslationCoordinator.ServiceError {
                        upsertLanguageResourceStatus(
                            LanguageResourceStatus(
                            id: statusID,
                            kind: .translation,
                            title: title,
                            detail: serviceError.localizedDescription(languageID: resolvedInterfaceLanguageID),
                            progress: nil,
                            isError: true
                        )
                        )
                        return nil
                    }

                    let nsError = error as NSError
                    if nsError.domain == "TranslationErrorDomain", nsError.code == 14 {
                        upsertLanguageResourceStatus(
                            LanguageResourceStatus(
                                id: statusID,
                                kind: .translation,
                                title: title,
                                detail: manualDownloadDetail,
                                progress: nil,
                                isError: true
                            )
                        )
                        return .translationLanguages
                    }

                    let refreshedStatus = await translationAvailabilityStatus(
                        from: sourceLanguageID,
                        to: targetLanguageID
                    )

                    if refreshedStatus == .supported || refreshedStatus == .installed {
                        upsertLanguageResourceStatus(
                            LanguageResourceStatus(
                                id: statusID,
                                kind: .translation,
                                title: title,
                                detail: waitingDetail,
                                progress: nil,
                                isError: false
                            )
                        )

                        do {
                            try await Task.sleep(nanoseconds: 800_000_000)
                        } catch {
                            removeLanguageResourceStatus(id: statusID)
                            return nil
                        }

                        continue
                    }

                    upsertLanguageResourceStatus(
                        LanguageResourceStatus(
                            id: statusID,
                            kind: .translation,
                            title: title,
                            detail: localizedErrorDescription(error),
                            progress: nil,
                            isError: true
                        )
                    )
                    return nil
                }
            @unknown default:
                attemptCount += 1
                if attemptCount > maxAttempts {
                    upsertLanguageResourceStatus(
                        LanguageResourceStatus(
                            id: statusID,
                            kind: .translation,
                            title: title,
                            detail: manualDownloadDetail,
                            progress: nil,
                            isError: true
                        )
                    )
                    return .translationLanguages
                }

                upsertLanguageResourceStatus(
                    LanguageResourceStatus(
                        id: statusID,
                        kind: .translation,
                        title: title,
                        detail: waitingDetail,
                        progress: nil,
                        isError: false
                    )
                )

                do {
                    try await Task.sleep(nanoseconds: 800_000_000)
                } catch {
                    removeLanguageResourceStatus(id: statusID)
                    return nil
                }
            }
        }

        removeLanguageResourceStatus(id: statusID)
        return nil
    }

    private func prepareTranslationResourceWithTimeout(
        from sourceLanguageID: String,
        to targetLanguageID: String
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [translationCoordinator] in
                try await translationCoordinator.prepareIfNeeded(
                    from: sourceLanguageID,
                    to: targetLanguageID
                )
            }

            group.addTask {
                try await Task.sleep(nanoseconds: 30_000_000_000)
                throw LanguageResourcePreparationError.translationDownloadTimedOut
            }

            let result: Void? = try await group.next()
            group.cancelAll()
            _ = result
        }
    }

    @available(macOS 26.0, *)
    private func makeSpeechTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )
    }

    private func normalizedProgressValue(_ fractionCompleted: Double) -> Double? {
        guard fractionCompleted.isFinite, fractionCompleted >= 0 else {
            return nil
        }

        return min(max(fractionCompleted, 0), 1)
    }

    private func translationAvailabilityStatus(
        from sourceLanguageID: String,
        to targetLanguageID: String
    ) async -> LanguageAvailability.Status {
        guard #available(macOS 15.0, *) else {
            return .unsupported
        }

        let sourceLanguage = Locale.Language(
            identifier: translationLocaleIdentifier(for: sourceLanguageID)
        )
        let targetLanguage = Locale.Language(
            identifier: translationLocaleIdentifier(for: targetLanguageID)
        )
        let availability = LanguageAvailability()
        return await availability.status(from: sourceLanguage, to: targetLanguage)
    }

    private func upsertLanguageResourceStatus(_ status: LanguageResourceStatus) {
        if let existingIndex = languageResourceStatuses.firstIndex(where: { $0.id == status.id }) {
            languageResourceStatuses[existingIndex] = status
        } else {
            languageResourceStatuses.append(status)
        }

        languageResourceStatuses.sort { lhs, rhs in
            if lhs.kind.rawValue == rhs.kind.rawValue {
                return lhs.title < rhs.title
            }
            return lhs.kind.rawValue < rhs.kind.rawValue
        }
    }

    private func removeLanguageResourceStatus(id: String) {
        languageResourceStatuses.removeAll { $0.id == id }
    }

    private func openSystemSettings(for destination: LanguageResourceSystemSettingsDestination) {
        guard let url = URL(string: destination.urlString) else {
            return
        }

        if NSWorkspace.shared.open(url) == false,
           let fallbackURL = URL(string: "x-apple.systempreferences:") {
            _ = NSWorkspace.shared.open(fallbackURL)
        }
    }

    // MARK: - Draft handler

    private func handlePartialDraft(
        _ draft: DraftSegment?,
        source: InputSource,
        sourceLanguageID: String,
        targetLanguageID: String
    ) {
        guard liveTranscriptionSession != nil else { return }
        if let draft, isFinalizedDraftPromotionID(draft.segmentId) {
            return
        }

        let draftText = sanitizedDisplayText(draft?.sourceText ?? "")
        let draftPromotionID = draft?.segmentId
        if draftText.isEmpty {
            if isDraftPromotionPending() {
                return
            }
            scheduleDraftClear()
            return
        }

        cancelCommittedCaptionArchive()
        cancelPendingDraftClear()
        activeDraftSourceLanguageID = sourceLanguageID
        activeDraftTargetLanguageID = targetLanguageID
        overlayState?.draftSourceText = draftText
        overlayState?.draftStablePrefixLength = min(draft?.stablePrefixLength ?? 0, draftText.count)
        overlayState?.draftPromotionID = draftPromotionID
        overlayState?.sourceName = source.name
        overlayState?.clearDraftTranslationIfMismatched(
            sourceText: draftText,
            promotionID: draftPromotionID
        )

        dismissListeningPlaceholderIfNeeded()

        let stablePrefix = String(draftText.prefix(min(draft?.stablePrefixLength ?? 0, draftText.count)))
        lastDraftStablePrefix = stablePrefix

        guard draftText != lastDraftTranslationSource
                || draftPromotionID != lastDraftTranslationPromotionID
                || source.id != lastDraftSourceID else {
            return
        }
        lastDraftSourceID = source.id
        lastDraftTranslationSource = draftText
        lastDraftTranslationPromotionID = draftPromotionID

        if shouldReserveDraftTranslationSlot(
            sourceLanguageID: sourceLanguageID,
            targetLanguageID: targetLanguageID
        ) {
            scheduleDraftTranslation(
                for: draftText,
                promotionID: draftPromotionID,
                sourceLanguageID: sourceLanguageID,
                targetLanguageID: targetLanguageID
            )
        } else {
            draftTranslationTask?.cancel()
            draftTranslationTask = nil
            draftTranslationGeneration &+= 1
            overlayState?.setDraftTranslation(
                draftText,
                sourceText: draftText,
                promotionID: draftPromotionID
            )
        }
    }

    private func scheduleDraftClear() {
        draftClearTask?.cancel()
        draftClearGeneration &+= 1
        let generation = draftClearGeneration

        draftClearTask = Task { @MainActor [weak self] in
            guard let self else { return }

            do {
                try await Task.sleep(nanoseconds: Self.draftClearDelayNanoseconds)
            } catch {
                return
            }

            guard !Task.isCancelled,
                  liveTranscriptionSession != nil,
                  generation == draftClearGeneration else { return }

            clearDraftOverlay()
            scheduleCommittedCaptionArchiveIfNeeded()
        }
    }

    private func cancelPendingDraftClear() {
        draftClearTask?.cancel()
        draftClearTask = nil
        draftClearGeneration &+= 1
    }

    private func clearDraftOverlay() {
        draftClearTask?.cancel()
        draftClearTask = nil
        overlayState?.draftSourceText = nil
        overlayState?.draftStablePrefixLength = 0
        overlayState?.draftPromotionID = nil
        overlayState?.clearDraftTranslation()
        activeDraftSourceLanguageID = nil
        activeDraftTargetLanguageID = nil
        lastDraftSourceID = nil
        lastDraftStablePrefix = ""
        lastDraftTranslationSource = ""
        lastDraftTranslationPromotionID = nil
        draftTranslationTask?.cancel()
        draftTranslationTask = nil
        draftTranslationGeneration &+= 1
    }

    private func scheduleDraftTranslation(
        for text: String,
        promotionID: UUID?,
        sourceLanguageID: String,
        targetLanguageID: String
    ) {
        draftTranslationTask?.cancel()
        draftTranslationGeneration &+= 1
        let generation = draftTranslationGeneration
        draftTranslationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Keep draft translation responsive while still coalescing very fast ASR churn.
            do { try await Task.sleep(nanoseconds: 60_000_000) } catch { return }
            guard !Task.isCancelled, liveTranscriptionSession != nil else { return }

            guard generation == draftTranslationGeneration else { return }

            guard sourceLanguageID != targetLanguageID else {
                guard overlayState?.draftSourceText == text,
                      overlayState?.draftPromotionID == promotionID,
                      activeDraftSourceLanguageID == sourceLanguageID,
                      activeDraftTargetLanguageID == targetLanguageID else {
                    return
                }
                overlayState?.setDraftTranslation(
                    text,
                    sourceText: text,
                    promotionID: promotionID
                )
                return
            }

            // Runs until it completes or a newer draft supersedes it — the next
            // scheduleDraftTranslation call cancels this task, and the staleness
            // guards below drop results whose draft is no longer visible. A slow
            // translation that lands while the draft is still current is more
            // useful applied late than discarded on a fixed deadline.
            let translated = try? await translationCoordinator.translate(
                text,
                from: sourceLanguageID,
                to: targetLanguageID
            )

            guard !Task.isCancelled,
                  liveTranscriptionSession != nil,
                  generation == draftTranslationGeneration,
                  overlayState?.draftSourceText == text,
                  overlayState?.draftPromotionID == promotionID,
                  activeDraftSourceLanguageID == sourceLanguageID,
                  activeDraftTargetLanguageID == targetLanguageID else { return }
            if let translated {
                let resolvedTranslation = glossaryService.apply(to: translated, glossary: glossary)
                if shouldTreatAsMissingTranslation(
                    resolvedTranslation,
                    sourceText: text,
                    sourceLanguageID: sourceLanguageID,
                    targetLanguageID: targetLanguageID
                ) == false {
                    overlayState?.setDraftTranslation(
                        resolvedTranslation,
                        sourceText: text,
                        promotionID: promotionID
                    )
                }
            }
        }
    }

    // MARK: - Overlay history

    /// Archives the current committed caption, then clears the live overlay text.
    private func clearOverlayText() {
        if let currentCaption = currentCommittedCaptionHistoryPayload() {
            rememberArchivedCaption(
                sourceID: displayedCaption?.sourceID ?? "",
                sourceText: currentCaption.sourceText,
                promotionID: displayedCaption?.promotionID
            )
            appendOverlayHistoryEntry(
                captionID: displayedCaption?.id,
                translatedText: currentCaption.translatedText,
                sourceText: currentCaption.sourceText
            )
        }
        cancelCommittedCaptionArchive()
        clearDraftOverlay()
        overlayState?.translatedText = ""
        overlayState?.sourceText = ""
        overlayState?.committedCaptionID = nil
        overlayState?.committedPromotionID = nil
        displayedCaption = nil
        displayedCaptionLastVisualUpdateAt = Date.distantPast
        displayedCaptionLastVisualUpdateWasLateTranslation = false
    }

    /// Archives the currently committed caption into the scrollback history before
    /// the next sentence replaces it.
    private func capturePreviousCaption() {
        guard let currentCaption = currentCommittedCaptionHistoryPayload() else { return }
        rememberArchivedCaption(
            sourceID: displayedCaption?.sourceID ?? "",
            sourceText: currentCaption.sourceText,
            promotionID: displayedCaption?.promotionID
        )
        appendOverlayHistoryEntry(
            captionID: displayedCaption?.id,
            translatedText: currentCaption.translatedText,
            sourceText: currentCaption.sourceText
        )
    }

    private func updateCommittedOverlay(
        translatedText: String,
        sourceText: String,
        captionID: UUID? = nil,
        promotionID: UUID? = nil,
        bumpEpoch: Bool = false,
        lateTranslation: Bool = false
    ) {
        if bumpEpoch {
            overlayState?.captionEpoch = (overlayState?.captionEpoch ?? 0) + 1
        }

        overlayState?.translatedText = translatedText
        overlayState?.sourceText = sourceText
        if let captionID {
            overlayState?.committedCaptionID = captionID
        }
        if let promotionID {
            overlayState?.committedPromotionID = promotionID
        }
        displayedCaptionLastVisualUpdateAt = Date()
        displayedCaptionLastVisualUpdateWasLateTranslation = lateTranslation
    }

    // MARK: - Settings sync

    private func syncOverlayPreviewIfNeeded() {
        guard liveTranscriptionSession == nil else {
            return
        }

        guard isOverlayVisible || sessionState == .running else {
            return
        }

        let source = selectedSource ?? previewInputSource
        overlayState = makePreviewState(for: source)
        overlayHistoryScrollOffset = 0
    }

    private func handleSubtitleDisplayModeChange() {
        guard liveTranscriptionSession != nil else {
            return
        }

        if showsTranslatedSubtitle {
            let draftText = sanitizedDisplayText(overlayState?.draftSourceText ?? "")
            guard draftText.isEmpty == false else {
                scheduleCommittedCaptionArchiveIfNeeded()
                return
            }

            if let activeDraftSourceLanguageID,
               let activeDraftTargetLanguageID,
               shouldReserveDraftTranslationSlot(
                   sourceLanguageID: activeDraftSourceLanguageID,
                   targetLanguageID: activeDraftTargetLanguageID
               ) {
                scheduleDraftTranslation(
                    for: draftText,
                    promotionID: overlayState?.draftPromotionID,
                    sourceLanguageID: activeDraftSourceLanguageID,
                    targetLanguageID: activeDraftTargetLanguageID
                )
            } else {
                draftTranslationTask?.cancel()
                draftTranslationTask = nil
                draftTranslationGeneration &+= 1
                overlayState?.setDraftTranslation(
                    draftText,
                    sourceText: draftText,
                    promotionID: overlayState?.draftPromotionID
                )
            }
        } else {
            draftTranslationTask?.cancel()
            draftTranslationTask = nil
            draftTranslationGeneration &+= 1
            overlayState?.clearDraftTranslation()
        }

        scheduleCommittedCaptionArchiveIfNeeded()
    }

    private func makePreviewState(for source: InputSource) -> OverlayPreviewState {
        let sourceLanguageID = languageID(for: source)
        let targetLanguageID = outputLanguageIDForSource(source)
        let sourceText = sampleText(for: sourceLanguageID)
        let translatedText: String

        if sourceLanguageID == targetLanguageID {
            translatedText = sourceText
        } else {
            translatedText = sampleText(for: targetLanguageID)
        }

        return OverlayPreviewState(
            translatedText: translatedText,
            sourceText: sourceText,
            sourceName: source.name
        )
    }

    // MARK: - Caption queue

    private func enqueueRecognizedSentence(
        _ sentence: RecognizedSentence,
        source: InputSource,
        sourceLanguageID: String,
        targetLanguageID: String
    ) {
        #if DEBUG
        acceptedFinalDeliveryCountForTestingStorage += 1
        #endif
        let sourceText = sanitizedDisplayText(sentence.text)
        guard sourceText.isEmpty == false else {
            return
        }
        let capturedAt = Date()
        let correctionAudioPolicyEpoch = sourceCorrectionAudioPolicyEpochs[source.id, default: 0]
        let correctionAudioWAVData = providerAudioTransitionTokensBySourceID[source.id] == nil
            ? sentence.audioWAVData
            : nil

        if let promotionID = sentence.promotionSegmentID {
            guard isFinalizedDraftPromotionID(promotionID) == false else {
                return
            }

            let promotedDraftTranslation = promotedDraftTranslationSnapshot(for: sentence.promotionSegmentID)
            markDraftPromotionFinalized(promotionID)
            cancelCommittedCaptionArchive()

            guard shouldEnqueueRecognizedSentence(sourceText, sourceID: source.id, promotionID: promotionID) else {
                return
            }

            let caption = QueuedCaption(
                id: UUID(),
                promotionID: promotionID,
                sourceID: source.id,
                sourceText: sourceText,
                sourceName: source.name,
                sourceLanguageID: sourceLanguageID,
                targetLanguageID: targetLanguageID,
                promotedDraftTranslation: promotedDraftTranslation,
                capturedAt: capturedAt,
                audioWAVData: correctionAudioWAVData,
                correctionAudioPolicyEpoch: correctionAudioPolicyEpoch,
                wasAcceptedInNativeRealtime: CaptionEnhancementPolicy.mode(
                    for: source.id,
                    correction: correction.settings,
                    nativeRealtime: nativeRealtimeSettings
                ) == .nativeRealtime
            )

            rememberRecognizedSentence(sourceText, sourceID: source.id)
            pendingCaptions.append(caption)
            bindAcceptedNativeCaption(sentence, sourceText: sourceText, caption: caption)
            translateCaption(caption)
        } else {
            cancelCommittedCaptionArchive()

            guard shouldEnqueueRecognizedSentence(sourceText, sourceID: source.id) else {
                return
            }

            let caption = QueuedCaption(
                id: UUID(),
                promotionID: UUID(),
                sourceID: source.id,
                sourceText: sourceText,
                sourceName: source.name,
                sourceLanguageID: sourceLanguageID,
                targetLanguageID: targetLanguageID,
                promotedDraftTranslation: nil,
                capturedAt: capturedAt,
                audioWAVData: correctionAudioWAVData,
                correctionAudioPolicyEpoch: correctionAudioPolicyEpoch,
                wasAcceptedInNativeRealtime: CaptionEnhancementPolicy.mode(
                    for: source.id,
                    correction: correction.settings,
                    nativeRealtime: nativeRealtimeSettings
                ) == .nativeRealtime
            )

            rememberRecognizedSentence(sourceText, sourceID: source.id)
            pendingCaptions.append(caption)
            bindAcceptedNativeCaption(sentence, sourceText: sourceText, caption: caption)
            translateCaption(caption)
        }

        // Keep the currently displayed caption plus up to two fresh arrivals.
        // This avoids losing the first sentence when a single ASR result is split
        // into two back-to-back captions.
        while pendingCaptions.count > 3 {
            let dropped = pendingCaptions.remove(at: 1)
            invalidateNativeAcceptedCaption(id: dropped.id)
            captionTranslationTasks[dropped.id]?.cancel()
            captionTranslationTasks.removeValue(forKey: dropped.id)
            updateReadyCaptionTranslation(nil, for: dropped.id)
        }

        processCaptionQueueIfNeeded()

        // Record speech rate for speed-protection monitor
        let nowMs = Int(Date().timeIntervalSinceReferenceDate * 1000)
        Task { await speedMonitor.record(chars: sourceText.count, nowMs: nowMs) }

        if sessionState != .running {
            sessionState = .running
        }

        setStatus(.running(sourceName: activeSourceDisplayName))
    }

    private func bindAcceptedNativeCaption(
        _ sentence: RecognizedSentence,
        sourceText: String,
        caption: QueuedCaption
    ) {
        guard let provenance = sentence.audioProvenance,
              provenance.sampleInterval.lowerBound >= 0,
              provenance.sampleInterval.upperBound > provenance.sampleInterval.lowerBound,
              let context = nativeRealtimeCaptureContextsBySourceID[caption.sourceID],
              let input = nativeRealtimeInputsBySourceID[caption.sourceID],
              provenance.sampleInterval.lowerBound >= input.firstAvailableSampleIndex,
              input.sourceToken == provenance.sourceToken,
              input.generation == provenance.captureGeneration,
              context.sourceToken == input.sourceToken,
              context.captureGeneration == input.generation,
              !input.isConsumed,
              input.terminationError == nil,
              nativeContextIsCurrent(context) else { return }

        let captionID = caption.id
        let utteranceID = UUID().uuidString
        let evidence = RealtimeLocalASREvidence(
            sourceID: caption.sourceID,
            sourceToken: provenance.sourceToken,
            captureGeneration: provenance.captureGeneration,
            captionID: captionID,
            utteranceID: utteranceID,
            sampleInterval: provenance.sampleInterval,
            text: sourceText
        )
        let metadata = RealtimeAcceptedCaptionMetadata(
            sourceID: caption.sourceID,
            sourceToken: provenance.sourceToken,
            captureGeneration: provenance.captureGeneration,
            captionID: captionID,
            utteranceID: utteranceID,
            sourceLanguageID: caption.sourceLanguageID,
            targetLanguageID: caption.targetLanguageID,
            sampleInterval: provenance.sampleInterval,
            localASREvidence: evidence
        )
        var binding = NativeAcceptedCaptionBinding(metadata: metadata, context: context)
        if let readyIdentity = nativeRealtimeReadyIdentitiesBySourceID[caption.sourceID],
           readyIdentity.sourceToken == metadata.sourceToken,
           readyIdentity.captureGeneration == metadata.captureGeneration {
            binding.readyIdentity = readyIdentity
        }
        var sourceIDs = nativeAcceptedCaptionIDsBySourceID[caption.sourceID, default: []]
        while sourceIDs.count >= 128 {
            guard let evictIndex = sourceIDs.firstIndex(where: {
                guard let existing = nativeAcceptedCaptionBindingsByID[$0] else { return true }
                let pendingTransfer = nativePendingCaptionTransferIDsBySourceID[caption.sourceID, default: []].contains($0)
                let awaitingTerminal = existing.transferDisposition == .queued
                    && existing.terminalDisposition == nil
                    && !existing.terminalEventReceived
                let translatingCorrection = existing.nativeCorrectionTask != nil
                return !pendingTransfer && !awaitingTerminal && !translatingCorrection
            }) else { return }
            let evicted = sourceIDs.remove(at: evictIndex)
            invalidateNativeAcceptedCaption(id: evicted)
        }
        sourceIDs.append(caption.id)
        nativeAcceptedCaptionIDsBySourceID[caption.sourceID] = sourceIDs
        nativeAcceptedCaptionBindingsByID[caption.id] = binding

        if nativeRealtimeCaptureRegistrationsBySourceID[caption.sourceID] == RealtimeCaptureRegistration(
            sourceID: caption.sourceID,
            sourceToken: context.sourceToken,
            captureGeneration: context.captureGeneration
        ) {
            transferNativeAcceptedCaption(id: caption.id)
        } else {
            var staged = nativePendingCaptionTransferIDsBySourceID[caption.sourceID, default: []]
            guard staged.count < 8 else {
                invalidateNativeAcceptedCaption(id: caption.id)
                return
            }
            staged.append(caption.id)
            nativePendingCaptionTransferIDsBySourceID[caption.sourceID] = staged
        }
    }

    private func nativeContextIsCurrent(_ context: NativeRealtimeCaptureContext) -> Bool {
        sessionLifecycleGeneration == context.lifecycleGeneration
            && nativeRealtimeStartupGeneration == context.startupGeneration
            && nativeRealtimeSourceStartupGenerations[context.sourceID, default: 0]
                == context.sourceStartupGeneration
            && NativeSourceConfiguration(nativeRealtimeSettings, sourceID: context.sourceID)
                == context.nativeConfiguration
            && !nativeRealtimeRevokingSourceIDs.contains(context.sourceID)
    }

    private func nativeCaptureDidRegister(
        _ registration: RealtimeCaptureRegistration,
        lifecycleGeneration: Int,
        startupGeneration: Int,
        sourceStartupGenerations: [String: Int]
    ) {
        guard let context = nativeRealtimeCaptureContextsBySourceID[registration.sourceID],
              registration.sourceToken == context.sourceToken,
              registration.captureGeneration == context.captureGeneration,
              context.lifecycleGeneration == lifecycleGeneration,
              context.startupGeneration == startupGeneration,
              context.sourceStartupGeneration == sourceStartupGenerations[registration.sourceID],
              nativeContextIsCurrent(context),
              nativeRealtimeInputsBySourceID[registration.sourceID]?.isConsumed == false else {
            return
        }
        nativeRealtimeCaptureRegistrationsBySourceID[registration.sourceID] = registration
        let staged = nativePendingCaptionTransferIDsBySourceID.removeValue(forKey: registration.sourceID) ?? []
        for id in staged { transferNativeAcceptedCaption(id: id) }
    }

    private func nativeSourceDidBecomeReady(
        _ identity: RealtimeSourceReadyIdentity,
        lifecycleGeneration: Int,
        startupGeneration: Int,
        sourceStartupGenerations: [String: Int]
    ) {
        guard let context = nativeRealtimeCaptureContextsBySourceID[identity.sourceID],
              identity.sourceToken == context.sourceToken,
              identity.captureGeneration == context.captureGeneration,
              context.lifecycleGeneration == lifecycleGeneration,
              context.startupGeneration == startupGeneration,
              context.sourceStartupGeneration == sourceStartupGenerations[identity.sourceID],
              nativeContextIsCurrent(context) else { return }
        nativeRealtimeReadyIdentitiesBySourceID[identity.sourceID] = identity
        for id in nativeAcceptedCaptionIDsBySourceID[identity.sourceID, default: []] {
            guard var binding = nativeAcceptedCaptionBindingsByID[id],
                  binding.context.sourceToken == identity.sourceToken,
                  binding.context.captureGeneration == identity.captureGeneration else { continue }
            binding.readyIdentity = identity
            let earlyEvents = binding.earlyEvents
            binding.earlyEvents.removeAll(keepingCapacity: true)
            nativeAcceptedCaptionBindingsByID[id] = binding
            for event in earlyEvents {
                nativeCaptionEventDidArrive(event)
            }
        }
    }

    private func nativeCaptionEventDidArrive(_ event: RealtimeCaptionEventEnvelope) {
        guard var binding = nativeAcceptedCaptionBindingsByID[event.captionID],
              binding.metadata.sourceID == event.sourceID,
              binding.metadata.sourceToken == event.sourceToken,
              binding.metadata.captureGeneration == event.captureGeneration,
              binding.metadata.captionID == event.captionID,
              binding.metadata.utteranceID == event.utteranceID,
              binding.metadata.sourceLanguageID == event.sourceLanguageID,
              binding.metadata.targetLanguageID == event.targetLanguageID,
              nativeBindingIsCurrent(binding, requireTrustedReady: false) else { return }

        if let readyIdentity = binding.readyIdentity {
            guard readyIdentity.sourceID == event.sourceID,
                  readyIdentity.sourceToken == event.sourceToken,
                  readyIdentity.captureGeneration == event.captureGeneration,
                  readyIdentity.alias == event.sourceAlias,
                  readyIdentity.driverGeneration == event.driverGeneration else { return }
        } else {
            let sourceEarlyEventCount = nativeAcceptedCaptionIDsBySourceID[event.sourceID, default: []]
                .compactMap { nativeAcceptedCaptionBindingsByID[$0]?.earlyEvents.count }
                .reduce(0, +)
            guard binding.earlyEvents.count < 8, sourceEarlyEventCount < 8 else { return }
            binding.earlyEvents.append(event)
            nativeAcceptedCaptionBindingsByID[event.captionID] = binding
            return
        }

        switch event.kind {
        case .correctedText(let text):
            applyNativeCorrectedSource(text, to: event.captionID)
        case .utteranceCompleted:
            binding.terminalEventReceived = true
            nativeAcceptedCaptionBindingsByID[event.captionID] = binding
        case .suggestion:
            break
        }
    }

    private func nativeBindingIsCurrent(
        _ binding: NativeAcceptedCaptionBinding,
        requireTrustedReady: Bool
    ) -> Bool {
        let metadata = binding.metadata
        guard nativeAcceptedCaptionBindingsByID[metadata.captionID]?.metadata == metadata,
              nativeAcceptedCaptionBindingsByID[metadata.captionID]?.context == binding.context,
              nativeContextIsCurrent(binding.context),
              CaptionEnhancementPolicy.mode(
                for: metadata.sourceID,
                correction: correction.settings,
                nativeRealtime: nativeRealtimeSettings
              ) == .nativeRealtime,
              let input = nativeRealtimeInputsBySourceID[metadata.sourceID],
              input.sourceToken == metadata.sourceToken,
              input.generation == metadata.captureGeneration,
              !input.isConsumed,
              input.terminationError == nil else { return false }
        if requireTrustedReady {
            guard let readyIdentity = binding.readyIdentity,
                  nativeRealtimeReadyIdentitiesBySourceID[metadata.sourceID] == readyIdentity else { return false }
        }
        return true
    }

    private func applyNativeCorrectedSource(_ text: String, to captionID: UUID) {
        guard let binding = nativeAcceptedCaptionBindingsByID[captionID],
              nativeBindingIsCurrent(binding, requireTrustedReady: true) else { return }
        let correctedSource = sanitizedDisplayText(text)
        guard correctedSource.isEmpty == false else { return }

        correctedCaptionIDs.insert(captionID)
        let revision = UUID()
        binding.nativeCorrectionTask?.cancel()
        var updatedBinding = binding
        updatedBinding.nativeCorrectionRevision = revision
        updatedBinding.nativeCorrectedSourceText = correctedSource
        updatedBinding.nativeCorrectedTranslatedText = nil
        updatedBinding.nativeCorrectionTranslationState = .pending
        updatedBinding.nativeCorrectionTask = nil
        nativeAcceptedCaptionBindingsByID[captionID] = updatedBinding
        writeNativeEffectiveCaption(updatedBinding)

        if binding.metadata.sourceLanguageID == binding.metadata.targetLanguageID {
            updatedBinding.nativeCorrectedTranslatedText = correctedSource
            updatedBinding.nativeCorrectionTranslationState = .ready
            nativeAcceptedCaptionBindingsByID[captionID] = updatedBinding
            writeNativeEffectiveCaption(updatedBinding)
            return
        }

        let metadata = binding.metadata
        let context = binding.context
        let readyIdentity = binding.readyIdentity
        let translationCoordinator = self.translationCoordinator
        let glossaryService = self.glossaryService
        let glossary = self.glossary
        #if DEBUG
        let testTranslationOperation = translationOperationForTesting
        #endif
        let translationTask = Task { @MainActor [weak self, translationCoordinator, glossaryService] in
            let raw: String?
            do {
                #if DEBUG
                if let testTranslationOperation {
                    raw = try await testTranslationOperation(
                        correctedSource,
                        metadata.sourceLanguageID,
                        metadata.targetLanguageID
                    )
                } else {
                    raw = try await translationCoordinator.translate(
                        correctedSource,
                        from: metadata.sourceLanguageID,
                        to: metadata.targetLanguageID
                    )
                }
                #else
                raw = try await translationCoordinator.translate(
                    correctedSource,
                    from: metadata.sourceLanguageID,
                    to: metadata.targetLanguageID
                )
                #endif
            } catch {
                raw = nil
            }
            guard !Task.isCancelled, let self,
                  let current = self.nativeAcceptedCaptionBindingsByID[captionID],
                  current.metadata == metadata,
                  current.context == context,
                  current.readyIdentity == readyIdentity,
                  current.nativeCorrectionRevision == revision,
                  self.nativeBindingIsCurrent(current, requireTrustedReady: true) else { return }

            var result = current
            if let raw {
                let translated = self.sanitizedDisplayText(glossaryService.apply(to: raw, glossary: glossary))
                if !translated.isEmpty,
                   !self.shouldTreatAsMissingTranslation(
                    translated,
                    sourceText: correctedSource,
                    sourceLanguageID: metadata.sourceLanguageID,
                    targetLanguageID: metadata.targetLanguageID
                   ) {
                    result.nativeCorrectedTranslatedText = translated
                    result.nativeCorrectionTranslationState = .ready
                } else {
                    result.nativeCorrectedTranslatedText = nil
                    result.nativeCorrectionTranslationState = .failed
                }
            } else {
                result.nativeCorrectedTranslatedText = nil
                result.nativeCorrectionTranslationState = .failed
            }
            result.nativeCorrectionTask = nil
            self.nativeAcceptedCaptionBindingsByID[captionID] = result
            self.writeNativeEffectiveCaption(result)
        }
        updatedBinding.nativeCorrectionTask = translationTask
        nativeAcceptedCaptionBindingsByID[captionID] = updatedBinding
    }

    private func writeNativeEffectiveCaption(_ binding: NativeAcceptedCaptionBinding) {
        guard let sourceText = binding.nativeCorrectedSourceText else { return }
        let translatedText: String
        switch binding.nativeCorrectionTranslationState {
        case .none, .pending, .failed:
            translatedText = ""
        case .ready:
            translatedText = binding.nativeCorrectedTranslatedText ?? ""
        }
        if let index = transcriptEntries.firstIndex(where: { $0.id == binding.metadata.captionID }) {
            transcriptEntries[index].correctedSourceText = sourceText
            transcriptEntries[index].correctedTranslatedText = binding.nativeCorrectedTranslatedText
            transcriptEntries[index].nativeCorrectedTranslationState = binding.nativeCorrectionTranslationState
        }
        guard var state = overlayState else { return }
        if state.committedCaptionID == binding.metadata.captionID {
            state.sourceText = sourceText
            state.translatedText = translatedText
            overlayState = state
        }
        if let index = state.history.firstIndex(where: { $0.id == binding.metadata.captionID }) {
            state.history[index].sourceText = sourceText
            state.history[index].translatedText = translatedText
            overlayState = state
        }
    }

    private func nativeCorrectionBindingForCurrentCaption(_ captionID: UUID) -> NativeAcceptedCaptionBinding? {
        guard let binding = nativeAcceptedCaptionBindingsByID[captionID],
              binding.nativeCorrectionTranslationState != .none,
              nativeAcceptedCaptionBindingsByID[captionID]?.metadata == binding.metadata else { return nil }
        return binding
    }

    private func effectiveCaptionValues(
        captionID: UUID,
        fallbackSource: String,
        fallbackTranslation: String,
        preserveAcceptedNativeFact: Bool = false
    ) -> (source: String, translation: String) {
        if let binding = nativeCorrectionBindingForCurrentCaption(captionID) {
            return (
                binding.nativeCorrectedSourceText ?? fallbackSource,
                nativeEffectiveTranslation(for: binding, localTranslation: fallbackTranslation)
            )
        }
        if let entry = transcriptEntries.first(where: { $0.id == captionID }),
           entry.nativeCorrectedTranslationState != .none {
            return (entry.sourceText, entry.translatedText)
        }
        if preserveAcceptedNativeFact,
           let retained = retainedAcceptedNativeCaptionValues(for: captionID) {
            return retained
        }
        return (fallbackSource, fallbackTranslation)
    }

    /// Keeps an already accepted native correction effective while its local queue
    /// write completes after transcript clearing removed the binding and entry marker.
    private func retainedAcceptedNativeCaptionValues(for captionID: UUID) -> (source: String, translation: String)? {
        guard correctedCaptionIDs.contains(captionID) else { return nil }
        if overlayState?.committedCaptionID == captionID,
           let state = overlayState {
            return (state.sourceText, state.translatedText)
        }
        if let history = overlayState?.history.last(where: { $0.id == captionID }) {
            return (history.sourceText, history.translatedText)
        }
        return nil
    }

    private func restoreRetainedNativeCorrectionMarker(for captionID: UUID, wasAcceptedInNativeRealtime: Bool) {
        guard wasAcceptedInNativeRealtime,
              let retained = retainedAcceptedNativeCaptionValues(for: captionID),
              let index = transcriptEntries.firstIndex(where: { $0.id == captionID }) else { return }
        guard transcriptEntries[index].nativeCorrectedTranslationState == .none else { return }
        transcriptEntries[index].correctedSourceText = retained.source
        transcriptEntries[index].correctedTranslatedText = retained.translation
        transcriptEntries[index].nativeCorrectedTranslationState = retained.translation.isEmpty ? .failed : .ready
    }

    private func nativeEffectiveTranslation(
        for binding: NativeAcceptedCaptionBinding?,
        localTranslation: String
    ) -> String {
        guard let binding else { return localTranslation }
        switch binding.nativeCorrectionTranslationState {
        case .none:
            return localTranslation
        case .pending, .failed:
            return ""
        case .ready:
            return binding.nativeCorrectedTranslatedText ?? ""
        }
    }

    #if DEBUG
    func deliverNativeCaptureRegistrationForTesting(_ registration: RealtimeCaptureRegistration) {
        nativeCaptureDidRegister(
            registration,
            lifecycleGeneration: sessionLifecycleGeneration,
            startupGeneration: nativeRealtimeStartupGeneration,
            sourceStartupGenerations: nativeRealtimeSourceStartupGenerations
        )
    }
    #endif

    private func nativeCaptionDispositionDidArrive(
        _ metadata: RealtimeAcceptedCaptionMetadata,
        disposition: RealtimeCaptionSubmissionDisposition
    ) {
        guard var binding = nativeAcceptedCaptionBindingsByID[metadata.captionID],
              binding.metadata == metadata,
              nativeContextIsCurrent(binding.context) else { return }
        binding.terminalDisposition = disposition
        nativeAcceptedCaptionBindingsByID[metadata.captionID] = binding
    }

    private func transferNativeAcceptedCaption(id: UUID) {
        guard nativeCaptionTransferTasksByID[id] == nil,
              let binding = nativeAcceptedCaptionBindingsByID[id],
              nativeContextIsCurrent(binding.context),
              nativeRealtimeCaptureRegistrationsBySourceID[binding.metadata.sourceID] == RealtimeCaptureRegistration(
                sourceID: binding.metadata.sourceID,
                sourceToken: binding.metadata.sourceToken,
                captureGeneration: binding.metadata.captureGeneration
              ) else { return }
        var pendingIDs = nativePendingCaptionTransferIDsBySourceID[binding.metadata.sourceID, default: []]
        guard pendingIDs.contains(id) || pendingIDs.count < 8 else {
            invalidateNativeAcceptedCaption(id: id)
            return
        }
        if !pendingIDs.contains(id) {
            pendingIDs.append(id)
            nativePendingCaptionTransferIDsBySourceID[binding.metadata.sourceID] = pendingIDs
        }
        let metadata = binding.metadata
        let coordinator = nativeRealtimeSessionCoordinator
        #if DEBUG
        let pauseForTesting = nativeCaptionTransferPauseForTesting
        #endif
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            #if DEBUG
            if let pauseForTesting { await pauseForTesting() }
            #endif
            guard !Task.isCancelled else { return }
            let disposition = await coordinator.submitAcceptedCaption(metadata)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self,
                      self.nativeAcceptedCaptionBindingsByID[id]?.metadata == binding.metadata,
                      self.nativeAcceptedCaptionBindingsByID[id]?.context == binding.context,
                      self.nativeContextIsCurrent(binding.context) else { return }
                guard var updatedBinding = self.nativeAcceptedCaptionBindingsByID[id] else { return }
                updatedBinding.transferDisposition = disposition
                self.nativeAcceptedCaptionBindingsByID[id] = updatedBinding
                self.nativeCaptionTransferTasksByID.removeValue(forKey: id)
                self.nativePendingCaptionTransferIDsBySourceID[metadata.sourceID]?.removeAll { $0 == id }
                // Disposition is advisory; local captions remain intact.
                _ = disposition
            }
        }
        nativeCaptionTransferTasksByID[id] = task
    }

    private func invalidateNativeAcceptedCaption(id: UUID) {
        let sourceID = nativeAcceptedCaptionBindingsByID[id]?.metadata.sourceID
        nativeCaptionTransferTasksByID.removeValue(forKey: id)?.cancel()
        nativeAcceptedCaptionBindingsByID[id]?.nativeCorrectionTask?.cancel()
        nativeAcceptedCaptionBindingsByID.removeValue(forKey: id)
        if let sourceID {
            nativeAcceptedCaptionIDsBySourceID[sourceID]?.removeAll { $0 == id }
            nativePendingCaptionTransferIDsBySourceID[sourceID]?.removeAll { $0 == id }
        }
    }

    private func invalidateNativeAcceptedCaptions(sourceID: String) {
        let ids = nativeAcceptedCaptionIDsBySourceID.removeValue(forKey: sourceID) ?? []
        for id in ids {
            nativeCaptionTransferTasksByID.removeValue(forKey: id)?.cancel()
            nativeAcceptedCaptionBindingsByID[id]?.nativeCorrectionTask?.cancel()
        }
        ids.forEach { nativeAcceptedCaptionBindingsByID.removeValue(forKey: $0) }
        nativePendingCaptionTransferIDsBySourceID.removeValue(forKey: sourceID)
        nativeRealtimeCaptureRegistrationsBySourceID.removeValue(forKey: sourceID)
        nativeRealtimeReadyIdentitiesBySourceID.removeValue(forKey: sourceID)
    }

    private func invalidateAllNativeAcceptedCaptions() {
        for task in nativeCaptionTransferTasksByID.values { task.cancel() }
        for binding in nativeAcceptedCaptionBindingsByID.values { binding.nativeCorrectionTask?.cancel() }
        nativeCaptionTransferTasksByID.removeAll()
        nativeAcceptedCaptionBindingsByID.removeAll()
        nativeAcceptedCaptionIDsBySourceID.removeAll()
        nativePendingCaptionTransferIDsBySourceID.removeAll()
    }

    private func refreshCaptionTranslations() {
        guard liveTranscriptionSession != nil else {
            return
        }

        cancelCaptionTranslations()
        readyCaptionTranslations.removeAll()

        for caption in pendingCaptions {
            translateCaption(caption)
        }

        if let displayedCaption {
            captionRefreshTask?.cancel()
            captionRefreshTask = Task { @MainActor [weak self] in
                guard let self else {
                    return
                }

                let translatedText = await translatedText(for: displayedCaption)
                guard Task.isCancelled == false,
                      liveTranscriptionSession != nil,
                      self.displayedCaption?.id == displayedCaption.id else {
                    return
                }

                let translationExpected = displayedCaption.sourceLanguageID != displayedCaption.targetLanguageID
                let resolvedTranslation = translationExpected
                    ? (translatedText ?? "")
                    : displayedCaption.sourceText

                upsertTranscriptEntry(
                    id: displayedCaption.id,
                    sourceID: displayedCaption.sourceID,
                    sourceName: displayedCaption.sourceName,
                    sourceLanguageID: displayedCaption.sourceLanguageID,
                    targetLanguageID: displayedCaption.targetLanguageID,
                    sourceText: displayedCaption.sourceText,
                    translatedText: resolvedTranslation
                )
                if let nativeCorrection = nativeCorrectionBindingForCurrentCaption(displayedCaption.id) {
                    writeNativeEffectiveCaption(nativeCorrection)
                } else {
                    restoreRetainedNativeCorrectionMarker(
                        for: displayedCaption.id,
                        wasAcceptedInNativeRealtime: displayedCaption.wasAcceptedInNativeRealtime
                    )
                }
                guard correctedCaptionIDs.contains(displayedCaption.id) == false else {
                    return
                }
                let effectiveValues = effectiveCaptionValues(
                    captionID: displayedCaption.id,
                    fallbackSource: displayedCaption.sourceText,
                    fallbackTranslation: resolvedTranslation,
                    preserveAcceptedNativeFact: displayedCaption.wasAcceptedInNativeRealtime
                )
                updateCommittedOverlay(
                    translatedText: effectiveValues.translation,
                    sourceText: effectiveValues.source,
                    captionID: displayedCaption.id,
                    lateTranslation: translationExpected && effectiveValues.translation.isEmpty == false
                )
            }
        }
    }

    private func shouldReserveDraftTranslationSlot(
        sourceLanguageID: String,
        targetLanguageID: String
    ) -> Bool {
        showsTranslatedSubtitle && sourceLanguageID != targetLanguageID
    }

    var shouldReserveDraftTranslationSlot: Bool {
        guard let activeDraftSourceLanguageID,
              let activeDraftTargetLanguageID else {
            return false
        }
        return shouldReserveDraftTranslationSlot(
            sourceLanguageID: activeDraftSourceLanguageID,
            targetLanguageID: activeDraftTargetLanguageID
        )
    }

    var transcriptSourceLanguageID: String {
        transcriptInputLanguageID ?? inputLanguageID
    }

    var transcriptTargetLanguageID: String {
        transcriptOutputLanguageID ?? outputLanguageID
    }

    var hasTranscript: Bool {
        transcriptEntries.isEmpty == false
    }

    func assistantTranscriptSnapshot() -> AssistantTranscriptSnapshot {
        let sources = activeSources.isEmpty ? selectedSources : activeSources
        let resolvedLanguages = transcriptLanguageIDs(for: sources)
        let resolvedInputLanguageID = resolvedLanguages.source
        let resolvedOutputLanguageID = resolvedLanguages.target
        return AssistantTranscriptSnapshot(
            sourceName: selectedSourceDisplayName,
            inputLanguageID: resolvedInputLanguageID,
            inputLanguageName: languageName(for: resolvedInputLanguageID),
            outputLanguageID: resolvedOutputLanguageID,
            outputLanguageName: languageName(for: resolvedOutputLanguageID),
            entries: transcriptEntries.map {
                AssistantTranscriptEntry(
                    timestamp: $0.timestamp,
                    sourceName: $0.sourceName,
                    sourceLanguageID: $0.sourceLanguageID,
                    sourceLanguageName: languageName(for: $0.sourceLanguageID),
                    targetLanguageID: $0.targetLanguageID,
                    targetLanguageName: languageName(for: $0.targetLanguageID),
                    sourceText: $0.sourceText,
                    translatedText: $0.translatedText
                )
            }
        )
    }

    func requestAssistant(_ action: AssistantAction) {
        assistant.request(action, snapshot: assistantTranscriptSnapshot())
    }

    private func synchronizeAssistantOverlayPresentation(
        overlayMode: OverlayViewMode,
        replies: [AssistantReply]
    ) {
        // Subtitle state owns its own visibility. Assistant publisher updates only
        // coordinate a reply-only overlay, so an explicit user hide remains hidden
        // until the next assistant state change.
        guard overlayState == nil else {
            return
        }
        let shouldShowReplyOnlyOverlay = overlayMode == .assistantReplies && replies.isEmpty == false
        guard isOverlayVisible != shouldShowReplyOnlyOverlay else {
            return
        }
        isOverlayVisible = shouldShowReplyOnlyOverlay
    }

    func transcriptText(isTranslation: Bool) -> String {
        transcriptEntries
            .map { isTranslation ? $0.translatedText : $0.sourceText }
            .filter { $0.isEmpty == false }
            .joined(separator: "\n")
    }

    func clearTranscript() {
        invalidateAllNativeAcceptedCaptions()
        transcriptEntries.removeAll()
        transcriptGeneration &+= 1
        pruneCorrectionCaptionTracking()
    }

    #if DEBUG
    // Test seams keep transcript production APIs read-only while allowing integration
    // tests to assert the assistant snapshot bridge deterministically.
    func replaceTranscriptEntriesForTesting(_ entries: [TranscriptEntry]) {
        transcriptEntries = entries
        transcriptGeneration &+= 1
    }

    func upsertTranscriptEntryForTesting(
        id: UUID,
        sourceText: String,
        translatedText: String
    ) {
        if let entry = transcriptEntries.first(where: { $0.id == id }) {
            upsertTranscriptEntry(
                id: id,
                sourceID: entry.sourceID,
                sourceName: entry.sourceName,
                sourceLanguageID: entry.sourceLanguageID,
                targetLanguageID: entry.targetLanguageID,
                sourceText: sourceText,
                translatedText: translatedText
            )
        } else {
            upsertTranscriptEntry(
                id: id,
                sourceID: selectedSourceID ?? "unknown",
                sourceName: selectedSourceDisplayName,
                sourceLanguageID: inputLanguageID,
                targetLanguageID: outputLanguageID,
                sourceText: sourceText,
                translatedText: translatedText
            )
        }
    }

    func beginCorrectionSessionForTesting() {
        beginCorrectionSession()
    }

    func shouldTreatAsMissingTranslationForTesting(
        _ translatedText: String,
        sourceText: String,
        sourceLanguageID: String,
        targetLanguageID: String
    ) -> Bool {
        shouldTreatAsMissingTranslation(
            translatedText,
            sourceText: sourceText,
            sourceLanguageID: sourceLanguageID,
            targetLanguageID: targetLanguageID
        )
    }

    func setSessionResourcePreparationOperationForTesting(
        _ operation: @escaping @MainActor () async -> Void
    ) {
        sessionResourcePreparationOperationForTesting = operation
    }

    func setLiveTranscriptionSessionFactoryForTesting(
        _ factory: @escaping @MainActor () -> LiveTranscriptionSession
    ) {
        liveTranscriptionSessionFactoryForTesting = factory
    }

    func pauseNextNativeCoordinatorRegistrationForTesting() -> NativeRegistrationGateForTesting {
        let gate = NativeRegistrationGateForTesting()
        nativeRegistrationGateForTesting = gate
        return gate
    }

    func pauseCaptionTranslationForTesting(_ operation: @escaping @MainActor () async -> Void) {
        captionTranslationPauseForTesting = operation
    }

    func pauseBeforeNextCaptionQueueInitialWriteForTesting(
        _ operation: @escaping @MainActor () async -> Void
    ) {
        captionQueueInitialWritePauseForTesting = operation
    }

    func nativeCorrectionSnapshotForTesting(
        captionID: UUID
    ) -> (sourceText: String?, translatedText: String?, state: NativeCorrectedTranslationState)? {
        guard let binding = nativeAcceptedCaptionBindingsByID[captionID] else { return nil }
        return (
            binding.nativeCorrectedSourceText,
            binding.nativeCorrectedTranslatedText,
            binding.nativeCorrectionTranslationState
        )
    }

    func setTranslationOperationForTesting(
        _ operation: @escaping @MainActor (String, String, String) async throws -> String?
    ) {
        translationOperationForTesting = operation
    }

    func pauseNextNativeSourceReadyHandlingForTesting(
        _ operation: @escaping @MainActor () async -> Void
    ) {
        nativeSourceReadyPauseForTesting = operation
    }

    func nativeSourceReadyTaskSnapshotForTesting(sourceID: String) -> Task<Void, Never>? {
        nativeSourceReadyTasksForTesting[sourceID]
    }

    func pauseNativeCaptionTransfersForTesting(_ operation: @escaping @MainActor () async -> Void) {
        nativeCaptionTransferPauseForTesting = operation
    }

    var correctionSessionIsActiveForTesting: Bool {
        correctionSessionIsActive
    }

    func registeredLiveSessionForTesting(sourceID: String) -> LiveTranscriptionSession? {
        liveTranscriptionSessionsBySourceID[sourceID]
    }

    @discardableResult
    func commitLocalCaptionForTesting(
        source: InputSource,
        original: String,
        translation: String,
        audioWAVData: Data?,
        capturedAt: Date = Date()
    ) -> UUID {
        let caption = makeQueuedCaptionForTesting(
            source: source,
            original: original,
            audioWAVData: audioWAVData,
            capturedAt: capturedAt
        )
        commitLocalCaptionForTesting(caption, translation: translation)
        return caption.id
    }

    @discardableResult
    func enqueuePendingLocalCaptionForTesting(
        source: InputSource,
        original: String,
        audioWAVData: Data?,
        capturedAt: Date = Date()
    ) -> UUID {
        let caption = makeQueuedCaptionForTesting(
            source: source,
            original: original,
            audioWAVData: audioWAVData,
            capturedAt: capturedAt
        )
        pendingCaptions.append(caption)
        return caption.id
    }

    func finalizePendingLocalCaptionForTesting(captionID: UUID, translation: String) {
        guard let index = pendingCaptions.firstIndex(where: { $0.id == captionID }) else { return }
        let caption = pendingCaptions[index]
        commitLocalCaptionForTesting(caption, translation: translation)
        pendingCaptions.removeAll { $0.id == captionID }
    }

    func applyLocalTranslationForTesting(_ translation: String, captionID: UUID) {
        applyLateCaptionTranslation(translation, for: captionID)
    }

    func registerSuccessfulLiveSessionForTesting(
        _ session: LiveTranscriptionSession,
        source: InputSource,
        deliverRecognizedSentences: Bool = false
    ) {
        if deliverRecognizedSentences {
            session.setTranscriptHandlerForTesting { [weak self] sentence in
                guard let self else { return }
                enqueueRecognizedSentence(
                    sentence,
                    source: source,
                    sourceLanguageID: languageID(for: source),
                    targetLanguageID: outputLanguageIDForSource(source)
                )
            }
        }
        if liveTranscriptionSessions.contains(where: { $0 === session }) == false {
            liveTranscriptionSessions.append(session)
        }
        liveTranscriptionSession = liveTranscriptionSessions.first
        if activeSources.contains(source) == false {
            activeSources.append(source)
        }
        registerCorrectionAudioControl(session, sourceID: source.id)
    }

    func failLiveSessionForTesting() {
        handleFatalSessionError("Synthetic fatal failure", sourceName: activeSourceDisplayName)
    }

    func completeFullStartupFailureForTesting() {
        invalidateSessionLifecycleGeneration()
        endCorrectionSessionAndClearLiveAudio()
        stopLiveTranscriptionSessions()
    }

    var liveTranscriptionSessionCountForTesting: Int {
        liveTranscriptionSessionsBySourceID.count
    }

    var correctedCaptionCountForTesting: Int {
        correctedCaptionIDs.count
    }

    var overlayHistoryLimitForTesting: Int {
        Self.overlayHistoryLimit
    }

    var pendingCaptionCountForTesting: Int {
        pendingCaptions.count
    }

    var pendingCaptionIDsForTesting: Set<UUID> {
        Set(pendingCaptions.map(\.id))
    }

    var submittedCorrectionCaptionIDsForTesting: Set<UUID> {
        Set(submittedCorrectionSourceIDsByCaptionID.keys)
    }

    var correctionResultReceiptCountForTesting: Int {
        correctionResultReceiptCountForTestingStorage
    }

    var acceptedFinalDeliveryCountForTesting: Int {
        acceptedFinalDeliveryCountForTestingStorage
    }

    var nativeAcceptedBindingStateForTesting: (Int, Int, Int) {
        (nativeAcceptedCaptionBindingsByID.count,
         nativePendingCaptionTransferIDsBySourceID.values.reduce(0) { $0 + $1.count },
         nativeRealtimeCaptureRegistrationsBySourceID.count)
    }

    func nativeAcceptedMetadataForTesting(sourceID: String) async -> RealtimeAcceptedCaptionMetadata? {
        await nativeRealtimeSessionCoordinator.acceptedCaptionMetadataForTesting(sourceID: sourceID)
    }

    func nativeAcceptedBindingsForTesting(sourceID: String) -> [RealtimeAcceptedCaptionMetadata] {
        nativeAcceptedCaptionIDsBySourceID[sourceID, default: []].compactMap {
            nativeAcceptedCaptionBindingsByID[$0]?.metadata
        }
    }

    func localCaptionWasEnqueuedForTesting(_ sourceText: String) -> Bool {
        pendingCaptions.contains(where: { $0.sourceText == sourceText })
            || displayedCaption?.sourceText == sourceText
            || transcriptEntries.contains(where: { $0.sourceText == sourceText })
    }

    func localCaptionIDForTesting(sourceText: String) -> UUID? {
        pendingCaptions.first(where: { $0.sourceText == sourceText })?.id
            ?? displayedCaption.flatMap { $0.sourceText == sourceText ? $0.id : nil }
            ?? transcriptEntries.first(where: { $0.localSourceText == sourceText })?.id
    }

    func nativeReadyIdentityForTesting(sourceID: String) -> RealtimeSourceReadyIdentity? {
        nativeRealtimeReadyIdentitiesBySourceID[sourceID]
    }

    func nativeAcceptedReadyIdentityForTesting(captionID: UUID) -> RealtimeSourceReadyIdentity? {
        nativeAcceptedCaptionBindingsByID[captionID]?.readyIdentity
    }

    func nativeAcceptedTransferDispositionForTesting(
        captionID: UUID
    ) -> RealtimeCaptionSubmissionDisposition? {
        nativeAcceptedCaptionBindingsByID[captionID]?.transferDisposition
    }

    func nativeCaptionTransferTasksSnapshotForTesting() -> [Task<Void, Never>] {
        Array(nativeCaptionTransferTasksByID.values)
    }

    func captionTranslationTasksSnapshotForTesting() -> [Task<Void, Never>] {
        Array(captionTranslationTasks.values)
    }

    func captionDisplayTaskSnapshotForTesting() -> Task<Void, Never>? {
        captionDisplayTask
    }

    func refreshCaptionTranslationsForTesting() {
        refreshCaptionTranslations()
    }

    func captionRefreshTaskSnapshotForTesting() -> Task<Void, Never>? {
        captionRefreshTask
    }

    func committedCaptionArchiveTaskSnapshotForTesting() -> Task<Void, Never>? {
        committedCaptionArchiveTask
    }

    func cancelCommittedCaptionArchiveForTesting() {
        cancelCommittedCaptionArchive()
    }

    func nativeCorrectionTasksSnapshotForTesting() -> [Task<Void, Never>] {
        nativeAcceptedCaptionBindingsByID.values.compactMap(\.nativeCorrectionTask)
    }

    func nativeEarlyEventCountForTesting(sourceID: String) -> Int {
        nativeAcceptedCaptionIDsBySourceID[sourceID, default: []]
            .compactMap { nativeAcceptedCaptionBindingsByID[$0]?.earlyEvents.count }
            .reduce(0, +)
    }

    func nativeTerminalEventReceivedForTesting(captionID: UUID) -> Bool {
        nativeAcceptedCaptionBindingsByID[captionID]?.terminalEventReceived ?? false
    }

    func deliverNativeCaptionEventForTesting(_ event: RealtimeCaptionEventEnvelope) {
        nativeCaptionEventDidArrive(event)
    }

    func captionTranslationTaskForTesting(captionID: UUID) -> Task<Void, Never>? {
        captionTranslationTasks[captionID]
    }

    func nativeCaptionTransferTaskForTesting(captionID: UUID) -> Task<Void, Never>? {
        nativeCaptionTransferTasksByID[captionID]
    }

    var nativeCaptureIdentitiesForTesting: [String: (UUID, UInt64)] {
        nativeRealtimeInputsBySourceID.mapValues { ($0.sourceToken, $0.generation) }
    }

    func finishNativeCaptureInputForTesting(
        sourceID: String,
        error: RealtimePCM16AudioStreamError
    ) {
        nativeRealtimeInputsBySourceID[sourceID]?.finish(error: error)
    }

    func nativeCaptureInputStateForTesting(
        sourceID: String
    ) -> (isConsumed: Bool, terminationError: RealtimePCM16AudioStreamError?)? {
        guard let input = nativeRealtimeInputsBySourceID[sourceID] else { return nil }
        return (input.isConsumed, input.terminationError)
    }

    func pauseNextProviderAudioTransitionResetForTesting() {
        providerAudioTransitionResetPauseBudgetForTesting += 1
    }

    var pausedProviderAudioTransitionResetCountForTesting: Int {
        pausedProviderAudioTransitionResetsForTesting.count
    }

    func resumeOldestProviderAudioTransitionResetForTesting() {
        guard let token = pausedProviderAudioTransitionResetsForTesting.keys.min(),
              let continuation = pausedProviderAudioTransitionResetsForTesting.removeValue(forKey: token) else {
            return
        }
        continuation.resume()
    }

    func providerAudioTransitionIsActiveForTesting(sourceID: String) -> Bool {
        providerAudioTransitionTokensBySourceID[sourceID] != nil
    }

    private func pauseProviderAudioTransitionResetForTestingIfNeeded(token: Int) async {
        guard providerAudioTransitionResetPauseBudgetForTesting > 0 else { return }
        providerAudioTransitionResetPauseBudgetForTesting -= 1
        await withCheckedContinuation { continuation in
            pausedProviderAudioTransitionResetsForTesting[token] = continuation
        }
    }

    private func makeQueuedCaptionForTesting(
        source: InputSource,
        original: String,
        audioWAVData: Data?,
        capturedAt: Date
    ) -> QueuedCaption {
        QueuedCaption(
            id: UUID(),
            promotionID: UUID(),
            sourceID: source.id,
            sourceText: original,
            sourceName: source.name,
            sourceLanguageID: languageID(for: source),
            targetLanguageID: outputLanguageIDForSource(source),
            promotedDraftTranslation: nil,
            capturedAt: capturedAt,
            audioWAVData: audioWAVData,
            correctionAudioPolicyEpoch: sourceCorrectionAudioPolicyEpochs[source.id, default: 0],
            wasAcceptedInNativeRealtime: CaptionEnhancementPolicy.mode(
                for: source.id,
                correction: correction.settings,
                nativeRealtime: nativeRealtimeSettings
            ) == .nativeRealtime
        )
    }

    private func commitLocalCaptionForTesting(_ caption: QueuedCaption, translation: String) {
        if overlayState == nil {
            overlayState = OverlayPreviewState(
                translatedText: "",
                sourceText: "",
                sourceName: caption.sourceName
            )
        }
        capturePreviousCaption()
        displayedCaption = caption
        updateCommittedOverlay(
            translatedText: translation,
            sourceText: caption.sourceText,
            captionID: caption.id,
            promotionID: caption.promotionID,
            bumpEpoch: true
        )
        overlayState?.sourceName = caption.sourceName
        upsertTranscriptEntry(
            id: caption.id,
            sourceID: caption.sourceID,
            sourceName: caption.sourceName,
            sourceLanguageID: caption.sourceLanguageID,
            targetLanguageID: caption.targetLanguageID,
            sourceText: caption.sourceText,
            translatedText: translation
        )
        if translation.isEmpty {
            translationRevisions.removeValue(forKey: caption.id)
        } else {
            translationRevisions[caption.id] = translation
        }
        submitCorrectionIfEnabled(for: caption, localTranslation: translation)
    }
    #endif

    private func makeLiveTranscriptionSession() -> LiveTranscriptionSession {
        #if DEBUG
        if let liveTranscriptionSessionFactoryForTesting {
            return liveTranscriptionSessionFactoryForTesting()
        }
        #endif
        return LiveTranscriptionSession()
    }

    var shouldReserveCommittedCaptionSlot: Bool {
        guard sessionState == .running else {
            return false
        }

        return displayedCaption != nil
            || pendingCaptions.isEmpty == false
            || hasActiveDraftOverlay
            || overlayState?.draftPromotionID != nil
            || overlayState?.history.isEmpty == false
    }

    private func resetLiveTextPipeline() {
        captionDisplayTask?.cancel()
        captionDisplayTask = nil
        draftClearTask?.cancel()
        draftClearTask = nil
        draftTranslationTask?.cancel()
        draftTranslationTask = nil
        committedCaptionArchiveTask?.cancel()
        committedCaptionArchiveTask = nil
        activeDraftSourceLanguageID = nil
        activeDraftTargetLanguageID = nil
        lastDraftSourceID = nil
        lastDraftStablePrefix = ""
        lastDraftTranslationSource = ""
        lastDraftTranslationPromotionID = nil
        draftTranslationGeneration &+= 1
        draftClearGeneration &+= 1
        cancelCaptionTranslations()
        resumeAllCaptionTranslationWaiters()
        pendingCaptions.removeAll()
        readyCaptionTranslations.removeAll()
        translationRevisions.removeAll()
        submittedCorrectionSourceIDsByCaptionID.removeAll()
        correctedCaptionIDs.removeAll()
        sourceCorrectionAudioPolicyEpochs.removeAll()
        invalidateProviderAudioTransitions()
        recentRecognizedCaptionTexts.removeAll()
        recentArchivedCaptionsBySourceID.removeAll()
        finalizedDraftPromotionIDs.removeAll()
        displayedCaption = nil
        overlayHistoryScrollOffset = 0
        displayedCaptionLastVisualUpdateAt = Date.distantPast
        displayedCaptionLastVisualUpdateWasLateTranslation = false

        translationCoordinator.invalidateSession()
        translationCoordinator.reset()

        Task {
            await speedMonitor.reset()
        }
    }

    private func processCaptionQueueIfNeeded() {
        guard captionDisplayTask == nil else {
            return
        }

        captionDisplayTask = Task { @MainActor [weak self] in
            await self?.processCaptionQueue()
        }
    }

    private func processCaptionQueue() async {
        // Guaranteed to run even if we break or the task is cancelled.
        defer {
            captionDisplayTask = nil
            scheduleCommittedCaptionArchiveIfNeeded()
        }

        while Task.isCancelled == false {
            guard liveTranscriptionSession != nil else { break }
            guard let caption = pendingCaptions.first else {
                // Keep the most recent committed caption in the primary white slot
                // until a newer caption arrives and replaces it.
                break
            }

            // Caption cleanup runs on every exit from this iteration: normal
            // completion, break, or sleep cancellation. This prevents captions from
            // getting stuck in pendingCaptions and replaying on the next queue start.
            defer {
                pendingCaptions.removeAll(where: { $0.id == caption.id })
                updateReadyCaptionTranslation(nil, for: caption.id)
            }

            // Archive the current caption before the next sentence replaces it.
            capturePreviousCaption()

            // Use the best available translation for the initial committed display:
            // 1. Pre-computed caption translation (if ready)
            // 2. Draft translation captured at the promotion moment
            // 3. Leave the translated slot empty until the final translation arrives
            let earlyTranslation = readyCaptionTranslations[caption.id]
            let initialTranslation = earlyTranslation
                ?? (caption.promotedDraftTranslation?.isEmpty == false ? caption.promotedDraftTranslation : nil)
            let translationExpected = caption.sourceLanguageID != caption.targetLanguageID

            cancelCommittedCaptionArchive()
            displayedCaption = caption

            // If a draft translation was visible, skip the fade-in so the committed
            // text replaces the draft seamlessly instead of flashing.
            let hadDraftTranslation = initialTranslation?.isEmpty == false

            #if DEBUG
            if let pauseForTesting = captionQueueInitialWritePauseForTesting {
                captionQueueInitialWritePauseForTesting = nil
                let pausedLifecycleGeneration = sessionLifecycleGeneration
                let pausedLiveSession = liveTranscriptionSession
                await pauseForTesting()
                guard !Task.isCancelled,
                      sessionLifecycleGeneration == pausedLifecycleGeneration,
                      liveTranscriptionSession === pausedLiveSession,
                      displayedCaption?.id == caption.id,
                      pendingCaptions.first?.id == caption.id else { break }
            }
            #endif

            let nativeCorrection = nativeCorrectionBindingForCurrentCaption(caption.id)
            let initialEffective = effectiveCaptionValues(
                captionID: caption.id,
                fallbackSource: caption.sourceText,
                fallbackTranslation: initialTranslation ?? (translationExpected ? "" : caption.sourceText),
                preserveAcceptedNativeFact: caption.wasAcceptedInNativeRealtime
            )
            overlayState?.skipCommittedFadeIn = hadDraftTranslation
            updateCommittedOverlay(
                translatedText: initialEffective.translation,
                sourceText: initialEffective.source,
                captionID: caption.id,
                promotionID: caption.promotionID,
                bumpEpoch: true
            )
            upsertTranscriptEntry(
                id: caption.id,
                sourceID: caption.sourceID,
                sourceName: caption.sourceName,
                sourceLanguageID: caption.sourceLanguageID,
                targetLanguageID: caption.targetLanguageID,
                sourceText: caption.sourceText,
                translatedText: initialTranslation ?? (translationExpected ? "" : caption.sourceText)
            )
            if let nativeCorrection {
                writeNativeEffectiveCaption(nativeCorrection)
            } else {
                restoreRetainedNativeCorrectionMarker(
                    for: caption.id,
                    wasAcceptedInNativeRealtime: caption.wasAcceptedInNativeRealtime
                )
            }
            overlayState?.sourceName = caption.sourceName
            clearDraftOverlay()

            let finalTranslation: String?
            if let earlyTranslation {
                finalTranslation = earlyTranslation
            } else {
                // Dynamic wait: base 3s + 1s per 30 chars, capped at 15s
                let captionCharCount = caption.sourceText.count
                let waitTimeout = min(max(3.0, 3.0 + Double(captionCharCount / 30) * 1.0), 15.0)
                let waited = await waitForTranslatedCaption(id: caption.id, timeout: waitTimeout)
                // Race fallback: the timeout may have resumed our waiter with nil at the
                // same moment the translation finished and ran applyLateCaptionTranslation.
                // Re-read the ready map so we don't clobber a just-applied backfill below.
                finalTranslation = waited ?? readyCaptionTranslations[caption.id]
            }

            guard liveTranscriptionSession != nil else { break }

            let resolvedTranslation = resolvedCommittedTranslationText(
                finalTranslation: finalTranslation,
                initialTranslation: initialTranslation,
                translationExpected: translationExpected,
                sourceText: caption.sourceText
            )

            // If nothing translated for a translation-expected caption, the session may be stuck.
            let translationFailed = translationExpected
                && resolvedTranslation.isEmpty
                && initialTranslation == nil

            if translationFailed {
                translationCoordinator.consecutiveTimeouts += 1
            } else {
                translationCoordinator.consecutiveTimeouts = 0
            }

            // After 2 consecutive failed captions, recover the session and reissue
            // affected translations so late backfill still has work to complete.
            if translationCoordinator.consecutiveTimeouts >= 2 {
                translationCoordinator.recoverSession(
                    source: caption.sourceLanguageID,
                    target: caption.targetLanguageID
                )

                let captionsToRetry = [caption] + pendingCaptions.filter { $0.id != caption.id }
                for captionToRetry in captionsToRetry {
                    translateCaption(captionToRetry)
                }
            }

            let currentNativeCorrection = nativeCorrectionBindingForCurrentCaption(caption.id)
            let effective = effectiveCaptionValues(
                captionID: caption.id,
                fallbackSource: caption.sourceText,
                fallbackTranslation: resolvedTranslation,
                preserveAcceptedNativeFact: caption.wasAcceptedInNativeRealtime
            )

            updateCommittedOverlay(
                translatedText: effective.translation,
                sourceText: effective.source,
                lateTranslation: translationExpected && effective.translation.isEmpty == false
            )
            upsertTranscriptEntry(
                id: caption.id,
                sourceID: caption.sourceID,
                sourceName: caption.sourceName,
                sourceLanguageID: caption.sourceLanguageID,
                targetLanguageID: caption.targetLanguageID,
                sourceText: caption.sourceText,
                translatedText: resolvedTranslation
            )
            if let currentNativeCorrection {
                writeNativeEffectiveCaption(currentNativeCorrection)
            } else {
                restoreRetainedNativeCorrectionMarker(
                    for: caption.id,
                    wasAcceptedInNativeRealtime: caption.wasAcceptedInNativeRealtime
                )
            }
            if resolvedTranslation.isEmpty == false {
                translationRevisions[caption.id] = resolvedTranslation
            } else {
                translationRevisions.removeValue(forKey: caption.id)
            }

            submitCorrectionIfEnabled(
                for: caption,
                localTranslation: resolvedTranslation
            )

            let holdDuration = computeDisplayDuration(
                sourceText: caption.sourceText,
                translatedText: resolvedTranslation
            )

            let completedHold = await holdDisplayedCaption(
                caption,
                initialHoldDuration: holdDuration
            )
            if completedHold == false {
                break
            }
            // defer runs here: removes caption from pendingCaptions + readyCaptionTranslations
        }
        // defer runs here: captionDisplayTask = nil
    }

    private func submitCorrectionIfEnabled(
        for caption: QueuedCaption,
        localTranslation: String
    ) {
        guard !caption.wasAcceptedInNativeRealtime,
              CaptionEnhancementPolicy.mode(
                  for: caption.sourceID,
                  correction: correction.settings,
                  nativeRealtime: nativeRealtimeSettings
              ) == .sentenceCorrection,
              !nativeRealtimeRevokingSourceIDs.contains(caption.sourceID) else { return }
        guard submittedCorrectionSourceIDsByCaptionID[caption.id] == nil else { return }
        submittedCorrectionSourceIDsByCaptionID[caption.id] = caption.sourceID

        let currentPolicyEpoch = sourceCorrectionAudioPolicyEpochs[caption.sourceID, default: 0]
        let eligibleAudio = providerAudioTransitionTokensBySourceID[caption.sourceID] == nil
            && caption.correctionAudioPolicyEpoch == currentPolicyEpoch
            ? caption.audioWAVData
            : nil
        correction.enqueue(CorrectionJob(
            captionID: caption.id,
            sessionGeneration: correction.sessionGeneration,
            capturedAt: caption.capturedAt,
            sourceID: caption.sourceID,
            sourceName: caption.sourceName,
            sourceLanguageID: caption.sourceLanguageID,
            targetLanguageID: caption.targetLanguageID,
            localOriginal: caption.sourceText,
            localTranslation: localTranslation,
            audioWAVData: eligibleAudio
        ))
    }

    private func applyCorrectionResult(_ result: CorrectionResult) {
        #if DEBUG
        correctionResultReceiptCountForTestingStorage += 1
        #endif
        guard result.sessionGeneration == correction.sessionGeneration else { return }
        guard submittedCorrectionSourceIDsByCaptionID[result.captionID] == result.sourceID else {
            return
        }
        submittedCorrectionSourceIDsByCaptionID.removeValue(forKey: result.captionID)

        let transcriptIndex = transcriptEntries.firstIndex {
            $0.id == result.captionID && $0.sourceID == result.sourceID
        }
        let historyIndex = overlayState?.history.lastIndex {
            $0.id == result.captionID
        }
        let isCurrentCaption = displayedCaption?.id == result.captionID
            && displayedCaption?.sourceID == result.sourceID
            && overlayState?.committedCaptionID == result.captionID
        guard transcriptIndex != nil || historyIndex != nil || isCurrentCaption else {
            return
        }

        var effectiveSourceText: String?
        var effectiveTranslatedText: String?
        if let index = transcriptIndex {
            if result.mode == .audio {
                transcriptEntries[index].correctedSourceText = result.correctedOriginal
            }
            transcriptEntries[index].correctedTranslatedText = result.correctedTranslation
            effectiveSourceText = transcriptEntries[index].sourceText
            effectiveTranslatedText = transcriptEntries[index].translatedText
        }

        correctedCaptionIDs.insert(result.captionID)

        if let index = historyIndex {
            if result.mode == .audio,
               let correctedOriginal = result.correctedOriginal,
               correctedOriginal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                overlayState?.history[index].sourceText = correctedOriginal
            }
            if result.correctedTranslation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                overlayState?.history[index].translatedText = result.correctedTranslation
            }
            effectiveSourceText = effectiveSourceText ?? overlayState?.history[index].sourceText
            effectiveTranslatedText = effectiveTranslatedText ?? overlayState?.history[index].translatedText
        }

        guard isCurrentCaption else {
            return
        }

        let sourceText = effectiveSourceText
            ?? (result.mode == .audio ? result.correctedOriginal : nil)
            ?? overlayState?.sourceText
            ?? ""
        let translatedText = effectiveTranslatedText
            ?? (result.correctedTranslation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? overlayState?.translatedText ?? ""
                : result.correctedTranslation)
        updateCommittedOverlay(
            translatedText: translatedText,
            sourceText: sourceText,
            lateTranslation: true
        )
        scheduleCommittedCaptionArchiveIfNeeded()
    }

    private func normalizedCaptionText(_ text: String) -> String {
        text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { $0.isEmpty == false }
            .joined(separator: " ")
    }

    private func comparableCaptionText(_ text: String) -> String {
        normalizedCaptionText(text)
            .trimmingCharacters(in: Self.captionComparisonTrimCharacterSet)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    private func relaxedComparableCaptionText(_ text: String) -> String {
        comparableCaptionText(text)
            .replacingOccurrences(
                of: "[ー〜～]+$",
                with: "",
                options: .regularExpression
            )
    }

    private func isNearDuplicateCaptionText(_ lhs: String, _ rhs: String) -> Bool {
        let lhsComparable = comparableCaptionText(lhs)
        let rhsComparable = comparableCaptionText(rhs)
        guard lhsComparable.isEmpty == false,
              rhsComparable.isEmpty == false else {
            return false
        }

        if lhsComparable == rhsComparable {
            return true
        }

        if relaxedComparableCaptionText(lhs) == relaxedComparableCaptionText(rhs) {
            return true
        }

        let maxLength = max(lhsComparable.count, rhsComparable.count)
        guard maxLength >= Self.recentRecognizedNearDuplicateMinimumLength else {
            return false
        }

        let distanceRatio = levenshteinDistanceRatio(lhsComparable, rhsComparable)
        return distanceRatio <= Self.recentRecognizedNearDuplicateSimilarityThreshold
    }

    private func sanitizedDisplayText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            return ""
        }

        return containsSubtitleContent(trimmed) ? trimmed : ""
    }

    private func containsSubtitleContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar) == false
                && CharacterSet.punctuationCharacters.contains(scalar) == false
                && CharacterSet.symbols.contains(scalar) == false
        }
    }

    private func shouldEnqueueRecognizedSentence(
        _ text: String,
        sourceID: String,
        promotionID: UUID? = nil
    ) -> Bool {
        let now = Date()
        let comparable = comparableCaptionText(text)
        recentRecognizedCaptionTexts.removeAll { now.timeIntervalSince($0.time) > 6.0 }

        if comparable.isEmpty {
            return false
        }

        if let displayedCaption,
           displayedCaption.sourceID == sourceID,
           comparableCaptionText(displayedCaption.sourceText) == comparable {
            return false
        }

        if let displayedCaption,
           displayedCaption.sourceID == sourceID,
           isNearDuplicateCaptionText(displayedCaption.sourceText, text) {
            return false
        }

        if pendingCaptions.contains(where: { $0.sourceID == sourceID && comparableCaptionText($0.sourceText) == comparable }) {
            return false
        }

        if pendingCaptions.contains(where: { $0.sourceID == sourceID && isNearDuplicateCaptionText($0.sourceText, text) }) {
            return false
        }

        if shouldSuppressArchivedCaptionReplay(
            comparableText: comparable,
            sourceID: sourceID,
            promotionID: promotionID,
            now: now
        ) {
            return false
        }

        return recentRecognizedCaptionTexts.contains(where: {
            $0.sourceID == sourceID && ($0.comparableText == comparable || isNearDuplicateCaptionText($0.rawText, text))
        }) == false
    }

    private func rememberRecognizedSentence(_ text: String, sourceID: String) {
        let now = Date()
        recentRecognizedCaptionTexts.removeAll { now.timeIntervalSince($0.time) > 6.0 }
        recentRecognizedCaptionTexts.append(
            RecentRecognizedCaption(
                sourceID: sourceID,
                rawText: text,
                comparableText: comparableCaptionText(text),
                time: now
            )
        )
    }

    private func rememberArchivedCaption(sourceID: String, sourceText: String, promotionID: UUID?) {
        let comparable = comparableCaptionText(sourceText)
        guard comparable.isEmpty == false else {
            recentArchivedCaptionsBySourceID.removeValue(forKey: sourceID)
            return
        }

        recentArchivedCaptionsBySourceID[sourceID] = RecentArchivedCaption(
            sourceID: sourceID,
            comparableText: comparable,
            time: Date(),
            promotionID: promotionID
        )
    }

    private func promotedDraftTranslationSnapshot(for promotionID: UUID?) -> String? {
        guard let promotionID,
              let state = overlayState,
              let draftText = state.draftSourceText,
              state.draftPromotionID == promotionID,
              let currentDraftTranslation = state.visibleDraftTranslatedText(
                  for: draftText,
                  promotionID: promotionID
              ) else {
            return nil
        }

        let draftTranslation = sanitizedDisplayText(currentDraftTranslation)
        return draftTranslation.isEmpty ? nil : draftTranslation
    }

    private func markDraftPromotionFinalized(_ id: UUID) {
        let now = Date()
        pruneFinalizedDraftPromotionIDs(now: now)
        finalizedDraftPromotionIDs.removeAll { $0.id == id }
        finalizedDraftPromotionIDs.append((id: id, time: now))
    }

    private func isFinalizedDraftPromotionID(_ id: UUID) -> Bool {
        let now = Date()
        pruneFinalizedDraftPromotionIDs(now: now)
        return finalizedDraftPromotionIDs.contains { $0.id == id }
    }

    private func pruneFinalizedDraftPromotionIDs(now: Date) {
        finalizedDraftPromotionIDs.removeAll { now.timeIntervalSince($0.time) > 12.0 }

        if finalizedDraftPromotionIDs.count > Self.finalizedDraftPromotionLimit {
            finalizedDraftPromotionIDs.removeFirst(
                finalizedDraftPromotionIDs.count - Self.finalizedDraftPromotionLimit
            )
        }
    }

    private func isDraftPromotionPending() -> Bool {
        guard let draftPromotionID = overlayState?.draftPromotionID else {
            return false
        }

        if displayedCaption?.promotionID == draftPromotionID {
            return true
        }

        return pendingCaptions.contains { $0.promotionID == draftPromotionID }
    }

    private func shouldSuppressArchivedCaptionReplay(
        comparableText: String,
        sourceID: String,
        promotionID: UUID?,
        now: Date
    ) -> Bool {
        guard comparableText.isEmpty == false,
              displayedCaption?.sourceID != sourceID,
              pendingCaptions.contains(where: { $0.sourceID == sourceID }) == false,
              (hasActiveDraftOverlay && lastDraftSourceID == sourceID) == false,
              (overlayState?.draftPromotionID != nil && lastDraftSourceID == sourceID) == false,
              let recentArchivedCaption = recentArchivedCaptionsBySourceID[sourceID],
              now.timeIntervalSince(recentArchivedCaption.time) <= Self.archivedCaptionReplaySuppressionWindow else {
            return false
        }

        if let promotionID,
           recentArchivedCaption.promotionID == promotionID {
            return true
        }

        if recentArchivedCaption.comparableText == comparableText {
            return true
        }

        let maxLength = max(recentArchivedCaption.comparableText.count, comparableText.count)
        guard maxLength >= Self.archivedCaptionNearDuplicateMinimumLength else {
            return false
        }

        let distanceRatio = levenshteinDistanceRatio(
            recentArchivedCaption.comparableText,
            comparableText
        )

        // Suppress only very close revisions of the just-archived sentence.
        return distanceRatio <= Self.archivedCaptionReplaySimilarityThreshold
    }

    private func waitForTranslatedCaption(id: UUID, timeout: Double = 1.5) async -> String? {
        if let translatedText = readyCaptionTranslations[id] {
            return translatedText
        }

        guard liveTranscriptionSession != nil else {
            return nil
        }

        let waiterID = UUID()
        let timeoutNanoseconds = UInt64(max(0, timeout) * 1_000_000_000)
        let timeoutTask = Task { @MainActor [weak self] in
            if timeoutNanoseconds > 0 {
                do {
                    try await Task.sleep(nanoseconds: timeoutNanoseconds)
                } catch {
                    return
                }
            }

            self?.resumeCaptionTranslationWaiter(
                captionID: id,
                waiterID: waiterID,
                translatedText: nil
            )
        }

        return await withTaskCancellationHandler {
            let translatedText = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                if let translatedText = readyCaptionTranslations[id] {
                    continuation.resume(returning: translatedText)
                    return
                }

                guard liveTranscriptionSession != nil else {
                    continuation.resume(returning: nil)
                    return
                }

                captionTranslationWaiters[id, default: [:]][waiterID] = continuation
            }

            timeoutTask.cancel()
            return translatedText
        } onCancel: {
            timeoutTask.cancel()
            Task { @MainActor [weak self] in
                self?.resumeCaptionTranslationWaiter(
                    captionID: id,
                    waiterID: waiterID,
                    translatedText: nil
                )
            }
        }
    }

    private func translateCaption(_ caption: QueuedCaption) {
        captionTranslationTasks[caption.id]?.cancel()
        captionTranslationTasks.removeValue(forKey: caption.id)

        captionTranslationTasks[caption.id] = Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            let translatedText = await translatedText(for: caption)
            guard Task.isCancelled == false,
                  liveTranscriptionSession != nil else {
                return
            }

            updateReadyCaptionTranslation(translatedText, for: caption.id)
            captionTranslationTasks[caption.id] = nil
        }
    }

    private func updateReadyCaptionTranslation(_ translatedText: String?, for captionID: UUID) {
        if let translatedText {
            if shouldCacheReadyCaptionTranslation(for: captionID) {
                readyCaptionTranslations[captionID] = translatedText
            } else {
                readyCaptionTranslations.removeValue(forKey: captionID)
            }
        } else {
            readyCaptionTranslations.removeValue(forKey: captionID)
        }

        resumeCaptionTranslationWaiters(for: captionID, translatedText: translatedText)

        if let translatedText, translatedText.isEmpty == false {
            applyLateCaptionTranslation(translatedText, for: captionID)
        }
    }

    /// shouldCacheReadyCaptionTranslation
    /// Returns true when a completed translation still belongs to the active caption flow.
    private func shouldCacheReadyCaptionTranslation(for captionID: UUID) -> Bool {
        displayedCaption?.id == captionID
            || pendingCaptions.contains(where: { $0.id == captionID })
            || captionTranslationWaiters[captionID]?.isEmpty == false
    }

    /// Backfills a translation that finished after `processCaptionQueue` already moved on.
    /// Without this, captions whose translation arrived after the wait timeout would stay
    /// permanently untranslated in the live overlay, scrollback history, and transcript.
    private func applyLateCaptionTranslation(_ translatedText: String, for captionID: UUID) {
        var didApplyTranslation = false
        var didApplyDisplayedTranslation = false

        if let index = transcriptEntries.firstIndex(where: { $0.id == captionID }) {
            transcriptEntries[index].localTranslatedText = translatedText
            didApplyTranslation = true
        }

        if let nativeCorrection = nativeCorrectionBindingForCurrentCaption(captionID) {
            translationRevisions[captionID] = translatedText
            writeNativeEffectiveCaption(nativeCorrection)
            return
        }

        if let entry = transcriptEntries.first(where: { $0.id == captionID }),
           entry.nativeCorrectedTranslationState != .none {
            translationRevisions[captionID] = translatedText
            if displayedCaption?.id == captionID,
               var state = overlayState,
               state.committedCaptionID == captionID {
                state.sourceText = entry.sourceText
                state.translatedText = entry.translatedText
                overlayState = state
            }
            if let index = overlayState?.history.lastIndex(where: { $0.id == captionID }) {
                overlayState?.history[index].sourceText = entry.sourceText
                overlayState?.history[index].translatedText = entry.translatedText
            }
            return
        }

        guard correctedCaptionIDs.contains(captionID) == false else {
            return
        }

        if displayedCaption?.id == captionID,
           let state = overlayState,
           state.committedCaptionID == captionID,
           shouldReplaceCommittedTranslation(state.translatedText, for: captionID),
           state.sourceText.isEmpty == false {
            updateCommittedOverlay(
                translatedText: translatedText,
                sourceText: state.sourceText,
                lateTranslation: true
            )
            didApplyTranslation = true
            didApplyDisplayedTranslation = true
        }

        if let index = overlayState?.history.lastIndex(where: { $0.id == captionID }),
           shouldReplaceCommittedTranslation(overlayState?.history[index].translatedText ?? "", for: captionID) {
            overlayState?.history[index].translatedText = translatedText
            didApplyTranslation = true
        }

        if didApplyTranslation {
            translationRevisions[captionID] = translatedText
        }

        if didApplyDisplayedTranslation {
            scheduleCommittedCaptionArchiveIfNeeded()
        }
    }

    /// holdDisplayedCaption
    /// Keeps the current caption visible, extending the hold if a late translation appears mid-display.
    private func holdDisplayedCaption(_ caption: QueuedCaption, initialHoldDuration: Double) async -> Bool {
        var targetDuration = initialHoldDuration
        var observedLateTranslationAt = Date.distantPast

        while Task.isCancelled == false {
            guard liveTranscriptionSession != nil,
                  displayedCaption?.id == caption.id else {
                return false
            }

            let elapsed = max(0, Date().timeIntervalSince(displayedCaptionLastVisualUpdateAt))
            let remainingDelay = max(0, targetDuration - elapsed)
            if remainingDelay > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(remainingDelay * 1_000_000_000))
                } catch {
                    return false
                }
            }

            guard displayedCaption?.id == caption.id else {
                return false
            }

            if displayedCaptionLastVisualUpdateWasLateTranslation,
               displayedCaptionLastVisualUpdateAt > observedLateTranslationAt,
               let state = overlayState,
               state.translatedText.isEmpty == false {
                observedLateTranslationAt = displayedCaptionLastVisualUpdateAt
                targetDuration = computeDisplayDuration(
                    sourceText: state.sourceText,
                    translatedText: state.translatedText
                )
                continue
            }

            return true
        }

        return false
    }

    private func shouldReplaceCommittedTranslation(_ currentText: String, for captionID: UUID) -> Bool {
        if currentText.isEmpty {
            return true
        }

        return translationRevisions[captionID] == currentText
    }

    private func resumeCaptionTranslationWaiter(
        captionID: UUID,
        waiterID: UUID,
        translatedText: String?
    ) {
        guard var waiters = captionTranslationWaiters[captionID],
              let continuation = waiters.removeValue(forKey: waiterID) else {
            return
        }

        if waiters.isEmpty {
            captionTranslationWaiters.removeValue(forKey: captionID)
        } else {
            captionTranslationWaiters[captionID] = waiters
        }

        continuation.resume(returning: translatedText)
    }

    private func resumeCaptionTranslationWaiters(for captionID: UUID, translatedText: String?) {
        guard let waiters = captionTranslationWaiters.removeValue(forKey: captionID) else {
            return
        }

        for continuation in waiters.values {
            continuation.resume(returning: translatedText)
        }
    }

    private func resumeAllCaptionTranslationWaiters(translatedText: String? = nil) {
        let waiters = captionTranslationWaiters
        captionTranslationWaiters.removeAll()

        for captionWaiters in waiters.values {
            for continuation in captionWaiters.values {
                continuation.resume(returning: translatedText)
            }
        }
    }

    private func translatedText(for caption: QueuedCaption) async -> String? {
        #if DEBUG
        if let captionTranslationPauseForTesting {
            await captionTranslationPauseForTesting()
            return nil
        }
        #endif
        guard caption.sourceLanguageID != caption.targetLanguageID else {
            return caption.sourceText
        }

        // The committed caption display path has its own wait timeout. Keep this
        // request alive so a slow translation can still backfill overlay history
        // and transcript entries instead of being dropped permanently.
        let raw: String?
        do {
            #if DEBUG
            if let translationOperationForTesting {
                raw = try await translationOperationForTesting(
                    caption.sourceText,
                    caption.sourceLanguageID,
                    caption.targetLanguageID
                )
            } else {
                raw = try await translationCoordinator.translate(
                    caption.sourceText,
                    from: caption.sourceLanguageID,
                    to: caption.targetLanguageID
                )
            }
            #else
            raw = try await translationCoordinator.translate(
                caption.sourceText,
                from: caption.sourceLanguageID,
                to: caption.targetLanguageID
            )
            #endif
        } catch {
            raw = nil
        }

        guard let raw else {
            return nil
        }

        // Apply user glossary on top of raw translation
        let currentGlossary = glossary
        let translated = sanitizedDisplayText(glossaryService.apply(to: raw, glossary: currentGlossary))
        guard translated.isEmpty == false,
              shouldTreatAsMissingTranslation(
                  translated,
                  sourceText: caption.sourceText,
                  sourceLanguageID: caption.sourceLanguageID,
                  targetLanguageID: caption.targetLanguageID
              ) == false else {
            return nil
        }
        return translated
    }

    private func resolvedCommittedTranslationText(
        finalTranslation: String?,
        initialTranslation: String?,
        translationExpected: Bool,
        sourceText: String
    ) -> String {
        guard translationExpected else {
            return sourceText
        }

        if let finalTranslation, finalTranslation.isEmpty == false {
            return finalTranslation
        }

        if let initialTranslation, initialTranslation.isEmpty == false {
            return initialTranslation
        }

        return ""
    }

    private func shouldTreatAsMissingTranslation(
        _ translatedText: String,
        sourceText: String,
        sourceLanguageID: String,
        targetLanguageID: String
    ) -> Bool {
        guard sourceLanguageID != targetLanguageID else {
            return false
        }

        let comparableSource = comparableCaptionText(sourceText)
        let comparableTranslation = comparableCaptionText(translatedText)
        guard comparableSource.isEmpty == false,
              comparableSource == comparableTranslation else {
            return false
        }

        // Preserve code-switched utterances that are already in the target CJK script.
        if Self.containsTargetCJKScript(sourceText, targetLanguageID: targetLanguageID) {
            return false
        }

        return comparableSource.count >= Self.sameLanguageTranslationSuppressionMinimumLength
    }

    private static func containsTargetCJKScript(_ text: String, targetLanguageID: String) -> Bool {
        let baseLanguage = targetLanguageID
            .lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first

        switch baseLanguage {
        case "zh":
            return text.unicodeScalars.contains(where: isCJKUnifiedIdeograph)
        case "ja":
            return text.unicodeScalars.contains { scalar in
                (0x3040...0x309F).contains(scalar.value)
                    || (0x30A0...0x30FF).contains(scalar.value)
                    || (0x31F0...0x31FF).contains(scalar.value)
                    || (0xFF66...0xFF9D).contains(scalar.value)
            }
        case "ko":
            return text.unicodeScalars.contains { scalar in
                (0xAC00...0xD7AF).contains(scalar.value)
                    || (0x1100...0x11FF).contains(scalar.value)
                    || (0x3130...0x318F).contains(scalar.value)
            }
        default:
            return false
        }
    }

    private static func isCJKUnifiedIdeograph(_ scalar: UnicodeScalar) -> Bool {
        (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
    }

    /// Language metadata for a transcript fed by `sources`. A mixed selection has no
    /// single language, so it falls back to the global pair.
    private func transcriptLanguageIDs(for sources: [InputSource]) -> (source: String, target: String) {
        let inputIDs = Set(sources.map { languageID(for: $0) })
        let outputIDs = Set(sources.map { outputLanguageIDForSource($0) })
        return (
            inputIDs.count == 1 ? inputIDs.first! : inputLanguageID,
            outputIDs.count == 1 ? outputIDs.first! : outputLanguageID
        )
    }

    /// Retags an existing transcript without discarding it, for when the set of inputs
    /// feeding it turns out to be narrower than the selection it was reset for.
    private func updateTranscriptLanguages(sourceLanguageID: String, targetLanguageID: String) {
        guard transcriptInputLanguageID != sourceLanguageID
            || transcriptOutputLanguageID != targetLanguageID else {
            return
        }

        transcriptInputLanguageID = sourceLanguageID
        transcriptOutputLanguageID = targetLanguageID
        transcriptGeneration &+= 1
    }

    private func resetTranscript(sourceLanguageID: String, targetLanguageID: String) {
        transcriptEntries.removeAll()
        transcriptInputLanguageID = sourceLanguageID
        transcriptOutputLanguageID = targetLanguageID
        transcriptGeneration &+= 1
    }

    private func restoreTranscript(
        entries: [TranscriptEntry],
        sourceLanguageID: String?,
        targetLanguageID: String?
    ) {
        transcriptEntries = entries
        transcriptInputLanguageID = sourceLanguageID
        transcriptOutputLanguageID = targetLanguageID
        transcriptGeneration &+= 1
    }

    private func upsertTranscriptEntry(
        id: UUID,
        sourceID: String,
        sourceName: String,
        sourceLanguageID: String,
        targetLanguageID: String,
        sourceText: String,
        translatedText: String
    ) {
        if let existingIndex = transcriptEntries.firstIndex(where: { $0.id == id }) {
            let existingEntry = transcriptEntries[existingIndex]
            transcriptEntries[existingIndex] = TranscriptEntry(
                id: id,
                sourceID: sourceID,
                sourceName: sourceName,
                sourceLanguageID: sourceLanguageID,
                targetLanguageID: targetLanguageID,
                localSourceText: sourceText,
                localTranslatedText: translatedText,
                correctedSourceText: existingEntry.correctedSourceText,
                correctedTranslatedText: existingEntry.correctedTranslatedText,
                nativeCorrectedTranslationState: existingEntry.nativeCorrectedTranslationState,
                timestamp: existingEntry.timestamp
            )
        } else {
            transcriptEntries.append(TranscriptEntry(
                id: id,
                sourceID: sourceID,
                sourceName: sourceName,
                sourceLanguageID: sourceLanguageID,
                targetLanguageID: targetLanguageID,
                localSourceText: sourceText,
                localTranslatedText: translatedText
            ))
        }
    }

    private func levenshteinDistanceRatio(_ a: String, _ b: String) -> Double {
        let maxLen = max(a.count, b.count)
        guard maxLen > 0 else { return 0.0 }
        return Double(levenshteinDistance(Array(a), Array(b))) / Double(maxLen)
    }

    private func levenshteinDistance(_ a: [Character], _ b: [Character]) -> Int {
        let m = a.count
        let n = b.count
        guard m > 0 else { return n }
        guard n > 0 else { return m }

        var dp = Array(0...n)

        for i in 1...m {
            var prev = dp[0]
            dp[0] = i

            for j in 1...n {
                let temp = dp[j]
                dp[j] = a[i - 1] == b[j - 1] ? prev : 1 + min(prev, dp[j], dp[j - 1])
                prev = temp
            }
        }

        return dp[n]
    }

    private func cancelCaptionTranslations() {
        captionRefreshTask?.cancel()
        captionRefreshTask = nil
        for task in captionTranslationTasks.values {
            task.cancel()
        }

        captionTranslationTasks.removeAll()
    }

    private func cancelCommittedCaptionArchive() {
        committedCaptionArchiveTask?.cancel()
        committedCaptionArchiveTask = nil
    }

    private func scheduleCommittedCaptionArchiveIfNeeded() {
        cancelCommittedCaptionArchive()

        guard liveTranscriptionSession != nil,
              pendingCaptions.isEmpty,
              hasActiveDraftOverlay == false,
              currentCommittedCaptionHistoryPayload() != nil else {
            return
        }

        let elapsed = max(0, Date().timeIntervalSince(displayedCaptionLastVisualUpdateAt))
        let remainingDelay = max(0, Self.committedCaptionIdleArchiveDelay - elapsed)

        committedCaptionArchiveTask = Task { @MainActor [weak self] in
            guard let self else { return }

            if remainingDelay > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(remainingDelay * 1_000_000_000))
                } catch {
                    return
                }
            }

            guard !Task.isCancelled,
                  liveTranscriptionSession != nil,
                  pendingCaptions.isEmpty,
                  hasActiveDraftOverlay == false,
                  currentCommittedCaptionHistoryPayload() != nil else {
                return
            }

            clearOverlayText()
        }
    }

    private var hasActiveDraftOverlay: Bool {
        sanitizedDisplayText(overlayState?.draftSourceText ?? "").isEmpty == false
    }

    private func currentCommittedCaptionHistoryPayload() -> (translatedText: String, sourceText: String)? {
        guard let current = overlayState,
              displayedCaption != nil,
              current.translatedText.isEmpty == false || current.sourceText.isEmpty == false,
              current.translatedText != listeningPlaceholderText,
              current.translatedText != captureStoppedText,
              current.translatedText != unableToStartText else {
            return nil
        }

        return (current.translatedText, current.sourceText)
    }

    private var overlayHistoryCount: Int {
        overlayState?.history.count ?? 0
    }

    private var overlayHistoryMaxScrollOffset: Int {
        max(0, overlayHistoryCount - max(0, overlayHistoryVisibleCount))
    }

    private func clampOverlayHistoryScrollOffset() {
        overlayHistoryScrollOffset = min(max(overlayHistoryScrollOffset, 0), overlayHistoryMaxScrollOffset)
    }

    private func appendOverlayHistoryEntry(
        captionID: UUID? = nil,
        translatedText: String,
        sourceText: String
    ) {
        guard shouldStoreOverlayHistory(translatedText: translatedText, sourceText: sourceText) else {
            return
        }

        if let lastEntry = overlayState?.history.last {
            if let captionID {
                if lastEntry.id == captionID,
                   lastEntry.translatedText == translatedText,
                   lastEntry.sourceText == sourceText {
                    return
                }
            } else if lastEntry.translatedText == translatedText,
                      lastEntry.sourceText == sourceText {
                return
            }
        }

        if overlayHistoryScrollOffset > 0 {
            overlayHistoryScrollOffset += 1
        }

        overlayState?.history.append(
            OverlayHistoryEntry(
                id: captionID ?? UUID(),
                translatedText: translatedText,
                sourceText: sourceText
            )
        )

        let overflow = max(0, (overlayState?.history.count ?? 0) - Self.overlayHistoryLimit)
        if overflow > 0 {
            overlayState?.history.removeFirst(overflow)
            if overlayHistoryScrollOffset > 0 {
                overlayHistoryScrollOffset = max(0, overlayHistoryScrollOffset - overflow)
            }
            pruneCorrectionCaptionTracking()
        }

        clampOverlayHistoryScrollOffset()
    }

    private func pruneCorrectionCaptionTracking() {
        var retainedCaptionIDs = Set(pendingCaptions.map(\.id))
        retainedCaptionIDs.formUnion(transcriptEntries.map(\.id))
        retainedCaptionIDs.formUnion(overlayState?.history.map(\.id) ?? [])
        if let captionID = displayedCaption?.id {
            retainedCaptionIDs.insert(captionID)
        }
        if let captionID = overlayState?.committedCaptionID {
            retainedCaptionIDs.insert(captionID)
        }
        submittedCorrectionSourceIDsByCaptionID = submittedCorrectionSourceIDsByCaptionID.filter {
            retainedCaptionIDs.contains($0.key)
        }
        correctedCaptionIDs.formIntersection(retainedCaptionIDs)
        for id in Array(nativeAcceptedCaptionBindingsByID.keys) where !retainedCaptionIDs.contains(id) {
            invalidateNativeAcceptedCaption(id: id)
        }
    }

    private func shouldStoreOverlayHistory(translatedText: String, sourceText: String) -> Bool {
        let normalizedTranslated = sanitizedDisplayText(translatedText)
        let normalizedSource = sanitizedDisplayText(sourceText)
        guard normalizedTranslated.isEmpty == false || normalizedSource.isEmpty == false else {
            return false
        }

        switch normalizedTranslated {
        case listeningPlaceholderText, captureStoppedText, unableToStartText:
            return false
        default:
            return true
        }
    }

    private func dismissListeningPlaceholderIfNeeded() {
        guard overlayState?.translatedText == listeningPlaceholderText else {
            return
        }

        overlayState?.translatedText = ""
        overlayState?.sourceText = ""
    }

    // MARK: - Display duration (strategy §10)

    /// max(min_hold, reading_time, audio_span × sync_factor), clamped to [1.2, adaptive_max] s
    private func computeDisplayDuration(sourceText: String, translatedText: String) -> Double {
        let displayText: String
        if showsTranslatedSubtitle {
            displayText = translatedText.isEmpty ? sourceText : translatedText
        } else {
            displayText = sourceText.isEmpty ? translatedText : sourceText
        }
        let charCount = Double(displayText.count)
        let isCJK = displayText.unicodeScalars.contains {
            (0x4E00...0x9FFF).contains($0.value)
                || (0x3040...0x30FF).contains($0.value)
                || (0xAC00...0xD7AF).contains($0.value)
        }

        let cps: Double = isCJK ? 7.0 : 13.5
        var readingTime = charCount / cps

        // Bilingual factor: both source and translation shown simultaneously
        if showsOriginalSubtitle && showsTranslatedSubtitle && inputLanguageID != outputLanguageID {
            readingTime *= 1.15
        }

        // Min hold based on length tier
        let minHold: Double
        switch charCount {
        case ..<10:   minHold = 1.2
        case 10..<21: minHold = 1.6
        default:      minHold = 2.0
        }

        let maxHold: Double
        if showsTranslatedSubtitle {
            if isCJK {
                switch charCount {
                case ..<24:  maxHold = 4.5
                case ..<36:  maxHold = 5.4
                default:     maxHold = 6.2
                }
            } else {
                switch charCount {
                case ..<48:  maxHold = 4.5
                case ..<72:  maxHold = 5.4
                default:     maxHold = 6.2
                }
            }
        } else {
            maxHold = 4.5
        }

        return min(max(minHold, readingTime), maxHold)
    }

    private func sampleText(for languageID: String) -> String {
        switch languageID {
        case "zh-Hans":
            return "欢迎使用 v2s，顶部字幕条已经准备好了。"
        case "es":
            return "Bienvenido a v2s. La barra de subtitulos ya esta lista."
        case "de":
            return "Willkommen bei v2s. Die Untertitel-Leiste ist bereit."
        case "ja":
            return "v2s へようこそ。字幕バーの準備ができました。"
        case "fr":
            return "Bienvenue dans v2s. La barre de sous-titres est prete."
        case "it":
            return "Benvenuto in v2s. La barra dei sottotitoli e pronta."
        case "ko":
            return "v2s에 오신 것을 환영합니다. 자막 바가 준비되었습니다."
        case "yue":
            return "歡迎使用 v2s，字幕列已經準備好。"
        case "ar":
            return "مرحبا بك في v2s. شريط الترجمة جاهز."
        case "pt":
            return "Bem-vindo ao v2s. A barra de legendas esta pronta."
        case "ru":
            return "Добро пожаловать в v2s. Строка субтитров готова."
        default:
            return "Welcome to v2s. The subtitle bar is ready."
        }
    }

}

private enum StatusDescriptor: Equatable {
    case ready
    case noInputSourcesDetected
    case running(sourceName: String)
    case chooseInputSourceBeforeStarting
    case checkingLanguageResources
    case downloadLanguageResourcesInSystemSettings
    case preparing(sourceName: String)
    case showingOverlayPreview
    case custom(String)
}

private extension AppModel {
    static let overlayHistoryLimit = 120
    static let draftClearDelayNanoseconds: UInt64 = 150_000_000
    static let committedCaptionIdleArchiveDelay: TimeInterval = 0.9
    static let archivedCaptionReplaySuppressionWindow: TimeInterval = 1.8
    static let archivedCaptionReplaySimilarityThreshold = 0.18
    static let archivedCaptionNearDuplicateMinimumLength = 8
    static let recentRecognizedNearDuplicateMinimumLength = 4
    static let recentRecognizedNearDuplicateSimilarityThreshold = 0.22
    static let sameLanguageTranslationSuppressionMinimumLength = 8
    static let finalizedDraftPromotionLimit = 32
    static let captionComparisonTrimCharacterSet = CharacterSet.whitespacesAndNewlines
        .union(.punctuationCharacters)
        .union(.symbols)
}

private struct RecentRecognizedCaption {
    let sourceID: String
    let rawText: String
    let comparableText: String
    let time: Date
}

private struct NativeSourceConfiguration: Equatable, Sendable {
    let isEnabled: Bool
    let profile: NativeRealtimeProfile
    let region: NativeRealtimeRegion
    let credentialReference: String?
    let qwenWorkspaceID: String?
    let sourceEnabled: Bool

    init(_ settings: NativeRealtimeSettings, sourceID: String) {
        isEnabled = settings.isEnabled
        profile = settings.profile
        region = settings.region
        credentialReference = settings.credentialReference
        qwenWorkspaceID = settings.qwenWorkspaceID
        sourceEnabled = settings.isEnabled(for: sourceID)
    }
}

private struct NativeRealtimeCaptureContext: Equatable, Sendable {
    let sourceID: String
    let sourceToken: UUID
    let captureGeneration: UInt64
    let lifecycleGeneration: Int
    let startupGeneration: Int
    let sourceStartupGeneration: Int
    let nativeConfiguration: NativeSourceConfiguration
}

private struct NativeAcceptedCaptionBinding: Sendable {
    let metadata: RealtimeAcceptedCaptionMetadata
    let context: NativeRealtimeCaptureContext
    var transferDisposition: RealtimeCaptionSubmissionDisposition?
    var terminalDisposition: RealtimeCaptionSubmissionDisposition?
    var readyIdentity: RealtimeSourceReadyIdentity?
    var terminalEventReceived = false
    var earlyEvents: [RealtimeCaptionEventEnvelope] = []
    var nativeCorrectionRevision: UUID?
    var nativeCorrectedSourceText: String?
    var nativeCorrectedTranslatedText: String?
    var nativeCorrectionTranslationState: NativeCorrectedTranslationState = .none
    var nativeCorrectionTask: Task<Void, Never>?

    init(metadata: RealtimeAcceptedCaptionMetadata, context: NativeRealtimeCaptureContext) {
        self.metadata = metadata
        self.context = context
        transferDisposition = nil
        terminalDisposition = nil
        readyIdentity = nil
    }
}

#if DEBUG
actor NativeRegistrationGateForTesting {
    private var reached = false
    private var released = false
    private var reachedContinuation: CheckedContinuation<Void, Never>?
    private var throwingReachedContinuation: CheckedContinuation<Void, any Error>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var reachedTimeoutTask: Task<Void, Never>?

    func suspendUntilReleased() async {
        reached = true
        reachedTimeoutTask?.cancel()
        reachedTimeoutTask = nil
        reachedContinuation?.resume()
        reachedContinuation = nil
        throwingReachedContinuation?.resume()
        throwingReachedContinuation = nil
        guard !released else { return }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitUntilReached() async {
        guard !reached else { return }
        await withCheckedContinuation { reachedContinuation = $0 }
    }

    func waitUntilReached(timeoutNanoseconds: UInt64 = 8_000_000_000) async throws {
        guard !reached else { return }
        try await withCheckedThrowingContinuation { continuation in
            throwingReachedContinuation = continuation
            reachedTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                guard !Task.isCancelled else { return }
                await self?.timeoutReachedWait()
            }
        }
    }

    private func timeoutReachedWait() {
        guard let continuation = throwingReachedContinuation else { return }
        throwingReachedContinuation = nil
        reachedTimeoutTask = nil
        continuation.resume(throwing: NativeRegistrationGateTimeoutForTesting())
    }

    func release() {
        released = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private struct NativeRegistrationGateTimeoutForTesting: Error {}
#endif

private struct RecentArchivedCaption {
    let sourceID: String
    let comparableText: String
    let time: Date
    let promotionID: UUID?
}

private struct LanguagePairRequirement: Hashable {
    let sourceLanguageID: String
    let targetLanguageID: String
}

private struct QueuedCaption: Identifiable, Equatable {
    let id: UUID
    let promotionID: UUID
    let sourceID: String
    let sourceText: String
    let sourceName: String
    let sourceLanguageID: String
    let targetLanguageID: String
    let promotedDraftTranslation: String?
    let capturedAt: Date
    var audioWAVData: Data?
    let correctionAudioPolicyEpoch: Int
    let wasAcceptedInNativeRealtime: Bool
}

private struct SpeechLanguageCatalog {
    let options: [LanguageOption]
    let onDeviceLanguageIDs: Set<String>
}

private enum LanguageResourcePreparationError: LocalizedError, AppLocalizableError {
    case unsupportedSpeechLanguage
    case speechDownloadTimedOut
    case translationDownloadTimedOut

    func localizedDescription(languageID: String) -> String {
        switch self {
        case .unsupportedSpeechLanguage:
            return AppLocalization.string(.speechResourcesNotSupportedOnMacOS, languageID: languageID)
        case .speechDownloadTimedOut:
            return AppLocalization.string(.speechResourceDownloadTimedOut, languageID: languageID)
        case .translationDownloadTimedOut:
            return AppLocalization.string(.translationResourceDownloadTimedOut, languageID: languageID)
        }
    }

    var errorDescription: String? {
        localizedDescription(languageID: "en")
    }
}

private enum LanguageResourceSystemSettingsDestination: Hashable {
    case keyboard
    case translationLanguages

    var urlString: String {
        switch self {
        case .keyboard:
            return "x-apple.systempreferences:com.apple.Keyboard-Settings.extension"
        case .translationLanguages:
            return "x-apple.systempreferences:com.apple.Localization-Settings.extension"
        }
    }
}

struct LanguageResourceStatus: Identifiable, Equatable {
    enum Kind: Int {
        case speech = 0
        case translation = 1
    }

    let id: String
    let kind: Kind
    let title: String
    let detail: String
    let progress: Double?
    let isError: Bool
}

extension View {
    @ViewBuilder
    func v2sTranslationHost(model: AppModel) -> some View {
        if #available(macOS 15.0, *) {
            self.translationTask(model.translationHostConfiguration) { session in
                await model.runTranslationHost(using: session)
            }
        } else {
            self
        }
    }
}
