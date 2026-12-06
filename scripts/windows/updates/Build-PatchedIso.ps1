#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Integriert ein kumulatives Update (.msu) in alle Indizes der install.wim einer Windows-Server-ISO
    und baut daraus eine neue bootfaehige ISO (BIOS + UEFI).

.PARAMETER IsoPath
    Quell-ISO (wird nur gelesen, nie veraendert).

.PARAMETER MsuPath
    Zu integrierende .msu-Datei.

.PARAMETER OutIso
    Ziel-ISO. Standard: neben der Quell-ISO, mit Suffix _patched_<KB>. Darf nicht der Quell-ISO
    entsprechen und nicht bereits existieren.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$IsoPath,

    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$MsuPath,

    [string]$WorkDir = 'C:\ISOBuild',
    [string]$OutIso,
    [string]$Oscdimg = "${env:ProgramFiles(x86)}\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe"
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $Oscdimg -PathType Leaf)) { throw "oscdimg.exe nicht gefunden: $Oscdimg" }

# --- Pfade aufloesen und Ausgabe-Ziel absichern -------------------------------------------------
$isoFull = (Resolve-Path -LiteralPath $IsoPath).ProviderPath
$workFull = [IO.Path]::GetFullPath($WorkDir)

if ([string]::IsNullOrWhiteSpace($OutIso)) {
    $kb = [regex]::Match((Split-Path -Path $MsuPath -Leaf), '(?i)kb\d+').Value.ToUpper()
    if (-not $kb) { $kb = 'update' }
    $baseName = [IO.Path]::GetFileNameWithoutExtension($isoFull)
    $OutIso = Join-Path (Split-Path -Path $isoFull -Parent) ("{0}_patched_{1}.iso" -f $baseName, $kb)
}
$outFull = [IO.Path]::GetFullPath($OutIso)

if ($outFull -ieq $isoFull) {
    throw "OutIso darf nicht der Quell-ISO entsprechen (wuerde das Original ueberschreiben): $outFull"
}
if (Test-Path -LiteralPath $outFull) {
    throw "Ziel-ISO existiert bereits, bitte anderen Namen waehlen oder Datei entfernen: $outFull"
}
if ($outFull.StartsWith($workFull.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw "OutIso darf nicht im Arbeitsordner liegen ($workFull), sonst landet sie im ISO-Inhalt."
}

$isoDir = Join-Path $workFull 'iso'
$mntDir = Join-Path $workFull 'mnt'
foreach ($d in $isoDir, $mntDir) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
if (Get-ChildItem -LiteralPath $isoDir -Force) { throw "$isoDir ist nicht leer." }
if (Get-ChildItem -LiteralPath $mntDir -Force) { throw "$mntDir ist nicht leer (verwaister Mount? Get-WindowsImage -Mounted pruefen)." }

# --- 1) ISO-Inhalt kopieren ----------------------------------------------------------------------
$img = Mount-DiskImage -ImagePath $isoFull -PassThru
try {
    $drv = ($img | Get-Volume).DriveLetter
    robocopy "${drv}:\" $isoDir /E /NFL /NDL /NJH /NJS | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy fehlgeschlagen ($LASTEXITCODE)" }
}
finally { Dismount-DiskImage -ImagePath $isoFull | Out-Null }

# --- 2) install.wim: jeden Index patchen -----------------------------------------------------------
$wim = Join-Path $isoDir 'sources\install.wim'
Set-ItemProperty -LiteralPath $wim -Name IsReadOnly -Value $false

foreach ($i in (Get-WindowsImage -ImagePath $wim)) {
    Write-Host "Patche Index $($i.ImageIndex): $($i.ImageName)"
    Mount-WindowsImage -ImagePath $wim -Index $i.ImageIndex -Path $mntDir | Out-Null
    try {
        Add-WindowsPackage -Path $mntDir -PackagePath $MsuPath | Out-Null
        Dismount-WindowsImage -Path $mntDir -Save | Out-Null
    }
    catch {
        Dismount-WindowsImage -Path $mntDir -Discard | Out-Null
        throw
    }
}

# --- 3) Bootfaehige ISO bauen (BIOS + UEFI) ------------------------------------------------------
$bios = Join-Path $isoDir 'boot\etfsboot.com'
$efi  = Join-Path $isoDir 'efi\microsoft\boot\efisys.bin'
& $Oscdimg -m -o -u2 -udfver102 "-l WS2025_PATCHED" "-bootdata:2#p0,e,b$bios#pEF,e,b$efi" $isoDir $outFull
if ($LASTEXITCODE -ne 0) { throw "oscdimg fehlgeschlagen ($LASTEXITCODE)" }

# --- 4) Pruefsumme dokumentieren -------------------------------------------------------------------
$hash = Get-FileHash -Algorithm SHA256 -LiteralPath $outFull
"{0} *{1}" -f $hash.Hash, (Split-Path -Path $outFull -Leaf) | Set-Content -LiteralPath "$outFull.sha256" -Encoding ASCII

Write-Host "Fertig: $outFull"
Write-Host "SHA256: $($hash.Hash)"
