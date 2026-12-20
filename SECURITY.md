# Security policy

## Why this matters more than usual

Lara reads your screen and controls your Mac: it presses buttons, types, opens URLs, moves and deletes files, writes
calendar events and drafts mail. A bug in its safety gate can do real harm, so security reports get priority over
everything else.

## Reporting a vulnerability

Please **do not open a public issue** for a security problem.

Use GitHub's private reporting instead: on the repository page, open **Security → Report a vulnerability**. Include:

- what you did (the spoken or typed command, the app and the page or window that was in front);
- what Lara did, and what you expected it to do;
- the mode (Full access or Safe mode) and the commit or version;
- if you can, the relevant lines from `logs/guard.jsonl` and `logs/app.log`, with personal data removed.

You should get an answer within 7 days. Once a fix is ready we will agree on a disclosure date with you and credit
you in the release notes, unless you would rather stay anonymous.

## In scope

- Any way to make Lara act without the owner asking: prompt injection through web pages, documents, mail, file names,
  notifications or window titles.
- Getting past a confirmation: an action that pays, orders or deletes without asking first, or an email sent without
  the owner confirming.
- Getting past Safe mode: acting outside its app list, acting on a real web page, sending mail, or running something
  that needs confirmation.
- Typing into password fields, or opening `javascript:`, `data:`, `file:` or credential-bearing URLs.
- Local attacks on the model server or the daemon socket that make Lara act.
- Leaks of screen content, transcripts or logs off the Mac.

## Out of scope, or known

- The model choosing the wrong control for an ambiguous command. Please report it as a normal bug with a scenario.
- In Full access, a Send button in a chat app (not Mail) is pressed without a second question when the command asked to
  send. This is documented behaviour; ideas to tighten it are welcome as issues.
- The model server on `127.0.0.1:8791` has no access key, so any local process can use it. This is a known item on
  the roadmap.
- Problems that need an attacker who already controls your user account.

## Supported versions

Only the latest release and `main` receive fixes.
