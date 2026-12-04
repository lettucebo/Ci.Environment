# 附加工具（步驟 4）

[English](SETUP02.md) | [返回 README](../../README.zh-TW.md)

`04.Setup02.ps1` 的詳細安裝與操作說明。

## 安裝

請以**登入桌面的同一帳號**開啟具**系統管理員權限**的 PowerShell 7 執行步驟 4。若 PowerShell 低於 7 或工作階段沒有系統管理員權限，步驟 4 會立即結束。請先執行步驟 3，完成全域 Git 簽署金鑰、GPG 程式、NVM 前置條件與其他必要開發工具設定。

通過以上整步門檻後，下列階段專屬檢查若失敗，只會以警告呈現並略過受影響的階段，不會中止步驟 4 其餘工作：

- 每台主機的 NVM／Node.js 操作都需要既有且已驗證發行者／版本的 `gsudo` 2.6.1 以上版本，才能經由同使用者的 Medium-integrity bridge 執行。
- GPG 登入排程註冊需要步驟 3 設定的絕對、有效 `gpg.program` 與 `gpgconf.exe`；GPG 程式設定缺少或無效時，排程不會註冊，腳本會加入警告。下次登入時，排程會另外驗證全域簽署 fingerprint、OpenPGP 設定與快取 policy；驗證失敗會回傳 `20`。
- 原生 wslc 資料庫容器只會建立於 `MONEY-PC` 與 `MONEY-SLS2`；這些主機另需驗證 WSL／wslc 3.0.5 以上及相同受保護的 gsudo bridge。

步驟 3 會將 Git 設定為使用指定的簽署 fingerprint，但不會匯入對應私鑰。同一桌面使用者的 GnuPG keyring 必須已經具有該簽署私鑰。若只缺少該私鑰，步驟 4 仍可註冊登入排程；下次登入執行簽署時，排程會回傳 `21`。

[開啟 `04.Setup02.ps1`](./04.Setup02.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/04.Setup02.ps1')
```

## NVM for Windows 與 Node.js

步驟 4 會透過既有的同使用者 Medium-integrity gsudo bridge 安裝 `AuthorSoftware.NVMWindows` 並執行 NVM／Node 異動，而不是直接在提權設定程序中執行；不受信任或模糊的 NVM v1 root 不會自動遷移。

在 ARM64 上，步驟 4 會解析並安裝確切的 LTS 與 Current 版本。若需要，會以 `--force` 重建 x64 版本；該舊版本目錄內的全域 npm package 會一併被取代。最後會驗證 PATH 將 `node.exe` 解析至已驗證的 NVM v2 `.shim\node.exe` 或其 `.nodejs\node.exe` junction、`process.version` 完全符合所選版本，且 `process.arch` 為 `"arm64"`；任一不符即驗證失敗。若 Current 安裝失敗，已驗證的 LTS 仍可繼續使用，並保留失敗警告。

## GPG 簽署金鑰登入排程

步驟 4 會為下次桌面登入註冊同使用者的 `StartGpgAgentAtLogon` 排程。排程延遲 30 秒後，在金鑰鎖定時開啟 Gpg4win Pinentry 並使用已設定的簽署金鑰。密碼最多由 `gpg-agent` 記憶七天，外部密碼快取已停用；安裝時只註冊排程，不會執行。

可用以下指令檢查排程結果：

```powershell
Get-ScheduledTaskInfo -TaskName StartGpgAgentAtLogon
```

- `0`：金鑰已解鎖或原已快取。
- `20`：Git／GPG policy 驗證失敗。
- `21`：簽署或 Pinentry 被取消或失敗。

## WSL containers

在 `MONEY-PC` 與 `MONEY-SLS2`，步驟 4 會使用原生 wslc 建立 SQL Server 2025（`mssql2025`）、Redis（`redis`）與 PostgreSQL（`postgres`）。

容器屬於同帳號的**一般權限 session**。提升的安裝入口與 `Scripts\Cleanup.ps1` 會使用已驗證發行者與版本、僅 Administrators/SYSTEM 可存取的 gsudo 暫存副本，以 Medium integrity 啟動；信任或身分驗證失敗時回報人工處理，絕不退回管理員 session。日常操作請開啟**非管理員終端**：

```powershell
wslc version
wslc container list --all --format json --no-trunc
wslc container logs postgres
wslc container stop postgres
wslc container start postgres
```

Ports 明確綁定所有介面（`0.0.0.0:1433`、`0.0.0.0:6379`、`0.0.0.0:5432`），連線仍受既有防火牆與網路規則限制。SQL Server 使用 `mssql2025-data:/var/opt/mssql`；PostgreSQL 使用 `postgres-data:/var/lib/postgresql`（PostgreSQL 18 以上的父目錄）；Redis 不額外新增資料卷。`CI_DEV_DB_PASSWORD` 可覆寫新建 SQL Server／PostgreSQL 容器的本機開發密碼。重跑會保留相容容器與資料；設定衝突須人工確認，不會自動替換。

`--restart always` 會在**一般權限 wslc session** 下次啟動時恢復曾啟動的容器，也可能包含手動停止的容器，並非 `unless-stopped`。不新增登入排程，因此登入 Windows 不保證啟動容器。日常清理確認後只執行 `image prune --all --force`，保留 containers 與 volumes。

既有 Docker Desktop 資料**不會匯入**。安裝腳本不解除安裝 Desktop，也不刪除其舊資料；目前筆電另行授權的清除僅是本次遷移，不是安裝器預設行為。原生 wslc 不提供 Docker API、Docker Compose 或 Dev Containers 相容層。請參閱 [Microsoft WSL containers 文件](https://learn.microsoft.com/windows/wsl/wsl-container)。
