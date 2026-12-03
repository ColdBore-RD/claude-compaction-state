# postcompact-inject.Tests.ps1 - unit test for hooks\postcompact-inject.ps1.
# Run:  powershell.exe -NoProfile -File tests\postcompact-inject.Tests.ps1
# Includes an end-to-end check: precompact-state.ps1 on a fixture, then this hook reads its file.
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$hook = Join-Path $here '..\hooks\postcompact-inject.ps1'
$pre = Join-Path $here '..\hooks\precompact-state.ps1'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('postcompact-test-' + [guid]::NewGuid().ToString('N'))
$stateDir = Join-Path $tmp 'state'
[void](New-Item -ItemType Directory -Path $stateDir -Force)
$env:CLAUDE_SESSION_STATE_DIR = $stateDir
$utf8 = New-Object System.Text.UTF8Encoding($false)
$fail = 0
$MaxMs = 1500
# Shared CI runners load .NET assemblies slowly: there the check is half the hooks' 10 s timeout.
if ($env:CI) { $MaxMs = 5000 }
# Hook budget is measured above bare powershell.exe startup, which alone varies from ~0.3 s to ~0.9 s by machine and load.
$StartupMs = @(1..3 | ForEach-Object { $sw = [Diagnostics.Stopwatch]::StartNew(); powershell.exe -NoProfile -Command 'exit 0'; $sw.Stop(); $sw.ElapsedMilliseconds } | Sort-Object)[1]
Write-Host ('powershell.exe startup baseline: ' + $StartupMs + ' ms')

# Runs a hook with stdin; stdout read as raw UTF-8 so encoding problems show.
function Invoke-Hook {
    param([string]$Script, [string]$StdinText)
    $psi = New-Object Diagnostics.ProcessStartInfo('powershell.exe', ('-NoProfile -ExecutionPolicy Bypass -File "' + $Script + '"'))
    $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8
    $psi.EnvironmentVariables['CLAUDE_SESSION_STATE_DIR'] = $stateDir
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = [Diagnostics.Process]::Start($psi)
    $p.StandardInput.Write($StdinText); $p.StandardInput.Close()
    $o = $p.StandardOutput.ReadToEnd(); $e = $p.StandardError.ReadToEnd(); $p.WaitForExit()
    $sw.Stop()
    return @{ Out = $o; Err = $e; Code = $p.ExitCode; Ms = $sw.ElapsedMilliseconds }
}

function Check {
    param([bool]$Ok, [string]$Name, [string]$Detail)
    if ($Ok) { Write-Host ('PASS  ' + $Name) } else { Write-Host ('FAIL  ' + $Name + '  ' + $Detail) -ForegroundColor Red; $script:fail++ }
}

function Get-Ctx {
    param([string]$Out)
    $o = $Out | ConvertFrom-Json
    return $o.hookSpecificOutput
}

try {
    # 1. End to end: precompact-state writes the state, postcompact-inject injects it.
    $fx = Join-Path $here 'fixtures\precompact\plan-replay.jsonl'
    $pin = (@{ session_id = 'e2e-1'; transcript_path = $fx; hook_event_name = 'PreCompact'; trigger = 'manual' } | ConvertTo-Json -Compress)
    [void](Invoke-Hook $pre $pin)
    $r = Invoke-Hook $hook '{"session_id":"e2e-1","hook_event_name":"SessionStart","source":"compact"}'
    Check ($r.Code -eq 0) 'e2e exit 0' ('code ' + $r.Code)
    Check (($r.Ms - $StartupMs) -lt $MaxMs) "e2e under $MaxMs ms above startup" ([string]$r.Ms + ' ms total')
    $h = $null
    try { $h = Get-Ctx $r.Out } catch { }
    Check ($null -ne $h) 'e2e stdout is JSON' $r.Out
    if ($h) {
        Check ($h.hookEventName -eq 'SessionStart') 'e2e hookEventName SessionStart' $h.hookEventName
        $c = [string]$h.additionalContext
        Check ($c.StartsWith('Session state saved by the precompact-state hook')) 'e2e header first' ''
        Check (-not $c.Contains('The summary must preserve:')) 'e2e drops the PreCompact instruction line' ''
        Check ($c.Contains('4. [>] Open PR')) 'e2e plan step in progress kept' ''
        Check ($c.Contains('Fourth ask: ship it.')) 'e2e last user ask kept' ''
        Check ($c.Contains([string][char]0x2192 + ' cover empty files ' + [char]0x2014 + ' caf' + [char]0xE9)) 'e2e non-ASCII kept' ''
        Check ($c.Contains('agent/widget')) 'e2e branch kept' ''
    }

    # 2. No output when there is nothing to inject.
    $r = Invoke-Hook $hook '{"session_id":"no-such-session","source":"compact"}'
    Check (($r.Code -eq 0) -and ($r.Out.Length -eq 0)) 'missing state file: exit 0, no output' $r.Out
    $r = Invoke-Hook $hook '{"session_id":"e2e-1","source":"startup"}'
    Check (($r.Code -eq 0) -and ($r.Out.Length -eq 0)) 'source startup: no output' $r.Out
    $r = Invoke-Hook $hook ''
    Check (($r.Code -eq 0) -and ($r.Out.Length -eq 0)) 'empty stdin: exit 0, no output' $r.Out
    $r = Invoke-Hook $hook '{not json'
    Check (($r.Code -eq 0) -and ($r.Out.Length -eq 0) -and ($r.Err -match 'failed open')) 'bad JSON: exit 0, stderr note' $r.Err

    # 3. Stale file (> 24 h) is ignored.
    $old = Join-Path $stateDir 'old-1.md'
    [IO.File]::WriteAllText($old, "The summary must preserve:`n## Task list`n1. [>] stale", $utf8)
    (Get-Item $old).LastWriteTime = (Get-Date).AddDays(-2)
    $r = Invoke-Hook $hook '{"session_id":"old-1","source":"compact"}'
    Check ($r.Out.Length -eq 0) 'stale state file ignored' $r.Out

    # 4. Path traversal in session_id cannot escape the state folder.
    [IO.File]::WriteAllText((Join-Path $tmp 'outside.md'), 'SHOULD NOT LEAK', $utf8)
    $r = Invoke-Hook $hook '{"session_id":"..\\outside","source":"compact"}'
    Check (-not $r.Out.Contains('SHOULD NOT LEAK')) 'session_id traversal blocked' $r.Out

    # 5. Cap at 10,000 chars.
    $big = Join-Path $stateDir 'big-1.md'
    [IO.File]::WriteAllText($big, ("The summary must preserve:`n" + ('x' * 20000)), $utf8)
    $r = Invoke-Hook $hook '{"session_id":"big-1","source":"compact"}'
    $h = Get-Ctx $r.Out
    Check (([string]$h.additionalContext).Length -le 10000) 'additionalContext capped at 10,000' ([string]([string]$h.additionalContext).Length)
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($fail -gt 0) { Write-Host ("$fail check(s) failed") -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed'
exit 0
