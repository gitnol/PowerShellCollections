@echo off
rem Kurzbefehl "nt" (z. B. per Win+R): legt C:\Temp\JJJJ\MM\TT an und oeffnet den Ordner.
rem Startet New-DatedTempFolder.ps1 aus demselben Ordner, bevorzugt mit PowerShell 7 (pwsh).
where pwsh >nul 2>&1
if %errorlevel%==0 (
    pwsh -NoProfile -NoLogo -File "%~dp0New-DatedTempFolder.ps1" %*
) else (
    powershell.exe -NoProfile -NoLogo -ExecutionPolicy RemoteSigned -File "%~dp0New-DatedTempFolder.ps1" %*
)
exit /b %errorlevel%
