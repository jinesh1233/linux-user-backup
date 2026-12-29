#!/usr/bin/env bash
# restore.sh — Restore a backup archive into a target directory.
#
# Safety:
#   * Asks for confirmation before extracting into a non-empty target
#     (skip with --yes, e.g. from automation you have already reviewed).
#   * --dry-run lists what would be extracted and writes nothing.
#   * Rejects archives containing absolute paths or ".." traversal.
#   * Never deletes anything: extraction only adds/overwrites files
#     inside the target directory.
#   * Verifies the SHA-256 checksum first when one is present.
set -euo pipefail

ARCHIVE=""
TARGET_DIR=""
ASSUME_YES=0
DRY_RUN=0
STRIP_COMPONENTS=0

log() {
    local level="$1"; shift
    printf '[%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')" "$level" "$*"
}
die() { log "ERROR" "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: restore.sh --archive FILE --target DIR [--yes] [--dry-run]
                  [--strip-components N]
       restore.sh --help

Restore a backup created by backup.sh into a target directory.
Archives store paths relative to / (e.g. home/shared/docs/file.txt),
so restoring into /tmp/restore-test recreates that tree underneath it.
Use --strip-components to drop leading path components if you want the
files directly under the target.

Options:
  --archive FILE        Backup archive (.tar.gz) to restore (required)
  --target DIR          Directory to extract into (required, created
                        if it does not exist)
  --yes                 Do not prompt for confirmation
  --dry-run             List entries that would be extracted; write nothing
  --strip-components N  Strip N leading path components (tar option)
  -h, --help            Show this help and exit.

Safety:
  - Confirmation is required before extracting into a non-empty target.
  - Nothing is ever deleted; files are only added/overwritten inside
    the target directory.
  - Archives with absolute paths or ".." entries are rejected.
  - The SHA-256 checksum is verified first when <archive>.sha256 exists.

Examples:
  # Preview first (recommended):
  ./scripts/restore.sh --archive /tmp/backups/backup-20260101-020000.tar.gz \
      --target /tmp/restore-test --dry-run
  # Real restore to a scratch directory, then inspect before using:
  ./scripts/restore.sh --archive /tmp/backups/backup-20260101-020000.tar.gz \
      --target /tmp/restore-test
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --archive) [[ $# -ge 2 ]] || die "--archive requires a file argument"; ARCHIVE="$2"; shift 2 ;;
        --target) [[ $# -ge 2 ]] || die "--target requires a directory argument"; TARGET_DIR="$2"; shift 2 ;;
        --yes) ASSUME_YES=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --strip-components)
            [[ $# -ge 2 ]] || die "--strip-components requires a number"
            [[ "$2" =~ ^[0-9]+$ ]] || die "--strip-components must be a non-negative integer: $2"
            STRIP_COMPONENTS="$2"; shift 2 ;;
        *) die "Unknown argument: $1 (try --help)" ;;
    esac
done

[[ -n "$ARCHIVE" ]] || die "--archive is required (try --help)"
[[ -n "$TARGET_DIR" ]] || die "--target is required (try --help)"
[[ -f "$ARCHIVE" ]] || die "Archive not found: $ARCHIVE"

# Never extract straight over a system directory.
case "$TARGET_DIR" in
    /|/etc|/usr|/bin|/sbin|/var|/boot|/lib|/lib64)
        die "Refusing to restore directly into system directory: $TARGET_DIR — restore to a scratch directory first, inspect, then copy what you need." ;;
esac

# Verify checksum before touching anything.
if [[ -f "${ARCHIVE}.sha256" ]]; then
    log "INFO" "Verifying SHA-256 checksum before restore..."
    if (cd "$(dirname "$ARCHIVE")" && sha256sum -c "$(basename "$ARCHIVE").sha256" >/dev/null); then
        log "INFO" "Checksum OK."
    else
        die "Checksum MISMATCH for $ARCHIVE — refusing to restore a corrupt/tampered backup."
    fi
else
    log "WARN" "No checksum file (${ARCHIVE}.sha256); proceeding without checksum verification."
fi

# Inspect entries: reject absolute paths and directory traversal, which
# could otherwise write outside the target directory.
listing="$(tar -tzf "$ARCHIVE")" || die "Archive is unreadable or corrupt: $ARCHIVE"
while IFS= read -r entry; do
    case "$entry" in
        /*) die "Unsafe archive: absolute path entry '$entry' — refusing to restore." ;;
        ../*|*/../*|*/..) die "Unsafe archive: path traversal entry '$entry' — refusing to restore." ;;
    esac
done <<< "$listing"
entry_count="$(printf '%s\n' "$listing" | grep -c . || true)"
log "INFO" "Archive: $ARCHIVE (${entry_count} entries)"
log "INFO" "Target:  $TARGET_DIR"

if [[ "$DRY_RUN" -eq 1 ]]; then
    log "INFO" "DRY-RUN: would extract the following into $TARGET_DIR (nothing written):"
    printf '%s\n' "$listing" | sed 's/^/    /'
    log "INFO" "Dry-run complete. Re-run without --dry-run to restore."
    exit 0
fi

# Confirmation before overwriting anything in a non-empty target.
if [[ -d "$TARGET_DIR" ]] && [[ -n "$(ls -A "$TARGET_DIR" 2>/dev/null)" ]]; then
    if [[ "$ASSUME_YES" -eq 0 ]]; then
        printf 'Target directory %s is not empty. Files inside it may be overwritten.\n' "$TARGET_DIR"
        printf 'Continue? [y/N] '
        read -r reply
        case "$reply" in
            y|Y|yes|YES) ;;
            *) log "INFO" "Aborted by user. Nothing was changed."; exit 0 ;;
        esac
    else
        log "WARN" "Target $TARGET_DIR is not empty; proceeding because --yes was given."
    fi
fi

mkdir -p "$TARGET_DIR"
# --no-same-owner: restored files belong to the user running the restore
# (important when restoring as root from an untrusted archive).
tar -xzf "$ARCHIVE" -C "$TARGET_DIR" \
    --strip-components="$STRIP_COMPONENTS" --no-same-owner

log "INFO" "Restore complete: ${entry_count} entries extracted into $TARGET_DIR"
log "INFO" "Inspect the restored files before copying them anywhere live."
