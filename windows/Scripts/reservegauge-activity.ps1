# ReserveGauge activity hook for Claude Code and Codex on Windows.
#
# Claude Code runs this when a turn starts (UserPromptSubmit), stops (Stop), waits on the user
# (Notification) or the session ends (SessionEnd), and pipes it a JSON payload. It writes one small
# record per session, so the taskbar strip knows a turn is still running through long quiet tool calls:
#   %LOCALAPPDATA%\ReserveGauge\activity\claude-sessions\<session_id>.json
#   {"state":"working"|"waiting"|"done","ts":<epoch seconds>,"transcript":"<transcript path>"}
#
# Only the session id, transcript path and event are kept: never the prompt or any reply.
# It never fails the hook: every error is swallowed and it exits 0.
param([ValidateSet('claude', 'codex')][string]$Provider = 'claude')
$ErrorActionPreference = 'Stop'
try {
    $payload = [Console]::In.ReadToEnd() | ConvertFrom-Json
    $eventName = [string]$payload.hook_event_name
    $sessionId = [string]$payload.session_id
    if ($sessionId -cmatch '^[A-Za-z0-9_-]{1,96}\z') {
        $subagents = Join-Path $env:LOCALAPPDATA "ReserveGauge/activity/subagents/$Provider"
        if ($eventName -eq 'SessionEnd' -and [IO.Directory]::Exists($subagents)) {
            foreach ($marker in [IO.Directory]::GetFiles($subagents, "$sessionId.*.json")) {
                [IO.File]::Delete($marker)
            }
        }
        if ($eventName -in 'SubagentStart', 'SubagentStop') {
            $agentId = [string]$payload.agent_id
            if ($agentId -cmatch '^[A-Za-z0-9_-]{1,96}\z') {
                $marker = Join-Path $subagents "$sessionId.$agentId.json"
                if ($eventName -eq 'SubagentStart') {
                    [void][IO.Directory]::CreateDirectory($subagents)
                    [IO.File]::WriteAllText($marker, '{}')
                } elseif ([IO.Directory]::Exists($subagents)) {
                    [IO.File]::Delete($marker)
                }
            }
        }
    }
    # Child lifecycle events do not change the parent turn or send completion alerts.
    if ($Provider -eq 'codex' -or $eventName -in 'SubagentStart', 'SubagentStop') { exit 0 }
    $state = switch ([string]$payload.hook_event_name) {
        'UserPromptSubmit' { 'working' }
        'Notification' { 'waiting' }
        'Stop' { 'done' }
        'SessionEnd' { 'done' }
        default { $null }
    }
    # Only safe characters, so the id cannot lead the file out of its folder.
    $session = [string]$payload.session_id -replace '[^A-Za-z0-9_-]', ''
    if ($state -and $session) {
        $folder = Join-Path $env:LOCALAPPDATA 'ReserveGauge/activity/claude-sessions'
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
