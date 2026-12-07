//
//  ExternalSTTClient.swift
//  efb-212
//
//  OpenAI-compatible speech-to-text client (`POST /v1/audio/transcriptions`)
//  conforming to ChunkAudioTranscriber for non-destructive A/B comparison.
//

import AVFoundation
import Foundation

nonisolated enum ExternalSTTError: Error, LocalizedError, Equatable, Sendable {
    case invalidConfiguration(String)
    case unauthorized
    case httpError(statusCode: Int, message: String)
    case invalidResponse(String)
    case audioReadFailed(String)
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let detail):
            return detail
        case .unauthorized:
            return "External STT rejected the API token (HTTP 401/403)."
        case .httpError(let statusCode, let message):
            return "External STT failed with HTTP \(statusCode): \(message)"
        case .invalidResponse(let detail):
            return "Invalid response from External STT server: \(detail)"
        case .audioReadFailed(let detail):
            return "Could not read audio chunk for upload: \(detail)"
        case .networkError(let detail):
            return "External STT network error: \(detail)"
        }
    }
}

nonisolated struct ExternalSTTClient: ChunkAudioTranscriber, Sendable {
    let baseURL: URL
    let modelID: String
    let apiToken: String?
    let timeoutSeconds: TimeInterval
    let maxRetries: Int
    let retryBaseDelaySeconds: TimeInterval
    let session: URLSession

    init(
        baseURL: URL,
        modelID: String,
        apiToken: String? = nil,
        timeoutSeconds: TimeInterval = ExternalTranscriptionConfig.defaultTimeoutSeconds,
        maxRetries: Int = 2,
        retryBaseDelaySeconds: TimeInterval = 0.25,
        session: URLSession = .shared
    ) {
        self.baseURL = baseURL
        self.modelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = apiToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiToken = (trimmedToken?.isEmpty == false) ? trimmedToken : nil
        self.timeoutSeconds = ExternalTranscriptionConfig.clampedTimeout(timeoutSeconds)
        self.maxRetries = max(0, maxRetries)
        self.retryBaseDelaySeconds = max(0, retryBaseDelaySeconds)
        self.session = session
    }

    func testConnection() async throws -> [String] {
        guard !modelID.isEmpty else {
            throw ExternalSTTError.invalidConfiguration("Model ID cannot be empty.")
        }
        let endpoint = endpointURL(path: "v1/models")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = min(timeoutSeconds, 15.0)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let apiToken {
            request.setValue("Bearer \(apiToken)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await performWithRetry(request: request, allowRetry: false)
        try validateHTTPResponse(response, data: data)

        do {
            let decoded = try JSONDecoder().decode(ModelsListPayload.self, from: data)
            return decoded.data.map(\.id)
        } catch {
            throw ExternalSTTError.invalidResponse("Expected OpenAI /v1/models JSON object.")
        }
    }

    func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
        try Task.checkCancellation()
        guard !modelID.isEmpty else {
            throw ExternalSTTError.invalidConfiguration("Model ID cannot be empty.")
        }

        let audioData: Data
        do {
            audioData = try Data(contentsOf: audioURL)
        } catch {
            throw ExternalSTTError.audioReadFailed(error.localizedDescription)
        }
        guard !audioData.isEmpty else {
            throw ExternalSTTError.audioReadFailed("Audio chunk at \(audioURL.lastPathComponent) is empty.")
        }

        let fallbackDuration = readAudioDuration(at: audioURL)
        let boundary = "OpenEFB-\(UUID().uuidString)"
        let languageCode = locale.language.languageCode?.identifier
        let body = buildMultipartBody(
            audioData: audioData,
            fileName: audioURL.lastPathComponent.isEmpty ? "chunk.wav" : audioURL.lastPathComponent,
            modelID: modelID,
            languageCode: languageCode,
            boundary: boundary
        )

        var request = URLRequest(url: endpointURL(path: "v1/audio/transcriptions"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeoutSeconds
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let apiToken {
            request.setValue("Bearer \(apiToken)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body

        let (data, response) = try await performWithRetry(request: request, allowRetry: true)
        try validateHTTPResponse(response, data: data)
        return try parseTranscriptionResponse(data: data, fallbackDuration: fallbackDuration)
    }

    // MARK: - Helpers

    private func endpointURL(path: String) -> URL {
        let baseString = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if baseString.hasSuffix("/v1"), cleanedPath.hasPrefix("v1/") {
            let trimmedPath = String(cleanedPath.dropFirst("v1/".count))
            return URL(string: "\(baseString)/\(trimmedPath)") ?? baseURL.appendingPathComponent(cleanedPath)
        }
        return URL(string: "\(baseString)/\(cleanedPath)") ?? baseURL.appendingPathComponent(cleanedPath)
    }

    private func readAudioDuration(at url: URL) -> TimeInterval {
        guard let file = try? AVAudioFile(forReading: url),
              file.fileFormat.sampleRate > 0 else {
            return 0
        }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    private func buildMultipartBody(
        audioData: Data,
        fileName: String,
        modelID: String,
        languageCode: String?,
        boundary: String
    ) -> Data {
        var body = Data()
        func appendField(name: String, value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        appendField(name: "model", value: modelID)
        appendField(name: "response_format", value: "verbose_json")
        if let languageCode, !languageCode.isEmpty {
            appendField(name: "language", value: languageCode)
        }

        let safeFileName = fileName
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeFileName)\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(audioData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    private func performWithRetry(request: URLRequest, allowRetry: Bool) async throws -> (Data, HTTPURLResponse) {
        let totalAttempts = allowRetry ? (1 + maxRetries) : 1
        var lastError: ExternalSTTError = .networkError("Request failed")

        for attempt in 0..<totalAttempts {
            try Task.checkCancellation()
            do {
                let (data, response) = try await session.data(for: request)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else {
                    throw ExternalSTTError.invalidResponse("Non-HTTP response received.")
                }
                if allowRetry, shouldRetryHTTPStatus(http.statusCode), attempt + 1 < totalAttempts {
                    lastError = .httpError(statusCode: http.statusCode, message: sanitizedErrorSnippet(from: data))
                    try await backoff(attempt: attempt)
                    continue
                }
                return (data, http)
            } catch is CancellationError {
                throw CancellationError()
            } catch let sttError as ExternalSTTError {
                throw sttError
            } catch let urlError as URLError {
                if urlError.code == .cancelled {
                    throw CancellationError()
                }
                lastError = .networkError(urlError.localizedDescription)
                if allowRetry, shouldRetryURLError(urlError), attempt + 1 < totalAttempts {
                    try await backoff(attempt: attempt)
                    continue
                }
                throw lastError
            } catch {
                throw ExternalSTTError.networkError(error.localizedDescription)
            }
        }
        throw lastError
    }

    private func backoff(attempt: Int) async throws {
        try Task.checkCancellation()
        guard retryBaseDelaySeconds > 0 else { return }
        let multiplier = pow(2.0, Double(attempt))
        let nanos = UInt64((retryBaseDelaySeconds * multiplier * 1_000_000_000.0).rounded())
        if nanos > 0 {
            try await Task.sleep(nanoseconds: nanos)
        }
        try Task.checkCancellation()
    }

    private func shouldRetryHTTPStatus(_ statusCode: Int) -> Bool {
        statusCode == 429 || (500...599).contains(statusCode)
    }

    private func shouldRetryURLError(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }

    private func validateHTTPResponse(_ response: HTTPURLResponse, data: Data) throws {
        if response.statusCode == 401 || response.statusCode == 403 {
            throw ExternalSTTError.unauthorized
        }
        guard (200...299).contains(response.statusCode) else {
            throw ExternalSTTError.httpError(
                statusCode: response.statusCode,
                message: sanitizedErrorSnippet(from: data)
            )
        }
    }

    private func sanitizedErrorSnippet(from data: Data) -> String {
        let raw = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.isEmpty {
            return "Empty error body"
        }
        return String(raw.prefix(240))
    }

    private func parseTranscriptionResponse(
        data: Data,
        fallbackDuration: TimeInterval
    ) throws -> [RawChunkTranscriptSegment] {
        guard !data.isEmpty else { return [] }
        let decoder = JSONDecoder()
        if let payload = try? decoder.decode(TranscriptionJSONPayload.self, from: data) {
            if let segments = payload.segments, !segments.isEmpty {
                let mapped: [RawChunkTranscriptSegment] = segments.compactMap { seg in
                    let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return nil }
                    let start = max(0, seg.start ?? 0)
                    let end = max(start, seg.end ?? max(start, fallbackDuration))
                    let confidence: Double
                    if let prob = seg.avgLogprob {
                        confidence = max(0.1, min(0.99, exp(prob)))
                    } else {
                        confidence = 0.85
                    }
                    return RawChunkTranscriptSegment(
                        text: trimmed,
                        confidence: confidence,
                        startOffset: start,
                        endOffset: end
                    )
                }
                if !mapped.isEmpty {
                    return mapped
                }
            }
            if let text = payload.text?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return [
                    RawChunkTranscriptSegment(
                        text: text,
                        confidence: 0.85,
                        startOffset: 0,
                        endOffset: max(0, fallbackDuration)
                    )
                ]
            }
            if payload.text != nil || payload.segments != nil {
                return []
            }
        }

        if let plainText = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !plainText.isEmpty,
           !plainText.hasPrefix("{") && !plainText.hasPrefix("[") {
            return [
                RawChunkTranscriptSegment(
                    text: plainText,
                    confidence: 0.85,
                    startOffset: 0,
                    endOffset: max(0, fallbackDuration)
                )
            ]
        }

        throw ExternalSTTError.invalidResponse("Could not parse transcription JSON payload.")
    }

    private struct ModelsListPayload: Decodable {
        struct ModelItem: Decodable {
            let id: String
        }
        let data: [ModelItem]
    }

    private struct TranscriptionJSONPayload: Decodable {
        struct Segment: Decodable {
            let start: Double?
            let end: Double?
            let text: String
            let avgLogprob: Double?

            enum CodingKeys: String, CodingKey {
                case start
                case end
                case text
                case avgLogprob = "avg_logprob"
            }
        }
        let text: String?
        let segments: [Segment]?
    }
}
