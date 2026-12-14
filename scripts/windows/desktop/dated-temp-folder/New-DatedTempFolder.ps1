#Requires -Version 5.1
<#
.SYNOPSIS
    Legt einen Tagesordner JJJJ\MM\TT unter C:\Temp (oder -Basis) an, falls noch nicht vorhanden, und oeffnet ihn im Explorer.

.DESCRIPTION
    Gedacht als Kurzbefehl: nt.cmd im selben Ordner ruft dieses Skript auf. Liegen beide Dateien in
    einem Ordner im PATH (z. B. %LOCALAPPDATA%\Microsoft\WindowsApps), genuegt Win+R -> nt.

.PARAMETER Basis
    Wurzel der Tagesordner. Standard: C:\Temp.

.PARAMETER NoExplorer
    Ordner nur anlegen, nicht im Explorer oeffnen.

.OUTPUTS
    [System.IO.DirectoryInfo] des Tagesordners.

.EXAMPLE
    .\New-DatedTempFolder.ps1

    Legt z. B. C:\Temp\2026\12\14 an und oeffnet ihn.

.EXAMPLE
    Set-Location (.\New-DatedTempFolder.ps1 -NoExplorer)

.NOTES
    Version: 1.0.0
    Aus dem Internet geladene Dateien traegt Windows als blockiert ein; unter der Ausfuehrungsrichtlinie
    RemoteSigned dann vorher: Unblock-File .\New-DatedTempFolder.ps1
#>
[CmdletBinding()]
[OutputType([System.IO.DirectoryInfo])]
param(
    [ValidateNotNullOrEmpty()]
    [string]$Basis = 'C:\Temp',

    [switch]$NoExplorer
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$ziel = $null
try {
    $jetzt = Get-Date
    $ci    = [System.Globalization.CultureInfo]::InvariantCulture
    $ziel  = Join-Path $Basis (Join-Path $jetzt.ToString('yyyy', $ci) (Join-Path $jetzt.ToString('MM', $ci) $jetzt.ToString('dd', $ci)))

    # -Force: kein Fehler, wenn der Ordner schon existiert
    $ordner = New-Item -ItemType Directory -Path $ziel -Force
    if (-not $NoExplorer) { Invoke-Item -LiteralPath $ordner.FullName }
    $ordner
}
catch {
    Write-Host "Fehler beim Anlegen/Oeffnen von '$ziel': $($_.Exception.Message)" -ForegroundColor Red
    # Fenster offen halten, wenn das Skript ueber nt.cmd (Win+R) gestartet wurde
    Read-Host 'ENTER zum Schliessen' | Out-Null
    exit 1
}
