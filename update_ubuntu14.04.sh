#!/bin/bash

# cron has no terminal/TERM: a bare clear fails there
[ -t 1 ] && clear
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"
now=$(date)
echo "Running update_ubuntu14.04.sh at $now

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


Version:  2.7.5
Last Updated:  12/13/2026
Updated by:  Claude (Opus 5.5)
    TensorFold native CLI update (only if installed; re-runs the signed website installer as the install's owner, glibc 2.28+/OpenSSL 3 checks).
    (Previously in 2.7.4: Proxmox VE 9 deb822 (.sources) enterprise/Ceph repo disabling + proxmox-kernel-* reboot detection, Saturday 02:00 crontab check with automatic cron restart, self-update cmp check (no redundant re-exec/double banner), pre-upgrade /boot & / disk space guard, SNMP installed-only --only-upgrade fix, scope_repo_key backup moved out of sources.list.d, 2x faster CA store scanning (single openssl call per cert), llama.cpp /opt/llama.cpp + CMakeCache preservation + /usr/local/bin reinstall, uv/Homebrew/Tailscale coverage, Docker daemon check + Watchtower cron timeout, Boot guard single-quote & recovery-entry fixes, Debian .sources + trixie->forky upgrade support, safe space-handling in find/venv/keystore loops, fwupdmgr update timeout.)
    (Previously in 2.7.3: boot guard, kernel vs. DKMS safety net, vLLM pip upgrade, hang protection, CA trust-store cleanup, rotated vendor apt key auto-refresh, pnpm/llama.cpp/vLLM updates, fwupd, Proxmox VE support, tmux, Docker one-shot Watchtower, Ollama digest verification, ClamAV/rkhunter/maldet)

This supports ( ignore the file name - it's a legacy name 🫤 ):
    Ubuntu versions 20.04 - 26.04+, DGX Spark / GB10
    Debian 12+
    Raspberry Pi OS on Pi 3 or newer
    Proxmox VE 9.2.4+

-----------------------------------------------------------------------

"
# --- Require root ---
if [ "$(id -u)" -ne 0 ]; then
    echo "Error: This script must be run as root." >&2
    echo "Usage: sudo bash $0" >&2
    exit 1
fi

# --- One run at a time + no endless hangs ---
# A second copy (boot run, weekly run and a manual run overlapping) would
# fight the first over the apt/dpkg lock and the files this script rewrites.
# The PID file records the running copy. A new run exits only if that PID is
# still alive AND is this script. A stale file (crash, kill -9, reboot) never
# blocks future runs. (Not flock: daemons started during the run can inherit
# its file descriptor and keep holding the lock forever, which would silently
# skip every later run.) The PID survives the self-update 'exec' below, so the
# re-executed copy recognises its own lock. /run is cleared at boot.
lock_pidfile=/run/update_ubuntu.pid
lock_pid="$(cat "$lock_pidfile" 2>/dev/null)"
if [ -n "$lock_pid" ] && [ "$lock_pid" != "$$" ] && kill -0 "$lock_pid" 2>/dev/null \
    && tr '\0' ' ' < "/proc/$lock_pid/cmdline" 2>/dev/null | grep -q 'update_ubuntu14\.04\.sh'; then
    echo "update_ubuntu14.04.sh is already running (PID $lock_pid, started$(ps -o lstart= -p "$lock_pid" 2>/dev/null)); exiting." >&2
    exit 1
fi
echo $$ > "$lock_pidfile"
trap '[ "$(cat "$lock_pidfile" 2>/dev/null)" = "$$" ] && rm -f "$lock_pidfile"' EXIT
# Every curl in this script gets a connect timeout and an overall time limit:
# by default curl has no limit, and a stalled download would hang the run
# forever. A later -m/--max-time on a call overrides this default.
# CURL_MAX_TIME (seconds) changes the default limit.
curl() { command curl --connect-timeout 20 --max-time "${CURL_MAX_TIME:-900}" "$@"; }
# The whole weekly run is also capped by 'timeout' in its cron line (see
# Crontab setup), and the slow network commands below have their own timeouts.

# --- OS version report (lsb_release is absent on minimal installs; fall ---
# --- back to os-release, which every systemd distro ships)              ---
echo "-----------------------------------------------------------------------"
lsb_release -a 2>/dev/null || grep -E '^(NAME|VERSION)=' /etc/os-release
echo "Kernel: $(uname -r) ($(uname -m))"
is_pve="no"
if command -v pveversion >/dev/null 2>&1; then
    is_pve="yes"
    echo "Proxmox VE: $(pveversion 2>/dev/null)"
fi
echo "-----------------------------------------------------------------------"

# --- Non-interactive, cron-safe apt wrapper: never prompt for conffile   ---
# --- decisions (keep the local file), wait up to 10 min for another      ---
# --- apt/dpkg process (e.g. unattended-upgrades) to release the lock,    ---
# --- force IPv4. apt-get, not apt: apt has no stable CLI for scripts.    ---
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
aptg() {
    apt-get -o Acquire::ForceIPv4=true \
            -o DPkg::Lock::Timeout=600 \
            -o Dpkg::Options::=--force-confdef \
            -o Dpkg::Options::=--force-confold \
            "$@"
}

# --- Self-update (download to a temp file, then atomically replace; ---
# --- never overwrite the running script's file in place, or bash   ---
# --- will read corrupted/misaligned content mid-execution)         ---
SELF="$(readlink -f "$0" 2>/dev/null)"
SCRIPT_DIR="$(dirname "${SELF:-/root/update_ubuntu14.04.sh}")"
[ -w "$SCRIPT_DIR" ] || SCRIPT_DIR=/root
if [ -f "$SELF" ] && [ -z "${UPDATE_UBUNTU_REEXEC:-}" ]; then
    if curl -fsSL -o "$SELF.tmp" \
            "https://raw.githubusercontent.com/c2theg/srvBuilds/master/update_ubuntu14.04.sh" \
        && bash -n "$SELF.tmp"; then
        if cmp -s "$SELF" "$SELF.tmp"; then
            rm -f "$SELF.tmp"
        else
            chmod u+x "$SELF.tmp" && mv "$SELF.tmp" "$SELF"
            echo "Self-updated $SELF; restarting into the new version..."
            export UPDATE_UBUNTU_REEXEC=1
            exec bash "$SELF" "$@"
        fi
    else
        echo "WARNING: self-update failed download or syntax validation. Keeping current version."
        rm -f "$SELF.tmp"
    fi
fi

# --- Apt repo hosts blocked by a DNS filter (Pi-hole, AdGuard, router) ---
# A blocklist that matches a repo host (e.g. pkgs.tailscale.com) makes the
# local resolver answer 0.0.0.0, and apt then fails with:
#   Could not connect to pkgs.tailscale.com:443 (0.0.0.0). - connect (111: Connection refused)
# That repo's packages then silently stop updating. Fix for this run only: look
# up the real address over DNS-over-HTTPS (Cloudflare, then Google, queried by
# IP so the local resolver is not involved) and pin it in /etc/hosts with a
# marker. The pin is removed when the script exits, and any pin left by a
# crashed run is removed at the next start. The permanent fix is to allowlist
# the host in the DNS filter. Mappings someone added to /etc/hosts by hand are
# reported but never overridden. Skipped when apt goes through a proxy (the
# proxy does the DNS lookups). Set APT_DNS_BYPASS=0 to disable.
DNSPIN_MARK="# update_ubuntu-dns-bypass"
dnspin_clear() {
    grep -qF "$DNSPIN_MARK" /etc/hosts 2>/dev/null || return 0
    # Rewrite in place (not sed -i): /etc/hosts is a bind mount in containers.
    local t; t="$(grep -vF "$DNSPIN_MARK" /etc/hosts)" && printf '%s\n' "$t" > /etc/hosts
}
trap '[ "$(cat "$lock_pidfile" 2>/dev/null)" = "$$" ] && rm -f "$lock_pidfile"; dnspin_clear' EXIT
dnspin_clear
dnspin_sinkholed() {  # true when the local resolver gives no IPv4 or only 0.0.0.0/127.x
    local ips; ips="$(getent ahostsv4 "$1" 2>/dev/null | awk '{print $1}' | sort -u)"
    [ -z "$ips" ] || ! echo "$ips" | grep -qvE '^(0\.0\.0\.0|127\.)'
}
dnspin_doh() {  # dnspin_doh <host>: first public IPv4 for <host>, via DoH
    local u ip
    for u in "https://1.1.1.1/dns-query" "https://8.8.8.8/resolve"; do
        ip="$(curl -fsS -m 10 -H 'accept: application/dns-json' "$u?name=$1&type=A" 2>/dev/null \
            | grep -oE '"data": ?"[0-9]+(\.[0-9]+){3}"' | grep -oE '[0-9]+(\.[0-9]+){3}' \
            | grep -vE '^(0\.|127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)' | head -n1)"
        [ -n "$ip" ] && { echo "$ip"; return 0; }
    done
    return 1
}
if [ "${APT_DNS_BYPASS:-1}" != "0" ] \
    && ! apt-config dump 2>/dev/null | grep -qiE '^Acquire::(https?::)?Proxy(::[^ ]+)? "[^"]+' ; then
    for h in $( { grep -hsE '^[[:space:]]*deb(-src)?[[:space:]]' /etc/apt/sources.list /etc/apt/sources.list.d/*.list \
                    | sed -E 's/\[[^]]*\]//'
                  grep -hsiE '^[[:space:]]*URIs:' /etc/apt/sources.list.d/*.sources; } \
                | grep -oE 'https?://[^/[:space:]]+' | sed -E 's#^https?://##; s/:[0-9]+$//; s/^.*@//' | sort -u); do
        # IP literals and local hosts (apt caches, mirrors) are never "blocked"
        echo "$h" | grep -qE '^[0-9.]+$|^localhost$|\.(local|lan|home|internal)$' && continue
        dnspin_sinkholed "$h" || continue
        if grep -qE "^[^#]*[[:space:]]$(echo "$h" | sed 's/\./\\./g')([[:space:]]|$)" /etc/hosts; then
            echo "WARNING: apt repo host $h is mapped to a blocking address in /etc/hosts; that repo cannot update. Remove the entry to fix it."
            continue
        fi
        if ip="$(dnspin_doh "$h")"; then
            echo "$ip $h $DNSPIN_MARK" >> /etc/hosts
            echo "NOTE: your DNS server blocks apt repo host $h (answers 0.0.0.0 / no address)."
            echo "  Using its real address $ip (via DNS-over-HTTPS) for this run only; to fix"
            echo "  it permanently, allowlist $h in your DNS filter (Pi-hole/AdGuard/router)."
        else
            echo "WARNING: apt repo host $h does not resolve (DNS block?) and DNS-over-HTTPS failed; that repo will be skipped."
        fi
    done
fi

# --- Fix duplicate Docker apt sources (archive_uri-*.list duplicates docker.list
# --- after Docker's install script is re-run or add-apt-repository was used) ---
if [ -f /etc/apt/sources.list.d/docker.list ]; then
    for legacy in /etc/apt/sources.list.d/archive_uri-*docker*.list; do
        if [ -f "$legacy" ]; then
            echo "Removing duplicate Docker apt source: $legacy (superseded by docker.list)"
            rm -f "$legacy"
        fi
    done
fi

# --- Proxmox VE: fix apt 401 errors from the enterprise repo when this ---
# --- host has no active subscription (the #1 cause of a broken 'apt   ---
# --- update' on a fresh or unlicensed PVE install)                    ---
if [ "$is_pve" = "yes" ]; then
    pve_codename="$(. /etc/os-release 2>/dev/null; echo "${VERSION_CODENAME:-bookworm}")"
    pve_has_subscription="no"
    if command -v pvesubscription >/dev/null 2>&1 && pvesubscription get 2>/dev/null | grep -qi '^status: *active'; then
        pve_has_subscription="yes"
    fi
    if [ "$pve_has_subscription" = "no" ]; then
        pve_disable_repo() {
            local f="$1"
            case "$f" in
                *.sources)
                    grep -qiE '^[[:space:]]*Enabled:[[:space:]]*no([[:space:]]|$)' "$f" && return 1
                    if grep -qiE '^[[:space:]]*Enabled:' "$f"; then
                        sed -i -E 's/^[[:space:]]*Enabled:.*/Enabled: no/I' "$f"
                    else
                        echo "Enabled: no" >> "$f"
                    fi
                    return 0 ;;
                *)
                    grep -qE '^[[:space:]]*deb(-src)?[[:space:]]' "$f" || return 1
                    sed -i -E 's/^([[:space:]]*)(deb(-src)?[[:space:]])/\1#\2/' "$f"
                    return 0 ;;
            esac
        }
        for ent in /etc/apt/sources.list.d/pve-enterprise.list /etc/apt/sources.list.d/pve-enterprise.sources; do
            if [ -f "$ent" ] && grep -q '^[^#].*enterprise\.proxmox\.com' "$ent" 2>/dev/null; then
                if pve_disable_repo "$ent"; then
                    echo "No active Proxmox subscription: disabled $ent (would 401-block apt update)"
                fi
            fi
        done
        if ! grep -rq 'pve-no-subscription' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null; then
            echo "deb http://download.proxmox.com/debian/pve $pve_codename pve-no-subscription" > /etc/apt/sources.list.d/pve-no-subscription.list
            echo "Added pve-no-subscription repo ($pve_codename)."
        fi
        # Ceph enterprise repo: the no-subscription URL needs the Ceph release
        # name (quincy/reef/squid/...), not the Debian codename, so it can't be
        # inferred safely here - disable it and let the admin add the correct
        # 'pveceph repoinfo'-listed no-subscription line if Ceph is in use.
        for ceph_ent in /etc/apt/sources.list.d/ceph.list /etc/apt/sources.list.d/*ceph*.list \
                        /etc/apt/sources.list.d/ceph.sources /etc/apt/sources.list.d/*ceph*.sources; do
            if [ -f "$ceph_ent" ] && grep -q '^[^#].*enterprise\.proxmox\.com/debian/ceph' "$ceph_ent" 2>/dev/null; then
                if pve_disable_repo "$ceph_ent"; then
                    echo "No active Proxmox subscription: disabled $ceph_ent"
                    echo "  If this node uses Ceph, add the matching no-subscription repo:"
                    echo "  see 'pveceph repoinfo' or https://pve.proxmox.com/wiki/Package_Repositories"
                fi
            fi
        done
    else
        echo "Active Proxmox subscription found; keeping enterprise repo."
    fi
fi

# --- Report held packages (a common cause of "held broken packages" errors) ---
held_pkgs="$(apt-mark showhold 2>/dev/null)"
if [ -n "$held_pkgs" ]; then
    echo "WARNING: The following packages are on hold and may block upgrades:"
    echo "$held_pkgs"
    echo "  To release: apt-mark unhold <package>"
fi

# --- Migrate legacy apt keys (/etc/apt/trusted.gpg) ---
# Silences "Key is stored in legacy trusted.gpg keyring" (apt-key is deprecated).
# Each key is exported to its own file in /etc/apt/trusted.gpg.d/ (still trusted by
# apt, no warning). The old keyring is only retired after EVERY key exported
# cleanly, and a dated backup is kept, so no repo can lose its key.
if [ -s /etc/apt/trusted.gpg ] && command -v gpg >/dev/null 2>&1; then
    legacy_fprs="$(gpg --no-default-keyring --keyring /etc/apt/trusted.gpg --list-keys --with-colons 2>/dev/null \
        | awk -F: '/^pub/{p=1} /^fpr/ && p {print $10; p=0}')"
    if [ -n "$legacy_fprs" ]; then
        legacy_ok=1
        for fpr in $legacy_fprs; do
            out="/etc/apt/trusted.gpg.d/legacy-$fpr.gpg"
            if ! gpg --no-default-keyring --keyring /etc/apt/trusted.gpg --export "$fpr" > "$out" 2>/dev/null || [ ! -s "$out" ]; then
                rm -f "$out"; legacy_ok=0
            fi
        done
        if [ "$legacy_ok" -eq 1 ]; then
            cp -p /etc/apt/trusted.gpg "/etc/apt/trusted.gpg.bak-$(date +%Y%m%d)"
            rm -f /etc/apt/trusted.gpg /etc/apt/trusted.gpg~
            echo "Migrated $(echo "$legacy_fprs" | wc -w) legacy apt key(s) to /etc/apt/trusted.gpg.d/ (backup: /etc/apt/trusted.gpg.bak-*)."
        else
            echo "WARNING: could not export every legacy apt key; leaving /etc/apt/trusted.gpg in place."
        fi
    fi
fi

# --- Scope vendor repo keys with signed-by (Docker, Resilio) ---
# A key in trusted.gpg(.d) is trusted for EVERY repo; signed-by pins it to just its
# own. For each known repo whose source file has no signed-by: fetch the vendor key
# into /etc/apt/keyrings, add signed-by, then confirm 'apt update' still verifies.
# On any failure the source file is restored from its .bak. Idempotent.
# Repair deb822 files where a stray 'Signed-By:'-only stanza was appended (apt: "Malformed
# stanza 2"): drop any stanza that has no 'Types:' field.
# Backups go to /var/backups/apt-sources: apt warns ("invalid filename extension")
# about any unrecognised file left in sources.list.d. Move older in-place ones there.
mkdir -p /var/backups/apt-sources
for b in /etc/apt/sources.list.d/*.bak-malformed /etc/apt/sources.list.d/*.bak; do
    [ -f "$b" ] && mv -f "$b" /var/backups/apt-sources/ && echo "Moved $b to /var/backups/apt-sources/"
done
for f in /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] || continue
    if awk 'BEGIN{RS="";FS="\n"} !/(^|\n)Types:/{bad=1} END{exit !bad}' "$f"; then
        echo "Repairing malformed deb822 source file: $f"
        bk="/var/backups/apt-sources/$(basename "$f").bak-malformed"
        cp -p "$f" "$bk"
        awk 'BEGIN{RS="";ORS="\n\n";FS="\n"} /(^|\n)Types:/' "$f" > "$f.fixed" && [ -s "$f.fixed" ] && mv "$f.fixed" "$f" || rm -f "$f.fixed"
        # keep the Signed-By the stray stanza carried, inside the real stanza
        sb="$(grep -hE '^Signed-By:' "$bk" | head -n1)"
        if [ -n "$sb" ] && ! grep -q '^Signed-By:' "$f"; then
            sed -i "/^URIs:/a $sb" "$f"
        fi
    fi
done
apt_update_verifies() {
    ! aptg update 2>&1 | grep -qE 'NO_PUBKEY|is not signed|EXPKEYSIG|BADSIG|signatures couldn.t be verified|^E: Malformed|^E: Type|could not be read|^E: Conflicting values'
}
scope_repo_key() {  # scope_repo_key <name> <host-regex> <key-url-or-""> 
    local name="$1" host="$2" key_url="$3" keyring="/etc/apt/keyrings/$1.gpg" f changed=0 tmp
    for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [ -f "$f" ] && grep -qE "^[^#]*$host" "$f" || continue
        grep -qiE 'signed-by' "$f" && continue
        if [ -z "$key_url" ]; then   # derive from the repo URI (Docker: .../linux/<distro>/gpg)
            key_url="$(grep -ohE "https://$host/linux/(ubuntu|debian)" "$f" | head -n1)/gpg"
        fi
        if [ ! -s "$keyring" ]; then
            tmp="$(mktemp)"
            mkdir -p /etc/apt/keyrings
            if curl -fsSL "$key_url" -o "$tmp" && gpg --dearmor < "$tmp" > "$keyring.new" 2>/dev/null && [ -s "$keyring.new" ] \
                && gpg --show-keys --with-colons "$keyring.new" 2>/dev/null | grep -q '^fpr'; then
                mv "$keyring.new" "$keyring"; chmod 644 "$keyring"
            else
                echo "WARNING: could not fetch/validate $name repo key from $key_url; leaving $f unchanged."
                rm -f "$tmp" "$keyring.new"; continue
            fi
            rm -f "$tmp"
        fi
        bk="/var/backups/apt-sources/$(basename "$f").bak"
        cp -p "$f" "$bk"
        case "$f" in
            *.sources) sed -i -E "/^URIs:.*$host/a Signed-By: $keyring" "$f" ;;
            *) sed -i -E "/^[[:space:]]*deb(-src)?[[:space:]]/{
                    /\\[/ s|\\[|[signed-by=$keyring |
                    /\\[/! s|^([[:space:]]*deb(-src)?)[[:space:]]+|\\1 [signed-by=$keyring] |
                }" "$f" ;;
        esac
        if apt_update_verifies; then
            echo "Scoped $name repo key with signed-by in $f (backup: $bk)."
            changed=1
        else
            echo "WARNING: apt could not verify $name after adding signed-by; restoring $f."
            mv -f "$bk" "$f"
        fi
    done
    # Drop the now-redundant global copy of the same key (moved aside, restored on failure)
    if [ "$changed" -eq 1 ]; then
        local fpr lf
        for fpr in $(gpg --show-keys --with-colons "$keyring" 2>/dev/null | awk -F: '/^pub/{p=1} /^fpr/ && p {print $10; p=0}'); do
            lf="/etc/apt/trusted.gpg.d/legacy-$fpr.gpg"
            [ -f "$lf" ] || continue
            mkdir -p /etc/apt/trusted.gpg.bak.d && mv "$lf" /etc/apt/trusted.gpg.bak.d/
            if apt_update_verifies; then
                echo "Removed global trust for the $name key (now trusted only for its own repo)."
            else
                mv -f "/etc/apt/trusted.gpg.bak.d/legacy-$fpr.gpg" "$lf"
                echo "WARNING: another repo needs the $name key globally; restored it."
            fi
        done
    fi
}
# --- Refresh rotated vendor repo keys ---
# Vendors periodically rotate their apt signing key. The keyring saved at install
# time then lacks the new signing key and 'apt update' fails for that repo only:
#   W: GPG error: https://apt.releases.hashicorp.com noble InRelease: The following
#      signatures couldn't be verified because the public key is not available:
#      NO_PUBKEY FC9CA96ACA026560
# apt silently keeps the stale index, so the repo's packages (terraform, vault,
# ...) stop getting updates. Fix: when apt reports NO_PUBKEY/EXPKEYSIG for <host>,
# download the vendor's current key and overwrite the keyring that the repo's
# signed-by points at (e.g. /usr/share/keyrings/hashicorp-archive-keyring.gpg).
# The old keyring is backed up and restored if the repo still doesn't verify.
# Repos without signed-by are left to scope_repo_key below, which fetches a
# fresh key into /etc/apt/keyrings/<name>.gpg. Only runs apt update when the
# vendor's repo is configured; does nothing when the key is fine.
refresh_repo_key() {  # refresh_repo_key <name> <host-regex> <key-url>
    local name="$1" host="$2" key_url="$3" f kr bk tmp fixed=0 restore=""
    grep -qsE "^[^#]*$host" /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources || return 0
    aptg update 2>&1 | grep -E "$host" | grep -qE 'NO_PUBKEY|EXPKEYSIG|signatures couldn.t be verified' || return 0
    echo "$name apt repo key is missing or expired (vendor key rotation); fetching the current key from $key_url"
    tmp="$(mktemp)"
    # Validate the download: it must dearmor and contain at least one key.
    if ! curl -fsSL "$key_url" -o "$tmp" \
        || ! gpg --dearmor < "$tmp" > "$tmp.gpg" 2>/dev/null \
        || ! gpg --show-keys --with-colons "$tmp.gpg" 2>/dev/null | grep -q '^fpr'; then
        echo "WARNING: could not fetch/validate the $name key; leaving its keyring unchanged."
        rm -f "$tmp" "$tmp.gpg"; return 0
    fi
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [ -f "$f" ] && grep -qE "^[^#]*$host" "$f" || continue
        # signed-by=<path> (one-line .list) or Signed-By: <path> (deb822 .sources).
        # Inline armored keys in Signed-By are not file paths; skip those.
        kr="$(grep -E "^[^#]*$host|^Signed-By:" "$f" | grep -oiE 'signed-by[=:][[:space:]]*/[^] ,]+' | head -n1 | sed -E 's/^[Ss]igned-[Bb]y[=:][[:space:]]*//')"
        [ -n "$kr" ] || continue
        bk="/var/backups/apt-sources/$(basename "$kr").bak-$(date +%Y%m%d%H%M%S)"
        # Remember "<keyring> <backup>" so a failed check can put the old key back.
        if [ -f "$kr" ] && cp -p "$kr" "$bk"; then restore="$restore$kr $bk
"; fi
        mkdir -p "$(dirname "$kr")"
        cp "$tmp.gpg" "$kr" && chmod 644 "$kr"
        fixed=1
        echo "Replaced $name keyring $kr (old copy in /var/backups/apt-sources/)."
    done
    rm -f "$tmp" "$tmp.gpg"
    [ "$fixed" -eq 1 ] || return 0
    # Re-check just this repo: unrelated repo errors must not trigger a rollback.
    if aptg update 2>&1 | grep -E "$host" | grep -qE 'NO_PUBKEY|EXPKEYSIG|BADSIG|signatures couldn.t be verified'; then
        echo "WARNING: $name repo still fails verification with the new key; restoring the old keyring(s)."
        echo "$restore" | while read -r kr bk; do
            [ -n "$kr" ] && [ -f "$bk" ] && cp -p "$bk" "$kr"
        done
    else
        echo "$name apt repo now verifies with the refreshed key."
    fi
}
if command -v gpg >/dev/null 2>&1; then
    # Refresh before scoping: scope_repo_key only touches repos without signed-by.
    refresh_repo_key hashicorp 'apt\.releases\.hashicorp\.com' "https://apt.releases.hashicorp.com/gpg"
    scope_repo_key docker 'download\.docker\.com' ""
    scope_repo_key resilio-sync 'linux-packages\.resilio\.com' "https://linux-packages.resilio.com/resilio-sync/key.asc"
    scope_repo_key hashicorp 'apt\.releases\.hashicorp\.com' "https://apt.releases.hashicorp.com/gpg"
fi

# --- Kernel vs. DKMS driver safety net ---
# A new kernel series (e.g. the 24.04 HWE jump to 7.0) can arrive before an
# out-of-tree DKMS driver (e.g. NVIDIA 590.48.01) can build against it. The
# kernel's postinst then aborts in /etc/kernel/postinst.d/dkms - BEFORE the
# initramfs and grub hooks run - and dpkg leaves that kernel plus every kernel
# metapackage unconfigured. From then on EVERY apt run fails the same way, so
# all upgrades stop. Worse, anything that later runs update-grub makes that
# half-installed kernel (no initrd, no GPU driver) the boot default.
# Fix: remove only that kernel (never the running one) and the metapackages
# that pull it in, remember them, and reinstall them on a later run once the
# DKMS driver version or the kernel candidate has changed.
KDKMS_STATE=/var/lib/update_ubuntu/kernel-dkms-rollback
kdkms_get() { sed -n "s/^$1=//p" "$KDKMS_STATE" 2>/dev/null; }
# "nvidia/590.48.01 ..." - changes when a new driver version is installed
dkms_snapshot() {
    command -v dkms >/dev/null 2>&1 || return 0
    dkms status 2>/dev/null | sed 's/:.*//' \
        | awk -F', ' '{print ($1 ~ /\//) ? $1 : $1"/"$2}' | sort -u | tr '\n' ' '
}
meta_candidates() { [ -n "$*" ] && apt-cache policy "$@" 2>/dev/null | awk '/Candidate:/{print $2}' | tr '\n' ' '; }
# Installed package names belonging to kernel ABI <base> (e.g. 7.0.0-43)
kernel_abi_pkgs() {
    dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null \
        | awk '$1 !~ /^[up]n/ {print $2}' | grep -E -- "-${1//./\\.}(-|$)"
}
# Half-configured kernels (not the running one) missing a DKMS module that
# the running kernel has installed
dkms_failed_kernels() {
    command -v dkms >/dev/null 2>&1 || return 0
    local running v mod mods
    running="$(uname -r)"
    mods="$(dkms status -k "$running" 2>/dev/null | grep ': installed' | sed 's/[,/].*//' | sort -u)"
    [ -n "$mods" ] || mods="$(dkms status 2>/dev/null | sed 's/[,/].*//' | sort -u)"
    [ -n "$mods" ] || return 0
    dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'linux-image-*' 'linux-headers-*' 2>/dev/null \
        | awk '$1 ~ /^i[UF]/ {print $2}' \
        | sed -E 's/^linux-(image|headers)-(unsigned-)?//' | sort -u \
        | while read -r v; do
            case "$v" in [0-9]*.[0-9]*-[0-9]*-*) ;; *) continue ;; esac
            [ "${v%-*}" = "${running%-*}" ] && continue
            for mod in $mods; do
                if ! dkms status -m "$mod" -k "$v" 2>/dev/null | grep -q ': installed'; then
                    echo "$v"; break
                fi
            done
        done
}
dkms_kernel_rollback() {
    local failed v pkgs="" plan bad metas running
    failed="$(dkms_failed_kernels | sort -u | tr '\n' ' ')"
    [ -n "${failed// /}" ] || return 1
    running="$(uname -r)"
    for v in $failed; do pkgs="$pkgs $(kernel_abi_pkgs "${v%-*}" | tr '\n' ' ')"; done
    echo "***********************************************************************"
    echo "DKMS module build FAILED for kernel: $failed (running: $running)"
    echo "Driver(s): $(dkms_snapshot)  - see /var/lib/dkms/*/*/build/make.log"
    # Removing the metapackages must never leave the running kernel auto-removable
    apt-mark manual $(kernel_abi_pkgs "${running%-*}") >/dev/null 2>&1
    # Dry run first: only proceed if the removal touches kernel packages alone
    plan="$(apt-get -s purge $pkgs 2>/dev/null | awk '/^(Purg|Remv) /{print $2}')"
    bad="$(echo "$plan" | grep -v '^linux-'; echo "$plan" | grep -F -- "${running%-*}")"
    if [ -z "$plan" ] || [ -n "${bad//[[:space:]]/}" ]; then
        echo "NOT rolling back automatically (removal would also take: ${bad:-nothing planned})."
        echo "Fix by hand:  sudo apt purge $pkgs"
        echo "***********************************************************************"
        return 1
    fi
    metas="$( { echo "$plan" | grep -vxF -f <(printf '%s\n' $pkgs); kdkms_get metas | tr ' ' '\n'; } | grep . | sort -u | tr '\n' ' ')"
    echo "Removing that kernel so dpkg/apt keep working and it can never become"
    echo "the boot default without its driver: $pkgs"
    [ -n "$metas" ] && echo "Kernel metapackages paused (auto-reinstalled when the driver or kernel changes): $metas"
    echo "***********************************************************************"
    aptg purge -y $pkgs || return 1
    dpkg --configure -a
    mkdir -p "${KDKMS_STATE%/*}"
    {
        echo "kernel=$failed"
        echo "metas=$metas"
        echo "dkms=$(dkms_snapshot)"
        echo "cand=$(meta_candidates $metas)"
        echo "date=$(date '+%F %T')"
    } > "$KDKMS_STATE"
    return 0
}
# Later runs: reinstall the paused metapackages once something has changed
kernel_dkms_retry() {
    [ -f "$KDKMS_STATE" ] || return 0
    local metas
    metas="$(kdkms_get metas)"
    if [ -z "${metas// /}" ]; then rm -f "$KDKMS_STATE"; return 0; fi
    if [ "$(dkms_snapshot)" = "$(kdkms_get dkms)" ] && [ "$(meta_candidates $metas)" = "$(kdkms_get cand)" ]; then
        echo "-----------------------------------------------------------------------"
        echo "KERNEL UPDATES PAUSED since $(kdkms_get date): kernel $(kdkms_get kernel | xargs) failed"
        echo "to build DKMS driver $(kdkms_get dkms)."
        echo "Retrying automatically when a new driver or kernel is published."
        echo "Force a retry now:  sudo rm $KDKMS_STATE && sudo apt install $metas"
        echo "-----------------------------------------------------------------------"
        return 0
    fi
    echo "Driver or kernel changed since the DKMS failure - reinstalling: $metas"
    if aptg install -y $metas; then
        rm -f "$KDKMS_STATE"
        echo "Kernel metapackages restored; the new kernel built its DKMS modules."
    else
        dkms_kernel_rollback || true
    fi
}

# --- Pre-upgrade disk space check (/ and /boot) ---
# A full /boot (from accumulated old kernels) causes initramfs/dpkg failures
# mid-upgrade. Clear old kernels early when /boot is tight.
for fs_chk in /boot /; do
    mountpoint -q "$fs_chk" 2>/dev/null || [ "$fs_chk" = "/" ] || continue
    fs_avail_mb="$(df -Pm "$fs_chk" 2>/dev/null | awk 'NR==2{print $4}')"
    fs_pct="$(df -Pm "$fs_chk" 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5); print $5}')"
    if [ "$fs_chk" = "/boot" ] && [ -n "$fs_avail_mb" ] && { [ "$fs_avail_mb" -lt 150 ] || [ "${fs_pct:-0}" -ge 85 ]; }; then
        echo "WARNING: /boot is low on space (${fs_avail_mb} MiB free, ${fs_pct}% used); running autoremove before upgrading."
        aptg autoremove -y || true
    elif [ "$fs_chk" = "/" ] && [ -n "$fs_avail_mb" ] && [ "$fs_avail_mb" -lt 1024 ]; then
        echo "WARNING: / is critically low on space (${fs_avail_mb} MiB free, ${fs_pct}% used); upgrades may fail."
    fi
done

# --- System update ---
# Finish any dpkg work an earlier run left half-done (e.g. killed by the cron
# time limit, or by a power cut). Otherwise apt refuses to upgrade anything
# ("dpkg was interrupted") and this week's upgrades are skipped. If that
# half-done work is a kernel whose DKMS driver can't build, roll it back.
dpkg --configure -a || dkms_kernel_rollback
aptg update
# Driver-series transitions (e.g. NVIDIA 590 -> 595) declare Breaks:/Replaces:
# on the old packages, which plain 'upgrade' cannot satisfy because it is never
# allowed to remove a package. It then exits with an error and ALL pending
# upgrades are skipped. 'full-upgrade' may remove/replace packages, so fall
# back to it when 'upgrade' fails. (--with-new-pkgs matches 'apt upgrade' behavior.)
# A kernel whose DKMS build fails is rolled back first and 'upgrade' retried
# once; full-upgrade can't fix that (it re-runs the same failing build).
upgrade_ok=no
for upgrade_try in 1 2; do
    if aptg upgrade --with-new-pkgs -y; then upgrade_ok=yes; break; fi
    [ "$upgrade_try" = 1 ] && dkms_kernel_rollback || break
    echo "Retrying the upgrade without the failed kernel..."
done
if [ "$upgrade_ok" = "no" ]; then
    echo "-----------------------------------------------------------------------"
    echo "'apt upgrade' failed (likely a package conflict that requires removals,"
    echo "e.g. an NVIDIA driver series transition). Retrying with 'full-upgrade'."
    echo "-----------------------------------------------------------------------"
    # --allow-downgrades: a partially-published driver set (e.g. NVIDIA 595 from
    # a PPA) can leave installed versions newer than any complete set the repos
    # can supply; the only consistent solution is to downgrade back to it.
    aptg full-upgrade -y --allow-downgrades || dkms_kernel_rollback
fi
# After the upgrade, so a driver update from this same run is picked up now
kernel_dkms_retry

# --- Fix broken package installs ---
aptg install -f -y

# --- Reconfigure partially installed packages ---
dpkg --configure -a

echo "Downloading required dependencies..."

# --- Core dependencies ---
# tmux: lets long-running interactive tasks (e.g. the OS release upgrade
# below) survive a dropped SSH connection.
aptg install -y ca-certificates unattended-upgrades tmux

# --- CA trust store: update, remove distrusted/compromised roots, rebuild ---
# 1. Upgrade the CA packages. libnss3 carries the root list built into
#    NSS-based apps; ca-certificates-java keeps Java's store in sync.
#    --only-upgrade skips any of these that are not installed.
# 2. Build a blocklist from two sources:
#    a) Mozilla's "Removed CA Certificate Report" (CCADB): every root Mozilla
#       has pulled from NSS, keyed by SHA-256 fingerprint. Downloaded each run
#       (the last good copy is reused if the download fails), so new distrust
#       events are picked up without editing this script. NOTE: this also
#       covers roots retired for age/expiry, not only compromised ones; set
#       CA_USE_MOZILLA_REMOVED=false to use only the name/local lists.
#    b) CA names blocked ahead of Mozilla's list: CA_BLOCK_NAMES (default
#       "emSign": eMudhra's roots. Its key was reported stolen; Mozilla's list
#       had C1, C3 and G3 but not "emSign Root CA - G1" when this was written).
#    c) /etc/ca-certificates/distrust.local (optional, one entry per line):
#       a SHA-256 fingerprint (colons optional) or a CA-name substring.
# 3. System store: matching certs are deselected in /etc/ca-certificates.conf
#    ("!" prefix). Deselections survive ca-certificates package upgrades, so
#    a later update can't silently re-add them. Matching certs added locally
#    in /usr/local/share/ca-certificates are moved to /var/backups/ca-distrusted.
# 4. Java: /etc/ssl/certs/java/cacerts is deleted and rebuilt from the cleaned
#    system store by update-ca-certificates --fresh. It is backed up first and
#    restored if the rebuild doesn't produce it. JDKs that ship their own
#    cacerts (Temurin/Oracle/Zulu tarballs in /opt, /usr/lib/jvm, ...) are
#    scanned with keytool, and matching aliases (e.g. "emsignrootcag1 [jdk]")
#    are deleted. This is the 'keytool -delete -cacerts' fix applied to every
#    JDK and every bad alias. Non-default store password: JAVA_CACERTS_PASS.
# 5. Verify by decoding every cert in /etc/ssl/certs/ca-certificates.crt.
#    (grep "emSign" on that file always prints 0: it holds only base64.)
# Python venvs (certifi) are refreshed further down; certifi follows Mozilla.
aptg install --only-upgrade -y ca-certificates libnss3 ca-certificates-java
CA_BLOCK_NAMES="${CA_BLOCK_NAMES:-emSign}"
CA_USE_MOZILLA_REMOVED="${CA_USE_MOZILLA_REMOVED:-true}"
ca_state=/var/lib/ca-distrust
ca_block_fps="$ca_state/blocked-sha256.txt"
ca_block_names="$ca_state/blocked-names.txt"
mkdir -p "$ca_state" /var/backups/ca-distrusted
if [ "$CA_USE_MOZILLA_REMOVED" = "true" ]; then
    if curl -fsSL -m 60 -o "$ca_state/mozilla-removed.csv.new" \
            "https://ccadb.my.salesforce-sites.com/mozilla/RemovedCACertificateReportCSVFormat" \
        && grep -q 'SHA-256 Fingerprint' "$ca_state/mozilla-removed.csv.new"; then
        mv -f "$ca_state/mozilla-removed.csv.new" "$ca_state/mozilla-removed.csv"
    else
        rm -f "$ca_state/mozilla-removed.csv.new"
        echo "WARNING: could not download Mozilla's removed-CA list; using the cached copy (if any)."
    fi
fi
# Fingerprints: every quoted 64-hex field in the CSV (SHA-256 cert fingerprint
# and Subject+SPKI hash; the latter can never equal a cert fingerprint, so it's harmless).
{
    [ "$CA_USE_MOZILLA_REMOVED" = "true" ] && grep -ohE '"[0-9A-F]{64}"' "$ca_state/mozilla-removed.csv" 2>/dev/null | tr -d '"'
    grep -vE '^[[:space:]]*(#|$)' /etc/ca-certificates/distrust.local 2>/dev/null | tr -d ': \t' | tr 'a-f' 'A-F' | grep -xE '[0-9A-F]{64}'
} | sort -u > "$ca_block_fps"
{
    printf '%s\n' $CA_BLOCK_NAMES
    grep -vE '^[[:space:]]*(#|$)' /etc/ca-certificates/distrust.local 2>/dev/null | grep -vxiE '[0-9a-f: \t]{64,}'
} | sed '/^[[:space:]]*$/d' > "$ca_block_names"
echo "CA blocklist: $(wc -l < "$ca_block_fps") fingerprints, names: $(tr '\n' ' ' < "$ca_block_names")"
ca_fp() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//; s/://g' | tr 'a-f' 'A-F'; }
# Single openssl invocation returning "<SHA256_UPPER>\t<subject>" (2x fewer spawns)
ca_fp_subj() {
    openssl x509 -in "$1" -noout -fingerprint -sha256 -subject 2>/dev/null | awk '
        /Fingerprint=/ { sub(/^.*=/, ""); gsub(/:/, ""); fp = toupper($0) }
        /^subject=/    { sub(/^subject=/, ""); subj = $0 }
        END { printf "%s\t%s\n", fp, subj }'
}
ca_is_blocked() {  # ca_is_blocked <sha256-hex> <names/subject text>
    [ -n "$1" ] && grep -qxF "$1" "$ca_block_fps" && return 0
    [ -s "$ca_block_names" ] && printf '%s\n' "$2" | grep -qiF -f "$ca_block_names"
}
if command -v openssl >/dev/null 2>&1 && [ -f /etc/ca-certificates.conf ]; then
    ca_conf_new="$(mktemp)"; ca_removed=0
    while IFS= read -r ca_line; do
        case "$ca_line" in ""|\#*|!*) printf '%s\n' "$ca_line"; continue ;; esac
        ca_crt="/usr/share/ca-certificates/$ca_line"
        if [ -f "$ca_crt" ]; then
            IFS="$(printf '\t')" read -r _fp _subj < <(ca_fp_subj "$ca_crt")
            if ca_is_blocked "$_fp" "$ca_line $_subj"; then
                printf '!%s\n' "$ca_line"
                echo "Distrusting CA: $ca_line" >&2
                ca_removed=$((ca_removed + 1))
                continue
            fi
        fi
        printf '%s\n' "$ca_line"
    done < /etc/ca-certificates.conf > "$ca_conf_new"
    if [ "$ca_removed" -gt 0 ]; then
        cp -p /etc/ca-certificates.conf "/var/backups/ca-certificates.conf.bak-$(date +%Y%m%d%H%M%S)"
        cat "$ca_conf_new" > /etc/ca-certificates.conf
        echo "Deselected $ca_removed CA(s) in /etc/ca-certificates.conf (backup in /var/backups/)."
    fi
    rm -f "$ca_conf_new"
    # Locally added CAs are always trusted (not listed in ca-certificates.conf)
    find /usr/local/share/ca-certificates -type f -name '*.crt' 2>/dev/null | while IFS= read -r ca_crt; do
        IFS="$(printf '\t')" read -r _fp _subj < <(ca_fp_subj "$ca_crt")
        if ca_is_blocked "$_fp" "$(basename "$ca_crt") $_subj"; then
            mv -f "$ca_crt" /var/backups/ca-distrusted/ && echo "Removed locally added CA: $ca_crt (moved to /var/backups/ca-distrusted/)"
        fi
    done
else
    echo "WARNING: openssl or /etc/ca-certificates.conf missing; skipping CA blocklist."
fi
# Java: drop the system Java store so --fresh rebuilds it from the cleaned store.
# Only when ca-certificates-java's hook exists; without it nothing would rebuild it.
java_store=/etc/ssl/certs/java/cacerts
java_store_bk=""
if [ -x /etc/ca-certificates/update.d/jks-keystore ] && [ -f "$java_store" ]; then
    java_store_bk="/var/backups/ca-distrusted/java-cacerts.bak-$(date +%Y%m%d%H%M%S)"
    cp -p "$java_store" "$java_store_bk" && rm -f "$java_store"
fi
# rehash always warns that the ca-certificates.crt bundle holds more than one
# certificate; that is expected, so filter it out
update-ca-certificates --fresh 2>&1 | grep -v 'rehash: warning: skipping ca-certificates.crt'
if [ -n "$java_store_bk" ] && [ ! -s "$java_store" ]; then
    cp -p "$java_store_bk" "$java_store"
    echo "WARNING: Java cacerts was not rebuilt; restored the backup (blocked aliases are removed below)."
fi
# Java: remove blocked roots from every JDK cacerts (bundled JDK stores aren't
# fed from the system store). Debian JDKs symlink theirs to $java_store; readlink
# -f + sort -u makes sure each real file is processed once.
while IFS= read -r ks; do
    [ -f "$ks" ] || continue
    kt="$(dirname "$(dirname "$(dirname "$ks")")")/bin/keytool"   # <jdk>/lib/security/cacerts -> <jdk>/bin/keytool
    [ -x "$kt" ] || kt="$(command -v keytool || true)"
    [ -n "$kt" ] || { echo "No keytool available for $ks; skipping."; continue; }
    ks_list="$("$kt" -J-Duser.language=en -list -v -keystore "$ks" -storepass "${JAVA_CACERTS_PASS:-changeit}" 2>/dev/null \
        | awk '/^Alias name: /{a=substr($0,13)} /^Owner: /{o=substr($0,8)}
               /^[[:space:]]*SHA256: /{f=$2; gsub(":","",f); print f "\t" a "\t" o}')"
    if [ -z "$ks_list" ]; then
        echo "WARNING: could not read Java keystore $ks (non-default password? set JAVA_CACERTS_PASS)."
        continue
    fi
    ks_bk=""
    while IFS="$(printf '\t')" read -r ks_fp ks_alias ks_owner; do
        ca_is_blocked "$ks_fp" "$ks_alias $ks_owner" || continue
        if [ -z "$ks_bk" ]; then
            ks_bk="/var/backups/ca-distrusted/$(echo "$ks" | tr '/' '_').bak-$(date +%Y%m%d%H%M%S)"
            cp -p "$ks" "$ks_bk"
        fi
        "$kt" -delete -noprompt -keystore "$ks" -storepass "${JAVA_CACERTS_PASS:-changeit}" -alias "$ks_alias" >/dev/null 2>&1 \
            && echo "Removed Java CA \"$ks_alias\" from $ks" \
            || echo "WARNING: failed to remove Java CA \"$ks_alias\" from $ks"
    done <<EOF
$ks_list
EOF
done < <( { [ -f "$java_store" ] && echo "$java_store"
            find /usr/lib/jvm /opt /usr/local -path '*/lib/security/cacerts' 2>/dev/null; } \
          | while IFS= read -r p; do readlink -f "$p" 2>/dev/null; done | sort -u )
# Verify: decode every cert in the system bundle and check it against the blocklist
if command -v openssl >/dev/null 2>&1 && [ -s /etc/ssl/certs/ca-certificates.crt ]; then
    ca_tmp="$(mktemp -d)"
    awk -v d="$ca_tmp" '/-BEGIN CERTIFICATE-/{n++; f=d "/c" n ".pem"} f{print > f} /-END CERTIFICATE-/{close(f); f=""}' \
        /etc/ssl/certs/ca-certificates.crt
    ca_total=0; ca_left=0
    for ca_crt in "$ca_tmp"/c*.pem; do
        [ -f "$ca_crt" ] || continue
        ca_total=$((ca_total + 1))
        IFS="$(printf '\t')" read -r _fp ca_subj < <(ca_fp_subj "$ca_crt")
        if ca_is_blocked "$_fp" "$ca_subj"; then
            echo "WARNING: blocked CA is STILL trusted: $ca_subj"
            ca_left=$((ca_left + 1))
        fi
    done
    rm -rf "$ca_tmp"
    echo "CA store check: $ca_total trusted roots, $ca_left blocked ones remaining; emSign links in /etc/ssl/certs: $(ls /etc/ssl/certs | grep -ci emsign)"
fi

# --- Cleanup ---
echo "-----------------------------------------------------------------------"
aptg autoclean
aptg autoremove -y

# --- Python PIP (only if already installed) ---
if command -v pip >/dev/null 2>&1; then
    echo "pip detected: $(pip --version)"
    curl -fsSL -o "$SCRIPT_DIR/install_common_python3_venv.sh" \
        "https://raw.githubusercontent.com/c2theg/srvBuilds/refs/heads/master/install_common_python3_venv.sh" \
        && chmod u+x "$SCRIPT_DIR/install_common_python3_venv.sh"
    curl -fsSL -o "$SCRIPT_DIR/install_ai_python3_venv.sh" \
        "https://raw.githubusercontent.com/c2theg/srvBuilds/refs/heads/master/install_ai_python3_venv.sh" \
        && chmod u+x "$SCRIPT_DIR/install_ai_python3_venv.sh"
else
    echo "pip not found. Skipping."
fi

# --- uv (Astral Python package manager, only update if already installed) ---
uv_bin="$(command -v uv || true)"
[ -z "$uv_bin" ] && [ -x /root/.local/bin/uv ] && uv_bin=/root/.local/bin/uv
if [ -n "$uv_bin" ]; then
    echo "uv detected: $("$uv_bin" --version 2>/dev/null)"
    uv_owner="$(stat -c %U "$uv_bin" 2>/dev/null || echo root)"
    if [ "$uv_owner" != "root" ]; then
        sudo -H -u "$uv_owner" timeout 300 "$uv_bin" self update 2>/dev/null || true
    else
        timeout 300 "$uv_bin" self update 2>/dev/null || true
    fi
fi

# --- Node.js (only upgrade if already installed) ---
if command -v node >/dev/null 2>&1; then
    echo "Node.js detected: $(node -v)"
    aptg install --only-upgrade -y nodejs
else
    echo "Node.js not installed. Skipping."
fi

# --- npm (only upgrade if already installed) ---
if command -v npm >/dev/null 2>&1; then
    echo "npm detected: $(npm -v)"
    npm_globalconfig="$(npm config get globalconfig 2>/dev/null)"
    if [ -f "$npm_globalconfig" ] && grep -q "globalignorefile" "$npm_globalconfig"; then
        sed -i '/globalignorefile/d' "$npm_globalconfig"
        echo "Removed deprecated 'globalignorefile' setting from $npm_globalconfig"
    fi
    aptg install --only-upgrade -y npm
    timeout 900 npm install -g npm || echo "WARNING: npm self-update failed or timed out."
    # pnpm only when both Node.js and npm were already installed
    if command -v node >/dev/null 2>&1; then
        echo "Installing/updating pnpm..."
        # pnpm refuses to run under sudo (it installs into a home directory), so
        # when invoked via sudo, install as the invoking user into their home;
        # when run directly as root (e.g. cron), install for root.
        if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
            echo "Running pnpm installer as $SUDO_USER (pnpm does not support sudo)."
            sudo -H -u "$SUDO_USER" sh -c 'curl -fsSL https://get.pnpm.io/install.sh | sh -' \
                || echo "WARNING: pnpm install/update failed."
        else
            curl -fsSL https://get.pnpm.io/install.sh | env -u SUDO_USER sh - \
                || echo "WARNING: pnpm install/update failed."
        fi
    else
        echo "Node.js not installed. Skipping pnpm."
    fi
else
    echo "npm not installed. Skipping."
fi

# --- Docker (one-shot: update images and recreate running containers) ---
if command -v docker >/dev/null 2>&1; then
    echo "Docker detected: $(docker --version)"
    curl -fsSL -o "$SCRIPT_DIR/update_docker_image.sh" \
        "https://raw.githubusercontent.com/c2theg/srvBuilds/refs/heads/master/update_docker_image.sh" \
        && chmod u+x "$SCRIPT_DIR/update_docker_image.sh"
    if ! docker info >/dev/null 2>&1; then
        echo "Docker daemon is not running; skipping container image updates."
    else
    # Remove the background Watchtower daemon if an earlier script version
    # deployed one (replaced by the one-shot pass below)
    if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q '^watchtower$'; then
        echo "Removing background Watchtower daemon (replaced by one-shot updates)."
        docker rm -f watchtower >/dev/null 2>&1 || true
    fi

    # One-shot container image update: pulls the latest image for every
    # running container (Plex, Jellyfin, nginx, Apache, Ollama, ...) and
    # recreates any container whose image changed, preserving its exact
    # config (ports, volumes, env, restart policy) via the Docker API.
    # Works for both compose- and 'docker run'-managed containers, removes
    # superseded images, then exits - nothing stays running in the background.
    # Exclude a container with label: com.centurylinklabs.watchtower.enable=false
    # NOTE: containers on pinned version tags (e.g. nginx:1.25.3) never receive
    # updates; run internet-exposed services on :latest or a rolling major tag.
    # containrrr/watchtower is archived/unmaintained; nickfedor/watchtower is the
    # maintained drop-in fork (same flags).
    # Watchtower's bundled client negotiates Docker API 1.25 by default,
    # which modern daemons reject ("client version 1.25 is too old");
    # pin DOCKER_API_VERSION to the daemon's own API version.
    # --network host: Watchtower does its registry digest checks itself, so on the
    # bridge network it uses Docker's copy of the upstream DNS servers instead of
    # the host's resolver. If those answer differently (e.g. a router returning
    # 10.0.0.1 for index.docker.io), every check times out. Host networking makes
    # it resolve exactly as the host (and apt) do.
    docker_api="$(docker version --format '{{.Server.APIVersion}}' 2>/dev/null)"
    echo "Checking for container image updates (one-shot)..."
    # timeout: a registry that stops responding must not stall the whole run
    timeout 3600 docker run --rm --network host \
        -e DOCKER_API_VERSION="${docker_api:-1.44}" \
        -v /var/run/docker.sock:/var/run/docker.sock \
        nickfedor/watchtower --run-once --cleanup \
        || echo "WARNING: container image update pass failed or timed out."

    # Run the same one-shot pass via cron, restricted to the 04:00-09:00
    # maintenance window (04:15, 05:15, 06:15, 07:15, 08:15) so containers
    # are never recreated during the day. Outside this window the only other
    # trigger is running this script itself.
    # The entry is rewritten (old watchtower lines filtered out) each run so
    # fixes to the command line propagate to already-deployed machines.
    wt_cron="15 4-8 * * * timeout -k 60 3600 docker run --rm --network host -e DOCKER_API_VERSION=\$(docker version --format '{{.Server.APIVersion}}') -v /var/run/docker.sock:/var/run/docker.sock nickfedor/watchtower --run-once --cleanup >> /var/log/container_updates.log 2>&1"
    (crontab -u root -l 2>/dev/null | grep -v -e "containrrr/watchtower" -e "nickfedor/watchtower"; echo "$wt_cron") | crontab -u root -
    echo "Container-update cron entry installed/refreshed (runs 04:15-08:15)."
    fi
else
    echo "Docker not found. Skipping."
fi

# --- Go (only update if already installed) ---
# Go may come from apt (distro or the longsleep/golang-backports PPA), snap, or
# the official tarball in /usr/local/go; each is updated its own way.
go_bin="$(command -v go || true)"
[ -z "$go_bin" ] && [ -x /usr/local/go/bin/go ] && go_bin=/usr/local/go/bin/go
if [ -n "$go_bin" ]; then
    go_real="$(readlink -f "$go_bin")"
    go_current="$("$go_bin" version 2>/dev/null | awk '{print $3}')"
    echo "Go detected: ${go_current:-unknown} ($go_real)"
    if dpkg -S "$go_real" >/dev/null 2>&1; then
        # apt-managed: golang-go (+ versioned golang-1.NN-go) upgrade with the system
        aptg install --only-upgrade -y golang-go $(dpkg -l 'golang-[0-9]*-go' 2>/dev/null | awk '/^ii/{print $2}') || true
    elif echo "$go_real" | grep -q '^/snap/'; then
        snap refresh go || true
    elif [ "$(dirname "$(dirname "$go_real")")" = "/usr/local/go" ] || [ "$go_real" = "/usr/local/go/bin/go" ]; then
        go_latest="$(curl -fsSL 'https://go.dev/VERSION?m=text' 2>/dev/null | head -n1)"
        go_arch="$(dpkg --print-architecture 2>/dev/null)"
        if [ -z "$go_latest" ]; then
            echo "Could not check latest Go version (go.dev unreachable). Skipping."
        elif [ "$go_current" = "$go_latest" ]; then
            echo "Go already up to date ($go_current)."
        else
            echo "Updating Go: $go_current -> $go_latest"
            go_tmp="$(mktemp -d)"
            # Verify the SHA-256 published by go.dev before replacing anything
            go_file="$go_latest.linux-$go_arch.tar.gz"
            go_sha="$(curl -fsSL 'https://go.dev/dl/?mode=json' 2>/dev/null | python3 -c '
import json,sys
for r in json.load(sys.stdin):
    for f in r["files"]:
        if f["filename"]==sys.argv[1]: print(f["sha256"])' "$go_file" 2>/dev/null)"
            if curl -fsSL -o "$go_tmp/go.tgz" "https://go.dev/dl/$go_file" \
                && [ -n "$go_sha" ] && [ "$(sha256sum "$go_tmp/go.tgz" | awk '{print $1}')" = "$go_sha" ] \
                && tar -xzf "$go_tmp/go.tgz" -C "$go_tmp"; then
                rm -rf /usr/local/go.old && mv /usr/local/go /usr/local/go.old \
                    && mv "$go_tmp/go" /usr/local/go \
                    && rm -rf /usr/local/go.old \
                    && echo "Go updated to $(/usr/local/go/bin/go version | awk '{print $3}')"
            else
                echo "WARNING: Go download/checksum/extract failed; keeping $go_current."
            fi
            rm -rf "$go_tmp"
        fi
    else
        echo "Go at $go_real is not managed by apt, snap, or /usr/local/go. Skipping."
    fi
else
    echo "Go not found. Skipping."
fi

# --- Rust (only update if already installed) ---
if command -v rustup >/dev/null 2>&1; then
    echo "Rust detected: $(rustc --version)"
    rustup check
    if ! rustup update; then
        echo "rustup update failed (stale component files from a prior interrupted update)."
        echo "Reinstalling toolchain to clear the conflict..."
        active_toolchain="$(rustup show active-toolchain 2>/dev/null | awk '{print $1}')"
        [ -z "$active_toolchain" ] && active_toolchain="stable"
        rustup toolchain uninstall "$active_toolchain"
        rustup toolchain install "$active_toolchain"
    fi
    echo "Rust toolchain updated."
else
    echo "Rust not found. Skipping."
fi

# --- SNMP / net-snmp (only update if already installed) ---
if command -v snmpd >/dev/null 2>&1 || dpkg -s snmpd >/dev/null 2>&1 || command -v snmpget >/dev/null 2>&1; then
    snmp_before="$(dpkg-query -W -f='${Version}' snmpd 2>/dev/null)"
    echo "SNMP detected: snmpd ${snmp_before:-not packaged} / $(snmpget --version 2>&1 | head -n1)"
    snmp_pkgs="$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' snmp snmpd libsnmp-base libsnmp40 libsnmp40t64 2>/dev/null | awk '$1 == "ii" {print $2}')"
    [ -n "$snmp_pkgs" ] && aptg install --only-upgrade -y $snmp_pkgs >/dev/null 2>&1 || true
    snmp_after="$(dpkg-query -W -f='${Version}' snmpd 2>/dev/null)"
    # MIB definitions (non-free snmp-mibs-downloader): refresh only if present
    if command -v download-mibs >/dev/null 2>&1; then
        download-mibs >/dev/null 2>&1 && echo "SNMP MIB files refreshed." || echo "WARNING: download-mibs failed."
    fi
    if [ -n "$snmp_after" ] && [ "$snmp_before" != "$snmp_after" ]; then
        echo "snmpd upgraded: $snmp_before -> $snmp_after"
    fi
    # The package postinst restarts snmpd on upgrade; make sure it is running again
    if systemctl is-enabled --quiet snmpd 2>/dev/null && ! systemctl is-active --quiet snmpd; then
        systemctl restart snmpd >/dev/null 2>&1 && echo "snmpd restarted." || echo "WARNING: snmpd failed to start: journalctl -u snmpd -n 20"
    fi
    # install_snmp.sh also compiles net-snmp from source into /usr/local; that copy
    # is NOT touched by apt and shadows the packaged binaries (stale + unpatched).
    if [ -x /usr/local/sbin/snmpd ] || [ -x /usr/local/bin/snmpget ]; then
        echo "WARNING: source-built net-snmp found in /usr/local ($(/usr/local/bin/snmpget --version 2>&1 | head -n1))."
        echo "  It shadows the apt package and is never updated by this script. To use the"
        echo "  patched distro build: remove /usr/local/{sbin,bin}/snmp* and /usr/local/lib/libnetsnmp*"
        echo "  (or 'make uninstall' in the net-snmp source dir), then run: ldconfig; hash -r"
    fi
    # Security check: default community strings are a classic info-leak/RCE vector
    if grep -qE '^[[:space:]]*(rocommunity|rwcommunity|com2sec).*[[:space:]]public([[:space:]]|$)' /etc/snmp/snmpd.conf 2>/dev/null; then
        echo "WARNING: /etc/snmp/snmpd.conf uses the default 'public' community string - change it,"
        echo "  restrict by source IP, or move to SNMPv3 (net-snmp-create-v3-user)."
    fi
    if grep -qE '^[[:space:]]*rwcommunity' /etc/snmp/snmpd.conf 2>/dev/null; then
        echo "WARNING: snmpd.conf grants read-WRITE community access (rwcommunity)."
    fi
else
    echo "SNMP not installed. Skipping."
fi

# --- ClamAV (upgrade engine, then update definitions, if installed) ---
if command -v freshclam >/dev/null 2>&1; then
    echo "ClamAV detected: $(clamscan --version 2>/dev/null | head -n1)"
    # The ClamAV CDN 403-blocks EOL engine versions (e.g. 0.103.x), so the
    # engine must be current before definitions can download at all.
    clam_before="$(clamscan --version 2>/dev/null | head -n1)"
    aptg install --only-upgrade -y clamav clamav-freshclam clamav-daemon >/dev/null 2>&1 || true
    clam_after="$(clamscan --version 2>/dev/null | head -n1)"
    if [ "$clam_before" != "$clam_after" ]; then
        echo "ClamAV engine upgraded: $clam_after"
        # Clear the CDN cool-down state accumulated by the old blocked engine,
        # otherwise freshclam refuses to retry for up to 24h
        rm -f /var/lib/clamav/freshclam.dat
    fi
    service clamav-freshclam stop >/dev/null 2>&1 || true
    if ! timeout 1800 freshclam; then
        echo "WARNING: ClamAV definition update FAILED - malware signatures are stale."
        if clamscan --version 2>/dev/null | grep -qE '^ClamAV 0\.'; then
            echo "  This engine is end-of-life and the ClamAV CDN refuses it (HTTP 403),"
            echo "  and this OS release's repos carry no newer build. Options:"
            echo "   - Enable Ubuntu Pro esm-apps (free for 5 machines): pro enable esm-apps"
            echo "   - Install the current build: https://www.clamav.net/downloads"
            echo "   - Or upgrade the OS release: do-release-upgrade"
        fi
    fi
    service clamav-freshclam start >/dev/null 2>&1 || true
    # clamd only loads signatures/engine at start; reload so the new ones apply
    systemctl is-active --quiet clamav-daemon && systemctl restart clamav-daemon >/dev/null 2>&1 || true
else
    echo "ClamAV not found. Skipping."
    echo "  To install: apt install -y clamav clamav-freshclam"
fi

# --- rkhunter (only update if already installed) ---
if command -v rkhunter >/dev/null 2>&1; then
    echo "rkhunter detected: $(rkhunter --version | head -n1)"
    # Ubuntu ships WEB_CMD="/bin/false" by default, which rkhunter 1.4.6 mis-flags
    # as "Invalid WEB_CMD configuration option: Relative pathname" despite being absolute.
    if [ -f /etc/rkhunter.conf ] && grep -qE '^WEB_CMD=' /etc/rkhunter.conf; then
        sed -i 's|^WEB_CMD=.*|WEB_CMD=""|' /etc/rkhunter.conf
        echo "Fixed rkhunter WEB_CMD config option."
    fi
    # rkhunter fetches its data files with wget/curl; with neither installed,
    # or with mirror updating disabled (Ubuntu/Debian default), every file shows
    # "Update failed" / mirrors.dat "Skipped".
    command -v wget >/dev/null 2>&1 || command -v curl >/dev/null 2>&1 || aptg install -y wget
    rkh_set() {  # rkh_set KEY VALUE: replace the active line, else append
        if grep -qE "^[[:space:]]*$1=" /etc/rkhunter.conf; then
            sed -i "s|^[[:space:]]*$1=.*|$1=$2|" /etc/rkhunter.conf
        else
            echo "$1=$2" >> /etc/rkhunter.conf
        fi
    }
    if [ -f /etc/rkhunter.conf ]; then
        rkh_set UPDATE_MIRRORS 1
        rkh_set MIRRORS_MODE 0
    fi
    rkh_out="$(timeout 900 rkhunter --update --nocolors 2>&1)"; rkh_rc=$?
    echo "$rkh_out"
    # rkhunter --update exit codes: 0 = updated, 1 = no update available (fine), 2 = failed
    if [ "$rkh_rc" -ge 2 ] || echo "$rkh_out" | grep -q 'Update failed'; then
        echo "WARNING: rkhunter data update failed. Last log lines:"
        tail -n 15 /var/log/rkhunter.log 2>/dev/null | sed 's/^/    /'
        echo "  Test connectivity: curl -sI https://rkhunter.sourceforge.net/ | head -n1"
        echo "  Note: Debian/Ubuntu's rkhunter 1.4.6 is unmaintained upstream; if the"
        echo "  data files still will not update, the packaged data is simply current enough"
        echo "  and the failure is harmless to --propupd/--check."
    fi
    rkhunter --propupd
else
    echo "rkhunter not found. Skipping."
    echo "  To install: apt install -y rkhunter"
fi

# --- Linux Malware Detect / maldet (only update signatures if already installed) ---
if command -v maldet >/dev/null 2>&1; then
    echo "maldet detected: $(maldet --version 2>/dev/null | head -n1)"
    timeout 900 maldet -u || echo "WARNING: maldet signature update failed or timed out."
else
    echo "maldet not found. Skipping."
    echo "  To install: curl -fsSL https://www.rfxn.com/downloads/maldetect-current.tar.gz -o /tmp/maldetect-current.tar.gz && tar -xzf /tmp/maldetect-current.tar.gz -C /tmp && cd /tmp/maldetect-*/ && ./install.sh"
fi

# --- Microcode + platform firmware (any physical machine; skipped in VMs) ---
product_name="$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)"
sys_vendor="$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)"
cpu_model="$(grep -m1 '^model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2-)"
cpu_vendor="$(grep -m1 '^vendor_id' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | tr -d ' ')"
if [ "$(systemd-detect-virt 2>/dev/null || echo none)" = "none" ]; then
    # CPU microcode + GPU/NPU/NIC device firmware ship via these apt packages
    case "$cpu_vendor" in
        AuthenticAMD)
            echo "AMD CPU detected:$cpu_model"
            aptg install -y amd64-microcode linux-firmware
            ;;
        GenuineIntel)
            echo "Intel CPU detected:$cpu_model"
            # thermald: Intel thermal management; reduces throttling on
            # small-form-factor boxes (NUCs, mini PCs); idle elsewhere
            aptg install -y intel-microcode linux-firmware thermald
            systemctl enable --now thermald >/dev/null 2>&1 || true
            ;;
    esac

    # Model-specific notes
    if echo "$product_name" | grep -qi "DGX Spark"; then
        echo "NVIDIA DGX Spark (GB10) detected: $product_name"
    fi
    if echo "$cpu_model" | grep -qiE "Strix Halo|Ryzen AI Max"; then
        echo "AMD Strix Halo detected:$cpu_model"
    fi
    if echo "$product_name $sys_vendor" | grep -qi "NUC"; then
        echo "Intel/ASUS NUC detected: $sys_vendor $product_name"
        echo "  BIOS/ME/Thunderbolt firmware is fully covered via LVFS below."
    fi
    if echo "$sys_vendor" | grep -qi "Dell"; then
        echo "Dell system detected: $sys_vendor $product_name"
        echo "  BIOS/iDRAC/NIC firmware is checked via LVFS below. For complete"
        echo "  PowerEdge coverage (PERC, backplane, PSU) also consider Dell"
        echo "  System Update (dsu) from linux.dell.com/repo/hardware/dsu/"
    fi

    # Raspberry Pi: GPU/WiFi/BT firmware ships via a distro-specific package;
    # bootloader EEPROM updates exist on Pi 4/5 only (Pi 3 boot firmware is
    # part of the packages below, covered by the normal apt upgrade)
    pi_model="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || true)"
    if echo "$pi_model" | grep -qi "Raspberry Pi"; then
        echo "Raspberry Pi detected: $pi_model"
        aptg install -y raspi-firmware 2>/dev/null \
            || aptg install -y linux-firmware-raspi 2>/dev/null \
            || echo "No Raspberry Pi firmware package found in the configured repos."
        if command -v rpi-eeprom-update >/dev/null 2>&1; then
            rpi-eeprom-update -a || true
        fi
    fi

    # Platform firmware (BIOS/UEFI, EC, SSD, docks, etc.) via fwupd + LVFS.
    # Interactively prompts [Y/n] with a 120s timeout; in non-interactive (cron)
    # runs, applies automatically unless FW_AUTO_UPDATE=false is set.
    command -v fwupdmgr >/dev/null 2>&1 || aptg install -y fwupd
    if command -v fwupdmgr >/dev/null 2>&1; then
        # fwupdmgr talks to the fwupd daemon; it is socket-activated normally
        # but may be stopped/masked on minimal or freshly-installed systems.
        systemctl unmask fwupd.service >/dev/null 2>&1 || true
        systemctl start fwupd.service >/dev/null 2>&1 || true
        echo "Running: fwupdmgr refresh --force"
        timeout 600 fwupdmgr refresh --force || echo "WARNING: could not refresh LVFS metadata (offline, or LVFS remote disabled: fwupdmgr enable-remote lvfs)."
        echo "Running: fwupdmgr get-updates"
        # Exit code is the reliable signal: 0 = updates available,
        # 2 = nothing to do. Anything else = error. (Output text varies
        # by fwupd version and language.)
        # (timeout exits 124 on a hang: falls into the "failed" branch below)
        timeout 600 fwupdmgr get-updates --no-reboot-check
        fw_rc=$?
        if [ "$fw_rc" -eq 0 ]; then
            fw_apply="no"
            if [ -t 0 ]; then
                printf "Firmware updates are available above. Install them now? [Y/n] "
                read -r -t 120 fw_answer || fw_answer="y"
                case "$fw_answer" in [Nn]*) ;; *) fw_apply="yes" ;; esac
            elif [ "${FW_AUTO_UPDATE:-true}" = "true" ]; then
                echo "Non-interactive run: applying firmware updates (set FW_AUTO_UPDATE=false to disable)."
                fw_apply="yes"
            else
                echo "Firmware updates available; FW_AUTO_UPDATE=false so not applying. Run: fwupdmgr update"
            fi
            if [ "$fw_apply" = "yes" ]; then
                echo "Running: fwupdmgr update"
                # -y answers confirmations; --no-reboot-check stops fwupdmgr
                # from prompting to reboot (we only print a notice below).
                if timeout 1800 fwupdmgr update -y --no-reboot-check; then
                    touch /var/run/reboot-required
                    echo "fwupdmgr update" >> /var/run/reboot-required.pkgs
                    echo "***********************************************************************"
                    echo "***  REBOOT REQUIRED to apply the firmware update(s) just installed. ***"
                    echo "***********************************************************************"
                else
                    echo "WARNING: fwupdmgr update failed (see output above)."
                fi
            else
                echo "Skipping firmware install."
            fi
        elif [ "$fw_rc" -eq 2 ]; then
            echo "Firmware is up to date (no updates available)."
        else
            echo "WARNING: fwupdmgr get-updates failed (exit $fw_rc). Check: fwupdmgr get-devices"
        fi
    else
        echo "fwupdmgr install failed. Skipping firmware checks."
    fi
fi

# --- AMD ROCm (only report version if already installed) ---
if command -v rocminfo >/dev/null 2>&1; then
    rocm_version="$(cat /opt/rocm/.info/version 2>/dev/null)"
    if [ -z "$rocm_version" ]; then
        rocm_version="$(dpkg -l 2>/dev/null | awk '/rocm-core/{print $3}')"
    fi
    echo "ROCm detected: ${rocm_version:-unknown version}"
else
    echo "ROCm not found. Skipping."
fi

# --- Ollama (only update binary + models if already installed) ---
if command -v ollama >/dev/null 2>&1; then
    ollama_current="$(ollama --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)"
    echo "Ollama detected: $ollama_current"
    ollama_latest="$(curl -fsSL https://api.github.com/repos/ollama/ollama/releases/latest 2>/dev/null | grep -m1 '"tag_name"' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)"
    if [ -z "$ollama_latest" ]; then
        echo "Could not check latest Ollama version (GitHub API unreachable). Skipping binary update."
    elif [ "$ollama_current" = "$ollama_latest" ]; then
        echo "Ollama already up to date ($ollama_current)."
    else
        echo "Updating Ollama: $ollama_current -> $ollama_latest"
        curl -fsSL https://ollama.com/install.sh | sh
    fi
    echo "Updating installed Ollama models..."
    # Compare each model's digest (ID column) before/after the pull so the log
    # states explicitly whether the model was updated or already current.
    ollama list 2>/dev/null | tail -n +2 | awk '{print $1, $2}' | while read -r model old_digest; do
        [ -z "$model" ] && continue
        case "$model" in
            *:cloud) echo "Skipping cloud-hosted model (not pullable): $model"; continue ;;
        esac
        if ollama pull "$model" </dev/null; then
            new_digest="$(ollama list 2>/dev/null | awk -v m="$model" '$1 == m {print $2}')"
            if [ -n "$new_digest" ] && [ "$old_digest" != "$new_digest" ]; then
                echo "UPDATED: $model ($old_digest -> $new_digest)"
            else
                echo "Already current: $model ($old_digest)"
            fi
        else
            echo "WARNING: failed to pull $model"
        fi
    done
else
    echo "Ollama not found. Skipping."
    echo "  To install: curl -fsSL https://ollama.com/install.sh | sh"
fi

# --- llama.cpp (only update if already installed) ---
echo "-----------------------------------------------------------------------"
llama_bin="$(command -v llama-server || command -v llama-cli)"
if [ -n "$llama_bin" ]; then
    llama_bin="$(readlink -f "$llama_bin")"
    echo "llama.cpp detected: $llama_bin"
    # Format varies by release (e.g. "version: 0.5.0-dev (build 1, commit cee37ff)"
    # or "version: 6789 (abc1234)"), so print the line as-is rather than parsing it.
    echo "llama.cpp version: $("$llama_bin" --version 2>&1 | grep -m1 '^version:' | sed 's/^version: *//')"
    echo "  To check the version yourself, run: $llama_bin --version"
    # Locate the source checkout the binary was built from (build/bin/<exe>)
    # or fall back to standard install locations (e.g. /opt/llama.cpp when
    # binaries were copied into /usr/local/bin/).
    llama_src="$(dirname "$llama_bin")"
    while [ "$llama_src" != "/" ] && [ ! -d "$llama_src/.git" ]; do
        llama_src="$(dirname "$llama_src")"
    done
    if [ ! -d "$llama_src/.git" ]; then
        for cand_src in /opt/llama.cpp /root/llama.cpp /home/*/llama.cpp; do
            if [ -d "$cand_src/.git" ]; then llama_src="$cand_src"; break; fi
        done
    fi
    if [ -d "$llama_src/.git" ]; then
        # Git checkout: compare commits against upstream (no GitHub API / rate
        # limit, and no reliance on the build number, which is 0 when the
        # build ran as a user that git considers a "dubious owner" of the repo).
        # Run git/cmake as the checkout's owner so git trusts it and the build
        # directory keeps its ownership.
        llama_owner="$(stat -c %U "$llama_src" 2>/dev/null || echo root)"
        llama_run() {
            if [ "$llama_owner" != "root" ]; then sudo -H -u "$llama_owner" "$@"; else "$@"; fi
        }
        echo "Checking for llama.cpp update..."
        llama_run timeout 600 git -C "$llama_src" fetch --quiet 2>/dev/null || true
        llama_head="$(llama_run git -C "$llama_src" rev-parse HEAD 2>/dev/null)"
        llama_upstream="$(llama_run git -C "$llama_src" rev-parse '@{u}' 2>/dev/null || true)"
        if [ -z "$llama_upstream" ]; then
            # Shallow/detached clones (e.g. from install_llama_cpp_ubuntu24.04.sh)
            llama_upstream="$(llama_run git -C "$llama_src" ls-remote origin refs/heads/master 2>/dev/null | awk '{print $1}')"
        fi
        echo "llama.cpp checkout: $llama_src (owner $llama_owner), commit ${llama_head:0:9}"
        if [ -z "$llama_head" ] || [ -z "$llama_upstream" ]; then
            echo "Could not compare llama.cpp against upstream (fetch failed or no tracking branch). Skipping update."
        elif [ "$llama_head" = "$llama_upstream" ]; then
            echo "llama.cpp already up to date (${llama_head:0:9})."
        else
            echo "Updating llama.cpp: ${llama_head:0:9} -> ${llama_upstream:0:9} (rebuilding $llama_src)"
            # Pull (or shallow fetch+reset when detached); reuse existing CMakeCache
            # when present so Ninja/static/CUDA/Vulkan SDK flags are preserved.
            llama_pull_ok=0
            if llama_run git -C "$llama_src" rev-parse '@{u}' >/dev/null 2>&1; then
                llama_run git -C "$llama_src" pull --ff-only && llama_pull_ok=1
            else
                llama_run git -C "$llama_src" fetch --depth=1 origin master \
                    && llama_run git -C "$llama_src" reset --hard FETCH_HEAD && llama_pull_ok=1
            fi
            llama_cfg_ok=0
            if [ "$llama_pull_ok" -eq 1 ]; then
                if [ -f "$llama_src/build/CMakeCache.txt" ]; then
                    llama_cfg_ok=1
                else
                    llama_run cmake -S "$llama_src" -B "$llama_src/build" && llama_cfg_ok=1
                fi
            fi
            if [ "$llama_cfg_ok" -eq 1 ] && llama_run cmake --build "$llama_src/build" --config Release -j"$(nproc)"; then
                # If installed into /usr/local/bin (copied, not symlinked), atomically replace
                if [ "$(dirname "$llama_bin")" = "/usr/local/bin" ]; then
                    for lf in "$llama_src"/build/bin/llama-*; do
                        [ -f "$lf" ] && [ -x "$lf" ] || continue
                        lname="$(basename "$lf")"
                        install -m 755 "$lf" "/usr/local/bin/.$lname.new" \
                            && mv -f "/usr/local/bin/.$lname.new" "/usr/local/bin/$lname"
                    done
                fi
                echo "llama.cpp rebuilt. Restart any running llama-server for it to take effect."
            else
                echo "WARNING: llama.cpp update failed."
            fi
        fi
    elif command -v brew >/dev/null 2>&1 && brew list llama.cpp >/dev/null 2>&1; then
        echo "Updating llama.cpp via Homebrew..."
        brew_owner="$(stat -c %U "$(command -v brew)" 2>/dev/null || echo root)"
        if [ "$brew_owner" != "root" ]; then
            sudo -H -u "$brew_owner" brew upgrade llama.cpp || echo "WARNING: llama.cpp update failed."
        else
            brew upgrade llama.cpp || echo "WARNING: llama.cpp update failed."
        fi
    else
        echo "No git checkout or package manager install found for llama.cpp."
        echo "  Update manually: https://github.com/ggml-org/llama.cpp/releases"
    fi
else
    echo "llama.cpp not found. Skipping."
fi
echo "-----------------------------------------------------------------------"

# --- vLLM (only update if already installed) ---
# vLLM normally lives in a venv (DGX Spark: ~/vllm-install/.vllm), and a venv's
# bin/ is not on root's PATH under sudo/cron - so 'command -v vllm' alone misses
# it. Search PATH first, then the usual venv locations.
vllm_bin=""
if command -v vllm >/dev/null 2>&1; then
    vllm_bin="$(readlink -f "$(command -v vllm)")"
else
    vllm_homes=()
    [ -n "${VLLM_VENV:-}" ] && vllm_homes+=("$VLLM_VENV")
    [ -n "${SUDO_USER:-}" ] && vllm_homes+=("$(getent passwd "$SUDO_USER" | cut -d: -f6)/vllm-install/.vllm")
    for vllm_home in /home/*/vllm-install/.vllm /root/vllm-install/.vllm /opt/vllm/.vllm /opt/vllm-install/.vllm; do
        vllm_homes+=("$vllm_home")
    done
    for vllm_venv in "${vllm_homes[@]}"; do
        if [ -x "$vllm_venv/bin/python" ] && [ -x "$vllm_venv/bin/vllm" ]; then
            vllm_bin="$vllm_venv/bin/vllm"
            break
        fi
    done
fi

if [ -n "$vllm_bin" ]; then
    vllm_dir="$(dirname "$vllm_bin")"
    # Use the interpreter belonging to vllm (venv-safe): the venv's python,
    # else the entry script's shebang.
    vllm_python="$vllm_dir/python"
    [ -x "$vllm_python" ] || vllm_python="$(head -n1 "$vllm_bin" 2>/dev/null | sed -n 's|^#!||p' | awk '{print $1}')"
    [ -x "$vllm_python" ] || vllm_python="$(command -v python3)"
    # Version from package metadata: 'vllm --version' imports torch/CUDA and
    # is slow or fails when the GPU is busy/unavailable.
    vllm_current="$("$vllm_python" -c 'import importlib.metadata as m; print(m.version("vllm"))' 2>/dev/null)"
    echo "vLLM detected: ${vllm_current:-unknown} ($vllm_bin)"
    vllm_latest="$(curl -fsSL https://pypi.org/pypi/vllm/json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["info"]["version"])' 2>/dev/null)"
    # Run pip as the venv's owner so files in the venv are not turned root-owned
    # (a root-owned file in the user's venv breaks their later updates)
    vllm_owner="$(stat -c %U "$vllm_dir" 2>/dev/null || echo root)"
    vllm_run() {
        if [ "$vllm_owner" != "root" ] && [ "$(id -u)" -eq 0 ]; then sudo -H -u "$vllm_owner" "$@"; else "$@"; fi
    }
    # Upgrade pip in the vLLM venv first, on every run (even when vLLM itself is
    # current): an old pip prints "[notice] A new release of pip is available"
    # and its older resolver can pick worse versions for the vLLM upgrade below.
    # Only pip is upgraded here, so the pinned torch is not touched.
    vllm_pip_before="$("$vllm_python" -m pip --version 2>/dev/null | awk '{print $2}')"
    if vllm_run timeout 300 "$vllm_python" -m pip install --quiet --disable-pip-version-check --upgrade pip >/dev/null 2>&1; then
        vllm_pip_after="$("$vllm_python" -m pip --version 2>/dev/null | awk '{print $2}')"
        [ "$vllm_pip_before" != "$vllm_pip_after" ] && echo "pip in the vLLM venv upgraded: ${vllm_pip_before:-?} -> ${vllm_pip_after:-?}"
    else
        echo "WARNING: could not upgrade pip in the vLLM venv ($vllm_dir)."
    fi
    if [ -z "$vllm_latest" ]; then
        echo "Could not check latest vLLM version (PyPI unreachable). Skipping update."
    elif [ "$vllm_current" = "$vllm_latest" ]; then
        echo "vLLM already up to date ($vllm_current)."
    elif [ -n "$vllm_current" ] && [ "$(printf '%s\n%s\n' "$vllm_current" "$vllm_latest" | sort -V | tail -n1)" = "$vllm_current" ]; then
        echo "vLLM $vllm_current is newer than the latest PyPI release ($vllm_latest). Skipping."
    else
        echo "Updating vLLM: ${vllm_current:-unknown} -> $vllm_latest"
        # SAFETY: on DGX Spark/GB10 the venv holds NVIDIA's aarch64+CUDA torch,
        # which PyPI does not carry. A plain 'pip install -U vllm' replaces it
        # with a CPU/blind build and the box loses its GPU. So: pin torch & co to
        # what is installed (pip fails cleanly if the new vLLM needs a different
        # torch), snapshot the environment, and roll back if the GPU check fails.
        vllm_tmp="$(mktemp -d)"
        chmod 755 "$vllm_tmp"
        vllm_run "$vllm_python" -m pip freeze > "$vllm_tmp/before.txt" 2>/dev/null
        grep -iE '^(torch|torchvision|torchaudio|triton)==' "$vllm_tmp/before.txt" > "$vllm_tmp/constraints.txt"
        chmod 644 "$vllm_tmp"/*.txt
        vllm_probe='import torch,vllm,sys; sys.exit(0 if torch.cuda.is_available() else 3)'
        had_gpu=0
        vllm_run "$vllm_python" -c "$vllm_probe" >/dev/null 2>&1 && had_gpu=1
        if vllm_run "$vllm_python" -m pip install --disable-pip-version-check --upgrade vllm -c "$vllm_tmp/constraints.txt"; then
            vllm_new="$("$vllm_python" -c 'import importlib.metadata as m; print(m.version("vllm"))' 2>/dev/null)"
            # Only require a working GPU after the upgrade if it worked before
            # (a busy/driver-down box shouldn't trigger a pointless rollback)
            if [ -n "$vllm_new" ] && [ "$vllm_new" = "$vllm_current" ]; then
                # pip succeeds but keeps the installed version when the newest
                # vLLM that fits the torch pin is the one already installed.
                echo "vLLM stays at $vllm_current: $vllm_latest needs a different torch than the pinned one."
                echo "  To move to $vllm_latest, run install_ai_spark_vllm.sh (upgrades a copy of the venv, verifies the GPU)."
            elif [ "$had_gpu" -eq 1 ] && ! vllm_run "$vllm_python" -c "$vllm_probe" >/dev/null 2>&1; then
                echo "WARNING: vLLM upgraded but torch/CUDA check FAILED. Rolling back to ${vllm_current:-previous versions}."
                vllm_run "$vllm_python" -m pip install --force-reinstall --no-deps -r "$vllm_tmp/before.txt" \
                    || echo "ERROR: rollback failed. Rebuild with: ./install_ai_spark_vllm.sh (FORCE_VLLM_REINSTALL=true)"
            else
                echo "vLLM updated: ${vllm_current:-unknown} -> ${vllm_new:-?}. Restart running vLLM servers to use it."
            fi
        else
            echo "WARNING: vLLM update failed or was blocked by the torch pin; the existing install is unchanged."
            echo "  A new vLLM that needs a newer torch must go through install_ai_spark_vllm.sh,"
            echo "  which upgrades a copy of the venv, verifies the GPU, and restores on failure."
        fi
        rm -rf "$vllm_tmp"
    fi
else
    echo "vLLM not found (not on PATH, none in ~/vllm-install/.vllm). Skipping."
    echo "  Set VLLM_VENV=/path/to/venv to point this script at a custom location."
fi

# --- TensorFold native CLI (only update if already installed) ---
# https://tensorfold.dev/#install - the website installer puts the CLI under the
# installing user's ~/.tensorfold (PATH set by ~/.tensorfold/env), which is not
# on root's PATH under sudo/cron. So search PATH, then every ~/.tensorfold.
# There is no apt repo and no documented Linux upgrade command; the installer
# fetches the latest stable release (and verifies its signature + checksum), so
# re-running it as the install's owner is the upgrade. Requirements from the
# docs: glibc 2.28+, OpenSSL 3 with Ed25519, curl, tar. Manual archive installs
# (tensorfold-native) are only reported, never touched.
echo "-----------------------------------------------------------------------"
tf_bins=()
if command -v tensorfold >/dev/null 2>&1; then
    tf_bins+=("$(readlink -f "$(command -v tensorfold)")")
fi
for tf_cand in /root/.tensorfold/bin/tensorfold /home/*/.tensorfold/bin/tensorfold; do
    [ -x "$tf_cand" ] && tf_bins+=("$(readlink -f "$tf_cand")")
done
if [ "${#tf_bins[@]}" -gt 0 ]; then
    tf_glibc="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}')"
    tf_ossl="$(openssl version 2>/dev/null | awk '{print $2}')"
    tf_ok=1
    if [ -n "$tf_glibc" ] && [ "$(printf '%s\n%s\n' 2.28 "$tf_glibc" | sort -V | head -n1)" != "2.28" ]; then
        echo "TensorFold needs glibc 2.28+ (this system has $tf_glibc). Skipping update."; tf_ok=0
    fi
    case "$tf_ossl" in
        3.*) ;;
        *) echo "TensorFold's installer needs OpenSSL 3 (found: ${tf_ossl:-none}). Skipping update."; tf_ok=0 ;;
    esac
    # Download the installer once; run it per install owner so files in their
    # ~/.tensorfold are not turned root-owned. Never pipe a partial download to sh.
    tf_tmp=""
    if [ "$tf_ok" -eq 1 ]; then
        tf_tmp="$(mktemp -d)"
        chmod 755 "$tf_tmp"
        if curl -fsSL -m 120 -o "$tf_tmp/install.sh" https://tensorfold.dev/install.sh && [ -s "$tf_tmp/install.sh" ]; then
            chmod 644 "$tf_tmp/install.sh"
        else
            echo "WARNING: could not download the TensorFold installer. Skipping update."; tf_ok=0
        fi
    fi
    printf '%s\n' "${tf_bins[@]}" | sort -u | while IFS= read -r tf_bin; do
        tf_owner="$(stat -c %U "$tf_bin" 2>/dev/null || echo root)"
        tf_home="$(getent passwd "$tf_owner" | cut -d: -f6)"
        tf_run() {
            if [ "$tf_owner" != "root" ]; then sudo -H -u "$tf_owner" "$@"; else "$@"; fi
        }
        tf_before="$(tf_run timeout 30 "$tf_bin" --version 2>/dev/null | head -n1)"
        echo "TensorFold detected: ${tf_before:-unknown version} ($tf_bin, owner $tf_owner)"
        if [ "$tf_ok" -ne 1 ]; then
            continue
        fi
        if [ -z "$tf_home" ] || [ "$tf_bin" != "$(readlink -f "$tf_home/.tensorfold/bin/tensorfold" 2>/dev/null)" ]; then
            echo "  Not a website-installer install (not in ~$tf_owner/.tensorfold); update it manually:"
            echo "  https://tensorfold.dev/#install"
            continue
        fi
        echo "Updating TensorFold for $tf_owner (installer picks the latest stable release)..."
        if tf_run env HOME="$tf_home" timeout 900 sh "$tf_tmp/install.sh" </dev/null; then
            tf_after="$(tf_run timeout 30 "$tf_bin" --version 2>/dev/null | head -n1)"
            if [ "$tf_before" = "$tf_after" ]; then
                echo "TensorFold already up to date (${tf_after:-unknown})."
            else
                echo "TensorFold updated: ${tf_before:-unknown} -> ${tf_after:-unknown}"
            fi
        else
            echo "WARNING: TensorFold update failed or timed out; the existing install is unchanged."
        fi
    done
    [ -n "$tf_tmp" ] && rm -rf "$tf_tmp"
fi
if command -v tensorfold-native >/dev/null 2>&1; then
    echo "TensorFold archive install found: $(command -v tensorfold-native) ($(timeout 30 tensorfold-native --version 2>/dev/null | head -n1))"
    echo "  Archive installs are not auto-updated; download a new archive from https://tensorfold.dev/#install"
fi
[ "${#tf_bins[@]}" -eq 0 ] && ! command -v tensorfold-native >/dev/null 2>&1 && echo "TensorFold not found. Skipping."

# --- TLS certificates & security housekeeping ---
echo "-----------------------------------------------------------------------"
# Let's Encrypt / certbot: renew anything within 30 days of expiry (no-op otherwise)
if command -v certbot >/dev/null 2>&1; then
    echo "certbot detected: renewing certificates due for renewal..."
    timeout 900 certbot renew --quiet --no-random-sleep-on-renew || echo "WARNING: certbot renew reported errors or timed out (see /var/log/letsencrypt/letsencrypt.log)."
    certbot certificates 2>/dev/null | grep -E 'Certificate Name|Expiry Date' | sed 's/^/    /'
fi
# Java keeps its own copy of the CA store (rebuilt from the system store by this hook)
if [ -x /etc/ca-certificates/update.d/jks-keystore ] || dpkg -s ca-certificates-java >/dev/null 2>&1; then
    aptg install --only-upgrade -y ca-certificates-java >/dev/null 2>&1 || true
fi
# Snap / Flatpak / Homebrew apps bundle their own libraries and CA stores
command -v snap >/dev/null 2>&1 && { echo "Refreshing snaps..."; timeout 1800 snap refresh || true; }
command -v flatpak >/dev/null 2>&1 && { echo "Updating flatpaks..."; timeout 1800 flatpak update -y --noninteractive || true; }
if command -v brew >/dev/null 2>&1; then
    brew_owner="$(stat -c %U "$(command -v brew)" 2>/dev/null || echo root)"
    if [ "$brew_owner" != "root" ]; then
        echo "Updating Homebrew (as $brew_owner)..."
        sudo -H -u "$brew_owner" timeout 1800 brew update && sudo -H -u "$brew_owner" timeout 1800 brew upgrade || true
    fi
fi
# Tailscale status check (package itself is updated by apt above)
if command -v tailscale >/dev/null 2>&1; then
    echo "Tailscale detected: $(tailscale version 2>/dev/null | head -n1)"
    ts_state="$(tailscale status --json 2>/dev/null | grep -oE '"BackendState": *"[^"]+"' | head -n1 | cut -d'"' -f4)"
    [ -n "$ts_state" ] && [ "$ts_state" != "Running" ] && echo "WARNING: Tailscale state is '$ts_state' (check: tailscale status)."
fi
# Unattended security updates should stay enabled between runs of this script
if dpkg -s unattended-upgrades >/dev/null 2>&1 && ! grep -qs 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades; then
    echo "Enabling unattended security upgrades (/etc/apt/apt.conf.d/20auto-upgrades)."
    printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' > /etc/apt/apt.conf.d/20auto-upgrades
fi
# Kernel livepatch status (Ubuntu Pro)
command -v canonical-livepatch >/dev/null 2>&1 && canonical-livepatch status 2>/dev/null | head -n 5
# Services still running old libraries after the upgrade (needs restart, not reboot)
if command -v needrestart >/dev/null 2>&1; then
    needrestart -b 2>/dev/null | grep -E '^NEEDRESTART-(KSTA|SVC)' | sed 's/^/    /'
fi
# Python venvs carry their OWN CA bundle (certifi) that the system store never
# touches. Refresh certifi (+ pip) in every venv found, as the venv's owner. Only
# these two packages are upgraded - never the venv's other deps (e.g. the DGX
# Spark vLLM venv holds a pinned NVIDIA torch that a blanket upgrade would break).
echo "Refreshing certifi + pip in Python venvs..."
while IFS= read -r venv_cfg; do
    venv_dir="$(dirname "$venv_cfg")"
    venv_py="$venv_dir/bin/python"
    [ -x "$venv_py" ] || continue
    venv_owner="$(stat -c %U "$venv_dir" 2>/dev/null || echo root)"
    venv_run() {
        if [ "$venv_owner" != "root" ]; then sudo -H -u "$venv_owner" "$@"; else "$@"; fi
    }
    venv_before="$(venv_run "$venv_py" -c 'import certifi; print(certifi.__version__)' 2>/dev/null)"
    timeout 300 bash -c '
        if [ "$1" != "root" ]; then exec sudo -H -u "$1" "$2" -m pip install --quiet --disable-pip-version-check --upgrade pip certifi; else exec "$2" -m pip install --quiet --disable-pip-version-check --upgrade pip certifi; fi
    ' _ "$venv_owner" "$venv_py" >/dev/null 2>&1 \
        || { echo "  $venv_dir: pip/certifi upgrade failed (skipped)"; continue; }
    venv_after="$(venv_run "$venv_py" -c 'import certifi; print(certifi.__version__)' 2>/dev/null)"
    echo "  $venv_dir: certifi ${venv_before:-none} -> ${venv_after:-?}"
done < <(find /home /root /opt /srv -maxdepth 5 -name pyvenv.cfg -not -path '*/site-packages/*' 2>/dev/null)

# --- Language runtimes: remove distrusted CAs from their own trust stores ---
# Cleaning the system store (above) only protects code that READS it. Several
# runtimes ship their own copy of Mozilla's roots, which lag behind or are
# compiled in. Each is handled here, using the same blocklist ($ca_block_fps /
# $ca_block_names from the CA trust store section):
#   Python  - certifi/cacert.pem in every venv, system pip, conda, and pip's own
#             vendored copy (pip/_vendor/certifi), plus botocore/httplib2 bundles:
#             blocked certs are removed from the file. Runs AFTER the certifi
#             upgrade above, which would otherwise bring them back.
#             REQUESTS_CA_BUNDLE points 'requests' at the system store.
#   pip     - pip 24.2+ verifies with the system store (truststore); older pip uses
#             its vendored certifi (cleaned above). A custom 'pip config' cert
#             file is cleaned too.
#   Node.js - roots are compiled into the node binary and can't be edited.
#   npm/pnpm  NODE_OPTIONS=--use-openssl-ca + SSL_CERT_FILE make node (and npm,
#             pnpm, npx, which run on it) use the cleaned system store instead.
#             A custom 'npm config cafile' bundle is cleaned too.
#   Go      - crypto/x509 reads /etc/ssl/certs on Linux: covered by the system
#             store. (Only binaries built with x509roots/fallback AND no system
#             store would differ.)
#   Rust    - cargo/rustup (curl / rustls-platform-verifier) use the system
#             store. Programs compiled with webpki-roots embed their own roots;
#             they need a rebuild against a newer webpki-roots.
#   Java    - every JDK cacerts, handled in the CA trust store section.
#   Others  - curl, wget, git, Ruby, PHP, Perl link system OpenSSL/GnuTLS: covered.
#             Docker images ship their own stores; rebuild/pull to update them.
# Env vars go in /etc/profile.d/ca-system-trust.sh (login shells). systemd
# services and cron jobs don't read it; add the same variables there with
# Environment= if needed. CA_FORCE_SYSTEM_STORE=false skips the env file.
ca_scrub_pem() {  # ca_scrub_pem <file>: drop blocked certs (+ their comment headers)
    local f="$1" d i blk out removed=0 sum
    sum="$(sha256sum "$f" 2>/dev/null | awk '{print $1}')"
    # Many venvs share the same certifi release; scan each distinct file only once.
    grep -qxF "$sum" "$ca_state/clean-bundles.txt" 2>/dev/null && return 0
    d="$(mktemp -d)"; out="$d/out"; : > "$out"
    awk -v d="$d" 'BEGIN{n=1; f=d "/b1"} {print > f} /-END CERTIFICATE-/{close(f); n++; f=d "/b" n}' "$f"
    i=1
    while [ -f "$d/b$i" ]; do
        blk="$d/b$i"
        if grep -q -- '-BEGIN CERTIFICATE-' "$blk" \
            && ca_is_blocked "$(ca_fp "$blk")" "$(grep -E '^# (Issuer|Subject|Label)' "$blk") $(openssl x509 -in "$blk" -noout -subject 2>/dev/null)"; then
            removed=$((removed + 1))
        else
            cat "$blk" >> "$out"
        fi
        i=$((i + 1))
    done
    if [ "$removed" -gt 0 ] && grep -q -- '-BEGIN CERTIFICATE-' "$out"; then
        cp -p "$f" "/var/backups/ca-distrusted/$(echo "$f" | tr '/' '_').bak-$(date +%Y%m%d%H%M%S)"
        cat "$out" > "$f"   # cat (not mv) keeps the file's owner and permissions
        echo "  Removed $removed blocked CA(s) from $f"
        sum="$(sha256sum "$f" | awk '{print $1}')"
    fi
    echo "$sum" >> "$ca_state/clean-bundles.txt"
    rm -rf "$d"
}
if command -v openssl >/dev/null 2>&1 && [ -s "$ca_block_fps" -o -s "$ca_block_names" ]; then
    echo "Removing distrusted CAs from bundled runtime trust stores (Python/certifi, pip, conda, npm, ...)..."
    : > "$ca_state/clean-bundles.txt"
    # Regular files only: Debian's python3-certifi symlinks to the system bundle.
    # -xdev: don't wander into network/backup mounts.
    timeout 600 find /home /root /opt /srv /usr/local /usr/lib /usr/share -xdev -type f \
        \( -name cacert.pem -o -path '*httplib2*/cacerts.txt' \) 2>/dev/null \
        | while IFS= read -r ca_bundle; do ca_scrub_pem "$ca_bundle"; done
    # Custom CA files configured for npm or pip (for root and the sudo user)
    for ca_u in root ${SUDO_USER:-}; do
        [ -n "$ca_u" ] || continue
        if command -v npm >/dev/null 2>&1; then
            ca_f="$(sudo -H -u "$ca_u" npm config get cafile 2>/dev/null)"
            [ -f "$ca_f" ] && ca_scrub_pem "$ca_f"
            [ "$(sudo -H -u "$ca_u" npm config get strict-ssl 2>/dev/null)" = "false" ] \
                && echo "WARNING: npm strict-ssl=false for $ca_u: certificates are NOT verified (npm config delete strict-ssl)."
        fi
        if command -v pip3 >/dev/null 2>&1; then
            ca_f="$(sudo -H -u "$ca_u" pip3 config list 2>/dev/null | grep -E '\.cert=' | head -n1 | cut -d= -f2- | tr -d "'\"")"
            [ -f "$ca_f" ] && ca_scrub_pem "$ca_f"
        fi
    done
fi
if [ "${CA_FORCE_SYSTEM_STORE:-true}" = "true" ] && [ -s /etc/ssl/certs/ca-certificates.crt ]; then
    ca_env=/etc/profile.d/ca-system-trust.sh
    {
        echo "# managed by update_ubuntu14.04.sh: point runtimes that bundle their own CA"
        echo "# list at the system store, which is cleaned of distrusted/compromised roots."
        echo "export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt"
        echo "export REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt"
        echo "export CARGO_HTTP_CAINFO=/etc/ssl/certs/ca-certificates.crt"
        # Only add the node flag if this node accepts it: an unknown flag in
        # NODE_OPTIONS stops node from starting at all.
        if command -v node >/dev/null 2>&1 && node --use-openssl-ca -e 0 >/dev/null 2>&1; then
            echo 'case " ${NODE_OPTIONS:-} " in *" --use-openssl-ca "*) ;; *) export NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }--use-openssl-ca" ;; esac'
        fi
    } > "$ca_env.new" && mv -f "$ca_env.new" "$ca_env" && chmod 644 "$ca_env"
    echo "System CA store enforced for Python requests, cargo and Node.js/npm via $ca_env (new login shells)."
fi
# Report: how many blocked roots are compiled into node (harmless once it uses the system store)
if command -v node >/dev/null 2>&1; then
    node_blocked="$(node -e '
        const fs=require("fs"),tls=require("tls"),{X509Certificate}=require("crypto");
        const fps=new Set(fs.readFileSync(process.argv[1],"utf8").split("\n").filter(Boolean));
        const names=fs.readFileSync(process.argv[2],"utf8").split("\n").filter(Boolean).map(s=>s.toLowerCase());
        let n=0; for (const p of tls.rootCertificates){const c=new X509Certificate(p);
          if (fps.has(c.fingerprint256.replace(/:/g,""))||names.some(s=>c.subject.toLowerCase().includes(s))) n++;}
        console.log(n);' "$ca_block_fps" "$ca_block_names" 2>/dev/null)"
    echo "Node.js $(node -v): ${node_blocked:-?} blocked root(s) compiled in; $( [ -f /etc/profile.d/ca-system-trust.sh ] && grep -q use-openssl-ca /etc/profile.d/ca-system-trust.sh && echo 'overridden by --use-openssl-ca (system store)' || echo 'NOT overridden - update Node.js to drop them')."
fi
command -v go >/dev/null 2>&1 && echo "Go: uses the system CA store on Linux (covered)."
command -v cargo >/dev/null 2>&1 && echo "Rust/cargo: uses the system CA store (covered); apps built with webpki-roots need a rebuild."

# Containers: images bundle their own CA stores/libraries. Watchtower refreshes
# images tracking a rolling tag, but pinned tags (nginx:1.25.3) never update, so
# report every running container whose image is older than 90 days.
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    {
        echo "=== Container image age report: $(date) ==="
        for cid in $(docker ps -q 2>/dev/null); do
            c_name="$(docker inspect -f '{{.Name}}' "$cid" | sed 's|^/||')"
            c_image="$(docker inspect -f '{{.Config.Image}}' "$cid")"
            c_created="$(docker image inspect -f '{{.Created}}' "$(docker inspect -f '{{.Image}}' "$cid")" 2>/dev/null)"
            c_days=$(( ( $(date +%s) - $(date -d "$c_created" +%s 2>/dev/null || date +%s) ) / 86400 ))
            flag=""; [ "$c_days" -gt 90 ] && flag="  <-- STALE (>90 days): pinned tag or no upstream updates?"
            printf '%-30s %-50s %5s days%s\n' "$c_name" "$c_image" "$c_days" "$flag"
        done
    } 2>&1 | tee /var/log/container_image_age.log | grep -E 'STALE|===' 
    echo "  Full report: /var/log/container_image_age.log"
fi

# --- Vulnerability scanners (reports saved under /var/log; previous run kept as .1) ---
sec_log() { [ -f "$1" ] && mv -f "$1" "$1.1"; }
if [ "$(. /etc/os-release 2>/dev/null; echo "${ID:-}")" = "debian" ]; then
    # debsecan reads the Debian Security Tracker, so it is only meaningful on Debian
    command -v debsecan >/dev/null 2>&1 || aptg install -y debsecan
    if command -v debsecan >/dev/null 2>&1; then
        sec_log /var/log/debsecan.log
        sec_suite="$(. /etc/os-release; echo "${VERSION_CODENAME:-}")"
        { echo "=== debsecan $(date) (suite: $sec_suite) ==="; debsecan --suite "$sec_suite" --only-fixed --format detail; } > /var/log/debsecan.log 2>&1
        echo "debsecan: $(grep -c '^CVE-' /var/log/debsecan.log) fixable CVEs affecting installed packages -> /var/log/debsecan.log"
    fi
else
    # Ubuntu isn't covered by debsecan (it has no Ubuntu tracker support); the
    # equivalent is Canonical's own security-status report.
    if command -v ubuntu-security-status >/dev/null 2>&1 || command -v pro >/dev/null 2>&1; then
        sec_log /var/log/ubuntu-security-status.log
        { echo "=== ubuntu-security-status $(date) ==="; (ubuntu-security-status 2>&1 || pro security-status 2>&1); } > /var/log/ubuntu-security-status.log
        grep -E 'packages|esm|security updates' /var/log/ubuntu-security-status.log | head -n 6 | sed 's/^/    /'
        echo "Ubuntu security status -> /var/log/ubuntu-security-status.log"
    fi
fi
# lynis: hardening audit (config/permissions/services). Takes 1-3 min.
command -v lynis >/dev/null 2>&1 || aptg install -y lynis
if command -v lynis >/dev/null 2>&1; then
    sec_log /var/log/lynis-audit.log
    echo "Running lynis audit (output -> /var/log/lynis-audit.log, details /var/log/lynis-report.dat)..."
    lynis audit system --cronjob --quiet > /var/log/lynis-audit.log 2>&1
    grep -E 'hardening_index|warning\[\]|suggestion\[\]' /var/log/lynis-report.dat 2>/dev/null | sed -e 's/^/    /' | head -n 25
    echo "  Hardening index and all warnings/suggestions: /var/log/lynis-report.dat"
fi
# Secure Boot revocation list (UEFI dbx) updates ship through fwupd - covered above.
echo "-----------------------------------------------------------------------"

# --- Crontab setup ---
# On Debian/Ubuntu-family systems (incl. Raspberry Pi OS, Proxmox) that already
# have cron installed (this script does not install it), check for a root
# crontab entry running every Saturday at 02:00 (plus @reboot). If missing or
# on an older schedule, add/update it and restart cron so it takes effect.
# Runs /home/ubuntu/update_core.sh when present (which downloads and runs the
# latest GitHub copy of THIS script), otherwise runs this script directly.
SELF="$(readlink -f "$0" 2>/dev/null)"
os_family="$(. /etc/os-release 2>/dev/null; echo "${ID:-} ${ID_LIKE:-}")"
core_script=/home/ubuntu/update_core.sh
if ! echo "$os_family" | grep -qwE 'debian|ubuntu'; then
    echo "Not a Debian/Ubuntu-family system ($os_family); cron not configured."
elif ! command -v crontab >/dev/null 2>&1; then
    echo "cron is not installed; weekly update not scheduled (install it with: apt-get install cron)."
else
    if [ -f "$core_script" ]; then
        cron_target="$core_script"; cron_log=/var/log/update_core.log
    elif [ -f "$SELF" ]; then
        cron_target="$SELF"; cron_log=/var/log/update_ubuntu.log
        echo "WARNING: $core_script not found; scheduling $SELF directly instead."
    else
        cron_target=""
    fi
    if [ -n "$cron_target" ]; then
        # 'timeout' caps a whole run (update_core.sh + this script) at 8 hours, so
        # a run that hangs can't block the following weeks. GNU timeout signals
        # its entire process group (apt, curl, docker, ...), with -k sending
        # SIGKILL 5 min later to anything that ignores SIGTERM. If dpkg was cut
        # off mid-upgrade, the next run repairs it first (dpkg --configure -a).
        cron_cmd="timeout -k 300 8h /bin/bash $cron_target >> $cron_log 2>&1"
        cron_weekly="0 2 * * 6 $cron_cmd"
        cron_cur="$(crontab -u root -l 2>/dev/null || true)"
        if printf '%s\n' "$cron_cur" | grep -qxF "$cron_weekly"; then
            echo "Crontab already configured: $cron_target runs Saturdays 02:00 (log: $cron_log)."
            systemctl enable --now cron >/dev/null 2>&1 || true
        else
            cron_new="$(mktemp)"
            printf '%s\n' "$cron_cur" \
                | grep -v -e 'update_core\.sh' -e 'update_ubuntu14\.04\.sh' -e '^# managed by update_ubuntu14.04' -e '^PATH=' \
                > "$cron_new" || true
            {
                echo "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"
                cat "$cron_new"
                echo "# managed by update_ubuntu14.04.sh - weekly (Saturday 02:00) full update"
                echo "$cron_weekly"
                # 120 s delay: let the network come up (update_core.sh exits if it can't reach GitHub)
                echo "@reboot sleep 120 && $cron_cmd"
            } | crontab -u root -
            rm -f "$cron_new"
            systemctl enable cron >/dev/null 2>&1 || true
            systemctl restart cron >/dev/null 2>&1 || service cron restart >/dev/null 2>&1 || true
            echo "Crontab updated & cron restarted: $cron_target runs Saturdays 02:00 and at boot (log: $cron_log)."
        fi
    else
        echo "WARNING: could not determine a script path to schedule; cron not configured."
    fi
fi

# Companion scripts (only scheduled if present)
[ -x /root/sys_cleanup.sh ] && ! crontab -u root -l 2>/dev/null | grep -q "sys_cleanup.sh" \
    && (crontab -u root -l 2>/dev/null; echo "50 4 * * 0 /root/sys_cleanup.sh >> /var/log/sys_cleanup.log 2>&1") | crontab -u root -
[ -x /root/sys_restart.sh ] && ! crontab -u root -l 2>/dev/null | grep -q "sys_restart.sh" \
    && (crontab -u root -l 2>/dev/null; echo "13 3 7 * * /root/sys_restart.sh >> /var/log/sys_restart.log 2>&1") | crontab -u root -

# --- Proxmox VE: detect a running kernel older than the newest installed
# --- pve-kernel (Debian's /var/run/reboot-required hook comes from
# --- update-notifier-common, which PVE hosts don't install by default,
# --- so a pve-kernel upgrade would otherwise go unreported) ---
if [ "$is_pve" = "yes" ]; then
    pve_running_kernel="$(uname -r)"
    pve_latest_kernel="$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'proxmox-kernel-[0-9]*' 'pve-kernel-[0-9]*' 2>/dev/null \
        | awk '$1 == "ii" {print $2}' \
        | sed -E 's/^(proxmox|pve)-kernel-//; s/-signed$//' \
        | sort -V | tail -n1)"
    if [ -n "$pve_latest_kernel" ] && [ "$pve_running_kernel" != "$pve_latest_kernel" ]; then
        echo "proxmox-kernel-$pve_latest_kernel" >> /var/run/reboot-required.pkgs
        touch /var/run/reboot-required
        echo "Newer Proxmox kernel installed (running: $pve_running_kernel, installed: $pve_latest_kernel)."
    fi
fi

# --- Boot guard: a new kernel gets ONE trial boot; GRUB's default stays on ---
# --- the last kernel that is known to boot.                               ---
# Stock Ubuntu boots the newest kernel every time, so a kernel that panics
# (e.g. no initramfs because its DKMS hook failed) breaks every boot until
# someone picks an older one by hand. Instead:
#   - GRUB_DEFAULT=saved, pinned to the last good kernel; panic=10 makes a
#     panic reboot after 10 s instead of hanging.
#   - A newer kernel is armed with 'grub-reboot' (one-shot). If it panics, the
#     machine reboots straight back into the good kernel, and the next run
#     marks it bad and stops offering it. If it boots (and its DKMS drivers are
#     built), the next run makes it the new default.
# Only on GRUB systems where GRUB can clear the one-shot entry itself (plain
# ext2/3/4 /boot, no LVM/RAID/LUKS/btrfs/zfs) - otherwise a bad trial kernel
# would be retried forever. Skipped if GRUB_DEFAULT was hand-set to an entry.
BOOTG_STATE=/var/lib/update_ubuntu/boot-guard
bg_get() { sed -n "s/^$1=//p" "$BOOTG_STATE" 2>/dev/null; }
bg_set() {
    mkdir -p "${BOOTG_STATE%/*}"; touch "$BOOTG_STATE"
    sed -i "/^$1=/d" "$BOOTG_STATE"; echo "$1=$2" >> "$BOOTG_STATE"
}
# Effective value of a GRUB setting (grub.d snippets override /etc/default/grub)
bg_grubvar() {
    ( . /etc/default/grub 2>/dev/null
      for f in /etc/default/grub.d/*.cfg; do [ -f "$f" ] && . "$f" 2>/dev/null; done
      eval "echo \"\${$1}\"" )
}
# GRUB menu path for kernel <v>, e.g. gnulinux-advanced-UUID>gnulinux-<v>-advanced-UUID
bg_entry() {
    local cfg=/boot/grub/grub.cfg sub ent
    sub="$(grep -o "\$menuentry_id_option 'gnulinux-advanced-[^']*'" "$cfg" 2>/dev/null | head -n1 | sed "s/.*'\(.*\)'/\1/")"
    ent="$(grep -F "'gnulinux-$1-advanced-" "$cfg" 2>/dev/null | grep -vi 'recovery' | head -n1 | sed "s/.*\$menuentry_id_option '\([^']*\)'.*/\1/")"
    [ -n "$ent" ] && echo "${sub:+$sub>}$ent"
}
# DKMS modules installed for kernel <ref> are also installed for kernel <v>
dkms_ok_for() {
    command -v dkms >/dev/null 2>&1 || return 0
    local mod
    for mod in $(dkms status -k "$2" 2>/dev/null | grep ': installed' | sed 's/[,/].*//' | sort -u); do
        dkms status -m "$mod" -k "$1" 2>/dev/null | grep -q ': installed' || return 1
    done
}
bg_supported() {
    [ "$is_pve" = "yes" ] && return 1
    command -v grub-reboot >/dev/null 2>&1 && command -v grub-set-default >/dev/null 2>&1 \
        && command -v grub-probe >/dev/null 2>&1 && command -v update-grub >/dev/null 2>&1 || return 1
    [ -f /boot/grub/grub.cfg ] && [ -f /etc/default/grub ] || return 1
    [ "$(grub-probe --target=fs /boot/grub 2>/dev/null)" = "ext2" ] || return 1
    [ -z "$(grub-probe --target=abstraction /boot/grub 2>/dev/null)" ] || return 1
    [ "$(bg_grubvar GRUB_SAVEDEFAULT)" = "true" ] && return 1
    case "$(bg_grubvar GRUB_DEFAULT)" in 0|""|saved) return 0 ;; *) return 1 ;; esac
}
bg_setup() {
    local changed=no
    if [ "$(bg_grubvar GRUB_DEFAULT)" != "saved" ]; then
        [ -f /etc/default/grub.bak-bootguard ] || cp -a /etc/default/grub /etc/default/grub.bak-bootguard
        if grep -q '^GRUB_DEFAULT=' /etc/default/grub; then
            sed -i 's/^GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' /etc/default/grub
        else
            echo 'GRUB_DEFAULT=saved' >> /etc/default/grub
        fi
        changed=yes
    fi
    if ! echo " $(bg_grubvar GRUB_CMDLINE_LINUX_DEFAULT) $(bg_grubvar GRUB_CMDLINE_LINUX) " | grep -q ' panic='; then
        [ -f /etc/default/grub.bak-bootguard ] || cp -a /etc/default/grub /etc/default/grub.bak-bootguard
        if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub; then
            sed -i -E "s|^GRUB_CMDLINE_LINUX_DEFAULT=([\"'])(.*)\1|GRUB_CMDLINE_LINUX_DEFAULT=\1\2 panic=10\1|" /etc/default/grub
        else
            echo 'GRUB_CMDLINE_LINUX_DEFAULT="panic=10"' >> /etc/default/grub
        fi
        changed=yes
    fi
    # After a failed boot Ubuntu's GRUB shows the menu for GRUB_RECORDFAIL_TIMEOUT;
    # -1 would wait forever on a headless box instead of booting the good kernel
    if [ "$(bg_grubvar GRUB_RECORDFAIL_TIMEOUT)" = "-1" ] && grep -q '^GRUB_RECORDFAIL_TIMEOUT=' /etc/default/grub; then
        [ -f /etc/default/grub.bak-bootguard ] || cp -a /etc/default/grub /etc/default/grub.bak-bootguard
        sed -i 's/^GRUB_RECORDFAIL_TIMEOUT=.*/GRUB_RECORDFAIL_TIMEOUT=30/' /etc/default/grub
        changed=yes
    fi
    if [ "$changed" = "yes" ]; then
        echo "Boot guard: GRUB_DEFAULT=saved + panic=10 (backup: /etc/default/grub.bak-bootguard)"
        update-grub >/dev/null 2>&1 || { echo "WARNING: update-grub failed; boot guard disabled this run."; return 1; }
    fi
    # A grub.d snippet that forces another default wins - stay out of its way
    [ "$(bg_grubvar GRUB_DEFAULT)" = "saved" ]
}
bg_promote() {  # bg_promote <v>: make <v> the default boot kernel
    local e; e="$(bg_entry "$1")"
    [ -n "$e" ] || return 1
    grub-set-default "$e" && bg_set good "$1"
}
kernel_boot_guard() {
    bg_supported || return 0
    local running trial good newest v bad
    running="$(uname -r)"
    trial="$(bg_get trial)"
    bad=" $(bg_get bad) "

    # 1. Outcome of the last trial boot
    if [ -n "$trial" ]; then
        if [ "$running" = "$trial" ]; then
            if dkms_ok_for "$trial" "$(bg_get good)"; then
                bg_promote "$trial" && echo "Boot guard: kernel $trial booted fine - now the default."
            else
                echo "Boot guard: kernel $trial booted but its DKMS driver(s) are missing - NOT made default."
                echo "            The next reboot returns to $(bg_get good)."
                bad="$bad$trial "
            fi
            bg_set trial ""
        elif ! grub-editenv list 2>/dev/null | grep -q '^next_entry=.'; then
            # One-shot was used, but we're not in it. If the journal saw it boot,
            # it worked and someone picked the old kernel later; otherwise it died.
            if journalctl -k -o cat --since "@$(bg_get armed)" 2>/dev/null | grep -qF "Linux version $trial "; then
                bg_promote "$trial" && echo "Boot guard: kernel $trial booted fine earlier - now the default."
            else
                echo "***********************************************************************"
                echo "Boot guard: kernel $trial FAILED its trial boot (panic/hang) - the"
                echo "machine came back on $running. It will not be tried again; a newer"
                echo "kernel will be. To retry it: remove '$trial' from 'bad=' in $BOOTG_STATE"
                echo "***********************************************************************"
                bad="$bad$trial "
            fi
            bg_set trial ""
        fi
        bg_set bad "$(echo $bad)"
    fi

    # 2. Pin the default to the last good kernel (first run: the running one)
    good="$(bg_get good)"
    if [ -z "$good" ] || [ ! -e "/boot/vmlinuz-$good" ] || [ -z "$(bg_entry "$good")" ]; then
        good="$running"
    fi
    bg_setup || return 0
    if [ "$(grub-editenv list 2>/dev/null | sed -n 's/^saved_entry=//p')" != "$(bg_entry "$good")" ]; then
        bg_promote "$good" && echo "Boot guard: default boot kernel pinned to $good."
    fi
    [ "$(bg_get good)" = "$good" ] || bg_set good "$good"

    # 3. Arm a one-shot trial for the newest kernel, if it looks bootable
    [ -n "$(bg_get trial)" ] && return 0
    newest="$(ls /boot/vmlinuz-* 2>/dev/null | sed 's|^/boot/vmlinuz-||' | grep -E '^[0-9]+\.[0-9]+' | sort -V | tail -n1)"
    [ -n "$newest" ] && [ "$newest" != "$good" ] || return 0
    case "$bad" in *" $newest "*)
        echo "Boot guard: newest kernel $newest previously failed to boot; staying on $good."
        return 0 ;;
    esac
    if ! dpkg-query -W -f='${db:Status-Abbrev}' "linux-image-$newest" "linux-image-unsigned-$newest" 2>/dev/null | grep -q '^ii'; then
        echo "Boot guard: kernel $newest is not fully installed; not offering it."
        return 0
    fi
    if [ ! -s "/boot/initrd.img-$newest" ]; then
        echo "Boot guard: kernel $newest has no initramfs - building it..."
        update-initramfs -c -k "$newest" >/dev/null 2>&1 && update-grub >/dev/null 2>&1 \
            || { echo "Boot guard: initramfs build failed; not offering $newest."; return 0; }
    fi
    if ! dkms_ok_for "$newest" "$good"; then
        echo "Boot guard: kernel $newest is missing DKMS driver(s) that $good has; not offering it."
        return 0
    fi
    [ -n "$(bg_entry "$newest")" ] || update-grub >/dev/null 2>&1
    v="$(bg_entry "$newest")"
    [ -n "$v" ] || { echo "Boot guard: no GRUB entry for $newest; not offering it."; return 0; }
    if grub-reboot "$v"; then
        bg_set trial "$newest"
        bg_set armed "$(date +%s)"
        echo "Boot guard: the next reboot tries kernel $newest ONCE. If it panics, the"
        echo "            machine reboots back into $good automatically."
    fi
}
kernel_boot_guard

# --- Reboot-required notice (kernel, glibc, GPU driver, firmware) ---
if [ -f /var/run/reboot-required ]; then
    echo "***********************************************************************"
    echo "***  REBOOT REQUIRED to finish applying these updates:              ***"
    [ -f /var/run/reboot-required.pkgs ] && sort -u /var/run/reboot-required.pkgs | sed 's/^/     /'
    echo "***********************************************************************"
fi

echo ""
echo "Done"
echo ""

# --- Ubuntu Pro / ESM reminder (Ubuntu only; skipped on Debian / Raspberry Pi OS) ---
os_id="$(. /etc/os-release 2>/dev/null; echo "${ID:-}")"
if [ "$os_id" != "ubuntu" ]; then
    echo "Non-Ubuntu system (${os_id:-unknown}). Skipping Ubuntu Pro check."
elif command -v pro >/dev/null 2>&1; then
    pro_status_output="$(pro status 2>/dev/null)"
    if ! echo "$pro_status_output" | grep -qi "is not attached"; then
        echo "-----------------------------------------------------------------------"
        echo "Ubuntu Pro status:"
        echo "$pro_status_output"
        echo "-----------------------------------------------------------------------"
    else
        echo "-----------------------------------------------------------------------"
        echo "Tip: This system is not attached to an Ubuntu Pro subscription."
        echo "Ubuntu Pro gives you Expanded Security Maintenance (ESM) - extra years"
        echo "of security patches for both main and universe repo packages."
        echo ""
        echo "Free for up to 5 machines (personal use). Get a token at:"
        echo "  https://ubuntu.com/pro"
        echo ""
        echo "To enable it:"
        echo "  sudo pro attach <YOUR_TOKEN>"
        echo "  sudo pro enable esm-infra esm-apps"
        echo "  sudo pro status"
        echo "-----------------------------------------------------------------------"
    fi
else
    echo "-----------------------------------------------------------------------"
    echo "Tip: 'pro' (ubuntu-advantage-tools) not found. Ubuntu Pro gives you"
    echo "Expanded Security Maintenance (ESM) - extra years of security patches"
    echo "for both main and universe repo packages."
    echo ""
    echo "Free for up to 5 machines (personal use). Get a token at:"
    echo "  https://ubuntu.com/pro"
    echo ""
    echo "To enable it:"
    echo "  sudo apt install ubuntu-advantage-tools"
    echo "  sudo pro attach <YOUR_TOKEN>"
    echo "  sudo pro enable esm-infra esm-apps"
    echo "  sudo pro status"
    echo "-----------------------------------------------------------------------"
fi

# --- Offer OS release upgrade on releases past/near end of standard support ---
# Prompts only in an interactive terminal (never from cron); default is No.
# Proxmox VE is excluded: its repo lines embed the Debian codename too (e.g.
# "bookworm pve-no-subscription"), so the generic sed rewrite below would
# corrupt them, and a PVE major-version upgrade has its own prerequisites
# (cluster quorum, storage/Ceph compatibility) that this script can't check -
# it must go through Proxmox's own pveVERtoVER checklist tool.
os_ver="$(. /etc/os-release 2>/dev/null; echo "${VERSION_ID:-}")"
os_codename="$(. /etc/os-release 2>/dev/null; echo "${VERSION_CODENAME:-}")"
offer_upgrade=""
if [ "$is_pve" = "yes" ]; then
    pve_major="$(pveversion 2>/dev/null | grep -oE 'pve-manager/[0-9]+' | grep -oE '[0-9]+')"
    echo "-----------------------------------------------------------------------"
    echo "Proxmox VE $pve_major detected: skipping automated OS release upgrade."
    echo "Major-version upgrades need Proxmox's own pre-upgrade checklist tool"
    echo "(covers cluster quorum, storage, and Ceph compatibility), e.g.:"
    echo "  apt install pve${pve_major}to$((pve_major + 1))"
    echo "  pve${pve_major}to$((pve_major + 1)) checklist"
    echo "See: https://pve.proxmox.com/wiki/Upgrade_from_${pve_major}.x_to_$((pve_major + 1)).x"
    echo "-----------------------------------------------------------------------"
elif [ "$os_id" = "ubuntu" ] && dpkg --compare-versions "${os_ver:-99}" lt 24.04; then
    offer_upgrade="yes"
elif [ "$os_id" = "debian" ] && dpkg --compare-versions "${os_ver:-99}" lt 12; then
    offer_upgrade="yes"
fi
if [ -n "$offer_upgrade" ]; then
    echo "-----------------------------------------------------------------------"
    echo "This system runs $os_id $os_ver ($os_codename), which is past or near"
    echo "the end of standard security support."
    if [ -t 0 ]; then
        echo ""
        echo "BEFORE SAYING YES - two precautions:"
        echo ""
        echo "1. BACKUP FIRST: snapshot this machine if it is a VM, or verify your"
        echo "   backups are current if bare metal. A failed release upgrade can"
        echo "   leave the system unbootable."
        echo ""
        echo "2. RUN INSIDE tmux: an upgrade over plain SSH dies if the connection"
        echo "   drops, leaving the OS half-upgraded (the most common failure mode)."
        if [ -n "${TMUX:-}" ] || [ -n "${STY:-}" ]; then
            echo "   -> You ARE inside tmux/screen already. Safe to proceed."
        else
            echo "   -> You are NOT inside tmux (already installed by this script). Answer"
            echo "      'n' below, then run:"
            echo ""
            echo "        tmux new -s upgrade        # open a persistent session"
            echo "        bash $0                    # re-run this script inside it"
            echo ""
            echo "      Then answer 'y' to this prompt. If your SSH connection drops,"
            echo "      the upgrade keeps running on the server. Reconnect with:"
            echo ""
            echo "        tmux attach -t upgrade     # picks up right where it was"
            echo ""
            echo "      (To detach on purpose: press Ctrl+b, release, then press d)"
        fi
        echo ""
        printf "Upgrade to the next LTS/stable release now? Takes 30-90 min and ends in a reboot. [y/N] "
        read -r -t 120 release_answer || release_answer=""
        case "$release_answer" in
            [Yy]*)
                if [ "$os_id" = "ubuntu" ]; then
                    aptg install -y ubuntu-release-upgrader-core
                    # Only offer LTS-to-LTS hops
                    sed -i 's/^Prompt=.*/Prompt=lts/' /etc/update-manager/release-upgrades 2>/dev/null
                    echo "Starting non-interactive release upgrade..."
                    do-release-upgrade -f DistUpgradeViewNonInteractive
                    echo "NOTE: releases upgrade one hop at a time (e.g. 20.04 -> 22.04 -> 24.04)."
                    echo "      After the post-upgrade reboot, re-run this script for the next hop."
                else
                    case "$os_codename" in
                        buster)   debian_next="bullseye" ;;
                        bullseye) debian_next="bookworm" ;;
                        bookworm) debian_next="trixie" ;;
                        trixie)   debian_next="forky" ;;
                        *)        debian_next="" ;;
                    esac
                    if [ -n "$debian_next" ]; then
                        echo "Rewriting apt sources: $os_codename -> $debian_next"
                        sed -i "s/$os_codename/$debian_next/g" /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null
                        # Security suite naming changed from 'X/updates' to 'X-security' in bullseye
                        sed -i "s|$debian_next/updates|$debian_next-security|g" /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null
                        aptg update && aptg full-upgrade -y
                        echo "Debian release upgrade complete. Reboot, then re-run this script."
                    else
                        echo "Unrecognized Debian codename '$os_codename'. Upgrade manually."
                    fi
                fi
                ;;
            *)
                echo "Skipping release upgrade (answered no or timed out)."
                ;;
        esac
    else
        echo "(Non-interactive run: release-upgrade prompt skipped. Run this script"
        echo " from a terminal to be offered the upgrade, or run 'do-release-upgrade')"
    fi
    echo "-----------------------------------------------------------------------"
fi

# NOTE: If packages are held back, force-install them with:
#   for i in $(apt list --upgradable | cut -d'/' -f1); do apt install "$i" -y; done
