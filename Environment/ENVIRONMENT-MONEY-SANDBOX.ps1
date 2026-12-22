## check admin right
If (-NOT ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")) {
    Write-Error "You do not have Administrator rights to run this script!`nPlease re-run this script as an Administrator!"
    Break
}

# 調整 ExecutionPolicy 等級到 RemoteSigned
Set-ExecutionPolicy RemoteSigned -Force

## Set traditional context menu
reg.exe add "HKCU\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32" /f

# Set Windows Dark Mode
## https://superuser.com/a/1754092/1720344
C:\Windows\Resources\Themes\themeA.theme

# 語言清單加入 zh-TW
$UserLanguageList = New-WinUserLanguageList -Language "en-US"
$UserLanguageList.Add("zh-TW")
Set-WinUserLanguageList -LanguageList $UserLanguageList -Force

# Windows PowerShell 與 PowerShell 7 使用同一份 $PROFILE
$profileContent = @'
# 修正 PowerShell 關閉進度列提示
$ProgressPreference = 'SilentlyContinue'

# 使用 TLS 1.2 進行網路安全連線
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function hosts { notepad c:\windows\system32\drivers\etc\hosts }
'@
$documents = [Environment]::GetFolderPath('MyDocuments')
foreach ($folder in 'WindowsPowerShell', 'PowerShell') {
    New-Item -ItemType Directory -Path "$documents\$folder" -Force | Out-Null
    $profileContent | Out-File "$documents\$folder\Microsoft.PowerShell_profile.ps1"
}
. $PROFILE

# 安裝 WinGet（Windows Sandbox 沒有內建）
# https://learn.microsoft.com/en-us/windows/package-manager/winget/#install-winget-on-windows-sandbox
Write-Host "`n Install WinGet" -ForegroundColor Green
Install-PackageProvider -Name NuGet -Force | Out-Null
Install-Module -Name Microsoft.WinGet.Client -Force -Repository PSGallery | Out-Null
Repair-WinGetPackageManager -AllUsers

# 安裝應用程式（Copilot CLI 需要 PowerShell 7，所以排第一個）
$apps = @(
    'Microsoft.PowerShell'
    '7zip.7zip'
    'Microsoft.IntelligentTerminal'
    'Microsoft.VisualStudioCode'
    'GitHub.Copilot'
    'Tailscale.Tailscale'
)
foreach ($app in $apps) {
    Write-Host "`n Install $app" -ForegroundColor Green
    winget install --id $app --exact --source winget --silent --accept-source-agreements --accept-package-agreements
}

# 下載 Copilot 自訂指示（Copilot CLI 與 VS Code 的 Copilot 都會讀）
New-Item -ItemType Directory -Path "$HOME\.copilot" -Force | Out-Null
Invoke-RestMethod 'https://gist.githubusercontent.com/lettucebo/6fe5fb1d212a8b0e708cad38f18c3e88/raw' -OutFile "$HOME\.copilot\copilot-instructions.md"

# 重啟 Explorer，讓傳統右鍵選單生效（不需重開機）
Stop-Process -Name explorer -Force

Write-Host "`n Done. Open a new terminal to use code, copilot and tailscale; check any install errors above." -ForegroundColor Green
