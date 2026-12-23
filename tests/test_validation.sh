#!/bin/bash
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../src/lib_utils.sh"

echo "🧪 Testing: File Validation Logic..."

FIXTURE="$TEST_DIR/validation_source.kdbx"

expect_rejected() {
    local description="$1"
    local output

    if output=$(verify_file_type "$FIXTURE"); then
        echo "❌ Failed: Accepted $description!"
        exit 1
    elif [[ "$output" != *"Validation Error"* ]]; then
        echo "❌ Failed: No clear message for $description, got: $output"
        exit 1
    fi
    echo "✅ Passed: Correctly rejected $description."
}

# Test: KeePass 2 signature followed by arbitrary data
{ printf '\x03\xd9\xa2\x9a\x67\xfb\x4b\xb5'; head -c 248 /dev/urandom; } > "$FIXTURE"
if verify_file_type "$FIXTURE"; then
    echo "✅ Passed: Accepted a file with the KeePass 2 signature."
else
    echo "❌ Failed: Rejected a file with the KeePass 2 signature!"
    exit 1
fi

# Test: unreadable file, even with a valid signature (root can read anything)
if [[ "$EUID" -ne 0 ]]; then
    chmod 000 "$FIXTURE"
    expect_rejected "an unreadable file"
    chmod 600 "$FIXTURE"
fi

# Test: random bytes (leading zero byte, so they can never match by chance)
{ printf '\x00'; head -c 255 /dev/urandom; } > "$FIXTURE"
expect_rejected "random bytes"

# Test: KeePass 1 (.kdb) signature, which differs only from the fifth byte on
{ printf '\x03\xd9\xa2\x9a\x65\xfb\x4b\xb5'; head -c 248 /dev/urandom; } > "$FIXTURE"
expect_rejected "a KeePass 1 database"

echo "plain text" > "$FIXTURE"
expect_rejected "plain text"

: > "$FIXTURE"
expect_rejected "an empty file"

printf '\x03\xd9\xa2\x9a\x67\xfb\x4b' > "$FIXTURE"
expect_rejected "a truncated signature"

rm -f "$FIXTURE"
expect_rejected "a missing file"
