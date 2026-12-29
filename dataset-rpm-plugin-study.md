# z/OS Dataset Support — Plugin Architecture Study

Status: Study only (M0–M6 MVP currently uses built-in `rpmzds` integration).
Goal: evaluate moving dataset transaction integration out of RPM core into an
RPM transaction plugin, while keeping `rpmzds-helper` as the external zoslib
execution process.

## 1. Current built-in footprint

Transaction integration currently touches these RPM files/patches:

- `lib/rpmzds.{hh,cc}` — preflight planner invocation, transaction hooks,
  helper process execution, ownership header write, rollback.
- `lib/transaction.cc` — preflight call before mutation, apply dataset creates
  before package processing, end/rollback call.
- `lib/psm.cc` — apply install after payload unpack before `dbAdd`, apply erase
  before file removal, write ownership tag in `dbAdd`.
- `lib/rpmts_internal.hh`, `lib/rpmts.cc` — `zdsTxn` context pointer and cleanup.
- `lib/query.cc`, `include/rpm/rpmcli.h`, `lib/poptQV.cc` — `rpm -q --dsn`.
- `lib/verify.cc` — `rpm -V` dataset verification hook.
- `lib/rpmzdataset.{hh,cc}`, `lib/rpmzjson.hh` — planner/ownership parser used
  by transaction integration and verify.
- `tools/rpmzds-helper.cc` — external helper process (not core policy).

A plugin migration should aim to remove the transaction hooks from
`transaction.cc`, `psm.cc`, `rpmts.cc`, and `rpmts_internal.hh`, while deciding
separately what to do with query/verify integration.

## 2. What RPM plugins provide

Based on `rpm-plugins(8)` and `include/rpm/rpmplugin.h`:

- Plugins are shared objects loaded from the RPM plugin directory (or configured
  via `%__transaction_<name>` macros).
- Configuration is macro-driven:
  - `%__transaction_<name> <path>` enables a plugin.
  - `--undefine=__transaction_<name>` or `%__transaction_<name> %{nil}` disables.
  - `--noplugins` disables all plugins for a transaction.
- Available hooks:
  - `init` / `cleanup`: plugin lifecycle.
  - `tsm_pre` / `tsm_post`: per-transaction before/after.
  - `psm_pre` / `psm_post`: per-package element before/after.
  - `scriptlet_pre` / `scriptlet_fork_post` / `scriptlet_post`.
  - `fsm_file_pre` / `fsm_file_post` / `fsm_file_prepare`: per-file hooks.
- Failure semantics (verified in source):
  - Can abort hooks: `tsm_pre` (`rpmtsRun` checks return), `psm_pre`
    (`rpmpsmRun` skips goal on failure), `fsm_file_pre` and `fsm_file_prepare`
    (`fsm` checks return).
  - Non-failing/ignored return hooks: `tsm_post` and `psm_post` return values are
    logged/ignored after execution; `fsm_file_post` return is ignored.
- Plugin loading occurs via `rpmtsSetupTransactionPlugins()` when transaction
  elements are added; it scans `%{__plugindir}/*.so` and calls
  `rpmpluginsAddPlugin(..., "transaction", basename)`.

## 3. Current z/OS port blockers

1. **Plugins are disabled by build configuration**
   - `buildenv`: `ZOPEN_CONFIGURE_OPTS` includes `-DENABLE_PLUGINS=OFF`.
   - `rpm/CMakeLists.txt` only adds `plugins/` when `ENABLE_PLUGINS=ON`.
   - `INSTALL_RPMCONFIG=OFF` in this build, so plugin macros/config are not
     installed by default.

2. **RPM libraries are built STATIC in this port**
   - Port patches changed:
     - `lib/CMakeLists.txt`: `librpm SHARED` → `STATIC`
     - `rpmio/CMakeLists.txt`: `librpmio SHARED` → `STATIC`
     - `sign/CMakeLists.txt`, `build/CMakeLists.txt`: shared → static
   - Plugin CMake links plugin modules against `librpmio`/`librpm`. With static
     libraries this risks embedding duplicate copies of RPM code/global state in
     the plugin rather than sharing the core instance, and hidden/internal
     symbols (`RPM_GNUC_INTERNAL`) are not usable across plugin boundaries.
   - Prototype required to determine whether shared librpm/librpmio builds and
     plugin `dlopen` work reliably on z/OS.

3. **Plugin ABI and z/OS dynamic loading**
   - RPM plugin loading uses POSIX `dlopen`/`dlsym` and `.so` modules.
   - zoslib provides `dlopen`/`dlsym` support, but RPM plugin module loading from
     a z/OS RPM executable linked with dataset-enabled zoslib has not been
     tested.
   - Need verify symbol resolution, C++ ABI/shared runtime, `LIBPATH`/`.so`
     naming, and plugin install locations under zopen packaging.

4. **Planner/ownership code visibility**
   - `rpmzdataset`/`rpmzjson` are internal to `librpm` (hidden symbols).
   - Plugin either needs these compiled into the plugin/separate helper library,
     or a small exported RPM API for plan/ownership JSON parsing.
   - Keeping a single source of truth is preferable to duplicating planner logic
     in the plugin.

5. **Query/verify hooks are not part of the plugin API**
   - RPM plugin hooks are transaction-only; `rpmcliQuery`/`rpmcliVerify` do not
     invoke plugins.
   - `rpm -q --dsn` and `rpm -V` dataset checks cannot be implemented by the
     current transaction plugin API without either:
     - retaining small core query/verify hooks (current approach), or
     - extending the plugin/CLI API (more core disturbance), or
     - moving query/verify into a separate `rpmzds` CLI tool (not `rpm -V`).

## 4. Hook mapping for a transaction plugin

| Current built-in behavior | Proposed plugin hook | Notes |
|---|---|---|
| Preflight plan + helper `plan` before mutation | `tsm_pre` | Can fail and abort before scripts/process. Added package headers are not loaded yet; plugin must fetch them via notify/open-file + `rpmReadPackageFile` (same approach as current preflight) or defer per-package header work. |
| Allocate `dataset.create` before package processing | `tsm_pre` or first `psm_pre` | `psm_pre` can fail before package unpack; allocation before payload extraction avoids missing-payload ordering issues. Provider/consumer ordering needs care. |
| Apply `member.install`/`replace` after payload unpack, before `dbAdd` | `fsm_file_prepare` (best candidate) | Hook receives open fd, staged path, destination path; return value is checked and can fail package install. Need test exact staged path/fd semantics and match payload path. `psm_post`/`fsm_file_post` cannot fail. |
| Apply erase `member.remove`/`dataset.drop` before file removal | `psm_pre` | Runs before `rpmPackageErase`; failure prevents file remove/db remove. |
| Write `RPMTAG_ZOS_DATASET_OWNERSHIP` before `dbAdd` | `psm_pre` | Header is loaded before `rpmpsmRun`/`psm_pre`; modify `rpmteHeader(te)` before db add. Verify persistence through `dbAdd`. |
| Rollback newly created members/datasets on failed apply | `tsm_post` with `res` | Return ignored, but callback runs even on failure; plugin-owned transaction state can perform best-effort helper rollback. |
| Query/verify interaction | Not available as plugin hook | Decide: retain minimal core query/verify hooks, or separate CLI/helper mode. |

## 5. Options

### Option A (recommended): transaction plugin + minimal core query/verify hooks
- Move transaction planning/apply/rollback into `rpmzds` plugin.
- Keep only small `rpm -q --dsn` and `rpm -V` core hooks (or separately agree
  to move them later).
- Restore/shared RPM libraries as needed for plugin ABI.
- Benefits: main transaction ordering logic leaves core; preserves query/verify
  UX and existing tests.
- Costs: build system/shared-library work on z/OS; plugin packaging/config;
  some core query/verify hooks remain.

### Option B: plugin for transactions + query/verify via new plugin API/CLI
- Extend RPM plugin API with query/verify hooks or separate `rpmzds` command.
- Maximum core separation but higher maintenance and upstream divergence; not
  recommended unless query/verify core hooks are unacceptable.

### Option C: keep built-in integration (current M0–M6)
- Lowest risk; already fully tested and shipped on main.
- More RPM core surface than plugin; transaction hooks remain in core.

## 6. Suggested migration plan (if proceeding with Option A)

1. **Feasibility spike**
   - In a scratch build, enable `ENABLE_PLUGINS=ON` and attempt shared
     `librpm`/`librpmio` (or resolve plugin linking without duplicate static
     state).
   - Build a minimal `rpmzds_test.so` plugin with `init/tsm_pre/psm_pre/
     fsm_file_prepare/tsm_post`; configure `%__transaction_zds_test`; verify
     load/hook invocation/return failure behavior on z/OS with `rpm`.
2. **Split reusable code**
   - Decide where planner/JSON parsing lives (exported small API, separate
     shared library, or compiled into plugin); avoid hidden-symbol dependency
     on static librpm.
3. **Prototype plugin hooks**
   - Map preflight/create/member-write/erase/ownership/rollback as above.
   - Verify `fsm_file_prepare` payload staging semantics before relying on it
     for member writes.
4. **Migrate core**
   - Remove transaction/psm/rpmts hooks from core once plugin path is equivalent.
   - Retain or re-evaluate minimal query/verify hooks.
5. **Buildenv/packaging**
   - `ENABLE_PLUGINS=ON`; shared lib/plugin build flags; install plugin `.so`
     under `%{__plugindir}` and macro `%__transaction_zos_dataset` under
     `RPM_MACROSDIR`/rpmconfig; update zopen buildenv runtime deps.
6. **Policy for plugin missing/disabled**
   - Ensure dataset packages cannot silently install without dataset transaction
     handling. Options: core preflight guard refusing dataset packages when
     plugin is not active, or documented hard requirement enforced by package
     dependency on plugin package (`rpm-plugin-zos-dataset`).
7. **Tests**
   - Re-run M3 planner tests, M4/M5/M6 lifecycle/query/verify tests with plugin
     enabled; add `--noplugins`/missing-plugin behavior test; ordinary USS
     regression; rollback failure injection; SMP/E shim separation test.

## 7. Open questions to resolve before implementation

- Why did the z/OS port switch `librpm`/`librpmio` to STATIC? Is shared library
  build/link viable on z/OS with the current zopen toolchain?
- Does zpopen/zoslib `dlopen` support RPM-style `.so` plugins with C++ symbols
  and static/shared runtime constraints?
- Can `fsm_file_prepare` reliably identify dataset payload files and run helper
  writes before file commit? Does it have the final/staged path we need?
- Should `rpm -q --dsn` and `rpm -V` remain small core hooks, or move to a
  separate CLI/plugin API?
- How should zopen package/install the plugin and macro config given
  `INSTALL_RPMCONFIG=OFF`?
