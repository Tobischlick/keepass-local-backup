#!/bin/bash
# shellcheck disable=SC2153

# --- Library Functions ---

# ID of the last desktop notification sent by this run (see send_notification)
NOTIFICATION_ID=""

# First 8 bytes of every KeePass 2 database, as hex
KDBX_SIGNATURE="03d9a29a67fb4bb5"

# Must not end in .kdbx, or unfinished copies would count as backups
TEMP_PREFIX=".keepass-backup.tmp."

# Replaces this run's previous notification instead of queueing a new one:
# desktops like GNOME ignore -t and keep a banner on screen while the user is
# idle, which would hold back every later message (e.g. right after login).
send_notification() {
    local new_id

    command -v notify-send &>/dev/null || return 0

    if new_id=$(notify-send -p ${NOTIFICATION_ID:+-r "$NOTIFICATION_ID"} "$@" 2>/dev/null); then
        NOTIFICATION_ID="$new_id"
    else
        # Older notify-send versions support neither -p nor -r
        notify-send "$@"
    fi
}

log_message() {
    local type="$1"
    local title="$2"
    local message="$3"
    local urgency="normal"
    local icon="info"

    echo "$message"
    if [[ "$type" == "error" ]]; then
        urgency="critical"
        icon="dialog-error"
    elif [[ "$type" == "success" ]]; then
        icon="security-high"
    fi

    send_notification "$title" "$message" -u "$urgency" -i "$icon" -t 5000

    if [[ -n "$LOG_FILE" ]]; then
        echo "$(date +"%Y-%m-%d %H:%M:%S") [$type] $message" >> "$LOG_FILE"
    fi
}

validate_config() {
    if [[ -z "$SOURCE_DB" ]]; then
        log_message "error" "KeePass Backup" "❌ Error: SOURCE_DB is not set in .env!"
        return 1
    fi

    if [[ -z "$BACKUP_DIR" ]]; then
        log_message "error" "KeePass Backup" "❌ Error: BACKUP_DIR is not set in .env!"
        return 1
    fi

    if [[ ! "$RETENTION_DAYS" =~ ^[0-9]+$ ]]; then
        log_message "error" "KeePass Backup" "❌ Error: RETENTION_DAYS must be a whole number (got '$RETENTION_DAYS')!"
        return 1
    fi

    if [[ -n "$SLEEP_DELAY" && ! "$SLEEP_DELAY" =~ ^[0-9]+$ ]]; then
        log_message "error" "KeePass Backup" "❌ Error: SLEEP_DELAY must be a whole number (got '$SLEEP_DELAY')!"
        return 1
    fi

    # Capped at 9 significant digits so Bash arithmetic cannot overflow
    if [[ -n "$MIN_BACKUPS" && ! "$MIN_BACKUPS" =~ ^0*[0-9]{1,9}$ ]]; then
        log_message "error" "KeePass Backup" "❌ Error: MIN_BACKUPS must be a whole number (got '$MIN_BACKUPS')!"
        return 1
    fi

    return 0
}

load_config() {
    local root_dir
    root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

    if [[ ! -f "$root_dir/.env" ]]; then
        log_message "error" "KeePass Backup" "❌ Error: .env file not found at $root_dir/.env!"
        return 1
    fi

    set -a
    # shellcheck source=/dev/null
    source "$root_dir/.env"
    set +a
    echo "✔ Found .env file at $root_dir/.env"
    echo "------------------------------------------------"
    echo "  Properties Loaded:"
    echo "  SOURCE_DB:    $SOURCE_DB"
    echo "  BACKUP_DIR:   $BACKUP_DIR"
    echo "  RETENTION:    $RETENTION_DAYS days"
    echo "  MIN BACKUPS:  ${MIN_BACKUPS:-5}"
    echo "  STARTUP WAIT: ${SLEEP_DELAY:-30} seconds"
    echo "  LOG FILE:     ${LOG_FILE:-Disabled}"
    echo "------------------------------------------------"

    validate_config
}

handle_wait() {
    if [[ "$1" == "--now" ]] || [[ "$1" == "-n" ]]; then
        echo "🚀 Skipping wait (Manual Mode)..."
    else
        local timeout=${SLEEP_DELAY:-30}
        local elapsed=0

        log_message "info" "KeePass Backup" "⏳ Initialization: Waiting up to ${timeout}s for mount..."
        echo "⏳ Waiting for system to settle..."

        while [[ "$elapsed" -lt "$timeout" ]] && [[ ! -f "$SOURCE_DB" ]]; do
            printf "\r   [ %02ds elapsed / %02ds max ]           " "$elapsed" "$timeout"
            sleep 1
            ((elapsed++))
        done

        if [[ -f "$SOURCE_DB" ]]; then
            printf "\r✅ Environment Ready! (%ds)          \n" "$elapsed"
        else
            printf "\r⚠️  Timed out after %ds waiting for mount!\n" "$timeout"
        fi
    fi
}

verify_file_type() {
    local file_path="$1"
    local signature

    if ! signature=$(od -An -tx1 -N8 "$file_path" 2>/dev/null); then
        echo "⚠️  Validation Error: File cannot be read."
        return 1
    fi

    if [[ "${signature//[[:space:]]/}" == "$KDBX_SIGNATURE" ]]; then
        echo "🔒 File type verified (KeePass 2 signature)."
        return 0
    else
        echo "⚠️  Validation Error: File has no KeePass 2 (.kdbx) signature, not a KeePass database."
        return 1
    fi
}

verify_checksum() {
    local source_file="$1"
    local backup_file="$2"
    local source_hash="$3"
    echo "🔍 Verifying integrity (SHA-256)..."

    local backup_hash

    if [[ -z "$source_hash" ]]; then
        source_hash=$(sha256sum "$source_file" | awk '{print $1}')
    fi
    backup_hash=$(sha256sum "$backup_file" | awk '{print $1}')

    if [[ -n "$backup_hash" && "$source_hash" == "$backup_hash" ]]; then
        echo "🛡️  Integrity Check: MATCHED"
        return 0
    else
        echo "🚨 Integrity Check: FAILED"
        return 1
    fi
}

build_backup_basename() {
    local source_file="$1"
    local filename
    filename=$(basename "$source_file")
    echo "${filename%.*}"
}

cleanup_stale_temp_files() {
    local backup_dir="$1"

    # Trailing slash: find doesn't descend into a symlinked directory without it
    find "$backup_dir/" -maxdepth 1 -name "${TEMP_PREFIX}????????" -type f -delete
}

cleanup_old_backups() {
    local backup_dir="$1"
    local source_file="$2"
    local retention_days="$3"
    local min_backups="${4:-5}"
    local dry_run="$5"

    # Injected variables skip validate_config, so never delete on a bad value
    if [[ ! "$min_backups" =~ ^0*[0-9]{1,9}$ ]]; then
        echo "⚠️  Cleanup skipped: MIN_BACKUPS must be a whole number (got '$min_backups')."
        return 1
    fi
    min_backups=$((10#$min_backups))

    # A real run would have added one backup by now, which counts as kept
    if [[ "$dry_run" == true && "$min_backups" -gt 0 ]]; then
        ((min_backups--))
    fi

    local prefix
    prefix="$(build_backup_basename "$source_file")_backup_"

    # Globs expand in name order, so this array runs from oldest to newest
    local backups=()
    local file
    for file in "$backup_dir/$prefix"*.kdbx; do
        if [[ -f "$file" && ! -L "$file" ]] &&
            [[ "${file#"$backup_dir/$prefix"}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}:[0-9]{2}:[0-9]{2}\.kdbx$ ]]; then
            backups+=("$file")
        fi
    done

    local stale=()
    local i
    for ((i = 0; i < ${#backups[@]} - min_backups; i++)); do
        if [[ -n "$(find "${backups[i]}" -maxdepth 0 -mtime +"$retention_days")" ]]; then
            stale+=("${backups[i]}")
        fi
    done

    if [[ "$dry_run" == true ]]; then
        echo "🧹 [Dry Run] Would delete ${#stale[@]} backup(s) older than $retention_days days."
    else
        echo "🧹 Deleting ${#stale[@]} backup(s) older than $retention_days days."
    fi

    local result=0
    for file in "${stale[@]}"; do
        echo "   🗑️  ${file##*/}"
        if [[ "$dry_run" != true ]] && ! rm -f "$file"; then
            echo "⚠️  Could not delete: ${file##*/}"
            result=1
        fi
    done

    return "$result"
}

check_daily_duplicate() {
    local source_file="$1"
    local backup_dir="$2"
    local source_hash="$3"

    local today
    today=$(date +"%Y-%m-%d")

    local file_base
    file_base=$(build_backup_basename "$source_file")

    local existing_backups
    existing_backups=$(find "$backup_dir" -name "${file_base}_backup_${today}_*.kdbx" -type f 2>/dev/null)

    if [[ -n "$existing_backups" ]]; then
        echo "🔍 Found existing backup(s) for today. Checking if file changed..."

        if [[ -z "$source_hash" ]]; then
            source_hash=$(sha256sum "$source_file" | awk '{print $1}')
        fi

        local existing_backup
        local backup_hash
        while IFS= read -r existing_backup; do
            backup_hash=$(sha256sum "$existing_backup" | awk '{print $1}')
            if [[ "$source_hash" == "$backup_hash" ]]; then
                return 0 # Exact duplicate found among today's backups! (True)
            fi
        done <<< "$existing_backups"

        echo "🔄 Changes detected in the database since last daily backup. Creating a new snapshot..."
    fi

    return 1 # Safe to make a new backup
}