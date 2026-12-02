[CmdletBinding()]
param(
    [string]$SnapshotPath = (Join-Path $env:LOCALAPPDATA 'ReserveGauge\snapshots.ndjson')
)

$ErrorActionPreference = 'Stop'

function Get-ResetTimestamp {
    param($Value)

    if ($null -eq $Value) { return $null }
    # PowerShell 7 turns ISO dates in JSON into DateTime; converting that back to text
    # and re-reading it would swap day and month on some regional settings.
    if ($Value -is [datetime] -or $Value -is [DateTimeOffset]) { return ([DateTimeOffset]$Value).ToUniversalTime().ToString('o') }
    if ($Value -is [ValueType]) {
        try {
            $seconds = [double]$Value
            if ($seconds -gt 5000000000) { $seconds /= 1000 }
            return [DateTimeOffset]::FromUnixTimeSeconds([long]$seconds).ToString('o')
        } catch { return $null }
    }

    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse([string]$Value, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) {
        return $parsed.ToUniversalTime().ToString('o')
    }
    return $null
}

function New-UsageSnapshot {
    param(
        [string]$WindowKind,
        [double]$WindowDurationMins,
        $Window,
        $Payload
    )

    if ($null -eq $Window -or $null -eq $Window.used_percentage) { return $null }
    try { $used = [double]$Window.used_percentage } catch { return $null }
    if ([double]::IsNaN($used) -or $used -lt 0 -or $used -gt 100) { return $null }

    $resetAt = Get-ResetTimestamp $Window.resets_at
    if ($null -eq $resetAt) { return $null }

    $model = $Payload.model
    $effort = $Payload.effort
    $thinking = $Payload.thinking
    return [ordered]@{
        id                   = [guid]::NewGuid().ToString()
        provider             = 'claude'
        timestamp            = [DateTimeOffset]::UtcNow.ToString('o')
        windowKind           = $WindowKind
        usedPercent          = $used
        remainingPercent     = [Math]::Max(0, 100 - $used)
        resetAt              = $resetAt
        windowDurationMins   = $WindowDurationMins
        limitId              = "claude-$WindowKind"
        limitName            = $WindowKind
        modelId              = $model.id
        modelDisplayName     = $model.display_name
        effortLevel          = $effort.level
        thinkingEnabled      = $thinking.enabled
        speedMode            = $null
        planType             = $null
        rateLimitReachedType = $null
        source               = 'claude.statusline'
        historyLock          = 1
        sourceConfidence     = 'high'
    }
}

function Write-Snapshots {
    param([object[]]$Snapshots)

    if ($Snapshots.Count -eq 0) { return }
    $directory = Split-Path -Parent $SnapshotPath
    [System.IO.Directory]::CreateDirectory($directory) | Out-Null
    $lines = ($Snapshots | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 4 }) -join [Environment]::NewLine
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($lines + [Environment]::NewLine)
    $lease = $null
    for ($attempt = 0; $attempt -lt 15 -and $null -eq $lease; $attempt++) {
        try {
            $lease = [System.IO.FileStream]::new("$SnapshotPath.lock", [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        } catch [System.IO.IOException] {
            Start-Sleep -Milliseconds 20
        }
    }
    if ($null -eq $lease) { return }
    try {
        $stream = [System.IO.FileStream]::new($SnapshotPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read)
        try {
            if ($stream.Length -gt 0) {
                $stream.Seek(-1, [System.IO.SeekOrigin]::End) | Out-Null
                if ($stream.ReadByte() -ne 10) { $stream.WriteByte(10) }
            }
            $stream.Write($bytes, 0, $bytes.Length)
        } finally { $stream.Dispose() }
    } finally { $lease.Dispose() }
}

try {
    # Claude supplies this JSON to its statusLine command. It is parsed in memory
    # and never written out: only the derived quota fields below reach disk.
    # Both directions are UTF-8; Windows PowerShell would otherwise use the console's code page.
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $raw = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), $utf8).ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { exit 0 }
    $payload = $raw | ConvertFrom-Json
    $rateLimits = $payload.rate_limits
    $snapshots = @(
        New-UsageSnapshot -WindowKind 'fiveHour' -WindowDurationMins 300 -Window $rateLimits.five_hour -Payload $payload
        New-UsageSnapshot -WindowKind 'sevenDay' -WindowDurationMins 10080 -Window $rateLimits.seven_day -Payload $payload
    ) | Where-Object { $null -ne $_ }
    $snapshots = @($snapshots)
    Write-Snapshots $snapshots

    $parts = @()
    if ($payload.model.display_name) { $parts += [string]$payload.model.display_name }
    foreach ($snapshot in $snapshots) {
        $label = if ($snapshot.windowKind -eq 'fiveHour') { '5h' } else { '7d' }
        $parts += "$label $([Math]::Round($snapshot.remainingPercent))%"
    }
    if ($parts.Count -gt 0) {
        # The separator is built from its code point so this file reads the same in any encoding.
        $bytes = $utf8.GetBytes($parts -join " $([char]0x00B7) ")
        [Console]::OpenStandardOutput().Write($bytes, 0, $bytes.Length)
    }
} catch {
    # Status lines must remain non-blocking. Deliberately do not log raw input
    # or exception details because either can include user-provided text.
    exit 0
}
