# Real isolated service lifecycle checks. No memory cleanup or proxy changes.
$ErrorActionPreference = 'Stop'
$module = Join-Path $PSScriptRoot '..\webui\lifecycle.ps1'
if (-not (Test-Path -LiteralPath $module)) { throw 'Web lifecycle module is missing' }
. $module
function Assert([bool]$condition, [string]$message) { if (-not $condition) { throw $message } }
function Free-Port {
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $l.Start(); $n = ([Net.IPEndPoint]$l.LocalEndpoint).Port; $l.Stop(); return $n
}
$root = Join-Path $env:TEMP ('memreduct web recovery ' + [guid]::NewGuid().ToString('N'))
$web = Join-Path $root 'webui'
$processes = @()
$result = $null
try {
    New-Item -ItemType Directory -Path $web | Out-Null
    foreach ($name in @('index.html','clash.html','clash.ps1','lifecycle.ps1','stop_web.ps1')) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot ('..\webui\' + $name)) -Destination $web
    }
    $port = Free-Port
    $server = Join-Path $web 'server.ps1'
    $source = [IO.File]::ReadAllText((Resolve-Path (Join-Path $PSScriptRoot '..\webui\server.ps1')).Path)
    $source = [regex]::Replace($source, '(?m)^\$Port\s*=\s*8765\s*$', ('$Port = ' + $port))
    $statsRoute = "'/api/stats' { Send-Json `$stream (Get-Stats) }"
    Assert ($source.Contains($statsRoute)) 'Unable to isolate slow API fixture'
    $source = $source.Replace($statsRoute, "'/api/stats' { Start-Sleep -Seconds 5; Send-Json `$stream @{ ok=`$true } }")
    [IO.File]::WriteAllText($server, $source, [Text.UTF8Encoding]::new($true))
    $result = Ensure-MemReductWeb -ServerPath $server -Port $port -StartupTimeoutSeconds 30
    Assert ($result.Mode -eq 'started' -and (Test-MemReductWeb -Port $port)) 'Stopped service did not become ready'
    $processes += $result.ProcessId
    $again = Ensure-MemReductWeb -ServerPath $server -Port $port -StartupTimeoutSeconds 15
    Assert ($again.Mode -eq 'reused') 'Healthy service should be reused'
    Assert ((Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort $port -State Listen).OwningProcess -eq $result.ProcessId) 'Healthy service was replaced'
    Write-Host 'PASS: cold start and healthy reuse with paths containing spaces'

    $requestFile = Join-Path $root 'request.ps1'
    [IO.File]::WriteAllText($requestFile, "param(`$Port)`n`$ProgressPreference='SilentlyContinue'`nInvoke-RestMethod -Uri (`"http://127.0.0.1:`$Port/api/stats`") -TimeoutSec 20 | Out-Null")
    $requestProcess = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -PassThru -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File', ('"{0}"' -f $requestFile), $port)
    $processes += $requestProcess.Id
    for ($i=0; $i -lt 80 -and (Get-MemReductWebDeadline $result.ProcessId) -eq 0; $i++) { Start-Sleep -Milliseconds 100 }
    Assert ((Get-MemReductWebDeadline $result.ProcessId) -gt 0) 'Slow API fixture did not begin'
    $duringWork = Ensure-MemReductWeb -ServerPath $server -Port $port
    Assert ($duringWork.Mode -eq 'reused') 'A legitimate slow API request caused a restart'
    Assert ($requestProcess.WaitForExit(20000) -and $requestProcess.ExitCode -eq 0) 'Slow API request was interrupted'
    Write-Host 'PASS: legitimate slow API operation is allowed to finish'

    # A slow client occupies the single-request server so its health probe times out.
    $stall = Join-Path $root 'stall.py'
    $ready = Join-Path $root 'stall-ready'
    [IO.File]::WriteAllText($stall, "import socket,sys,time,pathlib`ns=socket.create_connection(('127.0.0.1',int(sys.argv[1])))`ns.sendall(b'GET / HTTP/1.1\r\nHost: localhost\r\nX-Stall: ')`npathlib.Path(sys.argv[2]).write_text('ready')`nfor i in range(60):`n s.sendall(b'x'); time.sleep(0.3)`n")
    $client = Start-Process -FilePath (Get-Command python.exe).Source -WindowStyle Hidden -PassThru -ArgumentList @(('"{0}"' -f $stall), $port, ('"{0}"' -f $ready))
    $processes += $client.Id
    for ($i=0; $i -lt 50 -and -not (Test-Path $ready); $i++) { Start-Sleep -Milliseconds 100 }
    Assert (Test-Path $ready) 'Stall client did not connect'
    $recovered = Ensure-MemReductWeb -ServerPath $server -Port $port -StartupTimeoutSeconds 15
    $processes += $recovered.ProcessId
    Assert ($recovered.Mode -eq 'restarted' -and $recovered.ProcessId -ne $result.ProcessId) 'Unresponsive owned service did not restart'
    Assert (Test-MemReductWeb -Port $port) 'Recovered service is not ready'
    Write-Host 'PASS: unresponsive owned service is restarted and checked'

    $foreignPort = Free-Port
    $foreign = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $foreignPort)
    $foreign.Start()
    try {
        $rejected = $false
        try { Ensure-MemReductWeb -ServerPath $server -Port $foreignPort -StartupTimeoutSeconds 2 | Out-Null }
        catch { $rejected = $_.Exception.Message -match 'another program' }
        Assert $rejected 'Foreign listener was not rejected'
        Assert $foreign.Server.IsBound 'Foreign listener was stopped'
    } finally { $foreign.Stop() }
    Write-Host 'PASS: unrelated port owner is preserved'

    # Two independent launchers must share one service, including on a cold start.
    $currentOwner = Get-MemReductWebOwner -Port $port -ServerPath $server
    Stop-MemReductWebOwner $currentOwner
    $runner = Join-Path $root 'ensure.ps1'
    [IO.File]::WriteAllText($runner, @'
param($Server, $Port, $Output)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'webui\lifecycle.ps1')
$r = Ensure-MemReductWeb -ServerPath $Server -Port ([int]$Port)
[IO.File]::WriteAllText($Output, ($r | ConvertTo-Json -Compress))
'@)
    $runs = @()
    foreach ($id in @(1,2)) {
        $output = Join-Path $root ("result$id.json")
        $p = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -PassThru -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File', ('"{0}"' -f $runner), ('"{0}"' -f $server), $port, ('"{0}"' -f $output))
        $runs += [pscustomobject]@{ Process=$p; Output=$output }
    }
    foreach ($run in $runs) { Assert ($run.Process.WaitForExit(60000) -and $run.Process.ExitCode -eq 0) 'Concurrent launcher failed' }
    $results = @($runs | ForEach-Object { Get-Content -LiteralPath $_.Output -Raw | ConvertFrom-Json })
    $started = @($results | Where-Object Mode -eq 'started')
    Write-Host ('Concurrent results: ' + ($results | ConvertTo-Json -Compress))
    foreach ($entry in $results) { if ($entry.ProcessId -gt 0) { $processes += $entry.ProcessId } }
    Assert ($started.Count -eq 1 -and @($results | Where-Object Mode -eq 'reused').Count -eq 1) 'Concurrent clicks started duplicate services'
    $processes += $started[0].ProcessId
    Write-Host 'PASS: concurrent launchers share exactly one service'

    $script:BrowserCalls = 0
    function Start-Process {
        [CmdletBinding()]
        param($FilePath, $ArgumentList, $WindowStyle, [switch]$PassThru, $WorkingDirectory, $RedirectStandardOutput, $RedirectStandardError)
        if ($FilePath -like 'http://127.0.0.1:*') { $script:BrowserCalls++; return }
        Microsoft.PowerShell.Management\Start-Process @PSBoundParameters
    }
    Open-MemReductWeb -ServerPath $server -Port $port | Out-Null
    Assert ($script:BrowserCalls -eq 1) 'Ready service did not open the browser'
    $failedPort = Free-Port
    $broken = Join-Path $root 'broken-server.ps1'
    [IO.File]::WriteAllText($broken, 'exit 23')
    $failed = $false
    try { Open-MemReductWeb -ServerPath $broken -Port $failedPort -StartupTimeoutSeconds 3 | Out-Null }
    catch { $failed = $_.Exception.Message -match 'exited|not become ready' }
    Assert $failed 'Startup failure was reported as success'
    Assert ($script:BrowserCalls -eq 1) 'Browser was opened despite failed startup'
    Write-Host 'PASS: browser opens only after successful readiness verification'

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $web 'stop_web.ps1') -Port $port
    Assert ($LASTEXITCODE -eq 0 -and (Test-Path (Join-Path $web '.stopping'))) 'Uninstall did not establish shutdown state'
    Assert (-not (Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) 'Shutdown left the owned listener running'
    $stopped = $false
    try { Open-MemReductWeb -ServerPath $server -Port $port | Out-Null }
    catch { $stopped = $_.Exception.Message -match 'updated or uninstalled' }
    Assert ($stopped -and $script:BrowserCalls -eq 1) 'A launcher restarted the service during uninstall'
    Write-Host 'PASS: shutdown blocks new launches and stops its owned service'
} finally {
    foreach ($processId in ($processes | Select-Object -Unique)) {
        $remaining = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $processId) -ErrorAction SilentlyContinue
        if ($remaining -and $remaining.CommandLine -and $remaining.CommandLine.IndexOf($root, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            Stop-Process -Id $processId -ErrorAction SilentlyContinue
            Wait-Process -Id $processId -Timeout 5 -ErrorAction SilentlyContinue
        }
    }
    if (Test-Path -LiteralPath $root) {
        $resolved = (Resolve-Path -LiteralPath $root).Path
        $temp = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') + '\'
        if (-not $resolved.StartsWith($temp, [StringComparison]::OrdinalIgnoreCase)) { throw 'Refusing cleanup outside TEMP' }
        Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction Continue
    }
}
