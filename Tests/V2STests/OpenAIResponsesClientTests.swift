import Foundation
import Testing
@testable import v2s

@Suite struct OpenAIResponsesClientTests {
    @Test func requestConfigurationRejectsNewlineModelAndAPIKeyWithoutTransport() async {
        let invalidModelTransport = StubHTTPTransport(stubs: [])
        let invalidModelClient = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://example.invalid/v1",
            model: "gpt-test\nmalicious",
            transport: invalidModelTransport
        )

        #expect(throws: OpenAIResponsesClient.ClientError.invalidRequest) {
            try invalidModelClient.validateRequestConfiguration()
        }
        #expect(await invalidModelTransport.requestCount() == 0)

        let injectedKey = "header-secret\r\nX-Injected: true"
        let invalidKeyTransport = StubHTTPTransport(stubs: [])
        let invalidKeyClient = OpenAIResponsesClient(
            apiKey: injectedKey,
            baseURLString: "https://example.invalid/v1",
            model: "gpt-test",
            transport: invalidKeyTransport
        )

        do {
            try invalidKeyClient.validateRequestConfiguration()
            Issue.record("Expected a malformed API-key error")
        } catch let error as OpenAIResponsesClient.ClientError {
            #expect(error == .invalidRequest)
            #expect(!(error.errorDescription ?? "").contains(injectedKey))
        } catch {
            Issue.record("Expected ClientError, got \(error)")
        }
        #expect(await invalidKeyTransport.requestCount() == 0)
    }

    @Test func requestConfigurationAcceptsOpenAIAndGeminiEndpoints() throws {
        let openAIClient = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://example.invalid/v1/responses",
            model: "gpt-test"
        )
        let geminiClient = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta",
            model: "gemini-test"
        )

        try openAIClient.validateRequestConfiguration()
        try geminiClient.validateRequestConfiguration()
    }

    @Test func openAIRequestUsesNormalizedChatEndpointAndBearerHeader() async throws {
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: chatResponse("hello"))])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://example.invalid/v1/",
            model: "gpt-test",
            transport: transport
        )

        let response = try await client.respond(instructions: "Be concise.", prompt: "Hi", screenshotPNGData: nil)
        let request = try #require(await transport.firstRequest())

        #expect(response == .init(text: "hello", imageWasSent: false))
        #expect(request.url?.absoluteString == "https://example.invalid/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-placeholder-key")
    }

    @Test func openAIImageRequestUsesTextAndDataURLParts() async throws {
        let image = Data([0x89, 0x50, 0x4E, 0x47])
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: chatResponse("seen"))])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key", baseURLString: "https://example.invalid/v1", model: "gpt-test", transport: transport
        )

        let response = try await client.respond(instructions: "System", prompt: "Describe it", screenshotPNGData: image)
        let body = try requestBody(await transport.firstRequest())
        let messages = try #require(body["messages"] as? [[String: Any]])
        let userContent = try #require(messages.last?["content"] as? [[String: Any]])
        let imagePart = try #require(userContent.first { $0["type"] as? String == "image_url" })
        let imageURL = try #require((imagePart["image_url"] as? [String: Any])?["url"] as? String)

        #expect(response.imageWasSent)
        #expect(userContent.contains { $0["type"] as? String == "text" && $0["text"] as? String == "Describe it" })
        #expect(imageURL == "data:image/png;base64,iVBORw==")
    }

    @Test func openAIResponsesEndpointUsesResponsesWireFormat() async throws {
        let payload = Data("""
        {"output":[{"content":[{"type":"output_text","text":"response text"}]}]}
        """.utf8)
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: payload)])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key", baseURLString: "https://example.invalid/v1/responses", model: "gpt-test", transport: transport
        )

        let response = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: Data([1, 2]))
        let request = try #require(await transport.firstRequest())
        let body = try requestBody(request)
        let input = try #require(body["input"] as? [[String: Any]])
        let content = try #require(input.first?["content"] as? [[String: Any]])
        let image = try #require(content.first { $0["type"] as? String == "input_image" })

        #expect(request.url?.path == "/v1/responses")
        #expect(body["instructions"] as? String == "System")
        #expect(content.contains { $0["type"] as? String == "input_text" && $0["text"] as? String == "Question" })
        #expect((image["image_url"] as? String)?.hasPrefix("data:image/png;base64,") == true)
        #expect(response == .init(text: "response text", imageWasSent: true))
    }

    @Test func geminiRequestUsesGenerateContentEndpointAndInlinePNG() async throws {
        let payload = Data("""
        {"candidates":[{"content":{"parts":[{"text":"gemini text"}]}}]}
        """.utf8)
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: payload)])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key", baseURLString: "https://generativelanguage.googleapis.com/v1beta", model: "gemini 2.0", transport: transport
        )

        let response = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: Data([1, 2]))
        let request = try #require(await transport.firstRequest())
        let body = try requestBody(request)
        let contents = try #require(body["contents"] as? [[String: Any]])
        let parts = try #require(contents.first?["parts"] as? [[String: Any]])
        let inlineData = try #require((parts.first { $0["inline_data"] != nil })?["inline_data"] as? [String: Any])

        #expect(request.url?.absoluteString.contains("/v1beta/models/gemini%202.0:generateContent") == true)
        #expect(request.url?.query?.contains("key=test-placeholder-key") == true)
        #expect(inlineData["mime_type"] as? String == "image/png")
        #expect(inlineData["data"] as? String == "AQI=")
        #expect(response == .init(text: "gemini text", imageWasSent: true))
    }

    @Test func responsesPayloadIgnoresNonTextOutputItems() async throws {
        let payload = Data("""
        {"output":[
          {"type":"reasoning","summary":[]},
          {"type":"message","content":[{"type":"output_text","text":"usable text"}]}
        ]}
        """.utf8)
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: payload)])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key", baseURLString: "https://example.invalid/v1/responses", model: "gpt-test", transport: transport
        )

        let response = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)

        #expect(response == .init(text: "usable text", imageWasSent: false))
    }

    @Test func modelDiscoveryFiltersUnsupportedGeminiModels() async throws {
        let payload = Data("""
        {"models":[
          {"name":"models/gemini-z","supportedGenerationMethods":["generateContent"]},
          {"name":"models/embed-only","supportedGenerationMethods":["embedContent"]},
          {"name":"models/gemini-a","supportedGenerationMethods":["generateContent"]},
          {"name":"models/gemini-a","supportedGenerationMethods":["generateContent"]}
        ]}
        """.utf8)
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: payload)])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key", baseURLString: "https://generativelanguage.googleapis.com/v1beta", model: "gemini-a", transport: transport
        )

        let models = try await client.fetchAvailableModels()
        let request = try #require(await transport.firstRequest())

        #expect(request.url?.path == "/v1beta/models")
        #expect(models == ["gemini-a", "gemini-z"])
    }

    @Test func geminiConcreteGenerateContentEndpointIsNotDuplicatedAndReplacesKey() async throws {
        let payload = Data("""
        {"candidates":[{"content":{"parts":[{"text":"gemini text"}]}}]}
        """.utf8)
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: payload)])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta/models/gemini-test:generateContent?key=old-key&alt=json",
            model: "ignored-model",
            transport: transport
        )

        _ = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        let request = try #require(await transport.firstRequest())
        let url = try #require(request.url)
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let queryItems = components.queryItems ?? []

        #expect(request.url?.path == "/v1beta/models/gemini-test:generateContent")
        #expect(queryItems.filter { $0.name == "key" }.map(\.value) == ["test-placeholder-key"])
        #expect(queryItems.first { $0.name == "alt" }?.value == "json")
    }

    @Test func geminiModelDiscoveryEndpointIsNotDuplicatedAndReplacesKey() async throws {
        let payload = Data("""
        {"models":[{"name":"models/gemini-a","supportedGenerationMethods":["generateContent"]}]}
        """.utf8)
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: payload)])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta/models?key=old-key&alt=json",
            model: "gemini-a",
            transport: transport
        )

        _ = try await client.fetchAvailableModels()
        let request = try #require(await transport.firstRequest())
        let url = try #require(request.url)
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let queryItems = components.queryItems ?? []

        #expect(request.url?.path == "/v1beta/models")
        #expect(queryItems.filter { $0.name == "key" }.map(\.value) == ["test-placeholder-key"])
        #expect(queryItems.first { $0.name == "alt" }?.value == "json")
    }

    @Test func geminiConcreteBaseRoutesRespondAndModelDiscoveryIndependently() async throws {
        let generatePayload = Data("""
        {"candidates":[{"content":{"parts":[{"text":"gemini text"}]}}]}
        """.utf8)
        let modelsPayload = Data("""
        {"models":[{"name":"models/gemini-a","supportedGenerationMethods":["generateContent"]}]}
        """.utf8)
        let transport = StubHTTPTransport(stubs: [
            .init(status: 200, data: generatePayload),
            .init(status: 200, data: modelsPayload),
        ])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta/models/gemini-test:generateContent?alt=json",
            model: "ignored-model",
            transport: transport
        )

        _ = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        _ = try await client.fetchAvailableModels()
        let requests = await transport.requestsSnapshot()

        #expect(requests.count == 2)
        #expect(requests[0].url?.path == "/v1beta/models/gemini-test:generateContent")
        #expect(requests[1].url?.path == "/v1beta/models")
        #expect(requests[1].url?.query?.contains("alt=json") == true)
    }

    @Test func geminiModelsBaseRoutesModelDiscoveryAndRespondIndependently() async throws {
        let modelsPayload = Data("""
        {"models":[{"name":"models/gemini-a","supportedGenerationMethods":["generateContent"]}]}
        """.utf8)
        let generatePayload = Data("""
        {"candidates":[{"content":{"parts":[{"text":"gemini text"}]}}]}
        """.utf8)
        let transport = StubHTTPTransport(stubs: [
            .init(status: 200, data: modelsPayload),
            .init(status: 200, data: generatePayload),
        ])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta/models",
            model: "gemini-a",
            transport: transport
        )

        _ = try await client.fetchAvailableModels()
        _ = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        let requests = await transport.requestsSnapshot()

        #expect(requests.count == 2)
        #expect(requests[0].url?.path == "/v1beta/models")
        #expect(requests[1].url?.path == "/v1beta/models/gemini-a:generateContent")
    }

    @Test func geminiKeyReplacementPreservesRawEncodingOfOtherQueryPairs() async throws {
        let payload = Data("""
        {"candidates":[{"content":{"parts":[{"text":"gemini text"}]}}]}
        """.utf8)
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: payload)])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta?trace=a%2Bb&route=a%2Fb&key=old",
            model: "gemini-a",
            transport: transport
        )

        _ = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        let request = try #require(await transport.firstRequest())
        let url = try #require(request.url)
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

        #expect(components.percentEncodedQuery == "trace=a%2Bb&route=a%2Fb&key=test-placeholder-key")
    }

    @Test func openAIEndpointNormalizationPreservesQueryValuesEndingInSlash() async throws {
        let payload = Data("""
        {"output":[{"content":[{"type":"output_text","text":"response text"}]}]}
        """.utf8)
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: payload)])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://example.invalid/v1/responses?path=/",
            model: "gpt-test",
            transport: transport
        )

        _ = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        let request = try #require(await transport.firstRequest())
        let url = try #require(request.url)
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

        #expect(request.url?.path == "/v1/responses")
        #expect(components.queryItems?.first { $0.name == "path" }?.value == "/")
    }

    @Test func missingKeyFailsBeforeTransport() async {
        let transport = StubHTTPTransport(stubs: [])
        let client = OpenAIResponsesClient(apiKey: "  ", baseURLString: "https://example.invalid/v1", model: "gpt-test", transport: transport)

        await #expect(throws: OpenAIResponsesClient.ClientError.missingAPIKey) {
            try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        }
        #expect(await transport.requestCount() == 0)
    }

    @Test func imageCapabilityErrorIsTypedAndDoesNotExposeAPIKey() async {
        let payload = Data("{\"error\":{\"message\":\"Vision unavailable for test-placeholder-key\"}}".utf8)
        let transport = StubHTTPTransport(stubs: [.init(status: 400, data: payload)])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key", baseURLString: "https://example.invalid/v1", model: "gpt-test", transport: transport
        )

        do {
            _ = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: Data([1]))
            Issue.record("Expected imageUnsupported")
        } catch let error as OpenAIResponsesClient.ClientError {
            guard case .imageUnsupported(let message) = error else {
                Issue.record("Expected imageUnsupported, got \(error)")
                return
            }
            #expect(!message.contains("test-placeholder-key"))
            #expect(!(error.errorDescription ?? "").contains("test-placeholder-key"))
        } catch {
            Issue.record("Expected ClientError, got \(error)")
        }
    }

    @Test func imageKeywordsOnAuthenticationAndRateLimitRemainHTTPError() async {
        for status in [401, 429] {
            let payload = Data("{\"error\":{\"message\":\"Vision image request rejected\"}}".utf8)
            let transport = StubHTTPTransport(stubs: [.init(status: status, data: payload)])
            let client = OpenAIResponsesClient(
                apiKey: "test-placeholder-key", baseURLString: "https://example.invalid/v1", model: "gpt-test", transport: transport
            )

            do {
                _ = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: Data([1]))
                Issue.record("Expected HTTP \(status) error")
            } catch let error as OpenAIResponsesClient.ClientError {
                guard case .http(let actualStatus, let message) = error else {
                    Issue.record("Expected HTTP error, got \(error)")
                    continue
                }
                #expect(actualStatus == status)
                #expect(message.localizedCaseInsensitiveContains("vision"))
            } catch {
                Issue.record("Expected ClientError, got \(error)")
            }
        }
    }

    @Test func imageKeywordsWithoutScreenshotRemainHTTPError() async {
        let payload = Data("{\"error\":{\"message\":\"Vision image request rejected\"}}".utf8)
        let transport = StubHTTPTransport(stubs: [.init(status: 400, data: payload)])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key", baseURLString: "https://example.invalid/v1", model: "gpt-test", transport: transport
        )

        do {
            _ = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
            Issue.record("Expected HTTP error")
        } catch let error as OpenAIResponsesClient.ClientError {
            guard case .http(let status, let message) = error else {
                Issue.record("Expected HTTP error, got \(error)")
                return
            }
            #expect(status == 400)
            #expect(message.localizedCaseInsensitiveContains("vision"))
        } catch {
            Issue.record("Expected ClientError, got \(error)")
        }
    }

    @Test func malformedSuccessPayloadIsInvalidResponse() async {
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: Data("{}".utf8))])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key", baseURLString: "https://example.invalid/v1", model: "gpt-test", transport: transport
        )

        await #expect(throws: OpenAIResponsesClient.ClientError.invalidResponse) {
            try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        }
    }

    @Test func nonImageHTTPErrorPreservesStatusAndSanitizedMessage() async {
        let payload = Data("{\"error\":{\"message\":\"Rate limit for test-placeholder-key\"}}".utf8)
        let transport = StubHTTPTransport(stubs: [.init(status: 429, data: payload)])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key", baseURLString: "https://example.invalid/v1", model: "gpt-test", transport: transport
        )

        do {
            _ = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
            Issue.record("Expected http error")
        } catch let error as OpenAIResponsesClient.ClientError {
            guard case .http(let status, let message) = error else {
                Issue.record("Expected http error, got \(error)")
                return
            }
            #expect(status == 429)
            #expect(message.contains("Rate limit"))
            #expect(!message.contains("test-placeholder-key"))
            #expect(!(error.errorDescription ?? "").contains("test-placeholder-key"))
        } catch {
            Issue.record("Expected ClientError, got \(error)")
        }
    }

    @Test func transportFailureDoesNotExposeGeminiRequestSecrets() async {
        let client = OpenAIResponsesClient(
            apiKey: "transport-secret",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta",
            model: "gemini-test",
            transport: ThrowingHTTPTransport()
        )

        do {
            _ = try await client.respond(instructions: "instructions-secret", prompt: "body-secret", screenshotPNGData: nil)
            Issue.record("Expected a sanitized client error")
        } catch let error as OpenAIResponsesClient.ClientError {
            #expect(error == .invalidResponse)
            let description = error.errorDescription ?? ""
            #expect(!description.contains("transport-secret"))
            #expect(!description.localizedCaseInsensitiveContains("authorization"))
            #expect(!description.contains("body-secret"))
        } catch {
            Issue.record("Expected ClientError, got \(error.localizedDescription)")
        }
    }

    @Test func transportClientErrorDoesNotExposeSecrets() async {
        let client = OpenAIResponsesClient(
            apiKey: "transport-secret",
            baseURLString: "https://example.invalid/v1",
            model: "gpt-test",
            transport: ClientErrorThrowingHTTPTransport()
        )

        do {
            _ = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
            Issue.record("Expected a sanitized client error")
        } catch let error as OpenAIResponsesClient.ClientError {
            #expect(error == .invalidResponse)
            let description = error.errorDescription ?? ""
            #expect(!description.contains("transport-secret"))
            #expect(!description.localizedCaseInsensitiveContains("authorization"))
        } catch {
            Issue.record("Expected ClientError, got \(error.localizedDescription)")
        }
    }

    @Test func openAIEndpointNormalizationPreservesEncodedPathSegments() async throws {
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: chatResponse("hello"))])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://example.invalid/proxy%2Ftenant/v1/chat/completions",
            model: "gpt-test",
            transport: transport
        )

        _ = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        let request = try #require(await transport.firstRequest())

        #expect(request.url?.absoluteString.localizedCaseInsensitiveContains("/proxy%2Ftenant/v1/chat/completions") == true)
    }

    @Test func isGeminiLiveModelMatchesLiveAndNativeAudioIdentifiers() {
        let expectedLive = [
            "gemini-4-live",
            "models/gemini-3.8-live",
            "gemini-3.1-flash-live-preview",
            "gemini-2.5-flash-native-audio-preview-09-2025",
            "gemini-4-live-translate",
            "gemini-3.5-transcribe-live",
        ]
        for model in expectedLive {
            #expect(OpenAIResponsesClient.isGeminiLiveModel(model))
        }

        let expectedNonLive = [
            "gemini-2.5-flash",
            "gemini-3-flash-preview",
            "gpt-4o",
            "live-model",
            "",
        ]
        for model in expectedNonLive {
            #expect(!OpenAIResponsesClient.isGeminiLiveModel(model))
        }
    }

    @Test func modelDiscoveryIncludesGeminiGenerateAndBidiGenerateModels() async throws {
        let payload = Data("""
        {"models":[
          {"name":"models/gemini-4-live","supportedGenerationMethods":["bidiGenerateContent"]},
          {"name":"models/gemini-2.5-flash-native-audio-preview-09-2025","supportedGenerationMethods":["bidiGenerateContent"]},
          {"name":"models/gemini-2.5-flash","supportedGenerationMethods":["generateContent"]},
          {"name":"models/embed-only","supportedGenerationMethods":["embedContent"]}
        ]}
        """.utf8)
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: payload)])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta",
            model: "gemini-4-live",
            transport: transport
        )

        let models = try await client.fetchAvailableModels()
        let request = try #require(await transport.firstRequest())

        #expect(request.url?.path == "/v1beta/models")
        #expect(models == [
            "gemini-2.5-flash",
            "gemini-2.5-flash-native-audio-preview-09-2025",
            "gemini-4-live",
        ])
    }

    @Test func geminiLiveRespondAndTestConnectionStreamTextAndImageOverBidiWebSocket() async throws {
        let image = Data([0x89, 0x50, 0x4E, 0x47])
        let imageConnection = StubRealtimeWebSocketConnection()
        let connector = StubRealtimeWebSocketConnector(connections: [imageConnection])
        let transport = StubHTTPTransport(stubs: [])
        let client = OpenAIResponsesClient(
            apiKey: "live-test-key",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta",
            model: "gemini-4-live",
            transport: transport,
            webSocketConnector: connector
        )

        async let responseTask = client.respond(
            instructions: "Be concise.",
            prompt: "Describe screen",
            screenshotPNGData: image
        )

        #expect(await imageConnection.waitUntilSentMessageCount(1))
        let sentBeforeAck = await imageConnection.sentMessagesSnapshot()
        #expect(sentBeforeAck.count == 1)

        await imageConnection.enqueue(.text(#"{"setupComplete":{}}"#))
        #expect(await imageConnection.waitUntilSentMessageCount(2))

        await imageConnection.enqueue(.text(#"{"serverContent":{"modelTurn":{"parts":[{"text":"Hello "}]}}}"#))
        await imageConnection.enqueue(.text(#"{"serverContent":{"modelTurn":{"parts":[{"text":"world"}]},"turnComplete":true}}"#))

        let response = try await responseTask
        let connectRequest = try #require(await connector.firstRequest())
        let connectURL = try #require(connectRequest.url)
        let connectComponents = try #require(URLComponents(url: connectURL, resolvingAgainstBaseURL: false))
        let sentMessages = await imageConnection.sentMessagesSnapshot()
        let setupObject = try jsonObject(from: sentMessages[0])
        let setup = try #require(setupObject["setup"] as? [String: Any])
        let generationConfig = try #require(setup["generationConfig"] as? [String: Any])
        let systemInstruction = try #require(setup["systemInstruction"] as? [String: Any])
        let systemParts = try #require(systemInstruction["parts"] as? [[String: Any]])

        let clientObject = try jsonObject(from: sentMessages[1])
        let clientContent = try #require(clientObject["clientContent"] as? [String: Any])
        let turns = try #require(clientContent["turns"] as? [[String: Any]])
        let turnParts = try #require(turns.first?["parts"] as? [[String: Any]])
        let imagePart = try #require(turnParts.first { $0["inlineData"] != nil })
        let inlineData = try #require(imagePart["inlineData"] as? [String: Any])

        #expect(await transport.requestCount() == 0)
        #expect(connectURL.scheme == "wss")
        #expect(connectURL.host == "generativelanguage.googleapis.com")
        #expect(connectURL.path == "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
        #expect((connectComponents.queryItems ?? []).filter { $0.name == "key" }.map(\.value) == ["live-test-key"])
        #expect(setup["model"] as? String == "models/gemini-4-live")
        #expect(generationConfig["responseModalities"] as? [String] == ["TEXT"])
        #expect(systemParts.first?["text"] as? String == "Be concise.")
        #expect(clientContent["turnComplete"] as? Bool == true)
        #expect(turnParts.contains { $0["text"] as? String == "Describe screen" })
        #expect(inlineData["mimeType"] as? String == "image/png")
        #expect(inlineData["data"] as? String == image.base64EncodedString())
        #expect(response == .init(text: "Hello world", imageWasSent: true))
        #expect(await imageConnection.closeCount() == 1)

        let textOnlyConnection = StubRealtimeWebSocketConnection(queuedReceives: [
            .success(.text(#"{"setupComplete":{}}"#)),
            .success(.text(#"{"serverContent":{"modelTurn":{"parts":[{"text":"OK"}]},"turnComplete":true}}"#)),
        ])
        let noImageRespondConnection = StubRealtimeWebSocketConnection(queuedReceives: [
            .success(.text(#"{"setupComplete":{}}"#)),
            .success(.text(#"{"serverContent":{"modelTurn":{"parts":[{"text":"Plain reply"}]},"turnComplete":true}}"#)),
        ])
        let textOnlyConnector = StubRealtimeWebSocketConnector(connections: [
            textOnlyConnection,
            noImageRespondConnection,
        ])
        let customRelayClient = OpenAIResponsesClient(
            apiKey: "live-test-key",
            baseURLString: "wss://relay.example.com/custom/BidiGenerateContent",
            model: "gemini-4-live",
            transport: transport,
            webSocketConnector: textOnlyConnector
        )

        let connectionCheckText = try await customRelayClient.testConnection()
        let customRequest = try #require(await textOnlyConnector.firstRequest())
        let customURL = try #require(customRequest.url)
        let customComponents = try #require(URLComponents(url: customURL, resolvingAgainstBaseURL: false))
        let customClientMessages = await textOnlyConnection.sentMessagesSnapshot()
        let customClientObject = try jsonObject(from: customClientMessages[1])
        let customClientContent = try #require(customClientObject["clientContent"] as? [String: Any])
        let customTurns = try #require(customClientContent["turns"] as? [[String: Any]])
        let customParts = try #require(customTurns.first?["parts"] as? [[String: Any]])

        #expect(customURL.scheme == "wss")
        #expect(customURL.host == "relay.example.com")
        #expect(customURL.path == "/custom/BidiGenerateContent")
        #expect((customComponents.queryItems ?? []).filter { $0.name == "key" }.map(\.value) == ["live-test-key"])
        #expect(connectionCheckText == "OK")
        #expect(customParts.count == 1)
        #expect(customParts.first?["text"] as? String == "Reply with: OK")
        #expect(await textOnlyConnection.closeCount() == 1)

        let textOnlyResponse = try await customRelayClient.respond(
            instructions: "System",
            prompt: "Text only",
            screenshotPNGData: nil
        )
        let noImageClientMessages = await noImageRespondConnection.sentMessagesSnapshot()
        let noImageClientObject = try jsonObject(from: noImageClientMessages[1])
        let noImageClientContent = try #require(noImageClientObject["clientContent"] as? [String: Any])
        let noImageTurns = try #require(noImageClientContent["turns"] as? [[String: Any]])
        let noImageParts = try #require(noImageTurns.first?["parts"] as? [[String: Any]])

        #expect(noImageParts.count == 1)
        #expect(noImageParts.first?["inlineData"] == nil)
        #expect(textOnlyResponse == .init(text: "Plain reply", imageWasSent: false))
        #expect(await noImageRespondConnection.closeCount() == 1)
    }

    @Test func geminiNativeAudioModelRequestsAudioModalityAndDecodesOutputTranscription() async throws {
        let connection = StubRealtimeWebSocketConnection(queuedReceives: [
            .success(.text(#"{"setupComplete":true}"#)),
            .success(.text(#"{"serverContent":{"outputTranscription":{"text":"Transcribed "}}}"#)),
            .success(.text(#"{"serverContent":{"outputTranscription":{"text":"reply"},"turnComplete":true}}"#)),
        ])
        let connector = StubRealtimeWebSocketConnector(connections: [connection])
        let client = OpenAIResponsesClient(
            apiKey: "live-test-key",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta",
            model: "gemini-2.5-flash-native-audio-preview-09-2025",
            transport: StubHTTPTransport(stubs: []),
            webSocketConnector: connector
        )

        let response = try await client.respond(instructions: "Speak clearly.", prompt: "Say hi", screenshotPNGData: nil)
        let sentMessages = await connection.sentMessagesSnapshot()
        let setupObject = try jsonObject(from: sentMessages[0])
        let setup = try #require(setupObject["setup"] as? [String: Any])
        let generationConfig = try #require(setup["generationConfig"] as? [String: Any])
        let transcriptionConfig = try #require(setup["outputAudioTranscription"] as? [String: Any])

        #expect(setup["model"] as? String == "models/gemini-2.5-flash-native-audio-preview-09-2025")
        #expect(generationConfig["responseModalities"] as? [String] == ["AUDIO"])
        #expect(transcriptionConfig.isEmpty)
        #expect(response == .init(text: "Transcribed reply", imageWasSent: false))
        #expect(await connection.closeCount() == 1)
    }

    @Test func geminiLiveCorrectSendsAudioWAVInlineDataAndDecodesJSONOutput() async throws {
        let audioWAV = Data([0x52, 0x49, 0x46, 0x46])
        let connection = StubRealtimeWebSocketConnection(queuedReceives: [
            .success(.text(#"{"setupComplete":{}}"#)),
            .success(.text(#"{"serverContent":{"modelTurn":{"parts":[{"text":"{\"correctedOriginal\":\"Hello there\",\"correctedTranslation\":\"你好\"}"}]},"turnComplete":true}}"#)),
        ])
        let connector = StubRealtimeWebSocketConnector(connections: [connection])
        let client = OpenAIResponsesClient(
            apiKey: "live-test-key",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta",
            model: "gemini-4-live",
            transport: StubHTTPTransport(stubs: []),
            webSocketConnector: connector
        )

        let output = try await client.correct(
            prompt: CorrectionPrompt(instructions: "Return JSON.", userContent: "Draft line", mode: .audio),
            audioWAVData: audioWAV
        )
        let sentMessages = await connection.sentMessagesSnapshot()
        let clientObject = try jsonObject(from: sentMessages[1])
        let clientContent = try #require(clientObject["clientContent"] as? [String: Any])
        let turns = try #require(clientContent["turns"] as? [[String: Any]])
        let parts = try #require(turns.first?["parts"] as? [[String: Any]])
        let audioPart = try #require(parts.first { $0["inlineData"] != nil })
        let inlineData = try #require(audioPart["inlineData"] as? [String: Any])

        #expect(parts.contains { $0["text"] as? String == "Draft line" })
        #expect(inlineData["mimeType"] as? String == "audio/wav")
        #expect(inlineData["data"] as? String == audioWAV.base64EncodedString())
        #expect(output == CorrectionProviderOutput(correctedOriginal: "Hello there", correctedTranslation: "你好"))
        #expect(await connection.closeCount() == 1)
    }

    @Test func geminiLiveErrorsRedactAPIKeyFromServerFramesAndTransportFailures() async {
        let secret = "live-secret-key"

        let errorFrameConnection = StubRealtimeWebSocketConnection(queuedReceives: [
            .success(.text(#"{"error":{"code":403,"message":"Rejected key live-secret-key","status":"PERMISSION_DENIED"}}"#)),
        ])
        let errorFrameClient = OpenAIResponsesClient(
            apiKey: secret,
            baseURLString: "https://generativelanguage.googleapis.com/v1beta",
            model: "gemini-4-live",
            transport: StubHTTPTransport(stubs: []),
            webSocketConnector: StubRealtimeWebSocketConnector(connections: [errorFrameConnection])
        )

        do {
            _ = try await errorFrameClient.respond(instructions: "System", prompt: "Hi", screenshotPNGData: nil)
            Issue.record("Expected HTTP 403 error from server error frame")
        } catch let error as OpenAIResponsesClient.ClientError {
            guard case .http(let status, let message) = error else {
                Issue.record("Expected http error, got \(error)")
                return
            }
            #expect(status == 403)
            #expect(message.contains("[redacted]"))
            #expect(!message.contains(secret))
            #expect(!(error.errorDescription ?? "").contains(secret))
        } catch {
            Issue.record("Expected ClientError, got \(error)")
        }
        #expect(await errorFrameConnection.closeCount() == 1)

        let connectFailingClient = OpenAIResponsesClient(
            apiKey: secret,
            baseURLString: "https://generativelanguage.googleapis.com/v1beta",
            model: "gemini-4-live",
            transport: StubHTTPTransport(stubs: []),
            webSocketConnector: StubRealtimeWebSocketConnector(connections: [])
        )

        do {
            _ = try await connectFailingClient.respond(instructions: "System", prompt: "Hi", screenshotPNGData: nil)
            Issue.record("Expected invalidResponse on WebSocket connect failure")
        } catch let error as OpenAIResponsesClient.ClientError {
            #expect(error == .invalidResponse)
            #expect(!(error.errorDescription ?? "").contains(secret))
        } catch {
            Issue.record("Expected ClientError, got \(error)")
        }

        let receiveFailingConnection = StubRealtimeWebSocketConnection(queuedReceives: [
            .failure(URLLeakingTransportError("wss://generativelanguage.googleapis.com/ws?key=\(secret)")),
        ])
        let receiveFailingClient = OpenAIResponsesClient(
            apiKey: secret,
            baseURLString: "https://generativelanguage.googleapis.com/v1beta",
            model: "gemini-4-live",
            transport: StubHTTPTransport(stubs: []),
            webSocketConnector: StubRealtimeWebSocketConnector(connections: [receiveFailingConnection])
        )

        do {
            _ = try await receiveFailingClient.respond(instructions: "System", prompt: "Hi", screenshotPNGData: nil)
            Issue.record("Expected invalidResponse on WebSocket receive failure")
        } catch let error as OpenAIResponsesClient.ClientError {
            #expect(error == .invalidResponse)
            #expect(!(error.errorDescription ?? "").contains(secret))
        } catch {
            Issue.record("Expected ClientError, got \(error)")
        }
        #expect(await receiveFailingConnection.closeCount() == 1)
    }

    @Test func geminiURLsDoNotEmitEmptyLeadingQuerySeparator() async throws {
        let payload = Data("""
        {"candidates":[{"content":{"parts":[{"text":"gemini text"}]}}]}
        """.utf8)

        let cleanTransport = StubHTTPTransport(stubs: [.init(status: 200, data: payload)])
        let cleanClient = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta",
            model: "gemini-2.5-flash",
            transport: cleanTransport
        )

        _ = try await cleanClient.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        let cleanRequest = try #require(await cleanTransport.firstRequest())
        let cleanURL = try #require(cleanRequest.url)

        #expect(cleanURL.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent?key=test-placeholder-key")
        #expect(cleanURL.query?.hasPrefix("&") == false)
        #expect(cleanURL.absoluteString.contains("?&") == false)

        let existingQueryTransport = StubHTTPTransport(stubs: [.init(status: 200, data: payload)])
        let existingQueryClient = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta?foo=bar&key=old",
            model: "gemini-2.5-flash",
            transport: existingQueryTransport
        )

        _ = try await existingQueryClient.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        let existingQueryRequest = try #require(await existingQueryTransport.firstRequest())
        let existingQueryURL = try #require(existingQueryRequest.url)
        let components = try #require(URLComponents(url: existingQueryURL, resolvingAgainstBaseURL: false))
        let queryItems = components.queryItems ?? []

        #expect(existingQueryURL.query?.hasPrefix("&") == false)
        #expect(existingQueryURL.absoluteString.contains("?&") == false)
        #expect(queryItems.first { $0.name == "foo" }?.value == "bar")
        #expect(queryItems.filter { $0.name == "key" }.map(\.value) == ["test-placeholder-key"])
    }

    @Test func geminiGenerateContentURLStripsLeadingModelsPrefix() async throws {
        let payload = Data("""
        {"candidates":[{"content":{"parts":[{"text":"gemini text"}]}}]}
        """.utf8)
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: payload)])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta",
            model: "models/gemini-2.5-flash",
            transport: transport
        )

        _ = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        let request = try #require(await transport.firstRequest())
        let url = try #require(request.url)

        #expect(url.path == "/v1beta/models/gemini-2.5-flash:generateContent")
        #expect(url.absoluteString.contains("models%2F") == false)
    }

    @Test func http413OrPayloadTooLargeWithScreenshotMapsToImageUnsupported() async {
        let cases: [(status: Int, data: Data)] = [
            (413, Data("{}".utf8)),
            (400, Data("{\"error\":{\"message\":\"Request payload size exceeds limit\"}}".utf8)),
        ]

        for testCase in cases {
            let transport = StubHTTPTransport(stubs: [.init(status: testCase.status, data: testCase.data)])
            let client = OpenAIResponsesClient(
                apiKey: "test-placeholder-key",
                baseURLString: "https://example.invalid/v1",
                model: "gpt-test",
                transport: transport
            )

            do {
                _ = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: Data([1]))
                Issue.record("Expected imageUnsupported for status \(testCase.status)")
            } catch let error as OpenAIResponsesClient.ClientError {
                guard case .imageUnsupported = error else {
                    Issue.record("Expected imageUnsupported for status \(testCase.status), got \(error)")
                    continue
                }
            } catch {
                Issue.record("Expected ClientError, got \(error)")
            }
        }
    }

    @Test func geminiThinkingResponseSkipsThoughtPartsAndHandlesMissingPartsGracefully() async throws {
        let thinkingPayload = Data("""
        {"candidates":[{"content":{"parts":[{"thought":true,"text":"internal chain"},{"text":"Final answer"}]}}]}
        """.utf8)
        let thoughtOnlyPayload = Data("""
        {"candidates":[{"content":{"parts":[{"thought":true,"text":"only thinking"}]}}]}
        """.utf8)
        let missingPartsPayload = Data("""
        {"candidates":[{"content":{},"finishReason":"MAX_TOKENS"}]}
        """.utf8)

        let transport = StubHTTPTransport(stubs: [
            .init(status: 200, data: thinkingPayload),
            .init(status: 200, data: thoughtOnlyPayload),
            .init(status: 200, data: missingPartsPayload),
        ])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://generativelanguage.googleapis.com/v1beta",
            model: "gemini-2.5-flash",
            transport: transport
        )

        let thinkingResponse = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        #expect(thinkingResponse == .init(text: "Final answer", imageWasSent: false))

        await #expect(throws: OpenAIResponsesClient.ClientError.invalidResponse) {
            try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        }

        await #expect(throws: OpenAIResponsesClient.ClientError.invalidResponse) {
            try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        }
    }

    @Test func openAIReasoningModelsEncodeMaxCompletionTokensInsteadOfMaxTokens() async throws {
        let structuredPayload = Data("""
        {"choices":[{"message":{"content":[{"type":"text","text":"Structured reply"}]}}]}
        """.utf8)

        for model in ["gpt-5", "o3"] {
            let transport = StubHTTPTransport(stubs: [.init(status: 200, data: structuredPayload)])
            let client = OpenAIResponsesClient(
                apiKey: "test-placeholder-key",
                baseURLString: "https://example.invalid/v1",
                model: model,
                transport: transport
            )

            let response = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
            let request = try #require(await transport.firstRequest())
            let body = try requestBody(request)

            #expect(request.timeoutInterval == 120)
            #expect(body["max_completion_tokens"] as? Int == 4096)
            #expect(body["max_tokens"] == nil)
            #expect(response == .init(text: "Structured reply", imageWasSent: false))
        }

        let standardTransport = StubHTTPTransport(stubs: [.init(status: 200, data: structuredPayload)])
        let standardClient = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://example.invalid/v1",
            model: "gpt-4o",
            transport: standardTransport
        )

        let standardResponse = try await standardClient.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        let standardRequest = try #require(await standardTransport.firstRequest())
        let standardBody = try requestBody(standardRequest)

        #expect(standardRequest.timeoutInterval == 120)
        #expect(standardBody["max_tokens"] as? Int == 4096)
        #expect(standardBody["max_completion_tokens"] == nil)
        #expect(standardResponse == .init(text: "Structured reply", imageWasSent: false))
    }

    @Test func openAIResponsesEndpointSends4096MaxOutputTokensAnd120SecondTimeout() async throws {
        let payload = Data("""
        {"output":[{"content":[{"type":"output_text","text":"response text"}]}]}
        """.utf8)
        let transport = StubHTTPTransport(stubs: [.init(status: 200, data: payload)])
        let client = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://example.invalid/v1/responses",
            model: "gpt-5",
            transport: transport
        )

        let response = try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
        let request = try #require(await transport.firstRequest())
        let body = try requestBody(request)

        #expect(request.timeoutInterval == 120)
        #expect(body["max_output_tokens"] as? Int == 4096)
        #expect(response == .init(text: "response text", imageWasSent: false))
    }

    @Test func http200ErrorEnvelopeThrowsRedactedHTTPError() async {
        let secretKey = "secret-api-key-value"
        let plainErrorData = Data(#"{"error":{"message":"Upstream search failed"}}"#.utf8)
        let leakyErrorData = Data(#"{"error":{"message":"Upstream search failed for secret-api-key-value"}}"#.utf8)

        for baseURL in [
            "https://example.invalid/v1",
            "https://example.invalid/v1/responses",
            "https://generativelanguage.googleapis.com/v1beta",
        ] {
            let transport = StubHTTPTransport(stubs: [
                .init(status: 200, data: plainErrorData),
                .init(status: 200, data: leakyErrorData),
            ])
            let client = OpenAIResponsesClient(
                apiKey: secretKey,
                baseURLString: baseURL,
                model: "gpt-4o",
                transport: transport
            )

            await #expect(throws: OpenAIResponsesClient.ClientError.http(status: 200, message: "Upstream search failed")) {
                try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
            }
            await #expect(throws: OpenAIResponsesClient.ClientError.http(status: 200, message: "Upstream search failed for [redacted]")) {
                try await client.respond(instructions: "System", prompt: "Question", screenshotPNGData: nil)
            }
        }
    }

    @Test func responsePayloadsDecodeTopLevelOutputTextAndDeltaContentFallbacks() async throws {
        let responsesTopLevel = Data(#"{"output_text":"  top-level fallback  "}"#.utf8)
        let responsesEmptyOutput = Data(#"{"output":[],"output_text":"empty-output fallback"}"#.utf8)
        let responsesTransport = StubHTTPTransport(stubs: [
            .init(status: 200, data: responsesTopLevel),
            .init(status: 200, data: responsesEmptyOutput),
        ])
        let responsesClient = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://example.invalid/v1/responses",
            model: "gpt-5",
            transport: responsesTransport
        )

        #expect(try await responsesClient.respond(instructions: "System", prompt: "Q1", screenshotPNGData: nil) == .init(text: "top-level fallback", imageWasSent: false))
        #expect(try await responsesClient.respond(instructions: "System", prompt: "Q2", screenshotPNGData: nil) == .init(text: "empty-output fallback", imageWasSent: false))

        let chatDelta = Data(#"{"choices":[{"delta":{"content":"  delta reply  "}}]}"#.utf8)
        let chatTransport = StubHTTPTransport(stubs: [.init(status: 200, data: chatDelta)])
        let chatClient = OpenAIResponsesClient(
            apiKey: "test-placeholder-key",
            baseURLString: "https://example.invalid/v1",
            model: "gpt-4o",
            transport: chatTransport
        )

        #expect(try await chatClient.respond(instructions: "System", prompt: "Q3", screenshotPNGData: nil) == .init(text: "delta reply", imageWasSent: false))
    }

    private func chatResponse(_ text: String) -> Data {
        Data("{\"choices\":[{\"message\":{\"content\":\"\(text)\"}}]}".utf8)
    }

    private func requestBody(_ request: URLRequest?) throws -> [String: Any] {
        let request = try #require(request)
        let data = try #require(request.httpBody)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func jsonObject(from message: RealtimeSocketMessage) throws -> [String: Any] {
        guard case .text(let text) = message else {
            Issue.record("Expected text WebSocket frame")
            throw OpenAIResponsesClient.ClientError.invalidResponse
        }
        let data = Data(text.utf8)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private actor StubHTTPTransport: HTTPTransport {
    struct Stub: Sendable {
        let status: Int
        let data: Data
    }

    enum StubError: Error { case exhausted }

    private var stubs: [Stub]
    private var requests: [URLRequest] = []

    init(stubs: [Stub]) {
        self.stubs = stubs
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        guard !stubs.isEmpty else { throw StubError.exhausted }
        let stub = stubs.removeFirst()
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: nil, headerFields: nil) else {
            throw StubError.exhausted
        }
        return (stub.data, response)
    }

    func firstRequest() -> URLRequest? { requests.first }
    func requestCount() -> Int { requests.count }
    func requestsSnapshot() -> [URLRequest] { requests }
}

private actor ThrowingHTTPTransport: HTTPTransport {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        throw URLLeakingTransportError("\(request.url?.absoluteString ?? "") Authorization: \(request.value(forHTTPHeaderField: "Authorization") ?? "") \(body)")
    }
}

private actor ClientErrorThrowingHTTPTransport: HTTPTransport {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw OpenAIResponsesClient.ClientError.http(status: 400, message: "Authorization: Bearer transport-secret")
    }
}

private struct URLLeakingTransportError: Error, LocalizedError {
    let details: String

    init(_ details: String) {
        self.details = details
    }

    var errorDescription: String? { details }
}

private actor StubRealtimeWebSocketConnector: RealtimeWebSocketConnecting {
    private let connections: [StubRealtimeWebSocketConnection]
    private var nextIndex = 0
    private var requests: [URLRequest] = []

    init(connections: [StubRealtimeWebSocketConnection]) {
        self.connections = connections
    }

    func connect(request: URLRequest) async throws -> any RealtimeWebSocketConnection {
        requests.append(request)
        guard nextIndex < connections.count else {
            throw URLLeakingTransportError(request.url?.absoluteString ?? "missing-url")
        }
        let connection = connections[nextIndex]
        nextIndex += 1
        return connection
    }

    func firstRequest() -> URLRequest? { requests.first }
}

private actor StubRealtimeWebSocketConnection: RealtimeWebSocketConnection {
    private var queuedReceives: [Result<RealtimeSocketMessage, Error>]
    private var sentMessages: [RealtimeSocketMessage] = []
    private var receiveWaiter: CheckedContinuation<RealtimeSocketMessage, Error>?
    private var sentCountWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var closed = false
    private var closes = 0

    init(queuedReceives: [Result<RealtimeSocketMessage, Error>] = []) {
        self.queuedReceives = queuedReceives
    }

    func send(_ message: RealtimeSocketMessage) async throws {
        guard !closed else { throw RealtimeTransportError.closed }
        sentMessages.append(message)
        let count = sentMessages.count
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in sentCountWaiters {
            if count >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        sentCountWaiters = remaining
    }

    func receive() async throws -> RealtimeSocketMessage {
        if !queuedReceives.isEmpty {
            return try queuedReceives.removeFirst().get()
        }
        guard !closed else { throw RealtimeTransportError.closed }
        return try await withCheckedThrowingContinuation { receiveWaiter = $0 }
    }

    func enqueue(_ message: RealtimeSocketMessage) {
        guard !closed else { return }
        if let receiveWaiter {
            self.receiveWaiter = nil
            receiveWaiter.resume(returning: message)
        } else {
            queuedReceives.append(.success(message))
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        closes += 1
        if let receiveWaiter {
            self.receiveWaiter = nil
            receiveWaiter.resume(throwing: RealtimeTransportError.closed)
        }
        let waiters = sentCountWaiters
        sentCountWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume()
        }
    }

    func waitUntilSentMessageCount(_ target: Int) async -> Bool {
        if sentMessages.count >= target { return true }
        guard !closed else { return false }
        await withCheckedContinuation { continuation in
            sentCountWaiters.append((target: target, continuation: continuation))
        }
        return sentMessages.count >= target
    }

    func sentMessagesSnapshot() -> [RealtimeSocketMessage] { sentMessages }
    func closeCount() -> Int { closes }
}
