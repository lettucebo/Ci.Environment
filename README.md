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
- Host-name tiers: `MONEY-PC` and `MONEY-SLS2` get the full toolset; other hosts skip heavy software (Visual Studio Enterprise + extensions, WSLc DB containers, Hyper-V, Power BI, SSMS, and older .NET SDKs). WSL2, Ubuntu, and Windows Sandbox remain available on every host; Sandbox requires a supported Windows edition and BIOS virtualization.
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
- Moshi Hook and the free browser-based Moshi Desktop UI on every Windows host; paired `MONEY-PC` and `MONEY-LP3` also enable E2EE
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

Install PowerShell 7 and the base Windows configuration. **Run this required first step as Administrator**; the signed-in account must already have a trusted `azure-powershell` repository. Windows on Arm gets native PowerShell 7.6 LTS. Step 0 enables Remote Desktop and its firewall rule group on every host. When run separately, save work first: the step reboots in 30 seconds (`shutdown /a` cancels it).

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

Run as Administrator (Windows PowerShell 5.1 is supported). Step 2 installs the latest NVIDIA Studio or Game Ready DCH driver for a supported GPU, with a clean install that resets NVIDIA settings; it never reboots automatically. It also installs Wacom and an applicable Epson L3550 **3.80.05** driver after verifying that queue's PnP identity and compatible WSD, USBPRINT, or RAW/LPR connection. The script selects the native x64 or ARM64 INF and only replaces the known Epson V4 / Microsoft IPP class drivers after version and printer-environment verification; unsupported IPP connections are left unchanged. `MONEY-PC` also gets the power, RTX 3080 recovery, NZXT CAM, and DisplayLink setup.

[Open `02.Driver.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/02.Driver.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/02.Driver.ps1')
```

### Step 3: Core Development Tools

Run in elevated PowerShell 7 with WinGet/App Installer ready. Back up existing Starship and herdr configuration first because Step 3 overwrites them. It installs the core toolchain (including Go, Azure PowerShell `Az`, herdr), sets Microsoft Intelligent Terminal as the default, safely removes Windows Terminal when prechecks pass, and updates WSL/wslc; Docker Desktop is not installed. Step 3 also installs herdr's Copilot CLI integration through a verified same-user Medium-integrity bridge and writes a managed temporary `agent-detection\copilot.toml` override (`%APPDATA%\herdr\agent-detection` by default or `%XDG_CONFIG_HOME%\herdr\agent-detection` when set) for [herdrdev/herdr#5799](https://github.com/herdrdev/herdr/issues/5799) and [herdrdev/herdr#4329](https://github.com/herdrdev/herdr/issues/4329). The installer preserves non-Ci.Environment overrides, but the managed override shadows remote Copilot detection updates and is recreated on rerun until the upstream issues are fixed. Windows on Arm prefers native packages. When run separately, save work first: the step reboots in 20 seconds (`shutdown /a` cancels it).

[Open `03.Setup01.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/03.Setup01.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/03.Setup01.ps1')
```

### Step 4: Additional Tools

Install additional development tools and configurations, including NVM for Windows / Node.js, a GPG signing-key logon warm-up task, and native wslc development databases on `MONEY-PC` and `MONEY-SLS2`. Requires an elevated PowerShell 7 session; run Step 3 first to configure Git/GPG and the required prerequisites.

[Open `04.Setup02.ps1`](./Environment/ENVIRONMENT-MONEY-INSTALL/04.Setup02.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/04.Setup02.ps1')
```

For prerequisites, NVM/ARM64, GPG, WSL container operation, and cleanup details, see the [Step 4 notes](./Environment/ENVIRONMENT-MONEY-INSTALL/SETUP02.md).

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

The script installs PowerShell 7, Intelligent Terminal, GitHub Copilot CLI, Visual Studio Code, Tailscale, and 7-Zip via WinGet with no reboot; it downloads the Copilot custom instructions from https://gist.github.com/lettucebo/6fe5fb1d212a8b0e708cad38f18c3e88 to `$HOME\.copilot\copilot-instructions.md`; afterwards, open a new terminal and sign in with `copilot` (`/login`) and `tailscale up`.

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
