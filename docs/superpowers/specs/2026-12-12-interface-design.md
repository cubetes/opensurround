# OpenSurround — interface design

Date: 2026-12-12. Status: binding spec for plan Task 17. Written by the design agent.

Reads with: `2026-12-12-multi-speaker-sync-design.md` (product) and
`../plans/2026-12-12-multi-speaker-sync.md` (Tasks 9–17). Where this document names a model
property that Tasks 13–16 create, it fixes the name the views bind to.

How to read the wireframes: monospace sketches at stated scale. Boxes are views, `[Button]` is a
button, `( ● )` is a switch, `[x]` a checkbox, `━━●━━` a slider, `⌄` a pop-up menu. Exact sizes are
in the tables under each sketch; the tables win over the sketch.

All user-facing copy in this document is final. Use the typographic apostrophe `’` and the ellipsis
character `…` exactly as written. Copy in `code` style is a VoiceOver string, also final.

---

## 0. Verified facts this design rests on

Checked on the owner's Mac (macOS 27, Darwin 27.2) with a throwaway script, not assumed:

| Fact | Consequence |
|---|---|
| `NSColor.secondaryLabelColor` is black at 50 % (light) → **3.95 : 1** on white, about 3.8 : 1 on the window grey. | `.secondary` fails 4.5 : 1 for small text. Never use it for text. Use `Style.helper` (§4.1). |
| `systemGreen` 2.22 : 1, `systemOrange` 2.31 : 1, `systemYellow` 1.51 : 1, `systemRed` 3.57 : 1, `controlAccentColor` 4.02 : 1 on white (light). Dark: all ≥ 4.1 : 1. | Colour never carries text. Coloured icons are always paired with words. Green is not used at all. |
| `.environment(\.dynamicTypeSize, …)` does **not** change text size on macOS (rendered height 16 pt at `.large`, `.xxxLarge` and `.accessibility5`). | Text scaling is the app's own setting, `settings.textScale` (§4.2). |
| Every SF Symbol named in this document exists on this Mac. (`bluetooth` does not; it is not used.) | Builder can use the names as written. |
| An `LSUIElement` app shows no menu bar, even when its window is in front. | No `.commands`. Every shortcut sits on a real button with `.keyboardShortcut` (§5.4). |

---

## 1. Design principles

Five rules. Each has a check a reviewer can tick from the snapshots.

1. **The room is the hero.** Setting up OpenSurround means placing speakers in a room, so the room
   plan is the biggest thing on screen and the place you start from.
   *Check:* in `room-*` snapshots the plan area is at least 55 % of the window's area; no slider
   or text field sits inside the plan.
2. **Sound state at a glance, and honest.** You can always tell whether Surround is on, what plays
   where, and whether timing is measured or guessed.
   *Check:* the menu bar icon differs between off, on and problem; every speaker shows either
   "Lined up" or "Mac’s guess"; the words "In sync" appear only in a passing sync-check result.
3. **Details on demand, one home each.** A speaker's settings live in one inspector, not in rows
   of sliders. Quick controls (on/off, scene, volume) live in the menu bar; set-up and tuning live
   in the Room window. Nothing appears in more than these two places.
   *Check:* no snapshot shows more than three sliders at once outside the inspector; per-speaker
   controls appear only in the inspector.
4. **Plain words, point first.** Every title says what happened in six words or fewer; the body
   says what to do. No audio jargon.
   *Check:* none of these words appear in any snapshot: latency, underrun, calibrate, calibration,
   EQ, equaliser, upmix, LFE, tap, aggregate, buffer, matrix, sample rate, Hz, kHz, driver,
   channel bed, mono. ("dB" appears only in tooltips and VoiceOver, with a helper line.)
5. **Calm by default.** Nothing moves unless sound or the user moves it. One accent colour. Colour
   only for problems. At most one problem banner is visible in a window.
   *Check:* no snapshot shows more than one banner; no colour other than the system accent and
   the warning/error icons; good states are shown in neutral colours.

---

## 2. Information architecture

### 2.1 Three places

| Place | Job | Time spent | Contents |
|---|---|---|---|
| **Menu bar popover** | The 10-second interactions | seconds | On/off, scene, master volume, what plays where (live), where sound comes from, how late sound is (with Copy), the current problem, now-playing file controls, open Room, play a file, text size, quit. |
| **Room window** (`Window("Room", id: "room")`) | Set up and tune | minutes | Speaker list, room plan, inspector (room or one speaker), lining up and sync check, scene, sound options, first-run set-up. |
| **Player window** (`Window("Player", id: "player")`) | Watch or listen to a file | an evening | Picture (or album view), play/pause/stop, position, channel badge. |

### 2.2 Decisions

- **The current separate list and plan become one screen.** `SpeakerListView` is deleted. The Room
  window is a native three-column Mac layout: speaker list on the left, room plan in the middle,
  inspector on the right (`NavigationSplitView` + `.inspector`). Chose this over a plan with a
  bottom tray because every part is a stock control with free keyboard and VoiceOver behaviour.
- **Progressive disclosure through selection.** The inspector shows whatever is selected. Nothing
  selected (or the listener selected) → the **Room inspector** (room size, sound options, lining
  up). A speaker selected → the **Speaker inspector** (volume, timing, placement, bass, tone,
  dropouts). Selecting in the list and on the plan is the same selection.
- **Lining up (calibration) is a sheet** over the Room window, because it is a short task with a
  start and an end and the room must stay quiet meanwhile.
- **First run lives inside the Room window.** While `settings.onboarded == false` the window shows
  the set-up flow instead of the room. The scene stays `Window("Room", id: "room")`.
- **The Room window stays launch-suppressed except on the very first launch.** Use
  `.defaultLaunchBehavior(model.settings.onboarded ? .suppressed : .presented)`. Chose this
  because a menu bar app that shows nothing on first launch fails the two-minute goal; every
  launch after set-up stays suppressed, which is what the macOS 15 decision protected.
  Builder check: launch with no saved settings → the window opens; launch again after Finish →
  it does not. If the conditional is not honoured, fall back to `.suppressed` and show the
  popover's "Set Up OpenSurround" card (§3.2.5) — and report it.
- **No settings window.** The only app-wide preference, text size, sits in the popover's More menu.

### 2.3 Map

```
Menu bar icon ──click──▶ Popover
                          ├─ Open Room…  (⌘R) ─────────▶ Room window
                          │                                ├─ first run: Set-up flow (6 steps)
                          │                                ├─ Speaker list │ Room plan │ Inspector
                          │                                └─ Line Up Speakers… (⌘L) ─▶ sheet
                          ├─ Play File…  (⌘O) ─▶ open panel ─▶ Player window
                          └─ More ⋯ ─▶ Text Size ▸, Set Up Again…, Quit OpenSurround (⌘Q)
```

---

## 3. Screens and states

### 3.1 Menu bar icon

| State | When | SF Symbol | VoiceOver label |
|---|---|---|---|
| Off | `settings.running == false` | `hifispeaker.2` | `OpenSurround, off` |
| On | running, no error or warning in the menu-bar set (below) | `hifispeaker.2.fill` | `OpenSurround, on, playing on 4 speakers` |
| Problem | running is on and `model.problems` contains `.noSpeaker`, `.startFailed`, `.captureSilent`, `.lost` or `.stuttering` | `speaker.badge.exclamationmark.fill` | `OpenSurround, needs attention: HK Onyx Studio is stuttering` |

- Template rendering (monochrome); the system tints it. No animation, no colour.
- `MenuBarExtra { MenuPopover(model:) } label: { Image(systemName: model.menuBarSymbol) }`,
  `.menuBarExtraStyle(.window)`.
- Lining up and file playback use the On icon.

### 3.2 Popover

Width **340 pt**. Height fits content (no scroll unless taller than 640 pt; then the speaker list
scrolls). Outer padding 16 pt. Sections separated by `Divider()` with 12 pt above and below.
Scale of the sketch: 1 character ≈ 8 pt.

```
┌──────────────────────────────────────────┐
│ Surround                         ( ●  )  │ A  title3 semibold · switch
│ Playing on 4 speakers · Lined up         │    helper
├──────────────────────────────────────────┤
│ ⚠  HK Onyx Studio is stuttering          │ B  banner (only if a problem)
│    It had 6 dropouts in the last         │
│    minute. Move it closer to the Mac,    │
│    or play only through wired speakers.  │
│    [Wired Speakers Only]                 │
├──────────────────────────────────────────┤
│ [ Film | Music | Game | Night ]          │ C  segmented
│ 🎬 Clearer voices and full surround.     │    helper
│ 🔈 ━━━━━━━━━━━━━━━━━━━━━━●━━━━━━ 🔊      │ D  master volume
├──────────────────────────────────────────┤
│ PLAYING ON                               │ E
│ ▭  Dell U2724DE           ▮▮▮▮▯▯   ✓     │
│ ⌨  MacBook Air Speakers   ▮▮▮▯▯▯   ✓     │
│ ◉  HK Onyx Studio         ▮▯▯▯▯▯   ⚠     │
│ ◉  Creative Stage         ▮▮▮▮▮▯   ✓     │
├──────────────────────────────────────────┤
│ Sound from                 Everything ›  │ F  disclosure row
│ Sound is 309 ms late             [Copy]  │ G
│ Type 309 into your video player’s audio  │    helper
│ delay setting to keep lips in sync.      │
├──────────────────────────────────────────┤
│ [Play File…]   [Open Room…]          ⋯   │ H
└──────────────────────────────────────────┘
```

| Part | Spec |
|---|---|
| A title | "Surround", `Style.title3` semibold. Switch: `Toggle("Surround", isOn: $model.settings.running).toggleStyle(.switch).labelsHidden()`, trailing. Row height 28 pt. |
| A status line | `Style.helper` colour, `Style.callout`, 1 line, tail truncation. Copy per §3.2.1. 4 pt below title. |
| B banner | `ProblemBanner(problem, compact: true)`; the first problem in `model.problems` that is in the popover set (§3.9). Absent when none. |
| C scene | `Picker("Scene", selection: sceneBinding)` `.pickerStyle(.segmented)`, full width, labels "Film", "Music", "Game", "Night". When `settings.scene == .custom` no segment is selected. Helper line below (8 pt gap) with the scene's symbol at 12 pt and text per §3.2.2. |
| D volume | `speaker.fill` 12 pt, `Slider(value: $model.settings.master, in: 0...1)`, `speaker.wave.3.fill` 12 pt. 12 pt above. Disabled (not hidden) while off. |
| E list | Header "Playing on" in `Style.sectionHeader`. One 28 pt row per enabled speaker, in sidebar order: device glyph 16 pt (§4.6) in `Style.helper`, name (`Style.body`, 1 line, tail truncation, `.help(fullName)`), `LevelMeter(.bar)` 44 × 6 pt, status glyph 14 pt (§3.2.3). Rows are buttons: click opens the Room window with that speaker selected. Off state: header reads "Speakers" and meters are hidden. |
| F source | Row button: "Sound from" left, value right ("Everything", "Spotify", or "Spotify and 2 more") with `chevron.right` that rotates to `chevron.down` when open. Opening reveals the source chooser inline (§3.7). |
| G delay | Only while running. "Sound is \(n) ms late" (`Style.body`, number `.monospacedDigit()`), `[Copy]` (`.buttonStyle(.borderless)`). Copy puts the bare number ("309") on the pasteboard; the button reads "Copied" with `checkmark` for 1.5 s. Helper (2 lines max) below. |
| H footer | `[Play File…]` and `[Open Room…]` as `.bordered` buttons, small control size; trailing `Menu` with `ellipsis.circle` (no label text; VoiceOver label `More`). Menu items: "Text Size" ▸ "Standard" / "Large" / "Largest" (checkmark on current); "Set Up Again…"; divider; "Quit OpenSurround" ⌘Q. |

#### 3.2.1 Status line copy

| Condition (first that matches) | Copy |
|---|---|
| Off | "Off — your Mac plays sound as usual." |
| Lining up | "Lining up speakers…" |
| A file is playing | "Playing “\(fileName)”" |
| Running, no speaker playing | "On, but no speaker is playing" |
| Running, every playing speaker has `measuredLatencyMs` and none is moved | "Playing on \(n) speaker(s) · Lined up" |
| Running, otherwise | "Playing on \(n) speaker(s) · Timing is the Mac’s guess" |

"speaker(s)" means "speaker" for 1 and "speakers" otherwise.

#### 3.2.2 Scene helper copy and symbols

| Scene | Symbol | Helper |
|---|---|---|
| Film | `film` | "Clearer voices and full surround." |
| Music | `music.note` | "Wide, natural sound with gentle surround." |
| Game | `gamecontroller.fill` | "Wired speakers only, so sound is less late." |
| Night | `moon.fill` | "Evens out loud moments and softens bass." |
| Custom | `slider.horizontal.3` | "Your own settings. Pick a scene to reset them." |

#### 3.2.3 Speaker status glyphs (popover and sidebar)

Glyph is never alone: the sidebar shows the words; the popover row's `.help` and VoiceOver carry
them.

| Status (first that matches) | Glyph | Rendering | Words |
|---|---|---|---|
| Disconnected | `speaker.slash.fill` | `Style.helper` | "Not connected" |
| Paused by Game scene | `pause.fill` | `Style.helper` | "Paused for Game" |
| Stuttering | `exclamationmark.triangle.fill` | multicolor | "Stuttering" |
| Not heard last time | `exclamationmark.triangle.fill` | multicolor | "Couldn’t hear it" |
| Moved since lining up | `arrow.up.and.down.and.arrow.left.and.right` | `Style.helper` | "Moved since lining up" |
| Measured | `checkmark` | `Style.helper` | "Lined up" |
| Not measured | `circle.dashed` | `Style.helper` | "Mac’s guess" |

#### 3.2.4 Popover states (each is a snapshot)

- **Off:** A shows the switch off and "Off — your Mac plays sound as usual."; C is enabled (choosing
  a scene while off is allowed); D disabled; E header "Speakers", rows without meters; G hidden.
- **On, healthy:** as sketched without B.
- **On, problem:** B shown.
- **File playing:** F is replaced by a now-playing row:
  ```
  │ ▶  The Long Night.mp4    [5.1]  [⏸] [■] │
  │ Other sounds play through your Mac’s     │
  │ normal speakers until the file stops.    │
  ```
  Glyph `play.fill` 12 pt; name 1 line, middle truncation; badge §3.6; buttons
  `pause.fill`/`play.fill` and `stop.fill`, borderless, 24 × 24 pt hit area.
- **Game scene:** Bluetooth rows show `pause.fill` "Paused for Game"; meters hidden for them.
- **No speaker ticked:** B = "No speakers chosen" with `[Open Room…]`; E header "Speakers", empty
  text "No speakers chosen yet." in `Style.helper`.

#### 3.2.5 First-run card (fallback only)

Only if the conditional launch behaviour in §2.2 does not work: while `!settings.onboarded`, A–G
are replaced by:
```
│ (hifispeaker.2.fill 32 pt)               │
│ Set up your speakers                     │
│ It takes about two minutes.              │
│                     [Set Up OpenSurround]    │
```
`[Set Up OpenSurround]` is `.borderedProminent`, opens the Room window.

### 3.3 Room window

Default size **1120 × 720 pt**; minimum **900 × 600 pt** (at Largest text: 990 × 640).
Title "Room"; subtitle (`.navigationSubtitle`) = the status line copy of §3.2.1.
Scale of the sketch: 1 character ≈ 10 pt.

```
┌──────────────────────────────────────────────────────────────────────────────────────────────────────────────┐
│ ● ● ●  ⧉   Room                (●) Surround   [ Film | Music | Game | Night ]   [Line Up Speakers…] [▶ File…] ⧉ │ toolbar 52
│            Playing on 4 speakers · Lined up                                                                    │
├─────────────────────┬────────────────────────────────────────────────────────────┬────────────────────────────┤
│ IN THE ROOM         │ ┌────────────────────────────────────────────────────────┐ │ ROOM                       │
│ [x] ▭ Dell U2724DE  │ │ ⚠ HK Onyx Studio is stuttering   [Wired Speakers Only] │ │ Width  [ 4.5 ]⇅ m          │
│     Lined up · 32 ms│ │   It had 6 dropouts in the last minute. …              │ │ Depth  [ 4.0 ]⇅ m          │
│ [x] ⌨ MacBook Air … │ └────────────────────────────────────────────────────────┘ │                            │
│     Lined up · 18 ms│                         ˄  Front                           │ SOUND                      │
│ [x] ◉ HK Onyx Studio│   ┌─────────────────────────────────────────────────────┐  │ Surround                   │
│     Stuttering      │   │ ·         ·        (▭)         ·          ·         │  │ [Stereo|Ambience| 3D ]     │
│ [x] ◉ Creative Stage│   │          ·    Dell U2724DE  (⌨)       ·             │  │ Places voices in front …   │
│     Lined up ·196 ms│   │ ·         ·   Centre     MacBook Air…   ·           │  │ 3D strength   ━━━━●━━ 70%  │
│                     │   │                  ╭───────╮  Front right             │  │ Clearer voices ━━●━━━ 50%  │
│ NOT IN USE          │   │ ·         ·     ╱    ▲    ╲         ·          ·    │  │ Night mode   ●━━━━━━  0%   │
│ [ ] ▭ LG TV         │   │                (    You    )                        │  │ [ ] Wired speakers only    │
│ [ ] ⎍ USB Audio     │   │ ·         ·     ╲         ╱         ·          ·    │  │ [x] Match speaker tone     │
│                     │   │                  ╰───────╯                          │  │                            │
│                     │   │  (◉)                                       (◉)      │  │ LINING UP                  │
│                     │   │ Creative Stage                        HK Onyx Studio│  │ Microphone [iPhone     ⌄]  │
│                     │   │ Surround left                         Surround right│  │ 📱 For the best result, …  │
│                     │   └─────────────────────────────────────────────────────┘  │ Lined up today at 14:02    │
│                     │  ├──┤ 1 m                                                  │ [Line Up Speakers…]        │
│                     │                                                            │ [Check Sync]               │
└─────────────────────┴────────────────────────────────────────────────────────────┴────────────────────────────┘
   sidebar 220             plan (flexible, ≥ 420)                                      inspector 300
```

#### 3.3.1 Toolbar

| Item | Placement | Spec |
|---|---|---|
| Sidebar toggle | automatic | System. |
| On/off | `.navigation` | `Toggle("Surround", isOn: $model.settings.running).toggleStyle(.switch)` with its label visible. |
| Scene | `.principal` | Same segmented picker as the popover. No helper line here; `.help` on each segment carries the §3.2.2 helper. |
| Line Up Speakers… | `.primaryAction` | Label "Line Up Speakers…", icon `waveform.badge.mic`, ⌘L. Disabled while off or with no speaker playing; `.help("Turn Surround on first.")` then. |
| File… | `.primaryAction` | Label "Play File…", icon `play.rectangle`, ⌘O. Toolbar shows the icon with text "File". |
| Inspector toggle | `.primaryAction`, last | Icon `sidebar.right`, ⌥⌘I. |

#### 3.3.2 Sidebar (speaker list)

`List(selection: $selection)`, `.listStyle(.sidebar)`, width 220 (min 200, max 280).

- Section "In the room": enabled speakers, present or not, sorted by name. Section "Not in use": present output devices that
  are not enabled, sorted by name. A section with no rows is hidden.
- Row (two lines, 44 pt): `Toggle` checkbox (no label; VoiceOver label below), device glyph 16 pt
  in `Style.helper`, name in `Style.body` (1 line, tail truncation, `.help(fullName)`); second line
  in `Style.callout`/`Style.helper`: status words from §3.2.3, then for measured or guessed
  speakers " · \(ms) ms" (rounded delay in use).
- A disconnected speaker uses its saved `name` (new field) and glyph `speaker.slash.fill`; its
  checkbox stays ticked; its row is at 60 % opacity.
- When 8 speakers are ticked, the other checkboxes are disabled with
  `.help("OpenSurround can play on up to 8 speakers. Untick one to add another.")`.
- Context menu on a row: "Show Details" (selects it, opens inspector), "Stop Using" (unticks).

#### 3.3.3 Room plan (the hero)

Fills the detail column below the banner. Inner margin around the room: 56 pt (was 40; leaves
room for marker labels at the edges). The view's existing coordinate maths stays; only the
margin constant changes.

Layers, back to front:

| Layer | Spec |
|---|---|
| Room floor | `RoundedRectangle(cornerRadius: 4)` filled `Color(nsColor: .controlBackgroundColor)`, stroked 1 pt `Style.outline` (Increase Contrast: 2 pt). |
| Grid | 1 m lines, 0.5 pt, `Color(nsColor: .quaternaryLabelColor)`. Decorative. Hidden at Increase Contrast. |
| Front label | Above the room's top edge, centred, 8 pt gap: `chevron.up` 10 pt + "Front" in `Style.callout`/`Style.helper`. |
| Scale bar | Below the room, left-aligned, 8 pt gap: a 1 m bracket 1 pt `Style.outline` + "1 m" `Style.callout`/`Style.helper`. |
| Sound field | Around the listener, a ring of radius 1.0 m (minimum 44 pt): **front stage** arc from −30° to +30°, 4 pt, accent at 45 % opacity; **surround field** arcs from ±90° to ±150°, 4 pt, accent at 25 %. When surround is off (Stereo mode, or `noSurroundBehind`) the surround arcs are 1.5 pt dashed (4 on, 4 off) in `Style.outline` at 60 %. Round caps. Decorative; its meaning is in text (inspector "Surround" helper, plan VoiceOver summary). |
| Width bars | For each speaker with width > 0: a capsule 4 pt thick, length = width × scale, centred on the speaker, perpendicular to the line from listener to speaker (the real driver line), `Style.outline`; a 6 pt dot at each end (left and right sides). Drawn under the puck. |
| Listener | `location.north.circle.fill` 30 pt, `.primary`; label "You" below in `Style.caption` semibold. Faces the top (it never rotates). |
| Speaker puck | §3.3.4. |
| Drag readout | While dragging, a capsule 8 pt above the dragged marker: `.regularMaterial`, 6 × 10 pt padding, `Style.callout` text "1.5 m right · 1.2 m behind you" (§3.3.6 rules). Hidden when the drag ends. |

**Empty state** (no speaker enabled): the room, grid and listener still draw; centred in the
room: `hifispeaker.2` 32 pt `Style.helper`, 8 pt, "No speakers in the room yet" (`Style.headline`),
4 pt, "Tick a speaker in the list to place it here." (`Style.callout`/`Style.helper`).

#### 3.3.4 Speaker marker (puck)

```
          ⚠            ← problem badge 14 pt, top-right, offset (+15, −15)
       ╭─────╮
      ╱ ╭───╮ ╲        ← meter ring: diameter 48, 3 pt; track = quaternary, fill = accent,
     │  │ ▭ │  │         trim 0…level clockwise from 12 o'clock
      ╲ ╰───╯ ╱        ← puck: circle 40 pt
       ╰─────╯
    Dell U2724DE       ← name: Style.caption medium, max 120 pt, 1 line, middle truncation
     Front left        ← role: Style.caption, Style.helper, 1 line
```

| State | Puck fill | Puck stroke | Glyph |
|---|---|---|---|
| Normal | `controlBackgroundColor` | 1 pt `Style.outline` | 18 pt, `.primary` |
| Hover | same | 1.5 pt `.primary` | same; pointer `.grabIdle` |
| Dragging | same | 1.5 pt `.primary` | same; pointer `.grabActive`; shadow radius 6 |
| Selected | accent | none | white |
| Keyboard focus | as its selection state, plus a 2 pt accent ring at diameter 56 | | |
| Disconnected | none | 1.5 pt dashed `Style.outline` | `speaker.slash.fill`, `Style.helper`; role line reads "Not connected" |
| Paused (Game) | as Normal at 40 % opacity | | role line reads "Paused for Game" |

- Shadow on every puck: black 15 %, radius 2, y 1 (dark mode: black 40 %).
- Meter ring hidden while off, disconnected or paused. No animation on the ring (§4.8).
- Problem badge (multicolor `exclamationmark.triangle.fill`) for: stuttering, couldn't hear.
- Role line: the speaker's main role from `model.roles` (§6.3): "Front left", "Front right",
  "Centre", "Surround left", "Surround right"; with Stereo mode: "Left" / "Right" / "Left and
  right". Hidden while off.
- Hit target = the 48 pt ring plus the label block (minimum 48 × 72 pt).
- `.help(fullName)` on the puck.

#### 3.3.5 Banner area

Top of the detail column, 12 pt inset from its edges, above the plan: the first problem in
`model.problems` that is in the window set (§3.9), as `ProblemBanner(compact: false)`. If more
problems exist, the banner's trailing edge also shows a borderless button "\(n) more…" that opens
a popover (width 360) listing the others as banners. Info-level banners have a close button
(`xmark`, borderless, VoiceOver `Dismiss`); dismissed infos stay hidden until the app restarts or
the problem goes and comes back.

#### 3.3.6 Inspector — Room (nothing or the listener selected)

Width 300 (min 280, max 360). `Form` with `.formStyle(.grouped)`. Sections:

**Room**
- "Width" — `TextField` 56 pt wide, format `.number.precision(.fractionLength(0...1))`, with a
  `Stepper` (step 0.5, 1…20), suffix "m". Binds `settings.roomWidth` through the existing
  `roomBinding` (clamps and pulls markers in).
- "Depth" — same, `settings.roomDepth`.
- Helper: "The plan is the room seen from above. You are the arrow, facing the front."

**Sound**
- "Surround" — segmented `Picker` "Stereo" (0), "Ambience" (1), "3D" (2) → `settings.upmixMode`.
  Helper under it, per mode:
  - Stereo: "Plays left and right only. No surround."
  - Ambience: "Adds the room’s echo behind you. Voices stay in front."
  - 3D: "Puts voices in front and atmosphere around you. Adds 21 ms of delay."
  - Plus, when `noSurroundBehind` and mode ≠ Stereo: "No speaker is behind you, so surround is
    off." on its own line.
- Strength slider: label "3D strength" (mode 2) or "Surround level" (mode 1); hidden in Stereo.
  `settings.surroundLevel`, value text "70 %" right-aligned, `.monospacedDigit()`, width 44.
- "Clearer voices" slider → `settings.dialogue`, value "50 %". Helper: "Turns everything except
  voices down a little."
- "Night mode" slider → `settings.night`, value "0 %" or "Off" at 0. Helper: "Evens out loud and
  quiet moments and cuts deep bass."
- `Toggle("Wired speakers only")` → `settings.wiredOnly`. Helper: "Pauses Bluetooth speakers so
  sound is less late. Good for games."
- `Toggle("Match speaker tone")` → `settings.matchTone`. Helper: "Makes your speakers sound alike.
  OpenSurround measures each one when you line them up."
- If the Task 12 real-5.1 switch exists: `Toggle("Real 5.1 from apps")`, helper "Uses true
  surround when an app sends it. Needs the Mac’s output set up first." Otherwise nothing.

**Lining up**
- "Microphone" — `Picker` over `model.inputs`, bound as today (`micUID`, default built-in).
- Tip row: `iphone` 14 pt + "For the best result, put your iPhone where you sit and choose it
  here. It appears when it’s near the Mac and unlocked."
- Last result (one line): "Lined up today at 14:02 · 4 of 4 speakers" / "Lined up on 10 Dec ·
  3 of 4 speakers" / "Not lined up yet". Date from the newest `calibratedAt`; counts over the
  speakers in the room.
- `[Line Up Speakers…]` (`.borderedProminent`, full width) opens the sheet.
- `[Check Sync]` (`.bordered`, full width), enabled only when every playing speaker is measured.
  Result line below it after a check (§3.5.4 copy, `checkmark` or warning glyph + words).

#### 3.3.7 Inspector — Speaker (a speaker selected)

```
┌ ▭  Dell U2724DE                 ( ● ) ┐  header: glyph 24 pt · title3 semibold, 2 lines max
│    DisplayPort                        │  connection in Style.helper; switch = "Use this speaker"
│ ⚠ Couldn’t hear it last time. …       │  inline status (only when there is one)
├ VOLUME ───────────────────────────────┤
│ ━━━━━━━━━━━━━━━━━━━━━━●━━━━━   80 %   │
├ TIMING ───────────────────────────────┤
│ Delay                32 ms  Lined up  │
│ How late this speaker plays. Surround │
│ holds the others back to match.       │
│ ms = thousandths of a second.         │
│ Fine-tune   [−] ━━━━●━━━━ [+]  +5 ms  │
│ If it sounds early or late, move      │
│ this. Right plays it later.  [Reset]  │
├ PLACEMENT ────────────────────────────┤
│ Plays          Front left, centre     │
│ Where          1.3 m ahead, 0.4 m left│
│ Width          ━━●━━━━━━━━   0.5 m    │
│ The space between its left and right  │
│ sides. Use 0 for one small box.       │
│ [x] Plays deep bass                   │
│ Turn on for a sound bar or a speaker  │
│ with a subwoofer.                     │
├ TONE ─────────────────────────────────┤
│ ▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔ 0     │
│  ▌  ▌     ▌        ▌  ▌  ▌            │  10 bars hanging down
│  ▌        ▌           ▌               │
│ Low                         High      │
│ How much OpenSurround turns each pitch    │
│ down so this speaker sounds like the  │
│ others. Longer bar = turned down more.│
├ DROPOUTS ─────────────────────────────┤
│ 0 since OpenSurround started              │
│ A dropout is a short gap in the sound.│
└───────────────────────────────────────┘
```

| Row | Binding | Spec |
|---|---|---|
| Header switch | `speakers[uid].enabled` | VoiceOver label `Use Dell U2724DE`. Turning off keeps the inspector on this speaker (it moves to "Not in use"). |
| Connection | `AudioDevice.transport` (new) | "Built-in", "DisplayPort", "HDMI", "Bluetooth", "USB", "Thunderbolt", else "Other". Disconnected: "Not connected". |
| Inline status | `model.problems` for this uid | Banner-styled single block (no button for info), copy from §3.9. |
| Volume | `speakers[uid].volume` 0…1 | Value "80 %". |
| Delay | `measuredLatencyMs ?? reportedLatencyMs` | Right side: number + badge: "Lined up" (`checkmark`) when measured, "Mac’s guess" (`circle.dashed`) when not, both in `Style.helper`; "Moved since lining up" when stale. |
| Fine-tune | `speakers[uid].nudgeMs` −100…300 step 1 | Slider with `[−]`/`[+]` buttons (step 1 ms; hold repeats); value "+5 ms" / "0 ms" / "−12 ms" right, width 56, `.monospacedDigit()`. `[Reset]` (borderless) sets 0, shown only when ≠ 0. |
| Plays | `model.roles[uid]` | Up to three role names joined ", " with the first capitalised ("Front left, centre"). Off: "—". |
| Where | positions | §3.3.8 text, relative to the listener. |
| Width | `speakers[uid].width` 0…3 step 0.1 | Value "0.5 m". |
| Plays deep bass | `speakers[uid].hasBass` | Checkbox. |
| Tone | `speakers[uid].eqDb` | `ToneBars` (§4.7). When `eqDb == nil`: text "Not measured yet. Line up your speakers to match their tone." When `matchTone` is off: bars at 40 % opacity + "Tone matching is off." |
| Dropouts | `model.underruns[uid]` | "\(n) since OpenSurround started"; when stuttering: "\(n) since OpenSurround started · \(m) in the last minute". Off: "—". |

The whole inspector is disabled (40 % opacity, not hidden) for a disconnected speaker, except the
header switch.

#### 3.3.8 "Where" and drag-readout text

From the listener: dx = speaker.x − listener.x, dy = speaker.y − listener.y, rounded to 0.1 m.
- Ahead/behind part: dy > 0.05 → "\(dy) m ahead"; dy < −0.05 → "\(|dy|) m behind you"; else
  omitted.
- Left/right part: dx > 0.05 → "\(dx) m right"; dx < −0.05 → "\(|dx|) m left"; else omitted.
- Both omitted → "Right where you sit". Only one → "\(part)"; with "straight" added when the other
  is omitted: "1.3 m straight ahead", "2.0 m straight behind you".
- Joined with ", " in the inspector and " · " in the drag readout. Distance is not shown
  separately.

### 3.4 First run (set-up flow)

Shown inside the Room window while `settings.onboarded == false`. The window is resized to
**760 × 620 pt** and not resizable below that. No sidebar, no inspector, no toolbar items except
the title "Set Up OpenSurround".

Layout of every step (scale 1 char ≈ 10 pt):
```
┌────────────────────────────────────────────────────────────────────────────┐
│                         ●  ●  ○  ○  ○  ○   Step 2 of 6                      │ 24 pt from top
│                                                                            │
│   (symbol 40 pt)                                                           │
│   Title                                                     title, bold    │
│   Body text, at most three lines, 520 pt wide.              body           │
│                                                                            │
│   ┌──────────────────────────── step content ───────────────────────────┐  │
│   │                                                                     │  │
│   └─────────────────────────────────────────────────────────────────────┘  │
│                                                                            │
│   [Back]                                        [Secondary]   [Primary]    │ 24 pt from bottom
└────────────────────────────────────────────────────────────────────────────┘
```
Content column 600 pt wide, centred, left-aligned text. Step dots: 8 pt circles, 8 pt apart,
accent for done and current, `Style.outline` for future; "Step n of 6" `Style.callout`/
`Style.helper`. Primary is `.borderedProminent` with `.keyboardShortcut(.defaultAction)`; Back is
`.bordered` with `.keyboardShortcut(.cancelAction)` only on steps 2–6.

Target timing from first launch: hear sound at about 80 s (welcome 10 s, permission 10 s, tick
15 s, place 30 s, listen 15 s); finish lining up by about 2 min.

**Step 1 — Welcome and sound capture**
- Symbol `hifispeaker.2.fill`. Title "Play your Mac on all your speakers".
- Body: "OpenSurround sends your Mac’s sound to several speakers at once, lines them up in time, and
  spreads the sound around you."
- Content: a card with `waveform` 20 pt and "First, OpenSurround needs permission to hear what your Mac
  plays. macOS will ask you. The sound never leaves this Mac."
- Primary "Allow Sound Capture" → `model.askForCapture()` (new, §6.2), then go to step 2 when it
  returns (macOS gives no answer OpenSurround can read; step 4 finds out). Secondary (borderless)
  "Skip Set-Up" → sets `onboarded = true` and shows the room.
- Helper under the card: "If you click Don’t Allow, you can change it later in System Settings."

**Step 2 — Speakers**
- Symbol `hifispeaker.fill`. Title "Which speakers should play?"
- Body: "Switch on the speakers you want to use. Bluetooth speakers must be connected to the Mac
  first."
- Content: a bordered `List` (max 6 rows visible, then scroll), one 36 pt row per output device:
  checkbox, glyph, name (1 line, tail truncation, `.help`), connection word in `Style.helper` on the
  right. Live: devices appear and vanish as they connect. The Mac's current default output is
  ticked when this step first appears.
- Under the list: `info.circle` + "Not listed? Connect it in Control Centre › Bluetooth and it
  appears here."
- Primary "Continue", disabled until at least one is ticked; its `.help`: "Tick at least one
  speaker."

**Step 3 — Place them**
- Symbol `square.grid.3x3`. Title "Where are they?"
- Body: "Drag each speaker to where it stands. You are the arrow, facing the front of the room —
  usually your screen."
- Content: `RoomPlanView` at 600 × 330 pt (same component, no sidebar), and below it the Width and
  Depth fields in one row: "Room size  [4.5] m wide  ×  [4.0] m deep".
- Primary "Continue". Secondary none.

**Step 4 — Listen**
- On appear: `settings.running = true`.
- Symbol `speaker.wave.3.fill`. Title "Play something".
- Body: "Play a song or a video on your Mac now. You should hear it from every speaker."
- Content: one 32 pt row per ticked speaker: glyph, name, `LevelMeter(.bar)` 160 × 8 pt, and a
  word: "Playing" when its level has been above −50 dB in the last 2 s, else "Silent".
- Status line under the rows:
  - before any sound: `ProgressView().controlSize(.small)` + "Waiting for sound…"
  - `model.hasHeardSound` true: `checkmark` + "Sound is coming through."
  - sound heard but one speaker silent for 5 s: warning glyph + "No sound from \(name) yet. Check
    it’s switched on and turned up."
  - `model.showsCaptureHint` (5 s of silence while running): the **capture-blocked card** replaces
    the status line:
    ```
    ⛔ OpenSurround can’t hear your Mac
       If something is playing and the meters stay still, allow OpenSurround in
       System Settings › Privacy & Security › Screen & System Audio Recording.
       Then click Try Again. If it still stays silent, quit and reopen OpenSurround.
       [Open System Settings]  [Try Again]
    ```
    Error glyph `exclamationmark.octagon.fill` multicolor. "Try Again" sets running off then on.
- Primary "Continue" (always enabled — honest: the user may hear sound the meters can't prove).

**Step 5 — Line up**
- Symbol `waveform.badge.mic`. Title "Line up your speakers".
- Body: "OpenSurround plays a short sound from each speaker and listens with a microphone. Then every
  speaker plays at exactly the same moment."
- Content: the `LineUpPanel` (§3.5) in its prepare / running / results states, without its own
  title and buttons; Primary is "Start" (prepare), "Stop" (running) or "Continue" (results).
- Secondary (borderless): "Skip for Now", with helper on hover and under the panel in prepare
  state: "Without lining up, timing is the Mac’s guess and you may hear an echo."
- Microphone refused: the panel shows the mic-blocked state (§3.5.5); Secondary stays "Skip for
  Now".

**Step 6 — Done**
- Symbol `checkmark.circle` (accent, hierarchical). Title "You’re all set".
- Body built from state: "\(n) speakers · Lined up · Sound is \(ms) ms late." (or "… · Timing is
  the Mac’s guess …").
- Content: two tip rows: `hifispeaker.2` + "Open OpenSurround any time from the menu bar." and
  `film` + "Pick Film, Music, Game or Night for one-click settings."
- Primary "Finish" → `settings.onboarded = true`; the window becomes the Room (animated per §4.8),
  resized to 1120 × 720.

"Set Up Again…" (popover More menu) sets `onboarded = false` and opens the window at step 1.
Settings are kept; step 2 shows current ticks.

### 3.5 Line-up sheet (`LineUpPanel`)

Sheet over the Room window, width **520 pt**, height fits content (max 560, list scrolls).
Padding 24 pt. Title `Style.title2` bold, body `Style.body`, 16 pt between blocks. Footer buttons
right-aligned, 8 pt apart.

#### 3.5.1 Prepare
```
┌──────────────────────────────────────────────────────┐
│ Line Up Speakers                                     │
│ OpenSurround plays a short sound from each speaker, one  │
│ at a time, and listens with a microphone. Then it    │
│ sets each speaker’s delay, loudness and tone.        │
│                                                      │
│ Microphone   [ iPhone Microphone               ⌄ ]  │
│ 📱 For the best result, put your iPhone where you    │
│    sit and choose it here.                           │
│ 🤫 Keep the room quiet. It takes about 13 seconds.   │
│    Music pauses while it runs.                       │
│                                                      │
│                              [Cancel]   [Start]      │
└──────────────────────────────────────────────────────┘
```
- Seconds = 1 + 3 × n (n speakers playing: 1 s lead-in, 2 s of sound each, about 1 s of measuring each).
- Tip glyphs: `iphone`, `ear`. Start is `.borderedProminent` default action; Cancel `.cancelAction`.
- Start → `model.calibrate()`.

#### 3.5.2 Running
```
│ Lining up…                                           │
│ ━━━━━━━━━━━━━━━━━━━━━━━░░░░░░░░░░░░░░░               │  ProgressView(value:) 0…1
│ ✓  Dell U2724DE                              Played  │
│ ◍  MacBook Air Speakers                    Playing…  │  speaker.wave.3.fill, variableColor effect
│ ○  HK Onyx Studio                           Waiting  │
│ ○  Creative Stage                           Waiting  │
│                                             [Stop]   │
```
- Rows 28 pt: state glyph 14 pt, name (1 line, tail), state word right in `Style.helper`.
- Row states from `model.calibrationPhase` (new): waiting (`circle`, "Waiting"), playing
  (`speaker.wave.3.fill` accent with `.symbolEffect(.variableColor.iterative)`, "Playing…"),
  played (`checkmark`, "Played"), measuring (`ProgressView` small, "Measuring…").
- Progress value: playing phase covers 0…0.8 (by speaker index), measuring 0.8…1.
- Stop → cancels (existing cancellation path) → results state with "Lining up stopped. Nothing
  was changed." Earlier values are kept (existing behaviour).

#### 3.5.3 Results
```
│ Speakers lined up                                    │  or "Lined up 3 of 4 speakers"
│ ✓  Dell U2724DE                               32 ms  │
│ ✓  MacBook Air Speakers                       18 ms  │
│ ⚠  HK Onyx Studio                                    │
│    Couldn’t hear it. Turn it up or move the          │
│    microphone closer. It keeps its old timing.       │
│ ✓  Creative Stage                            196 ms  │
│ Sound is now 309 ms late.                            │
│                                                      │
│ [Check Sync]            [Line Up Again]    [Done]    │
```
- Done is default action. Check Sync disabled if any speaker was not heard.

#### 3.5.4 Sync check (inside results)

Check Sync → `model.checkSync()` (new). While running the results block is replaced by
"Checking sync… OpenSurround plays 8 clicks from each speaker." + indeterminate `ProgressView`.
Outcome line replaces it (and is also shown in the Room inspector):
- Pass: `checkmark` + **"In sync."** + " All speakers arrive within \(max) ms of each other.
  Checked at 14:05."
- Fail: warning glyph + **"Not quite in sync."** + " \(name) arrives \(x) ms off. Line up again,
  or fine-tune it in its details."
- Unheard: warning glyph + **"Couldn’t hear \(name) during the check."** + " Turn it up and try
  again."
Pass threshold: `SelfTestReport.passed` (≤ 5 ms, no dropouts). `x` = that speaker's
|meanOffset − median of means|, rounded to 1 ms.

#### 3.5.5 Error states (replace the list; footer becomes `[Close]` + the action)

| Cause | Glyph | Title | Body | Action |
|---|---|---|---|---|
| Microphone not allowed (`showsMicHint` before the run) | `mic.slash.fill` | "OpenSurround can’t use the microphone" | "It needs the microphone only while lining up speakers. Allow it in System Settings › Privacy & Security › Microphone." | [Open System Settings] |
| `CalibrationError.silentMicrophone` | `mic.slash.fill` | "The microphone heard only silence" | "Check it’s allowed in System Settings › Privacy & Security › Microphone, or choose another microphone." | [Open System Settings] |
| `.droppedAudio` | warning | "The microphone missed some sound" | "Try again. If it keeps happening, choose another microphone." | [Try Again] |
| `.noUsableAudio` | warning | "The microphone gave no usable sound" | "Choose another microphone and try again." | [Try Again] |
| `.lateFeed` | warning | "Your Mac was too busy" | "It couldn’t play the test sound in time. Close heavy apps and try again." | [Try Again] |
| `AudioError.deviceGone` | warning | "\(name) disconnected while lining up" | "Results for the other speakers are kept. Reconnect it and line up again." | [Try Again] |
| No microphone | `mic.slash.fill` | "No microphone found" | "Connect a microphone, or bring your iPhone near the Mac." | — |
| Other error | error | "Lining up didn’t finish" | the error's text | [Try Again] |

The microphone picker stays visible in every error state so the user can switch and retry.

### 3.6 Player window

`Window("Player", id: "player")`, launch-suppressed. Title = file name. Closing the window stops
playback.

**Video** (default 960 × 600: 960 × 540 picture + 60 pt controls; min 640 × 420; picture
aspect-fit on black):
```
┌──────────────────────────────────────────────────────────────────────────────┐
│ ● ● ●                     The Long Night.mp4                                 │
├──────────────────────────────────────────────────────────────────────────────┤
│                                                                              │
│                               (video, aspect fit)                            │
│                                                                              │
├──────────────────────────────────────────────────────────────────────────────┤
│ [⏯]  [■]   0:12:04  ━━━━━━━━━━━━━━━░░░░░░░░░░░░░░░░░░░░░░░  1:48:30   [5.1] │ 60 pt bar
└──────────────────────────────────────────────────────────────────────────────┘
```
- Controls bar below the picture (not over it), `.bar` material, 16 pt side padding.
- Play/pause: 32 × 32 pt, `play.fill`/`pause.fill` 17 pt, `.borderless`; Space toggles. Stop:
  `stop.fill`, 28 × 28; ⌘. stops.
- Position: elapsed and total in `Style.callout` `.monospacedDigit()`, format `m:ss` under an hour,
  `h:mm:ss` otherwise. Between them a `ProgressView(value:)` — **not a slider**, because seeking
  does not exist yet; `.help("Jumping to a point isn’t available yet.")`.
- Channel badge: capsule, `Style.caption` semibold, 6 × 2 pt padding, 1 pt `Style.outline` stroke,
  text "5.1" or "Stereo". `.help`: "5.1: real surround from the file. Each sound comes from where
  the film-maker put it." / "Stereo: OpenSurround spreads it using your Surround setting (3D,
  Ambience or Stereo)."
- Starting (before the picture starts, up to the total delay): play button replaced by a small
  `ProgressView`; elapsed shows "Starting…".
- Paused: the picture holds its frame; nothing dims.
- Ended: play button reads `arrow.counterclockwise` ("Play Again"); elapsed = total.

**No video** (window 420 × 520, not resizable):
```
┌──────────────────────────────────────────┐
│ ● ● ●        Night Drive.m4a             │
│                                          │
│        ┌──────────────────────┐          │
│        │                      │          │
│        │   artwork 280×280    │          │  file artwork if present, else
│        │   or ♪ 64 pt         │          │  rounded rect (radius 12) quaternary fill
│        └──────────────────────┘          │  + music.note 64 pt Style.helper
│           Night Drive                    │  title3 semibold, 2 lines, centred
│           Coastal Lights                 │  artist, Style.helper; hidden if unknown
│                                          │
│  0:42 ━━━━━━━━░░░░░░░░░░░░░░░░░░░  3:58  │
│          [⏯]     [■]          [Stereo]   │
└──────────────────────────────────────────┘
```
Title/artist/artwork from the asset's common metadata; title falls back to the file name.

**Error** (centred in the window, 360 pt wide):
- `exclamationmark.triangle.fill` multicolor 32 pt, title, body, `[Choose Another File…]`.
- Unreadable: "Can’t play “\(name)”" / "macOS can’t open this kind of file. MP4, MOV and M4A files
  work. MKV files don’t yet."
- Protected: "“\(name)” is copy-protected" / "OpenSurround can’t play protected films or music."
- No sound: "“\(name)” has no sound" / "Choose a file with sound."

### 3.7 Source chooser (popover, inline)

Opening the "Sound from" row expands, under it, at 28 pt per row:
```
│ Sound from                  Everything ⌄ │
│   ◉ Everything on this Mac               │  radio-style: checkmark when captureApps is empty
│   ONLY THESE APPS                        │  Style.sectionHeader
│   [x] (icon) Spotify                     │  app icon 16 pt from NSRunningApplication
│   [ ] (icon) Safari                      │
│   [ ] (icon) Music                       │
│   Apps you don’t choose play through     │  Style.helper, callout
│   your Mac’s normal speakers.            │
```
- Rows: apps currently making sound plus apps already chosen (`model.audibleApps`, new), sorted by
  name. Chosen apps that are not running show at 60 % opacity with "(not open)".
- Ticking an app adds its bundle id to `settings.captureApps`; "Everything on this Mac" clears it.
  Unticking the last app returns to Everything.
- Empty list: "No other apps are playing sound right now." in `Style.helper`.
- The row's value text: empty → "Everything"; one → its name; more → "\(first) and \(n−1) more".

### 3.8 Snapshot-only strip: menu bar icons

For review only, `menubar-icons-*.png` shows the three symbols at 16 pt on a 24 pt-high strip
coloured like the menu bar (light: `#F6F6F6`, dark: `#2B2B2B`), each with its state word below.

### 3.9 Problems

One enum drives every problem surface (§6.2). Order of `model.problems` = the order of this table
(first wins in banners).

| # | Case | Severity | Menu bar icon | Popover banner | Room banner | Elsewhere |
|---|---|---|---|---|---|---|
| 1 | `.startFailed(text)` | error | yes | yes | yes | — |
| 2 | `.noSpeaker` (running on, no speaker playing or ticked) | error | yes | yes | yes | plan empty state |
| 3 | `.captureSilent` (`showsCaptureHint`) | error | yes | yes | yes | set-up step 4 card |
| 4 | `.lost(uid)` (disconnected during play this session) | warning | yes | yes | yes | sidebar, puck |
| 5 | `.stuttering(uid, count)` (≥ 3 dropouts in the last 60 s) | warning | yes | yes | yes | sidebar, puck, inspector |
| 6 | `.notHeard([uid])` | warning | no | no | yes | sheet, sidebar, puck, inspector |
| 7 | `.micBlocked` (`showsMicHint`) | warning | no | no | yes | sheet, set-up step 5 |
| 8 | `.moved([uid])` (stale line-up) | info | no | no | yes | sidebar, inspector |
| 9 | `.noRear` (`noSurroundBehind` and mode ≠ Stereo) | info | no | no | yes | Room inspector helper, dashed arcs |
| 10 | `.guessing` (any playing speaker without a measured delay) | info | no | no | yes | status line, sidebar, inspector |

Copy (title / body / buttons). `\(name)` is the device's name; lists of names use "A and B" or
"A, B and C".

| Case | Title | Body | Buttons |
|---|---|---|---|
| startFailed | "OpenSurround couldn’t start" | the model's message (rewritten strings, §6.5) | [Try Again] |
| noSpeaker | "No speakers chosen" | popover: "Tick at least one speaker in the Room window." window: "Tick at least one speaker in the list." | popover: [Open Room…] |
| captureSilent | "No sound is reaching OpenSurround" | "Play something. If it stays silent, allow OpenSurround in System Settings › Privacy & Security › Screen & System Audio Recording." | [Open System Settings] |
| lost | "\(name) disconnected" | "The other speakers keep playing. It rejoins by itself when it’s back." | [OK] (dismiss) |
| stuttering, Bluetooth | "\(name) is stuttering" | "It had \(n) dropouts in the last minute. Move it closer to the Mac, or play only through wired speakers for now." | [Wired Speakers Only] |
| stuttering, wired | "\(name) is stuttering" | "It had \(n) dropouts in the last minute. Your Mac may be busy. Closing heavy apps can help." | — |
| notHeard, one | "Couldn’t hear \(name)" | "Turn it up, or move the microphone closer, then line up again. It keeps its old timing." | [Line Up Again] |
| notHeard, several | "Couldn’t hear \(n) speakers" | "\(names). Turn them up, or move the microphone closer, then line up again. They keep their old timing." | [Line Up Again] |
| micBlocked | "OpenSurround can’t use the microphone" | "It needs the microphone only while lining up speakers. Allow it in System Settings › Privacy & Security › Microphone." | [Open System Settings] |
| moved | "Line up again after moving speakers" | "You moved \(names) since lining up. Lining up again keeps the loudness balanced." | [Line Up Again] |
| noRear | "No speakers behind you" | "Surround effects are off. Drag a speaker behind the arrow to turn them on." | — |
| guessing | "Timing is the Mac’s guess" | "Line up your speakers so they play at exactly the same moment." | [Line Up Speakers…] |

`ProblemBanner`: `RoundedRectangle(cornerRadius: 10)` filled `controlBackgroundColor`, stroke 1 pt
`Style.outline` (Increase Contrast 2 pt `.primary`), padding 12. Leading glyph 16 pt: error
`exclamationmark.octagon.fill` multicolor, warning `exclamationmark.triangle.fill` multicolor,
info `info.circle.fill` accent. Title `Style.headline`, body `Style.callout` in **`.primary`** (never
coloured, never `Style.helper`). Buttons `.bordered`, small, below the body (compact) or trailing
(wide). Text wraps; never truncates.

---

## 4. Visual system

### 4.1 Colour roles

One accent: the **system accent colour** (`Color.accentColor`; the app defines no accent asset, so
it follows the user's choice in System Settings). No other hue is used except the multicolor
warning and error symbols.

| Role | Token | Value | Use |
|---|---|---|---|
| Primary text | `.primary` | system label | titles, body, banner text |
| Helper text | `Style.helper` | light: black 62 %; dark: white 62 %; Increase Contrast: 80 % | all helper lines, status words, values. Dynamic `NSColor(name:dynamicProvider:)`. |
| Outline | `Style.outline` | `Color(nsColor: .secondaryLabelColor)`; Increase Contrast: `.primary` | room outline, width bars, puck stroke, scale bar, badge stroke |
| Surface | `Color(nsColor: .controlBackgroundColor)` | system | room floor, puck, banner |
| Window | system window background | system | everything else |
| Accent | `Color.accentColor` | system | selection, meter fill, sound-field arcs, step dots, prominent buttons |
| Decorative | `Color(nsColor: .quaternaryLabelColor)` | system | grid, meter track |
| Warning / error | multicolor symbols | system | problem glyphs only |

Forbidden: `.secondary` / `.tertiary` for text; coloured text of any hue; green anywhere.

**Contrast** (WCAG, measured or derived from the values in §0):

| Pair | Light | Dark | Needs |
|---|---|---|---|
| Primary text on window/surface | 14.9 : 1 | 12.2 : 1 | 4.5 |
| `Style.helper` on white surface | 6.2 : 1 | 7.1 : 1 | 4.5 |
| `Style.helper` on window grey (#ECECEC) | 5.8 : 1 | 7.1 : 1 | 4.5 |
| White on accent (selected puck glyph, prominent button) | 4.0 : 1 | 4.2 : 1 | 3 for the glyph. Prominent button text is the system control's own; accepted. |
| Accent meter fill / arcs on surface | 4.0 : 1 | 4.2 : 1 | 3 |
| Outline (room, puck, width bar) on surface | 3.95 : 1 | 5.9 : 1 | 3 |
| Listener (`.primary`) on surface | 14.9 : 1 | 12.2 : 1 | 3 |
| Error octagon (red) on surface | 3.6 : 1 | 4.9 : 1 | 3 |
| Warning triangle (yellow) on surface | 1.5 : 1 light | 11.8 : 1 | not essential: always beside a title; its dark "!" glyph is 15 : 1 on the yellow |
| Grid, meter track | 1.25 : 1 | 1.3 : 1 | decorative, exempt |

**Increase Contrast** (`@Environment(\.colorSchemeContrast) == .increased`): helper 80 %; outline
becomes `.primary`; strokes 1 → 2 pt; grid hidden; sound-field arcs 60 % / 40 % opacity; banner
stroke 2 pt `.primary`.

### 4.2 Type

macOS does not scale text by itself for this app (§0), so every font comes from `Style`, scaled by
`settings.textScale` ∈ {1.0 Standard, 1.2 Large, 1.4 Largest}. Read it once at each scene root and
pass it down with `.environment(\.textScale, …)`; set `.font(Style.body)` at each root so controls
inherit it.

| Token | Size × scale | Weight | Use |
|---|---|---|---|
| `Style.largeTitle` | 26 | bold | — (reserved; not used) |
| `Style.title` | 22 | bold | set-up step titles |
| `Style.title2` | 17 | bold | sheet title, player error title |
| `Style.title3` | 15 | semibold | popover title, inspector header, album title |
| `Style.headline` | 13 | semibold | banner titles, empty-state titles |
| `Style.body` | 13 | regular | default, names, values |
| `Style.callout` | 12 | regular | helper lines, status lines, readouts |
| `Style.caption` | 11 | regular / medium | marker names and roles, badges |
| `Style.sectionHeader` | 11 | semibold, uppercase, tracking 0.5 | "PLAYING ON", "ONLY THESE APPS" (popover only; `Form` sections use the system headers) |

Nothing smaller than 11 pt at Standard. Numbers that change use `.monospacedDigit()`. Multi-line
helper text uses `.fixedSize(horizontal: false, vertical: true)` so it wraps instead of clipping.

### 4.3 Spacing

Scale: **4, 8, 12, 16, 24, 32** pt. Use only these.
- Inside a row: 8. Between label and its helper: 4. Between rows: 8 (lists use their own row height).
- Between sections: 16 (popover 12 + divider + 12). Window and sheet padding: 24. Popover padding: 16.
- Spacing does not scale with text size; row heights grow with content.

### 4.4 Shape, material, elevation

- Radii: 4 (room floor), 6 (small controls — system), 10 (banners, cards), 12 (album placeholder),
  capsule (badges, readout). Circles for pucks and the listener.
- Materials: popover background is the system's `MenuBarExtra` window material; drag readout
  `.regularMaterial`; player controls `.bar`. Nothing else uses a material.
- Elevation: only pucks have a shadow (§3.3.4). Banners and cards are flat with a stroke.

### 4.5 Hit targets

Every clickable thing ≥ 24 × 24 pt (pucks ≥ 48). Borderless icon buttons get
`.frame(minWidth: 24, minHeight: 24).contentShape(Rectangle())`.

### 4.6 Iconography

SF Symbols only, `.imageScale(.medium)` unless a size is given. Device glyph by
`AudioDevice.transport` (new):

| Transport | Glyph |
|---|---|
| Built-in | `laptopcomputer` |
| DisplayPort, Thunderbolt | `display` |
| HDMI | `tv` |
| Bluetooth, Bluetooth LE | `hifispeaker.fill` |
| USB, other | `speaker.wave.2.fill` |
| Disconnected (any) | `speaker.slash.fill` |

Other symbols used: `hifispeaker.2`, `hifispeaker.2.fill`, `speaker.badge.exclamationmark.fill`,
`location.north.circle.fill`, `film`, `music.note`, `gamecontroller.fill`, `moon.fill`,
`slider.horizontal.3`, `checkmark`, `checkmark.circle`, `circle`, `circle.dashed`, `pause.fill`,
`play.fill`, `stop.fill`, `arrow.counterclockwise`, `exclamationmark.triangle.fill`,
`exclamationmark.octagon.fill`, `info.circle.fill`, `info.circle`, `xmark`, `mic.slash.fill`,
`iphone`, `ear`, `waveform`, `waveform.badge.mic`, `speaker.fill`, `speaker.wave.3.fill`,
`play.rectangle`, `sidebar.right`, `ellipsis.circle`, `chevron.right`, `chevron.down`,
`chevron.up`, `square.grid.3x3`, `arrow.up.and.down.and.arrow.left.and.right`.

### 4.7 Level meter and tone bars

`LevelMeter(level: Float, style: .ring(diameter) | .bar(width, height))`. `level` is the model's
0…1 value (§6.3) already mapped from loudness: fraction = clamp((dB + 50) / 50, 0, 1).
- Ring: track circle stroke 3 pt decorative colour; fill `Circle().trim(from: 0, to: level)`
  rotated −90°, 3 pt accent, round cap.
- Bar: capsule track decorative; fill capsule accent, width × level, leading-aligned. Height 6 (popover) or 8 (set-up).
- `accessibilityHidden(true)`; the owning row carries the level in words (§5.5).

`ToneBars(gains: [Float])` (10 values, −12…0): frame 260 × 64 pt. A 1 pt `Style.outline` zero line
across the top labelled "0" at its right in `Style.caption`/`Style.helper`. Ten bars, width 16,
gap 8, hanging down from the line, height = |gain| / 12 × 52, accent, top corners square, bottom
corners radius 2. Labels "Low" (left) and "High" (right) under the frame. Each bar has
`.help("\(bandName): turned down \(abs) dB")` with band names: "Deepest bass", "Deep bass",
"Bass", "Warmth", "Low middle", "Middle", "Upper middle", "Presence", "Brilliance", "Air". A 0 dB
bar shows a 2 pt stub in decorative colour so the slot reads as "measured, not turned down".

### 4.8 Motion

Principle: motion explains a change of place or state; it never decorates.

| What | Animation | Reduce Motion |
|---|---|---|
| Puck during drag | none — follows the pointer 1 : 1 | same |
| Puck after arrow key / undo | `.spring(response: 0.25, dampingFraction: 0.9)` to the new spot | none (jump) |
| Snap to 0.1 m on drag end | included in the spring above | none |
| Selection fill on/off | `.easeOut(duration: 0.15)` | same (colour only) |
| Inspector content switch (room ↔ speaker) | cross-fade `.easeInOut(duration: 0.2)` | same |
| Banner appears / goes | `.move(edge: .top).combined(with: .opacity)`, `.easeOut(duration: 0.25)` | opacity only, 0.2 s |
| Set-up step change | `.push(from: .trailing)` forward, `.push(from: .leading)` back, `.easeInOut(duration: 0.3)` | cross-fade 0.2 s |
| Set-up → room after Finish | cross-fade 0.3 s; window resize by the system | cross-fade 0.2 s |
| Meters | **no SwiftUI animation**; the model smooths values (instant rise, fall about 20 dB per second) and the view redraws at 15 Hz | same — the meter is information, not decoration |
| Line-up "Playing…" glyph | `.symbolEffect(.variableColor.iterative)` while playing | static glyph; the word "Playing…" carries it |
| "Copied" on the Copy button | `.contentTransition(.symbolEffect(.replace))` | instant |
| Source chooser expand | `.easeInOut(duration: 0.2)` height + chevron rotation | instant |
| Menu bar icon | never animates | — |

Read `@Environment(\.accessibilityReduceMotion)` once per view that animates.

---

## 5. Interaction

### 5.1 Plan: direct manipulation

- **Drag** a puck or the listener: moves by the drag distance (existing behaviour, no jump to the
  pointer). Position snaps to a 0.1 m grid; hold ⌥ while dragging for 1 cm steps. Always inside
  the room (existing clamp). Sound updates live (existing).
- **Click** a puck: selects it (inspector shows it). Click empty floor or the listener: selects
  the room (`selection = nil`).
- **Double-click** a puck: selects it and opens the inspector if hidden.
- **Undo**: each finished drag is one undo step ("Move \(name)"); each arrow-key press is one step;
  ticking/unticking from the plan's ⌫ is one step. Use the window's `UndoManager`
  (`@Environment(\.undoManager)`), registering the old position.
- **Delete (⌫)** on a selected speaker: "Stop Using" (unticks). Undoable. No confirmation.
- The plan has no right-click menu other than "Show Details" and "Stop Using" on a puck.

### 5.2 Direct manipulation versus inspector

| Value | On the plan | In the inspector |
|---|---|---|
| Position | drag, arrow keys | "Where" text only (read-only) |
| Width | shown as the width bar | slider |
| Everything else | — | controls |

### 5.3 Hover and focus

- Pucks: hover stroke and grab pointer (§3.3.4); `.help(fullName)`.
- Sidebar rows, popover rows: system hover/selection.
- Truncated names always have `.help(fullName)`.
- Keyboard focus: system focus rings on controls; pucks draw their own ring (§3.3.4) and use
  `.focusEffectDisabled()`. **Focus follows selection on the plan**: focusing a puck selects it.

### 5.4 Keyboard shortcuts

Every shortcut is attached to a button (no menu bar exists). Where the button is not visible, use a
zero-size, `opacity(0)`, `accessibilityHidden(true)` button in the toolbar's background.

| Where | Keys | Action |
|---|---|---|
| Popover | ⌘1 ⌘2 ⌘3 ⌘4 | Film, Music, Game, Night |
| Popover | ⌘R | Open Room… |
| Popover | ⌘O | Play File… |
| Popover | ⌘Q | Quit OpenSurround |
| Room | ⌘1 … ⌘4 | scenes |
| Room | ⌘L | Line Up Speakers… |
| Room | ⌘O | Play File… |
| Room | ⌥⌘I | Show/hide inspector |
| Room | ⌘W | Close window |
| Room | ⌘Z / ⇧⌘Z | Undo / redo plan changes |
| Plan (puck focused) | ← → ↑ ↓ | move 0.1 m (↑ = towards the front) |
| Plan (puck focused) | ⇧ + arrows | move 0.5 m |
| Plan | Esc | select the room |
| Plan (speaker selected) | ⌫ | Stop Using |
| Sheet | Return / Esc | default / cancel button |
| Player | Space | play / pause |
| Player | ⌘. | stop |
| Player | ⌘W | close (stops) |

Builder check: with the Room window in front, ⌘W, ⌘Z and ⌘C/⌘V/⌘A inside the room-size fields
work. If one does not (no menu bar in an `LSUIElement` app), add a hidden button for it.

### 5.5 Full keyboard path

Requires "Keyboard navigation" on in System Settings for Tab to reach every control; the builder
uses standard focusable controls so this is automatic.

- **Popover:** opens with focus on the on/off switch → scene picker (←/→ between segments) →
  volume (←/→ 5 %) → each speaker row (Return opens Room with it selected) → Sound from row
  (Space expands) → source rows → Copy → Play File… → Open Room… → More. Esc closes.
- **Room window:** toolbar (on/off → scene → Line Up → File → inspector toggle) → sidebar (↑/↓
  between speakers, Space ticks, Return focuses the plan's puck for that speaker) → plan (listener,
  then pucks in sidebar order; arrows move) → banner buttons → inspector controls top to bottom.
- **Sheet:** microphone picker → Cancel → Start; running: Stop; results: Check Sync → Line Up
  Again → Done.
- **Set-up:** step content controls in reading order → Back → Secondary → Primary (Return).
- **Player:** play/pause → stop; Space works from anywhere in the window.

### 5.6 VoiceOver

Every control's label, value and hint. `\(…)` are live values. Percent values say "percent";
milliseconds say "milliseconds"; metres say "metres".

**Popover**

| Control | Label | Value | Hint |
|---|---|---|---|
| On/off switch | `Surround` | `on` / `off` | `Plays your Mac’s sound on your chosen speakers.` |
| Status line | (static text, read as is) | | |
| Scene picker | `Scene` | `Film` / … / `Custom` | `Changes several sound settings at once.` |
| Volume | `Volume for all speakers` | `80 percent` | — |
| Speaker row | `\(name)` | `Playing, lined up` / `Playing, Mac’s guess` / `Silent` / `Stuttering, 6 dropouts in the last minute` / `Not connected` / `Paused for Game` | `Opens its details in the Room window.` |
| Sound from row | `Sound from` | `Everything` / `Spotify and 2 more` | `Choose which apps play through your speakers.` |
| Everything row | `Everything on this Mac` | `selected` / — | — |
| App row | `\(app)` | `chosen` / `not chosen` | — |
| Delay | `Sound is 309 milliseconds late` | — | — |
| Copy | `Copy delay` | — | `Copies 309 for your video player’s audio delay setting.` |
| Play File… | `Play a file` | — | `Opens a film or music file in OpenSurround’s player.` |
| Open Room… | `Open Room window` | — | — |
| More | `More` | — | `Text size, set-up and quit.` |
| Now-playing pause/play | `Pause` / `Play` | — | — |
| Now-playing stop | `Stop` | — | — |
| Banner button | its visible title | — | — |

**Room window**

| Control | Label | Value | Hint |
|---|---|---|---|
| Toolbar switch | `Surround` | `on` / `off` | as popover |
| Line Up | `Line up speakers` | — | `Plays a short sound from each speaker and measures it with a microphone.` |
| File | `Play a file` | — | as popover |
| Inspector toggle | `Show inspector` / `Hide inspector` | — | — |
| Sidebar checkbox | `Use \(name)` | `on` / `off` | — |
| Sidebar row | `\(name)` | `\(status words), delay \(n) milliseconds` | `Select to see its details.` |
| Plan (container) | `Room plan` | `\(n) speakers. Surround is on.` or `… Surround effects are off, no speaker is behind you.` | `Use arrow keys on a speaker to move it.` |
| Listener | `You` | `\(x) metres right of the room’s centre, \(y) metres ahead of it` (same rules as §3.3.8 but relative to the room centre) | `Drag or use arrow keys to move where you sit.` |
| Speaker puck | `\(name)` | `\(where text §3.3.8). Plays \(roles). \(level word)` where level word = `playing` / `silent` | `Drag or use arrow keys to move it. Press Delete to stop using it.` |
| Puck custom actions | `Move left`, `Move right`, `Move forward`, `Move back` (0.1 m each), `Show details`, `Stop using` | | |
| Room width | `Room width` | `4.5 metres` | — |
| Room depth | `Room depth` | `4 metres` | — |
| Surround picker | `Surround` | `3D` | `How stereo sound is spread around you.` |
| Strength | `3D strength` / `Surround level` | `70 percent` | — |
| Clearer voices | `Clearer voices` | `50 percent` | `Turns everything except voices down.` |
| Night mode | `Night mode` | `off` / `40 percent` | `Evens out loud and quiet moments.` |
| Wired only | `Wired speakers only` | `on` / `off` | `Pauses Bluetooth speakers so sound is less late.` |
| Match tone | `Match speaker tone` | `on` / `off` | — |
| Microphone | `Microphone for lining up` | `\(mic name)` | — |
| Check Sync | `Check sync` | — | `Plays clicks from every speaker and checks they arrive together.` |
| Speaker switch | `Use \(name)` | `on` / `off` | — |
| Volume | `Volume for \(name)` | `80 percent` | — |
| Delay row | `Delay` | `32 milliseconds, lined up` / `40 milliseconds, the Mac’s guess` | — |
| Fine-tune | `Fine-tune timing for \(name)` | `plus 5 milliseconds` / `0 milliseconds` / `minus 12 milliseconds` | `Higher plays this speaker later.` |
| − / + buttons | `Play earlier` / `Play later` | — | `By 1 millisecond.` |
| Reset | `Reset fine-tune` | — | — |
| Width | `Width of \(name)` | `0.5 metres` | `The space between its left and right sides.` |
| Plays deep bass | `\(name) plays deep bass` | `on` / `off` | — |
| Tone bars | `Tone match for \(name)` | `Turned down most in \(band name of the most-cut band), by \(n) decibels.` or `Not measured yet` | — |
| Dropouts | `Dropouts` | `0 since OpenSurround started` | `A dropout is a short gap in the sound.` |
| Banner | container label `Problem: \(title)` | body text | — |
| Banner close | `Dismiss` | — | — |

**Sheet, set-up, player**

| Control | Label | Value | Hint |
|---|---|---|---|
| Progress | `Lining up` | `\(k) of \(n) speakers` | — |
| Result row | `\(name)` | `32 milliseconds` / `Couldn’t hear it` | — |
| Step dots | `Step \(k) of 6` | — | — |
| Set-up speaker checkbox | `Use \(name)` | `on` / `off` | — |
| Set-up level row | `\(name)` | `playing` / `silent` | — |
| Play/pause | `Play` / `Pause` | — | — |
| Stop | `Stop` | — | — |
| Position | `Position` | `12 minutes 4 seconds of 1 hour 48 minutes` | — |
| Badge | `Sound` | `5.1 surround` / `Stereo` | — |

**Announcements** (`AccessibilityNotification.Announcement(text).post()`), only when the change was
not caused by the focused control itself:

| Event | Announcement |
|---|---|
| A problem of severity error/warning appears | `\(title)` |
| A speaker reconnects | `\(name) is back` |
| Line-up phase changes to playing speaker k | `Playing \(name)` |
| Line-up finishes | `\(title of results), \(k) of \(n) speakers` |
| Sync check finishes | `In sync` / `Not quite in sync` |
| Copy pressed | `Copied 309 milliseconds` |
| Set-up step 4 first hears sound | `Sound is coming through` |
| File ends | `Finished playing \(file name)` |

---

## 6. Component inventory for the builder

### 6.1 Files

| File (`app/Sources/`) | Create / change | Contents |
|---|---|---|
| `SurroundApp.swift` | change | `MenuBarExtra` with `label:` using `model.menuBarSymbol`; content `MenuPopover`. Room scene root `RoomWindow`; launch behaviour per §2.2. Player scene `Window("Player", id: "player") { PlayerView(model:) }` `.defaultLaunchBehavior(.suppressed)`. `Launcher` gains `--render-ui <dir>`. |
| `MenuPopover.swift` | create | §3.2, §3.7. |
| `RoomWindow.swift` | create | `NavigationSplitView` (sidebar §3.3.2, detail = banner §3.3.5 + `RoomPlanView`), `.inspector` (§3.3.6–7), toolbar §3.3.1, hidden shortcut buttons, sheet presentation, switch to `Onboarding` when `!settings.onboarded`. Owns `@State selection: String?` (device UID; nil = room). |
| `RoomPlanView.swift` | change | Keep the coordinate functions and edit helpers. Add: selection binding, layers §3.3.3, puck §3.3.4, snapping, ⌥, ⇧-arrows, undo, Delete, drag readout, accessibility §5.6, empty state. Margin 40 → 56. Init gains `selection: Binding<String?>` and `compact: Bool` (set-up step 3: no meters, no role lines). |
| `Inspector.swift` | create | `RoomInspector`, `SpeakerInspector`, `ToneBars`. |
| `LineUpView.swift` | create | `LineUpPanel` with states §3.5 (used by the sheet and set-up step 5; `embedded: Bool` hides its title and footer). |
| `Onboarding.swift` | create | §3.4. |
| `PlayerView.swift` | change (Task 13 creates it) | §3.6. |
| `Style.swift` | create | Tokens §4, `LevelMeter`, `ProblemBanner`, `StatusLabel` (glyph + words, §3.2.3), `DeviceGlyph` (§4.6), the `textScale` environment key. |
| `Problems.swift` | create | `enum Problem`, `Severity`, copy (title/body/buttons), pure `problems(from:)` derivation, `whereText(dx:dy:)`, `roleNames`, `meterFraction(peak:)`, `isStale(...)`, `dropoutsInLastMinute(...)` — all pure and unit-tested. |
| `UISnapshots.swift` | create | `--render-ui`, sample data §7. |
| `SpeakerListView.swift` | **delete** | replaced by `RoomWindow` + `Inspector`. |
| `AppModel.swift` | change (additive) | §6.2. |
| `Settings.swift` | change (additive) | §6.2; every new field decodes with its default when missing and is bounded. |
| `AudioDevices.swift` | change | add `transport: UInt32` to `AudioDevice` (already read in `all()`). |
| `SpeakerOutput.swift` | change (one line in the callback) | §6.3 level atomic. |
| `Calibrator.swift` | change | progress type §6.4. |
| `Tests/ProblemsTests.swift` | create | tests for `Problems.swift`. |

### 6.2 Model: existing names the views bind to, and new ones

Existing (unchanged): `settings.running`, `settings.master`, `settings.upmixMode`,
`settings.surroundLevel`, `settings.roomWidth`, `settings.roomDepth`, `settings.listenerX/Y`,
`settings.micUID`, `settings.speakers[uid].{enabled, volume, nudgeMs, x, y, width, hasBass,
measuredLatencyMs, trimDb, placed}`, `model.devices`, `model.inputs`, `model.microphone`,
`model.message`, `model.underruns`, `model.totalDelayMs`, `model.showsCaptureHint`,
`model.calibrating`, `model.calibrationStatus`, `model.showsMicHint`, `model.notHeard`,
`model.noSurroundBehind`, `model.isRunning`, `model.calibrate()`, `model.openCaptureSettings()`,
`model.openMicrophoneSettings()`, `AudioDevice.{uid, name, isBluetooth, reportedLatencyMs}`.

From Tasks 13–16 (names fixed here):

| Name | Type | From |
|---|---|---|
| `settings.captureApps` | `[String]` | Task 14 |
| `settings.scene` | `Scene` (`.film/.music/.game/.night/.custom`) | Task 16 |
| `settings.dialogue`, `settings.night` | `Float` 0…1 | Task 16 |
| `settings.wiredOnly` | `Bool` | Task 16 |
| `model.choose(_ scene: Scene)` | writes the scene's values | Task 16 |
| `settings.matchTone` | `Bool`, default true | Task 15 |
| `settings.speakers[uid].eqDb` | `[Float]?` (10, −12…0) | Task 15 |
| `model.player` | `PlayerState?` — `fileName: String`, `channels: Int` (2 or 6), `hasVideo`, `duration`, `position` (polled 4 Hz), `isPlaying`, `isStarting`, `ended`, `error: FilePlayerError?`, `title`, `artist`, `artwork: NSImage?` | Task 13 |
| `model.openFile()`, `model.playPause()`, `model.stopFile()` | | Task 13 |

**New for this design** (builder adds; none changes existing behaviour):

| Name | Type | Meaning |
|---|---|---|
| `settings.onboarded` | `Bool`, default false; decoded as `true` when missing **and** any speaker is enabled (so the current install skips set-up) | set-up finished or skipped |
| `settings.textScale` | `Double` ∈ {1.0, 1.2, 1.4}, default 1.0, other values → 1.0 | text size |
| `settings.speakers[uid].name` | `String?` | last seen device name, written whenever the device is present; for disconnected rows |
| `settings.speakers[uid].calibratedAt` | `Date?` | set when a line-up measures it |
| `settings.speakers[uid].calibratedDistance` | `Float?` | listener-to-speaker distance at that moment |
| `AudioDevice.transport` | `UInt32` | Core Audio transport type, for the glyph and connection word |
| `model.levels` | `[String: Float]` 0…1 | live output level per playing speaker, §6.3 |
| `model.watchLevels(_ on: Bool)` | | reference-counted: views showing meters call it in `onAppear`/`onDisappear`; polling runs only while the count > 0 |
| `model.dropoutsLastMinute` | `[String: Int]` | from `underruns`, sampled each second, last 60 samples |
| `model.roles` | `[String: [Int]]` | bed channels (0 L, 1 R, 2 C, 4 Ls, 5 Rs; LFE only for `hasBass`) whose direction-only gain (from `engine_steer`, before volume) is ≥ 0.35 on either side, strongest first |
| `model.lostDuringPlay` | `Set<String>` | enabled speakers that vanished while running; cleared on return or `dismissLost(uid)` |
| `model.hasHeardSound` | `Bool` | mirrors `tap.heardSound` (already polled in `watchSilence`) |
| `model.askForCapture()` | `async` | makes the system ask for capture permission: `SystemTap()`, start on a throwaway engine for 0.5 s, stop. The Mac's sound mutes for that half second — acceptable in set-up. Builder verifies which call shows the macOS dialog. |
| `model.calibrationPhase` | `CalibrationPhase?` | §6.4 |
| `model.calibrationOrder` | `[String]` | UIDs in run order, for the running list |
| `model.lineUpOutcome` | `LineUpOutcome?` | `.finished`, `.stopped`, `.failed(CalibrationFailure)` where the failure keeps the error case (§3.5.5) instead of only a string |
| `model.checkSync()` / `model.checkingSync` / `model.syncCheck` | `SyncCheck?` (`passed`, `maxOffsetMs`, `worstUID`, `worstOffsetMs`, `unheard`, `at`) | runs `SelfTest.run` on the running engine the same way `runCalibration` runs the calibrator (tap stopped, master 0, restored after) |
| `model.audibleApps` | `[AudibleApp]` (`id` bundle id, `name`, `icon: NSImage?`, `isRunning`) | apps making sound now, plus chosen ones |
| `model.pausedByScene` | `Set<String>` computed | enabled, present, not wired, while `wiredOnly` |
| `model.problems` | `[Problem]` computed | `Problems.problems(from:)` over the model's state |
| `model.menuBarSymbol` | `String` computed | §3.1 |
| `AppModel.init(sample: SampleState)` | | snapshot-only init, in `AppModel.swift` so it can set `private(set)` values; never touches audio, devices or `UserDefaults` (guard `apply()` like `isUnitTestHost`) |

Stale rule (`isStale`): a speaker is "moved since lining up" when `calibratedDistance` exists and
|current distance − calibratedDistance| > 0.5 m.

Stutter rule: `dropoutsLastMinute[uid] ≥ 3`; clears when it drops to 0.

### 6.3 Engine data: live levels

The only change inside an audio callback. In `OutputContext` add
`let level = Atomic<UInt32>(0)`. In `outputProc`, after the existing peak loop, compute the block's
own peak (not the running max) and `level.store(blockPeak.bitPattern, ordering: .relaxed)`.
No allocation, no locks — same pattern as `SystemTap`'s `lastSoundNs`. The model reads it at 15 Hz
while `watchLevels` count > 0, converts to dB, holds: shown = max(new, previous × 0.858) (falls
about 20 dB per second at 15 Hz), maps with `meterFraction`. Opus reviewer checks this line
against the Global Constraints.

### 6.4 Calibrator progress

Change `progress: @Sendable (String) -> Void` to `progress: @Sendable (CalibrationPhase) -> Void`
with `enum CalibrationPhase: Sendable, Equatable { case preparing, playing(Int), measuring(Int) }`
(index into `speakers`). Emit `.playing(k)` when the feeder starts clip k, `.measuring(k)` where
"Measuring speaker k of n…" is emitted today. The headless `--calibrate` logger maps phases back
to today's strings, so CLI output does not change. `SelfTest` keeps its own string progress.

### 6.5 Copy changes in model strings

Replace these user-facing strings (text only, logic unchanged):

| Where | Today | New |
|---|---|---|
| `AppModel.noSpeakerMessage` | "Tick at least one speaker in the room window." | "Tick at least one speaker in the Room window." |
| `AppModel.captureHint` | (current) | body of `.captureSilent` (§3.9) |
| `AppModel.micHint` | (current) | body of `.micBlocked` |
| `start()` rate failure | "Surround cannot use the capture rate of \(rate) Hz." | "OpenSurround can’t work with your Mac’s current sound settings. Try another output in System Settings › Sound, then try again." |
| `AudioError.tooManySpeakers` | "OpenSurround can play on at most 8 speakers." | "OpenSurround can play on up to 8 speakers. Untick one to add another." |
| `AudioError.deviceGone` | (current) | "\(name) isn’t connected." |
| `AudioError.osStatus` | (current) | "\(name) couldn’t start. Try switching it off and on." (keep the code in the log, not the text) |
| `CalibrationError.*` | (current) | bodies from §3.5.5 |

Sync-claim rule: views never print "in sync" except §3.5.4 pass.

### 6.6 What must NOT change

- Model behaviour: `apply()`, `syncOutputs()`, `syncMixing()`, start/stop order, hot-plug,
  debounce, save timing, `placeNewSpeakers()`, the delay and loudness maths, the clamps in
  `Settings` decoding. New fields are additive.
- Audio code: `SystemTap`, `SpeakerOutput` (except §6.3's single store), `MicInput`, the engine,
  the C header. No new work in any callback beyond §6.3.
- The plan's Global Constraints, especially: no gain above 1.0; default output never changed;
  audio callbacks free of allocation, locks, logging, Objective-C and actor-isolated Swift; at most
  8 speakers; zero Swift packages.
- The headless flags (`--list-devices`, `--run-seconds`, `--calibrate`, `--selftest`,
  `--play-file`, `--capture-app`, `--scene`) and their JSON output.
- `Window("Room", id: "room")` id and its suppressed launch after set-up.

---

## 7. Snapshots (`Surround --render-ui <dir>`)

### 7.1 How to render

- Each snapshot builds an `AppModel(sample:)` and hosts the view in an offscreen `NSWindow` via
  `NSHostingController` (set `sceneBridgingOptions = [.toolbars, .title]` for the Room window so
  the toolbar is real), `window.appearance` = `.aqua` / `.darkAqua` (Increase Contrast:
  `.accessibilityHighContrastAqua`), then `bitmapImageRepForCachingDisplay` +
  `cacheDisplay(in:to:)` on the window's frame view, at 2× scale. Not `ImageRenderer`: it does not
  draw AppKit-backed controls (sliders, text fields, pop-ups) on macOS. If the toolbar or the
  inspector does not appear in the image, report it before working around it.
- Sizes: popover 340 × content; Room 1120 × 720 (Largest: 1280 × 800); sheet 520 × content;
  set-up 760 × 620; player video 960 × 600; player audio 420 × 520; icon strip 240 × 64.
- Writes `index.json`: `[{ "file", "screen", "state", "appearance", "textSize" }]`.
- No audio, no permissions, no saved settings are touched (guard as `isUnitTestHost` does).
- Name pattern: `<nn>-<screen>-<state>-<light|dark|contrast>-<std|largest>.png`.

### 7.2 Sample data

Room 4.5 m wide × 4.0 m deep. Listener at (0.0, −0.2). Scene Film (3D, strength 0.8, clearer
voices 0.5, night 0). Microphone "iPhone Microphone". Lined up today at 14:02. Text sizes:
`std` = 1.0, `largest` = 1.4.

| UID | Name | Transport | x, y (m) | Width | Bass | Delay (measured) | Level | Dropouts | Tone (dB, 10 bands) |
|---|---|---|---|---|---|---|---|---|---|
| `dell` | Dell U2724DE | DisplayPort | −0.6, 1.4 | 0.5 | no | 32 ms | 0.62 | 0 | 0,0,−1,−2,−1,0,−1,−3,−2,0 |
| `mba` | MacBook Air Speakers | Built-in | 0.7, 1.1 | 0.25 | no | 18 ms | 0.48 | 0 | 0,0,0,−4,−2,−1,0,−1,−2,−3 |
| `onyx` | HK Onyx Studio | Bluetooth | 1.5, −1.5 | 0.3 | no | 228 ms | 0.20 | 7 (6 in last min) | −3,−5,−2,0,0,−1,−1,0,−2,0 |
| `stage` | Creative Stage | Bluetooth | −1.5, −1.5 | 0.6 | yes | 196 ms | 0.71 | 0 | −6,−4,−1,0,−1,0,−2,−2,0,0 |
| `tv` | LG OLED TV — HDMI Audio Output, Living Room | HDMI | — (not in use) | | | Mac's guess 90 ms | | | |
| `usb` | USB Audio Device | USB | — (not in use) | | | | | | |

Total delay shown: 309 ms (60 + 228 + 21). Audible apps: Spotify (chosen), Safari, Music.
Files: "The Long Night.mp4" (video, 5.1, 1:48:30, at 0:12:04); "Night Drive.m4a" (no video,
Stereo, artist "Coastal Lights", no artwork, 3:58, at 0:42).

State variants below say only what differs from this base.

### 7.3 The list

| # | File | Shows |
|---|---|---|
| 01 | `01-menubar-icons-light-std.png` | three icons: Off, On, Problem |
| 02 | `02-menubar-icons-dark-std.png` | same, dark |
| 03 | `03-popover-off-light-std.png` | running false |
| 04 | `04-popover-on-light-std.png` | healthy: Onyx with 0 dropouts, all lined up, scene Music |
| 05 | `05-popover-on-dark-std.png` | same as 04, dark |
| 06 | `06-popover-stutter-light-std.png` | base (Onyx stuttering banner, Film) |
| 07 | `07-popover-capture-dark-std.png` | `showsCaptureHint` true, levels all 0 |
| 08 | `08-popover-nospeaker-light-std.png` | running true, no speaker enabled |
| 09 | `09-popover-source-light-std.png` | 04 with the source chooser open |
| 10 | `10-popover-file-light-std.png` | 04 with "The Long Night.mp4" playing |
| 11 | `11-popover-game-dark-std.png` | scene Game, Onyx and Creative Stage paused |
| 12 | `12-popover-on-light-largest.png` | 06 at Largest |
| 13 | `13-room-healthy-light-std.png` | 04's state, nothing selected (Room inspector) |
| 14 | `14-room-healthy-dark-std.png` | 13, dark |
| 15 | `15-room-speaker-light-std.png` | base, Onyx selected (stutter banner + inline status) |
| 16 | `16-room-speaker-dark-largest.png` | Dell selected, healthy, dark, Largest |
| 17 | `17-room-guess-light-std.png` | no speaker measured; "Timing is the Mac’s guess" banner; Dell selected (Mac's guess badge, tone "Not measured yet") |
| 18 | `18-room-lost-light-std.png` | Creative Stage disconnected during play: banner, dashed puck, faded row |
| 19 | `19-room-norear-light-std.png` | Onyx at (1.4, 1.0), Stage at (−1.6, 0.9): dashed surround arcs, info banner |
| 20 | `20-room-moved-dark-std.png` | Onyx moved 1 m since lining up: info banner, "Moved since lining up" |
| 21 | `21-room-notheard-light-std.png` | Stage not heard last time; Stage selected |
| 22 | `22-room-longname-light-std.png` | TV ticked and selected, placed at (0, 1.8): truncation in sidebar, puck label, inspector header wraps to 2 lines |
| 23 | `23-room-empty-light-std.png` | no speakers enabled: plan empty state, nothing in "In the room" |
| 24 | `24-room-healthy-light-largest.png` | 13 at Largest (1280 × 800) |
| 25 | `25-room-healthy-contrast-std.png` | 13 with Increase Contrast |
| 26 | `26-room-dragging-light-std.png` | 13 with Stage mid-drag: readout "1.5 m left · 1.3 m behind you", grab state |
| 27 | `27-lineup-prepare-light-std.png` | sheet, prepare |
| 28 | `28-lineup-running-light-std.png` | Dell played, MacBook playing, Onyx and Stage waiting, progress 0.3 |
| 29 | `29-lineup-running-dark-std.png` | 28, dark |
| 30 | `30-lineup-results-light-std.png` | Onyx not heard, others measured |
| 31 | `31-lineup-syncpass-light-std.png` | all heard + sync pass, max 3 ms, checked 14:05 |
| 32 | `32-lineup-syncfail-dark-std.png` | sync fail: Onyx 9 ms off |
| 33 | `33-lineup-micblocked-light-std.png` | microphone not allowed |
| 34 | `34-lineup-micdropped-light-std.png` | `.droppedAudio` |
| 35 | `35-lineup-results-light-largest.png` | 30 at Largest |
| 36 | `36-setup-1-welcome-light-std.png` | step 1 |
| 37 | `37-setup-2-speakers-light-std.png` | step 2, Dell ticked, all six devices listed |
| 38 | `38-setup-3-place-light-std.png` | step 3, four speakers on the plan |
| 39 | `39-setup-4-listen-light-std.png` | step 4, sound heard, Onyx silent warning |
| 40 | `40-setup-4-capture-light-std.png` | step 4, capture-blocked card |
| 41 | `41-setup-5-micblocked-dark-std.png` | step 5, microphone not allowed |
| 42 | `42-setup-6-done-light-std.png` | step 6 |
| 43 | `43-setup-2-speakers-dark-largest.png` | 37, dark, Largest |
| 44 | `44-player-video-light-std.png` | video playing, 5.1 badge (picture: a solid dark grey frame) |
| 45 | `45-player-video-dark-std.png` | paused |
| 46 | `46-player-audio-light-std.png` | "Night Drive.m4a", Stereo, placeholder artwork |
| 47 | `47-player-error-light-std.png` | unreadable "Holiday.mkv" |
| 48 | `48-player-audio-dark-largest.png` | 46, dark, Largest |

---

## 8. Acceptance checklist

A reviewer ticks each against the snapshots (and code where noted).

**Hierarchy and layout**
1. In every `room-*` snapshot the plan is the largest region and at least 55 % of the window.
2. The Room window shows exactly three columns (list, plan, inspector) and one toolbar row.
3. Popover width is 340 pt and nothing in it scrolls in 03–12.
4. Every edge inset is 16 pt (popover) or 24 pt (sheet, set-up); spacing values are only 4/8/12/16/24/32.
5. Labels in the Room inspector line up on one leading edge; values line up on one trailing edge.
6. Speaker names under pucks never overlap each other or a puck in 13, 15, 19, 22, 26.
7. No snapshot shows more than one problem banner (plus at most a "\(n) more…" button).

**States present and correct**
8. The three menu bar icons are visibly different in shape or fill (01, 02).
9. Off popover (03) says "Off — your Mac plays sound as usual." and shows no meters and no delay.
10. Every speaker in every snapshot shows "Lined up", "Mac’s guess", or a problem word — never nothing.
11. The words "In sync" appear only in 31 (and nowhere in 13–26 or 03–12).
12. The stuttering speaker shows the same word ("Stuttering") in sidebar, popover tooltip/VO, puck badge and inspector (06, 15).
13. A disconnected speaker (18) keeps its name, shows a dashed puck, "Not connected", and the banner says the others keep playing.
14. With no speakers behind (19) the surround arcs are dashed and the Room inspector says surround is off.
15. The empty room (23) shows the empty-state message inside the room rectangle.
16. Line-up running (28) shows one speaker "Playing…", earlier ones "Played", later ones "Waiting", and a progress bar.
17. Results (30) show a millisecond value for each heard speaker and the not-heard text for Onyx.
18. Set-up step 2 (37) has Dell ticked and Continue enabled (code check: Continue is disabled when nothing is ticked).
19. Set-up step 4 (40) shows the capture card with both buttons.
20. Player 44 shows a progress bar, not a slider, and the "5.1" badge; 46 shows the album layout with title, artist and Stereo badge.
21. Each problem in §3.9 appears in at least one snapshot with its exact title.

**Copy**
22. No banned word from Principle 4 appears in any snapshot.
23. Every banner title is six words or fewer (names count as one word).
24. All apostrophes are ’ and all trailing dots on buttons that open something are …
25. Every value has its unit: "ms", "m", "%".
26. Copy in each snapshot matches this document character for character (spot-check 10 strings).

**Contrast and colour**
27. No text is drawn in `.secondary`, accent, orange, yellow, red or green (code check: grep for `.foregroundStyle(.secondary)` / `.orange` on `Text`).
28. Helper text measures ≥ 4.5 : 1 against its background in 04, 05, 13, 14 (sample pixels).
29. Meter fill, room outline and width bars measure ≥ 3 : 1 against the floor in 13 and 14.
30. In 25 (Increase Contrast) strokes are 2 pt, the grid is gone, and helper text is darker than in 13.
31. Selection is shown by fill, not by colour alone: the selected puck in 15 has a filled accent circle with a white glyph.

**Text size and truncation**
32. At Largest (12, 16, 24, 35, 43, 48) no text is clipped vertically and no control overlaps another.
33. At Largest, helper text wraps to more lines rather than truncating.
34. The long TV name (22) truncates with "…" in the sidebar and under the puck, and wraps to two lines in the inspector header.
35. Numbers that change ("309 ms", "70 %", "0:12:04") use monospaced digits (code check: `.monospacedDigit()` on each).

**Accessibility (code review alongside snapshots)**
36. Every control in §5.6 has the exact label, value and hint strings.
37. Every interactive element is reachable by Tab in the order of §5.5 (manual check on the built app).
38. Every clickable target is at least 24 × 24 pt; pucks at least 48 pt.
39. With Reduce Motion on, no view moves position when changing state (only fades); the line-up glyph is static.
40. Meters and decorative layers are hidden from VoiceOver; their meaning is in the owning element's value.

---

## 9. Deliberately left out

| Left out | What would justify adding it |
|---|---|
| A "play a test sound" button per speaker in set-up | The owner can't tell which device is which from names (e.g. two identical Bluetooth speakers). |
| Angle snapping to ideal surround positions | Owners ask "where should I put it?"; then show guides, not snapping. |
| A seekable position slider | Task 13's "no seek" limit is lifted. Swap the progress bar for a `Slider`. |
| Saved rooms or profiles | Already a product non-goal; add when the owner sets up in two rooms. |
| A settings window | A second app-wide preference appears. |
| A live "where is each sound right now" display | 3D steering exposes per-band directions to the app; today only fixed roles are knowable. |
| Numeric position fields in the inspector | VoiceOver users need exact placement beyond the 0.1 m custom actions. |
| Per-speaker automatic re-line-up prompts when Bluetooth timing drifts | Dropouts or a failed sync check become frequent in daily use; then prompt from data. |
| Onboarding animation or illustrations | Never: they add code without helping set-up. |
| Notifications (outside the popover) for problems | The owner misses a disconnect while the popover is closed; then post a user notification for `.lost`. |
| Drag-and-drop a file onto the window to play it | The owner plays files often enough that ⌘O feels slow. |
| A "real 5.1 from apps" design beyond one switch | Task 12's experiment succeeds and needs its own set-up steps. |
