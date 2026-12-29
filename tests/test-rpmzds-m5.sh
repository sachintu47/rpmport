#!/bin/sh
#
# M5 end-to-end dataset package lifecycle tests:
# - two packages sharing a PDS/PDSE with safe partial erase
# - pre-existing shared dataset use without attribute/deletion change
# - upgrade replacing/removing only owned members, preserving foreign members
# - conflict detection before mutation
# - failure injection rollback of newly created dataset/member
#
# Requires built tools (build/tools/rpmbuild, rpm, rpmdb, rpmzds-helper)
# and ZOAU dls/mls/drm. Temporary datasets are created under
# <USER>.RPMZDSM5.* and removed on exit.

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
WORK="$ROOT/.test-rpmzds-m5.$$"
mkdir -p "$WORK" || exit 1

SHARED_DSN="$USERQ.SRC"
LEG_DSN="$USERQ.RPMZDSM5.LEG"
CONF_DSN="$USERQ.RPMZDSM5.CONF"
UP_DSN="$USERQ.UPGR5.LOAD"
FAIL_DSN="$USERQ.FAIL5.SRC"

cleanup() {
    for d in "$SHARED_DSN" "$LEG_DSN" "$CONF_DSN" "$UP_DSN" "$FAIL_DSN"; do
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

# ---------------------------------------------------------------------------
# 1. Two packages sharing a PDS: provider own + consumer use, partial erase
# ---------------------------------------------------------------------------
new_top shared
mkdir -p "$WORK/shared"
printf 'provider member\n' > "$WORK/shared/PMEM"
printf 'consumer member\n' > "$WORK/shared/CMEM"

cat > "$T/SOURCES/prov.manifest.json" <<EOF
{"schemaVersion":1,"namespace":"PROV","libraries":[{"role":"SRC","scope":"shared","ownership":"own"}],
 "members":[{"library":"SRC","name":"PMEM","payload":"${WORK#/}/shared/PMEM","encoding":"text"}]}
EOF
cat > "$T/SPECS/prov.spec" <<EOF
Name: rpzprov
Version: 1.0
Release: 1
Summary: shared provider
License: MIT
BuildArch: s390x
Source1: prov.manifest.json
%zos_dataset_manifest %{SOURCE1}
%description
shared provider
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK/shared"
cp "$WORK/shared/PMEM" "\$RPM_BUILD_ROOT$WORK/shared/PMEM"
%files
$WORK/shared/PMEM
EOF
build_spec "$T/SPECS/prov.spec"
PROV_RPM=$RPMFILE

new_top cons
cat > "$T/SOURCES/cons.manifest.json" <<EOF
{"schemaVersion":1,"namespace":"CONS","libraries":[{"role":"SRC","scope":"shared","ownership":"use"}],
 "members":[{"library":"SRC","name":"CMEM","payload":"${WORK#/}/shared/CMEM","encoding":"text"}]}
EOF
cat > "$T/SPECS/cons.spec" <<EOF
Name: rpzcons
Version: 1.0
Release: 1
Summary: shared consumer
License: MIT
BuildArch: s390x
Source1: cons.manifest.json
%zos_dataset_manifest %{SOURCE1}
%description
shared consumer
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK/shared"
cp "$WORK/shared/CMEM" "\$RPM_BUILD_ROOT$WORK/shared/CMEM"
%files
$WORK/shared/CMEM
EOF
build_spec "$T/SPECS/cons.spec"
CONS_RPM=$RPMFILE

"$ZOAU/drm" "$SHARED_DSN" >/dev/null 2>&1 || true
mkdb shared
rpm_txn -i --ignoresize --nodeps --nosignature "$PROV_RPM" > "$WORK/prov.install.log" 2>&1 ||
    { cat "$WORK/prov.install.log"; fail "provider install failed"; }
"$ZOAU/dls" "$SHARED_DSN" >/dev/null 2>&1 || fail "provider did not allocate $SHARED_DSN"
"$ZOAU/mls" "$SHARED_DSN" 2>/dev/null | grep -q '^PMEM$' || fail "provider member PMEM missing"

rpm_txn -i --ignoresize --nodeps --nosignature "$CONS_RPM" > "$WORK/cons.install.log" 2>&1 ||
    { cat "$WORK/cons.install.log"; fail "consumer install failed"; }
"$ZOAU/mls" "$SHARED_DSN" 2>/dev/null | grep -q '^PMEM$' || fail "provider member PMEM lost"
"$ZOAU/mls" "$SHARED_DSN" 2>/dev/null | grep -q '^CMEM$' || fail "consumer member CMEM missing"

# Partial erase: remove provider only; consumer keeps dataset alive.
rpm_txn -e --nodeps --nosignature rpzprov > "$WORK/prov.erase.log" 2>&1 ||
    { cat "$WORK/prov.erase.log"; fail "provider erase failed"; }
"$ZOAU/dls" "$SHARED_DSN" >/dev/null 2>&1 || fail "shared dataset dropped while consumer remains"
if "$ZOAU/mls" "$SHARED_DSN" 2>/dev/null | grep -q '^PMEM$'; then
    fail "provider member PMEM not removed"
fi
"$ZOAU/mls" "$SHARED_DSN" 2>/dev/null | grep -q '^CMEM$' || fail "consumer member CMEM lost after provider erase"

# Consumer erase removes its member; use-owned container is never dropped.
rpm_txn -e --nodeps --nosignature rpzcons > "$WORK/cons.erase.log" 2>&1 ||
    { cat "$WORK/cons.erase.log"; fail "consumer erase failed"; }
if "$ZOAU/mls" "$SHARED_DSN" 2>/dev/null | grep -q '^CMEM$'; then
    fail "consumer member CMEM not removed"
fi
"$ZOAU/dls" "$SHARED_DSN" >/dev/null 2>&1 || fail "use-owned shared dataset was dropped"

echo "PASS: shared PDS packages and safe partial erase"

# ---------------------------------------------------------------------------
# 2. Pre-existing dataset with explicit shared use: no attribute/deletion change
# ---------------------------------------------------------------------------
new_top use
mkdir -p "$WORK/use"
printf 'use member\n' > "$WORK/use/UMEM"

# Pre-create unowned legacy PDS with known attributes.
"$ZOAU/drm" "$LEG_DSN" >/dev/null 2>&1 || true
PRE=$(cat <<EOF
{"protocolVersion":1,"action":"apply","operations":[
 {"id":"a","op":"dataset.allocate","dsn":"$LEG_DSN","dsorg":"PO","dsntype":"PDS","recfm":"FB","lrecl":80,"blksize":27920,"directoryBlocks":20,"unit":"CYL","primary":5,"secondary":5,"precondition":"expectAbsent"}
]}
EOF
)
OUT=$(printf '%s' "$PRE" | "$HELPER") || fail "pre-existing legacy dataset create failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "legacy dataset create status: $OUT"
DLS_BEFORE=$("$ZOAU/dls" -l "$LEG_DSN" 2>/dev/null)

cat > "$T/SOURCES/use.manifest.json" <<EOF
{"schemaVersion":1,"namespace":"USE5","libraries":[{"role":"SRC","scope":"shared","ownership":"use","dsn":"$LEG_DSN"}],
 "members":[{"library":"SRC","name":"UMEM","payload":"${WORK#/}/use/UMEM","encoding":"text"}]}
EOF
cat > "$T/SPECS/use.spec" <<EOF
Name: rpzuse
Version: 1.0
Release: 1
Summary: pre-existing use
License: MIT
BuildArch: s390x
Source1: use.manifest.json
%zos_dataset_manifest %{SOURCE1}
%description
pre-existing use
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK/use"
cp "$WORK/use/UMEM" "\$RPM_BUILD_ROOT$WORK/use/UMEM"
%files
$WORK/use/UMEM
EOF
build_spec "$T/SPECS/use.spec"
USE_RPM=$RPMFILE

mkdb use
rpm_txn -i --ignoresize --nodeps --nosignature "$USE_RPM" > "$WORK/use.install.log" 2>&1 ||
    { cat "$WORK/use.install.log"; fail "use package install failed"; }
"$ZOAU/mls" "$LEG_DSN" 2>/dev/null | grep -q '^UMEM$' || fail "use package member UMEM missing"
DLS_AFTER=$("$ZOAU/dls" -l "$LEG_DSN" 2>/dev/null)
[ "$DLS_BEFORE" = "$DLS_AFTER" ] || fail "use package changed dataset attributes: '$DLS_BEFORE' vs '$DLS_AFTER'"

OWN=$("$RPM" --dbpath "$DB" -q --qf '%{ZOS_DATASET_OWNERSHIP}' rpzuse 2>/dev/null || true)
echo "$OWN" | grep -q '"ownership":"use"' || fail "use package ownership tag incorrect: $OWN"

rpm_txn -e --nodeps --nosignature rpzuse > "$WORK/use.erase.log" 2>&1 ||
    { cat "$WORK/use.erase.log"; fail "use package erase failed"; }
if "$ZOAU/mls" "$LEG_DSN" 2>/dev/null | grep -q '^UMEM$'; then
    fail "use package member UMEM not removed on erase"
fi
"$ZOAU/dls" "$LEG_DSN" >/dev/null 2>&1 || fail "use package deleted pre-existing dataset"
DLS_FINAL=$("$ZOAU/dls" -l "$LEG_DSN" 2>/dev/null)
[ "$DLS_BEFORE" = "$DLS_FINAL" ] || fail "use package changed attributes after erase"

echo "PASS: pre-existing shared dataset use and erase"

# ---------------------------------------------------------------------------
# 3. Upgrade: replace owned member, remove obsolete, install new, keep foreign
# ---------------------------------------------------------------------------
new_top up1
mkdir -p "$WORK/up1" "$WORK/up2"
printf 'old M1 content A' > "$WORK/up1/M1"
printf 'old OLD content B' > "$WORK/up1/OLD"
printf 'new M1 content C' > "$WORK/up2/M1"
printf 'new NEW content D' > "$WORK/up2/NEW"
printf 'foreign member content' > "$WORK/up2/FKEEP"

new_top_up2() { new_top up2; }

# v1 (LOAD PDSE/U binary)
new_top up1
cat > "$T/SOURCES/up1.manifest.json" <<EOF
{"schemaVersion":1,"namespace":"UPGR5","libraries":[{"role":"LOAD"}],
 "members":[
  {"library":"LOAD","name":"M1","payload":"${WORK#/}/up1/M1","encoding":"binary"},
  {"library":"LOAD","name":"OLD","payload":"${WORK#/}/up1/OLD","encoding":"binary"}
 ]}
EOF
cat > "$T/SPECS/up1.spec" <<EOF
Name: rpzup
Version: 1.0
Release: 1
Summary: upgrade v1
License: MIT
BuildArch: s390x
Source1: up1.manifest.json
%zos_dataset_manifest %{SOURCE1}
%description
upgrade v1
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK/up1"
cp "$WORK/up1/M1" "\$RPM_BUILD_ROOT$WORK/up1/M1"
cp "$WORK/up1/OLD" "\$RPM_BUILD_ROOT$WORK/up1/OLD"
%files
$WORK/up1/M1
$WORK/up1/OLD
EOF
build_spec "$T/SPECS/up1.spec"
UP1_RPM=$RPMFILE

new_top up2
cat > "$T/SOURCES/up2.manifest.json" <<EOF
{"schemaVersion":1,"namespace":"UPGR5","libraries":[{"role":"LOAD"}],
 "members":[
  {"library":"LOAD","name":"M1","payload":"${WORK#/}/up2/M1","encoding":"binary"},
  {"library":"LOAD","name":"NEW","payload":"${WORK#/}/up2/NEW","encoding":"binary"}
 ]}
EOF
cat > "$T/SPECS/up2.spec" <<EOF
Name: rpzup
Version: 1.1
Release: 1
Summary: upgrade v2
License: MIT
BuildArch: s390x
Source1: up2.manifest.json
%zos_dataset_manifest %{SOURCE1}
%description
upgrade v2
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK/up2"
cp "$WORK/up2/M1" "\$RPM_BUILD_ROOT$WORK/up2/M1"
cp "$WORK/up2/NEW" "\$RPM_BUILD_ROOT$WORK/up2/NEW"
%files
$WORK/up2/M1
$WORK/up2/NEW
EOF
build_spec "$T/SPECS/up2.spec"
UP2_RPM=$RPMFILE

"$ZOAU/drm" "$UP_DSN" >/dev/null 2>&1 || true
mkdb upgrade
rpm_txn -i --ignoresize --nodeps --nosignature "$UP1_RPM" > "$WORK/up1.install.log" 2>&1 ||
    { cat "$WORK/up1.install.log"; fail "upgrade v1 install failed"; }
"$ZOAU/mls" "$UP_DSN" 2>/dev/null | grep -q '^M1$' || fail "v1 M1 missing"
"$ZOAU/mls" "$UP_DSN" 2>/dev/null | grep -q '^OLD$' || fail "v1 OLD missing"
# Add a foreign member to the owned dataset; upgrade must preserve it.
FOREIGN_WRITE=$(cat <<EOF
{"protocolVersion":1,"action":"apply","operations":[
 {"id":"fw","op":"member.write","dsn":"$UP_DSN","member":"FKEEP","payload":"$WORK/up2/FKEEP","encoding":"binary","precondition":"expectAbsent"}
]}
EOF
)
OUT=$(printf '%s' "$FOREIGN_WRITE" | "$HELPER") || fail "foreign member setup failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "foreign member setup status: $OUT"

rpm_txn -U --ignoresize --nodeps --nosignature "$UP2_RPM" > "$WORK/up2.upgrade.log" 2>&1 ||
    { cat "$WORK/up2.upgrade.log"; fail "upgrade v2 failed"; }
VER=$("$RPM" --dbpath "$DB" -q --qf '%{VERSION}' rpzup 2>/dev/null || true)
[ "$VER" = "1.1" ] || fail "installed version after upgrade is '$VER'"
"$ZOAU/mls" "$UP_DSN" 2>/dev/null | grep -q '^M1$' || fail "M1 missing after upgrade"
"$ZOAU/mls" "$UP_DSN" 2>/dev/null | grep -q '^NEW$' || fail "NEW missing after upgrade"
if "$ZOAU/mls" "$UP_DSN" 2>/dev/null | grep -q '^OLD$'; then
    fail "obsolete member OLD remains after upgrade"
fi
"$ZOAU/mls" "$UP_DSN" 2>/dev/null | grep -q '^FKEEP$' || fail "foreign member FKEEP lost on upgrade"
verify_member_binary "$UP_DSN" M1 "$WORK/up2/M1"
verify_member_binary "$UP_DSN" NEW "$WORK/up2/NEW"

# Erase upgraded package: members removed, foreign FKEEP keeps dataset.
rpm_txn -e --nodeps --nosignature rpzup > "$WORK/up2.erase.log" 2>&1 ||
    { cat "$WORK/up2.erase.log"; fail "upgrade package erase failed"; }
"$ZOAU/dls" "$UP_DSN" >/dev/null 2>&1 || fail "upgrade erase dropped dataset with foreign member"
"$ZOAU/mls" "$UP_DSN" 2>/dev/null | grep -q '^FKEEP$' || fail "foreign member FKEEP lost on erase"
for m in M1 NEW; do
    if "$ZOAU/mls" "$UP_DSN" 2>/dev/null | grep -q "^$m$"; then
        fail "owned member $m remains after erase"
    fi
done

echo "PASS: upgrade replacement/obsolete removal/foreign preservation"

# ---------------------------------------------------------------------------
# 4. Conflict detection before mutation
# ---------------------------------------------------------------------------
"$ZOAU/drm" "$CONF_DSN" >/dev/null 2>&1 || true
PRE=$(cat <<EOF
{"protocolVersion":1,"action":"apply","operations":[
 {"id":"a","op":"dataset.allocate","dsn":"$CONF_DSN","dsorg":"PO","dsntype":"PDSE","recfm":"U","lrecl":0,"blksize":4096,"unit":"TRK","primary":1,"secondary":1,"precondition":"expectAbsent"}
]}
EOF
)
OUT=$(printf '%s' "$PRE" | "$HELPER") || fail "conflict dataset setup failed: $OUT"
echo "$OUT" | grep -q '"status":"ok"' || fail "conflict dataset setup status: $OUT"

printf 'conflict content A' > "$WORK/confA.bin"
printf 'conflict content B' > "$WORK/confB.bin"
for which in A B; do
    new_top "conf$which"
    cp "$WORK/conf$which.bin" "$WORK/conf$which"
    cat > "$T/SOURCES/conf$which.manifest.json" <<EOF
{"schemaVersion":1,"namespace":"CONF$which","libraries":[{"role":"LOAD","scope":"shared","ownership":"use","dsn":"$CONF_DSN"}],
 "members":[{"library":"LOAD","name":"CMEM","payload":"${WORK#/}/conf$which","encoding":"binary"}]}
EOF
    cat > "$T/SPECS/conf$which.spec" <<EOF
Name: rpzconf$which
Version: 1.0
Release: 1
Summary: conflict $which
License: MIT
BuildArch: s390x
Source1: conf$which.manifest.json
%zos_dataset_manifest %{SOURCE1}
%description
conflict $which
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK"
cp "$WORK/conf$which" "\$RPM_BUILD_ROOT$WORK/conf$which"
%files
$WORK/conf$which
EOF
    build_spec "$T/SPECS/conf$which.spec"
    eval "CONF${which}_RPM=\$RPMFILE"
done

mkdb conflict
rpm_txn -i --ignoresize --nodeps --nosignature "$CONFA_RPM" > "$WORK/confA.install.log" 2>&1 ||
    { cat "$WORK/confA.install.log"; fail "conflict A install failed"; }
verify_member_binary "$CONF_DSN" CMEM "$WORK/confA"

rpm_txn -i --ignoresize --nodeps --nosignature "$CONFB_RPM" > "$WORK/confB.install.log" 2>&1
rc=$?
[ $rc -ne 0 ] || fail "conflicting member install unexpectedly succeeded"
grep -q 'MEMBER_CONTENT_CONFLICT' "$WORK/confB.install.log" ||
    { cat "$WORK/confB.install.log"; fail "expected MEMBER_CONTENT_CONFLICT in log"; }
if "$RPM" --dbpath "$DB" -q rpzconfB >/dev/null 2>&1; then
    fail "conflicting package was committed"
fi
verify_member_binary "$CONF_DSN" CMEM "$WORK/confA"

echo "PASS: member content conflict detected before mutation"

# ---------------------------------------------------------------------------
# 5. Failure injection: rollback newly created dataset/member, no package commit
# ---------------------------------------------------------------------------
new_top fail
mkdir -p "$WORK/fail"
printf 'first member content\n' > "$WORK/fail/AOK"
cat > "$T/SOURCES/fail.manifest.json" <<EOF
{"schemaVersion":1,"namespace":"FAIL5","libraries":[{"role":"SRC"}],
 "members":[
  {"library":"SRC","name":"AOK","payload":"${WORK#/}/fail/AOK","encoding":"text"},
  {"library":"SRC","name":"ZFAIL","payload":"${WORK#/}/fail/ZFAIL","encoding":"text"}
 ]}
EOF
cat > "$T/SPECS/fail.spec" <<EOF
Name: rpzfail
Version: 1.0
Release: 1
Summary: failure injection
License: MIT
BuildArch: s390x
Source1: fail.manifest.json
%zos_dataset_manifest %{SOURCE1}
%description
failure injection
%install
mkdir -p "\$RPM_BUILD_ROOT$WORK/fail"
cp "$WORK/fail/AOK" "\$RPM_BUILD_ROOT$WORK/fail/AOK"
ln -s /nonexistent-rpmzds-payload "\$RPM_BUILD_ROOT$WORK/fail/ZFAIL"
%files
$WORK/fail/AOK
$WORK/fail/ZFAIL
EOF
build_spec "$T/SPECS/fail.spec"
FAIL_RPM=$RPMFILE

"$ZOAU/drm" "$FAIL_DSN" >/dev/null 2>&1 || true
mkdb failure
rpm_txn -i --ignoresize --nodeps --nosignature "$FAIL_RPM" > "$WORK/fail.install.log" 2>&1
rc=$?
[ $rc -ne 0 ] || fail "failure-injection package unexpectedly installed"
if "$RPM" --dbpath "$DB" -q rpzfail >/dev/null 2>&1; then
    fail "failure-injection package was committed to rpmdb"
fi
if "$ZOAU/dls" "$FAIL_DSN" >/dev/null 2>&1; then
    fail "rollback left newly created dataset $FAIL_DSN"
fi

echo "PASS: failure injection rolled back newly created dataset/member"

echo "ALL M5 DATASET LIFECYCLE TESTS PASSED"
exit 0
