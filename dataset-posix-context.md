# zoslib POSIX Dataset Support — Context for RPM Work

This document summarizes the dataset/POSIX work implemented in the
`zoslib_ds_posix` branch. It is intended as integration context for RPM and
dataset packaging work.

## Scope

zoslib provides **opt-in POSIX interposition for z/OS datasets**:

```text
//'HLQ.SEQ.DATA'       -> sequential dataset as a file
//'HLQ.PDS'            -> PDS/PDSE root as a directory
//'HLQ.PDS(MEMBER)'    -> PDS/PDSE member as a file
```

Dataset support is isolated in `libzoslib_ds`; core `libzoslib` contains no
dataset-specific symbols.

## Enabling dataset support

### Tool build

The tool build must define:

```text
ZOSLIB_OVERRIDE_CLIB=1
ZOSLIB_OVERRIDE_CLIB_DATASET=1
```

and link dataset-enabled zoslib:

```text
-lzoslib_ds -lzoslib ...
-lbpamiosvcs -lbpamiocore
```

The zoslib port buildenv supports opt-in through:

```sh
export ZOPEN_ZOSLIB_DATASET=1
```

For coreutils, `cat.c` and `cp.c` must keep the native `//` bypass disabled:

```c
#if defined(__MVS__) && !defined(ZOSLIB_OVERRIDE_CLIB_DATASET)
```

Otherwise coreutils forks `/bin/cat` or `/bin/cp` before reaching zoslib.

### Runtime

```sh
export ZOSLIB_DATASET_SUPPORT=YES
```

With dataset support disabled, `//...` paths retain their normal LE behavior.

### metaldio

Build and install metaldio and make its headers/libraries visible:

```sh
export METALDIO_HOME=/path/to/metaldio
```

metaldio is used for PDS/PDSE member directory operations, BPAM/STOW member
writes, ISPF statistics, and EDSCB/ENQ cooperation. It is linked only into
`libzoslib_ds`.

## Implemented POSIX behavior

### Open/close and file I/O

Interposed for dataset paths:

```text
open, openat, creat, close
read, write, lseek, pread/pwrite paths where applicable
readv, writev
dup, dup2, fcntl(F_DUPFD)
fsync, fdatasync
```

`openat()` resolves relative members under a staged PDS directory and maps
them back to `//'PDS(MEMBER)'`. Native `openat()` is tried first; on TFS
failure (`/tmp` path limitation), zoslib falls back to an equivalent path
open via `/proc/self/fd/<dirfd>/<name>` or a direct path, and removes the
zero-length file left by a failed TFS create.

### Metadata

```text
stat, fstat, lstat, fstatat
access
truncate, ftruncate
```

PDS/PDSE roots appear as directories (`0755`); members/sequential datasets
appear as regular files (`0666`). Mode bits are presentation only; RACF
controls real access.

Dataset metadata is obtained through:

```text
IGGCSI00 catalog search
OBTAIN (SVC 27) VTOC/DSCB read
LE fldata fallback
metaldio member statistics
```

Metadata lookups are cached briefly (2-second TTL) in `stat`.

### Directory operations

```text
opendir, readdir, closedir, dirfd, fdopendir
```

PDS/PDSE members are represented through a real staging directory with one
placeholder file per member. `fdopendir` uses `fchdir`/`opendir(".")` and
registers descriptor aliases for `fstatat`.

### Rename/unlink/remove

```text
rename   -> VFS policy / LE native rename for dataset-to-dataset
remove   -> LE remove
unlink   -> LE remove
```

`sed -i`-style flows are supported through a virtual temp-file map:

```text
temp file created in /tmp
rename(temp, //'PDS(MEMBER)') -> copy staging content to member
```

Backup member names map to a valid member suffix (`$BA`), e.g. `M2` backup
becomes `M2$BA`.

### Allocation and creation

`O_CREAT` on missing datasets auto-allocates using dtouch-like defaults:

```text
sequential dataset -> PS, defaults
PDS/PDSE parent    -> PDSE, defaults
```

Public allocation API:

```text
dsio_alloc_opts_t
dsio_allocate_dataset()
```

Supported allocation settings are intentionally minimal:

```text
type, recfm, lrecl, blksize, primary/secondary space,
directory blocks, volume/SMS-related fields where supplied
```

Existing datasets are never truncated by explicit allocation and return
`EEXIST`.

### Member writes and ISPF statistics

PDS/PDSE member writes:

1. Capture existing ISPF/PDSE member stats before opening for write.
2. Take the `SPFEDIT` ENQ for the member.
3. Write data via LE/staging path.
4. Replay records through BPAM and STOW updated statistics.
5. Preserve/update:
   ```text
   ispf_created
   ispf_changed
   ispf_version
   ispf_modification
   ispf_current_lines
   ispf_initial_lines
   PDSE CCSID
   ```
6. Release ENQ.

Current metaldio behavior sets the member's ISPF modification time to the
current clock during STOW. Arbitrary archive timestamp restoration is not
implemented.

### Timestamps

Datasets do not expose POSIX `atime`/`mtime`/`ctime` semantics.

```text
utime, utimes, futimes, futimens, utimensat on datasets -> success/no-op
```

- PDS/PDSE member `stat` can expose ISPF/PDSE change time.
- Sequential dataset timestamps are generally unknown/epoch.
- Setting timestamps on datasets does not modify ISPF statistics.
- `tar` extraction no longer requires `--touch`.

### Error behavior

Important mappings:

```text
missing dataset/member        -> ENOENT
missing member unlink/rename  -> ENOENT
RACF denial                   -> EACCES where surfaced by LE
dataset busy / ENQ contention -> EBUSY where surfaced
out of space                  -> ENOSPC where surfaced
other I/O                     -> EIO
```

Metaldio calls are guarded against `SIGABND`; an abend during a guarded
backend call becomes `EIO` rather than terminating the caller.

## Current known limitations

```text
No real-fd staging implementation (M4 deferred)
fdopen() on dataset fake fds -> ENOTSUP
mmap()/sendfile() on dataset fds not supported
small sequential stat still opens for exact emulated size
large sequential stat uses VTOC size estimate
PDS-root timestamps come from metaldio directory metadata
catalog dates (creation/expiration/last-reference) are not exposed as st_*
dataset DCB/allocation is not stored by tar or POSIX tools
no user.zos.* xattrs yet
killed-process staging/orphan cleanup is not complete
```

## Relationship to RPM and dataset packaging

RPM assumes ordinary POSIX paths and does not carry:

```text
DSORG, RECFM, LRECL, BLKSIZE, space, VOLSER, SMS classes
FMID/SYSMOD/PTF/APPLY/ACCEPT metadata
```

Recommended split:

```text
zoslib:
  POSIX dataset interposition
  allocation API
  member I/O, stats, ENQ, metadata

RPM/dataset helper:
  package manifest
  dataset allocation parameters
  member mapping
  FMID/SYSMOD/APPLY/ACCEPT/rollback
  preallocating target datasets/libraries
```

A practical RPM package should contain a manifest and helper, e.g.:

```text
/usr/lpp/<product>/dataset-manifest.json
/usr/lpp/<product>/payload/...
/usr/lpp/<product>/bin/dsinstall
```

and use `%post` to call `dsinstall` to allocate datasets and install members.
RPM should not encode `//'PDS(MEMBER)'` as normal RPM file paths unless a
separate `/zos/dsn` virtual namespace is designed.

To retain dataset parameters during restore:

```text
preallocate the target PS/PDS/PDSE with desired DCB
or carry parameters in a sidecar/manifest
```

## Tool validation context

Tested tools and paths:

```text
coreutils (dataset-tests/coreutilsport/coreutils-9.12/src)
findutils (dataset-tests/findutilsport/findutils-4.10.0/find)
diffutils (dataset-tests/diffutilsport/diffutils-3.12/src)
grep      (dataset-tests/grepport/grep-3.12/src)
sed       (dataset-tests/sedport/sed-4.10/sed)
tar       (zostool_dev/tarport/tar-1.35/src)
```

Validated operations include:

```text
ls/stat/du/cat
cp USS <-> member
mv/rm member
find filters, -exec, -delete
diff/cmp members and recursive PDS
grep member/sequential/recursive PDS
sed stdout, -i, -i.bak, sequential
tar archive/create/extract PDS
```

`less` still needs a dataset-enabled rebuild.

## Key commits

```text
6fb8619  guard metaldio calls against abends and map missing opens
462e5d9  map missing unlink/rename errors and fsync failures
0f3f860  clean up uncommitted VFS temp files at exit
f657e68  improve missing-member and close error reporting
955903d  expose dataset openat when dataset support is enabled
3abc805  keep core close fallback weak and avoid seq metaldio fstat
9f2d97e  integrate upstream at overrides with dataset headers
d975135  report missing PDS members as ENOENT
e8f41a2  cache and exercise fast metadata stat
e266542  add catalog and VTOC metadata lookups
e77ec35  preserve member ISPF statistics on write
```

The branch was rebased onto `upstream/zopen2` before the M5 commits.

## RPM intention: datasets as first-class citizens

The long-term intention is for RPM to treat datasets as **first-class package
objects**, not merely as side effects of helper scripts.

That means RPM should eventually understand and manage:

- dataset allocation/member installation as part of package transactions;
- dataset paths such as a `/zos/dsn/...` namespace, or an explicit dataset
  payload model;
- dataset ownership and member ownership in the RPM database;
- dataset attributes:
  - DSORG
  - PDS vs PDSE
  - RECFM
  - LRECL
  - BLKSIZE
  - primary/secondary allocation
  - directory blocks
  - VOLSER/SMS classes where supplied;
- install/upgrade/erase/verify behavior for datasets and members;
- package-owned member replacement and removal without deleting unrelated
  members in a shared PDS/PDSE;
- dependency/version/transaction ordering for dataset payloads;
- optional SMP/E-style metadata:
  - FMID/SYSMOD/PTF
  - prerequisite/co-requisite relationships
  - APPLY/ACCEPT/backup/restore semantics
  - member-level replacement and rollback.

Important architectural boundary:

- zoslib provides the POSIX dataset layer and dataset/member operations;
- RPM/dataset packaging should provide package metadata, allocation
  declarations, ownership tracking, transaction semantics, and any SMP/E
  emulation;
- do not put RPM/SMPE-specific rules into zoslib.

Key design question for the RPM work:

1. Should RPM payloads use a virtual `/zos/dsn` namespace so normal RPM file
   extraction goes through dataset interposers?
2. Or should RPM carry an explicit dataset manifest and invoke a
   `dsinstall`-style helper from scriptlets/plugins?
3. Which dataset attributes must be represented in RPM headers/metadata versus
   a sidecar manifest?
4. What is the minimum first-class MVP:
   - install/erase members in a preallocated dataset;
   - create datasets from package metadata;
   - verify/upgrade/erase ownership;
   - then add full SMP/E-style APPLY/ACCEPT/rollback.

Recommended evolutionary path:

1. Build a manifest/helper prototype on top of zoslib.
2. Define dataset ownership and transaction semantics.
3. Add a virtual dataset namespace or RPM plugin if payload paths must be
   native RPM paths.
4. Add SMP/E-style metadata and rollback only after basic dataset package
   install/upgrade/erase is reliable.
