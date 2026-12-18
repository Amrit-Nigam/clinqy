import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Darwin

/// A clickable/typeable element found in the frontmost app's accessibility tree.
struct UIElementInfo: @unchecked Sendable {
    let id: String
    let role: String
    var label: String
    /// Frame in global top-left-origin coordinates (the same space CGEvent uses).
    let frame: CGRect
    let element: AXUIElement
    /// Content-derived ref (role, subrole, identifier, title, description, window; "~N" for repeats). Unlike the
    /// positional id it survives a sibling appearing, so a re-scan can still find the same control.
    var ref: String = ""
    /// Current value of inputs and toggles, so a diff can show what typing or clicking changed.
    var value: String? = nil
    /// Lives in the focused window's sheet or dialog (listed first: it's what the user has to answer).
    var inDialog: Bool = false
    /// Window and observation that supplied this reference. Positional e-ids are valid only within this observation.
    var observationID: UUID? = nil
    var windowID: CGWindowID? = nil
    /// Accessibility state when the element reports it (nil = not reported, which is not the same as false).
    var enabled: Bool? = nil
    var expanded: Bool? = nil
    var selected: Bool? = nil
    /// Caret (length 0) or selection of a text input, in UTF-16 offsets.
    var selection: NSRange? = nil
    /// Explains bounded observation; never silently presents a truncated tree as complete.
    var observationNotice: String? = nil

    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
}

enum AXEngine {
    static let userName = NSFullUserName()

    static var isTrusted: Bool {
        // Global cap on how long any Accessibility call may block (default is 6 s per call).
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        return AXIsProcessTrusted()
    }

    static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    private static let actionableRoles: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXSearchField", "AXCheckBox",
        "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXTab", "AXComboBox",
        "AXMenuBarItem", "AXDisclosureTriangle", "AXCell", "AXRow", "AXImage", "AXSegmentedControl",
        "AXStaticText", "AXMenuItem", "AXHeading", "AXGroup", "AXSlider", "AXIncrementor", "AXSwitch",
    ]

    nonisolated(unsafe) private static var enabledElectron = Set<pid_t>()

    /// Electron apps (Cursor, VS Code, Slack, Discord…) only publish their UI to Accessibility when asked.
    static func enableManualAccessibility(_ app: NSRunningApplication) {
        guard !enabledElectron.contains(app.processIdentifier) else { return }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        // Remembered only once the app accepted it, so a denied or not-yet-ready request is retried next time.
        if AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
            enabledElectron.insert(app.processIdentifier)
        }
    }

    // MARK: - Scan

    /// Everything the scan needs from one element, fetched in a single round trip.
    private static let scanAttrs = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXTitleAttribute,
        kAXDescriptionAttribute, kAXHelpAttribute, kAXPlaceholderValueAttribute, kAXValueAttribute, kAXIdentifierAttribute,
        kAXEnabledAttribute, kAXExpandedAttribute, kAXSelectedAttribute, kAXSelectedTextRangeAttribute,
    ]
    /// Children read per node; a 5000-file list would otherwise cost more than the whole rest of the window.
    private static let childCap = 200

    /// Collects visible actionable elements from `app`, breadth-first, up to `limit`. A sheet or modal dialog on
    /// the focused window is walked first; the menu bar only when asked (`pressMenu` reaches it by path).
    static func elements(of app: NSRunningApplication, window snapshot: NativeWindowObservation? = nil, limit: Int = 200, menuBar: Bool = false, excludingWebContent: Bool = false) -> [UIElementInfo] {
        if let snapshot, snapshot.pid != app.processIdentifier || snapshot.staleness() != nil { return [] }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.5)

        var roots: [(AXUIElement, Bool)] = []
        let window = snapshot?.element ?? selectedWindow(of: app)
        let dialog = window.flatMap { dialogElement(in: $0) }
        if let dialog, let window, !CFEqual(dialog.element, window) { roots.append((dialog.element, true)) }
        if let window { roots.append((window, dialog.map { CFEqual($0.element, window) } ?? false)) }
        if menuBar, let bar: AXUIElement = attr(root, kAXMenuBarAttribute) { roots.append((bar, false)) }
        let windowTitle = window.flatMap { attr($0, kAXTitleAttribute) as String? } ?? ""
        let observedFrame = snapshot?.frame ?? window.flatMap { frame(of: $0) }

        // Visible means on an actual display: the bounding box of several monitors also covers the gaps between them.
        let displays = NSScreen.screens.map { flipped($0.frame) }
        // Roots are walked one after another (not interleaved), so the sheet's controls come first.
        var pending = ArraySlice(roots.map { (element: $0.0, depth: 0, inDialog: $0.1, parent: -1, inCollection: false) })
        typealias Pending = (element: AXUIElement, depth: Int, inDialog: Bool, parent: Int, inCollection: Bool)
        var queue: [Pending] = []
        var metas: [AXTreeBudget.Node] = []
        var visitCount = 0
        var head = 0
        var found: [UIElementInfo] = []
        var seen = Set<String>(), refCounts: [String: Int] = [:]
        // Gather a little past the limit, then drop the least useful (unlabeled groups, loose text) rather than
        // whatever happened to come last in the walk.
        let limit = min(1200, max(1, limit))
        let candidateBudget = min(10000, max(256, limit * 12))
        let deadline = Date().addingTimeInterval(2)
        var deferred: [Pending] = []
        var visited: [CFHashCode: [AXUIElement]] = [:]
        var truncated = false

        while head < candidateBudget, Date() < deadline, !Task.isCancelled {
            if head == queue.count {
                if let next = pending.popFirst() { queue.append(next) }
                else if !deferred.isEmpty { queue.append(contentsOf: deferred); deferred.removeAll(keepingCapacity: true) }
                else { break }
            }
            let (element, depth, inDialog, parentVisit, inCollection) = queue[head]
            head += 1
            let visit = visitCount
            visitCount += 1
            let hash = CFHash(element)
            guard !(visited[hash]?.contains(where: { CFEqual($0, element) }) ?? false) else { continue }
            visited[hash, default: []].append(element)
            if let dialog, !inDialog, CFEqual(element, dialog.element) { continue }   // already walked first
            let v = attrs(element, scanAttrs)
            let role = v[0] as? String ?? ""
            if actionableRoles.contains(role), let bounds = frame(position: v[2], size: v[3]),
               let observedFrame, !observedFrame.intersects(bounds) { truncated = true }

            if actionableRoles.contains(role), let frame = frame(position: v[2], size: v[3]),
               frame.width > 2, frame.height > 2, ObservationGeometry.intersectsAnyDisplay(frame, displays: displays),
               observedFrame.map({ $0.intersects(frame) }) ?? true {
                // A password field's value never reaches the model: not as its label, not as its value.
                let secure = role == "AXSecureTextField" || v[1] as? String == "AXSecureTextField"
                let raw: Any? = secure ? Safety.redacted(v[8] as? String, role: role, subrole: v[1] as? String) : v[8]
                let label = label(element: element, role: role, title: v[4] as? String, desc: v[5] as? String,
                                  help: v[6] as? String, placeholder: v[7] as? String, value: raw as? String)
                // Unlabeled images/rows/cells are noise; unlabeled inputs are still useful.
                let input = isInput(role)
                let key = "\(role)|\(label)|\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width)),\(Int(frame.height))"
                // Some apps expose one control under several parents; once is enough.
                if (!label.isEmpty || input), seen.insert(key).inserted {
                    let base = stableRef(role: role, subrole: v[1] as? String, identifier: v[9] as? String,
                                         title: v[4] as? String, desc: v[5] as? String, window: windowTitle,
                                         fallback: input ? (v[7] as? String ?? v[6] as? String) : label)
                    let n = (refCounts[base] ?? 0) + 1
                    refCounts[base] = n
                    metas.append(.init(visit: visit, parent: parentVisit, role: role, label: label, enabled: v[10] as? Bool,
                                       visible: true, inCollection: inCollection, inDialog: inDialog, isInput: input))
                    found.append(UIElementInfo(
                        id: "", role: role,
                        label: label.isEmpty ? "(unlabeled \(role.dropFirst(2)))" : label,
                        frame: frame, element: element,
                        ref: n == 1 ? base : "\(base)~\(n)",
                        value: valueText(raw, role: role), inDialog: inDialog, observationID: snapshot?.id, windowID: snapshot?.windowID,
                        enabled: v[10] as? Bool, expanded: v[11] as? Bool, selected: v[12] as? Bool,
                        selection: input && !secure ? textRange(v[13]) : nil))
                }
            }

            // Don't descend into closed menus from the menu bar.
            if role == "AXMenuBarItem" { continue }
            if depth < 30, !(excludingWebContent && role == "AXWebArea") {
                let isCollection = ["AXTable", "AXOutline", "AXList", "AXBrowser"].contains(role)
                let next: [Pending] = children(of: element, role: role).map { ($0, depth + 1, inDialog, visit, inCollection || isCollection) }
                // Finish ordinary controls before walking large tables, lists and outlines.
                if isCollection { deferred.append(contentsOf: next) }
                else { queue.append(contentsOf: next) }
                if next.count == childCap { truncated = true }
            } else if depth >= 30 {
                truncated = true
            }
        }
        truncated = truncated || head < queue.count || !pending.isEmpty || !deferred.isEmpty || found.count > limit
        // Compact the candidates (merge loose text, drop redundant wrappers and empty disabled nodes), then spend the
        // node budget on visible controls first. Ids are assigned after this, so each still maps to its own element.
        let plan = AXTreeBudget.compact(metas, limit: limit)
        if plan.droppedAny || found.count > limit {
            found = plan.keep.map { i in
                var e = found[i]
                if let merged = plan.mergedLabels[i] { e.label = merged }
                return e
            }
        }
        let notice = truncated ? "Accessibility observation is bounded; some controls are not shown. Scroll the relevant panel or observe again before assuming a control is absent." : nil
        snapshot?.diagnostics.setNotice(notice)
        return found.enumerated().map { i, e in
            UIElementInfo(id: "e\(i)", role: e.role, label: e.label, frame: e.frame, element: e.element,
                          ref: e.ref, value: e.value, inDialog: e.inDialog, observationID: e.observationID, windowID: e.windowID,
                          enabled: e.enabled, expanded: e.expanded, selected: e.selected, selection: e.selection, observationNotice: notice)
        }
    }

    /// A CFRange-valued Accessibility attribute as an NSRange.
    private static func textRange(_ raw: Any?) -> NSRange? {
        guard let raw, CFGetTypeID(raw as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(raw as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    static func selection(of element: AXUIElement) -> NSRange? {
        textRange(attr(element, kAXSelectedTextRangeAttribute) as CFTypeRef?)
    }

    /// Selects `range` in a text element and reads the selection back (nil = refused or didn't stick).
    static func select(_ range: NSRange, in element: AXUIElement) -> String? {
        var cf = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &cf) else { return nil }
        let err = AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value)
        guard err == .success || err == .cannotComplete, selection(of: element) == range else { return nil }
        return selectedText(of: element)
    }

    static func selectedText(of element: AXUIElement) -> String? { attr(element, kAXSelectedTextAttribute) }
    static func textValue(of element: AXUIElement) -> String? { attr(element, kAXValueAttribute) }

    /// The character formatting of `range` as Accessibility reports it (AXAttributedStringForRange): one span per
    /// attribute run, with the font's real traits when the font resolves. nil = the app doesn't expose it.
    static func formattingSpans(of element: AXUIElement, range: NSRange) -> [TextFormatting.Span]? {
        guard range.length > 0 else { return nil }
        var cf = CFRange(location: range.location, length: range.length)
        guard let param = AXValueCreate(.cfRange, &cf) else { return nil }
        var raw: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXAttributedStringForRangeParameterizedAttribute as CFString, param, &raw) == .success,
              let attributed = raw as? NSAttributedString, attributed.length > 0 else { return nil }
        var spans: [TextFormatting.Span] = []
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attrs, _, _ in
            var span = TextFormatting.Span()
            if let font = attrs[NSAttributedString.Key("AXFont")] as? [String: Any] {
                span.fontName = font["AXFontName"] as? String
                let size = (font["AXFontSize"] as? NSNumber)?.doubleValue ?? 12
                if let name = span.fontName, let resolved = NSFont(name: name, size: size) {
                    let traits = NSFontManager.shared.traits(of: resolved)
                    span.boldTrait = traits.contains(.boldFontMask)
                    span.italicTrait = traits.contains(.italicFontMask)
                }
            }
            func flag(_ key: String) -> Bool {
                let v = attrs[NSAttributedString.Key(key)]
                if let n = v as? NSNumber { return n.intValue != 0 }
                return v != nil
            }
            span.underline = flag("AXUnderline")
            span.strikethrough = flag("AXStrikethrough")
            spans.append(span)
        }
        return spans
    }

    /// Short state flags worth showing the model: only what differs from the unremarkable default.
    static func stateFlags(_ e: UIElementInfo) -> String {
        var flags: [String] = []
        if e.enabled == false { flags.append("disabled") }
        if e.expanded == true { flags.append("expanded") } else if e.expanded == false { flags.append("collapsed") }
        if e.selected == true { flags.append("selected") }
        if let r = e.selection, isInput(e.role) { flags.append(r.length == 0 ? "caret@\(r.location)" : "selection \(r.location)+\(r.length)") }
        return flags.isEmpty ? "" : " [" + flags.joined(separator: ", ") + "]"
    }

    private static func isInput(_ role: String) -> Bool {
        role == "AXTextField" || role == "AXTextArea" || role.contains("Search") || role == "AXComboBox"
    }

    /// How much a line is worth to the model when space runs out: controls over rows over loose text over groups.
    static func priority(_ e: UIElementInfo) -> Int {
        let base: Int
        switch e.role {
        case "AXGroup": base = e.label.hasPrefix("(unlabeled") ? 0 : 1
        case "AXStaticText", "AXImage": base = 1
        case "AXCell", "AXRow", "AXHeading": base = 2
        default: base = 3
        }
        return e.inDialog ? base + 10 : base
    }

    /// "e12 Button: Send" lines within `budget` characters. Over budget, whole low-value lines go (never a
    /// half-cut label), and a closing note says how many.
    static func listing(_ elements: [UIElementInfo], budget: Int = 8000, refs: Bool = false, window: NativeWindowObservation? = nil) -> String {
        let lines = elements.map { e in
            "\(e.id)\(refs ? " #\(e.ref)" : "") \(e.role.dropFirst(2)): \(e.label)\(stateFlags(e))"
                + (e.value.map { isInput(e.role) && !e.label.contains($0) ? " = \($0.prefix(60).debugDescription)" : "" } ?? "")
        }
        var total = lines.reduce(0) { $0 + $1.count + 1 }
        var dropped = Set<Int>()
        if total > budget {
            for i in elements.indices.sorted(by: { (priority(elements[$0]), -$0) < (priority(elements[$1]), -$1) }) {
                guard total > budget else { break }
                dropped.insert(i)
                total -= lines[i].count + 1
            }
        }
        var text = lines.indices.filter { !dropped.contains($0) }.map { lines[$0] }.joined(separator: "\n")
        if !dropped.isEmpty { text += "\n(\(dropped.count) less important elements not shown)" }
        if let notice = window?.diagnostics.notice ?? elements.first?.observationNotice { text += "\n" + notice }
        return text
    }

    /// Short content hash (FNV-1a: stable across launches, unlike Hasher) of what an element *is*.
    private static func stableRef(role: String, subrole: String?, identifier: String?, title: String?, desc: String?,
                                  window: String, fallback: String?) -> String {
        var parts = [role, subrole ?? "", identifier ?? "", title ?? "", desc ?? "", window]
        // Rows, cells and loose text carry their name in the value or a child; inputs never hash their value.
        if (title ?? "").isEmpty, (desc ?? "").isEmpty, (identifier ?? "").isEmpty { parts.append(fallback ?? "") }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in parts.joined(separator: "\u{1f}").utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(format: "%08x", UInt32(truncatingIfNeeded: hash ^ (hash >> 32)))
    }

    private static func valueText(_ raw: Any?, role: String) -> String? {
        if let s = raw as? String { return String(s.prefix(200)) }
        if let n = raw as? NSNumber, ["AXCheckBox", "AXRadioButton", "AXSlider", "AXIncrementor"].contains(role) { return n.stringValue }
        return nil
    }

    /// Finds an element by positional id ("e12") or stable ref ("#1a2b3c4d", "1a2b3c4d~2").
    static func lookup(_ id: String, in elements: [UIElementInfo]) -> UIElementInfo? {
        let key = id.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        return elements.first { $0.ref == key } ?? elements.first { $0.id.caseInsensitiveCompare(key) == .orderedSame }
    }

    /// A fresh scan may resolve a semantic ref only when it is unique. Numbered duplicates are observation-local.
    static func twin(of wanted: UIElementInfo, in elements: [UIElementInfo]) -> UIElementInfo? {
        guard !wanted.ref.isEmpty else { return nil }
        let base = wanted.ref.split(separator: "~").first.map(String.init) ?? ""
        let matches = elements.filter { $0.ref == base || $0.ref.hasPrefix(base + "~") }
        return matches.count == 1 && !wanted.ref.contains("~") ? matches[0] : nil
    }

    /// Children, at most `childCap`. Long tables and lists hand over their visible rows instead, since the first
    /// 200 of a scrolled list are usually off screen.
    private static func children(of element: AXUIElement, role: String, cap: Int = childCap) -> [AXUIElement] {
        let collections = ["AXTable", "AXOutline", "AXList", "AXBrowser"]
        // Visible children are useful even when the total list fits in the cap (a scrolled list
        // can contain off-screen rows before its visible controls).
        if collections.contains(role) {
            let visible: [AXUIElement]? = attr(element, kAXVisibleRowsAttribute) ?? attr(element, kAXVisibleChildrenAttribute)
            if let visible, !visible.isEmpty { return Array(visible.prefix(cap)) }
        }
        var values: CFArray?
        var kids: [AXUIElement] = []
        if AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, cap, &values) == .success {
            kids = values as? [AXUIElement] ?? []
        }
        // NSOpenPanel/Finder column views may publish file controls through AXContents.
        if kids.count < cap, let contents: [AXUIElement] = attr(element, "AXContents") {
            for child in contents.prefix(cap - kids.count) where !kids.contains(where: { CFEqual($0, child) }) { kids.append(child) }
        }
        return kids
    }

    // MARK: - Sheets and dialogs

    /// What the focused window is asking: a sheet on it, or the window itself being a modal dialog.
    static func dialog(of app: NSRunningApplication) -> (kind: String, title: String)? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = mainWindow(root), let found = dialogElement(in: window) else { return nil }
        var title: String = attr(found.element, kAXTitleAttribute) ?? ""
        if title.isEmpty {
            // Alerts carry their question as static text: the first one asking something, else the longest.
            var texts: [String] = [], queue = [found.element], head = 0
            while head < queue.count, head < 60 {
                let v = attrs(queue[head], [kAXRoleAttribute, kAXValueAttribute])
                head += 1
                if v[0] as? String == "AXStaticText", let s = v[1] as? String, !s.isEmpty { texts.append(s) }
                queue.append(contentsOf: children(of: queue[head - 1], role: "", cap: 30))
            }
            title = texts.first { $0.contains("?") } ?? texts.max { $0.count < $1.count } ?? ""
        }
        return (found.kind, String(title.prefix(120)))
    }

    /// A sheet with its own WindowServer identity is the input/capture target, not its parent.
    static func selectedWindow(of app: NSRunningApplication) -> AXUIElement? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let selected = mainWindow(root) else { return nil }
        if let sheet = dialogElement(in: selected)?.element, windowID(of: sheet) != nil { return sheet }
        return selected
    }

    private static func mainWindow(_ root: AXUIElement, orFirst: Bool = true) -> AXUIElement? {
        attr(root, kAXFocusedWindowAttribute)
            ?? (orFirst ? (attr(root, kAXWindowsAttribute) as [AXUIElement]?)?.first : nil)
    }

    /// A newly opened modal invalidates actions aimed at its owner, even if the owner has not moved.
    static func blockingDialog(in window: AXUIElement) -> AXUIElement? {
        guard let dialog = dialogElement(in: window)?.element, !CFEqual(dialog, window),
              windowID(of: dialog) != windowID(of: window) else { return nil }
        return dialog
    }

    private static func dialogElement(in window: AXUIElement) -> (kind: String, element: AXUIElement)? {
        if (attr(window, kAXRoleAttribute) as String?) == "AXSheet" { return ("sheet", window) }
        for child in children(of: window, role: "", cap: 60) where (attr(child, kAXRoleAttribute) as String?) == "AXSheet" {
            return ("sheet", child)
        }
        let subrole: String = attr(window, kAXSubroleAttribute) ?? ""
        // Some main windows (Notes) call themselves AXDialog too; a real one is modal or has no minimize button.
        if subrole == "AXSystemDialog" || (attr(window, kAXModalAttribute) as Bool?) == true
            || (subrole == "AXDialog" && (attr(window, kAXMinimizeButtonAttribute) as AXUIElement?) == nil) {
            return ("dialog", window)
        }
        return nil
    }

    // MARK: - Reading

    private static func label(of element: AXUIElement, role: String) -> String {
        let v = attrs(element, [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXPlaceholderValueAttribute, kAXValueAttribute])
        return label(element: element, role: role, title: v[0] as? String, desc: v[1] as? String,
                     help: v[2] as? String, placeholder: v[3] as? String, value: Safety.redacted(v[4] as? String, of: element))
    }

    private static func label(element: AXUIElement, role: String, title: String?, desc: String?, help: String?,
                              placeholder: String?, value: String?) -> String {
        var parts: [String] = []
        for s in [title, desc, help, placeholder] {
            if let s, !s.isEmpty, !parts.contains(s) { parts.append(s) }
        }
        if parts.isEmpty {
            let input = isInput(role)
            let fallback = AXLabelFallback.name(isInput: input, value: value) {
                guard let titleEl: AXUIElement = attr(element, kAXTitleUIElementAttribute) else { return nil }
                if !input { return attr(titleEl, kAXValueAttribute) ?? attr(titleEl, kAXTitleAttribute) }
                // Follow the declared caption only inside the field's process. Never use another input's value as its label.
                var fieldPID: pid_t = 0
                var titlePID: pid_t = 0
                guard !CFEqual(element, titleEl),
                      AXUIElementGetPid(element, &fieldPID) == .success,
                      AXUIElementGetPid(titleEl, &titlePID) == .success, fieldPID == titlePID else { return nil }
                let label = attrs(titleEl, [kAXRoleAttribute, kAXTitleAttribute, kAXValueAttribute])
                return AXLabelFallback.relatedTitle(role: label[0] as? String, title: label[1] as? String, value: label[2] as? String)
            }
            if let fallback { parts.append(fallback) }
        }
        // Rows and cells often keep their text in a child static text.
        if parts.isEmpty, role == "AXCell" || role == "AXRow" {
            for child in children(of: element, role: role, cap: 4) {
                if let v: String = attr(child, kAXValueAttribute), !v.isEmpty { parts.append(v); break }
            }
        }
        let joined = parts.joined(separator: " — ")
            .replacingOccurrences(of: "\n", with: " ")
        let cleaned = stripFormatControls(joined)
        // Apps call the user's own chat "You"; name it so models can match "message amrit nigam".
        let named = cleaned.replacingOccurrences(of: #"with You\b"#, with: "with \(userName) (You)", options: .regularExpression)
        return String(named.prefix(140))
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        let v = attrs(element, [kAXPositionAttribute, kAXSizeAttribute])
        return frame(position: v[0], size: v[1])
    }

    private static func frame(position: Any?, size: Any?) -> CGRect? {
        guard let p = position, let s = size, CFGetTypeID(p as CFTypeRef) == AXValueGetTypeID(),
              CFGetTypeID(s as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var pos = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pos), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pos, size: sz)
    }

    private static func attr<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    /// Several attributes in one round trip (each separate read is its own IPC to the app); missing ones are nil.
    private static func attrs(_ element: AXUIElement, _ names: [String]) -> [Any?] {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let array = values as? [AnyObject], array.count == names.count else { return names.map { _ in nil } }
        return array.map { v in
            // An attribute the element lacks comes back as an AXValue wrapping the error.
            if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
            return v
        }
    }

    /// Converts a Cocoa (bottom-left origin) rect to global top-left coordinates.
    static func flipped(_ rect: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Title of the focused window and a description of the focused element, for Jev's state.
    static func focusSummary(of app: NSRunningApplication) -> (window: String, focused: String) {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var window = ""
        if let w = mainWindow(root, orFirst: false), let t: String = attr(w, kAXTitleAttribute) {
            window = t
        }
        var focused = "nothing"
        if let f: AXUIElement = attr(root, kAXFocusedUIElementAttribute) {
            let role: String = attr(f, kAXRoleAttribute) ?? "?"
            focused = "\(role.dropFirst(2)): \(label(of: f, role: role))"
        }
        return (window, focused)
    }

    /// Current text value of the focused element, used to verify typing landed.
    static func focusedValue(of app: NSRunningApplication) -> String? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let f: AXUIElement = attr(root, kAXFocusedUIElementAttribute) else { return nil }
        return attr(f, kAXValueAttribute)
    }

    /// The focused value as it may be shown to the model or logged (a password field's is masked).
    static func focusedValueShown(of app: NSRunningApplication) -> String? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let f: AXUIElement = attr(root, kAXFocusedUIElementAttribute) else { return nil }
        return Safety.redacted(attr(f, kAXValueAttribute), of: f)
    }

    static let activityMarker = "◉ Clinqy · "
    private static let fingerprintAttrs = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]

    /// Cheap signature of what's on screen; if it doesn't change after an action, the action missed.
    static func fingerprint(of app: NSRunningApplication) -> Int {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = mainWindow(root, orFirst: false) else { return 0 }
        return fingerprint(of: window)
    }

    /// Content revision of an exact window. It must not silently switch to whichever window is now focused.
    static func fingerprint(of window: AXUIElement) -> Int {
        var hasher = Hasher()
        var queue: [AXUIElement] = [window]
        var head = 0
        // A browser window's toolbar, bookmarks bar, tab strip and the page itself change layout and content continuously
        // (re-rendering pages, lazy lists) without invalidating the click the model planned. Page content is guarded by the
        // extension's document/snapshot tokens and per-element identity checks; here a browser window is identified by its
        // title (which changes when the page navigates or its state changes). Native apps keep their whole tree.
        var pid: pid_t = 0
        AXUIElementGetPid(window, &pid)
        if NSRunningApplication(processIdentifier: pid).map({ Launcher.isBrowser($0) }) == true {
            hasher.combine((attrs(window, fingerprintAttrs)[1] as? String).map { $0.replacingOccurrences(of: Self.activityMarker, with: "") })
            return hasher.finalize()
        }
        while head < queue.count, head < 600 {
            let el = queue[head]
            head += 1
            let v = attrs(el, fingerprintAttrs)
            // Clinqy's own "◉ Clinqy · " title marker (added to the page once it starts working) is not page content.
            for x in v { hasher.combine((x as? String).map { $0.replacingOccurrences(of: Self.activityMarker, with: "") }) }
            if let n = v[3] as? NSNumber { hasher.combine(n) }
            queue.append(contentsOf: children(of: el, role: v[0] as? String ?? ""))
        }
        return hasher.finalize()
    }

    // MARK: - Apps and processes

    /// The app that took the foreground after acting on `target` (a link opening the browser, a share sheet, a
    /// login helper), or nil while `target` is still in front, so the caller can scan that app instead.
    static func handoff(from target: NSRunningApplication) -> NSRunningApplication? {
        var pid: pid_t = 0
        // AX knows the focused app before NSWorkspace's notification catches up.
        if let focused: AXUIElement = attr(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute) {
            AXUIElementGetPid(focused, &pid)
        }
        let front = (pid > 0 ? NSRunningApplication(processIdentifier: pid) : nil) ?? NSWorkspace.shared.frontmostApplication
        guard let front, front.processIdentifier != target.processIdentifier,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        return front
    }

    /// A pid plus when that process started: pids get reused, the pair doesn't.
    struct ProcessIdentity: Equatable, Sendable {
        let pid: pid_t
        let started: UInt64   // µs since 1970
    }

    static func identity(of pid: pid_t) -> ProcessIdentity? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return ProcessIdentity(pid: pid, started: UInt64(info.pbi_start_tvsec) * 1_000_000 + UInt64(info.pbi_start_tvusec))
    }

    static func identity(of app: NSRunningApplication) -> ProcessIdentity? { identity(of: app.processIdentifier) }

    /// False once the process is gone, even if its pid now belongs to something else.
    static func isSameProcess(_ identity: ProcessIdentity) -> Bool { self.identity(of: identity.pid) == identity }

    // MARK: - Input

    static func click(at point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)
        let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        down?.post(tap: .cghidEventTap)
        usleep(15_000)
        up?.post(tap: .cghidEventTap)
    }

    /// Keyboard events go to `pid` when set (so they can't land in whatever window happens to be focused).
    static var targetPid: pid_t?
    /// A background run's app: its keys never go through the system stream, which belongs to the user.
    static var backgroundPid: pid_t?

    private static func post(_ event: CGEvent?, to pid: pid_t? = nil) {
        guard let event else { return }
        if let pid = pid ?? targetPid ?? backgroundPid { event.postToPid(pid) } else { event.post(tap: .cghidEventTap) }
    }

    /// One key press. Down and up are both built before anything is posted and the up is deferred, so a key is
    /// never left held; a chord also ends with a bare modifier release so ⌘/⌥ can't stay latched.
    private static func keystroke(_ key: CGKeyCode, flags: CGEventFlags = [], text: [UniChar]? = nil,
                                  source: CGEventSource?, to pid: pid_t? = nil) {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return }
        for event in [down, up] {
            event.flags = flags
            if let text { event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text) }
        }
        defer {
            post(up, to: pid)
            if !flags.intersection([.maskCommand, .maskAlternate, .maskControl]).isEmpty,
               let release = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: false) {
                release.flags = []
                post(release, to: pid)
            }
        }
        post(down, to: pid)
    }

    enum PressDelivery { case unsupported, delivered, uncertain }

    /// Unsupported is the only safe signal for another input route. Timeouts may occur after the app applied it.
    static func axPressDelivery(_ element: AXUIElement) -> PressDelivery {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return .uncertain }
        guard (names as? [String] ?? []).contains(kAXPressAction as String) else { return .unsupported }
        switch AXUIElementPerformAction(element, kAXPressAction as CFString) {
        case .success: return .delivered
        case .actionUnsupported: return .unsupported
        default: return .uncertain
        }
    }

    static func axPress(_ element: AXUIElement) -> Bool {
        if case .delivered = axPressDelivery(element) { return true }
        return false
    }

    private static func actions(of element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return names as? [String] ?? []
    }

    /// Gives keyboard focus to a text box through Accessibility.
    static func focus(_ element: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    /// Read back the exact focus target (or its editable descendant), never merely "some text field".
    static func focusedWithin(_ target: AXUIElement, in app: NSRunningApplication) -> Bool {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let focused: AXUIElement = attr(root, kAXFocusedUIElementAttribute),
              let role: String = attr(focused, kAXRoleAttribute),
              ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXWebArea"].contains(role) else { return false }
        var current: AXUIElement? = focused
        for _ in 0..<16 {
            guard let item = current else { break }
            if CFEqual(item, target) { return true }
            current = attr(item, kAXParentAttribute)
        }
        return false
    }

    // MARK: - Keyboard layout

    struct KeyStroke { let code: CGKeyCode; let flags: CGEventFlags }

    /// Keys that mean the same on every layout.
    private static let fixedKeys: [Character: KeyStroke] = [
        " ": .init(code: 0x31, flags: []), "\n": .init(code: 0x24, flags: []), "\r": .init(code: 0x24, flags: []),
        "\t": .init(code: 0x30, flags: []),
    ]

    /// US-layout key for each printable ASCII character, used when the real layout can't be read.
    private static let usKeys: [Character: KeyStroke] = {
        var map: [Character: KeyStroke] = [:]
        let plain: [(String, CGKeyCode)] = [
            ("a", 0x00), ("s", 0x01), ("d", 0x02), ("f", 0x03), ("h", 0x04), ("g", 0x05), ("z", 0x06), ("x", 0x07),
            ("c", 0x08), ("v", 0x09), ("b", 0x0B), ("q", 0x0C), ("w", 0x0D), ("e", 0x0E), ("r", 0x0F), ("y", 0x10),
            ("t", 0x11), ("1", 0x12), ("2", 0x13), ("3", 0x14), ("4", 0x15), ("6", 0x16), ("5", 0x17), ("=", 0x18),
            ("9", 0x19), ("7", 0x1A), ("-", 0x1B), ("8", 0x1C), ("0", 0x1D), ("]", 0x1E), ("o", 0x1F), ("u", 0x20),
            ("[", 0x21), ("i", 0x22), ("p", 0x23), ("l", 0x25), ("j", 0x26), ("'", 0x27), ("k", 0x28), (";", 0x29),
            ("\\", 0x2A), (",", 0x2B), ("/", 0x2C), ("n", 0x2D), ("m", 0x2E), (".", 0x2F), ("`", 0x32),
        ]
        let shifted: [Character: Character] = [
            "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
            "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
        ]
        for (ch, code) in plain {
            let c = Character(ch)
            map[c] = .init(code: code, flags: [])
            if c.isLetter { map[Character(ch.uppercased())] = .init(code: code, flags: .maskShift) }
        }
        for (ch, base) in shifted { if let k = map[base] { map[ch] = .init(code: k.code, flags: .maskShift) } }
        return map
    }()

    nonisolated(unsafe) private static var layoutCache: (id: String, keys: [Character: KeyStroke])?

    /// Character → key on the user's current layout (AZERTY, QWERTZ, Dvorak…), from UCKeyTranslate, built once
    /// per layout. nil when the layout has no Unicode table, or off the main thread before the first read
    /// (HIToolbox asserts if asked from elsewhere).
    static func layoutKeys() -> [Character: KeyStroke]? {
        guard Thread.isMainThread else { return layoutCache?.keys }
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let idPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        let id = Unmanaged<CFString>.fromOpaque(idPtr).takeUnretainedValue() as String
        if let cache = layoutCache, cache.id == id { return cache.keys }
        guard let dataPtr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData),
              let bytes = CFDataGetBytePtr(Unmanaged<CFData>.fromOpaque(dataPtr).takeUnretainedValue()) else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let kbdType = UInt32(LMGetKbdType())
        var keys: [Character: KeyStroke] = [:]
        // Plain keys win over Shift, Shift over Option: the simplest way to type each character.
        let states: [(UInt32, CGEventFlags)] = [(0, []), (UInt32(shiftKey >> 8), .maskShift),
                                                (UInt32(optionKey >> 8), .maskAlternate),
                                                (UInt32((shiftKey | optionKey) >> 8), [.maskShift, .maskAlternate])]
        for (mods, flags) in states {
            for code in UInt16(0)..<128 {
                var dead: UInt32 = 0, length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                guard UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), mods, kbdType, 0,
                                     &dead, chars.count, &length, &chars) == noErr,
                      dead == 0, length == 1, chars[0] >= 0x20, chars[0] != 0x7F else { continue }   // skip dead and control keys
                let ch = Character(String(utf16CodeUnits: chars, count: 1))
                if keys[ch] == nil { keys[ch] = .init(code: CGKeyCode(code), flags: flags) }
            }
        }
        layoutCache = (id, keys)
        return keys
    }

    /// The key for `ch`: layout-aware when the layout is readable, US otherwise.
    private static func stroke(for ch: Character) -> KeyStroke? {
        if let k = fixedKeys[ch] { return k }
        if let keys = layoutKeys() { return keys[ch] }
        return usKeys[ch]
    }

    /// Types text one character at a time the way a keyboard does: the real key on the user's layout (with
    /// Shift/Option when needed) plus the character itself, so apps that read key codes and apps that read text
    /// both get it right. Characters no key makes (emoji, other scripts) go as text alone.
    static func type(_ text: String) {
        guard !Task.isCancelled else { return }
        let source = CGEventSource(stateID: .combinedSessionState)
        for ch in text {
            let k = stroke(for: ch) ?? KeyStroke(code: 0, flags: [])
            keystroke(k.code, flags: k.flags, text: Array(String(ch).utf16), source: source)
            usleep(4_000)
        }
    }

    /// Enters text reliably: short text is typed, longer text is pasted (fast keystroke bursts get dropped),
    /// with the user's clipboard restored afterwards.
    static func enter(_ text: String) {
        guard text.count > 12 else { type(text); return }
        paste(text)
    }

    /// Pastes text through the clipboard, restoring what was there.
    static func paste(_ text: String) {
        guard !Task.isCancelled else { return }
        let board = NSPasteboard.general
        let saved = PasteboardSnapshot(board)
        board.clearContents()
        board.setString(text, forType: .string)
        let owned = board.changeCount
        press(shortcutKey("v"), flags: .maskCommand)
        usleep(250_000)
        // Every format comes back, and only if nobody copied something new while the paste was in flight.
        saved.restore(to: board, ifUnchangedSince: owned)
    }

    /// Frame of the app's focused (or first) window.
    static func windowFrame(of app: NSRunningApplication) -> CGRect? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.5)
        return mainWindow(root).flatMap { frame(of: $0) }
    }

    /// Sets the focused text field's value directly (for fields that ignore synthetic keystrokes).
    static func setFocusedValue(_ text: String, in app: NSRunningApplication) -> Bool {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let f: AXUIElement = attr(root, kAXFocusedUIElementAttribute) else { return false }
        return AXUIElementSetAttributeValue(f, kAXValueAttribute as CFString, text as CFString) == .success
    }

    /// Frame of the element that has keyboard focus.
    static func focusedFrame(of app: NSRunningApplication) -> CGRect? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let f: AXUIElement = attr(root, kAXFocusedUIElementAttribute) else { return nil }
        return frame(of: f)
    }

    /// The Dock icon for an app, if it's in the Dock.
    static func dockItem(named name: String) -> (element: AXUIElement, frame: CGRect)? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let root = AXUIElementCreateApplication(dock.processIdentifier)
        let wanted = name.lowercased()
        for list in (attr(root, kAXChildrenAttribute) as [AXUIElement]?) ?? [] {
            for item in (attr(list, kAXChildrenAttribute) as [AXUIElement]?) ?? [] {
                guard let title: String = attr(item, kAXTitleAttribute),
                      stripFormatControls(title).lowercased() == stripFormatControls(wanted),
                      let f = frame(of: item) else { continue }
                return (item, f)
            }
        }
        return nil
    }

    /// True if the focused field holds `text`, allowing for autocorrect, capitalisation and smart punctuation
    /// (or if the field doesn't report its contents at all, as some don't).
    static func fieldHolds(_ text: String, in app: NSRunningApplication) -> Bool {
        guard let value = focusedValue(of: app), !value.isEmpty else { return true }
        return similar(value, text)
    }

    /// Current frame of an element, or nil if it no longer exists.
    static func liveFrame(of element: AXUIElement) -> CGRect? { frame(of: element) }

    /// An annotation follows the same AX object through scroll panes; a recycled row with a
    /// changed name must lose its mark. Keep clipping local to the observed window and panes.
    static func annotationBounds(of target: UIElementInfo, in window: NativeWindowObservation) -> (current: Bool, rect: CGRect?) {
        let element = target.element
        guard let role: String = attr(element, kAXRoleAttribute), role == target.role,
              label(of: element, role: role) == target.label else { return (false, nil) }
        var clipped = frame(of: element)?.intersection(window.frame) ?? .null
        var parent: AXUIElement? = element
        for _ in 0..<32 {
            guard let node = parent else { break }
            if CFEqual(node, window.element) {
                return (true, clipped.width > 2 && clipped.height > 2 ? clipped : nil)
            }
            if let nodeRole: String = attr(node, kAXRoleAttribute), nodeRole == "AXScrollArea",
               let bounds = frame(of: node) { clipped = clipped.intersection(bounds) }
            parent = attr(node, kAXParentAttribute)
        }
        return (false, nil)
    }

    /// On-screen frame of the browser's page area (the largest AXWebArea in the focused window).
    static func webAreaFrame(of app: NSRunningApplication) -> CGRect? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = mainWindow(root, orFirst: false) else { return nil }
        var queue = [window], best: CGRect?, head = 0
        while head < queue.count, head < 1500 {
            let el = queue[head]
            head += 1
            let v = attrs(el, [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute])
            let role = v[0] as? String ?? ""
            if role == "AXWebArea", let f = frame(position: v[1], size: v[2]), f.width > 100 {
                if best.map({ f.width * f.height > $0.width * $0.height }) ?? true { best = f }
                continue   // don't descend into page content
            }
            queue.append(contentsOf: children(of: el, role: role))
        }
        return best
    }

    /// Loose text comparison that tolerates autocorrect, case and punctuation.
    static func similar(_ have: String, _ want: String) -> Bool {
        let clean = { (s: String) in s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let w = clean(want), h = clean(have)
        if w.isEmpty || h.contains(w) { return true }
        // Mostly there (a word autocorrected) counts; a clearly partial or missing text doesn't.
        let common = zip(w, h.suffix(w.count)).filter { $0 == $1 }.count
        return Double(common) / Double(w.count) >= 0.85
    }

    /// Text currently selected in the app's focused element, if any.
    /// Check before both the AX read and any clipboard or browser fallback.
    static func allowsSelectionCapture(in app: NSRunningApplication) -> Bool {
        guard !Safety.screenLocked, Safety.secureInputBlock() == nil,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.2)
        guard let field: AXUIElement = attr(root, kAXFocusedUIElementAttribute) else { return true }
        let protected: Bool = attr(field, "AXProtectedContent") ?? false
        return !protected && !Safety.isSecureField(field)
    }

    static func selectedText(of app: NSRunningApplication) -> String? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let f: AXUIElement = attr(root, kAXFocusedUIElementAttribute),
              !Safety.isSecureField(f), attr(f, "AXProtectedContent") != true,
              let text: String = attr(f, kAXSelectedTextAttribute) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Selection via a synthetic ⌘C, for apps that don't expose it over AX (WhatsApp, Slack, Electron…).
    /// The user's clipboard is restored afterwards. Must run while `app` is still frontmost.
    static func copiedSelection(of app: NSRunningApplication) -> String? {
        copied(from: app) { pb in
            let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return text?.isEmpty == false ? text : nil
        }
    }

    /// All the text of the document in front (Preview, Quick Look…): ⌘A then ⌘C. For documents whose file is
    /// out of reach (e.g. a PDF inside WhatsApp's sandbox, which even `cp` can't copy). Must run while `app` is frontmost.
    static func copiedAll(of app: NSRunningApplication) -> String? {
        keystroke(shortcutKey("a"), flags: .maskCommand, source: CGEventSource(stateID: .privateState), to: app.processIdentifier)
        usleep(150_000)
        return copiedSelection(of: app)
    }

    /// The files selected in Finder (or any app that copies files), read by a ⌘C like copiedSelection —
    /// needs no Automation permission, unlike asking Finder with AppleScript.
    static func copiedFiles(of app: NSRunningApplication) -> [URL] {
        copied(from: app) { pb in
            pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        } ?? []
    }

    /// Presses ⌘C in `app`, reads the pasteboard with `read`, then puts back what the user had copied.
    private static func copied<T>(from app: NSRunningApplication, _ read: (NSPasteboard) -> T?) -> T? {
        let pb = NSPasteboard.general
        let saved = PasteboardSnapshot(pb)
        let before = pb.changeCount
        // A private source ignores the ⌃⌥ the user may still be holding.
        keystroke(shortcutKey("c"), flags: .maskCommand, source: CGEventSource(stateID: .privateState), to: app.processIdentifier)
        let deadline = Date().addingTimeInterval(0.25)
        while pb.changeCount == before, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        guard pb.changeCount != before else { return nil }   // nothing selected → app copied nothing
        let appCopy = pb.changeCount
        let value = read(pb)
        // If the user copied something themselves in the meantime, that copy stays.
        saved.restore(to: pb, ifUnchangedSince: appCopy)
        return value
    }

    /// The file the app's focused window has open (Preview, TextEdit, Pages, Word…), if it says.
    static func documentURL(of app: NSRunningApplication) -> URL? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let w = mainWindow(root), let doc: String = attr(w, kAXDocumentAttribute), let url = URL(string: doc) else { return nil }
        return url
    }

    /// Role and label of whatever is on screen at a point (for recording what the user clicked).
    static func describe(at point: CGPoint) -> (role: String, label: String) {
        let system = AXUIElementCreateSystemWide()
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success,
              let element else { return ("something", "") }
        let role: String = attr(element, kAXRoleAttribute) ?? "AXUnknown"
        var text = label(of: element, role: role)
        // Many click targets are an unlabeled image or text inside a labeled button/row: use the parent's label.
        if text.isEmpty, let parent: AXUIElement = attr(element, kAXParentAttribute) {
            let pr: String = attr(parent, kAXRoleAttribute) ?? ""
            text = label(of: parent, role: pr)
        }
        return (String(role.dropFirst(2)), text)
    }

    /// Role and label of the focused element (for recording where the user typed).
    static func focusedDescription(of app: NSRunningApplication) -> (role: String, label: String) {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let f: AXUIElement = attr(root, kAXFocusedUIElementAttribute) else { return ("field", "") }
        let role: String = attr(f, kAXRoleAttribute) ?? "AXTextField"
        let subrole: String = attr(f, kAXSubroleAttribute) ?? ""
        return (subrole == "AXSecureTextField" ? "AXSecureTextField" : String(role.dropFirst(2)), label(of: f, role: role))
    }

    /// Role of the element with keyboard focus (e.g. "AXTextArea"), if any.
    static func focusedRole(of app: NSRunningApplication) -> String? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let f: AXUIElement = attr(root, kAXFocusedUIElementAttribute) else { return nil }
        return attr(f, kAXRoleAttribute)
    }

    static func pressReturn() { press(0x24) }

    /// Return carrying its character, as typed text does: a Catalyst app (WhatsApp) posted to in the background
    /// takes the typed letters but ignores a bare Return key.
    static func typeReturn() {
        keystroke(0x24, text: [13], source: CGEventSource(stateID: .combinedSessionState))
    }

    /// ⌘N to one app only (a new Finder or browser window for the user), leaving `targetPid` to the run's typing.
    static func pressNewWindow(in pid: pid_t) {
        keystroke(shortcutKey("n"), flags: .maskCommand, source: CGEventSource(stateID: .hidSystemState), to: pid)
    }

    /// Scrolls the app's focused window; positive is up.
    static func scroll(_ lines: Int32, in app: NSRunningApplication) {
        scroll(dy: lines, dx: 0, pixels: false, at: nil, in: app)
    }

    /// One wheel burst at `anchor` (else the window's middle). Positive `dy` scrolls up, positive `dx` left.
    static func scroll(dy: Int32, dx: Int32, pixels: Bool, at anchor: CGPoint?, in app: NSRunningApplication) {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var point = anchor ?? CGPoint(x: 600, y: 400)
        if anchor == nil, let w = mainWindow(root, orFirst: false), let f = frame(of: w) {
            point = CGPoint(x: f.midX, y: f.midY)
        }
        let units: CGScrollEventUnit = pixels ? .pixel : .line
        // In a background run the wheel goes to the app at its window's middle; the pointer stays with the user.
        if backgroundPid == app.processIdentifier {
            let event = CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)
            event?.location = point
            event?.postToPid(app.processIdentifier)
            return
        }
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        let event = CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)
        event?.location = point
        event?.post(tap: .cghidEventTap)
    }

    static func selectAll() { press(shortcutKey("a"), flags: .maskCommand) }

    /// ⌘V on the user's layout (the key the letter V sits on), to the current key target.
    static func pressPaste() { press(shortcutKey("v"), flags: .maskCommand) }

    /// The key a ⌘-shortcut letter sits on for this layout (⌘Z is a different key on AZERTY); US on layouts
    /// without Latin letters, which is what macOS itself does for shortcuts there.
    private static func shortcutKey(_ ch: Character) -> CGKeyCode {
        if let k = layoutKeys()?[ch], k.flags.isEmpty { return k.code }
        return usKeys[ch]?.code ?? 0
    }

    /// Why a shortcut is malformed (unknown token, several keys, only modifiers), or nil. Nothing is pressed for these.
    static func chordProblem(_ combo: String) -> String? {
        if case .failure(let e) = KeyChord.parse(combo) { return e.message }
        return resolve(combo) == nil ? "no key on this keyboard layout produces \(combo.debugDescription)" : nil
    }

    private static func resolve(_ combo: String) -> (key: CGKeyCode, flags: CGEventFlags)? {
        guard case .success(let chord) = KeyChord.parse(combo) else { return nil }
        var flags: CGEventFlags = []
        if chord.modifiers.contains(.command) { flags.insert(.maskCommand) }
        if chord.modifiers.contains(.shift) { flags.insert(.maskShift) }
        if chord.modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if chord.modifiers.contains(.control) { flags.insert(.maskControl) }
        if chord.modifiers.contains(.function) { flags.insert(.maskSecondaryFn) }
        switch chord.key {
        case .named(let code): return (CGKeyCode(code), flags)
        case .character(let ch):
            // A letter or symbol goes to whichever key makes it on this layout (adding Shift/Option if that key needs it).
            guard let k = layoutKeys()?[ch] ?? usKeys[ch] else { return nil }
            flags.formUnion(k.flags)
            return (k.code, flags)
        }
    }

    /// Send a parsed shortcut to one process, with menu equivalents for background Command chords.
    /// Returns uncertainty without a second delivery when an AX menu invocation timed out.
    static func press(combo: String, in app: NSRunningApplication, window: NativeWindowObservation) -> PressDelivery {
        guard !Task.isCancelled, window.pid == app.processIdentifier, window.staleness() == nil,
              let focusedWindow = selectedWindow(of: app), windowID(of: focusedWindow) == window.windowID,
              case .success(let chord) = KeyChord.parse(combo), let resolved = resolve(combo) else { return .unsupported }
        if chord.modifiers.contains(.command), case .character(let character) = chord.key,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            return pressMenuEquivalent(character, modifiers: chord.modifiers, in: app)
        }
        keystroke(resolved.key, flags: resolved.flags, source: CGEventSource(stateID: .privateState), to: app.processIdentifier)
        return .delivered
    }

    private static func pressMenuEquivalent(_ character: Character, modifiers: KeyChord.Modifiers, in app: NSRunningApplication) -> PressDelivery {
        guard !modifiers.contains(.function) else { return .unsupported }
        var expected = 0
        if modifiers.contains(.shift) { expected |= 1 }
        if modifiers.contains(.option) { expected |= 2 }
        if modifiers.contains(.control) { expected |= 4 }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let bar: AXUIElement = attr(root, kAXMenuBarAttribute) else { return .unsupported }
        var queue: [(AXUIElement, Int)] = [(bar, 0)], head = 0
        var matches: [AXUIElement] = []
        let deadline = Date().addingTimeInterval(0.75)
        while head < queue.count, head < 500, Date() < deadline, !Task.isCancelled {
            let (element, depth) = queue[head]; head += 1
            let values = attrs(element, [kAXRoleAttribute, "AXMenuItemCmdChar", "AXMenuItemCmdModifiers", kAXEnabledAttribute])
            if values[0] as? String == "AXMenuItem",
               (values[1] as? String)?.lowercased() == String(character).lowercased(),
               (values[2] as? NSNumber)?.intValue == expected, values[3] as? Bool != false,
               !matches.contains(where: { CFEqual($0, element) }) { matches.append(element) }
            if depth < 8 { queue.append(contentsOf: children(of: element, role: "", cap: 100).map { ($0, depth + 1) }) }
        }
        // Ambiguous or truncated searches never choose the first match or fall through to a different route.
        guard head == queue.count, matches.count == 1, !Task.isCancelled else { return .unsupported }
        return axPressDelivery(matches[0])
    }

    /// One process-targeted Unicode insertion. No clipboard, global focus or automatic replay.
    static func type(_ text: String, to pid: pid_t) {
        let source = CGEventSource(stateID: .privateState)
        for character in text {
            guard !Task.isCancelled else { return }
            let stroke = stroke(for: character) ?? KeyStroke(code: 0, flags: [])
            keystroke(stroke.code, flags: stroke.flags, text: Array(String(character).utf16), source: source, to: pid)
        }
    }

    /// Presses a combo like "cmd+shift+t", "return" or "ctrl+a". Returns false, pressing nothing, for a malformed one.
    @discardableResult
    static func press(combo: String) -> Bool {
        guard let (key, flags) = resolve(combo) else { return false }
        press(key, flags: flags)
        return true
    }

    static func press(_ key: CGKeyCode, flags: CGEventFlags = []) {
        guard !Task.isCancelled else { return }
        keystroke(key, flags: flags, source: CGEventSource(stateID: .hidSystemState))
    }
}

// MARK: - Menus by path

extension AXEngine {
    /// Chooses a menu item by path ("File > Export…", "view > zoom in"), tolerant of case, accents and "…" vs
    /// "...". Presses the item directly (no menus flash open); opens the chain first only if the app needs that.
    /// On a miss the note lists what that level does offer.
    /// `uncertain` means the press may have been applied although the reply was lost or timed out: the caller must
    /// look at the result and must not press again.
    static func pressMenu(_ path: String, in app: NSRunningApplication) -> (ok: Bool, note: String, uncertain: Bool) {
        let parts = path.components(separatedBy: CharacterSet(charactersIn: ">›→")).map(menuKey).filter { !$0.isEmpty }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.5)
        guard !parts.isEmpty, let bar: AXUIElement = attr(root, kAXMenuBarAttribute) else { return (false, "no menu bar", false) }
        var items = children(of: bar, role: "AXMenuBar")
        var chain: [AXUIElement] = []
        for (i, part) in parts.enumerated() {
            let titled = items.map { ($0, (attr($0, kAXTitleAttribute) as String?) ?? "") }.filter { !$0.1.isEmpty }
            let keyed = titled.map { ($0.0, $0.1, menuKey($0.1)) }
            let level = i == 0 ? "the menu bar" : "that menu"
            switch TitleChoice.choose(titles: titled.map(\.1), wanted: part, normalize: menuKey) {
            case .none:
                let offered = titled.prefix(30).map(\.1).joined(separator: ", ")
                return (false, "no “\(part)” in \(level); it has: \(offered)", false)
            case .ambiguous(let hits):
                return (false, "“\(part)” matches several items in \(level): \(hits.map { titled[$0].1 }.joined(separator: ", ")); name one exactly", false)
            case .one(let index):
                let hit = keyed[index]
                chain.append(hit.0)
                if i == parts.count - 1 { return choose(hit.0, title: hit.1, openers: chain.dropLast()) }
                // A menu bar item or submenu holds its items in a single AXMenu child.
                guard let menu = children(of: hit.0, role: "").first(where: { (attr($0, kAXRoleAttribute) as String?) == "AXMenu" }) else {
                    return (false, "“\(hit.1)” has no submenu", false)
                }
                items = children(of: menu, role: "AXMenu")
            }
        }
        return (false, "empty path", false)
    }

    /// Presses the final menu item once. An unsupported or greyed item may be retried through opened menus; an
    /// ambiguous reply (timeout, cannot-complete) is reported as uncertain and never pressed again.
    private static func choose(_ item: AXUIElement, title: String, openers: ArraySlice<AXUIElement>) -> (ok: Bool, note: String, uncertain: Bool) {
        let enabled = { (attr(item, kAXEnabledAttribute) as Bool?) != false }
        func attempt() -> PressDelivery? { enabled() ? axPressDelivery(item) : nil }
        let uncertain = (false, "“\(title)” was pressed but the app did not confirm; check whether it took effect before trying again", true)
        switch attempt() {
        case .delivered?: return (true, "chose \(title)", false)
        case .uncertain?: return uncertain
        default: break
        }
        // Enabled states are only refreshed when a menu opens, and some apps only act on items in an open
        // menu: open each level, then try again.
        for opener in openers { _ = axPress(opener); usleep(80_000) }
        switch attempt() {
        case .delivered?: return (true, "chose \(title)", false)
        case .uncertain?: return uncertain
        default: break
        }
        press(0x35)   // close whatever opened
        return (false, enabled() ? "“\(title)” wouldn't press" : "“\(title)” is greyed out", false)
    }

    /// The app's own menu item that applies `style` (Format ▸ Font ▸ Bold), found without opening any menu.
    /// Nil when absent or ambiguous: nothing is pressed on a guess.
    static func formattingMenuItem(_ style: TextFormatting.Style, in app: NSRunningApplication) -> AXUIElement? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.5)
        guard let bar: AXUIElement = attr(root, kAXMenuBarAttribute) else { return nil }
        var queue: [(AXUIElement, [String], Int)] = [(bar, [], 0)], head = 0
        var items: [AXUIElement] = [], candidates: [TextFormatting.MenuCandidate] = []
        let deadline = Date().addingTimeInterval(1.0)
        while head < queue.count, head < 800, Date() < deadline, !Task.isCancelled {
            let (element, ancestors, depth) = queue[head]; head += 1
            let values = attrs(element, [kAXRoleAttribute, kAXTitleAttribute, kAXEnabledAttribute])
            let role = values[0] as? String ?? "", title = values[1] as? String ?? ""
            if role == "AXMenuItem", !title.isEmpty {
                items.append(element)
                candidates.append(.init(title: title, ancestors: ancestors, enabled: values[2] as? Bool != false))
            }
            let path = ["AXMenuBarItem", "AXMenuItem"].contains(role) && !title.isEmpty ? ancestors + [title] : ancestors
            if depth < 8 { queue.append(contentsOf: children(of: element, role: "", cap: 100).map { ($0, path, depth + 1) }) }
        }
        guard head == queue.count, let index = TextFormatting.menuChoice(candidates, for: style) else { return nil }
        return items[index]
    }

    /// The document text area of `window` (the AXTextArea in its AXScrollArea), whatever covers the window and
    /// however far the document is scrolled: Accessibility doesn't depend on visibility.
    static func documentTextArea(in window: AXUIElement) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(window, 0.5)
        return TextFormatting.documentTextArea(in: window, role: { (attr($0, kAXRoleAttribute) as String?) ?? "" },
                                               children: { (attr($0, kAXChildrenAttribute) as [AXUIElement]?) ?? [] })
    }

    /// Menu title reduced for matching: no case, accents, ellipsis or stray spaces.
    private static func menuKey(_ s: String) -> String {
        stripFormatControls(s).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Bidi / format controls apps wrap names in (U+200E, U+200F, U+202A–U+202E, U+2066–U+2069, U+FEFF), removed.
    /// Same set as `AXText` (kept here so AXEngine compiles on its own in the unit scripts).
    static func stripFormatControls(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        out.append(contentsOf: s.unicodeScalars.lazy.filter {
            switch $0.value { case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF: return false; default: return true }
        })
        return String(out)
    }
}

// MARK: - Windows

extension AXEngine {
    enum WindowAction {
        case move(CGPoint), resize(CGSize), minimize, restore, fullscreen(Bool), close, raise
    }

    /// Moves, resizes, minimizes, restores, fullscreens, closes or raises a window of `app` (the one titled
    /// `title`, else the focused one), then reads it back. A move or resize the app refused is put back.
    static func window(_ action: WindowAction, in app: NSRunningApplication, titled title: String? = nil) -> (ok: Bool, note: String) {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.5)
        let windows: [AXUIElement] = attr(root, kAXWindowsAttribute) ?? []
        let window: AXUIElement?
        if let title, !title.isEmpty {
            // Several windows that could be the one named (repeated titles, a shared substring) are not guessed at.
            let titles = windows.map { (attr($0, kAXTitleAttribute) as String?) ?? "" }
            switch TitleChoice.choose(titles: titles, wanted: title, normalize: menuKey) {
            case .one(let i): window = windows[i]
            case .none: window = nil
            case .ambiguous(let hits):
                return (false, "“\(title)” matches \(hits.count) windows (\(hits.map { titles[$0].debugDescription }.joined(separator: ", "))); use a more specific title or raise one first")
            }
        } else if case .restore = action {
            // Minimized windows can drop out of AXWindows, so remember the one we minimized.
            let remembered = minimizedWindows[app.processIdentifier].flatMap { (attr($0, kAXMinimizedAttribute) as Bool?) == true ? $0 : nil }
            window = windows.first { (attr($0, kAXMinimizedAttribute) as Bool?) == true } ?? remembered ?? mainWindow(root, orFirst: false)
        } else {
            window = mainWindow(root)
        }
        guard let window else { return (false, title.map { "no window titled “\($0)”" } ?? "no window") }
        let flag = { (name: String) in (attr(window, name) as Bool?) == true }

        switch action {
        case .move(let point):
            guard let before = frame(of: window) else { return (false, "window has no position") }
            setPoint(window, kAXPositionAttribute, point)
            let after = settle { frame(of: window).map { abs($0.minX - point.x) <= 4 && abs($0.minY - point.y) <= 4 } ?? false }
            if after { return (true, "moved to \(Int(point.x)),\(Int(point.y))") }
            let landed = frame(of: window)
            setPoint(window, kAXPositionAttribute, before.origin)
            return (false, "the window only went to \(landed.map { "\(Int($0.minX)),\(Int($0.minY))" } ?? "?"); put it back")
        case .resize(let size):
            guard let before = frame(of: window) else { return (false, "window has no size") }
            setSize(window, size)
            let after = settle { frame(of: window).map { abs($0.width - size.width) <= 4 && abs($0.height - size.height) <= 4 } ?? false }
            if after { return (true, "resized to \(Int(size.width))×\(Int(size.height))") }
            let landed = frame(of: window)
            setSize(window, before.size)
            setPoint(window, kAXPositionAttribute, before.origin)
            return (false, "the app kept it at \(landed.map { "\(Int($0.width))×\(Int($0.height))" } ?? "?"); put it back")
        case .minimize:
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            guard settle(0.6, { flag(kAXMinimizedAttribute) }) else { return (false, "the window didn't minimize") }
            minimizedWindows[app.processIdentifier] = window
            return (true, "minimized")
        case .restore:
            let minimized: Bool? = attr(window, kAXMinimizedAttribute)
            if minimized == false { return (true, "not minimized") }
            // nil means the window does not report the flag: restoring is still attempted and only a read-back of false counts.
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            app.activate()
            // A window that vanished reads as nil, not false, so ask for an explicit false.
            guard settle(0.6, { (attr(window, kAXMinimizedAttribute) as Bool?) == false }) else {
                return (false, minimized == nil ? "the window does not report whether it is minimized, so the restore is unconfirmed" : "the window stayed minimized")
            }
            minimizedWindows[app.processIdentifier] = nil
            return (true, "restored")
        case .fullscreen(let on):
            let current: Bool? = attr(window, "AXFullScreen")
            if current == on { return (true, on ? "already full screen" : "already windowed") }
            if AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, on ? kCFBooleanTrue : kCFBooleanFalse) != .success,
               let button: AXUIElement = attr(window, kAXFullScreenButtonAttribute) {
                _ = axPress(button)
            }
            // The Spaces animation takes about a second.
            if settle(1.5, { (attr(window, "AXFullScreen") as Bool?) == on }) { return (true, on ? "full screen" : "left full screen") }
            return (false, current == nil ? "the window does not report its full-screen state, so the change is unconfirmed" : "full screen didn't change")
        case .close:
            guard let button: AXUIElement = attr(window, kAXCloseButtonAttribute), axPress(button) else {
                return (false, "the window has no close button")
            }
            if settle(1, { !((attr(root, kAXWindowsAttribute) as [AXUIElement]?) ?? []).contains { CFEqual($0, window) } }) {
                return (true, "closed")
            }
            if let d = dialogElement(in: window) { return (false, "a \(d.kind) asked something before closing") }
            return (false, "the window is still open")
        case .raise:
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            app.activate()
            return settle { flag(kAXMainAttribute) } ? (true, "raised") : (false, "the window didn't come forward")
        }
    }

    nonisolated(unsafe) private static var minimizedWindows: [pid_t: AXUIElement] = [:]

    static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? { attr(element, name) }

    /// The element's on-screen frame (AX coordinates: top-left origin).
    static func elementFrame(_ element: AXUIElement) -> CGRect? { frame(of: element) }

    /// The app's windows, as Accessibility lists them.
    static func windows(of app: NSRunningApplication) -> [AXUIElement] {
        var result: [AXUIElement] = attr(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute) ?? []
        if let focused: AXUIElement = attr(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute),
           !result.contains(where: { CFEqual($0, focused) }) { result.append(focused) }
        for window in Array(result) {
            if let sheet = dialogElement(in: window)?.element, !result.contains(where: { CFEqual($0, sheet) }) { result.append(sheet) }
        }
        return result
    }

    /// The window server's number for an Accessibility window (private, long-stable _AXUIElementGetWindow).
    /// Resolved once; nil (fail closed: no window binding, no native observation) if a macOS drops it.
    private typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getWindow: GetWindow? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow")
        .map { unsafeBitCast($0, to: GetWindow.self) }

    static func windowID(of window: AXUIElement) -> CGWindowID? {
        guard let getWindow else { return nil }
        var id: CGWindowID = 0
        return getWindow(window, &id) == .success && id != 0 ? id : nil
    }

    /// Moves a window into `rect` (global top-left), shrinking it to fit.
    static func place(_ window: AXUIElement, in rect: CGRect) {
        if let f = frame(of: window), f.width > rect.width || f.height > rect.height {
            setSize(window, CGSize(width: min(f.width, rect.width), height: min(f.height, rect.height)))
        }
        setPoint(window, kAXPositionAttribute, rect.origin)
    }

    private static func setPoint(_ element: AXUIElement, _ name: String, _ point: CGPoint) {
        var p = point
        if let v = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(element, name as CFString, v) }
    }

    private static func setSize(_ element: AXUIElement, _ size: CGSize) {
        var s = size
        if let v = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, v) }
    }

    /// Polls `check` for up to `seconds` (windows animate), true as soon as it holds.
    private static func settle(_ seconds: Double = 0.6, _ check: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if check() { return true }
            usleep(50_000)
        } while Date() < deadline
        return check()
    }
}

// MARK: - Control state and text edits

extension AXEngine {
    enum StateOutcome: Equatable {
        case already
        case changed
        /// The request was delivered but the control did not reach the state, or could not be read back.
        case unverified(String)
        case unsupported(String)
        case refused(String)
    }

    /// Brings a checkbox, radio button or range control to `desired` and confirms by reading it back.
    /// An unsupported control is reported, never pressed blindly; an ambiguous press reply is never repeated.
    static func setState(_ element: AXUIElement, to desired: DesiredState) -> StateOutcome {
        let role: String = attr(element, kAXRoleAttribute) ?? ""
        guard Safety.isSecureField(element) == false else { return .refused("secure fields are never set") }
        if (attr(element, kAXEnabledAttribute) as Bool?) == false { return .refused("the control is disabled") }
        var tolerance = 0.0
        if case .value(let want) = desired {
            let lo = (attr(element, kAXMinValueAttribute) as NSNumber?)?.doubleValue
            let hi = (attr(element, kAXMaxValueAttribute) as NSNumber?)?.doubleValue
            if let lo, want < lo { return .refused("\(want) is below the minimum \(lo)") }
            if let hi, want > hi { return .refused("\(want) is above the maximum \(hi)") }
            tolerance = ((hi ?? 100) - (lo ?? 0)) / 1000
        }
        func current() -> Any? { attr(element, kAXValueAttribute) as CFTypeRef? }
        if desired.matches(current(), tolerance: tolerance) { return .already }
        switch desired {
        case .on, .off:
            switch axPressDelivery(element) {
            case .unsupported: return .unsupported("the \(role.dropFirst(2).lowercased()) has no press action; click it instead")
            case .uncertain, .delivered:
                let reached = settle(0.6) { desired.matches(current()) }
                if reached { return .changed }
                return .unverified("pressed, but it reads \(String(describing: current() ?? "unknown" as Any)) rather than \(desired == .on ? "on" : "off")")
            }
        case .value(let want):
            var settable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue else {
                return .unsupported("the control's value cannot be set directly")
            }
            let err = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, NSNumber(value: want))
            if err != .success && err != .cannotComplete { return .unsupported("the app refused the value (\(err.rawValue))") }
            if settle(0.6, { desired.matches(current(), tolerance: tolerance) }) { return .changed }
            return .unverified("set \(want), but it reads \(String(describing: current() ?? "unknown" as Any))")
        }
    }

    enum EditOutcome: Equatable {
        case done(String)
        case unsupported(String)
        case refused(String)
        case unverified(String)
    }

    /// Inserts or appends text through Accessibility at the real caret, with a read-back. Fields that expose no
    /// settable selection or value are reported as unsupported so the caller can say so instead of pretending.
    static func edit(_ text: String, mode: TextEditMode, field: AXUIElement) -> EditOutcome {
        guard !Safety.isSecureField(field) else { return .refused("secure fields are never edited") }
        guard let value: String = attr(field, kAXValueAttribute) else { return .unsupported("the field does not expose its text") }
        var valueSettable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &valueSettable) == .success, valueSettable.boolValue else {
            return .unsupported("the field's text cannot be set through Accessibility")
        }
        let selection = textRange(attr(field, kAXSelectedTextRangeAttribute) as CFTypeRef?)
        if mode == .insertAtCaret, selection == nil { return .unsupported("the field does not report its caret position") }
        guard let result = mode.apply(to: value, selection: selection, text: text) else {
            return .unsupported("the reported selection does not fit the field's text")
        }
        guard !Task.isCancelled else { return .refused("text edit cancelled before delivery") }
        guard (attr(field, kAXValueAttribute) as String?) == value,
              mode != .insertAtCaret || textRange(attr(field, kAXSelectedTextRangeAttribute) as CFTypeRef?) == selection else {
            return .refused("text or selection changed before delivery; observe again")
        }
        let delivery = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, result.value as CFString)
        guard delivery == .success else {
            if delivery == .attributeUnsupported || delivery == .notImplemented { return .unsupported("the app does not support direct text replacement") }
            return .unverified("text was submitted to the field but the app did not acknowledge it; inspect before retrying")
        }
        var caret = CFRange(location: result.caret, length: 0)
        if let ax = AXValueCreate(.cfRange, &caret) { AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, ax) }
        guard settle(0.6, { (attr(field, kAXValueAttribute) as String?) == result.value }) else {
            return .unverified("the field now reads differently from what was written; no second edit was sent")
        }
        if mode != .replaceAll, textRange(attr(field, kAXSelectedTextRangeAttribute) as CFTypeRef?) != NSRange(location: result.caret, length: 0) {
            return .unverified("the text matches but the requested caret position could not be confirmed")
        }
        return .done("\(mode == .append ? "appended" : mode == .insertAtCaret ? "inserted at the caret" : "replaced")")
    }
}
