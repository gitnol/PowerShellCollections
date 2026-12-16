<#
.SYNOPSIS
    Vergleicht die Gruppenmitgliedschaften zweier AD-Benutzer.

.DESCRIPTION
    Stellt gegenueber, welche Gruppen beide Benutzer haben und welche nur einer
    hat. Benutzer koennen als Parameter uebergeben werden (Name oder
    SamAccountName, Teilbegriffe erlaubt) oder werden interaktiv abgefragt.

    Der typische Anwendungsfall: ein neuer Mitarbeiter soll dieselben Rechte
    bekommen wie ein bestehender, oder es ist unklar, warum einer von beiden
    auf etwas zugreifen kann und der andere nicht.

    Nur lesend. Die Suche laeuft serverseitig per LDAP-Filter (kein
    Get-ADUser -Filter * ueber alle Benutzer) und die Gruppennamen werden aus
    den Distinguished Names gelesen (kein Get-ADGroup je Gruppe).

.PARAMETER User1
    Name oder SamAccountName des ersten Benutzers.

.PARAMETER User2
    Name oder SamAccountName des zweiten Benutzers.

.PARAMETER Nested
    Berücksichtigt auch verschachtelte Gruppen (rekursiv, per LDAP-Chain-Regel).
    Ohne den Schalter werden nur direkte Mitgliedschaften verglichen.

.PARAMETER OnlyDifferences
    Blendet die gemeinsamen Gruppen aus.

.PARAMETER Grid
    Zeigt das Ergebnis zusaetzlich in Out-GridView.

.EXAMPLE
    .\Compare-ADUserGroup.ps1 -User1 h.speckenwirth -User2 c.tauras -OnlyDifferences

.OUTPUTS
    Objekte mit den Eigenschaften Gruppe und Status (Beide, Nur <User1>, Nur <User2>).
#>
[CmdletBinding()]
param(
    [string]$User1,
    [string]$User2,
    [switch]$Nested,
    [switch]$OnlyDifferences,
    [switch]$Grid
)

Import-Module ActiveDirectory -ErrorAction Stop

function ConvertTo-LdapEscaped([string]$Text) {
    # Sonderzeichen nach RFC 4515 maskieren, Sternchen bleiben als Wildcard
    $Text.Replace('\', '\5c').Replace('(', '\28').Replace(')', '\29').Replace([string][char]0, '\00')
}

function Select-ADUserInteractive([string]$Search, [string]$Title) {
    $term = ConvertTo-LdapEscaped $Search.Trim('*')
    $ldap = "(&(objectCategory=person)(objectClass=user)(|(sAMAccountName=*$term*)(name=*$term*)))"
    $found = @(Get-ADUser -LDAPFilter $ldap -Properties MemberOf, PrimaryGroup)

    switch ($found.Count) {
        0 { throw "Kein Benutzer gefunden fuer '$Search'." }
        1 { return $found[0] }
        default {
            # Exakter Treffer auf SamAccountName gewinnt ohne Rueckfrage
            $exact = @($found | Where-Object SamAccountName -eq $Search.Trim('*'))
            if ($exact.Count -eq 1) { return $exact[0] }
            if (Get-Command Out-GridView -ErrorAction SilentlyContinue) {
                $pick = $found | Select-Object Name, SamAccountName, Enabled, DistinguishedName |
                    Out-GridView -Title $Title -PassThru -OutVariable null
                if (-not $pick) { throw "Keine Auswahl getroffen fuer '$Search'." }
                return $found | Where-Object DistinguishedName -eq @($pick)[0].DistinguishedName
            }
            throw "'$Search' ist nicht eindeutig ($($found.SamAccountName -join ', '))."
        }
    }
}

function Get-GroupNameSet($User, [bool]$Recursive) {
    $set = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($Recursive) {
        $groups = Get-ADGroup -LDAPFilter "(member:1.2.840.113556.1.4.1941:=$($User.DistinguishedName))"
        foreach ($g in $groups) { [void]$set.Add($g.Name) }
    }
    else {
        foreach ($dn in $User.MemberOf) {
            # erster RDN, maskierte Kommas (\,) beachten
            if ($dn -match '^CN=((?:[^,\\]|\\.)+),') { [void]$set.Add(($Matches[1] -replace '\\(.)', '$1')) }
        }
    }
    # Primaere Gruppe (z.B. Domaenen-Benutzer) steht nie in MemberOf
    if ($User.PrimaryGroup -match '^CN=((?:[^,\\]|\\.)+),') { [void]$set.Add($Matches[1]) }
    , $set
}

if (-not $User1) { $User1 = Read-Host 'Bitte Benutzer 1 eingeben (Name oder SamAccountName)' }
if (-not $User2) { $User2 = Read-Host 'Bitte Benutzer 2 eingeben (Name oder SamAccountName)' }

$u1 = Select-ADUserInteractive $User1 'Benutzer 1 waehlen'
$u2 = Select-ADUserInteractive $User2 'Benutzer 2 waehlen'

$mode = if ($Nested) { 'inkl. verschachtelter Gruppen' } else { 'direkte Mitgliedschaften' }
Write-Host ("{0} ({1}) <-> {2} ({3}) - {4}" -f $u1.Name, $u1.SamAccountName, $u2.Name, $u2.SamAccountName, $mode) -ForegroundColor Green

$g1 = Get-GroupNameSet $u1 $Nested.IsPresent
$g2 = Get-GroupNameSet $u2 $Nested.IsPresent

$only1 = "Nur $($u1.SamAccountName)"
$only2 = "Nur $($u2.SamAccountName)"
$result = foreach ($name in ($g1 + $g2 | Sort-Object -Unique)) {
    $status = if ($g1.Contains($name) -and $g2.Contains($name)) { 'Beide' }
              elseif ($g1.Contains($name)) { $only1 } else { $only2 }
    [pscustomobject]@{ Gruppe = $name; Status = $status }
}

$both = @($result | Where-Object Status -eq 'Beide').Count
Write-Host ("Gruppen: {0}={1}, {2}={3}, gemeinsam={4}, nur {0}={5}, nur {2}={6} -> {7}" -f `
        $u1.SamAccountName, $g1.Count, $u2.SamAccountName, $g2.Count, $both,
        ($g1.Count - $both), ($g2.Count - $both),
        $(if ($g1.Count -eq $both -and $g2.Count -eq $both) { 'IDENTISCH' } else { 'NICHT identisch' })) -ForegroundColor Cyan

if ($OnlyDifferences) { $result = $result | Where-Object Status -ne 'Beide' }
$result = $result | Sort-Object Status, Gruppe
if ($Grid) { $result | Out-GridView -Title "$($u1.Name) <-> $($u2.Name)" }
$result
