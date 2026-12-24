# Packages build\windows\x64\runner\Release into dist\Lumen-Windows-Setup.exe.
# Run `flutter build windows --release` first.
$ErrorActionPreference = 'Stop'
Set-Location "$PSScriptRoot\..\.."
$release = 'build\windows\x64\runner\Release'

# Ship the Visual C++ runtime beside the exe. A clean Windows install does not
# have it, and without it the app dies on launch with "VCRUNTIME140_1.dll was
# not found".
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vs = & $vswhere -latest -products * -property installationPath
$crt = Get-ChildItem "$vs\VC\Redist\MSVC\*\x64\Microsoft.VC*.CRT" -Directory |
  Sort-Object FullName | Select-Object -Last 1
if (-not $crt) { throw 'Visual C++ runtime not found' }
Copy-Item "$($crt.FullName)\*.dll" $release

# media_kit's ANGLE bundle includes a zlib.dll built against the *debug* C
# runtime, which only exists on developer machines. Nothing imports it (the
# check below would say so), so it stays out of the installer.
Remove-Item "$release\zlib.dll" -ErrorAction SilentlyContinue

# Prove nothing still relies on a runtime DLL we did not ship. The build
# machine has them all in System32, so simply launching would not notice.
$dumpbin = Get-ChildItem "$vs\VC\Tools\MSVC\*\bin\Hostx64\x64\dumpbin.exe" |
  Sort-Object FullName | Select-Object -Last 1
$missing = Get-ChildItem $release -Recurse -Include *.exe, *.dll | ForEach-Object {
  $file = $_.Name
  & $dumpbin.FullName /nologo /dependents $_.FullName |
    Select-String '^\s+((msvcp|vcruntime|ucrtbased|concrt|vcomp|mfc|zlib)\S*\.dll)\s*$' |
    ForEach-Object { $_.Matches[0].Groups[1].Value } |
    Where-Object { -not (Test-Path "$release\$_") } |
    ForEach-Object { "$file needs $_" }
}
if ($missing) { throw "Missing runtime DLLs: $($missing -join '; ')" }

$version = (Select-String -Path pubspec.yaml -Pattern '^version:\s*([\d.]+)').Matches[0].Groups[1].Value
$iscc = "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
if (-not (Test-Path $iscc)) {
  choco install innosetup --version 6.7.1 -y --no-progress
  if (-not (Test-Path $iscc)) { throw 'Inno Setup 6 not found' }
}
& $iscc /Qp "/DAppVersion=$version" windows\installer\lumen.iss
if ($LASTEXITCODE) { throw "ISCC failed: $LASTEXITCODE" }
