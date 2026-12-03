# Realtime Settings and Media Contract Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Establish default-off native-realtime configuration, a single source-specific enhancement policy, safe credential storage, and testable media/session contracts without changing ordinary Chat or starting a provider connection.

**Architecture:** Add a separate settings value for the new native path. `AppSettings` migration keeps existing sentence correction behavior, while `CaptionEnhancementPolicy` chooses at most one provider path for each source. A typed media contract carries ephemeral source aliases and generation/utterance identifiers; concrete transports and capture are implemented in later plans.

**Tech Stack:** Swift 5.10, macOS 15, Swift Testing, Security.framework, Swift Package Manager, Xcode project registry.

---

## File map and ownership

- Create `Sources/V2SApp/Models/NativeRealtimeSettings.swift`: allowlisted provider/model, region/workspace configuration, per-source opt-in, default-off migration.
- Create `Sources/V2SApp/Models/RealtimeMediaEvent.swift`: audio/video inputs, source/utterance identity, provider output events, session driver protocol.
- Create `Sources/V2SApp/Services/RealtimeCredentialStore.swift`: Keychain reference-to-secret boundary; no credential bytes in JSON.
- Create `Sources/V2SApp/Services/CaptionEnhancementPolicy.swift`: one effective mode per source across legacy sentence correction and new realtime.
- Modify `Sources/V2SApp/Models/AppSettings.swift`: retain and migrate a `nativeRealtime` setting.
- `Sources/V2SApp/App/AppModel.swift` persistence and session wiring belong to the subsequent native-audio execution plan; do not start native sessions in this plan.
- Modify `v2s.xcodeproj/project.pbxproj`: each production Swift file requires one file reference, one group entry, one build file, and one source-phase entry. `Tests/Docs/xcode-project.test.cjs` discovers sources dynamically and rejects missing explicit registration.
- Create `Tests/V2STests/NativeRealtimeSettingsTests.swift`, `Tests/V2STests/RealtimeCredentialStoreTests.swift`, and `Tests/V2STests/CaptionEnhancementPolicyTests.swift`; modify `Tests/V2STests/AppSettingsTests.swift`.

## Task 1: Default-off provider profile and migration

**Files:** Create `Sources/V2SApp/Models/NativeRealtimeSettings.swift`; modify `Sources/V2SApp/Models/AppSettings.swift`; create `Tests/V2STests/NativeRealtimeSettingsTests.swift`; modify `Tests/V2STests/AppSettingsTests.swift`.

- [ ] **Step 1: Write failing settings tests.** Add these tests before the model exists:

```swift
import Foundation
import Testing
@testable import v2s

@Suite struct NativeRealtimeSettingsTests {
    @Test func defaultsNeverStartOrSelectMedia() {
        let value = NativeRealtimeSettings.default
        #expect(!value.isEnabled)
        #expect(value.enabledSourceIDs.isEmpty)
        #expect(value.profile == .openAIMini)
        #expect(value.credentialReference == nil)
        #expect(value.qwenWorkspaceID == nil)
    }

    @Test func modelAllowlistAndVideoCapabilityStayExplicit() {
        #expect(NativeRealtimeProfile.openAIMini.modelID == "gpt-realtime-2.1-mini")
        #expect(NativeRealtimeProfile.qwenOmniFlash.supportsVideo)
        #expect(NativeRealtimeProfile.geminiLive.supportsVideo)
        #expect(!NativeRealtimeProfile.openAI.modelID.isEmpty)
        #expect(!NativeRealtimeProfile.xAIVoice.supportsVideo)
    }

    @Test func sourceOptInIsUniqueAndExplicit() {
        var value = NativeRealtimeSettings.default
        value.isEnabled = true
        value.enabledSourceIDs = ["mic-2", "mic-1", "mic-2"]
        #expect(value.enabledSourceIDs == ["mic-1", "mic-2"])
        #expect(value.isEnabled(for: "mic-1"))
        #expect(!value.isEnabled(for: "app-1"))
    }
}
```

Append to `AppSettingsTests`:

```swift
@Test func oldSettingsLeaveNativeRealtimeOff() throws {
    let settings = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"correction":{"isEnabled":true}}"#.utf8))
    #expect(settings.correction.isEnabled)
    #expect(settings.nativeRealtime == .default)
}

@Test func nativeRealtimeRoundTripContainsNoSecret() throws {
    var settings = AppSettings.default
    settings.nativeRealtime.isEnabled = true
    settings.nativeRealtime.enabledSourceIDs = ["mic-1"]
    settings.nativeRealtime.credentialReference = "realtime-key-reference"
    let data = try JSONEncoder().encode(settings)
    let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
    #expect(decoded.nativeRealtime.enabledSourceIDs == ["mic-1"])
    #expect(String(decoding: data, as: UTF8.self).contains("realtime-key-reference"))
    #expect(!String(decoding: data, as: UTF8.self).contains("test-secret-value"))
}
```

- [ ] **Step 2: Confirm the red test.** Run with a fresh temp directory:

```sh
test_tmpdir=$(mktemp -d)
TMPDIR="$test_tmpdir" V2S_CLT_TESTING=1 swift test --skip-update --no-parallel --filter NativeRealtimeSettingsTests
```

Expected: compilation fails because `NativeRealtimeSettings` and `NativeRealtimeProfile` do not exist.

- [ ] **Step 3: Implement the model and migration.** Create the new file with this complete model:

```swift
import Foundation

enum NativeRealtimeProvider: String, Codable, Sendable {
    case openAI, qwen, gemini, xAI
}

enum NativeRealtimeRegion: String, CaseIterable, Codable, Sendable {
    case global, china, singapore, unitedStates
}

enum NativeRealtimeProfile: String, CaseIterable, Codable, Sendable {
    case openAIMini, openAI, qwenOmniFlash, geminiLive, xAIVoice, xAIVoiceThinkFast

    var provider: NativeRealtimeProvider {
        switch self {
        case .openAIMini, .openAI: .openAI
        case .qwenOmniFlash: .qwen
        case .geminiLive: .gemini
        case .xAIVoice, .xAIVoiceThinkFast: .xAI
        }
    }

    var modelID: String {
        switch self {
        case .openAIMini: "gpt-realtime-2.1-mini"
        case .openAI: "gpt-realtime-2.1"
        case .qwenOmniFlash: "qwen3.8-omni-flash-realtime"
        case .geminiLive: "gemini-3.8-live"
        case .xAIVoice: "grok-voice-latest"
        case .xAIVoiceThinkFast: "grok-voice-think-fast-2.0"
        }
    }

    var supportsVideo: Bool {
        self == .qwenOmniFlash || self == .geminiLive
    }
}

struct NativeRealtimeSettings: Codable, Equatable, Sendable {
    var isEnabled: Bool
    var profile: NativeRealtimeProfile
    var region: NativeRealtimeRegion
    var credentialReference: String?
    var qwenWorkspaceID: String?
    var enabledSourceIDs: [String] {
        didSet { enabledSourceIDs = Self.normalized(enabledSourceIDs) }
    }

    static let `default` = Self(
        isEnabled: false,
        profile: .openAIMini,
        region: .global,
        credentialReference: nil,
        qwenWorkspaceID: nil,
        enabledSourceIDs: []
    )

    init(
        isEnabled: Bool,
        profile: NativeRealtimeProfile,
        region: NativeRealtimeRegion,
        credentialReference: String?,
        qwenWorkspaceID: String?,
        enabledSourceIDs: [String]
    ) {
        self.isEnabled = isEnabled
        self.profile = profile
        self.region = region
        self.credentialReference = credentialReference
        self.qwenWorkspaceID = qwenWorkspaceID
        self.enabledSourceIDs = Self.normalized(enabledSourceIDs)
    }

    func isEnabled(for sourceID: String) -> Bool {
        isEnabled && enabledSourceIDs.contains(sourceID)
    }

    private static func normalized(_ values: [String]) -> [String] {
        Array(Set(values.filter { !$0.isEmpty })).sorted()
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = (try? c.decode(Bool.self, forKey: .isEnabled)) ?? false
        profile = (try? c.decode(NativeRealtimeProfile.self, forKey: .profile)) ?? .openAIMini
        region = (try? c.decode(NativeRealtimeRegion.self, forKey: .region)) ?? .global
        credentialReference = try? c.decodeIfPresent(String.self, forKey: .credentialReference)
        qwenWorkspaceID = try? c.decodeIfPresent(String.self, forKey: .qwenWorkspaceID)
        enabledSourceIDs = Self.normalized((try? c.decode([String].self, forKey: .enabledSourceIDs)) ?? [])
    }
}
```

Add `var nativeRealtime: NativeRealtimeSettings` beside `correction` in `AppSettings`; add `nativeRealtime: .default` to its static default initialization; add this line after correction decoding:

```swift
nativeRealtime = (try? c.decodeIfPresent(NativeRealtimeSettings.self, forKey: .nativeRealtime)) ?? .default
```

Add `nativeRealtime: NativeRealtimeSettings = .default` as the last argument of the explicit `AppSettings.init` and `self.nativeRealtime = nativeRealtime` in its body. No `apiKey` or arbitrary endpoint field belongs in the new model. Region/model compatibility validation belongs to the adapter plan before a connection opens.

- [ ] **Step 4: Verify green.** Re-run the focused command above. Expected: all `NativeRealtimeSettingsTests` pass. Run the same form with `--filter AppSettingsTests`; expected: all migration and round-trip tests pass.
- [ ] **Step 5: Review diff.** Run `git diff --check` and inspect `git diff -- Sources/V2SApp/Models/AppSettings.swift Sources/V2SApp/Models/NativeRealtimeSettings.swift Tests/V2STests/NativeRealtimeSettingsTests.swift Tests/V2STests/AppSettingsTests.swift`. Expected: only the scoped settings/model changes.

## Task 2: Deterministic source, utterance and media contract

**Files:** Create `Sources/V2SApp/Models/RealtimeMediaEvent.swift`; create `Tests/V2STests/RealtimeMediaEventTests.swift`.

- [ ] **Step 1: Write failing contract tests.** Cover alias derivation, source isolation, bounded payload metadata and generation identity:

```swift
import Foundation
import Testing
@testable import v2s

@Suite struct RealtimeMediaEventTests {
    @Test func aliasesAreEphemeralAndDoNotExposeSourceIDs() {
        let aliases = RealtimeSourceAliases(sourceIDs: ["device-stable-id", "bundle.example.app"])
        #expect(aliases.alias(for: "device-stable-id") == "audio-1")
        #expect(aliases.alias(for: "bundle.example.app") == "audio-2")
        #expect(aliases.alias(for: "unselected") == nil)
        #expect(!String(describing: aliases.publicMappings).contains("device-stable-id"))
    }

    @Test func aVideoFrameCarriesOnlyEphemeralIdentityAndBoundedBytes() {
        let frame = RealtimeVideoFrame(sourceAlias: "visual-composite", capturedAtMonotonicNanoseconds: 12, jpegData: Data([1, 2]))
        #expect(frame.sourceAlias == "visual-composite")
        #expect(frame.jpegData.count == 2)
    }
}
```

- [ ] **Step 2: Confirm red.** Run `swift test` with fresh `TMPDIR`, `--skip-update --no-parallel --filter RealtimeMediaEventTests`. Expected: missing symbols.
- [ ] **Step 3: Add the complete public-internal contract.** Create the new model file with these types (the audio adapters may add new event cases, but may not weaken source/generation identity):

```swift
import Foundation

struct RealtimeSourceAliases: Sendable {
    private let aliasesBySourceID: [String: String]
    let publicMappings: [String]

    init(sourceIDs: [String]) {
        var aliasesBySourceID: [String: String] = [:]
        var publicMappings: [String] = []
        for sourceID in sourceIDs where aliasesBySourceID[sourceID] == nil {
            let alias = "audio-\(publicMappings.count + 1)"
            aliasesBySourceID[sourceID] = alias
            publicMappings.append(alias)
        }
        self.aliasesBySourceID = aliasesBySourceID
        self.publicMappings = publicMappings
    }

    func alias(for sourceID: String) -> String? {
        aliasesBySourceID[sourceID]
    }
}

struct RealtimeAudioChunk: Equatable, Sendable {
    let sourceAlias: String
    let generation: Int
    let capturedAtMonotonicNanoseconds: UInt64
    let pcm16LEData: Data
    let sampleRate: Int
}

struct RealtimeVideoFrame: Equatable, Sendable {
    let sourceAlias: String
    let capturedAtMonotonicNanoseconds: UInt64
    let jpegData: Data
}

struct RealtimeUtterance: Equatable, Sendable {
    let sourceAlias: String
    let generation: Int
    let captionID: UUID
    let utteranceID: String
    let startMonotonicNanoseconds: UInt64
    let endMonotonicNanoseconds: UInt64
}

enum RealtimeFailureCode: String, Equatable, Sendable {
    case invalidConfiguration, permissionDenied, connectionFailed, rateLimited
    case capabilityRejected, sessionExpired, backpressure, malformedResponse
}

enum RealtimeProviderEvent: Equatable, Sendable {
    case correctedText(utteranceID: String, text: String)
    case suggestion(text: String)
    case expired
    case failure(RealtimeFailureCode)
}

protocol RealtimeSessionDriving: Sendable {
    func start(sourceAlias: String, generation: Int) async throws
    func sendAudioChunk(_ chunk: RealtimeAudioChunk) async throws
    func commit(_ utterance: RealtimeUtterance) async throws
    func sendVideoFrame(_ frame: RealtimeVideoFrame) async throws
    func events() async -> AsyncStream<RealtimeProviderEvent>
    func stop() async
}
```

The private dictionary is in-memory only; no `Codable` conformance or logging is permitted for media contracts.
- [ ] **Step 4: Verify green and static privacy boundary.** Re-run the focused test command. Expected: pass. Search the new model for `Logger`, `print`, and source-identity string interpolation; expected: no raw-media logging.
- [ ] **Step 5: Review diff.** Run `git diff --check`; expected: no whitespace errors.

## Task 3: Keychain credential boundary and exclusive provider policy

**Files:** Create `Sources/V2SApp/Services/RealtimeCredentialStore.swift`; create `Sources/V2SApp/Services/CaptionEnhancementPolicy.swift`; create `Tests/V2STests/RealtimeCredentialStoreTests.swift`; create `Tests/V2STests/CaptionEnhancementPolicyTests.swift`.

- [ ] **Step 1: Write failing policy tests.** Use synthetic source IDs and both settings values:

```swift
import Testing
@testable import v2s

@Suite struct CaptionEnhancementPolicyTests {
    @Test func nativeRealtimeWinsOnlyForExplicitSource() {
        var correction = CorrectionSettings.default
        correction.isEnabled = true
        var native = NativeRealtimeSettings.default
        native.isEnabled = true
        native.enabledSourceIDs = ["mic-1"]
        #expect(CaptionEnhancementPolicy.mode(for: "mic-1", correction: correction, nativeRealtime: native) == .nativeRealtime)
        #expect(CaptionEnhancementPolicy.mode(for: "app-1", correction: correction, nativeRealtime: native) == .sentenceCorrection)
    }

    @Test func migrationKeepsLegacyChoice() {
        var correction = CorrectionSettings.default
        correction.isEnabled = true
        #expect(CaptionEnhancementPolicy.mode(for: "mic-1", correction: correction, nativeRealtime: .default) == .sentenceCorrection)
    }
}
```

- [ ] **Step 2: Confirm red.** Run focused Swift tests with fresh `TMPDIR`, `--skip-update --no-parallel --filter CaptionEnhancementPolicyTests`. Expected: missing policy symbols.
- [ ] **Step 3: Implement exclusive policy.** Define `CaptionEnhancementMode: Equatable, Sendable` with `.localOnly`, `.sentenceCorrection`, `.nativeRealtime`. Define the pure policy function exactly as follows:

```swift
static func mode(
    for sourceID: String,
    correction: CorrectionSettings,
    nativeRealtime: NativeRealtimeSettings
) -> CaptionEnhancementMode {
    if nativeRealtime.isEnabled(for: sourceID) { return .nativeRealtime }
    if correction.isEnabled(for: sourceID) { return .sentenceCorrection }
    return .localOnly
}
```

The UI and AppModel execution plan must call this policy for each source instead of evaluating both booleans independently.

- [ ] **Step 4: Write Keychain red tests using an injected in-memory backend.** Add this test file; no test invokes macOS Keychain:

```swift
import Foundation
import Testing
@testable import v2s

private actor MemoryCredentialBackend: RealtimeCredentialBackend {
    private var secrets: [String: String] = [:]
    func put(reference: String, secret: String) async throws { secrets[reference] = secret }
    func get(reference: String) async throws -> String? { secrets[reference] }
    func remove(reference: String) async throws { secrets.removeValue(forKey: reference) }
}

@Suite struct RealtimeCredentialStoreTests {
    @Test func roundTripAndDeleteWithoutSettingsSecret() async throws {
        let store = RealtimeCredentialStore(backend: MemoryCredentialBackend())
        try await store.save(reference: "native-key-1", secret: "test-secret-value")
        #expect(try await store.load(reference: "native-key-1") == "test-secret-value")
        try await store.delete(reference: "native-key-1")
        #expect(try await store.load(reference: "native-key-1") == nil)
        let json = try JSONEncoder().encode(AppSettings.default)
        #expect(!String(decoding: json, as: UTF8.self).contains("test-secret-value"))
    }

    @Test func emptySecretAndUnsafeReferenceFailBeforeBackendCall() async throws {
        let store = RealtimeCredentialStore(backend: MemoryCredentialBackend())
        do {
            try await store.save(reference: "native-key-1", secret: "")
            Issue.record("empty secret was accepted")
        } catch let error as RealtimeCredentialError {
            #expect(error == .emptySecret)
        }
        do {
            try await store.save(reference: "../unsafe", secret: "value")
            Issue.record("unsafe reference was accepted")
        } catch let error as RealtimeCredentialError {
            #expect(error == .invalidReference)
        }
    }
}
```

- [ ] **Step 5: Confirm red.** Run a fresh-TMPDIR `swift test --skip-update --no-parallel --filter RealtimeCredentialStoreTests` on a full-Xcode runner. Expected: missing `RealtimeCredentialBackend` and `RealtimeCredentialStore` symbols, not any real Keychain access.
- [ ] **Step 6: Implement Keychain storage and validation.** Create the new service file with this exact boundary:

```swift
import Foundation
import Security

enum RealtimeCredentialError: Error, Equatable, Sendable {
    case invalidReference, emptySecret, unavailable
}

protocol RealtimeCredentialBackend: Sendable {
    func put(reference: String, secret: String) async throws
    func get(reference: String) async throws -> String?
    func remove(reference: String) async throws
}

struct RealtimeCredentialStore: Sendable {
    let backend: any RealtimeCredentialBackend

    init(backend: any RealtimeCredentialBackend = KeychainRealtimeCredentialBackend()) {
        self.backend = backend
    }

    func save(reference: String, secret: String) async throws {
        try validate(reference)
        guard !secret.isEmpty else { throw RealtimeCredentialError.emptySecret }
        try await backend.put(reference: reference, secret: secret)
    }

    func load(reference: String) async throws -> String? {
        try validate(reference)
        return try await backend.get(reference: reference)
    }

    func delete(reference: String) async throws {
        try validate(reference)
        try await backend.remove(reference: reference)
    }

    private func validate(_ reference: String) throws {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        guard !reference.isEmpty, reference.utf8.count <= 128,
              reference.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw RealtimeCredentialError.invalidReference
        }
    }
}

actor KeychainRealtimeCredentialBackend: RealtimeCredentialBackend {
    private let service = "com.franklioxygen.v2s.native-realtime"

    func put(reference: String, secret: String) throws {
        let query = baseQuery(reference)
        let value = Data(secret.utf8)
        let update: [String: Any] = [kSecValueData as String: value]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw RealtimeCredentialError.unavailable }
        var add = query
        add[kSecValueData as String] = value
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else {
            throw RealtimeCredentialError.unavailable
        }
    }

    func get(reference: String) throws -> String? {
        var query = baseQuery(reference)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let secret = String(data: data, encoding: .utf8) else {
            throw RealtimeCredentialError.unavailable
        }
        return secret
    }

    func remove(reference: String) throws {
        let status = SecItemDelete(baseQuery(reference) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw RealtimeCredentialError.unavailable
        }
    }

    private func baseQuery(_ reference: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: reference,
        ]
    }
}
```

- [ ] **Step 7: Verify green and inspect security behavior.** Run focused `RealtimeCredentialStoreTests` on a full-Xcode runner; expected: pass. Inspect `git diff` for secret interpolation and `settings.json` writes; expected: no raw secret persistence. Run `git diff --check`.

## Task 4: Baseline regression and handoff

**Files:** Modify `v2s.xcodeproj/project.pbxproj` for the new source files.

- [ ] **Step 1: Register every new production source.** Run `node --test Tests/Docs/xcode-project.test.cjs` before editing and observe the missing `PBXFileReference` failure. For each newly created Swift source, add a unique `PBXFileReference`, `PBXBuildFile`, correct `PBXGroup.children` entry and `PBXSourcesBuildPhase.files` entry; re-run the test. Expected: the “Xcode target dynamically registers every production Swift source” test passes and lists no missing/duplicate entries.
- [ ] **Step 2: Run all Swift tests with fresh temporary storage on a complete-Xcode runner.** Run:

```sh
test_tmpdir=$(mktemp -d)
TMPDIR="$test_tmpdir" V2S_CLT_TESTING=1 swift test --skip-update --no-parallel
```

Expected: all existing and new tests pass with zero failures on CI. The local Command Line Tools 27.0 installation cannot compile even the unchanged baseline because its `SwiftUIMacros` plugin is absent; this was reproduced before source edits. Do not report the local Swift suite as passing. Locally use `swiftc -parse` for changed Swift syntax and a separately compiled pure-model harness where possible, while preserving full CI as a required gate.
- [ ] **Step 3: Run documentation tests and diff checks.** Run `node --test Tests/Docs/*.test.cjs`, `git diff --check`, and `git status --short`. Expected: no failing tests or accidental build artifacts.
- [ ] **Step 4: Commit only after user-approved commit scope.** Stage only the scoped source, tests and project registry; use a descriptive local commit. Do not push, open a PR, run paid provider calls, or treat this foundation as the complete feature.

## Cross-plan handoff and completion boundary

This plan alone does not satisfy the approved feature. Native adapter/session/capture integration, ScreenCaptureKit visual selection, multi-image ordinary Chat context, localized UI/privacy copy and full Xcode CI validation are separate plans and must be completed before the goal can be marked complete. Shared type ownership is fixed here: the audio plan owns `RealtimeVideoFrame` and `RealtimeSessionDriving.sendVideoFrame(_:)`; the visual plan consumes them. The visual plan owns `AssistantVisualContextSnapshot` and `LabeledVisualFrame`; the ordinary Chat plan consumes them and owns `AssistantImageInput` encoding/retry.
