#!/usr/bin/env bash
set -Eeuo pipefail

# ---------------------------------------------------------------------------
# v2.7.1 (2026-12-08) — revised by Antigravity (Gemini) at the maintainer's request.
#
# Changes in this revision:
#   * Ollama blob cleanup now removes ONLY orphaned blobs not referenced by
#     any manifest (instead of deleting blobs >90d old, which broke active
#     models pulled >90d ago).
#   * Watchtower standalone upgrades now pass DOCKER_API_VERSION, --network
#     host, and a 3600s timeout (fixes Docker API 1.25 errors on modern daemons).
#   * Catch-all /var/log cleanup now excludes /var/log/audit and binary login
#     databases (lastlog, wtmp, btmp, faillog).
#   * Fixed pipefail abort in Resilio archive du sizing on unreadable files.
#   * Added non-blocking single-run PID lock (/run/sys_cleanup.pid) for
#     cleanup and docker-only modes; moved require_root after parse_args so
#     --help works without sudo.
#   * Safe atomic self-update with bash -n syntax validation (no in-place
#     truncation); fixed stale >10MiB messages to use LIVE_LOG_DELETE_MB.
#   * Added DPkg::Lock::Timeout=300 to apt_opts, Proxmox kernel support
#     (proxmox-kernel-*/pve-kernel-*) in old-kernel cleanup, Flatpak unused
#     runtime cleanup, and uv/npm/yarn package-manager cache cleanup.
#   * Removed outdated apt-key deprecation hint.
#
# v2.7.0 (2026-12-07) — revised by Claude Opus 5.5 at the maintainer's request.
#
# Changes in this revision:
#   * The Docker section now does everything by default - no flags needed:
#     container upgrades and deletion of unused anonymous volumes are on
#     (opt out with --no-upgrade-containers / --keep-docker-volumes).
#   * Upgrades pull each running container's image first and only recreate
#     containers whose image changed, and never across a major version
#     (e.g. mongo:latest 8 -> 9): those are held back and the tag is pointed
#     back at the running image. Only registry images are pulled.
#   * Image retention keeps one image per repository (DOCKER_IMAGE_MAX_PER_REPO=1)
#     and never removes deliberate rollback tags (:rollback, :prev, ...).
#   * Post-upgrade check ignores containers that were already unhealthy.
#
# v2.6.0 (2026-12-06) — revised by Claude Opus 5.5 at the maintainer's request.
#
# Changes in this revision:
#   * Docker image retention rewritten to work on image IDs instead of
#     names. Digest-only references ("repo@sha256:...") were previously
#     skipped entirely (tag "<none>") and are not "dangling" either, so they
#     piled up forever (e.g. 8+ copies of clickhouse-server). They are now
#     counted and removed like any other superseded image.
#   * Retention is a per-repository cap: in-use images are always kept,
#     plus unused rollback copies up to DOCKER_IMAGE_MAX_PER_REPO total
#     (default 1) and at most DOCKER_IMAGE_UNUSED_BACKUPS unused (default 1).
#     "Newest" now uses the real creation date, not `docker images` order.
#   * In-use detection matches container image IDs, so containers running
#     a bare/untagged image ID are protected correctly.
#   * Compose v1/v2 name variants ("proj_svc" vs "proj-svc") count as one
#     repository.
#   * New --upgrade-containers: pulls newer images for each running
#     container's tag and recreates it (compose projects via compose,
#     standalone containers via Watchtower run-once), then reports pinned
#     version tags that have newer releases on Docker Hub.
#   * New --docker-only mode, which accepts --dry-run to preview all
#     Docker removals and upgrades without changing anything.
#   * Running containers are never touched except by --upgrade-containers:
#     `docker system prune` (which deleted every stopped container and
#     unused network) is replaced by a stopped-container cleanup that keeps
#     anything with a restart policy or a volume; networks are left alone.
#     Upgrades skip standalone containers holding anonymous volumes, give
#     containers 60s to stop cleanly, and verify afterwards that
#     everything previously running is running/healthy again.
#   * Unused Docker volumes are now reported every run (largest first).
#     New opt-in --prune-docker-volumes deletes unused anonymous volumes
#     older than DOCKER_VOLUME_MIN_AGE_DAYS; named volumes never.
#
# v2.5.1 (2026-08-29) — reviewed and revised by Claude Sonnet 5, an Anthropic
# AI model (id: claude-sonnet-5), at the maintainer's request.
#
# Changes in this revision:
#   * Resilio Sync archive cleanup now also searches /media (secondary
#     drives such as /media/data), and reports freed space measured with
#     du, since those archives usually sit on a filesystem other than /.
#   * Resilio Sync archive-folder cleanup now matches ".sync/Archive",
#     ".sync/archive", and a bare ".archive" (case-insensitive), instead of
#     only the exact-case ".sync/Archive" path - naming has varied across
#     Resilio versions/platforms.
#   * RETENTION_COUNT (rsync snapshot backups, --backup-only/--prune-only)
#     lowered from 4 to 2 at the maintainer's request, keeping one older
#     fallback snapshot in case the newest one turns out bad.
#
# v2.5.0 (2026-08-29) — reviewed and revised by Claude Sonnet 5, an Anthropic
# AI model (id: claude-sonnet-5), at the maintainer's request: this script
# runs on many machines with different installed services and images, so
# cleanup needs to be safe and effective without per-host tuning.
#
# Changes in this revision:
#   * Docker image pruning is now automatic and needs no configuration:
#     images referenced by any container (running or stopped) are always
#     kept; among images nothing references, only the single newest tag
#     per repository is kept (its one allowed "backup") and older tags of
#     that repository are removed - this now runs unconditionally, not
#     just behind --prune-docker-images. DOCKER_IMAGE_KEEP defaults to
#     empty; it's an override for edge cases, not a required setup step.
#   * --prune-docker-images is now purely an intensifier: it additionally
#     removes a repository's last tag when zero containers reference it
#     (e.g. no lingering `docker run` history), for hosts that want images
#     they don't currently use gone entirely rather than kept as a backup.
#   * LIVE_LOG_DELETE_MB raised from 10 to 50 - the size at which a known
#     service's live log gets deleted / a mailbox gets trimmed.
#   * Added a catch-all pass over all of /var/log (journal directory
#     excluded) that removes any file over that same 50MB regardless of
#     which service wrote it, so machines running software outside the
#     curated per-service list above still get their oversized logs
#     cleaned up.
# ---------------------------------------------------------------------------

VERSION="2.7.1"
UPDATED="2026-12-08"

echo "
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


Version: $VERSION    Updated: $UPDATED

"

SCRIPT_PATH="$(readlink -f -- "$0" 2>/dev/null || realpath "$0")"
SCRIPT_DIR="$(cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd -P)"

# ---------------------------------------------------------------------------
# Backup configuration
# Adjust these defaults before enabling the timer on a real server.
# ---------------------------------------------------------------------------

SOURCE_DIRS=(
    "/etc"
    "/home"
    "/root"
    "/usr/local"
    "/opt"
    "/srv"
)
BACKUP_ROOT="/srv/backups/sys_cleanup_snapshots"
SNAPSHOT_PREFIX="backup"
LOG_FILE="/var/log/sys_cleanup_backup.log"
LOCK_FILE="/var/lock/sys_cleanup_backup.lock"
STATE_FILE="/var/lib/sys_cleanup_backup/last_successful_backup.state"
EXCLUDES_FILE="/etc/sys_cleanup/backup-excludes.txt"
RETENTION_COUNT=2
BACKUP_MIN_DAYS=14
BACKUP_ROOT_MARKER_NAME=".sys_cleanup_backup_root"

# Leave self-update disabled by default. A local customized script should not
# overwrite itself from a remote URL unless you explicitly re-enable it.
ENABLE_SELF_UPDATE=false
SELF_UPDATE_URL="https://raw.githubusercontent.com/c2theg/srvBuilds/master/sys_cleanup.sh"

# Restore examples:
#   rsync -aHAX /srv/backups/sys_cleanup_snapshots/snapshots/backup-2026-04-05_07-00-00/etc/nginx/nginx.conf /etc/nginx/nginx.conf
#   rsync -aHAX /srv/backups/sys_cleanup_snapshots/snapshots/backup-2026-04-05_07-00-00/home/ubuntu/ /home/ubuntu/

# ---------------------------------------------------------------------------
# Docker image cleanup configuration
# ---------------------------------------------------------------------------

# Optional manual override, empty by default: entries here are always
# protected from Docker image pruning, on top of the automatic rules in
# prune_unused_docker_images() (see "Cleanup helpers" below). Use
# "repository:tag" for an exact match, or a bare "repository" to protect
# every tag of that repository. Only needed for edge cases the automatic
# rules don't cover.
DOCKER_IMAGE_KEEP=()

# Tags that deploy scripts use for a deliberate rollback copy (e.g.
# "app:rollback", "app:prev"). Images with such a tag are never removed by
# image retention. Set to "" to disable.
DOCKER_IMAGE_KEEP_TAGS_REGEX='^(rollback|prev|previous|backup)$'

# Per-repository image cap. Images used by a container are always kept;
# unused images are kept as rollback copies only while the repository has
# fewer than DOCKER_IMAGE_MAX_PER_REPO images, and never more than
# DOCKER_IMAGE_UNUSED_BACKUPS of them. --prune-docker-images keeps none.
DOCKER_IMAGE_MAX_PER_REPO=1
# (Default 1: a repository with a running container keeps only what is in
#  use - e.g. just redis:latest, no older redis kept as a rollback. A
#  repository nothing uses keeps its newest image. Set 2 to keep one
#  rollback copy next to the running version.)
DOCKER_IMAGE_UNUSED_BACKUPS=1

# Used by --upgrade-containers to recreate standalone (non-compose)
# containers with their existing settings. nickfedor/watchtower is the
# maintained fork; containrrr/watchtower is archived and fails against
# current Docker API versions.
WATCHTOWER_IMAGE="nickfedor/watchtower:latest"

# --prune-docker-volumes only deletes unused anonymous volumes created at
# least this many days ago. Named volumes are never deleted automatically.
DOCKER_VOLUME_MIN_AGE_DAYS=7

# Stopped containers without a restart policy and without volumes are
# removed once they have been stopped this many days (see
# prune_stopped_docker_containers for everything that is always kept).
DOCKER_STOPPED_MIN_AGE_DAYS=7

# --upgrade-containers: seconds a container gets to shut down cleanly before
# being killed (databases need more than Docker's default 10s), and how long
# to wait for recreated containers to come back running/healthy.
DOCKER_STOP_TIMEOUT=60
DOCKER_VERIFY_WAIT=90

# ---------------------------------------------------------------------------
# Runtime flags
# ---------------------------------------------------------------------------

RUN_MODE="cleanup"
DRY_RUN=false
FORCE_BACKUP=false
WITH_UPGRADES=false
RECLAIM_RAM=false
DIAGNOSTICS=false
PRUNE_DOCKER_IMAGES=false
UPGRADE_CONTAINERS=true      # opt out: --no-upgrade-containers
PRUNE_DOCKER_VOLUMES=true    # opt out: --keep-docker-volumes

# ---------------------------------------------------------------------------
# Runtime state
# ---------------------------------------------------------------------------

LOG_FILE_READY=false
BACKUP_ROOT_REAL=""
SNAPSHOT_DIR=""
SNAPSHOT_DIR_REAL=""
INCOMPLETE_SNAPSHOT_DIR=""
LOCK_FD=""
LOCK_DIR_FALLBACK=""
CLEANUP_PIDFILE="/run/sys_cleanup.pid"
CLEANUP_LOCK_OWNED=false
SUMMARY=()
DOCKER_VOLUMES_UNUSED_BEFORE=()
DOCKER_UPGRADED_COUNT=0

# ---------------------------------------------------------------------------
# Root requirement
# ---------------------------------------------------------------------------

require_root() {
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        echo "sys_cleanup.sh must be run as root." >&2
        echo "Manual cleanup run : sudo bash $0" >&2
        echo "Manual backup run  : sudo bash $0 --backup-only --force" >&2
        echo "Root cron for cleanup: sudo crontab -e" >&2
        exit 1
    fi
}

acquire_cleanup_lock() {
    local existing_pid
    existing_pid=$(cat "$CLEANUP_PIDFILE" 2>/dev/null || true)
    if [ -n "$existing_pid" ] && [ "$existing_pid" != "$$" ] && kill -0 "$existing_pid" 2>/dev/null \
        && tr '\0' ' ' < "/proc/$existing_pid/cmdline" 2>/dev/null | grep -q 'sys_cleanup\.sh'; then
        die "Another sys_cleanup.sh run is already active (PID $existing_pid)."
    fi
    echo "$$" > "$CLEANUP_PIDFILE"
    CLEANUP_LOCK_OWNED=true
}

# ---------------------------------------------------------------------------
# Generic helpers
# ---------------------------------------------------------------------------

timestamp() { date '+%Y-%m-%d %H:%M:%S %Z'; }

log_line() {
    local level="$1"
    shift
    local line
    line="[$(timestamp)] [$level] $*"
    printf '%s\n' "$line"
    if $LOG_FILE_READY; then
        printf '%s\n' "$line" >> "$LOG_FILE" 2>/dev/null || true
    fi
}

log_info() { log_line "INFO" "$@"; }
log_warn() { log_line "WARN" "$@"; }
log_error() { log_line "ERROR" "$@"; }

die() {
    log_error "$@"
    exit 1
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

resolve_path_any() {
    readlink -f -- "$1" 2>/dev/null || realpath -m -- "$1"
}

resolve_path_existing() {
    readlink -f -- "$1" 2>/dev/null || realpath -e -- "$1"
}

path_is_same_or_under() {
    local candidate="$1"
    local parent="$2"
    [ "$candidate" = "$parent" ] || [[ "$candidate" == "$parent/"* ]]
}

# Free space (bytes) on the filesystem holding the given path (default /).
free_space() { df -P -B1 "${1:-/}" | awk 'NR==2 {print $4}'; }
ram_used() { free -b | awk '/Mem/ {print $3}'; }

usage() {
    cat <<EOF
Usage:
  $0                       (normal run: everything below happens automatically)
  $0 [--with-upgrades] [--reclaim-ram] [--diagnostics] [--prune-docker-images]
     [--no-upgrade-containers] [--keep-docker-volumes]
  $0 --docker-only [--dry-run] [--prune-docker-images]
                   [--no-upgrade-containers] [--keep-docker-volumes]
  $0 --backup-only [--dry-run] [--force]
  $0 --prune-only [--dry-run]
  $0 --help

Modes:
  default          Run the cleanup workflow only.
  --docker-only    Run only the Docker section (upgrades, prune, image retention).
  --backup-only    Run the rsync snapshot backup workflow only.
  --prune-only     Run retention pruning only; do not create a new snapshot.

Options (cleanup mode):
  --with-upgrades        Also run apt-get upgrade / dist-upgrade.
  --reclaim-ram          Drop page caches, compact memory, and cycle swap.
  --diagnostics          Run the slow full-disk usage scans and reports.
  --prune-docker-images  Images are always trimmed to at most
                         DOCKER_IMAGE_MAX_PER_REPO (${DOCKER_IMAGE_MAX_PER_REPO}) per repository, with
                         at most ${DOCKER_IMAGE_UNUSED_BACKUPS} unused rollback copy. This flag keeps
                         zero unused images: anything no container uses is
                         removed, except entries in DOCKER_IMAGE_KEEP. Off
                         by default since an occasionally-run image may
                         look unused between runs.

  Docker (automatic whenever Docker is installed):
    - containers are upgraded to the newest image of the tag they run
      (registry images only; same major version only; pinned version tags
      are reported, not changed; each upgraded service restarts briefly,
      then everything is checked to be running/healthy again)
    - images: keeps what is in use, else the newest per repository, plus
      rollback tags (${DOCKER_IMAGE_KEEP_TAGS_REGEX})
    - unused *anonymous* volumes older than ${DOCKER_VOLUME_MIN_AGE_DAYS} days are deleted (named
      volumes never); stopped containers without volumes/restart policy
      older than ${DOCKER_STOPPED_MIN_AGE_DAYS} days are removed; build cache is cleared
  --no-upgrade-containers  Skip the container upgrades.
  --keep-docker-volumes    Only report unused volumes; delete none.

Options (docker-only mode):
  --dry-run        Show what would be removed/upgraded without changing anything.
                   Recommended the first time on a new machine.

Options (backup/prune modes):
  --dry-run        Pass --dry-run to rsync and log prune actions without deleting.
  --force          Ignore the ${BACKUP_MIN_DAYS}-day backup wait window (backup only).

  --help           Show this help text.
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --backup-only)
                RUN_MODE="backup"
                ;;
            --prune-only)
                RUN_MODE="prune"
                ;;
            --dry-run)
                DRY_RUN=true
                ;;
            --force)
                FORCE_BACKUP=true
                ;;
            --with-upgrades)
                WITH_UPGRADES=true
                ;;
            --reclaim-ram)
                RECLAIM_RAM=true
                ;;
            --diagnostics)
                DIAGNOSTICS=true
                ;;
            --prune-docker-images)
                PRUNE_DOCKER_IMAGES=true
                ;;
            --upgrade-containers)
                UPGRADE_CONTAINERS=true      # default; kept for compatibility
                ;;
            --no-upgrade-containers)
                UPGRADE_CONTAINERS=false
                ;;
            --prune-docker-volumes)
                PRUNE_DOCKER_VOLUMES=true    # default; kept for compatibility
                ;;
            --keep-docker-volumes)
                PRUNE_DOCKER_VOLUMES=false
                ;;
            --docker-only)
                RUN_MODE="docker"
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            *)
                echo "Unknown option: $1" >&2
                usage >&2
                exit 1
                ;;
        esac
        shift
    done

    if [ "$RUN_MODE" = "cleanup" ] && { $DRY_RUN || $FORCE_BACKUP; }; then
        die "--dry-run and --force are only valid with --docker-only, --backup-only or --prune-only"
    fi

    if [ "$RUN_MODE" != "backup" ] && $FORCE_BACKUP; then
        die "--force is only valid with --backup-only"
    fi

    if [ "$RUN_MODE" != "cleanup" ] && { $WITH_UPGRADES || $RECLAIM_RAM || $DIAGNOSTICS; }; then
        die "--with-upgrades, --reclaim-ram, and --diagnostics are only valid in cleanup mode"
    fi

    if { [ "$RUN_MODE" = "backup" ] || [ "$RUN_MODE" = "prune" ]; } \
        && $PRUNE_DOCKER_IMAGES; then
        die "--prune-docker-images is only valid in cleanup or --docker-only mode"
    fi
}

cleanup_on_exit() {
    if [ -n "${INCOMPLETE_SNAPSHOT_DIR:-}" ] && [ -d "$INCOMPLETE_SNAPSHOT_DIR" ]; then
        rm -rf -- "$INCOMPLETE_SNAPSHOT_DIR" 2>/dev/null || true
        log_warn "Removed incomplete snapshot directory: $INCOMPLETE_SNAPSHOT_DIR"
    fi

    if [ -n "${LOCK_FD:-}" ]; then
        eval "exec ${LOCK_FD}>&-" 2>/dev/null || true
        LOCK_FD=""
    fi

    if [ -n "${LOCK_DIR_FALLBACK:-}" ] && [ -d "$LOCK_DIR_FALLBACK" ]; then
        rmdir "$LOCK_DIR_FALLBACK" 2>/dev/null || true
        LOCK_DIR_FALLBACK=""
    fi

    if $CLEANUP_LOCK_OWNED && [ "$(cat "$CLEANUP_PIDFILE" 2>/dev/null || true)" = "$$" ]; then
        rm -f -- "$CLEANUP_PIDFILE" 2>/dev/null || true
        CLEANUP_LOCK_OWNED=false
    fi
}

on_error() {
    local exit_code=$?
    local line_no="$1"
    local command_text="${2:-unknown}"
    log_error "Command failed at line ${line_no} with exit ${exit_code}: ${command_text}"
    exit "$exit_code"
}

trap 'on_error $LINENO "$BASH_COMMAND"' ERR
trap cleanup_on_exit EXIT

# ---------------------------------------------------------------------------
# Cleanup helpers
# ---------------------------------------------------------------------------

LIVE_LOG_DELETE_MB=50
LIVE_LOG_DELETE_BYTES=$((LIVE_LOG_DELETE_MB * 1024 * 1024))
LIVE_LOG_REMOVED_LAST=0
MAILBOX_TRIMMED_LAST=0

delete_live_logs_over_limit() {
    LIVE_LOG_REMOVED_LAST=0
    local log_path size_bytes
    for log_path in "$@"; do
        [ -f "$log_path" ] || continue
        size_bytes=$(stat -c '%s' "$log_path" 2>/dev/null || echo 0)
        if [ "${size_bytes:-0}" -gt "$LIVE_LOG_DELETE_BYTES" ]; then
            rm -f -- "$log_path" 2>/dev/null || true
            if [ ! -e "$log_path" ]; then
                LIVE_LOG_REMOVED_LAST=$(( LIVE_LOG_REMOVED_LAST + 1 ))
                echo "    [>] removed live log >${LIVE_LOG_DELETE_MB}MiB: $log_path"
            fi
        fi
    done
}

delete_live_logs_in_dir_over_limit() {
    LIVE_LOG_REMOVED_LAST=0
    local dir="$1" log_path size_bytes
    [ -d "$dir" ] || return 0
    while IFS= read -r -d '' log_path; do
        size_bytes=$(stat -c '%s' "$log_path" 2>/dev/null || echo 0)
        if [ "${size_bytes:-0}" -gt "$LIVE_LOG_DELETE_BYTES" ]; then
            rm -f -- "$log_path" 2>/dev/null || true
            if [ ! -e "$log_path" ]; then
                LIVE_LOG_REMOVED_LAST=$(( LIVE_LOG_REMOVED_LAST + 1 ))
                echo "    [>] removed live log >${LIVE_LOG_DELETE_MB}MiB: $log_path"
            fi
        fi
    done < <(find "$dir" -maxdepth 1 -type f -print0 2>/dev/null)
}

trim_mailbox_to_limit() {
    MAILBOX_TRIMMED_LAST=0
    local mailbox_path="$1" size_bytes temp_file new_size start_offset
    [ -f "$mailbox_path" ] || return 0

    size_bytes=$(stat -c '%s' "$mailbox_path" 2>/dev/null || echo 0)
    [ "${size_bytes:-0}" -gt "$LIVE_LOG_DELETE_BYTES" ] || return 0

    temp_file=$(mktemp /tmp/sys_cleanup_mailbox.XXXXXX 2>/dev/null || true)
    if [ -z "${temp_file:-}" ]; then
        echo "    [!] could not create temp file for mailbox trim: $mailbox_path"
        return 0
    fi

    # Pass 1: record only the byte offset of each "From " separator, then
    # pick the earliest message boundary that keeps the tail of the file
    # within the limit. Only offsets stay in memory, so mailboxes of any
    # size are safe. Pass 2 (tail -c) copies from that boundary.
    if start_offset=$(LC_ALL=C awk -v max_bytes="$LIVE_LOG_DELETE_BYTES" '
        /^From / { offsets[++msg_count] = bytes_seen }
        { bytes_seen += length($0) + 1 }
        END {
            if (msg_count == 0) {
                exit 2
            }
            for (i = 1; i <= msg_count; i++) {
                if (bytes_seen - offsets[i] <= max_bytes) {
                    print offsets[i]
                    exit 0
                }
            }
            exit 3
        }
    ' "$mailbox_path"); then
        if tail -c +"$(( start_offset + 1 ))" -- "$mailbox_path" > "$temp_file" \
            && cat -- "$temp_file" > "$mailbox_path"; then
            new_size=$(stat -c '%s' "$mailbox_path" 2>/dev/null || echo 0)
            if [ "${new_size:-0}" -le "$LIVE_LOG_DELETE_BYTES" ]; then
                MAILBOX_TRIMMED_LAST=1
                echo "    [>] trimmed mailbox to newest full messages <=${LIVE_LOG_DELETE_MB}MiB: $mailbox_path"
            fi
        fi
    elif tail -c "$LIVE_LOG_DELETE_BYTES" -- "$mailbox_path" > "$temp_file" \
        && cat -- "$temp_file" > "$mailbox_path"; then
        MAILBOX_TRIMMED_LAST=1
        echo "    [>] byte-trimmed mailbox to newest ${LIVE_LOG_DELETE_MB}MiB: $mailbox_path"
    fi

    rm -f -- "$temp_file"
}

docker_image_is_kept() {
    local image_ref="$1" keep_entry
    for keep_entry in "${DOCKER_IMAGE_KEEP[@]}"; do
        if [[ "$keep_entry" == *:* ]]; then
            [ "$image_ref" = "$keep_entry" ] && return 0
        else
            [[ "$image_ref" == "$keep_entry":* || "$image_ref" == "$keep_entry"@* ]] && return 0
        fi
    done
    return 1
}

# Normalize an image reference the way `docker images` prints it, so a
# container created from "redis" or "docker.io/library/redis" matches the
# image listed as "redis:latest".
docker_normalize_ref() {
    local ref="$1" last
    ref="${ref#docker.io/library/}"
    ref="${ref#docker.io/}"
    ref="${ref#index.docker.io/library/}"
    ref="${ref#index.docker.io/}"
    last="${ref##*/}"
    if [[ "$ref" != *@* && "$last" != *:* ]]; then
        ref="$ref:latest"
    fi
    printf '%s' "$ref"
}

# Compose v1 names built images "project_service" and v2 names them
# "project-service", so one app often lingers under both spellings on
# long-lived hosts. Treat those as the same repository when counting copies.
docker_repo_group() {
    local repo="$1"
    printf '%s' "${repo//_/-}"
}

# Image retention that needs no per-machine configuration. Works on image
# IDs (not names), so tag refs and digest-only refs ("repo@sha256:...") of
# the same image are counted once, and digest-only leftovers are no longer
# invisible to cleanup.
#   - Any image used by a container (running or stopped, matched by image
#     ID or by the name the container was created from) is never touched.
#   - Per repository, at most DOCKER_IMAGE_MAX_PER_REPO images are kept in
#     total, of which at most DOCKER_IMAGE_UNUSED_BACKUPS may be unused
#     "rollback" copies. In-use images always stay, even past the cap.
#   - Backups are chosen by real creation date (docker image inspect),
#     preferring images that still carry a tag over digest-only leftovers.
#   - aggressive=true (--prune-docker-images) keeps zero unused images.
#   - DOCKER_IMAGE_KEEP entries are always protected and not counted.
prune_unused_docker_images() {
    local aggressive="${1:-false}" dry_run="${2:-false}"
    local id ref repo tag digest group key line in_use allowed kept created
    local cid_image cid_ref removed=0 failed=0 backups_kept=0
    local -A used_ids=() used_refs=() id_created=() group_ids=() group_id_refs=()
    local -A id_tagged=() id_protected=() group_id_repo=() used_spellings=()
    local -a remove_refs=() candidates=() sorted=() refs=()

    # Note: "repo@sha256:..." rows that share an image ID with a tag are NOT
    # separate copies and cannot be removed on their own: with Docker's
    # containerd image store, `docker rmi repo@sha256:...` deletes the whole
    # image including its tags. They are display entries; leave them be.

    while IFS=$'\t' read -r cid_image cid_ref; do
        [ -n "$cid_image" ] && used_ids["$cid_image"]=1
        [ -n "$cid_ref" ] && used_refs["$(docker_normalize_ref "$cid_ref")"]=1
    done < <(docker ps -aq 2>/dev/null | xargs -r docker inspect \
        --format '{{.Image}}{{"\t"}}{{.Config.Image}}' 2>/dev/null || true)

    while IFS=$'\t' read -r id repo tag digest; do
        [ -n "$id" ] || continue
        [ "$repo" != "<none>" ] || continue   # dangling; `image prune` below
        if [ "$tag" != "<none>" ]; then
            ref="$repo:$tag"
        elif [ "$digest" != "<none>" ]; then
            ref="$repo@$digest"
        else
            continue
        fi
        group=$(docker_repo_group "$repo")
        key="$group|$id"
        if [ -z "${group_id_refs[$key]+x}" ]; then
            group_ids["$group"]+="$id "
            group_id_refs["$key"]=""
            group_id_repo["$key"]="$repo"
        fi
        case $'\n'"${group_id_refs[$key]}" in
            *$'\n'"$ref"$'\n'*) ;;
            *) group_id_refs["$key"]+="$ref"$'\n' ;;
        esac
        if [ "$tag" != "<none>" ]; then id_tagged["$key"]=1; fi
        if docker_image_is_kept "$ref"; then id_protected["$id"]=1; fi
        if [ -n "$DOCKER_IMAGE_KEEP_TAGS_REGEX" ] && [ "$tag" != "<none>" ] \
            && [[ "$tag" =~ $DOCKER_IMAGE_KEEP_TAGS_REGEX ]]; then
            id_protected["$id"]=1
        fi
        if [ -n "${used_refs[$(docker_normalize_ref "$ref")]:-}" ]; then used_ids["$id"]=1; fi
    done < <(docker images --no-trunc --digests \
        --format '{{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.Digest}}' 2>/dev/null || true)

    for group in "${!group_ids[@]}"; do
        in_use=0
        candidates=()
        for id in ${group_ids[$group]}; do
            if [ -n "${used_ids[$id]:-}" ]; then
                in_use=$(( in_use + 1 ))
                used_spellings["$group"]+=" ${group_id_repo[$group|$id]} "
                continue
            fi
            if [ -n "${id_protected[$id]:-}" ]; then
                echo "    [i] keeping ${group_id_refs[$group|$id]%%$'\n'*} (rollback tag or DOCKER_IMAGE_KEEP)"
                continue
            fi
            if [ -z "${id_created[$id]+x}" ]; then
                id_created["$id"]=$(docker image inspect --format '{{.Created}}' "$id" 2>/dev/null || echo 0)
            fi
            candidates+=("${id_tagged[$group|$id]:-0}"$'\t'"${id_created[$id]:-0}"$'\t'"$id")
        done
        [ "${#candidates[@]}" -gt 0 ] || continue

        # When one spelling of a compose-built name is in use ("proj-svc",
        # compose v2), the other spelling ("proj_svc", from old v1
        # docker-compose) is a stale build that compose will never run
        # again - it is not a useful rollback copy, so remove it.
        if [ "$in_use" -gt 0 ]; then
            local -a same_spelling=()
            for line in "${candidates[@]}"; do
                id="${line##*$'\t'}"
                if [[ "${used_spellings[$group]}" == *" ${group_id_repo[$group|$id]} "* ]]; then
                    same_spelling+=("$line")
                else
                    mapfile -t refs < <(printf '%s' "${group_id_refs[$group|$id]}")
                    remove_refs+=("${refs[@]}")
                fi
            done
            candidates=("${same_spelling[@]}")
            [ "${#candidates[@]}" -gt 0 ] || continue
        fi

        if $aggressive; then
            allowed=0
        else
            allowed=$(( DOCKER_IMAGE_MAX_PER_REPO - in_use ))
            if [ "$allowed" -gt "$DOCKER_IMAGE_UNUSED_BACKUPS" ]; then allowed=$DOCKER_IMAGE_UNUSED_BACKUPS; fi
            if [ "$allowed" -lt 0 ]; then allowed=0; fi
        fi

        # Tagged before digest-only, then newest first.
        mapfile -t sorted < <(printf '%s\n' "${candidates[@]}" | sort -t $'\t' -k1,1nr -k2,2r)
        kept=0
        for line in "${sorted[@]}"; do
            IFS=$'\t' read -r _ created id <<< "$line"
            mapfile -t refs < <(printf '%s' "${group_id_refs[$group|$id]}")
            if [ "$kept" -lt "$allowed" ]; then
                kept=$(( kept + 1 ))
                backups_kept=$(( backups_kept + 1 ))
                if $dry_run; then
                    echo "    [i] would keep unused rollback copy of $group: ${refs[0]} (created ${created%%T*})"
                fi
                continue
            fi
            remove_refs+=("${refs[@]}")
        done
    done

    if [ "${#remove_refs[@]}" -gt 0 ]; then
        if $dry_run; then
            echo "    [dry-run] would remove ${#remove_refs[@]} superseded/unused image reference(s):"
            printf '        %s\n' "${remove_refs[@]}"
        else
            echo "    [>] removing ${#remove_refs[@]} superseded/unused image reference(s):"
            # Tag names first. A "repo@sha256:" name deletes the whole image
            # (containerd store), so it is only removed once no tag points at
            # that image any more - i.e. never while any other name (one this
            # run decided to keep) still uses it.
            local -a ordered_refs=()
            for ref in "${remove_refs[@]}"; do [[ "$ref" == *@sha256:* ]] || ordered_refs+=("$ref"); done
            for ref in "${remove_refs[@]}"; do [[ "$ref" == *@sha256:* ]] && ordered_refs+=("$ref"); done
            for ref in "${ordered_refs[@]}"; do
                if [[ "$ref" == *@sha256:* ]] \
                    && [ "$(docker image inspect --format '{{len .RepoTags}}' "$ref" 2>/dev/null || echo 0)" != "0" ]; then
                    echo "        [i] kept $ref (image still tagged under another name)"
                    continue
                fi
                if docker rmi "$ref" >/dev/null 2>&1; then
                    removed=$(( removed + 1 ))
                    echo "        $ref"
                elif docker image inspect "$ref" >/dev/null 2>&1; then
                    failed=$(( failed + 1 ))
                    echo "        [!] could not remove (still referenced?): $ref"
                fi
            done
            echo "    [i] removed $removed reference(s), $failed could not be removed"
        fi
    else
        echo "    [i] no superseded images to remove"
    fi
    echo "    [i] kept $backups_kept unused image(s): the newest of each repository nothing runs (remove all: --prune-docker-images)"


    # Dangling (<none>:<none>) images have no name and are never in use.
    if ! $dry_run; then
        docker image prune -f >/dev/null 2>&1 || true
    fi
}

# Print pinned version tags (e.g. qdrant:v1.19.1, nginx:1.31.7-alpine) that
# have a newer release of the same flavour on Docker Hub. Report only: a
# pinned tag is a deliberate choice, and jumping versions of a database
# (MongoDB featureCompatibilityVersion, Qdrant one-minor-at-a-time,
# ClickHouse settings changes) can need a migration step, so the script
# tells you what to change and where instead of changing it for you.
# Input lines on stdin: "container<TAB>image ref<TAB>where it is defined".
report_newer_pinned_tags() {
    if ! have_cmd python3; then
        echo "    [i] python3 not found; skipping newer-version check for pinned tags"
        cat >/dev/null
        return 0
    fi
    # The heredoc below is python's stdin (the script), so the container
    # list is passed as an argument instead.
    local input
    input=$(cat)
    python3 -I - "$input" <<'PY' 2>/dev/null || true
import json, re, sys, urllib.request

VER = re.compile(r'^(v?)(\d+(?:\.\d+)*)(.*)$')
cache = {}

def hub_tags(repo):
    if repo in cache:
        return cache[repo]
    path = repo if '/' in repo else 'library/' + repo
    url = 'https://hub.docker.com/v2/repositories/%s/tags?page_size=100&ordering=last_updated' % path
    tags = []
    for _ in range(5):
        if not url:
            break
        try:
            req = urllib.request.Request(url, headers={'User-Agent': 'sys_cleanup'})
            with urllib.request.urlopen(req, timeout=10) as resp:
                data = json.load(resp)
        except Exception:
            break
        tags += [t.get('name', '') for t in data.get('results', [])]
        url = data.get('next')
    cache[repo] = tags
    return tags

found = False
for line in sys.argv[1].splitlines():
    parts = line.rstrip('\n').split('\t')
    if len(parts) != 3:
        continue
    name, ref, where = parts
    ref = ref.split('@', 1)[0]
    if ':' not in ref.rsplit('/', 1)[-1]:
        continue
    repo, tag = ref.rsplit(':', 1)
    first = repo.split('/', 1)[0]
    if '/' in repo and ('.' in first or ':' in first or first == 'localhost'):
        if first not in ('docker.io', 'index.docker.io'):
            continue                    # only Docker Hub is queried
        repo = repo.split('/', 1)[1]
    if repo.startswith('library/'):
        repo = repo[len('library/'):]
    m = VER.match(tag)
    if not m:
        continue
    pre, ver, suf = m.groups()
    cur = tuple(int(x) for x in ver.split('.'))
    best = best_major = None
    for t in hub_tags(repo):
        mm = VER.match(t)
        if not mm or mm.group(1) != pre or mm.group(3) != suf:
            continue
        v = tuple(int(x) for x in mm.group(2).split('.'))
        if len(v) != len(cur) or v <= cur:
            continue
        if best is None or v > best[0]:
            best = (v, t)
        if v[0] == cur[0] and (best_major is None or v > best_major[0]):
            best_major = (v, t)
    if not best:
        continue
    found = True
    msg = '    [!] %s: %s:%s -> newest %s' % (name, repo, tag, best[1])
    if best_major and best_major[1] != best[1]:
        msg += ' (newest in same major: %s)' % best_major[1]
    print(msg)
    print('        change the tag in: %s' % where)
if not found:
    print('    [i] no newer releases found for pinned tags (or Docker Hub unreachable)')
PY
}

# Major version of an image ("8" for redis 8.2.1), from the *_VERSION env
# var official images set for their own software (REDIS_VERSION,
# MONGO_VERSION, NGINX_VERSION, ...), else the OCI version label. Prints
# nothing when it cannot tell.
docker_image_major_version() {
    local img="$1" repo="$2" key v
    key=$(basename -- "$repo" | tr 'a-z.-' 'A-Z__')_VERSION
    v=$(docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$img" 2>/dev/null \
        | awk -F= -v k="$key" '$1 == k {print $2; exit}' || true)
    if ! [[ "$v" =~ ^v?[0-9]+ ]]; then
        v=$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "$img" 2>/dev/null || true)
    fi
    [[ "$v" =~ ^v?([0-9]+) ]] && printf '%s' "${BASH_REMATCH[1]}"
    return 0
}

# Bring every running container up to the newest image for the tag it was
# created from (":latest", "8-alpine", "v1.20.2" rebuilt with fixes, ...).
# Runs by default (opt out with --no-upgrade-containers). For each running
# container whose image came from a registry:
#   1. pull its tag; if the image did not change, nothing happens;
#   2. if the tag now points to a different MAJOR version (e.g. mongo:latest
#      8.x -> 9.x), the container is NOT recreated and the tag is pointed
#      back at the running image - major upgrades of databases can need
#      migration steps, so that stays a manual decision;
#   3. otherwise the container is recreated on the new image:
#      - compose-managed: `docker compose up -d --no-deps <changed services>`
#        in the project's own directory (compose files, .env, networks and
#        anonymous volumes are kept; only changed services are touched,
#        and they also pick up any edits made to the compose file);
#      - standalone (`docker run`): Watchtower run-once, which copies the
#        container's full configuration. Skipped when the container keeps
#        data in an anonymous volume, since that would not carry over.
# Locally built images (no registry digest) and containers running a bare
# image ID are skipped: there is nothing to pull. Pinned version tags are
# never rewritten; newer releases are reported (report_newer_pinned_tags).
upgrade_docker_containers() {
    local dry_run="${1:-false}"
    local sep=$'\x1f' name ref img_id project wd files service vols new_id f tag last repo
    local old_major new_major entry
    local n_local=0 n_current=0 n_held=0 n_upgraded=0
    local -a compose_cmd=() fargs=() flist=() svcs=() standalone_changed=() pinned=() targets=()
    local -A compose_meta=() compose_changed=() pull_ok=()

    if docker compose version >/dev/null 2>&1; then
        compose_cmd=(docker compose)
    elif have_cmd docker-compose; then
        compose_cmd=(docker-compose)
    fi

    while IFS="$sep" read -r name ref img_id project wd files service vols; do
        [ -n "$name" ] || continue
        name="${name#/}"
        [ "$project" = "<no value>" ] && project=""
        [ "$files" = "<no value>" ] && files=""

        if [[ "$ref" =~ ^(sha256:)?[0-9a-f]{12,64}$ ]]; then
            echo "    [i] $name: runs untagged image ${ref:0:19}; recreate it from a named tag to make it upgradable"
            continue
        fi

        last="${ref%%@*}"; last="${last##*/}"
        tag=""; [[ "$last" == *:* ]] && tag="${last##*:}"
        if [[ "$tag" =~ ^v?[0-9]+\.[0-9]+ ]]; then
            if [ -n "$files" ]; then
                pinned+=("$name"$'\t'"$ref"$'\t'"$files")
            else
                pinned+=("$name"$'\t'"$ref"$'\t'"docker run command for '$name' (standalone container)")
            fi
        fi

        # Only images that came from a registry are pulled. This also avoids
        # ever pulling a same-named image someone else published for a name
        # that is really a local build.
        if [ "$(docker image inspect --format '{{len .RepoDigests}}' "$img_id" 2>/dev/null || echo 0)" = "0" ]; then
            n_local=$(( n_local + 1 ))
            continue
        fi

        if [ -n "$project" ] && [ -n "$files" ] && [ "${#compose_cmd[@]}" -gt 0 ]; then
            :
        else
            project=""
            if [[ " $vols " =~ \ [0-9a-f]{64}\  ]]; then
                echo "    [!] $name: keeps data in an anonymous volume; NOT upgrading automatically."
                echo "        Move that data to a named volume or bind mount first, then upgrade by hand."
                continue
            fi
        fi
        targets+=("$name$sep$ref$sep$img_id$sep$project$sep$wd$sep$files$sep$service")
    done < <(docker ps -q 2>/dev/null | xargs -r docker inspect --format \
        '{{.Name}}{{"\x1f"}}{{.Config.Image}}{{"\x1f"}}{{.Image}}{{"\x1f"}}{{index .Config.Labels "com.docker.compose.project"}}{{"\x1f"}}{{index .Config.Labels "com.docker.compose.project.working_dir"}}{{"\x1f"}}{{index .Config.Labels "com.docker.compose.project.config_files"}}{{"\x1f"}}{{index .Config.Labels "com.docker.compose.service"}}{{"\x1f"}}{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}} {{end}}{{end}}' \
        2>/dev/null || true)

    [ "$n_local" -gt 0 ] && echo "    [i] $n_local container(s) run locally built images; nothing to pull for those"

    for entry in "${targets[@]}"; do
        IFS="$sep" read -r name ref img_id project wd files service <<< "$entry"
        if $dry_run; then
            echo "    [dry-run] $name: would pull $ref and recreate if the image changed (same major version only)"
            continue
        fi
        if [ -z "${pull_ok[$ref]+x}" ]; then
            if docker pull -q "$ref" >/dev/null 2>&1; then pull_ok["$ref"]=1; else pull_ok["$ref"]=0; fi
        fi
        if [ "${pull_ok[$ref]}" != 1 ]; then
            echo "    [!] $name: could not pull $ref; leaving it as is"
            continue
        fi
        new_id=$(docker image inspect --format '{{.Id}}' "$ref" 2>/dev/null || true)
        if [ -z "$new_id" ] || [ "$new_id" = "$img_id" ]; then
            n_current=$(( n_current + 1 ))
            continue
        fi
        repo="${ref%%@*}"
        [[ "${repo##*/}" == *:* ]] && repo="${repo%:*}"
        old_major=$(docker_image_major_version "$img_id" "$repo")
        new_major=$(docker_image_major_version "$new_id" "$repo")
        if [ -n "$old_major" ] && [ -n "$new_major" ] && [ "$old_major" != "$new_major" ]; then
            n_held=$(( n_held + 1 ))
            echo "    [!] $name: $ref is now major version $new_major (running $old_major) - NOT upgraded."
            echo "        Major upgrades can need migration steps; pin a version tag or upgrade by hand."
            # Point the tag back at the running image so nothing else (a
            # later `compose up`, a reboot-time recreate) jumps by accident.
            docker tag "$img_id" "$ref" >/dev/null 2>&1 || true
            continue
        fi
        echo "    [>] $name: newer $ref${new_major:+ (v$new_major)}"
        if [ -n "$project" ]; then
            compose_meta["$project"]="$wd$sep$files"
            compose_changed["$project"]+="$service "
        else
            standalone_changed+=("$name")
        fi
    done

    for project in "${!compose_changed[@]}"; do
        IFS="$sep" read -r wd files <<< "${compose_meta[$project]}"
        IFS=',' read -ra flist <<< "$files"
        fargs=()
        for f in "${flist[@]}"; do
            [[ "$f" == /* ]] || f="$wd/$f"
            if [ ! -f "$f" ]; then
                echo "    [!] $project: compose file missing ($f); not recreating ${compose_changed[$project]}"
                fargs=()
                break
            fi
            fargs+=(-f "$f")
        done
        [ "${#fargs[@]}" -gt 0 ] || continue
        read -ra svcs <<< "${compose_changed[$project]}"
        mapfile -t svcs < <(printf '%s\n' "${svcs[@]}" | sort -u)
        echo "    [>] $project: recreating ${svcs[*]}"
        if "${compose_cmd[@]}" --project-directory "$wd" -p "$project" "${fargs[@]}" \
            up -d --no-deps --timeout "$DOCKER_STOP_TIMEOUT" "${svcs[@]}" 2>&1 | sed 's/^/        /'; then
            n_upgraded=$(( n_upgraded + ${#svcs[@]} ))
        else
            echo "    [!] $project: 'up -d' failed; check the project manually"
        fi
    done

    if [ "${#standalone_changed[@]}" -gt 0 ]; then
        local docker_api
        docker_api=$(docker version --format '{{.Server.APIVersion}}' 2>/dev/null || echo "1.44")
        echo "    [>] recreating with $WATCHTOWER_IMAGE (run-once): ${standalone_changed[*]}"
        if timeout -k 60 3600 docker run --rm --network host \
                -e DOCKER_API_VERSION="${docker_api:-1.44}" \
                -v /var/run/docker.sock:/var/run/docker.sock \
                "$WATCHTOWER_IMAGE" --run-once --no-pull \
                --stop-timeout "${DOCKER_STOP_TIMEOUT}s" "${standalone_changed[@]}" 2>&1 | sed 's/^/        /'; then
            n_upgraded=$(( n_upgraded + ${#standalone_changed[@]} ))
        else
            echo "    [!] watchtower failed or timed out; recreate these containers manually: ${standalone_changed[*]}"
        fi
    fi

    DOCKER_UPGRADED_COUNT=$n_upgraded
    if ! $dry_run; then
        echo "    [i] upgraded $n_upgraded, already current $n_current, held back (major version) $n_held"
        [ "$n_upgraded" -gt 0 ] && SUMMARY+=("Containers upgraded|$n_upgraded")
    fi

    echo "  -- Pinned version tags with newer releases (report only) "
    if [ "${#pinned[@]}" -eq 0 ]; then
        echo "    [i] no running containers use pinned version tags"
    else
        printf '%s\n' "${pinned[@]}" | report_newer_pinned_tags
    fi
}

# Unused Docker volumes are often the bulk of a long-lived host's disk:
# every image that declares VOLUME (ClickHouse, MongoDB, Qdrant, Redis, ...)
# gets an anonymous volume per container unless one is named, and it is
# left behind when that container is removed or recreated with `docker run`.
#   - Always: report unused volumes, largest first, split into anonymous
#     (64-hex name) and named.
#   - --prune-docker-volumes: delete unused *anonymous* volumes created more
#     than DOCKER_VOLUME_MIN_AGE_DAYS ago. Named volumes are never deleted -
#     a name means someone meant to keep it - only listed with the command
#     to remove them by hand. Deletion is irreversible: preview with
#     --docker-only --dry-run first.
#   - Only volumes that were already unused *before* this run removed any
#     stopped containers are eligible (DOCKER_VOLUMES_UNUSED_BEFORE), so
#     the data of a container that merely happened to be stopped is safe.
handle_unused_docker_volumes() {
    local prune="${1:-false}" dry_run="${2:-false}"
    local sep=$'\x1f' name created project bytes kind age_days now_epoch created_epoch line
    local anon_bytes=0 named_bytes=0 anon_count=0 named_count=0
    local elig_bytes=0 elig_count=0 removed=0 removed_bytes=0 shown=0
    local recent_anon=0 recent_anon_bytes=0 tiny=0
    local -A vol_bytes=() eligible=()
    local -a rows=() sorted=()

    if [ "${#DOCKER_VOLUMES_UNUSED_BEFORE[@]}" -eq 0 ]; then
        echo "    [i] no unused volumes"
        return 0
    fi
    for name in "${DOCKER_VOLUMES_UNUSED_BEFORE[@]}"; do eligible["$name"]=1; done

    # Sizes from `docker system df -v` (decimal units, e.g. 1.2GB).
    while read -r name bytes; do
        [ -n "$name" ] && vol_bytes["$name"]=$bytes
    done < <(docker system df -v 2>/dev/null | awk '
        /^VOLUME NAME/ { on = 1; next }
        on && NF == 0  { on = 0 }
        on && NF >= 3  {
            s = $NF; n = s + 0; u = s; sub(/^[0-9.]+/, "", u)
            m = (u == "kB" || u == "KB") ? 1e3 : (u == "MB") ? 1e6 : (u == "GB") ? 1e9 : (u == "TB") ? 1e12 : 1
            printf "%s %.0f\n", $1, n * m
        }' || true)

    now_epoch=$(date +%s)
    while IFS="$sep" read -r name created project; do
        [ -n "$name" ] || continue
        [ -n "${eligible[$name]:-}" ] || continue
        [ "$project" = "<no value>" ] && project=""
        bytes=${vol_bytes[$name]:-0}
        created_epoch=$(date -d "$created" +%s 2>/dev/null || echo "$now_epoch")
        age_days=$(( (now_epoch - created_epoch) / 86400 ))
        if [[ "$name" =~ ^[0-9a-f]{64}$ ]]; then
            kind=anonymous
            anon_count=$(( anon_count + 1 )); anon_bytes=$(( anon_bytes + bytes ))
            if [ "$age_days" -le 30 ] && [ "$bytes" -ge 100000000 ]; then
                recent_anon=$(( recent_anon + 1 )); recent_anon_bytes=$(( recent_anon_bytes + bytes ))
            fi
            if [ "$age_days" -ge "$DOCKER_VOLUME_MIN_AGE_DAYS" ]; then
                elig_count=$(( elig_count + 1 )); elig_bytes=$(( elig_bytes + bytes ))
            fi
        else
            kind=named
            named_count=$(( named_count + 1 )); named_bytes=$(( named_bytes + bytes ))
        fi
        rows+=("$bytes$sep$kind$sep$age_days$sep$name$sep${project:--}")
    done < <(docker volume inspect --format \
        '{{.Name}}{{"\x1f"}}{{.CreatedAt}}{{"\x1f"}}{{index .Labels "com.docker.compose.project"}}' \
        "${DOCKER_VOLUMES_UNUSED_BEFORE[@]}" 2>/dev/null || true)

    [ "${#rows[@]}" -gt 0 ] || { echo "    [i] no unused volumes"; return 0; }
    mapfile -t sorted < <(printf '%s\n' "${rows[@]}" | sort -t "$sep" -k1,1nr)

    echo "    [i] unused anonymous volumes: $anon_count ($(numfmt --to=si --suffix=B "$anon_bytes"))"
    echo "    [i] unused named volumes    : $named_count ($(numfmt --to=si --suffix=B "$named_bytes"))"
    echo "    Largest unused volumes:"
    printf '      %9s  %-9s  %6s  %-20s  %s\n' SIZE KIND AGE PROJECT NAME
    for line in "${sorted[@]}"; do
        [ "$shown" -lt 15 ] || break
        shown=$(( shown + 1 ))
        IFS="$sep" read -r bytes kind age_days name project <<< "$line"
        printf '      %9s  %-9s  %5sd  %-20s  %s\n' \
            "$(numfmt --to=si --suffix=B "$bytes")" "$kind" "$age_days" "${project:0:20}" "$name"
    done

    # Many sizeable anonymous volumes orphaned recently means something keeps
    # recreating a container (cron `docker run` without --rm, `compose down`
    # + `up`, a CI deploy) and leaves the old data volume behind each time.
    # Cleanup only treats the symptom, so point at the cause.
    if [ "$recent_anon" -ge 5 ]; then
        echo "    [!] LEAK: $recent_anon anonymous volumes >100MB were orphaned in the last 30 days"
        echo "        ($(numfmt --to=si --suffix=B "$recent_anon_bytes")). Something recreates a container without reusing its"
        echo "        volume. Find it: compare 'ls \$(docker volume inspect -f {{.Mountpoint}} <name>)'"
        echo "        of the newest unused volume with: docker ps --format '{{.Names}}: {{.Mounts}}'"
        echo "        Fix: give that VOLUME path a named volume or bind mount, or use 'docker run --rm'."
    fi

    if ! $prune; then
        if [ "$elig_count" -gt 0 ]; then
            echo "    [i] $elig_count unused anonymous volume(s) older than ${DOCKER_VOLUME_MIN_AGE_DAYS}d ($(numfmt --to=si --suffix=B "$elig_bytes")) can be deleted"
            echo "        with --prune-docker-volumes (preview: --docker-only --prune-docker-volumes --dry-run)"
        fi
        if [ "$named_count" -gt 0 ]; then
            echo "    [i] named volumes are never deleted automatically; remove one with: docker volume rm <name>"
        fi
        return 0
    fi

    for line in "${sorted[@]}"; do
        IFS="$sep" read -r bytes kind age_days name project <<< "$line"
        [ "$kind" = anonymous ] || continue
        [ "$age_days" -ge "$DOCKER_VOLUME_MIN_AGE_DAYS" ] || continue
        if $dry_run; then
            if [ "$bytes" -lt 1000000 ]; then
                tiny=$(( tiny + 1 ))
            else
                echo "    [dry-run] would delete volume $name ($(numfmt --to=si --suffix=B "$bytes"), ${age_days}d old)"
            fi
        elif docker volume rm "$name" >/dev/null 2>&1; then
            removed=$(( removed + 1 )); removed_bytes=$(( removed_bytes + bytes ))
        else
            echo "    [!] could not delete volume (now in use?): $name"
        fi
    done
    if $dry_run; then
        if [ "$tiny" -gt 0 ]; then
            echo "    [dry-run] ...plus $tiny empty/near-empty (<1MB) volume(s), not listed"
        fi
        echo "    [dry-run] total: $elig_count volume(s), $(numfmt --to=si --suffix=B "$elig_bytes")"
    else
        echo "    [>] deleted $removed unused anonymous volume(s), $(numfmt --to=si --suffix=B "$removed_bytes")"
    fi
    if [ "$named_count" -gt 0 ]; then
        echo "    [i] $named_count named volume(s) left untouched; remove by hand with: docker volume rm <name>"
    fi
}

# After upgrades, confirm every container that was running beforehand is
# running again (and healthy, if it has a healthcheck). Waits up to
# DOCKER_VERIFY_WAIT seconds for containers still starting.
verify_containers_running() {
    local name state health waited=0 pending bad
    local -a names=("$@")
    [ "${#names[@]}" -gt 0 ] || return 0
    while :; do
        pending=0
        bad=()
        for name in "${names[@]}"; do
            read -r state health < <(docker inspect --format \
                '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' \
                "$name" 2>/dev/null || echo "missing none")
            if [ "$state" = running ] && [ "$health" != starting ] && [ "$health" != unhealthy ]; then
                continue
            fi
            if [ "$state" = running ] && [ "$health" = starting ]; then pending=1; fi
            [ "$state" = restarting ] && pending=1
            bad+=("$name ($state${health:+, health: $health})")
        done
        if [ "${#bad[@]}" -eq 0 ]; then
            echo "    [+] all ${#names[@]} previously running container(s) are running"
            return 0
        fi
        if [ "$pending" -eq 0 ] || [ "$waited" -ge "$DOCKER_VERIFY_WAIT" ]; then break; fi
        sleep 5
        waited=$(( waited + 5 ))
    done
    echo "    [!] NOT running/healthy after upgrade - check these now (docker logs <name>):"
    printf '        %s\n' "${bad[@]}"
    SUMMARY+=("Containers needing attention|${#bad[@]}")
}

# Stopped containers are removed only when that is clearly harmless:
#   - kept if they have a restart policy (always / unless-stopped /
#     on-failure): they are meant to be running and may just be down after
#     a daemon restart or crash;
#   - kept if they hold any volume: removing the container would orphan
#     that data, and a later --prune-docker-volumes run could delete it;
#   - kept if they stopped less than DOCKER_STOPPED_MIN_AGE_DAYS ago.
# Everything else (finished one-off `docker run` leftovers) is removed.
# Networks are not pruned at all: they take no disk space, and removing
# one that a compose file declares `external` breaks its next `up`.
prune_stopped_docker_containers() {
    local dry_run="${1:-false}" sep=$'\x1f' id name policy finished created vols
    local ts epoch now age_days removed=0 kept=0
    now=$(date +%s)
    while IFS="$sep" read -r id name policy finished created vols; do
        [ -n "$id" ] || continue
        name="${name#/}"
        case "$policy" in
            always|unless-stopped|on-failure)
                kept=$(( kept + 1 )); continue ;;
        esac
        if [ -n "${vols// /}" ]; then
            kept=$(( kept + 1 )); continue
        fi
        ts="$finished"
        [[ "$ts" == 0001-* ]] && ts="$created"     # created but never started
        epoch=$(date -d "$ts" +%s 2>/dev/null || echo "$now")
        age_days=$(( (now - epoch) / 86400 ))
        if [ "$age_days" -lt "$DOCKER_STOPPED_MIN_AGE_DAYS" ]; then
            kept=$(( kept + 1 )); continue
        fi
        if $dry_run; then
            echo "    [dry-run] would remove stopped container $name (stopped ${age_days}d ago, no volumes, no restart policy)"
        elif docker rm "$id" >/dev/null 2>&1; then
            removed=$(( removed + 1 ))
            echo "    [>] removed stopped container $name (stopped ${age_days}d ago)"
        fi
    done < <(docker ps -aq --filter status=exited --filter status=created --filter status=dead 2>/dev/null \
        | xargs -r docker inspect --format \
        '{{.Id}}{{"\x1f"}}{{.Name}}{{"\x1f"}}{{.HostConfig.RestartPolicy.Name}}{{"\x1f"}}{{.State.FinishedAt}}{{"\x1f"}}{{.Created}}{{"\x1f"}}{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}} {{end}}{{end}}' \
        2>/dev/null || true)
    echo "    [i] stopped containers: removed $removed, kept $kept (restart policy, volumes, or stopped <${DOCKER_STOPPED_MIN_AGE_DAYS}d)"
}

# Total bytes Docker uses (images, containers, volumes, build cache), from
# `docker system df` (decimal units).
docker_disk_bytes() {
    docker system df --format '{{.Size}}' 2>/dev/null | awk '
        { n = $1 + 0; u = $1; sub(/^[0-9.]+/, "", u)
          m = (u == "kB" || u == "KB") ? 1e3 : (u == "MB") ? 1e6 : (u == "GB") ? 1e9 : (u == "TB") ? 1e12 : 1
          t += n * m }
        END { printf "%.0f\n", t + 0 }' || echo 0
}

# Everything Docker: optional upgrades, then cache/stopped-container
# cleanup, then image retention, then container log truncation. Upgrades
# run first so images they replace are pruned in the same run.
run_docker_cleanup() {
    local _B _A docker_root
    if ! have_cmd docker || ! docker info >/dev/null 2>&1; then
        echo "  (Docker not installed or daemon not reachable; skipping)"
        return 0
    fi
    docker_root=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)
    [ -d "$docker_root" ] || docker_root=/var/lib/docker
    # Docker's own accounting, not filesystem free space: other sections
    # (e.g. Resilio archives) free space on the same disk, sometimes with a
    # delay, which free-space deltas would wrongly credit to Docker.
    _B=$(docker_disk_bytes)
    mapfile -t DOCKER_VOLUMES_UNUSED_BEFORE < <(docker volume ls -q --filter dangling=true 2>/dev/null || true)

    if $UPGRADE_CONTAINERS; then
        local -a running_before=() unhealthy_before=()
        mapfile -t unhealthy_before < <( { docker ps --filter health=unhealthy --format '{{.Names}}'
            docker ps --filter health=starting --format '{{.Names}}'; } 2>/dev/null || true)
        mapfile -t running_before < <(docker ps --format '{{.Names}}' 2>/dev/null \
            | grep -vxF -f <(printf '%s\n' "${unhealthy_before[@]}" | grep .) || true)
        if [ "${#unhealthy_before[@]}" -gt 0 ] && [ -n "${unhealthy_before[0]}" ]; then
            echo "    [!] not healthy before this run (unhealthy or stuck starting; not caused by it): ${unhealthy_before[*]}"
        fi
        echo " -- Docker container upgrades "
        upgrade_docker_containers "$DRY_RUN"
        if ! $DRY_RUN && [ "$DOCKER_UPGRADED_COUNT" -gt 0 ]; then
            echo "  -- Verifying containers after upgrade "
            verify_containers_running "${running_before[@]}"
        fi
    fi

    echo " -- Docker stopped containers "
    prune_stopped_docker_containers "$DRY_RUN"

    echo " -- Docker build cache "
    if $DRY_RUN; then
        echo "    [dry-run] would run: docker builder prune -af, and truncate container json logs"
    else
        # Build cache only speeds up future `docker build` runs - it is never
        # needed to run an existing image or container - and can silently
        # grow to tens of GB (36GB+ on one host), so clearing it is safe.
        docker builder prune -af 2>/dev/null || true
    fi

    echo " -- Docker image retention (max ${DOCKER_IMAGE_MAX_PER_REPO}/repo, ${DOCKER_IMAGE_UNUSED_BACKUPS} unused backup) "
    prune_unused_docker_images "$PRUNE_DOCKER_IMAGES" "$DRY_RUN"

    echo " -- Docker volumes (unused) "
    handle_unused_docker_volumes "$PRUNE_DOCKER_VOLUMES" "$DRY_RUN"

    if ! $DRY_RUN; then
        find "$docker_root/containers" -name "*-json.log" -exec truncate -s 0 {} + 2>/dev/null || true
    fi
    _A=$(docker_disk_bytes)
    report_freed "Docker" "$_A" "$_B"
}

report_freed() {
    local label="$1" before="$2" after="$3"
    local diff=$(( after - before ))
    if [ "$diff" -gt 1048576 ]; then
        local human
        human=$(numfmt --to=iec-i --suffix=B "$diff")
        echo "  [+] $label - freed $human"
        SUMMARY+=("$label|$human")
    fi
}

show_cleanup_banner() {
    local now
    now=$(date)
    echo "Running sys_cleanup.sh at $now"
    cat <<EOF

Version:  $VERSION

Cleanup Cron Example:
sudo crontab -e
10 2 * * 7 /bin/bash $SCRIPT_PATH

Backup Timer:
See deployments/systemd/sys_cleanup_backup.service
See deployments/systemd/sys_cleanup_backup.timer

EOF
}

# ---------------------------------------------------------------------------
# Backup helpers
# ---------------------------------------------------------------------------

snapshot_name_is_valid() {
    # Match the prefix literally (it may contain "."), then the timestamp.
    local snapshot_name="$1"
    [[ "$snapshot_name" == "$SNAPSHOT_PREFIX"-* ]] || return 1
    [[ "${snapshot_name#"$SNAPSHOT_PREFIX"-}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}$ ]]
}

source_to_snapshot_rel() {
    local source_path="$1"
    if [ "$source_path" = "/" ]; then
        printf 'rootfs\n'
    else
        printf '%s\n' "${source_path#/}"
    fi
}

build_snapshot_name() {
    # Snapshot names use local server time to match the systemd schedule and logs.
    printf '%s-%s\n' "$SNAPSHOT_PREFIX" "$(date '+%Y-%m-%d_%H-%M-%S')"
}

require_backup_command() {
    have_cmd "$1" || die "Required command not found: $1"
}

validate_backup_config() {
    [[ "$SNAPSHOT_PREFIX" =~ ^[A-Za-z0-9._-]+$ ]] || die "SNAPSHOT_PREFIX contains unsafe characters: $SNAPSHOT_PREFIX"
    [ -n "$BACKUP_ROOT" ] || die "BACKUP_ROOT cannot be empty"
    [ "$BACKUP_ROOT" != "/" ] || die "BACKUP_ROOT cannot be /"
    [ -n "$LOG_FILE" ] || die "LOG_FILE cannot be empty"
    [ -n "$LOCK_FILE" ] || die "LOCK_FILE cannot be empty"
    [ -n "$STATE_FILE" ] || die "STATE_FILE cannot be empty"
    [ "${#SOURCE_DIRS[@]}" -gt 0 ] || die "SOURCE_DIRS must contain at least one source directory"
    [ "$RETENTION_COUNT" -ge 1 ] || die "RETENTION_COUNT must be >= 1"
    [ "$BACKUP_MIN_DAYS" -ge 1 ] || die "BACKUP_MIN_DAYS must be >= 1"

    require_backup_command rsync
    require_backup_command find
    require_backup_command sort
    require_backup_command stat

    local source_dir source_real
    for source_dir in "${SOURCE_DIRS[@]}"; do
        [ -d "$source_dir" ] || die "SOURCE_DIR does not exist or is not a directory: $source_dir"
        source_real=$(resolve_path_existing "$source_dir")
        [ -n "$source_real" ] || die "Failed to resolve SOURCE_DIR: $source_dir"
    done
}

prepare_backup_environment() {
    local source_dir source_real

    validate_backup_config

    BACKUP_ROOT_REAL=$(resolve_path_any "$BACKUP_ROOT")
    [ -n "$BACKUP_ROOT_REAL" ] || die "Failed to resolve BACKUP_ROOT: $BACKUP_ROOT"
    [ "$BACKUP_ROOT_REAL" != "/" ] || die "Resolved BACKUP_ROOT cannot be /"
    [ -d "$BACKUP_ROOT_REAL" ] || die "BACKUP_ROOT must exist before running backups: $BACKUP_ROOT_REAL"
    [ -f "$BACKUP_ROOT_REAL/$BACKUP_ROOT_MARKER_NAME" ] || die \
        "Refusing to use BACKUP_ROOT without marker file: $BACKUP_ROOT_REAL/$BACKUP_ROOT_MARKER_NAME"

    SNAPSHOT_DIR="$BACKUP_ROOT_REAL/snapshots"
    mkdir -p -- "$SNAPSHOT_DIR"
    SNAPSHOT_DIR_REAL=$(resolve_path_any "$SNAPSHOT_DIR")
    path_is_same_or_under "$SNAPSHOT_DIR_REAL" "$BACKUP_ROOT_REAL" || die \
        "Snapshot directory escaped BACKUP_ROOT: $SNAPSHOT_DIR_REAL"

    mkdir -p -- "$(dirname "$LOG_FILE")" "$(dirname "$LOCK_FILE")" "$(dirname "$STATE_FILE")"
    touch "$LOG_FILE"
    chmod 0600 "$LOG_FILE" 2>/dev/null || true
    LOG_FILE_READY=true

    log_info "Backup root: $BACKUP_ROOT_REAL"
    log_info "Snapshot directory: $SNAPSHOT_DIR_REAL"
    log_info "Retention count: $RETENTION_COUNT"
    log_info "Minimum days between successful backups: $BACKUP_MIN_DAYS"

    for source_dir in "${SOURCE_DIRS[@]}"; do
        source_real=$(resolve_path_existing "$source_dir")
        if path_is_same_or_under "$source_real" "$BACKUP_ROOT_REAL"; then
            die "SOURCE_DIR cannot be inside BACKUP_ROOT: $source_real"
        fi
    done

    if [ -f "$EXCLUDES_FILE" ]; then
        log_info "Using excludes file: $EXCLUDES_FILE"
    else
        log_warn "Excludes file not found; proceeding without excludes: $EXCLUDES_FILE"
    fi
}

acquire_backup_lock() {
    if have_cmd flock; then
        exec {LOCK_FD}>"$LOCK_FILE"
        flock -n "$LOCK_FD" || die "Another backup/prune run is already active: $LOCK_FILE"
        log_info "Acquired flock lock: $LOCK_FILE"
    else
        LOCK_DIR_FALLBACK="${LOCK_FILE}.d"
        mkdir "$LOCK_DIR_FALLBACK" 2>/dev/null || die \
            "Another backup/prune run is already active: $LOCK_DIR_FALLBACK"
        log_warn "flock not available; using mkdir lock: $LOCK_DIR_FALLBACK"
    fi
}

list_completed_snapshots() {
    [ -d "$SNAPSHOT_DIR_REAL" ] || return 0
    find "$SNAPSHOT_DIR_REAL" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null \
        | while read -r snapshot_name; do
            snapshot_name_is_valid "$snapshot_name" && printf '%s\n' "$snapshot_name"
        done \
        | LC_ALL=C sort
}

latest_completed_snapshot() {
    list_completed_snapshots | tail -n 1
}

read_last_success_epoch() {
    [ -f "$STATE_FILE" ] || return 1
    awk -F= '/^last_success_epoch=/{print $2; exit}' "$STATE_FILE"
}

backup_is_due() {
    if $FORCE_BACKUP; then
        log_info "--force supplied; bypassing ${BACKUP_MIN_DAYS}-day gate"
        return 0
    fi

    local last_success_epoch now_epoch next_due_epoch
    if ! last_success_epoch=$(read_last_success_epoch 2>/dev/null); then
        log_info "No previous successful backup state found; backup is due"
        return 0
    fi

    if ! [[ "$last_success_epoch" =~ ^[0-9]+$ ]]; then
        log_warn "State file is invalid; proceeding with a backup: $STATE_FILE"
        return 0
    fi

    now_epoch=$(date +%s)
    next_due_epoch=$(( last_success_epoch + BACKUP_MIN_DAYS * 86400 ))
    if [ "$now_epoch" -ge "$next_due_epoch" ]; then
        return 0
    fi

    log_info "Skipping backup: last successful run is still inside the ${BACKUP_MIN_DAYS}-day window"
    log_info "Next eligible backup time: $(date -d "@$next_due_epoch" '+%Y-%m-%d %H:%M:%S %Z')"
    return 1
}

write_last_success_state() {
    local snapshot_name="$1"
    local temp_state
    temp_state=$(mktemp "${STATE_FILE}.XXXXXX")
    {
        printf 'last_success_epoch=%s\n' "$(date +%s)"
        printf 'last_success_iso=%s\n' "$(date -Is)"
        printf 'last_success_snapshot=%s\n' "$snapshot_name"
    } > "$temp_state"
    mv -f -- "$temp_state" "$STATE_FILE"
    chmod 0600 "$STATE_FILE" 2>/dev/null || true
}

ensure_safe_snapshot_delete_target() {
    local snapshot_name="$1"
    local snapshot_path="$SNAPSHOT_DIR_REAL/$snapshot_name"

    snapshot_name_is_valid "$snapshot_name" || die "Refusing to delete non-snapshot directory name: $snapshot_name"
    [ -d "$snapshot_path" ] || die "Refusing to delete missing snapshot directory: $snapshot_path"
    path_is_same_or_under "$snapshot_path" "$SNAPSHOT_DIR_REAL" || die \
        "Refusing to delete path outside SNAPSHOT_DIR: $snapshot_path"
}

prune_old_snapshots() {
    local snapshots=()
    local snapshot_name delete_count i

    while read -r snapshot_name; do
        [ -n "$snapshot_name" ] && snapshots+=("$snapshot_name")
    done < <(list_completed_snapshots)

    if [ "${#snapshots[@]}" -le "$RETENTION_COUNT" ]; then
        log_info "Retention check: ${#snapshots[@]} completed snapshot(s), nothing to prune"
        return 0
    fi

    delete_count=$(( ${#snapshots[@]} - RETENTION_COUNT ))
    for (( i=0; i<delete_count; i++ )); do
        snapshot_name="${snapshots[$i]}"
        ensure_safe_snapshot_delete_target "$snapshot_name"
        if $DRY_RUN; then
            log_info "[dry-run] would remove old snapshot: $SNAPSHOT_DIR_REAL/$snapshot_name"
        else
            log_info "Removing old snapshot: $SNAPSHOT_DIR_REAL/$snapshot_name"
            rm -rf -- "$SNAPSHOT_DIR_REAL/$snapshot_name"
        fi
    done
}

append_source_scoped_exclude() {
    local source_real="$1"
    local target_path="$2"
    local target_real rel_path

    [ -n "$target_path" ] || return 0
    target_real=$(resolve_path_any "$target_path")
    if path_is_same_or_under "$target_real" "$source_real"; then
        rel_path="${target_real#"$source_real"}"
        rel_path="${rel_path#/}"
        [ -n "$rel_path" ] || return 0
        printf '/%s\n' "$rel_path"
    fi
}

run_rsync_for_source() {
    local source_real="$1"
    local previous_snapshot="$2"
    local rel_path dest_dir previous_dir exclude_rule rsync_rc=0
    local -a rsync_args=() extra_excludes=()

    rel_path=$(source_to_snapshot_rel "$source_real")
    dest_dir="$INCOMPLETE_SNAPSHOT_DIR/$rel_path"
    mkdir -p -- "$dest_dir"

    rsync_args=(
        -aHAX
        --numeric-ids
        # --delete is safe here because each run writes into a fresh temporary
        # snapshot directory before the final rename.
        --delete
    )

    if [ -n "$previous_snapshot" ]; then
        previous_dir="$SNAPSHOT_DIR_REAL/$previous_snapshot/$rel_path"
        if [ -d "$previous_dir" ]; then
            rsync_args+=( "--link-dest=$previous_dir" )
        fi
    fi

    if [ -f "$EXCLUDES_FILE" ]; then
        rsync_args+=( "--exclude-from=$EXCLUDES_FILE" )
    fi

    while read -r exclude_rule; do
        [ -n "$exclude_rule" ] && extra_excludes+=("$exclude_rule")
    done < <(
        append_source_scoped_exclude "$source_real" "$BACKUP_ROOT_REAL"
        append_source_scoped_exclude "$source_real" "$LOG_FILE"
        append_source_scoped_exclude "$source_real" "$LOCK_FILE"
        append_source_scoped_exclude "$source_real" "$STATE_FILE"
    )

    for exclude_rule in "${extra_excludes[@]}"; do
        rsync_args+=( "--exclude=$exclude_rule" )
    done

    if $DRY_RUN; then
        rsync_args+=( --dry-run --itemize-changes )
    fi

    log_info "Syncing source: $source_real -> $dest_dir"
    rsync "${rsync_args[@]}" "$source_real"/ "$dest_dir"/ || rsync_rc=$?
    if [ "$rsync_rc" -eq 24 ]; then
        # Files vanishing mid-transfer is routine when backing up a live
        # system; the snapshot is still consistent for everything copied.
        log_warn "rsync reported vanished source files (exit 24); continuing: $source_real"
    elif [ "$rsync_rc" -ne 0 ]; then
        die "rsync failed with exit ${rsync_rc} for source: $source_real"
    fi
}

write_snapshot_metadata() {
    local snapshot_dir="$1"
    local metadata_file="$snapshot_dir/.snapshot-info"
    {
        printf 'created_at_local=%s\n' "$(timestamp)"
        printf 'created_at_iso=%s\n' "$(date -Is)"
        printf 'created_by=%s\n' "$SCRIPT_PATH"
        printf 'snapshot_prefix=%s\n' "$SNAPSHOT_PREFIX"
        printf 'dry_run=%s\n' "$DRY_RUN"
        printf 'retention_count=%s\n' "$RETENTION_COUNT"
        printf 'source_dirs=%s\n' "${SOURCE_DIRS[*]}"
    } > "$metadata_file"
}

create_snapshot_backup() {
    local snapshot_name previous_snapshot

    if ! backup_is_due; then
        prune_old_snapshots
        return 0
    fi

    snapshot_name=$(build_snapshot_name)
    while [ -e "$SNAPSHOT_DIR_REAL/$snapshot_name" ] || [ -e "$SNAPSHOT_DIR_REAL/.incomplete-$snapshot_name" ]; do
        sleep 1
        snapshot_name=$(build_snapshot_name)
    done

    INCOMPLETE_SNAPSHOT_DIR="$SNAPSHOT_DIR_REAL/.incomplete-$snapshot_name"
    mkdir -p -- "$INCOMPLETE_SNAPSHOT_DIR"

    previous_snapshot=$(latest_completed_snapshot)
    if [ -n "$previous_snapshot" ]; then
        log_info "Using --link-dest against previous snapshot: $previous_snapshot"
    else
        log_info "No previous snapshot found; first backup will be a full copy"
    fi

    local source_dir source_real
    for source_dir in "${SOURCE_DIRS[@]}"; do
        source_real=$(resolve_path_existing "$source_dir")
        run_rsync_for_source "$source_real" "$previous_snapshot"
    done

    write_snapshot_metadata "$INCOMPLETE_SNAPSHOT_DIR"

    if $DRY_RUN; then
        log_info "Dry run complete; no snapshot was committed"
        rm -rf -- "$INCOMPLETE_SNAPSHOT_DIR"
        INCOMPLETE_SNAPSHOT_DIR=""
        prune_old_snapshots
        return 0
    fi

    mv -- "$INCOMPLETE_SNAPSHOT_DIR" "$SNAPSHOT_DIR_REAL/$snapshot_name"
    INCOMPLETE_SNAPSHOT_DIR=""
    write_last_success_state "$snapshot_name"
    log_info "Snapshot completed successfully: $SNAPSHOT_DIR_REAL/$snapshot_name"
    prune_old_snapshots
}

run_backup_mode() {
    prepare_backup_environment
    acquire_backup_lock

    case "$RUN_MODE" in
        backup)
            log_info "Starting backup-only mode"
            create_snapshot_backup
            ;;
        prune)
            log_info "Starting prune-only mode"
            prune_old_snapshots
            ;;
        *)
            die "Unsupported backup mode: $RUN_MODE"
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Cleanup workflow
# ---------------------------------------------------------------------------

run_cleanup() {
    local start_free_space start_ram_used end_free_space end_ram_used
    local total_disk_diff total_ram_diff
    local _B _A _RAM_B _RAM_A _ram_diff _ram_human
    local _held _truncated fd_num proc_fd _swap_cleared SWAP_USED RAM_FREE
    local current label amount sync_root snapshot_item
    local _proc_comm _pip_home php_fpm
    local current_ver _kernel_pkgs _keep_versions _purge_pkgs
    local -a apt_opts=(
        -o DPkg::Lock::Timeout=300
        -o Dpkg::Options::=--force-confdef
        -o Dpkg::Options::=--force-confold
    )

    # Never let apt/dpkg block on a conffile prompt under cron (no tty).
    export DEBIAN_FRONTEND=noninteractive

    SUMMARY=()
    show_cleanup_banner

    start_free_space=$(free_space)
    start_ram_used=$(ram_used)

    echo "Disk free at start : $(df -Ph / | awk 'NR==2 {print $4}')"
    echo "RAM used  at start : $(free -h | awk '/Mem/ {print $3}')"
    echo ""

    if $DIAGNOSTICS; then
        echo "Files larger than 500MB:"
        find / -xdev -type f -size +500M 2>/dev/null || true
        echo ""
    fi

    echo " APT cache "
    _B=$(free_space /var)
    apt-get clean -q 2>/dev/null || true
    _A=$(free_space /var)
    report_freed "APT cache" "$_B" "$_A"

    echo " /var/log - all service log sections in one measurement "
    _B=$(free_space /var/log)
    local _rsyslog_reopen=false

    echo " -- Rotated / compressed logs (one recursive pass) "
    # Covers every service directory below in a single walk; rotated files
    # are never held open by a daemon, so no service restarts are needed.
    find /var/log -type f \
        \( -name "*.gz" -o -name "*.old" -o -name "*.log.[0-9]*" -o -name "*.[0-9]" \) \
        -delete 2>/dev/null || true

    echo " -- Core "
    delete_live_logs_over_limit \
        /var/log/error \
        /var/log/network.log \
        /var/log/alternatives.log \
        /var/log/dpkg.log \
        /var/log/kern.log \
        /var/log/debug \
        /var/log/daemon.log \
        /var/log/cron.log \
        /var/log/boot.log \
        /var/log/messages \
        /var/log/apport.log \
        /var/log/syslog \
        /var/log/ubuntu-advantage.log \
        /var/log/ubuntu-advantage-timer.log \
        /var/log/apt/term.log \
        /var/log/apt/history.log \
        /var/log/crypto.txt \
        /var/log/apcupsd.events \
        /var/log/cloud-init.log
    [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ] && _rsyslog_reopen=true
    if [ -d "/var/log/cups/" ]; then
        delete_live_logs_in_dir_over_limit "/var/log/cups"
        [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ] && systemctl restart cups 2>/dev/null || true
    fi
    if [ -d "/var/log/unattended-upgrades/" ]; then
        delete_live_logs_in_dir_over_limit "/var/log/unattended-upgrades"
    fi
    if [ -d "/var/log/samba/" ]; then
        delete_live_logs_in_dir_over_limit "/var/log/samba"
        if [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ]; then
            systemctl restart smbd 2>/dev/null || true
            systemctl restart nmbd 2>/dev/null || true
        fi
    fi

    echo " -- Security "
    delete_live_logs_over_limit /var/log/user.log /var/log/auth.log
    [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ] && _rsyslog_reopen=true
    delete_live_logs_over_limit /var/log/fail2ban.log
    [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ] && systemctl restart fail2ban 2>/dev/null || true
    if [ -d "/var/log/clamav/" ]; then
        delete_live_logs_over_limit /var/log/clamav/clamav.log /var/log/clamav/freshclam.log
        if [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ]; then
            systemctl restart clamav-daemon 2>/dev/null || true
            systemctl restart clamav-freshclam 2>/dev/null || true
        fi
        rm -f /var/log/install_clamav.log
    fi

    echo " -- Databases "
    local _mysql_logs_removed=0
    if [ -d "/var/log/mysql/" ]; then
        delete_live_logs_in_dir_over_limit "/var/log/mysql"
        _mysql_logs_removed=$(( _mysql_logs_removed + LIVE_LOG_REMOVED_LAST ))
    fi
    delete_live_logs_over_limit /var/log/mysql.log
    _mysql_logs_removed=$(( _mysql_logs_removed + LIVE_LOG_REMOVED_LAST ))
    [ "$_mysql_logs_removed" -gt 0 ] && systemctl restart mysql 2>/dev/null || true
    if [ -d "/var/log/mongodb/" ]; then
        delete_live_logs_in_dir_over_limit "/var/log/mongodb"
        if [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ]; then
            systemctl restart mongod 2>/dev/null || systemctl restart mongodb 2>/dev/null || true
        fi
    fi
    # "mongdb" (sic) is a misspelled log dir some old installs created;
    # the name is intentional here, do not "fix" it to mongodb.
    if [ -d "/var/log/mongdb/" ]; then
        delete_live_logs_in_dir_over_limit "/var/log/mongdb"
    fi
    if [ -d "/var/log/redis/" ]; then
        delete_live_logs_in_dir_over_limit "/var/log/redis"
        [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ] && systemctl restart redis-server 2>/dev/null || true
    fi

    echo " -- ELK "
    if [ -d "/var/log/kibana/" ]; then
        delete_live_logs_in_dir_over_limit "/var/log/kibana"
        [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ] && systemctl restart kibana 2>/dev/null || true
    fi
    if [ -d "/var/log/logstash/" ]; then
        delete_live_logs_in_dir_over_limit "/var/log/logstash"
        [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ] && systemctl restart logstash 2>/dev/null || true
    fi
    if [ -d "/var/log/elasticsearch/" ]; then
        delete_live_logs_in_dir_over_limit "/var/log/elasticsearch"
        [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ] && systemctl restart elasticsearch 2>/dev/null || true
    fi
    if [ -d "/var/log/metricbeat/" ]; then
        delete_live_logs_in_dir_over_limit "/var/log/metricbeat"
        [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ] && systemctl restart metricbeat 2>/dev/null || true
    fi

    echo " -- Mail "
    if [ -d "/var/log/mail/" ] || [ -f "/var/log/mail.log" ] || [ -f "/var/log/mail.err" ]; then
        delete_live_logs_over_limit /var/log/mail.log /var/log/mail.err
        if [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ]; then
            _rsyslog_reopen=true
            systemctl restart postfix 2>/dev/null || true
        fi
    fi
    trim_mailbox_to_limit /var/mail/root
    if $_rsyslog_reopen; then
        systemctl kill -s HUP rsyslog 2>/dev/null || systemctl restart rsyslog 2>/dev/null || true
    fi

    echo " -- Web / HTTP "
    if [ -d "/var/log/letsencrypt/" ]; then
        delete_live_logs_in_dir_over_limit "/var/log/letsencrypt"
    fi
    if [ -d "/var/log/apache2/" ]; then
        delete_live_logs_in_dir_over_limit "/var/log/apache2"
        [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ] && systemctl restart apache2 2>/dev/null || true
    fi
    if [ -d "/var/log/lighttpd/" ]; then
        delete_live_logs_in_dir_over_limit "/var/log/lighttpd"
        [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ] && systemctl restart lighttpd 2>/dev/null || true
    fi
    if [ -d "/var/log/nginx/" ]; then
        local _php_fpm_logs_removed=0
        delete_live_logs_in_dir_over_limit "/var/log/nginx"
        [ "$LIVE_LOG_REMOVED_LAST" -gt 0 ] && systemctl restart nginx 2>/dev/null || true
        delete_live_logs_over_limit /var/log/php*-fpm.log
        _php_fpm_logs_removed=$LIVE_LOG_REMOVED_LAST
        if [ "$_php_fpm_logs_removed" -gt 0 ]; then
            while read -r php_fpm; do
                [ -n "$php_fpm" ] || continue
                systemctl restart "$php_fpm" 2>/dev/null || true
            done < <(
                systemctl list-units --type=service --state=active --no-legend 2>/dev/null \
                    | awk '$1 ~ /php.*-fpm/ {print $1}'
            )
        fi
    fi

    echo " -- Pi-Hole "
    if [ -d "/var/log/pihole/" ]; then
        # Only stop/restart units that were active beforehand: pihole-FTL
        # normally replaces dnsmasq, and starting a stray dnsmasq would
        # fight FTL for port 53.
        local _ftl_was_active=false _dnsmasq_was_active=false
        systemctl is-active --quiet pihole-FTL 2>/dev/null && _ftl_was_active=true
        systemctl is-active --quiet dnsmasq 2>/dev/null && _dnsmasq_was_active=true
        echo "    [i] flushing Pi-hole logs/FTL database; this can take minutes on large installs ..."
        pihole -f 2>/dev/null || true
        $_ftl_was_active && systemctl stop pihole-FTL 2>/dev/null || true
        $_dnsmasq_was_active && systemctl stop dnsmasq 2>/dev/null || true
        delete_live_logs_in_dir_over_limit "/var/log/pihole"
        rm -f /var/log/pihole/pihole_updateGravity.log
        rm -f /var/log/update_blocklists_local_servers.log
        $_dnsmasq_was_active && systemctl restart dnsmasq 2>/dev/null || true
        $_ftl_was_active && systemctl restart pihole-FTL 2>/dev/null || true
    fi

    echo " -- Any other oversized log file under /var/log (catch-all, >${LIVE_LOG_DELETE_MB}MB) "
    # Curated sections above cover known services; this catches large log
    # files from anything else installed on a given machine. /var/log/journal,
    # /var/log/audit, and binary login databases (lastlog, wtmp, btmp, faillog)
    # are excluded so they are never corrupted or deleted.
    while IFS= read -r -d '' log_path; do
        rm -f -- "$log_path" 2>/dev/null || true
        [ -e "$log_path" ] || echo "    [>] removed oversized log file: $log_path"
    done < <(find /var/log -xdev \
        \( -path '/var/log/journal' -o -path '/var/log/audit' \) -prune -o \
        -type f ! -name 'lastlog' ! -name 'wtmp' ! -name 'btmp' ! -name 'faillog' \
        -size "+${LIVE_LOG_DELETE_MB}M" -print0 2>/dev/null)

    echo " -- Misc "
    rm -f /var/log/update_core.log /var/log/update_ubuntu.log
    rm -f /var/log/sys_cleanup.log* /var/log/pm-powersave.log*
    rm -f /var/log/vmware-vmsvc.* /var/log/vmware-vmsvc-root.* \
        /var/log/vmware-vmtoolsd-root.* /var/log/vmware-network.*
    rm -f /var/log/netserver.debug_* /var/log/aptitude.*

    _A=$(free_space /var/log)
    report_freed "/var/log cleanup" "$_B" "$_A"

    echo " -- /tmp "
    _B=$(free_space /tmp)
    rm -rf /tmp/pip-* /tmp/resilio_dumps/
    # Live systemd-private-* dirs are the private /tmp of running services
    # (PrivateTmp=yes); only remove ones that look abandoned.
    find /tmp -maxdepth 1 -name "systemd-private-*" -mtime +2 \
        -exec rm -rf {} + 2>/dev/null || true
    _A=$(free_space /tmp)
    report_freed "/tmp cleanup" "$_B" "$_A"

    echo " -- /var/tmp - stale files older than 30 days "
    _B=$(free_space /var/tmp)
    if [ -d "/var/tmp" ]; then
        find /var/tmp -xdev -mindepth 1 \( -type f -o -type l \) \
            -mtime +30 -delete 2>/dev/null || true
        find /var/tmp -xdev -depth -mindepth 1 -type d -empty \
            -delete 2>/dev/null || true
    fi
    _A=$(free_space /var/tmp)
    report_freed "/var/tmp stale files" "$_B" "$_A"

    echo " -- Resilio Sync - logs, metadata, and Archive folders "
    _B=$(free_space)
    if [ -d "/var/lib/resilio-sync/" ]; then
        rm -f /var/lib/resilio-sync/sync.log /var/lib/resilio-sync/sync.log.*
        rm -rf /var/lib/resilio-sync/torrents/ /var/lib/resilio-sync/storage/
    fi
    _A=$(free_space)
    # /media is where removable/secondary data drives are auto-mounted
    # (e.g. /media/data/sync/...); without it those archives were never seen.
    local -a RESILIO_SYNC_ROOTS=("/home" "/mnt" "/media" "/data" "/srv")
    local -a _archives=()
    for sync_root in "${RESILIO_SYNC_ROOTS[@]}"; do
        [ -d "$sync_root" ] || continue
        # Resilio keeps a versioned-file backup per synced folder; naming
        # has varied across versions/platforms (".sync/Archive",
        # ".sync/archive", or a bare ".archive"), so match all of them.
        while IFS= read -r -d '' _dir; do
            _archives+=("$_dir")
        done < <(find "$sync_root" -type d \
            \( -ipath "*/.sync/archive" -o -iname ".archive" \) \
            -prune -print0 2>/dev/null)
    done
    # Archives often live on other filesystems than /, so free_space on /
    # can't see what was reclaimed; size them up before deleting instead.
    local _archive_bytes=0
    if [ "${#_archives[@]}" -gt 0 ]; then
        _archive_bytes=$({ du -scb "${_archives[@]}" 2>/dev/null || true; } | awk 'END {print $1+0}')
        rm -rf "${_archives[@]}" 2>/dev/null || true
    fi
    report_freed "Resilio Sync archives" "$_B" "$(( _A + _archive_bytes ))"

    echo " -- Systemd journal vacuum "
    _B=$(free_space /var/log)
    journalctl --vacuum-time=7d 2>/dev/null || true
    journalctl --vacuum-size=500M 2>/dev/null || true
    _A=$(free_space /var/log)
    report_freed "systemd journal" "$_B" "$_A"

    echo " -- Docker "
    run_docker_cleanup

    echo " -- Ollama - orphaned model blobs (unreferenced by manifests) "
    if [ -d "/usr/share/ollama/.ollama/models/blobs" ] && [ -d "/usr/share/ollama/.ollama/models/manifests" ]; then
        _B=$(free_space /usr/share/ollama)
        local _ollama_refs _ollama_blob _ollama_bn _ollama_removed=0
        _ollama_refs=$(mktemp /tmp/sys_cleanup_ollama_refs.XXXXXX 2>/dev/null || true)
        if [ -n "${_ollama_refs:-}" ]; then
            grep -rhoE 'sha256:[0-9a-f]{64}' /usr/share/ollama/.ollama/models/manifests 2>/dev/null \
                | tr ':' '-' | sort -u > "$_ollama_refs" || true
            if [ -s "$_ollama_refs" ]; then
                while IFS= read -r -d '' _ollama_blob; do
                    _ollama_bn="$(basename -- "$_ollama_blob")"
                    if ! grep -qxF -- "$_ollama_bn" "$_ollama_refs"; then
                        if rm -f -- "$_ollama_blob" 2>/dev/null; then
                            _ollama_removed=$(( _ollama_removed + 1 ))
                        fi
                    fi
                done < <(find /usr/share/ollama/.ollama/models/blobs -maxdepth 1 -type f -name 'sha256-*' -print0 2>/dev/null)
            fi
            rm -f -- "$_ollama_refs"
        fi
        _A=$(free_space /usr/share/ollama)
        report_freed "Ollama orphaned blobs" "$_B" "$_A"
        [ "$_ollama_removed" -gt 0 ] && echo "  (removed $_ollama_removed unreferenced Ollama blob(s))"
    fi

    echo " -- Package-manager caches (pip, uv, npm, yarn) "
    _B=$(free_space)
    # /root/.local/lib holds root's `pip install --user` site-packages —
    # installed software, not cache — and must never be deleted here.
    rm -rf /root/.cache/pip/ /root/.cache/uv/ /root/.npm/_cacache/ /root/.cache/yarn/
    for _pip_home in /home/*/; do
        [ -d "$_pip_home" ] || continue
        rm -rf "${_pip_home}.cache/pip/" "${_pip_home}.cache/uv/" \
               "${_pip_home}.npm/_cacache/" "${_pip_home}.cache/yarn/"
    done
    _A=$(free_space)
    report_freed "Package-manager caches" "$_B" "$_A"

    echo " -- Crash dumps "
    _B=$(free_space /var)
    [ -d "/var/crash" ] && find /var/crash -xdev -type f -mtime +7 -delete 2>/dev/null || true
    [ -d "/var/lib/systemd/coredump" ] && find /var/lib/systemd/coredump -xdev \
        -type f -mtime +7 -delete 2>/dev/null || true
    if have_cmd coredumpctl; then
        coredumpctl --vacuum-time=7d >/dev/null 2>&1 || true
    fi
    _A=$(free_space /var)
    report_freed "Crash dumps" "$_B" "$_A"

    echo " -- Snap / Flatpak - remove old revisions & unused runtimes "
    _B=$(free_space)
    if have_cmd snap; then
        snap list --all 2>/dev/null | awk '/disabled/{print $1, $3}' | \
            while read -r snapname revision; do
                snap remove "$snapname" --revision="$revision" 2>/dev/null || true
            done
    fi
    if have_cmd flatpak; then
        flatpak uninstall --unused -y --noninteractive >/dev/null 2>&1 || true
    fi
    _A=$(free_space)
    report_freed "Snap / Flatpak unused" "$_B" "$_A"

    echo " -- Deleted-but-held-open log files under /var/log: truncate via /proc/<pid>/fd "
    _B=$(free_space)
    _held=0
    _truncated=0
    if have_cmd lsof; then
        while read -r pid fd; do
            [ -n "${pid:-}" ] || continue
            [ -n "${fd:-}" ] || continue
            _held=$(( _held + 1 ))
            fd_num="${fd//[^0-9]/}"
            [ -n "$fd_num" ] || continue
            proc_fd="/proc/$pid/fd/$fd_num"
            _proc_comm=$(cat "/proc/$pid/comm" 2>/dev/null || true)
            case "${_proc_comm:-}" in
                auditd|syslogd|rsyslogd|syslog-ng|fail2ban*|systemd-journald) continue ;;
            esac
            if [ -e "$proc_fd" ] && truncate -s 0 "$proc_fd" 2>/dev/null; then
                _truncated=$(( _truncated + 1 ))
            fi
        done < <(
            # Only touch files whose path was under /var/log; truncating
            # other deleted-but-open files (e.g. database temp/undo files)
            # can corrupt running services. $10 is NAME in +L1 output.
            lsof -nP +L1 2>/dev/null \
                | awk 'NR > 1 && $5 == "REG" && $4 ~ /^[0-9]+[A-Za-z]*$/ && $10 ~ /^\/var\/log\// {print $2, $4}'
        )
    else
        echo "  [!] lsof not installed; skipping held-open file scan"
    fi
    _A=$(free_space)
    report_freed "Held-open deleted files" "$_B" "$_A"
    if [ "$_held" -gt 0 ]; then
        echo "  (${_truncated}/${_held} held-open deleted regular file descriptors truncated)"
    fi

    echo " -- RAM / Page cache "
    _RAM_B=$(ram_used)
    _swap_cleared=false
    if $RECLAIM_RAM; then
        # Dropping caches discards warm dentry/inode/page caches and usually
        # hurts performance more than it helps; kept behind --reclaim-ram.
        # The writes fail harmlessly in containers where /proc/sys/vm is RO.
        sync
        echo 3 2>/dev/null > /proc/sys/vm/drop_caches || true
        echo 1 2>/dev/null > /proc/sys/vm/compact_memory || true

        SWAP_USED=$(free -b | awk '/Swap/ {print $3}')
        RAM_FREE=$(free -b | awk '/Mem/ {print $4}')
        if [ "${SWAP_USED:-0}" -gt 0 ] && [ "${RAM_FREE:-0}" -gt "${SWAP_USED:-0}" ]; then
            if swapoff -a 2>/dev/null; then
                swapon -a 2>/dev/null || true
                _swap_cleared=true
            fi
        fi
    else
        echo "  (skipped; run with --reclaim-ram to drop caches and cycle swap)"
    fi

    _RAM_A=$(ram_used)
    _ram_diff=$(( _RAM_B - _RAM_A ))
    if [ "$_ram_diff" -gt 1048576 ]; then
        _ram_human=$(numfmt --to=iec-i --suffix=B "$_ram_diff")
        echo "  [+] RAM freed - ${_ram_human} (page cache drop + compaction)"
        SUMMARY+=("RAM page cache|${_ram_human}")
    fi
    if $_swap_cleared; then
        echo "  [+] Swap cleared"
        SUMMARY+=("Swap|cleared")
    fi

    echo " -- APT housekeeping (after cleanup so indexes are fresh) "
    _B=$(free_space /var)
    apt-get "${apt_opts[@]}" autoremove -y -q 2>/dev/null || true
    apt-get autoclean -q 2>/dev/null || true
    apt-get "${apt_opts[@]}" -f install -y -q 2>/dev/null || true
    apt-get update -q 2>/dev/null || true
    if $WITH_UPGRADES; then
        apt-get "${apt_opts[@]}" upgrade -y -q 2>/dev/null || true
        apt-get "${apt_opts[@]}" dist-upgrade -y -q 2>/dev/null || true
    else
        echo "  (package upgrades skipped; run with --with-upgrades to enable)"
    fi
    dpkg --configure -a 2>/dev/null || true
    apt-get "${apt_opts[@]}" install -y -q ncdu traceroute rsync 2>/dev/null || true
    _A=$(free_space /var)
    report_freed "APT autoremove/upgrade" "$_B" "$_A"

    echo "--- Removing all but the running kernel and the newest 2 versions --- "
    current=$(uname -r)
    current_ver=$(printf '%s\n' "$current" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+' || true)

    # Every versioned kernel package in any dpkg state — installed (ii) and
    # removed-but-config-remains (rc) leftovers, including unsigned images
    # and Proxmox VE kernels (proxmox-kernel-* / pve-kernel-*).
    _kernel_pkgs=$(dpkg -l 2>/dev/null \
        | awk '/^(ii|rc)/ && $2 ~ /^(linux-(image|image-unsigned|modules|modules-extra|headers)|proxmox-kernel|pve-kernel)-[0-9]/ {print $2}') || true

    if [ -z "$_kernel_pkgs" ]; then
        echo "  No versioned kernel packages found; skipping kernel cleanup."
    else
        _keep_versions=$(printf '%s\n' "$_kernel_pkgs" \
            | grep -oE '[0-9]+\.[0-9]+\.[0-9]+-[0-9]+' | sort -Vu | tail -n 2 || true)
        if [ -n "$current_ver" ] && ! printf '%s\n' "$_keep_versions" | grep -qxF -- "$current_ver"; then
            _keep_versions=$(printf '%s\n%s\n' "$_keep_versions" "$current_ver")
        fi
        echo "  Keeping kernel versions (running: $current):"
        printf '%s\n' "$_keep_versions" | sed 's/^/    /'

        # Purge every kernel package whose version is not in the keep set;
        # the running kernel's full name is excluded again as a backstop.
        _purge_pkgs=$(printf '%s\n' "$_kernel_pkgs" | awk -v keep="${_keep_versions//$'\n'/ }" '
            BEGIN { n = split(keep, k, " "); for (i = 1; i <= n; i++) keepset[k[i]] = 1 }
            match($0, /[0-9]+\.[0-9]+\.[0-9]+-[0-9]+/) {
                if (!(substr($0, RSTART, RLENGTH) in keepset)) print $0
            }' | grep -vF -- "$current" || true)

        if [ -n "$_purge_pkgs" ]; then
            echo "  Purging old kernel packages:"
            printf '%s\n' "$_purge_pkgs" | sed 's/^/    /'
            printf '%s\n' "$_purge_pkgs" \
                | xargs -r apt-get "${apt_opts[@]}" -y purge 2>/dev/null || true
            # dpkg fallback cleans any rc entries apt could not touch.
            printf '%s\n' "$_purge_pkgs" | xargs -r dpkg --purge 2>/dev/null || true
        else
            echo "  Nothing to purge."
        fi

        apt-get "${apt_opts[@]}" -y autoremove --purge 2>/dev/null || true
    fi

    echo " -- SUMMARY REPORT "
    end_free_space=$(free_space)
    end_ram_used=$(ram_used)
    total_disk_diff=$(( end_free_space - start_free_space ))
    total_ram_diff=$(( start_ram_used - end_ram_used ))

    echo ""
    echo "============================================================"
    echo "  CLEANUP REPORT"
    echo "============================================================"

    if [ "${#SUMMARY[@]}" -eq 0 ]; then
        echo "  No section freed more than 1MB - system was already clean."
    else
        printf "  %-36s  %s\n" "Section" "Freed"
        echo "  ----------------------------------------------------"
        for snapshot_item in "${SUMMARY[@]}"; do
            label="${snapshot_item%%|*}"
            amount="${snapshot_item##*|}"
            printf "  %-36s  %s\n" "$label" "$amount"
        done
    fi

    echo ""
    echo "  (per-section rows measure the filesystem each path lives on;"
    echo "   the totals below measure the root filesystem only)"
    echo "  ----------------------------------------------------"
    if [ "$total_disk_diff" -ge 0 ]; then
        printf "  %-36s  %s\n" "Total disk reclaimed" \
            "$(numfmt --to=iec-i --suffix=B "$total_disk_diff")"
    else
        printf "  %-36s  -%s (upgrades used disk)\n" "Total disk reclaimed" \
            "$(numfmt --to=iec-i --suffix=B "$(( -total_disk_diff ))")"
    fi

    if [ "$total_ram_diff" -gt 0 ]; then
        printf "  %-36s  %s\n" "Total RAM freed" \
            "$(numfmt --to=iec-i --suffix=B "$total_ram_diff")"
    fi

    echo ""
    printf "  %-20s  %s  ->  %s\n" "Disk free" \
        "$(numfmt --to=iec-i --suffix=B "$start_free_space")" \
        "$(df -Ph / | awk 'NR==2 {print $4}')"
    printf "  %-20s  %s  ->  %s\n" "RAM used" \
        "$(numfmt --to=iec-i --suffix=B "$start_ram_used")" \
        "$(free -h | awk '/Mem/ {print $3}')"
    echo "============================================================"
    echo ""

    echo " -- Diagnostics "
    echo "Top 10 largest items in /var/log:"
    du -xah /var/log 2>/dev/null | sort -rh | head -10 || true

    if $DIAGNOSTICS; then
        echo ""
        echo "Top 10 largest items on / (one filesystem, depth 3):"
        du -xh -d 3 --exclude="$BACKUP_ROOT" / 2>/dev/null | sort -rh | head -10 || true

        echo ""
        echo "Files still larger than 500MB:"
        find / -xdev -type f -size +500M 2>/dev/null || true
    else
        echo ""
        echo "(full-disk usage scans skipped; run with --diagnostics to enable)"
    fi

    echo ""
    echo "Installed kernel images (running: $(uname -r)):"
    dpkg --list | grep linux-image || true
    echo "To remove a specific old kernel: apt-get purge linux-image-x.x.x.x-generic"

    echo ""
    echo "To run an interactive filesize viewer:  ncdu /"
    echo ""

    echo " -- Self-update "
    if $ENABLE_SELF_UPDATE; then
        if wget -q -T 30 "$SELF_UPDATE_URL" -O "$SCRIPT_PATH.tmp" \
            && bash -n "$SCRIPT_PATH.tmp" \
            && chmod u+x "$SCRIPT_PATH.tmp" \
            && mv -f -- "$SCRIPT_PATH.tmp" "$SCRIPT_PATH"; then
            echo "Script updated at $SCRIPT_PATH"
        else
            rm -f -- "$SCRIPT_PATH.tmp"
            echo "Script self-update failed (download or syntax check) - keeping current version"
        fi
    else
        echo "Self-update disabled. Re-enable ENABLE_SELF_UPDATE=true only if you control the source URL."
    fi

    echo ""
    echo "DONE!"
    echo ""

    df -h
}

# ---------------------------------------------------------------------------
# Entrypoint
# ---------------------------------------------------------------------------

run_docker_mode() {
    local item
    SUMMARY=()
    echo "Running sys_cleanup.sh --docker-only at $(date)$($DRY_RUN && echo ' (dry run)')"
    run_docker_cleanup
    if [ "${#SUMMARY[@]}" -gt 0 ]; then
        for item in "${SUMMARY[@]}"; do
            printf "  %-36s  %s\n" "${item%%|*}" "${item##*|}"
        done
    fi
    echo ""
    docker system df 2>/dev/null || true
}

main() {
    parse_args "$@"
    require_root

    case "$RUN_MODE" in
        cleanup)
            acquire_cleanup_lock
            run_cleanup
            ;;
        docker)
            acquire_cleanup_lock
            run_docker_mode
            ;;
        backup|prune)
            run_backup_mode
            ;;
        *)
            die "Unsupported mode: $RUN_MODE"
            ;;
    esac
}

main "$@"
