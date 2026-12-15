# Clinqy on the menu bar

**Design for review · macOS**. The creature lives in the menu bar. Click it to ask a question, check work or make a decision. Float it only by choice. These are proposed native behaviors. The HTML prototype uses sample data and simulated controls.

## What changes in the Mac app

| Current source in [Sources/Clinqy](../../Sources/Clinqy) | Change to make after review |
| --- | --- |
| [AppDelegate.swift](../../Sources/Clinqy/AppDelegate.swift) attaches a menu at rest, a Stop button during foreground work and a different menu during background work. | Give the face a consistent primary action. Preserve one-click Stop during foreground control in a separate target alongside it. Keep the existing menu on secondary click, including Set Up Clinqy, update and quit. |
| [Buddy.swift](../../Sources/Clinqy/Buddy.swift) handles cursor travel and highlights. [WorkspaceNotchView.swift](../../Sources/Clinqy/WorkspaceNotchView.swift) owns a second interactive surface with its own recording and focus state. | Use Buddy for visible action feedback. Reuse the notch controller’s lock, sleep, display and menu-tracking behavior. Keep one active composer even if a user has enabled both surfaces. |
| [Onboarding.swift](../../Sources/Clinqy/Onboarding.swift) has a seven-step setup, automatic checks while visible, Show in Finder for previews and an explicit restart. AppDelegate also requests missing permissions on interactive launch. | Keep the existing checks. Replace launch-time bulk prompting and the modal retry loop with a task-specific guide. Keep the authenticated CLI setup command explicit and separate. |
| [UI.swift](../../Sources/Clinqy/UI.swift) currently holds one pending form review. [LiveCompanion.swift](../../Sources/Clinqy/LiveCompanion.swift) has a separate live action review. | Initially open the owning review UI by ID. Enable inline approval only after the owner can atomically validate and consume that exact request. |

## Reading the face

Use the [design system’s](design.md) pair of rounded luminous dots on a dark display. Test at 16 and 18 pt on light, dark and busy menu bars. Use warm translucent surfaces, system type and a solid high-contrast alternative. No text inside the eyes. Each visual state also has a spoken label.

| Signal | Face and accessible status | Opening the panel |
| --- | --- | --- |
| Quiet | Occasional blink, “Clinqy, ready” | Recent threads, composer and microphone |
| Listening | Open eyes, small waveform, “Microphone on” | Transcript, source, Stop listening |
| Thinking or queued | Eyes glance up, “Waiting for Codex” or “Queued” | Provider and current stage |
| Running | Focused eyes, activity mark, “Two tasks running” | Single task detail or active task list |
| Paused or taken over | Still eyes, pause glyph | Resume or Hand back on the selected task |
| Waiting for a decision | One raised eye, separate amber indicator, “One decision needed” | Target, effect, scope and safe choices |
| Verified | Brief smiling eyes and a separate check | Result and evidence, then next action |
| Failed or unconfirmed | Tilted eyes and exclamation mark | Last confirmed step, what is uncertain and how to inspect it |
| Sleeping | Closed eyes | Idle on wake, after fresh checks |

When signals overlap, hide all content on lock. Otherwise keep a persistent recording or sharing indicator independent of the expression. Decisions and unresolved outcomes outrank activity, then recent results, then idle. Count distinct active top-level tasks. Nest child workers under their parent. Show verified steps out of a known total only for a stable checklist. Use the current stage for open-ended work. A delivered click alone never earns a checkmark.

## Interaction contract

1. **Open.** A primary click or keyboard activation expands a popover from the status item. Anchor to its actual display, constrain to the visible work area and scroll the body before hiding actions. When idle, focus the composer. For an active task or review, focus its heading. A new event may update the badge but cannot switch the selected task or move focus while the user types.
2. **Compose.** Preserve the existing command shortcut, including its hold-to-talk behavior and in-task steering. In the command field use Return to send and Shift-Return for a newline. Let an active input method consume Return first. Opening the face to check progress must not invoke `rememberTarget()`, which can collect selected text, files or clipboard context. Attach context explicitly, show its source and allow removal. Name the provider and execution mode before dispatch.
3. **Follow.** Keep a stable thread ID, draft and optional task ID across panel, floating view and workspace. Move the draft when the user expands to Chats. Invalidate the former editor before enabling Send on the next one. Opening a task preview shows only its owned window or tab. If that target is lost, remove its preview immediately and offer a text timeline.
4. **Control.** Keep Stop visible and task-specific. A pause takes effect at the next safe boundary. Take over pauses and reveals the intended target. Hand back requires fresh observation. Render “Stopping…” until the owner acknowledges. When a mutation might have landed, offer **Inspect result** before retry. Stop recording is distinct from stopping an agent.
5. **Decide.** Show the action, destination, changed data and source task. Focus the summary first. Return in the composer cannot approve. Match task, run, review ID and target revision again at activation. A stale decision produces “This request changed. Review it again.” If Telegram has already answered, show the current result and remove the controls. Keep private decisions on this Mac.
6. **Close.** Escape dismisses the innermost surface. In Live, Escape retains its current stop behavior. Closing the last live capture surface ends sharing and recording. Closing an ordinary task panel leaves work running and preserves the draft. Restore prior focus only when Clinqy still owns it. An outside click stays with its destination.
7. **Float.** Offer **Float companion** and a drag handle inside the expanded header. Preserve native menu-bar rearrangement gestures. Dropping outside the panel creates one movable companion, clamped to a connected display. **Return to menu bar** removes it. Never require a drag. The status item stays available.

Use Tab and Shift-Tab through controls, arrows within task lists, Space to activate focused buttons and a keyboard-accessible overflow menu. Label mic, source, pause, review and stop controls with their current state. Announce meaningful changes once, never animation frames. Reduce Motion uses immediate state changes. Minimal appearance suppresses decoration while retaining capture status and Stop.

## First run and permission guidance

Start with **Plan a trip** or **Explore a project**. Show the detected provider and let the user change it. Offer a fast path straight to an editable prompt. Keep theme, floating companion, optional browser setup, Telegram and voice in a later checklist. The first task begins only on Run.

- **Everyday.** Prepare a five-day Japan itinerary with sources. Explain the intended destination before creating an Apple Note. Check the created note and its contents. If Notes access is missing, retain the itinerary in chat and offer to finish later. A draft in chat does not count as a saved note.
- **Developer.** Pick a folder, show the selected project and provider, then explain architecture and run instructions with file references. Start read-only. Do not request desktop or voice access to read authorized files. Keep shell execution separate from explaining a command.

### A guided permission step

| State | User experience and transition |
| --- | --- |
| Needed | Explain why the selected feature needs access and what remains usable without it. Offer **Open Settings** and **Later**. Check the running app’s status first. Already granted advances without a prompt. |
| Requested | Invoke the relevant request once on user action. Where a system prompt is active, let the user respond before presenting further guidance. Open the matching pane using the existing Settings URL when necessary. If opening fails, show the manual path through System Settings → Privacy & Security. |
| Guiding | Keep a small, movable helper beside Settings with one instruction, an illustrative row, **Check again**, **Show in Finder** and **Later**. For Accessibility, say “Find Clinqy and turn on the switch beside it.” Avoid covering the switch or modal dialog. |
| Missing entry | Show the active app’s name and path. If the pane accepts app entries, offer the actual running bundle as a file drag and Finder selection as a fallback. Where an add button exists, explain how to choose that copy. For prompt-only grants, return to the feature’s system request. |
| Verifying | Check immediately on return to the app, on manual recheck and about once per second while either guide or setup is visible. Never request permission from a timer. Ignore callbacks from an earlier step. |
| Granted | Show the checkmark, announce the enabled capability once and advance automatically to the next explanation or original task. Do not open another prompt automatically. Revalidate the target before resuming. |
| Still unavailable | Keep the draft. Offer to check for duplicate copies, retry, restart when appropriate or continue without this feature. Treat a negative preflight as unavailable unless an API gives a more specific reason. |

**Before Accessibility is available**, use the helper’s own illustration to point at the example switch. No reading Settings controls, screen capture or synthetic input is needed. After a grant, an optional local pointer may mark a uniquely identified visible control in a verified Settings window. Clear it on pane, window or display changes. Fall back to the illustration whenever identity is uncertain. Users operate every system approval themselves.

In HTML, a drag or toggle changes only sample state. In native code, dragging provides `Bundle.main.bundleURL` when supported. Drop acceptance, seeing a switch and opening Settings prove nothing about authorization. The running app must recheck the capability.

### Native wiring and recovery

- Derive the panel from [TaskStore.Record](../../Sources/Clinqy/TaskStore.swift), [RunSupervisor](../../Sources/Clinqy/RunSupervisor.swift), active voice and Live state. Reuse [TaskRunControls](../../Sources/Clinqy/TasksPanel.swift) with current task ownership checks. Keep presentation separate from task persistence. Never create a second execution queue for the popover.
- Reuse [Permissions.swift](../../Sources/Clinqy/Permissions.swift). Check Accessibility and event posting independently even though both link to Accessibility. Request Screen Recording only when a route needs pixels. Live sharing checks both screen access and Accessibility. Check Automation for the actual recipient. A System Events grant alone cannot prove Notes access. Request microphone and speech recognition only for features using each.
- Extend `OnboardingModel.updatePolling()` to account for helper visibility when Settings obscures setup. Keep slow automation probes off the main thread and prevent overlapping probes. Stop when hidden, deferred, locked or asleep. Add stable capability identifiers and a generation token. Preserve existing integer onboarding steps during migration. Store the return step and draft reference locally, excluding secret values and approval tokens.
- Before restarting, check all running tasks and recordings. Defer while busy. Reopen the same app copy after explicit confirmation, recheck grants and return to the saved step. After lock, sleep or unexpected termination, invalidate capture and review state. Never automatically resend, reopen a microphone or replay an uncertain change.

## Acceptance checks before native rollout

| Scenario | Required observation |
| --- | --- |
| Fresh install without Accessibility | Guide is usable by keyboard before access. No unrelated prompts. Only the user changes Settings. A denied grant leaves chat available. |
| Settings covers setup, duplicate app copies | Visible helper keeps checking. Granting the wrong copy cannot advance setup. Correct copy advances once. |
| Drag unavailable, localized Settings, narrow display | Manual steps remain reachable. No misplaced pointer. The entire flow works without dragging. |
| Microphone declined, screen access pending restart | Typed workflow remains available. Restart respects active tasks. No recording or duplicate submission on relaunch. |
| Two tasks, one remote answer, one stale button | Each command reaches only its owner. Expired review cannot approve the new one. Foreground Stop remains available in one click. |
| Switch to workspace while composing, then click another app | Exactly one draft survives, no duplicate request, clipboard unchanged, no focus theft. |
| Lost preview, sleep, lock, disconnected display | No unrelated window appears. Capture stops. Panel returns within the remaining screen bounds only on request. |
| VoiceOver, Reduce Motion, high contrast | Current task, approval and Stop remain discoverable without animation or color. No repeated announcements from polling. |

Extend the existing provider setup, Live companion and run supervisor fixtures with simulated permission and lifecycle events. Separately verify actual Settings behavior, keyboard navigation, VoiceOver and display changes on supported Macs. Browser mockups cannot validate those OS behaviors.
