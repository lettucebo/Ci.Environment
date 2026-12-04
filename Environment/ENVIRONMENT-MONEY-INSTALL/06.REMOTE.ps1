# =========================
# VPN client profiles and herdr remote host/client setup.
# Run after 03.Setup01.ps1 installs herdr. This script is standalone under iex.
# =========================
# iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/06.REMOTE.ps1')

$script:SectionCount = 0
function Show-Section {
    param(
        [string]$Message,
        [string]$Emoji = "➤",
        [string]$Color = "Cyan",
        [switch]$NoNumber
    )
    if (-not $NoNumber) { $script:SectionCount++; $Message = "[$script:SectionCount] $Message" }
    Write-Host ""
    Write-Host ("=" * 60) -ForegroundColor DarkGray
    Write-Host "$Emoji $Message" -ForegroundColor $Color -BackgroundColor Black
    Write-Host ("=" * 60) -ForegroundColor DarkGray
}
function Show-Info {
    param(
        [string]$Message,
        [string]$Emoji = "ℹ️",
        [string]$Color = "Gray"
    )
    Write-Host "$Emoji $Message" -ForegroundColor $Color
}
function Show-Warning {
    param(
        [string]$Message,
        [string]$Emoji = "⚠️"
    )
    Write-Host "$Emoji $Message" -ForegroundColor Yellow
}
function Show-Error {
    param(
        [string]$Message,
        [string]$Emoji = "❌"
    )
    Write-Host "$Emoji $Message" -ForegroundColor Red
}
function Show-Success {
    param(
        [string]$Message,
        [string]$Emoji = "✅"
    )
    Write-Host "$Emoji $Message" -ForegroundColor Green
}
$script:StepWarnings = @()
function Add-StepWarning {
    param(
        [Parameter(Mandatory)][string]$Item,
        [Parameter(Mandatory)][string]$Message,
        [string]$Status = 'failed'
    )
    $script:StepWarnings += [ordered]@{
        item    = $Item
        status  = $Status
        message = $Message
    }
    Show-Warning -Message $Message
}
function Get-ValidatedOrchestratorArtifactPath {
    param([Parameter(Mandatory)][string]$Path)
    if ($env:CI_ENV_ORCHESTRATED -ne '1') { throw 'Orchestrator artifact variables are only accepted during an orchestrated run.' }
    $root = [IO.Path]::GetFullPath((Join-Path $env:ProgramData 'CiEnvironment'))
    $logRoot = [IO.Path]::GetFullPath((Join-Path $root 'logs')).TrimEnd('\')
    $candidate = [IO.Path]::GetFullPath($Path)
    if (-not $candidate.StartsWith($logRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw "Orchestrator artifact path is outside the protected log directory: $candidate"
    }
    $paths = @($root, $logRoot)
    $current = $logRoot
    foreach ($segment in $candidate.Substring($logRoot.Length).TrimStart('\').Split('\')) {
        if ([string]::IsNullOrWhiteSpace($segment)) { continue }
        $current = Join-Path $current $segment
        $paths += $current
    }
    foreach ($artifactPath in $paths | Select-Object -Unique) {
        if (-not (Test-Path -LiteralPath $artifactPath)) { throw "Protected artifact path does not exist: $artifactPath" }
        $item = Get-Item -LiteralPath $artifactPath -Force
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Protected artifact path is a reparse point: $artifactPath" }
        $acl = Get-Acl -LiteralPath $artifactPath
        $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
        if (@('S-1-5-32-544', 'S-1-5-18') -notcontains $owner -or -not $acl.AreAccessRulesProtected) {
            throw "Protected artifact path has an untrusted owner or inherited ACL: $artifactPath"
        }
        foreach ($ace in $acl.Access) {
            $sid = $ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value
            if (@('S-1-5-32-544', 'S-1-5-18') -notcontains $sid) { throw "Protected artifact path grants access to SID ${sid}: $artifactPath" }
        }
    }
    return $candidate
}
function Write-StepResult {
    if ([string]::IsNullOrWhiteSpace($env:CI_ENV_STEP_RESULT_PATH)) { return }
    $status = if ($script:StepWarnings.Count -eq 0) { 'completed' } else { 'completed_with_warnings' }
    $result = [ordered]@{
        version      = 1
        status       = $status
        warnings     = @($script:StepWarnings)
        completedUtc = (Get-Date).ToUniversalTime().ToString('o')
    }
    try {
        $resultPath = Get-ValidatedOrchestratorArtifactPath -Path $env:CI_ENV_STEP_RESULT_PATH
        $result | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $resultPath -Encoding UTF8 -ErrorAction Stop
    } catch {
        Show-Warning -Message "Could not write the step result to '$env:CI_ENV_STEP_RESULT_PATH': $($_.Exception.Message)"
    }
}
function Test-MoshiOrchestratorChild {
    return ($env:CI_ENV_ORCHESTRATED -eq '1' -and
        -not [string]::IsNullOrWhiteSpace($env:CI_ENV_STEP_RESULT_PATH))
}
function Get-MoshiPairingToken {
    param([bool]$CanPrompt)
    $secretsPath = Join-Path $env:LOCALAPPDATA 'Moshi\secrets.json'
    if (Test-Path -LiteralPath $secretsPath -PathType Leaf) { return $null }

    if (Test-MoshiOrchestratorChild) {
        if ($env:CI_ENV_MOSHI_PAIRING_HANDOFF_READY -ne '1') { return $null }
        $pairingPath = Join-Path (Join-Path $env:ProgramData 'CiEnvironment') 'moshi-pairing.dat'
        if (-not (Test-Path -LiteralPath $pairingPath -PathType Leaf)) { return $null }
        try {
            $encryptedToken = Get-Content -LiteralPath $pairingPath -Raw -ErrorAction Stop
            return ConvertTo-SecureString -String $encryptedToken -ErrorAction Stop
        } catch {
            return $null
        }
    }

    if (-not $CanPrompt) { return $null }
    return Read-Host -Prompt 'Moshi pairing token (press Enter to pair manually later)' -AsSecureString
}
function Invoke-MoshiHookQuery {
    param(
        [Parameter(Mandatory)][string]$Executable,
        [Parameter(Mandatory)][string[]]$ArgumentList
    )
    $output = @(& $Executable @ArgumentList 2>&1 | ForEach-Object { [string]$_ })
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        $argumentsText = $ArgumentList -join ' '
        throw ("Moshi Hook query '{0}' failed with exit code {1}: {2}" -f
            $argumentsText, $exitCode, ($output -join '; '))
    }
    return $output
}
function Get-MoshiHookFilesRoots {
    param([Parameter(Mandatory)][string]$Executable)
    $value = $null
    $matchCount = 0
    foreach ($line in @(Invoke-MoshiHookQuery -Executable $Executable -ArgumentList @('set', 'files-roots'))) {
        if ($line -match '^files-roots:\s*(.*?)\s*$') {
            $value = $Matches[1]
            $matchCount++
        }
    }
    if ($matchCount -ne 1 -or [string]::IsNullOrWhiteSpace($value)) {
        throw 'Could not read the current Moshi Hook files-roots setting.'
    }
    if ($value -ieq 'none') { return @() }
    return @($value -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
function Test-MoshiHookE2eeEnabled {
    param([Parameter(Mandatory)][string]$Executable)
    $value = $null
    $matchCount = 0
    foreach ($line in @(Invoke-MoshiHookQuery -Executable $Executable -ArgumentList @('e2ee', 'status'))) {
        if ($line -match '^e2ee:\s*(on|off)(?:\s.*)?$') {
            $value = $Matches[1]
            $matchCount++
        }
    }
    if ($matchCount -ne 1) { throw 'Could not read the Moshi Hook E2EE status.' }
    return $value -ieq 'on'
}
function Invoke-MoshiHookProcess {
    param(
        [Parameter(Mandatory)][string]$Executable,
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [switch]$IncludeErrorOutput
    )
    $process = [Diagnostics.Process]::new()
    try {
        $process.StartInfo = [Diagnostics.ProcessStartInfo]::new()
        $process.StartInfo.FileName = $Executable
        $process.StartInfo.UseShellExecute = $false
        $process.StartInfo.CreateNoWindow = $true
        $process.StartInfo.RedirectStandardInput = $true
        $process.StartInfo.RedirectStandardOutput = $true
        $process.StartInfo.RedirectStandardError = $true
        $process.StartInfo.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
        $process.StartInfo.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
        if ($IncludeErrorOutput) {
            [void]$process.StartInfo.Environment.Remove('MOSHI_PAIRING_TOKEN')
        }
        foreach ($argument in $ArgumentList) {
            $process.StartInfo.ArgumentList.Add([string]$argument)
        }
        if (-not $process.Start()) { throw "Could not start process '$Executable'." }
        $process.StandardInput.Close()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $streamsDrained = $false
        try {
            $streamsDrained = [Threading.Tasks.Task]::WaitAll(
                [Threading.Tasks.Task[]]@($stdout, $stderr), 5000
            )
        } catch {
            $streamsDrained = $false
        }
        $exitCode = $process.ExitCode
        if ($exitCode -ne 0) {
            $message = "Process '$Executable' failed with exit code $exitCode."
            $detail = if (
                $IncludeErrorOutput -and $streamsDrained -and
                $stderr.Status -eq [Threading.Tasks.TaskStatus]::RanToCompletion -and
                $stdout.Status -eq [Threading.Tasks.TaskStatus]::RanToCompletion
            ) {
                if (-not [string]::IsNullOrWhiteSpace($stderr.Result)) {
                    $stderr.Result
                } else {
                    $stdout.Result
                }
            } else {
                $null
            }
            if (-not [string]::IsNullOrWhiteSpace($detail)) {
                $detail = $detail -replace '\x1B\[[0-?]*[ -/]*[@-~]', ''
                $detail = ($detail -replace '\s+', ' ').Trim()
                if ($detail.Length -gt 500) { $detail = $detail.Substring(0, 497) + '...' }
                if ($detail) { $message += " $detail" }
            }
            throw $message
        }
    } finally {
        $process.Dispose()
    }
}
function Get-MoshiHookDoctorReport {
    param([Parameter(Mandatory)][string]$Executable)
    $deadline = (Get-Date).AddSeconds(15)
    do {
        $listeners = @()
        try {
            $listeners = @(Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort 24543 `
                -State Listen -ErrorAction Stop)
        } catch {
            if ($_.FullyQualifiedErrorId -notlike 'CmdletizationQuery_NotFound,*' -or
                $_.CategoryInfo.Category -ne [Management.Automation.ErrorCategory]::ObjectNotFound) { throw }
        }
        if ($listeners.Count -gt 0) { break }
        if ((Get-Date) -ge $deadline) { throw 'Moshi gateway did not listen on 127.0.0.1:24543 within 15 seconds.' }
        Start-Sleep -Milliseconds 250
    } while ($true)

    $process = [Diagnostics.Process]::new()
    try {
        $process.StartInfo = [Diagnostics.ProcessStartInfo]::new()
        $process.StartInfo.FileName = $Executable
        $process.StartInfo.ArgumentList.Add('doctor')
        $process.StartInfo.ArgumentList.Add('--json')
        $process.StartInfo.UseShellExecute = $false
        $process.StartInfo.CreateNoWindow = $true
        $process.StartInfo.RedirectStandardInput = $true
        $process.StartInfo.RedirectStandardOutput = $true
        $process.StartInfo.RedirectStandardError = $true
        if (-not $process.Start()) { throw 'Could not start moshi-hook doctor --json.' }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $process.StandardInput.Close()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(15000)) {
            if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force -ErrorAction Stop }
            throw 'moshi-hook doctor --json timed out after 15 seconds.'
        }
        $remaining = [int][Math]::Max(0, 15000 - $clock.ElapsedMilliseconds)
        if (-not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdout, $stderr), $remaining)) {
            throw 'moshi-hook doctor --json output timed out after 15 seconds.'
        }
        if ($process.ExitCode -ne 0) { throw "moshi-hook doctor --json failed with exit code $($process.ExitCode)." }
        try {
            ConvertFrom-Json -InputObject $stdout.GetAwaiter().GetResult() -NoEnumerate -ErrorAction Stop
        } catch {
            throw 'moshi-hook doctor --json returned invalid JSON.'
        }
    } finally {
        $process.Dispose()
    }
}
function Test-MoshiHookReadiness {
    param([Parameter(Mandatory)][string]$Executable)
    try {
        $report = Get-MoshiHookDoctorReport -Executable $Executable
        if ($report -isnot [pscustomobject] -or
            $report.checks -isnot [array] -or $report.features -isnot [array]) {
            throw 'doctor JSON must be an object with checks/features arrays.'
        }
        $herdrChecks = @($report.checks | Where-Object {
            $_.group -eq 'Multiplexers' -and $_.subject -eq 'herdr'
        })
        $sessionFeatures = @($report.features | Where-Object { $_.id -eq 'sessions' })
        if ($herdrChecks.Count -ne 1 -or $sessionFeatures.Count -ne 1) {
            throw 'doctor JSON must contain exactly one herdr check and sessions feature.'
        }
        $herdr = $herdrChecks[0]
        $sessions = $sessionFeatures[0]
        if ($herdr.group -isnot [string] -or $herdr.subject -isnot [string] -or
            $herdr.status -isnot [string] -or $sessions.id -isnot [string] -or $sessions.status -isnot [string]) {
            throw 'doctor readiness identifiers and statuses must be scalar strings.'
        }
        if ($herdr.status -ne 'ok' -or $sessions.status -ne 'ok') {
            $reasons = foreach ($entry in @($herdr, $sessions)) {
                if ($entry.status -ne 'ok') {
                    $name = if ($entry -eq $herdr) { 'herdr' } else { 'sessions' }
                    $detail = if ($entry.detail -is [string]) { ": $($entry.detail)" } else { '' }
                    "${name}=$($entry.status)$detail"
                }
            }
            throw ($reasons -join '; ')
        }
    } catch {
        Add-StepWarning -Item 'moshi-hook.readiness' -Status 'manual_action_required' `
            -Message "Moshi Hook is installed, but HerdR readiness is not confirmed: $($_.Exception.Message) Start HerdR for local Moshi use. If a HerdR server is already running, save pane work before repairing or restarting it; recheck with 'moshi-hook doctor --json'."
    }
}
function Install-MoshiHook {
    param(
        [AllowNull()][System.Security.SecureString]$PairingToken,
        [bool]$EnableE2ee = $false
    )
    $pairingPath = Join-Path (Join-Path $env:ProgramData 'CiEnvironment') 'moshi-pairing.dat'
    try {
        $pwsh = Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'
        $installerCommand = @'
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Console]::OutputEncoding
if (Get-Variable -Name PSStyle -ErrorAction SilentlyContinue) {
    $PSStyle.OutputRendering = 'PlainText'
}

function Move-Item {
    [CmdletBinding(DefaultParameterSetName = 'Path', SupportsShouldProcess = $true)]
    param(
        [Parameter(
            ParameterSetName = 'Path',
            Mandatory,
            Position = 0,
            ValueFromPipeline,
            ValueFromPipelineByPropertyName
        )]
        [string[]]$Path,
        [Parameter(
            ParameterSetName = 'LiteralPath',
            Mandatory,
            ValueFromPipelineByPropertyName
        )]
        [Alias('PSPath', 'LP')]
        [string[]]$LiteralPath,
        [Parameter(Mandatory, Position = 1)]
        [string]$Destination,
        [switch]$Force,
        [string]$Filter,
        [string[]]$Include,
        [string[]]$Exclude,
        [pscredential]$Credential,
        [switch]$PassThru
    )

    process {
        $useAtomicMove = (
            $PSBoundParameters.Count -eq 2 -and
            $PSBoundParameters.ContainsKey('LiteralPath') -and
            $PSBoundParameters.ContainsKey('Destination') -and
            @($LiteralPath).Count -eq 1
        )
        if ($useAtomicMove) {
            $sourceText = [string]@($LiteralPath)[0]
            $targetText = [string]$Destination
            if ([IO.Path]::IsPathRooted($sourceText) -and
                [IO.Path]::IsPathRooted($targetText)) {
                $source = [IO.Path]::GetFullPath($sourceText)
                $target = [IO.Path]::GetFullPath($targetText)
                $sameRoot = [string]::Equals(
                    [IO.Path]::GetPathRoot($source),
                    [IO.Path]::GetPathRoot($target),
                    [StringComparison]::OrdinalIgnoreCase
                )
                $useAtomicMove = $sameRoot -and (
                    [IO.Directory]::Exists($source) -or [IO.File]::Exists($source)
                )
            } else {
                $useAtomicMove = $false
            }
        }

        if (-not $useAtomicMove) {
            Microsoft.PowerShell.Management\Move-Item @PSBoundParameters
        } else {
            $sourceParent = [IO.Path]::GetDirectoryName($source.TrimEnd('\'))
            $targetParent = [IO.Path]::GetDirectoryName($target.TrimEnd('\'))
            $sourceName = [IO.Path]::GetFileName($source.TrimEnd('\'))
            $isStagingDirectoryRename = (
                [IO.Directory]::Exists($source) -and
                $sourceName.StartsWith('.staging-', [StringComparison]::OrdinalIgnoreCase) -and
                [string]::Equals(
                    $sourceParent,
                    $targetParent,
                    [StringComparison]::OrdinalIgnoreCase
                )
            )

            $targetExists = $true
            try {
                $targetAttributes = [IO.File]::GetAttributes($target)
            } catch [IO.FileNotFoundException] {
                $targetExists = $false
            } catch [IO.DirectoryNotFoundException] {
                $targetExists = $false
            }

            if ($isStagingDirectoryRename -and $targetExists) {
                if (($targetAttributes -band [IO.FileAttributes]::Directory) -eq 0) {
                    throw "Refusing to replace a non-directory Moshi release target: $target"
                }
                if (($targetAttributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Refusing to replace a reparse-point Moshi release target: $target"
                }
                if (@([IO.Directory]::GetFileSystemEntries($target)).Count -ne 0) {
                    throw "Refusing to replace a non-empty Moshi release target: $target"
                }
                [IO.Directory]::Delete($target, $false)
                $targetExists = $false
            }

            if (-not $isStagingDirectoryRename -and $targetExists) {
                Microsoft.PowerShell.Management\Move-Item @PSBoundParameters
            } else {
                $retryDelays = @(250, 500, 1000, 2000, 3000, 5000, 5000)
                $retryIndex = 0
                while ($true) {
                    try {
                        if ([IO.Directory]::Exists($source)) {
                            [IO.Directory]::Move($source, $target)
                        } else {
                            [IO.File]::Move($source, $target)
                        }
                        break
                    } catch {
                        $cause = $_.Exception
                        while ($cause.InnerException) { $cause = $cause.InnerException }
                        $targetStillMissing = -not (
                            [IO.Directory]::Exists($target) -or [IO.File]::Exists($target)
                        )
                        $transient = (
                            $targetStillMissing -and
                            @(
                                [int]0x80070005,
                                [int]0x80070020,
                                [int]0x80070021
                            ) -contains [int]$cause.HResult
                        )
                        if (-not $transient -or $retryIndex -ge $retryDelays.Count) {
                            throw
                        }
                        $delay = $retryDelays[$retryIndex]
                        $retryIndex++
                        Start-Sleep -Milliseconds $delay
                    }
                }
            }
        }
    }
}

& ([scriptblock]::Create((Invoke-RestMethod 'https://getmoshi.app/install.ps1'))) -SkipService
'@
        $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($installerCommand))
        Invoke-MoshiHookProcess -IncludeErrorOutput -Executable $pwsh -ArgumentList @(
            '-NoLogo', '-NoProfile', '-NonInteractive', '-OutputFormat', 'Text',
            '-ExecutionPolicy', 'Bypass',
            '-EncodedCommand', $encodedCommand
        )

        $exe = Join-Path $env:LOCALAPPDATA 'Programs\Moshi Hook\bin\moshi-hook.exe'
        if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {
            throw 'The Moshi Hook installer completed without creating moshi-hook.exe.'
        }
        $bin = Split-Path -Parent $exe
        if (($env:Path -split ';') -notcontains $bin) { $env:Path = "$bin;$env:Path" }
        Invoke-MoshiHookProcess -Executable $exe -ArgumentList @('set', 'usage-collection', 'on')
        Invoke-MoshiHookProcess -Executable $exe -ArgumentList @('set', 'always-on-discovery', 'on')
        Invoke-MoshiHookProcess -Executable $exe -ArgumentList @('set', 'host-metrics', 'on')
        Invoke-MoshiHookProcess -Executable $exe -ArgumentList @('set', 'auto-update', 'auto')
        Invoke-MoshiHookProcess -Executable $exe -ArgumentList @('set', 'suppress-nested-agent-push', 'off')
        Invoke-MoshiHookProcess -Executable $exe -ArgumentList @('set', 'suppress-push-without-mux', 'off')
        Invoke-MoshiHookProcess -Executable $exe -ArgumentList @('set', 'mute-push', 'off')
        Invoke-MoshiHookProcess -Executable $exe -ArgumentList @('set', 'scan-ports', 'all')
        Invoke-MoshiHookProcess -Executable $exe -ArgumentList @('set', 'git-background-fetch', 'on')
        Invoke-MoshiHookProcess -Executable $exe -ArgumentList @('set', 'inline-visuals', 'on')
        $reposRoot = 'C:\Source\Repos'
        if (Test-Path -LiteralPath $reposRoot -PathType Container) {
            try {
                $filesRoots = @(Get-MoshiHookFilesRoots -Executable $exe)
                if ($filesRoots -notcontains $reposRoot) {
                    $filesRoots += $reposRoot
                    Invoke-MoshiHookProcess -Executable $exe -ArgumentList @(
                        'set', 'files-roots', ($filesRoots -join ',')
                    )
                }
            } catch {
                Add-StepWarning -Item 'moshi-hook.files-roots' -Status 'manual_action_required' `
                    -Message "Moshi Hook is installed, but C:\Source\Repos could not be added to files-roots without replacing existing roots: $($_.Exception.Message)"
            }
        } else {
            Add-StepWarning -Item 'moshi-hook.files-roots' -Status 'manual_action_required' `
                -Message 'C:\Source\Repos does not exist; Moshi Hook files-roots was left unchanged.'
        }
        Invoke-MoshiHookProcess -Executable $exe -ArgumentList @('install')

        $secretsPath = Join-Path $env:LOCALAPPDATA 'Moshi\secrets.json'
        $pairingSucceeded = $false
        $pairingFailed = $false
        if ($PairingToken -and $PairingToken.Length -gt 0) {
            $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($PairingToken)
            try {
                $env:MOSHI_PAIRING_TOKEN = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
                Invoke-MoshiHookProcess -Executable $exe -ArgumentList @('pair')
                $pairingSucceeded = $true
            } catch {
                $pairingFailed = $true
                $pairingMessage = if ($EnableE2ee) {
                    'Moshi pairing failed, so E2EE cannot be enabled yet. Local Moshi Desktop still works.'
                } else {
                    'Moshi pairing failed, so mobile push and Usage sync are not configured yet. Local Moshi Desktop still works.'
                }
                Add-StepWarning -Item 'moshi-hook.pair' -Status 'manual_action_required' `
                    -Message "$pairingMessage Rerun Step 6 (06.REMOTE.ps1) with a valid pairing token: $($_.Exception.Message)"
            } finally {
                Remove-Item Env:\MOSHI_PAIRING_TOKEN -ErrorAction SilentlyContinue
                [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
            }
        }
        $isPaired = -not $pairingFailed -and (
            $pairingSucceeded -or (Test-Path -LiteralPath $secretsPath -PathType Leaf)
        )
        if (-not $isPaired -and -not $pairingFailed) {
            $pairingMessage = if ($EnableE2ee) {
                "Moshi Hook is installed but not paired, so E2EE cannot be enabled yet. Local Moshi Desktop still works with 'moshi'."
            } else {
                "Moshi Hook is installed but not paired, so mobile push and Usage sync are not configured yet. Local Moshi Desktop still works with 'moshi'."
            }
            Add-StepWarning -Item 'moshi-hook' -Status 'manual_action_required' `
                -Message "$pairingMessage Open a new elevated PowerShell 7 window as the signed-in desktop user, rerun Step 6 (06.REMOTE.ps1), and enter the pairing token."
        }
        if ($EnableE2ee -and $isPaired) {
            try {
                if (-not (Test-MoshiHookE2eeEnabled -Executable $exe)) {
                    Invoke-MoshiHookProcess -Executable $exe -ArgumentList @('e2ee', 'enable')
                    if (-not (Test-MoshiHookE2eeEnabled -Executable $exe)) {
                        throw 'E2EE did not report enabled after setup.'
                    }
                }
            } catch {
                Add-StepWarning -Item 'moshi-hook.e2ee' -Status 'manual_action_required' `
                    -Message "Moshi Hook is paired, but E2EE could not be enabled. Local Moshi Desktop remains available; rerun Step 6 after resolving this error: $($_.Exception.Message)"
            }
        }

        $userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
        $action = New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$exe`" serve"
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $userSid
        $principal = New-ScheduledTaskPrincipal -UserId $userSid -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
        Register-ScheduledTask -TaskName 'MoshiHookServe' -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
        Get-Process -Name 'moshi-hook' -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -eq $exe } |
            ForEach-Object { Stop-Process -Id $_.Id -Force -ErrorAction Stop }
        Start-ScheduledTask -TaskName 'MoshiHookServe' -ErrorAction Stop
        Test-MoshiHookReadiness -Executable $exe
    } catch {
        Add-StepWarning -Item 'moshi-hook' -Message "Moshi Hook setup failed: $($_.Exception.Message)"
    } finally {
        if ((Test-MoshiOrchestratorChild) -and
            $env:CI_ENV_MOSHI_PAIRING_HANDOFF_READY -eq '1' -and
            (Test-Path -LiteralPath $pairingPath -PathType Leaf)) {
            try {
                Remove-Item -LiteralPath $pairingPath -Force -ErrorAction Stop
            } catch {
                Add-StepWarning -Item 'moshi-hook' -Message 'Could not remove the temporary Moshi pairing token; remove C:\ProgramData\CiEnvironment\moshi-pairing.dat manually.'
            }
        }
    }
}
function New-ProtectedInstallerSecurity {
    param([bool]$Directory)
    $adminsSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $systemSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
    $acl = if ($Directory) {
        [Security.AccessControl.DirectorySecurity]::new()
    } else {
        [Security.AccessControl.FileSecurity]::new()
    }
    $acl.SetOwner($adminsSid)
    $acl.SetAccessRuleProtection($true, $false)
    $inheritance = if ($Directory) {
        [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    } else {
        [Security.AccessControl.InheritanceFlags]::None
    }
    $rights = [Security.AccessControl.FileSystemRights]::FullControl
    $propagation = [Security.AccessControl.PropagationFlags]::None
    $allow = [Security.AccessControl.AccessControlType]::Allow
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($adminsSid, $rights, $inheritance, $propagation, $allow))
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($systemSid, $rights, $inheritance, $propagation, $allow))
    return $acl
}
function Set-ProtectedInstallerAcl {
    param([Parameter(Mandatory)][string]$Path)
    $adminsSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Installer path is a reparse point: $Path" }
    $acl = New-ProtectedInstallerSecurity -Directory ([bool]$item.PSIsContainer)
    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    $level = if ($item.PSIsContainer) { '(OI)(CI)H' } else { 'H' }
    & icacls.exe $Path /setintegritylevel $level /q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not set High integrity on installer path: $Path" }

    $verified = Get-Acl -LiteralPath $Path
    if ($verified.GetOwner([Security.Principal.SecurityIdentifier]).Value -ne $adminsSid.Value -or
        -not $verified.AreAccessRulesProtected) {
        throw "Could not protect installer path: $Path"
    }
}
function New-ProtectedInstallerDirectory {
    param([string]$Prefix = 'CiEnvironmentInstaller')
    $path = Join-Path $env:ProgramData ("{0}-{1}" -f $Prefix, ([guid]::NewGuid().ToString('N')))
    $security = New-ProtectedInstallerSecurity -Directory $true
    [IO.FileSystemAclExtensions]::Create([IO.DirectoryInfo]::new($path), $security)
    Set-ProtectedInstallerAcl -Path $path
    return $path
}
function New-ProtectedInstallerFile {
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string]$Name
    )
    $safeName = [IO.Path]::GetFileName($Name)
    if ([string]::IsNullOrWhiteSpace($safeName) -or $safeName -ne $Name) {
        throw "Unsafe installer file name: '$Name'"
    }
    $path = Join-Path $Directory $safeName
    $security = New-ProtectedInstallerSecurity -Directory $false
    $stream = [IO.FileSystemAclExtensions]::Create(
        [IO.FileInfo]::new($path),
        [IO.FileMode]::CreateNew,
        [Security.AccessControl.FileSystemRights]::FullControl,
        [IO.FileShare]::None,
        4096,
        [IO.FileOptions]::SequentialScan,
        $security
    )
    $stream.Dispose()
    Set-ProtectedInstallerAcl -Path $path
    return $path
}
function Get-RemoteSetupPaths {
    param(
        [Parameter(Mandatory)][ValidateSet('host', 'client')][string]$Kind,
        [AllowEmptyString()][string]$Root = $PSScriptRoot
    )
    $name = if ($Kind -eq 'host') { 'setup-remote-host.ps1' } else { 'setup-remote-client.ps1' }
    $keysName = 'ssh-authorized-keys.pub'
    $useLocal = -not [string]::IsNullOrEmpty($Root) -and
        (Test-Path -LiteralPath (Join-Path $Root $name) -PathType Leaf) -and
        (Test-Path -LiteralPath (Join-Path $Root $keysName) -PathType Leaf)
    if ($useLocal) {
        return [pscustomobject]@{
            Script  = Join-Path $Root $name
            Keys    = Join-Path $Root $keysName
        }
    }
    $tempDir = New-ProtectedInstallerDirectory -Prefix 'CiEnvironmentHerdrRemote'
    $script:RemoteSetupTempDirs += $tempDir
    $rawBase = 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL'
    foreach ($fileName in @($name, $keysName)) {
        $path = New-ProtectedInstallerFile -Directory $tempDir -Name $fileName
        Invoke-WebRequest -Uri "$rawBase/$fileName" -OutFile $path -ErrorAction Stop
    }
    return [pscustomobject]@{
        Script  = Join-Path $tempDir $name
        Keys    = Join-Path $tempDir $keysName
        TempDir = $tempDir
    }
}
$script:RemoteSetupTempDirs = @()
function Invoke-RemoteSetupHelper {
    param(
        [Parameter(Mandatory)]$Paths,
        [Parameter(Mandatory)][ValidateSet('host', 'Interactive', 'Verify')][string]$Mode
    )
    $issues = if ($Mode -eq 'host') {
        @(& $Paths.Script -AuthorizedKeysPath $Paths.Keys)
    } else {
        @(& $Paths.Script -Mode $Mode -AuthorizedKeysPath $Paths.Keys)
    }
    foreach ($issue in $issues) {
        if ([string]::IsNullOrWhiteSpace([string]$issue.Item) -or
            [string]::IsNullOrWhiteSpace([string]$issue.Status) -or
            [string]::IsNullOrWhiteSpace([string]$issue.Message)) {
            throw "Remote $Mode helper returned an invalid issue."
        }
        Add-StepWarning -Item $issue.Item -Status $issue.Status -Message $issue.Message
    }
}
function Get-HerdrManagedSshHosts {
    param([string]$ConfigPath = (Join-Path $env:USERPROFILE '.ssh\config'))
    $opening = '# >>> Ci.Environment herdr-remote >>>'
    $closing = '# <<< Ci.Environment herdr-remote <<<'
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) { return @() }
    $config = [IO.File]::ReadAllText($ConfigPath)
    $start = $config.IndexOf($opening, [StringComparison]::Ordinal)
    $end = if ($start -ge 0) { $config.IndexOf($closing, $start, [StringComparison]::Ordinal) } else { -1 }
    if ($start -lt 0 -or $end -lt $start) { return @() }
    $managed = $config.Substring($start + $opening.Length, $end - $start - $opening.Length)
    $entries = [ordered]@{}
    $currentAlias = $null
    foreach ($line in ($managed -split '\r?\n')) {
        if ($line -match '^\s*Host\s+(\S+)\s*(?:#.*)?$') {
            $currentAlias = $null
            foreach ($alias in @('money-pc', 'money-lp3')) {
                if ($Matches[1] -ieq $alias) {
                    $currentAlias = $alias
                    if (-not $entries.Contains($alias)) {
                        $entries[$alias] = [ordered]@{ HostName = $null; Port = 0 }
                    }
                    break
                }
            }
            continue
        }
        if (-not $currentAlias) { continue }
        if ($line -match '^\s*HostName\s+(\S+)\s*(?:#.*)?$') {
            $entries[$currentAlias].HostName = $Matches[1]
        } elseif ($line -match '^\s*Port\s+(\S+)\s*(?:#.*)?$') {
            $port = 0
            if ([int]::TryParse($Matches[1], [ref]$port) -and $port -ge 1 -and $port -le 65535) {
                $entries[$currentAlias].Port = $port
            }
        }
    }
    foreach ($alias in @('money-pc', 'money-lp3')) {
        if (-not $entries.Contains($alias)) { continue }
        [pscustomobject]@{
            Alias    = $alias
            HostName = $entries[$alias].HostName
            Port     = $entries[$alias].Port
            Label    = $alias.ToUpperInvariant()
        }
    }
}
function Get-HerdrExecutable {
    $command = Get-Command herdr -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command -and (Test-Path -LiteralPath $command.Source -PathType Leaf)) { return $command.Source }
    $managedPath = Join-Path $env:LOCALAPPDATA 'Programs\Herdr\bin\herdr.exe'
    if (Test-Path -LiteralPath $managedPath -PathType Leaf) { return $managedPath }
    return $null
}
function Test-HerdrSshEndpoint {
    param([Parameter(Mandatory)]$Machine, [int]$TimeoutMilliseconds = 3000)
    $client = [Net.Sockets.TcpClient]::new()
    try {
        $connect = $client.ConnectAsync([string]$Machine.HostName, [int]$Machine.Port)
        if (-not $connect.Wait($TimeoutMilliseconds)) {
            return [pscustomobject]@{ Reachable = $false; Error = "Connection timed out after $TimeoutMilliseconds ms." }
        }
        $connect.GetAwaiter().GetResult()
        return [pscustomobject]@{ Reachable = $true; Error = $null }
    } catch {
        return [pscustomobject]@{ Reachable = $false; Error = $_.Exception.Message }
    } finally {
        $client.Dispose()
    }
}
function Get-HerdrMachineAddArguments {
    param([Parameter(Mandatory)]$Machine)
    return @('machine', 'add', [string]$Machine.Alias, '--label', [string]$Machine.Label, '--remote-session', 'default')
}
function ConvertFrom-HerdrMachineList {
    param(
        [AllowEmptyString()][string]$Json,
        [Parameter(Mandatory)][int]$ExitCode
    )
    if ($ExitCode -ne 0) {
        return [pscustomobject]@{
            Available = $false
            Machines  = @()
            Error     = "herdr machine list --json exited with code $ExitCode."
        }
    }
    try {
        $machines = ConvertFrom-Json -InputObject $Json -NoEnumerate -ErrorAction Stop
        if ($machines -isnot [array]) { throw 'Expected a JSON array of saved machines.' }
        foreach ($machine in $machines) {
            foreach ($property in @('id', 'label', 'target', 'session', 'enabled')) {
                if ($null -eq $machine.PSObject.Properties[$property]) {
                    throw "Saved machine is missing the '$property' field."
                }
            }
            foreach ($property in @('id', 'label', 'target', 'session')) {
                if ($machine.$property -isnot [string] -or [string]::IsNullOrWhiteSpace($machine.$property)) {
                    throw "Saved machine '$($machine.id)' has an invalid '$property' field."
                }
            }
            if ($machine.enabled -isnot [bool]) { throw "Saved machine '$($machine.id)' has a non-boolean enabled field." }
        }
        return [pscustomobject]@{
            Available = $true
            Machines  = @($machines)
            Error     = $null
        }
    } catch {
        return [pscustomobject]@{
            Available = $false
            Machines  = @()
            Error     = "Could not read Herdr machine list: $($_.Exception.Message)"
        }
    }
}
function Register-HerdrMachines {
    param(
        [bool]$CanPrompt,
        [string]$HerdrPath,
        [string]$ConfigPath = (Join-Path $env:USERPROFILE '.ssh\config'),
        [object[]]$Hosts,
        [scriptblock]$EndpointTest
    )
    if ($env:CI_ENV_ORCHESTRATED -eq '1') { $CanPrompt = $false }
    if ($null -eq $Hosts) {
        try {
            $Hosts = @(Get-HerdrManagedSshHosts -ConfigPath $ConfigPath)
        } catch {
            Add-StepWarning -Item 'herdr.machine' -Status 'manual_action_required' `
                -Message "Could not read the managed SSH hosts: $($_.Exception.Message)"
            return
        }
    }
    if ($Hosts.Count -eq 0) { return }
    if ([string]::IsNullOrWhiteSpace($HerdrPath)) { $HerdrPath = Get-HerdrExecutable }
    if ([string]::IsNullOrWhiteSpace($HerdrPath)) {
        foreach ($machine in $Hosts) {
            $command = "herdr machine add $($machine.Alias) --label $($machine.Label) --remote-session default"
            Add-StepWarning -Item "herdr.machine.$($machine.Alias)" -Status 'manual_action_required' `
                -Message "Herdr CLI was not found. Install Herdr, then run '$command'."
        }
        return
    }
    try {
        $machineListOutput = @(& $HerdrPath machine list --json 2>&1 | ForEach-Object { [string]$_ })
        $machineListExitCode = $LASTEXITCODE
        $machineListJson = $machineListOutput -join [Environment]::NewLine
        $machineList = ConvertFrom-HerdrMachineList -Json $machineListJson -ExitCode $machineListExitCode
    } catch {
        $machineList = [pscustomobject]@{
            Available = $false
            Machines  = @()
            Error     = "Could not run 'herdr machine list --json': $($_.Exception.Message)"
        }
    }
    foreach ($machine in $Hosts) {
        $command = "herdr machine add $($machine.Alias) --label $($machine.Label) --remote-session default"
        if ([string]::IsNullOrWhiteSpace([string]$machine.HostName) -or
            [int]$machine.Port -lt 1 -or [int]$machine.Port -gt 65535) {
            Add-StepWarning -Item "herdr.machine.$($machine.Alias)" -Status 'manual_action_required' `
                -Message "The managed SSH config for '$($machine.Alias)' is incomplete. Rerun interactive Step 6 to repair it."
            continue
        }
        if (-not $machineList.Available) {
            Add-StepWarning -Item "herdr.machine.$($machine.Alias)" -Status 'manual_action_required' `
                -Message "$($machineList.Error) Automatic registration was skipped to avoid creating a duplicate profile. Inspect 'herdr machine list --json', resolve any existing profile, then run '$command' in an interactive terminal."
            continue
        }
        if (-not $CanPrompt) {
            $decision = Get-HerdrMachineRegistrationDecision -MachineListResult $machineList `
                -Target $machine.Alias -Label $machine.Label -Session 'default'
            if ($decision.Action -eq 'add') {
                Add-StepWarning -Item "herdr.machine.$($machine.Alias)" -Status 'manual_action_required' `
                    -Message "The saved Herdr machine is missing. Run '$command' in an interactive terminal after connecting MONEY-LAN."
            } elseif ($decision.Action -eq 'conflict') {
                Add-StepWarning -Item "herdr.machine.$($machine.Alias)" -Status 'manual_action_required' -Message $decision.Message
            }
            continue
        }
        $decision = Get-HerdrMachineRegistrationDecision -MachineListResult $machineList `
            -Target $machine.Alias -Label $machine.Label -Session 'default'
        if ($decision.Action -eq 'skip') { continue }
        if ($decision.Action -eq 'conflict') {
            Add-StepWarning -Item "herdr.machine.$($machine.Alias)" -Status 'manual_action_required' -Message $decision.Message
            continue
        }
        $reachability = if ($EndpointTest) {
            & $EndpointTest $machine
        } else {
            Test-HerdrSshEndpoint -Machine $machine
        }
        if (-not $reachability.Reachable) {
            Add-StepWarning -Item "herdr.machine.$($machine.Alias)" -Status 'manual_action_required' `
                -Message "SSH endpoint $($machine.HostName):$($machine.Port) is not reachable ($($reachability.Error)). Connect MONEY-LAN, then run '$command' manually."
            continue
        }
        try {
            $addArguments = Get-HerdrMachineAddArguments -Machine $machine
            & $HerdrPath @addArguments
            if ($LASTEXITCODE -ne 0) {
                Add-StepWarning -Item "herdr.machine.$($machine.Alias)" -Status 'manual_action_required' `
                    -Message "Herdr could not save this machine (exit code $LASTEXITCODE). Run '$command' in an interactive terminal and follow any approval prompts."
            }
        } catch {
            Add-StepWarning -Item "herdr.machine.$($machine.Alias)" -Status 'manual_action_required' `
                -Message "Herdr machine registration failed: $($_.Exception.Message). Run '$command' in an interactive terminal."
        }
    }
}
function Get-HerdrMachineRegistrationDecision {
    param(
        [Parameter(Mandatory)]$MachineListResult,
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$Session
    )
    if (-not $MachineListResult.Available) {
        return [pscustomobject]@{
            Action  = 'unavailable'
            Message = [string]$MachineListResult.Error
        }
    }
    $machines = @($MachineListResult.Machines)
    $targetProfiles = @($machines | Where-Object { $_.target -ieq $Target })
    $matchingSession = @($targetProfiles | Where-Object { $_.session -ceq $Session })
    $enabledMatch = @($matchingSession | Where-Object { $_.enabled })
    if ($enabledMatch.Count -gt 0) {
        return [pscustomobject]@{
            Action  = 'skip'
            Message = "Herdr machine '$Target' is already enabled for session '$Session'."
        }
    }
    if ($matchingSession.Count -gt 0) {
        $machine = $matchingSession[0]
        return [pscustomobject]@{
            Action  = 'conflict'
            Message = "Herdr machine '$($machine.label)' for '$Target' is disabled; enable it with 'herdr machine enable $($machine.id)' or resolve it manually."
        }
    }
    if ($targetProfiles.Count -gt 0) {
        $machine = $targetProfiles[0]
        return [pscustomobject]@{
            Action  = 'conflict'
            Message = "Herdr machine '$($machine.label)' already targets '$Target' with session '$($machine.session)'; resolve the existing profile manually."
        }
    }
    $labelProfile = @($machines | Where-Object { $_.label -ceq $Label })
    if ($labelProfile.Count -gt 0) {
        $machine = $labelProfile[0]
        return [pscustomobject]@{
            Action  = 'conflict'
            Message = "Herdr label '$Label' is already used by target '$($machine.target)'; rename or remove that profile before adding '$Target'."
        }
    }
    return [pscustomobject]@{
        Action  = 'add'
        Message = $null
    }
}


Show-Section -NoNumber -Message "Step 6: Remote Access (VPN + herdr)" -Emoji "🔐" -Color "Magenta"
$scriptStart = Get-Date

# Set ExecutionPolicy to RemoteSigned for script execution
Show-Section -Message "Set Execution Policy" -Emoji "🔐" -Color "Yellow"
$higherPriorityPolicy = Get-ExecutionPolicy -List | Where-Object {
    $_.Scope -in @('MachinePolicy', 'UserPolicy', 'Process', 'CurrentUser') -and
    $_.ExecutionPolicy -ne 'Undefined'
} | Select-Object -First 1
if ($null -eq $higherPriorityPolicy) {
    try { Set-ExecutionPolicy RemoteSigned -Scope LocalMachine -Force -ErrorAction Stop } catch { }
}
$localMachinePolicy = Get-ExecutionPolicy -Scope LocalMachine
$effectivePolicy = Get-ExecutionPolicy
if ($localMachinePolicy -ne 'RemoteSigned') {
    Show-Warning -Message "LocalMachine execution policy is '$localMachinePolicy', not RemoteSigned (a higher-level policy may control it)."
} elseif ($effectivePolicy -eq 'RemoteSigned') {
    Show-Success -Message "Execution policy set to RemoteSigned."
} else {
    Show-Info -Message "LocalMachine execution policy is RemoteSigned; this process uses '$effectivePolicy' from a higher-priority scope." -Emoji "🛡️"
}

# Check if the script is running with administrator rights
Show-Section -Message "Check Administrator Rights" -Emoji "🔒" -Color "Red"
if (-not ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] 'Administrator')) {
    Show-Error -Message "You do not have Administrator rights to run this script!`nPlease re-run this script as an Administrator!"
    exit 1
} else { Show-Success -Message "Administrator rights confirmed." }

# Check PowerShell version
Show-Section -Message "Check PowerShell Version" -Emoji "🛡️" -Color "Yellow"
if ($PSVersionTable.PSVersion.Major -lt 7) {
    Show-Error -Message "Please use PowerShell 7 to execute this script!"
    exit 1
} else { Show-Success -Message "PowerShell version is $($PSVersionTable.PSVersion.Major)." }

# Keep this list aligned with Invoke-RemoteClientKickoff in Install-All.ps1.
$remoteHosts = @('MONEY-PC', 'MONEY-LP3')
$script:RemoteClientPaths = $null
$script:HerdrMachineRegistrationAttempted = $false
$script:MoshiPairingToken = $null
$clientCanPrompt = [Environment]::UserInteractive -and -not [Console]::IsInputRedirected
if ($env:COMPUTERNAME -notin $remoteHosts -and
    $env:CI_ENV_ORCHESTRATED -ne '1' -and $clientCanPrompt) {
    try {
        $script:RemoteClientPaths = Get-RemoteSetupPaths -Kind client
        Invoke-RemoteSetupHelper -Paths $script:RemoteClientPaths -Mode Interactive
        Register-HerdrMachines -CanPrompt $true
        $script:HerdrMachineRegistrationAttempted = $true
    } catch {
        Add-StepWarning -Item 'herdr.remote-client' -Message "Could not prepare remote client access: $($_.Exception.Message)"
    }
}
try {
    $script:MoshiPairingToken = Get-MoshiPairingToken -CanPrompt (
        -not (Test-MoshiOrchestratorChild) -and $clientCanPrompt
    )
} catch {
    Add-StepWarning -Item 'moshi-hook' -Message 'Could not prepare the Moshi pairing token; pairing may need to be completed manually.'
}

# The installer has finished configuring herdr; host setup needs its stable junction.
Show-Section -Message "Configure remote herdr access" -Emoji "🔐" -Color "Green"
try {
    if ($env:COMPUTERNAME -in $remoteHosts) {
        $hostPaths = Get-RemoteSetupPaths -Kind host
        Invoke-RemoteSetupHelper -Paths $hostPaths -Mode host
    } else {
        if (-not $script:RemoteClientPaths) {
            $script:RemoteClientPaths = Get-RemoteSetupPaths -Kind client
        }
        Invoke-RemoteSetupHelper -Paths $script:RemoteClientPaths -Mode Verify
        if (-not $script:HerdrMachineRegistrationAttempted) {
            Register-HerdrMachines -CanPrompt $false
        }
    }
} catch {
    Add-StepWarning -Item 'herdr.remote' -Message "Remote herdr setup did not complete: $($_.Exception.Message)"
}
Show-Section -Message "Install and configure Moshi Hook" -Emoji "🐱" -Color "Green"
Install-MoshiHook -PairingToken $script:MoshiPairingToken `
    -EnableE2ee ($env:COMPUTERNAME -in $remoteHosts)

$elapsed = (Get-Date) - $scriptStart
foreach ($remoteTempDir in $script:RemoteSetupTempDirs) {
    try {
        Remove-Item -LiteralPath $remoteTempDir -Recurse -Force -ErrorAction Stop
    } catch {
        Add-StepWarning -Item 'herdr.remote-temp' -Message "Could not clean our remote-setup staging directory: $remoteTempDir ($($_.Exception.Message))"
    }
}
Show-Section -NoNumber -Message ("Step 6 complete (elapsed {0:hh\:mm\:ss})" -f $elapsed) -Emoji "🏁" -Color "Magenta"
if ($script:StepWarnings.Count -gt 0) {
    Show-Warning -Message "Step 6 completed with $($script:StepWarnings.Count) verified warning(s); review the installer logs."
}
Write-StepResult
