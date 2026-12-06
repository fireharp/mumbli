import Foundation

/// One dictation turn. Audio is headerless, mono, signed little-endian PCM16 at 16 kHz.
final class MAIStreamingSession {
    private static let model = "mai-transcribe-2-streaming"
    private enum Phase { case created, configuring, ready }
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private let queue = DispatchQueue(label: "com.mumbli.mai-stream")
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private let started = DispatchTime.now()
    private var setupRequest: URLRequest?
    private var attempt = 0
    private var phase = Phase.created
    private var buffered = Data()
    private var writing = false
    private var finishing = false
    private var committed = false
    private var result: Result<String, Error>?
    private var waiters: [CheckedContinuation<String, Error>] = []

    init(resource: String, apiKey: String) {
        let name = resource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !key.isEmpty else {
            result = .failure(Failure(message: "Set your Azure resource name and API key in Settings."))
            return
        }
        guard name.range(of: #"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$"#,
                         options: .regularExpression) != nil,
              key.rangeOfCharacter(from: .newlines) == nil,
              let url = URL(string: "wss://\(name).services.ai.azure.com/voice-live/realtime?api-version=v1&intent=transcription") else {
            result = .failure(Failure(message: "Check the Azure resource name and API key in Settings."))
            return
        }
        var request = URLRequest(url: url)
        request.setValue(key, forHTTPHeaderField: "api-key")
        setupRequest = request
        queue.async { self.connect() }
    }

    private func connect() {
        guard result == nil, let request = setupRequest else { return }
        attempt += 1
        let current = attempt
        socket?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        phase = .created
        writing = false
        let session = URLSession(configuration: .ephemeral, delegate: DeclineRedirects(), delegateQueue: nil)
        let socket = session.webSocketTask(with: request)
        self.session = session
        self.socket = socket
        socket.resume()
        receive()
        queue.asyncAfter(deadline: .now() + (current == 1 ? 4 : 6)) { [weak self] in
            guard let self, self.result == nil, self.attempt == current, self.phase != .ready else { return }
            self.transportFailed(URLError(.timedOut))
        }
    }

    /// Enqueues immediately. A single queue orders audio, stop and socket callbacks.
    func append(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        queue.async {
            guard self.result == nil, !self.finishing else { return }
            guard pcm.count.isMultiple(of: 2) else {
                return self.complete(.failure(Failure(message: "Invalid 16-bit microphone audio.")))
            }
            self.buffered.append(pcm)
            self.pump()
        }
    }

    func finish() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                queue.async {
                    if let result = self.result { return waiter.resume(with: result) }
                    self.waiters.append(waiter)
                    guard !self.finishing else { return }
                    self.finishing = true
                    self.queue.asyncAfter(deadline: .now() + 45) { [weak self] in
                        self?.complete(.failure(URLError(.timedOut)))
                    }
                    self.pump()
                }
            }
        } onCancel: { self.cancel() }
    }

    func cancel() {
        queue.async { self.complete(.failure(CancellationError())) }
    }

    private func pump() {
        guard result == nil, phase == .ready, !writing, !committed else { return }
        if !buffered.isEmpty {
            let frame = buffered.prefix(32_000)
            buffered.removeFirst(frame.count)
            send(["type": "input_audio_buffer.append", "audio": frame.base64EncodedString()])
        } else if finishing {
            committed = true
            send(["type": "input_audio_buffer.commit"])
        }
    }

    private func send(_ event: [String: Any]) {
        let current = attempt
        do {
            let payload = try JSONSerialization.data(withJSONObject: event)
            writing = true
            socket?.send(.string(String(decoding: payload, as: UTF8.self))) { [weak self] error in
                guard let self else { return }
                self.queue.async {
                    guard self.result == nil, self.attempt == current else { return }
                    self.writing = false
                    if let error { self.transportFailed(error) } else { self.pump() }
                }
            }
        } catch { complete(.failure(error)) }
    }

    private func receive() {
        guard result == nil else { return }
        let current = attempt
        socket?.receive { [weak self] incoming in
            guard let self else { return }
            self.queue.async {
                guard self.result == nil, self.attempt == current else { return }
                if case .failure(let error) = incoming { return self.transportFailed(error) }
                do {
                    let bytes: Data
                    switch try incoming.get() {
                    case .string(let s): bytes = Data(s.utf8)
                    case .data(let data): bytes = data
                    @unknown default: throw URLError(.cannotParseResponse)
                    }
                    guard let event = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                          let type = event["type"] as? String else { throw URLError(.cannotParseResponse) }
                    try self.handle(type, event)
                    self.receive()
                } catch { self.complete(.failure(error)) }
            }
        }
    }

    private func handle(_ type: String, _ event: [String: Any]) throws {
        switch type {
        case "session.created" where phase == .created:
            phase = .configuring
            let input: [String: Any] = ["format": ["type": "audio/pcm", "rate": 16_000],
                                        "transcription": ["model": Self.model], "turn_detection": NSNull()]
            send(["type": "session.update", "session": ["type": "transcription", "audio": ["input": input]]])
        case "session.updated" where phase == .configuring:
            let config = event["session"] as? [String: Any]
            let audio = config?["audio"] as? [String: Any]
            let input = audio?["input"] as? [String: Any]
            let transcription = input?["transcription"] as? [String: Any]
            if let model = transcription?["model"] as? String, model != Self.model {
                throw Failure(message: "Azure selected a different transcription model.")
            }
            phase = .ready
            setupRequest = nil
            logStage("ready")
            pump()
        case "conversation.item.input_audio_transcription.completed" where committed:
            guard let text = event["transcript"] as? String else { throw URLError(.cannotParseResponse) }
            complete(.success(text))
        case "error", "conversation.item.input_audio_transcription.failed":
            throw Failure(message: "Azure could not complete this transcription. Check your resource access and retry.")
        default: break
        }
    }

    private func transportFailed(_ error: Error) {
        let urlError = error as? URLError
        let status = (socket?.response as? HTTPURLResponse)?.statusCode
        let transient: Bool
        if let status, status >= 300 {
            transient = [408, 500, 502, 503, 504].contains(status)
        } else {
            transient = [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed]
                .contains(where: { $0 == urlError?.code })
        }
        // No PCM is removed from the buffer before session.updated. After that, replay would
        // risk resending an accepted frame or commit, so only setup can open a fresh socket.
        if attempt == 1, phase != .ready, transient, urlError?.code != .cancelled, !(error is CancellationError) {
            logStage("retry", error: error)
            connect()
        } else {
            complete(.failure(error))
        }
    }

    private func logStage(_ stage: String, error: Error? = nil) {
        let elapsed = (DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
        let code = error.map { " error=\(($0 as NSError).code)" } ?? ""
        let status = (socket?.response as? HTTPURLResponse).map { " http=\($0.statusCode)" } ?? ""
        let message = "[MAIStreaming] stage=\(stage) phase=\(phase) attempt=\(attempt) elapsed_ms=\(elapsed)\(code)\(status)"
        DispatchQueue.main.async { FileLogger.shared.log(message) }
    }

    private func complete(_ outcome: Result<String, Error>) {
        guard result == nil else { return }
        result = outcome
        if case .failure(let error) = outcome { logStage("failed", error: error) }
        setupRequest = nil
        buffered = Data()
        socket?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        for waiter in waiters { waiter.resume(with: outcome) }
        waiters.removeAll()
    }

    deinit { session?.invalidateAndCancel() }
}

private final class DeclineRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
