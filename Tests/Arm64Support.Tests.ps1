$ErrorActionPreference = 'Stop'

$root = Split-Path $PSScriptRoot -Parent
$script:TestRoot = Join-Path $env:TEMP (
    'Arm64SupportTests-' + [guid]::NewGuid().ToString('N')
)
[IO.Directory]::CreateDirectory($script:TestRoot) | Out-Null

function Get-TestAst {
    param([Parameter(Mandatory)][string]$Path)
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile(
        $Path,
        [ref]$tokens,
        [ref]$errors
    )
    if ($errors.Count) {
        throw "Parser errors in ${Path}: $($errors -join '; ')"
    }
    return $ast
}

function Import-TestFunction {
    param(
        [Parameter(Mandatory)]$Ast,
        [Parameter(Mandatory)][string]$Name
    )
    $definition = @($Ast.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and
                $_.Name -eq $Name
        })
    if ($definition.Count -ne 1) {
        throw "Expected exactly one $Name definition; found $($definition.Count)."
    }
    Set-Item -LiteralPath "Function:script:$Name" `
        -Value $definition[0].Body.GetScriptBlock()
}

function Assert {
    param(
        $Condition,
        [Parameter(Mandatory)][string]$Message
    )
    if (-not $Condition) { throw "FAIL: $Message" }
}

function New-FixturePe {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][uint16]$Machine
    )
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path)) | Out-Null
    $bytes = [byte[]]::new(0x86)
    $bytes[0] = 0x4D
    $bytes[1] = 0x5A
    [BitConverter]::GetBytes([int32]0x80).CopyTo($bytes, 0x3C)
    $bytes[0x80] = 0x50
    $bytes[0x81] = 0x45
    $bytes[0x82] = 0
    $bytes[0x83] = 0
    [BitConverter]::GetBytes($Machine).CopyTo($bytes, 0x84)
    [IO.File]::WriteAllBytes($Path, $bytes)
}

function Test-ArchitectureAndPeHelpers {
    $preConfig = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\00.PreConfig.ps1'
    $ast = Get-TestAst -Path $preConfig
    foreach ($name in @(
            'Get-HostCpuArchitecture',
            'Get-NativeProgramFilesPath',
            'Get-PeFileArchitecture'
        )) {
        Import-TestFunction -Ast $ast -Name $name
    }

    $hostArchitecture = Get-HostCpuArchitecture
    Assert ($hostArchitecture -in @('ARM64', 'X64', 'X86')) `
        'host architecture helper must return a supported value'
    $expectedProgramFiles = if ($env:ProgramW6432) {
        [IO.Path]::GetFullPath($env:ProgramW6432).TrimEnd('\')
    } else {
        [IO.Path]::GetFullPath($env:ProgramFiles).TrimEnd('\')
    }
    Assert ((Get-NativeProgramFilesPath) -ieq $expectedProgramFiles) `
        'native Program Files helper must prefer ProgramW6432'

    foreach ($case in @(
            @{ Machine = 0xAA64; Expected = 'ARM64' },
            @{ Machine = 0x8664; Expected = 'X64' },
            @{ Machine = 0x014C; Expected = 'X86' }
        )) {
        $fixture = Join-Path $script:TestRoot (
            "fixture-$($case.Expected).exe"
        )
        New-FixturePe -Path $fixture -Machine $case.Machine
        Assert ((Get-PeFileArchitecture -Path $fixture) -eq $case.Expected) `
            "$($case.Expected) PE machine must be detected"
    }
    $invalid = Join-Path $script:TestRoot 'invalid.exe'
    [IO.File]::WriteAllText($invalid, 'not a PE')
    $threw = $false
    try { Get-PeFileArchitecture -Path $invalid | Out-Null }
    catch { $threw = $true }
    Assert $threw 'invalid PE files must fail closed'
}

function Test-PowerShell51ParserCompatibility {
    $preConfig = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\00.PreConfig.ps1'
    $installAll = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\Install-All.ps1'
    $driver = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\02.Driver.ps1'
    $snapshotFiles = @($preConfig, $installAll, $driver) | ForEach-Object {
        $snapshot = Join-Path $script:TestRoot (
            'PS51-' + [IO.Path]::GetFileName($_)
        )
        [IO.File]::WriteAllText(
            $snapshot,
            [IO.File]::ReadAllText($_),
            (New-Object System.Text.UTF8Encoding($true))
        )
        $snapshot
    }
    $paths = @($snapshotFiles) | ForEach-Object {
        "'" + $_.Replace("'", "''") + "'"
    }
    $command = @"
`$failed = `$false
foreach (`$path in @($($paths -join ','))) {
    `$errors = `$null; `$tokens = `$null
    [Management.Automation.Language.Parser]::ParseFile(`$path, [ref]`$tokens, [ref]`$errors) | Out-Null
    if (`$errors.Count) { `$failed = `$true; `$errors | ForEach-Object { Write-Error `$_ } }
}
if (`$failed) { exit 1 }
"@
    $encoded = [Convert]::ToBase64String(
        [Text.Encoding]::Unicode.GetBytes($command)
    )
    $powershell51 = Join-Path $env:SystemRoot `
        'System32\WindowsPowerShell\v1.0\powershell.exe'
    & $powershell51 -NoLogo -NoProfile -NonInteractive `
        -EncodedCommand $encoded
    Assert ($LASTEXITCODE -eq 0) `
        'PowerShell 5.1 must parse 00.PreConfig.ps1, 02.Driver.ps1, and Install-All.ps1'
}

function Test-PowerShellArm64MsiFlow {
    $preConfig = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\00.PreConfig.ps1'
    $ast = Get-TestAst -Path $preConfig
    Import-TestFunction -Ast $ast -Name Install-PowerShell7Arm64Msi

    $fixtureDirectory = Join-Path $script:TestRoot 'PowerShellArm64'
    [IO.Directory]::CreateDirectory($fixtureDirectory) | Out-Null
    $script:fixtureDirectory = $fixtureDirectory
    $script:downloadHosts = @()
    $script:downloadUri = $null
    $script:powerShellInstallEvents = @()
    function Show-Info { param($Message, $Emoji) }
    function Get-NativeSystemExecutable { param($Name) "C:\fixture\$Name" }
    function Get-PowerShell7MsiProducts { @() }
    function Get-PeFileArchitecture { param($Path) 'ARM64' }
    function New-ProtectedInstallerDirectory { return $script:fixtureDirectory }
    function New-ProtectedInstallerFile {
        param($Directory, $Name)
        $path = Join-Path $Directory $Name
        [IO.File]::WriteAllBytes($path, [byte[]](1, 2, 3))
        return $path
    }
    function Invoke-RestMethod {
        param([switch]$UseBasicParsing, $Uri, $Headers, $ErrorAction)
        if ($Uri -like '*metadata.json') {
            return [pscustomobject]@{ LTSReleaseTag = @('v7.6.10') }
        }
        return [pscustomobject]@{
            assets = @([pscustomobject]@{
                name = 'PowerShell-7.6.10-win-arm64.msi'
                digest = 'sha256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
                browser_download_url = 'https://github.com/PowerShell/PowerShell/releases/download/v7.6.10/PowerShell-7.6.10-win-arm64.msi'
            })
        }
    }
    function Invoke-VerifiedHttpsDownload {
        param($Uri, $Destination, $AllowedHosts, $MaxRedirects)
        $script:powerShellInstallEvents += 'download'
        $script:downloadUri = $Uri
        $script:downloadHosts = @($AllowedHosts)
        [IO.File]::WriteAllBytes($Destination, [byte[]](1, 2, 3))
        return [uri]$Uri
    }
    function Get-FileHash {
        param($LiteralPath, $Algorithm)
        [pscustomobject]@{
            Hash = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
        }
    }
    function Get-AuthenticodeSignature {
        param($LiteralPath, $ErrorAction)
        $script:powerShellInstallEvents += 'signature'
        [pscustomobject]@{
            Status = 'Valid'
            SignerCertificate = [pscustomobject]@{ Subject = 'CN=Microsoft Corporation' }
        }
    }
    function Start-Process {
        param($FilePath, $ArgumentList, [switch]$Wait, [switch]$PassThru, $ErrorAction)
        $script:powerShellInstallEvents += 'install'
        [pscustomobject]@{ ExitCode = 3010 }
    }

    $exitCode = Install-PowerShell7Arm64Msi -PwshPath `
        (Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe')
    Assert ($exitCode -eq 3010) 'MSI reboot-required exit code must be returned'
    Assert ($script:downloadUri -like '*PowerShell-7.6.10-win-arm64.msi') `
        'the exact PowerShell ARM64 MSI must be selected'
    Assert ($script:downloadHosts -contains 'release-assets.githubusercontent.com') `
        'GitHub release-asset redirect host must be allowlisted'
    Assert (($script:powerShellInstallEvents -join ',') `
        -eq 'download,signature,install') `
        'PowerShell ARM64 MSI must be downloaded and verified before any install mutation'
    $rebootBlocks = @($ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and
                $node.Extent.Text.Contains(
                    '$powerShellExitCode -in @(1641, 3010)'
                )
        }, $true))
    Assert ($rebootBlocks.Count -eq 1) `
        'PowerShell reboot-required branch must be unique'
    $rebootBody = $rebootBlocks[0].Clauses[0].Item2.Extent.Text
    Assert (-not $rebootBody.Contains(
            'Get-PeFileArchitecture'
        )) '3010/1641 must defer PE verification until after reboot'
}

function Test-PowerShellX64ToArm64MsiMigration {
    $preConfig = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\00.PreConfig.ps1'
    $ast = Get-TestAst -Path $preConfig
    Import-TestFunction -Ast $ast -Name Install-PowerShell7Arm64Msi

    $fixtureDirectory = Join-Path $script:TestRoot 'PowerShellMigration'
    [IO.Directory]::CreateDirectory($fixtureDirectory) | Out-Null
    $script:fixtureDirectory = $fixtureDirectory
    $script:powerShellMigrationEvents = @()
    function Show-Info { param($Message, $Emoji) }
    function Get-NativeSystemExecutable { param($Name) "C:\fixture\$Name" }
    function Get-PeFileArchitecture { param($Path) 'X64' }
    function Get-Process {
        param($Id, $ErrorAction)
        [pscustomobject]@{ Path = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' }
    }
    function Get-PowerShell7MsiProducts {
        @(
            [pscustomobject]@{
                ProductCode = '{11111111-1111-1111-1111-111111111111}'
                DisplayName = 'PowerShell 7-x64'
                Architecture = 'X64'
            }
        )
    }
    function New-ProtectedInstallerDirectory { $script:fixtureDirectory }
    function New-ProtectedInstallerFile {
        param($Directory, $Name)
        $path = Join-Path $Directory $Name
        [IO.File]::WriteAllBytes($path, [byte[]](1, 2, 3))
        $path
    }
    function Invoke-RestMethod {
        param([switch]$UseBasicParsing, $Uri, $Headers, $ErrorAction)
        if ($Uri -like '*metadata.json') {
            return [pscustomobject]@{ LTSReleaseTag = @('v7.6.10') }
        }
        [pscustomobject]@{
            assets = @([pscustomobject]@{
                name = 'PowerShell-7.6.10-win-arm64.msi'
                digest = 'sha256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
                browser_download_url = 'https://github.com/PowerShell/PowerShell/releases/download/v7.6.10/PowerShell-7.6.10-win-arm64.msi'
            })
        }
    }
    function Invoke-VerifiedHttpsDownload {
        param($Uri, $Destination, $AllowedHosts, $MaxRedirects)
        $script:powerShellMigrationEvents += 'download'
        [IO.File]::WriteAllBytes($Destination, [byte[]](1, 2, 3))
        [uri]$Uri
    }
    function Get-FileHash {
        param($LiteralPath, $Algorithm)
        [pscustomobject]@{
            Hash = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
        }
    }
    function Get-AuthenticodeSignature {
        param($LiteralPath, $ErrorAction)
        $script:powerShellMigrationEvents += 'signature'
        [pscustomobject]@{
            Status = 'Valid'
            SignerCertificate = [pscustomobject]@{
                Subject = 'CN=Microsoft Corporation'
            }
        }
    }
    function Start-Process {
        param($FilePath, $ArgumentList, [switch]$Wait, [switch]$PassThru, $ErrorAction)
        if ($ArgumentList[0] -eq '/x') {
            $script:powerShellMigrationEvents += 'uninstall-x64'
            return [pscustomobject]@{ ExitCode = 0 }
        }
        $script:powerShellMigrationEvents += 'install-arm64'
        [pscustomobject]@{ ExitCode = 0 }
    }

    $exitCode = Install-PowerShell7Arm64Msi `
        -PwshPath 'C:\Program Files\PowerShell\7\pwsh.exe'
    Assert ($exitCode -eq 0) 'PowerShell X64-to-ARM64 migration must complete'
    Assert (($script:powerShellMigrationEvents -join ',') -eq `
        'download,signature,uninstall-x64,install-arm64') `
        'ARM64 MSI must be fully verified before the X64 MSI is removed'
}

function Test-Registry64PowerShellMsiLookup {
    $preConfig = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\00.PreConfig.ps1'
    $ast = Get-TestAst -Path $preConfig
    $definition = @($ast.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $_.Name -eq 'Get-PowerShell7MsiProducts'
    })
    if ($definition.Count -ne 1) {
        throw 'Expected one Get-PowerShell7MsiProducts definition.'
    }
    $text = $definition[0].Extent.Text
    Assert ($text.Contains("-replace '^HKLM:\\', ''")) `
        'Registry64 helper must preserve the SOFTWARE subkey prefix'
    Assert (-not $text.Contains("-replace '^HKLM:\\SOFTWARE")) `
        'Registry64 helper must not strip SOFTWARE from the relative path'

    $fixture = Join-Path $script:TestRoot 'registry64-probe.ps1'
    $probe = @'
$baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
    [Microsoft.Win32.RegistryHive]::LocalMachine,
    [Microsoft.Win32.RegistryView]::Registry64
)
try {
    $subKey = $baseKey.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
    if (-not $subKey) { exit 3 }
    try {
        $found = $subKey.GetSubKeyNames() | Where-Object {
            $product = $subKey.OpenSubKey($_)
            try {
                $product.GetValue('DisplayName') -like 'PowerShell 7*'
            } finally {
                if ($product) { $product.Dispose() }
            }
        } | Select-Object -First 1
        exit $(if ($found) { 0 } else { 2 })
    } finally {
        $subKey.Dispose()
    }
} finally {
    $baseKey.Dispose()
}
'@
    [IO.File]::WriteAllText(
        $fixture,
        $probe,
        (New-Object System.Text.UTF8Encoding($true))
    )
    $powershell32 = Join-Path $env:SystemRoot `
        'SysWOW64\WindowsPowerShell\v1.0\powershell.exe'
    & $powershell32 -NoLogo -NoProfile -ExecutionPolicy Bypass -File $fixture
    Assert ($LASTEXITCODE -eq 0) `
        'x86 PowerShell 5.1 must find 64-bit PowerShell MSI registrations through the preserved SOFTWARE path'
}

function Test-VerifiedDownloadRejectsUnsafeUris {
    $preConfig = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\00.PreConfig.ps1'
    $ast = Get-TestAst -Path $preConfig
    Import-TestFunction -Ast $ast -Name Invoke-VerifiedHttpsDownload
    function Set-ProtectedInstallerAcl { param($Path) }

    $destination = Join-Path $script:TestRoot 'unsafe-download.bin'
    foreach ($uri in @(
            'http://github.com/example/file.zip',
            'https://evil.example/file.zip'
        )) {
        $threw = $false
        try {
            Invoke-VerifiedHttpsDownload -Uri $uri -Destination $destination `
                -AllowedHosts @('github.com') | Out-Null
        } catch {
            $threw = $true
        }
        Assert $threw "unsafe download URI must fail before I/O: $uri"
    }
}

function Test-InstallAllRejectsNonArm64Pwsh {
    $installAll = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\Install-All.ps1'
    $ast = Get-TestAst -Path $installAll
    Import-TestFunction -Ast $ast -Name Get-PeFileArchitecture
    Import-TestFunction -Ast $ast -Name Invoke-Step

    $snapshot = Join-Path $script:TestRoot 'Snapshot'
    [IO.Directory]::CreateDirectory($snapshot) | Out-Null
    [IO.File]::WriteAllText((Join-Path $snapshot '01.WinUpdate.ps1'), '')
    $pwshX64 = Join-Path $script:TestRoot 'pwsh-x64.exe'
    New-FixturePe -Path $pwshX64 -Machine 0x8664
    $script:SnapshotDir = $snapshot
    $script:Pwsh7 = $pwshX64
    $script:HostCpuArchitecture = 'ARM64'
    $script:Ps51 = Join-Path $env:SystemRoot `
        'System32\WindowsPowerShell\v1.0\powershell.exe'
    function Write-OrchLog { param($Message, $Level) $script:orchLogs += $Message }
    $script:orchLogs = @()

    $result = Invoke-Step -Entry @{
        name = '01.WinUpdate.ps1'
        requiresPwsh7 = $true
    } -State @{
        runId = 'fixture'
        steps = @(@{ attempts = 1 })
    } -Index 0
    Assert ($result.ExitCode -eq 1002) `
        'Install-All must fail closed when ARM64 pwsh resolves to x64'
    Assert (@($script:orchLogs | Where-Object {
            $_ -match 'not found and verified'
        }).Count -eq 1) 'Install-All must report the ARM64 pwsh verification failure'
}

function Test-EpsonArchitectureSelection {
    $driver = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\02.Driver.ps1'
    $ast = Get-TestAst -Path $driver
    foreach ($name in @(
            'Get-EpsonL3550DriverInfName',
            'Get-EpsonL3550PrinterEnvironment'
        )) {
        Import-TestFunction -Ast $ast -Name $name
    }
    Assert ((Get-EpsonL3550DriverInfName -Architecture 'ARM64') `
        -ceq 'E1BF1BZE.INF') `
        'ARM64 must select the Epson ARM64 INF'
    Assert ((Get-EpsonL3550DriverInfName -Architecture 'X64') `
        -ceq 'E1WF1BZE.INF') `
        'x64 must retain the Epson x64 INF'
    Assert ((Get-EpsonL3550PrinterEnvironment -Architecture 'ARM64') `
        -ceq 'Windows ARM64') `
        'ARM64 must use the native printer environment'
    Assert ((Get-EpsonL3550PrinterEnvironment -Architecture 'X64') `
        -ceq 'Windows x64') `
        'x64 must retain the x64 printer environment'
}

function Test-EpsonL3550QueueChecks {
    $driver = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\02.Driver.ps1'
    $ast = Get-TestAst -Path $driver
    foreach ($name in @(
            'Get-EpsonL3550PropertyValue',
            'Get-EpsonL3550CandidateQueues',
            'Test-EpsonL3550HardwareId',
            'Test-EpsonL3550QueueCompatibility',
            'Get-EpsonL3550UnchangedQueue',
            'Set-EpsonL3550QueueDriver'
        )) {
        Import-TestFunction -Ast $ast -Name $name
    }

    $script:epsonQueue = [pscustomobject]@{
        Name = 'EPSON L3550'
        Type = 'Local'
        DriverName = 'Microsoft IPP Class Driver'
        PortName = 'WSD-1234'
    }
    $script:epsonModel = 'L3550 Series'
    $script:epsonInstallProtocol = 1
    $script:epsonIppUrl = $null
    $script:epsonHardwareId = 'WSDPRINT\EPSONL3550_Series3CD1'
    $script:epsonPortMode = 'WSD'
    $script:epsonFreshQueue = $script:epsonQueue | Select-Object *
    $script:epsonCompatibilityChangesQueue = $false
    $script:epsonSetWrites = 0
    $script:epsonSetThrows = $false

    function Get-ItemProperty {
        param($LiteralPath, $ErrorAction)
        if ([string]$LiteralPath -like '*\PnPData') {
            return [pscustomobject]@{
                HardwareID = $script:epsonHardwareId
                Manufacturer = 'EPSON'
                Model = $script:epsonModel
            }
        }
        return [pscustomobject]@{ 'Install Protocol' = $script:epsonInstallProtocol }
    }
    function Get-PrinterPort {
        param($ErrorAction)
        if ($script:epsonPortMode -eq 'TCP') {
            return [pscustomobject]@{
                Name = $script:epsonQueue.PortName
                PortMonitor = 'Standard TCP/IP Port'
                Protocol = 1
                CimClass = [pscustomobject]@{
                    CimClassName = 'MSFT_TcpIpPrinterPort'
                }
            }
        }
        return [pscustomobject]@{
            Name = $script:epsonQueue.PortName
            PortMonitor = 'WSD Port'
            IppUrl = $script:epsonIppUrl
            CimClass = [pscustomobject]@{ CimClassName = 'MSFT_AdaptivePrinterPort' }
        }
    }
    function Get-Printer {
        param($ErrorAction)
        return $script:epsonFreshQueue | Select-Object *
    }
    function Set-Printer {
        param($InputObject, $DriverName, $Confirm, $ErrorAction)
        $script:epsonSetWrites++
        if ($script:epsonSetThrows) { throw 'fixture switch failure' }
        $script:epsonFreshQueue.DriverName = $DriverName
    }

    try {
        $script:epsonQueue.Name = 'Home Printer'
        Assert (@(Get-EpsonL3550CandidateQueues `
            -Printers @($script:epsonQueue)).Count -eq 1) `
            'an L3550 queue must still be found after it is renamed'
        Assert (@(Get-EpsonL3550CandidateQueues -Printers @()).Count -eq 0) `
            'no printers must remain a no-op'
        $script:epsonQueue.Name = 'EPSON L3550'

        Assert ([string]::IsNullOrWhiteSpace(
            (Test-EpsonL3550QueueCompatibility -Queue $script:epsonQueue)
        )) 'the Epson L3550 WSD queue must be eligible'

        $script:epsonHardwareId = 'WSDPRINT\NOTEPSONL3550_Series3CD1'
        $script:epsonModel = ''
        Assert (-not [string]::IsNullOrWhiteSpace(
            (Test-EpsonL3550QueueCompatibility -Queue $script:epsonQueue)
        )) 'a lookalike HardwareID must not match the Epson L3550 ID'
        $script:epsonHardwareId = 'WSDPRINT\EPSONL3550_Series3CD1'
        $script:epsonModel = 'L3550 Series'

        $script:epsonPortMode = 'TCP'
        $script:epsonHardwareId = "LPTENUM\EPSONL3550_Series3CD1`n"
        $script:epsonModel = ''
        Assert (-not [string]::IsNullOrWhiteSpace(
            (Test-EpsonL3550QueueCompatibility -Queue $script:epsonQueue)
        )) 'HardwareID with a trailing newline must be rejected'

        $script:epsonPortMode = 'WSD'
        $script:epsonHardwareId = "WSDPRINT\EPSONL3550_Series3CD1$([char]0x00AD)"
        $script:epsonModel = 'L3550 Series'
        Assert (-not [string]::IsNullOrWhiteSpace(
            (Test-EpsonL3550QueueCompatibility -Queue $script:epsonQueue)
        )) 'HardwareID with a soft hyphen must be rejected'
        $script:epsonHardwareId = 'WSDPRINT\EPSONL3550_Series3CD1'

        $script:epsonInstallProtocol = 2
        Assert (-not [string]::IsNullOrWhiteSpace(
            (Test-EpsonL3550QueueCompatibility -Queue $script:epsonQueue)
        )) 'APMON IPP queues must be rejected'
        $script:epsonInstallProtocol = 1

        foreach ($model in @(
                'L3250 Series',
                'WF-C5790 Series',
                'ET-16600 Series',
                'L3550-1 Series',
                'EPSONWF-L3550 Series'
            )) {
            $script:epsonModel = $model
            Assert (-not [string]::IsNullOrWhiteSpace(
                (Test-EpsonL3550QueueCompatibility -Queue $script:epsonQueue)
            )) "non-L3550 model '$model' must be rejected"
        }
        $script:epsonModel = 'L3550 Series'

        $script:epsonCompatibilityChangesQueue = $true
        function Test-EpsonL3550QueueCompatibility {
            param($Queue)
            if ($script:epsonCompatibilityChangesQueue) {
                $script:epsonFreshQueue.DriverName = 'User-selected driver'
                $script:epsonCompatibilityChangesQueue = $false
            }
            return $null
        }
        $issue = Set-EpsonL3550QueueDriver `
            -Reference ($script:epsonQueue | Select-Object *)
        Assert ($issue -match 'changed during the final compatibility check') `
            'a concurrent change during the final check must stop the write'
        Assert ($script:epsonSetWrites -eq 0) `
            'a concurrent queue change must receive zero writes'

        $script:epsonFreshQueue.DriverName = 'Microsoft IPP Class Driver'
        $issue = Set-EpsonL3550QueueDriver `
            -Reference ($script:epsonQueue | Select-Object *)
        Assert ($null -eq $issue) 'an unchanged L3550 queue must switch once'
        Assert ($script:epsonSetWrites -eq 1) `
            'a successful switch must issue exactly one write'
    } finally {
        foreach ($name in @(
                'Get-ItemProperty',
                'Get-PrinterPort',
                'Get-Printer',
                'Set-Printer',
                'Test-EpsonL3550QueueCompatibility'
            )) {
            Remove-Item -LiteralPath "Function:\$name" -Force `
                -ErrorAction SilentlyContinue
        }
    }
}

function Test-EpsonL3550Registration {
    $driver = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\02.Driver.ps1'
    $ast = Get-TestAst -Path $driver
    Import-TestFunction -Ast $ast -Name Register-EpsonL3550PrinterDriver

    $script:epsonPnputilExit = 0
    $script:epsonDriverVersion = [uint64]844768527843328
    $script:epsonAddEnvironment = $null
    $script:epsonProcesses = @()
    function Get-NativeSystemExecutable { param($Name) "C:\Fixture\$Name" }
    function Start-Process {
        param(
            $FilePath,
            $ArgumentList,
            [switch]$Wait,
            [switch]$PassThru,
            [switch]$NoNewWindow,
            $ErrorAction
        )
        $script:epsonProcesses += [pscustomobject]@{
            FilePath = $FilePath
            ArgumentList = $ArgumentList
        }
        $exitCode = if ($FilePath -like '*pnputil.exe') {
            $script:epsonPnputilExit
        } else {
            0
        }
        return [pscustomobject]@{ ExitCode = $exitCode }
    }
    function Add-PrinterDriver {
        param($Name, $PrinterEnvironment, $Confirm, $ErrorAction)
        $script:epsonAddEnvironment = $PrinterEnvironment
    }
    function Get-PrinterDriver {
        param($Name, $PrinterEnvironment, $ErrorAction)
        return [pscustomobject]@{
            Name = $Name
            PrinterEnvironment = $PrinterEnvironment
            DriverVersion = $script:epsonDriverVersion
        }
    }
    function Start-Sleep { param($Seconds) }
    function Show-Warning { param($Message, $Emoji) }

    try {
        $result = Register-EpsonL3550PrinterDriver `
            -InfPath 'C:\Temp\E1BF1BZE.INF' `
            -PrinterEnvironment 'Windows ARM64'
        Assert ($result -eq 'registered') 'ARM64 registration must complete'
        Assert ($script:epsonAddEnvironment -ceq 'Windows ARM64') `
            'Add-PrinterDriver must receive Windows ARM64'
        $pnputilCall = @($script:epsonProcesses | Where-Object {
                $_.FilePath -like '*pnputil.exe'
            })[-1]
        Assert ($pnputilCall.ArgumentList[1] -ceq '"C:\Temp\E1BF1BZE.INF"') `
            'pnputil must receive a quoted INF path'

        $script:epsonPnputilExit = 3010
        $script:epsonAddEnvironment = $null
        $result = Register-EpsonL3550PrinterDriver `
            -InfPath 'C:\Temp\E1BF1BZE.INF' `
            -PrinterEnvironment 'Windows ARM64'
        Assert ($result -eq 'reboot_required') 'pnputil 3010 must require a reboot'
        Assert ($null -eq $script:epsonAddEnvironment) `
            'pnputil 3010 must leave the driver and queue unchanged'

        $script:epsonPnputilExit = 0
        $script:epsonDriverVersion = 844768306561024
        $staleThrew = $false
        try {
            Register-EpsonL3550PrinterDriver `
                -InfPath 'C:\Temp\E1BF1BZE.INF' `
                -PrinterEnvironment 'Windows ARM64' | Out-Null
        } catch { $staleThrew = $true }
        Assert $staleThrew 'a stale Epson driver must fail version verification'
    } finally {
        foreach ($name in @(
                'Get-NativeSystemExecutable',
                'Start-Process',
                'Add-PrinterDriver',
                'Get-PrinterDriver',
                'Start-Sleep',
                'Show-Warning'
            )) {
            Remove-Item -LiteralPath "Function:\$name" -Force `
                -ErrorAction SilentlyContinue
        }
    }
}

function Test-GitArm64ReplacementProvenance {
    $setup = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\03.Setup01.ps1'
    $ast = Get-TestAst -Path $setup
    foreach ($name in @(
            'Get-UninstallExecutablePath',
            'Get-GitArm64ReplacementPlan'
        )) {
        Import-TestFunction -Ast $ast -Name $name
    }

    $fixtureProgramFiles = Join-Path $script:TestRoot 'Program Files'
    $gitRoot = Join-Path $fixtureProgramFiles 'Git'
    $gitExe = Join-Path $gitRoot 'cmd\git.exe'
    $uninstallExe = Join-Path $gitRoot 'unins000.exe'
    [IO.Directory]::CreateDirectory((Split-Path -Parent $gitExe)) | Out-Null
    [IO.File]::WriteAllBytes($gitExe, [byte[]](1))
    [IO.File]::WriteAllBytes($uninstallExe, [byte[]](1))

    function Get-NativeProgramFilesPath { $fixtureProgramFiles }
    function Test-TrustedProgramPath { param($Path) return $true }
    function Get-PeFileArchitecture { param($Path) 'X64' }
    $script:gitRegistryExists = $true
    $script:gitEntry = [pscustomobject]@{
        InstallLocation = $gitRoot + '\'
        UninstallString = "`"$uninstallExe`""
    }
    $script:gitEntry | Add-Member -NotePropertyName 'Inno Setup: App Path' `
        -NotePropertyValue $gitRoot
    function Test-Path {
        param(
            $LiteralPath,
            $PathType,
            $ErrorAction
        )
        if ([string]$LiteralPath -like 'HKLM:*Git_is1') {
            return $script:gitRegistryExists
        }
        if ($PSBoundParameters.ContainsKey('PathType') -and $PathType) {
            return Microsoft.PowerShell.Management\Test-Path `
                -LiteralPath $LiteralPath -PathType $PathType
        }
        return Microsoft.PowerShell.Management\Test-Path `
            -LiteralPath $LiteralPath
    }
    function Get-ItemProperty {
        param($LiteralPath, $Path, $Name, $ErrorAction)
        $script:gitEntry
    }

    $positive = Get-GitArm64ReplacementPlan
    Assert ($positive.Allowed -and $positive.Force -and
        $positive.State -eq 'emulated') `
        'trusted x64 Git with positive registry provenance must be replaceable'

    $script:gitEntry.UninstallString = '"C:\Other\unins000.exe"'
    $untrusted = Get-GitArm64ReplacementPlan
    Assert (-not $untrusted.Allowed -and
        $untrusted.State -eq 'unsafe-existing') `
        'Git replacement must fail closed when UninstallString leaves Git root'

    $script:gitEntry.UninstallString = "`"$uninstallExe`""
    $script:gitRegistryExists = $false
    $missingRegistry = Get-GitArm64ReplacementPlan
    Assert (-not $missingRegistry.Allowed) `
        'missing Git_is1 registration must require manual action'

    Remove-Item -LiteralPath $gitExe -Force
    function Get-Command {
        param($Name, $CommandType, $ErrorAction)
        [pscustomobject]@{ Source = 'C:\Custom\Git\cmd\git.exe' }
    }
    $customPath = Get-GitArm64ReplacementPlan
    Assert (-not $customPath.Allowed -and
        $customPath.State -eq 'other-existing') `
        'a custom PATH Git must prevent WinGet auto-upgrade without provenance'
    Remove-Item -LiteralPath Function:\Get-Command -Force
}

function Test-TerraformAndSayItHelpers {
    $setup = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\03.Setup01.ps1'
    $ast = Get-TestAst -Path $setup
    foreach ($name in @(
            'Get-TerraformSha256',
            'Get-TerraformMachinePathUpdate',
            'Select-SayItReleaseAsset'
        )) {
        Import-TestFunction -Ast $ast -Name $name
    }
    function Show-Info { param($Message, $Emoji) }

    $sums = Join-Path $script:TestRoot 'terraform_SHA256SUMS'
    [IO.File]::WriteAllLines($sums, @(
        'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA  terraform_1.17.3_windows_amd64.zip',
        'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB  terraform_1.17.3_windows_arm64.zip'
    ))
    Assert ((Get-TerraformSha256 -SumsPath $sums `
        -FileName 'terraform_1.17.3_windows_arm64.zip') -ceq
        'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB') `
        'Terraform SHA256SUMS parser must select the ARM64 archive exactly'

    $rawPath = '%SystemRoot%\system32;C:\Program Files\WinGet\Links;C:\Tools'
    $updatedPath = Get-TerraformMachinePathUpdate -RawPath $rawPath `
        -TargetDirectory 'C:\Program Files\Terraform'
    $expectedPath = '%SystemRoot%\system32;C:\Program Files\Terraform;C:\Program Files\WinGet\Links;C:\Tools'
    Assert ($updatedPath -eq $expectedPath) `
        'Terraform target must be inserted before WinGet links while preserving other raw entries'
    $duplicatePath = Get-TerraformMachinePathUpdate `
        -RawPath "$expectedPath;C:\Program Files\Terraform" `
        -TargetDirectory 'C:\Program Files\Terraform'
    Assert ($duplicatePath -eq $expectedPath) `
        'Terraform Machine PATH update must remove duplicate target entries'

    $assets = @(
        [pscustomobject]@{ name = 'SayIt_1.2.3_x64_en-US.msi' },
        [pscustomobject]@{ name = 'SayIt_1.2.3_arm64_en-US.msi' }
    )
    Assert ((Select-SayItReleaseAsset -Assets $assets -IsArm64 $true).name `
        -like '*arm64*') 'SayIt ARM64 host must prefer the ARM64 MSI'
    Assert ((Select-SayItReleaseAsset -Assets @($assets[0]) `
        -IsArm64 $true).name -like '*x64*') `
        'SayIt must fall back to x64 when no ARM64 MSI is published'
    Assert ((Select-SayItReleaseAsset -Assets @(
            [pscustomobject]@{ name = 'SayIt-windows-arm64.msi' }
        ) -IsArm64 $true).name -eq 'SayIt-windows-arm64.msi') `
        'SayIt ARM64 filenames ending directly with .msi must match'
}

function Test-TerraformWinGetRegistrationBinding {
    $setup = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\03.Setup01.ps1'
    $ast = Get-TestAst -Path $setup
    Import-TestFunction -Ast $ast -Name Get-WinGetTerraformRegistration

    $oldLocalAppData = $env:LOCALAPPDATA
    $env:LOCALAPPDATA = Join-Path $script:TestRoot 'LocalAppDataFixture'
    try {
    $productCode = `
        'Hashicorp.Terraform_Microsoft.Winget.Source_8wekyb3d8bbwe'
    $packageRoot = Join-Path $env:LOCALAPPDATA `
        "Microsoft\WinGet\Packages\$productCode"
    [IO.Directory]::CreateDirectory($packageRoot) | Out-Null
    $terraform = Join-Path $packageRoot 'terraform.exe'
    [IO.File]::WriteAllBytes($terraform, [byte[]](1))
    [IO.File]::WriteAllBytes(
        (Join-Path $packageRoot "$productCode.db"),
        [byte[]](1)
    )

    $script:terraformInstallLocation = $packageRoot
    $script:duplicateTerraformRegistration = $false
    function Get-ItemProperty {
        param($Path, $LiteralPath, $ErrorAction)
        if ([string]$Path -like 'HKCU:*' -or $script:duplicateTerraformRegistration) {
            [pscustomobject]@{
                PSPath = if ([string]$Path -like 'HKCU:*') {
                    'Microsoft.PowerShell.Core\Registry::HKEY_CURRENT_USER\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
                } else {
                    'Microsoft.PowerShell.Core\Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
                }
                PSChildName = $productCode
                InstallLocation = $script:terraformInstallLocation
                UninstallString = "winget uninstall --product-code $productCode"
                WinGetPackageIdentifier = 'Hashicorp.Terraform'
                WinGetSourceIdentifier = 'Microsoft.Winget.Source_8wekyb3d8bbwe'
                WinGetInstallerType = 'portable'
            }
        }
    }
    function Get-PeFileArchitecture { param($Path) 'X64' }
    $script:terraformPackageReparse = $false
    function Get-Item {
        param($LiteralPath, $Path, [switch]$Force, $ErrorAction)
        $resolvedPath = if ($LiteralPath) { [string]$LiteralPath } else { [string]$Path }
        if ($script:terraformPackageReparse -and $resolvedPath -ieq $packageRoot) {
            [pscustomobject]@{
                Attributes = [IO.FileAttributes]::ReparsePoint
            }
        } else {
            Microsoft.PowerShell.Management\Get-Item `
                -LiteralPath $resolvedPath -Force
        }
    }

    $registration = Get-WinGetTerraformRegistration
    Assert ($registration.Verified -and $registration.Scope -eq 'user' -and
        $registration.Architecture -eq 'X64') `
        "the matching WinGet package ID, uninstall code, scope and install location must bind to the x64 executable: $($registration.Reason)"

    $script:terraformInstallLocation = Join-Path $script:TestRoot `
        'OtherPackage'
    [IO.Directory]::CreateDirectory($script:terraformInstallLocation) | Out-Null
    [IO.File]::WriteAllBytes(
        (Join-Path $script:terraformInstallLocation 'terraform.exe'),
        [byte[]](1)
    )
    $outside = Get-WinGetTerraformRegistration
    Assert (-not $outside.Verified) `
        'a matching display registration outside the WinGet package root must not authorize uninstall'

    $script:terraformInstallLocation = $packageRoot
    $script:duplicateTerraformRegistration = $true
    $duplicate = Get-WinGetTerraformRegistration
    Assert (-not $duplicate.Verified -and $duplicate.Found -gt 1) `
        'duplicate same-product-code registrations must require manual reconciliation'
    $script:duplicateTerraformRegistration = $false

    $script:terraformPackageReparse = $true
    $reparse = Get-WinGetTerraformRegistration
    Assert (-not $reparse.Verified -and
        $reparse.Reason -match 'reparse point') `
        'a reparse point in the registered package path must reject uninstall'
    } finally {
        $env:LOCALAPPDATA = $oldLocalAppData
    }
}

function Test-NvmReleaseAndRuntimeResolution {
    $setup = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\04.Setup02.ps1'
    $ast = Get-TestAst -Path $setup
    foreach ($name in @(
            'Get-NvmReleaseVersions',
            'Get-StandardUserNodeRuntime',
            'Test-NvmNodeShimSource'
        )) {
        Import-TestFunction -Ast $ast -Name $name
    }
    $script:nvmCommandKind = 'releases'
    function Invoke-StandardUserCli {
        param($Executable, [string[]]$ArgumentList, $WorkingDirectory, $TimeoutSeconds)
        if ($script:nvmCommandKind -eq 'releases') {
            @(
                @{ version = '26.14.0'; lts = $false },
                @{ version = '24.11.0'; lts = $true }
            ) | ConvertTo-Json -Compress
        } else {
            (@{
                Source = 'C:\Users\fixture\Author Software\nvm\.shim\node.exe'
                Runtime = @{
                    version = 'v26.14.0'
                    arch = 'arm64'
                }
            } | ConvertTo-Json -Compress -Depth 4)
        }
    }
    $versions = Get-NvmReleaseVersions -NvmPath 'C:\fixture\nvm.exe' `
        -WorkingDirectory 'C:\Windows'
    Assert ($versions.Lts -eq '24.11.0' -and
        $versions.Current -eq '26.14.0') `
        'NVM release catalog must lock exact LTS and Current versions'

    $script:nvmCommandKind = 'runtime'
    $runtime = Get-StandardUserNodeRuntime `
        -ExpectedShimPath 'C:\Users\fixture\Author Software\nvm\.shim\node.exe' `
        -WorkingDirectory 'C:\Windows'
    Assert ($runtime.version -eq 'v26.14.0' -and
        $runtime.arch -eq 'arm64') `
        'actual PATH-resolved Node runtime must report exact version and arch'

    $expectedShim = Join-Path $script:TestRoot `
        'NvmFixture\.shim\node.exe'
    $source = Join-Path $script:TestRoot `
        'NvmFixture\.nodejs\node.exe'
    $shimDirectory = Split-Path -Parent $expectedShim
    $nodeJsDirectory = Join-Path (Split-Path -Parent $shimDirectory) '.nodejs'
    [IO.Directory]::CreateDirectory($shimDirectory) | Out-Null
    function Get-Item {
        param($LiteralPath, $Path, [switch]$Force, $ErrorAction)
        [pscustomobject]@{
            Attributes = [IO.FileAttributes]::ReparsePoint
            Target = @($shimDirectory)
            Parent = [pscustomobject]@{
                FullName = Split-Path -Parent $nodeJsDirectory
            }
        }
    }
    Assert (Test-NvmNodeShimSource -Source $source `
        -ExpectedShimPath $expectedShim) `
        'NVM v2 .nodejs to .shim junction must be accepted as the PATH node source'
}

function Test-NvmMediumInstallAndV1Guard {
    $setup = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\04.Setup02.ps1'
    $ast = Get-TestAst -Path $setup
    Import-TestFunction -Ast $ast -Name Ensure-NvmForWindowsAtMediumIntegrity

    $script:nvmMediumCalls = 0
    $script:nvmInstalled = $false
    function Test-Path {
        param($LiteralPath, $PathType, $ErrorAction)
        if ([string]$LiteralPath -like '*Author Software\nvm\nvm.exe') {
            return $script:nvmInstalled
        }
        Microsoft.PowerShell.Management\Test-Path `
            -LiteralPath $LiteralPath -PathType $PathType
    }
    function Get-NvmV1MigrationEvidence { @() }
    function Get-PhysicalWingetExecutable { 'C:\fixture\winget.exe' }
    function Get-PeFileArchitecture { param($Path) 'ARM64' }
    function Get-AuthenticodeSignature {
        param($LiteralPath, $ErrorAction)
        [pscustomobject]@{
            Status = 'Valid'
            SignerCertificate = [pscustomobject]@{
                Subject = 'CN=Author Software Inc.'
            }
        }
    }
    function Show-Info { param($Message, $Emoji) }
    function Invoke-StandardUserCli {
        param($Executable, [string[]]$ArgumentList, $WorkingDirectory, $TimeoutSeconds)
        $script:nvmMediumCalls++
        if ($ArgumentList[0] -eq 'install') {
            $script:nvmInstalled = $true
        }
        ''
    }

    $nvmPath = Ensure-NvmForWindowsAtMediumIntegrity `
        -HostArchitecture 'ARM64' -WorkingDirectory $env:SystemRoot
    Assert ($script:nvmMediumCalls -eq 2) `
        'the NVM install must run through the Medium-integrity WinGet path'
    Assert ($nvmPath -like '*Author Software\nvm\nvm.exe') `
        'fresh NVM install must verify the expected per-user path'

    $script:nvmInstalled = $false
    $script:nvmMediumCalls = 0
    function Get-NvmV1MigrationEvidence {
        @("legacy directory '$env:LOCALAPPDATA\nvm'")
    }
    $blocked = $false
    try {
        Ensure-NvmForWindowsAtMediumIntegrity `
            -HostArchitecture 'ARM64' -WorkingDirectory $env:SystemRoot |
            Out-Null
    } catch {
        $blocked = $true
    }
    Assert $blocked `
        'an NVM v1 deletion/migration root must fail closed before WinGet'
    Assert ($script:nvmMediumCalls -eq 0) `
        'blocked NVM v1 migration must not invoke elevated or Medium WinGet'
}

function Test-NvmNodeArm64ExactVersionsAndPath {
    $setup = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\04.Setup02.ps1'
    $ast = Get-TestAst -Path $setup
    foreach ($name in @(
            'Install-NodeJsWithNvmArm64'
        )) {
        Import-TestFunction -Ast $ast -Name $name
    }

    $fixtureLocalAppData = Join-Path $script:TestRoot 'LocalAppData'
    $nvmRoot = Join-Path $fixtureLocalAppData 'Author Software\nvm'
    $versionRoot = Join-Path $nvmRoot 'installs'
    $nvmPath = Join-Path $nvmRoot 'nvm.exe'
    [IO.Directory]::CreateDirectory($nvmRoot) | Out-Null
    [IO.File]::WriteAllBytes($nvmPath, [byte[]](1))
    $nodeShim = Join-Path $nvmRoot '.shim\node.exe'
    [IO.Directory]::CreateDirectory((Split-Path -Parent $nodeShim)) | Out-Null
    [IO.File]::WriteAllBytes($nodeShim, [byte[]](1))
    foreach ($version in @('24.11.0', '26.14.0')) {
        $nodeExe = Join-Path $versionRoot "v$version\node.exe"
        [IO.Directory]::CreateDirectory((Split-Path -Parent $nodeExe)) | Out-Null
        [IO.File]::WriteAllBytes($nodeExe, [byte[]](1))
    }

    $oldLocalAppData = $env:LOCALAPPDATA
    $env:LOCALAPPDATA = $fixtureLocalAppData
    $script:forcedVersions = @()
    $script:nvmWarnings = @()
    $script:mediumBridgeInitialized = $false
    try {
        function Get-HostCpuArchitecture { 'ARM64' }
        function Show-Info { param($Message, $Emoji) }
        function Show-Success { param($Message, $Emoji) $script:nodeSuccess = $Message }
        function Add-StepWarning {
            param($Item, $Message, $Status)
            $script:nvmWarnings += [pscustomobject]@{
                Item = $Item
                Message = $Message
                Status = $Status
            }
        }
        function Initialize-WslcContext {
            $script:mediumBridgeInitialized = $true
            $script:WslcContext = [pscustomobject]@{ Copy = $null }
            return $true
        }
        function Test-NoNvmPinInAncestors { param($Path) return $true }
        function Remove-WslcProtectedGsudoCopy { param($Copy) }
        function Get-NvmReleaseVersions {
            param($NvmPath, $WorkingDirectory)
            [pscustomobject]@{ Lts = '24.11.0'; Current = '26.14.0' }
        }
            function Ensure-NvmForWindowsAtMediumIntegrity {
                param($HostArchitecture, $WorkingDirectory)
                $nvmPath
            }
        function Get-StandardUserNodeRuntime {
            param($ExpectedShimPath, $WorkingDirectory)
            [pscustomobject]@{
                Source = $ExpectedShimPath
                version = 'v26.14.0'
                arch = 'arm64'
            }
        }
        function Get-PeFileArchitecture {
            param($Path)
            if ([IO.Path]::GetFileName($Path) -ieq 'nvm.exe') {
                return 'ARM64'
            }
            $version = Split-Path -Leaf (Split-Path -Parent $Path)
            if ($script:forcedVersions -contains $version.TrimStart('v')) {
                return 'ARM64'
            }
            return 'X64'
        }
        function Invoke-StandardUserCli {
            param($Executable, [string[]]$ArgumentList, $WorkingDirectory, $TimeoutSeconds)
            if ([IO.Path]::GetFileName($Executable) -ieq 'nvm.exe') {
                if ($ArgumentList -join ' ' -eq 'version') { return '2.0.1' }
                if ($ArgumentList[0] -eq 'env') {
                    return (@{
                        operations = @{
                            version_root = $versionRoot
                        }
                    } | ConvertTo-Json -Compress)
                }
                if ($ArgumentList[0] -eq 'use') {
                    return ''
                }
                if ($ArgumentList[0] -eq 'install' -and
                    $ArgumentList -contains '--force') {
                    $script:forcedVersions += $ArgumentList[1]
                    return ''
                }
                return ''
            }
            if (([IO.Path]::GetFileName($Executable) -ieq 'node.exe') -and
                $ArgumentList -contains 'process.versions.node') {
                return (
                    Split-Path -Leaf (Split-Path -Parent $Executable)
                ).TrimStart('v')
            }
            if ($ArgumentList -contains 'process.arch') { return 'arm64' }
            return ''
        }

        Install-NodeJsWithNvmArm64
    } finally {
        $env:LOCALAPPDATA = $oldLocalAppData
    }

    Assert $script:mediumBridgeInitialized `
        'Node.js setup must initialize the audited Medium-integrity bridge'
    Assert (@($script:forcedVersions | Sort-Object -Unique).Count -eq 2) `
        "both x64 LTS and Current versions must be force-reinstalled (forced=$($script:forcedVersions -join ','), warnings=$($script:nvmWarnings.Message -join ';'))"
    Assert ($script:nvmWarnings.Count -eq 0) `
        'successful NVM conversion must not create a warning'
    Assert ($script:nodeSuccess -match 'v26\.14\.0/arm64') `
        'final runtime must be the exact Current version and ARM64 architecture'
}

function Test-Arm64PackageCatalog {
    $setupPath = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\03.Setup01.ps1'
    $setupText = [IO.File]::ReadAllText($setupPath)
    Assert (-not ($setupText -match 'Install-ChocoPackage\s+-Id\s+"git\.install"')) `
        'Git must no longer be installed through Chocolatey'
    Assert (-not ($setupText -match 'Install-WingetPackage\s+-Id\s+"AuthorSoftware\.NVMWindows"')) `
        'elevated Step 3 must not run the per-user NVM installer'
    Assert (-not [regex]::IsMatch(
        $setupText,
        '(?m)^\s*git\s+config'
    )) 'elevated Git configuration must not invoke bare PATH Git'
    Assert ($setupText -match '& \$script:TrustedGitPath config') `
        'elevated Git configuration must use the verified absolute executable'
    Assert ($setupText -match '"9NBLGGH4Z1SP"') `
        'ARM64 ShareX must use the Microsoft Store product ID'
    Assert ($setupText -match 'Architecture\s+-eq\s+''Arm64''') `
        'ShareX Store verification must require ARM64'
    Assert ($setupText -match 'Install-TerraformArm64') `
        'ARM64 Terraform installer must be wired into the catalog'
    Assert ($setupText -match 'Select-SayItReleaseAsset') `
        'SayIt release selection must be ARM64-aware'
    Assert (-not ($setupText -match 'terraform-[^'']*\.bak\.exe')) `
        'Terraform installation must not create a binary backup file'
    Assert ($setupText -match '\[IO\.File\]::Replace\(\$candidate, \$targetExecutable, \[NullString\]::Value\)') `
        'Terraform no-backup replacement must pass NullString to File.Replace'
    $step4Path = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\04.Setup02.ps1'
    $step4Text = [IO.File]::ReadAllText($step4Path)
    Assert ($step4Text -match 'Ensure-NvmForWindowsAtMediumIntegrity') `
        'Step 4 must install NVM through the Medium-integrity bridge'
    Assert ($step4Text -match 'AuthorSoftware\.NVMWindows') `
        'Step 4 must use the NVM for Windows v2 WinGet ID'
    Assert (-not ($step4Text -match 'Restore-NpmGlobalPackages|Get-NpmGlobalPackages')) `
        'Node conversion must not back up or restore global npm packages'
}

function Test-NeutralDirectoryRejectsNodePins {
    $setup = Join-Path $root `
        'Environment\ENVIRONMENT-MONEY-INSTALL\04.Setup02.ps1'
    $ast = Get-TestAst -Path $setup
    Import-TestFunction -Ast $ast -Name Test-NoNvmPinInAncestors
    $directory = Join-Path $script:TestRoot 'pin-test\child'
    [IO.Directory]::CreateDirectory($directory) | Out-Null
    Assert (Test-NoNvmPinInAncestors -Path $directory) `
        'un-pinned neutral directory must pass'
    [IO.File]::WriteAllText((Join-Path (Split-Path -Parent $directory) '.nvmrc'), '24')
    Assert (-not (Test-NoNvmPinInAncestors -Path $directory)) `
        'an ancestor .nvmrc must reject the Node.js working directory'
}

$tests = @(
    [pscustomobject]@{
        Name = 'architecture and PE helpers'
        Action = ${function:Test-ArchitectureAndPeHelpers}
    },
    [pscustomobject]@{
        Name = 'PowerShell 5.1 parser compatibility'
        Action = ${function:Test-PowerShell51ParserCompatibility}
    },
    [pscustomobject]@{
        Name = 'PowerShell ARM64 MSI flow'
        Action = ${function:Test-PowerShellArm64MsiFlow}
    },
    [pscustomobject]@{
        Name = 'PowerShell X64-to-ARM64 MSI migration'
        Action = ${function:Test-PowerShellX64ToArm64MsiMigration}
    },
    [pscustomobject]@{
        Name = 'PowerShell Registry64 MSI lookup'
        Action = ${function:Test-Registry64PowerShellMsiLookup}
    },
    [pscustomobject]@{
        Name = 'verified HTTPS URI rejection'
        Action = ${function:Test-VerifiedDownloadRejectsUnsafeUris}
    },
    [pscustomobject]@{
        Name = 'Install-All ARM64 pwsh gate'
        Action = ${function:Test-InstallAllRejectsNonArm64Pwsh}
    },
    [pscustomobject]@{
        Name = 'Epson architecture INF selection'
        Action = ${function:Test-EpsonArchitectureSelection}
    },
    [pscustomobject]@{
        Name = 'Epson L3550 queue checks'
        Action = ${function:Test-EpsonL3550QueueChecks}
    },
    [pscustomobject]@{
        Name = 'Epson L3550 registration'
        Action = ${function:Test-EpsonL3550Registration}
    },
    [pscustomobject]@{
        Name = 'Git ARM64 replacement provenance'
        Action = ${function:Test-GitArm64ReplacementProvenance}
    },
    [pscustomobject]@{
        Name = 'Terraform and SayIt helpers'
        Action = ${function:Test-TerraformAndSayItHelpers}
    },
    [pscustomobject]@{
        Name = 'Terraform WinGet registration binding'
        Action = ${function:Test-TerraformWinGetRegistrationBinding}
    },
    [pscustomobject]@{
        Name = 'NVM exact release and PATH runtime resolution'
        Action = ${function:Test-NvmReleaseAndRuntimeResolution}
    },
    [pscustomobject]@{
        Name = 'NVM Medium install and v1 migration guard'
        Action = ${function:Test-NvmMediumInstallAndV1Guard}
    },
    [pscustomobject]@{
        Name = 'Node ARM64 exact versions and PATH'
        Action = ${function:Test-NvmNodeArm64ExactVersionsAndPath}
    },
    [pscustomobject]@{
        Name = 'neutral NVM directory pin rejection'
        Action = ${function:Test-NeutralDirectoryRejectsNodePins}
    },
    [pscustomobject]@{
        Name = 'ARM64 package catalog wiring'
        Action = ${function:Test-Arm64PackageCatalog}
    }
)

$failed = 0
try {
    foreach ($test in $tests) {
        try {
            & $test.Action
            Write-Host "PASS: $($test.Name)"
        } catch {
            $failed++
            Write-Host "FAIL: $($test.Name) -> $($_.Exception.Message)" `
                -ForegroundColor Red
        }
    }
} finally {
    Remove-Item -LiteralPath $script:TestRoot -Recurse -Force `
        -ErrorAction SilentlyContinue
}

if ($failed -gt 0) { exit 1 }
Write-Host 'All ARM64 support regression tests passed.'
