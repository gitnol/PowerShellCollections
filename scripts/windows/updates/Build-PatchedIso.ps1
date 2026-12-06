#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Integriert ein kumulatives Update (.msu) in alle Indizes der install.wim einer Windows-Server-ISO
    und baut daraus eine neue bootfaehige ISO (BIOS + UEFI).

.DESCRIPTION
    1. Quell-ISO einhaengen und ihren Inhalt nach <WorkDir>\iso kopieren.
    2. Jeden Index der install.wim nach <WorkDir>\mnt einhaengen, das Update per DISM einspielen, speichern.
    3. Mit oscdimg eine bootfaehige ISO (BIOS + UEFI) bauen und eine .sha256-Datei daneben schreiben.
    4. Arbeitsordner aufraeumen - auch nach einem Fehler oder Abbruch, damit der naechste Lauf startet.

.PARAMETER IsoPath
    Quell-ISO (wird nur gelesen, nie veraendert).

.PARAMETER MsuPath
    Zu integrierende .msu-Datei.

.PARAMETER WorkDir
    Arbeitsordner. Darin entstehen die Unterordner iso und mnt; beide muessen zu Beginn leer sein
    und werden am Ende entfernt (ausser mit -KeepWorkDir). Braucht etwa den doppelten Platz der ISO.

.PARAMETER OutIso
    Ziel-ISO. Standard: neben der Quell-ISO, mit Suffix _patched_<KB>. Darf nicht der Quell-ISO
    entsprechen, nicht bereits existieren und nicht im Arbeitsordner liegen.

.PARAMETER VolumeLabel
    Datentraegerbezeichnung der neuen ISO (1-32 Zeichen: A-Z, 0-9, Unterstrich, Bindestrich).
    Standard: die Bezeichnung der Quell-ISO.

.PARAMETER Oscdimg
    Pfad zu oscdimg.exe (Windows ADK, Deployment Tools).

.PARAMETER KeepWorkDir
    Arbeitsordner am Ende nicht leeren, z. B. zur Fehlersuche. Ein noch eingehaengtes Abbild wird
    trotzdem verworfen. Vor dem naechsten Lauf muessen iso und mnt wieder leer sein.

.EXAMPLE
    .\Build-PatchedIso.ps1 -IsoPath D:\ISO\WindowsServer2025.iso -MsuPath D:\Updates\windows11.0-kb5012345-x64.msu

    Erzeugt D:\ISO\WindowsServer2025_patched_KB5012345.iso und die zugehoerige .sha256-Datei.

.EXAMPLE
    .\Build-PatchedIso.ps1 -IsoPath D:\ISO\WindowsServer2025.iso -MsuPath D:\Updates\kb5012345.msu -VolumeLabel WS2025_PATCHED -WorkDir E:\ISOBuild

.NOTES
    Version: 1.1.0
    Changelog:
      1.1.0  Parameter -VolumeLabel (Standard: Bezeichnung der Quell-ISO statt fest WS2025_PATCHED).
             Arbeitsordner wird am Ende aufgeraeumt, auch nach Fehler/Abbruch; ein eingehaengtes
             Abbild wird verworfen, eine halbfertige Ziel-ISO geloescht. Schalter -KeepWorkDir.
             Bekommt die eingehaengte ISO keinen Laufwerksbuchstaben, vergibt das Skript einen freien;
             gelingt das nicht, bricht es mit klarer Meldung ab.
      1.0.0  Erste Fassung.
    Voraussetzungen: Administratorrechte, Windows ADK (oscdimg.exe), DISM-Modul.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$IsoPath,

    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$MsuPath,

    [ValidateNotNullOrEmpty()]
    [string]$WorkDir = 'C:\ISOBuild',

    [string]$OutIso,

    [ValidatePattern('^[A-Za-z0-9_\-]{1,32}$')]
    [string]$VolumeLabel,

    [string]$Oscdimg = "${env:ProgramFiles(x86)}\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe",

    [switch]$KeepWorkDir
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

function Get-FreeDriveLetter {
    # Erster freier Buchstabe ab F. Beruecksichtigt auch dauerhaft verbundene Netzlaufwerke des
    # Benutzers (HKCU:\Network), die eine Sitzung mit erhoehten Rechten sonst nicht sieht.
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $used = @()
    $used += @(Get-Volume | Where-Object { $_.DriveLetter } | ForEach-Object { [string]$_.DriveLetter })
    $used += @(Get-PSDrive -PSProvider FileSystem | ForEach-Object { $_.Name })
    if (Test-Path -LiteralPath 'HKCU:\Network') {
        $used += @(Get-ChildItem -LiteralPath 'HKCU:\Network' | ForEach-Object { $_.PSChildName })
    }
    foreach ($code in 70..90) {
        $letter = [string][char]$code
        if ($used -notcontains $letter) { return $letter }
    }
    return $null
}

function Get-IsoVolume {
    # Volume der eingehaengten ISO; wartet bis zu 10 s, bis Windows es meldet.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ImagePath)
    for ($t = 0; $t -lt 20; $t++) {
        $vol = Get-DiskImage -ImagePath $ImagePath | Get-Volume -ErrorAction SilentlyContinue
        if ($vol -and $vol.DriveLetter) { return $vol }
        Start-Sleep -Milliseconds 500
    }
    return $vol
}

if (-not (Test-Path -LiteralPath $Oscdimg -PathType Leaf)) { throw "oscdimg.exe nicht gefunden: $Oscdimg" }

# --- Pfade aufloesen und Ausgabe-Ziel absichern -------------------------------------------------
$isoFull  = (Resolve-Path -LiteralPath $IsoPath).ProviderPath
$msuFull  = (Resolve-Path -LiteralPath $MsuPath).ProviderPath
$workFull = [IO.Path]::GetFullPath($WorkDir).TrimEnd('\')

if ([string]::IsNullOrWhiteSpace($OutIso)) {
    $kb = [regex]::Match((Split-Path -Path $msuFull -Leaf), '(?i)kb\d+').Value.ToUpper()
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
if ($outFull.StartsWith($workFull + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw "OutIso darf nicht im Arbeitsordner liegen ($workFull), sonst landet sie im ISO-Inhalt."
}

$workCreated = -not (Test-Path -LiteralPath $workFull)
$isoDir = Join-Path $workFull 'iso'
$mntDir = Join-Path $workFull 'mnt'
foreach ($d in $isoDir, $mntDir) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
if (Get-ChildItem -LiteralPath $isoDir -Force) {
    throw "$isoDir ist nicht leer (Rest eines frueheren Laufs?). Ordner leeren oder anderen -WorkDir angeben."
}
if (Get-ChildItem -LiteralPath $mntDir -Force) {
    throw "$mntDir ist nicht leer (verwaister Mount? Get-WindowsImage -Mounted pruefen, ggf. Clear-WindowsCorruptMountPoint)."
}

$success = $false
try {
    # --- 1) ISO-Inhalt kopieren ------------------------------------------------------------------
    Mount-DiskImage -ImagePath $isoFull | Out-Null
    try {
        $vol = Get-IsoVolume -ImagePath $isoFull
        if (-not $vol) {
            throw "Die eingehaengte ISO meldet kein Volume: $isoFull"
        }
        if (-not $vol.DriveLetter) {
            # Kein Buchstabe vergeben (alle belegt oder automatische Bereitstellung aus): selbst vergeben
            $free = Get-FreeDriveLetter
            if (-not $free) {
                throw 'Die ISO hat keinen Laufwerksbuchstaben bekommen und es ist keiner frei (F-Z belegt).'
            }
            Write-Verbose "Vergebe Laufwerksbuchstabe ${free}: an die eingehaengte ISO"
            try {
                $filter = "DeviceID='{0}'" -f ($vol.Path -replace '\\', '\\')
                Get-CimInstance -ClassName Win32_Volume -Filter $filter |
                    Set-CimInstance -Property @{ DriveLetter = "${free}:" }
            }
            catch {
                throw ("Die ISO hat keinen Laufwerksbuchstaben bekommen, und ${free}: liess sich nicht zuweisen: " +
                    "$($_.Exception.Message). Automatische Bereitstellung pruefen ('mountvol /E') oder einen Buchstaben freigeben.")
            }
            $vol = Get-IsoVolume -ImagePath $isoFull
            if (-not $vol -or -not $vol.DriveLetter) {
                throw "Die ISO hat auch nach der Zuweisung von ${free}: keinen Laufwerksbuchstaben."
            }
        }
        $drv = [string]$vol.DriveLetter

        # Ohne -VolumeLabel: Bezeichnung der Quell-ISO, auf erlaubte Zeichen und 32 Zeichen gekuerzt.
        # Eigene Variable, weil $VolumeLabel per ValidatePattern bei jeder Zuweisung geprueft wird.
        $label = $VolumeLabel
        if (-not $label) {
            $label = ([string]$vol.FileSystemLabel) -replace '[^A-Za-z0-9_\-]', '_'
            if ($label.Length -gt 32) { $label = $label.Substring(0, 32) }
            if (-not $label) { $label = 'PATCHED' }
        }

        Write-Host "Kopiere ISO-Inhalt von ${drv}: nach $isoDir"
        robocopy "${drv}:\" $isoDir /E /NFL /NDL /NJH /NJS | Out-Null
        if ($LASTEXITCODE -ge 8) { throw "robocopy fehlgeschlagen ($LASTEXITCODE)" }
    }
    finally { Dismount-DiskImage -ImagePath $isoFull | Out-Null }

    # --- 2) install.wim: jeden Index patchen -------------------------------------------------------
    $wim = Join-Path $isoDir 'sources\install.wim'
    if (-not (Test-Path -LiteralPath $wim -PathType Leaf)) {
        throw "Keine sources\install.wim in der ISO (install.esd wird nicht unterstuetzt): $isoFull"
    }
    Set-ItemProperty -LiteralPath $wim -Name IsReadOnly -Value $false

    foreach ($i in (Get-WindowsImage -ImagePath $wim)) {
        Write-Host "Patche Index $($i.ImageIndex): $($i.ImageName)"
        Mount-WindowsImage -ImagePath $wim -Index $i.ImageIndex -Path $mntDir | Out-Null
        try {
            Add-WindowsPackage -Path $mntDir -PackagePath $msuFull | Out-Null
            Dismount-WindowsImage -Path $mntDir -Save | Out-Null
        }
        catch {
            Dismount-WindowsImage -Path $mntDir -Discard | Out-Null
            throw
        }
    }

    # --- 3) Bootfaehige ISO bauen (BIOS + UEFI) ----------------------------------------------------
    $bios = Join-Path $isoDir 'boot\etfsboot.com'
    $efi  = Join-Path $isoDir 'efi\microsoft\boot\efisys.bin'
    Write-Host "Baue $outFull (Bezeichnung $label)"
    & $Oscdimg -m -o -u2 -udfver102 "-l$label" "-bootdata:2#p0,e,b$bios#pEF,e,b$efi" $isoDir $outFull
    if ($LASTEXITCODE -ne 0) { throw "oscdimg fehlgeschlagen ($LASTEXITCODE)" }

    # --- 4) Pruefsumme dokumentieren ---------------------------------------------------------------
    $hash = Get-FileHash -Algorithm SHA256 -LiteralPath $outFull
    "{0} *{1}" -f $hash.Hash, (Split-Path -Path $outFull -Leaf) | Set-Content -LiteralPath "$outFull.sha256" -Encoding ASCII
    $success = $true
}
finally {
    # Laeuft auch nach Fehler oder Strg+C, damit der naechste Lauf mit leerem Arbeitsordner startet.
    $stillMounted = @()
    try {
        $mounted = @(Get-WindowsImage -Mounted | Where-Object { $_.Path.TrimEnd('\') -ieq $mntDir })
        foreach ($m in $mounted) {
            Write-Warning "Verwerfe noch eingehaengtes Abbild: $($m.ImagePath) unter $($m.Path)"
            try { Dismount-WindowsImage -Path $m.Path -Discard | Out-Null }
            catch { Write-Warning "Aushaengen fehlgeschlagen: $($_.Exception.Message)" }
        }
        $stillMounted = @(Get-WindowsImage -Mounted | Where-Object { $_.Path.TrimEnd('\') -ieq $mntDir })
    }
    catch { Write-Warning "Eingehaengte Abbilder liessen sich nicht pruefen: $($_.Exception.Message)" }

    if (-not $success -and (Test-Path -LiteralPath $outFull)) {
        # Zu Beginn geprueft: die Datei gab es vorher nicht, sie ist also ein halbfertiges Ergebnis
        Write-Warning "Entferne unvollstaendige Ziel-ISO: $outFull"
        Remove-Item -LiteralPath $outFull -Force -ErrorAction SilentlyContinue
    }

    if ($stillMounted.Count -gt 0) {
        Write-Warning ("Unter $mntDir ist noch ein Abbild eingehaengt; Arbeitsordner bleibt stehen. " +
            'Mit Clear-WindowsCorruptMountPoint bzw. dism /Cleanup-Mountpoints bereinigen.')
    }
    elseif (-not $KeepWorkDir) {
        foreach ($d in $isoDir, $mntDir) {
            if (Test-Path -LiteralPath $d) {
                try { Remove-Item -LiteralPath $d -Recurse -Force }
                catch { Write-Warning "Konnte $d nicht entfernen: $($_.Exception.Message)" }
            }
        }
        if ($workCreated -and (Test-Path -LiteralPath $workFull) -and -not (Get-ChildItem -LiteralPath $workFull -Force)) {
            Remove-Item -LiteralPath $workFull -Force
        }
    }
}

Write-Host "Fertig: $outFull"
Write-Host "SHA256: $($hash.Hash)"
