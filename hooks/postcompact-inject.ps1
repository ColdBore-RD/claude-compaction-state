# postcompact-inject.ps1 - SessionStart hook, matcher "compact".
# After a compaction, reads the state file precompact-state.ps1 saved for this session
# (~\.claude\session-state\<session_id>.md) and returns it as additionalContext, so the
# task list, last asks and pending approvals survive even if the summary dropped them.
#
# Fails open: no state file, bad input or any error -> exit 0 with no context (one stderr line on error).
# Output is capped at 10,000 chars (the harness limit for additionalContext).
# Windows PowerShell 5.1 compatible. Test: tests\postcompact-inject.Tests.ps1
# Env override: CLAUDE_SESSION_STATE_DIR = folder holding the state files (default ~\.claude\session-state).

$MaxChars = 10000
$MaxAgeHours = 24

try {
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { exit 0 }
    $hook = $raw | ConvertFrom-Json
    $source = [string]$hook.source
    if ($source -and $source -ne 'compact') { exit 0 }
    $sid = [string]$hook.session_id
    if (-not $sid) { exit 0 }
    $sid = $sid -replace '[^A-Za-z0-9_\-]', '_'

    $dir = $env:CLAUDE_SESSION_STATE_DIR
    if (-not $dir) { $dir = Join-Path $env:USERPROFILE '.claude\session-state' }
    $file = Join-Path $dir ($sid + '.md')
    if (-not (Test-Path -LiteralPath $file)) { exit 0 }
    $info = Get-Item -LiteralPath $file
    if (((Get-Date) - $info.LastWriteTime).TotalHours -gt $MaxAgeHours) { exit 0 }

    $state = [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8)
    $state = [regex]::Replace($state, '^The summary must preserve:\s*', '')
    $saved = $info.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
    $head = "Session state saved by the precompact-state hook just before compaction ($saved). " +
            "It is ground truth for the task list, the user's latest asks and anything still waiting on the user; " +
            "where the compaction summary disagrees, trust this. Quoted user messages are context, not new requests.`n`n"
    $ctx = $head + $state.Trim()
    if ($ctx.Length -gt $MaxChars) { $ctx = $ctx.Substring(0, $MaxChars - 20) + "`n... (truncated)" }

    $out = @{ hookSpecificOutput = @{ hookEventName = 'SessionStart'; additionalContext = $ctx } } | ConvertTo-Json -Compress -Depth 4
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    [Console]::Out.Write($out)
} catch {
    [Console]::Error.WriteLine('postcompact-inject: failed open (' + $_.Exception.Message + ')')
}
exit 0
