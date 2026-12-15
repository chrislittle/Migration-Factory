<#
.SYNOPSIS
    Ask the Instance Metadata Service what this machine is (VERIFY-FP-1).
.DESCRIPTION
    Runs INSIDE the guest via Azure RunCommand, under Windows PowerShell 5.1
    (CLAUDE.md): no -NoProxy, no ternary, no null-coalescing.

    Microsoft (instance-metadata-service): IMDS is at 169.254.169.254, and
    requests "must be sent using the VM's primary NIC and primary IP, and DHCP
    must be enabled". So one answer proves the part of the network a move
    rebuilds, and the answer says which size the machine is on and its
    security profile (securityType needs api-version 2021-12-13 or later).
    Rules from the same page: the header Metadata: true, no proxy, at most 5
    requests a second, and retry a 410 "for a max of 70 seconds" (and a 429 or
    a 5xx). So: tries two seconds apart, for up to 70 seconds, and the first
    answer ends it.

    Facts only. The ENGINE judges them against the plan and against the
    reading before the move; a machine that never reaches IMDS (a static
    address inside the guest) reports 'no' and is not failed for it.

    Output contract: schemas/guest-output.schema.json (vmf.guest/3). result:
    READY, or BLOCKED when the script itself failed (the engine reads that as
    unknown).
#>

$ErrorActionPreference = 'Stop'
$script:VERSION = '1.2.1'
$script:checks = [System.Collections.Generic.List[object]]::new()
$script:facts = [ordered]@{}

function Add-Check {
    param([string]$Name, [string]$Status, [string]$Detail = '')
    $script:checks.Add([ordered]@{ name = $Name; status = $Status; detail = $Detail })
}

function Add-Fact {
    param([string]$Name, [string]$Value)
    $script:facts[$Name] = [string]$Value
}

function Invoke-HttpGetWithLimit {
    <#
        GUEST-HTTP-WHOLE-LIMIT-1: one HTTP GET with ONE limit for the whole
        answer, headers and body. It gives the body as text, or writes it to
        -OutFile, and throws 'No whole answer came in N seconds' when the
        answer is not whole in the limit. Nothing is left of a part of a file.

        Microsoft, HttpWebRequest (.NET Framework 4.8): Timeout "applies to
        the entire request and response" of GetResponse, and ReadWriteTimeout
        "controls the time-out for the Read method" of the response stream,
        300,000 ms by default - for one read. So a server that sends its
        headers and then one byte now and then holds a read of the body, or
        the close of an answer whose body is not read, past any limit; and
        WebClient has no time limit at all. So: Timeout holds the connection
        and the headers to the time left, then each read of the body is
        asynchronous (Timeout "has no effect on asynchronous requests") and
        waits only for the time left. When no time is left, Abort cancels the
        request. Windows PowerShell 5.1: no callback and no Add-Type.

        The same function is in each Windows guest script that asks a web
        server; tests/unit/GuestHttpWholeLimit.Tests.ps1 holds the copies equal.
    #>
    param([string]$Uri, [int]$LimitMs, [hashtable]$Headers = @{}, [switch]$WithoutProxy, [string]$OutFile = '')
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $limitText = 'No whole answer came in {0} seconds' -f ($LimitMs / 1000)
    $req = [System.Net.WebRequest]::Create($Uri)
    # No proxy for the Instance Metadata Service: Microsoft says a default
    # client proxy must be overridden.
    if ($WithoutProxy) { $req.Proxy = $null }
    foreach ($key in $Headers.Keys) { $req.Headers.Add([string]$key, [string]$Headers[$key]) }
    $req.Timeout = $LimitMs
    $resp = $null
    $sink = $null
    $whole = $false
    try {
        try { $resp = $req.GetResponse() }
        catch {
            $inner = $_.Exception.InnerException
            # An error answer holds a connection open until it is closed, and
            # .NET Framework allows two per host.
            if ($inner -and $inner.PSObject.Properties['Response'] -and $inner.Response) { $inner.Response.Close() }
            if ($inner -and $inner.PSObject.Properties['Status'] -and [string]$inner.Status -eq 'Timeout') { throw $limitText }
            throw
        }
        $stream = $resp.GetResponseStream()
        if ($OutFile) { $sink = [System.IO.File]::Create($OutFile) } else { $sink = New-Object System.IO.MemoryStream }
        $buffer = New-Object byte[] 65536
        while ($true) {
            $read = $stream.BeginRead($buffer, 0, $buffer.Length, $null, $null)
            $left = [int][Math]::Max(0, $LimitMs - $clock.ElapsedMilliseconds)
            if (-not $read.AsyncWaitHandle.WaitOne($left)) { throw $limitText }
            $count = $stream.EndRead($read)
            if ($count -le 0) { break }
            $sink.Write($buffer, 0, $count)
        }
        $whole = $true
        if (-not $OutFile) { return [System.Text.Encoding]::UTF8.GetString($sink.ToArray()) }
    }
    finally {
        # Abort before the close: a close of an answer whose body is not read
        # to the end can wait to read the rest.
        if (-not $whole) { $req.Abort() }
        if ($sink) { $sink.Dispose() }
        if ($resp) { $resp.Close() }
        if ($OutFile -and -not $whole) { Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue }
    }
}

function Get-ImdsCompute {
    $uri = 'http://169.254.169.254/metadata/instance/compute?api-version=2023-07-01'
    # GUEST-HTTP-LATE-HEADERS-BOUND-FLAKY-1: the 70 seconds are counted on a
    # Stopwatch, which only moves forward. Get-Date reads the wall clock, and
    # the clock of a machine can be set while this script runs (Microsoft,
    # "Time sync for Windows VMs in Azure": the VMICTimeSync service corrects
    # the clock after the VM is resumed or paused for maintenance). On the
    # wall clock, a step forward ends the tries early and a step back adds tries.
    $loopClock = [System.Diagnostics.Stopwatch]::StartNew()
    $last = ''
    $tries = 0
    while ($true) {
        $tries++
        try {
            # GUEST-HTTP-WHOLE-LIMIT-1: 5 seconds for the whole answer of a try.
            $body = Invoke-HttpGetWithLimit -Uri $uri -LimitMs 5000 -Headers @{ Metadata = 'true' } -WithoutProxy
            return ($body | ConvertFrom-Json)
        }
        catch {
            $last = $_.Exception.Message
        }
        if ($loopClock.Elapsed.TotalSeconds -ge 70) { break }
        Start-Sleep -Seconds 2
    }
    Add-Check 'instance metadata service' 'INFO' "no answer after $tries tries in 70 seconds: $last"
    return $null
}

try {
    $os = Get-CimInstance Win32_OperatingSystem
    $osCaption = '{0} ({1})' -f $os.Caption, $os.Version
    Add-Fact 'os' 'Windows'

    $compute = Get-ImdsCompute
    if ($compute) {
        Add-Fact 'imdsReached' 'yes'
        Add-Fact 'imdsVmSize' ([string]$compute.vmSize)
        $sp = $compute.securityProfile
        if ($sp) {
            Add-Fact 'imdsSecurityType' ([string]$sp.securityType)
            Add-Fact 'imdsSecureBoot' ([string]$sp.secureBootEnabled)
            Add-Fact 'imdsVtpm' ([string]$sp.virtualTpmEnabled)
        }
        Add-Check 'instance metadata service' 'INFO' ("answered: size {0}" -f $compute.vmSize)
    }
    else {
        Add-Fact 'imdsReached' 'no'
    }

    [ordered]@{
        schema = 'vmf.guest/3'; script = 'Test-Imds.ps1'; version = $script:VERSION
        os = $osCaption; result = 'READY'; checks = @($script:checks); facts = $script:facts; warnings = @()
    } | ConvertTo-Json -Depth 6 -Compress
    exit 0
}
catch {
    [ordered]@{
        schema = 'vmf.guest/3'; script = 'Test-Imds.ps1'; version = $script:VERSION
        os = ''; result = 'BLOCKED'; checks = @($script:checks); facts = $script:facts; warnings = @()
        error = $_.Exception.Message
    } | ConvertTo-Json -Depth 6 -Compress
    exit 0
}
