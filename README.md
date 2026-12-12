# zig-build-cache

[简体中文](README.zh-CN.md) · [MIT](LICENSE)

Keep Zig's local build caches under one disk budget. Run `zig-cache build` in any project. The wrapper gives Zig a private cache, leaves installed files in `zig-out`, and periodically removes old build products after successful builds.

One native executable. No daemon, shell edits, or replacement compiler. Built and tested on Apple Silicon with Zig 0.17.1. Linux is also a CI target.

## Get started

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

Then run your usual commands from the appropriate project.

```sh
zig-cache build
zig-cache build test
zig-cache stats
zig-cache gc --explain  # preview with reasons
zig-cache gc --apply    # run the policy now
```

To keep typing `zig build` in an interactive Bash or Zsh session, use `alias zig='zig-cache zig'`. Undo it with `unalias zig`. Scripts and editors that invoke Zig directly are unaffected. Keep the executable named `zig-cache` so it can find the real `zig`.

**Existing caches stay in place.** Your first managed build starts with a fresh local cache and can temporarily use more space. Neither inspection nor collection deletes a project's existing `.zig-cache`, Zig's global cache, package sources, or installed outputs. Tests using `std.testing.tmpDir` can still create an empty `.zig-cache/tmp`.

## What gets collected

- The wrapper sets [Zig's local cache directory](https://ziglang.org/documentation/master/build.html) for the child process. It handles `build`, `test`, `run`, `build-exe`, `build-lib`, `build-obj`, and `test-obj`. Explicit `--cache-dir` or `ZIG_LOCAL_CACHE_DIR` bypass management. Arguments after `--` are passed to the program.
- A successful managed invocation triggers a sweep at most once an hour. There is no timer when idle. A failed build keeps its exit status. Manual `gc` previews the policy even during the cooldown.
- After a successful build, the last builder to obtain an exclusive lock reads the binary manifests in `h/` using `std.Build.Cache`. It records each input hash and its observed output in `local/.zig-cache-history-v1` with a checksum and atomic replacement. A cache hit does not create a new generation. The tool never calls `zig cache-cat` during collection.
- Object-level collection requires proof that the same input now maps to another existing output. It preserves current references, generated inputs, unknown objects, and by default the two most recent distinct generations per input, including the current one. Only ordinary files in flat object directories are eligible. After 24 hours from **observed replacement**, older generations can be removed. Over budget, they can go sooner.
- Binary decoding requires the exact Zig version used to build the wrapper. Missing, locked or incomplete manifests, inconsistent history, and incompatible compilers cause the collector to skip object pruning. On upgrade from 0.1.0, history starts at the first successful snapshot. Older objects without history remain protected from individual deletion.
- A managed cache idle for seven days expires as a whole, regardless of compiler version. If the total still exceeds the budget, entire idle caches are evicted in least-recently-used order. Projects used within the last hour are protected from whole-cache eviction. A small identity file stays behind for reuse.
- Builds share a project lock. Collection skips busy projects and checks last use again under an exclusive lock. Sizes are logical file bytes. Busy caches, recently used projects, and live objects can leave the total above the **soft limit**. Reported bytes may differ from disk blocks freed.

`inspect` searches recursively, skipping symlinks, other hidden directories, `target`, `zig-out`, `zig-pkg`, and `node_modules`. Its estimate covers flat object directories without observed references. This is not the amount eligible for GC, which also checks history. `stats` and `gc` operate only on registered caches.

### Reading a decision

If a task produced A, then B, then C, `gc --explain` shows C as referenced and B as generation 2. A is generation 3. Under budget it receives a 24-hour grace period. If the budget is exceeded it is eligible immediately. Rebuilding B promotes it to the current generation. History describes observed replacements, not per-object access times. A retained file does not guarantee that Zig will reuse it.

`gc --explain` is read-only. Add `--apply` to execute and explain the same policy. Whole-project expiry and budget eviction still apply even when object pruning is skipped.

## Settings

| Environment variable | Default | Purpose |
| --- | --- | --- |
| `ZCACHE_HOME` | `~/.cache/zig-managed` | Absolute private directory. Managed files live in `v1/<key>/local`. |
| `ZCACHE_MAX_MIB` | `2048` | Positive integer budget across managed local caches. |
| `ZCACHE_KEEP_GENERATIONS` | `2` | Positive generation count per input, including the current output. |
| `ZCACHE_WORKTREES` | `0` | Set to `1` to share across trusted Git worktrees. |
| `ZCACHE_ZIG` | `zig` on PATH | Absolute path to a specific compiler. |

The key includes the Zig version and the project directory. The wrapper looks for the nearest `build.zig`, honors `--build-file`, and falls back to the current directory. With sharing enabled it uses Git's common directory and the project path within the checkout. Nested packages stay distinct. Separate clones are independent. Zig decides cache hits, so switching between different source revisions may recompile.

Use a private cache root and trusted projects. Locks coordinate this wrapper's processes only. Avoid pointing unrelated tools at the managed directory. Use plain Zig for custom builds that depend on a fixed `.zig-cache` path. The wrapper runs the real build, including any build scripts.

## Development

```sh
zig fmt --check build.zig build.zig.zon src
zig build test
zig build -Doptimize=ReleaseSmall
python3 tests/integration.py
scripts/package.sh
```

The integration suite needs Python 3 and Git. It uses temporary repositories and a real Zig edit, warm rebuild, worktree switch, and eviction cycle. The packaging script writes a native archive and SHA-256 checksum under `dist/`. It does not publish anything.

Inspired by [huacnlee/cargo](https://github.com/huacnlee/cargo) and its shared build directories and automatic garbage collection.
