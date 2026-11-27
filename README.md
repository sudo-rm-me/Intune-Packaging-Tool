# Intune Packager

A lightweight Windows GUI that turns `.exe` and `.msi` installers into `.intunewin` packages and works out the Intune Win32 app settings for you. It's PowerShell + WPF with nothing to install, or a single `.exe` you can build.

## How it works

Intune can't deploy a raw `.exe` or `.msi`. The installer has to be wrapped in a `.intunewin` package, and you have to tell Intune how to install it silently, how to uninstall it, and how to check that it's installed. Working those out is the slow part. This tool works them out for you.

**1. You drop in an installer.** The tool reads it like a file and never runs it. It finds out:
- **Who made it and what version it is**, from the file's built-in details.
- **What built the installer** (Inno Setup, NSIS, InstallShield, WiX and so on). Each of these has its own standard "install silently" switches.
- **Whether it's signed**.
- **Whether the same app is already installed on your PC.** If it is, the Windows Uninstall registry gives a real uninstall command and a way to detect the app.
- **What winget says.** Microsoft's public winget catalog often lists the right silent switches for an app. If your file's fingerprint (SHA256 hash) matches the catalog's, those switches are known to be correct.

**2. It fills in the Intune settings.** Every field the Intune portal asks for gets filled in: name, install and uninstall commands, System or User install, return codes, requirements and a detection rule. For the install command it picks the most trustworthy source: **winget first, then built-in rules for known products (Chrome, Adobe, NVIDIA and others), then the installer type's standard switches**.

It also gives a **confidence score**. The score is higher when it has strong evidence, like an MSI or an exact winget match. It drops when something is a guess, like an unknown installer type, a missing uninstall command, an online-only installer, or an uninstall path with a version number that breaks after an update.

**3. You check it and click "Create .intunewin".** The tool runs Microsoft's own packaging tool (`IntuneWinAppUtil.exe`). It also writes:
- a **detection script** that checks whether the app is installed,
- an **upload script** that creates the app in Intune with all these settings,
- the app's **icon**,
- a **profile** that remembers your edits. When you drop in the next version of the same app, your custom settings come back automatically.

**Extras:**
- **Extract MSI:** many `.exe` installers are just a wrapper around an `.msi`. The tool can pull the `.msi` out, and MSIs are much easier to deploy.
- **Extract files:** unpacks what an MSI would install, without installing it.

## Run it

- **Script:** double-click **`Intune Packager.cmd`**, or drag an installer onto it.
- **Single `.exe`:** run `build\Build-Exe.ps1` once to get `dist\IntunePackager.exe` (see [Build the .exe](#build-the-exe)).

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File .\IntunePackager.ps1
```

## Use it

1. **Drop** an `.exe` or `.msi` onto the window (or click the drop zone to browse). The analysis runs in the background, so the window stays responsive. It:
   - reads the installer's metadata and works out its framework
   - checks the digital signature
   - matches the app against apps already installed on this PC
   - pulls out the icon
   - looks the app up on winget
2. Review the **Intune settings**. Every field can be edited and has a **Copy** button:
   - name, publisher, version and description
   - install and uninstall commands
   - install behavior (System/User)
   - restart behavior and return codes
   - requirements (architecture, minimum OS)
   - detection rule
3. **Create .intunewin** runs Microsoft's `IntuneWinAppUtil.exe`. Next to the package it writes:
   - `Detect_<App>.ps1`: a custom detection script
   - `Upload-<App>.ps1`: a ready-made upload script (see below)
   - `icon.png`: the app logo, extracted from the installer

   It also saves a **profile** of your settings for this app.

Other buttons:
- **Find installed app**: pick an app from this PC's Uninstall registry to use its exact uninstall command and registry key.
- **Extract MSI** (for an `.exe`): pulls the MSI out of the EXE wrapper so you can package the MSI instead (see [Extracting](#extracting)).
- **Extract files** (for an `.msi`): unpacks the files the MSI would install into a folder, without installing it.
- **Detection script**: writes `Detect_<App>.ps1` without packaging.
- **Upload script**: writes `Upload-<App>.ps1` without packaging.
- **Save profile**: saves a profile without packaging.
- **Copy all settings**: copies every field to the clipboard as text.

### Silent switches from winget

With **Look up silent switches on winget** ticked (the default), the tool searches Microsoft's community repository ([microsoft/winget-pkgs](https://github.com/microsoft/winget-pkgs)) for the app and reads its manifest:

- **Exact match:** each manifest lists the SHA256 hash of every installer, so if your file is identical, the switches are known to be right for that file.
- **Otherwise:** the tool uses the switches for the same product and tells you to verify them.
- **Detection:** many manifests also give the app's Uninstall registry key, so you get a registry detection rule even when the app isn't installed on this PC.

This needs `winget` (built into Windows 10/11) and internet access. Only the app's name is sent, to winget's search and to GitHub.

### Extracting

Both extract buttons write into the output folder (`Extracted MSI` or `Extracted files`) and read the installer as data. Nothing from it runs, unless you agree to the last-resort step below.

**Extract MSI** looks inside the EXE for:
1. **MSIs stored as-is**, as InstallShield, Advanced Installer and most other wrappers do. Any `.mst` transforms and `.msp` patches are pulled out too.
2. **MSIs inside cabinets**, as WiX Burn bundles do. The bundle's manifest gives each MSI its real file name, and external `.cab` files the MSI needs are copied next to it.
3. **Anything 7-Zip can unpack**, if [7-Zip](https://www.7-zip.org/) is installed and the first two steps found nothing.

If that finds nothing and the EXE is an Advanced Installer (`/extract`) or Burn (`/layout`) installer, the tool offers to run the EXE in its extract-only mode. It asks first, because this starts the vendor's EXE on your PC. When an MSI is found, the tool offers to load it straight away.

**Extract files** reads the MSI's Directory, Component and File tables and unpacks its cabinets, embedded or next to the MSI. The files land in the folder layout the MSI would install. It's like `msiexec /a`, but no custom actions run. MSIs cached in `C:\Windows\Installer` have their files stripped, so use the original MSI.

### Profiles

Profiles live in `profiles\<App>.json`. When you drop a newer installer of the same app (matched by MSI UpgradeCode or by name), your saved commands, behavior, return codes and requirements are loaded back. The old file name, version and MSI product code are replaced with the new ones. So custom switches, transforms (`TRANSFORMS="corp.mst"`) and the "package whole folder" choice carry over to each update.

### Upload script

`Upload-<App>.ps1` uses the community [IntuneWin32App module](https://github.com/MSEndpointMgr/IntuneWin32App) to create the app in Intune with:
- every setting from the window
- the detection rule (MSI, registry or script)
- the requirement rule
- the icon

To use it:
1. Install the module: `Install-Module IntuneWin32App -Scope CurrentUser`
2. Fill in your tenant ID and app registration client ID at the top of the script.
3. Run it.

## What it detects

### Install commands

Priority, highest first:
1. **winget manifest** switches
2. **product rules**
3. **installer-framework** defaults

| Installer | Silent install | Uninstall |
|---|---|---|
| MSI | `msiexec /i "x.msi" /qn /norestart` (adds `ALLUSERS=1` if unset) | `msiexec /x {ProductCode} /qn /norestart` |
| Inno Setup | `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /NOCANCEL /CLOSEAPPLICATIONS` | `unins000.exe /VERYSILENT /SUPPRESSMSGBOXES /NORESTART` |
| NSIS | `/S` | `uninstall.exe /S` |
| InstallShield | `/s /v"/qn /norestart"` | MSI product code, or a response file for InstallScript |
| WiX Burn | `/quiet /norestart` | same exe `/uninstall /quiet /norestart` |
| Advanced Installer | `/exenoui /qn /norestart` | `/x /exenoui /qn /norestart` |
| Qt Installer Framework | `install --root ... --accept-licenses --confirm-command` | `maintenancetool.exe purge --confirm-command` |
| install4j | `-q` | `uninstall.exe -q` |
| Squirrel | `--silent` (per-user) | `Update.exe --uninstall -s` |
| InstallAware, Setup Factory, Wise, 7-Zip SFX | best-guess switches | from the registry |

Product rules cover NVIDIA, Mozilla, Adobe Acrobat/Reader, Google Chrome, new Teams (`teamsbootstrapper`), the Visual Studio bootstrapper and the Office Deployment Tool. To add more, edit `$VendorRules` in `src\Core.ps1`.

For a 7-Zip SFX, the tool reads the SFX config and shows which program runs after extraction. It also flags EXEs that contain an embedded MSI.

### Uninstall commands

If the app is installed on this PC, the tool turns its registry uninstall string into a silent command:

- MSI products become `msiexec /x {GUID} /qn /norestart`.
- Inno `unins000.exe` gets `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART`. The registry's own quiet uninstall string only uses `/SILENT`, which still shows progress.
- NVIDIA `NVI2.DLL,UninstallPackage` gets `-silent`.
- Burn bundles in Package Cache get `/uninstall /quiet /norestart`.
- Chromium (Chrome, Edge, WebView2) gets `--force-uninstall`, with a warning that the path contains a version number.
- Squirrel `Update.exe`, the Visual Studio installer, rustup and winget each get their own switches.
- For anything else, the tool inspects the uninstaller EXE itself to work out its framework. It keeps switches that are already silent, and falls back to the vendor's quiet uninstall string.

## Build the .exe

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\build\Build-Exe.ps1
```

This produces `dist\IntunePackager.exe`, a console-less executable of about 120 KB with `src\Core.ps1` embedded in it. If the [ps2exe](https://github.com/MScholtes/PS2EXE) module is missing, the build installs it for the current user. Like the script, the `.exe` keeps `bin\`, `profiles\` and `settings.json` next to itself.

## Tests

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1
```

The tests have no dependencies. They cover:
- uninstall-string conversion
- install commands
- winget table and manifest parsing
- profiles
- the generated detection and upload scripts, including running the detection script against a temporary registry key
- icon extraction and MSI reading
- MSI file extraction and pulling MSIs out of EXEs, using a small MSI and fake EXE wrappers the tests build themselves

Add `-Offline` to skip the live winget test.

## Layout

| Path | What |
|---|---|
| `IntunePackager.ps1` | The window (WPF) |
| `src\Core.ps1` | All logic. It has no UI code, so the window, the background analysis, the tests and the `.exe` build all load it |
| `tests\Run-Tests.ps1` | Test suite |
| `build\Build-Exe.ps1` | Single-file `.exe` build |
| `Intune Packager.cmd` | Launcher |

## Notes

- **Prep tool:** on first use, the tool offers to download `IntuneWinAppUtil.exe` from [microsoft/Microsoft-Win32-Content-Prep-Tool](https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool) into `bin\`. It keeps the file only if it has a valid Microsoft Authenticode signature. **Change prep tool...** lets you use a copy you already have.
- **Output folder:** defaults to `Downloads\<App>_<Version>`, using your real Downloads folder even if you have moved it. If you browse to another folder, its parent becomes the new default and is saved in `settings.json`.
- **Clean packaging:** by default, only the installer is copied into a temporary staging folder. Tick **Package whole source folder** if the installer needs side files.
- **Testing:** always test the install command as SYSTEM on a clean VM (for example `psexec -s -i cmd`).
