# Mac dashboard QA, 17 December 2026

## Reproduce locally

Run `bash tests/dashboard.sh` and `bash tests/companion-center.sh` on a Mac. They use disposable homes and render the native views offscreen. The dashboard check covers navigation and settings at 900 × 640 and 1080 × 680. Run `bash tests/playback.sh` for playback policy checks. With video paused, append `--system` to exercise a real display sleep assertion from a second process.

For the following opt-in checks, launch the exact Clinqy app you intend to test and leave it idle. The app writes ordinary task receipts. If you have Telegram mirroring enabled, updates can reach your paired chat. Use a test profile or turn off mirroring first if needed.

- `python3 tests/live-native-smoke.py /Applications/Clinqy.app --timings` opens a disposable AppKit window. The test enters a value, rejects reuse of a consumed observation, refreshes the window, clicks once, verifies the UI and checks the fixture's independent result file.
- `python3 tests/live-browser-smoke.py /Applications/Clinqy.app` requires Brave Browser in Applications and all Brave windows closed. The script starts a temporary profile with the bundled extension and opens a loopback form. Clinqy locates that tab, types a value, clicks once and verifies the result. The fixture checks the request count independently and closes its browser process.

## Results

The installed development build retained its existing macOS permission grants. All nine sidebar destinations and five dashboard tabs opened. The Overview and Dashboard entries share a view. The provider shortcut opened AI & Model and the workspace Settings button opened Settings. Command-W closed the workspace and Tasks & Recovery. In task search, Escape cleared the query and a second Escape closed the window. A weekday routine opened at 9 AM local time and was cancelled without saving.

Both opt-in smoke tests passed. The browser test used a temporary Brave profile and extension 1.9.17. The separate preview also handled a two-turn text conversation through a signed-in Codex CLI account and read a fixture project's entry file, scripts and direct import without running the project.

Prime Video played with audio while the preview detected a WebKit video signal. The end-of-playback delay was exercised separately with the system assertion fixture. No other streaming service was verified. The provider suites used fixtures for Claude Code and API responses. Telegram attachment, callback and concurrency checks used a mock transport.
