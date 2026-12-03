# precompact-state.Tests.ps1 - unit test for hooks\precompact-state.ps1.
# Run:  powershell.exe -NoProfile -File tests\precompact-state.Tests.ps1
#   -UpdateGolden     rewrite tests\fixtures\precompact\expected\*.md from the current output (review the diff!)
#   -RealTranscripts  also time the hook on the 3 largest local transcripts (never committed)
# Fixtures are synthetic. Fake secrets are assembled here at runtime so gitleaks never sees one.
param([switch]$UpdateGolden, [switch]$RealTranscripts)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$hook = Join-Path $here '..\hooks\precompact-state.ps1'
$fx = Join-Path $here 'fixtures\precompact'
$exp = Join-Path $fx 'expected'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('precompact-test-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tmp)
$stateDir = Join-Path $tmp 'state'
$env:CLAUDE_SESSION_STATE_DIR = $stateDir
$MaxMs = 1500
# Shared CI runners load .NET assemblies slowly: there the check is half the hooks' 10 s timeout.
if ($env:CI) { $MaxMs = 5000 }
$fail = 0
# Hook budget is measured above bare powershell.exe startup, which alone varies from ~0.3 s to ~0.9 s by machine and load.
$StartupMs = @(1..3 | ForEach-Object { $sw = [Diagnostics.Stopwatch]::StartNew(); powershell.exe -NoProfile -Command 'exit 0'; $sw.Stop(); $sw.ElapsedMilliseconds } | Sort-Object)[1]
Write-Host ('powershell.exe startup baseline: ' + $StartupMs + ' ms')

function Invoke-Hook {
    param([string]$StdinText)
    $ErrorActionPreference = 'Continue'   # the hook's stderr note must not throw here
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $out = $StdinText | powershell.exe -NoProfile -ExecutionPolicy Bypass -File $hook 2>&1
    $code = $LASTEXITCODE
    $sw.Stop()
    return @{ Out = (($out | ForEach-Object { [string]$_ }) -join "`n"); Code = $code; Ms = $sw.ElapsedMilliseconds }
}

function Check {
    param([bool]$Ok, [string]$Name, [string]$Detail)
    if ($Ok) { Write-Host ('PASS  ' + $Name) } else { Write-Host ('FAIL  ' + $Name + '  ' + $Detail) -ForegroundColor Red; $script:fail++ }
}

# Fake secrets, built so no literal key sits in the repo.
$fakes = @{
    '__FAKE_GH__'     = ('gh' + 'p_' + ('A1b2C3d4E5' * 4))
    '__FAKE_ANT__'    = ('sk-' + 'ant-' + ('x9Y8z7W6v5' * 3))
    '__FAKE_BEARER__' = ('eyFakeBearer' + '0123456789abcdef')
    '__FAKE_PW__'     = ('hunter' + '2-not-real')
}

try {
    foreach ($name in @('plan-replay', 'ask-open', 'redact', 'cli-tasks', 'text-plan')) {
        $text = [IO.File]::ReadAllText((Join-Path $fx ($name + '.jsonl')))
        foreach ($k in $fakes.Keys) { $text = $text.Replace($k, $fakes[$k]) }
        $tp = Join-Path $tmp ($name + '.jsonl')
        [IO.File]::WriteAllText($tp, $text, (New-Object System.Text.UTF8Encoding($false)))

        $sid = 'fx-' + $name
        $stdin = (@{ session_id = $sid; transcript_path = $tp; cwd = 'C:\nowhere'; hook_event_name = 'PreCompact'; trigger = 'auto'; custom_instructions = $null } | ConvertTo-Json -Compress)
        $r = Invoke-Hook $stdin
        $stateFile = Join-Path $stateDir ($sid + '.md')

        Check ($r.Code -eq 0) "$name exit 0" ('code ' + $r.Code)
        Check (($r.Ms - $StartupMs) -lt $MaxMs) "$name under $MaxMs ms above startup" ([string]$r.Ms + ' ms total')
        Check (Test-Path $stateFile) "$name state file written" $stateFile
        if (-not (Test-Path $stateFile)) { continue }
        $got = [IO.File]::ReadAllText($stateFile)
        Check ($r.Out.StartsWith('The summary must preserve:')) "$name stdout has summary instructions" ''
        foreach ($v in $fakes.Values) { Check (-not $got.Contains($v)) "$name no fake secret ($($v.Substring(0,4))...) in state" '' }
        Check (-not $r.Out.Contains($fakes['__FAKE_GH__'])) "$name no fake secret in stdout" ''
        if ($name -eq 'plan-replay') {
            # Read stdout as raw UTF-8 bytes (a PowerShell pipe would re-decode and hide OEM mangling).
            $psi = New-Object Diagnostics.ProcessStartInfo('powershell.exe', ('-NoProfile -ExecutionPolicy Bypass -File "' + $hook + '"'))
            $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
            $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
            $pr = [Diagnostics.Process]::Start($psi)
            $pr.StandardInput.Write($stdin); $pr.StandardInput.Close()
            $raw = $pr.StandardOutput.ReadToEnd(); $pr.WaitForExit()
            Check ($got.Contains([string][char]0x2192 + ' cover empty files ' + [char]0x2014 + ' caf' + [char]0xE9)) 'plan-replay non-ASCII kept in state file' ''
            Check ($raw.Contains([string][char]0x2192 + ' cover empty files ' + [char]0x2014 + ' caf' + [char]0xE9)) 'plan-replay non-ASCII kept in stdout (UTF-8)' ''
        }

        $golden = Join-Path $exp ($name + '.md')
        if ($UpdateGolden) {
            if (-not (Test-Path $exp)) { [void](New-Item -ItemType Directory -Path $exp) }
            [IO.File]::WriteAllText($golden, $got, (New-Object System.Text.UTF8Encoding($false)))
            Write-Host ('wrote ' + $golden)
        } else {
            $want = [IO.File]::ReadAllText($golden).Replace("`r`n", "`n")
            Check ($got -eq $want) "$name matches expected\$name.md" 'run with -UpdateGolden and diff to see the change'
        }
    }

    # Fail-open cases
    $r = Invoke-Hook ''
    Check ($r.Code -eq 0) 'empty stdin exits 0' ('code ' + $r.Code)
    $r = Invoke-Hook '{not json'
    Check ($r.Code -eq 0) 'bad JSON exits 0' ('code ' + $r.Code)
    $r = Invoke-Hook ('{"session_id":"x","transcript_path":"' + ($tmp -replace '\\', '\\') + '\\missing.jsonl"}')
    Check (($r.Code -eq 0) -and ($r.Out -match 'transcript not found')) 'missing transcript exits 0 with note' $r.Out
    $junk = Join-Path $tmp 'junk.jsonl'
    [IO.File]::WriteAllText($junk, "garbage line`n{""type"":""user"",broken`n")
    $r = Invoke-Hook ('{"session_id":"junk","transcript_path":"' + ($junk -replace '\\', '\\') + '"}')
    Check ($r.Code -eq 0) 'corrupt transcript exits 0' ('code ' + $r.Code)

    if ($RealTranscripts) {
        $proj = Join-Path $env:USERPROFILE '.claude\projects'
        $big = Get-ChildItem $proj -Recurse -Filter *.jsonl | Sort-Object Length -Descending | Select-Object -First 3
        foreach ($b in $big) {
            $stdin = (@{ session_id = 'real-' + $b.BaseName; transcript_path = $b.FullName; trigger = 'auto' } | ConvertTo-Json -Compress)
            $r = Invoke-Hook $stdin
            $mb = [Math]::Round($b.Length / 1MB, 1)
            # Real transcripts get 1.2 s above startup: reading costs ~6 ms/MB up to the 64 MB cap.
            Check (($r.Code -eq 0) -and (($r.Ms - $StartupMs) -lt 1200)) ("real transcript $mb MB under 1200 ms above startup") ([string]$r.Ms + ' ms')
            Write-Host ('      ' + $b.Name + ': ' + $r.Ms + ' ms, ' + $mb + ' MB')
        }
    }
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($fail -gt 0) { Write-Host ("$fail check(s) failed") -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed'
exit 0
