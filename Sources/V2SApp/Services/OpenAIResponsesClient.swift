import Foundation

struct CorrectionProviderOutput: Equatable, Sendable {
    let correctedOriginal: String?
    let correctedTranslation: String
}

struct OpenAIResponsesClient: Sendable {
    enum ClientError: Error, Equatable, LocalizedError {
        case missingAPIKey
        case invalidRequest
        case invalidResponse
        case http(status: Int, message: String)
        case imageUnsupported(message: String)
        case audioUnsupported(message: String)

        var errorDescription: String? {
            switch self {
            case .missingAPIKey:
                return "API key is missing."
            case .invalidRequest:
                return "Could not build the API request."
            case .invalidResponse:
                return "API returned an unreadable response."
            case .http(let status, let message):
                return "HTTP \(status): \(message)"
            case .imageUnsupported(let message):
                return "Image input is not supported by this provider: \(message)"
            case .audioUnsupported(let message):
                return "Audio input is not supported by this provider: \(message)"
            }
        }
    }

    struct Response: Equatable, Sendable {
        let text: String
        let imageWasSent: Bool
    }

    let apiKey: String
    let baseURLString: String
    let model: String
    let transport: any HTTPTransport
    let webSocketConnector: any RealtimeWebSocketConnecting

    init(
        apiKey: String,
        baseURLString: String,
        model: String,
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        webSocketConnector: any RealtimeWebSocketConnecting = URLSessionRealtimeWebSocketConnector()
    ) {
        self.apiKey = apiKey
        self.baseURLString = baseURLString
        self.model = model
        self.transport = transport
        self.webSocketConnector = webSocketConnector
    }

    static func isGeminiLiveModel(_ model: String) -> Bool {
        let normalized = strippedGeminiModelIdentifier(model).lowercased()
        return normalized.hasPrefix("gemini-")
            && (normalized.contains("-live") || normalized.contains("native-audio"))
    }

    func fetchAvailableModels() async throws -> [String] {
        let key = try validatedAPIKey()
        if isGeminiProvider {
            return try await fetchGeminiModels(apiKey: key)
        }
        return try await fetchOpenAIModels(apiKey: key)
    }

    func testConnection() async throws -> String {
        try await respond(
            instructions: "You are a connectivity test assistant. Reply with exactly one short sentence.",
            prompt: "Reply with: OK",
            screenshotPNGData: nil
        ).text
    }

    func validateRequestConfiguration() throws {
        _ = try validatedRequestConfiguration()
    }

    func respond(instructions: String, prompt: String, screenshotPNGData: Data?) async throws -> Response {
        let configuration = try validatedRequestConfiguration()
        switch configuration.endpoint {
        case .gemini(let url):
            return try await respondGemini(
                url: url,
                apiKey: configuration.apiKey,
                instructions: instructions,
                prompt: prompt,
                screenshotPNGData: screenshotPNGData
            )
        case .geminiLive(let url):
            return try await respondGeminiLive(
                url: url,
                apiKey: configuration.apiKey,
                model: configuration.model,
                instructions: instructions,
                prompt: prompt,
                screenshotPNGData: screenshotPNGData
            )
        case .openAI(let endpoint):
            return try await respondOpenAI(
                endpoint: endpoint,
                apiKey: configuration.apiKey,
                model: configuration.model,
                instructions: instructions,
                prompt: prompt,
                screenshotPNGData: screenshotPNGData
            )
        }
    }

    func correct(prompt: CorrectionPrompt, audioWAVData: Data?) async throws -> CorrectionProviderOutput {
        let requestAudioWAVData: Data?
        switch prompt.mode {
        case .audio:
            guard let audioWAVData, !audioWAVData.isEmpty else { throw ClientError.invalidRequest }
            requestAudioWAVData = audioWAVData
        case .textOnly:
            requestAudioWAVData = nil
        }

        let configuration = try validatedRequestConfiguration()
        let response: Response
        switch configuration.endpoint {
        case .gemini(let url):
            response = try await respondGemini(
                url: url,
                apiKey: configuration.apiKey,
                instructions: prompt.instructions,
                prompt: prompt.userContent,
                screenshotPNGData: nil,
                audioWAVData: requestAudioWAVData
            )
        case .geminiLive(let url):
            response = try await respondGeminiLive(
                url: url,
                apiKey: configuration.apiKey,
                model: configuration.model,
                instructions: prompt.instructions,
                prompt: prompt.userContent,
                screenshotPNGData: nil,
                audioWAVData: requestAudioWAVData
            )
        case .openAI(let endpoint):
            response = try await respondOpenAI(
                endpoint: endpoint,
                apiKey: configuration.apiKey,
                model: configuration.model,
                instructions: prompt.instructions,
                prompt: prompt.userContent,
                screenshotPNGData: nil,
                audioWAVData: requestAudioWAVData
            )
        }
        return try Self.decodeCorrectionOutput(response.text, mode: prompt.mode)
    }

    private var isGeminiProvider: Bool {
        guard let host = Self.baseComponents(from: baseURLString)?.host else { return false }
        return host.caseInsensitiveCompare("generativelanguage.googleapis.com") == .orderedSame
    }

    private var isDirectBidiWebSocketBaseURL: Bool {
        guard let components = Self.webSocketBaseComponents(from: baseURLString),
              let scheme = components.scheme?.lowercased() else {
            return false
        }
        if ["ws", "wss"].contains(scheme) {
            return true
        }
        return components.percentEncodedPath.hasSuffix("BidiGenerateContent")
    }

    private func validatedAPIKey() throws -> String {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw ClientError.missingAPIKey }
        guard !key.contains(where: \.isNewline) else { throw ClientError.invalidRequest }
        return key
    }

    private func validatedModel() throws -> String {
        let resolvedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedModel.isEmpty, !resolvedModel.contains(where: { $0.isNewline }) else {
            throw ClientError.invalidRequest
        }
        return resolvedModel
    }

    private func respondOpenAI(
        endpoint: OpenAIEndpoint,
        apiKey: String,
        model: String,
        instructions: String,
        prompt: String,
        screenshotPNGData: Data?,
        audioWAVData: Data? = nil
    ) async throws -> Response {
        let request: URLRequest
        switch endpoint {
        case .chat(let url):
            request = try openAIChatRequest(
                url: url,
                apiKey: apiKey,
                model: model,
                instructions: instructions,
                prompt: prompt,
                screenshotPNGData: screenshotPNGData,
                audioWAVData: audioWAVData
            )
        case .responses(let url):
            request = try openAIResponsesRequest(
                url: url,
                apiKey: apiKey,
                model: model,
                instructions: instructions,
                prompt: prompt,
                screenshotPNGData: screenshotPNGData,
                audioWAVData: audioWAVData
            )
        }

        let sentMedia: SentMediaKind = audioWAVData == nil ? (screenshotPNGData == nil ? .none : .image) : .audio
        let mediaValues = Self.encodedMediaValues([screenshotPNGData, audioWAVData])
        let data = try await successfulData(
            for: request,
            apiKey: apiKey,
            sentMedia: sentMedia,
            sensitiveMediaValues: mediaValues
        )
        let text = try decodeTextResponse(
            data: data,
            apiKey: apiKey,
            sentMedia: sentMedia,
            sensitiveMediaValues: mediaValues
        ) {
            switch endpoint {
            case .chat:
                try Self.decode(ChatCompletionPayload.self, from: data).outputText
            case .responses:
                try Self.decode(ResponsesPayload.self, from: data).outputText
            }
        }
        return Response(text: text, imageWasSent: screenshotPNGData != nil)
    }

    private func respondGemini(
        url: URL,
        apiKey: String,
        instructions: String,
        prompt: String,
        screenshotPNGData: Data?,
        audioWAVData: Data? = nil
    ) async throws -> Response {
        let parts = [GeminiPart(text: prompt)]
            + (screenshotPNGData.map { [GeminiPart(inlineData: .init(mimeType: "image/png", data: $0.base64EncodedString()))] } ?? [])
            + (audioWAVData.map { [GeminiPart(inlineData: .init(mimeType: "audio/wav", data: $0.base64EncodedString()))] } ?? [])
        let body = GeminiGenerateContentRequest(
            systemInstruction: .init(parts: [.init(text: instructions)]),
            contents: [.init(role: "user", parts: parts)],
            generationConfig: .init(maxOutputTokens: 4096)
        )
        let request = try jsonRequest(url: url, method: "POST", body: body)
        let sentMedia: SentMediaKind = audioWAVData == nil ? (screenshotPNGData == nil ? .none : .image) : .audio
        let mediaValues = Self.encodedMediaValues([screenshotPNGData, audioWAVData])
        let data = try await successfulData(
            for: request,
            apiKey: apiKey,
            sentMedia: sentMedia,
            sensitiveMediaValues: mediaValues
        )
        let text = try decodeTextResponse(
            data: data,
            apiKey: apiKey,
            sentMedia: sentMedia,
            sensitiveMediaValues: mediaValues
        ) {
            try Self.decode(GeminiGenerateContentPayload.self, from: data).outputText
        }
        return Response(text: text, imageWasSent: screenshotPNGData != nil)
    }

    private func respondGeminiLive(
        url: URL,
        apiKey: String,
        model: String,
        instructions: String,
        prompt: String,
        screenshotPNGData: Data?,
        audioWAVData: Data? = nil
    ) async throws -> Response {
        let sentMedia: SentMediaKind = audioWAVData == nil ? (screenshotPNGData == nil ? .none : .image) : .audio
        let mediaValues = Self.encodedMediaValues([screenshotPNGData, audioWAVData])

        let setupText = try Self.geminiLiveSetupMessage(model: model, instructions: instructions)
        let clientContentText = try Self.geminiLiveClientContentMessage(
            prompt: prompt,
            screenshotPNGData: screenshotPNGData,
            audioWAVData: audioWAVData
        )

        var connectRequest = URLRequest(url: url)
        connectRequest.timeoutInterval = 30
        let connection: any RealtimeWebSocketConnection
        do {
            connection = try await webSocketConnector.connect(request: connectRequest)
        } catch {
            throw ClientError.invalidResponse
        }

        var hasSentClientContent = false
        var modelTurnText = ""
        var transcriptionText = ""
        do {
            try await sendGeminiLiveMessage(setupText, over: connection)

            while true {
                guard let serverMessage = try await receiveGeminiLiveMessage(from: connection) else {
                    continue
                }
                if let serverError = serverMessage.error {
                    throw Self.geminiLiveError(
                        from: serverError,
                        apiKey: apiKey,
                        sentMedia: sentMedia,
                        sensitiveMediaValues: mediaValues
                    )
                }
                if serverMessage.goAway != nil {
                    throw ClientError.invalidResponse
                }
                if serverMessage.setupComplete != nil {
                    break
                }
            }

            hasSentClientContent = true
            try await sendGeminiLiveMessage(clientContentText, over: connection)

            while true {
                guard let serverMessage = try await receiveGeminiLiveMessage(from: connection) else {
                    continue
                }
                if let serverError = serverMessage.error {
                    throw Self.geminiLiveError(
                        from: serverError,
                        apiKey: apiKey,
                        sentMedia: sentMedia,
                        sensitiveMediaValues: mediaValues
                    )
                }
                if let serverContent = serverMessage.serverContent {
                    if let parts = serverContent.modelTurn?.parts {
                        let chunk = parts.compactMap(\.text).filter { !$0.isEmpty }.joined(separator: "\n")
                        if !chunk.isEmpty {
                            modelTurnText += chunk
                        }
                    }
                    if let transcriptChunk = serverContent.outputTranscription?.text, !transcriptChunk.isEmpty {
                        transcriptionText += transcriptChunk
                    }
                    if serverContent.turnComplete == true {
                        break
                    }
                }
                if serverMessage.goAway != nil {
                    throw ClientError.invalidResponse
                }
            }

            await connection.close()

            let trimmedModelTurn = modelTurnText.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedTranscription = transcriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = trimmedModelTurn.isEmpty ? trimmedTranscription : trimmedModelTurn
            guard !text.isEmpty else {
                throw ClientError.invalidResponse
            }
            return Response(text: text, imageWasSent: screenshotPNGData != nil)
        } catch {
            await connection.close()
            if let clientError = error as? ClientError {
                throw clientError
            }
            if screenshotPNGData != nil,
               hasSentClientContent,
               modelTurnText.isEmpty,
               transcriptionText.isEmpty {
                let sanitized = Self.sanitize(
                    error.localizedDescription,
                    apiKey: apiKey,
                    sensitiveMediaValues: mediaValues
                )
                if !sanitized.isEmpty, Self.isImageUnsupportedError(sanitized) {
                    throw ClientError.imageUnsupported(message: sanitized)
                }
            }
            throw ClientError.invalidResponse
        }
    }

    private func sendGeminiLiveMessage(
        _ text: String,
        over connection: any RealtimeWebSocketConnection
    ) async throws {
        try await connection.send(.text(text))
    }

    private func receiveGeminiLiveMessage(
        from connection: any RealtimeWebSocketConnection
    ) async throws -> GeminiLiveServerMessage? {
        let message = try await connection.receive()
        let data: Data
        switch message {
        case .text(let text):
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return nil
            }
            data = Data(text.utf8)
        case .binary(let rawData):
            if rawData.isEmpty {
                return nil
            }
            data = rawData
        }
        return try Self.decode(GeminiLiveServerMessage.self, from: data)
    }

    private func fetchOpenAIModels(apiKey: String) async throws -> [String] {
        let url = try openAIModelsURL()
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let data = try await successfulData(for: request, apiKey: apiKey)
        let payload = try Self.decode(OpenAIModelsPayload.self, from: data)
        return Array(Set(payload.data.map(\.id))).sorted()
    }

    private func fetchGeminiModels(apiKey: String) async throws -> [String] {
        let url = try geminiModelsURL(apiKey: apiKey)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let data = try await successfulData(for: request, apiKey: apiKey)
        let payload = try Self.decode(GeminiModelsPayload.self, from: data)
        return Array(Set(payload.models.compactMap { item in
            let supportsGeneration = item.supportedGenerationMethods.contains("generateContent")
                || item.supportedGenerationMethods.contains("bidiGenerateContent")
            guard supportsGeneration else { return nil }
            return Self.strippedGeminiModelIdentifier(item.name)
        })).sorted()
    }

    private func openAIChatRequest(
        url: URL,
        apiKey: String,
        model: String,
        instructions: String,
        prompt: String,
        screenshotPNGData: Data?,
        audioWAVData: Data? = nil
    ) throws -> URLRequest {
        let content: ChatContent
        if screenshotPNGData != nil || audioWAVData != nil {
            var parts = [ChatContentPart(type: "text", text: prompt)]
            if let screenshotPNGData {
                parts.append(.init(type: "image_url", imageURL: .init(url: "data:image/png;base64,\(screenshotPNGData.base64EncodedString())", detail: "low")))
            }
            if let audioWAVData {
                parts.append(.init(type: "input_audio", inputAudio: .init(data: audioWAVData.base64EncodedString(), format: "wav")))
            }
            content = .parts(parts)
        } else {
            content = .text(prompt)
        }
        let body = ChatCompletionRequest(
            model: model,
            messages: [.init(role: "system", content: .text(instructions)), .init(role: "user", content: content)],
            maxTokens: 4096
        )
        return try jsonRequest(url: url, method: "POST", authorization: apiKey, body: body)
    }

    private func openAIResponsesRequest(
        url: URL,
        apiKey: String,
        model: String,
        instructions: String,
        prompt: String,
        screenshotPNGData: Data?,
        audioWAVData: Data? = nil
    ) throws -> URLRequest {
        var content = [ResponsesInputPart(type: "input_text", text: prompt)]
        if let screenshotPNGData {
            content.append(.init(type: "input_image", imageURL: "data:image/png;base64,\(screenshotPNGData.base64EncodedString())"))
        }
        if let audioWAVData {
            content.append(.init(type: "input_audio", inputAudio: .init(data: audioWAVData.base64EncodedString(), format: "wav")))
        }
        let body = ResponsesRequest(
            model: model,
            instructions: instructions,
            input: [.init(role: "user", content: content)],
            maxOutputTokens: 4096
        )
        return try jsonRequest(url: url, method: "POST", authorization: apiKey, body: body)
    }

    private func jsonRequest<Body: Encodable>(
        url: URL, method: String, authorization: String? = nil, body: Body
    ) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let authorization {
            request.setValue("Bearer \(authorization)", forHTTPHeaderField: "Authorization")
        }
        do {
            request.httpBody = try JSONEncoder().encode(body)
        } catch {
            throw ClientError.invalidRequest
        }
        return request
    }

    private func successfulData(
        for request: URLRequest,
        apiKey: String,
        sentMedia: SentMediaKind = .none,
        sensitiveMediaValues: [String] = []
    ) async throws -> Data {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch {
            throw ClientError.invalidResponse
        }
        guard (200..<300).contains(response.statusCode) else {
            let message = Self.sanitizedErrorMessage(
                from: data,
                apiKey: apiKey,
                sensitiveMediaValues: sensitiveMediaValues
            ) ?? "HTTP \(response.statusCode)"
            throw Self.capabilityOrHTTPError(status: response.statusCode, message: message, sentMedia: sentMedia)
        }
        return data
    }

    private func decodeTextResponse(
        data: Data,
        apiKey: String,
        sentMedia: SentMediaKind,
        sensitiveMediaValues: [String],
        decode: () throws -> String
    ) throws -> String {
        if let text = try? decode(), !text.isEmpty {
            return text
        }
        // Some OpenAI-compatible proxies return HTTP 200 with a JSON error envelope instead of choices/output.
        if let errorMessage = Self.sanitizedErrorMessage(
            from: data,
            apiKey: apiKey,
            sensitiveMediaValues: sensitiveMediaValues
        ) {
            throw Self.capabilityOrHTTPError(status: 200, message: errorMessage, sentMedia: sentMedia)
        }
        throw ClientError.invalidResponse
    }

    private enum RequestEndpoint {
        case openAI(OpenAIEndpoint)
        case gemini(URL)
        case geminiLive(URL)
    }

    private enum SentMediaKind {
        case none
        case image
        case audio
    }

    private enum OpenAIEndpoint {
        case chat(URL)
        case responses(URL)
    }

    private enum GeminiBasePath {
        case root([String])
        case models([String])
        case generateContent([String])
    }

    private func validatedRequestConfiguration() throws -> (apiKey: String, model: String, endpoint: RequestEndpoint) {
        let key = try validatedAPIKey()
        let resolvedModel = try validatedModel()
        if isDirectBidiWebSocketBaseURL || (isGeminiProvider && Self.isGeminiLiveModel(resolvedModel)) {
            return (
                apiKey: key,
                model: resolvedModel,
                endpoint: .geminiLive(try geminiBidiGenerateContentURL(apiKey: key))
            )
        }
        if isGeminiProvider {
            return (
                apiKey: key,
                model: resolvedModel,
                endpoint: .gemini(try geminiGenerateContentURL(model: resolvedModel, apiKey: key))
            )
        }
        return (apiKey: key, model: resolvedModel, endpoint: .openAI(try openAIEndpoint()))
    }

    private func openAIEndpoint() throws -> OpenAIEndpoint {
        var components = try Self.requiredBaseComponents(from: baseURLString)
        let parts = components.percentEncodedPath.split(separator: "/").map(String.init)
        if parts.last == "responses" {
            return .responses(try Self.requiredURL(components))
        }
        if parts.suffix(2) == ["chat", "completions"] {
            return .chat(try Self.requiredURL(components))
        }
        components.percentEncodedPath = Self.appending(percentEncodedPath: components.percentEncodedPath, components: ["chat", "completions"])
        return .chat(try Self.requiredURL(components))
    }

    private func openAIModelsURL() throws -> URL {
        var components = try Self.requiredBaseComponents(from: baseURLString)
        var parts = components.percentEncodedPath.split(separator: "/").map(String.init)
        if parts.suffix(2) == ["chat", "completions"] {
            parts.removeLast(2)
        } else if parts.last == "responses" {
            parts.removeLast()
        }
        if parts.last != "models" {
            parts.append("models")
        }
        components.percentEncodedPath = "/" + parts.joined(separator: "/")
        return try Self.requiredURL(components)
    }

    private func geminiModelsURL(apiKey: String) throws -> URL {
        var components = try Self.requiredBaseComponents(from: baseURLString)
        switch Self.geminiBasePath(for: components.percentEncodedPath) {
        case .root(let segments):
            components.percentEncodedPath = Self.path(from: segments + ["models"])
        case .models(let segments):
            components.percentEncodedPath = Self.path(from: segments)
        case .generateContent(var segments):
            segments.removeLast()
            if segments.last != "models" { segments.append("models") }
            components.percentEncodedPath = Self.path(from: segments)
        }
        Self.replaceAPIKey(in: &components, with: apiKey)
        return try Self.requiredURL(components)
    }

    private func geminiGenerateContentURL(model: String, apiKey: String) throws -> URL {
        var components = try Self.requiredBaseComponents(from: baseURLString)
        if case .generateContent(let segments) = Self.geminiBasePath(for: components.percentEncodedPath) {
            components.percentEncodedPath = Self.path(from: segments)
            Self.replaceAPIKey(in: &components, with: apiKey)
            return try Self.requiredURL(components)
        }
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))
        let normalizedModel = Self.strippedGeminiModelIdentifier(model)
        guard !normalizedModel.isEmpty,
              let encodedModel = normalizedModel.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw ClientError.invalidRequest
        }
        let segments: [String]
        switch Self.geminiBasePath(for: components.percentEncodedPath) {
        case .root(let prefix):
            segments = prefix + ["models", "\(encodedModel):generateContent"]
        case .models(let prefix):
            segments = prefix + ["\(encodedModel):generateContent"]
        case .generateContent:
            throw ClientError.invalidRequest
        }
        components.percentEncodedPath = Self.path(from: segments)
        Self.replaceAPIKey(in: &components, with: apiKey)
        return try Self.requiredURL(components)
    }

    private func geminiBidiGenerateContentURL(apiKey: String) throws -> URL {
        guard var components = Self.webSocketBaseComponents(from: baseURLString) else {
            throw ClientError.invalidRequest
        }
        switch components.scheme?.lowercased() {
        case "https":
            components.scheme = "wss"
        case "http":
            components.scheme = "ws"
        case "ws", "wss":
            break
        default:
            throw ClientError.invalidRequest
        }
        if !components.percentEncodedPath.hasSuffix("BidiGenerateContent") {
            let segments = components.percentEncodedPath.split(separator: "/").map(String.init)
            let version = segments.contains("v1alpha") ? "v1alpha" : "v1beta"
            components.percentEncodedPath = "/ws/google.ai.generativelanguage.\(version).GenerativeService.BidiGenerateContent"
        }
        Self.replaceAPIKey(in: &components, with: apiKey)
        return try Self.requiredURL(components)
    }

    private static func replaceAPIKey(in components: inout URLComponents, with apiKey: String) {
        let retainedPairs = (components.percentEncodedQuery ?? "").split(separator: "&", omittingEmptySubsequences: false).filter { pair in
            guard pair.isEmpty == false else { return false }
            let name = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first ?? pair
            return name.caseInsensitiveCompare("key") != .orderedSame
        }
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+#?"))
        guard let encodedKey = apiKey.addingPercentEncoding(withAllowedCharacters: allowed) else { return }
        components.percentEncodedQuery = (retainedPairs.map(String.init) + ["key=\(encodedKey)"]).joined(separator: "&")
    }

    private static func baseComponents(from baseURLString: String) -> URLComponents? {
        normalizedURLComponents(from: baseURLString, allowedSchemes: ["http", "https"])
    }

    private static func webSocketBaseComponents(from baseURLString: String) -> URLComponents? {
        normalizedURLComponents(from: baseURLString, allowedSchemes: ["http", "https", "ws", "wss"])
    }

    private static func normalizedURLComponents(
        from baseURLString: String,
        allowedSchemes: Set<String>
    ) -> URLComponents? {
        let source = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty, var components = URLComponents(string: source),
              let scheme = components.scheme?.lowercased(), allowedSchemes.contains(scheme),
              components.host?.isEmpty == false else {
            return nil
        }
        var normalizedPath = components.percentEncodedPath
        while normalizedPath.last == "/" { normalizedPath.removeLast() }
        components.percentEncodedPath = normalizedPath
        components.fragment = nil
        return components
    }

    private static func strippedGeminiModelIdentifier(_ model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("models/") {
            return String(trimmed.dropFirst("models/".count))
        }
        return trimmed
    }

    private static func normalizedGeminiModelName(_ model: String) -> String {
        "models/\(strippedGeminiModelIdentifier(model))"
    }

    private static func requiredBaseComponents(from baseURLString: String) throws -> URLComponents {
        guard let components = baseComponents(from: baseURLString) else { throw ClientError.invalidRequest }
        return components
    }

    private static func requiredURL(_ components: URLComponents) throws -> URL {
        guard let url = components.url else { throw ClientError.invalidRequest }
        return url
    }

    private static func appending(percentEncodedPath: String, components: [String]) -> String {
        let existing = percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "/" + ([existing] + components).filter { !$0.isEmpty }.joined(separator: "/")
    }

    private static func geminiBasePath(for percentEncodedPath: String) -> GeminiBasePath {
        let segments = percentEncodedPath.split(separator: "/").map(String.init)
        if segments.last?.hasSuffix(":generateContent") == true { return .generateContent(segments) }
        if segments.last == "models" { return .models(segments) }
        return .root(segments)
    }

    private static func path(from segments: [String]) -> String {
        "/" + segments.joined(separator: "/")
    }

    private static func decode<Payload: Decodable>(_ type: Payload.Type, from data: Data) throws -> Payload {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw ClientError.invalidResponse
        }
    }

    private static func decodeCorrectionOutput(_ text: String, mode: CorrectionInputMode) throws -> CorrectionProviderOutput {
        let output = try decode(CorrectionOutputPayload.self, from: Data(text.utf8))
        let translation = output.correctedTranslation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !translation.isEmpty else { throw ClientError.invalidResponse }

        switch mode {
        case .audio:
            guard let correctedOriginal = output.correctedOriginal?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !correctedOriginal.isEmpty else {
                throw ClientError.invalidResponse
            }
            return CorrectionProviderOutput(correctedOriginal: correctedOriginal, correctedTranslation: translation)
        case .textOnly:
            return CorrectionProviderOutput(correctedOriginal: nil, correctedTranslation: translation)
        }
    }

    private static func encodedMediaValues(_ values: [Data?]) -> [String] {
        values.flatMap { value -> [String] in
            guard let value, !value.isEmpty else { return [] }
            let padded = value.base64EncodedString()
            let unpadded = padded.trimmingCharacters(in: CharacterSet(charactersIn: "="))
            return unpadded.isEmpty || unpadded == padded ? [padded] : [padded, unpadded]
        }
    }

    private static func sanitizedErrorMessage(
        from data: Data,
        apiKey: String,
        sensitiveMediaValues: [String]
    ) -> String? {
        guard let payload = try? JSONDecoder().decode(ProviderErrorPayload.self, from: data) else { return nil }
        let raw = payload.error.message ?? payload.error.status
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return sanitize(raw, apiKey: apiKey, sensitiveMediaValues: sensitiveMediaValues)
    }

    private static func sanitize(_ message: String, apiKey: String, sensitiveMediaValues: [String]) -> String {
        var sanitized = message.trimmingCharacters(in: .whitespacesAndNewlines)
        for mediaValue in sensitiveMediaValues.sorted(by: { $0.count > $1.count }) where !mediaValue.isEmpty {
            sanitized = sanitized.replacingOccurrences(of: mediaValue, with: "[redacted-media]")
        }
        sanitized = sanitized.replacingOccurrences(of: apiKey, with: "[redacted]")
        sanitized = sanitized.replacingOccurrences(of: "authorization", with: "[redacted-header]", options: .caseInsensitive)
        sanitized = sanitized.replacingOccurrences(
            of: "(?i)data:[^\\s\\\"']*;base64,[A-Za-z0-9+/]+={0,2}",
            with: "[redacted-media]",
            options: .regularExpression
        )
        return String(sanitized.prefix(1_000))
    }

    private static func isImageUnsupportedError(_ message: String) -> Bool {
        let lowercased = message.lowercased()
        return [
            "image", "vision", "visual", "multimodal", "multi-modal", "inline_data", "no endpoints",
            "payload", "too large", "request entity", "image size", "file size", "size limit",
            "exceeds limit", "maximum size",
        ].contains {
            lowercased.contains($0)
        }
    }

    private static func isImageCapabilityRejection(status: Int, message: String) -> Bool {
        status == 413
            || (status != 401 && status != 403 && status != 429 && !(500..<600).contains(status) && isImageUnsupportedError(message))
    }

    private static func isAudioCapabilityRejection(status: Int, message: String) -> Bool {
        status == 400 && isAudioUnsupportedError(message)
    }

    private static func isAudioUnsupportedError(_ message: String) -> Bool {
        let lowercased = message.lowercased()
        return ["audio", "speech", "voice", "input_audio", "inline_data", "multimodal", "multi-modal"].contains {
            lowercased.contains($0)
        }
    }

    private static func capabilityOrHTTPError(
        status: Int,
        message: String,
        sentMedia: SentMediaKind
    ) -> ClientError {
        if sentMedia == .image && isImageCapabilityRejection(status: status, message: message) {
            return .imageUnsupported(message: message)
        }
        if sentMedia == .audio && isAudioCapabilityRejection(status: status, message: message) {
            return .audioUnsupported(message: message)
        }
        return .http(status: status, message: message)
    }

    private static func geminiLiveSetupMessage(model: String, instructions: String) throws -> String {
        let isNativeAudio = model.lowercased().contains("native-audio")
        let trimmedInstructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        let setup = GeminiLiveSetupEnvelope.Setup(
            model: normalizedGeminiModelName(model),
            generationConfig: .init(responseModalities: [isNativeAudio ? "AUDIO" : "TEXT"]),
            outputAudioTranscription: isNativeAudio ? [:] : nil,
            systemInstruction: trimmedInstructions.isEmpty
                ? nil
                : .init(parts: [.init(text: instructions)])
        )
        return try encodeJSONText(GeminiLiveSetupEnvelope(setup: setup))
    }

    private static func geminiLiveClientContentMessage(
        prompt: String,
        screenshotPNGData: Data?,
        audioWAVData: Data?
    ) throws -> String {
        var parts = [GeminiLiveClientContentEnvelope.ClientContent.Part(text: prompt)]
        if let screenshotPNGData {
            parts.append(.init(inlineData: .init(mimeType: "image/png", data: screenshotPNGData.base64EncodedString())))
        }
        if let audioWAVData {
            parts.append(.init(inlineData: .init(mimeType: "audio/wav", data: audioWAVData.base64EncodedString())))
        }
        let envelope = GeminiLiveClientContentEnvelope(
            clientContent: .init(
                turns: [.init(role: "user", parts: parts)],
                turnComplete: true
            )
        )
        return try encodeJSONText(envelope)
    }

    private static func encodeJSONText<Body: Encodable>(_ body: Body) throws -> String {
        let data: Data
        do {
            data = try JSONEncoder().encode(body)
        } catch {
            throw ClientError.invalidRequest
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ClientError.invalidRequest
        }
        return text
    }

    private static func geminiLiveError(
        from serverError: GeminiLiveServerMessage.ServerError,
        apiKey: String,
        sentMedia: SentMediaKind,
        sensitiveMediaValues: [String]
    ) -> ClientError {
        let statusCode = serverError.code ?? 400
        let rawMessage = serverError.message ?? serverError.status
        guard let rawMessage, !rawMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if sentMedia == .image && serverError.code == 413 {
                return .imageUnsupported(message: "HTTP 413")
            }
            return .invalidResponse
        }
        let message = sanitize(rawMessage, apiKey: apiKey, sensitiveMediaValues: sensitiveMediaValues)
        return capabilityOrHTTPError(status: statusCode, message: message, sentMedia: sentMedia)
    }
}

private struct ChatCompletionRequest: Encodable {
    let model: String
    let messages: [ChatMessage]
    let maxTokens: Int

    private enum CodingKeys: String, CodingKey {
        case model
        case messages
        case maxTokens = "max_tokens"
        case maxCompletionTokens = "max_completion_tokens"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(model, forKey: .model)
        try container.encode(messages, forKey: .messages)
        if Self.usesMaxCompletionTokens(model) {
            try container.encode(maxTokens, forKey: .maxCompletionTokens)
        } else {
            try container.encode(maxTokens, forKey: .maxTokens)
        }
    }

    private static func usesMaxCompletionTokens(_ model: String) -> Bool {
        var normalized = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasPrefix("openai/") {
            normalized = String(normalized.dropFirst("openai/".count))
        }
        return ["o1", "o3", "o4", "gpt-5"].contains { normalized.hasPrefix($0) }
    }
}

private struct ChatMessage: Encodable {
    let role: String
    let content: ChatContent
}

private enum ChatContent: Encodable {
    case text(String)
    case parts([ChatContentPart])

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text): try container.encode(text)
        case .parts(let parts): try container.encode(parts)
        }
    }
}

private struct ChatContentPart: Encodable {
    struct ImageURL: Encodable {
        let url: String
        let detail: String
    }

    struct InputAudio: Encodable {
        let data: String
        let format: String
    }

    let type: String
    let text: String?
    let imageURL: ImageURL?
    let inputAudio: InputAudio?

    init(type: String, text: String? = nil, imageURL: ImageURL? = nil, inputAudio: InputAudio? = nil) {
        self.type = type
        self.text = text
        self.imageURL = imageURL
        self.inputAudio = inputAudio
    }

    enum CodingKeys: String, CodingKey {
        case type, text
        case imageURL = "image_url"
        case inputAudio = "input_audio"
    }
}

private struct ResponsesRequest: Encodable {
    let model: String
    let instructions: String
    let input: [ResponsesInput]
    let maxOutputTokens: Int

    enum CodingKeys: String, CodingKey { case model, instructions, input; case maxOutputTokens = "max_output_tokens" }
}

private struct ResponsesInput: Encodable {
    let role: String
    let content: [ResponsesInputPart]
}

private struct ResponsesInputPart: Encodable {
    struct InputAudio: Encodable {
        let data: String
        let format: String
    }

    let type: String
    let text: String?
    let imageURL: String?
    let inputAudio: InputAudio?

    init(type: String, text: String? = nil, imageURL: String? = nil, inputAudio: InputAudio? = nil) {
        self.type = type
        self.text = text
        self.imageURL = imageURL
        self.inputAudio = inputAudio
    }

    enum CodingKeys: String, CodingKey {
        case type, text
        case imageURL = "image_url"
        case inputAudio = "input_audio"
    }
}

private struct GeminiGenerateContentRequest: Encodable {
    struct SystemInstruction: Encodable { let parts: [GeminiPart] }
    struct Content: Encodable { let role: String; let parts: [GeminiPart] }
    struct GenerationConfig: Encodable { let maxOutputTokens: Int }

    let systemInstruction: SystemInstruction
    let contents: [Content]
    let generationConfig: GenerationConfig

    enum CodingKeys: String, CodingKey {
        case contents, generationConfig
        case systemInstruction = "system_instruction"
    }
}

private struct GeminiPart: Encodable {
    struct InlineData: Encodable {
        let mimeType: String
        let data: String
        enum CodingKeys: String, CodingKey { case data; case mimeType = "mime_type" }
    }

    let text: String?
    let inlineData: InlineData?

    init(text: String) { self.text = text; self.inlineData = nil }
    init(inlineData: InlineData) { self.text = nil; self.inlineData = inlineData }

    enum CodingKeys: String, CodingKey { case text; case inlineData = "inline_data" }
}

private struct ChatCompletionPayload: Decodable {
    struct Choice: Decodable {
        let message: Message?
        let delta: Message?
    }
    struct ContentPart: Decodable { let text: String? }
    struct Message: Decodable {
        let content: String

        private enum CodingKeys: String, CodingKey { case content }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard container.contains(.content) else {
                content = ""
                return
            }
            if try container.decodeNil(forKey: .content) {
                content = ""
                return
            }
            if let text = try? container.decode(String.self, forKey: .content) {
                content = text
                return
            }
            let parts = try container.decode([ContentPart].self, forKey: .content)
            content = parts.compactMap(\.text).joined(separator: "\n")
        }
    }
    let choices: [Choice]?

    var outputText: String {
        guard let first = choices?.first else { return "" }
        if let messageText = first.message?.content.trimmingCharacters(in: .whitespacesAndNewlines), !messageText.isEmpty {
            return messageText
        }
        return first.delta?.content.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

private struct ResponsesPayload: Decodable {
    struct OutputItem: Decodable { let content: [Content]? }
    struct Content: Decodable { let type: String; let text: String? }
    let output: [OutputItem]?
    let outputTextFallback: String?

    enum CodingKeys: String, CodingKey {
        case output
        case outputTextFallback = "output_text"
    }

    var outputText: String {
        let joined = (output ?? []).flatMap { $0.content ?? [] }
            .filter { $0.type == "output_text" }
            .compactMap(\.text)
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !joined.isEmpty {
            return joined
        }
        return outputTextFallback?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

private struct GeminiGenerateContentPayload: Decodable {
    struct Candidate: Decodable { let content: Content? }
    struct Content: Decodable { let parts: [Part]? }
    struct Part: Decodable {
        let text: String?
        let thought: Bool?
    }
    let candidates: [Candidate]

    var outputText: String {
        let parts = candidates.first?.content?.parts ?? []
        let answerParts = parts
            .filter { $0.thought != true }
            .compactMap(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return answerParts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct CorrectionOutputPayload: Decodable {
    let correctedOriginal: String?
    let correctedTranslation: String
}

private struct OpenAIModelsPayload: Decodable {
    struct Model: Decodable { let id: String }
    let data: [Model]
}

private struct GeminiModelsPayload: Decodable {
    struct Model: Decodable {
        let name: String
        let supportedGenerationMethods: [String]
    }
    let models: [Model]
}

private struct ProviderErrorPayload: Decodable {
    struct ProviderError: Decodable { let message: String?; let status: String? }
    let error: ProviderError
}

private struct GeminiLiveSetupEnvelope: Encodable {
    struct Setup: Encodable {
        struct GenerationConfig: Encodable {
            let responseModalities: [String]
        }

        struct SystemInstruction: Encodable {
            struct Part: Encodable {
                let text: String
            }

            let parts: [Part]
        }

        let model: String
        let generationConfig: GenerationConfig
        let outputAudioTranscription: [String: String]?
        let systemInstruction: SystemInstruction?
    }

    let setup: Setup
}

private struct GeminiLiveClientContentEnvelope: Encodable {
    struct ClientContent: Encodable {
        struct Turn: Encodable {
            let role: String
            let parts: [Part]
        }

        struct Part: Encodable {
            struct InlineData: Encodable {
                let mimeType: String
                let data: String
            }

            let text: String?
            let inlineData: InlineData?

            init(text: String) {
                self.text = text
                self.inlineData = nil
            }

            init(inlineData: InlineData) {
                self.text = nil
                self.inlineData = inlineData
            }
        }

        let turns: [Turn]
        let turnComplete: Bool
    }

    let clientContent: ClientContent
}

private struct GeminiLiveServerMessage: Decodable {
    struct PresenceMarker: Decodable {
        private struct EmptyObject: Decodable {}

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer(),
               let flag = try? single.decode(Bool.self) {
                guard flag else {
                    throw DecodingError.dataCorruptedError(in: single, debugDescription: "Expected true")
                }
                return
            }
            _ = try EmptyObject(from: decoder)
        }
    }

    struct ServerError: Decodable {
        let code: Int?
        let message: String?
        let status: String?
    }

    struct ServerContent: Decodable {
        struct ModelTurn: Decodable {
            struct Part: Decodable {
                let text: String?
            }

            let parts: [Part]?
        }

        struct Transcription: Decodable {
            let text: String?
        }

        let modelTurn: ModelTurn?
        let outputTranscription: Transcription?
        let turnComplete: Bool?
    }

    let setupComplete: PresenceMarker?
    let goAway: PresenceMarker?
    let error: ServerError?
    let serverContent: ServerContent?
}
