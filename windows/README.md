# ReserveGauge for Windows (preview)

A taskbar strip and dashboard showing how much Codex, Claude Code, Grok and Google
Antigravity quota is left, when each window resets, and whether your recent pace
will reach it.

This is an early preview for Windows 11 (x64). It has been used on one PC. The
download is not code-signed, so Windows SmartScreen will warn before first run.

## Run it

With Node.js 18 or later, `npx -y reservegauge --start` downloads, checks and starts it
([installer](npm/README.md)). Or:

Download `ReserveGauge-Windows-preview.zip`, unzip it and run `ReserveGauge.exe`.
Nothing else needs installing. Click the readings in the taskbar to open the
dashboard and click them again to close it. Right-click them for a menu. The
sliders button opens settings, including Start with Windows.

The readings show only providers that have given a reading, and never cover an
app icon. On Auto they sit beside the clock; if apps crowd that space they use
free space further left, in a smaller size if needed, and failing that sit just
above the taskbar. Settings offer four sizes (Full, Short, Compact, Tiny), three
spacings and a position (Auto, Left, Right, Above). You can also drag the
readings along the taskbar. Hover a small size for the window and reset time.

Each reading carries its provider's own mark. Those marks are trademarks of
OpenAI, Anthropic, xAI and Google, used only to say whose quota is shown; the
Apache licence does not cover them, and ReserveGauge is not affiliated with or
endorsed by those companies.

The dashboard is see-through on Windows 11 22H2 or later. Older builds, and PCs
with transparency effects switched off, show it solid.

## Connect providers

| Provider | What it needs |
|---|---|
| Codex | The Codex desktop app or CLI, signed in |
| Claude Code | The Claude Code command line, signed in once with `claude auth login`. After that you can work entirely in the Claude desktop app |
| Grok | `grok login --oauth` |
| Google Antigravity | Antigravity CLI 1.5.22 or later, signed in with `agy` |

## What it reads and sends

Each provider is read with the sign-in already on your PC. The Claude and Grok
tokens are sent only to that provider's own usage endpoint. Codex and Antigravity
are read through their own CLIs. Claude's sign-in lapses every few hours; when it
does, ReserveGauge asks Claude Code for its usage report in the background.
Renewal requires a successful zero-turn report and a current sign-in. Grok's
sign-in lapses too; ReserveGauge then asks the Grok CLI to list its models, which
renews it without a model request. Grok plans with weekly credits show a weekly
window.
**Settings → Check for updates** asks GitHub for the list of releases, only when you
press it, and opens the download page if there is a newer preview. It installs nothing.

ReserveGauge does not store or log credentials,
and has no analytics. Readings and settings stay in `%LOCALAPPDATA%\ReserveGauge`.

## Limits of the preview

- Forecasts are a straight line from recent use. The Mac app also learns your
  usual pattern, so expect Windows to look harsher after a busy few hours.
- The strip uses the primary, bottom taskbar only. It finds the app buttons through
  Windows accessibility; anything that does not report itself that way may not be
  avoided. It hides behind full-screen apps.
- No charts, alerts, spend tracking or running-agent list yet.

## Build

Needs the .NET 10 SDK.

```powershell
dotnet run --project windows/ReserveGauge.Tests
```

```powershell
.\windows\publish.ps1
```

The second command runs the checks and writes the download to `windows/dist/`.

If you configured the optional Claude status-line bridge yourself, update it to
the copy in this checkout before running it alongside this preview. The app
pauses compaction when the latest bridge reading came from an older script.

See [Windows QA](QA.md) for the Windows 11 release checks.
