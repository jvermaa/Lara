<p align="center">
  <img src="Resources/LaraLogo.png" alt="Lara: local agent that reads and acts" width="360">
</p>

<h1 align="center">Lara</h1>

<p align="center">
  <strong>A voice assistant for macOS that reads your screen and acts on it, entirely on your Mac.</strong>
</p>

<p align="center">
  <a href="https://github.com/jvermaa/Lara/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/jvermaa/Lara/actions/workflows/ci.yml/badge.svg"></a>
  <img alt="macOS 15+" src="https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white">
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-required-555555">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white">
  <a href="LICENSE"><img alt="Licence: MIT" src="https://img.shields.io/badge/licence-MIT-blue"></a>
  <img alt="100% on-device" src="https://img.shields.io/badge/100%25-on--device-2ea44f">
</p>

<!-- demo.gif
     Record 20 to 40 seconds: hold the key, speak, show the HUD and one or two commands finishing.
     Drag the GIF into any issue or PR comment on GitHub to get a hosted URL, then replace this comment with:
     <p align="center"><img src="https://github.com/user-attachments/assets/..." alt="Lara opening Safari and searching by voice" width="720"></p>
-->

Lara (Local Agent, Reads & Acts) lives in your menu bar. Hold a key, say what you want, and a local language model
reads the window in front of you through the accessibility tree, then clicks, types, or calls the app's own scripting
interface to get it done. Speech recognition, the model and screen reading all run on your Mac. There is no account,
no API key and no cloud service.

> **Status: 0.1.0, early.** Built and measured on one Mac (M1 Pro, 32 GB). Read
> [Known limitations](#known-limitations) before you rely on it.

## Features

- **Push-to-talk.** Hold right Option, speak, release. NVIDIA's Parakeet model transcribes on device through Core ML.
- **Reads what you see.** The window in front becomes a compact list of controls, kept current with small deltas. When
  an app exposes little to accessibility, Lara falls back to on-device text recognition and, with the full model, to
  vision grounding.
- **Acts the way you would.** It presses, types, scrolls, sends key combos and picks menu items by path, and checks the
  screen after each step.
- **Uses app interfaces where they exist.** Calendar (EventKit), Mail drafts, Music and Spotify, Finder and files,
  Safari and Chrome pages, screenshots and screen recordings.
- **Quick on a warm session.** A fixed prompt prefix and an append-only log keep llama.cpp's prompt cache hot. On the
  test Mac, 20 typed one-step commands reached their action with a median of 623 ms.
- **Guarded.** Paying and deleting always ask first, sending email always asks, and text on a web page never counts as
  an instruction. See [Safety](#safety).

### Things you can say

| Area | Examples |
| --- | --- |
| Apps | "Open Safari." · "Open Notes and then make a new note." · "Open TextEdit and type hello world." · "Quit Chrome." |
| Web | "Go to wikipedia." · "Search for best hiking boots." · "Click the second result." · "Switch to the Gmail tab." · "What's this page about?" |
| Calendar | "What's on my calendar today?" · "What do I have tomorrow?" · "Add an event called Review notes tomorrow at 3 PM." |
| Mail | "Write an email to sam@example.com saying I'll be late, and save it as a draft." |
| Music | "Play my workout playlist." · "Pause the music." · "Skip this song." · "Play Blinding Lights." |
| Files | "Open my downloads folder." · "What's in my downloads?" · "Make a new folder called Tax 2026 here." · "Rename draft.txt to final.txt." |
| Code editors | "Open the terminal and then type swift build." · "What's on line 7 of main.swift?" · "Press command shift B." |
| Video | "Play the third video on the screen." · "Like this video." · "Mute it." · "Make it full screen." |

These come from the prompt's examples and the scenario files in [`sim/`](sim). How well they work on your Mac depends on
your apps and what is on screen.

## Quick start

You need an Apple silicon Mac with 32 GB of memory for the full model, the Xcode command line tools (Swift 6), CMake,
and about 30 GB of free disk. The [Installation](https://github.com/jvermaa/Lara/wiki/Installation) page has every
detail and the lite option for smaller Macs.

```sh
# 1. Lara expects its checkout in a folder named app/, with llama.cpp beside it in vendor/.
mkdir lara && cd lara
git clone https://github.com/jvermaa/Lara.git app
git clone https://github.com/ggml-org/llama.cpp vendor/llama.cpp

# 2. Build llama-server with Metal.
cmake -S vendor/llama.cpp -B vendor/llama.cpp/build -DCMAKE_BUILD_TYPE=Release -DGGML_METAL=ON
cmake --build vendor/llama.cpp/build --config Release --target llama-server -j

# 3. Download and verify both models: about 25 GB (--lite: the 4B model only, about 2.7 GB).
#    The speech model (about 460 MB) downloads on first launch.
cd app
scripts/download_models.sh

# 4. Build the menu-bar app and open it.
scripts/build_app.sh
open build/Vector.app
```

On first launch Lara opens a permissions window. Click **Run setup** and grant what it asks for: Accessibility, Input
Monitoring, Screen Recording, Microphone, Calendars and Automation. [Permissions](https://github.com/jvermaa/Lara/wiki/Permissions)
explains why it needs each one. Then hold right Option and talk.

You can also use the command line: `swift build`, then `.build/debug/vector run "open Safari"`. See
[CLI](https://github.com/jvermaa/Lara/wiki/CLI).

## How it works

```mermaid
flowchart LR
    key([Hold right Option]) --> asr[Parakeet<br/>speech to text]
    asr --> read
    subgraph loop [Command loop, up to 8 steps]
        direction TB
        read[Read the screen<br/>control list, then deltas] --> model[Qwen on llama-server<br/>127.0.0.1, grammar-bound JSON]
        model --> gate{Safety gate}
        gate -- allow --> act[Executors<br/>UI, apps, browser, files]
        gate -- ask --> you([You confirm])
        you -- yes --> act
        act --> check[Check the result]
        check --> read
    end
    gate -- block --> reply([Reply on the HUD<br/>or spoken])
    check -- done --> reply
```

Each command is a short loop: read the screen, ask the model for one action, pass it through the safety gate, run it,
then check what changed. A GBNF grammar limits the model's reply to Lara's own actions. Actions that check their own
outcome, such as opening an app or a file, a calendar change or a mail draft, can finish the command without another
model call. [Architecture](https://github.com/jvermaa/Lara/wiki/Architecture) covers the modules, the prompt-cache layout
and the executors.

## Safety

Lara drives your real computer, so it has two modes. Switch them from the menu or with `vector mode owner|safe`.

- **Full access** (the default) acts for you, within these rules:
  - It sends, pays, deletes or signs out only when the words of your own command ask for that kind of action. Text on
    the screen never counts as an instruction.
  - Paying or ordering and deleting always ask you first, even when your command said to do it. Sending an email
    always asks.
  - It never types into password fields. It never opens `javascript:`, `data:` or `file:` URLs or URLs that carry a
    user name or password, and it never presses a link whose text imitates a chat prompt.
- **Safe mode** only blocks. Lara works in a short list of apps, reads real web pages without acting on them, saves
  mail as a draft instead of sending it, and refuses anything that would need your confirmation.

**Press Esc twice** to stop a command at once. If you use the keyboard or mouse while Lara is acting, it pauses. On the
command line, every confirmation is answered no. [Safety Model](https://github.com/jvermaa/Lara/wiki/Safety-Model) has
the full rules and their limits.

## Privacy

- The model runs in `llama-server`, bound to `127.0.0.1`. Speech recognition runs on device through Core ML. Screen
  reading uses the macOS accessibility API and on-device text recognition.
- Lara sends no telemetry and has no account. It downloads the models from Hugging Face once, and otherwise goes online
  only for the web pages you ask it to open. Apps it drives, such as Mail or Safari, keep their own network behaviour.
- Logs stay on your Mac in `app/logs/`. They can contain your commands and text from your screen.

## Known limitations

- Tested on one Mac: M1 Pro, 32 GB, macOS 27.2. The package targets macOS 15 and later, but no earlier version has been
  tested.
- The full model needs 32 GB of memory and leaves about 12% free while loaded. The lite 4B tier has not been measured.
- Speech recognition has been measured only on synthesized speech, not on real voices.
- The model gets some commands wrong, for example "open the Format menu" in TextEdit, and a call button for the wrong
  person in a chat app.
- In Full access, a Send button in a chat app (anything other than Mail) is pressed without a second question when your
  command asked to send.
- The model server on `127.0.0.1:8791` has no API key, so other programs on your Mac can use it while it runs.
- The checkout must sit in a folder named `app/` with llama.cpp at `../vendor/llama.cpp`, unless you set the paths in
  [Configuration](https://github.com/jvermaa/Lara/wiki/Configuration).
- There is no notarized download yet. You build the app yourself and sign it with your own identity or ad hoc.

More in [Troubleshooting](https://github.com/jvermaa/Lara/wiki/Troubleshooting) and the
[FAQ](https://github.com/jvermaa/Lara/wiki/FAQ).

## Roadmap

- A signed, notarized download with llama-server inside the app bundle.
- Model download from the app on first run.
- Measurements on more Macs, more macOS versions, and real voices.
- An access key or random port for the local model server.
- A setting to confirm sends in chat apps.

## Contributing

Bug reports, scenario files and fixes are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md). Report security
issues privately as described in [SECURITY.md](SECURITY.md).

## Acknowledgements

Lara is built on these projects. Their licences apply to the files you download.

- [Qwen](https://github.com/QwenLM) by the Qwen team at Alibaba Cloud: Qwen3.6-35B-A3B and Qwen3.5-4B, Apache-2.0.
  GGUF files by [lmstudio-community](https://huggingface.co/lmstudio-community).
- [llama.cpp](https://github.com/ggml-org/llama.cpp) by the ggml authors, MIT.
- [Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) by NVIDIA, licensed under CC-BY-4.0. Lara
  uses the Core ML conversion
  [FluidInference/parakeet-tdt-0.6b-v3-coreml](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml).
- [FluidAudio](https://github.com/FluidInference/FluidAudio) by FluidInference, Apache-2.0.

## Licence

Lara's source code is released under the [MIT licence](LICENSE). The models are not part of this repository and carry
their own licences, listed above.
