## What changed

<!-- One or two sentences. Link the issue it closes, if any: Closes #123 -->

## Why

<!-- The problem it solves. For a model or prompt change, the command that failed before. -->

## How it was checked

<!-- swift test, a vector sim scenario, a live run (which app, which mode). -->

## Checklist

- [ ] `swift build` and `swift test` pass.
- [ ] New behaviour has a test, or a scenario in `sim/` when it depends on the model.
- [ ] Anything that can send, pay, delete or sign out goes through the safety gate in Full access and Safe mode.
- [ ] No personal data in code, fixtures, screenshots or logs.
- [ ] `CHANGELOG.md` has a line under "Unreleased" for user-visible changes.
- [ ] Docs (README or wiki) are updated if a command, setting or permission changed.
