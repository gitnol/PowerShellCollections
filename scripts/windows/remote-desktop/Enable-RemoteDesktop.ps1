#Requires -Version 5.1
<#
.SYNOPSIS
    Aktiviert RDP auf einem oder mehreren Remote-Rechnern per WinRM, legt eigene Firewall-Regeln an und prueft, ob der Port lauscht und von hier erreichbar ist.
.DESCRIPTION
    Je Zielrechner:
      1. WinRM-Erreichbarkeit pruefen (Test-WSMan).
      2. Per Invoke-Command: RDP erlauben, NLA setzen, eigene Firewall-Regeln fuer TCP und UDP
         anlegen (idempotent), optional Benutzer/Gruppen in "Remote Desktop Users" aufnehmen,
         TermService starten und auf den Listener warten (bei Bedarf Dienst neu starten).
      3. Diagnose sammeln (GPO, Firewall-Profile, Dienst, Neustart ausstehend, Ereignisse ...).
      4. Von hier aus pruefen, ob der RDP-Port erreichbar ist, und Hinweise zur Ursache geben.
    Faellt ein Ziel aus, laeuft der Lauf fuer die uebrigen Ziele weiter; das Ziel erscheint mit Status.
.PARAMETER ComputerName
    Ein oder mehrere Zielrechner (FQDN empfohlen, damit Kerberos greift). Pflichtangabe.
.PARAMETER Credential
    Admin-Credentials fuer das Ziel (lokaler Admin noetig). Ohne Angabe wird eine vorhandene
    Variable $cred des Aufrufers verwendet, sonst per Get-Credential abgefragt. Es werden keine
    Passwoerter gespeichert.
.PARAMETER RemoteAddress
    Erlaubte Quelladressen fuer die Firewall-Regeln (Least Privilege). Standard: Any.
    Beispiel: -RemoteAddress '192.0.2.0/24','198.51.100.5'
    Ist ein Wert ungleich 'Any' gesetzt, werden die vordefinierten "Remote Desktop"-Regeln auf dem
    Ziel DEAKTIVIERT, weil sie sonst alle Quellen zulassen und die Einschraenkung aushebeln.
.PARAMETER RuleName
    Basisname der eigenen Firewall-Regeln. Angelegt werden "<RuleName> (TCP)" und "<RuleName> (UDP)".
    Eine vorhandene Regel, die genau <RuleName> heisst (Stand bis 1.2.0, nur TCP), wird dabei ersetzt.
.PARAMETER FirewallProfile
    Profile der eigenen Regeln. Standard: Domain, Private.
.PARAMETER RdpUser
    Optional: Benutzer oder Gruppen, die sich per RDP anmelden duerfen. Sie werden in die lokale
    Gruppe "Remote Desktop Users" (SID S-1-5-32-555, sprachunabhaengig) auf dem Ziel aufgenommen.
    Ohne diese Angabe koennen sich nur lokale Administratoren verbinden.
    Schreibweise: 'CONTOSO\RDP-Admins', 'CONTOSO\m.mustermann' oder 'm.mustermann@contoso.local'.
    Empfehlung: eine Domaenengruppe statt Einzelbenutzer. Bereits vorhandene Mitglieder bleiben unberuehrt.
.PARAMETER KillServiceProcess
    Nur wenn Restart-Service fehlschlaegt: beendet den Prozess von TermService hart
    und startet den Dienst neu. Passiert nur, wenn der Prozess keinen anderen Dienst hostet.
    Bestehende RDP-Sitzungen auf dem Ziel werden getrennt.
.PARAMETER NoNla
    NLA (Network Level Authentication) NICHT erzwingen. Standard ist: NLA wird erzwungen.
.PARAMETER ConnectTimeoutSeconds
    Wartezeit fuer den abschliessenden TCP-Test von hier aus. Standard: 3 Sekunden.
.PARAMETER PassThru
    Gibt die Ergebnisobjekte zusaetzlich in die Pipeline aus (fuer Export-Csv, Where-Object ...).
.PARAMETER WhatIf
    Prueft nur WinRM und zeigt an, was passieren wuerde (auf dem Ziel wird nichts geaendert).
.OUTPUTS
    Mit -PassThru: ein [pscustomobject] je Zielrechner (ComputerName, Status, PortErreichbar, Hinweis,
    danach die Diagnosefelder vom Ziel).
    Rueckgabecode: 0 = RDP-Port auf allen Zielen erreichbar, 1 = mindestens ein Ziel mit Fehler.
.EXAMPLE
    .\Enable-RemoteDesktop.ps1 -ComputerName srv01.contoso.local -Credential (Get-Credential)
.EXAMPLE
    .\Enable-RemoteDesktop.ps1 -ComputerName srv01.contoso.local -RemoteAddress '192.0.2.0/24' -RdpUser 'CONTOSO\RDP-Admins'
.EXAMPLE
    .\Enable-RemoteDesktop.ps1 -ComputerName srv01.contoso.local, srv02.contoso.local -PassThru |
        Where-Object Status -ne 'OK' | Select-Object ComputerName, Status, Hinweis
.NOTES
    Version: 1.3.0
    Changelog:
      1.3.0  Mehrere Zielrechner; ein ausgefallenes Ziel bricht den Lauf nicht mehr ab.
             Zusaetzliche UDP-Regel (RDP-UDP-Transport), Regeln heissen "<RuleName> (TCP|UDP)".
             Diagnose: blockiert eine GPO lokale Firewall-Regeln (AllowLocalFirewallRules=False)?
             -PassThru liefert nur noch Objekte (Format-List lief vorher in die Pipeline).
             Port-Test per TcpClient mit Timeout statt Test-NetConnection (kein Ping-Vorlauf).
             Timeouts fuer die WinRM-Sitzung, Set-StrictMode 3.0, Beispiele mit Platzhaltern.
      1.2.0  Parameter -RdpUser: nimmt Benutzer/Gruppen in "Remote Desktop Users" auf (idempotent).
             Diagnose: Zuweisung des Rechts "Anmelden ueber Remotedesktopdienste" (SeRemoteInteractiveLogonRight).
      1.1.0  Parameter -Credential, -FirewallProfile, -NoNla, -PassThru, -WhatIf.
             ComputerName ist Pflicht. Vordefinierte RDP-Regelgruppe wird bei eingeschraenktem
             -RemoteAddress deaktiviert. Rueckgabecode: 0 = Port erreichbar, 1 = Fehler/nicht erreichbar.
      1.0.0  Erste Fassung.
    Ab 1.1.0 nicht gegen echte Zielrechner getestet; 1.3.0 ist per Pester mit Mocks geprueft
    (tests/windows/remote-desktop/). Voraussetzung: WinRM auf dem Ziel, lokale Adminrechte.
    Bei IP-Adressen statt Namen greift Kerberos nicht (TrustedHosts bzw. HTTPS noetig).
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
[OutputType([pscustomobject])]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9\-\.]+$')]
    [string[]]$ComputerName,

    [System.Management.Automation.PSCredential]
    [System.Management.Automation.Credential()]
    $Credential,

    [ValidateNotNullOrEmpty()]
    [string[]]$RemoteAddress = @('Any'),

    [ValidatePattern('^[A-Za-z0-9\-\. \(\)]+$')]
    [string]$RuleName = 'RDP-In (Enable-RemoteDesktop)',

    [ValidateSet('Domain', 'Private', 'Public')]
    [string[]]$FirewallProfile = @('Domain', 'Private'),

    [ValidatePattern('^[\w\.\-\$ ]+(\\[\w\.\-\$ ]+|@[\w\.\-]+)?$')]
    [string[]]$RdpUser,

    [switch]$KillServiceProcess,

    [switch]$NoNla,

    [ValidateRange(1, 60)]
    [int]$ConnectTimeoutSeconds = 3,

    [switch]$PassThru
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

function Test-TcpPort {
    # TCP-Verbindungstest mit festem Timeout; anders als Test-NetConnection ohne Ping-Vorlauf.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$ComputerName,
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][int]$TimeoutMs
    )
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $task = $client.ConnectAsync($ComputerName, $Port)
        if (-not $task.Wait($TimeoutMs)) { return $false }
        return $client.Connected
    }
    catch {
        Write-Verbose "TCP-Test ${ComputerName}:$Port fehlgeschlagen: $($_.Exception.GetBaseException().Message)"
        return $false
    }
    finally {
        $client.Close()
    }
}

# Laeuft auf dem Zielrechner. Darf nichts aus diesem Repo voraussetzen.
$remoteScript = {
    param($RuleName, $RemoteAddress, $KillProcess, $RuleProfile, $RestrictSource, $EnforceNla, $RdpUser)
    $ErrorActionPreference = 'Stop'

    function Get-SafeValue {
        param([scriptblock]$Block)
        try { & $Block } catch { 'Fehler: ' + $_.Exception.Message }
    }

    $tsKey    = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    $rdpKey   = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp'
    $rdpGroup = '@FirewallAPI.dll,-28752'   # Regelgruppe "Remote Desktop" (sprachunabhaengig)
    $tcpName  = "$RuleName (TCP)"
    $udpName  = "$RuleName (UDP)"

    # RDP-Verbindungen erlauben (0 = erlaubt) und NLA je nach Vorgabe erzwingen
    Set-ItemProperty -Path $tsKey  -Name 'fDenyTSConnections' -Value 0 -Type DWord
    Set-ItemProperty -Path $rdpKey -Name 'UserAuthentication'  -Value ([int]$EnforceNla) -Type DWord

    # Tatsaechlich konfigurierten RDP-Port lesen (Standard 3389)
    $port = [int](Get-ItemProperty -Path $rdpKey).PortNumber

    # Vordefinierte Regelgruppe: bei Quelleinschraenkung aus, sonst an
    if ($RestrictSource) {
        Get-NetFirewallRule -Group $rdpGroup -ErrorAction SilentlyContinue | Disable-NetFirewallRule
        $gruppe = 'deaktiviert (Quelleinschraenkung aktiv)'
    }
    else {
        Get-NetFirewallRule -Group $rdpGroup -ErrorAction SilentlyContinue | Enable-NetFirewallRule
        $gruppe = 'aktiviert'
    }

    # Eigene Regeln neu anlegen (idempotent); $RuleName allein ist der Regelname bis 1.2.0
    foreach ($name in @($RuleName, $tcpName, $udpName)) {
        Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    }
    $beschreibung = 'Angelegt von Enable-RemoteDesktop.ps1 (PowerShellCollections).'
    foreach ($proto in 'TCP', 'UDP') {
        New-NetFirewallRule -DisplayName "$RuleName ($proto)" -Description $beschreibung `
            -Direction Inbound -Action Allow -Enabled True `
            -Protocol $proto -LocalPort $port `
            -Profile $RuleProfile `
            -RemoteAddress $RemoteAddress | Out-Null
    }

    # Optional: Benutzer/Gruppen in "Remote Desktop Users" aufnehmen (SID S-1-5-32-555, idempotent)
    $userOk     = @()
    $userFehler = @()
    if ($RdpUser) {
        $rdpGruppeName = (Get-LocalGroup -SID 'S-1-5-32-555').Name
        foreach ($u in $RdpUser) {
            try {
                Add-LocalGroupMember -Group $rdpGruppeName -Member $u -ErrorAction Stop
                $userOk += "$u (hinzugefuegt)"
            }
            catch {
                if ($_.FullyQualifiedErrorId -like 'MemberExists*') {
                    $userOk += "$u (war bereits Mitglied)"
                }
                else {
                    $userFehler += "${u}: " + $_.Exception.Message
                }
            }
        }
    }

    # Dienst sicherstellen (Fehler hier sind nicht fatal, Diagnose folgt unten)
    $startFehler = $null
    try {
        Set-Service -Name 'TermService' -StartupType Manual
        if ((Get-Service -Name 'TermService').Status -ne 'Running') {
            Start-Service -Name 'TermService'
        }
    }
    catch { $startFehler = $_.Exception.Message }

    # Auf Listener warten (max. 15 s), bei Ausbleiben TermService einmalig neu starten
    $listening     = $false
    $restarted     = $false
    $restartFehler = $null
    $killInfo      = $null
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        for ($i = 0; $i -lt 15; $i++) {
            if (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue) {
                $listening = $true
                break
            }
            Start-Sleep -Seconds 1
        }
        if ($listening) { break }

        if ($attempt -eq 1) {
            try {
                Restart-Service -Name 'TermService' -Force -ErrorAction Stop
                $restarted = $true
            }
            catch {
                $restartFehler = $_.Exception.Message
                if ($KillProcess) {
                    $svc    = Get-CimInstance Win32_Service -Filter "Name='TermService'"
                    $procId = [int]$svc.ProcessId
                    if ($procId -gt 0) {
                        $others = @(Get-CimInstance Win32_Service -Filter "ProcessId=$procId" | Where-Object { $_.Name -ne 'TermService' })
                        if ($others.Count -eq 0) {
                            Stop-Process -Id $procId -Force
                            Start-Sleep -Seconds 3
                            Start-Service -Name 'TermService'
                            $restarted = $true
                            $killInfo  = "Prozess $procId beendet, Dienst neu gestartet"
                        }
                        else {
                            $killInfo = "Prozess $procId NICHT beendet, hostet weitere Dienste: " + (($others | ForEach-Object { $_.Name }) -join ',')
                        }
                    }
                    else {
                        $killInfo = 'Keine Prozess-ID (Dienst haengt nicht in einem Prozess)'
                    }
                }
            }
        }
    }

    # Diagnose
    $gpoDeny  = (Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' -ErrorAction SilentlyContinue).fDenyTSConnections
    $profiles = Get-NetFirewallProfile | ForEach-Object { '{0}={1}' -f $_.Name, $_.Enabled }
    $tcpRule  = Get-NetFirewallRule -DisplayName $tcpName
    $udpRule  = Get-NetFirewallRule -DisplayName $udpName -ErrorAction SilentlyContinue
    $portF    = $tcpRule | Get-NetFirewallPortFilter
    $addrF    = $tcpRule | Get-NetFirewallAddressFilter
    $netProf  = (Get-NetConnectionProfile | ForEach-Object { '{0}={1}' -f $_.InterfaceAlias, $_.NetworkCategory }) -join '; '

    # Wirksame Richtlinie: AllowLocalFirewallRules=False (per GPO) heisst, lokal angelegte Regeln greifen nicht
    $activeProfiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction SilentlyContinue)
    $lokaleRegeln   = ($activeProfiles | ForEach-Object { '{0}={1}' -f $_.Name, $_.AllowLocalFirewallRules }) -join '; '
    $gpoSperrtLokal = @($activeProfiles | Where-Object { $RuleProfile -contains [string]$_.Name -and [string]$_.AllowLocalFirewallRules -eq 'False' }).Count -gt 0

    $svcInfo   = Get-SafeValue { Get-CimInstance Win32_Service -Filter "Name='TermService'" | ForEach-Object { 'State={0}; PID={1}; Start={2}' -f $_.State, $_.ProcessId, $_.StartMode } }
    $shared    = Get-SafeValue {
        $p = [int](Get-CimInstance Win32_Service -Filter "Name='TermService'").ProcessId
        if ($p -gt 0) { (Get-CimInstance Win32_Service -Filter "ProcessId=$p" | ForEach-Object { '{0}({1})' -f $_.Name, $_.State }) -join ', ' } else { 'kein Prozess' }
    }
    $depends   = Get-SafeValue { (Get-Service -Name 'TermService').RequiredServices  | ForEach-Object { '{0}={1}' -f $_.Name, $_.Status } }
    $dependent = Get-SafeValue { (Get-Service -Name 'TermService').DependentServices | ForEach-Object { '{0}={1}' -f $_.Name, $_.Status } }
    $os        = Get-SafeValue { Get-CimInstance Win32_OperatingSystem | ForEach-Object { '{0} (Build {1}); letzter Start: {2}' -f $_.Caption, $_.BuildNumber, $_.LastBootUpTime } }
    $pending   = Get-SafeValue {
        $r = @()
        if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $r += 'CBS' }
        if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $r += 'WindowsUpdate' }
        if ((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction SilentlyContinue).PendingFileRenameOperations) { $r += 'FileRename' }
        if ($r.Count -eq 0) { 'nein' } else { 'JA: ' + ($r -join ',') }
    }
    $rdpMitglieder = Get-SafeValue {
        $n = (Get-LocalGroup -SID 'S-1-5-32-555').Name
        $m = @(Get-LocalGroupMember -Group $n | ForEach-Object { $_.Name })
        if ($m.Count -eq 0) { '(leer) - nur lokale Administratoren duerfen sich per RDP anmelden' } else { $m -join '; ' }
    }
    $logonRecht = Get-SafeValue {
        $tmp = Join-Path $env:TEMP ('secedit_' + [guid]::NewGuid().ToString('N') + '.inf')
        try {
            secedit /export /cfg $tmp /areas USER_RIGHTS | Out-Null
            $line = Get-Content -Path $tmp | Where-Object { $_ -match '^SeRemoteInteractiveLogonRight' }
            if ($line) { ($line -replace '^SeRemoteInteractiveLogonRight\s*=\s*', '') } else { 'nicht gesetzt (Standard)' }
        }
        finally { Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue }
    }
    $sessions = Get-SafeValue { (qwinsta 2>&1 | ForEach-Object { ($_ -replace '\s+', ' ').Trim() }) -join ' | ' }
    $events   = Get-SafeValue {
        $ev = Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1, 2, 3; StartTime = (Get-Date).AddHours(-4) } -ErrorAction SilentlyContinue |
            Where-Object { $_.Message -match 'TermService|Remotedesktop|Remote Desktop|Terminal' } |
            Select-Object -First 5
        if ($ev) {
            ($ev | ForEach-Object { '{0:HH:mm:ss} ID{1}: {2}' -f $_.TimeCreated, $_.Id, (($_.Message -split '\r?\n')[0]) }) -join ' || '
        }
        else { 'keine Eintraege (letzte 4 h)' }
    }

    [pscustomobject]@{
        RdpPort                 = $port
        RdpErlaubt              = ((Get-ItemProperty $tsKey).fDenyTSConnections -eq 0)
        GpoVerbietetRdp         = ($gpoDeny -eq 1)
        NlaAktiv                = ((Get-ItemProperty $rdpKey).UserAuthentication -eq 1)
        PortLauscht             = $listening
        TermService             = [string](Get-Service -Name 'TermService').Status
        TermServiceNeuGestartet = $restarted
        StartFehler             = $startFehler
        RestartFehler           = $restartFehler
        KillErgebnis            = $killInfo
        DienstDetails           = $svcInfo
        DienstProzessTeilt      = $shared
        DienstBenoetigt         = ($depends -join '; ')
        DienstAbhaengige        = ($dependent -join '; ')
        EigeneRegelAktiv        = ([string]$tcpRule.Enabled -eq 'True')
        EigeneUdpRegelAktiv     = ($null -ne $udpRule -and [string]$udpRule.Enabled -eq 'True')
        RegelPort               = [string]$portF.LocalPort
        RegelQuelle             = ($addrF.RemoteAddress -join ',')
        RegelProfile            = [string]$tcpRule.Profile
        VordefinierteGruppe     = $gruppe
        LokaleRegelnErlaubt     = $lokaleRegeln
        GpoSperrtLokaleRegeln   = $gpoSperrtLokal
        RdpBenutzerErgebnis     = ($userOk -join '; ')
        RdpBenutzerFehler       = ($userFehler -join '; ')
        RdpGruppeMitglieder     = $rdpMitglieder
        LogonRechtRdpSids       = $logonRecht
        NetzwerkProfilAktiv     = $netProf
        FirewallProfile         = ($profiles -join '; ')
        BetriebssystemUndStart  = $os
        NeustartAusstehend      = $pending
        RdpSitzungenQwinsta     = $sessions
        SystemEreignisse        = $events
    }
}

# Credential ermitteln: Parameter > vorhandene Variable $cred des Aufrufers > Abfrage
if (-not $Credential -or $Credential -eq [System.Management.Automation.PSCredential]::Empty) {
    $callerCred = Get-Variable -Name 'cred' -ValueOnly -ErrorAction SilentlyContinue
    if ($callerCred -is [System.Management.Automation.PSCredential]) {
        $Credential = $callerCred
    }
    else {
        $Credential = Get-Credential -Message "Admin-Credentials fuer $($ComputerName -join ', ')"
    }
}

$restrictSource = -not ($RemoteAddress.Count -eq 1 -and $RemoteAddress[0] -eq 'Any')
$sessionOption  = New-PSSessionOption -OpenTimeout 30000 -OperationTimeout 300000
$remoteArgs     = @($RuleName, $RemoteAddress, $KillServiceProcess.IsPresent, $FirewallProfile, $restrictSource, (-not $NoNla.IsPresent), $RdpUser)
$aktion         = "RDP aktivieren (Port, Firewall-Regeln '$RuleName (TCP|UDP)', Quelle: $($RemoteAddress -join ','))" +
                  $(if ($RdpUser) { '; RDP-Benutzer: ' + ($RdpUser -join ',') } else { '' })
$ergebnisse     = New-Object System.Collections.Generic.List[object]

foreach ($computer in $ComputerName) {

    # 1. Erreichbarkeit WinRM pruefen
    try {
        Test-WSMan -ComputerName $computer -Credential $Credential -Authentication Default -ErrorAction Stop | Out-Null
        Write-Host "[OK] WinRM erreichbar auf $computer"
    }
    catch {
        Write-Host "[FEHLER] WinRM auf $computer nicht erreichbar: $($_.Exception.Message)" -ForegroundColor Red
        $ergebnisse.Add([pscustomobject]@{
                ComputerName   = $computer
                Status         = 'WinRMFehler'
                PortErreichbar = $false
                Hinweis        = $_.Exception.Message
            })
        continue
    }

    if (-not $PSCmdlet.ShouldProcess($computer, $aktion)) {
        continue
    }

    # 2. RDP remote aktivieren, Firewall-Regeln anlegen, Listener pruefen, Diagnose sammeln
    try {
        # Nur das Ergebnisobjekt (letzte Ausgabe) zaehlt, falls ein Befehl auf dem Ziel doch etwas ausgibt
        $remote = Invoke-Command -ComputerName $computer -Credential $Credential -SessionOption $sessionOption `
            -ScriptBlock $remoteScript -ArgumentList $remoteArgs -ErrorAction Stop |
            Select-Object -Last 1
        if (-not $remote) { throw 'Keine Rueckgabe vom Zielrechner.' }
    }
    catch {
        Write-Host "[FEHLER] $computer : $($_.Exception.Message)" -ForegroundColor Red
        $ergebnisse.Add([pscustomobject]@{
                ComputerName   = $computer
                Status         = 'Fehler'
                PortErreichbar = $false
                Hinweis        = $_.Exception.Message
            })
        continue
    }

    # 3. Von hier aus pruefen und Hinweise ableiten
    $port      = [int]$remote.RdpPort
    $reachable = Test-TcpPort -ComputerName $computer -Port $port -TimeoutMs ($ConnectTimeoutSeconds * 1000)
    $hinweise  = New-Object System.Collections.Generic.List[string]
    if (-not $reachable) {
        if ($restrictSource) {
            $hinweise.Add("Quelleinschraenkung aktiv ($($RemoteAddress -join ',')): Test von einer erlaubten Adresse wiederholen.")
        }
        if ($remote.GpoVerbietetRdp) {
            $hinweise.Add('Eine GPO verbietet RDP (fDenyTSConnections=1 unter Policies).')
        }
        elseif (-not $remote.PortLauscht) {
            $hinweise.Add('Der Listener lauscht auf dem Ziel nicht. Siehe RestartFehler, NeustartAusstehend und SystemEreignisse.')
            if ($remote.RestartFehler -and -not $KillServiceProcess) {
                $hinweise.Add('Dienst laesst sich nicht stoppen. Mit -KillServiceProcess erneut ausfuehren oder Ziel neu starten.')
            }
        }
        elseif ($remote.GpoSperrtLokaleRegeln) {
            $hinweise.Add('Eine GPO laesst lokale Firewall-Regeln nicht zu (AllowLocalFirewallRules=False): Freigabe muss per GPO kommen.')
        }
        else {
            $hinweise.Add('Ziel lauscht, aber Verkehr kommt nicht an: Netzwerkprofil, Quelladresse der Regel oder Netz-Firewall pruefen.')
        }
    }
    if ($remote.RdpBenutzerFehler) {
        $hinweise.Add("RDP-Benutzer nicht aufgenommen: $($remote.RdpBenutzerFehler)")
    }

    $eintrag = [ordered]@{
        ComputerName   = $computer
        Status         = $(if ($reachable) { 'OK' } else { 'NichtErreichbar' })
        PortErreichbar = $reachable
        Hinweis        = ($hinweise -join ' ')
    }
    foreach ($prop in $remote.PSObject.Properties) {
        if ($prop.Name -notin 'PSComputerName', 'RunspaceId', 'PSShowComputerName') {
            $eintrag[$prop.Name] = $prop.Value
        }
    }
    $objekt = [pscustomobject]$eintrag
    $ergebnisse.Add($objekt)

    # 4. Ausgabe je Ziel (nur Anzeige, nicht in die Pipeline)
    $objekt | Format-List | Out-Host
    if ($reachable) {
        Write-Host "[OK] RDP-Port $port auf $computer ist erreichbar" -ForegroundColor Green
    }
    else {
        Write-Host "[WARNUNG] RDP-Port $port auf $computer von hier nicht erreichbar" -ForegroundColor Yellow
    }
    foreach ($h in $hinweise) {
        Write-Host "  -> $h" -ForegroundColor Yellow
    }
}

if ($ComputerName.Count -gt 1 -and $ergebnisse.Count -gt 0) {
    $ergebnisse | Format-Table ComputerName, Status, PortErreichbar, Hinweis -AutoSize -Wrap | Out-Host
}

if ($PassThru) { $ergebnisse }

$fehler = @($ergebnisse | Where-Object { $_.Status -ne 'OK' }).Count
exit ([int]($fehler -gt 0))
