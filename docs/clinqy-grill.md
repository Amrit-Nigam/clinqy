# Clinqy architecture grill

Round 1 • 5 December 2026 • Current architecture and product contracts

A decision document for stress-testing Clinqy before a redesign or reliability milestone. Ground the discussion in current code, settle vocabulary, then decide what the product must guarantee.

> **Status: awaiting Round 1 answers**
> This is a completed first-round grill document, not an approved implementation plan. Recommendations are proposals. No architecture decisions have been accepted, no ADRs created, and no implementation changes made.

## What this session is evaluating

- The current Clinqy repository: Mac runtime, browser extension, Windows runtime, CLI/MCP, memory, workflows, and website.
- The boundary between an attempted interaction and an evidenced user outcome.
- Ownership of the target, authority to act, interruption/recovery, and cross-platform guarantees.
- The website is a scripted product demonstration and download surface. Its visual timings are not runtime benchmarks.

Source baseline: 8c7c1af7f0cefd02068a83ecd0c903bfdad5db13. The previous walkthrough read 373 tracked source files (93,147 lines) across the parent and three subagents. This grill adds a fresh-context fact check; it does not repeat the full scan or claim live-platform validation.

Existing Windows agent/run.rs work is uncommitted. Its current starts_early permits only read, unlike the broader pinned HEAD list. The existing change is preserved; current behavior and HEAD are not interchangeable.

## Facts the code already answers

These are observations, not questions for you. Source references identify the evidence; a proposed product promise appears only in the decision round below.

| Established fact | Implication | Evidence |
| --- | --- | --- |
| Input delivery is not outcome proof | Delivery and status are independent. The general further-input barrier applies to consequential input, explicit expectations, or unknown delivery. Ordinary delivered-but-unverified input does not always block another action. | Sources/Clinqy/ActionOutcome.swift:5-20 |
| Unconfirmed completion is structurally not successful | Remaining unconfirmed items or formatting produce ok=false and the unconfirmed status, even if an internal caller supplied ok=true. Missing outputs, unresolved input and open checklist items also gate success. | Sources/Clinqy/Agent.swift:6864-6894 |
| Background escalation has a hierarchy | Explicit foregroundForbidden/existingBackgroundOnly constraints defeat remembered permission. Eligible native tasks can use an existing per-app foreground rule. Isolated browser jobs do not fall back to arbitrary desktop input. | Sources/Clinqy/Agent.swift:3011-3048 |
| Mac restart preserves uncertainty | Prepared dispatches become unknown. Pending input retains provenance and becomes unverified. Explicit resume keeps the durable task identity and requires inspection rather than replaying stored input. | Sources/Clinqy/TaskStore.swift:145-170; Sources/Clinqy/TaskStore.swift:237-258 |
| Windows recovery is less detailed | Interrupted records retain a pending action kind and require review/fresh instructions. This file has no equivalent structured Mac action journal/provenance or requestResume path. | windows/crates/clinqy-core/src/taskstore.rs:137-148; windows/crates/clinqy-core/src/taskstore.rs:264-274 |
| Browser jobs and delegation are different | Browser jobs have isolated controller state and targets; extension commands serialize within a tab. Delegated workers provide bounded research/drafting results and do not receive the lead’s desktop input or writable shared tab. | Sources/Clinqy/Agent.swift:877-902; extension/bridge.js:58-70; Sources/Clinqy/DelegationWorker.swift:3-4 |
| Retry policy depends on the boundary | Mac Codex transport fallback is a startup choice before actual model input. A failed sent turn is not automatically replayed through another transport. Windows HTTP does have bounded 429/503 retries. A universal “no retries” description would be false. | Sources/Clinqy/Providers.swift:362-375; windows/crates/clinqy-core/src/session.rs:716-730 |
| Not all replay uses the same admission rule | Saved workflows can match parameterized templates. Learned-route automatic replay separately requires an exact normalized request, at least 2 uses, no misses and no risky steps. Both still use guarded execution. | Sources/Clinqy/Agent.swift:928-949; Sources/Clinqy/Workflow.swift:303-309 |
| Test mode is not a normal durable run | The checkbox fixture uses test=1, bypassing normal task/history storage. Its interaction is useful as an example, but cannot demonstrate the durable journaling path. | tests/run.sh:50-58; tests/run.sh:85-90; Sources/Clinqy/Agent.swift:904-919 |

## Round 1: the decision frontier

These three contract decisions can be answered independently. Answer yes to accept the recommendation, or replace it with a precise alternative. Later questions remain blocked until the relevant parent decision is settled.

### ❓ Q1 - Evidence and completion

Should Clinqy preserve separate delivery and confirmation states, block unresolved consequential or unknown-delivery mutations, and report unconfirmed required outcomes as not successful?

#### Concrete scenario

Clinqy clicks Submit. The connection drops before a reply, and the page still shows the original form. Another Submit could duplicate the request. Separately, an ordinary navigation click may have been delivered and can be inspected without freezing every later read.

➡️ Recommendation: Yes. Preserve the consequence-aware barrier. Inspect the existing outcome before repeating uncertain consequential input; allow safe inspection, and never label an unconfirmed required outcome successful.

Trade-off: This favors truthful results and avoids duplicate effects, at the cost of stopping some work that may actually have completed. It does not require every ordinary interaction to block all subsequent input.

Code baseline: Sources/Clinqy/ActionOutcome.swift:18-20; Sources/Clinqy/Agent.swift:3073-3086; Sources/Clinqy/Agent.swift:6888-6894

Your answer: ____________________

Unblocks: Evidence rules per action class; acceptable independent proof; ordinary unverified action handling; recovery UX; limits on retries after observation.

### ❓ Q2 - The background promise

Should explicit background-only or existing-target instructions forbid foreground escalation, while eligible native tasks may use an explicit remembered per-app foreground permission?

#### Concrete scenario

You previously allowed TextEdit foreground fallback. Today you explicitly ask to work only in its existing background window. Later the native lane cannot type there. Does yesterday’s permission override today’s constraint?

➡️ Recommendation: Yes to this hierarchy: the current explicit constraint wins. An eligible unconstrained native task may use remembered per-app permission, with the mode change visible and the original target preserved. An isolated browser job never escapes into unrelated desktop input.

Trade-off: A strict current-task constraint can leave work unfinished. Standing permission reduces repeated questions for other tasks, but its scope and revocation must be understandable.

Code baseline: Sources/Clinqy/Agent.swift:3011-3048; Sources/Clinqy/TaskContext.swift:64-71

Your answer: ____________________

Unblocks: Standing-permission scope, revocation and UI wording; attention/handoff behavior; whether queued follow-ups inherit restrictions; focus-interference acceptance criteria.

### ❓ Q3 - Mac and Windows guarantees

Should Mac and Windows share the same public ownership, uncertainty, cancellation and truthful-completion guarantees while publishing separate capability support?

#### Concrete scenario

A Mac task can retain detailed provenance and explicitly resume an interrupted run. Windows currently retains a thinner pending-kind record. A user sees the same product name on both systems and may assume identical recovery behavior.

➡️ Recommendation: Yes. Specify a shared observable contract and a visible platform capability matrix. Treat a missing safety guarantee as a limitation to disclose or close, rather than inferring parity from shared terminology. Keep separate implementations unless a concrete migration is justified.

Trade-off: This avoids promising identical features or forcing an immediate rewrite. It still creates work to define, test and disclose each guarantee, especially Windows recovery and cancellation behavior.

Code baseline: Sources/Clinqy/TaskStore.swift:145-170; Sources/Clinqy/TaskStore.swift:237-258; windows/crates/clinqy-core/src/taskstore.rs:137-148; windows/crates/clinqy-app/src/mcp.rs:63-68

Your answer: ____________________

Unblocks: Mandatory common guarantees; unsupported-capability responses; Windows recovery depth; MCP cancellation semantics; cross-platform acceptance fixtures and release gates.

## Design tree: what comes after your answers

| Settled parent needed | Next branch to investigate | Why it is not decided now |
| --- | --- | --- |
| Q1 | Classify click, text, submission, upload, filesystem/API action and generated artifact evidence. | A universal receipt rule would conceal different failure modes. |
| Q1 | Decide how to inspect, resolve and resume uncertain work after disconnect or restart. | The recovery UX depends on the chosen evidence contract. |
| Q1 | Separate retrying a read/model request from repeating a user-visible side effect. | Transport retry rules cannot substitute for effect evidence. |
| Q2 | Specify per-app standing permission scope, visible mode change, revocation and queued-task inheritance. | The consent hierarchy must be accepted before selecting its storage/UI details. |
| Q2 | Define focus, keyboard, clipboard and pointer noninterference criteria for each background lane. | The lane and escalation promise determine what counts as a violation. |
| Q3 | Publish a capability matrix and separate shared contract tests from OS-specific UI tests. | The minimum common guarantees must be chosen first. |
| Q3 | Choose whether Windows needs richer provenance/resume and task-scoped cancellation before the next release. | This is a product/release decision, not a conclusion implied by missing Swift types. |
| Q1 + Q2 + Q3 | Choose milestones and promotion criteria; then derive a spec and implementation plan. | Sequencing before these choices would silently turn recommendations into commitments. |

## Scenarios to use in the next round

These are stress cases, not extra questions to answer this round. Their proposed assertions must be adjusted to your decisions before they become acceptance criteria.

| Scenario | Candidate assertion | What it exposes |
| --- | --- | --- |
| Submit delivered; reply lost | Observe the original target and resolve uncertainty before another consequential mutation. | Duplicate submission and false failure. |
| A news ticker changes after Pay | Unrelated page churn does not confirm payment. | Generic-change evidence mistaken for goal evidence. |
| An upload input clears immediately | Delivery, visible filename and server acceptance remain separate claims. | Blind re-upload after an accepted assignment. |
| The observed DOM node is replaced | The old element reference is refused; the new observation determines the target. | Stale IDs and identity drift. |
| A retired socket replies late | Its reply cannot complete a request belonging to the new connection. | Cross-connection correlation. |
| A user types in an adopted tab | Release ownership and do not keep sending input into the user’s session. | Takeover, cleanup and race handling. |
| Background-only task meets unsupported native control | Refuse or ask for scoped attention without violating the explicit target/mode restriction. | Standing consent versus current constraints. |
| Cancel while a mouse button is held | Stop remaining stages and release held input; do not pretend delivered input was undone. | Delivery boundaries and cleanup. |
| Restart after prepared dispatch | Preserve the possibility that input occurred; do not silently replay it. | Durability and external side-effect uncertainty. |
| Two browser jobs plus a native task | Keep target/service state isolated and enforce each lane’s capacity independently. | Concurrency confused with shared input authority. |
| Saved workflow no longer finds a unique target | Reobserve and return to guarded reasoning; do not choose by proximity alone. | Replay admission versus safe execution. |
| Windows MCP caller times out | Report that the app task may still be running; distinguish timeout from cancellation. | Surface-level cross-platform parity. |

## Decision register

| Decision | State | Recommendation accepted? | Record to create after agreement |
| --- | --- | --- | --- |
| Q1 Evidence and completion | Open | No answer yet | Consider an ADR only if the actual decision passes all three ADR gates. |
| Q2 The background promise | Open | No answer yet | Consider an ADR only if the actual decision passes all three ADR gates. |
| Q3 Mac and Windows guarantees | Open | No answer yet | Consider an ADR only if the actual decision passes all three ADR gates. |

> **No inferred historical ADRs**
> Existing code shows what was built, not all reasons for choosing it. Do not invent rejected alternatives or treat today’s recommendation as a decision made by the original authors.

## Vocabulary resolved from the current code

The repository now has GLOSSARY.md. It records existing domain terms, without implementation instructions. These definitions can be challenged during the interview; they are not approval of the proposed product contracts.

### Task

A user's requested piece of work, including the outcomes still owed to that user.

Avoid: Click sequence, model turn

### Run

An execution of a Task, from its start until it stops or reaches a reported result.

Avoid: Task definition, model conversation

### Input delivery

The dispatch of an interaction to its intended target, distinct from evidence that the desired result happened.

Avoid: Success, task completion

### Confirmed effect

An observed result that supports the effect claimed for an interaction.

Avoid: Input delivered, screen changed

### Uncertain effect

An interaction whose delivery or resulting effect is unresolved.

Avoid: Safe to retry, definitely failed

### Outcome requirement

A result that is still owed before a Task may be reported complete.

Avoid: Planned click, attempted step

### Observation

A bounded view of a particular app, window, or browser document at a particular moment.

Avoid: Continuous awareness, current screen without a target

### Owned tab

A browser tab assigned to a particular Run, whether created for that work or explicitly adopted.

Avoid: Active tab, any open tab

### Adopted tab

An existing user tab temporarily assigned as an Owned tab for a Run.

Avoid: Newly created task tab

### Browser job

A Run with its own browser target and execution state.

Avoid: Delegated worker, extra desktop operator

### Delegated worker

A bounded research, analysis, or drafting assignment whose result returns to the lead Run.

Avoid: Browser job, independent authority to act

## Evidence and validation limits

- The previous walkthrough’s 17 selected regression entry points passed in a detached temporary checkout. That result is inherited evidence, not a fresh run for this document.
- Extension JavaScript checks use mocked Chrome/DOM fixtures. The focused Swift checks cover selected logic; live desktop flows and Windows GUI behavior were not run.
- A separate fresh-context agent verified the key source claims in this document. Static inspection does not prove focus noninterference, provider behavior in production or cross-platform parity.
- The existing uncommitted Windows change is preserved. No commit, push, install of Clinqy, or live desktop action was performed for this grill.

## How to continue

1. Answer Q1, Q2 and Q3 with “yes” or your replacement contract. The optional answer boxes in the HTML save only in this browser; they do not send replies to the agent.
2. Resolve any conflicting vocabulary in GLOSSARY.md as it comes up. Keep specifications and implementation detail out of the glossary.
3. Recompute the decision frontier from the answers. Ask only the newly unblocked round; keep unanswered branches explicit.
4. Offer an ADR only for an agreed decision that is hard to reverse, surprising without context, and the result of a real trade-off.
5. When all branches are settled, confirm shared understanding, then turn the agreed answers into a spec. Implementation is a separate step.

Skills used: mattpocock/skills grill-with-docs, grilling and domain-modeling. The installed grilling workflow requires rounds: “Then wait for the user’s answers before the next round.” This document stops at that first decision frontier rather than inventing answers.
