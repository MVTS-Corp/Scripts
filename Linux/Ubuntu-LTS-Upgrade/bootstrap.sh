#!/usr/bin/env bash
#
# bootstrap.sh
# 2026-12-13
# Version: v1.0.1
#
# CHANGELOG:
#   v1.0.1 - Recover a flag-shaped $0 when invoked via `bash -c "..." --flag`
#            without a placeholder word before the flags, so options such as
#            --interactive or --preflight-only are not silently dropped.
#   v1.0.0 - Initial release.
#
# PURPOSE:
# One-line remote launcher for Ubuntu-LTS-Upgrade. Downloads a snapshot of the
# Scripts repository to a temporary directory and hands off to
# upgrade-ubuntu-lts.sh so an Ubuntu LTS upgrade can be run with a single curl
# command instead of a manual clone and cd sequence. Any arguments given to
# this script are passed straight through to upgrade-ubuntu-lts.sh.
#
# Usage (interactive - prompts to confirm backups and starts inside screen):
#   sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/MVTS-Corp/Scripts/main/Linux/Ubuntu-LTS-Upgrade/bootstrap.sh)"
#   sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/MVTS-Corp/Scripts/main/Linux/Ubuntu-LTS-Upgrade/bootstrap.sh)" bootstrap --interactive
#
# Usage (read-only preflight check):
#   curl -fsSL https://raw.githubusercontent.com/MVTS-Corp/Scripts/main/Linux/Ubuntu-LTS-Upgrade/bootstrap.sh | sudo bash -s -- --preflight-only
#
# Usage (unattended / detached inside screen):
#   curl -fsSL https://raw.githubusercontent.com/MVTS-Corp/Scripts/main/Linux/Ubuntu-LTS-Upgrade/bootstrap.sh | sudo bash -s -- --yes --snapshot-confirmed --detach

set -euo pipefail

# `bash -c "..." --flag` assigns the first word after the script to $0
# rather than $1, silently dropping it from "$@". Recover a flag-shaped $0
# (ignoring a bare "--" placeholder and login-shell names like "-bash") so
# flags like --interactive or --preflight-only are never silently lost.
upgrade_args=("$@")
if [[ "$0" == --?* || "$0" == "-h" ]]; then
    echo "Note: bash -c consumed '$0' as \$0 (missing placeholder word before flags); forwarding it to upgrade-ubuntu-lts.sh." >&2
    upgrade_args=("$0" "${upgrade_args[@]}")
fi

REPO_TARBALL_URL="https://github.com/MVTS-Corp/Scripts/archive/refs/heads/main.tar.gz"
INSTALL_SUBPATH="Linux/Ubuntu-LTS-Upgrade"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "This launcher must be run as root (try: sudo bash -c \"\$(curl -fsSL ...)\")" >&2
    exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
    echo "ERROR: apt-get was not found. Ubuntu-LTS-Upgrade supports Ubuntu systems only." >&2
    exit 1
fi

needs_tty=1
for arg in ${upgrade_args[@]+"${upgrade_args[@]}"}; do
    case "$arg" in
        --yes|--preflight-only|--help|-h)
            needs_tty=0
            ;;
    esac
done

if (( needs_tty )) && [[ ! -e /dev/tty ]]; then
    echo "No controlling terminal (/dev/tty) available for interactive confirmation." >&2
    echo "Run from an interactive shell, pass --preflight-only, or pass --yes --snapshot-confirmed." >&2
    exit 1
fi

# Minimal images may lack curl or tar; install missing prerequisites in one pass.
missing_pkgs=()
command -v curl >/dev/null 2>&1 || missing_pkgs+=(curl)
command -v tar >/dev/null 2>&1 || missing_pkgs+=(tar)
if (( ${#missing_pkgs[@]} )); then
    echo "Installing missing prerequisites: ${missing_pkgs[*]}..."
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
    apt-get update -qq
    apt-get install -y ca-certificates "${missing_pkgs[@]}"
fi

for cmd in curl tar mktemp; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "Required command not found after install: $cmd" >&2; exit 1; }
done

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Downloading Ubuntu-LTS-Upgrade (from MVTS-Corp/Scripts)..."
timeout 120 curl --connect-timeout 10 --max-time 90 -fsSL "$REPO_TARBALL_URL" | tar -xz -C "$TMP_DIR" --strip-components=1

INSTALL_DIR_SRC="$TMP_DIR/$INSTALL_SUBPATH"
if [[ ! -f "$INSTALL_DIR_SRC/upgrade-ubuntu-lts.sh" ]]; then
    echo "ERROR: expected $INSTALL_SUBPATH/upgrade-ubuntu-lts.sh in the downloaded snapshot, but it was not found." >&2
    echo "Check https://github.com/MVTS-Corp/Scripts for repository layout changes." >&2
    exit 1
fi

chmod +x "$INSTALL_DIR_SRC/upgrade-ubuntu-lts.sh"
# Do not exec: replacing the process skips the EXIT trap and leaks TMP_DIR.
if [[ -r /dev/tty ]]; then
    "$INSTALL_DIR_SRC/upgrade-ubuntu-lts.sh" ${upgrade_args[@]+"${upgrade_args[@]}"} < /dev/tty
else
    "$INSTALL_DIR_SRC/upgrade-ubuntu-lts.sh" ${upgrade_args[@]+"${upgrade_args[@]}"}
fi
