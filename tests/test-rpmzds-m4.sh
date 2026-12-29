#!/bin/sh
#
# M4 dataset helper + RPM transaction integration test.
#
# Requires an existing RPM build tree (build/tools/rpmbuild, rpm, rpmdb,
# rpmzds-helper) and ZOAU dls/mls/drm for independent dataset verification.
# Creates temporary datasets under <USER>.RPMZDSM4.* and removes them on exit.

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
    if [ -n "$DLS" ]; then
        ZOAU=$(dirname "$DLS")
    fi
fi
if [ -z "$ZOAU" ]; then
    echo "ZOAU dls/mls/drm not found" >&2
    exit 77
fi

if [ -z "${RPM_CONFIGDIR:-}" ]; then
    for d in "$HOME"/zopen/usr/local/zopen/rpmconfig/rpmconfig*/lib/rpm; do
        if [ -d "$d" ]; then
            RPM_CONFIGDIR="$d"
            break
        fi
    done
    export RPM_CONFIGDIR
fi
if [ -z "${MAGIC:-}" ]; then
    for f in "$HOME"/zopen/usr/local/zopen/file/file/share/misc/magic.mgc; do
        if [ -f "$f" ]; then
            MAGIC="$f"
            break
        fi
    done
    export MAGIC
fi
export ZOSLIB_DATASET_SUPPORT=YES

USERQ=$(printf '%s' "${USER:-$(id -un)}" | tr '[:lower:]' '[:upper:]')
NS=RPMZDSM4
HELPER_DSN="$USERQ.$NS.SRC"
RPM_DSN="$USERQ.$NS.SRC"
RPM_LOAD_DSN="$USERQ.$NS.LOAD"
REG_DSN_FILE="$ROOT/.test-rpmzds-m4.$$.reg"

WORK="$ROOT/.test-rpmzds-m4.$$"
mkdir -p "$WORK" || exit 1

cleanup() {
    "$ZOAU/drm" "$HELPER_DSN" >/dev/null 2>&1 || true
    "$ZOAU/drm" "$RPM_DSN" >/dev/null 2>&1 || true
    "$ZOAU/drm" "$RPM_LOAD_DSN" >/dev/null 2>&1 || true
    rm -rf "$WORK"
    rm -f "$REG_DSN_FILE"
}
trap cleanup EXIT INT TERM

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

# ---------------------------------------------------------------------------
# 1. Manually staged helper plan: allocate -> write -> verify -> remove -> drop
# ---------------------------------------------------------------------------
printf 'hello helper plan\nsecond record\n' > "$WORK/text.txt"
HELPER_PLAN=$(cat <<EOF
{"protocolVersion":1,"action":"plan","operations":[
 {"id":"a","op":"dataset.allocate","dsn":"$HELPER_DSN","dsorg":"PO","dsntype":"PDS","recfm":"FB","lrecl":80,"blksize":27920,"directoryBlocks":20,"unit":"CYL","primary":1,"secondary":1,"precondition":"expectAbsent"},
 {"id":"w","op":"member.write","dsn":"$HELPER_DSN","member":"M1","payload":"$WORK/text.txt","encoding":"text","precondition":"expectAbsent"}
]}
EOF
)
OUT=$(printf '%s' "$HELPER_PLAN" | "$HELPER") || fail "helper plan failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "helper plan status: $OUT"

HELPER_APPLY=$(cat <<EOF
{"protocolVersion":1,"action":"apply","operations":[
 {"id":"a","op":"dataset.allocate","dsn":"$HELPER_DSN","dsorg":"PO","dsntype":"PDS","recfm":"FB","lrecl":80,"blksize":27920,"directoryBlocks":20,"unit":"CYL","primary":1,"secondary":1,"precondition":"expectAbsent"},
 {"id":"w","op":"member.write","dsn":"$HELPER_DSN","member":"M1","payload":"$WORK/text.txt","encoding":"text","precondition":"expectAbsent"}
]}
EOF
)
OUT=$(printf '%s' "$HELPER_APPLY" | "$HELPER") || fail "helper apply failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "helper apply status: $OUT"

"$ZOAU/dls" "$HELPER_DSN" >/dev/null 2>&1 || fail "ZOAU dls did not find $HELPER_DSN"
"$ZOAU/mls" "$HELPER_DSN" 2>/dev/null | grep -q '^M1$' || fail "ZOAU mls did not find $HELPER_DSN(M1)"

HELPER_VERIFY=$(cat <<EOF
{"protocolVersion":1,"action":"verify","operations":[
 {"id":"q","op":"dataset.query","dsn":"$HELPER_DSN"},
 {"id":"v","op":"verify.dataset","dsn":"$HELPER_DSN","dsorg":"PO","dsntype":"PDS","recfm":"FB","lrecl":80,"blksize":27920},
 {"id":"m","op":"member.query","dsn":"$HELPER_DSN","member":"M1"},
 {"id":"vm","op":"verify.member","dsn":"$HELPER_DSN","member":"M1","encoding":"text"}
]}
EOF
)
OUT=$(printf '%s' "$HELPER_VERIFY" | "$HELPER") || fail "helper verify failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "helper verify status: $OUT"

HELPER_DROP=$(cat <<EOF
{"protocolVersion":1,"action":"apply","operations":[
 {"id":"rm","op":"member.remove","dsn":"$HELPER_DSN","member":"M1","missing":"ignore"},
 {"id":"d","op":"dataset.drop","dsn":"$HELPER_DSN","precondition":"expectEmpty"}
]}
EOF
)
OUT=$(printf '%s' "$HELPER_DROP" | "$HELPER") || fail "helper drop failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "helper drop status: $OUT"
if "$ZOAU/dls" "$HELPER_DSN" >/dev/null 2>&1; then
    fail "helper drop left dataset $HELPER_DSN"
fi

# ---------------------------------------------------------------------------
# 2. RPM transaction install/erase with real datasets + ownership tag
#    - SRC: adopt pre-existing compatible PDS, preserve foreign sibling member
#    - LOAD: adopt pre-existing PDSE, overwrite unowned member, verify content
# ---------------------------------------------------------------------------
TOP="$WORK/top"
mkdir -p "$TOP/BUILD" "$TOP/BUILDROOT" "$TOP/RPMS" "$TOP/SOURCES" "$TOP/SPECS" "$TOP/SRPMS"
PAYLOAD_REL="${WORK#/}/installed/TESTMEM"
BIN_PAYLOAD_REL="${WORK#/}/installed/BINMEM"
BIN_PAYLOAD="$WORK/installed/BINMEM"
OLD_BIN_PAYLOAD="$WORK/oldbin.dat"
KEEP_PAYLOAD="$WORK/keep.txt"

printf 'new binary member content 12345' > "$WORK/newbin.dat"
printf 'foreign member content' > "$KEEP_PAYLOAD"
printf 'old unowned member content' > "$OLD_BIN_PAYLOAD"
mkdir -p "$WORK/installed"
cp "$WORK/newbin.dat" "$BIN_PAYLOAD"
printf 'hello rpm dataset transaction\n' > "$WORK/installed/TESTMEM"

cat > "$TOP/SOURCES/rpmzdsm4.manifest.json" <<EOF
{
  "schemaVersion": 1,
  "namespace": "$NS",
  "libraries": [
    { "role": "SRC" },
    { "role": "LOAD" }
  ],
  "members": [
    { "library": "SRC", "name": "TESTMEM", "payload": "$PAYLOAD_REL", "encoding": "text" },
    { "library": "LOAD", "name": "BINMEM", "payload": "$BIN_PAYLOAD_REL", "encoding": "binary" }
  ]
}
EOF
cat > "$TOP/SPECS/rpmzdsm4.spec" <<EOF
Name:           rpmzdsm4
Version:        1.0
Release:        1
Summary:        rpmport M4 transaction test
License:        MIT
BuildArch:      s390x
Source1:        rpmzdsm4.manifest.json
%zos_dataset_manifest %{SOURCE1}
%description
rpmport M4 transaction test.
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK/installed"
cp "$WORK/installed/TESTMEM" "\$RPM_BUILD_ROOT$WORK/installed/TESTMEM"
cp "$WORK/installed/BINMEM" "\$RPM_BUILD_ROOT$WORK/installed/BINMEM"
%files
$WORK/installed/TESTMEM
$WORK/installed/BINMEM
EOF
"$RPMBUILD" --define "_topdir $TOP" -bb "$TOP/SPECS/rpmzdsm4.spec" > "$WORK/rpmbuild.log" 2>&1 ||
    { cat "$WORK/rpmbuild.log"; fail "rpmbuild failed"; }
RPMFILE=$(find "$TOP/RPMS" -type f | head -1)
[ -n "$RPMFILE" ] || fail "no binary RPM produced"

# Pre-create the target datasets/members as unowned objects to exercise RPM
# file-like adoption/overwrite semantics.
"$ZOAU/drm" "$RPM_DSN" >/dev/null 2>&1 || true
"$ZOAU/drm" "$RPM_LOAD_DSN" >/dev/null 2>&1 || true
PRE1=$(cat <<EOF
{"protocolVersion":1,"action":"apply","operations":[
 {"id":"a1","op":"dataset.allocate","dsn":"$RPM_DSN","dsorg":"PO","dsntype":"PDS","recfm":"FB","lrecl":80,"blksize":27920,"directoryBlocks":20,"unit":"CYL","primary":10,"secondary":5,"precondition":"expectAbsent"},
 {"id":"k1","op":"member.write","dsn":"$RPM_DSN","member":"KEEP","payload":"$KEEP_PAYLOAD","encoding":"text","precondition":"expectAbsent"},
 {"id":"a2","op":"dataset.allocate","dsn":"$RPM_LOAD_DSN","dsorg":"PO","dsntype":"PDSE","recfm":"U","lrecl":0,"blksize":32760,"unit":"CYL","primary":20,"secondary":10,"precondition":"expectAbsent"},
 {"id":"w2","op":"member.write","dsn":"$RPM_LOAD_DSN","member":"BINMEM","payload":"$OLD_BIN_PAYLOAD","encoding":"binary","precondition":"expectAbsent"}
]}
EOF
)
OUT=$(printf '%s' "$PRE1" | "$HELPER") || fail "pre-create unowned datasets failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "pre-create status: $OUT"

DB="$WORK/rpmdb"
mkdir -p "$DB"
"$RPMDB" --dbpath "$DB" --initdb >/dev/null 2>&1 || fail "rpmdb init failed"
rpm_txn() {
    "$RPM" --dbpath "$DB" --define "_zds_root $USERQ" --define "_zds_helper $HELPER" "$@"
}
rpm_txn -i --ignoresize --nodeps --nosignature "$RPMFILE" > "$WORK/install.log" 2>&1 ||
    { cat "$WORK/install.log"; fail "rpm install failed"; }

"$ZOAU/dls" "$RPM_DSN" >/dev/null 2>&1 || fail "RPM install did not leave $RPM_DSN"
"$ZOAU/mls" "$RPM_DSN" 2>/dev/null | grep -q '^TESTMEM$' || fail "RPM install did not create $RPM_DSN(TESTMEM)"
"$ZOAU/mls" "$RPM_DSN" 2>/dev/null | grep -q '^KEEP$' || fail "RPM install removed foreign member KEEP"
"$ZOAU/dls" "$RPM_LOAD_DSN" >/dev/null 2>&1 || fail "RPM install did not leave $RPM_LOAD_DSN"
"$ZOAU/mls" "$RPM_LOAD_DSN" 2>/dev/null | grep -q '^BINMEM$' || fail "RPM install did not create $RPM_LOAD_DSN(BINMEM)"

# Verify binary member content round-trip through the helper read path.
BIN_SIZE=$(wc -c < "$BIN_PAYLOAD" | tr -d ' ')
BIN_DIGEST=$(sha256sum "$BIN_PAYLOAD" | awk '{print $1}')
VM=$(cat <<EOF
{"protocolVersion":1,"action":"verify","operations":[
 {"id":"vm","op":"verify.member","dsn":"$RPM_LOAD_DSN","member":"BINMEM","encoding":"binary","size":$BIN_SIZE,"digest":"$BIN_DIGEST"}
]}
EOF
)
OUT=$(printf '%s' "$VM" | "$HELPER") || fail "RPM-installed binary member content verification failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "RPM-installed binary member digest mismatch: $OUT"

OWN=$("$RPM" --dbpath "$DB" -q --qf '%{ZOS_DATASET_OWNERSHIP}' rpmzdsm4 2>/dev/null || true)
echo "$OWN" | grep -q "\"dsn\":\"$RPM_DSN\"" || fail "ownership tag missing SRC DSN: $OWN"
echo "$OWN" | grep -q "\"dsn\":\"$RPM_LOAD_DSN\"" || fail "ownership tag missing LOAD DSN: $OWN"
[ -f "$WORK/installed/TESTMEM" ] || fail "payload file not installed"
[ -f "$WORK/installed/BINMEM" ] || fail "binary payload file not installed"

rpm_txn -e --nodeps --nosignature rpmzdsm4 > "$WORK/erase.log" 2>&1 ||
    { cat "$WORK/erase.log"; fail "rpm erase failed"; }

# SRC kept because foreign member KEEP remains.
"$ZOAU/dls" "$RPM_DSN" >/dev/null 2>&1 || fail "RPM erase dropped $RPM_DSN with foreign member KEEP"
"$ZOAU/mls" "$RPM_DSN" 2>/dev/null | grep -q '^KEEP$' || fail "RPM erase removed foreign member KEEP"
if "$ZOAU/mls" "$RPM_DSN" 2>/dev/null | grep -q '^TESTMEM$'; then
    fail "RPM erase left owned member TESTMEM"
fi
# LOAD became empty and should be dropped.
if "$ZOAU/dls" "$RPM_LOAD_DSN" >/dev/null 2>&1; then
    fail "RPM erase left empty dataset $RPM_LOAD_DSN"
fi
if "$RPM" --dbpath "$DB" -q rpmzdsm4 >/dev/null 2>&1; then
    fail "RPM erase left package record"
fi

# ---------------------------------------------------------------------------
# 3. Ordinary USS-only package transaction remains unaffected
# ---------------------------------------------------------------------------
REGP="$WORK/regtop"
mkdir -p "$REGP/BUILD" "$REGP/BUILDROOT" "$REGP/RPMS" "$REGP/SOURCES" "$REGP/SPECS" "$REGP/SRPMS"
cat > "$REGP/SPECS/regpkg.spec" <<EOF
Name:           regpkg
Version:        1.0
Release:        1
Summary:        ordinary USS regression
License:        MIT
BuildArch:      s390x
%description
ordinary USS package
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK/reg"
printf 'ordinary uss\\n' > "\$RPM_BUILD_ROOT$WORK/reg/hello.txt"
%files
$WORK/reg/hello.txt
EOF
"$RPMBUILD" --define "_topdir $REGP" -bb "$REGP/SPECS/regpkg.spec" > "$WORK/regbuild.log" 2>&1 ||
    { cat "$WORK/regbuild.log"; fail "ordinary rpmbuild failed"; }
REGFILE=$(find "$REGP/RPMS" -type f | head -1)
REGD="$WORK/regdb"
mkdir -p "$REGD"
"$RPMDB" --dbpath "$REGD" --initdb >/dev/null 2>&1 || fail "reg rpmdb init failed"
# Invalid helper path proves ordinary transactions never invoke the dataset helper.
"$RPM" --dbpath "$REGD" --define "_zds_root $USERQ" --define "_zds_helper /nonexistent-rpmzds-helper" \
    -i --ignoresize --nodeps --nosignature "$REGFILE" > "$WORK/reginstall.log" 2>&1 ||
    { cat "$WORK/reginstall.log"; fail "ordinary rpm install failed"; }
[ -f "$WORK/reg/hello.txt" ] || fail "ordinary package file missing"
"$RPM" --dbpath "$REGD" --define "_zds_root $USERQ" --define "_zds_helper /nonexistent-rpmzds-helper" \
    -e --nodeps --nosignature regpkg > "$WORK/regerase.log" 2>&1 ||
    { cat "$WORK/regerase.log"; fail "ordinary rpm erase failed"; }
[ ! -f "$WORK/reg/hello.txt" ] || fail "ordinary package file not removed on erase"

echo "ALL M4 RPM DATASET HELPER/TRANSACTION TESTS PASSED"
exit 0
