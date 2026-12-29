#!/usr/bin/env bash
# backup.sh — Timestamped tar.gz backup with SHA-256 checksum + retention.
#
# Safety:
#   * --dry-run previews everything and writes/deletes nothing.
#   * Retention cleanup only ever deletes files matching
#     "<prefix>-*.tar.gz" (and their .sha256) directly inside the
#     configured backup directory — never recursively, never elsewhere.
#   * Refuses obviously dangerous backup directories (/, /etc, ...).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG_FILE="${PROJECT_DIR}/config/backup.conf"
DRY_RUN=0

# Config values (overridable by CLI flags below).
BACKUP_DIR=""
SOURCE_DIRS_RAW=""
RETENTION_DAYS="14"
LOG_FILE=""
BACKUP_NAME_PREFIX="backup"

CLI_SOURCES=()
CLI_BACKUP_DIR=""
CLI_RETENTION=""
CLI_LOG_FILE=""

log() {
    local level="$1"; shift
    local line
    line="[$(date '+%Y-%m-%d %H:%M:%S %z')] [${level}] $*"
    printf '%s\n' "$line"
    if [[ -n "$LOG_FILE" && "$DRY_RUN" -eq 0 ]]; then
        printf '%s\n' "$line" >> "$LOG_FILE"
    fi
}
die() { log "ERROR" "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: backup.sh [--config FILE] [--dry-run]
                 [--source DIR]... [--dest DIR]
                 [--retention-days N] [--log-file FILE]
       backup.sh --help

Create a timestamped .tar.gz backup of the configured directories,
write a .sha256 checksum next to it, then delete backups older than
the retention period (only inside the backup directory).

Options:
  --config FILE        Backup config (default: ../config/backup.conf)
  --dry-run            Print what would happen; write/delete nothing.
  --source DIR         Directory to back up (repeatable; overrides config)
  --dest DIR           Backup destination directory (overrides config)
  --retention-days N   Delete backups older than N days (0 = keep all)
  --log-file FILE      Also append timestamped logs to FILE
  -h, --help           Show this help and exit.

Config file (KEY=VALUE, # comments; see config/backup.conf):
  BACKUP_DIR=/var/backups/myapp
  SOURCE_DIRS=/etc/myapp,/home/shared/docs
  RETENTION_DAYS=14
  LOG_FILE=/var/log/myapp-backup.log
  BACKUP_NAME_PREFIX=backup

Examples:
  ./scripts/backup.sh --dry-run
  ./scripts/backup.sh --config config/backup.conf
  ./scripts/backup.sh --source /tmp/data --dest /tmp/backups --retention-days 7
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --dry-run) DRY_RUN=1; shift ;;
        --config) [[ $# -ge 2 ]] || die "--config requires a file argument"; CONFIG_FILE="$2"; shift 2 ;;
        --source) [[ $# -ge 2 ]] || die "--source requires a directory argument"; CLI_SOURCES+=("$2"); shift 2 ;;
        --dest) [[ $# -ge 2 ]] || die "--dest requires a directory argument"; CLI_BACKUP_DIR="$2"; shift 2 ;;
        --retention-days) [[ $# -ge 2 ]] || die "--retention-days requires a number"; CLI_RETENTION="$2"; shift 2 ;;
        --log-file) [[ $# -ge 2 ]] || die "--log-file requires a file argument"; CLI_LOG_FILE="$2"; shift 2 ;;
        *) die "Unknown argument: $1 (try --help)" ;;
    esac
done

# --- Load config (parsed, never sourced/executed) -------------------------
if [[ -f "$CONFIG_FILE" ]]; then
    while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
        line="${raw_line#"${raw_line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" == *=* ]] || die "Invalid config line (expected KEY=VALUE): $raw_line"
        key="${line%%=*}"
        value="${line#*=}"
        # Trim whitespace and optional surrounding quotes from the value.
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        value="${value%\"}"; value="${value#\"}"
        value="${value%\'}"; value="${value#\'}"
        case "$key" in
            BACKUP_DIR) BACKUP_DIR="$value" ;;
            SOURCE_DIRS) SOURCE_DIRS_RAW="$value" ;;
            RETENTION_DAYS) RETENTION_DAYS="$value" ;;
            LOG_FILE) LOG_FILE="$value" ;;
            BACKUP_NAME_PREFIX) BACKUP_NAME_PREFIX="$value" ;;
            *) log "WARN" "Ignoring unknown config key: $key" ;;
        esac
    done < "$CONFIG_FILE"
elif [[ ${#CLI_SOURCES[@]} -eq 0 || -z "$CLI_BACKUP_DIR" ]]; then
    die "Config file not found: $CONFIG_FILE (or pass --source and --dest)"
fi

# CLI overrides config.
[[ -n "$CLI_BACKUP_DIR" ]] && BACKUP_DIR="$CLI_BACKUP_DIR"
[[ -n "$CLI_RETENTION" ]] && RETENTION_DAYS="$CLI_RETENTION"
[[ -n "$CLI_LOG_FILE" ]] && LOG_FILE="$CLI_LOG_FILE"

SOURCE_DIRS=()
if [[ ${#CLI_SOURCES[@]} -gt 0 ]]; then
    SOURCE_DIRS=("${CLI_SOURCES[@]}")
elif [[ -n "$SOURCE_DIRS_RAW" ]]; then
    IFS=',' read -ra SOURCE_DIRS <<< "$SOURCE_DIRS_RAW"
fi

# --- Validate inputs -------------------------------------------------------
[[ -n "$BACKUP_DIR" ]] || die "BACKUP_DIR is not set (config or --dest)"
[[ ${#SOURCE_DIRS[@]} -gt 0 ]] || die "No source directories configured (SOURCE_DIRS or --source)"
[[ "$RETENTION_DAYS" =~ ^[0-9]+$ ]] || die "RETENTION_DAYS must be a non-negative integer: $RETENTION_DAYS"
[[ "$BACKUP_NAME_PREFIX" =~ ^[A-Za-z0-9._-]+$ ]] || die "BACKUP_NAME_PREFIX may only contain letters, digits, dot, underscore, hyphen"

# Refuse dangerous destinations: retention deletes files in this dir,
# so it must be a dedicated backup directory, never a system directory.
case "$BACKUP_DIR" in
    /|/etc|/usr|/bin|/sbin|/var|/home|/root|/boot|/lib|/lib64|/opt|/srv)
        die "Refusing to use system directory as BACKUP_DIR: $BACKUP_DIR — use a dedicated directory such as /var/backups/myapp" ;;
esac
[[ "$BACKUP_DIR" == /* ]] || die "BACKUP_DIR must be an absolute path: $BACKUP_DIR"

for src in "${SOURCE_DIRS[@]}"; do
    [[ -d "$src" ]] || die "Source directory does not exist or is not a directory: $src"
done

if [[ "$DRY_RUN" -eq 1 ]]; then
    log "INFO" "DRY-RUN mode: no archive will be written and nothing will be deleted."
else
    mkdir -p "$BACKUP_DIR"
    if [[ -n "$LOG_FILE" ]]; then
        mkdir -p "$(dirname "$LOG_FILE")"
        touch "$LOG_FILE"
    fi
fi

timestamp="$(date '+%Y%m%d-%H%M%S')"
archive_name="${BACKUP_NAME_PREFIX}-${timestamp}.tar.gz"
archive_path="${BACKUP_DIR}/${archive_name}"
checksum_path="${archive_path}.sha256"

# Store paths relative to / inside the archive (no leading slash), so a
# restore can safely extract under any target directory.
tar_members=()
for src in "${SOURCE_DIRS[@]}"; do
    abs_src="$(cd "$src" && pwd)"
    tar_members+=("${abs_src#/}")
    log "INFO" "Source: $abs_src"
done
log "INFO" "Destination: $archive_path"
log "INFO" "Retention: ${RETENTION_DAYS} day(s) (0 = keep all)"

if [[ "$DRY_RUN" -eq 1 ]]; then
    log "INFO" "+ tar -czf $archive_path -C / ${tar_members[*]}"
    log "INFO" "+ sha256sum $archive_name > $checksum_path"
else
    # Write to a temp file in the same directory, then rename, so a
    # failed/interrupted run never leaves a half-written backup that
    # looks valid.
    tmp_archive="$(mktemp "${BACKUP_DIR}/.${archive_name}.tmp.XXXXXX")"
    trap 'rm -f "$tmp_archive"' EXIT
    tar -czf "$tmp_archive" -C / "${tar_members[@]}"
    mv "$tmp_archive" "$archive_path"
    trap - EXIT
    chmod 600 "$archive_path"
    # Checksum file stores just the filename so `sha256sum -c` works
    # from inside the backup directory wherever it is moved.
    (cd "$BACKUP_DIR" && sha256sum "$archive_name" > "${archive_name}.sha256")
    chmod 600 "$checksum_path"
    size="$(du -h "$archive_path" | cut -f1)"
    log "INFO" "Backup created: $archive_path (${size})"
    log "INFO" "Checksum written: $checksum_path"
fi

# --- Retention cleanup ------------------------------------------------------
if [[ "$RETENTION_DAYS" -eq 0 ]]; then
    log "INFO" "Retention disabled (0 days): keeping all backups."
elif [[ -d "$BACKUP_DIR" ]]; then
    # Safety: resolve the real path and re-check it before deleting.
    real_backup_dir="$(cd "$BACKUP_DIR" && pwd -P)"
    case "$real_backup_dir" in
        /|/etc|/usr|/bin|/sbin|/var|/home|/root)
            die "Refusing retention cleanup in system directory: $real_backup_dir" ;;
    esac
    deleted=0
    # -maxdepth 1 + exact name pattern: only our own archives, only here.
    while IFS= read -r -d '' old_file; do
        # Paranoia: the file must sit directly inside the backup dir.
        [[ "$(dirname "$old_file")" == "$real_backup_dir" ]] || continue
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log "INFO" "[dry-run] Would delete old backup: $old_file"
        else
            log "INFO" "Deleting backup older than ${RETENTION_DAYS} day(s): $old_file"
            rm -f -- "$old_file" "${old_file}.sha256"
        fi
        deleted=$((deleted + 1))
    done < <(find "$real_backup_dir" -maxdepth 1 -type f \
                  -name "${BACKUP_NAME_PREFIX}-*.tar.gz" \
                  -mtime "+${RETENTION_DAYS}" -print0)
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log "INFO" "Retention cleanup done. Old backups that would be removed (dry-run): ${deleted}"
    else
        log "INFO" "Retention cleanup done. Old backups removed: ${deleted}"
    fi
fi

log "INFO" "Backup run finished successfully."
