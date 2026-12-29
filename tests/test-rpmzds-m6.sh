#!/bin/sh
#
# M6 query/verify/hardening tests:
# - rpm -q --dsn for installed packages and RPM files
# - rpm -V clean dataset verification
# - missing dataset/member, attribute mismatch, corrupt member detection
# - foreign vs shared member reporting
# - helper protocol/error mapping cases
# - no SMP/E command invocation (fake command shims)
#
# Requires built tools and ZOAU dls/mls/drm.

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TOOLS="$ROOT/build/tools"
HELPER="$TOOLS/rpmzds-helper"
RPM="$TOOLS/rpm"
RPMDB="$TOOLS/rpmdb"
RPMBUILD="$TOOLS/rpmbuild"

for tool in "$HELPER" "$RPM" "$RPMDB" "$RPMBUILD"; do
    if [ ! -x "$tool" ]; then
        echo "missing build tool: $tool" >&2
        exit 77
    fi
done

ZOAU=""
if [ -x /usr/lpp/IBM/zoau/v1r3/bin/dls ]; then
    ZOAU=/usr/lpp/IBM/zoau/v1r3/bin
    LIBPATH="$ZOAU/../lib:${LIBPATH:-}"
    export LIBPATH
else
    DLS=$(command -v dls 2>/dev/null || true)
    if [ -n "$DLS" ]; then ZOAU=$(dirname "$DLS"); fi
fi
if [ -z "$ZOAU" ]; then
    echo "ZOAU dls/mls/drm not found" >&2
    exit 77
fi

if [ -z "${RPM_CONFIGDIR:-}" ]; then
    for d in "$HOME"/zopen/usr/local/zopen/rpmconfig/rpmconfig*/lib/rpm; do
        if [ -d "$d" ]; then RPM_CONFIGDIR="$d"; break; fi
    done
    export RPM_CONFIGDIR
fi
if [ -z "${MAGIC:-}" ]; then
    for f in "$HOME"/zopen/usr/local/zopen/file/file/share/misc/magic.mgc; do
        if [ -f "$f" ]; then MAGIC="$f"; break; fi
    done
    export MAGIC
fi
export ZOSLIB_DATASET_SUPPORT=YES

USERQ=$(printf '%s' "${USER:-$(id -un)}" | tr '[:lower:]' '[:upper:]')
NS=M6NS
SRC_DSN="$USERQ.$NS.SRC"
LOAD_DSN="$USERQ.$NS.LOAD"
WORK="$ROOT/.test-rpmzds-m6.$$"
mkdir -p "$WORK" || exit 1

# Fake SMP/E command shims to prove no SMP/E command is invoked.
FAKEBIN="$WORK/fakebin"
SMPE_MARKER="$WORK/smpe-command-invoked"
mkdir -p "$FAKEBIN"
for cmd in GIMSMP gimsmp RECEIVE APPLY ACCEPT RESTORE; do
    cat > "$FAKEBIN/$cmd" <<EOF
#!/bin/sh
echo "\$0 \$*" >> "$SMPE_MARKER"
exit 0
EOF
    chmod +x "$FAKEBIN/$cmd"
done
PATH="$FAKEBIN:$PATH"
export PATH

cleanup() {
    "$ZOAU/drm" "$SRC_DSN" >/dev/null 2>&1 || true
    "$ZOAU/drm" "$LOAD_DSN" >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

mkdb() {
    DB="$WORK/db.$1"
    rm -rf "$DB"; mkdir -p "$DB"
    "$RPMDB" --dbpath "$DB" --initdb >/dev/null 2>&1 || fail "rpmdb init $1"
}

rpm_cmd() {
    "$RPM" --dbpath "$DB" --define "_zds_root $USERQ" --define "_zds_helper $HELPER" "$@"
}

new_top() {
    T="$WORK/top.$1"
    mkdir -p "$T/BUILD" "$T/BUILDROOT" "$T/RPMS" "$T/SOURCES" "$T/SPECS" "$T/SRPMS"
}

build_spec() {
    spec=$1
    "$RPMBUILD" --define "_topdir $T" -bb "$spec" > "$WORK/build.$$.log" 2>&1 ||
        { cat "$WORK/build.$$.log"; fail "rpmbuild failed for $spec"; }
    RPMFILE=$(find "$T/RPMS" -type f | head -1)
    [ -n "$RPMFILE" ] || fail "no RPM produced for $spec"
}

# ---------------------------------------------------------------------------
# Build two packages:
# - rpzm6: owns SRC PDS (text member) and LOAD PDSE (binary member)
# - rpzm6c: shared use of the same SRC PDS, owns OTHER member
# ---------------------------------------------------------------------------
mkdir -p "$WORK/pkg"
printf 'hello m6 text member\nsecond line\n' > "$WORK/pkg/TMEM"
printf 'binary member content XYZ' > "$WORK/pkg/BMEM"
printf 'other package member\n' > "$WORK/pkg/OTHER"
printf 'foreign unowned member\n' > "$WORK/pkg/FOREIGN"

new_top m6
cat > "$T/SOURCES/m6.manifest.json" <<EOF
{"schemaVersion":1,"namespace":"$NS","libraries":[{"role":"SRC"},{"role":"LOAD"}],
 "members":[
  {"library":"SRC","name":"TMEM","payload":"${WORK#/}/pkg/TMEM","encoding":"text"},
  {"library":"LOAD","name":"BMEM","payload":"${WORK#/}/pkg/BMEM","encoding":"binary"}
 ]}
EOF
cat > "$T/SPECS/m6.spec" <<EOF
Name: rpzm6
Version: 1.0
Release: 1
Summary: M6 query verify package
License: MIT
BuildArch: s390x
Source1: m6.manifest.json
%zos_dataset_manifest %{SOURCE1}
%description
M6 query verify package
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK/pkg"
cp "$WORK/pkg/TMEM" "\$RPM_BUILD_ROOT$WORK/pkg/TMEM"
cp "$WORK/pkg/BMEM" "\$RPM_BUILD_ROOT$WORK/pkg/BMEM"
%files
$WORK/pkg/TMEM
$WORK/pkg/BMEM
EOF
build_spec "$T/SPECS/m6.spec"
M6_RPM=$RPMFILE

new_top m6c
cat > "$T/SOURCES/m6c.manifest.json" <<EOF
{"schemaVersion":1,"namespace":"M6C","libraries":[{"role":"SRC","scope":"shared","ownership":"use","dsn":"$SRC_DSN"}],
 "members":[{"library":"SRC","name":"OTHER","payload":"${WORK#/}/pkg/OTHER","encoding":"text"}]}
EOF
cat > "$T/SPECS/m6c.spec" <<EOF
Name: rpzm6c
Version: 1.0
Release: 1
Summary: M6 shared use package
License: MIT
BuildArch: s390x
Source1: m6c.manifest.json
%zos_dataset_manifest %{SOURCE1}
%description
M6 shared use package
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK/pkg"
cp "$WORK/pkg/OTHER" "\$RPM_BUILD_ROOT$WORK/pkg/OTHER"
%files
$WORK/pkg/OTHER
EOF
build_spec "$T/SPECS/m6c.spec"
M6C_RPM=$RPMFILE

"$ZOAU/drm" "$SRC_DSN" >/dev/null 2>&1 || true
"$ZOAU/drm" "$LOAD_DSN" >/dev/null 2>&1 || true
mkdb m6
rpm_cmd -i --ignoresize --nodeps --nosignature "$M6_RPM" > "$WORK/m6.install.log" 2>&1 ||
    { cat "$WORK/m6.install.log"; fail "rpzm6 install failed"; }
rpm_cmd -i --ignoresize --nodeps --nosignature "$M6C_RPM" > "$WORK/m6c.install.log" 2>&1 ||
    { cat "$WORK/m6c.install.log"; fail "rpzm6c install failed"; }

# Add a foreign unowned member to SRC dataset.
FOREIGN_REQ=$(cat <<EOF
{"protocolVersion":1,"action":"apply","operations":[
 {"id":"fw","op":"member.write","dsn":"$SRC_DSN","member":"FOREIGN","payload":"$WORK/pkg/FOREIGN","encoding":"text","precondition":"expectAbsent"}
]}
EOF
)
OUT=$(printf '%s' "$FOREIGN_REQ" | "$HELPER") || fail "foreign member setup failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "foreign member setup status: $OUT"

echo "PASS: setup packages/datasets"

# ---------------------------------------------------------------------------
# 1. Query support: rpm -q --dsn
# ---------------------------------------------------------------------------
QOUT=$(rpm_cmd -q --dsn rpzm6) || fail "rpm -q --dsn rpzm6 failed"
echo "$QOUT" | grep -q "Dataset: $SRC_DSN" || fail "query missing $SRC_DSN: $QOUT"
echo "$QOUT" | grep -q "Dataset: $LOAD_DSN" || fail "query missing $LOAD_DSN: $QOUT"
echo "$QOUT" | grep -q "Member: TMEM" || fail "query missing TMEM: $QOUT"
echo "$QOUT" | grep -q "Member: BMEM" || fail "query missing BMEM: $QOUT"

QPOUT=$("$RPM" --define "_zds_root $USERQ" -qp --dsn "$M6_RPM") ||
    fail "rpm -qp --dsn failed"
echo "$QPOUT" | grep -q "Dataset: $SRC_DSN" || fail "query -p missing $SRC_DSN: $QPOUT"
echo "$QPOUT" | grep -q "Member: BMEM" || fail "query -p missing BMEM: $QPOUT"

echo "PASS: rpm -q --dsn query support"

# ---------------------------------------------------------------------------
# 2. rpm -V clean verification and foreign/shared member reporting
# ---------------------------------------------------------------------------
VOUT=$(rpm_cmd -V --nouser --nogroup rpzm6 2>&1) || fail "clean rpm -V failed: $VOUT"
echo "$VOUT" | grep -q 'missing\|corrupt\|invalid' && fail "clean verify reported issues: $VOUT"
echo "$VOUT" | grep -q "foreign   m $SRC_DSN(FOREIGN)" ||
    fail "verify did not report foreign member: $VOUT"
echo "$VOUT" | grep -q "shared    m $SRC_DSN(OTHER) (owned by rpzm6c)" ||
    fail "verify did not report shared member: $VOUT"

echo "PASS: clean rpm -V and foreign/shared reporting"

# ---------------------------------------------------------------------------
# 3. Corruption / missing / attribute mismatch detection
# ---------------------------------------------------------------------------
# Corrupt binary member.
printf 'CORRUPTED' > "$WORK/pkg/BADBIN"
BAD_REQ=$(cat <<EOF
{"protocolVersion":1,"action":"apply","operations":[
 {"id":"w","op":"member.write","dsn":"$LOAD_DSN","member":"BMEM","payload":"$WORK/pkg/BADBIN","encoding":"binary","precondition":"createOrReplace"}
]}
EOF
)
OUT=$(printf '%s' "$BAD_REQ" | "$HELPER") || fail "corrupt member setup failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "corrupt member setup status: $OUT"
VOUT=$(rpm_cmd -V --nouser --nogroup rpzm6 2>&1)
rc=$?
[ $rc -ne 0 ] || fail "rpm -V did not fail on corrupt member: $VOUT"
echo "$VOUT" | grep -q "corrupt   m $LOAD_DSN(BMEM)" ||
    fail "rpm -V did not report corrupt member: $VOUT"

# Restore binary member, then remove it and test missing member.
RESTORE_REQ=$(cat <<EOF
{"protocolVersion":1,"action":"apply","operations":[
 {"id":"w","op":"member.write","dsn":"$LOAD_DSN","member":"BMEM","payload":"$WORK/pkg/BMEM","encoding":"binary","precondition":"createOrReplace"}
]}
EOF
)
OUT=$(printf '%s' "$RESTORE_REQ" | "$HELPER") || fail "restore member failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "restore member status: $OUT"

RM_REQ=$(cat <<EOF
{"protocolVersion":1,"action":"apply","operations":[
 {"id":"r","op":"member.remove","dsn":"$LOAD_DSN","member":"BMEM","missing":"ignore"}
]}
EOF
)
OUT=$(printf '%s' "$RM_REQ" | "$HELPER") || fail "remove member setup failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "remove member setup status: $OUT"
VOUT=$(rpm_cmd -V --nouser --nogroup rpzm6 2>&1)
rc=$?
[ $rc -ne 0 ] || fail "rpm -V did not fail on missing member: $VOUT"
echo "$VOUT" | grep -q "missing   m $LOAD_DSN(BMEM)" ||
    fail "rpm -V did not report missing member: $VOUT"

# Drop empty dataset -> missing dataset.
DROP_REQ=$(cat <<EOF
{"protocolVersion":1,"action":"apply","operations":[
 {"id":"d","op":"dataset.drop","dsn":"$LOAD_DSN","precondition":"expectEmpty"}
]}
EOF
)
OUT=$(printf '%s' "$DROP_REQ" | "$HELPER") || fail "drop load dataset failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "drop load dataset status: $OUT"
VOUT=$(rpm_cmd -V --nouser --nogroup rpzm6 2>&1)
rc=$?
[ $rc -ne 0 ] || fail "rpm -V did not fail on missing dataset: $VOUT"
echo "$VOUT" | grep -q "missing   d $LOAD_DSN" ||
    fail "rpm -V did not report missing dataset: $VOUT"

# Recreate dataset with wrong attributes -> attribute mismatch.
WRONG_REQ=$(cat <<EOF
{"protocolVersion":1,"action":"apply","operations":[
 {"id":"a","op":"dataset.allocate","dsn":"$LOAD_DSN","dsorg":"PO","dsntype":"PDS","recfm":"FB","lrecl":80,"blksize":800,"directoryBlocks":5,"unit":"TRK","primary":1,"secondary":1,"precondition":"expectAbsent"}
]}
EOF
)
OUT=$(printf '%s' "$WRONG_REQ" | "$HELPER") || fail "wrong-attribute dataset setup failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "wrong-attribute dataset status: $OUT"
VOUT=$(rpm_cmd -V --nouser --nogroup rpzm6 2>&1)
rc=$?
[ $rc -ne 0 ] || fail "rpm -V did not fail on attribute mismatch: $VOUT"
echo "$VOUT" | grep -q "invalid   d $LOAD_DSN" ||
    fail "rpm -V did not report invalid dataset: $VOUT"

echo "PASS: rpm -V detects missing/corrupt/attribute mismatch"

# ---------------------------------------------------------------------------
# 4. Helper error mapping / protocol hardening
# ---------------------------------------------------------------------------
# Unsupported operation
OUT=$(printf '%s' '{"protocolVersion":1,"action":"plan","operations":[{"id":"bad","op":"no.such.op","dsn":"X.Y.Z"}]}' | "$HELPER")
rc=$?
[ $rc -ne 0 ] || fail "unsupported op unexpectedly succeeded"
echo "$OUT" | grep -q 'UNSUPPORTED_OPERATION' || fail "unsupported op code: $OUT"

# Allocate existing dataset with expectAbsent
ALLOC_EXIST=$(cat <<EOF
{"protocolVersion":1,"action":"plan","operations":[
 {"id":"a","op":"dataset.allocate","dsn":"$SRC_DSN","dsorg":"PO","dsntype":"PDS","recfm":"FB","lrecl":80,"blksize":27920,"directoryBlocks":20,"unit":"CYL","primary":10,"secondary":5,"precondition":"expectAbsent"}
]}
EOF
)
OUT=$(printf '%s' "$ALLOC_EXIST" | "$HELPER")
rc=$?
[ $rc -ne 0 ] || fail "allocate existing expectAbsent unexpectedly succeeded"
echo "$OUT" | grep -q 'ALREADY_EXISTS' || fail "allocate existing code: $OUT"

# Drop non-empty dataset with expectEmpty
DROP_NONEMPTY=$(cat <<EOF
{"protocolVersion":1,"action":"plan","operations":[
 {"id":"d","op":"dataset.drop","dsn":"$SRC_DSN","precondition":"expectEmpty"}
]}
EOF
)
OUT=$(printf '%s' "$DROP_NONEMPTY" | "$HELPER")
rc=$?
[ $rc -ne 0 ] || fail "drop non-empty dataset unexpectedly succeeded"
echo "$OUT" | grep -q 'MEMBER_CONFLICT' || fail "drop non-empty code: $OUT"

# Missing member remove with missing=ignore is skipped, not an error
MISS_REM=$(cat <<EOF
{"protocolVersion":1,"action":"apply","operations":[
 {"id":"rm","op":"member.remove","dsn":"$SRC_DSN","member":"NOSUCH","missing":"ignore"}
]}
EOF
)
OUT=$(printf '%s' "$MISS_REM" | "$HELPER") || fail "missing-ignore remove failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "missing-ignore remove status: $OUT"
echo "$OUT" | grep -q '"status":"skipped"' || fail "missing-ignore remove not skipped: $OUT"

# Malformed request -> INVALID_REQUEST
OUT=$(printf '%s' '{bad json' | "$HELPER")
rc=$?
[ $rc -ne 0 ] || fail "malformed request unexpectedly succeeded"
echo "$OUT" | grep -q 'INVALID_REQUEST' || fail "malformed request code: $OUT"

echo "PASS: helper error mapping and protocol hardening"

# ---------------------------------------------------------------------------
# 5. SMP/E separation check
# ---------------------------------------------------------------------------
if [ -e "$SMPE_MARKER" ]; then
    fail "an SMP/E command was invoked: $(cat "$SMPE_MARKER")"
fi

echo "PASS: no SMP/E command invocation"

echo "ALL M6 QUERY/VERIFY/HARDENING TESTS PASSED"
exit 0
