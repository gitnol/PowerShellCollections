#Requires -Version 7.2
<#
.SYNOPSIS
    Sucht und installiert Windows Updates parallel auf den Online-Rechnern der Domäne (Standard: nur Server),
    verfolgt den Installationsstatus, fragt Neustarts einzeln ab und prüft die Rückkehr per Uptime.

.DESCRIPTION
    Ablauf:
      1. Zielrechner aus dem AD ermitteln (aktiv, Server-OS, kürzlich angemeldet) oder per -ComputerName.
      2. Erreichbarkeit parallel prüfen (WinRM-Port 5985).
      3. Vorprüfung parallel: Uptime, ausstehender Neustart, freier Speicher, WSUS/Microsoft Update,
         bereits laufender Update-Lauf.
      4. Worker-Skript verteilen und als geplante Aufgabe unter SYSTEM starten.
         Grund: Die Windows-Update-COM-API verweigert Download/Installation in einer
         WinRM-Remotesitzung (0x80070005). Als SYSTEM-Aufgabe funktioniert es zuverlässig
         und ohne Fremdmodul (kein PSWindowsUpdate aus der PSGallery nötig).
      5. Status zyklisch parallel abfragen: Suche -> Download -> Installation -> Installiert / Neustart erforderlich.
      6. Neustart je Rechner abfragen (Ja / Nein / Alle restlichen / Keine weiteren).
         Domänencontroller werden nacheinander neu gestartet, nie gleichzeitig.
      7. Rückkehr verfolgen: offline -> WinRM erreichbar -> LastBootUpTime neuer als vorher (Uptime-Gegenprüfung),
         danach Prüfung auf weiter ausstehenden Neustart, installierte kumulative KBs und gestoppte Autostart-Dienste.
      8. Bericht als CSV + JSON + Transkript.

    Hinweise:
      - Der Controller läuft in PowerShell 7, die Remote-Skriptblöcke laufen auf den Zielen in
        Windows PowerShell 5.1 (Standard-Endpunkt). Sie sind deshalb bewusst 5.1-kompatibel geschrieben.
      - Es wird die auf dem Ziel konfigurierte Update-Quelle verwendet (WSUS per GPO oder Microsoft Update).
      - Der Rechner, auf dem das Skript läuft, wird ausgeschlossen (sonst würde er sich selbst neu starten).
      - Security by Design: keine gespeicherten Kennwörter, Kerberos über WinRM, Arbeitsordner auf dem Ziel
        nur für SYSTEM und Administratoren, Parameter werden als JSON übergeben (keine Code-Verkettung),
        geplante Aufgabe wird nach dem Lauf entfernt.

.PARAMETER Mode
    Search  = nur suchen und anzeigen, was verfügbar ist.
    Install = suchen, herunterladen, installieren (Standard).

.PARAMETER ComputerName
    Feste Liste von Zielrechnern statt AD-Abfrage.

.PARAMETER SearchBase
    OU für die AD-Abfrage, z. B. 'OU=Server,DC=contoso,DC=local'.

.PARAMETER IncludeClients
    Server UND Clients einbeziehen (Standard: nur Server).

.PARAMETER ClientsOnly
    Nur Client-Betriebssysteme (Windows 10/11), keine Server. Setzt die Neustart-Vorwarnzeit
    standardmäßig auf 10 Minuten und fragt nicht nach einem RVTools-Export.

.PARAMETER Exclude
    Rechnernamen, die ausgelassen werden.

.PARAMETER TitleFilter
    Regulärer Ausdruck auf den Update-Titel. Beispiel: '2026-12' oder '2026-12.*(Kumulativ|Cumulative)'.
    Ohne Angabe werden alle Software-Updates installiert.

.PARAMETER IncludePreview
    Auch Vorschau-Updates ("Preview"/"Vorschau") installieren. Standard: nein.

.PARAMETER IncludeFeatureUpdates
    Auch Funktionsupdates (Versions-Upgrades, z. B. Windows 11 auf eine neue Version) installieren.
    Standard: nein.

.PARAMETER AllowBattery
    Auch auf Geräten installieren, die gerade im Akkubetrieb laufen. Standard: überspringen.

.PARAMETER RebootWithLoggedOnUsers
    Bei RebootMode Always auch Rechner mit angemeldeten Benutzern neu starten. Standard: überspringen.
    Im Modus Ask wird je Rechner angezeigt, wer angemeldet ist.

.PARAMETER RebootDelaySeconds
    Vorwarnzeit vor dem Neustart, wenn Benutzer angemeldet sind. Standard 30 s, bei -ClientsOnly/-IncludeClients 600 s.

.PARAMETER RebootDelayNoUsersSeconds
    Vorwarnzeit, wenn niemand angemeldet ist (Standard 30 s; höchstens so lang wie -RebootDelaySeconds).
    Ob jemand angemeldet ist, wird unmittelbar vor dem Neustart auf dem Rechner selbst geprüft.

.PARAMETER RebootMessage
    Text, den angemeldete Benutzer in der Neustart-Warnung sehen.

.PARAMETER IncludeDrivers
    Auch Treiber-Updates installieren. Standard: nein.

.PARAMETER RebootMode
    Ask (Standard) = je Rechner nachfragen, Never = nie neu starten, Always = alle betroffenen neu starten.

.PARAMETER MaxConcurrent
    Höchstzahl gleichzeitiger Installationen (gleitendes Fenster: sobald ein Server fertig ist,
    startet der nächste). Gilt auch als Größe einer Neustart-Welle. Im Modus Search ohne Grenze.

.PARAMETER MaxPerHost
    Höchstzahl gleichzeitiger Installationen bzw. Neustarts je ESXi-Host. Benötigt einen RVTools-Export.
    0 = keine Grenze je Host.

.PARAMETER RVToolsPath
    RVTools-Export mit der Registerkarte vInfo (.xlsx) oder vInfo als .csv. Fehlt der Parameter,
    fragt das Skript im Modus Install danach (leer lassen = ohne Grenze je Host).

.PARAMETER OperationTimeoutSeconds
    Harte Zeitgrenze je Remote-Aufruf und Rechner (Standard 60 s). Wer nicht rechtzeitig antwortet,
    wird abgebrochen und als Zeitüberschreitung gewertet, statt den ganzen Lauf aufzuhalten.

.PARAMETER RetryCount
    Wiederholungen bei Verbindungsfehlern/Zeitüberschreitung (Standard 1). Nur für Schritte, die sich
    gefahrlos wiederholen lassen; der Neustart-Befehl wird nie wiederholt.

.PARAMETER RetryDelaySeconds
    Wartezeit vor einer Wiederholung (Standard 5 s).

.PARAMETER IgnorePendingReboot
    Auch dann installieren, wenn vorher bereits ein Neustart aussteht (nicht empfohlen).

.EXAMPLE
    .\Invoke-DomainWindowsUpdate.ps1 -Mode Search
    Zeigt für alle Online-Server, welche Updates verfügbar sind.

.EXAMPLE
    .\Invoke-DomainWindowsUpdate.ps1 -TitleFilter '2026-12'
    Installiert nur die Dezember-2026-Updates (u. a. "2026-12 Kumulatives Update") und fragt Neustarts ab.

.EXAMPLE
    .\Invoke-DomainWindowsUpdate.ps1 -MaxConcurrent 10 -MaxPerHost 2 -RVToolsPath C:\temp\RVTools_export_all.xlsx
    Höchstens 10 Installationen gleichzeitig, davon höchstens 2 je ESXi-Host.

.EXAMPLE
    .\Invoke-DomainWindowsUpdate.ps1 -ClientsOnly -SearchBase 'OU=Clients,DC=contoso,DC=local' -TitleFilter '2026-12'
    Clients einer OU, nur Dezember-Updates; Neustart mit 10 Minuten Vorwarnung, Benutzer werden angezeigt.

.EXAMPLE
    .\Invoke-DomainWindowsUpdate.ps1 -SearchBase 'OU=Server,DC=contoso,DC=local' -WhatIf
    Zeigt, welche Rechner betroffen wären, ohne etwas zu verändern.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Search', 'Install')]
    [string]$Mode = 'Install',

    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9\-\.]{0,252}$')]
    [string[]]$ComputerName,

    [string]$SearchBase,

    [switch]$IncludeClients,

    [switch]$ClientsOnly,

    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9\-\.]{0,252}$')]
    [string[]]$Exclude = @(),

    [ValidateRange(1, 365)]
    [int]$StaleDays = 30,

    [ValidateLength(1, 200)]
    [string]$TitleFilter,

    [switch]$IncludePreview,

    [switch]$IncludeDrivers,

    [switch]$IncludeFeatureUpdates,

    [switch]$AllowBattery,

    [switch]$RebootWithLoggedOnUsers,

    [ValidateLength(1, 500)]
    [string]$RebootMessage = 'Windows-Updates wurden installiert. Ihr Computer wird in wenigen Minuten neu gestartet. Bitte speichern Sie jetzt Ihre Arbeit.',

    [ValidateSet('Ask', 'Never', 'Always')]
    [string]$RebootMode = 'Ask',

    [switch]$IgnorePendingReboot,

    [ValidateRange(1, 200)]
    [int]$MaxConcurrent = 12,

    [ValidateRange(0, 50)]
    [int]$MaxPerHost = 3,

    [string]$RVToolsPath,

    [ValidateRange(1, 128)]
    [int]$ThrottleLimit = 32,

    [ValidateRange(10, 600)]
    [int]$PollSeconds = 30,

    [ValidateRange(10, 600)]
    [int]$OperationTimeoutSeconds = 60,

    [ValidateRange(0, 5)]
    [int]$RetryCount = 1,

    [ValidateRange(1, 120)]
    [int]$RetryDelaySeconds = 5,

    [ValidateRange(10, 1440)]
    [int]$InstallTimeoutMinutes = 240,

    [ValidateRange(5, 240)]
    [int]$RebootTimeoutMinutes = 45,

    [ValidateRange(0, 3600)]
    [int]$RebootDelaySeconds = 30,

    [ValidateRange(0, 3600)]
    [int]$RebootDelayNoUsersSeconds = 30,

    [ValidateRange(0, 30)]
    [int]$ServiceSettleMinutes = 3,

    [ValidateRange(0, 500)]
    [int]$MinFreeDiskGB = 10,

    [string]$LogDirectory = (Join-Path -Path $PSScriptRoot -ChildPath 'Logs'),

    [pscredential]$Credential
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

#region Konstanten
$RunId         = [guid]::NewGuid().ToString()
$RunStamp      = Get-Date -Format 'yyyyMMdd_HHmmss'
$TaskName      = 'PSCollections-WindowsUpdate'
$TaskPath      = '\PSCollections\'
$FinalStates   = @('NoUpdates', 'SearchCompleted', 'Installed', 'RebootRequired', 'Failed')
$StatusText    = @{
    Starting        = 'Startet'
    Searching       = 'Suche läuft'
    Downloading     = 'Download läuft'
    Installing      = 'Installation läuft'
    NoUpdates       = 'Keine Updates'
    SearchCompleted = 'Suche abgeschlossen'
    Installed       = 'Installiert'
    RebootRequired  = 'Installiert – Neustart erforderlich'
    Failed          = 'Fehler'
}
# Kurze Verbindungszeit und nur ein Wiederverbindungsversuch statt bis zu 4 Minuten "Robust Connection"
$SessionOption = New-PSSessionOption -OpenTimeout 10000 -OperationTimeout ($OperationTimeoutSeconds * 1000) -MaxConnectionRetryCount 1 -NoMachineProfile
#endregion

#region Worker (läuft auf dem Ziel als SYSTEM in Windows PowerShell 5.1, bewusst nur ASCII)
$WorkerCode = @'
#requires -Version 5.1
# Invoke-WUWorker.ps1 - verteilt von Invoke-DomainWindowsUpdate.ps1, laeuft als SYSTEM per geplanter Aufgabe.
$ErrorActionPreference = 'Stop'
$baseDir    = Split-Path -Parent $MyInvocation.MyCommand.Path
$configPath = Join-Path $baseDir 'config.json'
$statusPath = Join-Path $baseDir 'status.json'
$utf8NoBom  = New-Object System.Text.UTF8Encoding($false)
$resultText = @{ 0 = 'NotStarted'; 1 = 'InProgress'; 2 = 'Succeeded'; 3 = 'SucceededWithErrors'; 4 = 'Failed'; 5 = 'Aborted' }

$state = [ordered]@{
    RunId          = ''
    Mode           = ''
    Status         = 'Starting'
    Detail         = ''
    StartedAt      = (Get-Date).ToString('o')
    UpdatedAt      = ''
    FinishedAt     = ''
    RebootRequired = $false
    Error          = ''
    Updates        = @()
}

function Save-State {
    $state.UpdatedAt = (Get-Date).ToString('o')
    $json = ConvertTo-Json -InputObject $state -Depth 5
    $tmp  = $statusPath + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
    if (Test-Path -LiteralPath $statusPath) {
        # Wichtig: $null wird von PowerShell an String-Parameter als '' uebergeben -> [NullString]::Value
        try { [System.IO.File]::Replace($tmp, $statusPath, [NullString]::Value) }
        catch {
            [System.IO.File]::Copy($tmp, $statusPath, $true)
            [System.IO.File]::Delete($tmp)
        }
    }
    else { [System.IO.File]::Move($tmp, $statusPath) }
}

function Set-State {
    param([string]$Status, [string]$Detail = '')
    $state.Status = $Status
    $state.Detail = $Detail
    Save-State
}

function Format-HResult {
    param([int]$Value)
    return ('0x{0:X8}' -f $Value)
}

try {
    $cfg = [System.IO.File]::ReadAllText($configPath) | ConvertFrom-Json
    $state.RunId = [string]$cfg.RunId
    $state.Mode  = [string]$cfg.Mode
    Set-State -Status 'Searching' -Detail 'Suche nach Updates'

    $session = New-Object -ComObject 'Microsoft.Update.Session'
    $session.ClientApplicationID = 'Invoke-DomainWindowsUpdate'
    $searcher = $session.CreateUpdateSearcher()
    $criteria = "IsInstalled=0 and IsHidden=0 and Type='Software'"
    if ($cfg.IncludeDrivers) { $criteria = 'IsInstalled=0 and IsHidden=0' }
    $search = $searcher.Search($criteria)

    $entries   = New-Object System.Collections.Generic.List[object]
    $toInstall = New-Object System.Collections.Generic.List[object]
    foreach ($u in $search.Updates) {
        $title = [string]$u.Title
        $kbs   = @(foreach ($id in $u.KBArticleIDs) { 'KB' + $id })
        $skip  = ''
        $isFeature = ($title -match 'Funktionsupdate|Feature update')
        foreach ($cat in $u.Categories) { if ([string]$cat.Name -eq 'Upgrades') { $isFeature = $true } }
        if ($isFeature -and -not $cfg.IncludeFeatureUpdates) { $skip = 'Funktionsupdate' }
        elseif (-not $cfg.IncludePreview -and $title -match 'Preview|Vorschau') { $skip = 'Vorschau-Update' }
        elseif ($cfg.TitleFilter -and $title -notmatch [string]$cfg.TitleFilter) { $skip = 'Titelfilter' }
        elseif ($u.InstallationBehavior.CanRequestUserInput) { $skip = 'Benoetigt Benutzereingabe' }

        $entry = [ordered]@{
            Title        = $title
            KB           = ($kbs -join ',')
            SizeMB       = [math]::Round(([double]$u.MaxDownloadSize) / 1MB, 1)
            IsCumulative = ($title -match 'Kumulativ|Cumulative')
            Selected     = ($skip -eq '')
            SkipReason   = $skip
            Result       = ''
            HResult      = ''
        }
        $entries.Add($entry)
        if ($skip -eq '') { $toInstall.Add(@{ Entry = $entry; Update = $u }) }
    }
    $state.Updates = $entries

    if ($toInstall.Count -eq 0) {
        $state.FinishedAt = (Get-Date).ToString('o')
        Set-State -Status 'NoUpdates' -Detail ('{0} gefunden, keines ausgewaehlt' -f $entries.Count)
    }
    elseif ($cfg.Mode -eq 'Search') {
        $state.FinishedAt = (Get-Date).ToString('o')
        Set-State -Status 'SearchCompleted' -Detail ('{0} Update(s) verfuegbar' -f $toInstall.Count)
    }
    else {
        foreach ($item in $toInstall) { if (-not $item.Update.EulaAccepted) { $item.Update.AcceptEula() } }

        # Download einzeln, damit der Status je Update sichtbar ist
        $n = $toInstall.Count
        $i = 0
        foreach ($item in $toInstall) {
            $i++
            $u = $item.Update
            $e = $item.Entry
            if ($u.IsDownloaded) { continue }
            Set-State -Status 'Downloading' -Detail ('{0}/{1}: {2}' -f $i, $n, $e.Title)
            try {
                $coll = New-Object -ComObject 'Microsoft.Update.UpdateColl'
                [void]$coll.Add($u)
                $dl = $session.CreateUpdateDownloader()
                $dl.Updates = $coll
                $r = $dl.Download()
                if ($r.ResultCode -ne 2 -and $r.ResultCode -ne 3) {
                    $e.Result  = 'DownloadFailed'
                    $e.HResult = Format-HResult $r.HResult
                }
            }
            catch {
                $e.Result  = 'DownloadFailed'
                $e.HResult = Format-HResult $_.Exception.HResult
            }
        }

        # Installation einzeln, Ergebnis je Update
        $reboot = $false
        $i = 0
        foreach ($item in $toInstall) {
            $i++
            $u = $item.Update
            $e = $item.Entry
            if ($e.Result -eq 'DownloadFailed') { continue }
            Set-State -Status 'Installing' -Detail ('{0}/{1}: {2}' -f $i, $n, $e.Title)
            try {
                $coll = New-Object -ComObject 'Microsoft.Update.UpdateColl'
                [void]$coll.Add($u)
                $inst = $session.CreateUpdateInstaller()
                $inst.Updates = $coll
                try { $inst.ForceQuiet = $true } catch { }
                $r = $inst.Install()
                $e.Result = [string]$resultText[[int]$r.ResultCode]
                if ($r.ResultCode -ne 2) { $e.HResult = Format-HResult $r.HResult }
                if ($r.RebootRequired) { $reboot = $true }
            }
            catch {
                $e.Result  = 'Failed'
                $e.HResult = Format-HResult $_.Exception.HResult
            }
        }

        $sysInfo = New-Object -ComObject 'Microsoft.Update.SystemInfo'
        if ($sysInfo.RebootRequired) { $reboot = $true }
        $state.RebootRequired = $reboot

        $ok  = @($entries | Where-Object { $_.Result -eq 'Succeeded' -or $_.Result -eq 'SucceededWithErrors' }).Count
        $bad = @($entries | Where-Object { $_.Selected -and $_.Result -ne 'Succeeded' -and $_.Result -ne 'SucceededWithErrors' }).Count
        $final = 'Installed'
        if ($reboot) { $final = 'RebootRequired' }
        if ($ok -eq 0 -and $bad -gt 0) { $final = 'Failed' }
        $state.FinishedAt = (Get-Date).ToString('o')
        Set-State -Status $final -Detail ('{0} installiert, {1} fehlgeschlagen' -f $ok, $bad)
    }
}
catch {
    $workerError = '{0} ({1}) Zeile {2}' -f $_.Exception.Message, (Format-HResult $_.Exception.HResult), $_.InvocationInfo.ScriptLineNumber
    try {
        $state.Error      = $workerError
        $state.FinishedAt = (Get-Date).ToString('o')
        Set-State -Status 'Failed' -Detail 'Abbruch im Worker'
    }
    catch {
        # Letzte Rueckfallebene: Fehler separat ablegen, damit der Controller ihn anzeigen kann
        $fallback = '{0} | Status nicht speicherbar: {1}' -f $workerError, $_.Exception.Message
        [System.IO.File]::WriteAllText((Join-Path $baseDir 'worker-error.txt'), $fallback, $utf8NoBom)
    }
}
'@
#endregion

#region Remote-Skriptblöcke (Windows PowerShell 5.1 kompatibel)
$sbPrecheck = {
    param([string]$TaskPath, [string]$TaskName)
    $os   = Get-CimInstance -ClassName Win32_OperatingSystem
    $cs   = Get-CimInstance -ClassName Win32_ComputerSystem
    $disk = Get-CimInstance -ClassName Win32_LogicalDisk -Filter ("DeviceID='{0}'" -f $env:SystemDrive)
    $pending = New-Object System.Collections.Generic.List[string]
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $pending.Add('CBS') }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $pending.Add('WindowsUpdate') }
    $fileRename = $false
    $pfro = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name 'PendingFileRenameOperations' -ErrorAction SilentlyContinue
    if ($pfro) { $fileRename = $true }

    $wuSource = 'Microsoft Update'
    $wuPol = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -Name 'WUServer' -ErrorAction SilentlyContinue
    if ($wuPol) { $wuSource = 'WSUS ' + [string]$wuPol.WUServer }

    $taskRunning = $false
    $task = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task -and [string]$task.State -eq 'Running') { $taskRunning = $true }

    # Angemeldete Benutzer = Besitzer laufender explorer.exe (Konsole und RDP)
    $users = @()
    try {
        $users = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='explorer.exe'" | ForEach-Object {
                $o = Invoke-CimMethod -InputObject $_ -MethodName GetOwner
                if ($o -and $o.User) { '{0}\{1}' -f $o.Domain, $o.User }
            } | Select-Object -Unique)
    }
    catch { $users = @('unbekannt') }

    # Akkubetrieb: BatteryStatus 1 = entlädt
    $onBattery = $false
    foreach ($b in @(Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue)) {
        if ([int]$b.BatteryStatus -eq 1) { $onBattery = $true }
    }

    $free = $null
    if ($disk) { $free = [math]::Round(([double]$disk.FreeSpace) / 1GB, 1) }

    [pscustomobject]@{
        LastBoot      = $os.LastBootUpTime
        UptimeMinutes = [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalMinutes, 0)
        FreeGB        = $free
        Pending       = ($pending -join ',')
        FileRename    = $fileRename
        WUSource      = $wuSource
        TaskRunning   = $taskRunning
        DomainRole    = [int]$cs.DomainRole   # 4 = BDC, 5 = PDC
        Users         = ($users -join ',')
        OnBattery     = $onBattery
    }
}

$sbDeploy = {
    param([string]$WorkerCode, [string]$ConfigJson, [string]$TaskPath, [string]$TaskName, [int]$TimeoutMinutes, [bool]$StartNow)
    $ErrorActionPreference = 'Stop'
    $dir = Join-Path $env:ProgramData 'PSCollections\WUAgent'

    # Wiederholung nach Verbindungsabbruch: Ist derselbe Lauf schon verteilt, nichts überschreiben
    $newRunId = [string]($ConfigJson | ConvertFrom-Json).RunId
    $existingCfg = Join-Path $dir 'config.json'
    if (Test-Path -LiteralPath $existingCfg) {
        $oldRunId = ''
        try { $oldRunId = [string]([System.IO.File]::ReadAllText($existingCfg) | ConvertFrom-Json).RunId } catch { $oldRunId = '' }
        $oldTask = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($oldRunId -eq $newRunId -and $oldTask) {
            return [pscustomobject]@{ Started = ([string]$oldTask.State -eq 'Running'); Reused = $true }
        }
        if ($oldTask -and [string]$oldTask.State -eq 'Running') { throw 'Ein anderer Update-Lauf ist auf diesem Rechner noch aktiv.' }
    }

    # Schutz gegen untergeschobene Junctions/Symlinks
    if (Test-Path -LiteralPath $dir) {
        $item = Get-Item -LiteralPath $dir -Force
        if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { throw "Arbeitsordner $dir ist ein Reparse Point - Abbruch." }
    }
    else {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    # ACL: nur SYSTEM und Administratoren, keine Vererbung
    $sidSystem = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $sidAdmins = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @($sidSystem, $sidAdmins)) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    $acl.SetOwner($sidAdmins)
    Set-Acl -LiteralPath $dir -AclObject $acl

    $workerPath = Join-Path $dir 'Invoke-WUWorker.ps1'
    $configPath = Join-Path $dir 'config.json'
    $statusPath = Join-Path $dir 'status.json'
    foreach ($p in @($statusPath, ($statusPath + '.tmp'), (Join-Path $dir 'worker-error.txt'))) {
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
    }
    # .ps1 mit BOM, damit Windows PowerShell 5.1 die Datei sicher als UTF-8 liest; Daten ohne BOM
    [System.IO.File]::WriteAllText($workerPath, $WorkerCode, (New-Object System.Text.UTF8Encoding($true)))
    [System.IO.File]::WriteAllText($configPath, $ConfigJson, (New-Object System.Text.UTF8Encoding($false)))

    $existing = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existing) { Unregister-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -Confirm:$false }

    $psExe     = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action    = New-ScheduledTaskAction -Execute $psExe -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $workerPath)
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes $TimeoutMinutes) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -Action $action -Principal $principal -Settings $settings -Force | Out-Null
    if ($StartNow) { Start-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName }

    [pscustomobject]@{ Started = $StartNow }
}

$sbStartTask = {
    param([string]$TaskPath, [string]$TaskName)
    Start-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop
    [pscustomobject]@{ Started = $true }
}

$sbStatus = {
    param([string]$TaskPath, [string]$TaskName)
    $p = Join-Path $env:ProgramData 'PSCollections\WUAgent\status.json'
    $raw = ''
    if (Test-Path -LiteralPath $p) {
        try { $raw = [System.IO.File]::ReadAllText($p) } catch { $raw = '' }
    }
    $errText = ''
    $errPath = Join-Path $env:ProgramData 'PSCollections\WUAgent\worker-error.txt'
    if (Test-Path -LiteralPath $errPath) {
        try { $errText = [System.IO.File]::ReadAllText($errPath) } catch { $errText = '' }
    }
    $taskState = ''
    $lastResult = ''
    $t = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($t) {
        $taskState = [string]$t.State
        $info = Get-ScheduledTaskInfo -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($info) { $lastResult = '0x{0:X8}' -f [int64]$info.LastTaskResult }
    }
    [pscustomobject]@{ Raw = $raw; TaskState = $taskState; LastTaskResult = $lastResult; WorkerError = $errText }
}

$sbCleanup = {
    param([string]$TaskPath, [string]$TaskName)
    $t = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($t -and [string]$t.State -ne 'Running') { Unregister-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -Confirm:$false }
    $dir = Join-Path $env:ProgramData 'PSCollections\WUAgent'
    foreach ($f in @('Invoke-WUWorker.ps1', 'config.json')) {
        $p = Join-Path $dir $f
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
    }
    # status.json bleibt als Nachweis auf dem Ziel liegen
    [pscustomobject]@{ Cleaned = $true }
}

$sbRestart = {
    param([int]$DelaySeconds, [string]$Message, [string[]]$AllowUsersOn, [int]$DelayNoUsers)
    $boot = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime

    # Unmittelbar vor dem Neustart erneut prüfen, ob sich inzwischen jemand angemeldet hat
    $users = @()
    try {
        $users = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='explorer.exe'" | ForEach-Object {
                $o = Invoke-CimMethod -InputObject $_ -MethodName GetOwner
                if ($o -and $o.User) { '{0}\{1}' -f $o.Domain, $o.User }
            } | Select-Object -Unique)
    }
    catch { $users = @('unbekannt') }
    $allowed = (@($AllowUsersOn) -contains $env:COMPUTERNAME)
    if ($users.Count -gt 0 -and -not $allowed) {
        return [pscustomobject]@{ BootBefore = $boot; ExitCode = -1; SkippedUsers = ($users -join ',') }
    }

    # Nachricht als eigenes Argument (keine Code-Verkettung); shutdown.exe begrenzt auf 512 Zeichen
    $shutdownExe = Join-Path $env:SystemRoot 'System32\shutdown.exe'
    # Lange Vorwarnung nur, wenn jemand angemeldet ist
    $delay = $DelayNoUsers
    if ($users.Count -gt 0) { $delay = $DelaySeconds }
    & $shutdownExe /r /t $delay /d p:2:18 /c $Message 2>&1 | Out-Null
    [pscustomobject]@{ BootBefore = $boot; ExitCode = $LASTEXITCODE; SkippedUsers = ''; Delay = $delay; Users = ($users -join ',') }
}

$sbUsers = {
    $users = @()
    try {
        $users = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='explorer.exe'" | ForEach-Object {
                $o = Invoke-CimMethod -InputObject $_ -MethodName GetOwner
                if ($o -and $o.User) { '{0}\{1}' -f $o.Domain, $o.User }
            } | Select-Object -Unique)
    }
    catch { $users = @('unbekannt') }
    [pscustomobject]@{ Users = ($users -join ',') }
}

$sbPostCheck = {
    param([string[]]$ExpectedKB)
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $pending = New-Object System.Collections.Generic.List[string]
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $pending.Add('CBS') }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $pending.Add('WindowsUpdate') }

    $hotfixes = @(Get-CimInstance -ClassName Win32_QuickFixEngineering | Select-Object -ExpandProperty HotFixID -ErrorAction SilentlyContinue)
    $present  = @($ExpectedKB | Where-Object { $_ -and ($hotfixes -contains $_) })

    # Autostart-Dienste, die nicht laufen (ohne verzögerten Start und bekannte Trigger-Dienste)
    $ignore = @('gupdate', 'gupdatem', 'edgeupdate', 'edgeupdatem', 'sppsvc', 'RemoteRegistry', 'MapsBroker', 'CDPSvc',
        'WbioSrvc', 'tiledatamodelsvc', 'ShellHWDetection', 'TrustedInstaller', 'BITS', 'wuauserv', 'UsoSvc',
        'dmwappushservice', 'StateRepository', 'clr_optimization*', 'GoogleUpdater*', 'OneSyncSvc*', 'CDPUserSvc*', 'WpnUserService*')
    $stopped = @(Get-CimInstance -ClassName Win32_Service -Filter "StartMode='Auto' AND State<>'Running'" |
        Where-Object {
            $svc = $_
            $delayed = $svc.PSObject.Properties['DelayedAutoStart']
            $isDelayed = ($delayed -and $delayed.Value)
            $isIgnored = $false
            foreach ($pattern in $ignore) { if ($svc.Name -like $pattern) { $isIgnored = $true; break } }
            (-not $isDelayed) -and (-not $isIgnored)
        } | Select-Object -ExpandProperty Name -ErrorAction SilentlyContinue)

    [pscustomobject]@{
        LastBoot      = $os.LastBootUpTime
        UptimeMinutes = [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalMinutes, 1)
        Pending       = ($pending -join ',')
        PresentKB     = ($present -join ',')
        Stopped       = ($stopped -join ',')
    }
}
#endregion

#region Hilfsfunktionen
function Write-StatusLine {
    param([Parameter(Mandatory)]$Target, [Parameter(Mandatory)][string]$Text, [string]$Color = 'Gray')
    Write-Host ('[{0:HH:mm:ss}] {1,-20} {2}' -f (Get-Date), $Target.Name, $Text) -ForegroundColor $Color
}

function Write-Section {
    param([string]$Title)
    Write-Host ""
    Write-Host ('=== {0} ===' -f $Title) -ForegroundColor Cyan
}

function Format-Uptime {
    param([double]$Minutes)
    $ts = [timespan]::FromMinutes($Minutes)
    return ('{0}d {1}h {2}m' -f $ts.Days, $ts.Hours, $ts.Minutes)
}

function Get-StatusColor {
    param([string]$Status)
    switch ($Status) {
        'Failed'         { 'Red' }
        'RebootRequired' { 'Yellow' }
        'Installed'      { 'Green' }
        'NoUpdates'      { 'DarkGreen' }
        default          { 'Gray' }
    }
}

function Format-ShortError {
    <# Erste Zeile, gekürzt – die Remoting-Meldungen sind sonst seitenlang #>
    param([string]$Message)
    $line = ([string]$Message -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
    if (-not $line) { return 'Unbekannter Fehler' }
    $line = $line.Trim()
    if ($line.Length -gt 160) { $line = $line.Substring(0, 157) + '...' }
    return $line
}

function Test-TransportError {
    <# Verbindungs-/Transportfehler (wiederholbar) vs. Fehler im Skriptblock auf dem Ziel (nicht wiederholen) #>
    param($Exception)
    if ($null -eq $Exception) { return $false }
    if ($Exception -is [System.Management.Automation.Remoting.PSRemotingTransportException]) { return $true }
    if ($Exception -is [System.Management.Automation.RemoteException]) { return $false }
    return ([string]$Exception.Message -match 'WinRM|Verbindung|connection|network|Netzwerk|timed out|Zeitüberschreitung')
}

function Invoke-FanoutOnce {
    <# Ein paralleler Durchlauf als Job mit harter Zeitgrenze #>
    param([string[]]$Target, [scriptblock]$ScriptBlock, [object[]]$ArgumentList, [bool]$HasArgs)
    $params = @{
        ComputerName  = $Target
        ScriptBlock   = $ScriptBlock
        ThrottleLimit = $ThrottleLimit
        SessionOption = $SessionOption
        AsJob         = $true
    }
    if ($HasArgs) { $params.ArgumentList = $ArgumentList }
    if ($Credential) { $params.Credential = $Credential }

    $results   = @{}
    $errors    = @{}
    $retryable = @{}
    $job = Invoke-Command @params
    try {
        # Zeitgrenze wächst mit der Anzahl der Durchgänge, die das ThrottleLimit erzwingt
        $rounds = [math]::Ceiling($Target.Count / [double]$ThrottleLimit)
        $null = Wait-Job -Job $job -Timeout ([int]($OperationTimeoutSeconds * $rounds + 15))
        foreach ($child in $job.ChildJobs) {
            $name = [string]$child.Location
            if ($child.State -in 'Completed', 'Failed', 'Stopped') {
                $childErr = $null
                $out = @(Receive-Job -Job $child -ErrorAction SilentlyContinue -ErrorVariable childErr)
                if ($out.Count -gt 0) {
                    $results[$name] = $out[$out.Count - 1]
                    continue
                }
                $ex = $null
                $firstErr = @($childErr) | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | Select-Object -First 1
                if ($firstErr) { $ex = $firstErr.Exception }
                elseif ($child.JobStateInfo.Reason) { $ex = $child.JobStateInfo.Reason }
                if ($ex) {
                    $errors[$name] = Format-ShortError -Message $ex.Message
                    if (Test-TransportError -Exception $ex) { $retryable[$name] = $true }
                }
                else {
                    $errors[$name] = 'Keine Antwort'
                    $retryable[$name] = $true
                }
            }
            else {
                $errors[$name] = 'Zeitüberschreitung (keine Antwort innerhalb der Zeitgrenze)'
                $retryable[$name] = $true
            }
        }
    }
    finally {
        Stop-Job -Job $job -ErrorAction SilentlyContinue
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    }
    foreach ($t in $Target) {
        if (-not $results.ContainsKey($t) -and -not $errors.ContainsKey($t)) {
            $errors[$t] = 'Keine Antwort'
            $retryable[$t] = $true
        }
    }
    [pscustomobject]@{ Results = $results; Errors = $errors; Retryable = $retryable }
}

function Invoke-Fanout {
    <# Führt einen Skriptblock parallel auf vielen Rechnern aus, mit Zeitgrenze und Wiederholung bei Verbindungsfehlern #>
    param(
        [Parameter(Mandatory)][string[]]$Target,
        [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [object[]]$ArgumentList,
        [switch]$NoRetry
    )
    # ContainsKey statt Wahrheitswert: 0 oder @('') wären sonst "falsch"
    $hasArgs = $PSBoundParameters.ContainsKey('ArgumentList')
    $maxAttempts = 1
    if (-not $NoRetry) { $maxAttempts += $RetryCount }

    $results = @{}
    $errors  = @{}
    $pending = @($Target)
    $attempt = 0
    while ($pending.Count -gt 0 -and $attempt -lt $maxAttempts) {
        $attempt++
        if ($attempt -gt 1) {
            Write-Host ('  Wiederholung {0}/{1} für {2} Rechner: {3}' -f ($attempt - 1), $RetryCount, $pending.Count, ($pending -join ', ')) -ForegroundColor DarkGray
            Start-Sleep -Seconds $RetryDelaySeconds
        }
        $once = Invoke-FanoutOnce -Target $pending -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -HasArgs $hasArgs
        foreach ($k in $once.Results.Keys) { $results[$k] = $once.Results[$k]; [void]$errors.Remove($k) }
        foreach ($k in $once.Errors.Keys) { $errors[$k] = $once.Errors[$k] }
        $pending = @($pending | Where-Object { -not $results.ContainsKey($_) -and $once.Retryable.ContainsKey($_) })
    }
    [pscustomobject]@{ Results = $results; Errors = $errors }
}

function Test-WinRMReachable {
    <# Paralleler TCP-Test auf Port 5985, liefert Hashtable Target -> $true/$false #>
    param([Parameter(Mandatory)][string[]]$Target)
    $map = @{}
    $Target | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
        $ok = Test-Connection -TargetName $_ -TcpPort 5985 -TimeoutSeconds 2 -Quiet -ErrorAction SilentlyContinue
        [pscustomobject]@{ Target = $_; Up = [bool]$ok }
    } | ForEach-Object { $map[$_.Target] = $_.Up }
    return $map
}

function Get-ZipXml {
    <# Liest eine XML-Datei aus einem ZIP (xlsx) sicher ein: keine DTD, kein externer Resolver #>
    param([Parameter(Mandatory)]$Zip, [Parameter(Mandatory)][string]$EntryName)
    $entry = $Zip.GetEntry($EntryName)
    if (-not $entry) { return $null }
    $settings = [System.Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $stream = $entry.Open()
    try {
        $reader = [System.Xml.XmlReader]::Create($stream, $settings)
        $doc = [System.Xml.XmlDocument]::new()
        $doc.XmlResolver = $null
        $doc.Load($reader)
        $reader.Dispose()
        return , $doc
    }
    finally { $stream.Dispose() }
}

function ConvertTo-ColumnLetter {
    param([int]$Index)   # 1-basiert
    $letters = ''
    while ($Index -gt 0) {
        $rest = ($Index - 1) % 26
        $letters = [char](65 + $rest) + $letters
        $Index = [int][math]::Floor(($Index - 1) / 26)
    }
    return $letters
}

function Join-ZipPath {
    <# Löst einen Relationship-Target relativ zum Ordner der verweisenden Datei auf #>
    param([string]$BaseDir, [string]$Target)
    if ($Target.StartsWith('/')) { $full = $Target.TrimStart('/') }
    elseif ($BaseDir) { $full = $BaseDir + '/' + $Target }
    else { $full = $Target }
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($seg in $full.Split('/')) {
        if ($seg -eq '..') { if ($parts.Count -gt 0) { $parts.RemoveAt($parts.Count - 1) } }
        elseif ($seg -and $seg -ne '.') { $parts.Add($seg) }
    }
    return ($parts -join '/')
}

function Get-XmlElements {
    <# Elemente nach lokalem Namen im Namensraum des Wurzelelements – unabhängig vom Präfix (x:sheet / sheet) #>
    param([Parameter(Mandatory)]$Node, [Parameter(Mandatory)][string]$LocalName, [Parameter(Mandatory)][string]$NamespaceUri)
    # Komma-Operator: Array auch bei genau einem Treffer erhalten (sonst entpackt PowerShell es)
    return , @($Node.GetElementsByTagName($LocalName, $NamespaceUri))
}

function Get-RelationshipTargets {
    <# Liefert Hashtable Id -> Target und Liste (Type, Target) aus einer .rels-Datei #>
    param([Parameter(Mandatory)]$RelsDoc)
    $ns = $RelsDoc.DocumentElement.NamespaceURI
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($rel in (Get-XmlElements -Node $RelsDoc -LocalName 'Relationship' -NamespaceUri $ns)) {
        $result.Add([pscustomobject]@{ Id = $rel.GetAttribute('Id'); Type = $rel.GetAttribute('Type'); Target = $rel.GetAttribute('Target') })
    }
    return $result.ToArray()
}

function Import-XlsxSheet {
    <# Liest ein Tabellenblatt einer .xlsx ohne Zusatzmodul; erste Zeile = Spaltenüberschriften #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$SheetPattern)
    $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
    try {
        # Arbeitsmappe über _rels/.rels finden statt Pfad anzunehmen
        $rootRels = Get-ZipXml -Zip $zip -EntryName '_rels/.rels'
        if (-not $rootRels) { throw 'Keine gültige .xlsx-Datei (_rels/.rels fehlt).' }
        $wbRel = Get-RelationshipTargets -RelsDoc $rootRels | Where-Object { $_.Type -match '/officeDocument$' } | Select-Object -First 1
        if (-not $wbRel) { throw 'Keine Arbeitsmappe in der .xlsx gefunden.' }
        $wbPath = Join-ZipPath -BaseDir '' -Target $wbRel.Target
        $wbDir  = ''
        $wbFile = $wbPath
        if ($wbPath.Contains('/')) {
            $wbDir  = $wbPath.Substring(0, $wbPath.LastIndexOf('/'))
            $wbFile = $wbPath.Substring($wbPath.LastIndexOf('/') + 1)
        }
        $relsPath = '_rels/' + $wbFile + '.rels'
        if ($wbDir) { $relsPath = $wbDir + '/' + $relsPath }

        $workbook = Get-ZipXml -Zip $zip -EntryName $wbPath
        $wbRels   = Get-ZipXml -Zip $zip -EntryName $relsPath
        if (-not $workbook -or -not $wbRels) { throw ('Arbeitsmappe {0} oder {1} fehlt.' -f $wbPath, $relsPath) }
        $nsMain = $workbook.DocumentElement.NamespaceURI
        $relations = Get-RelationshipTargets -RelsDoc $wbRels

        $sheets = Get-XmlElements -Node $workbook -LocalName 'sheet' -NamespaceUri $nsMain
        $sheet = $sheets | Where-Object { $_.GetAttribute('name') -match $SheetPattern } | Select-Object -First 1
        if (-not $sheet -and $sheets.Count -eq 1) { $sheet = $sheets[0] }
        if (-not $sheet) { throw ('Tabellenblatt passend zu "{0}" nicht gefunden. Vorhanden: {1}' -f $SheetPattern, (($sheets | ForEach-Object { $_.GetAttribute('name') }) -join ', ')) }
        $relId = ''
        foreach ($a in $sheet.Attributes) { if ($a.LocalName -eq 'id') { $relId = $a.Value } }
        $sheetRel = $relations | Where-Object Id -eq $relId | Select-Object -First 1
        if (-not $sheetRel) { throw 'Tabellenblatt-Verweis in der .xlsx nicht auflösbar.' }
        $sheetPath = Join-ZipPath -BaseDir $wbDir -Target $sheetRel.Target

        $shared = [System.Collections.Generic.List[string]]::new()
        $ssRel = $relations | Where-Object { $_.Type -match '/sharedStrings$' } | Select-Object -First 1
        if ($ssRel) {
            $ssDoc = Get-ZipXml -Zip $zip -EntryName (Join-ZipPath -BaseDir $wbDir -Target $ssRel.Target)
            if ($ssDoc) {
                $nsSs = $ssDoc.DocumentElement.NamespaceURI
                foreach ($si in (Get-XmlElements -Node $ssDoc -LocalName 'si' -NamespaceUri $nsSs)) {
                    $sb = [System.Text.StringBuilder]::new()
                    foreach ($t in (Get-XmlElements -Node $si -LocalName 't' -NamespaceUri $nsSs)) {
                        if ($t.ParentNode.LocalName -ne 'rPh') { [void]$sb.Append($t.InnerText) }
                    }
                    $shared.Add($sb.ToString())
                }
            }
        }

        $sheetDoc = Get-ZipXml -Zip $zip -EntryName $sheetPath
        if (-not $sheetDoc) { throw "Tabellenblatt $sheetPath fehlt in der .xlsx." }
        $nsSheet = $sheetDoc.DocumentElement.NamespaceURI
        $header = $null
        $rows = [System.Collections.Generic.List[hashtable]]::new()
        foreach ($row in (Get-XmlElements -Node $sheetDoc -LocalName 'row' -NamespaceUri $nsSheet)) {
            $cells = @{}
            $col = 0
            foreach ($c in (Get-XmlElements -Node $row -LocalName 'c' -NamespaceUri $nsSheet)) {
                $col++
                $ref = $c.GetAttribute('r')
                if ($ref -match '^([A-Z]+)') {
                    $letter = $Matches[1]
                    $col = 0
                    foreach ($ch in $letter.ToCharArray()) { $col = $col * 26 + ([int]$ch - 64) }
                }
                else { $letter = ConvertTo-ColumnLetter -Index $col }
                $type = $c.GetAttribute('t')
                $value = ''
                if ($type -eq 'inlineStr') {
                    $value = $c.InnerText
                }
                else {
                    $v = Get-XmlElements -Node $c -LocalName 'v' -NamespaceUri $nsSheet
                    if ($v.Count -gt 0) { $value = $v[0].InnerText }
                    if ($type -eq 's' -and $value -ne '') { $value = $shared[[int]$value] }
                }
                $cells[$letter] = $value
            }
            if ($cells.Count -eq 0) { continue }
            if ($null -eq $header) { $header = $cells; continue }
            $obj = @{}
            foreach ($key in $header.Keys) {
                $name = ([string]$header[$key]).Trim()
                if ($name -and $cells.ContainsKey($key)) { $obj[$name] = $cells[$key] }
            }
            $rows.Add($obj)
        }
        if ($null -eq $header) { throw ('Tabellenblatt "{0}" ist leer.' -f $sheet.GetAttribute('name')) }
        return $rows.ToArray()
    }
    finally { $zip.Dispose() }
}

function Get-RowValue {
    param([Parameter(Mandatory)]$Row, [Parameter(Mandatory)][string]$Name)
    if ($Row -is [System.Collections.IDictionary]) {
        if ($Row.Contains($Name)) { return [string]$Row[$Name] }
        return ''
    }
    $prop = $Row.PSObject.Properties[$Name]
    if ($prop) { return [string]$prop.Value }
    return ''
}

function Import-RVToolsHostMap {
    <# Liefert Hashtable Kurzname (groß) -> ESXi-Host aus RVTools vInfo (.xlsx oder .csv) #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "RVTools-Export nicht gefunden: $Path" }
    $file = Get-Item -LiteralPath $Path
    if ($file.LastWriteTime -lt (Get-Date).AddDays(-1)) {
        Write-Warning ('RVTools-Export ist vom {0:dd.MM.yyyy HH:mm} – durch vMotion/DRS kann die Zuordnung veraltet sein.' -f $file.LastWriteTime)
    }
    $rows = @()
    switch ($file.Extension.ToLowerInvariant()) {
        '.xlsx' { $rows = @(Import-XlsxSheet -Path $file.FullName -SheetPattern '^(tab)?vInfo$') }
        '.csv' {
            $first = [string](Get-Content -LiteralPath $file.FullName -TotalCount 1)
            $delim = ';'
            $best = 0
            foreach ($d in @(';', ',', "`t")) {
                $n = ($first.Split($d)).Count
                if ($n -gt $best) { $best = $n; $delim = $d }
            }
            $rows = @(Import-Csv -LiteralPath $file.FullName -Delimiter $delim)
        }
        default { throw 'RVTools-Export muss .xlsx oder .csv sein.' }
    }

    $map = @{}
    foreach ($r in $rows) {
        $esx = Get-RowValue -Row $r -Name 'Host'
        if (-not $esx) { continue }
        $power = Get-RowValue -Row $r -Name 'Powerstate'
        if ($power -and $power -ne 'poweredOn') { continue }   # ausgeschaltete Kopien nicht zuordnen
        foreach ($n in @((Get-RowValue -Row $r -Name 'VM'), (Get-RowValue -Row $r -Name 'DNS Name'))) {
            if (-not $n) { continue }
            $key = ($n.Trim() -split '[\.\s]')[0].ToUpperInvariant()
            if ($key -and -not $map.ContainsKey($key)) { $map[$key] = $esx }
        }
    }
    if ($map.Count -eq 0) { throw 'Im RVTools-Export keine Spalten "VM"/"Host" mit eingeschalteten VMs gefunden (Registerkarte vInfo?).' }
    return $map
}

function Select-NextTargets {
    <# Wählt aus der Warteschlange bis zu $Slots Rechner, ohne $MaxPerHost je ESXi-Host zu überschreiten #>
    param([object[]]$Queue, [object[]]$Busy, [int]$Slots)
    $perHost = @{}
    foreach ($b in @($Busy)) {
        if ($b.EsxHost) { $perHost[$b.EsxHost] = 1 + [int]$perHost[$b.EsxHost] }
    }
    $picked = [System.Collections.Generic.List[object]]::new()
    foreach ($q in @($Queue)) {
        if ($picked.Count -ge $Slots) { break }
        if ($q.EsxHost -and $MaxPerHost -gt 0) {
            $n = [int]$perHost[$q.EsxHost]
            if ($n -ge $MaxPerHost) { continue }
            $perHost[$q.EsxHost] = $n + 1
        }
        $picked.Add($q)
    }
    return $picked.ToArray()
}

function New-TargetObject {
    param([string]$Name, [string]$Target, [string]$OS, [bool]$IsDC)
    [pscustomobject]@{
        Name            = $Name
        Target          = $Target
        OS              = $OS
        IsDC            = $IsDC
        Phase           = 'New'          # New, Offline, Skipped, Queued, Running, Done, Timeout, Error
        Status          = ''
        Detail          = ''
        Note            = ''
        WUSource        = ''
        FreeGB          = $null
        PendingBefore   = ''
        UptimeBefore    = ''
        Updates         = @()
        Found           = 0
        Selected        = 0
        Installed       = 0
        Failed          = 0
        CumulativeKB    = ''
        RebootRequired  = $false
        NeedsReboot     = $false
        RebootDecision  = ''
        RebootState     = ''
        BootBefore      = $null
        BootAfter       = $null
        UptimeAfter     = ''
        PendingAfter    = ''
        KBMissing       = ''
        StoppedServices = ''
        PollMiss        = 0
        IdlePolls       = 0
        EsxHost         = ''
        LoggedOnUsers   = ''
        OnBattery       = $false
        AllowWithUsers  = $false
        RebootAt        = $null
        Deployed        = $false
        RunStarted      = $null
    }
}

function Get-WorkerDiagnosis {
    param([Parameter(Mandatory)]$StatusResult)
    $parts = [System.Collections.Generic.List[string]]::new()
    $err = $StatusResult.PSObject.Properties['WorkerError']
    if ($err -and $err.Value) { $parts.Add(([string]$err.Value).Trim()) }
    $last = $StatusResult.PSObject.Properties['LastTaskResult']
    if ($last -and $last.Value) { $parts.Add('LastTaskResult ' + [string]$last.Value) }
    if ($parts.Count -eq 0) { return 'keine weitere Information' }
    return ($parts -join ' | ')
}

function Update-TargetFromStatus {
    param([Parameter(Mandatory)]$T, [Parameter(Mandatory)]$StatusResult)

    $raw = [string]$StatusResult.Raw
    if ([string]::IsNullOrWhiteSpace($raw)) {
        # Noch kein Status: Aufgabe läuft gerade an. Ist sie schon wieder beendet, ist der Worker abgestürzt.
        if ($StatusResult.TaskState -eq 'Ready') { $T.IdlePolls++ }
        if ($T.IdlePolls -ge 3) {
            $T.Phase = 'Error'; $T.Status = 'Failed'; $T.Detail = 'Worker ohne Statusdatei beendet'
            $T.Note = Get-WorkerDiagnosis -StatusResult $StatusResult
            Write-StatusLine -Target $T -Text ('{0} – {1}' -f $T.Detail, $T.Note) -Color Red
        }
        return
    }
    try { $s = $raw | ConvertFrom-Json } catch { return }   # halb geschriebene Datei – nächster Zyklus
    if ([string]$s.RunId -ne $RunId) { return }

    $newStatus = [string]$s.Status
    $newDetail = [string]$s.Detail
    if ($newStatus -ne $T.Status -or $newDetail -ne $T.Detail) {
        $label = $StatusText[$newStatus]
        if (-not $label) { $label = $newStatus }
        $text = $label
        if ($newDetail) { $text = '{0} – {1}' -f $label, $newDetail }
        Write-StatusLine -Target $T -Text $text -Color (Get-StatusColor $newStatus)
    }
    $T.Status  = $newStatus
    $T.Detail  = $newDetail
    $T.Updates = @($s.Updates)

    if ($FinalStates -contains $newStatus) {
        $T.Phase          = 'Done'
        $T.RebootRequired = [bool]$s.RebootRequired
        $T.NeedsReboot    = $T.RebootRequired
        if ([string]$s.Error) { $T.Note = [string]$s.Error }
        $T.Found     = $T.Updates.Count
        $T.Selected  = @($T.Updates | Where-Object { $_.Selected }).Count
        $T.Installed = @($T.Updates | Where-Object { $_.Result -in 'Succeeded', 'SucceededWithErrors' }).Count
        $T.Failed    = @($T.Updates | Where-Object { $_.Result -in 'Failed', 'Aborted', 'DownloadFailed' }).Count
        $cuSource = $T.Updates | Where-Object { $_.IsCumulative -and $_.Selected -and $_.KB }
        if ($Mode -eq 'Install') { $cuSource = $cuSource | Where-Object { $_.Result -in 'Succeeded', 'SucceededWithErrors' } }
        $T.CumulativeKB = (@($cuSource | ForEach-Object { $_.KB }) -join ',')
    }
    elseif ($StatusResult.TaskState -eq 'Ready') {
        $T.IdlePolls++
        if ($T.IdlePolls -ge 3) {
            $T.Phase = 'Error'; $T.Status = 'Failed'; $T.Detail = 'Worker beendet ohne Endstatus'
            $T.Note = Get-WorkerDiagnosis -StatusResult $StatusResult
            Write-StatusLine -Target $T -Text ('{0} – {1}' -f $T.Detail, $T.Note) -Color Red
        }
    }
    else {
        $T.IdlePolls = 0
    }
}

function Show-UpdateDetails {
    param([object[]]$Targets)
    foreach ($t in $Targets) {
        if ($t.Updates.Count -eq 0) { continue }
        Write-Host ('{0} ({1})' -f $t.Name, $t.WUSource) -ForegroundColor White
        foreach ($u in $t.Updates) {
            $marker = '[  ]'; $color = 'Gray'
            if (-not $u.Selected) { $marker = '[--]'; $color = 'DarkGray' }
            elseif ($u.Result -in 'Succeeded', 'SucceededWithErrors') { $marker = '[OK]'; $color = 'Green' }
            elseif ($u.Result) { $marker = '[!!]'; $color = 'Red' }
            elseif ($u.IsCumulative) { $color = 'Yellow' }
            $extra = ''
            if ($u.SkipReason) { $extra = ' (übersprungen: {0})' -f $u.SkipReason }
            elseif ($u.HResult) { $extra = ' ({0} {1})' -f $u.Result, $u.HResult }
            Write-Host ('  {0} {1,-10} {2,8} MB  {3}{4}' -f $marker, $u.KB, $u.SizeMB, $u.Title, $extra) -ForegroundColor $color
        }
    }
}

function Start-RemoteRestart {
    param([Parameter(Mandatory)][object[]]$Machines)
    $allowUsersOn = [string[]]@($Machines | Where-Object AllowWithUsers | ForEach-Object { $_.Name })
    if ($allowUsersOn.Count -eq 0) { $allowUsersOn = [string[]]@('') }
    $r = Invoke-Fanout -Target @($Machines.Target) -ScriptBlock $sbRestart -ArgumentList $RebootDelaySeconds, $RebootMessage, $allowUsersOn, $RebootDelayNoUsersSeconds -NoRetry
    foreach ($m in $Machines) {
        if ($r.Results.ContainsKey($m.Target)) {
            $x = $r.Results[$m.Target]
            $m.BootBefore = $x.BootBefore
            if ([string]$x.SkippedUsers) {
                $m.RebootState = 'SkippedUsers'
                $m.LoggedOnUsers = [string]$x.SkippedUsers
                $m.Note = 'Neustart ausgelassen, Benutzer angemeldet: ' + $m.LoggedOnUsers
                Write-StatusLine -Target $m -Text $m.Note -Color DarkYellow
            }
            # 1190 = Herunterfahren ist bereits geplant
            elseif ($x.ExitCode -eq 0 -or $x.ExitCode -eq 1190) {
                $m.RebootState = 'Initiated'
                $m.RebootAt = (Get-Date).AddSeconds([int]$x.Delay)
                $userInfo = 'niemand angemeldet'
                if ([string]$x.Users) { $userInfo = 'angemeldet: ' + [string]$x.Users }
                Write-StatusLine -Target $m -Text ('Neustart ausgelöst, um {0:HH:mm:ss} (in {1} s, {2})' -f $m.RebootAt, [int]$x.Delay, $userInfo) -Color Yellow
            }
            else {
                $m.RebootState = 'Error'
                $m.Note = 'shutdown.exe Exitcode {0}' -f $x.ExitCode
                Write-StatusLine -Target $m -Text ('Neustart fehlgeschlagen: {0}' -f $m.Note) -Color Red
            }
        }
        else {
            $m.RebootState = 'Error'
            $m.Note = [string]$r.Errors[$m.Target]
            Write-StatusLine -Target $m -Text ('Neustart nicht auslösbar: {0}' -f $m.Note) -Color Red
        }
    }
}

function Wait-RebootCompletion {
    <# Verfolgt: offline -> WinRM erreichbar -> LastBootUpTime neuer als vorher -> Dienste eingeschwungen -> Nachprüfung #>
    param([Parameter(Mandatory)][object[]]$Machines)
    $open = [System.Collections.Generic.List[object]]::new()
    foreach ($m in $Machines) { if ($m.RebootState -eq 'Initiated') { $open.Add($m) } }
    if ($open.Count -eq 0) { return }

    $allKB = @($open | ForEach-Object { $_.CumulativeKB -split ',' } | Where-Object { $_ } | Select-Object -Unique)
    if ($allKB.Count -eq 0) { $allKB = @('') }
    # Vorwarnzeit kommt zum Zeitlimit hinzu
    $deadline = (Get-Date).AddMinutes($RebootTimeoutMinutes).AddSeconds($RebootDelaySeconds)

    $lastCountdown = [datetime]::MinValue
    while ($open.Count -gt 0 -and (Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 15
        $now = Get-Date

        # Rechner in der Vorwarnzeit noch nicht abfragen, nur Countdown anzeigen
        $waiting = @($open | Where-Object { $_.RebootAt -and $_.RebootAt -gt $now.AddSeconds(5) })
        $active  = @($open | Where-Object { -not ($_.RebootAt -and $_.RebootAt -gt $now.AddSeconds(5)) })
        $statusText = '{0} von {1} ausstehend' -f $open.Count, $Machines.Count
        if ($waiting.Count -gt 0) {
            $next = ($waiting | Measure-Object -Property RebootAt -Minimum).Minimum
            $last = ($waiting | Measure-Object -Property RebootAt -Maximum).Maximum
            $statusText = '{0} Rechner in der Vorwarnzeit, Neustart in {1:mm\:ss} (letzter um {2:HH:mm:ss}) | {3} von {4} ausstehend' -f $waiting.Count, ($next - $now), $last, $open.Count, $Machines.Count
            if (($now - $lastCountdown).TotalSeconds -ge 60) {
                Write-Host ('[{0:HH:mm:ss}] Warte auf Vorwarnzeit: {1} Rechner, erster Neustart in {2:mm\:ss}, letzter um {3:HH:mm:ss}' -f $now, $waiting.Count, ($next - $now), $last) -ForegroundColor DarkGray
                $lastCountdown = $now
            }
        }
        Write-Progress -Activity 'Neustarts verfolgen' -Status $statusText
        if ($active.Count -eq 0) { continue }

        $reach = Test-WinRMReachable -Target @($active.Target)
        $upList = [System.Collections.Generic.List[object]]::new()
        foreach ($m in $active) {
            if ($reach[$m.Target]) { $upList.Add($m) }
            elseif ($m.RebootState -ne 'Offline') {
                $m.RebootState = 'Offline'
                Write-StatusLine -Target $m -Text 'offline (Neustart läuft)' -Color DarkYellow
            }
        }
        if ($upList.Count -eq 0) { continue }

        $r = Invoke-Fanout -Target @($upList.Target) -ScriptBlock $sbPostCheck -ArgumentList (, [string[]]$allKB) -NoRetry
        foreach ($m in $upList) {
            if (-not $r.Results.ContainsKey($m.Target)) { continue }   # WinRM-Port offen, Dienst aber noch nicht bereit
            $x = $r.Results[$m.Target]
            if ($null -eq $m.BootBefore -or $x.LastBoot -le $m.BootBefore) { continue }   # alter Boot – Neustart noch nicht erfolgt

            if ($m.RebootState -ne 'Online') {
                $m.RebootState = 'Online'
                Write-StatusLine -Target $m -Text ('wieder online, Uptime {0} (Boot {1:dd.MM. HH:mm:ss})' -f (Format-Uptime $x.UptimeMinutes), $x.LastBoot) -Color Cyan
            }
            if ($x.UptimeMinutes -lt $ServiceSettleMinutes) { continue }

            $m.BootAfter       = $x.LastBoot
            $m.UptimeAfter     = Format-Uptime $x.UptimeMinutes
            $m.PendingAfter    = [string]$x.Pending
            $m.StoppedServices = [string]$x.Stopped
            $expected = @($m.CumulativeKB -split ',' | Where-Object { $_ })
            $present  = @(([string]$x.PresentKB) -split ',' | Where-Object { $_ })
            $m.KBMissing = (@($expected | Where-Object { $present -notcontains $_ }) -join ',')
            $m.RebootState = 'Verified'

            $msg = 'Neustart bestätigt (Uptime {0})' -f $m.UptimeAfter
            $color = 'Green'
            if ($m.KBMissing) { $msg += ' | KB fehlt in Hotfix-Liste: ' + $m.KBMissing; $color = 'Yellow' }
            if ($m.PendingAfter) { $msg += ' | weiterer Neustart ausstehend (' + $m.PendingAfter + ')'; $color = 'Yellow' }
            if ($m.StoppedServices) { $msg += ' | gestoppte Autostart-Dienste: ' + $m.StoppedServices; $color = 'Yellow' }
            Write-StatusLine -Target $m -Text $msg -Color $color
            [void]$open.Remove($m)
        }
    }
    Write-Progress -Activity 'Neustarts verfolgen' -Completed
    foreach ($m in $open) {
        $m.RebootState = 'Timeout'
        Write-StatusLine -Target $m -Text ('nach {0} Minuten nicht bestätigt zurück – bitte prüfen (Konsole/vCenter)' -f $RebootTimeoutMinutes) -Color Red
    }
}
#endregion

#region Hauptablauf
$transcriptStarted = $false
try {
    if (-not $IsWindows) { throw 'Dieses Skript benötigt PowerShell 7 unter Windows (WinRM).' }
    if ($ClientsOnly -and $IncludeClients) { throw '-ClientsOnly und -IncludeClients schließen sich aus.' }
    if (($ClientsOnly -or $IncludeClients) -and -not $PSBoundParameters.ContainsKey('RebootDelaySeconds')) {
        $RebootDelaySeconds = 600   # Benutzer brauchen Zeit zum Speichern
    }
    # Ohne Benutzer nie länger warten als mit Benutzern
    if ($RebootDelayNoUsersSeconds -gt $RebootDelaySeconds) { $RebootDelayNoUsersSeconds = $RebootDelaySeconds }
    if ($TitleFilter) {
        try { [void][regex]::new($TitleFilter) } catch { throw "TitleFilter ist kein gültiger regulärer Ausdruck: $TitleFilter" }
    }
    if (-not (Test-Path -LiteralPath $LogDirectory)) { New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null }
    $logBase = Join-Path $LogDirectory ('WindowsUpdate_{0}' -f $RunStamp)
    Start-Transcript -Path ($logBase + '.log') -UseMinimalHeader | Out-Null
    $transcriptStarted = $true

    Write-Section ('Windows Update – Modus {0}, Lauf {1}' -f $Mode, $RunId)

    #--- 1. Ziele ermitteln
    $targets = [System.Collections.Generic.List[object]]::new()
    $adAvailable = [bool](Get-Module -ListAvailable -Name ActiveDirectory)
    if (-not $ComputerName) {
        if (-not $adAvailable) { throw 'Modul ActiveDirectory fehlt (RSAT). Alternativ -ComputerName angeben.' }
        Import-Module ActiveDirectory -ErrorAction Stop
        $adFilter = "Enabled -eq `$true -and OperatingSystem -like '*Server*'"
        if ($IncludeClients) { $adFilter = "Enabled -eq `$true -and OperatingSystem -like 'Windows*'" }
        if ($ClientsOnly) { $adFilter = "Enabled -eq `$true -and OperatingSystem -like 'Windows*' -and OperatingSystem -notlike '*Server*'" }
        $adParams = @{
            Filter     = $adFilter
            Properties = @('OperatingSystem', 'LastLogonDate', 'DNSHostName', 'PrimaryGroupID')
        }
        if ($SearchBase) { $adParams.SearchBase = $SearchBase }
        $staleLimit = (Get-Date).AddDays(-$StaleDays)
        foreach ($c in @(Get-ADComputer @adParams | Where-Object { $_.LastLogonDate -and $_.LastLogonDate -gt $staleLimit })) {
            $fqdn = [string]$c.DNSHostName
            if (-not $fqdn) { $fqdn = [string]$c.Name }
            $targets.Add((New-TargetObject -Name $c.Name -Target $fqdn -OS $c.OperatingSystem -IsDC ($c.PrimaryGroupID -in 516, 521)))
        }
    }
    else {
        if ($adAvailable) { Import-Module ActiveDirectory -ErrorAction Stop }
        foreach ($n in $ComputerName) {
            $short = $n.Split('.')[0]
            $os = ''; $isDC = $false
            if ($adAvailable) {
                try {
                    $c = Get-ADComputer -Identity $short -Properties OperatingSystem, PrimaryGroupID
                    $os = [string]$c.OperatingSystem
                    $isDC = $c.PrimaryGroupID -in 516, 521
                }
                catch { Write-Warning "$n nicht im AD gefunden – DC-Erkennung nicht möglich." }
            }
            $targets.Add((New-TargetObject -Name $short.ToUpper() -Target $n -OS $os -IsDC $isDC))
        }
    }

    $self = $env:COMPUTERNAME
    $excluded = @($targets | Where-Object { $_.Name -eq $self -or $Exclude -contains $_.Name -or $Exclude -contains $_.Target })
    foreach ($x in $excluded) {
        [void]$targets.Remove($x)
        if ($x.Name -eq $self) { Write-Warning ('{0} ist der ausführende Rechner und wird ausgelassen.' -f $self) }
    }
    if ($targets.Count -eq 0) { throw 'Keine Zielrechner gefunden.' }
    Write-Host ('{0} Zielrechner ermittelt ({1} davon Domänencontroller).' -f $targets.Count, @($targets | Where-Object IsDC).Count)

    #--- 2. Online-Prüfung (parallel)
    Write-Section 'Erreichbarkeit (WinRM 5985)'
    $reach = Test-WinRMReachable -Target @($targets.Target)
    foreach ($t in $targets) {
        if (-not $reach[$t.Target]) { $t.Phase = 'Offline'; $t.Note = 'WinRM nicht erreichbar' }
    }
    $online = @($targets | Where-Object Phase -eq 'New')
    Write-Host ('{0} online, {1} nicht erreichbar.' -f $online.Count, ($targets.Count - $online.Count))
    if ($online.Count -eq 0) { throw 'Kein Zielrechner erreichbar.' }

    #--- 3. Vorprüfung (parallel)
    Write-Section 'Vorprüfung'
    $pre = Invoke-Fanout -Target @($online.Target) -ScriptBlock $sbPrecheck -ArgumentList $TaskPath, $TaskName
    foreach ($t in $online) {
        if (-not $pre.Results.ContainsKey($t.Target)) {
            $t.Phase = 'Error'; $t.Note = [string]$pre.Errors[$t.Target]
            Write-StatusLine -Target $t -Text ('Vorprüfung fehlgeschlagen: {0}' -f $t.Note) -Color Red
            continue
        }
        $p = $pre.Results[$t.Target]
        $t.BootBefore    = $p.LastBoot
        $t.UptimeBefore  = Format-Uptime $p.UptimeMinutes
        $t.FreeGB        = $p.FreeGB
        $t.PendingBefore = [string]$p.Pending
        $t.WUSource      = [string]$p.WUSource
        $t.LoggedOnUsers = [string]$p.Users
        $t.OnBattery     = [bool]$p.OnBattery
        if ($p.DomainRole -ge 4 -and -not $t.IsDC) {
            $t.IsDC = $true
            Write-StatusLine -Target $t -Text 'ist laut System ein Domänencontroller (AD-Primärgruppe abweichend) – wird als DC behandelt' -Color Yellow
        }

        if ($p.TaskRunning) {
            $t.Phase = 'Skipped'; $t.Note = 'Update-Lauf läuft bereits'
        }
        elseif ($t.PendingBefore -and -not $IgnorePendingReboot -and $Mode -eq 'Install') {
            $t.Phase = 'Skipped'; $t.Note = 'Neustart stand bereits vorher aus (' + $t.PendingBefore + ')'; $t.NeedsReboot = $true
        }
        elseif ($t.OnBattery -and -not $AllowBattery -and $Mode -eq 'Install') {
            $t.Phase = 'Skipped'; $t.Note = 'Akkubetrieb'
        }
        elseif ($null -ne $t.FreeGB -and $t.FreeGB -lt $MinFreeDiskGB -and $Mode -eq 'Install') {
            $t.Phase = 'Skipped'; $t.Note = 'Zu wenig Speicher auf Systemlaufwerk ({0} GB)' -f $t.FreeGB
        }

        $info = 'Uptime {0} | frei {1} GB | {2}' -f $t.UptimeBefore, $t.FreeGB, $t.WUSource
        if ($t.PendingBefore) { $info += ' | Neustart ausstehend: ' + $t.PendingBefore }
        if ($p.FileRename) { $info += ' | PendingFileRename' }
        if ($t.LoggedOnUsers) { $info += ' | angemeldet: ' + $t.LoggedOnUsers }
        if ($t.OnBattery) { $info += ' | Akku' }
        if ($t.Phase -eq 'Skipped') {
            Write-StatusLine -Target $t -Text ('{0} -> übersprungen: {1}' -f $info, $t.Note) -Color DarkYellow
        }
        else {
            Write-StatusLine -Target $t -Text $info
        }
    }
    $ready = @($online | Where-Object Phase -eq 'New')

    #--- 4. ESXi-Host-Zuordnung (RVTools) für die Begrenzung je Host
    $hostLimitActive = $false
    $mapTargets = @($online | Where-Object { $_.Phase -in 'New', 'Skipped' })
    $wantHostMap = ($Mode -eq 'Install' -and $MaxPerHost -gt 0 -and $mapTargets.Count -gt 0)
    if ($ClientsOnly -and -not $RVToolsPath) { $wantHostMap = $false }   # physische Clients: keine ESXi-Zuordnung
    if ($wantHostMap) {
        Write-Section 'ESXi-Host-Zuordnung'
        if (-not $RVToolsPath) {
            Write-Host ('Für höchstens {0} Installationen je ESXi-Host wird ein RVTools-Export benötigt (vInfo, .xlsx oder .csv).' -f $MaxPerHost)
            $RVToolsPath = ([string](Read-Host 'Pfad zum RVTools-Export (leer = ohne Grenze je Host)')).Trim().Trim('"')
        }
        if ($RVToolsPath) {
            $hostMap = Import-RVToolsHostMap -Path $RVToolsPath
            $unmatched = [System.Collections.Generic.List[string]]::new()
            foreach ($t in $mapTargets) {
                $h = $hostMap[$t.Name.ToUpperInvariant()]
                if (-not $h) { $h = $hostMap[$t.Target.Split('.')[0].ToUpperInvariant()] }
                if ($h) { $t.EsxHost = [string]$h } else { $unmatched.Add($t.Name) }
            }
            $hostLimitActive = $true
            $mapTargets | Where-Object EsxHost | Group-Object EsxHost | Sort-Object Name | ForEach-Object {
                Write-Host ('  {0,-40} {1,3} VM(s)' -f $_.Name, $_.Count)
            }
            if ($unmatched.Count -gt 0) {
                Write-Warning ('Nicht im RVTools-Export gefunden (nur Gesamtgrenze): {0}' -f ($unmatched -join ', '))
            }
        }
        else {
            Write-Warning ('Ohne RVTools-Export gilt nur die Gesamtgrenze von {0} gleichzeitigen Installationen.' -f $MaxConcurrent)
        }
    }

    #--- 5. Worker verteilen (parallel), starten im gleitenden Fenster
    if ($ready.Count -gt 0 -and $PSCmdlet.ShouldProcess(('{0} Rechner' -f $ready.Count), ('Windows Update ({0}) starten' -f $Mode))) {
        Write-Section 'Update-Lauf vorbereiten'
        $useWindow = ($Mode -eq 'Install')
        $config = [ordered]@{
            RunId          = $RunId
            Mode           = $Mode
            TitleFilter    = [string]$TitleFilter
            IncludePreview = [bool]$IncludePreview
            IncludeFeatureUpdates = [bool]$IncludeFeatureUpdates
            IncludeDrivers = [bool]$IncludeDrivers
        } | ConvertTo-Json -Compress

        $dep = Invoke-Fanout -Target @($ready.Target) -ScriptBlock $sbDeploy -ArgumentList $WorkerCode, $config, $TaskPath, $TaskName, $InstallTimeoutMinutes, (-not $useWindow)
        foreach ($t in $ready) {
            if ($dep.Results.ContainsKey($t.Target)) {
                $t.Deployed = $true
                if ($useWindow) {
                    $t.Phase = 'Queued'
                }
                else {
                    $t.Phase = 'Running'; $t.Status = 'Starting'; $t.RunStarted = Get-Date
                    Write-StatusLine -Target $t -Text 'gestartet'
                }
            }
            else {
                $t.Phase = 'Error'; $t.Note = [string]$dep.Errors[$t.Target]
                Write-StatusLine -Target $t -Text ('Verteilung fehlgeschlagen: {0}' -f $t.Note) -Color Red
            }
        }
        $queuedCount = @($targets | Where-Object Phase -eq 'Queued').Count
        if ($useWindow) {
            $limitText = 'höchstens {0} gleichzeitig' -f $MaxConcurrent
            if ($hostLimitActive) { $limitText += ', höchstens {0} je ESXi-Host' -f $MaxPerHost }
            Write-Host ('{0} Rechner vorbereitet, Installation mit {1}.' -f $queuedCount, $limitText)
        }

        #--- 6. Status verfolgen und Warteschlange abarbeiten
        Write-Section ('Status (Abfrage alle {0}s, Zeitlimit je Server {1} min)' -f $PollSeconds, $InstallTimeoutMinutes)
        $total = @($targets | Where-Object { $_.Phase -in 'Queued', 'Running' }).Count
        while ($true) {
            # Freie Plätze belegen
            $running = @($targets | Where-Object Phase -eq 'Running')
            $queued  = @($targets | Where-Object Phase -eq 'Queued')
            $slots = $MaxConcurrent - $running.Count
            if ($queued.Count -gt 0 -and $slots -gt 0) {
                $next = @(Select-NextTargets -Queue $queued -Busy $running -Slots $slots)
                if ($next.Count -gt 0) {
                    $sr = Invoke-Fanout -Target @($next.Target) -ScriptBlock $sbStartTask -ArgumentList $TaskPath, $TaskName
                    foreach ($t in $next) {
                        if ($sr.Results.ContainsKey($t.Target)) {
                            $t.Phase = 'Running'; $t.Status = 'Starting'; $t.RunStarted = Get-Date
                            $hostText = ''
                            if ($t.EsxHost) { $hostText = ' (Host {0})' -f $t.EsxHost }
                            Write-StatusLine -Target $t -Text ('gestartet{0}' -f $hostText)
                        }
                        else {
                            $t.Phase = 'Error'; $t.Note = [string]$sr.Errors[$t.Target]
                            Write-StatusLine -Target $t -Text ('Start fehlgeschlagen: {0}' -f $t.Note) -Color Red
                        }
                    }
                }
            }

            $running = @($targets | Where-Object Phase -eq 'Running')
            $queued  = @($targets | Where-Object Phase -eq 'Queued')
            if ($running.Count -eq 0 -and $queued.Count -eq 0) { break }

            $done = $total - $running.Count - $queued.Count
            $byStatus = ($running | Group-Object Status | ForEach-Object { '{0}: {1}' -f $StatusText[$_.Name], $_.Count }) -join ' | '
            Write-Progress -Activity 'Windows Update' -Status ('{0} von {1} fertig, {2} wartend  {3}' -f $done, $total, $queued.Count, $byStatus) -PercentComplete ([int](100 * $done / [math]::Max($total, 1)))

            Start-Sleep -Seconds $PollSeconds
            if ($running.Count -eq 0) { continue }

            $st = Invoke-Fanout -Target @($running.Target) -ScriptBlock $sbStatus -ArgumentList $TaskPath, $TaskName -NoRetry
            foreach ($t in $running) {
                if ($st.Results.ContainsKey($t.Target)) {
                    $t.PollMiss = 0
                    Update-TargetFromStatus -T $t -StatusResult $st.Results[$t.Target]
                }
                else {
                    $t.PollMiss++
                    if ($t.PollMiss -eq 3) { Write-StatusLine -Target $t -Text ('Statusabfrage schlägt fehl: {0}' -f $st.Errors[$t.Target]) -Color DarkYellow }
                }
                if ($t.Phase -eq 'Running' -and $t.RunStarted -and ((Get-Date) - $t.RunStarted).TotalMinutes -gt $InstallTimeoutMinutes) {
                    $t.Phase = 'Timeout'; $t.Note = 'Zeitlimit erreicht, Aufgabe läuft auf dem Ziel evtl. weiter'
                    Write-StatusLine -Target $t -Text $t.Note -Color Red
                }
            }
        }
        Write-Progress -Activity 'Windows Update' -Completed

        #--- 7. Aufräumen (Aufgabe + Worker entfernen, status.json bleibt)
        $cleanTargets = @($targets | Where-Object { $_.Deployed -and $_.Phase -in 'Done', 'Error' })
        if ($cleanTargets.Count -gt 0) {
            $null = Invoke-Fanout -Target @($cleanTargets.Target) -ScriptBlock $sbCleanup -ArgumentList $TaskPath, $TaskName
        }
    }

    #--- 8. Ergebnis
    Write-Section 'Gefundene / installierte Updates'
    Show-UpdateDetails -Targets @($targets | Where-Object { $_.Updates.Count -gt 0 })

    Write-Section 'Zusammenfassung'
    $targets | Sort-Object Name | Format-Table -AutoSize -Property Name,
        @{ N = 'DC'; E = { if ($_.IsDC) { 'ja' } else { '' } } },
        @{ N = 'Status'; E = { if ($_.Status -and $StatusText[$_.Status]) { $StatusText[$_.Status] } else { $_.Phase } } },
        @{ N = 'ESXi'; E = { $_.EsxHost } }, Found, Installed, Failed, CumulativeKB,
        @{ N = 'Neustart'; E = { if ($_.NeedsReboot) { 'erforderlich' } else { '' } } },
        UptimeBefore, Note | Out-Host

    #--- 9. Neustart-Entscheidung
    $candidates = @($targets | Where-Object NeedsReboot | Sort-Object IsDC, Name)
    if ($candidates.Count -gt 0 -and $RebootMode -ne 'Never') {
        Write-Section ('Neustart – {0} Rechner betroffen' -f $candidates.Count)
        # Angemeldete Benutzer jetzt aktuell abfragen (seit der Vorprüfung kann viel Zeit vergangen sein)
        $uq = Invoke-Fanout -Target @($candidates.Target) -ScriptBlock $sbUsers
        foreach ($c in $candidates) {
            if ($uq.Results.ContainsKey($c.Target)) { $c.LoggedOnUsers = [string]$uq.Results[$c.Target].Users }
        }
        Write-Host ('Vorwarnzeit vor dem Neustart: {0} s. Benutzer sehen: "{1}"' -f $RebootDelaySeconds, $RebootMessage)

        $answerAll = ''
        $choices = [System.Management.Automation.Host.ChoiceDescription[]]@(
            [System.Management.Automation.Host.ChoiceDescription]::new('&Ja', 'Diesen Rechner neu starten'),
            [System.Management.Automation.Host.ChoiceDescription]::new('&Nein', 'Diesen Rechner nicht neu starten'),
            [System.Management.Automation.Host.ChoiceDescription]::new('&Alle restlichen', 'Diesen und alle folgenden neu starten, auch mit angemeldeten Benutzern'),
            [System.Management.Automation.Host.ChoiceDescription]::new('Alle &ohne Benutzer', 'Diesen und alle folgenden nur neu starten, wenn niemand angemeldet ist'),
            [System.Management.Automation.Host.ChoiceDescription]::new('&Keine weiteren', 'Diesen und alle folgenden nicht neu starten')
        )
        foreach ($c in $candidates) {
            $userText = ''
            if ($c.LoggedOnUsers) { $userText = ' | ANGEMELDET: ' + $c.LoggedOnUsers }
            $desc = '{0}{1} | Uptime {2} | KB {3} | {4}{5}' -f $c.Name, $(if ($c.IsDC) { ' [DOMÄNENCONTROLLER]' } else { '' }), $c.UptimeBefore, $(if ($c.CumulativeKB) { $c.CumulativeKB } else { '-' }), $(if ($c.Note) { $c.Note } else { $StatusText[$c.Status] }), $userText
            if ($RebootMode -eq 'Always') {
                if ($c.LoggedOnUsers -and -not $RebootWithLoggedOnUsers) { $c.RebootDecision = 'Nein (Benutzer angemeldet)' }
                else { $c.RebootDecision = 'Ja' }
            }
            elseif ($answerAll -eq 'OhneBenutzer') {
                if ($c.LoggedOnUsers) { $c.RebootDecision = 'Nein (Benutzer angemeldet)' } else { $c.RebootDecision = 'Ja' }
            }
            elseif ($answerAll) {
                $c.RebootDecision = $answerAll
            }
            else {
                $sel = $Host.UI.PromptForChoice('Neustart?', $desc, $choices, 1)
                switch ($sel) {
                    0 { $c.RebootDecision = 'Ja' }
                    1 { $c.RebootDecision = 'Nein' }
                    2 { $c.RebootDecision = 'Ja';   $answerAll = 'Ja' }
                    3 {
                        $answerAll = 'OhneBenutzer'
                        if ($c.LoggedOnUsers) { $c.RebootDecision = 'Nein (Benutzer angemeldet)' } else { $c.RebootDecision = 'Ja' }
                    }
                    4 { $c.RebootDecision = 'Nein'; $answerAll = 'Nein' }
                }
            }
            # Wer "Ja" trotz angezeigter Benutzer wählt, erlaubt den Neustart mit Benutzern ausdrücklich.
            # Ohne angezeigte Benutzer wird der Neustart ausgelassen, falls sich bis dahin jemand anmeldet.
            if ($c.RebootDecision -eq 'Ja' -and ($c.LoggedOnUsers -or $RebootWithLoggedOnUsers)) { $c.AllowWithUsers = $true }
            if ($c.RebootDecision -eq 'Ja' -and -not $PSCmdlet.ShouldProcess($c.Name, 'Neustart')) { $c.RebootDecision = 'Nein (WhatIf)' }
            Write-Host ('  {0} -> {1}' -f $desc, $c.RebootDecision)
        }

        $selectedDCs = @($candidates | Where-Object { $_.IsDC -and $_.RebootDecision -eq 'Ja' })
        $allDCsOnline = @($targets | Where-Object { $_.IsDC -and $_.Phase -ne 'Offline' })
        if ($selectedDCs.Count -gt 0 -and $selectedDCs.Count -eq $allDCsOnline.Count) {
            Write-Warning 'Alle erreichbaren Domänencontroller sind ausgewählt. Sie werden nacheinander neu gestartet – der nächste erst, wenn der vorherige bestätigt zurück ist.'
        }

        #--- 10. Neustarts ausführen und verfolgen
        # Mitgliedsserver in Wellen (Größe MaxConcurrent, höchstens MaxPerHost je ESXi-Host)
        $rebootQueue = [System.Collections.Generic.List[object]]::new()
        foreach ($m in @($candidates | Where-Object { -not $_.IsDC -and $_.RebootDecision -eq 'Ja' })) { $rebootQueue.Add($m) }
        $wave = 0
        while ($rebootQueue.Count -gt 0) {
            $wave++
            $batch = @(Select-NextTargets -Queue $rebootQueue.ToArray() -Busy @() -Slots $MaxConcurrent)
            Write-Host ""
            Write-Host ('Neustart-Welle {0}: {1}' -f $wave, ($batch.Name -join ', ')) -ForegroundColor Cyan
            Start-RemoteRestart -Machines $batch
            Wait-RebootCompletion -Machines $batch
            foreach ($b in $batch) { [void]$rebootQueue.Remove($b) }
        }
        foreach ($dc in $selectedDCs) {
            Start-RemoteRestart -Machines @($dc)
            Wait-RebootCompletion -Machines @($dc)
            if ($dc.RebootState -ne 'Verified') {
                Write-Warning ('{0} nicht bestätigt zurück – weitere DC-Neustarts werden abgebrochen.' -f $dc.Name)
                foreach ($rest in @($selectedDCs | Where-Object { -not $_.RebootState })) { $rest.RebootDecision = 'Abgebrochen (vorheriger DC nicht zurück)' }
                break
            }
        }
    }
    elseif ($candidates.Count -gt 0) {
        Write-Section 'Neustart erforderlich (RebootMode Never)'
        $candidates | ForEach-Object { Write-Host ('  {0}' -f $_.Name) -ForegroundColor Yellow }
    }

    $stillPending = @($targets | Where-Object { $_.PendingAfter -or ($_.NeedsReboot -and $_.RebootState -ne 'Verified') })
    if ($stillPending.Count -gt 0) {
        Write-Host ""
        Write-Host ('Hinweis: {0} Rechner haben weiterhin einen ausstehenden Neustart oder wurden nicht neu gestartet. Ein zweiter Lauf findet ggf. Folge-Updates.' -f $stillPending.Count) -ForegroundColor Yellow
    }
}
catch {
    Write-Host ('ABBRUCH: {0}' -f $_.Exception.Message) -ForegroundColor Red
    throw
}
finally {
    #--- 11. Bericht
    if ((Get-Variable -Name targets -ErrorAction SilentlyContinue) -and $targets -and $targets.Count -gt 0) {
        $report = $targets | Sort-Object Name | Select-Object Name, Target, OS, EsxHost, LoggedOnUsers, OnBattery,
            @{ N = 'IsDC'; E = { $_.IsDC } }, Phase, Status, Detail, Note, WUSource, FreeGB,
            UptimeBefore, PendingBefore, Found, Selected, Installed, Failed, CumulativeKB,
            NeedsReboot, RebootDecision, RebootState,
            @{ N = 'BootBefore'; E = { if ($_.BootBefore) { $_.BootBefore.ToString('s') } else { '' } } },
            @{ N = 'BootAfter'; E = { if ($_.BootAfter) { $_.BootAfter.ToString('s') } else { '' } } },
            UptimeAfter, PendingAfter, KBMissing, StoppedServices,
            @{ N = 'Updates'; E = { (@($_.Updates | ForEach-Object { '{0} [{1}]' -f $_.KB, $(if ($_.Result) { $_.Result } elseif ($_.SkipReason) { $_.SkipReason } else { 'verfügbar' }) }) -join '; ') } }
        $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        $csv = $report | ConvertTo-Csv -NoTypeInformation -Delimiter ';'
        [System.IO.File]::WriteAllText(($logBase + '.csv'), ($csv -join "`r`n"), $utf8NoBom)
        $json = $targets | Sort-Object Name | ConvertTo-Json -Depth 6
        [System.IO.File]::WriteAllText(($logBase + '.json'), $json, $utf8NoBom)
        Write-Host ""
        Write-Host ('Bericht: {0}.csv / .json / .log' -f $logBase) -ForegroundColor Cyan
    }
    if ($transcriptStarted) { Stop-Transcript | Out-Null }
}
#endregion
