#!/bin/bash
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../src/lib_utils.sh"

echo "🧪 Testing: Backup Cleanup..."

FIXTURE_ROOT="$TEST_DIR/cleanup_fixture"
FIXTURE_BACKUP_DIR="$FIXTURE_ROOT/backups"
FIXTURE_SRC="$FIXTURE_ROOT/vault.kdbx"

unset MIN_BACKUPS

reset_fixture() {
    rm -rf "$FIXTURE_ROOT"
    mkdir -p "$FIXTURE_BACKUP_DIR/sub"
}

# Creates a file in BACKUP_DIR ($1 = name, $2 = age in days)
seed() {
    echo "old data" > "$FIXTURE_BACKUP_DIR/$1"
    touch -d "$2 days ago" "$FIXTURE_BACKUP_DIR/$1"
}

# Seeds $2 backups of database $1, all 365 days old, numbered by second
seed_old_backups() {
    local i
    for ((i = 1; i <= $2; i++)); do
        seed "$1_backup_2000-01-01_00:00:0$i.kdbx" 365
    done
}

list_backups() {
    (cd "$FIXTURE_BACKUP_DIR" && find . -name "*.kdbx" | sort)
}

pass() {
    echo "✅ Passed: $1"
}

fail() {
    echo "❌ Failed: $1"
    list_backups
    rm -rf "$FIXTURE_ROOT"
    exit 1
}

# Test: only this database's own backups are deleted
reset_fixture
SURVIVORS=(
    "other.kdbx"
    "sub/vault_backup_2000-01-01_00:00:01.kdbx"
    "work_backup_2000-01-01_00:00:01.kdbx"
    "my_vault_backup_2000-01-01_00:00:01.kdbx"
    "vault_backup_notes.kdbx"
    "vault_backup_2000-01-01_00:00:01_copy.kdbx"
    "vault_backup_2000-01-01_00:00:01_backup_2000-01-01_00:00:01.kdbx"
)
for name in "${SURVIVORS[@]}"; do
    seed "$name" 365
done
seed_old_backups "vault" 1
cleanup_old_backups "$FIXTURE_BACKUP_DIR" "$FIXTURE_SRC" 30 0
for name in "${SURVIVORS[@]}"; do
    [[ -f "$FIXTURE_BACKUP_DIR/$name" ]] || fail "Cleanup deleted a file it should not touch: $name"
done
if [[ ! -f "$FIXTURE_BACKUP_DIR/vault_backup_2000-01-01_00:00:01.kdbx" ]]; then
    pass "Unrelated files, subfolders and other databases' backups survived."
else
    fail "The database's own old backup was not deleted!"
fi

# Test: the minimum is kept when all backups are old (08 must not be read as octal)
reset_fixture
seed_old_backups "vault" 8
if cleanup_old_backups "$FIXTURE_BACKUP_DIR" "$FIXTURE_SRC" 30 08 && [[ "$(list_backups | wc -l)" -eq 8 ]]; then
    pass "All backups kept when there are no more than MIN_BACKUPS."
else
    fail "Cleanup went below MIN_BACKUPS!"
fi

# Test: old backups beyond the minimum are deleted, oldest first by filename.
# The mtimes run the other way round to prove that the filename decides.
reset_fixture
for i in 1 2 3 4 5; do
    seed "vault_backup_2000-01-01_00:00:0$i.kdbx" $((100 + i))
done
cleanup_old_backups "$FIXTURE_BACKUP_DIR" "$FIXTURE_SRC" 30 2
if [[ "$(list_backups)" == $'./vault_backup_2000-01-01_00:00:04.kdbx\n./vault_backup_2000-01-01_00:00:05.kdbx' ]]; then
    pass "Old backups beyond MIN_BACKUPS deleted, newest by filename kept."
else
    fail "Cleanup did not keep exactly the newest 2 backups!"
fi

# Test: recent backups beyond the minimum are kept
reset_fixture
for i in 1 2 3 4 5; do
    seed "vault_backup_2000-01-01_00:00:0$i.kdbx" 3
done
cleanup_old_backups "$FIXTURE_BACKUP_DIR" "$FIXTURE_SRC" 30 2
if [[ "$(list_backups | wc -l)" -eq 5 ]]; then
    pass "Backups within RETENTION_DAYS kept beyond MIN_BACKUPS."
else
    fail "Cleanup deleted backups within RETENTION_DAYS!"
fi

# Test: invalid MIN_BACKUPS never deletes anything
reset_fixture
seed_old_backups "vault" 8
for value in "five" "-1" "2.5" "99999999999999999999"; do
    if cleanup_old_backups "$FIXTURE_BACKUP_DIR" "$FIXTURE_SRC" 30 "$value" || [[ "$(list_backups | wc -l)" -ne 8 ]]; then
        fail "Cleanup accepted invalid MIN_BACKUPS '$value'!"
    fi
done
pass "Cleanup refused invalid MIN_BACKUPS values."

# Test: validate_config checks MIN_BACKUPS but treats it as optional
notify-send() { :; }  # stub: no desktop session in CI
SOURCE_DB="$FIXTURE_SRC" BACKUP_DIR="$FIXTURE_BACKUP_DIR" RETENTION_DAYS=30
for value in "" "0" "08" "5"; do
    MIN_BACKUPS="$value"
    validate_config || fail "validate_config rejected MIN_BACKUPS '$value'!"
done
for value in "five" "-1" "2.5" "99999999999999999999"; do
    MIN_BACKUPS="$value"
    if validate_config; then
        fail "validate_config accepted MIN_BACKUPS '$value'!"
    fi
done
pass "validate_config accepts whole numbers or unset, rejects the rest."
unset -f notify-send
unset SOURCE_DB BACKUP_DIR RETENTION_DAYS MIN_BACKUPS

# Drives the real script: dry run first, then a real run on the same files.
# $1 = database name, $2 = expected deletions, rest = extra env assignments
check_dry_run_matches() {
    local db_name="$1" expected="$2" before announced deleted
    shift 2
    local src="$FIXTURE_ROOT/$db_name.kdbx"
    { printf '\x03\xd9\xa2\x9a\x67\xfb\x4b\xb5'; head -c 248 /dev/urandom; } > "$src"
    before=$(list_backups)

    announced=$(env "$@" SOURCE_DB="$src" BACKUP_DIR="$FIXTURE_BACKUP_DIR" RETENTION_DAYS=30 \
        "$TEST_DIR/../src/backup_keepass.sh" --now --dry-run) || fail "Dry run exited with an error!"
    [[ "$(list_backups)" == "$before" ]] || fail "Dry run changed the backup folder!"
    [[ "$announced" == *"Would delete $expected backup(s)"* ]] || fail "Dry run did not announce $expected deletion(s)!"
    announced=$(sed -n 's/^   🗑️  /.\//p' <<< "$announced")

    env "$@" SOURCE_DB="$src" BACKUP_DIR="$FIXTURE_BACKUP_DIR" RETENTION_DAYS=30 \
        "$TEST_DIR/../src/backup_keepass.sh" --now || fail "Real run exited with an error!"
    deleted=$(comm -23 <(echo "$before") <(list_backups))
    [[ "$announced" == "$deleted" ]] || fail "Dry run announced '$announced', real run deleted '$deleted'!"
}

# Test: default of 5 without MIN_BACKUPS, with the new backup counting
reset_fixture
seed_old_backups "vault" 7
check_dry_run_matches "vault" 3
if [[ "$(list_backups | wc -l)" -eq 5 ]]; then
    pass "MIN_BACKUPS defaults to 5, and dry run matched the real run."
else
    fail "Expected 5 backups with MIN_BACKUPS unset!"
fi

# Test: MIN_BACKUPS=0 means no minimum, in both modes
reset_fixture
seed_old_backups "vault" 3
check_dry_run_matches "vault" 3 MIN_BACKUPS=0
if [[ "$(list_backups | wc -l)" -eq 1 ]]; then
    pass "MIN_BACKUPS=0 keeps only the new backup."
else
    fail "Expected only the new backup with MIN_BACKUPS=0!"
fi

# Test: special characters in the database name match literally
reset_fixture
seed_old_backups "my [db]*.v1" 3
seed_old_backups "my dXX.v1" 3
seed_old_backups "my [db]*Xv1" 3
check_dry_run_matches "my [db]*.v1" 2 MIN_BACKUPS=2
if [[ "$(list_backups | grep -cF "my [db]*.v1_backup_")" -eq 2 && "$(list_backups | wc -l)" -eq 8 ]]; then
    pass "Special characters in the database name match literally."
else
    fail "Special characters in the database name were not matched literally!"
fi

rm -rf "$FIXTURE_ROOT"
