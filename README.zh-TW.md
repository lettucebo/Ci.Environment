# Ci.Environment

[English](README.md)

使用 PowerShell、[WinGet](https://learn.microsoft.com/windows/package-manager/winget/) 與 [Chocolatey](https://chocolatey.org/) 的 Windows 開發環境自動化設定腳本。

## 功能特色

- 一鍵安裝開發工具
- 自動化 Windows 設定
- 支援 Windows Sandbox 環境
- 伺服器環境設定腳本
- AI 輔助開發工具（Claude、GitHub Copilot）
- 多版本 .NET SDK 支援（.NET Core 2.1 至 .NET 10）
- 依主機名稱分層：`MONEY-PC`、`MONEY-SLS2` 安裝完整工具集；其他主機略過重量級軟體（Visual Studio Enterprise 與擴充、WSLc 資料庫容器、Hyper-V、Power BI、SSMS、舊版 .NET SDK）。所有主機仍保留 WSL2、Ubuntu 與 Windows Sandbox；Sandbox 需支援的 Windows 版本與 BIOS 虛擬化。
- 支援偵測 Windows on Arm 並優先安裝 ARM64 原生套件；未提供 ARM64 build 的套件仍以 Windows x64 emulation 執行。

## 包含工具

### 開發工具
- Visual Studio 2025 Enterprise
- Visual Studio Code 與 VS Code Insiders
- SQL Server Management Studio
- Microsoft WSL containers（`wslc`，WSL 3.0.5 以上；不使用 Docker Desktop）
- Git 與 TortoiseGit
- GitHub CLI（`gh`）與獨立的 GitHub Copilot CLI
- Microsoft Intelligent Terminal（Windows 預設終端機）
- herdr（coding agent 的終端工作區）與 [`kryptamine/herdr-auto-title`](https://github.com/kryptamine/herdr-auto-title) plugin
- 每台 Windows 主機安裝 Moshi Hook 與免費瀏覽器版 Moshi Desktop UI；已配對的 `MONEY-PC`、`MONEY-LP3` 另啟用 E2EE
- `MONEY-PC` 與 `MONEY-LP3` 透過 SSH 遠端使用 herdr，也支援手機 Moshi 經 OpenVPN 連線

### SDK 與執行環境
- .NET Framework 4.8
- .NET Core 2.1、2.2、3.1
- .NET 5.0、6.0、7.0、8.0、9.0、10.0
- Node.js（透過 nvm）
- Python
- OpenJDK
- Go

### 雲端與 DevOps
- Azure CLI 與 Azure Functions Core Tools
- Azure PowerShell（`Az` 模組）
- Azure Storage Explorer
- Terraform

### 生產力與 AI
- 1Password
- Claude（桌面版與 Claude Code CLI）
- GitHub Copilot
- PowerToys
- Microsoft Teams
- Typeless（AI 語音聽寫）
- SayIt

## 快速開始

你可以**用單一指令安裝全部**（建議），或逐一執行編號步驟。

### 選項 A：一鍵安裝（全部步驟，跨重開機自動接續）

在具**系統管理員權限**的 PowerShell 中執行**一次**，即可從頭到尾安裝整條流程（步驟 0–6）：

[開啟 `Install-All.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/Install-All.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/Install-All.ps1')
```

orchestrator 會先將腳本快照到 `C:\ProgramData\CiEnvironment`，再依序執行步驟 0 → 6。Windows 更新會跑**兩次**，以補上第一次重開機後才出現的更新。機器**只在 Windows 回報有待處理的重開機時才重新開機**（因此若第二次更新沒抓到東西就直接接續）——通常 2 到 4 次——並透過使用者登入排程工作（`CiEnvironmentResume`）在每次重開機後自動接續。

Kickoff 可能只詢問一次用戶端的 VPN/SSH 設定，以及每台尚未配對的 Windows 主機各一次 Moshi pairing token。設定、連線與排錯細節請參閱[遠端存取說明](./Environment/ENVIRONMENT-MONEY-INSTALL/REMOTE.zh-TW.md)。

> **在 passwordless / Windows Hello（PIN）帳號上為半自動。** 當帳號為 passwordless/Hello-only 時，Windows 會停用密碼式自動登入，因此每次重開機後你需**用 PIN 解鎖**，安裝便會自動繼續；全程不會儲存任何密碼。（若是有密碼的本機/網域帳號，登入照常進行即可。）

**取消／復原：**

- 重開機倒數期間：`shutdown /a`
- 停止自動接續：`Unregister-ScheduledTask -TaskName CiEnvironmentResume -Confirm:$false`
- 狀態與紀錄位於 `C:\ProgramData\CiEnvironment`；重新執行啟動指令可重跑已完成的安裝，或接續已中止的安裝。

### 選項 B：逐一手動執行

以**系統管理員身分**開啟 PowerShell，並依序執行以下命令：

### 步驟 0：前置設定（必要）

安裝 PowerShell 7 與 Windows 基礎設定。**必須以系統管理員身分先執行此步驟**；目前登入帳號需已有受信任的 `azure-powershell` repository。Windows on Arm 會使用原生 PowerShell 7.6 LTS。步驟 0 會在所有主機啟用遠端桌面及其防火牆規則群組。單獨執行時請先存檔：30 秒後會重開機（`shutdown /a` 可取消）。

[開啟 `00.PreConfig.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/00.PreConfig.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/00.PreConfig.ps1')
```

### 步驟 1：Windows 更新（選擇性）

執行 Windows Update 確保系統為最新狀態。

[開啟 `01.WinUpdate.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/01.WinUpdate.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/01.WinUpdate.ps1')
```

### 步驟 2：NVIDIA 驅動程式與硬體設定（選擇性）

請以系統管理員身分執行（支援 Windows PowerShell 5.1）。步驟 2 會在有支援 GPU 時安裝最新版 NVIDIA Studio／Game Ready DCH driver，並以 clean install 重設 NVIDIA 設定；不會自動重開機。也會處理 Wacom，以及在驗證該佇列的 PnP 身分與相容 WSD、USBPRINT 或 RAW/LPR 連線後安裝適用的 Epson L3550 **3.80.05** 驅動。腳本會依架構選用原生 x64／ARM64 INF，並在版本與 printer environment 相符後才替換既知 Epson V4／Microsoft IPP class driver；不支援的 IPP 連線會保持不變。`MONEY-PC` 另會套用電源、RTX 3080 復原、NZXT CAM 與 DisplayLink 設定。

[開啟 `02.Driver.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/02.Driver.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/02.Driver.ps1')
```

### 步驟 3：核心開發工具

請以提權 PowerShell 7 執行，並確認 WinGet／App Installer 已就緒。先備份既有 Starship 與 herdr 設定，步驟 3 會直接覆寫。它會安裝核心工具鏈（包含 Go、Azure PowerShell `Az`、herdr）、設定 Microsoft Intelligent Terminal 為預設終端、在前置檢查通過後安全移除 Windows Terminal，並更新 WSL／wslc；不安裝 Docker Desktop。步驟 3 也會透過已驗證的同使用者 Medium-integrity bridge 安裝 herdr 的 Copilot CLI integration，並寫入受管的暫時性 `agent-detection\copilot.toml` 覆寫（預設為 `%APPDATA%\herdr\agent-detection`，設定 `XDG_CONFIG_HOME` 時改為 `%XDG_CONFIG_HOME%\herdr\agent-detection`），以處理 [herdrdev/herdr#5799](https://github.com/herdrdev/herdr/issues/5799) 與 [herdrdev/herdr#4329](https://github.com/herdrdev/herdr/issues/4329)。安裝程式會保留非 Ci.Environment 所管理的自訂覆寫，但受管覆寫會遮蔽遠端 Copilot 偵測規則更新；在上游修正前，重跑步驟 3 會重新建立該覆寫。Windows on Arm 優先使用原生套件。單獨執行時請先存檔：20 秒後會重開機（`shutdown /a` 可取消）。

[開啟 `03.Setup01.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/03.Setup01.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/03.Setup01.ps1')
```

### 步驟 4：附加工具

安裝附加開發工具與設定，包括 NVM for Windows／Node.js、GPG 簽署金鑰登入預熱排程，以及在 `MONEY-PC`、`MONEY-SLS2` 建立原生 wslc 開發資料庫。需要以系統管理員身分執行 PowerShell 7；請先執行步驟 3 完成 Git／GPG 與必要前置工具設定。

[開啟 `04.Setup02.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/04.Setup02.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/04.Setup02.ps1')
```

前置條件、NVM／ARM64、GPG、WSL container 操作與清理細節，請參閱[步驟 4 說明](./Environment/ENVIRONMENT-MONEY-INSTALL/SETUP02.zh-TW.md)。

### 步驟 5：Edge 擴充功能（選擇性）

設定 Microsoft Edge 擴充功能與設定（需要 PowerShell 7）。

[開啟 `05.EdgeExtensions.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/05.EdgeExtensions.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/05.EdgeExtensions.ps1')
```

擴充功能清單請參閱 [EdgeExtensions.md](./Environment/ENVIRONMENT-MONEY-INSTALL/EdgeExtensions.md)

### 步驟 6：遠端存取（選擇性）

設定 VPN profile、只接受金鑰的 SSH/herdr 遠端存取，並在每台 Windows 主機安裝 Moshi Hook。需要 PowerShell 7；請先執行步驟 3 安裝 herdr 並建立 `C:\Source\Repos`。SSH host 設定仍只限 `MONEY-PC` 與 `MONEY-LP3`。

[開啟 `06.REMOTE.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/06.REMOTE.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/06.REMOTE.ps1')
```

設定、連線與排錯細節請參閱[遠端存取說明](./Environment/ENVIRONMENT-MONEY-INSTALL/REMOTE.zh-TW.md)。

## Windows Sandbox

於 Windows Sandbox 環境中測試：

此腳本會透過 WinGet 安裝 PowerShell 7、Intelligent Terminal、GitHub Copilot CLI、Visual Studio Code、Tailscale 與 7-Zip，且不需要重新啟動；並從 https://gist.github.com/lettucebo/6fe5fb1d212a8b0e708cad38f18c3e88 下載 Copilot 自訂指示至 `$HOME\.copilot\copilot-instructions.md`；之後請開啟新的終端機，並執行 `copilot`（`/login`）與 `tailscale up` 登入。

[開啟 `ENVIRONMENT-MONEY-SANDBOX.ps1`](./Environment/ENVIRONMENT-MONEY-SANDBOX.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-SANDBOX.ps1')
```

## 伺服器設定腳本

伺服器環境設定腳本位於 [Work](./Work) 資料夾：

- `ENVIRONMENT-GATEWAY-INSTALL.ps1` - Gateway 伺服器設定
- `ENVIRONMENT-MONEY-MS-INSTALL.ps1` - Microsoft 串流與簡報工具設定（安裝 StreamDeck、OBS、PowerBI、Zoomit 等）
- `ENVIRONMENT-WIN-SERVER-API-INSTALL.ps1` - API 伺服器設定
- `ENVIRONMENT-WIN-SERVER-DB-INSTALL.ps1` - 資料庫伺服器設定
- `ENVIRONMENT-WIN-SERVER-WEB-INSTALL.ps1` - 網頁伺服器設定
- `ENVIRONMENT-WIN-SERVER-SCHEDULE-INSTALL.ps1` - 排程伺服器設定

## macOS 支援

macOS 使用者請參閱 [ENVIRONMENT-MONEY-INSTALL-MAC.sh](./Environment/ENVIRONMENT-MONEY-INSTALL-MAC.sh)

## 詳細文件

完整軟體清單與手動安裝說明，請參閱 [ENVIRONMENT-MONEY.md](./ENVIRONMENT-MONEY.md)

## 系統需求

- Windows 10/11 或 Windows Server
- PowerShell（需要系統管理員權限）
- 網路連線

## 授權

此專案採用 MIT 授權條款 - 詳情請參閱 [LICENSE](LICENSE) 檔案。
