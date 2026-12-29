# RPM First-Class Dataset Objects — Milestone Plan

## Guiding constraints

- Datasets/members are first-class **RPM package objects**, not SMP/E elements.
- RPM and SMP/E remain separate entities with separate databases and control state.
  - RPM never reads/writes SMP/E CSI.
  - RPM never runs SMP/E commands as part of normal transactions.
  - RPM never removes or adopts unowned/SMP/E-managed members or datasets.
- Keep RPM philosophy: declarative package payload, ownership, transactions,
  dependencies, verify, upgrade/erase, signed/digested payloads.
- Convention over configuration:
  - default root `PKG`,
  - standard library roles (`LOAD`, `AUTHLOAD`, `SAMP`, `MAC`, `SRC`, `OBJ`,
    `PROC`, `CNTL`, `DATA`, etc.),
  - package-private `PKG.<prefix>.<ROLE>`,
  - shared `PKG.<ROLE>`,
  - optional explicit DSN for legacy/pre-existing `use` cases only.
- zoslib provides generic dataset operations only; no RPM/SMPE policy.
- HFS/zFS content remains ordinary USS files managed by RPM's normal file model.
- SMP/E interoperability is an optional offline adapter, never core behavior.

---

## M0 — Design freeze and specifications — COMPLETE

**Goal:** Agree on the minimal schema, conventions, ownership rules, and
transaction semantics before changing RPM.

**Deliverables**
- Versioned dataset manifest JSON Schema (`schemaVersion: 1`) covering:
  - dataset/library declarations (role, scope, optional overrides),
  - member declarations mapped to ordinary RPM payload files,
  - ownership/disposition (`own` vs `use`, package-private vs shared),
  - standard role profiles and naming validation rules,
  - optional HFS/zFS file mapping approach (normal RPM files by default).
- Normative naming convention:
  - `PKG.<prefix>.<ROLE>` / `PKG.<ROLE>` defaults,
  - DSN/member validation limits,
  - optional escape hatch for legacy explicit DSNs.
- Ownership rules:
  - member ownership, shared PDS/PDSE, last-owner-safe deletion,
  - foreign/unowned member preservation,
  - dataset deletion only for RPM-owned, unreferenced, safe cases.
- Helper JSON protocol (`plan`, `apply`, `verify`) and failure semantics.
- List of required generic zoslib capabilities/gaps.
- Decision on RPM integration point: built-in plugin vs small core hook
  (current build has `ENABLE_PLUGINS=OFF`).

**Exit criteria**
- [x] Reviewed and accepted schema + naming conventions.
- [x] Reviewed ownership/transaction semantics, including explicit
  non-interference with SMP/E.
- [x] Open implementation decisions recorded with chosen defaults.

**Status:** Complete. See `dataset-rpm-m0-spec.md` and `spec/` for the accepted
M0 artifacts and decision record (D1-D10).

---

## M1 — zoslib generic capability baseline — COMPLETE

**Goal:** Ensure zoslib can execute all low-level dataset/member operations the
RPM helper needs without containing RPM/SMP/E policy.

**Deliverables**
- Validate the `ds_posix` zoslib branch and `libzoslib_ds` opt-in build/link.
- Generic APIs (add only what is missing):
  - parameterized allocation with needed fields (`type`, `recfm`, `lrecl`,
    `blksize`, primary/secondary space, directory blocks, optional VOLSER/SMS),
  - path-based dataset metadata/existence queries,
  - PDS/PDSE member enumerate/exists/delete/rename as needed,
  - member write path preserving ENQ/ISPF behavior where applicable,
  - robust errno mapping and abend guards.
- Integration tests for allocate/member-list/member-write/member-delete/stat,
  including PDSE vs PDS and missing-member cases.

**Exit criteria**
- [x] Helper can perform all required dataset operations using only zoslib
  generic APIs.
- [x] No RPM/SMP/E-specific logic or symbols added to zoslib.

**Status:** Complete. Added generic allocation options (PDS/PDSE, unit,
directory blocks, optional VOLSER/SMS), path-based dataset query, and member
list/exists/delete/rename APIs with gtest coverage. Built zoslib and ran full
`cctest_a`: 257/257 tests passed (including 67 `DatasetIO` tests).

---

## M2 — Manifest schema, validation, and RPM header integration — COMPLETE

**Goal:** Packages can declare dataset/member objects and RPM can read/validate
that declaration before installation.

**Deliverables**
- New versioned RPM header tag for the normalized dataset manifest.
- `rpmbuild` manifest parsing/validation:
  - enforce naming conventions and standard roles,
  - validate member names, payload references, duplicate/conflicting members,
  - apply standard role allocation defaults, allow explicit overrides,
  - reject unsupported/unversioned schema.
- Schema validator and sample spec/manifest fixture.
- Manifest-only dataset sources (`members[].source`):
  - snapshot dataset/member bytes into the SRPM through the generic zoslib
    dataset-copy backend (interim `cp-ds`),
  - rebuild from SRPM uses embedded snapshot, no live dataset fetch,
  - auto-stage source-derived members at the convention payload path and
    auto-include them in the package file list,
  - reject dataset `SourceN: //...` declarations in the spec.
- Payload files remain ordinary RPM cpio files in an RPM-owned staging path.
- Header dump/query test to verify normalized manifest round-trip.

**Exit criteria**
- [x] Malformed/illegal manifests fail at build time.
- [x] Valid manifest is stored in the RPM header and retrievable.
- [x] No install behavior changed yet; existing RPM packages unaffected.

**Status:** Complete. Verified with `rpmbuild -bs`, `rpmbuild -bb`,
`rpmbuild --rebuild` from the generated SRPM, and header queries:
- `rpmbuild -bs` snapshots `//'SACHINT.TEST.COBOL'` to a deterministic
  `zosds-*` source in the SRPM.
- `rpmbuild -bb` succeeds, links the patched RPM, and produces payload
  `/usr/lib/zos/pkg-payload/brw/SRC/TESTMEM`.
- `RPMTAG_ZOS_DATASET_MANIFEST` round-trips through binary RPM header query
  with normalized role defaults; `RPMTAG_ZOS_DATASET_OWNERSHIP` remains unset
  at build time as designed.
- `rpmbuild --rebuild` from the SRPM succeeds without refetching the live
  dataset and preserves the manifest tag and payload.
- Negative tests fail cleanly: malformed JSON, duplicate member, `SourceN: //...`,
  payload not listed in `%files`, explicit `dsn` with wrong scope/ownership,
  manifest in subpackage, duplicate manifest directive.
- Positive `members[].payload` build with ordinary `%files` inclusion succeeds.
- Installed rpmdb round-trip verified using a temporary sqlite rpmdb:
  `rpmdb --dbpath ... --initdb`, `rpm --dbpath ... -i --justdb --ignoresize
  --nodeps --nosignature`, then `rpm -q --qf` returns
  `RPMTAG_ZOS_DATASET_MANIFEST` with `RPMTAG_ZOS_DATASET_OWNERSHIP` unset.
- Ordinary non-dataset USS RPM regression verified: `rpmbuild -bb`, `rpm -qpl`,
  `rpm2cpio | cpio`, and `--justdb` install/query all succeed with both dataset
  tags `(none)` and normal file payload unchanged.
- All M2 patch files in `patches/` verified byte-for-byte against
  `git -C rpm diff` (manifest code, parser/build integration, header tag, and
  CMake changes).

---

## M3 — Ownership and transaction planning model — COMPLETE

**Goal:** RPM can plan dataset/member operations and detect conflicts using
RPM-owned state only.

**Deliverables**
- Installed-ownership discovery from RPM headers/DB for dataset/member objects.
- Planning rules:
  - `own` vs `use` resolution,
  - shared PDS/PDSE member ownership,
  - reject conflicting ownership/content,
  - preserve foreign/unowned members,
  - determine obsolete members on upgrade,
  - determine dataset removal eligibility on erase.
- Preflight plan output: dataset create/use, member install/replace/remove,
  dataset drop/no-op, with reasons.
- Explicit no-touch guarantees: no CSI access, no SMP/E command execution, no
  deletion of unowned objects.

**Exit criteria**
- [x] Unit tests cover install/upgrade/erase planning across shared libraries,
  pre-existing datasets, and conflicting member ownership.
- [x] Planning never mutates the system and never consults SMP/E.

**Status:** Complete. Implemented `rpm/lib/rpmzdataset.{hh,cc}` and
RPM-owned-header/rpmdb discovery:
- Manifest/ownership JSON parsing and canonical ownership serialization
  (`RPMTAG_ZOS_DATASET_OWNERSHIP`, schemaVersion 1).
- Ownership resolution to convention DSNs (`PKG.<namespace>.<ROLE>`,
  `PKG.<ROLE>`, or explicit use-only DSN).
- Installed discovery from RPM headers and the rpmdb package iterator.
- Pure, read-only transaction planner producing `dataset.create`,
  `dataset.use`, `member.install`, `member.replace`, `member.remove`,
  `dataset.drop`, and `dataset.noop` operations with reasons and conflict issues:
  dataset ownership/attribute/foreign conflicts, member content conflicts,
  foreign member preservation, shared co-ownership and last-owner-safe removal,
  upgrade obsolete-member removal, and conservative dataset-drop eligibility.
- No zoslib/dataset I/O, no CSI access, and no SMP/E command execution in the
  planner.
- Unit test target `rpmzdataset-test` passes, covering
  install/upgrade/erase, shared PDS/PDSE, pre-existing `use`, co-ownership,
  conflicts, foreign-member sibling preservation, file-parity adoption of
  existing compatible datasets / overwrite of same-name members, allocation
  mismatch, header parsing, and temp-rpmdb installed discovery.

---

## M4 — Dataset helper and RPM transaction integration — COMPLETE

**Goal:** A helper backed by zoslib executes planned operations under RPM
transaction control.

**Deliverables**
- RPM-side helper executable linked with dataset-enabled zoslib:
  - `plan`/preflight, `allocate`, `write-member`, `remove-member`,
    `drop-dataset`, `verify`,
  - idempotent operations, structured JSON responses/errors.
- RPM transaction integration:
  - enable plugin support or add minimal built-in hook,
  - invoke helper during transaction phases (preflight, apply, erase, commit),
  - integrate transaction ordering with RPM file installation/removal,
  - no `%post` scriptlet dependency for core dataset operations.
- Failure reporting with completed/remaining operations.

**Exit criteria**
- [x] RPM can execute a manually staged dataset operation plan end-to-end.
- [x] Helper contains no ownership policy and RPM core contains no SMP/E logic.
- [x] Normal USS-only package transactions still pass regression tests.

**Status:** Complete.
- Added helper executable `rpm/tools/rpmzds-helper.cc` (`rpmzds-helper`) using
  `rpmzjson.hh`, generic zoslib dataset APIs (`zos-ds.h`), and no RPM/SMP/E
  ownership policy.
  - Protocol v1 JSON on stdin/stdout; actions `plan`, `apply`, `verify`.
  - Operations: `dataset.query`, `dataset.allocate`, `member.query`,
    `member.write`, `member.remove`, `dataset.drop`, `verify.dataset`,
    `verify.member`.
  - Preconditions/error codes, binary/text encoding, digest/size verification,
    plan-mode state overlay, busy retries, and per-operation apply isolation.
- Added built-in RPM transaction integration module `rpm/lib/rpmzds.{hh,cc}`:
  - Preflight planning from installed rpmdb ownership + added/removed RPM
    elements, invoking helper `action=plan` before any mutation.
  - Applies `dataset.create` operations before package payload extraction.
  - Applies `member.install`/`member.replace` after package payload unpack and
    before `dbAdd`; writes resolved `RPMTAG_ZOS_DATASET_OWNERSHIP` to the
    package header before rpmdb commit.
  - Applies `member.remove`/`dataset.drop` before erase file removal.
  - File-parity semantics: existing compatible unowned datasets are adopted
    without reallocation, existing unowned same-name members are overwritten
    via `createOrReplace`, and non-empty datasets are preserved on erase via
    `expectEmptyOrSkip`.
  - Reports completed/failed/not-run helper operations on failure.
  - Ordinary USS-only transactions skip helper invocation entirely.
- Added `tests/test-rpmzds-m4.sh` covering:
  - helper manually staged plan/apply/verify/remove/drop with ZOAU `dls`/`mls`
    verification,
  - real RPM install into a temporary rpmdb adopting pre-existing unowned
    compatible PDS/PDSE containers, overwriting an existing unowned member,
    preserving a foreign sibling member, retrieving the ownership tag, and
    erasing (dropping the empty dataset; retaining the dataset with foreign
    member),
  - binary member content round-trip verified against expected size/SHA-256,
  - ordinary USS-only RPM install/erase with an invalid helper path proving no
    helper invocation.
- Preflight failure reporting leaves the package uninstalled and system
  unchanged.

---

## M5 — End-to-end MVP install/upgrade/erase — COMPLETE

**Goal:** Complete first-class dataset package lifecycle under RPM.

**Deliverables**
- Install into newly allocated package-owned datasets using role conventions.
- Install into pre-existing/shared datasets with `use` semantics; preserve
  existing attributes and foreign members.
- Upgrade:
  - replace owned members,
  - remove obsolete owned members after successful replacement,
  - preserve other packages'/foreign members,
  - handle changed member digests.
- Erase:
  - remove only last-owned RPM members,
  - never remove foreign/SMP/E members,
  - drop dataset only when RPM-owned, unreferenced, and safe.
- Basic rollback/cleanup of newly created datasets/members on failed apply
  (best effort; full backup/restore deferred).

**Exit criteria**
- [x] End-to-end tests pass for:
  1. single package install/erase,
  2. two packages sharing a PDS/PDSE and safe partial erase,
  3. pre-existing dataset `use` without deletion/attribute change,
  4. upgrade replacing/removing only owned members,
  5. conflict detection before mutation,
  6. failure injection without corrupting unrelated members or falsely
     committing package state.

**Status:** Complete. Added `tests/test-rpmzds-m5.sh` and verified:
- Two packages sharing a PDS/PDSE (provider `own`, consumer `use`):
  provider + consumer install; provider partial erase removes only provider
  member and keeps dataset; consumer erase removes its member and never drops
  `use`-owned dataset. Verified with ZOAU `dls`/`mls`.
- Pre-existing shared explicit DSN with `use`: install/erase preserves dataset
  and attributes; verified `dls -l` unchanged before/after install and erase.
- Upgrade package (PDSE/LOAD binary):
  - pre-existing compatible PDSE adopted,
  - changed member replaced and verified by size/SHA-256,
  - obsolete member removed,
  - new member installed and verified by size/SHA-256,
  - foreign sibling member preserved on upgrade and erase,
  - dataset retained on erase because foreign member remains.
- Conflict detection before mutation: second package claiming same member with
  conflicting content fails with `MEMBER_CONTENT_CONFLICT`, package not
  committed, original member digest unchanged.
- Failure injection: second member payload is a dangling symlink so first
  member write succeeds and second fails; transaction fails, package not
  committed, rollback removes newly created first member and drops newly
  created dataset.
- Best-effort rollback tracks only newly created members/datasets
  (`previousExists=false`, `allocated=true`); overwrite restore was added in M7.

---

## M6 — Query, verify, and hardening (MVP complete) — COMPLETE

**Goal:** Make dataset objects observable and verifiable through RPM tools.

**Deliverables**
- Query support (e.g. `rpm -q --dsn`) showing owned datasets/members.
- `rpm -V` integration:
  - missing dataset/member,
  - DSORG/DSNTYPE/RECFM/LRECL/BLKSIZE mismatch,
  - member size/digest mismatch,
  - distinguish foreign members in shared libraries.
- Error/concurrency hardening:
  - RACF/access errors, ENQ/EBUSY, ENOSPC, abends mapped cleanly,
  - staging/temp cleanup,
  - transaction lock + member ENQ interaction.
- Regression tests that no SMP/E CSI or command is touched.
- Documentation: schema, role profiles, naming conventions, ownership rules,
  operator behavior.

**Exit criteria**
- [x] MVP acceptance tests in the design document pass.
- [x] `rpm -V` detects dataset/member corruption and attribute mismatch.
- [x] RPM/SMP/E separation rules verified by tests and review.

**Status:** Complete (MVP complete).
- Added `rpm -q --dsn` query mode (`QUERY_FOR_ZDSN`) printing resolved datasets,
  role/scope/ownership, members, encoding, payload, size, digest; works for
  installed packages and `rpm -q --dsn -p <rpmfile>`.
- Added `rpm -V` dataset verification integration:
  - `missing   d DSN` for missing dataset,
  - `invalid   d DSN: reason` for attribute mismatch/query failure,
  - `missing   m DSN(MEMBER)` for missing owned member,
  - `corrupt   m DSN(MEMBER): reason` for size/digest mismatch,
  - `shared    m DSN(MEMBER) (owned by ...)` for other RPM package members,
  - `foreign   m DSN(MEMBER)` for unowned members.
- Extended helper `verify.member` text-mode normalization (strip FB padding per
  line) so text members verify against RPM payload size/SHA-256.
- Hardening: helper maps error codes and retries busy/deallocation errno 61;
  apply operations use isolated child processes; failed transaction rollback
  tracks created members/datasets (from M5).
- Added `tests/test-rpmzds-m6.sh` covering query, clean verify, foreign/shared
  reporting, corrupt/missing member, missing dataset, attribute mismatch,
  helper protocol errors (`UNSUPPORTED_OPERATION`, `ALREADY_EXISTS`,
  `MEMBER_CONFLICT`, skipped missing remove, `INVALID_REQUEST`), and fake SMP/E
  command shims proving no SMP/E command invocation.
- Added `dataset-rpm-operator-guide.md` documenting configuration, lifecycle,
  query/verify output, helper error handling, and SMP/E separation.

---

## Later / optional (not required for MVP core)

### M7 — Backup/rollback and upgrade migration (RPM-native) — COMPLETE
- Integrated backup of replaced members/datasets at transaction time.
- Rollback of failed or explicitly reverted transactions.
- Safe dataset attribute migration/reallocation policies during upgrade.
- Keeps RPM DB as sole control state.

**Status:** Complete.
- Added helper backup/export primitives:
  - `member.export` operation copies a dataset member to a USS backup file
    (`binary` exact or `text` normalized records);
  - `member.write`/`member.remove` accept optional `backup` path and export
    existing member content before overwrite/removal; responses report
    `backedUp`/`previousExists`.
- Added RPM transaction backup/rollback context:
  - creates transient `%_zds_backup_dir` transaction directory (default
    `/tmp/rpm-zds-backup-<tid>-<pid>`),
  - backs up overwritten/removed members before mutation,
  - tracks created/removed/overwritten members and created/dropped datasets,
  - rollback order: remove created members, drop created datasets, recreate
    dropped datasets with recorded allocation, restore backed-up members,
  - cleans backup files/dir after commit or successful rollback; retains/logs
    directory if rollback fails.
- Safe attribute migration on upgrade:
  - M3 planner emits `dataset.migrate` only for package-owned dataset with no
    other package references; shared-referenced migration fails with
    `DATASET_MIGRATION_CONFLICT`;
  - helper preflight verifies no foreign members before migration;
  - migration backs up old members, drops/reallocates dataset, restores members,
    then normal member replace/remove operations proceed;
  - rollback restores old dataset attributes and member content.
- Added `tests/test-rpmzds-m7.sh` covering:
  - successful attribute migration (4096 -> 8192) during upgrade with member
    replacement/new member and backup cleanup,
  - failed upgrade after migration + overwrite restores old dataset attributes
    and old member content, keeps v1.0 installed, cleans backups,
  - `member.export` binary round-trip.
- All M3–M6 regression suites continue to pass.

### M8 — Optional offline SMP/E interoperability adapter
- Import MCS/RELFILE metadata into an RPM manifest at build/import time.
- Optionally emit MCS/RELFILE from RPM metadata for separate SMP/E deployment.
- Namespaced optional metadata only; no live CSI access, no hidden SMP/E calls,
  no shared database, no change to core RPM transaction semantics.

### M9 — Optional enhanced conventions/lifecycle
- More role profiles and site root mapping if needed.
- Shared/system base dataset provider packages if needed.
- Compatibility aliases for legacy product LLQs.

---

## MVP definition of done

The MVP is complete at M6 when:

- A package can declare datasets/members via the versioned manifest.
- RPM allocates/uses datasets with convention-driven roles and allocation.
- Members install/upgrade/erase transactionally with RPM-recorded ownership.
- Shared PDS/PDSE members are last-owner-safe; foreign/SMP/E members untouched.
- `rpm -q` and `rpm -V` expose/verify dataset objects.
- All I/O uses generic zoslib dataset operations.
- RPM and SMP/E remain separate entities with separate databases and no
  interference.
