# ReserveGauge activity hook for Claude Code on Windows.
#
# Claude Code runs this when a turn starts (UserPromptSubmit), stops (Stop), waits on the user
# (Notification) or the session ends (SessionEnd), and pipes it a JSON payload. It writes one small
# record per session, so the taskbar strip knows a turn is still running through long quiet tool calls:
#   %LOCALAPPDATA%\ReserveGauge\activity\claude-sessions\<session_id>.json
#   {"state":"working"|"waiting"|"done","ts":<epoch seconds>,"transcript":"<transcript path>"}
#
# Claude Code, and Codex (which passes "codex" as the argument), also run it when a subagent starts
# (SubagentStart) or stops (SubagentStop). Each running subagent is one marker, removed when it stops
# or its session ends:
#   %LOCALAPPDATA%\ReserveGauge\activity\subagents\<claude|codex>\<session_id>.<agent_id>.json
#
# Only the session id, agent id, transcript path and event are kept: never the prompt or any reply.
# It never fails the hook: every error is swallowed and it exits 0.
$ErrorActionPreference = 'Stop'
try {
    $tool = if ($args.Count -gt 0 -and $args[0] -eq 'codex') { 'codex' } else { 'claude' }
    $payload = [Console]::In.ReadToEnd() | ConvertFrom-Json
    $name = [string]$payload.hook_event_name
    # Only safe characters, so an id cannot lead a file out of its folder.
    $session = [string]$payload.session_id -replace '[^A-Za-z0-9_-]', ''
    if (-not $session) { exit 0 }
    $activity = Join-Path $env:LOCALAPPDATA 'ReserveGauge\activity'
    $markers = Join-Path $activity "subagents\$tool"
    if ($name -eq 'SubagentStart' -or $name -eq 'SubagentStop') {
        $agent = [string]$payload.agent_id -replace '[^A-Za-z0-9_-]', ''
        if ($agent) {
            $marker = Join-Path $markers "$session.$agent.json"
            if ($name -eq 'SubagentStart') {
                [void][IO.Directory]::CreateDirectory($markers)
                [IO.File]::WriteAllText($marker, '{}')
            } elseif (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker -Force }
        }
        exit 0
    }
    if ($name -eq 'SessionEnd' -and (Test-Path -LiteralPath $markers)) {
        Get-ChildItem -LiteralPath $markers -Filter "$session.*.json" | Remove-Item -Force
    }
    if ($tool -ne 'claude') { exit 0 }
    $state = switch ($name) {
        'UserPromptSubmit' { 'working' }
        'Notification' { 'waiting' }
        'Stop' { 'done' }
        'SessionEnd' { 'done' }
        default { $null }
    }
    if ($state) {
        $folder = Join-Path $activity 'claude-sessions'
        [void][IO.Directory]::CreateDirectory($folder)
        $record = [ordered]@{
            state = $state
            ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000
            transcript = [string]$payload.transcript_path
        } | ConvertTo-Json -Compress
        $target = Join-Path $folder "$session.json"
        # Written whole, then swapped in, so the app never reads half a record.
        $temporary = "$target.$PID.tmp"
        [IO.File]::WriteAllText($temporary, $record)
        Move-Item -LiteralPath $temporary -Destination $target -Force
    }
} catch { }
exit 0
