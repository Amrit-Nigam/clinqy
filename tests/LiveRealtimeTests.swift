import Foundation

// This target never opens a network socket, reads developer credentials or drives a Mac.
@MainActor enum Provider {
    case openai
    static var sampleKey: String?
    var key: String? { Self.sampleKey }
}
@MainActor enum Config {
    static var model: String?
    static func value(_ key: String) -> String? { key == "OPENAI_REALTIME_MODEL" ? model : nil }
}
@MainActor enum UsageStore {
    static var usages = [Int]()
    static func record(provider: Provider, model: String, inputTokens: Int?, outputTokens: Int?) {
        usages.append((inputTokens ?? 0) + (outputTokens ?? 0))
    }
}

private typealias Event = [String: Any]

@MainActor
private final class Fixture: LiveRealtimeSocket {
    private let inbox = AsyncStream<Data>.makeStream()
    var sent = [Event]()
    var closed = false
    var names: [String] { sent.compactMap { $0["type"] as? String } }
    var responses: [Event] { sent.compactMap { $0["response"] as? Event } }
    var results: [Event] { sent.compactMap { $0["item"] as? Event }.filter { $0["type"] as? String == "function_call_output" } }

    func send(_ text: String) async throws {
        let data = try JSONSerialization.jsonObject(with: Data(text.utf8))
        sent.append(data as! Event)
    }
    func receive() async throws -> Data {
        var iterator = inbox.stream.makeAsyncIterator()
        guard let message = await iterator.next() else { throw URLError(.cancelled) }
        return message
    }
    func close() {
        closed = true
        inbox.continuation.finish()
    }
    func emit(_ type: String, _ fields: Event = [:]) {
        var event = fields
        event["type"] = type
        inbox.continuation.yield(try! JSONSerialization.data(withJSONObject: event))
    }
    func created(_ id: String, number: Int? = nil) {
        let options = number.map { responses[$0] } ?? responses.last!
        let reply: Event = ["id": id, "metadata": options["metadata"]!]
        emit("response.created", ["response": reply])
    }
    func done(_ id: String, _ output: [Event], status: String = "completed") {
        let reply: Event = ["id": id, "output": output, "status": status,
                            "usage": ["input_tokens": 6, "output_tokens": 2]]
        emit("response.done", ["response": reply])
    }
}

@main @MainActor
private enum LiveRealtimeTests {
    static var checks = 0
    static func check(_ condition: Bool, _ description: String) {
        checks += 1
        guard condition else { print("FAIL: " + description); exit(1) }
    }
    static func wait(_ description: String, until ready: () -> Bool) async {
        for _ in 0..<200 where !ready() { try? await Task.sleep(for: .milliseconds(5)) }
        check(ready(), description)
    }
    static func main() async {
        let action = LiveRealtimeProtocol.action(name:arguments:)
        check(action("open_app", #"{"app":"Safari"}"#) == .openApp("Safari"), "approved application")
        check(action("open_app", #"{"app":"/Applications/Terminal.app"}"#) == nil, "arbitrary application rejected")
        check(action("press", #"{"shortcut":"zoom in"}"#) == .press("zoom in"), "navigation")
        check(action("press", #"{"shortcut":"cmd+v"}"#) == nil, "arbitrary keys rejected")
        check(action("scroll", #"{"amount":true}"#) == nil, "booleans rejected")
        check(action("scroll", #"{"amount":-3}"#) == .scroll(-3), "signed bounded scroll")
        check(action("scroll", #"{"amount":1,"other":1}"#) == nil, "unknown properties rejected")
        check(action("click", #"{"x":1,"y":0.1,"label":"Save"}"#) == nil, "outside frame rejected")
        check(action("point", #"{"x":0,"y":0.5,"label":"Field"}"#) == .point(x: 0, y: 0.5, label: "Field"), "normalized point")
        check(action("click", #"{"x":0.9,"y":0.5,"label":"x\ny"}"#) == nil, "invalid label")
        check(action("type", #"{"text":"hello"}"#) == nil, "typing forbidden")

        var socket = Fixture()
        var requests = [URLRequest]()
        var actions = [LiveRealtime.Action]()
        var texts = [String]()
        var status = ""
        var errors = [String]()
        var speech = 0
        let transport = LiveRealtime(onStatus: { status = $0 }, onText: { texts.append($0) }, onAction: {
            actions.append($0)
            if case .scroll = $0 { try? await Task.sleep(for: .seconds(5)) }
            return "Observed test result"
        }, onError: { errors.append($0) }, onSpeechStarted: { speech += 1 }, connect: {
            requests.append($0)
            return socket
        })
        transport.start()
        check(!LiveRealtime.isConfigured && requests.isEmpty && errors.count == 1, "no key declines locally")
        Provider.sampleKey = "test-only"
        Config.model = "bad?audio"
        transport.start()
        check(requests.isEmpty && errors.count == 2, "no query injection")
        Config.model = nil
        transport.start()
        transport.start()
        transport.sendText("before ready")
        transport.sendAudio(Data([0, 0]))
        await wait("setup only") { socket.sent.count == 1 }
        check(!transport.ready && requests.count == 1 && socket.names == ["session.update"], "wait for session update")
        check(requests[0].url?.absoluteString == "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1"
              && requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer test-only", "WebSocket request credentials")
        let session = socket.sent[0]["session"] as! Event
        let audio = session["audio"] as! Event
        let input = audio["input"] as! Event
        let format = input["format"] as! Event, vad = input["turn_detection"] as! Event
        check(format["rate"] as? Int == 24000 && vad["type"] as? String == "server_vad"
              && vad["create_response"] as? Bool == false, "PCM and deliberate VAD responses")
        socket.emit("session.updated")
        await wait("connected") { transport.ready }
        transport.sendText("token=abcdefghijk")
        check(status.contains("Remove credentials"), "recognized credentials stay local")
        let image = Data([255,216,255,9,255,217])
        let next = Data([255,216,255,1,255,217])
        transport.sendImage(image)
        check(transport.lastSentImage == nil, "no image upload from idle observation")
        let pcm = Data(repeating: 9, count: 960)
        transport.sendAudio(pcm)
        await wait("microphone chunk appended") { socket.sent.count == 2 }
        check(socket.sent[1]["audio"] as? String == pcm.base64EncodedString(), "20ms raw PCM preserved")
        socket.emit("input_audio_buffer.speech_started", ["item_id": "speech-A"])
        await wait("speech triggers first frame") { speech == 1 && socket.sent.count == 3 }
        transport.sendImage(image)
        transport.sendImage(next)
        transport.finishAudio()
        transport.finishAudio()
        socket.emit("input_audio_buffer.committed", ["item_id": "speech-A"])
        socket.emit("input_audio_buffer.committed", ["item_id": "speech-A"])
        await wait("committed speech generates one response") { socket.responses.count == 1 }
        check(socket.names == ["session.update","input_audio_buffer.append","conversation.item.create",
                               "input_audio_buffer.append","conversation.item.create","response.create"], "frame order and padded audio once")
        check(transport.lastSentImage == next, "latest frame bound to turn")
        let lastItem = socket.sent[4]["item"] as! Event
        let frame = (lastItem["content"] as! [Event])[0]
        check(frame["image_url"] as? String == "data:image/jpeg;base64," + next.base64EncodedString(), "correct image URL")
        check(socket.sent[3]["audio"] as? String == Data(repeating: 0, count: 24_000).base64EncodedString(), "end of speech through VAD silence")
        socket.created("answer")
        socket.emit("response.output_text.delta", ["response_id": "answer", "delta": "Test"])
        socket.emit("response.output_text.delta", ["response_id": "answer", "delta": "ing"])
        socket.done("answer", [["type": "message", "content": [["type": "output_text", "text": "Testing"]]]])
        await wait("streamed cumulative answer") { texts == ["Test", "Testing"] && status == "Ready" }
        check(UsageStore.usages == [8], "usage recorded with stub")
        let click: Event = ["type": "function_call", "name": "click", "call_id": "first", "status": "completed",
                            "arguments": #"{"x":0.25,"y":0.5,"label":"Sample"}"#]
        transport.sendText("click the sample")
        await wait("typed response requested") { socket.responses.count == 2 }
        socket.created("typed")
        socket.done("typed", [click])
        socket.done("typed", [click])
        await wait("one reviewed action followed by text only") { socket.responses.count == 3 }
        check(actions == [.click(x: 0.25, y: 0.5, label: "Sample")], "exactly one callback")
        check(socket.results.count == 1 && socket.results.first?["call_id"] as? String == "first"
              && socket.responses.last?["tool_choice"] as? String == "none", "tool output and no new action")
        socket.created("followup")
        transport.sendAudio(pcm)
        socket.emit("input_audio_buffer.speech_started", ["item_id": "speech-B"])
        await wait("speech cancels old response") { speech == 2 && socket.names.contains("response.cancel") }
        socket.done("followup", [click])
        transport.interrupt()
        socket.emit("input_audio_buffer.committed", ["item_id": "speech-B"])
        socket.emit("input_audio_buffer.cleared")
        transport.sendText("first turn")
        transport.sendText("override")
        await wait("interruption and replacement") { socket.responses.count == 5 }
        socket.created("stale", number: 3)
        socket.done("stale", [click])
        socket.created("fresh")
        transport.sendImage(image)
        var newerClick = click
        newerClick["call_id"] = "second"
        socket.done("fresh", [newerClick])
        await wait("stale frame refused") { socket.results.count == 2 }
        check(actions.count == 1 && transport.ready, "stale replies cannot run")
        transport.sendText("short navigation")
        await wait("navigation requested") { socket.responses.count == 7 }
        socket.created("nav")
        let scroll: Event = ["type": "function_call", "name": "scroll", "call_id": "third", "arguments": #"{"amount":1}"#]
        socket.done("nav", [scroll])
        await wait("provider dispatches scroll") { actions.count == 2 }
        transport.interrupt()
        await wait("interrupted tool acknowledged") { socket.results.count == 3 }
        check(socket.responses.count == 7 && (socket.results.last?["output"] as? String)?.contains("Interrupted") == true, "no tool replay")
        transport.clearImage()
        check(transport.lastSentImage == nil, "image purged on scope change")
        transport.sendText("new request")
        await wait("request after tool cancellation") { socket.responses.count == 8 }
        socket.created("bad")
        socket.done("bad", [scroll])
        await wait("reused call refused") { socket.closed }
        check(actions.count == 2 && !transport.ready, "duplicate tool IDs terminate")
        socket = Fixture()
        transport.start()
        socket.emit("session.updated")
        await wait("fresh connection") { transport.ready && socket.sent.count == 1 }
        socket.emit("error", ["error":["message":"private", "code":"invalid_api_key"]])
        await wait("generic privacy-safe API error") { socket.closed && errors.last?.contains("private") == false }
        socket = Fixture()
        transport.start()
        socket.emit("session.updated")
        await wait("final reconnection") { transport.ready }
        transport.sendImage(image)
        transport.sendText("paused view")
        transport.clearImage()
        await wait("clear cancels the pending request") { socket.names.contains("response.cancel") }
        check(transport.lastSentImage == nil && socket.names.filter({ $0 == "conversation.item.create" }).count == 1,
              "queued image revoked on scope change")
        transport.sendAudio(pcm)
        transport.finishAudio()
        transport.interrupt()
        await wait("interruption clears buffered speech") { socket.names.contains("input_audio_buffer.clear") }
        check(!socket.names.contains("input_audio_buffer.append"), "unsent audio and silence are revoked on interruption")
        socket.emit("input_audio_buffer.cleared")
        transport.sendText("empty")
        await wait("empty answer request") { socket.responses.count == 2 }
        socket.created("no-text")
        socket.done("no-text", [])
        await wait("recoverable empty answer") { status.contains("No text") && !transport.busy }
        transport.sendAudio(Data([1]))
        check(!transport.ready && socket.closed, "reject malformed PCM")
        transport.close()
        print("PASS: \(checks) offline OpenAI Realtime checks")
    }
}
