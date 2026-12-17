<p align="center"><img src="assets/AppIcon.png" alt="" width="128" height="128"></p>

# Clinqy

**Your cursor's clingy partner.** Your Mac, on autopilot — and you can watch it work.

Clinqy is a macOS menu-bar assistant that uses your Mac the way you would. Press **⌃⌥**, type or say what you want, and a small glowing companion cursor goes and does it on screen. It clicks the Dock, types into the address bar, ticks the checkboxes and fills the form. It asks you before anything consequential, remembers useful things about you, and can learn a task by watching you do it once.

```
"book me a flight to Mumbai"         "where's the brightness setting?"
"tick Keynote and Design panel"      "what's the phone number on my resume?"
"message mom I'll be late"           "in the background, add a reminder to call Raj"
```

> **On Windows?** Clinqy runs there too, with the same browser extension, settings and workflows. [**Download it for Windows**](https://clinqy.vercel.app/api/windows-download) and see [Setup on Windows](#setup-on-windows).

## Setup guide

Download, paste one prompt into your coding agent, done. It needs macOS 14 or later on Apple silicon.

**1. Download** **[`Clinqy.dmg`](https://clinqy.vercel.app/api/mac-download)**, open it and drag Clinqy into Applications. Clinqy isn't notarized by Apple yet, so the first time you open it macOS blocks it: open **System Settings → Privacy & Security**, scroll down and click **Open Anyway**. (You can skip this step: the prompt installs Clinqy too, and then macOS doesn't block it.)

**2. Paste this into your coding agent** (Claude Code, Codex, agy, Cursor, Gemini CLI or Windsurf). There's nothing to fill in. It uses the AI you already have, in this order: signed-in Claude Code, then signed-in Codex, then agy, then an API key. It asks for Clinqy's permissions, adds the browser extension (Clinqy loads it into your browser itself), connects the agent you pasted it into, and checks everything. Want a particular AI? Change the first line to `claude cli`, `codex cli`, `agy cli`, `ollama qwen3-vl` or `anthropic api key` (or `openai`, `gemini`, `openrouter`).

````text
Model: auto
Connect to: this agent

Set up Clinqy for Mac (https://github.com/Amrit-Nigam/clinqy) on this Mac for me, using the two lines above. Run the
commands yourself. Only stop when you need my answer or a click that only I can do.

1. Install Clinqy (this also updates an older copy). It needs macOS 14+ on Apple silicon and no admin rights:
     curl -fsSL -o /tmp/Clinqy.dmg https://clinqy.vercel.app/api/mac-download
     v=$(hdiutil attach -nobrowse /tmp/Clinqy.dmg | grep -o '/Volumes/.*'); pkill -x Clinqy; rm -rf /Applications/Clinqy.app
     ditto "$v/Clinqy.app" /Applications/Clinqy.app; hdiutil detach -quiet "$v"; open /Applications/Clinqy.app
   From then on use the full path: c=/Applications/Clinqy.app/Contents/MacOS/Clinqy
2. Set up the model with `$c model <name>`, then read what it prints.
   - "auto" (or blank): run `$c model auto`. It uses what this Mac has: Claude Code, then Codex, then agy, then an API
     key. If it has none of them, install Claude Code (`curl -fsSL https://claude.ai/install.sh | bash`) and run
     `$c model claude`.
   - Otherwise map my choice: claude, codex, agy, ollama <model>, or an API key: anthropic, openai, gemini, openrouter.
   - It checks that the model really answers. If it says a CLI isn't logged in, ask me to run `claude` (or `codex`,
     `agy`) once in a new terminal and log in, wait for me, then run `$c model test`.
   - API key: don't ask me to paste the key into this chat. Run `$c settings` (it opens the file), tell me which line
     to paste the key into, wait until I've saved it, then run `$c model test`.
3. Run `$c permissions`. Clinqy asks macOS for what it still needs. Tell me to turn each one it lists on for Clinqy in
   System Settings → Privacy & Security, wait for me, and run it again until it says all are on. (After Screen
   Recording, macOS asks to quit and reopen Clinqy: tell me to let it.)
4. Add the browser extension with `$c extension install` (add `chrome`, `arc`, `brave` or `edge` to pick one). Clinqy
   loads it by itself and moves the mouse for a minute, so tell me before you run it. If it fails, walk me through it
   by hand: it prints the folder to pick.
5. Connect coding agents with `$c connect <names>` (claude, codex, agy, cursor, gemini, windsurf). "this agent" means
   you: Claude Code → claude, Codex → codex, Antigravity → agy, Cursor → cursor, Gemini CLI → gemini, Windsurf →
   windsurf. Skip this if it says none.
6. Check it: run `$c doctor`, then `~/.local/bin/clinqy run --dry "open example.com"`, and show me the planned steps.
   Fix anything that isn't ready (the log is ~/Library/Logs/Clinqy/agent.log). Finish with a short summary, and tell
   me: tap ⌃⌥ (Control + Option) to type a request, hold it to say it.
````

**3. Tap ⌃⌥** and ask something, like "where's the brightness setting?"

**No coding agent?** Open Clinqy: the first time, its setup window walks you through the model, the permissions, the browser extension and the keys (menu-bar icon → **Set Up Clinqy…** brings it back). The Dashboard tab shows usage and lets you change the active provider, model and shortcuts. Or do the same in a terminal:

```bash
clinqy model              # which AI Clinqy uses; `clinqy model agy` (or claude, codex, ollama…) picks one and checks it answers
clinqy permissions        # which macOS permissions Clinqy still needs (it asks macOS for them)
clinqy extension install  # Clinqy loads its own extension into your browser (add chrome, arc, brave or edge to choose)
clinqy connect claude     # add Clinqy to coding agents over MCP: claude, codex, agy, cursor, gemini, windsurf
clinqy doctor             # what's ready
```

**Updates.** Clinqy for Mac checks GitHub for a new version once a day. When there is one, it asks once, and the menu-bar menu shows **Update to Clinqy x.y.z…**: it installs it and reopens, keeping your settings, memory, history and permissions. You can also run **Check for Updates…** from the menu, or `clinqy update` in a terminal.

API keys go in the settings file (`clinqy settings` opens it); all the settings are explained in [Choosing the model](#choosing-the-model) and [Configuration](#configuration). Building from source instead? See [Build & run](#build--run).

While a task runs, Clinqy uses an IOKit `PreventUserIdleSystemSleep` assertion to keep the Mac awake. Foreground tasks also prevent idle display sleep. Overlapping tasks share reference-counted assertions; finishing, failing, stopping, or quitting releases the relevant leases. Queued tasks hold none. This prevents idle sleep, not manual locking, lid-close sleep, or shutdown.

Mac releases use `MAC_VERSION` as the version source. `./make-dmg.sh` builds `dist/Clinqy.dmg` and a portable SHA-256 file; `./scripts/verify-mac-release.sh` checks the signed bundle and bundled extension. After committing and pushing release sources, maintainers run `./scripts/stage-mac-release.sh` on the signing Mac to upload a draft using the existing certificate. Merging into `main` runs Mac checks; only a successful main-branch check can publish a staged draft whose Mac sources match the merged commit. Windows stays the repository's latest release. The website, README and setup prompt use a stable Mac download endpoint that selects published Mac releases, so drafts and merge-time publishing do not break download links. No signing private key is uploaded to CI. Windows download buttons and setup commands resolve the latest published `windows-v` ZIP and installer independently; the site displays each platform’s published version. On Windows 0.3.1+, `clinqy update` upgrades in place. Windows 0.3.0 and older should reinstall the latest ZIP, keeping their data.

## Menu bar companion in the Mac preview

Open a local [preview build](#build--run) and choose **Open preview**. It uses your existing chats and settings. If enabled, Telegram and scheduled tasks can start. Click the eyes to open Clinqy. Right-click for the classic menu. The pin puts a draggable face on the desktop. Right-click the floating face to hide it.

- **Ask** opens a new chat for a text reply. **Task** can change apps and files. Check the provider and mode before pressing Return. Use Shift-Return for a new line. Choose **Chats** with text in the composer to move it to a new chat for review without sending.
- **Plan a Japan trip** fills in a task for you to review. Sending it asks the agent to create a note. **Explore a codebase** reads a local JavaScript or TypeScript folder with a `package.json`. It checks scripts, a likely entry file and nearby imports without running the project or sending files to a model.
- The panel shows up to four open tasks. Use **Tasks** for the full list and recovery. Pause, take over, hand back or stop a task when those controls are available. A separate red stop button appears during foreground control.
- The shield opens permissions setup. Follow the guide in System Settings. If Clinqy is missing, use **Show in Finder** or drag the app into a pane that accepts it. macOS requires you to approve access.

Local previews enable the eyes by default. Set `CLINQY_COMPANION=0` at launch for the classic menu, or `CLINQY_COMPANION=1` to opt in on a regular build. To keep the eyes enabled across launches, run `defaults write com.amritnigam.clinqy clinqy.companion.enabled -bool true` with Clinqy closed. The environment setting takes precedence. For a local check with isolated fixture data and no model requests, run `bash tests/companion-center.sh` on an unlocked Mac. Add `--menu` to briefly open both panel sizes and check their placement. Append an output directory to keep the three rendered screenshots.

## Dashboard and playback mode

Right-click the eyes and choose **Dashboard**. The sidebar opens Chats, Agents, Projects, Skills, Automations, Memory, Connections and Settings. The tabs under Dashboard show Overview, Usage, AI & Model, Background and Shortcuts. Choose **Settings → On launch** to change the starting view.

Press **⌘K** to find items across the workspace. In **Agents**, use **⌘F** to filter task titles, status or IDs. Parallel workers appear under their parent task. Open a row for details or use **Tasks & Recovery** for individual workers and result text. The sidebar shows your active provider and links to its model settings. Press **⌘,** for Settings and **⌘W** to close a window.

**Usage** shows daily requests for up to 14 active days in the selected period. Select a bar to read its total. When all requests in the period have token data, you can switch the chart to tokens.

Right-click the eyes and choose **Playback Mode**, or use **Dashboard → Settings → Playback mode**. **Automatic** listens for macOS video playback signals about once a second. It hides the cursor companion, floating face and notch, ends Live window sharing and pauses Mac screenshots, Read from Screen and background screen previews. It also prevents new virtual displays. After about 12 seconds without a playback signal, Clinqy restores the previous overlay preferences. Start Live sharing again manually when needed.

Detection uses display sleep requests and, on supported Macs, the audio output activity flag for the Prime Video and TV apps. It reads no page titles, URLs, screen pixels or audio samples. Any player that sends a recognized signal can trigger it, including a video in another tab. Some players send no signal or keep it active while paused. Choose **Always On** before pressing Play if a player requires it, or **Off** to disable detection and resume screen tools. The choice persists across launches. An existing manual pause stays on after upgrading until you choose Automatic.

Chat, schedules and browser automation can still run. If playback fails, try **Always On**, reload the player and press Play again. If needed, quit Clinqy and stop other screen sharing or recording.

Run `bash tests/dashboard.sh` and `bash tests/playback.sh` for isolated checks. With other video players paused, `bash tests/playback.sh --system` also exercises the macOS signal with a temporary display sleep assertion.

For live checks of an installed build, see the [Mac dashboard QA notes](implementation-notes/mac-dashboard-qa.md).

## Live Companion on Mac

Open **Live Companion** from the dashboard, sidebar or menu bar. In Chats & Agents, press **⇧⌘L**. You can also type `/live` in the command bar. Text after `/live` fills the composer for review. Choose **Dashboard → AI & Model** to see which terminal accounts are signed in, recheck after signing in, or pick an API provider.

- **Local commands** include `open Safari`, `open Notes`, `scroll down`, `scroll up`, `next tab`, `previous tab`, `go back` and `zoom in`. Tab, zoom and history shortcuts require a supported browser. Exact commands also work in the normal foreground task runner when there is no selection, attachment, follow-up or plan to review. A delivery receipt for navigation means Clinqy sent the command. Check the browser for the result.
- **Ask a question** by typing or tapping the mic. Live reuses one conversation with the selected Claude Code, Codex app-server or API provider. Use a vision-capable model for images. The mic in this mode uses Clinqy’s existing speech recognition.
- **Share a window** by focusing the target and choosing **Share**. Clinqy checks that window about twice a second locally. A question includes an image of the window, which can contain sensitive material. End sharing before opening private information. Changing the focused window ends the session. Accessibility and Screen Recording permissions are required.
- **Review a suggestion** before an AI action runs. Click suggestions must match a supported, named Accessibility control. Clinqy checks the pixels, control identity and window again when you approve. For other tasks use the usual command bar.
- **OpenAI Realtime** in the Live menu requires a separate OpenAI API key and uses API billing. Select it explicitly, then choose whether to share a window and turn on the mic. The microphone streams audio for up to 90 seconds. Shared images are sent on questions, with changed frames during speech limited to one per second and a final update at the turn boundary. Speak again to interrupt. Replies appear as text.
- **Stop** or Escape ends the conversation, microphone and sharing. Closing Live, locking the Mac or starting a main task also ends the session.

Live displays local dispatch time or first reply latency. In ordinary run timings, `first_action` is elapsed time to starting the first action and `local_command` is time in the local dispatcher, in milliseconds. These measure different parts of the interaction.

## Chats and agents on Mac

Open **Clinqy → Chats & Agents…** or hover under the camera cutout and click **Workspace**. On displays without a cutout, the compact control sits below the menu bar. Turn it off with **Clinqy → Preferences → Interactive Notch**. The usual ⌃⌥ command bar remains available.

From **Dashboard → Overview**, open Today, Chats, Talk or local examples. **On launch** selects the first window after setup. The default is Dashboard. Choose **Menu bar only** for a quiet launch. Reopening Clinqy from Finder still brings up Dashboard with that setting.

**Today** (⌘1 or `/today`) groups pending decisions, replies, active work, the next 24 hours of schedules, drafts and task results. Use ⌘2 to return to chats. Optional routine suggestions look locally for the same successful Ask or Draft request on at least two days in the last month, within an agent’s latest 200 messages. They skip attachments and known scheduled runs. Review the time and prompt before saving. You can disable suggestions in Today’s menu.

Choose **Plan my day…** to combine items from the Daily brief, due Saved reminders, upcoming schedules and draft excerpts. Choose items and put them in your preferred order. **Copy checklist** works locally. **Open Ask draft** opens a fresh chat with the selected items for review. If an item changes before export, Clinqy asks you to review the list again.

In **Today → Daily brief → Set up**, choose individual calendars and reminder lists and a local start hour. This feature is off by default. macOS asks for full access to the selected service. The brief only reads events and reminders. It checks for overlapping timed events, the next meeting, a free block between 9 am and 6 pm and incomplete reminders due today or in the previous seven days. All-day events and events marked free or declined are excluded. The notch can show a count without titles. Snooze an idea for an hour, hide it for the day, or open a suggested request in a new chat. Check the draft before sending. Calendar and reminder data only goes to a model if you send that draft. Turn off the brief in **Sources**. To revoke system access, use System Settings → Privacy & Security.

**Saved** (⌘3, `/saved`, or the bookmark in Today) keeps personal text copies on this Mac. Type `/note some text` in the command bar for a local editor, or right-click a chat message and choose **Save for later**. Search, pin, edit or mark a copy done. Open it in a fresh Ask or Draft chat as a quote and add your own request. Nothing goes to a model until you send. Clearing a chat leaves saved copies intact.

In **Saved → Templates**, start with a project update, study question or comparison. You can also write a note such as `Compare {{first option}} with {{second option}} for {{goal}}`. Save it, then choose **Use in a new chat → Use as template…**. Fill the fields, check the complete request and open it as a new unsent Ask, Draft or Draw chat. The original note keeps its placeholders.

Choose **Remind me** in the local note editor for a follow-up. Due and overdue notes appear in Today, where you can open, snooze or complete them. With Clinqy notifications and macOS permission enabled, up to 48 upcoming reminders have generic banners. The notification contains no note text. A Telegram `/note` cannot set a reminder. Marking a note done clears its reminder.

**Agent notes** are separate. Click the note icon next to a chat name to review suggested notes or edit what’s included with future requests, including schedules. Suggestions require review and **Save notes**. **Clear messages** removes the transcript and pending suggestions from that chat. It leaves saved notes, documents, drafts and task history in place.

Type `/notch` in the command bar or press ⌘J in the workspace to focus quick chat. If the notch is disabled, the workspace opens. Adding text after `/notch` creates a new unsent Ask draft. In the notch, click to type, change agent or mode, or dictate a draft. **Last reply** reveals an answer with copy and playback controls. Choose a follow-up to fill an empty draft for review. Hovering leaves draft text and the last reply hidden. Click the chevron or press Escape to collapse.

- **New agent** creates a named conversation with instructions, editable notes, a folder and a draft. Select an agent to continue its work, or type `@Scout: summarize the report` in the command bar for a uniquely named Scout. The agent uses recent conversation context and can recall older messages from its own chat. Common Mac settings, the user profile and personal facts are shared.
- Drop local files into the chat or onto the notch. Click a file to preview it beside the conversation, or in place of the chat in a narrow window. Use **Chat options → Open agent folder** to see saved documents. The agent receives the folder as its default destination. Verified output files appear with its reply.
- Chats default to background work. Select **Foreground** for on-screen guidance such as “Highlight the search field and draw an arrow to the filter button.” Reload the updated Clinqy extension for browser annotations. Labels follow visible page elements and supported native Accessibility targets. Screenshot-only marks clear when scrolling makes their positions unreliable.
- A conversation owns one active task. Send a follow-up to steer that task, answer questions on its card, or stop it. Browser jobs can run concurrently in the existing pool. The Mac controller handles one native task at a time. Ask for a recurring task in a chat and manage it from **Clinqy → Schedules**. Its results return to that agent. Remove an agent’s schedules before archiving or deleting it. Interrupted tasks require review in **Tasks & Recovery**.
- Search messages and attachment names with ⌘F. Move between matching messages with ⌘G and ⇧⌘G. **Save transcript…** in Chat options exports visible messages and attachment names without unsent drafts or agent settings. Right-click a conversation to pin, archive or mark it unread. The chat database lives in `~/Library/Application Support/Clinqy/Agents/chats.sqlite`. Chat tasks stay out of automatic Telegram mirroring and command-bar replay. Deleting a chat leaves documents, task recovery records and logs in place.

Press ⌘K in the workspace or type `/find studio` in the command bar to search across local chats, Saved, schedules and the 250 most recently updated loaded task records. Choose a result with ↑ ↓ and Return. This opens the original record for review. Use the **Shortcuts** tab to browse tools or type a feature such as `OCR`, `Slack`, `plan my day` or `dictation` to jump to it. Drafts, private edit versions and agent notes stay out of search.

In the command bar, type `@` to pick an agent or `/` to see shortcuts. Use ↑ and ↓ to navigate, Tab to complete and Return to choose. With text selected, use Explain, Rewrite or Save to open a copy for review. Finder selections of up to five files offer summary and action-item prompts. For example, `/ask explain this release note` or `/draft thank the organizers` opens an unsent message. `/schedule` opens a review sheet. The workspace also has `/chats`, `/voice`, `/connections` and `/telegram` shortcuts. An addressed message sends just the text after the colon to its named agent. If the chat already has a draft, an attachment or work in progress, the request stays in **Drafts** for review. A new agent can start with an editable Researcher, Writer, Tutor, Planner, Organizer or Visual tutor template.

While a task runs, open its details in the chat to see the verified checklist and action evidence. Supported tasks offer Pause and Take over. Use Hand back to let Clinqy observe again before continuing. **Tasks & Recovery** filters recent work by state and searches requests, results and output paths.

### Choosing how to work

On Mac, **Start session on send** opens a model session with your first message. **Continue session** reuses it when you return to that chat. Ask, Draft and Draw share a tool-free session. End the session before switching between text and automation or changing providers or models. **End session** closes the live connection and keeps the transcript. The next send can include recent chat history. Start a new chat for a blank context.

Sessions last while Clinqy is running. Deleting a chat closes its session. Automation that accesses connection data releases its session afterward. Reviewed snapshots and scheduled requests run separately so they receive only their selected context.

Choose a mode in the chat composer. **Ask** answers questions and **Draft** writes a copy you can review. Both use the configured model with conversation text and any explicit attachments. Clinqy bypasses desktop control, browser automation and scheduling for those turns. Attach up to five local UTF-8 documents, PDFs (up to 300 pages) or still images with readable text. The reader accepts up to 8 MB per file and 3 MB of extracted UTF-8 text per file. It scans all available text locally and selects up to 40,000 characters of passages across the files, prioritizing your question. On-device text recognition covers still images and up to 12 PDF pages without a text layer per request. Expand the sources under a reply to see the pages or sections included, missing text and OCR coverage. **Attach for follow-up** checks the original file for changes before adding it again. For new replies, click a citation such as `[D1 page 7]` or choose **Read excerpts**. Clinqy reopens the local file, checks the file and passage hashes and shows the selected passages. A matching location does not establish that the claim is correct. Locations outside the supplied material are marked **Not included**. Ask and Draft are unavailable with the Antigravity CLI because that transport cannot disable its own tools.

Choose **Preview** beside Ask, Draft or Draw to inspect the selected excerpts and instructions. You can exclude earlier messages and agent details independently for this request. Sending the preview uses that text snapshot. Changes to the composer, provider or model require a fresh preview. The request and reply still appear in your chat. Text-only features require tools to be disabled. Codex requires app-server and never falls back to exec for these requests. Antigravity CLI is unavailable in text-only modes.

Use **Background** or **Foreground** when you want Clinqy to act. Each conversation remembers its mode. Suggestions below a reply fill the composer for review. Right-click a message to reuse or quote it. **Edit a copy** opens a separate local editor with Copy and Save As.

Choose **Chat options → Reply preferences** or right-click an answer. Pick length, tone, structure and language, including Hinglish. The example is local. **Show instructions** previews what the model will receive. Save for this chat or make the style the starting point for new chats, including branches. Existing chats keep their settings. In **Preview**, clear the agent details option to omit the style for one turn.

Use the book button on a text reply or right-click **Open in Reader…**. Filter by section, switch sections with ⌘[ and ⌘], or adjust the text size. You can listen to one section, copy it, save it for later, or quote it in a new Ask draft. Returning to chat keeps the original message intact.

### Continuing from an earlier message

Right-click a request and choose **Edit in new chat…**, or right-click a reply and choose **Branch from here…**. Start with that message and optionally include earlier messages, up to 18 total. Check the preview, edit the draft and choose Ask, Draft or Draw. Creating the branch sends nothing. The original conversation and draft stay intact. The new chat has a separate folder. Its history excludes attachment references, source controls, task IDs, agent notes, settings and local edit versions. Text you include can itself mention personal details or filenames.

Replies support formatted headings, quotes, tables and fenced code. **Copy table** copies every row as tab-separated text and prefixes possible formulas with an apostrophe. **Wrap** fits long code lines to the window without changing what **Copy code** copies.

### Drawings and local edits

Choose **Draw** in the composer or type `/draw` in the command bar. **Try a cube** opens an interactive example entirely on your Mac. For a model-generated drawing try “Show a triangular pyramid in 3D” or “Compare the last three weeks of sales in this table.” Draw supports ordered steps, bar charts and rotatable 3D schematics made of points and links. Click a part or use the arrows to inspect it. Expand the drawing for a closer look, copy its outline, or export the current view as a PNG. Drawings reopen from the chat.

Draw uses the same text-only provider restrictions as Ask. Clinqy renders validated data locally and rejects malformed drawings. The model can still make mistakes with labels, geometry and numbers. Verify important quantities against your original sources.

Open the examples from Setup or an empty chat to explore a cube, chart, step-by-step explanation and sample draft without contacting a model. **Play walkthrough** narrates an expanded drawing and highlights each part in sequence. Opening an example in Draw or Draft prepares an editable prompt for you to send.

For a chart, set a reference bar and choose another bar to see the difference. For a 3D model, switch between preset views, drag to rotate or jump to a connected point. Expand the drawing to listen to just the selected item.

Select text in an app and open the command bar for **Quick edit**. Edit the copy by hand or choose a style and click **Suggest** to send the edited text to the displayed text provider. Copy either version, or click **Replace selection** if Clinqy could verify the field. Replacement checks the app, window, focused field, selected range and full text again. It makes a single plain-text edit without simulating Paste or Return. Check the source if the app cannot confirm the change. Direct replacement is unavailable during Dry run. Closing the panel discards the edit.

Click the pencil by a reply to edit a copy, compare it with the original or preview the formatting. **Changes** marks removals with strikethroughs and additions with underlines. Enable **Show spacing** to inspect whitespace edits. **Keep version** (⌘S) saves up to eight local edits per message. At the limit, review the prompt before replacing the oldest edit, or cancel and export the new text. Reopen the pencil to pick or delete a version. Original messages remain in conversation context and transcript exports. Kept versions stay out of both and are removed when you clear the messages. **Save as** writes a separate plain-text file, Markdown file or note in Today → Saved.

### Read from Screen

Choose **Read from Screen…** from the menu bar or type `/snip` in the command bar. An optional question can follow the shortcut. With Screen Recording access, drag over a block of text on one display. Press Escape or right-click to cancel. Clinqy reads the chosen area with on-device text recognition and keeps the image in memory only.

Check recognition errors and remove private details in the editor. Credential masking catches some common formats and can miss others. Use the speaker to read the text aloud on your Mac. **Copy** puts edited text on the clipboard and **Save for later…** (⌘S) opens the local note editor. Explain, Translate, Rewrite and Draw open unsent drafts with the edited text quoted. The selected provider only receives the text if you send that draft.

### Guide on Mac

Choose **Guide me** or type `/guide How do I export this?`. Bring the target app forward, then choose **Inspect front window**. The guide uses Accessibility to find labeled controls. Filter them and choose a row to highlight it locally without clicking, typing or sending a screenshot.

For a walkthrough, review the list before asking for a step. The selected provider receives your goal, the app name, earlier steps and all the listed control labels, including any labels hidden by the search filter. After each step, inspect the window again before asking for another. Closing Guide clears this session. Some apps and custom controls lack usable Accessibility labels.

### Voice and playback

Choose **Voice → Open Talk** or type `/talk` for spoken questions without Mac actions. Choose **Type instead** or enter `/talk your question` to review a typed question and hear the answer. Clinqy transcribes on this Mac, lets you edit the question, and sends text plus up to four recent exchanges to the selected provider. The reply plays aloud. This conversation stays separate from chat history. Switching views clears it. Use the bookmark to save a reply in **Today → Saved**.

Opt in to **Hands-free** for up to six questions at a time. Each transcript has a three-second countdown. Choose **Hold & edit** to pause automatic sending or say “stop” while listening. Recording stops on silence or after a minute. Losing window focus, locking the Mac or switching away stops listening and automatic follow-ups. A request already sent may still be processed by the provider.

While a reply plays, use the previous and next sentence controls to revisit a detail or skip ahead. The first back press on sentence one restarts the reply. Longer replies show the sentence count alongside the progress bar.

The chat microphone adds words to the current draft. Review it and press ⌘Return to send. Use a reply’s speaker button for manual playback. **Voice** in the sidebar offers a preview, macOS voices, playback speed, captions and an optional follow-up microphone. Starting the microphone interrupts playback.

Under **Playback**, choose **Match the reply language** to detect the primary language locally. Pick a preferred macOS voice per language and preview it before use. You can also choose a single fixed voice. Short or mixed-language replies may use your speech input language or system locale. The Speech input menu lists additional locales supported by the Mac. Recognition availability varies with macOS and the speech models installed.

Try **Test microphone** to preview your words without sending a command. Use **Custom words** to teach a spelling, optionally add an exact mishearing, and check it in a sample sentence. The Mac requires a supported on-device speech model. A microphone interruption can open a local review of partial words.

Hold **fn+Control** to dictate into the selected text field, or tap once to start and again to finish. Clinqy checks the app, window, field, selection and text before inserting directly through Accessibility. If the target changes, the app refuses the insertion or the result is uncertain, review the text locally. Check the destination before copying an unconfirmed insertion. Turn on **Always review before copying** to skip direct insertion.

**Speak replies** is off initially. When enabled, a successful live voice request on the main assistant can play a short answer. Scheduled requests, Telegram tasks, separate browser jobs and private service results stay silent. People nearby may hear your reply. Set `FOLLOW_UP=off` to disable follow-up listening across settings.

### Schedules on Mac

Open **Schedules → New schedule** or use **Schedule a task…** from a chat. To schedule a previous request, Control-click the message and choose **Schedule this request…**. This opens the request text for review. Choose the agent, first run, time zone, repeat pattern, missed-run policy and optional end time. Check the preview before saving. Weekly schedules repeat on the weekday of the first run.

Agent schedules use the agent’s name, preferences and saved notes on every run. **Ask** and **Draft** write text in the chat. They start with the saved request and use recent messages only if you turn on **Include recent chat messages**. **Background task** uses supported app and browser tools and stays in the background. Review any permission requests in Clinqy.

Use **Upcoming** to check the next run, edit the schedule or pause it. Resuming skips occurrences from the pause. Use **Run now** for an extra run. If an automatic run is due soon or just queued, Clinqy asks you to confirm the extra copy. Manage already queued work in **Tasks & Recovery**.

Clinqy starts scheduled work while it’s open and the assigned agent and required task slot are free. **Catch up once after wake or relaunch** combines missed occurrences into one run. **Skip when more than two hours late** runs only if an occurrence was due within the last two hours.

**Recent runs** shows statuses and results, including one-off runs. After a restart, review previously queued work in **Tasks & Recovery**. If a scheduled workflow already recorded activity, Clinqy blocks replay. Check what already happened before starting a new task.

### Connections on Mac

Open **Connections** from the sidebar or menu bar. Give each account a label such as Work or Personal, then enter its token in the secure field. Use **Replace token** for an existing account. Credentials are stored in macOS Keychain. New accounts start with **Read only**. Slack and Notion also offer **Read and write** with per-request review. Google stays read-only. Accounts saved before this control was added keep their previous capabilities.

Choose **Paused** on an account or **Pause** on a server to block new direct requests while keeping credentials. Changing access invalidates pending approvals. Requests already sent may finish. These controls apply to direct calls only. Browser and desktop automation have their own permissions. **Try a read request** opens an unsent chat. For MCP, **Inspect tools** lets you explicitly request the server’s tool list without running any of its tools.

| Service | Supported operations |
| --- | --- |
| Slack | List channels, read recent messages and post plain text |
| Notion | Search accessible pages, read blocks and append a paragraph |
| Google Workspace | Search Gmail, read plain-text mail, list Drive files and read Sheets ranges |
| Custom MCP | Discover and call tools on a Streamable HTTP server using HTTPS or HTTP on a loopback IP, with an optional bearer token |

Google uses a manually supplied OAuth access token with the appropriate read scopes. Replace it when it expires. Custom MCP currently supports HTTP transport. Clinqy can also act as an MCP server for coding agents as described below.

Start a local Mac request such as “Use my Work Slack connection to list channels.” Review the destination and arguments on your Mac before allowing a request. Results can enter the selected model's context and the saved conversation. Direct connections are unavailable in unattended schedules, externally controlled tasks, mirrored runs and Telegram requests. If a write has an uncertain outcome, check the service before trying again.

Run `bash tests/workspace.sh` and `bash tests/connections.sh` for local storage, routing and mock API checks. Use `bash tests/desktop-launch.sh` to check desktop ownership and command routing against a disposable bundle. Use `bash tests/connections.sh --loopback` to test MCP session setup, streaming and teardown against a temporary local server. `node tests/extension-annotations.mjs --live` also exercises scrolling in a disposable headless Chrome profile.

## Telegram tasks and attachments (Mac)

In a paired private chat, reply to a running task or use its ID from `/status`. `/live ID` switches that task to a compact text card with controls and pauses automatic attachments. `/watch ID` sends progress changes at most once per minute. Use `/live off ID` or `/watch off ID` to revert. These commands describe the Telegram task only. They never activate the Mac microphone or window sharing.

Enable **Telegram → Workspace drafts** for the current session to use `/agent Design: Prepare a project update` or `/schedule tomorrow at 9am | Review my calendar`. Review the agent draft or save the proposed schedule on the unlocked Mac before it can run.


Open **Telegram…** from Clinqy's menu and choose **Set up…** to connect your bot and pair your private chat. Clinqy verifies the bot before saving its token. Pairing codes expire after ten minutes or five failed attempts. You can revoke a code on the Mac. Pairing another chat stops current Telegram tasks and revokes Work access.

The Mac setup defaults to showing Telegram tasks with automatic screenshots off. Existing configurations retain their preferences. In **Tasks & files → What appears on your phone**, choose which runs to show (`TELEGRAM_RUNS=telegram` or `all`), whether to include automatic screenshots (`TELEGRAM_AUTO_SCREENSHOTS=0` or `1`), and whether to return files created by Telegram tasks (`TELEGRAM_TASK_DOCUMENTS=1` by default, `0` to disable). Automatic image attachments also require automatic screenshots. Explicit screenshot requests and approved Work files use their own controls. Automatic task media is withheld while the Mac is locked or after an interruption.

Three access modes are available.

- **Paused** stops new remote work. Messages from the pause are skipped on resume.
- **Files only** allows searches in the Work folder and one-time document approvals. Mac task commands, mirroring and screenshots are off.
- **Tasks & files** adds Mac task control, text replies and task outputs. Work limits the dedicated `/file` search. Mac tasks can use apps and return the files they create according to your sharing settings.

Changing access modes stops Telegram tasks and clears pending approvals. Uploads already started may still arrive.

Telegram tasks keep their own recovery records. Command-bar corrections, automatic memory learning and shared profile updates exclude Telegram task replies. Mac automation can still use previously saved memory and profile data. Use `/note` to save text explicitly.

If the Mac is awake but locked, foreground tasks wait for explicit review after unlock. Text-only replies and approved Work retrieval can run while the screen is locked. Screenshot requests require the Mac to be unlocked.

Choose a dedicated folder without sensitive documents as **Work** and try the local search preview. In Telegram, search by name, type or recency with `/file Project Brief.pdf`, `/file pdf` or `/file latest project brief`. Matching filenames, sizes and modification dates appear in your paired chat. Choose a match, review the version and tap **Send once** within two minutes. Tap **Cancel** to clear the preview or send `/stop` in **Files only**. Anyone with access to your paired account can request and approve Work uploads. Telegram stores the messages and copies you send.

Clinqy searches up to three levels below Work for local PDF, text, Markdown, RTF, CSV, DOCX, XLSX, PPTX, PNG and JPEG files. It skips hidden items, links, cloud placeholders, dotted subfolders, other volumes, empty files and files over 20 MB. Clinqy keeps the previewed bytes in memory and rechecks the file before uploading. Changed files need a fresh preview. The transfer history shows the SHA-256 digest and Telegram’s message ID when available. A message ID confirms Telegram accepted the upload. If a previous upload of those bytes is unconfirmed, the new preview prompts you to check the chat before sending another copy. Work retrieval requires an awake Mac, Clinqy running and the chosen folder available.

In **Tasks & files**, send a photo or file with your instruction as the caption, such as “send this image to Onik on WhatsApp” or “summarize this PDF.” You can also send files first and follow with an instruction, or reply to an earlier attachment. Reply to a forwarded attachment with your own instruction. A forwarded message by itself stays in the chat. Album files stay together.

Send `/note book the studio for Friday` as a direct text message in **Tasks & files** to save a local copy in **Today → Saved**. The bot confirms the save without starting a task or calling a model. Use the Mac to review, edit or delete saved notes. Telegram retains your chat message.

Use `/ask`, `/guide` or `/draft` with a question or file caption for a text-only response. The configured provider receives the prompt and any attached document excerpts. Reply to the result to continue in that mode with the quoted text, or use `/stop reply` to cancel. A question like “How would I send this?” also requests instructions. These modes use the Telegram request and attachments without loading Mac chat history or starting a Mac task.

**Voice notes** starts off. Enable it on the paired Mac in **Tasks & files**. A direct uncaptioned Ogg Opus note up to one minute and 2 MB uses on-device speech recognition for the selected language. The Mac needs Speech Recognition access and support for the codec and language. Reply to the transcript to correct it. Use the buttons to discard it, choose **Ask**, **Draft** or **Guide**, or start a separate background task. The transcript alone forms the new request. Use the current task's own question to answer it or approve an action. Reviews expire after two minutes, and `/stop voice` clears an active review. Clinqy downloads the audio temporarily, and Telegram retains the chat message.

Plain Mac tasks default to **Background** for isolated browser tabs and supported file tools. Choose **Normal** to use the Mac's screen and input. Say “use normal mode Clinqy,” `foreground: …` or `background: …` in the request. Each task gets a status card that updates in place and shows the final outcome. Background browser tasks share a concurrent queue with the Mac UI, and desktop work has its own slot.

Each attachment must fit Telegram's 20 MB download limit. Task attachments stay in `~/Library/Application Support/Clinqy/Telegram/` for follow-ups, and the task receives their exact paths. Failed or missing attachments stop their request while the next queued task can still run. Reply to a task's status message to steer it or add files. Use `/new <task>` to start a separate request. A browser request with its own new URL also starts separately from a task waiting for input.

Use `/status` for an overview of active runs or ask “how far along?” for the selected task's mode, stage and completed steps. `/runs` (also `/tasks`) lists recent tasks in the chat. `/task <id>` selects one. `/status`, `/result`, `/screenshot` and `/stop` also accept a task ID. Use `/pause` and `/resume` to pause and continue a live task. `/takeover` pauses it and shows its tab or window on the Mac. `/handback` lets it inspect that target again before acting. `/stop` targets the selected task. `/stop all` clears Telegram-started work, pending attachments and reviews. Mac-started tasks continue.

After a restart or lock, find a task with `/runs` or in **Tasks & Recovery** on the Mac. Review a queued request and its files, then use `/run <id>` to start it. Use `/resume <id>` for an interrupted task. Clinqy keeps the original task record and checks the existing outcome before continuing from an uncertain action. Recovery requires the original pairing and current task access. A redelivered Telegram task message keeps its original task. Use the current card to control the resumed attempt. **Run again** starts a fresh Telegram task when the original attachments are available and the earlier attempt has no unresolved action. Saved text outcomes remain available after restarting.

Reply to the exact question message or use its buttons for a choice or approval. Phone approval of a consequential action applies to that action once. The buttons expire after answering. Enter passwords and codes and review local-only connection requests on the Mac. Asking “how can I do it?” keeps the task paused. **Open on Mac** or `/open` reveals the task's pinned tab or window. Complete a CAPTCHA there yourself, then reply when done.

`/screenshot` captures the task's pinned tab or window and pauses during private input. When enabled, automatic screenshots can appear on the live card, with questions or in the completion result. Attached images reach the model as visual input. For requested page images, Clinqy finds image sources on the page and sends actual photos. If a download is blocked, it can crop a fully visible image in the task's tab. Media requests require Telegram's delivery acknowledgement before Clinqy reports success. Grouped browser work uses one parent card, with child questions routed to the correct task and detailed results available on demand.

`/result` or “what did you fill?” shows the full output, including every form field, warnings and links. Long output spans several messages. When a form needs approval, check the displayed answers and choose **Submit** or **Edit**. Changed answers or another form require a fresh review. The completion distinguishes filling from submission and includes the result once. Follow-ups such as “change the location to Pune” can use the previous task's output as context for 30 minutes.

Run `tests/telegram.sh` and `node tests/telegram-screenshot.mjs` to check conversation routing, attachment handling and screenshot targeting with mocked APIs. `tests/site/telegram-review.html` is a local-only demo form for background conversation checks; it never sends an application anywhere.

## Background work in existing windows (Mac)

In the command bar, choose a running app from **Background app** and send your request. For example, choose the open ChatGPT app and ask Clinqy to summarize the current conversation while you keep working in Ardia. You can also say “In the background: In my open ChatGPT window, summarize the current conversation.” Clinqy pins the target window and leaves your foreground app active. Keep the target window open and unminimized.

For an existing browser tab, use “my open Gmail tab” or choose the running browser from **Background app**. Tab adoption uses the connected profile and keeps its sessions. If Clinqy cannot reach the requested target, it reports the blocker. You can start a separate browser task explicitly when you want a new tab.

### Background web sessions

Background web tasks default to **Clinqy's own inactive tabs in your signed-in browser**, controlled through the Clinqy extension. They appear in a **Clinqy** tab group where supported (Arc uses separate tabs) while you continue using other tabs, windows or apps. The task stays pinned to its browser connection and can only read or act on its own tabs. Existing website sessions are shared with that browser profile; password-manager prompts, security dialogs and expired logins may still need your input. Chrome displays its debugging indicator while the task is attached.

Install or reload the extension, then choose **Dashboard → Background → Signed-in browser tabs** (the default). With multiple connected browsers, Clinqy prefers `BACKGROUND_BROWSER` (Google Chrome by default); otherwise it uses the focused connected browser, or the sole connection. Connect only the intended profile if multiple profiles are open in the same browser. A missing or disconnected extension stops browser work instead of switching to a different browser or your desktop. On completion, debugging detaches and result tabs remain available. At the next task, old inactive task tabs close; an active result tab or one playing audio is handed over to you.

While Clinqy works, its tab shows a temporary **◉ Clinqy** title, a blue page-edge halo and a small status badge. A page-local cursor follows targets and shows click ripples without moving your system pointer in background mode. Feedback lets clicks pass through, respects reduced motion and disappears when work finishes or the connection closes. Your page's latest title is restored afterward.

Normal foreground navigation also uses the extension when connected: one request opens one identified tab. Retrying an uncertain open reuses its tab instead of creating a duplicate. Streamed and final actions recognize equivalent address spellings such as `youtube.com` and `https://www.youtube.com/`.

**Separate headless Chrome** remains available in Background settings, or via `BACKGROUND_WEB_MODE=headless` in the settings file (`extension` selects signed-in tabs). This option uses its own data directory at `~/Library/Application Support/Clinqy/ChromeWorker/` and separate sign-ins. Use **Clinqy menu → Sign In to Worker Chrome…**, then **Finish Worker Chrome Sign-in** before running a headless task.

Use **Show Background Work** to open the task view. Files, PDFs, media and supported services use direct tools. For native windows, Clinqy uses the supported Accessibility or pinned-window input path. Operations such as shared clipboard shortcuts and arbitrary AppleScript require foreground access.

**Tasks & Recovery…** and Telegram **`/tasks`** read the same persisted task state: current stage, completed steps, last confirmed action and results. Requests, attachment paths and checkpoints are saved in owner-only `~/Library/Application Support/Clinqy/tasks.sqlite`. Existing `tasks.json` records are imported once; the original file is preserved. Writes update a single durable SQLite row per checkpoint; the UI holds recent tasks while older records remain searchable by ID. After a restart, active tasks become **Interrupted**, retaining any in-flight action marker. They never resume or repeat sends/submissions automatically. Check the real outcome and send fresh instructions. Restored queued requests require review: start them in the Mac panel or use **`/run <id>`** in the paired Telegram chat. Missing files and unreadable task storage prevent execution. Downloading/staged attachments and unanswered questions are not resumed; resend any message that did not receive an acceptance reply.

Actions distinguish **confirmed**, **unverified**, **failed** and **refused** outcomes. Input sent to an app is not automatically a confirmed checkpoint. Uncertain sends/submissions stay stopped until the requested outcome is checked with fresh evidence; generic visual changes and closed dialogs do not prove success. Native screenshots, accessibility elements and coordinate actions are bound to one observed window; stale or ambiguous targets require another observation.

Scheduled requests and daily workflows always start in background mode with no foreground selection, clipboard or follow-up context. Each occurrence is saved as a unique task before the schedule advances, so a handoff retry cannot create a duplicate job. Restored queued occurrences require review; interrupted submissions never replay automatically. The schedule editor defaults to skipping runs more than two hours late. Requests scheduled through the assistant default to catching up once after wake or relaunch, coalescing missed repeats. Existing schedules keep their saved policy. Storage failures and skipped runs appear in the Schedules menu. Schedules run locally while Clinqy is open and the Mac is awake; closing the chat window does not quit Clinqy.

Validation: `zsh tests/browser-navigation.sh` checks URL and streamed-action identity. `node tests/extension-background.mjs` checks extension task ownership, inactive tab creation, uncertain-open deduplication across worker restarts, focus emulation, audio-preserving cleanup and failed attachment with mocked browser APIs. `zsh tests/background-tasks.sh` checks persistence, interruption, queue review and capability routing. `zsh tests/chrome-worker.sh` uses two temporary headless Chrome profiles and local dummy pages to check form input, upload bytes and intercepted choosers, screenshots, targeting, orphan cleanup, disconnect handling and unchanged host clipboard/foreground application. It never uses your signed-in browser or submits to an external site.

`zsh tests/scheduler.sh` checks durable schedule dispatch, failed writes, restart deduplication and missed-run policy. `zsh tests/observations.sh` checks screenshot scaling and stale-window geometry without operating your desktop.

`zsh tests/native-compatibility.sh` probes native targeting against two disposable fixture windows only. It checks exact-window observations, moved-window rejection and unchanged foreground app, pointer, clipboard and existing window order. It explicitly skips when Accessibility permission or the graphical session is unavailable; it never prompts for permissions or sends input to your applications. A passing fixture probe does not enable general native background control. Legacy daily workflow schedules still run only during their configured minute; new scheduled requests expose their missed-run policy explicitly.

## macOS observation and input limits

While a browser task is running, its page displays a blue edge glow, a compact working-status badge, and a labeled Clinqy cursor that follows action targets. These are page overlays, not the system mouse: they do not intercept clicks or change focus. Reduced-motion preferences are respected. Feedback is temporarily hidden from model screenshots, restored after capture, and removed when work ends. Test runs close only their own inactive, silent tabs; a tab you select is preserved.

Verification first offers autonomous inspection before asking whether an outcome occurred. Fresh screenshots are scoped to the current run and original window or browser document; ordinary UI outcomes can be confirmed visually, while saves and consequential actions require stronger evidence. Browser text checks can use scoped OCR for current state, but cannot compare OCR against a DOM-only baseline to claim new text appeared. Restored uncertain actions require saved-artifact evidence or explicit user review. Three unsuccessful completion attempts stop with an unverified result. Antigravity must successfully view the exact current screenshot before its response is accepted (a skipped image fails the lead turn rather than automatically retrying); cancellation closes that provider session so late output cannot become a later reply.

Native screenshots use ScreenCaptureKit with an exact window identity, paired with Accessibility elements and coordinate geometry. Screen Recording permits capture; Accessibility permits supported UI actions. Grant both to the installed Clinqy app in **System Settings → Privacy & Security**, then reopen it when macOS requests it. A permission granted to a terminal or another app does not automatically grant it to Clinqy.

A native window can be covered while Clinqy captures it and uses supported pinned-window input. Individual apps differ in the Accessibility actions and background input they accept. Minimized or unavailable windows cannot supply fresh visual evidence. Native Accessibility and capture use macOS permissions. Browser tab adoption uses the Clinqy extension.

Available model adapters are Claude Code, Codex and Antigravity CLIs; Anthropic, OpenAI, Gemini and OpenRouter APIs; Ollama and an OpenAI-compatible endpoint. Image support also depends on the selected model and endpoint. Configuring an adapter does not establish that every model has passed live visual-control tests. Use `clinqy model test` to check your configured connection, then start with an observable, reversible task such as “open Calculator and calculate 12 × 7.” Use a background request such as “in Google Chrome, open example.com and report its page title” to exercise isolated browser work.

Verification first checks fresh evidence in the task's own window or browser document. A model's request for user confirmation does not skip that inspection. Explicit text, URL, value and path predicates remain intact; ambiguous claims do not become semantic guesses. Observation failures and model timeouts get at most two fresh-observation retries without replaying an action. Restored pending actions need trustworthy file or user evidence. Visual evidence can establish ordinary visible outcomes; it cannot prove a consequential send or submission merely because the screen changed.

For a provider-specific disposable Chrome check, run `clinqy run --test --provider codex "in the background: in Google Chrome, open example.com and report its page title"`. This selects the provider only for that run. The benchmark runner defaults to Chrome and scores actual fixture state independently: `python3 tests/benchmarks/run.py --provider claude --browser "Google Chrome" --out /tmp/clinqy-results.json`.

OpenAI API control replies have an explicit output budget. If the first request is rejected as too large for the account’s token limit, Clinqy can retry once with a compact control prompt while preserving the task and screenshot. It does not change your selected model or account settings.

Local Chrome validation (2026-11-03): Claude passed the final 17-case matrix; Clinqy with Codex passed the same 17 scenarios across iterative runs; Antigravity passed form/iframe/randomized-canvas probes; OpenAI API passed a field-entry task after bounded rate-limit recovery. These are disposable fixture results, not a guarantee for every website. [Per-case records](docs/computer-use-live-results.json).

See [computer-use research and validation boundaries](docs/computer-use-research.md) for the public OpenAI benchmark, macOS capability evidence, failure-log findings and remaining live validation. Deterministic tests establish specific invariants; they do not establish end-to-end success rates across all providers or applications.

## Setup on Windows

Download, paste one prompt into your coding agent, done. It needs Windows 10 (1903 or later) or Windows 11, on x64, and no admin rights.

**1. Download** **`Clinqy-windows-x64.zip`** from the [latest Windows download](https://clinqy.vercel.app/api/windows-download), unzip it and double-click **`Install Clinqy.bat`**. It installs Clinqy to `%LOCALAPPDATA%\Programs\Clinqy`, adds it to the Start menu, puts the `clinqy` command on your PATH and starts it. Open at login is off until you turn it on in settings (Dashboard → General). The app isn't code-signed yet, so if Windows SmartScreen warns you, click **More info → Run anyway**. If Microsoft Defender quarantines it, open Windows Security → Protection history, choose the Clinqy entry and allow it on your device. (You can skip this step: the prompt installs Clinqy too.)

**2. Paste this into any AI you use** (Claude Code, Codex, agy, Cursor, Gemini CLI, Windsurf, or a chat with no terminal, which walks you through it). There's nothing to fill in. It uses the AI you already have, in this order: Claude Code, then Codex, then agy, then Ollama. It connects your coding agents, has Clinqy add its own browser extension, and checks everything. Want a particular AI? Change the first line to `claude`, `codex`, `agy`, `ollama` or `anthropic` (or `openai`, `gemini`, `openrouter`).

````text
Model: auto
Connect to: all

Set up Clinqy for Windows (https://github.com/Amrit-Nigam/clinqy) on this PC for me, using the two lines above. Run the
commands yourself in PowerShell. Only stop when you need my answer or a click that only I can do. If you can't run
commands here, tell me to open PowerShell, give me one command at a time to paste, and work from what I send back.

1. Install Clinqy (this also updates an older copy). It needs Windows 10 or 11 and no admin rights:
     powershell -NoProfile -ExecutionPolicy Bypass -Command "& ([scriptblock]::Create((irm 'https://clinqy.vercel.app/api/windows-download?asset=installer'))) -Url 'https://clinqy.vercel.app/api/windows-download'"
   From then on use the full path, because PATH only updates in new terminals:
     $c = "$env:LOCALAPPDATA\Programs\Clinqy\clinqy.exe"
2. Tell me Clinqy is about to use my mouse for a moment to add its browser extension, then run setup:
     & $c setup --model <Model> --connect <Connect to>
   Model is auto, or one of claude, codex, agy, ollama, anthropic, openai, gemini, openrouter. Auto uses what this PC
   has: Claude Code, then Codex, then agy, then Ollama. Connect to is all, none, or names with commas from claude, codex,
   agy, cursor, gemini, windsurf. "this agent" means you. Setup does everything it can and ends with what's ready and a
   "Needs you" list.
3. Work through "Needs you", then run the same setup command again, until it says everything is ready:
   - No AI installed: install Claude Code with `winget install Anthropic.ClaudeCode`.
   - A CLI isn't logged in: ask me to run `claude` (or `codex login`, or `agy`) once in a new terminal, and wait for me.
   - An API key: don't ask me to paste it into this chat. Run `& $c settings` (it opens the file), tell me which line to
     paste the key into, and wait until I've saved it.
   - The extension: walk me through it by hand with the folder setup printed.
4. Check it: run `& $c doctor`, then `& $c run --background "open example.com and tell me the page title"`, and show me
   the result. Fix anything that fails (the log is %LOCALAPPDATA%\Clinqy\Logs\agent.log).
5. Finish with a short summary, and tell me: tap Ctrl+Alt to type a request, hold Ctrl+H to say it, the gear on the bar
   opens settings (AI and model, background tasks, all the keys), and any coding agent you connected needs a restart to
   see Clinqy's tools.
````

**3. Tap Ctrl+Alt** and ask something.

**Want every step, what you should see and fixes for common problems?** Read the [step-by-step Windows setup guide](windows/SETUP.md).

**No AI to paste it into?** Run this in a new terminal after installing:

```powershell
clinqy setup
```

It does the same steps and ends with a "Needs you" list. Each step also works alone: `clinqy model`, `clinqy models`, `clinqy extension install`, `clinqy connect all` and `clinqy doctor`.

### The Clinqy window

Click the gear on the command bar, or the tray icon → **Dashboard…**, for the same setup and dashboard as on the Mac:

- **AI & Model:** switch between Claude Code, Codex, agy and the rest, and choose from the models each one really offers on this device. Each device keeps its own choice. Automatic uses the first one you have.
- **Background:** the switch for background tasks, signing in to the background browser, and the live view.
- **Tasks:** what ran, what happened, and what to check after an interruption.
- **Shortcuts:** change the keys, and see every shortcut in one place.
- **Overview, Usage, General:** requests and tokens, warnings, Open at login, voice language, memory.

### Background tasks

Say “in the background” or choose an open app from **Background app** on the command bar. A small badge lets you watch, pause, steer, or stop the task.

- Existing browser tabs keep their signed-in profile. Background settings also offer a separate headless Chrome profile for tasks that need one.
- Clinqy reports unavailable selected windows and unsupported background actions. The normal foreground mode remains available when you choose to give an app the foreground.
- Questions and form reviews come on the same card, which never takes the keyboard from you.

### Using it

| | |
|---|---|
| **Tap Ctrl+Alt** | open the command bar, type what you want, press Enter |
| **Hold Ctrl+H** | talk: it listens only while you hold it, and sends when you let go (the voice model downloads the first time) |
| **Ctrl+Alt while it works** | add something or change the plan, **Pause / Resume**, or **Stop** |
| **Enter** | send your request or answer |
| **Click the tray icon while it works** | stop at once (the tray menu also has Pause) |
| **Esc** | close the bar |

The bar's footer has **Dry run**, **Background**, **Circle**, **Watch**, **Skills**, **History** and the settings gear. Only the left Alt key counts, so typing with AltGr never opens Clinqy. To use other keys, set `HOTKEY=ctrl+win` (or `ctrl+shift`, `alt+win`) or `TALK_HOTKEY=ctrl+shift+space` in the settings file. A quick tap of Ctrl+H still reaches the app in front (Replace, History…).

**Updating** means running the installer again; your settings, memory and history are kept. **Uninstalling** means double-clicking `Uninstall Clinqy.bat` in `%LOCALAPPDATA%\Programs\Clinqy`. More detail, including building from source, is in [windows/README.md](windows/README.md).

---

## Features

- **One agent loop.** A long-lived Claude session (or Antigravity session with `--agy`) reads the screen, picks actions, acts, checks the result and repeats until the task is done. Each step takes about 1–2 s.
- **Works like a person.** It opens apps from the Dock (or Spotlight), opens websites by typing into the address bar, types at a human rhythm with real key codes, and clicks for real. Your pointer is put back where it was.
- **Clicks that check themselves.**
  - **Checks every click.** After each click it looks for an effect. If nothing changed, it tries the next way: a real mouse click, then a click through the page, then focus plus a key (for checkboxes, tabs and options). It remembers which way works on each site.
  - **Aims carefully.** It waits until the target stops moving, and clicks a spot that isn't covered (a badge over a button's middle).
  - **Re-finds elements.** If the page re-rendered the element, it re-reads the page and finds the same element again, even when a count in its name changed.
  - **Dropdowns.** It searches the list the dropdown opened and scrolls lists that load as you go. Matching is loose ("USA" = "United States", "Sr." = "Senior", "Bangalore" = "Bengaluru"). If the list can't be clicked, it uses the arrow keys.
  - **Uploads.** A file goes into the page's upload field directly, through the site's own upload button (even one that makes its field on the spot), or through the Mac file picker as a last resort.
  - **Apps with few listed elements.** In WhatsApp and other apps that expose little to Accessibility, it clicks text it finds on screen with text recognition.
- **Companion cursor.** A glowing blue arrow rides beside your pointer. It flies in arcs to its targets, frames what it's about to use, ripples on click, and floats away when you're idle. On Mac, ask Clinqy to draw labeled arrows, highlights, lines or rings around several visible targets. Marks follow browser elements and native Accessibility bounds during scrolling and disappear when their targets change. Marks placed using only screenshot pixels expire sooner and clear on scroll.
- **Sees the whole Mac.**
  - Native apps through the Accessibility tree (Electron apps too).
  - Web pages through a **browser extension**: exact elements, verified typing that survives autofill, dropdowns, reading.
  - Documents through PDFKit, and scans or images through on-device OCR.
  - Scriptable apps through their **AppleScript dictionaries** in foreground mode; background mode uses supported direct tools and an isolated Chrome worker.
- **Voice.** Hold ⌃⌥ and talk. On macOS 26 the **Mac's own speech model** (SpeechAnalyzer, the one behind Dictation, Notes and Voice Memos) writes the text on-device as you speak, so it's ready a moment after you stop. Nothing to download into Clinqy. Before macOS 26, Apple dictation does it.
- **Asks when it needs you.** It asks for details, choices and passwords (hidden input), with quick-choice buttons or a voice answer.
- **Safety enforced in code:**
  - Clicks on Pay, Buy, Book, Send, Submit, Delete and similar need your OK, unless you asked for exactly that.
  - It checks with you before acting while you're on a call.
  - A one-click stop sits in the menu bar.
  - A watchdog stops a run that's stuck for 30 s.
- **Result cards.** Options, prices, plans and summaries appear in a card you can copy from.
- **History.** Every run is saved. You can **Continue** from one or **Run again**.
- **Memory.** After each task it keeps lasting facts about you (people, preferences, usual apps). It never saves passwords, card numbers or OTPs.
- **Persistent task memory (Mac).** Runs are also archived in a local SQLite search index, beyond the History window's 200 recent runs. Each new task retrieves a small amount of related experience, including outcomes, steps and linked follow-up corrections. Exact repeats of proven, non-sensitive routes are checked before model-session setup; other matches guide the agent while it checks the current screen. Explicit corrections stop the old route being replayed as proven. A correction to the latest task can attach for up to 24 hours; other automatic follow-ups attach for 20 minutes. Existing retained history is imported automatically; records already discarded by older builds cannot be reconstructed. Clearing History clears the task archive too.
- **Parallel delegation (Mac).** The lead can assign independent research, analysis, drafting and review jobs to separate model sessions while continuing its own work. Up to three workers run at once by default; dependencies wait for their inputs, and results return automatically or through `collect`. Workers read supplied files/public URLs; `browser:true` reads pages in their own headless Chrome tabs using the worker profile's sign-ins. They return evidence and drafts to the lead, which handles edits, clicks and submissions. Stopping or failing the parent cancels its workers. Worker failures/timeouts stop dependent jobs while independent jobs continue. User corrections cancel outstanding jobs; late results from cancelled jobs are ignored. Worker results and assignments are retained in task memory. Runs that generate content through workers require fresh reasoning and cannot become UI-only replays with stale text. Delegation is chosen for substantial independent work; simple tasks stay direct. Concurrent model requests can use more tokens or encounter provider rate limits.
- **Windows memory and workers.** The Windows core also keeps a SQLite task archive beyond the recent History menu, retrieves prior outcomes and follow-up corrections, streams API replies, and runs bounded asynchronous workers with dependencies and duplicate reuse. Windows workers currently accept public HTTP text and local text files; browser-authenticated sources use the Mac isolated worker. Worker-generated tasks always require fresh reasoning rather than a UI-only replay.
- **Runtime efficiency.** HTTP providers stream validated early actions, retain a bounded conversation with explicit historical excerpts, and retry rate limits within a request deadline. Mac actions use direct app/browser navigation and immediate input by default; `HUMAN_MOTION=on` restores decorative waiting. DOM candidate and frame caches invalidate when documents change; geometry and field values remain fresh. Shared source snapshots are scoped to one task. Run logs separate model time from task wall time; Mac logs also record startup, action and checkpoint phases (overlapping phases must not be added as total wall time).
- **Watch & learn.** Click *Watch & learn*, do a task yourself, and press ⌃⌥ to stop. It becomes a reusable **skill** with fill-in parameters.
- **Selected text and the clipboard.** Whatever you had highlighted is sent along with your request. With nothing highlighted, something you copied in the last 10 minutes counts as "this" ("translate this", "reply to this", "add this to my tracker"). Clipboard text is only sent when the request points at it, and password-manager copies are never kept.
- **Saved workflows first.** If a request matches a saved workflow (same words, only the typed values differ: "message mom I'm stuck in traffic" vs. the saved "message mom I'll be late"), it's replayed with no model. The model only steps in to heal a step whose target is gone. Turn it off with `WORKFLOW_FIRST=off`.
- **Calendar & Reminders.** Events and reminders go straight through EventKit, with no clicking through Calendar. "Schedule a call with Priya Thursday afternoon" checks your free time and books the first slot that fits.
- **Files.** Finds files through Spotlight: name, content, the site a download came from, who sent it ("the PDF I got from HR last week"). It also renames in bulk, moves files and sorts Downloads into subfolders. Every rename or move can be undone. Deleting only moves to the Trash.
- **Moving data between apps.** It pulls tables out of a web page, a PDF or a CSV and writes them into a CSV, a new Numbers or Excel document, the clipboard (paste into any spreadsheet), or a web form.
- **Dry run.** Toggle **Dry run** in the command bar (or start a request with "dry run:") and the companion points at everything it would click and type, without doing it. Opening apps and sites, scrolling and reading still happen so it can plan the whole path.
- **Follow-ups by voice.** After a spoken task finishes, the mic stays open for 5 s: "now email that to Rahul" builds on what just happened. Silence, "no thanks" or "bas" closes it. `FOLLOW_UP=off` turns it off.
- **Hindi and Hinglish.** Menu → **Voice Language**: Auto-detect, English, Hinglish (Hindi-English written in Latin letters, the way people text) or Hindi. Requests in any of these are understood, and replies and messages keep your style.
- **Never touches your tabs.** Websites open in new tabs. It only reuses tabs it opened itself.

## Requirements

- macOS 14+ on Apple silicon (tested on an M4), or Windows 10 (1903+) / 11 on x64 with the [Windows download](#setup-on-windows) (the rest of this list is for building the Mac app)
- Swift 5.9+ (Xcode Command Line Tools are enough)
- A model to drive it, one of:
  - [Claude Code](https://claude.com/claude-code), [Codex CLI](https://github.com/openai/codex) or [Antigravity CLI (`agy`)](https://antigravity.google/docs/cli/overview), installed and logged in (your existing login is used), or
  - an API key for Anthropic, OpenAI, Gemini or OpenRouter, or
  - a local model through Ollama or any OpenAI-compatible server.

  See [Choosing the model](#choosing-the-model).
- Chrome, Arc, Brave or Edge for the browser extension (optional but recommended)

## Build & run

```bash
./build.sh --preview  # separate ad-hoc archive under build/previews, no install or launch
./build.sh --signed-preview  # use the existing Clinqy development identity, no install or launch
./build.sh run        # builds, signs, installs in /Applications and launches
```

Choose one build command. For repeat testing on a development Mac, use `--signed-preview` to keep the same signing identity across rebuilds. It requires the existing `CursorBoy Local Signing` certificate and private key. It does not create a certificate or reset privacy permissions. The ad-hoc `--preview` option needs no signing identity and macOS may ask for permissions again after a rebuild.

Both preview options produce local, unnotarized builds. Quit the running copy before opening a preview. The preview uses the normal bundle ID, chats and settings. The startup dialog asks before opening the workspace, since configured Telegram polling and due schedules can start immediately. The preview skips login registration, automatic updates and command-line link installation. Its bundled update command only supports `--check`. Open the matching preview before using its desktop commands. The bundled command will report a different running copy instead of switching builds.

On first launch, grant the permissions Clinqy asks for (menu bar icon → **Preferences → Check Permissions…**):

| Permission | Why |
|---|---|
| Accessibility | Read buttons and fields, click and type |
| Screen Recording | Screenshots and OCR when the Accessibility tree isn't enough |
| Microphone & Speech Recognition | Voice input |
| Automation | AppleScript fallback for scriptable apps |
| Calendars & Reminders | Adding and finding events and reminders (asked the first time you schedule something) |

The first regular install build on a Mac creates a self-signed "CursorBoy Local Signing" certificate in your login keychain and signs every build with it. macOS ties Accessibility and Screen Recording to the app's signature, so this keeps them granted across rebuilds. Without it each rebuild would quietly lose them while System Settings still showed Clinqy switched on.

Voice uses the speech model macOS already keeps for Dictation. If this Mac doesn't have the one for your voice language yet, macOS fetches it once (it's shared with the rest of the system).

### Browser extension

1. Open `chrome://extensions` (or `arc://extensions`, `brave://extensions`…).
2. Turn on **Developer mode** and click **Load unpacked**.
3. In **Set Up Clinqy… → Add the browser extension**, click **Copy path, show folder**. Choose that folder in your browser. For a development checkout you can also choose the `extension/` folder in the repo.

It connects to the app on `ws://127.0.0.1:47823`, and only browser-extension origins are accepted. The app reloads the extension by itself when its version (in `manifest.json`) differs from the one the app was built with; `clinqy extension reload` forces it. Elements in embedded frames (e.g. a Greenhouse form inside a careers page) are listed and driven like the rest.

## Using it

| | |
|---|---|
| **⌃⌥** (tap Control + Option together) | Open the command bar |
| **⌃⌥** (hold) | Talk; release to send |
| **⌃⌥** while working | Tap: add context or change the plan mid-task · hold: say it |
| **⏹** (command bar or menu bar) | Stop the current task |
| **Esc** | Close the command bar |
| **Watch & learn** | Record yourself doing a task; ⌃⌥ or ⏹ to stop and learn it |
| **Skills / History** | Footer tabs in the command bar |

### URL scheme (for scripting)

Every link must carry `&token=<~/.config/clinqy/cli-token>` (`?token=` when it has no other parameters): web pages can open `clinqy://` links too, and must not be able to start tasks or answer questions. The `clinqy` command adds it for you.

```
clinqy://run?task=<text>[&test=1][&dry=1]   run a task in the frontmost app (test=1: not saved to history or memory; dry=1: dry run)
clinqy://answer?text=<text>         answer the current question
clinqy://add?text=<text>            add context to the running task
clinqy://cancel                     stop the current task
clinqy://qa?path=<file>|text=<test>&out=<report.json>[&relearn=1][&model=…]
clinqy://workflow?name=<name>[&<input>=<value>…]
clinqy://watch · clinqy://stop-watching
clinqy://reload-extension
clinqy://browser?cmd=page|read|url&id=<id>  what's in the focused browser tab → Application Support/Clinqy/cli/<id>.txt
```

## The `clinqy` command: QA and workflows for any coding agent

`./build.sh` installs `clinqy` to `~/.local/bin`. Any terminal or coding agent (Antigravity CLI, Claude Code, Codex, Cursor…) can call it. It hands the job to the running app, which has the permissions, the browser extension and the cursor.

```bash
clinqy qa tests/qa/                      # run every test in a folder
clinqy qa login.md --json                # one test, machine-readable report
clinqy qa "Go to https://example.com
Expect: Example Domain"                     # inline test
clinqy qa login.md --relearn --model opus
clinqy run "open github"                 # a task, like one asked in the app (saved; carries on by itself if it runs out of steps)
clinqy run --test "open localhost:3000"  # a throwaway run: not saved, no carrying on
clinqy run --dry "book a cab home"       # show every click and keystroke, do none
clinqy workflow "Fill form" "Your name=Priya"
clinqy workflows
```

**QA tests** are plain English, one step per line, with an optional `# Title`. Lines starting with **Expect / Check / Verify** are assertions:

```markdown
# Feedback form: name and sessions
Go to http://127.0.0.1:8765/form.html
Type Amrit Nigam as the name
Tick Keynote and Design panel
Expect: the page title shows name=Amrit Nigam
```

- **First run (learn):** the model carries out the test and compiles a **deterministic script** (actions, how to find each target, and checks). It's saved in `.clinqy/` next to the test, so you can commit it.
- **Every run after that (replay):** **no model**. Each step is found by role and label, and each check is "this text is on screen". It's fast (about 4 s for the example), free and repeatable.
- **UI changed? (heal):** if a step can't find its target, the model takes over from there only, the test still reports pass or fail, and the compiled script is updated.
- **Result:** `PASS`/`FAIL` with each check and the steps before a failure. Exit code 0 means everything passed. `--json` gives the full report (name, passed, mode `replay`/`learned`/`healed`, durationMs, steps, checks, message).
- Tests run unattended: the agent never asks questions, doesn't touch History or memory, and loads pages fresh.
- **QA cursor:** during tests the companion becomes an **amber targeting reticle with a "QA" tag**. Checks flash ✓ (green pop) or ✕ (red shake).

### The `/clinqy` skill for coding agents

[`skills/clinqy/SKILL.md`](skills/clinqy/SKILL.md) teaches a coding agent when and how to use the `clinqy` command: read the tab you have open (`clinqy page`, `clinqy page read`), click through a flow in your real browser (`clinqy run --test "…"`), and run your plain-English UI tests (`clinqy qa`). It also tells the agent to say before it takes over your screen and never to submit, send, pay or delete unless you asked for exactly that.

Install it for Claude Code:

```bash
mkdir -p ~/.claude/skills/clinqy && curl -fsSL https://raw.githubusercontent.com/Amrit-Nigam/clinqy/main/skills/clinqy/SKILL.md -o ~/.claude/skills/clinqy/SKILL.md
```

Claude Code then uses it on its own when you say things like "check my browser" or "test this in the browser", or when you type `/clinqy`. Other agents (Cursor, Codex, agy, Gemini CLI) can use Clinqy over MCP instead; see step 5 of the [setup guide](#setup-guide).

**Workflows (routines without a model).** Every successful run records exactly what it did. In **History**, hover a run and click **Save workflow**. Typed text becomes named inputs, defaulting to the original values. Saved workflows appear under **Skills → Workflows**:
- **Run:** replays it with no model.
- **Daily…:** schedules it (for example 09:00, once a day).
- **Delete.**

From the terminal: `clinqy workflow <name> "Input=value"`. A step that breaks is healed by the model, and the workflow is saved with the fix.

**How runs are going.** `Clinqy stats [days]` gives the success rate (overall and per app), the slowest runs, a per-turn breakdown of model time vs action time (from `agent.log`), and the most common failure reasons and failed steps. `Clinqy stats --last` shows the latest run turn by turn. A **Clicks** section shows how often the first click worked, which fallbacks rescued the rest, and the sites and apps where clicks struggle most. What it learns about each site is kept in `~/Library/Application Support/Clinqy/click-hints.json`.

## MCP server (Claude Code, Antigravity CLI, Codex, Cursor…)

`Clinqy mcp` runs Clinqy as a stdio [MCP](https://modelcontextprotocol.io) server with no extra dependencies. Register it in Claude Code with:

```bash
claude mcp add clinqy -- /Applications/Clinqy.app/Contents/MacOS/Clinqy mcp
```

Or in Antigravity CLI (`agy`) with:

```bash
agy mcp add clinqy -- /Applications/Clinqy.app/Contents/MacOS/Clinqy mcp
```

| Tool | Read-only | What it does |
|---|---|---|
| `clinqy_run` | no | Carries out a plain-English task (`task`, optional `dry`, `timeout` in s, default 300) and returns the steps and the final answer. It isn't saved to History or memory. |
| `clinqy_look` | yes | What's in front: the browser tab through the extension (`mode`: `page`, `read` or `url`), or the app's window and controls through Accessibility |
| `clinqy_stats` | yes | The `stats` report (`days`, `last`) |

The server hands tasks to the running app with `clinqy://` links, the same way the `clinqy` command does, and starts the app if it isn't running. It handles one task at a time. If the client cancels a call, the task is stopped in the app.

For direct control, start with `clinqy_observe` and pass its session and single-use observation tokens to `clinqy_act` or `clinqy_verify`. For a browser field, send an action such as `{"do":"type","id":"w7","label":"Project name","text":"Release draft"}` using the current ID and intended label. Clinqy checks the label against the observation before typing. Use an empty label for an unnamed browser field. Clients that send only the ID still work. Re-observe after each action and finish with `clinqy_release`.

## Choosing the model

On Mac, **Dashboard → AI & Model** shows the login status of each installed CLI. Use `claude auth login` or `codex login` in Terminal if needed, then choose **Recheck logins**. The CLIs keep their own credentials. Clinqy checks their status and launches them with their own environment. You can keep API keys configured alongside them and switch in the dashboard. See [env.example](env.example) for file settings.

| Option | Lines in `~/.config/clinqy/env` |
|---|---|
| Claude Code CLI | `PROVIDER=claude-cli` |
| Antigravity CLI (`agy`) | `PROVIDER=agy-cli` or `USE_AGY=1` (or `--agy` flag) |
| Codex CLI | `PROVIDER=codex-cli` |
| Anthropic API | `PROVIDER=anthropic` and `ANTHROPIC_API_KEY=sk-ant-…` |
| OpenAI API | `PROVIDER=openai` and `OPENAI_API_KEY=sk-…` |
| Gemini API | `PROVIDER=gemini` and `GEMINI_API_KEY=…` |
| OpenRouter | `PROVIDER=openrouter` and `OPENROUTER_API_KEY=sk-or-…` |
| Ollama | `PROVIDER=ollama` and `LOCAL_MODEL=qwen3-vl` |
| Any OpenAI-compatible server | `PROVIDER=openai-compatible`, `OPENAI_COMPATIBLE_BASE_URL=…`, `OPENAI_COMPATIBLE_API_KEY=…` and `LOCAL_MODEL=…` |

On macOS, Codex uses a persistent app-server transport by default:

```bash
PROVIDER=codex-cli
# CODEX_TRANSPORT=app-server   (default; `exec` for the per-turn compatibility transport)
```

This uses the installed Codex CLI's existing sign-in and one live, ephemeral conversation per Clinqy session. Each turn sends only its new input and screenshot. Clinqy's outer harness executes actions; the embedded Codex process has no execution environments, inherited MCP servers are explicitly disabled, and app/plugin, shell, browser and computer tools are disabled. The adapter checks effective restrictions before inference and refuses incompatible configurations. It was checked against Codex CLI 0.165.0, 0.169.0, and 0.172.0. The [official app-server protocol](https://learn.chatgpt.com/docs/app-server) changes over time: with `CODEX_TRANSPORT` unset, a CLI that fails the startup checks (before any inference) falls back to `exec` for that session; set `CODEX_TRANSPORT=app-server` to get the error instead, or `exec` to always use the per-turn transport, which starts `codex exec` again every turn and is several times slower.

An interrupted, timed-out or disconnected app-server turn is **never replayed or automatically retried through exec**. Start a new task after checking its outcome. `zsh tests/codex-session.sh` exercises a local fake process, including blocked pipes and cancellation, without calling a model. Set `CLINQY_CODEX_PREFLIGHT=/absolute/path/to/codex` when running that test to additionally check the installed CLI's configuration and thread restrictions; this preflight creates no inference turn and changes no sign-in settings.

For example, Antigravity CLI:

```bash
PROVIDER=agy-cli
```

Put each `KEY=value` on its own line, with no comment after the value. `chmod 600 ~/.config/clinqy/env` keeps your keys private.

If `PROVIDER` isn't set (and there's no `--agy` / `USE_AGY=1`), Clinqy picks what this computer has: Claude Code if you're logged in, then a signed-in Codex CLI, then `agy`, then the first API key it finds (Anthropic, OpenAI, Gemini, OpenRouter). On Windows a running Ollama comes before the API keys, and Claude Code is the last fallback.

`CLAUDE_MODEL` / `AGY_MODEL` (the agent) and `FAST_MODEL` (the helper for routine steps) work with every provider. Leave them as `sonnet` / `haiku` / `opus` to get each provider's matching tier, or set any model id the provider accepts. On macOS, optional `CODEX_MODEL` selects an explicit Codex CLI model ID; leave it unset to use Codex's configured default:

| Provider | `haiku` (fast) | `sonnet` (agent, default) | `opus` |
|---|---|---|---|
| agy-cli | gemini-3.8-flash (low effort) | claude-sonnet-4-6 | claude-opus-4-6-thinking |
| anthropic | claude-haiku-5-5 | claude-sonnet-5-5 | claude-opus-5-5 |
| openai | gpt-5.6-luna | gpt-5.6-terra | gpt-5.6-sol |
| gemini | gemini-3.5-flash-lite | gemini-3.6-flash | gemini-3.6-flash |
| openrouter | anthropic/claude-haiku-5.5 | anthropic/claude-sonnet-5.5 | anthropic/claude-opus-5.5 |
| codex-cli | the CLI's default | the CLI's default | the CLI's default |
| ollama, openai-compatible | `LOCAL_MODEL` | `LOCAL_MODEL` | `LOCAL_MODEL` |

Notes:
- **Use a vision model.** Clinqy sometimes sends a screenshot.
- **Speed.** Interactive Mac workspace chats reuse their model session across requests. Claude and Antigravity use streaming CLI processes. Codex app-server uses one thread per session. HTTP APIs and one-shot CLI transports send conversation context with each request, so earlier turns can still count toward usage.
- **Effort.** `CLAUDE_EFFORT` and `AGY_EFFORT` also set the reasoning effort for models. On `agy` it applies to the Gemini models (`gemini-3.8-flash`, or a fixed `gemini-3.8-flash-low` / `-medium` / `-high` id); the Claude ids there don't take it.
- **Antigravity and screenshots.** `agy`'s stream-json input is text only, so a screenshot goes to the model as a file it opens with its `view_file` tool: a screenshot turn costs one extra model round trip (about 4 s on Gemini Flash). The element list is text and costs nothing extra, which is why Clinqy only takes a screenshot when the list isn't enough. `agy models` shows which ids your account can use; `AGY_MODEL=gemini-3.8-flash` is the fastest, `sonnet` (the default) the better reasoner.
- **Rate limits.** The system prompt is about 10k tokens. A free-tier OpenAI account (10k tokens/min) can't fit it on the larger models.
- **Which one is in use.** Menu bar → **Preferences → Check Permissions…** shows the current provider.

## Configuration

Optional `KEY=value` lines in `~/.config/clinqy/env` (start from [`env.example`](env.example)):

| Key | Default | |
|---|---|---|
| `PROVIDER` | automatic on Mac | Which model service to use (use `agy-cli` or `--agy` / `USE_AGY=1` for Antigravity, see [Choosing the model](#choosing-the-model)) |
| `ANTHROPIC_API_KEY` · `OPENAI_API_KEY` · `GEMINI_API_KEY` · `OPENROUTER_API_KEY` · `OPENAI_COMPATIBLE_API_KEY` | | API keys for the HTTP providers |
| `OPENAI_BASE_URL` | OpenAI API | OpenAI HTTP endpoint |
| `OLLAMA_BASE_URL` · `OPENAI_COMPATIBLE_BASE_URL` | provider-specific | Separate endpoints on Mac. An older local `OPENAI_BASE_URL` setting is recognized for the selected local provider. |
| `OPENAI_REALTIME_MODEL` | `gpt-realtime-2.1` | Optional model for explicitly enabled OpenAI Realtime sessions on Mac |
| `LOCAL_MODEL` | `qwen3-vl` | Model for `ollama` / `openai-compatible` |
| `CLAUDE_PATH` · `AGY_PATH` · `CODEX_PATH` | auto-detected | Path to each CLI |
| `CLAUDE_MODEL` / `AGY_MODEL` | `sonnet` | Model for the agent (any provider) |
| `CODEX_MODEL` (macOS) | Codex default | Optional explicit model ID for Codex CLI |
| `CODEX_FAST_MODEL` (macOS) | `gpt-6-luna` | The Codex model `FAST_MODEL=haiku` maps to (the CLI default is its largest model). The helper is off when it equals `CODEX_MODEL` |
| `CLAUDE_EFFORT` / `AGY_EFFORT` | `low` | `low` is noticeably faster per step. On `agy` it applies only to a Gemini `AGY_MODEL` (where it overrides a `-low`/`-medium`/`-high` suffix); its Claude ids (`sonnet`, `opus`) take no effort, and the helper has `FAST_EFFORT` |
| `VOICE_LANGUAGE` | `auto` | `auto` (the Mac's language), `en`, `hinglish`, `hi`, or a locale like `en-GB` (the menu setting wins) |
| `VOICE_MODEL` | `speech` | Mac: which of Apple's models hears languages both cover, `speech` (SpeechTranscriber) or `dictation` (DictationTranscriber, the system Dictation's). Hindi always uses `dictation` |
| `WHISPER_MODEL` | `small-q5_1` | Windows only: the whisper.cpp model |
| `FAST_MODEL` | `haiku` | Faster model for routine steps; `off` to use only the main model |
| `FAST_EFFORT` (macOS) | `low` | The helper's reasoning effort (or the one in a `FAST_MODEL` id like `gemini-3.8-flash-medium`); not taken from `CLAUDE_EFFORT` / `AGY_EFFORT` |
| `FAST_TIMEOUT` (macOS) | `20` | Seconds a helper turn may take before the main model answers it instead |
| `MODEL_TIMEOUT` (macOS) | `180` | Seconds to wait for a model reply before retrying once on a fresh session (at least 60); raise it for slow models such as `opus` on `agy` |
| `DELEGATION` | on | `off`: disable independent task workers |
| `DELEGATE_MODEL` | Mac: `FAST_MODEL` or lead; Windows: sonnet tier | Model for independent workers; follows the lead's provider |
| `DELEGATE_CONCURRENCY` | 3 | Simultaneous independent workers, clamped to 1–6; at most 24 jobs per task |
| `DELEGATE_TIMEOUT` | 90 | Seconds per running worker, clamped to 10–300; queued jobs wait for a slot/dependencies |
| `DELEGATE_EFFORT` | low | Mac worker reasoning effort; the lead checks and combines results |
| `HUMAN_MOTION` | off | Mac: await decorative cursor motion and human-paced launcher/address typing |
| `WORKFLOW_FIRST` | on | `off`: always ask the model, even when a saved workflow matches |
| `UPDATE_CHECK` | on | Mac: `off` stops the daily check for a new version on GitHub |
| `FOLLOW_UP` | on | `off`: don't keep the mic open after a spoken task |
| `FAST_AUTO` | on | `off`: the fast model only takes over when the main model plans routine steps |
| `REPLAY_RECORD` | off | `on`: record each run as an offline replay fixture |

### Your data (all local)

| File | What |
|---|---|
| `~/.config/clinqy/memory.md` | Facts Clinqy remembers about you (edit freely, or menu → **Edit Memory…**) |
| `~/Library/Application Support/Clinqy/models/bge-small-en-v1.5/` | The on-device retrieval model memory search uses (~130 MB, downloaded once from Hugging Face; nothing about you is sent). `CLINQY_EMBEDDINGS=system` in `~/.config/clinqy/env` keeps the built-in system vectors instead |
| `~/.config/clinqy/memory.format` | The memory format version. A newer build upgrades older (or hand-edited) memory once on first launch, app or `clinqy` command: list styles and headings cleaned up, exact duplicates merged, the old file kept as `memory.backup-<date>.md` |
| `~/.config/clinqy/memory.history.jsonl` | Every memory update and removal (old wording, new wording, why), so recall can say what a fact used to be |
| `~/Library/Application Support/Clinqy/history.json` | Recent run history (200 entries in the UI) |
| `~/Library/Application Support/Clinqy/task-memory.sqlite` | Persistent task archive and full-text index on Mac; includes linked follow-ups, steps, outcomes and full retained History records. SQLite's `-wal` and `-shm` companion files are managed automatically |
| `~/Library/Application Support/Clinqy/replays.json.sqlite` | Durable learned procedures; the 150-route in-memory window is only a cache |
| `~/Library/Application Support/Clinqy/tasks.sqlite` | Durable per-task recovery checkpoints; imports legacy `tasks.json` once |
| `~/Library/Application Support/Clinqy/skills.json` | Learned skills |
| `~/Library/Application Support/Clinqy/workflows.json` | Saved workflows (and schedules) |
| `~/Library/Application Support/Clinqy/applications.json` | Job applications Clinqy filled or sent |
| `~/Library/Application Support/Clinqy/file-moves/` | Renames/moves it made, for `files undo` |
| `~/Library/Logs/Clinqy/agent.log` | Step-by-step log (secrets masked) |

## Tests

```bash
swift build --build-system native
zsh tests/background-tasks.sh          # task checkpoints and background routing
zsh tests/scheduler.sh                 # durable handoff, restart dedupe and missed-run policy
zsh tests/observations.sh              # immutable capture coordinates and geometry guards
zsh tests/codex-session.sh             # persistent protocol/isolation tests, no model calls
.build/debug/Clinqy --selftest     # safety rules, reply parsing, stats parsing, replay fixtures, scripting dictionaries
.build/debug/Clinqy replay tests/replay   # recorded runs re-checked offline
zsh tests/task-memory.sh              # archive, follow-ups, redaction, retention
zsh tests/route-memory.sh             # fast reuse, durable procedures, correction invalidation
zsh tests/delegation.sh               # bounded workers, dependencies, dedup, cancellation
zsh tests/delegation-worker.sh        # source loading and independent session lifecycle
zsh tests/efficiency.sh               # 10k checkpoints, network SSE, source sharing, process cancellation
zsh tests/extraction.sh               # bounded extraction and lossless CSV append
zsh tests/benchmarks.sh               # synthetic 100–10k tasks and 2k/20k archive benchmark
zsh tests/background-tasks.sh
zsh tests/telegram.sh
zsh tests/chrome-worker.sh            # isolated real Chrome profiles, local dummy pages
cargo test --manifest-path windows/Cargo.toml -p clinqy-core --lib
cargo clippy --manifest-path windows/Cargo.toml -p clinqy-core --all-targets -- -D warnings
(cd website && npm ci && npm run build && npm audit)
tests/run.sh [filter]                 # live app/model end-to-end tests; requires installed Clinqy
```

Website tooling requires Node.js 22.12 or newer.

On the development Mac (optimized synthetic fixtures), 10,000-task checkpoint pairs improved from a 79.3 ms median to 0.17 ms, and a 20,000-task broad memory query from 7,255 ms to 54 ms. Reopening the migrated 10,000-task store took 3.4 ms; the one-time JSON migration took 135 ms. Six simulated 100 ms worker jobs took 625 ms serially and 208 ms with three workers. These measure local overhead and scheduler concurrency, not live-model or website speed. Reproduce with `tests/benchmarks.sh` and `tests/delegation.sh`.

**Replay fixtures** (`tests/replay/*.json`) are recorded runs: the page snapshots the extension sent, plus the model's reply for each turn. Replaying them needs no browser, model or screen. Each turn is checked against pure code:
- how the reply is parsed into actions
- which clicks need your OK
- which elements kept or changed their w-id since the previous snapshot (drift)
- what was added, removed or changed
- which field has focus

`expect` holds the known-good answers. `Clinqy replay <file> --bless` writes the current answers into it. To record live runs, set `REPLAY_RECORD=on` in `~/.config/clinqy/env`. Fixtures go to `~/Library/Logs/Clinqy/replays/`. They hold whatever the page showed, so strip personal data before committing one.

`Clinqy watch <app> <text> [--gone] [--timeout s]` waits until text appears in an app, or with `--gone` until it disappears. It listens for Accessibility notifications and falls back to polling. It's handy for checking what `Watch.until` sees.

`tests/run.sh` needs the app running and the extension in Chrome. It opens its own Chrome window and refuses to act unless its test page is in front. It covers:
- checkboxes that only accept real clicks, radio buttons, text fields and dropdowns
- a Pay button, both declined and confirmed
- reading a PDF
- Watch & learn followed by running the learned skill
- clicks that need more than a centre click (`clicks.html`): a dropdown that loads its options as it scrolls, an upload button that makes its file field on the spot, a button half-covered by a badge, and a button the page keeps re-rendering

Test runs aren't saved to History or memory.

Other debug commands: `--run <bundle-id|-> "<task>"` (run from the terminal with a timed log), `--transcribe <audio>`, `--snapshots`, `--reload-extension`, `--click-label/--type/--key` (act like the user).

## How it's built

```
Sources/Clinqy/
  Agent.swift        the loop: observe → LLM → act → report; actions, asking, history, memory
  AgentPrompt.swift  the system prompt (action vocabulary and rules)
  Brain.swift        persistent `claude` (or `agy` with `--agy`) stream-json session, started on demand
  Providers.swift    other model services: Anthropic/OpenAI/Gemini/OpenRouter/Ollama APIs, Claude, Codex & Antigravity (agy) CLI
  AXEngine.swift     Accessibility: element trees, focus, typing, key combos
  Hand.swift         human-paced actions: Dock/Spotlight, address bar, clicks, typing
  Buddy.swift        the companion cursor (CoreAnimation overlay per screen)
  UI.swift           command bar, status island, result card, history, skills
  BrowserBridge.swift + extension/   page context and actions via the browser extension
  Reader.swift       documents (PDFKit/AppKit) and OCR (Vision)
  Scripting.swift    AppleScript dictionaries for scriptable apps
  Safety.swift       risky-click confirmation, call detection
  Voice.swift, SpeechModel.swift, Transcription.swift   push-to-talk with the Mac's own speech model (SpeechAnalyzer)
  Recorder.swift, Skills.swift       watch & learn
  History.swift      run history and result cards
  Workflow.swift     deterministic workflows (steps + targets), store; replay/heal/QA live in Agent.swift
  Router.swift       before the model: saved-workflow matching, follow-up dismissals
  FastLane.swift     routine steps on a faster model, handed back to the main one on anything risky
  Events.swift       calendar events and reminders (EventKit)
  Files.swift        Spotlight file search, rename/move/organize with undo, trash
  Tables.swift       extract tables and write rows (CSV, Numbers/Excel, clipboard)
  Clipboard.swift    what the user copied recently ("this" when nothing is selected)
  Pdf.swift, Media.swift             PDF and video/audio jobs in the background
  NameHints.swift, MemoryTidy.swift  name-aware voice correction; memory clean-up
  MemoryGraph.swift  links facts that share a person, place, app or detail; retrieval spreads along the links
  TextEncoder.swift  bge-small retrieval model run with Accelerate (memory and saved-run similarity)
  Applications.swift                 job-application tracker
  MCPServer.swift    `Clinqy mcp`: stdio MCP server relaying to the running app
  Watch.swift        wait for text to appear/vanish via AXObserver notifications (polling fallback)
  Stats.swift        `Clinqy stats`: runs.jsonl + per-turn timings and click outcomes from agent.log
  Clicks.swift       click log lines and per-site memory of which way of clicking works
  Replay.swift       offline replay of recorded page snapshots + replies (tests/replay)
bin/clinqy        the command-line entry point (qa · run · workflow · workflows)
tests/qa/            example plain-English QA tests (compiled scripts in tests/qa/.clinqy/)
```

## Privacy

Everything except the model calls stays on your Mac. That covers screen reading, voice (the Mac's own speech model, on-device), memory, history, skills and logs. Requests and screen summaries go only to the model provider you chose: your Claude, Antigravity (`agy`), or Codex CLI login, the API you gave a key for, or a local model, in which case nothing leaves your Mac.

### Direct controls for coding agents

Connect with `clinqy connect claude --skill` or `clinqy connect codex --skill`, then restart the agent.
The [Clinqy skill](skills/clinqy/SKILL.md) explains `/clinqy`, task delegation, and the direct observe/act/wait/verify/release tools.
Existing personal skills are preserved; `--replace-skill` explicitly updates one.
Run local workflow benchmarks with `python3 tests/benchmarks/run.py` (`--help` for options).

### Computer-use implementation and validation

The current improvement branch adds durable action journaling, per-outcome task checklists, stronger browser ownership and cancellation, editor-scoped input, targeted scrolling/condition waits, and viewport-attached cursor feedback. Native background input is enabled by default and can be turned off with `BACKGROUND_NATIVE=0`; supported operations remain tied to a running app and exact window, with foreground handoff for unsupported controls.

The initial implementation pass deliberately deferred testing. The subsequent [build and test validation](implementation-notes/validation.md) records signed builds, automated regression checks, real Chrome checks, live workflow results and remaining acceptance limits. The [66-item coverage ledger](implementation-notes/backlog.md) distinguishes source coverage from demonstrated behavior. The [evaluation guide](tests/benchmarks/README.md) contains Chrome workflows, provider comparisons, passive interference measurements and result comparison commands. These results do not establish computer-use parity or superiority.
