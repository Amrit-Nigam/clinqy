# Mac QA, 15 December 2026

## Live checks

The local Mac build used Clinqy’s existing development signing identity. The Mac app reported six core permissions enabled. A live Codex CLI connection check succeeded with the selected gpt-6-luna model. No subscription, API key or preferred browser settings were changed.

| Area | Evidence |
| --- | --- |
| Native Mac controls | A temporary AppKit window received the intended text. A stale action was refused. A fresh action triggered the button once. Verification used both the visible label and an independent counter in the fixture. |
| Model-directed work | Codex edited the named lab window and verified the resulting label. Separate runs returned the expected second and third counts. |
| Browser | A disposable Brave profile loaded extension 1.9.17. A wrong field label was refused. The local form received the correct text and checkbox state. The preview button fired once, verified from the page and a local server receipt. The foreground app, mouse position and pasteboard change count matched before and after this sequence. |
| Telegram | A local check matched the open Ardia conversation to the paired bot. The synthetic Solar Lab result and verified task status were visible in Telegram Web. The bot also answered a live `/help` request in Telegram Web. Its response listed `/live`, `/watch`, `/agent` and `/schedule`. Task-specific stop, progress and routing edge cases used simulated updates. |
| WhatsApp | Confirmed the self-chat header before typing and before sending. One labeled QA message appeared in the conversation, with an empty composer afterward. Mac-to-Telegram mirroring and automatic screenshots were disabled for this test process only. |
| Chrome worker | 134 checks passed against temporary headless Chrome profiles, including lifecycle, document freshness, pointer gestures, coordinate guards, overlays, form readback and cross-origin frames. |
| UX | Reviewed 14 setup and dashboard renders, the Live panel with a long review label and 14 isolated workspace renders. Checked Chats, Today, Voice, Telegram, Schedules, Saved and Connections at 660 × 480 in light mode and 1010 × 685 in dark mode. The isolated workspace used a temporary home and test account states. Use the running app’s permissions check for actual grants. |

## Release checks

The development preview was built with `bash build.sh --signed-preview`. The final app opened with normal settings and reported all six Mac permissions enabled. The installed app and CLI link were left in place.

- All 54 standalone regression commands from `.github/workflows/mac-checks.yml` exited successfully. These included 461 workspace checks, 20 Google tool checks, 455 Telegram assertions, 76 local command checks, 22 command presentation checks, 21 provider setup checks and 56 Realtime protocol checks.
- The extracted preview passed ZIP integrity, `codesign --verify --deep --strict`, a byte comparison against the signed executable and a Mach-O UUID comparison against the release build. The additional `tests/packaged-providers.sh` check passed against the extracted executable with simulated Claude and Codex logins and a loopback API.
- Two runs of the disposable native test passed on the final build. The following local CLI round trips include process startup and exclude model inference. These are individual observations on one Mac while other checks were running.

| Operation | First run | Second run |
| --- | ---: | ---: |
| First window observation | 712 ms | 563 ms |
| Type in a new field | 262 ms | 510 ms |
| Reject a stale click | 51 ms | 62 ms |
| Read the field again | 118 ms | 155 ms |
| Click the button | 289 ms | 405 ms |
| Read the result | 192 ms | 175 ms |
| Verify visible result | 192 ms | 198 ms |

## Repeat the native check

With the exact Clinqy build open and its startup prompt approved, run the following from the repo root.

```sh
python3 tests/live-native-smoke.py --timings /path/to/Clinqy.app
```

This is an optional live test on a real Mac. It creates a temporary app with a unique bundle identifier and a disposable form. It uses the real task controller and produces task records. If Telegram mirroring is enabled, test activity may appear in the paired chat. It does not require a model request. The fixture exits when the test ends, with an independent two-minute timeout.

## Coverage boundaries

The dedicated native compatibility helper compiled but skipped its own permission-dependent checks. The signed app exercised live native input through the separate disposable window. The real Claude CLI was signed out. No microphone recording, paid Realtime session, transaction, lock or sleep cycle, personal document upload, software installation, or Windows desktop test was performed.

The personal Chrome profile still had no extension connection after launching Chrome. Background web control requires a connection in the configured browser. Use **Set Up Clinqy → Browser extension** to connect the bundled version. The disposable browser profile was closed after testing.
