$ErrorActionPreference = 'Stop'
$bridge = Join-Path $PSScriptRoot 'reservegauge-claude-statusline-bridge.ps1'
$fixture = Join-Path $PSScriptRoot 'fixtures/claude-statusline.json'
$directory = [System.IO.Directory]::CreateTempSubdirectory('reservegauge-bridge-')
$output = Join-Path $directory.FullName 'snapshots.ndjson'
$pwsh = (Get-Process -Id $PID).Path

try {
    $payload = Get-Content -LiteralPath $fixture -Raw
    $payload | & $pwsh -NoProfile -File $bridge -SnapshotPath $output | Out-Null
    $snapshots = @(Get-Content -LiteralPath $output | ConvertFrom-Json)
    if ($snapshots.Count -ne 2) { throw "Expected two snapshots, got $($snapshots.Count)." }
    if (@($snapshots | Where-Object { $_.provider -ne 'claude' -or $_.source -ne 'claude.statusline' -or $_.usedPercent -lt 0 -or $_.usedPercent -gt 100 -or -not $_.resetAt }).Count -ne 0) { throw 'Invalid quota data.' }
    if ((Get-Content -LiteralPath $output -Raw) -match 'session_id|current_dir|token|credential') { throw 'Raw input leaked into snapshots.' }

    $weeklyPath = Join-Path $directory.FullName 'weekly.ndjson'
    $weekly = $payload | ConvertFrom-Json
    $weekly.rate_limits.PSObject.Properties.Remove('five_hour')
    $summary = $weekly | ConvertTo-Json -Depth 10 | & $pwsh -NoProfile -File $bridge -SnapshotPath $weeklyPath
    $lines = @(Get-Content -LiteralPath $weeklyPath)
    if ($lines.Count -ne 1 -or $lines[0] -eq 'null' -or ([regex]::Matches($summary, '7d ')).Count -ne 1) { throw 'Weekly-only quota emitted an extra window.' }

    $lease = [System.IO.File]::Open("$output.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        $before = Get-FileHash -LiteralPath $output
        $payload | & $pwsh -NoProfile -File $bridge -SnapshotPath $output | Out-Null
        if ((Get-FileHash -LiteralPath $output).Hash -ne $before.Hash) { throw 'Bridge wrote past the history lock.' }
    } finally { $lease.Dispose() }
    $payload | & $pwsh -NoProfile -File $bridge -SnapshotPath $output | Out-Null
    if (@(Get-Content -LiteralPath $output).Count -ne 4) { throw 'Bridge did not recover once the lock was released.' }

    Write-Output 'Claude bridge fixtures passed: full, weekly-only and busy history.'
} finally {
    $directory.Delete($true)
}
