#!/usr/bin/env bash
#
# sys_cleanup_mac.sh — macOS cleanup: caches, logs, temp files, trash, browser
# and app caches, developer/package-manager caches, Docker, and system cruft.
#
# Ideas borrowed from CCleaner, OnyX, BleachBit, Mole, Pearcleaner/AppCleaner
# and assorted open-source cleanup scripts — minus the dangerous bits
# (stripping language files breaks code signatures on modern macOS; wiping
# cookies/history logs you out of everything; model caches are expensive to
# re-download).
#
# Written by Claude Opus 5.5 (claude-opus-5-5), an Anthropic AI model, at the
# maintainer's request. Compatible with the stock macOS bash 3.2.
#
# v1.4.1 (2026-12-09) — revised by Antigravity (Gemini) at the maintainer's request:
#   * setup_sudo() now acquires sudo for --only logs when /private/var/log/apache2 exists.
#   * report_untouched() now pins the local Docker Unix socket via docker_local_endpoint.
#   * Docker unused-image removal now removes tagged refs before untagged IDs.
#   * External-volume Trash under --deep now runs even with --no-sudo (user-owned).
#   * Added per-user single-run PID lock (/private/tmp/sys-cleanup-mac.<uid>.pid).
#   * Added safe `uv cache prune`, additional modern Mac apps (Antigravity, Linear,
#     Zed, Microsoft Teams new), and Colima/uv cache reporting.
#
# Usage:
#   ./sys_cleanup_mac.sh --dry-run          # show what would be removed + sizes
#   ./sys_cleanup_mac.sh                    # standard clean (asks once to confirm)
#   ./sys_cleanup_mac.sh --deep             # aggressive clean
#   ./sys_cleanup_mac.sh --yes --deep       # unattended (cron/launchd)
#   ./sys_cleanup_mac.sh --only docker,packages
#   ./sys_cleanup_mac.sh --skip browsers,trash
#
# Run as your normal user (NOT with sudo). The script calls sudo itself for
# the system-level section. Quit browsers/apps first for the best result —
# caches of running browsers and Electron apps are skipped.
#
# Grant your terminal "Full Disk Access" (System Settings > Privacy & Security)
# to let it clean protected Safari and Trash locations.

VERSION="1.4.1"
UPDATED="2026-12-09"

# Re-exec under bash if started as `sh script` or `zsh script`.
if [ -z "${BASH_VERSION:-}" ]; then exec /bin/bash "$0" "$@"; fi

set -o pipefail

# Preserve the user's package-manager selection (e.g. Homebrew pip over Apple's
# developer stub), with Intel/Apple Silicon defaults for cron. Use BSD wrappers
# for filesystem commands so GNU coreutils in PATH cannot change their semantics.
PATH="${PATH:-/usr/bin:/bin:/usr/sbin:/sbin}:/opt/homebrew/bin:/usr/local/bin:${HOME:-/nonexistent}/.local/bin:${HOME:-/nonexistent}/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export PATH
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0 COREPACK_ENABLE_NETWORK=0
export COREPACK_ENABLE_AUTO_PIN=0 COREPACK_ENABLE_PROJECT_SPEC=0
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1
export GOTOOLCHAIN=local GOWORK=off

find()  { /usr/bin/find "$@"; }
stat()  { /usr/bin/stat "$@"; }
du()    { /usr/bin/du "$@"; }
date()  { /bin/date "$@"; }
df()    { /bin/df "$@"; }
lsappinfo() { /usr/bin/lsappinfo "$@"; }
rm()    { /bin/rm "$@"; }
rmdir() { /bin/rmdir "$@"; }
# sudo cannot invoke shell functions; maybe_sudo pins these paths separately.

# /usr/bin/pip3, /usr/bin/xcrun etc. are stubs that pop up an "install Command
# Line Tools" dialog when the tools are missing. Only use them when installed.
HAS_CLT=false
/usr/bin/xcode-select -p >/dev/null 2>&1 && HAS_CLT=true

# Keep a task-specific home path; never change the shell HOME variable.
CLEANUP_HOME="${HOME:-}"

# ---------------------------------------------------------------------------
# Tunables
# ---------------------------------------------------------------------------

LOG_DAYS=3                 # delete log files older than this many days
LIVE_LOG_MAX_MB=50         # server/dev logs larger than this are trimmed in place...
LIVE_LOG_KEEP_MB=5         # ...keeping only their most recent part
TEMP_DAYS=3                # delete temp files older than this many days
DOWNLOAD_INSTALLER_DAYS=30 # --deep: delete .dmg/.pkg/.xip in ~/Downloads older than this
XCODE_ARCHIVE_DAYS=180     # --deep: delete Xcode archives older than this
DEVICE_SUPPORT_DAYS=90     # --deep: delete iOS/watchOS DeviceSupport older than this
DOCKER_CONTAINER_DAYS=7    # elapsed days since exit (creation time for never-started containers)
# Docker images: every image not used by any container is removed (re-pullable).
# Stopped containers whose image was replaced by a newer pull/build are removed
# at any age. Running containers and their images are never touched.
# Containers labeled keep=true are never pruned:  docker run --label keep=true ...

# Model/cache protection patterns. Unknown cache directories are preserved;
# browser and app cache locations are explicitly enumerated below.
MODEL_PROTECT=(
    "llama.cpp" "huggingface" "torch" "whisper*" "lm-studio" "ollama" "modelscope"
    "vllm" "mlx*" "pip-models" "ms-playwright*" "Cypress"
)

# ---------------------------------------------------------------------------
# Flags / state
# ---------------------------------------------------------------------------

DRY_RUN=false
ASSUME_YES=false
DEEP=false
VERBOSE=false
NO_SUDO=false
PURGE_RAM=false
DOCKER_VOLUMES=false
DS_STORE=false
BREW_AUTOREMOVE=false
THIN_SNAPSHOTS=false
ERASE_LOGS=false
FONT_CACHES=false
RUN_DIR=""
DISCOVERY_ID=0
USER_TEMP=""
ONLY=""
SKIP=""

SUDO_OK=false
SUDO_KEEPALIVE_PID=""
CUR_SUDO=false
LOCK_PIDFILE=""
LOCK_OWNED=false
HAS_FDA=false
SECTION_KB=0
# Byte-precise direct-deletion counters. Native-tool footprint deltas and
# Docker's rounded reports are separate measurements, never one "freed" total.
DIRECT_FILES=0
DIRECT_DIRS=0
DIRECT_SYMLINKS=0
DIRECT_OTHER=0
DIRECT_LOGICAL_BYTES=0
DIRECT_LASTLINK_BYTES=0
PREVIEW_BYTES=0
ACCOUNTING_INCOMPLETE=false
TOOL_REPORTS=()
UNMEASURED_TOOLS=()
SECTION_DIRECT_FILES=0
SECTION_DIRECT_DIRS=0
SECTION_DIRECT_SYMLINKS=0
SECTION_DIRECT_OTHER=0
SECTION_LOGICAL_BYTES=0
SECTION_LASTLINK_BYTES=0
SECTION_PREVIEW_BYTES=0
SECTION_TOOL_REPORTS=()
SECTION_UNKNOWN_TOOLS=0
TOOL_DOMAIN=host
FAIL_COUNT=0
SUMMARY=()
ALL_SECTIONS="packages,docker,dev,browsers,apps,caches,logs,temp,trash,downloads,system,report"

AS="$CLEANUP_HOME/Library/Application Support"

resolve_data_path() {
    case "$1" in
        @AS/*) DATA_PATH="$AS/${1#@AS/}" ;;
        @HOME/*) DATA_PATH="$CLEANUP_HOME/${1#@HOME/}" ;;
        *) DATA_PATH="$1" ;;
    esac
}

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------

if [ -t 1 ]; then
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
    C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'
else
    C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi

info()    { printf '  %s\n' "$*"; }
ok()      { printf '  %s✔%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()    { printf '  %s!%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err()     { printf '%sERROR:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
vlog()    { $VERBOSE && printf '    %s%s%s\n' "$C_DIM" "$*" "$C_RESET"; return 0; }
have() {
    local p
    if [ "$1" = pip3 ]; then locate_pip; return $?; fi
    p=$(command -v "$1" 2>/dev/null) || return 1
    # Apple's developer-tool stubs in /usr/bin need the Command Line Tools.
    case "$p" in
        /usr/bin/pip3|/usr/bin/python3|/usr/bin/xcrun|/usr/bin/git) $HAS_CLT || return 1 ;;
    esac
    return 0
}

locate_pip() {
    local selected candidate
    selected=$(type -P pip3 2>/dev/null) || return 1
    if [ "$selected" = /usr/bin/pip3 ]; then
        for candidate in /opt/homebrew/bin/pip3 /usr/local/bin/pip3; do
            if [ -x "$candidate" ]; then selected="$candidate"; break; fi
        done
        [ "$selected" != /usr/bin/pip3 ] || $HAS_CLT || return 1
    fi
    PIP_BIN="$selected"
}

pip3() {
    locate_pip || return 127
    "$PIP_BIN" "$@"
}

human() { # KiB input; retain compatibility with du/df metrics.
    human_bytes "$(( ${1:-0} * 1024 ))"
}

human_bytes() {
    # IEC units distinguish binary sizes from Docker's decimal kB/MB/GB.
    LC_ALL=C awk -v bytes="${1:-0}" 'BEGIN {
        split("B KiB MiB GiB TiB PiB",u," "); i=1; v=bytes+0;
        if (v<0) { sign="-"; v=-v }
        while (v>=1024 && i<6) { v/=1024; i++ }
        if (i==1) printf "%s%.0f %s",sign,v,u[i]; else printf "%s%.2f %s",sign,v,u[i]
    }'
}

free_kb() {
    df -Pk "$CLEANUP_HOME" | LC_ALL=C awk '
        NR==2 { if ($4 !~ /^[0-9]+$/) exit 1; print $4; found=1 }
        END { if (!found) exit 1 }'
}

section_start() {
    SECTION_KB=0
    SECTION_DIRECT_FILES=0; SECTION_DIRECT_DIRS=0
    SECTION_DIRECT_SYMLINKS=0; SECTION_DIRECT_OTHER=0
    SECTION_LOGICAL_BYTES=0; SECTION_LASTLINK_BYTES=0
    SECTION_PREVIEW_BYTES=0; SECTION_TOOL_REPORTS=(); SECTION_UNKNOWN_TOOLS=0
    printf '\n%s%s==> %s%s\n' "$C_BOLD" "$C_BLUE" "$1" "$C_RESET"
}

section_end() {
    local name="$1" line
    if [ "$name" = docker ]; then
        line="docker: separate Docker usage report; removed bytes unknown"
    elif $DRY_RUN; then
        line="$name: unique candidate allocation $(human_bytes "$SECTION_PREVIEW_BYTES")"
    else
        line="$name: directly removed $SECTION_DIRECT_FILES file entries, $SECTION_DIRECT_DIRS directories, $SECTION_DIRECT_SYMLINKS symlinks, $SECTION_DIRECT_OTHER other entries"
        line="$line; logical file size $(human_bytes "$SECTION_LOGICAL_BYTES")"
    fi
    SUMMARY+=("$line")
    info "$line"
    local tool_report
    for tool_report in "${SECTION_TOOL_REPORTS[@]}"; do
        info "  $tool_report"
    done
    [ "$SECTION_UNKNOWN_TOOLS" -eq 0 ] || info "  $SECTION_UNKNOWN_TOOLS native cleanup operation(s) have no byte measurement"
    SECTION_KB=$((SECTION_PREVIEW_BYTES / 1024 + SECTION_LASTLINK_BYTES / 1024))
}


section_enabled() {
    local s="$1"
    if [ -n "$ONLY" ]; then
        case ",$ONLY," in *",$s,"*) ;; *) return 1 ;; esac
    fi
    case ",$SKIP," in *",$s,"*) return 1 ;; esac
    return 0
}

maybe_sudo() {
    if $CUR_SUDO && $SUDO_OK; then
        case "$1" in
            find|stat|du) sudo -n "/usr/bin/$1" "${@:2}" ;;
            rm|rmdir) sudo -n "/bin/$1" "${@:2}" ;;
            *) sudo -n "$@" ;;
        esac
    else
        "$@"
    fi
}

app_running() {
    # pgrep uses regex; escape literal bundle paths, and fail closed on errors.
    local pattern status
    pattern=$(printf '%s' "$1" | sed 's/[][\\.^$*+?(){}|]/\\&/g')
    pgrep -f "$pattern" >/dev/null 2>&1
    status=$?
    [ "$status" -eq 1 ] || return 0
    # LaunchServices identifies a running app even when its .app bundle was
    # renamed/moved or app-translocated. Non-app process probes use pgrep only.
    local name matches
    case "$1" in
        *.app/*)
            name="${1%%.app/*}"; name="${name##*/}"
            case "$name" in
                'Visual Studio Code') name=Code ;;
                'Visual Studio Code - Insiders') name='Code - Insiders' ;;
            esac
            if [ -x /usr/bin/lsappinfo ]; then
                matches=$(lsappinfo find "bundleName=$name" 2>/dev/null) || return 0
                [ -z "$matches" ] || return 0
            fi ;;
    esac
    return 1
}

# ---------------------------------------------------------------------------
# Filesystem safety rails (package/Docker operations use their native tools)
# ---------------------------------------------------------------------------

# macOS exposes /tmp and /var as system symlinks. Normalize only those aliases;
# all other symlink components are refused, including the target itself.
normalize_path() {
    # Return via a variable: command substitution strips trailing newlines and
    # could otherwise turn one legitimate filename into a different target.
    case "$1" in
        /tmp|/tmp/*|/var|/var/*) NORMALIZED_PATH="/private$1" ;;
        *) NORMALIZED_PATH="$1" ;;
    esac
}

no_symlinks() {
    local q="$1" parent
    case "$q" in /*) ;; *) return 1 ;; esac
    case "$q" in */../*|*/..|*/./*|*/.|*//*) return 1 ;; esac
    while [ "$q" != / ]; do
        [ ! -L "$q" ] || return 1
        parent="${q%/*}"
        [ "$parent" != "$q" ] || return 1
        q="${parent:-/}"
    done
    return 0
}

is_safe_target() {
    local p q root entry label proc support cache subs sub list=()
    normalize_path "$1"; p="$NORMALIZED_PATH"
    case "$p" in /*) ;; *) return 1 ;; esac
    case "$p" in /|*/../*|*/..|*/./*|*/.|*//*|*/) return 1 ;; esac
    no_symlinks "$p" || return 1
    case "$p" in "$CLEANUP_HOME"|"$CLEANUP_HOME/Library"|"$CLEANUP_HOME/Library/Caches"|"$CLEANUP_HOME/.cache") return 1 ;; esac
    # These exclusions apply to every candidate, including recursive sweeps.
    case "$p" in
        "$CLEANUP_HOME/Documents"|"$CLEANUP_HOME/Documents/"*|"$CLEANUP_HOME/Desktop"|"$CLEANUP_HOME/Desktop/"*|\
        "$CLEANUP_HOME/Pictures"|"$CLEANUP_HOME/Pictures/"*|"$CLEANUP_HOME/Movies"|"$CLEANUP_HOME/Movies/"*|\
        "$CLEANUP_HOME/Music"|"$CLEANUP_HOME/Music/"*|"$CLEANUP_HOME/.ssh"|"$CLEANUP_HOME/.ssh/"*|\
        "$CLEANUP_HOME/.gnupg"|"$CLEANUP_HOME/.gnupg/"*|"$CLEANUP_HOME/Library/Mobile Documents"*|\
        "$CLEANUP_HOME/Library/CloudStorage"*|"$CLEANUP_HOME/Library/Keychains"*) return 1 ;;
    esac
    case "$p" in
        # Narrow AI-app exceptions, checked before the model-cache protection
        # below: Ollama's downloaded app updates (never models) and LM Studio's
        # server logs. Models, conversations, keys and settings stay protected.
        "$CLEANUP_HOME/Library/Caches/ollama/updates/"*|"$CLEANUP_HOME/.lmstudio/server-logs/"*) return 0 ;;
        "$CLEANUP_HOME/Library/Caches/"*|"$CLEANUP_HOME/.cache/"*)
            q="${p#"$CLEANUP_HOME/Library/Caches/"}"
            [ "$q" != "$p" ] || q="${p#"$CLEANUP_HOME/.cache/"}"
            is_protected "${q%%/*}" "${MODEL_PROTECT[@]}" && return 1
            return 0 ;;
        "$CLEANUP_HOME/Library/Logs/"*|"$CLEANUP_HOME/.ollama/logs/"*|"$CLEANUP_HOME/.npm/_logs/"*|\
        "$CLEANUP_HOME/.npm/_npx"|"$CLEANUP_HOME/.npm/_npx/"*|\
        "$CLEANUP_HOME/.cargo/registry/cache"|"$CLEANUP_HOME/.cargo/registry/cache/"*|\
        "$CLEANUP_HOME/.cargo/git/checkouts"|"$CLEANUP_HOME/.cargo/git/checkouts/"*|\
        "$CLEANUP_HOME/.gradle/caches"|"$CLEANUP_HOME/.gradle/caches/"*|"$CLEANUP_HOME/.gradle/daemon/"*|\
        "$CLEANUP_HOME/Library/Application Support/CrashReporter/"*|\
        "$CLEANUP_HOME/Library/iTunes/iPhone Software Updates/"*|"$CLEANUP_HOME/Library/iTunes/iPad Software Updates/"*|\
        "$CLEANUP_HOME/Downloads/"*|"$CLEANUP_HOME/.Trash/"*|\
        /Library/Logs/*|/private/var/log/*) return 0 ;;
    esac
    # Only the OS-reported per-user temp directory is permitted under var/folders.
    if [ -n "$USER_TEMP" ]; then
        case "$p" in "$USER_TEMP"/*) return 0 ;; esac
    fi
    for root in \
        "$CLEANUP_HOME/Library/Developer/Xcode/DerivedData" \
        "$CLEANUP_HOME/Library/Developer/CoreSimulator/Caches" \
        "$CLEANUP_HOME/Library/Developer/Xcode/iOS Device Logs" \
        "$CLEANUP_HOME/Library/Developer/Xcode/UserData/IB Support" \
        "$CLEANUP_HOME/Library/Developer/Xcode/Archives" \
        "$CLEANUP_HOME/Library/Developer/Xcode/iOS DeviceSupport" \
        "$CLEANUP_HOME/Library/Developer/Xcode/watchOS DeviceSupport" \
        "$CLEANUP_HOME/Library/Developer/Xcode/tvOS DeviceSupport" \
        "$CLEANUP_HOME/Library/Developer/Xcode/visionOS DeviceSupport" \
        "$CLEANUP_HOME/Library/Developer/Xcode/UserData/Previews/Simulator Devices"; do
        case "$p" in "$root"/*) return 0 ;; esac
    done
    # Explicit application/profile cache paths, never an entire support directory.
    for entry in "${APP_CACHES[@]}"; do
        IFS='|' read -r label proc support subs <<<"$entry"
        resolve_data_path "$support"; support="$DATA_PATH"
        IFS=';' read -r -a list <<<"${subs//@e/$ELECTRON_CACHES}"
        for sub in "${list[@]}"; do
            root="$support/$sub"
            case "$p" in "$root"|"$root"/*) return 0 ;; esac
        done
    done
    for entry in "${CHROMIUM_BROWSERS[@]}"; do
        IFS='|' read -r label proc support cache <<<"$entry"
        resolve_data_path "$support"; support="$DATA_PATH"
        resolve_data_path "$cache"; cache="$DATA_PATH"
        case "$p" in "$cache"/*) return 0 ;; esac
        for sub in "${CHROMIUM_ROOT_CACHES[@]}"; do
            root="$support/$sub"
            case "$p" in "$root"|"$root"/*) return 0 ;; esac
        done
        for root in "$support"/*; do
            [ -f "$root/Preferences" ] || continue
            for sub in "${CHROMIUM_PROFILE_CACHES[@]}"; do
                case "$p" in "$root/$sub"|"$root/$sub"/*) return 0 ;; esac
            done
        done
    done
    case "$p" in
        "$AS/Firefox/Profiles/"*/startupCache|"$AS/Firefox/Profiles/"*/startupCache/*|\
        "$AS/Firefox/Profiles/"*/shader-cache|"$AS/Firefox/Profiles/"*/shader-cache/*|\
        "$AS/Firefox/Profiles/"*/crashes/submitted|"$AS/Firefox/Profiles/"*/crashes/submitted/*|\
        "$AS/Firefox/Crash Reports/submitted/"*|\
        "$CLEANUP_HOME/Library/Containers/com.apple.Safari/Data/Library/Caches/"*) return 0 ;;
    esac
    # Web server / developer service log directories (see init_service_logs),
    # and individual logs that may only ever be trimmed in place.
    local d
    for d in "${SERVICE_LOG_DIRS[@]}"; do case "$p" in "$d"/*) return 0 ;; esac; done
    for d in "${TRIM_LOG_FILES[@]}"; do [ "$p" != "$d" ] || return 0; done
    if $DEEP; then
        case "$p" in /Volumes/*/.Trashes/"$(id -u)"/*) return 0 ;; esac
    fi
    if $DS_STORE; then
        case "$p" in "$CLEANUP_HOME/Library"|"$CLEANUP_HOME/Library/"*) return 1 ;; esac
        case "$p" in "$CLEANUP_HOME/"*/.DS_Store|"$CLEANUP_HOME/.DS_Store") return 0 ;; esac
    fi
    # An unusual home located in /private/tmp must still obey home protections.
    case "$p" in "$CLEANUP_HOME"/*) return 1 ;; esac
    case "$p" in /private/tmp/*|/private/var/tmp/*) return 0 ;; esac
    return 1
}

failure() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    warn "$*"
    return 1
}

# Materialize discovery first: process-substitution errors must not disappear.
# RUN_DIR is private, created under /private/tmp rather than inherited TMPDIR.
new_manifest() {
    [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ] && [ ! -L "$RUN_DIR" ] || return 1
    DISCOVERY_ID=$((DISCOVERY_ID + 1))
    MANIFEST="$RUN_DIR/paths.$DISCOVERY_ID"
}

discover() {
    new_manifest || { failure 'No private discovery directory'; return 1; }
    if ! maybe_sudo find "$@" > "$MANIFEST"; then
        failure "Could not enumerate: $1"
        return 1
    fi
}

kb_of() {
    local p root skip roots=() existing=() next=() kb
    # Normalize overlapping roots before measuring. A single du invocation counts
    # a hard-linked inode once across all roots; subtracting link sizes is wrong.
    for p in "$@"; do
        [ -n "$p" ] || continue
        normalize_path "$p"; p="$NORMALIZED_PATH"
        [ "$p" = / ] || p="${p%/}"
        skip=false; next=()
        for root in "${roots[@]}"; do
            case "$p" in "$root"|"$root"/*) skip=true ;; esac
            case "$root" in "$p"/*) ;; *) next+=("$root") ;; esac
        done
        $skip || { roots=("${next[@]}" "$p"); }
    done
    for p in "${roots[@]}"; do
        [ ! -e "$p" ] && [ ! -L "$p" ] || existing+=("$p")
    done
    [ "${#existing[@]}" -gt 0 ] || { echo 0; return 0; }
    # The final grand-total record is unambiguous even with embedded newlines in
    # filenames. du measures referenced allocated blocks, not exclusive APFS use.
    kb=$(LC_ALL=C maybe_sudo du -skxc "${existing[@]}" | LC_ALL=C awk '
        END { if ($1 !~ /^[0-9]+$/ || $2!="total") exit 1; print $1 }') || return 1
    printf '%s\n' "$kb"
}

read_node_metrics() {
    local record value
    record=$(LC_ALL=C maybe_sudo stat -f '%d %i %l %z %b %.9FB' "$1") || { failure "Cannot stat accounting candidate: $1"; return 1; }
    read -r NODE_DEV NODE_INODE NODE_NLINK NODE_SIZE NODE_BLOCKS NODE_BIRTH <<<"$record"
    for value in "$NODE_DEV" "$NODE_INODE" "$NODE_NLINK" "$NODE_SIZE" "$NODE_BLOCKS"; do
        case "$value" in ''|*[!0-9]*) failure "Invalid accounting metadata: $1"; return 1 ;; esac
    done
    case "$NODE_BIRTH" in ''|*[!0-9.-]*) failure "Invalid file birth time for accounting: $1"; return 1 ;; esac
}

preview_allocation() {
    local node="$1" ledger="$RUN_DIR/preview.$NODE_DEV.$NODE_INODE.$NODE_BIRTH" bytes
    [ ! -e "$ledger" ] || return 0
    : > "$ledger" || { ACCOUNTING_INCOMPLETE=true; failure "Cannot record preview accounting: $node"; return 1; }
    bytes=$((NODE_BLOCKS * 512))
    PREVIEW_BYTES=$((PREVIEW_BYTES + bytes))
    SECTION_PREVIEW_BYTES=$((SECTION_PREVIEW_BYTES + bytes))
    SECTION_KB=$((SECTION_PREVIEW_BYTES / 1024))
}

record_removed_node() {
    local kind="$1" ledger="$RUN_DIR/removed.$NODE_DEV.$NODE_INODE.$NODE_BIRTH" allocated=0 status=0
    case "$kind" in
        file)
            DIRECT_FILES=$((DIRECT_FILES + 1)); SECTION_DIRECT_FILES=$((SECTION_DIRECT_FILES + 1))
            if [ ! -e "$ledger" ]; then
                if : > "$ledger"; then
                    DIRECT_LOGICAL_BYTES=$((DIRECT_LOGICAL_BYTES + NODE_SIZE))
                    SECTION_LOGICAL_BYTES=$((SECTION_LOGICAL_BYTES + NODE_SIZE))
                else
                    ACCOUNTING_INCOMPLETE=true; status=1
                    failure 'Cannot record unique-inode accounting; logical-byte total is incomplete'
                fi
            fi
            # The first unlink of a hard link releases no file data blocks. The
            # stat immediately before deleting the last link has st_nlink==1.
            [ "$NODE_NLINK" -ne 1 ] || allocated=$((NODE_BLOCKS * 512)) ;;
        directory)
            DIRECT_DIRS=$((DIRECT_DIRS + 1)); SECTION_DIRECT_DIRS=$((SECTION_DIRECT_DIRS + 1))
            allocated=$((NODE_BLOCKS * 512)) ;;
        symlink)
            DIRECT_SYMLINKS=$((DIRECT_SYMLINKS + 1)); SECTION_DIRECT_SYMLINKS=$((SECTION_DIRECT_SYMLINKS + 1))
            [ "$NODE_NLINK" -ne 1 ] || allocated=$((NODE_BLOCKS * 512)) ;;
        *)
            DIRECT_OTHER=$((DIRECT_OTHER + 1)); SECTION_DIRECT_OTHER=$((SECTION_DIRECT_OTHER + 1)) ;;
    esac
    # Once the last regular-file link is gone, this inode may be reused for a
    # different file later in the run. Its old dedup marker must not survive.
    if [ "$kind" = file ] && [ "$NODE_NLINK" -eq 1 ]; then rm -f -- "$ledger"; fi
    DIRECT_LASTLINK_BYTES=$((DIRECT_LASTLINK_BYTES + allocated))
    SECTION_LASTLINK_BYTES=$((SECTION_LASTLINK_BYTES + allocated))
    SECTION_KB=$((SECTION_LASTLINK_BYTES / 1024))
    return "$status"
}

rm_path() {
    local p before list node kind failed=false status=0
    normalize_path "$1"; p="$NORMALIZED_PATH"
    [ -e "$p" ] || [ -L "$p" ] || return 0
    if ! is_safe_target "$p"; then failure "Refusing unsafe or symlinked path: $p"; return 1; fi
    # Preserve the existing fail-closed behavior for unreadable trees.
    before=$(kb_of "$p") || { failure "Cannot measure candidate: $p"; return 1; }
    discover "$p" -xdev -depth -print0 || return 1
    list="$MANIFEST"
    while IFS= read -r -d '' node; do
        [ -e "$node" ] || [ -L "$node" ] || continue
        if [ -L "$node" ]; then
            is_safe_target "${node%/*}/__cleanup_probe__" || {
                failure "Refusing symlink ancestor: $node"; failed=true; continue;
            }
            kind=symlink
        elif ! is_safe_target "$node"; then
            failure "Path changed or is protected: $node"; failed=true; continue
        elif [ -d "$node" ]; then kind=directory
        elif [ -f "$node" ]; then kind=file
        else kind=other
        fi
        read_node_metrics "$node" || { failed=true; continue; }
        if $DRY_RUN; then
            preview_allocation "$node" || failed=true
            vlog "would remove $kind: $node"
            continue
        fi
        status=0
        if [ "$kind" = directory ]; then maybe_sudo rmdir -- "$node" || status=$?
        else maybe_sudo rm -f -- "$node" || status=$?; fi
        if [ ! -e "$node" ] && [ ! -L "$node" ]; then
            # Count actual removals even if a command returned a failure after
            # removing something; do not credit a successful no-op/mock command.
            record_removed_node "$kind" || failed=true
            if [ "$status" -ne 0 ]; then
                failure "Removal command failed after unlink (exit $status): $node"; failed=true
            fi
        else
            failure "Path remains after removal (exit $status): $node"; failed=true
        fi
    done < "$list"
    $failed && return 1
    return 0
}

is_protected() { # name pattern...
    local name="$1" pat; shift
    for pat in "$@"; do
        # shellcheck disable=SC2254
        case "$name" in $pat) return 0 ;; esac
    done
    return 1
}

clean_dir_contents() {
    local dir entry list
    normalize_path "$1"; dir="$NORMALIZED_PATH"; shift
    [ -d "$dir" ] || return 0
    if ! is_safe_target "$dir/__cleanup_probe__"; then failure "Refusing unsafe directory: $dir"; return 1; fi
    discover "$dir" -xdev -mindepth 1 -maxdepth 1 -print0 || return 1
    list="$MANIFEST"
    while IFS= read -r -d '' entry; do
        is_protected "${entry##*/}" "$@" && { vlog "protected: $entry"; continue; }
        rm_path "$entry"
    done < "$list"
    return 0
}

delete_old_files() {
    local dir days="$2" entry list age=() prune=()
    normalize_path "$1"; dir="$NORMALIZED_PATH"; shift 2
    # Optional: --prune NAME skips (does not descend into) directories named NAME.
    if [ "${1:-}" = --prune ]; then
        [ "$#" -ge 2 ] && [ -n "$2" ] || { failure '--prune requires a directory name'; return 1; }
        prune=(-type d -name "$2" -prune -o); shift 2
    fi
    [ -d "$dir" ] || return 0
    if ! is_safe_target "$dir/__cleanup_probe__"; then failure "Refusing unsafe directory: $dir"; return 1; fi
    [ "$days" -lt 0 ] || age=(-mtime "+$days")
    discover "$dir" -xdev "${prune[@]}" -type f "${age[@]}" "$@" -print0 || return 1
    list="$MANIFEST"
    while IFS= read -r -d '' entry; do rm_path "$entry"; done < "$list"
    # Intentionally preserve empty directories: their names need not match the filter.
    return 0
}

# A directory mtime alone says nothing about recent changes to its descendants.
# Delete only if the directory and every descendant have old mtimes AND ctimes.
delete_old_dirs() {
    local parent="$1" days="$2" d list recent
    [ -d "$parent" ] || return 0
    is_safe_target "$parent/__cleanup_probe__" || { failure "Refusing unsafe directory: $parent"; return 1; }
    discover "$parent" -xdev -mindepth 1 -maxdepth 1 -type d -mtime +"$days" -ctime +"$days" -print0 || return 1
    list="$MANIFEST"
    while IFS= read -r -d '' d; do
        no_symlinks "$d" || { failure "Refusing symlinked directory: $d"; continue; }
        discover "$d" -xdev \( ! -mtime +"$days" -o ! -ctime +"$days" \) -print0 || continue
        recent="$MANIFEST"
        [ -s "$recent" ] || rm_path "$d"
    done < "$list"
    return 0
}

clean_xcode_archives() {
    local parent="$CLEANUP_HOME/Library/Developer/Xcode/Archives" group list
    [ -d "$parent" ] || return 0
    discover "$parent" -xdev -mindepth 1 -maxdepth 1 -type d -print0 || return 1
    list="$MANIFEST"
    while IFS= read -r -d '' group; do
        # Date-group folders are retained; age individual .xcarchive bundles.
        local archive candidates
        discover "$group" -xdev -mindepth 1 -maxdepth 1 -type d -name '*.xcarchive' -print0 || continue
        candidates="$MANIFEST"
        while IFS= read -r -d '' archive; do
            discover "$archive" -xdev \( ! -mtime +"$XCODE_ARCHIVE_DAYS" -o ! -ctime +"$XCODE_ARCHIVE_DAYS" \) -print0 || continue
            [ -s "$MANIFEST" ] || rm_path "$archive"
        done < "$candidates"
    done < "$list"
}

# Native tool measurements describe the net change in referenced cache/tree
# allocation. They are not added to direct deletions or Docker usage. A full-wipe
# preview is only a cache footprint upper bound, never a promise of reclamation.
TOOL_WIPES=false
TOOL_EXTRA=()

run_tool() {
    local label="$1" mdir="$2" before=0 after=0 status=0 wipes="$TOOL_WIPES" domain="$TOOL_DOMAIN"
    local extra=() roots=() root measured=false delta measurement_status=0
    shift 2
    extra=("${TOOL_EXTRA[@]}"); TOOL_WIPES=false; TOOL_EXTRA=()
    [ -z "$mdir" ] || roots+=("$mdir")
    roots+=("${extra[@]}")
    for root in "${roots[@]}"; do
        case "$root" in /*) ;; *) failure "Refusing relative tool measurement root: $root"; return 1 ;; esac
        no_symlinks "$root" || { failure "Refusing symlinked tool measurement root: $root"; return 1; }
    done
    if $DRY_RUN; then
        if $wipes && [ "${#roots[@]}" -gt 0 ]; then
            before=$(kb_of "${roots[@]}") || { failure "Cannot measure preview cache: $label"; return 1; }
            info "$label: would run '$*' (cache footprint $(human "$before"); excluded from candidate total)"
        else
            info "$label: would run '$*' (removed bytes unknown; excluded from candidate total)"
        fi
        return 0
    fi
    if [ "${#roots[@]}" -gt 0 ]; then
        before=$(kb_of "${roots[@]}") || { failure "Cannot measure tool roots: $label"; return 1; }
        measured=true
    fi
    info "$label: $*"
    if $VERBOSE; then
        "$@" </dev/null 2>&1 | sed 's/^/      /'
        status=${PIPESTATUS[0]}
    else
        "$@" </dev/null > "$RUN_DIR/tool-output" 2>&1
        status=$?
    fi
    # A nonzero exit does not mean the command removed nothing. Measure either way.
    if $measured; then
        if after=$(kb_of "${roots[@]}"); then
            delta=$((before - after))
            TOOL_REPORTS+=("$label: $(human "$before") -> $(human "$after"); net footprint reduction $(human "$delta") ($delta KiB)")
            SECTION_TOOL_REPORTS+=("${TOOL_REPORTS[${#TOOL_REPORTS[@]}-1]}")
            info "$label: measured allocation $(human "$before") -> $(human "$after"); net reduction $(human "$delta") ($delta KiB)"
        else
            UNMEASURED_TOOLS+=("$label (after-measurement failed)")
            SECTION_UNKNOWN_TOOLS=$((SECTION_UNKNOWN_TOOLS + 1))
            failure "Cannot measure tool roots after cleanup: $label"
            measurement_status=1
        fi
    elif [ "$domain" = host ]; then
        UNMEASURED_TOOLS+=("$label")
        SECTION_UNKNOWN_TOOLS=$((SECTION_UNKNOWN_TOOLS + 1))
        info "$label: removed bytes not measured (not reported as zero)"
    fi
    if [ "$status" -ne 0 ]; then
        $VERBOSE || cat "$RUN_DIR/tool-output" >&2
        failure "$label failed (exit $status)"
        return "$status"
    fi
    return "$measurement_status"
}

# ---------------------------------------------------------------------------
# Args / setup
# ---------------------------------------------------------------------------

usage() {
    cat <<EOF
sys_cleanup_mac.sh v$VERSION — macOS cleanup

  -n, --dry-run         Preview filesystem candidates and commands; no cleanup
  -y, --yes             Skip confirmation (required without a terminal)
  -d, --deep            Also clean Cargo/Gradle caches, old Xcode archives and
                       DeviceSupport, old installers and external-volume Trash
  -v, --verbose         Show each filesystem candidate and command output
      --only LIST       Run comma-separated sections
      --skip LIST       Skip comma-separated sections
      --no-sudo         Skip administrator cleanup
      --log-days N      Log age in whole days, 0..36500 (default $LOG_DAYS)
      --temp-days N     Temp age in whole days, 0..36500 (default $TEMP_DAYS)
      --ds-store        Remove .DS_Store outside Library and personal folders
      --docker-volumes  Prune unused anonymous volumes (potential data loss)
      --brew-autoremove Uninstall unneeded Homebrew dependencies (explicit opt-in)
      --thin-snapshots  Thin local Time Machine backup snapshots (explicit opt-in)
      --erase-logs      Erase unified system logs (explicit opt-in)
      --font-caches     Remove font databases; log out/reboot afterwards
      --purge-ram       Drop inactive memory
  -h, --help            Show help

Sections: $ALL_SECTIONS

Standard: supported package caches, known browser/app caches when closed,
Xcode build caches and unavailable simulators, old logs/temp files, local Trash,
DNS/Quick Look. Server/dev logs (Homebrew nginx/httpd/php/postgres/redis, macOS
Apache, PM2, Valet/Herd, MAMP, MySQL error log, Postgres.app, Lima/Colima,
~/.local/share/*/log): log files older than --log-days that no process has open
are deleted; live logs over $LIVE_LOG_MAX_MB MB are trimmed in place to the last $LIVE_LOG_KEEP_MB MB. Docker: stopped containers whose image was updated by a newer
pull/build (any age) or stopped over $DOCKER_CONTAINER_DAYS days, every image no container uses
(re-pull when needed), build cache and unused networks. Running containers and
their images are never touched; ones on outdated images are reported. Containers
and images labeled keep=true are preserved. Docker must use a local Unix socket.

Unknown user/system/container caches, model and uv caches, Mail downloads, saved
app state, modern Yarn/offline caches and personal document folders are preserved.
No hardcoded username or CPU architecture is required. Symlinked/external homes
are resolved once. Custom package caches are queried and unsafe paths are skipped.
Full Disk Access may be needed; inaccessible paths are reported as failures.
Direct removals report confirmed entry counts and logical file bytes, with each
hard-linked inode counted once. Last-link allocated bytes are not guaranteed free
space on APFS. Native-tool footprint changes and rounded Docker category sizes
are separate; there is no combined "total freed". Dry runs show unique candidate
allocation only and exclude native-tool/Docker removal amounts.
Age tests use find -mtime +N: at least N+1 complete 24-hour periods.
Quit apps, builds and package managers before running; do not run concurrently
with other filesystem writers. No cleanup script can make concurrent renames safe.
EOF
}

require_value() {
    [ "$#" -ge 2 ] && [ -n "$2" ] && case "$2" in -*) false ;; *) true ;; esac || {
        err "$1 requires a nonempty value"; exit 2;
    }
}

validate_sections() {
    local value="$1" item rest="$1"
    case "$value" in ''|,*|*,|*,,*|*[!a-z,]*) err "Invalid comma-separated sections: $value"; exit 2 ;; esac
    while :; do
        item="${rest%%,*}"
        case ",$ALL_SECTIONS," in *",$item,"*) ;; *) err "Unknown section: $item"; exit 2 ;; esac
        case "$rest" in *,*) rest="${rest#*,}" ;; *) break ;; esac
    done
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            -n|--dry-run) DRY_RUN=true ;;
            -y|--yes) ASSUME_YES=true ;;
            -d|--deep) DEEP=true ;;
            -v|--verbose) VERBOSE=true ;;
            --only) require_value "$@"; validate_sections "$2"; ONLY="$2"; shift ;;
            --skip) require_value "$@"; validate_sections "$2"; SKIP="$2"; shift ;;
            --no-sudo) NO_SUDO=true ;;
            --purge-ram) PURGE_RAM=true ;;
            --docker-volumes) DOCKER_VOLUMES=true ;;
            --ds-store) DS_STORE=true ;;
            --brew-autoremove) BREW_AUTOREMOVE=true ;;
            --thin-snapshots) THIN_SNAPSHOTS=true ;;
            --erase-logs) ERASE_LOGS=true ;;
            --font-caches) FONT_CACHES=true ;;
            --log-days|--temp-days)
                require_value "$@"
                case "$2" in *[!0-9]*) err "$1 requires an integer from 0 to 36500"; exit 2 ;; esac
                [ "${#2}" -le 5 ] || { err "$1 is too large"; exit 2; }
                local days=$((10#$2))
                [ "$days" -le 36500 ] || { err "$1 is too large"; exit 2; }
                if [ "$1" = --log-days ]; then LOG_DAYS=$days; else TEMP_DAYS=$days; fi
                shift ;;
            -h|--help) usage; exit 0 ;;
            *) err "unknown option: $1"; usage; exit 2 ;;
        esac
        shift
    done
    $BREW_AUTOREMOVE && ! section_enabled packages && { err '--brew-autoremove requires packages'; exit 2; }
    $DOCKER_VOLUMES && ! section_enabled docker && { err '--docker-volumes requires docker'; exit 2; }
    $DS_STORE && ! section_enabled downloads && { err '--ds-store requires downloads'; exit 2; }
    if $PURGE_RAM || $THIN_SNAPSHOTS || $ERASE_LOGS || $FONT_CACHES; then
        section_enabled system && ! $NO_SUDO || { err 'System maintenance flags require system and sudo'; exit 2; }
    fi
    return 0
}

cleanup_on_exit() {
    local manifest
    [ -z "$SUDO_KEEPALIVE_PID" ] || kill "$SUDO_KEEPALIVE_PID" 2>/dev/null
    if $LOCK_OWNED && [ -n "$LOCK_PIDFILE" ] && [ "$(cat "$LOCK_PIDFILE" 2>/dev/null)" = "$$" ]; then
        rm -f -- "$LOCK_PIDFILE" 2>/dev/null
        LOCK_OWNED=false
    fi
    if [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ] && [ ! -L "$RUN_DIR" ]; then
        # Only our own private flat manifest directory; no recursive cleanup.
        for manifest in "$RUN_DIR"/paths.* "$RUN_DIR"/removed.* "$RUN_DIR"/preview.* "$RUN_DIR"/trim.* "$RUN_DIR/tool-output" "$RUN_DIR/query-error"; do
            [ ! -f "$manifest" ] || rm -f -- "$manifest"
        done
        rmdir -- "$RUN_DIR" 2>/dev/null
    fi
    return 0
}

acquire_lock() {
    local existing_pid
    LOCK_PIDFILE="/private/tmp/sys-cleanup-mac.$(id -u).pid"
    if [ -f "$LOCK_PIDFILE" ] && [ ! -L "$LOCK_PIDFILE" ]; then
        existing_pid=$(cat "$LOCK_PIDFILE" 2>/dev/null)
        if [ -n "$existing_pid" ] && [ "$existing_pid" != "$$" ] && kill -0 "$existing_pid" 2>/dev/null \
            && ps -p "$existing_pid" -o command= 2>/dev/null | grep -q 'sys_cleanup_mac\.sh'; then
            err "Another sys_cleanup_mac.sh run is already active (PID $existing_pid)."
            exit 1
        fi
    fi
    if [ ! -L "$LOCK_PIDFILE" ] && printf '%s\n' "$$" > "$LOCK_PIDFILE" 2>/dev/null; then
        LOCK_OWNED=true
    fi
}

setup_sudo() {
    $NO_SUDO && return 0
    section_enabled system || section_enabled temp || { $DEEP && section_enabled trash; } \
        || { section_enabled logs && [ "${#SYSTEM_LOG_DIRS[@]}" -gt 0 ]; } || return 0
    if $DRY_RUN; then
        sudo -n true 2>/dev/null && SUDO_OK=true
        return 0
    fi
    info "Some cleanup needs administrator rights; sudo may ask for your password."
    if { [ -t 0 ] && sudo -v; } || sudo -n -v; then
        SUDO_OK=true
        ( while kill -0 "$$" 2>/dev/null; do sudo -n true; sleep 50; done ) >/dev/null 2>&1 &
        SUDO_KEEPALIVE_PID=$!
    else
        failure "sudo unavailable — system-level cleanup skipped"
    fi
}

check_fda() {
    # This is only a heuristic. Actual enumeration failures are always reported.
    if ls "$CLEANUP_HOME/Library/Application Support/com.apple.TCC" >/dev/null 2>&1; then
        HAS_FDA=true
    else
        warn 'Full Disk Access could not be verified; protected locations may fail.'
    fi
}

# ---------------------------------------------------------------------------
# Sections
# ---------------------------------------------------------------------------

# npm 11+ refuses `npm config get cache` ("The cache option is protected");
# read the effective value from the JSON config listing instead.
npm_cache_dir() {
    local json dir
    json=$(npm config list --json </dev/null 2>/dev/null) || return 1
    dir=$(printf '%s\n' "$json" | sed -n 's/^  "cache": "\(.*\)",\{0,1\}$/\1/p')
    # Some npm versions omit the default from the listing: apply npm's
    # documented default ($npm_config_cache, else ~/.npm).
    [ -n "$dir" ] || dir="${npm_config_cache:-$CLEANUP_HOME/.npm}"
    # Refuse JSON-escaped values rather than guess at unescaping them.
    case "$dir" in ''|*\\*) return 1 ;; esac
    printf '%s\n' "$dir"
}

query_cache() {
    local label="$1" output component rest; shift
    if ! output=$("$@" </dev/null 2>"$RUN_DIR/query-error"); then
        warn "$label: could not determine its cache directory; skipped"
        return 1
    fi
    case "$output" in
        /*) ;;
        *) warn "$label returned no absolute cache path; skipped"; return 1 ;;
    esac
    # Accept normal directories on internal/external disks; never system/personal
    # roots, ambiguous multiline output, or symlinked paths. Native tools retain
    # responsibility for the semantics of their configured cache directory.
    case "$output" in *$'\n'*|*$'\r'*) warn "$label returned ambiguous cache output; skipped"; return 1 ;; esac
    output="${output%/}"
    normalize_path "$output"; output="$NORMALIZED_PATH"
    no_symlinks "$output" || { warn "$label cache is symlinked or malformed; skipped"; return 1; }
    case "$output" in
        /|/Users|/Volumes|/Library|/System|/System/*|/usr|/usr/*|/bin|/bin/*|/sbin|/sbin/*|/Applications|/Applications/*|\
        "$CLEANUP_HOME"|"$CLEANUP_HOME/Library"|"$CLEANUP_HOME/Library/Application Support"|\
        "$CLEANUP_HOME/Library/Caches"|"$CLEANUP_HOME/.cache"|\
        "$CLEANUP_HOME/Documents"|"$CLEANUP_HOME/Documents/"*|"$CLEANUP_HOME/Desktop"|"$CLEANUP_HOME/Desktop/"*|\
        "$CLEANUP_HOME/Pictures"|"$CLEANUP_HOME/Pictures/"*|"$CLEANUP_HOME/Music"|"$CLEANUP_HOME/Music/"*|\
        "$CLEANUP_HOME/Movies"|"$CLEANUP_HOME/Movies/"*|"$CLEANUP_HOME/.ssh"|"$CLEANUP_HOME/.ssh/"*|\
        "$CLEANUP_HOME/.gnupg"|"$CLEANUP_HOME/.gnupg/"*|"$CLEANUP_HOME/Library/Keychains"*|\
        "$CLEANUP_HOME/Library/CloudStorage"*|"$CLEANUP_HOME/Library/Mobile Documents"*)
            warn "$label points at a protected directory; skipped"; return 1 ;;
    esac
    rest="${output#/}"
    while [ -n "$rest" ]; do
        component="${rest%%/*}"
        if is_protected "$component" "${MODEL_PROTECT[@]}"; then
            warn "$label cache overlaps a protected model cache; skipped"; return 1
        fi
        case "$rest" in */*) rest="${rest#*/}" ;; *) break ;; esac
    done
    QUERY_PATH="$output"
}


clean_packages() {
    section_start "Package manager caches"
    local cache version help_text flags=()
    if have brew; then
        if query_cache Homebrew brew --cache; then
            # cleanup also deletes old installed versions: measure those too.
            local d
            for d in "$(brew --cellar </dev/null 2>/dev/null)" "$(brew --caskroom </dev/null 2>/dev/null)"; do
                case "$d" in /*) [ -d "$d" ] && TOOL_EXTRA+=("$d") ;; esac
            done
            run_tool "brew" "$QUERY_PATH" brew cleanup --prune=all -s
        fi
        $BREW_AUTOREMOVE && run_tool "brew autoremove" "" brew autoremove
    fi
    if have npm && query_cache npm npm_cache_dir; then
        cache="$QUERY_PATH"
        TOOL_WIPES=true run_tool "npm" "$cache/_cacache" npm --cache "$cache" cache clean --force
        # Respect a configured npm cache instead of hardcoding ~/.npm.
        # Custom _npx locations are left to npm; direct filesystem deletion is
        # restricted to the conventional path supported by our own safety rails.
        if $DEEP && [ "$cache" = "$CLEANUP_HOME/.npm" ]; then rm_path "$cache/_npx"; fi
    fi
    if have yarn; then
        version=$(yarn --version </dev/null 2>/dev/null)
        case "$version" in
            1.*)
                query_cache Yarn yarn cache dir && TOOL_WIPES=true run_tool "yarn" "$QUERY_PATH" yarn cache clean ;;
            *) info "Yarn modern/unavailable: project and offline caches preserved" ;;
        esac
    fi
    if have pnpm && query_cache pnpm pnpm store path; then
        run_tool "pnpm" "$QUERY_PATH" pnpm store prune
    fi
    if have bun && query_cache bun bun pm cache; then
        cache="$QUERY_PATH"
        help_text=$(bun pm cache prune --help </dev/null 2>/dev/null)
        case "$help_text" in
            *--max-age*--dry-run*|*--dry-run*--max-age*)
                # Full removal also destroys Bun's symlinked global store.
                run_tool "bun downloaded packages (>30 days)" "$cache" bun pm cache prune --max-age 30 ;;
            *) info "Bun cache preserved: this version has no verified safe prune command" ;;
        esac
    fi
    if have pip3 && query_cache pip pip3 cache dir; then
        TOOL_WIPES=true run_tool "pip" "$QUERY_PATH" pip3 cache purge
    fi
    # `uv cache prune` removes only unreachable cache entries while preserving
    # files hardlinked/symlinked by active virtual environments.
    if have uv && query_cache uv uv cache dir; then
        run_tool "uv" "$QUERY_PATH" uv cache prune
    fi
    if have conda; then
        run_tool "conda archive/index caches" "" conda clean --tarballs --index-cache -y
    fi
    if have go; then
        if query_cache Go go env GOCACHE; then
            flags=(-cache -testcache)
            help_text=$(go help clean </dev/null 2>/dev/null)
            case "$help_text" in *-fuzzcache*) flags+=(-fuzzcache) ;; esac
            TOOL_WIPES=true run_tool "go" "$QUERY_PATH" go clean "${flags[@]}"
        fi
        if $DEEP && query_cache 'Go modules' go env GOMODCACHE; then
            TOOL_WIPES=true run_tool "go modules" "$QUERY_PATH" go clean -modcache
        fi
    fi
    if have composer && query_cache Composer composer config --global cache-dir --absolute; then
        TOOL_WIPES=true run_tool "composer" "$QUERY_PATH" composer clear-cache
    fi
    have pod && run_tool "cocoapods" "" pod cache clean --all
    # Installed Ruby gems are never uninstalled as part of cache cleanup.
    if $DEEP; then
        rm_path "$CLEANUP_HOME/.cargo/registry/cache"
        rm_path "$CLEANUP_HOME/.cargo/git/checkouts"
        rm_path "$CLEANUP_HOME/.gradle/caches"
    fi
    delete_old_files "$CLEANUP_HOME/.gradle/daemon" "$LOG_DAYS" -name '*.log'
    section_end "packages"
}

# Pin the endpoint once: subsequent commands cannot switch to a remote context.
docker_local_endpoint() {
    local endpoint context
    if [ -n "${DOCKER_CONTEXT:-}" ]; then
        context="$DOCKER_CONTEXT"
        endpoint=$(docker context inspect "$context" --format '{{.Endpoints.docker.Host}}') || { failure 'Cannot inspect Docker context'; return 1; }
    elif [ -n "${DOCKER_HOST:-}" ]; then
        endpoint="$DOCKER_HOST"
    else
        context=$(docker context show) || { failure 'Cannot select Docker context'; return 1; }
        endpoint=$(docker context inspect "$context" --format '{{.Endpoints.docker.Host}}') || { failure 'Cannot inspect Docker context'; return 1; }
    fi
    case "$endpoint" in unix:///*) ;; *) failure "Refusing nonlocal Docker endpoint: $endpoint"; return 1 ;; esac
    # Remove context override: --host must consistently select the pinned socket.
    DOCKER_CMD=(env -u DOCKER_CONTEXT docker --host "$endpoint")
}

docker_timestamp() {
    local stamp="$1"
    case "$stamp" in ????-??-??T??:??:??*Z) ;; *) return 1 ;; esac
    stamp="${stamp%Z}"; stamp="${stamp%%.*}"
    date -j -u -f '%Y-%m-%dT%H:%M:%S' "$stamp" +%s 2>/dev/null
}

# True if a container's image has been replaced by a newer version: the image
# reference it was created from (e.g. "nginx:latest", "myproject-web") now points
# to a different image ID because it was re-pulled or rebuilt, or the old image
# has lost all of its tags. Containers created from a raw image ID are never
# considered superseded.
docker_image_superseded() {
    local img_id="$1" ref="$2" cur tags id_re='^(sha256:)?[a-f0-9]{12,64}$'
    [ -n "$ref" ] && [ -n "$img_id" ] || return 1
    DOCKER_CURRENT_ID=""   # set to the newer image's ID when superseded by one
    [[ "$ref" =~ $id_re ]] && return 1
    if cur=$("${DOCKER_CMD[@]}" image inspect --format '{{.Id}}' "$ref" 2>/dev/null); then
        [ -n "$cur" ] && [ "$cur" != "$img_id" ] || return 1
        DOCKER_CURRENT_ID="$cur"
        return 0
    fi
    tags=$("${DOCKER_CMD[@]}" image inspect --format '{{len .RepoTags}}' "$img_id" 2>/dev/null) || return 1
    [ "$tags" = 0 ]
}

# Prints the removal reason and returns 0 if a stopped container may be removed.
docker_container_eligible() {
    local record="$1" now="$2" state keep created finished img_id ref name stamp epoch
    IFS='|' read -r state keep created finished img_id ref name <<<"$record"
    [ "$keep" != true ] || return 1
    case "$state" in
        created) stamp="$created" ;;
        exited|dead) stamp="$finished" ;;
        *) return 1 ;;
    esac
    if docker_image_superseded "$img_id" "$ref"; then
        echo "superseded by a newer $ref"; return 0
    fi
    epoch=$(docker_timestamp "$stamp") || return 1
    [ "$epoch" -gt 0 ] && [ $((now - epoch)) -gt $((DOCKER_CONTAINER_DAYS * 86400)) ] || return 1
    echo "stopped more than $DOCKER_CONTAINER_DAYS days"
}


# Docker image/build-cache categories may share storage. Preserve its reported
# category sizes rather than manufacturing a byte total from rounded strings.
docker_usage_report() {
    local report
    report=$("${DOCKER_CMD[@]}" system df --format '{{.Type}}: {{.Size}} (reclaimable {{.Reclaimable}})' </dev/null 2>/dev/null) || return 1
    [ -n "$report" ] || return 1
    printf '%s\n' "$report"
}

clean_docker() {
    section_start "Docker"
    if ! have docker; then info "docker not installed"; section_end "docker"; return 0; fi
    docker_local_endpoint || { section_end "docker"; return 1; }
    if ! "${DOCKER_CMD[@]}" info >/dev/null 2>&1; then
        info "Local Docker daemon is unavailable — skipped"
        section_end "docker"; return 0
    fi
    local ids id record check now reason used_ids="" line img_id ref name usage_before="" usage_after
    $DRY_RUN || usage_before=$(docker_usage_report) || usage_before=""
    local format='{{.State.Status}}|{{index .Config.Labels "keep"}}|{{.Created}}|{{.State.FinishedAt}}|{{.Image}}|{{.Config.Image}}|{{.Name}}'
    now=$(date +%s) || { failure 'Cannot obtain current time'; return 1; }

    # Running containers are never touched; report ones on an outdated image.
    if ids=$("${DOCKER_CMD[@]}" container ls -q); then
        while IFS= read -r id; do
            [ -n "$id" ] || continue
            line=$("${DOCKER_CMD[@]}" container inspect --format '{{.Image}}|{{.Config.Image}}|{{.Name}}' "$id" 2>/dev/null) || continue
            IFS='|' read -r img_id ref name <<<"$line"
            used_ids="$used_ids $img_id"
            if docker_image_superseded "$img_id" "$ref"; then
                # Keep the newer image too, so recreating the container needs no re-pull.
                used_ids="$used_ids $DOCKER_CURRENT_ID"
                warn "Running container ${name#/} uses an outdated $ref — recreate it to update (e.g. docker compose up -d)"
            fi
        done <<<"$ids"
    else
        failure 'Cannot list running Docker containers'
    fi

    # Stopped containers: remove superseded ones (any age) and long-stopped ones.
    if ! ids=$("${DOCKER_CMD[@]}" container ls -aq --filter status=exited --filter status=created --filter status=dead); then
        failure 'Cannot list Docker containers'; section_end "docker"; return 1
    fi
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        case "$id" in *[!a-f0-9]*) failure "Invalid Docker container ID: $id"; continue ;; esac
        if ! record=$("${DOCKER_CMD[@]}" container inspect --format "$format" "$id"); then
            failure "Cannot inspect container: $id"; continue
        fi
        name="${record##*|}"; name="${name#/}"
        if ! reason=$(docker_container_eligible "$record" "$now"); then
            # A kept container keeps its image, plus the newer version if one exists.
            img_id=$(printf '%s' "$record" | cut -d'|' -f5)
            ref=$(printf '%s' "$record" | cut -d'|' -f6)
            used_ids="$used_ids $img_id"
            docker_image_superseded "$img_id" "$ref" && used_ids="$used_ids $DOCKER_CURRENT_ID"
            continue
        fi
        if $DRY_RUN; then
            info "Would remove container $name ($reason)"
        else
            # Recheck status, image and keep label immediately before removal.
            if ! check=$("${DOCKER_CMD[@]}" container inspect --format "$format" "$id"); then
                failure "Cannot recheck container: $id"; continue
            fi
            [ "$check" = "$record" ] && docker_container_eligible "$check" "$now" >/dev/null || continue
            # No --force and no --volumes: restarted containers and volumes survive.
            TOOL_DOMAIN=docker run_tool "Remove container $name ($reason)" "" "${DOCKER_CMD[@]}" container rm "$id"
        fi
    done <<<"$ids"

    # Images: everything no remaining container uses is removed (it can be
    # re-pulled) — this covers all unused images older than 3 months and every
    # older version replaced by a newer pull/build. Kept: images in use, the
    # newer version of any image a remaining container is outdated on, and
    # images labeled keep=true. Removed one by one (not `image prune -a`, which
    # would also delete those newer versions); `image rm` without -f refuses
    # anything still in use.
    local images unused=0 target created size keep item
    local unused_tagged=() unused_untagged=()
    if images=$("${DOCKER_CMD[@]}" image ls --no-trunc --format '{{.ID}}|{{.Repository}}:{{.Tag}}|{{.CreatedSince}}|{{.Size}}'); then
        while IFS='|' read -r img_id ref created size; do
            [ -n "$img_id" ] || continue
            case " $used_ids " in *" $img_id "*) continue ;; esac
            keep=$("${DOCKER_CMD[@]}" image inspect --format '{{index .Config.Labels "keep"}}' "$img_id" 2>/dev/null)
            [ "$keep" != true ] || continue
            # Remove tagged refs before untagged IDs so multi-tagged images
            # don't fail with "image is referenced in multiple repositories".
            case "$ref" in
                *"<none>"*) unused_untagged+=("$img_id|<untagged ${img_id#sha256:}>|$created|$size") ;;
                *)          unused_tagged+=("$ref|$ref|$created|$size") ;;
            esac
            unused=$((unused + 1))
        done <<<"$images"
        for item in "${unused_tagged[@]}" "${unused_untagged[@]}"; do
            [ -n "$item" ] || continue
            IFS='|' read -r target ref created size <<<"$item"
            if $DRY_RUN; then
                info "Would remove unused image ${ref:0:60} (created $created, $size)"
            else
                TOOL_DOMAIN=docker run_tool "Remove unused image ${ref:0:60} (created $created, $size)" "" "${DOCKER_CMD[@]}" image rm "$target"
            fi
        done
    else
        failure 'Cannot list Docker images'
    fi
    [ "$unused" -gt 0 ] || info "No unused images"
    TOOL_DOMAIN=docker run_tool "Dangling image layers" "" "${DOCKER_CMD[@]}" image prune -f
    TOOL_DOMAIN=docker run_tool "Unused networks (created >24h ago)" "" "${DOCKER_CMD[@]}" network prune -f --filter 'until=24h'
    if $DEEP; then
        TOOL_DOMAIN=docker run_tool "All unused build cache" "" "${DOCKER_CMD[@]}" builder prune -a -f
    else
        TOOL_DOMAIN=docker run_tool "Build cache" "" "${DOCKER_CMD[@]}" builder prune -f
    fi
    if $DOCKER_VOLUMES; then
        local api major minor
        api=$("${DOCKER_CMD[@]}" version --format '{{.Client.APIVersion}}' 2>/dev/null)
        major="${api%%.*}"; minor="${api#*.}"
        case "$api" in *[!0-9.]*|''|.*|*.*.*) api='' ;; esac
        if [ -n "$api" ] && [ "$major" = 1 ] && [ "$minor" -ge 42 ] 2>/dev/null; then
            # Pin the verified negotiated version, including the caller override.
            # Do not force 1.42: newer engines can require a higher minimum API.
            TOOL_DOMAIN=docker run_tool "Unused anonymous volumes" "" env "DOCKER_API_VERSION=$api" "${DOCKER_CMD[@]}" volume prune -f
        else
            failure "Anonymous-only volume pruning requires Docker API 1.42+; skipped"
        fi
    fi
    if $DRY_RUN; then
        info "Docker removal bytes are unknown (shared layers); excluded from filesystem metrics"
    elif [ -n "$usage_before" ] && usage_after=$(docker_usage_report); then
        info "Docker-reported usage before (rounded; categories may share storage):"
        printf '%s\n' "$usage_before" | sed 's/^/      /'
        info "Docker-reported usage after:"
        printf '%s\n' "$usage_after" | sed 's/^/      /'
        info "Docker usage is not summed or added to host disk-space metrics."
    else
        warn "Docker usage unavailable; removed Docker bytes are unknown, not zero"
    fi
    section_end "docker"
}

clean_dev() {
    section_start "Developer tools (Xcode, simulators)"
    local dev="$CLEANUP_HOME/Library/Developer"
    if app_running '/Contents/MacOS/Xcode' || app_running '/Simulator.app/' || app_running 'xcodebuild'; then
        warn 'Xcode, a build or Simulator is running — developer cleanup skipped'
        section_end "dev"; return 0
    fi
    if [ -d "$dev" ]; then
        clean_dir_contents "$dev/Xcode/DerivedData"
        clean_dir_contents "$dev/CoreSimulator/Caches"
        clean_dir_contents "$dev/Xcode/iOS Device Logs"
        delete_old_files  "$dev/Xcode/UserData/IB Support" -1
        if have xcrun && xcrun --find simctl >/dev/null 2>&1; then
            if $DRY_RUN; then
                local n; n=$(xcrun simctl list devices unavailable 2>/dev/null | grep -c '(unavailable')
                info "Unavailable simulators that would be deleted: ${n:-0}"
            else
                info "Deleting unavailable simulators"
                run_tool "Unavailable simulators" "" xcrun simctl delete unavailable
            fi
        fi
        if $DEEP; then
            clean_xcode_archives
            local ds
            for ds in "iOS DeviceSupport" "watchOS DeviceSupport" "tvOS DeviceSupport" "visionOS DeviceSupport"; do
                delete_old_dirs "$dev/Xcode/$ds" "$DEVICE_SUPPORT_DAYS"
            done
            clean_dir_contents "$dev/Xcode/UserData/Previews/Simulator Devices"
        fi
    else
        info "No Xcode developer data"
    fi
    # iOS/iPadOS firmware downloads (re-downloadable)
    delete_old_files "$CLEANUP_HOME/Library/iTunes/iPhone Software Updates" -1 -name '*.ipsw'
    delete_old_files "$CLEANUP_HOME/Library/iTunes/iPad Software Updates"   -1 -name '*.ipsw'
    section_end "dev"
}

CHROMIUM_BROWSERS=(
    "Google Chrome|/Google Chrome.app/Contents/MacOS/|@AS/Google/Chrome|@HOME/Library/Caches/Google/Chrome"
    "Chrome Canary|/Google Chrome Canary.app/Contents/MacOS/|@AS/Google/Chrome Canary|@HOME/Library/Caches/Google/Chrome Canary"
    "Brave|/Brave Browser.app/Contents/MacOS/|@AS/BraveSoftware/Brave-Browser|@HOME/Library/Caches/BraveSoftware/Brave-Browser"
    "Microsoft Edge|/Microsoft Edge.app/Contents/MacOS/|@AS/Microsoft Edge|@HOME/Library/Caches/Microsoft Edge"
    "Vivaldi|/Vivaldi.app/Contents/MacOS/|@AS/Vivaldi|@HOME/Library/Caches/Vivaldi"
    "Arc|/Arc.app/Contents/MacOS/|@AS/Arc/User Data|@HOME/Library/Caches/Arc"
    "Opera|/Opera.app/Contents/MacOS/|@AS/com.operasoftware.Opera|@HOME/Library/Caches/com.operasoftware.Opera"
    "Chromium|/Chromium.app/Contents/MacOS/|@AS/Chromium|@HOME/Library/Caches/Chromium"
)
CHROMIUM_PROFILE_CACHES=("Cache" "Code Cache" "GPUCache" "DawnCache" "DawnGraphiteCache"
    "DawnWebGPUCache" "Media Cache" "Application Cache" "Service Worker/ScriptCache")
CHROMIUM_ROOT_CACHES=("ShaderCache" "GrShaderCache" "GraphiteDawnCache" "Crashpad/completed"
    "component_crx_cache" "extensions_crx_cache")

clean_browsers() {
    section_start "Browser caches (cookies, history and passwords are kept)"
    local entry name proc support cache prof sub
    for entry in "${CHROMIUM_BROWSERS[@]}"; do
        IFS='|' read -r name proc support cache <<<"$entry"
        resolve_data_path "$support"; support="$DATA_PATH"
        resolve_data_path "$cache"; cache="$DATA_PATH"
        [ -d "$support" ] || [ -d "$cache" ] || continue
        if app_running "$proc"; then warn "$name is running — skipped (quit it and re-run)"; continue; fi
        info "$name"
        clean_dir_contents "$cache"
        for sub in "${CHROMIUM_ROOT_CACHES[@]}"; do rm_path "$support/$sub"; done
        for prof in "$support"/*/; do
            prof="${prof%/}"
            [ -f "$prof/Preferences" ] || continue
            for sub in "${CHROMIUM_PROFILE_CACHES[@]}"; do rm_path "$prof/$sub"; done
            # CacheStorage may contain offline site data; preserve it.
        done
    done

    if [ -d "$AS/Firefox" ] || [ -d "$CLEANUP_HOME/Library/Caches/Firefox" ]; then
        if app_running "/Firefox.app/Contents/MacOS/"; then
            warn "Firefox is running — skipped"
        else
            info "Firefox"
            clean_dir_contents "$CLEANUP_HOME/Library/Caches/Firefox"
            clean_dir_contents "$CLEANUP_HOME/Library/Caches/Mozilla"
            for prof in "$AS/Firefox/Profiles"/*/; do
                prof="${prof%/}"; [ -d "$prof" ] || continue
                rm_path "$prof/startupCache"; rm_path "$prof/shader-cache"
                rm_path "$prof/crashes/submitted"
            done
            clean_dir_contents "$AS/Firefox/Crash Reports/submitted"
        fi
    fi

    if app_running "/Safari.app/Contents/MacOS/"; then
        warn "Safari is running — skipped"
    else
        info "Safari"
        clean_dir_contents "$CLEANUP_HOME/Library/Caches/com.apple.Safari"
        # Shared WebKit caches may belong to another running app; preserve them.
        clean_dir_contents "$CLEANUP_HOME/Library/Containers/com.apple.Safari/Data/Library/Caches"
    fi
    section_end "browsers"
}

ELECTRON_CACHES="Cache;Code Cache;GPUCache;CachedData;DawnCache;DawnGraphiteCache;DawnWebGPUCache;Service Worker/ScriptCache;Crashpad/completed;logs"
# label | pgrep -f pattern | directory | subdirs (';' separated, @e = Electron defaults)
APP_CACHES=(
    "Slack|/Slack.app/Contents/MacOS/|@AS/Slack|@e"
    "Slack (App Store)|/Slack.app/Contents/MacOS/|@HOME/Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Application Support/Slack|@e"
    "Discord|/Discord.app/Contents/MacOS/|@AS/discord|@e"
    "Microsoft Teams classic|/Microsoft Teams.app/|@AS/Microsoft/Teams|@e;tmp"
    "Microsoft Teams|/Microsoft Teams.app/Contents/MacOS/|@HOME/Library/Containers/com.microsoft.teams2/Data/Library|Caches"
    "VS Code|/Visual Studio Code.app/Contents/MacOS/|@AS/Code|@e;CachedExtensionVSIXs;CachedProfilesData"
    "VS Code Insiders|/Visual Studio Code - Insiders.app/|@AS/Code - Insiders|@e;CachedExtensionVSIXs"
    "Cursor|/Cursor.app/Contents/MacOS/|@AS/Cursor|@e;CachedExtensionVSIXs;CachedProfilesData"
    "Windsurf|/Windsurf.app/Contents/MacOS/|@AS/Windsurf|@e;CachedExtensionVSIXs"
    "Antigravity|/Antigravity.app/Contents/MacOS/|@AS/Antigravity|@e;CachedExtensionVSIXs;CachedProfilesData"
    "Zed|/Zed.app/Contents/MacOS/|@HOME/Library/Caches|dev.zed.Zed"
    "Linear|/Linear.app/Contents/MacOS/|@AS/Linear|@e"
    "Claude|/Claude.app/Contents/MacOS/|@AS/Claude|@e"
    "Notion|/Notion.app/Contents/MacOS/|@AS/Notion|@e"
    "Obsidian|/Obsidian.app/Contents/MacOS/|@AS/obsidian|@e"
    "Figma|/Figma.app/Contents/MacOS/|@AS/Figma|@e;DesktopProfile/Cache"
    "Postman|/Postman.app/Contents/MacOS/|@AS/Postman|@e"
    "Signal|/Signal.app/Contents/MacOS/|@AS/Signal|@e"
    "Element|/Element.app/Contents/MacOS/|@AS/Element|@e"
    "GitHub Desktop|/GitHub Desktop.app/|@AS/GitHub Desktop|@e"
    "Docker Desktop|/Docker.app/Contents/MacOS/|@AS/Docker Desktop|@e"
    "Spotify|/Spotify.app/Contents/MacOS/|@AS/Spotify|PersistentCache;Browser/Cache"
    "Steam|/Steam.app/Contents/MacOS/|@AS/Steam|appcache/httpcache;config/htmlcache;logs;dumps"
    "Zoom|/zoom.us.app/Contents/MacOS/|@AS/zoom.us|AutoUpdater;logs"
)

clean_apps() {
    section_start "Application caches"
    local entry label proc dir subs sub list=()
    for entry in "${APP_CACHES[@]}"; do
        IFS='|' read -r label proc dir subs <<<"$entry"
        resolve_data_path "$dir"; dir="$DATA_PATH"
        [ -d "$dir" ] || continue
        if app_running "$proc"; then warn "$label is running — skipped"; continue; fi
        vlog "$label"
        IFS=';' read -r -a list <<<"${subs//@e/$ELECTRON_CACHES}"
        for sub in "${list[@]}"; do rm_path "$dir/$sub"; done
    done
    if $DEEP; then
        info "Unidentified container caches, Mail downloads and saved application state are preserved."
    fi
    section_end "apps"
}

clean_caches() {
    section_start "User caches"
    info "Unidentified ~/Library/Caches and ~/.cache entries are preserved."
    info "Known browser/app caches are handled in their own sections with process checks."
    # Blind sweeps cannot identify running owners, downloaded models or offline data.
    if have qlmanage; then run_tool "Quick Look thumbnails" "" qlmanage -r cache; fi
    section_end "caches"
}

# ---------------------------------------------------------------------------
# Web server & developer service logs
# ---------------------------------------------------------------------------

SERVICE_LOG_DIRS=()   # directories holding only logs (old files deleted, big ones trimmed)
SYSTEM_LOG_DIRS=()    # same, but root-owned (needs sudo)
TRIM_LOG_FILES=()     # single logs inside data/config dirs: only ever trimmed, never deleted

init_service_logs() {
    local d pfx
    for pfx in /opt/homebrew /usr/local; do
        # Homebrew services: nginx, httpd, php-fpm, postgresql@N, redis, mongodb, ...
        [ -d "$pfx/var/log" ] && SERVICE_LOG_DIRS+=("$pfx/var/log")
        # MySQL/MariaDB error logs live inside the data directory: trim only.
        for d in "$pfx/var/mysql"/*.err; do [ -f "$d" ] && TRIM_LOG_FILES+=("$d"); done
    done
    for d in \
        "$CLEANUP_HOME/.pm2/logs" \
        "$CLEANUP_HOME/.config/valet/Log" \
        "$AS/Herd/Log" \
        "/Applications/MAMP/logs" \
        "$CLEANUP_HOME/.minikube/logs" \
        "$CLEANUP_HOME/.local/share"/*/log "$CLEANUP_HOME/.local/share"/*/logs \
        "$CLEANUP_HOME/.local/state"/*/log "$CLEANUP_HOME/.local/state"/*/logs; do
        [ -d "$d" ] && [ ! -L "$d" ] && SERVICE_LOG_DIRS+=("$d")
    done
    # macOS's built-in Apache never rotates access_log/error_log.
    [ -d /private/var/log/apache2 ] && SYSTEM_LOG_DIRS+=(/private/var/log/apache2)
    for d in \
        "$CLEANUP_HOME/.pm2/pm2.log" \
        "$AS/Postgres"/var-*/postgresql.log \
        "$CLEANUP_HOME/.lima"/*/*.log \
        "$CLEANUP_HOME/.colima/_lima"/*/*.log; do
        [ -f "$d" ] && [ ! -L "$d" ] && TRIM_LOG_FILES+=("$d")
    done
}

# True if any process has the file open. Without lsof, assume it is (fail closed).
log_open() {
    have lsof || return 0
    maybe_sudo lsof -t -- "$1" >/dev/null 2>&1
}

# Trim a live log over LIVE_LOG_MAX_MB down to its last LIVE_LOG_KEEP_MB, writing
# back into the same file (same inode) so a server holding it open keeps logging
# normally. A few lines written during the copy itself can be lost.
trim_log() {
    local f before after tmp delta label
    normalize_path "$1"; f="$NORMALIZED_PATH"
    [ -f "$f" ] && [ ! -L "$f" ] || return 0
    is_safe_target "$f" || { failure "Refusing to trim: $f"; return 1; }
    before=$(kb_of "$f") || { failure "Cannot measure log: $f"; return 1; }
    [ "$before" -gt $((LIVE_LOG_MAX_MB * 1024)) ] || return 0
    label="Trim log ${f/#$CLEANUP_HOME/~}"
    if $DRY_RUN; then
        # Like native tools: reported separately, excluded from the candidate total.
        info "$label: would trim to last $LIVE_LOG_KEEP_MB MB (allocation $(human "$before"); excluded from candidate total)"
        return 0
    fi
    tmp="$RUN_DIR/trim.$DISCOVERY_ID.$RANDOM"
    # Drop the first (partial) line of the kept tail.
    if ! maybe_sudo tail -c $((LIVE_LOG_KEEP_MB * 1024 * 1024)) "$f" | tail -n +2 > "$tmp"; then
        rm -f -- "$tmp"; failure "Could not read log for trimming: $f"; return 1
    fi
    if ! maybe_sudo tee "$f" < "$tmp" >/dev/null; then
        rm -f -- "$tmp"; failure "Could not trim log: $f"; return 1
    fi
    rm -f -- "$tmp"
    # Measured like a native-tool operation: before/after allocation of this file.
    if after=$(kb_of "$f"); then
        delta=$((before - after))
        TOOL_REPORTS+=("$label: $(human "$before") -> $(human "$after"); net footprint reduction $(human "$delta") ($delta KiB)")
        SECTION_TOOL_REPORTS+=("${TOOL_REPORTS[${#TOOL_REPORTS[@]}-1]}")
        info "$label: trimmed to last $LIVE_LOG_KEEP_MB MB; measured allocation $(human "$before") -> $(human "$after")"
    else
        UNMEASURED_TOOLS+=("$label (after-measurement failed)")
        SECTION_UNKNOWN_TOOLS=$((SECTION_UNKNOWN_TOOLS + 1))
        failure "Cannot measure log after trimming: $f"
    fi
}

# In a log-only directory: delete files older than LOG_DAYS that no process
# holds open (deleting an open file frees nothing until the process exits),
# then trim any remaining oversized live logs.
clean_service_log_dir() {
    local dir="$1" f list
    [ -d "$dir" ] || return 0
    # Log-named files only: an unknown app's log directory may hold other data.
    discover "$dir" -xdev -type f -mtime +"$LOG_DAYS" \( -name '*.log' -o -name '*.log.*' \
        -o -name '*_log' -o -name '*_log.*' -o -name '*.err' -o -name '*.out' \
        -o -name '*.gz' -o -name '*.bz2' -o -name '*.xz' -o -name '*.[0-9]' \) -print0 || return 1
    list="$MANIFEST"
    while IFS= read -r -d '' f; do
        if log_open "$f"; then vlog "in use, not deleted: $f"; else rm_path "$f"; fi
    done < "$list"
    # Only plain-text live logs are trimmed (never archives or binary files).
    discover "$dir" -xdev -type f -size +"${LIVE_LOG_MAX_MB}"M \( -name '*.log' -o -name '*_log' \
        -o -name '*.err' -o -name '*.out' \) -print0 || return 1
    list="$MANIFEST"
    while IFS= read -r -d '' f; do trim_log "$f"; done < "$list"
}

clean_service_logs() {
    local d
    for d in "${SERVICE_LOG_DIRS[@]}"; do vlog "service logs: $d"; clean_service_log_dir "$d"; done
    for d in "${TRIM_LOG_FILES[@]}"; do trim_log "$d"; done
    if [ "${#SYSTEM_LOG_DIRS[@]}" -gt 0 ]; then
        if $SUDO_OK; then
            CUR_SUDO=true
            for d in "${SYSTEM_LOG_DIRS[@]}"; do clean_service_log_dir "$d"; done
            CUR_SUDO=false
        else
            vlog "Apache logs skipped (needs sudo)"
        fi
    fi
}

clean_logs() {
    section_start "Logs & crash reports"
    clean_service_logs
    delete_old_files "$CLEANUP_HOME/Library/Application Support/CrashReporter" "$LOG_DAYS"
    delete_old_files "$CLEANUP_HOME/Library/Logs" "$LOG_DAYS"
    delete_old_files "$CLEANUP_HOME/.ollama/logs" "$LOG_DAYS"
    delete_old_files "$CLEANUP_HOME/.lmstudio/server-logs" "$LOG_DAYS"
    # Downloaded Ollama app updates (re-downloaded if needed). Skipped while the
    # app or server runs, so an in-progress update is never interrupted.
    if [ -d "$CLEANUP_HOME/Library/Caches/ollama/updates" ]; then
        if app_running '/Ollama.app/Contents/MacOS/' || app_running 'ollama serve'; then
            warn "Ollama is running — its downloaded updates were left alone"
        else
            clean_dir_contents "$CLEANUP_HOME/Library/Caches/ollama/updates"
        fi
    fi
    delete_old_files "$CLEANUP_HOME/.npm/_logs" "$LOG_DAYS"
    section_end "logs"
}

clean_temp() {
    section_start "Temporary files (older than $TEMP_DAYS days)"
    # USER_TEMP is obtained from getconf, never inherited TMPDIR.
    # TemporaryItems can contain protected daemon data; preserve those directories.
    [ -z "$USER_TEMP" ] || delete_old_files "$USER_TEMP" "$TEMP_DAYS" --prune TemporaryItems
    delete_old_files "$CLEANUP_HOME/Downloads" 7 \( -name '*.crdownload' -o -name '*.download' -o -name '*.part' -o -name '*.partial' \)
    if $SUDO_OK; then
        CUR_SUDO=true
        delete_old_files /private/tmp "$TEMP_DAYS" ! -path "$RUN_DIR/*"
        delete_old_files /private/var/tmp "$TEMP_DAYS"
        CUR_SUDO=false
    fi
    section_end "temp"
}

clean_trash() {
    section_start "Trash"
    # Never fall back to Finder's all-volume empty-trash operation.
    clean_dir_contents "$CLEANUP_HOME/.Trash"
    if $DEEP; then
        $SUDO_OK && CUR_SUDO=true
        local v
        for v in /Volumes/*/.Trashes/"$(id -u)"; do [ ! -d "$v" ] || clean_dir_contents "$v"; done
        CUR_SUDO=false
    fi
    section_end "trash"
}


clean_ds_store() {
    local entry list
    # Enumeration and deletion use exactly the same candidate list. Personal
    # document folders and cloud storage are excluded even for metadata files.
    discover "$CLEANUP_HOME" -xdev \( \
        -path "$CLEANUP_HOME/Library" -o -path "$CLEANUP_HOME/Documents" -o \
        -path "$CLEANUP_HOME/Desktop" -o -path "$CLEANUP_HOME/Pictures" -o \
        -path "$CLEANUP_HOME/Movies" -o -path "$CLEANUP_HOME/Music" -o \
        -path "$CLEANUP_HOME/.ssh" -o -path "$CLEANUP_HOME/.gnupg" \
        \) -prune -o -name .DS_Store -type f -print0 || return 1
    list="$MANIFEST"
    while IFS= read -r -d '' entry; do rm_path "$entry"; done < "$list"
}

clean_downloads() {
    section_start "Downloads"
    if $DEEP; then
        info "Installer images older than $DOWNLOAD_INSTALLER_DAYS days (.dmg .pkg .mpkg .xip)"
        delete_old_files "$CLEANUP_HOME/Downloads" "$DOWNLOAD_INSTALLER_DAYS" \
            \( -iname '*.dmg' -o -iname '*.pkg' -o -iname '*.mpkg' -o -iname '*.xip' \)
    else
        info "Old installers in ~/Downloads only removed with --deep"
    fi
    if $DS_STORE; then
        clean_ds_store
    fi
    section_end "downloads"
}

clean_system() {
    section_start "System (sudo)"
    if ! $SUDO_OK; then
        info "Administrator cleanup skipped (use sudo -v before a dry run for sizes)."
        section_end "system"; return 0
    fi
    CUR_SUDO=true
    delete_old_files /Library/Logs "$LOG_DAYS"
    delete_old_files /private/var/log "$LOG_DAYS" \
        \( -name '*.gz' -o -name '*.bz2' -o -name '*.xz' -o -name '*.zip' -o -name '*.[0-9]' -o -name '*.old' \)
    delete_old_files /private/var/log/asl 7 -name '*.asl'
    # System-wide cache ownership cannot be inferred; leave /Library/Caches intact.
    CUR_SUDO=false
    TOOL_DOMAIN=maintenance run_tool "Flush DNS cache" "" sudo -n /usr/bin/dscacheutil -flushcache
    TOOL_DOMAIN=maintenance run_tool "Reload DNS responder" "" sudo -n /usr/bin/killall -HUP mDNSResponder
    if [ -x /usr/sbin/periodic ] && [ -d /etc/periodic ]; then
        run_tool "Periodic maintenance" "" sudo -n /usr/sbin/periodic daily weekly monthly
    fi
    $THIN_SNAPSHOTS && run_tool "Thin local backup snapshots" "" sudo -n /usr/bin/tmutil thinlocalsnapshots / 999999999999999 4
    $ERASE_LOGS && run_tool "Erase unified logs" "" sudo -n /usr/bin/log erase --all
    $FONT_CACHES && run_tool "Remove font caches (log out/reboot afterwards)" "" sudo -n /usr/bin/atsutil databases -remove
    $PURGE_RAM && TOOL_DOMAIN=maintenance run_tool "Purge inactive memory" "" sudo -n /usr/sbin/purge
    section_end "system"
}

report_untouched() {
    section_start "Left alone — review manually if you need more space"
    local entry label path kb
    local items=(
        "Downloads|@HOME/Downloads"
        "iOS device backups|@AS/MobileSync/Backup"
        "Xcode archives|@HOME/Library/Developer/Xcode/Archives"
        "Simulator devices|@HOME/Library/Developer/CoreSimulator/Devices"
        "Ollama models|@HOME/.ollama/models"
        "llama.cpp cache|@HOME/Library/Caches/llama.cpp"
        "Hugging Face cache|@HOME/.cache/huggingface"
        "LM Studio models|@HOME/.lmstudio/models"
        "LM Studio engines|@HOME/.lmstudio/extensions"
        "PyTorch hub models|@HOME/.cache/torch"
        "Whisper models|@HOME/.cache/whisper"
        "vLLM cache|@HOME/.cache/vllm"
        "ModelScope models|@HOME/.cache/modelscope"
        "Maven repo|@HOME/.m2/repository"
        "Docker Desktop disk|@HOME/Library/Containers/com.docker.docker/Data/vms"
        "OrbStack data|@HOME/.orbstack"
        "Colima data|@HOME/.colima"
        "uv cache|@HOME/.cache/uv"
    )
    for entry in "${items[@]}"; do
        IFS='|' read -r label path <<<"$entry"
        resolve_data_path "$path"; path="$DATA_PATH"
        [ -e "$path" ] || continue
        kb=$(kb_of "$path") || { failure "Cannot measure report path: $path"; continue; }
        [ "$kb" -gt 102400 ] && printf '  %-22s %10s  %s%s%s\n' "$label" "$(human "$kb")" "$C_DIM" "$path" "$C_RESET"
    done
    local snaps; snaps=$(tmutil listlocalsnapshots / 2>/dev/null | grep -c 'com.apple')
    [ "${snaps:-0}" -gt 0 ] && info "Time Machine local snapshots: $snaps (only thinned with --thin-snapshots)"
    if have docker && docker_local_endpoint >/dev/null 2>&1 && "${DOCKER_CMD[@]}" info >/dev/null 2>&1; then
        info "Docker usage after cleanup:"
        "${DOCKER_CMD[@]}" system df 2>/dev/null | sed 's/^/      /'
    fi
    SECTION_KB=0
}

run_section() {
    local name="$1" before="$FAIL_COUNT"; shift
    section_enabled "$name" || return 0
    if ! "$@"; then
        [ "$FAIL_COUNT" -gt "$before" ] || failure "Section failed: $name"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

main() {
    parse_args "$@"

    if [ "$(uname -s)" != "Darwin" ]; then err "This script only runs on macOS"; exit 1; fi
    if [ "${EUID:-$(id -u)}" -eq 0 ]; then
        err "Run as your normal user, not root/sudo — the script calls sudo when it needs to."
        exit 1
    fi

    case "$CLEANUP_HOME" in ''|/|*/|*/../*|*/..|*/./*|*/.|*//*) err 'Unsafe home directory'; return 1 ;; esac
    case "$CLEANUP_HOME" in /*) ;; *) err 'Home must be absolute'; return 1 ;; esac
    # Append a sentinel so even a legal home path ending in a newline survives.
    local physical_home
    physical_home=$(cd -P -- "$CLEANUP_HOME" 2>/dev/null && printf '%s/.' "$PWD") || { err 'Home must be an accessible directory'; return 1; }
    CLEANUP_HOME="${physical_home%/.}"
    [ "$CLEANUP_HOME" != / ] && [ "$(stat -f %u "$CLEANUP_HOME")" = "$(id -u)" ] || { err 'Home must be owned by the current user'; return 1; }
    AS="$CLEANUP_HOME/Library/Application Support"
    # Run tools from a neutral directory: yarn/npm/pnpm act on the project in the
    # current directory (e.g. `yarn cache clean` inside a Yarn zero-install repo
    # would delete its committed .yarn/cache).
    cd / || { err 'Cannot change to /'; return 1; }
    RUN_DIR=$(mktemp -d /private/tmp/sys-cleanup-mac.XXXXXXXX) || return 1
    trap cleanup_on_exit EXIT
    chmod 700 "$RUN_DIR" || return 1
    acquire_lock
    USER_TEMP=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)
    normalize_path "${USER_TEMP%/}"; USER_TEMP="$NORMALIZED_PATH"
    case "$USER_TEMP" in /private/var/folders/*/*/T) ;; *) USER_TEMP="" ;; esac
    if [ -n "$USER_TEMP" ]; then
        no_symlinks "$USER_TEMP" && [ "$(stat -f %u "$USER_TEMP" 2>/dev/null)" = "$(id -u)" ] || USER_TEMP=""
    fi
    init_service_logs
    trap 'echo; err "interrupted"; exit 130' INT TERM

    printf '%ssys_cleanup_mac.sh v%s (%s)%s  macOS %s  %s\n' "$C_BOLD" "$VERSION" "$UPDATED" "$C_RESET" \
        "$(sw_vers -productVersion 2>/dev/null)" \
        "$($DRY_RUN && echo "[DRY RUN]")$($DEEP && echo " [DEEP]")"

    local sections="$ALL_SECTIONS"
    [ -n "$ONLY" ] && sections="$ONLY"
    [ -n "$SKIP" ] && info "Skipping: $SKIP"
    info "Sections: $sections"

    if ! $DRY_RUN && ! $ASSUME_YES; then
        if [ ! -t 0 ]; then err "not running on a terminal — pass --yes to run unattended"; exit 1; fi
        printf '\n  Quit browsers and apps for best results. Proceed? [y/N] '
        local ans; read -r ans
        case "$ans" in y|Y|yes|YES) ;; *) echo "  Aborted."; exit 0 ;; esac
    fi

    check_fda
    setup_sudo
    local free_before; free_before=$(free_kb) || free_before=""

    run_section packages clean_packages
    run_section docker clean_docker
    run_section dev clean_dev
    run_section browsers clean_browsers
    run_section apps clean_apps
    run_section caches clean_caches
    run_section logs clean_logs
    run_section temp clean_temp
    run_section trash clean_trash
    run_section downloads clean_downloads
    run_section system clean_system
    run_section report report_untouched

    local free_after; free_after=$(free_kb) || free_after=""
    printf '\n%s==> Summary%s\n' "$C_BOLD" "$C_RESET"
    local line; for line in "${SUMMARY[@]}"; do info "$line"; done
    if $ACCOUNTING_INCOMPLETE; then
        warn 'Accounting is incomplete; affected byte totals below are partial. See accounting errors above.'
    fi
    if $DRY_RUN; then
        info "Unique filesystem candidate allocation: $(human_bytes "$PREVIEW_BYTES") ($PREVIEW_BYTES bytes)"
        info "This is referenced allocation, not predicted free space; hard-linked inodes are counted once."
        info "Native-tool/Docker removals are unknown and excluded from that total."
        info "Dry run: no cleanup candidates were deleted."
    else
        info "Confirmed direct removals: $DIRECT_FILES file entries, $DIRECT_DIRS directories, $DIRECT_SYMLINKS symlinks, $DIRECT_OTHER other entries"
        info "Logical size referenced by removed files: $(human_bytes "$DIRECT_LOGICAL_BYTES") ($DIRECT_LOGICAL_BYTES bytes; hard-linked inodes counted once)"
        info "Allocated blocks on removed last links/directories: $(human_bytes "$DIRECT_LASTLINK_BYTES") ($DIRECT_LASTLINK_BYTES bytes; not guaranteed reclaimed)"
        info "Native-tool footprint measurements: ${#TOOL_REPORTS[@]} (per operation; not summed because roots or hard links can overlap)"
        local tool_report; for tool_report in "${TOOL_REPORTS[@]}"; do info "  $tool_report"; done
        if [ "${#UNMEASURED_TOOLS[@]}" -gt 0 ]; then
            info "Native cleanup operations without a byte measurement: ${#UNMEASURED_TOOLS[@]}"
            local unmeasured; for unmeasured in "${UNMEASURED_TOOLS[@]}"; do info "  $unmeasured"; done
        fi
        if [ -n "$free_before" ] && [ -n "$free_after" ]; then
            info "Home filesystem available: $(human "$free_before") -> $(human "$free_after"); observed change $(human $((free_after - free_before))) ($((free_after - free_before)) KiB)"
        else
            info "Home filesystem available-space change: unknown"
        fi
        info "Free-space changes include other activity; APFS snapshots/clones and open deleted files can retain storage."
        info "Docker's rounded usage is reported separately; these different metrics are never added together."
    fi
    [ "$FAIL_COUNT" -eq 0 ] || info "$FAIL_COUNT error/refusal report(s); successful partial removals are included above."
    [ "$FAIL_COUNT" -eq 0 ]
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
