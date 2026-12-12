<p align="center"><img src="../assets/AppIcon.png" alt="" width="112" height="112"></p>

# Clinqy for Windows

The same Clinqy as on the Mac: press **Ctrl+Alt**, type or say what you want, and the small glowing companion
cursor goes and does it on screen. It clicks the taskbar, types into the address bar, ticks the checkboxes and fills
the form, asks you before anything consequential, remembers useful things about you, and can learn a task by
watching you do it once.

It's a native Windows app (Rust: UI Automation, SendInput, Windows OCR, WebView2), not a port of the Swift code, but
it shares everything that matters with the Mac app: the browser extension, the settings file, memory, history,
workflows, skills, the prompt, the `clinqy` command and the MCP server. A workflow or QA test recorded on a Mac
replays on Windows.

The core now archives tasks in `%APPDATA%\Clinqy\task-memory.sqlite` beyond the 200-entry History menu, retrieves relevant past work and follow-up corrections, streams API replies, and supports `delegate`/`collect` with independent sessions, dependencies, duplicate reuse, bounded concurrency and cancellation. Configure `DELEGATION`, `DELEGATE_MODEL`, `DELEGATE_CONCURRENCY` (default 3, maximum 6) and `DELEGATE_TIMEOUT`. Workers read public HTTP text and local text files; authenticated isolated browser sources remain Mac-only. Worker-generated tasks are excluded from automatic UI-only replay.

Core regression checks (also runnable on macOS):

```sh
cargo test -p clinqy-core --lib
cargo clippy -p clinqy-core --all-targets -- -D warnings
```

## Install

**Requirements:** Windows 10 (1903+) or 11, x64. WebView2 (built into Windows 11 and current Windows 10).

1. [Download Clinqy for Windows](https://clinqy.vercel.app/api/windows-download?asset=preferred) and run
   `Clinqy-windows-x64.exe`. It installs to `%LOCALAPPDATA%\Programs\Clinqy`, adds desktop and Start menu shortcuts,
   adds `clinqy` to PATH for new terminals, and starts Clinqy. SmartScreen may warn because the installer is unsigned.
2. In guided setup, choose whether Clinqy can send a model test and use your mouse to load its extension. Follow any
   instructions to sign in, restart a coding agent, or load the extension manually. You can retry or finish later.
   If the current release serves a ZIP, extract it and run **Install Clinqy.bat**, then run `clinqy setup` in a new terminal.

For a script-based install, the release ZIP still includes **Install Clinqy.bat** and PowerShell support. Use the setup
prompt in the [main README](../README.md#setup-on-windows), or extract the ZIP and run the batch file.

The [step-by-step setup guide](SETUP.md) has every step, what you should see and fixes for common problems.

For console setup, run `clinqy setup` in a new terminal. It ends with a "Needs you" list. Each step
also works alone:

```powershell
clinqy model              # the AI Clinqy uses (`clinqy model agy`, `claude`, `codex`, `ollama`…; `auto` is the default)
clinqy models             # the models it offers on this PC (`clinqy model codex gpt-6.1-terra` picks one)
clinqy extension install  # Clinqy loads its own extension into Chrome, Edge or Brave
clinqy connect all        # MCP for coding agents: all, or claude, codex, agy, cursor, gemini, windsurf
clinqy doctor
clinqy update             # install the newest version, keeping your settings and data
```

Everything is also in the Clinqy window: the gear on the command bar, or tray icon → **Dashboard…**. Select
**Uninstall Clinqy** in the Start menu, or run `Uninstall Clinqy.bat` in the install folder. Use `uninstall.ps1 -Purge`
from that folder only when you also want to delete your settings and data.

## Using it

| | |
|---|---|
| **Tap Ctrl+Alt** | Open the command bar. Type, press Enter. |
| **Hold Ctrl+H** | Talk: it listens only while you hold it and sends when you let go (on-device Whisper, downloaded the first time). A quick tap still reaches the app in front. |
| **Ctrl+Alt while it works** | Add to the task or change the plan; **Pause** / **Resume** (holds before its next step) or **Stop** (at once). |
| **Ctrl+P / Ctrl+S while it works** | Pause or resume / stop. Only while a task runs, so they're Print and Save the rest of the time. In a background task press twice within 2 seconds: the first press still reaches your app. `PAUSE_HOTKEY` and `STOP_HOTKEY` change them. |
| **Follow up** on the finished card, or `clinqy add "…"` | More for the task, any time. A finished task carries on from where it was, with everything you added. |
| **Drag the capsule or the bar** | Move it anywhere. It's back at the top center the next time it opens. |
| **Click the tray icon while it works** | Stop. The tray menu also has Pause. `clinqy pause`, `clinqy resume` and `clinqy stop` work from a terminal. |
| **Esc** | Close the bar. |

The footer of the bar has the same tools as on the Mac: **Dry run** (it points at everything it would click and
type, without doing it), **Circle** (draw a loop around something on screen and ask about "this"), **Watch & learn**
(do a task once while it watches; it learns it as a skill), **Skills** and **History** (continue, run again, save
as a workflow).

Only the left Alt counts, so AltGr typing (Ctrl+Alt on many keyboards) never opens Clinqy. Another chord:
`HOTKEY=ctrl+win` (or `ctrl+shift`, `alt+win`) in the settings file.

## Background tasks

Say "in the background" in a request, or turn on Background on the bar, and Clinqy works in a separate headless Chrome or
Edge with its own profile, while you keep your mouse, keyboard, clipboard and windows. It never falls back to your desktop:
anything that can't be done hidden stops and asks, on a card in the top right (**Run in foreground**, **Keep in
background**, **Stop task**), and it tells you when it switches. A badge shows it's working; click it for the live view.
Tasks are saved in `%APPDATA%\Clinqy\tasks.json` and are never replayed after a restart. `clinqy run --background`, and
`background` on the MCP tool, do the same.

## The `clinqy` command and MCP

Same commands as on the Mac, for terminals and coding agents:

```powershell
clinqy run "open my latest invoice in Downloads and email it to Priya"
clinqy run --dry "turn on dark mode"          # show, don't do
clinqy qa tests\qa\checkout.md                # a QA test (Markdown), learned once then replayed
clinqy workflow "weekly report" week=32
clinqy look                                   # what's on screen, as text
clinqy setup                                  # everything at once, then what still needs you
clinqy doctor                                 # what's set up
clinqy tasks                                  # recent tasks and what happened to them
clinqy mcp                                    # stdio MCP server: clinqy_run, clinqy_look, clinqy_stats
```

`clinqy://` links work as on the Mac (registered by the app).

## Where things are

| | |
|---|---|
| Settings | `%USERPROFILE%\.config\clinqy\env` (same file and keys as the Mac; template: `env.example`) |
| History, memory, workflows, skills, profile | `%APPDATA%\Clinqy` |
| Logs | `%LOCALAPPDATA%\Clinqy\Logs\agent.log` and `runs.jsonl` |
| Voice models | `%LOCALAPPDATA%\Clinqy\voice` |

Everything stays on your PC except the model calls, which go only to the provider you chose. Clinqy's own windows
are kept out of screenshots and screen shares, so it never sees (or shows) itself.

## Build from source

Needs Rust (MSVC toolchain, `rustup default stable-x86_64-pc-windows-msvc`) and the Visual Studio C++ build tools.
For the EXE, install [Inno Setup 6.7.4](https://jrsoftware.org/files/is6-whatsnew.htm). The build checks the compiler
version and looks for `ISCC.exe` on PATH or in the standard Inno Setup 6 folder.

```powershell
cd windows
cargo build                                    # debug: target\debug\ClinqyApp.exe and clinqy.exe
cargo test
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-release.ps1
```

The release build writes the ZIP, EXE, and both SHA-256 checksum files to `windows\dist`. If Inno Setup is missing
or the compiler fails, the build returns an error and the ZIP remains available. To open guided setup again after
installing WebView2, run `& "$env:LOCALAPPDATA\Programs\Clinqy\ClinqyApp.exe" --installer-setup` in PowerShell.

For the first EXE release, set the Windows workspace to a version newer than 0.3.3 so existing clients can update.
Upload the ZIP, EXE, checksum files, and `windows/scripts/install.ps1` to the matching `windows-vX.Y.Z` GitHub release.
Publish once all assets are attached. The website serves the ZIP until the current release includes an EXE.
`clinqy update` continues to verify and install the ZIP. Use the EXE to migrate from releases older than 0.3.1.
After an EXE install, use ZIPs from that release or newer so the uninstaller knows about the EXE's shortcuts.

A debug build finds the browser extension in the repo's `extension\` folder. To take screenshots *of* Clinqy (for
docs), start it with `CLINQY_CAPTURABLE=1`.

## How it's built

```
windows/
  crates/clinqy-core      the agent: models, prompt, the loop, memory, history, workflows, browser bridge.
                          No OS APIs; talks to the OS through the Platform and Buddy traits.
  crates/clinqy-windows   the Windows layer: UI Automation, input, screen capture, OCR, clipboard, hotkey,
                          the companion cursor, the status island, Circle.
  crates/clinqy-app       ClinqyApp.exe (tray, command bar, result card, voice, Watch & learn) and clinqy.exe
                          (CLI, MCP), talking over a per-user named pipe.
  scripts/                build-release, install, uninstall.
```

The command bar and result card are WebView2 pages styled with the Mac app's exact tokens (`ui/web/shared.css`); the
companion cursor, status island and Circle overlay are drawn natively (tiny-skia on layered windows) so they can be
click-through and never take focus.
