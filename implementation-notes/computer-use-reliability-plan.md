# Computer-use reliability plan

Keep the work on `codex/clinqy-reliability` for PR #25. Use the existing native, browser, and direct-control entry points. Judge the changes by whether the requested outcome happens on the intended target, whether the result can be verified, and whether unrelated foreground work keeps its focus, pointer, clipboard, and window order.

## Baseline and API discovery

- The current branch passed 25 of 25 Chrome background fixtures in one run with Codex CLI and GPT-6.1-Sol. The browser suite covers the owned Chrome tab. The native fixtures and the [capability matrix](../tests/benchmarks/capability-matrix.md) record a separate, narrower scope for macOS apps.
- Native semantics use the existing `AXUIElementCopyAttributeValue`, `AXUIElementIsAttributeSettable`, and `AXUIElementPerformAction` calls. An AX title element can name another control. Text field values are mutable and separate from that name. [Apple Accessibility API](https://developer.apple.com/documentation/applicationservices/axuielement_h?language=o_5)
- For a screenshot of a particular native window, ScreenCaptureKit provides `SCContentFilter(desktopIndependentWindow:)`. Reuse the existing exact-window capture and live point revalidation. [Apple ScreenCaptureKit sample](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos)

## 1. Give native fields stable names

Read `AXEngine.label`, `AXEngine.focusSummary`, and `AXEngine.elements` together. Keep explicit titles and descriptions, use a valid linked title for a field before using its changing value, and preserve secure-field redaction. Reuse the policy tests and the disposable AppKit compatibility fixture. Start with a regression for a populated field whose linked title remains stable as its value changes. Cover title precedence and unnamed fields. Confirm the normal listing and focused-field summary use the same name.

## 2. Bind visual input to the observation that supplied it

Use the existing native `ActionContext` capture pattern for browser coordinate input. Test that an omitted screenshot, an unrelated attachment, or a different browser document cannot authorize a click based on old pixels. Keep ordinary screenshot-based clicks working on the exact owned tab and current viewport. Verify both successful delivery and refusal before input. Track horizontal scrolling if the existing browser snapshot can supply it compatibly.

Check the hidden Chrome worker against the extension's existing `coordinateGuard`. Both routes should refuse an out-of-bounds point or a changed scroll position before sending pointer input. Reuse the disposable `ChromeWorker.command` fixture for fresh, out-of-bounds, and stale positions.

## 3. Preserve valid native visual input through the background refresh

Trace the pinned native refresh in `Agent.performAction` and the coordinate checks in `NativeBackgroundCapability` and `Screenshot.Capture`. Preserve a capture only while its binding to the refreshed window is still valid. Keep the last pre-dispatch pixel and window validation. Test a covered disposable window, missing or stale evidence, and a window that moves between capture and input. Check native model actions and direct control where they share this path. Keep minimized or unavailable windows on the explicit refusal or foreground handoff path.

Count native pointer events in the fixture. Use one delivery route for each prepared event so a single requested click produces one mouse-down and one mouse-up in the target window.

## 4. Make the field-label check available to external agents

Extend the direct-control `type` schema with an optional label and reuse its existing runtime validation against the current browser field. Keep ID-only callers compatible. Check a matching label, a mismatched label with zero input, malformed arguments, and the existing ID-only path.

## 5. Verify delivery and completion through each mode

Run the targeted regressions, Swift build, extension checks, and disposable native fixture. Rerun the complete owned Chrome background suite with the same Codex model and scoring so results can be compared with the baseline. Report native fixture skips and record any user-visible interference separately from task success. Confirm the PR head and CI status before claiming published coverage.

For subsequent slices, use this order. Extend typed delivery to the older native element-click routes and cover acknowledged input with a delayed outcome. Then exercise Electron, occluded windows, and mixed-display geometry against disposable fixtures. Check that browser capture metadata still identifies the same document on both sides of the capture. Add compatibility claims only for platforms, applications, modes, and providers actually exercised.
