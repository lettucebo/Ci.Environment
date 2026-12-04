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
- 依效能分層安裝：強力工作站（`MONEY-PC`、`MONEY-SLS2`）安裝完整工具集，輕薄筆電（預設，依電腦名稱判斷）則略過重量級軟體（Visual Studio Enterprise 與擴充、WSLc 資料庫容器、Hyper-V、Power BI、SSMS、舊版 .NET SDK）；所有機器皆保留 WSL2、Ubuntu 與 Windows Sandbox（Windows Sandbox 需支援的 Windows 版本與 BIOS 虛擬化）。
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
- 每台 Windows 主機安裝 Moshi Hook 與免費 browser-based Moshi Desktop UI，並啟用 Windows 可用的免費 Hook 設定；已配對的 SSH host（`MONEY-PC`、`MONEY-LP3`）另啟用 E2EE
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

安裝 PowerShell 7 及基本設定。**此步驟必須先執行。**

在 ARM64 主機上，步驟 0 會解析原生 `Program Files`，並在完成 HTTPS redirect host、SHA-256 與 Microsoft Authenticode 驗證後，直接安裝 PowerShell 7.6 LTS ARM64 MSI。`Install-All.ps1` 拒絕以 x64/x86 `pwsh.exe` 執行後續步驟；MSI 回傳需要重開機的 exit code 時會交由 orchestrator 處理。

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

偵測是否有 NVIDIA GPU，並在 `MONEY-PC` 安裝最新版 NVIDIA Studio Driver（DCH），其他主機則安裝最新版 Game Ready Driver（GRD、DCH）。在 `MONEY-PC` 上，此腳本也會停用 Windows 快速啟動，但保留休眠功能。若系統未安裝 NVIDIA 顯示卡，驅動程式步驟會自動跳過，並且不會自動重新開機。

此腳本會確認 Chocolatey 是否已安裝（若無則自動安裝），並透過官方通用安裝程式為所有主機安裝 **Wacom 數位板驅動程式**。接著會利用上游的 [`Qetesh/logi-options-plus-mini`](https://github.com/Qetesh/logi-options-plus-mini) PowerShell 包裝腳本以靜默模式安裝官方 **Logi Options+**（啟用 Quiet、SSO、Update、DFU、Backlight；關閉 analytics、Flow、LogiVoice、AI Prompt Builder、Device Recommendation、Smart Actions、Actions Ring）。若本機已有 Epson L3550 佇列，腳本只針對該佇列驗證 L3550 的 PnP 身分與相容的原廠驅動連線方式（APMON WSD、傳統 USBPRINT 或 Standard TCP/IP 的 RAW/LPR），再將 **`Epson ESC/P-R V4 Class Driver`** 或 **`Microsoft IPP Class Driver`** 更換為 Epson **3.80.05** 驅動。架構偵測會選擇 `E1WF1BZE.INF` / `Windows x64` 或 `E1BF1BZE.INF` / `Windows ARM64`，並確認 `3.80.05.00` 驅動版本與印表機環境相符後才接受註冊。無法驗證的裝置、IPP／IPP-over-USB 端點與不相容的連接埠會保持不變並回報 `manual_action_required`；若本機沒有 L3550 佇列，腳本會直接顯示跳過，不會預先安裝驅動。當主機名稱為 `MONEY-PC` 時，會額外透過 Chocolatey 安裝 **NZXT CAM**（用於控制 NZXT 散熱器、RGB 等硬體），並透過 WinGet 安裝或升級最新官方 **DisplayLink USB Graphics Driver**；在其他主機上這兩個步驟都會自動跳過。

[開啟 `02.Driver.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/02.Driver.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/02.Driver.ps1')
```

### 步驟 3：核心開發工具

安裝核心開發工具與應用程式，包含 Go、Azure PowerShell（`Az`）、herdr，以及 herdr-auto-title plugin。既有且健康的 Azure PowerShell 會直接沿用；新安裝的 `Az` 會從受管的 `azure-powershell` repository 安裝至 `AllUsers`，安裝後再驗證；若失敗則記為警告，仍繼續步驟 3 的其餘工作。步驟 3 會安裝 Microsoft Intelligent Terminal，將 PowerShell 7 設為預設 profile，將設定好的 Nerd Font 套用到終端預設值，並將它設為 Windows 預設終端機；接著在 Microsoft Windows Terminal 未執行時，先以不覆寫既有備份的方式備份其 `settings.json`，再移除它（包含預載套件）。若 Windows Terminal 仍在執行，或移除前置檢查無法安全驗證，步驟 3 會保留它並以 `manual_action_required` 警告避免中斷目前工作階段。可使用 `wtai.exe` 或「開始」功能表項目直接開啟 Intelligent Terminal。更新 WSL 並驗證 Microsoft `wslc` 3.0.5 以上；不再安裝 Docker Desktop。提升的容器安裝與清理入口需要既有 gsudo 2.6.1 以上。

在 ARM64 上，步驟 3 會沿用 WinGet 原生 ARM64 選擇，並特別處理例外：Git 從 Chocolatey `git.install` 改為 WinGet `Git.Git`（僅在既有 x64 Git 的安裝來源與路徑都通過可信驗證時，才使用 `--architecture arm64 --force` 替換；不會自動解除安裝舊 Chocolatey package record）、ShareX 改裝 Microsoft Store 原生套件、Terraform 下載 HashiCorp 官方 ARM64 ZIP 並完成 checksum／PE／PATH 驗證。NVM for Windows 會刻意延後至步驟 4，以同使用者 Medium integrity 執行 per-user installer，而不是在提權的步驟 3 執行。新安裝的 SayIt 優先使用 ARM64 MSI，若 release 尚未發布則在 Prism 執行 x64 MSI。未提供官方 Windows ARM64 build 的 Azure CLI、Gpg4win、AutoHotkey、NSSM、Bing Wallpaper、LittleBigMouse 與 herdr 會維持 x64 emulation，不切換至非官方 fork。

[開啟 `03.Setup01.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/03.Setup01.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/03.Setup01.ps1')
```

### 步驟 4：附加工具

安裝附加開發工具與設定。請先執行步驟 3，設定全域 Git 簽署金鑰與 GPG 程式。下次登入桌面時，專用的使用者排程會延遲 30 秒，並在該金鑰鎖定時開啟 Gpg4win Pinentry。密碼最多由 `gpg-agent` 記憶七天，外部密碼快取已停用；安裝時只註冊排程，不會執行。可用 `Get-ScheduledTaskInfo -TaskName StartGpgAgentAtLogon` 檢查結果：`0` 代表已解鎖或原已快取、`20` 代表 Git/GPG 政策驗證失敗、`21` 代表簽署或 Pinentry 被取消或失敗。在 `MONEY-PC`、`MONEY-SLS2`，步驟 4 也會使用原生 wslc 建立 SQL Server 2025（`mssql2025`）、Redis（`redis`）與 PostgreSQL（`postgres`）。

步驟 4 會透過既有的同使用者 Medium-integrity gsudo bridge 安裝 `AuthorSoftware.NVMWindows` 並執行 NVM／Node 異動，而不是直接在提權設定程序中執行；不受信任或模糊的 NVM v1 root 不會自動遷移。在 ARM64 上會解析並安裝確切 LTS 與 Current Node 版本；若某個 x64 版本必須以 `--force` 重建，該舊版本目錄內的全域 npm package 會一併被取代，最後驗證 PATH 實際解析到的 NVM v2 `.shim` 或 `.nodejs` junction 回報確切 active `process.version` 與 `process.arch === "arm64"`。若 Current 安裝失敗，已驗證的 LTS 仍可繼續使用並保留失敗警告。

[開啟 `04.Setup02.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/04.Setup02.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/04.Setup02.ps1')
```

#### WSL containers

容器屬於同帳號的**一般權限 session**。提升的安裝入口與 `Scripts\Cleanup.ps1` 會使用已驗證發行者與版本、僅 Administrators/SYSTEM 可存取的 gsudo 暫存副本，以 Medium integrity 啟動；信任或身分驗證失敗時回報人工處理，絕不退回管理員 session。日常操作請開啟**非管理員終端**：

```powershell
wslc version
wslc container list --all --format json --no-trunc
wslc container logs postgres
wslc container stop postgres
wslc container start postgres
```

Ports 明確綁定所有介面（`0.0.0.0:1433`、`0.0.0.0:6379`、`0.0.0.0:5432`），連線仍受既有防火牆與網路規則限制。SQL Server 使用 `mssql2025-data:/var/opt/mssql`，PostgreSQL 使用 `postgres-data:/var/lib/postgresql`（PostgreSQL 18 以上的父目錄）；Redis 不額外新增資料卷。`CI_DEV_DB_PASSWORD` 可覆寫新建 SQL/PostgreSQL 容器的本機開發密碼。重跑會保留相容容器與資料；設定衝突須人工確認，不會自動替換。

`--restart always` 會在**一般權限 wslc session** 下次啟動時恢復曾啟動的容器，也可能包含手動停止的容器，並非 `unless-stopped`。不新增登入排程，因此登入 Windows 不保證啟動容器。日常清理確認後只執行 `image prune --all --force`，保留 containers 與 volumes。

既有 Docker Desktop 資料**不會匯入**。安裝腳本不解除安裝 Desktop，也不刪除其舊資料；目前筆電另行授權的清除僅是本次遷移，不是安裝預設行為。原生 wslc 不提供 Docker API/Compose/Dev Containers 相容層。請參閱 [Microsoft WSL containers 文件](https://learn.microsoft.com/windows/wsl/wsl-container)。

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
