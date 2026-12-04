# Ci.Environment

[繁體中文版 (Traditional Chinese)](README.zh-TW.md)

Automated Windows development environment setup scripts using PowerShell, [WinGet](https://learn.microsoft.com/windows/package-manager/winget/) and [Chocolatey](https://chocolatey.org/).

## Features

- One-command installation for development tools
- Automated Windows configuration
- Support for Windows Sandbox environment
- Server environment setup scripts
- AI-powered development tools (Claude, GitHub Copilot)
- Multiple .NET SDK versions (.NET Core 2.1 through .NET 10)
- Performance-aware install: powerful workstations (`MONEY-PC`, `MONEY-SLS2`) get the full toolset, while thin-and-light laptops (the default, matched by computer name) skip heavy software (Visual Studio Enterprise + extensions, WSLc DB containers, Hyper-V, Power BI, SSMS, older .NET SDKs). WSL2, Ubuntu, and Windows Sandbox stay enabled on every host (Windows Sandbox requires a supported Windows edition and BIOS virtualization).
- Windows on Arm detection with native ARM64 package/install preference; packages without an ARM64 build remain on Windows x64 emulation.

## What's Included

### Development Tools
- Visual Studio 2025 Enterprise
- Visual Studio Code & VS Code Insiders
- SQL Server Management Studio
- Microsoft WSL containers (`wslc`, WSL 3.0.5+; no Docker Desktop)
- Git & TortoiseGit
- GitHub CLI (`gh`) and the standalone GitHub Copilot CLI
- Microsoft Intelligent Terminal (the default Windows terminal application)
- herdr (terminal workspace for coding agents) and the [`kryptamine/herdr-auto-title`](https://github.com/kryptamine/herdr-auto-title) plugin
- Moshi Hook and the free browser-based Moshi Desktop UI with Windows-supported free Hook settings on every Windows host; paired SSH hosts (`MONEY-PC` and `MONEY-LP3`) also enable E2EE
- Remote herdr access on `MONEY-PC` and `MONEY-LP3` over SSH, including Moshi on a phone over OpenVPN

### SDKs & Runtimes
- .NET Framework 4.8
- .NET Core 2.1, 2.2, 3.1
- .NET 5.0, 6.0, 7.0, 8.0, 9.0, 10.0
- Node.js (via nvm)
- Python
- OpenJDK
- Go

### Cloud & DevOps
- Azure CLI & Azure Functions Core Tools
- Azure PowerShell (`Az` module)
- Azure Storage Explorer
- Terraform

### Productivity & AI
- 1Password
- Claude (Desktop & Claude Code CLI)
- GitHub Copilot
- PowerToys
- Microsoft Teams
- Typeless (AI voice dictation)
- SayIt

## Quick Start

You can either **run everything with one command** (recommended) or run the numbered steps individually.

### Option A: One-Command Install (all steps, auto-resume across reboots)

Run this **once** in an elevated PowerShell session to install the whole pipeline (Steps 0–6) end to end:

[Open `Install-All.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/Install-All.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/Install-All.ps1')
```

The orchestrator snapshots the scripts to `C:\ProgramData\CiEnvironment`, then runs Steps 0 → 6 in order. Windows Update runs **twice** to catch updates that only appear after the first reboot. The machine reboots **only when Windows reports a pending reboot** (so a second update pass that finds nothing simply continues) — typically two to four times — resuming automatically after each reboot via a per-user logon Scheduled Task (`CiEnvironmentResume`).

The kickoff may ask once for VPN/SSH settings on client machines and a Moshi pairing token on every unpaired Windows host. See the [Remote Access notes](./Environment/ENVIRONMENT-MONEY-INSTALL/REMOTE.md) for setup, connection, and troubleshooting details.

> **Semi-automatic on passwordless / Windows Hello (PIN) accounts.** Windows disables password-based auto-logon when the account is passwordless/Hello-only, so after each reboot you must **unlock with your PIN**; the install then continues on its own. No password is ever stored. (On a local/AD account with a password, sign-in still just happens normally.)

**Cancel / recover:**

- During a reboot countdown: `shutdown /a`
- Stop auto-resuming: `Unregister-ScheduledTask -TaskName CiEnvironmentResume -Confirm:$false`
- State and logs live under `C:\ProgramData\CiEnvironment`. Re-running the kickoff command restarts a completed run or resumes an aborted one.

### Option B: Run each step manually

Open **PowerShell as Administrator** and run the following commands in order:

### Step 0: Pre-configuration (Required)

Install PowerShell 7 and essential configurations. **This step must be executed first.**

On ARM64 hosts, Step 0 resolves the native `Program Files` directory and installs the PowerShell 7.6 LTS ARM64 MSI directly after HTTPS redirect-host, SHA-256, and Microsoft Authenticode verification. `Install-All.ps1` refuses to launch later steps with an x64/x86 `pwsh.exe`; reboot-required MSI exits are handed back to the orchestrator.

[Open `00.PreConfig.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/00.PreConfig.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/00.PreConfig.ps1')
```

### Step 1: Windows Update (Optional)

Run Windows Update to ensure your system is up to date.

[Open `01.WinUpdate.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/01.WinUpdate.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/01.WinUpdate.ps1')
```

### Step 2: NVIDIA Driver + Hardware Setup (Optional)

Detect whether an NVIDIA GPU is present and install the latest NVIDIA Studio Driver (DCH) on `MONEY-PC` or the latest Game Ready Driver (GRD, DCH) on other hosts. On `MONEY-PC`, the script also disables Windows Fast Startup while keeping Hibernate available. The driver step auto-skips on machines without an NVIDIA GPU and never reboots automatically.

The script ensures Chocolatey is installed (bootstraps it if missing) and installs the **Wacom Tablet driver** via its official universal installer on every host. It then drives the official Logi Options+ installer through the upstream [`Qetesh/logi-options-plus-mini`](https://github.com/Qetesh/logi-options-plus-mini) PowerShell wrapper (silent install; Quiet, SSO, Update, DFU and Backlight enabled; analytics / Flow / LogiVoice / AI Prompt Builder / Device Recommendation / Smart Actions / Actions Ring left off). For an existing local Epson L3550 queue, the script verifies that queue's L3550 PnP identity and a vendor-driver-compatible connection (APMON WSD, traditional USBPRINT, or RAW/LPR Standard TCP/IP), then can replace either **`Epson ESC/P-R V4 Class Driver`** or **`Microsoft IPP Class Driver`** with Epson driver package **3.80.05**. Architecture detection selects `E1WF1BZE.INF` / `Windows x64` or `E1BF1BZE.INF` / `Windows ARM64`, and registration is accepted only after the `3.80.05.00` version and matching printer environment are confirmed. Unverified devices, IPP / IPP-over-USB endpoints, and incompatible ports are left unchanged with a manual-action warning; if no local L3550 queue exists, the script reports the no-op and does not preinstall the driver. On the `MONEY-PC` workstation it additionally installs **NZXT CAM** via Chocolatey to manage NZXT hardware (coolers / RGB controllers) and installs or upgrades the latest official **DisplayLink USB Graphics Driver** through WinGet; both steps are skipped on any other host.

[Open `02.Driver.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/02.Driver.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/02.Driver.ps1')
```

### Step 3: Core Development Tools

Install core development tools and applications, including Go, Azure PowerShell (`Az`), herdr, and the herdr-auto-title plugin. Healthy existing Azure PowerShell installs are reused; new `Az` installs are placed in `AllUsers` from the managed `azure-powershell` repository, verified after installation, and reported as a warning without stopping the remaining Step 3 work if setup fails. Step 3 installs Microsoft Intelligent Terminal, sets PowerShell 7 as its default profile, applies the configured Nerd Font to the terminal defaults, and sets it as the Windows default terminal application. It then removes Microsoft Windows Terminal (including its provisioned package) when it is not running, after backing up its existing `settings.json` without overwriting an earlier backup. If Windows Terminal is still open or the removal prechecks cannot be verified safely, Step 3 keeps it installed and reports a `manual_action_required` warning instead of interrupting the session. Use `wtai.exe` or the Start menu entry to open Intelligent Terminal directly. Update WSL and verify Microsoft `wslc` 3.0.5+; Docker Desktop is no longer installed. The existing gsudo installation must be 2.6.1+ for elevated container setup and cleanup.

On ARM64, Step 3 keeps WinGet's native ARM64 selection for packages that publish one, then handles the exceptions explicitly: Git moves from Chocolatey `git.install` to WinGet `Git.Git` (a trusted, provenance-verified existing x64 Git install is replaced with `--architecture arm64 --force`; an old Chocolatey package record is not automatically uninstalled), ShareX uses the native Microsoft Store package, and Terraform is downloaded from HashiCorp's official ARM64 ZIP after checksum/PE/PATH verification. NVM for Windows is intentionally deferred to Step 4 so its per-user installer runs at Medium integrity rather than from elevated Step 3. New SayIt installs prefer an ARM64 MSI when available and otherwise use the x64 MSI under Prism. Packages with no official Windows ARM64 build—such as Azure CLI, Gpg4win, AutoHotkey, NSSM, Bing Wallpaper, LittleBigMouse, and herdr—remain supported through x64 emulation instead of switching to unofficial forks.

[Open `03.Setup01.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/03.Setup01.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/03.Setup01.ps1')
```

### Step 4: Additional Tools

Install additional development tools and configurations. Run Step 3 first so the global Git signing key and GPG program are configured. At the next desktop sign-in, a per-user scheduled task waits 30 seconds and uses that signing key to open Gpg4win Pinentry when the key is locked. The passphrase remains in `gpg-agent` for at most seven days, with external password caching disabled; the task is registered but never run during installation. Inspect failures with `Get-ScheduledTaskInfo -TaskName StartGpgAgentAtLogon`: `0` means the key was unlocked or already cached, `20` means Git/GPG policy validation failed, and `21` means signing or Pinentry was cancelled or failed. On `MONEY-PC` and `MONEY-SLS2`, Step 4 also creates SQL Server 2025 (`mssql2025`), Redis (`redis`) and PostgreSQL (`postgres`) with native wslc.

Step 4 installs `AuthorSoftware.NVMWindows` and performs all NVM/Node mutations through the existing same-user, Medium-integrity gsudo bridge rather than from the elevated setup process. Untrusted/ambiguous NVM v1 roots are not automatically migrated. On ARM64 it resolves and installs the exact LTS and Current versions, rebuilds an x64 version with `--force` (global npm packages stored inside that old version directory are replaced), and verifies the PATH-resolved NVM v2 shim or `.nodejs` junction reports the exact active `process.version` with `process.arch === "arm64"`. If Current installation fails, a verified LTS remains usable and the failure is reported.

[Open `04.Setup02.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/04.Setup02.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/04.Setup02.ps1')
```

#### WSL containers

Containers belong to the same account's **standard-user session**. Elevated setup and `Scripts\Cleanup.ps1` use a publisher/version-verified, Administrators/SYSTEM-only temporary gsudo copy to launch at Medium integrity; trust or identity failures require manual action, never an administrator-session fallback. For daily commands, open a **non-elevated terminal**:

```powershell
wslc version
wslc container list --all --format json --no-trunc
wslc container logs postgres
wslc container stop postgres
wslc container start postgres
```

Ports explicitly bind all interfaces (`0.0.0.0:1433`, `0.0.0.0:6379`, `0.0.0.0:5432`); access still depends on existing firewall/network rules. SQL Server uses `mssql2025-data:/var/opt/mssql`, PostgreSQL uses `postgres-data:/var/lib/postgresql` (the PostgreSQL 18+ parent directory); Redis has no additional volume. `CI_DEV_DB_PASSWORD` overrides the local-development password for newly created SQL/PostgreSQL containers. Reruns preserve compatible containers and data; conflicting settings require manual review, not replacement.

`--restart always` restores previously started containers when the **standard-user wslc session** next starts, including potentially manually stopped containers; it is not `unless-stopped`. No logon task is added, so Windows sign-in alone does not guarantee startup. Cleanup asks for confirmation and only runs `image prune --all --force`, preserving containers and volumes.

Existing Docker Desktop data is **not imported**. Setup never uninstalls Desktop or deletes its old data; the separately authorized cleanup on the current laptop is a one-time migration, not installer behavior. Native wslc is not a Docker API/Compose/Dev Containers compatibility layer. See [Microsoft's WSL containers documentation](https://learn.microsoft.com/windows/wsl/wsl-container).

### Step 5: Edge Extensions (Optional)

Configure Microsoft Edge extensions and settings (requires PowerShell 7).

[Open `05.EdgeExtensions.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/05.EdgeExtensions.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/05.EdgeExtensions.ps1')
```

For the list of extensions to be installed, see [EdgeExtensions.md](./Environment/ENVIRONMENT-MONEY-INSTALL/EdgeExtensions.md)

### Step 6: Remote Access (Optional)

Configure VPN profiles, key-only SSH/herdr access, and Moshi Hook on every Windows host. Requires PowerShell 7; run Step 3 first to install herdr and create `C:\Source\Repos`. SSH host setup remains limited to `MONEY-PC` and `MONEY-LP3`.

[Open `06.REMOTE.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/06.REMOTE.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/06.REMOTE.ps1')
```

For setup, connection, and troubleshooting details, see the [Remote Access notes](./Environment/ENVIRONMENT-MONEY-INSTALL/REMOTE.md).

## Windows Sandbox

For testing in Windows Sandbox environment:

[Open `ENVIRONMENT-MONEY-SANDBOX.ps1`](./Environment/ENVIRONMENT-MONEY-SANDBOX.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-SANDBOX.ps1')
```

## Server Setup Scripts

Additional scripts are available for server environment setup in the [Work](./Work) folder:

- `ENVIRONMENT-GATEWAY-INSTALL.ps1` - Gateway server setup
- `ENVIRONMENT-MONEY-MS-INSTALL.ps1` - Streaming and presentation tools setup (StreamDeck, OBS Studio, PowerBI, OBS-NDI, Zoomit)
- `ENVIRONMENT-WIN-SERVER-API-INSTALL.ps1` - API server setup
- `ENVIRONMENT-WIN-SERVER-DB-INSTALL.ps1` - Database server setup
- `ENVIRONMENT-WIN-SERVER-WEB-INSTALL.ps1` - Web server setup
- `ENVIRONMENT-WIN-SERVER-SCHEDULE-INSTALL.ps1` - Scheduled task server setup

## macOS Support

For macOS users, see [ENVIRONMENT-MONEY-INSTALL-MAC.sh](./Environment/ENVIRONMENT-MONEY-INSTALL-MAC.sh)

## Documentation

For detailed software list and manual installation instructions, see [ENVIRONMENT-MONEY.md](./ENVIRONMENT-MONEY.md)

## Requirements

- Windows 10/11 or Windows Server
- PowerShell (Administrator privileges required)
- Internet connection

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.
