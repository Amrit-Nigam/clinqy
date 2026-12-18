import Foundation

/// One typed table of the model-facing actions: which arguments each action reads, which operations it supports and
/// how it is classified for completion evidence. The standalone executor validates against it before any checkpoint
/// or input, so an ignored argument can never change what an action means (for example `op` on a `type`).
enum ActionContract {
    /// Only pin one unambiguous positive result. A prerequisite or an instruction
    /// to wait for a message to disappear is a different task.
    static func clickResult(in request: String) -> String? {
        let task = request.components(separatedBy: "\n\nPrevious Telegram task").first ?? request
        guard let match = task.range(of: #"\bwait\s+for\s+(?:and\s+verify\s+)?(?:the\s+)?(?:exact\s+)?(?:text\s+)?["“][^"“”\r\n]{1,180}["”]"#,
                                     options: [.caseInsensitive, .regularExpression]),
              task[..<match.lowerBound].range(of: #"\b(?:click|tap)\b"#, options: [.caseInsensitive, .regularExpression]) != nil,
              task.range(of: #"\b(?:never|without|avoid|not|don['’]t|unless|if|or)\s+(?:click|tap|wait)\b"#,
                         options: [.caseInsensitive, .regularExpression]) == nil,
              task[match.upperBound...].range(of: #"(?i)^\s*(?:to\s+|or\b)|\bwait\s+for\b"#, options: .regularExpression) == nil,
              let quote = task[match].firstIndex(where: { $0 == "\"" || $0 == "“" }) else { return nil }
        let target = task[task.index(after: quote)..<match.upperBound].dropLast().trimmingCharacters(in: .whitespaces)
        return target.isEmpty ? nil : target
    }

    /// A coordinator may paraphrase the user's individual lines. Preserve a
    /// result requirement only when the child maps to one unique original URL.
    /// This never adds actions or changes the child's navigation target.
    static func parentClickResult(parent: String, child: String) -> String? {
        func url(_ text: String) -> String? {
            guard let range = text.range(of: #"https?://[^\s]+"#, options: [.caseInsensitive, .regularExpression]),
                  text[range.upperBound...].range(of: #"https?://"#, options: [.caseInsensitive, .regularExpression]) == nil else { return nil }
            return String(text[range])
        }
        guard let link = url(child) else { return nil }
        let current = parent.components(separatedBy: "\n\nPrevious Telegram task").first ?? parent
        let lines = current.components(separatedBy: .newlines).filter { url($0) == link }
        guard lines.count == 1 else { return nil }
        return clickResult(in: lines[0])
    }

    /// A first-turn navigation followed by a result wait can omit the interaction
    /// that produces the result. Ask for a fresh plan, never synthesize a click.
    static func needsTriggerObservation(request: String, actions: [[String: Any]]) -> Bool {
        guard let last = actions.last, (last["do"] as? String)?.lowercased() == "wait",
              let expected = last["for"] as? String, !expected.isEmpty, last["gone"] as? Bool != true,
              let navigation = actions.dropLast().last,
              (navigation["do"] as? String)?.lowercased() == "open_url",
              actions.dropLast(2).allSatisfy({ ($0["do"] as? String) == "plan" }) else { return false }
        // Restrict this to explicit ordering. Waiting for a control to appear
        // before clicking it, or for a document to load, is still useful.
        guard let wait = request.range(of: #"\b(wait|watch)\b"#, options: [.caseInsensitive, .regularExpression]),
              request[wait.upperBound...].localizedCaseInsensitiveContains(expected) else { return false }
        return request[..<wait.lowerBound].range(of: #"\b(click|tap|press|select|choose|type|enter)\b"#,
                                                 options: [.caseInsensitive, .regularExpression]) != nil
    }

    struct Spec {
        /// Arguments the dispatcher reads (besides `do`). nil: not yet enumerated, only the global rules apply.
        let keys: Set<String>?
        /// Supported `op` values; nil when the action has no operation argument.
        let ops: Set<String>?
        init(keys: Set<String>? = nil, ops: Set<String>? = nil) { self.keys = keys; self.ops = ops }
    }

    /// Actions whose dispatcher reads `op`. Anywhere else an `op` is an ignored argument.
    static let opKinds: Set<String> = ["window", "tab", "pdf", "media", "application", "event", "reminder", "files"]

    static let specs: [String: Spec] = [
        "click": Spec(keys: ["id", "x", "y", "text", "nth", "button", "count", "modifiers", "duration_ms", "expect"]),
        "hover": Spec(keys: ["id", "x", "y"]),
        "right_click": Spec(keys: ["id", "x", "y"]),
        "double_click": Spec(keys: ["id", "x", "y"]),
        "drag": Spec(keys: ["id", "x", "y", "to_id", "to_x", "to_y"]),
        "type": Spec(keys: ["id", "label", "text", "submit", "mode", "expect"]),
        "set_state": Spec(keys: ["id", "state", "text", "target"]),
        "set_value": Spec(keys: ["id", "value"]),
        "secondary_action": Spec(keys: ["id", "action"]),
        // plan:true marks the one ask that shows the plan at the plan autonomy level; only its yes approves the plan.
        "ask": Spec(keys: ["question", "options", "sensitive", "plan"]),
        "key": Spec(keys: ["keys", "expect"]),
        "scroll": Spec(keys: ["id", "dir", "direction", "unit", "amount"]),
        "annotate": Spec(keys: ["marks"]),
        "open_app": Spec(keys: ["name"]),
        "open_url": Spec(keys: ["url"]),
        "menu": Spec(keys: ["path"]),
        "delegate": Spec(keys: ["jobs"]),
        "collect": Spec(keys: ["ids", "wait", "timeout"]),
        "image": Spec(keys: ["index", "path", "send", "caption"]),
        "snap": Spec(keys: ["send", "caption"]),
        "look": Spec(keys: ["query", "role"]),
        "plan": Spec(keys: ["steps", "supersede"]),
        "capabilities": Spec(keys: ["query"]),
        "connections": Spec(keys: []),
        "connection_tools": Spec(keys: ["connection", "query"]),
        "connection_call": Spec(keys: ["connection", "tool", "arguments", "step"]),
        "paste_snaps": Spec(keys: []),
        "verify": Spec(keys: ["text", "url", "value", "id", "path", "contains", "seconds", "visual", "user_confirms", "sha256", "min_bytes", "step"]),
        "shell": Spec(keys: ["cmd"]),
        "applescript": Spec(keys: ["script"]),
        "wait": Spec(keys: ["ms", "for", "gone", "timeout", "seconds", "condition"]),
        "application": Spec(keys: ["op", "query", "company", "role", "url", "status", "resume", "notes"],
                            ops: ["find", "check", "list", "show", "record", "update"]),
        "window": Spec(keys: ["op", "x", "y", "w", "h", "width", "height", "title", "on"],
                       ops: ["move", "resize", "minimize", "restore", "fullscreen", "close", "raise"]),
        "tab": Spec(keys: ["op", "id"], ops: ["list", "switch", "close", "look", "read"]),
    ]

    /// Every action name the Mac standalone dispatcher routes. The prompt, parser and dispatcher are checked against it.
    static let supportedKinds: Set<String> = [
        "open_app", "open_url", "click", "hover", "right_click", "double_click", "drag", "type", "key", "choose", "scroll",
        "menu", "window", "tab", "point", "mark", "annotate", "read", "images", "image", "ask", "show", "verify", "assert", "snap",
        "paste_snaps", "pdf", "media", "upload", "review", "application", "email", "extract", "table", "event", "reminder",
        "files", "look", "wait", "recall", "remember", "remember_answer", "autofill", "think", "schedule", "dictionary",
        "applescript", "shell", "parallel_browser", "calendar", "set_state", "delegate", "collect", "plan", "capabilities",
        "set_value", "secondary_action", "connections", "connection_tools", "connection_call",
    ]

    /// Operations that only read. Only these two actions have a read-only `info` operation; `op` on anything else
    /// does not change what the action does and must never lower its classification.
    static func readsOnly(kind: String, op: String) -> Bool {
        (kind == "pdf" || kind == "media") && op.lowercased() == "info"
    }

    static func matchingKinds(_ query: String) -> [String] {
        let terms = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        var ranked: [(kind: String, score: Int)] = []
        for kind in supportedKinds.sorted() {
            let spec = specs[kind]
            let aliases = kind.hasPrefix("connection") ? "integration slack notion google gmail drive sheets mcp"
                : kind == "set_state" ? "slider range checkbox switch numeric value"
                : kind == "look" ? "search filter observation role screenshot"
                : kind == "annotate" ? "draw arrow highlight line ring callout mark label" : ""
            var searchable = [kind, aliases]
            searchable.append(contentsOf: spec?.keys ?? [])
            searchable.append(contentsOf: spec?.ops ?? [])
            let words = searchable.joined(separator: " ")
            var score = 0
            for term in terms where words.contains(term) { score += 1 }
            if terms.isEmpty || score > 0 { ranked.append((kind, score)) }
        }
        ranked.sort { left, right in
            left.score == right.score ? left.kind < right.kind : left.score > right.score
        }
        return ranked.prefix(12).map(\.kind)
    }

    static func describe(matching query: String) -> String {
        matchingKinds(query).map { kind in
            guard let spec = specs[kind] else { return kind + ": use the documented example below; unknown fields are not authorized." }
            return kind + " arguments: " + (spec.keys ?? []).sorted().joined(separator: ", ")
                + (spec.ops.map { "; operations: " + $0.sorted().joined(separator: ", ") } ?? "")
        }.joined(separator: "\n")
    }

    static func sendsImage(_ action: [String: Any]) -> Bool {
        (action["do"] as? String)?.lowercased() == "image" && sendsPhoto(action)
    }

    static func sendsPhoto(_ action: [String: Any]) -> Bool {
        let kind = (action["do"] as? String)?.lowercased()
        return (kind == "image" || kind == "snap") && isBool(action["send"]) && action["send"] as? Bool == true
    }

    static func mayInspectWhilePending(_ action: [String: Any]) -> Bool {
        let kind = (action["do"] as? String ?? "").lowercased()
        if kind == "image" { return !sendsImage(action) }
        if kind == "tab" { return ["list", "look", "read", "switch"].contains(action["op"] as? String ?? "list") }
        return ["images", "verify", "read", "look", "wait", "extract", "recall", "ask", "show", "point", "mark", "annotate",
                "scroll", "assert", "review", "think", "plan", "capabilities", "connections", "connection_tools"].contains(kind)
    }

    private static func isBool(_ value: Any?) -> Bool {
        guard let n = value as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID()
    }
    private static func isNumber(_ value: Any?) -> Bool {
        guard let n = value as? NSNumber else { return false }
        return CFGetTypeID(n) != CFBooleanGetTypeID() && n.doubleValue.isFinite
    }

    enum AnnotationShape: String, Sendable {
        case arrow, highlight, line, ring, callout
    }

    private static func annotationProblem(_ action: [String: Any]) -> String? {
        guard let marks = action["marks"] as? [[String: Any]], (1...8).contains(marks.count) else {
            return "annotate needs an array of one to eight marks"
        }
        let allowed: Set<String> = ["shape", "label", "id", "x", "y", "w", "h", "to_id", "to_x", "to_y"]
        func validID(_ raw: Any?) -> Bool {
            guard let id = (raw as? String)?.lowercased(), let prefix = id.first, prefix == "w" || prefix == "e",
                  let index = Int(id.dropFirst()), index >= 0 else { return false }
            return id == "\(prefix)\(index)"
        }
        for mark in marks {
            guard Set(mark.keys).isSubset(of: allowed), let raw = mark["shape"] as? String,
                  let shape = AnnotationShape(rawValue: raw) else {
                return "each mark needs shape arrow, highlight, line, ring or callout and documented arguments"
            }
            if let label = mark["label"], (label as? String).map({ !$0.isEmpty && $0.count <= 60 && !$0.contains(where: \.isNewline) }) != true {
                return "an annotation label must be a single line of one to 60 characters"
            }
            if mark["id"] != nil {
                guard validID(mark["id"]), ["x", "y", "w", "h"].allSatisfy({ mark[$0] == nil }) else {
                    return "each mark needs either one current w-id or e-id, or x and y from the latest native screenshot"
                }
            } else {
                guard isNumber(mark["x"]), isNumber(mark["y"]) else { return "each mark needs an id or numeric x and y" }
                for key in ["w", "h"] where mark[key] != nil {
                    guard isNumber(mark[key]), let size = mark[key] as? NSNumber, (2...2048).contains(size.doubleValue) else {
                        return "mark width and height must be between 2 and 2048 screenshot pixels"
                    }
                }
            }
            let hasEnd = ["to_id", "to_x", "to_y"].contains { mark[$0] != nil }
            if hasEnd {
                guard [.arrow, .line].contains(shape) else { return "only arrow and line marks take a second endpoint" }
                if mark["to_id"] != nil {
                    guard validID(mark["to_id"]), mark["to_x"] == nil, mark["to_y"] == nil else {
                        return "a second endpoint needs either to_id or numeric to_x and to_y"
                    }
                } else if !isNumber(mark["to_x"]) || !isNumber(mark["to_y"]) {
                    return "a coordinate endpoint needs both numeric to_x and to_y"
                }
            }
        }
        return nil
    }

    static func browserTypeProblem(_ action: [String: Any], observedLabel: String?, requireLabel: Bool) -> String? {
        guard requireLabel || action["label"] != nil else { return nil }
        guard let id = action["id"] as? String, let observedLabel else {
            return "Web typing needs the intended field's current w-id and label. Inspect the owned page for both."
        }
        guard let label = action["label"] as? String else {
            return "Web typing needs the intended field's label as well as its w-id. Compare the requested field to the current listing."
        }
        func normalized(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        }
        guard normalized(label) == normalized(observedLabel) else {
            return "\(id) is labeled \(observedLabel.debugDescription), but the intended label was \(label.debugDescription). Look again for the intended field."
        }
        return nil
    }

    /// nil when the action is well formed; otherwise why it was refused before any input.
    static func validate(_ action: [String: Any]) -> String? {
        let kind = (action["do"] as? String ?? "").lowercased()
        if action["op"] != nil, !opKinds.contains(kind) {
            return "\(kind) takes no op argument; it was not run. Send it without op"
        }
        guard let spec = specs[kind] else { return nil }
        if let allowed = spec.keys {
            let extra = Set(action.keys).subtracting(allowed.union(["do"]))
            if !extra.isEmpty {
                return "\(kind) does not use \(extra.sorted().joined(separator: ", ")); it was not run. Allowed: "
                    + (allowed.isEmpty ? "none" : allowed.sorted().joined(separator: ", "))
            }
        }
        if let why = ActionExpectation.problem(action["expect"]) { return why }
        if let ops = spec.ops, let raw = action["op"] {
            guard let op = raw as? String, ops.contains(op.lowercased()) else {
                return "\(kind) op must be one of: " + ops.sorted().joined(separator: ", ")
            }
        }
        switch kind {
        case "annotate":
            return annotationProblem(action)
        case "image", "snap":
            if action["send"] != nil, !isBool(action["send"]) { return "\(kind) send must be true or false" }
        case "scroll":
            if action["dir"] != nil, action["direction"] != nil { return "scroll takes dir or direction, not both" }
            guard action["dir"] != nil || action["direction"] != nil else { return "scroll needs dir: up, down, left or right" }
            if case .failure(let error) = ScrollPlan.parse(action) { return error.message }
        case "window":
            if action["on"] != nil, !isBool(action["on"]) { return "window on must be true or false" }
            if action["on"] != nil, (action["op"] as? String)?.lowercased() != "fullscreen" { return "window on only applies to op fullscreen" }
        case "type":
            if let rawLabel = action["label"] {
                guard let label = rawLabel as? String, label.utf8.count <= 400,
                      let id = action["id"] as? String, id.lowercased().hasPrefix("w"),
                      let index = Int(id.dropFirst()), index >= 0 else {
                    return "type label requires a browser w-id and a string of at most 400 bytes"
                }
            }
            if action["submit"] != nil, !isBool(action["submit"]) { return "type submit must be true or false" }
            if let mode = action["mode"] {
                guard let name = (mode as? String)?.lowercased(), TextEditMode(rawValue: name) != nil else { return "type mode must be replace, insert or append" }
                if name != "replace", action["submit"] as? Bool == true { return "type mode \(name) cannot submit; press return in a separate key action" }
            }
        case "look":
            for key in ["query", "role"] where action[key] != nil {
                guard let text = action[key] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.count <= 200 else { return "look \(key) must be a nonempty string of at most 200 characters" }
            }
        case "set_value":
            guard let id = action["id"] as? String, id.hasPrefix("e") else { return "set_value needs a native element's e-id" }
            guard (action["value"] as? String).map({ !$0.isEmpty && $0.count <= 1000 }) == true || isNumber(action["value"]) else {
                return "set_value needs value: text or a finite number"
            }
        case "secondary_action":
            guard let id = action["id"] as? String, id.hasPrefix("e") else { return "secondary_action needs a native element's e-id" }
            guard let name = action["action"] as? String, name.hasPrefix("AX"), name.count <= 64 else {
                return "secondary_action needs action: one of the element's AX action names (e.g. AXShowMenu, AXIncrement)"
            }
        case "set_state":
            guard action["id"] is String else { return "set_state needs the control's id" }
            guard isBool(action["state"]) || isNumber(action["state"]) || (action["state"] as? String).map({ !$0.isEmpty && $0.count <= 128 }) == true else { return "set_state needs state: on, off or a finite number" }
            if (action["id"] as? String)?.hasPrefix("w") == true, !isNumber(action["state"]) { return "Browser set_state requires a finite numeric HTML range value" }
        case "wait":
            for key in ["ms", "seconds", "timeout"] where action[key] != nil {
                guard isNumber(action[key]), ((action[key] as? NSNumber)?.doubleValue ?? -1) >= 0 else { return "wait \(key) must be a finite non-negative number" }
            }
            if action["seconds"] != nil, action["timeout"] != nil { return "wait takes seconds or timeout, not both" }
            if action["gone"] != nil, !isBool(action["gone"]) { return "wait gone must be true or false" }
            if let raw = action["condition"] {
                guard action["for"] == nil, action["gone"] == nil, action["ms"] == nil,
                      let condition = raw as? [String: Any], let type = condition["kind"] as? String,
                      ["ready", "url", "element"].contains(type) else { return "wait condition needs kind ready, url or element; do not combine with for/gone/ms" }
                let allowed: Set<String> = type == "ready" ? ["kind"] : type == "url" ? ["kind", "text"] : ["kind", "id", "state"]
                guard Set(condition.keys).isSubset(of: allowed) else { return "wait condition contains unsupported arguments" }
                if type == "url", (condition["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                    return "wait url condition needs a nonempty URL substring in text"
                }
                if type == "element" {
                    guard let id = condition["id"] as? String, id.hasPrefix("w"), let index = Int(id.dropFirst()), index >= 0,
                          let state = condition["state"] as? String, ["visible", "enabled", "gone"].contains(state) else {
                        return "wait element condition needs a current w-id and state visible, enabled or gone"
                    }
                }
            } else {
                if action["gone"] != nil, action["for"] == nil { return "wait gone needs a for text" }
                if let text = action["for"], (text as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false { return "wait for must be nonempty text" }
            }
        case "click", "hover", "right_click", "double_click", "drag":
            let byID = action["id"] != nil, byText = action["text"] != nil
            let byPoint = action["x"] != nil || action["y"] != nil
            if [byID, byText, byPoint].filter({ $0 }).count > 1 {
                return "\(kind) needs exactly one target: id, text or x+y; other target fields would be ignored"
            }
            if byPoint, !(isNumber(action["x"]) && isNumber(action["y"])) { return "\(kind) needs numeric x and y" }
            if kind == "click", case .failure(let error) = ClickOptions.parse(action) { return error.message }
            if kind == "drag", action["to_id"] != nil, action["to_x"] != nil || action["to_y"] != nil {
                return "drag needs one destination: to_id or to_x+to_y"
            }
        case "plan":
            guard let steps = action["steps"] as? [String], (!steps.isEmpty || action["supersede"] != nil), steps.count <= 32,
                  steps.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 500 }) else {
                return "plan needs 1–32 short outcome strings (at most 500 bytes each)"
            }
            if let supersede = action["supersede"], !(supersede is [String]) { return "plan supersede must contain checklist ids" }
        case "capabilities":
            if let query = action["query"], !(query is String) { return "capabilities query must be text" }
        case "connection_tools", "connection_call":
            guard let connection = action["connection"] as? String, UUID(uuidString: connection) != nil else {
                return "\(kind) needs a connection ID from connections"
            }
            if let rawQuery = action["query"], (rawQuery as? String).map({ $0.utf8.count <= 120 }) != true {
                return "connection_tools query must be text up to 120 bytes"
            }
            if kind == "connection_call" {
                if let step = action["step"], !(step is String) { return "connection_call step must be a checklist id" }
                guard let tool = action["tool"] as? String,
                      tool.range(of: #"^[A-Za-z0-9_.-]{1,128}$"#, options: .regularExpression) != nil,
                      let args = action["arguments"] as? [String: Any],
                      JSONSerialization.isValidJSONObject(args),
                      let encoded = try? JSONSerialization.data(withJSONObject: args), encoded.count <= 4000 else {
                    return "connection_call needs a discovered tool name and a JSON arguments object up to 4,000 bytes"
                }
            }
        case "verify":
            if let step = action["step"], !(step is String) { return "verify step must be a checklist id" }
            return verifyPredicate(action)
        default: break
        }
        return nil
    }

    /// A verify names exactly one postcondition. Several predicates would otherwise be resolved by a hidden priority,
    /// so a true one could stand in for the others: send one verify per condition instead.
    static func verifyPredicate(_ action: [String: Any]) -> String? {
        var present: [String] = []
        if action["path"] != nil { present.append("path") }
        if action["url"] != nil { present.append("url") }
        if action["value"] != nil { present.append("value") }
        if action["text"] != nil { present.append("text") }
        if action["visual"] != nil { present.append("visual") }
        if action["user_confirms"] != nil { present.append("user_confirms") }
        if present.count > 1 {
            return "verify checks one postcondition (\(present.joined(separator: " and ")) were both given); send one verify action per condition"
        }
        if present.isEmpty { return "verify requires text, an exact url, value with id, a saved-file path, visual (after a fresh look) or user_confirms" }
        if action["value"] != nil, action["id"] == nil { return "verify value needs the field's id" }
        if action["id"] != nil, action["value"] == nil { return "verify id only applies together with value" }
        if (action["sha256"] != nil || action["min_bytes"] != nil), action["path"] == nil { return "verify sha256/min_bytes only apply with path" }
        if action["contains"] != nil, action["path"] == nil { return "verify contains only applies with path" }
        for key in present where !(action[key] is String) { return "verify \(key) must be text" }
        if action["seconds"] != nil, !isNumber(action["seconds"]) { return "verify seconds must be a number" }
        return nil
    }
}

/// Before Return is pressed, the field must hold exactly what was typed. Submitting a changed value cannot be undone.
enum SubmitReadback {
    /// `actual` nil with `unreadable` set means the field cannot be read back (a secure field): the typing itself
    /// was already refused unless the field accepted it, so the submit is not blocked for lack of a value.
    /// `tolerant`: the text went in as the field's own AX value (set_value, or type's background value-write fallback);
    /// then a read-back differing only in whitespace (a trailing newline the app appends) still counts (TextReadback).
    static func allows(expected: String, actual: String?, unreadable: Bool = false, tolerant: Bool = false) -> Bool {
        if let actual { return tolerant ? TextReadback.matches(expected: expected, actual: actual) : actual == expected }
        return unreadable
    }
}

/// Reading back a value written through Accessibility: exactly the written text, or the same text differing only in
/// whitespace (runs collapsed, ends trimmed: a trailing newline, a non-breaking space). Shared by set_value and type's
/// background value-write fallback, so both accept exactly the same read-backs. Empty text never matches non-empty.
enum TextReadback {
    static func matches(expected: String, actual: String) -> Bool {
        if actual == expected { return true }
        let want = normalized(expected)
        return !want.isEmpty && normalized(actual) == want
    }

    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }
}

/// An action's own postcondition, checked locally right after it ran (no model turn): {"expect":{"text":"Added"}},
/// {"expect":{"url":"/cart"}}, {"expect":{"value":"Pune"}}, or {"expect":"Added"} for text.
struct ActionExpectation: Equatable {
    enum Kind: String { case text, url, value }
    let kind: Kind
    let value: String

    func matchesAppearanceWait(_ action: [String: Any]) -> Bool {
        kind == .text && action["for"] as? String == value
            && action["gone"] as? Bool != true && action["condition"] == nil
    }

    /// nil for a well-formed (or absent) expectation; otherwise why it is refused.
    static func problem(_ raw: Any?) -> String? {
        guard let raw else { return nil }
        if let text = raw as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.count > 300 ? "expect text must be 1–300 characters" : nil }
        guard let object = raw as? [String: Any], object.count == 1, let key = object.keys.first, Kind(rawValue: key) != nil else {
            return "expect takes exactly one of text, url or value (e.g. {\"expect\":{\"text\":\"Added to cart\"}})"
        }
        guard let value = object[key] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.count <= 300 else {
            return "expect \(key) must be 1–300 characters of text"
        }
        return nil
    }

    static func parse(_ raw: Any?) -> ActionExpectation? {
        guard problem(raw) == nil else { return nil }
        if let text = raw as? String { return .init(kind: .text, value: text) }
        guard let object = raw as? [String: Any], let key = object.keys.first, let kind = Kind(rawValue: key),
              let value = object[key] as? String else { return nil }
        return .init(kind: kind, value: value)
    }
}
