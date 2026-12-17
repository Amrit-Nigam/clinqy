# Clinqy for Mac • product review

**Native Mac preview.** Try the [dashboard and playback mode](../../README.md#dashboard-and-playback-mode), [menu bar companion](../../README.md#menu-bar-companion-in-the-mac-preview), task controls, permission guide and read-only JavaScript or TypeScript walkthrough. The Japan starter prepares a real request for review. End-to-end Notes recovery remains open. The HTML prototype below still uses fixtures.

[Open the interactive prototype](index.html) · [Dashboard](index.html#dashboard) · [Design system](design.md) · [Companion and setup](companion.md) · [Runtime architecture](architecture.md) · [Developer sessions and accounts](providers.md)

## First five minutes

Open `index.html` directly in a browser. It works offline. The simulated Mac starts with a ready account so either first task is one click away. Use the bottom switcher to replay the first launch. Reset clears the prototype state. All project files, accounts, settings, task events, messages and itineraries are fixtures. Nothing is sent or saved outside this page.

| Try | Steps | What to judge |
| --- | --- | --- |
| Explore the dashboard | Use Dashboard in the menu bar or Workspace → Dashboard. Switch between Overview, Usage, AI & Model, Background and Shortcuts. | Are the actions and task counts clear at a glance? |
| Preview the expressions | Eyes → Play all. Move the pointer in Curious mode. Tap an eye, hold the face, tickle it or try three quick taps. Enable Sound for synthesized chirps. Try Dot matrix and Still poses. | Can you recognize each state from two eyes at actual menu-bar size? |
| Learn the face | Click the two eyes in the menu bar, reopen it, then drag it onto the desktop. Right-click for preferences. | Does it feel discoverable without stealing attention? |
| First launch | Setup → Guide me through setup → Open System Settings → Clinqy isn’t listed. Drag the sample app into the list or use the button. Toggle it on. Repeat the second permission or skip it. | Is the next click obvious? Can you distinguish the user’s approval from Clinqy’s verification? |
| Everyday work | Plan a Japan trip. Watch the sample Notes window, or use Next step. Pause and take over. After handing back, simulate a target change. Inspect the original and resume. | Does the panel convey what was done, what is blocked and where work will continue? |
| Interrupted save | Stop after step three of the Japan task. Choose New task and select Japan again. Verify the existing note. | A single note survives. No second save is attempted. |
| Developer work | Explore a codebase → check the Fern scope and account → Explain this project → Draft README. Inspect the diff and discard it or apply it locally. | Is it clear which files the agent read, which command was merely suggested and which edit is proposed? |
| Parallel work | While Japan runs, choose New task and start Fern. Open Workspace → Agents. Inspect one run, switch to Telegram and pause it. Return to Agents. | Only the selected task pauses. Run summaries agree on both surfaces. |
| Privacy | Enable Private session in Preferences before starting a new task. Check the bot preview. Turn off Telegram sharing in Connections. | New private work stays local. Existing bot access can be disabled. |
| Voice and text | Use the microphone, select the sample transcript, edit it and submit. Try ⌘K in the page for quick commands. | The field is editable before dispatch. No actual capture occurs. |

The demo advances each running checklist on a timer for legibility. The four steps, sample provider status and fixture responses are scripted. Arbitrary requests offer the two demos. The prototype has one slot per sample, no persistent history and no real permission or billing gates. The workstation, phone and browser-sized layouts demonstrate continuity. They do not promise a separate mobile app.

## Product contract

The first audience is Mac users doing everyday work and developers who already pay for coding tools. One request can start as a conversation, become a bounded task and finish with a result that can be checked. A person should recognize the same task from the menu bar, chat, a running window or the paired bot.

| Decision | Product behavior | Acceptance condition for the native product |
| --- | --- | --- |
| 1. Companion, worker and agent workspace | One owner and thread follow the request from a quick answer to delegated work. | Switching surfaces preserves the draft, selected task and current question. |
| 2. Audience | Give everyday and developer users equal prominence now. Learn preferences progressively. | Both paths are reachable without choosing a permanent user type. |
| 3. Entry points | Menu bar, optional floating face, existing command shortcut and full workspace use the same state. | A user can detach, dock or hide the floating character while Stop remains reachable. |
| 4. Visual character | Pair playful expressions with system typography, focus behavior and restrained materials. | The interface remains useful with animations and floating appearance disabled. |
| 5. Autonomy | Execute independently inside the delegated scope. Check the result and ask when authority, evidence or required data is missing. | An approved local task proceeds without repeated confirmations. Scope expansion, paid fallback and unapproved external effects stop for review. |
| 6. Execution modes | Prefer background paths. Coordinate independent workers. Ask before taking over a busy foreground when that was not delegated. | No cross-run input or shared mutable target collisions. An explicit background-only request stays in the background. |
| 7. Voice | Support push-to-talk, interruptible conversation, optional selected-window sharing, spoken updates, voice controls and opt-in wake word. | Show active inputs. Interrupt cancels pending audio and action suggestions. Stop revokes sharing. Switching to text preserves the conversation. |
| 8. Models | Focus on signed-in Claude Code and Codex. Support other verified CLI, local and API routes, per-agent selection, budget visibility and authorized fallback. | Show the selected account, scope and charge path. No surprise paid route. See [provider rules](providers.md). |
| 9. Memory | Offer conversation, personal, project and learned procedure memory. Local-first with source, edit, export, deletion and private mode. | A correction can update one project without affecting another. Verify exclusions across logs, bot mirrors and search. |
| 10. Proactivity | Quiet, Balanced and Proactive modes, with app exclusions, Do Not Disturb and optional routines. | Suggest a repeated workflow once. Dismissing it does not enroll the user. Only previously authorized triggers may run unattended. |
| 11. Remote control | Pair a private Telegram bot. Continue tasks and questions, receive permitted files, handle voice notes and manage runs with editable cards. | Validate the recipient and action revision on each command. A reply on one card cannot stop another run. WhatsApp remains future scope. |
| 12. Setup | Discover accounts, offer a developer shortcut, guide each required permission and offer optional customization and pairing. | Users can skip optional access, follow illustrated instructions before access exists and recover after a required restart. |
| 13. First tasks | Offer a real itinerary in Notes and a real read-only walkthrough of a chosen project. | Confirm one note with the promised content. For code, cite the discovered entry point and script and distinguish an executed command from a suggestion. |
| 14. Visible progress | Use cursor cues during visible actions, a collapsible panel, scoped previews and independent task controls. | Display actual stage evidence. Never invent percentages or capture a different window after a switch. |
| 15. Skills | Built-ins, natural-language authoring, demonstration recording and developer extensions share a library. Review imports, capabilities and schedules. | Test a scoped routine with sample inputs. Allow users to inspect and revoke it. Shared distribution follows local validation. |
| 16. Character | Two luminous dots convey expression in the menu bar, with task count, recording, review and result states. | Still readable at 16–18 pt. Labels convey each state with motion reduced. |
| 17. Command center | Expand the face into chat, progress, multi-run overview, review or results based on current work. | Changes never steal a draft or change which approval a click will resolve. |
| 18. Workspace | Chat-first with Home, Chats, Agents, Projects, Skills, Automations, Memory, Connections and Settings. | Collapse navigation, restore the last thread and expose advanced features on demand. |
| 19. Coding | Use local authenticated agents, scoped repositories, isolated parallel edits, visible terminal output, tests, diffs, rollback and remote monitoring. | Review exactly the patch to be applied. Honor local instructions. Commits, pushes, trailers and deployments each require explicit authority. |
| 20. Delivery | Develop all three tracks together using the same task contract. Prioritize computer-control reliability. | A visual feature cannot ship ahead of the target, recovery and verification tests that make its claims true. |

## Implementation sequence after design review

1. **Baseline and shared contract.** Isolate the current Mac paths behind the proposed task snapshot and command validation boundary. Preserve existing data and shortcuts. Keep previews behind a development flag. Record baseline latency and wrong-target, duplicate-effect and false-success counts. Use [runtime release gates](architecture.md).
2. **Three parallel slices.** The runtime team exercises control and recovery in disposable browser and AppKit fixtures. The companion team connects the menu bar to the same snapshots, preserving one-click Stop and implementing one real permission guide. The developer team probes existing sign-ins, implements read-only Fern and reports evidence without editing files.
3. **Join two complete paths.** Start Japan and Fern from the same face. Switch surfaces, stop after a write, simulate a restart and revoke access. Confirm the correct note, no duplicate effects, independent project state and no input to the foreground during background work. Validate with the bot simulator before any authorized live test.
4. **Expand after the two paths pass.** Add patch review and isolated editing, audio and visual interruption, scoped remote updates, memory controls and skill previews. Release one capability at a time. Keep wake word, demonstration recording and imported automation opt-in. Marketplace distribution and an additional mobile client are separate decisions.

Proposed defaults for this review are two luminous eyes in a dark menu-bar capsule, floating mode off, Balanced suggestions, no wake word, an existing verified subscription first and remote mirroring only after an explicit choice. The HTML uses a pre-paired fictional account for demonstrating handoff. Native setup must show real availability and never pre-authorize sharing.

## Review questions

- Is the face visible enough at rest, and does the expanded panel contain the right amount of detail during work?
- For each interruption, is it clear which action already happened and which button can safely continue?
- Is the handoff from read-only explanation to a proposed edit clear enough for a real repository?

The older [architecture interview](../clinqy-grill.md) and [earlier live Mac checks](../../implementation-notes/mac-live-qa.md) are historical context. The current prototype has separate, simulated evidence.
