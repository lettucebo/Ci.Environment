# Remote Access (Step 6)

[繁體中文版 (Traditional Chinese)](REMOTE.zh-TW.md) | [Back to README](../../README.md)

Detailed setup, connection, and troubleshooting notes for `06.REMOTE.ps1`.

## Install

Run Step 3 first so herdr is installed and `C:\Source\Repos` exists. Run Step 6 in an elevated PowerShell 7 session as the same account signed in to the desktop. Moshi Hook is installed on every Windows host, even when the optional SSH/VPN setup is skipped. On `MONEY-PC` and `MONEY-LP3`, connect to the home LAN first; the managed firewall rule applies only on Private/Domain networks.

[Open `06.REMOTE.ps1`](./06.REMOTE.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/06.REMOTE.ps1')
```

## `Install-All.ps1` kickoff inputs

On a **client** machine, the kickoff collects inputs before running any steps. If either VPN profile is missing, it asks for the VPN server FQDN/IP and L2TP/IPsec PSK; press Enter at the server prompt to reuse an existing `MONEY` server. `MONEY-LAN` may use a different server name without changing `MONEY`. It also asks for missing LAN IPs of `MONEY-PC` and `MONEY-LP3`, the SSH user if a host IP is supplied, and an optional Split-DNS suffix (for example, `.example.com`) and IPv4 DNS server for `MONEY-LAN`. Leave an optional host IP or Split-DNS suffix blank to skip it. There is no prompt timeout. Windows asks for the VPN account credentials when you first connect; setup does not handle or log them. The remaining steps run unattended. Kickoff skips these VPN/SSH client prompts on `MONEY-PC` and `MONEY-LP3`. On **every unpaired Windows host**, it asks once for a Moshi pairing token (press Enter to pair manually later).

## VPN and SSH

When creating `MONEY-LAN`, you can supply its independent endpoint with `-VpnServer 'vpn.example.com'` to the client helper, or press Enter at the server prompt to reuse the existing `MONEY` endpoint. Neither choice changes an existing `MONEY` profile. `MONEY-LAN` is a separate L2TP split-tunnel profile that routes only `192.168.111.0/24` with `DisableClassBasedDefaultRoute=1` and `IpInterfaceMetric=500` (so external DNS prefers the local network interface); the existing full-tunnel `MONEY` profile is never changed.

You can also pass `-SplitDnsSuffix '.example.com' -SplitDnsServer '192.168.111.3'` (or answer the Interactive prompt) to add a connected-only Per-VPN NRPT rule on `MONEY-LAN` with auto-trigger disabled (`AutoTiggerCapable=0`, `IsAutoTriggerEnabled=False`) and an empty `TrustedNetwork` list. While `MONEY-LAN` is connected, queries under that suffix go to the configured home DNS server and the NRPT rule is removed automatically on disconnect. Disconnect `MONEY-LAN` before applying phonebook or Split-DNS updates (`Verify` checks the saved state offline without prompting or writing). Because Windows inbox L2TP still accepts PPP IPCP `ms-dns` when `IpNameAssign=1` is kept to preserve full-tunnel `MONEY`, Windows Smart Multi-Homed Name Resolution may still fall back to VPN DNS if local DNS times out. Make sure the internal DNS zone resolves the VPN endpoint FQDN (`vpn.example.com`) to its public IP so redialing after disconnect never hits a poisoned private IP in cache.

On `MONEY-PC` and `MONEY-LP3`, Step 6 sets up a user-owned, key-only SSH server on port 2222, bound **only to a home-LAN IPv4 address**, with `ClientAliveInterval 30` and `ClientAliveCountMax 3`, and one firewall rule limited to the home LAN and VPN address pools (`10.2.0.0/24` for L2TP and Synology OpenVPN's default `10.8.0.0/24`) on Private/Domain networks. For a different VPN pool, pass its CIDR with `-VpnPrefix` when rerunning the host setup. Managed client SSH entries include `ServerAliveInterval 15` and `ServerAliveCountMax 4`.

Setup also sets the machine-wide OpenSSH `DefaultShell` to PowerShell 7 so Moshi can detect herdr on native Windows; this affects other Windows OpenSSH servers on the machine too. An unrelated existing `DefaultShell` is never overwritten and requires manual review. If this setup added the value and you need to undo it (only if it was absent beforehand), run `Remove-ItemProperty HKLM:\SOFTWARE\OpenSSH -Name DefaultShell`.

The server and `herdr server` start when that user signs in; SSH requires the user to be signed in and the host to be awake and on the home LAN. Setup must be run on the home LAN with an elevated session belonging to the signed-in user. Other machines get an SSH config entry only for hosts whose LAN IP is supplied. When running Step 6 separately, client prompts happen at the start of the script, not during unattended setup.

## Moshi Hook

Step 6 installs the latest Moshi Hook on **every Windows host**. It enables usage collection, host metrics, always-on discovery, automatic updates, inline visuals, all-port preview scanning and Git background fetch, and disables mute-push, nested-agent suppression and no-multiplexer push suppression. It installs hooks for agents with existing configuration roots, preserving existing hooks rather than forcing unused agents. `C:\Source\Repos` is appended to the Files root list without replacing existing roots (or reported as `manual_action_required` if the directory is missing). On paired SSH hosts (`MONEY-PC` and `MONEY-LP3`), Step 6 also enables and verifies end-to-end encryption (E2EE) without rotating an existing key. On other hosts, Step 6 leaves the existing E2EE setting untouched; it does not enable or disable it. Settings are applied before restarting the `MoshiHookServe` user logon task. This is the background daemon, not a Windows SCM service; the desktop user must remain signed in and the host awake. Moshi Hook installs updates and restarts automatically when no approval is pending. The separate native Moshi Desktop installer and optional Moshi Skill are not installed.

This native Windows integration remains an experimental POC. Chat View, replies/approvals, Usage providers, Files, Diff and Browser Preview depend on the installed agent, Windows support, provider sign-in and the applicable Moshi subscription; enabling settings does not unlock Pro or verify every feature. Browser Preview also requires a running dev server, and macOS-only features are not installed. Review [Moshi's data privacy notes](https://getmoshi.app/docs/hooks#data-privacy) before pairing; agent events and Usage sync may be sent to Moshi's service.

A fresh `Install-All` kickoff asks for a pairing token on every unpaired Windows host; Step 6 prompts at its start when run separately. The `Install-All` handoff token is DPAPI-encrypted under `C:\ProgramData\CiEnvironment` and removed by orchestrated Step 6 after use. If pairing is skipped or fails, local Moshi Desktop still starts, but mobile push and Usage sync remain pending with a `manual_action_required` warning. On an SSH host, E2EE also remains pending until pairing succeeds. Open a **new elevated PowerShell 7 window** as the signed-in desktop user, rerun Step 6, and enter a valid pairing token to complete those features.

E2EE is enabled and rechecked only on the paired SSH hosts (`MONEY-PC` and `MONEY-LP3`). If enablement or verification fails, Step 6 reports `manual_action_required` and leaves the local daemon running. Phones receive a host's E2EE key only after connecting to that host over SSH. See [Moshi's E2EE notes](https://getmoshi.app/docs/e2ee) for the key and encryption boundary.

On a non-SSH host, Step 6 never checks, enables, or disables E2EE. If E2EE is already off, pairing lets the phone read **new events** and Usage without an SSH key exchange. HTTPS still protects those payloads in transit, but the unencrypted event, notification, approval and Usage content relayed by Moshi's service is readable by Moshi's servers. If that host already had E2EE enabled, Step 6 preserves it: a phone that has never connected over SSH will not have the key and will keep seeing encrypted items or generic notifications. Step 6 intentionally does not disable existing E2EE automatically.

The upstream installer is called with `-SkipService` so it does not start a daemon before Step 6 applies settings or leave setup waiting on that long-lived child process. Step 6 then starts the existing `MoshiHookServe` task and refreshes its own process PATH. Other already-open terminals keep their old PATH; use the stable executable directly rather than reinstalling:

```powershell
& "$env:LOCALAPPDATA\Programs\Moshi Hook\bin\moshi-hook.exe" version
& "$env:LOCALAPPDATA\Programs\Moshi Hook\bin\moshi.exe"
```

After starting the task, Step 6 waits up to 15 seconds for the local gateway, then runs one `moshi-hook doctor --json` check with a 15-second timeout. It checks the Herdr and session-readiness results, not just the command's exit code. A stopped/missing Herdr server, a stale running server, an unavailable diagnostic, or malformed results produce a `manual_action_required` warning. Start Herdr for local Moshi use when needed; if a server is already running, save pane work before repairing or restarting it, then recheck with `moshi-hook doctor --json`. Setup does not restart Herdr or apply doctor's fixes. Unrelated features, Pro access and Usage snapshots are not installation gates; this check does not verify phone behavior.

To remove the integration and its logon task:

```powershell
$moshiHook = Join-Path $env:LOCALAPPDATA 'Programs\Moshi Hook\bin\moshi-hook.exe'
Unregister-ScheduledTask -TaskName MoshiHookServe -Confirm:$false
& $moshiHook uninstall
& $moshiHook unpair
```

## PowerShell profile behavior

PowerShell 7 loads the user's profile even for SSH commands. Step 3 installs a marked guard that skips the profile for noninteractive SSH invocations using `-c`, `-Command`, or `-EncodedCommand`; local commands and interactive SSH keep their normal profile behavior. Step 3 also conservatively migrates duplicate legacy PSReadLine/Starship blocks without changing user content or the final coreutils `PSConsoleHostReadLine` override. Standalone Step 6 installs the same guard but does not migrate PSReadLine. Profiles with parse errors, a top-level `param()` block, or ambiguous managed markers are left untouched with a manual-action warning; guard installation failure does not abort SSH setup. The `DefaultShell` registry behavior is unchanged.

## Connect from a phone with Moshi and OpenVPN

In Moshi, add a connection and generate an SSH key (Ed25519); the private key stays in Moshi's secure storage. Copy the **public** key from the key row and add it through a reviewed PR to [`ssh-authorized-keys.pub`](./ssh-authorized-keys.pub), with a comment identifying the phone (for example, `moshi-iphone`). These are the server-side allowed user keys, so review additions before deploying. After the change is merged, rerun host setup on both `MONEY-PC` and `MONEY-LP3` so each host refreshes its authorized-key file. To revoke the key, remove its public-key line through a reviewed PR and rerun host setup on both hosts. This prevents new logins but does not guarantee that already-established sessions end.

Connect the phone to the Synology OpenVPN profile, then create a Moshi connection with **Connection type: SSH**, **Host** set to the host's LAN IP shown by host setup (for example, `192.168.111.28`), **Port: 2222**, **Username** copied from the host setup's `SSH user` output, and **Authentication: Key** using the generated phone key. The OpenVPN profile must route the home LAN (`192.168.111.0/24`) through the VPN. On first connection, compare the SSH host fingerprint with the `Host fingerprint` printed by host setup before accepting it. Moshi should then detect Herdr and offer its workspace picker; if it opens a plain shell instead, verify that `DefaultShell` is PowerShell 7 and that `herdr session list --json` works over SSH. This Windows host exposes SSH, not a Mosh or Eternal Terminal server.

## Connect from Windows with herdr or SSH

Connect `MONEY-LAN`; on first connection, SSH's `StrictHostKeyChecking accept-new` automatically adds the host key to the client's known-hosts file. An interactive standalone Step 6 registers reachable SSH-config hosts as saved Herdr machines; run local `herdr` and switch between them in the sidebar. For a direct local-client attach that supports local clipboard image paste, run `herdr --remote money-pc` or `herdr --remote money-lp3`. `ssh -t money-pc herdr` and `ssh -t money-lp3 herdr` remain available for a remote-shell workflow (including phone SSH clients), but Herdr runs on the remote host in this mode and cannot paste images from the local clipboard.

Step 6 does not prompt during `Install-All`; in an interactive terminal after connecting `MONEY-LAN`, run the reported command for each configured host that still needs registration:

```powershell
herdr machine add money-pc --label MONEY-PC --remote-session default
herdr machine add money-lp3 --label MONEY-LP3 --remote-session default
```

On Windows, `herdr machine add` probes for a Unix shell before switching to PowerShell, so `The system cannot find the path specified.` and `#< CLIXML` progress output may appear. These probe messages are expected when the command finishes with `Saved SSH machine ... Remote server is ready.`

## Maintenance and troubleshooting

To rerun only the host setup (on each host, signed in and on the home LAN), use an elevated PowerShell 7 session:

```powershell
$hostSetup = Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/setup-remote-host.ps1'
& ([scriptblock]::Create($hostSetup))
```

If SSH is not listening after a LAN/IP change, rerun host setup while on the home LAN. If Wi-Fi connected too late after sign-in, rerun host setup or sign out and back in. If the host IP changed, update the client SSH config too. In a non-elevated PowerShell session on the client, run the helper in `Interactive` mode with the new IP (use `-MoneyLp3Ip` instead for LP3); rerunning without a new IP keeps the saved value:

```powershell
$clientSetup = Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/setup-remote-client.ps1'
& ([scriptblock]::Create($clientSetup)) -Mode Interactive -MoneyPcIp '192.168.111.42'
```

Consider a DHCP reservation so each host keeps its LAN IP. The SSH log is at `%LOCALAPPDATA%\CiEnvironment\HerdrSshd\sshd.log` and can grow without automatic rotation.

If the VPN PSK was entered incorrectly, repair `MONEY-LAN` in an interactive PowerShell session; if setup also created `MONEY`, repeat with `$name = 'MONEY'` (never change a pre-existing `MONEY` profile):

```powershell
$name = 'MONEY-LAN'
$psk = Read-Host 'L2TP PSK' -AsSecureString
$ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($psk)
try { Set-VpnConnection -Name $name -L2tpPsk ([Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)) -Force } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
```

Do not change `MONEY` to split tunnel: it intentionally sends **all** traffic through the on-premises public IP. A laptop away from the home LAN cannot serve herdr.

### Synology `VPNCenter` (Openswan L2TP/IPsec) disconnects and MTU

- **Hourly (~55-minute) tunnel blackouts (`INVALID_PAYLOAD_TYPE` / Commit Flag / `Role=2 RemotePort=0`)**: Synology's Openswan (`pluto`) defaults to `rekey=yes` and `keylife=1h`, initiating Quick Mode rekeys ~55m30s into a Windows session (`17/%any`) that collide with Windows' Commit Flag and stall traffic for ~15 seconds. In `/usr/syno/etc/packages/VPNCenter/l2tp/ipsec.conf`, set `rekey=no`, `keylife=8h`, and `leftprotoport=17/1701` (keep `ikelifetime=8h`; with `rekey=no`, Openswan adopts the client-proposed lifetime and schedules `EVENT_SA_EXPIRE` instead of `EVENT_SA_REPLACE`, letting Windows drive seamless `Role=1` rekeys).
- **Low throughput / high TCP retransmits when WAN PMTU < 1500 (e.g., PPPoE / PMTU 1480)**: Lower `mtu` and `mru` in `/usr/syno/etc/packages/VPNCenter/l2tp/options.xl2tpd` from `1400` to `1350` so encapsulated packets fit under 1480 bytes (`l2tpd.sh` computes `MSS=$((MTU-44)) = 1306`).
- **Safe reload and PSK restoration**: Always run `/var/packages/VPNCenter/target/scripts/l2tpd.sh stop` **before** swapping `options.xl2tpd` (otherwise `stop` computes the new MSS and fails to delete the old `--set-mss` iptables rule). Before calling `l2tpd.sh start`, run `/var/packages/VPNCenter/target/bin/synovpnnet restore_psk` and remove `/tmp/vpnc_ipsec_ready`, wait until `/tmp/vpnc_ipsec_ready` appears, then delete the plaintext `/usr/syno/etc/packages/VPNCenter/l2tp/ipsec.secrets`. Restarting `l2tpd.sh` alone leaves `pluto` with no PSK (`no secrets filename matched`) and causes Windows `Error 789`.
- **Configuration drift**: Applying settings in the DSM VPN Server UI (`libsynovpn.so`), upgrading `VPNCenter`, or restoring a Hyper Backup can overwrite `ipsec.conf` (`rekey`, `keylife`, `leftprotoport`) or `options.xl2tpd` (`mtu`/`mru`). Re-verify those directives and `ipsec auto --status` (`DONTREKEY` / `EVENT_SA_EXPIRE`) after any DSM or package update.
