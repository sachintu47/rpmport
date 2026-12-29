# RPM Dataset Objects — MVP Design

> **Status:** Design background. The normative MVP contract and accepted M0
> decisions are in `dataset-rpm-m0-spec.md`; the milestone plan is in
> `dataset-rpm-milestones.md`.

## Decision

Use **option 2: an explicit dataset manifest with an execution helper**, but do
**not** implement it as `%post` scriptlets.

For the MVP:

- The package declares datasets and members in a versioned manifest.
- `rpmbuild` carries the normalized manifest in the RPM header.
- RPM's transaction logic plans dataset operations and records ownership.
- An RPM transaction plugin/native hook invokes a helper during the transaction.
- The helper uses zoslib for allocation and dataset/member I/O.

This is first-class because RPM knows the dataset objects before the transaction,
records who owns them, orders their install/upgrade/erase, verifies them, and
refuses conflicting operations. The helper is only an execution backend, not the
source of package policy.

Do **not** use a virtual `/zos/dsn` payload namespace for the MVP.

---

## Why not `/zos/dsn` yet

A virtual namespace looks attractive because ordinary RPM file extraction would
flow through zoslib's POSIX interposition. However:

1. **Paths cannot carry z/OS allocation metadata.** DSORG, PDS vs PDSE, RECFM,
   LRECL, BLKSIZE, space, directory blocks, VOLSER, and SMS classes do not fit
   in a POSIX pathname. zoslib would either auto-allocate with defaults or RPM
   would need a side channel anyway.
2. **Directory ownership does not match PDS/PDSE ownership.** A shared PDS/PDSE
   is a container whose members may be owned by different packages. Normal RPM
   directory removal and file-conflict rules are directory/tree-oriented, not
   member-oriented.
3. **Dataset objects differ from files.** A dataset can exist with no members,
   have attributes that must be checked before any write, and outlive a single
   package. A path-only model conflates the dataset object with its members.
4. **Existing datasets need different policies.** "Create and own", "use an
   existing dataset", "add members to a shared library", and "upgrade my own
   dataset" are distinct transaction operations.
5. **Payload path leakage.** Encoding `//'HLQ.PDS(MEMBER)'` into `FILENAMES`
   exposes special paths to rpm2cpio, verify, relocation, globbing, and
   third-party tooling that expects normal POSIX paths.

A `/zos/dsn` namespace can be added later as a presentation/interoperability
layer derived from the manifest if users want it. It should not be the
authoritative package model.

---

## Component boundary

```text
zoslib
  - POSIX dataset/member layer (open/read/write/stat/close, metadata)
  - generic parameterized dataset allocation API
  - member enumeration/delete and dataset existence/attribute queries
  - member read/write, ISPF stats, ENQ, metadata as those facilities land
  - no RPM, package, ownership, or SMP/E policy

RPM (rpmport patches/plugin)
  - manifest -> header tag at build time
  - transaction planning and ordering
  - dataset/member ownership and conflict rules
  - shared-library member ownership
  - rpm -q / rpm -V integration
  - rollback/SMP/E metadata and state in later phases
  - invokes helper with a stable protocol

dataset helper (RPM-side, linked against dataset-enabled zoslib)
  - executes one planned operation at a time
  - preflight, allocate, install member, remove member, remove dataset, verify
  - idempotent, structured JSON in/out
  - no package database; RPM owns all policy and state
```

The helper must not decide ownership, deletion policy, dependency ordering, or
APPLY/ACCEPT state. Those belong to RPM.

### zoslib baseline required before the MVP

The design is deliberately written against the *capabilities* the helper needs,
not a specific zoslib branch. At the time of writing, the dataset context
document describes a `zoslib_ds_posix` branch with `libzoslib_ds`, metaldio,
`dsio_alloc_opts_t`/`dsio_allocate_dataset()`, staging directories, openat,
rename/unlink, ISPF statistics, and ENQ support. The checked-out `zopen2`
zoslib implementation is narrower: dataset I/O is always compiled in but
disabled unless `ZOSLIB_DATASET_SUPPORT=YES`; it provides
`include/zos-datasetio.h` / `src/zos-datasetio.c` with open/read/write/lseek/
stat/mkstemp, metadata getters, and name parsing. In that tree:

- `allocate_dataset()` is hardcoded to a `//'DSN'` PDS/PDSE, PO, FB/80,
  100/10 TRK allocation; it has no parameterized DCB/space/DSNTYPE options.
- `open_dataset()` does not create non-member sequential datasets (`O_CREAT`
  rejected), and PDS/PDSE member directory operations (`opendir`/`readdir`,
  member list/delete/rename) are not implemented.
- ISPF statistics and metaldio/ENQ support are absent (ISPF was removed from
  this implementation and deferred).
- `writev`/`readv` on dataset descriptors return `ENOSYS`; there is no
  `libzoslib_ds` split.

Therefore the MVP has a prerequisite: either target the `zoslib_ds_posix`
branch described in the context document, or add the generic missing dataset
primitives to zoslib (allocation options, dataset attribute/existence query,
member enumerate/delete/write, and whatever locking/statistics policy is
needed). Those are generic dataset operations, not RPM/SMPE logic. In
particular, parameterized allocation (DSORG, PDS/PDSE, RECFM, LRECL, BLKSIZE,
space, directory blocks, optional VOLSER/SMS) must be a zoslib API before the
helper can honor manifest attributes without bypassing zoslib.

---

## Package model

### Authoring input

A package source contains a versioned manifest, for example
`dataset-manifest.json`. `rpmbuild` validates it and encodes it into the RPM
header as a new tag, e.g.:

```text
RPMTAG_ZOS_DATASET_MANIFEST  (string, versioned JSON)
```

The header copy is authoritative. The manifest does not need to be installed as
a file, and erase/upgrade must work from the installed header alone.

The first version should be deliberately small:

```json
{
  "version": 1,
  "datasets": [
    {
      "dsn": "HLQ.PROD.LOAD",
      "disposition": "own",
      "org": "PO",
      "dsntype": "LIBRARY",
      "recfm": "U",
      "lrecl": 0,
      "blksize": 32760,
      "space": { "primary": 20, "secondary": 10, "unit": "CYL" },
      "dirblks": 20
    }
  ],
  "members": [
    {
      "dataset": "HLQ.PROD.LOAD",
      "member": "MOD1",
      "payload": "usr/lib/zos/pkg-payload/myproduct/MOD1",
      "encoding": "binary",
      "sha256": "..."
    }
  ]
}
```

Rules:

- Dataset names and member names are canonicalized to z/OS uppercase at build
  time; invalid names are rejected by `rpmbuild`.
- Member payloads are ordinary package payload files in an RPM-owned private
  staging directory. This keeps rpm2cpio, signatures, and payload digests
  standard. Streaming member bytes directly from the cpio archive can be a later
  optimization.
- `dataset` entries describe dataset-level objects. `members` entries map
  package payload files to member objects.
- Sequential datasets may use a member-like payload entry with no member name
  in a later revision; the MVP can start with PDS/PDSE members plus optional
  preallocated sequential datasets.
- Unknown fields are rejected for version 1 unless under a future extension
  namespace, so metadata errors fail at build time.

### Dataset disposition

Keep the ownership intent explicit:

- `own`: the package is responsible for creating the dataset if absent and may
  remove it according to erase policy. On upgrade, this package may own
  attribute changes.
- `use`: the dataset must already exist, or be created by another package in
  the same transaction, and must match the declared attributes. The package
  never deletes the dataset.

For the MVP, `own` with an existing dataset that is not owned by this package
is a transaction error unless an explicit future "adopt" operation is added.
That avoids silently taking ownership of an unrelated dataset.

### Attributes in the MVP

Must be represented:

```text
DSN, DSORG (PS/PO), PDS vs PDSE (dsntype), RECFM, LRECL, BLKSIZE,
primary/secondary space + unit, directory blocks
```

Store VOLSER/SMS fields in the manifest schema if supplied, but allow them to be
optional. Some environment-specific SMS fields may be ignored or resolved by
the helper; if a declared value cannot be honored, fail or warn explicitly
rather than silently using defaults.

---

## Ownership model

Ownership is tracked at two levels:

1. **Dataset records**: dataset-level owner/reference and attributes.
2. **Member records**: `(dataset, member) -> package` ownership.

Required semantics:

- Multiple packages may own different members in one shared PDS/PDSE.
- A package that only uses a shared dataset (`use`) does not own the dataset.
- A member may not silently be owned by two packages with different content.
  The MVP should treat that as a transaction conflict. Co-ownership of
  byte-identical content can be allowed later or immediately with digest
  equality.
- On erase, a member is removed only from the erasing package's manifest and
  only if no other installed package still owns that member.
- A dataset is removed only if the erasing package owns it, no other package
  references or owns it, and no unowned members would be lost. Default erase
  policy is conservative: never delete a dataset that existed before the package
  or is still shared.
- Never remove unrelated members from a shared PDS/PDSE.

For the MVP, ownership can be discovered by querying installed package headers
containing the manifest tag. That avoids an rpmdb schema change and is adequate
for small package counts. A dedicated rpmdb index can replace the scan later
without changing package semantics.

The ordinary RPM file list continues to own only the staging/payload files, not
the dataset members as POSIX paths.

---

## Transaction model

The helper must be driven by RPM transaction hooks, not scriptlets. The current
port has `-DENABLE_PLUGINS=OFF`; the MVP must either enable/build a built-in
transaction plugin or add a small z/OS hook in the RPM transaction/fsm path.
Plugin hooks are preferred to keep policy separable.

Conceptual phases:

1. **Plan/preflight (before modifying the system)**
   - Parse installed and incoming manifests.
   - Resolve own/use relationships and shared member ownership.
   - Check conflicts, last-owner calculations, prerequisites, and dataset
     compatibility.
   - Ask the helper for dry-run feasibility: RACF access, existence, attributes,
     allocation capacity, member conflicts.
   - Fail the transaction before changing datasets if planning fails.

2. **Prepare**
   - Ensure package payload files are available (the ordinary RPM file phase).
   - Allocate package-owned datasets before installing members.
   - For upgrades, verify the existing dataset is owned by the package and
     compatible, or explicitly define the supported attribute-migration rule.

3. **Apply**
   - Install/replace only the members declared in this package's manifest.
   - Write through zoslib member operations so ENQ/ISPF statistics behavior is
     preserved.
   - Preserve unrelated members.
   - Record dataset/member ownership in the new package header (already present
     in the manifest tag) before rpmdb commit.

4. **Verify**
   - Check that allocated datasets exist with matching attributes and that
     installed members exist and match declared digests/sizes.
   - Run before rpmdb commit where practical.

5. **Erase/upgrade cleanup**
   - On upgrade, remove obsolete members owned by the old package only after the
     new members are successfully installed and no other package owns them.
   - On erase, remove last-owned members, then remove the dataset only when the
     conservative deletion rules allow it.
   - Remove ordinary payload files through normal RPM file handling.

6. **Failure handling for the MVP**
   - On failure before mutation, make no dataset changes.
   - On failure during apply, report the exact completed/remaining operations.
   - Undo newly created datasets/members where safe; full atomic rollback of
     overwritten members is deferred to the backup/rollback phase.

Locking/serialization should prevent concurrent transactions from racing on
dataset/member ownership. Use the RPM transaction boundary plus zoslib's
member-level ENQ; do not add ownership policy to zoslib.

---

## Verification and queries

Minimum first-class behavior:

- `rpm -q --dsn` (or equivalent custom query) lists dataset and member ownership
  from installed headers.
- `rpm -V` invokes dataset verification through the helper:
  - missing dataset/member,
  - DSORG/PDS/PDSE/RECFM/LRECL/BLKSIZE mismatch,
  - member size/checksum mismatch,
  - dataset owned by the package unexpectedly missing.
- Verification must distinguish modified members from members owned by another
  package in a shared library.

A small `dsverify` helper mode is useful for development, but `rpm -V`
integration is part of making dataset objects first-class.

---

## Helper protocol

The helper should be a non-interactive executable with versioned JSON requests
and responses, e.g. actions:

```text
preflight   validate operation against current system
allocate    create dataset with declared DCB/allocation
write       install/replace one member from a payload file
remove      remove one member
drop        remove one empty dataset
verify      check dataset/member metadata and content
list        inspect dataset/member metadata (diagnostics)
```

Three modes are useful:

- `plan`: no mutations; returns per-operation feasibility and current state.
- `apply`: executes a single planned operation; idempotent where safe.
- `verify`: read-only checks.

The RPM side owns the operation list and ordering. The helper receives explicit
dataset/member identifiers and parameters; it must not infer package ownership
or decide to remove shared objects.

---

## MVP scope

In scope:

- Manifest validation and RPM header storage.
- Package-owned dataset allocation (PS/PDS/PDSE) with core attributes.
- Use-of-existing dataset declaration with attribute compatibility checks.
- Member install, replace, and erase from package payload.
- Dataset/member ownership in installed RPM headers.
- Shared PDS/PDSE member ownership and last-owner-safe removal.
- Upgrade handling for package-owned members and conservative obsolete-member
  removal.
- Preflight checks and clear failure reporting.
- Basic `rpm -q` and `rpm -V` integration.
- Helper-backed implementation using zoslib APIs only, after the required
  generic zoslib allocation/member-operation primitives are available.

Explicitly deferred:

- SMP/E FMID/SYSMOD/PTF metadata and prerequisites.
- APPLY/ACCEPT state.
- Backup/restore and full rollback of overwritten members.
- Dataset attribute migration/reallocation during upgrade (MVP should reject
  incompatible owned-dataset changes unless a safe explicit operation is added).
- Automatic adoption of pre-existing datasets.
- `/zos/dsn` virtual namespace and direct cpio-to-dataset streaming.
- Special users/groups/RACF profile management beyond what zoslib surfaces.

---

## Evolution after the MVP

1. **Harden the ownership/transaction model** with a dedicated rpmdb index if
   header scans become insufficient, and add explicit dataset attribute upgrade
   policies.
2. **Add backup/restore primitives** owned by RPM, using zoslib member I/O and
   dataset allocation to create backup libraries/members.
3. **Add optional SMP/E-style metadata** in a versioned extension block:
   FMID/SYSMOD/PTF, prerequisites/co-requisites, APPLY/ACCEPT state,
   backup/rollback. Keep this entirely in RPM/helper policy, never in zoslib.
4. **Optionally add `/zos/dsn`** as a derived namespace/view once the object
   model is stable, if users need path-oriented tooling. It must still be backed
   by manifest/allocation metadata rather than auto-allocation defaults.

---

## Acceptance tests for the MVP

1. Build a package with a manifest; verify manifest is in the header and malformed
   manifests fail at build time.
2. Install into an empty system: dataset is allocated with exact attributes and
   members are installed.
3. Install a second package adding members to the same PDS/PDSE; erase the second
   package and confirm only its members are removed.
4. Erase the dataset-owning package while another package still shares the
   library; confirm the dataset is retained.
5. Reinstall/upgrade replacing an owned member; confirm unrelated members remain
   and obsolete owned members are removed safely.
6. Attempt to install a mismatched `use` dataset or a conflicting member; confirm
   preflight fails before mutation.
7. `rpm -V` detects missing/modified members and dataset attribute mismatches.
8. Failure injection during helper apply reports completed operations and does
   not corrupt unrelated members or leave a falsely committed package.
