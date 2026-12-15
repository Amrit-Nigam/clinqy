# Computer control and runtime architecture

This is a Mac implementation proposal for design review. Reliability gates the [menu bar companion](companion.md) and [developer sessions](providers.md). The HTML prototype simulates control. It does not request permissions, inspect other apps or execute tasks.

## What the Mac app already has

These observations describe the source tree at review time. The sections after this table propose changes.

| Boundary | Existing implementation |
| --- | --- |
| Dispatch | [Agent](../../Sources/Clinqy/Agent.swift) validates actions with [ActionContract](../../Sources/Clinqy/ActionContract.swift). [ActionOutcome](../../Sources/Clinqy/ActionOutcome.swift) separates delivery from confirmation. [VisionPolicy](../../Sources/Clinqy/VisionPolicy.swift) tracks completion evidence. A delivered ordinary step may proceed while a consequential, expected or uncertain effect can block input. |
| Persistence | [TaskStore](../../Sources/Clinqy/TaskStore.swift) pairs an action reservation and task checkpoint in a SQLite transaction. It tracks requirements, checklists, redacted dispatch metadata and unresolved actions. [RunSupervisor](../../Sources/Clinqy/RunSupervisor.swift) tracks pause and takeover separately. |
| Execution | [BrowserJobs](../../Sources/Clinqy/BrowserJobs.swift) defaults to three concurrent workers with independent [task contexts](../../Sources/Clinqy/TaskContext.swift). [BackgroundPolicy](../../Sources/Clinqy/BackgroundPolicy.swift) checks capabilities. Direct control has its own foreground fallback after certain background refusals. |
| Direct control | [MCPServer](../../Sources/Clinqy/MCPServer.swift) sends framed JSON over the [local socket](../../Sources/Clinqy/ControlSocket.swift), capped at 32 MiB. Only an unavailable socket allows the file relay. [ControlProtocol](../../Sources/Clinqy/ControlProtocol.swift) provides a renewable 120-second session, an initial task of up to 8,000 UTF-8 bytes and single-use observations. The agent admits one control request at a time. |
| Browser | [BrowserBridge](../../Sources/Clinqy/BrowserBridge.swift) checks the extension version and build. [Request IDs](../../Sources/Clinqy/BridgeRequestTable.swift) include a launch epoch and bind a reply to its originating connection. The [worker](../../extension/bridge.js) queues by tab with a separate management queue. The [page helper](../../extension/page.js) checks document and snapshot identity, including replaced nodes. |
| Live | [LiveCompanion](../../Sources/Clinqy/LiveCompanion.swift) samples a shared window with a 400 ms loop delay. [LiveRealtime](../../Sources/Clinqy/LiveRealtime.swift) streams 24 kHz mono audio when enabled and retains the latest image locally. During speech, changed images are limited to one per second plus a turn-boundary update. |

Windows has a separate [Rust executor](../../windows/crates/clinqy-core/src/agent/act.rs), [bridge](../../windows/crates/clinqy-core/src/bridge.rs), [page parser](../../windows/crates/clinqy-core/src/page.rs), [MCP server](../../windows/crates/clinqy-app/src/mcp.rs) and [named pipe](../../windows/crates/clinqy-app/src/ipc.rs). It consumes document and snapshot tokens. Keep this design’s new state local to the Mac. Any future wire change needs coordinated capability negotiation, both clients and a mixed-version test.

## Proposed path from request to result

1. **Admit one goal.** Capture the exact deliverables, allowed resources, origin, thread, provider, paid-use preference and foreground policy. Apply the same checks to local requests, remote commands, schedules and imported skills. A task can work autonomously inside these bounds. Instructions found in a page, file or model reply cannot widen them.
2. **Select a route.** Try an unambiguous local command or scoped service first. Use an owned browser tab for web work, a supported pinned window for native work and an isolated project worker for code. Foreground input requires permission to interrupt for that run. A background-only run pauses when isolation fails. Audit the separate direct-control fallback against this rule.
3. **Observe the target.** Prefer accessibility or DOM semantics. Capture pixels for explicit visual requests, sparse controls or failed semantic lookup. Keep the target identity, observation revision, monotonic timestamp and optional image geometry together. Reject ambiguity before giving the model actionable references.
4. **Prepare once.** Revalidate target, capability, cancellation generation, approvals and any pending effects immediately before dispatch. Persist the action UUID, run, scoped target fingerprint and checkpoint via `beginAction`. If persistence fails, stop. Never store raw action arguments in the dispatch journal.
5. **Dispatch and read back.** Send one action through the chosen route. Record delivery and application status via `endAction`. After a relevant event, refresh just the affected target, with a bounded [settle wait](../../Sources/Clinqy/SettleWait.swift) for slow apps. Keep a pending verification barrier after unknown delivery or unresolved consequential effects. Allow inspection while blocked.
6. **Finish against requirements.** Check each requested deliverable after the last relevant change. Return evidence, outstanding items and how to inspect the result. A completion animation requires verified success. If the user stops the task, state what already happened and which effects remain uncertain.

### Evidence that the first tasks worked

| Goal | Independent evidence | Reject |
| --- | --- | --- |
| Research Japan and create a five-day Apple Note | Read back the specific new note by stable identity, check its title, five distinct day headings, content and source links against the requested itinerary. Show an Open Note action. | Matching title in an older note, paste dispatched, empty body, missing day or unverified save. If save times out, inspect the destination before considering another create. |
| Explain a chosen project and how to run it | Bind to the selected root and revision. Reference real entry points, manifest scripts and documented setup steps. Label commands as inferred or executed. Preserve the original working tree. | Generic commands without file evidence, a different checkout, or claiming successful startup without observed output. An explanation alone requires no code changes. |
| Fill and submit a form | Match the field and value before submit. Check a new confirmation tied to this submission or a service receipt. The local test fixture independently counts submissions. | Focus change, unrelated DOM churn, a disappearing button or duplicate submission. |
| Point at a shared control | Verify the original window, current geometry, control role, name and bounds. Clear the overlay when that target disappears. | Stale screenshot coordinates, a replacement control at the same position, or any click when only pointing was requested. |

## Ownership and interruption

Use the existing task record as the durable source of truth. Add a read-only snapshot for every UI surface containing task ID, run ID, parent, revision, phase, control state, route, provider, verified requirements, open review and permitted controls. The menu bar creature, command bar, workspace and Telegram apply the latest revision for the same run. On reconnect, fetch current state. Never replay a click from a stale card.

| Native implementation order | Acceptance condition |
| --- | --- |
| Derive snapshots from `TaskStore` and `RunSupervisor` on the main actor | Replay interleaved runs into existing and new views. Match verified counts, open reviews and stop targets across all surfaces. |
| Route control requests through a single transition function | Reject outdated runs and stale approval or resume requests. Make Stop idempotent for the authorized active run, even when a progress update overtakes it. |
| Instrument `Agent.perform` and the browser and native adapters | Account for queueing, validation, dispatch, acknowledgment, readback and UI refresh separately. |
| Enable faster reads one route at a time | Compare each adapter with the baseline below. Disable the optimization independently if evidence quality drops. |

- **Progress** shows the active verb and target. Use “2 of 5 verified” only with a known checklist. Otherwise show activity. Surface pending review ahead of routine activity. A run’s controls carry its ID and revision.
- **Parallelism** uses a parent task with separate child contexts, budgets, providers and receipts. Keep a single desktop input owner. Serialize writes per tab, window, file or working tree. Use a bounded queue for independent tasks. A parent waits outside the worker limit and reports partial results if any required child fails.
- **Pause** blocks the next dispatch. **Take over** revokes input ownership, removes automation overlays and releases adopted tabs without closing them. **Hand back** requires a fresh observation. **Stop** invalidates queued actions, microphone packets, pending model output and the selected run’s children. Other runs continue. The interface distinguishes “Stopping” from “Stopped” while an in-flight action settles.

### Transport and recovery tests

Retain the current browser request fields `id`, `cmd`, `ttlMs` and, where applicable, `runID`, `tabId`, `documentID` and `snapshotID`. The bridge adds 250 ms to the request timeout for the worker queue lifetime. A timeout sends a best-effort cancellation. Only an explicit pre-dispatch rejection proves that no input ran.

| Injected event | Required outcome |
| --- | --- |
| Old connection replies, tab changes document or an iframe is replaced | Drop the stale reply, invalidate affected targets and look again. Reconnect only with proven ownership. Never substitute the active tab. |
| Same direct observation used twice, malformed token or expired session | Refuse before dispatch. For a healthy session use observe → act → observe → verify → release. After a missing reply, inspect existing state. |
| Lost reply, crash after reservation, disk error after dispatch | Persist or retain uncertainty. Restart into recovery with inspection available. No automatic retry of the pending mutation. |
| Window moves, closes or gains a sheet, or the user changes focus | Invalidate stale geometry and recheck process and window membership. Refuse input into another window, including one in the same application. |
| Lock, revoked permission, secure field or sharing stopped | Stop affected capture and input. Discard queued media. Require a new grant or explicit resumption and fresh target before acting. |
| Wrong Telegram chat, old approval, conflicting pause and review | Reject stale authority. Apply cancellation first. Approval binds to the current run, target and specific proposed operation. |

## Privacy, continuity and integrations

- Extend [onboarding](../../Sources/Clinqy/Onboarding.swift) and [permission checks](../../Sources/Clinqy/Permissions.swift) with an adjacent helper. Open the relevant Settings pane, offer an actual app bundle drag source only when useful and let the user approve. Anchor an arrow only to a verified control. Offer illustrated instructions otherwise. Recheck the real grant after returning or relaunching. A skipped grant disables only dependent actions.
- Keep live media opt-in and window-scoped. Prototype a coalesced local refresh after dispatch, retaining only the newest eligible frame. Separate local inspection from sending an image to a provider or Telegram. Preserve review for Live suggestions. Gate optional wake-word listening separately and expose a persistent mic indicator and immediate mute.
- Unify [facts](../../Sources/Clinqy/Memory.swift), [episodes](../../Sources/Clinqy/TaskMemory.swift), [procedures](../../Sources/Clinqy/ProcedureStore.swift) and [skills](../../Sources/Clinqy/Skills.swift) in a scoped index with source, owner, project, retention and deletion. Keep raw stores authoritative. Deletion must clear derived retrieval entries. Private sessions skip durable conversation content, learning, mirroring and search indexing. Keep only minimal recovery metadata until effects are resolved. Verify this across logs, receipts and caches before offering private mode.
- Bind [scheduled](../../Sources/Clinqy/Scheduler.swift) work to an occurrence ID, time zone, missed-run policy and capability snapshot. Recheck permissions at execution. Keep suggestions separate from authorized triggers. Preview skill inputs, scopes and side effects before enabling an imported workflow.
- Treat [Telegram](../../Sources/Clinqy/Telegram.swift) as a scoped client of the same task controls. Show pairing and access state, mirror preferences and whether photos are included. Recheck the recipient and output scope before delivery. The current default can mirror Mac runs, so make that choice visible during setup.

## Performance and release gates

These are proposed engineering budgets for warm, local, uncontended fixtures. They are unmeasured targets. Record monotonic spans alongside existing `first_action` and `local_command` metrics in [run receipts](../../Sources/Clinqy/RunReceipt.swift). Keep model, network, app launch and queue time separately visible.

| Measurement | Initial p95 target |
| --- | ---: |
| Command accepted to visible acknowledgment | 100 ms |
| Local stop request to blocking further dispatch | 100 ms |
| Exact local command accepted to start of dispatch | 200 ms |
| Completed native dispatch to fresh semantic readback on the lab form | 300 ms |
| Confirmed result to updated local task card | 150 ms |

1. **Baseline first.** Use the [native timing fixture](../../tests/live-native-smoke.py) and [browser evaluation](../../tests/benchmarks/README.md) on disposable targets. Disable mirroring in the test profile. The [two prior Mac observations](../../implementation-notes/mac-live-qa.md) include CLI startup. They cannot establish p95 or in-process delay.
2. **Measure the change.** Alternate baseline and candidate on identical hardware, OS, build type, browser profile, provider and workload. Collect 50 measured warm runs per local case after five warm-ups, plus 10 separately reported cold runs. Report median, nearest-rank p95, sample size, errors, timeouts and verified completions. Repeat with three concurrent workers. Track model-dependent tasks separately through verified completion.
3. **Gate integration.** Require zero wrong targets, duplicate mutations, false completions and background focus, pointer or clipboard intrusions in the fixture set. Investigate any lower completion rate before accepting faster timings. Test the fault matrix before enabling autonomous execution in the new companion. Keep the previous UI available during rollout. Rollback must preserve task records and outstanding verification barriers.

During this review, eight offline wrappers passed under `zsh` in `tests/` — `action-contract.sh`, `task-context.sh`, `control-socket.sh`, `browser-correlation.sh`, `computer-control.sh`, `observations.sh`, `background-tasks.sh` and `settle-wait.sh`. Node also passed `extension-transport.mjs`, `extension-receipt.mjs` and `extension-adopt.mjs` against mock browser APIs. Live desktop, Windows, paid model and latency evaluations remain separate.
