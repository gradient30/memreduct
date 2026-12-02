#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$X64Exe,
    [string]$Arm64Exe,
    [string]$OutputDirectory
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$appHeader = [IO.File]::ReadAllText((Join-Path $repo 'src\app.h'))
if ($appHeader -notmatch '#define APP_VERSION L"([0-9.]+)"') { throw 'Cannot read APP_VERSION' }
$version = $Matches[1]
if (-not $X64Exe) {
    $X64Exe = Join-Path $repo 'bin\64\memreduct.exe'
    $nativeArm = Join-Path $repo 'bin\ARM64\memreduct.exe'
    if (-not $Arm64Exe -and (Test-Path -LiteralPath $nativeArm)) { $Arm64Exe = $nativeArm }
}
if (-not $Arm64Exe) { $Arm64Exe = $X64Exe; Write-Warning 'ARM64 slot uses the x64 compatibility binary.' }
foreach ($exe in @($X64Exe,$Arm64Exe)) {
    $file = Get-Item -LiteralPath $exe -ErrorAction Stop
    if ($file.VersionInfo.ProductVersion -ne $version -or $file.VersionInfo.FileVersion -ne $version) {
        throw "Binary version mismatch: $exe (expected $version). Compile before packaging."
    }
}
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $repo 'build' }
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
$OutputDirectory = (Resolve-Path -LiteralPath $OutputDirectory).Path
$setup = Join-Path $OutputDirectory "memreduct-$version-setup.exe"
$portable = Join-Path $OutputDirectory "memreduct-$version-bin.7z"
if ((Test-Path -LiteralPath $setup) -or (Test-Path -LiteralPath $portable)) { throw 'Output already exists; preserve the previous artifacts or select a new output directory.' }
$nsis = Get-Command makensis.exe -ErrorAction SilentlyContinue
$nsisPath = if ($nsis) { $nsis.Source } else { Join-Path ${env:ProgramFiles(x86)} 'NSIS\makensis.exe' }
$hasNsis = Test-Path -LiteralPath $nsisPath
$sevenZip = (Get-Command 7z.exe -ErrorAction Stop).Source
$stage = Join-Path $OutputDirectory ('.stage-' + [guid]::NewGuid().ToString('N'))
$runtime = @('server.ps1','lifecycle.ps1','open_web_home.ps1','stop_web.ps1','restart_webui.ps1','clash.ps1','index.html','clash.html')
foreach ($architecture in @('64','ARM64')) {
    $folder = Join-Path $stage $architecture
    New-Item -ItemType Directory -Path (Join-Path $folder 'webui'),(Join-Path $folder 'scripts') | Out-Null
    $exe = if ($architecture -eq '64') { $X64Exe } else { $Arm64Exe }
    Copy-Item -LiteralPath $exe -Destination (Join-Path $folder 'memreduct.exe')
    foreach ($name in @('History.txt','License.txt','Readme.txt','memreduct.lng')) {
        Copy-Item -LiteralPath (Join-Path $repo ('bin\' + $name)) -Destination $folder
    }
    foreach ($name in $runtime) { Copy-Item -LiteralPath (Join-Path $repo ('webui\' + $name)) -Destination (Join-Path $folder 'webui') }
    Copy-Item -LiteralPath (Join-Path $repo 'scripts\mem-clean.ps1') -Destination (Join-Path $folder 'scripts')
    [IO.File]::WriteAllText((Join-Path $folder 'portable.dat'), '#PORTABLE#')
}
Push-Location -LiteralPath $stage
try { & $sevenZip a '-t7z' '-mx=7' $portable '64' 'ARM64' | Out-Null; if ($LASTEXITCODE -ne 0) { throw 'Portable packaging failed' } }
finally { Pop-Location }
if ($hasNsis) {
    & $nsisPath '/V2' '/INPUTCHARSET' 'UTF8' "/DAPP_FILES_DIR=$stage" '/DAPP_NAME=Mem Reduct' '/DAPP_NAME_SHORT=memreduct' "/DAPP_VERSION=$version" ('/XOutFile \"{0}\"' -f $setup) (Join-Path $repo 'packaging\setup.nsi')
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $setup)) { throw 'NSIS packaging failed' }
} else { Write-Warning 'NSIS is unavailable; only the portable package was built.' }
$hashes = foreach ($file in @($setup,$portable) | Where-Object { Test-Path -LiteralPath $_ }) {
    $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
    '{0}  {1}' -f $hash, [IO.Path]::GetFileName($file)
}
[IO.File]::WriteAllLines((Join-Path $OutputDirectory "memreduct-$version.sha256"), $hashes, [Text.Encoding]::ASCII)
if ($hasNsis) { Write-Output "Installer: $setup" }
Write-Output "Portable: $portable"
