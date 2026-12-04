<#
.SYNOPSIS
    Tests fuer Enable-RemoteDesktop.ps1 ohne echte Zielrechner: Test-WSMan und Invoke-Command
    sind gemockt, der TCP-Test laeuft gegen nicht aufloesbare .invalid-Namen.
#>

BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot '../../../scripts/windows/remote-desktop/Enable-RemoteDesktop.ps1'
    $script:Cred = [pscredential]::new('CONTOSO\admin', (New-Object System.Security.SecureString))

    function New-FakeRemoteResult {
        [pscustomobject]@{
            PSComputerName        = 'srv02.invalid'
            RunspaceId            = [guid]::NewGuid()
            RdpPort               = 3389
            GpoVerbietetRdp       = $false
            PortLauscht           = $true
            RestartFehler         = $null
            GpoSperrtLokaleRegeln = $false
            RdpBenutzerFehler     = ''
        }
    }
}

Describe 'Enable-RemoteDesktop.ps1 (Syntax und Parameter)' {

    It 'hat keine PSScriptAnalyzer-Befunde der Stufe Error oder ParseError' {
        # -Severity ParseError ist in PSScriptAnalyzer 1.25.0 wirkungslos - deshalb selbst filtern
        $befunde = @(Invoke-ScriptAnalyzer -Path $script:ScriptPath | Where-Object Severity -in 'Error', 'ParseError')
        $befunde | Should -BeNullOrEmpty -Because (($befunde | ForEach-Object { "$($_.RuleName) Zeile $($_.Line)" }) -join '; ')
    }

    It 'nimmt mehrere Rechner an und unterstuetzt -WhatIf' {
        $cmd = Get-Command $script:ScriptPath
        $cmd.Parameters['ComputerName'].ParameterType | Should -Be ([string[]])
        $cmd.Parameters.Keys | Should -Contain 'WhatIf'
    }
}

Describe 'Enable-RemoteDesktop.ps1 (Ablauf mit Mocks)' {

    BeforeEach {
        Mock Write-Host {}
        Mock Out-Host {}
        Mock Get-Credential { throw 'Get-Credential darf im Test nicht aufgerufen werden' }
    }

    It 'meldet ein Ziel ohne WinRM als WinRMFehler und ruft Invoke-Command nicht auf' {
        Mock Test-WSMan { throw 'WinRM nicht erreichbar' }
        Mock Invoke-Command { New-FakeRemoteResult }

        $out = & $script:ScriptPath -ComputerName 'srv01.invalid' -Credential $script:Cred -PassThru

        $LASTEXITCODE | Should -Be 1
        $out.Status | Should -Be 'WinRMFehler'
        Should -Invoke Invoke-Command -Times 0 -Exactly
    }

    It 'bricht bei einem ausgefallenen Ziel nicht ab, sondern bearbeitet die uebrigen' {
        Mock Test-WSMan { throw 'WinRM nicht erreichbar' } -ParameterFilter { $ComputerName -eq 'srv01.invalid' }
        Mock Test-WSMan {}
        Mock Invoke-Command { New-FakeRemoteResult }

        $out = @(& $script:ScriptPath -ComputerName 'srv01.invalid', 'srv02.invalid' -Credential $script:Cred -PassThru)

        $out.Count | Should -Be 2
        $out[0].Status | Should -Be 'WinRMFehler'
        $out[1].ComputerName | Should -Be 'srv02.invalid'
        $out[1].Status | Should -Be 'NichtErreichbar'
        $out[1].Hinweis | Should -Match 'Verkehr kommt nicht an'
        Should -Invoke Invoke-Command -Times 1 -Exactly
    }

    It 'liefert mit -PassThru nur Ergebnisobjekte, keine Formatierungsobjekte' {
        Mock Test-WSMan {}
        Mock Invoke-Command { New-FakeRemoteResult }

        $out = @(& $script:ScriptPath -ComputerName 'srv02.invalid' -Credential $script:Cred -PassThru)

        $out.Count | Should -Be 1
        $out[0] | Should -BeOfType [pscustomobject]
        $out[0].PSObject.Properties.Name | Should -Not -Contain 'RunspaceId'
        $out[0].PSObject.Properties.Name | Should -Contain 'RdpPort'
    }

    It 'gibt ohne -PassThru nichts in die Pipeline aus' {
        Mock Test-WSMan {}
        Mock Invoke-Command { New-FakeRemoteResult }

        $out = & $script:ScriptPath -ComputerName 'srv02.invalid' -Credential $script:Cred

        $out | Should -BeNullOrEmpty
    }

    It 'aendert mit -WhatIf nichts auf dem Ziel' {
        Mock Test-WSMan {}
        Mock Invoke-Command { New-FakeRemoteResult }

        $out = & $script:ScriptPath -ComputerName 'srv02.invalid' -Credential $script:Cred -WhatIf -PassThru

        $out | Should -BeNullOrEmpty
        $LASTEXITCODE | Should -Be 0
        Should -Invoke Invoke-Command -Times 0 -Exactly
    }

    It 'meldet die Quelleinschraenkung an das Ziel und im Hinweis' {
        Mock Test-WSMan {}
        Mock Invoke-Command { New-FakeRemoteResult }

        $out = & $script:ScriptPath -ComputerName 'srv02.invalid' -Credential $script:Cred -RemoteAddress '192.0.2.0/24' -PassThru

        Should -Invoke Invoke-Command -Times 1 -Exactly -ParameterFilter { $ArgumentList[4] -eq $true }
        $out.Hinweis | Should -Match 'Quelleinschraenkung aktiv'
    }

    It 'nennt eine GPO, die lokale Firewall-Regeln sperrt' {
        Mock Test-WSMan {}
        Mock Invoke-Command {
            $r = New-FakeRemoteResult
            $r.GpoSperrtLokaleRegeln = $true
            $r
        }

        $out = & $script:ScriptPath -ComputerName 'srv02.invalid' -Credential $script:Cred -PassThru

        $out.Hinweis | Should -Match 'AllowLocalFirewallRules'
    }

    It 'nimmt die Variable $cred des Aufrufers, wenn -Credential fehlt' {
        Mock Test-WSMan {}
        Mock Invoke-Command { New-FakeRemoteResult }
        $cred = $script:Cred

        & $script:ScriptPath -ComputerName 'srv02.invalid' | Out-Null

        Should -Invoke Get-Credential -Times 0 -Exactly
        Should -Invoke Invoke-Command -Times 1 -Exactly -ParameterFilter { $Credential.UserName -eq 'CONTOSO\admin' }
    }
}
