#!/bin/bash
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "🧪 Testing: Atomic Copy & Private Permissions..."

FIXTURE_SRC="$TEST_DIR/atomic_source.kdbx"
FIXTURE_BACKUP_DIR="$TEST_DIR/atomic_backup_dir"
STUB_DIR="$TEST_DIR/atomic_stubs"
STALE_TEMP="$FIXTURE_BACKUP_DIR/.keepass-backup.tmp.AbCd1234"
UNRELATED_FILE="$FIXTURE_BACKUP_DIR/.keepass-backup.tmp.notes.txt"

rm -rf "$FIXTURE_BACKUP_DIR" "$STUB_DIR"
mkdir -p "$FIXTURE_BACKUP_DIR" "$STUB_DIR"

{ printf '\x03\xd9\xa2\x9a\x67\xfb\x4b\xb5'; head -c 248 /dev/urandom; } > "$FIXTURE_SRC"
chmod 644 "$FIXTURE_SRC"
umask 022

run_backup() {
    SOURCE_DB="$FIXTURE_SRC" BACKUP_DIR="$FIXTURE_BACKUP_DIR" RETENTION_DAYS=30 \
        PATH="$STUB_DIR:$PATH" "$TEST_DIR/../src/backup_keepass.sh" --now "$@"
}

# Puts a fake command first in PATH; the script body is read from stdin
write_stub() {
    { echo '#!/bin/bash'; cat; } > "$STUB_DIR/$1"
    chmod +x "$STUB_DIR/$1"
}

count_files() {
    find "$FIXTURE_BACKUP_DIR" -maxdepth 1 -name "$1" -type f | wc -l
}

expect_failed_run() {
    local description="$1"
    local expected_code="$2"

    run_backup
    local exit_code=$?

    if [[ "$exit_code" -ne "$expected_code" ]]; then
        echo "❌ Failed: $description exited with code $exit_code, expected $expected_code!"
        exit 1
    fi
    if [[ "$(count_files '*.kdbx')" -ne 0 || "$(count_files '.keepass-backup.tmp.*')" -ne 0 ]]; then
        echo "❌ Failed: $description left a file behind!"
        ls -A "$FIXTURE_BACKUP_DIR"
        exit 1
    fi
    echo "✅ Passed: $description exited with code $exit_code and left no files behind."
}

# No desktop notifications for the errors provoked below
write_stub notify-send <<< 'exit 0'

# Test: a copy that fails halfway
write_stub cp <<< 'head -c 10 "$1" > "$2"; exit 1'
expect_failed_run "Failed copy" 1

# Test: a copy that reports success but is damaged
write_stub cp <<< 'head -c 10 "$1" > "$2"'
expect_failed_run "Failed checksum" 1

# Test: SIGTERM in the middle of the copy
write_stub cp <<< 'head -c 10 "$1" > "$2"; kill -TERM "$PPID"'
expect_failed_run "Terminated run" 143
rm "$STUB_DIR/cp"

# Test: sha256sum itself fails, so there is no hash to compare
write_stub sha256sum <<< 'exit 1'
expect_failed_run "Failed sha256sum" 1
rm "$STUB_DIR/sha256sum"

# Test: the final rename fails
write_stub mv <<< 'exit 1'
expect_failed_run "Failed rename" 1
rm "$STUB_DIR/mv"

# Test: a dry run keeps a stale temporary file
echo "partial" > "$STALE_TEMP"
echo "not ours" > "$UNRELATED_FILE"
if run_backup --dry-run && [[ -f "$STALE_TEMP" ]]; then
    echo "✅ Passed: Dry run did not delete the stale temporary file."
else
    echo "❌ Failed: Dry run failed or deleted the stale temporary file!"
    exit 1
fi

# Test: a real run removes it, but only files with this tool's exact naming
if run_backup && [[ ! -e "$STALE_TEMP" && -f "$UNRELATED_FILE" ]]; then
    echo "✅ Passed: Real run removed only the stale temporary file."
else
    echo "❌ Failed: Real run failed, kept the stale file or deleted an unrelated one!"
    exit 1
fi
rm "$UNRELATED_FILE"

# Test: exactly one backup and no temporary file after success
if [[ "$(count_files '*.kdbx')" -eq 1 && "$(count_files '.keepass-backup.tmp.*')" -eq 0 ]]; then
    echo "✅ Passed: Successful run left one backup and no temporary file."
else
    echo "❌ Failed: Unexpected files after a successful run!"
    ls -A "$FIXTURE_BACKUP_DIR"
    exit 1
fi

# Test: backup is private although the source is 644 and the umask is 022
BACKUP_MODE=$(stat -c %a "$FIXTURE_BACKUP_DIR"/*.kdbx)
if [[ "$BACKUP_MODE" == "600" ]]; then
    echo "✅ Passed: Backup was created with mode 600."
else
    echo "❌ Failed: Backup has mode $BACKUP_MODE instead of 600!"
    exit 1
fi

rm -f "$FIXTURE_SRC"
rm -rf "$FIXTURE_BACKUP_DIR" "$STUB_DIR"
