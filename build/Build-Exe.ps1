<#
    Builds dist\IntunePackager.exe: a single, console-less executable of the tool.

        powershell -NoProfile -ExecutionPolicy Bypass -File .\build\Build-Exe.ps1

    Uses the ps2exe module (PowerShell Gallery), installed for the current user if missing.
    src\Core.ps1 is embedded into the script before compiling, so the .exe needs no other files.
    It keeps bin\, profiles\ and settings.json next to itself, like the script does.
#>
param([string]$Version = '1.1.0.0')

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$dist = Join-Path $root 'dist'
New-Item -ItemType Directory -Force $dist | Out-Null

if (-not (Get-Module -ListAvailable ps2exe)) {
    Write-Host 'Installing the ps2exe module for the current user...'
    if (-not (Get-PackageProvider -ListAvailable NuGet -ErrorAction SilentlyContinue)) {
        Install-PackageProvider NuGet -MinimumVersion 2.8.5.201 -Scope CurrentUser -Force | Out-Null
    }
    Install-Module ps2exe -Scope CurrentUser -Force -Repository PSGallery
}
Import-Module ps2exe

# Embed the core: replace the CORE-INCLUDE region (which reads src\Core.ps1 from disk)
$ui   = [IO.File]::ReadAllText((Join-Path $root 'IntunePackager.ps1'))
$core = [IO.File]::ReadAllText((Join-Path $root 'src\Core.ps1'))
if ($core -match "(?m)^'@") { throw "src\Core.ps1 contains a line starting with '@, which cannot be embedded." }
$pattern = '(?s)#region CORE-INCLUDE.*?#endregion CORE-INCLUDE'
if ($ui -notmatch $pattern) { throw 'CORE-INCLUDE region not found in IntunePackager.ps1' }
$embedded = "#region CORE-INCLUDE (embedded by build\Build-Exe.ps1)`r`n`$script:CoreCode = @'`r`n$core`r`n'@`r`n#endregion CORE-INCLUDE"
$merged = [regex]::Replace($ui, $pattern, { param($m) $embedded })

# Embed the app icon (window/taskbar) as base64, and use it as the .exe's file icon
$icoPath = Join-Path $root 'assets\goose.ico'
$iconPattern = '(?s)#region ICON-INCLUDE.*?#endregion ICON-INCLUDE'
if ($merged -notmatch $iconPattern) { throw 'ICON-INCLUDE region not found in IntunePackager.ps1' }
$b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($icoPath))
$iconEmbedded = "#region ICON-INCLUDE (embedded by build\Build-Exe.ps1)`r`n`$script:IconBytes = [Convert]::FromBase64String('$b64')`r`n#endregion ICON-INCLUDE"
$merged = [regex]::Replace($merged, $iconPattern, { param($m) $iconEmbedded })
$mergedPath = Join-Path $dist 'IntunePackager.merged.ps1'
[IO.File]::WriteAllText($mergedPath, $merged, (New-Object Text.UTF8Encoding($true)))

$exe = Join-Path $dist 'IntunePackager.exe'
Invoke-ps2exe -inputFile $mergedPath -outputFile $exe -noConsole -STA -x64 -iconFile $icoPath `
    -title 'Intune Goose' -description 'Package .exe/.msi installers for Intune' -product 'Intune Goose' -version $Version
Remove-Item $mergedPath -Force
if (-not (Test-Path $exe)) { throw 'Build failed: no exe produced.' }
Write-Host "Built $exe ($([Math]::Round((Get-Item $exe).Length / 1KB)) KB)"
