<#
    Tests for src\Core.ps1. No dependencies (works on stock Windows PowerShell 5.1).

        powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1

    Exit code = number of failed tests. Tests marked [online] need winget and internet access
    and are skipped with -Offline.
#>
param([switch]$Offline)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\src\Core.ps1')

$script:Pass = 0; $script:Fail = 0
function Test-Case([string]$Name, [scriptblock]$Body) {
    try { & $Body; $script:Pass++; Write-Host "  PASS  $Name" -ForegroundColor Green }
    catch { $script:Fail++; Write-Host "  FAIL  $Name`n        $($_.Exception.Message)" -ForegroundColor Red }
}
function Assert-Equal($Expected, $Actual, [string]$What = 'value') {
    if ("$Expected" -cne "$Actual") { throw "$What`n          expected: $Expected`n          actual:   $Actual" }
}
function Assert-True($Cond, [string]$What) { if (-not $Cond) { throw $What } }
function New-Entry([string]$Us, [string]$Qs = '', [string]$KeyName = 'App', $WindowsInstaller = $null) {
    [pscustomobject]@{ UninstallString = $Us; QuietUninstallString = $Qs; KeyName = $KeyName; WindowsInstaller = $WindowsInstaller }
}
function Get-Uninstall($entry, $info = $null) { (Convert-UninstallString $entry $info).Command }

Write-Host "`nCommand-line helpers"
Test-Case 'Split-CommandLine handles quoted paths' {
    $exe, $a = Split-CommandLine '"C:\Program Files\App\unins000.exe" /LOG'
    Assert-Equal 'C:\Program Files\App\unins000.exe' $exe; Assert-Equal '/LOG' $a
}
Test-Case 'Split-CommandLine handles unquoted paths with spaces' {
    $exe, $a = Split-CommandLine 'C:\Program Files\Realtek\RtlUpd64.exe -r -m'
    Assert-Equal 'C:\Program Files\Realtek\RtlUpd64.exe' $exe; Assert-Equal '-r -m' $a
}
Test-Case 'Add-Arg does not duplicate and does not confuse /S with /SILENT' {
    Assert-Equal '/SILENT /S' (Add-Arg '/SILENT' '/S')
    Assert-Equal '/S' (Add-Arg '/S' '/S')
}

Write-Host "`nUninstall string conversion"
Test-Case 'MSI GUID from msiexec /I' {
    Assert-Equal 'msiexec /x "{13A4EE12-23EA-3371-91EE-EFB36DDFFF3E}" /qn /norestart' (Get-Uninstall (New-Entry 'MsiExec.exe /I{13A4EE12-23EA-3371-91EE-EFB36DDFFF3E}'))
}
Test-Case 'MSI GUID from WindowsInstaller flag' {
    Assert-Equal 'msiexec /x "{13A4EE12-23EA-3371-91EE-EFB36DDFFF3E}" /qn /norestart' (Get-Uninstall (New-Entry '"C:\x\setup.exe" -remove' '' '{13A4EE12-23EA-3371-91EE-EFB36DDFFF3E}' 1))
}
Test-Case 'Inno: /SILENT and /LOG replaced with /VERYSILENT' {
    Assert-Equal '"C:\Program Files\NordVPN\unins000.exe" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART' (Get-Uninstall (New-Entry '"C:\Program Files\NordVPN\unins000.exe" /LOG' '"C:\Program Files\NordVPN\unins000.exe" /SILENT'))
}
Test-Case 'NVIDIA NVI2 gets -silent' {
    Assert-Equal '"C:\WINDOWS\SysWOW64\RunDll32.EXE" "C:\Program Files\NVIDIA Corporation\Installer2\InstallerCore\NVI2.DLL",UninstallPackage Display.NvApp -silent' (Get-Uninstall (New-Entry '"C:\WINDOWS\SysWOW64\RunDll32.EXE" "C:\Program Files\NVIDIA Corporation\Installer2\InstallerCore\NVI2.DLL",UninstallPackage Display.NvApp'))
}
Test-Case 'Burn in Package Cache gets /quiet /norestart' {
    Assert-Equal '"C:\ProgramData\Package Cache\{be2c}\VC_redist.x64.exe" /uninstall /quiet /norestart' (Get-Uninstall (New-Entry '"C:\ProgramData\Package Cache\{be2c}\VC_redist.x64.exe"  /uninstall'))
}
Test-Case 'Chromium gets --force-uninstall and a version-independent command' {
    $r = Convert-UninstallString (New-Entry '"C:\Program Files\Google\Chrome\Application\158.0.8127.38\Installer\setup.exe" --uninstall --system-level') $null
    Assert-True ($r.Command -match '--uninstall --system-level --force-uninstall; exit \$LASTEXITCODE"$') "missing --force-uninstall: $($r.Command)"
    Assert-True ($r.Command -match [regex]::Escape("'C:\Program Files\Google\Chrome\Application\*\Installer\setup.exe'")) "version folder not replaced: $($r.Command)"
    Assert-True (($r.Notes -join ' ') -notmatch 'version number') 'version-number warning should be gone'
    $inner = ($r.Command -replace '^powershell\.exe .*?-Command "', '') -replace '"$', ''
    $e = $null; [void][Management.Automation.Language.Parser]::ParseInput($inner, [ref]$null, [ref]$e)
    Assert-Equal 0 $e.Count
}
Test-Case 'Chromium setup.exe outside a version folder is used as it is' {
    Assert-Equal '"C:\Apps\Chromium\setup.exe" --uninstall --force-uninstall' (Get-Uninstall (New-Entry '"C:\Apps\Chromium\setup.exe" --uninstall'))
}
Test-Case 'Google online installer: app name and arch read from the Omaha tag' {
    $dir = Join-Path $env:TEMP ('ip_omaha_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory $dir | Out-Null
    $stub = Join-Path $dir 'ChromeSetup.exe'
    $tag = [Text.Encoding]::ASCII.GetBytes("Gact2.0Omaha`0`0appguid={8A69D345-D564-463C-AFF1-A69D9E530F96}&appname=Google%20Chrome&needsadmin=prefers&ap=-arch_x64-statsdef_1`0")
    $bytes = [IO.File]::ReadAllBytes("$env:WINDIR\System32\expand.exe") + $tag
    [IO.File]::WriteAllBytes($stub, $bytes)
    $t = Get-OmahaTag $stub ''
    Assert-Equal 'Google Chrome' $t.AppName
    Assert-Equal 'prefers' $t.NeedsAdmin
    $i = Get-ExeInfo $stub
    Assert-Equal 'Omaha' $i.FrameworkId
    Assert-Equal 'Google Chrome' $i.Name
    Assert-Equal 'x64' $i.Arch
    Assert-True (-not $i.Version) "version should be empty, got $($i.Version)"
    $c = Get-Commands $i $false @{ Id = 'Google.Chrome'; InstallerType = 'wix'; Silent = '/quiet' }
    Remove-Item -LiteralPath $dir -Recurse -Force
    Assert-Equal '"ChromeSetup.exe" /silent /install' $c.Install
}
Test-Case 'Omaha tag without appname is named from the app ID' {
    $dir = Join-Path $env:TEMP ('ip_omaha_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory $dir | Out-Null
    $stub = Join-Path $dir 'MicrosoftEdgeSetup.exe'
    $tag = [Text.Encoding]::ASCII.GetBytes("Gact2.0Omaha`0`0appguid={56EB18F8-B008-4CBD-B6D2-8C97FE7E9062}&needsadmin=true`0")
    [IO.File]::WriteAllBytes($stub, [IO.File]::ReadAllBytes("$env:WINDIR\System32\expand.exe") + $tag)
    $i = Get-ExeInfo $stub
    Remove-Item -LiteralPath $dir -Recurse -Force
    Assert-Equal 'Microsoft Edge' $i.Name
}
Test-Case 'electron-builder uninstaller gets /S, and a note when installed per-user' {
    $r = Convert-UninstallString (New-Entry '"C:\Users\u\AppData\Local\Programs\Foo\Uninstall Foo.exe" /currentuser') $null
    Assert-Equal '"C:\Users\u\AppData\Local\Programs\Foo\Uninstall Foo.exe" /currentuser /S' $r.Command
    Assert-True (($r.Notes -join ' ') -match '/allusers') 'missing per-user note'
    Assert-Equal '"C:\Program Files\Foo\Uninstall Foo.exe" /allusers /S' (Get-Uninstall (New-Entry '"C:\Program Files\Foo\Uninstall Foo.exe" /allusers'))
}

Write-Host "`nVersions and names"
Test-Case 'ConvertTo-CleanVersion' {
    Assert-Equal '1.2.3.4' (ConvertTo-CleanVersion '1, 2, 3, 4')
    Assert-Equal '8.6.9'   (ConvertTo-CleanVersion 'v8.6.9 (Build 123)')
    Assert-Equal '2024.1'  (ConvertTo-CleanVersion '2024.1-beta')
    Assert-Equal ''        "$(ConvertTo-CleanVersion 'Release')"
}
Test-Case 'Compare-Version treats missing parts as 0 and handles 5 parts' {
    Assert-Equal 0  (Compare-Version '24.8' '24.8.0.0')
    Assert-Equal 0  (Compare-Version '24.08' '24.8')
    Assert-Equal 1  (Compare-Version '1.2.3.4.10' '1.2.3.4.9')
    Assert-Equal -1 (Compare-Version '9.0' '10.0')
}
Test-Case 'Get-DetectionVersion follows the registry format' {
    $reg = { param($v) [pscustomobject]@{ DisplayVersion = $v } }
    Assert-Equal '24.08' (Get-DetectionVersion '24.8.0.0' (& $reg '24.08'))      # same release: registry text
    Assert-Equal '24.8'  (Get-DetectionVersion '24.8.0.1234' (& $reg '24.8'))    # extra build part dropped
    Assert-Equal '24.9'  (Get-DetectionVersion '24.9.0.0' (& $reg '24.08'))      # installed copy is older
    Assert-Equal ''      (Get-DetectionVersion '1.0' (& $reg ''))                # no DisplayVersion: key exists
    Assert-Equal '1.0'   (Get-DetectionVersion '1.0' $null)
}
Test-Case 'Registry rule uses Key exists when the app has no DisplayVersion' {
    $t = Get-DetectionText @{ Type = 'EXE' } ([pscustomobject]@{ KeyPath = 'HKEY_LOCAL_MACHINE\X'; DisplayVersion = ''; Is32 = $false }) '1.0'
    Assert-True ($t -match 'Key exists' -and $t -notmatch 'Greater than') $t
}
Test-Case 'Detection script: 24.8 in the registry passes a 24.8.0.0 minimum' {
    $s = New-DetectionScript 'App' '24.8.0.0' $null @{ Type = 'EXE' }
    $fn = [regex]::Match($s, '(?s)function Test-MinVersion.*?\n\}').Value
    . ([scriptblock]::Create($fn))
    Assert-True (Test-MinVersion '24.8' '24.8.0.0') '24.8 >= 24.8.0.0'
    Assert-True (Test-MinVersion '24.10' '24.9') '24.10 >= 24.9'
    Assert-True (-not (Test-MinVersion '24.7.9' '24.8')) '24.7.9 < 24.8'
    Assert-True (Test-MinVersion '1.2.3.4.5' '1.2.3.4.5') '5 parts'
}
Test-Case 'Get-SearchName strips version, architecture and setup words' {
    Assert-Equal '7-Zip'     (Get-SearchName '7-Zip 24.08 (x64)')
    Assert-Equal 'Notepad++' (Get-SearchName 'Notepad++ v8.6.9')
    Assert-Equal 'Zoom'      (Get-SearchName 'Zoom Installer')
    Assert-Equal 'Foo'       (Get-SearchName 'Foo 64-bit Setup')
    Assert-Equal 'Win32 Disk Imager' (Get-SearchName 'Win32 Disk Imager')
}
Write-Host "`nConfidence score"
$scoreOf = {
    param($info, $reg = $null, $wkey = $null, $winget = $null)
    $c = Get-Commands $info $false $winget
    $u = if ($reg) { (Convert-UninstallString $reg $info).Command } else { $c.Uninstall }
    Get-ConfidenceScore @{ Info = $info; Commands = $c; Registry = $reg; WingetKey = $wkey; InstallCmd = $c.Install; UninstallCmd = $u }
}
Test-Case 'Signed MSI scores 100 (High)' {
    $s = & $scoreOf ([ordered]@{ Type = 'MSI'; FileName = 'a.msi'; Name = 'A'; ProductCode = '{11111111-2222-3333-4444-555555555555}'; AllUsers = '1'; ExternalCabs = @(); Signature = 'Valid - Vendor' })
    Assert-Equal 100 $s.Score; Assert-Equal 'High' $s.Level
}
Test-Case 'Unknown unsigned EXE with nothing installed scores Low' {
    $s = & $scoreOf ([ordered]@{ Type = 'EXE'; FileName = 's.exe'; Name = 'App'; FrameworkId = 'Unknown'; Framework = 'Unknown'; Bytes = 20MB; Signature = 'NotSigned (unsigned)' })
    Assert-Equal 'Low' $s.Level
    Assert-Equal 0 $s.Uninstall 'placeholder uninstall should score 0'
    Assert-True ($s.Score -le 20) "score $($s.Score)"
}
Test-Case 'Inno installer matched in the registry scores High' {
    $info = [ordered]@{ Type = 'EXE'; FileName = 'app.exe'; Name = 'App'; FrameworkId = 'Inno'; Framework = 'Inno Setup'; Bytes = 20MB; Signature = 'Valid - Vendor' }
    $reg = [pscustomobject]@{ UninstallString = '"C:\Program Files\App\unins000.exe"'; QuietUninstallString = ''; KeyName = 'App_is1'; DisplayVersion = '1.2'; WindowsInstaller = $null }
    $s = & $scoreOf $info $reg
    Assert-Equal 'High' $s.Level "score $($s.Score)"
    Assert-Equal 27 $s.Uninstall
    Assert-Equal 28 $s.Detection
}
Test-Case 'Winget exact match beats a framework guess, and a placeholder pulls the score down' {
    $info = [ordered]@{ Type = 'EXE'; FileName = 'app.exe'; Name = 'App'; FrameworkId = 'Unknown'; Framework = 'Unknown'; Bytes = 20MB; Signature = 'Valid - V' }
    $w = @{ Id = 'V.App'; InstallerType = 'exe'; Silent = '--quiet'; ExactMatch = $true }
    $s = & $scoreOf $info $null $null $w
    Assert-Equal 38 $s.Install
    $c = Get-Commands $info $false $w
    $s2 = Get-ConfidenceScore @{ Info = $info; Commands = $c; InstallCmd = '"app.exe" --add <WorkloadId>'; UninstallCmd = $c.Uninstall }
    Assert-Equal 5 $s2.Install
}
Test-Case 'Online installer is capped, versioned uninstall path is penalised' {
    $info = [ordered]@{ Type = 'EXE'; FileName = 'ChromeSetup.exe'; Name = 'Google Chrome'; Publisher = 'Google LLC'; FrameworkId = 'Omaha'; Framework = 'Online'; VendorName = 'Google Chrome'; Bytes = 12MB; Signature = 'Valid - Google LLC' }
    $s = & $scoreOf $info
    Assert-True ($s.Install -le 24) "install $($s.Install)"
    $reg = [pscustomobject]@{ DisplayVersion = '1.0'; KeyName = 'X' }
    $c = Get-Commands $info $false
    $s2 = Get-ConfidenceScore @{ Info = $info; Commands = $c; Registry = $reg; InstallCmd = $c.Install; UninstallCmd = '"C:\Program Files\X\1.2.3.4\setup.exe" --uninstall' }
    Assert-Equal 15 $s2.Uninstall
    $s3 = Get-ConfidenceScore @{ Info = $info; Commands = $c; Registry = $reg; InstallCmd = $c.Install; UninstallCmd = "powershell.exe -Command `"Get-ChildItem 'C:\Program Files\X\*\setup.exe'`"" }
    Assert-Equal 27 $s3.Uninstall
}
Test-Case 'Small unknown EXEs get an online-installer note' {
    $c = Get-Commands ([ordered]@{ Type = 'EXE'; FileName = 's.exe'; Name = 'App'; FrameworkId = 'Unknown'; Bytes = 400KB }) $false
    Assert-True (($c.Notes -join ' ') -match 'online installer') 'missing note'
}
Test-Case 'Existing /S is kept as it is' {
    $us = '"C:\WINDOWS\Installer\Razer\Razer Synapse\Uninstall.exe" "/U:C:\WINDOWS\Installer\Razer\Razer Synapse\uninstall.xml" /S'
    Assert-Equal $us (Get-Uninstall (New-Entry $us))
}
Test-Case 'pymanager --yes is already non-interactive' {
    $us = '"C:\x\pymanager.exe" uninstall --yes --by-id "pythoncore-3.14-64"'
    Assert-Equal $us (Get-Uninstall (New-Entry $us))
}
Test-Case 'rustup gets -y, Squirrel gets -s, VS installer gets --quiet' {
    Assert-Equal '"C:\Users\u\.cargo\bin\rustup.exe" self uninstall -y' (Get-Uninstall (New-Entry '"C:\Users\u\.cargo\bin\rustup.exe" self uninstall'))
    Assert-Equal '"C:\Users\u\AppData\Local\App\Update.exe" --uninstall -s' (Get-Uninstall (New-Entry '"C:\Users\u\AppData\Local\App\Update.exe" --uninstall'))
    Assert-Equal '"C:\Program Files (x86)\Microsoft Visual Studio\Installer\setup.exe" uninstall --installPath "C:\VS" --quiet --norestart' (Get-Uninstall (New-Entry '"C:\Program Files (x86)\Microsoft Visual Studio\Installer\setup.exe" uninstall --installPath "C:\VS"'))
}
Test-Case 'winget and Steam entries are handled' {
    Assert-True ((Get-Uninstall (New-Entry 'winget uninstall --product-code X')) -match '--silent') 'winget not silenced'
    $r = Convert-UninstallString (New-Entry '"D:\Steam\steam.exe" steam://uninstall/123') $null
    Assert-True (($r.Notes -join ' ') -match 'Steam') 'no Steam note'
}
Test-Case 'Unknown missing uninstaller falls back to QuietUninstallString' {
    Assert-Equal '"C:\nope\x.exe" --quiet-mode' (Get-Uninstall (New-Entry '"C:\nope\x.exe"' '"C:\nope\x.exe" --quiet-mode'))
}
Test-Case 'Unknown framework from the installer is used when the uninstaller is not on this PC' {
    Assert-Equal '"C:\nope\uninst.exe" /S' (Get-Uninstall (New-Entry '"C:\nope\uninst.exe"') @{ Type = 'EXE'; FrameworkId = 'NSIS' })
}

Write-Host "`nInstall commands"
$msi = [ordered]@{ Type = 'MSI'; FileName = 'app.msi'; Name = 'App'; ProductCode = '{11111111-2222-3333-4444-555555555555}'; AllUsers = '(not set)'; ExternalCabs = @() }
Test-Case 'MSI adds ALLUSERS=1 when the MSI does not set it' {
    $c = Get-Commands $msi $false
    Assert-Equal 'msiexec /i "app.msi" /qn /norestart ALLUSERS=1' $c.Install
    Assert-Equal 'msiexec /x "{11111111-2222-3333-4444-555555555555}" /qn /norestart' $c.Uninstall
}
Test-Case 'MSI logging goes to the IME log folder' {
    Assert-True ((Get-Commands $msi $true).Install -match '/l\*v "C:\\ProgramData\\Microsoft\\IntuneManagementExtension\\Logs\\App_Install.log"') 'log path missing'
}
$exe = { param($fw, $vendor = $null) [ordered]@{ Type = 'EXE'; FileName = 'setup.exe'; Name = 'App'; FrameworkId = $fw; VendorName = $vendor } }
Test-Case 'Framework switches' {
    Assert-Equal '"setup.exe" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /NOCANCEL /CLOSEAPPLICATIONS' (Get-Commands (& $exe 'Inno') $false).Install
    Assert-Equal '"setup.exe" /S' (Get-Commands (& $exe 'NSIS') $false).Install
    Assert-Equal '"setup.exe" /quiet /norestart' (Get-Commands (& $exe 'Burn') $false).Install
    Assert-Equal '"setup.exe" /s /v"/qn /norestart"' (Get-Commands (& $exe 'InstallShield') $false).Install
}
Test-Case 'Vendor rule overrides the framework and drops its generic notes' {
    $c = Get-Commands (& $exe '7zSfx' 'NVIDIA installer') $false
    Assert-Equal '"setup.exe" -s -noreboot -noeula -nofinish -nosplash' $c.Install
    Assert-True (-not (($c.Notes -join ' ') -match '-y extracts')) 'generic SFX note still present'
}
Test-Case 'winget switches win; Custom only added for an exact file match' {
    $w = @{ Id = 'Git.Git'; Version = '2.55.0.3'; Silent = '/SP- /VERYSILENT'; Custom = '/COMPONENTS=x'; ExactMatch = $false }
    Assert-Equal '"setup.exe" /SP- /VERYSILENT' (Get-Commands (& $exe 'Inno') $false $w).Install
    $w.ExactMatch = $true
    Assert-Equal '"setup.exe" /SP- /VERYSILENT /COMPONENTS=x' (Get-Commands (& $exe 'Inno') $false $w).Install
}

Write-Host "`nwinget manifests"
$yaml = @'
# comment
PackageIdentifier: Git.Git
PackageVersion: 2.55.0.3
InstallerType: inno
InstallerSwitches:
  Silent: /SP- /VERYSILENT /SUPPRESSMSGBOXES /NORESTART
  SilentWithProgress: "/SP- /SILENT"
Commands:
- git
Installers:
- Architecture: x64
  Scope: user
  InstallerSha256: AAAA
- Architecture: x64
  Scope: machine
  InstallerSha256: BBBB
  InstallerSwitches:
    Custom: /ALLUSERS
  AppsAndFeaturesEntries:
  - DisplayName: Git
    ProductCode: Git_is1
- Architecture: arm64
  InstallerSha256: CCCC
ManifestType: installer
'@
Test-Case 'ConvertFrom-SimpleYaml reads maps, lists and quoted scalars' {
    $m = ConvertFrom-SimpleYaml $yaml
    Assert-Equal 'Git.Git' $m.PackageIdentifier
    Assert-Equal '/SP- /SILENT' $m.InstallerSwitches.SilentWithProgress
    Assert-Equal 'git' (@($m.Commands)[0])
    Assert-Equal 3 @($m.Installers).Count 'installer count'
    Assert-Equal 'Git_is1' $m.Installers[1].AppsAndFeaturesEntries[0].ProductCode
    Assert-Equal 'installer' $m.ManifestType
}
Test-Case 'Select-WingetInstaller: SHA256 match is exact and merges switches' {
    $s = Select-WingetInstaller (ConvertFrom-SimpleYaml $yaml) 'bbbb' 'x64'
    Assert-True $s.ExactMatch 'not exact'
    Assert-Equal '/SP- /VERYSILENT /SUPPRESSMSGBOXES /NORESTART' $s.Silent
    Assert-Equal '/ALLUSERS' $s.Custom
    Assert-Equal 'Git_is1' $s.ProductCode
    Assert-Equal 'inno' $s.InstallerType
}
Test-Case 'Select-WingetInstaller: without a hash prefers machine scope for the architecture' {
    $s = Select-WingetInstaller (ConvertFrom-SimpleYaml $yaml) 'ZZZZ' 'x64'
    Assert-True (-not $s.ExactMatch) 'should not be exact'
    Assert-Equal 'machine' $s.Scope
}
Test-Case 'Get-WingetRegistryKey builds the Uninstall key path' {
    $k = Get-WingetRegistryKey @{ ProductCode = 'Git_is1'; Architecture = 'x64'; Scope = 'machine'; DisplayName = 'Git' } @{ Type = 'EXE'; Version = '1.0' }
    Assert-Equal 'HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Git_is1' $k.KeyPath
    $k = Get-WingetRegistryKey @{ ProductCode = 'X'; Architecture = 'x86'; Scope = 'machine' } @{ Type = 'EXE'; Version = '1.0' }
    Assert-True ($k.KeyPath -match 'WOW6432Node' -and $k.Is32) 'x86 should use WOW6432Node'
}
Test-Case 'Manifest URL layout matches winget-pkgs' {
    Assert-Equal "$WingetRawBase/m/Microsoft/VisualStudio/2022/Community/17.0/Microsoft.VisualStudio.2022.Community.installer.yaml" (Get-WingetManifestUrl 'Microsoft.VisualStudio.2022.Community' '17.0')
}
Test-Case 'winget search table parsing (CR line endings, truncated IDs skipped)' {
    $t = "Name   Id             Version`r`n-----------------------------`r`nGit    Git.Git        2.56.1`r`nLong   Some.Trunc$([char]0x2026)  1.0`r`n"
    $rows = @(ConvertFrom-WingetTable $t)
    Assert-Equal 1 $rows.Count 'rows'
    Assert-Equal 'Git.Git' $rows[0].Id
    Assert-Equal '2.56.1' $rows[0].Version
}
Test-Case 'Name scoring prefers the vendor package over a same-named fork' {
    $info = @{ Name = 'Git'; Publisher = 'The Git Development Community' }
    $a = Get-NameScore ([pscustomobject]@{ Name = 'Git'; Id = 'Git.Git' }) $info
    $b = Get-NameScore ([pscustomobject]@{ Name = 'Git'; Id = 'Microsoft.Git' }) $info
    Assert-True ($a -gt $b) "Git.Git ($a) should beat Microsoft.Git ($b)"
}

Write-Host "`nProfiles"
Test-Case 'Profile round trip swaps file name, version and product code' {
    $root = Join-Path $env:TEMP ('ip_test_' + [guid]::NewGuid().ToString('N'))
    try {
        $old = @{ Type = 'MSI'; FileName = 'app-1.2.0.msi'; ProductCode = '{AAAAAAAA-0000-0000-0000-000000000001}'; UpgradeCode = '{UUUU}'; Name = 'App' }
        $f = @{ Name = 'App'; Publisher = 'Co'; Version = '1.2.0'; Description = 'App 1.2.0'
                InstallCmd = 'msiexec /i "app-1.2.0.msi" /qn TRANSFORMS="corp.mst"'; UninstallCmd = 'msiexec /x "{AAAAAAAA-0000-0000-0000-000000000001}" /qn'
                Behavior = 'System'; Restart = 'x'; ReturnCodes = '0 Success'; Requirements = 'r' }
        [void](Save-AppProfile $root $old $f $true $false)
        $new = @{ Type = 'MSI'; FileName = 'app-1.3.0.msi'; ProductCode = '{BBBBBBBB-0000-0000-0000-000000000002}'; UpgradeCode = '{UUUU}'; Name = 'App renamed'; Version = '1.3.0' }
        $p = Find-AppProfile $root $new
        Assert-True $p 'profile not found by UpgradeCode'
        Assert-True $p.WholeFolder 'WholeFolder not kept'
        $v = Expand-AppProfile $p $new
        Assert-Equal 'msiexec /i "app-1.3.0.msi" /qn TRANSFORMS="corp.mst"' $v.InstallCmd
        Assert-Equal 'msiexec /x "{BBBBBBBB-0000-0000-0000-000000000002}" /qn' $v.UninstallCmd
        Assert-Equal 'App 1.3.0' $v.Description
    } finally { Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "`nGenerated scripts"
Test-Case 'Detection script detects a real Uninstall key and rejects a higher version' {
    $key = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\IntunePackagerTest_' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $file = Join-Path $env:TEMP 'ip_detect_test.ps1'
    try {
        New-Item $key -Force | Out-Null
        New-ItemProperty $key -Name DisplayName -Value 'IntunePackager Test App' | Out-Null
        New-ItemProperty $key -Name DisplayVersion -Value '2.5.1' | Out-Null
        $reg = [pscustomobject]@{ KeyName = (Split-Path $key -Leaf); DisplayName = 'IntunePackager Test App' }
        foreach ($case in @(@('2.5.0', 0), @('2.5.1', 0), @('3.0', 1))) {
            [IO.File]::WriteAllText($file, (New-DetectionScript 'IntunePackager Test App' $case[0] $reg @{ Type = 'EXE' }))
            $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $file
            Assert-Equal $case[1] $LASTEXITCODE "exit code for min version $($case[0])"
        }
        # Name-based (no key name) detection
        [IO.File]::WriteAllText($file, (New-DetectionScript 'IntunePackager Test' '2.0' $null @{ Type = 'EXE' }))
        $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $file
        Assert-Equal 0 $LASTEXITCODE 'name-based detection'
    } finally {
        Remove-Item $key -Force -ErrorAction SilentlyContinue; Remove-Item $file -Force -ErrorAction SilentlyContinue
    }
}
Test-Case 'Upload script parses for MSI, registry and script detection' {
    foreach ($kind in 'MSI', 'Registry', 'Script') {
        $s = @{ Name = "O'Brien App"; Publisher = 'Co'; Version = '1.0'; Description = 'd'; InstallCmd = '"setup.exe" /S'; UninstallCmd = 'x'
                Behavior = 'System'; Arch = 'x64'; IntuneWinFile = 'setup.intunewin'; IconFile = 'icon.png'; DetectKind = $kind
                ProductCode = '{X}'; RegKeyPath = 'HKEY_LOCAL_MACHINE\SOFTWARE\X'; RegIs32 = $true; DetectScriptFile = 'Detect_App.ps1' }
        $text = New-UploadScript $s
        $errs = $null; [void][Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$errs)
        Assert-Equal 0 $errs.Count "$kind parse errors"
        Assert-True ($text -match "DisplayName\s+= 'O''Brien App'") "$kind quoting"
    }
}

Write-Host "`nInstaller analysis (files on this PC)"
Test-Case 'Icon extraction from an EXE' {
    $png = Join-Path $env:TEMP 'ip_icon_test.png'
    try {
        Assert-True (Export-InstallerIcon "$env:WINDIR\explorer.exe" $png $null) 'no icon extracted'
        Assert-True ((Get-Item $png).Length -gt 500) 'icon PNG is empty'
    } finally { Remove-Item $png -Force -ErrorAction SilentlyContinue }
}
$sampleMsi = Get-ChildItem "$env:WINDIR\Installer" -Filter *.msi -ErrorAction SilentlyContinue | Select-Object -First 1
if ($sampleMsi) {
    Test-Case "MSI analysis ($($sampleMsi.Name)) and file not left locked" {
        $i = Get-InstallerInfo $sampleMsi.FullName
        Assert-True ($i.ProductCode -match '^\{[0-9A-F-]{36}\}$') "bad product code: $($i.ProductCode)"
        $fs = [IO.File]::Open($sampleMsi.FullName, 'Open', 'Read', 'None'); $fs.Close()
    }
}

Write-Host "`nExtraction"
# Builds a small real MSI: two files in a cabinet (one in a subfolder), cab embedded as a stream
function New-Cab([string]$Dir, [string]$CabName, [hashtable]$Files) {
    # Files: name inside the cab -> source path
    $ddf = Join-Path $Dir "$CabName.ddf"
    $lines = @(".Set CabinetNameTemplate=$CabName", ".Set DiskDirectoryTemplate=$Dir", '.Set Cabinet=on', '.Set Compress=on',
               '.Set RptFileName=nul', '.Set InfFileName=nul', '.Set MaxDiskSize=0')
    foreach ($k in $Files.Keys) { $lines += "`"$($Files[$k])`" $k" }
    Set-Content -LiteralPath $ddf -Value $lines -Encoding ASCII
    $null = & makecab.exe /F $ddf
    Join-Path $Dir $CabName
}
function New-TestMsi([string]$Dir) {
    $a = Join-Path $Dir 'a.txt'; $b = Join-Path $Dir 'b.txt'
    Set-Content $a 'alpha' -Encoding ASCII; Set-Content $b 'bravo' -Encoding ASCII
    $cab = New-Cab $Dir 'test.cab' @{ FileA = $a; FileB = $b }
    $path = Join-Path $Dir 'test.msi'
    $inst = New-Object -ComObject WindowsInstaller.Installer
    $db = Invoke-Com $inst 'OpenDatabase' 'InvokeMethod' @([string]$path, 3)
    $sql = @(
        'CREATE TABLE `Property` (`Property` CHAR(72) NOT NULL, `Value` LONGCHAR NOT NULL PRIMARY KEY `Property`)'
        'CREATE TABLE `Directory` (`Directory` CHAR(72) NOT NULL, `Directory_Parent` CHAR(72), `DefaultDir` CHAR(255) NOT NULL PRIMARY KEY `Directory`)'
        'CREATE TABLE `Component` (`Component` CHAR(72) NOT NULL, `ComponentId` CHAR(38), `Directory_` CHAR(72) NOT NULL, `Attributes` SHORT NOT NULL, `Condition` CHAR(255), `KeyPath` CHAR(72) PRIMARY KEY `Component`)'
        'CREATE TABLE `File` (`File` CHAR(72) NOT NULL, `Component_` CHAR(72) NOT NULL, `FileName` CHAR(255) NOT NULL, `FileSize` LONG NOT NULL, `Version` CHAR(72), `Language` CHAR(20), `Attributes` SHORT, `Sequence` SHORT NOT NULL PRIMARY KEY `File`)'
        'CREATE TABLE `Media` (`DiskId` SHORT NOT NULL, `LastSequence` SHORT NOT NULL, `DiskPrompt` CHAR(64), `Cabinet` CHAR(255), `VolumeLabel` CHAR(32), `Source` CHAR(72) PRIMARY KEY `DiskId`)'
        "INSERT INTO ``Property`` (``Property``, ``Value``) VALUES ('ProductName', 'Extract Test')"
        "INSERT INTO ``Property`` (``Property``, ``Value``) VALUES ('ProductVersion', '1.2.3')"
        "INSERT INTO ``Property`` (``Property``, ``Value``) VALUES ('ProductCode', '{12345678-1234-1234-1234-123456789ABC}')"
        "INSERT INTO ``Directory`` (``Directory``, ``Directory_Parent``, ``DefaultDir``) VALUES ('TARGETDIR', '', 'SourceDir')"
        "INSERT INTO ``Directory`` (``Directory``, ``Directory_Parent``, ``DefaultDir``) VALUES ('ProgramFilesFolder', 'TARGETDIR', '.')"
        "INSERT INTO ``Directory`` (``Directory``, ``Directory_Parent``, ``DefaultDir``) VALUES ('APPDIR', 'ProgramFilesFolder', 'EXTRAC~1|Extract Test')"
        "INSERT INTO ``Directory`` (``Directory``, ``Directory_Parent``, ``DefaultDir``) VALUES ('SUBDIR', 'APPDIR', 'bin')"
        "INSERT INTO ``Component`` (``Component``, ``Directory_``, ``Attributes``) VALUES ('CompA', 'APPDIR', 0)"
        "INSERT INTO ``Component`` (``Component``, ``Directory_``, ``Attributes``) VALUES ('CompB', 'SUBDIR', 0)"
        "INSERT INTO ``File`` (``File``, ``Component_``, ``FileName``, ``FileSize``, ``Sequence``) VALUES ('FileA', 'CompA', 'readme.txt', 7, 1)"
        "INSERT INTO ``File`` (``File``, ``Component_``, ``FileName``, ``FileSize``, ``Sequence``) VALUES ('FileB', 'CompB', 'TOOL~1.TXT|tool long.txt', 7, 2)"
        "INSERT INTO ``Media`` (``DiskId``, ``LastSequence``, ``Cabinet``) VALUES (1, 2, '#test.cab')"
    )
    foreach ($q in $sql) { $v = Invoke-Com $db 'OpenView' 'InvokeMethod' @($q); Invoke-Com $v 'Execute' 'InvokeMethod' $null | Out-Null; Invoke-Com $v 'Close' 'InvokeMethod' $null | Out-Null }
    $v = Invoke-Com $db 'OpenView' 'InvokeMethod' @('SELECT `Name`, `Data` FROM `_Streams`')
    $rec = Invoke-Com $inst 'CreateRecord' 'InvokeMethod' @(2)
    Invoke-Com $rec 'StringData' 'SetProperty' @(1, 'test.cab') | Out-Null
    Invoke-Com $rec 'SetStream' 'InvokeMethod' @(2, [string]$cab) | Out-Null
    Invoke-Com $v 'Modify' 'InvokeMethod' @(1, $rec) | Out-Null
    Invoke-Com $v 'Close' 'InvokeMethod' $null | Out-Null
    $si = Invoke-Com $db 'SummaryInformation' 'GetProperty' @(4)
    Invoke-Com $si 'Property' 'SetProperty' @(7, 'x64;1033') | Out-Null
    Invoke-Com $si 'Persist' 'InvokeMethod' $null | Out-Null
    Invoke-Com $db 'Commit' 'InvokeMethod' $null | Out-Null
    foreach ($o in $rec, $v, $si, $db, $inst) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($o) }
    [GC]::Collect(); [GC]::WaitForPendingFinalizers()
    Remove-Item $a, $b, $cab
    $path
}
# A fake EXE: a real PE stub followed by payload files
function New-FakeExe([string]$Path, [string[]]$Payloads) {
    $fs = [IO.File]::Create($Path)
    try {
        foreach ($f in @("$env:WINDIR\System32\expand.exe") + $Payloads) { $b = [IO.File]::ReadAllBytes($f); $fs.Write($b, 0, $b.Length); $fs.Write((New-Object byte[] 37), 0, 37) }
    } finally { $fs.Close() }
}

$work = Join-Path $env:TEMP ('ip_extract_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $work | Out-Null
try {
    $testMsi = New-TestMsi $work
    Test-Case 'Expand-MsiFiles lays files out by the Directory table' {
        $r = Expand-MsiFiles $testMsi (Join-Path $work 'files')
        Assert-Equal 2 $r.Extracted 'extracted count'
        Assert-Equal 0 $r.Missing 'missing count'
        Assert-Equal 'alpha' (Get-Content (Join-Path $work 'files\Extract Test\readme.txt')).Trim()
        Assert-Equal 'bravo' (Get-Content (Join-Path $work 'files\Extract Test\bin\tool long.txt')).Trim()
        $fs = [IO.File]::Open($testMsi, 'Open', 'Read', 'None'); $fs.Close()   # not left locked
    }
    Test-Case 'Expand-EmbeddedMsi carves an MSI stored in an EXE' {
        $exe = Join-Path $work 'wrapper.exe'
        New-FakeExe $exe @($testMsi)
        $r = Expand-EmbeddedMsi $exe (Join-Path $work 'carved')
        Assert-Equal 1 $r.Packages.Count 'package count'
        Assert-Equal 'Extract Test' $r.Packages[0].Name
        Assert-Equal 'Extract_Test_1.2.3.msi' (Split-Path $r.Packages[0].Path -Leaf)
        Assert-Equal (Get-FileHash $testMsi).Hash (Get-FileHash $r.Packages[0].Path).Hash 'carved MSI differs'
    }
    Test-Case 'Expand-EmbeddedMsi finds an MSI in a Burn-style cabinet and names it from the manifest' {
        $manifest = Join-Path $work 'manifest.xml'
        Set-Content $manifest '<?xml version="1.0"?><BurnManifest xmlns="http://wixtoolset.org/schemas/v4/2008/Burn"><Payload Id="p" FilePath="pkg\Real Name.msi" SourcePath="a0" /></BurnManifest>' -Encoding UTF8
        $cabDir = Join-Path $work 'burncab'; New-Item -ItemType Directory $cabDir | Out-Null
        $cab = New-Cab $cabDir 'c.cab' @{ '0' = $manifest; 'a0' = $testMsi }
        $exe = Join-Path $work 'bundle.exe'
        New-FakeExe $exe @($cab)
        $r = Expand-EmbeddedMsi $exe (Join-Path $work 'burn')
        Assert-Equal 1 $r.Packages.Count 'package count'
        Assert-Equal 'Real Name.msi' (Split-Path $r.Packages[0].Path -Leaf)
    }
    Test-Case 'Expand-EmbeddedMsi finds nothing in a plain EXE' {
        $r = Expand-EmbeddedMsi "$env:WINDIR\System32\expand.exe" (Join-Path $work 'none')
        if ($r.Method -notmatch '7-Zip') { Assert-Equal 0 $r.Packages.Count 'package count' }
    }
    Test-Case 'Vendor extract arguments' {
        Assert-Equal '/extract "C:\x"' (Get-VendorExtractArgs @{ FrameworkId = 'AdvInst' } 'C:\x')
        Assert-Equal '/layout "C:\x" /quiet' (Get-VendorExtractArgs @{ FrameworkId = 'Burn' } 'C:\x')
        Assert-True (-not (Get-VendorExtractArgs @{ FrameworkId = 'NSIS' } 'C:\x')) 'NSIS should have none'
    }
} finally { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }

if (-not $Offline) {
    Write-Host "`nOnline [winget + GitHub]"
    Test-Case '[online] winget finds Git.Git and reads its switches' {
        $w = Find-WingetPackage @{ Name = 'Git'; Publisher = 'The Git Development Community'; Version = ''; Arch = 'x64' } ''
        Assert-Equal 'Git.Git' $w.Id
        Assert-True ($w.Silent -match '/VERYSILENT') "unexpected switches: $($w.Silent)"
    }
}

Write-Host ("`n{0} passed, {1} failed" -f $Pass, $Fail) -ForegroundColor $(if ($Fail) { 'Red' } else { 'Green' })
exit $Fail
