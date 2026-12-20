<p align="center">
  <img src="Resources/LaraLogo.png" alt="Lara: local agent that reads and acts" width="360">
</p>

<p align="center"><img src="Resources/architecture.svg" alt="How Lara works: Listen, See, Think with a local model, Check, Act, Reply, all on your Mac" width="900"></p>

<h1 align="center">Lara</h1>

<p align="center">
  <strong>Speak to your Mac. Lara reads your screen and does the task for you.</strong>
</p>

<p align="center">
  <a href="https://youtu.be/LNCDzzvKdH8"><img src="Resources/demo-thumb.jpg" alt="Watch the 2-minute demo of Lara on YouTube" width="720"></a>
  <br>
  <a href="https://youtu.be/LNCDzzvKdH8"><strong>▶ Watch the 2-minute demo on YouTube</strong></a>
</p>

<p align="center">
  <a href="https://github.com/jvermaa/Lara/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/jvermaa/Lara/actions/workflows/ci.yml/badge.svg"></a>
  <img alt="macOS 15+" src="https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white">
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-required-555555">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white">
  <a href="LICENSE"><img alt="Licence: MIT" src="https://img.shields.io/badge/licence-MIT-blue"></a>
  <img alt="100% on-device" src="https://img.shields.io/badge/100%25-on--device-2ea44f">
</p>

<!-- demo.gif goes here -->

## What it does

Hold **Right Option**, speak, release:

- "Open YouTube and play the first video"
- "Pause the video"
- "What is on my calendar today?"
- "Open the terminal in VS Code"
- "Make a folder named Tax 2026 on the Desktop"

**100% on your Mac: no cloud, no account.** No API key and no telemetry.

## Quick start

**Requirements:** Apple Silicon, macOS 15+, 32 GB RAM (full model), about 30 GB free disk, Xcode command line tools (Swift 6) and CMake.

1. Get the code. Lara must be in a folder named `app/`, with llama.cpp in `vendor/`:
   ```sh
   mkdir lara && cd lara
   git clone https://github.com/jvermaa/Lara.git app
   git clone https://github.com/ggml-org/llama.cpp vendor/llama.cpp
   ```
2. Build `llama-server` with Metal:
   ```sh
   cmake -S vendor/llama.cpp -B vendor/llama.cpp/build -DCMAKE_BUILD_TYPE=Release -DGGML_METAL=ON
   cmake --build vendor/llama.cpp/build --config Release --target llama-server -j
   ```
3. Download the models (about 25 GB, or 2.7 GB with `--lite`):
   ```sh
   cd app
   scripts/download_models.sh
   ```
4. Build and open the app:
   ```sh
   scripts/build_app.sh
   open build/Vector.app
   ```
5. Click **Run setup** and grant each permission. Then hold **Right Option** and speak.

All steps and the lite option: [Installation](https://github.com/jvermaa/Lara/wiki/Installation).

## How it works

See the diagram at the top, and [Architecture](https://github.com/jvermaa/Lara/wiki/Architecture).

## Safety

- **Only your command** can cause a send, a payment or a delete. Text on the screen is never an instruction.
- **Payments, deletes and email sends always ask first.**
- **Password fields:** Lara never types into them.
- **Safe mode** only blocks: some apps, read-only web pages, mail as a draft. **Full access** is the default.
- **Stop:** press **Esc** two times.

Switch modes in the menu or with `vector mode owner|safe`. Rules: [Safety Model](https://github.com/jvermaa/Lara/wiki/Safety-Model).

## Known limitations

- Version 0.1.0, tested on one Mac only (M1 Pro, 32 GB, macOS 27.2) and synthesized speech only.
- In Full access, a Send button in a chat app (not Mail) does not ask first when your command says "send".
- The model server on `127.0.0.1:8791` has no API key. Other programs on your Mac can use it.
- Logs in `app/logs/` can contain your commands and screen text.
- No notarized download. You build and sign the app.

## Wiki

[Permissions](https://github.com/jvermaa/Lara/wiki/Permissions) · [Models](https://github.com/jvermaa/Lara/wiki/Models) · [Configuration](https://github.com/jvermaa/Lara/wiki/Configuration) · [CLI](https://github.com/jvermaa/Lara/wiki/CLI) · [Troubleshooting](https://github.com/jvermaa/Lara/wiki/Troubleshooting) · [FAQ](https://github.com/jvermaa/Lara/wiki/FAQ)

## Contributing

Bug reports, scenarios and fixes are welcome: [CONTRIBUTING.md](CONTRIBUTING.md). Report security problems privately: [SECURITY.md](SECURITY.md).

## License

Lara: [MIT](LICENSE). Models: Qwen by Alibaba Cloud (Apache-2.0), llama.cpp (MIT), [Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) by NVIDIA (CC-BY-4.0) and FluidAudio (Apache-2.0).
