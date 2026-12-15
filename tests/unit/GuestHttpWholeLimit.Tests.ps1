#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# GUEST-HTTP-WHOLE-LIMIT-1: every HTTP read inside a customer's machine has
# ONE limit for the whole answer, headers and body.
#
# Before: Install-ManaDriver.ps1 downloaded with WebClient.DownloadFile, which
# has no time limit; Test-Imds.ps1 set HttpWebRequest.Timeout, which Microsoft
# says does not govern a read of the response stream (that is
# ReadWriteTimeout, 300 seconds, for ONE read); Test-ManaReady.ps1 closed the
# response with its body unread; and the Linux scripts' wget fallback had
# --timeout, which the wget manual calls "idle time" that "does not directly
# affect the duration of the entire download", with 20 tries. A server that
# sends its headers and then stops, or sends one byte now and then, held the
# machine's check or preparation until the Run Command limit (90 minutes).
#
# These tests RUN the guest scripts' own functions against a local HTTP server
# that answers in each of those ways: the Windows functions under Windows
# PowerShell 5.1 (powershell.exe) when it is here, the Linux functions under
# the test bash (tests/unit/_TestBash.ps1). Only the host of the address and
# the length of a limit or a loop are changed, and each change is checked to
# have applied. Every run has a bound of its own, so a limit that is gone
# shows as a test that fails, never as a test that waits.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot '_TestBash.ps1')
    $script:ghBash = Get-VmfTestBash
    $script:ghHasBash = $false
    $script:ghHasWget = $false
    if ($script:ghBash) {
        # A probe that reads nothing (a slow first start of WSL was seen once)
        # is asked again, so a test bash that has the tools never skips.
        $probe = 'echo probe; command -v perl >/dev/null && echo perl; command -v wget >/dev/null && command -v timeout >/dev/null && echo wget'
        $tools = ''
        foreach ($try in 1..3) {
            $tools = "$(Invoke-VmfTestBash -ArgumentList @('-c', $probe) 2>$null)"
            if ($tools -match 'probe') { break }
        }
        $script:ghHasBash = $tools -match 'perl'
        $script:ghHasWget = $script:ghHasBash -and $tools -match 'wget'
    }
}

BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    Import-Module (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    Block-VmfAzureCalls -TestFile $PSCommandPath
    . (Join-Path $PSScriptRoot '_TempWork.ps1')
    . (Join-Path $PSScriptRoot '_TestBash.ps1')
    . (Join-Path $PSScriptRoot '_CodeOnly.ps1')
    $script:work = New-VmfTestTemp -Prefix 'ghttp'
    $script:winDir = Join-Path $script:repoRoot 'src' 'guest' 'windows'
    $script:linDir = Join-Path $script:repoRoot 'src' 'guest' 'linux'

    # Windows PowerShell 5.1 when it is here (the interpreter Run Command
    # uses), so a pwsh-only construct fails the way it would in a guest.
    $winPs = Get-Command powershell.exe -ErrorAction SilentlyContinue
    $script:shell = if ($winPs) { $winPs.Source } else { (Get-Process -Id $PID).Path }

    # A local HTTP server with four ways to answer:
    #   ok       a whole answer (a body like the Instance Metadata Service's);
    #   headers  the status line and headers, then nothing, connection open;
    #   trickle  the headers and the start of the body, then one byte each
    #            200 ms, so every single read gets data and never times out;
    #   smalltrickle  the same, with a body of 400 bytes;
    #   late     waits LateMs, then sends the headers and nothing more: a
    #            limit that starts again after the headers ends late;
    #   silent   reads the request and sends nothing.
    # One thread for each connection; Dispose closes every connection.
    if (-not ('VmfGuestHttpStallServer' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;

public sealed class VmfGuestHttpStallServer : IDisposable
{
    public const string Body = "{\"vmSize\":\"Standard_D2s_v5\",\"securityProfile\":{\"securityType\":\"TrustedLaunch\"}}";
    readonly TcpListener listener;
    readonly string mode;
    readonly List<TcpClient> clients = new List<TcpClient>();
    volatile bool stopped;
    int requests;

    readonly int lateMs;

    public VmfGuestHttpStallServer(string mode) : this(mode, 0) { }

    public VmfGuestHttpStallServer(string mode, int lateMs)
    {
        this.mode = mode;
        this.lateMs = lateMs;
        listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        Thread t = new Thread(AcceptLoop);
        t.IsBackground = true;
        t.Start();
    }

    public int Port { get { return ((IPEndPoint)listener.LocalEndpoint).Port; } }
    public int Requests { get { return Volatile.Read(ref requests); } }

    void AcceptLoop()
    {
        while (!stopped)
        {
            TcpClient c;
            try { c = listener.AcceptTcpClient(); } catch { return; }
            lock (clients) { clients.Add(c); }
            Thread t = new Thread(() => Serve(c));
            t.IsBackground = true;
            t.Start();
        }
    }

    static void Send(NetworkStream s, string text)
    {
        byte[] b = Encoding.ASCII.GetBytes(text);
        s.Write(b, 0, b.Length);
        s.Flush();
    }

    void Serve(TcpClient c)
    {
        try
        {
            NetworkStream s = c.GetStream();
            StringBuilder head = new StringBuilder();
            byte[] one = new byte[1];
            while (!head.ToString().EndsWith("\r\n\r\n"))
            {
                if (s.Read(one, 0, 1) <= 0) { return; }
                head.Append((char)one[0]);
            }
            Interlocked.Increment(ref requests);
            if (mode == "silent") { Hold(); return; }
            if (mode == "late")
            {
                Thread.Sleep(lateMs);
                Send(s, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 100000\r\n\r\n");
                Hold();
                return;
            }
            if (mode == "ok")
            {
                Send(s, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " + Body.Length + "\r\nConnection: close\r\n\r\n" + Body);
                return;
            }
            // smalltrickle: a body of 400 bytes, so the rest of it is small
            // enough that a close of the answer may wait to read it.
            Send(s, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " + (mode == "smalltrickle" ? "400" : "100000") + "\r\n\r\n");
            if (mode == "headers") { Hold(); return; }
            Send(s, "{\"vmSize\":\"Standard_D2s_v5\",");
            while (!stopped)
            {
                Thread.Sleep(200);
                Send(s, " ");
            }
        }
        catch { }
        finally { try { c.Close(); } catch { } }
    }

    void Hold() { while (!stopped) { Thread.Sleep(50); } }

    public void Dispose()
    {
        stopped = true;
        try { listener.Stop(); } catch { }
        lock (clients) { foreach (TcpClient c in clients) { try { c.Close(); } catch { } } }
    }
}
'@
    }
    $script:servers = [System.Collections.Generic.List[object]]::new()
    function script:New-GhServer([string]$Mode, [int]$LateMs = 0) {
        $srv = [VmfGuestHttpStallServer]::new($Mode, $LateMs)
        $script:servers.Add($srv)
        return $srv
    }

    # GUEST-HTTP-LATE-HEADERS-BOUND-FLAKY-1: the code a timed run puts before
    # its stopwatch. The first request of a process loads System.Net and its
    # configuration, and the first throw loads the error types; under load
    # that took up to 0.8 seconds of the window (measured with every processor
    # busy). One whole request to a server of its own, and one throw, warm
    # those paths, so the stopwatch times the limit and not the start-up. The
    # server of the test counts no request of it.
    function script:Get-GhWarmCode {
        $warm = New-GhServer 'ok'
        @'
try { $null = Invoke-HttpGetWithLimit -Uri 'http://127.0.0.1:__WARMPORT__/warm' -LimitMs 10000 } catch { $null = $_ }
try { throw 'warm' } catch { $null = $_ }
'@.Replace('__WARMPORT__', [string]$warm.Port)
    }

    # A guest script's own functions and $script: constants, without its main
    # block - the way ManaWindowsDriver.Tests.ps1 lifts them.
    function script:Get-GhLifted([string]$Name) {
        $path = Join-Path $script:winDir $Name
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        (@($ast.EndBlock.Statements | Where-Object {
                    $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -or
                    ($_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -like '$script:*')
                }) | ForEach-Object { $_.Extent.Text }) -join "`r`n"
    }
    # One text change in what a test runs; it must apply, or the test would
    # prove nothing.
    function script:Set-GhText([string]$Text, [string]$Old, [string]$New) {
        if ($Text.IndexOf($Old, [System.StringComparison]::Ordinal) -lt 0) { throw "the text '$Old' is not in the code: the change did not apply" }
        $Text.Replace($Old, $New)
    }

    # Runs code under Windows PowerShell, with a bound: a run that does not end
    # in $BoundMs is stopped, and the result says Killed. The bound holds the
    # start and the end of powershell.exe too: with 16 busy processes and four
    # groups of tests at once a whole run took up to 11.3 seconds where its
    # requests took 4 to 7, and with 32 busy processes a bound of 25 seconds
    # stopped correct runs (GUEST-HTTP-LATE-HEADERS-BOUND-FLAKY-1). A limit that is gone still holds a run
    # past 60 seconds (a mutation with the Test-ManaReady limit gone was stopped
    # at 60 in each case of a server that never ends the answer).
    function script:Invoke-GhWinPs([string]$Code, [int]$BoundMs = 60000) {
        $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
        $file = Join-Path $script:work "run-$id.ps1"
        [System.IO.File]::WriteAllText($file, $Code, [System.Text.UTF8Encoding]::new($true))
        $psi = [System.Diagnostics.ProcessStartInfo]::new($script:shell)
        foreach ($a in @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $file)) { $psi.ArgumentList.Add($a) }
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $proc = [System.Diagnostics.Process]::Start($psi)
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $killed = -not $proc.WaitForExit($BoundMs)
        if ($killed) { $proc.Kill($true); $proc.WaitForExit() }
        $out = $outTask.Result
        $last = @($out -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1
        $doc = $null
        if (-not $killed -and $last) { $doc = $last | ConvertFrom-Json }
        [pscustomobject]@{ Killed = $killed; Doc = $doc; Out = $out; Err = $errTask.Result }
    }

    # Linux: the local server is tests/linux/http-stall-server.pl, started
    # inside the test bash on 127.0.0.2 (WSL cannot reach a listener on the
    # Windows loopback, and its own 127.0.0.1 is the Windows one in mirrored
    # networking). Same modes as above, and one more: partial - the whole
    # JSON body of the Instance Metadata Service, under a Content-Length that
    # says more is to come. The server logs each request it reads.
    # The bash side: start the server, define the script's functions (or copy
    # the whole script with the address changed), run one call with a bound
    # of 30 seconds, and print what happened.
    #   $1 the guest script  $2 the server mode  $3 the tools on PATH for the
    #   call (all | wget | wgetonly)  $4 call | script  $5... the call
    $harness = @'
#!/bin/bash
set -m
SCRIPT="$1"; MODE="$2"; TOOLS="$3"; HOW="$4"; shift 4
WORK=$(mktemp -d)
GH_ADDR=127.0.0.2 perl "$GH_SERVER" "$MODE" "$WORK/port" >/dev/null 2>&1 &
SRV=$!
# The server stops on every way out of this script, a refusal included.
trap 'kill -TERM -- "-$SRV" 2>/dev/null; kill "$SRV" 2>/dev/null; rm -rf "$WORK"' EXIT
for _ in $(seq 1 100); do [ -s "$WORK/port" ] && break; sleep 0.1; done
PORT=$(cat "$WORK/port")
CALL_PATH="$PATH"
if [ "$TOOLS" != "all" ]; then
    mkdir "$WORK/bin"
    list="bash sed grep head cut tr date sleep cat awk wget"
    [ "$TOOLS" = "wget" ] && list="$list timeout"
    for t in $list; do ln -s "$(command -v "$t")" "$WORK/bin/$t"; done
    CALL_PATH="$WORK/bin"
fi
if [ "$HOW" = "script" ]; then
    sed -e "s#http://169.254.169.254#http://127.0.0.2:$PORT#" -e 's#-ge 70 \]#-ge 1 ]#' "$SCRIPT" > "$WORK/copy.sh"
    grep -q "127.0.0.2:$PORT" "$WORK/copy.sh" || { echo "NOT APPLIED: address"; exit 3; }
    grep -q -- '-ge 1 \]' "$WORK/copy.sh" || { echo "NOT APPLIED: loop"; exit 3; }
    if [ -n "$GH_LIMIT" ]; then
        sed -i "s#^LIMIT=5\$#LIMIT=$GH_LIMIT#" "$WORK/copy.sh"
        grep -q "^LIMIT=$GH_LIMIT\$" "$WORK/copy.sh" || { echo "NOT APPLIED: limit"; exit 3; }
    fi
    run() { PATH="$CALL_PATH" "$(command -v bash)" "$WORK/copy.sh"; }
else
    # Every function of the script: one that starts and ends on one line too.
    eval "$(awk '/^[a-z_]+\(\) \{/{f=1; print; if ($0 ~ /\}[[:space:]]*$/) f=0; next} f{print} f && /^\}/{f=0}' "$SCRIPT")"
    # And the script's number constants (LIMIT=5), which its functions read.
    eval "$(grep -E '^[A-Z_]+=[0-9]+$' "$SCRIPT")"
    # Another limit, to show that a function reads LIMIT and has no number of its own.
    if [ -n "$GH_LIMIT" ]; then LIMIT="$GH_LIMIT"; fi
    URI="http://127.0.0.2:$PORT/metadata/instance/compute?api-version=2023-07-01"
    IMDS_URI="$URI"
    run() { PATH="$CALL_PATH" "$@"; }
fi
START=$(date +%s%N)
# GUEST-HTTP-LATE-HEADERS-BOUND-FLAKY-1: the time of the call alone, read
# with the bash built-in EPOCHREALTIME around it: no fork, no date process
# and no poll of the loop below is in it. Under Git's bash with every
# processor busy those added up to 5 seconds to a call of 5.
( S=$EPOCHREALTIME; run "$@" > "$WORK/out" 2>/dev/null; RC=$?; E=$EPOCHREALTIME; echo "$S $E" > "$WORK/times"; echo $RC > "$WORK/rc" ) &
J=$!
KILLED=0
for _ in $(seq 1 300); do kill -0 "$J" 2>/dev/null || break; sleep 0.1; done
if kill -0 "$J" 2>/dev/null; then kill -TERM -- "-$J" 2>/dev/null; kill -TERM "$J" 2>/dev/null; KILLED=1; fi
wait "$J" 2>/dev/null
END=$(date +%s%N)
# The server writes the held time of an answer that trickles when its next
# write fails, up to 0.4 seconds after the close: wait for it (3 seconds at most).
for _ in $(seq 1 30); do
    [ "$(cat "$WORK/port.held" 2>/dev/null | wc -l)" -ge "$(cat "$WORK/port.log" 2>/dev/null | wc -l)" ] && break
    sleep 0.1
done
kill -TERM -- "-$SRV" 2>/dev/null; kill "$SRV" 2>/dev/null
MS=$(( (END - START) / 1000000 ))
if [ -s "$WORK/times" ]; then
    read -r S E < "$WORK/times"
    S=${S//[.,]/}; E=${E//[.,]/}
    if [ -n "$S" ] && [ -n "$E" ]; then MS=$(( (10#$E - 10#$S) / 1000 )); fi
fi
printf 'killed=%s\nrc=%s\nms=%s\n' "$KILLED" "$(cat "$WORK/rc" 2>/dev/null)" "$MS"
printf 'out=%s\n' "$(tr -d '\n' < "$WORK/out")"
printf 'requests=%s\n' "$(cat "$WORK/port.log" 2>/dev/null | wc -l | tr -d ' ')"
printf 'held=%s\n' "$(cat "$WORK/port.held" 2>/dev/null | tr '\n' ' ')"
'@
    # The ways a Windows guest script could ask a web server other than the
    # helper that this test knows: the .NET types (an XmlDocument or XmlReader
    # loads a URL too), the cmdlets, their aliases (iwr, irm; in Windows
    # PowerShell 5.1 curl and wget are aliases of Invoke-WebRequest), curl.exe,
    # the COM objects (XMLHTTP, WinHttpRequest), certutil, bitsadmin, BITS and
    # sockets. A way not on this list is not caught.
    $script:ghWinHttp = '(?i)WebClient|DownloadFile|DownloadString|DownloadData|OpenRead|GetResponse|WebRequest|HttpClient|Invoke-RestMethod|BitsTransfer|TcpClient|Net\.Sockets|XmlDocument|XmlReader|XMLHTTP|WinHttpRequest|(?<![\w-])(iwr|irm|curl|wget|certutil|bitsadmin)(\.exe)?(?![\w-])'

    # The calls of curl or wget in a Linux guest script outside
    # http_get_limited: a command in any position - the start of a line, after
    # $( ( ; | & ! { or a backtick, after if, then, do, else, while, until,
    # exec, env, command, sudo, or timeout N, after the ) of a case arm, and
    # after NAME=value words (http_proxy= curl) - with or without a path.
    # `command -v curl` is not a call. Code only, so a comment is not a call.
    function script:Get-GhShellHttpCalls([string]$Path) {
        $code = (Get-VmfCodeOnly -Path $Path) -replace "`r", ''
        $code = [regex]::Replace($code, '(?ms)^http_get_limited\(\) \{.*?^\}', '')
        $call = '(?:^|\$\(|`|[;|&(!{)]|\b(?:if|then|do|else|elif|while|until|exec|env|nohup|command|sudo|time)\s|\btimeout\s+\S+\s)\s*(?:[A-Za-z_]\w*=\S*\s+)*(?:\S*/)?(?:curl|wget)(?:\s|$|\))'
        @($code -split "`n" | Where-Object { $_ -match $call } | ForEach-Object { $_.Trim() })
    }

    $perlPath = Join-Path $script:repoRoot 'tests' 'linux' 'http-stall-server.pl'
    $harnessPath = Join-Path $script:work 'harness.sh'
    [System.IO.File]::WriteAllText($harnessPath, $harness.Replace("`r", ''))
    $script:bashServer = ConvertTo-VmfTestBashPath $perlPath
    $script:bashHarness = ConvertTo-VmfTestBashPath $harnessPath

    # MAIN-RED-TIMING-1: the upper bound on the time the server held an
    # answer is the near bound only where the test bash is a real Linux bash
    # (WSL, or Linux itself): the guest scripts run only on Linux. Under Git's
    # bash on Windows (CI's Windows jobs, VMF_TEST_BASH=git) one answer of the
    # 5-second limit was held 9.3 seconds, alone in the group of time bounds
    # (main run 49442423148, public copy share 5). The cause of the 9.3 seconds
    # was not measured. There the bound is wide: 20 seconds for one request,
    # 10.7 above the 9.3 seen; a call with no limit runs to the end of the
    # harness at 30 seconds, and Killed fails it too. Three requests get 24
    # seconds, under the 25-second bound of the whole call. CI's Linux job
    # runs the near bounds on a real Linux bash (tests/linux/guest-http-limit.test.sh).
    function script:Select-GhHeldBound([AllowNull()][string]$Kind, [int]$LinuxMs, [int]$GitMs = 20000) {
        if ($Kind -in 'wsl', 'native') { $LinuxMs } else { $GitMs }
    }
    $script:ghBashKind = [string](Get-VmfTestBash).Kind
    function script:Get-GhHeldBound([int]$LinuxMs, [int]$GitMs = 20000) {
        Select-GhHeldBound -Kind $script:ghBashKind -LinuxMs $LinuxMs -GitMs $GitMs
    }

    function script:Invoke-GhBash([string]$Script, [string]$Mode, [string]$Tools, [string]$How, [string[]]$Call = @(), [string]$Limit = '') {
        $scriptPath = ConvertTo-VmfTestBashPath (Join-Path $script:linDir $Script)
        $raw = Invoke-VmfTestBash -ArgumentList (@($script:bashHarness, $scriptPath, $Mode, $Tools, $How) + $Call) -Environment @{ GH_SERVER = $script:bashServer; GH_LIMIT = $Limit } 2>&1
        $text = @($raw | ForEach-Object { "$_" }) -join "`n"
        $get = { param($k) $m = [regex]::Match($text, "(?m)^$k=(.*)$"); if ($m.Success) { $m.Groups[1].Value.Trim() } else { $null } }
        if ($text -match 'NOT APPLIED') { throw "harness: $text" }
        [pscustomobject]@{ Killed = ((& $get 'killed') -eq '1'); Rc = (& $get 'rc'); Ms = [int](& $get 'ms'); Out = (& $get 'out'); Requests = [int](& $get 'requests'); Held = @(([string](& $get 'held')) -split '\s+' | Where-Object { $_ } | ForEach-Object { [int]$_ }); Text = $text }
    }
}

AfterAll {
    foreach ($s in $script:servers) { $s.Dispose() }
    Remove-VmfTestTemp
}

Describe 'GUEST-HTTP-WHOLE-LIMIT-1: Test-Imds.ps1 asks the Instance Metadata Service with one limit for the whole answer' {
    BeforeAll {
        # The loop of tries is 70 seconds in the script; here it is 1, so one
        # stalled answer is one try. The 5-second limit of a try is the script's own.
        $script:imdsRun = {
            param([string]$Mode, [int]$LateMs = 0, [string]$Prelude = '')
            $srv = New-GhServer $Mode $LateMs
            $code = Get-GhLifted 'Test-Imds.ps1'
            $code = Set-GhText $code 'http://169.254.169.254' "http://127.0.0.1:$($srv.Port)"
            $code = Set-GhText $code 'TotalSeconds -ge 70)' 'TotalSeconds -ge 1)'
            $r = Invoke-GhWinPs (@'
$ErrorActionPreference = 'Stop'
__PRELUDE__
__LIFTED__
__WARM__
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$c = Get-ImdsCompute
$sw.Stop()
$size = ''
if ($c) { $size = [string]$c.vmSize }
[pscustomobject]@{ ms = $sw.ElapsedMilliseconds; size = $size; checks = @($script:checks) } | ConvertTo-Json -Depth 5 -Compress
'@).Replace('__PRELUDE__', $Prelude).Replace('__LIFTED__', $code).Replace('__WARM__', (Get-GhWarmCode))
            [pscustomobject]@{ Run = $r; Requests = $srv.Requests }
        }
    }

    # GUEST-HTTP-LATE-HEADERS-BOUND-FLAKY-1: a CI run ended the 'never starts'
    # case at 19.4 seconds. The cause was not measured. It fits three tries
    # (3 x 5.1 + 2 x 2 seconds), which a wall clock that moved back during the
    # tries gives; it also fits one try that stalled about 14 seconds (a cold
    # start, before the warm-up below). The loop of tries counts on a clock
    # that only moves forward either way. Here Get-Date reads 12 seconds back
    # after its first call.
    It 'a wall clock that moves back 12 seconds adds no try: the loop of tries counts on a clock that only moves forward' -Tag 'TimeBound' {
        $x = & $script:imdsRun 'silent' 0 @'
$global:ghDateCalls = 0
function Get-Date {
    $global:ghDateCalls++
    $now = Microsoft.PowerShell.Utility\Get-Date
    if ($global:ghDateCalls -gt 1) { $now = $now.AddSeconds(-12) }
    return $now
}
'@
        $x.Run.Killed | Should -BeFalse
        $x.Requests | Should -Be 1 -Because 'the loop of 1 second ends after the first try of 5 seconds, whatever the wall clock says'
        [int]$x.Run.Doc.ms | Should -BeLessThan 8000
    }

    It 'a whole answer is read: the size' {
        $x = & $script:imdsRun 'ok'
        $x.Run.Killed | Should -BeFalse
        $x.Run.Doc.size | Should -Be 'Standard_D2s_v5'
    }

    It 'an answer that <Name> ends in the limit of 5 seconds: no answer, and the check says the limit' -Tag 'TimeBound' -ForEach @(
        @{ Name = 'stops after its headers'; Mode = 'headers' },
        @{ Name = 'sends one byte now and then'; Mode = 'trickle' },
        @{ Name = 'never starts'; Mode = 'silent' }) {
        $x = & $script:imdsRun $Mode
        $x.Run.Killed | Should -BeFalse -Because 'the request must end by itself, not by the test''s bound'
        $x.Run.Doc.size | Should -BeNullOrEmpty
        # GUEST-HTTP-LATE-HEADERS-BOUND-FLAKY-1: 5.1 to 5.4 seconds with every
        # processor busy and four groups of tests at once; a limit of twice
        # the size ends at 10 seconds, and no limit at the bound of the run.
        $detail = [string](@($x.Run.Doc.checks) | Where-Object name -EQ 'instance metadata service').detail
        # One try first: a time past the bound with more tries is the loop of
        # tries, with one try it is the try itself.
        $x.Requests | Should -Be 1 -Because $detail
        [int]$x.Run.Doc.ms | Should -BeLessThan 8000
        [int]$x.Run.Doc.ms | Should -BeGreaterOrEqual 4500
        $detail | Should -Match 'No whole answer came in 5 seconds$'
    }

    It 'headers that come after 4.5 seconds leave 0.5 seconds for the body: one limit for both, not one for each' -Tag 'TimeBound' {
        # 5 seconds. A limit that starts again after the headers ends at 9.5
        # seconds. GUEST-HTTP-LATE-HEADERS-BOUND-FLAKY-1: with headers after
        # 3.5 seconds and a bound of 6.5, a loaded PC ended a correct run at
        # 7.9 seconds; the bound now sits 3 seconds above the correct time and
        # 1.5 below the mutant.
        $x = & $script:imdsRun 'late' 4500
        $x.Run.Killed | Should -BeFalse
        $x.Requests | Should -Be 1 -Because ([string](@($x.Run.Doc.checks) | Where-Object name -EQ 'instance metadata service').detail)
        [int]$x.Run.Doc.ms | Should -BeGreaterOrEqual 4500
        [int]$x.Run.Doc.ms | Should -BeLessThan 8000
        [string](@($x.Run.Doc.checks) | Where-Object name -EQ 'instance metadata service').detail | Should -Match 'No whole answer came in 5 seconds$'
    }
}

Describe 'GUEST-HTTP-WHOLE-LIMIT-1: Test-ManaReady.ps1 sends its three requests with one limit each' {
    It 'an answer that <Name> holds each request for 1 second at most' -Tag 'TimeBound' -ForEach @(
        @{ Name = 'stops after its headers'; Mode = 'headers' },
        @{ Name = 'sends one byte now and then'; Mode = 'trickle' },
        @{ Name = 'sends a small body one byte now and then'; Mode = 'smalltrickle' },
        @{ Name = 'is whole'; Mode = 'ok' }) {
        $srv = New-GhServer $Mode
        $code = Set-GhText (Get-GhLifted 'Test-ManaReady.ps1') 'http://169.254.169.254' "http://127.0.0.1:$($srv.Port)"
        $r = Invoke-GhWinPs (@'
$ErrorActionPreference = 'Stop'
__LIFTED__
__WARM__
$sw = [System.Diagnostics.Stopwatch]::StartNew()
Send-VfTraffic
[pscustomobject]@{ ms = $sw.ElapsedMilliseconds } | ConvertTo-Json -Compress
'@).Replace('__LIFTED__', $code).Replace('__WARM__', (Get-GhWarmCode))
        $r.Killed | Should -BeFalse -Because 'a body that is not read must not hold the close of the answer'
        # 3 requests of 1 second at most, 3 pauses of 0.3 seconds: 3.9 seconds
        # (4.0 to 4.2 with every processor busy and four groups of tests at
        # once). A limit of twice the size ends at 6.9 seconds.
        [int]$r.Doc.ms | Should -BeLessThan 6000
        $srv.Requests | Should -Be 3
    }

    It 'headers that come after 1.7 seconds leave 0.3 seconds for the body of each request: one limit for both' -Tag 'TimeBound' {
        # GUEST-HTTP-LATE-HEADERS-BOUND-FLAKY-1: with the script's limit of 1
        # second the correct run (3.9 seconds) and the mutant (6 seconds) were
        # 2.1 seconds apart, and a loaded PC ended a correct run at 5.1
        # seconds, past the bound of 5. Here the limit is 2 seconds: 3 x 2 +
        # 0.9 = 6.9 seconds; a limit that starts again after the headers is
        # 3 x 3.7 + 0.9 = 12 seconds. The bound sits 2.6 seconds above the
        # correct time and 2.5 below the mutant.
        $srv = New-GhServer 'late' 1700
        $code = Set-GhText (Get-GhLifted 'Test-ManaReady.ps1') 'http://169.254.169.254' "http://127.0.0.1:$($srv.Port)"
        $code = Set-GhText $code '-LimitMs 1000 ' '-LimitMs 2000 '
        $r = Invoke-GhWinPs (@'
$ErrorActionPreference = 'Stop'
__LIFTED__
__WARM__
$sw = [System.Diagnostics.Stopwatch]::StartNew()
Send-VfTraffic
[pscustomobject]@{ ms = $sw.ElapsedMilliseconds } | ConvertTo-Json -Compress
'@).Replace('__LIFTED__', $code).Replace('__WARM__', (Get-GhWarmCode))
        $r.Killed | Should -BeFalse
        $srv.Requests | Should -Be 3
        [int]$r.Doc.ms | Should -BeGreaterOrEqual 6000
        [int]$r.Doc.ms | Should -BeLessThan 9500
    }
}

Describe 'GUEST-HTTP-WHOLE-LIMIT-1: Install-ManaDriver.ps1 downloads with one limit for the whole download' {
    BeforeAll {
        $script:pkgRun = {
            param([string]$Mode, [string]$Body, [int]$LateMs = 0)
            $srv = New-GhServer $Mode $LateMs
            $code = Get-GhLifted 'Install-ManaDriver.ps1'
            $file = Join-Path $script:work ('pkg-{0}.zip' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
            $run = Invoke-GhWinPs (@'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
__LIFTED__
$script:PACKAGE_LIMIT_SECONDS = 4
$script:PACKAGE_URL = '__URL__'
__WARM__
$sw = [System.Diagnostics.Stopwatch]::StartNew()
__BODY__
'@).Replace('__BODY__', $Body).Replace('__LIFTED__', $code).Replace('__URL__', "http://127.0.0.1:$($srv.Port)/mana.zip").Replace('__FILE__', $file).Replace('__WARM__', (Get-GhWarmCode))
            [pscustomobject]@{ Run = $run; File = $file; Requests = $srv.Requests }
        }
        $script:getBody = @'
$err = ''
try { Get-PackageFile -Url $script:PACKAGE_URL -Path '__FILE__' } catch { $err = $_.Exception.Message }
[pscustomobject]@{ ms = $sw.ElapsedMilliseconds; error = $err } | ConvertTo-Json -Compress
'@
    }

    It 'the limit is 600 seconds in the shipped script, inside the 90 minutes of a Run Command' {
        $text = Get-VmfCodeOnly -Path (Join-Path $script:winDir 'Install-ManaDriver.ps1')
        $text | Should -Match '(?m)^\$script:PACKAGE_LIMIT_SECONDS = 600$'
    }

    It 'a whole answer is written to the file, byte for byte' {
        $x = & $script:pkgRun 'ok' $script:getBody
        $x.Run.Killed | Should -BeFalse
        $x.Run.Doc.error | Should -BeNullOrEmpty
        [System.IO.File]::ReadAllText($x.File) | Should -BeExactly ([VmfGuestHttpStallServer]::Body)
    }

    It 'a download that <Name> ends at the limit, says so, and leaves no part of the file' -Tag 'TimeBound' -ForEach @(
        @{ Name = 'stops after its headers'; Mode = 'headers' },
        @{ Name = 'sends one byte now and then'; Mode = 'trickle' },
        @{ Name = 'never starts'; Mode = 'silent' }) {
        $x = & $script:pkgRun $Mode $script:getBody
        $x.Run.Killed | Should -BeFalse -Because 'WebClient.DownloadFile has no limit at all'
        $x.Run.Doc.error | Should -BeExactly 'No whole answer came in 4 seconds'
        # GUEST-HTTP-LATE-HEADERS-BOUND-FLAKY-1: the limit here is 4 seconds.
        # With 3 seconds and a bound of 4.3, a correct run with every processor
        # busy ended at 3.6 seconds. A limit of twice the size ends at 8.
        [int]$x.Run.Doc.ms | Should -BeLessThan 6000
        [int]$x.Run.Doc.ms | Should -BeGreaterOrEqual 3500
        Test-Path -LiteralPath $x.File | Should -BeFalse
    }

    It 'headers that come after 3.6 seconds leave 0.4 seconds for the body: one limit for both, not one for each' -Tag 'TimeBound' {
        # 4 seconds. A limit that starts again after the headers ends at 7.6
        # seconds (GUEST-HTTP-LATE-HEADERS-BOUND-FLAKY-1: it was 5 against a
        # correct 3, with a bound of 4.3).
        $x = & $script:pkgRun 'late' $script:getBody 3600
        $x.Run.Killed | Should -BeFalse
        $x.Requests | Should -BeGreaterOrEqual 1
        $x.Run.Doc.error | Should -BeExactly 'No whole answer came in 4 seconds'
        [int]$x.Run.Doc.ms | Should -BeGreaterOrEqual 3500
        [int]$x.Run.Doc.ms | Should -BeLessThan 6000
        Test-Path -LiteralPath $x.File | Should -BeFalse
    }

    It 'the whole install: a download that never ends is BLOCKED, with the limit in the error, and nothing is installed' {
        $x = & $script:pkgRun 'trickle' @'
function Get-ManaStoreDrivers { return @() }
function Get-ManaPnputilDrivers { return @() }
function Get-ManaAdapterBound { return $false }
$global:ghAdded = 0
function Add-StoreDriver { param([string]$InfPath) $global:ghAdded++; return @{ ExitCode = 0; Output = '' } }
$json = Write-Result -Outcome (Invoke-ManaDriverInstall) -OsCaption 'Windows Server (test)'
[pscustomobject]@{ ms = $sw.ElapsedMilliseconds; json = $json; added = $global:ghAdded } | ConvertTo-Json -Compress
'@
        $x.Run.Killed | Should -BeFalse
        $doc = ConvertFrom-VmfGuestOutput -RawOutput ([string]$x.Run.Doc.json)
        $doc.result | Should -Be 'BLOCKED'
        $doc.error | Should -Match 'The download from http://127\.0\.0\.1:\d+/mana\.zip failed: No whole answer came in 4 seconds\. Nothing was installed\.$'
        [int]$x.Run.Doc.added | Should -Be 0
    }
}

Describe 'GUEST-HTTP-WHOLE-LIMIT-1: one copy of the limit in every Windows guest script that asks a web server' {
    It 'Test-Imds.ps1, Test-ManaReady.ps1 and Install-ManaDriver.ps1 hold the same Invoke-HttpGetWithLimit' {
        $texts = foreach ($n in 'Test-Imds.ps1', 'Test-ManaReady.ps1', 'Install-ManaDriver.ps1') {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:winDir $n), [ref]$null, [ref]$null)
            $f = @($ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Invoke-HttpGetWithLimit' }, $false))
            $f.Count | Should -Be 1 -Because "$n must hold the function once"
            $f[0].Extent.Text -replace "`r", ''
        }
        $texts[1] | Should -BeExactly $texts[0]
        $texts[2] | Should -BeExactly $texts[0]
    }

    It 'no Windows guest script reads an answer in another way that the list knows' {
        foreach ($file in Get-ChildItem $script:winDir -Filter '*.ps1') {
            $code = Get-VmfCodeOnly -Path $file.FullName
            # The one request a script may make is the one in Invoke-HttpGetWithLimit.
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
            foreach ($fd in @($ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Invoke-HttpGetWithLimit' }, $false))) {
                $code = $code.Replace((Get-VmfCodeOnly -Text $fd.Extent.Text -Language PowerShell), '')
            }
            # The ways to ask a web server that $script:ghWinHttp lists.
            $code | Should -Not -Match $script:ghWinHttp -Because "$($file.Name) must ask through Invoke-HttpGetWithLimit"
        }
    }
}

Describe 'GUEST-HTTP-WHOLE-LIMIT-1: the Linux scripts ask with one limit for the whole answer' {
    It 'the near bound on a held answer holds under a real Linux bash, and the wide bound only under Git''s bash' {
        Select-GhHeldBound -Kind 'wsl' -LinuxMs 6000 | Should -Be 6000
        Select-GhHeldBound -Kind 'native' -LinuxMs 6000 | Should -Be 6000
        Select-GhHeldBound -Kind 'git' -LinuxMs 6000 | Should -Be 20000
        Select-GhHeldBound -Kind 'git' -LinuxMs 8000 -GitMs 24000 | Should -Be 24000
        Select-GhHeldBound -Kind 'wsl' -LinuxMs 8000 -GitMs 24000 | Should -Be 8000
        # The wide bound still catches a call with no limit: the harness ends it at 30 s.
        Get-GhHeldBound 6000 | Should -BeLessThan 30000
        Get-GhHeldBound 8000 24000 | Should -BeLessThan 25000 -Because 'under the bound of the whole call'
        $expected = if ([string](Get-VmfTestBash).Kind -in 'wsl', 'native') { 6000 } else { 20000 }
        Get-GhHeldBound 6000 | Should -Be $expected
    }

    It 'imds-check.sh get, with curl: an answer that <Name> ends in its limit of 5 seconds' -Tag 'TimeBound' -Skip:(-not $script:ghHasBash) -ForEach @(
        @{ Name = 'stops after its headers'; Mode = 'headers' },
        @{ Name = 'sends one byte now and then'; Mode = 'trickle' },
        @{ Name = 'never starts'; Mode = 'silent' }) {
        $r = Invoke-GhBash 'imds-check.sh' $Mode 'all' 'call' @('get')
        $r.Killed | Should -BeFalse -Because $r.Text
        $r.Requests | Should -BeGreaterOrEqual 1 -Because 'the request must reach the server, or the test proves nothing'
        $r.Rc | Should -Not -Be '0'
        # 5 seconds, not 7: the size of the limit is held too. The upper bound
        # reads the time the server saw the answer held, from the request to
        # the close: under Git's bash with every processor busy the start of
        # curl made the call 5.7 to 9.2 seconds, while the server saw 5.0 to
        # 5.3. A limit of 7 seconds holds the answer 7. MAIN-RED-TIMING-1: the
        # bound of 6 seconds holds only under a real Linux bash; under Git's
        # bash it is 20 (Get-GhHeldBound says why).
        $r.Held.Count | Should -Be 1 -Because $r.Text
        $r.Held[0] | Should -BeLessThan (Get-GhHeldBound 6000)
        $r.Ms | Should -BeGreaterOrEqual 4500
    }

    It 'imds-check.sh get, with wget and timeout: an answer that <Name> ends in its limit of 5 seconds' -Tag 'TimeBound' -Skip:(-not $script:ghHasWget) -ForEach @(
        @{ Name = 'stops after its headers'; Mode = 'headers' },
        @{ Name = 'sends one byte now and then'; Mode = 'trickle' },
        @{ Name = 'never starts'; Mode = 'silent' }) {
        $r = Invoke-GhBash 'imds-check.sh' $Mode 'wget' 'call' @('get')
        $r.Killed | Should -BeFalse -Because ('wget --timeout is the time between data, with 20 tries: ' + $r.Text)
        $r.Requests | Should -BeGreaterOrEqual 1 -Because 'the request must reach the server, or the test proves nothing'
        $r.Rc | Should -Not -Be '0'
        $r.Held.Count | Should -Be 1 -Because $r.Text
        $r.Held[0] | Should -BeLessThan (Get-GhHeldBound 6000)
        $r.Ms | Should -BeGreaterOrEqual 4500
    }

    It 'imds-check.sh get, with wget and timeout: a whole answer is read' -Skip:(-not $script:ghHasWget) {
        $r = Invoke-GhBash 'imds-check.sh' 'ok' 'wget' 'call' @('get')
        $r.Rc | Should -Be '0' -Because $r.Text
        $r.Out | Should -Match '"vmSize":"Standard_D2s_v5"'
    }

    # Three requests of 2 seconds and three pauses of 0.3 seconds: 6.9 seconds
    # (7.5 to 8.1 under Git's bash, and 12.9 to 20.3 with every processor busy,
    # from the start of curl). The upper bound reads the sum of the times the
    # server saw each answer held: 3 x 2 seconds (6.0 to 7.0 measured under that
    # load), and a limit of 3 seconds gives 9. The server cannot see the pauses
    # between the requests. The whole call keeps only a wide bound against a
    # call with no limit (25 s, under the harness kill of 30 s): a correct call
    # took 12.9 to 20.3 s with every processor busy, so no bound separates it
    # from longer pauses, and a longer pause breaks no rule. The sum under 8 s
    # is a near bound (2 s over the correct 6 s), so both tests are tagged
    # TimeBound and run in the group alone (TIMING-TESTS-SWEEP-1). Under Git's
    # bash the sum has the wide bound of 24 seconds (MAIN-RED-TIMING-1,
    # Get-GhHeldBound).
    It 'mana-check.sh send_traffic, with wget and timeout: three requests to an answer that <Name> end in 2 seconds each' -Tag 'TimeBound' -Skip:(-not $script:ghHasWget) -ForEach @(
        @{ Name = 'stops after its headers'; Mode = 'headers' },
        @{ Name = 'sends one byte now and then'; Mode = 'trickle' }) {
        $r = Invoke-GhBash 'mana-check.sh' $Mode 'wget' 'call' @('send_traffic')
        $r.Killed | Should -BeFalse -Because $r.Text
        $r.Requests | Should -Be 3 -Because 'each request must reach the server, or the test proves nothing'
        $r.Ms | Should -BeGreaterOrEqual 6000
        $r.Ms | Should -BeLessThan 25000
        $r.Held.Count | Should -Be 3 -Because $r.Text
        ($r.Held | Measure-Object -Sum).Sum | Should -BeLessThan (Get-GhHeldBound 8000 24000)
    }

    It 'mana-check.sh send_traffic, with curl: three requests to an answer that <Name> end in 2 seconds each' -Tag 'TimeBound' -Skip:(-not $script:ghHasBash) -ForEach @(
        @{ Name = 'stops after its headers'; Mode = 'headers' },
        @{ Name = 'sends one byte now and then'; Mode = 'trickle' }) {
        $r = Invoke-GhBash 'mana-check.sh' $Mode 'all' 'call' @('send_traffic')
        $r.Killed | Should -BeFalse -Because $r.Text
        $r.Requests | Should -Be 3 -Because 'each request must reach the server, or the test proves nothing'
        $r.Ms | Should -BeGreaterOrEqual 6000
        $r.Ms | Should -BeLessThan 25000
        $r.Held.Count | Should -Be 3 -Because $r.Text
        ($r.Held | Measure-Object -Sum).Sum | Should -BeLessThan (Get-GhHeldBound 8000 24000)
    }

    It 'imds-check.sh, the whole script: a body that did not end in the limit is not an answer, even with a size in it' -Skip:(-not $script:ghHasBash) {
        $r = Invoke-GhBash 'imds-check.sh' 'partial' 'all' 'script'
        $r.Killed | Should -BeFalse -Because $r.Text
        $r.Requests | Should -BeGreaterOrEqual 1 -Because 'the request must reach the server, or the test proves nothing'
        $doc = ConvertFrom-VmfGuestOutput -RawOutput $r.Out
        $doc.result | Should -Be 'READY'
        $doc.facts.imdsReached | Should -Be 'no'
        $doc.facts.PSObject.Properties['imdsVmSize'] | Should -BeNullOrEmpty
        [string](@($doc.checks) | Where-Object name -EQ 'instance metadata service').detail | Should -Match 'No whole answer came in 5 seconds on the last try\.$'
    }

    It 'imds-check.sh, the whole script, with wget and timeout: a body that did not end in the limit is not an answer, and the check says the limit' -Skip:(-not $script:ghHasWget) {
        # timeout ends wget with exit 124; curl ends with 28. Both are the limit.
        $r = Invoke-GhBash 'imds-check.sh' 'partial' 'wget' 'script'
        $r.Killed | Should -BeFalse -Because $r.Text
        $r.Requests | Should -BeGreaterOrEqual 1 -Because 'the request must reach the server, or the test proves nothing'
        $doc = ConvertFrom-VmfGuestOutput -RawOutput $r.Out
        $doc.facts.imdsReached | Should -Be 'no'
        $doc.facts.PSObject.Properties['imdsVmSize'] | Should -BeNullOrEmpty
        [string](@($doc.checks) | Where-Object name -EQ 'instance metadata service').detail | Should -Match 'No whole answer came in 5 seconds on the last try\.$'
    }

    It 'imds-check.sh, the whole script: the check says the limit the script has, not a fixed number' -Skip:(-not $script:ghHasBash) {
        $r = Invoke-GhBash 'imds-check.sh' 'partial' 'all' 'script' -Limit '2'
        $r.Killed | Should -BeFalse -Because $r.Text
        $r.Requests | Should -BeGreaterOrEqual 1 -Because 'the request must reach the server, or the test proves nothing'
        $doc = ConvertFrom-VmfGuestOutput -RawOutput $r.Out
        $doc.facts.imdsReached | Should -Be 'no'
        [string](@($doc.checks) | Where-Object name -EQ 'instance metadata service').detail | Should -Match 'No whole answer came in 2 seconds on the last try\.$'
    }

    # get reads its limit from LIMIT. The upper bound reads the time the server
    # saw the answer held (2.0 to 2.4 seconds); the call took up to 4.8 seconds
    # under Git's bash with every processor busy. A fixed limit of 5 holds 5.
    # MAIN-RED-TIMING-1: only a real Linux bash keeps the bound of 3 seconds,
    # so only there does the test tell LIMIT from a fixed 5; under Git's bash
    # the bound is 20 (Get-GhHeldBound), and CI's Linux job checks LIMIT=2.
    It 'imds-check.sh get, with curl: with LIMIT=2 an answer that sends one byte now and then ends in 2 seconds' -Tag 'TimeBound' -Skip:(-not $script:ghHasBash) {
        $r = Invoke-GhBash 'imds-check.sh' 'trickle' 'all' 'call' @('get') -Limit '2'
        $r.Killed | Should -BeFalse -Because $r.Text
        $r.Requests | Should -BeGreaterOrEqual 1 -Because 'the request must reach the server, or the test proves nothing'
        $r.Rc | Should -Not -Be '0'
        $r.Ms | Should -BeGreaterOrEqual 1500
        $r.Held.Count | Should -Be 1 -Because $r.Text
        $r.Held[0] | Should -BeLessThan (Get-GhHeldBound 3000)
    }

    It 'imds-check.sh, the whole script: a whole answer is read' -Skip:(-not $script:ghHasBash) {
        $r = Invoke-GhBash 'imds-check.sh' 'ok' 'all' 'script'
        $r.Requests | Should -Be 1
        $doc = ConvertFrom-VmfGuestOutput -RawOutput $r.Out
        $doc.facts.imdsReached | Should -Be 'yes'
        $doc.facts.imdsVmSize | Should -Be 'Standard_D2s_v5'
    }

    It 'imds-check.sh, the whole script: wget with no timeout command is not used, and the result is BLOCKED (unknown), never no' -Skip:(-not $script:ghHasWget) {
        $r = Invoke-GhBash 'imds-check.sh' 'ok' 'wgetonly' 'script'
        $doc = ConvertFrom-VmfGuestOutput -RawOutput $r.Out
        $r.Requests | Should -Be 0 -Because 'wget with no time limit must not ask'
        $doc.result | Should -Be 'BLOCKED'
        $doc.error | Should -Match 'no HTTP client with a time limit'
        $doc.facts.PSObject.Properties['imdsReached'] | Should -BeNullOrEmpty
    }

    It 'imds-check.sh and mana-check.sh hold the same http_get_limited' {
        $bodies = foreach ($n in 'imds-check.sh', 'mana-check.sh') {
            $text = [System.IO.File]::ReadAllText((Join-Path $script:linDir $n)) -replace "`r", ''
            $m = [regex]::Matches($text, '(?ms)^http_get_limited\(\) \{.*?^\}')
            $m.Count | Should -Be 1 -Because "$n must hold the function once"
            $m[0].Value
        }
        $bodies[1] | Should -BeExactly $bodies[0]
    }

    It 'no Linux guest script calls curl or wget outside http_get_limited' {
        foreach ($file in Get-ChildItem $script:linDir -Filter '*.sh') {
            $calls = @(Get-GhShellHttpCalls -Path $file.FullName)
            $calls | Should -BeNullOrEmpty -Because "$($file.Name) calls curl or wget outside http_get_limited: $($calls -join ' | ')"
        }
    }
}
