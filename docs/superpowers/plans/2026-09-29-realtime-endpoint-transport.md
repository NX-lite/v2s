# Realtime Endpoint and WebSocket Transport Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Provide validated, provider-specific realtime WebSocket connection requests and a fakeable transport that never leaks credentials or raw media through errors or logs.

**Architecture:** A pure resolver maps the allowlisted `NativeRealtimeProfile`, Qwen region/workspace and Keychain-loaded secret to one `wss` request. A socket factory and connection protocol isolate `URLSessionWebSocketTask`; vendor adapters consume the same interface in later plans, while offline tests inspect request shape and simulate socket messages without opening a connection.

**Tech Stack:** Swift 5.10, Foundation URLComponents/URLSessionWebSocketTask, Swift Testing, macOS 15, existing Xcode explicit source registry.

**Official references:** [OpenAI WebSockets](https://developers.openai.com/api/docs/guides/voice-websockets), [Qwen WebSocket endpoints](https://help.aliyun.com/en/model-studio/realtime-websocket-overview), [Gemini Live raw WebSockets](https://ai.google.dev/gemini-api/docs/live-api/get-started-websocket), [xAI Speech to Speech](https://docs.x.ai/developers/model-capabilities/audio/speech-to-speech).

---

## File map

- Create `Sources/V2SApp/Services/RealtimeEndpointResolver.swift`: pure provider URL/header construction and configuration validation.
- Create `Sources/V2SApp/Services/RealtimeWebSocketTransport.swift`: fakeable connection/factory protocols and `URLSessionWebSocketTask` adapter; no diagnostics containing request URLs, headers or payloads.
- Create `Tests/V2STests/RealtimeEndpointResolverTests.swift` and `Tests/V2STests/RealtimeWebSocketTransportTests.swift`: offline request and fake-transport contract tests.
- Add both production files to `v2s.xcodeproj/project.pbxproj` exactly once in file references, groups, build files and source phase.

## Task 1: Validated provider URLs and authentication

**Files:** Create `Sources/V2SApp/Services/RealtimeEndpointResolver.swift`; create `Tests/V2STests/RealtimeEndpointResolverTests.swift`.

- [ ] **Step 1: Write the failing tests.** The tests use fake key text only, make no request, and never print a URL containing the fake key:

```swift
import Foundation
import Testing
@testable import v2s

@Suite struct RealtimeEndpointResolverTests {
    @Test func bearerProvidersUseTheirOwnWSSHosts() throws {
        let cases: [(NativeRealtimeProfile, String)] = [
            (.openAIMini, "api.openai.com"),
            (.xAIVoice, "api.x.ai"),
        ]
        for (profile, host) in cases {
            var settings = NativeRealtimeSettings.default
            settings.profile = profile
            let request = try RealtimeEndpointResolver.request(settings: settings, credential: "dummy-key")
            #expect(request.url?.scheme == "wss")
            #expect(request.url?.host == host)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer dummy-key")
        }
    }

    @Test func qwenRequiresValidWorkspaceAndSupportedRegion() throws {
        var settings = NativeRealtimeSettings.default
        settings.profile = .qwenOmniFlash
        settings.region = .singapore
        settings.qwenWorkspaceID = "workspace-123"
        let request = try RealtimeEndpointResolver.request(settings: settings, credential: "dummy-key")
        #expect(request.url?.host == "workspace-123.ap-southeast-1.maas.aliyuncs.com")
        #expect(request.url?.path == "/api-ws/v1/realtime")
        #expect(URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "model" })?.value == "qwen3.8-omni-flash-realtime")
        settings.region = .unitedStates
        #expect(throws: RealtimeEndpointError.self) {
            try RealtimeEndpointResolver.request(settings: settings, credential: "dummy-key")
        }
        settings.region = .china
        settings.qwenWorkspaceID = "bad/host"
        #expect(throws: RealtimeEndpointError.self) {
            try RealtimeEndpointResolver.request(settings: settings, credential: "dummy-key")
        }
    }

    @Test func geminiKeyIsEscapedInQueryOnly() throws {
        var settings = NativeRealtimeSettings.default
        settings.profile = .geminiLive
        let request = try RealtimeEndpointResolver.request(settings: settings, credential: "dummy&key")
        #expect(request.url?.host == "generativelanguage.googleapis.com")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "key" })?.value == "dummy&key")
    }
}
```

- [ ] **Step 2: Confirm red.** On full-Xcode CI run a fresh-TMPDIR `swift test --skip-update --no-parallel --filter RealtimeEndpointResolverTests`; expected compile failure for the missing resolver. On the CLT-only local host use an isolated pure-Swift harness with the same assertions; compile before adding the resolver and observe `cannot find 'RealtimeEndpointResolver' in scope`.
- [ ] **Step 3: Implement request construction.** Create this complete resolver, using `URLComponents` for query encoding and a generic error type with no secret-bearing associated detail:

```swift
import Foundation

enum RealtimeEndpointError: Error, Equatable, Sendable {
    case invalidCredential, invalidWorkspace, unsupportedRegion, invalidURL
}

enum RealtimeEndpointResolver {
    static func request(settings: NativeRealtimeSettings, credential: String) throws -> URLRequest {
        guard !credential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RealtimeEndpointError.invalidCredential
        }

        let profile = settings.profile
        var components = URLComponents()
        components.scheme = "wss"
        switch profile.provider {
        case .openAI:
            guard settings.region == .global else { throw RealtimeEndpointError.unsupportedRegion }
            components.host = "api.openai.com"
            components.path = "/v1/realtime"
        case .qwen:
            guard let workspace = settings.qwenWorkspaceID,
                  validWorkspace(workspace) else { throw RealtimeEndpointError.invalidWorkspace }
            switch settings.region {
            case .china: components.host = "\(workspace).cn-beijing.maas.aliyuncs.com"
            case .singapore: components.host = "\(workspace).ap-southeast-1.maas.aliyuncs.com"
            default: throw RealtimeEndpointError.unsupportedRegion
            }
            components.path = "/api-ws/v1/realtime"
        case .gemini:
            guard settings.region == .global else { throw RealtimeEndpointError.unsupportedRegion }
            components.host = "generativelanguage.googleapis.com"
            components.path = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
            components.queryItems = [URLQueryItem(name: "key", value: credential)]
        case .xAI:
            guard settings.region == .global else { throw RealtimeEndpointError.unsupportedRegion }
            components.host = "api.x.ai"
            components.path = "/v1/realtime"
        }
        if profile.provider != .gemini {
            components.queryItems = [URLQueryItem(name: "model", value: profile.modelID)]
        }
        guard let url = components.url, url.scheme == "wss" else {
            throw RealtimeEndpointError.invalidURL
        }
        var request = URLRequest(url: url)
        if profile.provider != .gemini {
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private static func validWorkspace(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 63,
              value.first != "-", value.last != "-" else { return false }
        return value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) ||
            (97...122).contains($0) || $0 == 45
        }
    }
}
```

- [ ] **Step 4: Verify green.** Run the focused tests in CI and the isolated harness locally. Expected: pass; inspection of test output must not show the key or full Gemini URL.

## Task 2: Fakeable WebSocket boundary

**Files:** Create `Sources/V2SApp/Services/RealtimeWebSocketTransport.swift`; create `Tests/V2STests/RealtimeWebSocketTransportTests.swift`.

- [ ] **Step 1: Write the failing transport contract test.** The fake must record text/binary sends in memory without network access, and exercise a synthetic receive/close cycle:

```swift
import Foundation
import Testing
@testable import v2s

private actor FakeRealtimeSocket: RealtimeWebSocketConnection {
    private var sent: [RealtimeSocketMessage] = []
    private var messages: [RealtimeSocketMessage] = [.text("{\"type\":\"session.created\"}")]
    private var closed = false
    func send(_ message: RealtimeSocketMessage) async throws { sent.append(message) }
    func receive() async throws -> RealtimeSocketMessage { messages.removeFirst() }
    func close() async { closed = true }
    func snapshot() -> ([RealtimeSocketMessage], Bool) { (sent, closed) }
}

@Suite struct RealtimeWebSocketTransportTests {
    @Test func fakeSocketExchangesOnlyExplicitMessages() async throws {
        let socket = FakeRealtimeSocket()
        try await socket.send(.text("{\"type\":\"session.update\"}"))
        #expect(try await socket.receive() == .text("{\"type\":\"session.created\"}"))
        await socket.close()
        let (sent, closed) = await socket.snapshot()
        #expect(sent.count == 1)
        #expect(closed)
    }
}
```

- [ ] **Step 2: Confirm red.** Use full-Xcode focused Swift test or isolated compiler; expected missing `RealtimeWebSocketConnection` and `RealtimeSocketMessage`, not any real network call.
- [ ] **Step 3: Implement the boundary.** Define the following exact signatures; production maps all thrown URLSession errors to `RealtimeTransportError.connectionFailed` without copying localized details:

```swift
import Foundation

enum RealtimeSocketMessage: Equatable, Sendable {
    case text(String), binary(Data)
}

enum RealtimeTransportError: Error, Equatable, Sendable {
    case connectionFailed, closed, unsupportedMessage
}

protocol RealtimeWebSocketConnection: Sendable {
    func send(_ message: RealtimeSocketMessage) async throws
    func receive() async throws -> RealtimeSocketMessage
    func close() async
}

protocol RealtimeWebSocketConnecting: Sendable {
    func connect(request: URLRequest) async throws -> any RealtimeWebSocketConnection
}

struct URLSessionRealtimeWebSocketConnector: RealtimeWebSocketConnecting {
    func connect(request: URLRequest) async throws -> any RealtimeWebSocketConnection {
        let task = URLSession.shared.webSocketTask(with: request)
        task.resume()
        return URLSessionRealtimeWebSocketConnection(task: task)
    }
}

actor URLSessionRealtimeWebSocketConnection: RealtimeWebSocketConnection {
    private let task: URLSessionWebSocketTask
    private var isClosed = false

    init(task: URLSessionWebSocketTask) { self.task = task }

    func send(_ message: RealtimeSocketMessage) async throws {
        guard !isClosed else { throw RealtimeTransportError.closed }
        do {
            switch message {
            case .text(let text): try await task.send(.string(text))
            case .binary(let data): try await task.send(.data(data))
            }
        } catch { throw RealtimeTransportError.connectionFailed }
    }

    func receive() async throws -> RealtimeSocketMessage {
        guard !isClosed else { throw RealtimeTransportError.closed }
        do {
            switch try await task.receive() {
            case .string(let text): return .text(text)
            case .data(let data): return .binary(data)
            @unknown default: throw RealtimeTransportError.unsupportedMessage
            }
        } catch let error as RealtimeTransportError {
            throw error
        } catch {
            throw RealtimeTransportError.connectionFailed
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        task.cancel(with: .goingAway, reason: nil)
    }
}
```

- [ ] **Step 4: Verify green and privacy.** Focused fake tests pass on CI; local isolated compile passes. Search the new transport source for `Logger`, `print`, `localizedDescription`, `String(describing:)` and interpolation of request/media; expected none. No test instantiates the production connector.

## Task 3: Xcode registration and regression

**Files:** Modify `v2s.xcodeproj/project.pbxproj`.

- [ ] **Step 1: Observe then repair registry failure.** Run `node --test Tests/Docs/xcode-project.test.cjs`; expect missing `PBXFileReference` entries for the two files. Add exactly one file reference, build file, group entry, and source-phase entry for each, following `CaptionEnhancementPolicy.swift` as the existing template.
- [ ] **Step 2: Run `node --test Tests/Docs/*.test.cjs`, `git diff --check`, and `swiftc -parse` for changed Swift files.** Expected: all 24 docs tests pass, no whitespace/syntax errors.
- [ ] **Step 3: Push only the feature branch for the user's requested GitHub CI.** First review the exact staged diff and verify remote branch has not advanced unexpectedly. CI must run Swift tests and Xcode Debug, Release, and universal checks; a green build proves compile/test coverage, not real provider acceptance. Do not call a paid provider, merge, create a PR, or release.
