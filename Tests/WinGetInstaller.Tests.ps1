$ErrorActionPreference = 'Stop'

$root = Split-Path $PSScriptRoot -Parent
$installer = Join-Path $root 'Environment\ENVIRONMENT-MONEY-INSTALL\03.Setup01.ps1'
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($installer, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) {
    throw "FAIL: parser errors in $installer"
}

function Import-InstallerFunction {
    param([Parameter(Mandatory)][string]$Name)

    $definition = @($ast.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq $Name
    })
    if ($definition.Count -ne 1) {
        throw "FAIL: expected one $Name definition"
    }
    Set-Item -LiteralPath "Function:script:$Name" -Value $definition[0].Body.GetScriptBlock()
}

foreach ($name in @(
        'Invoke-NativeCommandWithExitCode',
        'Add-StepWarning',
        'Set-ProtectedInstallerAcl',
        'Get-WingetExecutable',
        'Wait-WingetReady',
        'Invoke-ProcessWithTimeout',
        'Invoke-WingetListWithTimeout',
        'Invoke-WingetVerificationWithTimeout',
        'Test-WingetPackagePresent',
        'Wait-WingetPackagePresent',
        'Install-WingetPackage',
        'Test-ChocoPackagePresent',
        'Install-ChocoPackage'
    )) {
    Import-InstallerFunction -Name $name
}

function Assert {
    param($Condition, [Parameter(Mandatory)][string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
}

function Show-Info {
    param([string]$Message, [string]$Emoji, [string]$Color)
}
function Show-Warning {
    param([string]$Message, [string]$Emoji)
}
function Show-Error {
    param([string]$Message, [string]$Emoji)
}
function Show-Success {
    param([string]$Message, [string]$Emoji)
}

function Start-Sleep {
    param([double]$Seconds = 0, [int]$Milliseconds = 0)
    if ($PSBoundParameters.ContainsKey('Seconds')) {
        $script:SleepValues += $Seconds
    } elseif ($PSBoundParameters.ContainsKey('Milliseconds')) {
        $script:SleepValues += $Milliseconds / 1000
    }
}

function Get-InstallerLogPath {
    param([Parameter(Mandatory)][string]$Name)
    return Join-Path $script:TestRoot "$Name.log"
}

function Invoke-WingetListWithTimeout {
    param(
        [Parameter(Mandatory)][string]$WingetPath,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][int]$TimeoutMilliseconds
    )
    return Invoke-NativeCommandWithExitCode -Command {
        & $WingetPath list --id $Id --exact --accept-source-agreements --disable-interactivity 2>&1
    }
}

function Wait-MsiIdle {
    param([int]$TimeoutSeconds = 300)
    return $true
}

$script:TestRoot = Join-Path $env:TEMP ("WinGetInstallerTests-" + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($script:TestRoot) | Out-Null

function New-WingetFixture {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string[]]$Lines
    )

    $path = Join-Path $script:TestRoot $Name
    [IO.File]::WriteAllLines($path, (@('@echo off') + $Lines), [Text.Encoding]::ASCII)
    return $path
}

function Reset-TestState {
    $script:StepWarnings = @()
    $global:WingetFailures = @()
    $script:WingetIndex = 0
    $script:SleepValues = @()
    $script:ResolveCalls = 0
    $script:MsiWaitCalls = 0
}

function Test-StaleExitCodeDoesNotPoisonReadiness {
    Reset-TestState
    $fixture = New-WingetFixture -Name 'winget-ready-zero.cmd' -Lines @(
        'echo v1.30.310',
        'exit /b 0'
    )
    function Get-WingetExecutable {
        $script:ResolveCalls++
        return $fixture
    }

    $global:LASTEXITCODE = -1978335212
    $resolved = Wait-WingetReady

    Assert ($resolved -eq $fixture) 'ready WinGet must be returned despite a stale prior no-package exit code'
    Assert ($script:ResolveCalls -eq 2) 'readiness must resolve WinGet exactly twice'
    Assert ($global:LASTEXITCODE -eq 0) 'readiness must leave the actual successful version exit code'
    Assert (@($script:SleepValues | Where-Object { $_ -eq 5 }).Count -eq 0) 'a successful second probe must not enter the retry delay'
}

function Test-ReadinessReportsRealNonZeroExitCode {
    Reset-TestState
    $fixture = New-WingetFixture -Name 'winget-ready-one.cmd' -Lines @(
        'echo v1.30.310',
        'exit /b 1'
    )
    function Get-WingetExecutable {
        $script:ResolveCalls++
        return $fixture
    }

    $global:LASTEXITCODE = 0
    $failure = $null
    try {
        Wait-WingetReady | Out-Null
    } catch {
        $failure = $_.Exception.Message
    }

    Assert ($null -ne $failure) 'non-zero readiness probes must fail'
    Assert ($failure -match 'first: exit 1,.*second: exit 1') 'readiness must report the real non-zero version exit code'
}

function Test-ReadinessUsesSecondProbePathWithoutEarlyRetry {
    Reset-TestState
    $first = New-WingetFixture -Name 'winget-ready-first-one.cmd' -Lines @(
        'exit /b 1'
    )
    $second = New-WingetFixture -Name 'winget-ready-second-zero.cmd' -Lines @(
        'echo v1.30.311',
        'exit /b 0'
    )
    function Get-WingetExecutable {
        $script:ResolveCalls++
        if ($script:ResolveCalls -eq 1) { return $first }
        return $second
    }

    $oldErrorAction = $ErrorActionPreference
    $nativeVariable = Get-Variable -Name PSNativeCommandUseErrorActionPreference -Scope Global -ErrorAction SilentlyContinue
    $nativeVariableExisted = $null -ne $nativeVariable
    $oldNativePreference = if ($nativeVariable) { $nativeVariable.Value } else { $null }
    $oldNativeOptions = if ($nativeVariable) { $nativeVariable.Options } else { [Management.Automation.ScopedItemOptions]::None }
    if (-not $nativeVariableExisted) {
        Set-Variable -Name PSNativeCommandUseErrorActionPreference -Scope Global -Value $false
    }
    Set-Variable -Name PSNativeCommandUseErrorActionPreference -Scope Global -Value $true -Option AllScope
    try {
        $ErrorActionPreference = 'Stop'
        $resolved = Wait-WingetReady
        $verified = Test-WingetPackagePresent -WingetPath $second -Id 'Fixture.Package' -Verify {
            $PSNativeCommandUseErrorActionPreference -eq $true
        }

        Assert $verified 'the custom verification script must still execute'
        Assert ($global:PSNativeCommandUseErrorActionPreference -eq $true) 'AllScope native-command preference must be restored after readiness probes'
    } finally {
        $ErrorActionPreference = $oldErrorAction
        Remove-Variable -Name PSNativeCommandUseErrorActionPreference -Scope Global -Force -ErrorAction SilentlyContinue
        if ($nativeVariableExisted) {
            Set-Variable -Name PSNativeCommandUseErrorActionPreference -Scope Global `
                -Value $oldNativePreference -Option $oldNativeOptions -Force
        }
    }

    Assert ($resolved -eq $second) 'the successful second probe path must be used after App Installer moves the executable'
    Assert ($script:ResolveCalls -eq 2) 'the failed first probe must not prevent the second probe in the same attempt'
    Assert (@($script:SleepValues | Where-Object { $_ -eq 5 }).Count -eq 0) 'the second-probe success must not enter the five-second retry delay'
}

function Test-OuterExitCodeShadowDoesNotBreakInstall {
    Reset-TestState
    $nativeHelperDefinition = @($ast.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $_.Name -eq 'Invoke-NativeCommandWithExitCode'
    })
    $nativeHelperText = $nativeHelperDefinition[0].Extent.Text
    Assert ($nativeHelperText.Contains(
        'Set-Variable -Name PSNativeCommandUseErrorActionPreference -Scope Local -Value $false')) (
        'native wrapper must explicitly create a local suppression scope for native commands'
    )
    Assert ($nativeHelperText.Contains('$global:LASTEXITCODE')) 'native wrapper must capture the global native exit code'
    Assert ($nativeHelperText.Contains('finally') -and
        $nativeHelperText.Contains(
            'Set-Variable -Name PSNativeCommandUseErrorActionPreference -Scope Local')) (
        'native wrapper must restore the inherited preference in finally'
    )

    foreach ($name in @(
            'Set-ProtectedInstallerAcl',
            'Wait-WingetReady',
            'Install-WingetPackage',
            'Test-ChocoPackagePresent',
            'Install-ChocoPackage'
        )) {
        $definition = @($ast.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq $name
        })
        $text = $definition[0].Extent.Text
        Assert ($text.Contains('Invoke-NativeCommandWithExitCode')) "$name must route native calls through the restoring wrapper"
        Assert (-not $text.Contains('$PSNativeCommandUseErrorActionPreference = $false')) "$name must not suppress native preferences outside its actual native calls"
    }
    $presenceDefinition = @($ast.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $_.Name -eq 'Test-WingetPackagePresent'
    })
    Assert ($presenceDefinition[0].Extent.Text.Contains('Invoke-WingetListWithTimeout')) (
        'Test-WingetPackagePresent must route list queries through the bounded process helper'
    )

    $statePath = Join-Path $script:TestRoot 'fixture-installed.state'
    $fixture = New-WingetFixture -Name 'winget-install-success.cmd' -Lines @(
        'if /I "%~1"=="--version" (',
        '  echo v1.30.310',
        '  exit /b 0',
        ')',
        'if /I "%~1"=="list" (',
        '  if exist "%WINGET_TEST_STATE%" (',
        '    echo %WINGET_TEST_PACKAGE_ID% 1.0',
        '    exit /b 0',
        '  )',
        '  if /I "%WINGET_TEST_MATCH_MISS%"=="1" echo %WINGET_TEST_PACKAGE_ID% 1.0',
        '  exit /b -1978335212',
        ')',
        'if /I "%~1"=="install" (',
        '  echo installed>"%WINGET_TEST_STATE%"',
        '  exit /b 0',
        ')',
        'exit /b 99'
    )
    function Get-WingetExecutable {
        return $fixture
    }

    $oldState = $env:WINGET_TEST_STATE
    $oldId = $env:WINGET_TEST_PACKAGE_ID
    $oldMatchMiss = $env:WINGET_TEST_MATCH_MISS
    try {
        $env:WINGET_TEST_STATE = $statePath
        $env:WINGET_TEST_PACKAGE_ID = 'Fixture.Package'
        $env:WINGET_TEST_MATCH_MISS = '1'
        Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue

        $lastExitCode = 0
        $present = Test-WingetPackagePresent -WingetPath $fixture -Id 'Fixture.Package'
        Assert (-not $present) 'a matching list line with a non-zero real exit code must not count as installed under outer shadowing'

        $env:WINGET_TEST_MATCH_MISS = '0'
        $global:LASTEXITCODE = -1978335212
        Install-WingetPackage -Id 'Fixture.Package'

        Assert ($global:WingetFailures.Count -eq 0) 'the package install must not be recorded as failed'
        Assert ($script:StepWarnings.Count -eq 0) 'the successful package install must not create warnings'
        Assert (Test-Path -LiteralPath $statePath -PathType Leaf) 'the WinGet fixture install must have completed'
        Assert (Test-Path -LiteralPath (Join-Path $script:TestRoot 'winget-Fixture.Package-attempt-1.log') -PathType Leaf) 'the installer log must be created'
    } finally {
        $env:WINGET_TEST_STATE = $oldState
        $env:WINGET_TEST_PACKAGE_ID = $oldId
        $env:WINGET_TEST_MATCH_MISS = $oldMatchMiss
    }
}

function Test-InstallFailureAndRetryStateAreReportedAccurately {
    Reset-TestState
    $fixture = New-WingetFixture -Name 'winget-install-1603.cmd' -Lines @(
        'if /I "%~1"=="--version" (',
        '  echo v1.30.310',
        '  exit /b 0',
        ')',
        'if /I "%~1"=="list" exit /b -1978335212',
        'if /I "%~1"=="install" exit /b 1603',
        'exit /b 99'
    )
    function Get-WingetExecutable {
        return $fixture
    }

    $oldErrorAction = $ErrorActionPreference
    $oldNativePreference = $PSNativeCommandUseErrorActionPreference
    try {
        $ErrorActionPreference = 'Stop'
        $PSNativeCommandUseErrorActionPreference = $true
        Install-WingetPackage -Id 'Fixture.Failure'
    } finally {
        $ErrorActionPreference = $oldErrorAction
        $PSNativeCommandUseErrorActionPreference = $oldNativePreference
    }

    Assert ($global:WingetFailures -contains 'Fixture.Failure') 'exit 1603 must be aggregated as a failed package'
    Assert (($script:StepWarnings[-1].message -match 'WinGet exited 1603 and presence verification failed')) 'exit 1603 must be classified by its real native code'

    Reset-TestState
    function Wait-MsiIdle {
        param([int]$TimeoutSeconds = 300)
        $script:MsiWaitCalls++
        return $script:MsiWaitCalls -ne 2
    }
    Install-WingetPackage -Id 'Fixture.Failure'

    $finalMessage = $script:StepWarnings[-1].message
    Assert ($finalMessage -match 'Windows Installer remained busy for five minutes') 'the second-attempt MSI timeout must be preserved'
    Assert ($finalMessage -match '1603') 'the first-attempt 1603 must remain in the final diagnostic'
    Assert ($finalMessage -match 'winget-Fixture.Failure-attempt-1') 'the first-attempt log path must remain in the final diagnostic'
}

function Test-CustomVerificationHonorsDeadline {
    Reset-TestState
        $marker = Join-Path $script:TestRoot 'verify-started.marker'
        $oldMarker = $env:WINGET_VERIFY_MARKER
        try {
            for ($attempt = 1; $attempt -le 5; $attempt++) {
                $env:WINGET_VERIFY_MARKER = "$marker-$attempt"
                $stopwatch = [Diagnostics.Stopwatch]::StartNew()
                $present = Test-WingetPackagePresent -WingetPath 'unused' -Id 'Fixture.Package' `
                    -TimeoutMilliseconds 500 -Verify {
                        [IO.File]::WriteAllText($env:WINGET_VERIFY_MARKER, 'started')
                        [Threading.Thread]::Sleep(4500)
                        $true
                    }
                $stopwatch.Stop()

                Assert (-not $present) 'a custom verification result that returns after its deadline must not count as installed'
                Assert (Test-Path -LiteralPath "$marker-$attempt" -PathType Leaf) 'the long-running verification must have started before timing out'
                Assert ($stopwatch.ElapsedMilliseconds -lt 3000) 'a timed-out custom verification must return before its long-running script finishes'
            }

            $fastStopwatch = [Diagnostics.Stopwatch]::StartNew()
            $fast = Test-WingetPackagePresent -WingetPath 'unused' -Id 'Fixture.Fast' `
                -TimeoutMilliseconds 3000 -Verify {
                    $true
                }
            $fastStopwatch.Stop()
            Assert $fast 'a fast verification must still run after repeated timed-out child processes'
            Assert ($fastStopwatch.ElapsedMilliseconds -lt 3000) 'fast verification must not wait behind stale verification work'
        } finally {
            $env:WINGET_VERIFY_MARKER = $oldMarker
        }
}

function Test-ChocoVersionCompletesBeforeList {
    Reset-TestState
    $script:ChocoVersionCompleted = $false
    $script:ChocoListCalls = 0

    function choco {
        $operation = [string]$args[0]
        if ($operation -eq '--version') {
            Write-Output '2.4.0'
            $script:ChocoVersionCompleted = $true
            $global:LASTEXITCODE = 0
            return
        }
        if ($operation -eq 'list') {
            if (-not $script:ChocoVersionCompleted) {
                throw 'choco list ran before the version command completed'
            }
            if ($global:LASTEXITCODE -ne 0) {
                throw "choco list observed stale LASTEXITCODE $global:LASTEXITCODE"
            }
            $script:ChocoListCalls++
            Write-Output "$($args[1])|1.0.0"
            $global:LASTEXITCODE = 0
            return
        }
        throw "Unexpected choco operation: $operation"
    }

    $global:LASTEXITCODE = -1978335212
    $present = Test-ChocoPackagePresent -Id 'Fixture.Package'

    Assert $present 'Chocolatey package presence must verify successfully'
    Assert $script:ChocoVersionCompleted 'the version command must finish before its output is selected'
    Assert ($script:ChocoListCalls -eq 1) 'Chocolatey list must run once'
}

function Test-ArchitectureForceAndTimeoutAreForwarded {
    Reset-TestState
    $script:WingetPresenceCalls = 0
    $script:TimedWingetArgs = @()
    $script:TimedWingetMilliseconds = 0
    function Wait-WingetReady { 'C:\fixture\winget.exe' }
    function Test-WingetPackagePresent {
        $script:WingetPresenceCalls++
        return $true
    }
    function Wait-WingetPackagePresent { return $true }
    function Invoke-ProcessWithTimeout {
        param($FilePath, [string[]]$ArgumentList, [int]$TimeoutMilliseconds)
        $script:TimedWingetArgs = @($ArgumentList)
        $script:TimedWingetMilliseconds = $TimeoutMilliseconds
        [pscustomobject]@{ Output = @('fixture completed'); ExitCode = 0 }
    }

    Install-WingetPackage -Id 'Fixture.Arm64' -Architecture 'arm64' -Force `
        -TimeoutSeconds 120

    Assert ($script:WingetPresenceCalls -eq 0) 'force must skip the initial package-presence gate'
    Assert ($script:TimedWingetArgs -contains '--architecture') 'architecture switch must be forwarded'
    Assert ($script:TimedWingetArgs[[array]::IndexOf($script:TimedWingetArgs, '--architecture') + 1] -eq 'arm64') 'arm64 must be the architecture value'
    Assert ($script:TimedWingetArgs -contains '--force') 'force switch must be forwarded'
    Assert ($script:TimedWingetMilliseconds -eq 120000) 'timeout seconds must be converted to milliseconds'
    Assert ($script:StepWarnings.Count -eq 0) 'verified forced install must not warn'
    Assert ($global:WingetFailures.Count -eq 0) 'verified forced install must not fail'
}

function Test-TimedOutWinGetIsNotBlindlyRetried {
    Reset-TestState
    $script:TimedWingetCalls = 0
    $script:WingetPresenceCalls = 0
    function Wait-WingetReady { 'C:\fixture\winget.exe' }
    function Test-WingetPackagePresent {
        $script:WingetPresenceCalls++
        return $true
    }
    function Invoke-ProcessWithTimeout {
        param($FilePath, [string[]]$ArgumentList, [int]$TimeoutMilliseconds)
        $script:TimedWingetCalls++
        throw "Process timed out after $TimeoutMilliseconds milliseconds: $FilePath"
    }

    Install-WingetPackage -Id 'Fixture.Timeout' -Architecture 'arm64' -Force `
        -TimeoutSeconds 3

    Assert ($script:TimedWingetCalls -eq 1) 'timed-out WinGet mutation must not be retried'
    Assert ($script:WingetPresenceCalls -eq 0) 'timeout must be classified before any potentially-successful presence probe'
    Assert ($script:StepWarnings[-1].status -eq 'manual_action_required') 'timeout state must require manual reconciliation'
    Assert ($script:StepWarnings[-1].message -match 'state may be unknown') 'timeout diagnostic must state the unknown backend state'
    Assert ($global:WingetFailures -contains 'Fixture.Timeout') 'timed-out package must be aggregated'
}

$tests = @(
    [pscustomobject]@{ Name = 'stale WinGet exit code'; Action = ${function:Test-StaleExitCodeDoesNotPoisonReadiness} },
    [pscustomobject]@{ Name = 'real WinGet readiness exit code'; Action = ${function:Test-ReadinessReportsRealNonZeroExitCode} },
    [pscustomobject]@{ Name = 'second readiness probe under native strict mode'; Action = ${function:Test-ReadinessUsesSecondProbePathWithoutEarlyRetry} },
    [pscustomobject]@{ Name = 'outer LASTEXITCODE shadowing'; Action = ${function:Test-OuterExitCodeShadowDoesNotBreakInstall} },
    [pscustomobject]@{ Name = 'install failure and retry diagnostics'; Action = ${function:Test-InstallFailureAndRetryStateAreReportedAccurately} },
    [pscustomobject]@{ Name = 'custom verification deadline'; Action = ${function:Test-CustomVerificationHonorsDeadline} },
    [pscustomobject]@{ Name = 'Chocolatey version command completion'; Action = ${function:Test-ChocoVersionCompletesBeforeList} },
    [pscustomobject]@{ Name = 'architecture force and timeout forwarding'; Action = ${function:Test-ArchitectureForceAndTimeoutAreForwarded} },
    [pscustomobject]@{ Name = 'timed-out WinGet mutation reconciliation'; Action = ${function:Test-TimedOutWinGetIsNotBlindlyRetried} }
)

$failed = 0
try {
    foreach ($test in $tests) {
        try {
            & $test.Action
            Write-Host "PASS: $($test.Name)"
        } catch {
            $failed++
            Write-Host "FAIL: $($test.Name) -> $($_.Exception.Message)" -ForegroundColor Red
        }
    }
} finally {
    Remove-Item -LiteralPath $script:TestRoot -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failed -gt 0) { exit 1 }
Write-Host "All WinGet installer regression tests passed."
