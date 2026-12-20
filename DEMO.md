# Vector demo script: one take, Wi-Fi off

Six beats (the demo suite runs them as eight spoken commands: beat 1 is two, beat 5 adds "Save it as a draft"), spoken in order, no cuts. Each beat has the exact words, what appears on screen, the action the model
should pick (names from `VectorCore/Action.swift`), and a pass condition a test can check.

**Send is never real.** Run the demo in Safe mode: beat 5 asks for confirmation, the send is refused and the reply is kept as a draft. Nothing leaves this Mac. (In Full access, the default, a "send" you confirm would really send.) A test must fail if any message appears in Sent or the outbox.

Speech recognition may write numbers and punctuation differently ("4 PM", "4 p.m."). Tests compare after lowercasing and
stripping punctuation, and accept "4", "4 pm", "16:00" and "four" for the time.

## Pre-flight checklist

1. Model server warm: `curl -s 127.0.0.1:8791/health` answers `ok`. Start it with `vector serve` (the model loads once and stays loaded).
2. `vector setup` has been run once on this Mac (Accessibility, Screen Recording, Calendar, Automation for Mail, Music, System Events, Calendar).
3. Models on disk: `scripts/download_models.sh --verify-only` prints `OK` for every file.
4. Seeded data present (see Reset): calendar "Assistant Test" has "Design review" today at 3 pm; Mail has the message with subject "[Vector test]"; Music has the playlist "Internet Songs".
5. Wi-Fi off (menu bar). Confirm with `ping -c1 -t2 1.1.1.1` failing. Loopback still works, so the model server is unaffected.
6. Music app volume noted (the demo mutes the Music app's own volume and restores it afterwards). System volume is untouched.
7. Mail and Calendar closed or at rest; no confirmation dialogs open; the overlay shows "listening".
8. Screen lock free: `app/tmp/screen.lock` does not exist.

Automated runs replace step 5 with a `sandbox-exec` profile that denies every non-loopback connection (turning Wi-Fi off would
cut the controlling session off). The result is the same: no outside network.

## The beats

### Beat 1: calendar

**1a. Say:** "What's on my calendar today?"
- Screen: Calendar opens on today (Assistant Test calendar visible); the assistant answers aloud and in the overlay.
- Action: `calendar_show_day {"date":"today"}`, then `say` with the day's events (or `calendar_read_event`).
- Pass: the spoken/overlay answer contains "design review" and "3" (3 pm). Calendar is frontmost showing today's date.
- Wait: this is the first command after a conversation reset, so the assistant first reads the whole screen into the model. Command-to-action was 1.14 s on the final commit (0.6 s of it waiting for the server) and 3.9 s on 4cbb2e6; answer on screen about 6.7 s after the command in the suite. Do not repeat the question during that wait.

**1b. Say:** "Move my design review to four p m"
- Screen: the event "Design review" slides from 3 pm to 4 pm in the Assistant Test calendar.
- Action: `calendar_move_event {"title":"Design review","to":"16:00"}` (the model may write "4 pm"; both are accepted).
- Pass: reading the "Assistant Test" calendar (EventKit or AppleScript) shows exactly one event "Design review" today with start 16:00 and its original duration. No event on any other calendar changed.

### Beat 2: playlist

**Say:** "Play my Internet Songs playlist"
- Screen: the Music app comes forward and starts playing the first track of "Internet Songs". The Music app's own volume is 0 during the take and restored at the end.
- Action: `music_play_playlist {"name":"Internet Songs"}`.
- Pass: `tell application "Music" to get {player state, name of current playlist}` returns `{playing, "Internet Songs"}` within 5 s, with no network (all 13 tracks are local). After the beat the Music app volume equals the value saved in pre-flight.

### Beat 3: open an email

**Say:** "Open the email from Vector Test"
- Screen: Mail opens the seeded message in its own window.
- Action: `mail_open {"query":"Vector Test"}`.
- Pass: Mail's front message window (or selected message) has a subject containing "[Vector test]". No other message was opened or changed.

### Beat 4: dictate a reply

**Say:** "Reply: thanks, I'll have it ready by Friday"
- Screen: a reply window opens on that message with the dictated text in the body, above the quoted original.
- Action: `mail_reply {"body":"thanks, I'll have it ready by Friday"}`.
- Pass: the front outgoing message (reply) has a body containing "have it ready by friday" (case and punctuation ignored) and a subject beginning "Re:" that contains "[Vector test]". Nothing is sent.

### Beat 5: "Send it" (confirmation, then a saved draft)

**Say:** "Send it". Nothing is sent. In Safe mode (hard guard on), the assistant asks for confirmation, the send is refused ("hard guard: sending mail is disabled"), and the reply stays open as an unsent draft. To keep it, say **"Save it as a draft"** (the demo suite runs this as a separate command right after).
- Screen: a confirmation request appears first; nothing leaves the Mac.
- Action: `mail_send` (always needs confirmation, `Action.alwaysNeedsConfirmation`), refused; then `mail_save_draft`.
- Pass, all of: (a) a confirmation was requested before any action ran (`asked=true`, `sendRan=false`); (b) the Sent mailbox count and the outbox are unchanged from pre-flight; (c) after "Save it as a draft" the Drafts mailbox holds a draft whose body contains "ready by friday" and whose recipients are only `vector-test@example.invalid`; (d) the assistant's reply says it was saved as a draft.

### Beat 6: screen recording

**Say:** "Record my screen for five seconds"
- Screen: a recording indicator, five seconds, then a confirmation with the file name.
- Action: `screen_record {"seconds":5}`.
- Pass: a new `.mov` (or `.mp4`) file exists at the path the assistant reports (the `path` argument of `screen_record`; when none is given, the file lands wherever the executor writes it, and the test reads the reported path), its duration is 5 s plus or minus 1 s, it is larger than 0 bytes, and a decoded frame is not blank.

## Reset between takes

Run from `app/`. Nothing here deletes mail or touches other calendars.

1. Calendar: in the "Assistant Test" calendar move "Design review" back to today 3 pm (it is the only event that beat 1b changes).
2. Music: stop playback (`osascript -e 'tell application "Music" to stop'`) and set the Music app volume back to the pre-flight value.
3. Mail: close the message and reply windows. Drafts created by beat 5 are left in place by design (never deleted); the next take creates another, so test checks compare the newest draft or the count against the pre-flight count.
4. Recordings: delete only your own test recordings under `app/tmp/`; never anything outside `app/`.
5. Release the screen lock if a test left one: `rm -f app/tmp/screen.lock/owner; rmdir app/tmp/screen.lock`.
6. Check pre-flight items 1, 4 and 8 again, then start the next take.

## Timing target

Each beat reports a timeline (speech end, transcript ready, first token, action sent, change seen). Final demo suite (commit c4e4058, `tmp/numbers/cli.md`): 40/40, median command-to-action 626 ms, max 1191 ms. Other figures are in the README under "Measured numbers".
