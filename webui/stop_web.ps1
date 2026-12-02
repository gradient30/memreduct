#Requires -Version 5.1
param([int]$Port = 8765, [string]$ServerPath)
# Stop only this installed runtime during uninstall; never another copy.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lifecycle.ps1')
if (-not $ServerPath) { $ServerPath = Join-Path $PSScriptRoot 'server.ps1' }
$server = (Resolve-Path -LiteralPath $ServerPath).Path
$marker = Join-Path (Split-Path -Parent $server) '.stopping'
$hadMarker = Test-Path -LiteralPath $marker
$wroteMarker = $false
$mutex = [Threading.Mutex]::new($false, "Local\MemReduct-WebHome-$Port")
$locked = $false
try {
    try { $locked = $mutex.WaitOne(45000) }
    catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { throw 'Web startup is still running; retry uninstall.' }
    if (-not $hadMarker) {
        $stream = [IO.File]::Open($marker, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $wroteMarker = $true
        $stream.Dispose()
    }
    foreach ($owner in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction Stop)) {
        $path = Get-MemReductServerArgument $owner.CommandLine
        if ($path) {
            if ([string]::Equals($path, $server, [StringComparison]::OrdinalIgnoreCase)) { Stop-MemReductWebOwner $owner }
        }
    }
} catch {
    if ($wroteMarker -and -not $hadMarker) { Remove-Item -LiteralPath $marker -ErrorAction SilentlyContinue }
    throw
} finally {
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
