#!/bin/sh
#
# M7 backup/rollback and attribute migration tests:
# - successful dataset attribute migration during upgrade with member update
# - failed upgrade after migration + member overwrite restores old dataset
#   attributes/member content and keeps old package installed
# - backup temp files cleaned up on success and rollback
# - generic member.export helper operation (exact binary content)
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
WORK="$ROOT/.test-rpmzds-m7.$$"
mkdir -p "$WORK" || exit 1
BACKUP_BASE="$WORK/backups"
mkdir -p "$BACKUP_BASE"

MIG_DSN="$USERQ.MIGR7.LOAD"
RB_DSN="$USERQ.RLLB7.LOAD"
EXP_DSN="$USERQ.EXPR7.SRC"

cleanup() {
    for d in "$MIG_DSN" "$RB_DSN" "$EXP_DSN"; do
        "$ZOAU/drm" "$d" >/dev/null 2>&1 || true
    done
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

rpm_txn() {
    "$RPM" --dbpath "$DB" --define "_zds_root $USERQ" \
        --define "_zds_helper $HELPER" \
        --define "_zds_backup_dir $BACKUP_BASE" "$@"
}

new_top() {
    T="$WORK/top.$1"
    mkdir -p "$T/BUILD" "$T/BUILDROOT" "$T/RPMS" "$T/SOURCES" "$T/SPECS" "$T/SRPMS"
}

build_spec() {
    "$RPMBUILD" --define "_topdir $T" -bb "$1" > "$WORK/build.$$.log" 2>&1 ||
        { cat "$WORK/build.$$.log"; fail "rpmbuild failed for $1"; }
    RPMFILE=$(find "$T/RPMS" -type f | head -1)
    [ -n "$RPMFILE" ] || fail "no RPM produced"
}

verify_member_binary() {
    dsn=$1; member=$2; payload=$3
    size=$(wc -c < "$payload" | tr -d ' ')
    digest=$(sha256sum "$payload" | awk '{print $1}')
    out=$("$HELPER" <<EOF
{"protocolVersion":1,"action":"verify","operations":[
 {"id":"vm","op":"verify.member","dsn":"$dsn","member":"$member","encoding":"binary","size":$size,"digest":"$digest"}
]}
EOF
)
    rc=$?
    [ $rc -eq 0 ] || fail "verify.member $dsn($member) failed: $out"
    echo "$out" | grep -q '"status":"ok"' || fail "verify.member $dsn($member) mismatch: $out"
}

verify_dataset_attrs() {
    dsn=$1; blksize=$2
    out=$("$HELPER" <<EOF
{"protocolVersion":1,"action":"verify","operations":[
 {"id":"vd","op":"verify.dataset","dsn":"$dsn","dsorg":"PO","dsntype":"PDSE","recfm":"U","lrecl":0,"blksize":$blksize}
]}
EOF
)
    rc=$?
    [ $rc -eq 0 ] || fail "verify.dataset $dsn blksize=$blksize failed: $out"
    echo "$out" | grep -q '"status":"ok"' || fail "verify.dataset $dsn mismatch: $out"
}

check_backup_clean() {
    if find "$BACKUP_BASE" -mindepth 1 -maxdepth 1 2>/dev/null | grep -q .; then
        fail "backup files left after transaction: $(find "$BACKUP_BASE" -mindepth 1 -maxdepth 1)"
    fi
}

# ---------------------------------------------------------------------------
# 1. Successful attribute migration + member replace/new on upgrade
# ---------------------------------------------------------------------------
mkdir -p "$WORK/mig1" "$WORK/mig2"
printf 'old migration member A' > "$WORK/mig1/M1"
printf 'new migration member B' > "$WORK/mig2/M1"
printf 'new member C' > "$WORK/mig2/NEW"

new_top mig1
cat > "$T/SOURCES/mig1.manifest.json" <<EOF
{"schemaVersion":1,"namespace":"MIGR7","libraries":[
  {"role":"LOAD","allocation":{"dsorg":"PO","dsntype":"PDSE","recfm":"U","lrecl":0,"blksize":4096,"space":{"unit":"TRK","primary":1,"secondary":1}}}
 ],
 "members":[{"library":"LOAD","name":"M1","payload":"${WORK#/}/mig1/M1","encoding":"binary"}]}
EOF
cat > "$T/SPECS/mig1.spec" <<EOF
Name: rpzmig
Version: 1.0
Release: 1
Summary: migration v1
License: MIT
BuildArch: s390x
Source1: mig1.manifest.json
%zos_dataset_manifest %{SOURCE1}
%description
migration v1
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK/mig1"
cp "$WORK/mig1/M1" "\$RPM_BUILD_ROOT$WORK/mig1/M1"
%files
$WORK/mig1/M1
EOF
build_spec "$T/SPECS/mig1.spec"
MIG1_RPM=$RPMFILE

new_top mig2
cat > "$T/SOURCES/mig2.manifest.json" <<EOF
{"schemaVersion":1,"namespace":"MIGR7","libraries":[
  {"role":"LOAD","allocation":{"dsorg":"PO","dsntype":"PDSE","recfm":"U","lrecl":0,"blksize":8192,"space":{"unit":"TRK","primary":1,"secondary":1}}}
 ],
 "members":[
  {"library":"LOAD","name":"M1","payload":"${WORK#/}/mig2/M1","encoding":"binary"},
  {"library":"LOAD","name":"NEW","payload":"${WORK#/}/mig2/NEW","encoding":"binary"}
 ]}
EOF
cat > "$T/SPECS/mig2.spec" <<EOF
Name: rpzmig
Version: 1.1
Release: 1
Summary: migration v2
License: MIT
BuildArch: s390x
Source1: mig2.manifest.json
%zos_dataset_manifest %{SOURCE1}
%description
migration v2
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK/mig2"
cp "$WORK/mig2/M1" "\$RPM_BUILD_ROOT$WORK/mig2/M1"
cp "$WORK/mig2/NEW" "\$RPM_BUILD_ROOT$WORK/mig2/NEW"
%files
$WORK/mig2/M1
$WORK/mig2/NEW
EOF
build_spec "$T/SPECS/mig2.spec"
MIG2_RPM=$RPMFILE

"$ZOAU/drm" "$MIG_DSN" >/dev/null 2>&1 || true
mkdb mig
rpm_txn -i --ignoresize --nodeps --nosignature "$MIG1_RPM" > "$WORK/mig1.install.log" 2>&1 ||
    { cat "$WORK/mig1.install.log"; fail "migration v1 install failed"; }
verify_dataset_attrs "$MIG_DSN" 4096
verify_member_binary "$MIG_DSN" M1 "$WORK/mig1/M1"

rpm_txn -U --ignoresize --nodeps --nosignature "$MIG2_RPM" > "$WORK/mig2.upgrade.log" 2>&1 ||
    { cat "$WORK/mig2.upgrade.log"; fail "migration v2 upgrade failed"; }
VER=$("$RPM" --dbpath "$DB" -q --qf '%{VERSION}' rpzmig 2>/dev/null || true)
[ "$VER" = "1.1" ] || fail "migration version after upgrade '$VER'"
verify_dataset_attrs "$MIG_DSN" 8192
verify_member_binary "$MIG_DSN" M1 "$WORK/mig2/M1"
verify_member_binary "$MIG_DSN" NEW "$WORK/mig2/NEW"
check_backup_clean

echo "PASS: successful attribute migration and member update"

# ---------------------------------------------------------------------------
# 2. Failed upgrade after migration + overwrite restores old dataset/content
# ---------------------------------------------------------------------------
mkdir -p "$WORK/rb1" "$WORK/rb2"
printf 'old rollback member' > "$WORK/rb1/M1"
printf 'new rollback member' > "$WORK/rb2/M1"

new_top rb1
cat > "$T/SOURCES/rb1.manifest.json" <<EOF
{"schemaVersion":1,"namespace":"RLLB7","libraries":[
  {"role":"LOAD","allocation":{"dsorg":"PO","dsntype":"PDSE","recfm":"U","lrecl":0,"blksize":4096,"space":{"unit":"TRK","primary":1,"secondary":1}}}
 ],
 "members":[{"library":"LOAD","name":"M1","payload":"${WORK#/}/rb1/M1","encoding":"binary"}]}
EOF
cat > "$T/SPECS/rb1.spec" <<EOF
Name: rpzrb
Version: 1.0
Release: 1
Summary: rollback v1
License: MIT
BuildArch: s390x
Source1: rb1.manifest.json
%zos_dataset_manifest %{SOURCE1}
%description
rollback v1
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK/rb1"
cp "$WORK/rb1/M1" "\$RPM_BUILD_ROOT$WORK/rb1/M1"
%files
$WORK/rb1/M1
EOF
build_spec "$T/SPECS/rb1.spec"
RB1_RPM=$RPMFILE

new_top rb2
cat > "$T/SOURCES/rb2.manifest.json" <<EOF
{"schemaVersion":1,"namespace":"RLLB7","libraries":[
  {"role":"LOAD","allocation":{"dsorg":"PO","dsntype":"PDSE","recfm":"U","lrecl":0,"blksize":8192,"space":{"unit":"TRK","primary":1,"secondary":1}}}
 ],
 "members":[
  {"library":"LOAD","name":"M1","payload":"${WORK#/}/rb2/M1","encoding":"binary"},
  {"library":"LOAD","name":"ZFAIL","payload":"${WORK#/}/rb2/ZFAIL","encoding":"binary"}
 ]}
EOF
cat > "$T/SPECS/rb2.spec" <<EOF
Name: rpzrb
Version: 1.1
Release: 1
Summary: rollback v2
License: MIT
BuildArch: s390x
Source1: rb2.manifest.json
%zos_dataset_manifest %{SOURCE1}
%description
rollback v2
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK/rb2"
cp "$WORK/rb2/M1" "\$RPM_BUILD_ROOT$WORK/rb2/M1"
ln -s /nonexistent-rpmzds-payload "\$RPM_BUILD_ROOT$WORK/rb2/ZFAIL"
%files
$WORK/rb2/M1
$WORK/rb2/ZFAIL
EOF
build_spec "$T/SPECS/rb2.spec"
RB2_RPM=$RPMFILE

"$ZOAU/drm" "$RB_DSN" >/dev/null 2>&1 || true
mkdb rb
rpm_txn -i --ignoresize --nodeps --nosignature "$RB1_RPM" > "$WORK/rb1.install.log" 2>&1 ||
    { cat "$WORK/rb1.install.log"; fail "rollback v1 install failed"; }
verify_dataset_attrs "$RB_DSN" 4096
verify_member_binary "$RB_DSN" M1 "$WORK/rb1/M1"

rpm_txn -U --ignoresize --nodeps --nosignature "$RB2_RPM" > "$WORK/rb2.upgrade.log" 2>&1
rc=$?
[ $rc -ne 0 ] || fail "rollback upgrade unexpectedly succeeded"
VER=$("$RPM" --dbpath "$DB" -q --qf '%{VERSION}' rpzrb 2>/dev/null || true)
[ "$VER" = "1.0" ] || fail "old package version not retained after failed upgrade: '$VER'"
if "$RPM" --dbpath "$DB" -q --qf '%{VERSION}' rpzrb 2>/dev/null | grep -q '1.1'; then
    fail "failed upgrade committed v1.1"
fi
verify_dataset_attrs "$RB_DSN" 4096
verify_member_binary "$RB_DSN" M1 "$WORK/rb1/M1"
check_backup_clean

echo "PASS: failed upgrade migration/overwrite rollback restored old state"

# ---------------------------------------------------------------------------
# 3. Generic member.export helper operation
# ---------------------------------------------------------------------------
"$ZOAU/drm" "$EXP_DSN" >/dev/null 2>&1 || true
printf 'export binary content 123' > "$WORK/exp.bin"
EXPORT_APPLY=$(cat <<EOF
{"protocolVersion":1,"action":"apply","operations":[
 {"id":"a","op":"dataset.allocate","dsn":"$EXP_DSN","dsorg":"PO","dsntype":"PDSE","recfm":"U","lrecl":0,"blksize":4096,"unit":"TRK","primary":1,"secondary":1,"precondition":"expectAbsent"},
 {"id":"w","op":"member.write","dsn":"$EXP_DSN","member":"M1","payload":"$WORK/exp.bin","encoding":"binary","precondition":"expectAbsent"}
]}
EOF
)
OUT=$(printf '%s' "$EXPORT_APPLY" | "$HELPER") || fail "export dataset setup failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "export dataset setup status: $OUT"
OUT=$(printf '{"protocolVersion":1,"action":"apply","operations":[{"id":"e","op":"member.export","dsn":"%s","member":"M1","payload":"%s","encoding":"binary"}]}' "$EXP_DSN" "$WORK/exported.bin" | "$HELPER") ||
    fail "member.export failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "member.export status: $OUT"
EXP_DIG1=$(sha256sum "$WORK/exp.bin" | awk '{print $1}')
EXP_DIG2=$(sha256sum "$WORK/exported.bin" | awk '{print $1}')
[ "$EXP_DIG1" = "$EXP_DIG2" ] || fail "member.export content mismatch"

echo "PASS: member.export helper operation"

echo "ALL M7 BACKUP/ROLLBACK/MIGRATION TESTS PASSED"
exit 0
