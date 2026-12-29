#!/usr/bin/env bash
# verify-backup.sh — Integrity-check a backup archive.
#
# Checks, in order:
#   1. SHA-256 checksum (against <archive>.sha256 if present).
#   2. Archive readability: the full tar listing must succeed.
#   3. Optional: compare archive entries against files on disk.
# A backup you have never verified (or restored) is a hope, not a backup.
set -euo pipefail

ARCHIVE=""
CHECKSUM_FILE=""
LIST=0
COMPARE=0

log() {
    local level="$1"; shift
    printf '[%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')" "$level" "$*"
}
die() { log "ERROR" "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: verify-backup.sh [--list] [--compare] [--checksum FILE] ARCHIVE.tar.gz
       verify-backup.sh --help

Verify a backup created by backup.sh:
  1. SHA-256 checksum against ARCHIVE.tar.gz.sha256 (if present)
  2. Full tar listing (proves the archive is readable end to end)
  3. Entry count and a short preview of contents

Options:
  --list           Print every entry in the archive.
  --compare        Also check that each file entry still exists on disk
                   at its original absolute path, and report differences.
                   (Useful right after a backup; files may legitimately
                   have changed or been deleted since.)
  --checksum FILE  Checksum file to use (default: ARCHIVE.tar.gz.sha256)
  -h, --help       Show this help and exit.

Exit status is non-zero if the checksum mismatches or the archive
cannot be read.

Examples:
  ./scripts/verify-backup.sh /var/backups/myapp/backup-20260101-020000.tar.gz
  ./scripts/verify-backup.sh --list /tmp/backups/backup-20260101-020000.tar.gz
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --list) LIST=1; shift ;;
        --compare) COMPARE=1; shift ;;
        --checksum) [[ $# -ge 2 ]] || die "--checksum requires a file argument"; CHECKSUM_FILE="$2"; shift 2 ;;
        -*) die "Unknown argument: $1 (try --help)" ;;
        *)
            [[ -z "$ARCHIVE" ]] || die "Only one archive argument is allowed"
            ARCHIVE="$1"; shift ;;
    esac
done

[[ -n "$ARCHIVE" ]] || { usage >&2; die "No archive given"; }
[[ -f "$ARCHIVE" ]] || die "Archive not found: $ARCHIVE"
[[ -z "$CHECKSUM_FILE" ]] && CHECKSUM_FILE="${ARCHIVE}.sha256"

archive_dir="$(cd "$(dirname "$ARCHIVE")" && pwd)"
archive_name="$(basename "$ARCHIVE")"

# 1. Checksum ---------------------------------------------------------------
if [[ -f "$CHECKSUM_FILE" ]]; then
    log "INFO" "Verifying SHA-256 checksum: $CHECKSUM_FILE"
    # The checksum file stores the bare filename, so verify from its dir.
    if (cd "$archive_dir" && sha256sum -c "$(basename "$CHECKSUM_FILE")"); then
        log "INFO" "Checksum OK: $archive_name matches its recorded SHA-256."
    else
        die "Checksum MISMATCH for $archive_name — do not trust this backup."
    fi
else
    log "WARN" "No checksum file found at $CHECKSUM_FILE — skipping checksum verification."
    log "INFO" "Current SHA-256: $(sha256sum "$ARCHIVE" | cut -d' ' -f1)"
fi

# 2. Archive readability + contents -----------------------------------------
log "INFO" "Listing archive contents (integrity check)..."
listing="$(tar -tzf "$ARCHIVE")" || die "Archive is unreadable or corrupt: $ARCHIVE"
entry_count="$(printf '%s\n' "$listing" | grep -c . || true)"
log "INFO" "Archive readable. Entries: ${entry_count}"

if [[ "$LIST" -eq 1 ]]; then
    printf '%s\n' "$listing"
else
    log "INFO" "First entries (use --list for all):"
    printf '%s\n' "$listing" | head -n 10 | sed 's/^/    /'
fi

# 3. Optional comparison against disk ----------------------------------------
if [[ "$COMPARE" -eq 1 ]]; then
    log "INFO" "Comparing archive entries against files on disk..."
    present=0
    missing=0
    while IFS= read -r entry; do
        [[ -z "$entry" || "$entry" == */ ]] && continue  # skip directories
        if [[ -e "/${entry}" ]]; then
            present=$((present + 1))
        else
            log "WARN" "In archive but not on disk now: /${entry}"
            missing=$((missing + 1))
        fi
    done <<< "$listing"
    log "INFO" "Compare done. Present on disk: ${present}, missing: ${missing}"
    log "INFO" "Note: missing files may simply have been deleted/changed since the backup."
fi

log "INFO" "Verification PASSED: $ARCHIVE"
