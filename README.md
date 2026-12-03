<p align="center">
  <img src="https://reservegauge.com/assets/icon-256.png" width="96" alt="">
</p>

<h1 align="center">ReserveGauge</h1>

<p align="center">
  See how much of your AI coding limits is left, when they reset,<br>
  and whether your current pace will get you there.
</p>

<p align="center">
  <a href="https://reservegauge.com">Website</a> ·
  <a href="https://github.com/Reservegauge/ReserveGauge/releases/latest">Download for Mac</a> ·
  <a href="https://github.com/Reservegauge/ReserveGauge/releases/tag/windows-v0.1.8-preview.1">Windows preview</a>
</p>

<p align="center">
  <img src="https://reservegauge.com/assets/shots/popover-demo.webp" width="245" alt="ReserveGauge on macOS showing Codex and Claude Code quota left, reset times and forecasts">
  &nbsp;
  <img src="assets/readme/windows.webp" width="399" alt="ReserveGauge on Windows showing its dashboard above the taskbar readings">
</p>

<p align="center"><sub>Mac and Windows, with example data.</sub></p>

ReserveGauge is free. It sits in the macOS menu bar or the Windows taskbar and reads your quota using the sign-ins already on your computer.

| Provider | macOS | Windows preview |
|---|:---:|:---:|
| Codex | ✓ | ✓ |
| Claude Code | ✓ | ✓ |
| Grok | ✓ | ✓ |
| Google Antigravity | ✓ | ✓ |
| GitHub Copilot | ✓ | |

## Install on macOS

[Download the notarised DMG](https://github.com/Reservegauge/ReserveGauge/releases/latest), or use Homebrew:

```sh
brew install --cask Reservegauge/tap/reservegauge
```

You need macOS 13 Ventura or later, on Apple Silicon or Intel.

## Install on Windows

![Windows taskbar readings for four providers](assets/readme/windows-strip.png)

With Node.js 18 or later:

```powershell
npx -y reservegauge --start
```

Or [download the preview](https://github.com/Reservegauge/ReserveGauge/releases/tag/windows-v0.1.8-preview.1), unzip it and run `ReserveGauge.exe`. It is built for Windows 11 and is not code-signed yet, so SmartScreen will warn you before the first run.

The taskbar readings stay clear of your app icons. You can choose their size, spacing and position, or drag them along the taskbar. [windows/README.md](windows/README.md) covers setup, limits and building it yourself.

## Build the Mac app

The [v1.0.133 source snapshot](https://github.com/Reservegauge/ReserveGauge/tree/v1.0.133-source) matches the app changes in the [signed release](https://github.com/Reservegauge/ReserveGauge/releases/tag/v1.0.133). The public build script creates a separate local app.

Use macOS with Xcode 26 or later selected in `xcode-select`. SwiftPM uses the Sparkle version pinned in `Package.resolved`.

```sh
git clone https://github.com/Reservegauge/ReserveGauge.git
cd ReserveGauge
./build-app.sh
open 'build/ReserveGauge Source.app'
```

For a demo window with sample quota, run:

```sh
open -n 'build/ReserveGauge Source.app' --args --preview --demo
```

The local app uses ad-hoc signing and keeps its settings and history in `~/Library/Application Support/ReserveGauge Source`. It reads live quotas through your existing provider sign-ins. Local builds have no update feed or official first-use counters, and leave the provider hooks and global shortcut to the official app.

## Tests

The following checks use synthetic data. Install Python 3 for the transport and storage checks.

```sh
bash Tools/test-core.sh
bash Tools/test-codex-transport.sh
bash Tools/test-claude-readonly-auth.sh
bash Tools/test-storage-locks.sh
```

## Privacy

Your usage history stays on your computer. Each provider's sign-in is sent only to that provider. The [privacy policy](https://reservegauge.com/privacy) covers the official app and website.

## Bugs and changes

Open a [GitHub issue](https://github.com/Reservegauge/ReserveGauge/issues) with the app version, your operating system and the provider. Remove account details and credentials first. For security reports, see [SECURITY.md](SECURITY.md).

## Licence

The source is available under [Apache-2.0](LICENSE). See [NOTICE](NOTICE) and the [Sparkle licence and third-party notices](LICENSES/Sparkle.txt). Provider names and logos are trademarks of their owners. They identify each service, and ReserveGauge is not affiliated with those companies.
