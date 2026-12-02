#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
try {
    . (Join-Path $PSScriptRoot 'lifecycle.ps1')
    Open-MemReductWeb -ServerPath (Join-Path $PSScriptRoot 'server.ps1') | Out-Null
} catch {
    Add-Type -AssemblyName PresentationFramework
    [System.Windows.MessageBox]::Show(
        "Web 主页暂时无法打开。请检查端口是否被占用，或重新安装应用后重试。`n`n" + $_.Exception.Message,
        'Mem Reduct', 'OK', 'Error') | Out-Null
    exit 1
}
