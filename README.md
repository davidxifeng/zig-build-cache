# zig-build-cache

[简体中文](README.zh-CN.md) · [MIT](LICENSE)

Keep Zig's local build caches under one disk budget. Run `zig-cache build` in any project or [set up ordinary `zig build` across projects](#use-ordinary-zig-build-across-projects). The wrapper gives Zig a private cache, leaves installed files in `zig-out`, prunes superseded `o/<hash>` outputs on matching Zig versions, and periodically evicts entire project caches after successful builds.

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

Project GC works independently of the Zig manifest format. Pruning unreferenced local `o/` outputs, adoption, tracing and manual global GC require Zig 0.17.1. Check manifest support in `doctor`. Set `ZCACHE_ZIG` to the absolute path of a matching compiler if needed.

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
- Adoption rejects links, unfamiliar layout, recent or unknown scratch data, locked manifests and caches without a matching object. If valid and empty manifests coexist, adoption reports the empty count and keeps those files intact.
- The adopted directory becomes subject to normal GC, including whole-cache eviction. Adoption itself never runs GC. Use `zig-cache build` or `zig-cache trace` going forward. No symlink is left behind. Native Zig, editor tools and tests can recreate a separate `.zig-cache`.
- To return the **current contents** to the original checkout, preview with `zig-cache restore`, then use `zig-cache restore --apply`. Use the same compiler, cache home and worktree settings. Restore removes trace data and legacy indexes. It cannot recover previously collected files. If a new `.zig-cache` exists, the move stops without replacing it.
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

After adoption, scratch files are collected with the entire project cache.

## Find the largest caches

```sh
zig-cache inspect ~/work/apps ~/work/libs
zig-cache stats --global
zig-cache global
```

- `inspect` ranks existing `.zig-cache` directories by logical size and share. Overlapping roots count each canonical cache path once. If some manifests are empty, only references confirmed by readable manifests are reported. Remaining bytes are marked unknown. The scan skips symlinks, other hidden directories, `target`, `zig-out`, `zig-pkg` and `node_modules`.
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

## What gets collected

**GC prunes unreferenced `o/<hash>` outputs first, then evicts whole `local/` directories when needed.** Keep only reproducible data there. This includes adopted caches and caches shared across worktrees. Zig recreates evicted caches on the next build. Source files, `zig-out`, native project `.zig-cache` directories, global caches and downloaded dependencies stay outside managed GC.

- **Automatic unreferenced `o/` pruning, oldest-manifest trimming & `local/z/` watermark cleanup (Zig 0.17.1):** When `ZCACHE_AUTO_GC` is not `off`, each successful build checks that project's `h/` manifests under an exclusive project lock and removes `o/<hash>` directories that no manifest references anymore, so repeated source edits do not accumulate dead executables and object files. If that project still exceeds its budget cap after orphan pruning, post-build cleanup also runs manifest trimming (throttled to 60 seconds unless the project exceeds `1.5×` its cap) and ZIR trimming when needed. During `gc`, matching projects first prune unreferenced `o/` directories; if a single project still exceeds its budget cap (e.g. from multiple build modes, tests, or regenerated code paths creating many distinct `h/` manifests), `gc` retires the oldest leaf `h/` manifests and their newly-unreferenced `o/` outputs first while keeping shared dependencies and the latest 60 seconds of manifests intact. Finally, when `local/z/` exceeds its soft cap (`min(budget / 4, 512 MiB)`) or the project remains over cap after manifest trimming, `gc` removes the oldest verified ZIR files unmodified for at least 1 hour (down to 75% of the soft cap), skipping any file referenced in `h/`, hard-linked, symlinked, or busy. Empty manifests still protect their own input keys; directories containing symlinks, hard links or active locks are skipped. Projects built with other Zig versions skip these passes and still use whole-project GC.

```sh
zig-cache stats                  # sizes, busy projects and the last automatic sweep
zig-cache gc --explain           # read-only preview with reasons
zig-cache gc --apply --explain   # check again and apply
```

| Condition | Decision |
| --- | --- |
| Busy project or unverified owner | Always skip. Estimates for busy projects are excluded from the budget. |
| Idle for at least 7 days | Expire even if the store is under budget. |
| Free space below the reserve | Evict least recently used projects idle for at least 6 hours, even when the store is under budget. Stop once free space meets the reserve. |
| Total exceeds `ZCACHE_MAX_MIB` (default 2 GiB) | Evict least recently used projects idle for at least 6 hours. Stop when within budget. |
| One project exceeds the entire budget | First trims oldest leaf manifests, outputs, and overflow ZIR (on matching Zig). If still over budget, allows a whole-cache reset once the build lock is released (1h normal cooldown, or 15m under low disk space or above `2×` budget). |

**The budget is a soft limit.** The wrapper measures a successful build that started with a newly created cache. If this cold build alone reaches the budget, a recent project or the last remaining project can grow by another full budget before a size reset. For example, with a 2 GiB budget and a 3 GiB cold build, the single-project reset triggers above 5 GiB. When projects compete for space or disk space is below the reserve, projects idle for 6 hours remain eligible for LRU eviction. Seven-day expiry always takes precedence.

Builds hold a shared project lock. GC takes an exclusive lock and verifies the owner, directory name, last use and identity of `local/`. It atomically renames `local/` to `.removing` before deleting the tree. If interrupted, a later sweep checks the detached directory's identity before resuming. The project directory and `owner` remain in place so all builds use the same lock.

Whole-project GC works without invoking Zig or parsing manifests, binaries, source files or generation indexes. `ZCACHE_KEEP_GENERATIONS` is ignored. Legacy indexes disappear with the cache, with no migration required.

### Reserve free disk space

The default target is **2% of the managed volume's capacity, capped at 2 GiB**. Set `ZCACHE_MIN_FREE_MIB` to a fixed target or use `0` to disable this rule. A preview estimates the shortfall using logical sizes. Under disk pressure GC checks `/bin/df -Pk` after each deletion and stops low-space eviction once the reserve is met. Projects used within the last 6 hours stay protected unless a single project exceeds `ZCACHE_MAX_MIB` and is eligible for an oversized reset. If the volume cannot be measured, only the size and expiry policies apply.

```sh
ZCACHE_MIN_FREE_MIB=4096 zig-cache gc --explain
ZCACHE_MIN_FREE_MIB=0 zig-cache gc --explain
```

## Automatic collection

The default `ZCACHE_AUTO_GC=auto` attempts a full sweep after the first successful managed build. The next successful build after each deadline checks expiry hourly and checks size and free space every 5 minutes. Pressure triggers an immediate sweep. If another check completed while a build held its lock, the wrapper attempts a fresh check after releasing it. No background service is required.

```sh
ZCACHE_AUTO_GC=always zig-cache build  # attempt a sweep after this successful build
ZCACHE_AUTO_GC=off zig-cache build     # skip automatic GC for this build
```

Failed builds skip GC. Automatic GC errors leave the build exit code intact. Manual `gc` follows the same eviction rules and can run at any time. By default `~/.cache/zig/projects/v1/.last-gc` holds the latest 16 automatic sweeps as JSON lines with the time, duration, sizes before and after, removed bytes, project counts by reason and skips. Manual GC and budget-only probes leave the log unchanged.

## Measure outputs with trace

```sh
zig-cache trace
zig-cache trace test -Doptimize=Debug
zig-cache stats
```

`trace` runs a non-interactive build through `zig build --listen=-`. It requires the exact compiler version used to build the wrapper. Use `zig-cache build` for interactive steps, `run`, multiple steps, watch mode and options other than `-D...`. Zig may expose fewer diagnostics in protocol mode. Failed steps leave samples unchanged.

Successful traces record local `o/<hash>` directories reported by Zig. `stats` shows distinct output directories, checkouts and the peak size of a traced build over the past 24 hours. The samples in `local/.zig-cache-usage-v1` are for reporting only. They have no effect on GC.

## Settings

| Environment variable | Default | Purpose |
| --- | --- | --- |
| `ZCACHE_HOME` | `~/.cache/zig/projects` | Absolute private directory. Managed files live in `v1/<name>-<hash>/local`. |
| `ZIG_GLOBAL_CACHE_DIR` | `~/.cache/zig/global` | Zig global cache for wrapped commands and global reports and collection. |
| `ZCACHE_EXISTING` | `managed` | Use `preserve` to keep populated native caches in use until a managed directory exists. |
| `ZCACHE_AUTO_GC` | `auto` | `auto` checks periodically, `always` attempts a sweep after each successful build, `off` allows manual GC only. |
| `ZCACHE_MAX_MIB` | `2048` | Positive integer budget across managed local caches. |
| `ZCACHE_MIN_FREE_MIB` | 2% of capacity, max 2 GiB | Set a fixed free-space target in MiB. Zero disables disk pressure. |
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
