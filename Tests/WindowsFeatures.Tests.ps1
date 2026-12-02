$ErrorActionPreference = 'Stop'

$root = Split-Path $PSScriptRoot -Parent
$installer = Join-Path $root 'Environment\ENVIRONMENT-MONEY-INSTALL\03.Setup01.ps1'
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($installer, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) {
    throw "FAIL: parser errors in $installer"
}

function Get-InstallerBlock {
    param([Parameter(Mandatory)][string]$Marker)

    $definition = @($ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.ScriptBlockAst] -and
            -not [object]::ReferenceEquals($node, $ast) -and
            $node.Extent.Text.Contains($Marker)
        }, $true)) | Sort-Object { $_.Extent.Text.Length } | Select-Object -First 1
    if (-not $definition) { throw "FAIL: expected an installer block containing '$Marker'" }
    $definition.GetScriptBlock()
}

function Get-TopLevelSectionStatements {
    param(
        [Parameter(Mandatory)][string]$StartMarker,
        [Parameter(Mandatory)][string]$EndMarker
    )

    $statements = @($ast.EndBlock.Statements)
    $startIndexes = @()
    $endIndexes = @()
    for ($index = 0; $index -lt $statements.Count; $index++) {
        $text = $statements[$index].Extent.Text
        if ($text.Contains('Show-Section') -and $text.Contains($StartMarker)) {
            $startIndexes += $index
        }
        if ($text.Contains('Show-Section') -and $text.Contains($EndMarker)) {
            $endIndexes += $index
        }
    }

    if ($startIndexes.Count -ne 1) {
        throw "FAIL: expected one top-level '$StartMarker' marker; found $($startIndexes.Count)"
    }
    if ($endIndexes.Count -ne 1) {
        throw "FAIL: expected one top-level '$EndMarker' marker; found $($endIndexes.Count)"
    }
    if ($startIndexes[0] -ge $endIndexes[0]) {
        throw "FAIL: top-level section '$StartMarker' does not precede '$EndMarker'"
    }

    $sectionStatements = @($statements[$startIndexes[0]..($endIndexes[0] - 1)])
    $sectionText = ($sectionStatements | ForEach-Object { $_.Extent.Text }) -join "`r`n"
    foreach ($requiredToken in @('TelnetClient', 'Microsoft-Hyper-V', 'Containers-DisposableClientVM')) {
        if (-not $sectionText.Contains($requiredToken)) {
            throw "FAIL: extracted section '$StartMarker' is missing '$requiredToken'"
        }
    }
    foreach ($forbiddenToken in @(
        'shutdown.exe',
        'Install-WingetPackage',
        'Install-ChocoPackage',
        'Stop-Process'
    )) {
        if ($sectionText.Contains($forbiddenToken)) {
            throw "FAIL: extracted section '$StartMarker' unexpectedly contains '$forbiddenToken'"
        }
    }

    $sectionTokens = $null
    $sectionErrors = $null
    $sectionAst = [Management.Automation.Language.Parser]::ParseInput(
        $sectionText,
        [ref]$sectionTokens,
        [ref]$sectionErrors
    )
    if ($sectionErrors.Count) {
        throw "FAIL: parser errors in extracted section '$StartMarker'"
    }

    $allowedCommands = @(
        'Show-Section',
        'Show-Info',
        'Show-Success',
        'Show-Warning',
        'Enable-WindowsOptionalFeature',
        'Add-StepWarning'
    )
    $commands = @($sectionAst.FindAll({
            param($node)
            $node -is [Management.Automation.Language.CommandAst]
        }, $true))
    foreach ($command in $commands) {
        $commandName = $command.GetCommandName()
        if ([string]::IsNullOrWhiteSpace($commandName) -or $allowedCommands -notcontains $commandName) {
            throw "FAIL: extracted section '$StartMarker' contains unmocked command '$($command.Extent.Text)'"
        }
    }

    $memberInvocations = @($sectionAst.FindAll({
            param($node)
            $node -is [Management.Automation.Language.InvokeMemberExpressionAst]
        }, $true))
    if ($memberInvocations.Count) {
        throw "FAIL: extracted section '$StartMarker' contains unmocked member invocation '$($memberInvocations[0].Extent.Text)'"
    }

    $sectionAst.GetScriptBlock()
}

$quickAccessBlock = Get-InstallerBlock -Marker 'FileExplorer.QuickAccessCleanup'
$serviceManagerBlock = Get-InstallerBlock -Marker 'Microsoft.Update.ServiceManager'
$optionalFeaturesBlock = Get-TopLevelSectionStatements `
    -StartMarker 'Enable Windows Optional Features' `
    -EndMarker 'Configure VPN and Network Settings'
$meetNowWrite = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.PipelineAst] -and
        $node.Extent.Text.Contains('SetValue') -and
        $node.Extent.Text.Contains('HideSCAMeetNow')
    }, $true)) | Sort-Object { $_.Extent.Text.Length } | Select-Object -First 1
if (-not $meetNowWrite) { throw 'FAIL: expected the HideSCAMeetNow registry write' }

function Assert {
    param($Condition, [Parameter(Mandatory)][string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
}

function Show-Success {
    param([string]$Message, [string]$Emoji)
    $script:successMessages += $Message
}

function Show-Section {
    param([string]$Message, [string]$Emoji, [string]$Color)
    $script:sectionMessages += $Message
}

function Show-Info {
    param([string]$Message, [string]$Emoji, [string]$Color)
    $script:infoMessages += $Message
}

function Show-Warning {
    param([string]$Message, [string]$Emoji)
    $script:summaryWarnings += $Message
}

function Add-StepWarning {
    param(
        [Parameter(Mandatory)][string]$Item,
        [Parameter(Mandatory)][string]$Message,
        [string]$Status = 'failed'
    )
    $script:warnings += [ordered]@{ Item = $Item; Message = $Message; Status = $Status }
}

function Enable-WindowsOptionalFeature {
    [CmdletBinding()]
    param(
        [switch]$Online,
        [switch]$NoRestart,
        [Parameter(Mandatory)][string]$FeatureName,
        [switch]$All
    )

    $script:featureCalls += [ordered]@{
        FeatureName = $FeatureName
        Online      = $Online.IsPresent
        NoRestart   = $NoRestart.IsPresent
        All         = $All.IsPresent
        ErrorAction = [string]$PSBoundParameters['ErrorAction']
    }
    if ($script:failedFeatures -contains $FeatureName) {
        throw "fixture feature failure: $FeatureName"
    }
}

function Invoke-OptionalFeaturesFixture {
    param(
        [Parameter(Mandatory)][bool]$IsPowerfulPc,
        [string[]]$FailedFeatures = @()
    )

    $script:featureCalls = @()
    $script:failedFeatures = @($FailedFeatures)
    $script:sectionMessages = @()
    $script:infoMessages = @()
    $script:successMessages = @()
    $script:summaryWarnings = @()
    $script:warnings = @()
    $isPowerfulPc = $IsPowerfulPc

    $output = @(& $optionalFeaturesBlock)
    [pscustomobject]@{
        Output          = $output
        FeatureCalls    = @($script:featureCalls)
        SectionMessages = @($script:sectionMessages)
        InfoMessages    = @($script:infoMessages)
        Successes       = @($script:successMessages)
        SummaryWarnings = @($script:summaryWarnings)
        Warnings        = @($script:warnings)
    }
}

function Start-Sleep {
    param([int]$Milliseconds = 0, [double]$Seconds = 0)
    $script:sleepCalls++
}

function New-Object {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ComObject)
    if (-not $script:comObjects.ContainsKey($ComObject)) {
        throw "Unexpected COM object request: $ComObject"
    }
    $script:comObjects[$ComObject]
}

function New-QuickAccessItem {
    param(
        [Parameter(Mandatory)][string]$Name,
        [AllowEmptyString()][string]$Path,
        [AllowNull()][object]$Pinned = $false,
        [ValidateSet('remove', 'unpin', 'noop', 'throw')]
        [string]$InvokeBehavior = 'unpin',
        [switch]$PathThrows,
        [switch]$PinStateThrows
    )

    $item = [pscustomobject]@{
        Name          = $Name
        PathValue     = $Path
        PathThrows    = $PathThrows.IsPresent
        PinnedValue   = $Pinned
        PinStateThrows = $PinStateThrows.IsPresent
        InvokeBehavior = $InvokeBehavior
    }
    $item | Add-Member -MemberType ScriptProperty -Name Path -Value {
        if ($this.PathThrows) { throw 'fixture path failure' }
        $this.PathValue
    }
    $item | Add-Member -MemberType ScriptMethod -Name ExtendedProperty -Value {
        param([string]$PropertyName)
        if ($PropertyName -ne 'System.Home.IsPinned') { throw "Unexpected shell property: $PropertyName" }
        if ($this.PinStateThrows) { throw 'fixture pin-state failure' }
        $this.PinnedValue
    }
    $item | Add-Member -MemberType ScriptMethod -Name InvokeVerb -Value {
        param([string]$Verb)
        $script:invokeCalls += "${Verb}:$($this.PathValue)"
        if ($this.InvokeBehavior -eq 'throw') { throw 'fixture InvokeVerb failure' }
        if ($this.InvokeBehavior -eq 'noop') { return }
        if ($this.InvokeBehavior -eq 'unpin') {
            $this.PinnedValue = $false
            return
        }
        $removed = $this
        $script:quickAccessItems = @($script:quickAccessItems |
            Where-Object { -not [object]::ReferenceEquals($_, $removed) })
    }
    $item
}

function New-QuickAccessShell {
    param(
        [switch]$NamespaceNull,
        [switch]$ItemsNull,
        [switch]$ItemsThrow
    )

    $namespace = [pscustomobject]@{
        ItemsNull  = $ItemsNull.IsPresent
        ItemsThrow = $ItemsThrow.IsPresent
    }
    $namespace | Add-Member -MemberType ScriptMethod -Name Items -Value {
        if ($this.ItemsThrow) { throw 'fixture items failure' }
        if ($this.ItemsNull) { return $null }
        @($script:quickAccessItems)
    }
    $shell = [pscustomobject]@{
        NamespaceNull = $NamespaceNull.IsPresent
        Folder        = $namespace
    }
    $shell | Add-Member -MemberType ScriptMethod -Name Namespace -Value {
        param([string]$Location)
        if ($Location -ne 'shell:::{679f85cb-0220-4080-b29b-5540cc05aab6}') {
            throw "Unexpected namespace: $Location"
        }
        if ($this.NamespaceNull) { return $null }
        $this.Folder
    }
    $shell
}

function Invoke-QuickAccessFixture {
    param(
        [AllowNull()][object[]]$Items = @(),
        [switch]$NamespaceNull,
        [switch]$ItemsNull,
        [switch]$ItemsThrow
    )

    $script:quickAccessItems = @($Items)
    $script:warnings = @()
    $script:successMessages = @()
    $script:invokeCalls = @()
    $script:sleepCalls = 0
    $script:comObjects = @{
        'shell.application' = New-QuickAccessShell -NamespaceNull:$NamespaceNull `
            -ItemsNull:$ItemsNull -ItemsThrow:$ItemsThrow
    }

    $output = @(& $quickAccessBlock)
    [pscustomobject]@{
        Output        = $output
        Warnings      = @($script:warnings)
        Successes     = @($script:successMessages)
        InvokeCalls   = @($script:invokeCalls)
        SleepCalls    = $script:sleepCalls
        RemainingPins = @($script:quickAccessItems | Where-Object {
            $_ -and $_.PinnedValue -eq $true
        } | ForEach-Object PathValue)
    }
}

function New-ServiceManagerFixture {
    param([switch]$ThrowOnRegister)

    $manager = [pscustomobject]@{
        ClientApplicationID = $null
        ThrowOnRegister     = $ThrowOnRegister.IsPresent
    }
    $manager | Add-Member -MemberType ScriptMethod -Name AddService2 -Value {
        param($ServiceId, $Flags, $AuthorizationCabPath)
        $script:registrationCalls += [ordered]@{
            ServiceId          = $ServiceId
            Flags              = $Flags
            AuthorizationPath  = $AuthorizationCabPath
            ClientApplicationID = $this.ClientApplicationID
        }
        if ($this.ThrowOnRegister) { throw 'fixture registration failure' }
        [pscustomobject]@{
            RegistrationState           = 3
            ServiceID                   = $ServiceId
            IsPendingRegistrationWithAU = $false
            Service                     = 'System.__ComObject'
        }
    }
    $manager
}

function Resolve-KnownFolder {
    param([Parameter(Mandatory)][string]$Name)
    [Environment]::GetFolderPath($Name, [Environment+SpecialFolderOption]::DoNotVerify).TrimEnd('\')
}

function Invoke-Test {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Test)
    & $Test
    Write-Host "PASS: $Name"
}

$defaultPaths = @('MyDocuments', 'MyPictures', 'MyVideos', 'MyMusic' |
    ForEach-Object { Resolve-KnownFolder -Name $_ }) | Where-Object { $_ } |
    Sort-Object -Unique
Assert -Condition ($defaultPaths.Count -gt 1) -Message 'need at least two resolvable Known Folder paths'

Invoke-Test -Name 'Quick Access zero-match is a safe successful no-op' -Test {
    $desktop = New-QuickAccessItem -Name 'Desktop' -Path 'C:\Users\Fixture\Desktop' -Pinned $true
    $downloads = New-QuickAccessItem -Name 'Downloads' -Path 'C:\Users\Fixture\Downloads' -Pinned $true
    $result = Invoke-QuickAccessFixture -Items @($desktop, $downloads)
    Assert -Condition ($result.Warnings.Count -eq 0) -Message 'zero-match cleanup must not warn'
    Assert -Condition ($result.Successes.Count -eq 1) -Message 'zero-match cleanup must report success once'
    Assert -Condition ($result.InvokeCalls.Count -eq 0) -Message 'zero-match cleanup must not invoke a Shell verb'
    Assert -Condition ($result.RemainingPins.Count -eq 2) -Message 'zero-match cleanup must preserve unrelated pins'
}

Invoke-Test -Name 'Localized Known Folder items unpin and verify by path' -Test {
    $document = New-QuickAccessItem -Name '文件' -Path $defaultPaths[0] -Pinned $true -InvokeBehavior 'remove'
    $picture = New-QuickAccessItem -Name '圖片' -Path $defaultPaths[1] -Pinned $true -InvokeBehavior 'unpin'
    $result = Invoke-QuickAccessFixture -Items @($document, $picture)
    Assert -Condition ($result.Warnings.Count -eq 0) -Message 'successful localized cleanup must not warn'
    Assert -Condition ($result.Successes.Count -eq 1) -Message 'localized cleanup must report success'
    Assert -Condition ($result.InvokeCalls.Count -eq 2) -Message 'both matching pinned paths must be unpinned'
    Assert -Condition ($result.SleepCalls -lt 40) -Message 'successful verbs must be bounded by short verification'
}

Invoke-Test -Name 'Same-name custom folders and redirected old paths are preserved' -Test {
    $custom = New-QuickAccessItem -Name 'Documents' -Path 'D:\Projects\Documents' -Pinned $true
    $legacyPath = Join-Path $env:USERPROFILE 'Documents'
    $legacyPath = $legacyPath.TrimEnd('\')
    $items = @($custom)
    if ($defaultPaths -notcontains $legacyPath) {
        $items += New-QuickAccessItem -Name 'Documents' -Path $legacyPath -Pinned $true
    }
    $result = Invoke-QuickAccessFixture -Items $items
    Assert -Condition ($result.Warnings.Count -eq 0) -Message 'unrelated same-name items must not warn'
    Assert -Condition ($result.InvokeCalls.Count -eq 0) -Message 'unrelated same-name paths must not be unpinned'
    Assert -Condition ($result.RemainingPins.Count -eq $items.Count) -Message 'same-name and legacy pins must remain pinned'
}

Invoke-Test -Name 'Ordinally distinct Known Folder lookalike path is preserved' -Test {
    $lookalikePath = "$($defaultPaths[0])$([char]0x200b)"
    $lookalike = New-QuickAccessItem -Name 'Documents' -Path $lookalikePath -Pinned $true
    $result = Invoke-QuickAccessFixture -Items @($lookalike)
    Assert -Condition ($result.Warnings.Count -eq 0) -Message 'ordinally distinct path must not warn'
    Assert -Condition ($result.InvokeCalls.Count -eq 0) `
        -Message 'path with an ignorable Unicode suffix must not be unpinned'
    Assert -Condition ($result.RemainingPins.Count -eq 1) `
        -Message 'ordinally distinct pin must remain pinned'
}

Invoke-Test -Name 'Matching unpinned items are left alone' -Test {
    $item = New-QuickAccessItem -Name '文件' -Path $defaultPaths[0] -Pinned $false
    $result = Invoke-QuickAccessFixture -Items @($item)
    Assert -Condition ($result.Warnings.Count -eq 0) -Message 'an unpinned recent item must not warn'
    Assert -Condition ($result.InvokeCalls.Count -eq 0) -Message 'an unpinned recent item must not be toggled'
}

Invoke-Test -Name 'Target pin-state errors are isolated and never reported as success' -Test {
    $broken = New-QuickAccessItem -Name 'Broken' -Path $defaultPaths[0] -Pinned $true -PinStateThrows
    $healthy = New-QuickAccessItem -Name 'Healthy' -Path $defaultPaths[1] -Pinned $true -InvokeBehavior 'unpin'
    $result = Invoke-QuickAccessFixture -Items @($broken, $healthy)
    Assert -Condition ($result.Warnings.Count -eq 1) -Message 'pin-state uncertainty must produce one aggregate warning'
    Assert -Condition ($result.Successes.Count -eq 0) -Message 'pin-state uncertainty must not report success'
    Assert -Condition ($result.InvokeCalls.Count -eq 1) -Message 'one target error must not prevent another target from unpinning'
}

Invoke-Test -Name 'Non-Boolean target pin state is indeterminate' -Test {
    $item = New-QuickAccessItem -Name 'Unknown' -Path $defaultPaths[0] -Pinned 'unknown'
    $result = Invoke-QuickAccessFixture -Items @($item)
    Assert -Condition ($result.Warnings.Count -eq 1) -Message 'non-Boolean pin state must warn'
    Assert -Condition ($result.Successes.Count -eq 0) -Message 'non-Boolean pin state must not report success'
    Assert -Condition ($result.InvokeCalls.Count -eq 0) -Message 'indeterminate target must not be unpinned'
}

Invoke-Test -Name 'Unreadable items are Unknown only when still potentially pinned' -Test {
    $unknown = New-QuickAccessItem -Name 'Unreadable pinned item' -Path '' -Pinned $true -PathThrows
    $result = Invoke-QuickAccessFixture -Items @($unknown)
    Assert -Condition ($result.Warnings.Count -eq 1) -Message 'unreadable pinned item must warn'
    Assert -Condition ($result.Successes.Count -eq 0) -Message 'unreadable pinned item must not report success'

    $excluded = New-QuickAccessItem -Name 'Unreadable unpinned item' -Path '' -Pinned $false -PathThrows
    $result = Invoke-QuickAccessFixture -Items @($excluded)
    Assert -Condition ($result.Warnings.Count -eq 0) -Message 'confirmed-unpinned unreadable item may be excluded'
    Assert -Condition ($result.Successes.Count -eq 1) -Message 'confirmed-unpinned unreadable item allows success'
}

Invoke-Test -Name 'Unavailable Quick Access namespace or items warn without throwing' -Test {
    $result = Invoke-QuickAccessFixture -NamespaceNull
    Assert -Condition ($result.Warnings.Count -eq 1) -Message 'null namespace must produce one warning'
    Assert -Condition ($result.Successes.Count -eq 0) -Message 'null namespace must not report success'

    $result = Invoke-QuickAccessFixture -ItemsNull
    Assert -Condition ($result.Warnings.Count -eq 1) -Message 'null items must produce one warning'
    Assert -Condition ($result.Successes.Count -eq 0) -Message 'null items must not report success'
}

Invoke-Test -Name 'No-effect Shell verb remains pinned and times out visibly' -Test {
    $item = New-QuickAccessItem -Name 'Stuck' -Path $defaultPaths[0] -Pinned $true -InvokeBehavior 'noop'
    $result = Invoke-QuickAccessFixture -Items @($item)
    Assert -Condition ($result.InvokeCalls.Count -eq 1) -Message 'the Shell verb must be attempted once'
    Assert -Condition ($result.SleepCalls -eq 20) -Message 'a stuck pin must use the bounded 20-check timeout'
    Assert -Condition ($result.Warnings.Count -eq 1) -Message 'a stuck pin must warn'
    Assert -Condition ($result.Successes.Count -eq 0) -Message 'a stuck pin must not report success'
}

Invoke-Test -Name 'Microsoft Update registration output is suppressed' -Test {
    $script:warnings = @()
    $script:registrationCalls = @()
    $script:comObjects = @{
        'Microsoft.Update.ServiceManager' = New-ServiceManagerFixture
    }
    $output = @(& $serviceManagerBlock)
    Assert -Condition ($output.Count -eq 0) -Message 'AddService2 COM registration object must not reach stdout'
    Assert -Condition ($script:registrationCalls.Count -eq 1) -Message 'AddService2 must be invoked once'
    Assert -Condition ($script:registrationCalls[0].ServiceId -eq '7971f918-a847-4430-9279-4a52d1efe18d') `
        -Message 'AddService2 must preserve the Microsoft Update service ID'
    Assert -Condition ($script:registrationCalls[0].Flags -eq 7) -Message 'AddService2 flags must remain 7'
    Assert -Condition ($script:registrationCalls[0].ClientApplicationID -eq 'My App') `
        -Message 'the existing client application ID must be preserved'
    Assert -Condition ($script:warnings.Count -eq 0) -Message 'mock registration cleanup must not create a warning'
}

Invoke-Test -Name 'Microsoft Update registration exceptions remain visible' -Test {
    $script:warnings = @()
    $script:registrationCalls = @()
    $script:comObjects = @{
        'Microsoft.Update.ServiceManager' = New-ServiceManagerFixture -ThrowOnRegister
    }
    $caught = $null
    try { & $serviceManagerBlock } catch { $caught = $_.Exception.Message }
    Assert -Condition ($caught -like '*fixture registration failure*') `
        -Message 'the original registration exception must not be swallowed'
}

Invoke-Test -Name 'HideSCAMeetNow creates a missing key as REG_DWORD 1' -Test {
    $guid = [guid]::NewGuid().ToString('N')
    $providerPath = "HKCU:\Software\CiEnvironment-WindowsFeatures-$guid"
    $apiPath = "HKEY_CURRENT_USER\Software\CiEnvironment-WindowsFeatures-$guid"
    $original = $meetNowWrite.Extent.Text
    $testExpression = $original.Replace(
        'HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer',
        $apiPath
    )
    Assert -Condition ($testExpression -ne $original) -Message 'registry test must use the isolated HKCU key'
    try {
        & ([scriptblock]::Create($testExpression))
        $key = Get-Item -LiteralPath $providerPath -ErrorAction Stop
        try {
            Assert -Condition ($key.GetValue('HideSCAMeetNow') -eq 1) `
                -Message 'HideSCAMeetNow value must be 1'
            Assert -Condition ($key.GetValueKind('HideSCAMeetNow') -eq [Microsoft.Win32.RegistryValueKind]::DWord) `
                -Message 'HideSCAMeetNow must be REG_DWORD'
        } finally {
            $key.Close()
        }
    } finally {
        Remove-Item -LiteralPath $providerPath -Force -ErrorAction SilentlyContinue
    }
}

Invoke-Test -Name 'Thin host enables Windows Sandbox without full Hyper-V' -Test {
    $result = Invoke-OptionalFeaturesFixture -IsPowerfulPc $false
    Assert -Condition ($result.Output.Count -eq 0) -Message 'optional feature fixture must not emit raw output'
    Assert -Condition (($result.FeatureCalls | ForEach-Object FeatureName) -join ',' -eq
        'TelnetClient,Containers-DisposableClientVM') `
        -Message 'thin host must enable Telnet and Windows Sandbox but not full Hyper-V'
    Assert -Condition ($result.FeatureCalls[0].All -eq $false) `
        -Message 'TelnetClient must preserve its existing no-All invocation'
    Assert -Condition ($result.FeatureCalls[1].Online -and $result.FeatureCalls[1].NoRestart -and
        $result.FeatureCalls[1].All) -Message 'Sandbox must use -Online -NoRestart -All'
    Assert -Condition ($result.FeatureCalls[1].ErrorAction -eq 'Stop') `
        -Message 'Sandbox failures must be terminating'
    Assert -Condition ($result.InfoMessages -contains
        'Thin-and-light host; skipping full Hyper-V (WSL2 stays enabled; Windows Sandbox is enabled separately).') `
        -Message 'thin host output must explain that only full Hyper-V is skipped'
    Assert -Condition ($result.Successes.Count -eq 1 -and $result.SummaryWarnings.Count -eq 0) `
        -Message 'successful thin-host feature enablement must report success'
    Assert -Condition ($result.Warnings.Count -eq 0) -Message 'successful thin-host run must not warn'
}

Invoke-Test -Name 'Powerful host enables full Hyper-V and Windows Sandbox' -Test {
    $result = Invoke-OptionalFeaturesFixture -IsPowerfulPc $true
    Assert -Condition (($result.FeatureCalls | ForEach-Object FeatureName) -join ',' -eq
        'TelnetClient,Microsoft-Hyper-V,Containers-DisposableClientVM') `
        -Message 'powerful host must enable Telnet, full Hyper-V, and Windows Sandbox in order'
    Assert -Condition ($result.FeatureCalls[1].Online -and $result.FeatureCalls[1].NoRestart -and
        $result.FeatureCalls[1].All) -Message 'Hyper-V must preserve -Online -NoRestart -All'
    Assert -Condition ($result.FeatureCalls[1].ErrorAction -eq 'Stop') `
        -Message 'Hyper-V failures must be terminating'
    Assert -Condition ($result.FeatureCalls[2].All) -Message 'Sandbox must preserve -All'
    Assert -Condition ($result.Successes.Count -eq 1 -and $result.SummaryWarnings.Count -eq 0) `
        -Message 'successful powerful-host feature enablement must report success'
    Assert -Condition ($result.Warnings.Count -eq 0) -Message 'successful powerful-host run must not warn'
}

Invoke-Test -Name 'Sandbox failure is reported on a thin host' -Test {
    $result = Invoke-OptionalFeaturesFixture `
        -IsPowerfulPc $false `
        -FailedFeatures 'Containers-DisposableClientVM'
    Assert -Condition (($result.FeatureCalls | ForEach-Object FeatureName) -join ',' -eq
        'TelnetClient,Containers-DisposableClientVM') `
        -Message 'Sandbox failure must happen after the normal thin-host feature attempt'
    Assert -Condition ($result.Warnings.Count -eq 1 -and
        $result.Warnings[0].Item -eq 'Containers-DisposableClientVM') `
        -Message 'Sandbox failure must produce one item-specific warning'
    Assert -Condition ($result.Successes.Count -eq 0 -and $result.SummaryWarnings.Count -eq 1) `
        -Message 'Sandbox failure must end with a summary warning, not success'
}

Invoke-Test -Name 'Hyper-V failure does not prevent Windows Sandbox enablement' -Test {
    $result = Invoke-OptionalFeaturesFixture `
        -IsPowerfulPc $true `
        -FailedFeatures 'Microsoft-Hyper-V'
    Assert -Condition (($result.FeatureCalls | ForEach-Object FeatureName) -join ',' -eq
        'TelnetClient,Microsoft-Hyper-V,Containers-DisposableClientVM') `
        -Message 'Hyper-V failure must not prevent the following Sandbox attempt'
    Assert -Condition ($result.Warnings.Count -eq 1 -and
        $result.Warnings[0].Item -eq 'Microsoft-Hyper-V') `
        -Message 'isolated Hyper-V failure must produce its own warning'
    Assert -Condition ($result.Successes.Count -eq 0 -and $result.SummaryWarnings.Count -eq 1) `
        -Message 'Hyper-V failure must end with a summary warning, not success'
}

Write-Host 'PASS: Windows feature regression suite'
