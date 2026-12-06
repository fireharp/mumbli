import Foundation

/// Azure fast transcription of the app's complete 16 kHz, mono, signed PCM16 recording.
final class MAIBatchSTTService: NSObject, URLSessionTaskDelegate {
    private static let session = URLSession(configuration: .ephemeral)

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct Output: Decodable {
        struct Phrase: Decodable { let text: String }
        let combinedPhrases: [Phrase]
    }

    func transcribe(audioData: Data, resource: String, apiKey: String, terms: [String]) async throws -> String {
        let name = resource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !key.isEmpty else {
            throw Failure(message: "Set your Azure resource name and API key in Settings.")
        }
        guard name.range(of: #"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$"#, options: .regularExpression) != nil,
              key.rangeOfCharacter(from: .controlCharacters) == nil,
              let url = URL(string: "https://\(name).cognitiveservices.azure.com/speechtotext/transcriptions:transcribe?api-version=2025-10-15") else {
            throw Failure(message: "Check the Azure resource name and API key in Settings.")
        }
        guard !audioData.isEmpty, audioData.count.isMultiple(of: 2) else {
            throw Failure(message: "The recording contains no valid 16-bit audio.")
        }
        guard audioData.count <= 2 * 3600 * 16_000 * 2 else {
            throw Failure(message: "MAI Transcribe 2.5 accepts recordings up to two hours long.")
        }

        let phrases = terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let wordCount = phrases.reduce(0) { $0 + $1.split(whereSeparator: \.isWhitespace).count }
        guard wordCount <= 10_000 else {
            throw Failure(message: "Azure accepts up to 10,000 custom vocabulary words per transcription.")
        }
        var definition: [String: Any] = ["enhancedMode": ["enabled": true, "model": "MAI-Transcribe-2.5"]]
        if !phrases.isEmpty { definition["phraseList"] = ["phrases": phrases] }

        let boundary = UUID().uuidString
        var body = Data()
        body.reserveCapacity(audioData.count + 1024)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"definition\"\r\n\r\n".utf8))
        body.append(try JSONSerialization.data(withJSONObject: definition))
        body.append(Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"recording.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(RecordingManager.addWAVHeader(pcmData: audioData, sampleRate: 16_000, channels: 1, bitsPerSample: 16))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: url, timeoutInterval: 180)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await Self.session.upload(for: request, from: body, delegate: self)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        switch http.statusCode {
        case 200: break
        case 401, 403: throw Failure(message: "Azure rejected the resource key or its Speech permissions.")
        case 404: throw Failure(message: "Check the Azure resource name and MAI Transcribe 2.5 availability in its region.")
        case 429: throw Failure(message: "Azure reached its transcription rate limit. Retry this recording shortly.")
        default: throw Failure(message: "Azure transcription failed (HTTP \(http.statusCode)).")
        }
        guard let output = try? JSONDecoder().decode(Output.self, from: data) else {
            throw Failure(message: "Azure returned an unreadable transcription.")
        }
        return output.combinedPhrases.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
