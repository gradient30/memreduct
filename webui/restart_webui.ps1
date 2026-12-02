#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Low')]
param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lifecycle.ps1')
if (-not $PSCmdlet.ShouldProcess('127.0.0.1:8765', 'Restart MEM.REDUCT Web service')) { return }
$result = Ensure-MemReductWeb -ServerPath (Join-Path $PSScriptRoot 'server.ps1') -ForceRestart
Write-Host ('Web service is ready: ' + $result.Url)
