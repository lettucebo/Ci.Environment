# Additional Tools (Step 4)

[繁體中文版 (Traditional Chinese)](SETUP02.zh-TW.md) | [Back to README](../../README.md)

Detailed installation and operating notes for `04.Setup02.ps1`.

## Install

Run Step 4 in an **elevated PowerShell 7 session as the same account signed in to the desktop**. A PowerShell version below 7 or a session without administrator rights stops Step 4 immediately. Run Step 3 first so the global Git signing key and GPG program, NVM prerequisites, and other required developer tools are configured.

After those whole-step gates pass, failures in the following phase-specific checks are reported as warnings and skip only the affected phase rather than stopping the rest of Step 4:

- NVM/Node.js mutations on every host require a trusted, publisher/version-verified `gsudo` 2.6.1+ so they can run through the same-user, Medium-integrity bridge.
- The GPG logon task registration requires Step 3's absolute, valid `gpg.program` and `gpgconf.exe`; a missing or invalid GPG program configuration leaves the task unregistered with a warning. At the next logon, the task separately validates the global signing fingerprint, OpenPGP configuration, and cache policy; a validation failure returns `20`.
- Native wslc database containers are created only on `MONEY-PC` and `MONEY-SLS2`. Those hosts additionally require verified WSL / wslc 3.0.5+ and the same protected gsudo bridge.

Step 3 configures Git to use a signing fingerprint, but it does not import the corresponding private key. The same desktop user's GnuPG keyring must already contain that signing private key. If it is missing, Step 4 can still register the logon task; the task's signing attempt at the next logon returns `21`.

[Open `04.Setup02.ps1`](./04.Setup02.ps1)

```powershell
iex (Invoke-RestMethod 'https://raw.githubusercontent.com/lettucebo/Ci.Environment/master/Environment/ENVIRONMENT-MONEY-INSTALL/04.Setup02.ps1')
```

## NVM for Windows and Node.js

Step 4 installs `AuthorSoftware.NVMWindows` and performs all NVM/Node mutations through the existing same-user, Medium-integrity gsudo bridge rather than from the elevated setup process. Untrusted or ambiguous NVM v1 roots are not automatically migrated.

On ARM64, Step 4 resolves and installs the exact LTS and Current versions. It rebuilds an x64 version with `--force` when necessary; global npm packages stored inside that old version directory are replaced. It then verifies that PATH resolves `node.exe` to the verified NVM v2 `.shim\node.exe` or its `.nodejs\node.exe` junction, that `process.version` exactly matches the selected version, and that `process.arch` is `"arm64"`; a mismatch fails verification. If Current installation fails, a verified LTS remains usable and the failure is reported.

## GPG signing key logon task

Step 4 registers the per-user `StartGpgAgentAtLogon` scheduled task for the next desktop sign-in. The task waits 30 seconds, then opens Gpg4win Pinentry and uses the configured signing key when the key is locked. The passphrase remains in `gpg-agent` for at most seven days, with external password caching disabled. Step 4 registers the task but never runs it during installation.

Inspect the task result with:

```powershell
Get-ScheduledTaskInfo -TaskName StartGpgAgentAtLogon
```

- `0`: the key was unlocked or already cached.
- `20`: Git/GPG policy validation failed.
- `21`: signing or Pinentry was cancelled or failed.

## WSL containers

On `MONEY-PC` and `MONEY-SLS2`, Step 4 creates SQL Server 2025 (`mssql2025`), Redis (`redis`), and PostgreSQL (`postgres`) with native wslc.

Containers belong to the same account's **standard-user session**. Elevated setup and `Scripts\Cleanup.ps1` use a publisher/version-verified, Administrators/SYSTEM-only temporary gsudo copy to launch at Medium integrity; trust or identity failures require manual action, never an administrator-session fallback. For daily commands, open a **non-elevated terminal**:

```powershell
wslc version
wslc container list --all --format json --no-trunc
wslc container logs postgres
wslc container stop postgres
wslc container start postgres
```

Ports explicitly bind all interfaces (`0.0.0.0:1433`, `0.0.0.0:6379`, and `0.0.0.0:5432`); access still depends on existing firewall and network rules. SQL Server uses `mssql2025-data:/var/opt/mssql`; PostgreSQL uses `postgres-data:/var/lib/postgresql` (the PostgreSQL 18+ parent directory); Redis has no additional volume. `CI_DEV_DB_PASSWORD` overrides the local-development password for newly created SQL Server and PostgreSQL containers. Reruns preserve compatible containers and data; conflicting settings require manual review, not replacement.

`--restart always` restores previously started containers when the **standard-user wslc session** next starts, including potentially manually stopped containers; it is not `unless-stopped`. No logon task is added, so Windows sign-in alone does not guarantee startup. Cleanup asks for confirmation and only runs `image prune --all --force`, preserving containers and volumes.

Existing Docker Desktop data is **not imported**. Setup never uninstalls Desktop or deletes its old data; the separately authorized cleanup on the current laptop is a one-time migration, not installer behavior. Native wslc is not a Docker API, Docker Compose, or Dev Containers compatibility layer. See [Microsoft's WSL containers documentation](https://learn.microsoft.com/windows/wsl/wsl-container).
