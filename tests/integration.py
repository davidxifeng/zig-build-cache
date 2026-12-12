"""Black-box tests. Only disposable caches and repositories are modified."""
from concurrent.futures import ThreadPoolExecutor
import fcntl
import hashlib
import os
import re
import shutil
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

BIN = Path(os.environ.get("ZCACHE_BIN", "zig-out/bin/zig-cache")).resolve()
DAY = 86400


def age(path, seconds):
    t = time.time() - seconds
    os.utime(path, (t, t))


class Cli(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="zig cache ")
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.store = self.base / "managed" / "v1"
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith("ZCACHE_") and k != "ZIG_LOCAL_CACHE_DIR"}
        self.env.update(ZCACHE_HOME=str(self.store.parent), NO_COLOR="1")
        # A fast test double for CLI, registry and scheduling tests.
        self.stub = self.base / "zig stub"
        self.stub.write_text("""#!/bin/sh
case "$1" in
version) echo 0.17.1 ;;
cache-cat) echo invalid ;;
*) echo "$ZIG_LOCAL_CACHE_DIR"; exit "${STATUS:-0}" ;;
esac
""")
        self.stub.chmod(0o700)

    def cli(self, *args, cwd=None, real=False, status=0, **options):
        env = self.env.copy()
        if not real:
            env["ZCACHE_ZIG"] = str(self.stub)
        result = subprocess.run([BIN, *args], cwd=cwd or self.base, env={**env, **options},
                                capture_output=True, text=True, timeout=180)
        self.assertEqual(result.returncode, status, (args, result.stdout, result.stderr))
        return result.stdout + result.stderr

    def register(self, name):
        cwd = self.base / name
        cwd.mkdir(exist_ok=True)
        path = Path(self.cli("build", cwd=cwd).strip())
        self.assertEqual(path.parent.parent, self.store)
        self.assertTrue(path.is_dir())
        return path

    def checkout(self, repo):
        def git(*args):
            subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args],
                           cwd=repo, check=True, capture_output=True)
        git("init", "-q")
        git("add", ".")
        git("commit", "-qm", "create demo")
        other = self.base / "second checkout"
        git("worktree", "add", "--detach", str(other))
        return other

    def test_passthrough_and_exit_codes(self):
        self.assertEqual(self.cli("zig", "version", real=True).strip(),
                         subprocess.check_output(["zig", "version"], text=True).strip())
        self.assertEqual(self.cli("test", "a.zig", "--cache-dir", "custom"), "\n")
        self.assertEqual(self.cli("build", ZIG_LOCAL_CACHE_DIR="manual"), "manual\n")
        self.assertIn("InvalidBudget", self.cli("build", status=1, ZCACHE_MAX_MIB="0"))
        self.assertIn("InvalidGcArguments", self.cli("gc", "--all", status=1))
        self.assertIn("ZCACHE_KEEP_GENERATIONS", self.cli("gc", "--apply", status=1, ZCACHE_KEEP_GENERATIONS="0"))
        self.assertFalse(self.store.exists())
        self.cli("build", STATUS="23", status=23)
        self.assertFalse((self.store / ".last-gc").exists())

    def test_shell_init_quoting_forwarding_and_conflicts(self):
        for args in [(), ("fish",), ("bash", "zsh")]:
            self.assertIn("init bash or init zsh", self.cli("init", *args, status=1))
        wrapper = self.base / "here's $(touch INJECTED) zig-cache"
        shutil.copy2(BIN, wrapper)
        self.stub.write_text("""#!/bin/sh
if [ "$1" = version ]; then echo 0.17.1; exit 0; fi
printf '<%s>\\n' "$ZIG_LOCAL_CACHE_DIR" "$@"
exit "${STATUS:-0}"
""")
        for shell in ("bash", "zsh"):
            if not shutil.which(shell):
                continue
            with self.subTest(shell=shell):
                def run(script, status=0, **extra):
                    result = subprocess.run(
                        [shell, "-fc", script], cwd=self.base, text=True, capture_output=True,
                        env={**self.env, "ZCACHE_ZIG": str(self.stub), "WRAPPER": str(wrapper),
                             "KIND": shell, **extra}, timeout=20)
                    self.assertEqual(result.returncode, status, result.stderr)
                    return result.stdout

                hook = 'eval "$("$WRAPPER" init "$KIND")"; '
                self.assertEqual(run('function zig { echo existing; }; ' + hook + 'zig'), "existing\n")
                self.assertIn("existing", run('alias zig="echo existing"; ' + hook + 'alias zig'))
                output = run(hook + 'zig build run -- "a b" "" "*" --cache-dir')
                self.assertIn(f"<{self.store}/", output)
                self.assertIn("<build>\n<run>\n<-->\n<a b>\n<>\n<*>\n<--cache-dir>\n", output)
                self.assertEqual(run(hook + 'zig fmt x'), "<>\n<fmt>\n<x>\n")
                self.assertEqual(run(hook + 'zig build --cache-dir custom'),
                                 "<>\n<build>\n<--cache-dir>\n<custom>\n")
                self.assertEqual(run(hook + 'zig build', ZIG_LOCAL_CACHE_DIR="override"),
                                 "<override>\n<build>\n")
                run(hook + 'zig build', STATUS="37", status=37)
                self.assertEqual(run(hook + 'unset -f zig; command -v zig').strip(), shutil.which("zig"))
                self.assertFalse((self.base / "INJECTED").exists())

    def test_real_shell_build_reuses_cache_and_respects_budget(self):
        cold = self.register("cold")
        (cold / "data").write_bytes(b"x" * (2 * 1024**2))
        age(cold.parent, 7200)
        age(self.store / ".last-gc", 600)
        repo = self.base / "shellbuild"
        repo.mkdir()
        for cmd in ("init", "build", "build --summary all"):
            result = subprocess.run(
                ["bash", "-fc", 'eval "$("$WRAPPER" init bash)"; zig ' + cmd],
                cwd=repo, text=True, capture_output=True, timeout=180,
                env={**self.env, "WRAPPER": str(BIN), "ZCACHE_MAX_MIB": "1"})
            self.assertEqual(result.returncode, 0, result.stderr)
            if cmd == "init":
                self.assertTrue(cold.exists())
        self.assertRegex(result.stdout + result.stderr, r"compile exe shellbuild .*cached")
        self.assertTrue((repo / "zig-out/bin/shellbuild").is_file())
        self.assertFalse((repo / ".zig-cache").exists())
        self.assertFalse(cold.exists())

    def test_project_identity_and_parallel_registration(self):
        (self.base / "build.zig").touch()
        child = self.base / "sub"
        child.mkdir()
        with ThreadPoolExecutor(max_workers=6) as pool:
            paths = list(pool.map(lambda _: self.cli("build", cwd=child), range(12)))
        self.assertEqual(set(paths), {self.cli("build")})
        (child / "build.zig").touch()
        nested = self.cli("build", cwd=child)
        self.assertNotEqual(nested, paths[0])
        self.assertEqual(self.cli("build", "--build-file", "sub/build.zig"), nested)
        self.assertIn(str(child), self.cli("stats"))

    def test_preview_expiry_locks_and_recreate(self):
        local = self.register("example")
        (local / "payload").write_text("keep while locked")
        age(local.parent, 8 * DAY)
        self.assertIn("idle for 7 days", self.cli("gc", "--explain"))
        self.assertTrue(local.exists())
        fd = os.open(local.parent, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_SH)
            self.assertIn("skipped: 1", self.cli("gc", "--apply"))
            self.assertTrue(local.exists())
        finally:
            os.close(fd)
        self.cli("gc", "--apply")
        self.assertFalse(local.exists())
        self.assertEqual(self.register("example"), local)

    def test_automatic_budget_pressure_respects_lru_and_cooldown(self):
        oldest, newer, recent = [self.register(n) for n in ("old", "new", "recent")]
        for cache in (oldest, newer, recent):
            (cache / "data").write_bytes(b"x" * 450000)
        age(oldest.parent, 7200)
        age(newer.parent, 4000)
        self.env["ZCACHE_MAX_MIB"] = "1"
        self.register("recent")
        self.assertTrue(oldest.exists(), "pressure check should be throttled")
        self.assertIn("Over budget by", self.cli("stats"))
        age(self.store / ".last-gc", 600)
        self.cli("build", cwd=self.base / "recent", STATUS="23", status=23)
        self.assertTrue(oldest.exists())
        self.register("recent")
        self.assertFalse(oldest.exists())
        self.assertTrue(newer.exists() and recent.exists())
        self.assertNotIn("Over budget by", self.cli("stats"))

    def test_budget_check_cannot_delay_hourly_expiry(self):
        old = self.register("old")
        (old / "data").write_text("old")
        age(old.parent, 8 * DAY)
        sweep = self.store / ".last-gc"
        probe = self.store / ".last-budget-check"
        age(sweep, 3400)
        self.assertIn("Budget check due", self.cli("stats"))
        self.assertFalse(probe.exists())
        before = sweep.stat().st_mtime_ns
        self.register("recent")
        self.assertTrue(probe.is_file())
        self.assertEqual(sweep.stat().st_mtime_ns, before)
        self.assertTrue(old.exists())
        self.assertIn("Next check", self.cli("stats"))
        stamp = probe.stat().st_mtime_ns
        self.register("recent")
        self.assertEqual(probe.stat().st_mtime_ns, stamp)
        age(sweep, 3700)
        self.assertIn("Sweep due", self.cli("stats"))
        self.register("recent")
        self.assertFalse(old.exists())
        self.assertLess(time.time() - sweep.stat().st_mtime, 60)

    def test_automatic_modes_locks_and_manual_gc(self):
        self.assertIn("ZCACHE_AUTO_GC", self.cli("build", ZCACHE_AUTO_GC="bad", status=1))
        self.assertEqual(self.cli("zig", "version", ZCACHE_AUTO_GC="bad"), "0.17.1\n")
        self.assertFalse(self.store.exists())
        self.env["ZCACHE_AUTO_GC"] = "off"
        self.assertIn("Automatic GC: off", self.cli("doctor"))
        old = self.register("old")
        age(old.parent, 8 * DAY)
        self.register("recent")
        self.assertTrue(old.exists())
        self.assertFalse((self.store / ".last-gc").exists())
        self.cli("gc", "--apply")
        self.assertFalse(old.exists())
        self.env["ZCACHE_AUTO_GC"] = "always"
        self.assertIn("Automatic GC: always", self.cli("doctor"))
        self.register("old")
        age(old.parent, 8 * DAY)
        fd = os.open(old.parent, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_SH)
            self.register("recent")
            self.assertTrue(old.exists())
        finally:
            os.close(fd)
        self.cli("build", cwd=self.base / "recent", STATUS="23", status=23)
        self.assertTrue(old.exists())
        self.register("recent")
        self.assertFalse(old.exists())

    def test_invalid_probe_stamp_is_safe_and_nonfatal(self):
        old = self.register("old")
        age(old.parent, 8 * DAY)
        age(self.store / ".last-gc", 600)
        outside = self.base / "outside"
        outside.write_text("preserve")
        link = self.store / ".last-budget-check"
        link.symlink_to(outside)
        self.assertIn("InvalidTimestampFile", self.cli("build"))
        self.assertTrue(link.is_symlink() and old.exists())
        self.assertEqual(outside.read_text(), "preserve")

    def test_unowned_and_linked_data_survive_eviction(self):
        external = self.base / "external"
        external.mkdir()
        sentinel = external / "important"
        sentinel.touch()
        linked = self.register("linked")
        linked.rmdir()
        linked.symlink_to(external)
        unknown = self.register("unknown")
        (unknown.parent / "owner").write_text("unrecognized")
        valid = self.register("valid")
        (valid / "link").symlink_to(external)
        for p in (linked, unknown, valid):
            age(p.parent, 8 * DAY)
        self.cli("gc", "--apply")
        self.assertTrue(linked.is_symlink() and sentinel.exists() and unknown.exists())
        self.assertFalse(valid.exists())
        self.cli("build", cwd=self.base / "linked", status=1)

    def test_unknown_manifest_blocks_pruning(self):
        local = self.register("project")
        (local / "h").mkdir()
        (local / "h" / ("a" * 32)).touch()
        obj = local / "o" / ("b" * 32)
        obj.mkdir(parents=True)
        (obj / "app_zcu.o").write_bytes(b"a" * 1100000)
        self.assertIn("IncompleteManifest", self.cli("gc", "--apply", ZCACHE_MAX_MIB="1"))
        self.assertTrue(obj.exists())

    def test_recursive_inspection_is_read_only(self):
        for name in ("native", "packages/sub", "node_modules/vendor"):
            cache = self.base / name / ".zig-cache"
            cache.mkdir(parents=True)
            (cache / "data").touch()
        (self.base / "link").symlink_to(self.base / "native")
        self.assertIn("2 caches", self.cli("inspect"))
        self.assertFalse(self.store.exists())
        self.assertTrue((self.base / "native/.zig-cache/data").exists())

    def existing(self, name="old project"):
        repo = self.base / name
        repo.mkdir()
        (repo / "build.zig").touch()
        cache = repo / ".zig-cache"
        (cache / "h").mkdir(parents=True)
        (cache / "h" / ("a" * 32)).write_bytes(b"\0")
        (cache / "tmp").mkdir()
        obj = cache / "o" / ("a" * 32)
        obj.mkdir(parents=True)
        (obj / "file").write_bytes(b"artifact")
        return repo, cache

    def scratch_object(self, cache, key="0123456789abcdef", seconds=7200):
        folder = cache / "tmp" / key
        folder.mkdir(parents=True)
        obj = folder / "root_zcu.o"
        header = bytearray(64)
        header[:4] = b"\xcf\xfa\xed\xfe"
        header[12] = 1  # MH_OBJECT
        obj.write_bytes(header)
        age(obj, seconds)
        age(folder, seconds)
        return obj

    def test_scratch_locked_recent_and_unknown_are_preserved(self):
        repo, cache = self.existing()
        obj = self.scratch_object(cache)
        original = obj.read_bytes()
        def reject(reason):
            self.assertIn(reason, self.cli("adopt", "--apply", cwd=repo, status=1))
            self.assertTrue(obj.exists())
            self.assertFalse(self.store.exists())
        with obj.open("rb") as f:
            fcntl.flock(f, fcntl.LOCK_SH)
            reject("busy")
        age(obj, 10)
        reject("within the last hour")
        age(obj, 7200)
        age(obj.parent, 10)
        reject("within the last hour")
        obj.write_bytes(b"ordinary data".ljust(80))
        age(obj, 2 * DAY)
        age(obj.parent, 2 * DAY)
        reject("unrecognized")
        obj.write_bytes(original)
        extra = obj.parent / "other"
        extra.touch()
        reject("unrecognized")
        extra.unlink()
        external = self.base / "external"
        obj.rename(external)
        obj.symlink_to(external)
        reject("unrecognized")
        obj.unlink()
        os.link(external, obj)
        reject("unrecognized")
        self.assertEqual(external.read_bytes(), original)

    def test_adoption_preserves_scratch_and_gc_rechecks_files(self):
        repo, cache = self.existing()
        obj = self.scratch_object(cache)
        fingerprint = (obj.stat().st_ino, obj.read_bytes(), obj.stat().st_mtime_ns)
        self.assertIn("temporary object", self.cli("adopt", cwd=repo))
        self.assertFalse(self.store.exists())
        self.cli("adopt", "--apply", cwd=repo)
        local = next(self.store.glob("*/local"))
        moved = local / obj.relative_to(cache)
        self.assertEqual(fingerprint, (moved.stat().st_ino, moved.read_bytes(), moved.stat().st_mtime_ns))
        self.assertIn("modified within 24h", self.cli("gc", "--explain", "--apply"))
        self.cli("restore", "--apply", cwd=repo)
        self.assertEqual(fingerprint, (obj.stat().st_ino, obj.read_bytes(), obj.stat().st_mtime_ns))
        self.cli("adopt", "--apply", cwd=repo)
        age(moved, 2 * DAY)
        age(moved.parent, 2 * DAY)
        unrecognized = self.scratch_object(local, "b" * 16, 2 * DAY)
        unrecognized.write_bytes(b"keep")
        age(unrecognized, 2 * DAY)
        recent = self.scratch_object(local, "c" * 16, 60)
        with moved.open("rb") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            self.cli("gc", "--apply")
            self.assertTrue(moved.exists())
        preview = self.cli("gc", "--explain")
        self.assertIn("Would remove", preview)
        self.assertIn("tmp/0123456789abcdef/root_zcu.o", preview)
        self.assertTrue(moved.exists())
        self.cli("gc", "--apply")
        self.assertFalse(moved.parent.exists())
        self.assertEqual(unrecognized.read_bytes(), b"keep")
        self.assertTrue(recent.exists())
        self.assertNotIn("Would remove", self.cli("gc"))

    def test_batch_discovery_conflicts_and_reruns(self):
        top, first = self.existing("outer repo")
        child, second = self.existing("outer repo/nested")
        third, third_cache = self.existing("another")
        with next(third_cache.glob("o/*/file")).open("wb") as f:
            f.truncate(2 * 1024**2)
        (top / "node_modules").mkdir()
        _, ignored = self.existing("outer repo/node_modules/package")
        (top / "alias").symlink_to(third)
        (top / "empty/.zig-cache/h").mkdir(parents=True)
        (top / "empty/build.zig").touch()
        (top / "unrelated/.zig-cache").mkdir(parents=True)
        roots = [str(top), str(child), str(second), str(third)]
        with next((second / "h").iterdir()).open("rb") as f:
            fcntl.flock(f, fcntl.LOCK_SH)
            preview = self.cli("adopt", "--all", *roots, ZCACHE_MAX_MIB="1")
            self.assertIn("Found 5. Ready: 2 (2.0 MiB)", preview)
            self.assertIn("exceeds the 1 MiB managed budget", preview)
            self.assertIn("Skipped: 2. Blocked: 1", preview)
            self.assertIn("busy", preview)
            self.assertFalse(self.store.exists())
            for cache in (first, second, third_cache, ignored):
                self.assertTrue(cache.exists())
            result = self.cli("adopt", "--all", "--apply", str(top), str(third), status=2)
            self.assertIn("Adopted: 2", result)
            self.assertFalse(first.exists() or third_cache.exists())
            self.assertTrue(second.exists() and ignored.exists())
        self.assertIn("Adopted: 1", self.cli("adopt", "--all", "--apply"))
        self.assertEqual(len(list(self.store.glob("*/local"))), 3)
        self.assertIn("Adopted: 0", self.cli("adopt", "--all", "--apply"))
        self.assertTrue(ignored.exists())
        self.cli("restore", "--apply", str(child))
        self.assertTrue(second.exists())
        self.assertFalse(first.exists() or third_cache.exists())

    def test_batch_rejects_duplicate_worktree_destinations(self):
        repo, cache = self.existing("shared")
        other = self.checkout(repo)
        self.env["ZCACHE_WORKTREES"] = "1"
        result = self.cli("adopt", "--all", "--apply", status=2)
        self.assertIn("shared worktree destination", result)
        self.assertIn("Blocked: 2", result)
        self.assertFalse(self.store.exists())
        self.assertTrue(cache.exists() and (other / ".zig-cache").exists())
        self.cli("adopt", "--apply", str(repo))
        self.assertIn("destination exists", self.cli("adopt", "--all", str(other)))

    def test_batch_scan_failure_precedes_any_moves(self):
        repo, cache = self.existing()
        for args in (("restore", "--all"), ("adopt", "--all", "--all"),
                     ("adopt", "--all", "--apply", str(repo), "absent")):
            self.cli(*args, status=1)
        self.assertTrue(cache.exists())
        self.assertFalse(self.store.exists())

    def test_real_adopt_and_restore_preserve_warm_build(self):
        repo = self.base / "warm"
        repo.mkdir()
        def zig(*args):
            cmd = subprocess.run(["zig", *args], cwd=repo, env=self.env,
                                 capture_output=True, check=True, text=True, timeout=180)
            return cmd.stdout + cmd.stderr
        zig("init")
        zig("build")
        cache = repo / ".zig-cache"
        inode = cache.stat().st_ino
        before = {p.relative_to(cache): p.stat().st_mtime_ns for p in cache.rglob("*")}
        self.assertIn("Would move", self.cli("adopt", cwd=repo, real=True))
        self.assertFalse(self.store.exists())
        self.assertEqual(before, {p.relative_to(cache): p.stat().st_mtime_ns for p in cache.rglob("*")})
        self.cli("adopt", str(repo), "--apply", real=True)
        local = next(self.store.glob("*/local"))
        self.assertFalse(cache.exists())
        self.assertEqual(inode, local.stat().st_ino)
        self.assertEqual(before, {p.relative_to(local): p.stat().st_mtime_ns for p in local.rglob("*")})
        self.assertFalse((self.store / ".last-gc").exists())
        self.assertIn(str(repo), self.cli("stats"))
        warm = self.cli("build", "--summary", "all", cwd=repo, real=True)
        self.assertRegex(warm, r"compile exe warm .*cached")
        self.cli("trace", cwd=repo, real=True)
        self.assertTrue((local / ".zig-cache-usage-v1").is_file())
        self.assertTrue((local / ".zig-cache-history-v1").is_file())
        self.assertIn("Would move", self.cli("restore", str(repo), real=True))
        self.assertFalse(cache.exists())
        self.cli("restore", "--apply", cwd=repo, real=True)
        self.assertEqual(inode, cache.stat().st_ino)
        self.assertFalse(list(cache.glob(".zig-cache-*")))
        self.assertFalse(local.exists())
        self.assertRegex(zig("build", "--summary", "all"), r"compile exe warm .*cached")
        self.cli("adopt", "--apply", cwd=repo, real=True)
        self.assertEqual(inode, local.stat().st_ino)

    def test_migration_rejects_unsafe_inputs(self):
        repo, cache = self.existing()
        def reject(**env):
            self.cli("adopt", "--apply", cwd=repo, status=1, **env)
            self.assertTrue(cache.exists())
            self.assertFalse(self.store.exists())
        reject(ZIG_LOCAL_CACHE_DIR="custom")
        reject(ZIG_GLOBAL_CACHE_DIR=str(cache))
        reject(ZIG_GLOBAL_CACHE_DIR=str(self.store.parent))
        alias = self.base / "alias"
        alias.symlink_to(cache)
        reject(ZCACHE_HOME=str(alias / "managed"))
        reject(ZCACHE_HOME=str(cache / "managed"))
        self.assertFalse((cache / "managed").exists())
        for args in (("--apply", "--apply"), ("--force",), ("a", "b")):
            self.cli("adopt", *args, status=1)
        for path in (cache / "README", cache / "tmp/active", cache / ".zig-cache-history-v1"):
            path.write_text("keep")
            reject()
            self.assertEqual(path.read_text(), "keep")
            path.unlink()
        artifact = next(cache.glob("o/*/file"))
        link = artifact.parent / "linked"
        link.symlink_to(repo / "build.zig")
        reject()
        link.unlink()
        os.link(artifact, link)
        reject()
        link.unlink()
        cache.rename(repo / "saved")
        cache.symlink_to(repo / "saved")
        reject()
        cache.unlink()
        (repo / "saved").rename(cache)
        (cache / "h" / ("a" * 32)).write_bytes(b"bad")
        reject()
        self.assertEqual(artifact.read_bytes(), b"artifact")

    def test_migration_locks_and_conflicts(self):
        repo, cache = self.existing()
        with next((cache / "h").iterdir()).open("rb") as f:
            fcntl.flock(f, fcntl.LOCK_SH)
            self.assertIn("busy", self.cli("adopt", "--apply", cwd=repo, status=1))
        self.assertFalse(self.store.exists())
        empty = cache / "h" / ("b" * 32)
        empty.touch()
        self.assertIn("empty manifest", self.cli("adopt", "--apply", cwd=repo))
        local = next(self.store.glob("*/local"))
        self.assertIn("1 complete, 1 empty", self.cli("gc", "--explain"))
        self.assertTrue((local / "h" / empty.name).exists())
        fd = os.open(local.parent, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_SH)
            self.assertIn("busy", self.cli("restore", "--apply", cwd=repo, status=1))
        finally:
            os.close(fd)
        cache.mkdir()
        (cache / "sentinel").touch()
        for action in ("adopt", "restore"):
            self.assertIn("destination exists", self.cli(action, "--apply", cwd=repo, status=1))
        self.assertTrue((cache / "sentinel").exists())
        self.assertTrue(local.exists())
        (cache / "sentinel").unlink()
        cache.rmdir()
        receipt = local.parent / ".zig-cache-origin-v1"
        receipt.write_bytes(b"corrupt")
        self.cli("restore", "--apply", cwd=repo, status=1)
        self.assertTrue(local.exists() and not cache.exists())

    def test_adoption_identity_and_eviction(self):
        repo, cache = self.existing("project")
        (repo / ".gitignore").write_text(".zig-cache/\n")
        other = self.checkout(repo)
        self.env["ZCACHE_WORKTREES"] = "1"
        self.cli("adopt", "--apply", cwd=repo)
        local = next(self.store.glob("*/local"))
        self.assertIn("no adopted cache", self.cli("restore", "--apply", cwd=other, status=1))
        self.assertFalse((other / ".zig-cache").exists())
        self.assertTrue(local.exists())
        age(local.parent, 8 * DAY)
        self.cli("gc", "--apply")
        self.assertFalse(local.exists())
        self.assertFalse((local.parent / ".zig-cache-origin-v1").exists())
        self.assertFalse(cache.exists())
        self.cli("build", cwd=repo)
        self.assertTrue(local.exists())
        self.assertIn("no adopted cache", self.cli("restore", "--apply", cwd=repo, status=1))

    def test_global_inventory_is_read_only_and_separate(self):
        root = self.base / 'global "cache"'
        env = {"ZIG_GLOBAL_CACHE_DIR": str(root)}
        self.assertIn("does not exist", self.cli("global", **env))
        self.assertFalse(root.exists())
        for sub, size in [("o/obj", 2), ("p", 1), ("unknown", 3)]:
            directory = root / sub
            directory.mkdir(parents=True)
            with (directory / "file").open("wb") as f:
                f.truncate(size * 1024**2)
        age(root / "p/file", 40 * DAY)
        (root / "tmp").symlink_to(root / "unknown")
        (root / "o/link").symlink_to(root / "p/file")
        def snapshot():
            return {p: (p.lstat().st_size, p.lstat().st_mtime_ns) for p in root.rglob("*")}
        before = snapshot()
        output = self.cli("stats", "--global", **env)
        self.assertIn(str(root), output)
        self.assertRegex(output, r"6\.00 MiB\s+3\s+1\.00 MiB\s+Global total")
        self.assertRegex(output, r"1\.00 MiB\s+1\s+1\.00 MiB\s+p/.*protected")
        self.assertIn("other files", output)
        self.assertFalse(self.store.exists())
        self.assertIn("read only", self.cli("global", "--apply", status=1, **env))
        self.cli("stats", "--global", "--apply", status=1, **env)
        local = self.register("demo")
        (local / "build").write_bytes(b"test")
        age(local.parent, 8 * DAY)
        self.assertIn("Managed: 0.0 MiB", self.cli("stats", "--global", **env))
        self.cli("gc", "--apply", **env)
        self.assertFalse(local.exists())
        self.assertEqual(before, snapshot())
        self.env.pop("ZIG_GLOBAL_CACHE_DIR", None)
        xdg = self.base / "xdg"
        self.assertIn(str(xdg / "zig"), self.cli("global", XDG_CACHE_HOME=str(xdg)))
        self.assertFalse(xdg.exists())

    def test_stats_rank_and_coverage(self):
        small, large = [self.register(n) for n in ("smaller", "larger")]
        for local, mb in ((small, 1), (large, 3)):
            with (local / "data").open("wb") as f:
                f.truncate(mb * 1024**2)
        age(small.parent, 2 * DAY)
        output = self.cli("stats")
        self.assertIn("75.0%", output)
        self.assertLess(output.index("/larger"), output.index("/smaller"))
        self.assertIn("Managed caches: 2. Zig versions: 1", output)
        self.assertIn("Used within 24h: 3.0 MiB. Idle 24h or more: 1.0 MiB", output)
        self.assertIn("reserve off", output)

    def test_disk_reserve_respects_locks_and_recent_use(self):
        high = {"ZCACHE_MIN_FREE_MIB": "1073741824"}
        for bad in ("-1", "0.5", "", "18446744073709551615"):
            self.assertIn("ZCACHE_MIN_FREE_MIB", self.cli("build", status=1, ZCACHE_MIN_FREE_MIB=bad))
        self.assertFalse(self.store.exists())
        self.assertIn("MiB available", self.cli("doctor", **high))
        self.assertFalse(self.store.exists())
        cold, locked, recent = [self.register(n) for n in ("cold", "locked", "recent")]
        for local in (cold, locked, recent):
            (local / "data").write_text("payload")
        for local in (cold, locked):
            age(local.parent, 2 * DAY)
        self.assertNotIn("Would remove", self.cli("gc", "--explain"))
        fd = os.open(locked.parent, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_SH)
            preview = self.cli("gc", "--explain", **high)
            self.assertIn("low disk space", preview)
            self.assertIn("Estimated remaining shortfall", preview)
            self.assertIn("Would remove", preview)
            self.assertTrue(cold.exists())
            result = self.cli("gc", "--apply", **high)
            self.assertIn("After GC. Managed volume", result)
            self.assertFalse(cold.exists())
            self.assertTrue(locked.exists() and recent.exists())
        finally:
            os.close(fd)

    def test_pressure_shortens_only_the_successful_build_cooldown(self):
        cold, recent = [self.register(n) for n in ("cold", "recent")]
        (cold / "data").write_text("old")
        age(cold.parent, 2 * DAY)
        self.env["ZCACHE_MIN_FREE_MIB"] = "1073741824"
        self.register("recent")
        self.assertTrue(cold.exists())
        age(self.store / ".last-gc", 600)
        self.cli("build", cwd=self.base / "recent", STATUS="23", status=23)
        self.assertTrue(cold.exists())
        self.register("recent")
        self.assertFalse(cold.exists())
        self.assertTrue(recent.exists())

    def test_partial_inspection_never_weakens_gc(self):
        local = self.register("project")
        (local / "h").mkdir()
        # A binary manifest with no inputs, and an interrupted second write.
        (local / "h" / ("a" * 32)).write_bytes(b"\0")
        (local / "h" / ("b" * 32)).touch()
        for name, mb in (("a", 2), ("c", 1)):
            obj = local / "o" / (name * 32)
            obj.mkdir(parents=True)
            with (obj / "artifact").open("wb") as f:
                f.truncate(mb * 1024**2)
        result = self.cli("gc", "--apply", "--explain", ZCACHE_MAX_MIB="1")
        self.assertIn("no recorded replacement", result)
        self.assertTrue((local / "o" / ("c" * 32)).exists())
        cache = self.base / "project/.zig-cache"
        local.rename(cache)
        out = self.cli("inspect", "project", str(cache), "project/.zig-cache")
        self.assertIn("1 cache, 3.0 MiB total", out)
        self.assertIn("2.0 MiB referenced, 1.0 MiB unknown", out)
        self.assertNotIn("unreferenced", out)
        self.assertIn("100.0%", out)

    def test_unfinished_task_protects_all_its_outputs_even_when_shared(self):
        local = self.register("mixed")
        h = local / "h"
        h.mkdir()
        task, unfinished, shared, last, old, disposable = (ch * 32 for ch in "abcdef")
        (h / task).write_bytes(b"\0")
        pending = h / unfinished
        pending.touch()
        def digest(key):
            output = subprocess.check_output(["zig", "cache-cat", h / key], text=True)
            return re.search(r'\.discovered_hash = "(\w{32})"', output)[1]
        current = digest(task)
        o = local / "o"
        for key in (current, unfinished, shared, last, old, disposable):
            (o / key).mkdir(parents=True)
            (o / key / "payload").write_bytes(b"cache")
        # Complete task can prove replacement of four objects. Three of
        # those also belong to the unfinished task and must remain protected.
        history = local / ".zig-cache-history-v1"
        pending_rows = [f"{unfinished} {last} 0", f"{unfinished} {shared} 1",
                        f"{unfinished} {old} 1"]
        rows = [f"{task} {current} 0", f"{task} {unfinished} 1", f"{task} {shared} 1",
                f"{task} {last} 1", f"{task} {disposable} 1", *pending_rows]
        body = ("\n".join(rows) + "\n").encode()
        original = hashlib.sha256(body).hexdigest().encode() + b"\n" + body
        history.write_bytes(original)
        preview = self.cli("gc", "--explain", ZCACHE_KEEP_GENERATIONS="1")
        self.assertIn("1 complete, 1 empty", preview)
        for key in (unfinished, shared, last, old):
            self.assertIn(f"Keep {key}  empty manifest for {unfinished}", preview)
        self.assertEqual(1, preview.count("Would remove"))
        self.assertIn(disposable, preview)
        self.assertEqual(original, history.read_bytes())

        # A locked or nonempty broken record must still veto the entire scan.
        with pending.open("rb") as f:
            fcntl.flock(f, fcntl.LOCK_SH)
            self.assertIn("WouldBlock", self.cli("gc", "--apply"))
        pending.write_bytes(b"truncated")
        self.assertIn("IncompleteManifest", self.cli("gc", "--apply"))
        self.assertTrue((o / disposable).exists())
        pending.write_bytes(b"")
        self.cli("gc", "--apply", ZCACHE_KEEP_GENERATIONS="1")
        self.assertFalse((o / disposable).exists())
        for key in (unfinished, shared, last, old, current):
            self.assertTrue((o / key).is_dir())
        self.assertEqual(b"", pending.read_bytes())
        self.assertEqual(original, history.read_bytes())

        # Rewriting history for the complete task leaves unfinished rows intact.
        self.register("mixed")
        updated = history.read_text().splitlines()[1:]
        self.assertEqual(pending_rows, [line for line in updated if line.startswith(unfinished)])
        self.assertNotIn(f"{task} {disposable} 1", updated)
        pending.write_bytes(b"\0")
        self.assertIn("HistoryOutOfDate", self.cli("gc", "--apply"))
        new = digest(unfinished)
        (o / new).mkdir()
        (o / new / "file").touch()
        self.register("mixed")
        self.assertIn(f"{unfinished} {new} 0", history.read_text())
        self.assertIn(shared, self.cli("gc", ZCACHE_KEEP_GENERATIONS="1"))
        self.assertNotIn("empty manifest", self.cli("gc", "--explain"))

    def test_real_failed_build_does_not_block_other_generations(self):
        repo = self.base / "interrupted"
        repo.mkdir()
        subprocess.run(["zig", "init"], cwd=repo, env=self.env, check=True, capture_output=True)
        source = repo / "src/main.zig"
        source.write_text("invalid syntax")
        self.cli("build", "-Doptimize=ReleaseSmall", real=True, cwd=repo, status=1)
        local = next(self.store.glob("*/local"))
        history = local / ".zig-cache-history-v1"
        self.assertFalse(history.exists())

        def empty_manifests():
            return {p.name: (p.stat().st_ino, p.stat().st_mtime_ns)
                    for p in (local / "h").glob("?" * 32) if p.stat().st_size == 0}
        interrupted = empty_manifests()
        self.assertTrue(interrupted)
        for name in ("first", "second", "third"):
            source.write_text('pub fn main() void { @import("std").debug.print("' + name + '", .{}); }\n')
            self.cli("build", real=True, cwd=repo)
        self.assertEqual(3, len(list(local.glob("o/*/interrupted"))))
        self.assertTrue(history.exists())
        recorded = {line.split()[0] for line in history.read_text().splitlines()[1:]}
        self.assertTrue(recorded.isdisjoint(interrupted))
        result = self.cli("gc", "--apply", "--explain", real=True, ZCACHE_MAX_MIB="1")
        self.assertIn("Generation 3", result)
        self.assertIn("Protecting unfinished tasks", result)
        self.assertEqual(2, len(list(local.glob("o/*/interrupted"))))
        self.assertEqual(interrupted, empty_manifests())
        warm = self.cli("build", "--summary", "all", cwd=repo, real=True)
        self.assertRegex(warm, r"compile exe interrupted .*cached")
        # Only Zig writes to h/. Completing the failed task restores its history.
        self.cli("build", "-Doptimize=ReleaseSmall", cwd=repo, real=True)
        self.assertFalse(empty_manifests())
        recorded = {line.split()[0] for line in history.read_text().splitlines()[1:]}
        self.assertTrue(recorded.intersection(interrupted))
        self.assertNotIn("Protecting unfinished tasks", self.cli("gc", "--explain", real=True))

    def test_trace_requires_managed_noninteractive_build(self):
        for args in (("run",), ("--watch",), ("test", "install"), ("--cache-dir", "tmp")):
            self.assertIn("use trace", self.cli("trace", *args, status=1))
        self.assertIn("managed cache", self.cli("trace", ZIG_LOCAL_CACHE_DIR="manual", status=1))
        self.stub.write_text('#!/bin/sh\necho 0.16.0\n')
        self.assertIn("requires Zig", self.cli("trace", status=1))
        self.assertFalse((self.store / ".last-gc").exists())

    def test_trace_success_failure_and_cache_hits(self):
        repo = self.base / "trace_demo"
        repo.mkdir()
        subprocess.run(["zig", "init"], cwd=repo, env=self.env, check=True, capture_output=True)
        def trace(*args, status=0):
            return self.cli("trace", *args, cwd=repo, real=True, status=status)
        cold = trace("test", "-Doptimize=Debug")
        self.assertIn("Trace:", cold)
        local = next(self.store.glob("*/local"))
        usage = local / ".zig-cache-usage-v1"
        keys = re.findall(r"o/([0-9a-f]{32})", cold)
        self.assertTrue(keys)
        self.assertEqual(len(keys), len(set(keys)))
        for key in keys:
            self.assertTrue((local / "o" / key).is_dir())
        self.assertEqual(cold, trace("test", "-Doptimize=Debug"))
        self.assertEqual(2, len(usage.read_text().splitlines()))
        self.assertIn("cached", self.cli("build", "test", "--summary", "all", cwd=repo, real=True))
        before = usage.read_bytes()
        history = local / ".zig-cache-history-v1"
        prior = history.read_bytes()
        (self.store / ".last-gc").unlink()
        self.assertIn("unknown build step", trace("bogus", status=1))
        (repo / "src/main.zig").write_text("invalid syntax")
        self.assertIn("error:", trace(status=1))
        (repo / "build.zig").write_text("invalid syntax")
        self.assertIn("error:", trace(status=1))
        self.assertEqual(before, usage.read_bytes())
        self.assertEqual(prior, history.read_bytes())
        self.assertFalse((self.store / ".last-gc").exists())

    def test_trace_budget_and_shared_checkout_pins(self):
        self.env.update(ZCACHE_WORKTREES="1")
        repo = self.base / "demo"
        repo.mkdir()
        subprocess.run(["zig", "init"], cwd=repo, env=self.env, check=True, capture_output=True)
        other = self.checkout(repo)
        def revision(path, name):
            (path / "src/main.zig").write_text(
                'pub fn main() void { @import("std").debug.print("' + name + '", .{}); }\n')
            result = self.cli("trace", cwd=path, real=True)
            return re.search(r"o/([0-9a-f]{32})", result)[1]
        first = revision(repo, "first")
        second = revision(other, "second")
        third = revision(other, "third")
        fourth = revision(other, "fourth")
        self.assertEqual(1, len(list(self.store.glob("*/local"))))
        local = next(self.store.glob("*/local"))
        self.assertIn("2 checkouts", self.cli("stats"))
        usage = local / ".zig-cache-usage-v1"
        before = usage.read_bytes()
        plan = self.cli("gc", "--explain", real=True)
        self.assertIn("over trace budget", plan)
        self.assertIn(first + "  latest trace", plan)
        self.assertIn(second, plan)
        self.assertEqual(before, usage.read_bytes())
        usage.write_bytes(before[:-1])
        self.assertIn("InvalidUsage", self.cli("gc", "--apply", real=True, ZCACHE_MAX_MIB="1"))
        self.assertTrue((local / "o" / second).exists())
        usage.write_bytes(before)
        self.assertIn(second, self.cli("gc", "--apply", real=True))
        self.assertFalse((local / "o" / second).exists())
        for key in (first, third, fourth):
            self.assertTrue((local / "o" / key).exists())
        age(local.parent, 7200)
        self.assertIn("traced within 24h", self.cli("gc", "--explain", real=True, ZCACHE_MIN_FREE_MIB="1073741824"))
        self.cli("gc", "--apply", real=True, ZCACHE_MAX_MIB="1")
        self.assertTrue((local / "o" / first).exists())
        # Expire all observations. Ordinary generation and project rules resume.
        aged = re.sub(rb"^\d+ ", b"1 ", before.split(b"\n", 1)[1], flags=re.M)
        usage.write_bytes(hashlib.sha256(aged).hexdigest().encode() + b"\n" + aged)
        self.assertNotIn("Trace (24h)", self.cli("stats"))
        self.assertNotIn("Would remove", self.cli("gc", real=True))
        self.cli("gc", "--apply", real=True, ZCACHE_MAX_MIB="1")
        self.assertFalse(local.exists())

    def test_linux_target_without_zcu_objects(self):
        # ELF outputs can be plain executables with no sibling *_zcu.o.
        repo = self.base / "linuxdemo"
        repo.mkdir()
        subprocess.run(["zig", "init"], cwd=repo, env=self.env, check=True, capture_output=True)
        for name in ("first", "second", "third"):
            (repo / "src/main.zig").write_text(
                'pub fn main() void { @import("std").debug.print("' + name + '", .{}); }\n')
            self.cli("build", "-Dtarget=x86_64-linux", cwd=repo, real=True)
        local = next(self.store.glob("*/local"))
        self.assertEqual(3, len(list(local.glob("o/*/linuxdemo"))))
        result = self.cli("gc", "--explain", "--apply", real=True, ZCACHE_MAX_MIB="1")
        self.assertIn("Generation 3", result)
        self.assertEqual(2, len(list(local.glob("o/*/linuxdemo"))))
        warm = self.cli("build", "-Dtarget=x86_64-linux", "--summary", "all", cwd=repo, real=True)
        self.assertRegex(warm, r"compile exe linuxdemo .*cached")

    def test_real_build_worktree_and_object_gc(self):
        self.env.update(ZCACHE_MAX_MIB="1", ZCACHE_WORKTREES="1")
        repo = self.base / "demo"
        repo.mkdir()
        subprocess.run(["zig", "init"], cwd=repo, env=self.env, check=True, capture_output=True)
        source = repo / "src/main.zig"
        source.write_text('pub fn main() void { @import("std").debug.print("first", .{}); }\n')
        other = self.checkout(repo)
        def build(cwd, expected):
            result = self.cli("build", "--summary", "all", real=True, cwd=cwd)
            output = subprocess.run([cwd / "zig-out/bin/demo"], capture_output=True, check=True)
            self.assertEqual(output.stderr, expected)
            return result
        build(repo, b"first")
        self.assertIn("cached", build(other, b"first"))
        self.assertEqual(len(list(self.store.glob("*/local"))), 1)
        (other / "src/main.zig").write_text(source.read_text().replace("first", "second"))
        build(other, b"second")
        local = next(self.store.glob("*/local"))
        history = local / ".zig-cache-history-v1"
        # Cross-check the native binary parser with the compiler itself.
        def outputs():
            manifests = sorted((local / "h").glob("?" * 32))
            text = subprocess.check_output(["zig", "cache-cat", *manifests], text=True)
            return dict(re.findall(r'\.input_hash = "(\w{32})".*?\.discovered_hash = "(\w{32})"', text, re.S))

        rows = [line.split() for line in history.read_text().splitlines()[1:]]
        expected = outputs()
        self.assertEqual({task: out for task, out, t in rows if t == "0"},
                         {task: out for task, out in expected.items() if (local / "o" / out).is_dir()})
        first = next(out for _, out, t in rows if t != "0")
        self.assertIn("generation 2", self.cli("gc", "--explain", real=True))
        self.assertNotIn("Would remove", self.cli("gc", real=True))
        self.assertIn(first, self.cli("gc", real=True, ZCACHE_KEEP_GENERATIONS="1"))
        # A failed Zig process must never advance the last successful snapshot.
        index_before = history.read_bytes()
        (other / "src/main.zig").write_text("invalid syntax")
        self.cli("build", cwd=other, real=True, status=1)
        self.assertEqual(history.read_bytes(), index_before)
        (other / "src/main.zig").write_text(source.read_text().replace("first", "third"))
        build(other, b"third")
        index_before = history.read_bytes()
        self.assertIn("less than 24h", self.cli("gc", "--explain", real=True, ZCACHE_MAX_MIB="2048"))
        # No amount of pressure may remove an object without history.
        foreign = local / "o" / ("a" * 32)
        foreign.mkdir()
        (foreign / "app_zcu.o").touch()
        self.assertIn("no recorded replacement", self.cli("gc", "--explain", real=True))
        history.write_bytes(index_before[:-1])
        self.assertIn("InvalidHistory", self.cli("gc", "--apply", real=True))
        self.assertTrue((local / "o" / first).exists())
        history.write_bytes(index_before)
        # A lost task manifest must fail closed.
        task = next(task for task, out, _ in rows if out == first)
        manifest = local / "h" / task
        manifest.rename(local / "saved")
        self.assertIn("MissingManifest", self.cli("gc", "--apply", real=True))
        (local / "saved").rename(manifest)
        self.assertTrue((local / "o" / first).exists())
        # Age is measured from replacement, independently of object mtime.
        body = index_before.split(b"\n", 1)[1]
        aged = re.sub(rb" " + first.encode() + rb" [0-9]+", b" " + first.encode() + b" 1", body)
        history.write_bytes(hashlib.sha256(aged).hexdigest().encode() + b"\n" + aged)
        self.assertIn("superseded for 24h", self.cli("gc", "--explain", real=True, ZCACHE_MAX_MIB="2048"))
        history.write_bytes(index_before)
        preview = self.cli("gc", real=True)
        self.assertIn("Would remove", preview)
        self.assertEqual(self.cli("gc", real=True), preview)
        self.assertIn(first, preview)
        self.assertEqual(index_before, history.read_bytes())
        applied = self.cli("gc", "--apply", "--explain", real=True)
        self.assertIn("Generation 3", applied)
        self.assertFalse((local / "o" / first).exists())
        self.assertTrue(foreign.exists())
        self.assertNotIn("Would remove", self.cli("gc", real=True))
        self.assertIn("cached", build(other, b"third"))
        build(repo, b"first")
        self.assertFalse((repo / ".zig-cache").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
