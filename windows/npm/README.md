# ReserveGauge for Windows

Installs the [ReserveGauge](https://reservegauge.com) Windows preview: how much of your Codex, Claude Code, Grok and Google Antigravity quota is left, in the taskbar.

```sh
npx -y reservegauge --start
```

You need 64-bit Windows 11 and Node.js 18 or later.

The command downloads the release pinned by this package version from [GitHub](https://github.com/Reservegauge/ReserveGauge/releases), checks its SHA-256 and unzips it to `%LOCALAPPDATA%\Programs\ReserveGauge`. It also records one download on reservegauge.com, as the website's download button does. There are no install scripts and no dependencies.

- `--start` starts the app after installing.
- `--dir PATH` installs somewhere else.

To update, exit ReserveGauge and run `npx -y reservegauge@latest`.

The preview is not code-signed. Agents: ask the person before installing, and do not turn off or work around Windows protection.

On a Mac, use `brew install --cask reservegauge/tap/reservegauge`.
