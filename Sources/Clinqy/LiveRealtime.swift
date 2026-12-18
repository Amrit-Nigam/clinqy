import Foundation

/// One explicitly opened, in-memory OpenAI Realtime connection. Audio is signed
/// 16-bit little-endian mono PCM at 24 kHz. An interrupted turn is never replayed.
@MainActor
final class LiveRealtime {
    typealias Action = LiveRealtimeProtocol.Action
    private typealias Event = LiveRealtimeProtocol.Event
    static var isConfigured: Bool { Provider.openai.key?.isEmpty == false }
    static var model: String {
        let configured = Config.value("OPENAI_REALTIME_MODEL")?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let configured, !configured.isEmpty else { return "gpt-realtime-2.1" }
        return configured
    }

    private let onStatus: (String) -> Void
    private let onText: (String) -> Void
    private let onAction: @MainActor (Action) async -> String
    private let onError: (String) -> Void
    private let onSpeechStarted: () -> Void
    private let connect: @MainActor (URLRequest) -> LiveRealtimeSocket
    private(set) var ready = false
    var busy: Bool { !ready || speechID != nil || pending != nil || activeCall != nil }

    private var socket: LiveRealtimeSocket?
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var outbox: AsyncStream<Outgoing>.Continuation?
    private var timeout: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    private var activeCall: String?
    private var generation = UUID()
    private var modelID = ""
    private var latestImage: Data?
    private var queuedImage: Data?
    private var imageScope = UUID()
    private var audioScope = UUID()
    private(set) var lastSentImage: Data?
    private var lastImageTime: ContinuousClock.Instant?
    private var speechID: String?
    private var hasAudio = false
    private var padded = false
    private var pendingClears = 0
    private var usedCalls = Set<String>()
    private var pending: Request?

    private struct Outgoing {
        let text: String
        let image: Data?
        let scope: UUID
        let audioScope: UUID?
    }

    private struct Request {
        let id = UUID().uuidString
        let frame: Data?
        let allowsAction: Bool
        var responseID: String?
        var text = ""
    }

    init(onStatus: @escaping (String) -> Void, onText: @escaping (String) -> Void,
         onAction: @escaping @MainActor (Action) async -> String, onError: @escaping (String) -> Void,
         onSpeechStarted: @escaping () -> Void,
         connect: @escaping @MainActor (URLRequest) -> LiveRealtimeSocket = { LiveRealtimeWebSocket(request: $0) }) {
        self.onStatus = onStatus
        self.onText = onText
        self.onAction = onAction
        self.onError = onError
        self.onSpeechStarted = onSpeechStarted
        self.connect = connect
    }

    func start() {
        guard socket == nil else { return }
        guard let key = Provider.openai.key, !key.isEmpty, key.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            onError("Add an OpenAI API key in AI & Model to use Realtime.")
            return
        }
        modelID = Self.model
        guard modelID.utf8.count <= 100, modelID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }),
              let url = URL(string: "wss://api.openai.com/v1/realtime?model=" + modelID) else {
            onError("Check OPENAI_REALTIME_MODEL in Clinqy’s settings file.")
            return
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let channel = connect(request)
        socket = channel
        let session = generation
        // A single writer preserves frame, audio, commit and tool-result ordering.
        // End a slow connection instead of growing an unbounded microphone queue.
        let stream = AsyncStream<Outgoing>.makeStream(bufferingPolicy: .bufferingOldest(96))
        outbox = stream.continuation
        writer = Task { [weak self, events = stream.stream] in
            do {
                for await event in events {
                    guard !Task.isCancelled, self?.generation == session else { break }
                    if event.image != nil, event.scope != self?.imageScope { continue }
                    if let scope = event.audioScope, scope != self?.audioScope { continue }
                    try await channel.send(event.text)
                    if let image = event.image, self?.generation == session, event.scope == self?.imageScope {
                        self?.lastSentImage = image
                    }
                }
            } catch { self?.disconnected(session) }
        }
        reader = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let data = try await channel.receive()
                    guard let self, self.generation == session, !Task.isCancelled else { return }
                    guard let event = try JSONSerialization.jsonObject(with: data) as? Event else {
                        self.fail("Realtime returned an unreadable message.")
                        return
                    }
                    self.receive(event)
                }
            } catch { self?.disconnected(session) }
        }
        setTimeout(15, "Realtime didn’t connect. Check your network and API access.")
        send(LiveRealtimeProtocol.setup)
        onStatus("Connecting to OpenAI Realtime…")
    }

    func close() {
        generation = UUID()
        ready = false
        timeout?.cancel()
        timeout = nil
        actionTask?.cancel()
        actionTask = nil
        activeCall = nil
        outbox?.finish()
        outbox = nil
        reader?.cancel()
        writer?.cancel()
        reader = nil
        writer = nil
        socket?.close()
        socket = nil
        clearImage()
        usedCalls.removeAll()
        speechID = nil
        hasAudio = false
        padded = false
        pendingClears = 0
        pending = nil
    }

    func interrupt() {
        guard ready else { return }
        discardInputAndTurn()
        if ready { onStatus("Ready") }
    }

    private func discardInputAndTurn() {
        cancelTurn()
        // Drop unsent mic packets (including VAD padding) before clearing the
        // server buffer. A slow socket must not upload an interrupted recording.
        audioScope = UUID()
        if hasAudio || speechID != nil {
            pendingClears += 1
            send(["type": "input_audio_buffer.clear"])
            hasAudio = false
            speechID = nil
        }
    }

    func sendText(_ text: String) {
        guard ready else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        guard value.utf8.count <= 32_000, Secrets.mask(value) == value else {
            onStatus("Remove credentials or shorten the request before sending.")
            return
        }
        discardInputAndTurn()
        sendFrameIfNeeded()
        send(LiveRealtimeProtocol.message(["type": "input_text", "text": value]))
        requestResponse(allowAction: true)
    }

    /// Keep the latest frame local until the user speaks or asks. During speech,
    /// send changes at most once per second and the latest view at the turn boundary.
    func sendImage(_ jpeg: Data) {
        guard ready else { return }
        guard jpeg.count <= 2_000_000, jpeg.starts(with: [0xff, 0xd8, 0xff]) else {
            clearImage()
            onStatus("Unable to share this image. Use a smaller JPEG.")
            return
        }
        latestImage = jpeg
        if speechID != nil, lastImageTime.map({ $0.duration(to: .now) >= .seconds(1) }) ?? true {
            sendFrameIfNeeded()
        }
    }

    func clearImage() {
        if ready, latestImage != nil { discardInputAndTurn() }
        imageScope = UUID()
        latestImage = nil
        queuedImage = nil
        lastSentImage = nil
        lastImageTime = nil
    }

    func sendAudio(_ pcm16Mono24kHz: Data) {
        guard ready, !pcm16Mono24kHz.isEmpty else { return }
        guard pcm16Mono24kHz.count.isMultiple(of: 2), pcm16Mono24kHz.count <= 96_000 else {
            fail("The live microphone returned an invalid audio block.")
            return
        }
        hasAudio = true
        padded = false
        send(["type": "input_audio_buffer.append", "audio": pcm16Mono24kHz.base64EncodedString()])
    }

    func finishAudio() {
        // Finish through VAD even if speech_started is still in flight. Manually
        // committing here can duplicate the turn, or commit an empty buffer.
        guard ready, hasAudio, !padded else { return }
        sendAudio(Data(repeating: 0, count: 24_000))
        padded = true
    }

    private func sendFrameIfNeeded() {
        guard let image = latestImage, image != queuedImage else { return }
        queuedImage = image
        lastImageTime = .now
        let part: Event = ["type": "input_image", "image_url": "data:image/jpeg;base64," + image.base64EncodedString()]
        send(LiveRealtimeProtocol.message(part), image: image)
    }

    private func send(_ event: Event, image: Data? = nil) {
        guard let outbox else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: event),
              case .enqueued = outbox.yield(Outgoing(text: String(decoding: data, as: UTF8.self),
                                                     image: image, scope: imageScope,
                                                     audioScope: event["type"] as? String == "input_audio_buffer.append" ? audioScope : nil)) else {
            fail("Realtime fell behind. Reconnect and check what already happened.")
            return
        }
    }

    private func requestResponse(allowAction: Bool) {
        guard ready else { return }
        let next = Request(frame: latestImage, allowsAction: allowAction)
        pending = next
        setTimeout(45, "Realtime timed out. Check the last action before trying again.")
        send(LiveRealtimeProtocol.response(id: next.id, tools: allowAction))
        if ready { onStatus("Thinking…") }
    }

    private func cancelTurn() {
        timeout?.cancel()
        timeout = nil
        actionTask?.cancel()
        actionTask = nil
        if let id = activeCall {
            activeCall = nil
            sendResult("Interrupted. Check the current state before continuing.", for: id)
        }
        if pending != nil { send(["type": "response.cancel"]) }
        pending = nil
    }

    private func receive(_ event: Event) {
        switch event["type"] as? String {
        case "session.updated" where !ready:
            timeout?.cancel()
            timeout = nil
            ready = true
            onStatus("Ready")
        case "error":
            let error = event["error"] as? Event
            switch error?["code"] as? String {
            case "response_cancel_not_active": return
            case "invalid_api_key": fail("Check your OpenAI API key.")
            case "insufficient_quota", "rate_limit_exceeded": fail("OpenAI Realtime reached a usage limit.")
            case "model_not_found": fail("Check your OpenAI Realtime model and API access.")
            default: fail("OpenAI Realtime rejected a request. Check your API settings and reconnect.")
            }
        case "input_audio_buffer.cleared":
            pendingClears = max(0, pendingClears - 1)
        case "input_audio_buffer.speech_started" where ready && pendingClears == 0 && hasAudio:
            guard let item = event["item_id"] as? String, !item.isEmpty, item != speechID else { return }
            cancelTurn()
            speechID = item
            onSpeechStarted()
            sendFrameIfNeeded()
            if ready { onStatus("Listening…") }
        case "input_audio_buffer.committed" where ready && pendingClears == 0:
            guard let speechID, speechID == event["item_id"] as? String else { return }
            self.speechID = nil
            hasAudio = false
            sendFrameIfNeeded()
            requestResponse(allowAction: true)
        case "response.created":
            guard let response = event["response"] as? Event, let metadata = response["metadata"] as? Event,
                  let id = metadata["clinqy"] as? String, pending?.id == id,
                  pending?.responseID == nil else { return }
            pending?.responseID = response["id"] as? String
        case "response.output_text.delta":
            guard let responseID = pending?.responseID, responseID == event["response_id"] as? String,
                  let delta = event["delta"] as? String else { return }
            pending?.text.append(delta)
            if let text = pending?.text { onText(Secrets.mask(text)) }
        case "response.done":
            guard let current = pending, let responseID = current.responseID,
                  let response = event["response"] as? Event, responseID == response["id"] as? String else { return }
            pending = nil
            timeout?.cancel()
            timeout = nil
            finish(current, response: response)
        default: break
        }
    }

    private func finish(_ current: Request, response: Event) {
        let usage = response["usage"] as? Event
        UsageStore.record(provider: .openai, model: modelID, inputTokens: usage?["input_tokens"] as? Int,
                          outputTokens: usage?["output_tokens"] as? Int)
        guard response["status"] as? String == "completed", let output = response["output"] as? [Event] else {
            onStatus("Response incomplete. Try again.")
            return
        }
        let calls = output.filter { $0["type"] as? String == "function_call" }
        guard !calls.isEmpty else {
            let text = output.compactMap { $0["content"] as? [Event] }.flatMap { $0 }
                .compactMap { $0["text"] as? String }.joined()
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               current.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onStatus("No text came back. Try asking again.")
                return
            }
            if !text.isEmpty, text != current.text { onText(Secrets.mask(text)) }
            onStatus("Ready")
            return
        }
        guard current.allowsAction, calls.count == 1, let call = calls.first,
              call["status"] == nil || call["status"] as? String == "completed",
              let id = call["call_id"] as? String, !id.isEmpty, id.utf8.count <= 256,
              usedCalls.insert(id).inserted, let name = call["name"] as? String,
              let arguments = call["arguments"] as? String,
              let action = LiveRealtimeProtocol.action(name: name, arguments: arguments) else {
            fail("Realtime requested an unsupported or repeated action. Reconnect to continue.")
            return
        }
        let handler = onAction
        activeCall = id
        actionTask = Task { [weak self] in
            guard !Task.isCancelled, self?.activeCall == id else { return }
            switch action {
            case .point, .click:
                guard let frame = current.frame, frame == self?.latestImage, frame == self?.lastSentImage else {
                    self?.activeCall = nil
                    self?.actionTask = nil
                    self?.report("Screen unavailable or changed. Ask the user to try again.", for: id)
                    return
                }
            default: break
            }
            let result = await handler(action)
            guard !Task.isCancelled, let self, self.ready else { return }
            self.actionTask = nil
            self.activeCall = nil
            self.report(result, for: id)
        }
    }

    private func report(_ result: String, for call: String) {
        sendResult(result, for: call)
        requestResponse(allowAction: false)
    }

    private func sendResult(_ result: String, for call: String) {
        let item: Event = ["type": "function_call_output", "call_id": call,
                           "output": String(Secrets.mask(result).prefix(1024))]
        send(["type": "conversation.item.create", "item": item])
    }

    private func setTimeout(_ seconds: Int, _ message: String) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.fail(message)
        }
    }

    private func disconnected(_ session: UUID) {
        guard session == generation else { return }
        fail("Realtime disconnected. Check your network and OpenAI API access, then reconnect.")
    }

    private func fail(_ message: String) {
        close()
        onError(message)
    }
}

@MainActor
protocol LiveRealtimeSocket: AnyObject {
    func send(_ text: String) async throws
    func receive() async throws -> Data
    func close()
}

@MainActor
private final class LiveRealtimeWebSocket: LiveRealtimeSocket {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(request: URLRequest) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration)
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 4 * 1024 * 1024
        task.resume()
    }
    func send(_ text: String) async throws { try await task.send(.string(text)) }
    func receive() async throws -> Data {
        switch try await task.receive() {
        case .string(let text): return Data(text.utf8)
        case .data(let bytes): return bytes
        @unknown default: throw URLError(.cannotDecodeContentData)
        }
    }
    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}
