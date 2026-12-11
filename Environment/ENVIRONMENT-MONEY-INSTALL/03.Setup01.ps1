# =========================
# PowerShell 7 System & Environment Setup Script
# This script configures Windows features, removes bloatware, installs tools, and customizes the environment.
# =========================

# Message display helper functions for better UX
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

function Invoke-NativeCommandWithExitCode {
    param([Parameter(Mandatory)][scriptblock]$Command)
    # Limit preference suppression to the native call and restore AllScope values for iex callers.
    $previousNativeErrorPreference = $PSNativeCommandUseErrorActionPreference
    try {
        Set-Variable -Name PSNativeCommandUseErrorActionPreference -Scope Local -Value $false
        $output = @(& $Command)
        return [pscustomobject]@{
            Output   = $output
            ExitCode = $global:LASTEXITCODE
        }
    } finally {
        Set-Variable -Name PSNativeCommandUseErrorActionPreference -Scope Local `
            -Value $previousNativeErrorPreference
    }
}

function Test-WindowsTerminalPackageInUse {
    $taskListPath = Join-Path $env:SystemRoot 'System32\tasklist.exe'
    if (-not (Test-Path -LiteralPath $taskListPath)) {
        throw "tasklist.exe was not found at $taskListPath."
    }

    $taskList = Invoke-NativeCommandWithExitCode -Command {
        & $taskListPath /apps /fo csv /nh 2>$null
    }
    if ($taskList.ExitCode -ne 0) {
        throw "tasklist.exe exited $($taskList.ExitCode) while checking Appx processes."
    }

    $lines = @($taskList.Output | Where-Object {
        -not [string]::IsNullOrWhiteSpace([string]$_)
    })
    if ($lines.Count -eq 0) { throw 'tasklist.exe returned no Appx process rows.' }

    $processes = @($lines | ConvertFrom-Csv -Header 'ImageName', 'PID', 'MemoryUsage', 'PackageName')
    if ($processes.Count -ne $lines.Count -or @($processes | Where-Object {
        -not (($_.PID -as [int]) -and $_.PackageName)
    }).Count -gt 0) {
        throw 'tasklist.exe returned malformed Appx process rows.'
    }
    $unresolvedTerminal = $processes | Where-Object {
        $_.ImageName -match '^(WindowsTerminal|OpenConsole|wt|wta|wtai|wtcli)\.exe' -and
        [string]$_.PackageName -notlike '*_*'
    } | Select-Object -First 1
    if ($unresolvedTerminal) {
        throw "Could not resolve the Appx package for process '$($unresolvedTerminal.ImageName)'."
    }

    return $null -ne ($processes | Where-Object {
        [string]$_.PackageName -like 'Microsoft.WindowsTerminal_*'
    } | Select-Object -First 1)
}

function Remove-MicrosoftWindowsTerminal {
    param([Parameter(Mandatory)][bool]$DefaultTerminalVerified)

    try {
        $installedPackages = @(Get-AppxPackage -Name 'Microsoft.WindowsTerminal' -ErrorAction Stop)
        $provisionedPackages = @(Get-AppxProvisionedPackage -Online -ErrorAction Stop |
            Where-Object { $_.DisplayName -eq 'Microsoft.WindowsTerminal' })
    } catch {
        Add-StepWarning -Item 'WindowsTerminal.Remove' -Message "Could not query Microsoft Windows Terminal packages: $($_.Exception.Message)"
        return
    }

    if ($installedPackages.Count -eq 0 -and $provisionedPackages.Count -eq 0) {
        Show-Info -Message "Microsoft Windows Terminal is already removed; skipping." -Emoji "⏭️"
        return
    }
    if (-not $DefaultTerminalVerified) {
        Add-StepWarning -Item 'WindowsTerminal.Remove' -Status 'manual_action_required' -Message "Microsoft Windows Terminal was left installed because Intelligent Terminal did not verify as the default terminal application. Close Windows Terminal, resolve the default-terminal warning, and rerun Step 3."
        return
    }

    try {
        $windowsTerminalInUse = Test-WindowsTerminalPackageInUse
    } catch {
        Add-StepWarning -Item 'WindowsTerminal.Remove' -Status 'manual_action_required' -Message "Could not safely determine whether Microsoft Windows Terminal is running: $($_.Exception.Message). Close it, then rerun Step 3 to remove it."
        return
    }
    if ($windowsTerminalInUse) {
        Add-StepWarning -Item 'WindowsTerminal.Remove' -Status 'manual_action_required' -Message "Microsoft Windows Terminal is still running; it was left installed to avoid interrupting the current session. Close it, then rerun Step 3 to remove it."
        return
    }

    try {
        $settingsBackupDir = Join-Path $env:LOCALAPPDATA 'CiEnvironment\Backups'
        foreach ($package in $installedPackages) {
            if ([string]::IsNullOrWhiteSpace([string]$package.PackageFamilyName)) {
                throw "The Microsoft Windows Terminal package is missing PackageFamilyName."
            }
            $settingsPath = Join-Path $env:LOCALAPPDATA "Packages\$($package.PackageFamilyName)\LocalState\settings.json"
            if (-not (Test-Path -LiteralPath $settingsPath -PathType Leaf)) { continue }

            [IO.Directory]::CreateDirectory($settingsBackupDir) | Out-Null
            $settingsBackupPath = Join-Path $settingsBackupDir 'WindowsTerminal-settings.json'
            $sourceHash = (Get-FileHash -LiteralPath $settingsPath -Algorithm SHA256 -ErrorAction Stop).Hash
            if (Test-Path -LiteralPath $settingsBackupPath -PathType Leaf) {
                $backupHash = (Get-FileHash -LiteralPath $settingsBackupPath -Algorithm SHA256 -ErrorAction Stop).Hash
                if ($backupHash -ne $sourceHash) {
                    $settingsBackupPath = Join-Path $settingsBackupDir "WindowsTerminal-settings-$([guid]::NewGuid().ToString('N')).json"
                }
            }
            if (-not (Test-Path -LiteralPath $settingsBackupPath -PathType Leaf)) {
                Copy-Item -LiteralPath $settingsPath -Destination $settingsBackupPath -ErrorAction Stop
            }
            $backupHash = (Get-FileHash -LiteralPath $settingsBackupPath -Algorithm SHA256 -ErrorAction Stop).Hash
            if ($backupHash -ne $sourceHash) {
                throw "Windows Terminal settings backup did not verify: $settingsBackupPath"
            }
            Show-Info -Message "Microsoft Windows Terminal settings backed up to $settingsBackupPath" -Emoji "💾"
        }
    } catch {
        Add-StepWarning -Item 'WindowsTerminal.Remove' -Message "Could not back up Microsoft Windows Terminal settings; it was left installed. $($_.Exception.Message)"
        return
    }

    try {
        foreach ($package in $installedPackages) {
            Remove-AppxPackage -Package ([string]$package.PackageFullName) -ErrorAction Stop
        }
        foreach ($package in $provisionedPackages) {
            Remove-AppxProvisionedPackage -Online -PackageName ([string]$package.PackageName) -ErrorAction Stop | Out-Null
        }

        $remainingInstalled = @(Get-AppxPackage -Name 'Microsoft.WindowsTerminal' -ErrorAction Stop)
        $remainingProvisioned = @(Get-AppxProvisionedPackage -Online -ErrorAction Stop |
            Where-Object { $_.DisplayName -eq 'Microsoft.WindowsTerminal' })
        if ($remainingInstalled.Count -eq 0 -and $remainingProvisioned.Count -eq 0) {
            Show-Success -Message "Microsoft Windows Terminal removed."
        } else {
            Add-StepWarning -Item 'WindowsTerminal.Remove' -Message "Microsoft Windows Terminal removal did not verify (user packages=$($remainingInstalled.Count), provisioned packages=$($remainingProvisioned.Count))."
        }
    } catch {
        Add-StepWarning -Item 'WindowsTerminal.Remove' -Message "Failed to remove Microsoft Windows Terminal: $($_.Exception.Message)"
    }
}

function Set-ProtectedInstallerAcl {
    param([Parameter(Mandatory)][string]$Path)
    $adminsSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Installer path is a reparse point: $Path" }
    $acl = New-ProtectedInstallerSecurity -Directory ([bool]$item.PSIsContainer)
    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    $level = if ($item.PSIsContainer) { '(OI)(CI)H' } else { 'H' }
    $icacls = Invoke-NativeCommandWithExitCode -Command {
        & icacls.exe $Path /setintegritylevel $level /q | Out-Null
    }
    if ($icacls.ExitCode -ne 0) { throw "Could not set High integrity on installer path: $Path" }

    $verified = Get-Acl -LiteralPath $Path
    if ($verified.GetOwner([Security.Principal.SecurityIdentifier]).Value -ne $adminsSid.Value -or
        -not $verified.AreAccessRulesProtected) {
        throw "Could not protect installer path: $Path"
    }
}

function New-ProtectedInstallerDirectory {
    param(
        [string]$Parent = $env:ProgramData,
        [string]$Prefix = 'CiEnvironmentInstaller'
    )
    $path = Join-Path $Parent ("{0}-{1}" -f $Prefix, ([guid]::NewGuid().ToString('N')))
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

function Get-InstallerLogPath {
    param([Parameter(Mandatory)][string]$Name)
    if (-not $script:InstallerLogDir) {
        $script:InstallerLogDir = if ([string]::IsNullOrWhiteSpace($env:CI_ENV_STEP_LOG_DIR)) {
            New-ProtectedInstallerDirectory -Prefix 'CiEnvironmentLogs'
        } else {
            Get-ValidatedOrchestratorArtifactPath -Path $env:CI_ENV_STEP_LOG_DIR
        }
        if (-not (Test-Path -LiteralPath $script:InstallerLogDir)) {
            throw "Installer log directory does not exist: $script:InstallerLogDir"
        }
        Set-ProtectedInstallerAcl -Path $script:InstallerLogDir
    }
    $safeName = $Name -replace '[^A-Za-z0-9._-]', '_'
    return New-ProtectedInstallerFile -Directory $script:InstallerLogDir -Name ("{0}-{1:yyyyMMddHHmmssfff}.log" -f $safeName, (Get-Date))
}

function Test-InstalledApplication {
    param([Parameter(Mandatory)][string]$DisplayNamePattern)
    $uninstallPaths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    return $null -ne (Get-ItemProperty -Path $uninstallPaths -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -like $DisplayNamePattern } |
        Select-Object -First 1)
}

function Get-HostCpuArchitecture {
    try {
        $architecture = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToUpperInvariant()
        if ($architecture -in @('ARM64', 'X64', 'X86')) { return $architecture }
    } catch { }

    $environmentArchitecture = if ($env:PROCESSOR_ARCHITEW6432) {
        $env:PROCESSOR_ARCHITEW6432
    } else {
        $env:PROCESSOR_ARCHITECTURE
    }
    switch -Regex ($environmentArchitecture) {
        '^(?i:ARM64)$' { return 'ARM64' }
        '^(?i:AMD64|X64)$' { return 'X64' }
        '^(?i:X86)$' { return 'X86' }
    }
    throw "Could not determine the host CPU architecture from '$environmentArchitecture'."
}

function Get-NativeProgramFilesPath {
    if (-not [string]::IsNullOrWhiteSpace($env:ProgramW6432)) {
        return [IO.Path]::GetFullPath($env:ProgramW6432).TrimEnd('\')
    }
    if ([string]::IsNullOrWhiteSpace($env:ProgramFiles)) {
        throw 'Could not resolve Program Files.'
    }
    return [IO.Path]::GetFullPath($env:ProgramFiles).TrimEnd('\')
}

function Get-PeFileArchitecture {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "PE file not found: $Path"
    }
    $stream = [IO.File]::Open(
        $Path,
        [IO.FileMode]::Open,
        [IO.FileAccess]::Read,
        ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    )
    try {
        $reader = [IO.BinaryReader]::new($stream, [Text.Encoding]::ASCII, $true)
        try {
            if ($stream.Length -lt 64 -or $reader.ReadUInt16() -ne 0x5A4D) {
                throw "File is not a valid PE executable: $Path"
            }
            $stream.Position = 0x3C
            $peOffset = $reader.ReadInt32()
            if ($peOffset -lt 0 -or $peOffset -gt ($stream.Length - 6)) {
                throw "PE header offset is invalid: $Path"
            }
            $stream.Position = $peOffset
            if ($reader.ReadUInt32() -ne 0x00004550) {
                throw "PE signature is invalid: $Path"
            }
            $machine = $reader.ReadUInt16()
            switch ($machine) {
                0x014C { return 'X86' }
                0x8664 { return 'X64' }
                0xAA64 { return 'ARM64' }
                0x01C0 { return 'ARM' }
                default { throw "Unsupported PE machine value 0x$($machine.ToString('X4')): $Path" }
            }
        } finally {
            $reader.Dispose()
        }
    } finally {
        $stream.Dispose()
    }
}

function Invoke-VerifiedHttpsDownload {
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string[]]$AllowedHosts,
        [int]$MaxRedirects = 5
    )
    $current = [uri]$Uri
    for ($hop = 0; $hop -le $MaxRedirects; $hop++) {
        if (-not $current.IsAbsoluteUri -or $current.Scheme -ine 'https') {
            throw "Download URI is not HTTPS: $current"
        }
        if ($AllowedHosts -notcontains $current.Host) {
            throw "Download host '$($current.Host)' is not allowed."
        }

        $request = [Net.HttpWebRequest]::Create($current)
        $request.AllowAutoRedirect = $false
        $request.Method = 'GET'
        $request.UserAgent = 'Ci.Environment'
        $request.Timeout = 30000
        $request.ReadWriteTimeout = 30000
        $response = $null
        try {
            try {
                $response = [Net.HttpWebResponse]$request.GetResponse()
            } catch [Net.WebException] {
                if ($_.Exception.Response -is [Net.HttpWebResponse]) {
                    $response = [Net.HttpWebResponse]$_.Exception.Response
                } else {
                    throw
                }
            }
            $status = [int]$response.StatusCode
            if ($status -in @(301, 302, 303, 307, 308)) {
                $location = $response.Headers['Location']
                if ([string]::IsNullOrWhiteSpace($location)) {
                    throw "Redirect from '$current' did not include Location."
                }
                $current = [uri]::new($current, $location)
                continue
            }
            if ($status -ne 200) {
                throw "Download returned HTTP $status from '$current'."
            }

            $inputStream = $response.GetResponseStream()
            $outputStream = $null
            try {
                $outputStream = [IO.File]::Open(
                    $Destination,
                    [IO.FileMode]::Create,
                    [IO.FileAccess]::Write,
                    [IO.FileShare]::None
                )
                $buffer = [byte[]]::new(81920)
                while (($count = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $outputStream.Write($buffer, 0, $count)
                }
                $outputStream.Flush($true)
            } finally {
                if ($inputStream) { $inputStream.Dispose() }
                if ($outputStream) { $outputStream.Dispose() }
            }
            Set-ProtectedInstallerAcl -Path $Destination
            return $current
        } finally {
            if ($response) { $response.Dispose() }
        }
    }
    throw "Download exceeded $MaxRedirects redirects: $Uri"
}

# GDI 字型 API。安裝後呼叫 AddFontResourceW，讓字型不必登出／重開機就能在本次工作階段使用；
# WM_FONTCHANGE 廣播則讓已在執行中的應用程式刷新自己的字型快取。
# 以 -as [type] 做守衛，重複執行時不會因為型別已存在而拋錯。
if (-not ('CiEnvironment.FontApi' -as [type])) {
    Add-Type -Namespace CiEnvironment -Name FontApi -MemberDefinition @'
[DllImport("gdi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern int AddFontResourceW(string lpFileName);

[DllImport("user32.dll", CharSet = CharSet.Auto)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam, uint fuFlags, uint uTimeout, out IntPtr lpdwResult);
'@
}

function Install-FontFile {
    # 以「確定性、同步」的方式安裝字型：複製到 %WINDIR%\Fonts、寫入 HKLM 字型登錄檔，
    # 再用 AddFontResourceW 讓字型在本次工作階段立即可用。
    #
    # 不用 Shell.Application.CopyHere 的原因（兩者都會造成無法驗證的安裝）：
    #   1. 它是非同步的，官方文件明載不提供任何完成通知，因此安裝後立刻驗證會有 race。
    #      https://learn.microsoft.com/en-us/windows/win32/shell/folder-copyhere
    #   2. 失敗時完全靜默 —— 傳入無效路徑（例如 iex 下 $PSScriptRoot 為空所產生的 "\Foo.ttf"）
    #      只會 no-op，腳本卻仍會往下報成功。
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Font file not found: $Path" }
    $fullPath = (Resolve-Path -LiteralPath $Path).ProviderPath

    Add-Type -AssemblyName PresentationCore -ErrorAction Stop
    $glyphTypeface = New-Object System.Windows.Media.GlyphTypeface ([Uri]$fullPath)
    # Win32FamilyNames/Win32FaceNames 只包含字型 name table 裡實際存在的語系。實測本 repo
    # 這 28 個字型，InvariantCulture 一個都查不到、全部要靠 en-US，所以不能只查一種語系：
    # 依序嘗試 Invariant → en-US → 字典裡第一個非空值，避免因語系不合就整個安裝失敗。
    $invariant = [System.Globalization.CultureInfo]::InvariantCulture
    $english = [System.Globalization.CultureInfo]::GetCultureInfo('en-us')
    $family = $glyphTypeface.Win32FamilyNames[$invariant]
    if (-not $family) { $family = $glyphTypeface.Win32FamilyNames[$english] }
    if (-not $family) { $family = $glyphTypeface.Win32FamilyNames.Values | Where-Object { $_ } | Select-Object -First 1 }
    $face = $glyphTypeface.Win32FaceNames[$invariant]
    if (-not $face) { $face = $glyphTypeface.Win32FaceNames[$english] }
    if (-not $face) { $face = $glyphTypeface.Win32FaceNames.Values | Where-Object { $_ } | Select-Object -First 1 }
    if ([string]::IsNullOrWhiteSpace($family)) { throw "Could not read the Win32 family name from: $fullPath" }
    if ([string]::IsNullOrWhiteSpace($face)) { $face = 'Regular' }

    # 登錄檔值名稱沿用 Windows 內建字型安裝器的慣例：Regular 面「省略」face 名稱
    # （例如 "Arial (TrueType)"、"FiraCode Nerd Font Mono (TrueType)"），其餘面才附上
    # （例如 "Arial Bold (TrueType)"）。注意 Chocolatey 的 nerd-fonts-* 套件改採保留
    # "Regular" 的寫法（"Hack Nerd Font Mono Regular (TrueType)"），所以
    # Test-FontFaceInstalled 兩種形式都會比對。
    $fileName = [IO.Path]::GetFileName($fullPath)
    $typeSuffix = if ([IO.Path]::GetExtension($fullPath) -ieq '.otf') { '(OpenType)' } else { '(TrueType)' }
    $valueName = if ($face -eq 'Regular') { "$family $typeSuffix" } else { "$family $face $typeSuffix" }
    $destination = Join-Path $env:WINDIR "Fonts\$fileName"

    # 覆寫失敗時「絕對不能」只因為目的檔存在就當作成功：那會用「新下載檔的 metadata」
    # 去註冊一個「內容不同的舊檔案」，並對舊檔呼叫 AddFontResourceW，最後還回報安裝成功。
    # 只有在來源與目的內容完全相同（SHA-256 相符，代表同一份字型已安裝且正在使用中而被鎖定）
    # 時，才可以接受覆寫失敗並繼續 —— 這也維持了可重複執行。
    $destinationExisted = Test-Path -LiteralPath $destination -PathType Leaf
    try {
        Copy-Item -LiteralPath $fullPath -Destination $destination -Force -ErrorAction Stop
    } catch {
        if (-not $destinationExisted) {
            throw "Could not place the font file at '$destination': $($_.Exception.Message)"
        }
        # 目的檔可能正被 GDI 開啟中，所以要用允許共用的方式讀取來計算雜湊
        # （Get-FileHash 的共用模式較嚴格，對載入中的字型會直接失敗）。
        $sourceHash = (Get-FileHash -LiteralPath $fullPath -Algorithm SHA256).Hash
        $destinationHash = $null
        try {
            $destinationStream = [IO.File]::Open(
                $destination, [IO.FileMode]::Open, [IO.FileAccess]::Read,
                ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try {
                $sha256 = [Security.Cryptography.SHA256]::Create()
                try {
                    $destinationHash = [BitConverter]::ToString($sha256.ComputeHash($destinationStream)).Replace('-', '')
                } finally { $sha256.Dispose() }
            } finally { $destinationStream.Dispose() }
        } catch {
            $destinationHash = $null
        }
        if (-not $destinationHash) {
            throw "A font file already exists at '$destination', could not be replaced, and could not be read to confirm it is identical: $($_.Exception.Message)"
        }
        if ($sourceHash -ne $destinationHash) {
            throw "A different font file is already installed at '$destination' and could not be replaced (it is most likely in use): $($_.Exception.Message)"
        }
    }
    if (-not (Test-Path -LiteralPath $destination -PathType Leaf)) {
        throw "Could not place the font file at: $destination"
    }

    # 位於 %WINDIR%\Fonts 的字型，登錄檔慣例只存檔名而非完整路徑。
    New-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts' `
        -Name $valueName -Value $fileName -PropertyType String -Force -ErrorAction Stop | Out-Null

    # AddFontResourceW 回傳「加入的字型數」，0 代表失敗。檔案與登錄檔此時都已就位，
    # 所以這不算安裝失敗 —— 只是要重新登入才會生效。
    if ([CiEnvironment.FontApi]::AddFontResourceW($destination) -le 0) {
        Show-Info -Message "Registered '$valueName' but it could not be loaded into the current session; it will be available after the next sign-in." -Emoji "ℹ️"
    }
    return $valueName
}

function Install-FontSet {
    # 安裝一組字型檔，逐檔隔離失敗，並把結果彙整成一則 Add-StepWarning。
    # 回傳失敗描述的陣列（全部成功時為空）。
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string[]]$Paths
    )
    $failures = @()
    foreach ($fontPath in $Paths) {
        try {
            [void](Install-FontFile -Path $fontPath)
        } catch {
            $failures += "$([IO.Path]::GetFileName($fontPath)): $($_.Exception.Message)"
        }
    }
    if ($failures.Count -gt 0) {
        Add-StepWarning -Item "Fonts.$Label" -Message "$($failures.Count)/$($Paths.Count) $Label font file(s) could not be installed -> $($failures -join '; ')"
    }
    return $failures
}

function Test-FontFaceInstalled {
    # 判斷某個 Win32 字型家族名稱（例如 "FiraCode Nerd Font Mono"）是否真的可被解析。
    # 這正是 Windows Terminal / VS Code 解析 font face 的依據；若字型不存在，兩者會靜默回退到
    # 內建字型（Cascadia Mono），Starship 的 Nerd Font 圖示就會變成空白或缺字方塊。
    param([Parameter(Mandatory)][string]$FaceName)

    # 1) WPF 的字型列舉是最權威的比對（與 DirectWrite 同一份字型集合）。
    try {
        Add-Type -AssemblyName PresentationCore -ErrorAction Stop
        $families = [System.Windows.Media.Fonts]::SystemFontFamilies | ForEach-Object { $_.Source }
        if ($families -contains $FaceName) { return $true }
    } catch {
        # PresentationCore 不可用（如 Server Core）時，改由下方登錄檔判斷。
    }

    # 2) WPF 的字型集合是 per-process 快取，本次執行中剛安裝的字型不會出現在上面的列舉裡，
    #    因此仍需查登錄檔。兩種安裝器命名慣例都要比對（Regular 面可能省略或保留 "Regular"）。
    foreach ($hive in @(
            'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts',
            'HKCU:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts')) {
        if (-not (Test-Path -LiteralPath $hive)) { continue }
        $valueNames = (Get-ItemProperty -LiteralPath $hive -ErrorAction SilentlyContinue).PSObject.Properties.Name
        if ($valueNames -contains "$FaceName (TrueType)" -or $valueNames -contains "$FaceName Regular (TrueType)") {
            return $true
        }
    }

    return $false
}

function Get-WingetExecutable {
    $appInstallers = @(Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction SilentlyContinue |
        Sort-Object @{ Expression = {
            try { [version]$_.Version } catch { [version]'0.0' }
        }; Descending = $true })
    foreach ($appInstaller in $appInstallers) {
        if ([string]::IsNullOrWhiteSpace([string]$appInstaller.InstallLocation)) { continue }
        $candidate = Join-Path $appInstaller.InstallLocation 'winget.exe'
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }

    throw 'The physical winget.exe from Microsoft.DesktopAppInstaller was not found.'
}

function Wait-WingetReady {
    $lastError = 'winget did not return a stable version.'
    for ($attempt = 1; $attempt -le 6; $attempt++) {
        try {
            $firstPath = Get-WingetExecutable
            $first = Invoke-NativeCommandWithExitCode -Command { & $firstPath --version 2>$null }
            $firstVersion = $first.Output | Where-Object {
                -not [string]::IsNullOrWhiteSpace([string]$_)
            } | Select-Object -First 1
            Start-Sleep -Seconds 2
            $secondPath = Get-WingetExecutable
            $second = Invoke-NativeCommandWithExitCode -Command { & $secondPath --version 2>$null }
            $secondVersion = $second.Output | Where-Object {
                -not [string]::IsNullOrWhiteSpace([string]$_)
            } | Select-Object -First 1
            # App Installer may finish an update between checks. Use the newly resolved physical
            # executable when it runs successfully instead of requiring the old path/version to match.
            if ($second.ExitCode -eq 0 -and (Test-Path -LiteralPath $secondPath) -and
                -not [string]::IsNullOrWhiteSpace([string]$secondVersion)) {
                return $secondPath
            }
            $lastError = "WinGet readiness check failed (first: exit $($first.ExitCode), version '$firstVersion', path '$firstPath'; second: exit $($second.ExitCode), version '$secondVersion', path '$secondPath')."
        } catch {
            $lastError = $_.Exception.Message
        }
        if ($attempt -lt 6) { Start-Sleep -Seconds 5 }
    }
    throw $lastError
}

function Wait-MsiIdle {
    param([int]$TimeoutSeconds = 300)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $mutex = $null
        $acquired = $false
        try {
            $mutex = [Threading.Mutex]::OpenExisting('Global\_MSIExecute')
            try {
                $acquired = $mutex.WaitOne(1000)
            } catch [Threading.AbandonedMutexException] {
                $acquired = $true
            }
            if ($acquired) {
                $mutex.ReleaseMutex()
                return $true
            }
        } catch [Threading.WaitHandleCannotBeOpenedException] {
            return $true
        } catch {
            # Access can be transient while Windows Installer changes owners; retry until timeout.
        } finally {
            if ($mutex) { $mutex.Dispose() }
        }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)
    return $false
}

function Invoke-ProcessWithTimeout {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [Parameter(Mandatory)][int]$TimeoutMilliseconds
    )
    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $FilePath
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    foreach ($argument in $ArgumentList) {
        [void]$startInfo.ArgumentList.Add([string]$argument)
    }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        $stopwatch = [Diagnostics.Stopwatch]::StartNew()
        if (-not $process.Start()) {
            throw "Could not start process: $FilePath"
        }
        $standardOutput = $process.StandardOutput.ReadToEndAsync()
        $standardError = $process.StandardError.ReadToEndAsync()
        $remainingMilliseconds = [int][Math]::Max(
            1,
            $TimeoutMilliseconds - $stopwatch.ElapsedMilliseconds
        )
        if (-not $process.WaitForExit($remainingMilliseconds)) {
            $timeoutMessage = "Process timed out after $TimeoutMilliseconds milliseconds: $FilePath"
            if (-not $process.HasExited) {
                try {
                    $process.Kill($true)
                } catch {
                    $timeoutMessage += " Termination of the process tree failed: $($_.Exception.Message)"
                }
            }
            throw $timeoutMessage
        }
        $remainingMilliseconds = $TimeoutMilliseconds - $stopwatch.ElapsedMilliseconds
        if ($remainingMilliseconds -le 0 -or
            -not [Threading.Tasks.Task]::WaitAll(
                [Threading.Tasks.Task[]]@($standardOutput, $standardError),
                [int]$remainingMilliseconds
            )) {
            throw "Process output capture timed out after $TimeoutMilliseconds milliseconds: $FilePath"
        }
        return [pscustomobject]@{
            Output = @(
                $standardOutput.GetAwaiter().GetResult()
                $standardError.GetAwaiter().GetResult()
            )
            ExitCode = $process.ExitCode
        }
    } finally {
        $process.Dispose()
    }
}

function Invoke-WingetListWithTimeout {
    param(
        [Parameter(Mandatory)][string]$WingetPath,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][int]$TimeoutMilliseconds
    )
    return Invoke-ProcessWithTimeout -FilePath $WingetPath -ArgumentList @(
        'list', '--id', $Id, '--exact',
        '--accept-source-agreements', '--disable-interactivity'
    ) -TimeoutMilliseconds $TimeoutMilliseconds
}

function Invoke-WingetVerificationWithTimeout {
    param(
        [Parameter(Mandatory)][scriptblock]$Verify,
        [Parameter(Mandatory)][int]$TimeoutMilliseconds
    )
    $initialization = @()
    $installedApplication = Get-Command Test-InstalledApplication -CommandType Function `
        -ErrorAction SilentlyContinue
    if ($installedApplication) {
        $initialization += "function Test-InstalledApplication {`n$($installedApplication.Definition)`n}"
    }
    $peArchitecture = Get-Command Get-PeFileArchitecture -CommandType Function `
        -ErrorAction SilentlyContinue
    if ($peArchitecture) {
        $initialization += "function Get-PeFileArchitecture {`n$($peArchitecture.Definition)`n}"
    }
    $nativeProgramFiles = Get-Command Get-NativeProgramFilesPath -CommandType Function `
        -ErrorAction SilentlyContinue
    if ($nativeProgramFiles) {
        $initialization += "function Get-NativeProgramFilesPath {`n$($nativeProgramFiles.Definition)`n}"
    }
    $nativePreference = if ($PSNativeCommandUseErrorActionPreference) { '$true' } else { '$false' }
    $initialization += @"
Set-Variable -Name PSNativeCommandUseErrorActionPreference -Scope Global -Value $nativePreference
"@
    $encodedVerify = [Convert]::ToBase64String(
        [Text.Encoding]::UTF8.GetBytes($Verify.ToString())
    )
    $command = @"
$($initialization -join "`n")
try {
    `$verify = [scriptblock]::Create(
        [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$encodedVerify'))
    )
    if ([bool](& `$verify)) { exit 0 } else { exit 1 }
} catch {
    exit 2
}
"@
    $encodedCommand = [Convert]::ToBase64String(
        [Text.Encoding]::Unicode.GetBytes($command)
    )
    try {
        $verification = Invoke-ProcessWithTimeout `
            -FilePath (Join-Path $PSHOME 'pwsh.exe') `
            -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive',
                '-EncodedCommand', $encodedCommand
            ) `
            -TimeoutMilliseconds $TimeoutMilliseconds
        return $verification.ExitCode -eq 0
    } catch {
        return $false
    }
}

function Test-WingetPackagePresent {
    param(
        [Parameter(Mandatory)][string]$WingetPath,
        [Parameter(Mandatory)][string]$Id,
        [string]$AppxName,
        [scriptblock]$Verify,
        [int]$TimeoutMilliseconds = 10000
    )
    if ($Verify) {
        return Invoke-WingetVerificationWithTimeout -Verify $Verify `
            -TimeoutMilliseconds $TimeoutMilliseconds
    }
    if ($AppxName) {
        return $null -ne (Get-AppxPackage -Name $AppxName -ErrorAction SilentlyContinue | Select-Object -First 1)
    }

    $stopwatch = [Diagnostics.Stopwatch]::StartNew()
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $remainingMilliseconds = $TimeoutMilliseconds - $stopwatch.ElapsedMilliseconds
        if ($remainingMilliseconds -le 0) { break }
        try {
            if ([string]::IsNullOrWhiteSpace($WingetPath) -or -not (Test-Path -LiteralPath $WingetPath)) {
                $WingetPath = Get-WingetExecutable
            }
            $list = Invoke-WingetListWithTimeout -WingetPath $WingetPath -Id $Id `
                -TimeoutMilliseconds ([int][Math]::Max(1, $remainingMilliseconds))
            $stopwatch.Stop()
            return $list.ExitCode -eq 0 -and (($list.Output -join "`n") -match [regex]::Escape($Id))
        } catch {
            $WingetPath = $null
            if ($attempt -lt 2) {
                $remainingMilliseconds = $TimeoutMilliseconds - $stopwatch.ElapsedMilliseconds
                if ($remainingMilliseconds -le 0) { break }
                Start-Sleep -Milliseconds ([int][Math]::Min(2000, $remainingMilliseconds))
            }
        }
    }
    $stopwatch.Stop()
    return $false
}

function Wait-WingetPackagePresent {
    param(
        [Parameter(Mandatory)][string]$WingetPath,
        [Parameter(Mandatory)][string]$Id,
        [string]$AppxName,
        [scriptblock]$Verify,
        [int]$TimeoutSeconds = 30,
        [int]$PollIntervalMilliseconds = 5000
    )
    $timeoutMilliseconds = [long]$TimeoutSeconds * 1000
    $stopwatch = [Diagnostics.Stopwatch]::StartNew()
    while ($stopwatch.ElapsedMilliseconds -lt $timeoutMilliseconds) {
        $remainingMilliseconds = $timeoutMilliseconds - $stopwatch.ElapsedMilliseconds
        $queryTimeoutMilliseconds = [int][Math]::Min(
            5000,
            [Math]::Max(1, [Math]::Ceiling($remainingMilliseconds))
        )
        if (Test-WingetPackagePresent -WingetPath $WingetPath -Id $Id -AppxName $AppxName `
            -Verify $Verify -TimeoutMilliseconds $queryTimeoutMilliseconds) {
            $stopwatch.Stop()
            return $true
        }
        $remainingMilliseconds = $timeoutMilliseconds - $stopwatch.ElapsedMilliseconds
        if ($remainingMilliseconds -le 0) { break }
        $delayMilliseconds = [int][Math]::Min(
            $PollIntervalMilliseconds,
            [Math]::Max(1, [Math]::Ceiling($remainingMilliseconds))
        )
        Start-Sleep -Milliseconds $delayMilliseconds
    }
    $stopwatch.Stop()
    return $false
}

# Install a package via the physical App Installer executable, suppress native progress noise,
# retry genuine failures once, and count success only after an independent presence check.
function Install-WingetPackage {
    param(
        [Parameter(Mandatory)][string]$Id,
        [string]$Source = "winget",
        [string]$Version,
        [string]$Custom,
        [string]$Scope,
        [string]$InstallerType,
        [string]$Architecture,
        [string]$AppxName,
        [scriptblock]$Verify,
        [switch]$Force,
        [int]$TimeoutSeconds = 0
    )
    $script:WingetIndex = [int]$script:WingetIndex + 1
    Show-Info -Message "[$script:WingetIndex] Ensuring $Id is installed..." -Emoji "⏳"

    try {
        $wingetPath = Wait-WingetReady
        if (-not $Force -and
            (Test-WingetPackagePresent -WingetPath $wingetPath -Id $Id -AppxName $AppxName -Verify $Verify)) {
            Show-Info -Message "$Id is already installed; skipping." -Emoji "⏭️"
            return
        }
    } catch {
        $message = "Could not prepare WinGet for ${Id}: $($_.Exception.Message)"
        Add-StepWarning -Item $Id -Message $message
        $global:WingetFailures += $Id
        return
    }

    $wingetArgs = @(
        "install", "--id", $Id, "--exact", "--source", $Source,
        "--silent", "--accept-package-agreements", "--accept-source-agreements",
        "--disable-interactivity"
    )
    if ($Version) { $wingetArgs += @("--version", $Version) }
    if ($Custom)  { $wingetArgs += @("--custom", $Custom) }
    if ($Scope) { $wingetArgs += @("--scope", $Scope) }
    if ($InstallerType) { $wingetArgs += @("--installer-type", $InstallerType) }
    if ($Architecture) { $wingetArgs += @("--architecture", $Architecture) }
    if ($Force) { $wingetArgs += "--force" }

    # A WinGet completion/reboot HRESULT is not proof that an asynchronous installer is already
    # visible, while registration-only HRESULTs prove that another install attempt would overlap or
    # repeat an existing/unusable uninstall registration rather than make progress.
    $installerCompletedCodes = @(0, 1641, 3010, -1978334967, -1978334965)
    $existingRegistrationCodes = @(
        -1978335189, -1978335153, -1978335135, -1978335090, -1978334963
    )
    $deferredInstallCodes = @(-1978334966, -1978334974)
    $wingetExitCode = $null
    $lastLogPath = $null
    $lastErrorMessage = $null
    $retrySuppressedReason = $null
    $retryErrorMessage = $null
    $warningStatus = if ($Force -or $TimeoutSeconds -gt 0) { 'manual_action_required' } else { 'failed' }
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        if (-not (Wait-MsiIdle)) {
            if ($attempt -eq 1) {
                $lastErrorMessage = 'Windows Installer remained busy for five minutes.'
            } else {
                $retryErrorMessage = "retry attempt $attempt did not start (Windows Installer remained busy for five minutes)"
            }
            break
        }

        try {
            $wingetPath = Wait-WingetReady
        } catch {
            if ($attempt -eq 1) {
                $lastErrorMessage = "Could not prepare WinGet for attempt ${attempt}: $($_.Exception.Message)"
            } else {
                $retryErrorMessage = "retry attempt $attempt did not start: $($_.Exception.Message)"
            }
            break
        }

        $attemptLogPath = $null
        try {
            $attemptLogPath = Get-InstallerLogPath -Name "winget-$Id-attempt-$attempt"
        } catch {
            if ($attempt -eq 1) {
                $lastErrorMessage = "Could not prepare the attempt 1 WinGet log: $($_.Exception.Message)"
            } else {
                $retryErrorMessage = "retry attempt $attempt did not start: could not prepare its WinGet log ($($_.Exception.Message))"
            }
            if ($attempt -lt 2) {
                Show-Warning -Message "$Id could not start because its WinGet log could not be prepared; retrying once after a short delay."
                Start-Sleep -Seconds 10
                continue
            }
            break
        }

        if ($attempt -gt 1 -and (Test-WingetPackagePresent -WingetPath $wingetPath -Id $Id `
            -AppxName $AppxName -Verify $Verify)) {
            Show-Success -Message "$Id is installed and verified."
            return
        }

        try {
            if ($TimeoutSeconds -gt 0) {
                $install = Invoke-ProcessWithTimeout -FilePath $wingetPath `
                    -ArgumentList $wingetArgs `
                    -TimeoutMilliseconds ($TimeoutSeconds * 1000)
                Set-Content -LiteralPath $attemptLogPath `
                    -Value (($install.Output | ForEach-Object { [string]$_ }) -join [Environment]::NewLine) `
                    -Encoding utf8
            } else {
                $install = Invoke-NativeCommandWithExitCode -Command {
                    & $wingetPath @wingetArgs *> $attemptLogPath
                }
            }
        } catch {
            if ($_.Exception.Message -match 'timed out|output capture timed out') {
                Set-Content -LiteralPath $attemptLogPath -Value $_.Exception.Message -Encoding utf8
                $retrySuppressedReason = "$Id WinGet operation timed out after $TimeoutSeconds seconds; state may be unknown, so no retry was attempted"
                $lastLogPath = $attemptLogPath
                $warningStatus = 'manual_action_required'
                break
            }
            if (Test-WingetPackagePresent -WingetPath $wingetPath -Id $Id -AppxName $AppxName -Verify $Verify) {
                Show-Success -Message "$Id is installed and verified."
                return
            }
            if ($attempt -eq 1) {
                $lastErrorMessage = $_.Exception.Message
            } else {
                $retryErrorMessage = "retry attempt $attempt did not return an exit code ($($_.Exception.Message))"
            }
            if ($attempt -lt 2) {
                Show-Warning -Message "$Id could not complete WinGet attempt $attempt ($($_.Exception.Message)); retrying once after a short delay. Log: $attemptLogPath"
                Start-Sleep -Seconds 10
                continue
            }
            break
        }

        $wingetExitCode = $install.ExitCode
        $lastLogPath = $attemptLogPath
        $lastErrorMessage = $null

        if ($existingRegistrationCodes -contains $wingetExitCode) {
            $retrySuppressedReason = "WinGet returned existing-registration or installer-technology code $wingetExitCode, but presence must be reconciled manually; skipped retry so a stale uninstall entry or EXE/MSIX type mismatch is not treated as a successful install"
            $warningStatus = 'manual_action_required'
            break
        }

        if ($deferredInstallCodes -contains $wingetExitCode) {
            $retrySuppressedReason = "WinGet returned deferred-install code $wingetExitCode; skipped retry because a reboot is required first or another installation is still in progress"
            $warningStatus = 'manual_action_required'
            break
        }

        if ($installerCompletedCodes -contains $wingetExitCode) {
            if (Wait-WingetPackagePresent -WingetPath $wingetPath -Id $Id -AppxName $AppxName -Verify $Verify) {
                Show-Success -Message "$Id is installed and verified."
                return
            }
            $retrySuppressedReason = "WinGet returned completion code $wingetExitCode, but $Id was still not present after 30 seconds; skipped retry to avoid overlapping an asynchronous installer or initiated reboot"
            break
        }

        if (Test-WingetPackagePresent -WingetPath $wingetPath -Id $Id -AppxName $AppxName -Verify $Verify) {
            Show-Success -Message "$Id is installed and verified."
            return
        }

        if ($attempt -lt 2) {
            $codeText = if ($null -eq $wingetExitCode) { $lastErrorMessage } else { "exit $wingetExitCode" }
            Show-Warning -Message "$Id was not verified after WinGet $codeText; retrying once after a short delay. Log: $lastLogPath"
            Start-Sleep -Seconds 10
        }
    }

    $classification = if ($retrySuppressedReason) {
        $retrySuppressedReason
    } elseif ($null -ne $wingetExitCode) {
        "WinGet exited $wingetExitCode and presence verification failed"
    } else {
        "WinGet failed ($lastErrorMessage) and presence verification failed"
    }
    if (-not [string]::IsNullOrWhiteSpace($retryErrorMessage)) {
        $classification += "; $retryErrorMessage"
    }
    Add-StepWarning -Item $Id -Status $warningStatus -Message "${classification}. Log: $lastLogPath"
    $global:WingetFailures += $Id
}

function Test-ChocoPackagePresent {
    param([Parameter(Mandatory)][string]$Id)
    $version = Invoke-NativeCommandWithExitCode -Command { & choco --version 2>$null }
    $versionText = $version.Output | Where-Object {
        -not [string]::IsNullOrWhiteSpace([string]$_)
    } | Select-Object -First 1
    if ($version.ExitCode -ne 0) {
        throw "Could not determine the installed Chocolatey version (exit $($version.ExitCode))."
    }
    $majorVersion = 0
    if (-not [int]::TryParse(([string]$versionText -split '\.')[0], [ref]$majorVersion)) {
        throw "Could not determine the installed Chocolatey version from '$versionText'."
    }
    $arguments = @('list', $Id, '--exact', '--limit-output')
    if ($majorVersion -lt 2) { $arguments += '--local-only' }
    $list = Invoke-NativeCommandWithExitCode -Command { & choco @arguments 2>&1 }
    return $list.ExitCode -eq 0 -and (($list.Output -join "`n") -match "(?im)^$([regex]::Escape($Id))\|")
}

# Install a package via Chocolatey with the same continue-on-failure + progress + aggregation
# behavior as Install-WingetPackage. Reboot-required exit codes (1641/3010) count as success.
function Install-ChocoPackage {
    param(
        [Parameter(Mandatory)][string]$Id,
        [string[]]$ExtraArgs
    )
    $script:ChocoIndex = [int]$script:ChocoIndex + 1
    Show-Info -Message "[$script:ChocoIndex] Ensuring (choco) $Id is installed..." -Emoji "⏳"
    try {
        $alreadyInstalled = Test-ChocoPackagePresent -Id $Id
    } catch {
        Add-StepWarning -Item $Id -Message "Could not query Chocolatey package state for ${Id}: $($_.Exception.Message)"
        $global:ChocoFailures += $Id
        return
    }
    if ($alreadyInstalled) {
        Show-Info -Message "$Id is already installed; skipping." -Emoji "⏭️"
        return
    }

    $chocoArgs = @("install", $Id, "-y", "--no-progress", "--limit-output") + $ExtraArgs
    $logPath = Get-InstallerLogPath -Name "choco-$Id"
    try {
        $install = Invoke-NativeCommandWithExitCode -Command { & choco @chocoArgs *> $logPath }
        $exitCode = $install.ExitCode
        if (@(0, 1641, 3010) -contains $exitCode -and (Test-ChocoPackagePresent -Id $Id)) {
            Show-Success -Message "$Id is installed and verified."
        } else {
            Add-StepWarning -Item $Id -Message "Chocolatey exited $exitCode and $Id did not verify as installed. Log: $logPath"
            $global:ChocoFailures += $Id
        }
    } catch {
        Add-StepWarning -Item $Id -Message "Failed to install (choco) ${Id}: $($_.Exception.Message). Log: $logPath"
        $global:ChocoFailures += $Id
    }
}

function Test-TrustedProgramPath {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Root = (Get-NativeProgramFilesPath)
    )
    try {
        $fullPath = [IO.Path]::GetFullPath($Path)
        $fullRoot = [IO.Path]::GetFullPath($Root).TrimEnd('\')
        if (-not $fullPath.StartsWith($fullRoot + '\', [StringComparison]::OrdinalIgnoreCase) -and
            -not [string]::Equals($fullPath.TrimEnd('\'), $fullRoot, [StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }

        $trustedOwners = @(
            'S-1-5-32-544',
            'S-1-5-18',
            'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
        )
        $dangerousRights =
            [Security.AccessControl.FileSystemRights]::Write -bor
            [Security.AccessControl.FileSystemRights]::Delete -bor
            [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
            [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
            [Security.AccessControl.FileSystemRights]::TakeOwnership
        $current = $fullPath
        while ($true) {
            if (-not (Test-Path -LiteralPath $current)) { return $false }
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
            $acl = Get-Acl -LiteralPath $current -ErrorAction Stop
            $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
            if ($trustedOwners -notcontains $owner) { return $false }
            foreach ($ace in $acl.Access) {
                if ($ace.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or
                    $ace.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) {
                    continue
                }
                $rights = [Security.AccessControl.FileSystemRights]$ace.FileSystemRights
                if (($rights -band $dangerousRights) -eq 0) { continue }
                $sid = $ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value
                if ($trustedOwners -notcontains $sid) { return $false }
            }
            if ([string]::Equals(
                    $current.TrimEnd('\'),
                    $fullRoot,
                    [StringComparison]::OrdinalIgnoreCase
                )) {
                break
            }
            $parent = Split-Path -Parent $current
            if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $current) { return $false }
            $current = $parent
        }
        return $true
    } catch {
        return $false
    }
}

function Get-UninstallExecutablePath {
    param([Parameter(Mandatory)][string]$CommandLine)
    $command = $CommandLine.Trim()
    $candidate = $null
    if ($command.StartsWith('"')) {
        $closingQuote = $command.IndexOf('"', 1)
        if ($closingQuote -lt 2) { return $null }
        $candidate = $command.Substring(1, $closingQuote - 1)
    } elseif ($command -match '^(?<exe>.*?unins[^\\\s]*\.exe)(?:\s|$)') {
        $candidate = $Matches['exe']
    }
    if ([string]::IsNullOrWhiteSpace($candidate)) { return $null }
    try { return [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($candidate)) }
    catch { return $null }
}

function Get-GitArm64ReplacementPlan {
    $nativeProgramFiles = Get-NativeProgramFilesPath
    $gitRoot = Join-Path $nativeProgramFiles 'Git'
    $gitExe = Join-Path $gitRoot 'cmd\git.exe'
    if (-not (Test-Path -LiteralPath $gitExe -PathType Leaf)) {
        $registeredGit = @(Get-ItemProperty -Path @(
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
            ) -ErrorAction SilentlyContinue | Where-Object {
                $_.PSChildName -eq 'Git_is1' -or $_.DisplayName -eq 'Git'
            })
        $resolvedGit = Get-Command git -CommandType Application `
            -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($resolvedGit -or $registeredGit.Count -gt 0) {
            $evidence = @()
            if ($resolvedGit) { $evidence += "PATH=$($resolvedGit.Source)" }
            if ($registeredGit.Count -gt 0) {
                $evidence += "registrations=$($registeredGit.PSChildName -join ',')"
            }
            return [pscustomobject]@{
                State = 'other-existing'
                Force = $false
                Allowed = $false
                Path = $gitExe
                Reason = "Git exists outside the verified native Program Files path ($($evidence -join '; ')); WinGet was not allowed to auto-upgrade an unverified installation."
            }
        }
        return [pscustomobject]@{
            State = 'missing'
            Force = $false
            Allowed = $true
            Path = $gitExe
            Reason = 'Git is not installed in the native Program Files location.'
        }
    }

    $architecture = Get-PeFileArchitecture -Path $gitExe
    if ($architecture -eq 'ARM64') {
        return [pscustomobject]@{
            State = 'native'
            Force = $false
            Allowed = $true
            Path = $gitExe
            Reason = 'Git is already ARM64-native.'
        }
    }

    $reason = $null
    if (-not (Test-TrustedProgramPath -Path $gitExe)) {
        $reason = "The existing '$gitExe' is not in a trusted Program Files path."
    } else {
        $entryPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Git_is1'
        if (-not (Test-Path -LiteralPath $entryPath)) {
            $reason = "The required '$entryPath' registration is missing."
        } else {
            $entry = Get-ItemProperty -LiteralPath $entryPath -ErrorAction Stop
            $expectedRoot = [IO.Path]::GetFullPath($gitRoot).TrimEnd('\')
            $installLocation = if ($entry.InstallLocation) {
                [IO.Path]::GetFullPath([string]$entry.InstallLocation).TrimEnd('\')
            } else {
                $null
            }
            $appPath = if ($entry.PSObject.Properties['Inno Setup: App Path']) {
                [IO.Path]::GetFullPath([string]$entry.'Inno Setup: App Path').TrimEnd('\')
            } else {
                $null
            }
            if (-not [string]::Equals($installLocation, $expectedRoot, [StringComparison]::OrdinalIgnoreCase) -or
                -not [string]::Equals($appPath, $expectedRoot, [StringComparison]::OrdinalIgnoreCase)) {
                $reason = "Git uninstall registration does not point to '$expectedRoot'."
            } else {
                $uninstallExe = Get-UninstallExecutablePath -CommandLine ([string]$entry.UninstallString)
                $gitRootPrefix = $expectedRoot + '\'
                if ([string]::IsNullOrWhiteSpace($uninstallExe) -or
                    -not $uninstallExe.StartsWith($gitRootPrefix, [StringComparison]::OrdinalIgnoreCase) -or
                    [IO.Path]::GetFileName($uninstallExe) -notmatch '^unins[^\\]*\.exe$' -or
                    -not (Test-Path -LiteralPath $uninstallExe -PathType Leaf) -or
                    -not (Test-TrustedProgramPath -Path $uninstallExe)) {
                    $reason = "Git uninstall executable is missing, untrusted, or outside '$expectedRoot'."
                }
            }
        }
    }
    if ($reason) {
        return [pscustomobject]@{
            State = 'unsafe-existing'
            Force = $false
            Allowed = $false
            Path = $gitExe
            Reason = $reason
        }
    }
    return [pscustomobject]@{
        State = 'emulated'
        Force = $true
        Allowed = $true
        Path = $gitExe
        Reason = "Existing Git is $architecture and is safe to replace."
    }
}

function Test-WindowsPathAllowsTrustedWrite {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$AllowAuthenticatedCreateDirectoriesAtRoot
    )
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $trustedOwners = @(
            'S-1-5-32-544',
            'S-1-5-18',
            'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
        )
        if ($trustedOwners -notcontains $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value) {
            return $false
        }

        $dangerousRights =
            [Security.AccessControl.FileSystemRights]::Write -bor
            [Security.AccessControl.FileSystemRights]::Delete -bor
            [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
            [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
            [Security.AccessControl.FileSystemRights]::TakeOwnership
        foreach ($ace in $acl.Access) {
            if ($ace.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or
                $ace.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) {
                continue
            }
            $rights = [Security.AccessControl.FileSystemRights]$ace.FileSystemRights
            $dangerous = $rights -band $dangerousRights
            if ($dangerous -eq 0) { continue }
            $sid = $ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value
            if ($trustedOwners -contains $sid) { continue }
            if ($AllowAuthenticatedCreateDirectoriesAtRoot -and
                $sid -eq 'S-1-5-11' -and
                $dangerous -eq [Security.AccessControl.FileSystemRights]::CreateDirectories) {
                continue
            }
            return $false
        }
        return $true
    } catch {
        return $false
    }
}

function Test-TerraformDestinationSecurity {
    $nativeProgramFiles = Get-NativeProgramFilesPath
    $targetDirectory = Join-Path $nativeProgramFiles 'Terraform'
    $root = [IO.Path]::GetPathRoot($nativeProgramFiles)
    if (-not (Test-WindowsPathAllowsTrustedWrite -Path $root -AllowAuthenticatedCreateDirectoriesAtRoot)) {
        return $false
    }
    if (-not (Test-WindowsPathAllowsTrustedWrite -Path $nativeProgramFiles)) {
        return $false
    }
    if ((Test-Path -LiteralPath $targetDirectory) -and
        -not (Test-WindowsPathAllowsTrustedWrite -Path $targetDirectory)) {
        return $false
    }
    $targetExecutable = Join-Path $targetDirectory 'terraform.exe'
    if ((Test-Path -LiteralPath $targetExecutable) -and
        -not (Test-WindowsPathAllowsTrustedWrite -Path $targetExecutable)) {
        return $false
    }
    return $true
}

function Set-StandardProgramFilesAcl {
    param([Parameter(Mandatory)][string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Program Files target is a reparse point: $Path"
    }
    $adminsSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $systemSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
    $usersSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-545')
    $authenticatedUsersSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-11')
    $acl = if ($item.PSIsContainer) {
        [Security.AccessControl.DirectorySecurity]::new()
    } else {
        [Security.AccessControl.FileSecurity]::new()
    }
    $acl.SetOwner($adminsSid)
    $acl.SetAccessRuleProtection($true, $false)
    $inheritance = if ($item.PSIsContainer) {
        [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    } else {
        [Security.AccessControl.InheritanceFlags]::None
    }
    $propagation = [Security.AccessControl.PropagationFlags]::None
    foreach ($sid in @($adminsSid, $systemSid)) {
        $rule = [Security.AccessControl.FileSystemAccessRule]::new(
            $sid,
            [Security.AccessControl.FileSystemRights]::FullControl,
            $inheritance,
            $propagation,
            [Security.AccessControl.AccessControlType]::Allow
        )
        $acl.AddAccessRule($rule)
    }
    foreach ($sid in @($usersSid, $authenticatedUsersSid)) {
        $rule = [Security.AccessControl.FileSystemAccessRule]::new(
            $sid,
            [Security.AccessControl.FileSystemRights]::ReadAndExecute,
            $inheritance,
            $propagation,
            [Security.AccessControl.AccessControlType]::Allow
        )
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
}

function Get-TerraformSha256 {
    param(
        [Parameter(Mandatory)][string]$SumsPath,
        [Parameter(Mandatory)][string]$FileName
    )
    $pattern = '^(?<hash>[A-Fa-f0-9]{64})\s+\*?' + [regex]::Escape($FileName) + '\s*$'
    $matches = @(Get-Content -LiteralPath $SumsPath -ErrorAction Stop |
        Where-Object { $_ -match $pattern } |
        ForEach-Object { $Matches['hash'].ToUpperInvariant() })
    if ($matches.Count -ne 1) {
        throw "Expected exactly one SHA-256 entry for '$FileName' in '$SumsPath'; found $($matches.Count)."
    }
    return $matches[0]
}

function Get-TerraformMachinePathUpdate {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$RawPath,
        [Parameter(Mandatory)][string]$TargetDirectory
    )
    $targetDirectory = [IO.Path]::GetFullPath($TargetDirectory).TrimEnd('\')
    $entries = @($RawPath -split ';' | Where-Object {
            -not [string]::IsNullOrWhiteSpace($_)
        })
    $kept = @($entries | Where-Object {
        [string]::Equals(
            [Environment]::ExpandEnvironmentVariables($_).TrimEnd('\'),
            $targetDirectory,
            [StringComparison]::OrdinalIgnoreCase
        ) -eq $false
    })

    $insertAt = $kept.Count
    for ($index = 0; $index -lt $kept.Count; $index++) {
        $expanded = [Environment]::ExpandEnvironmentVariables($kept[$index]).Trim().Trim('"')
        $isWinGetPath = $expanded -match '(?i)\\WinGet\\(?:Links|Packages)(?:\\|$)'
        $containsTerraform = if (-not [string]::IsNullOrWhiteSpace($expanded)) {
            Test-Path -LiteralPath (Join-Path $expanded 'terraform.exe') -PathType Leaf
        } else {
            $false
        }
        if ($isWinGetPath -or $containsTerraform) {
            $insertAt = $index
            break
        }
    }
    $updatedEntries = [Collections.Generic.List[string]]::new()
    for ($index = 0; $index -lt $insertAt; $index++) {
        $updatedEntries.Add([string]$kept[$index])
    }
    $updatedEntries.Add($targetDirectory)
    for ($index = $insertAt; $index -lt $kept.Count; $index++) {
        $updatedEntries.Add([string]$kept[$index])
    }
    return $updatedEntries -join ';'
}

function Set-TerraformMachinePath {
    $targetDirectory = Join-Path (Get-NativeProgramFilesPath) 'Terraform'
    $environmentKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey(
        'SYSTEM\CurrentControlSet\Control\Session Manager\Environment',
        $true
    )
    if (-not $environmentKey) { throw 'Could not open the machine Environment registry key.' }
    try {
        $valueKind = $environmentKey.GetValueKind('Path')
        if ($valueKind -notin @(
                [Microsoft.Win32.RegistryValueKind]::String,
                [Microsoft.Win32.RegistryValueKind]::ExpandString
            )) {
            throw "Machine PATH has unsupported registry kind '$valueKind'."
        }
        $rawPath = [string]$environmentKey.GetValue(
            'Path',
            '',
            [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames
        )
        $updatedPath = Get-TerraformMachinePathUpdate -RawPath $rawPath `
            -TargetDirectory $targetDirectory
        if ($rawPath -ne $updatedPath) {
            $environmentKey.SetValue('Path', $updatedPath, $valueKind)
        }
        $verifiedKind = $environmentKey.GetValueKind('Path')
        $verifiedPath = [string]$environmentKey.GetValue(
            'Path',
            '',
            [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames
        )
        if ($verifiedKind -ne $valueKind -or $verifiedPath -ne $updatedPath) {
            throw 'Machine PATH or its registry value kind did not verify after the Terraform update.'
        }
        return $updatedPath
    } finally {
        $environmentKey.Dispose()
    }
}

function Get-WinGetTerraformRegistration {
    $registrations = @()
    foreach ($uninstallRoot in @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
        )) {
        $registrations += Get-ItemProperty -Path $uninstallRoot -ErrorAction SilentlyContinue |
            Where-Object {
                $_.PSChildName -like 'Hashicorp.Terraform_Microsoft.Winget.Source_*' -and
                $_.UninstallString -match '(?i)\bwinget\s+uninstall\s+--product-code\b' -and
                $_.UninstallString -match (
                    '(?i)--product-code\s+"?' +
                    [regex]::Escape([string]$_.PSChildName) +
                    '"?(?:\s|$)'
                )
            } | ForEach-Object {
                $scope = if ([string]$_.PSPath -like '*HKEY_LOCAL_MACHINE*') {
                    'machine'
                } else {
                    'user'
                }
                [pscustomobject]@{
                    ProductCode = [string]$_.PSChildName
                    Scope = $scope
                    InstallLocation = [string]$_.InstallLocation
                    UninstallString = [string]$_.UninstallString
                    PackageIdentifier = [string]$_.WinGetPackageIdentifier
                    SourceIdentifier = [string]$_.WinGetSourceIdentifier
                    InstallerType = [string]$_.WinGetInstallerType
                }
            }
    }
    if ($registrations.Count -ne 1) {
        return [pscustomobject]@{
            Found = $registrations.Count
            Verified = $false
            Reason = "Expected exactly one WinGet Terraform registration; found $($registrations.Count)."
        }
    }

    $registration = $registrations[0]
    if ($registration.PackageIdentifier -cne 'Hashicorp.Terraform' -or
        $registration.SourceIdentifier -notmatch '^Microsoft\.Winget\.Source_' -or
        $registration.InstallerType -ine 'portable') {
        $registration | Add-Member -NotePropertyName Verified -NotePropertyValue $false
        $registration | Add-Member -NotePropertyName Reason -NotePropertyValue `
            "The uninstall registration is not uniquely identified as a Microsoft winget portable Hashicorp.Terraform install (id='$($registration.PackageIdentifier)', source='$($registration.SourceIdentifier)', type='$($registration.InstallerType)')."
        $registration | Add-Member -NotePropertyName Found -NotePropertyValue 1
        return $registration
    }
    if ([string]::IsNullOrWhiteSpace($registration.InstallLocation) -or
        -not [IO.Path]::IsPathFullyQualified($registration.InstallLocation)) {
        $registration | Add-Member -NotePropertyName Verified -NotePropertyValue $false
        $registration | Add-Member -NotePropertyName Reason -NotePropertyValue `
            'The WinGet Terraform InstallLocation is missing or not fully qualified.'
        $registration | Add-Member -NotePropertyName Found -NotePropertyValue 1
        return $registration
    }
    $installLocation = [IO.Path]::GetFullPath($registration.InstallLocation)
    $packagesRoot = if ($registration.Scope -eq 'machine') {
        Join-Path (Get-NativeProgramFilesPath) 'WinGet\Packages'
    } else {
        Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    }
    $packagesPrefix = [IO.Path]::GetFullPath($packagesRoot).TrimEnd('\') + '\'
    if (-not $installLocation.StartsWith(
            $packagesPrefix,
            [StringComparison]::OrdinalIgnoreCase
        )) {
        $registration | Add-Member -NotePropertyName Verified -NotePropertyValue $false
        $registration | Add-Member -NotePropertyName Reason -NotePropertyValue `
            "The WinGet Terraform InstallLocation '$installLocation' is outside '$packagesPrefix'."
        $registration | Add-Member -NotePropertyName Found -NotePropertyValue 1
        return $registration
    }
    $currentPath = $installLocation
    $pathsChecked = @()
    while ($true) {
        if ($currentPath -ieq [IO.Path]::GetPathRoot($currentPath) -and
            -not $currentPath.StartsWith(
                $packagesPrefix,
                [StringComparison]::OrdinalIgnoreCase
            )) {
            break
        }
        $pathsChecked += $currentPath
        try {
            $pathItem = Get-Item -LiteralPath $currentPath -Force -ErrorAction Stop
            if ($pathItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                $registration | Add-Member -NotePropertyName Verified -NotePropertyValue $false
                $registration | Add-Member -NotePropertyName Reason -NotePropertyValue `
                    "The WinGet Terraform package path crosses a reparse point at '$currentPath'."
                $registration | Add-Member -NotePropertyName Found -NotePropertyValue 1
                return $registration
            }
        } catch {
            $registration | Add-Member -NotePropertyName Verified -NotePropertyValue $false
            $registration | Add-Member -NotePropertyName Reason -NotePropertyValue `
                "Could not inspect the WinGet Terraform package path '$currentPath': $($_.Exception.Message)"
            $registration | Add-Member -NotePropertyName Found -NotePropertyValue 1
            return $registration
        }
        if ([string]::Equals(
                $currentPath.TrimEnd('\'),
                $packagesPrefix.TrimEnd('\'),
                [StringComparison]::OrdinalIgnoreCase
            )) {
            break
        }
        $parent = Split-Path -Parent $currentPath
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $currentPath) {
            break
        }
        $currentPath = $parent
    }
    if (-not ($pathsChecked | Where-Object {
            [string]::Equals(
                $_.TrimEnd('\'),
                $packagesPrefix.TrimEnd('\'),
                [StringComparison]::OrdinalIgnoreCase
            )
        } | Select-Object -First 1)) {
        $registration | Add-Member -NotePropertyName Verified -NotePropertyValue $false
        $registration | Add-Member -NotePropertyName Reason -NotePropertyValue `
            "The WinGet Terraform package path could not be bounded to '$packagesPrefix'."
        $registration | Add-Member -NotePropertyName Found -NotePropertyValue 1
        return $registration
    }
    $packageDatabase = Join-Path $installLocation `
        ($registration.ProductCode + '.db')
    try {
        $databaseItem = Get-Item -LiteralPath $packageDatabase -Force `
            -ErrorAction Stop
        if ($databaseItem.PSIsContainer -or
            $databaseItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'the WinGet portable package database is a directory or reparse point'
        }
    } catch {
        $registration | Add-Member -NotePropertyName Verified -NotePropertyValue $false
        $registration | Add-Member -NotePropertyName Reason -NotePropertyValue `
            "The registered WinGet portable package database could not be verified at '$packageDatabase': $($_.Exception.Message)"
        $registration | Add-Member -NotePropertyName Found -NotePropertyValue 1
        return $registration
    }
    $executable = Join-Path $installLocation 'terraform.exe'
    try {
        $item = Get-Item -LiteralPath $executable -Force -ErrorAction Stop
        if ($item.PSIsContainer -or
            $item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'terraform.exe is a directory or reparse point.'
        }
        $architecture = Get-PeFileArchitecture -Path $executable
    } catch {
        $registration | Add-Member -NotePropertyName Verified -NotePropertyValue $false
        $registration | Add-Member -NotePropertyName Reason -NotePropertyValue `
            "Could not verify the registered WinGet Terraform executable: $($_.Exception.Message)"
        $registration | Add-Member -NotePropertyName Found -NotePropertyValue 1
        return $registration
    }
    $registration | Add-Member -NotePropertyName Executable -NotePropertyValue $executable
    $registration | Add-Member -NotePropertyName Architecture -NotePropertyValue $architecture
    $registration | Add-Member -NotePropertyName Verified -NotePropertyValue $true
    $registration | Add-Member -NotePropertyName Reason -NotePropertyValue $null
    $registration | Add-Member -NotePropertyName Found -NotePropertyValue 1
    return $registration
}

function Test-TerraformExecutableVersion {
    param([Parameter(Mandatory)][string]$Path)
    $result = Invoke-ProcessWithTimeout -FilePath $Path -ArgumentList @('version') `
        -TimeoutMilliseconds 30000
    return $result.ExitCode -eq 0 -and (($result.Output -join "`n") -match 'Terraform v')
}

function Install-TerraformArm64 {
    Show-Section -Message "Install Terraform ARM64" -Emoji "🌍" -Color "Green"
    $directory = $null
    try {
        if ((Get-HostCpuArchitecture) -ne 'ARM64') {
            throw 'Install-TerraformArm64 is only valid on ARM64 hosts.'
        }
        if (-not (Test-TerraformDestinationSecurity)) {
            throw 'Terraform destination ACL/reparse-point validation failed; no files were changed.'
        }

        $targetDirectory = Join-Path (Get-NativeProgramFilesPath) 'Terraform'
        $targetExecutable = Join-Path $targetDirectory 'terraform.exe'
        $targetReady = $false
        if (Test-Path -LiteralPath $targetExecutable -PathType Leaf) {
            Set-StandardProgramFilesAcl -Path $targetDirectory
            Set-StandardProgramFilesAcl -Path $targetExecutable
            $targetReady = (Get-PeFileArchitecture -Path $targetExecutable) -eq 'ARM64' -and
                (Test-TerraformExecutableVersion -Path $targetExecutable)
        }

        if (-not $targetReady) {
            $release = Invoke-RestMethod -UseBasicParsing `
                -Uri 'https://api.releases.hashicorp.com/v1/releases/terraform/latest' `
                -ErrorAction Stop
            $builds = @($release.builds | Where-Object {
                    $_.os -eq 'windows' -and $_.arch -eq 'arm64'
                })
            if ($builds.Count -ne 1) {
                throw "HashiCorp returned $($builds.Count) Windows ARM64 Terraform builds."
            }
            $downloadUri = [uri]$builds[0].url
            $sumsUri = [uri]$release.url_shasums
            foreach ($uri in @($downloadUri, $sumsUri)) {
                if (-not $uri.IsAbsoluteUri -or $uri.Scheme -ine 'https' -or
                    $uri.Host -ine 'releases.hashicorp.com') {
                    throw "HashiCorp returned an unexpected Terraform URL: $uri"
                }
            }

            $directory = New-ProtectedInstallerDirectory -Prefix 'CiEnvironmentTerraformArm64'
            $archiveName = [IO.Path]::GetFileName($downloadUri.LocalPath)
            if ($archiveName -notmatch '^terraform_.+_windows_arm64\.zip$') {
                throw "Unexpected Terraform ARM64 archive name: $archiveName"
            }
            $sumsPath = New-ProtectedInstallerFile -Directory $directory -Name `
                ([IO.Path]::GetFileName($sumsUri.LocalPath))
            [void](Invoke-VerifiedHttpsDownload `
                -Uri $sumsUri.AbsoluteUri `
                -Destination $sumsPath `
                -AllowedHosts @('releases.hashicorp.com'))
            $expectedHash = Get-TerraformSha256 -SumsPath $sumsPath -FileName $archiveName
            $archivePath = New-ProtectedInstallerFile -Directory $directory -Name $archiveName
            [void](Invoke-VerifiedHttpsDownload `
                -Uri $downloadUri.AbsoluteUri `
                -Destination $archivePath `
                -AllowedHosts @('releases.hashicorp.com'))
            $actualHash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256 -ErrorAction Stop).Hash
            if ($actualHash -ne $expectedHash) {
                throw "Terraform ARM64 archive SHA-256 mismatch (expected $expectedHash, got $actualHash)."
            }

            $extractDirectory = New-ProtectedInstallerDirectory -Parent $directory -Prefix 'extract'
            Expand-Archive -LiteralPath $archivePath -DestinationPath $extractDirectory -Force -ErrorAction Stop
            $stagedExecutable = Join-Path $extractDirectory 'terraform.exe'
            if (-not (Test-Path -LiteralPath $stagedExecutable -PathType Leaf)) {
                throw "Terraform archive did not contain terraform.exe: $archiveName"
            }
            Set-ProtectedInstallerAcl -Path $stagedExecutable
            if ((Get-PeFileArchitecture -Path $stagedExecutable) -ne 'ARM64') {
                throw "Downloaded Terraform executable is not ARM64: $stagedExecutable"
            }
            if (-not (Test-TerraformExecutableVersion -Path $stagedExecutable)) {
                throw 'Downloaded Terraform ARM64 executable did not run successfully.'
            }

            if (-not (Test-Path -LiteralPath $targetDirectory -PathType Container)) {
                [IO.Directory]::CreateDirectory($targetDirectory) | Out-Null
            }
            Set-StandardProgramFilesAcl -Path $targetDirectory
            $candidate = Join-Path $targetDirectory ("terraform-{0}.tmp.exe" -f ([guid]::NewGuid().ToString('N')))
            $hadTarget = Test-Path -LiteralPath $targetExecutable -PathType Leaf
            try {
                Copy-Item -LiteralPath $stagedExecutable -Destination $candidate -ErrorAction Stop
                Set-StandardProgramFilesAcl -Path $candidate
                if ((Get-PeFileArchitecture -Path $candidate) -ne 'ARM64' -or
                    -not (Test-TerraformExecutableVersion -Path $candidate)) {
                    throw 'Terraform ARM64 candidate did not verify after staging.'
                }
                if ($hadTarget) {
                    [IO.File]::Replace($candidate, $targetExecutable, [NullString]::Value)
                } else {
                    [IO.File]::Move($candidate, $targetExecutable, $false)
                }
                Set-StandardProgramFilesAcl -Path $targetExecutable
                if ((Get-PeFileArchitecture -Path $targetExecutable) -ne 'ARM64' -or
                    -not (Test-TerraformExecutableVersion -Path $targetExecutable)) {
                    throw 'Final Terraform ARM64 executable did not verify.'
                }
            } finally {
                Remove-Item -LiteralPath $candidate -Force -ErrorAction SilentlyContinue
            }
        }

        if (-not (Test-TerraformDestinationSecurity)) {
            throw 'Terraform destination became unsafe after installation.'
        }
        [void](Set-TerraformMachinePath)
        $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
            [Environment]::GetEnvironmentVariable('Path', 'User')

        $resolvedBeforeCleanup = Get-Command terraform -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $resolvedBeforeCleanup -or
            [IO.Path]::GetFullPath($resolvedBeforeCleanup.Source) -ine
                [IO.Path]::GetFullPath($targetExecutable) -or
            (Get-PeFileArchitecture -Path $resolvedBeforeCleanup.Source) -ne 'ARM64') {
            Add-StepWarning -Item 'Hashicorp.Terraform' -Status 'manual_action_required' `
                -Message "Terraform ARM64 was installed, but PATH still resolves to '$($resolvedBeforeCleanup.Source)'."
        }

        $wingetList = Invoke-WingetListWithTimeout -WingetPath $script:WingetPath `
            -Id 'Hashicorp.Terraform' -TimeoutMilliseconds 10000
        $wingetPresent = $wingetList.ExitCode -eq 0 -and
            (($wingetList.Output -join "`n") -match [regex]::Escape('Hashicorp.Terraform'))
        if ($wingetPresent) {
            $registration = Get-WinGetTerraformRegistration
            if ($registration.Verified -and $registration.Architecture -in @('X86', 'X64')) {
                Show-Info -Message "Removing the uniquely bound $($registration.Architecture) WinGet Terraform product '$($registration.ProductCode)' after the ARM64 install and PATH are ready..." -Emoji "🔄"
                $uninstallLog = Get-InstallerLogPath -Name 'winget-Hashicorp.Terraform-uninstall'
                $uninstall = Invoke-ProcessWithTimeout -FilePath $script:WingetPath `
                    -ArgumentList @(
                        'uninstall', '--product-code', $registration.ProductCode,
                        '--scope', $registration.Scope, '--source', 'winget', '--silent',
                        '--accept-source-agreements', '--disable-interactivity'
                    ) -TimeoutMilliseconds 300000
                Set-Content -LiteralPath $uninstallLog `
                    -Value (($uninstall.Output | ForEach-Object { [string]$_ }) -join [Environment]::NewLine) `
                    -Encoding utf8
                if ($uninstall.ExitCode -ne 0) {
                    Add-StepWarning -Item 'Hashicorp.Terraform' -Status 'manual_action_required' `
                        -Message "WinGet could not remove the verified old non-ARM64 Terraform (exit $($uninstall.ExitCode)). Log: $uninstallLog"
                }
            } else {
                Add-StepWarning -Item 'Hashicorp.Terraform' -Status 'manual_action_required' `
                    -Message "ARM64 Terraform is active first on PATH. WinGet also reports Hashicorp.Terraform, but its old registration could not be safely identified: $($registration.Reason). It was left installed."
            }
        }

        $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
            [Environment]::GetEnvironmentVariable('Path', 'User')
        $resolved = Get-Command terraform -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $resolved -or
            [IO.Path]::GetFullPath($resolved.Source) -ine
                [IO.Path]::GetFullPath($targetExecutable) -or
            (Get-PeFileArchitecture -Path $resolved.Source) -ne 'ARM64') {
            throw "PATH did not resolve to the verified ARM64 Terraform at '$targetExecutable'."
        }
        Show-Success -Message "Terraform ARM64 is installed and resolves from $targetExecutable."
    } catch {
        Add-StepWarning -Item 'Hashicorp.Terraform' -Status 'manual_action_required' `
            -Message "Terraform ARM64 setup failed: $($_.Exception.Message)"
        $global:WingetFailures += 'Hashicorp.Terraform'
    } finally {
        if ($directory) {
            Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Select-SayItReleaseAsset {
    param(
        [Parameter(Mandatory)][object[]]$Assets,
        [bool]$IsArm64
    )
    if ($IsArm64) {
        $arm64 = @($Assets | Where-Object {
                    $_.name -match '(?i)(?:arm64|aarch64).*\.msi$'
            })
        if ($arm64.Count -gt 0) { return $arm64 | Select-Object -First 1 }
        Show-Info -Message "No Windows ARM64 SayIt MSI is published for this release; using the x64 MSI under Windows emulation." -Emoji "ℹ️"
    }
    $x64 = @($Assets | Where-Object {
        $_.name -match '(?i)(?:x64|x86_64).*\.msi$'
    })
    return $x64 | Select-Object -First 1
}

Show-Section -NoNumber -Message "Step 3: System and Environment Setup" -Emoji "🛠️" -Color "Magenta"
$scriptStart = Get-Date
Show-Info -Message ("Current Time: " + $scriptStart) -Emoji "⏰"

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

# Create the directory required for $PROFILE if it does not exist
Show-Section -Message "Create PowerShell Profile Directory" -Emoji "📁" -Color "Cyan"
[System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($PROFILE))
Show-Success -Message "Profile directory ensured."

# Check if the script is running with administrator rights
Show-Section -Message "Check Administrator Rights" -Emoji "🔒" -Color "Red"
If (-NOT ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")) {
    Show-Error -Message "You do not have Administrator rights to run this script!`nPlease re-run this script as an Administrator!"
    exit 1
} else { Show-Success -Message "Administrator rights confirmed." }

# Check PowerShell version
Show-Section -Message "Check PowerShell Version" -Emoji "🛡️" -Color "Yellow"
if($PSversionTable.PsVersion.Major -lt 7){
    Show-Error -Message "Please use Powershell 7 to execute this script!"
    exit 1
} else { Show-Success -Message "PowerShell version is $($PSversionTable.PsVersion.Major)." }

# Set traditional context menu
Show-Section -Message "Set Traditional Context Menu" -Emoji "🖱️" -Color "Green"
reg.exe add "HKCU\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32" /f
Show-Success -Message "Traditional context menu set."

# Set Windows Feature
Show-Section -Message "Set Windows Feature" -Emoji "🪟" -Color "Green"

# Unpin unnecessary items in Quick Access
Show-Info -Message "Unpinning unnecessary items in Quick Access..." -Emoji "📂"
& {
    $quickAccess = $null
    try {
        $resolvedDefaultPaths = @(
            foreach ($folder in 'MyDocuments', 'MyPictures', 'MyVideos', 'MyMusic') {
                [Environment]::GetFolderPath($folder, [Environment+SpecialFolderOption]::DoNotVerify)
            }
        ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            ForEach-Object { $_.TrimEnd('\') }
        $seenDefaultPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $deleteDefaultPaths = @(
            foreach ($path in $resolvedDefaultPaths) {
                if ($seenDefaultPaths.Add($path)) { $path }
            }
        )
        if (-not $deleteDefaultPaths) { throw 'No default Known Folder paths could be resolved.' }

        $quickAccess = New-Object -ComObject shell.application -ErrorAction Stop
        $quickAccessNamespace = 'shell:::{679f85cb-0220-4080-b29b-5540cc05aab6}'
        $getPinState = {
            param([string]$TargetPath)

            $pinnedItems = @()
            $stateErrors = @()
            try {
                $namespace = $quickAccess.Namespace($quickAccessNamespace)
                if ($null -eq $namespace) { throw 'Quick Access namespace is unavailable.' }
                $items = $namespace.Items()
                if ($null -eq $items) { throw 'Quick Access items are unavailable.' }
                foreach ($entry in $items) {
                    if ($null -eq $entry) {
                        $stateErrors += 'Quick Access returned a null item.'
                        continue
                    }
                    $path = $null
                    $pathError = 'Item path is empty.'
                    try { $path = [string]$entry.Path } catch { $pathError = $_.Exception.Message }
                    if (-not [string]::IsNullOrWhiteSpace($path) -and
                        -not [string]::Equals(
                            $path.TrimEnd('\'),
                            $TargetPath,
                            [StringComparison]::OrdinalIgnoreCase
                        )) { continue }
                    try {
                        $isPinned = $entry.ExtendedProperty('System.Home.IsPinned')
                        if ($isPinned -isnot [bool]) { throw 'Pin state is not Boolean.' }
                        if ($isPinned) {
                            if ([string]::IsNullOrWhiteSpace($path)) { throw "Pinned item has an unreadable path: $pathError" }
                            $pinnedItems += $entry
                        }
                    } catch {
                        $stateErrors += $_.Exception.Message
                    }
                }
            } catch {
                $stateErrors += $_.Exception.Message
            }
            [pscustomobject]@{ PinnedItems = $pinnedItems; Errors = $stateErrors }
        }

        $unpinErrors = @()
        foreach ($targetPath in $deleteDefaultPaths) {
            $state = & $getPinState $targetPath
            if ($state.Errors.Count) { $unpinErrors += "${targetPath}: $($state.Errors -join '; ')" }
            if ($state.PinnedItems.Count -eq 0) { continue }
            foreach ($entry in $state.PinnedItems) {
                try { $null = $entry.InvokeVerb('unpinfromhome') } catch {
                    $unpinErrors += "Could not unpin '${targetPath}': $($_.Exception.Message)"
                }
            }
            # Shell verbs return no status and may update the pin list asynchronously.
            for ($attempt = 0; $attempt -lt 20; $attempt++) {
                Start-Sleep -Milliseconds 150
                $state = & $getPinState $targetPath
                if ($state.PinnedItems.Count -eq 0 -and $state.Errors.Count -eq 0) { break }
            }
            if ($state.Errors.Count) {
                $unpinErrors += "Could not verify '${targetPath}': $($state.Errors -join '; ')"
            } elseif ($state.PinnedItems.Count) {
                $unpinErrors += "Folder is still pinned: $targetPath"
            }
        }
        if ($unpinErrors.Count) {
            Add-StepWarning -Item 'FileExplorer.QuickAccessCleanup' -Message "Quick Access cleanup could not be verified: $($unpinErrors -join '; ')"
        } else {
            Show-Success -Message "Quick Access cleaned."
        }
    } catch {
        Add-StepWarning -Item 'FileExplorer.QuickAccessCleanup' -Message "Could not clean Quick Access: $($_.Exception.Message)"
    } finally {
        if ($null -ne $quickAccess) {
            try { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($quickAccess) } catch { }
        }
    }
}

# Change Explorer home screen back to "This PC"
Show-Info -Message "Setting Explorer home to 'This PC'..." -Emoji "🖥️"
Set-ItemProperty -Path HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced -Name LaunchTo -Type DWord -Value 1
Show-Success -Message "Explorer home set."

# Disable Quick Access: Recent Files and Frequent Folders
Set-ItemProperty -Path HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer -Name ShowRecent -Type DWord -Value 0
Set-ItemProperty -Path HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer -Name ShowFrequent -Type DWord -Value 0

# Disable P2P Update downloads outside of local network
[microsoft.win32.registry]::SetValue("HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\DeliveryOptimization\Config", "DODownloadMode", 1)
[microsoft.win32.registry]::SetValue("HKEY_CURRENT_USER\SOFTWARE\Microsoft\Windows\CurrentVersion\DeliveryOptimization", "SystemSettingsDownloadMode", 3)

# Set the system locale
# Set-WinSystemLocale -SystemLocale zh-TW

# Set Alt Tab to open Windows only
Set-ItemProperty -Path HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced -Name MultiTaskingAltTabFilter -Type DWord -Value 3

# Remove Meet Now button
[microsoft.win32.registry]::SetValue("HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer", "HideSCAMeetNow", 1, [Microsoft.Win32.RegistryValueKind]::DWord)

# Remove Teams icon from Taskbar
[microsoft.win32.registry]::SetValue("HKEY_LOCAL_MACHINE\SOFTWARE\Policies\Microsoft\Windows\Windows Chat", "ChatIcon", 3)

# Disable TaskView from Taskbar
[microsoft.win32.registry]::SetValue("HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced", "ShowTaskViewButton", 0)

# Disable start menu web search result
## Reference: https://pureinfotech.com/disable-search-web-results-windows-11/
[microsoft.win32.registry]::SetValue("HKEY_CURRENT_USER\SOFTWARE\Policies\Microsoft\Windows", "DisableSearchBoxSuggestions", 1)

# Set screenshot save location
## Reference: https://superuser.com/a/1829862/1720344
[microsoft.win32.registry]::SetValue("HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders", "{B7BEDE81-DF94-4682-A7D8-57A52620B86F}", "%UserProfile%\Downloads\ScreenShots")

# Set screen recording save location (used by Snipping Tool video & Xbox Game Bar)
## Known folder: Captures (FOLDERID_Captures), default path %USERPROFILE%\Videos\Captures
[microsoft.win32.registry]::SetValue("HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders", "{EDC0FE71-98D8-4F4A-B920-C8DC133CB165}", "%UserProfile%\Downloads\ScreenRecordings")

# Set receive update for other Microsoft product
& {
    $serviceManager = $null
    try {
        $serviceManager = New-Object -ComObject "Microsoft.Update.ServiceManager" -ErrorAction Stop
        $serviceManager.ClientApplicationID = "My App"
        $null = $serviceManager.AddService2("7971f918-a847-4430-9279-4a52d1efe18d", 7, "")
    } finally {
        if ($null -ne $serviceManager) {
            try { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($serviceManager) } catch { }
        }
    }
}

# Set Windows Theme to Dark Mode and Configure Accent Color
Show-Section -Message "Set Windows Theme to Dark Mode" -Emoji "🎨" -Color "Magenta"
$personalizeKey = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Themes\Personalize'

# Set Apps to use dark theme (0 = Dark, 1 = Light)
Set-ItemProperty -Path $personalizeKey -Name AppsUseLightTheme -Type DWord -Value 0 -ErrorAction SilentlyContinue

# Set System to use dark theme (0 = Dark, 1 = Light)
Set-ItemProperty -Path $personalizeKey -Name SystemUsesLightTheme -Type DWord -Value 0 -ErrorAction SilentlyContinue

# Show accent color on title bars and window borders (1 = Show, 0 = Hide)
Set-ItemProperty -Path $personalizeKey -Name ColorPrevalence -Type DWord -Value 1 -ErrorAction SilentlyContinue

# Enable automatic accent color selection based on wallpaper (1 = Auto, 0 = Manual)
Set-ItemProperty -Path $personalizeKey -Name AutoColorization -Type DWord -Value 1 -ErrorAction SilentlyContinue

Show-Success -Message "Windows theme configured: Dark mode enabled with automatic accent color."

# Uninstall built-in APPs
Show-Section -Message "Uninstall Built-in Apps" -Emoji "🗑️" -Color "Green"
Import-Module Appx -usewindowspowershell
Get-AppxPackage king.com.CandyCrushSaga | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage Microsoft.BingNews | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage Microsoft.BingSports | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage Microsoft.BingFinance | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage Microsoft.WindowsPhone | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *Microsoft.ZuneMusic* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage getstarted | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage Microsoft.OneConnect | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *windowscommunicationsapps* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *Microsoft.MicrosoftOfficeHub* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *skypeapp* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *windowsmaps* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *zunemusic* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *bingfinance* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *Microsoft.BingNews* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *people* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *bingsports* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *xboxapp* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *Microsoft.Getstarted* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *Microsoft.WindowsFeedbackHub* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *Microsoft.SkypeApp* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *Microsoft.People* | Remove-AppxPackage -ErrorAction SilentlyContinue
Get-AppxPackage *Microsoft.GetHelp* | Remove-AppxPackage -ErrorAction SilentlyContinue
Show-Success -Message "Built-in apps uninstalled."

# Install Chocolatey and Packages
Show-Section -Message "Install Chocolatey and Packages" -Emoji "🍫" -Color "Green"

# Performance tier: powerful hosts install everything; thin-and-light laptops (the default)
# skip heavy-loading software. Add hostnames to $powerfulHosts to treat them as powerful.
$powerfulHosts = @('MONEY-PC', 'MONEY-SLS2')
$isPowerfulPc  = $powerfulHosts -contains $env:COMPUTERNAME
$hostArchitecture = Get-HostCpuArchitecture
Show-Info -Message "Detected host CPU architecture: $hostArchitecture" -Emoji "🧭"
if ($isPowerfulPc) {
    Show-Info -Message "Host '$env:COMPUTERNAME' is a powerful workstation; installing the full (heavy) toolset." -Emoji "💪"
} else {
    Show-Info -Message "Host '$env:COMPUTERNAME' is treated as a thin-and-light laptop; skipping heavy-loading tools." -Emoji "🪶"
}

Set-ExecutionPolicy Bypass -Scope Process -Force; iex ((New-Object System.Net.WebClient).DownloadString('https://chocolatey.org/install.ps1'))

# Only packages that WinGet cannot cleanly provide stay on Chocolatey:
#   - nerd-fonts-hack: WinGet has no Nerd-patched Hack font (only the unpatched SourceFoundry.HackFonts)
#   - dotnetcore-2.1/2.2-sdk: not available in WinGet (both are EOL)
$global:ChocoFailures = @()
$script:ChocoIndex = 0
Install-ChocoPackage -Id "nerd-fonts-hack"
# Heavy / powerful-host-only: the EOL .NET Core 2.1/2.2 SDKs.
if ($isPowerfulPc) {
    Install-ChocoPackage -Id "dotnetcore-2.1-sdk"
    Install-ChocoPackage -Id "dotnetcore-2.2-sdk"
}
if ($global:ChocoFailures.Count -eq 0) {
    Show-Success -Message "Chocolatey packages installed."
} else {
    Show-Warning -Message "Chocolatey finished with $($global:ChocoFailures.Count) package(s) that did not complete cleanly: $($global:ChocoFailures -join ', ')"
}

# Install applications via WinGet (placed directly below Chocolatey so all installs live together)
Show-Section -Message "Install Applications via WinGet" -Emoji "🏪" -Color "Green"

# The bulk of the toolchain now comes from WinGet. Resolve App Installer's physical executable and
# require two stable version checks so an in-flight Store update cannot corrupt the command line.
try {
    $script:WingetPath = Wait-WingetReady
    Show-Info -Message "Using stable WinGet executable: $script:WingetPath" -Emoji "🧭"
} catch {
    Show-Error -Message "winget (App Installer) is not ready: $($_.Exception.Message)"
    exit 1
}
$global:WingetFailures = @()
$script:WingetIndex = 0

# Package catalog is grouped by host tier first, then by purpose. Within each group, add
# packages in display-name order so additions are easy to locate.

# === All hosts ===

# --- Runtimes & SDKs ---
Install-WingetPackage -Id "Microsoft.DotNet.Framework.DeveloperPack_4" -Version "4.8"
Install-WingetPackage -Id "Microsoft.DotNet.SDK.8" -Verify {
    $dotnetPath = Join-Path $env:ProgramFiles 'dotnet\dotnet.exe'
    (Test-Path $dotnetPath) -and (@(& $dotnetPath --list-sdks 2>$null) -match '^8\.')
}
Install-WingetPackage -Id "Microsoft.DotNet.SDK.10"
# Go is required by herdr-auto-title and is small enough for thin-and-light hosts.
Install-WingetPackage -Id "GoLang.Go"
# AuthorSoftware.NVMWindows is installed in Step 4 through the verified same-user
# Medium-integrity bridge. Never run its per-user installer from this elevated WinGet process.
Install-WingetPackage -Id "Microsoft.OpenJDK.21"
Install-WingetPackage -Id "Python.Python.3.14"

# --- Editors, terminals & shell ---
Install-WingetPackage -Id "Microsoft.Coreutils"
Install-WingetPackage -Id "Microsoft.IntelligentTerminal" -AppxName "Microsoft.IntelligentTerminal"
Install-WingetPackage -Id "Starship.Starship"
Install-WingetPackage -Id "Microsoft.VisualStudioCode"

# --- Git, AI & developer CLI ---
$gitCustom = '/COMPONENTS="icons,assoc,assoc_sh,scalar,gitlfs" /SKIPIFINUSE'
$script:TrustedGitPath = $null
if ($hostArchitecture -eq 'ARM64') {
    try {
        $gitPlan = Get-GitArm64ReplacementPlan
        if (-not $gitPlan.Allowed) {
            Add-StepWarning -Item 'Git.Git' -Status 'manual_action_required' -Message $gitPlan.Reason
            $global:WingetFailures += 'Git.Git'
        } else {
            if ($gitPlan.Force) {
                Show-Info -Message "$($gitPlan.Reason) WinGet will replace it with Git.Git ARM64." -Emoji "🔄"
            }
            Install-WingetPackage -Id "Git.Git" -Scope "machine" -Custom $gitCustom `
                -Architecture "arm64" -Force:$gitPlan.Force -TimeoutSeconds 600 -Verify {
                    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
                        [Environment]::GetEnvironmentVariable('Path', 'User')
                    $gitPath = Join-Path (Get-NativeProgramFilesPath) 'Git\cmd\git.exe'
                    if (-not (Test-Path -LiteralPath $gitPath -PathType Leaf) -or
                        (Get-PeFileArchitecture -Path $gitPath) -ne 'ARM64') {
                        return $false
                    }
                    $gitCommand = Get-Command git -CommandType Application -ErrorAction SilentlyContinue |
                        Select-Object -First 1
                    return $gitCommand -and
                        [IO.Path]::GetFullPath($gitCommand.Source) -ieq [IO.Path]::GetFullPath($gitPath) -and
                        (Get-PeFileArchitecture -Path $gitCommand.Source) -eq 'ARM64'
                }
        }
    } catch {
        Add-StepWarning -Item 'Git.Git' -Status 'manual_action_required' `
            -Message "Git ARM64 replacement preflight failed safely: $($_.Exception.Message)"
        $global:WingetFailures += 'Git.Git'
    }
} else {
    Install-WingetPackage -Id "Git.Git" -Scope "machine" -Custom $gitCustom
}
try {
    $candidateGitPath = Join-Path (Get-NativeProgramFilesPath) 'Git\cmd\git.exe'
    $expectedGitArchitecture = if ($hostArchitecture -eq 'ARM64') {
        'ARM64'
    } else {
        'X64'
    }
    $gitSignature = if (Test-Path -LiteralPath $candidateGitPath -PathType Leaf) {
        Get-AuthenticodeSignature -LiteralPath $candidateGitPath -ErrorAction Stop
    } else {
        $null
    }
    if ($gitSignature -and
        $gitSignature.Status -eq 'Valid' -and
        $gitSignature.SignerCertificate.Subject -match 'Johannes Schindelin' -and
        (Test-TrustedProgramPath -Path $candidateGitPath) -and
        (Get-PeFileArchitecture -Path $candidateGitPath) -eq $expectedGitArchitecture) {
        $script:TrustedGitPath = $candidateGitPath
    } else {
        Add-StepWarning -Item 'Git.Git' -Status 'manual_action_required' `
            -Message "The native Git executable could not be fully trusted for elevated configuration; Git config commands were skipped."
        $global:WingetFailures += 'Git.Git'
    }
} catch {
    Add-StepWarning -Item 'Git.Git' -Status 'manual_action_required' `
        -Message "Git post-install trust verification failed: $($_.Exception.Message)"
    $global:WingetFailures += 'Git.Git'
}
Install-WingetPackage -Id "Anthropic.Claude" -InstallerType "msix" -Verify {
    $claudePackage = Get-AppxPackage -Name "Claude" -ErrorAction SilentlyContinue |
        Where-Object { $_.PackageFamilyName -eq 'Claude_pzs8sxrjxfjjc' } |
        Select-Object -First 1
    if ($claudePackage) { return $true }

    $claudeRoot = Join-Path $env:LOCALAPPDATA 'AnthropicClaude'
    $claudeStub = Join-Path $claudeRoot 'claude.exe'
    if (-not (Test-Path -LiteralPath $claudeStub -PathType Leaf)) { return $false }
    $claudeAppExecutable = Get-ChildItem -LiteralPath $claudeRoot -Directory -Filter 'app-*' `
        -ErrorAction SilentlyContinue |
        Where-Object {
            Test-Path -LiteralPath (Join-Path $_.FullName 'claude.exe') -PathType Leaf
        } |
        Select-Object -First 1
    return $null -ne $claudeAppExecutable
}
Install-WingetPackage -Id "GitHub.cli"
# Standalone Copilot CLI; replaces the retired `gh extension install github/gh-copilot`.
Install-WingetPackage -Id "GitHub.Copilot"
Install-WingetPackage -Id "TortoiseGit.TortoiseGit"

# --- Cloud & DevOps ---
Install-WingetPackage -Id "Microsoft.AzureCLI"
Install-WingetPackage -Id "Microsoft.Azure.FunctionsCoreTools" -Scope "machine"
Install-WingetPackage -Id "Microsoft.Azure.StorageExplorer"
if ($hostArchitecture -eq 'ARM64') {
    Install-TerraformArm64
} else {
    Install-WingetPackage -Id "Hashicorp.Terraform" -Scope "machine"
}

# --- Security, crypto & remote access ---
Install-WingetPackage -Id "AgileBits.1Password"
Install-WingetPackage -Id "GnuPG.Gpg4win"
Install-WingetPackage -Id "ShiningLight.OpenSSL.Light"
# Remote Desktop Manager replaces the retired RDCMan.
Install-WingetPackage -Id "Devolutions.RemoteDesktopManager"

# --- System utilities ---
Install-WingetPackage -Id "7zip.7zip"
Install-WingetPackage -Id "AutoHotkey.AutoHotkey"
Install-WingetPackage -Id "gerardog.gsudo"
Install-WingetPackage -Id "NSSM.NSSM" -Scope "machine"
# Sysinternals Suite (Microsoft Store)
Install-WingetPackage -Id "9P7KNL5RWT25" -Source "msstore" -AppxName "Microsoft.SysinternalsSuite"

# --- Browsers, communication & productivity ---
# Bing Wallpaper
Install-WingetPackage -Id "Microsoft.BingWallpaper"
Install-WingetPackage -Id "Google.Chrome" -Verify {
    (Test-Path (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe')) -or
    (Test-InstalledApplication -DisplayNamePattern 'Google Chrome*')
}
Install-WingetPackage -Id "Microsoft.PowerToys" -Verify {
    (Test-Path (Join-Path $env:ProgramFiles 'PowerToys\PowerToys.exe')) -or
    (Test-InstalledApplication -DisplayNamePattern 'PowerToys*')
}
Install-WingetPackage -Id "Microsoft.Teams"
# Microsoft Whiteboard (Microsoft Store)
Install-WingetPackage -Id "9MSPC6MP8FM4" -Source "msstore" -AppxName "Microsoft.Whiteboard"
# Region to Share (Microsoft Store)
Install-WingetPackage -Id "9N4066W2R5Q4" -Source "msstore" -AppxName "15863TomEnglert.RegionToShare"
# ShareX replaces the paid, version-pinned Snagit installation.
if ($hostArchitecture -eq 'ARM64') {
    $desktopShareX = Join-Path (Get-NativeProgramFilesPath) 'ShareX\ShareX.exe'
    if (Test-Path -LiteralPath $desktopShareX -PathType Leaf) {
        Show-Info -Message "The existing desktop ShareX remains installed; the ARM64 Microsoft Store version will coexist with it." -Emoji "ℹ️"
    }
    Install-WingetPackage -Id "9NBLGGH4Z1SP" -Source "msstore" -Verify {
        $package = Get-AppxPackage -Name '19568ShareX.ShareX' -ErrorAction SilentlyContinue |
            Select-Object -First 1
        return $package -and [string]$package.Architecture -eq 'Arm64'
    }
} else {
    Install-WingetPackage -Id "ShareX.ShareX"
}

# --- Media & entertainment ---
# Netflix (Microsoft Store)
Install-WingetPackage -Id "9WZDNCRFJ3TJ" -Source "msstore" -AppxName "4DF9E0F8.Netflix"
Install-WingetPackage -Id "Daum.PotPlayer"
# Spotify (Microsoft Store)
Install-WingetPackage -Id "9NCBCSZSJRSB" -Source "msstore" -AppxName "SpotifyAB.SpotifyMusic"

# --- Media codecs ---
# HEIF Image Extension (Microsoft Store)
Install-WingetPackage -Id "9PMMSR1CGPWG" -Source "msstore" -AppxName "Microsoft.HEIFImageExtension"
# VP9 Video Extensions (Microsoft Store)
Install-WingetPackage -Id "9N4D0MSMP0PT" -Source "msstore" -AppxName "Microsoft.VP9VideoExtensions"
# Web Media Extensions (Microsoft Store)
Install-WingetPackage -Id "9N5TDP8VCMHS" -Source "msstore" -AppxName "Microsoft.WebMediaExtensions"
# Webp Image Extension (Microsoft Store)
Install-WingetPackage -Id "9PG2DK419DRG" -Source "msstore" -AppxName "Microsoft.WebpImageExtension"

# === Powerful hosts only ===
if ($isPowerfulPc) {
    # --- Heavy IDE, data & developer tools ---
    # NuGet Package Explorer (Microsoft Store)
    Install-WingetPackage -Id "9WZDNCRDMDM3" -Source "msstore" -AppxName "50582LuanNguyen.NuGetPackageExplorer"
    Install-WingetPackage -Id "Microsoft.PowerBI"
    Install-WingetPackage -Id "Microsoft.SQLServerManagementStudio.22"
    Install-WingetPackage -Id "Microsoft.VisualStudioCode.Insiders"

    # --- Legacy / additional .NET SDKs ---
    Install-WingetPackage -Id "Microsoft.DotNet.SDK.3_1"
    Install-WingetPackage -Id "Microsoft.DotNet.SDK.5"
    Install-WingetPackage -Id "Microsoft.DotNet.SDK.6"
    Install-WingetPackage -Id "Microsoft.DotNet.SDK.7"
    Install-WingetPackage -Id "Microsoft.DotNet.SDK.9"

    # --- Communication ---
    # LINE Desktop (Microsoft Store manifest replaces Chocolatey's stale upstream checksum).
    Install-WingetPackage -Id "XPFCC4CD725961" -Source "msstore" -Verify {
        (Test-InstalledApplication -DisplayNamePattern 'LINE') -or
        (Test-Path -LiteralPath (Join-Path $env:LOCALAPPDATA 'LINE\bin\LineLauncher.exe'))
    }
}

# === Optional / disabled ===
# BiliBili
# Install-WingetPackage -Id "XPDDVC6XTQQKMM" -Source "msstore"
# Disney
# Install-WingetPackage -Id "9NXQXXLFST89" -Source "msstore"
# Samsung Notes
# Install-WingetPackage -Id "9NBLGGH43VHV" -Source "msstore"
# Xodo PDF
# Install-WingetPackage -Id "9WZDNCRDJXP4" -Source "msstore"
if ($global:WingetFailures.Count -eq 0) {
    Show-Success -Message "WinGet applications installed."
} else {
    Show-Warning -Message "WinGet finished with $($global:WingetFailures.Count) package(s) that did not complete cleanly: $($global:WingetFailures -join ', ')"
}

# Refresh PATH so freshly installed tools (gh, dotnet, starship, etc.) are reachable in this same session.
$env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' +
            [Environment]::GetEnvironmentVariable('Path','User')

# Install Little Big Mouse
Show-Section -Message "Install Little Big Mouse" -Emoji "🖱️" -Color "Green"
if (Test-InstalledApplication -DisplayNamePattern 'LittleBigMouse*') {
    Show-Info -Message "Little Big Mouse is already installed; skipping." -Emoji "⏭️"
} else {
    $lbmUrl = "https://github.com/mgth/LittleBigMouse/releases/download/v5.2.3/LittleBigMouse-5.2.3.0.exe"
    $lbmDirectory = $null
    $lbmFile = $null
    $lbmExpectedHash = '99BCDE2EBDB72206AF313101DA41CA58506543925E2536727BB94A1110183508'
    try {
        if (-not (Wait-MsiIdle)) { throw 'Windows Installer remained busy for five minutes.' }
        $lbmDirectory = New-ProtectedInstallerDirectory
        $lbmFile = New-ProtectedInstallerFile -Directory $lbmDirectory -Name 'LittleBigMouse-5.2.3.0.exe'
        Invoke-WebRequest -Uri $lbmUrl -OutFile $lbmFile
        $lbmActualHash = (Get-FileHash -Path $lbmFile -Algorithm SHA256).Hash
        if ($lbmActualHash -ne $lbmExpectedHash) {
            throw "SHA-256 mismatch (expected $lbmExpectedHash, got $lbmActualHash)."
        }
        $lbmProc = Start-Process -FilePath $lbmFile -ArgumentList "/S" -Wait -PassThru
        if ($lbmProc.ExitCode -eq 0 -and (Test-InstalledApplication -DisplayNamePattern 'LittleBigMouse*')) {
            Show-Success -Message "Little Big Mouse installed and verified."
        } else {
            Add-StepWarning -Item 'LittleBigMouse' -Message "Little Big Mouse exited $($lbmProc.ExitCode) and did not verify as installed."
        }
    } catch {
        Add-StepWarning -Item 'LittleBigMouse' -Message "Failed to install Little Big Mouse: $($_.Exception.Message)"
    } finally {
        if ($lbmDirectory) { Remove-Item -LiteralPath $lbmDirectory -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# Install SayIt (latest GitHub release; not available in WinGet).
# Prefer an ARM64 MSI when the release publishes one; otherwise Windows on ARM uses the
# x64 MSI through Prism until SayIt ships a native Windows ARM64 package.
Show-Section -Message "Install SayIt" -Emoji "🗣️" -Color "Green"
if (Test-InstalledApplication -DisplayNamePattern 'SayIt*') {
    Show-Info -Message "SayIt is already installed; skipping." -Emoji "⏭️"
} else {
    $sayItDirectory = $null
    $sayItFile = $null
    try {
        $sayItRelease = Invoke-RestMethod -UseBasicParsing `
            -Uri "https://api.github.com/repos/lettucebo/SayIt/releases/latest" `
            -Headers @{ "User-Agent" = "Ci.Environment" }
        $sayItAsset = Select-SayItReleaseAsset -Assets @($sayItRelease.assets) `
            -IsArm64 ($hostArchitecture -eq 'ARM64')
        if (-not $sayItAsset) { throw 'No supported Windows MSI asset was found in the latest release.' }
        if ($sayItAsset.digest -notmatch '^sha256:([A-Fa-f0-9]{64})$') {
            throw "The release asset '$($sayItAsset.name)' does not publish a SHA-256 digest."
        }

        $sayItExpectedHash = $Matches[1].ToUpperInvariant()
        if (-not (Wait-MsiIdle)) { throw 'Windows Installer remained busy for five minutes.' }
        $sayItDirectory = New-ProtectedInstallerDirectory
        $sayItFile = New-ProtectedInstallerFile -Directory $sayItDirectory -Name ([IO.Path]::GetFileName($sayItAsset.name))
        [void](Invoke-VerifiedHttpsDownload `
            -Uri ([string]$sayItAsset.browser_download_url) `
            -Destination $sayItFile `
            -AllowedHosts @('github.com', 'objects.githubusercontent.com', 'release-assets.githubusercontent.com'))
        $sayItActualHash = (Get-FileHash -Path $sayItFile -Algorithm SHA256).Hash
        if ($sayItActualHash -ne $sayItExpectedHash) {
            throw "SHA-256 mismatch (expected $sayItExpectedHash, got $sayItActualHash)."
        }

        $sayItExitCode = $null
        $sayItLog = $null
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            if (-not (Wait-MsiIdle)) { throw 'Windows Installer remained busy for five minutes.' }
            $sayItLog = Get-InstallerLogPath -Name "SayIt-msi-attempt-$attempt"
            $sayItArguments = "/i `"$sayItFile`" /qn /norestart /l*v `"$sayItLog`""
            $sayItProc = Start-Process -FilePath "msiexec.exe" -ArgumentList $sayItArguments -Wait -PassThru
            $sayItExitCode = $sayItProc.ExitCode
            if (Test-InstalledApplication -DisplayNamePattern 'SayIt*') { break }
            if ($sayItExitCode -ne 1618 -or $attempt -eq 3) { break }
            Show-Warning -Message "SayIt encountered Windows Installer contention (1618); retrying after 15 seconds. Log: $sayItLog"
            Start-Sleep -Seconds 15
        }

        if (Test-InstalledApplication -DisplayNamePattern 'SayIt*') {
            Show-Success -Message "SayIt $($sayItRelease.tag_name) installed and verified."
        } else {
            Add-StepWarning -Item 'SayIt' -Message "SayIt installer exited $sayItExitCode and did not verify as installed. Log: $sayItLog"
        }
    } catch {
        Add-StepWarning -Item 'SayIt' -Message "Failed to install SayIt: $($_.Exception.Message)"
    } finally {
        if ($sayItDirectory) { Remove-Item -LiteralPath $sayItDirectory -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# Download Azure Storage Emulator
## The app as been retired
# Show-Section -Message "Install Azure Storage Emulator" -Emoji "☁️" -Color "Green"
# $storFile = "$PSScriptRoot\microsoftazurestorageemulator.msi";
# Invoke-WebRequest -Uri "https://go.microsoft.com/fwlink/?linkid=717179&clcid=0x409" -OutFile $storFile
# Start-Process msiexec -ArgumentList "/i $storFile /qn /norestart /l*v install.log " -Wait -PassThru
# Show-Success -Message "Azure Storage Emulator installed."

# Install Redis Desktop Manager
## The app as been retired
# Show-Section -Message "Install Redis Desktop Manager" -Emoji "🗄️" -Color "Green"
# $rdmFile = "$PSScriptRoot\resp-2022.5.1.exe";
# Invoke-WebRequest -Uri "https://github.com/FuckDoctors/rdm-builder/releases/download/2022.5.1/resp-2022.5.1.exe" -OutFile $rdmFile
# Start-Process $rdmFile -ArgumentList "/q"

# Dell Bluetooth
# https://www.dell.com/community/XPS/XPS-9310-Bluetooth-lag-with-Logitech-MX-Keys-MX-Master-3/m-p/7795277/highlight/true#M77883

function Test-AzModuleRuntimeFiles {
    param(
        [Parameter(Mandatory)][string]$ManifestPath,
        [Parameter(Mandatory)][System.Collections.IDictionary]$ManifestData
    )

    $moduleRoot = [IO.Path]::GetFullPath([IO.Path]::GetDirectoryName($ManifestPath))
    $moduleRootWithSeparator = $moduleRoot.TrimEnd('\') + '\'
    $scriptModulePaths = @()
    foreach ($manifestKey in @('RootModule', 'NestedModules', 'ScriptsToProcess')) {
        if (-not $ManifestData.Contains($manifestKey) -or $null -eq $ManifestData[$manifestKey]) { continue }
        foreach ($entry in @($ManifestData[$manifestKey])) {
            $entryName = if ($entry -is [System.Collections.IDictionary]) {
                [string]$entry['ModuleName']
            } else {
                [string]$entry
            }
            if ([string]::IsNullOrWhiteSpace($entryName) -or
                (-not $entryName.EndsWith('.psm1', [StringComparison]::OrdinalIgnoreCase) -and
                    -not $entryName.EndsWith('.ps1', [StringComparison]::OrdinalIgnoreCase))) {
                continue
            }
            $candidatePath = if ([IO.Path]::IsPathRooted($entryName)) {
                $entryName
            } else {
                Join-Path $moduleRoot $entryName
            }
            $candidatePath = [IO.Path]::GetFullPath($candidatePath)
            if ($candidatePath.StartsWith($moduleRootWithSeparator, [StringComparison]::OrdinalIgnoreCase) -and
                (Test-Path -LiteralPath $candidatePath -PathType Leaf)) {
                $scriptModulePaths += $candidatePath
            }
        }
    }

    foreach ($scriptPath in $scriptModulePaths | Select-Object -Unique) {
        $parseTokens = $null
        $parseErrors = $null
        $scriptAst = [System.Management.Automation.Language.Parser]::ParseFile(
            $scriptPath, [ref]$parseTokens, [ref]$parseErrors
        )
        if ($parseErrors.Count -ne 0) { return $false }

        $importCommands = @($scriptAst.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and
                        $node.GetCommandName() -eq 'Import-Module'
                }, $true))
        foreach ($command in $importCommands) {
            $runtimeReferences = @($command.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                            $node.Value -match '\.(?:dll|psd1|psm1)$'
                    }, $true))
            foreach ($reference in $runtimeReferences) {
                $runtimePath = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetDirectoryName($scriptPath)) $reference.Value))
                if ($runtimePath.StartsWith($moduleRootWithSeparator, [StringComparison]::OrdinalIgnoreCase) -and
                    -not (Test-Path -LiteralPath $runtimePath -PathType Leaf)) {
                    return $false
                }
            }
        }
    }

    return $true
}

function Get-VerifiedAzModule {
    param(
        [switch]$RequireAllUsers,
        [switch]$Refresh
    )

    $allUsersRoot = [IO.Path]::GetFullPath((Join-Path $env:ProgramFiles 'PowerShell\Modules')).TrimEnd('\') + '\'
    $moduleParams = @{
        Name          = 'Az'
        ListAvailable = $true
        ErrorAction   = 'SilentlyContinue'
    }
    if ($Refresh) { $moduleParams['Refresh'] = $true }
    $candidates = @(Get-Module @moduleParams | Sort-Object Version -Descending)

    foreach ($candidate in $candidates) {
        if ($RequireAllUsers) {
            $candidateBase = [IO.Path]::GetFullPath($candidate.ModuleBase)
            if (-not $candidateBase.StartsWith($allUsersRoot, [StringComparison]::OrdinalIgnoreCase)) { continue }
        }
        if (-not $candidate.Path -or
            -not $candidate.Path.EndsWith('.psd1', [StringComparison]::OrdinalIgnoreCase) -or
            -not (Test-Path -LiteralPath $candidate.Path -PathType Leaf)) {
            continue
        }

        try {
            $null = Test-ModuleManifest -Path $candidate.Path -ErrorAction Stop
            $manifestData = Import-PowerShellDataFile -Path $candidate.Path -ErrorAction Stop
            if (-not (Test-AzModuleRuntimeFiles -ManifestPath $candidate.Path -ManifestData $manifestData)) { continue }
        } catch {
            continue
        }

        # Az declares its rollup dependencies in ModuleList, while older modules may use RequiredModules.
        $dependencies = @()
        foreach ($manifestKey in @('RequiredModules', 'ModuleList')) {
            if ($manifestData.ContainsKey($manifestKey) -and $null -ne $manifestData[$manifestKey]) {
                $dependencies += @($manifestData[$manifestKey])
            }
        }
        if ($dependencies.Count -eq 0) { continue }

        $allDependenciesHealthy = $true
        foreach ($dependency in $dependencies) {
            $isNamedDependency = $dependency -is [string] -and
                -not [string]::IsNullOrWhiteSpace($dependency)
            $isModuleSpecification = $dependency -is [System.Collections.IDictionary] -and
                -not [string]::IsNullOrWhiteSpace([string]$dependency['ModuleName'])
            if (-not ($isNamedDependency -or $isModuleSpecification)) {
                $allDependenciesHealthy = $false
                break
            }

            try {
                $matchedDependencies = @(Get-Module -FullyQualifiedName $dependency -ListAvailable -ErrorAction Stop |
                        Sort-Object Version -Descending)
            } catch {
                $allDependenciesHealthy = $false
                break
            }
            if ($RequireAllUsers) {
                $matchedDependencies = @($matchedDependencies | Where-Object {
                        $_.ModuleBase -and
                            [IO.Path]::GetFullPath($_.ModuleBase).StartsWith($allUsersRoot, [StringComparison]::OrdinalIgnoreCase)
                    })
            }

            $healthyDependency = $false
            foreach ($matchedDependency in $matchedDependencies) {
                if (-not $matchedDependency.Path -or
                    -not $matchedDependency.Path.EndsWith('.psd1', [StringComparison]::OrdinalIgnoreCase) -or
                    -not (Test-Path -LiteralPath $matchedDependency.Path -PathType Leaf)) {
                    continue
                }
                try {
                    $null = Test-ModuleManifest -Path $matchedDependency.Path -ErrorAction Stop
                    $dependencyManifest = Import-PowerShellDataFile -Path $matchedDependency.Path -ErrorAction Stop
                    if (-not (Test-AzModuleRuntimeFiles -ManifestPath $matchedDependency.Path -ManifestData $dependencyManifest)) {
                        continue
                    }
                    $healthyDependency = $true
                    break
                } catch {
                    continue
                }
            }
            if (-not $healthyDependency) {
                $allDependenciesHealthy = $false
                break
            }
        }

        if ($allDependenciesHealthy) { return $candidate }
    }

    return $null
}

function Get-VerifiedAzurePowerShellRepository {
    param([Parameter(Mandatory)][string]$RepositoriesPath)

    $repositories = Import-Clixml -LiteralPath $RepositoriesPath -ErrorAction Stop
    if ($repositories -isnot [System.Collections.IDictionary]) {
        throw "PowerShellGet repository configuration '$RepositoriesPath' is not a repository dictionary."
    }
    foreach ($repositoryEntry in $repositories.Values) {
        if (-not $repositoryEntry.PSObject.Properties['ScriptSourceLocation']) {
            throw 'PowerShellGet repository configuration uses a legacy format that would be migrated on read.'
        }
    }
    if (-not $repositories.Contains('azure-powershell')) {
        throw "Repository 'azure-powershell' was not found at '$RepositoriesPath'."
    }

    $repository = $repositories['azure-powershell']
    $expectedSourceLocation = 'https://packagefeedproxy.microsoft.io/powershell/v2'

    $runtimeRepository = Get-PSRepository -Name 'azure-powershell' -ErrorAction Stop
    foreach ($repositoryCandidate in @($repository, $runtimeRepository)) {
        if ($repositoryCandidate.Name -ne 'azure-powershell' -or
            [string]::Compare(([string]$repositoryCandidate.SourceLocation).TrimEnd('/'), $expectedSourceLocation, [StringComparison]::OrdinalIgnoreCase) -ne 0 -or
            [string]::Compare(([string]$repositoryCandidate.ScriptSourceLocation).TrimEnd('/'), $expectedSourceLocation, [StringComparison]::OrdinalIgnoreCase) -ne 0) {
            throw "Repository 'azure-powershell' is not configured to use the managed source '$expectedSourceLocation'."
        }
        if ($repositoryCandidate.InstallationPolicy -ne 'Trusted' -or
            $repositoryCandidate.PackageManagementProvider -ne 'NuGet') {
            throw "Repository 'azure-powershell' must be Trusted and use the NuGet provider."
        }
    }

    return $runtimeRepository
}

# Install Azure PowerShell
Show-Section -Message "Install Azure PowerShell" -Emoji "☁️" -Color "Green"
$installedAz = Get-VerifiedAzModule
if ($installedAz) {
    Show-Info -Message "Azure PowerShell (Az $($installedAz.Version)) is already installed and verified; skipping." -Emoji "⏭️"
} else {
    try {
        $nugetProvider = Get-PackageProvider -Name NuGet -ListAvailable -ErrorAction SilentlyContinue |
            Where-Object { $_.Version -ge [version]'2.8.5.201' } |
            Sort-Object Version -Descending |
            Select-Object -First 1
        if (-not $nugetProvider) {
            throw 'Built-in NuGet PackageProvider (>= 2.8.5.201) was not found in PowerShell 7.'
        }

        $repositoriesPath = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\PowerShell\PowerShellGet\PSRepositories.xml'
        if (-not (Test-Path -LiteralPath $repositoriesPath -PathType Leaf)) {
            throw "PowerShellGet repository configuration not found at '$repositoriesPath'."
        }
        $null = Get-VerifiedAzurePowerShellRepository -RepositoriesPath $repositoriesPath

        $installParams = @{
            Name          = 'Az'
            Repository    = 'azure-powershell'
            Scope         = 'AllUsers'
            AllowClobber  = $true
            AcceptLicense = $true
            Force         = $true
            Confirm       = $false
            ErrorAction   = 'Stop'
        }
        if ((Get-Command Install-Module -ErrorAction Stop).Parameters.ContainsKey('ProgressAction')) {
            $installParams['ProgressAction'] = 'SilentlyContinue'
        }
        Install-Module @installParams

        $installedAz = Get-VerifiedAzModule -RequireAllUsers -Refresh
        if (-not $installedAz) {
            throw 'Install-Module completed, but a healthy Az module installation could not be verified under PowerShell AllUsers Modules.'
        }
        Show-Success -Message "Azure PowerShell (Az $($installedAz.Version)) installed and verified."
    } catch {
        Add-StepWarning -Item 'AzurePowerShell' -Message "Failed to install Azure PowerShell (Az): $($_.Exception.Message)"
    }
}

# File Explorer show hidden file and file extensions
Show-Section -Message "File Explorer: Show Hidden Files and Extensions" -Emoji "🗂️" -Color "Green"
$explorerKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
Set-ItemProperty $explorerKey Hidden 1
Set-ItemProperty $explorerKey HideFileExt 0
Show-Success -Message "File Explorer configured."

# Create C:\Source\Repos and pin available work folders in a fixed relative Quick Access order.
Show-Section -Message "Create C:\Source\Repos and pin Quick Access folders" -Emoji "📌" -Color "Green"
$reposPath = 'C:\Source\Repos'
try {
    if (-not (Test-Path -LiteralPath $reposPath)) {
        New-Item -ItemType Directory -Path $reposPath -Force -ErrorAction Stop | Out-Null
        Show-Info -Message "Created $reposPath" -Emoji "📁"
    }
} catch {
    Add-StepWarning -Item 'FileExplorer.QuickAccess' -Message "Could not create ${reposPath}: $($_.Exception.Message)"
}

$oneDriveRoot = $env:OneDriveCommercial
if (-not $oneDriveRoot -or -not (Test-Path -LiteralPath $oneDriveRoot)) {
    $oneDriveRoot = Get-ChildItem 'HKCU:\Software\Microsoft\OneDrive\Accounts\Business*' -ErrorAction SilentlyContinue |
        ForEach-Object { (Get-ItemProperty $_.PSPath -Name UserFolder -ErrorAction SilentlyContinue).UserFolder } |
        Where-Object { $_ -and (Test-Path -LiteralPath $_) } |
        Select-Object -First 1
}
if (-not $oneDriveRoot) { $oneDriveRoot = Join-Path $env:USERPROFILE 'OneDrive - Microsoft' }

$quickAccessTargets = @(@(
        $reposPath,
        (Join-Path $oneDriveRoot 'MTT\Decks'),
        (Join-Path $oneDriveRoot 'Documents\Microsoft Scout')
    ) | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { $_.TrimEnd('\') })

$shellApp = $null
if ($quickAccessTargets.Count -eq 0) {
    Add-StepWarning -Item 'FileExplorer.QuickAccess' -Message 'No target folders exist to pin to Quick Access.'
} else {
    try {
        $quickAccessNamespace = 'shell:::{679f85cb-0220-4080-b29b-5540cc05aab6}'
        $shellApp = New-Object -ComObject shell.application
        $getPinned = {
            @($shellApp.Namespace($quickAccessNamespace).Items() |
                Where-Object { $_.ExtendedProperty('System.Home.IsPinned') -eq $true } |
                ForEach-Object { $_.Path.TrimEnd('\') })
        }

        $pinnedTargetsInOrder = @(& $getPinned | Where-Object { $quickAccessTargets -contains $_ })
        if (($pinnedTargetsInOrder -join '|') -eq ($quickAccessTargets -join '|')) {
            Show-Info -Message "Quick Access already has the target folders pinned in order; leaving as-is." -Emoji "📌"
        } else {
            foreach ($target in $quickAccessTargets) {
                try {
                    $item = $shellApp.Namespace($quickAccessNamespace).Items() |
                        Where-Object { $_.Path.TrimEnd('\') -eq $target -and $_.ExtendedProperty('System.Home.IsPinned') -eq $true } |
                        Select-Object -First 1
                    if ($item) {
                        $item.InvokeVerb('unpinfromhome')
                        for ($index = 0; $index -lt 20 -and ((& $getPinned) -contains $target); $index++) {
                            Start-Sleep -Milliseconds 150
                        }
                    }
                } catch {
                    Show-Warning -Message "Could not unpin '$target' before reordering: $($_.Exception.Message)"
                }
            }
            foreach ($target in $quickAccessTargets) {
                try {
                    if ((& $getPinned) -contains $target) {
                        Show-Info -Message "Already pinned: $target" -Emoji "✔️"
                        continue
                    }
                    $folder = $shellApp.Namespace($target)
                    if (-not $folder) {
                        Show-Warning -Message "Shell could not open '$target'; skipping."
                        continue
                    }
                    $folder.Self.InvokeVerb('pintohome')
                    for ($index = 0; $index -lt 20 -and -not ((& $getPinned) -contains $target); $index++) {
                        Start-Sleep -Milliseconds 150
                    }
                    if ((& $getPinned) -contains $target) {
                        Show-Info -Message "Pinned to Quick Access: $target" -Emoji "📌"
                    } else {
                        Show-Warning -Message "Pin did not confirm for '$target'."
                    }
                } catch {
                    Show-Warning -Message "Could not pin '$target': $($_.Exception.Message)"
                }
            }
        }

        $finalTargetsInOrder = @(& $getPinned | Where-Object { $quickAccessTargets -contains $_ })
        if (($finalTargetsInOrder -join '|') -eq ($quickAccessTargets -join '|')) {
            Show-Success -Message "Quick Access folders configured."
        } else {
            $missing = @($quickAccessTargets | Where-Object { $finalTargetsInOrder -notcontains $_ })
            $message = if ($missing.Count -gt 0) {
                "Quick Access not fully configured; not pinned: $($missing -join ', ')."
            } else {
                "Quick Access targets are pinned but not in the desired order (got: $($finalTargetsInOrder -join ', '))."
            }
            Add-StepWarning -Item 'FileExplorer.QuickAccess' -Message $message
        }
    } catch {
        Add-StepWarning -Item 'FileExplorer.QuickAccess' -Message "Could not configure Quick Access pins: $($_.Exception.Message)"
    } finally {
        if ($shellApp) {
            try { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shellApp) } catch { }
        }
    }
}

# Remove Folders from This PC
Show-Section -Message "Remove Folders from This PC" -Emoji "🗑️" -Color "Green"
$regPath1 = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace\'
$regPath2 = 'HKLM:\SOFTWARE\Wow6432Node\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace\'

$desktopItem = '{B4BFCC3A-DB2C-424C-B029-7FE99A87C641}'
$documentsItem1 = '{A8CDFF1C-4878-43be-B5FD-F8091C1C60D0}'
$documentsItem2 = '{d3162b92-9365-467a-956b-92703aca08af}'
$downloadsItem1 = '{374DE290-123F-4565-9164-39C4925E467B}'
$downloadsItem2 = '{088e3905-0323-4b02-9826-5d99428e115f}'
$musicItem1 = '{1CF1260C-4DD0-4ebb-811F-33C572699FDE}'
$musicItem2 = '{3dfdf296-dbec-4fb4-81d1-6a3438bcf4de}'
$picturesItem1 = '{3ADD1653-EB32-4cb0-BBD7-DFA0ABB5ACCA}'
$picturesItem2 = '{24ad3ad4-a569-4530-98e1-ab02f9417aa8}'
$videosItem1 = '{A0953C92-50DC-43bf-BE83-3742FED03C9C}'
$videosItem2 = '{f86fa3ab-70d2-4fc7-9c99-fcbf05467f3a}'
$3dObjectsItem = '{0DB7E03F-FC29-4DC6-9020-FF41B59E513A}'

# Remove Desktop From This PC
Show-Info -Message "Remove Desktop From This PC" -Emoji "🗑️" -Color "Yellow"
If (Get-Item -Path $regPath1$desktopItem -ErrorAction SilentlyContinue) {
    Remove-Item -Path $regPath1$desktopItem -Recurse
    Remove-Item -Path $regPath2$desktopItem -Recurse
}
Else {
    Show-Warning -Message "Desktop key does not exist"
}

# Remove Documents From This PC
Show-Info -Message "Remove Documents From This PC" -Emoji "🗑️" -Color "Yellow"
If (Get-Item -Path $regPath1$documentsItem1 -ErrorAction SilentlyContinue) {
    Remove-Item -Path $regPath1$documentsItem1 -Recurse
    Remove-Item -Path $regPath2$documentsItem1 -Recurse
    Remove-Item -Path $regPath1$documentsItem2 -Recurse
    Remove-Item -Path $regPath2$documentsItem2 -Recurse
}
Else {
    Show-Warning -Message "Documents key does not exist"
}

# Remove Downloads From This PC
Show-Info -Message "Remove Downloads From This PC" -Emoji "🗑️" -Color "Yellow"
If (Get-Item -Path $regPath1$downloadsItem1 -ErrorAction SilentlyContinue) {
    Remove-Item -Path $regPath1$downloadsItem1 -Recurse
    Remove-Item -Path $regPath2$downloadsItem1 -Recurse
    Remove-Item -Path $regPath1$downloadsItem2 -Recurse
    Remove-Item -Path $regPath2$downloadsItem2 -Recurse
}
Else {
    Show-Warning -Message "Downloads key does not exist"
}

# Remove Music From This PC
Show-Info -Message "Remove Music From This PC" -Emoji "🗑️" -Color "Yellow"
If (Get-Item -Path $regPath1$musicItem1 -ErrorAction SilentlyContinue) {
    Remove-Item -Path $regPath1$musicItem1 -Recurse
    Remove-Item -Path $regPath2$musicItem1 -Recurse
    Remove-Item -Path $regPath1$musicItem2 -Recurse
    Remove-Item -Path $regPath2$musicItem2 -Recurse
}
Else {
    Show-Warning -Message "Music key does not exist"
}

# Remove Pictures From This PC
Show-Info -Message "Remove Pictures From This PC" -Emoji "🗑️" -Color "Yellow"
If (Get-Item -Path $regPath1$picturesItem1 -ErrorAction SilentlyContinue) {
    Remove-Item -Path $regPath1$picturesItem1 -Recurse
    Remove-Item -Path $regPath2$picturesItem1 -Recurse
    Remove-Item -Path $regPath1$picturesItem2 -Recurse
    Remove-Item -Path $regPath2$picturesItem2 -Recurse
}
Else {
    Show-Warning -Message "Pictures key does not exist"
}

# Remove Videos From This PC
Show-Info -Message "Remove Videos From This PC" -Emoji "🗑️" -Color "Yellow"
If (Get-Item -Path $regPath1$videosItem1 -ErrorAction SilentlyContinue) {
    Remove-Item -Path $regPath1$videosItem1 -Recurse
    Remove-Item -Path $regPath2$videosItem1 -Recurse
    Remove-Item -Path $regPath1$videosItem2 -Recurse
    Remove-Item -Path $regPath2$videosItem2 -Recurse
}
Else {
    Show-Warning -Message "Videos key does not exist"
}

# Remove 3D Objects From This PC
Show-Info -Message "Remove 3DObjects From This PC" -Emoji "🗑️" -Color "Yellow"
If (Get-Item -Path $regPath1$3dObjectsItem -ErrorAction SilentlyContinue) {
    Remove-Item -Path $regPath1$3dObjectsItem -Recurse
    Remove-Item -Path $regPath2$3dObjectsItem -Recurse
}
Else {
    Show-Warning -Message "3DObjects key does not exist"
}

## Let me set a different input method for each app window
# https://social.technet.microsoft.com/Forums/ie/en-US/c6e76806-3b64-47e6-876e-ffbbc7438784/the-option-let-me-set-a-different-input-method-for-each-app-window?forum=w8itprogeneral
Show-Info -Message "Enable Let me set a different input method for each app window" -Emoji "⌨️" -Color "Green"
$prefMask = (Get-ItemProperty -Path 'HKCU:\Control Panel\Desktop' -Name 'UserPreferencesMask').UserPreferencesMask
if (($prefMask[4] -band 0x80) -eq 0) {
  $prefMask[4] = ($prefMask[4] -bor 0x80)
  New-ItemProperty -Path 'HKCU:\Control Panel\Desktop' -Name 'UserPreferencesMask' -Value $prefMask -PropertyType ([Microsoft.Win32.RegistryValueKind]::Binary) -Force | Out-Null
}
Show-Success -Message "Per-app input method enabled."

## Set PowerPoint export high-resolution
# https://docs.microsoft.com/zh-tw/office/troubleshoot/powerpoint/change-export-slide-resolution
Show-Info -Message "Set PowerPoint export high-resolution" -Emoji "📊" -Color "Green"
[microsoft.win32.registry]::SetValue("HKEY_CURRENT_USER\Software\Microsoft\Office\16.0\PowerPoint\Options", "ExportBitmapResolution", 300)
Show-Success -Message "PowerPoint export resolution set."

## Set Show Taskbar buttons on where window is open
Set-ItemProperty -Path HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced -Name MMTaskbarMode -Value 2

## Disable Use sign-in info to auto finish setting up device after update or restart for All Users
Set-ItemProperty -Path HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System -Name DisableAutomaticRestartSignOn -Value 1

## Hide Search on Taskbar
Set-ItemProperty -Path HKCU:\Software\Microsoft\Windows\CurrentVersion\Search -Name SearchboxTaskbarMode -Value 0

## Set Cmd to UTF8 encode
Set-ItemProperty -Path "HKLM:\Software\Microsoft\Command Processor" -Name Autorun -Type String -Value "chcp 65001>nul"

# Config Starship Prompt
## https://starship.rs/config/
Show-Section -Message "Config Starship Prompt" -Emoji "🚀" -Color "Green"
$starshipConfigDir = "$env:USERPROFILE\.config"
if (!(Test-Path $starshipConfigDir)) { New-Item -Path $starshipConfigDir -ItemType Directory -Force | Out-Null }

$starshipConfig = @'
"$schema" = 'https://starship.rs/config-schema.json'

# 關閉預設換行，改用自訂 format 控制間距
add_newline = false

# 每個指令區間結尾：花費時間 → 全寬淡灰虛線 → 空一行 → 下一個 prompt
format = "$cmd_duration\n$fill\n\n$all"

# ─── 核心模組 ────────────────────────────────────────────────

[character]
success_symbol = "[❯](bold green)"
error_symbol = "[❯](bold red)"

[directory]
truncation_length = 3
truncation_symbol = "…/"
read_only = " 󰌾"

[cmd_duration]
min_time = 0
show_milliseconds = true

# 全寬分隔線，標示每個指令區間範圍
[fill]
symbol = "─"
style = "dimmed"

[line_break]
disabled = false

[os]
disabled = false

[os.symbols]
Windows = "󰍲 "

[time]
disabled = false
time_format = "%R"
format = "at [$time]($style) "

# ─── Git 模組 ────────────────────────────────────────────────

[git_branch]
symbol = " "

[git_commit]
tag_symbol = "  "

[git_status]

[git_state]

[git_metrics]
disabled = false

# ─── 語言模組 ────────────────────────────────────────────────

[dotnet]
symbol = " "

[nodejs]
symbol = " "

[python]
symbol = " "

[java]
symbol = " "

[package]
symbol = "󰏗 "

# ─── 雲端與 DevOps 模組 ──────────────────────────────────────

[azure]
symbol = " "
format = "on [$symbol($subscription)]($style) "

[docker_context]
disabled = true
symbol = " "

[terraform]
symbol = " "

[kubernetes]
disabled = true

[status]
disabled = false
symbol = "✘ "

[container]
symbol = "⬡ "
disabled = false

# ─── 停用不需要的模組 ────────────────────────────────────────

[aws]
disabled = true

[gcloud]
disabled = true

[hostname]
disabled = true

[username]
disabled = true
'@

Set-Content -Path "$starshipConfigDir\starship.toml" -Value $starshipConfig -Encoding UTF8
Show-Success -Message "Starship configuration deployed."

# Config PowerShell Profile
## https://gist.github.com/doggy8088/d3f3925452e2d7b923d01142f755d2ae
## https://dotblogs.com.tw/yc421206/2021/08/17/several_packages_to_enhance_posh_Powershell
Show-Section -Message "Config PowerShell Profile" -Emoji "⚙️" -Color "Green"
function Write-CiProfileStagingFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][byte[]]$Bytes)

    $stream = [IO.FileStream]::new($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $stream.Write($Bytes, 0, $Bytes.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
}

function Update-CiProfileFile {
    param([Parameter(Mandatory)][string]$Path, [string]$ManagedContent)

    # Keep this writer identical in setup-remote-host.ps1: both files ship standalone under iex.
    $guard = @'
# >>> Ci.Environment ssh-noninteractive-guard >>>
if ($env:SSH_CONNECTION -and ([Environment]::GetCommandLineArgs() | Where-Object { $_ -in '-c','-Command','-EncodedCommand' })) { return }
# <<< Ci.Environment ssh-noninteractive-guard <<<
'@
    [byte[]]$bytes = @()
    $existed = [IO.File]::Exists($Path)
    if ($existed) { $bytes = [IO.File]::ReadAllBytes($Path) }
    $encoding = [Text.UTF8Encoding]::new($false, $true)
    $skip = 0
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) {
        $encoding = [Text.UTF8Encoding]::new($true, $true); $skip = 3
    } elseif ($bytes.Length -ge 4 -and $bytes[0] -eq 255 -and $bytes[1] -eq 254 -and $bytes[2] -eq 0 -and $bytes[3] -eq 0) {
        $encoding = [Text.UTF32Encoding]::new($false, $true, $true); $skip = 4
    } elseif ($bytes.Length -ge 4 -and $bytes[0] -eq 0 -and $bytes[1] -eq 0 -and $bytes[2] -eq 254 -and $bytes[3] -eq 255) {
        $encoding = [Text.UTF32Encoding]::new($true, $true, $true); $skip = 4
    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 255 -and $bytes[1] -eq 254) {
        $encoding = [Text.UnicodeEncoding]::new($false, $true, $true); $skip = 2
    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 254 -and $bytes[1] -eq 255) {
        $encoding = [Text.UnicodeEncoding]::new($true, $true, $true); $skip = 2
    }
    $text = $encoding.GetString($bytes, $skip, $bytes.Length - $skip)
    $original = $text
    $newline = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $guard = $guard.Replace("`r`n", "`n").Replace("`n", $newline)

    function Test-TopLevelProfileComment($Ast, $Token, [string]$Content) {
        $lineStart = if ($Token.Extent.StartOffset) {
            $Content.LastIndexOf("`n", $Token.Extent.StartOffset - 1) + 1
        } else { 0 }
        if ($Content.Substring($lineStart, $Token.Extent.StartOffset - $lineStart).Trim()) { return $false }
        if (@($Ast.EndBlock.Statements | Where-Object {
            $_.Extent.StartOffset -lt $Token.Extent.StartOffset -and $_.Extent.EndOffset -gt $Token.Extent.EndOffset
        }).Count) { return $false }
        return -not $Ast.FindAll({
            param($node)
            ($node -is [Management.Automation.Language.FunctionDefinitionAst] -or
             $node -is [Management.Automation.Language.ScriptBlockAst] -and $node -ne $Ast -or
             $node -is [Management.Automation.Language.TypeDefinitionAst] -or
             $node -is [Management.Automation.Language.StatementBlockAst]) -and
            $node.Extent.StartOffset -lt $Token.Extent.StartOffset -and
            $node.Extent.EndOffset -gt $Token.Extent.EndOffset
        }, $true).Count
    }
    function Get-ProfileStatementKey($Statement) {
        $tokens = $null
        $null = [Management.Automation.Language.Parser]::ParseInput($Statement.Extent.Text, [ref]$tokens, [ref]$null)
        # Ignore formatting, not token boundaries or whitespace inside user strings.
        return (($tokens | Where-Object { $_.Kind -notin 'NewLine', 'LineContinuation', 'EndOfInput' } |
            ForEach-Object { "$($_.Kind):$($_.Text)" }) -join "`0")
    }
    function Get-ProfileSyntax([string]$Content) {
        $tokens = $null; $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseInput($Content, [ref]$tokens, [ref]$errors)
        if ($errors.Count -or $ast.ParamBlock) { throw 'Profile has parse errors or a top-level param block; manual action required.' }
        $ranges = @{}
        foreach ($name in 'ssh-noninteractive-guard', 'powershell-profile') {
            $markers = @($tokens | Where-Object {
                $_.Kind -eq 'Comment' -and $_.Text -match ('Ci\.Environment ' + $name) -and $_.Text -match '[<>]'
            })
            if (-not $markers.Count) { continue }
            if ($markers.Count -ne 2 -or $markers[0].Text -cne "# >>> Ci.Environment $name >>>" -or
                $markers[1].Text -cne "# <<< Ci.Environment $name <<<") {
                throw "Malformed or duplicate '$name' profile markers; manual action required."
            }
            foreach ($marker in $markers) {
                if (-not (Test-TopLevelProfileComment $ast $marker $Content)) {
                    throw "Profile marker '$name' is not a standalone top-level comment; manual action required."
                }
            }
            $ranges[$name] = @{ Start = $markers[0].Extent.StartOffset; End = $markers[1].Extent.EndOffset }
            foreach ($statement in @($ast.EndBlock.Statements) + @($ast.UsingStatements)) {
                if ($statement -and $statement.Extent.StartOffset -lt $ranges[$name].End -and
                    $statement.Extent.EndOffset -gt $ranges[$name].Start -and
                    ($statement.Extent.StartOffset -lt $ranges[$name].Start -or $statement.Extent.EndOffset -gt $ranges[$name].End)) {
                    throw "Profile marker '$name' splits a statement; manual action required."
                }
            }
        }
        if ($ranges.Count -eq 2) {
            $a = $ranges['ssh-noninteractive-guard']; $b = $ranges['powershell-profile']
            if ($a.Start -lt $b.End -and $b.Start -lt $a.End) { throw 'Overlapping profile markers; manual action required.' }
        }
        return @{ Ast = $ast; Tokens = $tokens; Ranges = $ranges }
    }
    $syntax = Get-ProfileSyntax $text
    if ($ManagedContent) {
        $body = $ManagedContent.Replace("`r`n", "`n").Replace("`n", $newline)
        $managed = "# >>> Ci.Environment powershell-profile >>>$newline$body$newline# <<< Ci.Environment powershell-profile <<<"
        $edits = [Collections.Generic.List[object]]::new()
        $managedRange = $syntax.Ranges['powershell-profile']
        if ($syntax.Ranges.ContainsKey('powershell-profile')) {
            $edits.Add(@{ Start = $managedRange.Start; End = $managedRange.End; Value = $managed })
        }
        $template = (Get-ProfileSyntax $body).Ast.EndBlock.Statements
        $statements = @($syntax.Ast.EndBlock.Statements)
        $templateKeys = @($template | ForEach-Object { Get-ProfileStatementKey $_ })
        $statementKeys = @($statements | ForEach-Object {
            if ($managedRange -and $_.Extent.StartOffset -ge $managedRange.Start -and $_.Extent.EndOffset -le $managedRange.End) {
                $null
            } else { Get-ProfileStatementKey $_ }
        })
        $lastSequence = -1
        for ($i = 0; $i -le $statements.Count - $template.Count; $i++) {
            $matches = $true
            for ($j = 0; $j -lt $template.Count; $j++) {
                if ($statementKeys[$i + $j] -cne $templateKeys[$j]) {
                    $matches = $false; break
                }
            }
            if ($matches) {
                $lastSequence = $statements[$i].Extent.StartOffset
                for ($j = 0; $j -lt $template.Count; $j++) {
                    $edits.Add(@{ Start = $statements[$i + $j].Extent.StartOffset; End = $statements[$i + $j].Extent.EndOffset; Value = '' })
                }
                $i += $template.Count - 1
            }
        }
        $starship = $templateKeys[-1]
        for ($i = 0; $i -lt $statements.Count; $i++) {
            $statement = $statements[$i]
            if ($statementKeys[$i] -ceq $starship -and
                -not @($edits | Where-Object { $_.Start -eq $statement.Extent.StartOffset }).Count) {
                $edits.Add(@{ Start = $statement.Extent.StartOffset; End = $statement.Extent.EndOffset; Value = '' })
            }
        }
        if (-not $managedRange) {
            if ($lastSequence -ge 0) {
                ($edits | Where-Object { $_.Start -eq $lastSequence }).Value = $managed
            } else {
                $core = $syntax.Tokens | Where-Object {
                    $_.Kind -eq 'Comment' -and $_.Text.StartsWith('# DO NOT MODIFY -- coreutils') -and
                    (Test-TopLevelProfileComment $syntax.Ast $_ $text)
                } | Select-Object -First 1
                $position = if ($core) { $core.Extent.StartOffset } else { $text.Length }
                $prefix = if ($position -and $text[$position - 1] -ne "`n") { $newline } else { '' }
                $edits.Add(@{ Start = $position; End = $position; Value = "$prefix$managed$newline" })
            }
        }
        foreach ($edit in ($edits | Sort-Object Start -Descending)) {
            $text = $text.Remove($edit.Start, $edit.End - $edit.Start).Insert($edit.Start, $edit.Value)
        }
    }
    $syntax = Get-ProfileSyntax $text
    if ($syntax.Ranges.ContainsKey('ssh-noninteractive-guard')) {
        $range = $syntax.Ranges['ssh-noninteractive-guard']
        $end = $range.End
        if ($text.Substring($end).StartsWith($newline)) { $end += $newline.Length }
        $text = $text.Remove($range.Start, $end - $range.Start)
    }
    $syntax = Get-ProfileSyntax $text
    $position = 0
    if ($syntax.Ast.UsingStatements.Count) {
        $position = $syntax.Ast.UsingStatements[-1].Extent.EndOffset
        # Leave an inline comment attached to its using statement.
        $lineEnd = $text.IndexOf("`n", $position)
        if ($lineEnd -ge 0 -and $text.Substring($position, $lineEnd - $position).Trim() -match '^(#.*)?$') {
            $position = $lineEnd + 1
        }
    }
    $prefix = if ($position -and $text[$position - 1] -ne "`n") { $newline } else { '' }
    $text = $text.Insert($position, "$prefix$guard$newline")
    $null = Get-ProfileSyntax $text
    if ($text -cne $original) {
        $fullPath = [IO.Path]::GetFullPath($Path)
        $parent = [IO.Path]::GetDirectoryName($fullPath)
        [IO.Directory]::CreateDirectory($parent) | Out-Null
        $stagingPath = Join-Path $parent ('.ci-profile-' + [guid]::NewGuid().ToString('N') + '.tmp')
        $writeError = ''
        try {
            Write-CiProfileStagingFile -Path $stagingPath -Bytes ([byte[]]($encoding.GetPreamble() + $encoding.GetBytes($text)))
            if ($existed) { [IO.File]::Replace($stagingPath, $fullPath, [NullString]::Value) }
            else { [IO.File]::Move($stagingPath, $fullPath, $false) }
        } catch {
            $writeError = $_.Exception.Message
            throw "Atomic profile write failed for '$fullPath': $writeError"
        } finally {
            try {
                if ([IO.File]::Exists($stagingPath)) { [IO.File]::Delete($stagingPath) }
            } catch {
                throw "Could not remove profile staging file '$stagingPath': $($_.Exception.Message). Write failure: $writeError"
            }
        }
    }
}

function Update-CiPowerShellProfile {
    param([string]$Path = $PROFILE)
    $content = @'
Import-Module PSReadLine

$OutputEncoding = [console]::InputEncoding = [console]::OutputEncoding = [Text.UTF8Encoding]::UTF8

Set-PSReadLineOption -PredictionSource History 
Set-PSReadlineKeyHandler -Key Tab -Function Complete
Set-PSReadLineKeyHandler -Key Tab -Function MenuComplete
Set-PSReadLineKeyHandler -Key Escape -Function Undo
Set-PSReadLineKeyHandler -Key UpArrow -Function HistorySearchBackward
Set-PSReadLineKeyHandler -Key DownArrow -Function HistorySearchForward

Invoke-Expression (&starship init powershell)
'@
    Update-CiProfileFile -Path $Path -ManagedContent $content
}

function Set-OneDrivePinnedPowerShellModules {
    param(
        [string]$ModulesPath,
        [string[]]$OneDriveRoots,
        [scriptblock]$PinRunner,
        [scriptblock]$GetAttributes
    )

    try {
        if ([string]::IsNullOrWhiteSpace($ModulesPath)) {
            $ModulesPath = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell\Modules'
        }
        if (-not (Test-Path -LiteralPath $ModulesPath -PathType Container)) { return }

        if ($null -eq $OneDriveRoots) {
            $OneDriveRoots = @($env:OneDriveCommercial, $env:OneDrive, $env:OneDriveConsumer)
        }
        $modulesFullPath = [IO.Path]::GetFullPath($ModulesPath).TrimEnd('\')
        $oneDriveRoot = $null
        foreach ($root in $OneDriveRoots) {
            if ([string]::IsNullOrWhiteSpace($root)) { continue }
            $rootFullPath = [IO.Path]::GetFullPath($root).TrimEnd('\')
            if ($modulesFullPath.StartsWith($rootFullPath + '\', [StringComparison]::OrdinalIgnoreCase)) {
                $oneDriveRoot = $rootFullPath
                break
            }
        }
        if (-not $oneDriveRoot) { return }

        $pathToCheck = $modulesFullPath
        while ($pathToCheck) {
            if ((Get-Item -LiteralPath $pathToCheck -Force).LinkType) {
                Add-StepWarning -Item 'PowerShellWinGetModules' `
                    -Message "Skipped OneDrive PowerShell module pinning because '$pathToCheck' is a link."
                return
            }
            if ($pathToCheck -eq $oneDriveRoot) { break }
            $pathToCheck = [IO.Path]::GetDirectoryName($pathToCheck)
        }

        $attribPath = Join-Path ([Environment]::SystemDirectory) 'attrib.exe'
        if (-not (Test-Path -LiteralPath $attribPath -PathType Leaf)) {
            Add-StepWarning -Item 'PowerShellWinGetModules' -Message "Could not find '$attribPath'."
            return
        }
        if ($null -eq $PinRunner) {
            $PinRunner = {
                param([string]$Executable, [string[]]$ArgumentList)
                Invoke-NativeCommandWithExitCode -Command { & $Executable @ArgumentList 2>&1 }
            }
        }
        if ($null -eq $GetAttributes) {
            $GetAttributes = { param([string]$Path) [int](Get-Item -LiteralPath $Path -Force).Attributes }
        }

        $pinnedCount = 0
        foreach ($moduleDirectory in (Get-ChildItem -LiteralPath $modulesFullPath -Directory -Force |
                Where-Object { $_.Name -like 'Microsoft.WinGet.*' })) {
            $items = @((Get-Item -LiteralPath $moduleDirectory.FullName -Force)) +
                @(Get-ChildItem -LiteralPath $moduleDirectory.FullName -Recurse -Force)
            $link = $items | Where-Object LinkType | Select-Object -First 1
            if ($link) {
                Add-StepWarning -Item 'PowerShellWinGetModules' `
                    -Message "Skipped '$($moduleDirectory.FullName)' because '$($link.FullName)' is a $($link.LinkType)."
                continue
            }

            $argumentSets = [Collections.Generic.List[string[]]]::new()
            $argumentSets.Add([string[]]@('+P', '-U', $moduleDirectory.FullName))
            if ($items.Count -gt 1) {
                $argumentSets.Add([string[]]@('+P', '-U', ($moduleDirectory.FullName + '\*'), '/S', '/D'))
            }
            $failed = $false
            $output = @()
            foreach ($argumentList in $argumentSets) {
                $result = & $PinRunner -Executable $attribPath -ArgumentList $argumentList
                $output += @($result.Output)
                if ($result.ExitCode -ne 0) {
                    $outputText = ($output -join ' ').Trim()
                    Add-StepWarning -Item 'PowerShellWinGetModules' `
                        -Message "attrib exited $($result.ExitCode) while pinning '$($moduleDirectory.FullName)'$(if ($outputText) { ": $outputText" })."
                    $failed = $true
                    break
                }
            }

            $outputText = ($output -join ' ').Trim()
            foreach ($item in $items) {
                if (((& $GetAttributes -Path $item.FullName) -band 0x180000) -ne 0x80000) {
                    Add-StepWarning -Item 'PowerShellWinGetModules' `
                        -Message "PowerShell module item is not pinned: '$($item.FullName)'$(if ($outputText) { "; attrib output: $outputText" })."
                    $failed = $true
                }
            }
            if (-not $failed) { $pinnedCount++ }
        }
        if ($pinnedCount -gt 0) {
            Show-Success -Message "Pinned $pinnedCount OneDrive Microsoft.WinGet.* PowerShell module folder(s)."
        }
    } catch {
        Add-StepWarning -Item 'PowerShellWinGetModules' `
            -Message "OneDrive WinGet module pinning failed: $($_.Exception.Message)"
    }
}

try {
    Update-CiPowerShellProfile
    Show-Success -Message "PowerShell profile configured."
} catch {
    Show-Warning -Message "PowerShell profile was not configured; manual action required: $($_.Exception.Message)"
}
Set-OneDrivePinnedPowerShellModules

function Invoke-WslcProcess {
    param([string]$Executable, [string[]]$ArgumentList, [int]$TimeoutSeconds = 30)
    $ErrorActionPreference = 'Stop'
    $process = $null
    try {
        $start = [Diagnostics.ProcessStartInfo]::new()
        $start.FileName = $Executable
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.WorkingDirectory = [Environment]::GetFolderPath('UserProfile')
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        foreach ($argument in $ArgumentList) { $start.ArgumentList.Add($argument) }
        $process = [Diagnostics.Process]::new()
        $process.StartInfo = $start
        if (-not $process.Start()) { throw 'WSLc CLI could not start.' }
        $process.StandardInput.Close()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            $process.Kill()
            return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = 'CLI timeout; backend completion is unknown. Do not blindly retry mutations.' }
        }
        if (-not $stdout.Wait(5000) -or -not $stderr.Wait(5000)) { throw 'CLI output timed out.' }
        return [pscustomobject]@{ ExitCode = $process.ExitCode; StdOut = $stdout.Result; StdErr = $stderr.Result }
    } catch {
        return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = 'CLI invocation failed.' }
    } finally {
        if ($null -ne $process) { $process.Dispose() }
    }
}

function Test-WslcMicrosoftBinary {
    param([string]$Path)
    $ErrorActionPreference = 'Stop'
    try {
        $expected = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'WSL\wslc.exe'
        if ($Path -cne $expected) { return $false }
        $current = $Path
        while ($current) {
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
            $acl = Get-Acl -LiteralPath $current -ErrorAction Stop
            $trusted = @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
            if ($trusted -notcontains $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value) { return $false }
            foreach ($ace in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
                if ($ace.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) { continue }
                $sid = $ace.IdentityReference.Value
                $write = [Security.AccessControl.FileSystemRights]'WriteData,Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership'
                if ($ace.AccessControlType -eq 'Allow' -and ($ace.FileSystemRights -band $write) -and $trusted -notcontains $sid) { return $false }
            }
            if ($current -eq [IO.Path]::GetPathRoot($current)) { break }
            $current = Split-Path $current -Parent
        }
        $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
        return ($signature.Status -eq 'Valid' -and $signature.SignerCertificate.Subject -match '(^|,\s*)O=Microsoft Corporation(,|$)')
    } catch { return $false }
}

function Get-WslcExecutable {
    param([version]$MinimumVersion = [version]'3.0.5')
    $ErrorActionPreference = 'Stop'
    try {
        $path = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'WSL\wslc.exe'
        if (-not (Test-WslcMicrosoftBinary -Path $path)) { throw 'A trusted Microsoft WSL installation was not found.' }
        $result = Invoke-WslcProcess -Executable $path -ArgumentList @('version') -TimeoutSeconds 30
        $version = $null
        if ($result.ExitCode -ne 0 -or $result.StdOut.Trim() -notmatch '^wslc (\d+\.\d+\.\d+(?:\.\d+)?)$' -or
            -not [version]::TryParse($Matches[1], [ref]$version) -or $version -lt $MinimumVersion) {
            throw "WSL containers requires WSL / wslc $MinimumVersion or newer."
        }
        return $path
    } catch {
        Add-StepWarning -Item 'WSLc.Prerequisite' -Status 'manual_action_required' -Message $_.Exception.Message
        return $null
    }
}

## Install WSL2 Kernel udpate
## reference: https://dev.to/smashse/wsl-chocolatey-powershell-winget-1d6p
## https://github.com/microsoft/WSL/issues/5014#issuecomment-692432322
# Download and Install the WSL 2 Update (contains Microsoft Linux kernel)
Show-Info -Message "Install WSL2 Kernel update" -Emoji "🐧" -Color "Green"
#Invoke-WebRequest https://wslstorestorage.blob.core.windows.net/wslblob/wsl_update_x64.msi -outfile $PSScriptRoot\wsl_update_x64.msi
#Start-Process $PSScriptRoot\wsl_update_x64.msi -ArgumentList '/quiet' -Wait
##### https://github.com/microsoft/WSL/issues/7857#issuecomment-999935343
wsl --update
if ($LASTEXITCODE -ne 0) {
    Add-StepWarning -Item 'WSL.Update' -Message "wsl --update failed (exit $LASTEXITCODE)."
}
# & curl.exe -f -o wsl_update_x64.msi "https://wslstorestorage.blob.core.windows.net/wslblob/wsl_update_x64.msi"
# powershell -Command "Start-Process msiexec -Wait -ArgumentList '/a ""wsl_update_x64.msi"" /quiet /qn TARGETDIR=""C:\Temp""'"
# Copy-Item -Path "$env:TEMP\System32\lxss" -Destination "C:\System32" -Recurse
# Also install the WSL 2 update with a normal full install
# powershell -Command "Start-Process msiexec -Wait -ArgumentList '/i','wsl_update_x64.msi','/quiet','/qn'"

## Set wsl default version to 2
Show-Info -Message "Set WSL default version to 2" -Emoji "🐧" -Color "Green"
wsl --set-default-version 2
if ($LASTEXITCODE -ne 0) {
    Add-StepWarning -Item 'WSL.DefaultVersion' -Message "wsl --set-default-version failed (exit $LASTEXITCODE)."
}
if (Get-WslcExecutable) { Show-Success -Message 'WSL containers prerequisite verified (3.0.5+).' }

# Claude Code
Show-Section -Message "Install Claude Code" -Emoji "🤖" -Color "Green"
$claudeBinDir = Join-Path $env:USERPROFILE '.local\bin'
$claudeExe = Join-Path $claudeBinDir 'claude.exe'
$claudeAlreadyPresent = [bool](Get-Command claude -CommandType Application -ErrorAction SilentlyContinue) -or
                        (Test-Path -LiteralPath $claudeExe -PathType Leaf)
$claudeFailed = $false

if (-not $claudeAlreadyPresent) {
    $pwshExe = Join-Path $PSHOME 'pwsh.exe'
    if (-not (Test-Path -LiteralPath $pwshExe)) {
        Add-StepWarning -Item 'ClaudeCode' -Message "pwsh.exe was not found at $pwshExe; Claude Code was not installed."
        $claudeFailed = $true
    } else {
        Show-Info -Message "Installing Claude Code from https://claude.ai/install.ps1 ..." -Emoji "⏳"
        try {
            & $pwshExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command `
                "`$ErrorActionPreference = 'Stop'; irm 'https://claude.ai/install.ps1' | iex"
            if ($LASTEXITCODE -ne 0) {
                Add-StepWarning -Item 'ClaudeCode' -Message "Claude Code installer exited $LASTEXITCODE."
                $claudeFailed = $true
            }
        } catch {
            Add-StepWarning -Item 'ClaudeCode' -Message "Failed to run the Claude Code installer: $($_.Exception.Message)"
            $claudeFailed = $true
        }
    }
} else {
    Show-Info -Message "Claude Code is already installed; skipping the installer." -Emoji "⏭️"
}

if (Test-Path -LiteralPath $claudeExe -PathType Leaf) {
    try {
        $envKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
        if (-not $envKey) {
            $envKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
        }
        try {
            $hasPathValue = @($envKey.GetValueNames()) -contains 'Path'
            $pathKind = if ($hasPathValue) {
                $envKey.GetValueKind('Path')
            } else {
                [Microsoft.Win32.RegistryValueKind]::ExpandString
            }
            if ($pathKind -notin @(
                    [Microsoft.Win32.RegistryValueKind]::String,
                    [Microsoft.Win32.RegistryValueKind]::ExpandString
                )) {
                throw "Unsupported HKCU\Environment\Path registry value kind: $pathKind"
            }

            $isExpandString = $pathKind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString
            $rawUserPath = if ($hasPathValue) {
                [string]$envKey.GetValue(
                    'Path', '',
                    [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            } else {
                ''
            }
            $pathEntries = @($rawUserPath -split ';' |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            $targetDir = $claudeBinDir.TrimEnd('\')
            $hasClaudeBin = $false
            foreach ($entry in $pathEntries) {
                $candidate = if ($isExpandString) {
                    [Environment]::ExpandEnvironmentVariables($entry)
                } else {
                    $entry
                }
                if ($candidate.TrimEnd('\') -ieq $targetDir) {
                    $hasClaudeBin = $true
                    break
                }
            }
            if (-not $hasClaudeBin) {
                $newEntry = if ($isExpandString) {
                    '%USERPROFILE%\.local\bin'
                } else {
                    $claudeBinDir
                }
                $updatedPath = (@($pathEntries) + $newEntry) -join ';'
                $envKey.SetValue('Path', $updatedPath, $pathKind)
                Show-Info -Message "Added $newEntry to User PATH." -Emoji "🛤️"
            }
        } finally {
            $envKey.Close()
        }
    } catch {
        Add-StepWarning -Item 'ClaudeCode.Path' -Message "Failed to add $claudeBinDir to User PATH: $($_.Exception.Message)"
        $claudeFailed = $true
    }

    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
                [Environment]::GetEnvironmentVariable('Path', 'User')
}

if (-not $claudeFailed) {
    Show-Success -Message "Claude Code ready."
}

# Enable Telnet Client
Show-Section -Message "Enable Windows Optional Features" -Emoji "🪟" -Color "Green"
$featuresSucceeded = $true
Show-Info -Message "Enable Telnet Client" -Emoji "🔌"
try {
    Enable-WindowsOptionalFeature -Online -NoRestart -FeatureName TelnetClient -ErrorAction Stop
} catch {
    Add-StepWarning -Item 'TelnetClient' -Message "Failed to enable Telnet Client: $($_.Exception.Message)"
    $featuresSucceeded = $false
}

# Enable full Hyper-V on powerful hosts only. WSL2 does not require the full Hyper-V role.
if ($isPowerfulPc) {
    Show-Info -Message "Enable Hyper-V" -Emoji "🖥️"
    try {
        Enable-WindowsOptionalFeature -Online -NoRestart -FeatureName Microsoft-Hyper-V -All -ErrorAction Stop
    } catch {
        Add-StepWarning -Item 'Microsoft-Hyper-V' -Message "Failed to enable Hyper-V: $($_.Exception.Message)"
        $featuresSucceeded = $false
    }
} else {
    Show-Info -Message "Thin-and-light host; skipping full Hyper-V (WSL2 stays enabled; Windows Sandbox is enabled separately)." -Emoji "🪶"
}

# Windows Sandbox is required on every host. -All enables only the dependencies needed by Sandbox.
Show-Info -Message "Enable Sandbox" -Emoji "📦"
try {
    Enable-WindowsOptionalFeature -Online -NoRestart -FeatureName Containers-DisposableClientVM -All -ErrorAction Stop
} catch {
    Add-StepWarning -Item 'Containers-DisposableClientVM' -Message "Failed to enable Sandbox: $($_.Exception.Message)"
    $featuresSucceeded = $false
}
if ($featuresSucceeded) {
    Show-Success -Message "Windows optional features enabled."
} else {
    Show-Warning -Message "Some Windows optional features failed to enable. Check messages above."
}

# Synology VPN Server L2TP/IPSec with PSK
Show-Section -Message "Configure VPN and Network Settings" -Emoji "🔐" -Color "Green"
Show-Info -Message "Config Synology VPN Server L2TP/IPSec with PSK" -Emoji "🌐"
[microsoft.win32.registry]::SetValue("HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\PolicyAgent", "AssumeUDPEncapsulationContextOnSendRule", 2)

# Refresh EnvironmentVariable
Show-Info -Message "Refresh EnvironmentVariable" -Emoji "🔄"
$env:Path = [System.Environment]::GetEnvironmentVariable("Path","Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path","User")

## Restart file explorer
Show-Info -Message "Restart file explorer" -Emoji "📂"
Stop-Process -processname explorer
refreshenv

# Install Azure Artifacts Credential Provider
## https://github.com/microsoft/artifacts-credprovider
Show-Section -Message "Install Azure Artifacts Credential Provider" -Emoji "☁️" -Color "Green"
try {
    iex "& { $(irm https://aka.ms/install-artifacts-credprovider.ps1) } -AddNetfx"
    Show-Success -Message "Azure Artifacts Credential Provider installed."
} catch {
    Add-StepWarning -Item 'AzureArtifactsCredentialProvider' -Message "Failed to install Azure Artifacts Credential Provider: $($_.Exception.Message)"
}

# Config GIT
Show-Section -Message "Configure Git" -Emoji "📝" -Color "Green"
if ([string]::IsNullOrWhiteSpace($script:TrustedGitPath)) {
    Add-StepWarning -Item 'Git.Config' -Status 'manual_action_required' `
        -Message 'Git configuration was skipped because no trusted native Git executable was available.'
} else {
    & $script:TrustedGitPath config --global user.name "Money Yu"
    & $script:TrustedGitPath config --global user.email abc12207@gmail.com
    & $script:TrustedGitPath config --global user.signingkey 871B1DD4A0830BA9897A6AF37240ACACFF6EDB8D
    & $script:TrustedGitPath config --global commit.gpgsign true
    & $script:TrustedGitPath config --global gpg.program "C:\Program Files\GnuPG\bin\gpg.exe"
    & $script:TrustedGitPath config --global core.editor "code --wait"
    # 設定 git status 若有中文不會顯示亂碼
    & $script:TrustedGitPath config --global core.quotepath false
    Show-Success -Message "Git configured with trusted executable: $script:TrustedGitPath."
}
# 設定 git log 若有中文不會顯示亂碼
SETX LC_ALL C.UTF-8 /M
## https://blog.puckwang.com/post/2019/sign_git_commit_with_gpg/
## gpg --import .\pgp-private-keys.asc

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

## gpg config
Show-Info -Message "Add GPG config" -Emoji "🔐"
$env:UserName
$gpgPath = "C:\Users\${env:username}\AppData\Roaming\gnupg\gpg-agent.conf"
Set-GpgAgentCachePolicy -Path $gpgPath
Show-Success -Message "Git and GPG configuration step completed."

## Install .NET Core Tools
Show-Section -Message "Install .NET Core Tools" -Emoji "🔧" -Color "Green"
if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) {
    Add-StepWarning -Item 'dotnet-ef' -Message "dotnet was not found on PATH; .NET Core Tools could not be installed."
} else {
    $nugetSources = (dotnet nuget list source 2>&1) -join "`n"
    if ($nugetSources -notmatch [regex]::Escape('https://api.nuget.org/v3/index.json')) {
        dotnet nuget add source https://api.nuget.org/v3/index.json -n nuget.org
        $nugetSources = (dotnet nuget list source 2>&1) -join "`n"
    }

    $toolList = (dotnet tool list --global 2>&1) -join "`n"
    $dotnetEfWasInstalled = $toolList -match '(?im)^dotnet-ef\s'
    if ($dotnetEfWasInstalled) {
        dotnet tool update --global dotnet-ef
        if ($LASTEXITCODE -ne 0) {
            Show-Warning -Message "dotnet-ef is installed, but the update attempt did not complete cleanly."
        }
    } else {
        dotnet tool install --global dotnet-ef
    }
    $toolList = (dotnet tool list --global 2>&1) -join "`n"

    $nugetReady = $nugetSources -match [regex]::Escape('https://api.nuget.org/v3/index.json')
    $dotnetEfReady = $toolList -match '(?im)^dotnet-ef\s'
    if ($nugetReady -and $dotnetEfReady) {
        Show-Success -Message ".NET Core Tools installed and verified."
    } else {
        Add-StepWarning -Item 'dotnet-ef' -Message "Failed to verify NuGet.org and dotnet-ef after setup."
    }
}

## Set IPv4 priority
## https://ipw.cn/doc/ipv6/user/ipv4_ipv6_prefix_precedence.html
Show-Info -Message "Set IPv4 priority" -Emoji "🌐"
netsh interface ipv6 set prefixpolicy ::ffff:0:0/96 45 4

## Install Developer Font
##### https://gist.github.com/anthonyeden/0088b07de8951403a643a8485af2709b
##### https://gist.github.com/cosine83/e83c44878a6bdeac0c7c59e3dbfd1f71
Show-Section -Message "Install Developer Fonts" -Emoji "🔤" -Color "Green"

# 字型檔的下載暫存目錄。README 記載的唯一支援用法是 iex (Invoke-RestMethod ...)，此時
# $PSScriptRoot 為空字串，"$PSScriptRoot\Foo.ttf" 會退化成 "\Foo.ttf"（目前磁碟根目錄），
# 整段字型安裝因此無聲失敗。這裡改用與 Visual Studio 安裝相同的受保護暫存目錄
# （ProgramData + GUID + Administrators/SYSTEM-only ACL + High integrity + reparse point 檢查）：
# 本步驟是提權執行的，若把下載的字型放在使用者可寫的可預測路徑（例如 %TEMP% 固定名稱），
# 未提權的行程可以搶先建立該目錄或替換檔案，讓 admin 權限去安裝被掉包的字型檔。
# New-ProtectedInstallerDirectory 會在無法建立/保護目錄時丟出例外。這一整段包在 try 裡，
# 是為了讓字型安裝失敗只降級成一則警告，而不是讓 script 頂層的終止錯誤中斷後面所有步驟。
$fontDownloadDir = $null
try {
    $fontDownloadDir = New-ProtectedInstallerDirectory -Prefix 'CiEnvironmentFonts'
    Show-Info -Message "Font download directory: $fontDownloadDir" -Emoji "📁"
    $fontUrl = "https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/YaHei%20Consolas.ttf";
    $fontFile = "$fontDownloadDir\YaHei.ttf";
    $fontNoto1Url = "https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/NotoSansCJKtc-Black.otf";
    $fontNoto1File = "$fontDownloadDir\NotoSansCJKtc-Black.otf";
    $fontNoto2Url = "https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/NotoSansCJKtc-Bold.otf";
    $fontNoto2File = "$fontDownloadDir\NotoSansCJKtc-Bold.otf";
    $fontNoto3Url = "https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/NotoSansCJKtc-DemiLight.otf";
    $fontNoto3File = "$fontDownloadDir\NotoSansCJKtc-DemiLight.otf";
    $fontNoto4Url = "https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/NotoSansCJKtc-Light.otf";
    $fontNoto4File = "$fontDownloadDir\NotoSansCJKtc-Light.otf";
    $fontNoto5Url = "https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/NotoSansCJKtc-Medium.otf";
    $fontNoto5File = "$fontDownloadDir\NotoSansCJKtc-Medium.otf";
    $fontNoto6Url = "https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/NotoSansCJKtc-Regular.otf";
    $fontNoto6File = "$fontDownloadDir\NotoSansCJKtc-Regular.otf";
    $fontNoto7Url = "https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/NotoSansCJKtc-Thin.otf";
    $fontNoto7File = "$fontDownloadDir\NotoSansCJKtc-Thin.otf";
    $fontNoto8Url = "https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/NotoSansMonoCJKtc-Bold.otf";
    $fontNoto8File = "$fontDownloadDir\NotoSansMonoCJKtc-Bold.otf";
    $fontNoto9Url = "https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/NotoSansMonoCJKtc-Regular.otf";
    $fontNoto9File = "$fontDownloadDir\NotoSansMonoCJKtc-Regular.otf";
    $fontFira01Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFont-Bold.ttf"
    $fontFira01File = "$fontDownloadDir\FiraCodeNerdFont-Bold.ttf";
    $fontFira02Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFont-Light.ttf"
    $fontFira02File = "$fontDownloadDir\FiraCodeNerdFont-Light.ttf";
    $fontFira03Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFont-Medium.ttf"
    $fontFira03File = "$fontDownloadDir\FiraCodeNerdFont-Medium.ttf";
    $fontFira04Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFontMono-Bold.ttf"
    $fontFira04File = "$fontDownloadDir\FiraCodeNerdFontMono-Bold.ttf";
    $fontFira05Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFontMono-Light.ttf"
    $fontFira05File = "$fontDownloadDir\FiraCodeNerdFontMono-Light.ttf";
    $fontFira06Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFontMono-Medium.ttf"
    $fontFira06File = "$fontDownloadDir\FiraCodeNerdFontMono-Medium.ttf";
    $fontFira07Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFontMono-Regular.ttf"
    $fontFira07File = "$fontDownloadDir\FiraCodeNerdFontMono-Regular.ttf";
    $fontFira08Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFontMono-Retina.ttf"
    $fontFira08File = "$fontDownloadDir\FiraCodeNerdFontMono-Retina.ttf";
    $fontFira09Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFontMono-SemiBold.ttf"
    $fontFira09File = "$fontDownloadDir\FiraCodeNerdFontMono-SemiBold.ttf";
    $fontFira10Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFontPropo-Bold.ttf"
    $fontFira10File = "$fontDownloadDir\FiraCodeNerdFontPropo-Bold.ttf";
    $fontFira11Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFontPropo-Light.ttf"
    $fontFira11File = "$fontDownloadDir\FiraCodeNerdFontPropo-Light.ttf";
    $fontFira12Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFontPropo-Medium.ttf"
    $fontFira12File = "$fontDownloadDir\FiraCodeNerdFontPropo-Medium.ttf";
    $fontFira13Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFontPropo-Regular.ttf"
    $fontFira13File = "$fontDownloadDir\FiraCodeNerdFontPropo-Regular.ttf";
    $fontFira14Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFontPropo-Retina.ttf"
    $fontFira14File = "$fontDownloadDir\FiraCodeNerdFontPropo-Retina.ttf";
    $fontFira15Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFontPropo-SemiBold.ttf"
    $fontFira15File = "$fontDownloadDir\FiraCodeNerdFontPropo-SemiBold.ttf";
    $fontFira16Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFont-Regular.ttf"
    $fontFira16File = "$fontDownloadDir\FiraCodeNerdFont-Regular.ttf";
    $fontFira17Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFont-Retina.ttf"
    $fontFira17File = "$fontDownloadDir\FiraCodeNerdFont-Retina.ttf";
    $fontFira18Url="https://github.com/lettucebo/Ci.Environment/raw/master/Fonts/FiraCode/FiraCodeNerdFont-SemiBold.ttf"
    $fontFira18File = "$fontDownloadDir\FiraCodeNerdFont-SemiBold.ttf";

    Show-Info -Message "Downloading YaHei Consolas font..." -Emoji "⬇️"
    Invoke-WebRequest -Uri $fontUrl -OutFile $fontFile
    Show-Info -Message "Downloading NotoSansCJKtc-Black font..." -Emoji "⬇️"
    Invoke-WebRequest -Uri $fontNoto1Url -OutFile $fontNoto1File
    Show-Info -Message "Downloading NotoSansCJKtc-Bold font..." -Emoji "⬇️"
    Invoke-WebRequest -Uri $fontNoto2Url -OutFile $fontNoto2File
    Show-Info -Message "Downloading NotoSansCJKtc-DemiLight font..." -Emoji "⬇️"
    Invoke-WebRequest -Uri $fontNoto3Url -OutFile $fontNoto3File
    Show-Info -Message "Downloading NotoSansCJKtc-Light font..." -Emoji "⬇️"
    Invoke-WebRequest -Uri $fontNoto4Url -OutFile $fontNoto4File
    Show-Info -Message "Downloading NotoSansCJKtc-Medium font..." -Emoji "⬇️"
    Invoke-WebRequest -Uri $fontNoto5Url -OutFile $fontNoto5File
    Show-Info -Message "Downloading NotoSansCJKtc-Regular font..." -Emoji "⬇️"
    Invoke-WebRequest -Uri $fontNoto6Url -OutFile $fontNoto6File
    Show-Info -Message "Downloading NotoSansCJKtc-Thin font..." -Emoji "⬇️"
    Invoke-WebRequest -Uri $fontNoto7Url -OutFile $fontNoto7File
    Show-Info -Message "Downloading NotoSansMonoCJKtc-Bold font..." -Emoji "⬇️"
    Invoke-WebRequest -Uri $fontNoto8Url -OutFile $fontNoto8File
    Show-Info -Message "Downloading NotoSansMonoCJKtc-Regular font..." -Emoji "⬇️"
    Invoke-WebRequest -Uri $fontNoto9Url -OutFile $fontNoto9File

    Show-Info -Message "Downloading FiraCode Nerd fonts (18 files - this may take a while)..." -Emoji "⬇️"
    Invoke-WebRequest -Uri $fontFira01Url -OutFile $fontFira01File
    Invoke-WebRequest -Uri $fontFira02Url -OutFile $fontFira02File
    Invoke-WebRequest -Uri $fontFira03Url -OutFile $fontFira03File
    Invoke-WebRequest -Uri $fontFira04Url -OutFile $fontFira04File
    Invoke-WebRequest -Uri $fontFira05Url -OutFile $fontFira05File
    Invoke-WebRequest -Uri $fontFira06Url -OutFile $fontFira06File
    Invoke-WebRequest -Uri $fontFira07Url -OutFile $fontFira07File
    Invoke-WebRequest -Uri $fontFira08Url -OutFile $fontFira08File
    Invoke-WebRequest -Uri $fontFira09Url -OutFile $fontFira09File
    Invoke-WebRequest -Uri $fontFira10Url -OutFile $fontFira10File
    Invoke-WebRequest -Uri $fontFira11Url -OutFile $fontFira11File
    Invoke-WebRequest -Uri $fontFira12Url -OutFile $fontFira12File
    Invoke-WebRequest -Uri $fontFira13Url -OutFile $fontFira13File
    Invoke-WebRequest -Uri $fontFira14Url -OutFile $fontFira14File
    Invoke-WebRequest -Uri $fontFira15Url -OutFile $fontFira15File
    Invoke-WebRequest -Uri $fontFira16Url -OutFile $fontFira16File
    Invoke-WebRequest -Uri $fontFira17Url -OutFile $fontFira17File
    Invoke-WebRequest -Uri $fontFira18Url -OutFile $fontFira18File

    Show-Info -Message "Installing NotoSans fonts..." -Emoji "📥"
    $notoFailures = @(Install-FontSet -Label 'NotoSans' -Paths @(
        $fontFile, $fontNoto1File, $fontNoto2File, $fontNoto3File, $fontNoto4File,
        $fontNoto5File, $fontNoto6File, $fontNoto7File, $fontNoto8File, $fontNoto9File
    ))
    if ($notoFailures.Count -eq 0) { Show-Success -Message "NotoSans fonts installed." }

    Show-Info -Message "Installing FiraCode fonts..." -Emoji "📥"
    $firaFailures = @(Install-FontSet -Label 'FiraCodeNerdFont' -Paths @(
        $fontFira01File, $fontFira02File, $fontFira03File, $fontFira04File, $fontFira05File,
        $fontFira06File, $fontFira07File, $fontFira08File, $fontFira09File, $fontFira10File,
        $fontFira11File, $fontFira12File, $fontFira13File, $fontFira14File, $fontFira15File,
        $fontFira16File, $fontFira17File, $fontFira18File
    ))

    # 讓已在執行中的應用程式（例如 Intelligent Terminal）刷新字型快取。
    $fontChangeResult = [IntPtr]::Zero
    [void][CiEnvironment.FontApi]::SendMessageTimeout([IntPtr]0xFFFF, 0x001D, [IntPtr]::Zero, [IntPtr]::Zero, 2, 1000, [ref]$fontChangeResult)

    Show-Info -Message "Verifying FiraCode Nerd Font installation..." -Emoji "🔎"
    if (Test-FontFaceInstalled -FaceName "FiraCode Nerd Font Mono") {
        Show-Success -Message "FiraCode fonts installed."
    } elseif ($firaFailures.Count -eq 0) {
        # 每個檔案都安裝成功卻仍查不到字型家族，代表命名假設或登錄檔寫入出了問題。
        Add-StepWarning -Item 'Fonts.FiraCodeNerdFont' -Message "FiraCode Nerd Font Mono is still not resolvable after installing every font file."
    }

} catch {
    Add-StepWarning -Item 'Fonts' -Message "Developer fonts could not be installed: $($_.Exception.Message)"
} finally {
    # 安裝是同步完成的，所以此時清掉受保護的暫存下載目錄是安全的；放在 finally
    # 可確保中途失敗也不會留下殘骸。
    if ($fontDownloadDir) { Remove-Item -LiteralPath $fontDownloadDir -Recurse -Force -ErrorAction SilentlyContinue }
}

# Config Terminal Nerd Font
## 設定 VS Code、VS Code Insiders、Intelligent Terminal 使用 FiraCode Nerd Font Mono
## 讓 Starship 的 Nerd Font 圖示（如 OS icon）正確顯示，避免亂碼
Show-Section -Message "Config Terminal Nerd Font" -Emoji "🔤" -Color "Green"
# 只在字型「確實已安裝」時才寫入 face。指向不存在的字型會讓 Intelligent Terminal / VS Code
# 靜默回退到 Cascadia Mono，Starship 的 Nerd Font 圖示就會變成空白或缺字方塊（tofu）。
# 偏好 FiraCode（有連字）；退而求其次用 Hack Nerd Font —— 它由本腳本上方的
# Install-ChocoPackage -Id "nerd-fonts-hack" 安裝，是另一條獨立的安裝路徑。
$nerdFontFace = $null
foreach ($candidateFace in @("FiraCode Nerd Font Mono", "Hack Nerd Font Mono")) {
    if (Test-FontFaceInstalled -FaceName $candidateFace) { $nerdFontFace = $candidateFace; break }
}
if ($nerdFontFace) {
    Show-Info -Message "Nerd Font face for terminals: $nerdFontFace" -Emoji "🔤"
} else {
    Add-StepWarning -Item 'Fonts.NerdFontFace' -Message "No Nerd Font (FiraCode / Hack) is installed; skipping the Intelligent Terminal and VS Code font-face settings so they are not pointed at a missing font."
}

foreach ($appDataFolder in @("Code", "Code - Insiders")) {
    if (-not $nerdFontFace) { break }
    $vsSettingsDir = "$env:APPDATA\$appDataFolder\User"
    $vsSettingsPath = "$vsSettingsDir\settings.json"
    if (!(Test-Path $vsSettingsDir)) { New-Item -Path $vsSettingsDir -ItemType Directory -Force | Out-Null }
    if (Test-Path $vsSettingsPath) {
        $vsJson = Get-Content $vsSettingsPath -Raw | ConvertFrom-Json
    } else {
        $vsJson = [PSCustomObject]@{}
    }
    if ($vsJson.PSObject.Properties['terminal.integrated.fontFamily']) {
        $vsJson.'terminal.integrated.fontFamily' = $nerdFontFace
    } else {
        $vsJson | Add-Member -NotePropertyName 'terminal.integrated.fontFamily' -NotePropertyValue $nerdFontFace
    }
    $vsJson | ConvertTo-Json -Depth 10 | Set-Content -Path $vsSettingsPath -Encoding UTF8
    Show-Info -Message "Set Nerd Font for $appDataFolder -> $vsSettingsPath" -Emoji "🔤"
}

# Intelligent Terminal: default profile = PowerShell 7 + Nerd Font. {574e775e-...} is the terminal's
# deterministic dynamic-profile GUID for the detected PowerShell 7 (source Windows.Terminal.PowershellCore).
$ps7ProfileGuid = "{574e775e-4f2a-5b96-ac1e-a2962a402336}"
$intelligentTerminalPackage = Get-AppxPackage -Name "Microsoft.IntelligentTerminal" -ErrorAction SilentlyContinue |
    Select-Object -First 1
if (-not $intelligentTerminalPackage) {
    Add-StepWarning -Item 'IntelligentTerminal.Settings' -Message "Microsoft.IntelligentTerminal was not detected; skipping Intelligent Terminal settings."
} else {
    $intelligentTerminalDir = "$env:LOCALAPPDATA\Packages\$($intelligentTerminalPackage.PackageFamilyName)\LocalState"
    $intelligentTerminalSettingsPath = Join-Path $intelligentTerminalDir "settings.json"
    $intelligentTerminalSettingsExisted = Test-Path $intelligentTerminalSettingsPath
    try {
        if ($intelligentTerminalSettingsExisted) {
            $intelligentTerminalJson = Get-Content $intelligentTerminalSettingsPath -Raw | ConvertFrom-Json
            if (-not $intelligentTerminalJson) { $intelligentTerminalJson = [PSCustomObject]@{} }
        } else {
            if (-not (Test-Path $intelligentTerminalDir)) {
                New-Item -ItemType Directory -Path $intelligentTerminalDir -Force | Out-Null
            }
            $intelligentTerminalJson = [PSCustomObject]@{ '$help' = "https://aka.ms/intelligent-terminal-docs" }
        }
        if ($intelligentTerminalJson.PSObject.Properties['defaultProfile']) {
            $intelligentTerminalJson.defaultProfile = $ps7ProfileGuid
        } else {
            $intelligentTerminalJson | Add-Member -NotePropertyName 'defaultProfile' -NotePropertyValue $ps7ProfileGuid
        }
        if (-not $intelligentTerminalJson.PSObject.Properties['profiles']) {
            $intelligentTerminalJson | Add-Member -NotePropertyName 'profiles' -NotePropertyValue ([PSCustomObject]@{})
        }
        if (-not $intelligentTerminalJson.profiles.PSObject.Properties['defaults']) {
            $intelligentTerminalJson.profiles | Add-Member -NotePropertyName 'defaults' -NotePropertyValue ([PSCustomObject]@{})
        }
        # 沒有可用的 Nerd Font 時就不要寫 face，維持終端內建字型，避免指向不存在的字型造成缺字。
        if ($nerdFontFace) {
            if ($intelligentTerminalJson.profiles.defaults.PSObject.Properties['font']) {
                $intelligentTerminalJson.profiles.defaults.font |
                    Add-Member -NotePropertyName 'face' -NotePropertyValue $nerdFontFace -Force
            } else {
                $intelligentTerminalJson.profiles.defaults |
                    Add-Member -NotePropertyName 'font' -NotePropertyValue ([PSCustomObject]@{ face = $nerdFontFace })
            }
        }

        $intelligentTerminalTmp = "$intelligentTerminalSettingsPath.cienv.tmp"
        [System.IO.File]::WriteAllText(
            $intelligentTerminalTmp,
            ($intelligentTerminalJson | ConvertTo-Json -Depth 100),
            (New-Object System.Text.UTF8Encoding($false))
        )
        if ($intelligentTerminalSettingsExisted) {
            [System.IO.File]::Replace(
                $intelligentTerminalTmp,
                $intelligentTerminalSettingsPath,
                "$intelligentTerminalSettingsPath.cienv.bak",
                $false
            )
        } else {
            Move-Item -LiteralPath $intelligentTerminalTmp -Destination $intelligentTerminalSettingsPath -Force
        }

        $intelligentTerminalVerify = Get-Content $intelligentTerminalSettingsPath -Raw | ConvertFrom-Json
        if ($intelligentTerminalVerify.defaultProfile -ne $ps7ProfileGuid) {
            Add-StepWarning -Item 'IntelligentTerminal.Settings' -Message "Intelligent Terminal settings written but defaultProfile did not verify."
        } elseif ($nerdFontFace -and $intelligentTerminalVerify.profiles.defaults.font.face -ne $nerdFontFace) {
            Add-StepWarning -Item 'IntelligentTerminal.FontFace' -Message "Intelligent Terminal defaultProfile verified but profiles.defaults.font.face is '$($intelligentTerminalVerify.profiles.defaults.font.face)' instead of '$nerdFontFace'."
        } else {
            Show-Info -Message "Intelligent Terminal: default profile = PowerShell 7 + Nerd Font -> $intelligentTerminalSettingsPath" -Emoji "🔤"
        }
    } catch {
        Add-StepWarning -Item 'IntelligentTerminal.Settings' -Message "Failed to update Intelligent Terminal settings.json: $($_.Exception.Message)"
    } finally {
        if ($intelligentTerminalTmp -and (Test-Path -LiteralPath $intelligentTerminalTmp)) {
            Remove-Item -LiteralPath $intelligentTerminalTmp -Force -ErrorAction SilentlyContinue
        }
    }
}
Show-Info -Message "Terminal font/profile configuration completed." -Emoji "🔤"

# Set Intelligent Terminal as the DEFAULT TERMINAL APPLICATION so new console windows (cmd,
# PowerShell, etc.) open inside it. GATED: only after the package is installed and both registry
# values read back as its packaged COM handlers.
Show-Section -Message "Set Intelligent Terminal as default terminal application" -Emoji "🖥️" -Color "Green"
$intelligentTerminalDefaultSet = $false
if (Get-AppxPackage -Name "Microsoft.IntelligentTerminal" -ErrorAction SilentlyContinue) {
    $intelligentTerminalConsoleGuid  = "{7ABAC0AD-3AEF-4556-ABE7-C1812594E071}"
    $intelligentTerminalTerminalGuid = "{ECC17785-94ED-4359-B545-0472B7D0275F}"
    try {
        $startupKey = "HKCU:\Console\%%Startup"
        if (-not (Test-Path -LiteralPath $startupKey)) { New-Item -Path $startupKey -Force | Out-Null }
        Set-ItemProperty -LiteralPath $startupKey -Name "DelegationConsole"  -Value $intelligentTerminalConsoleGuid  -Type String
        Set-ItemProperty -LiteralPath $startupKey -Name "DelegationTerminal" -Value $intelligentTerminalTerminalGuid -Type String
        $rbC = (Get-ItemProperty -LiteralPath $startupKey -Name DelegationConsole  -ErrorAction SilentlyContinue).DelegationConsole
        $rbT = (Get-ItemProperty -LiteralPath $startupKey -Name DelegationTerminal -ErrorAction SilentlyContinue).DelegationTerminal
        if ($rbC -eq $intelligentTerminalConsoleGuid -and $rbT -eq $intelligentTerminalTerminalGuid) {
            $intelligentTerminalDefaultSet = $true
            Show-Success -Message "Intelligent Terminal set as the default terminal application."
        } else {
            Add-StepWarning -Item 'IntelligentTerminal.DefaultApplication' -Message "Default-terminal registry write did not verify (console=$rbC, terminal=$rbT)."
        }
    } catch {
        Add-StepWarning -Item 'IntelligentTerminal.DefaultApplication' -Message "Failed to set Intelligent Terminal as the default terminal application: $($_.Exception.Message)"
    }
} else {
    Add-StepWarning -Item 'IntelligentTerminal.DefaultApplication' -Message "Microsoft Intelligent Terminal was not detected; skipping the default-terminal-application setting."
}

Show-Section -Message "Remove Microsoft Windows Terminal" -Emoji "🗑️" -Color "Green"
Remove-MicrosoftWindowsTerminal -DefaultTerminalVerified $intelligentTerminalDefaultSet

function Get-HerdrHomeDirectory {
    if (-not [string]::IsNullOrWhiteSpace($env:HOME)) {
        return [IO.Path]::GetFullPath($env:HOME)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        return [IO.Path]::GetFullPath($env:USERPROFILE)
    }
    throw 'Could not resolve the standard user home directory.'
}

function Get-HerdrConfigDirectory {
    if (-not [string]::IsNullOrWhiteSpace($env:XDG_CONFIG_HOME)) {
        return Join-Path ([IO.Path]::GetFullPath($env:XDG_CONFIG_HOME)) 'herdr'
    }
    if ([string]::IsNullOrWhiteSpace($env:APPDATA)) {
        throw 'APPDATA is unavailable and XDG_CONFIG_HOME is not set.'
    }
    return Join-Path ([IO.Path]::GetFullPath($env:APPDATA)) 'herdr'
}

function Get-HerdrAgentDetectionDirectory {
    return Join-Path (Get-HerdrConfigDirectory) 'agent-detection'
}

function Get-HerdrApiSocketPath {
    if (-not [string]::IsNullOrWhiteSpace($env:HERDR_SOCKET_PATH)) {
        return [IO.Path]::GetFullPath($env:HERDR_SOCKET_PATH)
    }

    $configDirectory = Get-HerdrConfigDirectory
    if (-not [string]::IsNullOrWhiteSpace($env:HERDR_SESSION) -and
        $env:HERDR_SESSION -cne 'default') {
        if ($env:HERDR_SESSION -match '[\\/:*?"<>|]' -or
            $env:HERDR_SESSION -in @('.', '..')) {
            throw "Invalid HERDR_SESSION value: $env:HERDR_SESSION"
        }
        return Join-Path $configDirectory "sessions\$env:HERDR_SESSION\herdr.sock"
    }
    return Join-Path $configDirectory 'herdr.sock'
}

function Get-CopilotConfigDirectory {
    if (-not [string]::IsNullOrWhiteSpace($env:COPILOT_HOME)) {
        $configured = $env:COPILOT_HOME
        if ($configured -eq '~') {
            return Get-HerdrHomeDirectory
        }
        if ($configured -match '^~[\\/]') {
            return Join-Path (Get-HerdrHomeDirectory) $configured.Substring(2)
        }
        return [IO.Path]::GetFullPath($configured)
    }
    return Join-Path (Get-HerdrHomeDirectory) '.copilot'
}

function Get-HerdrCopilotManifestMarker {
    return '# Ci.Environment managed herdr override (herdrdev/herdr#5799, #4329)'
}

function Get-HerdrCopilotManifestVersion {
    return '2026.12.11.1'
}

function Get-HerdrCopilotManifestText {
    @'
# Ci.Environment managed herdr override (herdrdev/herdr#5799, #4329)
id = "copilot"
version = "2026.12.11.1"
min_engine_version = 1
updated_at = "2026-12-11T00:00:00Z"
aliases = ["github-copilot", "ghcs"]

[[rules]]
id = "selection_blocker"
state = "blocked"
priority = 1200
region = "bottom_non_empty_lines(24)"
visible_blocker = true
regex = ['(?im)^│[ \t]*❯[ \t]*(?:\d+\.[ \t]*)?(?:Yes|No|Accept|Decline|Submit)\b[^\n]*│\r?\n(?:^│[^\n]*│\r?\n)*^╰[─]+╯\s*\z']
any = [
  { regex = ['(?im)^│[^\n]*enter (?:to )?(?:select|confirm|submit|accept)[^\n]*·\s*esc (?:to )?cancel[^\n]*│\r?\n(?:^│[^\n]*│\r?\n)*^╰[─]+╯\s*\z'] },
  { regex = ['(?im)^│[^\n]*enter (?:to )?(?:select|confirm|submit|accept)[^\n]*│\r?\n^│[^\n]*esc (?:to )?cancel[^\n]*│\r?\n(?:^│[^\n]*│\r?\n)*^╰[─]+╯\s*\z'] },
  { regex = ['(?im)^│[^\n]*esc (?:to )?cancel[^\n]*│\r?\n^│[^\n]*enter (?:to )?(?:select|confirm|submit|accept)[^\n]*│\r?\n(?:^│[^\n]*│\r?\n)*^╰[─]+╯\s*\z'] },
]

[[rules]]
id = "selection_blocker_unframed"
state = "blocked"
priority = 1190
region = "bottom_non_empty_lines(12)"
visible_blocker = true
contains = ["do you want to run this command?"]
line_regex = [
  '^\s*❯?\s*(?:\d+\.\s+)?(?:Yes|No|Accept|Decline|Submit)\b',
]
regex = ['(?mi)^\s*.*enter (?:to )?(?:select|confirm|submit|accept)\s*·\s*esc (?:to )?cancel\s*\z']

[[rules]]
id = "tasks_detail_running"
state = "working"
priority = 1100
region = "bottom_non_empty_lines(32)"
visible_working = true
any = [
  { regex = ['(?im)^[ \t]*Subagent\b[^\r\n]*·[ \t]*running(?:[ \t]*\([^\r\n)]*\))?[^\r\n]*\r?\n(?:[^\r\n]*\r?\n){0,12}^[ \t]*Esc[ \t]+(?:back[ \t]+to[ \t]+tasks|clear)\b[^\r\n]*\s*\z'] },
  { regex = ['(?im)^╭[─]+╮\r?\n^│[ \t]*Shell Details[ \t]*│\r?\n(?:^│[ \t]*(?:─+[ \t]*)?│\r?\n){0,2}^│[ \t]*Status:[ \t]*[◎◉●\u2801-\u28ff][ \t]*Running(?:[ \t]*\([^\r\n)]*\))?[^\r\n]*│\r?\n(?:^│[^\r\n]*│\r?\n)*^╰[─]+╯\s*\z'] },
]
not = [
  { regex = ['(?im)^[ \t]*(?:← open sidebar[ \t]*·[ \t]*)?(?:Interactive|Plan|Autopilot(?:[ \t]+\([^)]*\))?)[ \t]*·[ \t]*[^·\r\n]+[ \t]*·[ \t]*/[ \t]*(?:commands|comm…|…)[^\r\n]*\s*\z'] },
]

[[rules]]
id = "tasks_detail_idle"
state = "idle"
priority = 1110
region = "bottom_non_empty_lines(16)"
visible_idle = true
any = [
  { regex = ['(?im)^[ \t]*Subagent\b[^\r\n]*·[ \t]*(?:idle|completed|finished)(?:[ \t]*\([^\r\n)]*\))?[^\r\n]*\r?\n(?:[ \t]*Model:[^\r\n]*\r?\n)?(?:[ \t]*\r?\n)*^╻[^\r\n]*\r?\n(?:^┃[^\r\n]*\r?\n)*^╹[^\r\n]*\r?\n(?:[ \t]*\r?\n)*^[ \t]*Esc[ \t]+(?:back[ \t]+to[ \t]+tasks|clear)\b[^\r\n]*\s*\z'] },
  { regex = ['(?im)^╭[─]+╮\r?\n^│[ \t]*Shell Details[ \t]*│\r?\n(?:^│[ \t]*(?:─+[ \t]*)?│\r?\n){0,2}^│[ \t]*Status:[ \t]*(?:○[ \t]*)?(?:Idle|Completed|Finished)\b[^\r\n]*│\r?\n(?:^│[^\r\n]*│\r?\n)*^╰[─]+╯\s*\z'] },
]

[[rules]]
id = "tasks_list_running"
state = "working"
priority = 1050
region = "bottom_non_empty_lines(24)"
visible_working = true
regex = ['(?im)^╭[─]+╮\r?\n^│[ \t]*Tasks[ \t]*│\r?\n(?:^│[^\r\n]*│\r?\n)*^│[ \t]*❯?[ \t]*[◎◉●\u2801-\u28ff][ \t]+[^\r\n]*│\r?\n(?:^│[^\r\n]*│\r?\n)*^╰[─]+╯\s*\z']

[[rules]]
id = "background_agents_working"
state = "working"
priority = 110
region = "bottom_non_empty_lines(14)"
visible_working = true
regex = ['(?im)^[ \t]*(?:[^○◎◉●\u2801-\u28ff\r\n]*·[ \t]*)*[○◎◉●\u2801-\u28ff][ \t]+Waiting for background agents(?:[ \t]|·|$)[^\r\n]*(?:\r?\n[^\r\n]*){0,13}\z']
not = [
  { regex = ['(?im)^╭[─]+╮\r?\n^│[ \t]*Tasks[ \t]*│\r?\n(?:^│[^\r\n]*│\r?\n)*^╰[─]+╯\s*\z'] },
  { regex = ['(?im)^[ \t]*(?:[^○◎◉●\u2801-\u28ff\r\n]*·[ \t]*)*[○◎◉●\u2801-\u28ff][ \t]+(?:Cancelling\b|Waiting for background agents\b|\S[^\r\n]*?(?:(?:ctrl|cmd)\+c|esc(?:[ \t]+(?:again|esc))?)[ \t]+(?:to[ \t]+)?(?:interrupt|stop[ \t]+agents|clear[ \t]+input|edit[ \t]+prompt|cancel)\b)[^\r\n]*(?:\r?\n[^\r\n]*){0,12}^[ \t]*(?:← open sidebar[ \t]*·[ \t]*)?(?:Interactive|Plan|Autopilot(?:[ \t]+\([^)]*\))?)[ \t]*·[ \t]*[^·\r\n]+[ \t]*·[ \t]*/[ \t]*(?:commands|comm…|…)[^\r\n]*(?:\r?\n[^\r\n]*){0,12}\z'] },
  { regex = ['(?im)^[ \t]*(?:[^○◎◉●\u2801-\u28ff\r\n]*·[ \t]*)*[○◎◉●\u2801-\u28ff][ \t]+\S[^\r\n]*\r?\n[ \t]*(?:·[ \t]*)?(?:(?:\d+(?:\.\d+)?[ \t]+[KMG]?i?B)[ \t]+)?(?:(?:ctrl|cmd)\+c|esc(?:[ \t]+(?:again|esc))?)[ \t]+(?:to[ \t]+)?(?:interrupt|stop[ \t]+agents|clear[ \t]+input|edit[ \t]+prompt|cancel)\b[^\r\n]*(?:\r?\n[^\r\n]*){0,11}^[ \t]*(?:← open sidebar[ \t]*·[ \t]*)?(?:Interactive|Plan|Autopilot(?:[ \t]+\([^)]*\))?)[ \t]*·[ \t]*[^·\r\n]+[ \t]*·[ \t]*/[ \t]*(?:commands|comm…|…)[^\r\n]*(?:\r?\n[^\r\n]*){0,12}\z'] },
  { regex = ['(?im)^[ \t]*Subagent\b[^\r\n]*·[ \t]*(?:idle|completed|finished)(?:[ \t]*\([^\r\n)]*\))?[^\r\n]*\r?\n(?:[^\r\n]*\r?\n){0,12}^[ \t]*Esc[ \t]+(?:back[ \t]+to[ \t]+tasks|clear)\b[^\r\n]*\s*\z'] },
  { regex = ['(?im)^╭[─]+╮\r?\n^│[ \t]*Shell Details[ \t]*│\r?\n(?:^│[ \t]*(?:─+[ \t]*)?│\r?\n){0,2}^│[ \t]*Status:[ \t]*(?:○[ \t]*)?(?:Idle|Completed|Finished)\b[^\r\n]*│\r?\n(?:^│[^\r\n]*│\r?\n)*^╰[─]+╯\s*\z'] },
]

[[rules]]
id = "working_interrupt_footer_after_idle"
state = "working"
priority = 108
region = "bottom_non_empty_lines(14)"
visible_working = true
any = [
  { regex = ['(?im)^[ \t]*(?:← open sidebar[ \t]*·[ \t]*)?(?:Interactive|Plan|Autopilot(?:[ \t]+\([^)]*\))?)[ \t]*·[ \t]*[^·\r\n]+[ \t]*·[ \t]*/[ \t]*(?:commands|comm…|…)[^\r\n]*\r?\n(?:[^\r\n]*\r?\n){0,11}^[ \t]*(?:[^○◎◉●\u2801-\u28ff\r\n]*·[ \t]*)*[○◎◉●\u2801-\u28ff][ \t]+(?:Cancelling\b|Waiting for background agents\b|\S[^\r\n]*?(?:(?:ctrl|cmd)\+c|esc(?:[ \t]+(?:again|esc))?)[ \t]+(?:to[ \t]+)?(?:interrupt|stop[ \t]+agents|clear[ \t]+input|edit[ \t]+prompt|cancel)\b)[^\r\n]*(?:\r?\n[^\r\n]*){0,11}\z'] },
  { regex = ['(?im)^[ \t]*(?:← open sidebar[ \t]*·[ \t]*)?(?:Interactive|Plan|Autopilot(?:[ \t]+\([^)]*\))?)[ \t]*·[ \t]*[^·\r\n]+[ \t]*·[ \t]*/[ \t]*(?:commands|comm…|…)[^\r\n]*\r?\n(?:[^\r\n]*\r?\n){0,10}^[ \t]*(?:[^○◎◉●\u2801-\u28ff\r\n]*·[ \t]*)*[○◎◉●\u2801-\u28ff][ \t]+\S[^\r\n]*\r?\n[ \t]*(?:·[ \t]*)?(?:(?:\d+(?:\.\d+)?[ \t]+[KMG]?i?B)[ \t]+)?(?:(?:ctrl|cmd)\+c|esc(?:[ \t]+(?:again|esc))?)[ \t]+(?:to[ \t]+)?(?:interrupt|stop[ \t]+agents|clear[ \t]+input|edit[ \t]+prompt|cancel)\b[^\r\n]*(?:\r?\n[^\r\n]*){0,10}\z'] },
]
not = [
  { regex = ['(?im)^╭[─]+╮\r?\n^│[ \t]*Tasks[ \t]*│\r?\n(?:^│[^\r\n]*│\r?\n)*^╰[─]+╯\s*\z'] },
  { regex = ['(?im)^[ \t]*Subagent\b[^\r\n]*·[ \t]*(?:idle|completed|finished)(?:[ \t]*\([^\r\n)]*\))?[^\r\n]*\r?\n(?:[^\r\n]*\r?\n){0,12}^[ \t]*Esc[ \t]+(?:back[ \t]+to[ \t]+tasks|clear)\b[^\r\n]*\s*\z'] },
  { regex = ['(?im)^╭[─]+╮\r?\n^│[ \t]*Shell Details[ \t]*│\r?\n(?:^│[ \t]*(?:─+[ \t]*)?│\r?\n){0,2}^│[ \t]*Status:[ \t]*(?:○[ \t]*)?(?:Idle|Completed|Finished)\b[^\r\n]*│\r?\n(?:^│[^\r\n]*│\r?\n)*^╰[─]+╯\s*\z'] },
  { regex = ['(?im)^[^\r\n]*/[ \t]*(?:commands|comm…|…)[^\r\n]*\r?\n(?:[^\r\n]*\r?\n){0,4}^[ \t]*[^\r\n]*[○◎◉●\u2801-\u28ff][ \t]+[^\r\n]*(?:(?:ctrl|cmd)\+c|esc(?:[ \t]+(?:again|esc))?)[ \t]+(?:to[ \t]+)?(?:interrupt|stop[ \t]+agents|clear[ \t]+input|edit[ \t]+prompt|cancel)\b[^\r\n]*\r?\n(?:[^\r\n]*\r?\n){0,4}^[^\r\n]*/[ \t]*(?:commands|comm…|…)[^\r\n]*(?:\r?\n[^\r\n]*){0,4}\z'] },
  { regex = ['(?im)^[^\r\n]*/[ \t]*(?:commands|comm…|…)[^\r\n]*\r?\n(?:[^\r\n]*\r?\n){0,3}^[ \t]*[^\r\n]*[○◎◉●\u2801-\u28ff][ \t]+\S[^\r\n]*\r?\n[ \t]*(?:(?:ctrl|cmd)\+c|esc(?:[ \t]+(?:again|esc))?)[ \t]+(?:to[ \t]+)?(?:interrupt|stop[ \t]+agents|clear[ \t]+input|edit[ \t]+prompt|cancel)\b[^\r\n]*\r?\n(?:[^\r\n]*\r?\n){0,3}^[^\r\n]*/[ \t]*(?:commands|comm…|…)[^\r\n]*(?:\r?\n[^\r\n]*){0,4}\z'] },
]

[[rules]]
id = "working_interrupt_footer_wrapped"
state = "working"
priority = 106
region = "bottom_non_empty_lines(14)"
visible_working = true
regex = ['(?im)^[ \t]*(?:[^○◎◉●\u2801-\u28ff\r\n]*·[ \t]*)*[○◎◉●\u2801-\u28ff][ \t]+\S[^\r\n]*\r?\n[ \t]*(?:·[ \t]*)?(?:(?:\d+(?:\.\d+)?[ \t]+[KMG]?i?B)[ \t]+)?(?:(?:ctrl|cmd)\+c|esc(?:[ \t]+(?:again|esc))?)[ \t]+(?:to[ \t]+)?(?:interrupt|stop[ \t]+agents|clear[ \t]+input|edit[ \t]+prompt|cancel)\b[^\r\n]*(?:\r?\n[^\r\n]*){0,12}\z']
not = [
  { regex = ['(?im)^╭[─]+╮\r?\n^│[ \t]*Tasks[ \t]*│\r?\n(?:^│[^\r\n]*│\r?\n)*^╰[─]+╯\s*\z'] },
  { regex = ['(?im)^[ \t]*(?:[^○◎◉●\u2801-\u28ff\r\n]*·[ \t]*)*[○◎◉●\u2801-\u28ff][ \t]+(?:Cancelling\b|Waiting for background agents\b|\S[^\r\n]*?(?:(?:ctrl|cmd)\+c|esc(?:[ \t]+(?:again|esc))?)[ \t]+(?:to[ \t]+)?(?:interrupt|stop[ \t]+agents|clear[ \t]+input|edit[ \t]+prompt|cancel)\b)[^\r\n]*(?:\r?\n[^\r\n]*){0,12}^[ \t]*(?:← open sidebar[ \t]*·[ \t]*)?(?:Interactive|Plan|Autopilot(?:[ \t]+\([^)]*\))?)[ \t]*·[ \t]*[^·\r\n]+[ \t]*·[ \t]*/[ \t]*(?:commands|comm…|…)[^\r\n]*(?:\r?\n[^\r\n]*){0,12}\z'] },
  { regex = ['(?im)^[ \t]*(?:[^○◎◉●\u2801-\u28ff\r\n]*·[ \t]*)*[○◎◉●\u2801-\u28ff][ \t]+\S[^\r\n]*\r?\n[ \t]*(?:·[ \t]*)?(?:(?:\d+(?:\.\d+)?[ \t]+[KMG]?i?B)[ \t]+)?(?:(?:ctrl|cmd)\+c|esc(?:[ \t]+(?:again|esc))?)[ \t]+(?:to[ \t]+)?(?:interrupt|stop[ \t]+agents|clear[ \t]+input|edit[ \t]+prompt|cancel)\b[^\r\n]*(?:\r?\n[^\r\n]*){0,11}^[ \t]*(?:← open sidebar[ \t]*·[ \t]*)?(?:Interactive|Plan|Autopilot(?:[ \t]+\([^)]*\))?)[ \t]*·[ \t]*[^·\r\n]+[ \t]*·[ \t]*/[ \t]*(?:commands|comm…|…)[^\r\n]*(?:\r?\n[^\r\n]*){0,12}\z'] },
  { regex = ['(?im)^[ \t]*Subagent\b[^\r\n]*·[ \t]*(?:idle|completed|finished)(?:[ \t]*\([^\r\n)]*\))?[^\r\n]*\r?\n(?:[^\r\n]*\r?\n){0,12}^[ \t]*Esc[ \t]+(?:back[ \t]+to[ \t]+tasks|clear)\b[^\r\n]*\s*\z'] },
  { regex = ['(?im)^╭[─]+╮\r?\n^│[ \t]*Shell Details[ \t]*│\r?\n(?:^│[ \t]*(?:─+[ \t]*)?│\r?\n){0,2}^│[ \t]*Status:[ \t]*(?:○[ \t]*)?(?:Idle|Completed|Finished)\b[^\r\n]*│\r?\n(?:^│[^\r\n]*│\r?\n)*^╰[─]+╯\s*\z'] },
]

[[rules]]
id = "working_interrupt_footer"
state = "working"
priority = 105
region = "bottom_non_empty_lines(14)"
visible_working = true
any = [
  { regex = ['(?im)^[ \t]*(?:[^○◎◉●\u2801-\u28ff\r\n]*·[ \t]*)*[○◎◉●\u2801-\u28ff][ \t]+Cancelling\b[^\r\n]*(?:\r?\n[^\r\n]*){0,13}\z'] },
  { regex = ['(?im)^[ \t]*(?:[^○◎◉●\u2801-\u28ff\r\n]*·[ \t]*)*[○◎◉●\u2801-\u28ff][ \t]+\S[^\r\n]*?(?:(?:ctrl|cmd)\+c|esc(?:[ \t]+(?:again|esc))?)[ \t]+(?:to[ \t]+)?(?:interrupt|stop[ \t]+agents|clear[ \t]+input|edit[ \t]+prompt|cancel)\b[^\r\n]*(?:\r?\n[^\r\n]*){0,13}\z'] },
]
not = [
  { regex = ['(?im)^╭[─]+╮\r?\n^│[ \t]*Tasks[ \t]*│\r?\n(?:^│[^\r\n]*│\r?\n)*^╰[─]+╯\s*\z'] },
  { regex = ['(?im)^[ \t]*(?:[^○◎◉●\u2801-\u28ff\r\n]*·[ \t]*)*[○◎◉●\u2801-\u28ff][ \t]+(?:Cancelling\b|Waiting for background agents\b|\S[^\r\n]*?(?:(?:ctrl|cmd)\+c|esc(?:[ \t]+(?:again|esc))?)[ \t]+(?:to[ \t]+)?(?:interrupt|stop[ \t]+agents|clear[ \t]+input|edit[ \t]+prompt|cancel)\b)[^\r\n]*(?:\r?\n[^\r\n]*){0,12}^[ \t]*(?:← open sidebar[ \t]*·[ \t]*)?(?:Interactive|Plan|Autopilot(?:[ \t]+\([^)]*\))?)[ \t]*·[ \t]*[^·\r\n]+[ \t]*·[ \t]*/[ \t]*(?:commands|comm…|…)[^\r\n]*(?:\r?\n[^\r\n]*){0,12}\z'] },
  { regex = ['(?im)^[ \t]*(?:[^○◎◉●\u2801-\u28ff\r\n]*·[ \t]*)*[○◎◉●\u2801-\u28ff][ \t]+\S[^\r\n]*\r?\n[ \t]*(?:·[ \t]*)?(?:(?:\d+(?:\.\d+)?[ \t]+[KMG]?i?B)[ \t]+)?(?:(?:ctrl|cmd)\+c|esc(?:[ \t]+(?:again|esc))?)[ \t]+(?:to[ \t]+)?(?:interrupt|stop[ \t]+agents|clear[ \t]+input|edit[ \t]+prompt|cancel)\b[^\r\n]*(?:\r?\n[^\r\n]*){0,11}^[ \t]*(?:← open sidebar[ \t]*·[ \t]*)?(?:Interactive|Plan|Autopilot(?:[ \t]+\([^)]*\))?)[ \t]*·[ \t]*[^·\r\n]+[ \t]*·[ \t]*/[ \t]*(?:commands|comm…|…)[^\r\n]*(?:\r?\n[^\r\n]*){0,12}\z'] },
  { regex = ['(?im)^[ \t]*Subagent\b[^\r\n]*·[ \t]*(?:idle|completed|finished)(?:[ \t]*\([^\r\n)]*\))?[^\r\n]*\r?\n(?:[^\r\n]*\r?\n){0,12}^[ \t]*Esc[ \t]+(?:back[ \t]+to[ \t]+tasks|clear)\b[^\r\n]*\s*\z'] },
  { regex = ['(?im)^╭[─]+╮\r?\n^│[ \t]*Shell Details[ \t]*│\r?\n(?:^│[ \t]*(?:─+[ \t]*)?│\r?\n){0,2}^│[ \t]*Status:[ \t]*(?:○[ \t]*)?(?:Idle|Completed|Finished)\b[^\r\n]*│\r?\n(?:^│[^\r\n]*│\r?\n)*^╰[─]+╯\s*\z'] },
]

[[rules]]
id = "idle_footer"
state = "idle"
priority = 90
region = "bottom_non_empty_lines(14)"
visible_idle = true
regex = ['(?im)^[ \t]*(?:← open sidebar[ \t]*·[ \t]*)?(?:Interactive|Plan|Autopilot(?:[ \t]+\([^)]*\))?)[ \t]*·[ \t]*[^·\r\n]+[ \t]*·[ \t]*/[ \t]*(?:commands|comm…|…)[^\r\n]*(?:\r?\n[^\r\n]*){0,13}\z']
'@
}

function New-HerdrCopilotEvent {
    param(
        [Parameter(Mandatory)][ValidateSet('success', 'info', 'warning')]
        [string]$Level,
        [Parameter(Mandatory)][string]$Item,
        [Parameter(Mandatory)][string]$Message,
        [string]$Status = 'ok'
    )
    [pscustomobject]@{
        level   = $Level
        item    = $Item
        status  = $Status
        message = $Message
    }
}

function Get-HerdrManagedFileState {
    param([Parameter(Mandatory)][string]$Path)
    if (-not [IO.File]::Exists($Path)) {
        return [pscustomobject]@{ Exists = $false; Managed = $false; FirstLine = $null }
    }

    $reader = [IO.StreamReader]::new($Path, [Text.UTF8Encoding]::new($false), $true)
    try {
        $firstLine = $reader.ReadLine()
    } finally {
        $reader.Dispose()
    }
    [pscustomobject]@{
        Exists    = $true
        Managed   = [string]::Equals(
            $firstLine,
            (Get-HerdrCopilotManifestMarker),
            [StringComparison]::Ordinal
        )
        FirstLine = $firstLine
    }
}

function Get-HerdrInnermostException {
    param([Parameter(Mandatory)][Exception]$Exception)
    $current = $Exception
    while ($null -ne $current.InnerException) {
        $current = $current.InnerException
    }
    return $current
}

function Test-HerdrTransientLockException {
    param([Parameter(Mandatory)][Exception]$Exception)
    $cause = Get-HerdrInnermostException -Exception $Exception
    if ($cause -is [ComponentModel.Win32Exception] -and
        @(5, 32, 33) -contains $cause.NativeErrorCode) {
        return $true
    }
    return @(
        [int]0x80070005,
        [int]0x80070020,
        [int]0x80070021
    ) -contains [int]$cause.HResult
}

function Move-HerdrCopilotManifestFile {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [string]$Backup,
        [Parameter(Mandatory)][bool]$DestinationExists
    )
    if ($DestinationExists) {
        [IO.File]::Replace($Source, $Destination, $Backup, $false)
    } else {
        [IO.File]::Move($Source, $Destination)
    }
}

function Install-HerdrCopilotManifestOverride {
    $manifestDirectory = Get-HerdrAgentDetectionDirectory
    $manifestPath = Join-Path $manifestDirectory 'copilot.toml'
    $manifestText = Get-HerdrCopilotManifestText
    $events = [Collections.Generic.List[object]]::new()
    $temporaryPath = $null
    $backupPath = $null
    $preserveBackup = $false

    try {
        [IO.Directory]::CreateDirectory($manifestDirectory) | Out-Null
        $initial = Get-HerdrManagedFileState -Path $manifestPath
        if ($initial.Exists -and -not $initial.Managed) {
            $events.Add((New-HerdrCopilotEvent -Level 'warning' -Item 'herdr.copilot-manifest' `
                -Status 'manual_action_required' `
                -Message "Preserved the existing unmanaged Herdr Copilot manifest at '$manifestPath'; remove or mark it as Ci.Environment-managed before rerunning Step 3."))
            return [pscustomobject]@{ Applied = $false; ManifestPath = $manifestPath; Events = @($events) }
        }

        $temporaryPath = "$manifestPath.$([guid]::NewGuid().ToString('N')).tmp"
        $backupPath = "$manifestPath.$([guid]::NewGuid().ToString('N')).bak"
        [IO.File]::WriteAllText($temporaryPath, $manifestText, [Text.UTF8Encoding]::new($false))
        $retryDelays = @(150, 250, 500, 750, 1000)
        $attempt = 0

        while ($true) {
            $current = Get-HerdrManagedFileState -Path $manifestPath
            if ($current.Exists -and -not $current.Managed) {
                $events.Add((New-HerdrCopilotEvent -Level 'warning' -Item 'herdr.copilot-manifest' `
                    -Status 'manual_action_required' `
                    -Message "The Herdr Copilot manifest changed to an unmanaged file while Step 3 was writing '$manifestPath'; it was preserved without further writes."))
                return [pscustomobject]@{ Applied = $false; ManifestPath = $manifestPath; Events = @($events) }
            }

            try {
                Move-HerdrCopilotManifestFile -Source $temporaryPath -Destination $manifestPath `
                    -Backup $backupPath -DestinationExists $current.Exists
                $writtenBytes = [IO.File]::ReadAllBytes($manifestPath)
                $expectedBytes = [Text.UTF8Encoding]::new($false).GetBytes($manifestText)
                if (-not [Convert]::ToHexString($writtenBytes).Equals(
                        [Convert]::ToHexString($expectedBytes),
                        [StringComparison]::Ordinal
                    )) {
                    throw "The written Herdr Copilot manifest did not verify: $manifestPath"
                }

                if ($current.Exists -and [IO.File]::Exists($backupPath)) {
                    $backup = Get-HerdrManagedFileState -Path $backupPath
                    if (-not $backup.Managed) {
                        $restoreBackupPath = "$manifestPath.$([guid]::NewGuid().ToString('N')).restore.bak"
                        try {
                            [IO.File]::Replace(
                                $backupPath,
                                $manifestPath,
                                $restoreBackupPath,
                                $false
                            )
                        } catch {
                            $preserveBackup = $true
                            throw "The Herdr Copilot manifest changed to an unmanaged file during replacement. The original content was preserved at '$backupPath' but automatic restoration failed: $($_.Exception.Message)"
                        }
                        if ([IO.File]::Exists($restoreBackupPath)) {
                            $newer = Get-HerdrManagedFileState -Path $restoreBackupPath
                            if (-not $newer.Managed) {
                                throw "A second unmanaged edit appeared during restoration and was preserved at '$restoreBackupPath'."
                            }
                            [IO.File]::Delete($restoreBackupPath)
                        }
                        $events.Add((New-HerdrCopilotEvent -Level 'warning' -Item 'herdr.copilot-manifest' `
                            -Status 'manual_action_required' `
                            -Message "The Herdr Copilot manifest changed to an unmanaged file during replacement; the original file was restored and the Step 3 update was not applied."))
                        return [pscustomobject]@{ Applied = $false; ManifestPath = $manifestPath; Events = @($events) }
                    }
                    [IO.File]::Delete($backupPath)
                }

                $events.Add((New-HerdrCopilotEvent -Level 'success' -Item 'herdr.copilot-manifest' `
                    -Message "Wrote managed Herdr Copilot state-detection rules to '$manifestPath'."))
                return [pscustomobject]@{ Applied = $true; ManifestPath = $manifestPath; Events = @($events) }
            } catch {
                if (-not (Test-HerdrTransientLockException -Exception $_.Exception) -or
                    $attempt -ge $retryDelays.Count) {
                    throw
                }
                Start-Sleep -Milliseconds $retryDelays[$attempt]
                $attempt++
            }
        }
    } catch {
        $events.Add((New-HerdrCopilotEvent -Level 'warning' -Item 'herdr.copilot-manifest' `
            -Message "Failed to install the managed Herdr Copilot manifest at '$manifestPath': $($_.Exception.Message)"))
        return [pscustomobject]@{ Applied = $false; ManifestPath = $manifestPath; Events = @($events) }
    } finally {
        if ($temporaryPath -and [IO.File]::Exists($temporaryPath)) {
            [IO.File]::Delete($temporaryPath)
        }
        if (-not $preserveBackup -and $backupPath -and [IO.File]::Exists($backupPath)) {
            $backupState = Get-HerdrManagedFileState -Path $backupPath
            if ($backupState.Managed) { [IO.File]::Delete($backupPath) }
            else { $preserveBackup = $true }
        }
    }
}

function Invoke-HerdrProcess {
    param(
        [Parameter(Mandatory)][string]$Executable,
        [string[]]$ArgumentList = @(),
        [int]$TimeoutSeconds = 30,
        [string]$WorkingDirectory = [Environment]::SystemDirectory,
        [AllowNull()][string]$StandardInputText
    )
    $process = $null
    $clock = [Diagnostics.Stopwatch]::new()
    try {
        $clock.Start()
        $start = [Diagnostics.ProcessStartInfo]::new()
        $start.FileName = $Executable
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.WorkingDirectory = $WorkingDirectory
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
        $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
        $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
        foreach ($argument in $ArgumentList) {
            $start.ArgumentList.Add([string]$argument)
        }

        $process = [Diagnostics.Process]::new()
        $process.StartInfo = $start
        if (-not $process.Start()) {
            return [pscustomobject]@{
                ExitCode = -1
                StdOut = ''
                StdErr = "Could not start process '$Executable'."
            }
        }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if ($null -ne $StandardInputText) {
            $stdin = $process.StandardInput.WriteAsync($StandardInputText)
            $remaining = [int][Math]::Max(
                1,
                ($TimeoutSeconds * 1000) - $clock.ElapsedMilliseconds
            )
            try {
                if (-not $stdin.Wait($remaining)) {
                    throw [TimeoutException]::new(
                        "stdin remained blocked for more than $TimeoutSeconds seconds"
                    )
                }
            } catch {
                $killFailure = $null
                try {
                    $process.Kill($true)
                    $null = $process.WaitForExit(5000)
                } catch {
                    $killFailure = $_.Exception.Message
                }
                $message = "Process '$Executable' stdin timed out after $TimeoutSeconds seconds: $($_.Exception.Message)"
                if ($killFailure) {
                    $message += " Process-tree termination also failed: $killFailure"
                }
                return [pscustomobject]@{
                    ExitCode = -1
                    StdOut = ''
                    StdErr = $message
                }
            }
        }
        $process.StandardInput.Close()
        $remaining = [int][Math]::Max(
            1,
            ($TimeoutSeconds * 1000) - $clock.ElapsedMilliseconds
        )
        if (-not $process.WaitForExit($remaining)) {
            $killFailure = $null
            try {
                $process.Kill($true)
                $null = $process.WaitForExit(5000)
            } catch {
                $killFailure = $_.Exception.Message
            }
            $timeoutMessage = "Process '$Executable' timed out after $TimeoutSeconds seconds; backend completion is unknown."
            if ($killFailure) {
                $timeoutMessage += " Process-tree termination also failed: $killFailure"
            }
            return [pscustomobject]@{
                ExitCode = -1
                StdOut = ''
                StdErr = $timeoutMessage
            }
        }

        $remaining = [int][Math]::Max(
            1,
            ($TimeoutSeconds * 1000) - $clock.ElapsedMilliseconds
        )
        if (-not $stdout.Wait([Math]::Min($remaining, 5000)) -or
            -not $stderr.Wait([Math]::Min($remaining, 5000))) {
            return [pscustomobject]@{
                ExitCode = -1
                StdOut = ''
                StdErr = "Process '$Executable' output did not drain within 5 seconds."
            }
        }
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            StdOut = [string]$stdout.Result
            StdErr = [string]$stderr.Result
        }
    } catch {
        return [pscustomobject]@{
            ExitCode = -1
            StdOut = ''
            StdErr = "Process invocation failed for '$Executable': $($_.Exception.Message)"
        }
    } finally {
        if ($null -ne $process) { $process.Dispose() }
    }
}

function Test-HerdrCopilotReloadPayload {
    param(
        [Parameter(Mandatory)][string]$Json,
        [Parameter(Mandatory)][string]$ManifestPath
    )
    try {
        $response = ConvertFrom-Json -InputObject $Json -NoEnumerate -ErrorAction Stop
    } catch {
        return [pscustomobject]@{ Valid = $false; Message = "invalid JSON: $($_.Exception.Message)" }
    }
    if ($response -isnot [pscustomobject]) {
        return [pscustomobject]@{ Valid = $false; Message = 'Herdr reload response must be one JSON object.' }
    }
    $errorProperty = $response.PSObject.Properties['error']
    if ($null -ne $errorProperty -and $null -ne $errorProperty.Value) {
        return [pscustomobject]@{
            Valid = $false
            Message = 'Herdr reload response contains an error.'
        }
    }

    $resultProperty = $response.PSObject.Properties['result']
    if ($null -eq $resultProperty -or $resultProperty.Value -isnot [pscustomobject]) {
        return [pscustomobject]@{ Valid = $false; Message = 'Herdr reload response result must be an object.' }
    }
    $manifestsProperty = $resultProperty.Value.PSObject.Properties['manifests']
    if ($null -eq $manifestsProperty -or $manifestsProperty.Value -isnot [Array]) {
        return [pscustomobject]@{ Valid = $false; Message = 'Herdr reload response manifests must be an array.' }
    }

    $copilotEntries = [Collections.Generic.List[object]]::new()
    foreach ($candidate in $manifestsProperty.Value) {
        if ($candidate -isnot [pscustomobject]) {
            return [pscustomobject]@{ Valid = $false; Message = 'Herdr manifest entries must be objects.' }
        }
        $agentProperty = $candidate.PSObject.Properties['agent']
        if ($null -eq $agentProperty -or $agentProperty.Value -isnot [string]) {
            return [pscustomobject]@{ Valid = $false; Message = 'Herdr manifest agent must be a scalar string.' }
        }
        if ($agentProperty.Value -ceq 'copilot') {
            $copilotEntries.Add($candidate)
        }
    }
    if ($copilotEntries.Count -ne 1) {
        return [pscustomobject]@{
            Valid = $false
            Message = "Herdr reload returned $($copilotEntries.Count) Copilot manifest entries."
        }
    }
    $entry = $copilotEntries[0]
    $sourceProperty = $entry.PSObject.Properties['source']
    $sourceKindProperty = $entry.PSObject.Properties['source_kind']
    $activeVersionProperty = $entry.PSObject.Properties['active_version']
    $shadowingProperty = $entry.PSObject.Properties['local_override_shadowing_remote']
    $warningProperty = $entry.PSObject.Properties['warning']
    if ($null -eq $sourceProperty -or $sourceProperty.Value -isnot [string] -or
        $null -eq $sourceKindProperty -or $sourceKindProperty.Value -isnot [string] -or
        $null -eq $activeVersionProperty -or $activeVersionProperty.Value -isnot [string] -or
        $null -eq $shadowingProperty -or $shadowingProperty.Value -isnot [bool]) {
        return [pscustomobject]@{
            Valid = $false
            Message = 'Herdr Copilot manifest source, source_kind, active_version, and local_override_shadowing_remote must be scalar values with the expected types.'
        }
    }
    $warning = ''
    if ($null -ne $warningProperty) {
        if ($warningProperty.Value -isnot [string]) {
            return [pscustomobject]@{
                Valid = $false
                Message = 'Herdr Copilot manifest warning must be omitted or a scalar string.'
            }
        }
        $warning = $warningProperty.Value
    }

    $expectedSource = [IO.Path]::GetFullPath($ManifestPath)
    $actualSource = $null
    try {
        $actualSource = [IO.Path]::GetFullPath($sourceProperty.Value)
    } catch {
        return [pscustomobject]@{ Valid = $false; Message = "Herdr returned an invalid Copilot manifest source." }
    }
    if ($sourceKindProperty.Value -cne 'local override' -or
        -not [string]::Equals($actualSource, $expectedSource, [StringComparison]::OrdinalIgnoreCase) -or
        $activeVersionProperty.Value -cne (Get-HerdrCopilotManifestVersion) -or
        -not $shadowingProperty.Value -or
        -not [string]::IsNullOrWhiteSpace($warning)) {
        return [pscustomobject]@{
            Valid = $false
            Message = "Copilot manifest reload did not verify (source='$($sourceProperty.Value)', kind='$($sourceKindProperty.Value)', version='$($activeVersionProperty.Value)', shadowing='$($shadowingProperty.Value)', warning='$warning')."
        }
    }
    return [pscustomobject]@{ Valid = $true; Message = "Herdr loaded Copilot manifest $(Get-HerdrCopilotManifestVersion) from '$expectedSource'." }
}

function Invoke-HerdrCopilotManifestReload {
    param(
        [Parameter(Mandatory)][string]$HerdrExecutable,
        [Parameter(Mandatory)][string]$ManifestPath,
        [int]$TimeoutSeconds = 15,
        [string]$SocketPath
    )
    if ([string]::IsNullOrWhiteSpace($SocketPath)) {
        $SocketPath = Get-HerdrApiSocketPath
    }
    if (-not [IO.File]::Exists($SocketPath)) {
        return @(New-HerdrCopilotEvent -Level 'info' -Item 'herdr.copilot-manifest.reload' `
            -Message "Herdr session '$SocketPath' is not running; the managed Copilot manifest will load when Herdr starts.")
    }

    $reload = Invoke-HerdrProcess -Executable $HerdrExecutable `
        -ArgumentList @('server', 'reload-agent-manifests') -TimeoutSeconds $TimeoutSeconds
    if ($reload.ExitCode -ne 0) {
        return @(New-HerdrCopilotEvent -Level 'warning' -Item 'herdr.copilot-manifest.reload' `
            -Status 'manual_action_required' `
            -Message "Could not reload Herdr agent manifests (exit $($reload.ExitCode)): $($reload.StdErr) $($reload.StdOut)")
    }

    $validation = Test-HerdrCopilotReloadPayload -Json $reload.StdOut -ManifestPath $ManifestPath
    if (-not $validation.Valid) {
        return @(New-HerdrCopilotEvent -Level 'warning' -Item 'herdr.copilot-manifest.reload' `
            -Status 'manual_action_required' -Message $validation.Message)
    }
    return @(New-HerdrCopilotEvent -Level 'success' -Item 'herdr.copilot-manifest.reload' `
        -Message $validation.Message)
}

function Test-HerdrCopilotCliInstalled {
    param([Parameter(Mandatory)][string]$CopilotConfigDirectory)
    if (Get-Command copilot -CommandType Application -ErrorAction SilentlyContinue) {
        return $true
    }
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'GitHubCopilotCLI\copilot.exe'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\copilot.exe')
    )
    if ($candidates | Where-Object { [IO.File]::Exists($_) } | Select-Object -First 1) {
        return $true
    }
    return [IO.Directory]::Exists($CopilotConfigDirectory)
}

function Install-HerdrCopilotIntegration {
    param([Parameter(Mandatory)][string]$HerdrExecutable)
    $copilotDirectory = Get-CopilotConfigDirectory
    if (-not (Test-HerdrCopilotCliInstalled -CopilotConfigDirectory $copilotDirectory)) {
        return @(New-HerdrCopilotEvent -Level 'warning' -Item 'herdr.copilot-integration' `
            -Status 'manual_action_required' `
            -Message 'GitHub Copilot CLI was not found, so the Herdr Copilot integration was not installed.')
    }

    try {
        if (-not [IO.Directory]::Exists($copilotDirectory)) {
            [IO.Directory]::CreateDirectory($copilotDirectory) | Out-Null
        }
        $install = Invoke-HerdrProcess -Executable $HerdrExecutable `
            -ArgumentList @('integration', 'install', 'copilot') -TimeoutSeconds 30
        if ($install.ExitCode -ne 0) {
            return @(New-HerdrCopilotEvent -Level 'warning' -Item 'herdr.copilot-integration' `
                -Message "Herdr Copilot integration install failed with exit $($install.ExitCode): $($install.StdErr) $($install.StdOut)")
        }

        $status = Invoke-HerdrProcess -Executable $HerdrExecutable `
            -ArgumentList @('integration', 'status') -TimeoutSeconds 15
        if ($status.ExitCode -ne 0 -or
            $status.StdOut -notmatch '(?m)^copilot: current \(v\d+\) ') {
            return @(New-HerdrCopilotEvent -Level 'warning' -Item 'herdr.copilot-integration' `
                -Message "Herdr Copilot integration did not verify as current: $($status.StdErr) $($status.StdOut)")
        }
        return @(New-HerdrCopilotEvent -Level 'success' -Item 'herdr.copilot-integration' `
            -Message "Herdr Copilot integration is current in '$copilotDirectory'.")
    } catch {
        return @(New-HerdrCopilotEvent -Level 'warning' -Item 'herdr.copilot-integration' `
            -Message "Failed to install the Herdr Copilot integration: $($_.Exception.Message)")
    }
}

function Test-HerdrMediumIntegrity {
    $whoamiPath = Join-Path ([Environment]::SystemDirectory) 'whoami.exe'
    if (-not [IO.File]::Exists($whoamiPath)) { return $false }
    $groups = & $whoamiPath /groups /fo csv /nh 2>$null
    if ($LASTEXITCODE -ne 0) { return $false }
    $joined = ($groups -join "`n")
    return ($joined -match 'S-1-16-8192') -and ($joined -notmatch 'S-1-16-(?:12288|16384)')
}

function Invoke-HerdrCopilotWorker {
    param(
        [Parameter(Mandatory)][string]$ExpectedDesktopSid,
        [Parameter(Mandatory)][string]$HerdrExecutable
    )
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if ($identity.User.Value -cne $ExpectedDesktopSid -or
        $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -or
        -not (Test-HerdrMediumIntegrity)) {
        throw 'The Herdr worker did not run as the expected desktop user at Medium integrity.'
    }

    $events = [Collections.Generic.List[object]]::new()
    $manifest = Install-HerdrCopilotManifestOverride
    foreach ($setupEvent in @($manifest.Events)) { $events.Add($setupEvent) }
    if ($manifest.Applied) {
        foreach ($setupEvent in @(Invoke-HerdrCopilotManifestReload `
                    -HerdrExecutable $HerdrExecutable `
                    -ManifestPath $manifest.ManifestPath)) {
            $events.Add($setupEvent)
        }
    }
    foreach ($setupEvent in @(Install-HerdrCopilotIntegration -HerdrExecutable $HerdrExecutable)) {
        $events.Add($setupEvent)
    }
    return [pscustomobject]@{
        type   = 'herdr-copilot-worker'
        events = @($events)
    }
}

function Get-HerdrCopilotWorkerScript {
    param(
        [Parameter(Mandatory)][string]$ExpectedDesktopSid,
        [Parameter(Mandatory)][string]$HerdrExecutable
    )
    $functionNames = @(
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
        'Invoke-HerdrCopilotWorker'
    )
    $definitions = foreach ($name in $functionNames) {
        $command = Get-Command $name -CommandType Function -ErrorAction Stop
        "function $name {`n$($command.Definition)`n}"
    }
    $payloadJson = @{
        expectedDesktopSid = $ExpectedDesktopSid
        herdrExecutable = $HerdrExecutable
    } | ConvertTo-Json -Compress
    $payloadBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($payloadJson))
    @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new(`$false)
`$OutputEncoding = [Console]::OutputEncoding
if (Get-Variable -Name PSStyle -ErrorAction SilentlyContinue) {
    `$PSStyle.OutputRendering = 'PlainText'
}
$($definitions -join "`n`n")
`$payload = [Text.Encoding]::UTF8.GetString(
    [Convert]::FromBase64String('$payloadBase64')
) | ConvertFrom-Json -NoEnumerate
try {
    `$result = Invoke-HerdrCopilotWorker ``
        -ExpectedDesktopSid `$payload.expectedDesktopSid ``
        -HerdrExecutable `$payload.herdrExecutable
} catch {
    `$result = [ordered]@{
        type = 'herdr-copilot-worker'
        events = @([ordered]@{
            level = 'warning'
            item = 'herdr.copilot'
            status = 'manual_action_required'
            message = "Herdr Copilot setup stopped before mutation: `$(`$_.Exception.Message)"
        })
    }
}
[Console]::Out.Write((`$result | ConvertTo-Json -Depth 10 -Compress))
"@
}

function Test-HerdrProtectedPath {
    param([Parameter(Mandatory)][string]$Path)
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $trusted = @('S-1-5-32-544', 'S-1-5-18')
        if (-not $acl.AreAccessRulesProtected -or
            $trusted -notcontains $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value) {
            return $false
        }
        $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
        if ($rules.Count -ne 2) { return $false }
        foreach ($sid in $trusted) {
            $matching = @($rules | Where-Object {
                $_.IdentityReference.Value -eq $sid -and
                $_.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
                $_.FileSystemRights -eq [Security.AccessControl.FileSystemRights]::FullControl
            })
            if ($matching.Count -ne 1) { return $false }
        }
        return $true
    } catch {
        return $false
    }
}

function Test-HerdrGsudoCopy {
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string]$Executable
    )
    try {
        if (-not (Test-HerdrProtectedPath -Path $Directory) -or
            -not (Test-HerdrProtectedPath -Path $Executable)) {
            return $false
        }
        $signature = Get-AuthenticodeSignature -LiteralPath $Executable -ErrorAction Stop
        $certificate = $signature.SignerCertificate
        $version = $null
        $info = (Get-Item -LiteralPath $Executable -ErrorAction Stop).VersionInfo
        return ($signature.Status -eq 'Valid' -and $null -ne $certificate -and
            $certificate.GetNameInfo(
                [Security.Cryptography.X509Certificates.X509NameType]::SimpleName,
                $false
            ) -ceq 'Gerardo Grignoli' -and
            $certificate.Subject -match '(^|,\s*)CN=Gerardo Grignoli(,|$)' -and
            $certificate.Subject -match '(^|,\s*)O=Gerardo Grignoli(,|$)' -and
            [version]::TryParse($info.FileVersion, [ref]$version) -and
            $version -ge [version]'2.6.1')
    } catch {
        return $false
    }
}

function Remove-HerdrProtectedGsudoCopy {
    param([object]$Copy)
    if ($null -eq $Copy -or $Copy -isnot [pscustomobject] -or
        $Copy.Directory -isnot [string] -or $Copy.Executable -isnot [string]) {
        return
    }
    $root = [Environment]::GetFolderPath('CommonApplicationData')
    if ((Split-Path $Copy.Directory -Parent) -cne $root -or
        (Split-Path $Copy.Directory -Leaf) -notmatch '^CiEnvironmentHerdr-[a-f0-9]{32}$' -or
        $Copy.Executable -cne (Join-Path $Copy.Directory 'gsudo.exe')) {
        throw 'Refusing unexpected Herdr gsudo staging cleanup path.'
    }
    if ([IO.File]::Exists($Copy.Executable)) {
        [IO.File]::Delete($Copy.Executable)
    }
    if ([IO.Directory]::Exists($Copy.Directory)) {
        [IO.Directory]::Delete($Copy.Directory, $false)
    }
}

function New-HerdrProtectedGsudoCopy {
    $copy = $null
    try {
        $programData = [Environment]::GetFolderPath('CommonApplicationData')
        if ([string]::IsNullOrWhiteSpace($programData) -or
            $env:ProgramData -cne $programData -or
            -not [IO.Directory]::Exists($programData) -or
            ((Get-Item -LiteralPath $programData -Force -ErrorAction Stop).Attributes -band
                [IO.FileAttributes]::ReparsePoint)) {
            throw 'Untrusted ProgramData staging root.'
        }

        $sourceCommand = Get-Command gsudo.exe -CommandType Application -ErrorAction Stop
        $sourcePath = $sourceCommand.Source
        if ([string]::IsNullOrWhiteSpace($sourcePath) -or $sourcePath.StartsWith('\\') -or
            -not [IO.Path]::IsPathRooted($sourcePath)) {
            throw 'No local gsudo.exe source.'
        }
        $source = Get-Item -LiteralPath $sourcePath -Force -ErrorAction Stop
        if ($source.PSIsContainer -or $source.Name -ine 'gsudo.exe' -or
            ($source.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Invalid gsudo.exe source.'
        }
        $parent = Get-Item -LiteralPath $source.DirectoryName -Force -ErrorAction Stop
        if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            if ($parent.Name -ine 'Current' -or @($parent.Target).Count -ne 1) {
                throw 'Unknown gsudo.exe source redirect.'
            }
            $target = [string]$parent.Target
            if (-not [IO.Path]::IsPathRooted($target)) {
                $target = Join-Path $parent.Parent.FullName $target
            }
            $sourcePath = Join-Path ([IO.Path]::GetFullPath($target)) 'gsudo.exe'
        }
        $sourcePath = [IO.Path]::GetFullPath($sourcePath)
        if ($sourcePath.StartsWith('\\')) { throw 'UNC gsudo.exe source is not allowed.' }
        $current = $sourcePath
        while ($current) {
            if ((Get-Item -LiteralPath $current -Force -ErrorAction Stop).Attributes -band
                [IO.FileAttributes]::ReparsePoint) {
                throw "Unexpected gsudo.exe source redirect: $current"
            }
            if ($current -eq [IO.Path]::GetPathRoot($current)) { break }
            $current = Split-Path -Parent $current
        }

        $directory = New-ProtectedInstallerDirectory -Parent $programData `
            -Prefix 'CiEnvironmentHerdr'
        $copy = [pscustomobject]@{
            Directory  = $directory
            Executable = (Join-Path $directory 'gsudo.exe')
        }
        $file = New-ProtectedInstallerFile -Directory $directory -Name 'gsudo.exe'
        if ($file -cne $copy.Executable -or
            -not (Test-HerdrProtectedPath -Path $directory) -or
            -not (Test-HerdrProtectedPath -Path $file)) {
            throw 'Unsafe protected gsudo.exe staging path.'
        }
        [IO.File]::WriteAllBytes($file, [IO.File]::ReadAllBytes($sourcePath))
        if (-not (Test-HerdrGsudoCopy -Directory $directory -Executable $file)) {
            throw 'Protected gsudo.exe publisher, version, signature, or ACL verification failed.'
        }
        return $copy
    } catch {
        $failure = $_.Exception
        $cleanupFailure = $null
        if ($null -ne $copy) {
            try {
                Remove-HerdrProtectedGsudoCopy -Copy $copy
            } catch {
                $cleanupFailure = $_.Exception
            }
        }
        if ($null -ne $cleanupFailure) {
            throw "Failed to prepare the protected gsudo staging copy: $($failure.Message) Staging cleanup also failed: $($cleanupFailure.Message)"
        }
        throw $failure
    }
}

function Get-HerdrInteractiveDesktopSid {
    param([Parameter(Mandatory)][string]$ExpectedSid)
    $owners = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($process in @(Get-CimInstance -ClassName Win32_Process -Filter "Name='explorer.exe'" `
        -ErrorAction Stop)) {
        $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -ErrorAction Stop
        if (-not [string]::IsNullOrWhiteSpace($owner.Sid)) {
            $owners.Add($owner.Sid) | Out-Null
        }
    }
    if ($owners.Count -ne 1 -or -not $owners.Contains($ExpectedSid)) {
        throw "The interactive desktop user SID could not be uniquely verified as '$ExpectedSid'."
    }
    return $ExpectedSid
}

function Get-HerdrTrustedPowerShell7 {
    $path = Join-Path $PSHOME 'pwsh.exe'
    $programFiles = [Environment]::GetFolderPath('ProgramFiles')
    $fullPath = [IO.Path]::GetFullPath($path)
    $programFilesRoot = [IO.Path]::GetFullPath($programFiles).TrimEnd('\') + '\'
    if (-not $fullPath.StartsWith($programFilesRoot, [StringComparison]::OrdinalIgnoreCase) -or
        -not [IO.File]::Exists($fullPath)) {
        throw "PowerShell 7 was not found under the trusted Program Files root: $fullPath"
    }
    $current = $fullPath
    while ($current) {
        $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "PowerShell 7 trust path contains a reparse point: $current"
        }
        if ($current -eq [IO.Path]::GetPathRoot($current)) { break }
        $current = Split-Path -Parent $current
    }
    $signature = Get-AuthenticodeSignature -LiteralPath $fullPath -ErrorAction Stop
    if ($signature.Status -ne 'Valid' -or $null -eq $signature.SignerCertificate -or
        $signature.SignerCertificate.Subject -notmatch 'Microsoft Corporation') {
        throw "PowerShell 7 signature did not verify: $($signature.Status)"
    }
    return $fullPath
}

function Write-HerdrCopilotSetupResult {
    param([Parameter(Mandatory)][object]$Result)
    if ($Result -isnot [pscustomobject] -or $Result.type -cne 'herdr-copilot-worker') {
        throw 'The Herdr Copilot worker returned an invalid result type.'
    }
    $events = @($Result.events)
    if ($events.Count -eq 0) {
        throw 'The Herdr Copilot worker returned no events.'
    }
    foreach ($setupEvent in $events) {
        if ($setupEvent -isnot [pscustomobject] -or $setupEvent.level -isnot [string] -or
            $setupEvent.item -isnot [string] -or $setupEvent.message -isnot [string]) {
            throw 'The Herdr Copilot worker returned an invalid event.'
        }
        switch ($setupEvent.level) {
            'success' { Show-Success -Message $setupEvent.message }
            'info' { Show-Info -Message $setupEvent.message -Emoji '🧭' }
            'warning' {
                $status = if ([string]::IsNullOrWhiteSpace($setupEvent.status)) {
                    'failed'
                } else {
                    [string]$setupEvent.status
                }
                Add-StepWarning -Item $setupEvent.item -Status $status -Message $setupEvent.message
            }
            default { throw "The Herdr Copilot worker returned unknown event level '$($setupEvent.level)'." }
        }
    }
}

function Invoke-HerdrCopilotSetupAtMediumIntegrity {
    param([Parameter(Mandatory)][string]$HerdrExecutable)
    $copy = $null
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        $currentSid = $identity.User.Value
        $isAdministrator = $principal.IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator
        )
        $powerShellPath = Get-HerdrTrustedPowerShell7
        $expectedSid = if ($isAdministrator) {
            Get-HerdrInteractiveDesktopSid -ExpectedSid $currentSid
        } else {
            $currentSid
        }
        $workerScript = Get-HerdrCopilotWorkerScript -ExpectedDesktopSid $expectedSid `
            -HerdrExecutable $HerdrExecutable
        $workerBase64 = [Convert]::ToBase64String(
            [Text.Encoding]::UTF8.GetBytes($workerScript)
        )
        $workerLoader = @'
$base64 = [Console]::In.ReadToEnd()
$decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($base64))
& ([scriptblock]::Create($decoded))
'@
        $encodedLoader = [Convert]::ToBase64String(
            [Text.Encoding]::Unicode.GetBytes($workerLoader)
        )
        $executable = $powerShellPath
        $arguments = @(
            '-NoLogo', '-NoProfile', '-NonInteractive', '-OutputFormat', 'Text',
            '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encodedLoader
        )
        if ($isAdministrator) {
            $copy = New-HerdrProtectedGsudoCopy
            $executable = $copy.Executable
            $arguments = @(
                '--integrity', 'Medium', '--direct', '--loglevel', 'None',
                $powerShellPath
            ) + $arguments
        }

        $worker = Invoke-HerdrProcess -Executable $executable -ArgumentList $arguments `
            -TimeoutSeconds 60 -StandardInputText $workerBase64
        if ($worker.ExitCode -ne 0) {
            throw "Herdr Copilot worker exited $($worker.ExitCode): $($worker.StdErr) $($worker.StdOut)"
        }
        try {
            $result = ConvertFrom-Json -InputObject $worker.StdOut -NoEnumerate -ErrorAction Stop
        } catch {
            throw "Herdr Copilot worker did not return one valid JSON document: $($_.Exception.Message)"
        }
        Write-HerdrCopilotSetupResult -Result $result
    } catch {
        Add-StepWarning -Item 'herdr.copilot' -Status 'manual_action_required' `
            -Message "Herdr Copilot setup could not run safely as the signed-in desktop user: $($_.Exception.Message)"
    } finally {
        if ($null -ne $copy) {
            try { Remove-HerdrProtectedGsudoCopy -Copy $copy } catch {
                Add-StepWarning -Item 'herdr.copilot' `
                    -Message "Could not remove the protected gsudo staging copy: $($_.Exception.Message)"
            }
        }
    }
}

# herdr (https://herdr.dev) has no WinGet package. The official Windows installer is per-user and
# verifies its download, but it sets StrictMode / ErrorActionPreference and can `exit 1`. Run it in
# a child pwsh so a failure cannot abort the rest of Step 3. The auto-title plugin is compiled with
# Go at install time (GoLang.Go above). `plugin install` registers without a running server; the
# plugin's startup hook launches it the first time the user starts herdr, so no restart action here.
Show-Section -Message "Install herdr and Auto Title plugin" -Emoji "🐑" -Color "Green"
$herdrAlias = Join-Path $env:LOCALAPPDATA 'Programs\Herdr\bin\herdr.exe'
$herdrAlreadyPresent = (Get-Command herdr -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath $herdrAlias)
if (-not $herdrAlreadyPresent) {
    $pwshExe = Join-Path $PSHOME 'pwsh.exe'
    if (-not (Test-Path -LiteralPath $pwshExe)) {
        Add-StepWarning -Item 'herdr' -Message "pwsh.exe was not found at $pwshExe; herdr was not installed."
    } else {
        Show-Info -Message "Installing herdr from https://herdr.dev/install.ps1 ..." -Emoji "⏳"
        try {
            & $pwshExe -NoProfile -ExecutionPolicy Bypass -Command "irm 'https://herdr.dev/install.ps1' | iex"
            if ($LASTEXITCODE -ne 0) {
                Add-StepWarning -Item 'herdr' -Message "herdr installer exited $LASTEXITCODE."
            }
        } catch {
            Add-StepWarning -Item 'herdr' -Message "Failed to run the herdr installer: $($_.Exception.Message)"
        }
    }
} else {
    Show-Info -Message "herdr is already installed; skipping the installer." -Emoji "⏭️"
}

# The installer writes the User PATH in the registry; this session does not inherit the child's env.
$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
            [Environment]::GetEnvironmentVariable('Path', 'User')
$herdrExe = $null
$herdrCmd = Get-Command herdr -ErrorAction SilentlyContinue
if ($herdrCmd -and $herdrCmd.Source) {
    $herdrExe = $herdrCmd.Source
} elseif (Test-Path -LiteralPath $herdrAlias) {
    $herdrExe = $herdrAlias
}

# Unconditional overwrite, same as the Starship block above. Re-running Step 3 replaces any
# settings the user changed inside herdr. Config is written even if the binary install failed,
# so a later manual install still picks up this file.
$herdrConfigDir = Join-Path $env:APPDATA 'herdr'
try {
    if (-not (Test-Path -LiteralPath $herdrConfigDir)) {
        New-Item -Path $herdrConfigDir -ItemType Directory -Force | Out-Null
    }
    $herdrConfigPath = Join-Path $herdrConfigDir 'config.toml'
    $herdrConfig = @'
onboarding = false

[theme]
name = "catppuccin"

[ui]
status_indicators = "symbols"
show_agent_labels_on_pane_borders = true
agent_panel_sort = "priority"

[ui.sound]
enabled = false

[ui.toast]
delivery = "terminal"

[terminal]
default_shell = "pwsh.exe"
new_cwd = "follow"
'@
    # utf8NoBOM: a leading BOM is not valid TOML and herdr's parser would ignore this file.
    Set-Content -LiteralPath $herdrConfigPath -Value $herdrConfig -Encoding utf8NoBOM
    $herdrConfigWritten = Get-Content -LiteralPath $herdrConfigPath -Raw
    if ($herdrConfigWritten -match 'onboarding = false' -and
        $herdrConfigWritten -match 'default_shell = "pwsh.exe"' -and
        $herdrConfigWritten -match 'agent_panel_sort = "priority"') {
        Show-Success -Message "herdr configuration written to $herdrConfigPath."
    } else {
        Add-StepWarning -Item 'herdr.config' -Message "herdr config.toml was written but did not verify."
    }
} catch {
    Add-StepWarning -Item 'herdr.config' -Message "Failed to write herdr config.toml: $($_.Exception.Message)"
}

if ($herdrExe) {
    Invoke-HerdrCopilotSetupAtMediumIntegrity -HerdrExecutable $herdrExe
} else {
    Add-StepWarning -Item 'herdr.copilot' -Status 'manual_action_required' `
        -Message 'Herdr was not found, so the Copilot state-detection override and integration were not installed.'
}

if (-not $herdrExe) {
    Add-StepWarning -Item 'herdr.auto-title' -Message "herdr.exe was not found after install; skipping kryptamine/herdr-auto-title."
} else {
    $goCmd = Get-Command go -ErrorAction SilentlyContinue
    if (-not $goCmd) {
        $goDefault = Join-Path $env:ProgramFiles 'Go\bin\go.exe'
        if (Test-Path -LiteralPath $goDefault) {
            $env:Path = "$(Split-Path -Parent $goDefault);$env:Path"
            $goCmd = Get-Command go -ErrorAction SilentlyContinue
        }
    }
    if (-not $goCmd) {
        Add-StepWarning -Item 'herdr.auto-title' -Message "go was not found on PATH (GoLang.Go); skipping kryptamine/herdr-auto-title. herdr builds that plugin from source and does not install the toolchain."
    } else {
        Show-Info -Message "Installing kryptamine/herdr-auto-title (Go build)..." -Emoji "⏳"
        try {
            & $herdrExe plugin install kryptamine/herdr-auto-title --yes
            if ($LASTEXITCODE -ne 0) {
                Add-StepWarning -Item 'herdr.auto-title' -Message "herdr plugin install exited $LASTEXITCODE."
            } else {
                Show-Success -Message "herdr and Auto Title plugin installed."
            }
        } catch {
            Add-StepWarning -Item 'herdr.auto-title' -Message "Failed to install kryptamine/herdr-auto-title: $($_.Exception.Message)"
        }
    }
}

## Install VS 2025
# https://learn.microsoft.com/en-us/visualstudio/install/workload-and-component-ids
# https://developercommunity.visualstudio.com/t/setup-does-not-wait-for-installation-to-complete-w/26668#T-N1137560
# https://gist.github.com/Chenx221/6f4ed72cd785d80edb0bc50c9921daf7?permalink_comment_id=5876163
# Visual Studio 2026 Enterprise — powerful hosts only (multi-GB install + heavy background
# processes; thin-and-light laptops use the VS Code installed above).
if ($isPowerfulPc) {
    Show-Section -Message "Install Visual Studio 2026" -Emoji "💻" -Color "Green"
    $vs2025Url = 'https://aka.ms/vs/18/Stable/vs_enterprise.exe'
    $vsDirectory = $null
    try {
        $vsDirectory = New-ProtectedInstallerDirectory -Prefix 'CiEnvironmentVisualStudio'
        $vs2025Exe = New-ProtectedInstallerFile -Directory $vsDirectory -Name 'vs_enterprise.exe'
        $startTime = Get-Date
        Invoke-WebRequest -Uri $vs2025Url -OutFile $vs2025Exe -ErrorAction Stop
        $vsSignature = Get-AuthenticodeSignature -LiteralPath $vs2025Exe
        if ($vsSignature.Status -ne 'Valid' -or $vsSignature.SignerCertificate.Subject -notmatch 'Microsoft Corporation') {
            throw "Visual Studio bootstrapper signature verification failed: $($vsSignature.Status), $($vsSignature.SignerCertificate.Subject)"
        }
        Show-Info -Message "Downloaded and signature-verified Visual Studio bootstrapper in $([math]::Round(((Get-Date) - $startTime).TotalMilliseconds)) ms." -Emoji "⏱️"

        $vsProc = Start-Process -FilePath $vs2025Exe -ArgumentList `
            "--addProductLang", "En-us", `
            "--add", "Microsoft.VisualStudio.Workload.Azure", `
            "--add", "Microsoft.VisualStudio.Workload.ManagedDesktop", `
            "--add", "Microsoft.VisualStudio.Workload.NetWeb", `
            "--add", "Microsoft.VisualStudio.Workload.Universal", `
            "--add", "Microsoft.VisualStudio.Workload.VisualStudioExtension", `
            "--add", "Microsoft.VisualStudio.Component.LinqToSql", `
            "--add", "Microsoft.VisualStudio.Workload.NetCrossPlat", `
            "--add", "Microsoft.Net.Component.3.5.DeveloperTools", `
            "--add", "Microsoft.Net.Component.4.6.1.SDK", `
            "--add", "Microsoft.Net.Component.4.6.1.TargetingPack", `
            "--add", "Microsoft.Net.Component.4.6.2.SDK", `
            "--add", "Microsoft.Net.Component.4.6.2.TargetingPack", `
            "--add", "Microsoft.Net.Component.4.7.SDK", `
            "--add", "Microsoft.Net.Component.4.7.TargetingPack", `
            "--add", "Microsoft.Net.Component.4.7.1.SDK", `
            "--add", "Microsoft.Net.Component.4.7.1.TargetingPack", `
            "--add", "Microsoft.Net.Component.4.7.2.SDK", `
            "--add", "Microsoft.Net.Component.4.7.2.TargetingPack", `
            "--add", "Microsoft.Net.Component.4.8.SDK", `
            "--add", "Microsoft.Net.Component.4.8.TargetingPack", `
            "--add", "Microsoft.Net.Component.4.8.1.SDK", `
            "--add", "Microsoft.Net.Component.4.8.1.TargetingPack", `
            "--add", "Microsoft.Net.Core.Component.SDK.2.1", `
            "--add", "Microsoft.NetCore.Component.Runtime.3.1", `
            "--add", "Microsoft.NetCore.Component.Runtime.5.0", `
            "--add", "Microsoft.NetCore.Component.Runtime.6.0", `
            "--add", "Microsoft.NetCore.Component.Runtime.7.0", `
            "--add", "Microsoft.NetCore.Component.Runtime.8.0", `
            "--add", "Microsoft.NetCore.Component.Runtime.9.0", `
            "--add", "Microsoft.NetCore.Component.Runtime.10.0", `
            "--add", "Microsoft.NetCore.ComponentGroup.DevelopmentTools.2.1", `
            "--add", "Microsoft.NetCore.ComponentGroup.Web.2.1", `
            "--add", "Microsoft.VisualStudio.Web.Mvc4.ComponentGroup", `
            "--add", "Microsoft.VisualStudio.Component.Git", `
            "--add", "Microsoft.VisualStudio.Component.DiagnosticTools", `
            "--add", "Microsoft.VisualStudio.Component.AppInsights.Tools", `
            "--add", "Microsoft.VisualStudio.Component.DependencyValidation.Enterprise", `
            "--add", "Microsoft.VisualStudio.Component.Windows10SDK.IpOverUsb", `
            "--add", "Microsoft.VisualStudio.Component.CodeMap", `
            "--add", "Microsoft.VisualStudio.Component.ClassDesigner", `
            "--add", "Microsoft.ComponentGroup.Blend", `
            "--includeRecommended", `
            "--passive", `
            "--norestart", `
            "--wait" `
            -Wait -PassThru -ErrorAction Stop
        # The following components were removed because they are absent from the VS 2026 (v18)
        # catalog and would make the unattended install warn/fail: Workload.NetCoreTools,
        # TestTools.CodedUITest, TestTools.FeedbackClient, TestTools.MicrosoftTestManager,
        # TypeScript.3.0, Windows10SDK.17134, Net.Component.4.5.2.SDK,
        # Net.Component.4.5.2.TargetingPack, Component.Dotfuscator, TestTools.WebLoadTest,
        # Component.GitHub.VisualStudio, Component.Azure.Storage.AzCopy, TestTools.Core.
        if ($vsProc.ExitCode -eq 0) {
            Show-Success -Message "Visual Studio install completed."
        } elseif ($vsProc.ExitCode -eq 3010 -or $vsProc.ExitCode -eq 1641) {
            Show-Warning -Message "Visual Studio installed; a reboot is required (exit $($vsProc.ExitCode))."
        } else {
            Add-StepWarning -Item 'VisualStudio.Enterprise' -Message "Visual Studio installer exited with code $($vsProc.ExitCode); review the VS installer logs."
        }
    } catch {
        Add-StepWarning -Item 'VisualStudio.Enterprise' -Message "Visual Studio could not be securely installed: $($_.Exception.Message)"
    } finally {
        if ($vsDirectory) { Remove-Item -LiteralPath $vsDirectory -Recurse -Force -ErrorAction SilentlyContinue }
    }
} else {
    Show-Info -Message "Thin-and-light host; skipping Visual Studio 2026 Enterprise (VS Code is installed instead)." -Emoji "🪶"
}

$elapsed = (Get-Date) - $scriptStart
Show-Section -NoNumber -Message ("Step 3 complete (elapsed {0:hh\:mm\:ss})" -f $elapsed) -Emoji "🏁" -Color "Magenta"
if ($script:StepWarnings.Count -gt 0) {
    Show-Warning -Message "Step 3 completed with $($script:StepWarnings.Count) verified warning(s); review the installer logs."
}
Write-StepResult

# Restart (native shutdown; 03 previously relied on PSTimers installed by 00/01)
if ($env:CI_ENV_ORCHESTRATED -ne '1') {
    shutdown.exe /r /t 20 /c "Ci.Environment setup: rebooting in 20s (run 'shutdown /a' to cancel)"
} else {
    Show-Info -Message "Orchestrated run (Install-All): deferring reboot to the orchestrator." -Emoji "⏸"
}
