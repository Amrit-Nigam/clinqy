# Clinqy for Mac • design system

The visual direction comes from Clinqy’s existing [Mac dashboard](../../Sources/Clinqy/Dashboard.swift) and [setup artwork](../../Sources/Clinqy/OnboardingArt.swift). It is shared by the [interactive prototype](index.html), [companion specification](companion.md) and [product specification](README.md). The Mac interface is the product. The small dark switcher along the bottom belongs only to the prototype.

## Composition

A conversation starts in a menu bar popover, moves into a working preview and can continue in a workspace. Two luminous dot eyes on an obsidian capsule carry all the expression. Omit the body, eyebrows, mouth and accessories. The silhouette must remain legible in the menu bar. Use the larger version sparingly. The desktop illustration is an original nighttime lake and mountain scene for the Japan demo, replaceable by the user's own desktop in the app.

```
  desktop menu bar                         [creature]  system status
                                                ▴
  ┌────────────────────────────────┐      ┌─────────────────────┐
  │ Owned window preview           │      │ Clinqy    work  set │
  │                                │      │                     │
  │ Document, code or instructions │      │ Goal and evidence   │
  │                                │      │                     │
  │                                │      │ Controls or input   │
  └────────────────────────────────┘      └─────────────────────┘

  ┌─────────────────────────────────────────────────────────────┐
  │ Full workspace                                              │
  │ navigation │ selected conversation and active work          │
  │            │ output, scope and evidence                      │
  │            │ composer                                       │
  └─────────────────────────────────────────────────────────────┘
```

Avoid a grid of feature tiles on first open. The first pass considered a status dashboard. Two actual starter requests teach the user more and leave room for a custom request. Give the document most of the space when work starts. On narrow screens, use a single panel with a button to inspect the result. On the Mac, let AppKit anchor the panel to the actual status item on any display.

## Dashboard palette and typography

The [Dashboard preview](index.html#dashboard) uses the dark appearance from the native app. A single pixel heading, compact monospaced labels, blue line symbols and thin separators carry through the companion, workspace, guided setup and task details. Menu bar eyes retain their own mint light.

| Role | Dark preview | Use |
| --- | --- | --- |
| Background | #08090D | Window content |
| Raised | #10121A | Controls and composer |
| Divider | #1F2330 | Outlines and section separators |
| Text | #E9ECF3 | Titles, commands and body text |
| Secondary | #9CA5B7 | Helper text and small labels |
| Blue | #4A8CFF | Active symbols, focus, progress and pointers |
| Green | #8DFFB0 | Verified results |

Geist Pixel Square sets 26–30 pt display headings and the lowercase wordmark. Geist Mono sets 11.5–13 pt metadata, navigation, bracketed actions and commands. Use the system face for longer reading, form controls and conversation text. The offline HTML embeds the two WOFF2 files from [the website](../../website/public/fonts/) and their [license](../../website/public/fonts/GEIST-LICENSE.txt). Match the Mac’s system accessibility settings in the native version.

The Dashboard sections are Overview, Usage, AI & Model, Background and Shortcuts. The preview derives activity counts from the two sample tasks. Real usage and billing remain outside the demo.

## Components and motion

- The 4 pt grid uses 8 pt control gaps, 12–16 pt rows and 20–24 pt panel insets. A 400 pt popover can shrink to screen margins. Use a 13 pt outer corner, 8 pt inset surfaces and 3 pt bracketed actions. On small screens, the navigation rail folds into a compact grid.
- Menu face opens the command center. Eyes blink at rest, narrow during work and curve for success. Pair the expression with a plain-language state and VoiceOver label. See [companion.md](companion.md) for all states.
- Use a 150–220 ms ease-out from the status item. The illustrated laptop, floating document, pointer and scan line explain setup in SVG. Voice playback animates a waveform. Task activity animates only the current segment. Filled segments require verified steps. Reduced motion removes position changes, idle blinks and pulses. Reduce Transparency replaces material with solid surfaces. Respect Increase Contrast, keyboard focus and system appearance.
- A task row contains an app symbol, user goal, most recent observable event and state. Display counts for known steps only. Pause, stop, inspect and take over are separate actions. Keep the last confirmed result readable on failure. Warn about side effects before retrying.
- Review sheets name the exact subject, recipient or file, provider and proposed change. Put dismiss beside a verb describing the actual effect. Dismissal never accepts the action. Source changes use a unified diff, line wrapping or horizontal scrolling and visible +/- markers.
- The command field retains its draft while changing surfaces. Enter submits, Shift+Enter inserts a newline, Escape dismisses, Tab visits every action. Native focus returns to the invoking control. Announce state transitions once, without narrating every transient frame.
- Telegram gets short updates on one editable card. Leave the keyboard free for natural language. Use the same task titles and controls as the workspace. Private previews use redacted summaries unless shared explicitly.

The prototype demonstrates the dark Mac appearance and reduced motion. System accessibility integration, light appearance and physical menu positioning require native review.

## Two-eye motion study

[Open the expression controls](index.html#eyes) and use **Play all**. The main face, the 29 × 19 menu-bar sample and the 70 × 45 floating sample share one pose. The reference images informed two finishes. Soft uses mint light fading from #E2FFFA to #28E1D9 on a dark glass display. The rounded dots flatten at their top edges as Clinqy squints. Dot matrix uses a fixed luminous grid clipped to the moving eye shapes. The smallest sizes stay solid to avoid noise. Persimmon belongs to activity feedback only.

| Expression | Timing and shape |
| --- | --- |
| Curious | Two 13.5 × 20 dots on a 100 × 64 field. Gaze follows the pointer with a critically damped response, retaining velocity when direction changes. A short blink, double blink and uneven glances break the rhythm. |
| Listening | Widen and tilt toward the speaker, then give two progressively smaller nods. Keep the actual microphone state in its own label. |
| Thinking | Look up, test a second idea, blink and brighten. |
| Focused | Narrow the eyes and read in short jumps, returning quickly at the end of each line. |
| Unsure | Lift one eye and stretch the other. Hold the tilt before a smaller second lift. Keep the decision visible. |
| Concerned | Flinch, look down, then slowly check back in. |
| Surprised | Recoil, stretch and double blink before a second, softer look. |
| Delighted | Dip, arc upward and compress on landing before a smaller rebound. Return to idle after a verified result. |
| Giggling | Three diminishing hops with a sideways tilt. Each eye lands separately. |
| Wink | Squeeze the chosen side, lift the opposite eye and spring open with a small overshoot. |
| Paused | Two level strokes with a brief, single-eye peek. Keep the pause label visible. |
| Sleepy | Let the lids droop, try to reopen them once, then ease into two resting curves. |
| Peekaboo | Dip low, open one eye and bounce up toward the other side. |
| Content | Lean toward a sustained touch and sway gently with both eyes smiling. |
| Grumpy | Squint, shake the head briefly, look away and relax. |
| Waking up | Lift one lid, then the other. Close both briefly, stretch and blink twice. |

Compute each transition from the displayed pose. Let gaze arrive first and the second lid follow by about 16–18 ms. Settle quick reactions in 135 ms, ordinary changes in 215 ms and heavier reactions in 340 ms, then let the individual expression play. Keep both menu and floating views on the same clock. Render solid strokes at menu-bar size, including when the large face uses the dot matrix.

**Gaze and head movement.** The studio and floating display pivot below the eyes. The eye movement leads a damped spring that controls the display tilt, pitch, turn, scale and position. Preserve velocity through interrupted movements and keep the menu bar itself stable. The springs stop when motion is reduced.

**Direct interaction.** Tap either side of the large preview for a wink. A steady 480 ms press brings a contented sway. Three taps spaced less than 580 ms apart produce a playful scowl. Cross between the outer regions three times, with each crossing under 460 ms, to trigger a giggle. Returning to Curious after a reaction must never override a new selection. Movement of the floating companion briefly tilts the eyes in the drag direction. These playful interactions belong to the preview, separate from the primary status-item action and real task indicators.

**At rest.** In the interactive studio, wait about six seconds in Curious mode for peekaboo or 18 seconds for a nap. Returning to the display wakes Clinqy. These idle behaviors stay out of explicit task and approval states. The opt-in sound switch enables locally synthesized chirps during interactions and the tour. Passive idle changes stay quiet. Leaving the studio turns sound off. No microphone or audio assets are required.

**Accessibility.** The tour gives each expression 1.45–3.27 seconds. Still poses and Reduce Motion show representative static expressions without pointer tracking or an automatic tour. Keep status, counts, errors and approvals available as text. The voice preview is simulated and uses no microphone.
