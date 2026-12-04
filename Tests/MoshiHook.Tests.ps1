$ErrorActionPreference = 'Stop'
$source = Join-Path (Split-Path $PSScriptRoot -Parent) 'Environment\ENVIRONMENT-MONEY-INSTALL\06.REMOTE.ps1'
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw "FAIL: parser errors in $source" }
$nativeProcessDefinition = @($ast.EndBlock.Statements | Where-Object {
    $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and
    $_.Name -eq 'Invoke-MoshiHookProcess'
})
if ($nativeProcessDefinition.Count -ne 1) {
    throw 'FAIL: expected one native Invoke-MoshiHookProcess definition'
}
. ([scriptblock]::Create($nativeProcessDefinition[0].Extent.Text))
$script:nativeMoshiHookProcess = ${function:Invoke-MoshiHookProcess}
foreach ($name in @(
    'Test-MoshiOrchestratorChild', 'Get-MoshiPairingToken', 'Get-MoshiHookFilesRoots',
    'Test-MoshiHookE2eeEnabled', 'Install-MoshiHook',
    'Get-MoshiHookDoctorReport', 'Test-MoshiHookReadiness'
)) {
    $definition = @($ast.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq $name
    })
    if ($definition.Count -ne 1) { throw "FAIL: expected one $name definition" }
    $text = $definition[0].Extent.Text
    if ($name -eq 'Get-MoshiHookDoctorReport') {
        $constructor = '[Diagnostics.Process]::new()'
        if (($text.Split($constructor, [StringSplitOptions]::None)).Count -ne 2) {
            throw 'FAIL: expected one diagnostic process construction boundary'
        }
        $text = $text.Replace($constructor, '(New-FixtureDoctorProcess)')
    }
    . ([scriptblock]::Create($text))
}
$script:doctorReader = ${function:Get-MoshiHookDoctorReport}

$orchestratorSource = Join-Path (Split-Path $PSScriptRoot -Parent) 'Environment\ENVIRONMENT-MONEY-INSTALL\Install-All.ps1'
$orchestratorTokens = $null; $orchestratorErrors = $null
$orchestratorAst = [Management.Automation.Language.Parser]::ParseFile(
    $orchestratorSource, [ref]$orchestratorTokens, [ref]$orchestratorErrors
)
if ($orchestratorErrors.Count) { throw "FAIL: parser errors in $orchestratorSource" }
foreach ($name in 'Invoke-MoshiPairingKickoff', 'Test-MoshiPairingCanPrompt') {
    $definition = @($orchestratorAst.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq $name
    })
    if ($definition.Count -ne 1) { throw "FAIL: expected one $name definition in Install-All.ps1" }
    . ([scriptblock]::Create($definition[0].Extent.Text))
}

function Assert($Condition, [string]$Message) {
    if (-not $Condition) { throw "FAIL: $Message" }
}
$remoteHostsAssignment = @($ast.EndBlock.Statements | Where-Object {
    $_ -is [Management.Automation.Language.AssignmentStatementAst] -and
    $_.Left.Extent.Text -ceq '$remoteHosts'
})
Assert ($remoteHostsAssignment.Count -eq 1) 'Step 6 must declare exactly one shared remote-host list'
$declaredRemoteHosts = @(& ([scriptblock]::Create($remoteHostsAssignment[0].Right.Extent.Text)))
$expectedRemoteHosts = @('MONEY-PC', 'MONEY-LP3')
Assert ($declaredRemoteHosts.Count -eq $expectedRemoteHosts.Count -and
    @($declaredRemoteHosts | Where-Object { $_ -notin $expectedRemoteHosts }).Count -eq 0 -and
    @($expectedRemoteHosts | Where-Object { $_ -notin $declaredRemoteHosts }).Count -eq 0
) 'SSH-host and Moshi E2EE setup must remain limited to MONEY-PC and MONEY-LP3'
function New-FixtureSecureString {
    param([string]$Value = 'fixture-token')
    $secure = [Security.SecureString]::new()
    foreach ($character in $Value.ToCharArray()) { $secure.AppendChar($character) }
    $secure.MakeReadOnly()
    return $secure
}
function Invoke-MoshiInstallerFixture {
    param(
        [Parameter(Mandatory)][string]$InstallerCommand,
        [Parameter(Mandatory)][string]$FixtureSource
    )
    $fixtureRoot = Join-Path $env:TEMP ('CiEnvironment Moshi Installer Fixture-' + [guid]::NewGuid().ToString('N'))
    try {
        [void][IO.Directory]::CreateDirectory($fixtureRoot)
        $commandPath = Join-Path $fixtureRoot 'installer-command.ps1'
        $fixturePath = Join-Path $fixtureRoot 'fixture-install.ps1'
        $runnerPath = Join-Path $fixtureRoot 'runner.ps1'
        $resultPath = Join-Path $fixtureRoot 'result.json'
        $utf8 = [Text.UTF8Encoding]::new($false)
        [IO.File]::WriteAllText($commandPath, $InstallerCommand, $utf8)
        [IO.File]::WriteAllText($fixturePath, $FixtureSource, $utf8)
        [IO.File]::WriteAllText($runnerPath, @'
param(
    [string]$CommandPath,
    [string]$FixturePath,
    [string]$ResultPath,
    [string]$FixtureRoot
)
$ErrorActionPreference = 'Stop'
$global:FixtureScriptPath = $FixturePath
$global:FixtureRoot = $FixtureRoot
$global:FixtureRetryCount = 0
$global:FixtureRetryDelays = [Collections.Generic.List[int]]::new()
$global:FixtureLock = $null
$global:FixtureExpectedTarget = $null
$global:FixtureResult = [ordered]@{}

function Invoke-RestMethod {
    param([string]$Uri)
    if ($Uri -cne 'https://getmoshi.app/install.ps1') {
        throw "Unexpected fixture URI: $Uri"
    }
    return [IO.File]::ReadAllText(
        $global:FixtureScriptPath,
        [Text.UTF8Encoding]::new($false)
    )
}
function Start-Sleep {
    param([int]$Milliseconds)
    $global:FixtureRetryCount++
    $global:FixtureRetryDelays.Add($Milliseconds)
    if (-not [string]::IsNullOrWhiteSpace($global:FixtureExpectedTarget) -and
        ([IO.Directory]::Exists($global:FixtureExpectedTarget) -or
            [IO.File]::Exists($global:FixtureExpectedTarget))) {
        throw "Moshi retry left a partial destination: $global:FixtureExpectedTarget"
    }
    if ($null -ne $global:FixtureLock) {
        $global:FixtureLock.Dispose()
        $global:FixtureLock = $null
    }
}

try {
    $command = [IO.File]::ReadAllText(
        $CommandPath,
        [Text.UTF8Encoding]::new($false)
    )
    & ([scriptblock]::Create($command))
} finally {
    if ($null -ne $global:FixtureLock) {
        $global:FixtureLock.Dispose()
        $global:FixtureLock = $null
    }
    $result = [ordered]@{
        RetryCount  = $global:FixtureRetryCount
        RetryDelays = @($global:FixtureRetryDelays)
        Fixture     = $global:FixtureResult
    }
    [IO.File]::WriteAllText(
        $ResultPath,
        ($result | ConvertTo-Json -Depth 10 -Compress),
        [Text.UTF8Encoding]::new($false)
    )
}
'@, $utf8)

        $failure = $null
        try {
            & $script:nativeMoshiHookProcess -IncludeErrorOutput `
                -Executable (Join-Path $PSHOME 'pwsh.exe') `
                -ArgumentList @(
                    '-NoLogo', '-NoProfile', '-NonInteractive', '-OutputFormat', 'Text',
                    '-ExecutionPolicy', 'Bypass', '-File', $runnerPath,
                    $commandPath, $fixturePath, $resultPath, $fixtureRoot
                )
        } catch {
            $failure = $_.Exception.Message
        }
        $result = if ([IO.File]::Exists($resultPath)) {
            ConvertFrom-Json -InputObject ([IO.File]::ReadAllText(
                $resultPath, [Text.UTF8Encoding]::new($false)
            )) -NoEnumerate
        } else {
            $null
        }
        return [pscustomobject]@{
            Failure = $failure
            Result  = $result
        }
    } finally {
        if ([IO.Directory]::Exists($fixtureRoot)) {
            [IO.Directory]::Delete($fixtureRoot, $true)
        }
    }
}
function Invoke-MoshiHookProcess {
    param([string]$Executable, [string[]]$ArgumentList, [switch]$IncludeErrorOutput)
    $command = $ArgumentList -join ' '
    $script:calls.Add($command)
    if ($IncludeErrorOutput) { $script:diagnosticCalls.Add($command) }
    if ($command -eq $script:failCommand) { throw 'fixture settings failure' }
    if ($command -eq 'pair') { $script:paired = $true }
    if ($command -eq 'e2ee enable' -and -not $script:keepE2eeOffAfterEnable) {
        $script:e2eeEnabled = $true
    }
    if ($command -like 'set files-roots *') {
        $value = $command.Substring('set files-roots '.Length)
        $script:filesRoots = @($value -split ',' | ForEach-Object { $_.Trim() })
    }
}
function Invoke-MoshiHookQuery {
    param([string]$Executable, [string[]]$ArgumentList)
    $command = $ArgumentList -join ' '
    $script:calls.Add("query:$command")
    if ($command -eq $script:failQuery) { throw 'fixture query failure' }
    switch ($command) {
        'set files-roots' {
            if ($script:filesRoots.Count -eq 0) { return 'files-roots: none' }
            return 'files-roots: ' + ($script:filesRoots -join ',')
        }
        'e2ee status' {
            return ('e2ee: ' + $(if ($script:e2eeEnabled) { 'on' } else { 'off' }))
        }
        default { throw "Unexpected Moshi query: $command" }
    }
}
function Test-Path {
    param($LiteralPath, $PathType)
    if ($LiteralPath -like '*\Moshi\secrets.json') { return $script:paired }
    if ($LiteralPath -like '*\moshi-pairing.dat') { return $script:handoffExists }
    if ($LiteralPath -ceq 'C:\Source\Repos') { return $script:reposRootExists }
    return $true
}
function Remove-Item {
    param($LiteralPath, $ErrorAction, [switch]$Force)
    if ($LiteralPath -eq 'Env:\MOSHI_PAIRING_TOKEN') {
        $env:MOSHI_PAIRING_TOKEN = $null
        return
    }
    if ($LiteralPath -like '*\moshi-pairing.dat') {
        if ($script:failHandoffCleanup) { throw 'fixture handoff cleanup failure' }
        $script:calls.Add('handoff-cleanup')
        $script:handoffExists = $false
    }
}
function Read-Host {
    param($Prompt, [switch]$AsSecureString)
    $script:calls.Add('prompt')
    return $script:promptToken
}
function Get-Content {
    param($LiteralPath, [switch]$Raw, $ErrorAction)
    $script:calls.Add('handoff-read')
    return $script:encryptedHandoff
}
function ConvertTo-SecureString {
    param([string]$String, $ErrorAction)
    $script:calls.Add('handoff-decrypt')
    return 'fixture-decrypted-token'
}
function ConvertFrom-SecureString {
    param($SecureString)
    $script:calls.Add('handoff-encrypt')
    return 'fixture-encrypted-token'
}
function Write-LockedFile {
    param($Path, $Content, $Encoding)
    $script:lockedFiles.Add([pscustomobject]@{ Path = $Path; Content = $Content })
}
function Write-OrchLog {
    param($Message, $Level = 'Info')
    $script:orchLogs.Add([pscustomobject]@{ Message = $Message; Level = $Level })
}
function Test-MoshiPairingCanPrompt { return $script:pairingCanPrompt }
function Add-StepWarning {
    param($Item, $Message, $Status = 'failed')
    $script:warnings.Add([pscustomobject]@{ Item = $Item; Message = $Message; Status = $Status })
}
function New-ScheduledTaskAction { param($Execute, $Argument); [pscustomobject]@{ Execute = $Execute; Argument = $Argument } }
function New-ScheduledTaskTrigger { param([switch]$AtLogOn, $User); [pscustomobject]@{ AtLogOn = $AtLogOn; User = $User } }
function New-ScheduledTaskPrincipal { param($UserId, $LogonType, $RunLevel); [pscustomobject]@{ UserId = $UserId; LogonType = $LogonType; RunLevel = $RunLevel } }
function New-ScheduledTaskSettingsSet {
    param([switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries,
        [switch]$StartWhenAvailable, $MultipleInstances, $ExecutionTimeLimit)
    [pscustomobject]@{ MultipleInstances = $MultipleInstances; ExecutionTimeLimit = $ExecutionTimeLimit }
}
function Register-ScheduledTask {
    param($TaskName, $Action, $Trigger, $Principal, $Settings, [switch]$Force, $ErrorAction)
    $script:calls.Add('register')
    $script:registered = [pscustomobject]@{
        Name = $TaskName; Action = $Action; Trigger = $Trigger; Principal = $Principal; Settings = $Settings
    }
}
function Get-Process {
    param($Name, $ErrorAction)
    Assert ($Name -eq 'moshi-hook') 'only discover Moshi processes'
    [pscustomobject]@{ Id = 4242; Path = (Join-Path $env:LOCALAPPDATA 'Programs\Moshi Hook\bin\moshi-hook.exe') }
    [pscustomobject]@{ Id = 4343; Path = 'C:\OtherUser\moshi-hook.exe' }
}
function Stop-Process {
    param([Parameter(ValueFromPipeline)]$InputObject, [int]$Id, [switch]$Force)
    process { $script:calls.Add("stop:$Id") }
}
function Start-ScheduledTask {
    param($TaskName, $ErrorAction)
    Assert ($TaskName -eq 'MoshiHookServe') 'only start the managed task'
    $script:calls.Add('start')
}
function Get-MoshiHookDoctorReport {
    param($Executable)
    $script:calls.Add('readiness')
    & $script:doctorReader -Executable $Executable
}
function Get-NetTCPConnection {
    param($LocalAddress, $LocalPort, $State, $ErrorAction)
    Assert ($LocalAddress -eq '127.0.0.1' -and $LocalPort -eq 24543 -and $State -eq 'Listen') 'only probe the local Moshi gateway'
    if ($script:gatewayError) { throw 'fixture gateway query failure' }
    if ($script:gatewayReady) { [pscustomobject]@{ LocalPort = 24543 } }
}
function Get-Date { $script:fixtureNow }
function Start-Sleep {
    param($Milliseconds)
    $script:fixtureNow = $script:fixtureNow.AddSeconds(15)
}
function New-FixtureDoctorProcess {
    $process = [pscustomobject]@{
        StartInfo = $null; Id = 99999; HasExited = -not $script:doctorTimeout
        ExitCode = $script:doctorExitCode
        StandardInput = [IO.StringWriter]::new()
        StandardOutput = [IO.StringReader]::new($script:doctorJson)
        StandardError = [IO.StringReader]::new('fixture stderr must not be printed')
    }
    $process | Add-Member ScriptMethod Start {
        $script:calls.Add('doctor')
        Assert (($this.StartInfo.ArgumentList -join ' ') -eq 'doctor --json') 'one read-only JSON command without --yes'
        Assert ($this.StartInfo.RedirectStandardInput -and $this.StartInfo.RedirectStandardOutput -and
            $this.StartInfo.RedirectStandardError -and -not $this.StartInfo.UseShellExecute) 'noninteractive redirected IO'
        return $true
    }
    $process | Add-Member ScriptMethod WaitForExit {
        param($Milliseconds)
        Assert ($Milliseconds -gt 0 -and $Milliseconds -le 15000) 'bounded doctor wait'
        return (-not $script:doctorTimeout)
    }
    $process | Add-Member ScriptMethod Dispose { $script:doctorDisposed = $true }
    return $process
}
$readyJson = '{"checks":[{"group":"Multiplexers","subject":"herdr","status":"ok"}],"features":[{"id":"sessions","status":"ok"},{"id":"preview","status":"off"}]}'
function Reset-MoshiFixture {
    $script:calls = [Collections.Generic.List[string]]::new()
    $script:diagnosticCalls = [Collections.Generic.List[string]]::new()
    $script:warnings = [Collections.Generic.List[object]]::new()
    $script:lockedFiles = [Collections.Generic.List[object]]::new()
    $script:orchLogs = [Collections.Generic.List[object]]::new()
    $script:failCommand = ''
    $script:failQuery = ''
    $script:failHandoffCleanup = $false
    $script:registered = $null
    $script:doctorJson = $readyJson
    $script:doctorExitCode = 0
    $script:doctorTimeout = $false
    $script:doctorDisposed = $false
    $script:gatewayReady = $true
    $script:gatewayError = $false
    $script:paired = $true
    $script:reposRootExists = $true
    $script:filesRoots = @('C:\Existing Root')
    $script:e2eeEnabled = $false
    $script:keepE2eeOffAfterEnable = $false
    $script:handoffExists = $true
    $script:encryptedHandoff = 'fixture-encrypted-token'
    $script:promptToken = New-FixtureSecureString
    $script:pairingCanPrompt = $true
    $script:fixtureNow = [datetime]::UtcNow
    $env:CI_ENV_ORCHESTRATED = $null
    $env:CI_ENV_STEP_RESULT_PATH = $null
    $env:CI_ENV_MOSHI_PAIRING_HANDOFF_READY = $null
}

$originalComputerName = $env:COMPUTERNAME
$originalPath = $env:Path
$originalOrchestrated = $env:CI_ENV_ORCHESTRATED
$originalStepResultPath = $env:CI_ENV_STEP_RESULT_PATH
$originalMoshiPairingHandoffReady = $env:CI_ENV_MOSHI_PAIRING_HANDOFF_READY
$originalMoshiPairingToken = $env:MOSHI_PAIRING_TOKEN
$RootDir = Join-Path $env:ProgramData 'CiEnvironment'
try {
    $argumentProbeRoot = Join-Path $env:TEMP ('CiEnvironment Moshi Argument Probe-' + [guid]::NewGuid().ToString('N'))
    $originalPairingToken = $env:MOSHI_PAIRING_TOKEN
    try {
        New-Item -ItemType Directory -Path $argumentProbeRoot -Force | Out-Null
        $argumentProbeScript = Join-Path $argumentProbeRoot 'probe.ps1'
        $argumentProbeOutput = Join-Path $argumentProbeRoot 'output.txt'
        @'
param([string]$OutputPath, [string]$FilesRoots)
[IO.File]::WriteAllText($OutputPath, $FilesRoots)
'@ | Set-Content -LiteralPath $argumentProbeScript -Encoding UTF8
        $expectedFilesRoots = 'C:\Existing Root,C:\Source\Repos'
        & $script:nativeMoshiHookProcess -Executable (Join-Path $PSHOME 'pwsh.exe') -ArgumentList @(
            '-NoLogo', '-NoProfile', '-File', $argumentProbeScript,
            $argumentProbeOutput, $expectedFilesRoots
        )
        Assert ([IO.File]::ReadAllText($argumentProbeOutput) -ceq $expectedFilesRoots) 'native Moshi process arguments must preserve a Files-root list containing spaces'

        $processProbeScript = Join-Path $argumentProbeRoot 'process-probe.ps1'
        @'
param([string]$Mode)
$text = switch ($Mode) {
    'stderr' {
        "`e[31m錯誤來源：安裝檔暫時鎖定`e[0m stderr-secret"
    }
    'stdout' {
        "stdout 備援：安裝檔暫時鎖定"
    }
    'environment' {
        if ([string]::IsNullOrEmpty($env:MOSHI_PAIRING_TOKEN)) {
            'token=<absent>'
        } else {
            "token=$env:MOSHI_PAIRING_TOKEN"
        }
    }
}
$bytes = [Text.UTF8Encoding]::new($false).GetBytes($text)
$stream = if ($Mode -eq 'stdout') {
    [Console]::OpenStandardOutput()
} else {
    [Console]::OpenStandardError()
}
$stream.Write($bytes, 0, $bytes.Length)
$stream.Flush()
exit 23
'@ | Set-Content -LiteralPath $processProbeScript -Encoding UTF8

        $defaultFailure = $null
        try {
            & $script:nativeMoshiHookProcess -Executable (Join-Path $PSHOME 'pwsh.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-OutputFormat', 'Text',
                '-File', $processProbeScript, 'stderr'
            )
            throw 'native process must fail'
        } catch {
            $defaultFailure = $_.Exception.Message
        }
        Assert ($defaultFailure -like '*failed with exit code 23.*') 'default process failure must remain exit-code-only'
        Assert ($defaultFailure -notlike '*錯誤來源*' -and $defaultFailure -notlike '*stderr-secret*') 'default process failure must not persist arbitrary child output'

        $env:MOSHI_PAIRING_TOKEN = 'fixture-inherited-token'
        $diagnosticFailure = $null
        try {
            & $script:nativeMoshiHookProcess -IncludeErrorOutput -Executable (Join-Path $PSHOME 'pwsh.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-OutputFormat', 'Text',
                '-File', $processProbeScript, 'environment'
            )
            throw 'native process must fail'
        } catch {
            $diagnosticFailure = $_.Exception.Message
        }
        Assert ($diagnosticFailure -like '*failed with exit code 23.*' -and
            $diagnosticFailure -like '*token=<absent>*') 'diagnostic child must not inherit the pairing token'
        Assert ($diagnosticFailure -notlike '*fixture-inherited-token*') 'diagnostic failure must not expose the inherited pairing token'

        $diagnosticFailure = $null
        try {
            & $script:nativeMoshiHookProcess -IncludeErrorOutput -Executable (Join-Path $PSHOME 'pwsh.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-OutputFormat', 'Text',
                '-File', $processProbeScript, 'stderr'
            )
            throw 'native process must fail'
        } catch {
            $diagnosticFailure = $_.Exception.Message
        }
        Assert ($diagnosticFailure -like '*錯誤來源：安裝檔暫時鎖定*') 'diagnostic stderr must preserve UTF-8 text'
        Assert ($diagnosticFailure -notmatch '\x1B\[') 'diagnostic stderr must strip ANSI control sequences'

        $diagnosticFailure = $null
        try {
            & $script:nativeMoshiHookProcess -IncludeErrorOutput -Executable (Join-Path $PSHOME 'pwsh.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-OutputFormat', 'Text',
                '-File', $processProbeScript, 'stdout'
            )
            throw 'native process must fail'
        } catch {
            $diagnosticFailure = $_.Exception.Message
        }
        Assert ($diagnosticFailure -like '*stdout 備援：安裝檔暫時鎖定*') 'diagnostics must fall back to UTF-8 stdout when stderr is empty'
    } finally {
        $env:MOSHI_PAIRING_TOKEN = $originalPairingToken
        if ([IO.Directory]::Exists($argumentProbeRoot)) {
            [IO.Directory]::Delete($argumentProbeRoot, $true)
        }
    }

    $capturedInstallerCommand = $null
    foreach ($hostName in 'MONEY-PC', 'MONEY-LP3', 'MONEY-SLS2', 'MONEY-LP8') {
        $env:COMPUTERNAME = $hostName
        $env:Path = 'C:\Windows\System32'
        Reset-MoshiFixture
        $enableE2ee = $hostName -in $declaredRemoteHosts
        Assert ($enableE2ee -eq ($hostName -in $expectedRemoteHosts)) "$hostName must use the declared SSH-host split"
        Install-MoshiHook -PairingToken $null -EnableE2ee $enableE2ee
        Assert ($warnings.Count -eq 0) "$hostName setup must not warn: $($warnings.Message)"
        $installerCalls = @($calls | Where-Object { $_ -like '* -EncodedCommand *' })
        Assert ($installerCalls.Count -eq 1) 'run one installer'
        $installerCommand = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String(($installerCalls[0] -split ' ')[-1]))
        Assert ($installerCommand -match '\s-SkipService\b') 'installer must not start a daemon before settings or block Start-Process -Wait'
        Assert ($diagnosticCalls.Count -eq 1 -and $diagnosticCalls[0] -ceq $installerCalls[0]) 'only the bootstrap installer may opt into child error output'
        Assert ($installerCalls[0] -match '(^| )-OutputFormat Text( |$)') 'installer child must force text output instead of CLIXML'
        Assert ($installerCommand -match '\$PSStyle\.OutputRendering' -and
            $installerCommand -match 'Get-Variable -Name PSStyle') 'installer child must guard and disable PSStyle rendering'
        Assert ($installerCommand -match '\[IO\.Directory\]::Move' -and
            $installerCommand -match 'ERROR_SHARING_VIOLATION|0x80070020') 'installer child must atomically retry transient staging moves'
        if ($null -eq $capturedInstallerCommand) { $capturedInstallerCommand = $installerCommand }
        $moshiBin = Join-Path $env:LOCALAPPDATA 'Programs\Moshi Hook\bin'
        Assert (($env:Path -split ';') -contains $moshiBin) 'refresh the current process PATH after child installer'
        Assert (($env:Path -split ';') -contains 'C:\Windows\System32') 'preserve existing process PATH entries'
        Assert ($calls.Contains('set usage-collection on')) "$hostName must enable usage collection (old off default is not acceptable)"
        Assert (-not $calls.Contains('set usage-collection off')) 'must not disable usage'
        foreach ($command in @(
            'set usage-collection on', 'set always-on-discovery on', 'set host-metrics on',
            'set auto-update auto', 'set suppress-nested-agent-push off',
            'set suppress-push-without-mux off', 'set mute-push off',
            'set scan-ports all', 'set git-background-fetch on', 'set inline-visuals on',
            'install'
        )) {
            Assert ($calls.Contains($command)) "missing command: $command"
            Assert ($calls.IndexOf($command) -lt $calls.IndexOf('start')) "$command must run before daemon startup"
        }
        Assert (-not $calls.Contains('install --target copilot')) 'must not restrict hooks to Copilot'
        Assert ($calls.Contains('query:set files-roots')) 'read the existing Files roots before writing'
        Assert ($calls.Contains('set files-roots C:\Existing Root,C:\Source\Repos')) "$hostName must append the repository root without replacing existing roots"
        Assert ($calls.IndexOf('set files-roots C:\Existing Root,C:\Source\Repos') -lt $calls.IndexOf('start')) 'Files root must be applied before daemon startup'
        Assert ($calls.Contains('query:e2ee status') -eq $enableE2ee) "$hostName E2EE status probe must match its SSH-host status"
        Assert ($calls.Contains('e2ee enable') -eq $enableE2ee) "$hostName E2EE enablement must match its SSH-host status"
        if ($enableE2ee) {
            Assert ($calls.FindAll([Predicate[string]]{ param($item) $item -eq 'query:e2ee status' }).Count -eq 2) "$hostName must check E2EE before and after enablement"
            Assert ($calls.IndexOf('query:e2ee status') -lt $calls.IndexOf('e2ee enable')) 'check E2EE before enabling it'
            Assert ($calls.IndexOf('e2ee enable') -lt $calls.IndexOf('start')) 'enable E2EE before daemon startup'
            Assert ($calls.IndexOf('query:e2ee status', $calls.IndexOf('e2ee enable')) -lt $calls.IndexOf('start')) 'verify E2EE before daemon startup'
        } else {
            Assert (-not $calls.Contains('e2ee disable')) 'must not auto-disable existing E2EE on non-SSH hosts'
        }
        Assert ($calls.FindAll([Predicate[string]]{ param($item) $item -eq 'register' }).Count -eq 1) 'register exactly once'
        Assert ($calls.FindAll([Predicate[string]]{ param($item) $item -eq 'start' }).Count -eq 1) 'start exactly once'
        Assert ($registered.Name -eq 'MoshiHookServe') 'preserve task name'
        Assert ($registered.Principal.RunLevel -eq 'Limited') 'preserve Limited daemon'
        Assert ($registered.Principal.LogonType -eq 'Interactive') 'preserve desktop logon identity'
        Assert ($registered.Trigger.AtLogOn) 'preserve logon trigger'
        Assert ($registered.Settings.MultipleInstances -eq 'IgnoreNew') 'preserve single task instance'
        Assert ($registered.Action.Argument -like '* serve') 'task must run the daemon'
        Assert ($calls.Contains('stop:4242') -and -not $calls.Contains('stop:4343') -and -not $calls.Contains('stop:0')) 'stop only the selected explicit PID'
        Assert (-not $calls.Contains('pair')) 'retain existing pairing'
        Assert ($calls.IndexOf('readiness') -gt $calls.IndexOf('start')) 'check readiness after task start'
        Assert (@($calls | Where-Object { $_ -eq 'doctor' }).Count -eq 1) 'run one doctor only'
        Assert ($doctorDisposed) 'dispose diagnostic process'
        Assert (-not $calls.Contains('handoff-cleanup')) 'standalone setup must not delete the orchestrator handoff'
    }

    $lockFixture = @'
[CmdletBinding()]
param([switch]$SkipService)
Set-StrictMode -Version Latest
$source = Join-Path $global:FixtureRoot '.staging-lock-fixture'
$target = Join-Path $global:FixtureRoot 'v0.4.73-lock-fixture'
$sourceFile = Join-Path $source 'moshi-hook.exe'
[void][IO.Directory]::CreateDirectory($source)
[void][IO.Directory]::CreateDirectory($target)
[IO.File]::WriteAllText($sourceFile, 'fixture-lock')
$global:FixtureExpectedTarget = $target
$global:FixtureLock = [IO.File]::Open(
    $sourceFile,
    [IO.FileMode]::Open,
    [IO.FileAccess]::Read,
    [IO.FileShare]::Read
)
Move-Item -LiteralPath $source -Destination $target
$global:FixtureResult = [ordered]@{
    TargetFileExists = [IO.File]::Exists((Join-Path $target 'moshi-hook.exe'))
    StagingExists    = [IO.Directory]::Exists($source)
}
'@
    $lockResult = Invoke-MoshiInstallerFixture `
        -InstallerCommand $capturedInstallerCommand `
        -FixtureSource $lockFixture
    Assert ($null -eq $lockResult.Failure) "locked installer move must recover: $($lockResult.Failure)"
    Assert ($lockResult.Result.RetryCount -eq 1 -and
        @($lockResult.Result.RetryDelays).Count -eq 1 -and
        $lockResult.Result.RetryDelays[0] -eq 250) 'locked installer move must retry exactly once after the first transient failure'
    Assert ($lockResult.Result.Fixture.TargetFileExists -and
        -not $lockResult.Result.Fixture.StagingExists) 'locked installer move must atomically replace the empty release target'

    $nonEmptyFixture = @'
[CmdletBinding()]
param([switch]$SkipService)
Set-StrictMode -Version Latest
$source = Join-Path $global:FixtureRoot '.staging-nonempty-fixture'
$target = Join-Path $global:FixtureRoot 'v0.4.73-nonempty-fixture'
[void][IO.Directory]::CreateDirectory($source)
[void][IO.Directory]::CreateDirectory($target)
[IO.File]::WriteAllText((Join-Path $source 'moshi-hook.exe'), 'fixture-new')
[IO.File]::WriteAllText((Join-Path $target 'preserve.txt'), 'fixture-existing')
Move-Item -LiteralPath $source -Destination $target
'@
    $nonEmptyResult = Invoke-MoshiInstallerFixture `
        -InstallerCommand $capturedInstallerCommand `
        -FixtureSource $nonEmptyFixture
    Assert ($null -ne $nonEmptyResult.Failure -and
        $nonEmptyResult.Failure -like '*non-empty Moshi release target*') 'staging rename must reject an existing non-empty release target'
    Assert ($nonEmptyResult.Result.RetryCount -eq 0) 'non-empty release target rejection must not retry'

    $missingParentFixture = @'
[CmdletBinding()]
param([switch]$SkipService)
Set-StrictMode -Version Latest
$source = Join-Path $global:FixtureRoot '.staging-missing-parent-fixture'
$target = Join-Path (Join-Path $global:FixtureRoot 'missing-parent') 'v0.4.73-missing-parent-fixture'
[void][IO.Directory]::CreateDirectory($source)
[IO.File]::WriteAllText((Join-Path $source 'moshi-hook.exe'), 'fixture-new')
Move-Item -LiteralPath $source -Destination $target
'@
    $missingParentResult = Invoke-MoshiInstallerFixture `
        -InstallerCommand $capturedInstallerCommand `
        -FixtureSource $missingParentFixture
    Assert ($null -ne $missingParentResult.Failure) 'atomic move must fail when the destination parent does not exist'
    Assert ($missingParentResult.Result.RetryCount -eq 0) 'atomic move must not retry a non-lock destination-parent error'

    $utf8Fixture = @'
[CmdletBinding()]
param([switch]$SkipService)
throw '安裝器診斷：UTF-8 內容必須保留'
'@
    $utf8Result = Invoke-MoshiInstallerFixture `
        -InstallerCommand $capturedInstallerCommand `
        -FixtureSource $utf8Fixture
    Assert ($utf8Result.Failure -like '*安裝器診斷：UTF-8 內容必須保留*') 'encoded installer child must emit UTF-8 diagnostics through -OutputFormat Text'

    $passthroughFixture = @'
[CmdletBinding()]
param([switch]$SkipService)
Set-StrictMode -Version Latest
$sourcePath = Join-Path $global:FixtureRoot 'path-source.txt'
$pathTarget = Join-Path $global:FixtureRoot 'path-target.txt'
$pipelineSource = Join-Path $global:FixtureRoot 'pipeline-source.txt'
$pipelineTarget = Join-Path $global:FixtureRoot 'pipeline-target.txt'
$existingDirectory = Join-Path $global:FixtureRoot 'existing-directory'
$directorySource = Join-Path $global:FixtureRoot 'directory-source.txt'
[IO.File]::WriteAllText($sourcePath, 'path-new')
[IO.File]::WriteAllText($pathTarget, 'path-old')
[IO.File]::WriteAllText($pipelineSource, 'pipeline')
[IO.File]::WriteAllText($directorySource, 'directory')
[void][IO.Directory]::CreateDirectory($existingDirectory)
Move-Item -Path $sourcePath -Destination $pathTarget -Force
Get-Item -LiteralPath $pipelineSource | Move-Item -Destination $pipelineTarget
Move-Item -LiteralPath $directorySource -Destination $existingDirectory
$global:FixtureResult = [ordered]@{
    ForceOverwrite = [IO.File]::ReadAllText($pathTarget) -ceq 'path-new'
    PipelineMove   = [IO.File]::ReadAllText($pipelineTarget) -ceq 'pipeline'
    ExistingTarget = [IO.File]::ReadAllText(
        (Join-Path $existingDirectory 'directory-source.txt')
    ) -ceq 'directory'
}
'@
    $passthroughResult = Invoke-MoshiInstallerFixture `
        -InstallerCommand $capturedInstallerCommand `
        -FixtureSource $passthroughFixture
    Assert ($null -eq $passthroughResult.Failure) "Move-Item passthrough must remain compatible: $($passthroughResult.Failure)"
    Assert ($passthroughResult.Result.RetryCount -eq 0) 'Move-Item passthrough must not enter the transient retry loop'
    Assert ($passthroughResult.Result.Fixture.ForceOverwrite -and
        $passthroughResult.Result.Fixture.PipelineMove -and
        $passthroughResult.Result.Fixture.ExistingTarget) 'Move-Item proxy must preserve Path, Force, pipeline, and existing-directory behavior under strict mode'

    Reset-MoshiFixture
    $script:e2eeEnabled = $true
    Install-MoshiHook -PairingToken $null
    Assert ($warnings.Count -eq 0) 'non-SSH hosts must preserve existing E2EE without warnings'
    Assert (-not ($calls | Where-Object { $_ -like '*e2ee*' })) 'default parameter must not inspect, enable, or disable E2EE'
    Assert ($calls.Contains('start')) 'default non-E2EE setup must still start local Moshi'

    Reset-MoshiFixture
    $script:e2eeEnabled = $true
    $script:filesRoots = @('C:\Other Root', 'C:\Source\Repos')
    Install-MoshiHook -PairingToken $null -EnableE2ee $true
    Assert ($warnings.Count -eq 0) 'already-configured hosts must remain warning-free'
    Assert ($calls.FindAll([Predicate[string]]{ param($item) $item -eq 'query:e2ee status' }).Count -eq 1) 'check existing E2EE once'
    Assert (-not $calls.Contains('e2ee enable')) 'do not re-enable or rotate existing E2EE'
    Assert (-not ($calls | Where-Object { $_ -like 'set files-roots*' })) 'do not rewrite Files roots when C:\Source\Repos is already present'

    Reset-MoshiFixture
    $script:reposRootExists = $false
    $script:e2eeEnabled = $true
    Install-MoshiHook -PairingToken $null -EnableE2ee $false
    Assert ($warnings.Count -eq 1 -and $warnings[0].Item -eq 'moshi-hook.files-roots' -and
        $warnings[0].Status -eq 'manual_action_required') 'missing repository directory must warn explicitly'
    Assert (-not ($calls | Where-Object { $_ -like 'set files-roots*' })) 'leave Files roots unchanged when the repository directory is missing'
    Assert (-not ($calls | Where-Object { $_ -like '*e2ee*' })) 'preserve existing E2EE without inspecting or changing it on non-SSH hosts'
    Assert ($calls.Contains('start')) 'a missing Files root must not block local Moshi startup'

    Reset-MoshiFixture
    $script:failQuery = 'set files-roots'
    $script:e2eeEnabled = $true
    Install-MoshiHook -PairingToken $null -EnableE2ee $false
    Assert ($warnings.Count -eq 1 -and $warnings[0].Item -eq 'moshi-hook.files-roots' -and
        $warnings[0].Message -like '*fixture query failure*') 'report a Files-root query failure without guessing or replacing roots'
    Assert (-not ($calls | Where-Object { $_ -like '*e2ee*' })) 'Files-root failure must not trigger any E2EE action on non-SSH hosts'
    Assert ($calls.Contains('start')) 'a Files-root query failure must not block local Moshi startup'

    Reset-MoshiFixture
    $script:paired = $false
    Install-MoshiHook -PairingToken (New-FixtureSecureString) -EnableE2ee $true
    Assert ($warnings.Count -eq 0) "successful pairing must complete setup without warnings: $($warnings.Message -join '; ')"
    Assert ($calls.Contains('pair')) 'use the supplied pairing token'
    Assert ($calls.IndexOf('pair') -lt $calls.IndexOf('query:e2ee status')) 'check E2EE after successful pairing'
    Assert ($calls.Contains('e2ee enable')) 'enable E2EE after successful pairing'
    Assert ($calls.IndexOf('e2ee enable') -lt $calls.IndexOf('start')) 'new E2EE setup must precede daemon startup'
    Assert ($calls.FindAll([Predicate[string]]{ param($item) $item -eq 'query:e2ee status' }).Count -eq 2) 'verify E2EE after enabling it'
    Assert ($calls.IndexOf('query:e2ee status', $calls.IndexOf('e2ee enable')) -gt $calls.IndexOf('e2ee enable')) 'post-enable E2EE status check must follow the enable command'

    Reset-MoshiFixture
    $script:paired = $false
    $script:failCommand = 'pair'
    Install-MoshiHook -PairingToken (New-FixtureSecureString) -EnableE2ee $true
    Assert ($warnings.Count -eq 1 -and $warnings[0].Item -eq 'moshi-hook.pair' -and
        $warnings[0].Status -eq 'manual_action_required') 'pairing failure must be isolated as manual follow-up'
    Assert ($warnings[0].Message -like '*E2EE*' -and $warnings[0].Message -like '*Local Moshi Desktop*') 'explain the pairing/E2EE/local Desktop consequence'
    Assert ($calls.Contains('start') -and -not ($calls | Where-Object { $_ -like '*e2ee*' })) 'pairing failure must not block local Moshi or inspect/enable unpaired E2EE'

    Reset-MoshiFixture
    $script:paired = $true
    $script:failCommand = 'pair'
    Install-MoshiHook -PairingToken (New-FixtureSecureString) -EnableE2ee $true
    Assert ($warnings.Count -eq 1 -and $warnings[0].Item -eq 'moshi-hook.pair') 'failed token pairing must override stale pairing state'
    Assert (-not ($calls | Where-Object { $_ -like '*e2ee*' })) 'failed token pairing must not enable E2EE merely because secrets.json still exists'
    Assert ($calls.Contains('start')) 'failed token pairing with existing secrets must not block local Moshi'

    Reset-MoshiFixture
    $script:paired = $false
    $script:failCommand = 'pair'
    Install-MoshiHook -PairingToken (New-FixtureSecureString) -EnableE2ee $false
    Assert ($warnings.Count -eq 1 -and $warnings[0].Item -eq 'moshi-hook.pair' -and
        $warnings[0].Status -eq 'manual_action_required') 'non-SSH pairing failure must remain manual follow-up'
    Assert ($warnings[0].Message -notlike '*E2EE*' -and $warnings[0].Message -like '*mobile push*' -and
        $warnings[0].Message -like '*Local Moshi Desktop*') 'non-SSH pairing warning must describe push/Usage without E2EE'
    Assert ($calls.Contains('start') -and -not ($calls | Where-Object { $_ -like '*e2ee*' })) 'non-SSH pairing failure must preserve E2EE and still start local Moshi'

    Reset-MoshiFixture
    $script:paired = $false
    Install-MoshiHook -PairingToken (New-FixtureSecureString) -EnableE2ee $false
    Assert ($warnings.Count -eq 0) 'successful non-SSH pairing must complete setup without warnings'
    Assert ($calls.Contains('pair') -and $calls.Contains('start')) 'non-SSH pairing must pair and start local Moshi'
    Assert (-not ($calls | Where-Object { $_ -like '*e2ee*' })) 'successful non-SSH pairing must leave E2EE untouched'

    Reset-MoshiFixture
    $script:failCommand = 'e2ee enable'
    Install-MoshiHook -PairingToken $null -EnableE2ee $true
    Assert ($warnings.Count -eq 1 -and $warnings[0].Item -eq 'moshi-hook.e2ee' -and
        $warnings[0].Status -eq 'manual_action_required') 'E2EE failure must be reported without failing setup'
    Assert ($calls.Contains('start')) 'E2EE failure must not block local Moshi startup'

    Reset-MoshiFixture
    $script:keepE2eeOffAfterEnable = $true
    Install-MoshiHook -PairingToken $null -EnableE2ee $true
    Assert ($warnings.Count -eq 1 -and $warnings[0].Item -eq 'moshi-hook.e2ee' -and
        $warnings[0].Message -like '*did not report enabled*') 'E2EE must be rechecked after enablement'
    Assert ($calls.FindAll([Predicate[string]]{ param($item) $item -eq 'query:e2ee status' }).Count -eq 2) 'failed post-enable check must still query E2EE twice'
    Assert ($calls.Contains('start')) 'post-enable E2EE verification failure must not block local Moshi startup'

    Reset-MoshiFixture
    $env:CI_ENV_ORCHESTRATED = '1'
    $env:CI_ENV_STEP_RESULT_PATH = 'C:\ProgramData\CiEnvironment\logs\fixture\result.json'
    $env:CI_ENV_MOSHI_PAIRING_HANDOFF_READY = '1'
    Install-MoshiHook -PairingToken $null
    Assert ($calls.Contains('handoff-cleanup') -and -not $handoffExists) 'orchestrated Step 6 must consume and delete the handoff'

    Reset-MoshiFixture
    $script:paired = $false
    $script:failCommand = 'pair'
    $env:CI_ENV_ORCHESTRATED = '1'
    $env:CI_ENV_STEP_RESULT_PATH = 'C:\ProgramData\CiEnvironment\logs\fixture\result.json'
    $env:CI_ENV_MOSHI_PAIRING_HANDOFF_READY = '1'
    $env:MOSHI_PAIRING_TOKEN = 'fixture-inherited-token'
    Install-MoshiHook -PairingToken (New-FixtureSecureString) -EnableE2ee $false
    Assert ($calls.Contains('handoff-cleanup') -and -not $handoffExists) 'non-SSH pairing failure must still consume the orchestrator handoff'
    Assert ([string]::IsNullOrEmpty($env:MOSHI_PAIRING_TOKEN)) 'non-SSH pairing failure must clear the pairing environment variable'
    Assert ($warnings.Count -eq 1 -and $warnings[0].Item -eq 'moshi-hook.pair') 'non-SSH handoff pairing failure must remain isolated'
    Assert ($calls.Contains('start') -and -not ($calls | Where-Object { $_ -like '*e2ee*' })) 'non-SSH handoff pairing failure must not touch E2EE or block startup'

    Reset-MoshiFixture
    $env:CI_ENV_ORCHESTRATED = '1'
    $env:CI_ENV_STEP_RESULT_PATH = 'C:\ProgramData\CiEnvironment\logs\fixture\result.json'
    $env:CI_ENV_MOSHI_PAIRING_HANDOFF_READY = '0'
    Install-MoshiHook -PairingToken $null
    Assert ($handoffExists -and -not $calls.Contains('handoff-cleanup')) 'Step 6 must not delete a stale handoff rejected by the current run state'

    Reset-MoshiFixture
    $script:paired = $false
    $script:failHandoffCleanup = $true
    $handoffReady = Invoke-MoshiPairingKickoff -ComputerName 'MONEY-SLS2'
    Assert ($handoffReady -eq $false) 'a locked stale handoff must not be marked ready for this run'
    Assert (-not $calls.Contains('prompt') -and $lockedFiles.Count -eq 0) 'a stale-handoff cleanup failure must stop pairing without aborting the fresh kickoff'
    Assert (@($orchLogs | Where-Object { $_.Level -eq 'Warning' -and $_.Message -like '*will not consume*' }).Count -eq 1) 'report stale-handoff cleanup failure as a kickoff warning'

    Reset-MoshiFixture
    $script:failCommand = 'set usage-collection on'
    Install-MoshiHook -PairingToken $null
    Assert ($warnings.Count -eq 1 -and $warnings[0].Status -eq 'failed') 'settings failure must be reported'
    Assert ($warnings[0].Message -like '*fixture settings failure*') 'retain failure reason'
    Assert (-not $calls.Contains('start') -and -not $calls.Contains('register')) 'must not start after settings failure'
    Assert (-not $calls.Contains('readiness')) 'must not diagnose after settings failure'

    Reset-MoshiFixture
    $script:paired = $false
    $env:CI_ENV_ORCHESTRATED = '1'
    $env:CI_ENV_STEP_RESULT_PATH = 'C:\ProgramData\CiEnvironment\logs\fixture\result.json'
    $env:CI_ENV_MOSHI_PAIRING_HANDOFF_READY = '1'
    $token = Get-MoshiPairingToken -CanPrompt $true
    Assert ($token -eq 'fixture-decrypted-token') 'real orchestrated Step 6 must read the encrypted handoff'
    Assert ($calls.Contains('handoff-read') -and $calls.Contains('handoff-decrypt') -and
        -not $calls.Contains('prompt')) 'orchestrated Step 6 must not prompt for the token again'

    Reset-MoshiFixture
    $script:paired = $false
    $env:CI_ENV_ORCHESTRATED = '1'
    $env:CI_ENV_STEP_RESULT_PATH = 'C:\ProgramData\CiEnvironment\logs\fixture\result.json'
    $env:CI_ENV_MOSHI_PAIRING_HANDOFF_READY = '0'
    $token = Get-MoshiPairingToken -CanPrompt $true
    Assert ($null -eq $token -and -not $calls.Contains('handoff-read') -and
        -not $calls.Contains('prompt')) 'orchestrated Step 6 must ignore stale handoff data when the current run did not save a token'

    Reset-MoshiFixture
    $script:paired = $false
    $env:CI_ENV_ORCHESTRATED = '1'
    $env:CI_ENV_STEP_RESULT_PATH = $null
    $env:CI_ENV_MOSHI_PAIRING_HANDOFF_READY = '1'
    $token = Get-MoshiPairingToken -CanPrompt $true
    Assert ($token -is [Security.SecureString]) 'standalone Step 6 must prompt even if CI_ENV_ORCHESTRATED leaked into the shell'
    Assert ($calls.Contains('prompt') -and -not $calls.Contains('handoff-read')) 'stale orchestrator flag must not consume the handoff'

    Reset-MoshiFixture
    $script:paired = $true
    $token = Get-MoshiPairingToken -CanPrompt $true
    Assert ($null -eq $token -and -not $calls.Contains('prompt')) 'already-paired hosts must not prompt or read a new token'

    Reset-MoshiFixture
    $script:paired = $false
    $script:pairingCanPrompt = $false
    $null = Invoke-MoshiPairingKickoff -ComputerName 'MONEY-SLS2'
    Assert ($calls.Contains('handoff-cleanup') -and -not $handoffExists) 'fresh kickoff must clear a stale token even when prompting is unavailable'
    Assert (-not $calls.Contains('prompt') -and $lockedFiles.Count -eq 0) 'noninteractive kickoff must not prompt or persist a token on a non-remote host'

    Reset-MoshiFixture
    $script:paired = $false
    $handoffReady = Invoke-MoshiPairingKickoff -ComputerName 'MONEY-SLS2'
    Assert ($handoffReady -eq $true) 'a successfully saved pairing token must mark the handoff ready in run state'
    Assert ($calls.Contains('prompt') -and $calls.Contains('handoff-encrypt')) 'fresh kickoff must collect a token on every Windows host'
    Assert ($lockedFiles.Count -eq 1 -and $lockedFiles[0].Path -like '*\moshi-pairing.dat' -and
        $lockedFiles[0].Content -eq 'fixture-encrypted-token') 'fresh kickoff must persist the encrypted token for Step 6'

    Reset-MoshiFixture
    $script:paired = $true
    $null = Invoke-MoshiPairingKickoff -ComputerName 'MONEY-SLS2'
    Assert ($calls.Contains('handoff-cleanup') -and -not $calls.Contains('prompt')) 'fresh kickoff must clear stale handoff state and skip prompting when already paired'

    $moshiInstallCalls = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -eq 'Install-MoshiHook'
    }, $true))
    Assert ($moshiInstallCalls.Count -eq 1) 'top-level Step 6 must install Moshi Hook exactly once for every host'
    Assert ($moshiInstallCalls[0].Extent.Text.Contains('-PairingToken $script:MoshiPairingToken')) 'Step 6 must pass the pairing handoff to Moshi Hook setup'
    Assert ($moshiInstallCalls[0].Extent.Text.Contains(
        '-EnableE2ee ($env:COMPUTERNAME -in $remoteHosts)'
    )) 'Step 6 must enable E2EE only from the shared SSH-host list'
    Assert (-not [regex]::IsMatch(
        $ast.Extent.Text,
        '(?s)if\s*\(\$env:COMPUTERNAME\s+-in\s+\$remoteHosts\)\s*\{\s*Install-MoshiHook'
    )) 'Moshi installation must not remain behind the remote-host gate'
    $kickoffDefinition = @($orchestratorAst.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $_.Name -eq 'Invoke-MoshiPairingKickoff'
    })
    Assert (-not $kickoffDefinition[0].Extent.Text.Contains('MONEY-PC')) 'kickoff pairing must no longer depend on a host-name allowlist'
    $stepDefinition = @($orchestratorAst.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Invoke-Step'
    })
    Assert ($stepDefinition[0].Extent.Text.Contains('Remove-Item Env:CI_ENV_ORCHESTRATED')) 'Invoke-Step must restore the parent CI_ENV_ORCHESTRATED environment'
    Assert ($stepDefinition[0].Extent.Text.Contains('CI_ENV_MOSHI_PAIRING_HANDOFF_READY')) 'Invoke-Step must pass the persisted pairing-handoff readiness flag to Step 6 and clean it up'
    $orchestratorDefinition = @($orchestratorAst.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $_.Name -eq 'Invoke-Orchestrator'
    })
    Assert ($orchestratorDefinition[0].Extent.Text.Contains('moshiPairingHandoffReady = $moshiPairingHandoffReady')) 'fresh run state must record whether Step 6 may consume a token'

    $cases = @(
        @{ Name = 'version mismatch with exit zero'; Json = $readyJson.Replace('"subject":"herdr","status":"ok"', '"subject":"herdr","status":"fail","detail":"CLI 0.9.5 / server 0.9.0"'); Reason = 'CLI 0.9.5 / server 0.9.0' },
        @{ Name = 'sessions failure'; Json = $readyJson.Replace('"id":"sessions","status":"ok"', '"id":"sessions","status":"fail"'); Reason = 'sessions' },
        @{ Name = 'singleton checks'; Json = '{"checks":{"group":"Multiplexers","subject":"herdr","status":"ok"},"features":[{"id":"sessions","status":"ok"}]}'; Reason = 'arrays' },
        @{ Name = 'singleton features'; Json = '{"checks":[{"group":"Multiplexers","subject":"herdr","status":"ok"}],"features":{"id":"sessions","status":"ok"}}'; Reason = 'arrays' },
        @{ Name = 'array status'; Json = $readyJson.Replace('"subject":"herdr","status":"ok"', '"subject":"herdr","status":["ok","fail"]'); Reason = 'scalar' },
        @{ Name = 'array session status'; Json = $readyJson.Replace('"id":"sessions","status":"ok"', '"id":"sessions","status":["ok","fail"]'); Reason = 'scalar' },
        @{ Name = 'array identifier'; Json = $readyJson.Replace('"subject":"herdr"', '"subject":["herdr","other"]'); Reason = 'scalar' },
        @{ Name = 'missing entry'; Json = $readyJson.Replace('"id":"sessions"', '"id":"other"'); Reason = 'exactly one' },
        @{ Name = 'duplicate entry'; Json = $readyJson.Replace('"features":[', '"features":[{"id":"sessions","status":"ok"},'); Reason = 'exactly one' },
        @{ Name = 'unknown status'; Json = $readyJson.Replace('"id":"sessions","status":"ok"', '"id":"sessions","status":"unknown"'); Reason = 'unknown' },
        @{ Name = 'invalid JSON'; Json = '{invalid'; Reason = 'invalid JSON' },
        @{ Name = 'root array'; Json = "[$readyJson]"; Reason = 'object' },
        @{ Name = 'native failure'; ExitCode = 23; Reason = 'exit code 23' },
        @{ Name = 'doctor timeout'; Timeout = $true; Reason = 'timed out' },
        @{ Name = 'gateway timeout'; GatewayReady = $false; Reason = 'gateway' },
        @{ Name = 'gateway query failure'; GatewayError = $true; Reason = 'fixture gateway query failure' }
    )
    foreach ($case in $cases) {
        Reset-MoshiFixture
        if ($case.ContainsKey('Json')) { $script:doctorJson = $case.Json }
        if ($case.ContainsKey('ExitCode')) { $script:doctorExitCode = $case.ExitCode }
        if ($case.ContainsKey('Timeout')) { $script:doctorTimeout = $case.Timeout }
        if ($case.ContainsKey('GatewayReady')) { $script:gatewayReady = $case.GatewayReady }
        if ($case.ContainsKey('GatewayError')) { $script:gatewayError = $case.GatewayError }
        Test-MoshiHookReadiness -Executable 'fixture-moshi.exe'
        Assert ($warnings.Count -eq 1 -and $warnings[0].Item -eq 'moshi-hook.readiness' -and
            $warnings[0].Status -eq 'manual_action_required') "$($case.Name): one explicit readiness warning"
        Assert ($warnings[0].Message.Contains($case.Reason)) "$($case.Name): retain reason, got $($warnings[0].Message)"
        Assert ($warnings[0].Message -like '*Save*' -and $warnings[0].Message -like '*doctor --json*') 'include manual follow-up'
        Assert ($warnings[0].Message -notlike '*fixture stderr*') 'do not print raw diagnostic streams'
        Assert (@($calls | Where-Object { $_ -like 'stop:*' -and $_ -ne 'stop:99999' }).Count -eq 0) 'never stop another process'
        Assert ($calls.Contains('stop:99999') -eq [bool]$case.Timeout) 'only terminate the fresh diagnostic on timeout'
        Assert (-not $calls.Contains('start') -and -not $calls.Contains('register')) 'no repair or task restart'
        if ($calls.Contains('doctor')) { Assert ($doctorDisposed) 'dispose after diagnostic failure' }
    }
    Reset-MoshiFixture
    $script:paired = $false
    Install-MoshiHook -PairingToken $null -EnableE2ee $true
    Assert ($warnings.Count -eq 1 -and $warnings[0].Item -eq 'moshi-hook' -and
        $warnings[0].Status -eq 'manual_action_required') 'preserve the unpaired manual-action warning'
    Assert ($warnings[0].Message -like '*Local Moshi Desktop*' -and
        $warnings[0].Message -like '*E2EE*') 'SSH-host warning must explain local Desktop and deferred E2EE'
    Assert ($calls.Contains('start') -and -not ($calls | Where-Object { $_ -like '*e2ee*' })) 'start local Moshi but defer E2EE while unpaired'

    Reset-MoshiFixture
    $script:paired = $false
    Install-MoshiHook -PairingToken $null
    Assert ($warnings.Count -eq 1 -and $warnings[0].Item -eq 'moshi-hook' -and
        $warnings[0].Status -eq 'manual_action_required') 'non-SSH hosts must preserve the unpaired manual-action warning'
    Assert ($warnings[0].Message -like '*Local Moshi Desktop*' -and
        $warnings[0].Message -like '*mobile push*' -and $warnings[0].Message -notlike '*E2EE*') 'non-SSH unpaired warning must describe push/Usage without E2EE'
    Assert ($calls.Contains('start') -and -not ($calls | Where-Object { $_ -like '*e2ee*' })) 'non-SSH unpaired setup must not inspect or change E2EE'
    Reset-MoshiFixture
    $script:doctorJson = $cases[0].Json
    Install-MoshiHook -PairingToken $null
    Assert ($warnings.Count -eq 1 -and $warnings[0].Item -eq 'moshi-hook.readiness') 'wire diagnostic warning into the installer without generic setup failure'
    Write-Output "PASS: Moshi all-host free features, pairing, SSH-host-only E2EE, startup ordering and readiness ($($cases.Count) diagnostic failure cases)."
} finally {
    $env:COMPUTERNAME = $originalComputerName
    $env:Path = $originalPath
    $env:CI_ENV_ORCHESTRATED = $originalOrchestrated
    $env:CI_ENV_STEP_RESULT_PATH = $originalStepResultPath
    $env:CI_ENV_MOSHI_PAIRING_HANDOFF_READY = $originalMoshiPairingHandoffReady
    $env:MOSHI_PAIRING_TOKEN = $originalMoshiPairingToken
}
