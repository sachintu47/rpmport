# M0 Specification — RPM First-Class Dataset Objects

Status: **Accepted — M0 complete**
Version: 1

This document is the normative M0 specification for the RPM dataset-object MVP.
It defines the manifest contract, naming conventions, ownership rules, helper
protocol, zoslib prerequisites, and RPM integration boundary.

Related documents:

- `dataset-rpm-mvp-design.md` — architectural rationale (background; M0 spec is normative)
- `dataset-rpm-milestones.md` — milestone plan

---

## 1. Scope and hard boundaries

### 1.1 First-class RPM objects

The MVP adds two RPM-owned object types:

- **dataset** — a z/OS sequential, PDS, or PDSE data set.
- **member** — a named member of a PDS/PDSE whose payload comes from an ordinary
  RPM payload file.

HFS/zFS content is not a new object type in v1. It is installed as ordinary USS
files by RPM's normal file model. Any future HFS/zFS target-root policy is
separate from the dataset schema.

### 1.2 RPM philosophy

RPM remains the package manager:

- RPM packages declare intent and own installed objects.
- RPM performs install, upgrade, erase, query, and verify.
- RPM records ownership in its own database.
- RPM package payload remains ordinary RPM cpio payload with RPM file digests
  and signatures.
- The dataset manifest is package metadata, not executable install policy.

### 1.3 Separation from SMP/E

RPM and SMP/E are independent package managers with independent databases.

- RPM must not read, write, reference, or update SMP/E CSI data.
- RPM must not invoke SMP/E commands (`GIMSMP`, RECEIVE, APPLY, ACCEPT, RESTORE,
  etc.) as part of normal transactions.
- RPM does not use SMP/E concepts, the CSI, or SMP/E commands to make ownership
  decisions. Dataset/member name collisions with existing objects follow normal
  RPM file replacement semantics (existing compatible datasets and same-name
  members are reused/overwritten and recorded as RPM-owned; unrelated sibling
  members are preserved).
- SMP/E concepts (FMID, SYSMOD, PTF, RELFILE, DISTLIB, SYSLIB, DDDEF, CSI zones,
  APPLY/ACCEPT) are not part of the core v1 manifest or transaction semantics.
- Any future SMP/E interoperability is an optional offline adapter that does not
  share control state or databases with RPM.

### 1.4 zoslib boundary

zoslib provides generic dataset operations only:

- allocate data set with attributes,
- query data set/member metadata,
- read/write/member enumerate/delete/rename,
- locking/ENQ and ISPF-safe member writes.

zoslib must contain no RPM manifest, ownership, package, FMID/SYSMOD, or SMP/E
policy.

---

## 2. Naming and role conventions

Convention over configuration: packages normally declare logical library roles,
not arbitrary data set names.

### 2.1 Default root and name forms

Default data set root qualifier: `PKG`.

- Package-scoped library:

  ```text
  PKG.<namespace>.<ROLE>
  ```

- Shared library:

  ```text
  PKG.<ROLE>
  ```

`<namespace>` is a 1–8 character z/OS qualifier chosen by the package (typically
a three-letter product prefix or short package identifier).

Examples:

```text
PKG.BRW.LOAD
PKG.BRW.AUTHLOAD
PKG.BRW.SAMP
PKG.LOAD
PKG.AUTHLOAD
PKG.SAMP
```

A site may override the root `PKG` globally in deployment policy. Individual
packages do not set the root in v1.

Optional FMID-based naming (`PKG.<FMID>.<ROLE>`) is not part of v1 core
convention. It may be introduced later as an explicit site policy or optional
interop convention without becoming RPM core semantics.

### 2.2 Standard roles and default allocation profiles

Role names are part of the convention and are also the logical library names
used by members unless a manifest supplies a distinct `id`.

Default allocation profiles are initial targets and may be adjusted by a global
site profile; packages override only when required.

| Role | Typical contents | DSORG | DSNTYPE | RECFM | LRECL | BLKSIZE | Space (CYL) | Dir blocks |
|---|---|---|---|---:|---:|---:|---|---:|
| `LOAD` | Load modules / program objects | PO | PDSE | U | 0 | 32760 | 20 / 10 | n/a |
| `AUTHLOAD` | APF-authorized load modules | PO | PDSE | U | 0 | 32760 | 20 / 10 | n/a |
| `SAMP` | Sample members | PO | PDS | FB | 80 | 27920 | 10 / 5 | 20 |
| `MAC` | Assembler macros | PO | PDS | FB | 80 | 27920 | 10 / 5 | 20 |
| `SRC` | Source members | PO | PDS | FB | 80 | 27920 | 10 / 5 | 20 |
| `OBJ` | Object modules | PO | PDS | FB | 80 | 27920 | 10 / 5 | 20 |
| `PROC` | JCL procedures | PO | PDS | FB | 80 | 27920 | 10 / 5 | 20 |
| `CNTL` | JCL/control cards | PO | PDS | FB | 80 | 27920 | 10 / 5 | 20 |
| `DATA` | Data/templates | PO | PDS | FB | 80 | 27920 | 10 / 5 | 20 |

Notes:

- `AUTHLOAD` is exactly 8 characters, within the qualifier limit.
- `directoryBlocks` is not used for PDSE (`LOAD`/`AUTHLOAD`).
- Sequential (`PS`) data sets are reserved for future schema extension; v1
  libraries are partitioned libraries because the MVP object is dataset
  members.
- Site policy may override default space/unit/SMS; explicit package allocation
  overrides are allowed by schema but expected to be exceptional.

### 2.3 Validation rules

- Total DSN length: 1–44 characters.
- Each qualifier: 1–8 characters; first character alphabetic or national
  (`A-Z`, `@`, `#`, `$`); remaining alphabetic, numeric, national, or hyphen.
- Canonical form is uppercase; lowercase input is rejected during build
  validation.
- Member names: 1–8 characters from `A-Z`, `0-9`, `@`, `#`, `$`.
- Role names must be from the standard role set.
- Member payload paths must be relative RPM payload paths without traversal.
- Semantic validation rejects invalid combinations, e.g. `PS` with member
  declarations, `directoryBlocks` on PDSE, invalid RECFM/LRECL combinations.

---

## 3. Manifest model

The package provides a versioned manifest (JSON). `rpmbuild` validates it,
normalizes defaults, and stores the normalized manifest in a new RPM header tag
(working name `RPMTAG_ZOS_DATASET_MANIFEST`).

The machine-readable schema is:

- `spec/zos-dataset-manifest.schema.json`
- Example: `spec/zos-dataset-manifest.example.json`

### 3.1 Libraries

A library declaration has:

- `role` (required) — standard role.
- `id` (optional) — logical reference used by members; defaults to `role`.
- `scope` — `package` (default) or `shared`.
- `ownership` — `own` or `use`.
  - default: `own` for `scope=package`,
  - default: `use` for `scope=shared`.
- `dsn` — explicit data set name.
  - allowed only for `ownership=use` (pre-existing/legacy data set),
  - never adopts ownership or permits attribute changes/deletion.
- `allocation` — optional overrides to the role default profile.

Resolved target DSN for convention-based libraries:

```text
scope=package -> PKG.<namespace>.<role>
scope=shared  -> PKG.<role>
explicit dsn  -> dsn (ownership=use only)
```

### 3.2 Members

A member declaration has:

- `library` — reference to library `id`/role.
- `name` — target member name.
- exactly one of:
  - `source` — z/OS data set/member specification beginning with `//`
    (for example `"//'SACHINT.TEST.COBOL(MEMA)'"`). The manifest is the single
    source declaration; patched rpmbuild snapshots the bytes into the SRPM and
    automatically stages the RPM payload file. No dataset `SourceN` line is
    used in the spec.
  - `payload` — relative RPM payload path for a member file already staged by
    normal build/`%install`.
- `encoding` (optional) — `binary` or `text`; default is payload/native
  treatment.

For a manifest-source member, the automatic staging path is:

```text
/usr/lib/zos/pkg-payload/<package-name>/<library-id>/<member-name>
```

Stored in the normalized manifest as a relative payload path:

```text
usr/lib/zos/pkg-payload/<package-name>/<library-id>/<member-name>
```

The package build automatically places the snapshot at that buildroot path and
adds it to the binary package file list; the spec does not need to copy it in
`%install` or list it in `%files`. `payload` remains available for packages
whose member files come from normal source tarballs/CI staging and are handled
by ordinary `%install` + `%files`.

Member payloads remain ordinary RPM files in an RPM-owned staging path. RPM's
normal file payload/digest/signature handling applies to them.

### 3.3 Reserved extensions

The v1 schema has no SMP/E fields. Future optional extensions must be namespaced,
ignored by core transaction logic, and must not alter RPM/SMP/E separation.

### 3.4 Spec file integration

The package source includes the manifest as a normal RPM source file and points
rpmbuild at it with a new built-in directive:

```spec
Source1: %{name}.dataset-manifest.json

%zos_dataset_manifest %{SOURCE1}
```

Rules:

- `%zos_dataset_manifest` is a patched-rpmbuild directive, not a scriptlet or
  shell macro. It is expanded during spec parsing and the referenced file is
  read/validated before building the binary package.
- The directive may appear once at top level for the main binary package in the
  MVP. Per-subpackage manifests are reserved for a later extension.
- The manifest file need not be installed into the package; its normalized
  contents are stored in `RPMTAG_ZOS_DATASET_MANIFEST`.
- Members using `members[].source` are snapshotted into the SRPM and
  automatically staged into the conventional buildroot path by patched rpmbuild;
  they are automatically included in the binary package file list.
- Members using `members[].payload` are ordinary payload files produced by
  `%install` and listed normally in `%files`, and are validated to exist and
  match the manifest path.
- No dataset allocation or member installation happens during `%install` or
  `%post`. Those occur only in the RPM transaction, driven by the manifest and
  ownership tags.
- Standard RPM `SourceN: //'DSN(MEM)'` dataset declarations are not used; all
  dataset/member source declarations live in the manifest.

Example manifest-only-source spec fragment:

```spec
Name: brw
Version: 1.0
Release: 1
Summary: Example z/OS dataset package
License: MIT
Source0: %{name}-%{version}.tar.gz
Source1: %{name}.dataset-manifest.json

%zos_dataset_manifest %{SOURCE1}

%description
Example z/OS dataset package.

%prep
%autosetup -n %{name}-%{version}

%build

%install
# No dataset-member copy needed; source members are staged by rpmbuild.

%files
# Source-derived dataset members are added to the package file list automatically.
```

### 3.5 Dataset sources in the manifest

Dataset/member sources are declared only in the manifest:

```json
{
  "schemaVersion": 1,
  "namespace": "BRW",
  "libraries": [
    { "role": "SRC" }
  ],
  "members": [
    {
      "library": "SRC",
      "name": "MEMA",
      "source": "//'SACHINT.TEST.COBOL(MEMA)'",
      "encoding": "binary"
    },
    {
      "library": "SRC",
      "name": "MEMB",
      "source": "//'SACHINT.TEST.COBOL(MEMB)'",
      "encoding": "binary"
    }
  ]
}
```

Semantics:

- During `rpmbuild -bs`, rpmbuild reads the manifest referenced by
  `%zos_dataset_manifest`, extracts each `members[].source` dataset/member via
  the generic zoslib dataset-copy backend (interim build wrapper: `cp-ds`) in
  exact-byte mode, and snapshots it as a normal source file in the SRPM.
- The deterministic snapshot filename/provenance representation is finalized in
  M2. Building from an SRPM uses the embedded snapshot and must not re-fetch a
  live dataset.
- A direct binary build (`rpmbuild -bb`) may fetch a missing dataset snapshot
  into the source/build area using the same backend and must log provenance; a
  clean reproducible build should come from the SRPM snapshot.
- Immediately before package file-list/header generation (after the normal
  `%install` phase), rpmbuild stages each source-derived member at the
  conventional payload path
  `usr/lib/zos/pkg-payload/<package-name>/<library-id>/<member-name>` and adds
  that file to the binary package file list. The packager does not need to call
  `cp-ds` in `%install` or list the member payload in `%files`.
- Source format defaults to exact member/sequential bytes. Text conversion, if
  required, is an explicit build/package transformation, not implicit source
  fetching.
- Dataset sources are build-time inputs only. They are not runtime RPM
  dependencies and are not fetched during package installation.
- `source` may name a different source member than the target `name`; the target
  member name always comes from `members[].name`.
- The manifest remains authoritative for target libraries, roles, ownership,
  allocation, and member names; `source` supplies bytes only.

---

## 4. Ownership and transaction semantics

### 4.1 Ownership terminology

- **Dataset owner** — an RPM package recorded as owning the dataset container.
- **Member owner** — an RPM package recorded as owning a specific
  `(dataset, member)` object.
- **Foreign object** — a dataset or member not owned by any installed RPM
  package (for example, manually created or SMP/E-managed).

### 4.2 Install and preflight

Before any mutation, RPM plans the transaction using only RPM-owned state:

1. Resolve logical libraries to actual DSNs from manifest + site root.
2. Validate naming/allocation rules.
3. Determine dataset disposition:
   - `own`: create if absent; if present and unowned/foreign, adopt it if
     compatible with the declared attributes, otherwise fail with
     `ATTRIBUTE_MISMATCH`; if RPM-owned by the same package, check compatibility;
     if RPM-owned by another package, fail with `DATASET_OWNERSHIP_CONFLICT`.
   - `use`: dataset must exist (or be created by another package in the same
     transaction) and must satisfy declared/checked attributes; never change
     its attributes.
4. Check member ownership:
   - creating a member owned by another RPM package with conflicting content is
     a conflict; identical content may be co-owned,
   - an existing unowned/foreign same-name member is overwritten and becomes
     RPM-owned, following normal RPM file replacement semantics,
   - replacing a member owned by the same package on upgrade is allowed.
5. Compute obsolete members on upgrade and last-owner removals on erase.

All preflight failures occur before dataset/member mutation.

### 4.3 Shared PDS/PDSE rules

- Multiple RPM packages may own different members of the same PDS/PDSE.
- A member is removed on erase/upgrade only if no other installed RPM package
  owns that member.
- Foreign/unowned members are never modified or removed.
- A `shared` container with `ownership=use` is never deleted by RPM.
- A shared container with `ownership=own` is deleted only if no other RPM
  reference remains and no foreign/unowned members remain. Default convention
  for shared containers is `use`.

### 4.4 Failure handling

- Preflight mutation failures leave datasets/members unchanged.
- During apply, operations report per-object status.
- On failure, RPM best-effort undoes members/datasets it created in the current
  transaction; full backup/restore of overwritten members is deferred to M7.
- RPM must not commit package state if required dataset/member operations fail.

### 4.5 Installed ownership record

The package header stores the logical manifest for provenance/upgrade/erase.
Because the target root/DSN is resolved at install time, the installed RPM
record must also capture the resolved actual DSNs and member ownership so that
erase/verify do not depend on future configuration changes.

Working tags:

- `RPMTAG_ZOS_DATASET_MANIFEST` — immutable normalized logical manifest from
  the package build.
- `RPMTAG_ZOS_DATASET_OWNERSHIP` — resolved installed ownership written by RPM
  transaction integration before rpmdb commit.

Implemented ownership tag layout (schemaVersion 1, canonical JSON string):

```json
{
  "schemaVersion": 1,
  "root": "PKG",
  "libraries": [
    {
      "library": "SRC",
      "role": "SRC",
      "scope": "package",
      "ownership": "own",
      "dsn": "PKG.BRW.SRC",
      "allocation": {
        "dsorg": "PO", "dsntype": "PDS", "recfm": "FB",
        "lrecl": 80, "blksize": 27920, "directoryBlocks": 20,
        "space": { "unit": "CYL", "primary": 10, "secondary": 5 }
      },
      "members": [
        {
          "name": "TESTMEM",
          "payload": "usr/lib/zos/pkg-payload/brw/SRC/TESTMEM",
          "encoding": "binary",
          "digest": "sha256-hex",
          "size": 2060
        }
      ]
    }
  ]
}
```

`encoding` is optional (`binary`/`text`), and `digest`/`size` are optional
captured RPM file metadata. Both tags remain in the single RPM database.

---

## 5. Helper protocol

The helper is an RPM-side executable linked with dataset-enabled zoslib. It
performs only requested low-level operations; RPM supplies all ownership and
ordering policy.

### 5.1 Envelope

Request (stdin JSON):

```json
{
  "protocolVersion": 1,
  "action": "plan | apply | verify",
  "transactionId": "optional-opaque-id",
  "operations": [
    { "id": "op1", "op": "dataset.allocate", "...": "..." }
  ]
}
```

Response (stdout JSON):

```json
{
  "protocolVersion": 1,
  "status": "ok | error | partial",
  "results": [
    {
      "id": "op1",
      "status": "ok | error | skipped",
      "errorCode": "optional-stable-code",
      "message": "optional diagnostic",
      "data": {}
    }
  ]
}
```

### 5.2 Operations

- `dataset.query` — inspect existence/attributes (no mutation).
- `dataset.allocate` — allocate with explicit resolved attributes and
  precondition (`expectAbsent`, or explicit existing-compatible check flag).
- `member.query` — inspect existence/metadata.
- `member.write` — write/replace member from payload path according to explicit
  precondition supplied by RPM (`expectAbsent` or `replaceExisting`).
- `member.remove` — remove member; explicit missing behavior (`ignore`/`error`).
- `dataset.drop` — remove dataset; caller supplies explicit precondition; helper
  refuses if not empty unless explicitly directed and supported.
- `verify.dataset` — check attributes/existence.
- `verify.member` — check existence and content digest/size.

`action=plan` performs read-only checks. `action=apply` executes operations.
`action=verify` performs read-only verification.

Stable error codes at minimum:

```text
INVALID_REQUEST
UNSUPPORTED_OPERATION
NOT_FOUND
ALREADY_EXISTS
ATTRIBUTE_MISMATCH
MEMBER_CONFLICT
ACCESS_DENIED
BUSY
NO_SPACE
IO_ERROR
UNSUPPORTED
INTERNAL_ERROR
```

The helper never reads rpmdb, never decides ownership, and never invokes SMP/E.

---

## 6. zoslib prerequisites and gaps

Target baseline: `ds_posix` branch with `libzoslib_ds` and metaldio-backed
dataset/member operations.

Existing capabilities to use:

- POSIX dataset/member open/read/write/lseek/stat/metadata,
- PDS/PDSE directory/member enumeration and delete/rename paths,
- member write path with ENQ/ISPF behavior,
- `dsio_allocate_dataset()` / `dsio_alloc_opts_t` for basic allocation,
- error mapping and abend guarding.

Generic gaps to confirm/close in M1:

1. Allocation options currently cover type, RECFM, LRECL, BLKSIZE, primary,
   secondary. Add generic optional fields needed by the role profiles:
   `directoryBlocks`, optional `volser`, optional SMS classes
   (`dataclass`/`storageclass`/`managementclass`), and possibly unit (TRK/CYL).
2. Path-based metadata/attribute query that does not require an open member fd
   for every check (DSORG/DSNTYPE/RECFM/LRECL/BLKSIZE/existence).
3. Reliable generic member list/exists/delete API surface for helper use if
   existing POSIX/VFS operations are insufficient or not stable enough.
4. Confirm PDSE allocation and member write semantics for READY program objects
   supplied as prebuilt bytes (no link-edit inside RPM/helper).
5. Confirm stable error codes/errno mapping for RACF denial, ENQ busy, missing
   member/dataset, no space, and abends.

Any additions must be generic dataset primitives, documented in zoslib, with no
RPM/SMP/E policy.

---

## 7. RPM integration decision

For the MVP, use a **small built-in RPM transaction integration module plus the
external helper process**, not the RPM plugin framework:

- The current port builds with `-DENABLE_PLUGINS=OFF`.
- Transaction planning needs access to RPM headers, installed package state,
  transaction elements, and commit ordering.
- The helper process keeps all zoslib/dataset I/O out of RPM's main process and
  gives a stable JSON boundary.
- The integration should be isolated behind a narrow internal interface so it
  can be moved behind a plugin later if desired.

RPM owns: manifest parsing/header tags, naming/role resolution, ownership
planning, conflict rules, transaction ordering, installed ownership recording,
query/verify integration.

Helper owns: zoslib calls and per-operation execution only.

---

## 8. Resolved M0 decisions

The following decisions are accepted as the M0 baseline for M1/M2 implementation:

| ID | Decision | Resolution |
|---|---|---|
| D1 | Standard role list and default allocation profiles | Accepted as listed in section 2.2. Site policy may override defaults globally; package-level `allocation` overrides are allowed but exceptional. |
| D2 | Root qualifier and naming forms | Accepted: default root `PKG`; package scope `PKG.<namespace>.<ROLE>`; shared scope `PKG.<ROLE>`. `namespace` is required in v1. A site may override the root globally; packages cannot set the root in v1. |
| D3 | Shared container ownership | Default for `scope=shared` is `ownership=use`. Explicit `ownership=own` is allowed for a provider/base package, but deletion remains conservative per section 4.3 (no references and no foreign members required). |
| D4 | Explicit `dsn` escape hatch | Allowed only with `ownership=use` and `scope=shared`. It never adopts ownership, changes attributes, or permits deletion. |
| D5 | Installed ownership records | Accepted: two tags in the single RPM database: immutable logical manifest tag (`RPMTAG_ZOS_DATASET_MANIFEST`) and resolved installed ownership tag (`RPMTAG_ZOS_DATASET_OWNERSHIP`). |
| D6 | zoslib generic capability gaps | Accepted as listed in section 6; additions must remain generic dataset primitives with no RPM/SMP/E policy. |
| D7 | RPM integration point | Accepted for MVP: small built-in RPM transaction integration module plus external helper process. Plugin support is not required and remains optional/deferred for non-core extensions. |
| D8 | HFS/zFS files | Ordinary USS files handled by RPM's normal file model; not part of the v1 dataset schema. |
| D9 | SMP/E boundary | RPM and SMP/E remain separate entities with separate databases; no CSI access and no SMP/E command invocation. Dataset/member name collisions follow normal RPM file replacement semantics; unrelated sibling members are preserved and non-empty datasets are retained on erase. |
| D10 | Dataset source declaration | Lives only in `members[].source` in the manifest. Standard `SourceN: //...` dataset lines are not used. Patched rpmbuild snapshots sources into the SRPM and auto-stages/auto-includes source-derived member payloads. |

### M0 artifact checklist

- [x] Normative M0 specification (this document)
- [x] Machine-readable v1 manifest schema: `spec/zos-dataset-manifest.schema.json`
- [x] Example manifest: `spec/zos-dataset-manifest.example.json`
- [x] Milestone plan: `dataset-rpm-milestones.md`
- [x] Schema/example Draft 2020-12 JSON Schema and semantic validation recorded
- [x] Open decisions resolved (D1-D10)

### M0 validation note

The schema and example pass Draft 2020-12 JSON Schema validation via
`spec/validate_manifest.py` (using `jsonschema` and `rpds-py`). The example also
satisfies the v1 semantic constraints (roles, naming patterns, member source or
payload references, and library scope/ownership rules). Schema validation can be
wired into the M2 build/test path.
