$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$bridge = Join-Path $PSScriptRoot 'reservegauge-claude-statusline-bridge.ps1'
$fixture = Join-Path $PSScriptRoot 'fixtures\claude-statusline.json'
$output = Join-Path $env:TEMP ("reservegauge-claude-bridge-{0}.ndjson" -f [guid]::NewGuid())

Get-Content -LiteralPath $fixture -Raw | & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -ExecutionPolicy Bypass -File $bridge -SnapshotPath $output
$snapshots = @(Get-Content -LiteralPath $output | ConvertFrom-Json)
if ($snapshots.Count -ne 2) { throw "Expected two snapshots, got $($snapshots.Count)." }
if ($snapshots.provider -ne 'claude' -or $snapshots.source -ne 'claude.statusline') { throw 'Unexpected provider or source.' }
if (@($snapshots | Where-Object { $_.usedPercent -lt 0 -or $_.usedPercent -gt 100 -or -not $_.resetAt }).Count -ne 0) { throw 'Invalid quota data.' }
if ((Get-Content -LiteralPath $output -Raw) -match 'session_id|current_dir|token|credential') { throw 'Raw input leaked into snapshots.' }

Write-Output 'Claude status-line bridge fixture passed.'
