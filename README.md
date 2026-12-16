# zig-build-cache

[简体中文](README.zh-CN.md) · [MIT](LICENSE)

Keep Zig's local build caches under one disk budget. Run `zig-cache build` in any project or [set up ordinary `zig build` across projects](#use-ordinary-zig-build-across-projects). The wrapper gives Zig a private cache, leaves installed files in `zig-out`, and periodically removes old build products after successful builds.

One native executable. No daemon, shell edits, or replacement compiler. Built and tested on Apple Silicon with Zig 0.17.1. Linux is also a CI target.

## Get started

### macOS with Homebrew

On macOS 14 or later install the universal Apple Silicon and Intel binary from the [Homebrew tap](https://github.com/davidxifeng/homebrew-tap).

```sh
brew install davidxifeng/tap/zig-cache
zig-cache doctor
```

Homebrew installs Zig as a dependency and manages the wrapper. Installation leaves shell profiles, projects and caches untouched. Use `brew upgrade davidxifeng/tap/zig-cache` to update. Remove any PATH shim you installed before running `brew uninstall zig-cache`. Caches survive uninstall.

Check `type -a zig-cache` for older copies. Project shims can call or link to the stable `$(brew --prefix)/bin/zig-cache` path. Avoid versioned Cellar paths. For a mise project verify the effective version and paths with `mise exec -- zig-cache doctor .`.

This release needs Zig 0.17.1 for object pruning. After a compiler upgrade, check object analysis in `doctor`. Set `ZCACHE_ZIG` to the absolute path of a matching compiler if needed.

### Build from source

Build from the checkout with Zig 0.17.1 on PATH.

```sh
zig build -Doptimize=ReleaseSmall --prefix "$HOME/.local"
export PATH="$HOME/.local/bin:$PATH"
zig-cache doctor
```

From a Zig project or a directory containing several repositories, start with a read-only scan.

```sh
zig-cache inspect .
```

If the project has an existing cache, see [adoption](#adopt-an-existing-project-cache) before starting. Otherwise run your usual commands from the project.

```sh
zig-cache build
zig-cache build test
zig-cache stats
zig-cache gc --explain  # preview with reasons
zig-cache gc --apply    # run the policy now
```

### Use ordinary `zig build` across projects

Install a per-user `zig` command once for terminals, scripts and editors that share your PATH. Start with both `zig` and `zig-cache` on PATH, outside any project-specific toolchain overrides. From this checkout, the helper also works with an existing installation of zig-cache 0.17.0.

```sh
scripts/zig-cache-shim install
scripts/zig-cache-shim status
type -a zig
zig build
zig-cache stats
```

The default destination is `~/.local/bin/zig`. Its directory must precede the compiler on PATH. To use another directory already on PATH, add the same `--dir "$HOME/.bin"` to install, status and uninstall. If the helper reports `Inactive`, check PATH order. Open terminals may need `rehash` (Zsh) or `hash -r` (Bash). If your package includes `zig-cache-shim`, use it directly in place of `scripts/zig-cache-shim`.

The shim saves both absolute executable paths at installation, keeping stable Homebrew symlinks intact. It forwards arguments to `zig-cache zig` and sets `ZCACHE_ZIG` to the compiler to avoid recursion. An explicit `ZCACHE_ZIG` can select a different compiler. Builds, tests and runs follow the usual cache policy, including explicit `--cache-dir` and `ZIG_LOCAL_CACHE_DIR` overrides. Zig still handles `zig init`, `zig fmt` and `zig version`.

The installer leaves existing compilers, symlinks, shell profiles, projects and caches alone. Absolute compiler paths, aliases and project toolchains earlier on PATH still take precedence. For editors with a separate PATH, set the editor's global Zig executable to the shim's absolute path. To bypass it once, use the compiler path printed by `status`, for example `/opt/homebrew/bin/zig build`.

Run `scripts/zig-cache-shim uninstall` before removing zig-cache or changing executable paths. This removes the shim and leaves the compiler and caches in place.

### Use `zig build` in one shell

Choose the command for your current shell. Run `zig-cache init zsh` or `zig-cache init bash` on its own first to review the generated script.

```sh
eval "$(zig-cache init zsh)"    # Zsh
# eval "$(zig-cache init bash)" # Bash

zig build
zig build test
zig-cache stats
```

This defines a `zig` function in the current shell. Other terminals, editors and standalone scripts are unaffected. The function forwards arguments unchanged. Commands like `zig init`, `zig fmt` and `zig version` go straight to the compiler. If a `zig` alias or function already exists, the script prints a notice and keeps it. To switch from the previous alias, run `unalias zig` first.

Use `command zig build` to bypass the function once or `unset -f zig` to remove the function you added. For future sessions, put the matching `eval` line in `~/.zshrc` or `~/.bashrc` after setting PATH. The tool leaves those files untouched. If you installed the PATH shim above, you can skip the shell function. `command zig` still uses the shim in that case.

**Existing caches stay in place by default.** Without adoption, your first managed build starts with a fresh local cache and can temporarily use more space. Inspection and managed GC leave the project's existing `.zig-cache`, Zig's global cache, package sources and installed outputs untouched. Tests using `std.testing.tmpDir` can still create an empty `.zig-cache/tmp`.

### Find project and global caches

Starting with 0.14.0, the wrapper uses two sibling directories by default.

```text
~/.cache/zig/
├── global/                              Zig's shared compiler cache
└── projects/v1/
    ├── my-app-<hash>/local/             Project build cache
    └── my-library-<hash>/local/
```

Use `zig-cache doctor` for the exact paths and `zig-cache stats --global` for separate sizes. The readable name comes from the project directory. The hash distinguishes paths and Zig versions. Shared worktrees use the common repository name or their package name.

If set, `XDG_CACHE_HOME` replaces `~/.cache`. Explicit `ZCACHE_HOME` and `ZIG_GLOBAL_CACHE_DIR` override the two paths independently. Check project settings such as `.mise.local.toml` for old overrides. All Zig commands launched through the wrapper receive the global path, including `zig-cache zig env`. Zig invoked outside the wrapper keeps its own defaults.

**Upgrading starts fresh.** The wrapper leaves old project directories and previous global files in place. The first build may take longer. If you clean up old files yourself, keep `global/` and `projects/` under `~/.cache/zig/`.

### Avoid duplicating existing caches on the first build

```sh
export ZCACHE_EXISTING=preserve
zig-cache doctor ~/work/apps/example
zig-cache doctor                      # current project
zig-cache build
```

`doctor [dir]` reports the native and managed paths, logical sizes and default build route for the project, Zig version and worktree setting. It leaves registration and last-use times untouched. Subdirectories use the nearest `build.zig`. When both caches exist, the report flags the overlap. Their contents can differ. The tool leaves the native directory alone.

The default `managed` policy keeps the original behavior. Optional `preserve` lets projects switch one at a time. It also applies to `zig build`, `zig test` and other supported commands through the shell function.

- When a project has a populated native `.zig-cache` and no corresponding managed directory, run the compiler with its own cache rules. This skips registration and automatic collection. In this case `trace` requests adoption first.
- New projects and caches containing only empty directories or zero-byte files use managed builds. An existing managed directory takes priority after adoption, even if an editor creates another `.zig-cache`. Whole-cache eviction and restoration allow the next invocation to choose again.
- To migrate, stop builds and preview `zig-cache adopt`. To override the policy once, run `ZCACHE_EXISTING=managed zig-cache build`. Explicit `--cache-dir` and `ZIG_LOCAL_CACHE_DIR` still take priority.

## Adopt an existing project cache

Run this **before the first managed build** in a project with a trusted, disposable `.zig-cache`. Stop Zig builds, watchers and editor tasks that write to it. Native tools can start new work outside the wrapper's locks.

```sh
zig-cache adopt                  # preview the move and size
zig-cache adopt --apply
zig-cache build --summary all    # check which steps Zig reuses
zig-cache stats
```

You can also give one project directory, for example `zig-cache adopt ./native-zig`. It must contain a regular `build.zig`. Use the same Zig version that produced the cache. The wrapper checks its compiler version, the cache layout and binary manifests, but cannot establish which compiler produced every file.

- The move uses a same-filesystem rename with no overwrite. It preserves the directory and its files without making a second copy. Zig decides what to reuse. Cross-filesystem moves and merges are unsupported. Both commands preview by default.
- Adoption rejects links, unfamiliar layout, recent or unknown scratch data, locked manifests and caches without a matching object. If valid and empty manifests coexist, adoption reports the empty count and keeps those files intact. Generation history starts after a successful managed build.
- The adopted directory becomes subject to normal GC, including whole-cache eviction. Adoption itself never runs GC. Use `zig-cache build` or `zig-cache trace` going forward. No symlink is left behind. Native Zig, editor tools and tests can recreate a separate `.zig-cache`.
- To return the **current contents** to the original checkout, preview with `zig-cache restore`, then use `zig-cache restore --apply`. Use the same compiler, cache home and worktree settings. Restore removes the wrapper's history and usage indexes. It cannot recover previously collected files. If a new `.zig-cache` exists, the move stops without replacing it.
- When Git worktrees share a cache, both moves affect the shared entry. Only the checkout that adopted it can restore it. An evicted and recreated cache has no adoption record.

### Adopt several projects

```sh
zig-cache adopt --all ~/work/apps ~/work/libs          # preview
zig-cache adopt --all ~/work/apps ~/work/libs --apply  # move eligible caches
zig-cache restore ~/work/apps/example                  # preview one restore
```

With no roots, `--all` scans the current directory. It uses the same recursive search as `inspect`, including nested projects, ignoring symlinks and counting overlapping roots once. Use trusted roots and stop builds first. The tool finishes discovery before moving anything. When two worktrees map to the same destination, both are blocked. Run single-project `adopt` to choose one.

Each project is checked and moved separately. Empty caches and directories without a regular `build.zig` are skipped. Busy, unsafe and conflicting caches stay in place. The summary reports the eligible or moved bytes in this batch, and warns when the batch alone exceeds `ZCACHE_MAX_MIB`. Existing managed caches also count against that budget. Adoption does not run GC.

Preview returns 0 after a completed scan, even if some moves are blocked. With `--apply`, exit 2 means at least one move was blocked. Completed moves remain in place. After resolving the reported issue, rerun the command to process remaining caches. Exit 1 indicates a command or scan error. Use `restore` per project.

### Temporary compiler objects

Adoption preserves recognized scratch files. For a nonempty `tmp/`, every entry must be a directory named with 16 lowercase hexadecimal digits containing a single regular `*_zcu.o` file with a supported Mach-O or ELF object header. The directory and file must have been unmodified for at least an hour. Locks, extra files, links, or unfamiliar layouts block adoption of that project. A native build can ignore advisory locks, so stop writers before applying.

In a managed cache, `gc --explain` previews individual scratch objects eligible for removal. The collector requires a successful manifest scan, no observed reference, and at least 2 hours since both the file and its directory changed. It rechecks identity and locks and removes only the recognized object and its empty directory. Whole-project expiry and eviction still follow the ordinary policy.

## Find the largest caches

```sh
zig-cache inspect ~/work/apps ~/work/libs
zig-cache stats --global
zig-cache global
```

- `inspect` ranks existing `.zig-cache` directories by logical size and share. Overlapping roots count each canonical cache path once. If some manifests are empty, only references confirmed by readable manifests are reported. Remaining bytes are marked unknown. Managed GC additionally checks generation history for each task.
- `stats` ranks registered caches and shows totals for projects used within 24 hours and those idle longer. Busy caches appear separately with estimated sizes and a combined estimate. An exclusive lock or a file disappearing during the walk can make the size unavailable. Estimates do not affect shares or eviction decisions. Worktrees sharing a cache count once. Different Zig versions have separate caches.
- `global` inventories Zig's shared cache by directory, file count, logical bytes and bytes last modified at least 30 days ago. It uses the same global path as wrapped builds, normally `~/.cache/zig/global`. It skips symlinks and leaves missing directories absent. Age cannot tell you which files Zig will need again. The global cache stays outside managed budgets and automatic GC. `stats --global` runs both reports separately.

### Match shared outputs to manifests

```sh
zig-cache global objects
zig-cache global objects --explain
```

Both commands are read-only. They recompute output keys from manifest names and file digests using the current binary format and the legacy text format with header `0`. Use `--explain` to list `o/<hash>` directories by decreasing logical size alongside matching manifest names. Only direct directories with 32 lowercase hexadecimal digits count.

| Group | Meaning |
| --- | --- |
| `paired` | Exactly one complete manifest matches, with no observed path reference. |
| `referenced` | A manifest input key or a path in a manifest refers to this directory. |
| `shared` | Multiple manifests map to the same output key. |
| `unmatched` | No manifest establishes ownership. |

Empty manifests protect their input keys. An unreadable nonempty manifest stops analysis. Matches cannot prove inactivity or account for external consumers.

### Manually reclaim global build outputs

```sh
zig-cache global gc --objects            # preview outputs unchanged for 30 days
zig-cache global gc --objects --explain  # show matching manifests and retention decisions
zig-cache global gc --objects --apply    # after stopping all Zig writers
```

`--objects` selects `o/` alone. Use only a trusted, dedicated global cache. **Stop all builds, ZLS and editor tasks sharing it before applying.** Native tools can bypass advisory locks. The next build may need to regenerate outputs such as compiler runtime libraries.

- A single complete manifest must own the output, with no observed path reference or matching input key in the global manifests. The manifest, directory and every file must satisfy the same `--days N` modification age. Modification times cannot tell when a build last used an output. Other projects may still need it.
- This requires Zig 0.17.1 and a matching builtin module. Reclaiming outputs from legacy text records also requires a `0.17.0-dev.1818+7051f8e73` builtin. Eligible directories contain a recognized object or static archive, or an executable, static archive or WebAssembly module paired with a matching `*_zcu.o`. Links, nested directories and extra files are retained.
- The collector locks all manifests exclusively before processing outputs. Global object collection and adoption may raise the file descriptor soft limit for the current process only. The parent shell and hard limit remain unchanged. Busy or malformed manifests and insufficient file descriptors stop the operation. Busy individual outputs are skipped. Apply truncates the matching manifest in place and syncs it to disk to force a cache miss before removing the verified files and empty directory. An interruption can leave a partially completed sweep.
- The summary counts logical output bytes only. Downloads, unrelated manifests and unmatched directories stay intact. Ordinary `gc` and automatic sweeps always exclude the global cache.

### Manually prune global compiler IR

```sh
zig-cache global gc                      # preview candidates unchanged for at least 30 days
zig-cache global gc --days 60 --explain  # inspect individual decisions with longer retention
zig-cache global gc --days 60 --apply    # stop all Zig writers first, then recheck and delete
```

`global` and `stats --global` are read-only reports. Only the separate `global gc --apply` command removes global files. Managed `gc --apply` and `ZCACHE_AUTO_GC=always` leave them alone. Use this on a trusted, dedicated global cache. Stop all builds, ZLS and editor tasks sharing that cache first. Native tools can ignore advisory locks.

- Without `--objects`, only direct children of `z/` identified as Zig Intermediate Representation (ZIR) files are eligible. Package downloads in `p/`, shared outputs in `o/`, builtin modules in `b/`, manifests in `h/`, temporary files in `tmp/` and all other files stay in place. Old modification times can include active files. Zig can regenerate the IR on demand, which may slow the next compile.
- `--days` takes a positive integer. The collector requires a canonical absolute cache path, skips symlinks and hard links, and checks the 32-character lowercase hex name, header, section sizes, root instruction and its payload. Unknown layouts are retained. It requires Zig 0.17.1 and a matching `b/` builtin module. If a `0.17.0-dev.1818+7051f8e73` builtin is also present, the collector recognizes that older root layout with an explicit declaration count. These markers cannot establish the provenance of individual files.
- The collector checks binary and legacy text manifests for same-name keys and literal `z/<hash>` references as additional reasons to retain files. This cannot track every access. Busy manifests stop the operation. Busy IR files are skipped. Each deletion rechecks directory and file identities under an exclusive file lock. An error can leave a partially completed sweep.
- `--explain` lists decisions for hash-named files meeting the age threshold. Preview and apply scan independently. Use the same directory and options for both. Logical bytes may differ from disk space freed.

### Reclaim just enough space

```sh
zig-cache global gc --objects --reclaim-mib 32          # preview shared outputs
zig-cache global gc --objects --reclaim-mib 32 --apply  # recheck and apply with the same target
zig-cache global gc --reclaim-mib 32                    # separate preview for ZIR
```

`--reclaim-mib N` sets a positive integer target for one sweep. The age threshold and all protections still apply. ZIR files are ordered by modification time, oldest first. Shared outputs use the later of directory and manifest modification times. Hashes break ties. Processing stops once the target is met, so the last whole file or output directory may take the total over the target. The summary reports unexamined entries or a shortfall if the eligible bytes fall short. Each command has its own target. Omit this option to process all eligible entries in the selected category.

### Reserve free disk space

```sh
ZCACHE_MIN_FREE_MIB=4096 zig-cache gc --explain
ZCACHE_MIN_FREE_MIB=4096 zig-cache gc --apply
```

The optional reserve applies to the filesystem containing the managed cache. For example, a 4 GiB reserve with 3 GiB available requests 1 GiB of cleanup. The same removals also count toward the managed size limit. To enable the reserve on successful builds, export `ZCACHE_MIN_FREE_MIB` in your shell.

The tool reads available space with `/bin/df -Pk`. If the reading is unavailable, only the ordinary policy applies. The default five-minute budget check also checks the reserve. **For an existing checkout, only an unmet, explicitly configured reserve can trigger early whole-cache eviction.** Eligible older generations go first. If the reserve still falls short, the collector evicts idle caches in least-recently-used order until it covers the shortfall. Recent traces, active builds and the one-hour project protection still apply. The reserve is a soft target. Preview estimates use logical bytes, and `--apply` measures free space again after a low-space sweep.

## Measure outputs with trace

Use `trace` in place of `build` for a non-interactive step when you want a per-project budget.

```sh
zig-cache trace                          # default build step
zig-cache trace test -Doptimize=Debug    # one named step
zig-cache stats
zig-cache gc --explain
```

Each invocation runs one real build through Zig's build system protocol (`zig build --listen=-`). It requires the exact compiler version used to build the wrapper. The protocol uses stdin and stdout. Use `zig-cache build` for interactive steps, `run`, multiple steps, watch mode and options other than `-D...`. Zig may expose fewer diagnostics in protocol mode. Failed steps return a nonzero status without retrying or publishing a sample.

A successful trace lists the distinct local `o/<hash>` directories reported by Zig, including outputs reported on warm builds. The timestamp records when the build reported those outputs. It cannot identify every compiler read or distinguish hits from recompilation. Ordinary builds continue to update manifest history only.

- `stats` shows the peak logical size of one traced build in the last 24 hours. Twice that peak is the project's soft budget. For example, a 40 MiB peak gives an 80 MiB budget. Only distinct traced directories still on disk count against it. Crossing it can shorten the grace period for traced older generations. All manifest and generation checks still apply.
- Each checkout keeps the outputs of its latest nonempty trace within that window, including when `ZCACHE_WORKTREES=1` shares a cache. Recent traces also protect against whole-project eviction for a disk reserve. After 24 hours without samples the ordinary policy applies.
- The checksummed `local/.zig-cache-usage-v1` index is replaced atomically. Repeated identical observations refresh their timestamp. Unreadable trace data blocks object pruning and eviction for a disk reserve. Seven-day idle expiry still applies.

## Automatic collection

The default `ZCACHE_AUTO_GC=auto` runs only after successful managed builds. Projects in the same store share a schedule. There is no background timer.

- The first successful build triggers a full sweep. Another sweep is due one hour after the last automatic sweep.
- In between, the next successful build after at least five minutes checks logical sizes across unlocked managed caches and any configured disk reserve. If the total exceeds `ZCACHE_MAX_MIB` or free space is below target, the collector reuses that inventory for an immediate sweep. Otherwise it skips manifest analysis and deletion, keeping the original hourly deadline.
- A budget check or sweep completed by another build during yours may have skipped your locked project. After a successful build releases its lock, the wrapper attempts another budget check even during the five-minute cooldown. Projects still building remain excluded.
- Collection finishes before the command returns. `zig-cache stats` shows the next scheduled check and the last automatic sweep, including elapsed time, logical MiB removed, sizes before and after, and the number of busy projects skipped. A sweep can finish without removing anything. `zig-cache doctor` shows the mode. Neither command resets the schedule.

Starting in 0.15.0, `$ZCACHE_HOME/v1/.last-gc` stores the last 16 completed automatic sweeps as JSON Lines, oldest first. The default path is `~/.cache/zig/projects/v1/.last-gc`. Each line contains a Unix timestamp in seconds, logical byte counts, the budget and a count of busy projects excluded from the inventory. No project paths or build arguments are recorded. Manual GC and budget checks that skip the sweep leave this file unchanged. An older empty stamp still reports the time of the last sweep.

As of 0.16.0, `zig-cache stats` shows elapsed time and bytes reclaimed by category for the latest automatic sweep. The `metrics` object also includes the count and size of outputs awaiting confirmation, the number of empty manifests pruned and counts of lock conflicts, invalid metadata, unsupported projects and projects that changed during the scan. Use `tail -n 1 ~/.cache/zig/projects/v1/.last-gc` to see the latest record at the default location.

In 0.17.0, `metrics` distinguishes missing object directories (`no_objects`), missing task manifests (`missing_manifests`), inconsistent outputs (`history_out_of_date`), unreadable indexes and compiler mismatches. It also reports `repaired_tasks`, `expired_temp_projects` and `dylib_bytes`. Older log entries remain readable.

In 0.18.0, `metrics` adds `synced_tasks` for finalized manifests whose outputs are synced into history during GC, and receipt identities ignore `ctime`-only metadata refreshes.

In 0.19.0, `synced_tasks` also counts newly discovered tasks. The `pending_orphans` and `pending_bytes` totals include test executables referenced only by one verified run with no downstream users. Use `gc --explain` to see the size awaiting confirmation.

```sh
export ZCACHE_MAX_MIB=2048           # 2 GiB shared soft budget
export ZCACHE_MIN_FREE_MIB=4096      # optionally target 4 GiB of free space
ZCACHE_AUTO_GC=always zig-cache build  # try a full sweep after this build succeeds
ZCACHE_AUTO_GC=off zig-cache build     # build and record history only
```

`always` adds scanning overhead on each successful build. Locks, recent use and generation protections apply in every mode. Manual `gc` works during cooldowns and with automatic collection disabled. Failed builds preserve the Zig exit code and skip collection.

## What gets collected

- The wrapper sets [Zig's local cache directory](https://ziglang.org/documentation/master/build.html) for the child process. It handles `build`, `test`, `run`, `build-exe`, `build-lib`, `build-obj`, and `test-obj`. Explicit `--cache-dir` or `ZIG_LOCAL_CACHE_DIR` bypass management. Arguments after `--` are passed to the program.
- After a successful build, the last builder to obtain an exclusive lock reads the binary manifests in `h/` using `std.Build.Cache`. It records each input hash and its observed output in `local/.zig-cache-history-v1` with a checksum and atomic replacement. A cache hit does not create a new generation. The tool never calls `zig cache-cat` during collection.
- Ordinary pruning in `o/` protects the current output of each input hash by default. An older output becomes eligible only after the tool observes a replacement on disk. It preserves live references, generated inputs and unknown objects. Only flat directories containing ordinary files qualify. Set `ZCACHE_KEEP_GENERATIONS=2` to protect an extra generation during ordinary pruning.
- Object pruning requires the exact Zig version used to build the wrapper. Under the exclusive project lock, GC syncs finalized tasks with outputs on disk, including previously unrecorded tasks from builds that failed at a later step. An adopted cache still needs its first successful managed build. GC retires history rows whose outputs have all vanished when no unfinished task or recent trace protects the keys. `stats` and `gc --explain` preview these updates without modifying the index. Surviving outputs for a missing task, malformed manifests, an entirely empty manifest set, lock conflicts or a manifest pointing to a missing replacement while older outputs survive stop object pruning for the project. Scratch cleanup in `tmp/` still runs whenever the manifest snapshot succeeds.
- **Exceeding `ZCACHE_MAX_MIB` alone never evicts an existing checkout as a whole.** Superseded outputs normally have a 2-hour grace period from observed replacement. When over budget or below the disk reserve, GC can reclaim them even in recently used projects. Reaching both targets ends early reclamation.
- A managed cache idle for seven days expires as a whole, regardless of compiler version. A small identity file stays behind for reuse. A separate, optional [disk reserve](#reserve-free-disk-space) can trigger earlier eviction.
- A vanished temporary workspace can expire after one idle hour under size or reserve pressure. GC recognizes common generated parents such as `tmpabcdefgh`, `tmp.Abc12345` and `<prefix>.Abc12345` directly under `/tmp`, `/private/tmp`, macOS `/private/var/folders/.../T` or the resolved `TMPDIR`. GC rechecks that the generated parent itself is gone under the exclusive project lock before removing the managed `local/`. An existing parent, a dangling link, an inaccessible path or a recent trace prevents this exception.
- Builds share a project lock. Collection skips busy projects and checks last use again under an exclusive lock. Sizes are logical file bytes. Busy caches, recently used projects, and live objects can leave the total above the **soft limit**. Reported bytes may differ from disk blocks freed.

`inspect` searches recursively, skipping symlinks, other hidden directories, `target`, `zig-out`, `zig-pkg`, and `node_modules`. For complete scans it estimates flat object directories without observed references. GC also checks replacement history and only touches registered caches.

### Keeping active projects within budget

Starting with 0.13.0, if ordinary collection leaves the store over budget or below the disk reserve, a second pass can reclaim old compiler outputs in an active checkout. It stops when both targets are met. This also works with a single project. Over budget, `stats` breaks down object bytes by reference, protection, older generation and missing history before reclamation. Use `gc --explain` for individual decisions.

- Test executables can be named `test`, `test-*` or `*-test`, such as `test-pkg-core`. An obsolete executable must be the first input of a single run with no nonempty outputs or downstream users. GC invalidates the run record and preserves additional generated files and absolute file inputs. Multiple consumers or an additional test input block removal.
- In a private checkout, a superseded compiler output beyond the retention count can be collected together with its sole macOS `strip` result. The step must have one input and produce a smaller Mach-O executable with the same name, architecture and UUID, with no downstream users. GC locks both files and the current compiler output together.
- Generated dependencies can change the input hash of a build. In 0.17.0, a private checkout can retire an entire Apple Mach-O strip chain or a dynamic library and its matching `*_zcu.o` across task hashes when a project source changed. GC requires newer verified builds with the same name, architecture and platform, keeps the newest `ZCACHE_KEEP_GENERATIONS` and checks the install name for dynamic libraries. It locks the newer build alongside the old one. Extra files, additional consumers and unknown formats block collection.
- Concurrent builds or failures after compilation can leave outputs without an owning compiler manifest or history. In a private, non-adopted cache, only an executable paired with its matching `*_zcu.o` qualifies for observation. GC requires no trace references and at least `ZCACHE_KEEP_GENERATIONS` newer verified compiler outputs of the same name. The only allowed manifest reference is a single test run that passes the checks above.
- At least 2 hours after the first observation, a later sweep under pressure must confirm the same file identities, references and locks. A test run manifest must also remain unchanged. GC invalidates it before deleting the pair. Changes reset the clock. `gc --explain` summarizes the bytes awaiting confirmation. Previews never create or advance observations.
- For a private checkout, the collector compares Zig digests of regular project source files up to 8 MiB (and treats removed source files as stale). Changed sources and enough newer builds of the same name (including static archives, objects and WebAssembly modules) can retire obsolete tasks. Previous generations go first. A later pass can invalidate the last manifest. The latest `ZCACHE_KEEP_GENERATIONS` same-name compiler outputs by modification time stay protected.
- A valid adoption receipt can qualify a pre-adoption executable and its matching `*_zcu.o` without replacement history if a newer known build of the same name exists. Shared worktrees skip source comparisons and the adoption exception.

This pass holds exclusive manifest locks and skips traced outputs, unfinished tasks, busy files and unknown layouts. It truncates and syncs affected manifests in place before removing verified files. Zig can rebuild an evicted version on demand. Interruption can leave a partial sweep. The budget remains a soft target.

### Empty manifests after failed builds and GC

A failed build can leave a zero-byte file in `h/`. Zig 0.17.1 treats it as an unfinished cache miss. A one-byte file containing a single NUL is a valid manifest with no inputs.

When `gc --explain` shows both complete and empty manifests, the collector locks the empty files until the sweep finishes for that project. It protects each unfinished task's own object key and every output in its history, even if a different task has replaced a shared output. Other tasks can record new generations and reclaim proven old outputs as usual. Unrecognized objects stay protected.

For example, a failed ReleaseSmall build can leave one empty manifest while Debug builds continue. The wrapper leaves the empty file untouched. When Zig finishes that task successfully, its manifest can participate in history again. These rules govern individual objects. Seven-day expiry and the optional disk reserve still apply.

GC records manifests it clears and outputs awaiting confirmation in the checksummed `local/.zig-cache-reclaim-v1` index. As of 0.17.0, a later full sweep can retire a marked manifest after at least 2 hours if it is still empty and unchanged. Under lock, GC verifies that references and all related outputs are gone, updates history, then unlinks the manifest. Rewritten files and unmarked empty manifests, including those left by older releases, stay in place.

### Reading a decision

Suppose a task produced A, then B, then C. With default settings, `gc --explain` shows C as current. Under pressure GC can remove A, then B if needed. If C alone exceeds the budget, GC keeps C and reports the excess. Reverting the source to B can still trigger compilation because Zig’s manifest now describes C. The wrapper records the new current output after a successful build.

`gc --explain` is read-only. Add `--apply` to execute and explain the same policy. Look for `Whole cache` to identify seven-day expiry, a vanished temporary workspace or an unmet disk reserve.

## Settings

| Environment variable | Default | Purpose |
| --- | --- | --- |
| `ZCACHE_HOME` | `~/.cache/zig/projects` | Absolute private directory. Managed files live in `v1/<name>-<hash>/local`. |
| `ZIG_GLOBAL_CACHE_DIR` | `~/.cache/zig/global` | Zig global cache for wrapped commands and global reports and collection. |
| `ZCACHE_EXISTING` | `managed` | Use `preserve` to keep populated native caches in use until a managed directory exists. |
| `ZCACHE_AUTO_GC` | `auto` | `auto` checks periodically, `always` attempts a sweep after each successful build, `off` allows manual GC only. |
| `ZCACHE_MAX_MIB` | `2048` | Positive integer budget across managed local caches. |
| `ZCACHE_MIN_FREE_MIB` | `0` | Free-space target in MiB. Zero disables disk pressure. |
| `ZCACHE_KEEP_GENERATIONS` | `1` | Number of generations to protect per input, including the current output. Must be positive. |
| `ZCACHE_WORKTREES` | `0` | Set to `1` to share across trusted Git worktrees. |
| `ZCACHE_ZIG` | `zig` on PATH | Absolute path to a specific compiler. |

The key includes the Zig version and the project directory. The wrapper looks for the nearest `build.zig`, honors `--build-file`, and falls back to the current directory. With sharing enabled it uses Git's common directory and the project path within the checkout. Nested packages stay distinct. Separate clones are independent. Zig decides cache hits, so switching between different source revisions may recompile.

Use a private cache root and trusted projects. Locks coordinate this wrapper's processes only. Avoid pointing unrelated tools at the managed directory. Use plain Zig for custom builds that depend on a fixed `.zig-cache` path. The wrapper runs the real build, including any build scripts.

**Keep the managed store and Zig global cache separate.** Neither directory should contain the other. Doctor, managed builds, adoption and GC check resolved paths, including existing symlinks and compiler overrides such as `--global-cache-dir`. Avoid `..` after a missing directory. If the paths overlap, check `ZCACHE_HOME`, `ZIG_GLOBAL_CACHE_DIR` and `XDG_CACHE_HOME`. Read-only `stats` and `global` remain available.

## Development

```sh
zig fmt --check build.zig build.zig.zon src
zig build test
zig build -Doptimize=ReleaseSmall
python3 tests/integration.py
scripts/package.sh
```

The integration suite needs Python 3 and Git. It uses temporary repositories and a real Zig edit, warm rebuild, worktree switch, and eviction cycle. The packaging script writes a native archive and SHA-256 checksum under `dist/`. It does not publish anything.

On macOS, `scripts/homebrew.sh` produces a universal archive, checksum and `dist/zig-cache.rb`. Upload that archive and checksum to the matching GitHub release before copying the formula from the same build to `Formula/zig-cache.rb` in the tap. The script does not publish changes.

Inspired by [huacnlee/cargo](https://github.com/huacnlee/cargo) and its shared build directories and automatic garbage collection.
