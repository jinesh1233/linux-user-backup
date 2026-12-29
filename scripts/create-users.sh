#!/usr/bin/env bash
# create-users.sh — Create Linux users/groups from a config file.
#
# Safety:
#   * Idempotent: existing users/groups are skipped, never recreated.
#   * Least privilege: home directories are 750, sudo only when flagged.
#   * No hardcoded passwords: new accounts are created locked. An admin
#     must set a password manually afterwards (e.g. `sudo passwd <user>`)
#     or install an SSH key — this script never sets one.
#   * Use --dry-run first to preview every action.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG_FILE="${PROJECT_DIR}/config/users.conf"
DRY_RUN=0
LOG_FILE=""

log() {
    local level="$1"; shift
    local line
    line="[$(date '+%Y-%m-%d %H:%M:%S %z')] [${level}] $*"
    printf '%s\n' "$line"
    if [[ -n "$LOG_FILE" ]]; then
        printf '%s\n' "$line" >> "$LOG_FILE"
    fi
}
die() { log "ERROR" "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: create-users.sh [--config FILE] [--dry-run] [--log-file FILE]
       create-users.sh --help

Create users and groups listed in a config file (idempotent).

Options:
  --config FILE   Users config file
                  (default: ../config/users.conf relative to this script)
  --dry-run       Print what would be done; make no changes.
                  Dry-run does not require root.
  --log-file FILE Also append timestamped log lines to FILE.
  -h, --help      Show this help and exit.

Config format (one user per line, colon-separated):
  username:primary_group:supplementary_groups:sudo:shell
  - supplementary_groups: comma-separated list, or "-" for none
  - sudo: "yes" only if the user truly needs sudo, otherwise "no"
  - shell: e.g. /bin/bash or /usr/sbin/nologin for service accounts
  Blank lines and lines starting with # are ignored.

Example:
  alice:developers:-:no:/bin/bash
  bob:developers:docker:no:/bin/bash
  opsadmin:ops:-:yes:/bin/bash

Notes:
  - Real (non-dry-run) execution requires root: run with sudo.
  - Accounts are created LOCKED (no password). Set one manually with
    `sudo passwd <username>` or deploy an SSH public key afterwards.
  - Home directories are created with mode 750 (owner + group only).
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --dry-run) DRY_RUN=1; shift ;;
        --config) [[ $# -ge 2 ]] || die "--config requires a file argument"; CONFIG_FILE="$2"; shift 2 ;;
        --log-file) [[ $# -ge 2 ]] || die "--log-file requires a file argument"; LOG_FILE="$2"; shift 2 ;;
        *) die "Unknown argument: $1 (try --help)" ;;
    esac
done

[[ -f "$CONFIG_FILE" ]] || die "Config file not found: $CONFIG_FILE"

if [[ -n "$LOG_FILE" && "$DRY_RUN" -eq 0 ]]; then
    mkdir -p "$(dirname "$LOG_FILE")"
    touch "$LOG_FILE"
fi

# Root check: real changes need root; dry-run is safe for anyone.
if [[ "$DRY_RUN" -eq 0 && "${EUID}" -ne 0 ]]; then
    die "This script must be run as root to create users. Re-run with: sudo $0 --config \"$CONFIG_FILE\"  (or preview first with --dry-run)"
fi
if [[ "$DRY_RUN" -eq 1 ]]; then
    log "INFO" "DRY-RUN mode: no users or groups will be created."
fi

# Detect the admin group used on this distro (sudo on Debian/Ubuntu,
# wheel on RHEL-family). Only consulted when a user is flagged sudo=yes.
ADMIN_GROUP=""
for candidate in sudo wheel; do
    if getent group "$candidate" >/dev/null 2>&1; then
        ADMIN_GROUP="$candidate"
        break
    fi
done

valid_name() {
    # Linux account names: lowercase start, then lowercase/digits/_/-
    [[ "$1" =~ ^[a-z_][a-z0-9_-]*$ ]]
}

run() {
    # Print a command, and execute it unless in dry-run mode.
    log "INFO" "+ $*"
    if [[ "$DRY_RUN" -eq 0 ]]; then
        "$@"
    fi
}

ensure_group() {
    local group="$1"
    if getent group "$group" >/dev/null 2>&1; then
        log "INFO" "Group already exists, skipping: $group"
    else
        run groupadd "$group"
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log "INFO" "Group would be created (dry-run): $group"
        else
            log "INFO" "Group created: $group"
        fi
    fi
}

created=0
skipped=0
line_no=0

while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line_no=$((line_no + 1))
    # Trim surrounding whitespace; skip blanks and comments.
    line="${raw_line#"${raw_line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue

    IFS=':' read -r username primary_group supp_groups sudo_flag shell_path extra <<< "$line"
    if [[ -n "${extra:-}" || -z "${username:-}" || -z "${primary_group:-}" \
          || -z "${supp_groups:-}" || -z "${sudo_flag:-}" || -z "${shell_path:-}" ]]; then
        die "Invalid config line ${line_no}: expected username:primary_group:supplementary_groups:sudo:shell — got: $raw_line"
    fi
    valid_name "$username"      || die "Invalid username on line ${line_no}: $username"
    valid_name "$primary_group" || die "Invalid group name on line ${line_no}: $primary_group"
    [[ "$sudo_flag" == "yes" || "$sudo_flag" == "no" ]] \
        || die "sudo field must be 'yes' or 'no' on line ${line_no}: $raw_line"
    [[ "$shell_path" == /* ]] || die "Shell must be an absolute path on line ${line_no}: $shell_path"
    if [[ ! -x "$shell_path" && "$DRY_RUN" -eq 0 ]]; then
        log "WARN" "Shell $shell_path does not exist/executable on this host (line ${line_no}); useradd may still accept it."
    fi

    # Supplementary groups: "-" means none. Validate each name.
    supp_list=""
    if [[ "$supp_groups" != "-" ]]; then
        IFS=',' read -ra supp_array <<< "$supp_groups"
        for g in "${supp_array[@]}"; do
            valid_name "$g" || die "Invalid supplementary group '$g' on line ${line_no}"
        done
        supp_list="$supp_groups"
    fi

    # Sudo is opt-in per user, never the default.
    if [[ "$sudo_flag" == "yes" ]]; then
        if [[ -z "$ADMIN_GROUP" ]]; then
            die "User $username is flagged sudo=yes but neither 'sudo' nor 'wheel' group exists on this host."
        fi
        if [[ -n "$supp_list" ]]; then
            supp_list="${supp_list},${ADMIN_GROUP}"
        else
            supp_list="$ADMIN_GROUP"
        fi
        log "WARN" "User $username will be added to admin group '$ADMIN_GROUP' (sudo=yes in config)."
    fi

    ensure_group "$primary_group"
    if [[ -n "$supp_list" ]]; then
        IFS=',' read -ra all_supp <<< "$supp_list"
        for g in "${all_supp[@]}"; do
            # Never auto-create the admin group; it must already exist.
            if [[ "$g" != "$ADMIN_GROUP" ]]; then
                ensure_group "$g"
            fi
        done
    fi

    if id -u "$username" >/dev/null 2>&1; then
        log "INFO" "User already exists, skipping (idempotent): $username"
        skipped=$((skipped + 1))
        continue
    fi

    home_dir="/home/${username}"
    useradd_args=(-m -d "$home_dir" -s "$shell_path" -g "$primary_group")
    if [[ -n "$supp_list" ]]; then
        useradd_args+=(-G "$supp_list")
    fi
    # No -p flag: useradd creates the account with a locked password.
    run useradd "${useradd_args[@]}" "$username"

    if [[ "$DRY_RUN" -eq 0 ]]; then
        # Belt and braces: explicitly lock the account until an admin
        # sets a password or installs an SSH key.
        run usermod -L "$username"
        run chown "${username}:${primary_group}" "$home_dir"
        run chmod 750 "$home_dir"
    else
        log "INFO" "+ usermod -L $username   # lock account (no password set)"
        log "INFO" "+ chown ${username}:${primary_group} $home_dir"
        log "INFO" "+ chmod 750 $home_dir"
    fi

    log "INFO" "User ${username} ready (locked, home 750). Set a password manually: sudo passwd $username"
    created=$((created + 1))
done < "$CONFIG_FILE"

log "INFO" "Done. Created: ${created}, skipped (already existed): ${skipped}, dry-run: ${DRY_RUN}"
