#!/usr/bin/env bash
#
# upgrade-ubuntu-lts.sh
# 2026-12-11
# Version: v1.0.0
#
# PURPOSE:
# Performs pre-flight safety checks, launches an isolated GNU screen session,
# runs an Ubuntu LTS-to-LTS release upgrade (non-interactively by default, or
# interactively on request), and verifies DKMS, dpkg, disabled repositories,
# and initramfs/netplan configuration before reboot.

set -euo pipefail

SCRIPT_NAME="upgrade-ubuntu-lts.sh"
SCRIPT_VERSION="v1.0.0"

LOG_DIR="/var/log/ubuntu-lts-upgrade"
STATE_DIR="/var/lib/ubuntu-lts-upgrade"
RUNTIME_DIR="/var/lib/ubuntu-lts-upgrade/runtime"
LOCK_FILE="/run/ubuntu-lts-upgrade.lock"
TEMP_APT_CONF="/etc/apt/apt.conf.d/99-temp-ubuntu-lts-upgrade"
DEFAULT_SESSION_NAME="ubuntu-lts-upgrade"

MIN_ROOT_MB=3072
MIN_BOOT_MB=300

PREFLIGHT_ONLY=0
INTERACTIVE_UPGRADE=0
DETACH=0
NO_SCREEN=0
SESSION_NAME="$DEFAULT_SESSION_NAME"
ASSUME_YES=0
SNAPSHOT_CONFIRMED=0
AUTO_REBOOT=0
SKIP_DEP_CHECK=0
ALLOW_HELD_PACKAGES=0
IN_SCREEN=0
LOG_FILE=""

FINAL_RC=1
ERROR_COUNT=0
WARN_COUNT=0
WORKER_ACTIVE=0

BLOCKERS=()
WARNINGS=()
INFO_NOTES=()
POST_WARNINGS=()
POST_ERRORS=()

COLOR_RED='\033[0;31m'
COLOR_GREEN='\033[0;32m'
COLOR_YELLOW='\033[0;33m'
COLOR_RESET='\033[0m'

if [[ ! -t 1 ]]; then
    COLOR_RED='' COLOR_GREEN='' COLOR_YELLOW='' COLOR_RESET=''
fi

now_stamp() {
    date '+%Y-%m-%d %H:%M:%S %Z'
}

_log_to_file() {
    [[ -n "${LOG_FILE:-}" ]] || return 0
    printf '%s %s\n' "$(now_stamp)" "$1" >> "$LOG_FILE" 2>/dev/null || true
}

log_info() {
    printf '%b[*]%b %s\n' "$COLOR_GREEN" "$COLOR_RESET" "$*"
    _log_to_file "[*] $*"
}

log_warn() {
    printf '%b[!]%b %s\n' "$COLOR_YELLOW" "$COLOR_RESET" "$*" >&2
    _log_to_file "[!] $*"
}

log_error() {
    printf '%b[x]%b %s\n' "$COLOR_RED" "$COLOR_RESET" "$*" >&2
    _log_to_file "[x] $*"
}

send_notification() {
    local subject="$1"
    local body="$2"
    command -v send-alert >/dev/null 2>&1 || return 0
    timeout 30 send-alert "$subject" "$body" >/dev/null 2>&1 || log_warn "send-alert failed (ignored)"
}

die() {
    log_error "$*"
    exit 1
}

usage() {
    cat <<EOF
$SCRIPT_NAME $SCRIPT_VERSION - Ubuntu LTS Release Upgrade Wrapper

Usage:
  sudo ./$SCRIPT_NAME [OPTIONS]

Options:
  --preflight-only       Run read-only pre-flight checks and exit without changes.
  --non-interactive      Use non-interactive do-release-upgrade mode (default).
  --interactive          Run do-release-upgrade interactively inside screen.
  --detach               Start the screen session in the background without attaching.
  --no-screen            Run in the current shell without spawning a screen session.
  --session-name NAME    Custom screen session name (default: $DEFAULT_SESSION_NAME).
  --yes                  Skip interactive confirmation prompts (requires --snapshot-confirmed).
  --snapshot-confirmed   Attest that a current VM snapshot or full backup exists.
  --auto-reboot          Schedule a reboot (+1 min) only if upgrade and DKMS pass cleanly.
  --min-root-mb N        Minimum free MB required on / (default: $MIN_ROOT_MB).
  --min-boot-mb N        Minimum free MB required on /boot (default: $MIN_BOOT_MB).
  --skip-dep-check       Do not auto-install missing screen or upgrader packages.
  --allow-held-packages  Treat apt-mark held packages as a warning instead of a blocker.
  -h, --help             Show this help text and exit.

Exit Codes:
  0  Clean success (or detached screen session started)
  1  Blocker or upgrade failure
  2  Invalid CLI usage
  3  Completed with warnings or reboot required before continuing
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --preflight-only)
                PREFLIGHT_ONLY=1
                shift
                ;;
            --non-interactive)
                INTERACTIVE_UPGRADE=0
                shift
                ;;
            --interactive)
                INTERACTIVE_UPGRADE=1
                shift
                ;;
            --detach)
                DETACH=1
                shift
                ;;
            --no-screen)
                NO_SCREEN=1
                shift
                ;;
            --session-name)
                [[ $# -ge 2 ]] || { echo "ERROR: --session-name requires a value" >&2; exit 2; }
                SESSION_NAME="$2"
                shift 2
                ;;
            --yes)
                ASSUME_YES=1
                shift
                ;;
            --snapshot-confirmed)
                SNAPSHOT_CONFIRMED=1
                shift
                ;;
            --auto-reboot)
                AUTO_REBOOT=1
                shift
                ;;
            --min-root-mb)
                [[ $# -ge 2 ]] || { echo "ERROR: --min-root-mb requires a value" >&2; exit 2; }
                MIN_ROOT_MB="$2"
                shift 2
                ;;
            --min-boot-mb)
                [[ $# -ge 2 ]] || { echo "ERROR: --min-boot-mb requires a value" >&2; exit 2; }
                MIN_BOOT_MB="$2"
                shift 2
                ;;
            --skip-dep-check)
                SKIP_DEP_CHECK=1
                shift
                ;;
            --allow-held-packages)
                ALLOW_HELD_PACKAGES=1
                shift
                ;;
            --in-screen)
                IN_SCREEN=1
                shift
                ;;
            --log-file)
                [[ $# -ge 2 ]] || { echo "ERROR: --log-file requires a value" >&2; exit 2; }
                LOG_FILE="$2"
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                usage >&2
                exit 2
                ;;
        esac
    done

    if [[ ! "$SESSION_NAME" =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "ERROR: Invalid --session-name '$SESSION_NAME' (allowed: A-Z, a-z, 0-9, ., _, -)" >&2
        exit 2
    fi
    if [[ ! "$MIN_ROOT_MB" =~ ^[0-9]+$ ]] || [[ ! "$MIN_BOOT_MB" =~ ^[0-9]+$ ]]; then
        echo "ERROR: --min-root-mb and --min-boot-mb must be non-negative integers" >&2
        exit 2
    fi
    if (( ASSUME_YES )) && (( ! PREFLIGHT_ONLY )) && (( ! SNAPSHOT_CONFIRMED )) && (( ! IN_SCREEN )); then
        echo "ERROR: --yes requires --snapshot-confirmed for unattended upgrades." >&2
        exit 2
    fi
}

require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        echo "ERROR: This script must be run as root (use sudo)." >&2
        exit 1
    fi
}

os_release_field() {
    local key="$1"
    awk -F= -v k="$key" '$1 == k { val=$2; gsub(/^"|"$/, "", val); print val; exit }' /etc/os-release 2>/dev/null || true
}

require_ubuntu() {
    [[ -f /etc/os-release ]] || die "/etc/os-release not found; cannot identify operating system."
    OS_ID="$(os_release_field ID)"
    OS_VERSION_ID="$(os_release_field VERSION_ID)"
    OS_CODENAME="$(os_release_field VERSION_CODENAME)"
    OS_PRETTY_NAME="$(os_release_field PRETTY_NAME)"
    if [[ "$OS_ID" != "ubuntu" ]]; then
        die "Unsupported OS '$OS_ID'. This script supports Ubuntu systems only."
    fi
}

init_dirs() {
    mkdir -p "$LOG_DIR" "$STATE_DIR"
    chmod 750 "$LOG_DIR"
    chmod 700 "$STATE_DIR"
    if getent group adm >/dev/null 2>&1; then
        chgrp adm "$LOG_DIR" 2>/dev/null || true
    fi

    if [[ -z "$LOG_FILE" ]]; then
        LOG_FILE="$LOG_DIR/upgrade-$(date '+%Y%m%d-%H%M%S').log"
    fi
    touch "$LOG_FILE"
    chmod 640 "$LOG_FILE"
    if getent group adm >/dev/null 2>&1; then
        chgrp adm "$LOG_FILE" 2>/dev/null || true
    fi
}

confirm_prompt() {
    local prompt="$1"
    local default="${2:-n}"
    local hint="y/N"
    local reply=""
    [[ "$default" == "y" ]] && hint="Y/n"
    read -r -p "$prompt [$hint] " reply
    reply="${reply:-$default}"
    [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

check_dependencies() {
    local -A cmd_pkg=(
        [do-release-upgrade]="ubuntu-release-upgrader-core"
    )
    if (( ! NO_SCREEN )) && (( ! PREFLIGHT_ONLY )) && (( ! IN_SCREEN )); then
        cmd_pkg[screen]="screen"
    fi

    for base_cmd in apt-get dpkg awk df stat systemctl; do
        command -v "$base_cmd" >/dev/null 2>&1 || die "Required system command missing: $base_cmd"
    done

    local missing_cmds=()
    local missing_pkgs=()
    local cmd
    for cmd in "${!cmd_pkg[@]}"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing_cmds+=("$cmd")
            missing_pkgs+=("${cmd_pkg[$cmd]}")
        fi
    done

    (( ${#missing_cmds[@]} == 0 )) && return 0

    if (( PREFLIGHT_ONLY )); then
        WARNINGS+=("Missing tool(s) for upgrade execution: ${missing_cmds[*]} (packages: ${missing_pkgs[*]}).")
        return 0
    fi

    if (( SKIP_DEP_CHECK )); then
        die "Missing required command(s): ${missing_cmds[*]} (packages: ${missing_pkgs[*]}). Install manually or omit --skip-dep-check."
    fi

    log_info "Installing missing prerequisite package(s): ${missing_pkgs[*]}"
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
    apt-get -o DPkg::Lock::Timeout=120 update -qq
    apt-get -o DPkg::Lock::Timeout=120 install -y "${missing_pkgs[@]}"

    local still_missing=()
    for cmd in "${missing_cmds[@]}"; do
        command -v "$cmd" >/dev/null 2>&1 || still_missing+=("$cmd")
    done
    if (( ${#still_missing[@]} )); then
        die "Package installation finished, but command(s) still missing: ${still_missing[*]}"
    fi
}

check_stale_grub_efi() {
    [[ -d /sys/firmware/efi ]] || return 0
    command -v debconf-show >/dev/null 2>&1 || return 0

    local pkg status install_devices esp_src dev trimmed
    local -a dev_list=()
    for pkg in grub-efi-amd64 grub-efi-arm64; do
        status="$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true)"
        [[ "$status" == *"installed"* || "$status" == *"half-configured"* || "$status" == *"unpacked"* ]] || continue

        install_devices="$(debconf-show "$pkg" 2>/dev/null | awk -F': ' '/grub-efi\/install_devices:/ {print $2; exit}' || true)"
        [[ -n "$install_devices" ]] || continue

        IFS=',' read -ra dev_list <<< "$install_devices"
        for dev in "${dev_list[@]}"; do
            trimmed="$(awk '{$1=$1; print}' <<< "$dev")"
            [[ "$trimmed" == /dev/* ]] || continue
            if [[ ! -e "$trimmed" ]]; then
                esp_src="$(findmnt -no SOURCE /boot/efi 2>/dev/null || echo 'unknown')"
                BLOCKERS+=("$pkg debconf key grub-efi/install_devices references missing path '$trimmed' (current /boot/efi is '$esp_src'). Fix before upgrading: inspect 'findmnt /boot/efi' and 'ls -l /dev/disk/by-id/', update debconf with 'echo \"$pkg grub-efi/install_devices multiselect <CURRENT_ESP_DEVICE>\" | sudo debconf-set-selections', then run 'sudo dpkg --configure -a'.")
            fi
        done
    done
}

run_preflight() {
    log_info "Running pre-flight checks on $(hostname) ($OS_PRETTY_NAME)..."

    if [[ ! "$OS_VERSION_ID" =~ ^[0-9]{2}\.04$ ]]; then
        BLOCKERS+=("Host OS '$OS_PRETTY_NAME' ($OS_VERSION_ID) is not an Ubuntu LTS release.")
    fi

    if [[ -f /etc/update-manager/release-upgrades ]]; then
        local prompt_val
        prompt_val="$(awk -F= '/^[[:space:]]*Prompt=/{gsub(/[[:space:]]/, "", $2); print tolower($2); exit}' /etc/update-manager/release-upgrades)"
        if [[ "$prompt_val" == "never" ]]; then
            BLOCKERS+=("/etc/update-manager/release-upgrades has Prompt=never. Set Prompt=lts before upgrading.")
        elif [[ "$prompt_val" != "lts" ]]; then
            WARNINGS+=("/etc/update-manager/release-upgrades has Prompt=${prompt_val:-unset}; Prompt=lts is recommended for LTS servers.")
        fi
    else
        WARNINGS+=("/etc/update-manager/release-upgrades not found.")
    fi

    if command -v do-release-upgrade >/dev/null 2>&1; then
        local check_out=""
        local check_rc=0
        check_out="$(timeout 120 do-release-upgrade -c 2>&1)" || check_rc=$?
        if (( check_rc != 0 )) || ! grep -qi 'New release' <<< "$check_out"; then
            BLOCKERS+=("do-release-upgrade -c did not report an available LTS upgrade (exit $check_rc). Output: ${check_out//$'\n'/ | }")
        else
            local target_line
            target_line="$(grep -i 'New release' <<< "$check_out" | head -n 1)"
            INFO_NOTES+=("Upgrade target detected: $target_line")
        fi
    fi

    if [[ -f /var/run/reboot-required ]]; then
        BLOCKERS+=("System has /var/run/reboot-required set. Reboot to finish current updates before upgrading.")
    fi

    local audit_out
    audit_out="$(dpkg --audit 2>&1 || true)"
    if [[ -n "$audit_out" ]]; then
        BLOCKERS+=("dpkg --audit reported broken or unconfigured packages. Run 'sudo dpkg --configure -a' first.")
    fi

    local root_avail_mb boot_avail_mb
    root_avail_mb="$(df -Pm / | awk 'NR==2 {print $4}')"
    if (( root_avail_mb < MIN_ROOT_MB )); then
        BLOCKERS+=("Insufficient free space on /: ${root_avail_mb} MB available, ${MIN_ROOT_MB} MB required.")
    else
        INFO_NOTES+=("Disk space /: ${root_avail_mb} MB free (minimum ${MIN_ROOT_MB} MB).")
    fi

    if [[ -d /boot ]]; then
        boot_avail_mb="$(df -Pm /boot | awk 'NR==2 {print $4}')"
        if (( boot_avail_mb < MIN_BOOT_MB )); then
            BLOCKERS+=("Insufficient free space on /boot: ${boot_avail_mb} MB available, ${MIN_BOOT_MB} MB required.")
        else
            INFO_NOTES+=("Disk space /boot: ${boot_avail_mb} MB free (minimum ${MIN_BOOT_MB} MB).")
        fi
    fi

    local cgroup_fs
    cgroup_fs="$(stat -fc %T /sys/fs/cgroup 2>/dev/null || echo unknown)"
    if [[ "$cgroup_fs" != "cgroup2fs" ]]; then
        BLOCKERS+=("Host is not running cgroup v2 (/sys/fs/cgroup is '$cgroup_fs'). Ubuntu 26.04 drops cgroup v1.")
    fi
    if grep -qw 'systemd.unified_cgroup_hierarchy=0' /proc/cmdline 2>/dev/null; then
        BLOCKERS+=("Kernel cmdline forces cgroup v1 (systemd.unified_cgroup_hierarchy=0). Remove it before upgrading.")
    fi

    check_stale_grub_efi

    local held_pkgs
    held_pkgs="$(apt-mark showhold 2>/dev/null || true)"
    if [[ -n "$held_pkgs" ]]; then
        if (( ALLOW_HELD_PACKAGES )); then
            WARNINGS+=("Held packages present (allowed via --allow-held-packages): ${held_pkgs//$'\n'/, }")
        else
            BLOCKERS+=("Held packages present: ${held_pkgs//$'\n'/, }. Unhold them or pass --allow-held-packages.")
        fi
    fi

    local host_name
    host_name="$(hostname)"
    if ! getent hosts "$host_name" >/dev/null 2>&1; then
        WARNINGS+=("Hostname '$host_name' failed to resolve via 'getent hosts'. Check /etc/hosts to prevent sudo/service warnings.")
    fi

    local -a third_party=()
    local f
    shopt -s nullglob
    for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        case "${f##*/}" in
            ubuntu.sources|ubuntu.sources.curtin.orig) ;;
            *) third_party+=("$f") ;;
        esac
    done
    shopt -u nullglob
    if (( ${#third_party[@]} )); then
        WARNINGS+=("Third-party APT sources detected (do-release-upgrade disables these during upgrade): ${third_party[*]}")
    fi

    local bpo_pkgs
    bpo_pkgs="$(dpkg-query -W -f='${Package}=${Version}\n' 2>/dev/null | grep '~bpo' || true)"
    if [[ -n "$bpo_pkgs" ]] && (( ! INTERACTIVE_UPGRADE )); then
        WARNINGS+=("Backport packages installed (${bpo_pkgs//$'\n'/, }). Non-interactive mode may abort on foreign-package [yN] prompts; use --interactive if halted.")
    fi

    local failed_units
    failed_units="$(systemctl --failed --no-legend --no-pager 2>/dev/null || true)"
    if [[ -n "$failed_units" ]]; then
        INFO_NOTES+=("Pre-existing failed systemd units (baseline): ${failed_units//$'\n'/ ; }")
    else
        INFO_NOTES+=("Pre-existing failed systemd units: none.")
    fi

    log_info "Pre-flight summary:"
    local item
    for item in "${INFO_NOTES[@]}"; do
        log_info "  INFO: $item"
    done
    for item in "${WARNINGS[@]}"; do
        log_warn "  WARN: $item"
    done
    for item in "${BLOCKERS[@]}"; do
        log_error "  BLOCKER: $item"
    done
}

screen_session_exists() {
    local target="$1"
    local found=""
    set +o pipefail
    found="$(screen -list 2>/dev/null | grep -E "[[:space:]][0-9]+\\.${target}([[:space:]]|$)" || true)"
    set -o pipefail
    [[ -n "$found" ]]
}

launch_in_screen() {
    if screen_session_exists "$SESSION_NAME"; then
        die "A screen session named '$SESSION_NAME' already exists. Attach with: sudo screen -r $SESSION_NAME"
    fi

    install -d -m 0700 "$RUNTIME_DIR"
    local staged_script="$RUNTIME_DIR/upgrade-ubuntu-lts.sh"
    install -m 0700 "$0" "$staged_script"

    local -a worker_args=(--in-screen --log-file "$LOG_FILE")
    (( INTERACTIVE_UPGRADE )) && worker_args+=(--interactive) || worker_args+=(--non-interactive)
    (( ASSUME_YES )) && worker_args+=(--yes)
    (( SNAPSHOT_CONFIRMED )) && worker_args+=(--snapshot-confirmed)
    (( AUTO_REBOOT )) && worker_args+=(--auto-reboot)
    (( SKIP_DEP_CHECK )) && worker_args+=(--skip-dep-check)
    (( ALLOW_HELD_PACKAGES )) && worker_args+=(--allow-held-packages)
    worker_args+=(--min-root-mb "$MIN_ROOT_MB" --min-boot-mb "$MIN_BOOT_MB")

    local launcher="$RUNTIME_DIR/run-in-screen.sh"
    {
        printf '#!/usr/bin/env bash\n'
        printf '%q' "$staged_script"
        local arg
        for arg in "${worker_args[@]}"; do
            printf ' %q' "$arg"
        done
        printf '\n'
    } > "$launcher"
    chmod 0700 "$launcher"

    rm -f "$STATE_DIR/last-rc"
    log_info "Starting screen session '$SESSION_NAME' (log: $LOG_FILE)..."
    screen -dmS "$SESSION_NAME" "$launcher"

    if (( DETACH )) || [[ ! -t 0 || ! -t 1 ]]; then
        log_info "Screen session '$SESSION_NAME' is running in detached mode."
        log_info "  Reattach: sudo screen -r $SESSION_NAME"
        log_info "  Watch log: sudo tail -f $LOG_FILE"
        exit 0
    fi

    log_info "Attaching to screen session '$SESSION_NAME' (press Ctrl+A then D to detach safely)..."
    screen -r "$SESSION_NAME" || true

    if screen_session_exists "$SESSION_NAME"; then
        log_info "Detached from active screen session '$SESSION_NAME'."
        log_info "  Reattach: sudo screen -r $SESSION_NAME"
        log_info "  Watch log: sudo tail -f $LOG_FILE"
        exit 0
    fi

    if [[ -f "$STATE_DIR/last-rc" ]]; then
        local rc
        rc="$(cat "$STATE_DIR/last-rc" 2>/dev/null || echo 1)"
        exit "$rc"
    fi
    exit 1
}

newest_installed_kernel() {
    local k=""
    set +o pipefail
    k="$(find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' 2>/dev/null \
        | sed 's/^vmlinuz-//' | grep -v -e rescue -e '\.old$' | sort -V | tail -n 1 || true)"
    set -o pipefail
    printf '%s' "$k"
}

dkms_check() {
    command -v dkms >/dev/null 2>&1 || return 0
    local kernel modules mod missing=()
    kernel="$(newest_installed_kernel)"
    if [[ -z "$kernel" ]]; then
        POST_ERRORS+=("Could not determine newest installed kernel in /boot for DKMS check.")
        return 1
    fi
    modules="$(timeout 60 dkms status 2>/dev/null | sed -E 's/^([^/,]+).*/\1/' | sort -u || true)"
    for mod in $modules; do
        if ! timeout 60 dkms status -m "$mod" -k "$kernel" 2>/dev/null | grep -q ': installed'; then
            missing+=("$mod")
        fi
    done
    if (( ${#missing[@]} )); then
        POST_ERRORS+=("DKMS module(s) not installed for kernel $kernel: ${missing[*]}. Rebooting now would boot without them.")
        return 1
    fi
    return 0
}

cleanup_worker() {
    local rc=$?
    rm -f "$TEMP_APT_CONF" 2>/dev/null || true
    if (( WORKER_ACTIVE )); then
        printf '%s\n' "${FINAL_RC:-$rc}" > "$STATE_DIR/last-rc" 2>/dev/null || true
    fi
}

on_err() {
    local line="$1"
    local cmd="${BASH_COMMAND:-unknown}"
    FINAL_RC=1
    log_error "Upgrade failed at line $line (command: $cmd). Review log: $LOG_FILE"
    send_notification "Ubuntu LTS Upgrade Failed: $(hostname)" \
        "Upgrade failed on $(hostname) at $(now_stamp) (line $line: $cmd). Check $LOG_FILE for details."
    exit 1
}

run_worker() {
    WORKER_ACTIVE=1
    trap cleanup_worker EXIT
    trap 'on_err "$LINENO"' ERR

    exec 9>"$LOCK_FILE"
    flock -n 9 || die "Another upgrade process already holds $LOCK_FILE."

    if (( ! INTERACTIVE_UPGRADE )); then
        exec > >(tee -a "$LOG_FILE") 2>&1
    fi

    log_info "Starting Ubuntu LTS upgrade worker ($SCRIPT_VERSION) on $(hostname) at $(now_stamp)."
    log_info "Mode: $( (( INTERACTIVE_UPGRADE )) && echo 'interactive' || echo 'non-interactive' ), log: $LOG_FILE"

    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
    log_info "Step 1/4: Updating current Ubuntu packages..."
    apt-get -o DPkg::Lock::Timeout=300 update -q
    apt-get -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold full-upgrade -y

    if [[ -f /var/run/reboot-required ]]; then
        trap - ERR
        FINAL_RC=3
        log_warn "Current release updates require a reboot before running do-release-upgrade."
        log_warn "Reboot this server ('sudo reboot'), then re-run Ubuntu-LTS-Upgrade."
        send_notification "Ubuntu LTS Upgrade Paused (Reboot Required): $(hostname)" \
            "Pre-upgrade patching installed updates requiring a reboot on $(hostname). Reboot and re-run Ubuntu-LTS-Upgrade."
        exit 3
    fi

    log_info "Step 2/4: Running do-release-upgrade..."
    if (( INTERACTIVE_UPGRADE )); then
        unset DEBIAN_FRONTEND NEEDRESTART_MODE || true
        if command -v script >/dev/null 2>&1; then
            script -q -f -a "$LOG_FILE" -c "do-release-upgrade"
        else
            do-release-upgrade
        fi
    else
        cat > "$TEMP_APT_CONF" <<'EOF'
DPkg::Options {
    "--force-confdef";
    "--force-confold";
};
EOF
        DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a \
            do-release-upgrade -f DistUpgradeViewNonInteractive
        rm -f "$TEMP_APT_CONF"
    fi

    log_info "Step 3/4: Checking dpkg state..."
    local audit_after
    audit_after="$(dpkg --audit 2>&1 || true)"
    if [[ -n "$audit_after" ]]; then
        trap - ERR
        FINAL_RC=1
        log_error "dpkg --audit reported unconfigured packages after upgrade:"
        log_error "$audit_after"
        send_notification "Ubuntu LTS Upgrade Needs Attention (dpkg): $(hostname)" \
            "Upgrade finished with unconfigured packages on $(hostname). Do not reboot until resolved. Log: $LOG_FILE"
        exit 1
    fi

    log_info "Step 4/4: Running post-upgrade pre-reboot checks..."
    local new_pretty new_kernel
    new_pretty="$(os_release_field PRETTY_NAME)"
    new_kernel="$(newest_installed_kernel)"
    log_info "  Target OS: $new_pretty"
    log_info "  Newest kernel in /boot: ${new_kernel:-unknown}"

    dkms_check || (( ERROR_COUNT++ )) || true

    local -a disabled_repos=()
    local rf
    shopt -s nullglob
    for rf in /etc/apt/sources.list.d/*.disabled /etc/apt/sources.list.d/*.distUpgrade; do
        disabled_repos+=("$rf")
    done
    shopt -u nullglob
    if (( ${#disabled_repos[@]} )); then
        POST_WARNINGS+=("Disabled/migrated repo files to review after reboot: ${disabled_repos[*]}")
    fi

    local dpkg_dists
    dpkg_dists="$(find /etc -maxdepth 5 \( -name '*.dpkg-dist' -o -name '*.dpkg-new' \) -mmin -180 2>/dev/null | sort || true)"
    if [[ -n "$dpkg_dists" ]]; then
        POST_WARNINGS+=("New maintainer config files (*.dpkg-dist / *.dpkg-new) to review: ${dpkg_dists//$'\n'/, }")
    fi

    if command -v dracut >/dev/null 2>&1 && grep -rqE 'renderer:[[:space:]]*NetworkManager' /etc/netplan/ 2>/dev/null; then
        if [[ ! -f /etc/dracut.conf.d/10-no-network.conf ]]; then
            POST_WARNINGS+=("dracut + NetworkManager netplan detected without /etc/dracut.conf.d/10-no-network.conf. If this host uses static IPs, copy /usr/lib/dracut/dracut.conf.d/no-network/10-no-network.conf to /etc/dracut.conf.d/10-no-network.conf and run 'sudo update-initramfs -u' before rebooting.")
        fi
    fi

    local summary_file="$STATE_DIR/last-summary.txt"
    {
        echo "Timestamp: $(now_stamp)"
        echo "Host: $(hostname)"
        echo "OS: $new_pretty"
        echo "Newest Kernel: ${new_kernel:-unknown}"
        echo "Log File: $LOG_FILE"
        for e in "${POST_ERRORS[@]}"; do echo "ERROR: $e"; done
        for w in "${POST_WARNINGS[@]}"; do echo "WARN: $w"; done
    } > "$summary_file"

    local item
    for item in "${POST_WARNINGS[@]}"; do
        (( WARN_COUNT++ )) || true
        log_warn "  $item"
    done
    for item in "${POST_ERRORS[@]}"; do
        log_error "  $item"
    done

    trap - ERR
    if (( ERROR_COUNT > 0 )); then
        FINAL_RC=1
        log_error "Post-upgrade errors detected; automatic reboot is blocked. Review $LOG_FILE before rebooting."
        send_notification "Ubuntu LTS Upgrade Errors (Do Not Reboot): $(hostname)" \
            "Upgrade completed with $ERROR_COUNT error(s) on $(hostname). See $summary_file and $LOG_FILE."
        exit 1
    fi

    if (( WARN_COUNT > 0 )); then
        FINAL_RC=3
        send_notification "Ubuntu LTS Upgrade Completed With Warnings: $(hostname)" \
            "Upgraded $(hostname) to $new_pretty (kernel ${new_kernel:-unknown}) with $WARN_COUNT review item(s). See $summary_file."
    else
        FINAL_RC=0
        send_notification "Ubuntu LTS Upgrade Completed: $(hostname)" \
            "Upgraded $(hostname) to $new_pretty (kernel ${new_kernel:-unknown}). Ready for reboot."
    fi

    if (( AUTO_REBOOT )); then
        log_info "Scheduling reboot in 1 minute (--auto-reboot enabled)..."
        shutdown -r +1 "Ubuntu LTS upgrade complete; rebooting in 1 minute"
    else
        log_info "Upgrade finished. Review items above, then run 'sudo reboot' when ready."
    fi
    exit "$FINAL_RC"
}

main() {
    parse_args "$@"
    require_root
    require_ubuntu
    init_dirs
    check_dependencies

    if (( IN_SCREEN )) || (( NO_SCREEN )) || [[ -n "${STY:-}" ]]; then
        if (( ! IN_SCREEN )); then
            run_preflight
            if (( PREFLIGHT_ONLY )); then
                (( ${#BLOCKERS[@]} > 0 )) && exit 1
                (( ${#WARNINGS[@]} > 0 )) && exit 3
                exit 0
            fi
            (( ${#BLOCKERS[@]} > 0 )) && die "Pre-flight checks failed with ${#BLOCKERS[@]} blocker(s). Resolve them before upgrading."

            if (( ! ASSUME_YES )); then
                if (( ! SNAPSHOT_CONFIRMED )); then
                    confirm_prompt "Confirm you have a current snapshot or backup and console access?" "n" \
                        || die "Aborted: snapshot/backup confirmation required."
                fi
                confirm_prompt "Start Ubuntu LTS upgrade directly in this shell now?" "n" \
                    || die "Aborted by user."
            fi
        fi
        run_worker
    else
        run_preflight
        if (( PREFLIGHT_ONLY )); then
            (( ${#BLOCKERS[@]} > 0 )) && exit 1
            (( ${#WARNINGS[@]} > 0 )) && exit 3
            exit 0
        fi
        (( ${#BLOCKERS[@]} > 0 )) && die "Pre-flight checks failed with ${#BLOCKERS[@]} blocker(s). Resolve them before upgrading."

        if (( ! ASSUME_YES )); then
            if (( ! SNAPSHOT_CONFIRMED )); then
                confirm_prompt "Confirm you have a current snapshot or backup and console access?" "n" \
                    || die "Aborted: snapshot/backup confirmation required."
            fi
            confirm_prompt "Start Ubuntu LTS upgrade in GNU screen session '$SESSION_NAME'?" "y" \
                || die "Aborted by user."
        fi
        launch_in_screen
    fi
}

main "$@"
