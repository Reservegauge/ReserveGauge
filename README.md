<p align="center">
  <img src="assets/readme/icon.png" width="76" alt="">
</p>

<h1 align="center">ReserveGauge</h1>

<p align="center">
  See how much AI coding quota you have left, when it resets,<br>
  and whether your current pace will get you there.
</p>

<p align="center">
  <a href="https://github.com/Reservegauge/ReserveGauge/releases/latest"><strong>Download for macOS</strong></a>
  · <a href="https://reservegauge.com/download/windows"><strong>Download Windows preview</strong></a>
  · <a href="https://reservegauge.com">Website</a>
</p>

<p align="center">Free and open source. Uses the provider sign-ins already on your computer.</p>

## macOS menu bar

<p align="center">
  <img src="assets/readme/macos-dashboard.webp" width="430" alt="Mac dashboard with example Codex and Claude Code quota, reset countdowns and a forecast chart">
  <br><sub>Sample data in the Mac dashboard.</sub>
</p>

Choose providers separately for the menu bar and dashboard. The menu bar can show stacked provider logos and quota numbers, or stay icon-only. The popover shows quota, reset countdowns and forecast charts. The optional activity indicator shows when Codex or Claude Code is working. Remembered accounts show the last known reading and expected reset after sign-out.

macOS 13 Ventura or later, on Apple Silicon or Intel. Install the [signed and notarised DMG](https://github.com/Reservegauge/ReserveGauge/releases/latest) or use Homebrew.

```sh
brew install --cask reservegauge/tap/reservegauge
```

## Windows taskbar

<p align="center">
  <img src="assets/readme/windows.webp" width="430" alt="Windows dashboard in demo mode with running agents, quota cards, a forecast chart and readings in the taskbar">
  <br><sub>Demo mode on Windows: agents at work, quota cards, the forecast and the taskbar readings.</sub>
</p>

Click the taskbar readings to open the dashboard. The current preview includes a Smart forecast chart, what-if projections, trends and daily usage. It shows activity for Codex, Claude Code and Gemini via Antigravity, including Antigravity sessions in T3 Code. Alerts arrive as Windows notifications for usage, pace and resets, and demo mode lets you look around without signing in.

<p align="center">
  <img src="assets/readme/windows-settings.webp" width="700" alt="Windows Display settings with a live taskbar preview and size, spacing and position choices, beside the Alerts settings">
</p>

Choose which providers appear on the dashboard and the taskbar, and the readings' size, spacing and position, with a live preview. Auto picks the fullest size that fits beside your app icons.

<p align="center">
  <img src="assets/readme/windows-sizes.webp" width="460" alt="Taskbar readings in the Full, Short, Compact and Tiny sizes">
</p>

For Windows 11 x64. [Download the ZIP](https://reservegauge.com/download/windows), extract it and open `ReserveGauge.exe`. This preview is unsigned, so SmartScreen may warn on first run. With Node.js 18 or later, you can also use the npm installer.

```powershell
npx -y reservegauge --start
```

[Windows setup and preview limits](windows/README.md)

## Supported providers

| Provider | macOS | Windows preview |
| --- | :---: | :---: |
| OpenAI Codex | ✓ | ✓ |
| Claude Code | ✓ | ✓ |
| Grok | ✓ | ✓ |
| Google Antigravity | ✓ | ✓ |
| GitHub Copilot | ✓ | |

The windows and readings available depend on your provider and plan. Forecasts use local usage history to estimate what will be left at reset. When the forecast projects that you’ll run out early, it shows the estimated run-out time.

## Build the Mac app

For a tagged build, pick the `-source` tag for the [Mac release](https://github.com/Reservegauge/ReserveGauge/releases/latest), such as [v1.0.138-source](https://github.com/Reservegauge/ReserveGauge/tree/v1.0.138-source). The build script creates a separate local app.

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

See [Build for Windows](windows/README.md#build) for the .NET source and tests.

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
