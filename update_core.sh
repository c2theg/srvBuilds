#!/bin/bash
set -Eeuo pipefail
trap 'rc=$?; echo "[$(date "+%Y-%m-%d %H:%M:%S")] ERROR: ${BASH_SOURCE[0]##*/} line $LINENO: \"$BASH_COMMAND\" failed (exit $rc)." >&2' ERR

if [ "$EUID" -ne 0 ]; then
    echo "This script must be run as root: sudo $0"
    exit 1
fi

# cron has no terminal (TERM unset): a bare 'clear' fails there
[ -t 1 ] && clear
SCRIPT=$(readlink -f "$0")
SCRIPTPATH=$(dirname "$SCRIPT")
cd "$SCRIPTPATH"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

echo "Running update_core.sh at $(date)
Current working dir: $SCRIPTPATH
 _____             _         _    _          _
|     |___ ___ ___| |_ ___ _| |  | |_ _ _   |_|
|   --|  _| -_| .'|  _| -_| . |  | . | | |   _
|_____|_| |___|__,|_| |___|___|  |___|_  |  |_|
                                     |___|

 _____ _       _     _           _              _____    __    _____
|     | |_ ___|_|___| |_ ___ ___| |_ ___ ___   |     |__|  |  |   __|___ ___ _ _
|   --|   |  _| |_ -|  _| . | . |   | -_|  _|  | | | |  |  |  |  |  |  _| .'| | |
|_____|_|_|_| |_|___|_| |___|  _|_|_|___|_|    |_|_|_|_____|  |_____|_| |__,|_  |
                            |_|                                             |___|


Version:  1.9.0
Last Updated:  12/08/2026
Updated by:  Antigravity (Gemini)
    Fixed cp same-file crash when run from /root, atomic staged downloads with
    bash -n validation (never deletes existing scripts before new ones succeed),
    safe atomic sync of /home/ubuntu/update_core.sh (preserving ubuntu ownership),
    cron-installed guard + Saturday 02:00 fallback schedule with cron restart,
    curl retry/presence check, and ERR/EXIT cleanup traps.
"

BASE_URL="https://raw.githubusercontent.com/c2theg/srvBuilds/master"

# Canonical list of managed scripts — used for download, validation, and install
SCRIPTS=(
    update_core.sh
    update_ubuntu14.04.sh
    sys_cleanup.sh
    sys_restart.sh
    install_common.sh
    install_clamav.sh
)

STAGE_DIR=""
cleanup() {
    [ -n "${STAGE_DIR:-}" ] && [ -d "$STAGE_DIR" ] && rm -rf -- "$STAGE_DIR"
}
trap cleanup EXIT

if ! command -v curl >/dev/null 2>&1; then
    log "ERROR: curl is required but not installed (apt-get install -y curl)."
    exit 1
fi

fetch_and_validate() {
    local url="$1" out="$2"
    log "  Fetching $(basename "$out")..."
    # time limits + retries: a brief hiccup retries; a stalled download won't hang cron
    curl -4 -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 300 -o "$out" "$url"
    bash -n "$out"
    chmod u+x "$out"
}

# Atomically install <src> to <dst> (safe even when <dst> is the running script:
# mv replaces the directory entry without corrupting bash's open inode).
atomic_install() {
    local src="$1" dst="$2" owner="${3:-}"
    local tmp="${dst}.new.$$"
    cp -f -- "$src" "$tmp"
    chmod u+x "$tmp"
    [ -n "$owner" ] && chown "$owner" "$tmp" 2>/dev/null || true
    mv -f -- "$tmp" "$dst"
}

add_cron() {
    (crontab -u root -l 2>/dev/null || true; echo "$1") | crontab -u root -
}

#--------------------------------------------------------------------------------------------
log "Checking Internet status..."

if ! curl -4 -fs --max-time 10 -o /dev/null https://github.com; then
    log "ERROR: Not connected to the Internet. Fix that first and try again."
    exit 1
fi
log "Connected!"

# Stage and syntax-check all downloads BEFORE touching existing scripts so a
# mid-download failure can never leave /root or $SCRIPTPATH missing scripts.
STAGE_DIR="$(mktemp -d /tmp/update_core.XXXXXX)"
log "Downloading and validating latest versions..."
for s in "${SCRIPTS[@]}"; do
    fetch_and_validate "$BASE_URL/$s" "$STAGE_DIR/$s"
done

# Remove legacy/stale files from current directory (never touching managed scripts before replacement)
log "Removing legacy stale files..."
rm -f sys_restart.* install_monitoring.* \
      update_blocklists_local_servers.* update_time.sh \
      update_kernel_u20-lt.sh ./*.sh.1 2>/dev/null || true

# Atomically install to /root (for crontab use) and to $SCRIPTPATH (if different from /root)
for s in "${SCRIPTS[@]}"; do
    atomic_install "$STAGE_DIR/$s" "/root/$s"
    if [ "$SCRIPTPATH" != "/root" ]; then
        atomic_install "$STAGE_DIR/$s" "$SCRIPTPATH/$s"
    fi
done

# Sync subset to /home/ubuntu if the directory exists (preserving ownership if user ubuntu exists)
if [ -d "/home/ubuntu" ]; then
    ubuntu_owner=""
    id -u ubuntu >/dev/null 2>&1 && ubuntu_owner="ubuntu:ubuntu"
    log "Syncing managed scripts to /home/ubuntu..."
    atomic_install "/root/update_core.sh"        "/home/ubuntu/update_core.sh"        "$ubuntu_owner"
    atomic_install "/root/sys_cleanup.sh"        "/home/ubuntu/sys_cleanup.sh"        "$ubuntu_owner"
    atomic_install "/root/update_ubuntu14.04.sh" "/home/ubuntu/update_ubuntu14.04.sh" "$ubuntu_owner"
fi

log "Running system update..."
bash /root/update_ubuntu14.04.sh

# --- Crontab setup (fallback if update_ubuntu14.04.sh didn't configure it) ---
if command -v crontab >/dev/null 2>&1; then
    cron_changed=0
    if ! crontab -u root -l 2>/dev/null | grep -q "update_core.sh"; then
        log "Adding update_core.sh to crontab (Saturdays 02:00 + @reboot)."
        add_cron "0 2 * * 6  timeout -k 300 8h /bin/bash /root/update_core.sh >> /var/log/update_core.log 2>&1"
        add_cron "@reboot    sleep 120 && timeout -k 300 8h /bin/bash /root/update_core.sh >> /var/log/update_core.log 2>&1"
        cron_changed=1
    else
        log "update_core.sh already in crontab. Skipping."
    fi

    if ! crontab -u root -l 2>/dev/null | grep -q "sys_cleanup.sh"; then
        add_cron "50 4 * * 7 /root/sys_cleanup.sh >> /var/log/sys_cleanup.log 2>&1"
        cron_changed=1
    fi

    if ! crontab -u root -l 2>/dev/null | grep -q "sys_restart.sh"; then
        add_cron "13 3 7 * * /root/sys_restart.sh >> /var/log/sys_restart.log 2>&1"
        cron_changed=1
    fi

    if [ "$cron_changed" -eq 1 ]; then
        systemctl enable cron >/dev/null 2>&1 || true
        systemctl restart cron >/dev/null 2>&1 || service cron restart >/dev/null 2>&1 || true
        log "Cron restarted."
    fi
else
    log "cron/crontab not installed; skipping crontab setup."
fi

log "Done!"
