#Requires -Version 5.1
# Shared service startup/recovery logic. Does not open a browser or show UI.
Add-Type -AssemblyName System.Net.Http
function Test-MemReductWeb {
    param([int]$Port = 8765)
    $response = $null
    $client = $null
    $handler = $null
    try {
        $handler = [Net.Http.HttpClientHandler]::new()
        $handler.UseProxy = $false
        $handler.AllowAutoRedirect = $false
        $client = [Net.Http.HttpClient]::new($handler)
        $client.Timeout = [TimeSpan]::FromMilliseconds(1500)
        $client.MaxResponseContentBufferSize = 131072
        $response = $client.GetAsync("http://127.0.0.1:$Port/").GetAwaiter().GetResult()
        if ([int]$response.StatusCode -ne 200) { return $false }
        $html = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        return ($html -match '<title>MEM' -and $html -match 'href="/clash"')
    } catch { return $false }
    finally {
        if ($response) { $response.Dispose() }
        if ($client) { $client.Dispose() }
        if ($handler) { $handler.Dispose() }
    }
}

function Get-MemReductServerArgument {
    param([string]$CommandLine)
    # Only the host's real -File option is meaningful. Never match inside -Command.
    $options = '(?:(?:-NoProfile|-NoLogo|-NonInteractive|-NoExit|-STA|-MTA)|(?:-ExecutionPolicy\s+(?:Bypass|RemoteSigned|Unrestricted|Restricted|AllSigned))|(?:-WindowStyle\s+(?:Hidden|Normal|Minimized|Maximized)))'
    $pattern = '(?i)^\s*(?:"[^"]+"|[^\s"]+)\s+(?:' + $options + '\s+)*-File\s+(?:"([^"]+)"|([^\s]+))(?:\s|$)'
    if ($CommandLine -match $pattern) { if ($Matches[1]) { return $Matches[1] } else { return $Matches[2] } }
    return $null
}

function Get-MemReductWebOwner {
    param([int]$Port, [string]$ServerPath)
    $owners = @(Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty OwningProcess -Unique)
    if (-not $owners.Count) { return $null }
    if ($owners.Count -ne 1) { throw "Port $Port has multiple owners." }
    $owner = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $owners[0]) -ErrorAction Stop
    $candidate = Get-MemReductServerArgument $owner.CommandLine
    if (-not $owner -or $owner.Name -notin @('powershell.exe','pwsh.exe') -or
        -not $candidate) {
        throw "Port $Port is occupied by another program; no process was stopped."
    }
    if ($candidate -notmatch '^(?:[a-zA-Z]:[\\/]|[\\/]{2}[^\\/]+[\\/][^\\/]+[\\/])') {
        throw "Port $Port is occupied by another program with an unverified relative script path; no process was stopped."
    }
    $candidate = [IO.Path]::GetFullPath($candidate)
    $trusted = [string]::Equals($candidate, $ServerPath, [StringComparison]::OrdinalIgnoreCase)
    # Permit the identical runtime launched from a source checkout or another copy.
    if (-not $trusted -and [IO.Path]::GetFileName($candidate) -ieq 'server.ps1' -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        $trusted = (Get-FileHash -LiteralPath $candidate -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $ServerPath -Algorithm SHA256).Hash
    }
    if (-not $trusted) { throw "Port $Port is occupied by another program; no process was stopped." }
    return $owner
}

function Stop-MemReductWebOwner {
    param($Owner)
    $current = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $Owner.ProcessId) -ErrorAction Stop
    if (-not $current) { return }
    if ($current.CreationDate -ne $Owner.CreationDate -or $current.CommandLine -cne $Owner.CommandLine) {
        throw 'The service process changed; retry the operation.'
    }
    Stop-Process -Id $Owner.ProcessId -ErrorAction Stop
    Wait-Process -Id $Owner.ProcessId -Timeout 8 -ErrorAction SilentlyContinue
}

function Get-MemReductWebDeadline {
    param([int]$ProcessId)
    $map = $null
    $view = $null
    try {
        $map = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting("Local\MemReduct-WebActivity-$ProcessId", [IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
        $view = $map.CreateViewAccessor(0, 8, [IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
        return $view.ReadInt64(0)
    } catch [IO.FileNotFoundException] { return [int64]0 }
    finally {
        if ($view) { $view.Dispose() }
        if ($map) { $map.Dispose() }
    }
}

function Ensure-MemReductWeb {
    param(
        [Parameter(Mandatory=$true)][string]$ServerPath,
        [ValidateRange(1024,65535)][int]$Port = 8765,
        [ValidateRange(1,60)][int]$StartupTimeoutSeconds = 30,
        [switch]$ForceRestart
    )
    $ServerPath = (Resolve-Path -LiteralPath $ServerPath -ErrorAction Stop).Path
    $stoppingMarker = Join-Path (Split-Path -Parent $ServerPath) '.stopping'
    $mutex = [Threading.Mutex]::new($false, "Local\MemReduct-WebHome-$Port")
    $locked = $false
    $started = $null
    $requestGate = $null
    $gateAcquired = $false
    try {
        try { $locked = $mutex.WaitOne(45000) }
        catch [Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { throw 'Another Web startup is still running; try again shortly.' }
        if ((Test-Path -LiteralPath $stoppingMarker) -or -not (Test-Path -LiteralPath $ServerPath)) { throw 'Web runtime is being updated or uninstalled; retry after installation completes.' }
        $url = "http://127.0.0.1:$Port/"
        if (-not $ForceRestart -and (Test-MemReductWeb -Port $Port)) {
            return [pscustomobject]@{ Mode='reused'; Url=$url; ProcessId=0 }
        }
        $owner = Get-MemReductWebOwner -Port $Port -ServerPath $ServerPath
        if ($owner -and -not $ForceRestart) {
            try { $requestGate = [Threading.Mutex]::OpenExisting("Local\MemReduct-WebBusy-$($owner.ProcessId)") }
            catch [Threading.WaitHandleCannotBeOpenedException] { }
            while ($true) {
                while ((Get-MemReductWebDeadline -ProcessId $owner.ProcessId) -gt [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) {
                    if (Test-MemReductWeb -Port $Port) { return [pscustomobject]@{ Mode='reused'; Url=$url; ProcessId=$owner.ProcessId } }
                    Start-Sleep -Milliseconds 200
                }
                if ($requestGate -and -not $gateAcquired) {
                    try { $gateAcquired = $requestGate.WaitOne(0) }
                    catch [Threading.AbandonedMutexException] { $gateAcquired = $true }
                }
                if (Test-MemReductWeb -Port $Port) { return [pscustomobject]@{ Mode='reused'; Url=$url; ProcessId=$owner.ProcessId } }
                # A legitimate API may have begun during the last probe.
                if (-not $gateAcquired -and (Get-MemReductWebDeadline -ProcessId $owner.ProcessId) -gt [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) { continue }
                break
            }
        }
        $mode = 'started'
        if ($owner) { Stop-MemReductWebOwner $owner; $mode = 'restarted' }
        $logDir = Join-Path $env:LOCALAPPDATA 'MemReduct\WebLogs'
        New-Item -ItemType Directory -Path $logDir -Force -ErrorAction Stop | Out-Null
        $log = Join-Path $logDir ('startup-' + [guid]::NewGuid().ToString('N'))
        $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $arguments = @('-NoProfile','-ExecutionPolicy','Bypass','-File', ('"{0}"' -f $ServerPath))
        if (-not $ForceRestart -or ($owner -and $owner.CommandLine -match '(?i)(?:^|\s)-AutomaticStartup(?:\s|$)')) { $arguments += '-AutomaticStartup' }
        $started = Start-Process -FilePath $powershell -WindowStyle Hidden -PassThru -ErrorAction Stop `
            -WorkingDirectory (Split-Path -Parent $ServerPath) `
            -ArgumentList $arguments `
            -RedirectStandardOutput ($log + '.out.log') -RedirectStandardError ($log + '.err.log')
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while ($watch.Elapsed.TotalSeconds -lt $StartupTimeoutSeconds) {
            if (Test-Path -LiteralPath $stoppingMarker) { throw 'Web runtime is being updated or uninstalled.' }
            if ($started.HasExited) { throw "Web service exited with code $($started.ExitCode). Logs: $log" }
            if (Test-MemReductWeb -Port $Port) {
                return [pscustomobject]@{ Mode=$mode; Url=$url; ProcessId=$started.Id }
            }
            Start-Sleep -Milliseconds 150
        }
        throw "Web service did not become ready. Logs: $log"
    } catch {
        if ($started -and -not $started.HasExited) {
            # Only clean up the exact child created by this invocation.
            Stop-Process -Id $started.Id -ErrorAction SilentlyContinue
            Wait-Process -Id $started.Id -Timeout 5 -ErrorAction SilentlyContinue
        }
        throw
    } finally {
        if ($requestGate) { if ($gateAcquired) { $requestGate.ReleaseMutex() }; $requestGate.Dispose() }
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Open-MemReductWeb {
    param([Parameter(Mandatory=$true)][string]$ServerPath, [int]$Port = 8765, [int]$StartupTimeoutSeconds = 30)
    $result = Ensure-MemReductWeb -ServerPath $ServerPath -Port $Port -StartupTimeoutSeconds $StartupTimeoutSeconds
    Start-Process -FilePath $result.Url -ErrorAction Stop
    return $result
}
