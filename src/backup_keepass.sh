#!/bin/bash

# 1. Setup paths and load library
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$SRC_DIR/lib_utils.sh"

# 2. Parse arguments (Supports flags: -n/--now, -f/--force, -d/--dry-run)
FORCE_BACKUP=false
DRY_RUN=false
NOW_FLAG=""

while [[ "$#" -gt 0 ]]; do
    case $1 in
        -n|--now)     NOW_FLAG="--now" ;;
        -f|--force)   FORCE_BACKUP=true ;;
        -d|--dry-run) DRY_RUN=true ;;
        *) echo "❌ Error: Unknown parameter: $1"; exit 1 ;;
    esac
    shift
done

# 3. Load Config (Only if variables are not already injected by integration tests)
if [[ -z "$SOURCE_DB" || -z "$BACKUP_DIR" ]]; then
    if ! load_config; then
        exit 1
    fi
fi

# 4. Handle Timing
handle_wait "$NOW_FLAG"

# 5. Verify Directory
if ! mkdir -p "$BACKUP_DIR"; then
    log_message "error" "KeePass Backup" "❌ Error: Backup directory inaccessible!"
    exit 1
fi

# 5b. Acquire lock to prevent concurrent runs from racing
LOCK_FILE="$BACKUP_DIR/.backup.lock"
exec 200>"$LOCK_FILE"
if ! flock -n 200; then
    log_message "success" "KeePass Backup" "✅ Skip: A backup is already running for this destination."
    exit 0
fi

# 5c. Remove unfinished copies left behind by a killed run
if [[ "$DRY_RUN" == false ]]; then
    cleanup_stale_temp_files "$BACKUP_DIR"
fi

# 6. Execute Workflow
if [[ -f "$SOURCE_DB" ]]; then

    if ! verify_file_type "$SOURCE_DB"; then
        log_message "error" "KeePass Backup" "❌ Error: Source is not a valid KeePass file!"
        exit 1
    fi

    SOURCE_HASH=$(sha256sum "$SOURCE_DB" | awk '{print $1}')

    # Check for duplicate file for today unless --force is used
    if [[ "$FORCE_BACKUP" == false ]]; then
        if check_daily_duplicate "$SOURCE_DB" "$BACKUP_DIR" "$SOURCE_HASH"; then
            log_message "success" "KeePass Backup" "✅ Skip: A matching backup already exists for today."
            echo "💡 Tip: Use -f or --force if you want to overwrite or create a secondary copy."
            exit 0
        fi
    fi

    # Fix the timestamp formatting to include seconds properly (Fixes v2.2.0 tracking)
    TIMESTAMP=$(date +"%Y-%m-%d_%H:%M:%S")
    FILENAME=$(basename "$SOURCE_DB")

    BASE_NAME=$(build_backup_basename "$SOURCE_DB")
    DESTINATION="$BACKUP_DIR/${BASE_NAME}_backup_$TIMESTAMP.kdbx"

    TEMP_FILE=""
    trap 'rm -f "$TEMP_FILE"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ "$DRY_RUN" == true ]]; then
        cleanup_old_backups "$BACKUP_DIR" "$SOURCE_DB" "$RETENTION_DAYS" "$MIN_BACKUPS" "$DRY_RUN"
        log_message "success" "KeePass Backup" "✅ [Dry Run] Would back up: $FILENAME"
        echo "📂 Would save to: $DESTINATION"
    # mktemp creates the file with mode 600, and cp keeps the mode of an existing file
    elif TEMP_FILE=$(mktemp "$BACKUP_DIR/${TEMP_PREFIX}XXXXXXXX") && cp "$SOURCE_DB" "$TEMP_FILE"; then
        if verify_checksum "$SOURCE_DB" "$TEMP_FILE" "$SOURCE_HASH"; then
            if ! mv -fT "$TEMP_FILE" "$DESTINATION"; then
                log_message "error" "KeePass Backup" "❌ Error: Could not rename the finished backup!"
                exit 1
            fi
            cleanup_old_backups "$BACKUP_DIR" "$SOURCE_DB" "$RETENTION_DAYS" "$MIN_BACKUPS"
            log_message "success" "KeePass Backup" "✅ Backup successful: $FILENAME"
            echo "📂 Saved to: $DESTINATION"
        else
            log_message "error" "KeePass Backup" "❌ Error: Integrity check failed!"
            exit 1
        fi
    else
        log_message "error" "KeePass Backup" "❌ Error: File copy failed!"
        exit 1
    fi
else
    log_message "error" "KeePass Backup" "❌ Error: Source database not found!"
    exit 1
fi