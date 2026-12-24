# Installs dist\Lumen-Windows-Setup.exe the way a user would, launches the
# installed app, and checks it really comes up. Leaves dist\launch.png.
$ErrorActionPreference = 'Stop'
Set-Location "$PSScriptRoot\..\.."
$data = "$env:LOCALAPPDATA\Lumen\Lumen"
$app = "$env:LOCALAPPDATA\Programs\Lumen"
if (-not $env:CI) { throw 'CI only: this wipes local Lumen data' }
if (Test-Path $data) { Remove-Item $data -Recurse -Force }

$p = Start-Process dist\Lumen-Windows-Setup.exe '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' -Wait -PassThru
if ($p.ExitCode) { throw "Installer exited $($p.ExitCode)" }

$lumen = Start-Process "$app\lumen.exe" -PassThru
$deadline = (Get-Date).AddSeconds(60)
while (-not (Test-Path "$data\lumen.db")) {
  if ($lumen.HasExited) { throw "Lumen exited with $($lumen.ExitCode)" }
  if ((Get-Date) -gt $deadline) { throw 'Lumen never opened its database' }
  Start-Sleep -Milliseconds 500
}
Start-Sleep 8
$lumen.Refresh()
if ($lumen.HasExited) { throw "Lumen exited with $($lumen.ExitCode)" }
if ($lumen.MainWindowTitle -ne 'Lumen') { throw "Unexpected window: '$($lumen.MainWindowTitle)'" }

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
$b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
$shot = New-Object System.Drawing.Bitmap $b.Width, $b.Height
[System.Drawing.Graphics]::FromImage($shot).CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
$shot.Save("$PWD\dist\launch.png")

# A second launch must hand over to the first, not open the database twice.
$second = Start-Process "$app\lumen.exe" -PassThru
if (-not $second.WaitForExit(15000)) { throw 'A second instance kept running' }

$lumen.CloseMainWindow() | Out-Null
if (-not $lumen.WaitForExit(15000)) { throw 'Lumen did not close' }

$u = Start-Process "$app\unins000.exe" '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' -Wait -PassThru
if ($u.ExitCode) { throw "Uninstaller exited $($u.ExitCode)" }
if (-not (Test-Path "$data\lumen.db")) { throw 'Uninstall removed user data without asking' }
Write-Host 'Install, launch, single instance, close and uninstall all OK'
