"""Black-box tests. Only disposable caches and repositories are modified."""
from concurrent.futures import ThreadPoolExecutor
import fcntl
import hashlib
import os
import re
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

    def test_budget_and_hourly_collection(self):
        oldest, newer, recent = [self.register(n) for n in ("old", "new", "recent")]
        for cache in (oldest, newer, recent):
            (cache / "data").write_bytes(b"x" * 450000)
        age(oldest.parent, 7200)
        age(newer.parent, 4000)
        self.env["ZCACHE_MAX_MIB"] = "1"
        self.register("recent")
        self.assertTrue(oldest.exists(), "hourly sweep should be throttled")
        age(self.store / ".last-gc", 3700)
        self.register("recent")
        self.assertFalse(oldest.exists())
        self.assertTrue(newer.exists() and recent.exists())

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
        def git(*args):
            subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args],
                           cwd=repo, check=True, capture_output=True)
        subprocess.run(["zig", "init"], cwd=repo, env=self.env, check=True, capture_output=True)
        source = repo / "src/main.zig"
        source.write_text('pub fn main() void { @import("std").debug.print("first", .{}); }\n')
        git("init", "-q")
        git("add", ".")
        git("commit", "-qm", "create demo")
        other = self.base / "second checkout"
        git("worktree", "add", "--detach", str(other))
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
