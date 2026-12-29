#!/bin/sh
#
# Integration tests for scripts/cp-ds against temporary z/OS datasets.
# Requires z/OS base /bin/cp and ZOAU dtouch/dls/drm.
#
# Creates and cleans up temporary datasets under <USER>.RPMDSW.*
# Test files are created under the repository root (not /tmp).

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
WRAPPER="$ROOT/scripts/cp-ds"
WORK="$ROOT/.test-cp-ds.$$"

if [ -d /usr/lpp/IBM/zoau/v1r3/bin ]; then
    PATH="/usr/lpp/IBM/zoau/v1r3/bin:$PATH"
fi
if [ -d /usr/lpp/IBM/zoau/v1r3/lib ]; then
    LIBPATH="/usr/lpp/IBM/zoau/v1r3/lib:${LIBPATH:-}"
fi
export PATH LIBPATH

for cmd in dtouch dls drm /bin/cp chtag; do
    command -v "${cmd##*/}" >/dev/null 2>&1 || {
        printf 'SKIP: required command not found: %s\n' "$cmd" >&2
        exit 77
    }
done

HLQ=$(id -un 2>/dev/null | tr '[:lower:]' '[:upper:]' | tr -cd 'A-Z0-9@#$' | cut -c1-8)
[ -n "$HLQ" ] || HLQ=SACHINT
PREFIX="$HLQ.RPMDSW"
PDS="$PREFIX.PDS"
PDSE="$PREFIX.PDSE"
LOAD="$PREFIX.LOAD"
PSFB="$PREFIX.PSFB"
PSU="$PREFIX.PSU"

PASS=0
FAIL=0

cleanup() {
    rm -rf "$WORK"
    drm -f "$PDS" "$PDSE" "$LOAD" "$PSFB" "$PSU" >/dev/null 2>&1 || true
}
trap cleanup EXIT HUP INT TERM

pass() {
    PASS=$((PASS + 1))
    printf 'PASS: %s\n' "$1"
}

fail() {
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n' "$1" >&2
}

assert_ok() {
    label=$1
    shift
    if "$@" >/dev/null 2>&1; then
        pass "$label"
    else
        fail "$label"
    fi
}

assert_fail() {
    label=$1
    shift
    if "$@" >/dev/null 2>&1; then
        fail "$label (unexpected success)"
    else
        pass "$label"
    fi
}

assert_same_file() {
    label=$1
    if cmp -s "$2" "$3"; then
        pass "$label"
    else
        fail "$label (files differ)"
    fi
}

assert_file_exists() {
    label=$1
    if [ -f "$2" ]; then
        pass "$label"
    else
        fail "$label (missing file: $2)"
    fi
}

assert_file_missing() {
    label=$1
    if [ ! -e "$2" ]; then
        pass "$label"
    else
        fail "$label (file unexpectedly exists: $2)"
    fi
}

assert_file_mode() {
    label=$1
    want=$2
    file=$3
    got=$(ls -ld "$file" 2>/dev/null | awk '{print $1}')
    case "$got" in
        "$want"*) pass "$label" ;;
        *) fail "$label (want mode starting $want, got $got)" ;;
    esac
}

assert_tag_contains() {
    label=$1
    want=$2
    file=$3
    got=$(chtag -p "$file" 2>/dev/null || true)
    case "$got" in
        *"$want"*) pass "$label" ;;
        *) fail "$label (tag '$got' does not contain '$want')" ;;
    esac
}

assert_no_tmp_left() {
    label=$1
    dir=$2
    if find "$dir" -name '*.cpds.*' -print 2>/dev/null | grep -q .; then
        fail "$label (temporary file left behind)"
    else
        pass "$label"
    fi
}

make_files() {
    mkdir -p "$WORK/in" "$WORK/out"
    python3 - "$WORK/in" <<'PY'
import sys
from pathlib import Path
root = Path(sys.argv[1])
(root / 'bin_in').write_bytes(bytes(range(256)) * 4)
(root / 'fb80_in').write_bytes((b'A' * 79 + b'\n') + (b'B' * 79 + b'\n'))
(root / 'short_in').write_bytes(b'SHORT-DATA')
(root / 'empty_in').write_bytes(b'')
(root / 'text_ascii_in').write_bytes(b'HELLO LINE1\nLINE2\nLINE3\n')
PY
}

setup_datasets() {
    drm -f "$PDS" "$PDSE" "$LOAD" "$PSFB" "$PSU" >/dev/null 2>&1 || true
    dtouch -t PDS -r FB -l 80 -B 800 -b 5 -s 5TRK "$PDS" >/dev/null
    dtouch -t PDSE -r FB -l 80 -B 800 -s 5TRK "$PDSE" >/dev/null
    dtouch -t PDS -r U -l 0 -B 4096 -b 5 -s 5TRK "$LOAD" >/dev/null
    dtouch -t SEQ -r FB -l 80 -B 800 -s 5TRK "$PSFB" >/dev/null
    dtouch -t SEQ -r U -l 0 -B 4096 -s 5TRK "$PSU" >/dev/null

    # Populate dataset members/sequential datasets with exact known bytes.
    /bin/cp -B "$WORK/in/fb80_in" "//'$PDS(MEMFB)'" >/dev/null
    /bin/cp -B "$WORK/in/short_in" "//'$PDS(MEMSHORT)'" >/dev/null
    /bin/cp -B "$WORK/in/empty_in" "//'$PDS(MEMPTY)'" >/dev/null
    /bin/cp -B "$WORK/in/bin_in" "//'$LOAD(MEMBIN)'" >/dev/null
    /bin/cp -B "$WORK/in/fb80_in" "//'$PDS(M\$1)'" >/dev/null
    /bin/cp -B "$WORK/in/fb80_in" "//'$PDSE(MEMPDSE)'" >/dev/null
    /bin/cp -B "$WORK/in/fb80_in" "//'$PSFB'" >/dev/null
    /bin/cp -B "$WORK/in/bin_in" "//'$PSU'" >/dev/null
}

echo "== cp-ds integration tests =="
echo "workdir: $WORK"
echo "datasets: $PREFIX.*"

rm -rf "$WORK"
make_files
setup_datasets

# Wrapper is executable
assert_ok "wrapper is executable" test -x "$WRAPPER"
assert_ok "help succeeds" "$WRAPPER" --help

# Basic binary copies preserve exact bytes
assert_ok "FB80 PDS member binary copy" \
    "$WRAPPER" --format binary "//'$PDS(MEMFB)'" "$WORK/out/memfb"
assert_same_file "FB80 member bytes exact" "$WORK/in/fb80_in" "$WORK/out/memfb"
assert_file_mode "default destination mode 0644" "-rw-r--r--" "$WORK/out/memfb"
assert_tag_contains "default copy is untagged" "untagged" "$WORK/out/memfb"

assert_ok "U-format PDS member binary copy" \
    "$WRAPPER" "//'$LOAD(MEMBIN)'" "$WORK/out/membin"
assert_same_file "binary load member bytes exact" "$WORK/in/bin_in" "$WORK/out/membin"

assert_ok "PDSE member binary copy" \
    "$WRAPPER" --format=binary "//'$PDSE(MEMPDSE)'" "$WORK/out/mempdse"
assert_same_file "PDSE member bytes exact" "$WORK/in/fb80_in" "$WORK/out/mempdse"

assert_ok "Sequential FB80 dataset copy" \
    "$WRAPPER" --format binary "//'$PSFB'" "$WORK/out/psfb"
assert_same_file "sequential FB80 bytes exact" "$WORK/in/fb80_in" "$WORK/out/psfb"

assert_ok "Sequential U dataset copy" \
    "$WRAPPER" --format binary "//'$PSU'" "$WORK/out/psu"
assert_same_file "sequential U bytes exact" "$WORK/in/bin_in" "$WORK/out/psu"

assert_ok "special-char member name copy" \
    "$WRAPPER" --format binary "//'$PDS(M\$1)'" "$WORK/out/memdollar"
assert_same_file "special-char member bytes exact" "$WORK/in/fb80_in" "$WORK/out/memdollar"

assert_ok "empty member copy" \
    "$WRAPPER" --format binary "//'$PDS(MEMPTY)'" "$WORK/out/mempty"
if [ -f "$WORK/out/mempty" ] && [ ! -s "$WORK/out/mempty" ]; then
    pass "empty member produces zero-byte file"
else
    fail "empty member produces zero-byte file"
fi

# Exact behavior of format flags matches direct /bin/cp behavior
assert_ok "auto-format copy" \
    "$WRAPPER" --format auto "//'$LOAD(MEMBIN)'" "$WORK/out/auto_wrapper"
/bin/cp -U "//'$LOAD(MEMBIN)'" "$WORK/out/auto_direct" >/dev/null 2>&1
assert_same_file "auto format matches direct cp" "$WORK/out/auto_direct" "$WORK/out/auto_wrapper"

assert_ok "text-format copy" \
    "$WRAPPER" --format text "//'$PDS(MEMFB)'" "$WORK/out/text_wrapper"
/bin/cp -U -T "//'$PDS(MEMFB)'" "$WORK/out/text_direct" >/dev/null 2>&1
assert_same_file "text format matches direct cp -T" "$WORK/out/text_direct" "$WORK/out/text_wrapper"

assert_ok "record-format copy" \
    "$WRAPPER" --format record "//'$PDS(MEMFB)'" "$WORK/out/rec_wrapper"
/bin/cp -U -F rec "//'$PDS(MEMFB)'" "$WORK/out/rec_direct" >/dev/null 2>&1
assert_same_file "record format matches direct cp -F rec" "$WORK/out/rec_direct" "$WORK/out/rec_wrapper"

# Mode and tagging options
assert_ok "custom mode 0755" \
    "$WRAPPER" --mode 0755 --format binary "//'$PDS(MEMFB)'" "$WORK/out/mode755"
assert_file_mode "custom destination mode 0755" "-rwxr-xr-x" "$WORK/out/mode755"

assert_ok "binary tag option" \
    "$WRAPPER" --tag binary --format binary "//'$PDS(MEMFB)'" "$WORK/out/tagbin"
assert_tag_contains "binary tag applied" "binary" "$WORK/out/tagbin"

assert_ok "text tag option with CCSID" \
    "$WRAPPER" --tag text --ccsid 1047 --format binary "//'$PDS(MEMFB)'" "$WORK/out/tagtext"
assert_tag_contains "text tag CCSID applied" "IBM-1047" "$WORK/out/tagtext"
assert_tag_contains "text tag flag on" "T=on" "$WORK/out/tagtext"

# Overwrite existing destination atomically
printf 'OLD-CONTENT\n' > "$WORK/out/overwrite"
assert_ok "overwrite existing destination" \
    "$WRAPPER" --format binary "//'$PDS(MEMFB)'" "$WORK/out/overwrite"
assert_same_file "overwrite has new bytes" "$WORK/in/fb80_in" "$WORK/out/overwrite"
assert_no_tmp_left "no temp file after overwrite" "$WORK/out"

# Failed copy must not modify existing destination or leave temp file
printf 'KEEP-ME\n' > "$WORK/out/keep_on_fail"
assert_fail "missing member fails" \
    "$WRAPPER" --format binary "//'$PDS(NOPEMEM)'" "$WORK/out/missing"
assert_file_missing "missing member creates no destination" "$WORK/out/missing"
assert_fail "missing dataset fails" \
    "$WRAPPER" --format binary "//'$PREFIX.NOPE'" "$WORK/out/missing2"
assert_file_missing "missing dataset creates no destination" "$WORK/out/missing2"
assert_fail "failed copy preserves existing destination" \
    "$WRAPPER" --format binary "//'$PDS(NOPEMEM)'" "$WORK/out/keep_on_fail"
if [ "$(cat "$WORK/out/keep_on_fail")" = "KEEP-ME" ]; then
    pass "existing destination content retained on failure"
else
    fail "existing destination content retained on failure"
fi
assert_no_tmp_left "no temp file after failure" "$WORK/out"

# Input validation and edge cases
mkdir -p "$WORK/out/adir"
assert_fail "reject dataset source without //" \
    "$WRAPPER" /etc/hosts "$WORK/out/badsrc"
assert_fail "reject dataset destination" \
    "$WRAPPER" "//'$PDS(MEMFB)'" "//'$PREFIX.DEST'"
assert_fail "reject directory destination" \
    "$WRAPPER" "//'$PDS(MEMFB)'" "$WORK/out/adir"
assert_fail "reject destination ending slash" \
    "$WRAPPER" "//'$PDS(MEMFB)'" "$WORK/out/dest/"
assert_fail "reject missing destination parent" \
    "$WRAPPER" "//'$PDS(MEMFB)'" "$WORK/out/no/such/dir/file"
assert_fail "reject unknown option" \
    "$WRAPPER" --bogus "//'$PDS(MEMFB)'" "$WORK/out/x"
assert_fail "reject invalid format" \
    "$WRAPPER" --format nope "//'$PDS(MEMFB)'" "$WORK/out/x"
assert_fail "reject invalid mode" \
    "$WRAPPER" --mode 999 "//'$PDS(MEMFB)'" "$WORK/out/x"
assert_fail "reject invalid tag" \
    "$WRAPPER" --tag mixed "//'$PDS(MEMFB)'" "$WORK/out/x"
assert_fail "reject ccsid without text tag" \
    "$WRAPPER" --tag binary --ccsid 1047 "//'$PDS(MEMFB)'" "$WORK/out/x"
assert_fail "reject non-numeric ccsid" \
    "$WRAPPER" --tag text --ccsid ABC "//'$PDS(MEMFB)'" "$WORK/out/x"
assert_fail "reject too few arguments" "$WRAPPER" "//'$PDS(MEMFB)'"
assert_fail "reject too many arguments" "$WRAPPER" "//'$PDS(MEMFB)'" "$WORK/out/x" extra
assert_fail "reject PDS without member to file destination" \
    "$WRAPPER" --format binary "//'$PDS'" "$WORK/out/pdsroot"
assert_fail "reject directory as source with explicit file dest" \
    "$WRAPPER" --format binary "//'$PDS'" "$WORK/out/adir/file"

# Option terminator and path with leading dash after --
assert_ok "-- option terminator works" \
    "$WRAPPER" --format binary -- "//'$PDS(MEMFB)'" "$WORK/out/dash_ok"
assert_same_file "dest after -- exact" "$WORK/in/fb80_in" "$WORK/out/dash_ok"

# cp/ch fail cleanup check
assert_no_tmp_left "no temp files left globally" "$WORK/out"

echo
echo "SUMMARY: pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
