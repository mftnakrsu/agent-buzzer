#!/usr/bin/env pwsh
<#
    agent-buzzer test suite for buzzer.ps1.

    tests/run.sh is the thorough one; this covers the same silence rules on
    Windows so the port cannot quietly rot. No Pester, no modules:

        pwsh -File tests/run.ps1

    Like the bash suite, it fakes the outside world with the environment
    variables buzzer.ps1 already reads: BUZZER_HOME, BUZZER_DRY_RUN,
    BUZZER_FAKE_FRONTMOST ("-" = undetectable) and BUZZER_FAKE_NOW.
#>

Set-StrictMode -Off
$ErrorActionPreference = 'Continue'

$root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$buzzer = Join-Path $root 'buzzer.ps1'

# Hooks are launched as a real process with real stdin, the way Claude Code
# launches them. Piping to a script inside this session would go to the
# PowerShell pipeline instead, which is not the path under test.
$psExe = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh' } else { 'powershell' }
$script:passed = 0
$script:failed = 0
$script:failures = @()
$script:errors = @()
$script:state = ''

function Start-TestCase {
    $script:errors = @()
    $script:state = Join-Path ([IO.Path]::GetTempPath()) ("buzzer-test-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path (Join-Path $script:state 'marks') | Out-Null
    $bird = Join-Path (Join-Path $root 'sounds') 'bird.wav'
    @"
enabled=true
threshold_seconds=30
volume=0.7
quiet_hours=false
quiet_start=23:00
quiet_end=08:00
terminal_app=
done_enabled=true
done_sound=$bird
done_volume=
done_repeat=1
waiting_enabled=true
waiting_sound=$bird
waiting_volume=
waiting_repeat=2
error_enabled=true
error_sound=$bird
error_volume=
error_repeat=1
subagent_enabled=true
subagent_sound=$bird
subagent_volume=0.35
subagent_repeat=1
"@ | Set-Content -LiteralPath (Join-Path $script:state 'config') -Encoding UTF8

    $env:BUZZER_HOME = $script:state
    $env:BUZZER_DRY_RUN = '1'
    $env:BUZZER_FAKE_FRONTMOST = '-'
    $env:BUZZER_FAKE_NOW = ''
    $env:TERM_PROGRAM = ''
}

function Stop-TestCase {
    Remove-Item -LiteralPath $script:state -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item Env:\BUZZER_DRY_RUN -ErrorAction SilentlyContinue
    Remove-Item Env:\BUZZER_FAKE_FRONTMOST -ErrorAction SilentlyContinue
    Remove-Item Env:\BUZZER_FAKE_NOW -ErrorAction SilentlyContinue
}

function Add-Failure {
    param([string]$Message)
    $script:errors += $Message
}

function Invoke-TestCase {
    param([string]$Name, [scriptblock]$Body)
    Start-TestCase
    try {
        & $Body
    } catch {
        Add-Failure "threw: $_"
    }
    Stop-TestCase
    if ($script:errors.Count -eq 0) {
        $script:passed++
        Write-Host "  ok   $Name" -ForegroundColor Green
    } else {
        $script:failed++
        $script:failures += $Name
        Write-Host "  FAIL $Name" -ForegroundColor Red
        foreach ($e in $script:errors) { Write-Host "       $e" -ForegroundColor Red }
    }
}

# --- driving buzzer.ps1 ----------------------------------------------------

function Invoke-Buzzer {
    param([string]$Payload)
    return ($Payload | & $psExe -NoProfile -File $buzzer @args 2>&1 | Out-String)
}

function Invoke-Hook {
    param([string]$EventName, [string]$SessionId = '')
    $payload = '{"session_id":"' + $SessionId + '","hook_event_name":"Stop"}'
    Invoke-Buzzer -Payload $payload 'hook' $EventName | Out-Null
}

function Invoke-Cli {
    & $buzzer @args 2>&1 | Out-String
}

function Set-Mark {
    param([string]$SessionId, [int]$SecondsAgo)
    $epoch = [int64]([DateTimeOffset]::UtcNow).ToUnixTimeSeconds() - $SecondsAgo
    Set-Content -LiteralPath (Join-Path (Join-Path $script:state 'marks') $SessionId) -Value $epoch
}

function Add-Config {
    param([string]$Key, [string]$Value)
    Add-Content -LiteralPath (Join-Path $script:state 'config') -Value "$Key=$Value"
}

function Get-PlayedContent {
    $p = Join-Path $script:state 'played'
    if (Test-Path -LiteralPath $p) { return (Get-Content -LiteralPath $p -Raw) }
    return ''
}

function Clear-Played {
    Remove-Item -LiteralPath (Join-Path $script:state 'played') -Force -ErrorAction SilentlyContinue
}

function Get-LastReason {
    $p = Join-Path $script:state 'log'
    if (-not (Test-Path -LiteralPath $p)) { return 'no log' }
    $m = [regex]::Matches((Get-Content -LiteralPath $p -Raw), 'reason="([^"]*)"')
    if ($m.Count -eq 0) { return 'no reason logged' }
    return $m[$m.Count - 1].Groups[1].Value
}

function Assert-Played {
    param([string]$EventName = '')
    $content = Get-PlayedContent
    if (-not $content.Trim()) {
        Add-Failure "expected a sound to play, nothing did (reason: $(Get-LastReason))"
        return
    }
    if ($EventName -and $content -notmatch "(?m)^$EventName\|") {
        Add-Failure "expected event '$EventName' to play, got: $($content.Trim())"
    }
}

function Assert-Silent {
    $content = Get-PlayedContent
    if ($content.Trim()) { Add-Failure "expected silence, but this played: $($content.Trim())" }
}

function Assert-Reason {
    param([string]$Expected)
    $got = Get-LastReason
    if ($got -notlike "*$Expected*") {
        Add-Failure "expected the blocking reason to mention '$Expected', got '$got'"
    }
}

function Assert-Contains {
    param([string]$Expected, [string]$Actual, [string]$Label = 'output')
    if ($Actual -notlike "*$Expected*") {
        Add-Failure "$Label should contain '$Expected', got: $Actual"
    }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Label = 'values')
    if ("$Expected" -ne "$Actual") { Add-Failure "${Label}: expected '$Expected', got '$Actual'" }
}

# --- tests ----------------------------------------------------------------

Write-Host "agent-buzzer tests (PowerShell)  $buzzer"
Write-Host ''

if (-not (Test-Path -LiteralPath (Join-Path (Join-Path $root 'sounds') 'bird.wav'))) {
    Write-Host 'error: sounds/bird.wav is missing — run: python3 tools/make-sounds.py' -ForegroundColor Red
    exit 1
}

Invoke-TestCase 'long turn plays' {
    Set-Mark 'abc123' 120
    Invoke-Hook 'done' 'abc123'
    Assert-Played 'done'
}

Invoke-TestCase 'short turn stays silent' {
    Set-Mark 'abc123' 5
    Invoke-Hook 'done' 'abc123'
    Assert-Silent
    Assert-Reason 'turn too short'
}

Invoke-TestCase 'the threshold boundary is exact' {
    # Exactly at the threshold is not "shorter than", so it plays. The real clock
    # has moved on by the time the hook reads it, so this one stands still. It is
    # an alias, because PowerShell looks for those before it looks for functions.
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $frozen = Join-Path $script:state 'frozen.ps1'
    Set-Content -LiteralPath $frozen -Value @"
function Get-FrozenSecond { $now }
Set-Alias -Name Get-EpochSecond -Value Get-FrozenSecond
& '$buzzer' hook done
"@
    $mark = Join-Path (Join-Path $script:state 'marks') 'abc123'
    Set-Content -LiteralPath $mark -Value ($now - 30)
    '{"session_id":"abc123"}' | & $psExe -NoProfile -File $frozen
    Assert-Played 'done'
    Clear-Played
    Set-Content -LiteralPath $mark -Value ($now - 29)
    '{"session_id":"abc123"}' | & $psExe -NoProfile -File $frozen
    Assert-Silent
    Assert-Reason 'turn too short (29s < 30s)'
}

Invoke-TestCase 'unknown session plays' {
    Invoke-Hook 'done' ''
    Assert-Played 'done'
}

Invoke-TestCase 'missing mark plays' {
    Invoke-Hook 'done' 'never-marked'
    Assert-Played 'done'
}

Invoke-TestCase 'waiting ignores the threshold' {
    Set-Mark 'abc123' 2
    Invoke-Hook 'waiting' 'abc123'
    Assert-Played 'waiting'
}

Invoke-TestCase 'subagent ignores the threshold' {
    Set-Mark 'abc123' 1
    Invoke-Hook 'subagent' 'abc123'
    Assert-Played 'subagent'
}

Invoke-TestCase 'disabled suppresses everything' {
    Add-Config 'enabled' 'false'
    foreach ($e in @('done', 'waiting', 'error', 'subagent')) {
        Set-Mark 'abc123' 999
        Invoke-Hook $e 'abc123'
    }
    Assert-Silent
    Assert-Reason 'disabled globally'
}

Invoke-TestCase 'per-event disable affects only that event' {
    Add-Config 'done_enabled' 'false'
    Invoke-Hook 'done' ''
    Assert-Silent
    Invoke-Hook 'waiting' ''
    Assert-Played 'waiting'
}

Invoke-TestCase 'gate defaults play when keys are omitted' {
    $bird = Join-Path (Join-Path $root 'sounds') 'bird.wav'
    Set-Content -LiteralPath (Join-Path $script:state 'config') -Value @"
volume=0.7
done_sound=$bird
"@ -Encoding UTF8
    $env:BUZZER_FAKE_NOW = '23:30'
    # The threshold default is pinned from below too: a short turn stays
    # silent and names the literal 30s default.
    Set-Mark 'abc123' 5
    Invoke-Hook 'done' 'abc123'
    Assert-Silent
    Assert-Reason '< 30s'
    Clear-Played

    Set-Mark 'abc123' 120
    Invoke-Hook 'done' 'abc123'
    Assert-Played 'done'
}

Invoke-TestCase 'quiet hours off ignores the window' {
    $env:BUZZER_FAKE_NOW = '23:30'
    Invoke-Hook 'done' ''
    Assert-Played 'done'
}

Invoke-TestCase 'quiet hours wrapping midnight: 23:30 is quiet' {
    Add-Config 'quiet_hours' 'true'
    $env:BUZZER_FAKE_NOW = '23:30'
    Invoke-Hook 'done' ''
    Assert-Silent
    Assert-Reason 'quiet hours'
}

Invoke-TestCase 'quiet hours wrapping midnight: 02:00 is quiet' {
    Add-Config 'quiet_hours' 'true'
    $env:BUZZER_FAKE_NOW = '02:00'
    Invoke-Hook 'done' ''
    Assert-Silent
}

Invoke-TestCase 'quiet hours wrapping midnight: 09:00 is not' {
    Add-Config 'quiet_hours' 'true'
    $env:BUZZER_FAKE_NOW = '09:00'
    Invoke-Hook 'done' ''
    Assert-Played 'done'
}

Invoke-TestCase 'quiet hours end boundary is awake' {
    Add-Config 'quiet_hours' 'true'
    $env:BUZZER_FAKE_NOW = '08:00'
    Invoke-Hook 'done' ''
    Assert-Played 'done'
    Clear-Played
    $env:BUZZER_FAKE_NOW = '07:59'
    Invoke-Hook 'done' ''
    Assert-Silent
}

# The CLI refuses this window, but a config file can still hold one. Reading it
# as "always quiet" would silence somebody without a word.
Invoke-TestCase 'equal quiet hours in the config are never quiet' {
    Add-Config 'quiet_hours' 'true'
    Add-Config 'quiet_end' '23:00'
    foreach ($now in @('23:00', '12:00')) {
        Clear-Played
        $env:BUZZER_FAKE_NOW = $now
        Invoke-Hook 'done' ''
        Assert-Played 'done'
    }
}

Invoke-TestCase 'unknown focus plays' {
    $env:TERM_PROGRAM = 'vscode'
    $env:BUZZER_FAKE_FRONTMOST = '-'
    Invoke-Hook 'done' ''
    Assert-Played 'done'
}

Invoke-TestCase 'your terminal frontmost is silent' {
    $env:TERM_PROGRAM = 'vscode'
    $env:BUZZER_FAKE_FRONTMOST = 'Code'
    Invoke-Hook 'done' ''
    Assert-Silent
    Assert-Reason 'frontmost'
}

Invoke-TestCase 'another app frontmost plays' {
    $env:TERM_PROGRAM = 'vscode'
    $env:BUZZER_FAKE_FRONTMOST = 'chrome'
    Invoke-Hook 'done' ''
    Assert-Played 'done'
}

# The two snippets have to agree: a Windows user pasting this should get the
# same four events and the same non-blocking behaviour a macOS user gets.
# Mirrors "the hooks snippet covers every event" / "marks hooks async".
Invoke-TestCase 'the hooks snippet covers every event' {
    $out = Invoke-Cli 'hooks'
    foreach ($ev in @('UserPromptSubmit', 'Stop', 'StopFailure', 'Notification', 'SubagentStop')) {
        Assert-Contains "`"$ev`"" $out 'the hooks snippet'
    }
}

Invoke-TestCase 'the hooks snippet marks hooks async' {
    # Count inside the JSON block only. The prose around it discusses async too,
    # and a test that counts the explanation is measuring the wrong thing.
    # Strip CR first: this runs on Windows, where the snippet comes back with
    # CRLF endings and a search for "{`n" finds nothing at all.
    $out = (Invoke-Cli 'hooks') -replace "`r", ''
    $start = $out.IndexOf("{`n")
    $end = $out.LastIndexOf("`n}")
    if ($start -lt 0 -or $end -le $start) {
        Add-Failure 'could not find a JSON block in the hooks snippet'
        return
    }
    $body = $out.Substring($start, $end - $start)
    $commands = ([regex]::Matches($body, '"type"\s*:\s*"command"')).Count
    $asyncs = ([regex]::Matches($body, '"async"\s*:\s*true')).Count
    Assert-Equal $commands $asyncs 'every command hook should be marked async'
}

# Get-ConfigInt validates the FORMAT (digits only) but not the RANGE, then hard
# casts. A digits-only value above Int32.MaxValue throws, the hook's catch-all
# swallows it, and the turn goes silent — a hand-typed extra zero turning into
# permanent silence is exactly the failure cardinal rule 3 forbids. An
# out-of-range value is invalid, so it must fall back to the default.
Invoke-TestCase 'an out-of-range threshold falls back instead of silencing' {
    Add-Config 'threshold_seconds' '99999999999'
    Set-Mark 'abc123' 120
    Invoke-Hook 'done' 'abc123'
    Assert-Played 'done'
}

# buzzer.sh was fixed for this; the port was not, and it wrote ~2 KB of
# PowerShell error text to stderr — straight into the agent's session, which
# cardinal rule 2 exists to prevent. cron, systemd units and some CI runners
# invoke commands with no HOME. Kept in step with the bash suite's
# "hook survives an unset HOME".
#
# On Windows $HOME comes from USERPROFILE rather than the HOME variable, so
# this cannot be provoked there and the test passes trivially. It is a real
# assertion on macOS and Linux, which is where pwsh reads $env:HOME.
Invoke-TestCase 'hook survives an unset HOME' {
    $savedHome = $env:HOME
    $savedBuzzerHome = $env:BUZZER_HOME
    try {
        Remove-Item Env:\HOME -ErrorAction SilentlyContinue
        Remove-Item Env:\BUZZER_HOME -ErrorAction SilentlyContinue
        $out = ('' | & $psExe -NoProfile -File $buzzer 'hook' 'done' 2>&1 | Out-String)
        if ($out.Trim()) {
            Add-Failure "hook wrote to stdout/stderr with HOME unset: $($out.Trim())"
        }
    } finally {
        if ($savedHome) { $env:HOME = $savedHome }
        if ($savedBuzzerHome) { $env:BUZZER_HOME = $savedBuzzerHome }
    }
}

# The issue template asks people to paste doctor output into a public bug
# report. Home paths carry the username along with it. Kept in step with the
# bash suite's "doctor leaks neither hostname nor home path".
Invoke-TestCase 'doctor abbreviates the home path' {
    # A home of its own with the sounds inside it. A path outside the home has
    # nothing to leak, and on a Windows runner the checkout is outside.
    $fakeHome = Join-Path $script:state 'home'
    New-Item -ItemType Directory -Force -Path "$fakeHome/.agent-buzzer" | Out-Null
    Copy-Item -LiteralPath "$root/sounds/bird.wav" -Destination "$fakeHome/bird.wav"
    Copy-Item -LiteralPath "$root/sounds/bird.wav" -Destination "$fakeHome/bird.mp3"
    # Next to the home, not in it, although the name starts the same.
    $sibling = "$fakeHome-old/bird.wav"
    New-Item -ItemType Directory -Force -Path "$fakeHome-old" | Out-Null
    Copy-Item -LiteralPath "$root/sounds/bird.wav" -Destination $sibling
    Set-Content -LiteralPath "$fakeHome/.agent-buzzer/config" `
        -Value "done_sound=$fakeHome/bird.wav", "waiting_sound=$fakeHome/gone.wav", "error_sound=$fakeHome/bird.mp3", "subagent_sound=$sibling"
    # pwsh takes $HOME from USERPROFILE on Windows and from HOME elsewhere.
    $saved = $env:HOME, $env:USERPROFILE
    try {
        $env:HOME = $env:USERPROFILE = $fakeHome
        Remove-Item Env:\BUZZER_HOME
        $out = Invoke-Buzzer -Payload '' 'doctor'
    } finally {
        $env:HOME, $env:USERPROFILE = $saved
        $env:BUZZER_HOME = $script:state
    }
    if ($out.Replace($sibling, '').Contains($fakeHome)) {
        Add-Failure 'doctor prints the absolute home path; it should abbreviate to ~'
    }
    foreach ($want in @((Join-Path '~' '.agent-buzzer'), '~/bird.wav', '~/gone.wav', '~/bird.mp3', $sibling)) {
        Assert-Contains $want $out 'doctor output'
    }
}

# An app whose name merely contains a terminal's name is a different app.
# "Xcode" contains "code"; treating it as your terminal silences the buzzer at
# exactly the moment you had switched away and needed it. Kept in step with the
# bash suite's "a lookalike app name still plays".
Invoke-TestCase 'a lookalike app name still plays' {
    foreach ($pair in @(
            @('vscode', 'Xcode'),
            @('vscode', 'Barcode Scanner'),
            @('vscode', 'Codebook'),
            @('Apple_Terminal', 'Terminal Pro'),
            @('Hyper', 'Hyperion'),
            @('WarpTerminal', 'Warpinator'))) {
        Clear-Played
        $env:TERM_PROGRAM = $pair[0]
        $env:BUZZER_FAKE_FRONTMOST = $pair[1]
        Invoke-Hook 'done' ''
        if (-not (Get-PlayedContent)) {
            Add-Failure "TERM_PROGRAM=$($pair[0]) with $($pair[1]) frontmost is a different app and must play"
        }
    }
}

Invoke-TestCase 'unset TERM_PROGRAM plays' {
    $env:TERM_PROGRAM = ''
    $env:BUZZER_FAKE_FRONTMOST = 'WindowsTerminal'
    Invoke-Hook 'done' ''
    Assert-Played 'done'
}

# The bash suite puts a fake detector on PATH. Nothing on PATH is involved here,
# but buzzer.ps1 only compiles its BuzzerWin32 when there is none yet, so one
# that is there first stands in for the window manager. It says that this very
# process owns the window in front.
function Invoke-HookWithWindow {
    param([string]$GetForegroundWindow)
    Remove-Item Env:\BUZZER_FAKE_FRONTMOST
    $wrapper = Join-Path $script:state 'window.ps1'
    Set-Content -LiteralPath $wrapper -Value @"
Add-Type -TypeDefinition 'public static class BuzzerWin32 {
    public static System.IntPtr GetForegroundWindow() { $GetForegroundWindow }
    public static uint GetWindowThreadProcessId(System.IntPtr window, out uint owner) { owner = $PID; return 1; }
}'
& '$buzzer' hook done
"@
    return ('' | & $psExe -NoProfile -File $wrapper 2>&1 | Out-String)
}

Invoke-TestCase 'the focus check finds the app in front' {
    Add-Config 'terminal_app' (Get-Process -Id $PID).ProcessName
    Invoke-HookWithWindow 'return (System.IntPtr)1;' | Out-Null
    Assert-Silent
    Assert-Reason 'frontmost'
}

Invoke-TestCase 'a hanging focus detector does not block' {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $out = Invoke-HookWithWindow 'System.Threading.Thread.Sleep(30000); return (System.IntPtr)1;'
    # The whole process counts and not just the decision: the agent waits for it.
    $took = $clock.Elapsed.TotalSeconds
    if ($took -lt 2 -or $took -ge 15) { Add-Failure "the hook took ${took}s; it should give up after two seconds" }
    Assert-Equal 0 $LASTEXITCODE 'hook exit code'
    Assert-Equal '' $out.Trim() 'hook output'
    Assert-Played 'done'
}

Invoke-TestCase 'terminal_app override wins' {
    $env:TERM_PROGRAM = ''
    $env:BUZZER_FAKE_FRONTMOST = 'WindowsTerminal'
    Add-Config 'terminal_app' 'windowsterminal,alacritty'
    Invoke-Hook 'done' ''
    Assert-Silent
}

Invoke-TestCase 'rules short-circuit in the documented order' {
    # Everything blocks at once. Lifting one block at a time has to bring up the
    # next rule in the README, otherwise "which rule blocked it" lies to people.
    Add-Config 'enabled' 'false'
    Add-Config 'done_enabled' 'false'
    Add-Config 'quiet_hours' 'true'
    $env:BUZZER_FAKE_NOW = '23:30'
    $env:TERM_PROGRAM = 'vscode'
    $env:BUZZER_FAKE_FRONTMOST = 'Code'
    foreach ($rule in @(
            @('disabled globally', 'enabled', 'true'), @("event 'done' is off", 'done_enabled', 'true'),
            @('quiet hours', 'quiet_hours', 'false'), @('turn too short', 'threshold_seconds', '0'),
            @('your terminal is frontmost', 'terminal_app', 'other'))) {
        $reason, $key, $lift = $rule
        Set-Mark 'abc123' 1
        Invoke-Hook 'done' 'abc123'
        Assert-Reason $reason
        Assert-Silent
        Add-Config $key $lift
    }
    Set-Mark 'abc123' 1
    Invoke-Hook 'done' 'abc123'
    Assert-Played 'done'
}

Invoke-TestCase 'hook prints nothing and exits 0' {
    Set-Mark 'abc123' 120
    $out = Invoke-Buzzer -Payload '{"session_id":"abc123"}' 'hook' 'done'
    Assert-Equal 0 $LASTEXITCODE 'hook exit code'
    Assert-Equal '' $out.Trim() 'hook output'
}

Invoke-TestCase 'mark prints nothing and exits 0' {
    $out = Invoke-Buzzer -Payload '{"session_id":"s1"}' 'mark'
    Assert-Equal 0 $LASTEXITCODE 'mark exit code'
    Assert-Equal '' $out.Trim() 'mark output'
    if (-not (Test-Path -LiteralPath (Join-Path (Join-Path $script:state 'marks') 's1'))) {
        Add-Failure 'mark should have written marks/s1'
    }
}

Invoke-TestCase 'hook survives a broken config' {
    Set-Content -LiteralPath (Join-Path $script:state 'config') -Value "this is not`n[weird]"
    $out = Invoke-Buzzer -Payload '{"session_id":"x"}' 'hook' 'done'
    Assert-Equal 0 $LASTEXITCODE 'hook exit code'
    Assert-Equal '' $out.Trim() 'hook output'
}

Invoke-TestCase 'unknown event is silent and exits 0' {
    $out = Invoke-Buzzer -Payload '{"session_id":"x"}' 'hook' 'nonsense'
    Assert-Equal 0 $LASTEXITCODE 'hook exit code'
    Assert-Equal '' $out.Trim() 'hook output'
    Assert-Silent
}

Invoke-TestCase 'session id is sanitized' {
    Invoke-Buzzer -Payload '{"session_id":"../../../buzzer-escape"}' 'mark' | Out-Null
    $escaped = Join-Path ([IO.Path]::GetTempPath()) 'buzzer-escape'
    if (Test-Path -LiteralPath $escaped) {
        Remove-Item -LiteralPath $escaped -Force -ErrorAction SilentlyContinue
        Add-Failure 'a session id escaped the marks directory'
    }
    if (-not (Test-Path -LiteralPath (Join-Path (Join-Path $script:state 'marks') 'buzzer-escape'))) {
        Add-Failure 'expected marks/buzzer-escape'
    }
}

Invoke-TestCase 'waiting plays twice' {
    Invoke-Hook 'waiting' ''
    Assert-Contains '|2|' (Get-PlayedContent) 'played record'
}

Invoke-TestCase 'subagent is quieter' {
    Invoke-Hook 'subagent' ''
    Assert-Contains '|0.35|' (Get-PlayedContent) 'played record'
}

Invoke-TestCase 'out-of-range volume falls back' {
    Add-Config 'volume' '11'
    Invoke-Hook 'done' ''
    Assert-Contains '|0.7|' (Get-PlayedContent) 'played record'
}

# Two commands can run at once, and a hook can read the config in the middle of
# one, so this needs real processes. Mirrors the "Concurrent writers" section of
# the bash suite.
Invoke-TestCase 'concurrent config writes are not lost' {
    # A different key each, so whatever is missing at the end was silently
    # dropped. There is no config yet, which puts writing the defaults in the
    # race as well.
    $wanted = [ordered]@{
        'volume 0.11 done' = 'done_volume=0.11'; 'volume 0.22 waiting' = 'waiting_volume=0.22'
        'volume 0.33 error' = 'error_volume=0.33'; 'volume 0.44 subagent' = 'subagent_volume=0.44'
        'disable waiting' = 'waiting_enabled=false'; 'disable error' = 'error_enabled=false'
        'threshold 77' = 'threshold_seconds=77'; 'off' = 'enabled=false'
    }
    $config = Join-Path $script:state 'config'
    Remove-Item -LiteralPath $config
    $gate = Join-Path $script:state 'gate'
    # They wait for each other behind a gate, because processes started one
    # after the other hardly ever collide. New-Item looks for an item first and
    # creates it second. The stand-in holds that window open, so a lock made
    # with New-Item loses writes every time and not now and then.
    Set-Content -LiteralPath "$gate.ps1" -Value @'
$gate, $buzzer = $args[0, 1]
$command = @($args[2..($args.Count - 1)])
function New-Item {
    param([string]$ItemType, [string]$Path, [switch]$Force)
    if (-not $Force -and (Test-Path -LiteralPath $Path)) { throw "$Path already exists" }
    Start-Sleep -Milliseconds 300
    Microsoft.PowerShell.Management\New-Item -ItemType $ItemType -Path $Path -Force
}
Set-Content -LiteralPath "$gate.ready.$PID" -Value ''
while (-not (Test-Path -LiteralPath $gate)) { Start-Sleep -Milliseconds 2 }
& $buzzer @command *> "$gate.out.$PID"
'@
    $writers = @(foreach ($command in $wanted.Keys) {
            Start-Process -FilePath $psExe -PassThru -NoNewWindow `
                -ArgumentList "-NoProfile -File `"$gate.ps1`" `"$gate`" `"$buzzer`" $command"
        })
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (@(Get-ChildItem -Path "$gate.ready.*").Count -lt $writers.Count -and $clock.Elapsed.TotalSeconds -lt 60) {
        Start-Sleep -Milliseconds 20
    }
    Set-Content -LiteralPath $gate -Value ''

    # Meanwhile, read: a half-written file has lost its last line. A file that
    # cannot be opened is no evidence, Windows refuses that during the swap.
    $torn = 0
    while (@($writers | Where-Object { -not $_.HasExited }).Count) {
        try { $text = [IO.File]::ReadAllText($config) } catch { continue }
        if ($text.TrimEnd() -notlike '*subagent_repeat=1') { $torn++ }
    }
    if ($torn) { Add-Failure "a reader found a half-written config $torn time(s)" }

    $lines = @(Get-Content -LiteralPath $config)
    foreach ($want in $wanted.Values) {
        if (@($lines -eq $want).Count -ne 1) { Add-Failure "a concurrent write was lost: $want" }
    }
    $litter = @(Get-ChildItem -Path "${config}?*").Name
    if ($litter) { Add-Failure "left behind: $litter" }
    if ($script:errors) { Get-Content -Path "$gate.out.*" | ForEach-Object { Add-Failure $_ } }
}

# Exact where a race would depend on timing: a reader that already has the file
# open keeps the old one whole when a new one is swapped in, and loses it when
# the file is rewritten in place.
Invoke-TestCase 'config and log are swapped, not rewritten in place' {
    Set-Content -LiteralPath (Join-Path $script:state 'log') -Value (1..160 | ForEach-Object { "2020-01-01T00:00:00+00:00 seed $_" })
    foreach ($case in @(@('config', { Invoke-Cli 'threshold' '99' }), @('log', { Invoke-Hook 'done' '' }))) {
        $name, $write = $case
        $path = Join-Path $script:state $name
        $before = Get-Content -LiteralPath $path -Raw
        $reader = New-Object IO.StreamReader([IO.File]::Open($path, 'Open', 'Read', 'ReadWrite, Delete'))
        & $write | Out-Null
        $kept = $reader.ReadToEnd()
        $reader.Dispose()
        if (-not $kept.StartsWith($before, 'Ordinal')) { Add-Failure "the $name was rewritten in place" }
        if ((Get-Content -LiteralPath $path -Raw).StartsWith($before, 'Ordinal')) { Add-Failure "the $name was not rewritten at all" }
    }
}

Invoke-TestCase 'a held config lock is never walked past' {
    # However old it looks. Deliberately slow: it waits out the full timeout to
    # prove that the writer gives up rather than takes.
    $lock = Join-Path $script:state 'config.lock'
    Set-Content -LiteralPath $lock -Value ''
    (Get-Item -LiteralPath $lock).LastWriteTime = (Get-Date).AddHours(-1)
    $out = (& $buzzer 'threshold' '99' 2>&1 | ForEach-Object { "$_" }) -join ' '
    if ((Get-Content -LiteralPath (Join-Path $script:state 'config')) -contains 'threshold_seconds=99') {
        Add-Failure 'the write went through although somebody else held the lock'
    }
    if (-not (Test-Path -LiteralPath $lock)) { Add-Failure "the holder's lock was deleted out from under it" }
    # Said out loud, with the name of the thing to remove by hand.
    Assert-Contains 'another buzzer is writing the config' $out 'a refused write'
    Assert-Contains 'config.lock' $out 'a refused write'
}

Invoke-TestCase 'a hook does not wait for the config lock' {
    # Without a config a hook writes the defaults, which takes the lock. A lock
    # that somebody left behind must not cost every turn the whole timeout.
    Remove-Item -LiteralPath (Join-Path $script:state 'config')
    Set-Content -LiteralPath (Join-Path $script:state 'config.lock') -Value ''
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Invoke-Hook 'done' ''
    if ($clock.Elapsed.TotalSeconds -ge 5) { Add-Failure "the hook took $($clock.Elapsed.TotalSeconds)s" }
    Assert-Played 'done'
    # Nor may it write them anyway: the holder could be saving a setting.
    if (Test-Path -LiteralPath (Join-Path $script:state 'config')) { Add-Failure 'the defaults were written past a held lock' }
}

Invoke-TestCase 'a refused config write reports failure' {
    # Every command that writes the config, against a config that cannot be
    # written. None of them may say that it worked, or exit 0.
    $config = Join-Path $script:state 'config'
    Remove-Item -LiteralPath $config
    New-Item -ItemType Directory -Path $config | Out-Null
    foreach ($command in @(
            @('on'), @('off'), @('enable', 'done'), @('disable', 'done'), @('threshold', '5'),
            @('volume', '0.5'), @('volume', '0.5', 'done'), @('set', 'done', 'bird.wav'), @('config', 'volume', '0.5'),
            @('quiet-hours', 'on'), @('quiet-hours', 'off'), @('quiet-hours', '22:00', '07:00'))) {
        $out = & $buzzer @command 2>$null | Out-String
        if ($LASTEXITCODE -ne 1 -or $out.Trim()) {
            Add-Failure "'$command' claimed success: exit $LASTEXITCODE, output '$($out.Trim())'"
        }
    }
    if (Test-Path -LiteralPath "$config.lock") { Add-Failure 'a refused write left its lock behind' }
}

Invoke-TestCase 'status agrees with the hook' {
    Add-Config 'quiet_hours' 'true'
    $env:BUZZER_FAKE_NOW = '23:30'
    $status = Invoke-Cli 'status'
    Assert-Contains 'silent' $status 'status output'
    Assert-Contains 'quiet hours' $status 'status output'
    Invoke-Hook 'done' ''
    Assert-Silent
}

Invoke-TestCase 'set rejects an unknown event' {
    $out = Invoke-Cli 'set' 'nosuchevent' 'bird.wav'
    Assert-Contains 'done' $out 'error message'
    Assert-Contains 'subagent' $out 'error message'
}

# The command must exit the way it does for any other invalid value, name a way
# out, and leave the config alone.
function Assert-EmptyWindowRefused {
    $config = Join-Path $script:state 'config'
    $before = Get-Content -LiteralPath $config -Raw
    # "$_" is the bare message. Out-String would wrap it to the terminal's width.
    $out = (& $buzzer @args 2>&1 | ForEach-Object { "$_" }) -join ' '
    Assert-Equal 1 $LASTEXITCODE "exit code of '$args'"
    Assert-Contains 'buzzer.ps1 quiet-hours <from> <to>' $out "message of '$args'"
    if ((Get-Content -LiteralPath $config -Raw) -cne $before) {
        Add-Failure "'$args' changed the config: $((Select-String -LiteralPath $config -Pattern '^quiet_').Line -join ' ')"
    }
}

Invoke-TestCase 'an empty quiet window is refused' {
    # The config runs from 23:00 to 08:00. Setting one end at a time gets to an
    # empty window too, and 8:00 is the same time as 08:00.
    Assert-EmptyWindowRefused 'quiet-hours' '23:00' '23:00'
    Assert-EmptyWindowRefused 'quiet-hours' '8:00' '08:00'
    Assert-EmptyWindowRefused 'config' 'quiet_start' '8:00'
    Assert-EmptyWindowRefused 'config' 'quiet_end' '23:00'
}

Invoke-TestCase 'an empty quiet window cannot be switched on' {
    Add-Config 'quiet_end' '23:00'
    Assert-EmptyWindowRefused 'quiet-hours' 'on'
    Assert-EmptyWindowRefused 'config' 'quiet_hours' 'Yes'
    # Off, and a different end, are the ways out. Neither may be refused.
    foreach ($command in @(@('config', 'quiet_hours', 'off'), @('config', 'quiet_end', '08:00'), @('quiet-hours', 'on'))) {
        Invoke-Cli @command | Out-Null
        Assert-Equal 0 $LASTEXITCODE "exit code of '$command'"
    }
    Assert-Equal 'true' (Invoke-Cli 'config' 'quiet_hours').Trim() 'quiet_hours'
}

Invoke-TestCase 'doctor names an empty quiet window' {
    if ((Invoke-Cli 'doctor') -like '*EMPTY*') { Add-Failure 'doctor calls 23:00-08:00 an empty window' }
    Add-Config 'quiet_end' '23:00'
    Assert-Contains '23:00-23:00 is EMPTY' (Invoke-Cli 'doctor') 'doctor output'
    # Sounds still play, so this is a warning and not a broken setup.
    Assert-Equal 0 $LASTEXITCODE 'doctor exit code'
}

Invoke-TestCase 'list shows every event' {
    $out = Invoke-Cli 'list'
    foreach ($e in @('done', 'waiting', 'error', 'subagent')) {
        Assert-Contains $e $out 'list output'
    }
}

Invoke-TestCase 'nothing ever writes settings.json' {
    $fakeHome = Join-Path $script:state 'fakehome'
    New-Item -ItemType Directory -Force -Path (Join-Path $fakeHome '.claude') | Out-Null
    $settings = Join-Path (Join-Path $fakeHome '.claude') 'settings.json'
    Set-Content -LiteralPath $settings -Value '{"model":"opus"}'
    $before = Get-Content -LiteralPath $settings -Raw
    $realHome = $env:HOME
    $env:HOME = $fakeHome
    try {
        Invoke-Cli 'on' | Out-Null
        Invoke-Cli 'hooks' | Out-Null
        Invoke-Cli 'status' | Out-Null
        Invoke-Cli 'doctor' | Out-Null
        Invoke-Buzzer -Payload '{"session_id":"x"}' 'mark' | Out-Null
        Invoke-Buzzer -Payload '{"session_id":"x"}' 'hook' 'done' | Out-Null
    } finally {
        $env:HOME = $realHome
    }
    Assert-Equal $before (Get-Content -LiteralPath $settings -Raw) 'settings.json contents'
}

Write-Host ''
if ($script:failed -eq 0) {
    Write-Host "all good: $script:passed passed" -ForegroundColor Green
    exit 0
}
Write-Host "failures: $script:passed passed, $script:failed failed" -ForegroundColor Red
foreach ($f in $script:failures) { Write-Host "  $f" -ForegroundColor Red }
exit 1
