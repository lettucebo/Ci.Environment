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

Import-InstallerFunction -Name 'Test-WindowsTerminalPackageInUse'
Import-InstallerFunction -Name 'Remove-MicrosoftWindowsTerminal'

function Assert {
    param($Condition, [Parameter(Mandatory)][string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
}

function Reset-TestState {
    $script:InstalledPresent = $true
    $script:ProvisionedPresent = $true
    $script:AppxQueryCalls = 0
    $script:ProvisionedQueryCalls = 0
    $script:RemovedInstalled = @()
    $script:RemovedProvisioned = @()
    $script:TaskListCalls = 0
    $script:TaskListResult = [pscustomobject]@{ ExitCode = 0; Output = @() }
    $script:Warnings = @()
    $script:InfoMessages = @()
    $script:SuccessMessages = @()
}

function Invoke-NativeCommandWithExitCode {
    param([Parameter(Mandatory)][scriptblock]$Command)
    $script:TaskListCalls++
    return $script:TaskListResult
}

function Get-AppxPackage {
    [CmdletBinding()]
    param([string]$Name)
    $script:AppxQueryCalls++
    if ($script:InstalledPresent) {
        return [pscustomobject]@{
            Name = 'Microsoft.WindowsTerminal'
            PackageFullName = 'Microsoft.WindowsTerminal_1.0.0.0_arm64__8wekyb3d8bbwe'
            PackageFamilyName = 'Microsoft.WindowsTerminal_Test'
        }
    }
    return @()
}

function Get-AppxProvisionedPackage {
    [CmdletBinding()]
    param([switch]$Online)
    $script:ProvisionedQueryCalls++
    if ($script:ProvisionedPresent) {
        return [pscustomobject]@{
            DisplayName = 'Microsoft.WindowsTerminal'
            PackageName = 'Microsoft.WindowsTerminal_1.0.0.0_neutral_~_8wekyb3d8bbwe'
        }
    }
    return @()
}

function Remove-AppxPackage {
    [CmdletBinding()]
    param([string]$Package)
    $script:RemovedInstalled += $Package
    $script:InstalledPresent = $false
}

function Remove-AppxProvisionedPackage {
    [CmdletBinding()]
    param([switch]$Online, [string]$PackageName)
    $script:RemovedProvisioned += $PackageName
    $script:ProvisionedPresent = $false
}

function Add-StepWarning {
    param(
        [Parameter(Mandatory)][string]$Item,
        [Parameter(Mandatory)][string]$Message,
        [string]$Status = 'failed'
    )
    $script:Warnings += [pscustomobject]@{
        Item = $Item
        Message = $Message
        Status = $Status
    }
}

function Show-Info {
    param([string]$Message, [string]$Emoji)
    $script:InfoMessages += $Message
}

function Show-Success {
    param([string]$Message, [string]$Emoji)
    $script:SuccessMessages += $Message
}

$taskListHeader = @('ImageName', 'PID', 'MemoryUsage', 'PackageName')

Reset-TestState
$script:TaskListResult = [pscustomobject]@{
    ExitCode = 0
    Output = @(
        '"WindowsTerminal.exe (App)","27488","161,272 K","Microsoft.IntelligentTerminal_0.3.3301.0_arm64__8wekyb3d8bbwe"'
    )
}
Assert (-not (Test-WindowsTerminalPackageInUse)) 'running Intelligent Terminal must not be treated as Microsoft Windows Terminal'

Reset-TestState
$script:TaskListResult = [pscustomobject]@{
    ExitCode = 0
    Output = @(
        '"WindowsTerminal.exe (App)","27488","161,272 K","Microsoft.WindowsTerminal_1.25.3131.0_arm64__8wekyb3d8bbwe"'
    )
}
Assert (Test-WindowsTerminalPackageInUse) 'running Microsoft Windows Terminal must be detected'

Reset-TestState
$script:TaskListResult = [pscustomobject]@{
    ExitCode = 0
    Output = @(
        '"WindowsTerminal.exe (App)","27488","161,272 K","N/A"'
    )
}
$taskListThrew = $false
try { [void](Test-WindowsTerminalPackageInUse) } catch { $taskListThrew = $true }
Assert $taskListThrew 'an unresolved terminal Appx package must remain an explicit unsafe state'

Reset-TestState
$script:TaskListResult = [pscustomobject]@{ ExitCode = 1; Output = @() }
$taskListThrew = $false
try { [void](Test-WindowsTerminalPackageInUse) } catch { $taskListThrew = $true }
Assert $taskListThrew 'failed tasklist query must remain an explicit unsafe state'

Reset-TestState
Remove-MicrosoftWindowsTerminal -DefaultTerminalVerified $false
Assert ($script:RemovedInstalled.Count -eq 0 -and $script:RemovedProvisioned.Count -eq 0) 'default-terminal gate must prevent Windows Terminal removal'
Assert ($script:TaskListCalls -eq 0) 'default-terminal gate must run before the Appx-process check'
Assert ($script:Warnings.Count -eq 1 -and $script:Warnings[0].Status -eq 'manual_action_required') 'default-terminal gate must require manual action'

Reset-TestState
$script:TaskListResult = [pscustomobject]@{
    ExitCode = 0
    Output = @(
        '"WindowsTerminal.exe (App)","27488","161,272 K","Microsoft.WindowsTerminal_1.25.3131.0_arm64__8wekyb3d8bbwe"'
    )
}
Remove-MicrosoftWindowsTerminal -DefaultTerminalVerified $true
Assert ($script:RemovedInstalled.Count -eq 0 -and $script:RemovedProvisioned.Count -eq 0) 'running Windows Terminal must not be removed'
Assert ($script:Warnings.Count -eq 1 -and $script:Warnings[0].Status -eq 'manual_action_required') 'running Windows Terminal must require manual action'

Reset-TestState
$script:TaskListResult = [pscustomobject]@{
    ExitCode = 0
    Output = @(
        '"WindowsTerminal.exe (App)","27488","161,272 K","Microsoft.IntelligentTerminal_0.3.3301.0_arm64__8wekyb3d8bbwe"'
    )
}
Remove-MicrosoftWindowsTerminal -DefaultTerminalVerified $true
Assert ($script:RemovedInstalled.Count -eq 1) 'user Microsoft Windows Terminal package must be removed'
Assert ($script:RemovedProvisioned.Count -eq 1) 'provisioned Microsoft Windows Terminal package must be removed'
Assert ($script:AppxQueryCalls -eq 2 -and $script:ProvisionedQueryCalls -eq 2) 'both package inventories must be re-queried after removal'
Assert ($script:Warnings.Count -eq 0 -and $script:SuccessMessages.Count -eq 1) 'verified removal must report success without warnings'

Reset-TestState
$script:InstalledPresent = $false
$script:ProvisionedPresent = $false
Remove-MicrosoftWindowsTerminal -DefaultTerminalVerified $false
Assert ($script:RemovedInstalled.Count -eq 0 -and $script:RemovedProvisioned.Count -eq 0) 'already-removed package must remain an idempotent no-op'
Assert ($script:TaskListCalls -eq 0) 'already-removed package must not query running Appx processes'
Assert ($script:InfoMessages -match 'already removed') 'already-removed package must report a skip'

$source = Get-Content -LiteralPath $installer -Raw
Assert ($source -match 'Install-WingetPackage -Id "Microsoft\.IntelligentTerminal" -AppxName "Microsoft\.IntelligentTerminal"') 'WinGet install must verify the exact Appx package name'
Assert ($source -match '\{7ABAC0AD-3AEF-4556-ABE7-C1812594E071\}' -and $source -match '\{ECC17785-94ED-4359-B545-0472B7D0275F\}') 'Intelligent Terminal delegation GUIDs must be present'
Assert ($source -match 'WindowsTerminal-settings\.json' -and $source -match 'Get-FileHash') 'Windows Terminal settings must be backed up and verified before removal'
Assert ($source -notmatch 'Microsoft\.WindowsTerminal_8wekyb3d8bbwe\\LocalState') 'Windows Terminal settings path must not remain in 03.Setup01.ps1'
Assert ($source -notmatch '\{2EACA947-7F5F-4CFA-BA87-8F7FBEEFBE69\}' -and $source -notmatch '\{E12CFF52-A866-4C77-9A90-F570A7AA2C6B\}') 'stable Windows Terminal delegation GUIDs must not remain in 03.Setup01.ps1'

Write-Host "PASS: Intelligent Terminal tests"
