<#
.SYNOPSIS
    Sammelt Sperr- und Entsperrvorgaenge sowie An- und Abmeldungen eines
    Rechners aus dem Sicherheitsprotokoll.

.DESCRIPTION
    Wertet die Events 4800 (gesperrt), 4801 (entsperrt), 4624 (Anmeldung),
    4625 (fehlgeschlagen) und 4647 (Abmeldung) aus. Benutzer, Anmeldetyp und
    Sitzungs-ID werden direkt aus den XML-Feldern der Events gelesen (nicht
    aus dem Meldungstext) und sind damit sprachunabhaengig.

    Standardmaessig nur die letzten 2 Tage und nur interaktive Anmeldetypen
    (2 Konsole, 7 Entsperren, 10 RDP, 11 zwischengespeichert). Mit
    -AlleAnmeldetypen kommen Dienst-, Netzwerk- und Batch-Anmeldungen dazu.

.PARAMETER Computer
    Zielrechner. Standard: lokaler Rechner.

.PARAMETER Benutzer
    Nur Events dieses Kontos (z. B. 'm.mustermann'). Ohne Angabe alle Konten.

.PARAMETER Tage
    Zeitraum in Tagen rueckwirkend. Standard 2.

.PARAMETER MaxEvents
    Obergrenze je Protokoll. Standard 9999.

.PARAMETER AlleAnmeldetypen
    Auch nicht-interaktive 4624-Anmeldungen ausgeben.

.PARAMETER GridView
    Ausgabe in Out-GridView statt als Objekte.

.EXAMPLE
    . .\Get-WorkstationUnlockEvents.ps1
    Get-EventDetails -Benutzer 'm.mustermann' -Tage 1 | Format-Table -AutoSize

.NOTES
    Das Sicherheitsprotokoll ist nur mit Administratorrechten lesbar.

    Beide Events 4800/4801 muessen ueber die Ueberwachungsrichtlinie
    "Anmelden/Abmelden -> Andere Anmelde-/Abmeldeereignisse" aktiviert sein;
    per Vorgabe sind sie es nicht. Ohne sie erscheinen nur Anmeldungen.

    Das Skript fuehrt beim Laden nichts aus (Dot-Sourcing ist gefahrlos).
#>

[CmdletBinding()]
param (
    [string]$Computer = $env:COMPUTERNAME,
    [string]$Benutzer,
    [int]$Tage = 2,
    [int]$MaxEvents = 9999,
    [switch]$AlleAnmeldetypen,
    [switch]$GridView
)

function Get-EventDetails {
    [CmdletBinding()]
    param (
        [string]$Computer = $env:COMPUTERNAME,

        [string]$Benutzer,

        [int]$Tage = 2,

        [int]$MaxEvents = 9999,

        [switch]$AlleAnmeldetypen,

        [switch]$GridView
    )

    $start = (Get-Date).AddDays(-$Tage)
    $interaktiv = '2', '7', '10', '11'

    $bezeichnung = @{
        4624 = 'Anmeldung'
        4625 = 'Anmeldung fehlgeschlagen'
        4647 = 'Abmeldung'
        4800 = 'Gesperrt'
        4801 = 'Entsperrt'
    }

    $getParams = @{
        FilterHashtable = @{ LogName = 'Security'; Id = 4800, 4801, 4624, 4625, 4647; StartTime = $start }
        MaxEvents       = $MaxEvents
        ErrorAction     = 'Stop'
    }
    if ($Computer -and $Computer -ne $env:COMPUTERNAME) { $getParams.ComputerName = $Computer }

    try {
        $eventsSecurity = Get-WinEvent @getParams
    }
    catch [System.Exception] {
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') {
            Write-Warning "Keine passenden Events im Sicherheitsprotokoll von $Computer (Zeitraum $Tage Tage). Ohne Administratorrechte meldet Windows ebenfalls 'keine Events'."
            $eventsSecurity = @()
        }
        else {
            throw "Sicherheitsprotokoll von $Computer nicht lesbar (Administratorrechte?): $($_.Exception.Message)"
        }
    }

    $securityDetails = foreach ($e in $eventsSecurity) {
        $daten = @{}
        foreach ($n in ([xml]$e.ToXml()).Event.EventData.Data) { $daten[$n.Name] = $n.'#text' }

        $konto = $daten['TargetUserName']
        if ($Benutzer -and $konto -ne $Benutzer) { continue }

        if ($e.Id -eq 4624 -and -not $AlleAnmeldetypen -and $daten['LogonType'] -notin $interaktiv) { continue }

        [PSCustomObject]@{
            MachineName = $e.MachineName
            EventID     = $e.Id
            Ereignis    = $bezeichnung[[int]$e.Id]
            TimeCreated = $e.TimeCreated
            Kontoname   = $konto
            Kontodomäne = $daten['TargetDomainName']
            LogonTyp    = $daten['LogonType']
            SitzungsID  = $daten['TargetLogonId']
        }
    }

    $ergebnis = $securityDetails | Sort-Object TimeCreated

    if ($GridView) {
        $ergebnis | Out-GridView -Title "Security Events - $Computer"
    }
    else {
        $ergebnis
    }
}

# Direkter Start (.\Get-WorkstationUnlockEvents.ps1 -Benutzer 'm.mustermann') fuehrt
# die Abfrage aus; beim Dot-Sourcing (. .\...ps1) wird nur die Funktion geladen.
if ($MyInvocation.InvocationName -ne '.') {
    $ergebnis = Get-EventDetails @PSBoundParameters
    if ($GridView) { $ergebnis } else { $ergebnis | Format-Table -AutoSize }
}

# Beispielaufruf (als Administrator):
# Get-EventDetails -Benutzer 'm.mustermann' -Tage 2 | Format-Table -AutoSize
# Get-EventDetails -Computer 'RemotePCName' -GridView


# | Event ID | Bedeutung                                                                                                                                   |
# | -------- | ------------------------------------------------------------------------------------------------------------------------------------------- |
# | **41**   | Unerwartetes Herunterfahren („Kernel-Power“): System wurde ohne regulären Shutdown neu gestartet (z. B. Stromausfall, Absturz).             |
# | **1074** | Geplantes Herunterfahren oder Neustart durch Benutzer oder Anwendung (z. B. Windows Update, Benutzeraktion).                                |
# | **1076** | Manuelles Herunterfahren mit Angabe eines Grundes (Shutdown durch Administrator z. B. über RDP mit Grund).                                  |
# | **6005** | Der Ereignisprotokollierungsdienst wurde gestartet – entspricht sinngemäß einem "Systemstart" (Eventlog = „Start“).                         |
# | **6006** | Der Ereignisprotokollierungsdienst wurde ordnungsgemäß beendet – entspricht sinngemäß einem "regulären Herunterfahren" (Eventlog = „Stop“). |
# | **6008** | Unerwartetes Herunterfahren – z. B. Stromverlust, Crash, keine reguläre 6006 vor dem Neustart.                                              |
# | **6009** | Anzeige der verwendeten BIOS-Version bzw. Prozessorinformationen beim Systemstart.                                                          |
# | **6013** | Systemlaufzeit (Uptime) seit dem letzten Neustart in Sekunden – selten verwendet.                                                           |

# | Event ID | Bedeutung                                                                      |
# | -------- | ------------------------------------------------------------------------------ |
# | **4800** | Workstation wurde gesperrt (z. B. Benutzer sperrt per Windows+L oder Timeout). |
# | **4801** | Workstation wurde entsperrt (Benutzer hat sich nach Sperre wieder angemeldet). |
# | **4624** | Erfolgreiche Anmeldung (Logon).                                                |
# | **4625** | Fehlgeschlagene Anmeldung.                                                     |
# | **4647** | Benutzer hat sich explizit abgemeldet.                                         |
# | **4634** | Eine Anmeldungssitzung wurde beendet (z. B. durch Abmeldung oder Timeout).     |
# | **4672** | Spezielle Rechte wurden zugewiesen bei Anmeldung (z. B. Admin-Anmeldung).      |
# | **4778** | RDP-Sitzung wurde wieder verbunden (Reconnect).                                |
# | **4779** | RDP-Sitzung wurde getrennt (Disconnect).                                       |
# | **4768** | Kerberos-TGT wurde angefordert (Initiale Anmeldung bei AD).                    |
# | **4769** | Kerberos-Ticket für Dienst wurde angefordert.                                  |
# | **4776** | NTLM-Anmeldeversuch.                                                           |
# | **4964** | Sichere Anmeldung über Credential Manager.                                     |
