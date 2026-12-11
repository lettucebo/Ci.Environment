$ErrorActionPreference = 'Stop'

$root = Split-Path $PSScriptRoot -Parent
$installer = Join-Path $root 'Environment\ENVIRONMENT-MONEY-INSTALL\03.Setup01.ps1'
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile(
    $installer, [ref]$tokens, [ref]$parseErrors
)
if ($parseErrors.Count) { throw "FAIL: parser errors in $installer" }

function Import-InstallerFunction {
    param([Parameter(Mandatory)][string]$Name)
    $definition = @($ast.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq $Name
    })
    if ($definition.Count -ne 1) {
        throw "FAIL: expected one $Name definition"
    }
    Set-Item -LiteralPath "Function:script:$Name" `
        -Value $definition[0].Body.GetScriptBlock()
}

foreach ($name in @(
    'Get-HerdrHomeDirectory',
    'Get-HerdrConfigDirectory',
    'Get-HerdrAgentDetectionDirectory',
    'Get-HerdrApiSocketPath',
    'Get-CopilotConfigDirectory',
    'Get-HerdrCopilotManifestMarker',
    'Get-HerdrCopilotManifestVersion',
    'Get-HerdrCopilotManifestText',
    'New-HerdrCopilotEvent',
    'Get-HerdrManagedFileState',
    'Get-HerdrInnermostException',
    'Test-HerdrTransientLockException',
    'Move-HerdrCopilotManifestFile',
    'Install-HerdrCopilotManifestOverride',
    'Invoke-HerdrProcess',
    'Test-HerdrCopilotReloadPayload',
    'Invoke-HerdrCopilotManifestReload',
    'Test-HerdrCopilotCliInstalled',
    'Install-HerdrCopilotIntegration',
    'Test-HerdrMediumIntegrity',
    'Invoke-HerdrCopilotWorker',
    'Get-HerdrCopilotWorkerScript'
)) {
    Import-InstallerFunction -Name $name
}

function Assert {
    param(
        $Condition,
        [Parameter(Mandatory)][string]$Message
    )
    if (-not $Condition) { throw "FAIL: $Message" }
}

function Invoke-Test {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Action
    )
    & $Action
    Write-Host "PASS: $Name"
}

$environmentNames = @(
    'APPDATA',
    'LOCALAPPDATA',
    'HOME',
    'USERPROFILE',
    'XDG_CONFIG_HOME',
    'HERDR_SOCKET_PATH',
    'HERDR_SESSION',
    'COPILOT_HOME',
    'STARSHIP_CONFIG',
    'DOTNET_CLI_TELEMETRY_OPTOUT',
    'DOTNET_SKIP_FIRST_TIME_EXPERIENCE'
)
$originalEnvironment = @{}
foreach ($name in $environmentNames) {
    $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}
$fixtureRoot = Join-Path $env:TEMP (
    'CiEnvironment Herdr Copilot Tests-' + [guid]::NewGuid().ToString('N')
)

try {
    [IO.Directory]::CreateDirectory($fixtureRoot) | Out-Null
    $env:APPDATA = Join-Path $fixtureRoot 'AppData\Roaming'
    $env:LOCALAPPDATA = Join-Path $fixtureRoot 'AppData\Local'
    $env:HOME = Join-Path $fixtureRoot 'User'
    $env:USERPROFILE = $env:HOME
    $env:XDG_CONFIG_HOME = $null
    $env:HERDR_SOCKET_PATH = $null
    $env:HERDR_SESSION = $null
    $env:COPILOT_HOME = $null
    $env:STARSHIP_CONFIG = $null

    Invoke-Test -Name 'resolve APPDATA and XDG_CONFIG_HOME paths' -Action {
        Assert ((Get-HerdrConfigDirectory) -ceq (
            Join-Path $env:APPDATA 'herdr'
        )) 'APPDATA must provide the default Herdr config directory'
        $env:XDG_CONFIG_HOME = Join-Path $fixtureRoot 'xdg'
        Assert ((Get-HerdrAgentDetectionDirectory) -ceq (
            Join-Path $env:XDG_CONFIG_HOME 'herdr\agent-detection'
        )) 'XDG_CONFIG_HOME must shadow APPDATA for agent-detection'
        $env:XDG_CONFIG_HOME = $null
    }

    Invoke-Test -Name 'resolve Herdr session socket paths' -Action {
        $defaultSocket = Join-Path $env:APPDATA 'herdr\herdr.sock'
        Assert ((Get-HerdrApiSocketPath) -ceq $defaultSocket) `
            'default socket path must use the Herdr config directory'
        $env:HERDR_SESSION = 'default'
        Assert ((Get-HerdrApiSocketPath) -ceq $defaultSocket) `
            'named default session must still use the root socket'
        $env:HERDR_SESSION = 'review'
        Assert ((Get-HerdrApiSocketPath) -ceq (
            Join-Path $env:APPDATA 'herdr\sessions\review\herdr.sock'
        )) 'named sessions must use sessions\<name>\herdr.sock'
        $explicit = Join-Path $fixtureRoot 'explicit\herdr.sock'
        $env:HERDR_SOCKET_PATH = $explicit
        Assert ((Get-HerdrApiSocketPath) -ceq $explicit) `
            'HERDR_SOCKET_PATH must take precedence'
        $env:HERDR_SOCKET_PATH = $null
        $env:HERDR_SESSION = $null
    }

    Invoke-Test -Name 'resolve COPILOT_HOME with tilde expansion' -Action {
        Assert ((Get-CopilotConfigDirectory) -ceq (
            Join-Path $env:HOME '.copilot'
        )) 'Copilot must default to HOME\.copilot'
        $env:COPILOT_HOME = '~\custom-copilot'
        Assert ((Get-CopilotConfigDirectory) -ceq (
            Join-Path $env:HOME 'custom-copilot'
        )) 'COPILOT_HOME must expand a leading tilde'
        $env:COPILOT_HOME = $null
    }

    Invoke-Test -Name 'write and atomically update managed manifest' -Action {
        $result = Install-HerdrCopilotManifestOverride
        Assert $result.Applied 'first managed manifest write must succeed'
        $path = $result.ManifestPath
        $bytes = [IO.File]::ReadAllBytes($path)
        Assert (
            $bytes.Length -lt 3 -or
            $bytes[0] -ne 0xEF -or $bytes[1] -ne 0xBB -or $bytes[2] -ne 0xBF
        ) 'managed manifest must not contain a UTF-8 BOM'
        $text = [IO.File]::ReadAllText(
            $path, [Text.UTF8Encoding]::new($false)
        )
        Assert $text.StartsWith((Get-HerdrCopilotManifestMarker)) `
            'managed manifest first line marker is missing'
        Assert ($text -match '(?m)^version = "2026\.12\.11\.2"\r?$') `
            'managed manifest must use version 2026.12.11.2'
        Assert (($text -split '\r?\n' | Where-Object { $_ -ceq '[[rules]]' }).Count -eq 34) `
            'managed manifest must contain 34 rules'
        Assert (-not $text.Contains('bottom_non_empty_lines')) `
            'managed manifest must avoid the Herdr 0.9.5 CRLF slicing bug'
        foreach ($rule in @(
            'selection_blocker',
            'selection_blocker_unframed',
            'tasks_detail_running',
            'tasks_detail_idle',
            'tasks_list_running',
            'tasks_list_idle',
            'working_footer_0',
            'working_footer_13',
            'idle_footer_0',
            'idle_footer_13'
        )) {
            Assert $text.Contains("id = `"$rule`"") "manifest is missing $rule"
        }
        $second = Install-HerdrCopilotManifestOverride
        Assert $second.Applied 'managed manifest replacement must succeed'
        Assert (@(Get-ChildItem (Split-Path $path -Parent) -Filter '*.bak').Count -eq 0) `
            'managed replacement must remove its backup'
    }

    Invoke-Test -Name 'preserve unmanaged manifest even when marker appears later' -Action {
        $path = Join-Path (Get-HerdrAgentDetectionDirectory) 'copilot.toml'
        $unmanaged = @(
            '# user-owned manifest',
            (Get-HerdrCopilotManifestMarker),
            'id = "copilot"'
        ) -join "`n"
        [IO.File]::WriteAllText(
            $path, $unmanaged, [Text.UTF8Encoding]::new($false)
        )
        $result = Install-HerdrCopilotManifestOverride
        Assert (-not $result.Applied) 'unmanaged manifest must not be replaced'
        Assert ($result.Events[0].status -ceq 'manual_action_required') `
            'unmanaged manifest preservation must require manual action'
        Assert (
            [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false)) -ceq $unmanaged
        ) 'unmanaged manifest content changed'
    }

    Invoke-Test -Name 'use ordinal ownership marker comparison' -Action {
        $path = Join-Path (Get-HerdrAgentDetectionDirectory) 'copilot.toml'
        $spoofed = (Get-HerdrCopilotManifestMarker) + [char]0x200B
        [IO.File]::WriteAllText(
            $path, "$spoofed`nid = `"copilot`"",
            [Text.UTF8Encoding]::new($false)
        )
        $state = Get-HerdrManagedFileState -Path $path
        Assert (-not $state.Managed) `
            'zero-width characters must not make an unmanaged marker appear managed'
    }

    Invoke-Test -Name 'retry only recognized transient Windows locks' -Action {
        $path = Join-Path (Get-HerdrAgentDetectionDirectory) 'copilot.toml'
        [IO.File]::WriteAllText(
            $path, (Get-HerdrCopilotManifestText),
            [Text.UTF8Encoding]::new($false)
        )
        $script:OriginalMoveHerdrManifest = ${function:Move-HerdrCopilotManifestFile}
        $script:HerdrMoveCalls = 0
        function Move-HerdrCopilotManifestFile {
            param(
                [string]$Source,
                [string]$Destination,
                [string]$Backup,
                [bool]$DestinationExists
            )
            $script:HerdrMoveCalls++
            if ($script:HerdrMoveCalls -eq 1) {
                throw [IO.IOException]::new(
                    'simulated sharing violation',
                    [ComponentModel.Win32Exception]::new(32)
                )
            }
            & $script:OriginalMoveHerdrManifest -Source $Source `
                -Destination $Destination -Backup $Backup `
                -DestinationExists $DestinationExists
        }
        try {
            $result = Install-HerdrCopilotManifestOverride
            Assert $result.Applied 'transient lock fixture must recover'
            Assert ($script:HerdrMoveCalls -eq 2) `
                'transient lock fixture must retry exactly once'
        } finally {
            Set-Item -LiteralPath Function:Move-HerdrCopilotManifestFile `
                -Value $script:OriginalMoveHerdrManifest
        }
    }

    Invoke-Test -Name 'do not retry non-lock manifest failures' -Action {
        $script:OriginalMoveHerdrManifest = ${function:Move-HerdrCopilotManifestFile}
        $script:HerdrMoveCalls = 0
        function Move-HerdrCopilotManifestFile {
            param(
                [string]$Source,
                [string]$Destination,
                [string]$Backup,
                [bool]$DestinationExists
            )
            $script:HerdrMoveCalls++
            throw [IO.IOException]::new(
                'simulated missing destination',
                [ComponentModel.Win32Exception]::new(2)
            )
        }
        try {
            $result = Install-HerdrCopilotManifestOverride
            Assert (-not $result.Applied) 'non-lock failure must not be reported as applied'
            Assert ($script:HerdrMoveCalls -eq 1) `
                'non-lock manifest failure must not retry'
        } finally {
            Set-Item -LiteralPath Function:Move-HerdrCopilotManifestFile `
                -Value $script:OriginalMoveHerdrManifest
        }
    }

    Invoke-Test -Name 'recheck ownership after a locked-write race' -Action {
        $path = Join-Path (Get-HerdrAgentDetectionDirectory) 'copilot.toml'
        [IO.File]::WriteAllText(
            $path, (Get-HerdrCopilotManifestText),
            [Text.UTF8Encoding]::new($false)
        )
        $custom = '# custom file written during retry'
        $script:OriginalMoveHerdrManifest = ${function:Move-HerdrCopilotManifestFile}
        $script:HerdrMoveCalls = 0
        function Move-HerdrCopilotManifestFile {
            param(
                [string]$Source,
                [string]$Destination,
                [string]$Backup,
                [bool]$DestinationExists
            )
            $script:HerdrMoveCalls++
            [IO.File]::WriteAllText(
                $Destination, $script:ExpectedRaceContent,
                [Text.UTF8Encoding]::new($false)
            )
            throw [IO.IOException]::new(
                'simulated sharing violation',
                [ComponentModel.Win32Exception]::new(32)
            )
        }
        $script:ExpectedRaceContent = $custom
        try {
            $result = Install-HerdrCopilotManifestOverride
            Assert (-not $result.Applied) 'ownership race must not be applied'
            Assert ($script:HerdrMoveCalls -eq 1) `
                'ownership must be rechecked before a retry'
            Assert (
                [IO.File]::ReadAllText(
                    $path, [Text.UTF8Encoding]::new($false)
                ) -ceq $custom
            ) 'ownership race overwrote the concurrent custom file'
        } finally {
            Set-Item -LiteralPath Function:Move-HerdrCopilotManifestFile `
                -Value $script:OriginalMoveHerdrManifest
        }
    }

    Invoke-Test -Name 'restore an unmanaged file displaced by the final replace race' -Action {
        $path = Join-Path (Get-HerdrAgentDetectionDirectory) 'copilot.toml'
        $managed = Get-HerdrCopilotManifestText
        $custom = '# custom file that appeared at the final ownership boundary'
        [IO.File]::WriteAllText(
            $path, $managed,
            [Text.UTF8Encoding]::new($false)
        )
        $script:OriginalMoveHerdrManifest = ${function:Move-HerdrCopilotManifestFile}
        function Move-HerdrCopilotManifestFile {
            param(
                [string]$Source,
                [string]$Destination,
                [string]$Backup,
                [bool]$DestinationExists
            )
            [IO.File]::WriteAllText(
                $Destination, $script:FinalRaceContent,
                [Text.UTF8Encoding]::new($false)
            )
            [IO.File]::Replace($Source, $Destination, $Backup, $false)
        }
        $script:FinalRaceContent = $custom
        try {
            $result = Install-HerdrCopilotManifestOverride
            Assert (-not $result.Applied) 'final replace race must not be reported as applied'
            Assert (
                [IO.File]::ReadAllText(
                    $path, [Text.UTF8Encoding]::new($false)
                ) -ceq $custom
            ) 'final replace race did not restore the concurrent unmanaged file'
            Assert (@(
                Get-ChildItem -LiteralPath (Split-Path $path -Parent) `
                    -Filter '*.restore.bak'
            ).Count -eq 0) 'successful race restoration must not leave a managed restore backup'
        } finally {
            Set-Item -LiteralPath Function:Move-HerdrCopilotManifestFile `
                -Value $script:OriginalMoveHerdrManifest
        }
    }

    Invoke-Test -Name 'preserve UTF-8 through redirected child process' -Action {
        $payloadScript = @'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::Out.Write('中文與 emoji 🐑')
'@
        $payload = [Convert]::ToBase64String(
            [Text.Encoding]::Unicode.GetBytes($payloadScript)
        )
        $result = Invoke-HerdrProcess -Executable (Join-Path $PSHOME 'pwsh.exe') `
            -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive',
                '-EncodedCommand', $payload
            ) -TimeoutSeconds 10
        Assert ($result.ExitCode -eq 0) `
            "UTF-8 process fixture failed: $($result.StdErr)"
        Assert ($result.StdOut -ceq '中文與 emoji 🐑') `
            'redirected stdout corrupted UTF-8 text'
    }

    Invoke-Test -Name 'run a base64 worker through stdin without a long command line' -Action {
        $workerScript = @'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::Out.Write('STDIN_JSON_WORKER')
'@
        $workerBase64 = [Convert]::ToBase64String(
            [Text.Encoding]::UTF8.GetBytes($workerScript)
        )
        $loader = @'
$base64 = [Console]::In.ReadToEnd()
$decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($base64))
& ([scriptblock]::Create($decoded))
'@
        $encodedLoader = [Convert]::ToBase64String(
            [Text.Encoding]::Unicode.GetBytes($loader)
        )
        $result = Invoke-HerdrProcess -Executable (Join-Path $PSHOME 'pwsh.exe') `
            -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-OutputFormat', 'Text',
                '-EncodedCommand', $encodedLoader
            ) -StandardInputText $workerBase64 -TimeoutSeconds 10
        Assert ($result.ExitCode -eq 0) "stdin worker failed: $($result.StdErr)"
        Assert ($result.StdOut -ceq 'STDIN_JSON_WORKER') `
            'stdin worker output did not round-trip'
    }

    Invoke-Test -Name 'terminate a process when stdin cannot be consumed' -Action {
        $blockedCommand = [Convert]::ToBase64String(
            [Text.Encoding]::Unicode.GetBytes('Start-Sleep -Seconds 30')
        )
        $started = [Diagnostics.Stopwatch]::StartNew()
        $result = Invoke-HerdrProcess -Executable (Join-Path $PSHOME 'pwsh.exe') `
            -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive',
                '-EncodedCommand', $blockedCommand
            ) -StandardInputText ('x' * 524288) -TimeoutSeconds 1
        $started.Stop()
        Assert ($result.ExitCode -eq -1) `
            'blocked stdin must fail instead of waiting for child exit'
        Assert ($started.Elapsed -lt [TimeSpan]::FromSeconds(5)) `
            'blocked stdin exceeded the bounded timeout'
        Assert ($result.StdErr -like '*stdin timed out*') `
            'blocked stdin failure must report the timed-out write'
    }

    Invoke-Test -Name 'validate omitted and explicit warning reload payloads' -Action {
        $path = Join-Path $fixtureRoot 'herdr\agent-detection\copilot.toml'
        $success = [ordered]@{
            result = @{
                manifests = @(@{
                    agent = 'copilot'
                    source = $path
                    source_kind = 'local override'
                    active_version = (Get-HerdrCopilotManifestVersion)
                    local_override_shadowing_remote = $true
                })
            }
        } | ConvertTo-Json -Depth 10 -Compress
        Assert (Test-HerdrCopilotReloadPayload -Json $success -ManifestPath $path).Valid `
            'Herdr 0.9.5 omitted warning field must be accepted'
        $warning = [ordered]@{
            result = @{
                manifests = @(@{
                    agent = 'copilot'
                    source = $path
                    source_kind = 'local override'
                    active_version = (Get-HerdrCopilotManifestVersion)
                    local_override_shadowing_remote = $true
                    warning = 'override did not compile; remote fallback active'
                })
            }
        } | ConvertTo-Json -Depth 10 -Compress
        Assert (-not (Test-HerdrCopilotReloadPayload `
            -Json $warning -ManifestPath $path).Valid) `
            'exit-zero reload fallback warning must be rejected'
        $invalidShadowingValues = [object[]]::new(3)
        $invalidShadowingValues[0] = 'false'
        $invalidShadowingValues[1] = 1
        $invalidShadowingValues[2] = [object[]]@($true)
        foreach ($falseValue in $invalidShadowingValues) {
            $untyped = [ordered]@{
                result = @{
                    manifests = @(@{
                        agent = 'copilot'
                        source = $path
                        source_kind = 'local override'
                        active_version = (Get-HerdrCopilotManifestVersion)
                        local_override_shadowing_remote = $falseValue
                    })
                }
            } | ConvertTo-Json -Depth 10 -Compress
            Assert (-not (Test-HerdrCopilotReloadPayload `
                -Json $untyped -ManifestPath $path).Valid) `
                "non-Boolean shadowing value '$falseValue' must be rejected"
        }

        $warningNull = [ordered]@{
            result = @{
                manifests = @(@{
                    agent = 'copilot'
                    source = $path
                    source_kind = 'local override'
                    active_version = (Get-HerdrCopilotManifestVersion)
                    local_override_shadowing_remote = $true
                    warning = $null
                })
            }
        } | ConvertTo-Json -Depth 10 -Compress
        Assert (-not (Test-HerdrCopilotReloadPayload `
            -Json $warningNull -ManifestPath $path).Valid) `
            'explicit null warning must be rejected'

        foreach ($warningValue in @(
            [object[]]@('fallback'),
            [object[]]@()
        )) {
            $malformedWarning = [ordered]@{
                result = @{
                    manifests = @(@{
                        agent = 'copilot'
                        source = $path
                        source_kind = 'local override'
                        active_version = (Get-HerdrCopilotManifestVersion)
                        local_override_shadowing_remote = $true
                        warning = $warningValue
                    })
                }
            } | ConvertTo-Json -Depth 10 -Compress
            Assert (-not (Test-HerdrCopilotReloadPayload `
                -Json $malformedWarning -ManifestPath $path).Valid) `
                'array-valued warning must be rejected'
        }

        foreach ($field in @('agent', 'source', 'source_kind', 'active_version')) {
            $entry = [ordered]@{
                agent = 'copilot'
                source = $path
                source_kind = 'local override'
                active_version = (Get-HerdrCopilotManifestVersion)
                local_override_shadowing_remote = $true
            }
            $entry[$field] = [object[]]@([string]$entry[$field])
            $malformedScalar = [ordered]@{
                result = @{ manifests = @($entry) }
            } | ConvertTo-Json -Depth 10 -Compress
            Assert (-not (Test-HerdrCopilotReloadPayload `
                -Json $malformedScalar -ManifestPath $path).Valid) `
                "singleton-array $field must be rejected"
        }

        foreach ($field in @('source', 'source_kind', 'active_version', 'local_override_shadowing_remote')) {
            $entry = [ordered]@{
                agent = 'copilot'
                source = $path
                source_kind = 'local override'
                active_version = (Get-HerdrCopilotManifestVersion)
                local_override_shadowing_remote = $true
            }
            $entry[$field] = if ($field -eq 'local_override_shadowing_remote') {
                [ordered]@{ value = $true }
            } else {
                [ordered]@{ value = [string]$entry[$field] }
            }
            $malformedObject = [ordered]@{
                result = @{ manifests = @($entry) }
            } | ConvertTo-Json -Depth 10 -Compress
            Assert (-not (Test-HerdrCopilotReloadPayload `
                -Json $malformedObject -ManifestPath $path).Valid) `
                "object-valued $field must be rejected"
        }
    }

    Invoke-Test -Name 'skip integration when Copilot CLI is absent' -Action {
        $script:OriginalCopilotProbe = ${function:Test-HerdrCopilotCliInstalled}
        function Test-HerdrCopilotCliInstalled {
            param([string]$CopilotConfigDirectory)
            return $false
        }
        $copilotHome = Join-Path $fixtureRoot 'missing-copilot-home'
        $env:COPILOT_HOME = $copilotHome
        try {
            $events = @(Install-HerdrCopilotIntegration `
                -HerdrExecutable 'C:\fixture\herdr.exe')
            Assert ($events.Count -eq 1 -and
                $events[0].status -ceq 'manual_action_required') `
                'missing Copilot CLI must require manual action'
            Assert (-not [IO.Directory]::Exists($copilotHome)) `
                'missing Copilot CLI must not create an orphan config directory'
        } finally {
            Set-Item -LiteralPath Function:Test-HerdrCopilotCliInstalled `
                -Value $script:OriginalCopilotProbe
            $env:COPILOT_HOME = $null
        }
    }

    Invoke-Test -Name 'install integration for a Copilot cold start and verify status' -Action {
        $script:OriginalCopilotProbe = ${function:Test-HerdrCopilotCliInstalled}
        $script:OriginalHerdrProcess = ${function:Invoke-HerdrProcess}
        $script:HerdrArguments = [Collections.Generic.List[string]]::new()
        function Test-HerdrCopilotCliInstalled {
            param([string]$CopilotConfigDirectory)
            return $true
        }
        function Invoke-HerdrProcess {
            param(
                [string]$Executable,
                [string[]]$ArgumentList,
                [int]$TimeoutSeconds,
                [string]$WorkingDirectory,
                [string]$StandardInputText
            )
            $script:HerdrArguments.Add(($ArgumentList -join ' '))
            if ($ArgumentList -contains 'install') {
                return [pscustomobject]@{
                    ExitCode = 0
                    StdOut = 'installed'
                    StdErr = ''
                }
            }
            return [pscustomobject]@{
                ExitCode = 0
                StdOut = "copilot: current (v4) ($fixtureRoot\copilot)"
                StdErr = ''
            }
        }
        $copilotHome = Join-Path $fixtureRoot 'cold-start-copilot-home'
        $env:COPILOT_HOME = $copilotHome
        try {
            $events = @(Install-HerdrCopilotIntegration `
                -HerdrExecutable 'C:\fixture\herdr.exe')
            Assert ([IO.Directory]::Exists($copilotHome)) `
                'cold-start integration must create the Copilot config directory'
            Assert ($script:HerdrArguments.Contains('integration install copilot')) `
                'cold-start integration must install Copilot hooks'
            Assert ($script:HerdrArguments.Contains('integration status')) `
                'cold-start integration must verify status'
            Assert ($events.Count -eq 1 -and $events[0].level -ceq 'success') `
                'verified integration must report success'
        } finally {
            Set-Item -LiteralPath Function:Test-HerdrCopilotCliInstalled `
                -Value $script:OriginalCopilotProbe
            Set-Item -LiteralPath Function:Invoke-HerdrProcess `
                -Value $script:OriginalHerdrProcess
            $env:COPILOT_HOME = $null
        }
    }

    Invoke-Test -Name 'worker emits data-only script definitions' -Action {
        $script = Get-HerdrCopilotWorkerScript `
            -ExpectedDesktopSid 'S-1-5-21-fixture' `
            -HerdrExecutable 'C:\fixture\herdr.exe'
        Assert (-not $script.Contains('Write-Host')) `
            'worker script must not contaminate stdout with Write-Host'
        Assert (-not $script.Contains('Show-Success')) `
            'worker script must not call parent Show-* helpers'
        Assert (-not $script.Contains('Add-StepWarning')) `
            'worker script must not call parent Add-StepWarning'
        Assert $script.Contains('ConvertTo-Json -Depth 10 -Compress') `
            'worker script must emit one structured JSON result'
    }

    Invoke-Test -Name 'classify final Copilot frames with a real Herdr server' -Action {
        $herdrCommand = Get-Command herdr -CommandType Application -ErrorAction SilentlyContinue
        if (-not $herdrCommand) {
            throw 'FAIL: Herdr 0.9.5 is required for manifest-engine fixtures'
        }
        $herdrVersion = & $herdrCommand.Source --version 2>&1
        if ($LASTEXITCODE -ne 0 -or
            ($herdrVersion -join ' ') -notmatch '(?i)\bherdr 0\.9\.5\b') {
            throw "FAIL: manifest-engine fixtures require Herdr 0.9.5; observed '$($herdrVersion -join ' ')'"
        }

        $engineRoot = Join-Path $fixtureRoot 'manifest-engine'
        $env:XDG_CONFIG_HOME = Join-Path $engineRoot 'config'
        $env:HERDR_SOCKET_PATH = Join-Path $engineRoot 'herdr.sock'
        $env:HERDR_SESSION = $null
        $manifest = Install-HerdrCopilotManifestOverride
        Assert $manifest.Applied 'isolated Herdr fixture manifest was not installed'
        $starshipConfigPath = Join-Path $engineRoot 'starship.toml'
        [IO.File]::WriteAllText(
            $starshipConfigPath,
            "format = `"HERDR_READY> `"`nadd_newline = false`n",
            [Text.UTF8Encoding]::new($false)
        )
        $env:STARSHIP_CONFIG = $starshipConfigPath

        $server = $null
        $stdout = $null
        $stderr = $null
        try {
            $start = [Diagnostics.ProcessStartInfo]::new()
            $start.FileName = $herdrCommand.Source
            $start.UseShellExecute = $false
            $start.CreateNoWindow = $true
            $start.WorkingDirectory = $root
            $start.RedirectStandardOutput = $true
            $start.RedirectStandardError = $true
            $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
            $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
            $start.ArgumentList.Add('server')
            $start.Environment['XDG_CONFIG_HOME'] = $env:XDG_CONFIG_HOME
            $start.Environment['HERDR_SOCKET_PATH'] = $env:HERDR_SOCKET_PATH
            $start.Environment['STARSHIP_CONFIG'] = $env:STARSHIP_CONFIG
            [void]$start.Environment.Remove('HERDR_SESSION')
            $server = [Diagnostics.Process]::new()
            $server.StartInfo = $start
            Assert ($server.Start()) 'isolated Herdr server did not start'
            $stdout = $server.StandardOutput.ReadToEndAsync()
            $stderr = $server.StandardError.ReadToEndAsync()

            $deadline = (Get-Date).AddSeconds(15)
            while (-not [IO.File]::Exists($env:HERDR_SOCKET_PATH)) {
                if ($server.HasExited) {
                    $server.WaitForExit()
                    throw "isolated Herdr server exited $($server.ExitCode): $($stderr.Result)"
                }
                if ((Get-Date) -ge $deadline) {
                    throw "isolated Herdr socket was not ready: $env:HERDR_SOCKET_PATH"
                }
                Start-Sleep -Milliseconds 100
            }

            $frames = [ordered]@{
                'active-wrapped' = @(
                    " ◉ Working ·`n   2.2 KiB ctrl+c interrupt",
                    'working', 'working_footer_0'
                )
                'active-truncated-label' = @(
                    " ◉ Investigati… ctrl+c interrupt",
                    'working', 'working_footer_0'
                )
                'active-braille-spinner' = @(
                    " ⠋ Working · 1.2 KiB ctrl+c interrupt",
                    'working', 'working_footer_0'
                )
                'active-custom-status-rows' = @(
                    " ◉ Working · 2.2 KiB ctrl+c interrupt`n custom row 1`n custom row 2`n custom row 3`n custom row 4`n custom row 5`n custom row 6`n custom row 7`n custom row 8`n custom row 9`n custom row 10`n custom row 11`n custom row 12`n custom row 13",
                    'working', 'working_footer_13'
                )
                'active-wrapped-13-custom-status-rows-crlf' = @(
                    " ◉ Working ·`r`n   2.2 KiB ctrl+c interrupt`r`n custom row 1`r`n custom row 2`r`n custom row 3`r`n custom row 4`r`n custom row 5`r`n custom row 6`r`n custom row 7`r`n custom row 8`r`n custom row 9`r`n custom row 10`r`n custom row 11`r`n custom row 12`r`n custom row 13",
                    'working', 'working_footer_13'
                )
                'background-custom-status-rows' = @(
                    " ○ Waiting for background agents · ctrl+c interrupt`n custom row 1`n custom row 2`n custom row 3`n custom row 4`n custom row 5`n custom row 6`n custom row 7`n custom row 8`n custom row 9`n custom row 10`n custom row 11`n custom row 12`n custom row 13",
                    'working', 'working_footer_13'
                )
                'background-exact-line' = @(
                    " ○ Waiting for background agents",
                    'working', 'working_footer_0'
                )
                'active-shaped-transcript-then-idle' = @(
                    " ◉ Working · 2.2 KiB ctrl+c interrupt`n custom transcript row`nInteractive · Manual Approval · / commands GPT-6.1 Sol",
                    'idle', 'idle_footer_0'
                )
                'quoted-idle-before-genuine-active-footer' = @(
                    "Interactive · Manual Approval · / commands GPT-6.1 Sol`n custom transcript row`n ◉ Working · 2.2 KiB ctrl+c interrupt",
                    'working', 'working_footer_0'
                )
                'prefixed-quoted-idle-before-genuine-active-footer' = @(
                    "Interactive · Manual Approval · / commands GPT-6.1 Sol`n custom transcript row`n ← open sidebar · ◉ Working · 2.2 KiB ctrl+c interrupt",
                    'working', 'working_footer_0'
                )
                'stale-active-idle-then-genuine-active-footer' = @(
                    "◉ Working · 1.1 KiB ctrl+c interrupt`nInteractive · Manual Approval · / commands GPT-6.1 Sol`n custom transcript row`n ← open sidebar · ◉ Working · 2.2 KiB ctrl+c interrupt",
                    'working', 'working_footer_0'
                )
                'stale-active-idle-then-genuine-active-with-seven-custom-rows' = @(
                    "◉ Working · 1.1 KiB ctrl+c interrupt`nInteractive · Manual Approval · / commands GPT-6.1 Sol`n ← open sidebar · ◉ Working · 2.2 KiB ctrl+c interrupt`n status row 1`n status row 2`n status row 3`n status row 4`n status row 5`n status row 6`n main · checks ● passed",
                    'working', 'working_footer_7'
                )
                'stale-active-idle-active-final-idle' = @(
                    "◉ Working · 1.1 KiB ctrl+c interrupt`nInteractive · Manual Approval · / commands GPT-6.1 Sol`n ← open sidebar · ◉ Working · 2.2 KiB ctrl+c interrupt`nInteractive · Manual Approval · / commands GPT-6.1 Sol",
                    'idle', 'idle_footer_0'
                )
                'idle-background-then-idle' = @(
                    "Interactive · Manual Approval · / commands GPT-6.1 Sol`n ○ Waiting for background agents`nInteractive · Manual Approval · / commands GPT-6.1 Sol",
                    'idle', 'idle_footer_0'
                )
                'idle-cancelling-then-idle' = @(
                    "Interactive · Manual Approval · / commands GPT-6.1 Sol`n ◉ Cancelling`nInteractive · Manual Approval · / commands GPT-6.1 Sol",
                    'idle', 'idle_footer_0'
                )
                'idle-active-idle-five-status-rows' = @(
                    "Interactive · Manual Approval · / commands GPT-6.1 Sol`n ◉ Working · 2.2 KiB ctrl+c interrupt`nInteractive · Manual Approval · / commands GPT-6.1 Sol`n status row 1`n status row 2`n status row 3`n status row 4`n status row 5",
                    'idle', 'idle_footer_5'
                )
                'idle-active-idle-seven-status-rows' = @(
                    "Interactive · Manual Approval · / commands GPT-6.1 Sol`n ◉ Working · 2.2 KiB ctrl+c interrupt`nInteractive · Manual Approval · / commands GPT-6.1 Sol`n status row 1`n status row 2`n status row 3`n status row 4`n status row 5`n status row 6`n main · checks ● passed",
                    'idle', 'idle_footer_7'
                )
                'idle-wrapped-active-idle-five-status-rows' = @(
                    "Interactive · Manual Approval · / commands GPT-6.1 Sol`n ◉ Working ·`n   2.2 KiB ctrl+c interrupt`nInteractive · Manual Approval · / commands GPT-6.1 Sol`n status row 1`n status row 2`n status row 3`n status row 4`n status row 5",
                    'idle', 'idle_footer_5'
                )
                'idle-active-idle-active-five-status-rows' = @(
                    "Interactive · Manual Approval · / commands GPT-6.1 Sol`n ◉ Working · 1.1 KiB ctrl+c interrupt`nInteractive · Manual Approval · / commands GPT-6.1 Sol`n ← open sidebar · ◉ Working · 2.2 KiB ctrl+c interrupt`n status row 1`n status row 2`n status row 3`n status row 4`n status row 5",
                    'working', 'working_footer_5'
                )
                'active-transcript-before-idle-tasks-frame' = @(
                    " ◉ Working · 2.2 KiB ctrl+c interrupt`n╭────────────────╮`n│ Tasks │`n│ Subagents │`n│  No subagents │`n│ Shell Commands │`n│  No shell commands │`n│ esc close │`n╰────────────────╯",
                    'idle', 'tasks_list_idle'
                )
                'active-transcript-before-idle-with-spinner-row' = @(
                    " ◉ Working · 2.2 KiB ctrl+c interrupt`nInteractive · Manual Approval · / commands GPT-6.1 Sol`n main · checks ● passed",
                    'idle', 'idle_footer_1'
                )
                'active-before-valid-truncated-command-footer' = @(
                    " ◉ Working · 2.2 KiB ctrl+c interrupt`nInteractive · Manual Approval · / comm… GPT-6.1 Sol",
                    'idle', 'idle_footer_0'
                )
                'active-before-invalid-command-prefix-footer' = @(
                    " ◉ Working · 2.2 KiB ctrl+c interrupt`nInteractive · Manual Approval · / config… GPT-6.1 Sol",
                    'working', 'working_footer_1'
                )
                'permission-wrapped' = @(
                    "╭────────╮`n│ Do you want to run this command? │`n│ ❯ 1. Yes │`n│ ↑/↓ navigate · enter select │`n│ · esc cancel │`n╰────────╯",
                    'blocked', 'selection_blocker'
                )
                'permission-wrapped-crlf' = @(
                    "╭────────╮`r`n│ Do you want to run this command? │`r`n│ ❯ 1. Yes │`r`n│ ↑/↓ navigate · enter select │`r`n│ · esc cancel │`r`n╰────────╯",
                    'blocked', 'selection_blocker'
                )
                'permission-wrapped-crlf-invalid-legacy-offset' = @(
                    (("│ historical box line │`r`n" * 21) + "╭────────╮`r`n│ Do you want to run this command? │`r`n│ ❯ 1. Yes │`r`n│ ↑/↓ navigate · enter select │`r`n│ · esc cancel │`r`n╰────────╯"),
                    'blocked', 'selection_blocker'
                )
                'permission-preview-contains-idle-footer' = @(
                    "╭────────╮`n│ Run Interactive · manual approval · / commands? │`n│ ❯ 1. Yes │`n│ ↑/↓ navigate · enter select · esc cancel │`n╰────────╯",
                    'blocked', 'selection_blocker'
                )
                'permission-unframed' = @(
                    "Do you want to run this command?`n❯ 1. Yes`n↑/↓ navigate · enter select · esc cancel",
                    'blocked', 'selection_blocker_unframed'
                )
                'permission-unframed-preview-contains-idle-footer' = @(
                    "Run Interactive · manual approval · / commands?`nDo you want to run this command?`n❯ 1. Yes`n↑/↓ navigate · enter select · esc cancel",
                    'blocked', 'selection_blocker_unframed'
                )
                'permission-unframed-7-preview-rows' = @(
                    "Do you want to run this command?`n preview 1`n preview 2`n preview 3`n preview 4`n preview 5`n preview 6`n preview 7`n❯ 1. Yes`n↑/↓ navigate · enter select · esc cancel",
                    'blocked', 'selection_blocker_unframed'
                )
                'permission-unframed-wrapped-hint' = @(
                    "Do you want to run this command?`n❯ 1. Yes`n↑/↓ navigate · enter select`n· esc cancel",
                    'blocked', 'selection_blocker_unframed'
                )
                'permission-unframed-wrapped-hint-crlf' = @(
                    "Do you want to run this command?`r`n❯ 1. Yes`r`n↑/↓ navigate · enter select`r`n· esc cancel",
                    'blocked', 'selection_blocker_unframed'
                )
                'permission-unframed-esc-cancelled' = @(
                    "Do you want to run this command?`n❯ 1. Yes`n↑/↓ navigate · enter select · esc cancelled",
                    'idle', ''
                )
                'stale-permission-unframed-then-idle' = @(
                    "Do you want to run this command?`n❯ 1. Yes`n↑/↓ navigate · enter select · esc cancel`nInteractive · Manual Approval · / commands GPT-6.1 Sol",
                    'idle', 'idle_footer_0'
                )
                'stale-permission-framed-then-idle' = @(
                    "╭────────╮`n│ Do you want to run this command? │`n│ ❯ 1. Yes │`n│ ↑/↓ navigate · enter select · esc cancel │`n╰────────╯`nInteractive · Manual Approval · / commands GPT-6.1 Sol",
                    'idle', 'idle_footer_0'
                )
                'stale-permission-before-tasks' = @(
                    "╭────────╮`n│ Do you want to run this command? │`n│ ❯ 1. Yes │`n│ enter select │`n│ esc cancel │`n╰────────╯`n╭────────────────╮`n│ Tasks │`n│ Subagents │`n│  No subagents │`n│ Shell Commands │`n│  No shell commands │`n│ esc close │`n╰────────────────╯",
                    'idle', 'tasks_list_idle'
                )
                'tasks-list-running' = @(
                    "╭────────────────╮`n│ Tasks │`n│ Subagents │`n│ ❯ ◉ task [background]… model │`n│ Shell Commands │`n│  No shell commands │`n│ enter details │`n│ esc close │`n╰────────────────╯",
                    'working', 'tasks_list_running'
                )
                'tasks-list-running-same-row' = @(
                    "╭────────────────╮`n│ Tasks │`n│ Subagents │`n│ ❯ ● task [background]… model │`n│ Shell Commands │`n│  No shell commands │`n│ ↑/↓ navigate · enter details · esc close │`n╰────────────────╯",
                    'working', 'tasks_list_running'
                )
                'tasks-list-running-wrapped-hints' = @(
                    "╭────────────────╮`n│ Tasks │`n│ Subagents │`n│ ❯ ◎ task [background]… model │`n│ Shell Commands │`n│  No shell commands │`n│ ↑/↓ navigate · enter details │`n│ · x kill · esc close │`n╰────────────────╯",
                    'working', 'tasks_list_running'
                )
                'tasks-list-idle' = @(
                    "╭────────────────╮`n│ Tasks │`n│ Subagents │`n│ ❯ ○ task [background]… model │`n│ Shell Commands │`n│  No shell commands │`n│ enter details │`n│ esc close │`n╰────────────────╯",
                    'idle', 'tasks_list_idle'
                )
                'tasks-detail-running' = @(
                    "Subagent general-purpose · running (22s)`nModel: gpt-6.1-sol`n╻▄▄▄▄`n┃ Message this subagent...`n╹▀▀▀▀`nEsc back to tasks · ctrl+o expand tools",
                    'working', 'tasks_detail_running'
                )
                'tasks-detail-idle' = @(
                    "Subagent general-purpose · idle (28s)`nModel: gpt-6.1-sol`n╻▄▄▄▄`n┃ Message this subagent (idle -- will wake it)...`n╹▀▀▀▀`nEsc back to tasks · ctrl+o expand tools",
                    'idle', 'tasks_detail_idle'
                )
                'tasks-detail-running-esc-clear' = @(
                    "Subagent general-purpose · running (31s)`nModel: gpt-6.1-sol`n╻▄▄▄▄`n┃ Message this subagent...`n╹▀▀▀▀`nEsc clear · ctrl+o expand tools",
                    'working', 'tasks_detail_running'
                )
                'idle-subagent-before-running-subagent' = @(
                    "Subagent general-purpose · idle (28s)`nModel: gpt-6.1-sol`n╻▄▄▄▄`n┃ Message this subagent (idle -- will wake it)...`n╹▀▀▀▀`nEsc back to tasks · ctrl+o expand tools`nSubagent general-purpose · running (31s)`nModel: gpt-6.1-sol`n╻▄▄▄▄`n┃ Message this subagent...`n╹▀▀▀▀`nEsc clear · ctrl+o expand tools",
                    'working', 'tasks_detail_running'
                )
                'shell-details-running' = @(
                    "╭────────────────────────────────╮`n│ Shell Details                  │`n│ Status:  ◉ Running (12s)       │`n│ ID:      1                     │`n│ Command                        │`n│ Start-Sleep -Seconds 30        │`n│ b background · x kill · esc back │`n╰────────────────────────────────╯",
                    'working', 'tasks_detail_running'
                )
                'shell-details-completed-long' = @(
                    ("╭────────────────────────────────╮`n│ Shell Details                  │`n│ Status:  ○ Completed (15s)     │`n" + ("│ output line                    │`n" * 17) + "│ esc back                       │`n╰────────────────────────────────╯"),
                    'idle', 'tasks_detail_idle'
                )
                'shell-details-running-tasks-word-preview' = @(
                    "╭────────────────────────────────╮`n│ Shell Details                  │`n│ Status:  ◉ Running (12s)       │`n│ ID:      1                     │`n│ Command                        │`n│ pwsh Tasks.ps1                 │`n│ b background · x kill · esc back │`n╰────────────────────────────────╯",
                    'working', 'tasks_detail_running'
                )
                'shell-details-permission-shaped-output' = @(
                    "╭────────────────────────────────╮`n│ Shell Details                  │`n│ Status:  ◉ Running (12s)       │`n│ Command output                 │`n│ ❯ 1. Yes                       │`n│ enter select · esc cancel      │`n│ b background · x kill · esc back │`n╰────────────────────────────────╯",
                    'working', 'tasks_detail_running'
                )
                'shell-details-running-stale-completed' = @(
                    "Shell command foo · completed (15s)`n╭────────────────────────────────╮`n│ Shell Details                  │`n│ Status:  ◉ Running (12s)       │`n│ ID:      2                     │`n│ Command                        │`n│ pwsh Tasks.ps1                 │`n│ b background · x kill · esc back │`n╰────────────────────────────────╯",
                    'working', 'tasks_detail_running'
                )
                'shell-details-running-completed-preview' = @(
                    "╭────────────────────────────────╮`n│ Shell Details                  │`n│ Status:  ◉ Running (12s)       │`n│ ID:      2                     │`n│ Command                        │`n│ Status:  ○ Completed (15s)     │`n│ b background · x kill · esc back │`n╰────────────────────────────────╯",
                    'working', 'tasks_detail_running'
                )
                'unframed-shell-running-with-unrelated-status-box' = @(
                    "Shell command pwsh Tasks.ps1 · running (12s)`n╭────────────────────────────────╮`n│ Status:  ◉ Running (12s)       │`n│ Item: diagnostic widget        │`n│ esc close                      │`n╰────────────────────────────────╯`nEsc back to tasks",
                    'idle', ''
                )
                'unrelated-status-box' = @(
                    "╭────────────────────────────────╮`n│ Status:  ◉ Running (12s)       │`n│ Item: diagnostic widget        │`n│ esc close                      │`n╰────────────────────────────────╯",
                    'idle', ''
                )
                'stale-working-before-idle-subagent-detail' = @(
                    "◉ Working · 2.2 KiB ctrl+c interrupt`nSubagent general-purpose · idle (28s)`nModel: gpt-6.1-sol`n╻▄▄▄▄`n┃ Message this subagent (idle -- will wake it)...`n╹▀▀▀▀`nEsc back to tasks · ctrl+o expand tools",
                    'idle', 'tasks_detail_idle'
                )
                'stale-running-before-idle-tasks-frame' = @(
                    "Subagent general-purpose · running (31s)`n╭────────────────╮`n│ Tasks │`n│ Subagents │`n│  No subagents │`n│ Shell Commands │`n│  No shell commands │`n│ esc close │`n╰────────────────╯",
                    'idle', 'tasks_list_idle'
                )
            }

            $crlfLegacyFrame = [string]$frames[
                'permission-wrapped-crlf-invalid-legacy-offset'
            ][0]
            $crlfLegacyLines = @([regex]::Split($crlfLegacyFrame, '\r\n'))
            $legacyRegionStartIndex = $crlfLegacyLines.Count - 24
            $utf8 = [Text.UTF8Encoding]::new($false)
            $legacyRegionOffset = 0
            for ($lineIndex = 0;
                $lineIndex -lt $legacyRegionStartIndex;
                $lineIndex++) {
                $legacyRegionOffset += $utf8.GetByteCount(
                    $crlfLegacyLines[$lineIndex]
                ) + 1
            }
            $crlfLegacyBytes = $utf8.GetBytes($crlfLegacyFrame)
            Assert (
                $crlfLegacyLines.Count -eq 27 -and
                $legacyRegionOffset -lt $crlfLegacyBytes.Length -and
                (($crlfLegacyBytes[$legacyRegionOffset] -band 0xC0) -eq 0x80)
            ) 'CRLF fixture must make the legacy 24-line byte offset land inside UTF-8'

            foreach ($frameName in $frames.Keys) {
                $framePath = Join-Path $engineRoot "$frameName.txt"
                [IO.File]::WriteAllText(
                    $framePath,
                    [string]$frames[$frameName][0],
                    [Text.UTF8Encoding]::new($false)
                )
                $json = & ($herdrCommand.Source) agent explain --file $framePath `
                    --agent copilot --json
                if ($LASTEXITCODE -ne 0) {
                    throw "Herdr explain failed for $frameName with exit $LASTEXITCODE"
                }
                $explain = $json | ConvertFrom-Json -NoEnumerate
                $rule = [string]$explain.matched_rule.id
                Assert (
                    $explain.state -ceq [string]$frames[$frameName][1] -and
                    $rule -ceq [string]$frames[$frameName][2]
                ) "$frameName classified as $($explain.state)/$rule"
            }

            $created = & ($herdrCommand.Source) workspace create `
                --cwd $engineRoot --label transition --no-focus
            if ($LASTEXITCODE -ne 0) {
                throw "Herdr workspace create failed with exit $LASTEXITCODE"
            }
            $pane = ($created | ConvertFrom-Json -NoEnumerate).result.root_pane.pane_id
            Assert (-not [string]::IsNullOrWhiteSpace($pane)) `
                'Herdr transition workspace did not return a pane id'

            $promptPattern = '(?i)(?:HERDR_READY>|PS\s+[^\r\n]*>|[A-Za-z]:[\\/][^\r\n]*>|❯)\s*$'
            $shellReady = $false
            for ($attempt = 0; $attempt -lt 75; $attempt++) {
                Start-Sleep -Milliseconds 200
                $visible = & ($herdrCommand.Source) pane read $pane `
                    --source visible --lines 20 --format text 2>$null
                $promptText = [regex]::Replace(
                    ($visible -join "`n"),
                    '\x1B\[[0-?]*[ -/]*[@-~]',
                    ''
                )
                $visibleLines = @($promptText -split '\r?\n' | Where-Object {
                    -not [string]::IsNullOrWhiteSpace($_)
                })
                $lastVisibleLine = if ($visibleLines.Count -gt 0) {
                    $visibleLines[-1]
                } else {
                    ''
                }
                if ($lastVisibleLine -match $promptPattern) {
                    $shellReady = $true
                    break
                }
            }
            Assert $shellReady `
                'transition shell did not become ready before input was sent'

            $activePath = Join-Path $engineRoot 'transition-active.txt'
            $idlePath = Join-Path $engineRoot 'transition-idle.txt'
            $signalPath = Join-Path $engineRoot 'transition-signal.txt'
            $exitPath = Join-Path $engineRoot 'transition-exit.txt'
            [IO.File]::WriteAllText(
                $activePath,
                "╭────────────────────────────────╮`n│ Tasks │`n│ Subagents │`n│ ❯ ◉ transition fixture │`n│ Shell Commands │`n│  No shell commands │`n│ ↑/↓ navigate · enter details │`n│ · x kill · esc close │`n╰────────────────────────────────╯`n",
                [Text.UTF8Encoding]::new($false)
            )
            [IO.File]::WriteAllText(
                $idlePath,
                "╭────────────────────────────────╮`n│ Tasks │`n│ Subagents │`n│ ❯ ○ transition fixture │`n│ Shell Commands │`n│  No shell commands │`n│ ↑/↓ navigate · enter details │`n│ · x kill · esc close │`n╰────────────────────────────────╯`n",
                [Text.UTF8Encoding]::new($false)
            )

            $dotnet = Get-Command dotnet -CommandType Application -ErrorAction SilentlyContinue
            if (-not $dotnet) {
                throw 'FAIL: dotnet is required for the native copilot.exe transition fixture'
            }
            $fixtureProject = Join-Path $engineRoot 'CopilotFixture.csproj'
            $fixtureSource = Join-Path $engineRoot 'Program.cs'
            $fixtureOutput = Join-Path $engineRoot 'copilot-fixture'
            [IO.File]::WriteAllText(
                $fixtureProject,
                @'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net8.0</TargetFramework>
    <AssemblyName>copilot</AssemblyName>
    <UseAppHost>true</UseAppHost>
  </PropertyGroup>
</Project>
'@,
                [Text.UTF8Encoding]::new($false)
            )
            [IO.File]::WriteAllText(
                $fixtureSource,
                @'
using System;
using System.IO;
using System.Text;
using System.Threading;

public static class Program
{
    public static int Main(string[] args)
    {
        var encoding = new UTF8Encoding(false);
        Console.OutputEncoding = encoding;
        Console.Clear();
        Console.Out.Write(File.ReadAllText(args[0], encoding));
        Console.Out.Flush();
        while (!File.Exists(args[2]))
        {
            Thread.Sleep(50);
        }
        Console.Clear();
        Console.Out.Write(File.ReadAllText(args[1], encoding));
        Console.Out.Flush();
        while (!File.Exists(args[3]))
        {
            Thread.Sleep(50);
        }
        return 0;
    }
}
'@,
                [Text.UTF8Encoding]::new($false)
            )
            $env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
            $env:DOTNET_SKIP_FIRST_TIME_EXPERIENCE = '1'
            & $dotnet.Source build $fixtureProject -c Release -o $fixtureOutput `
                --nologo --verbosity quiet -p:RestoreIgnoreFailedSources=true
            if ($LASTEXITCODE -ne 0) {
                throw "copilot.exe fixture build failed with exit $LASTEXITCODE"
            }
            $fixtureExecutable = Join-Path $fixtureOutput 'copilot.exe'
            Assert ([IO.File]::Exists($fixtureExecutable)) `
                'copilot.exe transition fixture was not built'

            $escapedFixtureExecutable = $fixtureExecutable.Replace("'", "''")
            $escapedActivePath = $activePath.Replace("'", "''")
            $escapedIdlePath = $idlePath.Replace("'", "''")
            $escapedSignalPath = $signalPath.Replace("'", "''")
            $escapedExitPath = $exitPath.Replace("'", "''")
            & ($herdrCommand.Source) pane send-text $pane `
                "& '$escapedFixtureExecutable' '$escapedActivePath' '$escapedIdlePath' '$escapedSignalPath' '$escapedExitPath'" |
                Out-Null
            & ($herdrCommand.Source) pane send-keys $pane Enter | Out-Null
            $activeStateSeen = $false
            for ($attempt = 0; $attempt -lt 75; $attempt++) {
                Start-Sleep -Milliseconds 200
                $paneState = (& ($herdrCommand.Source) pane get $pane |
                    ConvertFrom-Json -NoEnumerate).result.pane
                $visible = & ($herdrCommand.Source) pane read $pane `
                    --source visible --lines 40 --format text 2>$null
                if ($paneState.agent -ceq 'copilot' -and
                    $paneState.agent_status -ceq 'working' -and
                    ($visible -join "`n") -match '❯\s*◉\s+transition fixture') {
                    $activeStateSeen = $true
                    break
                }
            }
            Assert $activeStateSeen `
                'live Copilot pane did not publish the active /tasks state'

            [IO.File]::WriteAllText(
                $signalPath,
                'transition',
                [Text.UTF8Encoding]::new($false)
            )
            $idleStateSeen = $false
            for ($attempt = 0; $attempt -lt 75; $attempt++) {
                Start-Sleep -Milliseconds 200
                $paneState = (& ($herdrCommand.Source) pane get $pane |
                    ConvertFrom-Json -NoEnumerate).result.pane
                $visible = & ($herdrCommand.Source) pane read $pane `
                    --source visible --lines 40 --format text 2>$null
                if ($paneState.agent -ceq 'copilot' -and
                    $paneState.agent_status -ceq 'idle' -and
                    ($visible -join "`n") -match '❯\s*○\s+transition fixture') {
                    $idleStateSeen = $true
                    break
                }
            }
            Assert $idleStateSeen `
                'live Copilot pane did not transition from active /tasks to idle'

            [IO.File]::WriteAllText(
                $exitPath,
                'exit',
                [Text.UTF8Encoding]::new($false)
            )
            $fixtureExited = $false
            for ($attempt = 0; $attempt -lt 75; $attempt++) {
                Start-Sleep -Milliseconds 200
                $visible = & ($herdrCommand.Source) pane read $pane `
                    --source visible --lines 40 --format text 2>$null
                $promptText = [regex]::Replace(
                    ($visible -join "`n"),
                    '\x1B\[[0-?]*[ -/]*[@-~]',
                    ''
                )
                $visibleLines = @($promptText -split '\r?\n' | Where-Object {
                    -not [string]::IsNullOrWhiteSpace($_)
                })
                $lastVisibleLine = if ($visibleLines.Count -gt 0) {
                    $visibleLines[-1]
                } else {
                    ''
                }
                if ($lastVisibleLine -match $promptPattern) {
                    $fixtureExited = $true
                    break
                }
            }
            Assert $fixtureExited `
                'live Copilot pane did not exit its fixture cleanly'
        } finally {
            if ($null -ne $server -and -not $server.HasExited) {
                & ($herdrCommand.Source) server stop 2>$null | Out-Null
                if (-not $server.WaitForExit(10000)) {
                    $server.Kill($true)
                    $server.WaitForExit(5000)
                }
            }
            if ($null -ne $stdout) {
                $null = $stdout.Wait(1000)
            }
            if ($null -ne $stderr) {
                $null = $stderr.Wait(1000)
            }
            if ($null -ne $server) { $server.Dispose() }
        }
    }
} finally {
    foreach ($name in $environmentNames) {
        $value = $originalEnvironment[$name]
        if ($null -eq $value) {
            Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
        } else {
            Set-Item -LiteralPath "Env:$name" -Value $value
        }
    }
    if ([IO.Directory]::Exists($fixtureRoot)) {
        [IO.Directory]::Delete($fixtureRoot, $true)
    }
}

Write-Host 'PASS: Herdr Copilot test suite'
