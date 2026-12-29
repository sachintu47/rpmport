# RPM z/OS Dataset Objects — Operator Guide

This guide summarizes the operator-visible behavior of RPM dataset objects
after M6 (MVP complete). Normative schema and ownership rules remain in
`dataset-rpm-m0-spec.md`.

## Configuration

- `%_zds_root` — dataset root qualifier; default `PKG`.
- `%_zds_helper` — path to `rpmzds-helper`; default is the installed bindir
  helper (`LIBRPMALIAS_EXECPATH/rpmzds-helper`) or `RPM_ZDS_HELPER` env var.

Package-owned DSNs resolve to:

```text
<root>.<namespace>.<ROLE>
```

Shared DSNs resolve to:

```text
<root>.<ROLE>
```

Explicit DSNs are permitted only for `scope=shared, ownership=use`.

## Install / upgrade / erase behavior

- `ownership=own`:
  - absent dataset -> allocate using role defaults or manifest overrides;
  - existing compatible unowned dataset -> adopt/reuse;
  - existing compatible RPM-owned dataset -> reuse; incompatible attributes
    fail with `ATTRIBUTE_MISMATCH`;
  - existing dataset owned by another RPM package -> `DATASET_OWNERSHIP_CONFLICT`.
- `ownership=use`:
  - dataset must exist; RPM never allocates, changes attributes, or drops it.
- Members:
  - same-name unowned/foreign member -> overwritten and RPM-owned, like a file;
  - member owned by another package with identical content -> co-owned;
  - member owned by another package with different content ->
    `MEMBER_CONTENT_CONFLICT`;
  - unrelated sibling members are preserved.
- Erase:
  - removes only members owned by the package with no remaining RPM owner;
  - drops a dataset only if RPM-owned, unreferenced, and empty after removals;
  - if foreign members remain, removes owned members and retains the dataset;
  - `ownership=use` datasets are never dropped.
- Failed transactions roll back newly created members and datasets (best
  effort). Restoring overwritten content is deferred to M7.

## Query

List datasets/members declared by an installed package:

```sh
rpm -q --dsn <package>
```

Inspect an RPM file without installing:

```sh
rpm -q --dsn -p <package.rpm>
```

Output includes each resolved DSN, role/scope/ownership, and each member name,
encoding, payload path, size, and recorded digest.

## Verify

Verify normal RPM files plus dataset objects:

```sh
rpm -V <package>
```

Dataset verification output uses explicit line prefixes:

```text
missing   d DSN                         dataset does not exist
invalid   d DSN: <reason>               attribute mismatch/query error
missing   m DSN(MEMBER)                 owned member is missing
corrupt   m DSN(MEMBER): <reason>       member size/digest mismatch
shared    m DSN(MEMBER) (owned by ...)  member owned by another RPM package
foreign   m DSN(MEMBER)                 unowned member in dataset
```

`shared` and `foreign` lines are informational and do not fail verification;
missing/corrupt/invalid objects return non-zero.

## Helper protocol and error handling

`rpmzds-helper` accepts JSON protocol version 1 on stdin and writes a JSON
response on stdout. Actions are `plan`, `apply`, and `verify`. Operations are
`dataset.query`, `dataset.allocate`, `member.query`, `member.write`,
`member.remove`, `dataset.drop`, `verify.dataset`, and `verify.member`.

Stable helper error codes include:

```text
INVALID_REQUEST, UNSUPPORTED_OPERATION, NOT_FOUND, ALREADY_EXISTS,
ATTRIBUTE_MISMATCH, MEMBER_CONFLICT, ACCESS_DENIED, BUSY, NO_SPACE,
IO_ERROR, INTERNAL_ERROR, NOT_RUN
```

The helper retries transient z/OS dataset-busy/deallocation errors (`errno` 61)
and maps access, ENQ/busy, no-space, missing-object, and I/O failures to the
codes above. Apply operations run in isolated helper child processes to avoid
descriptor/ENQ leakage between operations.

## SMP/E separation

- RPM does not read or write SMP/E CSI datasets.
- RPM does not invoke `GIMSMP`, `RECEIVE`, `APPLY`, `ACCEPT`, `RESTORE`, or
  other SMP/E commands.
- Unrelated dataset members are preserved; non-empty datasets are retained on
  erase. Name collisions follow normal RPM file replacement semantics as
  documented above.
