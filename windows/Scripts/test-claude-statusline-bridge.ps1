$ErrorActionPreference = 'Stop'
$bridge = Join-Path $PSScriptRoot 'reservegauge-claude-statusline-bridge.ps1'
$fixture = Join-Path $PSScriptRoot 'fixtures/claude-statusline.json'
$directory = [System.IO.Directory]::CreateTempSubdirectory('reservegauge-bridge-')
# The status line runs whichever PowerShell its command names, so cover Windows PowerShell 5.1 as well.
$shells = @((Get-Process -Id $PID).Path)
$legacy = Get-Command powershell.exe -ErrorAction SilentlyContinue
if ($legacy -and $legacy.Source -ne $shells[0]) { $shells += $legacy.Source }
[Console]::OutputEncoding = $OutputEncoding = [System.Text.UTF8Encoding]::new($false)

$dot = [string][char]0x00B7
$run = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $bridge)

try {
    foreach ($shell in $shells) {
        $name = [System.IO.Path]::GetFileNameWithoutExtension($shell)
        $output = Join-Path $directory.FullName "$name.ndjson"
        $weeklyPath = Join-Path $directory.FullName "$name-weekly.ndjson"
        $payload = Get-Content -LiteralPath $fixture -Raw
        $summary = $payload | & $shell @run -SnapshotPath $output
        if ($summary -cne "Claude Test $dot 5h 62% $dot 7d 49%") { throw "Unexpected status line: $summary" }
        $written = Get-Content -LiteralPath $output -Raw
        if ($written -notmatch '"resetAt":"2030-01-02T03:04:05' -or $written -notmatch '"resetAt":"2030-01-02T01:04:05') { throw "Reset times changed: $written" }
        $snapshots = @(Get-Content -LiteralPath $output | ConvertFrom-Json)
        if ($snapshots.Count -ne 2) { throw "Expected two snapshots, got $($snapshots.Count)." }
        if (@($snapshots | Where-Object { $_.provider -ne 'claude' -or $_.source -ne 'claude.statusline' -or $_.usedPercent -lt 0 -or $_.usedPercent -gt 100 -or -not $_.resetAt }).Count -ne 0) { throw 'Invalid quota data.' }
        if ((Get-Content -LiteralPath $output -Raw) -match 'session_id|current_dir|token|credential') { throw 'Raw input leaked into snapshots.' }

        $weekly = $payload | ConvertFrom-Json
        $weekly.rate_limits.PSObject.Properties.Remove('five_hour')
        $summary = $weekly | ConvertTo-Json -Depth 10 | & $shell @run -SnapshotPath $weeklyPath
        $lines = @(Get-Content -LiteralPath $weeklyPath)
        if ($lines.Count -ne 1 -or $lines[0] -eq 'null' -or ([regex]::Matches($summary, '7d ')).Count -ne 1) { throw 'Weekly-only quota emitted an extra window.' }

        $lease = [System.IO.File]::Open("$output.lock", 'OpenOrCreate', 'ReadWrite', 'None')
        try {
            $before = Get-FileHash -LiteralPath $output
            $payload | & $shell @run -SnapshotPath $output | Out-Null
            if ((Get-FileHash -LiteralPath $output).Hash -ne $before.Hash) { throw 'Bridge wrote past the history lock.' }
        } finally { $lease.Dispose() }
        $payload | & $shell @run -SnapshotPath $output | Out-Null
        if (@(Get-Content -LiteralPath $output).Count -ne 4) { throw 'Bridge did not recover once the lock was released.' }

        Write-Output "Claude bridge fixtures passed under ${name}: full, weekly-only and busy history."
    }
} finally {
    $directory.Delete($true)
}
