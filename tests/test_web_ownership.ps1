$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\webui\lifecycle.ps1')
$server = (Resolve-Path (Join-Path $PSScriptRoot '..\webui\server.ps1')).Path
function Get-NetTCPConnection { param($LocalAddress,$LocalPort,$State,$ErrorAction) [pscustomobject]@{OwningProcess=123} }
function Get-CimInstance {
    param($ClassName,$Filter,$ErrorAction)
    [pscustomobject]@{ProcessId=123;Name='powershell.exe';CommandLine=$script:OwnerCommand;CreationDate=(Get-Date)}
}
$script:OwnerCommand = 'powershell.exe -File webui\server.ps1'
$rejected = $false
try { Get-MemReductWebOwner -Port 8765 -ServerPath $server | Out-Null }
catch { $rejected = $_.Exception.Message -match 'relative script path' }
if (-not $rejected) { throw 'Relative command line could authorize the wrong process' }
$script:OwnerCommand = 'powershell.exe -File "' + $server + '" -AutomaticStartup'
$owner = Get-MemReductWebOwner -Port 8765 -ServerPath $server
if ($owner.ProcessId -ne 123) { throw 'Known absolute runtime was rejected' }
$script:OwnerCommand = 'powershell.exe -Command "Write-Output -File ' + $server + '"'
$rejected = $false
try { Get-MemReductWebOwner -Port 8765 -ServerPath $server | Out-Null }
catch { $rejected = $_.Exception.Message -match 'another program' }
if (-not $rejected) { throw 'A -Command argument was mistaken for the host -File option' }
Write-Host 'PASS: relative script ownership is rejected and the absolute runtime is accepted'
