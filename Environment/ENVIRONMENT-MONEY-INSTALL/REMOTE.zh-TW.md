# 遠端存取（步驟 6）

[English](REMOTE.md) | [返回 README](../../README.zh-TW.md)

`06.REMOTE.ps1` 的詳細設定、連線與疑難排解說明。

## 安裝

請先執行步驟 3 安裝 herdr 並建立 `C:\Source\Repos`。請以登入桌面的同一帳號開啟具系統管理員權限的 PowerShell 7，然後執行步驟 6。每台 Windows 主機都會安裝 Moshi Hook，即使略過選擇性的 SSH/VPN 設定。在 `MONEY-PC` 與 `MONEY-LP3` 上，請先連上家中 LAN；受管防火牆規則只套用於 Private/Domain 網路。

[開啟 `06.REMOTE.ps1`](./06.REMOTE.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/06.REMOTE.ps1')
```

## `Install-All.ps1` kickoff 輸入

在**用戶端**電腦，kickoff 只在執行步驟前收集輸入。任一 VPN profile 缺少時，會詢問 VPN server FQDN/IP 與 L2TP/IPsec PSK；在 server 提示直接按 Enter 可沿用既有 `MONEY` 的 server。`MONEY-LAN` 可以使用不同的 server 名稱，不會修改 `MONEY`。接著詢問尚未設定的 `MONEY-PC` 與 `MONEY-LP3` LAN IP、有提供 host IP 時詢問 SSH 使用者，以及 `MONEY-LAN` 選用的 Split-DNS 網域後綴（例如 `.example.com`）與 IPv4 DNS 伺服器；可留空略過 host IP 或 Split-DNS。提問沒有 timeout。第一次連線 VPN 時由 Windows 詢問帳密，設定腳本不處理或記錄帳密；其餘步驟無人值守。在 `MONEY-PC` 與 `MONEY-LP3` 上，kickoff 會略過這些 VPN/SSH 用戶端提問。**每台尚未配對的 Windows 主機**會詢問一次 Moshi pairing token（按 Enter 可稍後手動配對）。

## VPN 與 SSH

建立 `MONEY-LAN` 時，可對用戶端 helper 傳入 `-VpnServer 'vpn.example.com'` 指定獨立的連線端點，或在 server 提示直接按 Enter 沿用既有 `MONEY` 的端點；兩種選擇都不會修改既有 `MONEY` profile。`MONEY-LAN` 是獨立的 L2TP split-tunnel profile，只路由 `192.168.111.0/24`，並設定 `DisableClassBasedDefaultRoute=1` 與 `IpInterfaceMetric=500`（讓外網 DNS 優先走本地網路介面）；既有 full-tunnel `MONEY` profile 完全不修改。

另可傳入 `-SplitDnsSuffix '.example.com' -SplitDnsServer '192.168.111.3'`（或在 `Interactive` 提示時輸入），於 `MONEY-LAN` 建立僅連線期間生效的 Per-VPN NRPT 規則，並強制停用自動觸發（`AutoTiggerCapable=0`、`IsAutoTriggerEnabled=False`）且清空 `TrustedNetwork`。連線期間該後綴查詢會送往家中 DNS，斷線後 NRPT 規則自動移除。更新 phonebook 或 Split-DNS 前請先中斷 `MONEY-LAN`（`Verify` 模式採離線檢查，不提示也不寫檔）。為不影響全通道 `MONEY`，`MONEY-LAN` 維持 `IpNameAssign=1`（Windows 原生 L2TP 仍會接受伺服器下發的 `ms-dns`），若本地 DNS 逾時，Windows Smart Multi-Homed Name Resolution 仍可能 fallback 至 VPN DNS。另請確保家中內網 DNS 區域將 VPN 端點 FQDN（`vpn.example.com`）解析為公網 IP，避免斷線重撥時因快取殘留私網 IP 而無法連線。

在 `MONEY-PC`、`MONEY-LP3` 上，步驟 6 會設定由使用者執行、只接受金鑰的 SSH server，使用 port 2222，**只綁家中 LAN 的 IPv4**，啟用 `ClientAliveInterval 30` 與 `ClientAliveCountMax 3`；單一防火牆規則只在 Private/Domain 網路放行家中 LAN 與 VPN pool（L2TP 為 `10.2.0.0/24`，Synology OpenVPN 預設為 `10.8.0.0/24`）。若 VPN 使用不同網段，重跑 host setup 時用 `-VpnPrefix` 傳入該 CIDR。受管的用戶端 SSH 設定項目會包含 `ServerAliveInterval 15` 與 `ServerAliveCountMax 4`。

設定也會將全機 OpenSSH `DefaultShell` 設為 PowerShell 7，讓 Moshi 能在原生 Windows 偵測 herdr；這也會影響同一台機器上的其他 Windows OpenSSH server。若已有其他 `DefaultShell` 值，腳本不會覆寫，需人工檢查。若此設定新增了該值且需要還原（僅限原先沒有此值的情況），執行 `Remove-ItemProperty HKLM:\SOFTWARE\OpenSSH -Name DefaultShell`。

server 與 `herdr server` 在使用者登入時啟動；使用 SSH 前，使用者必須已登入，主機要保持喚醒並位於家中 LAN。設定時需在家中 LAN，以目前登入者本人的提權工作階段執行。其他電腦只會替已提供 LAN IP 的 host 建立 SSH config。單獨執行步驟 6 時，用戶端提問會在腳本開頭進行，不會在無人值守的設定過程中詢問。

## Moshi Hook

步驟 6 會在**每台 Windows 主機**安裝最新版 Moshi Hook，啟用 usage collection、host metrics、always-on discovery、自動更新、inline visuals、所有 port 的 preview 掃描與 Git background fetch，並關閉 mute-push、巢狀 agent 與無 multiplexer 時的推播抑制。腳本會替已有設定根目錄的 agent 安裝 hooks、保留既有 hooks，不強制建立未使用的 agent 設定。`C:\Source\Repos` 會附加到 Files root 清單而不取代既有值；若目錄不存在則回報 `manual_action_required`。已配對的 SSH host（`MONEY-PC`、`MONEY-LP3`）另會啟用並驗證 end-to-end encryption（E2EE），不輪替既有金鑰；其他電腦會保留原有 E2EE 狀態，不啟用也不停用。設定先寫入，再重啟 `MoshiHookServe` 使用者登入排程。這是背景 daemon，不是 Windows SCM service；桌面使用者需保持登入，主機需保持喚醒。沒有待處理核准時，Moshi Hook 會自動安裝更新並重新啟動。此流程不安裝獨立原生 Moshi Desktop installer 或選用的 Moshi Skill。

此原生 Windows 整合仍是 experimental POC。Chat View、回覆／核准、Usage providers、Files、Diff 與 Browser Preview 取決於已安裝的 agent、Windows 支援、provider 登入狀態及適用的 Moshi 訂閱；啟用設定不會解鎖 Pro，也不代表已實測所有功能。Browser Preview 另需已有執行中的 dev server，macOS-only 功能不會安裝。配對前請閱讀 [Moshi 資料隱私說明](https://getmoshi.app/docs/hooks#data-privacy)；agent 事件與 Usage 同步可能會傳送至 Moshi 服務。

`Install-All` kickoff 會在每台尚未配對的 Windows 主機詢問 pairing token；單獨執行步驟 6 時則在腳本開頭提問。`Install-All` 交接的暫存 token 會以 DPAPI 加密保存於 `C:\ProgramData\CiEnvironment`，並由 orchestrated Step 6 使用後刪除。若略過配對或配對失敗，本機 Moshi Desktop 仍會啟動，但手機推播與 Usage 同步會保留為 `manual_action_required`；在 SSH host 上，E2EE 也會等到配對成功才啟用。請以登入桌面之同一帳號開啟一個**新的提權 PowerShell 7 視窗**，重新執行步驟 6 並輸入有效 pairing token。

只有已配對的 SSH host（`MONEY-PC`、`MONEY-LP3`）會啟用並重新檢查 E2EE。若啟用或驗證失敗，步驟 6 會回報 `manual_action_required`，但本機 daemon 仍會繼續執行。手機必須透過 SSH 連上該主機，才能取得 E2EE 金鑰；詳見 [Moshi E2EE 說明](https://getmoshi.app/docs/e2ee)。

非 SSH host 的 E2EE 狀態完全不由步驟 6 檢查、啟用或停用。若 E2EE 原本就是關閉，配對後手機即可直接閱讀**新事件**與 Usage，不需 SSH 交換金鑰；HTTPS 只保護傳輸，Moshi 服務中繼的未加密 event、通知、核准內容與 Usage 對 Moshi 伺服器仍是可讀的。若該主機原先已開啟 E2EE，步驟 6 會保留設定；沒有透過 SSH 取得金鑰的手機仍會看到加密項目或通用通知，腳本不會自動停用既有 E2EE。

腳本以 `-SkipService` 呼叫 upstream installer，避免在步驟 6 套用設定前先啟動 daemon，或讓安裝卡在等待該長駐子程序。之後由步驟 6 啟動既有 `MoshiHookServe` 排程，並更新自身 process PATH。其他已開啟的終端仍保留舊 PATH；請直接使用 stable 執行檔，不需重新安裝：

```powershell
& "$env:LOCALAPPDATA\Programs\Moshi Hook\bin\moshi-hook.exe" version
& "$env:LOCALAPPDATA\Programs\Moshi Hook\bin\moshi.exe"
```

啟動排程後，步驟 6 最多等待本機 gateway 15 秒，再執行一次 `moshi-hook doctor --json`，診斷上限也是 15 秒。腳本檢查 Herdr 與 session readiness 的結果，不只看命令 exit code。Herdr server 停止／不存在、舊版 server 仍在執行、無法取得診斷或結果格式異常時，會在既有步驟報告加入 `manual_action_required` 警告。需要本機 Moshi 時請先啟動 Herdr；若 server 已在執行，請先保存 pane 工作再人工修復或重啟，最後以 `moshi-hook doctor --json` 複查。腳本不會重啟 Herdr 或套用 doctor 的修正。無關功能、Pro 權限與 Usage snapshots 不列入安裝門檻；這項檢查不代表手機行為已驗收。

移除整合與登入排程：

```powershell
$moshiHook = Join-Path $env:LOCALAPPDATA 'Programs\Moshi Hook\bin\moshi-hook.exe'
Unregister-ScheduledTask -TaskName MoshiHookServe -Confirm:$false
& $moshiHook uninstall
& $moshiHook unpair
```

## PowerShell profile 行為

PowerShell 7 即使執行 SSH 指令也會載入使用者的 profile。步驟 3 會安裝有標記的守衛，讓帶有 `-c`、`-Command` 或 `-EncodedCommand` 的非互動 SSH 呼叫略過 profile；本機指令與互動式 SSH 則維持正常的 profile 行為。步驟 3 也會保守遷移重複的舊版 PSReadLine／Starship 區塊，不改動使用者內容或最後生效的 coreutils `PSConsoleHostReadLine` 覆寫。單獨執行步驟 6 會安裝相同守衛，但不遷移 PSReadLine。若 profile 有解析錯誤、最上層 `param()` 區塊或無法明確辨識的管理標記，腳本會保留原檔並警告需要手動處理；守衛安裝失敗不會中斷 SSH 設定。`DefaultShell` 的登錄設定行為維持不變。

## 使用手機 Moshi 搭配 OpenVPN 連線

在 Moshi 新增連線並產生 SSH 金鑰（Ed25519）；私鑰留在 Moshi 的安全儲存空間。從金鑰項目複製**公鑰**，透過經審查的 PR 加入 [`ssh-authorized-keys.pub`](./ssh-authorized-keys.pub)，並在註解標示手機（例如 `moshi-iphone`）。這份檔案是 server 端允許的使用者金鑰，部署前請先審查新增內容。變更合併後，在 `MONEY-PC` 與 `MONEY-LP3` 兩台 host 都重跑 host setup，更新各自允許的公鑰。若要撤銷金鑰，透過經審查的 PR 移除該公鑰，再於兩台 host 重跑 host setup。移除金鑰可阻止新連線，但不保證已建立的連線會中斷。

手機連上 Synology OpenVPN profile 後，在 Moshi 新增連線：**Connection type 選 SSH**、**Host** 填 host setup 輸出的 host LAN IP（例如 `192.168.111.28`）、**Port 填 2222**、**Username** 填 host setup 顯示的 `SSH user`，**Authentication 選 Key** 並選剛產生的手機金鑰。OpenVPN profile 必須將家中 LAN（`192.168.111.0/24`）路由至 VPN。首次連線時，先將 SSH host fingerprint 與 host setup 輸出的 `Host fingerprint` 比對再接受。之後 Moshi 應能偵測 Herdr 並顯示 workspace picker；若只進入一般 shell，請確認 `DefaultShell` 是 PowerShell 7，且 SSH 連線可執行 `herdr session list --json`。此 Windows host 提供 SSH，不是 Mosh 或 Eternal Terminal server。

## 使用 Windows 的 herdr 或 SSH 連線

連上 `MONEY-LAN` 後，SSH 的 `StrictHostKeyChecking accept-new` 會在第一次連線時自動將 host key 加入 client 的 known-hosts 檔案。單獨互動執行步驟 6 時，腳本會將 SSH config 中可連線的主機註冊為 Herdr saved machine；執行本機 `herdr`，即可在側邊欄切換主機。若要直接由本機 client 連線並使用本機剪貼簿貼上圖片，請執行 `herdr --remote money-pc` 或 `herdr --remote money-lp3`。`ssh -t money-pc herdr` 與 `ssh -t money-lp3 herdr` 仍可用於遠端 shell 工作流程（包括手機 SSH client），但此模式下 Herdr 在遠端主機執行，無法貼上本機剪貼簿的圖片。

`Install-All` 執行步驟 6 時不會提示；連上 `MONEY-LAN` 後，請在互動式終端機手動執行輸出中提示、且尚未註冊的主機命令：

```powershell
herdr machine add money-pc --label MONEY-PC --remote-session default
herdr machine add money-lp3 --label MONEY-LP3 --remote-session default
```

在 Windows 上，`herdr machine add` 會先探測 Unix shell，再切換至 PowerShell，因此可能出現 `The system cannot find the path specified.` 與 `#< CLIXML` 進度輸出。若命令最後顯示 `Saved SSH machine ... Remote server is ready.`，這兩段探測訊息屬正常輸出。

## 維護與疑難排解

若只需重跑 host 設定（在各 host 登入並連上家中 LAN），請使用提權的 PowerShell 7：

```powershell
$hostSetup = Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/setup-remote-host.ps1'
& ([scriptblock]::Create($hostSetup))
```

若 LAN/IP 變更而無法連線，請在家中 LAN 重跑 host 設定。若登入後 Wi-Fi 太晚連上，可重跑 host 設定或登出再登入。若 host IP 變動，client 的 SSH config 也要更新。請在 client 的非提權 PowerShell 中以 `Interactive` 模式指定新 IP 執行 helper（LP3 改用 `-MoneyLp3Ip`）；只重跑而不指定新 IP，仍會沿用舊值：

```powershell
$clientSetup = Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/setup-remote-client.ps1'
& ([scriptblock]::Create($clientSetup)) -Mode Interactive -MoneyPcIp '192.168.111.42'
```

建議設定 DHCP 保留位址，避免 IP 變動。SSH 紀錄在 `%LOCALAPPDATA%\CiEnvironment\HerdrSshd\sshd.log`，不會自動 rotate。

若 VPN PSK 輸入錯誤，請在互動式 PowerShell 修正 `MONEY-LAN`；若 setup 當時也新建了 `MONEY`，再改成 `$name = 'MONEY'` 執行一次（**不可修改既有的 `MONEY`**）：

```powershell
$name = 'MONEY-LAN'
$psk = Read-Host 'L2TP PSK' -AsSecureString
$ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($psk)
try { Set-VpnConnection -Name $name -L2tpPsk ([Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)) -Force } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
```

不要把 `MONEY` 改成 split tunnel：它刻意讓**所有**流量由地端對外 IP 出去。筆電不在家中 LAN 上就不能作為 herdr host。

### Synology `VPNCenter`（Openswan L2TP/IPsec）斷線與 MTU 排解

- **每 ~55 分鐘定時隧道黑洞（`INVALID_PAYLOAD_TYPE` / Commit Flag / `Role=2 RemotePort=0`）**：Synology 內建 Openswan（`pluto`）預設為 `rekey=yes` 與 `keylife=1h`，會在 Windows 連線約 55 分 30 秒時主動發起 Quick Mode Rekey（`17/%any`），與 Windows 的 Commit Flag 衝突並造成約 15 秒封包黑洞。於 `/usr/syno/etc/packages/VPNCenter/l2tp/ipsec.conf` 將設定改為 `rekey=no`、`keylife=8h` 與 `leftprotoport=17/1701`（維持 `ikelifetime=8h`；啟用 `rekey=no` 後 Openswan 會採用 client 提議的生命週期並改排 `EVENT_SA_EXPIRE` 而非 `EVENT_SA_REPLACE`，永遠由 Windows 主導無縫 `Role=1` Rekey）。
- **WAN PMTU < 1500（如 PPPoE／PMTU 1480）造成低速與高 TCP 重傳**：於 `/usr/syno/etc/packages/VPNCenter/l2tp/options.xl2tpd` 將 `mtu` 與 `mru` 由 `1400` 降為 `1350`，讓封裝後的外層封包小於 1480 bytes（`l2tpd.sh` 會自動重算 `MSS=$((MTU-44)) = 1306`）。
- **安全重載與 Synology PSK 還原**：更換 `options.xl2tpd` 前務必**先執行** `/var/packages/VPNCenter/target/scripts/l2tpd.sh stop`（否則 `stop` 會以新 MTU 計算 MSS 而無法刪除舊 `--set-mss` iptables 規則）。呼叫 `l2tpd.sh start` 前必須先執行 `/var/packages/VPNCenter/target/bin/synovpnnet restore_psk` 並移除 `/tmp/vpnc_ipsec_ready`，待 `/tmp/vpnc_ipsec_ready` 出現後再立即刪除明文 `/usr/syno/etc/packages/VPNCenter/l2tp/ipsec.secrets`；單獨重啟 `l2tpd.sh` 會讓 `pluto` 找不到 PSK（`no secrets filename matched`）並導致 Windows 回報 `Error 789`。
- **設定漂移複查**：在 DSM VPN Server UI 按下套用（`libsynovpn.so`）、升級 `VPNCenter` 或透過 Hyper Backup 還原設定，都可能覆寫 `ipsec.conf`（`rekey`、`keylife`、`leftprotoport`）或 `options.xl2tpd`（`mtu`/`mru`）。執行 DSM 或套件異動後請複查上述欄位及 `ipsec auto --status`（確認 `DONTREKEY` 與 `EVENT_SA_EXPIRE`）。
