# ReserveGauge

ReserveGauge is a free macOS menu-bar app for tracking AI coding quotas. It shows usage, reset times and forecasts for supported accounts. It reads Codex, Claude Code, Grok, GitHub Copilot and Google Antigravity. Antigravity shows quota by model group.

![ReserveGauge menu-bar forecast](https://reservegauge.com/assets/shots/popover-demo.webp)

## Install

[Download the notarised DMG](https://github.com/Reservegauge/ReserveGauge/releases/latest) or install with Homebrew.

```sh
brew install --cask Reservegauge/tap/reservegauge
```

The official app supports macOS 13 Ventura or later on Apple Silicon and Intel.

## Windows (preview)

An early Windows 11 version shows what is left of your Codex, Claude Code, Grok and Google Antigravity quota in the taskbar. [Download the preview](https://github.com/Reservegauge/ReserveGauge/releases/tag/windows-v0.1.7-preview.1), unzip it and run `ReserveGauge.exe`. It is not code-signed yet, so Windows SmartScreen will warn before the first run. See [windows/README.md](windows/README.md) for setup, limits and how to build it.

## Build from source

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

## Privacy and contributions

Usage history stays on your Mac. The collectors send provider credentials to the service they belong to. The [privacy policy](https://reservegauge.com/privacy) describes the official app and website.

Report bugs and propose changes through [GitHub Issues](https://github.com/Reservegauge/ReserveGauge/issues). Include the app version, macOS version and provider, with account details and credentials removed. For security reports, see [SECURITY.md](SECURITY.md).

## Licence

The source is available under [Apache-2.0](LICENSE). See [NOTICE](NOTICE) and the [Sparkle licence and third-party notices](LICENSES/Sparkle.txt).
