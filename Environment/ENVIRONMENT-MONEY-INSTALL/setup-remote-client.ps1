param(
    [ValidateSet('Interactive', 'Verify')]
    [string]$Mode = 'Verify',
    [string]$VpnServer,
    [string]$MoneyPcIp,
    [string]$MoneyLp3Ip,
    [string]$SshUser,
    [string]$SplitDnsSuffix,
    [string]$SplitDnsServer,
    [string]$AuthorizedKeysPath,
    [string]$PhonebookPath,
    [string]$SshDirectory
)

function New-RemoteClientIssue([string]$Item, [string]$Status, [string]$Message) {
    [pscustomobject]@{ Item = $Item; Status = $Status; Message = $Message }
}

function Test-RemoteClientHostIp([string]$Address) {
    $parsed = $null
    return [Net.IPAddress]::TryParse($Address, [ref]$parsed) -and
        $parsed.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork
}

function Test-RemoteClientSplitDnsSuffix([string]$Suffix) {
    if ([string]::IsNullOrWhiteSpace($Suffix)) { return $false }
    return $Suffix -cmatch '^\.(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$'
}

function Get-RemoteClientManagedConfig {
    param([System.Collections.IDictionary]$HostAddresses, [string]$User)
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('# >>> Ci.Environment herdr-remote >>>')
    foreach ($name in @('money-pc', 'money-lp3')) {
        if (-not $HostAddresses[$name]) { continue }
        $lines.Add("Host $name")
        $lines.Add("    HostName $($HostAddresses[$name])")
        $lines.Add('    Port 2222')
        $lines.Add("    User `"$User`"")
        $lines.Add('    StrictHostKeyChecking accept-new')
        $lines.Add('    ServerAliveInterval 15')
        $lines.Add('    ServerAliveCountMax 4')
    }
    $lines.Add('Host *')
    $lines.Add('# <<< Ci.Environment herdr-remote <<<')
    return ($lines -join [Environment]::NewLine) + [Environment]::NewLine
}

function Get-RemoteClientUpdatedSshConfig([string]$Existing, [string]$ManagedBlock) {
    $opening = '# >>> Ci.Environment herdr-remote >>>'
    $closing = '# <<< Ci.Environment herdr-remote <<<'
    $start = $Existing.IndexOf($opening, [StringComparison]::Ordinal)
    $end = if ($start -ge 0) { $Existing.IndexOf($closing, $start, [StringComparison]::Ordinal) } else { -1 }
    if ($start -ge 0 -and $end -ge $start) {
        $end += $closing.Length
        if ($Existing.Substring($end).StartsWith("`r`n")) { $end += 2 }
        elseif ($end -lt $Existing.Length -and $Existing[$end] -eq "`n") { $end++ }
        return $Existing.Substring(0, $start) + $ManagedBlock + $Existing.Substring($end)
    }
    return $ManagedBlock + $Existing
}

function Get-RemoteClientSavedHostSettings([string]$Config) {
    $opening = '# >>> Ci.Environment herdr-remote >>>'
    $closing = '# <<< Ci.Environment herdr-remote <<<'
    $start = $Config.IndexOf($opening, [StringComparison]::Ordinal)
    $end = if ($start -ge 0) { $Config.IndexOf($closing, $start, [StringComparison]::Ordinal) } else { -1 }
    $hosts = [ordered]@{}
    $user = $null
    if ($start -ge 0 -and $end -ge $start) {
        $managed = $Config.Substring($start + $opening.Length, $end - $start - $opening.Length)
        foreach ($name in @('money-pc', 'money-lp3')) {
            $section = [regex]::Match($managed, "(?ms)^Host $name\r?\n(.*?)(?=^Host |\z)")
            if (-not $section.Success) { continue }
            $address = [regex]::Match($section.Groups[1].Value, '(?m)^[ \t]*HostName[ \t]+(\S+)')
            $savedUser = [regex]::Match($section.Groups[1].Value, '(?m)^[ \t]*User[ \t]+"([^"]*)"')
            if ($address.Success) { $hosts[$name] = $address.Groups[1].Value }
            if (-not $user -and $savedUser.Success) { $user = $savedUser.Groups[1].Value }
        }
    }
    return [pscustomobject]@{ HostAddresses = $hosts; SshUser = $user }
}

function Test-RemoteClientPhonebookSettings([string]$Path, [System.Collections.IDictionary]$Expected) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "VPN phonebook not found: $Path"
    }
    $text = [IO.File]::ReadAllText($Path)
    $sectionMatch = [regex]::Match($text, '(?ms)^\[MONEY-LAN\]\r?\n.*?(?=^\[|\z)')
    if (-not $sectionMatch.Success) { throw "MONEY-LAN section not found in VPN phonebook: $Path" }
    $section = $sectionMatch.Value
    foreach ($entry in $Expected.GetEnumerator()) {
        $escapedKey = [regex]::Escape([string]$entry.Key)
        $match = [regex]::Match($section, "(?m)^$escapedKey=([^\r\n]*)")
        if (-not $match.Success -or $match.Groups[1].Value -cne [string]$entry.Value) {
            return $false
        }
    }
    return $true
}

function Set-RemoteClientPhonebookSettings([string]$Path, [System.Collections.IDictionary]$Desired) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "VPN phonebook not found: $Path"
    }
    $text = [IO.File]::ReadAllText($Path)
    $sectionMatch = [regex]::Match($text, '(?ms)^\[MONEY-LAN\]\r?\n.*?(?=^\[|\z)')
    if (-not $sectionMatch.Success) { throw "MONEY-LAN section not found in VPN phonebook: $Path" }
    $section = $sectionMatch.Value
    foreach ($entry in $Desired.GetEnumerator()) {
        $key = [string]$entry.Key
        $val = [string]$entry.Value
        $escapedKey = [regex]::Escape($key)
        if ([regex]::IsMatch($section, "(?m)^$escapedKey=[^\r\n]*")) {
            $section = [regex]::Replace($section, "(?m)^$escapedKey=[^\r\n]*", "$key=$val", 1)
        } else {
            $header = [regex]::Match($section, '^\[MONEY-LAN\]\r?\n')
            $section = $section.Insert($header.Length, "$key=$val$([Environment]::NewLine)")
        }
    }
    $updated = $text.Substring(0, $sectionMatch.Index) + $section + $text.Substring($sectionMatch.Index + $sectionMatch.Length)
    [IO.File]::WriteAllText($Path, $updated)
}

function Get-RemoteClientSplitDnsState {
    $trigger = Get-VpnConnectionTrigger -ConnectionName 'MONEY-LAN' -ErrorAction Stop
    $rules = @($trigger.dnsConfig | Where-Object {
        $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.DnsSuffix)
    })
    $trusted = @($trigger.TrustedNetwork | Where-Object {
        -not [string]::IsNullOrWhiteSpace([string]$_)
    })
    $firstSuffix = $null
    $firstServer = $null
    if ($rules.Count -gt 0) {
        $firstSuffix = [string]$rules[0].DnsSuffix
        $servers = @($rules[0].DnsIPAddress | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        if ($servers.Count -gt 0) { $firstServer = [string]$servers[0] }
    }
    return [pscustomobject]@{
        Rules           = $rules
        TrustedNetworks = $trusted
        Suffix          = $firstSuffix
        Server          = $firstServer
    }
}

function Test-RemoteClientSplitDnsRuleMatch($State, [string]$ExpectedSuffix, [string]$ExpectedServer) {
    if (-not $State -or $State.Rules.Count -ne 1) { return $false }
    if ($State.TrustedNetworks.Count -ne 0) { return $false }
    $rule = $State.Rules[0]
    $servers = @($rule.DnsIPAddress | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($servers.Count -ne 1) { return $false }
    if (-not (Test-RemoteClientSplitDnsSuffix ([string]$rule.DnsSuffix))) { return $false }
    if (-not (Test-RemoteClientHostIp ([string]$servers[0]))) { return $false }
    if ($ExpectedSuffix -and ([string]$rule.DnsSuffix -ine $ExpectedSuffix)) { return $false }
    if ($ExpectedServer -and ([string]$servers[0] -cne $ExpectedServer)) { return $false }
    return $true
}

function Invoke-RemoteClientSetup {
    param(
        [ValidateSet('Interactive', 'Verify')][string]$Mode = 'Verify',
        [string]$VpnServer, [string]$MoneyPcIp, [string]$MoneyLp3Ip,
        [string]$SshUser, [string]$SplitDnsSuffix, [string]$SplitDnsServer,
        [string]$AuthorizedKeysPath, [string]$PhonebookPath, [string]$SshDirectory
    )
    $issues = [System.Collections.Generic.List[object]]::new()
    if (-not $PhonebookPath) { $PhonebookPath = Join-Path $env:APPDATA 'Microsoft\Network\Connections\Pbk\rasphone.pbk' }
    if (-not $SshDirectory) { $SshDirectory = Join-Path $HOME '.ssh' }
    $configPath = Join-Path $SshDirectory 'config'
    $existingConfig = ''
    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        try {
            $existingConfig = [IO.File]::ReadAllText($configPath)
            $saved = Get-RemoteClientSavedHostSettings $existingConfig
            if (-not $MoneyPcIp) { $MoneyPcIp = $saved.HostAddresses['money-pc'] }
            if (-not $MoneyLp3Ip) { $MoneyLp3Ip = $saved.HostAddresses['money-lp3'] }
            if (-not $SshUser) { $SshUser = $saved.SshUser }
        } catch {
            $issues.Add((New-RemoteClientIssue SSH failed "Unable to inspect managed SSH config: $($_.Exception.Message)"))
        }
    }

    try {
        $profiles = @(Get-VpnConnection -ErrorAction Stop)
    } catch {
        $profiles = @()
        $issues.Add((New-RemoteClientIssue VPN failed "Unable to inspect VPN connections: $($_.Exception.Message)"))
    }
    $money = $profiles | Where-Object Name -eq 'MONEY' | Select-Object -First 1
    $lan = $profiles | Where-Object Name -eq 'MONEY-LAN' | Select-Object -First 1
    $needsVpn = -not $money -or -not $lan
    $psk = $null
    $canPrompt = $Mode -eq 'Interactive' -and $env:CI_ENV_ORCHESTRATED -ne '1'
    $savedSplitDns = $null
    $splitDnsInspectError = $null
    if ($lan) {
        try {
            $savedSplitDns = Get-RemoteClientSplitDnsState
        } catch {
            $splitDnsInspectError = $_.Exception.Message
        }
    }

    if ($canPrompt) {
        if ($needsVpn) {
            if (-not $VpnServer) {
                if ($money) {
                    $VpnServer = Read-Host "VPN server FQDN/IP (Enter to use $($money.ServerAddress))"
                    if (-not $VpnServer) { $VpnServer = $money.ServerAddress }
                } else {
                    $VpnServer = Read-Host 'VPN server FQDN/IP'
                }
            }
            if ($VpnServer) { $psk = Read-Host 'L2TP PSK (leave empty to skip VPN)' -AsSecureString }
        }
        if (-not $MoneyPcIp) { $MoneyPcIp = Read-Host 'MONEY-PC LAN IPv4 (blank to skip)' }
        if (-not $MoneyLp3Ip) { $MoneyLp3Ip = Read-Host 'MONEY-LP3 LAN IPv4 (blank to skip)' }
        if (($MoneyPcIp -or $MoneyLp3Ip) -and -not $SshUser) {
            $SshUser = Read-Host 'SSH user'
            if (-not $SshUser) { $SshUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name }
        }
        if ([string]::IsNullOrWhiteSpace($SplitDnsSuffix) -and [string]::IsNullOrWhiteSpace($SplitDnsServer)) {
            if ($savedSplitDns -and $savedSplitDns.Suffix -and $savedSplitDns.Server) {
                $promptSuffix = Read-Host "Split-DNS suffix (Enter to keep $($savedSplitDns.Suffix))"
                $SplitDnsSuffix = if ([string]::IsNullOrWhiteSpace($promptSuffix)) { $savedSplitDns.Suffix } else { $promptSuffix.Trim() }
                $promptServer = Read-Host "Split-DNS IPv4 server (Enter to keep $($savedSplitDns.Server))"
                $SplitDnsServer = if ([string]::IsNullOrWhiteSpace($promptServer)) { $savedSplitDns.Server } else { $promptServer.Trim() }
            } else {
                $promptSuffix = Read-Host 'Optional Split-DNS suffix (e.g. .example.com, blank to skip)'
                if (-not [string]::IsNullOrWhiteSpace($promptSuffix)) {
                    $SplitDnsSuffix = $promptSuffix.Trim()
                    $promptServer = Read-Host 'Split-DNS IPv4 server (e.g. 192.168.111.3)'
                    if (-not [string]::IsNullOrWhiteSpace($promptServer)) { $SplitDnsServer = $promptServer.Trim() }
                }
            }
        }
    }

    if ($needsVpn) {
        if ($canPrompt -and $VpnServer -and $psk -and $psk.Length -gt 0) {
            $bstr = [IntPtr]::Zero
            try {
                $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($psk)
                $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
                if (-not $money) {
                    Add-VpnConnection -Name MONEY -ServerAddress $VpnServer -TunnelType L2tp -L2tpPsk $plain -AuthenticationMethod MSChapv2 -EncryptionLevel Required -RememberCredential -Force -ErrorAction Stop | Out-Null
                }
                if (-not $lan) {
                    $authentication = if ($money -and $money.AuthenticationMethod) { @($money.AuthenticationMethod) } else { @('MSChapv2') }
                    $encryption = if ($money -and $money.EncryptionLevel) { $money.EncryptionLevel } else { 'Required' }
                    Add-VpnConnection -Name MONEY-LAN -ServerAddress $VpnServer -TunnelType L2tp -L2tpPsk $plain -AuthenticationMethod $authentication -EncryptionLevel $encryption -RememberCredential -SplitTunneling -Force -ErrorAction Stop | Out-Null
                }
                $profiles = @(Get-VpnConnection -ErrorAction Stop)
                $money = $profiles | Where-Object Name -eq 'MONEY' | Select-Object -First 1
                $lan = $profiles | Where-Object Name -eq 'MONEY-LAN' | Select-Object -First 1
                if ($lan) {
                    try {
                        $savedSplitDns = Get-RemoteClientSplitDnsState
                        $splitDnsInspectError = $null
                    } catch {
                        $splitDnsInspectError = $_.Exception.Message
                    }
                }
            } catch {
                $issues.Add((New-RemoteClientIssue VPN failed "Unable to create VPN profile: $($_.Exception.Message)"))
            } finally {
                $plain = $null
                if ($bstr -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
                $psk = $null
            }
        } else {
            $message = if ($canPrompt) { 'VPN setup needs a server and SecureString PSK' } else { 'MONEY and MONEY-LAN profiles are required; run Interactive setup' }
            $issues.Add((New-RemoteClientIssue VPN manual_action_required $message))
        }
    }

    $hasSplitSuffix = -not [string]::IsNullOrWhiteSpace($SplitDnsSuffix)
    $hasSplitServer = -not [string]::IsNullOrWhiteSpace($SplitDnsServer)
    $splitDnsRequested = $hasSplitSuffix -or $hasSplitServer
    $splitDnsInputValid = $true
    if ($splitDnsRequested) {
        if (-not ($hasSplitSuffix -and $hasSplitServer)) {
            $splitDnsInputValid = $false
            $issues.Add((New-RemoteClientIssue 'MONEY-LAN.SplitDns' failed 'Specify both -SplitDnsSuffix and -SplitDnsServer together'))
        } else {
            $SplitDnsSuffix = $SplitDnsSuffix.Trim()
            $SplitDnsServer = $SplitDnsServer.Trim()
            if (-not (Test-RemoteClientSplitDnsSuffix $SplitDnsSuffix)) {
                $splitDnsInputValid = $false
                $issues.Add((New-RemoteClientIssue 'MONEY-LAN.SplitDns' failed "Invalid Split-DNS suffix (expected leading dot like .example.com): $SplitDnsSuffix"))
            }
            if (-not (Test-RemoteClientHostIp $SplitDnsServer)) {
                $splitDnsInputValid = $false
                $issues.Add((New-RemoteClientIssue 'MONEY-LAN.SplitDns' failed "Invalid Split-DNS IPv4 server: $SplitDnsServer"))
            }
        }
    }

    if ($lan) {
        $hasRoute = @($lan.Routes | Where-Object DestinationPrefix -eq '192.168.111.0/24').Count -gt 0
        if (-not $hasRoute) {
            if ($canPrompt) {
                try {
                    Add-VpnConnectionRoute -ConnectionName MONEY-LAN -DestinationPrefix '192.168.111.0/24' -ErrorAction Stop | Out-Null
                    $lan = Get-VpnConnection -Name MONEY-LAN -ErrorAction Stop
                    $hasRoute = @($lan.Routes | Where-Object DestinationPrefix -eq '192.168.111.0/24').Count -gt 0
                    if (-not $hasRoute) { throw 'The MONEY-LAN route was not reported by VpnClient.' }
                } catch {
                    $issues.Add((New-RemoteClientIssue MONEY-LAN failed "Unable to configure the home-LAN VPN route: $($_.Exception.Message)"))
                }
            } else {
                $issues.Add((New-RemoteClientIssue MONEY-LAN manual_action_required 'Missing 192.168.111.0/24 VPN route'))
            }
        }

        $baselinePhonebook = [ordered]@{
            DisableClassBasedDefaultRoute = '1'
            IpInterfaceMetric             = '500'
        }
        $splitPhonebook = [ordered]@{
            DisableClassBasedDefaultRoute = '1'
            IpInterfaceMetric             = '500'
            AutoTiggerCapable             = '0'
        }

        if ($Mode -eq 'Verify') {
            try {
                if (-not (Test-RemoteClientPhonebookSettings -Path $PhonebookPath -Expected $baselinePhonebook)) {
                    $issues.Add((New-RemoteClientIssue MONEY-LAN manual_action_required 'DisableClassBasedDefaultRoute=1 or IpInterfaceMetric=500 is missing; disconnect MONEY-LAN and run Interactive setup'))
                }
            } catch {
                $issues.Add((New-RemoteClientIssue MONEY-LAN failed "Unable to inspect the VPN phonebook: $($_.Exception.Message)"))
            }

            if ($splitDnsInspectError) {
                $issues.Add((New-RemoteClientIssue 'MONEY-LAN.SplitDns' failed "Unable to inspect Split-DNS trigger state: $splitDnsInspectError"))
            } elseif ($splitDnsRequested) {
                if ($splitDnsInputValid) {
                    $phonebookOk = $false
                    try { $phonebookOk = Test-RemoteClientPhonebookSettings -Path $PhonebookPath -Expected $splitPhonebook } catch {}
                    $ruleOk = Test-RemoteClientSplitDnsRuleMatch -State $savedSplitDns -ExpectedSuffix $SplitDnsSuffix -ExpectedServer $SplitDnsServer
                    if (-not ($phonebookOk -and $ruleOk -and ($lan.IsAutoTriggerEnabled -eq $false))) {
                        $issues.Add((New-RemoteClientIssue 'MONEY-LAN.SplitDns' manual_action_required "Split-DNS does not match $SplitDnsSuffix -> $SplitDnsServer with auto-trigger disabled and empty TrustedNetwork"))
                    }
                }
            } elseif ($savedSplitDns -and $savedSplitDns.Rules.Count -gt 0) {
                $phonebookOk = $false
                try { $phonebookOk = Test-RemoteClientPhonebookSettings -Path $PhonebookPath -Expected $splitPhonebook } catch {}
                $ruleOk = Test-RemoteClientSplitDnsRuleMatch -State $savedSplitDns -ExpectedSuffix $null -ExpectedServer $null
                if (-not ($phonebookOk -and $ruleOk -and ($lan.IsAutoTriggerEnabled -eq $false))) {
                    $issues.Add((New-RemoteClientIssue 'MONEY-LAN.SplitDns' manual_action_required 'Split-DNS configuration drifted (verify single IPv4 NRPT rule, AutoTiggerCapable=0, IsAutoTriggerEnabled=False, and empty TrustedNetwork)'))
                }
            } else {
                $issues.Add((New-RemoteClientIssue 'MONEY-LAN.SplitDns' skipped 'Split-DNS is not configured'))
            }
        } else {
            $wantSplitApply = $splitDnsRequested -and $splitDnsInputValid
            $targetPhonebook = if ($wantSplitApply) { $splitPhonebook } else { $baselinePhonebook }
            $phonebookCompliant = $false
            $phonebookCheckFailed = $false
            try {
                $phonebookCompliant = Test-RemoteClientPhonebookSettings -Path $PhonebookPath -Expected $targetPhonebook
            } catch {
                $phonebookCheckFailed = $true
                $issues.Add((New-RemoteClientIssue MONEY-LAN failed "Unable to inspect the VPN phonebook: $($_.Exception.Message)"))
            }

            $splitCompliant = $true
            if ($wantSplitApply) {
                if ($splitDnsInspectError) {
                    $splitCompliant = $false
                } else {
                    $splitCompliant = (Test-RemoteClientSplitDnsRuleMatch -State $savedSplitDns -ExpectedSuffix $SplitDnsSuffix -ExpectedServer $SplitDnsServer) -and
                        ($lan.IsAutoTriggerEnabled -eq $false)
                }
            }

            $needsMutation = (-not $phonebookCheckFailed) -and ((-not $phonebookCompliant) -or ($wantSplitApply -and -not $splitCompliant))
            if ($needsMutation) {
                if ($lan.ConnectionStatus -eq 'Connected') {
                    $issues.Add((New-RemoteClientIssue MONEY-LAN manual_action_required 'Disconnect MONEY-LAN before updating VPN phonebook or Split-DNS settings'))
                } elseif ($wantSplitApply) {
                    $backupPath = "$PhonebookPath.ci-env.bak"
                    $committed = $false
                    $triggerAdded = $false
                    try {
                        [IO.File]::Copy($PhonebookPath, $backupPath, $true)
                        if ($savedSplitDns -and $savedSplitDns.Rules.Count -gt 0) {
                            foreach ($existingRule in $savedSplitDns.Rules) {
                                $oldSuffix = [string]$existingRule.DnsSuffix
                                if ($oldSuffix) {
                                    Remove-VpnConnectionTriggerDnsConfiguration -ConnectionName 'MONEY-LAN' -DnsSuffix $oldSuffix -Force -ErrorAction Stop
                                }
                            }
                        }
                        $null = Add-VpnConnectionTriggerDnsConfiguration -ConnectionName 'MONEY-LAN' -DnsSuffix $SplitDnsSuffix -DnsIPAddress $SplitDnsServer -PassThru -ErrorAction Stop
                        $triggerAdded = $true
                        Remove-VpnConnectionTriggerTrustedNetwork -ConnectionName 'MONEY-LAN' -DnsSuffix $SplitDnsSuffix -Force -ErrorAction Stop
                        Set-RemoteClientPhonebookSettings -Path $PhonebookPath -Desired $splitPhonebook
                        $postVpn = Get-VpnConnection -Name 'MONEY-LAN' -ErrorAction Stop
                        $postSplit = Get-RemoteClientSplitDnsState
                        $postPbkOk = Test-RemoteClientPhonebookSettings -Path $PhonebookPath -Expected $splitPhonebook
                        $postRuleOk = Test-RemoteClientSplitDnsRuleMatch -State $postSplit -ExpectedSuffix $SplitDnsSuffix -ExpectedServer $SplitDnsServer
                        if (-not ($postPbkOk -and $postRuleOk -and ($postVpn.IsAutoTriggerEnabled -eq $false))) {
                            throw 'Post-write Split-DNS verification did not match expected invariants.'
                        }
                        $committed = $true
                    } catch {
                        $issues.Add((New-RemoteClientIssue 'MONEY-LAN.SplitDns' failed "Unable to configure Split-DNS: $($_.Exception.Message)"))
                    } finally {
                        if (-not $committed) {
                            if ($triggerAdded) {
                                try {
                                    Remove-VpnConnectionTriggerDnsConfiguration -ConnectionName 'MONEY-LAN' -DnsSuffix $SplitDnsSuffix -Force -ErrorAction Stop
                                } catch {}
                            }
                            if (Test-Path -LiteralPath $backupPath -PathType Leaf) {
                                [IO.File]::Copy($backupPath, $PhonebookPath, $true)
                            }
                        }
                        if (Test-Path -LiteralPath $backupPath -PathType Leaf) {
                            Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
                        }
                    }
                } else {
                    try {
                        Set-RemoteClientPhonebookSettings -Path $PhonebookPath -Desired $baselinePhonebook
                    } catch {
                        $issues.Add((New-RemoteClientIssue MONEY-LAN failed "Unable to configure the VPN phonebook: $($_.Exception.Message)"))
                    }
                }
            }
        }
    }

    foreach ($entry in @(@('money-pc', $MoneyPcIp), @('money-lp3', $MoneyLp3Ip))) {
        if ($entry[1] -and -not (Test-RemoteClientHostIp $entry[1])) {
            $issues.Add((New-RemoteClientIssue $entry[0] failed "Host address is not a valid IPv4 address: $($entry[1])"))
        }
    }
    $hosts = [ordered]@{}
    if (Test-RemoteClientHostIp $MoneyPcIp) { $hosts['money-pc'] = $MoneyPcIp }
    if (Test-RemoteClientHostIp $MoneyLp3Ip) { $hosts['money-lp3'] = $MoneyLp3Ip }

    if ($hosts.Count -eq 0) {
        $issues.Add((New-RemoteClientIssue SSH skipped 'No valid host IPv4 supplied'))
    } elseif ([string]::IsNullOrWhiteSpace($SshUser)) {
        $issues.Add((New-RemoteClientIssue SSH manual_action_required 'Specify an SSH user'))
    } else {
        try {
            $managedBlock = Get-RemoteClientManagedConfig -HostAddresses $hosts -User $SshUser
            $expected = Get-RemoteClientUpdatedSshConfig -Existing $existingConfig -ManagedBlock $managedBlock
            if ($Mode -eq 'Interactive') {
                if (-not (Test-Path -LiteralPath $SshDirectory -PathType Container)) {
                    $null = New-Item -ItemType Directory -Path $SshDirectory -Force -ErrorAction Stop
                }
                [IO.File]::WriteAllText($configPath, $expected)
            } elseif ($expected -cne $existingConfig) {
                $issues.Add((New-RemoteClientIssue SSH manual_action_required 'Managed SSH config is missing or differs; run Interactive setup'))
            }
        } catch {
            $issues.Add((New-RemoteClientIssue SSH failed "Unable to inspect or update SSH config: $($_.Exception.Message)"))
        }
    }

    return $issues.ToArray()
}

if ($MyInvocation.InvocationName -ne '.') {
    Invoke-RemoteClientSetup -Mode $Mode -VpnServer $VpnServer -MoneyPcIp $MoneyPcIp -MoneyLp3Ip $MoneyLp3Ip -SshUser $SshUser -SplitDnsSuffix $SplitDnsSuffix -SplitDnsServer $SplitDnsServer -AuthorizedKeysPath $AuthorizedKeysPath -PhonebookPath $PhonebookPath -SshDirectory $SshDirectory
}
