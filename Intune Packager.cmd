@echo off
rem Launches Intune Packager. You can also drag an .exe/.msi onto this file.
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0IntunePackager.ps1" %1
