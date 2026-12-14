# Compare packaged Win64 programs on a disposable Windows CI runner.
param(
    [Parameter(Mandatory)][string] $Baseline,
    [Parameter(Mandatory)][string] $Candidate,
    [Parameter(Mandatory)][string] $Simulated,
    [ValidateSet('Baseline','Candidate')][string] $First = 'Baseline'
)
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Run on Windows with pwsh.' }

# Lazarus has a hidden application window. Enumerate by process and require
# the visible Double Commander form, then send WM_NULL to its GUI thread.
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class DCWindow {
    delegate bool Visitor(IntPtr hwnd, IntPtr data);
    [DllImport("user32")] static extern bool EnumWindows(Visitor callback, IntPtr data);
    [DllImport("user32")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32")] static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32", CharSet=CharSet.Unicode)]
    static extern int GetWindowText(IntPtr hwnd, StringBuilder text, int max);
    [DllImport("user32")] static extern IntPtr SendMessageTimeoutW(IntPtr hwnd, uint msg,
        UIntPtr w, IntPtr l, uint flags, uint ms, out UIntPtr result);
    [DllImport("user32")] static extern bool PostMessageW(IntPtr hwnd, uint msg, UIntPtr w, IntPtr l);
    public static IntPtr Find(int pid) {
        IntPtr match = IntPtr.Zero;
        EnumWindows((h, data) => {
            uint owner;
            GetWindowThreadProcessId(h, out owner);
            if (owner != pid || !IsWindowVisible(h)) return true;
            var title = new StringBuilder(1024);
            GetWindowText(h, title, title.Capacity);
            if (!title.ToString().Contains("Double Commander [DCStartup]")) return true;
            match = h;
            return false;
        }, IntPtr.Zero);
        return match;
    }
    public static bool Ping(IntPtr h) {
        UIntPtr result;
        return SendMessageTimeoutW(h, 0, UIntPtr.Zero, IntPtr.Zero, 3, 2000, out result) != IntPtr.Zero;
    }
    public static bool Close(IntPtr h) {
        return PostMessageW(h, 0x10, UIntPtr.Zero, IntPtr.Zero);
    }
}
'@
[void][DCWindow]::Find(-1) # initialize the probe outside both timers

function Measure-DCStartup([string] $Build, [int] $Trial, [switch] $Delay, [switch] $WaitForDetails) {
    $exe = if ($Delay) { (Resolve-Path -LiteralPath $Simulated).Path } else { $programs[$Build] }
    $config = Join-Path $temp $Build
    $debugFile = Join-Path $temp "$Build-$Trial.log"
    $psi = [System.Diagnostics.ProcessStartInfo]::new($exe)
    $psi.WorkingDirectory = Split-Path -Parent $exe
    $psi.UseShellExecute = $false
    foreach ($arg in @("--config-dir=$config", "--debug-log=$debugFile", '--no-splash', '--servername=DCStartup')) {
        $psi.ArgumentList.Add($arg)
    }
    if ($Trial -eq 0) {
        foreach ($arg in @('-L', $left, '-R', $right)) { $psi.ArgumentList.Add($arg) }
    }
    [void] $psi.Environment.Remove('DC_TEST_DRIVE_DELAY_MS')
    if ($Delay) { $psi.Environment['DC_TEST_DRIVE_DELAY_MS'] = '5000' }

    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        do {
            if ($proc.HasExited) { throw "Exited early with code $($proc.ExitCode)" }
            if ($timer.Elapsed.TotalSeconds -gt 30) { throw 'No main window in 30 seconds' }
            $hwnd = [DCWindow]::Find($proc.Id)
            if ($hwnd -eq [IntPtr]::Zero) { [System.Threading.Thread]::Sleep(10) }
        } while ($hwnd -eq [IntPtr]::Zero)
        $visible = $timer.ElapsedMilliseconds
        if (-not [DCWindow]::Ping($hwnd)) { throw 'Window did not respond on show' }
        $ready = $timer.ElapsedMilliseconds
        # Allow queued callbacks to run before checking UI responsiveness again.
        if ($WaitForDetails) { Start-Sleep -Milliseconds 6200 }
        elseif ($Trial -eq 0) { Start-Sleep -Milliseconds 1500 }
        else { Start-Sleep -Milliseconds 450 }
        if (-not [DCWindow]::Ping($hwnd)) { throw 'Window stopped responding' }
        $closing = $timer.ElapsedMilliseconds
        if (-not [DCWindow]::Close($hwnd)) { throw 'WM_CLOSE failed' }
        if (-not $proc.WaitForExit(12000)) { throw 'Timed out during shutdown' }
        $total = $timer.ElapsedMilliseconds
        if ($proc.ExitCode -ne 0) { throw "Exit code $($proc.ExitCode)" }
        Write-Host "$Build trial=$Trial visible=$visible ms responsive=$ready ms close=$($total-$closing) ms"
        if ($Build -eq 'Candidate') {
            $text = Get-Content -LiteralPath $debugFile -Raw
            if ($Trial -eq 0 -or $Delay) {
                $text -split '\r?\n' | Where-Object { $_ -match 'FastStart:' } | ForEach-Object { Write-Host $_ }
            }
            if ($text -match 'FastStart: drive details applied') { $script:applied = $true }
            if ($Delay) {
                if ($text -notmatch 'FastStart: drive delay 5000') { throw 'No evidence of test delay' }
                if ($WaitForDetails) {
                    if ($ready -ge 5000 -or $text -notmatch 'FastStart: drive details applied') {
                        throw 'Drive details were not applied after a responsive launch'
                    }
                    Write-Host 'PASS: drive details applied after the simulated delay'
                } else {
                    if ($total -ge 5000) { throw "Launch through shutdown took $total ms with delayed scan" }
                    Write-Host "PASS: startup, two UI pings and shutdown in $total ms during 5000 ms drive delay"
                }
            }
        }
        return $ready
    } catch {
        if (Test-Path -LiteralPath $debugFile) { Get-Content -LiteralPath $debugFile -Tail 35 | Out-Host }
        throw
    } finally {
        if (-not $proc.HasExited) { $proc.Kill(); $proc.WaitForExit() }
        $proc.Dispose()
    }
}

$programs = @{ Baseline = (Resolve-Path -LiteralPath $Baseline).Path
               Candidate = (Resolve-Path -LiteralPath $Candidate).Path }
$temp = [System.IO.Directory]::CreateTempSubdirectory('dc-start-').FullName
try {
    $left = (New-Item -ItemType Directory -Path "$temp\left panel").FullName
    $right = (New-Item -ItemType Directory -Path "$temp\right panel").FullName
    $times = @{ Baseline = @(); Candidate = @() }
    $applied = $false
    # First launch includes configuration creation. Report it separately.
    foreach ($i in 0..3) {
        $order = if (($i % 2 -eq 1) -xor ($First -eq 'Candidate')) { 'Candidate', 'Baseline' } else { 'Baseline', 'Candidate' }
        foreach ($build in $order) {
            $times[$build] += Measure-DCStartup $build $i
        }
    }
    foreach ($build in 'Baseline', 'Candidate') {
        $values = $times[$build]
        $median = ($values[1..3] | Sort-Object)[1]
        Write-Host "$build first responsive=$($values[0]) ms repeat median=$median ms"
    }
    if (-not $applied) { throw 'Drive details never applied on normal launches' }

    # Restore a missing inactive folder and close while the slow probe runs.
    $tabs = Join-Path $temp 'Candidate\tabs.xml'
    [xml]$xml = Get-Content -LiteralPath $tabs -Raw
    $leftTabs = $xml.SelectSingleNode('//OpenedTabs/Left')
    $missing = "$temp\missing folder\"
    $clone = $leftTabs.SelectSingleNode('Tab').CloneNode($true)
    foreach ($node in $clone.SelectNodes('.//Paths/Path')) { $node.InnerText = $missing }
    [void]$leftTabs.AppendChild($clone)
    $xml.Save($tabs)
    [void](Measure-DCStartup 'Candidate' 4 -Delay)
    [void](Measure-DCStartup 'Candidate' 5 -Delay -WaitForDetails)
    [xml]$saved = Get-Content -LiteralPath $tabs -Raw
    if ($saved.SelectSingleNode('//OpenedTabs/Left/ActiveTab').InnerText -ne '0') {
        throw 'An inactive tab was selected on startup'
    }
    foreach ($item in @(@('Left/Tab[1]', $left), @('Right/Tab[1]', $right), @('Left/Tab[2]', $missing))) {
        $paths = $saved.SelectSingleNode("//OpenedTabs/$($item[0])/FileView/History/Entry[@Active='True']/Paths")
        $path = $paths.SelectSingleNode("Path[@Active='True']")
        if (-not $path) { $path = $paths.SelectSingleNode('Path[last()]') }
        if ($item[1].TrimEnd('\') -ne $path.InnerText.TrimEnd('\')) {
            throw "Saved path changed from $($item[1]) to $($path.InnerText)"
        }
    }
    Write-Host 'PASS: both panel paths and inactive unavailable tab preserved'
} finally {
    Remove-Item -LiteralPath $temp -Recurse -Force
}
