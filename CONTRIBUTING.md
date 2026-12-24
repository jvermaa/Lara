# Contributing to Lara

Thanks for helping. Lara controls a real computer, so changes are judged first on whether they keep the owner in
control, and second on speed and reach.

## Ground rules

- Be kind. This project follows the [Code of Conduct](CODE_OF_CONDUCT.md).
- Report security problems privately: see [SECURITY.md](SECURITY.md).
- Open an issue before a large change, so we can agree on the approach first.
- Never commit real personal data: screen dumps, recorded cases, calendar entries, mail, contacts, logs or audio of a
  real person. Use the synthetic fixtures in `TestData/`, `TestPages/` and `sim/`, with addresses at `example.com` or
  `example.invalid`.

## Development setup

1. An Apple silicon Mac on macOS 15 or later, the Xcode command line tools with Swift 6, and CMake.
2. Lay out the checkout as Lara expects (the code looks for an `app/` folder with `vendor/` beside it):

   ```sh
   mkdir lara && cd lara
   git clone https://github.com/<you>/<fork>.git app
   git clone https://github.com/ggml-org/llama.cpp vendor/llama.cpp
   cmake -S vendor/llama.cpp -B vendor/llama.cpp/build -DCMAKE_BUILD_TYPE=Release -DGGML_METAL=ON
   cmake --build vendor/llama.cpp/build --config Release --target llama-server -j
   ```

3. Models are needed only for live runs and `vector sim`: `scripts/download_models.sh` (add `--lite` for the 4B model
   only).

The wiki's Installation page covers every step in detail.

## Build

```sh
cd app
swift build                    # library, the vector CLI and the VectorApp executable
scripts/build_app.sh           # bundles and signs build/Vector.app (CONFIG=release for a release build)
```

`build_app.sh` signs with `$SIGN_IDENTITY`, else the first line of `scripts/signing-identity.local` (git-ignored),
else your first "Apple Development" identity, else ad hoc. Use the same identity every time: macOS keys the privacy
grants to the bundle id and the signing identity, so an ad hoc build asks for permissions again after each rebuild.

## Tests

There are two kinds, and only the first runs in CI.

- **End-to-end tests** (`Tests/VectorTests`) give the real assistant a command and check only what it ended up doing:
  files, what reached a stand-in Mac, mail sent or not, whether it counts as done, and the reply. The model, screen,
  calendar, mail, music and browser are stand-ins (`TestKit.swift`), so they need no screen, microphone or model. Keep
  the suite at 100 tests or fewer, and do not assert internal calls or log text.
- **Scenarios** (`vector sim`) run spoken commands through the real command loop and the real model against scripted
  screens in `sim/*.json`. A recording executor stands in for the Mac, so nothing on it is touched. They need the model
  server.

`scripts/listen.sh` tries push-to-talk by hand with the real microphone, hotkey and speech model.

```sh
swift test                                   # end-to-end tests
.build/debug/vector sim                      # every scenario in sim/
.build/debug/vector sim sim/finder.json --only "rename"
.build/debug/vector test guard nomatch       # exit-test suites; results in logs/tests/
```

A test run always uses Safe mode: `vector test`, XCTest, `VECTOR_TEST=1` or `VECTOR_LIVE=1` switch Full access off for
that process.

### Adding a scenario

Each file holds a `scenarios` list. Every entry has a `name`, the spoken `command`, the `screen` as the model would see
it, the `after` screens, and `expect`: the `actions` it must take, the actions it must `never` take, and checks such as
`spoken`, `completed` and `maxSteps`. Copy a nearby entry and change it. A good scenario is a real command that fails today, written with made-up names.

## Code conventions

These are the conventions the code already follows.

- **Module boundaries.** Each workstream module (`VectorModel`, `VectorScreen`, `VectorActions`, `VectorApps`,
  `VectorSafety`, `VectorVoice`, `VectorBrowser`, `VectorGrounding`, `VectorOverlay`) depends only on `VectorCore`.
  `VectorKit` wires them together, except `VectorOverlay`, which only the menu bar app links. `VectorHarness` (exit-test
  suites, sim, fixtures) sits on `VectorKit` and is linked by the `vector` tool, never by the app. Change
  `VectorCore` with care, since every module sees it.
- **Swift 5 language mode** on every target (tools version 6.0). No new package dependencies without discussion; the
  core builds with networking off.
- **Plain words.** Result messages, replies and log lines are short, specific sentences a person can act on, such as
  "Spotify: refused to open … (only https://open.spotify.com)".
- **Comments explain why.** Use `///` doc comments for behaviour and the reason behind it, not to restate the code.
- **Safety first.** Any new action that sends, pays, deletes, signs out or reaches outside the front app needs a rule
  in `VectorSafety` and a test in `Tests/VectorTests/SafetyTests.swift`. Safe mode stays block-only.
- **Configuration** is read from `VECTOR_*` environment variables in `VectorCore/Config.swift` and documented in the
  wiki's Configuration page.
- **Decisions** go in `DECISIONS.md`, one line each, with the reason.
- Lines stay readable; most are under 120 characters.

## Commits

Write the subject as the area, a colon, and what changed in plain words. Add the reason when it is not obvious.

```
Browser: a slow first tab query is asked once more with a longer limit before "has no window open"
Safety: pay and delete ask first in Full access, even when the command says to
```

Keep each commit to one change. Stage exact paths (`git add <paths>`) rather than `git add -A`, so ignored private
folders stay out by habit.

## Pull request checklist

- [ ] `swift build` and `swift test` pass.
- [ ] New behaviour has a test, or a scenario in `sim/` when it depends on the model.
- [ ] Any new action or app is covered by the safety gate in both Full access and Safe mode.
- [ ] No personal data in code, fixtures, screenshots or logs.
- [ ] User-visible changes are noted in `CHANGELOG.md` under "Unreleased".
- [ ] The wiki or README is updated if a command, setting or permission changed.
