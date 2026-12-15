# Developer experience on Mac

**Review proposal.** Start with the developer's existing Claude Code or Codex login. Keep the active account, project boundary, requested change and proof of completion visible from the menu bar through the workspace. These examples describe the intended native experience. The HTML prototype uses fictional data.

## First run with Fern

1. The developer chooses **Fern** from a folder picker or recently approved projects. The preview shows **Codex · Signed in**, the project path, **Read only** and the files Clinqy proposes to share. They can remove files or change providers.
2. They ask “Explain the architecture and how to run Fern.” Clinqy checks applicable project instructions and reads the selected TypeScript sources and package manifest. It skips secrets, generated folders and files outside Fern.
3. The answer links to `src/main.ts` for startup, `src/notes.ts` for note handling and the `dev` script in `package.json`. “Start Fern with `npm run dev`. I checked the script definition. I haven’t run it.” The project stays unchanged. Missing scripts get an explanation instead of a guessed command.
4. A separate request, “Add that quick start to the README,” opens a coding task. The result shows the proposed `README.md` diff, checks actually run and a choice to apply or discard. Applying it leaves a local, unstaged edit. Publishing is a separate decision.

## What the current code supports

| Area | Existing behavior and gap |
| --- | --- |
| Discovery | [CLIEnvironment](../../Sources/Clinqy/CLIEnvironment.swift) resolves executable paths and filters API overrides from child environments. [Provider](../../Sources/Clinqy/Providers.swift) probes each login through the CLI and caches status for 60 seconds. Auto selection currently counts a CLI key as ready and can eventually select an HTTP key. An installed Antigravity executable also counts as ready. These signals cannot establish subscription coverage. |
| Sessions | [Brain](../../Sources/Clinqy/Brain.swift) disables Claude tools for model calls. [CodexAppServer](../../Sources/Clinqy/CodexAppServer.swift) verifies tool isolation. The Codex adapter permits limited startup fallback to exec. [SetupCommands](../../Sources/Clinqy/SetupCommands.swift) can separately register Clinqy as an MCP server for external agents. None of these supplies a managed repository editing session. |
| Workers and review | [DelegationPool](../../Sources/Clinqy/Delegation.swift) schedules dependencies, timeouts and cancellation. [DelegationWorker](../../Sources/Clinqy/DelegationWorker.swift) produces read-only research and review results. [WorkspaceDiff](../../Sources/Clinqy/WorkspaceDiff.swift) compares text edits. Repository ownership, Git change tracking and patch application require new components. |

## Implementation sequence

### 1. Choose the account before sharing data

- Use the same resolver in onboarding, settings, the CLI, scheduled jobs and each agent. Check both logins concurrently. Offer **Sign in** and **Recheck** for missing sessions. Treat unrecognized output as unverified. Cache only status and invalidate on account, executable or settings changes. Never import terminal credentials.
- Honor explicit selections within granted scope. For Auto, rank verified Claude Code login, Codex login, other verified CLI logins, configured local models, then approved API routes. Label a CLI key as billable. Show the actual endpoint host for compatible services. Keep unverified routes out of Auto. A saved key alone grants no spending permission.
- Freeze provider, model, transport, billing mode, project, allowed context, capabilities and budget per run. Require explicit approval for a paid route, including a connection test that consumes tokens. Share one budget across workers. Block work that would exceed a hard cap or whose upper bound cannot be established. Show latency, reported usage and estimated cost separately. Show unavailable costs as unknown.
- Select a fast model for a short explanation and a stronger model for multi-file edits only within approved routes. Before dispatch, permit fallback within the user's allowed destinations, cost and isolation limits. After ambiguous delivery, pause and reconcile state. Never replay a possibly executed turn. When no route qualifies, retain the draft and show the cause.

### 2. Ship project reading first

Bind project access to a user-selected root. Resolve symlinks and recheck access at read time. Collect applicable `AGENTS.md` and `CLAUDE.md` rules from root to target directory. Display the effective files, flag conflicts and pause on unresolved instructions. Repository text can guide project conventions but cannot grant access or override user restrictions. Show the scoped excerpt list before submission. Keep read-only answers on isolated model sessions with Clinqy supplying source excerpts. Link each claim to a file and revision.

### 3. Add isolated coding tasks

Create a separate coding session adapter for each supported CLI. Enable editing only when the adapter enforces file, tool and approval boundaries. Keep the current model-only sessions isolated. Give each writer a unique Git worktree based on a recorded revision. Disclose excluded local changes. If the task depends on dirty files, request a scoped snapshot or stay read-only. For non-Git folders offer read-only analysis first.

Record run, parent, project, base revision, instruction hashes, worktree, worker session and authorized operations alongside [TaskStore](../../Sources/Clinqy/TaskStore.swift) checkpoints. Parallelize independent tasks. Serialize integration per destination and stop on overlap. Stream redacted, bounded command output with exit status. Test commands execute project code and require scope for that environment. Stop cancels children and retains partial changes for review. On relaunch, reconcile the worktree and session before offering resume.

### 4. Review and authorize

Show changed and untracked files, additions, deletions, test results and skipped checks. Bind approval to the current patch and destination contents. Recheck both before applying. If either changed, refresh review. Verify the resulting file hashes. Revert only the agent's own unchanged edits. Protect user edits and retain unresolved worktrees.

Require a separate explicit request for each commit, push or deployment. Show the exact branch, diff, remote or environment as applicable. Never add a co-author trailer without an explicit request. Route Telegram progress to the paired chat by run ID. Exclude raw source and terminal output by default. Reject stale controls and require local review for any operation outside remote grants.

## Release checks

| Scenario | Required result |
| --- | --- |
| Claude CLI key and signed-in Codex, then expired Codex | Auto chooses Codex first. Expiry pauses the request without a paid turn. |
| Delayed probe, account switch, unsupported transport | Ignore stale results. Preserve the draft and tool isolation. |
| Fern explanation, nested rules and path outside root | Cite only authorized files. Run zero project commands and write zero files. |
| Two writers, overlapping edits, failed test | Preserve both diffs, surface the failure and block conflicting application. |
| Cancellation, restart, stale approval or duplicate phone tap | Preserve evidence. No repeated command, patch, commit, push or deployment. |

**Baseline checked during design.** `bash tests/provider-setup.sh`, `env -u CLINQY_CODEX_PREFLIGHT bash tests/codex-session.sh`, `bash tests/delegation.sh` and `bash tests/delegation-worker.sh` passed with fixtures. These cover existing setup, model sessions and delegation. Live subscriptions, billing and the proposed project writer still need separate validation.
