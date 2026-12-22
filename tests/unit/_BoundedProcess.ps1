# CHILD-PROCESS-LIMIT-1 (2026-12-16): the ONE way a test starts a program and
# waits for it. Dot-source it, then:
#
#   $r = Invoke-VmfBoundedProcess -FilePath <program> -ArgumentList <string[]> -TimeoutSeconds <n>
#            [-WorkingDirectory <folder>] [-Environment @{ NAME = 'value' }] [-DrainSeconds <n>]
#
# It gives one object:
#   ExitCode   the program's exit code; $null when TimedOut
#   TimedOut   $true when the program did not end in TimeoutSeconds. The
#              program and every process it started were then killed.
#   Output     everything the program wrote to stdout; $null when the pipe was
#              not read to its end (see DrainSeconds)
#   Error      the same for stderr
#   Text       stdout, then stderr, for a test's -Because message. A pipe that
#              was not read shows as '(not read: the pipe stayed open)'.
#   Seconds    from the start to the exit, or to the kill
#   ProcessId  the id the program had
#   InJob      Windows: the program ran in the job object (see below)
#   JoinedBeforeRun  Windows: it joined the job while it was still suspended
#
# Why: a test that starts a program with `& program` or WaitForExit() and no
# limit waits for ever when the program hangs. The test file, its share of the
# CI run, and every builder waiting for a suite slot wait with it, and no line
# names the program. Here a hang ends at the limit, with TimedOut set, so the
# test fails and says why.
#
# What it does, and why each part is there:
# - Each argument goes in ProcessStartInfo.ArgumentList, so a space or a quote
#   in an argument reaches the program whole. The Windows start below quotes
#   the arguments by the same rules.
# - stdout and stderr are read at the same time. One read after the other
#   leaves a program that fills the other pipe waiting for ever.
# - The wait counts on a Stopwatch, never the wall clock, and waits in short
#   steps, so a stop of the test (Ctrl+C, a stopped runspace) takes effect
#   at the next step, not at the limit.
# - At the limit the whole process tree is killed (Process.Kill($true)), so
#   the program and the children it started end there. This holds only at
#   the limit: a child that the program leaves running when it ends by itself
#   is not killed (see DrainSeconds).
# - The Process object is made before the try and started inside it, so a
#   stop of the test that comes during the start still reaches the finally.
#   The finally kills the tree too, so a test stopped in the middle, or a
#   throw, never leaves the program running.
# - On Windows the program runs in a job object (TEST-BASH-KILL-ORPHAN-1),
#   and the kill at the limit, and in the finally, ends every process in the
#   job. A process that a process in the job starts joins the job. The tree
#   kill alone missed processes that Git's bash started: Cygwin makes a new
#   Windows process at each fork and exec, and the parent that the tree is
#   read from has ended (measured: a foreground, a background and a subshell
#   sleep each stayed).
# - So that nothing runs outside the job, the program is made suspended
#   (CreateProcess with CREATE_SUSPENDED), joins the job, and only then runs.
#   Process.Start cannot do that: with it the program ran for up to 2 ms
#   before it joined (measured), and a fork in that time was not in the job.
#   JoinedBeforeRun says the program was in the job before its first
#   instruction. This start reads stdout and stderr through its own pipes,
#   and gives the program only those two pipes and NUL as its stdin
#   (PROC_THREAD_ATTRIBUTE_HANDLE_LIST), so no other handle of this process
#   leaks into it.
# - If the job cannot be made, or the program cannot join it, the program
#   runs with the tree kill only, as before, and a warning says so; InJob is
#   then $false. A test reaches that path with the variable
#   $VmfBoundedProcessJobFault ('create' or 'assign'); 'reader' makes the
#   second pipe reader fail, to test that its handles still close.
# - A kill that fails for any reason still gives TimedOut: the program did
#   not end in the limit, whatever the kill did.
# - After the exit, the pipe reads wait at most DrainSeconds. A process the
#   program started and left running can hold the pipes open; the read then
#   gives $null and a marker, never a wait for ever.
#
# It is the same on Windows and on Linux, but for the job object. It reads
# nothing the public copy leaves out.

# The Windows calls of the job object and of the suspended start
# (TEST-BASH-KILL-ORPHAN-1). Compiled once for each PowerShell process.
if ($IsWindows -and -not ('VmfTestJobObject' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

public sealed class VmfTestSpawn {
    public System.Diagnostics.Process Process;
    public SafeFileHandle StdOut;
    public SafeFileHandle StdErr;
    public IntPtr Thread;
    public bool InJob;
    public string JobFailure;
}

public static class VmfTestJobObject {
    [StructLayout(LayoutKind.Sequential)]
    private struct SECURITY_ATTRIBUTES { public int nLength; public IntPtr lpSecurityDescriptor; public bool bInheritHandle; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct STARTUPINFO {
        public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public int dwX; public int dwY; public int dwXSize; public int dwYSize; public int dwXCountChars;
        public int dwYCountChars; public int dwFillAttribute; public int dwFlags; public short wShowWindow;
        public short cbReserved2; public IntPtr lpReserved2; public IntPtr hStdInput; public IntPtr hStdOutput; public IntPtr hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct STARTUPINFOEX { public STARTUPINFO StartupInfo; public IntPtr lpAttributeList; }
    [StructLayout(LayoutKind.Sequential)]
    private struct PROCESS_INFORMATION { public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId; }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateJobObjectW(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateJobObject(IntPtr job, uint exitCode);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool result);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateProcess(IntPtr process, uint exitCode);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CreatePipe(out IntPtr read, out IntPtr write, ref SECURITY_ATTRIBUTES sa, int size);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetHandleInformation(IntPtr handle, int mask, int flags);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateFileW(string name, uint access, uint share, ref SECURITY_ATTRIBUTES sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attribute, IntPtr value, IntPtr size, IntPtr previous, IntPtr returnSize);
    [DllImport("kernel32.dll")]
    private static extern void DeleteProcThreadAttributeList(IntPtr list);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CreateProcessW(string application, StringBuilder commandLine, IntPtr processAttributes, IntPtr threadAttributes,
        bool inheritHandles, uint flags, IntPtr environment, string directory, ref STARTUPINFOEX startup, out PROCESS_INFORMATION info);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern int ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll")]
    private static extern uint GetConsoleOutputCP();

    // The encoding of the console's output code page, which is what
    // Process.Start reads a redirected pipe with on Windows (from .NET's
    // source as remembered, not read here). A test runs one child through
    // both starts and compares a letter outside ASCII.
    public static Encoding PipeEncoding() {
        try { return Encoding.GetEncoding((int)GetConsoleOutputCP()); }
        catch (ArgumentException) { return Encoding.Default; }
        catch (NotSupportedException) { return Encoding.Default; }
    }

    public const uint CREATE_SUSPENDED = 0x00000004;
    private const uint CREATE_UNICODE_ENVIRONMENT = 0x00000400;
    private const uint EXTENDED_STARTUPINFO_PRESENT = 0x00080000;
    private const uint CREATE_NO_WINDOW = 0x08000000;
    private const int STARTF_USESTDHANDLES = 0x00000100;
    private static readonly IntPtr PROC_THREAD_ATTRIBUTE_HANDLE_LIST = (IntPtr)0x00020002;
    private static readonly IntPtr INVALID = new IntPtr(-1);

    public static IntPtr Create() { return CreateJobObjectW(IntPtr.Zero, null); }
    public static bool Terminate(IntPtr job) { return job != IntPtr.Zero && TerminateJobObject(job, 1); }
    public static void Close(IntPtr job) { if (job != IntPtr.Zero) { CloseHandle(job); } }

    // The rules of .NET's ProcessStartInfo.ArgumentList (PasteArguments), so
    // each argument reaches the program as it did through Process.Start.
    public static void AppendArgument(StringBuilder sb, string arg) {
        if (sb.Length != 0) { sb.Append(' '); }
        bool plain = arg.Length != 0;
        foreach (char ch in arg) { if (char.IsWhiteSpace(ch) || ch == '"') { plain = false; break; } }
        if (plain) { sb.Append(arg); return; }
        sb.Append('"');
        int i = 0;
        while (i < arg.Length) {
            char c = arg[i++];
            if (c == '\\') {
                int n = 1;
                while (i < arg.Length && arg[i] == '\\') { i++; n++; }
                if (i == arg.Length) { sb.Append('\\', n * 2); }
                else if (arg[i] == '"') { sb.Append('\\', n * 2 + 1); sb.Append('"'); i++; }
                else { sb.Append('\\', n); }
                continue;
            }
            if (c == '"') { sb.Append('\\'); sb.Append('"'); continue; }
            sb.Append(c);
        }
        sb.Append('"');
    }

    // Makes the program suspended, puts it in the job, and gives it back
    // still suspended: Resume runs it. failAssign is a test's way to the
    // path where the program cannot join the job.
    public static VmfTestSpawn Spawn(string file, string[] args, string directory, IDictionary environment, IntPtr job, bool failAssign, uint flags) {
        var sa = new SECURITY_ATTRIBUTES();
        sa.nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES));
        sa.bInheritHandle = true;
        IntPtr outRead = IntPtr.Zero, outWrite = IntPtr.Zero, errRead = IntPtr.Zero, errWrite = IntPtr.Zero, nul = INVALID;
        IntPtr list = IntPtr.Zero, handles = IntPtr.Zero, env = IntPtr.Zero;
        var pi = new PROCESS_INFORMATION();
        bool made = false;
        try {
            if (!CreatePipe(out outRead, out outWrite, ref sa, 0) || !CreatePipe(out errRead, out errWrite, ref sa, 0)) { throw new Win32Exception(); }
            SetHandleInformation(outRead, 1, 0);
            SetHandleInformation(errRead, 1, 0);
            nul = CreateFileW("NUL", 0x80000000, 3, ref sa, 3, 0, IntPtr.Zero);
            if (nul == INVALID) { throw new Win32Exception(); }

            handles = Marshal.AllocHGlobal(IntPtr.Size * 3);
            Marshal.WriteIntPtr(handles, 0, nul);
            Marshal.WriteIntPtr(handles, IntPtr.Size, outWrite);
            Marshal.WriteIntPtr(handles, IntPtr.Size * 2, errWrite);
            IntPtr size = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
            list = Marshal.AllocHGlobal(size);
            if (!InitializeProcThreadAttributeList(list, 1, 0, ref size)) { Marshal.FreeHGlobal(list); list = IntPtr.Zero; throw new Win32Exception(); }
            if (!UpdateProcThreadAttribute(list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, handles, (IntPtr)(IntPtr.Size * 3), IntPtr.Zero, IntPtr.Zero)) { throw new Win32Exception(); }

            var si = new STARTUPINFOEX();
            si.StartupInfo.cb = Marshal.SizeOf(typeof(STARTUPINFOEX));
            si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
            si.StartupInfo.hStdInput = nul;
            si.StartupInfo.hStdOutput = outWrite;
            si.StartupInfo.hStdError = errWrite;
            si.lpAttributeList = list;

            // As Process.Start builds it on Windows: the name in quotes, and no
            // application name, so CreateProcess searches for the program the
            // same way it did there.
            var command = new StringBuilder();
            string name = file.Trim();
            if (name.Length > 1 && name.StartsWith("\"") && name.EndsWith("\"")) { command.Append(name); }
            else { command.Append('"').Append(name).Append('"'); }
            foreach (string a in args) { AppendArgument(command, a); }

            var keys = new List<string>();
            foreach (DictionaryEntry e in environment) { keys.Add((string)e.Key); }
            keys.Sort(StringComparer.OrdinalIgnoreCase);
            var block = new StringBuilder();
            foreach (string k in keys) { block.Append(k).Append('=').Append((string)environment[k]).Append('\0'); }
            block.Append('\0');
            env = Marshal.StringToHGlobalUni(block.ToString());

            uint all = flags | CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT;
            if (!CreateProcessW(null, command, IntPtr.Zero, IntPtr.Zero, true, all, env, string.IsNullOrEmpty(directory) ? null : directory, ref si, out pi)) {
                int code = Marshal.GetLastWin32Error();
                throw new Win32Exception(code, "The program did not start: " + file + ": " + new Win32Exception(code).Message);
            }
            made = true;
            var spawn = new VmfTestSpawn();
            if (failAssign) { spawn.JobFailure = "a test made the join fail"; }
            else if (!AssignProcessToJobObject(job, pi.hProcess)) { spawn.JobFailure = "AssignProcessToJobObject failed: error " + Marshal.GetLastWin32Error(); }
            else { bool inJob; spawn.InJob = IsProcessInJob(pi.hProcess, job, out inJob) && inJob; }
            // The Process keeps a handle of its own from here, so its exit
            // code can be read after the program ended.
            spawn.Process = System.Diagnostics.Process.GetProcessById(pi.dwProcessId);
            IntPtr keep = spawn.Process.Handle;
            spawn.StdOut = new SafeFileHandle(outRead, true); outRead = IntPtr.Zero;
            spawn.StdErr = new SafeFileHandle(errRead, true); errRead = IntPtr.Zero;
            spawn.Thread = pi.hThread; pi.hThread = IntPtr.Zero;
            return spawn;
        }
        catch {
            if (made) { TerminateProcess(pi.hProcess, 1); }
            throw;
        }
        finally {
            if (pi.hThread != IntPtr.Zero) { CloseHandle(pi.hThread); }
            if (pi.hProcess != IntPtr.Zero) { CloseHandle(pi.hProcess); }
            if (outWrite != IntPtr.Zero) { CloseHandle(outWrite); }
            if (errWrite != IntPtr.Zero) { CloseHandle(errWrite); }
            if (outRead != IntPtr.Zero) { CloseHandle(outRead); }
            if (errRead != IntPtr.Zero) { CloseHandle(errRead); }
            if (nul != INVALID) { CloseHandle(nul); }
            if (list != IntPtr.Zero) { DeleteProcThreadAttributeList(list); Marshal.FreeHGlobal(list); }
            if (handles != IntPtr.Zero) { Marshal.FreeHGlobal(handles); }
            if (env != IntPtr.Zero) { Marshal.FreeHGlobal(env); }
        }
    }

    // Runs the program. True when it was still suspended here, so it ran no
    // instruction before it joined the job.
    public static bool Resume(VmfTestSpawn spawn) {
        if (spawn.Thread == IntPtr.Zero) { return false; }
        int previous = ResumeThread(spawn.Thread);
        CloseHandle(spawn.Thread);
        spawn.Thread = IntPtr.Zero;
        return previous == 1;
    }
}
'@
}

# Kills the job (when the program joined one), then the tree. Each part is
# tried; a failure of one does not stop the other.
function Stop-VmfBoundedProcessTree {
    param([System.Diagnostics.Process]$Process, [IntPtr]$Job, [bool]$InJob)
    if ($InJob) { try { $null = [VmfTestJobObject]::Terminate($Job) } catch { $null = $_ } }
    try { $Process.Kill($true) } catch { $null = $_ } # it ended in between, or the kill failed
}

function Invoke-VmfBoundedProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [Parameter(Mandatory)][ValidateRange(0.001, 86400)][double]$TimeoutSeconds,
        [string]$WorkingDirectory,
        [hashtable]$Environment,
        [ValidateRange(0, 600)][double]$DrainSeconds = 10
    )
    $info = [System.Diagnostics.ProcessStartInfo]::new($FilePath)
    foreach ($a in $ArgumentList) { $info.ArgumentList.Add([string]$a) }
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    if ($WorkingDirectory) { $info.WorkingDirectory = $WorkingDirectory }
    if ($Environment) {
        foreach ($k in $Environment.Keys) {
            if ($null -eq $Environment[$k]) { $null = $info.Environment.Remove([string]$k) }
            else { $info.Environment[[string]$k] = [string]$Environment[$k] }
        }
    }
    # A test sets this to reach the path with no job ('create' or 'assign').
    $fault = Get-Variable -Name VmfBoundedProcessJobFault -ValueOnly -ErrorAction Ignore

    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $info
    $started = $false
    $job = [IntPtr]::Zero
    $inJob = $false
    $joinedBeforeRun = $false
    $spawn = $null
    $readers = @()
    try {
        $why = $null
        if ($IsWindows) {
            try {
                if ($fault -eq 'create') { throw 'a test made the job fail' }
                $job = [VmfTestJobObject]::Create()
                if ($job -eq [IntPtr]::Zero) { $why = 'CreateJobObject failed: error ' + [System.Runtime.InteropServices.Marshal]::GetLastWin32Error() }
            }
            catch { $job = [IntPtr]::Zero; $why = "$_" }
        }
        if ($job -ne [IntPtr]::Zero) {
            $envCopy = [System.Collections.Hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($k in $info.Environment.Keys) { $envCopy[$k] = $info.Environment[$k] }
            $spawn = [VmfTestJobObject]::Spawn($FilePath, [string[]]@($info.ArgumentList), $info.WorkingDirectory, $envCopy, $job, ($fault -eq 'assign'), [VmfTestJobObject]::CREATE_SUSPENDED)
            $proc.Dispose()
            $proc = $spawn.Process
            $inJob = $spawn.InJob
            if (-not $inJob) { $why = $spawn.JobFailure }
            $enc = [VmfTestJobObject]::PipeEncoding()
            # Each reader is kept as it is made, and the finally also closes
            # the two pipe handles: a stop or a throw between the start and
            # the readers leaves no handle open.
            $outReader = [System.IO.StreamReader]::new([System.IO.FileStream]::new($spawn.StdOut, [System.IO.FileAccess]::Read, 4096, $false), $enc)
            $readers += $outReader
            if ($fault -eq 'reader') { $e = [System.Exception]::new('a test made the second reader fail'); $e.Data['spawn'] = $spawn; throw $e }
            $errReader = [System.IO.StreamReader]::new([System.IO.FileStream]::new($spawn.StdErr, [System.IO.FileAccess]::Read, 4096, $false), $enc)
            $readers += $errReader
            $started = $true
            $joinedBeforeRun = [VmfTestJobObject]::Resume($spawn) -and $inJob
        }
        else {
            $started = $proc.Start()
            $outReader = $proc.StandardOutput
            $errReader = $proc.StandardError
        }
        if ($IsWindows -and -not $inJob) {
            Write-Warning "TEST-BASH-KILL-ORPHAN-1: the program runs outside a job object ($why), so a kill ends only its process tree: $FilePath"
        }
        $outTask = $outReader.ReadToEndAsync()
        $errTask = $errReader.ReadToEndAsync()
        $limitMs = $TimeoutSeconds * 1000
        $ended = $false
        while (-not $ended) {
            $left = $limitMs - $clock.Elapsed.TotalMilliseconds
            if ($left -le 0) { break }
            $ended = $proc.WaitForExit([int][math]::Min(200, [math]::Ceiling($left)))
        }
        if (-not $ended) {
            Stop-VmfBoundedProcessTree -Process $proc -Job $job -InJob $inJob # a failed kill is still TimedOut
            $null = $proc.WaitForExit([int]($DrainSeconds * 1000))
        }
        $clock.Stop()

        # Bounded: a process the program left running can hold these pipes.
        try { $null = [System.Threading.Tasks.Task]::WaitAll(@($outTask, $errTask), [int]($DrainSeconds * 1000)) } catch { $null = $_ }
        $output = if ($outTask.IsCompletedSuccessfully) { $outTask.Result } else { $null }
        $errorText = if ($errTask.IsCompletedSuccessfully) { $errTask.Result } else { $null }
        $notRead = '(not read: the pipe stayed open)'
        $text = @($(if ($null -ne $output) { $output } else { $notRead }), $(if ($null -ne $errorText) { $errorText } else { $notRead })) -join "`n"

        [pscustomobject]@{
            ExitCode        = $(if ($ended) { $proc.ExitCode } else { $null })
            TimedOut        = (-not $ended)
            Output          = $output
            Error           = $errorText
            Text            = $text
            Seconds         = $clock.Elapsed.TotalSeconds
            ProcessId       = $proc.Id
            InJob           = $inJob
            JoinedBeforeRun = $joinedBeforeRun
        }
    }
    finally {
        # A stop of the test or a throw above: never leave the program running.
        if ($started) { try { if (-not $proc.HasExited) { Stop-VmfBoundedProcessTree -Process $proc -Job $job -InJob $inJob } } catch { $null = $_ } }
        else {
            # A stop or a throw after the program was made and before it was
            # kept here: it is still suspended. Kill it, and end the job.
            if ($spawn) { try { $spawn.Process.Kill($true) } catch { $null = $_ } }
            if ($job -ne [IntPtr]::Zero) { try { $null = [VmfTestJobObject]::Terminate($job) } catch { $null = $_ } }
        }
        # Closes the thread handle; the program was run or killed above.
        if ($spawn -and $spawn.Thread -ne [IntPtr]::Zero) { try { $null = [VmfTestJobObject]::Resume($spawn) } catch { $null = $_ } }
        foreach ($reader in $readers) { try { $reader.Dispose() } catch { $null = $_ } }
        if ($spawn) { foreach ($handle in $spawn.StdOut, $spawn.StdErr) { if ($handle) { try { $handle.Dispose() } catch { $null = $_ } } } }
        $proc.Dispose()
        # Closing the handle ends nothing: the job has no kill-on-close limit,
        # so a process the program left when it ended by itself keeps running.
        if ($job -ne [IntPtr]::Zero) { try { [VmfTestJobObject]::Close($job) } catch { $null = $_ } }
    }
}
