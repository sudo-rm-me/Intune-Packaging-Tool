<#
    Intune Packager - core logic (no UI).
    Loaded by IntunePackager.ps1, by the background analysis runspace, by tests\Run-Tests.ps1
    and embedded into the .exe by build\Build-Exe.ps1.
#>

#region Installer analysis -------------------------------------------------------------------
function Invoke-Com($obj, [string]$member, [string]$kind, $argList) {
    $obj.GetType().InvokeMember($member, [Reflection.BindingFlags]::$kind, $null, $obj, $argList)
}

function Get-MsiInfo([string]$Path) {
    $installer = New-Object -ComObject WindowsInstaller.Installer
    $db = Invoke-Com $installer 'OpenDatabase' 'InvokeMethod' @($Path, 0)
    $props = @{}
    try {
        $view = Invoke-Com $db 'OpenView' 'InvokeMethod' @('SELECT `Property`, `Value` FROM `Property`')
        Invoke-Com $view 'Execute' 'InvokeMethod' $null | Out-Null
        while ($rec = Invoke-Com $view 'Fetch' 'InvokeMethod' $null) {
            $props[(Invoke-Com $rec 'StringData' 'GetProperty' 1)] = Invoke-Com $rec 'StringData' 'GetProperty' 2
            [void][Runtime.InteropServices.Marshal]::ReleaseComObject($rec)
        }
        Invoke-Com $view 'Close' 'InvokeMethod' $null | Out-Null
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($view)

        # External cabinets => the whole folder must be packaged
        $externalCabs = @()
        try {
            $view = Invoke-Com $db 'OpenView' 'InvokeMethod' @('SELECT `Cabinet` FROM `Media`')
            Invoke-Com $view 'Execute' 'InvokeMethod' $null | Out-Null
            while ($rec = Invoke-Com $view 'Fetch' 'InvokeMethod' $null) {
                $cab = Invoke-Com $rec 'StringData' 'GetProperty' 1
                if ($cab -and -not $cab.StartsWith('#')) { $externalCabs += $cab }
                [void][Runtime.InteropServices.Marshal]::ReleaseComObject($rec)
            }
            Invoke-Com $view 'Close' 'InvokeMethod' $null | Out-Null
            [void][Runtime.InteropServices.Marshal]::ReleaseComObject($view)
        } catch { }

        $si = Invoke-Com $db 'SummaryInformation' 'GetProperty' @(0)
        $template = [string](Invoke-Com $si 'Property' 'GetProperty' @(7))
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($si)
    } finally {
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($db)
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($installer)
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()
    }

    $platform = ($template -split ';')[0]
    $arch = switch -Regex ($platform) { 'x64|Intel64|AMD64' { 'x64' } 'Arm64' { 'arm64' } default { 'x86' } }
    $perUser = ($props['ALLUSERS'] -eq '2' -and $props['MSIINSTALLPERUSER'] -eq '1')

    [ordered]@{
        Type         = 'MSI'
        Framework    = 'Windows Installer (MSI)'
        Name         = $props['ProductName']
        Publisher    = $props['Manufacturer']
        Version      = $props['ProductVersion']
        ProductCode  = $props['ProductCode']
        UpgradeCode  = $props['UpgradeCode']
        AllUsers     = if ($props.ContainsKey('ALLUSERS')) { $props['ALLUSERS'] } else { '(not set)' }
        Arch         = $arch
        PerUser      = $perUser
        ExternalCabs = $externalCabs
        IconName     = $props['ARPPRODUCTICON']
    }
}

function Get-PeArch([string]$Path) {
    try {
        $fs = [IO.File]::OpenRead($Path)
        $br = New-Object IO.BinaryReader($fs)
        $fs.Position = 0x3C; $pe = $br.ReadInt32()
        $fs.Position = $pe + 4; $m = $br.ReadUInt16()
        $fs.Close()
        switch ($m) { 0x8664 { 'x64' } 0x14c { 'x86' } 0xAA64 { 'arm64' } default { 'unknown' } }
    } catch { 'unknown' }
}

$script:Frameworks = @(
    @{ Id = 'Burn';          Name = 'WiX Burn bundle';        Patterns = @('.wixburn', 'WixBundle', 'WixStdBA') }
    @{ Id = 'Inno';          Name = 'Inno Setup';             Patterns = @('Inno Setup Setup Data', 'JR.Inno.Setup', 'Inno Setup') }
    @{ Id = 'NSIS';          Name = 'NSIS (Nullsoft)';        Patterns = @('NullsoftInst', 'Nullsoft.NSIS', 'Nullsoft Install System') }
    @{ Id = 'InstallShield'; Name = 'InstallShield';          Patterns = @('InstallShield') }
    @{ Id = 'AdvInst';       Name = 'Advanced Installer';     Patterns = @('Advanced Installer', 'Caphyon') }
    @{ Id = 'InstallAware';  Name = 'InstallAware';           Patterns = @('InstallAware') }
    @{ Id = 'QtIFW';         Name = 'Qt Installer Framework'; Patterns = @('QInstaller', 'Qt Installer Framework') }
    @{ Id = 'Install4j';     Name = 'install4j';              Patterns = @('install4j') }
    @{ Id = 'Squirrel';      Name = 'Squirrel (per-user)';    Patterns = @('SquirrelSetup', 'Squirrel.Windows', 'squirrel') }
    @{ Id = 'SetupFactory';  Name = 'Setup Factory';          Patterns = @('Setup Factory') }
    @{ Id = 'WiseSetup';     Name = 'Wise Installer';         Patterns = @('Wise Installation', 'WiseMain') }
    @{ Id = '7zSfx';         Name = '7-Zip self-extractor';   Patterns = @(';!@Install@!UTF-8!', '7-Zip SFX', '7zSfx') }
)

# Product-specific knowledge. These override the generic framework switches when Test matches.
# Install   = arguments placed after the quoted installer file name.
# Uninstall = scriptblock returning a full command (used when the app is not installed on this PC).
$script:VendorRules = @(
    @{  Name = 'NVIDIA installer'
        Test = { param($i) $i.Publisher -match 'NVIDIA' -and $i.FrameworkId -in '7zSfx', 'Unknown' }
        Install = '-s -noreboot -noeula -nofinish -nosplash'
        Notes = @('NVIDIA (NVI2) switches: -s silent, -noreboot, -noeula, -nofinish, -nosplash. For drivers, add -clean for a clean install.',
                  'NVIDIA uninstalls run through rundll32 with NVI2.DLL ... -silent. This is filled in automatically when the app is installed on this PC.') }
    @{  Name = 'Mozilla stub installer'
        Test = { param($i) $i.Publisher -match 'Mozilla' -and $i.Bytes -gt 0 -and $i.Bytes -lt 5MB }
        Install = '/S'
        Uninstall = { param($i) $d = if ($i.Name -match 'Thunderbird') { 'Mozilla Thunderbird' } else { 'Mozilla Firefox' }; "`"%ProgramFiles%\$d\uninstall\helper.exe`" /S" }
        MsiSource = 'mozilla.org/firefox/all (choose "Windows 64-bit MSI")'
        Notes = @('This is Mozilla''s small stub (online) installer. It downloads the app while installing and is not meant for silent deployment, so /S may be ignored. Use the full installer or the MSI from mozilla.org/firefox/all instead.') }
    @{  Name = 'Mozilla'
        Test = { param($i) $i.Publisher -match 'Mozilla' }
        Install = '/S'
        Uninstall = { param($i) $d = if ($i.Name -match 'Thunderbird') { 'Mozilla Thunderbird' } else { 'Mozilla Firefox' }; "`"%ProgramFiles%\$d\uninstall\helper.exe`" /S" }
        Notes = @('Mozilla also publishes MSI installers, which are easier to manage in Intune.') }
    @{  Name = 'Adobe Acrobat / Reader'
        Test = { param($i) $i.Publisher -match 'Adobe' -and $i.Name -match 'Acrobat|Reader' }
        Install = '/sAll /rs /msi EULA_ACCEPT=YES'
        Notes = @('Adobe: /sAll = fully silent, /rs = suppress reboot, /msi passes the remaining properties to the inner MSI. Uninstall with the MSI product code (Find installed app).') }
    @{  Name = 'Google Chrome'
        Test = { param($i) $i.Publisher -match 'Google' -and $i.Name -match 'Chrome' }
        Install = '/silent /install'
        MsiSource = 'chromeenterprise.google/download (googlechromestandaloneenterprise64.msi)'
        Notes = @('For managed deployment, the Chrome Enterprise MSI is the better choice: a fixed version, no internet needed during install, and a product code for detection. Download it from chromeenterprise.google/download (googlechromestandaloneenterprise64.msi) and drop it here.') }
    @{  Name = 'Microsoft Edge'
        Test = { param($i) $i.Publisher -match 'Microsoft' -and $i.Name -match '^Microsoft Edge( (Beta|Dev|Canary))?$' }
        Install = '/silent /install'
        MsiSource = 'microsoft.com/edge/business/download (MicrosoftEdgeEnterpriseX64.msi)'
        Notes = @('Microsoft Edge: Intune has a built-in app type for it (Apps > Windows > Add > Microsoft Edge, version 77 and later), which is simpler than a Win32 app.',
                  'If you do want a Win32 app, use the Edge for Business MSI from microsoft.com/edge/business/download. Edge is part of Windows, so it may already be installed and the uninstall may be refused.') }
    @{  Name = 'Microsoft Teams (new) bootstrapper'
        Test = { param($i) $i.FileName -match 'teamsbootstrapper' }
        Install = '-p'
        Uninstall = { param($i) "`"$($i.FileName)`" -x" }
        Notes = @('teamsbootstrapper: -p provisions new Teams for all users and -x removes it. Add -o "MSTeams-x64.msix" (and tick "Package whole source folder") for an offline install.') }
    @{  Name = 'Visual Studio bootstrapper'
        Test = { param($i) $i.FileName -match '^vs_' -or $i.Name -match 'Visual Studio Installer' }
        Install = '--quiet --wait --norestart --nocache --add <WorkloadId> --includeRecommended'
        Uninstall = { param($i) '"%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\setup.exe" uninstall --installPath "<install path>" --quiet --norestart' }
        Notes = @('Visual Studio: replace <WorkloadId> (for example Microsoft.VisualStudio.Workload.ManagedDesktop). --wait makes the bootstrapper wait so Intune gets the real exit code.') }
    @{  Name = 'Office Deployment Tool'
        Test = { param($i) $i.Name -match 'Office' -and $i.Description -match 'Click-to-Run|Deployment|Bootstrapper' }
        Install = '/configure configuration.xml'
        Uninstall = { param($i) "`"$($i.FileName)`" /configure uninstall.xml" }
        Notes = @('Office: put configuration.xml (from config.office.com) and an uninstall.xml containing <Remove All="TRUE"/> next to setup.exe, and tick "Package whole source folder".') }
)

# "1, 2, 3, 4" -> 1.2.3.4   "v8.6.9 (Build 123)" -> 8.6.9   "2024.1-beta" -> 2024.1
function ConvertTo-CleanVersion([string]$Text) {
    if (-not $Text) { return $null }
    $t = $Text.Trim() -replace '\s*,\s*', '.'
    if ($t -match '^[vV]?(\d+(\.\d+)*)') { return $Matches[1] }
    $null
}

# Numeric parts of a version string, any number of parts ("24.08" -> 24, 8)
function Get-VersionParts([string]$v) {
    $c = ConvertTo-CleanVersion $v
    if (-not $c) { return $null }
    ,@($c -split '\.' | ForEach-Object { [long]$_ })
}

# -1 / 0 / 1. Missing parts count as 0, so 24.8 equals 24.8.0.0 (unlike [version])
function Compare-Version([string]$a, [string]$b) {
    $x = Get-VersionParts $a; $y = Get-VersionParts $b
    if (-not $x -or -not $y) { return [Math]::Sign([string]::Compare($a, $b, [StringComparison]::OrdinalIgnoreCase)) }
    $n =[Math]::Max($x.Count, $y.Count)
    for ($k = 0; $k -lt $n; $k++) {
        $p = if ($k -lt $x.Count) { $x[$k] } else { 0 }
        $q = if ($k -lt $y.Count) { $y[$k] } else { 0 }
        if ($p -ne $q) { return [Math]::Sign($p - $q) }
    }
    0
}

# The version a registry detection rule should require. The registry's DisplayVersion often has a
# different shape from the installer's file version (24.08 vs 24.8.0.0, or 24.8 vs 24.8.0.1234), so
# the installer version is cut to as many parts as the registry uses. When the installed copy is the
# same release, its DisplayVersion text is kept as it is.
function Get-DetectionVersion([string]$Ver, $Registry) {
    if (-not $Registry) { return $Ver }
    $known = if ($Registry -is [Collections.IDictionary]) { $Registry.Contains('DisplayVersion') } else { [bool]$Registry.PSObject.Properties['DisplayVersion'] }
    if (-not $known) { return $Ver }                  # entry without version info: keep the given version
    $reg = [string]$Registry.DisplayVersion
    if (-not $reg) { return '' }                       # nothing to compare: detect on the key alone
    $rp = Get-VersionParts $reg; $vp = Get-VersionParts $Ver
    if (-not $rp -or -not $vp) { return $reg }
    $cut = @($vp | Select-Object -First $rp.Count) -join '.'
    if ((Compare-Version $cut $reg) -eq 0) { return $reg }
    $cut
}

# Name to search installed apps and winget with: no version, architecture or "Setup" suffix
function Get-SearchName([string]$Name) {
    if (-not $Name) { return $Name }
    $n = $Name -replace '(?i)\s*[\(\[]?\b(x86|x64|amd64|arm64|32-bit|64-bit|32bit|64bit)\b[\)\]]?', ''
    $n = $n -replace '(?i)\s+v?\d+(\.\d+)+.*$', ''
    $n = $n -replace '(?i)\s+(web |online |offline |full )?(setup|installer|install|installation|bootstrapper)$', ''
    $n = $n.Trim(' ', '-', '_')
    if ($n.Length -ge 2) { $n } else { $Name.Trim() }
}

# Apps known by their Omaha app ID, for tags without an appname
$script:OmahaApps = @{
    '{8A69D345-D564-463C-AFF1-A69D9E530F96}' = 'Google Chrome'
    '{8237E44A-0054-442C-B6B6-EA0509993955}' = 'Google Chrome Beta'
    '{56EB18F8-B008-4CBD-B6D2-8C97FE7E9062}' = 'Microsoft Edge'
}

# Reads the Omaha tag ("Gact2.0Omaha" + query string) that Google appends to its online installers,
# e.g. appguid={8A69D345-...}&appname=Google%20Chrome&needsadmin=prefers&ap=-arch_x64-statsdef_1
function Get-OmahaTag([string]$Path, [string]$HeadAscii) {
    $text = $HeadAscii
    $len = (Get-Item -LiteralPath $Path).Length
    if ($len -gt $HeadAscii.Length) {
        # The tag sits in the certificate table at the end of the file, beyond the scanned head
        $n = [int][Math]::Min($len, 256KB)
        $buf = New-Object byte[] $n
        $fs = [IO.File]::OpenRead($Path)
        try { $fs.Position = $len - $n; [void]$fs.Read($buf, 0, $n) } finally { $fs.Close() }
        $text = [Text.Encoding]::GetEncoding(28591).GetString($buf)
    }
    $at = $text.LastIndexOf('Gact2.0Omaha', [StringComparison]::Ordinal)
    if ($at -lt 0) { return }
    $m = [regex]::Match($text.Substring($at), 'appguid=[^\x00-\x20"]+')
    if (-not $m.Success) { return }
    $q = @{}
    foreach ($pair in $m.Value -split '&') {
        $k, $v = $pair -split '=', 2
        if ($k) { $q[$k.ToLowerInvariant()] = [Uri]::UnescapeDataString(("$v" -replace '\+', ' ')) }
    }
    [pscustomobject]@{
        AppGuid    = $q['appguid']
        AppName    = $q['appname']
        NeedsAdmin = $q['needsadmin']
        Ap         = $q['ap']
        Raw        = $m.Value
    }
}

function Get-ExeInfo([string]$Path) {
    $vi = [Diagnostics.FileVersionInfo]::GetVersionInfo($Path)

    $len = [Math]::Min((Get-Item -LiteralPath $Path).Length, 8MB)
    $buf = New-Object byte[] $len
    $fs = [IO.File]::OpenRead($Path)
    try { [void]$fs.Read($buf, 0, $len) } finally { $fs.Close() }
    $ascii = [Text.Encoding]::GetEncoding(28591).GetString($buf)
    $utf16 = [Text.Encoding]::Unicode.GetString($buf)
    $meta  = ($vi.Comments, $vi.FileDescription, $vi.ProductName, $vi.CompanyName, $vi.LegalCopyright, $vi.InternalName) -join ' | '

    $found = $null
    foreach ($fw in $Frameworks) {
        foreach ($p in $fw.Patterns) {
            if ($ascii.IndexOf($p, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                $utf16.IndexOf($p, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                $meta.IndexOf($p,  [StringComparison]::OrdinalIgnoreCase) -ge 0) { $found = $fw; break }
        }
        if ($found) { break }
    }

    # 7-Zip SFX config block: tells us which program runs after extraction
    $sfxRun = $null
    $cfgStart = $ascii.IndexOf(';!@Install@!UTF-8!')
    if ($cfgStart -ge 0) {
        $cfgEnd = $ascii.IndexOf(';!@InstallEnd@!', $cfgStart)
        if ($cfgEnd -gt $cfgStart) {
            $cfg = [Text.Encoding]::UTF8.GetString($buf, $cfgStart, $cfgEnd - $cfgStart)
            if ($cfg -match '(?m)^(RunProgram|ExecuteFile)="([^"\r\n]*)"') { $sfxRun = ($Matches[2] -replace '\\+', '\' -replace '\^', '"').Trim() }
        }
    }
    # OLE compound-file header past the PE headers = an MSI (or MST/CAB) embedded in the EXE
    $ole = -join [char[]]@(0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1)
    $embeddedMsi = $ascii.IndexOf($ole, [Math]::Min(1024, $ascii.Length), [StringComparison]::Ordinal) -ge 0

    $name = if ($vi.ProductName) { $vi.ProductName.Trim() } elseif ($vi.FileDescription) { $vi.FileDescription.Trim() } else { [IO.Path]::GetFileNameWithoutExtension($Path) }
    $ver  = ConvertTo-CleanVersion $(if ($vi.ProductVersion) { $vi.ProductVersion } else { $vi.FileVersion })
    if (-not $ver) { $ver = ConvertTo-CleanVersion $vi.FileVersion }

    # Google online installer (Omaha / Chromium updater): a downloader whose version info describes the
    # updater, not the app. The real app is named in a tag stored at the end of the file.
    $omaha = Get-OmahaTag $Path $ascii
    $stubVersion = $null
    if ($omaha) {
        $found = @{ Id = 'Omaha'; Name = 'Online installer, Google Update style (downloads the app)' }
        if ($omaha.AppName) { $name = $omaha.AppName }
        elseif ($omaha.AppGuid -and $OmahaApps[$omaha.AppGuid.ToUpperInvariant()]) { $name = $OmahaApps[$omaha.AppGuid.ToUpperInvariant()] }
        $stubVersion = $ver
        $ver = $null                 # the stub's version is the updater's, not the app's
        $embeddedMsi = $false
    }
    $arch = Get-PeArch $Path
    if ($omaha -and $omaha.Ap -match 'arch_(x64|arm64|x86)') { $arch = $Matches[1] }   # the app it downloads, not the stub

    $info = [ordered]@{
        Type        = 'EXE'
        FrameworkId = if ($found) { $found.Id } else { 'Unknown' }
        Framework   = if ($found) { $found.Name } else { 'Unknown (could not identify)' }
        Name        = $name
        Publisher   = $vi.CompanyName
        Description = $vi.FileDescription
        Version     = $ver
        FileName    = Split-Path $Path -Leaf
        Arch        = $arch
        PerUser     = [bool]($found -and $found.Id -eq 'Squirrel') -or [bool]($omaha -and $omaha.NeedsAdmin -eq 'false')
        SfxRun      = $sfxRun
        EmbeddedMsi = $embeddedMsi
        VendorName  = $null
        StubVersion = $stubVersion
        OmahaTag    = $omaha
        Bytes       = (Get-Item -LiteralPath $Path).Length
        MsiSource   = $null
    }
    foreach ($r in $VendorRules) {
        if (& $r.Test $info) { $info.VendorName = $r.Name; $info.Framework = "$($info.Framework) - $($r.Name)"; $info.MsiSource = $r.MsiSource; break }
    }
    $info
}

function Get-InstallerInfo([string]$Path) {
    $item = Get-Item -LiteralPath $Path
    $info = if ($item.Extension -ieq '.msi') { Get-MsiInfo $item.FullName } else { Get-ExeInfo $item.FullName }
    $info.Path      = $item.FullName
    $info.FileName  = $item.Name
    $info.Folder    = $item.DirectoryName
    $info.SizeMB    = [Math]::Round($item.Length / 1MB, 1)
    $sig = Get-AuthenticodeSignature -LiteralPath $item.FullName
    $info.Signature = if ($sig.SignerCertificate) {
        $cn = ($sig.SignerCertificate.Subject -split ',' | Where-Object { $_ -match '^\s*CN=' } | Select-Object -First 1) -replace '^\s*CN=', ''
        "$($sig.Status) - $cn"
    } else { "$($sig.Status) (unsigned)" }
    $info
}
#endregion

#region Suggestions --------------------------------------------------------------------------
function Get-SafeName([string]$s) { if (-not $s) { $s = 'App' }; ($s -replace '[^A-Za-z0-9._-]+', '_').Trim('_') }

$script:LogDir = 'C:\ProgramData\Microsoft\IntuneManagementExtension\Logs'

function Get-Commands($info, [bool]$withLog, $winget = $null) {
    $f   = $info.FileName
    $log = "$LogDir\$(Get-SafeName $info.Name)"
    $n   = if ($info.Name) { $info.Name } else { '<AppFolder>' }
    $unknownUninstall = '<filled in automatically if the app is installed on this PC - otherwise use "Find installed app">'
    $notes = New-Object Collections.Generic.List[string]

    if ($info.Type -eq 'MSI') {
        $i = "msiexec /i `"$f`" /qn /norestart"
        if ($info.AllUsers -eq '(not set)') { $i += ' ALLUSERS=1' }
        $u = "msiexec /x `"$($info.ProductCode)`" /qn /norestart"
        if ($withLog) { $i += " /l*v `"${log}_Install.log`""; $u += " /l*v `"${log}_Uninstall.log`"" }
        if ($info.ExternalCabs.Count) { $notes.Add("This MSI uses external cabinet(s): $($info.ExternalCabs -join ', '). 'Package whole source folder' has been ticked.") }
        if ($info.AllUsers -eq '(not set)') { $notes.Add('ALLUSERS is not set in the MSI, so ALLUSERS=1 was added to force a per-machine install.') }
        $notes.Add('MSI: if you have a transform, add TRANSFORMS="file.mst" to the install command and tick "Package whole source folder". Public properties (KEY=VALUE) can be added the same way.')
        return @{ Install = $i; Uninstall = $u; Notes = $notes; InstallSource = 'msi'; UninstallSource = 'msi' }
    }

    switch ($info.FrameworkId) {
        'Inno' {
            $i = "`"$f`" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /NOCANCEL /CLOSEAPPLICATIONS"
            if ($withLog) { $i += " /LOG=`"${log}_Install.log`"" }
            $u = "`"%ProgramFiles%\$n\unins000.exe`" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART"
            $notes.Add('Inno Setup: /VERYSILENT hides all windows (/SILENT still shows progress). Optional: /ALLUSERS, /DIR="path", /TASKS="...", /COMPONENTS="...", /MERGETASKS="!desktopicon".')
            $notes.Add('Inno Setup: the uninstaller is unins000.exe in the install folder. The guessed path is replaced automatically if the app is installed on this PC.')
        }
        'NSIS' {
            $i = "`"$f`" /S"
            $u = "`"%ProgramFiles%\$n\uninstall.exe`" /S"
            $notes.Add('NSIS: /S is case-sensitive. /D=C:\Path sets the install folder (it must be last and unquoted).')
            $notes.Add('NSIS uninstallers copy themselves to %TEMP% and return immediately. If Intune detection runs too early, use: "<dir>\uninstall.exe" /S _?=<dir>')
            $notes.Add('Electron apps built with electron-builder use NSIS: add /allusers for a per-machine install (/currentuser for per-user).')
        }
        'InstallShield' {
            $i = "`"$f`" /s /v`"/qn /norestart`""
            if ($withLog) { $i = "`"$f`" /s /v`"/qn /norestart /l*v \`"${log}_Install.log\`"`"" }
            $u = $unknownUninstall
            $notes.Add('InstallShield: /s /v"/qn" works for Basic MSI and InstallScript MSI projects (/v passes arguments to msiexec). Uninstall is normally the MSI product code.')
            $notes.Add('Pure InstallScript projects need a response file: record with setup.exe /r /f1"C:\temp\setup.iss", then install with setup.exe /s /f1"setup.iss" (package the .iss too).')
        }
        'Burn' {
            $i = "`"$f`" /quiet /norestart"
            $u = "`"$f`" /uninstall /quiet /norestart"
            if ($withLog) { $i += " /log `"${log}_Install.log`""; $u += " /log `"${log}_Uninstall.log`"" }
            $notes.Add('WiX Burn: running the same bundle with /uninstall works because Intune re-downloads the content for uninstall. /passive shows progress without prompts.')
        }
        'AdvInst' {
            $i = "`"$f`" /exenoui /qn /norestart"
            if ($withLog) { $i += " /l*v `"${log}_Install.log`"" }
            $u = "`"$f`" /x /exenoui /qn /norestart"
            $notes.Add('Advanced Installer: /exenoui hides the EXE wrapper UI and the remaining arguments go to msiexec. /extract "dir" extracts the inner MSI.')
        }
        'InstallAware' {
            $i = "`"$f`" /s"
            $u = "`"$f`" /s MODIFY=FALSE REMOVE=TRUE UNINSTALL=YES"
        }
        'QtIFW' {
            $i = "`"$f`" install --root `"%ProgramFiles%\$n`" --accept-licenses --accept-messages --default-answer --confirm-command"
            $u = "`"%ProgramFiles%\$n\maintenancetool.exe`" purge --default-answer --confirm-command"
            $notes.Add('Qt Installer Framework (4.x): CLI mode with install/purge plus --confirm-command. Older 3.x installers need a control script (--script).')
        }
        'Install4j' {
            $i = "`"$f`" -q"
            $u = "`"%ProgramFiles%\$n\uninstall.exe`" -q"
            $notes.Add('install4j: -q is unattended mode. -dir "path" sets the install folder and -varfile response.varfile supplies answers.')
        }
        'Squirrel' {
            $i = "`"$f`" --silent"
            $u = "`"%LocalAppData%\$n\Update.exe`" --uninstall -s"
            $notes.Add('Squirrel installs per-user into %LocalAppData%, so use the User install behavior. Check whether the vendor offers an MSI or a machine-wide installer.')
        }
        'SetupFactory' { $i = "`"$f`" /S"; $u = $unknownUninstall }
        'WiseSetup'    { $i = "`"$f`" /s"; $u = $unknownUninstall }
        'Omaha' {
            $i = "`"$f`" /silent /install"
            $u = $unknownUninstall
        }
        '7zSfx' {
            $i = "`"$f`" -y"
            $u = $unknownUninstall
            $notes.Add('7-Zip SFX: -y extracts without prompts. Most SFX stubs pass extra arguments on to the program they run, so add that installer''s silent switch.')
        }
        default {
            $i = "`"$f`" /S"
            $u = $unknownUninstall
            $notes.Add('Installer type not recognised, so /S is only a guess. Other common switches: /s, /silent, /quiet, /qn, /verysilent, -s, --silent. Try "setup.exe /?" on a test VM.')
            if ($info.Bytes -gt 0 -and $info.Bytes -lt 3MB) {
                $notes.Add("This installer is only $([Math]::Round($info.Bytes / 1KB)) KB, so it is probably an online installer that downloads the app while installing. Those need internet during the Intune install and often ignore silent switches. Look for the vendor's offline, full or MSI installer.")
            }
        }
    }

    # Where the switches came from, for Get-ConfidenceScore
    $iSrc = if ($info.FrameworkId -in 'Unknown', $null) { 'guess' } else { 'framework' }
    $uSrc = if ($u -eq $unknownUninstall) { 'none' } elseif ($u -match '%(ProgramFiles|LocalAppData)%') { 'guess' } else { 'framework' }
    $v = if ($info.VendorName) { $VendorRules | Where-Object { $_.Name -eq $info.VendorName } | Select-Object -First 1 }
    if ($v) {
        if ($v.Install)   { $i = "`"$f`" $($v.Install)"; $notes.Clear(); $iSrc = 'vendor' }   # generic framework notes no longer apply
        if ($v.Uninstall) { $u = & $v.Uninstall $info; $uSrc = 'vendor' }
        foreach ($x in $v.Notes) { $notes.Add($x) }
    }
    # A winget MSI package is a different installer from this EXE, so its switches do not apply to it
    $wingetFits = $winget -and -not ($info.Type -eq 'EXE' -and [string]$winget.InstallerType -in 'msi', 'wix')
    if ($wingetFits -and $winget.Silent) {
        # Curated per-app switches from the winget community repository win over framework guesses
        $i = "`"$f`" $($winget.Silent)"
        $iSrc = if ($winget.ExactMatch) { 'winget-exact' } else { 'winget' }
        if ($winget.Custom -and $winget.ExactMatch) { $i += " $($winget.Custom)" }
        elseif ($winget.Custom) { $notes.Add("winget also passes these package-specific switches: $($winget.Custom)") }
        if ($withLog -and $winget.Log) { $i += ' ' + ($winget.Log -replace '<LOGPATH>', "${log}_Install.log") }
        $how = if ($winget.ExactMatch) { 'the same installer file (SHA256 match)' } else { "the same product (winget version $($winget.Version), so verify the switches)" }
        $notes.Insert(0, "Install switches are from the winget manifest for $($winget.Id), matched by $how.")
    }
    if ($info.FrameworkId -eq 'Omaha') {
        $notes.Insert(0, "This is an online installer: it holds no app, it downloads the latest $n while installing. The client needs internet access during the install, and the version you get is whatever the vendor ships that day.")
        $notes.Add("The file's version ($($info.StubVersion)) is the updater's, so App version is left for you to fill in (it is taken from the installed app when one matches).")
        $notes.Add('/silent /install installs machine-wide when run as SYSTEM.')
    }
    if ($info.SfxRun) { $notes.Add("After extracting, the SFX runs: $($info.SfxRun)") }
    if ($info.EmbeddedMsi -and $info.FrameworkId -notin 'Burn', 'Inno', 'NSIS') {
        $notes.Add('This EXE seems to contain an embedded MSI. Packaging that MSI directly is often cleaner: click "Extract MSI" to pull it out.')
    }
    if ($withLog -and $info.FrameworkId -notin 'Inno', 'Burn', 'InstallShield', 'AdvInst') { $notes.Add('Logging is not added automatically for this installer type.') }
    @{ Install = $i; Uninstall = $u; Notes = $notes; InstallSource = $iSrc; UninstallSource = $uSrc }
}

function Get-DetectionText($info, $registry, [string]$ver) {
    if ($registry) {
        $r = $registry
        $src = if ($r.Source -eq 'winget') { "`r`n(Key name from the winget manifest; confirm it after a test install.)" } else { '' }
        $dv = Get-DetectionVersion $ver $r
        if (-not $dv) {
            return @"
Rule format:   Manually configure detection rules
Rule type:     Registry
Key path:      $($r.KeyPath)
Value name:    (leave empty)
Detection method: Key exists
Associated with a 32-bit app on 64-bit clients: $(if ($r.Is32) { 'Yes' } else { 'No' })

(This app writes no DisplayVersion, so the rule cannot check the version.)$src
"@
        }
        $diff = if ($r.DisplayVersion -and $dv -ne $r.DisplayVersion) { "`r`n(The installed copy is $($r.DisplayVersion); the value is this installer's version in the same format.)" } else { '' }
        return @"
Rule format:   Manually configure detection rules
Rule type:     Registry
Key path:      $($r.KeyPath)
Value name:    DisplayVersion
Detection method: Version comparison
Operator:      Greater than or equal to
Value:         $dv
Associated with a 32-bit app on 64-bit clients: $(if ($r.Is32) { 'Yes' } else { 'No' })

(Alternative: "Key exists" on the same key path.)$diff$src
"@
    }
    if ($info.Type -eq 'MSI') {
        return @"
Rule format:   Manually configure detection rules
Rule type:     MSI
MSI product code: $($info.ProductCode)
MSI product version check: Yes
Operator:      Greater than or equal to
Value:         $ver
"@
    }
    @"
Recommended:   Use a custom detection script
               (click "Generate detection script" and upload the .ps1)
  Run script as 32-bit process on 64-bit clients: No
  Enforce script signature check: No

Or, for an exact registry rule: install the app on this PC once, then
click "Find installed app" to pick its Uninstall registry key.
"@
}

function Get-RequirementsText($info) {
    $archText = switch ($info.Arch) {
        'x64'   { '64-bit (x64)' }
        'arm64' { 'ARM64' }
        'x86'   { if ($info.Type -eq 'MSI') { '32-bit and 64-bit (x86 MSI)' } else { '32-bit and 64-bit (installer is 32-bit; check whether the app is x64-only)' } }
        default { '32-bit and 64-bit (could not determine)' }
    }
    @"
Operating system architecture: $archText
Minimum operating system:      Windows 10 1607 (raise if the vendor requires it)
"@
}

# How likely the package is to work first time in Intune: install (40) + uninstall (30) + detection (30),
# minus risks. A = analysis result fields: Info, Commands (from Get-Commands), InstallCmd, UninstallCmd,
# Registry (this PC's entry, if used), WingetKey, Winget, Profile (a saved profile was applied).
function Get-ConfidenceScore($A) {
    $info = $A.Info; $c = $A.Commands
    $why = New-Object Collections.Generic.List[string]
    $iCmd = [string]$A.InstallCmd; $uCmd = [string]$A.UninstallCmd
    $hole = '<[^>]+>'   # a placeholder still waiting to be filled in

    # Install command
    $ip = 0
    if ($iCmd -match $hole) { $ip = 5; $why.Add("-  Install command still has a placeholder ($($Matches[0])).") }
    else {
        switch ($c.InstallSource) {
            'msi'          { $ip = 40; $why.Add('+  MSI: msiexec /qn is a standard silent install.') }
            'winget-exact' { $ip = 38; $why.Add('+  Install switches come from winget for this exact file.') }
            'winget'       { $ip = 32; $why.Add('+  Install switches come from winget for this product (another version).') }
            'vendor'       { $ip = 32; $why.Add("+  Install switches come from known rules for $($info.VendorName).") }
            'framework'    {
                $ip = switch ($info.FrameworkId) {
                    { $_ -in 'Inno', 'NSIS', 'Burn', 'AdvInst', 'Squirrel', 'QtIFW', 'Install4j' } { 30 }
                    'InstallShield' { 20 }   # InstallScript projects need a response file
                    'Omaha'         { 24 }
                    '7zSfx'         { 14 }   # the program it runs needs its own switches
                    default         { 18 }
                }
                $why.Add("+  Installer type recognised ($($info.Framework)), so its standard switches are used.")
            }
            default { $ip = 8; $why.Add('-  Installer type not recognised: the silent switch is a guess.') }
        }
    }
    if ($info.FrameworkId -eq 'Omaha' -or $info.VendorName -eq 'Mozilla stub installer') {
        $ip = [Math]::Min($ip, 24); $why.Add('-  Online installer: needs internet during install and installs whatever version is current.')
    } elseif ($info.Type -eq 'EXE' -and $info.Bytes -gt 0 -and $info.Bytes -lt 3MB -and $c.InstallSource -eq 'guess') {
        $ip = [Math]::Max(0, $ip - 4); $why.Add('-  Very small EXE: probably an online installer.')
    }
    if ($info.VendorName -eq 'Mozilla stub installer') { $ip = [Math]::Min($ip, 10) }

    # Uninstall command
    $up = 0
    if (-not $uCmd.Trim() -or $uCmd -match $hole) { $up = 0; $why.Add('-  No usable uninstall command yet (install the app on this PC once, then "Find installed app").') }
    elseif ($uCmd -match '(?i)^msiexec(\.exe)?\s+/x\s*"?\{[0-9A-F-]{36}\}') { $up = 30; $why.Add('+  Uninstall uses the MSI product code.') }
    elseif ($A.Registry) {
        $up = 27; $why.Add('+  Uninstall comes from the registry entry of the installed app.')
        if ($uCmd -match '\\\d+(\.\d+){2,}\\' -and $uCmd -notmatch '\\\*\\') {
            $up = 15; $why.Add('-  Uninstall path contains a version number, so it breaks after an update.')
        }
    }
    else {
        switch ($c.UninstallSource) {
            'vendor'    { $up = 22; $why.Add('+  Uninstall command from known vendor rules (not checked on this PC).') }
            'framework' { $up = 22; $why.Add('+  Uninstall reuses the installer with its uninstall switch.') }
            default     { $up = 10; $why.Add('-  Uninstall path is guessed from the app name (install on this PC to confirm it).') }
        }
    }

    # Detection
    $dp = 0
    $key = if ($A.Registry) { $A.Registry } else { $A.WingetKey }
    if ($info.Type -eq 'MSI' -and -not $A.Registry) { $dp = 30; $why.Add('+  Detection uses the MSI product code.') }
    elseif ($A.Registry) {
        if ($A.Registry.DisplayVersion) { $dp = 28; $why.Add('+  Detection uses the registry key of the installed app, with its version.') }
        else { $dp = 22; $why.Add('-  Detection can only check that the key exists: the app writes no version.') }
    }
    elseif ($key) { $dp = 18; $why.Add('-  Detection key is predicted from winget, not seen on this PC.') }
    else { $dp = 10; $why.Add('-  Detection matches on the app name only (install on this PC and use "Find installed app" for an exact key).') }

    # Other risks
    $adj = 0
    if ($info.Signature -and $info.Signature -notmatch '^Valid') { $adj -= 10; $why.Add("-  Installer signature: $($info.Signature).") }
    if ($info.PerUser) { $adj -= 5; $why.Add('-  Per-user installer: must run as User, and every user installs it themselves.') }
    if ($info.Type -eq 'MSI' -and $info.ExternalCabs.Count) { $adj -= 3; $why.Add('-  MSI needs external cabinets: keep "Package whole source folder" ticked.') }
    if ($A.Profile) { $adj += 5; $why.Add('+  Your saved profile for this app was applied.') }

    $score = [int][Math]::Max(0, [Math]::Min(100, $ip + $up + $dp + $adj))
    $level = if ($score -ge 80) { 'High' } elseif ($score -ge 55) { 'Medium' } else { 'Low' }
    [pscustomobject]@{
        Score = $score; Level = $level
        Install = $ip; Uninstall = $up; Detection = $dp; Adjust = $adj
        Reasons = $why
    }
}

$script:ReturnCodesText = @"
0     Success
1707  Success
3010  Soft reboot
1641  Hard reboot
1618  Retry
"@
#endregion

#region Installed app lookup -----------------------------------------------------------------
function Find-InstalledApps([string]$Query) {
    $roots = @(
        @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall';             Hive = 'HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall';             Is32 = $false }
        @{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; Hive = 'HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; Is32 = $true }
        @{ Path = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall';             Hive = 'HKEY_CURRENT_USER\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall';             Is32 = $false }
    )
    $pattern = "*$([WildcardPattern]::Escape($Query))*"
    foreach ($r in $roots) {
        if (-not (Test-Path $r.Path)) { continue }
        foreach ($k in Get-ChildItem $r.Path -ErrorAction SilentlyContinue) {
            $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
            if (-not $p.DisplayName -or $p.DisplayName -notlike $pattern) { continue }
            [pscustomobject]@{
                DisplayName          = $p.DisplayName
                DisplayVersion       = $p.DisplayVersion
                Publisher            = $p.Publisher
                Scope                = if ($r.Path -like 'HKCU*') { 'User' } elseif ($r.Is32) { 'Machine (32-bit)' } else { 'Machine (64-bit)' }
                UninstallString      = $p.UninstallString
                QuietUninstallString = $p.QuietUninstallString
                KeyName              = $k.PSChildName
                KeyPath              = "$($r.Hive)\$($k.PSChildName)"
                Is32                 = $r.Is32
                IsUser               = $r.Path -like 'HKCU*'
                WindowsInstaller     = $p.WindowsInstaller
            }
        }
    }
}

function Split-CommandLine([string]$Cmd) {
    $Cmd = $Cmd.Trim()
    if ($Cmd -match '^"([^"]+)"\s*(.*)$') { return @($Matches[1], $Matches[2].Trim()) }
    if ($Cmd -match '^(.+?\.(exe|cmd|bat|com))(\s+(.*))?$') { return @($Matches[1], "$($Matches[4])".Trim()) }
    @($Cmd, '')
}

function Add-Arg([string]$ArgLine, [string[]]$Add) {
    foreach ($x in $Add) {
        if ($ArgLine -notmatch "(^|\s)$([regex]::Escape($x))(\s|$)") { $ArgLine = "$ArgLine $x".Trim() }
    }
    $ArgLine
}

# Turns a registry Uninstall entry into a silent uninstall command, plus notes
function Convert-UninstallString($entry, $info) {
    $notes = New-Object Collections.Generic.List[string]
    $us = [string]$entry.UninstallString
    $qs = [string]$entry.QuietUninstallString

    # 1. Windows Installer products
    $guid = $null
    if ($us -match '(?i)msiexec(\.exe)?["\s].*?(\{[0-9A-F-]{36}\})') { $guid = $Matches[2] }
    elseif ($entry.WindowsInstaller -eq 1 -and $entry.KeyName -match '^\{[0-9A-F-]{36}\}$') { $guid = $entry.KeyName }
    if ($guid) { return @{ Command = "msiexec /x `"$guid`" /qn /norestart"; Notes = $notes } }

    if (-not $us -and -not $qs) { $notes.Add('This registry entry has no UninstallString.'); return @{ Command = '<no uninstall command in registry>'; Notes = $notes } }
    if ($us -match '(?i)steam://uninstall') {
        $notes.Add('This is a Steam-managed game. It cannot be uninstalled silently and is not suitable for Intune.')
        return @{ Command = $us; Notes = $notes }
    }

    if ($us -match '(?i)^winget(\.exe)?\s') {
        $notes.Add('This app was installed with winget. winget is usually not available in the SYSTEM context Intune uses; prefer the vendor''s own uninstaller.')
        return @{ Command = (Add-Arg $us '--silent', '--accept-source-agreements'); Notes = $notes }
    }

    $exe, $a = Split-CommandLine $(if ($us) { $us } else { $qs })
    $leaf = Split-Path $exe -Leaf
    $cmdOut = $null
    $versionless = $false

    if ($leaf -match '(?i)^unins\d{3}\.exe$') {
        # Inno Setup: the registry's QuietUninstallString only uses /SILENT, which still shows progress
        $a = ($a -replace '(?i)(^|\s)/(SILENT|VERYSILENT|SUPPRESSMSGBOXES|NORESTART|LOG)(=\S+)?', '').Trim()
        $a = Add-Arg $a '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'
    }
    elseif ($a -match '(?i)NVI2\.DLL') {
        $a = Add-Arg $a '-silent'
        $notes.Add('NVIDIA: NVI2.DLL,UninstallPackage <id> -silent is NVIDIA''s silent uninstall.')
    }
    elseif ($exe -match '(?i)\\Package Cache\\') {
        $a = Add-Arg $a '/uninstall', '/quiet', '/norestart'
        $notes.Add('WiX Burn bundle cached in Package Cache: /uninstall /quiet /norestart.')
    }
    elseif ($leaf -match '(?i)setup\.exe$' -and $a -match '(?i)--uninstall') {
        $a = Add-Arg $a '--force-uninstall'
        $notes.Add('Chromium-based uninstall (Chrome, Edge, ...): --force-uninstall skips the confirmation prompt. It can return exit code 19 on success, so add 19 as a Success return code if Intune reports a failure.')
        if ($exe -match '(?i)^(.+)\\\d+(\.\d+){2,}\\Installer\\setup\.exe$') {
            # setup.exe lives in a per-version folder that changes with every auto-update: find it at uninstall time
            $glob = "$($Matches[1])\*\Installer\setup.exe"
            $cmdOut = "powershell.exe -NoProfile -ExecutionPolicy Bypass -Command `"`$s = Get-ChildItem '$glob' | Sort-Object { [version]`$_.Directory.Parent.Name } | Select-Object -Last 1; & `$s.FullName $a; exit `$LASTEXITCODE`""
            $versionless = $true
            $notes.Add("The uninstaller sits in a version folder that changes when the app auto-updates, so the command looks up the current setup.exe under $($Matches[1]) when it runs.")
        }
    }
    elseif ($leaf -match '(?i)^Uninstall .+\.exe$' -and $a -match '(?i)(^|\s)/(allusers|currentuser)(\s|$)') {
        # electron-builder (NSIS) uninstaller: "Uninstall <App>.exe" /allusers or /currentuser
        $a = Add-Arg $a '/S'
        if ($a -match '(?i)/currentuser') {
            $notes.Add('This Electron app (electron-builder) is installed per-user here. For a machine-wide Intune install, add /allusers to the install command and use /allusers instead of /currentuser here.')
        }
    }
    elseif ($leaf -ieq 'Update.exe' -and $a -match '(?i)--uninstall') {
        $a = Add-Arg $a '-s'
    }
    elseif ($exe -match '(?i)Microsoft Visual Studio\\Installer\\setup\.exe') {
        $a = Add-Arg $a '--quiet', '--norestart'
    }
    elseif ($leaf -match '(?i)teamsbootstrapper') {
        $a = Add-Arg ($a -replace '(?i)(^|\s)-u\b', '') '-x'
    }
    elseif ($leaf -ieq 'rustup.exe') {
        $a = Add-Arg $a '-y'
    }
    elseif ($a -match '(?i)(^|\s)(/S|/silent|/verysilent|/quiet|/qn|/q|-s|-silent|--silent|-q|--quiet|-y|--yes)(\s|$)') {
        # Already has a recognised silent / non-interactive switch: keep it as it is
    }
    else {
        # Look at the uninstaller itself (if present on this PC) to find its framework
        $fw = $null
        if ($exe -match '(?i)\.exe$' -and (Test-Path -LiteralPath $exe)) {
            try { $fw = (Get-ExeInfo $exe).FrameworkId } catch { }
            if ($fw -eq 'Unknown') { $fw = $null }
        }
        if (-not $fw -and $info -and $info.Type -eq 'EXE' -and $info.FrameworkId -ne '7zSfx') { $fw = $info.FrameworkId }
        switch ($fw) {
            'NSIS'      { $a = Add-Arg $a '/S'
                          $notes.Add("NSIS uninstaller. If Intune detection runs before it finishes, use: `"$exe`" /S _?=$(Split-Path $exe)") }
            'Inno'      { $a = Add-Arg $a '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART' }
            'Burn'      { $a = Add-Arg $a '/uninstall', '/quiet', '/norestart' }
            'Install4j' { $a = Add-Arg $a '-q' }
            'QtIFW'     { $a = Add-Arg $a 'purge', '--default-answer', '--confirm-command' }
            'InstallShield' {
                $notes.Add('InstallShield (InstallScript) uninstall: record a response file with: setup.exe -removeonly -r -f1"C:\temp\uninstall.iss", then run it with -s -f1"<path>\uninstall.iss".')
                $cmdOut = ("`"$exe`" $a -s -f1`"<path>\uninstall.iss`"" -replace '\s{2,}', ' ')
            }
            default {
                if ($qs) { $cmdOut = $qs; $notes.Add('Uninstall uses the vendor''s QuietUninstallString from the registry.') }
                else {
                    $cmdOut = ("`"$exe`" $a <add silent switch>" -replace '\s{2,}', ' ')
                    $notes.Add('Could not tell which framework built the uninstaller. Try /S, /s, /quiet, /silent or -s on a test VM.')
                }
            }
        }
    }

    if (-not $cmdOut) { $cmdOut = "`"$exe`" $a".Trim() }
    if (-not $versionless -and $exe -match '\\\d+(\.\d+){2,}\\') {
        $notes.Add('The uninstall path contains a version number, so it changes when the app updates. Prefer a version-independent command or an uninstall script.')
    }
    @{ Command = $cmdOut; Notes = $notes }
}

# Finds this installer's own entry among installed apps (exact version match preferred)
function Find-BestInstalledMatch($info) {
    if (-not $info.Name) { return }
    $cands = @(Find-InstalledApps $info.Name)
    $loose = $false
    # "7-Zip 24.08 (x64)", "Foo Setup", "Bar Installer": retry without version, arch and setup words
    $short = Get-SearchName $info.Name
    if ($cands.Count -eq 0 -and $short -ne $info.Name) { $cands = @(Find-InstalledApps $short) }
    if ($cands.Count -eq 0 -and $info.Publisher) {
        # Last resort: first word of the name + publisher. Too loose to trust on its own
        # ("Google ..." would match any Google app), so it only counts with a version match.
        $first = ($short -split '\s+')[0]
        $pub   = [WildcardPattern]::Escape(($info.Publisher -split '\s+')[0])
        if ($first.Length -ge 4) { $cands = @(Find-InstalledApps $first | Where-Object { $_.Publisher -like "*$pub*" }); $loose = $true }
    }
    if ($info.Version) {
        $exact = @($cands | Where-Object { ($_.DisplayVersion -and (Compare-Version $_.DisplayVersion $info.Version) -eq 0) -or $_.DisplayName -like "*$([WildcardPattern]::Escape($info.Version))*" })
        if ($exact.Count -eq 1) { return $exact[0] }
    }
    if ($loose) { return }
    if ($cands.Count -eq 1) { return $cands[0] }
    # Several hits ("Google Chrome" and "Google Chrome Beta"): take the one named exactly like the app
    $same = @($cands | Where-Object { $_.DisplayName -eq $info.Name -or $_.DisplayName -eq $short })
    if ($same.Count -eq 1) { return $same[0] }
}

#region Detection script ---------------------------------------------------------------------
function ConvertTo-PsLiteral([string]$s) { "'" + ($s -replace "'", "''") + "'" }

function New-DetectionScript([string]$name, [string]$ver, $registry, $info) {
    $keyName = ''
    $ver = Get-DetectionVersion $ver $registry
    if ($registry) { $keyName = $registry.KeyName }
    elseif ($info.Type -eq 'MSI') { $keyName = $info.ProductCode }

    # Pure-ASCII wildcard pattern (non-ASCII characters become '?') so file encoding never matters
    $pattern = (($name -replace '[\[\]]', '?') -replace '[^\x20-\x7E]', '?') + '*'
    if ($registry -and $registry.DisplayName) { $pattern = (($registry.DisplayName -replace '[\[\]]', '?') -replace '[^\x20-\x7E]', '?') }

@"
<#
    Intune Win32 app detection script
    App:     $($name -replace '[^\x20-\x7E]', '?') $ver
    Created: $(Get-Date -Format 'yyyy-MM-dd')

    Intune > Detection rules > Rules format: Use a custom detection script
      Run script as 32-bit process on 64-bit clients: No
      Enforce script signature check:                No

    Detected     = writes to STDOUT and exits 0
    Not detected = no output, exits 1
#>
`$ErrorActionPreference = 'SilentlyContinue'

`$KeyName     = $(ConvertTo-PsLiteral $keyName)   # exact Uninstall key name; '' = match on DisplayName
`$DisplayName = $(ConvertTo-PsLiteral $pattern)   # wildcard pattern, used when KeyName is ''
`$MinVersion  = $(ConvertTo-PsLiteral $ver)   # minimum DisplayVersion; '' = any version

`$roots = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
)

function Test-MinVersion([string]`$Found, [string]`$Min) {
    if (-not `$Min) { return `$true }
    if (-not `$Found) { return `$false }
    # Part by part, missing parts = 0: 24.8 equals 24.8.0.0, and 5-part versions work too
    `$f = @((`$Found.Trim() -replace '^[vV]', '' -replace '[^0-9.].*$', '').Split('.') | Where-Object { `$_ -ne '' })
    `$m = @((`$Min.Trim()   -replace '^[vV]', '' -replace '[^0-9.].*$', '').Split('.') | Where-Object { `$_ -ne '' })
    if (`$f.Count -eq 0 -or `$m.Count -eq 0) { return `$Found -eq `$Min }
    for (`$i = 0; `$i -lt [Math]::Max(`$f.Count, `$m.Count); `$i++) {
        `$a = if (`$i -lt `$f.Count) { [long]`$f[`$i] } else { 0 }
        `$b = if (`$i -lt `$m.Count) { [long]`$m[`$i] } else { 0 }
        if (`$a -ne `$b) { return `$a -gt `$b }
    }
    return `$true
}

foreach (`$root in `$roots) {
    foreach (`$key in Get-ChildItem -Path `$root) {
        if (`$KeyName) {
            if (`$key.PSChildName -ne `$KeyName) { continue }
        }
        `$p = Get-ItemProperty -Path `$key.PSPath
        if (-not `$KeyName -and `$p.DisplayName -notlike `$DisplayName) { continue }
        if (Test-MinVersion `$p.DisplayVersion `$MinVersion) {
            Write-Output "Detected: `$(`$p.DisplayName) `$(`$p.DisplayVersion)"
            exit 0
        }
    }
}
exit 1
"@
}
#endregion

#region Prep tool ----------------------------------------------------------------------------
function Test-MicrosoftSigned([string]$Path) {
    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    $sig.Status -eq 'Valid' -and $sig.SignerCertificate.Subject -match 'O=Microsoft Corporation'
}

#region winget lookup -----------------------------------------------------------------------
# Silent switches come from the winget community repository (github.com/microsoft/winget-pkgs).
# winget.exe finds the package ID; the manifest is then read from GitHub. Each manifest lists the
# SHA256 of every installer, so an identical file is an exact match.

$script:WingetRawBase = 'https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests'

function Invoke-NativeCapture([string]$Exe, [string[]]$Arguments, [int]$TimeoutSec = 60) {
    # CreateNoWindow so no console flashes when the GUI (or the .exe build) calls a console app
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = ($Arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) { try { $p.Kill() } catch { }; return $null }
    $out.Result
}

function ConvertFrom-WingetTable([string]$Text) {
    if (-not $Text) { return }
    # winget redraws progress with carriage returns: keep only the last segment of each line
    $lines = @($Text -split "`n" | ForEach-Object { ($_.TrimEnd("`r") -split "`r")[-1] })
    $h = -1
    for ($n = 0; $n -lt $lines.Count; $n++) { if ($lines[$n] -match '^\s*Name\s+Id\s+Version') { $h = $n; break } }
    if ($h -lt 0) { return }
    $header = $lines[$h]
    $idCol  = $header.IndexOf(' Id ') + 1
    $verCol = $header.IndexOf(' Version') + 1
    $endCol = @(' Match', ' Source' | ForEach-Object { $header.IndexOf($_) } | Where-Object { $_ -gt $verCol }) | Sort-Object | Select-Object -First 1
    for ($n = $h + 2; $n -lt $lines.Count; $n++) {
        $l = $lines[$n]
        if ($l.Length -le $verCol) { continue }
        $id  = $l.Substring($idCol, $verCol - $idCol).Trim()
        $ver = if ($endCol -and $l.Length -gt $endCol) { $l.Substring($verCol, $endCol - $verCol).Trim() } else { $l.Substring($verCol).Trim() }
        if (-not $id -or $id -match '\u2026' -or $id -notmatch '\.') { continue }   # truncated or not an ID
        [pscustomobject]@{ Name = $l.Substring(0, $idCol).Trim(); Id = $id; Version = ($ver -split '\s+')[0] }
    }
}

function Search-Winget([string]$Query) {
    $exe = (Get-Command winget.exe -ErrorAction SilentlyContinue).Source
    if (-not $exe -or -not $Query) { return }
    ConvertFrom-WingetTable (Invoke-NativeCapture $exe @('search', '--name', $Query, '--source', 'winget', '--accept-source-agreements', '--disable-interactivity'))
}

# Minimal YAML reader for winget manifests: maps, lists of maps, lists of scalars, quoted scalars.
function ConvertFrom-SimpleYaml([string]$Text) {
    $lines = New-Object Collections.Generic.List[object]
    foreach ($raw in ($Text -split "`r?`n")) {
        if ($raw -match '^\s*(#|$)') { continue }
        $lines.Add(@{ Indent = ($raw.Length - $raw.TrimStart().Length); Text = $raw.Trim() })
    }
    $state = @{ L = $lines; I = 0 }
    if ($lines.Count -eq 0) { return @{} }
    Read-YamlNode $state $lines[0].Indent
}

function ConvertFrom-YamlScalar([string]$s) {
    $s = $s.Trim()
    if ($s -match '^"(.*)"$') { return ($Matches[1] -replace '\\"', '"' -replace '\\\\', '\') }
    if ($s -match "^'(.*)'$") { return ($Matches[1] -replace "''", "'") }
    $s
}

function Read-YamlNode($st, [int]$indent) {
    $L = $st.L
    if ($st.I -lt $L.Count -and $L[$st.I].Text -match '^-(\s|$)') {
        $list = New-Object Collections.Generic.List[object]
        while ($st.I -lt $L.Count -and $L[$st.I].Indent -eq $indent -and $L[$st.I].Text -match '^-(\s|$)') {
            $item = $L[$st.I].Text.Substring(1).Trim()
            if (-not $item) {
                $st.I++
                if ($st.I -lt $L.Count -and $L[$st.I].Indent -gt $indent) { $list.Add((Read-YamlNode $st $L[$st.I].Indent)) }
            } elseif ($item -match '^[^\s:''"][^:]*:(\s|$)') {
                # "- key: value" starts a map whose keys sit two columns in
                $L[$st.I] = @{ Indent = $indent + 2; Text = $item }
                $list.Add((Read-YamlNode $st ($indent + 2)))
            } else {
                $list.Add((ConvertFrom-YamlScalar $item)); $st.I++
            }
        }
        return ,$list.ToArray()
    }
    $map = [ordered]@{}
    while ($st.I -lt $L.Count) {
        $ln = $L[$st.I]
        if ($ln.Indent -lt $indent) { break }
        if ($ln.Indent -gt $indent -or $ln.Text -notmatch '^([^:]+?):(\s+(.*))?$') { $st.I++; continue }
        $key = $Matches[1].Trim(); $rest = "$($Matches[3])".Trim()
        $st.I++
        if ($rest -and $rest -notmatch '^[|>]') { $map[$key] = ConvertFrom-YamlScalar $rest; continue }
        if ($rest -match '^[|>]') {
            while ($st.I -lt $L.Count -and $L[$st.I].Indent -gt $indent) { $st.I++ }
            $map[$key] = ''; continue
        }
        if ($st.I -lt $L.Count) {
            $nx = $L[$st.I]
            if ($nx.Indent -gt $indent -or ($nx.Indent -eq $indent -and $nx.Text -match '^-(\s|$)')) { $map[$key] = Read-YamlNode $st $nx.Indent; continue }
        }
        $map[$key] = $null
    }
    $map
}

function Get-WingetManifestUrl([string]$Id, [string]$Version, [switch]$Singleton) {
    $file = if ($Singleton) { "$Id.yaml" } else { "$Id.installer.yaml" }
    '{0}/{1}/{2}/{3}/{4}' -f $WingetRawBase, $Id.Substring(0, 1).ToLowerInvariant(), ($Id -replace '\.', '/'), $Version, $file
}

function Get-WingetManifest([string]$Id, [string]$Version) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    foreach ($single in $false, $true) {
        try {
            $r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 15 -Uri (Get-WingetManifestUrl $Id $Version -Singleton:$single)
            return (ConvertFrom-SimpleYaml ([string]$r.Content))
        } catch { }
    }
    $null
}

# Picks the installer entry that matches the file (by SHA256, then architecture) and merges root defaults
function Select-WingetInstaller($Manifest, [string]$Sha256, [string]$Arch) {
    $all = @($Manifest.Installers)
    $pick = $all | Where-Object { $Sha256 -and $_.InstallerSha256 -eq $Sha256 } | Select-Object -First 1
    $exact = [bool]$pick
    if (-not $pick) { $pick = $all | Where-Object { $_.Architecture -eq $Arch -and $_.Scope -ne 'user' } | Select-Object -First 1 }
    if (-not $pick) { $pick = $all | Where-Object { $_.Architecture -eq $Arch } | Select-Object -First 1 }
    if (-not $pick) { $pick = $all | Select-Object -First 1 }
    if (-not $pick) { $pick = @{} }

    $sw = @{}
    foreach ($src in $Manifest.InstallerSwitches, $pick.InstallerSwitches) {
        if ($src) { foreach ($k in $src.Keys) { $sw[$k] = $src[$k] } }
    }
    $arp = @($pick.AppsAndFeaturesEntries) + @($Manifest.AppsAndFeaturesEntries) | Where-Object { $_ } | Select-Object -First 1
    $get = { param($k) if ($pick[$k]) { $pick[$k] } else { $Manifest[$k] } }
    @{
        Id                = $Manifest.PackageIdentifier
        Version           = $Manifest.PackageVersion
        ExactMatch        = $exact
        InstallerType     = & $get 'InstallerType'
        Scope             = & $get 'Scope'
        Architecture      = $pick.Architecture
        Silent            = $sw['Silent']
        SilentWithProgress = $sw['SilentWithProgress']
        Custom            = $sw['Custom']
        Log               = $sw['Log']
        ProductCode       = if ($arp -and $arp.ProductCode) { $arp.ProductCode } else { & $get 'ProductCode' }
        DisplayName       = if ($arp) { $arp.DisplayName } else { $null }
        DisplayVersion    = if ($arp) { $arp.DisplayVersion } else { $null }
        UpgradeCode       = if ($arp) { $arp.UpgradeCode } else { $null }
    }
}

function Get-NameScore($row, $info) {
    $score = 0
    $name = "$($info.Name)".Trim()
    if ($row.Name -eq $name) { $score += 100 }
    elseif ($row.Name.StartsWith($name, 'OrdinalIgnoreCase') -or $name.StartsWith($row.Name, 'OrdinalIgnoreCase')) { $score += 50 }
    $stop = 'the', 'inc', 'ltd', 'llc', 'corp', 'corporation', 'company', 'gmbh', 'software', 'technologies', 'limited', 'co'
    $pub = (("$($info.Publisher)" -split '[\s,.()]+') | Where-Object { $_.Length -ge 3 -and $_ -notin $stop } | Select-Object -First 1)
    $idParts = $row.Id -split '\.'
    if ($pub -and ($idParts[0] -like "*$pub*" -or $pub -like "*$($idParts[0])*")) { $score += 40 }
    if ($idParts[-1] -eq ($name -replace '[\s+_-]', '')) { $score += 20 }
    $score
}

function Find-WingetPackage($info, [string]$Sha256) {
    if (-not $info.Name) { return }
    $rows = @(Search-Winget $info.Name)
    $short = Get-SearchName $info.Name
    if (-not $rows -and $short -ne $info.Name) { $rows = @(Search-Winget $short) }
    if (-not $rows -and ($info.Name -split '\s+').Count -gt 2) { $rows = @(Search-Winget ((($info.Name -split '\s+')[0..1]) -join ' ')) }
    if (-not $rows) { return }

    $ranked = @($rows | ForEach-Object { $_ | Add-Member -NotePropertyName Score -NotePropertyValue (Get-NameScore $_ $info) -PassThru } |
                Sort-Object Score -Descending | Select-Object -First 3)
    $best = $null
    foreach ($row in $ranked) {
        $versions = @($info.Version, $row.Version) | Where-Object { $_ } | Select-Object -Unique
        foreach ($v in $versions) {
            $m = Get-WingetManifest $row.Id $v
            if (-not $m) { continue }
            $sel = Select-WingetInstaller $m $Sha256 $info.Arch
            if ($sel.ExactMatch) { return $sel }
            if (-not $best -and $row.Score -ge 90) { $best = $sel }
        }
    }
    $best
}

# Registry key that a winget manifest says the app creates, usable for detection before it is installed here
function Get-WingetRegistryKey($w, $info) {
    if (-not $w -or -not $w.ProductCode -or $info.Type -ne 'EXE') { return }
    $is32 = $w.Architecture -eq 'x86'
    $user = $w.Scope -eq 'user'
    $hive = if ($user) { 'HKEY_CURRENT_USER\SOFTWARE' } elseif ($is32) { 'HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node' } else { 'HKEY_LOCAL_MACHINE\SOFTWARE' }
    [pscustomobject]@{
        DisplayName    = $w.DisplayName
        DisplayVersion = if ($w.DisplayVersion) { $w.DisplayVersion } else { $info.Version }
        KeyName        = $w.ProductCode
        KeyPath        = "$hive\Microsoft\Windows\CurrentVersion\Uninstall\$($w.ProductCode)"
        Is32           = $is32 -and -not $user
        IsUser         = $user
        Source         = 'winget'
    }
}
#endregion

#region App profiles -------------------------------------------------------------------------
# A profile keeps your edited settings for an app. Dropping a newer installer of the same app
# reloads them, with the old file name / version / product code swapped for the new ones.

$script:ProfileFields = 'Name', 'Publisher', 'Description', 'InstallCmd', 'UninstallCmd', 'Behavior', 'Restart', 'ReturnCodes', 'Requirements'

function ConvertTo-ProfileTemplate([string]$Text, $vars) {
    foreach ($k in $vars.Keys) {
        $v = [string]$vars[$k]
        if ($v.Length -ge 3) { $Text = $Text.Replace($v, "{$k}") }
    }
    $Text
}

function Expand-ProfileTemplate([string]$Text, $vars) {
    foreach ($k in $vars.Keys) { $Text = $Text.Replace("{$k}", [string]$vars[$k]) }
    $Text
}

function Get-ProfileVars($info, [string]$version) {
    [ordered]@{ File = $info.FileName; ProductCode = $info.ProductCode; Version = $version }
}

function Save-AppProfile([string]$Root, $info, $fields, [bool]$WholeFolder, [bool]$Logging) {
    $dir = Join-Path $Root 'profiles'
    New-Item -ItemType Directory -Force $dir | Out-Null
    $vars = Get-ProfileVars $info $fields.Version
    $p = [ordered]@{
        SavedOn     = (Get-Date -Format 's')
        Type        = $info.Type
        UpgradeCode = $info.UpgradeCode
        LastVersion = $fields.Version
        LastFile    = $info.FileName
        WholeFolder = $WholeFolder
        Logging     = $Logging
    }
    foreach ($k in $ProfileFields) { $p[$k] = ConvertTo-ProfileTemplate ([string]$fields[$k]) $vars }
    $p.Name = $fields.Name     # never templated: it is the profile key
    $path = Join-Path $dir ((Get-SafeName $fields.Name) + '.json')
    $p | ConvertTo-Json | Set-Content -LiteralPath $path -Encoding UTF8
    $path
}

function Find-AppProfile([string]$Root, $info) {
    $dir = Join-Path $Root 'profiles'
    if (-not (Test-Path $dir)) { return }
    foreach ($f in Get-ChildItem $dir -Filter *.json) {
        try { $p = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json } catch { continue }
        $hit = ($info.UpgradeCode -and $p.UpgradeCode -eq $info.UpgradeCode) -or ($p.Name -and $p.Name -eq $info.Name)
        if ($hit) { $p | Add-Member -NotePropertyName Path -NotePropertyValue $f.FullName -Force; return $p }
    }
}

function Expand-AppProfile($profile, $info) {
    $vars = Get-ProfileVars $info $info.Version
    $out = @{}
    foreach ($k in $ProfileFields) { if ($null -ne $profile.$k) { $out[$k] = Expand-ProfileTemplate ([string]$profile.$k) $vars } }
    $out
}
#endregion

#region Icon extraction ----------------------------------------------------------------------
function Initialize-Native {
    Add-Type -AssemblyName System.Drawing
    if ('IntunePackagerNative' -as [type]) { return }
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
public static class IntunePackagerNative {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern uint PrivateExtractIcons(string file, int index, int cx, int cy, IntPtr[] icons, uint[] ids, uint count, uint flags);
    [DllImport("user32.dll")] public static extern bool DestroyIcon(IntPtr h);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiOpenDatabase(string path, IntPtr persist, out IntPtr db);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiDatabaseOpenView(IntPtr db, string query, out IntPtr view);
    [DllImport("msi.dll")] static extern uint MsiViewExecute(IntPtr view, IntPtr rec);
    [DllImport("msi.dll")] static extern uint MsiViewFetch(IntPtr view, out IntPtr rec);
    [DllImport("msi.dll")] static extern uint MsiRecordDataSize(IntPtr rec, uint field);
    [DllImport("msi.dll")] static extern uint MsiRecordReadStream(IntPtr rec, uint field, byte[] buf, ref uint size);
    [DllImport("msi.dll")] static extern uint MsiCloseHandle(IntPtr h);

    // Returns the raw bytes of an icon from the MSI Icon table (an .ico or an .exe/.dll), or null
    public static byte[] ReadMsiIcon(string msi, string name) {
        IntPtr db, view = IntPtr.Zero, rec = IntPtr.Zero;
        if (MsiOpenDatabase(msi, IntPtr.Zero, out db) != 0) return null;
        try {
            string q = string.IsNullOrEmpty(name) ? "SELECT Data FROM Icon" : "SELECT Data FROM Icon WHERE Name='" + name.Replace("'", "") + "'";
            if (MsiDatabaseOpenView(db, q, out view) != 0) return null;
            if (MsiViewExecute(view, IntPtr.Zero) != 0) return null;
            if (MsiViewFetch(view, out rec) != 0) return null;
            uint size = MsiRecordDataSize(rec, 1);
            byte[] buf = new byte[size];
            uint read = size;
            if (MsiRecordReadStream(rec, 1, buf, ref read) != 0) return null;
            return buf;
        } finally {
            if (rec != IntPtr.Zero) MsiCloseHandle(rec);
            if (view != IntPtr.Zero) MsiCloseHandle(view);
            MsiCloseHandle(db);
        }
    }

    // Writes a stream of the MSI (for example an embedded cabinet) to a file, in chunks
    public static bool ExtractMsiStream(string msi, string name, string outPath) {
        IntPtr db, view = IntPtr.Zero, rec = IntPtr.Zero;
        if (MsiOpenDatabase(msi, IntPtr.Zero, out db) != 0) return false;
        try {
            string q = "SELECT Data FROM _Streams WHERE Name='" + name.Replace("'", "") + "'";
            if (MsiDatabaseOpenView(db, q, out view) != 0) return false;
            if (MsiViewExecute(view, IntPtr.Zero) != 0) return false;
            if (MsiViewFetch(view, out rec) != 0) return false;
            byte[] buf = new byte[1 << 20];
            using (FileStream fs = File.Create(outPath)) {
                while (true) {
                    uint n = (uint)buf.Length;
                    if (MsiRecordReadStream(rec, 1, buf, ref n) != 0) return false;
                    if (n == 0) break;
                    fs.Write(buf, 0, (int)n);
                }
            }
            return true;
        } finally {
            if (rec != IntPtr.Zero) MsiCloseHandle(rec);
            if (view != IntPtr.Zero) MsiCloseHandle(view);
            MsiCloseHandle(db);
        }
    }

    // Offsets of every occurrence of sig in the file (streamed, so large installers are fine)
    public static long[] FindSignature(string path, byte[] sig, long start, int max) {
        List<long> hits = new List<long>();
        using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16)) {
            if (start >= fs.Length) return hits.ToArray();
            fs.Position = start;
            byte[] buf = new byte[(4 << 20) + sig.Length];
            long pos = start; int carry = 0;
            while (true) {
                int n = fs.Read(buf, carry, buf.Length - carry);
                if (n <= 0) break;
                int len = carry + n;
                int i = 0;
                while (i <= len - sig.Length) {
                    i = Array.IndexOf(buf, sig[0], i, len - sig.Length + 1 - i);
                    if (i < 0) break;
                    int k = 1;
                    while (k < sig.Length && buf[i + k] == sig[k]) k++;
                    if (k == sig.Length) { hits.Add(pos + i); if (hits.Count >= max) return hits.ToArray(); }
                    i++;
                }
                carry = Math.Min(sig.Length - 1, len);
                Array.Copy(buf, len - carry, buf, 0, carry);
                pos += len - carry;
            }
        }
        return hits.ToArray();
    }

    static bool ReadSector(FileStream fs, long baseOffset, int ss, uint id, byte[] buf) {
        if (id >= 0xFFFFFFFA) return false;
        long p = baseOffset + ((long)id + 1) * ss;
        if (p + ss > fs.Length) return false;
        fs.Position = p;
        int r = 0;
        while (r < ss) { int n = fs.Read(buf, r, ss - r); if (n <= 0) return false; r += n; }
        return true;
    }

    // Size of the OLE compound file (MSI, MST, MSP) that starts at offset, or 0 if there is none.
    // The size comes from the highest sector the FAT uses. clsid = the root storage class.
    public static long CompoundFileSize(string path, long offset, out Guid clsid) {
        clsid = Guid.Empty;
        using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read)) {
            if (offset < 0 || offset + 512 > fs.Length) return 0;
            byte[] h = new byte[512];
            fs.Position = offset;
            if (fs.Read(h, 0, 512) != 512) return 0;
            if (BitConverter.ToUInt64(h, 0) != 0xE11AB1A1E011CFD0UL || BitConverter.ToUInt16(h, 28) != 0xFFFE) return 0;
            int major = BitConverter.ToUInt16(h, 26), shift = BitConverter.ToUInt16(h, 30);
            if (!((major == 3 && shift == 9) || (major == 4 && shift == 12))) return 0;
            int ss = 1 << shift, per = ss / 4;
            uint numFat = BitConverter.ToUInt32(h, 44), dirStart = BitConverter.ToUInt32(h, 48);
            uint difat = BitConverter.ToUInt32(h, 68), numDifat = BitConverter.ToUInt32(h, 72);
            if (numFat == 0 || numFat > (1u << 20)) return 0;

            List<uint> fat = new List<uint>();
            for (int i = 0; i < 109 && fat.Count < numFat; i++) fat.Add(BitConverter.ToUInt32(h, 76 + 4 * i));
            byte[] sec = new byte[ss];
            uint guard = 0;
            while (fat.Count < numFat && guard++ <= numDifat) {
                if (!ReadSector(fs, offset, ss, difat, sec)) return 0;
                for (int i = 0; i < per - 1 && fat.Count < numFat; i++) fat.Add(BitConverter.ToUInt32(sec, 4 * i));
                difat = BitConverter.ToUInt32(sec, ss - 4);
            }
            if (fat.Count < numFat) return 0;

            long last = -1;
            for (int f = 0; f < fat.Count; f++) {
                if (!ReadSector(fs, offset, ss, fat[f], sec)) return 0;
                for (int i = per - 1; i >= 0; i--) {
                    if (BitConverter.ToUInt32(sec, 4 * i) != 0xFFFFFFFF) { last = Math.Max(last, (long)f * per + i); break; }
                }
            }
            if (last < 0) return 0;
            long size = (last + 2) * ss;
            if (offset + size > fs.Length) {
                if (offset + size - fs.Length < ss) size = fs.Length - offset;   // last sector written short
                else return 0;
            }
            if (ReadSector(fs, offset, ss, dirStart, sec)) {
                byte[] g = new byte[16];
                Array.Copy(sec, 80, g, 0, 16);
                clsid = new Guid(g);
            }
            return size;
        }
    }

    // Size of the Microsoft cabinet that starts at offset, or 0 if the header is not valid
    public static long CabinetSize(string path, long offset) {
        using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read)) {
            if (offset < 0 || offset + 36 > fs.Length) return 0;
            byte[] h = new byte[36];
            fs.Position = offset;
            if (fs.Read(h, 0, 36) != 36) return 0;
            if (h[0] != 0x4D || h[1] != 0x53 || h[2] != 0x43 || h[3] != 0x46) return 0;
            if (BitConverter.ToUInt32(h, 4) != 0 || BitConverter.ToUInt32(h, 12) != 0 || BitConverter.ToUInt32(h, 20) != 0) return 0;
            if (h[24] != 3 || h[25] != 1) return 0;
            long cb = BitConverter.ToUInt32(h, 8);
            uint coffFiles = BitConverter.ToUInt32(h, 16);
            if (BitConverter.ToUInt16(h, 26) == 0 || BitConverter.ToUInt16(h, 28) == 0) return 0;
            if (cb < 36 || coffFiles >= cb || offset + cb > fs.Length) return 0;
            return cb;
        }
    }

    public static void CopyRange(string path, long offset, long length, string outPath) {
        using (FileStream src = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read))
        using (FileStream dst = File.Create(outPath)) {
            src.Position = offset;
            byte[] buf = new byte[1 << 20];
            while (length > 0) {
                int n = src.Read(buf, 0, (int)Math.Min(buf.Length, length));
                if (n <= 0) break;
                dst.Write(buf, 0, n);
                length -= n;
            }
        }
    }
}
"@
}

function Save-IconFromFile([string]$File, [string]$PngPath) {
    $h = New-Object IntPtr[] 1; $ids = New-Object uint32[] 1
    foreach ($size in 256, 128, 64, 48, 32) {
        $n = [IntunePackagerNative]::PrivateExtractIcons($File, 0, $size, $size, $h, $ids, 1, 0)
        if ($n -ge 1 -and $h[0] -ne [IntPtr]::Zero) {
            try {
                $bmp = [Drawing.Icon]::FromHandle($h[0]).ToBitmap()
                New-Item -ItemType Directory -Force (Split-Path $PngPath) | Out-Null
                $bmp.Save($PngPath, [Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
                return $true
            } finally { [void][IntunePackagerNative]::DestroyIcon($h[0]) }
        }
    }
    $false
}

# Saves the installer's icon as a PNG (for the Intune app logo). Returns $true on success.
function Export-InstallerIcon([string]$Path, [string]$PngPath, [string]$MsiIconName) {
    Initialize-Native
    if ($Path -notmatch '(?i)\.msi$') { return (Save-IconFromFile $Path $PngPath) }
    $bytes = [IntunePackagerNative]::ReadMsiIcon($Path, $MsiIconName)
    if (-not $bytes -and $MsiIconName) { $bytes = [IntunePackagerNative]::ReadMsiIcon($Path, $null) }
    if (-not $bytes -or $bytes.Length -lt 4) { return $false }
    $ext = if ($bytes[0] -eq 0x4D -and $bytes[1] -eq 0x5A) { '.exe' } else { '.ico' }
    $tmp = Join-Path $env:TEMP ("IntunePackager_icon_" + [guid]::NewGuid().ToString('N') + $ext)
    try { [IO.File]::WriteAllBytes($tmp, $bytes); Save-IconFromFile $tmp $PngPath } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}
#endregion

#region Extraction ---------------------------------------------------------------------------
# Expand-MsiFiles unpacks the files an MSI would install. Expand-EmbeddedMsi pulls MSIs out of an
# EXE wrapper. Both read the files directly: nothing from the installer is run.

# Root storage class of Windows Installer files
$script:CompoundKinds = @{
    '000c1084-0000-0000-c000-000000000046' = '.msi'   # also merge modules
    '000c1082-0000-0000-c000-000000000046' = '.mst'
    '000c1086-0000-0000-c000-000000000046' = '.msp'
}

# @{ Size; Ext } when an MSI, MST or MSP starts at Offset in the file, else $null
function Get-CompoundFileKind([string]$Path, [long]$Offset = 0) {
    $g = [guid]::Empty
    $size = [IntunePackagerNative]::CompoundFileSize($Path, $Offset, [ref]$g)
    $ext = $CompoundKinds[$g.ToString()]
    if ($size -gt 0 -and $ext) { @{ Size = $size; Ext = $ext } }
}

function Get-MsiRows($db, [string]$Query, [int]$Columns) {
    $rows = New-Object Collections.Generic.List[object]
    try { $view = Invoke-Com $db 'OpenView' 'InvokeMethod' @($Query) } catch { return , $rows.ToArray() }   # table not in this MSI
    try {
        Invoke-Com $view 'Execute' 'InvokeMethod' $null | Out-Null
        while ($rec = Invoke-Com $view 'Fetch' 'InvokeMethod' $null) {
            $row = New-Object string[] $Columns
            for ($c = 1; $c -le $Columns; $c++) { $row[$c - 1] = Invoke-Com $rec 'StringData' 'GetProperty' @($c) }
            $rows.Add($row)
            [void][Runtime.InteropServices.Marshal]::ReleaseComObject($rec)
        }
        Invoke-Com $view 'Close' 'InvokeMethod' $null | Out-Null
    } finally { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($view) }
    , $rows.ToArray()
}

function ConvertTo-SafePathPart([string]$s) {
    $s = ($s -replace '[\\/:*?"<>|\x00-\x1F]', '_').Trim().TrimEnd('.')
    if (-not $s) { '_' } else { $s }
}

# Path of an MSI directory relative to the install root, built from the Directory table.
# DefaultDir is "target[:source]" and each name may be "short|long".
function Resolve-MsiDirectory([string]$Id, $Rows, $Cache, [bool]$Source) {
    $key = "$Source|$Id"
    if ($Cache.ContainsKey($key)) { return $Cache[$key] }
    $parts = New-Object Collections.Generic.List[string]
    $cur = $Id; $seen = @{}
    while ($cur -and $Rows.ContainsKey($cur) -and -not $seen.ContainsKey($cur)) {
        $seen[$cur] = 1
        $row = $Rows[$cur]
        if (-not $row[1] -or $row[1] -eq $cur) { break }   # a root such as TARGETDIR
        $dd = $row[2] -split ':'
        $name = (($(if ($Source -and $dd.Count -gt 1) { $dd[1] } else { $dd[0] })) -split '\|')[-1]
        if ($name -ne '.') { $parts.Insert(0, (ConvertTo-SafePathPart $name)) }
        $cur = $row[1]
    }
    $p = $parts -join '\'
    $Cache[$key] = $p
    $p
}

# A path that does not exist yet: "name.ext", else "name (2).ext", "name (3).ext"...
function Get-FreePath([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $Path }
    $dir = Split-Path $Path; $base = [IO.Path]::GetFileNameWithoutExtension($Path); $ext = [IO.Path]::GetExtension($Path)
    for ($n = 2; ; $n++) { $p = Join-Path $dir "$base ($n)$ext"; if (-not (Test-Path -LiteralPath $p)) { return $p } }
}

function Expand-Cabinet([string]$Cab, [string]$OutDir) {
    [void][IO.Directory]::CreateDirectory($OutDir)
    [void](Invoke-NativeCapture (Join-Path $env:SystemRoot 'System32\expand.exe') @($Cab, '-F:*', $OutDir) 1800)
}

function New-ExtractTemp { $t = Join-Path $env:TEMP ('IntunePackager\extract_' + [guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($t); $t }

# Unpacks the files of an MSI into Dest, laid out by its Directory table (like an administrative
# install, but without running msiexec or any custom action).
function Expand-MsiFiles([string]$MsiPath, [string]$Dest) {
    Initialize-Native
    $msi  = (Get-Item -LiteralPath $MsiPath).FullName
    $srcDir = Split-Path $msi
    $Dest = [IO.Path]::GetFullPath($Dest).TrimEnd('\')
    [void][IO.Directory]::CreateDirectory($Dest)

    $installer = New-Object -ComObject WindowsInstaller.Installer
    $db = Invoke-Com $installer 'OpenDatabase' 'InvokeMethod' @([string]$msi, 0)
    try {
        $dirs  = Get-MsiRows $db 'SELECT `Directory`, `Directory_Parent`, `DefaultDir` FROM `Directory`' 3
        $comps = Get-MsiRows $db 'SELECT `Component`, `Directory_` FROM `Component`' 2
        $files = Get-MsiRows $db 'SELECT `File`, `Component_`, `FileName` FROM `File`' 3
        $media = Get-MsiRows $db 'SELECT `DiskId`, `Cabinet` FROM `Media`' 2
    } finally {
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($db)
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($installer)
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()
    }

    $dirRows = @{}; foreach ($d in $dirs) { $dirRows[$d[0]] = $d }
    $compDir = @{}; foreach ($c in $comps) { $compDir[$c[0]] = $c[1] }
    $cache = @{}
    $notes = New-Object Collections.Generic.List[string]
    $missing = New-Object Collections.Generic.List[string]
    $done = 0; $cabs = 0
    $tmp = New-ExtractTemp
    $cabOut = Join-Path $tmp 'files'
    try {
        foreach ($m in $media) {
            $cab = $m[1]
            if (-not $cab) { continue }
            if ($cab.StartsWith('#')) {
                $cabFile = Join-Path $tmp "media_$($m[0]).cab"
                if (-not [IntunePackagerNative]::ExtractMsiStream($msi, $cab.Substring(1), $cabFile)) { $notes.Add("The embedded cabinet $cab could not be read."); continue }
            } else {
                $cabFile = Join-Path $srcDir $cab
                if (-not (Test-Path -LiteralPath $cabFile)) { $notes.Add("The external cabinet $cab is not next to the MSI, so its files were skipped."); continue }
            }
            Expand-Cabinet $cabFile $cabOut
            $cabs++
        }

        foreach ($f in $files) {
            $names = @($f[2] -split '\|')
            $name = ConvertTo-SafePathPart $names[-1]
            $rel = Resolve-MsiDirectory $compDir[$f[1]] $dirRows $cache $false
            $dir = if ($rel) { Join-Path $Dest $rel } else { $Dest }
            $from = Join-Path $cabOut $f[0]
            if (-not [IO.File]::Exists($from)) {
                # Uncompressed file: it sits in a source tree next to the MSI
                $srel = Resolve-MsiDirectory $compDir[$f[1]] $dirRows $cache $true
                $from = $null
                foreach ($n in ($names | Select-Object -Unique)) {
                    $p = Join-Path (Join-Path $srcDir $srel) (ConvertTo-SafePathPart $n)
                    if ([IO.File]::Exists($p)) { $from = $p; break }
                }
                if (-not $from) { $missing.Add($names[-1]); continue }
            }
            $target = Get-FreePath (Join-Path $dir $name)
            if (-not ([IO.Path]::GetFullPath($target)).StartsWith($Dest + '\', [StringComparison]::OrdinalIgnoreCase)) { $missing.Add($names[-1]); continue }
            [void][IO.Directory]::CreateDirectory($dir)
            if ($from.StartsWith($cabOut, [StringComparison]::OrdinalIgnoreCase)) { [IO.File]::Move($from, $target) } else { [IO.File]::Copy($from, $target) }
            $done++
        }
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

    if (-not $files.Count) { $notes.Add('This MSI has no File table, so there is nothing to extract.') }
    elseif ($missing.Count -and -not $cabs) { $notes.Add('No cabinet was found. MSIs cached in C:\Windows\Installer have their files stripped, so use the original MSI.') }
    @{ Dest = $Dest; Extracted = $done; Missing = $missing.Count; MissingNames = @($missing | Select-Object -First 5); Cabinets = $cabs; Notes = $notes.ToArray() }
}

# Describes an extracted MSI / MST / MSP for the log and the GUI
function Get-PackageEntry([string]$Path) {
    $e = [pscustomobject]@{ Path = $Path; Kind = [IO.Path]::GetExtension($Path).TrimStart('.').ToUpper(); Name = $null; Version = $null; ProductCode = $null }
    if ($e.Kind -eq 'MSI') {
        try { $i = Get-MsiInfo $Path; $e.Name = $i.Name; $e.Version = $i.Version; $e.ProductCode = $i.ProductCode } catch { }
    }
    $e
}

# Moves an extracted file into Dest under a readable name, unless an identical one is already there
function Add-ExtractedPackage([string]$File, [string]$Ext, [string]$Name, [string]$Dest, $Found, $Hashes) {
    $hash = (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash
    if ($Hashes.ContainsKey($hash)) { Remove-Item -LiteralPath $File -Force; return }
    $Hashes[$hash] = 1
    if (-not $Name -and $Ext -eq '.msi') {
        try { $i = Get-MsiInfo $File; if ($i.Name) { $Name = (Get-SafeName $i.Name) + $(if ($i.Version) { '_' + (Get-SafeName $i.Version) }) } } catch { }
    }
    if (-not $Name) { $Name = 'embedded' }
    $target = Get-FreePath (Join-Path $Dest ((ConvertTo-SafePathPart $Name) + $Ext))
    Move-Item -LiteralPath $File -Destination $target
    $Found.Add((Get-PackageEntry $target))
}

# Burn bundles keep payloads in cabinets under short names (a0, a1...). The manifest maps them to
# the real file names.
function Get-BurnPayloadNames([string]$Folder) {
    $map = @{}
    foreach ($f in Get-ChildItem -LiteralPath $Folder -Recurse -File | Where-Object { $_.Length -lt 20MB }) {
        $head = [IO.File]::ReadAllText($f.FullName)
        if ($head.IndexOf('<BurnManifest', [StringComparison]::Ordinal) -lt 0) { continue }
        try {
            $x = [xml]$head
            foreach ($p in $x.SelectNodes("//*[local-name()='Payload']")) {
                $sp = $p.GetAttribute('SourcePath'); $fp = $p.GetAttribute('FilePath')
                if ($sp -and $fp) { $map[$sp] = Split-Path $fp -Leaf }
            }
        } catch { }
    }
    $map
}

function Get-7Zip {
    foreach ($p in "$env:ProgramFiles\7-Zip\7z.exe", "${env:ProgramFiles(x86)}\7-Zip\7z.exe") { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
}

# Pulls MSI / MST / MSP files out of an EXE installer into Dest without running it:
#  1. MSIs stored as-is in the EXE (InstallShield, Advanced Installer and most wrappers)
#  2. MSIs inside cabinets in the EXE (WiX Burn bundles), named from the Burn manifest
#  3. if neither finds anything and 7-Zip is installed, whatever 7-Zip can unpack
function Expand-EmbeddedMsi([string]$ExePath, [string]$Dest) {
    Initialize-Native
    $exe  = (Get-Item -LiteralPath $ExePath).FullName
    $Dest = [IO.Path]::GetFullPath($Dest).TrimEnd('\')
    [void][IO.Directory]::CreateDirectory($Dest)
    $found  = New-Object Collections.Generic.List[object]
    $hashes = @{}
    $notes  = New-Object Collections.Generic.List[string]
    $ranges = New-Object Collections.Generic.List[object]
    $inRange = { param($o) foreach ($r in $ranges) { if ($o -ge $r[0] -and $o -lt $r[1]) { return $true } }; $false }
    $method = 'Read from the EXE'
    $tmp = New-ExtractTemp
    try {
        $ole = [byte[]](0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1)
        foreach ($off in [IntunePackagerNative]::FindSignature($exe, $ole, 1, 64)) {
            if (& $inRange $off) { continue }
            $k = Get-CompoundFileKind $exe $off
            if (-not $k) { continue }
            $ranges.Add(@($off, ($off + $k.Size)))
            $part = Join-Path $tmp "ole_$off$($k.Ext)"
            [IntunePackagerNative]::CopyRange($exe, $off, $k.Size, $part)
            Add-ExtractedPackage $part $k.Ext $null $Dest $found $hashes
        }

        # Cabinets inside the MSIs found above are skipped: those hold the app's files, not MSIs
        $mscf = [byte[]](0x4D, 0x53, 0x43, 0x46, 0, 0, 0, 0)
        $cabDirs = @()
        foreach ($off in [IntunePackagerNative]::FindSignature($exe, $mscf, 1, 64)) {
            if (& $inRange $off) { continue }
            $size = [IntunePackagerNative]::CabinetSize($exe, $off)
            if ($size -le 0) { continue }
            $ranges.Add(@($off, ($off + $size)))
            $cab = Join-Path $tmp "cab_$off.cab"
            [IntunePackagerNative]::CopyRange($exe, $off, $size, $cab)
            $out = Join-Path $tmp "cab_$off"
            Expand-Cabinet $cab $out
            $cabDirs += $out
        }
        if ($cabDirs) {
            $names = @{}
            foreach ($d in $cabDirs) { $n = Get-BurnPayloadNames $d; foreach ($k in $n.Keys) { $names[$k] = $n[$k] } }
            foreach ($f in ($cabDirs | ForEach-Object { Get-ChildItem -LiteralPath $_ -Recurse -File })) {
                $real = $names[$f.Name]
                $k = Get-CompoundFileKind $f.FullName 0
                if ($k) {
                    $nm = if ($real) { [IO.Path]::GetFileNameWithoutExtension($real) } else { $null }
                    Add-ExtractedPackage $f.FullName $k.Ext $nm $Dest $found $hashes
                } elseif ($real -match '(?i)\.cab$') {
                    # External cabinet of a Burn MSI package: it must sit next to the MSI
                    Copy-Item -LiteralPath $f.FullName -Destination (Get-FreePath (Join-Path $Dest (ConvertTo-SafePathPart $real)))
                    $notes.Add("Copied $real next to the MSI: the MSI needs it. Tick 'Package whole source folder' when you package it.")
                }
            }
        }

        if (-not $found.Count) {
            $7z = Get-7Zip
            if ($7z) {
                $method = 'Unpacked with 7-Zip'
                $out = Join-Path $tmp '7z'
                [void](Invoke-NativeCapture $7z @('x', '-y', "-o$out", $exe) 1800)
                if (Test-Path -LiteralPath $out) {
                    foreach ($f in Get-ChildItem -LiteralPath $out -Recurse -File) {
                        $k = Get-CompoundFileKind $f.FullName 0
                        if ($k) { Add-ExtractedPackage $f.FullName $k.Ext $f.BaseName $Dest $found $hashes }
                    }
                }
            }
        }
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    @{ Dest = $Dest; Packages = $found.ToArray(); Notes = $notes.ToArray(); Method = $method }
}

# Arguments that make the vendor EXE extract its own MSI, for installers whose payload is
# compressed or encrypted. These run the installer, so the GUI asks first.
function Get-VendorExtractArgs($info, [string]$Dest) {
    switch ($info.FrameworkId) {
        'AdvInst' { "/extract `"$Dest`"" }
        'Burn'    { "/layout `"$Dest`" /quiet" }
    }
}

function Invoke-VendorExtract([string]$ExePath, [string]$Arguments, [string]$Dest) {
    Initialize-Native
    [void][IO.Directory]::CreateDirectory($Dest)
    $p = Start-Process -FilePath $ExePath -ArgumentList $Arguments -PassThru
    $null = $p.Handle
    if (-not $p.WaitForExit(1800 * 1000)) { try { $p.Kill() } catch { } }
    $found = New-Object Collections.Generic.List[object]
    foreach ($f in Get-ChildItem -LiteralPath $Dest -Recurse -File -ErrorAction SilentlyContinue) {
        if (Get-CompoundFileKind $f.FullName 0) { $found.Add((Get-PackageEntry $f.FullName)) }
    }
    @{ Dest = $Dest; Packages = $found.ToArray(); Notes = @(); Method = "Ran the EXE with $Arguments (exit code $($p.ExitCode))" }
}
#endregion

#region Upload script (IntuneWin32App module) ------------------------------------------------
function New-UploadScript($s) {
    $q = { param($v) ConvertTo-PsLiteral ([string]$v) }
    $detect = switch ($s.DetectKind) {
        'MSI' { "New-IntuneWin32AppDetectionRuleMSI -ProductCode $(& $q $s.ProductCode) -ProductVersionOperator 'greaterThanOrEqual' -ProductVersion $(& $q $s.Version)" }
        'Registry' { "New-IntuneWin32AppDetectionRuleRegistry -VersionComparison -KeyPath $(& $q $s.RegKeyPath) -ValueName 'DisplayVersion' -VersionComparisonOperator 'greaterThanOrEqual' -VersionComparisonValue $(& $q $s.Version) -Check32BitOn64System `$$([bool]$s.RegIs32)" }
        default { "New-IntuneWin32AppDetectionRuleScript -ScriptFile (Join-Path `$PSScriptRoot $(& $q $s.DetectScriptFile)) -EnforceSignatureCheck `$false -RunAs32Bit `$false" }
    }
    $arch = if ($s.Arch -eq 'x64') { 'x64' } else { 'All' }
    $icon = if ($s.IconFile) { "`$Icon = New-IntuneWin32AppIcon -FilePath (Join-Path `$PSScriptRoot $(& $q $s.IconFile))" } else { '$Icon = $null' }
    $exp  = if ($s.Behavior -eq 'User') { 'user' } else { 'system' }
@"
<#
    Uploads $($s.Name -replace '[^\x20-\x7E]', '?') $($s.Version) to Intune as a Win32 app.

    Needs the community IntuneWin32App module (github.com/MSEndpointMgr/IntuneWin32App):
        Install-Module IntuneWin32App -Scope CurrentUser

    Fill in your tenant and app registration below. Parameter names can change between
    module versions: if a cmdlet complains, check Get-Help <cmdlet> -Full.
#>
#Requires -Modules IntuneWin32App
`$ErrorActionPreference = 'Stop'

`$TenantID = 'contoso.onmicrosoft.com'                 # <-- your tenant
`$ClientID = '00000000-0000-0000-0000-000000000000'    # <-- app registration with DeviceManagementApps.ReadWrite.All
Connect-MSIntuneGraph -TenantID `$TenantID -ClientID `$ClientID -Interactive

`$IntuneWinFile = Join-Path `$PSScriptRoot $(& $q $s.IntuneWinFile)
`$DetectionRule = $detect
`$Requirement   = New-IntuneWin32AppRequirementRule -Architecture '$arch' -MinimumSupportedWindowsRelease 'W10_1607'
$icon

`$params = @{
    FilePath             = `$IntuneWinFile
    DisplayName          = $(& $q $s.Name)
    Description          = $(& $q $s.Description)
    Publisher            = $(& $q $s.Publisher)
    AppVersion           = $(& $q $s.Version)
    InstallExperience    = '$exp'
    RestartBehavior      = 'basedOnReturnCode'
    DetectionRule        = `$DetectionRule
    RequirementRule      = `$Requirement
    InstallCommandLine   = $(& $q $s.InstallCmd)
    UninstallCommandLine = $(& $q $s.UninstallCmd)
}
if (`$Icon) { `$params.Icon = `$Icon }

Add-IntuneWin32App @params -Verbose
"@
}
#endregion

#region Background analysis entry point -----------------------------------------------------
# Runs in a separate runspace so the window stays responsive. Returns plain data only.
function Invoke-InstallerAnalysis([string]$Path, [string]$Root, [bool]$UseWinget) {
    $r = @{ Log = New-Object Collections.Generic.List[string] }
    $info = Get-InstallerInfo $Path
    $r.Info = $info
    if ($info.Type -eq 'EXE') { $r.Registry = Find-BestInstalledMatch $info }

    try {
        $png = Join-Path $env:TEMP ('IntunePackager\icon_' + [guid]::NewGuid().ToString('N') + '.png')
        if (Export-InstallerIcon $Path $png $info.IconName) { $r.IconPath = $png } else { $r.Log.Add('No icon found in the installer.') }
    } catch { $r.Log.Add("Icon extraction failed: $($_.Exception.Message)") }

    if ($UseWinget) {
        try {
            $sha = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
            $w = Find-WingetPackage $info $sha
            if ($w) {
                $r.Winget = $w
                $r.Log.Add("winget: $($w.Id) $($w.Version) ($(if ($w.ExactMatch) { 'exact installer match' } else { 'same product' })), type '$($w.InstallerType)', silent '$($w.Silent)'")
                # Fill in the framework when the file scan could not identify it
                $map = @{ inno = 'Inno'; nullsoft = 'NSIS'; burn = 'Burn'; wix = 'MSI'; msi = 'MSI' }
                if ($info.Type -eq 'EXE' -and $info.FrameworkId -in 'Unknown', '7zSfx' -and $map[[string]$w.InstallerType] -and $map[[string]$w.InstallerType] -ne 'MSI') {
                    $info.FrameworkId = $map[[string]$w.InstallerType]
                    $info.Framework = "$($Frameworks | Where-Object Id -eq $info.FrameworkId | ForEach-Object Name) (from winget)"
                }
                if ($w.Scope -eq 'user' -and $info.Type -eq 'EXE') { $info.PerUser = $true }
                if ($info.FrameworkId -ne 'Omaha') { $r.WingetKey = Get-WingetRegistryKey $w $info }
            } else { $r.Log.Add('winget: no matching package found.') }
        } catch { $r.Log.Add("winget lookup failed: $($_.Exception.Message)") }
    }

    try { $r.Profile = Find-AppProfile $Root $info } catch { }
    $r
}
#endregion
