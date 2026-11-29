$ErrorActionPreference = 'Stop'
$source = Join-Path (Split-Path $PSScriptRoot -Parent) 'Environment\ENVIRONMENT-MONEY-INSTALL\04.Setup02.ps1'
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw "FAIL: parser errors in $source" }
foreach ($name in
    'Set-GpgAgentCachePolicy', 'Initialize-GpgLogonPolicy',
    'Invoke-GpgLogonWarmup', 'New-GpgLogonAction', 'Resolve-IdentitySid', 'Register-GpgLogonWarmup'
) {
    $definition = @($ast.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq $name
    })
    if ($definition.Count -ne 1) { throw "FAIL: expected one $name definition" }
    . ([scriptblock]::Create($definition[0].Extent.Text))
}

$setupSource = Join-Path (Split-Path $PSScriptRoot -Parent) 'Environment\ENVIRONMENT-MONEY-INSTALL\03.Setup01.ps1'
$setupTokens = $null; $setupErrors = $null
$setupAst = [Management.Automation.Language.Parser]::ParseFile($setupSource, [ref]$setupTokens, [ref]$setupErrors)
if ($setupErrors.Count) { throw "FAIL: parser errors in $setupSource" }
$cacheDefinition = @($setupAst.EndBlock.Statements | Where-Object {
    $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Set-GpgAgentCachePolicy'
})
if ($cacheDefinition.Count -ne 1) { throw 'FAIL: expected one Set-GpgAgentCachePolicy definition' }
. ([scriptblock]::Create($cacheDefinition[0].Extent.Text))

function Assert($Condition, [string]$Message) {
    if (-not $Condition) { throw "FAIL: $Message" }
}

function New-ScheduledTaskAction {
    param($Execute, $Argument)
    [pscustomobject]@{ Execute = $Execute; Arguments = $Argument }
}

function New-ScheduledTaskTrigger {
    param([switch]$AtLogOn, $User)
    [pscustomobject]@{ AtLogOn = $AtLogOn.IsPresent; UserId = $User; Delay = $null }
}

function New-ScheduledTaskPrincipal {
    param($UserId, $LogonType, $RunLevel)
    [pscustomobject]@{ UserId = $UserId; LogonType = $LogonType; RunLevel = $RunLevel }
}

function New-ScheduledTaskSettingsSet {
    param(
        [switch]$AllowStartIfOnBatteries,
        [switch]$DontStopIfGoingOnBatteries,
        [switch]$StartWhenAvailable,
        $MultipleInstances
    )
    [pscustomobject]@{
        AllowStartIfOnBatteries    = $AllowStartIfOnBatteries.IsPresent
        DontStopIfGoingOnBatteries = $DontStopIfGoingOnBatteries.IsPresent
        StartWhenAvailable        = $StartWhenAvailable.IsPresent
        MultipleInstances          = $MultipleInstances
    }
}

function Register-ScheduledTask {
    param(
        $TaskName, $Action, $Trigger, $Principal, $Settings, $Description,
        [switch]$Force, $ErrorAction
    )
    $delay = if ($script:taskFixture.WrongDelay) { 'PT1M' } else { $Trigger.Delay }
    $runLevel = if ($script:taskFixture.WrongPrincipal) { 'Highest' } else { $Principal.RunLevel }
    $script:taskFixture.Registrations++
    $script:taskFixture.StartCalls += 0
    $script:registeredTask = [pscustomobject]@{
        TaskName    = $TaskName
        Actions     = @($Action)
        Triggers    = @([pscustomobject]@{
            AtLogOn = $Trigger.AtLogOn
            UserId  = $Trigger.UserId
            Delay   = $delay
        })
        Principal   = [pscustomobject]@{
            UserId    = $Principal.UserId
            LogonType = $Principal.LogonType
            RunLevel  = $runLevel
        }
        Settings    = $Settings
        Description = $Description
        Force       = $Force.IsPresent
    }
}

function Get-ScheduledTask {
    param($TaskName, $ErrorAction)
    if ($script:registeredTask.TaskName -ne $TaskName) { return $null }
    return $script:registeredTask
}

function Start-ScheduledTask {
    param($TaskName, $ErrorAction)
    $script:taskFixture.StartCalls++
}

function New-NativeResult {
    param([int]$ExitCode = 0, [string]$Stdout = '', [string]$Stderr = '')
    [pscustomobject]@{ ExitCode = $ExitCode; Stdout = $Stdout; Stderr = $Stderr }
}

function New-GpgFixture {
    $fixture = [ordered]@{
        SigningKey     = '0123456789ABCDEF0123456789ABCDEF01234567'
        Format         = $null
        GpgProgram     = 'C:\FixtureGnuPG\gpg.exe'
        OpenPgpProgram = $null
        DefaultTtl     = '604800'
        MaxTtl         = '604800'
        IgnoreSigning  = $false
        ExternalCache  = $false
        GpgExitCode    = 0
        Calls          = [Collections.Generic.List[object]]::new()
    }
    return $fixture
}

function Get-GpgFixtureAgentOptions {
    param([hashtable]$Fixture)
    $ignore = if ($Fixture.IgnoreSigning) { '1' } else { '' }
    $external = if ($Fixture.ExternalCache) { '' } else { '1' }
    $lines = @(
        "default-cache-ttl:24:0:expire cached PINs after N seconds:3:3:N:600::$($Fixture.DefaultTtl)",
        "max-cache-ttl:24:2:set maximum PIN cache lifetime to N seconds:3:3:N:7200::$($Fixture.MaxTtl)",
        "ignore-cache-for-signing:8:0:do not use the PIN cache when signing:0:0::::${ignore}",
        "no-allow-external-cache:8:0:disallow external cache:0:0::::${external}"
    )
    return ($lines -join "`n")
}

function Invoke-NativeFixture {
    param($Executable, [string[]]$ArgumentList, [AllowNull()][string]$InputText)
    $fixture = $script:fixture
    $fixture.Calls.Add([pscustomobject]@{
        Executable  = $Executable
        ArgumentList = @($ArgumentList)
        InputText   = $InputText
    })
    $command = $ArgumentList -join ' '
    if ($Executable -eq 'git') {
        switch ($command) {
            'config --global --get user.signingkey' {
                if ([string]::IsNullOrWhiteSpace($fixture.SigningKey)) { return New-NativeResult -ExitCode 1 }
                return New-NativeResult -Stdout "$($fixture.SigningKey)`n"
            }
            'config --global --get gpg.format' {
                if ($null -eq $fixture.Format) { return New-NativeResult -ExitCode 1 }
                return New-NativeResult -Stdout "$($fixture.Format)`n"
            }
            'config --global --get gpg.program' {
                if ([string]::IsNullOrWhiteSpace($fixture.GpgProgram)) { return New-NativeResult -ExitCode 1 }
                return New-NativeResult -Stdout "$($fixture.GpgProgram)`n"
            }
            'config --global --get gpg.openpgp.program' {
                if ($null -eq $fixture.OpenPgpProgram) { return New-NativeResult -ExitCode 1 }
                return New-NativeResult -Stdout "$($fixture.OpenPgpProgram)`n"
            }
            default { throw "FAIL: unexpected Git command $command" }
        }
    }
    if ($Executable -eq (Join-Path (Split-Path $fixture.GpgProgram -Parent) 'gpgconf.exe')) {
        Assert (($ArgumentList -join ' ') -eq '--list-options gpg-agent') 'read gpg-agent options without changing them'
        return New-NativeResult -Stdout (Get-GpgFixtureAgentOptions -Fixture $fixture)
    }
    if ($Executable -eq $fixture.GpgProgram) {
        return New-NativeResult -ExitCode $fixture.GpgExitCode
    }
    throw "FAIL: unexpected executable $Executable"
}

function Test-FixtureFile {
    param($LiteralPath)
    return [IO.Path]::GetFullPath($LiteralPath) -eq [IO.Path]::GetFullPath($script:fixture.GpgProgram) -or
        [IO.Path]::GetFullPath($LiteralPath) -eq [IO.Path]::GetFullPath(
            (Join-Path (Split-Path $script:fixture.GpgProgram -Parent) 'gpgconf.exe'))
}

function Invoke-FixtureWarmup {
    param([hashtable]$Fixture)
    $script:fixture = $Fixture
    Invoke-GpgLogonWarmup -InvokeNative ${function:Invoke-NativeFixture} -TestFile ${function:Test-FixtureFile}
}

$fixture = New-GpgFixture
$result = Invoke-FixtureWarmup -Fixture $fixture
Assert ($result -eq 0) (
    "valid Git and GPG settings must warm the configured signing key; result=$result; " +
    "calls=$($fixture.Calls.Executable -join ',')"
)
$gpgCalls = @($fixture.Calls | Where-Object { $_.Executable -eq $fixture.GpgProgram })
Assert ($gpgCalls.Count -eq 1) 'sign exactly once'
$expectedArguments = @(
    '--pinentry-mode', 'ask', '--no-tty',
    '--local-user', $fixture.SigningKey,
    '--armor', '--detach-sign', '--output', '-'
)
Assert (($gpgCalls[0].ArgumentList -join "`n") -ceq ($expectedArguments -join "`n")) 'use the configured key and graphical Pinentry mode'
Assert ($gpgCalls[0].InputText -ceq 'Ci.Environment GPG cache warm-up') 'sign only the fixed probe text'

foreach ($case in @(
    @{ Name = 'missing signing key'; Change = { $fixture.SigningKey = '' } },
    @{ Name = 'non OpenPGP format'; Change = { $fixture.Format = 'x509' } },
    @{ Name = 'wrong default TTL'; Change = { $fixture.DefaultTtl = '7200' } },
    @{ Name = 'wrong maximum TTL'; Change = { $fixture.MaxTtl = '7200' } },
    @{ Name = 'signing cache disabled'; Change = { $fixture.IgnoreSigning = $true } },
    @{ Name = 'external cache enabled'; Change = { $fixture.ExternalCache = $true } },
    @{ Name = 'conflicting OpenPGP program'; Change = { $fixture.OpenPgpProgram = 'C:\OtherGnuPG\gpg.exe' } }
)) {
    $fixture = New-GpgFixture
    & $case.Change
    $result = Invoke-FixtureWarmup -Fixture $fixture
    Assert ($result -eq 20) "$($case.Name) must return precondition failure"
    $gpgCalls = @($fixture.Calls | Where-Object { $_.Executable -eq $fixture.GpgProgram })
    Assert ($gpgCalls.Count -eq 0) "$($case.Name) must not invoke signing"
}

$fixture = New-GpgFixture
$fixture.GpgExitCode = 2
$result = Invoke-FixtureWarmup -Fixture $fixture
Assert ($result -eq 21) 'Pinentry cancellation or signing failure must return signing failure'
$gpgCalls = @($fixture.Calls | Where-Object { $_.Executable -eq $fixture.GpgProgram })
Assert ($gpgCalls.Count -eq 1) 'Pinentry failure must not retry'

$action = New-GpgLogonAction -PowerShellPath 'C:\Program Files\PowerShell\7\pwsh.exe'
Assert ($action.Execute -eq 'C:\Program Files\PowerShell\7\pwsh.exe') 'task action must use the provided PowerShell 7 path'
$match = [regex]::Match($action.Arguments, '(?:^| )-EncodedCommand ([A-Za-z0-9+/=]+)$')
Assert ($match.Success) 'task action must contain a valid encoded command'
$payload = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($match.Groups[1].Value))
$payloadTokens = $null; $payloadErrors = $null
$payloadAst = [Management.Automation.Language.Parser]::ParseInput($payload, [ref]$payloadTokens, [ref]$payloadErrors)
Assert (-not $payloadErrors) 'encoded logon payload must parse'
$payloadFunctions = @($payloadAst.EndBlock.Statements | Where-Object {
    $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Invoke-GpgLogonWarmup'
})
Assert ($payloadFunctions.Count -eq 1) 'encoded payload must be self-contained'
Assert ($payload -notmatch '\$PSScriptRoot') 'encoded payload must not depend on local sibling files'

$configPath = Join-Path ([IO.Path]::GetTempPath()) "CiEnvironment-gpg-agent-$([Guid]::NewGuid()).conf"
try {
    @(
        '# preserve this setting',
        'pinentry-program C:\FixtureGnuPG\pinentry.exe',
        'default-cache-ttl 600',
        'max-cache-ttl 7200',
        'max-cache-ttl 14400'
    ) | Set-Content -LiteralPath $configPath -Encoding utf8NoBOM
    Set-GpgAgentCachePolicy -Path $configPath
    $policyLines = @(Get-Content -LiteralPath $configPath)
    Assert (($policyLines | Where-Object { $_ -eq 'default-cache-ttl 604800' }).Count -eq 1) 'write one seven-day default cache TTL'
    Assert (($policyLines | Where-Object { $_ -eq 'max-cache-ttl 604800' }).Count -eq 1) 'write one seven-day maximum cache TTL'
    Assert (($policyLines | Where-Object { $_ -eq 'no-allow-external-cache' }).Count -eq 1) 'disable external passphrase caching'
    Assert ($policyLines -contains 'pinentry-program C:\FixtureGnuPG\pinentry.exe') 'preserve unrelated GPG agent settings'
    $firstBytes = [IO.File]::ReadAllBytes($configPath)
    Set-GpgAgentCachePolicy -Path $configPath
    $secondBytes = [IO.File]::ReadAllBytes($configPath)
    Assert ([Linq.Enumerable]::SequenceEqual[byte]($firstBytes, $secondBytes)) 'GPG policy update must be byte-idempotent'
} finally {
    Remove-Item -LiteralPath $configPath -Force -ErrorAction SilentlyContinue
}

$script:taskFixture = @{ Registrations = 0; StartCalls = 0; WrongDelay = $false; WrongPrincipal = $false }
$script:registeredTask = $null
$sid = 'S-1-5-21-111111111-222222222-333333333-1001'
$gpgHome = Join-Path ([IO.Path]::GetTempPath()) "CiEnvironment-gpg-home-$([Guid]::NewGuid())"
New-Item -ItemType Directory -Path $gpgHome -Force | Out-Null
$gpgconfFixture = Join-Path $gpgHome 'gpgconf-fixture.ps1'
@"
Write-Output '$gpgHome'
"@ | Set-Content -LiteralPath $gpgconfFixture -Encoding utf8NoBOM
$upgradeConfig = Join-Path $gpgHome 'gpg-agent.conf'
@('default-cache-ttl 604800', 'max-cache-ttl 604800') |
    Set-Content -LiteralPath $upgradeConfig -Encoding utf8NoBOM
Register-GpgLogonWarmup -Sid $sid -PowerShellPath 'C:\Program Files\PowerShell\7\pwsh.exe' `
    -GpgconfPath $gpgconfFixture | Out-Null
Assert ((Get-Content -LiteralPath $upgradeConfig) -contains 'no-allow-external-cache') `
    'Step 4 registration must repair the current two-line GPG policy'
Assert ($taskFixture.Registrations -eq 1) 'register the logon task exactly once'
Assert ($taskFixture.StartCalls -eq 0) 'installation must not start the interactive GPG task'
Assert ($registeredTask.TaskName -eq 'StartGpgAgentAtLogon') 'preserve the managed task name'
Assert ($registeredTask.Force) 'rerunning setup must replace the managed task'
Assert ($registeredTask.Actions.Count -eq 1) 'register one task action'
Assert ($registeredTask.Actions[0].Execute -eq 'C:\Program Files\PowerShell\7\pwsh.exe') 'run the logon task with PowerShell 7'
Assert ($registeredTask.Triggers[0].AtLogOn) 'use a logon trigger'
Assert ($registeredTask.Triggers[0].UserId -eq $sid) 'bind the trigger to the current interactive SID'
Assert ($registeredTask.Triggers[0].Delay -eq 'PT30S') 'delay the password prompt by 30 seconds'
Assert ($registeredTask.Principal.UserId -eq $sid) 'run under the current interactive SID'
Assert ($registeredTask.Principal.LogonType -eq 'Interactive') 'the task must have access to the desktop'
Assert ($registeredTask.Principal.RunLevel -eq 'Limited') 'do not elevate the GPG task'
Assert ($registeredTask.Settings.MultipleInstances -eq 'IgnoreNew') 'ignore duplicate logon starts'

foreach ($failure in 'WrongDelay', 'WrongPrincipal') {
    $script:taskFixture = @{
        Registrations = 0
        StartCalls = 0
        WrongDelay = $failure -eq 'WrongDelay'
        WrongPrincipal = $failure -eq 'WrongPrincipal'
    }
    $script:registeredTask = $null
    $threw = $false
    try {
        Register-GpgLogonWarmup -Sid $sid -PowerShellPath 'C:\Program Files\PowerShell\7\pwsh.exe' `
            -GpgconfPath $gpgconfFixture | Out-Null
    } catch {
        $threw = $true
    }
    Assert $threw "$failure must fail post-registration verification"
}
Remove-Item -LiteralPath $gpgHome -Recurse -Force
Write-Host 'PASS: GPG logon action validates configuration and warms only the configured key.'
