#Requires -RunAsAdministrator
<# 
  Disk Cleanup Script
  建議在關閉 VS Code、Edge 後執行；WSLc 僅清除未使用的 images
#>

$ErrorActionPreference = 'SilentlyContinue'
$totalFreed = 0

function Remove-Directory {
    param([string]$Path, [string]$Label)
    if (Test-Path $Path) {
        $size = (Get-ChildItem $Path -Recurse -Force -ErrorAction SilentlyContinue |
                 Measure-Object -Property Length -Sum).Sum
        Write-Host "  正在清理 $Label ($([math]::Round($size / 1GB, 2)) GB)..." -ForegroundColor Yellow
        Remove-Item -Recurse -Force $Path -ErrorAction SilentlyContinue
        if (-not (Test-Path $Path)) {
            Write-Host "  ✅ 完成" -ForegroundColor Green
            $script:totalFreed += $size
        } else {
            Write-Host "  ⚠️  部分檔案無法刪除（可能被鎖定）" -ForegroundColor DarkYellow
        }
    } else {
        Write-Host "  ⏭️  $Label 不存在，跳過" -ForegroundColor DarkGray
    }
}

# ── Gradle Cache ─────────────────────────────────────────────────────────────
Write-Host "`n[1/8] Gradle Cache" -ForegroundColor Cyan
Remove-Directory "$env:USERPROFILE\.gradle\caches" "Gradle caches"
Remove-Directory "$env:USERPROFILE\.gradle\wrapper" "Gradle wrapper"

# ── NuGet Cache ──────────────────────────────────────────────────────────────
Write-Host "`n[2/8] NuGet Cache" -ForegroundColor Cyan
Write-Host "  正在清理 NuGet..." -ForegroundColor Yellow
dotnet nuget locals all --clear | Out-Null
Write-Host "  ✅ 完成" -ForegroundColor Green

# ── npm Cache ─────────────────────────────────────────────────────────────────
Write-Host "`n[3/8] npm Cache" -ForegroundColor Cyan
Write-Host "  正在清理 npm..." -ForegroundColor Yellow
npm cache clean --force 2>&1 | Out-Null
Write-Host "  ✅ 完成" -ForegroundColor Green

# ── pnpm Cache ────────────────────────────────────────────────────────────────
Write-Host "`n[4/8] pnpm Cache" -ForegroundColor Cyan
Write-Host "  正在清理 pnpm store..." -ForegroundColor Yellow
pnpm store prune 2>&1 | Out-Null
Remove-Directory "$env:LOCALAPPDATA\pnpm-cache" "pnpm-cache"

# ── Microsoft Edge Cache ──────────────────────────────────────────────────────
Write-Host "`n[5/8] Microsoft Edge Cache" -ForegroundColor Cyan
Write-Host "  ⚠️  請確認 Edge 已完全關閉" -ForegroundColor DarkYellow
$edgeProfiles = Get-ChildItem "$env:LOCALAPPDATA\Microsoft\Edge\User Data" -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match '^(Default|Profile \d+)$' }
foreach ($profile in $edgeProfiles) {
    Remove-Directory "$($profile.FullName)\Cache"        "Edge Cache ($($profile.Name))"
    Remove-Directory "$($profile.FullName)\Code Cache"   "Edge Code Cache ($($profile.Name))"
    Remove-Directory "$($profile.FullName)\GPUCache"     "Edge GPU Cache ($($profile.Name))"
}

function New-ProtectedInstallerSecurity {
    param([bool]$Directory)
    $acl = if ($Directory) { [Security.AccessControl.DirectorySecurity]::new() } else { [Security.AccessControl.FileSecurity]::new() }
    $admins = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $acl.SetOwner($admins)
    $acl.SetAccessRuleProtection($true, $false)
    $inheritance = if ($Directory) { [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit' } else { [Security.AccessControl.InheritanceFlags]::None }
    foreach ($sid in @($admins, [Security.Principal.SecurityIdentifier]::new('S-1-5-18'))) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, [Security.AccessControl.FileSystemRights]::FullControl,
            $inheritance, [Security.AccessControl.PropagationFlags]::None, [Security.AccessControl.AccessControlType]::Allow))
    }
    return $acl
}

function Set-ProtectedInstallerAcl {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Reparse staging path.' }
    Set-Acl -LiteralPath $Path -AclObject (New-ProtectedInstallerSecurity -Directory ([bool]$item.PSIsContainer)) -ErrorAction Stop
    $level = if ($item.PSIsContainer) { '(OI)(CI)H' } else { 'H' }
    & (Join-Path ([Environment]::SystemDirectory) 'icacls.exe') $Path /setintegritylevel $level /q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not set High integrity on staging.' }
}

function New-ProtectedInstallerDirectory {
    param([string]$Prefix = 'CiEnvironmentWslc')
    $path = Join-Path $env:ProgramData ("{0}-{1}" -f $Prefix, [guid]::NewGuid().ToString('N'))
    $security = New-ProtectedInstallerSecurity -Directory $true
    $directory = [IO.DirectoryInfo]::new($path)
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        [IO.FileSystemAclExtensions]::Create($directory, $security) | Out-Null
    } else { $directory.Create($security) }
    try { Set-ProtectedInstallerAcl -Path $path }
    catch {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        throw
    }
    return $path
}

function New-ProtectedInstallerFile {
    param([string]$Directory, [string]$Name)
    if ($Name -cne 'gsudo.exe') { throw 'Unexpected staging filename.' }
    $path = Join-Path $Directory $Name
    $security = New-ProtectedInstallerSecurity -Directory $false
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        $stream = [IO.FileSystemAclExtensions]::Create([IO.FileInfo]::new($path), [IO.FileMode]::CreateNew,
            [Security.AccessControl.FileSystemRights]::FullControl, [IO.FileShare]::None, 4096, [IO.FileOptions]::SequentialScan, $security)
    } else {
        $stream = [IO.FileStream]::new($path, [IO.FileMode]::CreateNew, [Security.AccessControl.FileSystemRights]::FullControl,
            [IO.FileShare]::None, 4096, [IO.FileOptions]::SequentialScan, $security)
    }
    $stream.Dispose()
    Set-ProtectedInstallerAcl -Path $path
    return $path
}

function Test-WslcProtectedPath {
    param([string]$Path)
    $ErrorActionPreference = 'Stop'
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $trusted = @('S-1-5-32-544', 'S-1-5-18')
        if (-not $acl.AreAccessRulesProtected -or $trusted -notcontains $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value) { return $false }
        $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
        if ($rules.Count -ne 2) { return $false }
        foreach ($sid in $trusted) {
            $rule = @($rules | Where-Object { $_.IdentityReference.Value -eq $sid -and $_.AccessControlType -eq 'Allow' -and $_.FileSystemRights -eq [Security.AccessControl.FileSystemRights]::FullControl })
            if ($rule.Count -ne 1) { return $false }
        }
        return $true
    } catch { return $false }
}

function Test-WslcGsudoCopy {
    param([string]$Directory, [string]$Executable)
    $ErrorActionPreference = 'Stop'
    try {
        if (-not (Test-WslcProtectedPath $Directory) -or -not (Test-WslcProtectedPath $Executable)) { return $false }
        $signature = Get-AuthenticodeSignature -LiteralPath $Executable -ErrorAction Stop
        $certificate = $signature.SignerCertificate
        $info = (Get-Item -LiteralPath $Executable -ErrorAction Stop).VersionInfo
        $version = $null
        return ($signature.Status -eq 'Valid' -and $null -ne $certificate -and
            $certificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false) -ceq 'Gerardo Grignoli' -and
            $certificate.Subject -match '(^|,\s*)CN=Gerardo Grignoli(,|$)' -and
            $certificate.Subject -match '(^|,\s*)O=Gerardo Grignoli(,|$)' -and
            [version]::TryParse($info.FileVersion, [ref]$version) -and $version -ge [version]'2.6.1')
    } catch { return $false }
}

function Remove-WslcProtectedGsudoCopy {
    param($Copy)
    $ErrorActionPreference = 'Stop'
    try {
        if ($null -eq $Copy -or $Copy -isnot [pscustomobject] -or $Copy.Directory -isnot [string] -or $Copy.Executable -isnot [string]) { return }
        $root = [Environment]::GetFolderPath('CommonApplicationData')
        if ((Split-Path $Copy.Directory -Parent) -cne $root -or
            (Split-Path $Copy.Directory -Leaf) -notmatch '^CiEnvironmentWslc-[a-f0-9]{32}$' -or
            $Copy.Executable -cne (Join-Path $Copy.Directory 'gsudo.exe')) { throw 'Refusing unexpected staging cleanup path.' }
        if (Test-Path -LiteralPath $Copy.Executable -ErrorAction Stop) { Remove-Item -LiteralPath $Copy.Executable -Force -ErrorAction Stop }
        if (Test-Path -LiteralPath $Copy.Directory -ErrorAction Stop) { Remove-Item -LiteralPath $Copy.Directory -Force -ErrorAction Stop }
        if ((Test-Path -LiteralPath $Copy.Executable -ErrorAction Stop) -or (Test-Path -LiteralPath $Copy.Directory -ErrorAction Stop)) { throw 'Staging still exists.' }
    } catch { Write-Warning 'Could not remove this invocation''s protected WSLc staging copy.' }
}

function New-WslcProtectedGsudoCopy {
    param([string]$SourcePath)
    $ErrorActionPreference = 'Stop'
    $copy = $null
    $accepted = $false
    try {
        if ([string]::IsNullOrWhiteSpace($SourcePath) -or $SourcePath.StartsWith('\\') -or -not [IO.Path]::IsPathRooted($SourcePath)) { throw 'No local gsudo source.' }
        $source = Get-Item -LiteralPath $SourcePath -Force -ErrorAction Stop
        if ($source.PSIsContainer -or $source.Name -ine 'gsudo.exe' -or ($source.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Invalid gsudo source.' }
        $parent = Get-Item -LiteralPath $source.DirectoryName -Force -ErrorAction Stop
        if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            if ($parent.Name -ine 'Current' -or @($parent.Target).Count -ne 1) { throw 'Unknown gsudo redirect.' }
            $target = [string]$parent.Target
            if (-not [IO.Path]::IsPathRooted($target)) { $target = Join-Path $parent.Parent.FullName $target }
            $SourcePath = Join-Path ([IO.Path]::GetFullPath($target)) 'gsudo.exe'
        }
        $SourcePath = [IO.Path]::GetFullPath($SourcePath)
        if ($SourcePath.StartsWith('\\')) { throw 'UNC source is not allowed.' }
        $current = $SourcePath
        while ($current) {
            if ((Get-Item -LiteralPath $current -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected source redirect.' }
            if ($current -eq [IO.Path]::GetPathRoot($current)) { break }
            $current = Split-Path $current -Parent
        }
        $programData = [Environment]::GetFolderPath('CommonApplicationData')
        if ($env:ProgramData -cne $programData -or (Get-Item -LiteralPath $programData -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Untrusted staging root.' }
        $directory = New-ProtectedInstallerDirectory -Prefix 'CiEnvironmentWslc'
        $copy = [pscustomobject]@{ Directory = $directory; Executable = (Join-Path $directory 'gsudo.exe') }
        if ($directory -isnot [string] -or -not (Test-WslcProtectedPath $directory)) { throw 'Unsafe staging directory.' }
        $file = New-ProtectedInstallerFile -Directory $directory -Name 'gsudo.exe'
        if ($file -cne $copy.Executable -or -not (Test-WslcProtectedPath $file)) { throw 'Unsafe staging file.' }
        [IO.File]::WriteAllBytes($file, [IO.File]::ReadAllBytes($SourcePath))
        if (-not (Test-WslcGsudoCopy -Directory $directory -Executable $file)) { throw 'Protected gsudo publisher, version or ACL verification failed.' }
        $accepted = $true
        return $copy
    } catch {
        Write-Warning 'No verified protected gsudo copy; WSLc operations skipped.'
        return $null
    } finally {
        if (-not $accepted -and $null -ne $copy) { Remove-WslcProtectedGsudoCopy $copy }
    }
}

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
        if ($PSVersionTable.PSVersion.Major -ge 7) {
            foreach ($argument in $ArgumentList) { $start.ArgumentList.Add($argument) }
        } else {
            # Windows native argv quoting, not shell escaping (no cmd.exe involved).
            $quoted = foreach ($argument in $ArgumentList) {
                '"' + ([regex]::Replace([regex]::Replace($argument, '(\\*)"', '$1$1\"'), '(\\+)$', '$1$1')) + '"'
            }
            $start.Arguments = $quoted -join ' '
        }
        $process = [Diagnostics.Process]::new()
        $process.StartInfo = $start
        if (-not $process.Start()) { throw 'WSLc CLI could not start.' }
        $process.StandardInput.Close()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            $process.Kill()
            return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = 'CLI timeout; backend completion is unknown.' }
        }
        if (-not $stdout.Wait(5000) -or -not $stderr.Wait(5000)) { throw 'CLI output timed out.' }
        return [pscustomobject]@{ ExitCode = $process.ExitCode; StdOut = $stdout.Result; StdErr = $stderr.Result }
    } catch { return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = 'CLI invocation failed.' } }
    finally { if ($null -ne $process) { $process.Dispose() } }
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
                $write = [Security.AccessControl.FileSystemRights]'WriteData,Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership'
                if ($ace.AccessControlType -eq 'Allow' -and ($ace.FileSystemRights -band $write) -and $trusted -notcontains $ace.IdentityReference.Value) { return $false }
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
        if (-not (Test-WslcMicrosoftBinary -Path $path)) { throw 'Trusted Microsoft WSLc not found.' }
        $result = Invoke-WslcProcess -Executable $path -ArgumentList @('version') -TimeoutSeconds 30
        $version = $null
        if ($result.ExitCode -ne 0 -or $result.StdOut.Trim() -notmatch '^wslc (\d+\.\d+\.\d+(?:\.\d+)?)$' -or
            -not [version]::TryParse($Matches[1], [ref]$version) -or $version -lt $MinimumVersion) { throw 'WSL / wslc 3.0.5+ required.' }
        return $path
    } catch { Write-Warning $_.Exception.Message; return $null }
}

function Get-WslcIdentity {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    [pscustomobject]@{
        Sid = $identity.User.Value
        IsAdministrator = ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }
}

function Initialize-WslcContext {
    $ErrorActionPreference = 'Stop'
    $script:WslcContext = $null
    $copy = $null
    try {
        $identity = Get-WslcIdentity
        if ($identity.IsAdministrator) {
            $source = (Get-Command gsudo.exe -CommandType Application -ErrorAction Stop).Source
            $copy = New-WslcProtectedGsudoCopy -SourcePath $source
            if ($null -eq $copy -or $copy -isnot [pscustomobject] -or
                $copy.Directory -isnot [string] -or $copy.Executable -isnot [string] -or
                [string]::IsNullOrWhiteSpace($copy.Directory) -or [string]::IsNullOrWhiteSpace($copy.Executable)) { return $false }
        }
        $probe = '$i=[Security.Principal.WindowsIdentity]::GetCurrent();[pscustomobject]@{Sid=$i.User.Value;IsAdministrator=([Security.Principal.WindowsPrincipal]::new($i)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)}|ConvertTo-Json -Compress'
        $exe = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
        $arguments = @('-NoProfile','-NonInteractive','-EncodedCommand',[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($probe)))
        if ($identity.IsAdministrator) {
            $arguments = @('--integrity','Medium','--direct','--loglevel','None',$exe) + $arguments
            $exe = $copy.Executable
        }
        $result = Invoke-WslcProcess -Executable $exe -ArgumentList $arguments -TimeoutSeconds 30
        if ($result.ExitCode -ne 0) { throw 'Identity probe failed.' }
        $observed = $result.StdOut | ConvertFrom-Json -ErrorAction Stop
        if ($observed -isnot [pscustomobject] -or $observed.Sid -cne $identity.Sid -or
            $observed.IsAdministrator -isnot [bool] -or $observed.IsAdministrator) { throw 'Identity probe did not confirm the same standard user.' }
        $script:WslcContext = [pscustomobject]@{ Copy = $copy }
        return $true
    } catch { Write-Warning 'Could not verify the standard-user WSLc context.'; return $false }
    finally {
        if ($null -eq $script:WslcContext -and $null -ne $copy) { Remove-WslcProtectedGsudoCopy $copy }
    }
}

function Invoke-WslcCommand {
    param([string]$Executable, [string[]]$ArgumentList, [int]$TimeoutSeconds = 30)
    $ErrorActionPreference = 'Stop'
    try {
        if ($null -eq $script:WslcContext) { throw 'No verified standard-user WSLc context.' }
        if ($null -ne $script:WslcContext.Copy) {
            $copy = $script:WslcContext.Copy
            $ArgumentList = @('--integrity','Medium','--direct','--loglevel','None',$Executable) + $ArgumentList
            $Executable = $copy.Executable
        }
        return Invoke-WslcProcess -Executable $Executable -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds
    } catch { return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = 'No verified WSLc context.' } }
}

function Invoke-WslcImageCleanup {
    $ErrorActionPreference = 'Stop'
    $script:WslcContext = $null
    try {
        $executable = Get-WslcExecutable
        if ([string]::IsNullOrWhiteSpace($executable)) { return }
        Write-Host '  WSLc: only unused images will be removed; containers and volumes are preserved.'
        if ((Read-Host '  Confirm image prune? (y/N)') -ine 'y') { return }
        if (-not (Initialize-WslcContext)) { Write-Warning 'Skipping cleanup: standard-user context unavailable.'; return }
        $result = Invoke-WslcCommand -Executable $executable -ArgumentList @('image','prune','--all','--force') -TimeoutSeconds 300
        if ($result.ExitCode -ne 0) { Write-Warning "WSLc image prune failed (exit $($result.ExitCode))."; return }
        Write-Host '  WSLc image cleanup completed.' -ForegroundColor Green
    } catch { Write-Warning 'WSLc image cleanup skipped or failed; no administrator-session fallback.' }
    finally {
        if ($null -ne $script:WslcContext) { Remove-WslcProtectedGsudoCopy $script:WslcContext.Copy }
        $script:WslcContext = $null
    }
}

# ── WSL containers ────────────────────────────────────────────────────────────
Write-Host "`n[6/8] WSL containers" -ForegroundColor Cyan
Invoke-WslcImageCleanup

# ── Updater 資料夾 ────────────────────────────────────────────────────────────
Write-Host "`n[7/8] 殘留 Updater 資料夾" -ForegroundColor Cyan
Remove-Directory "$env:LOCALAPPDATA\typeless-updater" "typeless-updater"
Remove-Directory "$env:LOCALAPPDATA\nzxt cam-updater"  "nzxt cam-updater"
Remove-Directory "$env:LOCALAPPDATA\bilibili-updater"  "bilibili-updater"

# ── Windows Temp ──────────────────────────────────────────────────────────────
Write-Host "`n[8/8] Windows Temp" -ForegroundColor Cyan
Write-Host "  正在清理 Temp..." -ForegroundColor Yellow
Remove-Item -Recurse -Force "$env:TEMP\*" -ErrorAction SilentlyContinue
Remove-Item -Recurse -Force "$env:WINDIR\Temp\*" -ErrorAction SilentlyContinue
Write-Host "  ✅ 完成" -ForegroundColor Green

# ── 結果摘要 ──────────────────────────────────────────────────────────────────
Write-Host "`n══════════════════════════════════════" -ForegroundColor Cyan
Write-Host "  清理完成，約釋放 $([math]::Round($totalFreed / 1GB, 2)) GB" -ForegroundColor Green
Write-Host "  建議清空資源回收桶以完全回收空間" -ForegroundColor Yellow
Write-Host "  Clear-RecycleBin -Force" -ForegroundColor DarkGray
Write-Host "══════════════════════════════════════`n" -ForegroundColor Cyan
