README.md v1.0.0 (Last Rev: 2026-12-11)

# Ubuntu-LTS-Upgrade

## Overview

Wrapper around `do-release-upgrade` that runs pre-flight safety checks,
isolates the upgrade inside a GNU `screen` session, handles non-interactive
package and config-file prompts safely, and verifies system health before
rebooting. Designed for moving Ubuntu LTS servers (for example, Ubuntu 24.04
LTS to Ubuntu 26.04 LTS) without losing progress if an SSH connection drops.

- **One-pass pre-flight gate:** verifies root privileges, Ubuntu LTS source
  release, `Prompt=lts`, available target release (`do-release-upgrade -c`),
  pending reboot state, `dpkg --audit`, free space on `/` and `/boot`,
  `cgroup v2` readiness, stale UEFI `grub-efi/install_devices` paths, held
  packages, local hostname resolution, third-party APT sources, and
  backport (`~bpo`) packages.
- **Automatic `screen` isolation:** stages a persistent runtime copy under
  `/var/lib/ubuntu-lts-upgrade/runtime/`, launches a named `screen` session
  (`ubuntu-lts-upgrade` by default), and attaches or detaches cleanly.
- **Non-interactive by default:** runs `do-release-upgrade` with
  `DEBIAN_FRONTEND=noninteractive` and `-f DistUpgradeViewNonInteractive`,
  paired with a temporary `dpkg` drop-in (`--force-confdef` and
  `--force-confold`) so modified `/etc` configs are preserved while new
  maintainer files are written beside them as `*.dpkg-dist`. Pass
  `--interactive` for hosts with complex stacks or foreign/backport
  packages.
- **Pre-reboot verification and alerting:** checks `dpkg --audit`, verifies
  all DKMS modules built for the new kernel, inventories disabled
  repositories and `*.dpkg-dist` files, flags the Ubuntu 26.04 `dracut` +
  NetworkManager static-IP issue when applicable, and sends a summary via
  `send-alert` (`Linux/Notifications`) if installed.

## Files

- `bootstrap.sh` - one-line remote launcher: installs `curl` or `tar` if
  missing, downloads a repository snapshot to a temporary directory, and
  forwards all arguments to `upgrade-ubuntu-lts.sh`.
- `upgrade-ubuntu-lts.sh` - self-contained pre-flight, `screen` launcher,
  upgrade worker, and post-upgrade verification script.

### Options

| Option | Purpose |
| --- | --- |
| `--preflight-only` | Run read-only pre-flight checks and exit without changing the system. |
| `--non-interactive` | Use `DistUpgradeViewNonInteractive` and keep local config files (default). |
| `--interactive` | Run interactive `do-release-upgrade` inside `screen`. |
| `--detach` | Start the `screen` session in the background and print reattach commands. |
| `--no-screen` | Run directly in the current shell without spawning `screen`. |
| `--session-name NAME` | Override the `screen` session name (default: `ubuntu-lts-upgrade`). |
| `--yes` | Skip confirmation prompts (requires `--snapshot-confirmed`). |
| `--snapshot-confirmed` | Attest that a current VM snapshot or full backup exists. |
| `--auto-reboot` | Schedule a reboot (+1 minute) only when upgrade and DKMS checks pass cleanly. |
| `--min-root-mb N` | Minimum free MB required on `/` (default: `3072`). |
| `--min-boot-mb N` | Minimum free MB required on `/boot` (default: `300`). |
| `--skip-dep-check` | Do not auto-install missing `screen` or `ubuntu-release-upgrader-core`. |
| `--allow-held-packages` | Downgrade held packages from a blocker to a warning. |

### Exit Codes

| Code | Meaning |
| --- | --- |
| `0` | Clean success, or detached `screen` session started successfully. |
| `1` | Pre-flight blocker, upgrade error, `dpkg` error, or DKMS build failure. |
| `2` | Invalid CLI arguments or `--yes` passed without `--snapshot-confirmed`. |
| `3` | Completed with post-upgrade review warnings, or pre-upgrade `apt full-upgrade` requires a reboot before `do-release-upgrade` can run. |

## Quick Start

Always take a VM snapshot or full backup and confirm console access before
starting a major release upgrade.

**1. Read-only pre-flight check (recommended first):**

```bash
curl -fsSL https://raw.githubusercontent.com/MVTS-Corp/Scripts/main/Linux/Ubuntu-LTS-Upgrade/bootstrap.sh | sudo bash -s -- --preflight-only
```

**2. Interactive launch (prompts for snapshot confirmation, attaches to `screen`):**

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/MVTS-Corp/Scripts/main/Linux/Ubuntu-LTS-Upgrade/bootstrap.sh)"
```

**3. Interactive `do-release-upgrade` inside `screen` (best for hosts with complex stacks or backports):**

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/MVTS-Corp/Scripts/main/Linux/Ubuntu-LTS-Upgrade/bootstrap.sh)" bootstrap --interactive
```

**4. Unattended detached launch (starts `screen` in the background):**

```bash
curl -fsSL https://raw.githubusercontent.com/MVTS-Corp/Scripts/main/Linux/Ubuntu-LTS-Upgrade/bootstrap.sh | sudo bash -s -- --yes --snapshot-confirmed --detach
```

**Manual clone:**

```bash
git clone https://github.com/MVTS-Corp/Scripts.git
cd Scripts/Linux/Ubuntu-LTS-Upgrade
sudo ./upgrade-ubuntu-lts.sh --preflight-only
sudo ./upgrade-ubuntu-lts.sh
```

## After Install Configuration

This tool does not install a persistent service or cron job. After the
upgrade worker completes, perform these steps before and after rebooting:

1. **Review the pre-reboot summary** at
   `/var/lib/ubuntu-lts-upgrade/last-summary.txt` and the full log under
   `/var/log/ubuntu-lts-upgrade/`.
2. **Check `dracut` + NetworkManager (Ubuntu 26.04):** if the summary warns
   that `/etc/netplan/` uses `renderer: NetworkManager` without
   `/etc/dracut.conf.d/10-no-network.conf`, copy Ubuntu's no-network
   dracut profile before rebooting so early-boot DHCP does not override a
   static IP:
   ```bash
   sudo cp /usr/lib/dracut/dracut.conf.d/no-network/10-no-network.conf /etc/dracut.conf.d/10-no-network.conf
   sudo update-initramfs -u
   ```
3. **Reboot** when ready (unless `--auto-reboot` scheduled it):
   ```bash
   sudo reboot
   ```
4. **Verify OS, kernel, and services after reboot:**
   ```bash
   lsb_release -a
   uname -a
   systemctl --failed --no-pager
   ```
5. **Review disabled third-party APT repositories:** `do-release-upgrade`
   renames or comments out external repo files under `/etc/apt/sources.list.d/`
   (`*.disabled` or `*.distUpgrade`). Migrate supported repos to DEB822
   `.sources` files pointing at the new release codename, then run
   `sudo apt update`.
6. **Review `*.dpkg-dist` / `*.dpkg-new` files** listed in the summary and
   merge any upstream configuration changes you want to adopt.

### Tested Versus Assumed

- **Tested (2026-12-11):** Syntax validation (`bash -n`) and static analysis
  for `bootstrap.sh` and `upgrade-ubuntu-lts.sh` (when run with `bash` on
  the authoring workstation), plus validation of the GRUB EFI `debconf`
  mismatch and `do-release-upgrade` behavior observed on live Ubuntu 24.04
  to 26.04 upgrades.
- **Assumed (pending live end-to-end run):** Full unattended execution of
  `bootstrap.sh` -> `screen` -> `do-release-upgrade` -> `dkms_check` on a
  live Ubuntu 24.04 LTS VM. Run `--preflight-only` first and test on a
  snapshotted non-critical host before broader rollout.

## Troubleshooting

- **Pre-flight blocks on `grub-efi/install_devices` (or `grub-efi-amd64-signed` fails with exit status 32):**
  On cloned VMs or hosts whose virtual disk ID changed, `debconf` may still
  store an obsolete `/dev/disk/by-id/...-part1` path, causing `mount: /var/lib/grub/esp`
  to fail. Find the active EFI partition and current `by-id` link, update
  `debconf`, and finish configuration:
  ```bash
  findmnt /boot/efi
  ls -l /dev/disk/by-id/
  echo "grub-efi-amd64 grub-efi/install_devices multiselect <CURRENT_ESP_DEVICE>" | sudo debconf-set-selections
  sudo dpkg --configure -a
  ```
- **Non-interactive upgrade aborts on `Foreign Packages Installed` (`[yN]` prompt):**
  `DistUpgradeViewNonInteractive` takes the safe default on `[yN]` prompts,
  which can abort when backport (`~bpo`) or third-party packages are present.
  Re-run with `--interactive` so you can confirm the prompt inside `screen`.
- **Reattaching or inspecting a running `screen` session:**
  ```bash
  sudo screen -list
  sudo screen -r ubuntu-lts-upgrade
  sudo tail -f /var/log/ubuntu-lts-upgrade/upgrade-*.log
  ```
  Detach safely without stopping the upgrade by pressing `Ctrl+A` followed by `D`.
- **Logs and state files:**
  - `/var/log/ubuntu-lts-upgrade/upgrade-<timestamp>.log` - full run output
    (mode `640`, readable by `root` and `adm`).
  - `/var/lib/ubuntu-lts-upgrade/last-summary.txt` - post-upgrade summary.
  - `/var/lib/ubuntu-lts-upgrade/last-rc` - exit code recorded by the
    `screen` worker.
