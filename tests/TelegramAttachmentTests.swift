// Production Telegram routing and transport, with app execution and the Bot API isolated.
import AppKit

enum Config {
    static var overrides: [String: String] = [:]
    static func value(_ key: String) -> String? { key == "TELEGRAM_BOT_TOKEN" ? "test-token" : key == "TELEGRAM_CHAT_ID" ? "42" : overrides[key] }
    static func write(_ values: [String: String]) throws {}
}
enum Secrets { static func mask(_ text: String) -> String { text.replacingOccurrences(of: "PRIVATE-TEST", with: "[private]") } }
struct ResultCard: Equatable {
    struct Item: Equatable { var title: String; var subtitle: String?; var detail: String? = nil; var link: String? }
    var title = "Result"
    var text: String? = nil
    var items: [Item] = []
    var plain: String { ([title] + [text].compactMap { $0 } + items.map { [$0.title, $0.subtitle, $0.detail, $0.link].compactMap { $0 }.joined(separator: " — ") }).joined(separator: "\n") }
}
enum Background { static func choice(_ text: inout String) -> Bool? { ExecutionMode.choice(&text) } }
struct Workflow { var name: String }
@MainActor final class Workflows { static let shared = Workflows(); var all: [Workflow] = [] }
@MainActor final class Agent {
    struct Question { var text: String; var sensitive = false; var localOnly = false }
    struct Step { enum State { case running, ok, failed, info }; var text: String; var state: State = .ok }
    var store: TaskStore!
    var taskRecordID: UUID?
    var imageOutputRequirement: Int?
    var outputFiles: [URL] = []
    var isRunning = false
    var question: Question?
    var steps: [Step] = []
    var narration = ""
    var answer = ""
    var telegramPageURL: String?
    var screenshot: Data?
    var captures = 0
    var reveals = 0
    var continuation: String?
    var targetApp: NSRunningApplication?
    var selectedText: String?
    var copied: String?
    var annotation: String?
    var selectedFiles: [URL] = []
    var submitted: [String] = []
    var modes: [Bool] = []
    var notes: [String] = []
    var answers: [String] = []
    var onFinish: ((String, Bool) -> Void)?
    func submit(_ text: String, background: Bool, taskID: UUID? = nil) {
        taskRecordID = taskID; submitted.append(text); modes.append(background); isRunning = true
    }
    func addContext(_ text: String) { notes.append(text) }
    func answer(_ text: String) { answers.append(text); question = nil }
    func complete(_ text: String = "Finished", ok: Bool = true) {
        answer = text; isRunning = false; store.finish(taskRecordID, ok: ok, answer: text); onFinish?(text, ok)
    }
    func cancel() { complete("Stopped", ok: false) }
    func telegramScreenshot() async -> Data? { captures += 1; return screenshot }
    /// The view captured as the run finished (before its task tab was released); nil = none taken.
    var finalShot: Data?
    var finalReads = 0
    var hangFinal = false
    func finalScreenshot(for taskID: UUID?) async -> Data? { finalReads += 1; if hangFinal { try? await Task.sleep(nanoseconds: 60_000_000_000) }; return taskID == taskRecordID ? finalShot : nil }
    func revealTelegramTarget() async { reveals += 1 }
    static func writeLog(_ text: String) {}
}
final class TelegramAPI: URLProtocol {
    static let lock = NSLock()
    static var requests: [(String, [String: Any])] = []
    static var rawRequests: [(String, Data)] = []
    static var nextMessage = 100
    static var failPhotos = false
    /// Seconds to hold the response to the next call of a method after recording it (a slow network / CI runner).
    static var slowNext: [String: Double] = [:]
    static var rateLimited = 0
    static var limitedHits = 0
    /// Text fields of a multipart upload; JSON fields (reply_markup, media) decoded; files recorded as "_file_<name>".
    static func multipart(_ data: Data, boundary: String) -> [String: Any] {
        var fields: [String: Any] = [:]
        let separator = Data(("--" + boundary).utf8)
        var parts: [Data] = [], rest = data[...]
        while let range = rest.range(of: separator) {
            let part = rest[..<range.lowerBound]; if !part.isEmpty { parts.append(Data(part)) }
            rest = rest[range.upperBound...]
        }
        for part in parts {
            guard let split = part.range(of: Data("\r\n\r\n".utf8)), let header = String(data: part[..<split.lowerBound], encoding: .utf8),
                  let name = header.firstMatch(of: /name="([^"]+)"/)?.1 else { continue }
            var value = part[split.upperBound...]
            if value.suffix(2) == Data("\r\n".utf8) { value = value.dropLast(2) }
            if header.contains("filename=") { fields["_file_" + name] = Data(value); continue }
            let text = String(data: Data(value), encoding: .utf8) ?? ""
            if ["reply_markup", "media"].contains(String(name)), let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) { fields[String(name)] = json }
            else { fields[String(name)] = text }
        }
        return fields
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let method = request.url!.lastPathComponent
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096), result = Data()
            while stream.hasBytesAvailable { let n = stream.read(&bytes, maxLength: bytes.count); if n <= 0 { break }; result.append(contentsOf: bytes.prefix(n)) }
            data = result
        }
        var body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        if let type = request.value(forHTTPHeaderField: "Content-Type"), type.hasPrefix("multipart/form-data; boundary="), let data {
            body = Self.multipart(data, boundary: String(type.dropFirst("multipart/form-data; boundary=".count)))
        }
        if Self.lock.withLock({ () -> Bool in
            guard Self.rateLimited > 0, method == "sendMessage" else { return false }
            Self.rateLimited -= 1; Self.limitedHits += 1; return true
        }) {
            let payload = try! JSONSerialization.data(withJSONObject: ["ok": false, "error_code": 429, "description": "Too Many Requests: retry after 1", "parameters": ["retry_after": 1]])
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload); client?.urlProtocolDidFinishLoading(self); return
        }
        let id = Self.lock.withLock { () -> Int in
            Self.nextMessage += 1
            var recorded = body; recorded["_responseMessageID"] = body["message_id"] as? Int ?? Self.nextMessage
            Self.requests.append((method, recorded)); Self.rawRequests.append((method, data ?? Data()))
            return Self.nextMessage
        }
        if let delay = Self.lock.withLock({ Self.slowNext.removeValue(forKey: method) }) { Thread.sleep(forTimeInterval: delay) }
        let payload: Data; var status = 200
        if method == "getFile" {
            let file = body["file_id"] as! String
            payload = try! JSONSerialization.data(withJSONObject: ["ok": true, "result": ["file_path": "files/\(file).jpg", "file_size": 4]])
        } else if request.url!.path.contains("/file/") {
            payload = Data("file".utf8); if method == "broken.jpg" { status = 500 }
        } else if method == "sendPhoto", Self.lock.withLock({ Self.failPhotos }) { payload = Data("{\"ok\":false}".utf8) }
        else { payload = try! JSONSerialization.data(withJSONObject: ["ok": true, "result": ["message_id": body["message_id"] as? Int ?? id, "chat": ["id": 42]] as [String: Any]]) }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
    static func bodies(_ method: String) -> [[String: Any]] { lock.withLock { requests.filter { $0.0 == method }.map { $0.1 } } }
    static func texts(_ method: String) -> [String] { bodies(method).compactMap { ($0["text"] ?? $0["caption"]) as? String } }
    /// Messages that appear in the chat (texts and photo captions), in order.
    static func texts() -> [String] {
        lock.withLock { requests.filter { ["sendMessage", "sendPhoto"].contains($0.0) }.compactMap { ($0.1["text"] ?? $0.1["caption"]) as? String } }
    }
    /// Every version of every live card edit.
    static func cards() -> [String] {
        lock.withLock { requests.compactMap { method, body -> String? in
            switch method {
            case "editMessageText": return body["text"] as? String
            case "editMessageCaption": return body["caption"] as? String
            case "editMessageMedia": return (body["media"] as? [String: Any])?["caption"] as? String
            default: return nil
            }
        } }
    }
    static func toasts() -> [String] { bodies("answerCallbackQuery").compactMap { $0["text"] as? String } }
    private static func buttons(_ body: [String: Any]) -> [[String: String]] {
        let markup = body["reply_markup"] as? [String: Any]
        let rows = markup?["inline_keyboard"] as? [[[String: String]]] ?? []
        return rows.flatMap { $0 }
    }
    /// Newest button whose label is `title` or ends with it ("⏸ Pause", "2. No").
    static func option(_ title: String) -> String? {
        lock.withLock { requests.map(\.1) }.reversed().compactMap { body in
            buttons(body).first { $0["text"] == title || $0["text"]?.hasSuffix(" " + title) == true }?["callback_data"]
        }.first
    }
    static func control(_ shortID: String, _ action: CardAction) -> String? {
        lock.withLock { requests.map(\.1) }.reversed().lazy.flatMap(buttons).compactMap { $0["callback_data"] }
            .first { $0.hasPrefix("c:" + shortID + ".") && $0.hasSuffix(":" + action.rawValue) }
    }
    static func buttonMessage(_ data: String) -> Int? {
        lock.withLock { requests.map(\.1) }.reversed()
            .first { body in buttons(body).contains { $0["callback_data"] == data } }?["_responseMessageID"] as? Int
    }
}
@main struct TelegramTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("clinqy-telegram-tests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [TelegramAPI.self]
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        func bridge(captureTimeout: Double = 8, storeFile: URL? = nil) -> (Telegram, Agent, TaskStore) {
            let store = TaskStore(file: storeFile ?? root.appendingPathComponent(UUID().uuidString + ".json"))
            let bot = Telegram(session: session, downloadDirectory: root, store: store, cardInterval: 0.05, tickInterval: 3600, captureTimeout: captureTimeout)
            bot.fileDesk = RemoteFileDesk(file: root.appendingPathComponent(UUID().uuidString + ".sqlite"))
            let worker = Agent(); worker.store = store; bot.agent = worker
            worker.onFinish = { [weak bot, weak worker] text, ok in if let worker { bot?.finished(answer: text, ok: ok, result: nil, from: worker) } }
            return (bot, worker, store)
        }
        func message(_ text: String = "", extra: [String: Any] = [:], chat: Int = 42) -> [String: Any] {
            ["chat": ["id": chat, "type": "private"], "from": ["id": chat, "is_bot": false] as [String: Any], "text": text].merging(extra) { _, new in new }
        }
        func doc(_ id: String, name: String = "report.pdf", size: Int = 4) -> [String: Any] { ["document": ["file_id": id, "file_name": name, "file_size": size]] }
        func tap(_ bot: Telegram, _ data: String, chat: Int = 42, messageID: Int? = nil) {
            bot.handleTap(["id": UUID().uuidString, "from": ["id": chat, "is_bot": false] as [String: Any],
                           "message": message(extra: ["message_id": messageID ?? TelegramAPI.buttonMessage(data) ?? 1], chat: chat),
                           "data": data])
        }
        func wait(_ check: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline { if check() { return }; try await Task.sleep(for: .milliseconds(10)) }
            if check() { return }
            fatalError("Timed out waiting for Telegram")
        }
        func settle() async throws { try await Task.sleep(for: .milliseconds(250)) }
        func check(_ test: @autoclosure () -> Bool, _ label: String) { precondition(test(), label); print("PASS \(label)") }

        do {
            let (bot, worker, store) = bridge()
            var captures = [String]()
            bot.captureNote = { text, _ in captures.append(text); return true }
            bot.handle(message("/note New idea", extra: ["message_id": 80]))
            bot.handle(message("/note New idea", extra: ["message_id": 80]))
            bot.handle(message("/note Forward", extra: ["message_id": 81, "forward_origin": ["type": "user"]]))
            bot.handle(message("/note", extra: ["message_id": 82]))
            bot.handle(message("/note From elsewhere", extra: ["message_id": 83], chat: 77))
            check(captures == ["New idea"] && store.records.isEmpty && !worker.isRunning, "capture owned notes exactly once without starting a task")
            bot.handle(message("/typo do not run", extra: ["message_id": 85]))
            bot.handle(message("/pair invalid", extra: ["message_id": 86]))
            bot.handle(message("/note@mybot Another idea", extra: ["message_id": 87]))
            try await settle()
            check(captures.last == "Another idea" && store.records.isEmpty && !worker.isRunning, "qualified note, unknown command and stale pairing cannot trigger a task")
            bot.setAccess(.files)
            bot.handle(message("/note Not allowed", extra: ["message_id": 84, "date": Int(Date().timeIntervalSince1970) + 5]))
            check(captures == ["New idea", "Another idea"], "Files only blocks phone notes")
            bot.setAccess(.paused)
        }

        do {
            let (bot, _, store) = bridge()
            let code = bot.pairLink().code
            bot.handle(message("/pair " + code, extra: ["forward_origin": ["type": "user"]]))
            bot.handle(message("/pair " + code, extra: ["from": ["id": 43, "is_bot": false] as [String: Any]]))
            check(bot.pairingUntil != nil, "foreign and forwarded pairing attempts ignored")
            for _ in 0..<5 { bot.handle(message("/pair " + (code == "000000" ? "000001" : "000000"))) }
            check(bot.pairingUntil == nil && bot.setupIssue != nil, "close pairing after five invalid codes")
            bot.handle(message("/start " + code))
            check(store.records.isEmpty, "expired codes cannot start tasks")
            _ = bot.pairLink()
            bot.cancelPairing()
            check(bot.pairingUntil == nil, "Mac can revoke a pairing code")
        }

        do {
            let (bot, worker, store) = bridge()
            var requests: [TelegramTextRequest] = []
            bot.answerText = { request, files in
                requests.append(request)
                if request.prompt == "slow" { try await Task.sleep(for: .seconds(10)) }
                return "Answer to " + request.prompt
            }
            bot.handle(message("/ask send this report"))
            try await wait { TelegramAPI.texts().contains { $0.contains("Ask · text only") } }
            bot.handle(message("/draft@mybot reply to Pat"))
            try await wait { TelegramAPI.texts().contains { $0.contains("Draft · text only") } }
            let reference: [String: Any] = ["from": ["is_bot": true], "text": "Draft · text only\n\nSample draft"]
            bot.handle(message("send it now", extra: ["reply_to_message": reference]))
            try await wait { TelegramAPI.texts().contains { $0.contains("Answer to send it now") } }
            bot.handle(message("How would I share this document?"))
            try await wait { TelegramAPI.texts().contains { $0.contains("Guide · text only") } }
            check(requests.map(\.mode) == [.ask, .draft, .draft, .guide] && requests[2].reference?.contains("Sample draft") == true, "phone reply mode and quoted follow-up")
            check(worker.submitted.isEmpty && store.records.isEmpty, "asking and drafting never start desktop tasks")
            bot.handle(message("/guide slow"))
            try await wait { requests.count == 5 }
            bot.handle(message("/stop reply"))
            try await wait { TelegramAPI.texts().contains("Stopped writing.") }
            check(!TelegramAPI.texts().contains { $0.contains("Answer to slow") }, "cancel a text reply without task control")
        }
        // The user's exact failure: trailing normal mode must override every global background setting.
        for text in ["Apply to this Luma use normal mode clinqy", "normal mode: open Cursor", "use normal mode open Calculator", "foreground: open Arc", "use foreground: open the browser", "use the browser in foreground mode", "open the browser in the foreground", "apply to this, not in the background"] {
            var value = text; check(ExecutionMode.choice(&value) == false, "explicit Normal routing: \(text)")
        }
        do {
            var text = "Open Notes and never switch to foreground mode"
            let mode = ExecutionMode.parse(&text)
            check(mode.background == true && mode.foregroundForbidden && text == "Open Notes",
                  "background preference and foreground prohibition are distinct")
            text = "In the background: open Notes"
            check(!ExecutionMode.parse(&text).foregroundForbidden, "background preference permits a later explicit switch")
            text = "Type \"never use foreground\" into Notes"
            check(!ExecutionMode.parse(&text).foregroundForbidden, "quoted text never creates a mode restriction")
        }
        for text in ["in the background: open https://example.com", "read the file in background mode"] { var value = text; check(ExecutionMode.choice(&value) == true, "explicit Background routing") }
        check(ExecutionMode.usesBrowserExtension(extensionPreferred: false, useExistingBrowserProfile: true),
              "an existing browser target uses its signed-in profile even with the headless preference")
        check(!ExecutionMode.usesBrowserExtension(extensionPreferred: false, useExistingBrowserProfile: false),
              "ordinary browser tasks keep the configured private-worker preference")
        check(ExecutionMode.usesBrowserExtension(extensionPreferred: true, useExistingBrowserProfile: false),
              "ordinary browser tasks still follow the extension preference")
        for text in ["change the background color", "blur the people in the background", "type \"use normal mode\"", "calculate the normal mode of a distribution"] { var value = text; check(ExecutionMode.choice(&value) == nil, "task content is not execution mode: \(text)") }
        check(!Telegram.isBrowserJob("msg mom hi on whatsapp"), "Telegram msg on whatsapp takes the native path")
        check(!Telegram.isBrowserJob("in WhatsApp, send mom the youtube link"), "Telegram WhatsApp target is never a browser job")
        check(Telegram.isBrowserJob("in the background: open https://example.com in chrome"), "Telegram browser task is a browser job")
        // Live report C2: a negative foreground constraint must not select foreground, and the leading prefix wins.
        do {
            var value = "in the background: In TextEdit, type hello world and make it bold. Never switch to foreground mode."
            check(ExecutionMode.choice(&value) == true, "negative foreground keeps explicit background")
            check(value == "In TextEdit, type hello world and make it bold.", "constraint removed whole, request readable: \(value)")
        }
        for text in ["open Notes, never switch to foreground mode", "don't use foreground, open Notes", "open Notes without foreground", "open Notes and do not run it in the foreground"] {
            var value = text; check(ExecutionMode.choice(&value) == true, "negative foreground is not foreground: \(text)")
            check(value == "open Notes", "negative foreground removed cleanly: \(text) -> \(value)")
        }
        for text in ["in the background: open Notes and keep it in the foreground", "in the background: open Notes, not in the background"] {
            var value = text; check(ExecutionMode.choice(&value) == true, "leading background prefix wins: \(text)")
        }
        for text in ["open Notes, don't run in the background", "don't run it in the background: open Notes"] {
            var value = text; check(ExecutionMode.choice(&value) == false, "negative background still selects foreground: \(text)")
        }
        do { var value = "type \"never use foreground\" into Notes"; check(ExecutionMode.choice(&value) == nil, "quoted negative foreground is text") }

        let (mode, modeWorker, _) = bridge()
        mode.handle(message("open Calculator")); try await wait { modeWorker.submitted.count == 1 }
        check(modeWorker.modes == [true], "a Telegram task without a mode starts in the background")
        check(!TelegramAPI.texts().contains { $0.contains("Where should I run this?") }, "no mode-choice gate before Telegram tasks")
        modeWorker.complete()

        let (explicit, explicitWorker, _) = bridge()
        explicit.handle(message("Apply to https://example.com use normal mode clinqy")); try await wait { explicitWorker.submitted.count == 1 }
        check(explicitWorker.modes == [false], "normal mode in original user example starts foreground directly")
        explicitWorker.complete()

        let (photo, photoWorker, _) = bridge()
        photo.handle(message("foreground: use this image", extra: ["photo": [["file_id": "small", "width": 10, "height": 10], ["file_id": "large", "width": 100, "height": 100]]]))
        try await wait { photoWorker.submitted.count == 1 }
        check(TelegramAPI.bodies("getFile").compactMap { $0["file_id"] as? String } == ["large"], "largest photo downloaded only once")
        check(photoWorker.selectedFiles.count == 1 && photoWorker.submitted[0].contains(photoWorker.selectedFiles[0].path), "attachment exact local path reaches task")
        let photoBytes = try Data(contentsOf: photoWorker.selectedFiles[0])
        check(photoBytes == Data("file".utf8), "actual downloaded bytes preserved")
        photoWorker.complete()

        let (staged, stagedWorker, _) = bridge()
        staged.handle(message(extra: doc("staged", name: "../../invoice.pdf")))
        try await wait { TelegramAPI.texts().contains { $0.contains("What should I do") } }
        check(stagedWorker.submitted.isEmpty, "file without caption waits")
        staged.handle(message("foreground: read this file")); try await wait { stagedWorker.submitted.count == 1 }
        check(stagedWorker.selectedFiles[0].lastPathComponent == "invoice.pdf", "staged attachments retain sanitized filename")
        stagedWorker.complete()

        let (album, albumWorker, _) = bridge()
        album.handle(message("foreground: merge these", extra: doc("album-a").merging(["media_group_id": "group"]) { _, v in v }))
        album.handle(message(extra: doc("album-b").merging(["media_group_id": "group"]) { _, v in v }))
        try await wait { albumWorker.submitted.count == 1 }
        check(albumWorker.selectedFiles.count == 2, "album starts one task with every attachment")
        albumWorker.complete()

        let (bad, badWorker, _) = bridge()
        let filesBefore = TelegramAPI.bodies("getFile").count
        bad.handle(message("foreground: read this", extra: doc("oversized", size: 21 * 1024 * 1024)))
        try await wait { TelegramAPI.texts().contains { $0.contains("exceeds Telegram") } }
        check(badWorker.submitted.isEmpty && TelegramAPI.bodies("getFile").count == filesBefore, "oversized attachments never start a task")
        bad.handle(message("foreground: read this", extra: doc("broken")))
        try await wait { TelegramAPI.texts().contains { $0.contains("file download failed") } }
        check(badWorker.submitted.isEmpty, "partial attachment failures never execute captions")
        bad.handle(message("foreground: read this", extra: doc("stranger"), chat: 99)); try await settle()
        check(!TelegramAPI.bodies("getFile").contains { $0["file_id"] as? String == "stranger" }, "unpaired chats cannot access app")

        do {
            let (bot, worker, store) = bridge()
            let origin: [String: Any] = ["forward_origin": ["type": "channel"]]
            let forwardedFile = message(extra: doc("forwarded").merging(origin) { _, new in new }
                .merging(["caption": "/new Send the forwarded file", "message_id": 1700]) { _, new in new })
            let before = TelegramAPI.bodies("getFile").count
            bot.handle(message("foreground: Send the forwarded text", extra: origin))
            bot.handle(forwardedFile)
            try await wait { TelegramAPI.texts().contains { $0.contains("Reply to the forwarded file") } }
            check(store.records.isEmpty && TelegramAPI.bodies("getFile").count == before, "forwarded instructions and captions never execute or stage files")
            bot.handle(message("foreground: Summarize this attachment", extra: ["reply_to_message": forwardedFile]))
            try await wait { worker.submitted.count == 1 }
            check(worker.selectedFiles.count == 1 && worker.submitted[0].contains("Summarize this attachment")
                  && !worker.submitted[0].contains("Send the forwarded file"), "direct reply uses a forwarded attachment as data")
            worker.complete()
        }

        let (conversation, worker, store) = bridge()
        conversation.handle(message("foreground: fill the sample form")); try await wait { worker.submitted.count == 1 }
        worker.narration = "Filling contact details"; store.update(worker.taskRecordID, completedSteps: 2)
        worker.question = .init(text: "Which location?"); store.update(worker.taskRecordID, state: .waiting)
        conversation.ask("Which location?", options: ["Delhi", "Mumbai"], sensitive: false, from: worker)
        await conversation.waitForDelivery()
        try await wait { TelegramAPI.option("Delhi") != nil }
        let oldQuestion = TelegramAPI.option("Delhi")!
        let oldQuestionMessage = TelegramAPI.bodies("sendMessage").last { ($0["text"] as? String)?.contains("Which location?") == true }!["_responseMessageID"] as! Int
        conversation.handle(message("how far along?")); try await wait { TelegramAPI.texts().contains { $0.contains("step 2") && $0.contains("Waiting for you") } }
        check(worker.answers.isEmpty && worker.notes.isEmpty, "status commands cannot answer a question")
        conversation.handle(message("How can I do it?")); try await wait { TelegramAPI.texts().contains { $0.contains("is still waiting") } }
        check(worker.answers.isEmpty && worker.question != nil, "help request keeps handoff paused")
        tap(conversation, TelegramAPI.option("Open on Mac")!); try await wait { worker.reveals == 1 }
        check(worker.answers.isEmpty, "Open task reveals only the task without answering")
        tap(conversation, oldQuestion); check(worker.answers == ["Delhi"], "question option answers exact worker")
        worker.question = .init(text: "Which role?")
        conversation.ask("Which role?", options: ["Engineer"], sensitive: false, from: worker)
        tap(conversation, oldQuestion); tap(conversation, oldQuestion, chat: 99)
        conversation.handle(message("Mumbai", extra: ["reply_to_message": ["message_id": oldQuestionMessage]]))
        try await wait { TelegramAPI.texts().contains { $0.contains("That question has ended") } }
        check(worker.answers == ["Delhi"], "stale and unpaired callbacks cannot answer a later question")
        worker.screenshot = Data("test-image".utf8)
        let capturesBefore = worker.captures, photosBeforeShot = TelegramAPI.bodies("sendPhoto").count
        conversation.handle(message("/screenshot")); try await wait { TelegramAPI.bodies("sendPhoto").count == photosBeforeShot + 1 }
        check(worker.captures == capturesBefore + 1 && worker.answers.count == 1, "screenshot targets requested worker and preserves pending question")
        worker.question = .init(text: "Secret internal password prompt", sensitive: true)
        conversation.ask(worker.question!.text, options: [], sensitive: true, from: worker)
        conversation.handle(message("/screenshot")); conversation.handle(message("/status")); conversation.handle(message("secret answer"))
        try await wait { TelegramAPI.texts().contains { $0.contains("screenshots are paused") } }
        check(worker.captures == capturesBefore + 1 && worker.answers.count == 1 && !TelegramAPI.texts().contains { $0.contains("Secret internal password prompt") }, "private questions block remote answers and screenshots")
        worker.question = .init(text: "Private connection approval details", localOnly: true)
        let privateNotices = TelegramAPI.texts().filter { $0.contains("That one's private") }.count
        conversation.handle(message("Allow connection request"))
        try await wait { TelegramAPI.texts().filter { $0.contains("That one's private") }.count > privateNotices }
        check(worker.answers == ["Delhi"] && !TelegramAPI.texts().contains { $0.contains("Private connection approval details") },
              "local-only connection approval never accepts Telegram answers")
        worker.question = nil
        let review = ResultCard(title: "Form review", text: "Check the actual answers", items: (0..<25).map { .init(title: "Field \($0)", subtitle: String(repeating: "value ", count: 60), detail: "detail \($0)", link: nil) })
        let beforePresent = TelegramAPI.texts().count
        conversation.present(review, from: worker); try await settle()
        check(TelegramAPI.texts().count == beforePresent, "intermediate output does not create unsolicited review spam")
        worker.question = .init(text: "Please review these answers. Submit or edit?")
        conversation.ask(worker.question!.text, options: ["Submit", "Edit"], sensitive: false, requiresReply: true, from: worker)
        await conversation.waitForDelivery()
        try await wait { TelegramAPI.texts().contains { $0.contains("Field 24") } }
        check(TelegramAPI.texts().contains { $0.contains("detail 24") }, "submission review preserves all fields across chunks")
        try await wait { TelegramAPI.option("Submit") != nil }
        let approval = TelegramAPI.option("Submit")!
        let approvalMessage = TelegramAPI.buttonMessage(approval)!
        try await settle()
        conversation.handle(message("Yes"))
        tap(conversation, approval, messageID: approvalMessage + 1)
        try await wait { TelegramAPI.texts().contains { $0.contains("Reply with text to the exact question") } }
        check(worker.answers == ["Delhi"], "bare text and a button copied to another message cannot approve a form")
        conversation.handle(message("Submit", extra: ["reply_to_message": ["message_id": approvalMessage]]))
        try await wait { worker.answers == ["Delhi", "Submit"] }
        tap(conversation, approval)
        check(worker.answers == ["Delhi", "Submit"], "reply to the review consumes approval before a later button tap")
        let unicode = String(repeating: "👩🏽‍💻", count: 1000), chunks = Telegram.chunks(String(repeating: "👩🏽‍💻", count: 1000))
        check(chunks.joined() == unicode && chunks.allSatisfy { $0.utf16.count <= 3800 }, "message chunking preserves Unicode and Telegram limits")
        worker.question = nil
        let beforeFinish = TelegramAPI.texts().count, photosBefore = TelegramAPI.bodies("sendPhoto").count
        worker.complete("Filled, not submitted")
        conversation.finished(answer: "Filled, not submitted", ok: true, result: review, from: worker)
        try await wait { TelegramAPI.cards().contains { $0.contains("✅ <b>Done</b>") && $0.contains("Filled, not submitted") } }
        try await wait { TelegramAPI.texts().count == beforeFinish + 1 }
        try await settle()
        check(TelegramAPI.texts().dropFirst(beforeFinish).filter { $0.contains("Filled, not submitted") }.count == 1 && TelegramAPI.texts().count == beforeFinish + 1, "completion: one silent card edit plus one notifying result message")
        check(TelegramAPI.bodies("sendPhoto").count == photosBefore + 1 && (TelegramAPI.bodies("sendPhoto").last?["caption"] as? String)?.hasPrefix("✅ <b>Done</b>") == true, "a card with a thumbnail ends with the final view in the result")
        conversation.handle(message("/result")); try await wait { TelegramAPI.texts().dropFirst(beforeFinish).contains { $0.contains("Field 24") } }
        check(TelegramAPI.texts().dropFirst(beforeFinish).contains { $0.contains("Filled, not submitted") }, "on-demand full result includes status and all answers")

        // Concurrent sessions: browser jobs do not occupy desktop and do not share questions/results.
        let (parallel, desktop, parallelStore) = bridge()
        var browsers: [Agent] = []
        parallel.submitBrowserTask = { [weak parallel] request, files, id in
            guard let parallel else { return false }
            let browser = Agent(); browser.store = parallelStore; browser.selectedFiles = files
            guard parallelStore.start(id) else { return false }
            browsers.append(browser); parallel.attach(browser, taskID: id)
            browser.onFinish = { [weak parallel, weak browser] text, ok in if let browser { parallel?.finished(answer: text, ok: ok, result: nil, from: browser) } }
            browser.submit(request, background: true, taskID: id); return true
        }
        parallel.handle(message("background: read https://example.com/first")); try await wait { browsers.count == 1 }
        parallel.handle(message("background: read https://example.com/second")); try await wait { browsers.count == 2 }
        parallel.handle(message("foreground: open Calculator")); try await wait { desktop.submitted.count == 1 }
        check(browsers.allSatisfy(\.isRunning) && desktop.isRunning && desktop.notes.isEmpty, "two browser tasks and one desktop task stay independent")
        // A progress notice for the first task must never act on the more recently selected desktop task.
        let watched = browsers[0].taskRecordID!
        let watchedShort = String(watched.uuidString.prefix(8)).lowercased()
        parallel.handle(message("/watch " + watchedShort, extra: ["message_id": 12345]))
        func noticeID(_ prefix: String) -> Int? {
            TelegramAPI.bodies("sendMessage").last { ($0["text"] as? String)?.hasPrefix(prefix + " #" + watchedShort) == true }?["_responseMessageID"] as? Int
        }
        try await wait { noticeID("Watching") != nil }
        parallelStore.update(watched, completedSteps: 7)
        parallel.refreshCards()
        try await wait { noticeID("Progress") != nil }
        try await settle()
        let beforeRequests = browsers.map(\.captures)
        let beforeDesktop = desktop.captures
        for prefix in ["Watching", "Progress"] {
            let notice = ["reply_to_message": ["message_id": noticeID(prefix)!]]
            parallel.handle(message("/screenshot", extra: notice))
            try await settle()
        }
        check(browsers[0].captures == beforeRequests[0] + 2 && desktop.captures == beforeDesktop && browsers[1].captures == beforeRequests[1],
              "replies to watch confirmation and notice target just the watched task")
        let unrecognized = ["reply_to_message": ["message_id": -71]]
        for command in ["/pause", "/screenshot", "/open", "/stop", "pause", "stop"] {
            parallel.handle(message(command, extra: unrecognized))
        }
        try await settle()
        check(desktop.isRunning && desktop.captures == beforeDesktop && desktop.reveals == 0 &&
              !RunSupervisor.shared.state(desktop.taskRecordID!).isPaused && desktop.notes.isEmpty &&
              browsers.allSatisfy(\.isRunning), "unknown replies cannot control the selected task")
        let wrongCard = ["reply_to_message": ["message_id": noticeID("Progress")!]]
        parallel.handle(message("/stop " + String(desktop.taskRecordID!.uuidString.prefix(8)), extra: wrongCard))
        check(desktop.isRunning && browsers[0].isRunning, "reply and explicit ID cannot disagree about the stop target")
        parallel.handle(message("/watch off", extra: ["message_id": 12346, "reply_to_message": ["message_id": noticeID("Progress")!]]))
        try await wait { TelegramAPI.texts().contains { $0.contains("Progress notices off for #" + watchedShort) } }
        parallel.handle(message("foreground: open TextEdit")); try await wait { parallelStore.queued.count == 1 }
        check(desktop.notes.isEmpty && desktop.submitted.count == 1, "new desktop task queues rather than steering current task")
        desktop.complete("Calculator is open"); try await wait { desktop.submitted.count == 2 }
        check(desktop.submitted[1].contains("TextEdit"), "desktop queue starts when its own controller is free")
        for (index, browser) in browsers.enumerated() {
            browser.question = .init(text: "Question \(index)")
            parallel.ask("Question \(index)", options: ["Answer \(index)"], sensitive: false, from: browser)
        }
        try await wait { TelegramAPI.option("Answer 1") != nil }
        parallel.handle(message("yes", extra: wrongCard))
        try await settle()
        check(browsers.allSatisfy { $0.answers.isEmpty }, "a progress notice cannot act as an approval prompt")
        parallel.handle(message("yes")); try await wait { TelegramAPI.texts().contains { $0.contains("More than one task") } }
        check(browsers.allSatisfy { $0.answers.isEmpty }, "ambiguous plain answer cannot reach a random parallel task")
        await parallel.waitForDelivery()
        tap(parallel, TelegramAPI.option("Answer 0")!); check(browsers[0].answers == ["Answer 0"] && browsers[1].answers.isEmpty, "parallel question buttons are task-scoped")
        // A second URL while a question waits is another request, never its answer.
        parallel.handle(message("background: read https://example.com/third")); try await wait { browsers.count == 3 }
        check(browsers[1].answers.isEmpty && browsers[1].notes.isEmpty, "new URL during a question becomes an independent task")
        let stoppedID = browsers[1].taskRecordID!.uuidString.prefix(8)
        parallel.handle(message("/stop \(stoppedID)")); try await wait { !browsers[1].isRunning }
        check(browsers[0].isRunning && browsers[2].isRunning && desktop.isRunning, "stop cancels only its Telegram task")
        let captureCount = desktop.captures
        parallel.handle(message("/screenshot \(String(store.records.first!.id.uuidString.prefix(8)))")); try await settle()
        check(desktop.captures == captureCount, "foreign task IDs cannot capture another controller")
        parallel.handle(message("/stop all")); try await wait { !desktop.isRunning && browsers.allSatisfy { !$0.isRunning } }
        let (foreign, macWorker, _) = bridge(); macWorker.isRunning = true
        foreign.handle(message("/stop")); try await settle(); check(macWorker.isRunning, "Telegram stop never cancels unrelated Mac work")

        // Repeated Telegram delivery, restart review, and no accidental foreground slot reservation.
        let replayFile = root.appendingPathComponent("telegram-replay.sqlite")
        let (repeatBot, repeatWorker, repeatStore) = bridge(storeFile: replayFile)
        let repeated = message("foreground: open Calculator", extra: ["message_id": 777])
        repeatBot.handle(repeated); try await wait { repeatWorker.submitted.count == 1 }
        repeatWorker.complete("Calculator opened")
        repeatBot.handle(repeated); try await settle()
        check(repeatWorker.submitted.count == 1, "duplicate Telegram delivery cannot execute the task twice")
        let (reopenedBot, reopenedWorker, reopenedStore) = bridge(storeFile: replayFile)
        reopenedBot.handle(repeated)
        try await settle()
        check(reopenedWorker.submitted.isEmpty && reopenedStore.records.map(\.id) == repeatStore.records.map(\.id)
              && reopenedStore.records.first?.dispatchKey?.hasPrefix("telegram:") == true,
              "replayed message cannot execute twice after restarting the bridge")
        reopenedBot.handle(message("foreground: open Calculator", extra: ["message_id": 778]))
        try await wait { reopenedWorker.submitted.count == 1 }
        check(reopenedStore.records.count == 2, "a fresh Telegram message can intentionally repeat a task")
        reopenedWorker.complete()

        let (restoredBot, restoredWorker, restoredStore) = bridge()
        let saved = restoredStore.enqueue("open Calculator", source: .telegram, background: false, conversationID: 42)!
        restoredWorker.isRunning = true
        restoredBot.startQueued(saved, reviewed: true)
        check(restoredWorker.submitted.isEmpty && restoredStore.record(saved)?.state == .queued, "reviewed queued request never reserves a busy desktop slot")
        restoredWorker.isRunning = false
        restoredBot.finished(answer: "Other task done", ok: true, result: nil, from: restoredWorker)
        try await wait { restoredWorker.submitted.count == 1 }
        check(restoredWorker.taskRecordID == saved && restoredWorker.modes == [false], "queued request retains its saved mode and task ID")
        restoredWorker.complete()
        let privateTask = restoredStore.enqueue("test-secret", source: .telegram, background: false, conversationID: 42)!
        // The production TaskStore tests exercise redaction; this suite checks review without slot admission.
        check(restoredStore.reviewQueued(privateTask) && restoredStore.record(privateTask)?.state == .queued, "review-only transition does not start work")
        restoredStore.cancelQueued(privateTask)

        do {
            let (bot, worker, store) = bridge()
            let stale: [String: Any] = ["message_id": 1705, "from": ["is_bot": true],
                                       "caption": "🙋 Input needed · Submit the form?\n\nTap an option."]
            bot.handle(message("Submit", extra: ["reply_to_message": stale]))
            try await wait { TelegramAPI.texts().contains { $0.contains("Use /status for current work") } }
            check(store.records.isEmpty && worker.submitted.isEmpty, "a reply to a pre-restart question cannot start a new task")
            bot.handle(message("foreground: Submit fixture order"))
            try await wait { worker.submitted.count == 1 }
            let id = worker.taskRecordID!
            let short = store.record(id)!.shortID
            try await wait { TelegramAPI.control(short, .stop) != nil }
            let previousStop = TelegramAPI.control(short, .stop)!
            check(store.beginAction(id, kind: "Submit fixture order"), "create durable uncertain dispatch fixture")
            store.finish(id, ok: false, answer: "Interrupted", interrupted: true)
            worker.isRunning = false
            bot.finished(answer: "Interrupted", ok: false, result: nil, from: worker)
            bot.handle(message("try again in chrome"))
            try await wait { TelegramAPI.texts().contains { $0.contains("Use /resume \(short) to inspect") } }
            check(store.records.count == 1 && worker.submitted.count == 1, "a short retry cannot replay an interrupted task")
            store.onReady = { [weak bot] id in bot?.startQueued(id, reviewed: true) }
            bot.handle(message("/resume \(short)"))
            try await wait { worker.submitted.count == 2 }
            check(worker.taskRecordID == id && store.record(id)?.unverifiedAction == "Submit fixture order",
                  "explicit resume preserves the original task and uncertain action")
            tap(bot, previousStop)
            check(worker.isRunning, "a control from the earlier attempt cannot stop the resumed task")
            worker.complete("Inspected")
        }

        do {
            let (recovery, _, store) = bridge()
            store.recoveryBlock = { [weak recovery] in recovery?.recoveryIssue($0) }
            let phone = store.enqueue("Check task", source: .telegram, background: false, conversationID: 42)!
            let other = store.enqueue("Old chat", source: .telegram, background: true, conversationID: 70)!
            let local = store.enqueue("Review a document", source: .mac)!
            let scheduled = store.enqueue("Daily check", source: .mac, idempotencyKey: "schedule:sample")!
            check(store.record(local)!.localCommand && !store.record(scheduled)!.localCommand && !store.record(phone)!.localCommand, "only a local command can feed implicit corrections")
            store.finish(phone, ok: false, answer: "Stopped")
            store.finish(other, ok: false, answer: "No answer")
            var starts = [UUID]()
            store.onReady = { starts.append($0) }
            check(!store.requestResume(other) && store.record(other)?.state == .failed, "foreign chat recovery leaves original failure intact")
            recovery.desktopLocked = { true }
            check(!store.requestResume(phone) && store.record(phone)?.state == .cancelled, "lock blocks foreground recovery before requeue")
            recovery.desktopLocked = { false }
            recovery.setAccess(.files)
            check(!store.requestResume(phone) && starts.isEmpty, "files-only access cannot restore task control")
            recovery.setAccess(.paused)
            check(!store.requestResume(phone) && starts.isEmpty, "paused access preserves prior result")
            recovery.setAccess(.tasks)
            check(store.requestResume(phone) && starts == [phone], "original paired chat can recover after re-enabling tasks")
        }

        let (questionQueue, questionWorker, questionStore) = bridge()
        questionQueue.handle(message("foreground: read the sample form")); try await wait { questionWorker.submitted.count == 1 }
        questionWorker.question = .init(text: "Choose a location")
        questionQueue.ask("Choose a location", options: ["Delhi"], sensitive: false, from: questionWorker)
        questionQueue.handle(message("foreground: open TextEdit")); try await wait { questionStore.queued.count == 1 }
        check(questionWorker.answers.isEmpty && questionWorker.question != nil, "explicit second task cannot answer a pending question")
        questionQueue.handle(message("/stop all")); try await settle()
        check(questionStore.queued.isEmpty && questionWorker.submitted.count == 1, "stop all clears queued Telegram work before handoff")

        let (dedup, dedupWorker, _) = bridge()
        dedup.handle(message("foreground: report a short result")); try await wait { dedupWorker.submitted.count == 1 }
        let doneText = "A unique verified completion answer"
        dedup.present(ResultCard(title: "A short result", text: doneText), from: dedupWorker)
        dedupWorker.complete(doneText)
        try await settle()
        let resultBefore = TelegramAPI.texts().count
        dedup.handle(message("/result"))
        try await wait { TelegramAPI.texts().count > resultBefore }
        let resultText = TelegramAPI.texts().last!
        check(resultText.components(separatedBy: doneText).count == 2, "auto-generated result text appears only once on completion and result replay")
        let (noModeTask, noModeWorker, noModeStore) = bridge()
        noModeTask.handle(message("normal mode")); try await settle()
        check(noModeWorker.submitted.isEmpty && noModeStore.records.isEmpty, "mode-only message cannot create an empty task")

        let (savedBot, savedWorker, savedStore) = bridge()
        let finishedID = savedStore.enqueue("Read a saved result", source: .telegram, background: false, conversationID: 42)!
        check(savedStore.start(finishedID), "saved-result fixture starts")
        savedStore.finish(finishedID, ok: true, answer: "Verified saved outcome")
        let savedBefore = TelegramAPI.texts().count
        savedBot.handle(message("/task \(finishedID.uuidString.prefix(8))"))
        savedBot.handle(message("/result"))
        try await wait { TelegramAPI.texts().dropFirst(savedBefore).filter { $0.contains("Verified saved outcome") }.count == 2 }
        check(TelegramAPI.texts().last!.contains("Succeeded") && TelegramAPI.texts().last!.contains("Normal") && savedWorker.submitted.isEmpty, "selected results survive app restart without a live worker")

        let (missingBot, missingWorker, missingStore) = bridge()
        missingWorker.isRunning = true
        let missing = missingStore.enqueue("read missing attachment", files: [root.appendingPathComponent("no-such-file.pdf")], source: .telegram, background: false, conversationID: 42)!
        missingBot.startQueued(missing, reviewed: true)
        let afterMissing = missingStore.enqueue("open Calculator after missing file", source: .telegram, background: false, conversationID: 42)!
        missingBot.startQueued(afterMissing, reviewed: true)
        missingWorker.isRunning = false
        missingBot.finished(answer: "Mac work complete", ok: true, result: nil, from: missingWorker)
        try await wait { missingWorker.submitted.count == 1 }
        check(missingStore.record(missing)?.state == .failed && missingWorker.taskRecordID == afterMissing, "missing attachment fails cleanly and does not strand the following task")
        missingWorker.complete()

        do {
            let (scoped, worker, _) = bridge()
            let before = TelegramAPI.texts().count
            scoped.handle(message("/watch", extra: ["message_id": 811]))
            try await wait { TelegramAPI.texts().dropFirst(before).contains { $0.contains("No active tasks") } }
            check(worker.submitted.isEmpty, "progress command with no active tasks offers history or a fresh task")
            scoped.handle(message("foreground: open Calculator"))
            try await wait { worker.taskRecordID != nil }
            let id = worker.taskRecordID!
            scoped.handle(message("foreground: read report", extra: doc("next-task").merging(["media_group_id": "next"]) { _, v in v }))
            scoped.handle(message("/stop " + String(id.uuidString.prefix(8))))
            try await wait { worker.submitted.count == 2 }
            check(worker.taskRecordID != id && worker.selectedFiles.count == 1 && worker.submitted[1].contains("read report"),
                  "stopping a named task keeps an unrelated attachment batch intact")
            worker.complete()
            scoped.setAccess(.paused)
        }
        let (cancelled, cancelledWorker, _) = bridge()
        cancelled.handle(message("foreground: merge", extra: doc("cancel-album").merging(["media_group_id": "cancel"]) { _, v in v }))
        cancelled.handle(message("/stop")); try await Task.sleep(for: .milliseconds(1000))
        check(cancelledWorker.submitted.isEmpty && !TelegramAPI.bodies("getFile").contains { $0["file_id"] as? String == "cancel-album" }, "stop cancels in-flight album ingestion")
        check(Telegram.formKey(url: "a", answers: [("City", "Delhi")]) != Telegram.formKey(url: "a", answers: [("City", "Pune")]), "changed answers invalidate form approval")
        check(Telegram.formKey(url: "a", answers: []) != Telegram.formKey(url: "b", answers: []), "form approval cannot cross pages")
        check(Telegram.intent("Can you send me an image of what you're doing right now?") == .screenshot && Telegram.intent("set the status to available") == nil, "conversational controls do not hijack ordinary task text")
        // A grouped image request has one status card and three requested photos, not four completion messages.
        let (media, coordinator, mediaStore) = bridge()
        media.handle(message("foreground: open 3 tabs and send the first image from each"))
        try await wait { coordinator.submitted.count == 1 }
        let rootID = coordinator.taskRecordID!
        mediaStore.coordinate(rootID)
        var imageWorkers: [Agent] = []
        try await settle()
        let beforeChildren = TelegramAPI.texts().count
        for index in 0..<3 {
            let id = mediaStore.enqueue("Child image goal \(index)", source: .telegram, background: true, conversationID: 42, parentID: rootID)!
            media.registerBrowserTask(id)
            check(mediaStore.start(id), "image child admitted independently")
            let child = Agent(); child.store = mediaStore
            child.onFinish = { [weak media, weak child] text, ok in if let child { media?.finished(answer: text, ok: ok, result: nil, from: child) } }
            media.attach(child, taskID: id); child.submit("Child image goal \(index)", background: true, taskID: id)
            imageWorkers.append(child)
        }
        try await settle()
        check(TelegramAPI.texts().count == beforeChildren, "parallel children never create separate status or completion cards")
        check(imageWorkers.allSatisfy { $0.imageOutputRequirement == 1 }, "parent image delivery requirement is preserved in every child")
        let photosStart = TelegramAPI.bodies("sendPhoto").count
        for (index, child) in imageWorkers.enumerated() {
            let asset = ImageAsset(jpeg: Data("actual-image-\(index)".utf8), source: "https://example.com/\(index).jpg", title: "Image \(index)")
            let delivered = await media.deliverImage(asset, caption: asset.title, from: child)
            check(delivered, "actual image output requires an acknowledged Bot API upload")
            let duplicate = await media.deliverImage(asset, caption: asset.title, from: child)
            check(duplicate, "acknowledged image retry is deduplicated")
            let extra = ImageAsset(jpeg: Data("extra-\(index)".utf8), source: "https://example.com/extra-\(index).jpg", title: "Extra")
            let extraSent = await media.deliverImage(extra, caption: "Not requested", from: child)
            check(!extraSent, "requested photo count prevents extra unsolicited output")
            child.complete("Image \(index) delivered")
        }
        coordinator.complete("All child media returned")
        try await settle()
        check(TelegramAPI.bodies("sendPhoto").count == photosStart + 3 && TelegramAPI.texts().count == beforeChildren + 3 + 1, "three requested images, one parent completion, zero child completion spam")
        check(TelegramAPI.cards().contains { $0.contains("3/3 requested images delivered") && $0.contains("✅ <b>Done</b>") }, "group completion reports acknowledged image counts")
        imageWorkers[0].screenshot = Data("group-task-view".utf8)
        imageWorkers[1].screenshot = Data("group-task-view".utf8)
        imageWorkers[2].screenshot = Data("group-task-view".utf8)
        let screenshotCount = TelegramAPI.bodies("sendPhoto").count
        media.handle(message("/screenshot"))
        try await wait { TelegramAPI.bodies("sendPhoto").count == screenshotCount + 1 }
        check(coordinator.captures == 0 && imageWorkers.reduce(0, { $0 + $1.captures }) == 1, "group screenshot targets a real child tab rather than an empty coordinator")
        let recordCount = mediaStore.records.count
        media.handle(message("What is the progress ?")); try await settle()
        check(mediaStore.records.count == recordCount && TelegramAPI.texts().last!.contains("3/3 requested images delivered"), "natural progress reports parent group without starting another task")
        media.handle(message("/runs")); try await settle()
        check(!imageWorkers.contains { TelegramAPI.texts().last!.contains("#" + String($0.taskRecordID!.uuidString.prefix(8)).lowercased()) } && TelegramAPI.texts().last!.contains("#" + String(rootID.uuidString.prefix(8)).lowercased()), "runs lists parent tasks rather than internal child jobs")

        let (failedMedia, failedWorker, failedStore) = bridge()
        failedMedia.handle(message("foreground: send the first image")); try await wait { failedWorker.submitted.count == 1 }
        let failedAsset = ImageAsset(jpeg: Data("photo".utf8), source: "https://example.com/failure.jpg", title: "Failure fixture")
        let failedStart = TelegramAPI.bodies("sendPhoto").count
        TelegramAPI.lock.withLock { TelegramAPI.failPhotos = true }
        let failedDelivery = await failedMedia.deliverImageOutcome(failedAsset, caption: "Fixture", from: failedWorker)
        TelegramAPI.lock.withLock { TelegramAPI.failPhotos = false }
        let uncertainRetry = await failedMedia.deliverImage(failedAsset, caption: "Fixture", from: failedWorker)
        check(failedDelivery == .uncertain && !uncertainRetry && TelegramAPI.bodies("sendPhoto").count == failedStart + 1, "unacknowledged photo delivery fails closed without blind retry")
        failedWorker.complete("I described the image but did not send it")
        try await settle()
        check(failedStore.record(failedWorker.taskRecordID)?.state == .failed, "description without photo delivery cannot become Succeeded")
        try await wait { TelegramAPI.cards().contains { $0.contains("Image delivery incomplete: 0/1") && $0.contains("❌ <b>Couldn't finish</b>") } }
        check(true, "partial media results are labelled honestly")
        let (analysisOnly, analysisWorker, _) = bridge()
        analysisOnly.handle(message("foreground: describe this image")); try await wait { analysisWorker.submitted.count == 1 }
        let unsolicited = await analysisOnly.deliverImage(failedAsset, caption: "Not requested", from: analysisWorker)
        check(!unsolicited, "image analysis does not authorize unsolicited photo output")
        analysisWorker.complete()
        let (outputs, outputWorker, outputStore) = bridge()
        let ownFile = root.appendingPathComponent("created-screenshot.png")
        try Data("fixture".utf8).write(to: ownFile)
        let privateOutputsBefore = TelegramAPI.bodies("sendDocument").count
        outputs.handle(message("foreground: capture a local screenshot without sending it"))
        try await wait { outputWorker.submitted.count == 1 }
        outputWorker.outputFiles = [ownFile]
        outputStore.setOutputs(outputWorker.taskRecordID, files: [ownFile])
        outputWorker.complete("Screenshot saved locally")
        check(outputStore.record(outputWorker.taskRecordID)?.outputs == [ownFile.path], "created screenshot path is persisted with its exact task")
        try await settle()
        check(TelegramAPI.bodies("sendDocument").count == privateOutputsBefore && outputWorker.finalReads == 0, "local-only request never uploads task images or automatic captures")
        let offerBefore = TelegramAPI.texts().count
        outputs.handle(message("send it on WhatsApp to my own chat"))
        try await wait { outputWorker.submitted.count == 2 }
        check(TelegramAPI.texts().count >= offerBefore && outputWorker.modes.last == true, "follow-up starts directly in the background")
        // Short back-references continue the task the chat just finished: "Submit it", "Apply it in arc", "foreground".
        let (followBot, followWorker, _) = bridge()
        followBot.handle(message("foreground: fill the job form at https://jobs.example/apply/1"))
        try await wait { followWorker.submitted.count == 1 }
        followWorker.complete("Form filled but not submitted: the consent box is still unticked.")
        try await settle()
        followBot.handle(message("Submit it"))
        try await wait { followWorker.submitted.count == 2 }
        check(followWorker.submitted[1].hasPrefix("Submit it") && followWorker.submitted[1].contains("https://jobs.example/apply/1")
              && followWorker.submitted[1].contains("consent box is still unticked"), "“Submit it” carries the earlier request, URL and result")
        followWorker.complete("Stopped", ok: false)
        try await settle()
        followBot.handle(message("Apply it in arc"))
        try await wait { followWorker.submitted.count == 3 }
        check(followWorker.submitted[2].contains("https://jobs.example/apply/1") && followWorker.modes[2] == false, "“Apply it in arc” continues the job in front")
        followWorker.complete("Done")
        try await settle()
        followBot.handle(message("foreground"))
        try await wait { followWorker.submitted.count == 4 }
        check(followWorker.submitted[3].hasPrefix("Apply it in arc") && followWorker.modes[3] == false, "a bare “foreground” re-runs the previous request in front")
        check(outputWorker.selectedFiles == [ownFile] && outputWorker.submitted.last!.contains(ownFile.path), "forwarding follow-up inherits the actual generated screenshot")
        outputWorker.complete("Forwarding test stopped", ok: false)

        // Remote copilot: runs started on the Mac, by a schedule or over MCP get the same card, questions and controls.
        let (mirror, macAgent, mirrorStore) = bridge()
        let privateID = mirrorStore.enqueue("Private workspace request", source: .mac, workspaceID: UUID())!
        mirror.mirror(macAgent, taskID: privateID, source: .mac)
        check(!mirror.hasCard(for: privateID), "workspace requests stay off the paired chat")
        mirrorStore.cancelQueued(privateID)
        let macID = mirrorStore.enqueue("Check the order status on example.com", source: .mac, background: true)!
        check(mirrorStore.start(macID), "mirrored fixture starts")
        macAgent.submit("Check the order status on example.com", background: true, taskID: macID)
        RunSupervisor.shared.register(run: macID, source: .scheduled, title: "Check the order status", background: true)
        mirror.mirror(macAgent, taskID: macID, source: .scheduled)
        try await wait { TelegramAPI.texts().contains { $0.contains("from Scheduled") && $0.contains("Check the order status") } }
        check(TelegramAPI.option("Pause") != nil && TelegramAPI.option("Stop") != nil && TelegramAPI.option("Screenshot") != nil, "working card: Pause · Screenshot · Stop")
        let macShort = String(macID.uuidString.prefix(8)).lowercased()
        mirror.handle(message("/runs")); try await wait { TelegramAPI.texts().last?.contains("#" + macShort) == true }
        check(TelegramAPI.texts().last!.contains("from Scheduled"), "/runs lists runs started outside Telegram")
        macAgent.screenshot = Data("mac-run-view".utf8)
        macAgent.question = .init(text: "Cancel the order?")
        let photosBeforeQuestion = TelegramAPI.bodies("sendPhoto").count
        let pending = RunSupervisor.shared.question(run: macID, text: "Cancel the order?", options: ["Yes, go ahead", "No"], sensitive: false) { _ in }
        check(pending.fallback == .option("No"), "timeout default never approves the risky option")
        mirror.ask("Cancel the order?", options: ["Yes, go ahead", "No"], sensitive: false, from: macAgent)
        mirror.ask("Cancel the order?", options: ["Yes, go ahead", "No"], sensitive: false, from: macAgent)
        try await wait { TelegramAPI.texts().contains { $0.contains("Cancel the order?") && $0.contains("No answer in 10 min → I'll choose “No”") } }
        check(TelegramAPI.bodies("sendPhoto").count == photosBeforeQuestion + 1, "question arrives once, with a screenshot of the task target")
        check(TelegramAPI.texts().filter { $0.contains("Cancel the order?") }.count == 1, "duplicate question delivery is ignored")
        await mirror.waitForDelivery()
        tap(mirror, TelegramAPI.option("No")!)
        check(macAgent.answers == ["No"], "option button answers the mirrored run")
        RunSupervisor.shared.answered(run: macID); macAgent.question = nil
        let pauseButton = TelegramAPI.option("Pause")!
        let messagesBeforePause = TelegramAPI.texts().count
        tap(mirror, pauseButton); tap(mirror, pauseButton)
        check(RunSupervisor.shared.state(macID) == .paused, "Pause button pauses the run")
        try await wait { Set(TelegramAPI.toasts().suffix(3)).isSuperset(of: ["Paused", "Already paused"]) }
        check(TelegramAPI.texts().count == messagesBeforePause, "buttons answer with a toast and a silent card edit, not chat messages")
        try await wait { TelegramAPI.cards().contains { $0.contains("⏸ <b>Paused</b>") && $0.contains("#" + macShort) } }
        check(TelegramAPI.option("Resume") != nil && TelegramAPI.option("Take over") != nil, "paused card offers Resume and Take over")
        mirror.handle(message("/resume")); check(RunSupervisor.shared.state(macID) == .running, "/resume continues the selected run")
        mirror.handle(message("/takeover " + macShort)); try await wait { macAgent.reveals == 1 }
        check(RunSupervisor.shared.state(macID) == .takenOver, "/takeover pauses the run and reveals its target")
        let waiter = Task { await RunSupervisor.shared.waitIfPaused(macID, poll: .milliseconds(10)) }
        try await settle()
        mirror.handle(message("/handback"))
        let handBack = await waiter.value
        check(handBack == RunSupervisor.handBackNote && RunSupervisor.shared.state(macID) == .running, "hand back resumes with a note to observe again")
        mirror.handle(message("/stop all")); try await settle()
        check(macAgent.isRunning, "/stop all never stops runs started on the Mac")
        macAgent.complete("Order status checked")
        try await wait { TelegramAPI.cards().contains { $0.contains("✅ <b>Done</b>") && $0.contains("Order status checked") } }
        try await wait { TelegramAPI.texts().contains { $0.contains("Order status checked") && $0.contains("✅") } }
        tap(mirror, pauseButton)
        try await wait { TelegramAPI.toasts().last == "This run has finished" }
        check(RunSupervisor.shared.state(macID) == .running || RunSupervisor.shared.entry(macID) == nil, "stale buttons on a finished run change nothing")
        RunSupervisor.shared.finished(run: macID)
        check(RunSupervisor.shared.entry(macID) == nil, "finished runs leave the registry")

        // Live card: thumbnail refreshes only on meaningful change; replies steer the replied-to run.
        let (live, liveWorker, liveStore) = bridge()
        // CI regression: the card's first message is still in flight when the thumbnail arrives; it must not be dropped.
        TelegramAPI.lock.withLock { TelegramAPI.slowNext["sendMessage"] = 1 }
        live.handle(message("background: tidy my downloads folder")); try await wait { liveWorker.submitted.count == 1 }
        let liveID = liveWorker.taskRecordID!, liveShort = String(liveID.uuidString.prefix(8)).lowercased()
        try await wait { TelegramAPI.bodies("sendMessage").contains { ($0["text"] as? String)?.contains("#" + liveShort) == true } }
        let liveCard = TelegramAPI.bodies("sendMessage").last { ($0["text"] as? String)?.contains("#" + liveShort) == true }!
        check(liveCard["parse_mode"] as? String == "HTML" && liveCard["disable_notification"] as? Bool == true, "cards are HTML and silent")
        let liveCardMessage = liveCard["_responseMessageID"] as! Int
        liveWorker.screenshot = Data("live-view-1".utf8); liveWorker.narration = "Sorting <files> & folders"
        liveStore.update(liveID, completedSteps: 3)
        let mediaBefore = TelegramAPI.bodies("editMessageMedia").count
        live.refreshCards()
        try await wait { TelegramAPI.bodies("editMessageMedia").count == mediaBefore + 1 }
        let cardEdit = TelegramAPI.bodies("editMessageMedia").last!
        let mediaCaption = (cardEdit["media"] as? [String: Any])?["caption"] as? String ?? ""
        check(cardEdit["_file_card"] != nil && mediaCaption.contains("step 3") && mediaCaption.contains("Sorting &lt;files&gt; &amp; folders"), "card gets the run's thumbnail with an escaped caption")
        let capturesAfterFirst = liveWorker.captures
        live.refreshCards(); try await settle()
        check(liveWorker.captures == capturesAfterFirst && TelegramAPI.bodies("editMessageMedia").count == mediaBefore + 1, "unchanged state is not re-captured")
        let noteMessage = message("also skip the PDFs", extra: ["message_id": 9001, "reply_to_message": ["message_id": liveCardMessage]])
        live.handle(noteMessage); try await wait { liveWorker.notes.count == 1 }
        try await wait { TelegramAPI.bodies("setMessageReaction").contains { $0["message_id"] as? Int == 9001 } }
        check(liveWorker.notes[0].contains("skip the PDFs"), "a reply to the card adds context to that run, acknowledged with a reaction")
        RunSupervisor.shared.register(run: liveID, source: .telegram, title: "tidy", background: true)
        live.handle(message("pause", extra: ["message_id": 9002, "reply_to_message": ["message_id": liveCardMessage]]))
        try await wait { RunSupervisor.shared.state(liveID) == .paused }
        check(RunSupervisor.shared.state(liveID) == .paused && liveWorker.notes.count == 1, "“pause” replied to the card pauses that run")
        live.handle(message("continue", extra: ["message_id": 9003, "reply_to_message": ["message_id": liveCardMessage]]))
        try await wait { RunSupervisor.shared.state(liveID) == .running }
        check(RunSupervisor.shared.state(liveID) == .running, "“continue” replied to the card resumes it")
        // Skip answers with the safest option; a second tap is idempotent.
        liveWorker.question = .init(text: "Pay for express shipping?")
        live.ask("Pay for express shipping?", options: ["Pay now", "Skip shipping upgrade"], sensitive: false, from: liveWorker)
        await live.waitForDelivery()
        try await wait { TelegramAPI.option("Skip") != nil && TelegramAPI.texts().contains { $0.contains("Pay for express shipping?") } }
        let skip = TelegramAPI.option("Skip")!
        tap(live, skip); tap(live, skip)
        check(liveWorker.answers == ["Skip shipping upgrade"], "Skip picks the declining option, once")
        try await wait { Set(TelegramAPI.toasts().suffix(3)).isSuperset(of: ["Skipped", "Nothing to skip right now"]) }
        // Stop twice: one stop, one "already" toast; then Run again exactly once.
        let stopButton = TelegramAPI.control(liveShort, .stop)!
        liveWorker.isRunning = true
        tap(live, stopButton)
        check(!liveWorker.isRunning, "Stop button stops the run")
        tap(live, stopButton)
        try await wait { TelegramAPI.toasts().suffix(3).contains { $0 == "This run has finished" || $0 == "Already stopping" } && TelegramAPI.toasts().suffix(3).contains("Stopping…") }
        try await wait { TelegramAPI.cards().contains { $0.contains("⏹ <b>Stopped</b>") } && TelegramAPI.control(liveShort, .again) != nil }
        let again = TelegramAPI.control(liveShort, .again)!
        tap(live, again); tap(live, again)
        try await wait { liveWorker.submitted.count == 2 }
        check(liveWorker.submitted[1].contains("tidy my downloads folder") && liveWorker.modes.last == true, "Run again repeats the request in its mode")
        try await wait { Set(TelegramAPI.toasts().suffix(3)).isSuperset(of: ["Starting again", "Already started again"]) }
        liveWorker.complete("Tidied")

        do {
            let (retry, worker, store) = bridge()
            let file = root.appendingPathComponent("fixture-to-expire.txt")
            try Data("test".utf8).write(to: file)
            let task = store.enqueue("Review this file", files: [file], source: .telegram, background: false, conversationID: 42)!
            retry.startQueued(task, reviewed: true)
            try await wait { worker.submitted.count == 1 }
            worker.complete("Reviewed")
            try FileManager.default.removeItem(at: file)
            let short = store.record(task)!.shortID
            try await wait { TelegramAPI.control(short, .again) != nil }
            tap(retry, TelegramAPI.control(short, .again)!)
            try await wait { TelegramAPI.toasts().contains(where: { $0.contains("attachment is missing") }) }
            check(worker.submitted.count == 1, "run again cannot silently omit a missing attachment")
        }

        // Unconfirmed finish: ⚠️ with the screenshot Clinqy saved; produced files come back as documents.
        let (unsure, unsureWorker, _) = bridge()
        unsure.handle(message("foreground: submit the expense form")); try await wait { unsureWorker.submitted.count == 1 }
        let shot = root.appendingPathComponent("unconfirmed.png"); try Data("untrusted-path".utf8).write(to: shot)
        unsureWorker.finalShot = Data("saved-shot".utf8)
        let report = root.appendingPathComponent("expenses.csv"); try Data("a,b\n".utf8).write(to: report)
        unsureWorker.outputFiles = [report]
        let photosBeforeUnsure = TelegramAPI.bodies("sendPhoto").count
        unsureWorker.complete("Done — one item I couldn't confirm: submission. The form looked sent. Screenshot: " + shot.path)
        try await wait { TelegramAPI.bodies("sendPhoto").count == photosBeforeUnsure + 1 && !TelegramAPI.bodies("sendDocument").isEmpty }
        let unsurePhoto = TelegramAPI.bodies("sendPhoto").last!
        check((unsurePhoto["_file_photo"] as? Data) == Data("saved-shot".utf8) && (unsurePhoto["caption"] as? String)?.hasPrefix("⚠️ <b>Done — one item I couldn't confirm</b>") == true, "unconfirmed result is ⚠️ with its screenshot")
        check((unsurePhoto["caption"] as? String)?.contains(shot.path) == false, "local screenshot path isn't sent as text")
        check(unsureWorker.finalReads == 1, "only read the worker capture and never open a screenshot path in a reply")
        check((TelegramAPI.bodies("sendDocument").last?["_file_document"] as? Data) == Data("a,b\n".utf8), "produced file is sent as a document")

        Config.overrides["TELEGRAM_AUTO_SCREENSHOTS"] = "0"
        let (privateBot, privateWorker, _) = bridge()
        let privateStart = TelegramAPI.bodies("sendPhoto").count
        privateBot.handle(message("foreground: write up my notes"))
        try await wait { privateWorker.submitted.count == 1 }
        privateWorker.finalShot = Data("saved-shot".utf8)
        privateWorker.outputFiles = [ownFile]
        let privateFiles = TelegramAPI.bodies("sendDocument").count
        privateWorker.complete("Private result")
        try await wait { TelegramAPI.texts().contains { $0.contains("Private result") } }
        try await settle()
        check(privateWorker.finalReads == 0 && privateWorker.captures == 0 && TelegramAPI.bodies("sendPhoto").count == privateStart,
              "automatic screenshots off blocks captures and completion photos")
        check(TelegramAPI.bodies("sendDocument").count == privateFiles, "automatic screenshot setting also blocks task images sent as documents")
        Config.overrides["TELEGRAM_TASK_DOCUMENTS"] = "0"
        do {
            let (restricted, worker, _) = bridge()
            restricted.handle(message("foreground: prepare sample notes"))
            try await wait { worker.submitted.count == 1 }
            worker.outputFiles = [report]
            worker.complete("Task files stay here")
            try await wait { TelegramAPI.texts().contains { $0.contains("Task files stay here") } }
            try await settle()
            check(TelegramAPI.bodies("sendDocument").count == privateFiles, "separate generated file control blocks documents")
        }
        Config.overrides["TELEGRAM_TASK_DOCUMENTS"] = nil
        Config.overrides["TELEGRAM_AUTO_SCREENSHOTS"] = nil
        do {
            let snapshot = TelegramTaskDocument.eligible([ownFile, report, report], excluding: [], images: false)
            check(snapshot.count == 1 && snapshot.first?.read() == Data("a,b\n".utf8), "pin a regular task document and skip duplicate or disabled images")
            let scratch = root.appendingPathComponent("replace-test.txt")
            try Data("first".utf8).write(to: scratch)
            let item = TelegramTaskDocument.eligible([scratch], excluding: [], images: false).first!
            try Data("other".utf8).write(to: scratch, options: .atomic)
            check(item.read() == nil, "do not send replacement task output at the same path")
            let linked = root.appendingPathComponent("linked-task-output.txt")
            try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: scratch)
            check(TelegramTaskDocument.eligible([linked, scratch], excluding: [scratch], images: true).isEmpty, "skip task output links and original inputs")
        }

        // 429: waits retry_after and delivers once.
        let (limited, limitedWorker, _) = bridge()
        TelegramAPI.lock.withLock { TelegramAPI.rateLimited = 1; TelegramAPI.limitedHits = 0 }
        let welcomes = TelegramAPI.texts().filter { $0 == "You're welcome." }.count
        limited.handle(message("thanks"))
        try await wait { TelegramAPI.texts().filter { $0 == "You're welcome." }.count == welcomes + 1 }
        check(TelegramAPI.lock.withLock { TelegramAPI.limitedHits } == 1 && limitedWorker.submitted.isEmpty, "429 is retried after retry_after")

        // /status overview with tap-to-open cards; /new offers quick replies.
        let (overview, overviewWorker, _) = bridge()
        overview.handle(message("foreground: check the weather")); try await wait { overviewWorker.submitted.count == 1 }
        overviewWorker.isRunning = true
        overview.handle(message("/status")); try await wait { TelegramAPI.texts().last?.contains("1 active run") == true }
        check(TelegramAPI.option("Open card · check the weather") != nil, "overview links each active run's card")
        let deletesBefore = TelegramAPI.bodies("deleteMessage").count
        tap(overview, TelegramAPI.option("Open card · check the weather")!)
        try await wait { TelegramAPI.bodies("deleteMessage").count == deletesBefore + 1 }
        check(TelegramAPI.texts().last?.contains("check the weather") == true, "Open card reposts the card at the bottom")
        Workflows.shared.all = [Workflow(name: "Morning report")]
        overview.handle(message("/new")); try await wait { TelegramAPI.texts().last?.contains("What should I do?") == true }
        let keyboard = (TelegramAPI.bodies("sendMessage").last?["reply_markup"] as? [String: Any])?["keyboard"] as? [[[String: String]]]
        check(keyboard?.first?.first?["text"] == "Morning report" && keyboard?.contains { $0.first?["text"] == "check the weather" } == true, "quick replies offer workflows and recent tasks")
        Workflows.shared.all = []
        overviewWorker.complete()
        try await wait { TelegramAPI.texts().contains { $0.hasPrefix("✅") && $0.contains("check the weather") } }
        try await settle()

        Config.overrides["TELEGRAM_RUNS"] = "telegram"
        let (scoped, scopedAgent, scopedStore) = bridge()
        let scopedID = scopedStore.enqueue("Mac-only work", source: .mac, background: false)!
        _ = scopedStore.start(scopedID)
        scopedAgent.submit("Mac-only work", background: false, taskID: scopedID)
        let beforeScoped = TelegramAPI.texts().count
        scoped.mirror(scopedAgent, taskID: scopedID, source: .mac); try await settle()
        check(TelegramAPI.texts().count == beforeScoped, "TELEGRAM_RUNS=telegram keeps Mac runs out of the chat")
        Config.overrides = [:]
        scopedAgent.complete()
        // Round 5 E6: a short "submit it" after a background Chrome browser job is itself a Chrome browser job.
        check(Telegram.isBrowserJob("submit it", continuing: "In Google Chrome, open http://127.0.0.1:5000/form and fill Name but don't submit."), "follow-up inherits the browser-job lane")
        check(!Telegram.isBrowserJob("submit it", continuing: "In TextEdit, type hello world"), "follow-up of a native task stays on the main agent")
        check(!Telegram.isBrowserJob("submit it"), "without a prior task a bare follow-up is not a browser job")
        do {
            let (laneBot, laneDesktop, laneStore) = bridge()
            var jobs: [(String, Agent)] = []
            laneBot.submitBrowserTask = { [weak laneBot] request, files, id in
                guard let laneBot else { return false }
                let browser = Agent(); browser.store = laneStore
                guard laneStore.start(id) else { return false }
                jobs.append((request, browser)); laneBot.attach(browser, taskID: id)
                browser.onFinish = { [weak laneBot, weak browser] text, ok in if let browser { laneBot?.finished(answer: text, ok: ok, result: nil, from: browser) } }
                browser.submit(request, background: true, taskID: id); return true
            }
            laneBot.handle(message("In Google Chrome, open http://127.0.0.1:5000/form and fill Name with Telegram Retest but don't submit."))
            try await wait { jobs.count == 1 }
            jobs[0].1.complete("Filled Name; not submitted.")
            try await settle()
            laneBot.handle(message("submit it"))
            try await wait { jobs.count == 2 || laneDesktop.submitted.count == 1 }
            check(jobs.count == 2 && laneDesktop.submitted.isEmpty, "Telegram “submit it” continues in an isolated Chrome browser job, not the main agent")
            check(jobs[1].0.hasPrefix("submit it") && jobs[1].0.contains("http://127.0.0.1:5000/form"), "the browser job carries the earlier request and page")
            jobs[1].1.complete("Submitted.")
            try await settle()
        }

        // Round 5 E1: the completion message carries the final view. Order: capture taken as the run finished
        // (before tab cleanup), then a live capture, then the last card thumbnail; photo first, caption = result.
        do {
            let (shotBot, shotWorker, _) = bridge()
            shotBot.handle(message("background: read https://example.com/final")); try await wait { shotWorker.submitted.count == 1 }
            shotWorker.finalShot = Data("final-view".utf8); shotWorker.screenshot = Data("late-live".utf8)
            let capturesBefore = shotWorker.captures, photosBefore = TelegramAPI.bodies("sendPhoto").count
            shotWorker.complete("Read the page.")
            try await wait { TelegramAPI.bodies("sendPhoto").count == photosBefore + 1 }
            let photo = TelegramAPI.bodies("sendPhoto").last!
            check(photo["_file_photo"] as? Data == Data("final-view".utf8) && (photo["caption"] as? String)?.contains("Read the page.") == true, "completion photo is the capture taken before cleanup, with the result as caption")
            check(shotWorker.captures == capturesBefore, "no late capture of a released tab when the final view exists")
            try await settle()
        }
        do {
            let (thumbBot, thumbWorker, _) = bridge()
            thumbBot.handle(message("background: read https://example.com/thumb")); try await wait { thumbWorker.submitted.count == 1 }
            thumbWorker.screenshot = Data("card-thumb".utf8); thumbWorker.narration = "Reading"
            let mediaBefore = TelegramAPI.bodies("editMessageMedia").count
            // The card's first message may still be in flight, so the thumbnail lands as editMessageMedia or as the first sendPhoto.
            let cardPhotosBefore = TelegramAPI.bodies("sendPhoto").count
            _ = thumbBot.refreshCards()
            try await wait { TelegramAPI.bodies("editMessageMedia").count == mediaBefore + 1 || TelegramAPI.bodies("sendPhoto").count == cardPhotosBefore + 1 }
            thumbWorker.screenshot = nil   // the task tab is gone: both the final and the live capture fail
            let photosBefore = TelegramAPI.bodies("sendPhoto").count
            thumbWorker.complete("Read it.")
            try await wait { TelegramAPI.bodies("sendPhoto").count == photosBefore + 1 }
            check(TelegramAPI.bodies("sendPhoto").last?["_file_photo"] as? Data == Data("card-thumb".utf8), "failed final capture falls back to the last card thumbnail")
            try await settle()
        }
        do {
            // A hung final capture is abandoned after the (injected) timeout and the card thumbnail is used.
            let (hangBot, hangWorker, _) = bridge(captureTimeout: 1)
            hangBot.handle(message("background: read https://example.com/hang")); try await wait { hangWorker.submitted.count == 1 }
            hangWorker.screenshot = Data("hang-thumb".utf8); hangWorker.narration = "Reading"
            let mediaBefore = TelegramAPI.bodies("editMessageMedia").count, cardPhotosBefore = TelegramAPI.bodies("sendPhoto").count
            _ = hangBot.refreshCards()
            try await wait { TelegramAPI.bodies("editMessageMedia").count == mediaBefore + 1 || TelegramAPI.bodies("sendPhoto").count == cardPhotosBefore + 1 }
            hangWorker.hangFinal = true; hangWorker.finalShot = Data("never".utf8); hangWorker.screenshot = nil
            let photosBefore = TelegramAPI.bodies("sendPhoto").count
            hangWorker.complete("Read it.")
            try await wait { TelegramAPI.bodies("sendPhoto").count == photosBefore + 1 }
            check(TelegramAPI.bodies("sendPhoto").last?["_file_photo"] as? Data == Data("hang-thumb".utf8), "a hung final capture times out to the card thumbnail")
            try await settle()
        }
        do {
            let (longBot, longWorker, _) = bridge()
            longBot.handle(message("background: read https://example.com/long")); try await wait { longWorker.submitted.count == 1 }
            longWorker.finalShot = Data("long-view".utf8)
            let photosBefore = TelegramAPI.bodies("sendPhoto").count, textsBefore = TelegramAPI.bodies("sendMessage").count
            let long = "Summary: " + String(repeating: "a long line of findings ", count: 90)
            longWorker.complete(long)
            try await wait { TelegramAPI.bodies("sendPhoto").count == photosBefore + 1 && TelegramAPI.bodies("sendMessage").count > textsBefore }
            let photo = TelegramAPI.bodies("sendPhoto").last!, text = TelegramAPI.bodies("sendMessage").last!
            check(photo["_file_photo"] as? Data == Data("long-view".utf8) && (photo["caption"] as? String)?.contains("a long line") == false, "a long result sends the photo first with a short caption")
            check((text["text"] as? String)?.contains("a long line of findings") == true && text["reply_markup"] != nil, "then the full result text with the buttons")
            try await settle()
        }
        do {
            let (bot, worker, _) = bridge()
            let work = root.appendingPathComponent("Work", isDirectory: true)
            let sub = work.appendingPathComponent("Briefs", isDirectory: true)
            let ledger = root.appendingPathComponent("release-test.sqlite")
            let fm = FileManager.default
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            let bytes = Data("original report".utf8)
            let original = sub.appendingPathComponent("Project Brief.pdf")
            try bytes.write(to: original)
            try bytes.write(to: work.appendingPathComponent(".private.pdf"))
            let other = root.appendingPathComponent("outside.txt")
            try bytes.write(to: other)
            try fm.createSymbolicLink(at: work.appendingPathComponent("escape.pdf"), withDestinationURL: other)
            try fm.createSymbolicLink(at: work.appendingPathComponent("shortcut"), withDestinationURL: root)
            try fm.linkItem(at: other, to: work.appendingPathComponent("hardlink.pdf"))
            let owner = bot.fileRecipient!
            bot.fileDesk = RemoteFileDesk(file: ledger)
            guard let physical = realpath(work.path, nil) else { fatalError("missing fixture") }
            defer { free(physical) }
            bot.fileDesk.choose(URL(fileURLWithPath: String(cString: physical)), recipient: owner)
            guard let grant = bot.fileDesk.grant else { fatalError(bot.fileDesk.issue ?? "grant missing") }
            let results = try RemoteDocuments.search("pdf", grant: grant)
            check(results.map(\.name) == ["Project Brief.pdf"], "exclude hidden files and linked destinations")
            check((try? RemoteDocuments.search("../outside.txt", grant: grant)) == nil, "refuse paths")
            let byName = try RemoteDocuments.search("PROJECT BRIEF.PDF", grant: grant)
            check(byName.map(\.name) == ["Project Brief.pdf"], "full filename lookup matches work files without using a path")
            try Data().write(to: work.appendingPathComponent("Empty.pdf"))
            do {
                _ = try RemoteDocuments.search("Empty.pdf", grant: grant)
                fatalError("empty file should not be a selectable match")
            } catch RemoteDocuments.Failure.size {}
            let latest = try RemoteDocuments.search("latest pdf", grant: grant)
            check(latest.map(\.name) == ["Project Brief.pdf"],
                  "latest chooses an available file over a newer empty one")
            check(RemoteDocuments.query("Get me the latest project brief.") == "latest project brief", "plain words route to file preview")
            check(RemoteDocuments.query("How would I get the latest brief?") == nil, "explanations are not requests for documents")
            bot.setAccess(.files)
            let stamp = Int(Date().timeIntervalSince1970) + 5
            bot.handle(message("Open Calendar", extra: ["date": stamp]))
            try await settle()
            check(worker.submitted.isEmpty && TelegramAPI.texts().contains { $0.contains("Files only is on") }, "files-only mode blocks agent control")
            let count = TelegramAPI.bodies("sendDocument").count
            let sender: [String: Any] = ["id": 42, "is_bot": false]
            bot.handle(message("/file pdf", extra: ["from": sender, "message_id": 18080, "date": stamp]))
            try await wait { TelegramAPI.texts("sendMessage").contains { $0.contains(RemoteDocuments.hash(bytes)) } }
            try await settle()
            let preview = TelegramAPI.bodies("sendMessage").last { ($0["text"] as? String)?.contains(RemoteDocuments.hash(bytes)) == true }!
            let keyboard = (preview["reply_markup"] as! [String: Any])["inline_keyboard"] as! [[[String: String]]]
            let action = keyboard[0][0]["callback_data"]!
            let number = preview["_responseMessageID"] as! Int
            check(TelegramAPI.bodies("sendDocument").count == count && action.utf8.count <= 64, "preview makes no upload")
            func press(_ person: Int, _ card: Int) {
                bot.handleTap(["id": UUID().uuidString, "from": ["id": person, "is_bot": false] as [String: Any],
                               "message": message(extra: ["message_id": card]), "data": action])
            }
            press(24, number)
            press(42, number + 1)
            try await settle()
            let wrongEdit = TelegramAPI.bodies("editMessageReplyMarkup").contains { $0["message_id"] as? Int == number + 1 }
            check(TelegramAPI.bodies("sendDocument").count == count && !wrongEdit, "wrong sender and message cannot upload or dismiss another card")
            press(42, number)
            press(42, number)
            try await wait { bot.fileDesk.receipts.first?.messageID != nil }
            try await settle()
            let uploads = TelegramAPI.bodies("sendDocument")
            check(uploads.count == count + 1 && uploads.last?["_file_document"] as? Data == bytes, "approval releases frozen bytes only once")
            bot.setAccess(.paused)
            let pausedCount = TelegramAPI.bodies("sendMessage").count
            bot.handle(message("/file pdf", extra: ["from": sender, "message_id": 18081, "date": stamp]))
            try await settle()
            check(TelegramAPI.bodies("sendMessage").count == pausedCount, "paused bot ignores new file requests")
            bot.setAccess(.tasks)
            bot.handle(message("Open Calendar", extra: ["date": stamp - 100]))
            try await settle()
            check(worker.submitted.isEmpty, "resume skips messages from prior access mode")
            let restored = RemoteFileDesk(file: ledger)
            check(restored.receipts.first?.digest == RemoteDocuments.hash(bytes) && restored.receipts.first?.messageID != nil, "digest and acceptance survive relaunch")
            let retry = try await restored.decide(action, message: number, recipient: owner, chat: 42)
            if case .expired = retry {} else { fatalError("old approval survived restart") }
            let fresh = try await restored.search("brief", recipient: owner, chat: 42)!
            let early = try await restored.decide(fresh.buttons[0]["callback_data"]!, message: 123, recipient: owner, chat: 42)
            if case .loading = early {} else { fatalError("an early tap should leave the preview available") }
            restored.bind(fresh, message: 123)
            try Data("different report".utf8).write(to: original, options: .atomic)
            do {
                _ = try await restored.decide(fresh.buttons[0]["callback_data"]!, message: 123, recipient: owner, chat: 42)
                fatalError("changed file should fail")
            } catch RemoteDocuments.Failure.changed {}
            try Data("second".utf8).write(to: sub.appendingPathComponent("other.pdf"))
            let choice = try await restored.search("pdf", recipient: owner, chat: 42)!
            check(choice.buttons.count == 3 && !choice.text.contains("SHA-256"), "multiple matches require a choice")
            restored.bind(choice, message: 124)
            let next = try await restored.decide(choice.buttons[0]["callback_data"]!, message: 124, recipient: owner, chat: 42)
            guard case .choice(let card) = next else { fatalError("expected preview") }
            restored.bind(card, message: 125)
            let send = card.buttons[0]["callback_data"]!
            guard case .release(let delivery) = try await restored.decide(send, message: 125, recipient: owner, chat: 42) else { fatalError("expected release") }
            restored.record(delivery, message: nil)
            let uncertain = RemoteFileDesk(file: ledger)
            check(uncertain.receipts.count == 2 && uncertain.receipts.first?.messageID == nil, "lost receipt stays uncertain")
            let duplicate = try await uncertain.search(delivery.snapshot.item.name, recipient: owner, chat: 42)
            check(duplicate?.text.contains("earlier upload of these bytes is unconfirmed") == true,
                  "a new preview warns about an unconfirmed delivery of this version")
            let replay = try await restored.decide(send, message: 125, recipient: owner, chat: 42)
            if case .expired = replay {} else { fatalError("replayed unconfirmed transfer") }
            restored.revoke()
            check(RemoteFileDesk(file: ledger).grant == nil, "revocation survives restart")
            withExtendedLifetime(worker) {}
        }
        do {
            let (bot, worker, store) = bridge()
            var temporary: URL?
            bot.transcribeNote = { file in temporary = file; return "Draft a thank you note." }
            let voice: [String: Any] = ["voice": ["file_id": "speech", "duration": 4, "file_size": 4] as [String: Any]]
            let initial = TelegramAPI.bodies("getFile").count
            bot.handle(message(extra: voice))
            try await settle()
            check(TelegramAPI.bodies("getFile").count == initial, "disabled voice review avoids downloads")
            bot.enableVoiceNotes(true)
            bot.handle(message(extra: doc("staged-before-voice")))
            try await wait { TelegramAPI.bodies("getFile").contains { $0["file_id"] as? String == "staged-before-voice" } }
            try await settle()
            bot.handle(message(extra: voice))
            try await wait { TelegramAPI.option("Start background task") != nil }
            func voiceMessage() -> Int {
                TelegramAPI.bodies("sendMessage").last { ($0["text"] as? String)?.hasPrefix("Voice note · review") == true }!["_responseMessageID"] as! Int
            }
            func choose(_ key: String, _ messageID: Int, _ person: Int = 42) {
                bot.handleTap(["id": UUID().uuidString, "from": ["id": person, "is_bot": false] as [String: Any],
                               "message": message(extra: ["message_id": messageID]), "data": key])
            }
            let first = voiceMessage()
            let start = TelegramAPI.option("Start background task")!
            try await settle()
            check(temporary != nil && !FileManager.default.fileExists(atPath: temporary!.path), "remove voice audio before review")
            choose(start, first + 1)
            choose(start, first, 55)
            check(store.records.isEmpty && worker.submitted.isEmpty, "voice waits for exact sender and review message")
            let quote: [String: Any] = ["message_id": first, "from": ["is_bot": true], "text": "Voice note · review\nDraft a thank you note."]
            bot.handle(message("Summarize project notes", extra: ["reply_to_message": quote]))
            try await wait { voiceMessage() != first }
            try await settle()
            choose(start, first)
            check(store.records.isEmpty, "correcting a voice request invalidates the original")
            let replacement = TelegramAPI.option("Start background task")!
            choose(replacement, voiceMessage())
            choose(replacement, voiceMessage())
            try await wait { worker.submitted.count == 1 }
            check(worker.submitted == ["Summarize project notes"] && worker.modes == [true] && store.records.first?.foregroundForbidden == true && worker.selectedFiles.isEmpty,
                  "reviewed request starts once with foreground prohibited")
            worker.complete()
            bot.handle(message(extra: voice))
            try await wait { TelegramAPI.option("Start background task") != replacement }
            try await settle()
            bot.enableVoiceNotes(false)
            choose(TelegramAPI.option("Start background task")!, voiceMessage())
            check(worker.submitted.count == 1, "disabling voice invalidates review")
        }
        do {
            let (bot, worker, store) = bridge()
            var locked = true
            bot.desktopLocked = { locked }
            bot.handle(message("foreground: Open the planning app"))
            try await wait { store.queued.first?.requiresReview == true }
            let item = store.queued.first!
            check(worker.submitted.isEmpty && item.reviewReason?.contains("locked") == true, "defer foreground requests during lock")
            bot.handle(message("/run " + item.shortID))
            try await settle()
            check(worker.submitted.isEmpty && store.queued.first?.requiresReview == true, "manual retry cannot bypass lock")
            locked = false
            try await settle()
            check(worker.submitted.isEmpty, "unlock does not automatically execute")
            bot.handle(message("/run " + item.shortID))
            try await wait { worker.submitted.count == 1 }
            check(worker.modes == [false], "explicit review starts original request after unlock")
            locked = true
            bot.handle(message("/screenshot"))
            try await wait { TelegramAPI.texts().contains { $0.contains("before requesting a screenshot") } }
            check(worker.captures == 0, "lock blocks screenshots")
            store.finish(item.id, ok: false, answer: "Mac locked", interrupted: true)
            check(store.recovery.contains { $0.id == item.id && $0.state == .interrupted }, "interrupted tasks stay recoverable")
        }
        do {
            let (bot, worker, store) = bridge()
            var drafts = [String]()
            var reviewed: Scheduler.Item?
            bot.saveAgentDraft = { raw in drafts.append(raw); return true }
            bot.openScheduleDraft = { item in reviewed = item; return true }
            let now = Int(Date().timeIntervalSince1970) + 5
            func sendDraft(_ text: String, _ id: Int, extra: [String: Any] = [:], chat: Int = 42) {
                bot.handle(message(text, extra: ["message_id": id, "date": now].merging(extra) { _, value in value }, chat: chat))
            }
            let schedule = "/schedule every weekday at 9am | Review sprint notes"
            sendDraft("/agent Sam: Ask about Friday", 101)
            sendDraft(schedule, 102)
            check(drafts.isEmpty && bot.scheduleProposal == nil, "workspace commands require local opt-in")
            bot.enableWorkspaceDrafts(true)
            sendDraft("/agent Sam: stale", 103, extra: ["date": now - 60])
            sendDraft("/agent Sam: quoted", 104, extra: ["reply_to_message": ["message_id": 31]])
            sendDraft("/agent Sam: forwarded", 105, extra: ["forward_origin": ["type": "user"]])
            sendDraft("/agent Sam: foreign", 106, chat: 74)
            sendDraft("/agent Sam: attached", 107, extra: doc("fake"))
            sendDraft("/agent@wrongbot Sam: wrong bot", 108)
            sendDraft("/agent Sam: PRIVATE-TEST", 109)
            sendDraft("/schedule tomorrow at 9am | PRIVATE-TEST", 110)
            sendDraft("/schedule missing separator", 111)
            bot.desktopLocked = { true }
            sendDraft(schedule, 112)
            sendDraft("/agent Sam: locked", 113)
            check(drafts.isEmpty && bot.scheduleProposal == nil, "unsafe, unowned, malformed and pre-consent drafts rejected")
            bot.desktopLocked = { false }
            sendDraft("/agent Sam: Ask about Friday", 114)
            sendDraft("/agent Sam: Ask about Friday", 114)
            check(drafts == ["@Sam: Ask about Friday"], "agent command delivers a single addressed draft")
            sendDraft(schedule, 115)
            sendDraft("/schedule in 1 hour | Replace it", 116)
            let proposed = bot.scheduleProposal
            check(proposed?.rule == .weekdays && proposed?.request == "Review sprint notes" && proposed?.localHour == 9 &&
                  reviewed == nil, "schedule parsed on receipt without saving or overwriting another proposal")
            bot.desktopLocked = { true }
            check(!bot.reviewSchedule() && reviewed == nil, "locked Mac cannot import a schedule")
            bot.desktopLocked = { false }
            check(bot.reviewSchedule() && reviewed == proposed && bot.scheduleProposal == nil && !bot.reviewSchedule(),
                  "one local review opens one schedule editor")
            sendDraft(schedule, 117)
            bot.setAccess(.files)
            sendDraft("/agent Sam: no", 118)
            check(!bot.workspaceDrafts && bot.scheduleProposal == nil && drafts.count == 1 &&
                  store.records.isEmpty && !worker.isRunning, "access changes discard drafts and no command started desktop work")
            bot.setAccess(.paused)
        }
        do {
            let (bot, worker, store) = bridge()
            bot.handle(message("background: review the sprint calendar"))
            try await wait { worker.taskRecordID != nil }
            let id = worker.taskRecordID!
            let short = String(id.uuidString.prefix(8)).lowercased()
            let progress = "Progress #" + short
            let card = "<b>Live</b> #" + short
            worker.narration = "NEVER-IN-NOTICES"
            worker.screenshot = Data("fixture".utf8)
            bot.handle(message("/watch", extra: ["message_id": 200, "reply_to_message": ["message_id": -1]]))
            bot.handle(message("/live nonexistent", extra: ["message_id": 201]))
            bot.desktopLocked = { true }
            bot.handle(message("/live", extra: ["message_id": 202]))
            bot.handle(message("/watch", extra: ["message_id": 203]))
            try await settle()
            check(!TelegramAPI.texts().contains { $0.contains(card) || $0.contains("Watching #" + short) },
                  "locked Mac, stale reply and wrong ID cannot select a run for remote updates")
            bot.desktopLocked = { false }
            bot.handle(message("/live #" + short, extra: ["message_id": 204]))
            bot.handle(message("/watch " + short, extra: ["message_id": 205]))
            try await wait { TelegramAPI.texts().contains { $0.contains(card) } && TelegramAPI.texts().contains { $0.contains("Watching #" + short) } }
            store.update(id, completedSteps: 2)
            bot.refreshCards()
            try await wait { TelegramAPI.texts().contains { $0.hasPrefix(progress) && $0.contains("step 2") } }
            bot.handle(message("/watch " + short, extra: ["message_id": 208]))
            store.update(id, completedSteps: 3)
            bot.refreshCards()
            try await wait { TelegramAPI.cards().contains { $0.contains(card) && $0.contains("step 3") } }
            let notices = TelegramAPI.texts().filter { $0.hasPrefix(progress) }
            check(notices.count == 1 && !notices[0].contains("NEVER-IN-NOTICES") && worker.captures == 0 &&
                  TelegramAPI.control(short, .takeover) != nil, "repeated /watch preserves throttling and compact card updates omit photos and narration")
            bot.handle(message("/watch off", extra: ["message_id": 206]))
            bot.handle(message("/live off", extra: ["message_id": 207]))
            try await wait { TelegramAPI.texts().contains { $0.contains("Progress notices off for #" + short) } }
            bot.refreshCards()
            try await wait { worker.captures == 1 }
            check(worker.submitted.count == 1 && worker.notes.isEmpty && worker.answers.isEmpty,
                  "leaving compact mode restores normal card behavior without extra work")
            bot.setAccess(.paused)
        }
        print("All Telegram attachment, routing, concurrency and conversation tests passed.")
    }
}
