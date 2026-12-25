# Changelog

All notable changes to Lara are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Fixed

- When typed text cannot be confirmed on screen, the command now ends with "I typed X but couldn't confirm it
  appeared". It is not reported as done, and the text is not typed a second time.

## [0.1.0] - 2026-12-21

First public release.

### Voice and command loop

- Push-to-talk on right Option (`VECTOR_PTT_KEY` to change it), with on-device speech recognition by Parakeet TDT
  0.6B v3 through FluidAudio and Core ML. Spoken numbers, times and punctuation are normalised.
- Local model through a supervised `llama-server` on `127.0.0.1:8791`: Qwen3.6-35B-A3B (full tier) or Qwen3.5-4B
  (lite tier), with automatic restart and adoption of an already-running server.
- Command loop: read the screen, choose one action, check, continue; up to 8 steps and 60 seconds per command.
  Replies are bound to Lara's actions by a GBNF grammar.
- Prompt-cache layout: a fixed prefix and an append-only log, the screen sent once and then as deltas, and a reset
  near the end of the 16,384-token context that keeps the command.
- Actions that check their own outcome can be marked final and end the command without another model call.
- Stop, pause and resume for a running command, from the menu, the CLI and double-Esc.

### Screen and grounding

- Accessibility reader that turns the window in front into a compact list of controls with numeric refs, followed by
  deltas; scroll markers, menu detection, and a cap of 2,000 refs.
- A newly fronted app is sent in two parts, so a command after an app switch waits at most about half a second.
- Fallbacks when the accessibility tree is thin: on-device text recognition, then vision grounding with the full
  model's projector. Electron apps get a longer wait and enhanced accessibility.
- Lara never reads or acts on its own windows.

### Apps and executors

- UI executor: press, set value, type (one key event per character in terminals and Electron, paste for longer
  text), key combos, scroll, menus by path, with a check of the element under each click.
- Calendar through EventKit: show a day, read, add, edit, move and delete events, with an undo log.
- Mail: compose, reply, add text, attach and save drafts; sending only in Full access, after confirmation, and only
  the draft Lara wrote in this session.
- Music and Spotify on the web: play playlists and songs by name, pause, skip, Liked Songs.
- Files and folders: create, read, write, rename, move, copy, trash, reveal, open, list, find and replace text, with
  the folder of the front Finder or editor window as "here".
- Safari and Chrome: page actions (click, type, select, scroll, find, read), back, forward, reload and tabs, through
  JavaScript from Apple Events.
- Screenshots and screen recordings; quit that waits for the app to close and leaves unsaved-changes questions to you.

### Safety

- Two modes: Full access (the default) and Safe mode, switched from the menu or with `vector mode`.
- Intent check in Full access: send, pay, delete and sign-out actions run only when the command asks for that kind;
  text on screen never counts as an instruction; dangerous URL schemes and prompt-like link text are refused.
- Paying and deleting always ask first, even when the command asked; sending email always asks.
- Safe mode is block-only: an app allowlist, read-only web pages, drafts instead of sent mail, and no confirmations.
- Double-Esc stops a command at once; keyboard or mouse input pauses it; password fields are never typed into.
- Every guard decision is logged to `logs/guard.jsonl`.

### App and tools

- Menu-bar app (Lara) with a HUD, a permissions window with one-click setup, model choice, Full access / Safe mode
  toggle and logs.
- `vector` CLI: `run`, `listen`, `screen`, `daemon`, `status`, `cancel`, `pause`, `resume`, `stop`, `serve`, `setup`,
  `mode`, `test` and `sim`.
- `vector sim`: 87 scripted scenarios (YouTube, Chrome, VS Code, Finder, everyday commands) run through the real loop
  and model with a recording executor.
- Exit-test suites (`vector test`) for typed commands, app switching, multi-step tasks, audio, the guard, no-match,
  stop and offline runs.
- `scripts/download_models.sh` with pinned SHA-256 checks; `scripts/build_app.sh` that signs with a stable identity.

[Unreleased]: https://github.com/jvermaa/Lara/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/jvermaa/Lara/releases/tag/v0.1.0
