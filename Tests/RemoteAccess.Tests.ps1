$ErrorActionPreference = 'Stop'

$root = Split-Path $PSScriptRoot -Parent
$hostSetupPath = Join-Path $root 'Environment\ENVIRONMENT-MONEY-INSTALL\setup-remote-host.ps1'
$clientSetupPath = Join-Path $root 'Environment\ENVIRONMENT-MONEY-INSTALL\setup-remote-client.ps1'

function Assert($Condition, [string]$Message) {
    if (-not $Condition) { throw "FAIL: $Message" }
}

function Get-FunctionDefinitionsFromScript {
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string[]]$FunctionNames
    )
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$tokens, [ref]$errors)
    Assert ($errors.Count -eq 0) "parser errors in ${ScriptPath}: $($errors -join '; ')"
    foreach ($name in $FunctionNames) {
        $definition = @($ast.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq $name
        })
        Assert ($definition.Count -eq 1) "expected one $name definition in $ScriptPath"
        $definition[0].Extent.Text
    }
}

foreach ($def in (Get-FunctionDefinitionsFromScript -ScriptPath $hostSetupPath -FunctionNames @('New-HerdrSshdConfig'))) {
    . ([scriptblock]::Create($def))
}

# --- Host tests ---
$sshdConfig = New-HerdrSshdConfig -Directory 'C:\Users\demo\AppData\Local\CiEnvironment\HerdrSshd' -Addresses @('192.168.111.8')
Assert ($sshdConfig -match '(?m)^ClientAliveInterval 30\r?$') 'New-HerdrSshdConfig must set ClientAliveInterval 30'
Assert ($sshdConfig -match '(?m)^ClientAliveCountMax 3\r?$') 'New-HerdrSshdConfig must set ClientAliveCountMax 3'
Assert ($sshdConfig -match '(?m)^Port 2222\r?$') 'New-HerdrSshdConfig must keep Port 2222'
Assert ($sshdConfig -match '(?m)^ListenAddress 192\.168\.111\.8\r?$') 'New-HerdrSshdConfig must keep ListenAddress'
Assert ($sshdConfig -match '(?m)^PubkeyAuthentication yes\r?$') 'New-HerdrSshdConfig must keep PubkeyAuthentication yes'
Assert ($sshdConfig -match '(?m)^PasswordAuthentication no\r?$') 'New-HerdrSshdConfig must keep PasswordAuthentication no'

# --- Client tests ---
$clientTokens = $null; $clientErrors = $null
$clientAst = [Management.Automation.Language.Parser]::ParseFile($clientSetupPath, [ref]$clientTokens, [ref]$clientErrors)
Assert ($clientErrors.Count -eq 0) "parser errors in ${clientSetupPath}: $($clientErrors -join '; ')"
$topParams = @($clientAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
Assert ($topParams -contains 'SplitDnsSuffix') 'setup-remote-client.ps1 top-level param must declare SplitDnsSuffix'
Assert ($topParams -contains 'SplitDnsServer') 'setup-remote-client.ps1 top-level param must declare SplitDnsServer'

. $clientSetupPath

# 1. SSH Keepalive + saved-host round-trip
$managedSsh = Get-RemoteClientManagedConfig -HostAddresses ([ordered]@{ 'money-pc' = '192.168.111.8'; 'money-lp3' = '192.168.111.28' }) -User 'DOMAIN\demo'
Assert ($managedSsh -match '(?ms)^Host money-pc\r?\n.*?^[ \t]+ServerAliveInterval 15\r?\n.*?^[ \t]+ServerAliveCountMax 4\r?\n') 'money-pc block must include ServerAliveInterval 15 and ServerAliveCountMax 4'
Assert ($managedSsh -match '(?ms)^Host money-lp3\r?\n.*?^[ \t]+ServerAliveInterval 15\r?\n.*?^[ \t]+ServerAliveCountMax 4\r?\n') 'money-lp3 block must include ServerAliveInterval 15 and ServerAliveCountMax 4'
$roundTrip = Get-RemoteClientSavedHostSettings $managedSsh
Assert ($roundTrip.HostAddresses['money-pc'] -eq '192.168.111.8') 'saved host parser must preserve money-pc IP'
Assert ($roundTrip.HostAddresses['money-lp3'] -eq '192.168.111.28') 'saved host parser must preserve money-lp3 IP'
Assert ($roundTrip.SshUser -eq 'DOMAIN\demo') 'saved host parser must preserve SSH user'

# Isolated fixture harness for Invoke-RemoteClientSetup
$script:FixtureState = $null
$script:PromptAnswers = [System.Collections.Queue]::new()
$script:PromptCalls = 0
$script:TriggerCalls = [System.Collections.Generic.List[string]]::new()

function Get-VpnConnection {
    param([string]$Name)
    if ($Name) {
        return @($script:FixtureState.Profiles | Where-Object { $_.Name -eq $Name })
    }
    return @($script:FixtureState.Profiles)
}
function Add-VpnConnection { throw 'Unexpected Add-VpnConnection in fixture' }
function Add-VpnConnectionRoute { throw 'Unexpected Add-VpnConnectionRoute in fixture' }
function Get-VpnConnectionTrigger {
    param([string]$ConnectionName)
    Assert ($ConnectionName -eq 'MONEY-LAN') "unexpected trigger query for $ConnectionName"
    return [pscustomobject]@{
        ConnectionName = 'MONEY-LAN'
        dnsConfig      = @($script:FixtureState.DnsConfig)
        TrustedNetwork = @($script:FixtureState.TrustedNetwork)
    }
}
function Add-VpnConnectionTriggerDnsConfiguration {
    param([string]$ConnectionName, [string]$DnsSuffix, [string[]]$DnsIPAddress, [switch]$PassThru)
    $script:TriggerCalls.Add("add:$DnsSuffix=$($DnsIPAddress -join ',')")
    $script:FixtureState.DnsConfig = @($script:FixtureState.DnsConfig | Where-Object { $_.DnsSuffix -ne $DnsSuffix }) + @(
        [pscustomobject]@{ ConnectionName = $ConnectionName; DnsSuffix = $DnsSuffix; DnsIPAddress = @($DnsIPAddress) }
    )
    # Mirror Windows 11 auto-population of TrustedNetwork
    if ($script:FixtureState.TrustedNetwork -notcontains $DnsSuffix) {
        $script:FixtureState.TrustedNetwork = @($script:FixtureState.TrustedNetwork) + @($DnsSuffix)
    }
    if ($PassThru) { return $script:FixtureState.DnsConfig[-1] }
}
function Remove-VpnConnectionTriggerDnsConfiguration {
    param([string]$ConnectionName, [string]$DnsSuffix, [switch]$Force)
    Assert ($Force.IsPresent) 'Remove-VpnConnectionTriggerDnsConfiguration must pass -Force to avoid interactive confirm stall'
    $script:TriggerCalls.Add("remove-dns:$DnsSuffix")
    if ($script:FixtureState.FailOnRemoveDns) {
        throw 'Injected Remove-VpnConnectionTriggerDnsConfiguration failure'
    }
    $script:FixtureState.DnsConfig = @($script:FixtureState.DnsConfig | Where-Object { $_.DnsSuffix -ne $DnsSuffix })
}
function Remove-VpnConnectionTriggerTrustedNetwork {
    param([string]$ConnectionName, [string]$DnsSuffix, [switch]$Force)
    Assert ($Force.IsPresent) 'Remove-VpnConnectionTriggerTrustedNetwork must pass -Force'
    $script:TriggerCalls.Add("remove-trusted:$DnsSuffix")
    if ($script:FixtureState.FailOnRemoveTrusted) {
        throw 'Injected Remove-VpnConnectionTriggerTrustedNetwork failure'
    }
    $script:FixtureState.TrustedNetwork = @($script:FixtureState.TrustedNetwork | Where-Object { $_ -ne $DnsSuffix })
}
function Read-Host {
    param([string]$Prompt, [switch]$AsSecureString)
    $script:PromptCalls++
    if ($script:PromptAnswers.Count -eq 0) { throw "Unexpected Read-Host prompt: $Prompt" }
    return [string]$script:PromptAnswers.Dequeue()
}

$basePbkTemplate = @"
[MONEY]
IpInterfaceMetric=0
IpNameAssign=1
DisableClassBasedDefaultRoute=0

[MSFTVPN-Manual]
IpInterfaceMetric=0
IpNameAssign=1
NumNrptRules=1
NrptRules=AABBCC
NrptRules=DDEEFF
AutoTiggerCapable=0

[MONEY-LAN]
IpInterfaceMetric=0
IpDnsAddress=0.0.0.0
IpDns2Address=0.0.0.0
IpNameAssign=1
DisableClassBasedDefaultRoute=0
NumNrptRules=0
AutoTiggerCapable=0
"@

function New-ClientFixture {
    param(
        [string]$TempRoot,
        [string]$ConnectionStatus = 'Disconnected',
        [bool]$IsAutoTriggerEnabled = $false,
        [string]$PbkContent = $basePbkTemplate,
        [object[]]$DnsConfig = @(),
        [string[]]$TrustedNetwork = @(),
        [bool]$IncludeSshConfig = $true
    )
    $dir = Join-Path $TempRoot ([guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $dir -Force
    $pbkPath = Join-Path $dir 'rasphone.pbk'
    $sshDir = Join-Path $dir '.ssh'
    $null = New-Item -ItemType Directory -Path $sshDir -Force
    [IO.File]::WriteAllText($pbkPath, $PbkContent)
    if ($IncludeSshConfig) {
        [IO.File]::WriteAllText((Join-Path $sshDir 'config'), $managedSsh)
    }
    $script:PromptAnswers = [System.Collections.Queue]::new()
    $script:PromptCalls = 0
    $script:TriggerCalls = [System.Collections.Generic.List[string]]::new()
    $script:FixtureState = @{
        Profiles = @(
            [pscustomobject]@{ Name = 'MONEY'; ServerAddress = 'vpn.example.com'; ConnectionStatus = 'Disconnected'; Routes = @(); IsAutoTriggerEnabled = $false },
            [pscustomobject]@{
                Name = 'MONEY-LAN'; ServerAddress = 'vpn.example.com'; ConnectionStatus = $ConnectionStatus
                Routes = @([pscustomobject]@{ DestinationPrefix = '192.168.111.0/24' })
                IsAutoTriggerEnabled = $IsAutoTriggerEnabled
            }
        )
        DnsConfig           = @($DnsConfig)
        TrustedNetwork      = @($TrustedNetwork)
        FailOnRemoveTrusted = $false
        FailOnRemoveDns     = $false
    }
    return [pscustomobject]@{ Dir = $dir; PbkPath = $pbkPath; SshDir = $sshDir }
}

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("ci-env-remote-tests-" + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $tempRoot -Force
$savedOrch = $env:CI_ENV_ORCHESTRATED
try {
    $env:CI_ENV_ORCHESTRATED = $null

    # 2. Interactive disconnected apply sets metric 500, route flag, Split-DNS NRPT, clears TrustedNetwork, preserves [MONEY] & [MSFTVPN-Manual]
    $fx = New-ClientFixture -TempRoot $tempRoot
    $origPbk = [IO.File]::ReadAllText($fx.PbkPath)
    $issues = @(Invoke-RemoteClientSetup -Mode Interactive -MoneyPcIp '192.168.111.8' -MoneyLp3Ip '192.168.111.28' -SshUser 'DOMAIN\demo' -SplitDnsSuffix '.example.com' -SplitDnsServer '192.168.111.3' -PhonebookPath $fx.PbkPath -SshDirectory $fx.SshDir)
    Assert ($issues.Count -eq 0) "Interactive disconnected apply should return 0 issues, got: $($issues | ConvertTo-Json -Compress)"
    Assert ($script:PromptCalls -eq 0) 'Explicit parameters should not prompt'
    $newPbk = [IO.File]::ReadAllText($fx.PbkPath)
    Assert ($newPbk -match '(?ms)^\[MONEY-LAN\]\r?\n.*?^DisableClassBasedDefaultRoute=1\r?$') 'MONEY-LAN must set DisableClassBasedDefaultRoute=1'
    Assert ($newPbk -match '(?ms)^\[MONEY-LAN\]\r?\n.*?^IpInterfaceMetric=500\r?$') 'MONEY-LAN must set IpInterfaceMetric=500'
    Assert ($newPbk -match '(?ms)^\[MONEY-LAN\]\r?\n.*?^AutoTiggerCapable=0\r?$') 'MONEY-LAN must keep AutoTiggerCapable=0'
    Assert ($newPbk -match '(?ms)^\[MONEY-LAN\]\r?\n.*?^IpNameAssign=1\r?$') 'MONEY-LAN must keep IpNameAssign=1 (Option 1)'
    Assert ([regex]::Match($origPbk, '(?ms)^\[MONEY\]\r?\n.*?(?=^\[|\z)').Value -ceq [regex]::Match($newPbk, '(?ms)^\[MONEY\]\r?\n.*?(?=^\[|\z)').Value) '[MONEY] must remain byte-identical'
    Assert ([regex]::Match($origPbk, '(?ms)^\[MSFTVPN-Manual\]\r?\n.*?(?=^\[|\z)').Value -ceq [regex]::Match($newPbk, '(?ms)^\[MSFTVPN-Manual\]\r?\n.*?(?=^\[|\z)').Value) '[MSFTVPN-Manual] with repeated NrptRules must remain byte-identical'
    Assert ($script:FixtureState.TrustedNetwork.Count -eq 0) 'TrustedNetwork must be cleared after Add-VpnConnectionTriggerDnsConfiguration'
    Assert (-not (Test-Path -LiteralPath "$($fx.PbkPath).ci-env.bak")) 'Temporary phonebook backup must be removed after commit'

    # 3. Parameterless offline Verify after apply -> 0 issues, zero writes, zero prompts
    $pbkBeforeVerify = [IO.File]::ReadAllText($fx.PbkPath)
    $verifyIssues = @(Invoke-RemoteClientSetup -Mode Verify -PhonebookPath $fx.PbkPath -SshDirectory $fx.SshDir)
    Assert ($verifyIssues.Count -eq 0) "Parameterless Verify after compliant apply must return 0 issues, got: $($verifyIssues | ConvertTo-Json -Compress)"
    Assert ($script:PromptCalls -eq 0) 'Verify must never prompt'
    Assert ([IO.File]::ReadAllText($fx.PbkPath) -ceq $pbkBeforeVerify) 'Verify must never write phonebook'

    # 4. Parameterless Verify when Split-DNS is unconfigured -> skipped (not manual_action_required), zero writes
    $compliantNoSplitPbk = $basePbkTemplate -replace 'IpInterfaceMetric=0\r?\nIpDnsAddress=0\.0\.0\.0\r?\nIpDns2Address=0\.0\.0\.0\r?\nIpNameAssign=1\r?\nDisableClassBasedDefaultRoute=0', "IpInterfaceMetric=500`r`nIpDnsAddress=0.0.0.0`r`nIpDns2Address=0.0.0.0`r`nIpNameAssign=1`r`nDisableClassBasedDefaultRoute=1"
    $fxNoSplit = New-ClientFixture -TempRoot $tempRoot -PbkContent $compliantNoSplitPbk
    $noSplitIssues = @(Invoke-RemoteClientSetup -Mode Verify -PhonebookPath $fxNoSplit.PbkPath -SshDirectory $fxNoSplit.SshDir)
    Assert ($noSplitIssues.Count -eq 1 -and $noSplitIssues[0].Status -eq 'skipped') "Verify without Split-DNS configured must report skipped, got: $($noSplitIssues | ConvertTo-Json -Compress)"
    Assert ([IO.File]::ReadAllText($fxNoSplit.PbkPath) -ceq $compliantNoSplitPbk) 'Verify without Split-DNS must not write phonebook'

    # 5. Parameterless Verify detects drift (TrustedNetwork non-empty / AutoTiggerCapable=1 / metric=0 / explicit mismatch)
    $fxDrift = New-ClientFixture -TempRoot $tempRoot -PbkContent $compliantNoSplitPbk -DnsConfig @([pscustomobject]@{ DnsSuffix = '.example.com'; DnsIPAddress = @('192.168.111.3') }) -TrustedNetwork @('.example.com')
    $driftIssues = @(Invoke-RemoteClientSetup -Mode Verify -PhonebookPath $fxDrift.PbkPath -SshDirectory $fxDrift.SshDir)
    Assert (@($driftIssues | Where-Object { $_.Status -eq 'manual_action_required' }).Count -ge 1) 'Verify must report manual_action_required when TrustedNetwork is non-empty'
    $fxMismatch = New-ClientFixture -TempRoot $tempRoot -PbkContent $compliantNoSplitPbk -DnsConfig @([pscustomobject]@{ DnsSuffix = '.example.com'; DnsIPAddress = @('192.168.111.3') })
    $mismatchIssues = @(Invoke-RemoteClientSetup -Mode Verify -SplitDnsSuffix '.other.com' -SplitDnsServer '192.168.111.3' -PhonebookPath $fxMismatch.PbkPath -SshDirectory $fxMismatch.SshDir)
    Assert (@($mismatchIssues | Where-Object { $_.Status -eq 'manual_action_required' }).Count -ge 1) 'Parameterized Verify must report manual_action_required on suffix mismatch'

    # 6. Connected write guard: refuses mutation when MONEY-LAN is Connected & non-compliant; allows idempotent no-op when already compliant
    $fxConn = New-ClientFixture -TempRoot $tempRoot -ConnectionStatus 'Connected'
    $origConnPbk = [IO.File]::ReadAllText($fxConn.PbkPath)
    $connIssues = @(Invoke-RemoteClientSetup -Mode Interactive -MoneyPcIp '192.168.111.8' -MoneyLp3Ip '192.168.111.28' -SshUser 'DOMAIN\demo' -SplitDnsSuffix '.example.com' -SplitDnsServer '192.168.111.3' -PhonebookPath $fxConn.PbkPath -SshDirectory $fxConn.SshDir)
    Assert (@($connIssues | Where-Object { $_.Status -eq 'manual_action_required' }).Count -ge 1) 'Connected write guard must return manual_action_required'
    Assert ([IO.File]::ReadAllText($fxConn.PbkPath) -ceq $origConnPbk) 'Connected write guard must not modify rasphone.pbk'
    Assert ($script:TriggerCalls.Count -eq 0) 'Connected write guard must not invoke trigger cmdlets'

    $fxConnCompliant = New-ClientFixture -TempRoot $tempRoot -ConnectionStatus 'Connected' -PbkContent $compliantNoSplitPbk -DnsConfig @([pscustomobject]@{ DnsSuffix = '.example.com'; DnsIPAddress = @('192.168.111.3') })
    $connCompliantIssues = @(Invoke-RemoteClientSetup -Mode Interactive -MoneyPcIp '192.168.111.8' -MoneyLp3Ip '192.168.111.28' -SshUser 'DOMAIN\demo' -SplitDnsSuffix '.example.com' -SplitDnsServer '192.168.111.3' -PhonebookPath $fxConnCompliant.PbkPath -SshDirectory $fxConnCompliant.SshDir)
    Assert ($connCompliantIssues.Count -eq 0) "Compliant Connected Interactive run must be an idempotent no-op, got: $($connCompliantIssues | ConvertTo-Json -Compress)"
    Assert ($script:TriggerCalls.Count -eq 0) 'Compliant Connected Interactive run must not invoke mutating trigger cmdlets'

    # 7. Interactive prompt flow (including existing profile) & CI_ENV_ORCHESTRATED=1 no-prompt guard
    $fxPrompt = New-ClientFixture -TempRoot $tempRoot
    $script:PromptAnswers.Enqueue('.example.com')
    $script:PromptAnswers.Enqueue('192.168.111.3')
    $promptIssues = @(Invoke-RemoteClientSetup -Mode Interactive -PhonebookPath $fxPrompt.PbkPath -SshDirectory $fxPrompt.SshDir)
    Assert ($promptIssues.Count -eq 0) "Prompted Interactive run must succeed, got: $($promptIssues | ConvertTo-Json -Compress)"
    Assert ($script:PromptCalls -eq 2) "Expected 2 Split-DNS prompts, got $($script:PromptCalls)"
    Assert ($script:FixtureState.DnsConfig.Count -eq 1 -and $script:FixtureState.DnsConfig[0].DnsSuffix -eq '.example.com') 'Prompted Split-DNS must be applied'

    $env:CI_ENV_ORCHESTRATED = '1'
    $fxOrch = New-ClientFixture -TempRoot $tempRoot
    $null = @(Invoke-RemoteClientSetup -Mode Interactive -PhonebookPath $fxOrch.PbkPath -SshDirectory $fxOrch.SshDir)
    Assert ($script:PromptCalls -eq 0) 'CI_ENV_ORCHESTRATED=1 must never prompt'
    $env:CI_ENV_ORCHESTRATED = $null

    # 8. Validation rejects invalid suffix or half-pair without mutating state
    $fxBad = New-ClientFixture -TempRoot $tempRoot -PbkContent $compliantNoSplitPbk
    $badIssues = @(Invoke-RemoteClientSetup -Mode Interactive -SplitDnsSuffix 'example.com' -SplitDnsServer '192.168.111.3' -PhonebookPath $fxBad.PbkPath -SshDirectory $fxBad.SshDir)
    Assert (@($badIssues | Where-Object { $_.Status -eq 'failed' }).Count -ge 1) 'Suffix without leading dot must fail validation'
    Assert ($script:TriggerCalls.Count -eq 0) 'Invalid suffix must not invoke trigger cmdlets'

    # 9. Partial rollback failure injection: Remove-Trusted fails AND Remove-Dns fails -> phonebook still restored byte-for-byte, backup deleted
    $fxRollback = New-ClientFixture -TempRoot $tempRoot
    $origRollbackPbk = [IO.File]::ReadAllText($fxRollback.PbkPath)
    $script:FixtureState.FailOnRemoveTrusted = $true
    $script:FixtureState.FailOnRemoveDns = $true
    $rbIssues = @(Invoke-RemoteClientSetup -Mode Interactive -SplitDnsSuffix '.example.com' -SplitDnsServer '192.168.111.3' -PhonebookPath $fxRollback.PbkPath -SshDirectory $fxRollback.SshDir)
    Assert (@($rbIssues | Where-Object { $_.Status -eq 'failed' }).Count -ge 1) 'Failure injection must report failed issue'
    Assert ($script:TriggerCalls -contains 'remove-dns:.example.com') 'Rollback must attempt Remove-VpnConnectionTriggerDnsConfiguration with -Force'
    Assert ([IO.File]::ReadAllText($fxRollback.PbkPath) -ceq $origRollbackPbk) 'Rollback must restore rasphone.pbk byte-for-byte even when Remove-VpnConnectionTriggerDnsConfiguration throws'
    Assert (-not (Test-Path -LiteralPath "$($fxRollback.PbkPath).ci-env.bak")) 'Rollback must clean up temporary backup file'
} finally {
    $env:CI_ENV_ORCHESTRATED = $savedOrch
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'PASS: RemoteAccess host and client tests'
