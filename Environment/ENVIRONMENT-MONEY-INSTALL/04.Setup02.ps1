# =========================
# PowerShell 7 Extended Setup Script
# This script configures additional development tools, extensions, and environment settings.
# =========================

# Message display helper functions for better UX
function Show-Section {
    param(
        [string]$Message,
        [string]$Emoji = "➤",
        [string]$Color = "Cyan"
    )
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
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Installer path is a reparse point: $Path" }
    $acl = New-ProtectedInstallerSecurity -Directory ([bool]$item.PSIsContainer)
    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    $level = if ($item.PSIsContainer) { '(OI)(CI)H' } else { 'H' }
    & icacls.exe $Path /setintegritylevel $level /q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not set High integrity on installer path: $Path" }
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
    if ([string]::IsNullOrWhiteSpace($safeName) -or $safeName -ne $Name) { throw "Unsafe installer file name: '$Name'" }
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

Show-Section -Message "Step 4: Extended Setup" -Emoji "🚀" -Color "Magenta"
$scriptStart = Get-Date
Show-Info -Message ("Current Time: " + $scriptStart) -Emoji "⏰"

# Check PowerShell version first before making any system changes
Show-Section -Message "Check PowerShell Version" -Emoji "🛡️" -Color "Yellow"
if ($PSversionTable.PsVersion.Major -lt 7) {
  Show-Error -Message "Please use Powershell 7 to execute this script!"
  exit 1
} else { Show-Success -Message "PowerShell version is $($PSversionTable.PsVersion.Major)." }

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
If (-NOT ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")) {
  Show-Error -Message "You do not have Administrator rights to run this script!`nPlease re-run this script as an Administrator!"
  exit 1
} else { Show-Success -Message "Administrator rights confirmed." }

# Performance tier: powerful hosts install everything; thin-and-light laptops (the default)
# skip heavy-loading software. Keep $powerfulHosts in sync with 03.Setup01.ps1.
$powerfulHosts = @('MONEY-PC', 'MONEY-SLS2')
$isPowerfulPc  = $powerfulHosts -contains $env:COMPUTERNAME
$isMoneyPc     = $env:COMPUTERNAME -eq 'MONEY-PC'
if ($isPowerfulPc) {
    Show-Info -Message "Host '$env:COMPUTERNAME' is a powerful workstation; installing the full (heavy) toolset." -Emoji "💪"
} else {
    Show-Info -Message "Host '$env:COMPUTERNAME' is treated as a thin-and-light laptop; skipping heavy tools (VS extensions, Docker containers)." -Emoji "🪶"
}

# Visual Studio extensions are installed later via install-vsix.ps1, which locates a
# complete VS instance with vswhere and fails gracefully if none is found. No interactive
# confirmation is needed here (keeps the script unattended under `iex`).

# 啟用 Windows Developer Mode
Show-Section -Message "Enable Windows Developer Mode" -Emoji "🔧" -Color "Green"
try {
  $regPath = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock"
  if (-not (Test-Path $regPath)) {
    New-Item -Path $regPath -Force -ErrorAction Stop | Out-Null
  }
  Set-ItemProperty -Path $regPath -Name "AllowDevelopmentWithoutDevLicense" -Value 1 -Type DWord -ErrorAction Stop
  $developerMode = Get-ItemPropertyValue -Path $regPath -Name "AllowDevelopmentWithoutDevLicense" -ErrorAction Stop
  if ([int]$developerMode -ne 1) { throw "Registry verification returned '$developerMode'." }
  Show-Success -Message "Windows Developer Mode 已啟用。"
} catch {
  Add-StepWarning -Item 'DeveloperMode' -Message "啟用 Developer Mode 失敗: $($_.Exception.Message)"
}

# Download and Install Ubuntu Linux
Show-Section -Message "Download and Install Ubuntu Linux" -Emoji "🐧" -Color "Green"
# --no-launch keeps this unattended: without it, the first run opens Ubuntu and prompts
# interactively for a UNIX username/password. Skip if a distro is already installed so a
# re-run doesn't report "already installed" as a failure. WSL_UTF8=1 makes wsl.exe emit
# UTF-8 (default output is UTF-16LE, which breaks PowerShell string matching).
$env:WSL_UTF8 = '1'
# Strip NULs (WSL output can still be UTF-16LE with embedded NULs in some builds) before matching.
$wslDistros = ((wsl --list --quiet 2>$null) -join "`n") -replace "`0", ''
if ($wslDistros -match 'Ubuntu') {
  Show-Info -Message "A WSL Ubuntu distro is already installed; skipping." -Emoji "⏭️"
} else {
  wsl --install -d Ubuntu --no-launch
  if ($LASTEXITCODE -eq 0) {
    Show-Success -Message "Ubuntu Linux installation triggered."
  } else {
    Add-StepWarning -Item 'WSL.Ubuntu' -Message "Failed to trigger Ubuntu Linux installation. Exit code: $LASTEXITCODE"
  }
}

# [1/9] Install Node.js using nvm (LTS + latest)
Show-Section -Message "[1/9] Install Node.js using nvm" -Emoji "📦" -Color "Green"
# nvm-windows accepts the 'lts' and 'latest' aliases directly (for both install and use),
# which is far more robust than scraping the 'nvm list available' table layout.
if (-not (Get-Command nvm -ErrorAction SilentlyContinue)) {
  Add-StepWarning -Item 'Node.js' -Message "nvm not found on PATH (verify winget CoreyButler.NVMforWindows succeeded / open a new shell); skipping Node.js install."
} else {
  # Wrap direct calls so a nonzero/failed nvm never aborts the script.
  try { nvm install lts;    $ltsOk    = ($LASTEXITCODE -eq 0) } catch { $ltsOk = $false }
  try { nvm install latest; $latestOk = ($LASTEXITCODE -eq 0) } catch { $latestOk = $false }
  # Activate the latest (Current) build; fall back to LTS.
  if ($latestOk) { nvm use latest } elseif ($ltsOk) { nvm use lts }
  if ($ltsOk -or $latestOk) {
    Show-Success -Message "Node.js installation completed."
  } else {
    Add-StepWarning -Item 'Node.js' -Message "nvm install did not complete cleanly."
  }
}

# [2/9] Warm the current user's GPG signing key after logon
Show-Section -Message "[2/9] Unlock GPG signing key after logon" -Emoji "🔑" -Color "Green"
# gpg-agent is PER-USER (it serves the caller's GNUPGHOME), so a LocalSystem Windows service
# cannot serve the interactive user's socket - which is why the old NSSM 'GpgAgentService'
# (running `gpg-agent.exe --launch gpg-agent`; --launch is a gpgconf verb, not a gpg-agent one)
# did not work. Fix = remove that broken service and register a per-user logon task instead.
#
# Remove the old service independently: failure here must not prevent registration of the correct
# per-user task.
$oldGpgService = Get-Service -Name 'GpgAgentService' -ErrorAction SilentlyContinue
if ($oldGpgService) {
    try {
        Show-Info -Message "Removing broken 'GpgAgentService' (old NSSM LocalSystem service)..." -Emoji "🧹"
        if ($oldGpgService.Status -ne 'Stopped') { Stop-Service -Name 'GpgAgentService' -Force -ErrorAction SilentlyContinue }
        & sc.exe delete 'GpgAgentService' 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0 -and (Get-Service -Name 'GpgAgentService' -ErrorAction SilentlyContinue)) {
            throw "sc.exe delete exited $LASTEXITCODE."
        }
        Show-Success -Message "Removed the obsolete GpgAgentService."
    } catch {
        Add-StepWarning -Item 'GpgAgentService' -Message "Could not remove the obsolete GpgAgentService: $($_.Exception.Message)"
    }
}

function Resolve-IdentitySid {
    param([Parameter(Mandatory)][string]$Identity)
    if ($Identity -match '^S-\d(?:-\d+)+$') { return $Identity }
    $account = New-Object Security.Principal.NTAccount($Identity)
    return $account.Translate([Security.Principal.SecurityIdentifier]).Value
}

function Set-GpgAgentCachePolicy {
    param([Parameter(Mandatory)][string]$Path)
    $existing = if (Test-Path -LiteralPath $Path -PathType Leaf) {
        [IO.File]::ReadAllText($Path)
    } else {
        ''
    }
    $lines = @($existing -split '\r?\n' | Where-Object {
        $_ -notmatch '^\s*(?:default-cache-ttl|max-cache-ttl|no-allow-external-cache)(?:\s|$)'
    })
    $contentLineCount = $lines.Count
    while ($contentLineCount -gt 0 -and [string]::IsNullOrWhiteSpace($lines[$contentLineCount - 1])) {
        $contentLineCount--
    }
    $lines = if ($contentLineCount -eq 0) {
        @()
    } else {
        @($lines[0..($contentLineCount - 1)])
    }
    $lines += @(
        'default-cache-ttl 604800',
        'max-cache-ttl 604800',
        'no-allow-external-cache'
    )
    $updated = ($lines -join [Environment]::NewLine) + [Environment]::NewLine
    if ($existing -ceq $updated) { return }
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    [IO.File]::WriteAllText($Path, $updated, [Text.UTF8Encoding]::new($false))
}

function Initialize-GpgLogonPolicy {
    param([Parameter(Mandatory)][string]$GpgconfPath)
    $homeLines = @(& $GpgconfPath --list-dirs homedir 2>$null)
    if (-not $?) {
        throw 'Could not locate the GnuPG home directory.'
    }
    $homeValues = @($homeLines | ForEach-Object { ([string]$_).Trim() } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($homeValues.Count -ne 1 -or -not [IO.Path]::IsPathFullyQualified($homeValues[0])) {
        throw 'gpgconf did not return one absolute GnuPG home directory.'
    }
    $gpgHomePath = [IO.Path]::GetFullPath($homeValues[0])
    if (-not (Test-Path -LiteralPath $gpgHomePath -PathType Container)) {
        throw 'The active GnuPG home directory does not exist.'
    }
    Set-GpgAgentCachePolicy -Path (Join-Path $gpgHomePath 'gpg-agent.conf')
}

function Invoke-GpgLogonWarmup {
    param(
        [scriptblock]$InvokeNative = {
            param(
                [Parameter(Mandatory)][string]$Executable,
                [string[]]$ArgumentList = @(),
                [AllowNull()][string]$InputText = $null
            )
            $process = [Diagnostics.Process]::new()
            try {
                $startInfo = [Diagnostics.ProcessStartInfo]::new()
                $startInfo.FileName = $Executable
                $startInfo.UseShellExecute = $false
                $startInfo.CreateNoWindow = $true
                $startInfo.RedirectStandardInput = $true
                $startInfo.RedirectStandardOutput = $true
                $startInfo.RedirectStandardError = $true
                foreach ($argument in $ArgumentList) { $startInfo.ArgumentList.Add($argument) }
                $process.StartInfo = $startInfo
                if (-not $process.Start()) { throw "Could not start $Executable." }
                $stdout = $process.StandardOutput.ReadToEndAsync()
                $stderr = $process.StandardError.ReadToEndAsync()
                if ($null -ne $InputText) {
                    $process.StandardInput.Write($InputText)
                }
                $process.StandardInput.Close()
                $process.WaitForExit()
                return [pscustomobject]@{
                    ExitCode = $process.ExitCode
                    Stdout   = $stdout.GetAwaiter().GetResult()
                    Stderr   = $stderr.GetAwaiter().GetResult()
                }
            } finally {
                $process.Dispose()
            }
        },
        [scriptblock]$TestFile = {
            param([Parameter(Mandatory)][string]$LiteralPath)
            Test-Path -LiteralPath $LiteralPath -PathType Leaf
        }
    )

    $getGitValue = {
        param([Parameter(Mandatory)][string]$Name)
        $native = & $InvokeNative -Executable 'git' -ArgumentList @(
            'config', '--global', '--get', $Name
        ) -InputText $null
        if ([int]$native.ExitCode -notin 0, 1) { throw "Git config read failed for $Name." }
        $text = ([string]$native.Stdout).Trim()
        if ($text -match '[\r\n]') { throw "Git config has multiple values for $Name." }
        [pscustomobject]@{
            Configured = [int]$native.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($text)
            Value      = $text
        }
    }

    try {
        $signingKey = & $getGitValue 'user.signingkey'
        $gpgFormat = & $getGitValue 'gpg.format'
        $gpgProgramValue = & $getGitValue 'gpg.program'
        $openPgpProgram = & $getGitValue 'gpg.openpgp.program'

        if (-not $signingKey.Configured -or
            $signingKey.Value -notmatch '^(?:[0-9A-Fa-f]{40}|[0-9A-Fa-f]{64})!?$') {
            throw 'No single signing fingerprint is configured.'
        }
        if ($gpgFormat.Configured -and $gpgFormat.Value -ine 'openpgp') {
            throw 'The global Git signing format is not OpenPGP.'
        }
        if (-not $gpgProgramValue.Configured -or
            -not [IO.Path]::IsPathFullyQualified($gpgProgramValue.Value) -or
            -not (& $TestFile -LiteralPath $gpgProgramValue.Value)) {
            throw 'The global GPG program is missing or not an absolute file path.'
        }
        if ($openPgpProgram.Configured -and (
                -not [IO.Path]::IsPathFullyQualified($openPgpProgram.Value) -or
                [IO.Path]::GetFullPath($openPgpProgram.Value) -ine
                    [IO.Path]::GetFullPath($gpgProgramValue.Value)
            )) {
            throw 'The global OpenPGP program conflicts with gpg.program.'
        }

        $gpgProgram = [IO.Path]::GetFullPath($gpgProgramValue.Value)
        $gpgconf = Join-Path (Split-Path $gpgProgram -Parent) 'gpgconf.exe'
        if (-not (& $TestFile -LiteralPath $gpgconf)) {
            throw 'gpgconf.exe is missing from the GPG installation directory.'
        }
        $agentOptions = & $InvokeNative -Executable $gpgconf -ArgumentList @(
            '--list-options', 'gpg-agent'
        ) -InputText $null
        if ([int]$agentOptions.ExitCode -ne 0) {
            throw 'Could not read gpg-agent options.'
        }
        $options = @{}
        foreach ($line in ([string]$agentOptions.Stdout -split '\r?\n')) {
            $parts = $line -split ':', 10
            if ($parts.Count -eq 10) { $options[$parts[0]] = $parts[9] }
        }
        if ($options['default-cache-ttl'] -ne '604800' -or
            $options['max-cache-ttl'] -ne '604800') {
            throw 'The seven-day GPG cache policy is not active.'
        }
        if (-not [string]::IsNullOrWhiteSpace($options['ignore-cache-for-signing']) -and
            $options['ignore-cache-for-signing'] -ne '0') {
            throw 'GPG signing cache is disabled.'
        }
        if ([string]::IsNullOrWhiteSpace($options['no-allow-external-cache']) -or
            $options['no-allow-external-cache'] -eq '0') {
            throw 'External passphrase cache is not disabled.'
        }
    } catch {
        return 20
    }

    try {
        $signature = & $InvokeNative -Executable $gpgProgram -ArgumentList @(
            '--pinentry-mode', 'ask',
            '--no-tty',
            '--local-user', $signingKey.Value,
            '--armor',
            '--detach-sign',
            '--output', '-'
        ) -InputText 'Ci.Environment GPG cache warm-up'
        if ([int]$signature.ExitCode -ne 0) { return 21 }
        return 0
    } catch {
        return 21
    }
}

function New-GpgLogonAction {
    param([Parameter(Mandatory)][string]$PowerShellPath)
    if ([string]::IsNullOrWhiteSpace($PowerShellPath)) {
        throw 'PowerShellPath is required.'
    }
    $warmupDefinition = (Get-Command Invoke-GpgLogonWarmup -CommandType Function).Definition
    $payload = @"
function Invoke-GpgLogonWarmup {
$warmupDefinition
}
exit ([int](Invoke-GpgLogonWarmup))
"@
    $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($payload))
    return New-ScheduledTaskAction -Execute $PowerShellPath -Argument (
        "-NoLogo -NoProfile -NonInteractive -EncodedCommand $encodedCommand"
    )
}

function Register-GpgLogonWarmup {
    param(
        [Parameter(Mandatory)][string]$Sid,
        [Parameter(Mandatory)][string]$PowerShellPath,
        [Parameter(Mandatory)][string]$GpgconfPath
    )
    Initialize-GpgLogonPolicy -GpgconfPath $GpgconfPath
    $taskName = 'StartGpgAgentAtLogon'
    $action = New-GpgLogonAction -PowerShellPath $PowerShellPath
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $Sid
    $trigger.Delay = 'PT30S'
    $principal = New-ScheduledTaskPrincipal -UserId $Sid -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal `
        -Settings $settings -Description 'Warm the configured Git GPG signing key after the user logs on.' `
        -Force -ErrorAction Stop | Out-Null

    $registeredTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if (-not $registeredTask) { throw "Scheduled task '$taskName' was not found after registration." }
    $registeredActions = @($registeredTask.Actions)
    if ($registeredActions.Count -ne 1 -or
        [IO.Path]::GetFullPath($registeredActions[0].Execute) -ine
            [IO.Path]::GetFullPath($PowerShellPath) -or
        $registeredActions[0].Arguments -ne $action.Arguments) {
        throw "Scheduled task '$taskName' action did not match the requested PowerShell command."
    }
    if ((Resolve-IdentitySid -Identity $registeredTask.Principal.UserId) -ne $Sid -or
        [string]$registeredTask.Principal.LogonType -ne 'Interactive' -or
        [string]$registeredTask.Principal.RunLevel -ne 'Limited') {
        throw "Scheduled task '$taskName' principal did not verify as the interactive limited user."
    }
    $registeredTriggers = @($registeredTask.Triggers)
    if ($registeredTriggers.Count -ne 1) {
        throw "Scheduled task '$taskName' must have exactly one trigger."
    }
    $registeredTrigger = $registeredTriggers[0]
    $isLogonTrigger = if ($null -ne $registeredTrigger.PSObject.Properties['AtLogOn']) {
        [bool]$registeredTrigger.AtLogOn
    } else {
        [string]$registeredTrigger.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger'
    }
    if (-not $isLogonTrigger -or
        (Resolve-IdentitySid -Identity $registeredTrigger.UserId) -ne $Sid -or
        [string]$registeredTrigger.Delay -ne 'PT30S') {
        throw "Scheduled task '$taskName' logon trigger did not verify with a PT30S delay."
    }
    if ([string]$registeredTask.Settings.MultipleInstances -ne 'IgnoreNew') {
        throw "Scheduled task '$taskName' did not reject duplicate instances."
    }
    return $registeredTask
}

try {
    $currentSid = ([Security.Principal.WindowsIdentity]::GetCurrent()).User.Value
    $powerShellPath = Join-Path $PSHOME 'pwsh.exe'
    if (-not (Test-Path -LiteralPath $powerShellPath -PathType Leaf)) {
        throw "PowerShell 7 executable was not found at '$powerShellPath'."
    }
    $configuredGpgProgram = (& git config --global --get gpg.program 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not [IO.Path]::IsPathFullyQualified($configuredGpgProgram) -or
        -not (Test-Path -LiteralPath $configuredGpgProgram -PathType Leaf)) {
        throw 'The global Git gpg.program is missing or invalid. Re-run Step 3 before Step 4.'
    }
    $gpgconf = Join-Path (Split-Path $configuredGpgProgram -Parent) 'gpgconf.exe'
    if (-not (Test-Path -LiteralPath $gpgconf -PathType Leaf)) {
        throw "gpgconf.exe was not found beside '$configuredGpgProgram'."
    }
    Register-GpgLogonWarmup -Sid $currentSid -PowerShellPath $powerShellPath -GpgconfPath $gpgconf | Out-Null
    Show-Success -Message "GPG logon task 'StartGpgAgentAtLogon' is registered for SID $currentSid; Pinentry starts 30 seconds after the next logon if the key is locked."
} catch {
    Add-StepWarning -Item 'StartGpgAgentAtLogon' -Message "Failed to set up GPG logon warm-up: $($_.Exception.Message)"
}

# [3/9] Install Visual Studio extensions — powerful hosts only (they require VS Enterprise,
# which 03.Setup01.ps1 only installs on powerful hosts).
if ($isPowerfulPc) {
# [3/9] Install Visual Studio extensions via helper script
Show-Section -Message "[3/9] Install Visual Studio Extensions" -Emoji "🧩" -Color "Green"
# Under `iex`, $PSScriptRoot is empty, so "$PSScriptRoot\install-vsix.ps1" would resolve to the
# drive root (and could pick up a stale copy). Download to an Administrators-only directory.
$vsixTempDir = $null
$localVsixInstallScript = if ([string]::IsNullOrEmpty($PSScriptRoot)) { $null } else { Join-Path $PSScriptRoot "install-vsix.ps1" }
$downloadVsixInstallScript = -not $localVsixInstallScript -or -not (Test-Path -LiteralPath $localVsixInstallScript)
if ($downloadVsixInstallScript) {
    $vsixTempDir = New-ProtectedInstallerDirectory -Prefix 'CiEnvironmentVsix'
    $vsixInstallScript = New-ProtectedInstallerFile -Directory $vsixTempDir -Name 'install-vsix.ps1'
} else {
    $vsixInstallScript = $localVsixInstallScript
}

# Check if local install-vsix.ps1 exists, otherwise download from GitHub (fallback for remote execution)
if ($downloadVsixInstallScript) {
    Show-Info -Message "Downloading install-vsix.ps1 from GitHub..." -Emoji "⬇️"
    # Note: Using 'master' branch as it is the default branch for this repository
    $vsixScriptUrl = "https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/install-vsix.ps1"
    Invoke-WebRequest -Uri $vsixScriptUrl -OutFile $vsixInstallScript
}

# Install each extension with a 5-minute timeout to prevent hanging. install-vsix.ps1 exits
# non-zero on a hard failure (download / VS-not-found), so track and report honestly instead
# of unconditionally claiming success.
# Note: GitHub Copilot is built into Visual Studio 17.10+ (component Component.GitHub.Copilot);
# the GitHub.copilotvs Marketplace VSIX (only compatible with VS 17.8-17.9) is intentionally omitted.
$vsixExtensions = @(
    "MadsKristensen.FileIcons",
    "MadsKristensen.ZenCoding",
    "MadsKristensen.EditorConfig",
    "MadsKristensen.Tweaks",
    "ErikEJ.EFCorePowerTools",
    "MadsKristensen.RainbowBraces",
    "NikolayBalakin.Outputenhancer"
)
$vsixFailed = @()
foreach ($ext in $vsixExtensions) {
    try {
        & $vsixInstallScript -PackageName $ext -TimeoutSeconds 300
        if ($LASTEXITCODE -ne 0) { $vsixFailed += $ext }
    } catch {
        Show-Warning -Message "install-vsix.ps1 threw for ${ext}: $($_.Exception.Message)"
        $vsixFailed += $ext
    }
}
if ($vsixFailed.Count -eq 0) {
    Show-Success -Message "Visual Studio extensions installed."
} else {
    Add-StepWarning -Item 'VisualStudio.Extensions' -Message "$($vsixFailed.Count) VS extension(s) did not install cleanly: $($vsixFailed -join ', ')"
}
if ($vsixTempDir) { Remove-Item -LiteralPath $vsixTempDir -Recurse -Force -ErrorAction SilentlyContinue }
} else {
    Show-Info -Message "Thin-and-light host; skipping Visual Studio extensions (no VS Enterprise here)." -Emoji "🪶"
}

# [4/9] Install developer tools using Chocolatey
Show-Section -Message "[4/9] Install Developer Tools" -Emoji "🍫" -Color "Green"
#choco install -y dotpeek
#choco install -y resharper
#choco install -y dotultimate --params "'/NoCpp /NoTeamCityAddin'"

# Install Redgate SQL Toolbelt via Chocolatey
# Reference: https://download.red-gate.com/installers/SQLToolbelt/
# choco install -y sqltoolbelt --params "/products:'SQL Compare, SQL Data Compare, SQL Prompt, SQL Search, SQL Data Generator, SQL Doc, SQL Dependency Tracker, SQL Backup, SSMS Integration Pack'"
Show-Success -Message "Developer tools installed."

# [5/9] Reset Windows TCP NAT service to clear reserved port ranges
Show-Section -Message "[5/9] Reset Windows TCP" -Emoji "🔄" -Color "Green"
# Reference: https://blog.darkthread.net/blog/clear-reserved-tcp-port-ranges/
# Intentionally NOT gated by host tier: WinNAT's dynamic port reservation is driven by Hyper-V
# networking (used by BOTH Docker Desktop and WSL2). Thin hosts keep WSL2, so this fix still applies.
net stop winnat
$stopExitCode = $LASTEXITCODE
net start winnat
$startExitCode = $LASTEXITCODE
if ($stopExitCode -eq 0 -and $startExitCode -eq 0) {
    Show-Success -Message "Windows TCP NAT service reset."
} else {
    Add-StepWarning -Item 'WinNAT' -Message "Failed to reset Windows TCP NAT service. (stop exit code: $stopExitCode, start exit code: $startExitCode)"
}

# [6/9] Exclude commonly used ports from Windows NAT to avoid conflicts
Show-Section -Message "[6/9] Exclude Ports from Windows NAT" -Emoji "🔌" -Color "Green"
# Reference: https://blog.miniasp.com/post/2019/03/31/Ports-blocked-by-Windows-10-for-unknown-reason
# (1433 is intentionally NOT excluded here: the SQL Server container below publishes 1433, and an
#  administered port exclusion would block Docker/HNS from binding it.)
netsh int ipv4 add excludedportrange protocol=tcp numberofports=1 startport=3000
netsh int ipv4 add excludedportrange protocol=tcp numberofports=1 startport=3001
netsh int ipv4 add excludedportrange protocol=tcp numberofports=1 startport=4200
netsh int ipv4 add excludedportrange protocol=tcp numberofports=1 startport=5000
netsh int ipv4 add excludedportrange protocol=tcp numberofports=1 startport=5001
netsh int ipv4 add excludedportrange protocol=tcp numberofports=1 startport=8080
netsh int ipv4 add excludedportrange protocol=tcp numberofports=1 startport=8888
Show-Success -Message "Ports excluded from Windows NAT."

# [7/9] Run basic Docker containers for SQL Server, Redis, and Postgres — powerful hosts only,
# and only when the docker CLI is present (Docker Desktop is gated to powerful hosts in 03).
Show-Section -Message "[7/9] Run Basic Docker Containers" -Emoji "🐳" -Color "Green"
if (-not $isPowerfulPc) {
    Show-Info -Message "Thin-and-light host; skipping Docker dev containers." -Emoji "🪶"
} elseif (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Add-StepWarning -Item 'Docker.Containers' -Message "docker CLI not found (Docker Desktop may not be installed); skipping dev containers."
} else {

# Local-dev credentials ONLY (never reuse outside a dev workstation). Override via env var.
$devDbPassword = if ($env:CI_DEV_DB_PASSWORD) { $env:CI_DEV_DB_PASSWORD } else { 'P@ssw0rd' }

# Docker Desktop being installed does not mean its daemon is running; start it (best-effort)
# and poll `docker info` until the engine responds. A cold start can take a few minutes.
$dockerDesktop = Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'
if (Test-Path $dockerDesktop) { Start-Process -FilePath $dockerDesktop -ErrorAction SilentlyContinue }
$dockerReady = $false
foreach ($i in 1..60) {
    docker info *> $null
    if ($LASTEXITCODE -eq 0) { $dockerReady = $true; break }
    Start-Sleep -Seconds 5
}
if (-not $dockerReady) {
    Add-StepWarning -Item 'Docker.Containers' -Message "Docker daemon not ready after ~5 min; skipping container startup. Start Docker Desktop and re-run this step."
} else {
    # Idempotent: reuse an existing container (start if stopped) instead of failing on a
    # duplicate name. Ports are published on all interfaces; named volumes persist DB state
    # so re-runs don't lose data.
    function Start-DevContainer {
        param([string]$Name, [string[]]$RunArgs)
        $exists = (docker ps -a --filter "name=^/$Name$" --format '{{.Names}}') -eq $Name
        if ($exists) {
            docker start $Name | Out-Null
            if ($LASTEXITCODE -eq 0) { Show-Success -Message "Container '$Name' already existed; started." }
            else { Add-StepWarning -Item "Docker.$Name" -Message "Container '$Name' exists but failed to start (exit $LASTEXITCODE)." }
        } else {
            docker run @RunArgs | Out-Null
            if ($LASTEXITCODE -eq 0) { Show-Success -Message "Container '$Name' created." }
            else { Add-StepWarning -Item "Docker.$Name" -Message "Failed to create container '$Name' (exit $LASTEXITCODE)." }
        }
    }

    Start-DevContainer -Name 'mssql2025' -RunArgs @(
        '-e', 'ACCEPT_EULA=Y', '-e', "MSSQL_SA_PASSWORD=$devDbPassword",
        '-p', '1433:1433', '--name', 'mssql2025', '--hostname', 'mssql2025',
        '-v', 'mssql2025-data:/var/opt/mssql', '-d', '--restart', 'unless-stopped',
        'mcr.microsoft.com/mssql/server:2025-latest')

    Start-DevContainer -Name 'redis' -RunArgs @(
        '-p', '6379:6379', '--name', 'redis',
        '-d', '--restart', 'unless-stopped', 'redis')

    Start-DevContainer -Name 'postgres' -RunArgs @(
        '-e', "POSTGRES_PASSWORD=$devDbPassword",
        '-p', '5432:5432', '--name', 'postgres', '--hostname', 'postgres',
        '-v', 'postgres-data:/var/lib/postgresql/data', '-d', '--restart', 'unless-stopped', 'postgres')
}
}

function Test-OfficeTraditionalChineseLanguagePack {
    $configurationPaths = @(
        'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Office\ClickToRun\Configuration'
    )
    $configuration = $configurationPaths |
        Where-Object { Test-Path -LiteralPath $_ } |
        ForEach-Object { Get-ItemProperty -LiteralPath $_ -ErrorAction SilentlyContinue } |
        Select-Object -First 1
    if (-not $configuration -or [string]::IsNullOrWhiteSpace([string]$configuration.ProductReleaseIds)) {
        return [pscustomobject]@{ Present = $false; Missing = @('Click-to-Run installation'); Evidence = 'Office Click-to-Run product IDs were not found.' }
    }

    $releaseIds = @($configuration.ProductReleaseIds -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $uninstallEntries = Get-ItemProperty -Path @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    ) -ErrorAction SilentlyContinue
    $missing = @($releaseIds | Where-Object {
        $expectedKey = "$_ - zh-tw"
        -not ($uninstallEntries | Where-Object { $_.PSChildName -ieq $expectedKey } | Select-Object -First 1)
    })
    $present = $missing.Count -eq 0 -and $releaseIds.Count -gt 0
    $evidence = if ($present) {
        "Verified zh-tw registration for Office product(s): $($releaseIds -join ', ')."
    } else {
        "Missing zh-tw registration for Office product(s): $($missing -join ', ')."
    }
    return [pscustomobject]@{ Present = $present; Missing = $missing; Evidence = $evidence }
}

# [8/9] Install Office 64-bit Chinese (Traditional) Language Pack
# Reference: https://learn.microsoft.com/en-us/deployoffice/overview-deploying-languages-microsoft-365-apps
# Reference: https://learn.microsoft.com/en-us/deployoffice/office-deployment-tool-configuration-options
Show-Section -Message "[8/9] Install Office Chinese (Traditional) Language Pack" -Emoji "🌐" -Color "Green"

# Create an Administrators-only temporary directory for the elevated executable.
$odtTempDir = New-ProtectedInstallerDirectory -Prefix 'CiEnvironmentOfficeLangPack'
Show-Info -Message "Created temporary directory: $odtTempDir" -Emoji "📁"

# Download Office Deployment Tool
# The Office Deployment Tool self-extractor (direct download). NOTE: the FwLink LinkID=626065
# resolves to the Download Center *page* (HTML), not the .exe, so we use the direct URL and
# validate the payload (MZ magic) below. Update the version if Microsoft retires this build.
$odtUrl = "https://download.microsoft.com/download/2/7/A/27AF1BE6-DD20-4CB4-B154-EBAB8A7D4A7E/officedeploymenttool_18129-20158.exe"
$odtExe = New-ProtectedInstallerFile -Directory $odtTempDir -Name 'officedeploymenttool.exe'
$odtInstallSuccess = $true
Show-Info -Message "Downloading Office Deployment Tool..." -Emoji "⬇️"
try {
    Invoke-WebRequest -Uri $odtUrl -OutFile $odtExe -ErrorAction Stop
    # Validate the payload is a Windows executable ('MZ' magic), not an HTML error/landing page.
    $mz = [System.IO.File]::OpenRead($odtExe)
    try { $m0 = $mz.ReadByte(); $m1 = $mz.ReadByte() } finally { $mz.Dispose() }
    if ($m0 -ne 0x4D -or $m1 -ne 0x5A) {
        throw "Downloaded ODT is not a valid executable (non-MZ payload; the download URL may have changed)."
    }
    $odtSignature = Get-AuthenticodeSignature -LiteralPath $odtExe
    if ($odtSignature.Status -ne 'Valid' -or $odtSignature.SignerCertificate.Subject -notmatch 'Microsoft Corporation') {
        throw "Downloaded ODT has an invalid or unexpected Authenticode signature: $($odtSignature.Status), $($odtSignature.SignerCertificate.Subject)"
    }
    Show-Success -Message "Office Deployment Tool downloaded."
} catch {
    Add-StepWarning -Item 'Office.zh-TW' -Message "Failed to download Office Deployment Tool: $_"
    $odtInstallSuccess = $false
}

if ($odtInstallSuccess -and (Test-Path $odtExe)) {
    # Extract Office Deployment Tool
    Show-Info -Message "Extracting Office Deployment Tool..." -Emoji "📦"
    $extractProcess = Start-Process -FilePath $odtExe -ArgumentList "/quiet /extract:$odtTempDir" -Wait -PassThru
    if ($extractProcess.ExitCode -ne 0) {
        Add-StepWarning -Item 'Office.zh-TW' -Message "Failed to extract Office Deployment Tool. Exit code: $($extractProcess.ExitCode)"
        $odtInstallSuccess = $false
    } else {
        Get-ChildItem -LiteralPath $odtTempDir -Force -Recurse | ForEach-Object {
            Set-ProtectedInstallerAcl -Path $_.FullName
        }
        Show-Success -Message "Office Deployment Tool extracted."
    }
}

if ($odtInstallSuccess) {
    # Create configuration XML for Chinese Traditional Language Pack (64-bit)
    $configXml = @"
<Configuration>
  <Add OfficeClientEdition="64">
    <Product ID="LanguagePack">
      <Language ID="zh-TW" />
    </Product>
  </Add>
  <Display Level="None" AcceptEULA="TRUE" />
</Configuration>
"@
    $configPath = New-ProtectedInstallerFile -Directory $odtTempDir -Name 'langpack-zh-TW.xml'
    $configXml | Set-Content -LiteralPath $configPath -Encoding UTF8
    Show-Info -Message "Created language pack configuration: $configPath" -Emoji "📝"

    # Install Chinese Traditional Language Pack
    $setupExe = "$odtTempDir\setup.exe"
    if (Test-Path $setupExe) {
        Show-Info -Message "Installing Office Chinese (Traditional) Language Pack (zh-TW)..." -Emoji "🔧"
        $process = Start-Process -FilePath $setupExe -ArgumentList "/configure `"$configPath`"" -Wait -PassThru
        $officeLanguage = $null
        for ($attempt = 1; $attempt -le 15; $attempt++) {
            $officeLanguage = Test-OfficeTraditionalChineseLanguagePack
            if ($officeLanguage.Present) { break }
            if ($attempt -lt 15) { Start-Sleep -Seconds 2 }
        }
        if (@(0, 1641, 3010) -contains $process.ExitCode -and $officeLanguage.Present) {
            if ($process.ExitCode -eq 0) {
                Show-Success -Message "Office Chinese (Traditional) Language Pack installed and verified. $($officeLanguage.Evidence)"
            } else {
                Add-StepWarning -Item 'Office.zh-TW' -Status 'reboot_required' -Message "Office zh-TW verified, but the installer returned reboot-required exit code $($process.ExitCode). $($officeLanguage.Evidence)"
            }
        } elseif (@(0, 1641, 3010) -contains $process.ExitCode) {
            Add-StepWarning -Item 'Office.zh-TW' -Message "Office Language Pack installer exited $($process.ExitCode), but verification failed. $($officeLanguage.Evidence)"
        } else {
            Add-StepWarning -Item 'Office.zh-TW' -Message "Office Language Pack installation completed with exit code: $($process.ExitCode)"
        }
    } else {
        Add-StepWarning -Item 'Office.zh-TW' -Message "setup.exe not found. Office Deployment Tool extraction may have failed."
    }
} else {
    Show-Warning -Message "Skipping Office Language Pack installation due to previous errors."
}

# Cleanup temporary files
Show-Info -Message "Cleaning up temporary files..." -Emoji "🧹"
Remove-Item -Path $odtTempDir -Recurse -Force -ErrorAction SilentlyContinue
Show-Success -Message "Temporary files cleaned up."

# [9/9] Disable unnecessary startup apps (tiered, reversible, fail-closed).
# Acts ONLY on Task Manager "Startup apps": it writes the StartupApproved 0x03 "disabled" flag under HKCU
# (exactly like Task Manager's Disable button, leaving the original Run entry / shortcut intact) and, for a
# targeted service, sets its startup type to Manual. It never disables raw scheduled tasks, never writes
# HKLM, and never deletes anything. Each rule positively identifies the source (the entry exists, its target
# executable exists on disk and matches the expected name/path) before acting, transitions only
# absent/well-formed-enabled records, and verifies the written record byte-for-byte; absent entries are
# reported as "deferred". Everything here is reversible from Task Manager > Startup apps (or Services).
Show-Section -Message "[9/9] Disable Unnecessary Startup Apps" -Emoji "🚫" -Color "Green"

$startupApprovedRun    = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run'
$startupApprovedFolder = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder'
$hkcuRun               = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$userStartupFolder     = [Environment]::GetFolderPath('Startup')
$script:saDisabled = 0; $script:saAlready = 0; $script:saDeferred = 0; $script:saSkipped = 0; $script:saFailed = 0

# The 12-byte "disabled" record Task Manager writes: 0x03, three zero bytes, then an 8-byte FILETIME.
function New-DisabledStartupPayload {
    $bytes = New-Object 'System.Byte[]' 12
    $bytes[0] = 0x03
    $ft = [System.BitConverter]::GetBytes(([DateTime]::Now).ToFileTime())
    [System.Array]::Copy($ft, 0, $bytes, 4, 8)
    return ,$bytes
}

# Classify a StartupApproved record (fail-closed): absent | enabled | disabled | locked | malformed | error.
# Only 'absent' and a well-formed 'enabled' record (0x02/0x06, 12 bytes, bytes 1-3 zero) may be transitioned.
function Get-StartupApprovedState {
    param([string]$Key, [string]$Name)
    try {
        if (-not (Test-Path -LiteralPath $Key -ErrorAction Stop)) { return 'absent' }
        if (@((Get-Item -LiteralPath $Key -ErrorAction Stop).Property) -notcontains $Name) { return 'absent' }
    } catch { return 'error' }
    $bytes = $null
    try { $bytes = (Get-ItemProperty -LiteralPath $Key -Name $Name -ErrorAction Stop).$Name } catch { return 'error' }
    if ($bytes -isnot [byte[]] -or $bytes.Length -ne 12) { return 'malformed' }
    if ($bytes[1] -ne 0 -or $bytes[2] -ne 0 -or $bytes[3] -ne 0) { return 'malformed' }
    $b0 = $bytes[0]
    if ($b0 -eq 0x02 -or $b0 -eq 0x06) { return 'enabled' }
    if ($b0 -eq 0x03) { return 'disabled' }
    if ($b0 -eq 0x08 -or $b0 -eq 0x09) { return 'locked' }
    return 'malformed'
}

# Extract the executable path from a Run command line (quote-aware; expands environment variables).
function Get-RunCommandExe {
    param([string]$Command)
    if (-not $Command) { return '' }
    $c = $Command.Trim()
    if ($c.StartsWith('"')) {
        $end = $c.IndexOf('"', 1)
        $exe = if ($end -gt 1) { $c.Substring(1, $end - 1) } else { $c.Trim('"') }
    } else {
        # Unquoted: cut at the first " -" or " /" argument delimiter; otherwise take the whole string
        # (handles unquoted paths that contain spaces but no switch-style arguments).
        $delims = @($c.IndexOf(' -'), $c.IndexOf(' /')) | Where-Object { $_ -ge 0 } | Sort-Object
        $exe = if ($delims.Count -gt 0) { $c.Substring(0, $delims[0]) } else { $c }
    }
    return [Environment]::ExpandEnvironmentVariables($exe.Trim())
}

# Disable one Task-Manager "Startup apps" entry (Run value or Startup-folder shortcut) via StartupApproved.
function Disable-StartupApp {
    param(
        [Parameter(Mandatory)][string]$Label,
        [string]$RunName,
        [string]$RunPattern,
        [string]$StartupFolderName,
        [Parameter(Mandatory)][string]$ExpectExe,
        [string]$ExpectPathLike
    )
    try {
        if ($StartupFolderName) {
            $lnk = Join-Path $userStartupFolder $StartupFolderName
            if (-not (Test-Path -LiteralPath $lnk)) {
                Show-Info -Message "  ${Label}: not present (startup folder); deferred." -Emoji "⏭️"; $script:saDeferred++; return
            }
            $target = ''
            try { $target = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk).TargetPath } catch {}
            $leaf = ''; try { $leaf = [System.IO.Path]::GetFileName($target) } catch {}
            if (-not $target -or -not (Test-Path -LiteralPath $target -PathType Leaf) -or ($leaf -ne $ExpectExe) -or ($ExpectPathLike -and ($target -notlike $ExpectPathLike))) {
                Show-Warning -Message "  ${Label}: shortcut target missing or unexpected; skipping."; $script:saSkipped++; return
            }
            $approvedKey = $startupApprovedFolder; $approvedName = $StartupFolderName
        } else {
            $props = @()
            if (Test-Path -LiteralPath $hkcuRun) { $props = @((Get-Item -LiteralPath $hkcuRun).Property) }
            $name = $null
            if ($RunName) {
                if ($props -contains $RunName) { $name = $RunName }
            } elseif ($RunPattern) {
                $matched = @($props | Where-Object { $_ -match $RunPattern })
                if ($matched.Count -gt 1) { Show-Warning -Message "  ${Label}: multiple entries matched; skipping (ambiguous)."; $script:saSkipped++; return }
                if ($matched.Count -eq 1) { $name = $matched[0] }
            }
            if (-not $name) {
                Show-Info -Message "  ${Label}: not present (Run); deferred." -Emoji "⏭️"; $script:saDeferred++; return
            }
            $exe = Get-RunCommandExe ([string]((Get-ItemProperty -LiteralPath $hkcuRun -Name $name).$name))
            $leaf = ''; try { $leaf = [System.IO.Path]::GetFileName($exe) } catch {}
            if (-not $exe -or -not (Test-Path -LiteralPath $exe -PathType Leaf) -or ($leaf -ne $ExpectExe) -or ($ExpectPathLike -and ($exe -notlike $ExpectPathLike))) {
                Show-Warning -Message "  ${Label}: Run target missing or unexpected; skipping."; $script:saSkipped++; return
            }
            $approvedKey = $startupApprovedRun; $approvedName = $name
        }

        switch (Get-StartupApprovedState -Key $approvedKey -Name $approvedName) {
            'enabled'   { }  # well-formed enabled record -> safe to disable
            'absent'    { }  # no record yet -> safe to create a disabled record
            'disabled'  { Show-Info -Message "  ${Label}: already disabled." -Emoji "✔️"; $script:saAlready++; return }
            'locked'    { Show-Warning -Message "  ${Label}: locked by policy; skipping."; $script:saSkipped++; return }
            'malformed' { Show-Warning -Message "  ${Label}: unrecognized StartupApproved state; skipping."; $script:saSkipped++; return }
            'error'     { Show-Warning -Message "  ${Label}: could not read StartupApproved state; skipping."; $script:saSkipped++; return }
            default     { Show-Warning -Message "  ${Label}: unexpected state; skipping."; $script:saSkipped++; return }
        }

        if (-not (Test-Path -LiteralPath $approvedKey)) { New-Item -Path $approvedKey -Force | Out-Null }
        $payload = New-DisabledStartupPayload
        Set-ItemProperty -LiteralPath $approvedKey -Name $approvedName -Value $payload -Type Binary
        $verify = $null
        try { $verify = (Get-ItemProperty -LiteralPath $approvedKey -Name $approvedName -ErrorAction Stop).$approvedName } catch {}
        $ok = ($verify -and $verify.Length -eq 12)
        if ($ok) { for ($i = 0; $i -lt 12; $i++) { if ($verify[$i] -ne $payload[$i]) { $ok = $false; break } } }
        if ($ok) { Show-Info -Message "  ${Label}: disabled." -Emoji "🚫"; $script:saDisabled++ }
        else { Show-Warning -Message "  ${Label}: disable not confirmed."; $script:saFailed++ }
    } catch {
        Show-Warning -Message "  ${Label}: failed to disable: $($_.Exception.Message)"; $script:saFailed++
    }
}

# Set a service's startup type to Manual (reversible; used when the app's autostart is a service).
function Set-ServiceManual {
    param([Parameter(Mandatory)][string]$Name, [string]$Label = $Name)
    try {
        $svc = $null
        try { $svc = Get-CimInstance Win32_Service -Filter "Name='$Name'" -ErrorAction Stop } catch {
            Show-Warning -Message "  ${Label} service: query failed; skipping: $($_.Exception.Message)"; $script:saFailed++; return
        }
        if (-not $svc) { Show-Info -Message "  ${Label} service: not present; skipping." -Emoji "⏭️"; $script:saDeferred++; return }
        if ($svc.StartMode -eq 'Auto') {
            Set-Service -Name $Name -StartupType Manual -ErrorAction Stop
            $after = (Get-CimInstance Win32_Service -Filter "Name='$Name'" -ErrorAction SilentlyContinue).StartMode
            if ($after -eq 'Manual') { Show-Info -Message "  ${Label} service: startup set to Manual." -Emoji "🛠️"; $script:saDisabled++ }
            else { Show-Warning -Message "  ${Label} service: change not confirmed (now '$after')."; $script:saFailed++ }
        } else {
            Show-Info -Message "  ${Label} service: already '$($svc.StartMode)'; leaving as-is." -Emoji "✔️"; $script:saAlready++
        }
    } catch { Show-Warning -Message "  ${Label} service: failed to set Manual: $($_.Exception.Message)"; $script:saFailed++ }
}

# --- Deny rules (tiered) ---
# Always (all hosts):
Disable-StartupApp -Label 'Claude'           -RunName 'Claude' -ExpectExe 'claude.exe'
Disable-StartupApp -Label 'Edge auto-launch' -RunPattern '^MicrosoftEdgeAutoLaunch_[0-9A-Fa-f]+$' -ExpectExe 'msedge.exe' -ExpectPathLike '*\Microsoft\Edge\Application\*'
Disable-StartupApp -Label 'LINE'             -RunName 'Line' -ExpectExe 'LineLauncher.exe' -ExpectPathLike '*\LINE\bin\*'
# Powerful workstations only (Docker Desktop is installed there):
if ($isPowerfulPc) {
    Disable-StartupApp -Label 'Docker Desktop' -RunName 'Docker Desktop' -ExpectExe 'Docker Desktop.exe'
}
# Thin-and-light laptops only:
if (-not $isPowerfulPc) {
    Disable-StartupApp -Label 'ShareX'                    -StartupFolderName 'ShareX.lnk' -ExpectExe 'ShareX.exe'
    Disable-StartupApp -Label 'Microsoft Teams'           -RunName 'Teams'                -ExpectExe 'ms-teams.exe'
    Disable-StartupApp -Label 'OneDrive (Run entry only)' -RunName 'OneDrive'             -ExpectExe 'OneDrive.exe'
    Disable-StartupApp -Label 'Microsoft Lists sync'      -RunName 'Microsoft.Lists'      -ExpectExe 'OneDrive.Sync.Service.exe'
}
# Wacom's autostart is a service (not a Startup app): set it to Manual on every host except MONEY-PC.
if (-not $isMoneyPc) {
    Set-ServiceManual -Name 'WTabletServicePro' -Label 'Wacom'
}

$saSummary = ("Startup cleanup: {0} disabled/Manual, {1} already, {2} deferred (absent), {3} skipped, {4} failed." -f $script:saDisabled, $script:saAlready, $script:saDeferred, $script:saSkipped, $script:saFailed)
if ($script:saFailed -gt 0) {
    Show-Warning -Message $saSummary
    Add-StepWarning -Item 'StartupApps' -Message "$($script:saFailed) startup entry/entries failed to disable; review Task Manager > Startup apps."
} else { Show-Success -Message $saSummary }

# report-only (no action): list HKCU Run values / .lnk startup entries NOT marked disabled (state <> 'disabled'),
# by NAME only (never command-line arguments). This is a point-in-time view of classic startup entries and
# deliberately does NOT cover MSIX/AppModel or scheduled-task startup.
try {
    $notDisabled = @()
    if (Test-Path -LiteralPath $hkcuRun) {
        foreach ($n in @((Get-Item -LiteralPath $hkcuRun).Property)) {
            if ((Get-StartupApprovedState -Key $startupApprovedRun -Name $n) -ne 'disabled') { $notDisabled += $n }
        }
    }
    if (Test-Path -LiteralPath $userStartupFolder) {
        foreach ($f in @(Get-ChildItem -LiteralPath $userStartupFolder -Filter '*.lnk' -ErrorAction SilentlyContinue)) {
            if ((Get-StartupApprovedState -Key $startupApprovedFolder -Name $f.Name) -ne 'disabled') { $notDisabled += $f.Name }
        }
    }
    if ($notDisabled.Count -gt 0) {
        Show-Info -Message ("HKCU Run values / .lnk startup entries not marked disabled (review in Task Manager; excludes MSIX & scheduled tasks): {0}" -f ($notDisabled -join ', ')) -Emoji "📋"
    }
} catch { }

# Script complete
$elapsed = (Get-Date) - $scriptStart
Show-Section -Message ("Step 4 complete (elapsed {0:hh\:mm\:ss})" -f $elapsed) -Emoji "🎉" -Color "Magenta"
Write-StepResult
if ($script:StepWarnings.Count -gt 0) {
    Show-Warning -Message "Environment configuration completed with $($script:StepWarnings.Count) verified warning(s)."
} else {
    Show-Success -Message "Environment configuration complete!"
}
