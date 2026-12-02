[CmdletBinding()]
param(
    [string]$SnapshotPath = (Join-Path $env:LOCALAPPDATA 'ReserveGauge\snapshots.ndjson')
)

$ErrorActionPreference = 'Stop'

function Get-ResetTimestamp {
    param($Value)

    if ($null -eq $Value) { return $null }
    if ($Value -is [ValueType] -and $Value -isnot [datetime]) {
        try {
            $seconds = [double]$Value
            if ($seconds -gt 5000000000) { $seconds /= 1000 }
            return [DateTimeOffset]::FromUnixTimeSeconds([long]$seconds).ToString('o')
        } catch { return $null }
    }

    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse([string]$Value, [ref]$parsed)) {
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
    if ($used -lt 0 -or $used -gt 100) { return $null }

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
    $stream = [System.IO.FileStream]::new($SnapshotPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
    try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
}

try {
    # Claude supplies this JSON to its statusLine command. It is parsed in memory
    # and never written out: only the derived quota fields below reach disk.
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { exit 0 }
    $payload = $raw | ConvertFrom-Json -Depth 10
    $rateLimits = $payload.rate_limits
    $snapshots = @(
        New-UsageSnapshot -WindowKind 'fiveHour' -WindowDurationMins 300 -Window $rateLimits.five_hour -Payload $payload
        New-UsageSnapshot -WindowKind 'sevenDay' -WindowDurationMins 10080 -Window $rateLimits.seven_day -Payload $payload
    | Where-Object { $null -ne $_ })
    Write-Snapshots $snapshots

    $parts = @()
    if ($payload.model.display_name) { $parts += [string]$payload.model.display_name }
    foreach ($snapshot in $snapshots) {
        $label = if ($snapshot.windowKind -eq 'fiveHour') { '5h' } else { '7d' }
        $parts += "$label $([Math]::Round($snapshot.remainingPercent))%"
    }
    if ($parts.Count -gt 0) { [Console]::Out.Write(($parts -join ' · ')) }
} catch {
    # Status lines must remain non-blocking. Deliberately do not log raw input
    # or exception details because either can include user-provided text.
    exit 0
}
