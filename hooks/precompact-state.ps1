# precompact-state.ps1 - PreCompact hook (manual and auto).
# Reads the hook JSON from stdin, scans the session transcript (JSONL) and saves what a
# compaction must not lose to ~\.claude\session-state\<session_id>.md:
#   task list (replayed from update_plan / TodoWrite / TaskCreate+TaskUpdate), last 3 real user messages (redacted,
#   <=500 chars), start of the latest assistant reply (<=800 chars; keeps a plan written as text
#   when the session has no task tool), unanswered questions/approvals, files edited, branch, PRs linked.
# Also prints "The summary must preserve: ..." (<=10,000 chars) to stdout.
#
# Never blocks: every path exits 0; errors become one stderr line. No model calls, no git/gh
# calls (branch and PRs come from the transcript), so it stays well under 1 s.
# Windows PowerShell 5.1 compatible. Test: tests\precompact-state.Tests.ps1
# Env override: CLAUDE_SESSION_STATE_DIR = output folder (default ~\.claude\session-state).

$MaxUserChars = 500
$MaxReplyChars = 800
$MaxStdout = 10000
$MaxFiles = 40
$MaxScanBytes = 64MB

# Secret value patterns, redacted before anything is written or printed.
$SecretPatterns = @(
    '-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z ]*PRIVATE KEY-----|$)',
    'AGE-SECRET-KEY-1[0-9A-Z]+',
    '\b(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})',
    '\bsk-(ant-)?[A-Za-z0-9_\-]{20,}',
    '\b(AKIA|ASIA)[0-9A-Z]{16}\b',
    '\bxox[abposr]-[A-Za-z0-9\-]{10,}',
    '\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}',
    '(?i)\bbearer\s+[A-Za-z0-9._~+/=\-]{8,}',
    '(?i)\b(password|passwd|pwd|secret|token|api[_-]?key|access[_-]?key|client[_-]?secret)(\s*[:=]\s*)("[^"]*"|''[^'']*''|\S+)'
)

function Get-Redacted {
    param([string]$Text)
    $t = $Text
    foreach ($p in $SecretPatterns) {
        if ($p.Contains('(password|')) {
            $t = [regex]::Replace($t, $p, '$1$2[REDACTED]')
        } else {
            $t = [regex]::Replace($t, $p, '[REDACTED]')
        }
    }
    return $t
}

function Get-Short {
    param([string]$Text, [int]$Max)
    $t = ($Text -replace '\s+', ' ').Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max).TrimEnd() + ' ...' }
    return $t
}

# Text of a real user prompt, or $null for tool results, meta lines, reminders, commands.
function Get-UserText {
    param($Entry)
    if ($Entry['isMeta'] -or $Entry['isSidechain'] -or $Entry['isCompactSummary']) { return $null }
    $msg = $Entry['message']
    if ($null -eq $msg) { return $null }
    $content = $msg['content']
    $parts = New-Object System.Collections.ArrayList
    if ($content -is [string]) {
        [void]$parts.Add($content)
    } else {
        foreach ($c in $content) {
            if ($c -is [System.Collections.IDictionary] -and $c['type'] -eq 'text') { [void]$parts.Add([string]$c['text']) }
        }
    }
    if ($parts.Count -eq 0) { return $null }
    $t = ($parts -join "`n")
    $t = [regex]::Replace($t, '(?s)<(system-reminder|local-command-stdout|local-command-stderr|command-message|command-args)>.*?</\1>', '')
    $t = $t.Trim()
    if ($t.Length -eq 0) { return $null }
    if ($t -match '^<(command-name|task-notification|side-sessions-event|ci-monitor-event|local-command)') { return $null }
    if ($t -match '^\[Request interrupted') { return $null }
    if ($t.StartsWith('This session is being continued from a previous conversation')) { return $null }
    return $t
}

function Set-PlanStatus {
    param($Plan, [int]$Index, [string]$Status)
    if ($Index -ge 0 -and $Index -lt $Plan.Count) { $Plan[$Index].status = $Status }
}

function Update-Plan {
    param($Plan, $InputObj)
    $items = $InputObj['items']
    if ($null -eq $items) { $items = $InputObj['todos'] }
    if ($null -ne $items) {
        $new = New-Object System.Collections.ArrayList
        foreach ($it in $items) {
            $c = [string]$it['content']
            if ([string]::IsNullOrWhiteSpace($c)) { $c = [string]$it['subject'] }
            [void]$new.Add([pscustomobject]@{ content = $c; status = [string]$it['status'] })
        }
        return ,$new
    }
    if ($null -eq $Plan) { return $null }
    if ($InputObj['advance']) {
        $cur = -1
        for ($i = 0; $i -lt $Plan.Count; $i++) { if ($Plan[$i].status -eq 'in_progress') { $cur = $i; break } }
        if ($cur -ge 0) { Set-PlanStatus $Plan $cur 'completed' }
        for ($i = [Math]::Max(0, $cur); $i -lt $Plan.Count; $i++) {
            if ($Plan[$i].status -eq 'pending') { Set-PlanStatus $Plan $i 'in_progress'; break }
        }
    }
    if ($null -ne $InputObj['done']) {
        foreach ($n in $InputObj['done']) { Set-PlanStatus $Plan ([int]$n - 1) 'completed' }
    }
    if ($null -ne $InputObj['start']) {
        for ($i = 0; $i -lt $Plan.Count; $i++) { if ($Plan[$i].status -eq 'in_progress') { Set-PlanStatus $Plan $i 'pending' } }
        Set-PlanStatus $Plan ([int]$InputObj['start'] - 1) 'in_progress'
    }
    return ,$Plan
}

function Get-State {
    param([string]$TranscriptPath)

    Add-Type -AssemblyName System.Web.Extensions
    $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $ser.MaxJsonLength = [int]::MaxValue

    $plan = $null
    $planSrc = $null       # 'plan' (update_plan/TodoWrite) or 'task' (TaskCreate/TaskUpdate)
    $taskSeq = 0
    $users = New-Object System.Collections.ArrayList
    $asks = @{}            # tool_use id -> question text (AskUserQuestion)
    $askOrder = New-Object System.Collections.ArrayList
    $answered = @{}
    $wrapAsk = $null       # last wrap_up ask, cleared by a later user prompt
    $lastText = $null      # last assistant text since the last user prompt
    $turnTexts = New-Object System.Collections.ArrayList   # assistant text since the last user prompt
    $prevReply = $null     # assistant text of the turn before that
    $files = New-Object System.Collections.ArrayList
    $prs = New-Object System.Collections.ArrayList
    $branch = $null
    $cwd = $null
    $idRx = [regex]'"tool_use_id"\s*:\s*"([^"]+)"'

    # Reading costs ~6 ms/MB. Past $MaxScanBytes only the tail is scanned (noted in the output).
    $truncated = $false
    $fs = New-Object System.IO.FileStream($TranscriptPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    if ($fs.Length -gt $MaxScanBytes) { [void]$fs.Seek(-$MaxScanBytes, [IO.SeekOrigin]::End); $truncated = $true }
    $reader = New-Object System.IO.StreamReader($fs, [Text.Encoding]::UTF8)
    if ($truncated) { [void]$reader.ReadLine() }   # drop the partial first line
    try {
    while ($null -ne ($line = $reader.ReadLine())) {
        if ($line.Length -lt 2) { continue }
        if ($line.StartsWith('{"type":"api-request')) { continue }

        $isUser = $line.Contains('"type":"user"')
        $isPr = $line.Contains('"type":"pr-link"')
        $isTool = $line.Contains('"tool_use"') -and (
            $line.Contains('update_plan') -or $line.Contains('"TodoWrite"') -or $line.Contains('AskUserQuestion') -or $line.Contains('"ExitPlanMode"') -or
            $line.Contains('"TaskCreate"') -or $line.Contains('"TaskUpdate"') -or
            $line.Contains('wrap_up') -or $line.Contains('"Edit"') -or $line.Contains('"Write"') -or
            $line.Contains('"MultiEdit"') -or $line.Contains('"NotebookEdit"'))

        # Tool results: only the ids matter (answers to AskUserQuestion). No full parse.
        if ($isUser -and $line.Contains('"tool_result"')) {
            foreach ($m in $idRx.Matches($line)) { $answered[$m.Groups[1].Value] = $true }
            if (-not $line.Contains('"type":"text"')) { continue }
        }
        $isAsstText = (-not $isUser) -and $line.Contains('"type":"assistant"') -and $line.Contains('"type":"text"')
        if (-not ($isUser -or $isPr -or $isTool -or $isAsstText)) { continue }

        try { $o = $ser.DeserializeObject($line) } catch { continue }
        if ($o -isnot [System.Collections.IDictionary]) { continue }
        if ($o['gitBranch']) { $branch = [string]$o['gitBranch'] }
        if ($o['cwd']) { $cwd = [string]$o['cwd'] }
        $type = [string]$o['type']

        if ($type -eq 'pr-link') {
            $url = [string]$o['prUrl']
            if ($url -and -not $prs.Contains($url)) { [void]$prs.Add($url) }
            continue
        }

        if ($type -eq 'user') {
            $t = Get-UserText $o
            if ($t) {
                [void]$users.Add($t); $wrapAsk = $null; $lastText = $null
                if ($turnTexts.Count -gt 0) { $prevReply = ($turnTexts -join "`n`n"); $turnTexts.Clear() }
            }
            continue
        }

        if ($type -eq 'assistant' -and -not $o['isSidechain']) {
            $content = $o['message']['content']
            if ($content -is [string]) { continue }
            foreach ($c in $content) {
                if ($c -is [System.Collections.IDictionary] -and $c['type'] -eq 'text' -and $c['text']) { $lastText = [string]$c['text']; [void]$turnTexts.Add($lastText); continue }
                if ($c -isnot [System.Collections.IDictionary] -or $c['type'] -ne 'tool_use') { continue }
                $name = [string]$c['name']
                $in = $c['input']
                if ($null -eq $in) { continue }
                if ($name -match 'update_plan$' -or $name -eq 'TodoWrite') {
                    $plan = Update-Plan $plan $in
                    $planSrc = 'plan'
                } elseif ($name -eq 'TaskCreate') {
                    # CLI task tools: ids are assigned in order (#1, #2, ...) per session.
                    if ($null -eq $plan -or $planSrc -ne 'task') { $plan = New-Object System.Collections.ArrayList; $planSrc = 'task' }
                    $taskSeq++
                    [void]$plan.Add([pscustomobject]@{ content = [string]$in['subject']; status = 'pending'; id = [string]$taskSeq })
                } elseif ($name -eq 'TaskUpdate') {
                    if ($planSrc -eq 'task' -and $in['status']) {
                        $tid = [string]$in['taskId']
                        $hit = $null
                        foreach ($p in $plan) { if ($p.id -eq $tid) { $hit = $p } }
                        if ($hit) {
                            if ($in['status'] -eq 'deleted') { $plan.Remove($hit) } else { $hit.status = [string]$in['status'] }
                        }
                    }
                } elseif ($name -eq 'AskUserQuestion') {
                    $qs = New-Object System.Collections.ArrayList
                    foreach ($q in $in['questions']) { [void]$qs.Add([string]$q['question']) }
                    $asks[[string]$c['id']] = ($qs -join ' / ')
                    [void]$askOrder.Add([string]$c['id'])
                } elseif ($name -eq 'ExitPlanMode') {
                    $asks[[string]$c['id']] = '(plan approval, ExitPlanMode)'
                    [void]$askOrder.Add([string]$c['id'])
                } elseif ($name -match 'wrap_up$') {
                    if ($in['ask']) { $wrapAsk = [string]$in['ask'] } else { $wrapAsk = $null }
                } elseif ($name -eq 'Edit' -or $name -eq 'Write' -or $name -eq 'MultiEdit' -or $name -eq 'NotebookEdit') {
                    $fp = [string]$in['file_path']
                    if (-not $fp) { $fp = [string]$in['notebook_path'] }
                    if ($fp) {
                        if ($files.Contains($fp)) { $files.Remove($fp) }
                        [void]$files.Add($fp)
                    }
                }
            }
        }
    }
    } finally { $reader.Dispose() }

    $open = New-Object System.Collections.ArrayList
    foreach ($id in $askOrder) {
        if (-not $answered.ContainsKey($id)) { [void]$open.Add('Question (no answer yet): ' + $asks[$id]) }
    }
    if ($wrapAsk) {
        [void]$open.Add('Asked at end of turn, no reply yet: ' + $wrapAsk)
    } elseif ($lastText) {
        # Plain-text question in the last reply (CLI sessions ask this way). Code blocks ignored.
        $plain = [regex]::Replace($lastText, '(?s)```.*?```', ' ')
        $qm = [regex]::Matches($plain, '[^.!?\r\n]*\?')
        if ($qm.Count -gt 0) {
            $qs = @(); $from = [Math]::Max(0, $qm.Count - 2)
            for ($i = $from; $i -lt $qm.Count; $i++) { $qs += $qm[$i].Value.Trim(' ', '*', '-', '>') }
            [void]$open.Add('Question in the last reply, no reply yet: ' + ($qs -join ' '))
        }
    }

    # Latest reply: this turn's text, or the previous turn's if the user spoke last.
    $reply = $prevReply
    if ($turnTexts.Count -gt 0) { $reply = ($turnTexts -join "`n`n") }

    return @{ Plan = $plan; Users = $users; Open = $open; Files = $files; Prs = $prs; Branch = $branch; Cwd = $cwd; Truncated = $truncated; Reply = $reply }
}

function Format-State {
    param($S, [string]$SessionId, [string]$Trigger)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('The summary must preserve:')
    [void]$sb.AppendLine('')
    if ($S.Truncated) {
        [void]$sb.AppendLine(('(Transcript over {0} MB: only its last {0} MB were scanned; older plan or edits may be missing.)' -f ($MaxScanBytes / 1MB)))
        [void]$sb.AppendLine('')
    }

    [void]$sb.AppendLine('## Task list')
    if ($S.Plan -and $S.Plan.Count -gt 0) {
        $n = 0
        foreach ($p in $S.Plan) {
            $n++
            $mark = '[ ]'
            if ($p.status -eq 'completed') { $mark = '[x]' } elseif ($p.status -eq 'in_progress') { $mark = '[>]' }
            [void]$sb.AppendLine(('{0}. {1} {2}' -f $n, $mark, (Get-Short (Get-Redacted $p.content) 200)))
        }
    } else { [void]$sb.AppendLine('(none)') }
    [void]$sb.AppendLine('')

    [void]$sb.AppendLine('## Last user messages (oldest first)')
    $u = $S.Users
    if ($u.Count -gt 0) {
        $start = [Math]::Max(0, $u.Count - 3)
        for ($i = $start; $i -lt $u.Count; $i++) {
            [void]$sb.AppendLine('- ' + (Get-Short (Get-Redacted $u[$i]) $MaxUserChars))
        }
    } else { [void]$sb.AppendLine('(none)') }
    [void]$sb.AppendLine('')

    # Start of the latest reply, line breaks kept: carries a plan written as text when no task tool exists.
    [void]$sb.AppendLine(('## Latest assistant reply (first {0} chars)' -f $MaxReplyChars))
    if ($S.Reply) {
        $r = (Get-Redacted $S.Reply).Trim()
        $r = [regex]::Replace($r, '(\r?\n\s*){2,}', "`n")
        if ($r.Length -gt $MaxReplyChars) { $r = $r.Substring(0, $MaxReplyChars).TrimEnd() + ' ...' }
        foreach ($ln in ($r -split '\r?\n')) { [void]$sb.AppendLine('> ' + $ln.TrimEnd()) }
    } else { [void]$sb.AppendLine('(none)') }
    [void]$sb.AppendLine('')

    [void]$sb.AppendLine('## Waiting on the user')
    if ($S.Open.Count -gt 0) {
        foreach ($q in $S.Open) { [void]$sb.AppendLine('- ' + (Get-Short (Get-Redacted $q) 400)) }
    } else { [void]$sb.AppendLine('(nothing)') }
    [void]$sb.AppendLine('')

    [void]$sb.AppendLine('## Files edited this session')
    if ($S.Files.Count -gt 0) {
        $start = [Math]::Max(0, $S.Files.Count - $MaxFiles)
        if ($start -gt 0) { [void]$sb.AppendLine(('- ({0} older files omitted)' -f $start)) }
        for ($i = $start; $i -lt $S.Files.Count; $i++) { [void]$sb.AppendLine('- ' + $S.Files[$i]) }
    } else { [void]$sb.AppendLine('(none)') }
    [void]$sb.AppendLine('')

    [void]$sb.AppendLine('## Repo')
    $b = $S.Branch; if (-not $b) { $b = '(unknown)' }
    $c = $S.Cwd; if (-not $c) { $c = '(unknown)' }
    [void]$sb.AppendLine('- cwd: ' + $c)
    [void]$sb.AppendLine('- branch: ' + $b)
    if ($S.Prs.Count -gt 0) {
        foreach ($p in $S.Prs) { [void]$sb.AppendLine('- PR linked this session: ' + $p) }
    } else { [void]$sb.AppendLine('- PR linked this session: (none)') }
    return $sb.ToString()
}

# ---- main (fail open) ----
try {
    $raw = [Console]::In.ReadToEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { exit 0 }
    $hook = $raw | ConvertFrom-Json
    $tp = [string]$hook.transcript_path
    $sid = [string]$hook.session_id
    if (-not $sid) { $sid = 'unknown' }
    $sid = $sid -replace '[^A-Za-z0-9_\-]', '_'
    if (-not $tp -or -not (Test-Path -LiteralPath $tp)) {
        [Console]::Error.WriteLine('precompact-state: transcript not found, nothing saved')
        exit 0
    }

    $state = Get-State $tp
    if (-not $state.Cwd -and $hook.cwd) { $state.Cwd = [string]$hook.cwd }
    $body = Format-State $state $sid ([string]$hook.trigger)

    $dir = $env:CLAUDE_SESSION_STATE_DIR
    if (-not $dir) { $dir = Join-Path $env:USERPROFILE '.claude\session-state' }
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $out = Join-Path $dir ($sid + '.md')
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($out, $body.Replace("`r`n", "`n"), $utf8)

    # PS 5.1 encodes redirected stdout with the OEM code page; force UTF-8 so non-ASCII survives.
    [Console]::OutputEncoding = $utf8
    $print = $body
    if ($print.Length -gt $MaxStdout) { $print = $print.Substring(0, $MaxStdout - 20) + "`n... (truncated)" }
    [Console]::Out.Write($print)
} catch {
    [Console]::Error.WriteLine('precompact-state: failed open (' + $_.Exception.Message + ')')
}
exit 0
