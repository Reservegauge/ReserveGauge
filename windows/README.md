# ReserveGauge for Windows (preview)

A taskbar strip and dashboard showing how much Codex, Claude Code, Grok and Google
Antigravity quota is left, when each window resets, and whether your recent pace
will reach it.

This is an unsigned preview for Windows 11 (x64). Windows SmartScreen may warn before first run.

## Run it

With Node.js 18 or later, `npx -y reservegauge --start` downloads, checks and starts it
([installer](npm/README.md)). Or:

[Download the preview ZIP](https://reservegauge.com/download/windows), unzip it and run `ReserveGauge.exe`.
Nothing else needs installing. Click the readings in the taskbar to open the
dashboard and click them again to close it. Right-click them for a menu. The
sliders button opens settings, including Start with Windows.

The strip shows only providers that have given a reading. In Auto mode it sits
beside the clock. If apps crowd that space it uses
free space further left, in a smaller size if needed, and failing that sit just
above the taskbar. Settings offer Auto and four fixed sizes (Full, Short, Compact, Tiny), three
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
quota is read through their own CLIs. Saved Codex resets are read from OpenAI's
own endpoint with the Codex sign-in, at most every five minutes. Claude's sign-in lapses every few hours; when it
does, ReserveGauge asks Claude Code for its usage report in the background.
Renewal requires a successful zero-turn report and a current sign-in. Grok's
sign-in lapses too; ReserveGauge then asks the Grok CLI to list its models, which
renews it without a model request. Grok plans with weekly credits show a weekly
window.
**Settings → Check for updates** asks GitHub for the list of releases, only when you
press it. If there is a newer preview, **Update** downloads its ZIP from the release,
checks it against the SHA-256 digest GitHub publishes, replaces the app in its folder
and restarts it. If the download or the check fails, nothing is replaced, and the
release page opens instead.

ReserveGauge does not store or log credentials,
and has no analytics. Readings and settings stay in `%LOCALAPPDATA%\ReserveGauge`.

## Dashboard

- Each window shows when it resets in local time, such as "21:00 tomorrow", with the time left in brackets. Codex and Claude cards add a "Resets banked" line when the account has saved resets, with each one's expiry.
- The forecast chart shows recorded usage and the projected path to reset. Smart uses local history, so estimates depend on the readings available on this PC. What-ifs compare how different usage rates would affect the selected window.
- The Agents card and taskbar show activity for Codex, Claude Code and Gemini via Antigravity, including through T3 Code. It counts subagents through T3 Code, and Claude Code and Codex subagents elsewhere with the optional activity hooks in Settings. Codex runs its hooks only once you approve them with `/hooks`.
- Trends and Daily usage use local Codex and Claude Code transcripts. Daily usage can show estimated spend. Extra usage appears when the provider reports it for the account.

## Limits of the preview

- The strip uses the primary, bottom taskbar. It finds app buttons through Windows accessibility. Items that do not report their bounds may overlap the strip. The strip hides behind full-screen apps.
- GitHub Copilot quota is currently a Mac feature.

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
