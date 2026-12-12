# Surround — rules for AI agents

One file for every agent tool. `GEMINI.md` and `CLAUDE.md` only import this file. Edit rules here.

## What this is

A macOS menu bar app that plays the Mac's sound through several mixed speakers at once (wired, HDMI,
Bluetooth), time-aligned by microphone measurement, mixed as surround from a 2D room plan.

- `engine/` — Rust static library (std only, zero crates). Everything that runs inside audio callbacks.
- `app/` — Swift 6 / SwiftUI app (zero Swift packages). Process tap, device IO, microphone, UI. XcodeGen project.
- `engine/include/engine.h` — the C boundary between them.
- `probes/` — throwaway experiments. `probes/RESULTS.md` holds the real-5.1 findings (paused, partly done).
- `docs/superpowers/specs/` — the specs. `docs/superpowers/plans/2026-12-12-multi-speaker-sync.md` — the plan.

## Read before you work

1. The ledger, which is the source of truth for progress, rulings and deferred items:
   `.superpowers/sdd/2026-12-12-multi-speaker-sync/progress.md` (git-ignored, on this Mac only).
   Read the last "RESUME" or "PAUSE" section and everything after it, plus all "Ruling" and "CARRY INTO" lines.
2. The plan's header (Global Constraints) and the task you are on.
3. For interface work: `docs/superpowers/specs/2026-12-12-interface-design.md` (binding; its copy strings are final,
   except where a ledger ruling says otherwise).

## Build and test

- Engine: `cargo test --release -j 2 --manifest-path engine/Cargo.toml` (debug run takes about 15 minutes).
  Benchmarks: add `-- --ignored bench --nocapture --test-threads 1`.
- App: `cd app && xcodegen && xcodebuild test -scheme Surround -destination 'platform=macOS'`.
- Pictures of every screen from sample data, no audio: `Surround --render-ui <dir>`. One screen in a real window:
  `Surround --show-ui <name or number>`.
- This Mac has 8 GB: one Xcode build at a time, cargo always with `-j 2`.
- Engine-only work goes in the worktree `.superpowers/wt/engine` (branch `engine-work`) so it can run beside app work.

## Hard rules

- Never push. Work on branch `multi-speaker-sync`.
- Never change the Mac's default output device, the system volume, or any audio device's settings.
- Never click, dismiss or script a permission prompt.
- Test sound stays quiet: volume 0.05.
- Never weaken, skip or delete a test to get green. If a test looks wrong, stop and report.
- Stop only processes you started, by process id.
- Do not rerun the real 5.1 experiment or build a 5.1 source mode unless the owner asks.
- Audio callbacks, Rust or Swift: no allocation, no locks, no logging, no Objective-C messaging.
- No gain may exceed 1.0 except the final soft clip's input. Balance loudness by cutting, never boosting.
- No third-party code in the engine or the app.
- A deliberate shortcut gets a comment `// lean: <limit>; <when to upgrade>`.
- Smallest change that fully solves the task. No options or abstractions nobody asked for.
- End commit messages with your own `Co-Authored-By:` line (model name and vendor no-reply address).

## How work is run here

One builder per task, an independent review after each, fix rounds until approved. A coordinator on the strongest
model plans and rules; builders and reviewers run on cheaper models as the plan's table says. Every decision is
written to the ledger as `Ruling: <what> — <why> — <cost if wrong>`. Minor findings are logged as
`minor (deferred)` and triaged by the final whole-project review.

Steps marked 👂 or 👀 in the plan need the owner at the Mac. Agents never mark them passed.

## Talking to the owner

Short sentences, plain words, the point first. No jargon without a few words of explanation.
